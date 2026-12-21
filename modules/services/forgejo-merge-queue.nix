{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.forgejo-merge-queue;
  forge = config.services.cluster-forgejo;

  # A fast-forward merge needs the tip of the branch in the pull request. After
  # each merge the other pull requests lack it, and Forgejo cannot do the merge
  # that their authors asked for. One run does one step for the oldest pull
  # request that can land: it gets the tip, then its checks run on what will
  # land, then it merges.
  queue = pkgs.writeShellApplication {
    name = "forgejo-merge-queue";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      shopt -s inherit_errexit

      repository=$1
      branch=$2
      token="$CREDENTIALS_DIRECTORY/token"

      request() {
        curl -sS --max-time 120 --retry 5 --retry-connrefused \
          -H @<(printf 'Authorization: token %s\n' "$(< "$token")") \
          -H "Content-Type: application/json" "$@"
      }

      call() {
        request --fail-with-body "$@"
      }

      # Every item of a list that Forgejo gives in pages, one for each line.
      list() {
        local page=1 items
        while true; do
          items="$(call "$repository/$1?limit=50&page=$page''${2:+&$2}")"
          if [[ $(jq length <<< "$items") == 0 ]]; then
            break
          fi
          jq -c '.[]' <<< "$items"
          page=$((page + 1))
        done
      }

      # The author asked Forgejo for the merge and did not take the request
      # back. The timeline is the only record: Forgejo forgets the request
      # without an event when the checks pass and it cannot do the fast-forward.
      wants_merge() {
        list "issues/$1/timeline" | jq -s '
          [.[].type | select(. == "pull_scheduled_merge" or . == "pull_cancel_scheduled_merge")]
          | last == "pull_scheduled_merge"'
      }

      # The checks that the branch makes necessary, on one commit.
      checks() {
        list "commits/$1/statuses" "sort=recentupdate" | jq -rs --argjson necessary "$necessary" '
          (reduce .[] as $status ({}; .[$status.context] //= $status.status)) as $latest
          | [$necessary[] | $latest[.] // "pending"]
          | if any(. == "failure" or . == "error") then "failed"
            elif all(. == "success") then "passed"
            else "pending" end'
      }

      answer_to() {
        request -X POST -o /dev/null -w '%{http_code}' "$repository/pulls/$1" ''${2:+-d "$2"}
      }

      unknown() {
        echo "Forgejo answers $1 to $2" >&2
        exit 1
      }

      necessary="$(call "$repository/branch_protections/$branch" \
        | jq -c 'if .enable_status_check then .status_check_contexts else [] end')"
      pulls="$(list pulls "state=open&sort=oldest" | jq -rs --arg branch "$branch" '
        .[] | select(.base.ref == $branch and (.draft | not)) | "\(.number) \(.head.sha) \(.mergeable)"')"

      while read -r -u 3 number head mergeable; do
        if [[ -z $number ]]; then
          continue
        fi
        wanted="$(wants_merge "$number")"
        if [[ $wanted != true ]]; then
          continue
        fi

        # The pull request waits for a new commit or a new run of its checks.
        state="$(checks "$head")"
        if [[ $state == failed ]]; then
          continue
        fi

        behind="$(call "$repository/compare/$head...$branch" | jq .total_commits)"
        if [[ $behind != 0 ]]; then
          # Forgejo found a conflict with the branch, or still looks for one.
          if [[ $mergeable != true ]]; then
            continue
          fi
          answer="$(answer_to "$number/update?style=rebase")"
          case $answer in
            200)
              echo "#$number gets the tip of $branch"
              exit 0
              ;;
            # The branch got a commit that makes a conflict.
            409) continue ;;
            *) unknown "$answer" "the update of #$number" ;;
          esac
        fi

        if [[ $mergeable != true ]]; then
          echo "Forgejo still looks for conflicts in #$number"
          exit 0
        fi

        if [[ $state == pending ]]; then
          answer="$(answer_to "$number/merge" '{"Do": "fast-forward-only", "merge_when_checks_succeed": true}')"
          case $answer in
            201) echo "Forgejo has the request to merge #$number again" ;;
            409) ;;
            405) echo "Forgejo does not take the request to merge #$number" ;;
            *) unknown "$answer" "the request to merge #$number" ;;
          esac
          exit 0
        fi

        # Forgejo had no request to merge when the checks passed.
        answer="$(answer_to "$number/merge" "{\"Do\": \"fast-forward-only\", \"head_commit_id\": \"$head\"}")"
        case $answer in
          200)
            echo "#$number merges into $branch"
            exit 0
            ;;
          # A rule of the branch other than its checks holds the pull request,
          # or the pull request changed after this run read it.
          405 | 409) continue ;;
          *) unknown "$answer" "the merge of #$number" ;;
        esac
      done 3<<< "$pulls"
    '';
  };
in
{
  options.services.forgejo-merge-queue = {
    tokenFile = lib.mkOption {
      type = lib.types.path;
      description = "File with a Forgejo token that can merge pull requests and read their timeline.";
    };
    interval = lib.mkOption {
      type = lib.types.str;
      default = "30s";
      description = "Time between two steps of a queue.";
    };
    branches = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        infra-lib = "unstable";
      };
      description = ''
        Branch, for each repository of the Forgejo administrator, that takes pull requests by
        fast-forward only. Its protection rule has its name and gives each necessary check by name.
      '';
    };
  };

  config.systemd = {
    services = lib.mapAttrs' (
      name: branch:
      lib.nameValuePair "forgejo-merge-queue-${name}" {
        description = "Land the next pull request on ${branch} of ${name}";
        after = [ "forgejo.service" ];
        requires = [ "forgejo.service" ];
        serviceConfig = {
          Type = "oneshot";
          DynamicUser = true;
          LoadCredential = [ "token:${cfg.tokenFile}" ];
          ExecStart = "${lib.getExe queue} ${
            lib.escapeShellArgs [
              "http://127.0.0.1:${toString forge.listenPort}/api/v1/repos/${forge.admin.username}/${name}"
              branch
            ]
          }";
          # The journal gets what a run did, not that it ran.
          LogLevelMax = "notice";
          SyslogLevel = "notice";
        };
      }
    ) cfg.branches;

    timers = lib.mapAttrs' (
      name: _:
      lib.nameValuePair "forgejo-merge-queue-${name}" {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnActiveSec = cfg.interval;
          OnUnitInactiveSec = cfg.interval;
          AccuracySec = "1s";
        };
      }
    ) cfg.branches;
  };
}
