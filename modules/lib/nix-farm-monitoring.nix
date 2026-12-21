{ lib }:
let
  ports = import ./nix-farm-ports.nix;
  portOfRole = {
    daemon = ports.diagnostics.daemon;
    storage = ports.storage.admin;
    cache-index = ports.cacheIndex;
  };
  roles = lib.attrNames portOfRole;
in
{
  inherit roles;

  portOf = role: portOfRole.${role};

  targetsOf =
    { clusters }:
    let
      farms = lib.mapAttrsToList (_: c: c.nix_farm) (
        lib.filterAttrs (_: c: c.state != "retired" && (c.nix_farm or null) != null) clusters
      );
      nodesOf = farm: [ farm.scheduler ] ++ farm.builders;
    in
    {
      daemon = lib.unique (lib.concatMap nodesOf farms);
      storage = lib.unique (lib.concatMap (farm: nodesOf farm ++ farm.storage) farms);
      cache-index = lib.unique (map (farm: farm.scheduler) farms);
    };

  portsOf = targets: map (role: portOfRole.${role}) (lib.filter (role: targets.${role} != [ ]) roles);
}
