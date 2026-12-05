{ lib }:
let
  inherit ((import ./buildbarn-ports.nix)) diagnostics;
  roles = [
    "scheduler"
    "storage"
    "worker"
    "frontend"
  ];
in
{
  inherit roles;

  portOf = role: diagnostics.${role};

  targetsOf =
    {
      clusters,
      hosts,
      hostToCluster,
    }:
    let
      active = lib.filterAttrs (
        _: c: c.state != "retired" && (c.remote_execution or null) != null
      ) clusters;
      workersOf =
        cid:
        lib.attrNames (
          lib.filterAttrs (
            hid: h: (h.remote_execution_worker or null) != null && (hostToCluster.${hid} or null) == cid
          ) hosts
        );
    in
    rec {
      scheduler = lib.unique (lib.mapAttrsToList (_: c: c.remote_execution.scheduler) active);
      storage = lib.unique (
        lib.concatLists (lib.mapAttrsToList (_: c: c.remote_execution.storage) active)
      );
      worker = lib.unique (lib.concatMap workersOf (lib.attrNames active));
      frontend = lib.unique (scheduler ++ storage ++ worker);
    };

  portsOf =
    targets: map (role: diagnostics.${role}) (lib.filter (role: targets.${role} != [ ]) roles);
}
