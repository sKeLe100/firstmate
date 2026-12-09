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
# ordering record already lists that conversation as older than the fence. An
# already-owned session records that arrival order before the digest runs, so a
# slower older open cannot overwrite a newer one that finished first; the
# post-digest write also stands down when a newer open of the same owner moved
# the fence after its pre-digest snapshot, which covers an open whose process
# did not own the lock yet. The Stop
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
# The fence as this open saw it just before its digest ran; set only for the
# post-digest active write (see snapshot_fence_before_digest).
_AGY_FENCE_SNAPSHOT_SET=0
_AGY_FENCE_AT_DIGEST_START=' '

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
_agy_prune_stale_order_files() {  # <owner-key>
  local owner_key=$1 keep f
  keep="$STATE/.agy-conversation-order.$owner_key"
  for f in "$STATE"/.agy-conversation-order.*; do
    [ -e "$f" ] || continue
    [ "$f" = "$keep" ] && continue
    rm -f "$f" 2>/dev/null || true
  done
}

_agy_record_active_conversation_locked() {  # <conversation-id> <lock-owner-pid>
  local id=$1 owner=$2 owner_key order_file tmp fence_pid='' fence_conv=''
  owner_key=${owner//:/_}
  order_file="$STATE/.agy-conversation-order.$owner_key"
  if [ -f "$ACTIVE_CONVERSATION_FILE" ]; then
    { IFS=' ' read -r fence_pid fence_conv < "$ACTIVE_CONVERSATION_FILE"; } 2>/dev/null || true
  fi
  tmp="$ACTIVE_CONVERSATION_FILE.tmp.$$"
  if [ "$fence_pid" = "$owner" ] && [ -n "$fence_conv" ]; then
    grep -qxF -- "$fence_conv" "$order_file" 2>/dev/null \
      || { printf '%s\n' "$fence_conv" >> "$order_file"; } 2>/dev/null || return 1
    if [ "$fence_conv" = "$id" ]; then
      return 0
    fi
    if grep -qxF -- "$id" "$order_file" 2>/dev/null; then
      return 0
    fi
    # A newer open of this owner moved the fence while this open's digest ran
    # (for example this process's first open, before it owned state/.lock, so
    # its arrival was never recorded up front), so the conversation the fence
    # now names is newer than this open, which is recorded as older.
    if [ "$_AGY_FENCE_SNAPSHOT_SET" = 1 ] \
       && [ "$fence_pid $fence_conv" != "$_AGY_FENCE_AT_DIGEST_START" ]; then
      { printf '%s\n' "$id" >> "$order_file"; } 2>/dev/null || true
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

_agy_record_conversation() {  # <active|older> <conversation-id> [<owner>]
  local mode=$1 id=$2 owner=${3:-} lockdir
  case "$id" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  if [ -e "$STATE/.agy-retired-conversation.$id" ]; then
    return 0
  fi
  if [ -z "$owner" ]; then
    owner=$(cat "$STATE/.lock" 2>/dev/null || true)
  fi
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
  # On resume/reload/fork in a fresh agy process before state/.lock is acquired,
  # fm-sessionstart-run.sh delegates to the nudge wrapper without taking the
  # lock. Record the resumed id under this process's future lock anchor pid so
  # a later /clear cannot be reclaimed by a re-fire of the resumed conversation.
  [ "$mode" = older ] || return 0
  command -v fm_session_lock_foreign_owner_live >/dev/null 2>&1 \
    && fm_session_lock_foreign_owner_live "$STATE" && return 0
  command -v fm_session_lock_anchor_pid >/dev/null 2>&1 || return 0
  anchor=$(fm_session_lock_anchor_pid 2>/dev/null || true)
  [ -n "$anchor" ] || return 0
  _agy_record_conversation older "$id" "$anchor"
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

# Record arrival order before running the potentially slow session-start digest
# when this process already owns state/.lock, so an overlapping newer /clear
# cannot be overwritten when an older slow digest finishes second.
case "${SOURCE:-startup}" in
  resume|reload|fork) ;;
  *)
    if command -v jq >/dev/null 2>&1; then
      record_conversation_if_owned active "$CONVERSATION_ID"
    fi
    ;;
esac

# Snapshot the fence after any up-front record and before the digest, so the
# post-digest write can tell when a newer open moved it meanwhile. This covers
# an open that could not record its arrival up front because its process did
# not own state/.lock yet (its first open, or the first after a stale lock).
snapshot_fence_before_digest() {
  local fence_pid='' fence_conv=''
  if [ -f "$ACTIVE_CONVERSATION_FILE" ]; then
    { IFS=' ' read -r fence_pid fence_conv < "$ACTIVE_CONVERSATION_FILE"; } 2>/dev/null || true
  fi
  _AGY_FENCE_AT_DIGEST_START="$fence_pid $fence_conv"
}
case "${SOURCE:-startup}" in
  resume|reload|fork) ;;
  *) snapshot_fence_before_digest ;;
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
    _AGY_FENCE_SNAPSHOT_SET=1
    record_conversation_if_owned active "$CONVERSATION_ID"
    ;;
esac

jq -cn --arg msg "$DIGEST" '{injectSteps:[{systemMessage:{systemMessage:$msg}}]}'
exit 0
