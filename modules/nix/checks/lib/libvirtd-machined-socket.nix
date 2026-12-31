{ pkgs, self }:
pkgs.testers.runNixOSTest {
  name = "libvirtd-machined-socket";

  nodes.machine =
    { lib, ... }:
    {
      imports = [ (self + "/modules/system/virtualisation.nix") ];

      programs.virt-manager.enable = lib.mkForce false;

      system.stateVersion = "26.05";
    };

  testScript = ''
    start_all()
    machine.wait_for_unit("multi-user.target")

    machine.succeed(
        "systemctl stop libvirtd.service systemd-machined.service systemd-machined.socket"
    )
    machine.succeed("systemctl start libvirtd.service")
    machine.succeed("systemctl is-active systemd-machined.service")
    machine.succeed("systemctl start systemd-machined.socket")
    machine.succeed("systemctl is-active systemd-machined.socket")
  '';
}
