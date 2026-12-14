{ pkgs, ... }:
let
  testlib = import ./lib.nix { inherit pkgs; };

  aclFile = testlib.writeHeadscalePolicy {
    name = "deleted-node.hujson";
    policy.acls = [
      {
        action = "accept";
        src = [ "*" ];
        dst = [ "*:*" ];
      }
    ];
  };
in
pkgs.testers.runNixOSTest {
  name = "headscale-deleted-node";

  nodes = {
    headscale = testlib.mkHeadscaleNode { inherit aclFile; };
    client = testlib.mkTailscaleNode { };
  };

  testScript = ''
    from datetime import timedelta

    start_all()
    ${testlib.snippets.bootHeadscale}
    ${testlib.snippets.helperDefs}

    headscale.succeed("headscale users create owner")
    key = headscale.succeed(
        f"headscale preauthkeys create --user {get_user_id('owner')} --expiration 1h"
    ).strip()
    client.wait_for_unit("tailscaled.service")
    client.succeed(f"tailscale up --authkey={key} --login-server=https://headscale --timeout=60s")
    client.wait_until_succeeds("tailscale ip -4", timeout=timedelta(seconds=60))

    def map_requests_since(since, status=""):
        return int(headscale.succeed(
            f"journalctl -u headscale.service --since @{since} -o cat"
            f" | grep -c 'path=/machine/map.*status={status}' || true"
        ).strip())

    with subtest("headscale answers the map request of a deleted node with 404"):
        node_id = json.loads(headscale.succeed("headscale nodes list --output json"))[0]["id"]
        deleted_at = headscale.succeed("date +%s").strip()
        headscale.succeed(f"headscale nodes delete --identifier {node_id} --force")
        headscale.wait_until_succeeds(
            f"journalctl -u headscale.service --since @{deleted_at} -o cat"
            " | grep -q 'path=/machine/map.*status=404'",
            timeout=timedelta(seconds=60),
        )

    with subtest("the client of a deleted node backs off instead of polling in a tight loop"):
        headscale.sleep(30)
        requests = map_requests_since(deleted_at)
        assert requests < 100, f"{requests} map requests in the 30 s after the node was deleted"

    print("DELETED NODE BACKS OFF")
  '';
}
