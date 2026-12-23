{ config, lib, ... }:
let
  cfg = config.lint;

  filesOfInclude =
    pattern:
    let
      extension = builtins.match "\\*\\.([^/*]+)" pattern;
      directory = builtins.match "([^*]+)/\\*\\*" pattern;
    in
    if extension != null then
      lib.fileset.fileFilter (file: file.hasExt (lib.head extension)) cfg.root
    else if directory != null then
      cfg.root + "/${lib.head directory}"
    else
      throw "checks.formatting: no file set for the treefmt include ${pattern}";
in
{
  imports = [ ../formatter.nix ];

  perSystem =
    { config, pkgs, ... }:
    {
      checks.formatting =
        pkgs.runCommand "check-formatting"
          {
            nativeBuildInputs = [ config.formatter ];
            src = lib.fileset.toSource {
              inherit (cfg) root;
              fileset = lib.fileset.unions (
                # prettier skips the files that a .gitignore names.
                [ (lib.fileset.fileFilter (file: file.name == ".gitignore") cfg.root) ]
                ++ map filesOfInclude (
                  lib.concatMap (formatter: formatter.includes) (
                    lib.attrValues config.formatter.config.settings.formatter
                  )
                )
              );
            };
            passthru.ciScope = cfg.ciScope;
          }
          ''
            cp -r $src ./src
            chmod -R +w ./src
            cd ./src

            echo "Running treefmt --ci ..."
            treefmt --ci -v

            touch $out
          '';
    };
}
