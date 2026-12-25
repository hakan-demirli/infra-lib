{ lib, config, ... }:
with lib;
{
  options.cluster.host.id = mkOption {
    type = types.str;
    default = "unknown";
    description = "Inventory id of the host.";
  };

  config = {
    networking.hostName = mkDefault config.cluster.host.id;
    system.stateVersion = mkDefault "26.05";

    systemd.tmpfiles.rules = [ "d /etc/cluster 0755 root root -" ];

    fileSystems = {
      "/" = mkDefault {
        device = "tmpfs";
        fsType = "tmpfs";
        options = [
          "size=4G"
          "mode=755"
        ];
      };
      "/persist" = mkDefault {
        device = "tmpfs";
        fsType = "tmpfs";
        options = [
          "size=4G"
          "mode=755"
        ];
        neededForBoot = true;
      };
      "/nix" = mkDefault {
        device = "tmpfs";
        fsType = "tmpfs";
        options = [
          "size=8G"
          "mode=755"
        ];
      };
      "/boot" = mkDefault {
        device = "tmpfs";
        fsType = "tmpfs";
        options = [
          "size=512M"
          "mode=755"
        ];
      };
    };
    users.allowNoPasswordLogin = mkDefault true;

    nixpkgs.config.allowUnfree = mkDefault true;
  };
}
