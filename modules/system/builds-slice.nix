{ config, lib, ... }:
let
  cfg = config.system.buildsSlice;
in
{
  options.system.buildsSlice = {
    enable = lib.mkEnableOption "builds.slice, the slice of the units that run builds";
    cpuWeight = lib.mkOption {
      type = lib.types.ints.between 1 10000;
      default = 20;
      description = ''
        CPU weight of builds.slice against system.slice and user.slice.
        Builds use every idle CPU and yield to the other work on the host.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.slices.builds = {
      description = "Builds";
      sliceConfig.CPUWeight = cfg.cpuWeight;
    };
  };
}
