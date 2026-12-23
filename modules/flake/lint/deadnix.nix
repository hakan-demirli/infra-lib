{ config, lib, ... }:
let
  cfg = config.lint;
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.deadnix =
        pkgs.runCommand "deadnix"
          {
            nativeBuildInputs = [ pkgs.deadnix ];
            src = lib.fileset.toSource {
              inherit (cfg) root;
              fileset = lib.fileset.fileFilter (file: file.hasExt "nix") cfg.root;
            };
            passthru.ciScope = cfg.ciScope;
          }
          ''
            cp -r $src ./src
            chmod -R +w ./src
            cd ./src
            echo "Running deadnix --fail ..."
            deadnix --fail .
            touch $out
          '';
    };
}
