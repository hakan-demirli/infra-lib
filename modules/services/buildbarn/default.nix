{
  config,
  lib,
  pkgs,
  host ? null,
  cluster ? null,
  ...
}:
let
  inherit (lib) mkIf mkOption types;

  cfg = config.services.cluster-buildbarn;
  ports = import ../../lib/buildbarn-ports.nix;
  exporterPorts = import ../../lib/exporter-ports.nix;
  hardware = import ../../lib/hardware.nix;
  buildbarn = import ./config.nix { inherit lib; };
  packages = pkgs.callPackage ./packages.nix { };

  clusterId =
    if host == null || cluster == null then null else cluster.hostToCluster.${host.id} or null;
  remoteExecution =
    if clusterId == null then null else cluster.clusters.${clusterId}.remote_execution or null;
  workerSpec = if host == null then null else host.remote_execution_worker or null;
  affinityWorkers =
    if remoteExecution == null then
      { }
    else
      lib.filterAttrs (
        hid: h:
        (cluster.hostToCluster.${hid} or null) == clusterId
        && (h.remote_execution_worker or null) != null
        && h.remote_execution_worker.affinity
      ) cluster.hosts;
  fromInventory = default: value: if remoteExecution == null then default else value;

  stateDirectory = "/var/lib/buildbarn";
  storageDirectory = "${stateDirectory}/storage";
  workerDirectory = "${stateDirectory}/worker";
  homesFile = "${stateDirectory}/router/homes.json";
  impermanenceEnabled = host != null && (host.impermanence.enable or false);

  anyRole = cfg.storage.enable || cfg.frontend.enable || cfg.scheduler.enable || cfg.worker.enable;

  address = host: if cfg.domain == null then host else "${host}.${cfg.domain}";
  storageAddresses = map address cfg.storageHosts;

  writeConfig = name: value: pkgs.writeText "buildbarn-${name}.json" (builtins.toJSON value);

  runnerPools = [
    {
      pool = "shared";
      slots = cfg.worker.slots;
      properties = { };
      affinity = false;
    }
  ]
  ++ lib.optional cfg.worker.affinity.enable {
    pool = "affinity";
    inherit (cfg.worker.affinity) slots;
    properties.host = cfg.worker.name;
    affinity = true;
  };
  runners = lib.concatMap (
    runnerPool:
    lib.genList (
      slot:
      let
        unit = "buildbarn-runner-${runnerPool.pool}-${toString slot}";
        socket = "/run/${unit}/runner.sock";
      in
      {
        inherit (runnerPool) pool properties affinity;
        inherit slot unit socket;
        config = writeConfig unit (
          buildbarn.runner {
            directory = workerDirectory;
            runnerSocket = socket;
          }
        );
      }
    ) runnerPool.slots
  ) runnerPools;
  runnerUnits = map (runner: "${runner.unit}.service") runners;

  service =
    {
      description,
      command,
      after ? [ ],
      requires ? [ ],
      wants ? [ ],
      serviceConfig ? { },
    }:
    {
      inherit description requires;
      after = [ "network-online.target" ] ++ after;
      wants = [ "network-online.target" ] ++ wants;
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = command;
        User = "buildbarn";
        Group = "buildbarn";
        Slice = "buildbarn.slice";
        Restart = "always";
        RestartSec = 5;
        LimitNOFILE = 1048576;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
      }
      // serviceConfig;
    };

  persistedDirectory = directory: {
    inherit directory;
    user = "buildbarn";
    group = "buildbarn";
    mode = "0700";
  };
in
{
  options.services.cluster-buildbarn = {
    storageHosts = mkOption {
      type = types.listOf types.str;
      default = fromInventory [ ] remoteExecution.storage;
      description = "Hosts that run bb_storage. With two hosts, each blob is on both.";
    };

    schedulerHost = mkOption {
      type = types.nullOr types.str;
      default = fromInventory null remoteExecution.scheduler;
      description = "Host that runs bb_scheduler and the affinity router.";
    };

    affinityStateDirectory = mkOption {
      type = types.str;
      readOnly = true;
      default = "${stateDirectory}/affinity";
      description = ''
        Directory on the workers where affinity actions keep their state, for
        example the root of rustc incremental directories.
      '';
    };

    cpuWeight = mkOption {
      type = types.ints.between 1 10000;
      default = 100;
      description = "CPU weight of buildbarn.slice against system.slice and user.slice.";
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

    persistentRoot = mkOption {
      type = types.str;
      default = "/persist/system";
      description = "Impermanence root that keeps the CAS, the router state and the affinity state.";
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Open the service ports on every interface. Inventory clusters open
        them on the tailnet through network.services instead.
      '';
    };

    frontend.enable = mkOption {
      type = types.bool;
      default = remoteExecution != null;
      description = "Run a stateless frontend on port ${toString ports.frontend} for clients on this host.";
    };

    storage = {
      enable = mkOption {
        type = types.bool;
        default = host != null && lib.elem host.id cfg.storageHosts;
        description = "Run bb_storage with a local CAS and action cache.";
      };
      sizeGiB = mkOption {
        type = types.ints.positive;
        default = fromInventory 64 remoteExecution.storage_size_gib;
        description = "Size of the CAS.";
      };
    };

    scheduler = {
      enable = mkOption {
        type = types.bool;
        default = host != null && cfg.schedulerHost == host.id;
        description = "Run bb_scheduler and the affinity router.";
      };
      affinityHosts = mkOption {
        type = types.attrsOf types.ints.positive;
        default = lib.mapAttrs (_: h: hardware.logicalCpus h.hardware) affinityWorkers;
        description = "Worker hosts that take affinity actions, with their logical CPU count.";
      };
      moveAbove = mkOption {
        type = types.number;
        default = fromInventory 1.5 remoteExecution.affinity.move_above;
        description = "Load per thread above which an affinity key may move to another host.";
      };
      moveBelow = mkOption {
        type = types.number;
        default = fromInventory 0.5 remoteExecution.affinity.move_below;
        description = "Load per thread below which a host may take a moved affinity key.";
      };
    };

    worker = {
      enable = mkOption {
        type = types.bool;
        default = workerSpec != null;
        description = "Run bb_worker and one bb_runner for each slot.";
      };
      name = mkOption {
        type = types.str;
        default = if host == null then config.networking.hostName else host.id;
        description = ''
          Value of the host platform property of affinity actions on this
          worker. The router also uses it as the address of the worker's
          node_exporter.
        '';
      };
      slots = mkOption {
        type = types.ints.positive;
        default =
          if workerSpec != null && workerSpec.slots != null then
            workerSpec.slots
          else if host != null then
            hardware.logicalCpus host.hardware
          else
            1;
        description = "Actions that run at the same time on this worker.";
      };
      actionMemoryGiB = mkOption (
        {
          type = types.ints.positive;
          description = ''
            Memory that one action cannot exceed. An action can also use
            this amount of swap. An action over the limit is killed; the
            other actions continue.
          '';
        }
        // lib.optionalAttrs (remoteExecution != null) { default = remoteExecution.action_memory_gib; }
      );
      cacheGiB = mkOption {
        type = types.ints.positive;
        default = if workerSpec == null then 8 else workerSpec.cache_gib;
        description = "Size of the local cache of action input files.";
      };
      affinity = {
        enable = mkOption {
          type = types.bool;
          default = workerSpec != null && workerSpec.affinity;
          description = "Take affinity actions, which keep state on this host.";
        };
        slots = mkOption {
          type = types.ints.positive;
          default = fromInventory 2 remoteExecution.affinity.slots_per_worker;
          description = "Affinity actions that run at the same time on this worker.";
        };
        stateMaxAgeDays = mkOption {
          type = types.ints.positive;
          default = fromInventory 14 remoteExecution.affinity.state_max_age_days;
          description = "Days after which affinity state that no action used is deleted.";
        };
      };
    };
  };

  imports = [
    ../../system/origin-loader
    ../../system/builds-slice.nix
  ];

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion =
            remoteExecution == null
            || !cfg.scheduler.enable
            || (
              (config.cluster.services.buildbarn-scheduler.port or null) == ports.schedulerClients
              && (config.cluster.services.buildbarn-scheduler-workers.port or null) == ports.schedulerWorkers
            );
          message = "The scheduler host needs the cluster services buildbarn-scheduler (port ${toString ports.schedulerClients}) and buildbarn-scheduler-workers (port ${toString ports.schedulerWorkers}).";
        }
        {
          assertion =
            remoteExecution == null
            || !cfg.storage.enable
            || (config.cluster.services.buildbarn-storage.port or null) == ports.storage;
          message = "Storage hosts need the cluster service buildbarn-storage (port ${toString ports.storage}).";
        }
        {
          assertion = !anyRole || (cfg.schedulerHost != null && cfg.storageHosts != [ ]);
          message = "services.cluster-buildbarn needs schedulerHost and storageHosts.";
        }
        {
          assertion = lib.length cfg.storageHosts <= 2;
          message = "services.cluster-buildbarn.storageHosts lists more than two hosts; Buildbarn mirrors at most two.";
        }
        {
          assertion = !cfg.scheduler.enable || cfg.frontend.enable;
          message = "services.cluster-buildbarn.scheduler needs the frontend on the same host: the router reads commands through it.";
        }
        {
          assertion = !cfg.scheduler.enable || cfg.scheduler.affinityHosts != { };
          message = "services.cluster-buildbarn.scheduler needs at least one worker host in affinityHosts.";
        }
        {
          assertion = cfg.scheduler.moveBelow < cfg.scheduler.moveAbove;
          message = "services.cluster-buildbarn.scheduler.moveBelow must be lower than moveAbove.";
        }
      ];
    }

    (mkIf anyRole (
      lib.mkMerge [
        {
          users.users.buildbarn = {
            isSystemUser = true;
            group = "buildbarn";
            description = "Buildbarn";
          };
          users.groups.buildbarn = { };

          systemd.slices.buildbarn = {
            description = "Buildbarn";
            sliceConfig.CPUWeight = cfg.cpuWeight;
          };

          networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall (
            lib.optional cfg.storage.enable ports.storage
            ++ lib.optional cfg.frontend.enable ports.frontend
            ++ lib.optionals cfg.scheduler.enable [
              ports.schedulerClients
              ports.schedulerWorkers
            ]
          );
        }
        (lib.optionalAttrs impermanenceEnabled {
          environment.persistence.${cfg.persistentRoot}.directories =
            lib.optional cfg.storage.enable (persistedDirectory storageDirectory)
            ++ lib.optional cfg.scheduler.enable (persistedDirectory (dirOf homesFile))
            ++ lib.optional cfg.worker.affinity.enable (persistedDirectory cfg.affinityStateDirectory);
        })
      ]
    ))

    (mkIf cfg.storage.enable {
      systemd.services.buildbarn-storage = service {
        description = "Buildbarn storage";
        command = "${packages.storage}/bin/bb_storage ${
          writeConfig "storage" (
            buildbarn.storage {
              directory = storageDirectory;
              inherit (cfg.storage) sizeGiB;
            }
          )
        }";
        serviceConfig = {
          StateDirectory = [
            "buildbarn/storage"
          ]
          ++ lib.concatMap (store: [
            "buildbarn/storage/${store}"
            "buildbarn/storage/${store}/persistent_state"
          ]) buildbarn.storeDirectories;
          StateDirectoryMode = "0700";
        };
      };
    })

    (mkIf cfg.frontend.enable {
      systemd.services.buildbarn-frontend = service {
        description = "Buildbarn frontend";
        command = "${packages.storage}/bin/bb_storage ${
          writeConfig "frontend" (
            buildbarn.frontend {
              storageHosts = storageAddresses;
              schedulerHost = address cfg.schedulerHost;
            }
          )
        }";
      };
    })

    (mkIf cfg.scheduler.enable {
      systemd.services = {
        buildbarn-scheduler = service {
          description = "Buildbarn scheduler";
          command = "${packages.remoteExecution}/bin/bb_scheduler ${
            writeConfig "scheduler" (buildbarn.scheduler { storageHosts = storageAddresses; })
          }";
          after = [ "buildbarn-router.service" ];
          wants = [ "buildbarn-router.service" ];
        };

        buildbarn-router = service {
          description = "Buildbarn affinity router";
          command = lib.escapeShellArgs [
            (lib.getExe packages.affinityRouter)
            "-listen"
            "127.0.0.1:${toString ports.router}"
            "-cas"
            "127.0.0.1:${toString ports.frontend}"
            "-hosts"
            (lib.concatStringsSep "," (
              lib.mapAttrsToList (name: threads: "${name}=${toString threads}") cfg.scheduler.affinityHosts
            ))
            "-domain"
            (if cfg.domain == null then "" else cfg.domain)
            "-exporter-port"
            (toString exporterPorts.node)
            "-state"
            homesFile
            "-move-above"
            (toString cfg.scheduler.moveAbove)
            "-move-below"
            (toString cfg.scheduler.moveBelow)
          ];
          after = [ "buildbarn-frontend.service" ];
          serviceConfig.StateDirectory = "buildbarn/router";
        };
      };
    })

    (mkIf cfg.worker.enable {
      system.originLoader.enable = true;
      system.buildsSlice.enable = true;

      systemd.services = {
        buildbarn-worker = service {
          description = "Buildbarn worker";
          command = "${packages.remoteExecution}/bin/bb_worker ${
            writeConfig "worker" (
              buildbarn.worker {
                storageHosts = storageAddresses;
                schedulerHost = address cfg.schedulerHost;
                directory = workerDirectory;
                workerName = cfg.worker.name;
                inherit (cfg.worker) cacheGiB;
                runners = map (runner: {
                  inherit (runner)
                    socket
                    properties
                    pool
                    slot
                    ;
                }) runners;
              }
            )
          }";
          after = runnerUnits;
          requires = runnerUnits;
          serviceConfig = {
            ExecStartPre = "${pkgs.findutils}/bin/find ${workerDirectory}/build -mindepth 1 -delete";
            StateDirectory = [
              "buildbarn/worker"
              "buildbarn/worker/build"
              "buildbarn/worker/cache"
            ];
          };
        };

        buildbarn-affinity-gc = mkIf cfg.worker.affinity.enable {
          description = "Delete Buildbarn affinity state that no action used";
          serviceConfig = {
            Type = "oneshot";
            User = "buildbarn";
            Group = "buildbarn";
          };
          script = ''
            find ${cfg.affinityStateDirectory} -mindepth 1 -type f -mtime +${toString cfg.worker.affinity.stateMaxAgeDays} -delete
            find ${cfg.affinityStateDirectory} -mindepth 1 -type d -empty -delete
          '';
        };
      }
      // lib.listToAttrs (
        map (
          runner:
          lib.nameValuePair runner.unit (service {
            description = "Buildbarn runner ${toString runner.slot} of the ${runner.pool} pool";
            command = "${packages.remoteExecution}/bin/bb_runner ${runner.config}";
            after = [ "origin-loader.service" ];
            requires = [ "origin-loader.service" ];
            serviceConfig = {
              Slice = "builds.slice";
              CPUWeight = 100;
              MemoryMax = "${toString cfg.worker.actionMemoryGiB}G";
              MemorySwapMax = "${toString cfg.worker.actionMemoryGiB}G";
              OOMPolicy = "continue";
              RuntimeDirectory = runner.unit;
              TemporaryFileSystem = [
                "/nix/store:ro"
                "/bin:ro"
                "/usr/bin:ro"
              ];
              BindReadOnlyPaths = [
                "${packages.remoteExecution}"
                "${runner.config}"
                "${packages.runnerUserland}/bin:/bin"
                "${packages.runnerUserland}/bin/env:/usr/bin/env"
              ];
              StateDirectory = [
                "buildbarn/worker"
                "buildbarn/worker/build"
              ]
              ++ lib.optional runner.affinity "buildbarn/affinity";
            };
          })
        ) runners
      );

      systemd.timers.buildbarn-affinity-gc = mkIf cfg.worker.affinity.enable {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "daily";
          Persistent = true;
          RandomizedDelaySec = "1h";
        };
      };
    })
  ];
}
