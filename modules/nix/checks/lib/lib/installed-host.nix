{
  pkgs,
  self,
  inputs,
}:
let
  inherit (pkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;
in
rec {
  passphrase = "correct-horse-battery-staple";
  rootDisk = "/dev/disk/by-id/virtio-target";
  luksDevice = "/dev/disk/by-partlabel/disk-main-root";

  mkHost =
    {
      layout,
      unlock ? null,
      swapSize ? "1G",
      impermanence ? false,
      homeMode ? if impermanence then "ephemeral" else "persist-all",
      hibernation ? false,
    }:
    {
      id = "${if unlock == null then "plain" else "encrypted"}-${layout}";
      disko = {
        root_disk = rootDisk;
        inherit layout;
        managed = true;
        swap_size = swapSize;
      }
      // lib.optionalAttrs (unlock != null) { encryption = { inherit unlock; }; };
      impermanence = {
        enable = impermanence;
        rollback_backend = "btrfs";
        home_mode = homeMode;
        persisted_paths = [ ];
        persisted_files = [ ];
      };
      labels = lib.optionalAttrs hibernation { hibernation = "true"; };
    };

  hostModules = [
    inputs.disko.nixosModules.disko
    inputs.impermanence.nixosModules.impermanence
    (self + "/modules/common/host-disko.nix")
    (self + "/modules/system/boot")
    (self + "/modules/system/impermanence.nix")
    (self + "/modules/system/ephemeral-root.nix")
    (self + "/modules/system/disk-encryption.nix")
    (self + "/modules/system/hibernation.nix")
  ];

  evalHost =
    host: extraModules:
    inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {
        inherit host;
        cluster = { };
      };
      modules = hostModules ++ [ { system.stateVersion = "26.05"; } ] ++ extraModules;
    };

  diskoScript = host: (evalHost host [ ]).config.system.build.diskoScript;

  mkNode =
    {
      host,
      memorySize,
      tpm ? false,
    }:
    { lib, pkgs, ... }:
    {
      _module.args = {
        inherit host;
        cluster = { };
      };

      virtualisation = {
        inherit memorySize;
        useBootLoader = true;
        useEFIBoot = true;
        useNixStoreImage = true;
        writableStore = true;
        sharedDirectories = lib.mkForce { };
        tpm.enable = tpm;
        efi.OVMF = lib.mkIf tpm pkgs.OVMFFull;
        emptyDiskImages = [
          {
            size = 8192;
            driveConfig.deviceExtraOpts.serial = "target";
          }
        ];
      };

      boot.loader = {
        systemd-boot.enable = true;
        timeout = 0;
      };

      environment.systemPackages = [
        pkgs.cryptsetup
        pkgs.jq
        pkgs.tpm2-tools
      ];

      specialisation.installed.configuration = {
        imports = hostModules;

        # systemd-boot starts the installed system from the ESP of the test
        # VM, which the installed system does not mount, so it cannot bless
        # its boot entry.
        boot.loader.systemd-boot.bootCounting.enable = lib.mkForce false;

        virtualisation = {
          useDefaultFilesystems = false;
          writableStore = lib.mkForce false;
          fileSystems = lib.mkForce { };
        };

        fileSystems = {
          "/nix/.ro-store" = {
            device = "/dev/disk/by-label/nix-store";
            fsType = "erofs";
            neededForBoot = true;
            options = [ "ro" ];
          };
          "/nix/store" = {
            device = "/nix/.ro-store";
            fsType = "none";
            neededForBoot = true;
            options = [ "bind" ];
          };
        };

        powerManagement = {
          powerDownCommands = "systemctl --no-block stop backdoor.service";
          resumeCommands = "systemctl --no-block restart backdoor.service";
        };
      };

      system.stateVersion = "26.05";
    };

  pythonHelpers = ''
    def format_target(machine, disko):
        machine.succeed(f"{disko} >&2")

    def format_encrypted_target(machine, disko):
        machine.succeed(f"printf '%s\\n' ${passphrase} ${passphrase} | {disko} >&2")
        machine.succeed("cryptsetup isLuks --type luks2 ${luksDevice}")

    def boot_target(machine, unmount, toplevel):
        machine.succeed(unmount)
        machine.fail("test -e /dev/mapper/cryptroot")
        machine.succeed(f"{toplevel}/bin/switch-to-configuration boot")
        machine.succeed("sync")
        machine.shutdown()
  '';

  specialisationPaths =
    config:
    let
      target = config.specialisation.installed.configuration;
    in
    {
      disko = target.system.build.diskoScript;
      unmount = lib.getExe target.system.build.unmount;
      inherit (target.system.build) toplevel;
    };
}
