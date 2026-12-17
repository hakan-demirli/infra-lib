{
  lib,
  modulesPath,
  pkgs,
  ...
}:
let
  magics = import (modulesPath + "/../lib/binfmt-magics.nix");
  x86 = import pkgs.path {
    system = "x86_64-linux";
    inherit (pkgs) config;
  };

  fex = system: {
    inherit (magics.${system}) magicOrExtension mask;
    interpreter = lib.getExe' pkgs.fex "FEX";
    wrapInterpreterInShell = false;
    preserveArgvZero = true;
    matchCredentials = true;
    fixBinary = true;
  };

  wine = pkgs.symlinkJoin {
    name = "wine-x86_64-${x86.wineWow64Packages.stable.version}";
    paths = [ x86.wineWow64Packages.stable ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      for program in "$out"/bin/*; do
        wrapProgram "$program" \
          --set LIBGL_DRIVERS_PATH ${x86.mesa}/lib/dri \
          --set __EGL_VENDOR_LIBRARY_FILENAMES ${x86.mesa}/share/glvnd/egl_vendor.d/50_mesa.json \
          --set __GLX_VENDOR_LIBRARY_NAME mesa \
          --set VK_DRIVER_FILES ${x86.mesa}/share/vulkan/icd.d/freedreno_icd.x86_64.json \
          --prefix LD_LIBRARY_PATH : ${
            lib.makeLibraryPath [
              x86.mesa
              x86.libglvnd
              x86.vulkan-loader
            ]
          }
      done
    '';
  };
in
{
  boot.binfmt.registrations = {
    FEX-x86_64 = fex "x86_64-linux";
    FEX-i386 = fex "i386-linux";
  };

  environment.systemPackages = [
    pkgs.fex
    wine
  ];
}
