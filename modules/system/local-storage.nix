{
  config,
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
  extraDisks = if storage == null then [ ] else storage.scratch.extra_disks;
  persistentTmp = if storage == null then [ ] else storage.persistent_tmp;

  # disko formats the disks in the order of their names. mkfs for the disk
  # "scratch" names the partitions of the extra disks, so the names of the
  # extra disks sort before "scratch".
  extraDiskNames = lib.genList (index: "extra-scratch-${toString index}") (lib.length extraDisks);
  extraDiskDevices = lib.listToAttrs (
    lib.zipListsWith (
      name: device:
      lib.nameValuePair name {
        type = "disk";
        inherit device;
        content = {
          type = "gpt";
          partitions.scratch.size = "100%";
        };
      }
    ) extraDiskNames extraDisks
  );
  joinArgs = lib.optionals (extraDisks != [ ]) (
    [
      "-d"
      "single"
      "-m"
      "raid1"
    ]
    ++ map (name: config.disko.devices.disk.${name}.content.partitions.scratch.device) extraDiskNames
  );

  users = map (entry: entry.account) (
    lib.attrValues ((import ../lib/accounts.nix { inherit lib; }).onHost cluster host.id)
  );
  persistentTmpPaths = map (name: "/tmp/${name}") persistentTmp;
  persistentTmpMounts = map (path: "${utils.escapeSystemdPath path}.mount") persistentTmpPaths;

  exportsMetrics = config.services.prometheus.exporters.node.enable;
  metricsDirectory = "/var/lib/prometheus-node-exporter-textfiles";
  metricsCollector = pkgs.writeShellApplication {
    name = "collect-fleet-local-storage";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = ''
      mkdir -p ${metricsDirectory}
      output="$(mktemp ${metricsDirectory}/fleet-local-storage.prom.XXXXXX)"
      trap 'rm -f "$output"' EXIT

      {
        printf '%s\n' '# HELP fleet_local_storage_disk_present Whether the declared local storage disk is attached.'
        printf '%s\n' '# TYPE fleet_local_storage_disk_present gauge'
        disks=(${lib.escapeShellArgs ([ scratchDisk ] ++ extraDisks)})
        for disk in "''${disks[@]}"; do
          present=0
          if [[ -b $disk ]]; then
            present=1
          fi
          printf 'fleet_local_storage_disk_present{host="%s",disk="%s"} %s\n' \
            ${lib.escapeShellArg host.id} "''${disk##*/}" "$present"
        done
        printf '%s\n' '# HELP fleet_local_storage_mounted Whether a declared local storage path is mounted.'
        printf '%s\n' '# TYPE fleet_local_storage_mounted gauge'
        for path in ${lib.escapeShellArgs ([ "/scratch" ] ++ persistentTmpPaths)}; do
          mounted=0
          if mountpoint -q "$path"; then
            mounted=1
          fi
          printf 'fleet_local_storage_mounted{host="%s",mountpoint="%s"} %s\n' \
            ${lib.escapeShellArg host.id} "$path" "$mounted"
        done
      } > "$output"

      chmod 0644 "$output"
      mv "$output" ${metricsDirectory}/fleet-local-storage.prom
      trap - EXIT
    '';
  };
in
{
  config = lib.mkIf (scratchDisk != null) {
    disko.devices.disk = extraDiskDevices // {
      scratch = {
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
              ]
              ++ joinArgs;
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

        fleet-local-storage-metrics = lib.mkIf exportsMetrics {
          description = "Export the state of the declared local storage disk";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = lib.getExe metricsCollector;
          };
        };
      };

      timers.fleet-local-storage-metrics = lib.mkIf exportsMetrics {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1m";
          OnUnitActiveSec = "5m";
          Unit = "fleet-local-storage-metrics.service";
        };
      };

      tmpfiles.rules = map (path: "x ${path}") persistentTmpPaths;
    };

    services.btrfs.autoScrub.fileSystems = [ "/scratch" ];
  };
}
