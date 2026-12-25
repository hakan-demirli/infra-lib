{
  lib,
  pkgs,
  host ? null,
  ...
}:
let
  enable = host != null && (host.hardware.tablet_mode or false);
in
{
  config = lib.mkIf enable {
    hardware.sensor.iio.enable = true;

    environment.systemPackages = with pkgs; [
      wvkbd
    ];
  };
}
