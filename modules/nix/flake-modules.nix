{ lib, ... }:
let
  flakeModules = {
    dendritic-tools = ../flake/dendritic-tools.nix;
  };
in
{
  imports = lib.attrValues flakeModules;

  flake = { inherit flakeModules; };
}
