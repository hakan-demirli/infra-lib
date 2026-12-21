{
  lib,
  modulesPath,
  pkgs,
  ...
}:
let
  magics = import (modulesPath + "/../lib/binfmt-magics.nix");
  fex = system: {
    inherit (magics.${system}) magicOrExtension mask;
    interpreter = lib.getExe' pkgs.fex "FEX";
    wrapInterpreterInShell = false;
    preserveArgvZero = true;
    matchCredentials = true;
    fixBinary = true;
  };

  # FEX finds the x86 loader and libraries of a program from outside Nix in
  # this root file system. FEX's Fedora image has a Mesa with the freedreno and
  # turnip drivers.
  rootfs = "/run/fex-emu/rootfs";
  fedora = pkgs.fetchurl {
    name = "fex-rootfs-fedora-44.ero";
    url = "https://rootfs.fex-emu.gg/Fedora_44/2026-08-11/Fedora_44.ero";
    hash = "sha256-2yUDxP8kouDTmrFp0FoTqRICsm0uhzI0AMxRtGpuHFg=";
  };
in
{
  boot.binfmt.registrations = {
    FEX-x86_64 = fex "x86_64-linux";
    FEX-i386 = fex "i386-linux";
  };

  fileSystems.${rootfs} = {
    device = "${fedora}";
    fsType = "erofs";
    options = [
      "loop"
      "ro"
      "nosuid"
      "nodev"
      "nofail"
    ];
  };

  environment = {
    systemPackages = [ pkgs.fex ];
    sessionVariables.FEX_ROOTFS = rootfs;
  };
}
