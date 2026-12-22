{
  pkgs,
  self,
  inputs,
}:
let
  inherit (pkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;

  mkHost = id: {
    inherit id;
    local_storage = {
      scratch.disk = "/dev/disk/by-id/virtio-scratch";
      persistent_tmp = [ "opencode" ];
    };
  };
  mkCluster = id: {
    users.test-user.system_account = {
      username = "test-user";
      uid = 1000;
      groups = [ ];
    };
    usersOnHost.${id} = [
      {
        user = "test-user";
        unix_tier = "test-tier";
      }
    ];
    unixAccessTiers.test-tier = {
      groups = [ ];
      root_ssh = false;
      sudo.extra_rule = null;
    };
  };

  storageModules = [
    inputs.disko.nixosModules.disko
    (self + "/modules/system/local-storage.nix")
  ];
  declared =
    id:
    (inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {
        host = mkHost id;
        cluster = mkCluster id;
      };
      modules = storageModules ++ [
        {
          boot.isContainer = true;
          system.stateVersion = "26.05";
        }
      ];
    }).config;
  formatScript = (declared "attached").system.build.formatScript;

  mkNode = id: {
    imports = storageModules;
    _module.args = {
      host = mkHost id;
      cluster = mkCluster id;
    };

    services.openssh.enable = true;
    virtualisation = {
      fileSystems = lib.mapAttrs (_: fileSystem: {
        inherit (fileSystem) device fsType options;
      }) (declared id).fileSystems;
      memorySize = 1024;
    };
    system.stateVersion = "26.05";
  };
in
pkgs.testers.runNixOSTest {
  name = "local-storage-vm";

  nodes = {
    missing = mkNode "missing";
    attached = {
      imports = [ (mkNode "attached") ];
      virtualisation.emptyDiskImages = [
        {
          size = 1024;
          driveConfig.deviceExtraOpts.serial = "scratch";
        }
      ];
      system.extraDependencies = [ formatScript ];
    };
  };

  testScript = ''
    missing.start()
    attached.start(allow_reboot=True)

    with subtest("the host boots without the declared disk"):
        missing.wait_for_unit("multi-user.target", timeout=300)
        missing.wait_for_unit("sshd.service")
        missing.succeed("systemctl is-active dbus.socket")
        missing.fail("mountpoint -q /scratch")
        missing.fail("mountpoint -q /tmp")
        missing.fail("mountpoint -q /tmp/opencode")

    with subtest("the host mounts the declared disk at boot"):
        attached.wait_for_unit("multi-user.target", timeout=300)
        attached.succeed("${formatScript}")
        attached.reboot()
        attached.wait_for_unit("multi-user.target", timeout=300)
        attached.succeed("mountpoint -q /scratch")
        attached.succeed("mountpoint -q /tmp/opencode")
        attached.fail("mountpoint -q /tmp")
        attached.succeed("test \"$(stat -c %a:%u /scratch/test-user)\" = 700:1000")
        attached.succeed("touch /tmp/opencode/kept")
        attached.succeed("test -e /scratch/tmp/opencode/kept")
  '';
}
