{
  pkgs,
  self,
  ...
}:
let
  inherit (pkgs) lib;

  mkInventoryRoot =
    name: files:
    let
      writes = lib.concatStringsSep "\n" (
        lib.mapAttrsToList (
          relPath: content:
          let
            slug = lib.replaceStrings [ "/" ] [ "-" ] relPath;
            src = pkgs.writeText "inv-${name}-${slug}" content;
          in
          ''
            install -D -m 0644 ${src} "$out/inventory/${relPath}"
          ''
        ) files
      );
    in
    pkgs.runCommand "inv-root-${name}" { } ''
      mkdir -p $out/inventory
      ${writes}
    '';

  tryLoad =
    root:
    let
      types = import (self + "/modules/lib/types.nix") { inherit lib; };
      inv = import (self + "/modules/lib/inventory.nix") {
        inherit lib types;
        self = root;
      };
    in
    builtins.tryEval (builtins.deepSeq inv.deploymentRoles (builtins.deepSeq inv.hosts inv));

  validUser = id: ''
    {
      id = "${id}";
      kind = "human";
      cohort = "staff";
      admin_scopes = [ ];
      headscale_user = "${id}";
      allowed_hosts = [ "all" ];
      system_account = {
        username = "${id}";
        uid = 1000;
        shell = "bash";
      };
      keys = {
        ssh = [ ];
        age = [ ];
        u2f = [ ];
      };
    }
  '';

  validDeploymentRole = id: ''
    {
      id = "${id}";
      description = "test deployment role";
      kind = "nixos";
      modules = [ ];
    }
  '';

  validUnixTier = id: ''
    {
      id = "${id}";
      description = "test Unix access tier";
      groups = [ ];
      sudo.extra_rule = null;
      ssh.allowed = true;
      root_ssh = false;
    }
  '';

  unixTierWithGroups =
    id: groups:
    lib.replaceStrings
      [ "groups = [ ];" ]
      [
        "groups = [ ${lib.concatMapStringsSep " " (group: ''"${group}"'') groups} ];"
      ]
      (validUnixTier id);

  clusterAccessFiles =
    {
      kind,
      tier,
      ownership ? ''owner = "cluster-owner";'',
    }:
    {
      "users/cluster-owner.nix" = validUser "cluster-owner";
      "users/cluster-guest.nix" = validUser "cluster-guest";
      "unix-access-tiers/root.nix" = unixTierWithGroups "root" [ "wheel" ];
      "unix-access-tiers/container.nix" = unixTierWithGroups "container" [ "docker" ];
      "unix-access-tiers/plain.nix" = validUnixTier "plain";
      "teams/owners.nix" = ''
        {
          id = "owners";
          members = [
            {
              user = "cluster-guest";
              role = "admin";
            }
          ];
        }
      '';
      "clusters/c-access.nix" = ''
        {
          id = "c-access";
          kind = "${kind}";
          ownership = {
            class = "personal";
            ${ownership}
          };
          access.users = [
            {
              user = "cluster-guest";
              unix_tier = "${tier}";
            }
          ];
        }
      '';
    };

  slurmDeployFiles =
    {
      controllerWave,
      nodeWave,
      submitWave,
    }:
    {
      "users/inventory-user.nix" = validUser "inventory-user";
      "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
      "deployment-roles/submit-role.nix" = ''
        {
          id = "submit-role";
          kind = "nixos";
          modules = [ "infra:services/slurm-client" ];
        }
      '';
      "hosts/lab/h-ctl.nix" = validHost "h-ctl" "deploy.wave = ${toString controllerWave};";
      "hosts/lab/h-node.nix" = validHost "h-node" ''
        deploy.wave = ${toString nodeWave};
        system_reserved.memory_mib = 2048;
      '';
      "hosts/lab/h-submit.nix" =
        lib.replaceStrings
          [ ''deployment_roles = [ "compute-role" ];'' ]
          [ ''deployment_roles = [ "submit-role" ];'' ]
          (validHost "h-submit" "deploy.wave = ${toString submitWave};");
      "clusters/c-slurm.nix" = ''
        {
          id = "c-slurm";
          ownership = {
            class = "personal";
            owner = "inventory-user";
          };
          members.hosts = [ "h-ctl" "h-node" "h-submit" ];
          scheduler = {
            kind = "slurm";
            controllers = [ "h-ctl" ];
            partitions.batch = {
              nodes = [ "h-node" ];
              default = true;
            };
          };
        }
      '';
    };

  slurmNodeFiles =
    extra:
    slurmDeployFiles {
      controllerWave = 0;
      nodeWave = 0;
      submitWave = 0;
    }
    // {
      "hosts/lab/h-node.nix" = validHost "h-node" extra;
    };

  remoteExecutionFiles = actionMemoryGiB: {
    "users/inventory-user.nix" = validUser "inventory-user";
    "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
    "hosts/lab/h-worker.nix" = validHost "h-worker" "remote_execution_worker = { };";
    "clusters/c-build.nix" = ''
      {
        id = "c-build";
        ownership = {
          class = "personal";
          owner = "inventory-user";
        };
        members.hosts = [ "h-worker" ];
        remote_execution = {
          scheduler = "h-worker";
          storage = [ "h-worker" ];
          action_memory_gib = ${toString actionMemoryGiB};
        };
      }
    '';
  };

  hostList = ids: "[ ${lib.concatMapStringsSep " " builtins.toJSON ids} ]";

  nixFarmFiles =
    {
      builders ? [
        "h-build-1"
        "h-build-2"
        "h-build-3"
      ],
      storage ? builders,
      limits ? ''
        nix_builds = {
          jobs = 2;
          memory_mib = 4096;
        };
      '',
    }:
    {
      "users/inventory-user.nix" = validUser "inventory-user";
      "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
      "hosts/lab/h-control.nix" = validHost "h-control" "";
      "hosts/lab/h-build-1.nix" = validHost "h-build-1" limits;
      "hosts/lab/h-build-2.nix" = validHost "h-build-2" limits;
      "hosts/lab/h-build-3.nix" = validHost "h-build-3" limits;
      "clusters/c-farm.nix" = ''
        {
          id = "c-farm";
          ownership = {
            class = "personal";
            owner = "inventory-user";
          };
          members.hosts = [ "h-control" "h-build-1" "h-build-2" "h-build-3" ];
          nix_farm = {
            scheduler = "h-control";
            builders = ${hostList builders};
            storage = ${hostList storage};
            systems = [ "x86_64-linux" ];
            cache_public_key = "c-farm-1:YjokPW8ICNZ2TDnRq/1KlrS+Y0L8tazVR7z9rg9NNJY=";
          };
        }
      '';
    };

  controller = ''
    deploy = {
      controller = true;
      cache_public_key = "test-cache-1:AAAA";
    };
  '';

  validHost = id: extra: ''
    {
      id = "${id}";
      deployment_roles = [ "compute-role" ];
      topology_roles = [ "compute" ];
      state = "provisioned";
      location.kind = "workstation";
      ownership = {
        class = "personal";
        owner = "inventory-user";
      };
      hardware = {
        arch = "x86_64-linux";
        cpu_vendor = "amd";
        cpu_sockets = 1;
        cpu_cores_per_socket = 4;
        cpu_threads_per_core = 2;
        ram_mib = 16384;
      };
      ${extra}
    }
  '';

  serviceFiles =
    clusters:
    {
      "users/inventory-user.nix" = validUser "inventory-user";
      "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
    }
    // lib.concatMapAttrs (
      cid: c:
      lib.listToAttrs (map (hid: lib.nameValuePair "hosts/lab/${hid}.nix" (validHost hid "")) c.hosts)
      // {
        "clusters/${cid}.nix" = ''
          {
            id = "${cid}";
            ownership = {
              class = "personal";
              owner = "inventory-user";
            };
            members.hosts = [ ${lib.concatMapStringsSep " " (hid: ''"${hid}"'') c.hosts} ];
            network.services = ${c.services};
          }
        '';
      }
    ) clusters;

  validNetwork =
    {
      prefix ? "192.168.69.0/24",
      tailnetRouter ? ''"h-router"'',
    }:
    ''
      {
        id = "lan";
        prefix_v4 = "${prefix}";
        gateway_v4 = "192.168.69.1";
        tailnet_router = ${tailnetRouter};
      }
    '';

  validRoutedHost =
    {
      id ? "desk",
      network ? "lan",
      ipv4 ? "192.168.69.231",
      access ? ''{ users = [ { user = "guest"; ports = [ 22 ]; } ]; }'',
    }:
    ''
      { lib, ... }:
      {
        id = "${id}";
        network = "${network}";
        ipv4 = "${ipv4}";
        access = ${access};
      }
    '';

  ociHostFiles =
    {
      provider ? ''"oracle"'',
      region ? ''"eu-zurich-1"'',
      securityList ? ''"ocid1.securitylist.oc1.eu-zurich-1.aaaaaaaaexample"'',
      vcnCidr ? ''"10.0.0.0/16"'',
    }:
    {
      "users/inventory-user.nix" = validUser "inventory-user";
      "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
      "hosts/lab/h-oci.nix" = validHost "h-oci" ''
        location.provider = ${provider};
        oci = {
          region = ${region};
          security_list = ${securityList};
          vcn_cidr = ${vcnCidr};
        };
      '';
    };

  routedHostFiles =
    {
      router ? validHost "h-router" "",
      network ? validNetwork { },
      routedHosts ? {
        desk = validRoutedHost { };
      },
    }:
    {
      "users/inventory-user.nix" = validUser "inventory-user";
      "users/guest.nix" = validUser "guest";
      "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
      "hosts/lab/h-router.nix" = router;
      "networks/lan.nix" = network;
      "teams/guests.nix" = ''
        {
          id = "guests";
          members = [ { user = "guest"; } ];
        }
      '';
    }
    // lib.mapAttrs' (id: text: lib.nameValuePair "routed-hosts/${id}.nix" text) routedHosts;

  cases = {
    duplicate-id = {
      desc = "two entity files with the same `id` field throw";
      expectFail = true;
      files = {
        "users/duplicate-user-a.nix" = validUser "shared-user";
        "users/duplicate-user-b.nix" =
          lib.replaceStrings [ ''username = "shared-user"'' ] [ ''username = "duplicate-user-b"'' ]
            (validUser "shared-user");
      };
    };

    missing-id = {
      desc = "entity file without an `id` field throws";
      expectFail = true;
      files = {
        "users/orphan.nix" = ''
          {
            kind = "human";
            cohort = "staff";
            headscale_user = "orphan";
            system_account = {
              username = "orphan";
              uid = 1000;
              shell = "bash";
            };
            keys = {
              ssh = [ ];
              age = [ ];
              u2f = [ ];
            };
          }
        '';
      };
    };

    basename-mismatch = {
      desc = "file basename != declared id throws";
      expectFail = true;
      files = {
        "users/wrong.nix" = validUser "right";
      };
    };

    host-class-personal-no-owner = {
      desc = "host with ownership.class=personal must declare an owner";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "teams/t-test.nix" = ''
          {
            id = "t-test";
            description = "test team";
            maintainers = [ "inventory-user" ];
            members = [
              {
                user = "inventory-user";
                role = "member";
              }
            ];
          }
        '';
        "hosts/personal/h-personal.nix" = ''
          {
            id = "h-personal";
            deployment_roles = [ "compute-role" ];
            topology_roles = [ "compute" ];
            state = "provisioned";
            location.kind = "laptop";
            ownership = {
              class = "personal";
              team = "t-test";
            };
            hardware.arch = "x86_64-linux";
          }
        '';
      };
    };

    host-nic-unknown-network = {
      desc = "host.nics[].network must reference a declared network";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-nicnet.nix" = ''
          {
            id = "h-nicnet";
            deployment_roles = [ "compute-role" ];
            topology_roles = [ "compute" ];
            state = "provisioned";
            location.kind = "workstation";
            ownership = {
              class = "personal";
              owner = "inventory-user";
            };
            hardware.arch = "x86_64-linux";
            nics = [
              {
                name = "eth0";
                mac = "00:11:22:33:44:55";
                network = "nonexistent-network";
                role = "data";
              }
            ];
          }
        '';
      };
    };

    switch-port-unknown-peer = {
      desc = "switch port.peer must reference a host/switch (or be tagged external)";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "sites/test-site.nix" = ''
          {
            id = "test-site";
            description = "test site";
          }
        '';
        "racks/rk-test.nix" = ''
          {
            id = "rk-test";
            site = "test-site";
            description = "test rack";
          }
        '';
        "networks/net-mgmt.nix" = ''
          {
            id = "net-mgmt";
            kind = "mgmt";
            cidr_v4 = "10.0.0.0/24";
          }
        '';
        "switches/sw-test.nix" = ''
          {
            id = "sw-test";
            description = "test switch";
            role = "leaf";
            state = "provisioned";
            location = {
              kind = "switch-rack";
              rack = "rk-test";
              site = "test-site";
            };
            ownership = {
              class = "personal";
              owner = "inventory-user";
            };
            mgmt_ipv4 = "10.0.0.10/24";
            mgmt_network = "net-mgmt";
            hardware = {
              vendor = "test";
              model = "test-model";
              os = "openwrt";
            };
            ports.eth1 = {
              name = "eth1";
              role = "downlink-host";
              peer = "nonexistent-peer";
            };
          }
        '';
      };
    };

    switch-mgmt-network-unknown = {
      desc = "switch.mgmt_network must reference a declared network";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "sites/test-site.nix" = ''
          {
            id = "test-site";
            description = "test site";
          }
        '';
        "racks/rk-test.nix" = ''
          {
            id = "rk-test";
            site = "test-site";
            description = "test rack";
          }
        '';
        "switches/sw-test.nix" = ''
          {
            id = "sw-test";
            description = "test switch";
            role = "leaf";
            state = "provisioned";
            location = {
              kind = "switch-rack";
              rack = "rk-test";
              site = "test-site";
            };
            ownership = {
              class = "personal";
              owner = "inventory-user";
            };
            mgmt_network = "nonexistent-network";
            hardware = {
              vendor = "test";
              model = "test-model";
              os = "openwrt";
            };
          }
        '';
      };
    };

    impermanence-requires-supported-layout = {
      desc = "enabled impermanence requires managed btrfs-lvm or btrfs-single";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-impermanent.nix" = validHost "h-impermanent" ''
          disko = {
            root_disk = "/dev/vda";
            layout = "ext4-single";
            managed = true;
          };
          impermanence.enable = true;
        '';
      };
    };

    impermanence-accepts-btrfs-single = {
      desc = "enabled impermanence accepts managed btrfs-single";
      expectFail = false;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-impermanent.nix" = validHost "h-impermanent" ''
          disko = {
            root_disk = "/dev/vda";
            layout = "btrfs-single";
            managed = true;
          };
          impermanence.enable = true;
        '';
      };
    };

    installer-requires-stable-managed-disk = {
      desc = "installer opt-in requires managed Disko with a stable by-id disk";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-installer.nix" = validHost "h-installer" ''
          disko = {
            root_disk = "/dev/vda";
            layout = "ext4-single";
            managed = true;
            installer.enable = true;
          };
        '';
      };
    };

    installer-accepts-stable-managed-disk = {
      desc = "installer opt-in accepts a managed Linux host with a by-id disk";
      expectFail = false;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-installer.nix" = validHost "h-installer" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-installer-disk";
            layout = "ext4-single";
            managed = true;
            installer.enable = true;
          };
        '';
      };
    };

    encryption-requires-managed-disk = {
      desc = "disk encryption requires managed Disko";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-encrypted.nix" = validHost "h-encrypted" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "btrfs-lvm";
            encryption.unlock = "passphrase";
          };
        '';
      };
    };

    encryption-rejects-zfs = {
      desc = "disk encryption rejects zfs-single, which needs ZFS native encryption";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-encrypted.nix" = validHost "h-encrypted" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "zfs-single";
            managed = true;
            encryption.unlock = "passphrase";
          };
        '';
      };
    };

    encryption-rejects-hibernation-outside-luks = {
      desc = "encrypted hibernation requires the swap inside the LUKS volume of btrfs-lvm";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-encrypted.nix" = validHost "h-encrypted" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "btrfs-single";
            managed = true;
            encryption.unlock = "tpm2-pin";
          };
          hibernation = true;
          monitoring.always_on = false;
        '';
      };
    };

    encryption-accepts-hibernation-on-btrfs-lvm = {
      desc = "encrypted btrfs-lvm accepts hibernation and the installer";
      expectFail = false;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-encrypted.nix" = validHost "h-encrypted" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "btrfs-lvm";
            managed = true;
            encryption.unlock = "tpm2-pin";
            installer.enable = true;
          };
          hibernation = true;
          monitoring.always_on = false;
        '';
      };
    };

    local-storage-accepts-scratch-disk = {
      desc = "local_storage accepts a by-id disk for /scratch";
      expectFail = false;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-storage.nix" = validHost "h-storage" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "ext4-single";
            managed = true;
          };
          local_storage = {
            scratch.disk = "/dev/disk/by-id/test-scratch-disk";
            persistent_tmp = [ "opencode" ];
          };
        '';
      };
    };

    local-storage-accepts-extra-scratch-disks = {
      desc = "local_storage accepts more by-id disks for /scratch";
      expectFail = false;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-storage.nix" = validHost "h-storage" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "ext4-single";
            managed = true;
          };
          local_storage.scratch = {
            disk = "/dev/disk/by-id/test-scratch-disk";
            extra_disks = [ "/dev/disk/by-id/test-extra-disk" ];
          };
        '';
      };
    };

    local-storage-rejects-tmp-disk = {
      desc = "local_storage cannot put /tmp on a disk";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-storage.nix" = validHost "h-storage" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "ext4-single";
            managed = true;
          };
          local_storage.tmp.disk = "/dev/disk/by-id/test-tmp-disk";
        '';
      };
    };

    local-storage-rejects-unstable-disk = {
      desc = "local_storage disks must be /dev/disk/by-id paths";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-storage.nix" = validHost "h-storage" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "ext4-single";
            managed = true;
          };
          local_storage.scratch.disk = "/dev/nvme1n1";
        '';
      };
    };

    local-storage-rejects-root-disk = {
      desc = "local_storage.scratch.disk must not be the root disk";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-storage.nix" = validHost "h-storage" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "ext4-single";
            managed = true;
          };
          local_storage.scratch.disk = "/dev/disk/by-id/test-root-disk";
        '';
      };
    };

    local-storage-rejects-extra-disks-without-scratch-disk = {
      desc = "local_storage.scratch.extra_disks requires a scratch disk";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-storage.nix" = validHost "h-storage" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "ext4-single";
            managed = true;
          };
          local_storage.scratch.extra_disks = [ "/dev/disk/by-id/test-extra-disk" ];
        '';
      };
    };

    local-storage-rejects-repeated-disk = {
      desc = "local_storage disks are unique";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-storage.nix" = validHost "h-storage" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "ext4-single";
            managed = true;
          };
          local_storage.scratch = {
            disk = "/dev/disk/by-id/test-scratch-disk";
            extra_disks = [ "/dev/disk/by-id/test-scratch-disk" ];
          };
        '';
      };
    };

    local-storage-rejects-root-disk-as-extra-disk = {
      desc = "local_storage.scratch.extra_disks must not hold the root disk";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-storage.nix" = validHost "h-storage" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "ext4-single";
            managed = true;
          };
          local_storage.scratch = {
            disk = "/dev/disk/by-id/test-scratch-disk";
            extra_disks = [ "/dev/disk/by-id/test-root-disk" ];
          };
        '';
      };
    };

    local-storage-requires-managed-disko = {
      desc = "local_storage disks require managed Disko";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-storage.nix" = validHost "h-storage" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "ext4-single";
            managed = false;
          };
          local_storage.scratch.disk = "/dev/disk/by-id/test-scratch-disk";
        '';
      };
    };

    local-storage-rejects-persistent-tmp-without-scratch = {
      desc = "local_storage.persistent_tmp requires a scratch disk";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-storage.nix" = validHost "h-storage" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "ext4-single";
            managed = true;
          };
          local_storage.persistent_tmp = [ "opencode" ];
        '';
      };
    };

    local-storage-rejects-duplicate-persistent-tmp = {
      desc = "local_storage.persistent_tmp entries are unique";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-storage.nix" = validHost "h-storage" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "ext4-single";
            managed = true;
          };
          local_storage = {
            scratch.disk = "/dev/disk/by-id/test-scratch-disk";
            persistent_tmp = [
              "opencode"
              "opencode"
            ];
          };
        '';
      };
    };

    local-storage-rejects-path-in-persistent-tmp = {
      desc = "local_storage.persistent_tmp entries are names, not paths";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-storage.nix" = validHost "h-storage" ''
          disko = {
            root_disk = "/dev/disk/by-id/test-root-disk";
            layout = "ext4-single";
            managed = true;
          };
          local_storage = {
            scratch.disk = "/dev/disk/by-id/test-scratch-disk";
            persistent_tmp = [ "../etc" ];
          };
        '';
      };
    };

    impermanence-disabled-rejects-payload = {
      desc = "disabled impermanence rejects persistence payload";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-persist.nix" = validHost "h-persist" ''
          impermanence.persisted_paths = [ "/var/log" ];
        '';
      };
    };

    monitoring-disabled-rejects-always-on = {
      desc = "disabled monitoring rejects always_on=true";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-monitor.nix" = validHost "h-monitor" ''
          monitoring = {
            enabled = false;
            always_on = true;
          };
        '';
      };
    };

    hibernation-rejects-always-on = {
      desc = "a hibernating host rejects always_on=true";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-sleeper.nix" = validHost "h-sleeper" ''
          hibernation = true;
        '';
      };
    };

    hibernation-accepts-optional-monitoring = {
      desc = "a hibernating host with always_on=false loads";
      expectFail = false;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-sleeper.nix" = validHost "h-sleeper" ''
          hibernation = true;
          monitoring.always_on = false;
        '';
      };
    };

    deploy-accepts-one-controller-and-a-dated-hold = {
      desc = "one provisioned deploy controller and a reasoned hold load";
      expectFail = false;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-controller.nix" = validHost "h-controller" controller;
        "hosts/lab/h-held.nix" = validHost "h-held" ''
          deploy.hold = {
            reason = "tapeout";
            until = "2026-12-31";
          };
        '';
      };
    };

    hardware-rejects-a-hybrid-gpu-without-bus-ids = {
      desc = "a hybrid GPU needs the PCI bus IDs of both GPUs for PRIME offload";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-hybrid.nix" =
          lib.replaceStrings
            [ "ram_mib = 16384;" ]
            [ ''ram_mib = 16384; gpu = "amd+nvidia"; gpu_bus_ids.amd = "PCI:6:0:0";'' ]
            (validHost "h-hybrid" "");
      };
    };

    hardware-accepts-a-hybrid-gpu-with-bus-ids = {
      desc = "a hybrid GPU with both PCI bus IDs loads";
      expectFail = false;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-hybrid.nix" =
          lib.replaceStrings
            [ "ram_mib = 16384;" ]
            [
              ''ram_mib = 16384; gpu = "amd+nvidia"; gpu_bus_ids = { amd = "PCI:6:0:0"; nvidia = "PCI:1:0:0"; };''
            ]
            (validHost "h-hybrid" "");
      };
    };

    deploy-rejects-a-cache-key-outside-the-controller = {
      desc = "only the deploy controller has a cache of the deployments";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-controller.nix" = validHost "h-controller" controller;
        "hosts/lab/h-other.nix" = validHost "h-other" ''deploy.cache_public_key = "test-cache-1:AAAA";'';
      };
    };

    host-rejects-a-label-that-a-field-replaces = {
      desc = "a fact with a typed field is not a label";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-labelled.nix" = validHost "h-labelled" ''labels.hibernation = "true";'';
      };
    };

    host-accepts-a-free-label = {
      desc = "a label without a typed field loads";
      expectFail = false;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-labelled.nix" = validHost "h-labelled" ''labels.firmware_version = "1.2";'';
      };
    };

    deploy-rejects-a-controller-without-cache-key = {
      desc = "the deploy controller serves its cache, so it names the key of the cache";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-controller.nix" = validHost "h-controller" "deploy.controller = true;";
      };
    };

    deploy-rejects-two-controllers = {
      desc = "a fleet has at most one deploy controller";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-controller-a.nix" = validHost "h-controller-a" controller;
        "hosts/lab/h-controller-b.nix" = validHost "h-controller-b" controller;
      };
    };

    deploy-rejects-an-unprovisioned-controller = {
      desc = "the deploy controller must be a provisioned tailnet host";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-controller.nix" =
          lib.replaceStrings [ ''state = "provisioned";'' ] [ ''state = "provisioning";'' ]
            (validHost "h-controller" controller);
      };
    };

    deploy-accepts-a-push-host = {
      desc = "a push host of the controller's system loads";
      expectFail = false;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-controller.nix" = validHost "h-controller" controller;
        "hosts/lab/h-pushed.nix" = validHost "h-pushed" ''deploy.delivery = "push";'';
      };
    };

    deploy-rejects-a-push-host-without-controller = {
      desc = "a push host needs a deploy controller to build and copy its generation";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-pushed.nix" = validHost "h-pushed" ''deploy.delivery = "push";'';
      };
    };

    deploy-rejects-a-push-host-of-another-system = {
      desc = "the controller builds push hosts, so they share its system";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-controller.nix" = validHost "h-controller" controller;
        "hosts/lab/h-pushed.nix" =
          lib.replaceStrings [ ''arch = "x86_64-linux";'' ] [ ''arch = "aarch64-linux";'' ]
            (validHost "h-pushed" ''deploy.delivery = "push";'');
      };
    };

    deploy-rejects-a-hold-without-reason = {
      desc = "a deploy hold needs a reason";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-held.nix" = validHost "h-held" ''deploy.hold.reason = " ";'';
      };
    };

    slurm-node-attributes-require-partition = {
      desc = "Slurm node fields require partition membership";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-slurm-fields.nix" = validHost "h-slurm-fields" ''
          slurm_features = [ "gpu" ];
        '';
      };
    };

    system-reserved-requires-partition = {
      desc = "system_reserved requires partition membership";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-reserved.nix" = validHost "h-reserved" ''
          system_reserved.memory_mib = 2048;
        '';
      };
    };

    slurm-node-requires-system-reserved = {
      desc = "a Slurm node declares the memory that Slurm leaves to the host";
      expectFail = true;
      files = slurmNodeFiles "";
    };

    slurm-node-rejects-a-reserve-of-all-memory = {
      desc = "system_reserved leaves memory to Slurm jobs";
      expectFail = true;
      files = slurmNodeFiles "system_reserved.memory_mib = 16384;";
    };

    slurm-node-rejects-builds-that-take-the-memory-of-the-jobs = {
      desc = "system_reserved and nix_builds leave memory to Slurm jobs";
      expectFail = true;
      files = slurmNodeFiles ''
        system_reserved.memory_mib = 8192;
        nix_builds = {
          jobs = 2;
          memory_mib = 8192;
        };
      '';
    };

    slurm-node-accepts-a-memory-limit-of-the-nix-builds = {
      desc = "a Slurm node limits the memory of its Nix builds";
      expectFail = false;
      files = slurmNodeFiles ''
        system_reserved.memory_mib = 2048;
        nix_builds = {
          jobs = 2;
          memory_mib = 4096;
        };
      '';
    };

    nix-builds-rejects-a-limit-of-all-memory = {
      desc = "nix_builds.memory_mib is below hardware.ram_mib";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-builder.nix" = validHost "h-builder" ''
          nix_builds = {
            jobs = 2;
            memory_mib = 16384;
          };
        '';
      };
    };

    slurm-node-accepts-a-hybrid-cpu = {
      desc = "a Slurm node declares the efficiency cores of a hybrid CPU";
      expectFail = false;
      files = slurmNodeFiles ''
        hardware.cpu_efficiency_cores_per_socket = 4;
        system_reserved.memory_mib = 2048;
      '';
    };

    remote-execution-accepts-an-action-memory-limit-within-the-workers = {
      desc = "a cluster limits the memory of one action";
      expectFail = false;
      files = remoteExecutionFiles 8;
    };

    remote-execution-rejects-an-action-memory-limit-above-a-worker = {
      desc = "the memory limit of one action fits in the memory of every worker";
      expectFail = true;
      files = remoteExecutionFiles 32;
    };

    nix-farm-accepts-a-scheduler-with-builders-and-three-storage-hosts = {
      desc = "a cluster declares a Nix build farm";
      expectFail = false;
      files = nixFarmFiles { };
    };

    nix-farm-rejects-a-scheduler-that-builds = {
      desc = "the scheduler host of a Nix build farm runs no builds";
      expectFail = true;
      files = nixFarmFiles {
        builders = [
          "h-control"
          "h-build-1"
        ];
        storage = [ "h-build-1" ];
      };
    };

    nix-farm-rejects-a-builder-without-limits = {
      desc = "every builder of a Nix build farm declares nix_builds";
      expectFail = true;
      files = nixFarmFiles { limits = ""; };
    };

    nix-farm-rejects-two-storage-hosts = {
      desc = "a Nix build farm keeps its cache on one host, or on three and more";
      expectFail = true;
      files = nixFarmFiles {
        storage = [
          "h-build-1"
          "h-build-2"
        ];
      };
    };

    nix-farm-rejects-a-storage-host-outside-the-cluster = {
      desc = "the hosts of a Nix build farm are members of its cluster";
      expectFail = true;
      files = nixFarmFiles {
        storage = [ "h-absent" ];
      };
    };

    orphan-ssh-trust-intent = {
      desc = "ssh_trust_intent requires a matching ssh_trust key";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-ssh-intent.nix" = validHost "h-ssh-intent" ''
          ssh_trust_intent.root.allow_paths = [ "lan" ];
        '';
      };
    };

    deployment-role-rejects-removed-tunables = {
      desc = "unimplemented deployment role tunables are rejected by the schema";
      expectFail = true;
      files = {
        "deployment-roles/compute-role.nix" = ''
          {
            id = "compute-role";
            tunables = { };
          }
        '';
      };
    };

    deployment-role-requires-explicit-module-owner = {
      desc = "deployment role module references require an infra: or self: owner";
      expectFail = true;
      files."deployment-roles/compute-role.nix" = ''
        {
          id = "compute-role";
          modules = [ "services/base" ];
        }
      '';
    };

    deployment-role-rejects-path-traversal = {
      desc = "deployment role module references cannot escape their modules root";
      expectFail = true;
      files."deployment-roles/compute-role.nix" = ''
        {
          id = "compute-role";
          modules = [ "self:services/../../outside" ];
        }
      '';
    };

    host-requires-explicit-topology-role = {
      desc = "a buildable host cannot infer topology from deployment composition";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-no-topology.nix" = ''
          {
            id = "h-no-topology";
            deployment_roles = [ "compute-role" ];
            topology_roles = [ ];
            state = "provisioned";
            location.kind = "workstation";
            ownership = {
              class = "personal";
              owner = "inventory-user";
            };
            hardware = {
              arch = "x86_64-linux";
              cpu_vendor = "amd";
              cpu_sockets = 1;
              cpu_cores_per_socket = 2;
              cpu_threads_per_core = 1;
              ram_mib = 2048;
            };
          }
        '';
      };
    };

    removed-admin-cohort-is-rejected = {
      desc = "global administration cannot be encoded as an identity cohort";
      expectFail = true;
      files."users/legacy-admin.nix" = ''
        {
          id = "legacy-admin";
          cohort = "admin";
        }
      '';
    };

    conflicting-unix-tiers-are-rejected = {
      desc = "one user cannot resolve to conflicting Unix tiers on a cluster";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "unix-access-tiers/admin.nix" = validUnixTier "admin";
        "unix-access-tiers/viewer.nix" = validUnixTier "viewer";
        "teams/tier-team.nix" = ''
          {
            id = "tier-team";
            members = [
              {
                user = "inventory-user";
                role = "member";
              }
            ];
          }
        '';
        "hosts/lab/h-tier-conflict.nix" = validHost "h-tier-conflict" "";
        "clusters/c-tier-conflict.nix" = ''
          {
            id = "c-tier-conflict";
            ownership = {
              class = "personal";
              owner = "inventory-user";
            };
            members.hosts = [ "h-tier-conflict" ];
            access.teams = [
              {
                team = "tier-team";
                unix_tier = "admin";
              }
            ];
            access.users = [
              {
                user = "inventory-user";
                unix_tier = "viewer";
              }
            ];
          }
        '';
      };
    };

    unix-tier-map-rejects-unknown-team-role = {
      desc = "team Unix-tier maps accept only declared team roles and default";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "unix-access-tiers/admin.nix" = validUnixTier "admin";
        "teams/tier-team.nix" = ''
          {
            id = "tier-team";
            members = [
              {
                user = "inventory-user";
                role = "member";
              }
            ];
          }
        '';
        "clusters/c-tier-map.nix" = ''
          {
            id = "c-tier-map";
            ownership = {
              class = "personal";
              owner = "inventory-user";
            };
            access.teams = [
              {
                team = "tier-team";
                unix_tier = {
                  default = "admin";
                  operator = "admin";
                };
              }
            ];
          }
        '';
      };
    };

    unix-tier-rejects-root-when-ssh-is-denied = {
      desc = "a Unix tier cannot propagate root keys while denying SSH";
      expectFail = true;
      files."unix-access-tiers/contradictory.nix" = ''
        {
          id = "contradictory";
          ssh.allowed = false;
          root_ssh = true;
        }
      '';
    };

    single-user-cluster-rejects-root-for-non-owners = {
      desc = "a single-user cluster cannot grant a sudo tier to a non-owner";
      expectFail = true;
      files = clusterAccessFiles {
        kind = "single-user";
        tier = "root";
      };
    };

    single-user-cluster-rejects-root-equivalent-groups = {
      desc = "a single-user cluster treats root-equivalent groups as root";
      expectFail = true;
      files = clusterAccessFiles {
        kind = "single-user";
        tier = "container";
      };
    };

    single-user-cluster-allows-unprivileged-non-owners = {
      desc = "a single-user cluster may grant an unprivileged tier to a non-owner";
      expectFail = false;
      files = clusterAccessFiles {
        kind = "single-user";
        tier = "plain";
      };
    };

    single-user-cluster-allows-root-for-owning-team-admins = {
      desc = "admins of the owning team may hold root in a single-user cluster";
      expectFail = false;
      files = clusterAccessFiles {
        kind = "single-user";
        tier = "root";
        ownership = ''team = "owners";'';
      };
    };

    shared-cluster-allows-root-for-non-owners = {
      desc = "a shared cluster may grant root to users outside the owning team";
      expectFail = false;
      files = clusterAccessFiles {
        kind = "shared";
        tier = "root";
      };
    };

    deploy-accepts-a-slurm-cluster-in-one-wave = {
      desc = "Slurm daemons share one wave and submit hosts may follow later";
      expectFail = false;
      files = slurmDeployFiles {
        controllerWave = 1;
        nodeWave = 1;
        submitWave = 2;
      };
    };

    deploy-rejects-slurm-daemons-in-different-waves = {
      desc = "slurmctld and slurmd hosts upgrade in the same wave";
      expectFail = true;
      files = slurmDeployFiles {
        controllerWave = 1;
        nodeWave = 0;
        submitWave = 1;
      };
    };

    deploy-rejects-submit-hosts-before-their-controller = {
      desc = "Slurm client commands never run ahead of slurmctld";
      expectFail = true;
      files = slurmDeployFiles {
        controllerWave = 1;
        nodeWave = 1;
        submitWave = 0;
      };
    };

    scheduler-none-rejects-slurm-payload = {
      desc = "scheduler.kind=none rejects Slurm controllers";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-scheduler.nix" = validHost "h-scheduler" "";
        "clusters/c-test.nix" = ''
          {
            id = "c-test";
            ownership = {
              class = "personal";
              owner = "inventory-user";
            };
            members.hosts = [ "h-scheduler" ];
            scheduler = {
              kind = "none";
              controllers = [ "h-scheduler" ];
            };
          }
        '';
      };
    };

    cluster-fs-rejects-unselected-payload = {
      desc = "cluster_fs accepts exactly the selected backend payload";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-fs.nix" = validHost "h-fs" "";
        "clusters/c-fs.nix" = ''
          {
            id = "c-fs";
            ownership = {
              class = "personal";
              owner = "inventory-user";
            };
            members.hosts = [ "h-fs" ];
            cluster_fs = {
              backend = "nfs";
              nfs = {
                server = "nfs.example";
                export = "/srv/data";
              };
              cephfs = {
                fsid = "00000000-0000-0000-0000-000000000000";
                monitors = [ "mon-0:6789" ];
              };
            };
          }
        '';
      };
    };

    virt-guest-requires-tagged-payload = {
      desc = "kvm-guest location requires virt.role=guest and complete guest payload";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-guest.nix" = ''
          {
            id = "h-guest";
            deployment_roles = [ "compute-role" ];
            topology_roles = [ "compute" ];
            state = "provisioned";
            location.kind = "kvm-guest";
            ownership = {
              class = "personal";
              owner = "inventory-user";
            };
            hardware = {
              arch = "x86_64-linux";
              cpu_vendor = "amd";
              cpu_sockets = 1;
              cpu_cores_per_socket = 2;
              cpu_threads_per_core = 1;
              ram_mib = 2048;
            };
          }
        '';
      };
    };

    minimal-valid = {
      desc = "a minimum-viable inventory loads without throwing";
      expectFail = false;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-min.nix" = ''
          {
            id = "h-min";
            deployment_roles = [ "compute-role" ];
            topology_roles = [ "compute" ];
            state = "provisioned";
            location.kind = "workstation";
            ownership = {
              class = "personal";
              owner = "inventory-user";
            };
            hardware = {
              arch = "x86_64-linux";
              cpu_vendor = "amd";
              cpu_sockets = 1;
              cpu_cores_per_socket = 4;
              cpu_threads_per_core = 2;
              ram_mib = 16384;
            };
          }
        '';
      };
    };

    service-accepts-served-role = {
      desc = "a cluster service served by a role that has a node loads";
      expectFail = false;
      files = serviceFiles {
        "c-svc" = {
          hosts = [ "h-svc" ];
          services = ''{ api = { port = 8317; role = "compute"; }; }'';
        };
      };
    };

    service-rejects-role-without-node = {
      desc = "a cluster service served by a role without nodes is rejected";
      expectFail = true;
      files = serviceFiles {
        "c-svc" = {
          hosts = [ "h-svc" ];
          services = ''{ api = { port = 8317; role = "controller"; }; }'';
        };
      };
    };

    service-rejects-unknown-client = {
      desc = "a cluster service with an unknown client cluster is rejected";
      expectFail = true;
      files = serviceFiles {
        "c-svc" = {
          hosts = [ "h-svc" ];
          services = ''{ api = { port = 8317; role = "compute"; clients = [ "c-missing" ]; }; }'';
        };
      };
    };

    service-rejects-duplicate-name = {
      desc = "two clusters cannot declare the same service name";
      expectFail = true;
      files = serviceFiles {
        "c-a" = {
          hosts = [ "h-a" ];
          services = ''{ api = { port = 8317; role = "compute"; }; }'';
        };
        "c-b" = {
          hosts = [ "h-b" ];
          services = ''{ api = { port = 8318; role = "compute"; }; }'';
        };
      };
    };

    routed-host-accepts-valid = {
      desc = "a routed host on a network with a tailnet router loads";
      expectFail = false;
      files = routedHostFiles { };
    };

    routed-host-accepts-team-grant = {
      desc = "a routed host can grant a team";
      expectFail = false;
      files = routedHostFiles {
        routedHosts.desk = validRoutedHost {
          access = ''{ teams = [ { team = "guests"; ports = [ 22 ]; } ]; }'';
        };
      };
    };

    routed-host-accepts-user-range = {
      desc = "routed host user grants can be built from a range";
      expectFail = false;
      files =
        routedHostFiles {
          routedHosts.desk = validRoutedHost {
            access = ''{ users = map (i: { user = "guest-''${toString i}"; ports = [ 22 ]; }) (lib.range 0 1); }'';
          };
        }
        // {
          "users/guest-0.nix" = validUser "guest-0";
          "users/guest-1.nix" = validUser "guest-1";
        };
    };

    routed-host-rejects-unknown-network = {
      desc = "a routed host on an unknown network is rejected";
      expectFail = true;
      files = routedHostFiles {
        routedHosts.desk = validRoutedHost { network = "missing"; };
      };
    };

    routed-host-rejects-network-without-router = {
      desc = "a routed host on a network without a tailnet router is rejected";
      expectFail = true;
      files = routedHostFiles {
        network = validNetwork { tailnetRouter = "null"; };
      };
    };

    routed-host-rejects-address-outside-network = {
      desc = "a routed host address must be inside its network";
      expectFail = true;
      files = routedHostFiles {
        routedHosts.desk = validRoutedHost { ipv4 = "192.168.70.231"; };
      };
    };

    routed-host-rejects-gateway-address = {
      desc = "a routed host cannot take the gateway address of its network";
      expectFail = true;
      files = routedHostFiles {
        routedHosts.desk = validRoutedHost { ipv4 = "192.168.69.1"; };
      };
    };

    routed-host-rejects-prefix-address = {
      desc = "a routed host address must be a single IPv4 address";
      expectFail = true;
      files = routedHostFiles {
        routedHosts.desk = validRoutedHost { ipv4 = "192.168.69.0/24"; };
      };
    };

    routed-host-rejects-unknown-user = {
      desc = "a routed host grant for an unknown user is rejected";
      expectFail = true;
      files = routedHostFiles {
        routedHosts.desk = validRoutedHost {
          access = ''{ users = [ { user = "nobody"; ports = [ 22 ]; } ]; }'';
        };
      };
    };

    routed-host-rejects-unknown-team = {
      desc = "a routed host grant for an unknown team is rejected";
      expectFail = true;
      files = routedHostFiles {
        routedHosts.desk = validRoutedHost {
          access = ''{ teams = [ { team = "nobody"; ports = [ 22 ]; } ]; }'';
        };
      };
    };

    routed-host-rejects-duplicate-user-grant = {
      desc = "a routed host cannot grant the same user twice";
      expectFail = true;
      files = routedHostFiles {
        routedHosts.desk = validRoutedHost {
          access = ''{ users = [ { user = "guest"; ports = [ 22 ]; } { user = "guest"; ports = [ 80 ]; } ]; }'';
        };
      };
    };

    routed-host-rejects-grant-without-ports = {
      desc = "a routed host grant without ports is rejected";
      expectFail = true;
      files = routedHostFiles {
        routedHosts.desk = validRoutedHost {
          access = ''{ users = [ { user = "guest"; ports = [ ]; } ]; }'';
        };
      };
    };

    routed-host-rejects-host-id = {
      desc = "a routed host cannot reuse the id of a host";
      expectFail = true;
      files = routedHostFiles {
        routedHosts.h-router = validRoutedHost { id = "h-router"; };
      };
    };

    routed-host-rejects-duplicate-address = {
      desc = "two routed hosts cannot share an IPv4 address";
      expectFail = true;
      files = routedHostFiles {
        routedHosts = {
          desk = validRoutedHost { };
          lab = validRoutedHost { id = "lab"; };
        };
      };
    };

    network-rejects-unknown-tailnet-router = {
      desc = "a network with an unknown tailnet router is rejected";
      expectFail = true;
      files = routedHostFiles {
        network = validNetwork { tailnetRouter = ''"h-missing"''; };
      };
    };

    network-rejects-tailnet-router-off-tailnet = {
      desc = "a network tailnet router must be a tailnet member";
      expectFail = true;
      files = routedHostFiles { router = validHost "h-router" "tailnet_member = false;"; };
    };

    tailnet-exit-node-accepts-member = {
      desc = "a tailnet member can be an exit node";
      expectFail = false;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-exit.nix" = validHost "h-exit" "tailnet_exit_node = true;";
      };
    };

    tailnet-exit-node-rejects-non-member = {
      desc = "an exit node must be a tailnet member";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-exit.nix" = validHost "h-exit" ''
          tailnet_member = false;
          tailnet_exit_node = true;
        '';
      };
    };

    tailnet-peer-relay-accepts-member = {
      desc = "a tailnet member can be a peer relay";
      expectFail = false;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-relay.nix" = validHost "h-relay" ''
          tailnet_peer_relay = {
            port = 443;
            public_ipv4 = "192.0.2.10";
          };
        '';
      };
    };

    tailnet-peer-relay-rejects-non-member = {
      desc = "a peer relay must be a tailnet member";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-relay.nix" = validHost "h-relay" ''
          tailnet_member = false;
          tailnet_peer_relay.port = 443;
        '';
      };
    };

    oci-accepts-oracle-host = {
      desc = "an Oracle host can declare the OCI security list of its subnet";
      expectFail = false;
      files = ociHostFiles { };
    };

    oci-accepts-security-list-with-extra-segment = {
      desc = "a security list OCID may carry the optional extra segment";
      expectFail = false;
      files = ociHostFiles {
        securityList = ''"ocid1.securitylist.oc1.eu-zurich-1.future.aaaaaaaaexample"'';
      };
    };

    oci-rejects-other-provider = {
      desc = "only an Oracle host can declare OCI resources";
      expectFail = true;
      files = ociHostFiles { provider = "null"; };
    };

    oci-rejects-other-resource = {
      desc = "the security list of a host is a security list OCID";
      expectFail = true;
      files = ociHostFiles { securityList = ''"ocid1.instance.oc1.eu-zurich-1.aaaaaaaaexample"''; };
    };

    oci-rejects-vcn-without-prefix = {
      desc = "the VCN of a host is an IPv4 prefix";
      expectFail = true;
      files = ociHostFiles { vcnCidr = ''"10.0.0.0"''; };
    };

    oci-rejects-malformed-region = {
      desc = "the region of a host is an OCI region name";
      expectFail = true;
      files = ociHostFiles { region = ''"Zurich"''; };
    };

    tailnet-peer-relay-rejects-public-ipv4-prefix = {
      desc = "the public address of a peer relay is a single IPv4 address";
      expectFail = true;
      files = {
        "users/inventory-user.nix" = validUser "inventory-user";
        "deployment-roles/compute-role.nix" = validDeploymentRole "compute-role";
        "hosts/lab/h-relay.nix" = validHost "h-relay" ''
          tailnet_peer_relay = {
            port = 443;
            public_ipv4 = "192.0.2.0/24";
          };
        '';
      };
    };

    network-rejects-retired-tailnet-router = {
      desc = "a network tailnet router cannot be retired";
      expectFail = true;
      files = routedHostFiles {
        router = lib.replaceStrings [ ''state = "provisioned";'' ] [ ''state = "retired";'' ] (
          validHost "h-router" ""
        );
      };
    };

    network-rejects-shared-cluster-tailnet-router = {
      desc = "a network tailnet router cannot share its cluster tag with other hosts";
      expectFail = true;
      files = routedHostFiles { } // {
        "hosts/lab/h-other.nix" = validHost "h-other" "";
        "clusters/c-shared.nix" = ''
          {
            id = "c-shared";
            ownership = {
              class = "personal";
              owner = "inventory-user";
            };
            members.hosts = [ "h-router" "h-other" ];
          }
        '';
      };
    };

    network-rejects-tailnet-router-without-prefix-length = {
      desc = "a network with a tailnet router needs a prefix length";
      expectFail = true;
      files = routedHostFiles {
        network = validNetwork { prefix = "192.168.69.0"; };
      };
    };
  };

  runCase =
    name: case:
    let
      root = mkInventoryRoot name case.files;
      result = tryLoad root;
      threw = !result.success;
      pass = threw == case.expectFail;
      verdict = if pass then "PASS" else "FAIL";
      expected = if case.expectFail then "throw" else "clean load";
      actual = if threw then "threw" else "loaded";
    in
    "${verdict} ${name}: ${case.desc} (expected=${expected}, actual=${actual})";

  results = lib.mapAttrsToList runCase cases;
  failed = builtins.filter (lib.hasPrefix "FAIL ") results;

  summary = lib.concatStringsSep "\n" results;
in
pkgs.runCommand "inventory-validation"
  {
    inherit summary;
    failCount = toString (builtins.length failed);
  }
  ''
    set -euo pipefail
    echo "$summary"
    echo "-- $failCount failure(s) --"
    if [ "$failCount" != "0" ]; then
      echo "FAIL: at least one inventory-validation case did not behave as expected"
      exit 1
    fi
    echo "all inventory-validation cases passed" > "$out"
  ''
