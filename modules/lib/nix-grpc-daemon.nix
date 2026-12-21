{ nix-grpc-store }:
pkgs:
(pkgs.callPackage "${nix-grpc-store}/nix/packages" { nixPackages = pkgs.nix.libs; })
.default.overrideAttrs
  (old: {
    patches = (old.patches or [ ]) ++ [
      ./patches/nix-grpc-store-max-cores.patch
      ./patches/nix-grpc-store-inputs-in-one-call.patch
      ./patches/nix-grpc-store-build-units.patch
      ./patches/nix-grpc-store-nixos-tests-hold-no-cpus.patch
      ./patches/nix-grpc-store-build-memory.patch
      ./patches/nix-grpc-store-keep-long-builds.patch
      ./patches/nix-grpc-store-fewer-cpus.patch
    ];
  })
