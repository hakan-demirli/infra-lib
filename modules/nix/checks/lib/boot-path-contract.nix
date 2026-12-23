{
  pkgs,
  self,
  inputs,
}:
let
  inherit (pkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;

  rootDisk = "/dev/disk/by-id/nvme-root";
  otherDisk = "/dev/disk/by-id/nvme-other";
  extraDisk = "/dev/disk/by-id/nvme-extra";

  evaluate =
    {
      host ? { },
      extraModule ? { },
    }:
    (inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {
        host = {
          id = "test-host";
          disko.root_disk = rootDisk;
        }
        // host;
        cluster = {
          users = { };
          usersOnHost.test-host = [ ];
          unixAccessTiers = { };
        };
      };
      modules = [
        inputs.disko.nixosModules.disko
        (self + "/modules/system/boot-path.nix")
        (self + "/modules/system/local-storage.nix")
        {
          boot.isContainer = true;
          system.stateVersion = "26.05";
        }
        extraModule
      ];
    }).config;

  disk = device: mountpoint: mountOptions: {
    type = "disk";
    inherit device;
    content = {
      type = "gpt";
      partitions.data = {
        size = "100%";
        content = {
          type = "filesystem";
          format = "ext4";
          inherit mountpoint mountOptions;
        };
      };
    };
  };
  root.disko.devices.disk.main = disk rootDisk "/" [ "defaults" ];

  failures =
    config: map (failed: failed.message) (lib.filter (entry: !entry.assertion) config.assertions);
  accepts = config: failures config == [ ];
  rejects = text: config: lib.any (lib.hasInfix text) (failures config);

  checks = {
    root-disk-holds-boot-paths = accepts (evaluate {
      extraModule = root;
    });
    optional-disk-below-boot-paths-is-accepted = accepts (evaluate {
      extraModule = lib.recursiveUpdate root {
        disko.devices.disk.data = disk otherDisk "/var/lib/data" [ "nofail" ];
      };
    });
    local-storage-is-accepted = accepts (evaluate {
      host.local_storage = {
        scratch = {
          disk = otherDisk;
          extra_disks = [ ];
        };
        persistent_tmp = [ "opencode" ];
      };
      extraModule = root;
    });
    joined-local-storage-is-accepted = accepts (evaluate {
      host.local_storage = {
        scratch = {
          disk = otherDisk;
          extra_disks = [ extraDisk ];
        };
        persistent_tmp = [ ];
      };
      extraModule = root;
    });

    optional-disk-on-tmp-is-rejected = rejects "/tmp has the mount option nofail" (evaluate {
      extraModule = lib.recursiveUpdate root {
        disko.devices.disk.data = disk otherDisk "/tmp" [ "nofail" ];
      };
    });
    optional-filesystem-above-a-boot-path-is-rejected =
      rejects "/var has the mount option nofail"
        (evaluate {
          extraModule = root // {
            fileSystems."/var" = {
              device = "/dev/disk/by-label/var";
              fsType = "ext4";
              options = [ "nofail" ];
            };
          };
        });
    required-filesystem-on-another-disk-is-rejected =
      rejects "/data is on the disk 'data', which is not the root disk"
        (evaluate {
          extraModule = lib.recursiveUpdate root {
            disko.devices.disk.data = disk otherDisk "/data" [ "defaults" ];
          };
        });
  };

  failed = lib.attrNames (lib.filterAttrs (_: passed: !passed) checks);
in
pkgs.runCommand "boot-path-contract"
  {
    failureCount = toString (lib.length failed);
    failureNames = lib.concatStringsSep "," failed;
  }
  ''
    if [ "$failureCount" != 0 ]; then
      echo "failed boot path contracts: $failureNames" >&2
      exit 1
    fi
    touch "$out"
  ''
