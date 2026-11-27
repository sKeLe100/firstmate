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
# WALL-CLOCK CAP: the whole run is executed as one bounded child
# (FM_SESSIONSTART_TIMEOUT, default 150s, above the digest's own 120s bound and
# below the 180s registered Claude hook timeout). The digest bounds itself, but
# this entry point also reads the hook payload from stdin and delegates to the
# nudge wrapper, and an open stdin pipe makes that read block with no bound.
# When the cap fires, the parent prints one short line naming the step that was
# still running and exits 0, so a wedged startup reports itself instead of
# freezing the session.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
COMPLETION_FILE="$STATE/.session-start-complete"
CONVERSATION_FILE="$STATE/.session-start-conversation"

# --- overall wall-clock cap ---------------------------------------------------
# The digest bounds itself (FM_SESSION_START_TIMEOUT), but this entry point also
# reads the hook payload from stdin and can delegate to the nudge wrapper, and
# neither of those was bounded: a hook whose stdin never closes left `cat`
# blocked in read() forever, which is exactly a sleeping startup child. The
# harness's own hook timeout is not a bound this script can count on, so the
# whole run is executed as one bounded child here. When the cap fires, only the
# step breadcrumb survived, so the parent names it and exits 0 - never a
# refusal to open the session. The default sits above the digest's own 120s
# bound so a slow digest reports its detailed truncation banner first, and
# below the 180s Claude hook timeout so this cap wins when the wrapper itself
# wedges. Override with FM_SESSIONSTART_TIMEOUT.
step() {  # <step-name>: breadcrumb for the timeout line
  [ -n "${FM_SESSIONSTART_STEP_FILE:-}" ] || return 0
  printf '%s\n' "$1" > "$FM_SESSIONSTART_STEP_FILE" 2>/dev/null || true
}

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

if [ -z "${FM_SESSIONSTART_STEP_FILE:-}" ]; then
  SESSIONSTART_CAP=${FM_SESSIONSTART_TIMEOUT:-150}
  case "$SESSIONSTART_CAP" in ''|*[!0-9]*) SESSIONSTART_CAP=150 ;; esac
  [ "$SESSIONSTART_CAP" -gt 0 ] 2>/dev/null || SESSIONSTART_CAP=150
  SESSIONSTART_STEP_FILE=$(mktemp "${TMPDIR:-/tmp}/fm-sessionstart-step.XXXXXX" 2>/dev/null) || SESSIONSTART_STEP_FILE=
  if [ -z "$SESSIONSTART_STEP_FILE" ]; then
    # Without a breadcrumb the cap still holds; only its precision is lost.
    SESSIONSTART_STEP_FILE=/dev/null
  fi
  fm_run_timed "$SESSIONSTART_CAP" env FM_SESSIONSTART_STEP_FILE="$SESSIONSTART_STEP_FILE" \
    "$SCRIPT_DIR/fm-sessionstart-run.sh" "$@"
  SESSIONSTART_RC=$?
  if fm_timed_out "$SESSIONSTART_RC"; then
    SESSIONSTART_LAST_STEP=$(cat "$SESSIONSTART_STEP_FILE" 2>/dev/null) || SESSIONSTART_LAST_STEP=
    case "$SESSIONSTART_LAST_STEP" in
      eligibility) SESSIONSTART_STEP_TEXT='checking session eligibility' ;;
      input) SESSIONSTART_STEP_TEXT='reading the session-open payload' ;;
      routing) SESSIONSTART_STEP_TEXT='routing the session-open source' ;;
      digest) SESSIONSTART_STEP_TEXT='running the startup digest' ;;
      reemit) SESSIONSTART_STEP_TEXT='running the post-clear digest' ;;
      nudge) SESSIONSTART_STEP_TEXT='delegating to the nudge wrapper' ;;
      *) SESSIONSTART_STEP_TEXT='an unnamed startup step' ;;
    esac
    printf 'STARTUP CAPPED - the session-open hook hit its %ss wall-clock cap while %s; the session opened anyway. Rerun bin/fm-session-start.sh to finish taking the helm.\n' \
      "$SESSIONSTART_CAP" "$SESSIONSTART_STEP_TEXT"
  fi
  [ "$SESSIONSTART_STEP_FILE" = /dev/null ] \
    || rm -f "$SESSIONSTART_STEP_FILE" 2>/dev/null || true
  # Preserve Pi's intentional silent stand-down; every other path, including
  # the cap and an unexpected child death, still exits 0 so a session open is
  # never refused.
  [ "$SESSIONSTART_RC" -eq 3 ] && exit 3
  exit 0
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
step eligibility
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
  step input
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
    step nudge
    exec "$SCRIPT_DIR/fm-sessionstart-nudge.sh"
    ;;
  clear|compact)
    step routing
    if session_start_completed; then
      step reemit
      "$SCRIPT_DIR/fm-session-start.sh" --reemit --source "$SOURCE" || true
    else
      step digest
      "$SCRIPT_DIR/fm-session-start.sh" --source "$SOURCE" || true
    fi
    ;;
  *)
    step routing
    # A mid-conversation SessionStart re-fire on a live session whose full
    # startup already completed has its digest in model context already, so it
    # must stay silent rather than inject a second one.
    if session_start_completed && conversation_started "$CONVERSATION_ID"; then
      exit 0
    fi
    step digest
    "$SCRIPT_DIR/fm-session-start.sh" --source "$SOURCE" || true
    record_conversation
    ;;
esac
exit 0
