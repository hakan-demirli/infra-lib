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
  #
  # The queue makes no commit of its own. A commit that gets the tip keeps its
  # author, its committer, both dates and its message: only its parent changes.
  # Forgejo cannot do that, it writes the account of the token as committer.
  queue = pkgs.writeShellApplication {
    name = "forgejo-merge-queue";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.git
      pkgs.gnused
      pkgs.jq
    ];
    text = ''
      shopt -s inherit_errexit

      repository=$1
      remote=$2
      branch=$3
      token="$CREDENTIALS_DIRECTORY/token"
      mirror="$STATE_DIRECTORY/mirror"

      # The token goes to git in the environment, not in its arguments.
      export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader
      GIT_CONFIG_VALUE_0="Authorization: token $(< "$token")"
      export GIT_CONFIG_VALUE_0 GIT_DIR=$mirror

      # One value of a commit, as git writes it.
      said() {
        git show --no-patch --date=raw --format="$2" "$1"
      }

      # Puts the commits of the pull request on the tip of the branch and
      # prints the new head. No output: a commit has a conflict with the tip.
      on_tip() {
        local tip=$1 head=$2 commit tree parent=$1
        for commit in $(git rev-list --reverse "$tip..$head"); do
          if ! tree="$(git merge-tree --write-tree --merge-base="$commit^" "$parent" "$commit" | head -n 1)"; then
            return 0
          fi
          # The tip has the change of this commit already.
          if [[ $tree == "$(git rev-parse "$parent^{tree}")" ]]; then
            continue
          fi
          parent="$(git cat-file commit "$commit" | sed '1,/^$/d' | env \
            GIT_AUTHOR_NAME="$(said "$commit" %an)" GIT_AUTHOR_EMAIL="$(said "$commit" %ae)" \
            GIT_AUTHOR_DATE="$(said "$commit" %ad)" \
            GIT_COMMITTER_NAME="$(said "$commit" %cn)" GIT_COMMITTER_EMAIL="$(said "$commit" %ce)" \
            GIT_COMMITTER_DATE="$(said "$commit" %cd)" \
            git commit-tree "$tree" -p "$parent")"
        done
        echo "$parent"
      }

      # Gives the tip of the branch to the branch of a pull request.
      # Prints what happened: moved, conflict, or changed.
      give_tip() {
        local source=$1 head=$2 tip moved note
        [[ -d $mirror ]] || git init --quiet --bare "$mirror"
        git fetch --quiet --no-tags --force "$remote" \
          "+refs/heads/$branch:refs/queue/tip" "+refs/heads/$source:refs/queue/head"
        tip="$(git rev-parse refs/queue/tip)"
        # The author pushed after this run read the pull request.
        if [[ $(git rev-parse refs/queue/head) != "$head" ]]; then
          echo changed
          return 0
        fi
        # A merge has two parents: its place on the tip is not one answer.
        if [[ -n $(git rev-list --merges "$tip..$head") ]]; then
          echo conflict
          return 0
        fi
        moved="$(on_tip "$tip" "$head")"
        if [[ -z $moved ]]; then
          echo conflict
          return 0
        fi
        # Forgejo answers each push with a note about the pull request.
        if ! note="$(git push --quiet --force-with-lease="refs/heads/$source:$head" "$remote" "$moved:refs/heads/$source" 2>&1)"; then
          echo "$note" >&2
          return 1
        fi
        echo moved
      }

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
      # The queue can write only to branches of the repository itself.
      pulls="$(list pulls "state=open&sort=oldest" | jq -rs --arg branch "$branch" '
        .[] | select(.base.ref == $branch and (.draft | not) and .head.repo.id == .base.repo.id)
        | [.number, .head.sha, .mergeable, .head.ref] | @tsv')"

      while IFS=$'\t' read -r -u 3 number head mergeable source; do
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
          case "$(give_tip "$source" "$head")" in
            moved)
              echo "#$number gets the tip of $branch"
              exit 0
              ;;
            changed) exit 0 ;;
            conflict) continue ;;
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
      description = "File with a Forgejo token that can push to the branches of pull requests, merge them and read their timeline.";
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
          StateDirectory = "forgejo-merge-queue-${name}";
          LoadCredential = [ "token:${cfg.tokenFile}" ];
          ExecStart = "${lib.getExe queue} ${
            lib.escapeShellArgs [
              "http://127.0.0.1:${toString forge.listenPort}/api/v1/repos/${forge.admin.username}/${name}"
              "http://127.0.0.1:${toString forge.listenPort}/${forge.admin.username}/${name}.git"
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
