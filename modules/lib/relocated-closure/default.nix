{
  pkgs,
  name,
  roots,
}:
let
  relocate = pkgs.buildGoModule {
    pname = "relocate-closure";
    version = "0.1.0";
    src = ./relocate;
    vendorHash = null;
    env.CGO_ENABLED = 0;
    meta = {
      description = "Copy a Nix closure into a tree whose loader paths and symlinks are relative";
      license = pkgs.lib.licenses.cc-by-40;
      mainProgram = "relocate-closure";
    };
  };
in
pkgs.runCommand "relocated-${name}"
  {
    nativeBuildInputs = [
      relocate
      pkgs.patchelf
    ];
    closure = pkgs.closureInfo { rootPaths = roots; };
    passthru.locate = path: "nix/store/${builtins.unsafeDiscardStringContext (baseNameOf path)}";
  }
  ''
    relocate-closure $out $closure/store-paths
  ''
