{ lib, ... }:
{
  perSystem =
    { config, pkgs, ... }:
    {
      devShells.default = pkgs.mkShellNoCC {
        packages = with pkgs; [
          nixVersions.latest
          nix-output-monitor
          nixfmt
          statix
          deadnix
          taplo
          jq
          gitMinimal
        ];
      };

      checks = lib.mapAttrs' (name: lib.nameValuePair "devshell-${name}") config.devShells;
    };
}
