#!/usr/bin/env bash
# fm-review-shelf.sh - move a validated ship lane that is only waiting for its
# independent review off its worker slot, keep its work, queue it for a senior
# reviewer, and relaunch the same implementor once the review is recorded.
#
# Usage:
#   fm-review-shelf.sh check <task-id>
#   fm-review-shelf.sh shelve <task-id>
#   fm-review-shelf.sh claim <task-id> <review-task-id>
#   fm-review-shelf.sh resume <task-id> [--reason <text>]
#   fm-review-shelf.sh queue
#   fm-review-shelf.sh tick
#   fm-review-shelf.sh run <task-id> shelve|resume [<args>...]   (internal)
#
# A lane is waiting for review when bin/fm-review-loop.sh status reads
# review_loop=on and next=review: the implementor finished a turn and the
# loop needs an independent review round before anything else can happen.
# Holding a live worker for that wait spends a slot, so this script shelves it.
# It never picks a reviewer, a model, or an account, never reads quota, and
# never spawns anything: firstmate dispatches every reviewer through the
# ship-landing skill (dispatch matrix, quota-array-dispatch) exactly as before.
#
# check is read-only. It prints "eligible" and exits 0, or prints
# "refused: <reason>" and exits 3. A lane is eligible only when every one of
# these holds, so active or unsaved work is never touched:
#   - it is a ship task with a task record, not already shelved, and not
#     parked on review (bin/fm-park.sh);
#   - its backend can prove a stop and launch a replacement;
#   - the review loop reads review_loop=on and next=review;
#   - bin/fm-crew-state.sh returns a state line that attributes no active or
#     unresolved no-mistakes run to the lane;
#   - the worker's current status-log report is done and passes bin/fm-dod-lib.sh's
#     ready-signal acceptance (the pipeline handoff included);
#   - the local copy exists and git status --porcelain succeeds and is empty, so
#     every change is committed on the task branch;
#   - the agent is idle and its steering inbox holds no unhandled message.
#
# shelve takes the lane lock (state/.review-shelf-<id>.lock), runs check, takes
# a durable Treehouse lease on the lane's pool slot through bin/fm-park.sh lease
# (so the copy is never handed out or pruned while the agent is stopped;
# bin/fm-teardown.sh's treehouse return releases it), writes the carryover note
# state/<id>.review-shelf.carryover (branch, head, loop status, the worker's last
# status lines), takes the same inbox-delivery lock as bin/fm-send.sh, checks
# the lane is still not parked on review, the agent is still quiet, and the copy
# is still clean at the same head, writes state/<id>.review-shelf marked pending=1,
# stops the agent with bin/fm-control.sh exit (endpoint, branch, task record,
# brief, and copy all stay), rewrites the record without pending, and appends a
# declared paused: line to the status log (reported upward in a secondmate
# home). Shelving never pushes: a branch is preserved by its commits in the
# leased copy, and pushing stays with the delivery path that owns it.
# A refusal before the pending record leaves no record and the agent running.
#
# claim records that firstmate dispatched <review-task-id> for the shelved
# lane, so the queue stops asking for a reviewer for it. A claim is dropped by
# the tick when that review task's record is gone and no review was recorded.
#
# resume writes a relaunch note (the carryover note, the reason, and the
# review's next step), appends a working: line, and runs bin/fm-control.sh
# relaunch --note-file, which starts a fresh agent of the recorded adapter in the
# same copy on the same branch with its original brief plus that note. Success
# removes the record and the carryover note; failure keeps them with
# resume_error=, which crew state reports as blocked and which stops the tick
# retrying until resume runs by hand. A resuming=1 marker is written before the
# relaunch, so a crash between the launch and record removal never relaunches
# over a live worker: the next tick settles it by liveness.
#
# queue prints each shelved lane, oldest first: id, shelved time, head, and its
# reviewer claim or "waiting for a reviewer".
#
# tick is what bin/fm-watch.sh runs every check interval. With no
# config/review-shelf, no shelf record, and no pending report it exits after
# those file tests.
# Otherwise, holding state/.review-shelf-tick.lock (a held lock exits silently),
# it collects the outcome lines detached actions published since the last tick,
# then for each shelved lane:
#   - settles a pending record (dead agent: shelved; still alive after
#     FM_REVIEW_SHELF_ACTION_SECS: the record is dropped and the lane is live)
#     and a resuming marker left by a crashed resume (live agent: record
#     dropped; dead agent: marker cleared for a retry; unknown keeps it);
#   - resumes it when a message is waiting in its steering inbox, because
#     firstmate chose to steer it;
#   - once the review loop's status differs from the status saved at shelving
#     (a review was recorded): at next=fix or next=devops it resumes the lane
#     when bin/fm-capacity.sh --admit admits and free_lanes minus the lanes
#     this tick is already resuming is above 0, and reports the wait once when
#     it does not; at next=review (an incomplete or inconclusive review) it
#     drops the claim and the lane queues again;
#   - drops a claim whose review task record is gone.
# With config/review-shelf, each other ship lane that check finds eligible and
# whose status log has not changed for FM_REVIEW_SHELF_SETTLE_SECS (default 300,
# room for firstmate to act on the report first) is shelved. When
# bin/fm-capacity.sh --admit admits, the oldest unclaimed shelved lanes, as many
# as its free_lanes (one when free_lanes is unknown) minus the lanes this tick
# is already resuming, are named in the wake as ready for a reviewer, skipping
# lanes being resumed, waiting for a slot, or holding a waiting instruction,
# each at most once per FM_REVIEW_SHELF_RENOTIFY_SECS (default 3600), whether
# or not the flag is present. The tick records its
# lines as one check review-shelf wake
# before it removes the reports they came from, then prints them for the
# watcher to ring; a quiet tick prints nothing.
#
# Shelve and resume started by tick run detached, as fm-review-shelf.sh run, in
# their own process group with stdio closed, and take the lane lock themselves;
# their outcome line is published as state/.review-shelf-report-<id>-<epoch>-<pid>
# for the next tick. Lifecycle calls are bounded by FM_REVIEW_SHELF_ACTION_SECS
# (default 900) and a whole tick ends within FM_REVIEW_SHELF_TICK_SECS
# (default 120).
#
# The record is key=value lines (shelved_at, head, branch, slot_leased, loop =
# the review-loop status line at shelving, claimed_by, claimed_at, notified_at,
# waiting_slot, pending until the stop is confirmed, resuming while a relaunch
# is in flight, resume_error after a failed relaunch), mode 0600, published by
# rename.
# docs/configuration.md "Review shelf" owns the operator contract.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
export FM_HOME FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"

# The owners this script drives; the overrides exist for tests.
CONTROL_BIN="${FM_REVIEW_SHELF_CONTROL_BIN:-$SCRIPT_DIR/fm-control.sh}"
CREW_STATE_BIN="${FM_REVIEW_SHELF_CREW_STATE_BIN:-$SCRIPT_DIR/fm-crew-state.sh}"
REVIEW_LOOP_BIN="${FM_REVIEW_SHELF_REVIEW_LOOP_BIN:-$SCRIPT_DIR/fm-review-loop.sh}"
CAPACITY_BIN="${FM_REVIEW_SHELF_CAPACITY_BIN:-$SCRIPT_DIR/fm-capacity.sh}"
PARK_BIN="${FM_REVIEW_SHELF_PARK_BIN:-$SCRIPT_DIR/fm-park.sh}"
READ_SECS=${FM_REVIEW_SHELF_READ_SECS:-30}
ACTION_SECS=${FM_REVIEW_SHELF_ACTION_SECS:-900}
TICK_SECS=${FM_REVIEW_SHELF_TICK_SECS:-120}
SETTLE_SECS=${FM_REVIEW_SHELF_SETTLE_SECS:-300}
RENOTIFY_SECS=${FM_REVIEW_SHELF_RENOTIFY_SECS:-3600}
for v in "$READ_SECS" "$ACTION_SECS" "$TICK_SECS" "$SETTLE_SECS" "$RENOTIFY_SECS"; do
  case "$v" in ''|*[!0-9]*) printf 'fm-review-shelf: timing overrides must be whole seconds\n' >&2; exit 2 ;; esac
done

usage() { sed -n '2,/^set -eu$/s/^# \{0,1\}//p' "$0"; }
die() { printf 'fm-review-shelf: %s\n' "$*" >&2; exit "${2:-1}"; }

LOCKS_HELD=
release_locks() {
  local lock
  for lock in $LOCKS_HELD; do fm_lock_release "$lock" || true; done
  LOCKS_HELD=
}
cleanup() {
  release_locks
  [ -z "${SHELF_TMP:-}" ] || rm -rf -- "$SHELF_TMP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
SHELF_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-review-shelf.XXXXXX") || die "cannot create a temporary directory"

lock_try() {  # <lock-path>
  fm_lock_try_acquire "$1" || return 1
  LOCKS_HELD="$LOCKS_HELD $1"
}

# The epoch second a tick must end by; empty outside tick.
DEADLINE=
step_secs() {  # <secs>
  local left
  [ -n "$DEADLINE" ] || { printf '%s\n' "$1"; return 0; }
  left=$(( DEADLINE - $(date +%s) ))
  [ "$left" -gt 0 ] || return 1
  if [ "$left" -lt "$1" ]; then printf '%s\n' "$left"; else printf '%s\n' "$1"; fi
}

# Lanes this tick has already started resuming, so the reviewer queue neither
# contends on their lane lock nor counts their slots as free.
TICK_RESUMED_FILE=
mark_resumed() {  # <id>
  [ -z "$TICK_RESUMED_FILE" ] || printf '%s\n' "$1" >> "$TICK_RESUMED_FILE" || true
}
resumed_this_tick() {  # <id>
  [ -n "$TICK_RESUMED_FILE" ] && [ -s "$TICK_RESUMED_FILE" ] && grep -qxF -- "$1" "$TICK_RESUMED_FILE"
}

lane_lock() { printf '%s/.review-shelf-%s.lock' "$STATE" "$1"; }
lane_busy() {  # <id>
  local lock
  lock=$(lane_lock "$1")
  fm_lock_try_acquire "$lock" || return 0
  fm_lock_release "$lock" || true
  return 1
}

action_start() {  # <id> <verb> <args...>
  ( set -m 2>/dev/null || true
    nohup "$SCRIPT_DIR/fm-review-shelf.sh" run "$@" </dev/null >/dev/null 2>&1 & )
}

report_write() {  # <id> <line>
  local tmp
  tmp=$(mktemp "$STATE/.review-shelf.XXXXXX") || return 1
  if ! { printf '%s\n' "$2" > "$tmp" && mv -f -- "$tmp" "$STATE/.review-shelf-report-$1-$(date +%s)-$$"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

task_id_ok() { [ -n "$1" ] && fm_pr_task_id_valid "$1"; }

record_path() { printf '%s/%s.review-shelf' "$STATE" "$1"; }
carryover_path() { printf '%s/%s.review-shelf.carryover' "$STATE" "$1"; }
record_get() { fm_meta_get "$(record_path "$1")" "$2"; }

# record_update <id> [-create] <key=value>... rewrites the record with the
# given keys replaced (an empty value removes the key) and every other key
# kept. Without -create the record must already exist and the update is
# refused when it does not; only shelve creates records.
record_update() {  # <id> [-create] <key=value>...
  local id=$1 create='' dest tmp pair key line drop=''
  shift
  if [ "${1-}" = -create ]; then create=1; shift; fi
  dest=$(record_path "$id")
  [ -n "$create" ] || [ -f "$dest" ] || return 1
  for pair in "$@"; do drop="$drop ${pair%%=*}"; done
  tmp=$(mktemp "$STATE/.review-shelf.XXXXXX") || return 1
  if ! {
    {
      if [ -f "$dest" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
          key=${line%%=*}
          case " $drop " in *" $key "*) continue ;; esac
          printf '%s\n' "$line"
        done < "$dest"
      fi
      for pair in "$@"; do
        [ -z "${pair#*=}" ] || printf '%s\n' "$pair"
      done
    } > "$tmp" && chmod 0600 "$tmp" && mv -f -- "$tmp" "$dest"
  }; then
    rm -f -- "$tmp"
    return 1
  fi
}

status_append() {  # <id> <line>
  printf '%s\n' "$2" >> "$STATE/$1.status"
}

agent_idle() {  # <id>
  local verdict
  verdict=$(fm_busy_classify_meta "$STATE/$1.meta" "$1" "$STATE" 2>/dev/null || true)
  case "$verdict" in idle\ *) return 0 ;; *) return 1 ;; esac
}

agent_alive_state() {  # <id>
  local id=$1 meta secs
  meta="$STATE/$id.meta"
  [ -f "$meta" ] || { printf 'unknown\n'; return 0; }
  secs=$(step_secs "$READ_SECS") || { printf 'unknown\n'; return 0; }
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  fm_run_timed "$secs" bash -c '. "$1"; fm_backend_agent_alive "$2" "$3"' _ \
    "$SCRIPT_DIR/fm-backend.sh" "$(fm_backend_of_meta "$meta")" "$(fm_backend_target_of_meta "$meta")" 2>/dev/null || true
}

inbox_waiting() {  # <id>
  find "$STATE/$1.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | grep -q .
}

agent_quiet() {  # <id>
  if inbox_waiting "$1"; then
    echo "an instruction is waiting in the steering inbox"; return 1
  fi
  agent_idle "$1" || { echo "the agent is not idle"; return 1; }
}

loop_status() {  # <id>
  local secs
  secs=$(step_secs "$READ_SECS") || return 1
  FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE fm_run_timed "$secs" bash "$REVIEW_LOOP_BIN" status "$1" 2>/dev/null | head -1
}

loop_field() {  # <status-line> <key>
  printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -1
}

epoch_utc() {  # <epoch>
  date -u -r "$1" +%Y-%m-%dT%H:%MZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%MZ 2>/dev/null || printf '%s' "$1"
}

# --- check -----------------------------------------------------------------

# Prints the first refusal and returns 1, or prints nothing and returns 0.
shelf_preflight() {  # <id>
  local id=$1 meta kind backend loop wt line report status_out secs crew
  meta="$STATE/$id.meta"
  [ -f "$meta" ] || { echo "no task record"; return 1; }
  kind=$(fm_meta_get "$meta" kind)
  [ "${kind:-ship}" = ship ] || { echo "only a ship lane can be shelved (kind=$kind)"; return 1; }
  [ ! -e "$(record_path "$id")" ] || { echo "already shelved"; return 1; }
  [ ! -e "$STATE/$id.review-park" ] || { echo "parked on review"; return 1; }
  backend=$(fm_backend_of_meta "$meta")
  if ! fm_control_backend_state_verified "$backend" ||
    ! fm_control_backend_exit_supported "$backend" ||
    ! fm_control_backend_relaunch_supported "$backend"; then
    echo "the ${backend:-unknown} backend cannot stop and relaunch the agent"; return 1
  fi
  loop=$(loop_status "$id") || loop=
  [ "$(loop_field "$loop" review_loop)" = on ] && [ "$(loop_field "$loop" next)" = review ] \
    || { echo "the lane is not waiting for a review (${loop:-review loop status unreadable})"; return 1; }
  wt=$(fm_meta_get "$meta" worktree)
  [ -n "$wt" ] && [ -d "$wt" ] || { echo "the local copy is missing"; return 1; }
  git -C "$wt" rev-parse --verify -q HEAD >/dev/null 2>&1 || { echo "the local copy has no commit"; return 1; }
  status_out=$(git -C "$wt" status --porcelain 2>/dev/null) \
    || { echo "the local copy's git status could not be read"; return 1; }
  [ -z "$status_out" ] || { echo "the local copy has uncommitted changes"; return 1; }
  agent_quiet "$id" || return 1
  secs=$(step_secs 60) || { echo "the tick ran out of time"; return 1; }
  crew=$(FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE fm_run_timed "$secs" "$CREW_STATE_BIN" "$id" 2>/dev/null | head -1 || true)
  case "$crew" in
    'state: working · source: run-step'*|'state: parked · source: run-step'*|'state: failed · source: run-step'*|'state: unknown · source: run-step'*)
      echo "a no-mistakes run is active or unresolved for this lane"; return 1 ;;
    'state: '*) ;;
    *) echo "the lane's crew state could not be read"; return 1 ;;
  esac
  line=$(status_current_line "$STATE/$id.status" "${kind:-ship}")
  [ "$(status_line_verb "$line")" = "done" ] \
    || { echo "the worker has not finished at a ready report (${line:-status log unreadable})"; return 1; }
  if ! report=$(fm_dod_accept_ship_done "${kind:-ship}" "$(fm_meta_get "$meta" mode)" "$wt" \
    "$(fm_meta_get "$meta" project)" "$line" "$STATE" "$id" "$meta"); then
    echo "the worker has not finished at a ready report (${report:-ready report refused})"; return 1
  fi
}

cmd_check() {
  local id=${1-} why
  task_id_ok "$id" || die "usage: fm-review-shelf.sh check <task-id>" 2
  if why=$(shelf_preflight "$id"); then
    echo eligible
  else
    printf 'refused: %s\n' "$why"
    return 3
  fi
}

# --- shelve ----------------------------------------------------------------

carryover_write() {  # <id> <branch> <head> <loop>
  local id=$1 dest tmp
  dest=$(carryover_path "$id")
  tmp=$(mktemp "$STATE/.review-shelf.XXXXXX") || return 1
  if ! {
    {
      printf 'Shelved for review at %s.\n' "$(epoch_utc "$(date +%s)")"
      printf 'Branch: %s\n' "$2"
      printf 'Committed head: %s\n' "$3"
      printf 'Local copy: %s\n' "$(fm_meta_get "$STATE/$id.meta" worktree)"
      printf 'Review loop at shelving: %s\n' "$4"
      printf 'Last status lines before shelving:\n'
      tail -n 5 "$STATE/$id.status" 2>/dev/null | sed 's/^/  /' || true
    } > "$tmp" && chmod 0600 "$tmp" && mv -f -- "$tmp" "$dest"
  }; then
    rm -f -- "$tmp"
    return 1
  fi
}

cmd_shelve() {
  local id=${1-} why meta wt head branch loop lease secs inbox_lock out rc=0 line status_out
  task_id_ok "$id" || die "usage: fm-review-shelf.sh shelve <task-id>" 2
  lock_try "$(lane_lock "$id")" || die "another shelf action holds $id"
  why=$(shelf_preflight "$id") || die "refusing to shelve $id: $why" 3
  meta="$STATE/$id.meta"
  wt=$(fm_meta_get "$meta" worktree)
  head=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || die "refusing to shelve $id: its head could not be read"
  branch=$(git -C "$wt" symbolic-ref --short -q HEAD 2>/dev/null || fm_meta_get "$meta" branch)
  loop=$(loop_status "$id") || die "refusing to shelve $id: its review loop status could not be read"
  secs=$(step_secs "$ACTION_SECS") || die "refusing to shelve $id: the tick ran out of time"
  lease=$(FM_HOME=$FM_HOME fm_run_timed "$secs" "$PARK_BIN" lease "$id" 2>/dev/null) \
    || die "refusing to shelve $id: its pool slot could not be leased durably"
  case "$lease" in yes|no) ;; *) die "refusing to shelve $id: its pool slot lease was not confirmed" ;; esac
  carryover_write "$id" "$branch" "$head" "$loop" || die "refusing to shelve $id: its carryover note could not be written"
  inbox_lock=$(fm_task_inbox_delivery_lock_path "$STATE" "$id")
  fm_task_inbox_lock_acquire "$inbox_lock" || die "refusing to shelve $id: its inbox delivery lock could not be acquired"
  LOCKS_HELD="$LOCKS_HELD $inbox_lock"
  # fm-send takes the same lock before writing, so no new instruction can land
  # between this check and the stop; the copy is checked again too.
  if ! why=$(agent_quiet "$id"); then
    rm -f -- "$(carryover_path "$id")"
    die "refusing to shelve $id: $why"
  fi
  if [ -e "$STATE/$id.review-park" ]; then
    rm -f -- "$(carryover_path "$id")"
    die "refusing to shelve $id: parked on review"
  fi
  status_out=$(git -C "$wt" status --porcelain 2>/dev/null) || {
    rm -f -- "$(carryover_path "$id")"
    die "refusing to shelve $id: the local copy's git status could not be read"
  }
  if [ -n "$status_out" ] || [ "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" != "$head" ]; then
    rm -f -- "$(carryover_path "$id")"
    die "refusing to shelve $id: the local copy changed while shelving"
  fi
  # Written before the stop and marked pending, so a shelve that dies after
  # the stop still leaves the lane on the shelf; the next tick settles it.
  record_update "$id" -create "shelved_at=$(date +%s)" "head=$head" "branch=$branch" "slot_leased=$lease" \
    "loop=$loop" "pending=1" || die "refusing to shelve $id: its shelf record could not be written"
  out=$(FM_HOME=$FM_HOME fm_run_timed "$ACTION_SECS" "$CONTROL_BIN" "$id" exit 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    die "could not stop $id for the shelf: $(printf '%s\n' "$out" | tail -1); the next tick settles its pending shelf record"
  fi
  record_update "$id" "pending=" \
    || die "$id: the agent was stopped but its shelf record could not be marked shelved; the next tick settles it"
  line="paused [at=$(date +%s)]: shelved for review: ${branch:-branch} at ${head:0:12} kept in its leased copy; agent stopped to free its slot, relaunches when the review is recorded"
  status_append "$id" "$line"
  fm_parent_channel_report "$FM_HOME" "$STATE" "$line" >/dev/null 2>&1 || true
  printf 'shelved %s: %s at %s waits for a reviewer; its slot is free\n' "$id" "${branch:-branch}" "${head:0:12}"
}

# --- claim -----------------------------------------------------------------

cmd_claim() {
  local id=${1-} review=${2-}
  if ! task_id_ok "$id" || ! task_id_ok "$review"; then
    die "usage: fm-review-shelf.sh claim <task-id> <review-task-id>" 2
  fi
  [ -f "$(record_path "$id")" ] || die "$id is not shelved"
  [ "$review" != "$id" ] || die "a lane cannot review itself" 2
  [ -f "$STATE/$review.meta" ] || die "$review has no task record; dispatch the reviewer first"
  [ "$(fm_meta_get "$STATE/$review.meta" kind)" = scout ] || die "$review is not a scout task"
  lock_try "$(lane_lock "$id")" || die "another shelf action holds $id"
  record_update "$id" "claimed_by=$review" "claimed_at=$(date +%s)" || die "the claim could not be recorded"
  printf 'claimed %s: reviewer %s\n' "$id" "$review"
}

# --- resume ----------------------------------------------------------------

cmd_resume() {
  local id=${1-} reason="resumed by hand" loop next claim note out rc=0
  task_id_ok "$id" || die "usage: fm-review-shelf.sh resume <task-id> [--reason <text>]" 2
  shift
  if [ "${1-}" = --reason ]; then
    [ -n "${2-}" ] || die "usage: fm-review-shelf.sh resume <task-id> [--reason <text>]" 2
    reason=$2
  fi
  [ -f "$(record_path "$id")" ] || die "$id is not shelved"
  lock_try "$(lane_lock "$id")" || die "another shelf action holds $id"
  [ -f "$(record_path "$id")" ] || die "$id is not shelved"
  if [ -n "$(record_get "$id" resuming)" ]; then
    settle_resuming "$id" || die "the interrupted resume state of $id could not be settled"
    if [ ! -f "$(record_path "$id")" ]; then
      printf 'relaunched %s: %s\n' "$id" "$reason"
      return 0
    fi
    [ -z "$(record_get "$id" resuming)" ] \
      || die "$id: its worker is in an unknown state after an interrupted relaunch; inspect it before resuming again"
  fi
  loop=$(loop_status "$id") || loop=
  next=$(loop_field "$loop" next)
  claim=$(record_get "$id" claimed_by)
  note="$SHELF_TMP/note"
  {
    printf 'This lane was shelved while it waited for its independent review, so its previous agent was stopped to free the slot.\n'
    printf 'You are a fresh agent relaunched in the same local copy on the same branch because: %s.\n' "$reason"
    cat "$(carryover_path "$id")" 2>/dev/null || true
    printf 'Review loop now: %s\n' "${loop:-unreadable}"
    case "$next" in
      fix)
        printf 'The review recorded findings to fix on this branch.'
        [ -z "$claim" ] || [ ! -f "$DATA/$claim/report.md" ] || printf ' Its report is %s.' "$DATA/$claim/report.md"
        printf ' Wait for firstmate to send the findings if they are not named here, fix them, commit, and report again exactly as your instructions define done.\n' ;;
      devops) printf 'The review loop is finished. Continue delivery exactly as your instructions define done.\n' ;;
      *) printf 'Check your steering inbox, act on what firstmate sent, and report again exactly as your instructions define done.\n' ;;
    esac
  } > "$note"
  record_update "$id" "resuming=1" "resume_error=" \
    || die "refusing to resume $id: its resume marker could not be recorded"
  # Written before the launch, so the fresh worker's own reports follow it.
  status_append "$id" "working [at=$(date +%s)]: relaunched from the review shelf: $reason"
  out=$(FM_HOME=$FM_HOME fm_run_timed "$ACTION_SECS" "$CONTROL_BIN" "$id" relaunch --note-file "$note" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    record_update "$id" "resuming=" "resume_error=$(date +%s)" || true
    printf 'relaunch-failed %s: %s: %s\n' "$id" "$reason" "$(printf '%s\n' "$out" | tail -1)"
    return 1
  fi
  rm -f -- "$(record_path "$id")" "$(carryover_path "$id")"
  printf 'relaunched %s: %s\n' "$id" "$reason"
}

# --- queue -----------------------------------------------------------------

# Prints "<shelved_at> <id>" for every shelved lane, oldest first.
shelved_ids() {
  local rec id at
  for rec in "$STATE"/*.review-shelf; do
    [ -e "$rec" ] || continue
    id=$(basename "$rec" .review-shelf)
    fm_pr_task_id_valid "$id" || continue
    at=$(fm_meta_get "$rec" shelved_at)
    case "$at" in ''|*[!0-9]*) at=0 ;; esac
    printf '%s %s\n' "$at" "$id"
  done | sort -n
}

cmd_queue() {
  local at id claim label
  while read -r at id; do
    [ -n "$id" ] || continue
    claim=$(record_get "$id" claimed_by)
    if [ -n "$claim" ]; then label="reviewer $claim"; else label='waiting for a reviewer'; fi
    printf '%s\tshelved %s\thead %s\t%s%s%s\n' "$id" "$(epoch_utc "$at")" \
      "$(record_get "$id" head | cut -c1-12)" \
      "$label" \
      "$([ -z "$(record_get "$id" pending)" ] || printf '\tshelving; stop not yet confirmed')" \
      "$([ -z "$(record_get "$id" resume_error)" ] || printf '\trelaunch failed; run fm-review-shelf.sh resume by hand')"
  done < <(shelved_ids)
}

# --- detached action -------------------------------------------------------

cmd_run() {
  local id=${1-} verb=${2-} out
  task_id_ok "$id" || die "usage: fm-review-shelf.sh run <task-id> shelve|resume [<args>...]" 2
  case "$verb" in shelve|resume) ;; *) die "usage: fm-review-shelf.sh run <task-id> shelve|resume [<args>...]" 2 ;; esac
  shift 2
  out=$( LOCKS_HELD=; trap release_locks EXIT; "cmd_$verb" "$id" "$@" 2>&1 ) || true
  case "$out" in
    ''|*"another shelf action holds"*|*"refusing to shelve"*) return 0 ;;
  esac
  report_write "$id" "$(printf '%s\n' "$out" | tail -1)"
}

# --- tick ------------------------------------------------------------------

admitted() {
  local secs
  secs=$(step_secs "$READ_SECS") || return 1
  FM_HOME=$FM_HOME fm_run_timed "$secs" "$CAPACITY_BIN" --admit >/dev/null 2>&1
}

# How many reviewers the queue may ask for now: free_lanes, or 1 when unknown.
free_slots() {
  local secs n
  secs=$(step_secs "$READ_SECS") || { echo 0; return 0; }
  n=$(FM_HOME=$FM_HOME fm_run_timed "$secs" "$CAPACITY_BIN" 2>/dev/null | head -1 | tr ' ' '\n' | sed -n 's/^free_lanes=//p' | head -1)
  case "$n" in ''|unknown) echo 1 ;; *[!0-9]*) echo 0 ;; *) echo "$n" ;; esac
}

# Free slots left for this tick after lanes it has already started resuming.
available_slots() {
  local n resumed_count
  n=$(free_slots)
  if [ -n "$TICK_RESUMED_FILE" ] && [ -s "$TICK_RESUMED_FILE" ]; then
    resumed_count=$(sort -u "$TICK_RESUMED_FILE" | wc -l | tr -d ' ')
    case "$resumed_count" in ''|*[!0-9]*) resumed_count=0 ;; esac
    n=$(( n - resumed_count ))
  fi
  printf '%s\n' "$n"
}

# A resuming marker left by a crashed resume: a live agent means the relaunch
# succeeded and only the record removal was lost; a confirmed dead agent clears
# the marker for a retry; unknown keeps the marker so a live worker is never
# relaunched over. Caller holds the lane lock.
settle_resuming() {  # <id>
  local id=$1 alive
  [ -n "$(record_get "$id" resuming)" ] || return 0
  alive=$(agent_alive_state "$id")
  case "$alive" in
    alive) rm -f -- "$(record_path "$id")" "$(carryover_path "$id")" ;;
    dead) record_update "$id" "resuming=" ;;
  esac
}

settle_pending() {  # <id>
  local id=$1 meta secs alive at
  lock_try "$(lane_lock "$id")" || return 0
  [ -n "$(record_get "$id" pending)" ] || return 0
  meta="$STATE/$id.meta"
  secs=$(step_secs "$READ_SECS") || return 0
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  alive=$(fm_run_timed "$secs" bash -c '. "$1"; fm_backend_agent_alive "$2" "$3"' _ \
    "$SCRIPT_DIR/fm-backend.sh" "$(fm_backend_of_meta "$meta")" "$(fm_backend_target_of_meta "$meta")" 2>/dev/null) || true
  case "$alive" in
    dead) record_update "$id" "pending=" ;;
    alive)
      at=$(record_get "$id" shelved_at)
      [[ "$at" =~ ^[0-9]+$ ]] || return 0
      [ "$(( $(date +%s) - at ))" -lt "$ACTION_SECS" ] || rm -f -- "$(record_path "$id")" "$(carryover_path "$id")" ;;
  esac
}

# One shelved lane: settle, resume on a steer or a recorded review, drop a
# stale claim. Prints a line only when firstmate needs to hear it.
watch_shelved() {  # <id>
  local id=$1 loop saved next claim
  ! lane_busy "$id" || return 0
  if [ -n "$(record_get "$id" pending)" ]; then
    ( LOCKS_HELD=; trap release_locks EXIT; settle_pending "$id" ) || true
    [ -e "$(record_path "$id")" ] && [ -z "$(record_get "$id" pending)" ] || return 0
  fi
  if [ -n "$(record_get "$id" resuming)" ]; then
    ( LOCKS_HELD=; trap release_locks EXIT; lock_try "$(lane_lock "$id")" && settle_resuming "$id" ) || true
    [ -f "$(record_path "$id")" ] || return 0
    [ -z "$(record_get "$id" resuming)" ] || return 0
  fi
  [ -z "$(record_get "$id" resume_error)" ] || return 0
  if inbox_waiting "$id"; then
    mark_resumed "$id"
    action_start "$id" resume --reason "firstmate sent it an instruction"
    return 0
  fi
  loop=$(loop_status "$id") || return 0
  [ -n "$loop" ] || return 0
  saved=$(record_get "$id" loop)
  claim=$(record_get "$id" claimed_by)
  if [ "$loop" != "$saved" ]; then
    next=$(loop_field "$loop" next)
    case "$next" in
      fix|devops)
        if [ "$(available_slots)" -gt 0 ] && admitted; then
          mark_resumed "$id"
          action_start "$id" resume --reason "the review is recorded (next step: $next)"
        elif [ -z "$(record_get "$id" waiting_slot)" ]; then
          ( LOCKS_HELD=; trap release_locks EXIT; lock_try "$(lane_lock "$id")" && record_update "$id" "waiting_slot=$(date +%s)" ) || true
          printf 'review recorded for %s (next step: %s); it relaunches when a slot frees\n' "$id" "$next"
        fi
        return 0 ;;
      review)
        ( LOCKS_HELD=; trap release_locks EXIT; lock_try "$(lane_lock "$id")" \
          && record_update "$id" "loop=$loop" "claimed_by=" "claimed_at=" "notified_at=" "waiting_slot=" ) || true
        printf 'review for %s was not conclusive; it is back in the queue for a reviewer\n' "$id"
        return 0 ;;
    esac
  fi
  if [ -n "$claim" ] && [ ! -f "$STATE/$claim.meta" ]; then
    ( LOCKS_HELD=; trap release_locks EXIT; lock_try "$(lane_lock "$id")" \
      && record_update "$id" "claimed_by=" "claimed_at=" "notified_at=" ) || true
    printf 'reviewer %s for %s ended without recording a review; it is back in the queue\n' "$claim" "$id"
  fi
}

# An eligible lane whose last report has settled is shelved (config/review-shelf).
maybe_shelve() {  # <id>
  local id=$1 mtime
  [ "$(fm_meta_get "$STATE/$id.meta" kind)" != secondmate ] || return 0
  [ ! -e "$(record_path "$id")" ] || return 0
  [ -f "$STATE/$id.status" ] || return 0
  mtime=$(stat -c %Y "$STATE/$id.status" 2>/dev/null || stat -f %m "$STATE/$id.status" 2>/dev/null || echo 0)
  [ "$(( $(date +%s) - mtime ))" -ge "$SETTLE_SECS" ] || return 0
  ! lane_busy "$id" || return 0
  shelf_preflight "$id" >/dev/null 2>&1 || return 0
  action_start "$id" shelve
}

# Names the oldest unclaimed shelved lanes for firstmate to review.
notify_ready() {
  local n now at id ready_ids='' count=0 notified
  local -a picked=()
  admitted || return 0
  n=$(available_slots)
  [ "$n" -gt 0 ] || return 0
  now=$(date +%s)
  while read -r at id; do
    [ -n "$id" ] && [ "$count" -lt "$n" ] || continue
    [ -f "$(record_path "$id")" ] || continue
    [ -z "$(record_get "$id" claimed_by)" ] && [ -z "$(record_get "$id" pending)" ] \
      && [ -z "$(record_get "$id" resume_error)" ] && [ -z "$(record_get "$id" resuming)" ] \
      && [ -z "$(record_get "$id" waiting_slot)" ] || continue
    resumed_this_tick "$id" && continue
    inbox_waiting "$id" && continue
    notified=$(record_get "$id" notified_at)
    [[ "$notified" =~ ^[0-9]+$ ]] && [ "$(( now - notified ))" -lt "$RENOTIFY_SECS" ] && continue
    ! lane_busy "$id" || continue
    picked+=("$id")
    count=$((count + 1))
    ready_ids+="${ready_ids:+, }$id"
  done < <(shelved_ids)
  [ -n "$ready_ids" ] || return 0
  printf 'ready for a senior reviewer (oldest first): %s - dispatch each review through the ship-landing skill, then run fm-review-shelf.sh claim <lane> <review-task>\n' "$ready_ids"
  for id in "${picked[@]}"; do
    ( LOCKS_HELD=; trap release_locks EXIT; lock_try "$(lane_lock "$id")" && record_update "$id" "notified_at=$now" ) || true
  done
}

cmd_tick() {
  local rec id any=0 meta lines='' line at
  local -a reports=()
  for rec in "$STATE"/*.review-shelf "$STATE"/.review-shelf-report-*; do [ -e "$rec" ] && any=1 && break; done
  [ "$any" = 1 ] || [ -e "$CONFIG/review-shelf" ] || return 0
  lock_try "$STATE/.review-shelf-tick.lock" || return 0
  DEADLINE=$(( $(date +%s) + TICK_SECS ))
  TICK_RESUMED_FILE="$SHELF_TMP/tick-resumed"
  : > "$TICK_RESUMED_FILE"
  for rec in "$STATE"/.review-shelf-report-*; do
    [ -f "$rec" ] || continue
    reports+=("$rec")
    lines+=$(cat -- "$rec")$'\n'
  done
  while read -r at id; do
    [ -n "$id" ] || continue
    [ "$(date +%s)" -lt "$DEADLINE" ] || break
    if [ ! -f "$STATE/$id.meta" ]; then
      rm -f -- "$(record_path "$id")" "$(carryover_path "$id")"
      continue
    fi
    lines+=$(watch_shelved "$id")$'\n'
  done < <(shelved_ids)
  if [ -e "$CONFIG/review-shelf" ]; then
    for meta in "$STATE"/*.meta; do
      [ -e "$meta" ] || continue
      [ "$(date +%s)" -lt "$DEADLINE" ] || break
      id=$(basename "$meta" .meta)
      fm_pr_task_id_valid "$id" || continue
      maybe_shelve "$id"
    done
  fi
  lines+=$(notify_ready)$'\n'
  lines=$(printf '%s' "$lines" | grep -v '^$') || { rm -f -- ${reports[@]+"${reports[@]}"}; return 0; }
  fm_wake_append check review-shelf "check: review-shelf: $(printf '%s\n' "$lines" | paste -sd ';' - | sed 's/;/; /g')" || return 0
  rm -f -- ${reports[@]+"${reports[@]}"}
  while IFS= read -r line; do printf '%s\n' "$line"; done <<< "$lines"
}

case "${1:-}" in
  -h|--help) usage ;;
  check) shift; cmd_check "$@" ;;
  shelve) shift; cmd_shelve "$@" ;;
  claim) shift; cmd_claim "$@" ;;
  resume) shift; cmd_resume "$@" ;;
  queue) cmd_queue ;;
  tick) cmd_tick ;;
  run) shift; cmd_run "$@" ;;
  *) usage >&2; exit 2 ;;
esac
