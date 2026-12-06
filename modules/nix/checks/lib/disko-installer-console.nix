{
  pkgs,
  self,
  inputs,
}:
let
  inherit (pkgs) lib;
  encrypted = import ./lib/encrypted-host.nix { inherit pkgs self inputs; };
  inherit (encrypted) passphrase luksDevice;
  host = encrypted.mkHost {
    layout = "btrfs-lvm";
    unlock = "tpm2-pin";
    impermanence = true;
  };
  targetSystem =
    (encrypted.evalHost host [
      {
        boot.loader = {
          grub.enable = false;
          systemd-boot.enable = lib.mkForce false;
        };
      }
    ]).config.system.build.toplevel;
in
pkgs.testers.runNixOSTest {
  name = "disko-installer-console";
  globalTimeout = 400;

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [ (self + "/modules/ops/disko-installer.nix") ];

      options.netboot.squashfsCompression = lib.mkOption { type = lib.types.str; };

      config = {
        _module.args.installer = {
          hostId = host.id;
          expectedDisk = encrypted.rootDisk;
          inherit targetSystem;
          diskoScript = encrypted.diskoScript host;
        };

        boot.initrd.systemd.services.assemble-installer-squashfs.enable = false;

        virtualisation = {
          memorySize = 2048;
          additionalPaths = [ targetSystem ];
          emptyDiskImages = [
            {
              size = 8192;
              driveConfig.deviceExtraOpts.serial = "target";
            }
          ];
        };

        environment.systemPackages = [ pkgs.cryptsetup ];

        system.stateVersion = "26.05";
      };
    };

  testScript = ''
    import os
    from datetime import timedelta

    machine.start()

    with subtest("disko reads the passphrase from tty1 while the root login waits"):
        machine.wait_until_succeeds("journalctl -b -u disko-installer -o cat | grep -qx '+ askPassword'", timeout=120)
        machine.fail("systemctl is-active autovt@tty1.service")
        machine.send_chars("${passphrase}\n${passphrase}\n")
        machine.wait_for_console_text("installer: installation complete|Failed to start Install embedded NixOS", timeout=120)
        assert "installer: installation complete" in machine.get_console_log(), "the installer failed"
        machine.wait_for_shutdown(timeout=timedelta(seconds=120))

    with subtest("the installer formats with that passphrase and installs the target system"):
        os.environ["QEMU_KERNEL_PARAMS"] = "systemd.mask=disko-installer.service"
        machine.start()
        machine.wait_for_unit("multi-user.target", timeout=120)
        machine.succeed("printf '%s' ${passphrase} | cryptsetup open ${luksDevice} cryptroot -")
        machine.succeed("vgchange -ay root_vg")
        machine.succeed("mount -o subvol=/nix /dev/root_vg/root /mnt")
        machine.succeed("test \"$(readlink -f /mnt/var/nix/profiles/system)\" = ${targetSystem}")
  '';
}
