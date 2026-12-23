{
  pkgs,
  self,
  inputs,
}:
let
  inherit (pkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;

  mkHost =
    {
      enable ? true,
      homeMode ? "persist-all",
      layout ? "btrfs-lvm",
      managed ? true,
      persistedPaths ? [ ],
      persistedFiles ? [ ],
    }:
    {
      id = "test-host";
      disko = {
        inherit layout managed;
        root_disk = "/dev/vda";
        swap_size = "1G";
      };
      impermanence = {
        inherit enable;
        rollback_backend = "btrfs";
        home_mode = homeMode;
        persisted_paths = persistedPaths;
        persisted_files = persistedFiles;
      };
    };

  testCluster = {
    users = {
      test-user-a.system_account = {
        username = "test-user-a";
        uid = 1000;
      };
      test-user-b.system_account = {
        username = "test-user-b";
        uid = 1001;
      };
    };
    usersOnHost.test-host = [
      { user = "test-user-a"; }
      { user = "test-user-b"; }
    ];
  };

  evalImpermanence =
    {
      host ? mkHost { },
      extraModule ? { },
    }:
    inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {
        inherit host;
        cluster = testCluster;
      };
      modules = [
        inputs.impermanence.nixosModules.impermanence
        (self + "/modules/system/impermanence.nix")
        {
          boot.isContainer = true;
          fileSystems."/persist" = {
            device = "none";
            fsType = "tmpfs";
          };
          system.stateVersion = "26.05";
        }
        extraModule
      ];
    };

  failedMessages =
    system:
    map (assertion: assertion.message) (
      lib.filter (assertion: !assertion.assertion) system.config.assertions
    );
  hasFailure = needle: system: lib.any (lib.hasInfix needle) (failedMessages system);

  valid = evalImpermanence { };
  wrongMode = evalImpermanence {
    extraModule.system.impermanence.extraPersistentUserDirs = [ ".config/example" ];
  };
  disabledPayload = evalImpermanence {
    host = mkHost { enable = false; };
    extraModule.environment.persistence."/persist/system".directories = [ "/var/lib/example" ];
  };
  malformedPath = evalImpermanence {
    host = mkHost { persistedPaths = [ "var/lib/example" ]; };
  };
  duplicateDefaultFile = evalImpermanence {
    host = mkHost { persistedFiles = [ "/var/lib/systemd/credential.secret" ]; };
  };
  duplicateDefaultDirectory = evalImpermanence {
    host = mkHost { persistedPaths = [ "/var/lib/nixos" ]; };
  };
  persistentDirectory = evalImpermanence {
    host = mkHost { persistedPaths = [ "/persist/xilinx" ]; };
  };
  declaredDirectories.system.impermanence.persistentDirs = [
    "/var/lib/example"
    {
      directory = "/var/lib/owned";
      user = "example";
      group = "example";
      mode = "0750";
    }
  ];
  declared = evalImpermanence { extraModule = declaredDirectories; };
  disabledDeclared = evalImpermanence {
    host = mkHost { enable = false; };
    extraModule = declaredDirectories;
  };
  malformedDeclared = evalImpermanence {
    extraModule.system.impermanence.persistentDirs = [ { directory = "var/lib/example"; } ];
  };
  duplicateDeclared = evalImpermanence {
    extraModule.system.impermanence.persistentDirs = [
      {
        directory = "/var/lib/nixos";
        mode = "0700";
      }
    ];
  };
  declaredFile = evalImpermanence {
    extraModule.system.impermanence.persistentDirs = [ "/etc/machine-id" ];
  };
  storeFile = evalImpermanence {
    host = mkHost { persistedFiles = [ "/nix/var/example" ]; };
  };
  selective = evalImpermanence {
    host = mkHost { homeMode = "selective"; };
    extraModule.system.impermanence.persistentUserDirs = [ "Documents" ];
  };
  ssh = evalImpermanence {
    extraModule.services.openssh.enable = true;
  };
  customSsh = evalImpermanence {
    extraModule.services.openssh = {
      enable = true;
      hostKeys = [
        {
          type = "ed25519";
          path = "/var/lib/custom-ssh/host_key";
        }
      ];
    };
  };
  explicitSsh = evalImpermanence {
    host = mkHost {
      persistedFiles = [ "/etc/ssh/ssh_host_ed25519_key" ];
    };
    extraModule.services.openssh.enable = true;
  };
  persistedSshDirectory = evalImpermanence {
    host = mkHost { persistedPaths = [ "/etc/ssh" ]; };
    extraModule.services.openssh.enable = true;
  };
  externallyManagedSsh = evalImpermanence {
    extraModule.services.openssh = {
      enable = true;
      hostKeys =
        map
          (directory: {
            type = "ed25519";
            path = "${directory}/host_key";
          })
          [
            "/persist/ssh"
            "/nix/ssh"
            "/run/secrets"
          ];
    };
  };
  slurmController = evalImpermanence {
    extraModule.services.slurm.server.enable = true;
  };
  database = evalImpermanence {
    extraModule.services.mysql = {
      enable = true;
      package = pkgs.mariadb;
    };
  };
  systemDirectoryPaths =
    evaluated:
    map (
      directory: directory.dirPath
    ) evaluated.config.environment.persistence."/persist/system".directories;
  systemDirectoryOwners =
    evaluated:
    lib.listToAttrs (
      map (
        directory:
        lib.nameValuePair directory.dirPath {
          inherit (directory) user group mode;
        }
      ) evaluated.config.environment.persistence."/persist/system".directories
    );
  disabledSshPersistence = evalImpermanence {
    host = mkHost { enable = false; };
    extraModule.services.openssh.enable = true;
  };
  systemFilePaths =
    evaluated:
    map (file: file.filePath) evaluated.config.environment.persistence."/persist/system".files;

  evalLayout =
    {
      layout,
      homeMode,
      enable ? true,
    }:
    (lib.evalModules {
      specialArgs.host = mkHost { inherit enable homeMode layout; };
      modules = [
        {
          options.disko.devices = lib.mkOption {
            type = lib.types.anything;
            default = { };
          };
        }
        (self + "/modules/system/disko/${layout}.nix")
      ];
    }).config.disko.devices;

  rootSubvolumes = {
    btrfs-lvm = devices: devices.lvm_vg.root_vg.lvs.root.content.subvolumes;
    btrfs-single = devices: devices.disk.main.content.partitions.root.content.subvolumes;
  };
  hasHome =
    layout: homeMode:
    (rootSubvolumes.${layout} (evalLayout {
      inherit layout homeMode;
    }))
      ? "/home";

  btrfsSingle = evalImpermanence { host = mkHost { layout = "btrfs-single"; }; };
  ext4Single = evalImpermanence { host = mkHost { layout = "ext4-single"; }; };
  btrfsSingleWithoutImpermanence = evalLayout {
    layout = "btrfs-single";
    homeMode = "persist-all";
    enable = false;
  };

  rollbackFor =
    device:
    (evalImpermanence {
      extraModule = {
        imports = [ (self + "/modules/system/ephemeral-root.nix") ];
        fileSystems."/" = {
          inherit device;
          fsType = "btrfs";
        };
      };
    }).config.boot.initrd.systemd.services.rollback-root;
  rollbackUsesRootDevice =
    device: unit:
    let
      rollback = rollbackFor device;
    in
    lib.elem unit rollback.after && lib.hasInfix "subvol=/ ${device} /mnt" rollback.script;
  persistedSystemFiles = map (
    file: file.filePath
  ) valid.config.environment.persistence."/persist/system".files;
  sshFiles = systemFilePaths ssh;

  checks = {
    valid-has-no-contract-failure = !lib.any (lib.hasPrefix "host 'test-host':") (failedMessages valid);
    wrong-mode-fails = hasFailure "require impermanence.home_mode=selective" wrongMode;
    disabled-persistence-fails = hasFailure "environment.persistence is configured" disabledPayload;
    malformed-system-path-fails = hasFailure "normalized absolute paths" malformedPath;
    duplicate-default-file-fails = hasFailure "duplicate system persistence file" duplicateDefaultFile;
    duplicate-default-directory-fails = hasFailure "duplicate system persistence directory" duplicateDefaultDirectory;
    persistent-directory-fails = hasFailure "already persistent" persistentDirectory;
    declared-directory-keeps-its-owner-and-mode =
      (systemDirectoryOwners declared)."/var/lib/owned" == {
        user = "example";
        group = "example";
        mode = "0750";
      };
    declared-path-is-a-directory-of-root =
      (systemDirectoryOwners declared)."/var/lib/example" == {
        user = "root";
        group = "root";
        mode = "0755";
      };
    disabled-impermanence-ignores-declared-directories =
      !lib.any (lib.hasPrefix "host 'test-host':") (failedMessages disabledDeclared)
      && disabledDeclared.config.environment.persistence == { };
    malformed-declared-directory-fails = hasFailure "normalized absolute paths" malformedDeclared;
    duplicate-declared-directory-fails = hasFailure "duplicate system persistence directory" duplicateDeclared;
    declared-directory-and-file-fails = hasFailure "both a directory and a file" declaredFile;
    store-file-fails = hasFailure "already persistent" storeFile;
    host-identity-is-persistent =
      lib.elem "/etc/machine-id" persistedSystemFiles
      && lib.elem "/var/lib/systemd/credential.secret" persistedSystemFiles;
    host-identity-precedes-file-persistence = lib.elem "preparePersistentHostIdentity" valid.config.system.activationScripts.persist-files.deps;
    ssh-host-keys-are-persistent = lib.all (
      key: lib.elem key.path sshFiles && lib.elem "${key.path}.pub" sshFiles
    ) ssh.config.services.openssh.hostKeys;
    custom-ssh-key-paths-are-persistent = lib.all (path: lib.elem path (systemFilePaths customSsh)) [
      "/var/lib/custom-ssh/host_key"
      "/var/lib/custom-ssh/host_key.pub"
    ];
    explicit-ssh-key-is-not-duplicated =
      lib.count (path: path == "/etc/ssh/ssh_host_ed25519_key") (systemFilePaths explicitSsh) == 1
      && !hasFailure "duplicate system persistence file" explicitSsh;
    ssh-disabled-adds-no-key-files = lib.all (
      key: !lib.elem key.path persistedSystemFiles && !lib.elem "${key.path}.pub" persistedSystemFiles
    ) valid.config.services.openssh.hostKeys;
    persisted-ssh-directory-adds-no-key-files =
      systemFilePaths persistedSshDirectory == persistedSystemFiles;
    externally-managed-ssh-adds-no-key-files =
      systemFilePaths externallyManagedSsh == persistedSystemFiles;
    slurm-controller-state-is-persistent =
      lib.elem slurmController.config.services.slurm.stateSaveLocation (
        systemDirectoryPaths slurmController
      )
      && !lib.elem valid.config.services.slurm.stateSaveLocation (systemDirectoryPaths valid);
    database-state-is-persistent =
      lib.elem database.config.services.mysql.dataDir (systemDirectoryPaths database)
      && !lib.elem valid.config.services.mysql.dataDir (systemDirectoryPaths valid);
    persisted-files-survive-switch =
      lib.all (unit: !ssh.config.systemd.services.${unit}.restartIfChanged)
        (lib.filter (lib.hasPrefix "persist-persist-system-") (lib.attrNames ssh.config.systemd.services));
    disabled-impermanence-adds-no-ssh-persistence =
      disabledSshPersistence.config.environment.persistence == { };
    selective-emits-all-users =
      lib.attrNames selective.config.environment.persistence."/persist".users == [
        "test-user-a"
        "test-user-b"
      ];
    btrfs-single-has-no-contract-failure =
      !lib.any (lib.hasPrefix "host 'test-host':") (failedMessages btrfsSingle);
    ext4-single-fails = hasFailure "managed disko.layout=btrfs-lvm or btrfs-single" ext4Single;
    btrfs-single-without-impermanence-has-no-home-subvolume =
      !(rootSubvolumes.btrfs-single btrfsSingleWithoutImpermanence ? "/home");
    rollback-mounts-the-lvm-root = rollbackUsesRootDevice "/dev/root_vg/root" "dev-root_vg-root.device";
    rollback-mounts-the-partition-root = rollbackUsesRootDevice "/dev/disk/by-partlabel/disk-main-root" "dev-disk-by\\x2dpartlabel-disk\\x2dmain\\x2droot.device";
  }
  // lib.listToAttrs (
    lib.concatMap
      (
        layout:
        map
          (homeMode: {
            name = "${layout}-${homeMode}-home-subvolume";
            value = hasHome layout homeMode == (homeMode == "persist-all");
          })
          [
            "persist-all"
            "selective"
            "ephemeral"
            "user-managed"
          ]
      )
      [
        "btrfs-lvm"
        "btrfs-single"
      ]
  );

  failures = lib.attrNames (lib.filterAttrs (_: passed: !passed) checks);
in
pkgs.runCommand "impermanence-contract"
  {
    failureCount = toString (lib.length failures);
    failureNames = lib.concatStringsSep "," failures;
    hostIdentityPreparer = valid.config.system.activationScripts.preparePersistentHostIdentity.text;
  }
  ''
    if [ "$failureCount" != 0 ]; then
      echo "failed impermanence contracts: $failureNames" >&2
      exit 1
    fi
    test -x "$hostIdentityPreparer"
    grep -q 'systemd-creds setup' "$hostIdentityPreparer"
    touch "$out"
  ''
