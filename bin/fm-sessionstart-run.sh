#!/usr/bin/env bash
# Session-open entry point for harnesses that RUN the digest instead of asking
# the agent to. It is the one command those harnesses' session-open adapters
# invoke, and it decides, from the session-open source, whether this open needs
# the full digest, a context re-emit, or nothing at all.
#
# Why running beats nudging: bin/fm-sessionstart-nudge.sh can only ASK the agent
# to take the helm, and an agent can defer that, including when a first-command
# skill has its own read-only path. When the native adapter injects this
# command's stdout into model context, running the digest here removes that
# discretion - the helm is taken before the model's first turn, whatever the
# first turn is.
#
# Usage: fm-sessionstart-run.sh [--source <source>] [--conversation-id <id>] [--pi-prerequisite]
#   --source  The harness's own session-open source. When omitted, the source is
#             read from a Claude/Codex-shaped JSON hook payload on stdin
#             (the `source` field). An unreadable or unrecognized source is
#             treated as `startup`, because taking the helm redundantly is
#             cheap and idempotent while not taking it is the whole bug.
#   --conversation-id
#             The harness conversation this open belongs to, when its transport
#             carries one (Antigravity's SessionStart payload does). It makes a
#             repeated `startup` on an ALREADY-COMPLETED live session idempotent:
#             a hook may re-fire mid-conversation (for example after a Stop-hook
#             park) without a new conversation, and re-running the whole startup
#             would inject a second full digest into an open context. The id is
#             recorded beside the completion proof, and a startup whose id
#             differs is a new conversation, so it gets the full digest.
#   --pi-prerequisite
#             Internal Pi extension mode. An intentional gate/scope stand-down
#             exits 3 so provider preflight can distinguish it from an eligible
#             native attempt that settled without output. Every ordinary hook
#             invocation retains the always-zero compatibility contract below.
#
# Source routing (see docs/sessionstart-nudge.md for the per-harness names):
#   startup, new            full digest - this process has not taken the helm.
#                           Silent only when --conversation-id names the
#                           conversation this live session's completed startup
#                           already served.
#   clear, compact          `--reemit` digest only when this lock owner recorded
#                           a completed full startup; otherwise a full digest,
#                           so a startup killed mid-sweep is finished first
#   resume, reload, fork    delegate to the nudge wrapper. Prior context is
#                           restored on these, so re-running is redundant when
#                           this process still holds the lock (the nudge stays
#                           silent) and a plain instruction is enough when a new
#                           process resumed an old session (the nudge fires).
#
# Every ordinary transport path exits 0, exactly like the nudge wrapper: a
# Claude SessionStart exit 2 blocks session initialization, so a failed session
# start must reach the agent as digest text it can act on, never as a refusal to
# open the session. The internal Pi prerequisite's silent exit 3 never reaches a
# harness hook; it only distinguishes intentional ineligibility before provider
# preflight. A lock another live session holds and a truncated digest are
# reported inside the digest, while broken GitHub auth arrives through the
# deferred network result inline or as a wake, for exactly that reason.
# A fresh clone has no gitignored state dir yet; a root that otherwise
# qualifies as primary gets one created here before the scope check runs, so
# the first session takes the helm without a manual `mkdir state`.
#
# WALL-CLOCK CAP: the whole run is one child bounded at 150s by default, above
# the digest's own 120s bound and below the 180s registered hook timeout. The
# cap is kept a small margin above a longer FM_SESSION_START_TIMEOUT, so the
# digest's stage-naming STARTUP TRUNCATED banner is still delivered first;
# FM_SESSIONSTART_TIMEOUT overrides the cap itself. This is containment, not a
# proven-cause fix: a sleeping session-start child was seen to outlive both of
# those bounds, and the operation it was blocked in is unknown.
# docs/sessionstart-nudge.md owns the details.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
COMPLETION_FILE="$STATE/.session-start-complete"
CONVERSATION_FILE="$STATE/.session-start-conversation"

# --- overall wall-clock cap ---------------------------------------------------
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

# The effective cap is 150s unless an operator overrides it with
# FM_SESSIONSTART_TIMEOUT. The cap is also kept a small margin above the digest's
# own FM_SESSION_START_TIMEOUT bound, because the digest must reach its
# stage-naming STARTUP TRUNCATED banner before this containment cap TERMs it.
# A non-numeric or non-positive value is not a bound, so it is ignored rather
# than passed on.
sessionstart_cap() {
  local cap=150 budget=
  case "${FM_SESSIONSTART_TIMEOUT:-}" in
    ''|0|0*|*[!0-9]*) ;;
    *) cap=$FM_SESSIONSTART_TIMEOUT ;;
  esac
  case "${FM_SESSION_START_TIMEOUT:-}" in
    ''|0|0*|*[!0-9]*) ;;
    *) budget=$FM_SESSION_START_TIMEOUT ;;
  esac
  if [ -n "$budget" ]; then
    [ $((budget + 5)) -le "$cap" ] || cap=$((budget + 5))
  fi
  printf '%s\n' "$cap"
}

if [ -z "${FM_SESSIONSTART_BOUNDED:-}" ]; then
  SESSIONSTART_CAP=$(sessionstart_cap)
  # The watchdog gets its own process group so that it survives a SIGKILL of the
  # caller's group, sees its owner gone, and ends the run.
  if command -v perl >/dev/null 2>&1; then
    set -m
    fm_timeout_background fm_exec_timed "$SESSIONSTART_CAP" 2 env FM_SESSIONSTART_BOUNDED=1 \
      "$SCRIPT_DIR/fm-sessionstart-run.sh" "$@"
    SESSIONSTART_WATCHDOG=$!
    set +m
    wait "$SESSIONSTART_WATCHDOG"
  else
    fm_run_timed "$SESSIONSTART_CAP" env FM_SESSIONSTART_BOUNDED=1 \
      "$SCRIPT_DIR/fm-sessionstart-run.sh" "$@"
  fi
  SESSIONSTART_RC=$?
  case "$SESSIONSTART_RC" in
    0|3) exit "$SESSIONSTART_RC" ;;
    124)
      printf 'STARTUP CAPPED - the session-open hook hit its %ss wall-clock cap; the session opened anyway. Run bin/fm-session-start.sh to finish taking the helm.\n' \
        "$SESSIONSTART_CAP"
      exit 0
      ;;
    *)
      if [ "$SESSIONSTART_RC" -eq 125 ]; then
        printf 'STARTUP FAILED - the session-open hook could not set up its wall-clock cap (status 125), so it did not run. Check that TMPDIR is writable, then run bin/fm-session-start.sh to finish taking the helm.\n'
      else
        printf 'STARTUP FAILED - the session-open hook ended with status %s before finishing. Run bin/fm-session-start.sh to finish taking the helm.\n' \
          "$SESSIONSTART_RC"
      fi
      case " $* " in *' --pi-prerequisite '*) exit "$SESSIONSTART_RC" ;; esac
      exit 0
      ;;
  esac
else
  # Outlive the foreground child on cancellation, so its nested bounds finish
  # tearing down before the watchdog KILLs what is left of this group.
  trap 'exit 143' TERM
  unset FM_SESSIONSTART_BOUNDED
fi

# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"

SOURCE=
CONVERSATION_ID=
PI_PREREQUISITE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --source)
      SOURCE=${2:-}
      # A bare trailing --source leaves the source empty rather than aborting,
      # so a malformed call still falls through to taking the helm.
      if [ $# -ge 2 ]; then shift 2; else shift; fi
      ;;
    --source=*) SOURCE=${1#--source=}; shift ;;
    --conversation-id)
      CONVERSATION_ID=${2:-}
      if [ $# -ge 2 ]; then shift 2; else shift; fi
      ;;
    --pi-prerequisite) PI_PREREQUISITE=1; shift ;;
    *) shift ;;
  esac
done

stand_down() {
  if [ "$PI_PREREQUISITE" = 1 ]; then
    exit 3
  fi
  exit 0
}

# The same two eligibility owners the nudge wrapper uses, so a no-mistakes gate
# agent and an unmarked task worktree can never run a session start for a home
# they do not own. Pi's preflight-only status preserves that intentional silence
# without mistaking it for a failed eligible attempt that needs the manual nudge.
fm_is_gate_agent "$FM_ROOT" && stand_down
if [ ! -d "$STATE" ] && fm_primary_root_matches "$FM_ROOT"; then
  if ! MKDIR_ERR=$(mkdir -p "$STATE" 2>&1); then
    printf 'fm-sessionstart-run: startup could not create the state directory %s: %s\n' \
      "$STATE" "${MKDIR_ERR##*: }" >&2
    stand_down
  fi
fi
fm_primary_scope_matches "$FM_ROOT" "$STATE" || stand_down

session_start_completed() {
  local lock_pid completion_pid
  [ -f "$STATE/.lock" ] && [ ! -L "$STATE/.lock" ] || return 1
  [ -f "$COMPLETION_FILE" ] && [ ! -L "$COMPLETION_FILE" ] || return 1
  fm_session_lock_owned_by_self "$STATE" || return 1
  lock_pid=$(cat "$STATE/.lock" 2>/dev/null) || return 1
  completion_pid=$(cat "$COMPLETION_FILE" 2>/dev/null) || return 1
  fm_session_pid_valid "$lock_pid" || return 1
  [ "$completion_pid" = "$lock_pid" ]
}

# True when this already-completed live session delivered its full digest for
# conversation $1. Both halves matter: the completion proof keeps a stale marker
# from a previous harness process from silencing a genuinely new session, and a
# missing or unreadable marker keeps startup conservative (a redundant digest is
# cheap, a missing one is the bug this transport exists to prevent).
conversation_started() {  # <conversation-id>
  local recorded
  [ -n "$1" ] || return 1
  [ -f "$CONVERSATION_FILE" ] && [ ! -L "$CONVERSATION_FILE" ] || return 1
  recorded=$(cat "$CONVERSATION_FILE" 2>/dev/null) || return 1
  [ "$recorded" = "$1" ]
}

# Record the conversation this live session just served after a full startup.
# Only a session that still proves it owns the completed startup
# records, so a read-only or stood-down run never writes a marker for someone
# else's session.
record_conversation() {
  [ -n "$CONVERSATION_ID" ] || return 0
  session_start_completed || return 0
  printf '%s\n' "$CONVERSATION_ID" > "$CONVERSATION_FILE" 2>/dev/null || true
}

if [ -z "$SOURCE" ] && [ ! -t 0 ]; then
  # Claude and Codex both deliver a JSON SessionStart payload on stdin whose
  # `source` field carries startup|resume|clear|compact. Parsed without jq so a
  # host missing it still gets correct routing rather than silent full runs.
  # A terminal stdin is skipped outright: a hook always pipes its payload, and
  # an operator running this by hand must not be left waiting on a read.
  # Splitting on the quote character finds the FIRST "source" key and its value
  # without depending on greedy-regex luck, and it cannot mistake a string VALUE
  # of "source" for the key, because only a key is followed by a bare colon.
  PAYLOAD=$(cat 2>/dev/null || true)
  # Cursor loads the tracked Claude settings as well as its own registration,
  # so a Cursor-delivered payload here is the duplicate: bin/fm-sessionstart-
  # cursor.sh already owns that session open and calls this wrapper with an
  # explicit --source and no payload. Running twice would take the helm twice
  # and repeat every startup sweep.
  if fm_hook_payload_is_foreign_host "$PAYLOAD"; then
    exit 0
  fi
  SOURCE=$(printf '%s' "$PAYLOAD" | awk '
    BEGIN { RS = "\"" }
    seen == 2 { print; exit }
    seen == 1 && $0 ~ /^[[:space:]]*:[[:space:]]*$/ { seen = 2; next }
    seen == 1 { seen = 0 }
    $0 == "source" { seen = 1 }
  ')
fi

case "$SOURCE" in
  resume|reload|fork)
    exec "$SCRIPT_DIR/fm-sessionstart-nudge.sh"
    ;;
  clear|compact)
    if session_start_completed; then
      "$SCRIPT_DIR/fm-session-start.sh" --reemit --source "$SOURCE" || true
    else
      "$SCRIPT_DIR/fm-session-start.sh" --source "$SOURCE" || true
    fi
    ;;
  *)
    # A mid-conversation SessionStart re-fire on a live session whose full
    # startup already completed has its digest in model context already, so it
    # must stay silent rather than inject a second one.
    if session_start_completed && conversation_started "$CONVERSATION_ID"; then
      exit 0
    fi
    "$SCRIPT_DIR/fm-session-start.sh" --source "$SOURCE" || true
    record_conversation
    ;;
esac
exit 0
