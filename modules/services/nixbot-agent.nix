{ inputs, host, ... }:
let
  source = import ../lib/nixbot-source.nix {
    inherit (inputs) nixbot;
  } inputs.nixpkgs.legacyPackages.${host.hardware.arch};
in
{
  imports = [ "${source}/nixosModules/nixbot-agent.nix" ];
}
