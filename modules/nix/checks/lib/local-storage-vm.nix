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
    monitoring = {
      enabled = true;
      exporters = [ "node" ];
      scrape_targets = [ ];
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
    imports = storageModules ++ [ (self + "/modules/common/node-exporter.nix") ];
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

  metricsFile = "/var/lib/prometheus-node-exporter-textfiles/fleet-local-storage.prom";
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
    def metrics(machine):
        machine.succeed("systemctl start fleet-local-storage-metrics.service")
        return machine.succeed("cat ${metricsFile}").splitlines()

    def series(host, name, labels, value):
        return f'{name}{{host="{host}",{labels}}} {value}'

    missing.start()
    attached.start(allow_reboot=True)

    with subtest("the host boots without the declared disk"):
        missing.wait_for_unit("multi-user.target", timeout=300)
        missing.wait_for_unit("sshd.service")
        missing.succeed("systemctl is-active dbus.socket")
        missing.fail("mountpoint -q /scratch")
        missing.fail("mountpoint -q /tmp")
        missing.fail("mountpoint -q /tmp/opencode")

    with subtest("the missing disk is exported"):
        exported = metrics(missing)
        assert series("missing", "fleet_local_storage_disk_present", 'disk="virtio-scratch"', 0) in exported, exported
        assert series("missing", "fleet_local_storage_mounted", 'mountpoint="/scratch"', 0) in exported, exported
        assert series("missing", "fleet_local_storage_mounted", 'mountpoint="/tmp/opencode"', 0) in exported, exported
        missing.wait_for_unit("prometheus-node-exporter.service")
        missing.wait_for_open_port(9100)
        missing.succeed(
            "curl -fsS http://127.0.0.1:9100/metrics | grep -F 'fleet_local_storage_disk_present{disk=\"virtio-scratch\",host=\"missing\"} 0'"
        )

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

    with subtest("the attached disk is exported"):
        exported = metrics(attached)
        assert series("attached", "fleet_local_storage_disk_present", 'disk="virtio-scratch"', 1) in exported, exported
        assert series("attached", "fleet_local_storage_mounted", 'mountpoint="/scratch"', 1) in exported, exported
        assert series("attached", "fleet_local_storage_mounted", 'mountpoint="/tmp/opencode"', 1) in exported, exported
  '';
}
