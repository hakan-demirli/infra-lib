{ nix-grpc-store }:
pkgs:
(pkgs.callPackage "${nix-grpc-store}/nix/packages" { nixPackages = pkgs.nix.libs; })
.default.overrideAttrs
  (old: {
    patches = (old.patches or [ ]) ++ [
      ./patches/nix-grpc-store-max-cores.patch
    ];
  })
