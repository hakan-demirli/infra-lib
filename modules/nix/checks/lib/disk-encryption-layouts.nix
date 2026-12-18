{
  pkgs,
  self,
  inputs,
}:
let
  installed = import ./lib/installed-host.nix { inherit pkgs self inputs; };
  inherit (installed) passphrase luksDevice;
  mkNode =
    layout:
    installed.mkNode {
      host = installed.mkHost {
        inherit layout;
        unlock = "passphrase";
      };
      memorySize = 1536;
    };
in
pkgs.testers.runNixOSTest {
  name = "disk-encryption-layouts";
  globalTimeout = 400;

  nodes = {
    btrfs = mkNode "btrfs-single";
    ext4 = mkNode "ext4-single";
  };

  testScript =
    { nodes, ... }:
    let
      btrfs = installed.specialisationPaths nodes.btrfs;
      ext4 = installed.specialisationPaths nodes.ext4;
    in
    ''
      ${installed.pythonHelpers}

      cases = [
          (btrfs, "${btrfs.disko}", "${btrfs.unmount}", "${btrfs.toplevel}", "/dev/mapper/cryptroot[/root]"),
          (ext4, "${ext4.disko}", "${ext4.unmount}", "${ext4.toplevel}", "/dev/mapper/cryptroot"),
      ]

      start_all()

      with subtest("disko puts the root file system inside LUKS"):
          for machine, disko, unmount, toplevel, root in cases:
              machine.wait_for_unit("multi-user.target", timeout=120)
              format_encrypted_target(machine, disko)
              machine.succeed(f"test \"$(findmnt -n -o SOURCE /mnt)\" = '{root}'")
              boot_target(machine, unmount, toplevel)

      with subtest("the passphrase unlocks the root and swap uses a new random key"):
          for machine, disko, unmount, toplevel, root in cases:
              machine.start()
              machine.wait_for_console_text("Please enter passphrase for disk", timeout=120)
              machine.send_console("${passphrase}\n")
              machine.wait_for_unit("multi-user.target", timeout=120)
              machine.succeed(f"test \"$(findmnt -n -o SOURCE /)\" = '{root}'")
              machine.wait_for_unit("swap.target", timeout=120)
              machine.succeed("test \"$(lsblk -dno TYPE \"$(swapon --show=NAME --noheadings)\")\" = crypt")
              machine.succeed("test \"$(lsblk -dno FSTYPE ${luksDevice})\" = crypto_LUKS")
              machine.fail("grep -qw systemd.tpm2_measured_os=1 /proc/cmdline")
              machine.fail("command -v disk-encryption-enroll")
    '';
}
