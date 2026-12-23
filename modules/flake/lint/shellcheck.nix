{ config, lib, ... }:
let
  cfg = config.lint;

  files = import ./first-lines.nix {
    inherit lib;
    inherit (cfg) root;
  };

  shellShebang = "#!(/usr/bin/env[[:space:]]+(bash|sh)|/bin/(ba)?sh)([[:space:]].*)?";

  scripts = lib.fileset.unions (
    [
      (lib.fileset.fileFilter (
        file: file.type == "regular" && (file.hasExt "sh" || file.hasExt "bash")
      ) cfg.root)
    ]
    ++ map (file: file.path) (lib.filter (file: builtins.match shellShebang file.line != null) files)
  );
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.shellcheck =
        pkgs.runCommand "shellcheck-all"
          {
            nativeBuildInputs = [ pkgs.shellcheck ];
            src = lib.fileset.toSource {
              inherit (cfg) root;
              fileset = scripts;
            };
            passthru.ciScope = cfg.ciScope;
          }
          ''
            cd $src
            find . -type f | sort > "$TMPDIR/scripts.txt"

            echo "Running shellcheck on:"
            cat "$TMPDIR/scripts.txt"
            xargs -r -d '\n' -a "$TMPDIR/scripts.txt" shellcheck --

            touch $out
          '';
    };
}
