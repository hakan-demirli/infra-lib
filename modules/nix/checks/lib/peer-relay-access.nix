{
  pkgs,
  self,
  inputs,
}:
let
  inherit (pkgs) lib;
  testlib = import ./lib.nix { inherit pkgs; };
  types = import (self + "/modules/lib/types.nix") { inherit lib; };
  inventory = import (self + "/modules/lib/inventory.nix") {
    inherit lib types;
    self = ./fixtures/peer-relays;
  };
  acl = (self.lib.mkCodegen { inherit lib inventory; }).headscaleAcl { inherit pkgs; };
  # The test driver numbers the nodes in the order of their names.
  laptopAddress = {
    ipv4 = "192.168.1.2";
    ipv6 = "2001:db8:1::2";
  };
  serverAddress = "192.168.1.4";

  mkTailnetNode =
    host:
    { ... }:
    {
      imports = [
        inputs.sops-nix.nixosModules.sops
        (self + "/modules/system/persistent-dirs.nix")
        (self + "/modules/services/tailscale.nix")
      ];
      _module.args.host = host;
      services.tailscale = {
        loginServerHost = "headscale";
        useAuthKey = false;
        authKeyFile = "/run/keys/tailscale";
      };
      security.pki.certificateFiles = [ "${testlib.tlsCert}/cert.pem" ];
      networking.extraHosts = "${testlib.headscaleIp} headscale";
      environment.systemPackages = [ pkgs.jq ];
    };
in
assert inventory.tailnetPeerRelays == [ "relay" ];
pkgs.testers.runNixOSTest {
  name = "peer-relay-access";

  nodes = {
    headscale = {
      imports = [
        (testlib.mkHeadscaleNode { aclFile = "${acl}/policy.hujson"; })
        (self + "/modules/services/headscale-users.nix")
      ];
      services.headscale-users = {
        enable = true;
        usersFile = "${acl}/users";
      };
    };

    laptop_admin = mkTailnetNode inventory.hosts.laptop-admin;
    relay = mkTailnetNode inventory.hosts.relay;

    server = {
      imports = [ (mkTailnetNode inventory.hosts.server) ];
      networking.firewall.extraCommands = ''
        iptables -I INPUT -s ${laptopAddress.ipv4} -j DROP
        iptables -I OUTPUT -d ${laptopAddress.ipv4} -j DROP
        ip6tables -I INPUT -s ${laptopAddress.ipv6} -j DROP
        ip6tables -I OUTPUT -d ${laptopAddress.ipv6} -j DROP
      '';
    };
  };

  testScript = ''
    from datetime import timedelta

    start_all()
    ${testlib.snippets.bootHeadscale}
    ${testlib.snippets.helperDefs}

    headscale.succeed("headscale policy check --file ${acl}/policy.hujson")
    headscale.wait_for_unit("headscale-users.service")

    with subtest("tailscale set declares the relay server before the node logs in"):
        for node in [relay, server]:
            node.wait_until_succeeds(
                "test \"$(systemctl show -P ExecMainStartTimestampMonotonic tailscaled-set.service)\" != 0"
            )
            node.succeed("test \"$(systemctl show -P Result tailscaled-set.service)\" = success")
        relay.succeed(
            "tailscale debug prefs | jq -e '.RelayServerPort == 40000"
            " and .RelayServerStaticEndpoints == [\"192.168.1.3:40000\"]'"
        )
        server.succeed("tailscale debug prefs | jq -e 'has(\"RelayServerPort\") | not'")

    def join(node, key):
        node.succeed(f"install -d -m 0700 /run/keys && printf %s {key} > /run/keys/tailscale")
        node.succeed("systemctl restart tailscaled.service")
        node.wait_until_succeeds("tailscale ip -4", timeout=timedelta(seconds=90))

    def key(tags):
        return headscale.succeed(
            f"headscale preauthkeys create --expiration 1h --tags {tags}"
        ).strip()

    join(relay, key("tag:cluster-fleet,tag:cluster-fleet-controller,tag:peer-relay"))
    join(server, key("tag:cluster-fleet,tag:cluster-fleet-compute"))
    join(laptop_admin, key("tag:fleet-admin-client"))
    server_ip = get_ts_ip(server)

    with subtest("the underlay has no direct path from the laptop to the server"):
        laptop_admin.fail("ping -c 1 -W 2 ${serverAddress}")

    with subtest("the laptop reaches the server through the peer relay"):
        def server_via_peer_relay(_):
            laptop_admin.execute(f"tailscale ping -c 1 --timeout 2s {server_ip}")
            status = json.loads(laptop_admin.succeed("tailscale status --json"))
            peer = next(
                p for p in status["Peer"].values() if server_ip in p.get("TailscaleIPs", [])
            )
            return peer.get("PeerRelay", "") != "" and peer.get("CurAddr", "") == ""
        retry(server_via_peer_relay, timeout=timedelta(seconds=120))
        laptop_admin.succeed(
            f"tailscale ping --until-direct=false -c 3 {server_ip} | grep -F 'via peer-relay('"
        )
        laptop_admin.succeed(f"ping -c 3 -W 2 {server_ip}")

    print("PEER RELAY ACCESS VERIFIED")
  '';
}
