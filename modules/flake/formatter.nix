{ lib, flake-parts-lib, ... }:
{
  options.perSystem = flake-parts-lib.mkPerSystemOption (
    { config, pkgs, ... }:
    let
      cfg = config.treefmt;

      statix-wrapper = pkgs.writeShellScriptBin "statix-fix" ''
        for path in "$@"; do
          ${pkgs.statix}/bin/statix fix "$path"
        done
      '';
    in
    {
      options.treefmt = {
        runtimeInputs = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [ ];
          description = "Packages of the formatters that the repository adds.";
        };
        excludes = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Globs that the repository adds to the files that treefmt ignores.";
        };
        formatters = lib.mkOption {
          type = lib.types.attrsOf (pkgs.formats.toml { }).type;
          default = { };
          description = "treefmt formatters that the repository adds.";
        };
      };

      config.formatter = pkgs.treefmt.withConfig {
        runtimeInputs =
          (with pkgs; [
            nixfmt
            deadnix
            statix
            taplo
          ])
          ++ cfg.runtimeInputs;

        settings = {
          on-unmatched = "info";
          tree-root-file = "flake.nix";

          global.excludes = [
            "flake.lock"
            ".direnv/**"
            "result"
            "result-*"
          ]
          ++ cfg.excludes;

          formatter = {
            deadnix = {
              command = "deadnix";
              options = [ "--edit" ];
              includes = [ "*.nix" ];
              priority = 1;
            };

            statix = {
              command = "${statix-wrapper}/bin/statix-fix";
              includes = [ "*.nix" ];
              priority = 2;
            };

            nixfmt = {
              command = "nixfmt";
              includes = [ "*.nix" ];
              priority = 3;
            };

            taplo = {
              command = "taplo";
              options = [ "fmt" ];
              includes = [ "*.toml" ];
              priority = 1;
            };
          }
          // cfg.formatters;
        };
      };
    }
  );
}
