{ lib, ... }:
{
  options.system.impermanence.persistentDirs = lib.mkOption {
    type = lib.types.listOf (
      lib.types.coercedTo lib.types.str (directory: { inherit directory; }) (
        lib.types.submodule {
          options = {
            directory = lib.mkOption { type = lib.types.str; };
            user = lib.mkOption {
              type = lib.types.str;
              default = "root";
            };
            group = lib.mkOption {
              type = lib.types.str;
              default = "root";
            };
            mode = lib.mkOption {
              type = lib.types.str;
              default = "0755";
            };
          };
        }
      )
    );
    default = [ ];
    description = "System directories that a host with an ephemeral root keeps (e.g. /var/lib/libvirt). An entry is a path, or a path with the owner and the mode of a new directory. A host without impermanence ignores them.";
  };
}
