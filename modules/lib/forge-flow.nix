{ lib, nixbot }:
{
  pkgs,
  primaryRepo,
  bot,
  update,
}:
let
  source = import ./nixbot-source.nix { inherit nixbot; } pkgs;
  effects = import "${source}/herculesCI/effects-lib.nix" { inherit pkgs; };
  updateNextPullRequest = import ./update-next-pull-request.nix { inherit pkgs; };

  # After a merge the other pull requests cannot fast-forward. One of them
  # gets the new tip, its checks run again, and its merge starts this effect
  # for the next one.
  update-next-pull-request = effects.mkEffect {
    name = "update-next-pull-request";
    checkout = true;
    lock = "update-next-pull-request";
    secretsMap.token.type = "GitToken";
    inputs = [
      pkgs.git
      pkgs.jq
    ];
    effectScript = ''
      set -euo pipefail
      origin=$(git remote get-url origin)
      origin=''${origin%.git}
      address=''${origin#*://}
      address=''${address#*@}
      umask 077
      readSecretString token .token > token
      ${lib.getExe updateNextPullRequest} \
        "''${origin%%://*}://''${address%%/*}/api/v1/repos/''${address#*/}" token unstable
    '';
  };

  # automatic merges the lock update once its checks pass; manual leaves it for review.
  merge =
    update.merge or (throw "mkForgeFlow: update.merge is required: \"automatic\" or \"manual\"");
  autoMergeMethod =
    {
      automatic = "fast-forward-only";
      manual = null;
    }
    .${merge}
      or (throw "mkForgeFlow: update.merge must be \"automatic\" or \"manual\", not ${builtins.toJSON merge}");
in
{
  onPush.default.outputs.effects = lib.optionalAttrs (primaryRepo.branch == "unstable") {
    inherit update-next-pull-request;

    promote-main = effects.mkEffect {
      name = "promote-main";
      checkout = true;
      lock = "promote-main";
      inputs = [ pkgs.git ];
      effectScript = ''
        set -euo pipefail
        candidate=${primaryRepo.rev}
        main=$(git ls-remote --exit-code origin refs/heads/main | cut -f1)
        unstable=$(git ls-remote --exit-code origin refs/heads/unstable | cut -f1)
        git fetch --quiet --no-tags origin "$main" "$unstable"
        if git merge-base --is-ancestor "$candidate" "$main"; then
          echo "$candidate is already on main"
          exit 0
        fi
        git merge-base --is-ancestor "$main" "$candidate"
        git merge-base --is-ancestor "$candidate" "$unstable"
        git push origin "$candidate:refs/heads/main"
      '';
    };

    # Forgejo deletes a merged head branch only when the merge request asks for it.
    prune-merged-branches = effects.mkEffect {
      name = "prune-merged-branches";
      checkout = true;
      lock = "prune-merged-branches";
      inputs = [ pkgs.git ];
      effectScript = ''
        set -euo pipefail
        git fetch --quiet --prune --no-tags origin '+refs/heads/*:refs/remotes/origin/*'
        git for-each-ref --merged refs/remotes/origin/unstable \
          --format='%(refname:lstrip=3) %(objectname)' refs/remotes/origin |
          while read -r branch rev; do
            case $branch in
              HEAD | main | unstable) continue ;;
            esac
            echo "deleting merged branch $branch"
            git push --force-with-lease="refs/heads/$branch:$rev" origin ":refs/heads/$branch" ||
              echo "branch $branch moved; keeping it"
          done
      '';
    };
  };

  # A pull request that failed its checks after it got the tip starts no merge.
  # The others wait at most an hour for this run.
  onSchedule.update-next-pull-request = {
    when.minute = 30;
    outputs.effects = { inherit update-next-pull-request; };
  };

  onSchedule.update-flake-inputs = {
    when = removeAttrs update [ "merge" ];
    outputs.effects.update =
      (effects.flakeUpdate {
        forgeType = "gitea";
        updateBranch = "automation/update-flake-inputs";
        # Each run starts over from the channel instead of reusing a stale branch.
        baseMergeBranch = "unstable";
        baseMergeMethod = "reset";
        inherit autoMergeMethod;
        pullRequestTitle = "chore: update flake inputs";
        commitSummary = "chore: update flake inputs";
      }).overrideAttrs
        {
          GIT_AUTHOR_NAME = bot.name;
          GIT_AUTHOR_EMAIL = bot.email;
          GIT_COMMITTER_NAME = bot.name;
          GIT_COMMITTER_EMAIL = bot.email;
        };
  };
}
