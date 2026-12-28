{ nix-grpc-store }:
pkgs:
(pkgs.callPackage "${nix-grpc-store}/nix/packages" { nixPackages = pkgs.nix.libs; })
.default.overrideAttrs
  (old: {
    patches = (old.patches or [ ]) ++ [
      ./patches/nix-grpc-store-inputs-in-one-call.patch
      ./patches/nix-grpc-store-keep-long-builds.patch
      ./patches/nix-grpc-store-rooms.patch
      ./patches/nix-grpc-store-build-without-substitutes.patch
      ./patches/nix-grpc-store-room-shares.patch
    ];
  })
