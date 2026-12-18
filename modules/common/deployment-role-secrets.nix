{
  lib,
  self,
  host,
  cluster,
  ...
}:
with lib;
let
  hid = host.id;
  hostDeploymentRoles = host.deployment_roles;

  walkSource =
    kind: srcId: paths: bucketPath:
    if paths == { } then
      [ ]
    else if !(builtins.pathExists bucketPath) then
      throw ''
        deployment-role-secrets: ${kind} '${srcId}' on host '${hid}' declares secret_paths but no encrypted bucket exists at ${toString bucketPath}.
        Add the sops file or drop the declaration.
      ''
    else
      let
        bucket = builtins.path {
          path = bucketPath;
          name = "${srcId}.yml";
        };
      in
      mapAttrsToList (name: spec: {
        inherit name spec bucket;
        sourceKind = kind;
        sourceId = srcId;
      }) paths;

  deploymentRoleEntries =
    deploymentRoleId:
    let
      deploymentRole =
        cluster.deploymentRoles.${deploymentRoleId}
          or (throw "deployment-role-secrets: host '${hid}' references deployment role '${deploymentRoleId}' which is not declared in inventory.");
      paths = deploymentRole.secret_paths or { };
    in
    walkSource "deployment-role" deploymentRoleId paths (
      self + "/secrets/deployment-roles/${deploymentRoleId}.yml"
    );

  hostCluster = cluster.hostToCluster.${hid} or null;
  clusterEntries =
    if hostCluster == null then
      [ ]
    else
      let
        c =
          cluster.clusters.${hostCluster}
            or (throw "deployment-role-secrets: host '${hid}' is mapped to cluster '${hostCluster}' which is not declared.");
        paths = c.secret_paths or { };
      in
      walkSource "cluster" hostCluster paths (self + "/secrets/clusters/${hostCluster}.yml");

  allEntries = concatLists (map deploymentRoleEntries hostDeploymentRoles) ++ clusterEntries;

  byName = foldl' (
    acc: e:
    let
      n = e.name;
      tag = "${e.sourceKind}:${e.sourceId}";
    in
    acc // { ${n} = (acc.${n} or [ ]) ++ [ tag ]; }
  ) { } allEntries;

  collisions = filterAttrs (_: sources: length (unique sources) > 1) byName;

  collisionMessages = mapAttrsToList (
    name: sources:
    "secret '${name}' declared by multiple sources on host '${hid}': "
    + concatStringsSep ", " (unique sources)
  ) collisions;

  mkSopsEntry = entry: {
    inherit (entry) name;
    value = {
      sopsFile = entry.bucket;
      inherit (entry.spec)
        path
        owner
        group
        mode
        ;
      key = entry.spec.source_key;
    };
  };

  sopsEntries = listToAttrs (map mkSopsEntry allEntries);
in
{
  config = mkMerge [
    {
      assertions = map (msg: {
        assertion = false;
        message = msg;
      }) collisionMessages;
    }

    (mkIf (sopsEntries != { }) {
      sops.secrets = sopsEntries;
    })
  ];
}
