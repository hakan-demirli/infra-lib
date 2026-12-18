{
  lib,
  host ? null,
  ...
}:
let
  d = if host == null then null else (host.disko or null);
  active = d != null && d.managed && d.layout == "btrfs-single";

  impermanenceEnabled = host != null && (host.impermanence.enable or false);
  homeMode = if host == null then "persist-all" else (host.impermanence.home_mode or "persist-all");
in
{
  config = lib.mkIf active {
    disko.devices = (import ./btrfs-single/_devices.nix) {
      inherit lib;
      separateHome = impermanenceEnabled && homeMode == "persist-all";
      device = d.root_disk;
      swapSize = d.swap_size;
      encryption = d.encryption or null;
    };
  };
}
