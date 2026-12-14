{
  config,
  lib,
  host ? null,
  ...
}:
let
  oci = if host == null then null else (host.oci or null);
  failedAssertions = map (assertion: assertion.message) (
    lib.filter (assertion: !assertion.assertion) config.assertions
  );

  ingressRule =
    description: rule:
    {
      description = "Managed by NixOS: ${description}";
      sourceType = "CIDR_BLOCK";
      isStateless = false;
    }
    // rule;
  portRules =
    protocol: number: options:
    map (
      range:
      ingressRule "networking.firewall of ${host.id}" {
        protocol = number;
        source = "0.0.0.0/0";
        ${options}.destinationPortRange = {
          min = range.from;
          max = range.to;
        };
      }
    ) config.cluster.firewall.openOutsideTailnet.${protocol};
  ingressRules =
    portRules "TCP" "6" "tcpOptions"
    ++ portRules "UDP" "17" "udpOptions"
    ++ [
      (ingressRule "path MTU discovery" {
        protocol = "1";
        source = "0.0.0.0/0";
        icmpOptions = {
          type = 3;
          code = 4;
        };
      })
      (ingressRule "destination unreachable inside the VCN" {
        protocol = "1";
        source = oci.vcn_cidr;
        icmpOptions.type = 3;
      })
    ];
in
{
  imports = [ ./tailnet-only-ports.nix ];

  options.cluster.oci.ingressRules = lib.mkOption {
    type = lib.types.listOf (lib.types.attrsOf lib.types.anything);
    readOnly = true;
    description = "Ingress rules of the OCI security list of the host, in the JSON form of the OCI API. Evaluation fails while an assertion of the host fails.";
  };

  config.cluster.oci.ingressRules =
    if oci == null then
      throw "cluster.oci.ingressRules needs the host to set oci in the inventory."
    else if failedAssertions != [ ] then
      throw "\nFailed assertions:\n${lib.concatMapStrings (message: "- ${message}\n") failedAssertions}"
    else
      ingressRules;
}
