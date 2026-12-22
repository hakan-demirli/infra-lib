{
  config,
  lib,
  pkgs,
  host ? null,
  cluster ? null,
  ...
}:
let
  cfg = config.services.slurm-cluster;
  ports = import ../lib/slurm-ports.nix;
  hasMungeSecret = lib.hasAttrByPath [ "sops" "secrets" "munge-key" ] config;
  clusterId =
    if host == null || cluster == null then null else (cluster.hostToCluster.${host.id} or null);
  clusterRec = if clusterId == null then null else (cluster.clusters.${clusterId} or null);
  scheduler = if clusterRec == null then null else clusterRec.scheduler;
  controllers = if scheduler == null then [ ] else scheduler.controllers;
  partitionSpecs = if scheduler == null then { } else scheduler.partitions;
  partitionHosts = lib.unique (
    lib.concatMap (partition: partition.nodes) (lib.attrValues partitionSpecs)
  );
  isMaster = host != null && lib.elem host.id controllers;
  isCompute = host != null && lib.elem host.id partitionHosts;
  masterHostname = if controllers == [ ] then "" else lib.head controllers;
  accountingDatabase = "slurm_acct_db";
  accountingDatabaseSocket = "/run/mysqld/mysqld.sock";
  accountingBufferPoolMib = lib.min 4096 (host.hardware.ram_mib / 4);
  tailnetUnits = lib.optional (
    config.services.tailscale.enable && config.services.tailscale.authKeyFile != null
  ) "tailscaled-autoconnect.service";

  nodeAttrsFor =
    hostId:
    let
      node = cluster.hosts.${hostId};
    in
    {
      hostName = hostId;
      sockets = node.hardware.cpu_sockets;
      coresPerSocket = node.hardware.cpu_cores_per_socket;
      threadsPerCore = node.hardware.cpu_threads_per_core;
      realMemoryMib =
        node.hardware.ram_mib
        - node.system_reserved.memory_mib
        - (
          if node.nix_builds == null then
            0
          else
            node.nix_builds.memory_mib
            + (
              let
                evaluation = node.nix_builds.evaluation_memory_mib or null;
              in
              if evaluation == null then 0 else evaluation
            )
        );
      features = node.slurm_features;
      gres = node.slurm_gres;
      weight = node.slurm_weight;
    };
  clusterNodes = if clusterRec == null then [ ] else map nodeAttrsFor partitionHosts;
  partitions = lib.mapAttrs (_: partition: {
    inherit (partition) nodes default gres;
    maxTime = partition.max_time;
  }) partitionSpecs;

  fallbackMungeKey = "INSECURE-TEST-KEY-NOT-FOR-PRODUCTION-cluster-config-vm-fallback-${
    lib.concatStrings (lib.genList (_: "X") 64)
  }";
  nodeLine =
    node:
    lib.concatStringsSep " " (
      [
        node.hostName
        "Sockets=${toString node.sockets}"
        "CoresPerSocket=${toString node.coresPerSocket}"
        "ThreadsPerCore=${toString node.threadsPerCore}"
        "RealMemory=${toString node.realMemoryMib}"
      ]
      ++ lib.optional (node.features != [ ]) "Feature=${lib.concatStringsSep "," node.features}"
      ++ lib.optional (node.gres != [ ]) "Gres=${lib.concatStringsSep "," node.gres}"
      ++ [
        "Weight=${toString node.weight}"
        "State=UNKNOWN"
      ]
    );
  nodeNameList = map nodeLine clusterNodes;
  nodeNames = map (node: node.hostName) clusterNodes;
  partitionLine =
    name: partition:
    lib.concatStringsSep " " (
      [
        name
        "Nodes=${lib.concatStringsSep "," partition.nodes}"
        "Default=${if partition.default then "YES" else "NO"}"
        "MaxTime=${partition.maxTime}"
      ]
      ++ lib.optional (partition.gres != null) "Gres=${partition.gres}"
      ++ [ "State=UP" ]
    );
  # The builds of the Nix farm run in rooms: jobs of root in a partition of
  # their own, each with the memory and the CPUs that the scheduler of the
  # farm asks for. Slurm then knows all the memory and all the CPUs that are
  # in use, and a room that the farm gives back is free for other jobs.
  roomsPartition = "nix-builds";
  roomJob = "nix-room";
  hasNixBuilds = name: (cluster.hosts.${name}.nix_builds or null) != null;
  roomNodes = lib.filter hasNixBuilds nodeNames;
  roomHost = isCompute && hasNixBuilds host.id;
  # The commands of the system know the configuration of the cluster.
  commands = "/run/current-system/sw/bin";
  # Above the memory of its builds, the job of a room has 64 MiB for the
  # program of the room and a 64th part for the processes that wait for the
  # builds: the smallest build has 256 MiB. This is the most that the builds
  # of one room can have on a node.
  roomMemoryMostMib = realMemoryMib: (realMemoryMib - 64) * 64 / 65;
  openRoom = pkgs.writeShellApplication {
    name = "nix-farm-slurm-open-room";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      mib=$1 cpus=$2 nodes=$3
      # Slurm takes one of the nodes when the others are out.
      exclude=$(comm -23 \
        <(${commands}/sinfo --noheader --Node --partition=${roomsPartition} --format=%N | sort -u) \
        <(tr ',' '\n' <<< "$nodes" | sort -u) | paste -sd, -)
      job=$(${commands}/sbatch --parsable --partition=${roomsPartition} --job-name=${roomJob} \
        --nodes=1 --ntasks=1 --cpus-per-task="$cpus" --mem="$((mib + 64 + mib / 64))" \
        ''${exclude:+--exclude="$exclude"} --chdir=/ --output=/dev/null --error=/dev/null \
        --wrap "exec ${commands}/${roomJobProgram} $((mib * 1048576)) $cpus")
      echo "''${job%%;*}"
    '';
  };
  closeRoom = pkgs.writeShellApplication {
    name = "nix-farm-slurm-close-room";
    text = ''
      if [[ $(${commands}/squeue --all --noheader --jobs="$1" --format=%j 2> /dev/null) == "${roomJob}" ]]; then
        ${commands}/scancel "$1"
      fi
    '';
  };
  listRooms = pkgs.writeShellApplication {
    name = "nix-farm-slurm-list-rooms";
    text = ''
      ${commands}/squeue --all --noheader --partition=${roomsPartition} --name=${roomJob} --format=%i
    '';
  };
  # A scheduler that starts knows no room that waits for a node.
  forgetRooms = pkgs.writeShellApplication {
    name = "nix-farm-slurm-forget-rooms";
    text = ''
      ${commands}/scancel --partition=${roomsPartition} --name=${roomJob} --state=PENDING || true
    '';
  };
  # The job of a room. Slurm limits the memory of a job in the control group
  # of the job, which is above the one of this step and has no process of
  # its own.
  roomJobProgram = "nix-builds-slurm-room";
  roomJobScript = pkgs.writeShellApplication {
    name = roomJobProgram;
    runtimeInputs = [ pkgs.gnused ];
    text = ''
      cgroup=$(sed -n 's/^0:://p' /proc/self/cgroup)
      exec ${commands}/systemd-cat --identifier=nix-build-room \
        ${commands}/nix-build-room "$SLURM_JOB_ID" "$1" "$2" "/sys/fs/cgroup''${cgroup%%/step_*}"
    '';
  };
  # Slurm runs it on the node when a job is over, also a job that it killed
  # without a word to the room. Slurm takes a node out of the cluster when
  # this fails.
  roomEpilogName = "nix-builds-slurm-epilog";
  roomEpilog = pkgs.writeShellScriptBin roomEpilogName ''
    PATH=${commands}
    export PATH
    if [ -x ${commands}/nix-build-room-end ]; then
      ${commands}/nix-build-room-end "''${SLURM_JOB_ID:-0}" || true
    fi
    exit 0
  '';

  partitionNameList =
    lib.mapAttrsToList partitionLine partitions
    ++ lib.optional (roomNodes != [ ]) (
      lib.concatStringsSep " " [
        roomsPartition
        "Nodes=${lib.concatStringsSep "," roomNodes}"
        "Default=NO"
        "MaxTime=INFINITE"
        "Hidden=YES"
        "AllowGroups=root"
        "State=UP"
      ]
    );
in
{
  imports = [
    ./munge-sops.nix
    ../system/nix-builds.nix
  ];

  options.services.slurm-cluster = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable SLURM cluster participation (master and/or node)";
    };
    adoptSshSessions = lib.mkOption {
      type = lib.types.bool;
      default = !isMaster;
      description = ''
        Enable pam_slurm_adopt on this host: SSH sessions are accepted only
        when the connecting user has an active slurm allocation on this
        host, and the session is adopted into the job's cgroup. Members of
        `wheel` (admin) bypass.

        Default: true on compute (isMaster = false), false on the master
        (which doesn't run user jobs).
      '';
    };
    allowInsecureTestKey = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Allow the deterministic MUNGE key in isolated tests only.";
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = cfg.enable || (cfg.adoptSshSessions == !isMaster && !cfg.allowInsecureTestKey);
          message = "services.slurm-cluster payload is configured while enable=false.";
        }
      ];
    }

    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = clusterRec != null && scheduler.kind == "slurm";
          message = "services.slurm-cluster requires the host to belong to an inventory cluster with scheduler.kind=slurm";
        }
        {
          assertion = lib.length controllers == 1;
          message = "services.slurm-cluster currently requires exactly one inventory scheduler controller";
        }
        {
          assertion = isMaster || isCompute;
          message = "services.slurm-cluster is enabled on host '${
            if host == null then "<unknown>" else host.id
          }' which is neither a controller nor a partition node";
        }
        {
          assertion = clusterNodes != [ ];
          message = "services.slurm-cluster requires at least one inventory partition node";
        }
        {
          assertion = partitions != { };
          message = "services.slurm-cluster requires at least one inventory partition";
        }
        {
          assertion = lib.all (partition: lib.all (node: lib.elem node nodeNames) partition.nodes) (
            lib.attrValues partitions
          );
          message = "services.slurm-cluster inventory partition nodes must all exist in the generated node set";
        }
        {
          assertion = lib.length (lib.filter (partition: partition.default) (lib.attrValues partitions)) == 1;
          message = "services.slurm-cluster inventory requires exactly one default partition";
        }
        {
          assertion = hasMungeSecret || cfg.allowInsecureTestKey;
          message = "services.slurm-cluster requires sops.secrets.munge-key; the deterministic key is test-only.";
        }
        {
          assertion = host == null || (host.state or null) != "provisioned" || hasMungeSecret;
          message = "services.slurm-cluster forbids the insecure test MUNGE key on provisioned hosts.";
        }
      ];

      system.nixBuilds = lib.mkMerge [
        # A room of this node has no more than Slurm gives jobs on the node.
        (lib.mkIf roomHost (
          let
            node = nodeAttrsFor host.id;
          in
          {
            roomMemoryMostMib = roomMemoryMostMib node.realMemoryMib;
            roomCpusMost = node.sockets * node.coresPerSocket * node.threadsPerCore;
          }
        ))
        # The controller asks Slurm for the rooms.
        (lib.mkIf (isMaster && roomNodes != [ ]) {
          roomManager = {
            open = lib.getExe openRoom;
            close = lib.getExe closeRoom;
            list = lib.getExe listRooms;
            forget = lib.getExe forgetRooms;
          };
        })
      ];

      environment.systemPackages =
        lib.optional (isCompute && roomNodes != [ ]) roomEpilog ++ lib.optional roomHost roomJobScript;

      services = {
        timesyncd.enable = true;
        munge.enable = true;

        slurm = {
          server.enable = isMaster;
          client.enable = isCompute;
          dbdserver = lib.mkIf isMaster {
            enable = true;
            extraConfig = ''
              DbdPort=${toString ports.accounting}
              StorageHost=unix:${accountingDatabaseSocket}
              StorageLoc=${accountingDatabase}
            '';
          };
          controlMachine = masterHostname;
          clusterName = if clusterRec == null then "" else clusterRec.id;
          procTrackType = "proctrack/cgroup";

          extraCgroupConfig = ''
            ConstrainCores=yes
            ConstrainRAMSpace=yes
            ConstrainSwapSpace=yes
            AllowedSwapSpace=0
          '';

          nodeName = nodeNameList;

          partitionName = partitionNameList;

          extraConfig = ''
            AuthType=auth/munge
            CryptoType=crypto/munge
            ReturnToService=2
            SlurmctldPort=${toString ports.controller}
            SlurmdPort=${toString ports.node}
            SrunPortRange=${ports.srun}
            AccountingStorageType=accounting_storage/slurmdbd
            AccountingStorageHost=${masterHostname}
            AccountingStoragePort=${toString ports.accounting}
            JobAcctGatherType=jobacct_gather/cgroup
            TaskPlugin=task/cgroup,task/affinity
            PrologFlags=Contain
          ''
          + lib.optionalString (roomNodes != [ ]) ''
            Epilog=${commands}/${roomEpilogName}
          '';
        };

        mysql = lib.mkIf isMaster {
          enable = true;
          package = pkgs.mariadb;
          ensureDatabases = [ accountingDatabase ];
          ensureUsers = [
            {
              name = config.services.slurm.user;
              ensurePermissions."${accountingDatabase}.*" = "ALL PRIVILEGES";
            }
          ];
          # slurmdbd logs an error below these InnoDB values and stops on a snapshot isolation conflict.
          settings.mysqld = {
            skip-networking = true;
            innodb_buffer_pool_size = "${toString accountingBufferPoolMib}M";
            innodb_lock_wait_timeout = 900;
            innodb_snapshot_isolation = false;
          };
        };
      };

      systemd.services.slurmd = lib.mkIf isCompute {
        requires = [ "munged.service" ];
        wants = tailnetUnits;
        after = [ "munged.service" ] ++ tailnetUnits;
      };

      systemd.services.slurmctld = lib.mkIf isMaster {
        wants = [ "slurmdbd.service" ];
        after = [ "slurmdbd.service" ];
        # slurmdbd sends no readiness notification, and slurmctld exits while slurmdbd converts its database after an upgrade.
        serviceConfig = {
          Restart = "on-failure";
          RestartSec = "10s";
        };
      };

      environment.etc."munge/munge.key" = lib.mkIf (!hasMungeSecret && cfg.allowInsecureTestKey) {
        text = fallbackMungeKey;
        mode = "0400";
        user = "munge";
        group = "munge";
      };

      users.users.slurm = {
        isSystemUser = true;
        group = "slurm";
      };
      users.groups.slurm = { };

      security.pam.services.sshd.rules.account = lib.mkIf cfg.adoptSshSessions {
        "wheel-bypass" = {
          enable = true;
          control = "sufficient";
          modulePath = "${pkgs.linux-pam}/lib/security/pam_succeed_if.so";
          args = [
            "quiet"
            "user"
            "ingroup"
            "wheel"
          ];
          order = 9000;
        };
        "slurm-adopt" = {
          enable = true;
          control = "required";
          modulePath = "${pkgs.slurm}/lib/security/pam_slurm_adopt.so";
          args = [
            "action_no_jobs=deny"
            "action_unknown=deny"
            "action_adopt_failure=deny"
          ];
          order = 9001;
        };
      };
    })
  ];
}
