#!/usr/bin/env bash
# Unit tests for fm-watch.sh's pc02-staleness-cadence: the opencode+pc02
# lane's raised idle floor and the opencode-log loop-step liveness read that
# together keep a working PC02 crew from being misread as wedged
# (data/pc02-followthrough-gap-assessment/report.md).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-pc02-cadence)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" "$HOME_DIR/projects"

export FM_HOME="$HOME_DIR"
export FM_STATE_OVERRIDE="$HOME_DIR/state"
export FM_DATA_OVERRIDE="$HOME_DIR/data"
export FM_CONFIG_OVERRIDE="$HOME_DIR/config"
export FM_PROJECTS_OVERRIDE="$HOME_DIR/projects"
export FM_OPENCODE_LOG="$TMP_ROOT/opencode.log"
# fm-watch.sh reads FM_PC02_STALE_ESCALATE_SECS once, when it is sourced, and
# every case below is written against the documented 600s pc02 floor. An
# operator shell or the no-mistakes daemon that exports another floor would
# silently change which branch wedge_timer_check takes, so pin the value here.
export FM_PC02_STALE_ESCALATE_SECS=600

# shellcheck source=bin/fm-watch.sh
. "$ROOT/bin/fm-watch.sh"

# Stub the wedge path's side effects so wedge_timer_check runs hermetically.
WAKES_LOG="$TMP_ROOT/wakes.log"
fm_wake_append() { printf '%s|%s|%s\n' "$1" "$2" "$3" >> "$WAKES_LOG"; }
wake() { :; }
triage_log() { :; }
crew_worktree_written_since() { return 1; }
# The dead-record probe reads a live backend; these lanes have a live agent.
wedge_dead_record() { return 1; }

write_meta() {  # <task> <harness> <model>
  printf 'window=firstmate:fm-%s\nharness=%s\nkind=ship\nmodel=%s\n' "$1" "$2" "$3" \
    > "$STATE/$1.meta"
}

log_step_at() {  # <iso-timestamp> [session-id]
  printf 'timestamp=%s level=INFO run=deadbeef message=loop session.id=%s step=3\n' "$1" "${2:-ses_x}" \
    >> "$FM_OPENCODE_LOG"
}

bind_session() {  # <task> [session-id]
  printf '%s\n' "${2:-ses_x}" > "$STATE/$1.opencode-session"
}

reset_case() {
  : > "$WAKES_LOG"
  rm -f "$FM_OPENCODE_LOG" "$STATE"/*.opencode-session \
    "$STATE"/.stale-since-* "$STATE"/.wedge-escalations-* "$STATE"/.wedge-backoff-* \
    "$STATE"/.writing-since-* "$STATE"/.writing-resurfaced-*
}

test_fresh_step_survives_other_sessions_log_traffic() {
  reset_case
  write_meta pc02-task opencode pc02-llamaswap/qwen3.6-35b-a3b-dispatch
  since_file="$STATE/.stale-since-x8"
  esc_file="$STATE/.wedge-escalations-x8"
  echo "$(( $(date +%s) - 700 ))" > "$since_file"
  bind_session pc02-task ses_mine
  log_step_at "$(date -u -d '-100 seconds' +%Y-%m-%dT%H:%M:%S.000Z)" ses_mine
  # The opencode log is shared by every local session, so this task's own step
  # line can sit far behind other sessions' chatter inside the quiet window.
  i=0
  while [ "$i" -lt 3000 ]; do
    printf 'timestamp=%s level=INFO run=other message=tool session.id=ses_other step=%s\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" "$i" >> "$FM_OPENCODE_LOG"
    i=$(( i + 1 ))
  done
  wedge_timer_check win8 "$since_file" test "$esc_file" pc02-task hash
  [ ! -s "$WAKES_LOG" ] \
    || fail "a fresh step buried under other sessions' log traffic must still absorb: $(cat "$WAKES_LOG")"
  pass "the liveness read reaches this task's step line under a busy shared log"
}

# --- covered-absorb byte scoping ---------------------------------------------
# signal_covered_absorbable is the predicate that keeps a procevent-covered
# absorb scoped to the bytes its coverage verdict judged: the verdict records
# each covered file's byte extent in signal_covered_end, and a classified
# endpoint past that extent means an append landed after the verdict, so the
# absorb must be refused and the file decided fresh next cycle. Unit level is
# sufficient here: the predicate is the only new decision logic, and its two
# call sites (the enqueue and benign refusal branches) are already exercised
# end-to-end for the endpoint-equals-stamp case by
# tests/fm-watch-triage.test.sh::test_covered_status_absorbs_beside_benign_sibling.
test_covered_absorbable_scopes_to_verdict_extent() {
  local f=/tmp/covered.status
  signal_covered_end=" $f|120"
  signal_covered_absorbable "$f" 121 \
    && fail "an endpoint past the verdict's extent must refuse the absorb"
  signal_covered_absorbable "$f" 500 \
    && fail "an endpoint far past the verdict's extent must refuse the absorb"
  signal_covered_absorbable "$f" 120 \
    || fail "an endpoint equal to the verdict's extent must absorb"
  signal_covered_absorbable "$f" 119 \
    || fail "an endpoint short of the verdict's extent must absorb"
  # No endpoint record means the probe could not classify the file, so there is
  # nothing to commit and nothing to swallow.
  signal_covered_absorbable "$f" '' \
    || fail "an unclassified file must not be refused"
  # A stamp this cycle never recorded, or one no size reader could parse, is not
  # evidence of anything: refuse rather than absorb against an unknown extent.
  signal_covered_end=" /tmp/other.status|120"
  signal_covered_absorbable "$f" 10 \
    && fail "a file with no recorded verdict extent must refuse the absorb"
  signal_covered_end=" $f|"
  signal_covered_absorbable "$f" 10 \
    && fail "an empty recorded extent must refuse the absorb"
  signal_covered_end=" $f|12x"
  signal_covered_absorbable "$f" 10 \
    && fail "a non-numeric recorded extent must refuse the absorb"
  signal_covered_end=" $f|120"
  signal_covered_absorbable "$f" 1x \
    && fail "a non-numeric endpoint must refuse the absorb"
  signal_covered_end=
  pass "a covered absorb is refused unless its endpoint stays within the extent the verdict judged"
}

test_lane_classifier() {
  write_meta pc02-task opencode pc02-llamaswap/qwen3.6-35b-a3b-dispatch
  write_meta cloud-task claude claude-sonnet-5
  pc02_lane_task pc02-task || fail "opencode+pc02 meta should classify as a pc02 lane"
  pc02_lane_task cloud-task && fail "claude meta must not classify as a pc02 lane"
  pc02_lane_task absent-task && fail "missing meta must not classify as a pc02 lane"
  pass "pc02_lane_task classifies by harness=opencode plus pc02-llamaswap/* model"
}

test_idle_floor_holds_escalation_below_600s() {
  reset_case
  write_meta pc02-task opencode pc02-llamaswap/qwen3.6-35b-a3b-dispatch
  since_file="$STATE/.stale-since-x1"
  esc_file="$STATE/.wedge-escalations-x1"
  echo "$(( $(date +%s) - 300 ))" > "$since_file"
  wedge_timer_check win1 "$since_file" test "$esc_file" pc02-task hash
  [ ! -s "$WAKES_LOG" ] || fail "300s idle must stay under the 600s pc02 floor: $(cat "$WAKES_LOG")"
  pass "a pc02 lane idle 300s does not escalate despite the 240s default threshold"
}

test_fresh_loop_step_resets_timer_instead_of_escalating() {
  reset_case
  write_meta pc02-task opencode pc02-llamaswap/qwen3.6-35b-a3b-dispatch
  since_file="$STATE/.stale-since-x2"
  esc_file="$STATE/.wedge-escalations-x2"
  echo "$(( $(date +%s) - 700 ))" > "$since_file"
  bind_session pc02-task
  log_step_at "$(date -u -d '-60 seconds' +%Y-%m-%dT%H:%M:%S.000Z)"
  wedge_timer_check win2 "$since_file" test "$esc_file" pc02-task hash
  [ ! -s "$WAKES_LOG" ] || fail "a fresh loop step must absorb, not escalate: $(cat "$WAKES_LOG")"
  [ -s "$since_file" ] || fail "absorb must restart the quiet-spell timer"
  [ "$(( $(date +%s) - $(cat "$since_file") ))" -lt 60 ] || fail "restarted timer should be recent"
  pass "a loop step newer than the quiet spell restarts the timer without escalation"
}

test_stale_log_escalates_past_floor() {
  reset_case
  write_meta pc02-task opencode pc02-llamaswap/qwen3.6-35b-a3b-dispatch
  since_file="$STATE/.stale-since-x3"
  esc_file="$STATE/.wedge-escalations-x3"
  echo "$(( $(date +%s) - 700 ))" > "$since_file"
  bind_session pc02-task
  log_step_at "$(date -u -d '-2 hours' +%Y-%m-%dT%H:%M:%S.000Z)"
  wedge_timer_check win3 "$since_file" test "$esc_file" pc02-task hash
  grep -q "possible wedge" "$WAKES_LOG" || fail "700s idle with only stale loop steps must escalate"
  pass "a pc02 lane past the floor with no fresh loop step still escalates"
}

test_non_pc02_lane_keeps_default_threshold() {
  reset_case
  write_meta cloud-task claude claude-sonnet-5
  since_file="$STATE/.stale-since-x4"
  esc_file="$STATE/.wedge-escalations-x4"
  echo "$(( $(date +%s) - 300 ))" > "$since_file"
  wedge_timer_check win4 "$since_file" test "$esc_file" cloud-task hash
  grep -q "possible wedge" "$WAKES_LOG" || fail "a non-pc02 lane idle 300s must escalate at the 240s default"
  pass "non-pc02 lanes keep the default escalation threshold"
}

test_other_sessions_steps_do_not_absorb() {
  reset_case
  write_meta pc02-task opencode pc02-llamaswap/qwen3.6-35b-a3b-dispatch
  since_file="$STATE/.stale-since-x5"
  esc_file="$STATE/.wedge-escalations-x5"
  echo "$(( $(date +%s) - 700 ))" > "$since_file"
  bind_session pc02-task ses_mine
  log_step_at "$(date -u -d '-30 seconds' +%Y-%m-%dT%H:%M:%S.000Z)" ses_someone_else
  wedge_timer_check win5 "$since_file" test "$esc_file" pc02-task hash
  grep -q "possible wedge" "$WAKES_LOG" \
    || fail "another opencode session's fresh steps must not mask this lane's wedge"
  pass "a fresh step from a different opencode session does not absorb the wedge"
}

test_unbound_session_does_not_absorb() {
  reset_case
  write_meta pc02-task opencode pc02-llamaswap/qwen3.6-35b-a3b-dispatch
  since_file="$STATE/.stale-since-x6"
  esc_file="$STATE/.wedge-escalations-x6"
  echo "$(( $(date +%s) - 700 ))" > "$since_file"
  log_step_at "$(date -u -d '-30 seconds' +%Y-%m-%dT%H:%M:%S.000Z)"
  wedge_timer_check win6 "$since_file" test "$esc_file" pc02-task hash
  grep -q "possible wedge" "$WAKES_LOG" \
    || fail "with no recorded session binding the absorb must not fire"
  pass "no session binding means no loop-step absorb"
}

test_absorb_clears_write_tracking() {
  reset_case
  write_meta pc02-task opencode pc02-llamaswap/qwen3.6-35b-a3b-dispatch
  since_file="$STATE/.stale-since-x7"
  esc_file="$STATE/.wedge-escalations-x7"
  echo "$(( $(date +%s) - 700 ))" > "$since_file"
  bind_session pc02-task
  log_step_at "$(date -u -d '-30 seconds' +%Y-%m-%dT%H:%M:%S.000Z)"
  key=$(window_key win7)
  echo "$(( $(date +%s) - 7200 ))" > "$STATE/.writing-since-$key"
  : > "$STATE/.writing-resurfaced-$key"
  wedge_timer_check win7 "$since_file" test "$esc_file" pc02-task hash
  [ ! -e "$STATE/.writing-since-$key" ] \
    || fail "the absorb's timer reset must drop the stale write-deferral chain"
  [ ! -e "$STATE/.writing-resurfaced-$key" ] \
    || fail "the absorb's timer reset must drop the stale write re-surface marker"
  pass "a loop-step absorb clears write tracking like every other timer reset"
}

# wedge_idle_since routes by the task's harness: an OpenCode worker's age comes
# from bin/fm-opencode-context-usage.sh bound to its recorded session file, not
# from the Claude transcript reader. Two stubs with different ages prove which
# reader actually ran.
test_wedge_idle_since_routes_opencode_reader() {
  reset_case
  local wt="$TMP_ROOT/route-wt" claude_args="$TMP_ROOT/route-claude-args" opencode_args="$TMP_ROOT/route-opencode-args" out before after
  mkdir -p "$wt"
  rm -f "$STATE/opencode-task.busy-state" "$STATE/opencode-task.busy-gen" "$claude_args" "$opencode_args"
  write_meta opencode-task opencode pc02-llamaswap/qwen3.6-35b-a3b-dispatch
  printf 'worktree=%s\n' "$wt" >> "$STATE/opencode-task.meta"
  bind_session opencode-task ses_oc
  # shellcheck disable=SC2016 # the stub's $* and $FM_TEST_* expand when it runs.
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" > "$FM_TEST_CLAUDE_ARGS"\nprintf "context_tokens=1 band=ok age_seconds=999999\\n"\n' > "$TMP_ROOT/claude-usage.sh"
  # shellcheck disable=SC2016 # the stub's $* and $FM_TEST_* expand when it runs.
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" > "$FM_TEST_OPENCODE_ARGS"\nprintf "context_tokens=1 band=ok age_seconds=100 harness=opencode\\n"\n' > "$TMP_ROOT/opencode-usage.sh"
  chmod 0700 "$TMP_ROOT/claude-usage.sh" "$TMP_ROOT/opencode-usage.sh"
  before=$(date +%s)
  out=$(FM_CONTEXT_USAGE_BIN="$TMP_ROOT/claude-usage.sh" \
    FM_OPENCODE_CONTEXT_USAGE_BIN="$TMP_ROOT/opencode-usage.sh" \
    FM_TEST_CLAUDE_ARGS="$claude_args" FM_TEST_OPENCODE_ARGS="$opencode_args" \
    wedge_idle_since opencode-task)
  after=$(date +%s)
  [ -n "$out" ] && [ "$out" -ge $((before - 100)) ] && [ "$out" -le $((after - 100)) ] \
    || fail "OpenCode task age came from the wrong reader: $out not in [$((before - 100)), $((after - 100))]"
  [ ! -s "$claude_args" ] || fail "the Claude reader ran for an OpenCode task: $(cat "$claude_args")"
  grep -qF -- "--worktree $wt" "$opencode_args" || fail "the OpenCode reader was not given the task worktree"
  grep -qF -- "--session-file $STATE/opencode-task.opencode-session" "$opencode_args" \
    || fail "the OpenCode reader was not bound to the task's session file"
  write_meta claude-task claude claude-sonnet-4
  printf 'worktree=%s\n' "$wt" >> "$STATE/claude-task.meta"
  rm -f "$STATE/claude-task.busy-state" "$STATE/claude-task.busy-gen" "$claude_args" "$opencode_args"
  before=$(date +%s)
  out=$(FM_CONTEXT_USAGE_BIN="$TMP_ROOT/claude-usage.sh" \
    FM_OPENCODE_CONTEXT_USAGE_BIN="$TMP_ROOT/opencode-usage.sh" \
    FM_TEST_CLAUDE_ARGS="$claude_args" FM_TEST_OPENCODE_ARGS="$opencode_args" \
    wedge_idle_since claude-task)
  after=$(date +%s)
  [ -n "$out" ] && [ "$out" -ge $((before - 999999)) ] && [ "$out" -le $((after - 999999)) ] \
    || fail "Claude task age came from the wrong reader: $out not in [$((before - 999999)), $((after - 999999))]"
  [ ! -s "$opencode_args" ] || fail "the OpenCode reader ran for a Claude task: $(cat "$opencode_args")"
  # A task meta with no harness= line keeps the Claude reader.
  printf 'window=firstmate:fm-no-harness\nkind=ship\nworktree=%s\n' "$wt" > "$STATE/no-harness-task.meta"
  rm -f "$STATE/no-harness-task.busy-state" "$STATE/no-harness-task.busy-gen" "$claude_args" "$opencode_args"
  before=$(date +%s)
  out=$(FM_CONTEXT_USAGE_BIN="$TMP_ROOT/claude-usage.sh" \
    FM_OPENCODE_CONTEXT_USAGE_BIN="$TMP_ROOT/opencode-usage.sh" \
    FM_TEST_CLAUDE_ARGS="$claude_args" FM_TEST_OPENCODE_ARGS="$opencode_args" \
    wedge_idle_since no-harness-task)
  after=$(date +%s)
  [ -n "$out" ] && [ "$out" -ge $((before - 999999)) ] && [ "$out" -le $((after - 999999)) ] \
    || fail "a task with no harness= line must keep the Claude reader: $out"
  [ -s "$claude_args" ] || fail "the Claude reader did not run for a task with no harness= line"
  [ ! -s "$opencode_args" ] || fail "the OpenCode reader ran for a task with no harness= line: $(cat "$opencode_args")"
  pass "the idle-seed read routes OpenCode tasks to the OpenCode reader"
}

# The OpenCode route's fallback paths: a missing or unreadable session file, or
# a reader answer that matched only by worktree, seeds nothing instead of
# borrowing a prior tenant's age, and a missing/non-executable reader or a
# non-zero, empty, malformed, or unknown-band read likewise seeds no idle
# evidence.
test_wedge_idle_since_opencode_fallbacks() {
  reset_case
  local wt="$TMP_ROOT/fallback-wt" opencode_args="$TMP_ROOT/fallback-oc-args" out
  mkdir -p "$wt"
  rm -f "$opencode_args"
  write_meta oc-missing-session opencode pc02-llamaswap/qwen3.6-35b-a3b-dispatch
  printf 'worktree=%s\n' "$wt" >> "$STATE/oc-missing-session.meta"
  rm -f "$STATE/oc-missing-session.opencode-session" "$STATE/oc-missing-session.busy-state" "$STATE/oc-missing-session.busy-gen"
  cat > "$TMP_ROOT/fallback-opencode.sh" <<'SH'
#!/bin/sh
printf '%s\n' "$*" > "$FM_TEST_OPENCODE_ARGS"
case "${FM_TEST_OC_MODE:-ok}" in
  ok) printf 'context_tokens=1 band=restart age_seconds=50 harness=opencode\n' ;;
  matchworktree) printf 'context_tokens=1 window=262144 percent=0.0 warn_tokens=150000 restart_tokens=250000 band=restart harness=opencode session=prior age_seconds=50 match=worktree\n' ;;
  nonzero) exit 1 ;;
  empty) : ;;
  malformed) printf 'garbage output without an age\n' ;;
  unknown) printf 'context_tokens=0 band=unknown age_seconds=unknown\n' ;;
  timeout) sleep 5; printf 'context_tokens=1 band=restart age_seconds=50 harness=opencode\n' ;;
esac
SH
  chmod 0700 "$TMP_ROOT/fallback-opencode.sh"
  out=$(FM_OPENCODE_CONTEXT_USAGE_BIN="$TMP_ROOT/fallback-opencode.sh" \
    FM_TEST_OPENCODE_ARGS="$opencode_args" FM_TEST_OC_MODE=ok \
    wedge_idle_since oc-missing-session)
  [ -z "$out" ] || fail "a missing session file must seed nothing: $out"
  [ ! -s "$opencode_args" ] || fail "a missing session file must not invoke the reader: $(cat "$opencode_args")"
  # An unreadable (dangling) session file also seeds nothing.
  rm -f "$opencode_args"
  write_meta oc-unreadable-session opencode pc02-llamaswap/qwen3.6-35b-a3b-dispatch
  printf 'worktree=%s\n' "$wt" >> "$STATE/oc-unreadable-session.meta"
  ln -s "$TMP_ROOT/does-not-exist" "$STATE/oc-unreadable-session.opencode-session"
  out=$(FM_OPENCODE_CONTEXT_USAGE_BIN="$TMP_ROOT/fallback-opencode.sh" \
    FM_TEST_OPENCODE_ARGS="$opencode_args" FM_TEST_OC_MODE=ok \
    wedge_idle_since oc-unreadable-session)
  [ -z "$out" ] || fail "an unreadable session file must seed nothing: $out"
  [ ! -s "$opencode_args" ] || fail "an unreadable session file must not invoke the reader: $(cat "$opencode_args")"
  # An empty readable session file whose reader matches only by worktree seeds
  # nothing: a prior tenant's age never becomes this task's idle seed.
  write_meta oc-worktree-match opencode pc02-llamaswap/qwen3.6-35b-a3b-dispatch
  printf 'worktree=%s\n' "$wt" >> "$STATE/oc-worktree-match.meta"
  : > "$STATE/oc-worktree-match.opencode-session"
  rm -f "$opencode_args"
  out=$(FM_OPENCODE_CONTEXT_USAGE_BIN="$TMP_ROOT/fallback-opencode.sh" \
    FM_TEST_OPENCODE_ARGS="$opencode_args" FM_TEST_OC_MODE=matchworktree \
    wedge_idle_since oc-worktree-match)
  [ -z "$out" ] || fail "a worktree-only match must seed nothing: $out"
  grep -q -- '--session-file' "$opencode_args" || fail "a readable session file must be passed as a binding: $(cat "$opencode_args")"
  # Missing and non-executable readers seed nothing.
  write_meta oc-broken-reader opencode pc02-llamaswap/qwen3.6-35b-a3b-dispatch
  printf 'worktree=%s\n' "$wt" >> "$STATE/oc-broken-reader.meta"
  printf 'ses_broken\n' > "$STATE/oc-broken-reader.opencode-session"
  out=$(FM_OPENCODE_CONTEXT_USAGE_BIN="$TMP_ROOT/no-such-reader.sh" wedge_idle_since oc-broken-reader)
  [ -z "$out" ] || fail "a missing OpenCode reader must seed nothing: $out"
  printf '#!/bin/sh\nprintf "age_seconds=50\\n"\n' > "$TMP_ROOT/nonexec-opencode.sh"
  chmod 0600 "$TMP_ROOT/nonexec-opencode.sh"
  out=$(FM_OPENCODE_CONTEXT_USAGE_BIN="$TMP_ROOT/nonexec-opencode.sh" wedge_idle_since oc-broken-reader)
  [ -z "$out" ] || fail "a non-executable OpenCode reader must seed nothing: $out"
  # Non-zero, empty, malformed, and unknown-band reads seed nothing.
  for mode in nonzero empty malformed unknown; do
    out=$(FM_OPENCODE_CONTEXT_USAGE_BIN="$TMP_ROOT/fallback-opencode.sh" \
      FM_TEST_OPENCODE_ARGS="$opencode_args" FM_TEST_OC_MODE="$mode" \
      wedge_idle_since oc-broken-reader)
    [ -z "$out" ] || fail "an OpenCode reader in $mode mode must seed nothing: $out"
  done
  # A hung reader is bounded by the short timeout and seeds nothing.
  local start elapsed
  start=$(date +%s)
  out=$(FM_OPENCODE_CONTEXT_USAGE_BIN="$TMP_ROOT/fallback-opencode.sh" \
    FM_TEST_OPENCODE_ARGS="$opencode_args" FM_TEST_OC_MODE=timeout \
    FM_CLASSIFY_CONTEXT_TIMEOUT=1 wedge_idle_since oc-broken-reader)
  elapsed=$(( $(date +%s) - start ))
  [ -z "$out" ] || fail "a timed-out OpenCode reader must seed nothing: $out"
  [ "$elapsed" -lt 5 ] || fail "a hung OpenCode reader was not bounded by the short timeout (${elapsed}s)"
  pass "the OpenCode idle-seed read handles its fallback inputs without inventing evidence"
}

test_lane_classifier
test_covered_absorbable_scopes_to_verdict_extent
test_idle_floor_holds_escalation_below_600s
test_fresh_loop_step_resets_timer_instead_of_escalating
test_stale_log_escalates_past_floor
test_non_pc02_lane_keeps_default_threshold
test_other_sessions_steps_do_not_absorb
test_unbound_session_does_not_absorb
test_absorb_clears_write_tracking
test_fresh_step_survives_other_sessions_log_traffic
test_wedge_idle_since_routes_opencode_reader
test_wedge_idle_since_opencode_fallbacks

echo "# all fm-watch-pc02-cadence tests passed"
