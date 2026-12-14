{
  pkgs,
  self,
}:
let
  toLive = pkgs.writeText "to-live.jq" ''
    def options:
      if . == null then null
      else {"destination-port-range": .destinationPortRange, "source-port-range": null}
      end;
    map({
      description,
      protocol,
      source,
      "source-type": .sourceType,
      "is-stateless": .isStateless,
      "icmp-options": (.icmpOptions | if . == null then null else {type, code: (.code // null)} end),
      "tcp-options": (.tcpOptions | options),
      "udp-options": (.udpOptions | options)
    })
  '';

  mockOci = pkgs.writeShellApplication {
    name = "oci";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      printf '%s\n' "$*" >> "$MOCK_STATE/calls"
      [[ "$1 $2" == "network security-list" ]] || exit 2
      action=$3
      shift 3
      rules=""
      if_match=""
      while (($#)); do
        case $1 in
          --force)
            shift
            continue
            ;;
          --region) [[ $2 == test-region ]] || exit 3 ;;
          --security-list-id) [[ $2 == test-list ]] || exit 3 ;;
          --ingress-security-rules) rules=''${2#file://} ;;
          --if-match) if_match=$2 ;;
          --wait-for-state) ;;
          *) exit 2 ;;
        esac
        shift 2
      done
      case $action in
        get)
          jq --arg etag "$(< "$MOCK_STATE/etag")" \
            '{data: {"ingress-security-rules": .}, etag: $etag}' "$MOCK_STATE/live.json"
          ;;
        update)
          [[ $if_match == "$(< "$MOCK_STATE/etag")" ]] || exit 4
          jq -f ${toLive} "$rules" > "$MOCK_STATE/live.json"
          echo etag-2 > "$MOCK_STATE/etag"
          echo '{"data": {}}'
          ;;
        *) exit 2 ;;
      esac
    '';
  };

  rule =
    protocol: options:
    {
      inherit protocol;
      description = "Managed by NixOS: test";
      source = "0.0.0.0/0";
      sourceType = "CIDR_BLOCK";
      isStateless = false;
    }
    // options;
  ssh = rule "6" {
    tcpOptions.destinationPortRange = {
      min = 22;
      max = 22;
    };
  };
  relay = rule "17" {
    udpOptions.destinationPortRange = {
      min = 443;
      max = 443;
    };
  };
  pathMtu = rule "1" {
    icmpOptions = {
      type = 3;
      code = 4;
    };
  };

  cli = self.lib.mkOciSecurityList {
    inherit pkgs;
    hostId = "test-host";
    oci = {
      region = "test-region";
      security_list = "test-list";
    };
    ingressRules = [
      ssh
      relay
      pathMtu
    ];
    ociCli = mockOci;
  };
  initial = pkgs.writeText "initial.json" (
    builtins.toJSON [
      ssh
      pathMtu
    ]
  );
in
pkgs.runCommand "oci-security-list"
  {
    nativeBuildInputs = [
      cli
      pkgs.jq
    ];
  }
  ''
    export MOCK_STATE="$TMPDIR/state"
    mkdir -p "$MOCK_STATE"
    jq -f ${toLive} ${initial} > "$MOCK_STATE/live.json"
    echo etag-1 > "$MOCK_STATE/etag"
    touch "$MOCK_STATE/calls"

    if test-host-security-list > "$TMPDIR/drift" 2> "$TMPDIR/drift-error"; then
      echo "a drifted security list must fail without --apply" >&2
      exit 1
    fi
    grep -qx '+udp port 443 from 0.0.0.0/0 # Managed by NixOS: test' "$TMPDIR/drift"
    grep -qF -- '--apply' "$TMPDIR/drift-error"
    if grep -q update "$MOCK_STATE/calls"; then
      echo "the security list must not change without --apply" >&2
      exit 1
    fi

    test-host-security-list --apply > "$TMPDIR/apply"
    grep -qx 'Updated the OCI security list of test-host.' "$TMPDIR/apply"
    grep -q -- '^network security-list update --ingress-security-rules file:///nix/store/[^ ]*-test-host-oci-ingress-rules.json --if-match etag-1 --force ' "$MOCK_STATE/calls"

    test-host-security-list > "$TMPDIR/in-sync"
    grep -qx 'The OCI security list of test-host matches its NixOS firewall.' "$TMPDIR/in-sync"

    status=0
    test-host-security-list --bogus 2> /dev/null || status=$?
    test "$status" = 2

    touch "$out"
  ''
