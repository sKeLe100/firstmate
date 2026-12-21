#!/usr/bin/env bash
# Antigravity (agy) Stop-parked primary supervision hook (.agents/hooks.json).
#
# Antigravity evaluates project-local .agents/hooks.json (Stop event) at the
# end of every agent turn and awaits the hook synchronously. Like Cursor,
# Antigravity does not expose an asynchronous background rewake channel on
# Stop, so this hook parks the turn boundary on a tracked child, modeled on
# bin/fm-turnend-guard-cursor.sh:
#   - bin/fm-watch-arm.sh, or bin/fm-supervision-host.sh park when the home
#     runs the supervision host (fm_supervision_host_enabled ... agy).
#   - The child is polled every FM_AGY_PARK_POLL seconds (default 2) and the
#     park waits on it under the 28800s hooks.json timeout, so an idle cycle
#     spends no model turn. Only when FM_AGY_PARK_TIMEOUT is set to a positive
#     number of seconds, and that total wait across every attempt passes with
#     the child still running, is the child stopped and
#     {"decision":"continue","reason":"[supervision-park] ..."} returned so the
#     next turn boundary parks again.
#   - An actionable close (a signal:/stale:/check:/heartbeat line, or a
#     supervision-host: line in host mode) resets state/.turnend-blocks and
#     returns {"decision":"continue","reason":"<wake>"} on stdout.
#   - A non-actionable close beside a verified healthy watcher, or a host that
#     stood down, ends the turn with {}.
#   - When the park cannot establish supervision after bounded attempts, the
#     shared bin/fm-turnend-guard.sh --agy owns the bounded repair nag.
#
# Guard rails before parking:
#   - Stand down in crewmate/scout linked worktrees (fm_primary_scope_matches).
#   - Pass through non-normal terminationReason values (anything non-empty
#     other than NO_TOOL_CALL) with {} without parking.
#   - Verify session-lock ownership via bin/fm-session-lock-lib.sh so a
#     read-only or foreign session never steals supervision.
#   - Whether or not a task needs supervision, hold a `session start: PLAN`
#     turn open when its transcript shows no `ask_question` call since that
#     prompt yet, so the session-plan questions card is not skipped and the
#     turn does not park silently. The startup phase can take several
#     turn-ends (waiting for the digest or resource snapshot), so the guard is
#     bounded by a fixed 1800-second startup window since the prompt plus a
#     per-prompt block ceiling, not by a two-block budget that interim turns
#     would spend before the recap. Away mode, a later normal prompt, an
#     ask_question call, an expired window, or the block ceiling all fall
#     through to ordinary parking.
#   - At executionNum == the loop ceiling (default 180, overridable via
#     FM_AGY_TURNEND_LOOP_CEILING) with supervision still needed, return one
#     loud ceiling notice; past the ceiling, pass through with {}.
#   - Retire a conversation that is no longer the home's authoritative active
#     one. state/.agy-active-conversation records the lock-owner pid and the
#     conversation id of the newest open; a Stop from another conversation is
#     retired so it never parks, claims state/.agy-park-owner, or drains wakes,
#     and a fence whose pid no longer matches the state/.lock owner is stale
#     and ignored. The same comparison runs while a park is waiting and again
#     when its child exits, with the same marker and one-time notice, so a
#     /clear during a park retires that conversation identically.
#   - Record a unique claim in state/.agy-park-owner before parking and yield
#     cleanly with {} if a newer Stop hook superseded this park while waiting.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
GRACE=${FM_GUARD_GRACE:-300}
WATCH="$SCRIPT_DIR/fm-watch.sh"
ARM_ATTEMPTS=2

POLL=${FM_AGY_PARK_POLL:-2}
PARK_TIMEOUT=${FM_AGY_PARK_TIMEOUT:-0}
LOOP_CEILING=${FM_AGY_TURNEND_LOOP_CEILING:-180}
case "$POLL" in ''|*[!0-9]*|0) POLL=2 ;; esac
case "$PARK_TIMEOUT" in ''|*[!0-9]*) PARK_TIMEOUT=0 ;; esac
case "$LOOP_CEILING" in ''|*[!0-9]*|0) LOOP_CEILING=180 ;; esac

allow_stop() {
  printf '{}\n'
  exit 0
}

continue_turn() {  # <reason>
  jq -cn --arg r "$1" '{decision:"continue",reason:$r}'
  exit 0
}

# Bound for the session-start ask_question guard below. The window covers a
# slow startup (the real incident spent four turn-ends waiting on the digest and
# snapshot) while the block ceiling stops a pathological tight loop.
SESSION_ASK_MAX_BLOCKS=20
SESSION_ASK_WINDOW=1800

# Resolve the agy transcript from the Stop payload's transcriptPath.
agy_session_transcript() {  # <payload>
  local tpath
  tpath=$(printf '%s' "$1" | jq -r '.transcriptPath // empty' 2>/dev/null || true)
  [ -n "$tpath" ] && [ -f "$tpath" ] || return 1
  printf '%s' "$tpath"
}

# Epoch seconds for an ISO-8601 transcript timestamp, on GNU date and on
# BSD/macOS date. The offset-bearing form is tried with its colon removed
# ("+00:00" -> "+0000") because BSD %z rejects a colon. An unparseable value
# returns 1 so the caller keeps its window open.
agy_session_ask_epoch_of() {  # <iso-8601>
  local raw=$1 stamp epoch
  stamp=$(printf '%s\n' "$raw" | sed -E 's/\.[0-9]+([+-][0-9]{2}:[0-9]{2}|Z)$/\1/; s/Z$/+0000/; s/([+-][0-9]{2}):([0-9]{2})$/\1\2/' 2>/dev/null) || return 1
  epoch=$(date -u -d "$stamp" +%s 2>/dev/null) && [ -n "$epoch" ] && { printf '%s\n' "$epoch"; return 0; }
  epoch=$(date -j -u -f '%Y-%m-%dT%H:%M:%S%z' "$stamp" +%s 2>/dev/null) && [ -n "$epoch" ] && { printf '%s\n' "$epoch"; return 0; }
  return 1
}

# Classify the latest explicit user prompt in an agy transcript, printing
# "<state> <prompt-key> <prompt-created-at>":
#   plan  - it is a `session start: PLAN ...` prompt with no ask_question call
#           since it, so the session-plan questions card was skipped.
#   asked - a `session start: PLAN ...` prompt that has an ask_question call
#           after it, so ordinary parking is safe.
#   other - the latest prompt is a normal turn, or the transcript is unreadable.
#   none  - there is no explicit prompt to classify.
# The key is the transcript row of that prompt, so each new prompt gets its own
# block budget; the created_at drives the startup window.
agy_session_start_ask_state() {  # <transcript>
  jq -R -s -r '
    (split("\n") | map(fromjson? // empty)) as $rows
    | ([$rows | to_entries[] | select(.value.type == "USER_INPUT" and ((.value.source // "") == "USER_EXPLICIT")) | .key] | last) as $i
    | if $i == null then "none 0 "
      else
        ($rows[$i].content // "") as $c
        | ($rows[$i].created_at // "") as $ts
        | if ($c | test("^\\s*(<USER_REQUEST>\\s*)?session start: PLAN")) then
            if ([ $rows[($i + 1):][]? | (.tool_calls // [])[]? | select((.name // "") == "ask_question") ] | length) > 0
            then "asked \($i) \($ts)" else "plan \($i) \($ts)" end
          else "other \($i) \($ts)" end
      end
  ' "$1" 2>/dev/null || printf 'none 0 '
}

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"

PAYLOAD=$(cat 2>/dev/null || true)
[ -n "$PAYLOAD" ] || allow_stop
command -v jq >/dev/null 2>&1 || allow_stop

fm_primary_scope_matches "$FM_ROOT" "$STATE" || allow_stop

TERM_REASON=$(printf '%s' "$PAYLOAD" | jq -r '.terminationReason // empty' 2>/dev/null || true)
if [ -n "$TERM_REASON" ] && [ "$TERM_REASON" != "NO_TOOL_CALL" ]; then
  allow_stop
fi

EXEC_NUM=$(printf '%s' "$PAYLOAD" | jq -r 'if (.executionNum | type) == "number" then (.executionNum | floor | tostring) else "" end' 2>/dev/null || true)

CONV_ID=$(printf '%s' "$PAYLOAD" | jq -r '.conversationId // empty' 2>/dev/null || true)
case "$CONV_ID" in
  ''|*[!A-Za-z0-9._-]*) CONV_ID= ;;
esac

if ! fm_session_lock_owned_by_self "$STATE"; then
  LOCK_PID=$(cat "$STATE/.lock" 2>/dev/null || true)
  fm_session_pid_valid "$LOCK_PID" || allow_stop
  fm_harness_pid_alive "$LOCK_PID" && allow_stop
  "$SCRIPT_DIR/fm-lock.sh" >/dev/null 2>&1 || allow_stop
  fm_session_lock_owned_by_self "$STATE" || allow_stop
fi

# Active-conversation fence: /clear makes a new conversation but the old one
# stays alive in the same agy process, sharing this home lock. A Stop from a
# conversation that is no longer the home's authoritative active one is
# retired: it must never park, claim state/.agy-park-owner, or drain wakes.
# The record is "<lock-owner-pid> <conversation-id>", so a fence written by an
# agy process that no longer holds state/.lock is stale and never retires the
# live conversation that reclaimed the lock.
ACTIVE_CONV_FILE="$STATE/.agy-active-conversation"

# Print the conversation id the fence names when the home's current lock owner
# wrote it, or return 1 when the fence is absent, malformed, or stale.
active_conversation_id() {
  local fence_pid='' fence_conv='' lock_pid
  [ -f "$ACTIVE_CONV_FILE" ] && [ ! -L "$ACTIVE_CONV_FILE" ] || return 1
  IFS=' ' read -r fence_pid fence_conv < "$ACTIVE_CONV_FILE" 2>/dev/null || true
  case "$fence_pid" in ''|*[!A-Za-z0-9._:-]*) return 1 ;; esac
  case "$fence_conv" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  lock_pid=$(cat "$STATE/.lock" 2>/dev/null || true)
  [ "$fence_pid" = "$lock_pid" ] || return 1
  printf '%s' "$fence_conv"
}

# Give a conversation the fence no longer names one retirement notice
# (reaching Remote Control) plus its state/.agy-retired-conversation.<id>
# marker, then allow every later turn here to stop so the stranded
# conversation cannot keep acting. Once the marker exists the conversation can
# never be recorded as active again, so this is the one retirement path for
# both a Stop and a park that /clear retires.
retire_superseded_conversation() {
  local active marker
  [ -n "$CONV_ID" ] || return 0
  active=$(active_conversation_id) || return 0
  [ "$CONV_ID" != "$active" ] || return 0
  marker="$STATE/.agy-retired-conversation.$CONV_ID"
  if [ -e "$marker" ]; then
    allow_stop
  fi
  mkdir -p "$STATE" 2>/dev/null || allow_stop
  if printf '%s\n' "$(date +%s)" > "$marker" 2>/dev/null; then
    continue_turn "FIRSTMATE CONVERSATION RETIRED - this Antigravity conversation ($CONV_ID) is no longer the active one; /clear created newer conversation $active. On Remote Control, switch to the newest conversation now. From this retired conversation do NOT drain wakes, spawn, steer, merge, or acknowledge anything. This is the only retirement notice for this conversation; every later turn here is allowed to stop without supervision."
  fi
  allow_stop
}

retire_superseded_conversation

# Away mode owns the watcher and its own triage; never park and never wake.
[ -e "$STATE/.afk" ] && allow_stop

# The ceiling bounds hook-driven turns. Reaching it while supervision is still
# needed is told once, loudly, instead of supervision going quiet unannounced.
if [ -n "$EXEC_NUM" ] && [ "$EXEC_NUM" -ge "$LOOP_CEILING" ]; then
  [ "$EXEC_NUM" -eq "$LOOP_CEILING" ] || allow_stop
  fm_supervision_needed "$STATE" "$GRACE" || allow_stop
  continue_turn "FIRSTMATE SUPERVISION FOLLOW-UP CEILING REACHED - this session has taken $EXEC_NUM consecutive hook-driven turns, so automatic wake delivery stops here to bound the loop. Queued wakes stay durable: run bin/fm-wake-drain.sh, handle them, and run its exact WAKE_ACK_REQUIRED command. Supervision resumes automatically at the next turn end after the captain's next message."
fi

# Session-start ask_question guard: agy can end the `session start: PLAN`
# recap turn with NO_TOOL_CALL before it calls ask_question, so the
# session-plan questions card never opens and the turn parks silently. The
# startup phase can take several interim turn-ends while the digest or
# resource snapshot finishes, so keep the turn alive across the whole bounded
# startup window instead of spending a two-block budget on the interims and
# letting the recap park. An ask_question call since the prompt, a later normal
# prompt, away mode, an expired window, or the per-prompt block ceiling all
# fall through to the ordinary park.
if ASK_TRANSCRIPT=$(agy_session_transcript "$PAYLOAD"); then
  ASK_STATE=none
  ASK_PROMPT_KEY=0
  ASK_PROMPT_TS=
  IFS=' ' read -r ASK_STATE ASK_PROMPT_KEY ASK_PROMPT_TS <<< "$(agy_session_start_ask_state "$ASK_TRANSCRIPT")" || true
  ASK_WINDOW_OK=1
  if [ -n "$ASK_PROMPT_TS" ]; then
    if ASK_PROMPT_EPOCH=$(agy_session_ask_epoch_of "$ASK_PROMPT_TS"); then
      [ $(( $(date +%s) - ASK_PROMPT_EPOCH )) -le "$SESSION_ASK_WINDOW" ] || ASK_WINDOW_OK=0
    fi
  fi
  if [ "$ASK_STATE" = plan ] && [ "$ASK_WINDOW_OK" -eq 1 ]; then
    ASK_SID=$(printf '%s' "$PAYLOAD" | jq -r '.conversationId // empty' 2>/dev/null || true)
    case "$ASK_SID" in
      ''|*[!A-Za-z0-9._-]*) ASK_SID= ;;
    esac
    if [ -n "$ASK_SID" ]; then
      ASK_BLOCK_FILE="$STATE/.agy-session-start-ask.blocks"
      ASK_BLOCKS=0
      if [ -f "$ASK_BLOCK_FILE" ]; then
        ASK_BLOCK_SID=$(sed -n '1p' "$ASK_BLOCK_FILE" 2>/dev/null || true)
        ASK_BLOCK_KEY=$(sed -n '2p' "$ASK_BLOCK_FILE" 2>/dev/null || true)
        ASK_BLOCKS=$(sed -n '3p' "$ASK_BLOCK_FILE" 2>/dev/null || true)
        if [ "$ASK_BLOCK_SID" != "$ASK_SID" ] || [ "$ASK_BLOCK_KEY" != "$ASK_PROMPT_KEY" ]; then
          ASK_BLOCKS=0
        fi
      fi
      case "$ASK_BLOCKS" in ''|*[!0-9]*) ASK_BLOCKS=0 ;; esac
      if [ "$ASK_BLOCKS" -lt "$SESSION_ASK_MAX_BLOCKS" ] &&
         printf '%s\n%s\n%s\n' "$ASK_SID" "$ASK_PROMPT_KEY" $((ASK_BLOCKS + 1)) > "$ASK_BLOCK_FILE" 2>/dev/null; then
        continue_turn "firstmate session-plan guard - the latest prompt is a \`session start: PLAN\` turn, but it ended with no \`ask_question\` tool call yet, so the session-plan questions card has not opened. Do not park silently or end the session here. If the session-start digest, resource snapshot, or carryover reads are still running, wait for them to finish first; once they are complete, call the \`ask_question\` tool with the session-plan questions (max 8 boxes, recommended option first, plain names) instead of ending the turn again. This guard is bounded to the startup window before ordinary parking resumes."
      fi
    fi
  fi
fi

if ! fm_supervision_needed "$STATE" "$GRACE"; then
  rm -f "$STATE/.turnend-blocks" 2>/dev/null || true
  allow_stop
fi

mkdir -p "$STATE" 2>/dev/null || true
PARK_OWNER_FILE="$STATE/.agy-park-owner"
PARK_OWNER="$$:$(date +%s):${RANDOM:-0}"
printf '%s\n' "$PARK_OWNER" > "$PARK_OWNER_FILE"

park_still_ours() {
  [ "$(cat "$PARK_OWNER_FILE" 2>/dev/null || true)" = "$PARK_OWNER" ]
}

ARM_OUT=
ARM_PID=
ACTIONABLE=0
HEALTHY=0
HOST_MODE=0
ACTIONABLE_RE='^(signal:|stale:|check:|heartbeat($|:))'
if fm_supervision_host_enabled "$CONFIG" agy; then
  HOST_MODE=1
  ACTIONABLE_RE='^(signal:|stale:|check:|heartbeat($|:)|supervision-host:)'
fi

# Never leave a park child or its capture file behind, on any exit path.
trap '[ -n "$ARM_PID" ] && kill "$ARM_PID" 2>/dev/null; [ -n "$ARM_OUT" ] && rm -f "$ARM_OUT" 2>/dev/null; :' EXIT

waited=0
attempt=0
while [ "$attempt" -lt "$ARM_ATTEMPTS" ]; do
  [ "$PARK_TIMEOUT" -eq 0 ] || [ "$waited" -lt "$PARK_TIMEOUT" ] || break
  attempt=$((attempt + 1))
  ARM_OUT=$(mktemp "$STATE/.agy-park-output.XXXXXX") || { ARM_OUT=; break; }
  if [ "$HOST_MODE" -eq 1 ]; then
    FM_SUPERVISION_HOST_PRIMARY=agy "$SCRIPT_DIR/fm-supervision-host.sh" park >"$ARM_OUT" 2>&1 &
  else
    "$SCRIPT_DIR/fm-watch-arm.sh" >"$ARM_OUT" 2>&1 &
  fi
  ARM_PID=$!
  while kill -0 "$ARM_PID" 2>/dev/null; do
    # Stand down when a newer Stop claimed the baton, the session lock moved,
    # or away mode started and its daemon now owns the watcher; a conversation
    # /clear retired is retired here exactly as at a Stop.
    retire_superseded_conversation
    if ! park_still_ours || ! fm_session_lock_owned_by_self "$STATE" || [ -e "$STATE/.afk" ]; then
      allow_stop
    fi
    if [ "$PARK_TIMEOUT" -gt 0 ] && [ "$waited" -ge "$PARK_TIMEOUT" ]; then
      kill "$ARM_PID" 2>/dev/null
      ARM_PID=
      continue_turn "[supervision-park] No actionable wake arrived within ${PARK_TIMEOUT}s while supervision is still needed. End your turn briefly so the Antigravity Stop hook can re-park on the next turn boundary."
    fi
    sleep "$POLL"
    waited=$((waited + POLL))
  done
  HOST_RC=0
  wait "$ARM_PID" 2>/dev/null || HOST_RC=$?
  ARM_PID=

  park_still_ours || allow_stop
  retire_superseded_conversation
  [ -e "$STATE/.afk" ] && allow_stop

  if grep -Eq "$ACTIONABLE_RE" "$ARM_OUT" 2>/dev/null; then
    ACTIONABLE=1
    break
  fi

  if [ "$HOST_MODE" -eq 1 ]; then
    # The host stood down because this session no longer owns supervision.
    grep -q '^supervision-host stood down:' "$ARM_OUT" 2>/dev/null && allow_stop
    # A host that died without a close is retried so the next host can stop
    # what it left and own a fresh cycle.
    if [ "$HOST_RC" -gt 128 ] || [ ! -s "$ARM_OUT" ]; then
      rm -f "$ARM_OUT" 2>/dev/null
      ARM_OUT=
      continue
    fi
  fi

  # A non-actionable close is benign when another verified watcher already owns
  # this home and is still beating inside the shared grace window.
  if fm_watcher_healthy "$STATE" "$WATCH" "$GRACE" "$FM_HOME"; then
    HEALTHY=1
    break
  fi
  [ "$attempt" -lt "$ARM_ATTEMPTS" ] || break
  rm -f "$ARM_OUT" 2>/dev/null
  ARM_OUT=
done

# The need may have vanished while parked: nothing left to supervise.
if ! fm_supervision_needed "$STATE" "$GRACE"; then
  rm -f "$STATE/.turnend-blocks" 2>/dev/null || true
  allow_stop
fi

if [ "$ACTIONABLE" -eq 1 ]; then
  if fm_wake_hold_active "$STATE"; then
    : > "$STATE/.wake-held" 2>/dev/null || true
    while fm_wake_hold_active "$STATE"; do
      park_still_ours || allow_stop
      fm_session_lock_owned_by_self "$STATE" || allow_stop
      [ -e "$STATE/.afk" ] && allow_stop
      sleep "$POLL"
    done
    rm -f "$STATE/.wake-held" 2>/dev/null || true
    if ! fm_supervision_needed "$STATE" "$GRACE"; then
      rm -f "$STATE/.turnend-blocks" 2>/dev/null || true
      allow_stop
    fi
  fi
  if [ "$HOST_MODE" -eq 1 ]; then
    WAKE=$(awk '/^supervision-host:/ { print; next } /^(signal:|stale:|check:|heartbeat)/ && shown++ < 8' "$ARM_OUT" 2>/dev/null)
  else
    WAKE=$(grep -E '^(signal:|stale:|check:|heartbeat)' "$ARM_OUT" 2>/dev/null | head -8)
  fi
  rm -f "$STATE/.turnend-blocks" 2>/dev/null || true
  continue_turn "firstmate watcher wake - one supervision event needs a handling turn now.
$WAKE

Run bin/fm-wake-drain.sh first, handle the wake, then run its exact WAKE_ACK_REQUIRED --ack-through command. Until that post-handling acknowledgement, interruption leaves the wake durable for idempotent re-handling. This Stop hook owns watcher continuity: when the handling turn ends, the next needed cycle parks automatically - do NOT run bin/fm-watch-arm.sh after an ordinary wake."
fi

if [ "$HEALTHY" -eq 1 ]; then
  rm -f "$STATE/.turnend-blocks" 2>/dev/null || true
  allow_stop
fi

# The park could not establish supervision: the shared guard owns the bounded
# repair nag and its {} fail-open.
printf '%s' "$PAYLOAD" | "$SCRIPT_DIR/fm-turnend-guard.sh" --agy
exit 0
