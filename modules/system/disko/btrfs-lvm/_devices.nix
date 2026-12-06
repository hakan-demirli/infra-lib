{
  lib,
  device,
  swapSize,
  separateHome ? true,
  encryption ? null,
}:
let
  luks = import ../_luks.nix;
  encrypted = encryption != null;
  swap = {
    size = swapSize;
    content = {
      type = "swap";
      resumeDevice = true;
    };
  };
in
{
  disk = {
    main = {
      inherit device;
      type = "disk";
      content = {
        type = "gpt";
        partitions = {
          boot = {
            name = "boot";
            size = "1M";
            type = "EF02";
          };
          esp = {
            name = "ESP";
            size = "1G";
            type = "EF00";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = [ "umask=0077" ];
            };
          };
        }
        // lib.optionalAttrs (!encrypted) { inherit swap; }
        // {
          root = {
            name = "root";
            size = "100%";
            content = luks.wrap encryption {
              type = "lvm_pv";
              vg = "root_vg";
            };
          };
        };
      };
    };
  };

  lvm_vg = {
    root_vg = {
      type = "lvm_vg";
      lvs = lib.optionalAttrs encrypted { inherit swap; } // {
        root = {
          size = "100%FREE";
          content = {
            type = "btrfs";
            extraArgs = [ "-f" ];
            subvolumes = {
              "/root" = {
                mountpoint = "/";
                mountOptions = [
                  "compress=zstd"
                  "noatime"
                ];
              };
              "/root-blank" = { };
              "/nix" = {
                mountpoint = "/nix";
                mountOptions = [
                  "compress=zstd"
                  "noatime"
                ];
              };
              "/persist" = {
                mountpoint = "/persist";
                mountOptions = [
                  "compress=zstd"
                  "noatime"
                ];
              };
            }
            // lib.optionalAttrs separateHome {
              "/home" = {
                mountpoint = "/home";
                mountOptions = [
                  "compress=zstd"
                  "noatime"
                ];
              };
            };
          };
        };
      };
    };
  };
}
