#!/usr/bin/env bash
# Independent live-validation fixture library for the fm-pr-merge upstream guard.
# Builds disposable real git repos (origin + upstream bare remotes) and a
# PATH-level gh emulator that stands in for GitHub, not for the product.
set -u
ROOT={run-worktree}
LIVE_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-cases.XXXXXX")

gi() { git -c user.name=T -c user.email=t@example.invalid "$@"; }

# new_case <name>: case dir with origin/upstream bare remotes and a project repo.
new_case() {
  local name=$1 case_dir
  case_dir="$LIVE_TMP/$name"
  mkdir -p "$case_dir/state" "$case_dir/home/data" "$case_dir/home/config" "$case_dir/fakebin" "$case_dir/wt"
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/origin.git" symbolic-ref HEAD refs/heads/main
  git init -q --bare "$case_dir/upstream.git"
  git -C "$case_dir/upstream.git" symbolic-ref HEAD refs/heads/main
  git init -q "$case_dir/project"
  git -C "$case_dir/project" symbolic-ref HEAD refs/heads/main
  printf 'base\n' > "$case_dir/project/base.txt"
  git -C "$case_dir/project" add base.txt
  gi -C "$case_dir/project" commit -qm 'base commit'
  git -C "$case_dir/project" remote add origin "$case_dir/origin.git"
  git -C "$case_dir/project" remote add upstream "$case_dir/upstream.git"
  git -C "$case_dir/project" push -q origin main
  git -C "$case_dir/project" push -q upstream main
  git -C "$case_dir/project" branch -q --set-upstream-to=origin/main main
  printf '%s\n' "window=fm-task-x1" "worktree=$case_dir/wt" "project=$case_dir/project" \
    "kind=ship" "mode=no-mistakes" > "$case_dir/state/task-x1.meta"
  printf '' > "$case_dir/home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$case_dir/home/data/backlog.md"
  write_gh "$case_dir"
  printf '%s\n' "$case_dir"
}

# write_gh <case_dir>: PATH-level GitHub emulator (stands in for the forge, not
# the product). Reads this PR's head/base from files in the case dir and logs
# every call it gets.
write_gh() {
  local case_dir=$1
  cat > "$case_dir/fakebin/gh" <<'GH'
#!/usr/bin/env bash
case_dir=${FM_LIVE_CASE:?}
printf '%s\n' "$*" >> "$case_dir/gh.log"
case "${1:-} ${2:-}" in
  "pr view")
    case " $* " in
      *statusCheckRollup*)
        head=$(cat "$case_dir/pr-head")
        printf '{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefOid":"%s","baseRefName":"main","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]}\n' "$head"
        exit 0 ;;
      *headRefOid*)
        cat "$case_dir/pr-head"; exit 0 ;;
      *state*)
        printf '{"state":"OPEN"}\n'; exit 0 ;;
    esac
    exit 0 ;;
  "pr merge")
    printf '%s\n' "$*" > "$case_dir/gh-merge-args"
    echo merged
    exit 0 ;;
  "pr checks")
    exit 0 ;;
  api*)
    case " $* " in
      *" --paginate "*rules/branches/*|*" rules/branches/"*|*" --paginate "*rules/branches/*)
        printf '[{"type":"deletion"}]\n'; exit 0 ;;
      *"/branches/"*)
        printf '{"name":"main","protected":false,"protection":{"enabled":false,"required_status_checks":{"enforcement_level":"off","contexts":[],"checks":[]}}}\n'
        exit 0 ;;
    esac
    exit 1 ;;
esac
exit 0
GH
  chmod +x "$case_dir/fakebin/gh"
  cp "$case_dir/fakebin/gh" "$case_dir/fakebin/gh-axi"
}

run_pr_merge() {
  local case_dir=$1; shift
  ( cd "$case_dir/project" && \
    env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS \
    FM_ROOT_OVERRIDE="$ROOT" \
    FM_HOME="$case_dir/home" \
    FM_STATE_OVERRIDE="$case_dir/state" \
    FM_LIVE_CASE="$case_dir" \
    HOME="$case_dir/user-home" \
    PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-pr-merge.sh" "$@" )
}

# The same drive, against the pre-change product at base commit b361f0b, copied
# outside the worktree; a regression oracle proving the fixture fails before the
# fix.
run_pr_merge_old() {
  local case_dir=$1; shift
  ( cd "$case_dir/project" && \
    env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    FM_LIVE_CASE="$case_dir" HOME="$case_dir/user-home" PATH="$case_dir/fakebin:$PATH" \
    /tmp/fm-live/old/bin/fm-pr-merge.sh "$@" )
}

teardown() { rm -rf "$LIVE_TMP"; }
