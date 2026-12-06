{
  lib,
  device,
  swapSize ? "0G",
  encryption ? null,
}:
let
  luks = import ../_luks.nix;
  encrypted = encryption != null;
  hasSwap = swapSize != "0G" && swapSize != "0" && swapSize != "";
in
{
  disk.main = {
    inherit device;
    type = "disk";
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          type = "EF00";
          size = "1G";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
            mountOptions = [ "umask=0077" ];
          };
        };
      }
      // lib.optionalAttrs hasSwap {
        swap = {
          size = swapSize;
          content = {
            type = "swap";
            resumeDevice = false;
            randomEncryption = encrypted;
          };
        };
      }
      // {
        root = {
          size = "100%";
          content = luks.wrap encryption {
            type = "filesystem";
            format = "ext4";
            mountpoint = "/";
            mountOptions = [
              "noatime"
            ];
          };
        };
      };
    };
  };
}
