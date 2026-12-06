#!/usr/bin/env bash
# Drives bin/fm-pr-merge.sh (the real product) against disposable real git
# repositories with a PATH-level gh emulator standing in for GitHub.
set -u
. /tmp/fm-live/fixture-lib.sh
OUT=${OUT:-/tmp/fm-live/out}
RUNNER=${RUNNER:-run_pr_merge}
mkdir -p "$OUT"

pr_head() {  # pr_head <case_dir> <ref>
  printf '%s' "$(git -C "$case_dir/project" rev-parse "$2")" > "$case_dir/pr-head"
}

show() {  # show <case_dir> <label> <rc>
  local case_dir=$1 label=$2 rc=$3
  local guard=allowed merge=none
  grep -q 'brings upstream history the base branch does not contain\|could not check whether this pull request brings' \
    "$case_dir/stderr" && guard=refused
  [ -s "$case_dir/gh-merge-args" ] && merge="$(cat "$case_dir/gh-merge-args")"
  {
    echo "case: $label"
    echo "exit: $rc"
    echo "guard: $guard"
    echo "gh pr merge: $merge"
    echo "stale-vs-live upstream: $(git -C "$case_dir/project" rev-parse refs/remotes/upstream/main 2>/dev/null || echo none) / $(git -C "$case_dir/upstream.git" rev-parse refs/heads/main 2>/dev/null || echo none)"
    echo "--- product stderr (supervision banner omitted) ---"
    grep -v '^●' "$case_dir/stderr" || true
    echo
  } | tee "$OUT/$label.txt"
}

# ---------------------------------------------------------------- S1: F1
s1_first_parent_sync() {
  local label=s1-first-parent-upstream-sync case_dir p
  case_dir=$(new_case "$label"); p="$case_dir/project"
  printf 'fork\n' > "$p/fork.txt"; git -C "$p" add fork.txt; gi -C "$p" commit -qm 'fork advance'
  git -C "$p" push -q origin main:refs/heads/main
  git -C "$p" checkout -q -b upstream-side
  printf 'upstream\n' > "$p/upstream.txt"; git -C "$p" add upstream.txt; gi -C "$p" commit -qm 'upstream commit'
  git -C "$p" push -q upstream HEAD:refs/heads/main
  git -C "$p" fetch -q upstream
  git -C "$p" checkout -q -b pr-head upstream/main
  gi -C "$p" merge -q --no-ff origin/main -m 'merge fork base'
  git -C "$p" push -q origin pr-head
  pr_head "$case_dir" HEAD
  echo "oracle: head=$(git -C "$p" rev-parse HEAD) merge-base(head,upstream/main)=$(git -C "$p" merge-base HEAD upstream/main), base=$(git -C "$p" rev-parse origin/main)"
  local rc=0; $RUNNER "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  show "$case_dir" "$label" "$rc"
  [ "$RUNNER" = run_pr_merge ] || return 0
  # and the named fix: -- --merge is allowed
  local rc2=0; : > "$case_dir/gh-merge-args"
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 -- --merge \
    > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc2=$?
  echo "  -- --merge exit: $rc2; gh pr merge: $(cat "$case_dir/gh-merge-args" 2>/dev/null || echo none)" \
    | tee -a "$OUT/$label.txt"
}

# ---------------------------------------------------------------- S2: F2
s2_base_already_has() {
  local label=s2-base-already-contains-upstream case_dir p
  case_dir=$(new_case "$label"); p="$case_dir/project"
  local old_base; old_base=$(git -C "$p" rev-parse main)
  git -C "$p" checkout -q -b upstream-side "$old_base"
  printf 'upstream\n' > "$p/upstream.txt"; git -C "$p" add upstream.txt; gi -C "$p" commit -qm 'upstream commit'
  git -C "$p" push -q upstream HEAD:refs/heads/main
  git -C "$p" fetch -q upstream
  git -C "$p" checkout -q main
  gi -C "$p" merge -q --no-ff upstream-side -m 'sync upstream into fork main'
  git -C "$p" push -q origin main
  git -C "$p" checkout -q -b pr-head "$old_base"
  gi -C "$p" merge -q --no-ff upstream-side -m 'merge upstream into side branch'
  git -C "$p" push -q origin pr-head
  pr_head "$case_dir" HEAD
  echo "oracle: merge-base(head,upstream/main)=$(git -C "$p" merge-base HEAD upstream/main) is ancestor of base origin/main: $(git -C "$p" merge-base --is-ancestor "$(git -C "$p" merge-base HEAD upstream/main)" origin/main && echo yes || echo no)"
  local rc=0; run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  show "$case_dir" "$label" "$rc"
}

# ---------------------------------------------------------------- S3: F3 stale refs
s3_stale_refs() {
  local label=s3-stale-tracking-refs case_dir p
  case_dir=$(new_case "$label"); p="$case_dir/project"
  local base; base=$(git -C "$p" rev-parse main)
  git -C "$p" fetch -q upstream          # records refs/remotes/upstream/main and upstream/HEAD
  local upwork="$case_dir/upstream-work"
  git clone -q --no-local "$case_dir/upstream.git" "$upwork"
  printf 'upstream\n' > "$upwork/upstream.txt"; git -C "$upwork" add upstream.txt
  gi -C "$upwork" commit -qm 'upstream commit'
  git -C "$upwork" push -q origin main
  local live; live=$(git -C "$upwork" rev-parse HEAD)
  # make the project's tracking refs older than the live remote, like an unfetched checkout
  git -C "$p" fetch -q upstream main:refs/live/upstream-main
  git -C "$p" update-ref refs/remotes/upstream/main "$base"
  git -C "$p" update-ref refs/remotes/upstream/HEAD "$base" 2>/dev/null || true
  git -C "$p" checkout -q -b pr-head main
  gi -C "$p" merge -q --no-ff "$live" -m 'merge upstream'
  git -C "$p" push -q origin pr-head
  pr_head "$case_dir" HEAD
  echo "oracle: project refs/remotes/upstream/* = $(git -C "$p" for-each-ref --format='%(refname:lstrip=3)=%(objectname)' refs/remotes/upstream/ | tr '\n' ' '); live upstream main = $live"
  local rc=0; $RUNNER "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  show "$case_dir" "$label" "$rc"
}

# --------------------------------------- S3b: adversarial deleted tracked branch
s3b_deleted_branch() {
  local label=s3b-stale-ref-for-deleted-branch case_dir p
  case_dir=$(new_case "$label"); p="$case_dir/project"
  # a local tracking ref for a branch the remote has since deleted
  git -C "$p" push -q upstream HEAD:refs/heads/release
  git -C "$p" fetch -q upstream
  git -C "$p" push -q upstream :refs/heads/release   # the branch is deleted upstream
  git -C "$p" update-ref refs/remotes/upstream/release "$(git -C "$p" rev-parse main)"  # ...yet still tracked locally, as without prune
  local upwork="$case_dir/upstream-work"
  git clone -q --no-local "$case_dir/upstream.git" "$upwork"
  printf 'upstream\n' > "$upwork/upstream.txt"; git -C "$upwork" add upstream.txt
  gi -C "$upwork" commit -qm 'upstream commit'
  git -C "$upwork" push -q origin main
  local live; live=$(git -C "$upwork" rev-parse HEAD)
  git -C "$p" fetch -q upstream main:refs/live/upstream-main
  git -C "$p" checkout -q -b pr-head main
  gi -C "$p" merge -q --no-ff "$live" -m 'merge upstream'
  git -C "$p" push -q origin pr-head
  pr_head "$case_dir" HEAD
  echo "oracle: project tracking refs = $(git -C "$p" for-each-ref --format='%(refname:lstrip=3)=%(objectname)' refs/remotes/upstream/ | tr '\n' ' '); live upstream branches = $(git -C "$case_dir/upstream.git" for-each-ref --format='%(refname:lstrip=2)' refs/heads/ | tr '\n' ' ')"
  local rc=0; run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  show "$case_dir" "$label" "$rc"
}

# ---------------------------- S4: refspec scope (only tracked upstream branches)
s4_refspec_scope() {
  local label=s4-only-tracked-branches-fetched case_dir p upwork live
  case_dir=$(new_case "$label"); p="$case_dir/project"
  # operator tracks only main, as `git remote add -t main upstream` does
  git -C "$p" config --replace-all remote.upstream.fetch '+refs/heads/main:refs/remotes/upstream/main'
  git -C "$p" fetch -q upstream
  upwork="$case_dir/upstream-work"
  git clone -q --no-local "$case_dir/upstream.git" "$upwork"
  # an untracked release branch on the upstream remote, older than the head
  git -C "$upwork" checkout -q -b release
  printf 'release\n' > "$upwork/release.txt"; git -C "$upwork" add release.txt
  gi -C "$upwork" commit -qm 'release commit'
  live=$(git -C "$upwork" rev-parse HEAD)
  git -C "$upwork" push -q origin release
  git -C "$upwork" checkout -q main
  printf 'upstream\n' > "$upwork/upstream.txt"; git -C "$upwork" add upstream.txt
  gi -C "$upwork" commit -qm 'main commit'
  git -C "$upwork" push -q origin main
  git -C "$p" fetch -q upstream refs/heads/release:refs/live/release
  git -C "$p" checkout -q -b pr-head main
  gi -C "$p" merge -q --no-ff "$live" -m 'merge untracked release branch'
  git -C "$p" push -q origin pr-head
  pr_head "$case_dir" HEAD
  echo "oracle: remote.upstream.fetch = $(git -C "$p" config --get-all remote.upstream.fetch | tr '\n' ' '); merges untracked release $live"
  local rc=0
  ( cd "$p" && env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS GIT_TRACE="$case_dir/git-trace.log" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    FM_LIVE_CASE="$case_dir" HOME="$case_dir/user-home" PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-pr-merge.sh" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" ) || rc=$?
  show "$case_dir" "$label" "$rc"
  echo "  fetch command line the product ran: $(grep -o "fetch --quiet --no-tags.*" "$case_dir/git-trace.log" | head -2 | tr '\n' ' ')" \
    | tee -a "$OUT/$label.txt"
  echo "  inside its throwaway repo it fetched: $(grep -o 'refs/fm/upstream/[^^ ,]*' "$case_dir/git-trace.log" | sort -u | tr '\n' ' ')" \
    | tee -a "$OUT/$label.txt"
}

# ------------------------------------------------- S5: multiple merge bases
s5_multi_merge_base() {
  local label=s5-multi-merge-base case_dir p base up_side up_tip
  case_dir=$(new_case "$label"); p="$case_dir/project"
  git -C "$p" checkout -q -b upstream-side main
  printf 'upstream\n' > "$p/upstream.txt"; git -C "$p" add upstream.txt; gi -C "$p" commit -qm 'upstream commit'
  up_side=$(git -C "$p" rev-parse HEAD)
  git -C "$p" checkout -q main
  printf 'fork\n' > "$p/fork.txt"; git -C "$p" add fork.txt; gi -C "$p" commit -qm 'fork advance'
  base=$(git -C "$p" rev-parse HEAD)
  git -C "$p" push -q origin main
  git -C "$p" checkout -q -b upstream-tip upstream-side
  gi -C "$p" merge -q --no-ff main -m 'upstream merge'
  up_tip=$(git -C "$p" rev-parse HEAD)
  git -C "$p" push -q upstream upstream-tip:refs/heads/main
  git -C "$p" fetch -q upstream
  git -C "$p" checkout -q -b pr-head "$base"
  gi -C "$p" merge -q --no-ff upstream-side -m 'merge upstream into sync branch'
  git -C "$p" push -q origin pr-head
  pr_head "$case_dir" HEAD
  echo "oracle: merge bases of head and live upstream = $(git -C "$p" merge-base --all HEAD upstream/main | tr '\n' ' ')"
  local rc=0; run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  show "$case_dir" "$label" "$rc"
}

# --------------------------------------------- S6: fail closed on unreadable history
s6_unreadable_history() {
  local label=s6-unreadable-upstream-history case_dir p tree bogus
  case_dir=$(new_case "$label"); p="$case_dir/project"
  git -C "$p" checkout -q -b pr-head main
  printf 'pr\n' > "$p/pr.txt"; git -C "$p" add pr.txt; gi -C "$p" commit -qm 'pr commit'
  git -C "$p" push -q origin pr-head
  pr_head "$case_dir" HEAD
  tree=$(git -C "$p" write-tree)
  bogus=$(printf 'tree %s\nparent 1111111111111111111111111111111111111111\nauthor T <t@example.invalid> 0 +0000\ncommitter T <t@example.invalid> 0 +0000\n\nunreadable upstream\n' "$tree" \
    | git -C "$p" hash-object -t commit -w --stdin)
  git -C "$p" update-ref refs/remotes/upstream/main "$bogus"
  # no configured upstream remote (a stale checkout may still hold refs), so the
  # local refs are what gets compared
  git -C "$p" config --unset-all remote.upstream.url
  git -C "$p" config --unset-all remote.upstream.fetch
  echo "oracle: refs/remotes/upstream/main=$bogus has a missing parent; git merge-base --is-ancestor exit=$(git -C "$p" merge-base --is-ancestor "$bogus" HEAD >/dev/null 2>&1; echo $?)"
  local rc=0; run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  show "$case_dir" "$label" "$rc"
}

# ------------------------------------ S8: broken upstream remote must refuse
s8_broken_upstream_remote() {
  local label=s8-unfetchable-upstream-remote case_dir p
  case_dir=$(new_case "$label"); p="$case_dir/project"
  git -C "$p" fetch -q upstream
  git -C "$p" remote set-url upstream "$case_dir/not-a-remote.git"   # nothing to fetch from
  git -C "$p" checkout -q -b pr-head main
  printf 'pr\n' > "$p/pr.txt"; git -C "$p" add pr.txt; gi -C "$p" commit -qm 'pr commit'
  git -C "$p" push -q origin pr-head
  pr_head "$case_dir" HEAD
  echo "oracle: upstream url = $(git -C "$p" remote get-url upstream) resolves: $( [ -d "$case_dir/not-a-remote.git" ] && echo yes || echo no ); stale refs/remotes/upstream/main=$(git -C "$p" rev-parse refs/remotes/upstream/main)"
  local rc=0; run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  show "$case_dir" "$label" "$rc"
}

# --------------------------------------------- S7: no upstream source steps aside
s7_no_upstream_source() {
  local label=s7-no-upstream-source-steps-aside case_dir p
  case_dir=$(new_case "$label"); p="$case_dir/project"
  git -C "$p" remote remove upstream
  git -C "$p" for-each-ref --format='%(refname)' refs/remotes/upstream/ refs/heads/upstream/ | while read -r r; do
    [ -n "$r" ] && git -C "$p" update-ref -d "$r"
  done
  git -C "$p" checkout -q -b pr-head main
  printf 'pr\n' > "$p/pr.txt"; git -C "$p" add pr.txt; gi -C "$p" commit -qm 'pr commit'
  git -C "$p" push -q origin pr-head
  pr_head "$case_dir" HEAD
  echo "oracle: upstream remote=$(git -C "$p" remote get-url upstream 2>/dev/null || echo none) upstream refs=$(git -C "$p" for-each-ref refs/remotes/upstream/ refs/heads/upstream/ | wc -l)"
  local rc=0; run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  show "$case_dir" "$label" "$rc"
}

for f in "$@"; do "$f"; done
