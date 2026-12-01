#!/usr/bin/env bash
# Reproduction driver for the live scenarios recorded in live-watch-scenarios.log.
#   W=<worktree> bash live-driver.sh          # runs the target-tree scenarios
#   base_repro.sh (below, with W=<base tree> LIVE=/tmp/x) reproduces the same fixtures on the base commit
#   run_repo_tests.sh (below) runs the repository's own focused cases
# Needs git, md5sum, and a writable /tmp. Everything it builds is disposable.

# ======================= fixture.sh =======================
#!/usr/bin/env bash
# Disposable live fixture for the fm-watch merge-wait / live-run deferral change.
# Real bin/fm-watch.sh + real bin/fm-crew-state.sh against a fake no-mistakes
# ledger (external boundary) and a fake tmux CLI in a marked lab home.
set -u

W=${W:?worktree}
LIVE=${LIVE:-/tmp/fm-live}
# shellcheck source=/dev/null
. "$W/bin/fm-classify-lib.sh"
# shellcheck source=/dev/null
. "$W/bin/fm-watch-key-lib.sh"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ok() { printf 'ok - %s\n' "$*"; }

# lab_home <name>: create a marked disposable lab home, print its path
lab_home() {
  local dir="$LIVE/$1/home"
  rm -rf "$dir"
  "$W/bin/fm-lab-home.sh" create "$dir" >/dev/null || fail "could not create lab home"
  mkdir -p "$dir/config" "$dir/state" "$dir/data" "$dir/projects"
  printf '%s' "$dir"
}

# fakebin <dir>: fake no-mistakes (real CLI's run surfaces), gh, glab, tmux
make_fakebin() {
  local fb="$1/fakebin"
  rm -rf "$fb"; mkdir -p "$fb"
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
set -u
[ -z "${FM_FAKE_NM_LOG:-}" ] || printf '%s\n' "$*" >> "$FM_FAKE_NM_LOG"
case "${1:-}" in
  axi)
    shift
    if [ "$#" = 0 ]; then printf '%s\n' "${FM_FAKE_AXI_HOME:-${FM_FAKE_AXI_STATUS:-}}"; exit "${FM_FAKE_AXI_HOME_ERROR:-0}"; fi
    case "${1:-}" in
      status)
        shift
        if [ "${1:-}" = --run ]; then printf '%s\n' "${FM_FAKE_AXI_STATUS_RUN:-}"; exit "${FM_FAKE_AXI_STATUS_RUN_ERROR:-0}"
        else printf '%s\n' "${FM_FAKE_AXI_STATUS:-}"; exit "${FM_FAKE_AXI_STATUS_ERROR:-0}"; fi ;;
      logs) printf '%s\n' "${FM_FAKE_CI_LOGS:-}" ;;
    esac ;;
  runs) printf '%s\n' "${FM_FAKE_RUNS_LIST:-}" ;;
  daemon)
    [ "${FM_FAKE_DAEMON_DOWN:-0}" = 1 ] && exit 1
    printf 'daemon running (pid 4242)\n'; exit 0 ;;
esac
exit 0
SH
  cat > "$fb/gh" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "api graphql") printf 'state=%s\nmerged=%s\n' "${FM_FAKE_PR_STATE:-OPEN}" "false"; exit 0 ;;
esac
exit 1
SH
  cat > "$fb/glab" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "mr view") printf '{"state":"open"}\n'; exit 0 ;;
esac
exit 1
SH
  # External backend boundary: the tmux CLI. The pane the watcher captures is the
  # file FM_FAKE_TMUX_CAPTURE names, so a scenario can render progress by
  # rewriting that file between polls exactly as a live TUI would.
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = "list-windows" ]; then
  [ -n "${FM_FAKE_TMUX_WINDOW:-}" ] || exit 0
  printf '%s\n' "${FM_FAKE_TMUX_WINDOW#*:}"
  exit 0
fi
if [ "${1:-}" = "capture-pane" ]; then
  [ -n "${FM_FAKE_TMUX_CAPTURE:-}" ] || exit 0
  cat "$FM_FAKE_TMUX_CAPTURE"
  exit 0
fi
if [ "${1:-}" = "display-message" ]; then
  case "$*" in
    *pane_current_command*) printf '%s\n' "${FM_FAKE_TMUX_CURRENT_COMMAND:-}"; exit 0 ;;
  esac
fi
exit 1
SH
  chmod +x "$fb"/no-mistakes "$fb"/gh "$fb"/glab "$fb"/tmux
  printf '%s' "$fb"
}

# case_meta <lab-home> <task> <worktree>
write_meta() {
  local state=$1 task=$2 wt=$3
  printf 'window=fm:fm-%s\nworktree=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$task" "$wt" > "$state/$task.meta"
}

# run_detail <run-id> <branch> <status> <head> [extra lines...] -> TOON on stdout
run_detail() {
  local id=$1 branch=$2 status=$3 head=$4
  shift 4
  printf 'run:\n  id: "%s"\n  branch: %s\n  status: %s\n  head: "%s"\n  pr: %s\n  findings: none\n' \
    "$id" "$branch" "${status:-\"\"}" "$head" "${PR_URL:-\"\"}"
  local l
  for l in "$@"; do printf '  %s\n' "$l"; done
}

overview_one() {  # <overview-status> <head-short>
  printf 'count: 1 of 1 total\nruns[1]{id,branch,status,head,pr}:\n  "%s",%s,%s,%s,%s\n' \
    "${RUN_ID:-01LIVE}" "${BRANCH:-fm/live}" "$1" "$2" "${PR_FIELD:-\"\"}"
}

# prime_seen <state> <status-file>: mark the status log's CURRENT state as
# already delivered, exactly as the watcher's own suppressor records it, so the
# per-poll signal scan does not raise its own unrelated wake.
prime_seen() {
  local state=$1 f=$2 base size ident
  base=$(basename "$f" | tr '.' '_')
  size=$(_file_size "$f")
  ident=$(_fm_open_decisions_file_ident "$f")
  printf 'v2\t%s\t%s@%s' "$(status_observed_signature "$f" "$size" "$ident")" "$size" "$ident" \
    > "$state/.seen-$base"
}

_file_size() {
  if [ "$(uname)" = Darwin ]; then stat -f %z "$1" 2>/dev/null; else stat -c %s "$1" 2>/dev/null; fi
}

# start_watch <lab-home> <fakebin> <capture> <out> [env...]
start_watch() {
  local home=$1 fb=$2 capture=$3 out=$4
  shift 4
  env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE \
    -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
    FM_HOME="$home" PATH="$fb:$PATH" \
    FM_CREW_STATE_BIN="$W/bin/fm-crew-state.sh" \
    FM_FAKE_TMUX_WINDOW="$WINDOW" FM_FAKE_TMUX_CAPTURE="$capture" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 FM_STALE_ESCALATE_SECS="${STALE_SECS:-2}" \
    "$@" "$W/bin/fm-watch.sh" > "$out" 2>&1 &
  WATCH_PID=$!
}

beat() { file_mtime "$1"; }

file_mtime() {
  if [ "$(uname)" = Darwin ]; then stat -f %m "$1" 2>/dev/null; else stat -c %Y "$1" 2>/dev/null; fi
}

# wait_polls <state> <n>: wait for the watcher to complete n more poll cycles
wait_polls() {
  local state=$1 n=${2:-1} pid=$WATCH_PID beat i=0 last cur
  beat="$state/.last-watcher-beat"
  last=$(file_mtime "$beat"); [ -n "$last" ] || last=0
  while [ "$i" -lt "$n" ]; do
    cur=$last
    while [ "$cur" = "$last" ]; do
      kill -0 "$pid" 2>/dev/null || fail "watcher exited instead of polling: $(cat "$WATCH_OUT" 2>/dev/null)"
      sleep 0.1
      cur=$(file_mtime "$beat"); [ -n "$cur" ] || cur=0
      guard=$(( ${guard:-0} + 1 ))
      [ "$guard" -lt 400 ] || fail "timed out waiting for a poll cycle"
    done
    last=$cur
    i=$(( i + 1 ))
    sleep 0.05
  done
}

wait_exit() {
  local pid=$WATCH_PID n=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 0.1
    n=$(( n + 1 ))
    [ "$n" -lt 200 ] || return 1
  done
  wait "$pid" 2>/dev/null
  return 0
}

stop_watch() {
  local pid=$WATCH_PID n=0
  kill -0 "$pid" 2>/dev/null || { wait "$pid" 2>/dev/null; return 0; }
  kill -TERM "$pid" 2>/dev/null
  while kill -0 "$pid" 2>/dev/null; do
    sleep 0.1
    n=$(( n + 1 ))
    [ "$n" -lt 100 ] || { kill -KILL "$pid" 2>/dev/null; break; }
  done
  wait "$pid" 2>/dev/null
  return 0
}

wake_queue() { printf '%s' "$(cat "$1/.wake-queue" 2>/dev/null)"; }
stale_wakes() {  # <state> <window>
  awk -F '\t' -v w="$2" '$3 == "stale" && $4 == w { c++ } END { print c + 0 }' "$1/.wake-queue" 2>/dev/null || printf '0'
}

# --- shared lane setup -------------------------------------------------------
# setup_lane <name> <branch> <task>: disposable worktree + marked lab home +
# one recorded window on an idle pane. Sets CASE HOME_ FB STATE WINDOW WT
# HEAD_SHA SHORT PR RUN_ID KEY CAPTURE WATCH_OUT.
setup_lane() {
  local name=$1 branch=$2 task=$3
  CASE=$LIVE/$name
  rm -rf "$CASE"; mkdir -p "$CASE"
  HOME_=$(lab_home "$name")
  FB=$(make_fakebin "$HOME_")
  STATE=$HOME_/state
  WINDOW="fm:fm-$task"
  BRANCH=$branch
  TASK=$task
  PR=https://github.com/example/repo/pull/9
  RUN_ID=01LIVE
  WT=$CASE/wt
  mkdir -p "$WT"
  git -C "$WT" init -q
  git -C "$WT" commit -q --allow-empty -m init
  git -C "$WT" checkout -q -b "$BRANCH"
  HEAD_SHA=$(git -C "$WT" rev-parse HEAD)
  SHORT=$(git -C "$WT" rev-parse --short=8 HEAD)
  KEY=$(window_key "$WINDOW")
  CAPTURE=$CASE/pane.txt
  WATCH_OUT=$CASE/watch.out
  printf 'idle > ' > "$CAPTURE"
  write_meta "$STATE" "$task" "$WT"
  export BRANCH RUN_ID PR_URL="\"$PR\"" PR_FIELD="\"$PR\""
  export FM_FAKE_CI_LOGS=''
}

# status_line <line>: record the lane's status log, primed as already delivered so
# only the pane-staleness path can wake.
status_line() {
  printf '%s\n' "$1" > "$STATE/$TASK.status"
  prime_seen "$STATE" "$STATE/$TASK.status"
}

# verdict <kind>: point the fake no-mistakes ledger at one run shape.
verdict() {
  local kind=$1 overview status extra
  case "$kind" in
    pending)
      status=pending; overview=running
      FM_FAKE_AXI_STATUS=$(run_detail "$RUN_ID" "$BRANCH" pending "$HEAD_SHA")
      ;;
    ci)
      status=ci; overview=running
      FM_FAKE_AXI_STATUS=$(run_detail "$RUN_ID" "$BRANCH" ci "$HEAD_SHA")
      export FM_FAKE_CI_LOGS='CI checks running, waiting for results...'
      ;;
    checks-passed)
      status=completed; overview=completed
      FM_FAKE_AXI_STATUS=$(run_detail "$RUN_ID" "$BRANCH" completed "$HEAD_SHA" 'outcome: checks-passed')
      ;;
    failed)
      status=failed; overview=failed
      FM_FAKE_AXI_STATUS=$(run_detail "$RUN_ID" "$BRANCH" failed "$HEAD_SHA" 'outcome: failed')
      ;;
    parked)
      status=awaiting_approval; overview=awaiting_approval
      FM_FAKE_AXI_STATUS=$(run_detail "$RUN_ID" "$BRANCH" awaiting_approval "$HEAD_SHA" \
        'awaiting_agent: parked 2m10s' 'gate: review')
      overview=running
      ;;
    coarse)
      # The primary read answers for ANOTHER branch, so only the plain runs
      # ledger answers for this one - and it has no step detail, which is the
      # coarse `validating (background run)` row.
      status=running; overview=none
      FM_FAKE_AXI_STATUS='run:
  id: "01OTHER"
  branch: fm/other-crew
  status: running
  head: "deadbeefdeadbeef"
  pr: ""
  findings: none
current_branch: fm/other-crew
runs_on_current_branch: 0'
      ;;
  esac
  export FM_FAKE_AXI_STATUS
  if [ "$overview" = none ]; then
    export FM_FAKE_AXI_HOME=''
  else
    FM_FAKE_AXI_HOME=$(printf 'count: 1 of 1 total\nruns[1]{id,branch,status,head,pr}:\n  "%s",%s,%s,%s,%s\n' \
      "$RUN_ID" "$BRANCH" "$overview" "$SHORT" "$PR_FIELD")
    export FM_FAKE_AXI_HOME
  fi
  export FM_FAKE_AXI_STATUS_RUN=$FM_FAKE_AXI_STATUS
  export FM_FAKE_RUNS_LIST="  $status    $BRANCH $SHORT  2026-11-30 15:05 $PR"
  export FM_FAKE_AXI_STATUS_KIND=$kind
}

# crew_state: real reader's current-state line for this lane
crew_state() {
  PATH="$FB:$PATH" FM_STATE_OVERRIDE="$STATE" \
    FM_FAKE_AXI_HOME="${FM_FAKE_AXI_HOME:-}" FM_FAKE_AXI_STATUS="${FM_FAKE_AXI_STATUS:-}" \
    FM_FAKE_AXI_STATUS_RUN="${FM_FAKE_AXI_STATUS_RUN:-}" FM_FAKE_RUNS_LIST="${FM_FAKE_RUNS_LIST:-}" \
    FM_FAKE_CI_LOGS="${FM_FAKE_CI_LOGS:-}" \
    "$W/bin/fm-crew-state.sh" "$TASK" 2>/dev/null
}

# arm | disarm the home
arm() { : > "$HOME_/config/wedge-defer-validating"; }
disarm() { rm -f "$HOME_/config/wedge-defer-validating"; }

# Acknowledge the durable wake queue through the real drain tool, the way a
# supervisor that consumed the wake would, so a later watcher start does not
# raise its own rearm-resurface wake.
drain_ack() {  # <state>
  local err seq gen
  err="$1/.test-drain.err"
  FM_STATE_OVERRIDE="$1" "$W/bin/fm-wake-drain.sh" >/dev/null 2>"$err" || true
  seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  rm -f "$err"
  [ -n "$seq" ] && [ -n "$gen" ] || return 1
  FM_STATE_OVERRIDE="$1" "$W/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$gen"
}

marker() { cat "$STATE/$1" 2>/dev/null || true; }

age_marker() {  # <marker-name> <secs>
  local f="$STATE/$1" stamp
  [ -e "$f" ] || return 1
  if stamp=$(date -r $(( $(date +%s) - $2 )) +%Y%m%d%H%M.%S 2>/dev/null); then
    touch -t "$stamp" "$f"
  else
    stamp=$(date -d "@$(( $(date +%s) - $2 ))" +%Y%m%d%H%M.%S)
    touch -t "$stamp" "$f"
  fi
}

show_state() {
  echo "-- wake queue --"; wake_queue "$STATE"; echo
  echo "-- stale wakes for $WINDOW: $(stale_wakes "$STATE" "$WINDOW")"
  echo "-- pane hash recorded as surfaced: $(marker ".stale-$KEY" | cut -c1-12) (idle timer $(marker ".stale-since-$KEY"))"
  echo "-- wedge escalation count: $(marker ".wedge-escalations-$KEY" | tr -d '\n')${EMPTY:-}"
  [ -s "$STATE/.wedge-escalations-$KEY" ] || echo "   (none)"
  echo "-- validating chain: $(marker ".validating-since-$KEY")"
  echo "-- mergewait chain: $(marker ".mergewait-since-$KEY")"
  echo "-- watcher stdout/stderr --"; cat "$WATCH_OUT" 2>/dev/null
  echo "-- triage log --"; cat "$STATE/.watch-triage.log" 2>/dev/null
}


# ======================= run_all.sh =======================
#!/usr/bin/env bash
# Live scenarios for the "stop waking on live/queued/merge-waiting runs" change.
# Every scenario drives the REAL bin/fm-watch.sh against the REAL
# bin/fm-crew-state.sh in a disposable marked lab home, with only the no-mistakes
# CLI (the ledger boundary) and the tmux CLI (the backend boundary) faked.
set -u
export W=${W:-/home/sean_/.no-mistakes/worktrees/4936102b4bcf/01M8R411WSAM1WFW34AMX83V06}
. /tmp/fm-live/fixture.sh

pane_hash() { printf '%s' "$(cat "$CAPTURE")" | md5sum | cut -d' ' -f1; }

# Prime the pane history a real home has after its first surfacing, so the very
# next poll takes the wedge ladder exactly as it would minutes later.
prime_ladder() {
  local h
  h=$(pane_hash)
  printf '%s' "$h" > "$STATE/.hash-$KEY"
  printf '2\n' > "$STATE/.count-$KEY"
  printf '%s' "$h" > "$STATE/.stale-$KEY"
  printf '%s\n' $(( $(date +%s) - 30 )) > "$STATE/.stale-since-$KEY"
}

# --- 1. green run awaiting the PR merge, armed home --------------------------
scenario_merge_armed() {
  setup_lane merge-armed fm/live-merge merge
  status_line "done: PR $PR checks green"
  verdict checks-passed
  echo "crew-state: $(crew_state)"
  arm
  echo "armed: $(ls "$HOME_/config")"
  start_watch "$HOME_" "$FB" "$CAPTURE" "$WATCH_OUT"
  wait_polls "$STATE" 3
  printf 'idle > %s\n' "$(date +%H:%M:%S)" > "$CAPTURE"
  wait_polls "$STATE" 3
  age_marker ".stale-since-$KEY" 60
  wait_polls "$STATE" 2
  age_marker ".stale-since-$KEY" 60
  wait_polls "$STATE" 2
  kill -0 "$WATCH_PID" 2>/dev/null || fail "watcher exited instead of absorbing"
  show_state
  [ -z "$(wake_queue "$STATE")" ] || fail "queued a wake"
  [ "$(stale_wakes "$STATE" "$WINDOW")" -eq 0 ] || fail "queued a stale wake"
  [ ! -s "$WATCH_OUT" ] || fail "printed a wake reason"
  [ "$(marker ".mergewait-since-$KEY")" = "$RUN_ID" ] || fail "mergewait chain not bound to the run"
  [ "$(marker ".wedge-escalations-$KEY")" = "" ] || fail "counted a wedge escalation"
  stop_watch
  ok "armed home: green run awaiting PR merge is a bounded wait (no wake, no escalation, chain bound)"
}

# --- 2. the same lane in a home that never armed the flag --------------------
scenario_merge_unarmed_first_sight() {
  setup_lane merge-unarmed fm/live-merge merge
  status_line "done: PR $PR checks green"
  verdict checks-passed
  echo "crew-state: $(crew_state)"
  disarm
  [ ! -e "$HOME_/config/wedge-defer-validating" ] || fail "fixture armed the flag"
  start_watch "$HOME_" "$FB" "$CAPTURE" "$WATCH_OUT"
  if ! wait_exit; then fail "an unarmed home never surfaced the merge-awaiting stale"; fi
  show_state
  grep -Fx "stale: $WINDOW" "$WATCH_OUT" >/dev/null || fail "unarmed home did not print the stale wake"
  [ "$(stale_wakes "$STATE" "$WINDOW")" -eq 1 ] || fail "unarmed home did not queue exactly one stale wake"
  [ -z "$(marker ".mergewait-since-$KEY")" ] || fail "unarmed home started a merge-wait chain"
  ok "unarmed home: the same lane still surfaces its stale wake (flag-off behavior unchanged)"
}

# --- 2b. the unarmed home reaches the ladder instead of deferring ------------
scenario_merge_unarmed_ladder() {
  setup_lane merge-unarmed-ladder fm/live-merge merge
  status_line "done: PR $PR checks green"
  verdict checks-passed
  disarm
  prime_ladder
  export FM_FAKE_NM_LOG=$CASE/nm-calls.log
  : > "$FM_FAKE_NM_LOG"
  start_watch "$HOME_" "$FB" "$CAPTURE" "$WATCH_OUT"
  if ! wait_exit; then fail "an unarmed home never escalated the merge-awaiting stale"; fi
  show_state
  grep -F 'possible wedge, escalation 1' "$WATCH_OUT" >/dev/null || fail "unarmed ladder lost its wedge escalation"
  [ -z "$(marker ".mergewait-since-$KEY")" ] || fail "unarmed ladder started a merge-wait chain"
  calls=$(wc -l < "$FM_FAKE_NM_LOG" | tr -d ' ')
  echo "-- no-mistakes ledger reads during the unarmed ladder: $calls (fyi: the unrelated inactive-outcome reconciliation owns one crew-state read for this terminal lane; the merge-wait deferral is never consulted with the flag absent)"
  ok "unarmed home: the ladder escalates exactly as before the change (no merge-wait chain)"
}

# --- 3. admitted-but-queued run behind the concurrency cap, armed ------------
scenario_queued_armed() {
  setup_lane queued-armed fm/live-queued queued
  status_line "working: handed to validation"
  verdict pending
  echo "crew-state: $(crew_state)"
  arm
  start_watch "$HOME_" "$FB" "$CAPTURE" "$WATCH_OUT"
  wait_polls "$STATE" 3
  age_marker ".stale-since-$KEY" 60
  wait_polls "$STATE" 2
  age_marker ".stale-since-$KEY" 60
  wait_polls "$STATE" 2
  age_marker ".stale-since-$KEY" 60
  wait_polls "$STATE" 2
  kill -0 "$WATCH_PID" 2>/dev/null || fail "watcher exited (woke) on a queued run"
  show_state
  [ -z "$(wake_queue "$STATE")" ] || fail "a queued run queued a wake"
  [ "$(marker ".validating-since-$KEY")" = "$RUN_ID" ] || fail "queued-run deferral chain not bound to the run"
  [ -z "$(marker ".wedge-escalations-$KEY")" ] || fail "a queued run counted a wedge escalation"
  stop_watch
  ok "armed home: an admitted-but-queued run is deferred instead of wedge-escalated (the reported spam)"
}

# --- 4. run monitoring CI, armed ---------------------------------------------
scenario_ci_armed() {
  setup_lane ci-armed fm/live-ci ci
  status_line "working: handed to validation"
  verdict ci
  echo "crew-state: $(crew_state)"
  arm
  start_watch "$HOME_" "$FB" "$CAPTURE" "$WATCH_OUT"
  wait_polls "$STATE" 3
  age_marker ".stale-since-$KEY" 60
  wait_polls "$STATE" 2
  age_marker ".stale-since-$KEY" 60
  wait_polls "$STATE" 2
  kill -0 "$WATCH_PID" 2>/dev/null || fail "watcher exited (woke) on a CI-monitoring run"
  show_state
  [ -z "$(wake_queue "$STATE")" ] || fail "a CI-monitoring run queued a wake"
  [ "$(marker ".validating-since-$KEY")" = "$RUN_ID" ] || fail "ci deferral chain not bound to the run"
  [ -z "$(marker ".wedge-escalations-$KEY")" ] || fail "a CI-monitoring run counted a wedge escalation"
  stop_watch
  ok "armed home: a run monitoring CI is deferred instead of wedge-escalated"
}

# --- 5a. negative verdicts still escalate in the same armed home -------------
neg_case() {  # <name> <verdict-kind> <status-line> <expect-substring>
  local name=$1 kind=$2 line=$3 expect=$4
  setup_lane "$name" "fm/live-$name" "$name"
  status_line "$line"
  verdict "$kind"
  echo "crew-state: $(crew_state)"
  arm
  prime_ladder
  start_watch "$HOME_" "$FB" "$CAPTURE" "$WATCH_OUT"
  if ! wait_exit; then fail "$kind: an armed home never escalated"; fi
  echo "== $kind =="
  show_state
  grep -F "$expect" "$WATCH_OUT" >/dev/null || fail "$kind lost its escalation wording"
  [ -z "$(marker ".validating-since-$KEY")" ] || fail "$kind started a validating chain"
  [ -z "$(marker ".mergewait-since-$KEY")" ] || fail "$kind started a merge-wait chain"
  ok "armed home: $kind still escalates as a wedge"
}

scenario_negatives_armed() {
  neg_case failed-run failed "working: handed to validation" 'possible wedge, escalation 1'
  neg_case coarse-run coarse "working: handed to validation" 'possible wedge, escalation 1'
  neg_case terminal-failed failed "failed: pipeline gave up" 'possible wedge, escalation 1'
}

# --- 5b. the predicate contract itself (declared verdict vocabulary) ---------
scenario_predicates() {
  setup_lane predicates fm/live-pred pred
  local line out rc fails=0
  check() {  # <expect pass|reject> <label> <verdict> <predicate>
    local expect=$1 label=$2 verdict_line=$3 pred=$4
    printf '%s\n' "$verdict_line" > "$CASE/verdict"
    cat > "$CASE/crew-state" <<SH
#!/usr/bin/env bash
cat '$CASE/verdict'
SH
    chmod +x "$CASE/crew-state"
    out=$(FM_CREW_STATE_BIN="$CASE/crew-state" "$pred" "$TASK" 2>/dev/null); rc=$?
    printf '%-46s rc=%s out=%s\n' "$label" "$rc" "$out"
    if [ "$expect" = pass ]; then
      [ "$rc" -eq 0 ] || { echo "   UNEXPECTED: rejected"; fails=$((fails + 1)); }
    else
      [ "$rc" -ne 0 ] || { echo "   UNEXPECTED: accepted"; fails=$((fails + 1)); }
    fi
  }
  echo "== crew_run_is_validating (live-run deferral evidence) =="
  check pass 'validating (running)'        'state: working · source: run-step · validating (running) · run: 01R' crew_run_is_validating
  check pass 'validating (fixing)'         'state: working · source: run-step · validating (fixing) · run: 01R' crew_run_is_validating
  check pass 'run active (pending)'        'state: working · source: run-step · run active (pending) · run: 01R' crew_run_is_validating
  check pass 'run active (queued)'         'state: working · source: run-step · run active (queued) · run: 01R' crew_run_is_validating
  check pass 'ci running'                  'state: working · source: run-step · ci running · run: 01R' crew_run_is_validating
  check reject 'bare run active (no status)' 'state: working · source: run-step · run active · run: 01R' crew_run_is_validating
  check reject 'validating (background run)' 'state: working · source: run-step · validating (background run) · run: 01R' crew_run_is_validating
  check reject 'parked run'                'state: parked · source: run-step · parked at review: 2 finding(s) · run: 01R' crew_run_is_validating
  check reject 'failed run'                'state: failed · source: run-step · run failed · run: 01R' crew_run_is_validating
  echo "== crew_run_awaits_merge (terminal green merge wait) =="
  check pass 'done + checks green'         'state: done · source: run-step · checks green: PR ready for review · run: 01R' crew_run_awaits_merge
  check pass 'done + checks green + monitor' 'state: done · source: run-step · checks green: PR ready for review (still monitoring for merge/close) · run: 01R' crew_run_awaits_merge
  check pass 'done + checks green + pr url' 'state: done · source: run-step · checks green: PR ready for review · run: 01R · pr=https://x/9' crew_run_awaits_merge
  check reject 'working + checks green'    'state: working · source: run-step · checks green: PR ready for review · run: 01R' crew_run_awaits_merge
  check reject 'parked + checks green'     'state: parked · source: run-step · checks green: PR ready for review · run: 01R' crew_run_awaits_merge
  check reject 'done without green'        'state: done · source: run-step · run completed · run: 01R' crew_run_awaits_merge
  check reject 'green row with no run id'  'state: done · source: run-step · checks green: PR ready for review' crew_run_awaits_merge
  check reject 'green from pane source'    'state: done · source: pane · checks green: PR ready for review · run: 01R' crew_run_awaits_merge
  [ "$fails" -eq 0 ] || fail "$fails predicate assertion(s) disagrees with the contract"
  ok "the live/merge-wait verdict vocabulary is exactly the declared one"
}

# --- 6. the deferral is bounded, and a replacement run starts its own chain --
scenario_bounded_armed() {
  setup_lane bounded-armed fm/live-bounded bounded
  status_line "working: handed to validation"
  verdict pending
  echo "crew-state: $(crew_state)"
  arm
  start_watch "$HOME_" "$FB" "$CAPTURE" "$WATCH_OUT"
  wait_polls "$STATE" 3
  age_marker ".stale-since-$KEY" 60
  wait_polls "$STATE" 2
  echo "after ladder deferral: chain=$(marker ".validating-since-$KEY")"
  # The run record keeps saying queued for longer than the recheck cadence.
  age_marker ".validating-since-$KEY" 20000
  age_marker ".stale-since-$KEY" 60
  if ! wait_exit; then fail "a run stuck at pending was never rechecked"; fi
  show_state
  grep -F "no-mistakes run 01LIVE in progress (queued)" "$WATCH_OUT" >/dev/null \
    || fail "the bounded recheck did not name its run"
  grep -F 'rechecked on a long cadence not a wedge; confirm the run is still progressing' "$WATCH_OUT" >/dev/null \
    || fail "the bounded recheck lost its action"
  [ "$(stale_wakes "$STATE" "$WINDOW")" -eq 1 ] || fail "the bounded recheck queued the wrong number of wakes"
  # A replacement run rebinds the chain and starts fresh (no immediate re-surface).
  drain_ack "$STATE" || fail "could not acknowledge the bounded recheck"
  : > "$WATCH_OUT"
  RUN_ID=01NEXT
  verdict pending
  start_watch "$HOME_" "$FB" "$CAPTURE" "$WATCH_OUT"
  wait_polls "$STATE" 2
  age_marker ".stale-since-$KEY" 60
  wait_polls "$STATE" 2
  kill -0 "$WATCH_PID" 2>/dev/null || fail "a replacement run re-surfaced immediately"
  echo "after replacement run: chain=$(marker ".validating-since-$KEY") chain-age=$(age_marker_probe ".validating-since-$KEY")"
  [ "$(marker ".validating-since-$KEY")" = 01NEXT ] || fail "a replacement run did not rebind the deferral chain"
  stop_watch
  ok "armed home: the live-run deferral re-surfaces once per cadence and a replacement run starts a fresh chain"
}

age_marker_probe() {
  local f="$STATE/$1"
  echo $(( $(date +%s) - $(file_mtime "$f") ))
}

cleanup() { [ -z "${WATCH_PID:-}" ] || kill -TERM "$WATCH_PID" 2>/dev/null || true; }
trap cleanup EXIT

scenarios=(${SCENARIOS:-merge_armed merge_unarmed_first_sight merge_unarmed_ladder queued_armed ci_armed negatives_armed predicates bounded_armed})
status=0
for s in "${scenarios[@]}"; do
  echo "########## SCENARIO $s ##########"
  ( "scenario_$s" )
  rc=$?
  if [ "$rc" -ne 0 ]; then echo "########## $s FAILED (rc=$rc) ##########"; status=1
  else echo "########## $s PASSED ##########"; fi
done
exit "$status"


# ======================= base_repro.sh ====================
#!/usr/bin/env bash
# Before/after oracle: the same two spam fixtures driven against the BASE commit
# (1d9ad07f) tree extracted read-only into /tmp/fm-live/base. The reported
# symptom is reproduced there: with config/wedge-defer-validating armed, an
# admitted-but-queued run and a green run awaiting its PR merge both wedge-
# escalate. The changed tree absorbs the same fixtures (see run_all.sh).
set -u
export W=${W:-/tmp/fm-live/base}
export LIVE=${LIVE:-/tmp/fm-live/base-cases}
. /tmp/fm-live/fixture.sh

pane_hash() { printf '%s' "$(cat "$CAPTURE")" | md5sum | cut -d' ' -f1; }
prime_ladder() {
  local h; h=$(pane_hash)
  printf '%s' "$h" > "$STATE/.hash-$KEY"
  printf '2\n' > "$STATE/.count-$KEY"
  printf '%s' "$h" > "$STATE/.stale-$KEY"
  printf '%s\n' $(( $(date +%s) - 30 )) > "$STATE/.stale-since-$KEY"
}

base_case() {  # <name> <verdict-kind> <status-line>
  local name=$1 kind=$2 line=$3
  setup_lane "$name" "fm/live-$name" "$name"
  status_line "$line"
  verdict "$kind"
  echo "crew-state (base tree reader): $(crew_state)"
  arm
  prime_ladder
  start_watch "$HOME_" "$FB" "$CAPTURE" "$WATCH_OUT"
  if ! wait_exit; then fail "base tree never escalated $kind"; fi
  show_state
  grep -F 'possible wedge, escalation 1' "$WATCH_OUT" >/dev/null \
    || fail "base tree did not reproduce the wedge escalation for $kind"
  [ -z "$(marker ".mergewait-since-$KEY")" ] || fail "base tree had a merge-wait chain"
  ok "base tree reproduces the reported spam: armed home escalates $kind"
}

echo "########## BASE COMMIT 1d9ad07f2805be60afed92343cacbca7413af1b2 ##########"
echo "watch script: $W/bin/fm-watch.sh"
base_case base-queued pending "working: handed to validation"
base_case base-merge checks-passed "done: PR https://github.com/example/repo/pull/9 checks green"

# ======================= run_repo_tests.sh ================
#!/usr/bin/env bash
# Run only the repository's own focused cases for this change, through their real
# harness (tests/fm-watch-triage-lib.sh), rather than the whole suite.
set -u
W=${W:-/home/sean_/.no-mistakes/worktrees/4936102b4bcf/01M8R411WSAM1WFW34AMX83V06}
cd "$W" || exit 1
ROOT=$W
export ROOT
# shellcheck source=/dev/null
. "$W/tests/lib.sh"
# shellcheck source=/dev/null
. "$W/tests/fm-watch-triage-lib.sh"
for c in test_terminal_stale_awaiting_merge_absorbed \
         test_terminal_stale_awaiting_merge_is_off_until_armed \
         test_wedge_threshold_defers_to_an_executing_validation_run \
         test_wedge_threshold_escalates_when_no_run_is_executing; do
  echo "=== $c ==="
  "$c" || { echo "CASE FAILED: $c"; exit 1; }
done
echo "ALL FOCUSED CASES PASSED"
