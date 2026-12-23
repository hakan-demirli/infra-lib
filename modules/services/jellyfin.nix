_: {
  imports = [ ../common/tailnet-only-ports.nix ];

  services.jellyfin.enable = true;

  cluster.firewall.tailnetOnlyTCPPorts = [
    8096
    8920
  ];

  system.impermanence.persistentDirs = [
    {
      directory = "/var/lib/jellyfin";
      user = "jellyfin";
      group = "jellyfin";
      mode = "0700";
    }
  ];
}
