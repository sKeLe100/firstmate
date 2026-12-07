#!/usr/bin/env bash
# Antigravity CLI (agy) session-open adapter: the RUN tier transport for agy.
#
# Registered in tracked .agents/hooks.json for Antigravity's SessionStart step.
# It is a thin transport around bin/fm-sessionstart-run.sh, which remains the
# single owner of source routing, eligibility, and the digest itself.
#
# Antigravity injects a hook's `injectSteps[].systemMessage.systemMessage`
# straight into model context before the first turn. In a linked crewmate
# worktree without .fm-secondmate-home, fm-sessionstart-run.sh stands down
# silently and this wrapper prints empty JSON ({}).
#
# agy can fire SessionStart again mid-conversation (for example after a
# Stop-hook park), and re-injecting the full digest would repeat it in an
# already-open context. The payload's `conversationId` is forwarded to
# fm-sessionstart-run.sh, which stays silent for a repeated startup on a live
# session whose completed startup already served that same conversation. A new
# conversation gets the full digest.
#
# The authoritative active conversation for this home is recorded in
# state/.agy-active-conversation as one line, "<lock-owner-pid> <conversation-id>",
# whenever a fresh session start delivers a digest while this process owns the
# home lock. The Stop guard reads that file to retire an older conversation
# after /clear: see bin/fm-turnend-guard-agy.sh, which also treats a record
# whose pid is no longer the state/.lock owner as stale. A malformed or missing
# id never writes, and neither does a conversation the Stop guard already
# retired (state/.agy-retired-conversation.<id>), so a foreign or crewmate
# session cannot claim the home's active conversation and a retired one can
# never take it back through agy's mid-conversation re-fire.
#
# Every path exits 0 and prints valid JSON.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
ACTIVE_CONVERSATION_FILE="$STATE/.agy-active-conversation"

# Write the active conversation atomically as "<lock-owner-pid> <id>": a
# same-directory temp file renamed over the target. Only a well-formed id and
# the pid this session proved it owns the lock with are accepted, so the value
# can also key the Stop guard's per-conversation retirement marker, and the
# guard can tell this record from one left by an exited agy process.
# A per-pid ordering record (state/.agy-conversation-order.<pid>) lists every
# conversation seen for the current lock owner, oldest first. Its optional
# first line `!cold` marks an owner whose record was seeded from a fence that
# predates the record; on that owner only the fence conversation is
# authoritative, because a different conversation cannot be proven newer than
# the pre-existing fence.
_agy_record_active_conversation_locked() {  # <conversation-id> <lock-owner-pid>
  local id=$1 owner=$2 order_file tmp fence_pid='' fence_conv='' order_first=''
  order_file="$STATE/.agy-conversation-order.$owner"
  IFS=' ' read -r fence_pid fence_conv < "$ACTIVE_CONVERSATION_FILE" 2>/dev/null || true
  if [ -f "$order_file" ]; then
    IFS= read -r order_first < "$order_file" 2>/dev/null || true
  fi
  if [ "$fence_pid" != "$owner" ] || [ -z "$fence_conv" ]; then
    printf '%s\n' "$id" > "$order_file" 2>/dev/null || return 1
  elif [ "$fence_conv" = "$id" ]; then
    if [ "$order_first" = '!cold' ]; then
      grep -qxF -- "$fence_conv" "$order_file" 2>/dev/null \
        || printf '%s\n' "$fence_conv" >> "$order_file" 2>/dev/null || return 1
    elif ! grep -qxF -- "$fence_conv" "$order_file" 2>/dev/null; then
      printf '!cold\n%s\n' "$fence_conv" > "$order_file" 2>/dev/null || return 1
    fi
  elif grep -qxF -- "$id" "$order_file" 2>/dev/null; then
    return 0
  elif [ "$order_first" != '!cold' ] && grep -qxF -- "$fence_conv" "$order_file" 2>/dev/null; then
    printf '%s\n' "$id" >> "$order_file" 2>/dev/null || return 1
  else
    if [ "$order_first" = '!cold' ]; then
      grep -qxF -- "$fence_conv" "$order_file" 2>/dev/null \
        || printf '%s\n' "$fence_conv" >> "$order_file" 2>/dev/null || return 1
    else
      printf '!cold\n%s\n' "$fence_conv" > "$order_file" 2>/dev/null || return 1
    fi
    printf '%s\n' "$id" >> "$order_file" 2>/dev/null || return 1
    return 0
  fi
  tmp="$ACTIVE_CONVERSATION_FILE.tmp.$$"
  if printf '%s %s\n' "$owner" "$id" > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$ACTIVE_CONVERSATION_FILE" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  fi
}

record_active_conversation() {  # <conversation-id>
  local id=$1 owner lockdir
  case "$id" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  if [ -e "$STATE/.agy-retired-conversation.$id" ]; then
    return 0
  fi
  owner=$(cat "$STATE/.lock" 2>/dev/null || true)
  case "$owner" in ''|*[!A-Za-z0-9._:-]*) return 0 ;; esac
  mkdir -p "$STATE" 2>/dev/null || return 0
  if ! command -v fm_lock_acquire_wait >/dev/null 2>&1 && [ -f "$SCRIPT_DIR/fm-wake-lib.sh" ]; then
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
  fi
  command -v fm_lock_acquire_wait >/dev/null 2>&1 || return 0
  lockdir="$STATE/.agy-conversation.lock"
  fm_lock_acquire_wait "$lockdir" || return 0
  _agy_record_active_conversation_locked "$id" "$owner"
  fm_lock_release "$lockdir"
}

# Print the first string value for key $2 in the JSON payload $1. Parsed without
# jq so routing and dedupe still happen on a host that lacks it (output then
# falls back to {} below, which is the pre-existing compatibility contract).
json_string_field() {  # <payload> <key>
  printf '%s' "$1" | awk -v key="$2" '
    BEGIN { RS = "\"" }
    seen == 2 { print; exit }
    seen == 1 && $0 ~ /^[[:space:]]*:[[:space:]]*$/ { seen = 2; next }
    seen == 1 { seen = 0 }
    $0 == key { seen = 1 }
  '
}

SOURCE=
CONVERSATION_ID=
while [ $# -gt 0 ]; do
  case "$1" in
    --source)
      SOURCE=${2:-}
      if [ $# -ge 2 ]; then shift 2; else shift; fi
      ;;
    --source=*) SOURCE=${1#--source=}; shift ;;
    *) shift ;;
  esac
done

if [ ! -t 0 ]; then
  PAYLOAD=$(cat 2>/dev/null || true)
  if [ -z "$SOURCE" ]; then
    SOURCE=$(json_string_field "$PAYLOAD" source)
  fi
  CONVERSATION_ID=$(json_string_field "$PAYLOAD" conversationId)
fi

RUN_ARGS=(--source "${SOURCE:-startup}")
[ -z "$CONVERSATION_ID" ] || RUN_ARGS+=(--conversation-id "$CONVERSATION_ID")

DIGEST=$("$SCRIPT_DIR/fm-sessionstart-run.sh" "${RUN_ARGS[@]}" </dev/null 2>/dev/null || true)
if [ -z "$DIGEST" ] || ! command -v jq >/dev/null 2>&1; then
  printf '{}\n'
  exit 0
fi

# This open delivered a digest, so its conversation is the newest one. Record
# it as authoritative only when this process proves it owns the home lock;
# a read-only, foreign, or crewmate session never overwrites it. A resumed or
# forked session is not a new conversation (its open delegates to the nudge
# wrapper), so it never claims the fence.
case "${SOURCE:-startup}" in
  resume|reload|fork) ;;
  *)
    if [ -n "$CONVERSATION_ID" ] && [ -f "$SCRIPT_DIR/fm-session-lock-lib.sh" ]; then
      # shellcheck source=bin/fm-session-lock-lib.sh
      . "$SCRIPT_DIR/fm-session-lock-lib.sh"
      if command -v fm_session_lock_owned_by_self >/dev/null 2>&1 &&
         fm_session_lock_owned_by_self "$STATE"; then
        record_active_conversation "$CONVERSATION_ID"
      fi
    fi
    ;;
esac

jq -cn --arg msg "$DIGEST" '{injectSteps:[{systemMessage:{systemMessage:$msg}}]}'
exit 0
