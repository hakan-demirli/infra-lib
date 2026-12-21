# A fast-forward merge needs the tip of the target branch in the pull request.
# After a merge the other pull requests lack it, and Forgejo then cannot do the
# merge that their authors asked for. This gives the tip to one of them, the
# oldest: its checks run on what will land, and Forgejo merges it.
{ pkgs }:
pkgs.writeShellApplication {
  name = "update-next-pull-request";
  runtimeInputs = [
    pkgs.curl
    pkgs.jq
  ];
  text = ''
    api=$1
    token_file=$2
    branch=$3

    call() {
      curl --fail-with-body -sS -H "Authorization: token $(< "$token_file")" \
        -H "Content-Type: application/json" "$@"
    }

    # The author asked for the merge and did not take the request back.
    # Forgejo drops the request when it cannot do the fast-forward.
    wants_merge() {
      local page=1 last="" events
      while events="$(call "$api/issues/$1/timeline?limit=50&page=$page")" && [[ $(jq length <<< "$events") != 0 ]]; do
        last="$(jq -r --arg last "$last" '
          [.[] | .type | select(. == "pull_scheduled_merge" or . == "pull_cancel_scheduled_merge")]
          | last // $last' <<< "$events")"
        page=$((page + 1))
      done
      [[ $last == pull_scheduled_merge ]]
    }

    tip="$(call "$api/branches/$branch" | jq -er .commit.id)"
    behind="$(call "$api/pulls?state=open&sort=oldest&limit=50" | jq -r --arg branch "$branch" --arg tip "$tip" '
      .[] | select(.base.ref == $branch and .merge_base != $tip and (.draft | not)) | .number')"

    for number in $behind; do
      if ! wants_merge "$number"; then
        continue
      fi
      if ! call -X POST "$api/pulls/$number/update?style=rebase" > /dev/null; then
        echo "update-next-pull-request: #$number cannot take the tip of $branch"
        continue
      fi
      # Forgejo answers 409 when its request for the merge is still there.
      call -X POST "$api/pulls/$number/merge" -o /dev/null \
        -d '{"Do": "fast-forward-only", "merge_when_checks_succeed": true}' || true
      echo "update-next-pull-request: #$number has the tip of $branch"
      exit 0
    done
    echo "update-next-pull-request: no pull request waits for the tip of $branch"
  '';
}
