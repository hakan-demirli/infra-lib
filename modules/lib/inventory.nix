{
  lib,
  self,
  types,
}:
with lib;
let
  root = self + "/inventory";
  accounts = import ./accounts.nix { inherit lib; };

  argsModule = {
    _module.args = { inherit lib; };
  };

  evalRaw =
    schemaModule: raw:
    (evalModules {
      modules = [
        argsModule
        schemaModule
        { config = raw; }
      ];
    }).config;

  collectEntityFiles =
    dir:
    if !builtins.pathExists dir then
      [ ]
    else
      let
        go =
          subdir: prefix:
          concatLists (
            mapAttrsToList (
              name: t:
              if t == "directory" then
                go (subdir + "/${name}") "${prefix}${name}/"
              else if t == "regular" && hasSuffix ".nix" name then
                let
                  basename = removeSuffix ".nix" name;
                in
                if hasPrefix "_" basename then
                  [ ]
                else
                  [
                    {
                      relPath = "${prefix}${name}";
                      inherit basename;
                      path = subdir + "/${name}";
                    }
                  ]
              else
                [ ]
            ) (builtins.readDir subdir)
          );
      in
      go dir "";

  loadEntities =
    kind: schemaModule:
    let
      files = collectEntityFiles (root + "/${kind}");
      defaultsPath = root + "/${kind}/_defaults.nix";
      defaultsModules = optional (builtins.pathExists defaultsPath) defaultsPath;

      buildConfig =
        entityPath:
        (evalModules {
          modules = [
            argsModule
            schemaModule
          ]
          ++ defaultsModules
          ++ [ entityPath ];
        }).config;

      entries = map (f: {
        inherit (f) relPath basename;
        config = buildConfig f.path;
      }) files;

      missingId = filter (e: !(e.config ? id) || e.config.id == null) entries;
      mismatched = filter (
        e: (e.config ? id) && e.config.id != null && e.config.id != e.basename
      ) entries;
      duplicates = filterAttrs (_: es: length es > 1) (
        groupBy (e: e.config.id) (filter (e: e.config ? id && e.config.id != null) entries)
      );

      errors = concatLists [
        (map (e: "${kind} file 'inventory/${kind}/${e.relPath}' has no 'id' field") missingId)
        (map (
          e:
          "${kind} file 'inventory/${kind}/${e.relPath}' basename '${e.basename}' does not match declared id '${e.config.id}'"
        ) mismatched)
        (mapAttrsToList (
          id: es:
          "${kind} id '${id}' declared in multiple files: ${
            concatStringsSep ", " (map (e: "'inventory/${kind}/${e.relPath}'") es)
          }"
        ) duplicates)
      ];
    in
    if errors != [ ] then
      throw "inventory: ${kind} loader rejected the tree:\n  - ${concatStringsSep "\n  - " errors}"
    else
      listToAttrs (
        map (e: {
          name = e.config.id;
          value = e.config;
        }) entries
      );

  sites = loadEntities "sites" types.siteModule;
  racks = loadEntities "racks" types.rackModule;
  networks = loadEntities "networks" types.networkModule;
  deploymentRoles = loadEntities "deployment-roles" types.deploymentRoleModule;
  switches = loadEntities "switches" types.switchModule;
  topologies = loadEntities "topologies" types.topologyModule;
  links = loadEntities "links" types.linkModule;
  projects = loadEntities "projects" types.projectModule;
  users = loadEntities "users" types.userModule;
  hosts = loadEntities "hosts" types.hostModule;
  routedHosts = loadEntities "routed-hosts" types.routedHostModule;

  explicitTeams = loadEntities "teams" types.teamModule;
  unixAccessTiers = loadEntities "unix-access-tiers" types.unixAccessTierModule;
  explicitClusters = loadEntities "clusters" types.clusterModule;

  ownerUsers = unique (filter (u: u != null) (mapAttrsToList (_: h: h.ownership.owner) hosts));

  syntheticTeams = listToAttrs (
    concatMap (
      uid:
      let
        tname = "team-${uid}";
      in
      if explicitTeams ? ${tname} then
        [ ]
      else
        [
          {
            name = tname;
            value = evalRaw types.teamModule {
              id = tname;
              description = "Auto-implied single-member team for ${uid}";
              members = [
                {
                  user = uid;
                  role = "admin";
                }
              ];
              maintainers = [ uid ];
              labels = {
                synthesised = "true";
              };
            };
          }
        ]
    ) ownerUsers
  );

  teams = explicitTeams // syntheticTeams;

  hostOwnerTeam =
    h:
    if h.ownership.team != null then
      h.ownership.team
    else if h.ownership.owner != null then
      "team-${h.ownership.owner}"
    else
      null;

  hostDeploymentRoles = h: unique (sort lessThan h.deployment_roles);

  hostsByDeploymentRole = zipAttrs (
    concatMap (h: map (r: { ${r} = h.id; }) (hostDeploymentRoles h)) (attrValues hosts)
  );

  schedulerHostsOf =
    c: c.scheduler.controllers ++ concatLists (mapAttrsToList (_: p: p.nodes) c.scheduler.partitions);

  clusterHostsOf =
    c:
    unique (
      c.members.hosts
      ++ concatLists (map (r: hostsByDeploymentRole.${r} or [ ]) c.members.deployment_roles)
      ++ schedulerHostsOf c
    );

  clustersByHost =
    hostsOfCluster:
    zipAttrs (
      concatMap (cid: map (hid: { ${hid} = cid; }) hostsOfCluster.${cid}) (attrNames hostsOfCluster)
    );

  effectiveClusterHosts = mapAttrs (_: clusterHostsOf) explicitClusters;

  hostToClaimedCluster = mapAttrs (_: head) (clustersByHost effectiveClusterHosts);

  hostClusterCollisions = mapAttrsToList (
    hid: cids: "host '${hid}' is claimed by multiple clusters: ${toString cids}"
  ) (filterAttrs (_: cids: length cids > 1) (clustersByHost effectiveClusterHosts));

  unclaimedHosts = filterAttrs (hid: h: !(hostToClaimedCluster ? ${hid}) && h.tailnet_member) hosts;

  hostStateToClusterState =
    hs:
    if
      elem hs [
        "retired"
        "draining"
        "planned"
      ]
    then
      hs
    else
      "active";

  syntheticClusters = mapAttrs' (
    hid: h:
    let
      cid = "cluster-${hid}";
    in
    {
      name = cid;
      value = evalRaw types.clusterModule {
        id = cid;
        description = "Auto-implied single-user cluster for ${hid}";
        kind = "single-user";
        state = hostStateToClusterState h.state;
        ownership = {
          inherit (h.ownership) class owner team;
        };
        scheduler = {
          kind = "none";
        };
        members = {
          hosts = [ hid ];
        };
        access = {
          teams = [ ];
          users = [ ];
        };
        network = {
          intra_cluster = "mesh";
          egress = {
            clusters = [ ];
            internet = true;
          };
          ingress = {
            clusters = [ ];
            public = [ ];
          };
          tailscale_tag = "tag:${cid}";
        };
        labels = { };
        synthesised = true;
      };
    }
  ) unclaimedHosts;

  clusters = explicitClusters // syntheticClusters;

  effectiveAllClusterHosts = mapAttrs (_: clusterHostsOf) clusters;

  hostToCluster = mapAttrs (_: head) (clustersByHost effectiveAllClusterHosts);

  expandTeamGrant =
    grant:
    let
      t = teams.${grant.team} or null;
      members = if t == null then [ ] else t.members;
      unixTierFor =
        role:
        if builtins.isString grant.unix_tier then
          grant.unix_tier
        else
          grant.unix_tier.${role} or grant.unix_tier.default or (throw ''
            inventory: cluster team grant for '${grant.team}' has no Unix tier for team role '${role}' and no default
          '');
    in
    map (m: {
      inherit (m) user;
      unix_tier = unixTierFor m.role;
      via_team = grant.team;
      via_team_role = m.role;
      inherit (grant) can_submit_to;
    }) members;

  usersOnCluster =
    cid:
    let
      c = clusters.${cid};
      teamGrants = concatLists (map expandTeamGrant c.access.teams);
      userGrants = map (g: {
        inherit (g) user;
        inherit (g) unix_tier;
        via_team = null;
        via_team_role = null;
        inherit (g) can_submit_to;
      }) c.access.users;
    in
    teamGrants ++ userGrants;

  usersOnHost =
    hid:
    let
      cid = hostToCluster.${hid} or null;
    in
    if cid == null then [ ] else usersOnCluster cid;

  hostCombo =
    h:
    let
      arch = h.hardware.arch;
      rs = concatStringsSep "+" (hostDeploymentRoles h);
    in
    "${arch}:${rs}";

  hostsByCombo = mapAttrs (_: map (h: h.id)) (groupBy hostCombo (attrValues hosts));

  ownershipUserRef =
    h: field:
    let
      v = h.ownership.${field};
    in
    optional (
      v != null && !users ? ${v}
    ) "host '${h.id}' ownership.${field} references unknown user '${v}'";

  ownershipTeamRef =
    h:
    let
      v = h.ownership.team;
    in
    optional (
      v != null && !explicitTeams ? ${v}
    ) "host '${h.id}' ownership.team '${v}' is not a declared team";

  ownershipMutex =
    h:
    let
      o = h.ownership.owner != null;
      t = h.ownership.team != null;
    in
    optional (o && t)
      "host '${h.id}' ownership has both owner='${h.ownership.owner}' and team='${h.ownership.team}'; pick one"
    ++ optional (!o && !t) "host '${h.id}' ownership has neither owner nor team; pick one";

  hostOwnershipClassConsistency =
    h:
    optional (
      h.ownership.class == "personal" && h.ownership.owner == null
    ) "host '${h.id}' has ownership.class='personal' but ownership.owner is null";

  hostLocationSiteRef =
    h:
    optional (
      h.location.site != null && !(sites ? ${h.location.site})
    ) "host '${h.id}' location.site references unknown site '${h.location.site}'";

  hostLocationHostRef =
    h:
    optional (
      h.location.kind == "kvm-guest" && h.location.host != null && !(hosts ? ${h.location.host})
    ) "host '${h.id}' location.host references unknown host '${h.location.host}'";

  hostNicNetworkRefs =
    h:
    map (
      n:
      optional (
        !(networks ? ${n.network})
      ) "host '${h.id}' nic[${n.name}].network references unknown network '${n.network}'"
    ) h.nics;

  hostBmcNetworkRef =
    h:
    optional (
      h.bmc != null && !(networks ? ${h.bmc.network})
    ) "host '${h.id}' bmc.network references unknown network '${h.bmc.network}'";

  replacesRef =
    h:
    let
      v = h.replaces;
    in
    if v == null then
      [ ]
    else if !hosts ? ${v} then
      [ "host '${h.id}' replaces unknown host '${v}'" ]
    else if hosts.${v}.state != "retired" then
      [
        "host '${h.id}' replaces '${v}' but that host is in state '${hosts.${v}.state}' (must be 'retired')"
      ]
    else
      [ ];

  hostClusterPinRef =
    h:
    if h.cluster == null then
      [ ]
    else if !(clusters ? ${h.cluster}) then
      [ "host '${h.id}' pins cluster '${h.cluster}' which is not declared" ]
    else if !(elem h.id effectiveAllClusterHosts.${h.cluster}) then
      [ "host '${h.id}' pins cluster '${h.cluster}' but that cluster does not include it" ]
    else
      [ ];

  hostSshTrustRefs =
    h:
    concatLists [
      (concatLists (
        mapAttrsToList (
          target: uids:
          map (
            uid:
            optional (!(users ? ${uid})) "host '${h.id}' ssh_trust.${target} references unknown user '${uid}'"
          ) uids
        ) (h.ssh_trust or { })
      ))
      (map (
        target:
        optional (
          !(h.ssh_trust ? ${target})
        ) "host '${h.id}' ssh_trust_intent.${target} has no matching ssh_trust grant"
      ) (attrNames h.ssh_trust_intent))
    ];

  hostImpermanenceContract =
    h:
    let
      i = h.impermanence;
      supportedLayout =
        h.disko != null
        && h.disko.managed
        && elem h.disko.layout [
          "btrfs-lvm"
          "btrfs-single"
        ];
    in
    concatLists [
      (optional (
        i.enable && !supportedLayout
      ) "host '${h.id}' enables impermanence but does not use managed btrfs-lvm or btrfs-single")
      (optional (
        !i.enable && (i.persisted_paths != [ ] || i.persisted_files != [ ] || i.home_mode != "persist-all")
      ) "host '${h.id}' configures impermanence payload while impermanence.enable=false")
    ];

  hostGpuContract =
    h:
    let
      inherit (h.hardware) gpu gpu_bus_ids;
      missing = names: filter (name: gpu_bus_ids.${name} == null) names;
      required =
        {
          "amd+nvidia" = [
            "amd"
            "nvidia"
          ];
          "intel+nvidia" = [
            "intel"
            "nvidia"
          ];
        }
        .${toString gpu} or [ ];
    in
    map (name: "host '${h.id}' has hardware.gpu=\"${gpu}\" but no hardware.gpu_bus_ids.${name}") (
      missing required
    );

  hostDiskEncryptionContract =
    h:
    let
      d = h.disko;
      encrypted = d != null && d.encryption != null;
    in
    concatLists [
      (optional (
        encrypted && !d.managed
      ) "host '${h.id}' sets disko.encryption while disko.managed=false")
      (optional (
        encrypted && d.layout == "zfs-single"
      ) "host '${h.id}' sets disko.encryption on zfs-single, which needs ZFS native encryption instead")
      (optional (encrypted && h.hibernation && d.layout != "btrfs-lvm")
        "host '${h.id}' hibernates with disko.encryption, which needs the swap inside the LUKS volume of btrfs-lvm"
      )
    ];

  typedLabels = {
    hibernation = "hibernation";
    sunshine = "remote_desktop";
    fingerprint = "hardware.fingerprint_reader";
    tablet = "hardware.tablet_mode";
    gpu_amd_bus_id = "hardware.gpu_bus_ids.amd";
    gpu_intel_bus_id = "hardware.gpu_bus_ids.intel";
    gpu_nvidia_bus_id = "hardware.gpu_bus_ids.nvidia";
    nixos_hardware = "hardware.nixos_hardware";
    backlight = "hardware.backlight";
    disk_image = "disko.image";
    tailscale_auth_key = "tailnet_auth_key";
    nix_cache_public_key = "deploy.cache_public_key";
    ssh_host_ed25519 = "keys.ssh";
  };

  hostTypedLabels =
    h:
    mapAttrsToList (label: field: "host '${h.id}' sets labels.${label}; set ${field} instead") (
      intersectAttrs h.labels typedLabels
    );

  hostInstallerContract =
    h:
    let
      enabled = h.disko != null && h.disko.installer.enable;
    in
    concatLists [
      (optional (
        enabled && !h.disko.managed
      ) "host '${h.id}' enables its installer while disko.managed=false")
      (optional (
        enabled && h.hardware.os != "linux"
      ) "host '${h.id}' enables its installer but is not a Linux host")
      (optional (
        enabled && !(hasPrefix "/dev/disk/by-id/" h.disko.root_disk)
      ) "host '${h.id}' installer requires a stable /dev/disk/by-id root_disk")
    ];

  hostLocalStorageContract =
    h:
    let
      s = h.local_storage;
      disk = s.scratch.disk;
      hasDisk = disk != null;
      disks = optional hasDisk disk ++ s.scratch.extra_disks;
    in
    concatLists [
      (optional (
        hasDisk && h.hardware.os != "linux"
      ) "host '${h.id}' declares a local_storage disk but is not a Linux host")
      (optional (
        hasDisk && (h.disko == null || !h.disko.managed)
      ) "host '${h.id}' declares a local_storage disk while disko.managed=false")
      (optional (
        h.disko != null && elem h.disko.root_disk disks
      ) "host '${h.id}' uses its disko.root_disk as a local_storage disk")
      (optional (
        intersectLists disks (map (osd: osd.path) h.ceph.osd_disks) != [ ]
      ) "host '${h.id}' uses a ceph.osd_disks path as a local_storage disk")
      (optional (
        !hasDisk && s.scratch.extra_disks != [ ]
      ) "host '${h.id}' sets local_storage.scratch.extra_disks without local_storage.scratch.disk")
      (optional (
        length disks != length (unique disks)
      ) "host '${h.id}' declares a local_storage disk more than once")
      (optional (
        s.scratch.disk == null && s.persistent_tmp != [ ]
      ) "host '${h.id}' sets local_storage.persistent_tmp without local_storage.scratch.disk")
      (optional (
        length s.persistent_tmp != length (unique s.persistent_tmp)
      ) "host '${h.id}' has duplicate local_storage.persistent_tmp entries")
    ];

  hostMonitoringContract =
    h:
    concatLists [
      (optional (
        !h.monitoring.enabled && h.monitoring.always_on
      ) "host '${h.id}' sets monitoring.always_on=true while monitoring.enabled=false")
      (optional (
        h.hibernation && h.monitoring.always_on
      ) "host '${h.id}' hibernates but sets monitoring.always_on=true")
    ];

  slurmPartitionHosts = unique (
    concatLists (
      mapAttrsToList (
        _: c: concatLists (mapAttrsToList (_: partition: partition.nodes) c.scheduler.partitions)
      ) (filterAttrs (_: c: c.scheduler.kind == "slurm") explicitClusters)
    )
  );

  hostSlurmContract =
    h:
    let
      isNode = elem h.id slurmPartitionHosts;
      reserved = h.system_reserved;
      buildsMemoryMib =
        if h.nix_builds == null then
          0
        else
          h.nix_builds.memory_mib
          + (if h.nix_builds.evaluation_memory_mib == null then 0 else h.nix_builds.evaluation_memory_mib);
    in
    concatLists [
      (optional (
        !isNode
        && (h.slurm_features != [ ] || h.slurm_gres != [ ] || h.slurm_weight != 100 || reserved != null)
      ) "host '${h.id}' declares Slurm node attributes but is not in a Slurm partition")
      (optional (
        isNode && reserved == null
      ) "host '${h.id}' is a Slurm node and must declare system_reserved")
      (optional
        (isNode && reserved != null && reserved.memory_mib + buildsMemoryMib >= h.hardware.ram_mib)
        "host '${h.id}' system_reserved.memory_mib=${toString reserved.memory_mib} and the memory of nix_builds (${toString buildsMemoryMib} MiB) leave no part of hardware.ram_mib=${toString h.hardware.ram_mib} to Slurm jobs"
      )
      (optional (buildsMemoryMib >= h.hardware.ram_mib)
        "host '${h.id}' memory of nix_builds (${toString buildsMemoryMib} MiB) is not below hardware.ram_mib=${toString h.hardware.ram_mib}"
      )
    ];

  hostVirtContract =
    h:
    let
      v = h.virt;
      hostPayload = v.pool_path != null || v.bridge != null || v.images != { };
      guestPayload = v.image != null || v.cpus != null || v.ram_gb != null || v.disk_gb != null;
      parentId = h.location.host;
      parent = if parentId == null then null else (hosts.${parentId} or null);
      parentVirt = if parent == null then null else parent.virt;
      parentHasImage =
        parentVirt != null
        && parentVirt.role == "host"
        && parentVirt.enable
        && v.image != null
        && parentVirt.images ? ${v.image};
    in
    concatLists [
      (optional (
        v.role == "host" && v.enable && (v.pool_path == null || v.bridge == null)
      ) "host '${h.id}' virt.role=host with virt.enable=true requires pool_path and bridge")
      (optional (
        v.role == "host" && !v.enable && hostPayload
      ) "host '${h.id}' configures virt host payload while virt.enable=false")
      (optional (
        v.role == "host" && guestPayload
      ) "host '${h.id}' virt.role=host cannot declare guest image or resource fields")
      (optional (
        v.role == "guest"
        && (
          v.enable
          || hostPayload
          || v.image == null
          || v.cpus == null
          || v.ram_gb == null
          || v.disk_gb == null
        )
      ) "host '${h.id}' virt.role=guest requires image/cpus/ram_gb/disk_gb and forbids host payload")
      (optional (
        (h.location.kind == "kvm-guest") != (v.role == "guest")
      ) "host '${h.id}' location.kind=kvm-guest must match virt.role=guest")
      (optional (v.role == "guest" && (parentId == null || !parentHasImage))
        "host '${h.id}' virt guest requires an enabled parent virt host containing image '${toString v.image}'"
      )
      (optional (
        (v.enable || v.role == "guest") && h.hardware.arch != "x86_64-linux"
      ) "host '${h.id}' virtualization currently supports only x86_64-linux")
    ];

  hostTailnetExitNodeContract =
    h:
    optional (
      h.tailnet_exit_node && !h.tailnet_member
    ) "host '${h.id}' sets tailnet_exit_node but is not a tailnet member";

  hostTailnetPeerRelayContract =
    h:
    optional (
      h.tailnet_peer_relay != null && !h.tailnet_member
    ) "host '${h.id}' sets tailnet_peer_relay but is not a tailnet member";

  hostOciContract =
    h:
    optional (
      h.oci != null && h.location.provider != "oracle"
    ) "host '${h.id}' sets oci but location.provider is not 'oracle'";

  hostDeploymentRoleRefs =
    h:
    map (
      r: optional (!deploymentRoles ? ${r}) "host '${h.id}' references unknown deployment role '${r}'"
    ) (hostDeploymentRoles h);

  hostDeploymentRolesNonEmpty =
    h:
    optional
      (
        h.deployment_roles == [ ]
        && (elem h.hardware.os [
          "linux"
          "darwin"
        ])
      )
      "host '${h.id}' has empty deployment_roles[]; every host that builds a closure must compose at least one deployment role";

  hostTopologyRolesNonEmpty =
    h:
    optional
      (
        h.topology_roles == [ ]
        && (elem h.hardware.os [
          "linux"
          "darwin"
        ])
      )
      "host '${h.id}' has empty topology_roles[]; every host that builds a closure must declare its topology";

  hostDeploymentRoleKinds =
    h:
    let
      expected = if h.hardware.os == "darwin" then "darwin" else "nixos";
    in
    map (
      roleId:
      optional (deploymentRoles ? ${roleId} && deploymentRoles.${roleId}.kind != expected)
        "host '${h.id}' uses ${expected} but deployment role '${roleId}' has kind='${deploymentRoles.${roleId}.kind}'"
    ) (hostDeploymentRoles h);

  deployableHosts = filterAttrs (
    _: h: h.hardware.os == "linux" && h.tailnet_member && h.state == "provisioned"
  ) hosts;
  deployControllers = attrNames (filterAttrs (_: h: h.deploy.controller) hosts);
  slurmClientModules = [
    "infra:services/slurm-client"
    "infra:services/slurm"
  ];
  hostsWithSlurmClient = filter (
    hid:
    any (
      rid:
      any (module: elem module slurmClientModules) (deploymentRoles.${rid} or { modules = [ ]; }).modules
    ) (hostDeploymentRoles hosts.${hid})
  ) (attrNames hosts);

  deploySlurmContract = concatLists (
    mapAttrsToList (
      cid: c:
      let
        deployable = filter (hid: deployableHosts ? ${hid});
        waveOf = hid: hosts.${hid}.deploy.wave;
        daemons = deployable (unique (schedulerHostsOf c));
        daemonWaves = unique (map waveOf daemons);
        controllerWaves = map waveOf (deployable c.scheduler.controllers);
        submitHosts = deployable (
          filter (hid: (hostToCluster.${hid} or null) == cid && !elem hid daemons) hostsWithSlurmClient
        );
      in
      optional (length daemonWaves > 1)
        "Slurm cluster '${cid}' spreads its controllers and nodes over deploy waves ${
          concatMapStringsSep ", " toString daemonWaves
        }; they upgrade together"
      ++ concatMap (
        hid:
        optional (any (wave: waveOf hid < wave) controllerWaves)
          "host '${hid}' submits to Slurm cluster '${cid}' but is in an earlier deploy wave than its controllers"
      ) submitHosts
    ) (filterAttrs (_: c: c.scheduler.kind == "slurm") explicitClusters)
  );

  deployControllerContract =
    optional (length deployControllers > 1)
      "hosts ${concatStringsSep ", " deployControllers} all set deploy.controller; a fleet has one deploy controller"
    ++ concatMap (
      hid:
      optional (
        !deployableHosts ? ${hid}
      ) "deploy controller '${hid}' must be a provisioned Linux tailnet host"
      ++ optional (
        hosts.${hid}.deploy.cache_public_key == null
      ) "deploy controller '${hid}' must set deploy.cache_public_key"
    ) deployControllers
    ++ concatMap (
      h:
      optional (
        h.deploy.cache_public_key != null && !h.deploy.controller
      ) "host '${h.id}' sets deploy.cache_public_key but is not the deploy controller"
    ) (attrValues hosts)
    ++ concatMap (
      hid:
      let
        h = hosts.${hid};
      in
      optional (
        h.deploy.delivery == "push" && deployControllers == [ ]
      ) "host '${hid}' sets deploy.delivery = push but the fleet has no deploy controller"
      ++ optional (
        h.deploy.delivery == "push"
        && deployControllers != [ ]
        && h.hardware.arch != hosts.${head deployControllers}.hardware.arch
      ) "host '${hid}' sets deploy.delivery = push but its system differs from the deploy controller's"
      ++ optional (
        h.deploy.delivery == "push" && h.deploy.controller
      ) "deploy controller '${hid}' cannot receive its own generation by push"
    ) (attrNames deployableHosts);

  hostRoleUniqueness =
    h:
    concatLists [
      (optional (
        length h.deployment_roles != length (unique h.deployment_roles)
      ) "host '${h.id}' has duplicate deployment_roles")
      (optional (
        length h.topology_roles != length (unique h.topology_roles)
      ) "host '${h.id}' has duplicate topology_roles")
    ];

  deploymentRoleContract =
    role:
    optional (
      length role.modules != length (unique role.modules)
    ) "deployment role '${role.id}' has duplicate module references";

  unixAccessTierContract =
    tier:
    concatLists [
      (optional (
        length tier.groups != length (unique tier.groups)
      ) "Unix access tier '${tier.id}' has duplicate groups")
      (optional (
        tier.root_ssh && !tier.ssh.allowed
      ) "Unix access tier '${tier.id}' enables root_ssh while denying SSH")
    ];

  teamMemberRefs =
    t:
    map (
      m: optional (!users ? ${m.user}) "team '${t.id}' members references unknown user '${m.user}'"
    ) t.members;

  teamMaintainerRefs =
    t:
    map (
      uid: optional (!users ? ${uid}) "team '${t.id}' maintainers references unknown user '${uid}'"
    ) t.maintainers;

  clusterOwnershipRefs =
    c:
    concatLists [
      (optional (
        c.ownership.owner != null && !users ? ${c.ownership.owner}
      ) "cluster '${c.id}' ownership.owner references unknown user '${c.ownership.owner}'")
      (optional (
        c.ownership.team != null && !teams ? ${c.ownership.team}
      ) "cluster '${c.id}' ownership.team '${c.ownership.team}' is not a declared team")
      (optional (
        c.ownership.owner != null && c.ownership.team != null
      ) "cluster '${c.id}' ownership has both owner and team; pick one")
    ];

  clusterMemberRefs =
    c:
    concatLists [
      (map (
        h: optional (!hosts ? ${h}) "cluster '${c.id}' members.hosts references unknown host '${h}'"
      ) c.members.hosts)
      (map (
        r:
        optional (
          !deploymentRoles ? ${r}
        ) "cluster '${c.id}' members.deployment_roles references unknown deployment role '${r}'"
      ) c.members.deployment_roles)
    ];

  clusterSchedulerRefs =
    c:
    concatLists [
      (map (
        h: optional (!hosts ? ${h}) "cluster '${c.id}' scheduler.controllers references unknown host '${h}'"
      ) c.scheduler.controllers)
      (concatLists (
        mapAttrsToList (
          partition: p:
          map (
            h:
            optional (
              !(hosts ? ${h})
            ) "cluster '${c.id}' scheduler.partitions.${partition} references unknown host '${h}'"
          ) p.nodes
        ) c.scheduler.partitions
      ))
      (optional
        (c.scheduler.kind != "slurm" && (c.scheduler.controllers != [ ] || c.scheduler.partitions != { }))
        "cluster '${c.id}' has scheduler.kind='${c.scheduler.kind}' but declares Slurm controllers or partitions"
      )
      (optional (
        c.scheduler.kind == "slurm" && c.scheduler.controllers == [ ]
      ) "cluster '${c.id}' has scheduler.kind='slurm' but no controllers")
      (optional (
        c.scheduler.kind == "slurm" && c.scheduler.partitions == { }
      ) "cluster '${c.id}' has scheduler.kind='slurm' but no partitions")
      (optional (
        c.scheduler.kind == "slurm"
        && length (filter (p: p.default) (attrValues c.scheduler.partitions)) != 1
      ) "cluster '${c.id}' must declare exactly one default Slurm partition")
      (mapAttrsToList (
        partition: p:
        optional (p.nodes == [ ]) "cluster '${c.id}' scheduler.partitions.${partition} has no nodes"
      ) c.scheduler.partitions)
    ];

  resolveUnixTierIds = tier: if builtins.isString tier then [ tier ] else attrValues tier;
  unixTierMapKeys = [
    "admin"
    "member"
    "viewer"
    "default"
  ];

  clusterAccessRefs =
    c:
    concatLists [
      (map (
        g:
        optional (!teams ? ${g.team}) "cluster '${c.id}' access.teams references unknown team '${g.team}'"
      ) c.access.teams)
      (map (
        g:
        let
          invalidKeys = filter (key: !elem key unixTierMapKeys) (attrNames g.unix_tier);
        in
        optional (!builtins.isString g.unix_tier && invalidKeys != [ ])
          "cluster '${c.id}' access.teams[team=${g.team}].unix_tier has invalid role keys: ${concatStringsSep ", " invalidKeys}"
      ) c.access.teams)
      (map (
        g:
        optional (
          !builtins.isString g.unix_tier && g.unix_tier == { }
        ) "cluster '${c.id}' access.teams[team=${g.team}].unix_tier cannot be an empty role map"
      ) c.access.teams)
      (concatLists (
        map (
          g:
          map (
            t:
            optional (
              !unixAccessTiers ? ${t}
            ) "cluster '${c.id}' access.teams[team=${g.team}] Unix tier '${t}' is not declared"
          ) (resolveUnixTierIds g.unix_tier)
        ) c.access.teams
      ))
      (concatLists (
        map (
          g:
          map (
            cs:
            optional (
              !(clusters ? ${cs})
            ) "cluster '${c.id}' access.teams[team=${g.team}].can_submit_to references unknown cluster '${cs}'"
          ) g.can_submit_to
        ) c.access.teams
      ))
      (map (
        g:
        optional (!users ? ${g.user}) "cluster '${c.id}' access.users references unknown user '${g.user}'"
      ) c.access.users)
      (map (
        g:
        optional (
          !unixAccessTiers ? ${g.unix_tier}
        ) "cluster '${c.id}' access.users[user=${g.user}].unix_tier '${g.unix_tier}' is not declared"
      ) c.access.users)
      (concatLists (
        map (
          g:
          map (
            cs:
            optional (
              !(clusters ? ${cs})
            ) "cluster '${c.id}' access.users[user=${g.user}].can_submit_to references unknown cluster '${cs}'"
          ) g.can_submit_to
        ) c.access.users
      ))
    ];

  clusterUnixTierConflicts =
    c:
    let
      byUser = mapAttrs (_: map (grant: grant.unix_tier)) (
        groupBy (grant: grant.user) (usersOnCluster c.id)
      );
    in
    mapAttrsToList (
      uid: tiers:
      optional (length (unique tiers) > 1)
        "cluster '${c.id}' gives user '${uid}' conflicting Unix tiers: ${concatStringsSep ", " (unique tiers)}"
    ) byUser;

  clusterSingleUserRoot =
    c:
    let
      owningTeam = if c.ownership.team == null then null else teams.${c.ownership.team} or null;
      owners =
        optional (c.ownership.owner != null) c.ownership.owner
        ++ optionals (owningTeam != null) (
          map (member: member.user) (filter (member: member.role == "admin") owningTeam.members)
        );
      grantsRoot =
        grant:
        let
          account = (users.${grant.user} or { system_account = null; }).system_account;
        in
        unixAccessTiers ? ${grant.unix_tier}
        && accounts.tierGrantsRoot unixAccessTiers.${grant.unix_tier} (
          if account == null then [ ] else account.groups
        );
      nonOwners = unique (
        map (grant: grant.user) (
          filter (grant: grantsRoot grant && !elem grant.user owners) (usersOnCluster c.id)
        )
      );
    in
    optional (c.kind == "single-user" && nonOwners != [ ])
      "cluster '${c.id}' is single-user but grants root-capable Unix tiers to non-owners: ${concatStringsSep ", " nonOwners}";

  clusterNetworkRefs =
    c:
    concatLists [
      (map (
        cs:
        optional (
          !(clusters ? ${cs})
        ) "cluster '${c.id}' network.egress.clusters references unknown cluster '${cs}'"
      ) c.network.egress.clusters)
      (map (
        cs:
        optional (
          !(clusters ? ${cs})
        ) "cluster '${c.id}' network.ingress.clusters references unknown cluster '${cs}'"
      ) c.network.ingress.clusters)
      (optional (
        c.network.topology != null && !(topologies ? ${c.network.topology})
      ) "cluster '${c.id}' network.topology '${c.network.topology}' is not declared")
      (optional (
        c.network.storage.kind == "none" && c.network.storage.ports_tcp != [ ]
      ) "cluster '${c.id}' declares storage TCP ports while network.storage.kind='none'")
      (concatLists (
        mapAttrsToList (
          name: s:
          (optional
            (!any (hid: elem s.role (hostTopologyRolesOf hid)) (effectiveAllClusterHosts.${c.id} or [ ]))
            "cluster '${c.id}' network.services.${name} is served by role '${s.role}', but the cluster has no '${s.role}' node"
          )
          ++ map (
            cs:
            optional (
              !(clusters ? ${cs})
            ) "cluster '${c.id}' network.services.${name}.clients references unknown cluster '${cs}'"
          ) s.clients
        ) c.network.services
      ))
    ];

  clusterServiceCollisions =
    let
      declaring = name: filter (cid: clusters.${cid}.network.services ? ${name}) (attrNames clusters);
      names = unique (concatMap (c: attrNames c.network.services) (attrValues clusters));
    in
    concatMap (
      name:
      let
        cids = declaring name;
      in
      optional (
        length cids > 1
      ) "service '${name}' is declared by more than one cluster: ${concatStringsSep ", " cids}"
    ) names;

  clusterFsContract =
    c:
    let
      fs = c.cluster_fs;
    in
    if fs == null then
      [ ]
    else
      concatLists [
        (optional (
          fs.backend == "cephfs" && (fs.cephfs == null || fs.nfs != null)
        ) "cluster '${c.id}' cluster_fs backend=cephfs requires only the cephfs payload")
        (optional (
          fs.backend == "nfs" && (fs.nfs == null || fs.cephfs != null)
        ) "cluster '${c.id}' cluster_fs backend=nfs requires only the nfs payload")
      ];

  clusterRemoteExecutionContract =
    c:
    let
      re = c.remote_execution;
      members = effectiveAllClusterHosts.${c.id} or [ ];
      memberRef =
        field: hid:
        optional (!elem hid members)
          "cluster '${c.id}' remote_execution.${field} references '${hid}', which is not a member of the cluster";
    in
    optionals (re != null) (concatLists [
      (memberRef "scheduler" re.scheduler)
      (concatMap (memberRef "storage") re.storage)
      (optional (length re.storage > 2)
        "cluster '${c.id}' remote_execution.storage lists ${toString (length re.storage)} hosts; Buildbarn mirrors at most two"
      )
      (optional (
        length re.storage != length (unique re.storage)
      ) "cluster '${c.id}' remote_execution.storage has duplicate hosts")
      (optional (
        re.affinity.move_below >= re.affinity.move_above
      ) "cluster '${c.id}' remote_execution.affinity.move_below must be lower than move_above")
      (optional (
        !any (hid: (hosts.${hid}.remote_execution_worker or null) != null) members
      ) "cluster '${c.id}' has remote_execution but no host with remote_execution_worker")
      (map
        (
          hid:
          "cluster '${c.id}' remote_execution.action_memory_gib=${toString re.action_memory_gib} is more than hardware.ram_mib=${
            toString hosts.${hid}.hardware.ram_mib
          } of worker '${hid}'"
        )
        (
          filter (
            hid:
            (hosts.${hid}.remote_execution_worker or null) != null
            && re.action_memory_gib * 1024 > hosts.${hid}.hardware.ram_mib
          ) members
        )
      )
    ]);

  clusterNixFarmContract =
    c:
    let
      farm = c.nix_farm;
      members = effectiveAllClusterHosts.${c.id} or [ ];
      memberRef =
        field: hid:
        optional (
          !elem hid members
        ) "cluster '${c.id}' nix_farm.${field} references '${hid}', which is not a member of the cluster";
      duplicates =
        field: list:
        optional (
          length list != length (unique list)
        ) "cluster '${c.id}' nix_farm.${field} has duplicate hosts";
      known = filter (hid: hosts ? ${hid});
    in
    optionals (farm != null) (concatLists [
      (memberRef "scheduler" farm.scheduler)
      (concatMap (memberRef "builders") farm.builders)
      (concatMap (memberRef "storage") farm.storage)
      (duplicates "builders" farm.builders)
      (duplicates "storage" farm.storage)
      (optional (elem farm.scheduler farm.builders) "cluster '${c.id}' nix_farm.scheduler '${farm.scheduler}' is also a builder; the scheduler host runs no builds")
      (optional (length farm.storage == 2)
        "cluster '${c.id}' nix_farm.storage lists two hosts; the cache then takes no object while one is down. Use one host, or three and more"
      )
      (map (hid: "cluster '${c.id}' nix_farm builder '${hid}' needs nix_builds") (
        filter (hid: hosts.${hid}.nix_builds == null) (known farm.builders)
      ))
      (map
        (
          hid:
          "host '${hid}' declares nix_builds.evaluation_memory_mib, but only a nix_farm builder runs an agent"
        )
        (
          filter (
            hid: (hosts.${hid}.nix_builds.evaluation_memory_mib or null) != null && !elem hid farm.builders
          ) members
        )
      )
      (map (
        hid:
        "cluster '${c.id}' nix_farm.systems lacks hardware.arch=${hosts.${hid}.hardware.arch} of builder '${hid}'"
      ) (filter (hid: !elem hosts.${hid}.hardware.arch farm.systems) (known farm.builders)))
    ]);

  hostRemoteExecutionWorkerContract =
    h:
    let
      cid = hostToCluster.${h.id} or null;
    in
    optional (
      h.remote_execution_worker != null && (cid == null || clusters.${cid}.remote_execution == null)
    ) "host '${h.id}' sets remote_execution_worker, but its cluster has no remote_execution";

  clusterParentRef =
    c:
    optional (
      c.parent_cluster != null && !(clusters ? ${c.parent_cluster})
    ) "cluster '${c.id}' parent_cluster '${c.parent_cluster}' is not declared";

  clusterProjectRef =
    c:
    optional (
      c.project != null && !(projects ? ${c.project})
    ) "cluster '${c.id}' project '${c.project}' is not declared";

  networkEgressRefs =
    n:
    optional (
      n.egress.via != null && !hosts ? ${n.egress.via}
    ) "network '${n.id}' egress.via references unknown host '${n.egress.via}'";

  ipv4ToInt = address: foldl' (acc: octet: acc * 256 + toIntBase10 octet) 0 (splitString "." address);

  ipv4InPrefix =
    address: prefix:
    let
      parts = splitString "/" prefix;
      blockSize = foldl' (acc: _: acc * 2) 1 (range 1 (32 - toIntBase10 (elemAt parts 1)));
    in
    ipv4ToInt address / blockSize == ipv4ToInt (head parts) / blockSize;

  hasPrefixLength = prefix: prefix != null && length (splitString "/" prefix) == 2;

  networkTailnetRouterContract =
    n:
    let
      router = n.tailnet_router;
      routerCluster = hostToCluster.${router} or null;
    in
    optionals (router != null) (concatLists [
      (optional (
        !hosts ? ${router}
      ) "network '${n.id}' tailnet_router references unknown host '${router}'")
      (optional (
        hosts ? ${router} && (!hosts.${router}.tailnet_member || routerCluster == null)
      ) "network '${n.id}' tailnet_router '${router}' is not a tailnet member")
      (optional (
        routerCluster != null && clusters.${routerCluster}.state == "retired"
      ) "network '${n.id}' tailnet_router '${router}' belongs to retired cluster '${routerCluster}'")
      (optional (routerCluster != null && effectiveAllClusterHosts.${routerCluster} != [ router ])
        "network '${n.id}' tailnet_router '${router}' shares cluster '${routerCluster}' with other hosts; every node with the cluster tag could serve its routes"
      )
      (optional (
        !hasPrefixLength n.prefix_v4
      ) "network '${n.id}' sets tailnet_router but prefix_v4 has no prefix length")
    ]);

  routedHostContract =
    rh:
    let
      network = networks.${rh.network} or null;
      userIds = map (g: g.user) rh.access.users;
      teamIds = map (g: g.team) rh.access.teams;
    in
    concatLists [
      (optional (
        network == null
      ) "routed host '${rh.id}' network references unknown network '${rh.network}'")
      (optional (
        network != null && network.tailnet_router == null
      ) "routed host '${rh.id}' network '${rh.network}' has no tailnet_router")
      (optional (
        network != null && hasPrefixLength network.prefix_v4 && !ipv4InPrefix rh.ipv4 network.prefix_v4
      ) "routed host '${rh.id}' ipv4 '${rh.ipv4}' is outside network '${rh.network}'")
      (optional (
        network != null && rh.ipv4 == network.gateway_v4
      ) "routed host '${rh.id}' ipv4 '${rh.ipv4}' is the gateway of network '${rh.network}'")
      (optional (hosts ? ${rh.id}) "routed host '${rh.id}' has the id of a host")
      (concatMap (
        uid:
        optional (!users ? ${uid}) "routed host '${rh.id}' access.users references unknown user '${uid}'"
      ) userIds)
      (concatMap (
        tid:
        optional (!teams ? ${tid}) "routed host '${rh.id}' access.teams references unknown team '${tid}'"
      ) teamIds)
      (optional (
        length userIds != length (unique userIds)
      ) "routed host '${rh.id}' grants a user more than once")
      (optional (
        length teamIds != length (unique teamIds)
      ) "routed host '${rh.id}' grants a team more than once")
      (optional (any (g: g.ports == [ ]) (
        rh.access.users ++ rh.access.teams
      )) "routed host '${rh.id}' has an access grant without ports")
    ];

  routedHostCollisions = mapAttrsToList (
    ipv4: rhs: "routed hosts ${concatMapStringsSep ", " (rh: "'${rh.id}'") rhs} share ipv4 '${ipv4}'"
  ) (filterAttrs (_: rhs: length rhs > 1) (groupBy (rh: rh.ipv4) (attrValues routedHosts)));

  isActiveUserId = uid: users ? ${uid} && !users.${uid}.archived;

  subnetRouteOf =
    rh:
    let
      userGrants = filter (g: isActiveUserId g.user) rh.access.users;
      teamGrants = filter (g: any (m: isActiveUserId m.user) teams.${g.team}.members) rh.access.teams;
    in
    {
      inherit (rh) id ipv4 network;
      prefix = "${rh.ipv4}/32";
      router = networks.${rh.network}.tailnet_router;
      users = userGrants;
      teams = teamGrants;
      ports = sort lessThan (unique (concatMap (g: g.ports) (userGrants ++ teamGrants)));
    };

  topologyMemberRefs =
    t:
    concatLists [
      (map (
        s: optional (!switches ? ${s}) "topology '${t.id}' spines references unknown switch '${s}'"
      ) t.spines)
      (map (
        s: optional (!switches ? ${s}) "topology '${t.id}' leaves references unknown switch '${s}'"
      ) t.leaves)
      (map (
        s: optional (!switches ? ${s}) "topology '${t.id}' edge references unknown switch '${s}'"
      ) t.edge)
    ];

  switchOwnershipRefs =
    s:
    concatLists [
      (optional (
        s.ownership.owner != null && !(users ? ${s.ownership.owner})
      ) "switch '${s.id}' ownership.owner references unknown user '${s.ownership.owner}'")
      (optional (
        s.ownership.team != null && !(explicitTeams ? ${s.ownership.team})
      ) "switch '${s.id}' ownership.team '${s.ownership.team}' is not a declared team")
      (optional (
        s.ownership.owner != null && s.ownership.team != null
      ) "switch '${s.id}' ownership has both owner and team; pick one")
      (optional (
        s.ownership.owner == null && s.ownership.team == null
      ) "switch '${s.id}' ownership has neither owner nor team; pick one")
      (optional (
        s.ownership.class == "personal" && s.ownership.owner == null
      ) "switch '${s.id}' has ownership.class='personal' but ownership.owner is null")
    ];

  switchLocationRefs =
    s:
    concatLists [
      (optional (
        s.location.kind == "switch-rack" && s.location.rack != null && !(racks ? ${s.location.rack})
      ) "switch '${s.id}' location.rack references unknown rack '${s.location.rack}'")
      (optional (
        s.location.site != null && !(sites ? ${s.location.site})
      ) "switch '${s.id}' location.site references unknown site '${s.location.site}'")
    ];

  switchMgmtNetworkRef =
    s:
    optional (
      s.mgmt_network != null && !(networks ? ${s.mgmt_network})
    ) "switch '${s.id}' mgmt_network references unknown network '${s.mgmt_network}'";

  switchPortPeerRefs =
    s:
    let
      portsWithPeer = filter (p: p.peer != null) (attrValues s.ports);
      isInternal = peer: hosts ? ${peer} || switches ? ${peer};
      isLikelyExternal = peer: hasPrefix "ext-" peer || builtins.match ".*[.].*" peer != null;
    in
    map (
      p:
      optional (!isInternal p.peer && !(isLikelyExternal p.peer))
        "switch '${s.id}' port[${p.name}].peer '${p.peer}' is not a known host or switch (prefix with 'ext-' if external)"
    ) portsWithPeer;

  linkEndpointRefs =
    l:
    let
      checkEnd =
        side: node:
        optional (
          !(hosts ? ${node}) && !(switches ? ${node})
        ) "link '${l.id}' ${side}.node '${node}' is not a known host or switch";
    in
    concatLists [
      (checkEnd "a" l.a.node)
      (checkEnd "b" l.b.node)
    ];

  clusterOwnershipRequired =
    c:
    optional (
      c.ownership.owner == null && c.ownership.team == null
    ) "cluster '${c.id}' ownership has neither owner nor team; pick one";

  projectRefs =
    p:
    concatLists [
      (optional (
        p.sponsor != null && !users ? ${p.sponsor}
      ) "project '${p.id}' sponsor '${p.sponsor}' is not a declared user")
      (map (
        tid: optional (!teams ? ${tid}) "project '${p.id}' teams references unknown team '${tid}'"
      ) p.teams)
      (map (
        uid: optional (!users ? ${uid}) "project '${p.id}' notify references unknown user '${uid}'"
      ) p.notify)
    ];

  studentExpiresAsserts = mapAttrsToList (
    uid: u:
    optional (
      u.cohort == "student" && u.expires == null
    ) "user '${uid}' has cohort='student' but no expires date set"
  ) users;

  adminScopeAsserts = mapAttrsToList (
    uid: user:
    optional (
      length user.admin_scopes != length (unique user.admin_scopes)
    ) "user '${uid}' has duplicate admin_scopes"
  ) users;

  badRefs = flatten [
    (mapAttrsToList (
      n: r: optional (!sites ? ${r.site}) "rack '${n}' references unknown site '${r.site}'"
    ) racks)
    (mapAttrsToList (_: hostDeploymentRoleRefs) hosts)
    (mapAttrsToList (_: hostDeploymentRolesNonEmpty) hosts)
    (mapAttrsToList (_: hostTopologyRolesNonEmpty) hosts)
    (mapAttrsToList (_: hostDeploymentRoleKinds) hosts)
    (mapAttrsToList (_: hostRoleUniqueness) hosts)
    (mapAttrsToList (_: deploymentRoleContract) deploymentRoles)
    (mapAttrsToList (_: unixAccessTierContract) unixAccessTiers)
    (mapAttrsToList (
      n: h:
      optional (
        h.location.kind == "rack" && h.location.rack != null && !racks ? ${h.location.rack}
      ) "host '${n}' references unknown rack '${h.location.rack}'"
    ) hosts)
    (mapAttrsToList (_: h: ownershipUserRef h "owner") hosts)
    (mapAttrsToList (_: h: ownershipUserRef h "operator") hosts)
    (mapAttrsToList (_: h: ownershipUserRef h "custodian") hosts)
    (mapAttrsToList (_: ownershipTeamRef) hosts)
    (mapAttrsToList (_: ownershipMutex) hosts)
    (mapAttrsToList (_: hostOwnershipClassConsistency) hosts)
    (mapAttrsToList (_: hostLocationSiteRef) hosts)
    (mapAttrsToList (_: hostLocationHostRef) hosts)
    (mapAttrsToList (_: hostNicNetworkRefs) hosts)
    (mapAttrsToList (_: hostBmcNetworkRef) hosts)
    (mapAttrsToList (_: replacesRef) hosts)
    (mapAttrsToList (_: hostClusterPinRef) hosts)
    (mapAttrsToList (_: hostSshTrustRefs) hosts)
    (mapAttrsToList (_: hostImpermanenceContract) hosts)
    (mapAttrsToList (_: hostGpuContract) hosts)
    (mapAttrsToList (_: hostDiskEncryptionContract) hosts)
    (mapAttrsToList (_: hostInstallerContract) hosts)
    (mapAttrsToList (_: hostTypedLabels) hosts)
    (mapAttrsToList (_: hostLocalStorageContract) hosts)
    (mapAttrsToList (_: hostMonitoringContract) hosts)
    (mapAttrsToList (_: hostSlurmContract) hosts)
    (mapAttrsToList (_: hostRemoteExecutionWorkerContract) hosts)
    (mapAttrsToList (_: hostVirtContract) hosts)
    (mapAttrsToList (_: hostTailnetExitNodeContract) hosts)
    (mapAttrsToList (_: hostTailnetPeerRelayContract) hosts)
    (mapAttrsToList (_: hostOciContract) hosts)
    (mapAttrsToList (_: teamMemberRefs) explicitTeams)
    (mapAttrsToList (_: teamMaintainerRefs) explicitTeams)
    (mapAttrsToList (_: clusterOwnershipRefs) explicitClusters)
    (mapAttrsToList (_: clusterOwnershipRequired) explicitClusters)
    (mapAttrsToList (_: clusterMemberRefs) explicitClusters)
    (mapAttrsToList (_: clusterSchedulerRefs) explicitClusters)
    (mapAttrsToList (_: clusterAccessRefs) explicitClusters)
    (mapAttrsToList (_: clusterUnixTierConflicts) explicitClusters)
    (mapAttrsToList (_: clusterSingleUserRoot) explicitClusters)
    (mapAttrsToList (_: clusterNetworkRefs) explicitClusters)
    (mapAttrsToList (_: clusterFsContract) explicitClusters)
    (mapAttrsToList (_: clusterRemoteExecutionContract) explicitClusters)
    (mapAttrsToList (_: clusterNixFarmContract) explicitClusters)
    (mapAttrsToList (_: clusterParentRef) explicitClusters)
    (mapAttrsToList (_: clusterProjectRef) explicitClusters)
    (mapAttrsToList (_: networkEgressRefs) networks)
    (mapAttrsToList (_: networkTailnetRouterContract) networks)
    (mapAttrsToList (_: routedHostContract) routedHosts)
    (mapAttrsToList (_: topologyMemberRefs) topologies)
    (mapAttrsToList (_: switchOwnershipRefs) switches)
    (mapAttrsToList (_: switchLocationRefs) switches)
    (mapAttrsToList (_: switchMgmtNetworkRef) switches)
    (mapAttrsToList (_: switchPortPeerRefs) switches)
    (mapAttrsToList (_: linkEndpointRefs) links)
    (mapAttrsToList (_: projectRefs) projects)
    studentExpiresAsserts
    adminScopeAsserts
    hostClusterCollisions
    clusterServiceCollisions
    routedHostCollisions
    deployControllerContract
    deploySlurmContract
  ];

  result = {
    inherit
      sites
      racks
      networks
      deploymentRoles
      users
      hosts
      routedHosts
      hostsByDeploymentRole
      unixAccessTiers
      switches
      topologies
      links
      projects
      ;

    inherit teams;
    inherit clusters;

    inherit hostToCluster hostsByCombo;
    hostsByCluster = effectiveAllClusterHosts;
    hostOwnerTeam = mapAttrs (_: hostOwnerTeam) hosts;
    hostDeploymentRoles = mapAttrs (_: hostDeploymentRoles) hosts;
    usersOnHost = mapAttrs (hid: _: usersOnHost hid) hosts;
    usersOnCluster = mapAttrs (cid: _: usersOnCluster cid) clusters;
    activeDeploymentRoles = attrNames hostsByDeploymentRole;
    deployableHosts = attrNames deployableHosts;
    tailnetExitNodes = attrNames (
      filterAttrs (_: h: h.tailnet_exit_node && h.state != "retired") hosts
    );
    tailnetPeerRelays = attrNames (
      filterAttrs (_: h: h.tailnet_peer_relay != null && h.state != "retired") hosts
    );
    deployController = if deployControllers == [ ] then null else head deployControllers;

    hostTopologyRoles = mapAttrs (hid: _: hostTopologyRolesOf hid) hosts;

    loginNodesOfCluster = nodesOfClusterWithRole "login";
    computeNodesOfCluster = nodesOfClusterWithRole "compute";
    storageNodesOfCluster = nodesOfClusterWithRole "storage";
    controllerNodesOfCluster = nodesOfClusterWithRole "controller";

    services = listToAttrs (
      concatMap (
        cid:
        mapAttrsToList (name: s: {
          inherit name;
          value = {
            inherit (s)
              port
              role
              clients
              firewall
              ;
            cluster = cid;
            hosts = (nodesOfClusterWithRole s.role).${cid};
          };
        }) clusters.${cid}.network.services
      ) (filter (cid: clusters.${cid}.state != "retired") (attrNames clusters))
    );

    subnetRoutes = groupBy (route: route.router) (
      filter (route: route.ports != [ ]) (map subnetRouteOf (attrValues routedHosts))
    );

    machineAge = mapAttrs (
      hid: h:
      let
        cid = hostToCluster.${hid} or null;
        clusterKeys = if cid == null then [ ] else (clusters.${cid}.keys.age or [ ]);
      in
      unique (clusterKeys ++ h.keys.age)
    ) hosts;

    slurmClusters = filterAttrs (_: c: c.scheduler.kind == "slurm") clusters;

    inherit hostsWithSlurmClient;
  };

  hostTopologyRolesOf = hid: sort lessThan (unique hosts.${hid}.topology_roles);

  nodesOfClusterWithRole =
    role: mapAttrs (_: filter (hid: elem role (hostTopologyRolesOf hid))) effectiveAllClusterHosts;
in
if badRefs != [ ] then
  throw "inventory cross-references broken:\n  ${concatStringsSep "\n  " badRefs}"
else
  result
