{ pkgs, inputs }:
let
  inherit (pkgs) lib;

  vmImpermanence = import ./lib/vm-impermanence.nix { inherit inputs; };
  updateNextPullRequest = import ../../../lib/update-next-pull-request.nix { inherit pkgs; };

  adminUser = "forge-admin";
  adminPassword = "correct-horse-battery-staple";
  passwordFile = "/var/lib/forgejo-test/admin-password";

  sopsOptionStubs = {
    options.sops.secrets = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
      default = { };
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "forge-flow-queue";

  nodes.forge = {
    imports = [
      vmImpermanence
      sopsOptionStubs
      ../../../services/forgejo.nix
    ];

    _module.args.host = {
      id = "forge";
      impermanence.enable = true;
    };

    services.cluster-forgejo = {
      domain = "forge";
      admin = {
        username = adminUser;
        email = "${adminUser}@example.com";
        password = {
          source = "host-local";
          hostLocalPath = passwordFile;
        };
      };
    };

    systemd.services.forgejo-test-password = {
      description = "Seed the Forgejo administrator password for THIS TEST ONLY";
      wantedBy = [ "multi-user.target" ];
      before = [ "forgejo-admin.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        install -d -m 0700 ${builtins.dirOf passwordFile}
        printf '%s' ${lib.escapeShellArg adminPassword} > ${passwordFile}
        chmod 0400 ${passwordFile}
      '';
    };

    environment.systemPackages = [
      pkgs.curl
      pkgs.jq
      updateNextPullRequest
    ];

    virtualisation.memorySize = 2048;
  };

  testScript = ''
    import base64
    import json
    import shlex

    api = "http://localhost:3001/api/v1"
    repo = "/repos/${adminUser}/flow"
    auth = "-u ${adminUser}:${adminPassword}"


    def api_get(path):
        return json.loads(forge.succeed("curl -sf " + auth + " " + api + path))


    def api_send(method, path, payload, fail=False):
        command = (
            "curl -sf " + auth + " -X " + method + " -H 'Content-Type: application/json' -d "
            + shlex.quote(json.dumps(payload)) + " " + api + path
        )
        return forge.fail(command) if fail else forge.succeed(command)


    def pull_request(name):
        api_send("POST", repo + "/contents/" + name, {
            "content": base64.b64encode(name.encode()).decode(),
            "message": name,
            "branch": "main",
            "new_branch": name,
        })
        number = json.loads(api_send("POST", repo + "/pulls", {"base": "main", "head": name, "title": name}))["number"]
        api_send("POST", repo + f"/pulls/{number}/merge", {"Do": "fast-forward-only", "merge_when_checks_succeed": True})
        return number


    def pass_checks(number):
        head = api_get(repo + f"/pulls/{number}")["head"]["sha"]
        api_send("POST", repo + f"/statuses/{head}", {"context": "ci", "state": "success"})


    def merged(number):
        return api_get(repo + f"/pulls/{number}")["merged"]


    def timeline(number):
        return [event["type"] for event in api_get(f"/repos/${adminUser}/flow/issues/{number}/timeline")]


    forge.wait_for_unit("forgejo.service")
    forge.wait_for_open_port(3001)
    forge.wait_for_unit("forgejo-admin.service")

    api_send("POST", "/user/repos", {"name": "flow", "auto_init": True, "default_branch": "main"})
    api_send("PATCH", repo, {
        "allow_merge_commits": False,
        "allow_rebase": False,
        "allow_rebase_explicit": False,
        "allow_squash_merge": False,
        "allow_fast_forward_only_merge": True,
        "default_merge_style": "fast-forward-only",
        "allow_rebase_update": True,
    })
    api_send("POST", repo + "/branch_protections", {
        "rule_name": "main",
        "enable_push": False,
        "enable_status_check": True,
        "status_check_contexts": ["ci"],
        "apply_to_admins": True,
    })
    token = json.loads(api_send("POST", "/users/${adminUser}/tokens", {
        "name": "queue",
        "scopes": ["write:repository", "write:issue", "read:user"],
    }))["sha1"]
    forge.succeed(f"umask 077; printf '%s' {token} > /root/token")
    queue = "update-next-pull-request " + api + repo + " /root/token main"

    with subtest("a pull request with the tip of the branch merges when its checks pass"):
        first = pull_request("first")
        second = pull_request("second")
        third = pull_request("third")
        fourth = pull_request("fourth")
        pass_checks(first)
        forge.wait_until_succeeds(f"curl -sf {auth} {api}{repo}/pulls/{first} | jq -e .merged", timeout=60)

    with subtest("a pull request behind the branch stays open when its checks pass"):
        pass_checks(second)
        forge.sleep(10)
        assert not merged(second), timeline(second)
        print("timeline of the pull request that could not merge:", timeline(second))

    with subtest("the oldest pull request that waits for its merge gets the tip, and Forgejo merges it"):
        said = forge.succeed(queue)
        assert f"#{second} has the tip of main" in said, said
        assert not merged(second)
        pass_checks(second)
        forge.wait_until_succeeds(f"curl -sf {auth} {api}{repo}/pulls/{second} | jq -e .merged", timeout=60)
        assert not merged(third) and not merged(fourth)

    with subtest("a pull request whose author took the request back keeps its place for the next one"):
        api_send("DELETE", repo + f"/pulls/{third}/merge", {})
        said = forge.succeed(queue)
        assert f"#{fourth} has the tip of main" in said, (said, timeline(third))
        pass_checks(fourth)
        forge.wait_until_succeeds(f"curl -sf {auth} {api}{repo}/pulls/{fourth} | jq -e .merged", timeout=60)
        assert not merged(third)

    with subtest("no pull request is touched when none waits"):
        assert "no pull request waits" in forge.succeed(queue)
  '';
}
