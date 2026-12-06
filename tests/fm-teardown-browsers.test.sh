#!/usr/bin/env bash
# Exact browser ownership cleanup through the public teardown executable.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-teardown-browsers-tests)
REAL_GIT=$(command -v git)
make_case() {
  local name=$1 case_dir fakebin
  case_dir="$TMP_ROOT/$name"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$case_dir/config" "$case_dir/data" "$fakebin"

  # Mocks for the post-check teardown steps. Refuse logic exits before these
  # run; the ALLOW cases need them so the script can complete cleanly.
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
# `treehouse return --force <wt>`: succeed silently.
exit 0
SH
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
# tmux kill-window etc.: succeed silently.
exit 0
SH
  # Default gh-axi mock: no PR is associated with the branch, and viewing any PR
  # number fails. This keeps the landed-work check hermetic (never reaching the real
  # gh-axi) and represents the common "no GitHub PR" baseline. Tests that need a
  # merged PR or a lookup error override this file with the helpers below.
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s
' "count: 0 (showing first 0)" "pull_requests[]: []" ; exit 0 ;;
  "pr view") echo "error: pull request not found" >&2 ; exit 1 ;;
esac
exit 0
SH
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr view") echo "error: pull request not found" >&2 ; exit 1 ;;
esac
exit 0
SH
  # Default hermetic no-mistakes stub: `axi status` answers FM_FAKE_AXI_STATUS
  # verbatim (empty by default, i.e. no active run - the pre-teardown run-abort
  # step is then a no-op), `axi abort` appends one line to
  # FM_FAKE_NM_ABORT_LOG when set, the top-level `runs` listing answers
  # FM_FAKE_NM_RUNS_LIST verbatim (the real `no-mistakes runs --limit N` is
  # plain text with no run id and no quoting - see the ledger fixtures below),
  # and `runs` appends its own invocation to FM_FAKE_NM_RUNS_LOG when set, so
  # a test can prove whether the ledger fallback ever engaged.
  # The bare `axi` overview answers FM_FAKE_AXI_OVERVIEW verbatim (empty by
  # default, so no repository resolves and the pipeline-spend record is
  # written as unavailable).
  # This keeps every case hermetic - without it, `command -v no-mistakes`
  # would fall through to whatever real binary happens to be on the test
  # runner's own PATH. Tests exercising the run-abort path override
  # FM_FAKE_AXI_STATUS/FM_FAKE_NM_ABORT_LOG/FM_FAKE_NM_RUNS_LIST before
  # run_teardown.
  # When FM_FAKE_NM_EXPECT_HOME is set, the stub sees runs only from that
  # NM_HOME, as a per-workspace daemon would: any other home answers no run
  # and records no abort.
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_FAKE_NM_EXPECT_HOME:-}" ] && [ "${NM_HOME:-}" != "$FM_FAKE_NM_EXPECT_HOME" ]; then
  exit 0
fi
case "${1:-}" in
  axi)
    shift
    case "${1:-}" in
      '')
        printf '%s
' "${FM_FAKE_AXI_OVERVIEW:-}" ;;
      status)
        shift
        run_id=""
        if [ "${1:-}" = --run ]; then run_id=${2:-}; fi
        if [ -n "${FM_FAKE_NM_ABORT_LOG:-}" ] \
           && grep -Fxq "abort --run $run_id" "$FM_FAKE_NM_ABORT_LOG" 2>/dev/null \
           && [ "${FM_FAKE_NM_ABORT_NOOP:-0}" != 1 ]; then
          if [ "${FM_FAKE_NM_NOT_FOUND_AFTER_ABORT:-0}" = 1 ]; then
            printf 'error: "run \"%s\" not found"
' "$run_id" >&2
            exit 1
          elif [ "${FM_FAKE_NM_EMPTY_AFTER_ABORT:-0}" = 1 ]; then
            exit 0
          elif [ -n "${FM_FAKE_AXI_STATUS_AFTER_ABORT:-}" ]; then
            printf '%s
' "$FM_FAKE_AXI_STATUS_AFTER_ABORT"
          else
            printf 'run:
  id: "%s"
  outcome: cancelled
' "$run_id"
          fi
        else
          printf '%s
' "${FM_FAKE_AXI_STATUS:-}"
        fi
        ;;
      abort)
        shift
        [ -z "${FM_FAKE_NM_ABORT_LOG:-}" ] || printf 'abort %s
' "$*" >> "$FM_FAKE_NM_ABORT_LOG"
        exit 0 ;;
    esac
    ;;
  runs)
    [ -z "${FM_FAKE_NM_RUNS_LOG:-}" ] || printf 'runs %s
' "$*" >> "$FM_FAKE_NM_RUNS_LOG"
    printf '%s
' "${FM_FAKE_NM_RUNS_LIST:-}" ;;
esac
exit 0
SH
  chmod +x "$fakebin/treehouse" "$fakebin/tmux" "$fakebin/gh-axi" "$fakebin/gh" "$fakebin/no-mistakes"

  # Bare origin so the clone has an `origin` remote and origin/HEAD.
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/origin.git" symbolic-ref HEAD refs/heads/main
  # Seed origin with one commit BEFORE cloning so the clone is not empty.
  git clone -q "$case_dir/origin.git" "$case_dir/_seed" 2>/dev/null
  git -C "$case_dir/_seed" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "origin baseline"
  git -C "$case_dir/_seed" push -q origin main
  rm -rf "$case_dir/_seed"
  # Clone as the project; give it a `main` branch and an origin/HEAD.
  git clone -q "$case_dir/origin.git" "$case_dir/project"
  git -C "$case_dir/project" remote set-head origin main 2>/dev/null || true
  # Add a worktree on a fresh task branch; that branch is where the crewmate commits.
  git -C "$case_dir/project" worktree add -q -b fm/task-x1 "$case_dir/wt" main

  # Fresh watcher beacon so fm-guard stays quiet.
  touch "$case_dir/state/.last-watcher-beat"

  printf '%s
' "$case_dir"
}

write_meta() {
  local case_dir=$1 mode=$2 kind=$3
  local wt=${4:-$case_dir/wt}
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" \
    "endpoint_task_id=task-x1" \
    "worktree=$wt" \
    "project=$case_dir/project" \
    "kind=$kind" \
    "mode=$mode" \
    "spawn_gen=teardown-test-task-x1"
}

wt_commit() {
  local case_dir=$1 msg=${2:-wt work}
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "$msg"
}

wt_commit_file() {
  local case_dir=$1 file=$2 content=$3 msg=${4:-add $2}
  printf '%s
' "$content" > "$case_dir/wt/$file"
  git -C "$case_dir/wt" add -- "$file"
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t commit -q -m "$msg"
}

land_on_origin_main() {
  local case_dir=$1 file=$2 content=$3 tmp
  tmp="$case_dir/_land"
  git clone -q "$case_dir/origin.git" "$tmp"
  printf '%s
' "$content" > "$tmp/$file"
  git -C "$tmp" add -- "$file"
  git -C "$tmp" -c user.email=t@t -c user.name=t commit -q -m "squash $file"
  git -C "$tmp" push -q origin HEAD:main
  rm -rf "$tmp"
}

land_shippable_commit() {
  local case_dir=$1
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin
}

parked_axi_status_toon() {  # <branch> <head> [run-id]
  cat <<EOF
run:
  id: "${3:-01RUN}"
  branch: $1
  status: awaiting_approval
  awaiting_agent: parked 2m10s
  head: "$2"
  pr: ""
  findings: none
gate: review
EOF
}

run_teardown() {
  local case_dir=$1; shift
  # FM_DATA_OVERRIDE is pinned to the case dir because teardown closes this
  # home's backlog item itself; without it $DATA would resolve to the real
  # repo's own home and a test could mutate live records.
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
  PATH="$case_dir/fakebin:${FM_TEARDOWN_TEST_PATH:-$PATH}" \
    "$TEARDOWN" task-x1 "$@"
}
fm_git_identity fmtest fmtest@example.invalid
case_dir=$(make_case browser-ownership)
write_meta "$case_dir" no-mistakes ship
land_shippable_commit "$case_dir"
# All processes start outside task cwd, bypassing existing cwd-based reaping.
fm_test_browser_start "$case_dir/state/task-x1" sleep 300
owned=$FM_TEST_BROWSER_PID
# Force the Linux case to prove marker discovery without a recorded PID.
if [ -r "/proc/$owned/environ" ]; then
  rm "$case_dir/state/task-x1.browsers"
fi
fm_test_browser_start "$case_dir/state/task-other" sleep 300
other=$FM_TEST_BROWSER_PID
sleep 300 &
unmarked=$!
FM_TEST_BROWSER_PIDS+=("$unmarked")
# A stale record must not attribute this unrelated live PID to the task.
printf '%s\t%s\n' "$unmarked" 'Mon Jan  1 00:00:00 1900' >>"$case_dir/state/task-x1.browsers"
# Teardown must conclude an active pipeline before stopping its browsers.
head=$(git -C "$case_dir/wt" rev-parse HEAD)
mv "$case_dir/fakebin/no-mistakes" "$case_dir/fakebin/nm-delegate"
cat >"$case_dir/fakebin/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = 'axi abort' ]; then
  if kill -0 "$owned" 2>/dev/null; then
    printf 'browser-live-at-abort\n' >"$case_dir/abort-order"
  fi
fi
exec "$case_dir/fakebin/nm-delegate" "\$@"
SH
chmod +x "$case_dir/fakebin/no-mistakes"
rc=0
FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
FM_FAKE_NM_ABORT_LOG="$case_dir/abort-log" \
run_teardown "$case_dir" >"$case_dir/out" 2>"$case_dir/err" || rc=$?
expect_code 0 "$rc" 'browser teardown succeeds'
kill -0 "$owned" 2>/dev/null && fail 'owned browser survived'
kill -0 "$other" 2>/dev/null || fail 'other task browser was killed'
kill -0 "$unmarked" 2>/dev/null || fail 'unmarked process with stale registry was killed'
assert_grep 'browser-live-at-abort' "$case_dir/abort-order" 'pipeline abort precedes browser cleanup'
assert_grep 'reaping task browsers' "$case_dir/err" 'browser cleanup reported'
assert_absent "$case_dir/state/task-x1.browsers" 'own registry retired'
pass 'teardown kills only owned browser processes outside task cwd'

# Portable PID/start registry works even without the Linux marker discovery.
case_dir=$(make_case browser-registry)
write_meta "$case_dir" no-mistakes ship
land_shippable_commit "$case_dir"
sleep 300 &
registered=$!
FM_TEST_BROWSER_PIDS+=("$registered")
stamp=$(TZ=UTC LC_ALL=C ps -p "$registered" -o lstart= | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
printf '%s\t%s\n' "$registered" "$stamp" >"$case_dir/state/task-x1.browsers"
run_teardown "$case_dir" >"$case_dir/out" 2>"$case_dir/err" || fail 'registry teardown failed'
kill -0 "$registered" 2>/dev/null && fail 'registered browser survived'
pass 'portable registry cleanup verifies PID and start time'

# A browser that remains alive after TERM/KILL retries must stop teardown
# before its worktree and records are discarded, leaving the retry identity.
case_dir=$(make_case browser-reap-refusal)
write_meta "$case_dir" no-mistakes ship
land_shippable_commit "$case_dir"
fm_test_browser_start "$case_dir/state/task-x1" sleep 300
survivor=$FM_TEST_BROWSER_PID
fm_test_browser_start "$case_dir/state/task-other" sleep 300
other=$FM_TEST_BROWSER_PID
cat >"$case_dir/hold-owned-browser.sh" <<SH
kill() {
  for arg in "\$@"; do
    [ "\$arg" != "$survivor" ] || return 0
  done
  builtin kill "\$@"
}
SH
chmod +x "$case_dir/hold-owned-browser.sh"
meta_before=$(git -C "$case_dir/wt" status --porcelain)
rc=0
BASH_ENV="$case_dir/hold-owned-browser.sh" run_teardown "$case_dir" \
  >"$case_dir/out" 2>"$case_dir/err" || rc=$?
[ "$rc" -ne 0 ] || fail 'surviving owned browser did not refuse teardown'
assert_grep 'did not converge; preserving task records for retry' "$case_dir/err" 'browser refusal is reported'
assert_present "$case_dir/state/task-x1.meta" 'browser refusal removed task metadata'
assert_present "$case_dir/state/task-x1.browsers" 'browser refusal removed retry identity'
assert_present "$case_dir/wt/.git" 'browser refusal removed task worktree'
kill -0 "$survivor" 2>/dev/null || fail 'test survivor was unexpectedly killed'
kill -0 "$other" 2>/dev/null || fail 'browser refusal killed another task browser'
[ "$(git -C "$case_dir/wt" status --porcelain)" = "$meta_before" ] \
  || fail 'browser refusal changed the task worktree'
fm_test_browser_stop "$survivor"
fm_test_browser_stop "$other"
pass 'browser reap refusal preserves task and retry records'
