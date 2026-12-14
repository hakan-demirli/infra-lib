{ pkgs, self }:
let
  testlib = import ./lib.nix { inherit pkgs; };
  inventory = {
    hosts = { };
    deploymentRoles = { };
    networks = { };
    activeDeploymentRoles = [ ];
    teams = { };
    clusters.personal = {
      state = "active";
      network = {
        tailscale_tag = "tag:cluster-personal";
        intra_cluster = "mesh";
        storage.ports_tcp = [ ];
        egress.clusters = [ ];
      };
      access = {
        teams = [ ];
        users = [ ];
      };
    };
    machineAge = { };
    deployController = null;
    deployableHosts = [ ];
    loginNodesOfCluster.personal = [ ];
    computeNodesOfCluster.personal = [ ];
    storageNodesOfCluster.personal = [ ];
    controllerNodesOfCluster.personal = [ ];
    users = {
      owner = {
        admin_scopes = [ "tailnet" ];
        archived = false;
        headscale_user = "owner";
        keys.age = [ ];
      };
      revoked = {
        admin_scopes = [ "tailnet" ];
        archived = true;
        headscale_user = "revoked";
        keys.age = [ ];
      };
    };
  };
  codegen = self.lib.mkCodegen {
    inherit inventory;
    inherit (pkgs) lib;
  };
  aclFile = "${codegen.headscaleAcl { inherit pkgs; }}/policy.hujson";
  adminInventory = inventory // {
    hosts = {
      admin-client = {
        state = "provisioned";
        topology_roles = [ "admin-client" ];
        monitoring = {
          enabled = true;
          exporters = [
            "node"
            "smartctl"
          ];
        };
      };
      controller = {
        state = "provisioned";
        topology_roles = [ "controller" ];
      };
      compute = {
        state = "provisioned";
        topology_roles = [ "compute" ];
      };
    };
    clusters.personal = inventory.clusters.personal // {
      scheduler.kind = "slurm";
    };
    hostToCluster = {
      admin-client = "personal";
      controller = "personal";
      compute = "personal";
    };
    hostsWithSlurmClient = [
      "admin-client"
      "controller"
      "compute"
    ];
    controllerNodesOfCluster.personal = [ "controller" ];
    computeNodesOfCluster.personal = [ "compute" ];
    services.notify = {
      port = 8111;
      role = "controller";
      clients = [ ];
      cluster = "personal";
      hosts = [ "controller" ];
    };
    deployController = "admin-client";
    deployableHosts = [ "admin-client" ];
    tailnetExitNodes = [ "controller" ];
    tailnetPeerRelays = [ "controller" ];
  };
  adminCodegen = self.lib.mkCodegen {
    inventory = adminInventory;
    inherit (pkgs) lib;
  };
  adminAclFile = "${adminCodegen.headscaleAcl { inherit pkgs; }}/policy.hujson";
in
pkgs.testers.runNixOSTest {
  name = "headscale-codegen";

  nodes.headscale = testlib.mkHeadscaleNode { inherit aclFile; };

  testScript = ''
    start_all()
    ${testlib.snippets.bootHeadscale}

    import json

    def load_policy(path):
        raw = headscale.succeed(f"cat {path}")
        return json.loads("\n".join(
            line for line in raw.splitlines() if not line.startswith("//")
        ))

    policy = load_policy("${aclFile}")
    assert policy["groups"]["group:admin"] == ["owner@"], policy
    assert "revoked@" not in str(policy), policy
    assert any(
        "group:admin" in rule["src"] and "tag:cluster-personal:*" in rule["dst"]
        for rule in policy["acls"]
    ), policy

    headscale.succeed("headscale users create owner")
    headscale.succeed("headscale policy check --file ${aclFile}")

    admin_policy = load_policy("${adminAclFile}")
    assert admin_policy["tagOwners"]["tag:fleet-admin-client"] == ["group:admin"], admin_policy
    assert not any("group:admin" in rule["src"] for rule in admin_policy["acls"]), admin_policy
    assert any(
        "tag:fleet-admin-client" in rule["src"]
        and "tag:cluster-personal:*" in rule["dst"]
        and "tag:bootstrap:*" in rule["dst"]
        for rule in admin_policy["acls"]
    ), admin_policy
    assert "autoApprovers" not in policy, policy
    assert "tag:exit-node" not in policy["tagOwners"], policy
    assert not any("autogroup:internet:*" in rule["dst"] for rule in policy["acls"]), policy
    assert admin_policy["autoApprovers"] == {"exitNode": ["tag:exit-node"]}, admin_policy
    assert admin_policy["tagOwners"]["tag:exit-node"] == ["group:admin"], admin_policy
    assert "tag:peer-relay" not in policy["tagOwners"], policy
    assert not any("tailscale.com/cap/relay" in grant["app"] for grant in policy["grants"]), policy
    assert admin_policy["tagOwners"]["tag:peer-relay"] == ["group:admin"], admin_policy
    assert {"src": ["tag:cluster-personal"], "dst": ["tag:peer-relay"], "app": {
        "tailscale.com/cap/relay": [],
    }} in admin_policy["grants"], admin_policy
    assert {"action": "accept", "src": ["tag:fleet-admin-client"], "dst": [
        "autogroup:internet:*",
    ]} in admin_policy["acls"], admin_policy
    assert admin_policy["tagOwners"]["tag:metrics"] == ["group:admin"], admin_policy
    assert any(
        "tag:cluster-personal-controller" in rule["src"]
        and sorted(rule["dst"]) == [
            "tag:metrics:9100",
            "tag:metrics:9633",
        ]
        for rule in admin_policy["acls"]
    ), admin_policy
    assert "tag:fleet-deploy-controller" not in policy["tagOwners"], policy
    assert admin_policy["tagOwners"]["tag:fleet-deploy-controller"] == ["group:admin"], admin_policy
    assert {"action": "accept", "src": ["tag:metrics"], "dst": [
        "tag:fleet-deploy-controller:5102",
    ]} in admin_policy["acls"], admin_policy
    assert {"action": "accept", "src": ["tag:nix-binary-cache"], "dst": [
        "tag:fleet-deploy-controller:5101",
    ]} in admin_policy["acls"], admin_policy
    assert {"action": "accept", "src": ["tag:fleet-deploy-controller"], "dst": [
        "tag:cluster-personal-controller:8428",
    ]} in admin_policy["acls"], admin_policy
    assert {"action": "accept", "src": ["tag:cluster-personal"], "dst": [
        "tag:cluster-personal-controller:6817",
    ]} in admin_policy["acls"], admin_policy
    assert {"action": "accept", "src": ["tag:cluster-personal"], "dst": [
        "tag:cluster-personal-controller:6819",
    ]} in admin_policy["acls"], admin_policy
    assert {"action": "accept", "src": ["tag:cluster-personal"], "dst": [
        "tag:cluster-personal-compute:6818",
    ]} in admin_policy["acls"], admin_policy
    assert {"action": "accept", "src": ["tag:cluster-personal"], "dst": [
        "tag:cluster-personal-controller:8111",
    ]} in admin_policy["acls"], admin_policy
    assert not any(
        dst.endswith(":8111")
        for rule in policy["acls"]
        for dst in rule["dst"]
    ), policy
    assert {"action": "accept", "src": [
        "tag:cluster-personal-controller",
        "tag:cluster-personal-compute",
    ], "dst": [
        "tag:cluster-personal:60001-63000",
        "tag:fleet-admin-client:60001-63000",
    ]} in admin_policy["acls"], admin_policy
    assert not any(
        dst.endswith((":6817", ":6818", ":6819", ":60001-63000"))
        for rule in policy["acls"]
        for dst in rule["dst"]
    ), policy
    headscale.succeed("headscale policy check --file ${adminAclFile}")

    print("GENERATED HEADSCALE POLICY VERIFIED")
  '';
}
