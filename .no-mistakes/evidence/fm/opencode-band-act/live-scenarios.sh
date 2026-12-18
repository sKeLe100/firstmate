#!/usr/bin/env bash
# Manual live scenarios for OpenCode context-band supervision routing.
# Drives the real product scripts from the worktree against disposable homes,
# throwaway git worktrees, real OpenCode SQLite stores, and synthetic fixtures.
set -u

ROOT=$PWD
# Shared test helpers provide disposable git repos and fake external tools
# (tmux/no-mistakes/gh) so no real supervisor/forge is touched.
# shellcheck source=tests/fm-crew-state-lib.sh
. "$ROOT/tests/fm-crew-state-lib.sh"
fm_git_identity fmtest fmtest@example.invalid

TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-opencode.XXXXXX")
LOCK_PID=
cleanup() {
  if [ -n "$LOCK_PID" ]; then
    kill "$LOCK_PID" 2>/dev/null || true
    wait "$LOCK_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

pass() { printf 'PASS: %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
section() { printf '\n=== %s ===\n' "$*"; }
expect_contains() {  # <label> <text> <needle>
  case "$2" in
    *"$3"*) pass "$1" ;;
    *) fail "$1 (missing '$3' in: $2)" ;;
  esac
}
expect_not_contains() {  # <label> <text> <needle>
  case "$2" in
    *"$3"*) fail "$1 (unexpected '$3' in: $2)" ;;
    *) pass "$1" ;;
  esac
}
expect_empty() {  # <label> <text>
  if [ -z "$2" ]; then pass "$1"; else fail "$1 (expected empty, got: $2)"; fi
}

HOME_DIR="$TMP/home"
STATE="$TMP/state"
CONFIG="$TMP/config"
DATA="$TMP/data"
PROJECTS="$TMP/projects"
mkdir -p "$HOME_DIR" "$STATE" "$CONFIG" "$DATA" "$PROJECTS" \
  "$TMP/xdg-config" "$TMP/xdg-data" "$TMP/xdg-cache"
DB="$TMP/opencode/opencode.db"
MODELS="$TMP/models.json"
mkdir -p "$TMP/opencode"
printf '%s\n' '{"opencode-go":{"models":{"deepseek-v4.1-flash":{"limit":{"context":200000}}}}}' > "$MODELS"
FB=$(make_fakebin "$TMP")
# Fake tmux answers the recorded meta windows so crew-state's pane probe sees
# the synthetic task pane as present.
cat > "$FB/tmux" <<'SH'
#!/usr/bin/env bash
set -u
[ "${FM_FAKE_TMUX_UNREADABLE:-0}" = 1 ] && { printf 'no current client\n' >&2; exit 1; }
case "${1:-}" in
  list-windows)
    if [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ] || [ "${FM_FAKE_TMUX_WINDOW_GONE:-0}" = 1 ]; then
      printf 'other-window\n'
    else
      sed -n 's/^window=[^:]*://p' "${FM_STATE_OVERRIDE:?}"/*.meta 2>/dev/null
    fi ;;
  display-message)
    [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ] && exit 1
    printf '%%1\n' ;;
  capture-pane)
    [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ] && exit 1
    if [ "${FM_FAKE_BUSY:-0}" = 1 ]; then printf 'work in progress\n%s\n' "${FM_FAKE_BUSY_TEXT:-esc to interrupt}"
    else printf 'all quiet\n> \n'; fi ;;
esac
exit 0
SH
chmod 0700 "$FB/tmux"
mkdir -p "$TMP/wt-restart" "$TMP/wt-warn" "$TMP/wt-ok" "$TMP/wt-wedge" \
  "$TMP/wt-reuse" "$TMP/wt-claude" "$TMP/wt-custom" "$TMP/wt-custom-ok"
for wt in wt-restart wt-warn wt-ok wt-wedge wt-reuse wt-claude wt-custom wt-custom-ok; do
  make_repo_on_branch "$TMP/$wt" "fm/$wt"
done
mkdir -p "$TMP/wt-custom/config"
printf 'warn=100\nrestart=200\n' > "$TMP/wt-custom/config/context-thresholds"

# Real SQLite store: each session has a distinct tenant worktree and token use.
python3 - "$DB" "$TMP" <<'PY'
import json, sqlite3, sys, time
db, tmp = sys.argv[1], sys.argv[2]
now_ms = int(time.time() * 1000)
con = sqlite3.connect(db)
con.executescript(
    "CREATE TABLE session (id text PRIMARY KEY, directory text, parent_id text,"
    " model text, time_updated integer);"
    "CREATE TABLE message (id text PRIMARY KEY, session_id text,"
    " time_created integer, data text);"
)
rows = [
    ("sid_restart", tmp + "/wt-restart", now_ms - 10_000, 260000),
    ("sid_warn", tmp + "/wt-warn", now_ms - 20_000, 160000),
    ("sid_ok", tmp + "/wt-ok", now_ms - 30_000, 1000),
    ("sid_wedge", tmp + "/wt-wedge", now_ms - 120_000, 1000),
    ("sid_prior", tmp + "/wt-reuse", now_ms - 40_000, 260000),
    ("sid_custom_warn", tmp + "/wt-custom", now_ms - 50_000, 150),
    ("sid_custom_ok", tmp + "/wt-custom-ok", now_ms - 60_000, 50),
]
for i, (sid, wt, updated, tokens) in enumerate(rows):
    con.execute("INSERT INTO session VALUES (?,?,?,?,?)", (sid, wt, None, None, updated))
    data = {"role": "assistant", "providerID": "opencode-go",
            "modelID": "deepseek-v4.1-flash",
            "tokens": {"input": 1, "output": 1,
                       "cache": {"read": tokens - 2, "write": 0}}}
    con.execute("INSERT INTO message VALUES (?,?,?,?)",
                ("m_%d" % i, sid, updated - 1000, json.dumps(data)))
con.commit()
con.close()
PY

# Real Claude transcript for the Claude-routing control.
munged=$(printf '%s' "$TMP/wt-claude" | tr -c 'a-zA-Z0-9' '-')
mkdir -p "$HOME_DIR/.claude/projects/$munged"
printf '{"type":"assistant","isSidechain":false,"message":{"usage":{"input_tokens":10,"cache_creation_input_tokens":0,"cache_read_input_tokens":259990}}}\n' \
  > "$HOME_DIR/.claude/projects/$munged/session.jsonl"

write_status_task() {  # <task> <wt> <harness|-> <session-id|-> <status>
  local task=$1 wt=$2 harness=${3:--} sid=${4:--} status=$5
  {
    printf 'window=fm:fm-%s\nkind=ship\n' "$task"
    printf 'worktree=%s\n' "$wt"
    [ "$harness" = - ] || printf 'harness=%s\n' "$harness"
  } > "$STATE/$task.meta"
  if [ "$sid" != - ]; then
    printf '%s\n' "$sid" > "$STATE/$task.opencode-session"
  fi
  printf '%s\n' "$status" > "$STATE/$task.status"
  local gen
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$STATE" "$task")
  if [ "$harness" = claude ] || [ "$harness" = - ]; then
    "$ROOT/bin/fm-busy-event.sh" apply "$STATE" "$task" idle --gen "$gen" \
      --source claude-hook --event stop >/dev/null
  else
    "$ROOT/bin/fm-busy-event.sh" apply "$STATE" "$task" idle --gen "$gen" \
      --source opencode-plugin --event idle >/dev/null
  fi
}

run_cs() {  # <task> [extra env assignments...]
  local task=$1; shift
  env PATH="$FB:$PATH" HOME="$HOME_DIR" FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$STATE" \
    FM_OPENCODE_DB="$DB" FM_OPENCODE_MODELS="$MODELS" \
    XDG_CONFIG_HOME="$TMP/xdg-config" XDG_DATA_HOME="$TMP/xdg-data" \
    XDG_CACHE_HOME="$TMP/xdg-cache" "$@" \
    "$ROOT/bin/fm-crew-state.sh" "$task"
}

run_reader() {  # <wt> <session-file>
  env HOME="$HOME_DIR" FM_HOME="$1" FM_OPENCODE_DB="$DB" FM_OPENCODE_MODELS="$MODELS" \
    XDG_CONFIG_HOME="$TMP/xdg-config" XDG_DATA_HOME="$TMP/xdg-data" \
    XDG_CACHE_HOME="$TMP/xdg-cache" \
    "$ROOT/bin/fm-opencode-context-usage.sh" --worktree "$1" --session-file "$2"
}

section "S1: reader, crew-state and away-daemon classify OpenCode pause bands"
write_status_task oc-restart "$TMP/wt-restart" opencode sid_restart \
  'paused: context exhausted, relaunch to continue'
write_status_task oc-warn "$TMP/wt-warn" opencode sid_warn \
  'paused: context exhausted, relaunch to continue'
write_status_task oc-ok "$TMP/wt-ok" opencode sid_ok \
  'paused: context exhausted, relaunch to continue'
write_status_task oc-limit "$TMP/wt-restart" opencode sid_restart \
  'paused [key=session-limit]: claude session usage limit, resets 14:00'
write_status_task claude-task "$TMP/wt-claude" claude - \
  'paused: context exhausted, relaunch to continue'

line=$(run_reader "$TMP/wt-restart" "$STATE/oc-restart.opencode-session")
printf 'opencode reader (restart): %s\n' "$line"
expect_contains "real OpenCode reader reports restart at 260k/250k" "$line" 'band=restart'
expect_contains "real OpenCode reader matched the recorded session id" "$line" 'match=session'

out=$(run_cs oc-restart)
printf 'crew-state oc-restart: %s\n' "$out"
expect_contains "crew-state reports OpenCode restart pause as blocked" "$out" 'state: blocked'

out=$(run_cs oc-warn)
printf 'crew-state oc-warn: %s\n' "$out"
expect_contains "crew-state reports OpenCode warn pause as blocked" "$out" 'state: blocked'

out=$(run_cs oc-ok)
printf 'crew-state oc-ok: %s\n' "$out"
expect_contains "crew-state leaves OpenCode ok pause self-clearing" "$out" 'state: paused'

out=$(run_cs oc-limit)
printf 'crew-state oc-limit: %s\n' "$out"
expect_contains "session-limit pause stays self-clearing even at OpenCode restart band" "$out" 'state: paused'

out=$(run_cs claude-task)
printf 'crew-state claude-task: %s\n' "$out"
expect_contains "Claude worker still reads Claude transcript and blocks at restart band" "$out" 'state: blocked'

band=$(env PATH="$FB:$PATH" HOME="$HOME_DIR" FM_HOME="$TMP/wt-claude" \
  bash -c '. "$1/bin/fm-classify-lib.sh"; status_pause_context_band "$2" "" "" ""' \
  _ "$ROOT" "$TMP/wt-claude")
printf 'classify band no-harness: %s\n' "$band"
[ "$band" = restart ] || fail "harness-less worker did not keep the Claude reader (band=$band)"
pass "harness-less worker still reads Claude transcript at restart band"

# Configured thresholds are owned by the reader, not hard-coded in routing.
write_status_task oc-custom-warn "$TMP/wt-custom" opencode sid_custom_warn \
  'paused: context exhausted, relaunch to continue'
out=$(run_cs oc-custom-warn)
printf 'crew-state oc-custom-warn (warn=100): %s\n' "$out"
expect_contains "custom warn threshold drives OpenCode classification" "$out" 'state: blocked'
write_status_task oc-custom-ok "$TMP/wt-custom-ok" opencode sid_custom_ok \
  'paused: context exhausted, relaunch to continue'
out=$(run_cs oc-custom-ok)
printf 'crew-state oc-custom-ok (warn=100): %s\n' "$out"
expect_contains "below custom warn threshold stays paused" "$out" 'state: paused'

# Away daemon classifier: OpenCode ok pause -> pause; restart pause -> not pause.
daemon_classify() {  # <window> <state>
  env PATH="$FB:$PATH" HOME="$HOME_DIR" FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$2" FM_OPENCODE_DB="$DB" FM_OPENCODE_MODELS="$MODELS" \
    XDG_CONFIG_HOME="$TMP/xdg-config" XDG_DATA_HOME="$TMP/xdg-data" \
    XDG_CACHE_HOME="$TMP/xdg-cache" \
    bash -c '. "$1/bin/fm-supervise-daemon.sh"; classify_stale "$2" "$3"' \
    _ "$ROOT" "$1" "$2"
}
out=$(daemon_classify "fm:fm-oc-ok" "$STATE")
printf 'daemon classify_stale oc-ok: %s\n' "$out"
expect_contains "away daemon keeps OpenCode ok pause on pause cadence" "$out" 'pause|'
out=$(daemon_classify "fm:fm-oc-restart" "$STATE")
printf 'daemon classify_stale oc-restart: %s\n' "$out"
expect_not_contains "away daemon does not self-clear OpenCode restart pause as a wait" "$out" 'pause|'

section "S2: OpenCode reused-worktree fail-safe against a prior tenant"
write_status_task oc-missing "$TMP/wt-reuse" opencode - \
  'paused: context exhausted, relaunch to continue'
out=$(run_cs oc-missing)
printf 'crew-state missing session file: %s\n' "$out"
expect_contains "missing session file does not inherit prior tenant restart band" "$out" 'state: paused'

write_status_task oc-empty "$TMP/wt-reuse" opencode '' \
  'paused: context exhausted, relaunch to continue'
out=$(run_cs oc-empty)
printf 'crew-state empty session file: %s\n' "$out"
expect_contains "empty session file does not inherit prior tenant restart band" "$out" 'state: paused'

write_status_task oc-unwritten "$TMP/wt-reuse" opencode sid_never_written \
  'paused: context exhausted, relaunch to continue'
out=$(run_cs oc-unwritten)
printf 'crew-state unwritten session id: %s\n' "$out"
expect_contains "unwritten session id whose reader matches by worktree is rejected" "$out" 'state: paused'
direct=$(run_reader "$TMP/wt-reuse" "$STATE/oc-unwritten.opencode-session")
printf 'direct reader for unwritten id: %s\n' "$direct"
expect_contains "reader fallback really only matched the reused worktree" "$direct" 'match=worktree'

section "S3: watcher idle seed routes OpenCode to bound reader and fails safe"
WATCH_HOME="$TMP/watch-home"
mkdir -p "$WATCH_HOME/state" "$WATCH_HOME/config" "$WATCH_HOME/data" "$WATCH_HOME/projects"
write_wedge_task() {  # <task> <wt> <harness> <sid-or-->
  local task=$1 wt=$2 harness=$3 sid=$4
  {
    printf 'window=sess:fm-%s\n' "$task"
    printf 'worktree=%s\n' "$wt"
    printf 'harness=%s\n' "$harness"
  } > "$WATCH_HOME/state/$task.meta"
  if [ "$sid" != - ]; then printf '%s\n' "$sid" > "$WATCH_HOME/state/$task.opencode-session"; fi
}
write_wedge_task oc-wedge "$TMP/wt-wedge" opencode sid_wedge
write_wedge_task oc-wedge-missing "$TMP/wt-wedge" opencode -
write_wedge_task oc-wedge-empty "$TMP/wt-wedge" opencode ''
write_wedge_task oc-wedge-unwritten "$TMP/wt-wedge" opencode sid_nope
CLAUDE_CALLED="$TMP/claude-reader-called"
cat > "$TMP/claude-marker.sh" <<'SH'
#!/bin/sh
printf 'called\n' >> "$FM_TEST_CLAUDE_MARKER"
printf 'band=ok age_seconds=1\n'
SH
chmod 0700 "$TMP/claude-marker.sh"
run_wedge() {  # <task>
  env PATH="$FB:$PATH" HOME="$HOME_DIR" \
    FM_HOME="$WATCH_HOME" FM_STATE_OVERRIDE="$WATCH_HOME/state" \
    FM_DATA_OVERRIDE="$WATCH_HOME/data" FM_CONFIG_OVERRIDE="$WATCH_HOME/config" \
    FM_PROJECTS_OVERRIDE="$WATCH_HOME/projects" \
    FM_WAKE_QUEUE="$WATCH_HOME/state/.wake-queue" \
    FM_OPENCODE_DB="$DB" FM_OPENCODE_MODELS="$MODELS" \
    XDG_CONFIG_HOME="$TMP/xdg-config" XDG_DATA_HOME="$TMP/xdg-data" \
    XDG_CACHE_HOME="$TMP/xdg-cache" \
    FM_CONTEXT_USAGE_BIN="$TMP/claude-marker.sh" \
    FM_TEST_CLAUDE_MARKER="$CLAUDE_CALLED" \
    bash -c '. "$1/bin/fm-watch.sh"; wedge_idle_since "$2"' _ "$ROOT" "$1"
}
before=$(date +%s)
age=$(run_wedge oc-wedge)
after=$(date +%s)
printf 'wedge_idle_since oc-wedge: %s (expected ~%s)\n' "$age" "$((before - 120))"
case "$age" in
  ''|*[!0-9]*) fail "OpenCode idle seed was not numeric: $age" ;;
esac
[ "$age" -ge $((before - 125)) ] && [ "$age" -le $((after - 115)) ] \
  || fail "OpenCode idle seed did not come from real SQLite age_seconds=120: $age"
pass "watcher idle seed reads real OpenCode SQLite session age"
[ ! -e "$CLAUDE_CALLED" ] || fail "watcher called the Claude reader for an OpenCode task"
pass "watcher did not call the Claude reader for the OpenCode task"
for task in oc-wedge-missing oc-wedge-empty oc-wedge-unwritten; do
  age=$(run_wedge "$task")
  expect_empty "watcher fails safe (no seed) for $task" "$age"
done

section "S4: overdue open-decision reminder tick band routing and no dead fork"
make_reminder_case() {  # <name>
  local d="$TMP/rem-$1"
  mkdir -p "$d/state" "$d/config"
  printf 'worktree=unused\n' >/dev/null
  printf '%s\n' "$d"
}
run_tick() {  # <case-dir> <now> [extra env...]
  local d=$1 now=$2; shift 2
  env PATH="$FB:$PATH" HOME="$HOME_DIR" \
    FM_HOME="$d" FM_STATE_OVERRIDE="$d/state" FM_CONFIG_OVERRIDE="$d/config" \
    FM_DATA_OVERRIDE="$d/data" FM_PROJECTS_OVERRIDE="$d/projects" \
    FM_WAKE_QUEUE="$d/state/.wake-queue" \
    FM_OPENCODE_DB="$DB" FM_OPENCODE_MODELS="$MODELS" \
    XDG_CONFIG_HOME="$TMP/xdg-config" XDG_DATA_HOME="$TMP/xdg-data" \
    XDG_CACHE_HOME="$TMP/xdg-cache" \
    FM_OPEN_DECISION_OVERDUE_SECS=100 FM_OPEN_DECISION_BACKOFF_MAX_SECS=400 \
    "$@" bash -c '. "$1/bin/fm-watch.sh"; open_decision_reminder_tick "$2"; printf "%s" "$OPEN_DECISION_REMINDER"' \
    _ "$ROOT" "$now"
}

d=$(make_reminder_case oc-restart)
touch "$d/config/open-decision-reminders"
mkdir -p "$d/state"
cat > "$d/state/oc-restart.meta" <<EOF
window=sess:fm-oc-restart
worktree=$TMP/wt-restart
harness=opencode
EOF
printf 'sid_restart\n' > "$d/state/oc-restart.opencode-session"
printf 'needs-decision [at=1000] [key=api]: choose\npaused [at=1050]: context exhausted, relaunch to continue\n' > "$d/state/oc-restart.status"
rem=$(run_tick "$d" 1200)
if [ -f "$d/state/.wake-queue" ]; then n=$(wc -l < "$d/state/.wake-queue" | tr -d ' '); else n=0; fi
printf 'reminder tick oc-restart: wakes=%s reason=%s\n' "$n" "$rem"
[ "$n" = 1 ] || fail "OpenCode restart band reminder did not queue exactly one wake"
expect_contains "OpenCode restart band reminder reason names task" "$rem" 'oc-restart'

d=$(make_reminder_case oc-ok)
mkdir -p "$d/state"
touch "$d/config/open-decision-reminders"
cat > "$d/state/oc-ok.meta" <<EOF
window=sess:fm-oc-ok
worktree=$TMP/wt-ok
harness=opencode
EOF
printf 'sid_ok\n' > "$d/state/oc-ok.opencode-session"
printf 'needs-decision [at=1000] [key=api]: choose\npaused [at=1050]: validation in flight\n' > "$d/state/oc-ok.status"
rem=$(run_tick "$d" 1200)
if [ -f "$d/state/.wake-queue" ]; then n=$(wc -l < "$d/state/.wake-queue" | tr -d ' '); else n=0; fi
printf 'reminder tick oc-ok: wakes=%s reason=%s\n' "$n" "$rem"
[ "$n" = 0 ] || fail "OpenCode ok self-clearing pause wrongly reminded"

# Claude and harness-less keep the band-free exemption: the Claude reader stub
# must not even be invoked.
for worker in claude no-harness; do
  d=$(make_reminder_case "$worker")
  mkdir -p "$d/state"
  touch "$d/config/open-decision-reminders"
  {
    printf 'window=sess:fm-%s\n' "paused-$worker"
    printf 'worktree=%s\n' "$TMP/wt-claude"
    [ "$worker" = no-harness ] || printf 'harness=claude\n'
  } > "$d/state/paused-$worker.meta"
  printf 'needs-decision [at=1000] [key=api]: choose\npaused [at=1050]: context exhausted, relaunch to continue\n' \
    > "$d/state/paused-$worker.status"
  marker="$d/claude-called"
  rem=$(FM_CONTEXT_USAGE_BIN="$TMP/claude-marker.sh" FM_TEST_CLAUDE_MARKER="$marker" \
    run_tick "$d" 1200)
  if [ -f "$d/state/.wake-queue" ]; then n=$(wc -l < "$d/state/.wake-queue" | tr -d ' '); else n=0; fi
  printf 'reminder tick %s: wakes=%s reason=%s\n' "$worker" "$n" "$rem"
  [ "$n" = 0 ] || fail "$worker reminder was not band-free exempt"
  [ ! -e "$marker" ] || fail "$worker reminder invoked the Claude context reader"
done

# Prove the OpenCode reminder branch makes no task_claude_store call (the dead
# fork finding) and still reads the OpenCode band bound to the session file.
d=$(make_reminder_case dead-fork)
mkdir -p "$d/state"
touch "$d/config/open-decision-reminders"
cat > "$d/state/oc-fork.meta" <<EOF
window=sess:fm-oc-fork
worktree=$TMP/wt-restart
harness=opencode
EOF
printf 'sid_restart\n' > "$d/state/oc-fork.opencode-session"
printf 'needs-decision [at=1000] [key=api]: choose\npaused [at=1050]: context exhausted, relaunch to continue\n' > "$d/state/oc-fork.status"
called="$d/task-claude-store-called"
rem=$(env PATH="$FB:$PATH" HOME="$HOME_DIR" \
  FM_HOME="$d" FM_STATE_OVERRIDE="$d/state" FM_CONFIG_OVERRIDE="$d/config" \
  FM_WAKE_QUEUE="$d/state/.wake-queue" \
  FM_OPENCODE_DB="$DB" FM_OPENCODE_MODELS="$MODELS" \
  XDG_CONFIG_HOME="$TMP/xdg-config" XDG_DATA_HOME="$TMP/xdg-data" \
  XDG_CACHE_HOME="$TMP/xdg-cache" \
  FM_OPEN_DECISION_OVERDUE_SECS=100 FM_OPEN_DECISION_BACKOFF_MAX_SECS=400 \
  bash -c '
    called=$3
    . "$1/bin/fm-watch.sh"
    task_claude_store() { printf called >> "$called"; printf account; }
    open_decision_reminder_tick 1200
    printf "%s" "$OPEN_DECISION_REMINDER"
  ' _ "$ROOT" "$d" "$called")
printf 'reminder tick dead-fork check: reason=%s marker_exists=%s\n' "$rem" "$([ -e "$called" ] && echo yes || echo no)"
[ ! -e "$called" ] || fail "OpenCode reminder branch still called task_claude_store"
expect_contains "OpenCode reminder still queued its reminder" "$rem" 'oc-fork'

section "S5: bounded read timeout and short-lived per-poll cache"
# Real locked SQLite store with a busy timeout far longer than the classifier's
# short timeout: the classifier must return promptly as unknown/paused.
python3 - "$DB" "$TMP/lock-ready" <<'PY' &
import sqlite3, sys, time
db, ready = sys.argv[1], sys.argv[2]
con = sqlite3.connect(db)
con.execute("BEGIN EXCLUSIVE")
open(ready, "w").close()
time.sleep(12)
con.rollback()
con.close()
PY
LOCK_PID=$!
i=0
while [ ! -e "$TMP/lock-ready" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
[ -e "$TMP/lock-ready" ] || fail "lock holder did not become ready"
start_ms=$(date +%s%3N)
out=$(run_cs oc-restart FM_CLASSIFY_CONTEXT_TIMEOUT=1 FM_OPENCODE_BUSY_TIMEOUT=10)
end_ms=$(date +%s%3N)
elapsed_ms=$((end_ms - start_ms))
printf 'crew-state under locked DB (timeout=1s, busy=10s): %s (elapsed=%sms)\n' "$out" "$elapsed_ms"
expect_contains "locked SQLite read fails safe as paused/unknown" "$out" 'state: paused'
[ "$elapsed_ms" -lt 4000 ] || fail "locked SQLite read was not bounded by short timeout (${elapsed_ms}ms)"
pass "locked SQLite read returned within the short classifier timeout"
kill "$LOCK_PID" 2>/dev/null || true
wait "$LOCK_PID" 2>/dev/null || true
LOCK_PID=

# Counting wrapper around the real reader proves the per-process cache avoids a
# second fork within the same poll.
CALLS="$TMP/reader-calls"
: > "$CALLS"
cat > "$TMP/counting-reader.sh" <<SH
#!/bin/sh
printf 'call %s\n' "\$*" >> "$CALLS"
exec "$ROOT/bin/fm-opencode-context-usage.sh" "\$@"
SH
chmod 0700 "$TMP/counting-reader.sh"
out=$(env PATH="$FB:$PATH" HOME="$HOME_DIR" \
  FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" \
  FM_OPENCODE_DB="$DB" FM_OPENCODE_MODELS="$MODELS" \
  XDG_CONFIG_HOME="$TMP/xdg-config" XDG_DATA_HOME="$TMP/xdg-data" \
  XDG_CACHE_HOME="$TMP/xdg-cache" \
  FM_OPENCODE_CONTEXT_USAGE_BIN="$TMP/counting-reader.sh" \
  FM_CLASSIFY_CONTEXT_CACHE_SECS=5 \
  bash -c '. "$1/bin/fm-classify-lib.sh"
    status_pause_needs_action "paused: context exhausted" "$2" "" opencode "$3" && printf A
    status_pause_needs_action "paused: context exhausted" "$2" "" opencode "$3" && printf B
  ' _ "$ROOT" "$TMP/wt-restart" "$STATE/oc-restart.opencode-session")
n=$(wc -l < "$CALLS" | tr -d ' ')
printf 'cached classifier calls: result=%s reader_invocations=%s\n' "$out" "$n"
[ "$out" = AB ] || fail "both cached reads did not report needs-action: $out"
[ "$n" = 1 ] || fail "immediate repeat within one poll re-forked reader ($n times)"
pass "short-lived cache reuses one bounded OpenCode read within a poll"

# Expiry/key-change check: a different session key must read again.
out=$(env PATH="$FB:$PATH" HOME="$HOME_DIR" \
  FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" \
  FM_OPENCODE_DB="$DB" FM_OPENCODE_MODELS="$MODELS" \
  XDG_CONFIG_HOME="$TMP/xdg-config" XDG_DATA_HOME="$TMP/xdg-data" \
  XDG_CACHE_HOME="$TMP/xdg-cache" \
  FM_OPENCODE_CONTEXT_USAGE_BIN="$TMP/counting-reader.sh" \
  FM_CLASSIFY_CONTEXT_CACHE_SECS=5 \
  bash -c '. "$1/bin/fm-classify-lib.sh"
    status_pause_needs_action "paused: context exhausted" "$2" "" opencode "$3" && printf A
    status_pause_needs_action "paused: context exhausted" "$4" "" opencode "$5" && printf B
  ' _ "$ROOT" "$TMP/wt-restart" "$STATE/oc-restart.opencode-session" \
       "$TMP/wt-warn" "$STATE/oc-warn.opencode-session")
n=$(wc -l < "$CALLS" | tr -d ' ')
printf 'cache key separation: result=%s total_reader_invocations=%s\n' "$out" "$n"
[ "$out" = AB ] || fail "both distinct-key reads did not report needs-action: $out"
[ "$n" = 3 ] || fail "different session/worktree key reused stale cached read ($n total calls)"
pass "cache key includes worktree/session binding so distinct tasks re-read"

section "S6: real watcher loop queues OpenCode reminder without pane close"
W="$TMP/watcher-home"
mkdir -p "$W/state" "$W/config" "$W/data" "$W/projects"
touch "$W/config/open-decision-reminders" "$W/state/home-summary.json"
cat > "$W/state/oc-watch.meta" <<EOF
window=fm:fm-oc-watch
kind=ship
worktree=$TMP/wt-restart
harness=opencode
EOF
printf 'sid_restart\n' > "$W/state/oc-watch.opencode-session"
printf 'needs-decision [at=1000] [key=api]: choose\npaused [at=1050]: context exhausted, relaunch to continue\n' > "$W/state/oc-watch.status"
TMUX_LOG="$W/tmux-calls"
: > "$TMUX_LOG"
cat > "$FB/tmux" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$FM_TEST_TMUX_LOG"
exit 1
SH
chmod 0700 "$FB/tmux"
watch_out="$W/out"
watch_err="$W/err"
env PATH="$FB:$PATH" HOME="$HOME_DIR" \
  FM_HOME="$W" FM_STATE_OVERRIDE="$W/state" FM_CONFIG_OVERRIDE="$W/config" \
  FM_DATA_OVERRIDE="$W/data" FM_PROJECTS_OVERRIDE="$W/projects" \
  FM_OPENCODE_DB="$DB" FM_OPENCODE_MODELS="$MODELS" \
  XDG_CONFIG_HOME="$TMP/xdg-config" XDG_DATA_HOME="$TMP/xdg-data" \
  XDG_CACHE_HOME="$TMP/xdg-cache" \
  FM_TEST_TMUX_LOG="$TMUX_LOG" \
  FM_OPEN_DECISION_OVERDUE_SECS=100 FM_OPEN_DECISION_BACKOFF_MAX_SECS=400 \
  "$ROOT/bin/fm-watch.sh" > "$watch_out" 2> "$watch_err" &
WATCH_PID=$!
i=0
while [ "$i" -lt 100 ] && kill -0 "$WATCH_PID" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
if kill -0 "$WATCH_PID" 2>/dev/null; then
  kill "$WATCH_PID" 2>/dev/null || true
  wait "$WATCH_PID" 2>/dev/null || true
  fail "real watcher did not exit on OpenCode overdue reminder: $(cat "$watch_err")"
fi
if wait "$WATCH_PID"; then rc=0; else rc=$?; fi
[ "$rc" = 0 ] || fail "real watcher exited nonzero ($rc): $(cat "$watch_err")"
cat "$watch_out"
expect_contains "real watcher printed OpenCode reminder wake" "$(cat "$watch_out")" 'check: open decision overdue: oc-watch key=api'
if [ -f "$W/state/.wake-queue" ]; then wakes=$(wc -l < "$W/state/.wake-queue" | tr -d ' '); else wakes=0; fi
[ "$wakes" = 1 ] || fail "real watcher did not queue exactly one OpenCode reminder (got $wakes)"
pass "real watcher queued exactly one OpenCode overdue reminder"
if grep -Eq '(^| )(kill-window|kill-pane|kill-session|send-keys|respawn-pane)( |$)' "$TMUX_LOG"; then
  fail "watcher issued a pane close/control action for OpenCode restart pause: $(cat "$TMUX_LOG")"
fi
pass "real watcher issued no pane close or send-keys action"
printf 'tmux invocations recorded: %s\n' "$(wc -l < "$TMUX_LOG" | tr -d ' ')"

section "ALL LIVE SCENARIOS PASSED"
