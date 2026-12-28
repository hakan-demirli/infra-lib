{
  pkgs,
  self,
  inputs,
}:
let
  inherit (pkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;

  evalModuleOn =
    host: module: extraModule:
    (inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {
        inherit inputs host;
        cluster = null;
      };
      modules = [
        inputs.impermanence.nixosModules.impermanence
        (self + "/modules/system/persistent-dirs.nix")
        (self + module)
        {
          boot.isContainer = true;
          system.stateVersion = "26.05";
        }
        extraModule
      ];
    }).config;
  evalModule = evalModuleOn null;

  hasFailure =
    needle: evaluated:
    lib.any (
      assertion: !assertion.assertion && lib.hasInfix needle assertion.message
    ) evaluated.assertions;

  hostIdentity = evalModule "/modules/common/host-identity.nix" {
    cluster.host.id = "inventory-host";
  };
  base = evalModule "/modules/system/base.nix" { };
  baseWithSwap = evalModule "/modules/system/base.nix" {
    swapDevices = [ { device = "/dev/disk/by-partlabel/swap"; } ];
  };
  bluetooth = evalModule "/modules/system/bluetooth.nix" { };
  bluetoothSleepState = bluetooth.systemd.services.bluetooth-sleep-state;
  bluetoothStateTool = lib.removeSuffix " save" bluetoothSleepState.serviceConfig.ExecStart;
  fpga = evalModule "/modules/system/fpga" {
    hardware.fpga = {
      enable = true;
      devices.v80 = {
        kind = "amd-alveo-v80";
        pciAddress = "0000:01:00.0";
        parentPciAddress = "0000:00:01.1";
      };
    };
  };
  fpgaGuard = fpga.systemd.services.fpga-v80-power-guard;
  fpgaAmi = fpga.systemd.services.fpga-v80-ami;
  fpgaAutoLoad = evalModule "/modules/system/fpga" {
    hardware.fpga = {
      enable = true;
      amdAlveoV80.autoLoad = true;
      devices.v80 = {
        kind = "amd-alveo-v80";
        pciAddress = "0000:01:00.0";
        parentPciAddress = "0000:00:01.1";
      };
    };
  };
  fpgaEnabledWithoutDevices = evalModule "/modules/system/fpga" {
    hardware.fpga.enable = true;
  };
  fpgaDisabledWithDevice = evalModule "/modules/system/fpga" {
    hardware.fpga.devices.v80 = {
      kind = "amd-alveo-v80";
      pciAddress = "0000:01:00.0";
      parentPciAddress = "0000:00:01.1";
    };
  };
  tailscaleAuth = evalModule "/modules/services/tailscale.nix" {
    imports = [ inputs.sops-nix.nixosModules.sops ];
    networking.useHostResolvConf = lib.mkForce false;
    services.tailscale = {
      loginServerHost = "headscale.example";
      useAuthKey = false;
      authKeyFile = "/run/keys/tailscale";
      authKeyParameters.ephemeral = true;
    };
  };
  tailscaleAutoconnect = tailscaleAuth.systemd.services.tailscaled-autoconnect;
  tailscaleExitNode = evalModule "/modules/services/tailscale.nix" {
    imports = [ inputs.sops-nix.nixosModules.sops ];
    networking.useHostResolvConf = lib.mkForce false;
    services.tailscale = {
      loginServerHost = "headscale.example";
      useAuthKey = false;
      advertiseExitNode = true;
    };
  };
  tailscalePeerRelay =
    evalModuleOn
      {
        tailnet_peer_relay = {
          port = 443;
          public_ipv4 = "192.0.2.10";
        };
      }
      "/modules/services/tailscale.nix"
      {
        imports = [ inputs.sops-nix.nixosModules.sops ];
        networking.useHostResolvConf = lib.mkForce false;
        services = {
          caddy.enable = true;
          tailscale = {
            loginServerHost = "headscale.example";
            useAuthKey = false;
          };
        };
      };
  firewallOutsideTailnet = {
    networking.firewall = {
      allowedTCPPorts = [ 22 ];
      allowedUDPPortRanges = [
        {
          from = 60000;
          to = 60010;
        }
      ];
      interfaces = {
        tailscale0.allowedTCPPorts = [ 9100 ];
        eth0.allowedUDPPorts = [ 443 ];
      };
    };
  };
  tailnetOnlyPorts = evalModule "/modules/common/tailnet-only-ports.nix" firewallOutsideTailnet;
  ociHost = {
    id = "oci-host";
    oci = {
      region = "eu-zurich-1";
      security_list = "ocid1.securitylist.oc1.eu-zurich-1.example";
      vcn_cidr = "10.0.0.0/16";
    };
  };
  ociSecurityList =
    evalModuleOn ociHost "/modules/common/oci-security-list.nix"
      firewallOutsideTailnet;
  ociSecurityListWithFailedAssertion = evalModuleOn ociHost "/modules/common/oci-security-list.nix" {
    assertions = [
      {
        assertion = false;
        message = "test assertion";
      }
    ];
  };
  ociSecurityListWithoutOci = evalModule "/modules/common/oci-security-list.nix" { };
  ociRule =
    description: rule:
    {
      description = "Managed by NixOS: ${description}";
      sourceType = "CIDR_BLOCK";
      isStateless = false;
    }
    // rule;
  ociPortRule =
    protocol: options: min: max:
    ociRule "networking.firewall of oci-host" {
      inherit protocol;
      source = "0.0.0.0/0";
      ${options}.destinationPortRange = { inherit min max; };
    };
  tailscaleStaticEndpointsWithoutRelay = evalModule "/modules/services/tailscale.nix" {
    imports = [ inputs.sops-nix.nixosModules.sops ];
    networking.useHostResolvConf = lib.mkForce false;
    services.tailscale = {
      loginServerHost = "headscale.example";
      useAuthKey = false;
      relayServerStaticEndpoints = [ "192.0.2.10:443" ];
    };
  };
  mungeSops = evalModule "/modules/services/munge-sops.nix" (
    { lib, ... }:
    {
      options.sops.secrets = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule {
            options.path = lib.mkOption { type = lib.types.str; };
          }
        );
        default = { };
      };
      config = {
        services.munge.enable = true;
        sops.secrets."munge-key".path = "/run/secrets/munge-key";
      };
    }
  );
  mungeService = mungeSops.systemd.services.munged;
  microcode =
    vendor: firmware:
    (inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs.host.hardware.cpu_vendor = vendor;
      modules = [
        (self + "/modules/common/cpu-microcode.nix")
        {
          boot.isContainer = true;
          hardware.enableRedistributableFirmware = firmware;
          system.stateVersion = "26.05";
        }
      ];
    }).config.hardware.cpu;
  ports = import (self + "/modules/lib/exporter-ports.nix");
  exporterPorts = [
    ports.node
    ports.smartctl
    ports.ipmi
  ];
  evalExporters =
    extraModule:
    (inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {
        host = {
          id = "exporter-host";
          monitoring.exporters = [
            "node"
            "smartctl"
            "ipmi"
          ];
        };
        cluster = null;
      };
      modules = [
        (self + "/modules/common/node-exporter.nix")
        (self + "/modules/common/smartctl-exporter.nix")
        (self + "/modules/common/ipmi-exporter.nix")
        {
          boot.isContainer = true;
          system.stateVersion = "26.05";
        }
        extraModule
      ];
    }).config;
  exporters = evalExporters { };
  exporterFirewall = exporters.networking.firewall;
  exporterTailnetPorts =
    exporterFirewall.interfaces.${exporters.services.tailscale.interfaceName}.allowedTCPPorts;

  evalClusterServices =
    extraModule:
    (inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {
        inherit inputs;
        host.id = "svc-host";
        cluster.services = {
          api = {
            port = 8317;
            role = "controller";
            cluster = "fleet";
            clients = [ ];
            hosts = [ "svc-host" ];
          };
          other = {
            port = 8318;
            role = "controller";
            cluster = "fleet";
            clients = [ ];
            hosts = [ "other-host" ];
          };
          site = {
            port = 80;
            role = "controller";
            cluster = "fleet";
            clients = [ ];
            hosts = [ "svc-host" ];
            firewall = "public";
          };
        };
      };
      modules = [
        (self + "/modules/common/cluster-services.nix")
        {
          boot.isContainer = true;
          system.stateVersion = "26.05";
        }
        extraModule
      ];
    }).config;
  clusterServices = evalClusterServices { };
  tailnetPortsOf =
    config:
    config.networking.firewall.interfaces.${config.services.tailscale.interfaceName}.allowedTCPPorts;
  jellyfin = evalModule "/modules/services/jellyfin.nix" { };
  buildbarnStorage = evalModuleOn { id = "storage"; } "/modules/services/buildbarn" {
    services.cluster-buildbarn = {
      schedulerHost = "scheduler";
      storageHosts = [ "storage" ];
      frontend.enable = true;
    };
  };
  buildbarnWorker = evalModuleOn { id = "worker"; } "/modules/services/buildbarn" {
    services.cluster-buildbarn = {
      schedulerHost = "scheduler";
      storageHosts = [ "storage" ];
      worker = {
        enable = true;
        slots = 2;
        actionMemoryGiB = 8;
        affinity = {
          enable = true;
          slots = 1;
        };
      };
    };
  };
  nixBuilds = evalModuleOn slurmInventory.hosts.hybrid "/modules/system/nix-builds.nix" { };
  nixBuildsUnset = evalModule "/modules/system/nix-builds.nix" { };
  nixFarmOn =
    name: extraModule:
    evalModuleOn null "/modules/services/nix-farm" {
      imports = [ extraModule ];
      networking.hostName = name;
      services.cluster-nix-farm = {
        schedulerHost = "control";
        builderHosts = [ "builder" ];
        storageHosts = [ "builder" ];
        ca = {
          certFile = "/run/secrets/nix-farm-ca.crt";
          keyFile = "/run/secrets/nix-farm-ca.key";
        };
        storage.environmentFile = "/run/secrets/nix-farm-storage";
        cache = {
          apiTokenFile = "/run/secrets/nix-farm-token";
          publicKey = "nix-farm-1:YjokPW8ICNZ2TDnRq/1KlrS+Y0L8tazVR7z9rg9NNJY=";
        };
      };
    };
  nixFarmScheduler = nixFarmOn "control" {
    services.cluster-nix-farm = {
      scheduler.enable = true;
      cache.signKeyFile = "/run/secrets/nix-farm-sign-key";
    };
  };
  nixFarmBuilderLimits = {
    enable = true;
    jobs = 3;
    cores = 2;
    memoryMib = 4096;
  };
  nixFarmBuilder = nixFarmOn "builder" {
    system.nixBuilds = nixFarmBuilderLimits;
    services.cluster-nix-farm = {
      builder.enable = true;
      storage.enable = true;
    };
  };
  nixFarmBuilderWithRooms = nixFarmOn "builder" {
    system.nixBuilds = nixFarmBuilderLimits // {
      roomMemoryMostMib = 2048;
      roomCpusMost = 4;
    };
    services.cluster-nix-farm.builder.enable = true;
  };
  nixFarmFarBuilder =
    limits:
    nixFarmOn "builder" {
      system.nixBuilds = nixFarmBuilderLimits // limits;
      services.cluster-nix-farm.builder = {
        enable = true;
        buildSecondsLeast = 60;
      };
    };
  nixFarmRoomManager = {
    open = "/run/rooms/open";
    close = "/run/rooms/close";
    list = "/run/rooms/list";
    forget = "/run/rooms/forget";
  };
  nixFarmSchedulerWithRooms = nixFarmOn "control" {
    system.nixBuilds.roomManager = nixFarmRoomManager;
    services.cluster-nix-farm = {
      scheduler.enable = true;
      cache.signKeyFile = "/run/secrets/nix-farm-sign-key";
    };
  };
  nixFarmBuilderWithoutLimits = nixFarmOn "builder" {
    services.cluster-nix-farm.builder.enable = true;
  };
  nixFarmOutsider = nixFarmOn "outsider" { };
  persistentDirectories =
    evaluated: map (dir: dir.directory) evaluated.system.impermanence.persistentDirs;
  reverseSsh =
    tailnetOnly:
    evalModule "/modules/services/reverse-ssh-server.nix" {
      services.reverse-ssh-server = {
        enable = true;
        allowedTCPPorts = [ 42001 ];
        inherit tailnetOnly;
      };
    };
  beesOn =
    hardware: rootFsType:
    evalModuleOn { inherit hardware; } "/modules/services/bees.nix" {
      fileSystems."/" = {
        device = "/dev/root_vg/root";
        fsType = rootFsType;
      };
    };
  beesHybrid = beesOn {
    cpu_sockets = 1;
    cpu_cores_per_socket = 8;
    cpu_threads_per_core = 2;
    cpu_efficiency_cores_per_socket = 4;
    ram_mib = 65536;
  } "btrfs";
  beesHomogeneous = beesOn {
    cpu_sockets = 2;
    cpu_cores_per_socket = 16;
    cpu_threads_per_core = 2;
    cpu_efficiency_cores_per_socket = 0;
    ram_mib = 131072;
  } "btrfs";
  smallHardware = {
    cpu_sockets = 1;
    cpu_cores_per_socket = 2;
    cpu_threads_per_core = 1;
    cpu_efficiency_cores_per_socket = 0;
    ram_mib = 2048;
  };
  beesSmall = beesOn smallHardware "btrfs";
  beesExt4 = beesOn smallHardware "ext4";
  slurmInventory = {
    hosts = {
      controller = {
        id = "controller";
        hardware.ram_mib = 4096;
      };
      hybrid = {
        id = "hybrid";
        hardware = {
          cpu_sockets = 1;
          cpu_cores_per_socket = 8;
          cpu_threads_per_core = 2;
          cpu_efficiency_cores_per_socket = 4;
          ram_mib = 65536;
        };
        slurm_features = [ ];
        slurm_gres = [ ];
        slurm_weight = 100;
        system_reserved.memory_mib = 8192;
        nix_builds = {
          jobs = 4;
          memory_mib = 16384;
        };
      };
    };
    hostToCluster = {
      controller = "fleet";
      hybrid = "fleet";
    };
    clusters.fleet = {
      id = "fleet";
      scheduler = {
        kind = "slurm";
        controllers = [ "controller" ];
        partitions.compute = {
          nodes = [ "hybrid" ];
          default = true;
          max_time = "INFINITE";
          gres = null;
        };
      };
    };
  };
  slurmWith =
    key: name:
    (inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {
        host = slurmInventory.hosts.${name};
        cluster = slurmInventory;
      };
      modules = [
        (self + "/modules/services/slurm.nix")
        {
          boot.isContainer = true;
          system.stateVersion = "26.05";
          services.slurm-cluster.enable = true;
        }
        key
      ];
    }).config;
  slurmOn = slurmWith { environment.etc."munge/munge.key".text = "test"; };
  slurmWithoutKey = slurmWith { } "controller";
  slurmController = slurmOn "controller";
  slurmNode = slurmOn "hybrid";
  inherit (slurmController.services) slurm;

  checks = {
    intel-host-loads-intel-microcode =
      (microcode "intel" true).intel.updateMicrocode && !(microcode "intel" true).amd.updateMicrocode;
    amd-host-loads-amd-microcode =
      (microcode "amd" true).amd.updateMicrocode && !(microcode "amd" true).intel.updateMicrocode;
    other-host-loads-no-microcode =
      !(microcode "ampere" true).intel.updateMicrocode && !(microcode "ampere" true).amd.updateMicrocode;
    microcode-follows-redistributable-firmware = !(microcode "intel" false).intel.updateMicrocode;
    metrics-exporters-open-only-on-tailnet =
      lib.all (port: !lib.elem port exporterFirewall.allowedTCPPorts) exporterPorts
      && lib.all (port: lib.elem port exporterTailnetPorts) exporterPorts
      && !hasFailure "tailnetOnlyTCPPorts" exporters;
    metrics-exporters-reject-global-port =
      hasFailure "tailnetOnlyTCPPorts ${toString ports.node}"
        (evalExporters {
          networking.firewall.allowedTCPPorts = [ ports.node ];
        });
    metrics-exporters-reject-other-interface-range =
      hasFailure "tailnetOnlyTCPPorts ${toString ports.smartctl}"
        (evalExporters {
          networking.firewall.interfaces.wlan0.allowedTCPPortRanges = [
            {
              from = ports.smartctl;
              to = ports.smartctl;
            }
          ];
        });
    cluster-services-open-served-ports-only-on-tailnet =
      clusterServices.cluster.services.api.port == 8317
      && !(clusterServices.cluster.services ? other)
      && lib.elem 8317 (tailnetPortsOf clusterServices)
      && !lib.elem 8318 (tailnetPortsOf clusterServices)
      && !lib.elem 8317 clusterServices.networking.firewall.allowedTCPPorts
      && !hasFailure "tailnetOnlyTCPPorts" clusterServices;
    cluster-services-reject-global-port = hasFailure "tailnetOnlyTCPPorts 8317" (evalClusterServices {
      networking.firewall.allowedTCPPorts = [ 8317 ];
    });
    cluster-services-leave-public-ports-to-their-owner =
      let
        config = evalClusterServices { networking.firewall.allowedTCPPorts = [ 80 ]; };
      in
      !lib.elem 80 (tailnetPortsOf config) && !hasFailure "tailnetOnlyTCPPorts" config;
    jellyfin-opens-only-on-tailnet =
      lib.all (port: lib.elem port (tailnetPortsOf jellyfin)) [
        8096
        8920
      ]
      && !lib.elem 8096 jellyfin.networking.firewall.allowedTCPPorts
      && !hasFailure "tailnetOnlyTCPPorts" jellyfin;
    buildbarn-declares-the-storage-directory-as-persistent =
      persistentDirectories buildbarnStorage == [ "/var/lib/buildbarn/storage" ];
    buildbarn-runs-each-action-in-its-own-runner =
      let
        units = buildbarnWorker.systemd.services;
        runner = units.buildbarn-runner-shared-1.serviceConfig;
      in
      !(units ? buildbarn-runner-shared-2)
      && runner.Slice == "builds.slice"
      && runner.MemoryMax == "8G"
      && runner.MemorySwapMax == "8G"
      && !(runner ? CPUQuota)
      && runner.CPUWeight == 100
      && buildbarnWorker.systemd.slices.builds.sliceConfig.CPUWeight == 20
      &&
        lib.sort lib.lessThan units.buildbarn-worker.requires == [
          "buildbarn-runner-affinity-0.service"
          "buildbarn-runner-shared-0.service"
          "buildbarn-runner-shared-1.service"
        ];
    reverse-ssh-server-public-by-default =
      lib.elem 42001 (reverseSsh false).networking.firewall.allowedTCPPorts
      && !lib.elem 42001 (tailnetPortsOf (reverseSsh false));
    reverse-ssh-server-tailnet-only =
      lib.elem 42001 (tailnetPortsOf (reverseSsh true))
      && !lib.elem 42001 (reverseSsh true).networking.firewall.allowedTCPPorts
      && !hasFailure "tailnetOnlyTCPPorts" (reverseSsh true);
    base-kills-single-processes-early =
      base.services.earlyoom.enable && !lib.elem "-g" base.services.earlyoom.extraArgs;
    base-compresses-swap-with-shrinker =
      base.boot.zswap.enable
      && base.boot.zswap.compressor == "zstd"
      && base.boot.zswap.shrinkerEnabled
      && !base.zramSwap.enable;
    base-requires-a-swap-device =
      hasFailure "requires at least one physical swap device" base
      && !hasFailure "requires at least one physical swap device" baseWithSwap;
    host-identity-does-not-mask-persistent-state = !(hostIdentity.fileSystems ? "/persist/system");
    host-identity-uses-inventory-id = hostIdentity.networking.hostName == "inventory-host";
    bluetooth-keeps-explicit-power-policy =
      bluetooth.hardware.bluetooth.enable
      && !bluetooth.hardware.bluetooth.powerOnBoot
      && bluetooth.hardware.bluetooth.settings.Policy.AutoEnable == "false";
    bluetooth-preserves-state-around-sleep =
      lib.elem "bluetooth.service" bluetoothSleepState.wants
      && lib.elem "bluetooth.service" bluetoothSleepState.after
      && lib.elem "tlp-sleep.service" bluetoothSleepState.before
      && lib.elem "sleep.target" bluetoothSleepState.before
      && bluetoothSleepState.wantedBy == [ "sleep.target" ]
      && bluetoothSleepState.unitConfig.StopWhenUnneeded
      && bluetoothSleepState.serviceConfig.Type == "oneshot"
      && bluetoothSleepState.serviceConfig.RemainAfterExit
      && bluetoothSleepState.serviceConfig.RuntimeDirectoryMode == "0700";
    fpga-requires-explicit-selection =
      fpga.hardware.fpga.enable
      && fpga.hardware.fpga.devices.v80.kind == "amd-alveo-v80"
      && !fpga.hardware.fpga.amdAlveoV80.autoLoad
      && !fpga.hardware.fpga.amdAlveoV80.heartbeat
      && !fpga.hardware.fpga.amdAlveoV80.logging
      && lib.elem "ami" fpga.boot.blacklistedKernelModules
      && lib.hasInfix "options ami heartbeat=0 logging=0" fpga.boot.extraModprobeConfig
      && lib.any (package: lib.getName package == "ami") fpga.boot.extraModulePackages;
    fpga-auto-load-is-explicit =
      fpgaAmi.wantedBy == [ ]
      && fpgaAutoLoad.systemd.services.fpga-v80-ami.wantedBy == [ "multi-user.target" ];
    fpga-bring-up-survives-switch = !fpgaGuard.restartIfChanged && !fpgaAmi.restartIfChanged;
    fpga-guards-power-before-module-load =
      lib.elem "systemd-modules-load.service" fpgaGuard.before
      && lib.elem "fpga-v80-power-guard.service" fpga.systemd.services.systemd-modules-load.after
      && lib.elem "fpga-v80-power-guard.service" fpgaAmi.after
      && lib.hasInfix "0000:00:01.1" fpgaGuard.script
      && lib.hasInfix "reset_method" fpgaGuard.script
      && lib.hasInfix "0000:01:00.0" fpgaGuard.script
      && lib.hasInfix "0001000b" fpgaAmi.script
      && lib.hasInfix "already_ready" fpgaAmi.script
      && lib.hasInfix "valid_samples == 10" fpgaAmi.script
      && lib.hasInfix "modprobe ami" fpgaAmi.script
      && lib.hasInfix "dev_state" fpgaAmi.script
      && lib.hasInfix ''KERNEL=="0000:01:00.0"'' fpga.services.udev.extraRules;
    fpga-rejects-enabled-without-devices = hasFailure "must be true exactly" fpgaEnabledWithoutDevices;
    fpga-rejects-disabled-with-device = hasFailure "must be true exactly" fpgaDisabledWithDevice;
    tailscale-auth-key-stays-file-backed =
      tailscaleAuth.services.tailscale.extraUpFlags == [
        "--reset"
        "--login-server=https://headscale.example"
      ]
      && tailscaleAutoconnect.serviceConfig.LoadCredential == [ "auth-key:/run/keys/tailscale" ]
      && tailscaleAutoconnect.serviceConfig.TimeoutStartSec == "60s"
      && lib.hasInfix ''--auth-key "file:$auth_key_file"'' tailscaleAutoconnect.script
      && lib.hasInfix "--force-reauth" tailscaleAutoconnect.script
      && lib.hasInfix "/var/lib/tailscale/bootstrap-auth-key.sha256" tailscaleAutoconnect.script
      && lib.hasInfix ''runtime_auth_key="$RUNTIME_DIRECTORY/auth-key"'' tailscaleAutoconnect.script
      && lib.hasInfix "?ephemeral=true" tailscaleAutoconnect.script
      && !lib.hasInfix "cat /run/keys/tailscale" tailscaleAutoconnect.script
      && !lib.any (lib.hasPrefix "--advertise-tags") tailscaleAuth.services.tailscale.extraUpFlags;
    tailscale-exit-node-is-declared =
      tailscaleAuth.services.tailscale.extraSetFlags == [
        "--advertise-exit-node=false"
        "--relay-server-static-endpoints="
      ]
      && tailscaleAuth.services.tailscale.useRoutingFeatures == "client"
      &&
        tailscaleExitNode.services.tailscale.extraSetFlags == [
          "--advertise-exit-node=true"
          "--relay-server-static-endpoints="
        ]
      && tailscaleExitNode.services.tailscale.useRoutingFeatures == "both"
      && tailscaleExitNode.boot.kernel.sysctl."net.ipv4.conf.all.forwarding"
      && tailscaleExitNode.boot.kernel.sysctl."net.ipv6.conf.all.forwarding";
    tailscale-peer-relay-is-declared =
      tailscaleAuth.services.tailscale.relayServerPort == ""
      && tailscaleAuth.networking.firewall.allowedUDPPorts == [ 41641 ]
      && tailscalePeerRelay.services.tailscale.relayServerPort == 443
      &&
        tailscalePeerRelay.services.tailscale.extraSetFlags == [
          "--advertise-exit-node=false"
          "--relay-server-static-endpoints=192.0.2.10:443"
        ]
      &&
        tailscalePeerRelay.networking.firewall.allowedUDPPorts == [
          443
          41641
        ];
    tailscale-peer-relay-keeps-udp-443-from-caddy =
      lib.hasInfix "protocols h1 h2" tailscalePeerRelay.services.caddy.globalConfig
      && !lib.hasInfix "protocols" tailscaleAuth.services.caddy.globalConfig;
    tailscale-rejects-static-endpoints-without-relay = hasFailure "relayServerStaticEndpoints needs" tailscaleStaticEndpointsWithoutRelay;
    cluster-firewall-lists-ports-open-outside-tailnet =
      tailnetOnlyPorts.cluster.firewall.openOutsideTailnet == {
        TCP = [
          {
            from = 22;
            to = 22;
          }
        ];
        UDP = [
          {
            from = 443;
            to = 443;
          }
          {
            from = 60000;
            to = 60010;
          }
        ];
      };
    oci-security-list-follows-the-firewall =
      ociSecurityList.cluster.oci.ingressRules == [
        (ociPortRule "6" "tcpOptions" 22 22)
        (ociPortRule "17" "udpOptions" 443 443)
        (ociPortRule "17" "udpOptions" 60000 60010)
        (ociRule "path MTU discovery" {
          protocol = "1";
          source = "0.0.0.0/0";
          icmpOptions = {
            type = 3;
            code = 4;
          };
        })
        (ociRule "destination unreachable inside the VCN" {
          protocol = "1";
          source = "10.0.0.0/16";
          icmpOptions.type = 3;
        })
      ];
    oci-security-list-needs-passing-assertions =
      !(builtins.tryEval ociSecurityListWithFailedAssertion.cluster.oci.ingressRules).success;
    oci-security-list-needs-oci =
      !(builtins.tryEval ociSecurityListWithoutOci.cluster.oci.ingressRules).success;
    munge-sops-uses-owned-runtime-key =
      mungeSops.services.munge.password == "/run/munge/munge.key"
      && lib.elem "sops-install-secrets.service" mungeService.after
      && lib.elem "sops-install-secrets.service" mungeService.requires
      && lib.length mungeService.serviceConfig.ExecStartPre == 1
      && lib.hasPrefix "+" (lib.head mungeService.serviceConfig.ExecStartPre)
      && lib.hasInfix "-o munge -g munge -m 0400 /run/secrets/munge-key /run/munge/munge.key" (
        lib.head mungeService.serviceConfig.ExecStartPre
      );
    reverse-ssh-client-disabled-payload = hasFailure "payload is configured" (
      evalModule "/modules/services/reverse-ssh-client.nix" {
        services.reverse-ssh-client.remoteHost = "gateway.example";
      }
    );
    reverse-ssh-server-disabled-payload = hasFailure "requires enable=true" (
      evalModule "/modules/services/reverse-ssh-server.nix" {
        services.reverse-ssh-server.allowedTCPPorts = [ 2200 ];
      }
    );
    github-runner-disabled-payload = hasFailure "payload is configured" (
      evalModule "/modules/services/github-runner.nix" {
        cluster.githubRunner.url = "https://github.com/example";
      }
    );
    headscale-disabled-payload = hasFailure "payload is configured" (
      evalModule "/modules/services/headscale.nix" {
        services.headscale-server.serverUrl = "headscale.example";
      }
    );
    headscale-users-disabled-payload = hasFailure "payload is configured" (
      evalModule "/modules/services/headscale-users.nix" {
        services.headscale-users.usersFile = "/etc/headscale-users";
      }
    );
    headscale-users-requires-headscale = hasFailure "requires usersFile and services.headscale.enable" (
      evalModule "/modules/services/headscale-users.nix" {
        services.headscale-users = {
          enable = true;
          usersFile = "/etc/headscale-users";
        };
      }
    );
    headscale-retired-nodes-disabled-payload = hasFailure "payload is configured" (
      evalModule "/modules/services/headscale-retired-nodes.nix" {
        services.headscale-retired-nodes.hostsFile = "/etc/headscale-retired-hosts";
      }
    );
    headscale-retired-nodes-requires-headscale =
      hasFailure "requires hostsFile and services.headscale.enable"
        (
          evalModule "/modules/services/headscale-retired-nodes.nix" {
            services.headscale-retired-nodes = {
              enable = true;
              hostsFile = "/etc/headscale-retired-hosts";
            };
          }
        );
    auto-upgrade-disabled-payload = hasFailure "payload is configured" (
      evalModule "/modules/common/auto-upgrade.nix" {
        cluster.autoUpgrade.flake = "github:example/fleet";
      }
    );
    auto-upgrade-requires-plan-membership = hasFailure "requires planUrl, a fleet deploy controller" (
      evalModule "/modules/common/auto-upgrade.nix" {
        cluster.autoUpgrade = {
          enable = true;
          planUrl = "http://deploy.example:5102/plan.json";
          flake = "github:example/fleet";
        };
      }
    );
    server-base-disabled-payload = hasFailure "requires system.server.enable=true" (
      evalModule "/modules/system/server-base.nix" {
        system.server = {
          enable = false;
          hostName = "ignored.example";
        };
      }
    );
    slurm-requires-a-munge-key =
      hasFailure "requires a MUNGE key" slurmWithoutKey
      && !hasFailure "requires a MUNGE key" slurmController;
    slurm-metrics-disabled-payload = hasFailure "requires enable=true" (
      evalModule "/modules/services/slurm-metrics.nix" {
        services.cluster-slurm-metrics.listenPort = 9999;
      }
    );
    ceph-exporter-disabled-payload = hasFailure "payload is configured" (
      evalModule "/modules/services/ceph-exporter.nix" {
        services.cluster-ceph-exporter.mgrInstance = "mgr-0";
      }
    );
    remotedesktop-disabled-payload = hasFailure "is only used in headless mode" (
      evalModule "/modules/services/desktop/remotedesktop.nix" {
        services.remotedesktop.connector = "HDMI-A-1";
      }
    );
    bees-derives-limits-from-inventory =
      let
        root = beesHybrid.services.beesd.filesystems.root;
        unit = beesHybrid.systemd.services."beesd@root".serviceConfig;
        limits = [
          "--loadavg-target"
          "20"
          "--thread-min"
          "1"
          "--throttle-factor"
          "2.0"
        ];
      in
      !hasFailure "must be btrfs" beesHybrid
      && root.spec == "/"
      && root.hashTableSizeMB == 1024
      && root.verbosity == 4
      && root.extraOptions == limits
      && unit.OOMScoreAdjust == 1000
      && unit.RestartSec == "5min";
    bees-counts-every-thread-of-homogeneous-cpus =
      let
        root = beesHomogeneous.services.beesd.filesystems.root;
      in
      root.hashTableSizeMB == 2048 && lib.elemAt root.extraOptions 1 == "64";
    bees-keeps-a-minimum-hash-table = beesSmall.services.beesd.filesystems.root.hashTableSizeMB == 128;
    bees-rejects-non-btrfs-root = hasFailure "must be btrfs" beesExt4;
    slurm-gives-jobs-the-performance-cores-and-the-memory-outside-the-reserve-and-the-builds =
      slurm.nodeName == [
        "hybrid Sockets=1 CoresPerSocket=8 ThreadsPerCore=2 RealMemory=40960 Weight=100 State=UNKNOWN"
      ];
    nix-builds-run-in-the-builds-slice-with-a-memory-limit =
      let
        daemon = nixBuilds.systemd.services.nix-daemon.serviceConfig;
        slice = nixBuilds.systemd.slices.builds-nix.sliceConfig;
      in
      daemon.Slice == "builds-nix.slice"
      && slice.MemoryMax == "16384M"
      && slice.MemorySwapMax == 0
      && daemon.LimitNPROC == 16384
      && daemon.OOMPolicy == "continue"
      && !(daemon ? CPUQuota)
      && nixBuilds.systemd.slices.builds.sliceConfig.CPUWeight == 20
      && nixBuilds.nix.daemonCPUSchedPolicy == "other";
    nix-builds-share-the-logical-cpus-between-the-jobs =
      nixBuilds.nix.settings.max-jobs == 4 && nixBuilds.nix.settings.cores == 5;
    nix-builds-keep-the-rooms-of-the-host-for-the-group-of-their-sockets =
      lib.elem "d /run/nix-builds/rooms 0750 root root -" nixBuilds.systemd.tmpfiles.rules
      && nixBuilds.system.nixBuilds.rooms == "/run/nix-builds/rooms"
      && nixBuilds.system.nixBuilds.roomMemoryMostMib == null
      && nixBuilds.system.nixBuilds.roomManager == null;
    slurm-gives-the-nix-farm-rooms-in-a-partition-of-root =
      lib.elem "nix-builds Nodes=hybrid Default=NO MaxTime=INFINITE Hidden=YES AllowGroups=root State=UP" slurm.partitionName
      && lib.hasInfix "Epilog=/run/current-system/sw/bin/nix-builds-slurm-epilog" slurm.extraConfig
      && slurmController.system.nixBuilds.roomManager != null
      && slurmController.system.nixBuilds.roomMemoryMostMib == null
      && slurmNode.system.nixBuilds.roomManager == null
      # (40960 - 8 * 64) * 64 / 65
      && slurmNode.system.nixBuilds.roomMemoryMostMib == 39825
      && slurmNode.system.nixBuilds.roomCpusMost == 16
      && slurmNode.system.nixBuilds.roomCpusStep == 2;
    nix-farm-scheduler-keeps-the-queue-and-runs-no-builds =
      let
        daemon = nixFarmScheduler.services.nix-grpc-daemon;
      in
      daemon.roles == [ "scheduler" ]
      && daemon.scheduler == null
      && daemon.maxJobs == null
      && nixFarmScheduler.services.niks3.enable
      && nixFarmScheduler.services.niks3.s3.endpoint == "127.0.0.1:3900"
      && nixFarmScheduler.services.niks3.s3.accessKeyFile == "/var/lib/nix-farm-storage-key/access-key"
      && lib.elem "niks3.service" nixFarmScheduler.systemd.services.nix-farm-storage-key.requiredBy
      && !nixFarmScheduler.system.nixBuilds.enable
      && !nixFarmScheduler.systemd.services.nix-grpc-daemon.stopIfChanged
      && nixFarmBuilder.systemd.services.nix-grpc-daemon.reloadIfChanged
      && !(nixFarmScheduler.systemd.services ? nix-farm-address);
    nix-farm-builder-takes-its-slots-from-the-limits-of-the-host =
      let
        daemon = nixFarmBuilder.services.nix-grpc-daemon;
        unit = nixFarmBuilder.systemd.services.nix-grpc-daemon.serviceConfig;
      in
      daemon.roles == [ "builder" ]
      && daemon.scheduler == "control:50052"
      && daemon.maxJobs == 3
      && daemon.extraFlags == [ ]
      && lib.elem "d /run/nix-builds/rooms 0750 root nix-farm -" nixFarmBuilder.systemd.tmpfiles.rules
      && daemon.minFree == "20G"
      && unit.Slice == "builds.slice"
      && !nixFarmBuilder.services.niks3.enable
      && hasFailure "needs system.nixBuilds" nixFarmBuilderWithoutLimits;
    nix-farm-builder-with-rooms-runs-its-builds-in-them =
      let
        daemon = nixFarmBuilderWithRooms.services.nix-grpc-daemon;
      in
      daemon.maxJobs == 63
      &&
        daemon.extraFlags == [
          "--build-rooms"
          "/run/nix-builds/rooms"
          "--build-results"
          "/run/nix-builds/results"
          "--room-memory-most"
          "2048M"
          "--room-cpus-most"
          "4"
          "--room-cpus-step"
          "1"
        ];
    nix-farm-builder-far-from-the-caches-says-which-builds-are-worth-the-way =
      lib.hasSuffix "--room-cpus-step 2 --build-seconds-least 60" (
        lib.concatStringsSep " "
          (nixFarmFarBuilder {
            roomMemoryMostMib = 2048;
            roomCpusMost = 4;
            roomCpusStep = 2;
          }).services.nix-grpc-daemon.extraFlags
      )
      && hasFailure "roomCpusMost is not a multiple" (nixFarmFarBuilder {
        roomMemoryMostMib = 2048;
        roomCpusMost = 4;
        roomCpusStep = 3;
      })
      && hasFailure "buildSecondsLeast needs a builder with rooms" (nixFarmFarBuilder { });
    nix-farm-scheduler-with-a-room-manager-asks-it-for-rooms =
      let
        daemon = nixFarmSchedulerWithRooms.services.nix-grpc-daemon;
        unit = nixFarmSchedulerWithRooms.systemd.services.nix-grpc-daemon.serviceConfig;
        socket = nixFarmSchedulerWithRooms.systemd.sockets.nix-farm-rooms.socketConfig;
      in
      daemon.extraFlags == [
        "--rooms"
        "/run/nix-farm-rooms/control"
        "--build-history"
        "/var/lib/nix-grpc-daemon/build-history.json"
        "--build-memory-unknown"
        "2048M"
        "--build-cpus-unknown"
        "8"
        "--room-memory-shared"
        "8192M"
      ]
      && unit.StateDirectory == "nix-grpc-daemon"
      && lib.elem "+/run/rooms/forget" (lib.toList unit.ExecStartPre)
      && socket.ListenStream == "/run/nix-farm-rooms/control"
      && socket.SocketGroup == "nix-farm"
      && !(nixFarmScheduler.systemd.sockets ? nix-farm-rooms)
      && nixFarmScheduler.services.nix-grpc-daemon.extraFlags == [ ];
    nix-farm-member-uses-its-own-balancer-and-its-own-storage-node =
      let
        farm = nixFarmBuilder.services.cluster-nix-farm;
        balancer = nixFarmBuilder.services.nix-grpc-farm-lb;
        storage = nixFarmBuilder.services.garage.settings;
      in
      lib.hasPrefix "grpc://localhost:50051?" farm.storeUrl
      && farm.cacheUrl == "http://localhost:3902"
      && balancer.listen == "127.0.0.1:50051"
      && balancer.scheduler == "control:50052"
      && storage.s3_api.api_bind_addr == "127.0.0.1:3900"
      && storage.rpc_public_addr == "builder:3901"
      && storage.replication_factor == 1
      && nixFarmBuilder.services.nix-grpc-daemon.accessRules != [ ]
      && nixFarmBuilder.services.nix-grpc-daemon.tls.clientCaFile == "/run/nix-farm/ca.crt";
    nix-farm-declares-the-state-of-each-role-as-persistent =
      persistentDirectories nixFarmScheduler == [
        "/var/lib/garage"
        "/var/lib/nix-farm-storage-key"
      ]
      &&
        persistentDirectories nixFarmSchedulerWithRooms == [
          "/var/lib/garage"
          "/var/lib/nix-farm-storage-key"
          "/var/lib/nix-grpc-daemon"
        ]
      && persistentDirectories nixFarmBuilder == [ "/var/lib/garage" ];
    nix-farm-leaves-a-host-outside-the-farm-alone =
      !nixFarmOutsider.services.nix-grpc-daemon.enable
      && !nixFarmOutsider.services.nix-grpc-farm-lb.enable
      && !nixFarmOutsider.services.garage.enable
      && !nixFarmOutsider.programs.nix-grpc-store.enable
      && persistentDirectories nixFarmOutsider == [ ];
    nix-builds-leave-a-host-without-limits-alone =
      !nixBuildsUnset.system.nixBuilds.enable
      && !(nixBuildsUnset.systemd.slices ? builds-nix)
      && !(nixBuildsUnset.systemd.slices ? builds);
  };

  failures = lib.attrNames (lib.filterAttrs (_: passed: !passed) checks);
in
pkgs.runCommand "module-contracts"
  {
    failureCount = toString (lib.length failures);
    failureNames = lib.concatStringsSep "," failures;
    inherit bluetoothStateTool;
    tailscaleSystem = tailscaleAuth.system.build.toplevel;
    mungeSystem = mungeSops.system.build.toplevel;
  }
  ''
    if [ "$failureCount" != 0 ]; then
      echo "failed module contracts: $failureNames" >&2
      exit 1
    fi
    test -x "$bluetoothStateTool"
    grep -q GetManagedObjects "$bluetoothStateTool"
    grep -q org.bluez.Adapter1 "$bluetoothStateTool"
    if grep -q /org/bluez/hci "$bluetoothStateTool"; then
      echo "Bluetooth state helper hardcodes an adapter path" >&2
      exit 1
    fi
    test -e "$tailscaleSystem"
    test -e "$mungeSystem"
    touch "$out"
  ''
