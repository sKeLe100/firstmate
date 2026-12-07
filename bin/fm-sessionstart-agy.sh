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
# on a fresh session start that delivered a digest while this process owns the
# home lock, unless the per-owner ordering record already lists that
# conversation as older than the fence. The Stop guard reads that file to retire
# an older conversation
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
# conversation this owner recorded as active or observed resuming, with a
# resumed/reload/fork id before the fence and each active open after it. While
# a current fence for this owner names another conversation, an id already
# recorded is refused as active again; a recorded id may still take a stale or
# absent fence, which is the migration's first open. A retired conversation is
# never recorded. A fence that predates the record is seeded as an older entry,
# so the next open is the newest and a later re-fire of an older conversation
# cannot reclaim it.
_agy_record_active_conversation_locked() {  # <conversation-id> <lock-owner-pid>
  local id=$1 owner=$2 order_file tmp fence_pid='' fence_conv=''
  order_file="$STATE/.agy-conversation-order.$owner"
  [ -f "$ACTIVE_CONVERSATION_FILE" ] \
    && IFS=' ' read -r fence_pid fence_conv < "$ACTIVE_CONVERSATION_FILE" 2>/dev/null || true
  if [ "$fence_pid" != "$owner" ] || [ -z "$fence_conv" ]; then
    grep -qxF -- "$id" "$order_file" 2>/dev/null \
      || printf '%s\n' "$id" >> "$order_file" 2>/dev/null || return 1
  else
    grep -qxF -- "$fence_conv" "$order_file" 2>/dev/null \
      || printf '%s\n' "$fence_conv" >> "$order_file" 2>/dev/null || return 1
    if grep -qxF -- "$id" "$order_file" 2>/dev/null; then
      [ "$fence_conv" = "$id" ] || return 0
    else
      printf '%s\n' "$id" >> "$order_file" 2>/dev/null || return 1
    fi
  fi
  tmp="$ACTIVE_CONVERSATION_FILE.tmp.$$"
  if printf '%s %s\n' "$owner" "$id" > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$ACTIVE_CONVERSATION_FILE" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  fi
}

# Record a conversation this owner has already seen as older than the fence
# without letting it claim the fence. A resume, reload, or fork is never a new
# conversation, so it belongs before the fence in the record and a later
# compact or re-fire of it is refused by the active writer.
_agy_record_older_conversation_locked() {  # <conversation-id> <lock-owner-pid>
  local id=$1 owner=$2 order_file tmp fence_pid='' fence_conv=''
  order_file="$STATE/.agy-conversation-order.$owner"
  grep -qxF -- "$id" "$order_file" 2>/dev/null && return 0
  [ -f "$ACTIVE_CONVERSATION_FILE" ] \
    && IFS=' ' read -r fence_pid fence_conv < "$ACTIVE_CONVERSATION_FILE" 2>/dev/null || true
  tmp="$order_file.tmp.$$"
  if { printf '%s\n' "$id"; [ ! -f "$order_file" ] || cat "$order_file"; } > "$tmp" 2>/dev/null; then
    if [ "$fence_pid" = "$owner" ] && [ -n "$fence_conv" ] \
       && ! grep -qxF -- "$fence_conv" "$tmp" 2>/dev/null; then
      printf '%s\n' "$fence_conv" >> "$tmp" 2>/dev/null \
        || { rm -f "$tmp" 2>/dev/null; return 1; }
    fi
    mv -f "$tmp" "$order_file" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  else
    rm -f "$tmp" 2>/dev/null
  fi
}

_agy_record_conversation() {  # <active|older> <conversation-id>
  local mode=$1 id=$2 owner lockdir
  case "$id" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  if [ -e "$STATE/.agy-retired-conversation.$id" ]; then
    return 0
  fi
  owner=$(cat "$STATE/.lock" 2>/dev/null || true)
  case "$owner" in ''|*[!A-Za-z0-9._:-]*) return 0 ;; esac
  case "$mode" in active|older) ;; *) return 0 ;; esac
  mkdir -p "$STATE" 2>/dev/null || return 0
  if ! command -v fm_lock_acquire_wait_max >/dev/null 2>&1 && [ -f "$SCRIPT_DIR/fm-wake-lib.sh" ]; then
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
  fi
  if command -v fm_lock_acquire_wait_max >/dev/null 2>&1; then
    lockdir="$STATE/.agy-conversation.lock"
    if fm_lock_acquire_wait_max "$lockdir" 2; then
      if [ "$mode" = active ]; then
        _agy_record_active_conversation_locked "$id" "$owner"
      else
        _agy_record_older_conversation_locked "$id" "$owner"
      fi
      fm_lock_release "$lockdir"
      return 0
    fi
  fi
  if [ "$mode" = active ]; then
    _agy_record_active_conversation_locked "$id" "$owner"
  else
    _agy_record_older_conversation_locked "$id" "$owner"
  fi
}

record_conversation_if_owned() {  # <active|older> <conversation-id>
  local mode=$1 id=$2
  [ -n "$id" ] || return 0
  [ -f "$SCRIPT_DIR/fm-session-lock-lib.sh" ] || return 0
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
  command -v fm_session_lock_owned_by_self >/dev/null 2>&1 || return 0
  fm_session_lock_owned_by_self "$STATE" || return 0
  _agy_record_conversation "$mode" "$id"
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

# A resumed, reloaded, or forked session is not a new conversation, so it never
# claims the fence. Record it as older than the fence as soon as this owner sees
# it, even when its open stays silent, so a later compact or re-fire cannot make
# it look newest.
case "${SOURCE:-startup}" in
  resume|reload|fork) record_conversation_if_owned older "$CONVERSATION_ID" ;;
esac

if [ -z "$DIGEST" ] || ! command -v jq >/dev/null 2>&1; then
  printf '{}\n'
  exit 0
fi

# This open delivered a digest, so record it as the newest conversation unless
# the ordering record already lists it as older than the fence. Record it as
# authoritative only when this process proves it owns the home lock;
# a read-only, foreign, or crewmate session never overwrites it.
case "${SOURCE:-startup}" in
  resume|reload|fork) ;;
  *) record_conversation_if_owned active "$CONVERSATION_ID" ;;
esac

jq -cn --arg msg "$DIGEST" '{injectSteps:[{systemMessage:{systemMessage:$msg}}]}'
exit 0
