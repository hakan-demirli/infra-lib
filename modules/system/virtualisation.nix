{ pkgs, ... }:
{
  programs.virt-manager.enable = true;
  networking.firewall.trustedInterfaces = [ "virbr0" ];

  virtualisation.libvirtd = {
    enable = true;
    qemu.vhostUserPackages = with pkgs; [ virtiofsd ];
    qemu.verbatimConfig = ''
      group = "users"
      remember_owner = 0
    '';
  };

  # libvirtd starts machined without its socket. systemd then refuses to start
  # the socket, and a switch that starts libvirtd first fails.
  systemd.services.systemd-machined.wants = [ "systemd-machined.socket" ];

  environment.systemPackages = with pkgs; [
    virtiofsd
    virt-viewer
  ];
}
