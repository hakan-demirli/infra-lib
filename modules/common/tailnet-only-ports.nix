{
  config,
  lib,
  ...
}:
let
  cfg = config.cluster.firewall;
  inherit (config.networking) firewall;
  tailnetInterface = config.services.tailscale.interfaceName;

  nonTailnetRules = [
    firewall
  ]
  ++ lib.attrValues (removeAttrs firewall.interfaces [ tailnetInterface ]);
  openOutsideTailnet =
    protocol:
    lib.sort (a: b: a.from < b.from) (
      lib.unique (
        lib.concatMap (
          rules:
          map (port: {
            from = port;
            to = port;
          }) rules."allowed${protocol}Ports"
          ++ rules."allowed${protocol}PortRanges"
        ) nonTailnetRules
      )
    );
  exposedPorts = lib.filter (
    port: lib.any (range: range.from <= port && port <= range.to) cfg.openOutsideTailnet.TCP
  ) cfg.tailnetOnlyTCPPorts;
in
{
  options.cluster.firewall = {
    tailnetOnlyTCPPorts = lib.mkOption {
      type = lib.types.listOf lib.types.port;
      default = [ ];
      description = "TCP ports that only the tailnet interface opens. Evaluation fails when another firewall rule opens one of them.";
    };

    openOutsideTailnet = lib.mkOption {
      type =
        let
          portRanges = lib.mkOption {
            type = lib.types.listOf (
              lib.types.submodule {
                options = {
                  from = lib.mkOption { type = lib.types.port; };
                  to = lib.mkOption { type = lib.types.port; };
                };
              }
            );
          };
        in
        lib.types.submodule {
          options = {
            TCP = portRanges;
            UDP = portRanges;
          };
        };
      readOnly = true;
      description = "Port ranges that networking.firewall opens outside the tailnet interface.";
    };
  };

  config = {
    assertions = [
      {
        assertion = exposedPorts == [ ];
        message = "cluster.firewall.tailnetOnlyTCPPorts ${
          lib.concatMapStringsSep "," toString exposedPorts
        } must stay closed outside ${tailnetInterface}, but another networking.firewall rule opens them.";
      }
    ];

    cluster.firewall.openOutsideTailnet = {
      TCP = openOutsideTailnet "TCP";
      UDP = openOutsideTailnet "UDP";
    };

    networking.firewall.interfaces.${tailnetInterface}.allowedTCPPorts = cfg.tailnetOnlyTCPPorts;
  };
}
