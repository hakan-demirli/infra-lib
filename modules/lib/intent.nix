{ lib, inventory }:
with lib;
let
  inherit (inventory)
    hosts
    clusters
    teams
    users
    hostToCluster
    hostTopologyRoles
    usersOnCluster
    hostsWithSlurmClient
    deployController
    ;

  accounts = import ./accounts.nix { inherit lib; };
  slurmPorts = import ./slurm-ports.nix;
  policy = import ./tailnet-policy.nix { inherit lib inventory; };
  inherit (policy)
    tags
    isActiveUser
    isRetiredHost
    isMonitoredHost
    broadTagOf
    roleTagOf
    ;

  liveHostIds = attrNames (filterAttrs (_: h: !isRetiredHost h) hosts);
  userOwnsAdminClient =
    uid:
    any (
      h: (h.ownership.owner or null) == uid || (h.ownership.operator or null) == uid
    ) policy.adminClientHosts;

  policyTagsOfHost =
    hid:
    let
      cid = hostToCluster.${hid} or null;
      nrs = hostTopologyRoles.${hid} or [ ];
      roleTags =
        if elem "admin-client" nrs then
          [ tags.fleetAdmin ]
        else if cid == null then
          [ ]
        else
          unique (
            [ (broadTagOf cid) ]
            ++ filter (tag: tag != null) (map (roleTagOf cid) (filter (role: policy.nodesOfRole ? ${role}) nrs))
          );
      clusterHasController = cid != null && roleTagOf cid "controller" != null;
    in
    roleTags
    ++ optional (isMonitoredHost hosts.${hid}) tags.metrics
    ++ optional clusterHasController tags.nixCache
    ++ optional (hid == deployController) tags.deployController
    ++ optional (hosts.${hid}.tailnet_exit_node or false) tags.exitNode
    ++ optional ((hosts.${hid}.tailnet_peer_relay or null) != null) tags.peerRelay
    ++ optional (cid != null && policy.isRemoteDesktopHost hosts.${hid}) (
      policy.remoteDesktopTagOf cid
    );

  hostPolicyTags = mapAttrs (hid: _: policyTagsOfHost hid) hosts;

  groupsOfUser =
    uid:
    let
      u = users.${uid} or null;
    in
    if u == null || (u.archived or false) then
      [ ]
    else
      (optional (elem "tailnet" u.admin_scopes) "group:admin")
      ++ map (tid: "group:${tid}") (
        filter (tid: any (m: m.user == uid) (teams.${tid} or { members = [ ]; }).members) (attrNames teams)
      );

  userGroups = mapAttrs (uid: _: groupsOfUser uid) users;

  aclRules = concatMap (
    rule:
    map (dst: {
      inherit (rule) reason;
      src = rule.src ++ rule.users;
      dst = dst.tag;
      inherit (dst) port;
    }) rule.dst
  ) policy.rules;

  hostOwners =
    hid:
    let
      inherit (hosts.${hid}) ownership;
      team = if ownership.team == null then null else teams.${ownership.team} or null;
    in
    optional (ownership.owner != null) ownership.owner
    ++ optionals (team != null) (map (m: m.user) (filter (m: m.role == "admin") team.members));

  hostTrusted =
    hid:
    let
      owners = hostOwners hid;
    in
    all (entry: !entry.root_capable || elem entry.user owners) (
      attrValues (accounts.onHost inventory hid)
    )
    && all (uid: elem uid owners) (hosts.${hid}.ssh_trust.root or [ ]);

  deployDependencies =
    hid:
    let
      cid = hostToCluster.${hid} or null;
      c = if cid == null then null else clusters.${cid};
      controllers = if c == null || c.scheduler.kind != "slurm" then [ ] else c.scheduler.controllers;
      partitionNodes = concatMap (p: p.nodes) (attrValues (c.scheduler.partitions or { }));
      usesSlurm = elem hid partitionNodes || elem hid hostsWithSlurmClient;
    in
    optionals (usesSlurm && !elem hid controllers) (
      filter (d: elem d inventory.deployableHosts) controllers
    );

  deployPlan = {
    controller = deployController;
    hosts = genAttrs (filter (hid: isMonitoredHost hosts.${hid}) inventory.deployableHosts) (
      hid:
      let
        system = hosts.${hid}.hardware.arch;
      in
      {
        inherit (hosts.${hid}.deploy) wave hold delivery;
        inherit system;
        after = deployDependencies hid;
        trusted = hostTrusted hid;
        cache = deployController != null && elem tags.nixCache (policyTagsOfHost hid);
      }
    );
  };

  canUserReach =
    uid: hid: port:
    let
      uGroups = userGroups.${uid} or [ ];
      uSelfTags = [ uid ] ++ optional (userOwnsAdminClient uid) tags.fleetAdmin;
      hTags = hostPolicyTags.${hid} or [ ];
      srcMatches = rule: any (s: elem s uGroups || elem s uSelfTags) rule.src;
      dstMatches = rule: elem rule.dst hTags && (rule.port == "*" || port == "*" || rule.port == port);
    in
    any (r: srcMatches r && dstMatches r) aclRules;

  canHostReach =
    srcHid: dstHid: port:
    let
      srcTags = hostPolicyTags.${srcHid} or [ ];
      dstTagsLocal = hostPolicyTags.${dstHid} or [ ];
      srcMatches = rule: any (s: elem s srcTags) rule.src;
      dstMatches =
        rule: elem rule.dst dstTagsLocal && (rule.port == "*" || port == "*" || rule.port == port);
    in
    any (r: srcMatches r && dstMatches r) aclRules;

  validAccountGrants = concatLists (
    map (
      hid:
      concatLists (
        mapAttrsToList (
          _: entry:
          map (grant: {
            inherit (grant) user unix_tier;
            host = hid;
            account = entry.account.username;
            source = if grant.via_team == null then "user-grant" else "team:${grant.via_team}";
            archived = false;
          }) entry.grants
        ) (accounts.onHost inventory hid)
      )
    ) liveHostIds
  );

  tierRootGrants =
    map
      (
        grant:
        grant
        // {
          account = "root";
          source = "unix-tier:${grant.unix_tier}";
        }
      )
      (
        filter (
          grant: (inventory.unixAccessTiers.${grant.unix_tier} or { root_ssh = false; }).root_ssh
        ) validAccountGrants
      );

  trustGrants = concatLists (
    map (
      hid:
      let
        h = hosts.${hid};
        per = h.ssh_trust;
      in
      concatLists (
        mapAttrsToList (
          target: uids:
          map (uid: {
            user = uid;
            host = hid;
            account = target;
            unix_tier = null;
            source = "ssh_trust";
            inherit ((users.${uid} or { archived = true; })) archived;
          }) uids
        ) per
      )
    ) liveHostIds
  );

  validTrustGrants = filter (g: !g.archived && users ? ${g.user}) trustGrants;

  sshGrants = validAccountGrants ++ tierRootGrants ++ validTrustGrants;

  slurmClusters = filterAttrs (_: c: c.scheduler.kind == "slurm") policy.activeClusters;

  hostsCanSubmitForUser =
    uid:
    filter (
      hid:
      any (
        g: g.user == uid && g.host == hid && g.account != null && g.account != "root"
      ) validAccountGrants
    ) hostsWithSlurmClient;

  slurmSubmitGrants = concatMap (
    cid:
    let
      c = slurmClusters.${cid};
      usersHere = unique (
        map (e: e.user) (filter (g: g.user != null && isActiveUser g.user) (usersOnCluster.${cid} or [ ]))
      );
    in
    concatMap (
      uid:
      let
        sources = hostsCanSubmitForUser uid;
      in
      concatMap (
        srcHid:
        map (ctrl: {
          user = uid;
          fromHost = srcHid;
          toCluster = cid;
          controller = ctrl;
        }) c.scheduler.controllers
      ) sources
    ) usersHere
  ) (attrNames slurmClusters);

  violationsSshNoTailnet = concatMap (
    g:
    let
      h = hosts.${g.host};
      intent = h.ssh_trust_intent.${g.account} or null;
      requireTailnet =
        if intent == null then !policy.isAdminClient h else elem "tailnet" intent.allow_paths;
      reachable = canUserReach g.user g.host "22";
    in
    if requireTailnet && !reachable then
      [
        {
          kind = "ssh-no-tailnet";
          severity = "error";
          message = "user '${g.user}' has account '${g.account}' on host '${g.host}' (source=${g.source}) but no headscale ACL rule reaches that host on :22";
          inherit (g) user;
          inherit (g) host;
          inherit (g) account;
          inherit (g) source;
        }
      ]
    else
      [ ]
  ) sshGrants;

  violationsSlurmNoTailnet = concatMap (
    sg:
    if !(canUserReach sg.user sg.controller "*") then
      [
        {
          kind = "slurm-no-tailnet";
          severity = "error";
          message = "user '${sg.user}' can submit to cluster '${sg.toCluster}' from '${sg.fromHost}' but cannot reach slurmctld host '${sg.controller}' via headscale";
          inherit (sg) user;
          host = sg.controller;
          inherit (sg) fromHost toCluster;
        }
      ]
    else
      [ ]
  ) slurmSubmitGrants;

  slurmDaemonPaths = concatMap (
    cid:
    let
      inherit (slurmClusters.${cid}.scheduler) controllers partitions;
      nodes = unique (concatMap (p: p.nodes) (attrValues partitions));
      submitHosts = policy.slurmSubmitHostsOf cid;
      paths =
        purpose: port: sources: targets:
        concatMap (
          src:
          map (dst: {
            inherit
              cid
              purpose
              port
              src
              dst
              ;
          }) targets
        ) sources;
    in
    paths "slurmctld" (toString slurmPorts.controller) (unique (nodes ++ submitHosts)) controllers
    ++ paths "slurmdbd" (toString slurmPorts.accounting) (unique (nodes ++ submitHosts)) controllers
    ++ paths "slurmd" (toString slurmPorts.node) (unique (controllers ++ submitHosts)) nodes
    ++ paths "srun" slurmPorts.srun (unique (controllers ++ nodes)) submitHosts
  ) (attrNames slurmClusters);

  violationsSlurmDaemons = map (p: {
    kind = "slurm-daemon-no-tailnet";
    severity = "error";
    message = "slurm cluster '${p.cid}': '${p.src}' cannot reach ${p.purpose} on '${p.dst}' port ${p.port} via headscale";
    host = p.dst;
    inherit (p) src port;
    cluster = p.cid;
  }) (filter (p: p.src != p.dst && !canHostReach p.src p.dst p.port) slurmDaemonPaths);

  violationsSlurmNoClient = concatMap (
    cid:
    let
      usersHere = unique (
        map (e: e.user) (filter (g: g.user != null && isActiveUser g.user) (usersOnCluster.${cid} or [ ]))
      );
      noClient = filter (uid: hostsCanSubmitForUser uid == [ ]) usersHere;
    in
    map (uid: {
      kind = "slurm-no-client-host";
      severity = "warn";
      message = "user '${uid}' is granted access to slurm cluster '${cid}' but has no UNIX account on any host that installs services/slurm-client; they can't sbatch from anywhere";
      user = uid;
      cluster = cid;
    }) noClient
  ) (attrNames slurmClusters);

  violationsUntrustedCache = map (hid: {
    kind = "untrusted-cache-client";
    severity = "error";
    message = "host '${hid}' can read the fleet binary caches but grants root to users who do not own it";
    host = hid;
  }) (filter (hid: elem tags.nixCache (policyTagsOfHost hid) && !hostTrusted hid) (attrNames hosts));

  intentViolations =
    violationsSshNoTailnet
    ++ violationsSlurmNoTailnet
    ++ violationsSlurmDaemons
    ++ violationsSlurmNoClient
    ++ violationsUntrustedCache;

  errors = filter (v: v.severity == "error") intentViolations;
  warnings = filter (v: v.severity == "warn") intentViolations;

in
{
  inherit
    aclRules
    deployPlan
    tags
    hostPolicyTags
    userGroups
    sshGrants
    slurmSubmitGrants
    intentViolations
    errors
    warnings
    canUserReach
    canHostReach
    ;
}
