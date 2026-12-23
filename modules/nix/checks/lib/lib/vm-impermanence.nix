{ inputs }:
{
  config,
  lib,
  host,
  ...
}:
{
  imports = [
    inputs.impermanence.nixosModules.impermanence
    ../../../../system/persistent-dirs.nix
  ];

  virtualisation.fileSystems."/persist/system" = {
    fsType = lib.mkForce "tmpfs";
    device = lib.mkForce "none";
    neededForBoot = true;
  };

  environment.persistence."/persist/system" = {
    hideMounts = true;
    directories = [
      "/var/lib/nixos"
    ]
    ++ lib.optionals (host.impermanence.enable or false) config.system.impermanence.persistentDirs;
  };
}
