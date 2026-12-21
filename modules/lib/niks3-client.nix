{ niks3 }:
pkgs:
(pkgs.callPackage "${niks3}/nix/packages/niks3.nix" { }).overrideAttrs (old: {
  patches = (old.patches or [ ]) ++ [
    ./patches/niks3-skip-signed-by.patch
    ./patches/niks3-upload-completed-by-peer.patch
  ];
})
