{
  config,
  lib,
  pkgs,
  cluster,
  host ? null,
  ...
}:
let
  inherit (lib) elem;
  cfg = config.services.cluster-victoriametrics;
  impermanenceEnabled = host != null && (host.impermanence.enable or false);

  exporterPortMap = import ../lib/exporter-ports.nix;
  ports = import ../lib/fleet-ports.nix;

  multiPathExporters = {
    slurm = [
      "/metrics/jobs"
      "/metrics/nodes"
      "/metrics/partitions"
      "/metrics/scheduler"
    ];
  };

  scrapeableHosts = lib.filterAttrs (_: h: (h.monitoring.enabled or true) && h.state != "retired") (
    cluster.hosts or { }
  );

  deployedExporters = lib.unique (
    lib.concatMap (h: h.monitoring.exporters or [ ]) (lib.attrValues scrapeableHosts)
  );

  qualify = id: if cfg.targetDomain == null then id else "${id}.${cfg.targetDomain}";

  buildbarnMonitoring = import ../lib/buildbarn-monitoring.nix { inherit lib; };
  buildbarnTargets = buildbarnMonitoring.targetsOf {
    clusters = cluster.clusters or { };
    hosts = cluster.hosts or { };
    hostToCluster = cluster.hostToCluster or { };
  };
  buildbarnJobs = lib.concatMap (
    role:
    let
      targets = lib.filter (id: scrapeableHosts ? ${id}) buildbarnTargets.${role};
    in
    lib.optional (targets != [ ]) {
      job_name = "buildbarn-${role}";
      scrape_interval = "30s";
      static_configs = [
        {
          targets = map (id: "${qualify id}:${toString (buildbarnMonitoring.portOf role)}") targets;
        }
      ];
    }
  ) buildbarnMonitoring.roles;

  nixFarmMonitoring = import ../lib/nix-farm-monitoring.nix { inherit lib; };
  nixFarmTargets = nixFarmMonitoring.targetsOf { clusters = cluster.clusters or { }; };
  nixFarmJobs = lib.concatMap (
    role:
    let
      targets = lib.filter (id: scrapeableHosts ? ${id}) nixFarmTargets.${role};
    in
    lib.optional (targets != [ ]) {
      job_name = "nix-farm-${role}";
      scrape_interval = "30s";
      static_configs = [
        {
          targets = map (id: "${qualify id}:${toString (nixFarmMonitoring.portOf role)}") targets;
        }
      ];
    }
  ) nixFarmMonitoring.roles;

  serviceMetrics = {
    harmonia = {
      module = "infra:services/harmonia";
      port = 5101;
    };
    victorialogs = {
      module = "infra:services/victorialogs";
      port = 9428;
    };
    victoriametrics = {
      module = "infra:services/victoriametrics";
      port = 8428;
    };
  };
  runsModule =
    module: h:
    lib.any (role: elem module ((cluster.deploymentRoles or { }).${role}.modules or [ ])) (
      h.deployment_roles or [ ]
    );
  serviceJobs = lib.concatLists (
    lib.mapAttrsToList (
      name: service:
      let
        targets = lib.attrNames (lib.filterAttrs (_: runsModule service.module) scrapeableHosts);
      in
      lib.optional (targets != [ ]) {
        job_name = name;
        scrape_interval = "30s";
        static_configs = [
          {
            targets = map (id: "${qualify id}:${toString service.port}") targets;
          }
        ];
      }
    ) serviceMetrics
  );

  mkScrapeJob =
    exporter:
    let
      port = exporterPortMap.${exporter};
      matches = h: elem exporter (h.monitoring.exporters or [ ]);
      matched = lib.filterAttrs (_: matches) scrapeableHosts;

      mkTargetGroup =
        alwaysOn:
        let
          targets = lib.mapAttrsToList (id: _: "${qualify id}:${toString port}") (
            lib.filterAttrs (_: h: (h.monitoring.always_on or true) == alwaysOn) matched
          );
        in
        lib.optional (targets != [ ]) {
          inherit targets;
          labels = {
            inherit exporter;
            always_on = if alwaysOn then "true" else "false";
          };
        };

      mkOne = path: {
        job_name =
          "fleet-${exporter}"
          + lib.optionalString (path != "/metrics") (
            "-" + lib.replaceStrings [ "/metrics/" "/" ] [ "" "-" ] path
          );
        scrape_interval = "30s";
        metrics_path = path;
        static_configs = (mkTargetGroup true) ++ (mkTargetGroup false);
      };
      paths = multiPathExporters.${exporter} or [ "/metrics" ];
    in
    map mkOne paths;

  extraJobs = lib.concatMap (
    h:
    if (h.monitoring.scrape_targets or [ ]) == [ ] then
      [ ]
    else
      [
        {
          job_name = "extra-${h.id}";
          scrape_interval = "30s";
          static_configs = [
            {
              targets = h.monitoring.scrape_targets;
              labels = {
                host = h.id;
              };
            }
          ];
        }
      ]
  ) (lib.attrValues scrapeableHosts);

  scrapeConfig = {
    global = {
      scrape_interval = "30s";
      external_labels = {
        cluster = "fleet";
      };
    };
    scrape_configs =
      (lib.concatMap mkScrapeJob deployedExporters)
      ++ buildbarnJobs
      ++ nixFarmJobs
      ++ serviceJobs
      ++ extraJobs;
  };

  scrapeConfigFile = pkgs.writeText "vm-scrape.yml" (builtins.toJSON scrapeConfig);
in
{
  imports = [ ../common/tailnet-only-ports.nix ];

  options.services.cluster-victoriametrics = {
    listenPort = lib.mkOption {
      type = lib.types.port;
      default = ports.metricsQuery;
    };
    retentionPeriod = lib.mkOption {
      type = lib.types.str;
      default = "30d";
      description = "How long VictoriaMetrics keeps datapoints. Suffix: h / d / y.";
    };
    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/victoriametrics";
    };
    targetDomain = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "ts.sshr.polarbearvuzi.com";
      description = ''
        Optional DNS suffix appended to every scrape target. When set,
        targets become '<hostId>.<targetDomain>:<port>' — the fully
        qualified tailscale MagicDNS name — which resolves regardless of
        the client-side search-domain state.

        When null, targets stay as bare '<hostId>:<port>' and rely on
        tailscale MagicDNS having injected the search domain into the
        resolver on the scraping host.
      '';
    };
  };

  config = {
    services.victoriametrics = {
      enable = true;
      listenAddress = ":${toString cfg.listenPort}";
      inherit (cfg) retentionPeriod;
      extraOptions = [
        "-promscrape.config=${scrapeConfigFile}"
        "-storageDataPath=${cfg.dataDir}"
      ];
    };

    systemd.tmpfiles.rules = [
      "d ${cfg.dataDir} 0700 victoriametrics victoriametrics -"
    ];

    users.users.victoriametrics = {
      isSystemUser = true;
      group = "victoriametrics";
    };
    users.groups.victoriametrics = { };

    systemd.services.victoriametrics.serviceConfig = {
      DynamicUser = lib.mkForce false;
      User = "victoriametrics";
      Group = "victoriametrics";
    };

    environment.persistence = lib.mkIf impermanenceEnabled {
      "/persist/system".directories = [
        {
          directory = cfg.dataDir;
          user = "victoriametrics";
          group = "victoriametrics";
          mode = "0700";
        }
      ];
    };

    cluster.firewall.tailnetOnlyTCPPorts = [ cfg.listenPort ];
  };
}
