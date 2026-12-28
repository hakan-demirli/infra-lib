{ nixbot }:
let
  source =
    pkgs:
    pkgs.applyPatches {
      name = "nixbot-source";
      src = nixbot;
      patches = [
        ./patches/nixbot-flake-update-fast-forward-only.patch
        ./patches/nixbot-agents.patch
        # Mic92/nixbot#334, until the locked nixbot has it.
        ./patches/nixbot-nix-eval-jobs-2-36.patch
      ];
    };
in
{
  inherit source;

  module =
    {
      inputs,
      host ? null,
      ...
    }:
    name:
    let
      # A module without an inventory host is under test on x86_64-linux.
      system = if host == null then "x86_64-linux" else host.hardware.arch;
    in
    "${source inputs.nixpkgs.legacyPackages.${system}}/nixosModules/${name}.nix";
}
