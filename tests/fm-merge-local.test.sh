#!/usr/bin/env bash
# Local-only landing must use the durable done head, including across races.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$ROOT/bin/fm-dod-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-merge-local)
fm_git_identity fmtest fmtest@example.invalid

make_case() {
  local name=$1 seed=${2-}
  CASE="$TMP_ROOT/$name"
  PROJ="$CASE/project"
  WT="$CASE/worker"
  HOME_DIR="$CASE/home"
  META="$HOME_DIR/state/local-task.meta"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" "$HOME_DIR/bin"
  printf '#!/bin/sh\nexit 0\n' > "$HOME_DIR/bin/fm-guard.sh"
  chmod +x "$HOME_DIR/bin/fm-guard.sh"
  fm_git_init_commit "$PROJ"
  [ -z "$seed" ] || "$seed" "$PROJ"
  fm_git_add_origin "$PROJ" "$PROJ.origin.git"
  git -C "$PROJ" worktree add --quiet -b fm/local-task "$WT"
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  printf 'approved X\n' > "$WT/approved.txt"
  git -C "$WT" add approved.txt
  git -C "$WT" commit -q -m X
  X=$(git -C "$WT" rev-parse HEAD)
  printf 'kind=ship\nmode=local-only\nbranch=fm/local-task\nproject=%s\nworktree=%s\nspawn_gen=fixture-1\n' \
    "$PROJ" "$WT" > "$META"
  fm_test_review_loop_clean "$HOME_DIR/state" local-task
}

# seed_gitignore <repo>: commit a top-level .gitignore ignoring data/ in the
# base commit, so the checkout stays clean and the ship branch starts from it.
seed_gitignore() {
  printf 'data/\n' > "$1/.gitignore"
  git -C "$1" add .gitignore
  git -C "$1" commit -q -m gitignore
}

record_done() {
  FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
    'done [at=1790000000]: ready in branch fm/local-task' \
    "$HOME_DIR/state" local-task "$META"
}

land() {
  local task=local-task
  [ "$#" -eq 0 ] || task=$1
  FM_ROOT_OVERRIDE="$HOME_DIR" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    bash "${MERGE_SCRIPT:-$ROOT/bin/fm-merge-local.sh}" "$task"
}

assert_refused() {
  local out rc=0
  out=$(land 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "landing unexpectedly succeeded: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'refusal moved main'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'refusal left a dirty checkout'
  [ ! -e "$PROJ/approved.txt" ] || fail 'refusal left approved files behind'
}

test_branch_advance_does_not_change_approval() {
  make_case advanced
  record_done || fail 'done head was not accepted'
  git -C "$WT" commit -q --allow-empty -m Y
  assert_refused
  # Re-reading the old done report must not silently approve Y.
  record_done >/dev/null 2>&1 && fail 'stale done report was rebound to Y'
  git -C "$WT" reset -q --hard "$X"
  land >/dev/null || fail 'approved X did not land'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'landing did not use X'
  [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'landing did not update the checkout'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'landing left a dirty checkout'
  pass 'branch advance refuses, and restoring the reported X lands exactly X'
}

test_missing_and_malformed_head_refuse() {
  local value
  for value in missing empty abbreviated expression duplicate; do
    make_case "$value"
    case "$value" in
      missing) ;;
      empty) printf 'local_done_head=\n' >> "$META" ;;
      abbreviated) printf 'local_done_head=%s\n' "${X:0:8}" >> "$META" ;;
      expression) printf 'local_done_head=refs/heads/fm/local-task\n' >> "$META" ;;
      duplicate) printf 'local_done_head=%s\nlocal_done_head=%s\n' "$X" "$X" >> "$META" ;;
    esac
    assert_refused
  done
  pass 'missing, malformed and ambiguous done heads refuse without moving main'
}

# A Git shim moves the branch inside the final ref-changing Git invocation.
# It is a scheduling seam only: every Git operation still uses the real binary.
test_change_after_hold_check_refuses() {
  local real_git out rc
  real_git=$(command -v git)
  make_case race-branch
  record_done || fail 'race fixture done was not accepted'
  git -C "$WT" commit -q --allow-empty -m Y
  Y=$(git -C "$WT" rev-parse HEAD)
  git -C "$WT" reset -q --hard "$X"
  mkdir -p "$CASE/fakebin"
  cat > "$CASE/fakebin/git" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *' merge --ff-only '*|*' update-ref '*' --stdin')
    "$REAL_GIT" -C "$RACE_PROJ" update-ref refs/heads/fm/local-task "$RACE_Y" || exit $?
    printf 'moved\n' > "$RACE_MARKER"
    ;;
esac
exec "$REAL_GIT" "$@"
SH
  chmod +x "$CASE/fakebin/git"
  rc=0
  out=$(PATH="$CASE/fakebin:$PATH" REAL_GIT="$real_git" RACE_MARKER="$CASE/moved" \
    RACE_PROJ="$PROJ" RACE_Y="$Y" land 2>&1) || rc=$?
  [ -f "$CASE/moved" ] || fail 'branch race was not exercised'
  [ "$(git -C "$PROJ" rev-parse refs/heads/fm/local-task)" = "$Y" ] || fail 'worker branch did not move'
  [ "$rc" -ne 0 ] || fail "branch race unexpectedly landed: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'branch race moved main'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'branch race left a dirty checkout'
  [ ! -e "$PROJ/approved.txt" ] || fail 'branch race left approved files behind'
  pass 'a branch move inside the final Git invocation refuses without changing main or its checkout'
}

test_diverged_default_refuses() {
  make_case diverged
  record_done || fail 'diverged fixture done was not accepted'
  git -C "$PROJ" commit -q --allow-empty -m diverged
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  assert_refused
  pass 'a diverged default branch refuses without changing main or its checkout'
}

test_change_during_approval_check_refuses() {
  local mode out rc
  for mode in branch approval; do
    make_case "approval-$mode"
    record_done || fail 'approval race fixture done was not accepted'
    git -C "$WT" commit -q --allow-empty -m Y
    Y=$(git -C "$WT" rev-parse HEAD)
    git -C "$WT" reset -q --hard "$X"
    cp -R "$ROOT/bin" "$CASE/toolbin"
    cat > "$CASE/toolbin/fm-captain-hold.sh" <<'SH'
#!/usr/bin/env bash
if [ "$RACE_MODE" = branch ]; then
  git -C "$RACE_PROJ" update-ref refs/heads/fm/local-task "$RACE_Y"
else
  printf 'local_done_head=%s\n' "$RACE_Y" >> "$RACE_META"
fi
exit 3
SH
    rc=0
    out=$(MERGE_SCRIPT="$CASE/toolbin/fm-merge-local.sh" RACE_MODE="$mode" \
      RACE_PROJ="$PROJ" RACE_Y="$Y" RACE_META="$META" land 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "approval race succeeded: $out"
    [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'approval race moved main'
  done
  pass 'approval and branch changes during the hold read refuse without moving main'
}

test_snapshot_cannot_pin_a_replacement_task() {
  local captured
  make_case stale-snapshot
  captured="$CASE/local-task.meta"
  cp "$META" "$captured"
  printf 'spawn_gen=replacement\n' >> "$META"
  FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
    'done: ready' "$HOME_DIR/state" local-task "$captured" >/dev/null 2>&1 \
    && fail 'a stale snapshot pinned a replacement task'
  assert_no_regex '^local_done_head=' "$META" 'stale snapshot changed live readiness'
  pass 'captured metadata cannot pin a replacement task generation'
}

test_done_recording_preserves_caller_locks() {
  local caller
  for caller in ledger teardown; do
    make_case "locked-$caller"
    (
      local FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state"
      # shellcheck source=bin/fm-wake-lib.sh
      . "$ROOT/bin/fm-wake-lib.sh"
      local lock control='' owner
      lock=$(fm_meta_lock_path "$META") || exit 1
      if [ "$caller" = teardown ]; then
        control="$HOME_DIR/state/.control-local-task.lock"
        fm_lock_try_acquire "$control" || exit 1
      fi
      fm_lock_try_acquire "$lock" || exit 1
      fm_current_pid owner || exit 1
      trap 'fm_lock_release "$lock"; [ -z "$control" ] || fm_lock_release "$control"' EXIT
      FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
        'done: ready' "$HOME_DIR/state" local-task "$META" meta-locked || exit 1
      [ "$(fm_dod_local_done_head "$META")" = "$X" ] || exit 1
      FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
        'done: ready again' "$HOME_DIR/state" local-task "$META" meta-locked || exit 1
      git -C "$WT" commit -q --allow-empty -m Y || exit 1
      if FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
        'done: changed' "$HOME_DIR/state" local-task "$META" meta-locked >/dev/null; then
        exit 1
      fi
      [ "$(fm_dod_local_done_head "$META")" = "$X" ] || exit 1
      [ "$(cat "$lock/pid")" = "$owner" ] || exit 1
      [ -z "$control" ] || [ "$(cat "$control/pid")" = "$owner" ] || exit 1
    ) || fail "$caller: done recording failed or changed the caller's locks"
  done
  pass 'ledger and teardown record the first done head without reacquiring or releasing caller locks'
}

test_two_tasks_cannot_undo_a_same_tree_landing() {
  local real_git real_sleep other first_pid second_pid first_rc=0 second_rc=0 i project_lock
  make_case same-tree
  record_done || fail 'first task readiness was not accepted'
  other=$(printf 'second task\n' | git -C "$PROJ" commit-tree "$X^{tree}" -p "$BASE")
  git -C "$PROJ" update-ref refs/heads/fm/other-task "$other"
  printf 'kind=ship\nmode=local-only\nbranch=fm/other-task\nproject=%s\nspawn_gen=fixture-2\nlocal_done_head=%s\n' \
    "$PROJ" "$other" > "$HOME_DIR/state/other-task.meta"
  [ "$other" != "$X" ] || fail 'same-tree commits were not distinct'
  [ "$(git -C "$PROJ" rev-parse "$other^{tree}")" = "$(git -C "$PROJ" rev-parse "$X^{tree}")" ] \
    || fail 'the two approved commits have different trees'
  real_git=$(command -v git)
  real_sleep=$(command -v sleep)
  project_lock="$(git -C "$PROJ" rev-parse --absolute-git-dir)/fm-local-landing.lock"
  mkdir -p "$CASE/fakebin"
  cat > "$CASE/fakebin/git" <<'SH'
#!/usr/bin/env bash
wait_for() {
  local i=0
  while [ ! -f "$RACE_DIR/$1" ] && [ "$i" -lt 600 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -f "$RACE_DIR/$1" ]
}
case "$*" in
  *' read-tree -m -u '*)
    if [ ! -f "$RACE_DIR/$RACE_ROLE.staged" ]; then
      : > "$RACE_DIR/$RACE_ROLE.ready"
      if [ "$RACE_ROLE" = first ]; then
        wait_for release-first || exit 90
      else
        wait_for first.staged || exit 91
      fi
      "$REAL_GIT" "$@" || exit $?
      : > "$RACE_DIR/$RACE_ROLE.staged"
      exit 0
    fi
    ;;
  *' update-ref '*' --stdin')
    if [ "$RACE_ROLE" = first ]; then
      if [ -f "$RACE_DIR/second.ready" ]; then
        wait_for second.staged || exit 92
      fi
    else
      wait_for first.updated || exit 93
    fi
    "$REAL_GIT" "$@" || exit $?
    : > "$RACE_DIR/$RACE_ROLE.updated"
    exit 0
    ;;
esac
exec "$REAL_GIT" "$@"
SH
  cat > "$CASE/fakebin/sleep" <<'SH'
#!/usr/bin/env bash
if [ "$RACE_ROLE" = second ] && [ -d "$RACE_PROJECT_LOCK" ] \
  && [ -d "$RACE_CONTROL_LOCK" ] && [ ! -f "$RACE_DIR/second.ready" ]; then
  : > "$RACE_DIR/second.waiting"
fi
exec "$REAL_SLEEP" "$@"
SH
  chmod +x "$CASE/fakebin/git" "$CASE/fakebin/sleep"
  (
    first_pid='' second_pid=''
    trap ': > "$CASE/release-first"; [ -z "$first_pid" ] || { kill "$first_pid" 2>/dev/null || true; wait "$first_pid" 2>/dev/null || true; }; [ -z "$second_pid" ] || { kill "$second_pid" 2>/dev/null || true; wait "$second_pid" 2>/dev/null || true; }' EXIT
    PATH="$CASE/fakebin:$PATH" REAL_GIT="$real_git" REAL_SLEEP="$real_sleep" RACE_DIR="$CASE" RACE_ROLE=first \
      RACE_PROJECT_LOCK="$project_lock" RACE_CONTROL_LOCK="$HOME_DIR/state/.control-other-task.lock" \
      land > "$CASE/first.out" 2>&1 &
    # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
    first_pid=$!
    i=0
    while [ ! -f "$CASE/first.ready" ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
    [ -f "$CASE/first.ready" ] || fail 'first landing never reached its checkout update'
    PATH="$CASE/fakebin:$PATH" REAL_GIT="$real_git" REAL_SLEEP="$real_sleep" RACE_DIR="$CASE" RACE_ROLE=second \
      RACE_PROJECT_LOCK="$project_lock" RACE_CONTROL_LOCK="$HOME_DIR/state/.control-other-task.lock" \
      land other-task > "$CASE/second.out" 2>&1 &
    # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
    second_pid=$!
    i=0
    while [ "$i" -lt 300 ]; do
      [ ! -f "$CASE/second.ready" ] || break
      if [ -f "$CASE/second.waiting" ]; then
        [ -d "$project_lock" ] || fail 'the contended project lock disappeared'
        kill -0 "$second_pid" 2>/dev/null || fail 'second landing exited before contending'
        break
      fi
      sleep 0.1
      i=$((i + 1))
    done
    [ "$i" -lt 300 ] || fail 'second landing neither prepared nor contended for the checkout'
    : > "$CASE/release-first"
    wait "$first_pid" || first_rc=$?
    wait "$second_pid" || second_rc=$?
    first_pid='' second_pid=''
    [ "$first_rc" -eq 0 ] || fail "first landing failed: $(cat "$CASE/first.out")"
    [ "$second_rc" -ne 0 ] || fail "second landing unexpectedly succeeded: $(cat "$CASE/second.out")"
    [ -f "$CASE/first.updated" ] || fail 'the first ref transaction did not run'
    if [ -f "$CASE/second.ready" ]; then
      [ -f "$CASE/second.staged" ] || fail 'the competing checkout was never staged'
    fi
    [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'the competing task moved the landed head'
    [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'the competing task reverted the landed files'
    [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'the competing task dirtied the landed checkout'
  ) || fail 'two-task same-tree landing corrupted the first result'
  pass 'two approved tasks with the same tree cannot roll back a successful landing'
}

test_tracked_gitignored_path_refuses_before_main_moves() {
  local out rc=0
  make_case gitignored-tracked seed_gitignore
  mkdir -p "$WT/data"
  printf 'leak\n' > "$WT/data/leak.md"
  git -C "$WT" add -f data/leak.md
  git -C "$WT" commit -q -m tracked-ignored
  record_done || fail 'gitignored fixture done was not accepted'
  out=$(land 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "gitignored path landed unexpectedly: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'refusal moved main'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'refusal left a dirty checkout'
  [ ! -e "$PROJ/approved.txt" ] || fail 'refusal landed approved files'
  grep -F -- 'data/leak.md' <<< "$out" >/dev/null || fail 'refusal did not name the offending gitignored path'
  pass 'a force-tracked path under an ignored top-level entry refuses landing before main moves'
}

test_ignored_gitlink_refuses() {
  local out rc=0
  make_case gitignore-gitlink
  printf 'vendor/\n' > "$WT/.gitignore"
  git -C "$WT" add .gitignore
  git -C "$WT" update-index --add --cacheinfo "160000,$BASE,vendor"
  mkdir "$WT/vendor"
  advance_branch
  git -C "$PROJ" config diff.ignoreSubmodules all
  out=$(land 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "an ignored submodule landed: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'refusal moved main'
  grep -F -- '- vendor (.gitignore:1: vendor/)' <<< "$out" >/dev/null || fail "refusal did not name the submodule: $out"
  pass 'a submodule under a directory-only rule refuses landing'
}

# A gitlink whose path cannot be created under the scratch rules directory
# (here a name past the filesystem's per-component limit) must still refuse,
# and must say why instead of exiting with no stderr.
test_unmaterializable_gitlink_refuses_with_a_diagnostic() {
  local out rc=0 name
  name=$(printf 'v%.0s' $(seq 1 300))
  make_case gitignore-gitlink-unmaterializable
  printf '%s/\n' "$name" > "$WT/.gitignore"
  git -C "$WT" add .gitignore
  git -C "$WT" update-index --add --cacheinfo "160000,$BASE,$name"
  git -C "$WT" config diff.ignoreSubmodules all
  advance_branch
  out=$(land 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "an unmaterializable submodule landed: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'refusal moved main'
  grep -F -- "could not materialize submodule $name" <<< "$out" >/dev/null \
    || fail "no diagnostic for a failed submodule materialization: $out"
  pass 'a submodule that cannot be materialized refuses landing with a diagnostic'
}

seed_tracked_ignored() {
  seed_gitignore "$1"
  mkdir -p "$1/data"
  printf 'old\n' > "$1/data/old.md"
  git -C "$1" add -f data/old.md
  git -C "$1" commit -q -m tracked-old
}

# advance_branch: commit the worker's staged change as the head to be landed.
advance_branch() {
  git -C "$WT" commit -q -m change
  X=$(git -C "$WT" rev-parse HEAD)
  record_done || fail 'done was not accepted'
}

test_removing_a_tracked_ignored_path_lands() {
  make_case gitignore-removal seed_tracked_ignored
  git -C "$WT" rm -q data/old.md
  advance_branch
  land >/dev/null || fail 'removing a tracked ignored file was refused'
  [ ! -e "$PROJ/data/old.md" ] || fail 'removal did not land'
  pass 'removing a tracked ignored file lands'
}

test_untouched_tracked_ignored_path_lands() {
  make_case gitignore-untouched seed_tracked_ignored
  printf 'new\n' > "$WT/other.txt"
  git -C "$WT" add other.txt
  advance_branch
  land >/dev/null || fail 'an untouched tracked ignored file refused landing'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'landing did not use X'
  pass 'an untouched tracked ignored file does not refuse landing'
}

test_rules_added_by_the_branch_apply() {
  local out rc=0
  make_case gitignore-branch-rule
  printf 'secrets/\n' > "$WT/.gitignore"
  mkdir -p "$WT/secrets"
  printf 'k\n' > "$WT/secrets/key"
  git -C "$WT" add -f .gitignore secrets/key
  advance_branch
  out=$(land 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "branch-added rule was not applied: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'refusal moved main'
  grep -F -- 'secrets/key' <<< "$out" >/dev/null || fail 'refusal did not name the path'
  pass 'rules committed in the landing head apply'
}

test_local_exclude_entries_do_not_refuse() {
  make_case gitignore-info-exclude seed_gitignore
  printf 'CLAUDE.local.md\n' >> "$PROJ/.git/info/exclude"
  printf 'x\n' > "$WT/CLAUDE.local.md"
  git -C "$WT" add -f CLAUDE.local.md
  advance_branch
  land >/dev/null || fail 'an info/exclude entry refused landing'
  pass 'info/exclude entries do not refuse landing'
}

test_nested_gitignore_rules_do_not_refuse() {
  make_case gitignore-nested seed_gitignore
  mkdir -p "$WT/vendor/lib"
  printf '*.snap\n' > "$WT/vendor/lib/.gitignore"
  printf 's\n' > "$WT/vendor/lib/a.snap"
  git -C "$WT" add -f vendor/lib/.gitignore vendor/lib/a.snap
  advance_branch
  land >/dev/null || fail 'a nested .gitignore rule refused landing'
  pass 'only the root .gitignore refuses landing'
}

test_case_folding_does_not_decide_rules() {
  make_case gitignore-case
  printf 'docs/\n' > "$WT/.gitignore"
  mkdir -p "$WT/Docs"
  printf 'x\n' > "$WT/Docs/index.md"
  git -C "$WT" add -f .gitignore Docs/index.md
  advance_branch
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.ignorecase GIT_CONFIG_VALUE_0=true \
    land >/dev/null || fail 'core.ignorecase folded a case-sensitive rule'
  pass 'the head rules are evaluated case-sensitively on every host'
}

test_scratch_creation_is_skipped_without_rules_and_fails_loudly() {
  local out rc=0 real_mktemp
  real_mktemp=$(command -v mktemp)
  make_case gitignore-scratch-failure seed_gitignore
  record_done || fail 'scratch-failure done was not accepted'
  mkdir -p "$CASE/fakebin"
  cat > "$CASE/fakebin/mktemp" <<SH
#!/usr/bin/env bash
case " \$* " in *fm-gitignore.*) exit 1 ;; esac
exec "$real_mktemp" "\$@"
SH
  chmod +x "$CASE/fakebin/mktemp"
  out=$(PATH="$CASE/fakebin:$PATH" land 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a failed scratch creation landed: $out"
  grep -F -- 'could not create a scratch repository' <<< "$out" >/dev/null \
    || fail "no diagnostic for a failed scratch creation: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'a failed scratch creation moved main'

  make_case gitignore-no-scratch
  record_done || fail 'no-scratch done was not accepted'
  mkdir -p "$CASE/fakebin"
  cat > "$CASE/fakebin/mktemp" <<SH
#!/usr/bin/env bash
case " \$* " in *fm-gitignore.*) exit 1 ;; esac
exec "$real_mktemp" "\$@"
SH
  chmod +x "$CASE/fakebin/mktemp"
  PATH="$CASE/fakebin:$PATH" land >/dev/null \
    || fail 'a project with no .gitignore needed a scratch repository'
  pass 'a missing root .gitignore skips scratch creation and a failed scratch creation refuses with a diagnostic'
}

# A git on PATH that fails the one read named by FM_TEST_GIT_FAIL.
test_unreadable_rules_or_path_list_refuses() {
  local read out rc real_git
  real_git=$(command -v git)
  for read in --diff-filter=d 'cat-file blob' 'ls-tree -r'; do
    make_case "gitignore-unreadable-${read//[^a-z]/}" seed_gitignore
    record_done || fail 'unreadable-read done was not accepted'
    mkdir -p "$CASE/fakebin"
    cat > "$CASE/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in *" \$FM_TEST_GIT_FAIL "*) exit 128 ;; esac
exec "$real_git" "\$@"
SH
    chmod +x "$CASE/fakebin/git"
    rc=0
    out=$(export PATH="$CASE/fakebin:$PATH" FM_TEST_GIT_FAIL="$read"; land 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "a failed $read landed: $out"
    grep -F -- 'merge refused: could not read' <<< "$out" >/dev/null || fail "no diagnostic for $read: $out"
    [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail "a failed $read moved main"
  done
  pass 'a failed rules, path-list or head-tree read refuses landing'
}

test_clean_path_lands_on_project_with_gitignore() {
  make_case gitignore-clean seed_gitignore
  record_done || fail 'gitignore-clean done was not accepted'
  land >/dev/null || fail 'a non-ignored path did not land on a gitignored project'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'landing did not use X'
  [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'landing did not update the checkout'
  pass 'a non-ignored path still lands on a project that ignores a top-level entry'
}

test_project_without_gitignore_lands_cleanly() {
  make_case no-gitignore
  record_done || fail 'no-gitignore done was not accepted'
  land >/dev/null || fail 'a project without a .gitignore did not land cleanly'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'landing did not use X'
  [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'landing did not update the checkout'
  pass 'a project with no .gitignore is unaffected by the path guard'
}

# The always-on review loop gates local landing of a ship task until an
# independent reviewer's clean round is recorded through the public command.
test_review_loop_gates_landing() {
  local out
  make_case review-loop
  record_done || fail 'review-loop done was not accepted'
  printf 'harness=opencode\nmodel=deepseek-v4\n' >> "$META"
  rm -f "$HOME_DIR/state/local-task.review-loop"
  out=$(land 2>&1) && fail "a ship task with no review round landed: $out"
  assert_contains "$out" 'no independent review round recorded' \
    'the refusal did not name the missing review round'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'the review-loop refusal moved main'
  printf 'kind=scout\nproject=%s\nharness=claude\nmodel=opus\n' "$PROJ" > "$HOME_DIR/state/rev.meta"
  mkdir -p "$HOME_DIR/data/rev"
  printf 'verdict: ship\nreviewed-head: %s\ncoverage: complete\nfindings: critical=0 high=0 medium=0 low=1\n' \
    "$X" > "$HOME_DIR/data/rev/report.md"
  FM_ROOT_OVERRIDE="$HOME_DIR" FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-review-loop.sh" record local-task rev >/dev/null ||
    fail 'clean review round was not recorded'
  land >/dev/null || fail 'a clean review loop did not let X land'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'landing did not use X'
  pass 'a selected task refuses to land until its independent review round is clean'
}

fm_test_run test_two_tasks_cannot_undo_a_same_tree_landing test_review_loop_gates_landing test_branch_advance_does_not_change_approval \
  test_missing_and_malformed_head_refuse test_change_after_hold_check_refuses \
  test_diverged_default_refuses test_change_during_approval_check_refuses \
  test_snapshot_cannot_pin_a_replacement_task test_done_recording_preserves_caller_locks \
  test_tracked_gitignored_path_refuses_before_main_moves test_ignored_gitlink_refuses \
  test_unmaterializable_gitlink_refuses_with_a_diagnostic \
  test_removing_a_tracked_ignored_path_lands test_untouched_tracked_ignored_path_lands \
  test_rules_added_by_the_branch_apply \
  test_local_exclude_entries_do_not_refuse \
  test_nested_gitignore_rules_do_not_refuse test_case_folding_does_not_decide_rules \
  test_scratch_creation_is_skipped_without_rules_and_fails_loudly \
  test_unreadable_rules_or_path_list_refuses \
  test_clean_path_lands_on_project_with_gitignore test_project_without_gitignore_lands_cleanly
