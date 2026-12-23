{ pkgs, ... }:
{
  programs.singularity = {
    enable = true;
    package = pkgs.apptainer;
    enableFakeroot = true;
  };

  users.groups.apptainer = { };

  system.impermanence.persistentDirs = [ "/var/lib/apptainer" ];
}
