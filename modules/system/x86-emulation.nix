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
in
{
  boot.binfmt.registrations = {
    FEX-x86_64 = fex "x86_64-linux";
    FEX-i386 = fex "i386-linux";
  };

  environment.systemPackages = [ pkgs.fex ];
}
