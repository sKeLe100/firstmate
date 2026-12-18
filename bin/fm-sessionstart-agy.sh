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
# on a fresh session start in a primary-scope home that is not a no-mistakes
# gate agent, while this process owns the home lock, unless the per-owner
# ordering record already lists that conversation as older than the fence, or
# the per-owner arrival record shows a later open of the same owner. Every fresh
# open records its arrival at hook entry, before the digest, under the lock owner
# or, before this process owns state/.lock, under its future lock anchor pid, so
# whichever overlapping digest finishes first, only the newest arrival can take
# the fence. The Stop
# guard reads that file to retire an older conversation after /clear: see
# bin/fm-turnend-guard-agy.sh, which also treats a record whose pid is no longer
# the state/.lock owner as stale. A malformed or missing id never writes, and
# neither does a conversation the Stop guard already retired
# (state/.agy-retired-conversation.<id>), so a foreign or crewmate session
# cannot claim the home's active conversation and a retired one can never take
# it back through agy's mid-conversation re-fire.
#
# Every path exits 0 and prints valid JSON.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
ACTIVE_CONVERSATION_FILE="$STATE/.agy-active-conversation"

# Write the active conversation atomically as "<lock-owner-pid> <id>": a
# same-directory temp file renamed over the target. The gate in
# record_conversation_if_owned has already accepted only a well-formed id and
# the lock owner pid this session proved it owns, so the value can also key the
# Stop guard's per-conversation retirement marker, and the guard can tell this
# record from one left by an exited agy process.
# A per-pid ordering record (state/.agy-conversation-order.<pid>) lists every
# conversation this owner recorded as active or observed resuming. While a
# current fence for this owner names another conversation, an id already
# recorded is refused as active again; a recorded id may still take a stale or
# absent fence, which is the migration's first open. A retired conversation is
# never recorded. A fence that predates the record is seeded as an older entry,
# so the first open after the record appears is the newest; an id the record has
# never seen takes a current fence, so a conversation that predates the record
# can still take it until it appears in the record or is retired.
# A per-pid arrival record (state/.agy-conversation-arrival.<pid>) lists, in hook
# entry order, every fresh open this owner had not seen before; an open with a
# later arrival after it is refused and recorded as older.
_agy_prune_stale_order_files() {  # <owner-key>
  local owner_key=$1 f
  for f in "$STATE"/.agy-conversation-order.* "$STATE"/.agy-conversation-arrival.*; do
    [ -e "$f" ] || continue
    case "$f" in
      "$STATE/.agy-conversation-order.$owner_key"|"$STATE/.agy-conversation-arrival.$owner_key") continue ;;
    esac
    rm -f "$f" 2>/dev/null || true
  done
}

# True when arrival record $2 lists conversation $1 followed by a later arrival.
_agy_arrived_after() {  # <conversation-id> <arrival-file>
  [ -f "$2" ] || return 1
  awk -v id="$1" 'seen && $0 != "" { later = 1; exit } $0 == id { seen = 1 } END { exit !later }' "$2" 2>/dev/null
}

# Record a fresh open's arrival before its digest. An id this owner has already
# seen (arrived, active, or resumed) is not a new arrival, so a re-fire or
# compact of an older conversation never looks newest.
_agy_record_arrival_conversation_locked() {  # <conversation-id> <lock-owner-pid>
  local id=$1 owner_key arrival_file order_file
  owner_key=${2//:/_}
  arrival_file="$STATE/.agy-conversation-arrival.$owner_key"
  order_file="$STATE/.agy-conversation-order.$owner_key"
  grep -qxF -- "$id" "$arrival_file" 2>/dev/null && return 0
  grep -qxF -- "$id" "$order_file" 2>/dev/null && return 0
  { printf '%s\n' "$id" >> "$arrival_file"; } 2>/dev/null || return 1
}

_agy_record_active_conversation_locked() {  # <conversation-id> <lock-owner-pid>
  local id=$1 owner=$2 owner_key order_file tmp fence_pid='' fence_conv='' owned_fence=0
  owner_key=${owner//:/_}
  order_file="$STATE/.agy-conversation-order.$owner_key"
  if [ -f "$ACTIVE_CONVERSATION_FILE" ]; then
    { IFS=' ' read -r fence_pid fence_conv < "$ACTIVE_CONVERSATION_FILE"; } 2>/dev/null || true
  fi
  tmp="$ACTIVE_CONVERSATION_FILE.tmp.$$"
  if [ "$fence_pid" = "$owner" ] && [ -n "$fence_conv" ]; then
    owned_fence=1
    grep -qxF -- "$fence_conv" "$order_file" 2>/dev/null \
      || { printf '%s\n' "$fence_conv" >> "$order_file"; } 2>/dev/null || return 1
    if [ "$fence_conv" = "$id" ]; then
      return 0
    fi
  fi
  # A later open of this owner arrived while this open's digest ran, so this
  # open is older whichever digest finishes first, even before that later open
  # has claimed the fence.
  if _agy_arrived_after "$id" "$STATE/.agy-conversation-arrival.$owner_key"; then
    grep -qxF -- "$id" "$order_file" 2>/dev/null \
      || { printf '%s\n' "$id" >> "$order_file"; } 2>/dev/null || true
    return 0
  fi
  if [ "$owned_fence" = 1 ]; then
    if grep -qxF -- "$id" "$order_file" 2>/dev/null; then
      return 0
    fi
  else
    _agy_prune_stale_order_files "$owner_key"
  fi
  { printf '%s %s\n' "$owner" "$id" > "$tmp"; } 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  mv -f "$tmp" "$ACTIVE_CONVERSATION_FILE" 2>/dev/null \
    || { rm -f "$tmp" 2>/dev/null; return 1; }
  grep -qxF -- "$id" "$order_file" 2>/dev/null \
    || { printf '%s\n' "$id" >> "$order_file"; } 2>/dev/null
}

# Record a conversation this owner has already seen as older than the fence
# without letting it claim the fence. A resume, reload, or fork is never a new
# conversation, so recording it ensures a later compact or re-fire is refused
# by the active writer once another conversation owns the fence.
_agy_record_older_conversation_locked() {  # <conversation-id> <lock-owner-pid>
  local id=$1 owner=$2 owner_key order_file fence_pid='' fence_conv=''
  owner_key=${owner//:/_}
  order_file="$STATE/.agy-conversation-order.$owner_key"
  grep -qxF -- "$id" "$order_file" 2>/dev/null && return 0
  if [ -f "$ACTIVE_CONVERSATION_FILE" ]; then
    { IFS=' ' read -r fence_pid fence_conv < "$ACTIVE_CONVERSATION_FILE"; } 2>/dev/null || true
  fi
  { printf '%s\n' "$id" >> "$order_file"; } 2>/dev/null || return 1
  if [ "$fence_pid" = "$owner" ] && [ -n "$fence_conv" ] \
     && ! grep -qxF -- "$fence_conv" "$order_file" 2>/dev/null; then
    { printf '%s\n' "$fence_conv" >> "$order_file"; } 2>/dev/null || true
  fi
}

_agy_record_conversation_locked() {  # <active|older|arrival> <conversation-id> <owner>
  case "$1" in
    active) _agy_record_active_conversation_locked "$2" "$3" ;;
    older) _agy_record_older_conversation_locked "$2" "$3" ;;
    arrival) _agy_record_arrival_conversation_locked "$2" "$3" ;;
  esac
}

_agy_record_conversation() {  # <active|older|arrival> <conversation-id> [<owner>]
  local mode=$1 id=$2 owner=${3:-} lockdir
  case "$id" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  if [ -e "$STATE/.agy-retired-conversation.$id" ]; then
    return 0
  fi
  if [ -z "$owner" ]; then
    owner=$(cat "$STATE/.lock" 2>/dev/null || true)
  fi
  case "$owner" in ''|*[!A-Za-z0-9._:-]*) return 0 ;; esac
  case "$mode" in active|older|arrival) ;; *) return 0 ;; esac
  mkdir -p "$STATE" 2>/dev/null || return 0
  if ! command -v fm_lock_acquire_wait_max >/dev/null 2>&1 && [ -f "$SCRIPT_DIR/fm-wake-lib.sh" ]; then
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
  fi
  if command -v fm_lock_acquire_wait_max >/dev/null 2>&1; then
    lockdir="$STATE/.agy-conversation.lock"
    if fm_lock_acquire_wait_max "$lockdir" 2; then
      _agy_record_conversation_locked "$mode" "$id" "$owner"
      fm_lock_release "$lockdir"
      return 0
    fi
  fi
  _agy_record_conversation_locked "$mode" "$id" "$owner"
}

record_conversation_if_owned() {  # <active|older|arrival> <conversation-id>
  local mode=$1 id=$2 anchor=''
  [ -n "$id" ] || return 0
  [ -f "$SCRIPT_DIR/fm-session-lock-lib.sh" ] || return 0
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
  command -v fm_session_lock_owned_by_self >/dev/null 2>&1 || return 0
  # The same two eligibility owners fm-sessionstart-run.sh applies before it
  # serves this home. A gate agent or a worktree outside primary scope can have
  # the lock owner anywhere in its ancestry, so ownership alone would let its
  # conversation claim the fence for a home the open itself stands down for.
  if ! command -v fm_is_gate_agent >/dev/null 2>&1 && [ -f "$SCRIPT_DIR/fm-gate-refuse-lib.sh" ]; then
    # shellcheck source=bin/fm-gate-refuse-lib.sh
    . "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
  fi
  if ! command -v fm_primary_scope_matches >/dev/null 2>&1 && [ -f "$SCRIPT_DIR/fm-primary-scope-lib.sh" ]; then
    # shellcheck source=bin/fm-primary-scope-lib.sh
    . "$SCRIPT_DIR/fm-primary-scope-lib.sh"
  fi
  command -v fm_is_gate_agent >/dev/null 2>&1 && fm_is_gate_agent "$FM_ROOT" && return 0
  command -v fm_primary_scope_matches >/dev/null 2>&1 \
    && fm_primary_scope_matches "$FM_ROOT" "$STATE" || return 0
  if fm_session_lock_owned_by_self "$STATE"; then
    _agy_record_conversation "$mode" "$id"
    return 0
  fi
  # Before this process owns state/.lock (its first open, or the first after a
  # stale lock), record a fresh open's arrival or a resumed id under this
  # process's future lock anchor pid, the pid bin/fm-lock.sh will record. A
  # resume/reload/fork never takes the lock in fm-sessionstart-run.sh, so this
  # keeps a later /clear from being reclaimed by a re-fire of the resumed
  # conversation, and the arrival keeps an older first open from claiming the
  # fence over a newer pre-lock open whose digest finishes second.
  [ "$mode" != active ] || return 0
  command -v fm_session_lock_foreign_owner_live >/dev/null 2>&1 \
    && fm_session_lock_foreign_owner_live "$STATE" && return 0
  command -v fm_session_lock_anchor_pid >/dev/null 2>&1 || return 0
  anchor=$(fm_session_lock_anchor_pid 2>/dev/null || true)
  [ -n "$anchor" ] || return 0
  _agy_record_conversation "$mode" "$id" "$anchor"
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

# Record arrival order before running the potentially slow session-start digest,
# so an older overlapping open cannot take the fence from a newer /clear
# whichever digest finishes first. A session that already owns state/.lock also
# claims the fence up front.
case "${SOURCE:-startup}" in
  resume|reload|fork) ;;
  *)
    if command -v jq >/dev/null 2>&1; then
      record_conversation_if_owned arrival "$CONVERSATION_ID"
      record_conversation_if_owned active "$CONVERSATION_ID"
    fi
    ;;
esac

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
  *)
    record_conversation_if_owned active "$CONVERSATION_ID"
    ;;
esac

jq -cn --arg msg "$DIGEST" '{injectSteps:[{systemMessage:{systemMessage:$msg}}]}'
exit 0
