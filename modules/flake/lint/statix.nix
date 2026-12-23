{ config, lib, ... }:
let
  cfg = config.lint;
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.statix =
        pkgs.runCommand "statix"
          {
            nativeBuildInputs = [ pkgs.statix ];
            src = lib.fileset.toSource {
              inherit (cfg) root;
              fileset = lib.fileset.fileFilter (file: file.hasExt "nix" || file.name == "statix.toml") cfg.root;
            };
            passthru.ciScope = cfg.ciScope;
          }
          ''
            cp -r $src ./src
            chmod -R +w ./src
            cd ./src
            echo "Running statix check ..."
            statix check .
            touch $out
          '';
    };
}
