{
  config,
  lib,
  host ? null,
  ...
}:
let
  cfg = config.services.cluster-victorialogs;
  ports = import ../lib/fleet-ports.nix;
  impermanenceEnabled = host != null && (host.impermanence.enable or false);
in
{
  imports = [ ../common/tailnet-only-ports.nix ];

  options.services.cluster-victorialogs = {
    listenPort = lib.mkOption {
      type = lib.types.port;
      default = ports.logs;
    };
    retentionPeriod = lib.mkOption {
      type = lib.types.str;
      default = "30d";
      description = "How long VictoriaLogs keeps log entries. Suffix: h/d/y.";
    };
    maxDiskSpaceUsage = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "[1-9][0-9]*(KB|MB|GB|TB|KiB|MiB|GiB|TiB)?");
      default = null;
      example = "20GiB";
      description = "Disk space above which VictoriaLogs drops the oldest days of logs. Null applies only the retention period.";
    };
  };

  config = {
    services.victorialogs = {
      enable = true;
      listenAddress = ":${toString cfg.listenPort}";
      extraOptions = [
        "-retentionPeriod=${cfg.retentionPeriod}"
      ]
      ++ lib.optional (
        cfg.maxDiskSpaceUsage != null
      ) "-retention.maxDiskSpaceUsageBytes=${cfg.maxDiskSpaceUsage}";
    };

    users.users.victorialogs = {
      isSystemUser = true;
      group = "victorialogs";
    };
    users.groups.victorialogs = { };

    systemd.services.victorialogs.serviceConfig = {
      DynamicUser = lib.mkForce false;
      User = "victorialogs";
      Group = "victorialogs";
    };

    environment.persistence = lib.mkIf impermanenceEnabled {
      "/persist/system".directories = [
        {
          directory = "/var/lib/victorialogs";
          user = "victorialogs";
          group = "victorialogs";
          mode = "0700";
        }
      ];
    };

    cluster.firewall.tailnetOnlyTCPPorts = [ cfg.listenPort ];
  };
}
