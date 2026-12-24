args@{ inputs, ... }:
{
  imports = [
    ((import ../lib/nixbot-source.nix { inherit (inputs) nixbot; }).module args "nixbot-agent")
  ];
}
