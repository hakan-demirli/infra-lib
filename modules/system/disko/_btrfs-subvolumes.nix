{ lib, separateHome }:
let
  mounted = mountpoint: {
    inherit mountpoint;
    mountOptions = [
      "compress=zstd"
      "noatime"
    ];
  };
in
{
  "/root" = mounted "/";
  "/root-blank" = { };
  "/nix" = mounted "/nix";
  "/persist" = mounted "/persist";
}
// lib.optionalAttrs separateHome { "/home" = mounted "/home"; }
