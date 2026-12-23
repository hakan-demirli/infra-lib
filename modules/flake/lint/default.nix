{ lib, ... }:
{
  imports = [
    ./deadnix.nix
    ./formatting.nix
    ./shebangs.nix
    ./shellcheck.nix
    ./statix.nix
  ];

  options.lint = {
    root = lib.mkOption {
      type = lib.types.path;
      description = "Root directory of the repository. The lint checks read their files from it.";
    };
    ciScope = import ../ci-scope.nix { inherit lib; };
  };
}
