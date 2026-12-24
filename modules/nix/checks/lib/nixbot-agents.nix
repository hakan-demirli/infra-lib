{ pkgs, inputs }:
let
  source = (import ../../../lib/nixbot-source.nix { inherit (inputs) nixbot; }).source pkgs;
in
import "${source}/checks/nixbot-agents.nix" {
  inherit pkgs;
  self.nixosModules = {
    nixbot = "${source}/nixosModules/nixbot.nix";
    nixbot-agent = "${source}/nixosModules/nixbot-agent.nix";
  };
}
