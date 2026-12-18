{
  pkgs,
  self,
  ...
}:
let
  inherit (pkgs) lib;

  bucketsRoot = pkgs.runCommand "test-buckets" { } ''
    mkdir -p $out/secrets/deployment-roles
    echo 'munge_key: "FAKE ENCRYPTED PAYLOAD"' > $out/secrets/deployment-roles/with-bucket.yml
  '';

  optionStubs = {
    options.sops.secrets = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
      default = { };
    };
    options.assertions = lib.mkOption {
      type = lib.types.listOf (lib.types.attrsOf lib.types.anything);
      default = [ ];
    };
  };

  mkDeploymentRoleSecretsConfig =
    {
      host,
      cluster,
      selfPath,
    }:
    (lib.evalModules {
      modules = [
        {
          _module.args = {
            inherit host cluster;
            self = selfPath;
          };
        }
        optionStubs
        (self + "/modules/common/deployment-role-secrets.nix")
      ];
    }).config;

  scn1Host = {
    id = "host-1";
    deployment_roles = [ "with-bucket" ];
  };
  scn1Cluster = {
    deploymentRoles."with-bucket" = {
      secret_paths.munge-key = {
        source_key = "munge_key";
        path = "/etc/munge/munge.key";
        owner = "munge";
        group = "munge";
        mode = "0400";
      };
    };
  };
  scn1Result = mkDeploymentRoleSecretsConfig {
    host = scn1Host;
    cluster = scn1Cluster;
    selfPath = bucketsRoot;
  };

  scn2Host = {
    id = "host-2";
    deployment_roles = [ "with-secrets-no-bucket" ];
  };
  scn2Cluster = {
    deploymentRoles."with-secrets-no-bucket" = {
      secret_paths.something = {
        source_key = "k";
        path = "/etc/something";
        owner = "root";
        group = "root";
        mode = "0400";
      };
    };
  };
  scn2Result = mkDeploymentRoleSecretsConfig {
    host = scn2Host;
    cluster = scn2Cluster;
    selfPath = bucketsRoot;
  };

  scn3Host = {
    id = "host-3";
    deployment_roles = [ "no-secrets" ];
  };
  scn3Cluster = {
    deploymentRoles."no-secrets" = {
    };
  };
  scn3Result = mkDeploymentRoleSecretsConfig {
    host = scn3Host;
    cluster = scn3Cluster;
    selfPath = bucketsRoot;
  };

  collisionRoot = pkgs.runCommand "collision-buckets" { } ''
    mkdir -p $out/secrets/deployment-roles
    echo 'k: "x"' > $out/secrets/deployment-roles/role-a.yml
    echo 'k: "y"' > $out/secrets/deployment-roles/role-b.yml
  '';

  scn4Host = {
    id = "host-4";
    deployment_roles = [
      "role-a"
      "role-b"
    ];
  };
  scn4Cluster = {
    deploymentRoles = {
      role-a.secret_paths.dup = {
        source_key = "k";
        path = "/etc/dup-a";
        owner = "root";
        group = "root";
        mode = "0400";
      };
      role-b.secret_paths.dup = {
        source_key = "k";
        path = "/etc/dup-b";
        owner = "root";
        group = "root";
        mode = "0400";
      };
    };
  };
  scn4Try =
    let
      cfg = mkDeploymentRoleSecretsConfig {
        host = scn4Host;
        cluster = scn4Cluster;
        selfPath = collisionRoot;
      };
    in
    builtins.tryEval (builtins.deepSeq cfg.assertions cfg.assertions);

  clusterBucketsRoot = pkgs.runCommand "test-cluster-buckets" { } ''
    mkdir -p $out/secrets/clusters
    echo 'munge_key: "FAKE CLUSTER PAYLOAD"' > $out/secrets/clusters/lab-fpga.yml
  '';

  scn5Host = {
    id = "h5";
    deployment_roles = [ "noop" ];
  };
  scn5Cluster = {
    deploymentRoles."noop" = { };
    clusters."lab-fpga" = {
      secret_paths.munge-key = {
        source_key = "munge_key";
        path = "/etc/munge/munge.key";
        owner = "munge";
        group = "munge";
        mode = "0400";
      };
    };
    hostToCluster.h5 = "lab-fpga";
  };
  scn5Result = mkDeploymentRoleSecretsConfig {
    host = scn5Host;
    cluster = scn5Cluster;
    selfPath = clusterBucketsRoot;
  };

  clusterRoleCollideRoot = pkgs.runCommand "test-cluster-role-collide" { } ''
    mkdir -p $out/secrets/deployment-roles $out/secrets/clusters
    echo 'k: "x"' > $out/secrets/deployment-roles/some-role.yml
    echo 'k: "y"' > $out/secrets/clusters/some-cluster.yml
  '';

  scn6Host = {
    id = "h6";
    deployment_roles = [ "some-role" ];
  };
  scn6Cluster = {
    deploymentRoles."some-role".secret_paths.dup = {
      source_key = "k";
      path = "/etc/role-dup";
      owner = "root";
      group = "root";
      mode = "0400";
    };
    clusters."some-cluster".secret_paths.dup = {
      source_key = "k";
      path = "/etc/cluster-dup";
      owner = "root";
      group = "root";
      mode = "0400";
    };
    hostToCluster.h6 = "some-cluster";
  };
  scn6Try =
    let
      cfg = mkDeploymentRoleSecretsConfig {
        host = scn6Host;
        cluster = scn6Cluster;
        selfPath = clusterRoleCollideRoot;
      };
    in
    builtins.tryEval (builtins.deepSeq cfg.assertions cfg.assertions);

  scn1Json = builtins.toJSON scn1Result.sops.secrets;
  scn2Try = builtins.tryEval (builtins.deepSeq scn2Result.sops.secrets scn2Result.sops.secrets);
  scn2Threw = toString (!scn2Try.success);
  scn3Json = builtins.toJSON scn3Result.sops.secrets;

  recordAsserts =
    tryResult:
    if !tryResult.success then
      [
        {
          assertion = false;
          message = "tryEval threw on collision (acceptable)";
        }
      ]
    else
      tryResult.value;
  scn4Json = builtins.toJSON (recordAsserts scn4Try);
  scn5Json = builtins.toJSON scn5Result.sops.secrets;
  scn6Json = builtins.toJSON (recordAsserts scn6Try);

in
pkgs.runCommand "deployment-role-secrets"
  {
    inherit
      scn1Json
      scn2Threw
      scn3Json
      scn4Json
      scn5Json
      scn6Json
      ;
    bucketsRoot = "${bucketsRoot}";
    clusterBucketsRoot = "${clusterBucketsRoot}";
  }
  ''
    set -euo pipefail
    fail() { echo "FAIL: $*" >&2; exit 1; }
    pass() { echo "PASS: $*"; }

    echo "scn1: $scn1Json"

    echo "$scn1Json" | grep -q '"munge-key"' \
      || fail "scn1: sops.secrets.munge-key entry missing"
    echo "$scn1Json" | grep -q '"path":"/etc/munge/munge.key"' \
      || fail "scn1: path field not wired"
    echo "$scn1Json" | grep -q '"owner":"munge"' \
      || fail "scn1: owner field not wired"
    echo "$scn1Json" | grep -q '"group":"munge"' \
      || fail "scn1: group field not wired"
    echo "$scn1Json" | grep -q '"mode":"0400"' \
      || fail "scn1: mode field not wired"
    echo "$scn1Json" | grep -q '"key":"munge_key"' \
      || fail "scn1: source_key not mapped to .key"
    scn1SopsFile=$(echo "$scn1Json" | grep -o '"sopsFile":"[^"]*"' | cut -d '"' -f 4)
    [[ $(dirname "$scn1SopsFile") == "$NIX_STORE" && $scn1SopsFile == *-with-bucket.yml ]] \
      || fail "scn1: sopsFile is not a store copy of the bucket alone (got: $scn1SopsFile)"
    cmp -s "$scn1SopsFile" "$bucketsRoot/secrets/deployment-roles/with-bucket.yml" \
      || fail "scn1: sopsFile content differs from the bucket fixture"
    pass "scn1: deployment role with secret_paths + bucket -> entry materialised, all fields correct"

    echo "scn2: threw=$scn2Threw"
    [ "$scn2Threw" = "1" ] \
      || fail "scn2: deployment role with secret_paths but no bucket should throw (loud failure); did not throw"
    pass "scn2: deployment role with secret_paths but missing bucket -> hard-fails at eval"

    echo "scn3: $scn3Json"
    [ "$scn3Json" = "{}" ] \
      || fail "scn3: deployment role without secret_paths should emit no entries; got: $scn3Json"
    pass "scn3: deployment role without secret_paths -> empty sops.secrets"

    echo "scn4: $scn4Json"
    echo "$scn4Json" | grep -q '"assertion":false' \
      || fail "scn4: expected a failing assertion for the duplicate-name collision"
    echo "$scn4Json" | grep -qE 'deployment-role:role-a.*deployment-role:role-b|deployment-role:role-b.*deployment-role:role-a' \
      || fail "scn4: collision message should mention both role-a and role-b with deployment-role: prefix; got: $scn4Json"
    pass "scn4: name collision across deployment roles fires a failing assertion"

    echo "scn5: $scn5Json"
    echo "$scn5Json" | grep -q '"munge-key"' \
      || fail "scn5: cluster.secret_paths.munge-key not materialised"
    echo "$scn5Json" | grep -q '"path":"/etc/munge/munge.key"' \
      || fail "scn5: cluster munge-key path not wired"
    scn5SopsFile=$(echo "$scn5Json" | grep -o '"sopsFile":"[^"]*"' | cut -d '"' -f 4)
    [[ $(dirname "$scn5SopsFile") == "$NIX_STORE" && $scn5SopsFile == *-lab-fpga.yml ]] \
      || fail "scn5: cluster sopsFile is not a store copy of the bucket alone (got: $scn5SopsFile)"
    cmp -s "$scn5SopsFile" "$clusterBucketsRoot/secrets/clusters/lab-fpga.yml" \
      || fail "scn5: cluster sopsFile content differs from secrets/clusters/<cid>.yml"
    pass "scn5: cluster.secret_paths -> entry from secrets/clusters/<cid>.yml"

    echo "scn6: $scn6Json"
    echo "$scn6Json" | grep -q '"assertion":false' \
      || fail "scn6: expected a failing assertion for the deployment-role-vs-cluster name collision"
    echo "$scn6Json" | grep -qE 'deployment-role:some-role.*cluster:some-cluster|cluster:some-cluster.*deployment-role:some-role' \
      || fail "scn6: collision message should mention BOTH deployment-role:some-role AND cluster:some-cluster; got: $scn6Json"
    pass "scn6: deployment-role-vs-cluster name collision fires a failing assertion naming both kinds"

    echo "" > $out
    echo "all deployment-role-secrets assertions passed" >> $out
  ''
