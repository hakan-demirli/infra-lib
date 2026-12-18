{
  pkgs,
  self,
  inputs,
}:
let
  inherit (pkgs) lib;
  installed = import ./lib/installed-host.nix { inherit pkgs self inputs; };
  inherit (installed) passphrase luksDevice;
  pin = "418265";
  wrongPin = "000000";
in
pkgs.testers.runNixOSTest {
  name = "disk-encryption";
  globalTimeout = 600;

  nodes.machine = installed.mkNode {
    host = installed.mkHost {
      layout = "btrfs-lvm";
      unlock = "tpm2-pin";
      swapSize = "4G";
      impermanence = true;
      hibernation = true;
    };
    memorySize = 3072;
    tpm = true;
  };

  testScript =
    { nodes, ... }:
    let
      target = installed.specialisationPaths nodes.machine;
      rollbackAfter =
        nodes.machine.specialisation.installed.configuration.boot.initrd.systemd.services.rollback-root.after;
    in
    assert lib.elem "systemd-hibernate-resume.service" rollbackAfter;
    ''
      import json
      from datetime import timedelta

      ${installed.pythonHelpers}

      zero_pcr = "0" * 64

      def pcr15():
          return machine.succeed("cat /sys/class/tpm/tpm0/pcr-sha256/15").strip().lower()

      def unlock(prompt, secret):
          machine.wait_for_console_text(prompt, timeout=120)
          machine.send_console(secret + "\n")
          machine.wait_for_unit("multi-user.target", timeout=120)

      def unlock_with_pin():
          unlock("Please enter TPM2 PIN", "${pin}")

      def tpm2_tokens():
          metadata = json.loads(machine.succeed("cryptsetup luksDump --dump-json-metadata ${luksDevice}"))
          return [token for token in metadata["tokens"].values() if token["type"] == "systemd-tpm2"]

      def enroll():
          machine.succeed("PASSWORD=${passphrase} NEWPIN=${pin} disk-encryption-enroll >&2")
          tokens = tpm2_tokens()
          assert len(tokens) == 1, tokens
          assert tokens[0]["tpm2-pin"] is True, tokens
          assert tokens[0]["tpm2-pcrs"] == [15], tokens

      machine.start()
      machine.wait_for_unit("multi-user.target", timeout=120)

      with subtest("disko formats the encrypted layout with the passphrase from stdin"):
          format_encrypted_target(machine, "${target.disko}")
          machine.succeed("test \"$(findmnt -n -o SOURCE /mnt)\" = '/dev/mapper/root_vg-root[/root]'")
          machine.succeed("test \"$(lvs --noheadings -o lv_name root_vg | tr -d ' ' | sort | paste -sd,)\" = root,swap")
          machine.fail("test -e /dev/disk/by-partlabel/disk-main-swap")
          boot_target(machine, "${target.unmount}", "${target.toplevel}")

      with subtest("the passphrase unlocks the disk until the TPM is enrolled"):
          machine.start()
          unlock("Please enter passphrase for disk", "${passphrase}")
          machine.succeed("test \"$(findmnt -n -o SOURCE /)\" = '/dev/mapper/root_vg-root[/root]'")
          machine.succeed("test \"$(swapon --show=NAME --noheadings)\" = \"$(readlink -f /dev/root_vg/swap)\"")
          machine.succeed("grep -qw systemd.tpm2_measured_os=1 /proc/cmdline")
          machine.succeed("grep -q volume-key /run/log/systemd/tpm2-measure.log")
          assert pcr15() != zero_pcr, "stage 1 did not measure the volume key into PCR 15"

      with subtest("enrollment protects the PIN retry counter and replaces its own slot"):
          machine.succeed("tpm2_getcap -T device:/dev/tpmrm0 properties-variable | grep -Eq '^ +lockoutAuthSet: +0$'")
          enroll()
          machine.succeed("tpm2_getcap -T device:/dev/tpmrm0 properties-variable | grep -Eq '^ +lockoutAuthSet: +1$'")
          machine.fail("tpm2_dictionarylockout -T device:/dev/tpmrm0 --clear-lockout")
          enroll()
          machine.succeed("printf '%s' ${passphrase} | cryptsetup open --test-passphrase ${luksDevice} -")

      with subtest("the PIN unlocks the disk at boot, although PCR 15 was not empty at enrollment"):
          machine.succeed("touch /persist/kept /var/tmp/wiped")
          machine.shutdown()
          machine.start()
          unlock_with_pin()
          machine.succeed("test -e /persist/kept")
          machine.fail("test -e /var/tmp/wiped")
          assert pcr15() != zero_pcr, "stage 1 did not measure the volume key into PCR 15"

      with subtest("resume from hibernation asks for the PIN and keeps the running root"):
          machine.succeed(
              "mkdir /run/test",
              "mount -t ramfs -o size=1m ramfs /run/test",
              "echo hibernated > /run/test/memory",
              "touch /var/tmp/before-hibernation",
          )
          machine.execute("systemctl hibernate >&2 &", check_return=False)
          machine.wait_for_shutdown(timeout=timedelta(seconds=120))
          machine.start()
          machine.wait_for_console_text("Please enter TPM2 PIN", timeout=120)
          machine.send_console("${pin}\n")
          machine.succeed("grep -qx hibernated /run/test/memory")
          machine.succeed("test -e /var/tmp/before-hibernation")

      with subtest("after a wrong PIN, an empty PIN falls back to the passphrase on a normal boot"):
          machine.crash()
          machine.start()
          machine.wait_for_console_text("Please enter TPM2 PIN", timeout=120)
          machine.send_console("${wrongPin}\n")
          machine.wait_for_console_text("Bad password", timeout=120)
          machine.wait_for_console_text("Please enter TPM2 PIN", timeout=120)
          machine.send_console("\n")
          unlock("Please enter passphrase for disk", "${passphrase}")
          machine.fail("test -e /run/test/memory")
          machine.fail("test -e /var/tmp/before-hibernation")
          machine.succeed("test -e /persist/kept")
    '';
}
