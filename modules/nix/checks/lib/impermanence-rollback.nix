{
  pkgs,
  self,
  inputs,
}:
let
  installed = import ./lib/installed-host.nix { inherit pkgs self inputs; };
  mkNode =
    layout:
    installed.mkNode {
      host = installed.mkHost {
        inherit layout;
        impermanence = true;
        homeMode = "persist-all";
      };
      memorySize = 1536;
    };
in
pkgs.testers.runNixOSTest {
  name = "impermanence-rollback";
  globalTimeout = 600;

  nodes = {
    single = mkNode "btrfs-single";
    lvm = mkNode "btrfs-lvm";
  };

  testScript =
    { nodes, ... }:
    let
      single = installed.specialisationPaths nodes.single;
      lvm = installed.specialisationPaths nodes.lvm;
    in
    ''
      ${installed.pythonHelpers}

      cases = [
          (single, "${single.disko}", "${single.unmount}", "${single.toplevel}", "/dev/disk/by-partlabel/disk-main-root"),
          (lvm, "${lvm.disko}", "${lvm.unmount}", "${lvm.toplevel}", "/dev/mapper/root_vg-root"),
      ]

      def boot(machine):
          machine.start()
          machine.wait_for_unit("multi-user.target", timeout=120)

      start_all()

      with subtest("disko installs the impermanent layouts"):
          for machine, disko, unmount, toplevel, device in cases:
              machine.wait_for_unit("multi-user.target", timeout=120)
              format_target(machine, disko)
              machine.succeed("test \"$(findmnt -n -o FSROOT /mnt)\" = /root")
              boot_target(machine, unmount, toplevel)

      with subtest("the root comes from the layout device and /home is its own subvolume"):
          for machine, disko, unmount, toplevel, device in cases:
              boot(machine)
              source = machine.succeed(f"readlink -f {device}").strip()
              for subvolume, mountpoint in [("/root", "/"), ("/home", "/home"), ("/persist", "/persist")]:
                  machine.succeed(
                      f"test \"$(readlink -f \"$(findmnt -n -o SOURCE --nofsroot {mountpoint})\")\" = {source}",
                      f"test \"$(findmnt -n -o FSROOT {mountpoint})\" = {subvolume}",
                  )

      with subtest("a boot rolls the root back and keeps /persist and /home"):
          for machine, disko, unmount, toplevel, device in cases:
              machine.succeed(
                  "touch /persist/kept /home/kept /etc/wiped /var/tmp/wiped",
                  "cat /etc/machine-id > /persist/machine-id",
                  "sync",
              )
              machine.shutdown()
              boot(machine)
              machine.succeed("test -e /persist/kept", "test -e /home/kept")
              machine.fail("test -e /etc/wiped")
              machine.fail("test -e /var/tmp/wiped")
              machine.succeed("cmp /etc/machine-id /persist/machine-id")
    '';
}
