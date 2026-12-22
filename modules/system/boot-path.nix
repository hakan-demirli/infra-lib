{
  config,
  lib,
  host ? null,
  ...
}:
let
  disko = if host == null then null else (host.disko or null);
  rootDisk = if disko == null then null else disko.root_disk;

  bootPaths = [
    "/"
    "/boot"
    "/etc"
    "/nix"
    "/persist"
    "/root"
    "/run"
    "/tmp"
    "/usr"
    "/var"
    "/var/lib"
    "/var/log"
    "/var/tmp"
  ];
  holdsBootPath =
    mountPoint:
    lib.any (
      path: path == mountPoint || lib.hasPrefix "${lib.removeSuffix "/" mountPoint}/" path
    ) bootPaths;
  optional = fileSystem: lib.elem "nofail" (fileSystem.options or [ ]);

  otherDisks = lib.filterAttrs (_: disk: disk.device != rootDisk) config.disko.devices.disk;
  fileSystemsOf =
    disk: lib.mergeAttrsList (map (generated: generated.fileSystems or { }) (lib.flatten disk._config));
in
{
  assertions =
    map (fileSystem: {
      assertion = !(optional fileSystem && holdsBootPath fileSystem.mountPoint);
      message = "${fileSystem.mountPoint} has the mount option nofail, but the boot needs this path. A filesystem that can be absent must not hold a path that the boot needs.";
    }) (lib.attrValues config.fileSystems)
    ++ lib.optionals (rootDisk != null) (
      lib.concatLists (
        lib.mapAttrsToList (
          name: disk:
          lib.mapAttrsToList (mountPoint: fileSystem: {
            assertion = optional fileSystem;
            message = "${mountPoint} is on the disk '${name}', which is not the root disk, without the mount option nofail. The host must boot without that disk.";
          }) (fileSystemsOf disk)
        ) otherDisks
      )
    );
}
