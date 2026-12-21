{ pkgs, inputs }:
let
  inherit (pkgs) lib;

  vmImpermanence = import ./lib/vm-impermanence.nix { inherit inputs; };

  adminUser = "forge-admin";
  adminPassword = "correct-horse-battery-staple";
  passwordFile = "/var/lib/forgejo-test/admin-password";
  tokenFile = "/var/lib/forgejo-test/queue-token";
  unit = "forgejo-merge-queue-flow";

  sopsOptionStubs = {
    options.sops.secrets = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
      default = { };
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "forgejo-merge-queue";

  nodes.forge = {
    imports = [
      vmImpermanence
      sopsOptionStubs
      ../../../services/forgejo.nix
      ../../../services/forgejo-merge-queue.nix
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

    services.forgejo-merge-queue = {
      inherit tokenFile;
      interval = "5s";
      branches.flow = "main";
    };

    # The test does each step of the queue by hand, then gives it to the timer.
    systemd.timers.${unit}.wantedBy = lib.mkForce [ ];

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


    def get(path):
        return "curl -sf " + auth + " " + api + path


    def send(method, path, payload):
        return (
            "curl -sf " + auth + " -X " + method + " -H 'Content-Type: application/json' -d "
            + shlex.quote(json.dumps(payload)) + " " + api + path
        )


    def api_get(path):
        return json.loads(forge.succeed(get(path)))


    def api_send(method, path, payload):
        return forge.succeed(send(method, path, payload))


    # Not the account of the token of the queue.
    author = {"name": "An Author", "email": "author@example.com"}
    committer = {"name": "A Committer", "email": "committer@example.com"}


    def commit(branch, path, new_branch=None):
        api_send("POST", repo + "/contents/" + path, {
            "content": base64.b64encode((new_branch or branch).encode()).decode(),
            "message": path,
            "branch": branch,
            "author": author,
            "committer": committer,
            "dates": {"author": "2020-01-02T03:04:05+06:00", "committer": "2021-02-03T04:05:06+07:00"},
        } | ({"new_branch": new_branch} if new_branch else {}))


    # All that the queue must keep of a commit.
    def written(sha):
        said = api_get(repo + f"/git/commits/{sha}")["commit"]
        return (said["author"], said["committer"], said["message"])


    # Forgejo takes a request to merge only when it does not look for conflicts.
    def pull_request(name, path=None):
        commit("main", path or name, new_branch=name)
        number = json.loads(api_send("POST", repo + "/pulls", {"base": "main", "head": name, "title": name}))["number"]
        forge.wait_until_succeeds(
            send("POST", repo + f"/pulls/{number}/merge", {"Do": "fast-forward-only", "merge_when_checks_succeed": True}),
            timeout=60,
        )
        return number


    def head(number):
        return api_get(repo + f"/pulls/{number}")["head"]["sha"]


    def report(number, state):
        api_send("POST", repo + f"/statuses/{head(number)}", {"context": "ci", "state": state})


    def merged(number):
        return get(repo + f"/pulls/{number}") + " | jq -e .merged"


    def has_tip(number):
        sha = "$(" + get(repo + f"/pulls/{number}") + " | jq -r .head.sha)"
        return get(repo + f"/compare/{sha}...main") + " | jq -e '.total_commits == 0'"


    def said(text):
        return "journalctl -u ${unit}.service -o cat | grep -F " + shlex.quote(text)


    def timeline(number):
        return [event["type"] for event in api_get(repo + f"/issues/{number}/timeline")]


    step = "systemctl start ${unit}.service"


    # Forgejo looks for conflicts again after each merge, and the queue does
    # nothing for a pull request in that time.
    def steps_until(condition):
        forge.wait_until_succeeds(step + " && " + condition, timeout=60)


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
    forge.succeed(f"umask 077; printf '%s' {token} > ${tokenFile}")

    with subtest("Forgejo merges a pull request with the tip when its checks pass"):
        first = pull_request("first")
        second = pull_request("second")
        third = pull_request("third")
        fourth = pull_request("fourth")
        report(first, "success")
        forge.wait_until_succeeds(merged(first), timeout=60)

    with subtest("Forgejo forgets the request of a pull request behind the branch, without an event"):
        report(second, "success")
        forge.sleep(10)
        forge.fail(merged(second))
        assert timeline(second) == ["pull_push", "pull_scheduled_merge"], timeline(second)

    with subtest("the oldest pull request gets the tip, and Forgejo gets its request again"):
        before = head(second)
        steps_until(has_tip(second))
        forge.fail(has_tip(third))
        assert head(second) != before

    with subtest("a commit that gets the tip keeps its author, its committer, both dates and its message"):
        kept = written(head(second))
        assert kept == written(before), (kept, written(before))
        assert kept[0]["name"] == author["name"] and kept[1]["email"] == committer["email"], kept
        assert kept[0]["date"] != kept[1]["date"], kept

    with subtest("Forgejo merges that pull request when its checks pass"):
        steps_until(said(f"Forgejo has the request to merge #{second} again"))
        forge.fail(merged(second))
        report(second, "success")
        forge.wait_until_succeeds(merged(second), timeout=60)

    with subtest("a pull request with failed checks lets the next one go"):
        steps_until(has_tip(third))
        forge.fail(has_tip(fourth))
        report(third, "failure")
        steps_until(has_tip(fourth))
        report(fourth, "success")
        forge.wait_until_succeeds(merged(fourth), timeout=60)
        failed = head(third)
        forge.succeed(step)
        assert head(third) == failed

    with subtest("a new commit puts the pull request back in the queue"):
        commit("third", "third-again")
        steps_until(has_tip(third))
        report(third, "success")
        forge.wait_until_succeeds(merged(third), timeout=60)

    with subtest("the queue merges a pull request for which Forgejo has no request"):
        fifth = pull_request("fifth")
        sixth = pull_request("sixth")
        report(sixth, "success")
        forge.wait_until_succeeds(merged(sixth), timeout=60)
        report(fifth, "success")
        forge.sleep(10)
        steps_until(has_tip(fifth))
        report(fifth, "success")
        forge.sleep(10)
        forge.fail(merged(fifth))
        steps_until(merged(fifth))
        forge.succeed(said(f"#{fifth} merges into main"))

    with subtest("a pull request that its author took back, a draft, and a conflict stay out"):
        taken_back = pull_request("taken-back")
        draft = pull_request("draft")
        conflict = pull_request("conflict", path="shared")
        winner = pull_request("winner", path="shared")
        last = pull_request("last")
        api_send("DELETE", repo + f"/pulls/{taken_back}/merge", {})
        api_send("PATCH", repo + f"/pulls/{draft}", {"title": "WIP: draft"})
        report(winner, "success")
        forge.wait_until_succeeds(merged(winner), timeout=60)
        before = [head(taken_back), head(draft), head(conflict)]
        steps_until(has_tip(last))
        assert [head(taken_back), head(draft), head(conflict)] == before
        report(last, "success")
        forge.wait_until_succeeds(merged(last), timeout=60)

    with subtest("the timer moves the queue, and the journal has only what the queue did"):
        forge.succeed("systemctl start ${unit}.timer")
        seventh = pull_request("seventh")
        eighth = pull_request("eighth")
        report(seventh, "success")
        forge.wait_until_succeeds(merged(seventh), timeout=60)
        forge.wait_until_succeeds(has_tip(eighth), timeout=60)
        report(eighth, "success")
        forge.wait_until_succeeds(merged(eighth), timeout=60)
        forge.succeed(said(f"#{eighth} gets the tip of main"))
        forge.fail(said("Finished"), said("Starting"))

    with subtest("no commit of the branch has the account of the queue as committer"):
        landed = api_get(repo + "/commits?sha=main&limit=50&stat=false&verification=false&files=false")
        committers = [entry["commit"]["committer"]["email"] for entry in landed]
        assert len(committers) > 10 and set(committers[:-1]) == {committer["email"]}, committers
  '';
}
