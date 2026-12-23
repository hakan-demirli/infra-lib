{ lib, flake-parts-lib, ... }:
{
  options.perSystem = flake-parts-lib.mkPerSystemOption (
    { config, pkgs, ... }:
    let
      cfg = config.devshell;
    in
    {
      options.devshell = {
        packages = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [ ];
          description = "Packages that the repository adds to the default shell.";
        };
        ciScope = import ./ci-scope.nix { inherit lib; };
      };

      config = {
        devShells.default = pkgs.mkShellNoCC {
          packages =
            (with pkgs; [
              nixVersions.latest
              nix-output-monitor
              nixfmt
              statix
              deadnix
              taplo
              jq
              gitMinimal
            ])
            ++ cfg.packages;
        };

        checks = lib.mapAttrs' (
          name: shell: lib.nameValuePair "devshell-${name}" (shell // { inherit (cfg) ciScope; })
        ) config.devShells;
      };
    }
  );
}
