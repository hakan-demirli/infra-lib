{ nix-grpc-store }:
pkgs:
let
  inherit (pkgs) lib;
  packages = pkgs.callPackage "${nix-grpc-store}/nix/packages" { nixPackages = pkgs.nix.libs; };
  crossCompiled = import ./cross-compiled.nix { inherit lib pkgs; };

  # The builders of a farm are x86_64-linux. An aarch64-linux scheduler gets its
  # daemon from a cross compiler, and the x86_64-linux build runs the tests.
  daemon =
    if pkgs.stdenv.hostPlatform.isAarch64 then
      crossCompiled.callPackage "${nix-grpc-store}/nix/packages/nix-grpc-store.nix" (set: {
        inherit (packages) jwt-cpp;
        inherit (pkgs.nix.libs) nix-store nix-util;
        stdenv = set.clangStdenv;
      })
    else
      packages.default;
in
daemon.overrideAttrs (old: {
  patches = (old.patches or [ ]) ++ [
    ./patches/nix-grpc-store-inputs-in-one-call.patch
    ./patches/nix-grpc-store-keep-long-builds.patch
    ./patches/nix-grpc-store-rooms.patch
    ./patches/nix-grpc-store-build-without-substitutes.patch
    ./patches/nix-grpc-store-room-shares.patch
  ];
})
