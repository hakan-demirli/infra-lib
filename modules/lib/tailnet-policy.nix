{ lib, inventory }:
let
  inherit (inventory)
    hosts
    clusters
    users
    hostToCluster
    deployController
    ;

  ports = import ./fleet-ports.nix;
  slurmPorts = import ./slurm-ports.nix;
  exporterPorts = import ./exporter-ports.nix;
  buildbarnMonitoring = import ./buildbarn-monitoring.nix { inherit lib; };
  nixFarmMonitoring = import ./nix-farm-monitoring.nix { inherit lib; };

  tags = {
    fleetAdmin = "tag:fleet-admin-client";
    metrics = "tag:metrics";
    nixCache = "tag:nix-binary-cache";
    deployController = "tag:fleet-deploy-controller";
    exitNode = "tag:exit-node";
    peerRelay = "tag:peer-relay";
  };

  nodesOfRole = {
    login = inventory.loginNodesOfCluster or { };
    compute = inventory.computeNodesOfCluster or { };
    storage = inventory.storageNodesOfCluster or { };
    controller = inventory.controllerNodesOfCluster or { };
  };

  activeClusters = lib.filterAttrs (_: c: c.state != "retired") clusters;
  activeClusterIds = lib.attrNames activeClusters;
  slurmClusterIds = lib.filter (
    cid: (clusters.${cid}.scheduler.kind or "none") == "slurm"
  ) activeClusterIds;

  isActiveUser = uid: users ? ${uid} && !(users.${uid}.archived or false);
  isRetiredHost = h: h.state == "retired";
  isAdminClient = h: lib.elem "admin-client" (h.topology_roles or [ ]);
  isMonitoredHost = h: (h.monitoring.enabled or true) && !isRetiredHost h;
  isRemoteDesktopHost =
    h:
    !isRetiredHost h
    && lib.elem (h.labels.sunshine or "false") [
      "true"
      "headless"
    ];

  baseOf =
    cid:
    let
      tag = clusters.${cid}.network.tailscale_tag or null;
    in
    if tag != null then lib.removePrefix "tag:" tag else "cluster-${cid}";

  broadTagOf = cid: "tag:${baseOf cid}";

  roleTagOf =
    cid: role:
    let
      nodes = nodesOfRole.${role};
    in
    if (nodes.${cid} or [ ]) != [ ] then "tag:${baseOf cid}-${role}" else null;

  # SSH starts the headless session; the others are the Sunshine ports.
  remoteDesktopPorts = [
    22
    47984
    47989
    47998
    47999
    48000
    48010
  ];

  remoteDesktopTagOf =
    cid:
    if
      lib.any (hid: (hostToCluster.${hid} or null) == cid && isRemoteDesktopHost hosts.${hid}) (
        lib.attrNames hosts
      )
    then
      "tag:${baseOf cid}-remote-desktop"
    else
      null;

  loginTagOf =
    cid:
    let
      tag = roleTagOf cid "login";
    in
    if tag != null then tag else broadTagOf cid;

  adminClientHosts = lib.filter (h: isAdminClient h && !isRetiredHost h) (lib.attrValues hosts);
  hasAdminClients = adminClientHosts != [ ];
  adminSources = [ (if hasAdminClients then tags.fleetAdmin else "group:admin") ];

  monitoringPorts = lib.unique (
    lib.concatMap (
      h:
      lib.filter (port: port != null) (
        map (exporter: exporterPorts.${exporter} or null) (h.monitoring.exporters or [ ])
      )
    ) (lib.filter isMonitoredHost (lib.attrValues hosts))
    ++ buildbarnMonitoring.portsOf (
      buildbarnMonitoring.targetsOf { inherit clusters hosts hostToCluster; }
    )
    ++ nixFarmMonitoring.portsOf (nixFarmMonitoring.targetsOf { inherit clusters; })
  );

  pushHosts = lib.filter (
    hid: (hosts.${hid}.deploy.delivery or "pull") == "push" && hostToCluster ? ${hid}
  ) inventory.deployableHosts;

  slurmSubmitHostsOf =
    cid:
    lib.filter (hid: (hostToCluster.${hid} or null) == cid) (inventory.hostsWithSlurmClient or [ ]);

  to = tag: port: {
    inherit tag;
    port = toString port;
  };

  rule = reason: src: dst: {
    inherit reason src dst;
    users = [ ];
  };

  userRule = reason: uid: dst: {
    inherit reason dst;
    src = [ ];
    users = [ uid ];
  };

  perCluster = f: lib.concatMap f activeClusterIds;

  perController =
    f:
    perCluster (
      cid:
      let
        controllerTag = roleTagOf cid "controller";
      in
      lib.optional (controllerTag != null) (f cid controllerTag)
    );

  activeUserGrants = cid: lib.filter (g: isActiveUser g.user) clusters.${cid}.access.users;
  knownClusters = lib.filter (cid: clusters ? ${cid});
  loginAccess = cid: [ (to (loginTagOf cid) "*") ];

  adminRule = rule "admin" adminSources (map (cid: to (broadTagOf cid) "*") activeClusterIds);

  monitoringRules = lib.optionals (monitoringPorts != [ ]) (
    perController (
      _: controllerTag: rule "monitoring" [ controllerTag ] (map (to tags.metrics) monitoringPorts)
    )
  );

  logsRules = perController (
    cid: controllerTag: rule "logs" [ (broadTagOf cid) ] [ (to controllerTag ports.logs) ]
  );

  nixCacheRules = perController (
    _: controllerTag: rule "nix-cache" [ tags.nixCache ] [ (to controllerTag ports.nixCache) ]
  );

  inboxRules = perCluster (
    cid:
    let
      senders = lib.filter (tag: tag != null) [
        (roleTagOf cid "controller")
        (roleTagOf cid "compute")
      ];
    in
    lib.optional (hasAdminClients && senders != [ ]) (
      rule "inbox" senders [ (to tags.fleetAdmin ports.inbox) ]
    )
  );

  deployRules = lib.optionals (deployController != null) (
    [
      (rule "deploy-plan" [ tags.metrics ] [ (to tags.deployController ports.deployPlan) ])
      (rule "deploy-cache" [ tags.nixCache ] [ (to tags.deployController ports.nixCache) ])
    ]
    ++ map (
      hid: rule "deploy-push" [ tags.deployController ] [ (to (broadTagOf hostToCluster.${hid}) 22) ]
    ) pushHosts
    ++ perController (
      _: controllerTag:
      rule "deploy-gate" [ tags.deployController ] [ (to controllerTag ports.metricsQuery) ]
    )
  );

  slurmRules = lib.concatMap (
    cid:
    let
      broad = broadTagOf cid;
      controllerTag = roleTagOf cid "controller";
      computeTag = roleTagOf cid "compute";
      submitTags = [
        broad
      ]
      ++ lib.optional (lib.any (hid: isAdminClient hosts.${hid}) (
        slurmSubmitHostsOf cid
      )) tags.fleetAdmin;
      daemonTags = lib.filter (tag: tag != null) [
        controllerTag
        computeTag
      ];
    in
    lib.optionals (controllerTag != null) [
      (rule "slurmctld" [ broad ] [ (to controllerTag slurmPorts.controller) ])
      (rule "slurmdbd" [ broad ] [ (to controllerTag slurmPorts.accounting) ])
    ]
    ++ lib.optional (computeTag != null) (rule "slurmd" [ broad ] [ (to computeTag slurmPorts.node) ])
    ++ lib.optional (daemonTags != [ ]) (
      rule "srun" daemonTags (map (tag: to tag slurmPorts.srun) submitTags)
    )
  ) slurmClusterIds;

  serviceRules = lib.mapAttrsToList (
    name: s:
    rule "service:${name}" (map broadTagOf ([ s.cluster ] ++ s.clients)) [
      (to (roleTagOf s.cluster s.role) s.port)
    ]
  ) (inventory.services or { });

  remoteDesktopRules = perCluster (
    cid:
    let
      tag = remoteDesktopTagOf cid;
    in
    lib.optional (tag != null) (
      rule "remote-desktop" [ (broadTagOf cid) ] (map (to tag) remoteDesktopPorts)
    )
  );

  meshRules = perCluster (
    cid:
    let
      computeTag = roleTagOf cid "compute";
    in
    lib.optional (computeTag != null && clusters.${cid}.network.intra_cluster == "mesh") (
      rule "compute-mesh" [ computeTag ] [ (to computeTag "*") ]
    )
  );

  loginToComputeRules = perCluster (
    cid:
    let
      loginTag = roleTagOf cid "login";
      computeTag = roleTagOf cid "compute";
    in
    lib.optional (loginTag != null && computeTag != null) (
      rule "login-to-compute" [ loginTag ] [ (to computeTag 22) ]
    )
  );

  storageRules =
    reason: storageClustersOf:
    perCluster (
      cid:
      let
        computeTag = roleTagOf cid "compute";
      in
      lib.optionals (computeTag != null) (
        lib.concatMap (
          storageCid:
          let
            storageTag = roleTagOf storageCid "storage";
          in
          lib.optionals (storageTag != null) (
            map (
              port: rule reason [ computeTag ] [ (to storageTag port) ]
            ) clusters.${storageCid}.network.storage.ports_tcp
          )
        ) (storageClustersOf cid)
      )
    );

  computeToStorageRules =
    storageRules "compute-storage-intra" (cid: [ cid ])
    ++ storageRules "compute-storage-inter" (
      cid: knownClusters clusters.${cid}.network.egress.clusters
    );

  teamGrantRules = perCluster (
    cid: map (g: rule "team-grant" [ "group:${g.team}" ] (loginAccess cid)) clusters.${cid}.access.teams
  );

  userGrantRules = perCluster (
    cid: map (g: userRule "user-grant" g.user (loginAccess cid)) (activeUserGrants cid)
  );

  egressClusterRules = perCluster (
    cid:
    lib.concatMap (
      otherCid:
      map (
        g: rule "egress-cluster" [ "group:${g.team}" ] (loginAccess otherCid)
      ) clusters.${cid}.access.teams
    ) (knownClusters clusters.${cid}.network.egress.clusters)
  );

  teamSubmitRules = perCluster (
    cid:
    lib.concatMap (
      g: map (otherCid: rule "team-submit" [ "group:${g.team}" ] (loginAccess otherCid)) g.can_submit_to
    ) clusters.${cid}.access.teams
  );

  userSubmitRules = perCluster (
    cid:
    lib.concatMap (
      g: map (otherCid: userRule "user-submit" g.user (loginAccess otherCid)) g.can_submit_to
    ) (activeUserGrants cid)
  );

  scopedRules =
    monitoringRules
    ++ logsRules
    ++ nixCacheRules
    ++ inboxRules
    ++ deployRules
    ++ slurmRules
    ++ serviceRules
    ++ remoteDesktopRules
    ++ meshRules
    ++ loginToComputeRules
    ++ computeToStorageRules
    ++ teamGrantRules
    ++ userGrantRules
    ++ egressClusterRules
    ++ teamSubmitRules
    ++ userSubmitRules;
in
{
  inherit
    tags
    nodesOfRole
    activeClusters
    isActiveUser
    isRetiredHost
    isAdminClient
    isMonitoredHost
    isRemoteDesktopHost
    broadTagOf
    roleTagOf
    remoteDesktopTagOf
    adminClientHosts
    hasAdminClients
    adminSources
    slurmSubmitHostsOf
    adminRule
    scopedRules
    ;

  rules = [ adminRule ] ++ scopedRules;
}
