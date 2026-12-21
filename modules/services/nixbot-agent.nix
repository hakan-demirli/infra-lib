{
  inputs,
  host ? null,
  ...
}:
let
  # A module without an inventory host is under test on x86_64-linux.
  system = if host == null then "x86_64-linux" else host.hardware.arch;
  source = import ../lib/nixbot-source.nix {
    inherit (inputs) nixbot;
  } inputs.nixpkgs.legacyPackages.${system};
in
{
  imports = [ "${source}/nixosModules/nixbot-agent.nix" ];
}
