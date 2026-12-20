#!/usr/bin/env bash
# tests/fm-spawn-lane-gate.test.sh - behavior tests for fm-spawn.sh's quota
# lane admission on the two non-Claude lanes, the caller side of
# bin/fm-dispatch-quota-cap.sh's --lane mode (that script's own contract lives
# in tests/fm-dispatch-quota-cap.test.sh, and the Claude lane's caller side in
# tests/fm-spawn-claude-runway.test.sh). A fresh agy or opencode-go worker
# whose lane is over pace or exhausted is deferred with exit 75 and leaves its
# backlog item queued; a model-less agy worker is gated on both agy pools; an
# unavailable reading stays tight; --over-pace stays refused outside the gated
# pool. The gate reads the fixture supplied in FM_DISPATCH_QUOTA_JSON, so no
# test reaches the network, and every assertion here lands before any launch
# mechanism runs.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-lane-gate)

make_case() {  # <name> <task-id> <harness>
  local name=$1 id=$2 harness=$3 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(fm_fakebin "$case_dir/fake")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
window_state=${BASH_SOURCE[0]}.window
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
  *pane_current_command*) printf '%s\n' "${FM_FAKE_PANE_CMD:-firstmate}"; exit 0 ;;
  *capture-pane*) printf 'working\nesc to cancel\n'; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows)
    [ -z "${FM_FAKE_WINDOWS:-}" ] || printf '%s\n' "$FM_FAKE_WINDOWS"
    [ ! -f "$window_state" ] || cat "$window_state"
    exit 0 ;;
  new-window)
    previous=
    for arg in "$@"; do
      [ "$previous" != -n ] || printf '%s\n' "$arg" > "$window_state"
      previous=$arg
    done
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  cat > "$fakebin/agy" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = models ]; then
  printf 'gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n'
  printf 'gemini-3.8-flash-medium\tGemini 3.8 Flash (Medium)\n'
  printf 'gemini-3.8-flash-low\tGemini 3.8 Flash (Low)\n'
  printf 'claude-opus-5-5-medium\tClaude Opus 5.5 (Medium)\n'
  exit 0
fi
echo "fake agy must never execute" >&2
exit 9
SH
  chmod +x "$fakebin/agy"
  fm_fake_exit0 "$fakebin" treehouse
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf '%s\n' "$harness" > "$home/config/crew-harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  touch "$home/state/.last-watcher-beat"
  mkdir -p "$home/data/$id"
  printf '# Task\n## Captain'"'"'s intent\nbrief for %s\n\n## Firstmate spec\nExercise the lane gate.\n' "$id" > "$home/data/$id/brief.md"
  printf 'MemTotal:       14000000 kB\nMemAvailable:    8388608 kB\n' > "$home/meminfo"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin"
}

read_case() {  # <record>
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR <<EOF
$1
EOF
}

run_spawn() {  # <home> <proj> <wt> <fakebin> <id> <quota> [extra spawn args...]
  local home=$1 proj=$2 wt=$3 fakebin=$4 id=$5 quota=$6
  shift 6
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$wt" TMUX="fake,1,0" \
    FM_AGY_READY_POLLS=4 FM_AGY_POLL_INTERVAL=0 FM_AGY_MODELS_TIMEOUT=1 \
    CLAUDE_CONFIG_DIR='' PATH="$fakebin:$PATH" \
    FM_DISPATCH_QUOTA_JSON="$quota" \
    FM_MEMINFO_OVERRIDE="$home/meminfo" \
    "$SPAWN" "$id" "$proj" --mode no-mistakes --yolo off "$@" 2>&1
}

# agy_quota <file> <scenario>
# scenario: healthy | week-ahead | week-ahead-gpt | week-exhausted | down
agy_quota() {
  python3 - "$1" "$2" <<'PY'
import json, sys
from datetime import datetime, timedelta, timezone
f, scenario = sys.argv[1:]
gen = datetime(2026, 12, 15, 12, 0, tzinfo=timezone.utc)
resets = gen + timedelta(hours=4)
week_resets = gen + timedelta(days=6)
windows = [
    {"id": "gemini_5h", "kind": "session", "percentRemaining": 80,
     "resetsAt": resets.isoformat().replace("+00:00", "Z"),
     "pace": {"status": "on_track"}},
    {"id": "gemini_weekly", "kind": "weekly", "percentRemaining": 70,
     "resetsAt": week_resets.isoformat().replace("+00:00", "Z"),
     "pace": {"status": "on_track"}},
    {"id": "claude_gpt_5h", "kind": "session", "percentRemaining": 90,
     "resetsAt": resets.isoformat().replace("+00:00", "Z"),
     "pace": {"status": "on_track"}},
    {"id": "claude_gpt_weekly", "kind": "weekly", "percentRemaining": 90,
     "resetsAt": week_resets.isoformat().replace("+00:00", "Z"),
     "pace": {"status": "on_track"}},
]
entries = [
    {"scope": "gemini", "effectivePercentRemaining": 75,
     "runway": {"status": "ok"}, "pace": {"status": "on_track", "aheadWindowIds": []}},
    {"scope": "claude_gpt", "effectivePercentRemaining": 90,
     "runway": {"status": "ok"}, "pace": {"status": "on_track", "aheadWindowIds": []}},
]
if scenario == "week-ahead":
    windows[1]["pace"] = {"status": "ahead", "burnMultiple": 2.5}
    entries[0]["pace"] = {"status": "ahead", "aheadWindowIds": ["gemini_weekly"]}
elif scenario == "week-ahead-gpt":
    windows[3]["pace"] = {"status": "ahead", "burnMultiple": 2.5}
    entries[1]["pace"] = {"status": "ahead", "aheadWindowIds": ["claude_gpt_weekly"]}
elif scenario == "week-exhausted":
    windows[1]["percentRemaining"] = 0
    windows[1]["pace"] = {"status": "exhausted_now"}
    entries[0]["runway"] = {"status": "exhausted_now"}
entry = {
    "provider": "agy",
    "state": {"status": "ok"},
    "windows": windows,
    "quotaSemantics": {"effectiveAvailability": entries},
}
if scenario == "down":
    entry["windows"] = []
    entry["state"] = {"status": "unavailable"}
json.dump({"generatedAt": gen.isoformat().replace("+00:00", "Z"),
           "schemaVersion": 5, "providers": [entry]}, open(f, "w"))
PY
}

# opencode_quota <file> <scenario>  (scenario: exhausted | ahead-week | down)
opencode_quota() {
  python3 - "$1" "$2" <<'PY'
import json, sys
from datetime import datetime, timedelta, timezone
f, scenario = sys.argv[1:]
gen = datetime(2026, 12, 15, 12, 0, tzinfo=timezone.utc)
resets = gen + timedelta(hours=4)
week_resets = gen + timedelta(days=6)
windows = [
    {"id": "rolling", "kind": "session", "percentRemaining": 80,
     "resetsAt": resets.isoformat().replace("+00:00", "Z"),
     "pace": {"status": "on_track"}},
    {"id": "weekly", "kind": "weekly", "percentRemaining": 70,
     "resetsAt": week_resets.isoformat().replace("+00:00", "Z"),
     "pace": {"status": "on_track"}},
]
if scenario == "exhausted":
    windows[0]["percentRemaining"] = 0
    windows[0]["pace"] = {"status": "exhausted_now"}
elif scenario == "ahead-week":
    windows[1]["pace"] = {"status": "ahead", "burnMultiple": 2.5}
entry = {"provider": "opencode-go", "windows": windows,
         "state": {"status": "ok"}}
if scenario == "down":
    entry["windows"] = []
    entry["state"] = {"status": "unavailable"}
json.dump({"generatedAt": gen.isoformat().replace("+00:00", "Z"),
           "schemaVersion": 5, "providers": [entry]}, open(f, "w"))
PY
}

test_agy_over_pace_week_is_deferred() {
  local id rec out rc quota
  id=lane-agy-ahead
  rec=$(make_case agy-ahead "$id" agy)
  read_case "$rec"
  quota="$CASE_DIR/quota.json"
  agy_quota "$quota" week-ahead
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$quota" \
    --harness agy --model gemini-3.8-flash-low)
  rc=$?
  [ "$rc" -eq 75 ] || fail "an over-pace agy week must defer with exit 75, got $rc: $out"
  assert_contains "$out" "deferred: the agy worker lane has no headroom" \
    "the deferral must name the lane: $out"
  assert_contains "$out" "over pace: gemini_weekly" \
    "the deferral must name the ahead window: $out"
  assert_contains "$out" "backlog item stays queued" \
    "the deferral must say the item stays queued: $out"
  [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "a deferred task must leave no record: $out"
  pass "fm-spawn: an over-pace agy week defers before any record exists"
}
test_agy_over_pace_week_is_deferred

test_agy_claude_gpt_week_ahead_is_deferred() {
  local id rec out rc quota
  id=lane-agy-gpt
  rec=$(make_case agy-gpt "$id" agy)
  read_case "$rec"
  quota="$CASE_DIR/quota.json"
  agy_quota "$quota" week-ahead-gpt
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$quota" \
    --harness agy --model claude-opus-5-5-medium)
  rc=$?
  [ "$rc" -eq 75 ] || fail "an over-pace claude_gpt agy week must defer, got $rc: $out"
  assert_contains "$out" "over pace: claude_gpt_weekly" \
    "the deferral must name the claude_gpt window: $out"
  [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "a deferred task must leave no record: $out"
  pass "fm-spawn: an agy Claude-model worker reads the claude_gpt pool"
}
test_agy_claude_gpt_week_ahead_is_deferred

test_agy_model_less_spawn_is_gated_on_both_pools() {
  local id rec out rc quota
  id=lane-agy-nomodel-gemini
  rec=$(make_case agy-nomodel-gemini "$id" agy)
  read_case "$rec"
  quota="$CASE_DIR/quota.json"
  agy_quota "$quota" week-ahead
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$quota" \
    --harness agy)
  rc=$?
  [ "$rc" -eq 75 ] || fail "a model-less agy spawn must defer when the gemini pool is over pace, got $rc: $out"
  assert_contains "$out" "over pace: gemini_weekly" \
    "the model-less deferral must name the gemini window: $out"
  [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "a deferred task must leave no record: $out"
  id=lane-agy-nomodel-gpt
  rec=$(make_case agy-nomodel-gpt "$id" agy)
  read_case "$rec"
  quota="$CASE_DIR/quota.json"
  agy_quota "$quota" week-ahead-gpt
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$quota" \
    --harness agy)
  rc=$?
  [ "$rc" -eq 75 ] || fail "a model-less agy spawn must defer when the claude_gpt pool is over pace, got $rc: $out"
  assert_contains "$out" "over pace: claude_gpt_weekly" \
    "the model-less deferral must name the claude_gpt window: $out"
  [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "a deferred task must leave no record: $out"
  id=lane-agy-nomodel-ok
  rec=$(make_case agy-nomodel-ok "$id" agy)
  read_case "$rec"
  quota="$CASE_DIR/quota.json"
  agy_quota "$quota" healthy
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$quota" \
    --harness agy)
  rc=$?
  [ "$rc" -eq 0 ] || fail "a model-less agy spawn on two healthy pools must launch, got $rc: $out"
  [ -f "$HOME_DIR/state/$id.meta" ] || fail "the admitted model-less launch published no record: $out"
  pass "fm-spawn: a model-less agy spawn is gated on the stricter of both pools"
}
test_agy_model_less_spawn_is_gated_on_both_pools

test_agy_exhausted_week_is_deferred() {
  local id rec out rc quota
  id=lane-agy-week0
  rec=$(make_case agy-week0 "$id" agy)
  read_case "$rec"
  quota="$CASE_DIR/quota.json"
  agy_quota "$quota" week-exhausted
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$quota" \
    --harness agy --model gemini-3.8-flash-low)
  rc=$?
  [ "$rc" -eq 75 ] || fail "an exhausted agy week must defer with exit 75, got $rc: $out"
  assert_contains "$out" "weekly allowance is exhausted" \
    "the deferral must name the exhausted week: $out"
  [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "a deferred task must leave no record: $out"
  pass "fm-spawn: an exhausted agy week defers the fresh worker"
}
test_agy_exhausted_week_is_deferred

test_agy_unavailable_reading_stays_tight() {
  local id rec out rc quota
  id=lane-agy-down
  rec=$(make_case agy-down "$id" agy)
  read_case "$rec"
  quota="$CASE_DIR/quota.json"
  agy_quota "$quota" down
  # An unavailable reading is tight, never silently within pace: with a live
  # lane on the same lane the gate defers like an exhausted one.
  cat > "$HOME_DIR/state/other-lane.meta" <<META
window=firstmate:fm-other-lane
endpoint_task_id=other-lane
harness=agy
model=gemini-3.8-flash-low
kind=ship
backend=tmux
META
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$quota" \
    --harness agy --model gemini-3.8-flash-low)
  rc=$?
  [ "$rc" -eq 75 ] || fail "an unavailable agy reading with a live lane must defer, got $rc: $out"
  assert_contains "$out" "deferred: the agy worker lane has no headroom" \
    "the deferral must name the lane: $out"
  assert_contains "$out" "quota reading unavailable" \
    "the deferral must say the reading was unavailable: $out"
  [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "a deferred task must leave no record: $out"
  pass "fm-spawn: an unavailable agy reading stays tight against a live lane"
}
test_agy_unavailable_reading_stays_tight

test_agy_malformed_reading_refuses() {
  local id rec out rc quota
  id=lane-agy-bad
  rec=$(make_case agy-bad "$id" agy)
  read_case "$rec"
  quota="$CASE_DIR/quota.json"
  printf '%s' '{"schemaVersion":6,"providers":[]}' > "$quota"
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$quota" \
    --harness agy --model gemini-3.8-flash-low)
  rc=$?
  [ "$rc" -eq 1 ] || fail "an unevaluable agy reading must refuse with exit 1, got $rc: $out"
  assert_contains "$out" "the agy quota lane reading could not be evaluated" \
    "the refusal must name the lane: $out"
  [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "a refused task must leave no record: $out"
  pass "fm-spawn: an unevaluable agy reading refuses rather than launches"
}
test_agy_malformed_reading_refuses

test_opencode_go_exhausted_is_deferred() {
  local id rec out rc quota
  id=lane-oc-go
  rec=$(make_case oc-go "$id" opencode)
  read_case "$rec"
  quota="$CASE_DIR/quota.json"
  opencode_quota "$quota" exhausted
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$quota" \
    --harness opencode --model opencode-go/kimi-k2)
  rc=$?
  [ "$rc" -eq 75 ] || fail "an exhausted opencode-go lane must defer with exit 75, got $rc: $out"
  assert_contains "$out" "deferred: the opencode worker lane has no headroom" \
    "the deferral must name the lane: $out"
  assert_contains "$out" "backlog item stays queued" \
    "the deferral must say the item stays queued: $out"
  [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "a deferred task must leave no record: $out"
  pass "fm-spawn: an exhausted opencode-go lane defers the fresh worker"
}
test_opencode_go_exhausted_is_deferred

test_opencode_go_ahead_week_and_over_pace() {
  local id rec out rc quota meta
  id=lane-oc-ahead
  rec=$(make_case oc-ahead "$id" opencode)
  read_case "$rec"
  quota="$CASE_DIR/quota.json"
  opencode_quota "$quota" ahead-week
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$quota" \
    --harness opencode --model opencode-go/kimi-k2)
  rc=$?
  [ "$rc" -eq 75 ] || fail "an over-pace opencode-go week must defer, got $rc: $out"
  assert_contains "$out" "over pace: weekly" \
    "the deferral must name the ahead window: $out"
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$quota" \
    --harness opencode --model opencode-go/kimi-k2 --over-pace "captain's call")
  rc=$?
  [ "$rc" -eq 0 ] || fail "--over-pace must skip the opencode-go week block, got $rc: $out"
  assert_contains "$out" "note: opencode pace projection overridden for task $id" \
    "the override must be acknowledged after the gate ran: $out"
  meta="$HOME_DIR/state/$id.meta"
  [ -f "$meta" ] || fail "the admitted opencode-go launch published no record: $out"
  grep -qxF 'over_pace=captain'"'"'s call' "$meta" \
    || fail "the task record must carry the approval text: $(cat "$meta")"
  pass "fm-spawn: opencode-go week pace blocks unless --over-pace skips it"
}
test_opencode_go_ahead_week_and_over_pace

test_opencode_non_go_model_skips_the_gate() {
  local id rec out rc quota
  id=lane-oc-other
  rec=$(make_case oc-other "$id" opencode)
  read_case "$rec"
  quota="$CASE_DIR/quota.json"
  opencode_quota "$quota" exhausted
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$quota" \
    --harness opencode --model anthropic/claude-sonnet-4-5)
  rc=$?
  [ "$rc" -eq 0 ] || fail "a non-opencode-go model must launch past the gate, got $rc: $out"
  [ -f "$HOME_DIR/state/$id.meta" ] || fail "the admitted launch published no task record: $out"
  rm -f "$HOME_DIR/state/$id.meta"
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$quota" \
    --harness opencode --model anthropic/claude-sonnet-4-5 --over-pace "captain's call")
  rc=$?
  [ "$rc" -eq 1 ] || fail "--over-pace must be refused for a non-opencode-go model, got $rc: $out"
  assert_contains "$out" "resolved to 'opencode' with model 'anthropic/claude-sonnet-4-5'" \
    "the refusal must name the resolved harness and model: $out"
  [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "a refused task must leave no record: $out"
  pass "fm-spawn: the opencode gate follows the model, and --over-pace with it"
}
test_opencode_non_go_model_skips_the_gate

test_agy_over_pace_approval_is_accepted_by_the_gate() {
  local id rec out rc quota meta
  id=lane-agy-over
  rec=$(make_case agy-over "$id" agy)
  read_case "$rec"
  quota="$CASE_DIR/quota.json"
  agy_quota "$quota" week-ahead
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$quota" \
    --harness agy --model gemini-3.8-flash-low --over-pace "captain's call")
  rc=$?
  case "$out" in
    *"deferred: the agy worker lane"*|*"could not be evaluated"*|*"error: --over-pace applies only"*)
      fail "--over-pace must skip only the pace block for agy: $out" ;;
  esac
  [ "$rc" -eq 0 ] || fail "the admitted agy launch must succeed, got $rc: $out"
  assert_contains "$out" "note: agy pace projection overridden for task $id" \
    "the override must be acknowledged after the gate ran: $out"
  meta="$HOME_DIR/state/$id.meta"
  [ -f "$meta" ] || fail "the admitted agy launch published no task record: $out"
  grep -qxF 'over_pace=captain'"'"'s call' "$meta" \
    || fail "the task record must carry the approval text: $(cat "$meta")"
  pass "fm-spawn: --over-pace reaches the agy gate instead of being refused"
}
test_agy_over_pace_approval_is_accepted_by_the_gate

pass "fm-spawn.sh: the quota lane gate defers agy and opencode-go workers and refuses outside the pool"
