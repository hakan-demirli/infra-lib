{
  pkgs,
  self,
  inputs,
}:
let
  inherit (pkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;

  testCluster = {
    users.test-user.system_account = {
      username = "test-user";
      uid = 1000;
      groups = [ ];
    };
    usersOnHost.test-host = [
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

  evalStorage =
    {
      scratch ? null,
      extraDisks ? [ ],
      persistentTmp ? [ ],
    }:
    (inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {
        host = {
          id = "test-host";
          local_storage = {
            scratch = {
              disk = scratch;
              extra_disks = extraDisks;
            };
            persistent_tmp = persistentTmp;
          };
        };
        cluster = testCluster;
      };
      modules = [
        inputs.disko.nixosModules.disko
        (self + "/modules/system/local-storage.nix")
        {
          boot.isContainer = true;
          system.stateVersion = "26.05";
        }
      ];
    }).config;

  disk = "/dev/disk/by-id/nvme-a";
  extraDisk = "/dev/disk/by-id/nvme-b";

  none = evalStorage { };
  scratch = evalStorage {
    scratch = disk;
    persistentTmp = [ "opencode" ];
  };
  joined = evalStorage {
    scratch = disk;
    extraDisks = [ extraDisk ];
  };

  scratchDevice = "/dev/disk/by-partlabel/disk-scratch-scratch";
  extraDevice = "/dev/disk/by-partlabel/disk-extra-scratch-0-scratch";
  mkfsArgs = config: config.disko.devices.disk.scratch.content.partitions.scratch.content.extraArgs;
  prepare = scratch.systemd.services.local-storage-scratch-prepare;

  checks = {
    none-adds-nothing =
      none.disko.devices.disk == { }
      && !none.fileSystems ? "/scratch"
      && !none.systemd.services ? local-storage-scratch-prepare;

    scratch-uses-the-disk =
      lib.attrNames scratch.disko.devices.disk == [ "scratch" ]
      && scratch.disko.devices.disk.scratch.device == disk
      && scratch.fileSystems."/scratch".device == scratchDevice
      && lib.all (option: lib.elem option scratch.fileSystems."/scratch".options) [
        "subvol=/scratch"
        "compress=zstd:1"
        "noatime"
        "nofail"
        "x-systemd.device-timeout=10s"
      ];
    one-disk-keeps-the-mkfs-defaults =
      mkfsArgs scratch == [
        "-f"
        "-L"
        "scratch"
      ];

    extra-disk-joins-the-filesystem =
      joined.disko.devices.disk.scratch.device == disk
      && joined.disko.devices.disk.extra-scratch-0.device == extraDisk
      && joined.disko.devices.disk.extra-scratch-0.content.partitions.scratch.content == null
      && joined.fileSystems."/scratch".device == scratchDevice
      &&
        mkfsArgs joined == [
          "-f"
          "-L"
          "scratch"
          "-d"
          "single"
          "-m"
          "raid1"
          extraDevice
        ];
    extra-disk-is-partitioned-before-mkfs = lib.hasInfix ":disk-extra-scratch-0-scratch" (
      lib.head (lib.splitString "mkfs.btrfs" joined.disko.devices._create)
    );

    tmp-stays-on-the-root-disk =
      !scratch.fileSystems ? "/tmp" && !scratch.systemd.services ? local-storage-tmp-reset;

    persistent-tmp-binds-from-scratch =
      scratch.fileSystems."/tmp/opencode".device == "/scratch/tmp/opencode"
      && lib.elem "bind" scratch.fileSystems."/tmp/opencode".options
      && lib.elem "nofail" scratch.fileSystems."/tmp/opencode".options
      && lib.elem "/scratch" scratch.fileSystems."/tmp/opencode".depends;
    persistent-tmp-skips-age-cleaner = lib.elem "x /tmp/opencode" scratch.systemd.tmpfiles.rules;
    prepare-needs-mounted-scratch =
      lib.elem "scratch.mount" prepare.requires
      && prepare.unitConfig.ConditionPathIsMountPoint == "/scratch";
    prepare-runs-before-binds = lib.elem "tmp-opencode.mount" prepare.before;
    prepare-creates-directories =
      lib.hasInfix "install -d -m 1777 /scratch/tmp/opencode" prepare.script
      && lib.hasInfix "-o 1000 -g users /scratch/test-user" prepare.script;
    scratch-is-scrubbed = lib.elem "/scratch" scratch.services.btrfs.autoScrub.fileSystems;
    metrics-need-the-node-exporter = !scratch.systemd.services ? fleet-local-storage-metrics;
  };

  failures = lib.attrNames (lib.filterAttrs (_: passed: !passed) checks);
in
pkgs.runCommand "local-storage-contract"
  {
    failureCount = toString (lib.length failures);
    failureNames = lib.concatStringsSep "," failures;
  }
  ''
    if [ "$failureCount" != 0 ]; then
      echo "failed local storage contracts: $failureNames" >&2
      exit 1
    fi
    touch "$out"
  ''
