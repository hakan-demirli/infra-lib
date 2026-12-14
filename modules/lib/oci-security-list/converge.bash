usage() {
  echo "Usage: ${0##*/} [--apply]" >&2
  exit 2
}

apply=false
case $# in
  0) ;;
  1)
    [[ $1 == --apply ]] || usage
    apply=true
    ;;
  *) usage ;;
esac

security_list() {
  oci network security-list "$@" --region "$OCI_REGION" --security-list-id "$OCI_SECURITY_LIST"
}

live_rules() {
  jq '
    def options:
      if . == null then null
      else {destinationPortRange: ."destination-port-range", sourcePortRange: ."source-port-range"}
      end;
    .data."ingress-security-rules"
    | map({
        description,
        protocol,
        source,
        sourceType: ."source-type",
        isStateless: ."is-stateless",
        icmpOptions: ."icmp-options",
        tcpOptions: (."tcp-options" | options),
        udpOptions: (."udp-options" | options)
      })
  '
}

canonical() {
  jq -r '
    def range: if .min == .max then "\(.min)" else "\(.min)-\(.max)" end;
    .[]
    | (.tcpOptions // .udpOptions) as $ports
    | ({"1": "icmp", "6": "tcp", "17": "udp", "all": "all"}[.protocol] // "protocol \(.protocol)")
      + (if $ports.destinationPortRange then " port \($ports.destinationPortRange | range)" else "" end)
      + (if $ports.sourcePortRange then " source-port \($ports.sourcePortRange | range)" else "" end)
      + (if .icmpOptions then " type \(.icmpOptions.type)" else "" end)
      + (if .icmpOptions.code != null then " code \(.icmpOptions.code)" else "" end)
      + " from \(.source)"
      + (if .sourceType != "CIDR_BLOCK" then " \(.sourceType)" else "" end)
      + (if .isStateless then " stateless" else "" end)
      + " # \(.description // "")"
  ' | sort -V
}

in_sync() {
  diff "$@" --label live --label nixos \
    <(live_rules <<< "$response" | canonical) \
    <(canonical < "$OCI_INGRESS_RULES")
}

response=$(security_list get)
if in_sync -u; then
  echo "The OCI security list of $OCI_HOST matches its NixOS firewall."
  exit 0
fi

if [[ $apply == false ]]; then
  echo "Run with --apply to update the OCI security list of $OCI_HOST." >&2
  exit 1
fi

etag=$(jq -er .etag <<< "$response")
security_list update \
  --ingress-security-rules "file://$OCI_INGRESS_RULES" \
  --if-match "$etag" \
  --force \
  --wait-for-state AVAILABLE > /dev/null

response=$(security_list get)
if ! in_sync -q > /dev/null; then
  echo "The OCI security list of $OCI_HOST still differs from its NixOS firewall after the update." >&2
  exit 1
fi
echo "Updated the OCI security list of $OCI_HOST."
