{ pkgs, ... }:
let
  testlib = import ./lib.nix { inherit pkgs; };

  aclFile = testlib.writeHeadscalePolicy {
    name = "retired-node.hujson";
    policy = {
      groups."group:admin" = [ "owner" ];
      tagOwners."tag:fleet" = [ "group:admin" ];
      acls = [
        {
          action = "accept";
          src = [ "tag:fleet" ];
          dst = [ "tag:fleet:*" ];
        }
      ];
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "headscale-retired-node";

  nodes = {
    headscale = {
      imports = [
        (testlib.mkHeadscaleNode { inherit aclFile; })
        ../../../services/headscale-retired-nodes.nix
      ];
      services.headscale-retired-nodes = {
        enable = true;
        hostsFile = pkgs.writeText "retired-hosts" "retired\n";
      };
    };
    retired = testlib.mkTailscaleNode { };
    active = testlib.mkTailscaleNode { };
  };

  testScript = ''
    from datetime import timedelta

    start_all()
    ${testlib.snippets.bootHeadscale}
    ${testlib.snippets.helperDefs}

    headscale.succeed("headscale users create owner")
    key = headscale.succeed(
        f"headscale preauthkeys create --user {get_user_id('owner')} --reusable --expiration 1h --tags tag:fleet"
    ).strip()
    for client, name in [(retired, "retired"), (active, "active")]:
        client.wait_for_unit("tailscaled.service")
        client.succeed(f"tailscale up --authkey={key} --hostname={name} --login-server=https://headscale --timeout=60s")
        client.wait_until_succeeds("tailscale ip -4", timeout=timedelta(seconds=60))

    def node(name):
        nodes = json.loads(headscale.succeed("headscale nodes list --output json"))
        return next(n for n in nodes if n["given_name"] == name)

    def expired(name):
        expiry = node(name).get("expiry", {}).get("seconds", 0)
        return 0 < expiry <= int(headscale.succeed("date +%s"))

    def backend_state(client, state):
        client.wait_until_succeeds(
            f"tailscale status --json | grep -q '\"BackendState\": \"{state}\"'",
            timeout=timedelta(seconds=60),
        )

    with subtest("headscale expires the tagged node of a retired host"):
        assert not expired("retired")
        expired_at = headscale.succeed("date +%s").strip()
        headscale.succeed("systemctl restart headscale-retired-nodes.service")
        assert expired("retired"), node("retired")
        backend_state(retired, "NeedsLogin")

    with subtest("headscale keeps the node of an active host"):
        assert not expired("active"), node("active")
        backend_state(active, "Running")

    with subtest("the client of an expired node does not poll in a tight loop"):
        headscale.sleep(30)
        requests = int(headscale.succeed(
            f"journalctl -u headscale.service --since @{expired_at} -o cat"
            " | grep -c 'path=/machine/map' || true"
        ).strip())
        assert requests < 100, f"{requests} map requests in the 30 s after the node expired"

    with subtest("a second run keeps the expiry of an expired node"):
        before = node("retired")["expiry"]
        headscale.succeed("systemctl restart headscale-retired-nodes.service")
        assert node("retired")["expiry"] == before, node("retired")

    print("RETIRED NODE EXPIRES")
  '';
}
