#!/usr/bin/env bash
# tests/fm-primary-watchdog.test.sh - unit coverage for
# bin/fm-primary-watchdog.sh (report data/overnight-supervisor-mode-design
# section 11). Sources the script in library mode (BASH_SOURCE != 0) and
# redefines its backend/context-usage dependencies with test doubles rather
# than driving a real tmux/herdr pane, matching the portable-regression half
# of firstmate-coding-guidelines' harness-dependent-check split; the rendered
# usage-limit signature itself still needs live verification per that same
# section, which is out of scope for this fast unit file.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAILED=0
fail() { printf 'not ok - %s\n' "$1" >&2; FAILED=1; }
pass() { printf 'ok - %s\n' "$1"; }

TMPHOME=$(mktemp -d "${TMPDIR:-/tmp}/fm-watchdog-test.XXXXXX")
mkdir -p "$TMPHOME/state" "$TMPHOME/config"
export FM_HOME="$TMPHOME" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$TMPHOME/state" FM_CONFIG_OVERRIDE="$TMPHOME/config"
export TMUX_PANE="test:0.0"

# shellcheck source=bin/fm-primary-watchdog.sh
. "$ROOT/bin/fm-primary-watchdog.sh"

# shellcheck disable=SC2329 # Invoked indirectly via the EXIT trap.
cleanup() { rm -rf "$TMPHOME"; }
trap cleanup EXIT

TMUX_STUB_DIR="$TMPHOME/stubbin"
mkdir -p "$TMUX_STUB_DIR"
cat >"$TMUX_STUB_DIR/tmux" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = display-message ]; then
  case "$*" in *pane_id*) head -1 "$TMUX_STUB_PANES" ;; *) printf 'firstmate:main\n' ;; esac
  exit 0
fi
if [ "$1" = list-panes ]; then cat "$TMUX_STUB_PANES"; exit 0; fi
exit 1
STUB
chmod +x "$TMUX_STUB_DIR/tmux"
export TMUX_STUB_PANES="$TMPHOME/stub-panes"
printf '%%12\n' >"$TMUX_STUB_PANES"
PATH="$TMUX_STUB_DIR:$PATH"
PATH_SAVED="$PATH"

# --- 1. blocked-detection matching -----------------------------------------
fm_backend_target_exists() { return 0; }
fm_backend_agent_alive() { printf 'alive'; }
fm_backend_capture() { printf 'some ordinary output\nnothing unusual here\n'; }
if fm_watchdog_primary_blocked "test:0" "tmux"; then
  fail "blocked-detection: ordinary output must not match"
else
  pass "blocked-detection: ordinary output does not match"
fi

fm_backend_capture() { printf 'Claude usage limit reached, resets 3am\n'; }
if fm_watchdog_primary_blocked "test:0" "tmux"; then
  pass "blocked-detection: limit signature matches"
else
  fail "blocked-detection: limit signature must match"
fi

# Claude's current limit notice and its sibling quota notices.
for text in "You've hit your 5-hour limit - resets 3am" "You've hit your weekly limit"; do
  fm_backend_capture() { printf '%s\n' "$text"; }
  if fm_watchdog_primary_blocked "test:0" "tmux"; then
    pass "blocked-detection: matches '$text'"
  else
    fail "blocked-detection: must match '$text'"
  fi
done

for text in "once you hit your context limit the session compacts" "we hit your rate limit earlier"; do
  fm_backend_capture() { printf '%s\n' "$text"; }
  if fm_watchdog_primary_blocked "test:0" "tmux"; then
    fail "blocked-detection: conversational '$text' must not match"
  else
    pass "blocked-detection: conversational '$text' does not match"
  fi
done

fm_backend_target_exists() { return 1; }
if fm_watchdog_primary_blocked "test:0" "tmux"; then
  pass "blocked-detection: gone target counts as blocked"
else
  fail "blocked-detection: gone target must count as blocked"
fi
# shellcheck disable=SC2329 # Invoked indirectly by the sourced script under test.
fm_backend_target_exists() { return 0; }

# --- 2. reset-wait timing calculation ---------------------------------------
CANNED="$TMPHOME/quota.json"
cat >"$CANNED" <<'EOF'
{"providers":[{"provider":"claude","windows":[{"id":"five_hour","resetsAt":"2026-01-01T01:00:00+00:00"}]}]}
EOF
export FM_WATCHDOG_QUOTA_JSON="$CANNED"
now_epoch=$(date -d "2026-01-01T00:00:00+00:00" +%s)
export FM_WATCHDOG_NOW="$now_epoch"
export FM_WATCHDOG_RESET_JITTER=30
got=$(fm_watchdog_reset_wait_seconds)
if [ "${got% *}" = "3630" ]; then
  pass "reset-wait: 1h to reset + 30s jitter = 3630s"
else
  fail "reset-wait: expected 3630, got $got"
fi
unset FM_WATCHDOG_QUOTA_JSON FM_WATCHDOG_NOW FM_WATCHDOG_RESET_JITTER

# --- 3. context-band branch --------------------------------------------------
RESTART_CALLED=""
fm_watchdog_restart_primary() { RESTART_CALLED=1; }
fm_watchdog_inject() { printf 'inject: %s\n' "$3" >>"$TMPHOME/injects.log"; return 0; }

fm_watchdog_context_band() { printf 'ok'; }
: >"$TMPHOME/injects.log"
fm_watchdog_handle_reset "test:0" "tmux"
if grep -q 'check queued wakes' "$TMPHOME/injects.log" && [ -z "$RESTART_CALLED" ]; then
  pass "context-band ok: nudges without restarting"
else
  fail "context-band ok: expected a nudge and no restart"
fi

fm_watchdog_context_band() { printf 'warn'; }
fm_watchdog_wait_for_stow() { return 0; }
RESTART_CALLED=""
: >"$TMPHOME/injects.log"
fm_watchdog_handle_reset "test:0" "tmux"
if grep -q '/stow' "$TMPHOME/injects.log" && [ -n "$RESTART_CALLED" ]; then
  pass "context-band warn: stows then restarts"
else
  fail "context-band warn: expected a stow inject and a restart"
fi

# --- 4. bounded-stow-timeout fallback ----------------------------------------
fm_watchdog_context_band() { printf 'restart'; }
fm_watchdog_wait_for_stow() { return 1; }  # simulate timeout, never completed
RESTART_CALLED=""
STDERR_LOG="$TMPHOME/watchdog-stderr.log"
fm_watchdog_handle_reset "test:0" "tmux" 2>"$STDERR_LOG"
if [ -n "$RESTART_CALLED" ]; then
  pass "bounded-stow-timeout: restarts anyway after the window elapses"
else
  fail "bounded-stow-timeout: must restart even when stow never completes"
fi
if grep -q "proceeding to restart anyway" "$STDERR_LOG"; then
  pass "bounded-stow-timeout: skip is logged"
else
  fail "bounded-stow-timeout: skip must be logged"
fi

# --- 5. fresh launch never uses --resume/--continue --------------------------
# Re-source to restore the real fm_watchdog_restart_primary (test 3 shadowed it
# with a stub; `unset -f` cannot bring back the original definition).
. "$ROOT/bin/fm-primary-watchdog.sh"
SENT_LOG="$TMPHOME/sent.log"
# Reapply the present-target double replaced by re-sourcing the backend.
# shellcheck disable=SC2329 # Invoked indirectly by the sourced script under test.
fm_backend_target_exists() { return 0; }
fm_backend_send_text_submit() { printf '%s\n' "$3" >>"$SENT_LOG"; printf 'empty'; }
# shellcheck disable=SC2329 # Invoked indirectly by the sourced script under test.
fm_backend_busy_state() { printf 'idle'; }
# shellcheck disable=SC2329 # Invoked indirectly by the sourced script under test.
fm_backend_agent_alive() { printf 'dead'; }

: >"$SENT_LOG"
FM_WATCHDOG_LAUNCH_CMD="claude --resume" fm_watchdog_restart_primary "test:0" "tmux"
rc=$?
if [ "$rc" -ne 0 ] && ! grep -q -- '--resume\|--continue' "$SENT_LOG"; then
  pass "no-resume: refuses a --resume launch command and never types it"
else
  fail "no-resume: must refuse --resume without sending it"
fi

: >"$SENT_LOG"
rm -f "$TMPHOME/config/claude-remote-control"
fm_watchdog_restart_primary "test:0" "tmux"
if grep -q '^claude --dangerously-skip-permissions$' "$SENT_LOG" && ! grep -q -- '--resume\|--continue' "$SENT_LOG"; then
  pass "no-resume: default restart launches claude --dangerously-skip-permissions with no resume flags"
else
  fail "no-resume: expected 'claude --dangerously-skip-permissions' launch with no resume flags"
fi

# --- config polarity: presence of config/primary-continuity opts OUT --------
if fm_watchdog_enabled; then
  pass "polarity: absent config/primary-continuity leaves the watchdog enabled"
else
  fail "polarity: absence must mean enabled"
fi
: >"$TMPHOME/config/primary-continuity"
if fm_watchdog_enabled; then
  fail "polarity: presence must opt out"
else
  pass "polarity: presence of config/primary-continuity opts out"
fi
rm -f "$TMPHOME/config/primary-continuity"

# --- 6. cycle-level regressions ----------------------------------------------
. "$ROOT/bin/fm-primary-watchdog.sh"
export FM_WATCHDOG_SKIP_SLEEP=1 FM_SUPERVISOR_TARGET="test:0"
CANNED="$TMPHOME/quota.json"
export FM_WATCHDOG_QUOTA_JSON="$CANNED"
FM_WATCHDOG_NOW="$(date -d "2026-01-01T00:00:00+00:00" +%s)"
export FM_WATCHDOG_NOW
HANDLED=""
fm_watchdog_handle_reset() { HANDLED="$1 $2"; }
fm_backend_capture() { printf 'some ordinary output\n'; }

# shellcheck disable=SC2329 # Invoked indirectly by the sourced script under test.
fm_backend_agent_alive() { printf 'alive'; }

# 6a. a crashed harness in a live pane is detected and relaunched immediately,
# without waiting on an unrelated quota reset
LAUNCHED=""
fm_watchdog_launch_primary() { LAUNCHED="$1 $2"; }
fm_backend_target_exists() { return 0; }
fm_backend_agent_alive() { printf 'dead'; }
rm -f "$TMPHOME/state/.watchdog-last-action" "$TMPHOME/state/.watchdog-dead-streak"
HANDLED=""
fm_watchdog_cycle 2>/dev/null
if [ -z "$LAUNCHED" ]; then
  pass "cycle: one dead reading alone does not relaunch (captain at a shell prompt)"
else
  fail "cycle: a single dead observation must not relaunch"
fi
fm_watchdog_cycle 2>/dev/null
if [ "$LAUNCHED" = "test:0 tmux" ] && [ -z "$HANDLED" ]; then
  pass "cycle: a confirmed crashed harness launches a fresh session without a reset wait"
else
  fail "cycle: a confirmed crashed harness must launch a fresh session immediately"
fi

# 6a1. a live reading between two dead readings resets the confirmation streak
LAUNCHED=""
rm -f "$TMPHOME/state/.watchdog-last-action" "$TMPHOME/state/.watchdog-dead-streak"
fm_watchdog_cycle 2>/dev/null
# shellcheck disable=SC2329 # Invoked indirectly by the sourced script under test.
fm_backend_agent_alive() { printf 'alive'; }
fm_watchdog_cycle 2>/dev/null
fm_backend_agent_alive() { printf 'dead'; }
fm_watchdog_cycle 2>/dev/null
if [ -z "$LAUNCHED" ]; then
  pass "cycle: an intervening live reading clears the dead-confirmation streak"
else
  fail "cycle: a non-consecutive dead reading must not relaunch"
fi
rm -f "$TMPHOME/state/.watchdog-last-action" "$TMPHOME/state/.watchdog-dead-streak"

# 6a2. a destroyed pane is reported, never driven
fm_backend_target_exists() { return 1; }
rm -f "$TMPHOME/state/.watchdog-last-action"
LAUNCHED=""; HANDLED=""
fm_watchdog_cycle 2>/dev/null
if [ -z "$LAUNCHED" ] && [ -z "$HANDLED" ]; then
  pass "cycle: a destroyed pane is not typed into"
else
  fail "cycle: a destroyed pane must not be typed into"
fi
fm_backend_target_exists() { return 0; }
fm_backend_agent_alive() { printf 'alive'; }
fm_backend_capture() { printf 'Claude usage limit reached, resets 3am\n'; }
rm -f "$TMPHOME/state/.watchdog-last-action"
HANDLED=""
fm_watchdog_cycle 2>/dev/null
if [ -n "$HANDLED" ]; then
  pass "cycle: a limit-blocked primary reaches the reset path"
else
  fail "cycle: a limit-blocked primary must reach the reset path"
fi

# 6b. after acting, the cooldown suppresses the next cycle
HANDLED=""
fm_watchdog_cycle 2>/dev/null
if [ -z "$HANDLED" ]; then
  pass "cycle: cooldown suppresses a repeat action within the window"
else
  fail "cycle: must not act again inside the cooldown window"
fi

# 6c. once the cooldown elapses, a reset window already handled is not redone
HANDLED=""
FM_WATCHDOG_NOW=$((FM_WATCHDOG_NOW + 1000)) fm_watchdog_cycle 2>/dev/null
if [ -z "$HANDLED" ]; then
  pass "cycle: an already-handled reset window is not acted on twice"
else
  fail "cycle: must not re-handle the same reset window"
fi

# 6c2. a new reset window is acted on again
cat >"$CANNED" <<'EOF'
{"providers":[{"provider":"claude","windows":[{"id":"five_hour","resetsAt":"2026-01-01T06:00:00+00:00"}]}]}
EOF
HANDLED=""
FM_WATCHDOG_NOW=$((FM_WATCHDOG_NOW + 1000)) fm_watchdog_cycle 2>/dev/null
if [ -n "$HANDLED" ]; then
  pass "cycle: a new reset window is acted on"
else
  fail "cycle: a new reset window must be acted on"
fi

# 6d. the opt-out flag is honored by the cycle itself, not only at startup
: >"$TMPHOME/config/primary-continuity"
rm -f "$TMPHOME/state/.watchdog-last-action" "$TMPHOME/state/.watchdog-last-reset"
HANDLED=""
fm_watchdog_cycle 2>/dev/null
if [ -z "$HANDLED" ]; then
  pass "cycle: config/primary-continuity opts out mid-loop"
else
  fail "cycle: must not act while config/primary-continuity is present"
fi
rm -f "$TMPHOME/config/primary-continuity" "$TMPHOME/state/.watchdog-last-action" "$TMPHOME/state/.watchdog-last-reset"
unset FM_WATCHDOG_QUOTA_JSON FM_WATCHDOG_NOW FM_WATCHDOG_SKIP_SLEEP FM_SUPERVISOR_TARGET
# shellcheck disable=SC2329 # Invoked indirectly by the sourced script under test.
fm_backend_target_exists() { return 0; }

# --- 7. unreadable context band is explicit, not a silent "ok" ---------------
. "$ROOT/bin/fm-primary-watchdog.sh"
cat >"$TMPHOME/fm-context-usage.sh" <<'STUB'
#!/usr/bin/env bash
printf 'no band token here\n'
STUB
chmod +x "$TMPHOME/fm-context-usage.sh"
BAND_DIR_SAVED="$FM_WATCHDOG_DIR"
FM_WATCHDOG_DIR="$TMPHOME"
: >"$TMPHOME/primary.jsonl"
export FM_WATCHDOG_TRANSCRIPT="$TMPHOME/primary.jsonl"
if fm_watchdog_context_band >/dev/null 2>&1; then
  fail "context-band: an output with no band token must not report success"
else
  pass "context-band: an output with no band token reports failure"
fi
BAND_LOG="$TMPHOME/band.log"
RESTART_CALLED=""
fm_watchdog_restart_primary() { RESTART_CALLED=1; }
fm_watchdog_inject() { return 0; }
fm_watchdog_handle_reset "test:0" "tmux" 2>"$BAND_LOG"
if grep -q "context band unreadable" "$BAND_LOG"; then
  pass "context-band: an unreadable band is logged before falling back"
else
  fail "context-band: an unreadable band must be logged"
fi
FM_WATCHDOG_DIR="$BAND_DIR_SAVED"

# --- 7b. the band is read from the PINNED primary transcript, never from
# whichever session happened to write last ----------------------------------
cat >"$TMPHOME/fm-context-usage.sh" <<'STUB'
#!/usr/bin/env bash
printf 'transcript=%s band=restart\n' "${1:-NONE}"
STUB
chmod +x "$TMPHOME/fm-context-usage.sh"
FM_WATCHDOG_DIR="$TMPHOME"
: >"$TMPHOME/other-session.jsonl"
band=$(fm_watchdog_context_band) || band="REFUSED"
seen_args="$TMPHOME/band-args"
cat >"$TMPHOME/fm-context-usage.sh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\${1:-NONE}" >"$seen_args"
printf 'band=restart\n'
STUB
chmod +x "$TMPHOME/fm-context-usage.sh"
fm_watchdog_context_band >/dev/null 2>&1
if [ "$band" = restart ] && [ "$(cat "$seen_args")" = "$TMPHOME/primary.jsonl" ]; then
  pass "context-band: the pinned primary transcript is passed explicitly"
else
  fail "context-band: must pass the pinned transcript (band=$band arg=$(cat "$seen_args" 2>/dev/null))"
fi

unset FM_WATCHDOG_TRANSCRIPT
rm -f "$TMPHOME/state/.primary-watchdog.transcript"
if fm_watchdog_context_band >/dev/null 2>&1; then
  fail "context-band: an unpinned primary must not fall back to some other session"
else
  pass "context-band: an unpinned primary refuses rather than reading another session"
fi
FM_WATCHDOG_DIR="$BAND_DIR_SAVED"

# --- 7c. the busy guard fails CLOSED ---------------------------------------
. "$ROOT/bin/fm-primary-watchdog.sh"
fm_backend_busy_state() { printf 'unknown'; }
HARNESS_STUB_DIR="$TMPHOME/harnessbin"
mkdir -p "$HARNESS_STUB_DIR"
printf '#!/usr/bin/env bash\nprintf "unknown\\n"\n' >"$HARNESS_STUB_DIR/fm-harness.sh"
chmod +x "$HARNESS_STUB_DIR/fm-harness.sh"
BUSY_DIR_SAVED="$FM_WATCHDOG_DIR"
FM_WATCHDOG_DIR="$HARNESS_STUB_DIR"
fm_backend_capture() { printf 'idle-looking pane\n'; }
if fm_watchdog_pane_busy "test:0" tmux 2>/dev/null; then
  pass "busy-guard: an unidentifiable harness is treated as busy, not idle"
else
  fail "busy-guard: an unidentifiable harness must fail closed"
fi
printf '#!/usr/bin/env bash\nprintf "claude\\n"\n' >"$HARNESS_STUB_DIR/fm-harness.sh"
fm_backend_capture() { return 1; }
if fm_watchdog_pane_busy "test:0" tmux 2>/dev/null; then
  pass "busy-guard: a failed pane capture is treated as busy, not idle"
else
  fail "busy-guard: a failed capture must fail closed"
fi
FM_WATCHDOG_DIR="$BUSY_DIR_SAVED"
# shellcheck disable=SC2329 # Invoked indirectly by the sourced script under test.
fm_backend_capture() { printf 'ordinary\n'; }

# --- 8. restart never types the launch command into a live harness -----------
. "$ROOT/bin/fm-primary-watchdog.sh"
SENT_LOG="$TMPHOME/sent2.log"
: >"$SENT_LOG"
fm_backend_send_text_submit() { printf '%s\n' "$3" >>"$SENT_LOG"; printf 'empty'; }
fm_backend_send_key() { return 0; }
# shellcheck disable=SC2329 # Invoked indirectly by the sourced script under test.
fm_backend_busy_state() { printf 'idle'; }
# shellcheck disable=SC2329 # Invoked indirectly by the sourced script under test.
fm_backend_agent_alive() { printf 'alive'; }
FM_WATCHDOG_EXIT_SETTLE=0 fm_watchdog_restart_primary "test:0" "tmux" 2>/dev/null
rc=$?
if [ "$rc" -ne 0 ] && ! grep -q '^claude' "$SENT_LOG"; then
  pass "restart: a still-live harness blocks the launch command and fails loudly"
else
  fail "restart: must not type the launch command into a still-live harness"
fi

# --- 9. the blocked condition is re-verified after the reset sleep ----------
CAPTURE_COUNT="$TMPHOME/capture-calls"
: >"$CAPTURE_COUNT"
fm_backend_capture() {
  printf 'x\n' >>"$CAPTURE_COUNT"
  if [ "$(wc -l <"$CAPTURE_COUNT")" -le 1 ]; then
    printf 'Claude usage limit reached, resets 3am\n'
  else
    printf 'captain is working normally here\n'
  fi
}
fm_backend_target_exists() { return 0; }
fm_backend_agent_alive() { printf 'alive'; }
HANDLED=""
fm_watchdog_handle_reset() { HANDLED="$1 $2"; }
export FM_WATCHDOG_SKIP_SLEEP=1 FM_SUPERVISOR_TARGET="test:0" FM_WATCHDOG_QUOTA_JSON="$TMPHOME/quota.json"
rm -f "$TMPHOME/state/.watchdog-last-action" "$TMPHOME/state/.watchdog-last-reset"
fm_watchdog_cycle 2>/dev/null
if [ -z "$HANDLED" ] && [ ! -e "$TMPHOME/state/.watchdog-last-reset" ]; then
  pass "cycle: a primary no longer blocked at reset is left alone"
else
  fail "cycle: must abandon the pass when the primary is no longer blocked"
fi
unset FM_WATCHDOG_SKIP_SLEEP FM_SUPERVISOR_TARGET FM_WATCHDOG_QUOTA_JSON

# --- 10. offset-bearing reset timestamps parse to the same instant ----------
. "$ROOT/bin/fm-primary-watchdog.sh"
want=$(date -u -d "2026-01-01T06:00:00" +%s 2>/dev/null || date -j -u -f '%Y-%m-%dT%H:%M:%S' "2026-01-01T06:00:00" +%s)
ok_all=1
for stamp in "2026-01-01T06:00:00+00:00" "2026-01-01T06:00:00Z" "2026-01-01T06:00:00+0000" "2026-01-01T07:00:00+01:00"; do
  got=$(fm_watchdog_epoch_of "$stamp") || got=""
  [ "$got" = "$want" ] || ok_all=0
done
if [ "$ok_all" -eq 1 ]; then
  pass "reset-time parsing: every offset spelling resolves to the same instant"
else
  fail "reset-time parsing: an offset spelling resolved to the wrong instant"
fi

# --- 11. a bare tmux pane id is normalized before any liveness read ---------
printf '%%12\n' >"$TMUX_STUB_PANES"
SEEN_FILE="$TMPHOME/seen-target"
fm_backend_agent_alive() { printf '%s' "$2" >"$SEEN_FILE"; printf 'dead'; }
state=$(fm_watchdog_agent_state "%12" tmux)
SEEN_TARGET=$(cat "$SEEN_FILE" 2>/dev/null)
PATH="$PATH_SAVED"
if [ "$state" = dead ] && [ "$SEEN_TARGET" = "firstmate:main" ]; then
  pass "liveness: a bare tmux pane id is resolved to a readable session:window"
else
  fail "liveness: a bare tmux pane id must be resolved before the liveness read (state=$state target=$SEEN_TARGET)"
fi

printf '%%12\n%%13\n' >"$TMUX_STUB_PANES"
PATH="$TMUX_STUB_DIR:$PATH"
: >"$SEEN_FILE"
state=$(fm_watchdog_agent_state "%12" tmux)
PATH="$PATH_SAVED"
if [ "$state" = unknown ] && [ ! -s "$SEEN_FILE" ]; then
  pass "liveness: a split window yields unknown instead of a redirected verdict"
else
  fail "liveness: a split window must not produce a liveness verdict (state=$state)"
fi

# --- 13. an unreadable liveness verdict aborts before any injection ---------
printf '%%12\n%%13\n' >"$TMUX_STUB_PANES"
PATH="$TMUX_STUB_DIR:$PATH"
INJECTED=""
fm_watchdog_inject() { INJECTED="$3"; return 0; }
fm_watchdog_restart_primary() { INJECTED="${INJECTED}restart"; return 0; }
fm_watchdog_context_band() { printf 'warn'; }
fm_watchdog_handle_reset "%12" tmux >/dev/null 2>&1
rc=$?
PATH="$PATH_SAVED"
if [ "$rc" -ne 0 ] && [ -z "$INJECTED" ]; then
  pass "reset: an unreadable liveness target aborts before any injection"
else
  fail "reset: must abandon the pass before injecting when liveness is unreadable (rc=$rc injected=$INJECTED)"
fi

# --- 14. a bare window target gets the same ambiguity check -----------------
printf '%%12\n' >"$TMUX_STUB_PANES"
single=$(fm_watchdog_liveness_target "firstmate:main" tmux) || single="REFUSED"
printf '%%12\n%%13\n' >"$TMUX_STUB_PANES"
split=$(fm_watchdog_liveness_target "firstmate:main" tmux) || split="REFUSED"
pinned_split=$(fm_watchdog_liveness_target "firstmate:main.0" tmux) || pinned_split="REFUSED"
printf '%%12\n' >"$TMUX_STUB_PANES"
pinned=$(fm_watchdog_liveness_target "firstmate:main.0" tmux) || pinned="REFUSED"
if [ "$single" = "firstmate:main" ] && [ "$split" = "REFUSED" ] && [ "$pinned" = "firstmate:main" ] && [ "$pinned_split" = "REFUSED" ]; then
  pass "liveness: a bare window target is refused when the window has a split"
else
  fail "liveness: window-target ambiguity check wrong (single=$single split=$split pinned=$pinned pinned_split=$pinned_split)"
fi

# --- 15. a deferred inject guard must not exit the pane ---------------------
DEFER_RESTART=""
fm_watchdog_restart_primary() { DEFER_RESTART=1; }
fm_watchdog_inject() { return 2; }
fm_watchdog_context_band() { printf 'warn'; }
fm_watchdog_handle_reset "test:0" "tmux" >/dev/null 2>&1
rc=$?
if [ "$rc" -ne 0 ] && [ -z "$DEFER_RESTART" ]; then
  pass "reset: a deferred stow inject abandons the pass instead of restarting"
else
  fail "reset: a guard deferral must not restart the pane (rc=$rc restart=$DEFER_RESTART)"
fi

# --- 17. a stale dead-streak cannot stand in for a fresh observation --------
. "$ROOT/bin/fm-primary-watchdog.sh"
rm -f "$TMPHOME/state/.watchdog-dead-streak"
FM_WATCHDOG_NOW=1000000 fm_watchdog_dead_streak_bump >/dev/null
streak=$(FM_WATCHDOG_NOW=2000000 fm_watchdog_dead_streak_bump)
if [ "$streak" = 1 ]; then
  pass "dead-streak: an observation from a stopped loop is discarded, not counted"
else
  fail "dead-streak: a stale streak must not carry over (streak=$streak)"
fi
streak=$(FM_WATCHDOG_NOW=2000030 fm_watchdog_dead_streak_bump)
if [ "$streak" = 2 ]; then
  pass "dead-streak: two consecutive in-window observations confirm"
else
  fail "dead-streak: consecutive observations must confirm (streak=$streak)"
fi
rm -f "$TMPHOME/state/.watchdog-dead-streak"

# --- 18. the transcript pin self-heals after the watchdog's own launch ------
. "$ROOT/bin/fm-primary-watchdog.sh"
unset FM_WATCHDOG_TRANSCRIPT
HOME_SAVED="$HOME"
CONFIG_DIR_SAVED="${CLAUDE_CONFIG_DIR:-}"
unset CLAUDE_CONFIG_DIR
export HOME="$TMPHOME/fakehome"
PROJ="$HOME/.claude/projects/$(printf '%s' "$FM_HOME" | tr -c 'a-zA-Z0-9' '-')"
mkdir -p "$PROJ"
: >"$PROJ/old-session.jsonl"
touch -d '@1000000' "$PROJ/old-session.jsonl"
printf '%s\n' "$PROJ/old-session.jsonl" >"$TMPHOME/state/.primary-watchdog.transcript"
fm_backend_target_exists() { return 0; }
fm_backend_send_text_submit() { printf 'empty'; }
FM_WATCHDOG_NOW=2000000 fm_watchdog_launch_primary "test:0" tmux >/dev/null 2>&1
if [ ! -e "$TMPHOME/state/.primary-watchdog.transcript" ] \
  && ! fm_watchdog_primary_transcript >/dev/null 2>&1; then
  pass "transcript-pin: the dead session's pin is dropped and not resurrected"
else
  fail "transcript-pin: a launch must drop the pin and refuse the old transcript"
fi

: >"$PROJ/new-session.jsonl"
touch -d '@2000100' "$PROJ/new-session.jsonl"
got=$(fm_watchdog_primary_transcript) || got="REFUSED"
if [ "$got" = "$PROJ/new-session.jsonl" ] && [ ! -e "$TMPHOME/state/.primary-watchdog.repin-after" ]; then
  pass "transcript-pin: the loop re-pins the fresh session's own transcript"
else
  fail "transcript-pin: must re-pin the post-launch transcript (got=$got)"
fi
rm -rf "$TMPHOME/fakehome" "$TMPHOME/state/.primary-watchdog.transcript" "$TMPHOME/state/.primary-watchdog.repin-after"
export HOME="$HOME_SAVED"
if [ -n "$CONFIG_DIR_SAVED" ]; then export CLAUDE_CONFIG_DIR="$CONFIG_DIR_SAVED"; fi

# --- 21. the transcript pin reads CLAUDE_CONFIG_DIR's store, not $HOME/.claude
. "$ROOT/bin/fm-primary-watchdog.sh"
unset FM_WATCHDOG_TRANSCRIPT
HOME_SAVED="$HOME"
export HOME="$TMPHOME/fakehome"
MUNGED="$(printf '%s' "$FM_HOME" | tr -c 'a-zA-Z0-9' '-')"
mkdir -p "$HOME/.claude/projects/$MUNGED" "$TMPHOME/altclaude/projects/$MUNGED"
: >"$HOME/.claude/projects/$MUNGED/other-session.jsonl"
touch -d '@2000100' "$HOME/.claude/projects/$MUNGED/other-session.jsonl"
rm -f "$TMPHOME/state/.primary-watchdog.transcript" "$TMPHOME/state/.primary-watchdog.repin-after"
CLAUDE_CONFIG_DIR="$TMPHOME/altclaude" fm_watchdog_pin_primary_transcript
if [ ! -e "$TMPHOME/state/.primary-watchdog.transcript" ]; then
  pass "transcript-pin: no pin is taken from the default store when the config dir has no project"
else
  fail "transcript-pin: pinned $(cat "$TMPHOME/state/.primary-watchdog.transcript") from a store the session does not write"
fi
: >"$TMPHOME/altclaude/projects/$MUNGED/own-session.jsonl"
touch -d '@2000200' "$TMPHOME/altclaude/projects/$MUNGED/own-session.jsonl"
CLAUDE_CONFIG_DIR="$TMPHOME/altclaude" fm_watchdog_pin_primary_transcript
got=$(cat "$TMPHOME/state/.primary-watchdog.transcript" 2>/dev/null) || got="REFUSED"
if [ "$got" = "$TMPHOME/altclaude/projects/$MUNGED/own-session.jsonl" ]; then
  pass "transcript-pin: the pin is taken from CLAUDE_CONFIG_DIR's project store"
else
  fail "transcript-pin: expected the config-dir store's transcript, got: $got"
fi
rm -f "$TMPHOME/state/.primary-watchdog.transcript"
mkdir -p "$TMPHOME/relative/store/projects/$MUNGED"
: >"$TMPHOME/relative/store/projects/$MUNGED/cwd-resolved.jsonl"
touch -d '@2000300' "$TMPHOME/relative/store/projects/$MUNGED/cwd-resolved.jsonl"
if ( cd "$TMPHOME" && CLAUDE_CONFIG_DIR="relative/store" fm_watchdog_pin_primary_transcript ); then
  fail "transcript-pin: a relative CLAUDE_CONFIG_DIR must be refused rather than resolved against the loop's cwd"
elif [ -e "$TMPHOME/state/.primary-watchdog.transcript" ]; then
  fail "transcript-pin: a relative CLAUDE_CONFIG_DIR pinned $(cat "$TMPHOME/state/.primary-watchdog.transcript") through the loop's cwd"
else
  pass "transcript-pin: a relative CLAUDE_CONFIG_DIR is refused even when the cwd holds that store"
fi
rm -rf "$TMPHOME/fakehome" "$TMPHOME/altclaude" "$TMPHOME/state/.primary-watchdog.transcript" "$TMPHOME/state/.primary-watchdog.repin-after"
export HOME="$HOME_SAVED"

# --- 19. a permanently unidentifiable harness is surfaced once --------------
. "$ROOT/bin/fm-primary-watchdog.sh"
fm_backend_busy_state() { printf 'unknown'; }
fm_backend_capture() { printf 'ordinary\n'; }
UNK_DIR="$TMPHOME/unkbin"
mkdir -p "$UNK_DIR"
printf '#!/usr/bin/env bash\nprintf "unknown\\n"\n' >"$UNK_DIR/fm-harness.sh"
chmod +x "$UNK_DIR/fm-harness.sh"
ESC_DIR_SAVED="$FM_WATCHDOG_DIR"
FM_WATCHDOG_DIR="$UNK_DIR"
rm -f "$TMPHOME/state/.watchdog-harness-unknown"
ESC1="$TMPHOME/esc1.log"; ESC2="$TMPHOME/esc2.log"
fm_watchdog_pane_busy "test:0" tmux 2>"$ESC1"
fm_watchdog_pane_busy "test:0" tmux 2>"$ESC2"
if grep -q ESCALATION "$ESC1" && ! grep -q ESCALATION "$ESC2"; then
  pass "harness-unknown: the permanent no-op is escalated once, not every poll"
else
  fail "harness-unknown: expected exactly one escalation across two polls"
fi
printf '#!/usr/bin/env bash\nprintf "claude\\n"\n' >"$UNK_DIR/fm-harness.sh"
ESC3="$TMPHOME/esc3.log"
fm_watchdog_pane_busy "test:0" tmux >/dev/null 2>&1
printf '#!/usr/bin/env bash\nprintf "unknown\\n"\n' >"$UNK_DIR/fm-harness.sh"
fm_watchdog_pane_busy "test:0" tmux 2>"$ESC3"
if grep -q ESCALATION "$ESC3"; then
  pass "harness-unknown: a recovered then relapsed harness escalates again"
else
  fail "harness-unknown: a relapse after recovery must escalate again"
fi
FM_WATCHDOG_DIR="$ESC_DIR_SAVED"
rm -f "$TMPHOME/state/.watchdog-harness-unknown"

# --- 22. the reset waited for is the one that actually blocks the account ---
. "$ROOT/bin/fm-primary-watchdog.sh"
export FM_WATCHDOG_NOW
FM_WATCHDOG_NOW=$(date -d "2026-01-01T00:00:00+00:00" +%s)
export FM_WATCHDOG_RESET_JITTER=0 FM_WATCHDOG_QUOTA_JSON="$TMPHOME/quota22.json"
cat >"$FM_WATCHDOG_QUOTA_JSON" <<'EOF'
{"providers":[{"provider":"claude","windows":[
 {"id":"five_hour","percentRemaining":40,"resetsAt":"2026-01-01T01:00:00+00:00"},
 {"id":"seven_day","percentRemaining":0,"resetsAt":"2026-01-03T00:00:00+00:00"}]}]}
EOF
got=$(fm_watchdog_reset_wait_seconds)
if [ "${got% *}" = "172800" ]; then
  pass "reset-wait: a used-up weekly window waits for the weekly reset"
else
  fail "reset-wait: expected the weekly reset (172800s), got $got"
fi
cat >"$FM_WATCHDOG_QUOTA_JSON" <<'EOF'
{"providers":[{"provider":"claude","windows":[
 {"id":"five_hour","percentRemaining":0,"resetsAt":"2026-01-01T01:00:00+00:00"},
 {"id":"seven_day","percentRemaining":55,"resetsAt":"2026-01-03T00:00:00+00:00"}]}]}
EOF
got=$(fm_watchdog_reset_wait_seconds)
if [ "${got% *}" = "3600" ]; then
  pass "reset-wait: a used-up five-hour window with weekly room waits for the five-hour reset"
else
  fail "reset-wait: expected the five-hour reset (3600s), got $got"
fi
cat >"$FM_WATCHDOG_QUOTA_JSON" <<'EOF'
{"providers":[{"provider":"claude","windows":[
 {"id":"five_hour","percentRemaining":0,"resetsAt":"2026-01-01T01:00:00+00:00"},
 {"id":"seven_day","percentRemaining":0,"resetsAt":"2026-01-02T00:00:00+00:00"}]}]}
EOF
got=$(fm_watchdog_reset_wait_seconds)
if [ "${got% *}" = "86400" ]; then
  pass "reset-wait: when both windows are used up, the later reset wins"
else
  fail "reset-wait: expected the later reset (86400s), got $got"
fi
unset FM_WATCHDOG_QUOTA_JSON FM_WATCHDOG_RESET_JITTER

# --- 23. config/primary-accounts parsing --------------------------------------
ACCT_A="$TMPHOME/acct-a"
ACCT_B="$TMPHOME/acct-b"
mkdir -p "$ACCT_A" "$ACCT_B"
PA="$TMPHOME/config/primary-accounts"
rm -f "$PA"
if fm_watchdog_primary_accounts >/dev/null 2>&1; then
  fail "accounts: an absent config/primary-accounts must leave the switch off"
else
  pass "accounts: an absent config/primary-accounts leaves the switch off"
fi
printf '%s\n' "$ACCT_A" >"$PA"
if fm_watchdog_primary_accounts >/dev/null 2>&1; then
  fail "accounts: a single account must not turn the switch on"
else
  pass "accounts: a single account does not turn the switch on"
fi
for bad in "$ACCT_A\nrelative/path" "$ACCT_A\n\n$ACCT_B" "$ACCT_A\n$ACCT_A"; do
  printf '%b\n' "$bad" >"$PA"
  if fm_watchdog_primary_accounts >/dev/null 2>&1; then
    fail "accounts: a malformed file must turn the switch off ($(printf '%b' "$bad" | tr '\n' '|'))"
  else
    pass "accounts: a malformed file turns the switch off ($(printf '%b' "$bad" | tr '\n' '|'))"
  fi
done
printf '%s\n%s\n' "$ACCT_A" "$ACCT_B" >"$PA"
got=$(fm_watchdog_primary_accounts 2>/dev/null | tr '\n' ' ')
if [ "$got" = "$ACCT_A $ACCT_B " ]; then
  pass "accounts: two absolute paths turn the switch on, in file order"
else
  fail "accounts: expected both accounts in order, got '$got'"
fi

# --- 24. choosing the account to switch to ------------------------------------
QUOTA_A='{"providers":[{"provider":"claude","windows":[{"id":"five_hour","percentRemaining":0,"resetsAt":"2026-01-01T04:00:00+00:00"},{"id":"seven_day","percentRemaining":30,"resetsAt":"2026-01-05T00:00:00+00:00"}]}]}'
QUOTA_B='{"providers":[{"provider":"claude","windows":[{"id":"five_hour","percentRemaining":80,"resetsAt":"2026-01-01T03:00:00+00:00"},{"id":"seven_day","percentRemaining":60,"resetsAt":"2026-01-04T00:00:00+00:00"}]}]}'
# shellcheck disable=SC2329 # Invoked indirectly by the sourced script under test.
fm_watchdog_account_quota_json() {
  case "$1" in
    "$ACCT_A") printf '%s\n' "$QUOTA_A" ;;
    "$ACCT_B") [ -n "$QUOTA_B" ] || return 1; printf '%s\n' "$QUOTA_B" ;;
    *) return 1 ;;
  esac
}
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
got=$(fm_watchdog_pick_switch_account 2>/dev/null)
if [ "$got" = "$ACCT_B" ]; then
  pass "pick: the other account with room is chosen, never the current one"
else
  fail "pick: expected $ACCT_B, got '$got'"
fi
QUOTA_B='{"providers":[{"provider":"claude","windows":[{"id":"five_hour","percentRemaining":80},{"id":"seven_day","percentRemaining":5}]}]}'
if fm_watchdog_pick_switch_account >/dev/null 2>&1; then
  fail "pick: an account with its weekly window nearly used up must not be chosen"
else
  pass "pick: an account with its weekly window nearly used up is not chosen"
fi
QUOTA_B='{"providers":[{"provider":"claude","quotaSemantics":{"status":"unmeasured"},"windows":[{"id":"five_hour","percentRemaining":80},{"id":"seven_day","percentRemaining":60}]}]}'
if fm_watchdog_pick_switch_account >/dev/null 2>&1; then
  fail "pick: an account with non-known quotaSemantics.status must not be chosen"
else
  pass "pick: an account with unmeasured quotaSemantics.status is not chosen"
fi
QUOTA_B=''
if fm_watchdog_pick_switch_account >/dev/null 2>&1; then
  fail "pick: an account that cannot be measured must not be chosen"
else
  pass "pick: an account that cannot be measured is not chosen"
fi

# Duplicate root detection: ordinary and $HOME/.claude name the same root
printf 'ordinary\n%s/.claude\n' "$HOME" >"$PA"
if fm_watchdog_primary_accounts >/dev/null 2>&1; then
  fail "accounts: ordinary and \$HOME/.claude must be rejected as duplicate roots"
else
  pass "accounts: ordinary and \$HOME/.claude are rejected as duplicate roots"
fi
printf '%s\n%s\n' "$ACCT_A" "$ACCT_B" >"$PA"

# --- 25. the launch command carries permission flags, account, and never resumes
SHED_PREFIX=$(fm_worker_account_claude_shed)
rm -f "$TMPHOME/config/claude-remote-control"
got=$(fm_watchdog_launch_command)
if [ "$got" = "claude --dangerously-skip-permissions" ]; then
  pass "launch: default launch carries --dangerously-skip-permissions"
else
  fail "launch: unexpected default command: $got"
fi
got=$(fm_watchdog_launch_command "$ACCT_B")
if [ "$got" = "$SHED_PREFIX CLAUDE_CONFIG_DIR=$(printf '%q' "$ACCT_B") claude --dangerously-skip-permissions" ]; then
  pass "launch: a path account sheds credentials and sets CLAUDE_CONFIG_DIR with --dangerously-skip-permissions"
else
  fail "launch: unexpected command for a path account: $got"
fi
got=$(fm_watchdog_launch_command ordinary)
if [ "$got" = "$SHED_PREFIX -u CLAUDE_CONFIG_DIR claude --dangerously-skip-permissions" ]; then
  pass "launch: the ordinary account sheds credentials and unsets CLAUDE_CONFIG_DIR with --dangerously-skip-permissions"
else
  fail "launch: unexpected command for the ordinary account: $got"
fi
printf 'on\n' >"$TMPHOME/config/claude-remote-control"
got=$(fm_watchdog_launch_command)
if [ "$got" = "claude --dangerously-skip-permissions --remote-control firstmate-primary" ]; then
  pass "launch: remote control on keeps --dangerously-skip-permissions and primary registration"
else
  fail "launch: unexpected command with remote control on: $got"
fi
got=$(fm_watchdog_launch_command "$ACCT_B")
if [ "$got" = "$SHED_PREFIX CLAUDE_CONFIG_DIR=$(printf '%q' "$ACCT_B") claude --dangerously-skip-permissions --remote-control firstmate-primary" ]; then
  pass "launch: path account with remote control on carries shed, permission, and remote-control flags"
else
  fail "launch: unexpected path-account command with remote control on: $got"
fi
rm -f "$TMPHOME/config/claude-remote-control"
case "$(fm_watchdog_launch_command "$ACCT_B") $(fm_watchdog_launch_command ordinary)" in
  *--resume*|*--continue*) fail "launch: an account launch must never resume" ;;
  *) pass "launch: an account launch never resumes" ;;
esac

# --- 25b. every restart/launch path sends the boot permission flags ----------
SENT_PATHS="$TMPHOME/sent-paths.log"
fm_backend_target_exists() { return 0; }
fm_backend_agent_alive() { printf 'dead'; }
fm_backend_send_text_submit() { printf '%s\n' "$3" >>"$SENT_PATHS"; printf 'empty'; }
fm_watchdog_liveness_target() { printf 'test:0\n'; }
fm_watchdog_pane_busy() { return 1; }
fm_backend_composer_state() { printf 'empty\n'; }
fm_watchdog_inject() { return 0; }
fm_watchdog_wait_for_stow() { return 0; }
fm_watchdog_context_band() { printf 'restart\n'; }
printf 'on\n' >"$TMPHOME/config/claude-remote-control"
rm -f "$TMPHOME/state/.primary-watchdog.account"

# Path 1: crashed-harness launch (fm_watchdog_launch_primary)
: >"$SENT_PATHS"
fm_watchdog_launch_primary "test:0" "tmux" >/dev/null 2>&1
if grep -qx 'claude --dangerously-skip-permissions --remote-control firstmate-primary' "$SENT_PATHS"; then
  pass "launch-paths: crashed-harness launch uses boot permission and remote-control flags"
else
  fail "launch-paths: crashed-harness launch missing flags ($(cat "$SENT_PATHS"))"
fi

# Path 2: reset restart (fm_watchdog_handle_reset -> fm_watchdog_restart_primary)
: >"$SENT_PATHS"
fm_watchdog_handle_reset "test:0" "tmux" >/dev/null 2>&1
if grep -qx 'claude --dangerously-skip-permissions --remote-control firstmate-primary' "$SENT_PATHS"; then
  pass "launch-paths: reset restart uses boot permission and remote-control flags"
else
  fail "launch-paths: reset restart missing flags ($(cat "$SENT_PATHS"))"
fi

# Path 3: account switch (fm_watchdog_switch_account -> fm_watchdog_restart_primary)
: >"$SENT_PATHS"
fm_watchdog_switch_account "test:0" "tmux" "$ACCT_B" >/dev/null 2>&1
if grep -qx "$SHED_PREFIX CLAUDE_CONFIG_DIR=$(printf '%q' "$ACCT_B") claude --dangerously-skip-permissions --remote-control firstmate-primary" "$SENT_PATHS"; then
  pass "launch-paths: account switch uses shed, boot permission, and remote-control flags"
else
  fail "launch-paths: account switch missing flags ($(cat "$SENT_PATHS"))"
fi
rm -f "$TMPHOME/config/claude-remote-control" "$TMPHOME/state/.primary-watchdog.account"
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"

# Switching to ordinary keeps config/claude-orchestrator-account at $HOME/.claude so the worker guard stays active
fm_watchdog_record_account ordinary
if [ "$(cat "$TMPHOME/config/claude-orchestrator-account" 2>/dev/null)" = "$HOME/.claude" ] \
  && [ "$(cat "$TMPHOME/state/.primary-watchdog.account" 2>/dev/null)" = ordinary ]; then
  pass "record-account: switching to ordinary records ordinary and keeps orchestrator guard at \$HOME/.claude"
else
  fail "record-account: switching to ordinary must keep config/claude-orchestrator-account at \$HOME/.claude"
fi
fm_watchdog_record_account "$ACCT_B"
if [ "$(cat "$TMPHOME/config/claude-orchestrator-account" 2>/dev/null)" = "$ACCT_B" ]; then
  pass "record-account: switching to a path account updates config/claude-orchestrator-account"
else
  fail "record-account: switching to a path must update config/claude-orchestrator-account"
fi
rm -f "$TMPHOME/state/.primary-watchdog.account"
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"

# --- 26. cycle: a limit-blocked primary moves to the account with room -------
export FM_WATCHDOG_SKIP_SLEEP=1 FM_SUPERVISOR_TARGET="test:0"
FM_WATCHDOG_NOW=$(date -d "2026-01-01T00:00:00+00:00" +%s)
# shellcheck disable=SC2329 # Test doubles invoked indirectly by the sourced script under test.
fm_watchdog_verified_target() { printf 'test:0 tmux\n'; }
fm_watchdog_primary_blocked() { printf 'limit\n'; }
fm_watchdog_liveness_target() { printf 'test:0\n'; }
fm_watchdog_pane_busy() { return 1; }
fm_backend_composer_state() { printf 'empty\n'; }
fm_watchdog_inject() { return 0; }
fm_watchdog_wait_for_stow() { return 0; }
SWITCHED=""
fm_watchdog_restart_primary() { SWITCHED="$1 $2 ${3:-}"; return 0; }
HANDLED=""
fm_watchdog_handle_reset() { HANDLED="$1 $2"; }
QUOTA_B='{"providers":[{"provider":"claude","windows":[{"id":"five_hour","percentRemaining":80},{"id":"seven_day","percentRemaining":60}]}]}'
rm -f "$TMPHOME/state/.watchdog-last-action" "$TMPHOME/state/.watchdog-last-reset" \
  "$TMPHOME/state/.watchdog-switch-next" "$TMPHOME/state/.primary-watchdog.account"
fm_watchdog_cycle 2>/dev/null
if [ "$SWITCHED" = "test:0 tmux $ACCT_B" ] && [ -z "$HANDLED" ] \
  && [ "$(cat "$TMPHOME/state/.primary-watchdog.account" 2>/dev/null)" = "$ACCT_B" ] \
  && [ "$(cat "$TMPHOME/config/claude-orchestrator-account")" = "$ACCT_B" ]; then
  pass "cycle: a long limit switches the primary and records the new account"
else
  fail "cycle: expected a switch to $ACCT_B with the account recorded (switched='$SWITCHED' handled='$HANDLED')"
fi

# 26a. a reset close at hand is waited for, not switched around
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
QUOTA_A='{"providers":[{"provider":"claude","windows":[{"id":"five_hour","percentRemaining":0,"resetsAt":"2026-01-01T00:10:00+00:00"},{"id":"seven_day","percentRemaining":30}]}]}'
SWITCHED=""
HANDLED=""
rm -f "$TMPHOME/state/.watchdog-last-action" "$TMPHOME/state/.watchdog-last-reset" "$TMPHOME/state/.watchdog-switch-next"
fm_watchdog_cycle 2>/dev/null
if [ -z "$SWITCHED" ] && [ "$HANDLED" = "test:0 tmux" ]; then
  pass "cycle: a reset within the minimum wait is waited for, not switched"
else
  fail "cycle: a near reset must be waited for (switched='$SWITCHED' handled='$HANDLED')"
fi

# 26b. no other account has room: the pass defers to a later re-check
QUOTA_A='{"providers":[{"provider":"claude","windows":[{"id":"five_hour","percentRemaining":0,"resetsAt":"2026-01-01T04:00:00+00:00"},{"id":"seven_day","percentRemaining":30}]}]}'
QUOTA_B='{"providers":[{"provider":"claude","windows":[{"id":"five_hour","percentRemaining":0},{"id":"seven_day","percentRemaining":60}]}]}'
SWITCHED=""
HANDLED=""
rm -f "$TMPHOME/state/.watchdog-last-action" "$TMPHOME/state/.watchdog-last-reset" "$TMPHOME/state/.watchdog-switch-next"
fm_watchdog_cycle 2>/dev/null
if [ -z "$SWITCHED" ] && [ -z "$HANDLED" ] && [ -s "$TMPHOME/state/.watchdog-switch-next" ]; then
  pass "cycle: with no account free, the choice is re-checked later instead of sleeping through the reset"
else
  fail "cycle: no free account must defer to a re-check (switched='$SWITCHED' handled='$HANDLED')"
fi
fm_watchdog_cycle 2>/dev/null
if [ -z "$SWITCHED" ] && [ -z "$HANDLED" ]; then
  pass "cycle: a pending re-check is not repeated before it is due"
else
  fail "cycle: the re-check must wait until it is due"
fi
QUOTA_B='{"providers":[{"provider":"claude","windows":[{"id":"five_hour","percentRemaining":70},{"id":"seven_day","percentRemaining":60}]}]}'
rm -f "$TMPHOME/state/.watchdog-last-action"
FM_WATCHDOG_NOW=$((FM_WATCHDOG_NOW + 1900)) fm_watchdog_cycle 2>/dev/null
if [ "$SWITCHED" = "test:0 tmux $ACCT_B" ] && [ ! -e "$TMPHOME/state/.watchdog-switch-next" ]; then
  pass "cycle: once another account frees up, the due re-check switches to it"
else
  fail "cycle: the due re-check must switch to the freed account (switched='$SWITCHED')"
fi

# 26c-stale. a stale limit banner with healthy current-account quota returns immediately (no switch, no sleep/reset)
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
QUOTA_A='{"providers":[{"provider":"claude","windows":[{"id":"five_hour","percentRemaining":95,"resetsAt":"2026-01-01T04:40:00+00:00"},{"id":"seven_day","percentRemaining":60}]}]}'
QUOTA_B='{"providers":[{"provider":"claude","windows":[{"id":"five_hour","percentRemaining":80},{"id":"seven_day","percentRemaining":60}]}]}'
rm -f "$TMPHOME/state/.watchdog-last-action" "$TMPHOME/state/.watchdog-last-reset" "$TMPHOME/state/.watchdog-switch-next" "$TMPHOME/state/.primary-watchdog.account"
fm_watchdog_pane_busy() { return 1; }
SWITCHED=""
HANDLED=""
fm_watchdog_cycle 2>/dev/null
if [ -z "$SWITCHED" ] && [ -z "$HANDLED" ] && [ ! -e "$TMPHOME/state/.primary-watchdog.account" ]; then
  pass "cycle: a stale limit banner with healthy quota returns without switching or resetting"
else
  fail "cycle: healthy quota must not switch or fall through to reset (switched='$SWITCHED' handled='$HANDLED')"
fi
QUOTA_A='{"providers":[{"provider":"claude","windows":[{"id":"five_hour","percentRemaining":0,"resetsAt":"2026-01-01T04:00:00+00:00"},{"id":"seven_day","percentRemaining":30}]}]}'

# 26c. a busy pane defers the switch without recording cooldown or new account
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
rm -f "$TMPHOME/state/.watchdog-last-action" "$TMPHOME/state/.watchdog-switch-next" "$TMPHOME/state/.primary-watchdog.account"
fm_watchdog_pane_busy() { return 0; }
SWITCHED=""
fm_watchdog_cycle 2>/dev/null
if [ -z "$SWITCHED" ] && [ ! -e "$TMPHOME/state/.primary-watchdog.account" ] && [ ! -e "$TMPHOME/state/.watchdog-last-action" ]; then
  pass "cycle: a busy pane defers the switch without tripping cooldown"
else
  fail "cycle: a busy pane must defer without recording account or cooldown"
fi

# 26c-fail. a failed switch leaves account files untouched, does not fall through to reset, and trips cooldown
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
rm -f "$TMPHOME/state/.watchdog-last-action" "$TMPHOME/state/.watchdog-last-reset" "$TMPHOME/state/.watchdog-switch-next" "$TMPHOME/state/.primary-watchdog.account"
fm_watchdog_pane_busy() { return 1; }
fm_watchdog_restart_primary() { return 1; }
SWITCHED=""
HANDLED=""
fm_watchdog_cycle 2>/dev/null
rc=$?
if [ "$rc" -ne 0 ] && [ -z "$HANDLED" ] \
  && [ ! -e "$TMPHOME/state/.primary-watchdog.account" ] \
  && [ "$(cat "$TMPHOME/config/claude-orchestrator-account")" = "$ACCT_A" ] \
  && [ -s "$TMPHOME/state/.watchdog-last-action" ]; then
  pass "cycle: failed switch leaves account files untouched, skips reset fallthrough, and records cooldown"
else
  fail "cycle: failed switch handling wrong (rc=$rc handled='$HANDLED' acct='$(cat "$TMPHOME/config/claude-orchestrator-account")')"
fi
# Subsequent poll within cooldown is suppressed rather than hammering retries
RETRY_CALLED=""
fm_watchdog_restart_primary() { RETRY_CALLED=1; return 0; }
fm_watchdog_cycle 2>/dev/null
if [ -z "$RETRY_CALLED" ]; then
  pass "cycle: cooldown bounds retries after a failed switch"
else
  fail "cycle: cooldown must suppress immediate retry after a failed switch"
fi
fm_watchdog_restart_primary() { SWITCHED="$1 $2 ${3:-}"; return 0; }

# 26d. without config/primary-accounts the old wait-for-reset path is unchanged
rm -f "$PA" "$TMPHOME/state/.watchdog-last-action" "$TMPHOME/state/.watchdog-last-reset"
fm_watchdog_pane_busy() { return 1; }
export FM_WATCHDOG_QUOTA_JSON="$TMPHOME/quota26.json"
printf '%s\n' "$QUOTA_A" >"$FM_WATCHDOG_QUOTA_JSON"
SWITCHED=""
HANDLED=""
fm_watchdog_cycle 2>/dev/null
if [ -z "$SWITCHED" ] && [ "$HANDLED" = "test:0 tmux" ]; then
  pass "cycle: without config/primary-accounts the primary waits for its reset as before"
else
  fail "cycle: no config must keep the old behavior (switched='$SWITCHED' handled='$HANDLED')"
fi
unset FM_WATCHDOG_QUOTA_JSON FM_WATCHDOG_SKIP_SLEEP FM_SUPERVISOR_TARGET FM_WATCHDOG_NOW
rm -f "$TMPHOME/config/claude-orchestrator-account" "$TMPHOME/state/.primary-watchdog.account" \
  "$TMPHOME/state/.watchdog-last-action" "$TMPHOME/state/.watchdog-last-reset" "$TMPHOME/state/.watchdog-switch-next"

# --- 27. pre-switch save: /stow with bounded wait + model-free fallback ------
. "$ROOT/bin/fm-primary-watchdog.sh"
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
fm_watchdog_liveness_target() { printf 'test:0\n'; }
fm_watchdog_pane_busy() { return 1; }
SWITCHED=""
fm_watchdog_restart_primary() { SWITCHED="$1 $2 ${3:-}"; return 0; }

# 27a. /stow succeeds within bounded wait: no model-free fallback needed
STOW_INJECTS="$TMPHOME/switch-stow-injects.log"
: >"$STOW_INJECTS"
fm_backend_composer_state() { printf 'empty\n'; }
fm_watchdog_inject() { printf '%s\n' "$3" >>"$STOW_INJECTS"; return 0; }
fm_watchdog_wait_for_stow() { return 0; }
rm -f "$TMPHOME/state/.primary-watchdog.switch-handoff.json" "$TMPHOME/state"/precompact-checkpoint-*.json
SWITCHED=""
fm_watchdog_switch_account "test:0" "tmux" "$ACCT_B" >/dev/null 2>&1
rc=$?
cp_files=$(find "$TMPHOME/state" -maxdepth 1 -name 'precompact-checkpoint-*.json' 2>/dev/null)
if [ "$rc" -eq 0 ] && [ "$SWITCHED" = "test:0 tmux $ACCT_B" ] \
  && grep -q '/stow' "$STOW_INJECTS" \
  && [ -z "$cp_files" ] \
  && [ ! -e "$TMPHOME/state/.primary-watchdog.switch-handoff.json" ]; then
  pass "switch-save: /stow completion restarts without model-free fallback"
else
  fail "switch-save: expected /stow then switch without fallback (rc=$rc switched='$SWITCHED' cp='$cp_files')"
fi

# 27b. /stow times out (limit-blocked session): runs model-free checkpoint and still switches
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
printf 'task=demo\n' >"$TMPHOME/state/demo-task.meta"
printf 'needs-decision [at=100]: pick option A or B\n' >"$TMPHOME/state/demo-task.status"
printf '2026-01-01T00:00:00Z\t7\tstatus\tdemo-task\tline\n' >"$TMPHOME/state/.wake-queue"
rm -f "$TMPHOME/state/.primary-watchdog.switch-handoff.json" "$TMPHOME/state"/precompact-checkpoint-*.json
fm_backend_composer_state() { printf 'empty\n'; }
fm_watchdog_inject() { return 0; }
fm_watchdog_wait_for_stow() { return 1; }
SWITCHED=""
fm_watchdog_switch_account "test:0" "tmux" "$ACCT_B" >/dev/null 2>&1
rc=$?
CP_FILE=$(find "$TMPHOME/state" -maxdepth 1 -name 'precompact-checkpoint-*.json' 2>/dev/null | sort -r | head -1)
if [ "$rc" -eq 0 ] && [ "$SWITCHED" = "test:0 tmux $ACCT_B" ] \
  && [ -n "$CP_FILE" ] && [ -f "$CP_FILE" ] \
  && [ ! -e "$TMPHOME/state/.primary-watchdog.switch-handoff.json" ] \
  && jq -e '
      (.tasks_in_flight | index("demo-task") != null)
      and (.open_decisions | length >= 1)
      and (.wake_queue | length == 1)
    ' "$CP_FILE" >/dev/null 2>&1; then
  pass "switch-save: /stow timeout runs model-free checkpoint and still switches"
else
  fail "switch-save: /stow timeout fallback checkpoint invalid or switch blocked (rc=$rc switched='$SWITCHED' cp='$CP_FILE')"
fi

# 27c. composer unknown (limit banner hides prompt): skips /stow, runs model-free checkpoint, still switches
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
rm -f "$TMPHOME/state"/precompact-checkpoint-*.json
INJECT_CALLED=""
fm_backend_composer_state() { printf 'unknown\n'; }
fm_watchdog_inject() { INJECT_CALLED=1; return 0; }
SWITCHED=""
fm_watchdog_switch_account "test:0" "tmux" "$ACCT_B" >/dev/null 2>&1
rc=$?
CP_FILE=$(find "$TMPHOME/state" -maxdepth 1 -name 'precompact-checkpoint-*.json' 2>/dev/null | sort -r | head -1)
if [ "$rc" -eq 0 ] && [ -z "$INJECT_CALLED" ] && [ "$SWITCHED" = "test:0 tmux $ACCT_B" ] \
  && [ -n "$CP_FILE" ] && [ -f "$CP_FILE" ]; then
  pass "switch-save: unknown composer falls back directly to model-free checkpoint and switches"
else
  fail "switch-save: unknown composer must fall back and switch (rc=$rc inject='$INJECT_CALLED' switched='$SWITCHED' cp='$CP_FILE')"
fi

# 27d. pending composer input defers the switch and never exits the pane
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
rm -f "$TMPHOME/state/.primary-watchdog.account"
fm_backend_composer_state() { printf 'pending\n'; }
SWITCHED=""
fm_watchdog_switch_account "test:0" "tmux" "$ACCT_B" >/dev/null 2>&1
rc=$?
if [ "$rc" -eq 2 ] && [ -z "$SWITCHED" ] && [ ! -e "$TMPHOME/state/.primary-watchdog.account" ]; then
  pass "switch-save: pending composer input defers the switch without exiting"
else
  fail "switch-save: pending composer must defer (rc=$rc switched='$SWITCHED')"
fi

# 27e. stow inject failure falls back to model-free checkpoint and still switches
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
rm -f "$TMPHOME/state"/precompact-checkpoint-*.json
fm_backend_composer_state() { printf 'empty\n'; }
fm_watchdog_inject() { return 1; }
SWITCHED=""
fm_watchdog_switch_account "test:0" "tmux" "$ACCT_B" >/dev/null 2>&1
rc=$?
CP_FILE=$(find "$TMPHOME/state" -maxdepth 1 -name 'precompact-checkpoint-*.json' 2>/dev/null | sort -r | head -1)
if [ "$rc" -eq 0 ] && [ "$SWITCHED" = "test:0 tmux $ACCT_B" ] && [ -n "$CP_FILE" ] && [ -f "$CP_FILE" ]; then
  pass "switch-save: /stow inject failure runs model-free checkpoint and switches"
else
  fail "switch-save: inject failure must fall back and switch (rc=$rc switched='$SWITCHED' cp='$CP_FILE')"
fi

# 27f. checkpoint failure never blocks the switch
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
FAIL_BIN="$TMPHOME/fail-checkpoint-bin"
mkdir -p "$FAIL_BIN"
printf '#!/usr/bin/env bash\nexit 1\n' >"$FAIL_BIN/fm-precompact-checkpoint.sh"
chmod +x "$FAIL_BIN/fm-precompact-checkpoint.sh"
SAVE_DIR_SAVED="$FM_WATCHDOG_DIR"
FM_WATCHDOG_DIR="$FAIL_BIN"
rm -f "$TMPHOME/state"/precompact-checkpoint-*.json
fm_backend_composer_state() { printf 'empty\n'; }
fm_watchdog_inject() { return 1; }
SWITCHED=""
fm_watchdog_switch_account "test:0" "tmux" "$ACCT_B" >/dev/null 2>&1
rc=$?
FM_WATCHDOG_DIR="$SAVE_DIR_SAVED"
if [ "$rc" -eq 0 ] && [ "$SWITCHED" = "test:0 tmux $ACCT_B" ] \
  && [ ! -e "$TMPHOME/state/.primary-watchdog.switch-handoff.json" ]; then
  pass "switch-save: a failing checkpoint helper never blocks the switch"
else
  fail "switch-save: a failing checkpoint helper must not block the switch (rc=$rc switched='$SWITCHED')"
fi

# 27g. pane turning busy during/after /stow timeout defers instead of exiting
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
rm -f "$TMPHOME/state/.primary-watchdog.account"
BUSY_CALLS=0
fm_watchdog_pane_busy() {
  BUSY_CALLS=$((BUSY_CALLS + 1))
  [ "$BUSY_CALLS" -ge 2 ]
}
fm_backend_composer_state() { printf 'empty\n'; }
fm_watchdog_inject() { return 0; }
fm_watchdog_wait_for_stow() { return 1; }
SWITCHED=""
fm_watchdog_switch_account "test:0" "tmux" "$ACCT_B" >/dev/null 2>&1
rc=$?
fm_watchdog_pane_busy() { return 1; }
if [ "$rc" -eq 2 ] && [ -z "$SWITCHED" ] && [ ! -e "$TMPHOME/state/.primary-watchdog.account" ]; then
  pass "switch-save: a pane busy after /stow timeout defers the switch instead of exiting"
else
  fail "switch-save: busy pane after /stow timeout must defer (rc=$rc switched='$SWITCHED' calls=$BUSY_CALLS)"
fi

# 27h. launch send-failed (exit 0 on stdout) fails the switch and keeps account + transcript pin intact
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
printf '/tmp/keep-pin.jsonl\n' >"$TMPHOME/state/.primary-watchdog.transcript"
rm -f "$TMPHOME/state/.primary-watchdog.account" "$TMPHOME/state/.primary-watchdog.repin-after"
. "$ROOT/bin/fm-primary-watchdog.sh"
fm_backend_target_exists() { return 0; }
fm_backend_agent_alive() { printf 'dead'; }
fm_backend_send_text_submit() { printf 'send-failed'; return 0; }
fm_watchdog_liveness_target() { printf 'test:0\n'; }
fm_watchdog_pane_busy() { return 1; }
fm_backend_composer_state() { printf 'empty\n'; }
fm_watchdog_inject() { return 0; }
fm_watchdog_wait_for_stow() { return 0; }
fm_watchdog_switch_account "test:0" "tmux" "$ACCT_B" >/dev/null 2>&1
rc=$?
if [ "$rc" -ne 0 ] \
  && [ ! -e "$TMPHOME/state/.primary-watchdog.account" ] \
  && [ "$(cat "$TMPHOME/config/claude-orchestrator-account")" = "$ACCT_A" ] \
  && [ "$(cat "$TMPHOME/state/.primary-watchdog.transcript" 2>/dev/null)" = "/tmp/keep-pin.jsonl" ]; then
  pass "switch-fail: send-failed launch verdict fails the switch without corrupting account or transcript pin"
else
  fail "switch-fail: send-failed launch must fail and preserve account + pin (rc=$rc)"
fi

# 27i. bare-shell unknown verdict (exit 0) succeeds on launch and records the new account + repin marker
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
printf '/tmp/old-pin.jsonl\n' >"$TMPHOME/state/.primary-watchdog.transcript"
rm -f "$TMPHOME/state/.primary-watchdog.account" "$TMPHOME/state/.primary-watchdog.repin-after"
fm_backend_send_text_submit() { printf 'unknown'; return 0; }
fm_watchdog_switch_account "test:0" "tmux" "$ACCT_B" >/dev/null 2>&1
rc=$?
if [ "$rc" -eq 0 ] \
  && [ "$(cat "$TMPHOME/state/.primary-watchdog.account" 2>/dev/null)" = "$ACCT_B" ] \
  && [ "$(cat "$TMPHOME/config/claude-orchestrator-account")" = "$ACCT_B" ] \
  && [ ! -e "$TMPHOME/state/.primary-watchdog.transcript" ] \
  && [ -s "$TMPHOME/state/.primary-watchdog.repin-after" ]; then
  pass "switch-launch: bare-shell unknown submit verdict succeeds and records account + repin"
else
  fail "switch-launch: unknown submit verdict must succeed on bare-shell launch (rc=$rc)"
fi

# 27j. pending verdict or nonzero submit exit fails launch
printf '%s\n' "$ACCT_A" >"$TMPHOME/config/claude-orchestrator-account"
rm -f "$TMPHOME/state/.primary-watchdog.account"
fm_backend_send_text_submit() { printf 'pending'; return 0; }
fm_watchdog_switch_account "test:0" "tmux" "$ACCT_B" >/dev/null 2>&1
rc_pending=$?
fm_backend_send_text_submit() { printf 'empty'; return 1; }
fm_watchdog_switch_account "test:0" "tmux" "$ACCT_B" >/dev/null 2>&1
rc_nonzero=$?
if [ "$rc_pending" -ne 0 ] && [ "$rc_nonzero" -ne 0 ] \
  && [ ! -e "$TMPHOME/state/.primary-watchdog.account" ]; then
  pass "switch-fail: pending verdict and nonzero submit exit both fail launch"
else
  fail "switch-fail: pending ($rc_pending) and nonzero ($rc_nonzero) must fail launch"
fi

# 27k. fm_watchdog_account_quota_json unsets CLAUDE_CONFIG_DIR for $HOME/.claude as well as ordinary
FAKE_QA_BIN="$TMPHOME/fake-qa-bin"
mkdir -p "$FAKE_QA_BIN"
cat >"$FAKE_QA_BIN/quota-axi" <<'EOF'
#!/usr/bin/env bash
printf '{"providers":[{"provider":"claude","ccd":"%s"}]}\n' "${CLAUDE_CONFIG_DIR-<unset>}"
EOF
chmod +x "$FAKE_QA_BIN/quota-axi"
got_home=$(PATH="$FAKE_QA_BIN:$PATH" CLAUDE_CONFIG_DIR="/tmp/ambient" fm_watchdog_account_quota_json "$HOME/.claude" | jq -r '.providers[0].ccd')
got_ord=$(PATH="$FAKE_QA_BIN:$PATH" CLAUDE_CONFIG_DIR="/tmp/ambient" fm_watchdog_account_quota_json ordinary | jq -r '.providers[0].ccd')
got_other=$(PATH="$FAKE_QA_BIN:$PATH" CLAUDE_CONFIG_DIR="/tmp/ambient" fm_watchdog_account_quota_json "$ACCT_B" | jq -r '.providers[0].ccd')
if [ "$got_home" = "<unset>" ] && [ "$got_ord" = "<unset>" ] && [ "$got_other" = "$ACCT_B" ]; then
  pass "quota-json: \$HOME/.claude and ordinary both unset CLAUDE_CONFIG_DIR while other paths export it"
else
  fail "quota-json: expected <unset>/<unset>/$ACCT_B, got '$got_home'/'$got_ord'/'$got_other'"
fi

rm -f "$TMPHOME/state/demo-task.meta" "$TMPHOME/state/demo-task.status" "$TMPHOME/state/.wake-queue" \
  "$TMPHOME/state/.primary-watchdog.transcript" "$TMPHOME/state/.primary-watchdog.switch-handoff.json" \
  "$TMPHOME/state/.primary-watchdog.repin-after" "$TMPHOME/state"/precompact-checkpoint-*.json \
  "$TMPHOME/config/claude-orchestrator-account" "$TMPHOME/state/.primary-watchdog.account"

# --- 16. always-on arming: singleton pidfile + idempotent arm ---------------
# The disable seam turns the presence gate off without touching config.
if FM_WATCHDOG_DISABLE=1 fm_watchdog_enabled; then
  fail "arm: FM_WATCHDOG_DISABLE=1 must disable the presence gate"
else
  pass "arm: FM_WATCHDOG_DISABLE=1 disables the presence gate"
fi

# A live pid recorded in the pidfile makes arm attach instead of spawning.
sleep 300 & HOLDER=$!
printf '%s\n' "$HOLDER" >"$TMPHOME/state/.primary-watchdog.pid"
out=$(fm_watchdog_arm)
if [ "$out" = "primary-watchdog: attached pid=$HOLDER" ]; then
  pass "arm: attaches to a live loop instead of spawning a second one"
else
  fail "arm: expected attach to pid $HOLDER, got: $out"
fi

# A dead pid in the pidfile is not a live singleton.
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null
if fm_watchdog_singleton_live >/dev/null; then
  fail "arm: a dead pidfile holder must not read as a live singleton"
else
  pass "arm: a dead pidfile holder does not read as a live singleton"
fi

# main defers to another live loop owning the pidfile.
sleep 300 & HOLDER=$!
printf '%s\n' "$HOLDER" >"$TMPHOME/state/.primary-watchdog.pid"
fm_watchdog_verified_target() { printf 'test:0 tmux\n'; }
if fm_watchdog_main >/dev/null 2>&1; then
  pass "run: a second loop defers to the live pidfile owner and exits"
else
  fail "run: deferring to a live pidfile owner must exit 0"
fi
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null
rm -f "$TMPHOME/state/.primary-watchdog.pid"

# --- 20. a fresh loop start clears a prior loop's escalation marker --------
# The marker is otherwise only removed when a harness resolves at inject time,
# so a stale one would silence the log-once escalation for the new loop's life.
: >"$TMPHOME/state/.watchdog-harness-unknown"
fm_watchdog_verified_target() { printf 'test:0 tmux\n'; }
fm_watchdog_pin_primary_transcript() { return 0; }
fm_watchdog_cycle() { exit 0; }
(fm_watchdog_main) >/dev/null 2>&1
if [ ! -e "$TMPHOME/state/.watchdog-harness-unknown" ]; then
  pass "run: loop start removes a pre-existing harness-unknown marker"
else
  fail "run: a stale harness-unknown marker survived loop start"
fi
rm -f "$TMPHOME/state/.primary-watchdog.pid"

if [ "$FAILED" -eq 0 ]; then
  echo "all tests passed"
  exit 0
else
  echo "some tests failed"
  exit 1
fi
