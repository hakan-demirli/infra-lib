{
  pkgs,
  hostId,
  oci,
  ingressRules,
  ociCli ? pkgs.oci-cli,
}:
pkgs.writeShellApplication {
  name = "${hostId}-security-list";
  runtimeInputs = [
    pkgs.coreutils
    pkgs.diffutils
    pkgs.jq
    ociCli
  ];
  text = ''
    export OCI_HOST=${pkgs.lib.escapeShellArg hostId}
    export OCI_REGION=${pkgs.lib.escapeShellArg oci.region}
    export OCI_SECURITY_LIST=${pkgs.lib.escapeShellArg oci.security_list}
    export OCI_INGRESS_RULES=${pkgs.writeText "${hostId}-oci-ingress-rules.json" (builtins.toJSON ingressRules)}
  ''
  + builtins.readFile ./converge.bash;
}
