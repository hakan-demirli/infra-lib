{
  lib,
  pkgs,
  utils,
  host ? null,
  cluster,
  ...
}:
let
  storage = if host == null then null else (host.local_storage or null);
  scratchDisk = if storage == null then null else storage.scratch.disk;
  persistentTmp = if storage == null then [ ] else storage.persistent_tmp;

  users = map (entry: entry.account) (
    lib.attrValues ((import ../lib/accounts.nix { inherit lib; }).onHost cluster host.id)
  );
  persistentTmpPaths = map (name: "/tmp/${name}") persistentTmp;
  persistentTmpMounts = map (path: "${utils.escapeSystemdPath path}.mount") persistentTmpPaths;
in
{
  config = lib.mkIf (scratchDisk != null) {
    disko.devices.disk.scratch = {
      type = "disk";
      device = scratchDisk;
      content = {
        type = "gpt";
        partitions.scratch = {
          size = "100%";
          content = {
            type = "btrfs";
            extraArgs = [
              "-f"
              "-L"
              "scratch"
            ];
            subvolumes."/scratch" = {
              mountpoint = "/scratch";
              mountOptions = [
                "compress=zstd:1"
                "noatime"
                "discard=async"
                "nofail"
                "x-systemd.device-timeout=10s"
                "x-systemd.before=local-fs.target"
              ];
            };
          };
        };
      };
    };

    fileSystems = lib.listToAttrs (
      map (
        name:
        lib.nameValuePair "/tmp/${name}" {
          device = "/scratch/tmp/${name}";
          fsType = "none";
          options = [
            "bind"
            "nofail"
            "x-systemd.before=local-fs.target"
          ];
          depends = [ "/scratch" ];
        }
      ) persistentTmp
    );

    systemd = {
      services = {
        local-storage-scratch-prepare = {
          description = "Create /scratch directories";
          wantedBy = [ "local-fs.target" ];
          requires = [ "scratch.mount" ];
          after = [ "scratch.mount" ];
          before = [ "local-fs.target" ] ++ persistentTmpMounts;
          unitConfig = {
            DefaultDependencies = "no";
            ConditionPathIsMountPoint = "/scratch";
          };
          serviceConfig.Type = "oneshot";
          path = [ pkgs.coreutils ];
          script = ''
            set -euo pipefail
            ${lib.concatMapStrings (name: ''
              install -d -m 1777 /scratch/tmp/${name}
            '') persistentTmp}
            ${lib.concatMapStrings (user: ''
              install -d -m 0700 -o ${toString user.uid} -g users /scratch/${user.username}
            '') users}
          '';
        };
      };

      tmpfiles.rules = map (path: "x ${path}") persistentTmpPaths;
    };

    services.btrfs.autoScrub.fileSystems = [ "/scratch" ];
  };
}
