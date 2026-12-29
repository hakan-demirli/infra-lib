# The daemon of an aarch64-linux scheduler comes from a cross compiler, and no
# other check builds it.
{ pkgs, inputs }:
let
  aarch64 = import inputs.nixpkgs { system = "aarch64-linux"; };
  daemon = import ../../../lib/nix-grpc-daemon.nix { inherit (inputs) nix-grpc-store; } aarch64;
in
# The daemon refuses this option without rooms: it runs, and it has the patches.
pkgs.runCommand "nix-farm-daemon-aarch64" { } ''
  ! ${aarch64.stdenv.hostPlatform.emulator pkgs} ${daemon}/bin/nix-grpc-daemon --build-seconds-least 60 2> $out
  grep -F "need --build-rooms" $out
''
