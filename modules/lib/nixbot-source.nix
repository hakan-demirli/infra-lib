{ nixbot }:
pkgs:
pkgs.applyPatches {
  name = "nixbot-source";
  src = nixbot;
  patches = [
    ./patches/nixbot-flake-update-fast-forward-only.patch
    ./patches/nixbot-agents.patch
  ];
}
