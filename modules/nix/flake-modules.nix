{ lib, ... }:
let
  flakeModules = {
    dendritic-tools = ../flake/dendritic-tools.nix;
    devshells = ../flake/devshells.nix;
    formatter = ../flake/formatter.nix;
  };
in
{
  imports = lib.attrValues flakeModules;

  flake = { inherit flakeModules; };
}
