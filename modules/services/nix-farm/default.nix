{
  config,
  lib,
  pkgs,
  inputs,
  host ? null,
  cluster ? null,
  ...
}:
let
  inherit (lib) mkIf mkOption types;

  cfg = config.services.cluster-nix-farm;
  ports = import ../../lib/nix-farm-ports.nix;

  clusterId =
    if host == null || cluster == null then null else cluster.hostToCluster.${host.id} or null;
  farm = if clusterId == null then null else cluster.clusters.${clusterId}.nix_farm or null;
  fromInventory = default: value: if farm == null then default else value;

  address = name: if cfg.domain == null then name else "${name}.${cfg.domain}";
  self = address cfg.name;
  schedulerAddress = "${address cfg.schedulerHost}:${toString ports.daemon}";

  node = cfg.scheduler.enable || cfg.builder.enable;
  # An agent evaluates for the CI service of the scheduler host and
  # gives the builds to the farm.
  agent = cfg.builder.enable && lib.elem cfg.name cfg.agents.hosts;
  agentService = cfg.scheduler.enable && cfg.agents.hosts != [ ] && config.services.nixbot.enable;
  # nix-eval-jobs keeps each worker and itself below this.
  evaluationWorkerMemoryMib = 4096;
  member = node || cfg.storage.enable;
  members = lib.unique ([ cfg.schedulerHost ] ++ cfg.builderHosts ++ cfg.storageHosts);

  group = "nix-farm";
  runtime = "/run/nix-farm";

  # With a room manager, a build runs in a room: a share of a builder that the
  # resource manager of the cluster gave for it.
  roomManager = config.system.nixBuilds.roomManager;
  roomsSocket = "/run/nix-farm-rooms/control";
  daemonState = "/var/lib/nix-grpc-daemon";
  # The scheduler counts no more builds for one builder.
  mostBuilds = 63;
  builderRooms = config.system.nixBuilds.roomMemoryMostMib != null;

  # One request of the scheduler for the room manager: a line there, lines
  # back, and `ok` as the last one when the room manager did it.
  askRooms = pkgs.writeShellApplication {
    name = "nix-farm-rooms";
    text = ''
      read -r request first second third
      case $request in
        open)
          [[ $first =~ ^[0-9]{1,9}$ && $second =~ ^[0-9]{1,4}$ && $third =~ ^[A-Za-z0-9._-]{1,253}$ ]] || exit 64
          ${roomManager.open} "$first" "$second" "$third"
          ;;
        close)
          [[ $first =~ ^[0-9]{1,18}$ ]] || exit 64
          ${roomManager.close} "$first"
          ;;
        list)
          ${roomManager.list}
          ;;
        *) exit 64 ;;
      esac
      echo ok
    '';
  };
  bucket = "nix-cache";
  loopback = "127.0.0.1";
  storageState = "/var/lib/garage";
  storageKeyState = "/var/lib/nix-farm-storage-key";

  credential = unit: name: "/run/credentials/${unit}.service/${name}";

  issueCertificates = pkgs.writeShellApplication {
    name = "nix-farm-certificates";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.openssl
    ];
    text = ''
      umask 027
      directory=${runtime}
      install -d -m 0750 -g ${group} "$directory"
      install -m 0640 -g ${group} ${lib.escapeShellArg cfg.ca.certFile} "$directory/ca.crt"

      issue() {
        local name=$1 subject=$2 names=$3 stage
        stage="$(mktemp -d "$directory/.issue.XXXXXX")"
        openssl genpkey -quiet -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$stage/key"
        openssl req -new -key "$stage/key" -subj "/CN=$subject" -out "$stage/request"
        openssl x509 -req -in "$stage/request" \
          -CA "$directory/ca.crt" -CAkey ${lib.escapeShellArg cfg.ca.keyFile} \
          -days ${toString cfg.ca.leafDays} -set_serial "0x$(openssl rand -hex 16)" \
          -extfile <(printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth,clientAuth\n' "$names") \
          -out "$stage/certificate" 2> /dev/null
        chgrp ${group} "$stage/key" "$stage/certificate"
        chmod 0640 "$stage/key" "$stage/certificate"
        mv -f "$stage/key" "$directory/$name.key"
        mv -f "$stage/certificate" "$directory/$name.crt"
        rm -rf "$stage"
      }

      issue worker ${lib.escapeShellArg "worker-${cfg.name}"} ${lib.escapeShellArg "DNS:${self},DNS:localhost"}
      issue lb ${lib.escapeShellArg "lb-${cfg.name}"} ${lib.escapeShellArg "DNS:localhost,DNS:${self},IP:${loopback}"}
      issue client ${lib.escapeShellArg "ci-${cfg.name}"} ${lib.escapeShellArg "DNS:${self}"}
    '';
  };

  writeAddress = pkgs.writeShellApplication {
    name = "nix-farm-address";
    runtimeInputs = [
      pkgs.coreutils
    ]
    ++ lib.optional (cfg.builder.address == null) config.services.tailscale.package;
    text = ''
      address=${
        if cfg.builder.address == null then
          ''"$(tailscale ip -4)"''
        else
          lib.escapeShellArg cfg.builder.address
      }
      [[ $address =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
      printf 'NIX_FARM_ADDRESS=%s\n' "$address" > /run/nix-farm-address/environment
    '';
  };

  # A member reads and writes the cache through its own storage node, so it
  # can take part in the farm only while that node can serve requests.
  waitForStorage = pkgs.writeShellApplication {
    name = "nix-farm-wait-for-storage";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
    ];
    text = ''
      for _ in $(seq 30); do
        if curl -fsS --max-time 2 -o /dev/null http://${loopback}:${toString ports.storage.admin}/health; then
          exit 0
        fi
        sleep 2
      done
      echo "nix-farm-wait-for-storage: the storage node of this host cannot serve requests" >&2
      exit 1
    '';
  };

  # The cache index is the only user of the S3 key, and it runs on the
  # scheduler host. The host makes the key; no other host has it.
  createStorageKey = pkgs.writeShellApplication {
    name = "nix-farm-storage-key";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.openssl
    ];
    text = ''
      umask 027
      directory=${storageKeyState}
      if [[ -s $directory/access-key && -s $directory/secret-key ]]; then
        exit 0
      fi
      stage="$(mktemp -d "$directory/.stage.XXXXXX")"
      printf 'GK%s' "$(openssl rand -hex 12)" > "$stage/access-key"
      printf '%s' "$(openssl rand -hex 32)" > "$stage/secret-key"
      mv -f "$stage/secret-key" "$directory/secret-key"
      mv -f "$stage/access-key" "$directory/access-key"
      rmdir "$stage"
    '';
  };

  storageRoles = map (name: {
    inherit name;
    address = address name;
    capacity =
      if lib.elem name cfg.storageHosts then cfg.storage.sizeGiB * 1024 * 1024 * 1024 else null;
  }) members;

  # Status of a run that did its work without a member that does not answer.
  memberAbsent = 75;

  convergeStorage = pkgs.writeShellApplication {
    name = "nix-farm-storage-converge";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      local_api=http://${loopback}:${toString ports.storage.admin}
      roles=${lib.escapeShellArg (builtins.toJSON storageRoles)}
      access_key="$(< "$CREDENTIALS_DIRECTORY/access-key")"
      secret_key="$(< "$CREDENTIALS_DIRECTORY/secret-key")"

      api() {
        curl -fsS --max-time 20 \
          -H "Authorization: Bearer $GARAGE_ADMIN_TOKEN" -H "Content-Type: application/json" "$@"
      }
      node_id() {
        api "$1/v2/GetNodeInfo?node=self" | jq -er '.success | to_entries[0].value.nodeId'
      }

      desired='[]'
      absent=0
      while read -r name node capacity; do
        # The name of this host can be without an address early in the boot.
        if [[ $name == ${lib.escapeShellArg cfg.name} ]]; then
          id="$(node_id "$local_api")"
        elif id="$(node_id "http://$node:${toString ports.storage.admin}")"; then
          api -X POST "$local_api/v2/ConnectClusterNodes" \
            -d "$(jq -nc --arg peer "$id@$node:${toString ports.storage.rpc}" '[$peer]')" > /dev/null
        else
          echo "nix-farm-storage-setup: $name does not answer; it joins at a later run" >&2
          absent=$((absent + 1))
          continue
        fi
        desired="$(jq -c --arg id "$id" --arg zone "$name" --argjson capacity "$capacity" \
          '. + [{id: $id, zone: $zone, capacity: $capacity, tags: [$zone]}]' <<< "$desired")"
      done < <(jq -r '.[] | [.name, .address, (.capacity | tojson)] | @tsv' <<< "$roles")

      layout="$(api "$local_api/v2/GetClusterLayout")"
      changes="$(jq -c --argjson desired "$desired" '
        (.roles | map({key: .id, value: {zone, capacity, tags}}) | from_entries) as $current
        | [$desired[] | select($current[.id] != {zone, capacity, tags})]' <<< "$layout")"
      if [[ $changes != '[]' ]]; then
        echo "nix-farm-storage-setup: applying layout version $(($(jq -r .version <<< "$layout") + 1))"
        api -X POST "$local_api/v2/UpdateClusterLayout" -d "$(jq -nc --argjson roles "$changes" '{roles: $roles}')" > /dev/null
        api -X POST "$local_api/v2/ApplyClusterLayout" \
          -d "$(jq -c '{version: (.version + 1)}' <<< "$layout")" > /dev/null
      fi

      if ! api "$local_api/v2/GetKeyInfo?id=$access_key" > /dev/null 2>&1; then
        api -X POST "$local_api/v2/ImportKey" \
          -d "$(jq -nc --arg id "$access_key" --arg secret "$secret_key" \
            '{accessKeyId: $id, secretAccessKey: $secret, name: "nix-farm"}')" > /dev/null
      fi
      if ! info="$(api "$local_api/v2/GetBucketInfo?globalAlias=${bucket}" 2> /dev/null)"; then
        info="$(api -X POST "$local_api/v2/CreateBucket" -d '{"globalAlias": "${bucket}"}')"
      fi
      bucket_id="$(jq -er .id <<< "$info")"
      api -X POST "$local_api/v2/AllowBucketKey" \
        -d "$(jq -nc --arg bucket "$bucket_id" --arg key "$access_key" \
          '{bucketId: $bucket, accessKeyId: $key, permissions: {read: true, write: true, owner: true}}')" > /dev/null
      if [[ "$(jq -r .websiteAccess <<< "$info")" != true ]]; then
        api -X POST "$local_api/v2/UpdateBucket?id=$bucket_id" \
          -d '{"websiteAccess": {"enabled": true, "indexDocument": "index.html"}}' > /dev/null
      fi
      if ! jq -e '.globalAliases | index("localhost")' <<< "$info" > /dev/null; then
        api -X POST "$local_api/v2/AddBucketAlias" \
          -d "$(jq -nc --arg bucket "$bucket_id" '{bucketId: $bucket, globalAlias: "localhost"}')" > /dev/null
      fi

      if ((absent > 0)); then
        exit ${toString memberAbsent}
      fi
    '';
  };

  # The first run waits for enough storage hosts to keep an object. It does
  # not wait for the other members: the join service brings them in.
  setupStorage = pkgs.writeShellApplication {
    name = "nix-farm-storage-setup";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      while true; do
        status=0
        ${lib.getExe convergeStorage} || status=$?
        if ((status == 0 || status == ${toString memberAbsent})); then
          exit 0
        fi
        if ((SECONDS >= ${toString cfg.storage.setupTimeoutSec})); then
          echo "nix-farm-storage-setup: the storage is not ready; the next run tries again" >&2
          exit 1
        fi
        sleep 5
      done
    '';
  };
in
{
  imports = [
    ../nixbot.nix
    ../nixbot-agent.nix
    inputs.nix-grpc-store.nixosModules.default
    inputs.niks3.nixosModules.niks3
    ../../system/nix-builds.nix
    ../../common/tailnet-only-ports.nix
  ];

  options.services.cluster-nix-farm = {
    schedulerHost = mkOption {
      type = types.nullOr types.str;
      default = fromInventory null farm.scheduler;
      description = "Host that keeps the build queue and the index of the cache. It runs no builds.";
    };

    builderHosts = mkOption {
      type = types.listOf types.str;
      default = fromInventory [ ] farm.builders;
      description = "Hosts that run the builds.";
    };

    storageHosts = mkOption {
      type = types.listOf types.str;
      default = fromInventory [ ] farm.storage;
      description = ''
        Hosts that keep the objects of the cache. Each object is on at most
        three of them. The count of copies cannot change after the first
        start.
      '';
    };

    systems = mkOption {
      type = types.nonEmptyListOf types.str;
      default = fromInventory [ pkgs.stdenv.hostPlatform.system ] farm.systems;
      description = "Systems that the farm builds for. Requests for another system go to the first one.";
    };

    name = mkOption {
      type = types.str;
      default = if host == null then config.networking.hostName else host.id;
      description = "Name of this host in the host lists.";
    };

    domain = mkOption {
      type = types.nullOr types.str;
      default =
        let
          loginServerHost = config.services.tailscale.loginServerHost or null;
        in
        if loginServerHost == null then null else "ts.${loginServerHost}";
      description = ''
        DNS suffix of the host names in the service addresses. Hosts then
        reach each other on the tailnet, which is the only network where
        the service ports are open.
      '';
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Open the service ports on every interface. Inventory clusters open
        them on the tailnet through network.services instead.
      '';
    };

    ca = {
      certFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "Certificate of the authority that every farm host trusts.";
      };
      keyFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = ''
          Key of the authority. A host that holds it is a member of the
          farm: it issues its own certificates, and the other members trust
          them fully.
        '';
      };
      leafDays = mkOption {
        type = types.ints.positive;
        default = 90;
        description = "Days that an issued certificate is valid. The host issues new ones each week.";
      };
    };

    scheduler.enable = mkOption {
      type = types.bool;
      default = host != null && cfg.schedulerHost == host.id;
      description = "Keep the build queue and the index of the cache.";
    };

    builder = {
      enable = mkOption {
        type = types.bool;
        default = host != null && lib.elem host.id cfg.builderHosts;
        description = "Run builds that the scheduler assigns. The limits come from system.nixBuilds.";
      };
      address = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "IPv4 address that the balancers reach this builder at. Null uses the tailnet address.";
      };
      minFreeGiB = mkOption {
        type = types.ints.positive;
        default = 20;
        description = "Free space of the store below which the builder takes no builds.";
      };
      buildSecondsLeast = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = ''
          For a builder with a slow way to the caches, when builds run in
          rooms: the inputs of a build then take longer to come than a short
          build runs. A build is worth the way when the last build of its
          name took so many seconds or more. The others, also those that the
          farm did not build before, prefer the other builders. This is a
          preference and not a limit: such a build comes here too when it
          found no place on another builder for ten seconds, and at once
          when no other builder is up. Null: no build prefers another one.
        '';
      };
    };

    agents.hosts = mkOption {
      type = types.listOf types.str;
      default = fromInventory [ ] (
        lib.filter (
          name: (cluster.hosts.${name}.nix_builds.evaluation_memory_mib or null) != null
        ) farm.builders
      );
      description = ''
        Builders that run a nixbot agent. The nixbot service of the
        scheduler host then evaluates nothing itself: an agent evaluates
        each build and gives its derivations to the farm. The memory limit
        of an agent is system.nixBuilds.evaluationMemoryMib.
      '';
    };

    storage = {
      enable = mkOption {
        type = types.bool;
        default = host != null && lib.elem host.id cfg.storageHosts;
        description = "Keep objects of the cache. The other members only route requests to the storage hosts.";
      };
      sizeGiB = mkOption {
        type = types.ints.positive;
        default = fromInventory 64 farm.storage_size_gib;
        description = "Space for the objects of the cache on each storage host.";
      };
      dataDirectory = mkOption {
        type = types.str;
        default = "${storageState}/data";
        description = "Directory of the objects on a storage host.";
      };
      environmentFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "File that sets GARAGE_RPC_SECRET and GARAGE_ADMIN_TOKEN, the same on every member.";
      };
      setupTimeoutSec = mkOption {
        type = types.ints.positive;
        default = 600;
        description = "Time that the scheduler host waits at boot for enough storage hosts.";
      };
    };

    cache = {
      apiTokenFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "Token that the builders publish with, at least 36 characters.";
      };
      signKeyFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "Key that signs the cache, on the scheduler host.";
      };
      publicKey = mkOption (
        {
          type = types.str;
          description = "Public half of the key that signs the cache.";
        }
        // lib.optionalAttrs (farm != null) { default = farm.cache_public_key; }
      );
      retentionDays = mkOption {
        type = types.ints.positive;
        default = fromInventory 30 farm.retention_days;
        description = "Days after which the cache drops a closure that nothing published again.";
      };
      upstreamKeyNames = mkOption {
        type = types.listOf types.str;
        default = [ "cache.nixos.org-1" ];
        description = ''
          Names of the keys of the caches that every reader of this cache
          also substitutes from. A path with a signature of such a key stays
          out of this cache, because the cache of that key serves it.
        '';
      };
    };

    unknownBuild = {
      memoryMib = mkOption {
        type = types.ints.positive;
        default = 2048;
        description = ''
          Memory of the build of a name that the farm did not build before,
          when builds run in rooms. A build that takes more starts again
          with twice as much, and the scheduler keeps what the builds of
          each name needed.
        '';
      };
      cpus = mkOption {
        type = types.ints.positive;
        default = 8;
        description = ''
          CPUs of the build of a name that the farm did not build before,
          when builds run in rooms. The next build of the name gets the
          CPUs that this one used, and twice as many when it used all.
        '';
      };
    };

    sharedRoomMemoryMib = mkOption {
      type = types.ints.positive;
      default = 8192;
      description = ''
        The most memory of a room that the scheduler asks for more than
        one build. A build that needs more gets a room of its own. A room
        has no larger part of the CPUs of its host than of the memory, so a
        build that uses many CPUs gets a room with more memory than it
        needs. Other builds run there too when no other room comes for them.
      '';
    };

    rescheduleRetries = mkOption {
      type = types.ints.positive;
      default = 40;
      description = ''
        Times that a client asks the scheduler again for a build whose
        builder is gone. The scheduler waits a minute for a lost builder,
        and the default of the client ends before that.
      '';
    };

    storeUrl = mkOption {
      type = types.str;
      readOnly = true;
      default = "grpc://localhost:${toString ports.balancer}?ca-cert=${runtime}/ca.crt&client-cert=${runtime}/client.crt&client-key=${runtime}/client.key&reschedule-retries=${toString cfg.rescheduleRetries}";
      description = "Store that a member builds in. Processes of the ${group} group can use it.";
    };

    cacheUrl = mkOption {
      type = types.str;
      readOnly = true;
      default = "http://localhost:${toString ports.storage.web}";
      description = "Binary cache of the farm, as a member reads it.";
    };
  };

  config = mkIf member (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = cfg.schedulerHost != null && cfg.builderHosts != [ ] && cfg.storageHosts != [ ];
            message = "services.cluster-nix-farm needs schedulerHost, builderHosts and storageHosts.";
          }
          {
            assertion = cfg.ca.certFile != null && cfg.ca.keyFile != null;
            message = "services.cluster-nix-farm needs ca.certFile and ca.keyFile on every member.";
          }
          {
            assertion = cfg.storage.environmentFile != null;
            message = "services.cluster-nix-farm needs storage.environmentFile on every member.";
          }
          {
            assertion = !node || cfg.cache.apiTokenFile != null;
            message = "services.cluster-nix-farm needs cache.apiTokenFile on the scheduler and the builders.";
          }
          {
            assertion = !cfg.scheduler.enable || cfg.cache.signKeyFile != null;
            message = "services.cluster-nix-farm.scheduler needs cache.signKeyFile.";
          }
          {
            assertion = lib.all (name: lib.elem name cfg.builderHosts) cfg.agents.hosts;
            message = "services.cluster-nix-farm.agents.hosts lists a host that is not a builder.";
          }
          {
            assertion = !agent || config.system.nixBuilds.evaluationMemoryMib != null;
            message = "services.cluster-nix-farm: an agent needs system.nixBuilds.evaluationMemoryMib, because an evaluation without a limit can take all the memory of the host.";
          }
          {
            assertion =
              farm == null
              || !agentService
              || (config.cluster.services.nix-farm-agents.port or null) == ports.agents;
            message = "The scheduler host needs the cluster service nix-farm-agents (port ${toString ports.agents}).";
          }
          {
            assertion = !cfg.builder.enable || config.system.nixBuilds.enable;
            message = "services.cluster-nix-farm.builder needs system.nixBuilds: a builder without limits can take all the memory of the host.";
          }
          {
            assertion = cfg.builder.buildSecondsLeast == null || builderRooms;
            message = "services.cluster-nix-farm.builder.buildSecondsLeast needs a builder with rooms: only then does the scheduler know how long the builds take.";
          }
          {
            assertion =
              farm == null
              || !cfg.scheduler.enable
              || (
                (config.cluster.services.nix-farm-scheduler.port or null) == ports.daemon
                && (config.cluster.services.nix-farm-cache-index.port or null) == ports.cacheIndex
                && (config.cluster.services.nix-farm-storage-control.port or null) == ports.storage.rpc
              );
            message = "The scheduler host needs the cluster services nix-farm-scheduler (port ${toString ports.daemon}), nix-farm-cache-index (port ${toString ports.cacheIndex}) and nix-farm-storage-control (port ${toString ports.storage.rpc}).";
          }
          {
            assertion =
              farm == null
              || !cfg.builder.enable
              || (config.cluster.services.nix-farm-builder.port or null) == ports.daemon;
            message = "Builders need the cluster service nix-farm-builder (port ${toString ports.daemon}).";
          }
          {
            assertion =
              farm == null
              || cfg.scheduler.enable
              || (
                (config.cluster.services.nix-farm-storage.port or null) == ports.storage.rpc
                && (config.cluster.services.nix-farm-storage-admin.port or null) == ports.storage.admin
              );
            message = "Members need the cluster services nix-farm-storage (port ${toString ports.storage.rpc}) and nix-farm-storage-admin (port ${toString ports.storage.admin}).";
          }
        ];

        users = {
          groups = {
            ${group} = { };
            garage = { };
          };
          users = {
            nix-grpc-daemon = mkIf node { extraGroups = [ group ]; };
            garage = {
              isSystemUser = true;
              group = "garage";
            };
          };
        };

        programs.nix-grpc-store.enable = true;

        # A lookup that is in flight when a storage host dies gets no answer.
        # Nix asks again after this time, and the default is five minutes.
        nix.settings.stalled-download-timeout = lib.mkDefault 30;

        # The kernel gives no outgoing connection a port on which the farm
        # listens: such a connection keeps the balancer or the daemon from its start.
        boot.kernel.sysctl."net.ipv4.ip_local_reserved_ports" = lib.concatMapStringsSep "," toString [
          ports.balancer
          ports.daemon
        ];

        cluster.firewall.tailnetOnlyTCPPorts = lib.optional node ports.diagnostics.daemon;

        networking.firewall.allowedTCPPorts = mkIf cfg.openFirewall (
          [
            ports.storage.rpc
            ports.storage.admin
          ]
          ++ lib.optional node ports.daemon
          ++ lib.optional cfg.scheduler.enable ports.cacheIndex
          ++ lib.optional agentService ports.agents
        );

        services = {
          nix-grpc-farm-lb = {
            enable = true;
            listen = "${loopback}:${toString ports.balancer}";
            inherit (cfg) systems;
            scheduler = schedulerAddress;
            admin = "${loopback}:${toString ports.diagnostics.balancer}";
            tls = {
              certFile = "${runtime}/lb.crt";
              keyFile = "${runtime}/lb.key";
              clientCaFile = "${runtime}/ca.crt";
              upstream = {
                certFile = "${runtime}/lb.crt";
                keyFile = "${runtime}/lb.key";
                caFile = "${runtime}/ca.crt";
              };
            };
          };

          nix-grpc-daemon = mkIf node {
            enable = true;
            package = import ../../lib/nix-grpc-daemon.nix { inherit (inputs) nix-grpc-store; } pkgs;
            listen = "[::]:${toString ports.daemon}";
            idleTimeout = null;
            roles = lib.optional cfg.builder.enable "builder" ++ lib.optional cfg.scheduler.enable "scheduler";
            metricsListen = "0.0.0.0:${toString ports.diagnostics.daemon}";
            tls = {
              certFile = "${runtime}/worker.crt";
              keyFile = "${runtime}/worker.key";
              clientCaFile = "${runtime}/ca.crt";
            };
            trustedProxies = [ "lb-*" ];
            accessRules =
              map
                (cn: {
                  inherit cn;
                  role = "trusted";
                })
                [
                  "worker-*"
                  "lb-*"
                  "ci-*"
                ];
            niks3 = {
              package = import ../../lib/niks3-client.nix { inherit (inputs) niks3; } pkgs;
              pushFlags = lib.concatMap (name: [
                "--skip-signed-by"
                name
              ]) cfg.cache.upstreamKeyNames;
              url = "http://${address cfg.schedulerHost}:${toString ports.cacheIndex}";
              tokenFile = credential "nix-grpc-daemon" "cache-token";
              inherit (cfg) cacheUrl;
              publicKeys = [ cfg.cache.publicKey ];
            };
          };

          garage = {
            enable = true;
            package = pkgs.garage_2;
            inherit (cfg.storage) environmentFile;
            settings = {
              metadata_dir = "${storageState}/meta";
              data_dir = cfg.storage.dataDirectory;
              # A crash damages LMDB unless it syncs each write, and that sync holds
              # the full farm at the speed of one disk. SQLite stays intact and syncs
              # only at a checkpoint.
              db_engine = "sqlite";
              metadata_fsync = true;
              replication_factor = lib.min 3 (lib.length cfg.storageHosts);
              rpc_bind_addr = "[::]:${toString ports.storage.rpc}";
              rpc_public_addr = "${self}:${toString ports.storage.rpc}";
              s3_api = {
                s3_region = "garage";
                api_bind_addr = "${loopback}:${toString ports.storage.s3}";
              };
              s3_web = {
                bind_addr = "${loopback}:${toString ports.storage.web}";
                root_domain = ".web.nix-farm.invalid";
                index = "index.html";
              };
              admin.api_bind_addr = "[::]:${toString ports.storage.admin}";
            };
          };
        };

        systemd = {
          services = {
            nix-farm-certificates = {
              description = "Issue the farm certificates of this host";
              wantedBy = [ "multi-user.target" ];
              before = [ "envoy.service" ] ++ lib.optional node "nix-grpc-daemon.service";
              requiredBy = [ "envoy.service" ] ++ lib.optional node "nix-grpc-daemon.service";
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = lib.getExe issueCertificates;
              };
            };

            nix-farm-certificates-renew = {
              description = "Issue new farm certificates before the old ones expire";
              serviceConfig = {
                Type = "oneshot";
                ExecStart = lib.getExe issueCertificates;
              };
            };

            envoy.serviceConfig = {
              SupplementaryGroups = [ group ];
              Restart = lib.mkForce "always";
              RestartSec = 5;
            };

            nix-grpc-daemon = mkIf node {
              bindsTo = [ "garage.service" ];
              after = [ "garage.service" ];
              serviceConfig = {
                LoadCredential = [ "cache-token:${cfg.cache.apiTokenFile}" ];
                ExecStartPre = lib.getExe waitForStorage;
              };
            };

            garage = {
              unitConfig.Upholds = lib.optional node "nix-grpc-daemon.service";
              serviceConfig = {
                DynamicUser = false;
                User = "garage";
                Group = "garage";
                StateDirectoryMode = "0700";
                Restart = "always";
                RestartSec = 5;
              };
            };
          };

          timers.nix-farm-certificates-renew = {
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnCalendar = "weekly";
              Persistent = true;
              RandomizedDelaySec = "1h";
            };
          };

          tmpfiles.rules = lib.optional (
            cfg.storage.enable && !lib.hasPrefix "${storageState}/" cfg.storage.dataDirectory
          ) "d ${cfg.storage.dataDirectory} 0700 garage garage -";
        };

        system.impermanence.persistentDirs = [
          {
            directory = storageState;
            user = "garage";
            group = "garage";
            mode = "0700";
          }
        ]
        ++ lib.optional cfg.scheduler.enable {
          directory = storageKeyState;
          inherit (config.services.niks3) user group;
          mode = "0750";
        }
        ++ lib.optional (cfg.scheduler.enable && roomManager != null) {
          directory = daemonState;
          user = "nix-grpc-daemon";
          group = "nix-grpc-daemon";
          mode = "0700";
        };
      }

      (mkIf cfg.builder.enable {
        system.nixBuilds.buildSocketGroup = group;

        services.nix-grpc-daemon = {
          scheduler = schedulerAddress;
          advertise = "\${NIX_FARM_ADDRESS}:${toString ports.daemon}";
          # With rooms, the memory of the rooms is the limit of the builds.
          maxJobs = if builderRooms then mostBuilds else config.system.nixBuilds.jobs;
          extraFlags =
            lib.optionals builderRooms [
              "--build-rooms"
              config.system.nixBuilds.rooms
              "--build-results"
              config.system.nixBuilds.buildResults
              "--room-memory-most"
              "${toString config.system.nixBuilds.roomMemoryMostMib}M"
              "--room-cpus-most"
              (toString config.system.nixBuilds.roomCpusMost)
              "--room-cpus-step"
              (toString config.system.nixBuilds.roomCpusStep)
            ]
            ++ lib.optionals (cfg.builder.buildSecondsLeast != null) [
              "--build-seconds-least"
              (toString cfg.builder.buildSecondsLeast)
            ];
          minFree = "${toString cfg.builder.minFreeGiB}G";
        };

        systemd.services = {
          nix-farm-address = {
            description = "Find the address that the farm balancers reach this builder at";
            wantedBy = [ "multi-user.target" ];
            after = [
              "network-online.target"
              "tailscaled.service"
            ];
            wants = [ "network-online.target" ];
            before = [ "nix-grpc-daemon.service" ];
            requiredBy = [ "nix-grpc-daemon.service" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              RuntimeDirectory = "nix-farm-address";
              RuntimeDirectoryPreserve = true;
              ExecStart = lib.getExe writeAddress;
              Restart = "on-failure";
              RestartSec = 5;
            };
          };

          nix-grpc-daemon.serviceConfig = {
            EnvironmentFile = "/run/nix-farm-address/environment";
            Slice = "builds.slice";
          };
        };
      })

      (mkIf (cfg.scheduler.enable && roomManager != null) {
        services.nix-grpc-daemon.extraFlags = [
          "--rooms"
          roomsSocket
          "--build-history"
          "${daemonState}/build-history.json"
          "--build-memory-unknown"
          "${toString cfg.unknownBuild.memoryMib}M"
          "--build-cpus-unknown"
          (toString cfg.unknownBuild.cpus)
          "--room-memory-shared"
          "${toString cfg.sharedRoomMemoryMib}M"
        ];

        systemd = {
          sockets.nix-farm-rooms = {
            description = "Requests of the farm scheduler for rooms";
            wantedBy = [ "sockets.target" ];
            before = [ "nix-grpc-daemon.service" ];
            socketConfig = {
              ListenStream = roomsSocket;
              Accept = true;
              SocketGroup = group;
              SocketMode = "0660";
              MaxConnections = 256;
            };
          };

          services = {
            "nix-farm-rooms@" = {
              description = "One request of the farm scheduler for rooms";
              unitConfig.CollectMode = "inactive-or-failed";
              serviceConfig = {
                ExecStart = lib.getExe askRooms;
                StandardInput = "socket";
                StandardOutput = "socket";
                StandardError = "journal";
              };
            };

            nix-grpc-daemon = {
              wants = [ "nix-farm-rooms.socket" ];
              after = [ "nix-farm-rooms.socket" ];
              serviceConfig = {
                StateDirectory = baseNameOf daemonState;
                StateDirectoryMode = "0700";
                # The scheduler that starts knows no room that waits for a node.
                ExecStartPre = [ "+${roomManager.forget}" ];
              };
            };
          };
        };
      })

      (mkIf cfg.scheduler.enable {
        # A switch stops a changed unit, loads the new units and starts it.
        # Between the first two, the storage node starts the daemon again
        # with the old unit, and the switch then finds it in operation. So
        # the switch restarts the daemon in one step after the load.
        systemd.services.nix-grpc-daemon.stopIfChanged = false;

        services = {
          nix-grpc-daemon.advertise = schedulerAddress;

          niks3 = {
            enable = true;
            httpAddr = "[::]:${toString ports.cacheIndex}";
            database.createLocally = true;
            inherit (cfg.cache) apiTokenFile;
            signKeyFiles = [ cfg.cache.signKeyFile ];
            inherit (cfg) cacheUrl;
            s3 = {
              endpoint = "${loopback}:${toString ports.storage.s3}";
              publicUrl = "http://${loopback}:${toString ports.storage.s3}";
              inherit bucket;
              region = "garage";
              useSSL = false;
              bucketLookup = "path";
              accessKeyFile = "${storageKeyState}/access-key";
              secretKeyFile = "${storageKeyState}/secret-key";
            };
            gc = {
              enable = true;
              olderThan = "${toString (cfg.cache.retentionDays * 24)}h";
            };
          };
        };

        systemd = {
          services = {
            nix-farm-storage-key = {
              description = "Make the S3 key of the cache index";
              wantedBy = [ "multi-user.target" ];
              before = [
                "niks3.service"
                "nix-farm-storage-setup.service"
                "nix-farm-storage-join.service"
              ];
              requiredBy = [
                "niks3.service"
                "nix-farm-storage-setup.service"
                "nix-farm-storage-join.service"
              ];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                User = config.services.niks3.user;
                Group = config.services.niks3.group;
                StateDirectory = baseNameOf storageKeyState;
                StateDirectoryMode = "0750";
                ExecStart = lib.getExe createStorageKey;
              };
            };

            nix-farm-storage-setup = {
              description = "Join the storage hosts of the farm and create the bucket of the cache";
              wantedBy = [ "multi-user.target" ];
              after = [
                "garage.service"
                "network-online.target"
              ];
              requires = [ "garage.service" ];
              wants = [ "network-online.target" ];
              before = [ "niks3.service" ];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                TimeoutStartSec = cfg.storage.setupTimeoutSec + 60;
                EnvironmentFile = cfg.storage.environmentFile;
                LoadCredential = [
                  "access-key:${storageKeyState}/access-key"
                  "secret-key:${storageKeyState}/secret-key"
                ];
                ExecStart = lib.getExe setupStorage;
              };
            };

            # It runs again, soon at first and then each ten minutes, until
            # every member of the farm has its role.
            nix-farm-storage-join = {
              description = "Join the members of the farm that did not answer before";
              wantedBy = [ "multi-user.target" ];
              after = [ "nix-farm-storage-setup.service" ];
              requires = [ "nix-farm-storage-setup.service" ];
              unitConfig.StartLimitIntervalSec = 0;
              serviceConfig = {
                Type = "exec";
                EnvironmentFile = cfg.storage.environmentFile;
                LoadCredential = [
                  "access-key:${storageKeyState}/access-key"
                  "secret-key:${storageKeyState}/secret-key"
                ];
                ExecStart = lib.getExe convergeStorage;
                SuccessExitStatus = memberAbsent;
                RestartForceExitStatus = memberAbsent;
                Restart = "on-failure";
                RestartSec = 5;
                RestartSteps = 8;
                RestartMaxDelaySec = 600;
              };
            };
          };
        };
      })

      (mkIf agent {
        services.nixbot-agent = {
          enable = true;
          inherit (cfg) name;
          serverHost = address cfg.schedulerHost;
          serverPort = ports.agents;
          tls = {
            certFile = "${runtime}/client.crt";
            keyFile = "${runtime}/client.key";
            caFile = "${runtime}/ca.crt";
          };
          evalMaxMemorySize = evaluationWorkerMemoryMib;
          evalWorkerCount = lib.max 1 (
            config.system.nixBuilds.evaluationMemoryMib / evaluationWorkerMemoryMib - 1
          );
        };

        users.users.nixbot-agent.extraGroups = [ group ];

        systemd.services.nixbot-agent = {
          after = [ "nix-farm-certificates.service" ];
          requires = [ "nix-farm-certificates.service" ];
          serviceConfig = {
            Slice = "builds.slice";
            MemoryMax = "${toString config.system.nixBuilds.evaluationMemoryMib}M";
            MemorySwapMax = "${toString config.system.nixBuilds.evaluationMemoryMib}M";
          };
        };
      })

      (mkIf agentService {
        services.nixbot = {
          agents = {
            enable = true;
            port = ports.agents;
            tls = {
              certFile = "${runtime}/worker.crt";
              keyFile = "${runtime}/worker.key";
              clientCaFile = "${runtime}/ca.crt";
            };
            clientNames = [ "ci-*" ];
          };
          buildStore.url = cfg.storeUrl;
        };

        users.users.nixbot.extraGroups = [ group ];

        systemd.services.nixbot = {
          after = [ "nix-farm-certificates.service" ];
          requires = [ "nix-farm-certificates.service" ];
        };
      })
    ]
  );
}
