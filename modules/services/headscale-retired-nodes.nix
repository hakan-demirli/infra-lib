{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.headscale-retired-nodes;
in
{
  options.services.headscale-retired-nodes = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Expire the Headscale nodes of retired hosts. Nodes are never deleted.";
    };
    hostsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "File with one retired host name per line";
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = cfg.enable || cfg.hostsFile == null;
          message = "services.headscale-retired-nodes payload is configured while enable=false.";
        }
        {
          assertion = !cfg.enable || (cfg.hostsFile != null && config.services.headscale.enable);
          message = "services.headscale-retired-nodes requires hostsFile and services.headscale.enable when enabled.";
        }
      ];
    }

    (lib.mkIf cfg.enable {
      systemd.services.headscale-retired-nodes = {
        description = "Expire the Headscale nodes of retired hosts";
        after = [ "headscale.service" ];
        requires = [ "headscale.service" ];
        wantedBy = [ "multi-user.target" ];
        restartTriggers = [ cfg.hostsFile ];
        path = [
          config.services.headscale.package
          pkgs.jq
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          attempt=0
          until nodes="$(headscale nodes list --output json)"; do
            attempt=$((attempt + 1))
            if [ "$attempt" -ge 60 ]; then
              echo "headscale did not answer" >&2
              exit 1
            fi
            sleep 1
          done

          ids="$(printf '%s' "$nodes" | jq -r --rawfile retired ${cfg.hostsFile} '
            ($retired | split("\n")) as $hosts
            | .[]?
            | select(.given_name | IN($hosts[]))
            | select((.expiry.seconds // 0) as $expiry | $expiry <= 0 or $expiry > now)
            | .id
          ')"

          for id in $ids; do
            headscale nodes expire --identifier "$id"
          done
        '';
      };
    })
  ];
}
