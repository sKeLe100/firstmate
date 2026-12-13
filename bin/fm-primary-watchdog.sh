#!/usr/bin/env bash
# fm-primary-watchdog.sh - primary continuity watchdog (report.md
# data/overnight-supervisor-mode-design section 11): a small, presence-gated
# loop that runs as a SEPARATE OS process from the primary firstmate session
# and gets a usage-limit-blocked (or crashed) primary back to a working
# session at reset, without a captain having to notice and intervene.
#
# Armed always-on through bin/fm-watch-arm.sh (the same Stop-hook auto-arm
# chain that keeps the watcher alive), independent of the /afk lifecycle, and
# reuses the afk/supervise-daemon machinery's pane
# discovery (bin/fm-supervisor-target-lib.sh), backend dispatch
# (bin/fm-backend.sh), busy-line matching (bin/fm-busy-lib.sh), and the
# operational-input envelope (bin/fm-operational-input.sh) rather than
# reinventing pane targeting or injection safety. It does NOT reuse
# inject_msg() from bin/fm-supervise-daemon.sh directly because that helper is
# presence-gated on away mode (state/.afk); this watchdog is meant to run
# always-on regardless of away mode, so fm_watchdog_inject() below repeats
# inject_msg's busy-guard/composer-guard/verified-submit steps without the
# afk_active gate.
#
# Loop (one pass per invocation of fm_watchdog_cycle; fm_watchdog_main wraps it
# in a sleep loop):
#   1. fm_watchdog_primary_blocked - cheap poll: pane alive but rendered output
#      matches the usage-limit signature (same technique as the daemon's busy
#      guard: tail the pane, match known text), or the harness process/target
#      is gone entirely.
#   2. fm_watchdog_reset_wait_seconds - on a positive match, ask quota-axi for
#      the account's five_hour session window resetsAt and sleep until reset
#      plus jitter (same anchor technique the generated, private
#      state/debrief-trigger.check.sh already uses).
#   3. At reset: fm_watchdog_handle_reset reads the primary's context band via
#      bin/fm-context-usage.sh under the primary's FM_HOME.
#        band=ok            -> inject one operational-prefix nudge so queued
#                               wakes get handled in the existing session.
#        band=warn|restart  -> inject /stow, wait up to
#                               FM_WATCHDOG_STOW_WINDOW seconds (default
#                               1800, a safety fallback for a pass that
#                               never reaches its stamp)
#                               for completion evidence (state/.stow-last-run,
#                               written by bin/fm-stow-cascade.sh once a pass's
#                               own sweep is done, newer than the inject time);
#                               on timeout, log
#                               the skip and proceed anyway - durable records,
#                               not the stow turn, are the source of truth for
#                               carryover (captain-accepted, report 11.4 open
#                               question 6).
#                            Either way, then exit the old harness process
#                            (graceful exit first, kill only on timeout) and
#                            launch a FRESH primary session in the same pane -
#                            NEVER --resume/--continue. The fresh session's own
#                            SessionStart hook (bin/fm-session-start.sh)
#                            already provides correct carryover.
#
#   The reset waited for in step 2 is the one that actually blocks the
#   account: the later of the five_hour and seven_day windows that read as
#   used up (percentRemaining <= 0), else the five_hour reset as before, so a
#   weekly limit is not mistaken for a five-hour one.
#
# Account switch (opt-in, config/primary-accounts): a home that lists two or
# more Claude accounts there lets a limit-blocked primary move to another
# listed account instead of sitting idle until its own reset. When the
# blocking reset is more than FM_WATCHDOG_SWITCH_MIN_WAIT seconds away
# (default 1800) and another listed account reads with room on both its
# five_hour and seven_day windows (percentRemaining above
# FM_WATCHDOG_SWITCH_FLOOR, default 10), the watchdog exits the old harness and
# launches a fresh primary in the same pane on that account (the same restart
# path and never-resume rule as step 3), records the account in
# state/.primary-watchdog.account, and rewrites
# config/claude-orchestrator-account to it when that file exists. Before the
# switch restart, the watchdog tries a guarded /stow injection with a short
# bounded wait (FM_WATCHDOG_SWITCH_STOW_WINDOW, default 60s) in case the
# session can still run a turn; if /stow cannot be injected or does not finish
# in time (the normal case for a limit-blocked session), it runs a model-free
# save (bin/fm-precompact-checkpoint.sh plus a switch log line) so in-flight
# records are checkpointed without blocking or looping the switch. An account
# that cannot be measured is never chosen. When no other account has room, the
# re-checked every FM_WATCHDOG_SWITCH_RECHECK seconds (default 1800) instead of
# sleeping through a long reset, so whichever account frees up first is used.
# The old harness exiting is what releases state/.lock; the fresh session
# reclaims it through its own session start. Without the file, behavior is
# unchanged.
#
# Presence gate: config/primary-continuity. Per captain decision 2026-09-01
# (report 11.4 open question 5), the watchdog runs ALWAYS ON, not just during
# a nightwatch posture - this deliberately INVERTS the repo's usual
# presence-enables convention for a config/* flag (compare config/calm,
# config/trace-context, config/upstream-autosync, all presence-enables). Here,
# presence of config/primary-continuity OPTS OUT (disables); its absence
# leaves the watchdog enabled. This polarity is intentional and documented
# here and in docs/configuration.md - do not "fix" it to match the other
# flags without a captain decision, since flipping it would silently disable
# the always-on default this section implements.
#
# Safety, non-negotiable:
#   - Only ever acts on the VERIFIED primary pane: refuses to arm when
#     discover_supervisor_target cannot identify the primary's own pane,
#     exactly like the afk daemon's refuse-to-arm rule. Never targets a
#     worker/crewmate pane - there is no worker-targeting code path here at
#     all.
#   - Restart authority is scoped strictly to the usage-limit/high-context
#     condition detected in step 1-2 above. This script has no merge,
#     credential, or destructive-action capability, and no other trigger path
#     reaches fm_watchdog_restart_primary.
#
# Usage:
#   fm-primary-watchdog.sh run        Run the poll/sleep loop in the
#                                      foreground until killed. Normally
#                                      reached through `arm`, not run bare.
#   fm-primary-watchdog.sh arm        Idempotent always-on arming: attach to a
#                                      live loop for this home or start one
#                                      detached (setsid) and verify it came
#                                      up. Called best-effort from
#                                      bin/fm-watch-arm.sh so the watchdog
#                                      rides the same Stop-hook auto-arm chain
#                                      that keeps the watcher alive
#                                      (bin/fm-claude-stop-autoarm.sh),
#                                      independent of /afk state - the
#                                      captain's 2026-09-01 always-on
#                                      decision.
#   fm-primary-watchdog.sh cycle      Run exactly one detect-or-idle pass and
#                                      exit; used by tests and by callers that
#                                      want to drive the loop externally.
#   fm-primary-watchdog.sh enabled    Print "1" and exit 0 if the presence
#                                      gate allows arming, "0" and exit 1
#                                      otherwise.
#
# Operator-tunable env knobs (poll interval, cooldown, stow window, dead
# confirmations) are owned by docs/configuration.md "Primary continuity
# watchdog" and its environment-variable listing.
# Test seams: FM_WATCHDOG_POLL_INTERVAL (loop cadence, default 60s),
# FM_WATCHDOG_RESET_JITTER (default 30s), FM_WATCHDOG_STOW_WINDOW (default
# 1800s), FM_WATCHDOG_SWITCH_STOW_WINDOW (default 60s),
# FM_WATCHDOG_SWITCH_STOW_INTERVAL (default 5s), FM_WATCHDOG_LAUNCH_CMD
# (overrides the fresh-session launch command, default "claude
# --dangerously-skip-permissions" with optional remote-control registration and
# no --resume/--continue flag ever appended),
# FM_WATCHDOG_NOW (epoch seconds override for reset-wait math),
# FM_WATCHDOG_QUOTA_JSON (path to a canned quota-axi --json response instead
# of shelling out, for deterministic tests).
set -u

FM_WATCHDOG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$FM_WATCHDOG_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
FM_WATCHDOG_STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
FM_WATCHDOG_CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-supervisor-target-lib.sh
. "$FM_WATCHDOG_DIR/fm-supervisor-target-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$FM_WATCHDOG_DIR/fm-backend.sh"
# shellcheck source=bin/fm-operational-input.sh
. "$FM_WATCHDOG_DIR/fm-operational-input.sh"
# shellcheck source=bin/fm-composer-lib.sh
. "$FM_WATCHDOG_DIR/fm-composer-lib.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$FM_WATCHDOG_DIR/fm-worker-account-lib.sh"

log() { printf '[fm-primary-watchdog] %s\n' "$*" >&2; }

# fm_watchdog_write_state <dest-path> <content>: atomically write a state file
# with mode 0600 so no partial write or ambient-umask exposure occurs.
fm_watchdog_write_state() {  # <dest> <content>
  local dest=$1 content=$2 dir tmp
  dir=$(dirname -- "$dest")
  mkdir -p "$dir" 2>/dev/null || return 1
  tmp=$(mktemp "$dir/.fm-watchdog-tmp.XXXXXX" 2>/dev/null) || return 1
  if chmod 600 "$tmp" 2>/dev/null && printf '%s\n' "$content" >"$tmp" 2>/dev/null && mv -f "$tmp" "$dest" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

# fm_watchdog_enabled: the presence gate described in the header comment
# above. Presence of config/primary-continuity opts OUT; absence leaves the
# always-on default enabled.
# FM_WATCHDOG_DISABLE=1 is a process-scoped test seam so suites that exercise
# the arm chain (tests/fm-watch-arm.test.sh) never spawn a real detached loop;
# operators use the durable config flag, not this env.
fm_watchdog_enabled() {
  [ "${FM_WATCHDOG_DISABLE:-0}" != 1 ] || return 1
  [ ! -e "$FM_WATCHDOG_CONFIG/primary-continuity" ]
}

# fm_watchdog_verified_target: resolve and print "target backend". Returns 1
# (refuse to arm, nothing printed) when the primary's own pane cannot be
# identified at all - the afk daemon's refuse-to-arm-when-unverifiable rule
# (bin/fm-supervise-daemon.sh's startup discovery via
# discover_supervisor_target). Returns 2 when the identity IS known but the
# pane does not currently resolve: that is the harness-gone condition, still
# printed so the caller can act on it. The backend comes from
# discover_supervisor_backend so an FM_SUPERVISOR_BACKEND exported alongside
# FM_SUPERVISOR_TARGET by the daemon is honored rather than re-detected from
# this process's own environment.
fm_watchdog_verified_target() {
  local target backend
  target=$(discover_supervisor_target) || {
    log "refusing to arm: cannot identify the primary's own pane"
    return 1
  }
  backend=$(discover_supervisor_backend 2>/dev/null || true)
  [ -n "$backend" ] || backend=tmux
  printf '%s %s\n' "$target" "$backend"
  fm_backend_target_exists "$backend" "$target" || {
    log "verified target does not currently resolve (target=$target backend=$backend)"
    return 2
  }
}

# Known rendered-output phrasing for Claude Code's usage-limit notice. This is
# a harness-dependent check per firstmate-coding-guidelines "Harness-dependent
# checks": it must be verified against the real harness, not assumed from this
# comment. FM_WATCHDOG_LIMIT_SIGNATURE overrides it for tests and for a future
# harness whose wording differs; keep this default narrow (specific phrases)
# rather than a broad word like "limit" that could false-positive on ordinary
# conversation text.
# The stow request is deliberately prose, not a bare "/stow": every injection
# here goes through the operational-input envelope, and a marker-prefixed line
# reaches the harness as chat rather than as a parser command (bin/fm-send.sh
# header), so a leading slash would never invoke the skill.
FM_WATCHDOG_STOW_REQUEST=${FM_WATCHDOG_STOW_REQUEST:-"run the /stow skill now to checkpoint durable state; this session is about to be restarted for context"}
FM_WATCHDOG_SWITCH_STOW_REQUEST=${FM_WATCHDOG_SWITCH_STOW_REQUEST:-"run the /stow skill now to checkpoint durable state; this session is about to be restarted on another account"}

FM_WATCHDOG_TRANSCRIPT_PIN="$FM_WATCHDOG_STATE/.primary-watchdog.transcript"
FM_WATCHDOG_REPIN_MARKER="$FM_WATCHDOG_STATE/.primary-watchdog.repin-after"

FM_WATCHDOG_LIMIT_SIGNATURE_DEFAULT='usage limit reached|5-hour limit reached|limit reached.*resets|hit your (5-hour|weekly|usage) limit'

# fm_watchdog_liveness_target: the target form the backend's liveness readers
# (fm_backend_agent_state / fm_backend_busy_state) accept. discover_supervisor_
# target pins a tmux pane as a bare pane id ("%12"), which the tmux adapter
# rejects as unreadable, so resolve it to the session:window that adapter reads.
# A session:window target is only accepted when that window holds exactly the
# pinned pane: a window with a split redirects every read to whichever pane is
# active (bin/fm-supervisor-target-lib.sh, the 2026-08-26 inject wedge), so an
# ambiguous window is reported unresolvable and every caller refuses to act.
# A window target supplied directly (FM_SUPERVISOR_TARGET=firstmate:main) is
# redirectable the same way, so it gets the same exactly-one-pane check, and a
# target naming a pane index (session:window.0) is resolved to its pane id and
# put through that same check rather than passed to a reader that would read
# "main.0" as a window name and report it missing.
# Prints the usable target, or returns 1 when it cannot be resolved.
fm_watchdog_liveness_target() {  # <target> <backend>
  local target=$1 backend=$2 resolved panes pane
  case "$backend" in
    tmux) ;;
    *) printf '%s\n' "$target"; return 0 ;;
  esac
  case "$target" in
    %*|*:*.[0-9]*)
      pane=$(tmux display-message -p -t "$target" '#{pane_id}' 2>/dev/null) || return 1
      resolved=$(tmux display-message -p -t "$target" '#{session_name}:#{window_name}' 2>/dev/null) || return 1
      [ -n "$pane" ] && [ -n "$resolved" ] || return 1
      panes=$(tmux list-panes -t "$resolved" -F '#{pane_id}' 2>/dev/null) || return 1
      [ "$panes" = "$pane" ] || return 1
      printf '%s\n' "$resolved"
      ;;
    *:*)
      panes=$(tmux list-panes -t "$target" -F '#{pane_id}' 2>/dev/null) || return 1
      case "$panes" in ''|*[!%0-9]*) return 1 ;; esac
      printf '%s\n' "$target"
      ;;
    *) return 1 ;;
  esac
}

# fm_watchdog_agent_state: the backend's liveness verdict for the primary,
# read through the normalized liveness target. Prints alive|dead|unknown.
fm_watchdog_agent_state() {  # <target> <backend>
  local live
  live=$(fm_watchdog_liveness_target "$1" "$2") || { printf 'unknown\n'; return 0; }
  fm_backend_agent_alive "$2" "$live" 2>/dev/null || printf 'unknown\n'
}

# fm_watchdog_primary_blocked: 0 with the reason printed on stdout when the
# primary needs the watchdog, 1 (nothing printed) when it looks fine. Reasons:
#   limit        - the pane is alive and renders the usage-limit signature.
#   gone-harness - the pane is alive but its agent process is authoritatively
#                  dead (a crashed/exited harness, the actionable half of
#                  intent requirement 1); a fresh session can be launched right
#                  there, with no quota reset to wait for.
#   gone-pane    - the pane itself no longer resolves. Nothing can be typed
#                  into it, so the caller reports rather than acts.
fm_watchdog_primary_blocked() {  # <target> <backend>
  local target=$1 backend=$2 tail
  fm_backend_target_exists "$backend" "$target" || {
    log "primary target gone (target=$target backend=$backend)"
    printf 'gone-pane\n'
    return 0
  }
  if [ "$(fm_watchdog_agent_state "$target" "$backend")" = dead ]; then
    log "primary harness process gone (target=$target backend=$backend)"
    printf 'gone-harness\n'
    return 0
  fi
  tail=$(fm_backend_capture "$backend" "$target" 40 2>/dev/null) || return 1
  printf '%s' "$tail" | grep -qEi "${FM_WATCHDOG_LIMIT_SIGNATURE:-$FM_WATCHDOG_LIMIT_SIGNATURE_DEFAULT}" || return 1
  printf 'limit\n'
}

# fm_watchdog_epoch_of: epoch seconds for an ISO-8601 resetsAt, on GNU date and
# on BSD/macOS date. The offset-bearing form must be tried FIRST and with its
# colon removed ("+00:00" -> "+0000"), because BSD %z does not accept a
# colon-bearing offset and the offset-less format would otherwise match the
# leading characters and silently reinterpret the timestamp as local time.
fm_watchdog_epoch_of() {  # <iso-8601>
  local raw=$1 base offset epoch
  if [ "$(date -d 2001-02-03T04:05:06Z +%s 2>/dev/null)" = 981173106 ]; then
    epoch=$(date -d "$raw" +%s 2>/dev/null) && [ -n "$epoch" ] && { printf '%s\n' "$epoch"; return 0; }
  fi
  base=${raw%%.*}
  case "$raw" in
    *Z|*z)
      base=${base%[Zz]}
      offset='+0000'
      ;;
    *[+-][0-9][0-9]:[0-9][0-9])
      offset=${raw: -6}
      offset=${offset/:/}
      base=${base%[+-][0-9][0-9]:[0-9][0-9]}
      ;;
    *[+-][0-9][0-9][0-9][0-9])
      offset=${raw: -5}
      base=${base%[+-][0-9][0-9][0-9][0-9]}
      ;;
    *) offset='' ;;
  esac
  if [ -n "$offset" ]; then
    epoch=$(date -j -f '%Y-%m-%dT%H:%M:%S%z' "$base$offset" +%s 2>/dev/null) \
      && [ -n "$epoch" ] && { printf '%s\n' "$epoch"; return 0; }
    return 1
  fi
  epoch=$(date -j -f '%Y-%m-%dT%H:%M:%S' "$base" +%s 2>/dev/null) \
    && [ -n "$epoch" ] && { printf '%s\n' "$epoch"; return 0; }
  return 1
}

# --- account selection (config/primary-accounts) -----------------------------
# Shared by the reset reading below and the opt-in account switch described in
# the header.

# fm_watchdog_primary_accounts: print the entries of config/primary-accounts,
# one per line, and return 0 when the home has opted in to the account switch.
# Each line is `ordinary` or the absolute path of an existing Claude config
# directory, written exactly as config/claude-accounts would hold it. An absent
# file returns 1 silently (no switch, behavior unchanged). A file with fewer
# than two entries, a blank or relative line, a repeated entry, or a control
# character is malformed: it is logged and returns 1, so a bad file never moves
# the primary onto an account nobody declared.
fm_watchdog_primary_accounts() {
  local file="$FM_WATCHDOG_CONFIG/primary-accounts" line root prev count=0 out=''
  local -a roots=()
  [ -e "$file" ] || return 1
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    log "account switch off: config/primary-accounts is not a readable file"
    return 1
  fi
  if LC_ALL=C grep -q '[[:cntrl:]]' "$file" 2>/dev/null; then
    log "account switch off: config/primary-accounts holds a control character"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ordinary|/*) ;;
      *)
        log "account switch off: config/primary-accounts line '$line' is neither ordinary nor an absolute path"
        return 1
        ;;
    esac
    root=$(fm_watchdog_account_root "$line") || {
      log "account switch off: config/primary-accounts entry '$line' could not be resolved"
      return 1
    }
    for prev in "${roots[@]}"; do
      if fm_watchdog_same_root "$root" "$prev"; then
        log "account switch off: config/primary-accounts repeats '$line'"
        return 1
      fi
    done
    roots+=("$root")
    out="$out$line"$'\n'
    count=$((count + 1))
  done <"$file"
  if [ "$count" -lt 2 ]; then
    log "account switch off: config/primary-accounts needs at least two accounts"
    return 1
  fi
  printf '%s' "$out"
}

# fm_watchdog_account_root <entry>: the Claude config root an entry selects;
# `ordinary` is the vendor default $HOME/.claude.
fm_watchdog_account_root() {
  if [ "$1" = ordinary ]; then
    [ -n "${HOME:-}" ] || return 1
    printf '%s\n' "$HOME/.claude"
  else
    printf '%s\n' "$1"
  fi
}

# fm_watchdog_same_root <a> <b>: 0 when two config roots name one directory.
fm_watchdog_same_root() {
  local a b
  a=$(realpath -m -- "$1" 2>/dev/null || printf '%s' "$1")
  b=$(realpath -m -- "$2" 2>/dev/null || printf '%s' "$2")
  [ "$a" = "$b" ]
}

# fm_watchdog_current_account_root: the config root the primary runs on now.
# config/claude-orchestrator-account wins when present (bin/fm-primary-herdr.sh
# launches the primary on it, and a switch rewrites it); else the account the
# last switch recorded; else this process's own CLAUDE_CONFIG_DIR, which the
# Stop-hook arm chain inherits from the primary; else $HOME/.claude.
fm_watchdog_current_account_root() {
  local root='' recorded
  root=$(head -1 "$FM_WATCHDOG_CONFIG/claude-orchestrator-account" 2>/dev/null) || root=
  case "$root" in /*) ;; *) root='' ;; esac
  if [ -z "$root" ]; then
    recorded=$(head -1 "$FM_WATCHDOG_STATE/.primary-watchdog.account" 2>/dev/null) || recorded=
    case "$recorded" in ordinary|/*) root=$(fm_watchdog_account_root "$recorded") ;; esac
  fi
  if [ -z "$root" ]; then
    case ${CLAUDE_CONFIG_DIR:-} in
      /*) root=$CLAUDE_CONFIG_DIR ;;
      *) root="${HOME:-}/.claude" ;;
    esac
  fi
  printf '%s\n' "$root"
}

# fm_watchdog_account_quota_json <entry-or-root>: that account's own quota
# reading, measured under an isolated environment (scrubbing snapshot/profile
# overrides and FM_WORKER_ACCOUNT_CLAUDE_SHED credentials, matching
# bin/fm-cache-ttl-lib.sh). `ordinary` unsets CLAUDE_CONFIG_DIR instead of
# exporting $HOME/.claude. quota-axi can exit nonzero while still printing a
# usable snapshot, so the output is kept when it parses. Returns 1 when nothing
# usable comes back.
fm_watchdog_account_quota_json() {  # <entry-or-root>
  local target=$1 out name
  local -a scrub=(-u QUOTA_AXI_SNAPSHOT -u QUOTA_AXI_CLAUDE_PROFILES -u QUOTA_AXI_CLAUDE_SWAP)
  for name in $FM_WORKER_ACCOUNT_CLAUDE_SHED; do
    scrub+=(-u "$name")
  done
  if [ "$target" = ordinary ]; then
    scrub+=(-u CLAUDE_CONFIG_DIR)
  else
    scrub+=("CLAUDE_CONFIG_DIR=$target")
  fi
  out=$(env "${scrub[@]}" quota-axi --provider claude --profile-only --json 2>/dev/null) || true
  [ -n "$out" ] || return 1
  printf '%s' "$out" | jq -e '.providers' >/dev/null 2>&1 || return 1
  printf '%s\n' "$out"
}

# fm_watchdog_quota_json: the quota reading for the account the primary runs
# on. FM_WATCHDOG_QUOTA_JSON (a canned file) wins for tests; a home with the
# account switch reads the current account explicitly, because after a switch
# this long-lived loop still carries the old account in its own environment;
# any other home keeps the ambient reading it always used.
fm_watchdog_quota_json() {
  if [ -n "${FM_WATCHDOG_QUOTA_JSON:-}" ]; then
    cat "$FM_WATCHDOG_QUOTA_JSON"
    return
  fi
  if fm_watchdog_primary_accounts >/dev/null 2>&1; then
    fm_watchdog_account_quota_json "$(fm_watchdog_current_account_root)"
    return
  fi
  quota-axi --provider claude --json 2>/dev/null
}

# fm_watchdog_window_field <json> <window-id> <field>: one field of one claude
# window, or nothing.
fm_watchdog_window_field() {
  printf '%s' "$1" \
    | jq -r --arg id "$2" --arg f "$3" \
      '[.providers[]? | select(.provider=="claude") | .windows[]? | select(.id==$id) | .[$f]][0] // empty' 2>/dev/null
}

# fm_watchdog_window_used_up <percent>: 0 when a percentRemaining reading says
# the window is used up (zero or below).
fm_watchdog_window_used_up() {
  awk -v p="$1" 'BEGIN { exit !(p != "" && p + 0 == p && p <= 0) }'
}

# fm_watchdog_window_positive <percent>: 0 when a percentRemaining reading is
# numeric and strictly above zero.
fm_watchdog_window_positive() {
  awk -v p="$1" 'BEGIN { exit !(p != "" && p + 0 == p && p > 0) }'
}

# fm_watchdog_blocking_reset_info <json>: prints "<reset-epoch> <quota-state>"
# where <quota-state> is:
#   used_up - at least one of five_hour or seven_day reads percentRemaining <= 0
#             (and the later used-up reset decides the epoch);
#   healthy - neither window is used up and five_hour (plus seven_day when
#             present) reads numeric percentRemaining > 0 (a limit banner in
#             scrollback is stale);
#   unknown - percentages are missing or non-numeric, so the five_hour resetsAt
#             fallback is used without proving the account healthy or blocked.
# Returns 1 when no reset can be read.
fm_watchdog_blocking_reset_info() {  # <json>
  local json=$1 id pct at epoch best='' state=unknown five seven
  for id in five_hour seven_day; do
    pct=$(fm_watchdog_window_field "$json" "$id" percentRemaining)
    fm_watchdog_window_used_up "$pct" || continue
    at=$(fm_watchdog_window_field "$json" "$id" resetsAt)
    [ -n "$at" ] || continue
    epoch=$(fm_watchdog_epoch_of "$at") || continue
    state=used_up
    if [ -z "$best" ] || [ "$epoch" -gt "$best" ]; then
      best=$epoch
    fi
  done
  if [ -z "$best" ]; then
    at=$(fm_watchdog_window_field "$json" five_hour resetsAt)
    [ -n "$at" ] || return 1
    best=$(fm_watchdog_epoch_of "$at") || return 1
    five=$(fm_watchdog_window_field "$json" five_hour percentRemaining)
    seven=$(fm_watchdog_window_field "$json" seven_day percentRemaining)
    if fm_watchdog_window_positive "$five" && { [ -z "$seven" ] || fm_watchdog_window_positive "$seven"; }; then
      state=healthy
    fi
  fi
  [ -n "$best" ] || return 1
  printf '%s %s\n' "$best" "$state"
}

# fm_watchdog_blocking_reset_epoch <json>: the reset epoch that actually ends
# the block (the epoch field of fm_watchdog_blocking_reset_info).
fm_watchdog_blocking_reset_epoch() {  # <json>
  local info
  info=$(fm_watchdog_blocking_reset_info "$1") || return 1
  printf '%s\n' "${info%% *}"
}

# fm_watchdog_reset_wait_info: "<seconds-to-sleep> <reset-epoch> <quota-state>".
# Reads fm_watchdog_quota_json once so fm_watchdog_cycle can tell whether a
# used-up window blocks the current account, or quota reads proven healthy.
fm_watchdog_reset_wait_info() {
  local json info now reset_epoch quota_state wait jitter
  json=$(fm_watchdog_quota_json) || return 1
  [ -n "$json" ] || return 1
  info=$(fm_watchdog_blocking_reset_info "$json") || return 1
  reset_epoch=${info%% *}
  quota_state=${info#* }
  now=${FM_WATCHDOG_NOW:-$(date +%s)}
  jitter=${FM_WATCHDOG_RESET_JITTER:-30}
  wait=$((reset_epoch - now + jitter))
  [ "$wait" -lt 0 ] && wait=0
  printf '%s %s %s\n' "$wait" "$reset_epoch" "$quota_state"
}

# fm_watchdog_reset_wait_seconds: seconds to sleep until the reset that
# actually blocks the primary's account (fm_watchdog_blocking_reset_epoch),
# plus jitter. Prints "<seconds-to-sleep> <reset-epoch>" on stdout - the
# seconds are clamped at 0 for an already-past reset, while the epoch stays
# the unclamped identity of the reset window so a caller can tell one window
# from the next. Returns 1 if no reset can be determined.
fm_watchdog_reset_wait_seconds() {
  local info wait reset_epoch _quota_state
  info=$(fm_watchdog_reset_wait_info) || return 1
  read -r wait reset_epoch _quota_state <<<"$info"
  printf '%s %s\n' "$wait" "$reset_epoch"
}

# fm_watchdog_account_has_room <json>: 0 when an account's reading shows room
# above FM_WATCHDOG_SWITCH_FLOOR percent on its five_hour window and, when
# present, its seven_day window, and quotaSemantics.status (when reported) is
# known or partial. A missing, unmeasured, or non-numeric five_hour reading is
# not room: an account that cannot be measured is never switched onto.
fm_watchdog_account_has_room() {  # <json>
  local json=$1 floor=${FM_WATCHDOG_SWITCH_FLOOR:-10} status five seven
  status=$(printf '%s' "$json" \
    | jq -r '[.providers[]? | select(.provider=="claude") | .quotaSemantics.status // empty][0] // empty' 2>/dev/null)
  case "$status" in
    ''|known|partial) ;;
    *) return 1 ;;
  esac
  five=$(fm_watchdog_window_field "$json" five_hour percentRemaining)
  awk -v p="$five" -v f="$floor" 'BEGIN { exit !(p != "" && p + 0 == p && p > f) }' || return 1
  seven=$(fm_watchdog_window_field "$json" seven_day percentRemaining)
  [ -z "$seven" ] && return 0
  awk -v p="$seven" -v f="$floor" 'BEGIN { exit !(p + 0 == p && p > f) }'
}

# fm_watchdog_pick_switch_account: print the first entry of
# config/primary-accounts, in file order, that is not the current account,
# whose config directory is readable and searchable, and whose own reading has
# room. Returns 1 when the home has not opted in or no account qualifies.
fm_watchdog_pick_switch_account() {
  local accounts entry root current json
  accounts=$(fm_watchdog_primary_accounts) || return 1
  current=$(fm_watchdog_current_account_root)
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    root=$(fm_watchdog_account_root "$entry") || continue
    fm_watchdog_same_root "$root" "$current" && continue
    if [ ! -d "$root" ] || [ ! -r "$root" ] || [ ! -x "$root" ]; then
      log "account switch: skipping $entry, its config directory is not readable and searchable"
      continue
    fi
    json=$(fm_watchdog_account_quota_json "$entry") || {
      log "account switch: skipping $entry, its quota could not be measured"
      continue
    }
    if fm_watchdog_account_has_room "$json"; then
      printf '%s\n' "$entry"
      return 0
    fi
    log "account switch: skipping $entry, it has no room left"
  done <<EOF
$accounts
EOF
  return 1
}

# fm_watchdog_switch_due / fm_watchdog_switch_defer / fm_watchdog_switch_clear:
# while no other account has room, the choice is re-checked every
# FM_WATCHDOG_SWITCH_RECHECK seconds rather than on every poll, so a blocked
# primary does not cost a quota reading per account per minute. The marker is
# cleared as soon as the primary reads as unblocked.
fm_watchdog_switch_due() {
  local next now
  next=$(cat "$FM_WATCHDOG_STATE/.watchdog-switch-next" 2>/dev/null)
  case "$next" in ''|*[!0-9]*) return 0 ;; esac
  now=${FM_WATCHDOG_NOW:-$(date +%s)}
  [ "$now" -ge "$next" ]
}

fm_watchdog_switch_defer() {
  local now
  now=${FM_WATCHDOG_NOW:-$(date +%s)}
  fm_watchdog_write_state "$FM_WATCHDOG_STATE/.watchdog-switch-next" \
    "$((now + ${FM_WATCHDOG_SWITCH_RECHECK:-1800}))" || true
}

fm_watchdog_switch_clear() {
  rm -f "$FM_WATCHDOG_STATE/.watchdog-switch-next" 2>/dev/null || true
}

# fm_watchdog_record_account <entry>: remember the account the primary now runs
# on, and keep config/claude-orchestrator-account in step when the home has
# one, so the next boot launch (bin/fm-primary-herdr.sh) and the worker cap on
# the orchestrator's account both follow the switch. Switching to `ordinary`
# removes config/claude-orchestrator-account (and records a managed marker)
# instead of writing $HOME/.claude, so boot launches keep CLAUDE_CONFIG_DIR
# unset; switching back to a path entry restores the file. All writes are atomic
# with mode 0600.
fm_watchdog_record_account() {  # <entry>
  local entry=$1 file managed="$FM_WATCHDOG_STATE/.primary-watchdog.orchestrator-managed"
  fm_watchdog_write_state "$FM_WATCHDOG_STATE/.primary-watchdog.account" "$entry" || return 1
  file="$FM_WATCHDOG_CONFIG/claude-orchestrator-account"
  if [ "$entry" = ordinary ]; then
    [ -f "$file" ] || return 0
    fm_watchdog_write_state "$managed" "1" || {
      log "account switch: could not record orchestrator-managed marker before removing config/claude-orchestrator-account"
      return 1
    }
    rm -f "$file" 2>/dev/null || {
      log "account switch: could not remove config/claude-orchestrator-account for ordinary"
      return 1
    }
    return 0
  fi
  [ -f "$file" ] || [ -e "$managed" ] || return 0
  fm_watchdog_write_state "$file" "$entry" || {
    log "account switch: could not rewrite config/claude-orchestrator-account"
    return 1
  }
  rm -f "$managed" 2>/dev/null || true
}

# fm_watchdog_launch_command [entry]: the fresh-session launch line. It starts
# from FM_WATCHDOG_LAUNCH_CMD (default "claude"). With the default command it
# adds the same `--dangerously-skip-permissions` flag bin/fm-primary-herdr.sh
# uses at boot (so Claude does not stall at a permission/plan prompt), and when
# config/claude-remote-control holds `on`, it adds the same
# `--remote-control firstmate-primary` registration bin/fm-primary-herdr.sh
# gives the primary, so a relaunched primary stays visible in the Claude app.
# With an account entry, it sheds FM_WORKER_ACCOUNT_CLAUDE_SHED credentials and
# runs on that account: a path is passed as CLAUDE_CONFIG_DIR for this one
# command, and `ordinary` unsets the variable (Claude reads
# $CLAUDE_CONFIG_DIR/.claude.json whenever it is set, so ordinary must mean
# unset, not $HOME/.claude), overriding whatever account the pane's shell
# exported.
fm_watchdog_launch_command() {  # [entry]
  local entry=${1:-} cmd rc_file rc shed
  cmd=${FM_WATCHDOG_LAUNCH_CMD:-claude}
  if [ -z "${FM_WATCHDOG_LAUNCH_CMD:-}" ]; then
    cmd="$cmd --dangerously-skip-permissions"
    rc_file="$FM_WATCHDOG_CONFIG/claude-remote-control"
    if [ -e "$rc_file" ]; then
      if [ ! -f "$rc_file" ] || [ ! -r "$rc_file" ]; then
        log "warning: config/claude-remote-control is not a readable file; launching without --remote-control"
      else
        rc=$(tr -d '[:space:]' 2>/dev/null <"$rc_file") || rc=
        case "$rc" in
          on) cmd="$cmd --remote-control firstmate-primary" ;;
          off) ;;
          *) log "warning: config/claude-remote-control holds '$rc' (expected on or off); launching without --remote-control" ;;
        esac
      fi
    fi
  fi
  case "$entry" in
    '') ;;
    ordinary)
      shed=$(fm_worker_account_claude_shed)
      cmd="$shed -u CLAUDE_CONFIG_DIR $cmd"
      ;;
    *)
      shed=$(fm_worker_account_claude_shed)
      cmd="$shed CLAUDE_CONFIG_DIR=$(printf '%q' "$entry") $cmd"
      ;;
  esac
  printf '%s\n' "$cmd"
}

# fm_watchdog_relaunch_account: the entry a relaunch should use. With the
# account switch on, a relaunch stays on the account recorded by the last
# switch, so a crash after a switch does not fall back to the account the
# pane's shell exported at boot. Prints nothing otherwise (launch unchanged).
fm_watchdog_relaunch_account() {
  local recorded
  fm_watchdog_primary_accounts >/dev/null 2>&1 || return 0
  recorded=$(head -1 "$FM_WATCHDOG_STATE/.primary-watchdog.account" 2>/dev/null) || recorded=
  case "$recorded" in ordinary|/*) printf '%s\n' "$recorded" ;; esac
}

# fm_watchdog_pane_busy: the daemon's pane_is_busy guard
# (bin/fm-supervise-daemon.sh), repeated here because fm_backend_busy_state is
# hardcoded to `unknown` on tmux and the rendered-tail match is the only real
# busy evidence there. It fails CLOSED: an unidentifiable harness (no busy-line
# pattern exists for it) or a failed capture reports BUSY, because this guard
# is what stands between an injection or an /exit and a live captain turn, and
# absence of evidence is not evidence of an idle pane.
# fm_watchdog_harness_unknown_escalate: an unidentifiable harness makes the
# busy guard report busy forever, which silently disables every action this
# watchdog exists to take (a loop armed from a plain shell has no harness
# marker and no claude ancestor, so the condition is permanent, not transient).
# The inaction is deliberate - the guard must fail closed - but it is surfaced
# once per condition instead of repeating every poll, and the marker is removed
# as soon as a harness resolves again.
fm_watchdog_harness_unknown_escalate() {
  local marker="$FM_WATCHDOG_STATE/.watchdog-harness-unknown"
  if [ ! -e "$marker" ]; then
    log "ESCALATION: the primary's harness cannot be identified from this watchdog process, so the busy guard reports busy on every poll and NO nudge, stow or restart will ever run. Re-arm the watchdog from inside the primary session (bin/fm-watch-arm.sh run by the Stop-hook chain) or set the harness marker in its environment."
    mkdir -p "$FM_WATCHDOG_STATE" 2>/dev/null || return 0
    : >"$marker" 2>/dev/null || true
  fi
  return 0
}

fm_watchdog_pane_busy() {  # <target> <backend>
  local target=$1 backend=$2 native harness tail40
  native=$(fm_backend_busy_state "$backend" "$target" 2>/dev/null)
  [ "$native" = busy ] && return 0
  harness=$("$FM_WATCHDOG_DIR/fm-harness.sh" 2>/dev/null || printf 'unknown')
  case "${harness:-unknown}" in
    unknown|'')
      fm_watchdog_harness_unknown_escalate
      return 0
      ;;
  esac
  rm -f "$FM_WATCHDOG_STATE/.watchdog-harness-unknown" 2>/dev/null || true
  tail40=$(fm_backend_capture "$backend" "$target" 40 2>/dev/null) || {
    log "treating the primary pane as busy: pane capture failed, so idleness is unproven"
    return 0
  }
  printf '%s' "$tail40" | grep -v '^[[:space:]]*$' | tail -12 \
    | fm_busy_lines_match "$harness"
}

# fm_watchdog_inject: repeats inject_msg's (bin/fm-supervise-daemon.sh)
# busy-guard, composer-guard, and verified-submit steps WITHOUT its
# afk_active() gate, because this watchdog must be able to inject regardless
# of away-mode state. Returns 2 when a guard DEFERRED (the pane must not be
# touched at all) and 1 when a submit was attempted and failed, so a caller can
# tell "do not act on this pane" from "the message did not land".
fm_watchdog_inject() {  # <target> <backend> <message>
  local target=$1 backend=$2 msg=$3 encoded verdict retries sleep_s composer
  fm_backend_target_exists "$backend" "$target" || return 1
  if fm_watchdog_pane_busy "$target" "$backend"; then
    log "inject deferred: primary pane busy"
    return 2
  fi
  composer=$(fm_backend_composer_state "$backend" "$target" 2>/dev/null)
  if [ "$composer" != empty ]; then
    log "inject deferred: primary composer not confirmed-empty (state=${composer:-unknown})"
    return 2
  fi
  fm_operational_input_encode away-supervisor "$msg" encoded || return 1
  retries=${FM_INJECT_CONFIRM_RETRIES:-3}
  sleep_s=${FM_INJECT_CONFIRM_SLEEP:-2}
  verdict=$(fm_backend_send_text_submit "$backend" "$target" "$encoded" "$retries" "$sleep_s" "$sleep_s")
  [ "$verdict" = empty ]
}

# fm_watchdog_primary_transcript / fm_watchdog_pin_primary_transcript: the
# primary session's own transcript identity. bin/fm-context-usage.sh with no
# argument reads the most recently modified transcript for this home, which is
# NOT necessarily the primary: a limit-blocked primary stops appending, so any
# other session started in the same home overtakes it and its smaller context
# would be reported as the primary's band. Arming happens from inside the
# primary's own session (the Stop-hook chain), so the newest transcript at arm
# time is the primary's; it is pinned there and passed explicitly here. The
# project directory is resolved the way bin/fm-context-usage.sh resolves its own
# auto-pick, under ${CLAUDE_CONFIG_DIR:-$HOME/.claude}: a primary launched with
# CLAUDE_CONFIG_DIR writes no transcripts at all under $HOME/.claude, so reading
# that store would pin some other session's stale reading. After this watchdog
# launches a fresh session itself the pin is dropped and a re-pin-after epoch
# recorded, so the loop re-pins on its own once the new session has written a
# transcript newer than that launch - without the pin ever silently reverting
# to "whichever session wrote last".
# FM_WATCHDOG_TRANSCRIPT overrides the pin for tests.
fm_watchdog_primary_transcript() {
  local pinned=${FM_WATCHDOG_TRANSCRIPT:-}
  [ -n "$pinned" ] || pinned=$(cat "$FM_WATCHDOG_TRANSCRIPT_PIN" 2>/dev/null)
  if { [ -z "$pinned" ] || [ ! -f "$pinned" ]; } && [ -e "$FM_WATCHDOG_REPIN_MARKER" ]; then
    fm_watchdog_pin_primary_transcript || return 1
    pinned=$(cat "$FM_WATCHDOG_TRANSCRIPT_PIN" 2>/dev/null)
  fi
  [ -n "$pinned" ] && [ -f "$pinned" ] || return 1
  printf '%s\n' "$pinned"
}

fm_watchdog_pin_primary_transcript() {
  local config_dir munged proj newest epoch after
  if fm_watchdog_primary_accounts >/dev/null 2>&1; then
    # After an account switch this loop's own environment still names the old
    # account; the primary now writes under the account it was switched to.
    config_dir=$(fm_watchdog_current_account_root)
  else
    case ${CLAUDE_CONFIG_DIR:-} in
      '') config_dir="${HOME:-}/.claude" ;;
      /*) config_dir="$CLAUDE_CONFIG_DIR" ;;
      *) return 1 ;;
    esac
  fi
  munged=$(printf '%s' "$FM_HOME" | tr -c 'a-zA-Z0-9' '-')
  proj="$config_dir/projects/$munged"
  [ -d "$proj" ] || return 1
  after=$(cat "$FM_WATCHDOG_REPIN_MARKER" 2>/dev/null)
  case "$after" in ''|*[!0-9]*) after=0 ;; esac
  newest=$(find "$proj" -maxdepth 1 -name '*.jsonl' -printf '%T@ %p\n' 2>/dev/null \
    | sort -rn | head -1)
  [ -n "$newest" ] || return 1
  epoch=${newest%% *}
  epoch=${epoch%%.*}
  newest=${newest#* }
  case "$epoch" in ''|*[!0-9]*) return 1 ;; esac
  [ "$epoch" -ge "$after" ] || return 1
  fm_watchdog_write_state "$FM_WATCHDOG_TRANSCRIPT_PIN" "$newest" || return 1
  rm -f "$FM_WATCHDOG_REPIN_MARKER" 2>/dev/null || true
}

# fm_watchdog_context_band: prints the band word (ok|warn|restart) for the
# primary's own FM_HOME, via bin/fm-context-usage.sh (the designated
# real-usage source, CLAUDE.md "Context monitoring").
fm_watchdog_context_band() {
  local out band transcript
  transcript=$(fm_watchdog_primary_transcript) || {
    log "no pinned primary transcript; refusing to read some other session's context"
    return 1
  }
  out=$(FM_HOME="$FM_HOME" "$FM_WATCHDOG_DIR/fm-context-usage.sh" "$transcript" 2>/dev/null) || return 1
  band=$(printf '%s' "$out" | grep -oE 'band=[a-z]+' | head -1 | cut -d= -f2)
  case "$band" in
    ok|warn|restart) printf '%s\n' "$band" ;;
    *) return 1 ;;
  esac
}

# fm_watchdog_wait_for_stow: poll up to FM_WATCHDOG_STOW_WINDOW seconds
# (default 1800 - a safety fallback for a pass that never reaches its stamp)
# for evidence the injected /stow turn completed (state/.stow-last-run, the
# marker bin/fm-stow-cascade.sh writes once a pass's own sweep is complete and
# the skill-driven cascade has sent every secondmate request and finished its
# local actions - never waiting for each secondmate to run its own /stow -
# newer than the injection time). Returns 0 on evidence
# found, 1 on timeout - a timeout is NOT an error to the caller: report 11.4
# open question 6 (captain-accepted) says proceed to restart anyway.
fm_watchdog_wait_for_stow() {  # <injected-at-epoch> [window-seconds] [interval-seconds]
  local injected_at=$1 window=${2:-${FM_WATCHDOG_STOW_WINDOW:-1800}} interval=${3:-15} waited=0 marker step mtime
  case "$window" in ''|*[!0-9]*) return 1 ;; esac
  case "$interval" in ''|*[!0-9]*) interval=15 ;; esac
  [ "$window" -gt 0 ] || return 1
  [ "$interval" -gt 0 ] || interval=1
  marker="$FM_WATCHDOG_STATE/.stow-last-run"
  while [ "$waited" -lt "$window" ]; do
    if [ -e "$marker" ]; then
      mtime=$(stat -c %Y "$marker" 2>/dev/null || stat -f %m "$marker" 2>/dev/null)
      [ -n "$mtime" ] && [ "$mtime" -ge "$injected_at" ] && return 0
    fi
    step=$interval
    [ "$((waited + step))" -le "$window" ] || step=$((window - waited))
    sleep "$step"
    waited=$((waited + step))
  done
  if [ -e "$marker" ]; then
    mtime=$(stat -c %Y "$marker" 2>/dev/null || stat -f %m "$marker" 2>/dev/null)
    [ -n "$mtime" ] && [ "$mtime" -ge "$injected_at" ] && return 0
  fi
  return 1
}

# fm_watchdog_restart_primary: exits the old harness process (its own graceful
# exit command typed via the verified-submit primitive; kill only after
# FM_WATCHDOG_EXIT_TIMEOUT seconds if the pane is still occupied) and launches
# a FRESH session in the same pane. Never passes --resume/--continue. There is
# no task-id/meta record for the primary (bin/fm-control.sh is worker-scoped),
# so this drives the pane directly rather than through that script. An
# optional account entry (from config/primary-accounts) launches the fresh
# session on that account; see fm_watchdog_launch_command.
fm_watchdog_restart_primary() {  # <target> <backend> [account-entry]
  local target=$1 backend=$2 entry=${3:-} launch_cmd exit_cmd waited timeout
  launch_cmd=$(fm_watchdog_launch_command "$entry")
  case " $launch_cmd " in
    *' --resume '*|*' --continue '*)
      log "refusing to restart: launch command must never include --resume/--continue"
      return 1
      ;;
  esac
  exit_cmd=${FM_WATCHDOG_EXIT_CMD:-/exit}
  fm_backend_target_exists "$backend" "$target" || {
    log "refusing to restart: target does not resolve (target=$target backend=$backend)"
    return 1
  }
  fm_watchdog_liveness_target "$target" "$backend" >/dev/null || {
    log "refusing to restart: liveness verdict unreadable for this target, so the old harness could never be confirmed exited (target=$target backend=$backend)"
    return 1
  }
  fm_backend_send_text_submit "$backend" "$target" "$exit_cmd" 3 2 2 >/dev/null 2>&1
  timeout=${FM_WATCHDOG_EXIT_TIMEOUT:-30}
  waited=0
  while [ "$waited" -lt "$timeout" ] && [ "$(fm_watchdog_agent_state "$target" "$backend")" != dead ]; do
    sleep 2
    waited=$((waited + 2))
  done
  if [ "$(fm_watchdog_agent_state "$target" "$backend")" != dead ]; then
    fm_backend_send_key "$backend" "$target" C-c >/dev/null 2>&1
    sleep "${FM_WATCHDOG_EXIT_SETTLE:-2}"
    if [ "$(fm_watchdog_agent_state "$target" "$backend")" != dead ]; then
      log "old harness not confirmed exited; refusing to type the launch command into a possibly live session"
      return 1
    fi
  fi
  fm_watchdog_launch_primary "$target" "$backend" "$entry"
}

# fm_watchdog_launch_primary: launch a FRESH session in the pane, with no old
# harness to exit first (the crashed-harness path). Same never-resume rule.
# With no account entry and the account switch on, it relaunches on the account
# the last switch recorded (fm_watchdog_relaunch_account).
fm_watchdog_launch_primary() {  # <target> <backend> [account-entry]
  local target=$1 backend=$2 entry=${3:-} launch_cmd verdict
  [ -n "$entry" ] || entry=$(fm_watchdog_relaunch_account)
  launch_cmd=$(fm_watchdog_launch_command "$entry")
  case " $launch_cmd " in
    *' --resume '*|*' --continue '*)
      log "refusing to launch: launch command must never include --resume/--continue"
      return 1
      ;;
  esac
  fm_backend_target_exists "$backend" "$target" || {
    log "refusing to launch: target does not resolve (target=$target backend=$backend)"
    return 1
  }
  log "launching a fresh primary session (target=$target backend=$backend)"
  verdict=$(fm_backend_send_text_submit "$backend" "$target" "$launch_cmd" 3 2 2 2>/dev/null)
  if [ "$verdict" != empty ]; then
    log "launch submit failed (verdict=${verdict:-unknown} target=$target backend=$backend)"
    return 1
  fi
  rm -f "$FM_WATCHDOG_TRANSCRIPT_PIN" 2>/dev/null || true
  fm_watchdog_write_state "$FM_WATCHDOG_REPIN_MARKER" "${FM_WATCHDOG_NOW:-$(date +%s)}" || true
}

# fm_watchdog_model_free_save <target-entry> [stow-reason]: persist in-flight
# records without invoking a model turn by running
# bin/fm-precompact-checkpoint.sh (wake queue, open decisions, in-flight tasks)
# and logging the switch context. Always returns 0 so a save error never blocks
# or loops the account switch.
fm_watchdog_model_free_save() {  # <target-entry> [stow-reason]
  local entry=$1 stow_reason=${2:-stow-unavailable}
  local from_root to_root checkpoint_script=""
  from_root=$(fm_watchdog_current_account_root)
  to_root=$(fm_watchdog_account_root "$entry")

  if [ -x "$FM_WATCHDOG_DIR/fm-precompact-checkpoint.sh" ]; then
    checkpoint_script="$FM_WATCHDOG_DIR/fm-precompact-checkpoint.sh"
  elif [ -x "$FM_ROOT/bin/fm-precompact-checkpoint.sh" ]; then
    checkpoint_script="$FM_ROOT/bin/fm-precompact-checkpoint.sh"
  fi

  if [ -n "$checkpoint_script" ]; then
    if FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$FM_WATCHDOG_STATE" FM_ROOT_OVERRIDE="$FM_ROOT" \
      "$checkpoint_script" >/dev/null 2>&1; then
      log "account switch: model-free checkpoint saved (reason=$stow_reason from=$from_root to=$to_root)"
    else
      log "account switch: precompact checkpoint helper failed (reason=$stow_reason from=$from_root to=$to_root); proceeding to restart anyway"
    fi
  else
    log "account switch: precompact checkpoint helper unavailable (reason=$stow_reason from=$from_root to=$to_root); proceeding to restart anyway"
  fi
  return 0
}

# fm_watchdog_save_before_switch <target> <backend> <account-entry>: save state
# before an account-switch restart. Tries a guarded /stow injection first with
# a short bounded wait (FM_WATCHDOG_SWITCH_STOW_WINDOW, default 60s) in case
# the session can still run a turn. Returns 2 only when a busy or pending-input
# guard defers so a live captain turn is never exited; otherwise falls back to
# fm_watchdog_model_free_save and returns 0 so the switch is never blocked or
# looped.
fm_watchdog_save_before_switch() {  # <target> <backend> <account-entry>
  local target=$1 backend=$2 entry=$3 window interval composer injected_at rc
  window=${FM_WATCHDOG_SWITCH_STOW_WINDOW:-60}
  interval=${FM_WATCHDOG_SWITCH_STOW_INTERVAL:-5}
  case "$window" in ''|*[!0-9]*) window=60 ;; esac
  case "$interval" in ''|*[!0-9]*) interval=5 ;; esac
  if [ "$window" -gt 0 ]; then
    composer=$(fm_backend_composer_state "$backend" "$target" 2>/dev/null)
    case "$composer" in
      pending)
        log "deferring the switch: primary composer has pending input"
        return 2
        ;;
      empty)
        injected_at=$(date +%s)
        fm_watchdog_inject "$target" "$backend" "$FM_WATCHDOG_SWITCH_STOW_REQUEST"
        rc=$?
        case "$rc" in
          0)
            if fm_watchdog_wait_for_stow "$injected_at" "$window" "$interval"; then
              log "account switch: /stow completed before switch"
              return 0
            fi
            log "account switch: /stow did not complete within ${window}s; running model-free save"
            fm_watchdog_model_free_save "$entry" "stow-timeout"
            return 0
            ;;
          2)
            log "deferring the switch: stow inject guard deferred, so the pane must not be exited"
            return 2
            ;;
          *)
            log "account switch: /stow injection failed; running model-free save"
            fm_watchdog_model_free_save "$entry" "stow-inject-failed"
            return 0
            ;;
        esac
        ;;
      *)
        log "account switch: primary composer not empty (state=${composer:-unknown}); running model-free save instead of /stow"
        fm_watchdog_model_free_save "$entry" "composer-${composer:-unknown}"
        return 0
        ;;
    esac
  fi
  log "account switch: stow wait disabled (window=0); running model-free save"
  fm_watchdog_model_free_save "$entry" "stow-skipped"
  return 0
}

# fm_watchdog_switch_account: move a limit-blocked primary onto another
# account (see "Account switch" in the header). Before exiting the old harness,
# saves state via fm_watchdog_save_before_switch (/stow with a short bounded
# wait where the session can run it, else a model-free checkpoint save). A busy
# pane or pending composer defers (returns 2) so a session that has started
# working again or has unsent captain input is never exited. On a confirmed
# relaunch the new account is recorded.
fm_watchdog_switch_account() {  # <target> <backend> <account-entry>
  local target=$1 backend=$2 entry=$3 save_rc
  fm_watchdog_liveness_target "$target" "$backend" >/dev/null || {
    log "abandoning the switch: liveness verdict unreadable for this target (target=$target backend=$backend)"
    return 1
  }
  if fm_watchdog_pane_busy "$target" "$backend"; then
    log "deferring the switch: the primary pane reads as busy"
    return 2
  fi
  fm_watchdog_save_before_switch "$target" "$backend" "$entry"
  save_rc=$?
  if [ "$save_rc" -eq 2 ]; then
    return 2
  fi
  if fm_watchdog_pane_busy "$target" "$backend"; then
    log "deferring the switch: the primary pane reads as busy after save"
    return 2
  fi
  log "switching the primary to account $entry (target=$target backend=$backend)"
  fm_watchdog_restart_primary "$target" "$backend" "$entry" || return 1
  fm_watchdog_record_account "$entry" || log "account switch: launched on $entry but could not record it"
  return 0
}

# fm_watchdog_try_switch: the account-switch branch of a limit-blocked cycle.
# Requires a confirmed used-up window on the current account (quota_state=used_up)
# so a stale limit banner left in scrollback never switches a healthy primary.
# Returns 0 when it handled the pass (switched, deferred, or chose to wait for
# the next re-check), 1 when the caller should fall through to waiting for the
# reset as before, and 3 when a switch was attempted and failed (cooldown is
# recorded only on actual switch attempts, never on busy/pending deferrals).
fm_watchdog_try_switch() {  # <target> <backend> <wait-seconds> <quota-state>
  local target=$1 backend=$2 wait=$3 quota_state=${4:-unknown} entry rc
  fm_watchdog_primary_accounts >/dev/null 2>&1 || return 1
  if [ "$quota_state" != used_up ]; then
    log "account switch: current account has no used-up window (state=$quota_state); skipping switch"
    return 1
  fi
  [ "$wait" -gt "${FM_WATCHDOG_SWITCH_MIN_WAIT:-1800}" ] || {
    log "account switch: reset is ${wait}s away, close enough to wait for it"
    return 1
  }
  if entry=$(fm_watchdog_pick_switch_account); then
    fm_watchdog_switch_account "$target" "$backend" "$entry"
    rc=$?
    case $rc in
      0)
        fm_watchdog_record_action
        fm_watchdog_switch_clear
        return 0
        ;;
      2) return 0 ;;
      *)
        fm_watchdog_record_action
        return 3
        ;;
    esac
  fi
  fm_watchdog_switch_defer
  if [ "$wait" -gt "${FM_WATCHDOG_SWITCH_RECHECK:-1800}" ]; then
    log "account switch: no other account has room; re-checking in ${FM_WATCHDOG_SWITCH_RECHECK:-1800}s"
    return 0
  fi
  return 1
}

# fm_watchdog_handle_reset: the reset-time branch (context band -> nudge or
# stow -> restart). Exposed separately from fm_watchdog_cycle for testing.
fm_watchdog_handle_reset() {  # <target> <backend>
  local target=$1 backend=$2 band injected_at
  fm_watchdog_liveness_target "$target" "$backend" >/dev/null || {
    log "abandoning the pass: liveness verdict unreadable for this target, so a restart could never be confirmed (target=$target backend=$backend)"
    return 1
  }
  band=$(fm_watchdog_context_band) || {
    band=ok
    log "context band unreadable; treating as band=ok (nudge only)"
  }
  case "$band" in
    warn|restart)
      injected_at=$(date +%s)
      fm_watchdog_inject "$target" "$backend" "$FM_WATCHDOG_STOW_REQUEST"
      case $? in
        0) fm_watchdog_wait_for_stow "$injected_at" || log "stow window elapsed without completion evidence; proceeding to restart anyway (captain-accepted, report 11.4 Q6)" ;;
        2)
          log "abandoning the pass: an inject guard deferred, so the pane must not be exited"
          return 1
          ;;
        *) log "stow injection failed; proceeding to restart anyway" ;;
      esac
      ;;
    *)
      fm_watchdog_inject "$target" "$backend" "check queued wakes" || {
        log "nudge injection failed"
        return 1
      }
      return 0
      ;;
  esac
  fm_watchdog_restart_primary "$target" "$backend"
}

# fm_watchdog_cooldown_clear / fm_watchdog_record_action: bound how often a
# blocked verdict may act. The usage-limit banner typically stays rendered in
# the pane after a nudge or a relaunch, so without this the next poll matches
# the same scrollback, computes a now-past reset (clamped to 0) and acts again
# every poll interval. Clear (0) means the last recorded action is older than
# FM_WATCHDOG_COOLDOWN seconds and the caller may act; 1 means still cooling.
fm_watchdog_cooldown_clear() {
  local marker="$FM_WATCHDOG_STATE/.watchdog-last-action" last now cooldown
  cooldown=${FM_WATCHDOG_COOLDOWN:-900}
  [ -r "$marker" ] || return 0
  last=$(cat "$marker" 2>/dev/null)
  case "$last" in ''|*[!0-9]*) return 0 ;; esac
  now=${FM_WATCHDOG_NOW:-$(date +%s)}
  if [ "$((now - last))" -lt "$cooldown" ]; then
    log "skipping: last watchdog action was $((now - last))s ago (cooldown ${cooldown}s)"
    return 1
  fi
  return 0
}

fm_watchdog_record_action() {
  fm_watchdog_write_state "$FM_WATCHDOG_STATE/.watchdog-last-action" "${FM_WATCHDOG_NOW:-$(date +%s)}" || true
}

# fm_watchdog_reset_unhandled / fm_watchdog_record_reset: one reset window is
# acted on exactly once. The limit banner stays in the pane's scrollback after
# a nudge, so rate-limiting alone would let the same already-past reset be
# re-handled every cooldown window forever; the handled reset epoch is the
# identity that stops it.
fm_watchdog_reset_unhandled() {  # <reset-epoch>
  local handled marker="$FM_WATCHDOG_STATE/.watchdog-last-reset"
  [ -r "$marker" ] || return 0
  handled=$(cat "$marker" 2>/dev/null)
  if [ "$handled" = "$1" ]; then
    log "skipping: reset window $1 has already been handled"
    return 1
  fi
  return 0
}

fm_watchdog_record_reset() {  # <reset-epoch>
  fm_watchdog_write_state "$FM_WATCHDOG_STATE/.watchdog-last-reset" "$1" || true
}

# fm_watchdog_dead_streak_bump / fm_watchdog_dead_streak_clear: consecutive
# observations of an authoritatively dead harness. A single dead reading is not
# acted on: the backend reports `dead` whenever the pane's foreground process
# group is only shells, which is exactly the captain exiting the harness to run
# shell work, and relaunching there would type the launch command at their
# prompt. FM_WATCHDOG_DEAD_CONFIRMATIONS (default 2) consecutive polls must see
# it before a relaunch; any other verdict clears the streak. The count carries
# the epoch it was observed at and is discarded when it is older than a few
# poll intervals, so a streak left behind by a stopped loop can never stand in
# for a fresh observation.
fm_watchdog_dead_streak_bump() {
  local marker="$FM_WATCHDOG_STATE/.watchdog-dead-streak" recorded count seen now max_age
  now=${FM_WATCHDOG_NOW:-$(date +%s)}
  max_age=$(( ${FM_WATCHDOG_POLL_INTERVAL:-60} * 3 ))
  recorded=$(cat "$marker" 2>/dev/null)
  count=${recorded%% *}
  seen=${recorded##* }
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  case "$seen" in ''|*[!0-9]*) seen='' ;; esac
  if [ -z "$seen" ] || [ "$((now - seen))" -gt "$max_age" ] || [ "$seen" -gt "$now" ]; then
    count=0
  fi
  count=$((count + 1))
  fm_watchdog_write_state "$marker" "$count $now" || true
  printf '%s\n' "$count"
}

fm_watchdog_dead_streak_clear() {
  rm -f "$FM_WATCHDOG_STATE/.watchdog-dead-streak" 2>/dev/null || true
}

# fm_watchdog_cycle: one detect-or-idle pass. On a blocked verdict, sleeps
# until reset (real sleep in production; tests inject FM_WATCHDOG_NOW/a canned
# quota response and stub the sleep boundary via FM_WATCHDOG_SKIP_SLEEP=1
# instead of sleeping for real hours).
fm_watchdog_cycle() {
  local tb rc target backend wait reset used_up info reason streak
  fm_watchdog_enabled || return 0
  tb=$(fm_watchdog_verified_target)
  rc=$?
  [ "$rc" -ne 1 ] && [ -n "$tb" ] || return 1
  target=${tb% *}
  backend=${tb#* }
  reason=$(fm_watchdog_primary_blocked "$target" "$backend") || {
    fm_watchdog_dead_streak_clear
    fm_watchdog_switch_clear
    return 0
  }
  [ "$reason" = gone-harness ] || fm_watchdog_dead_streak_clear
  case "$reason" in
    gone-pane)
      log "primary pane no longer exists; nothing to restart in place"
      return 1
      ;;
    gone-harness)
      streak=$(fm_watchdog_dead_streak_bump)
      if [ "$streak" -lt "${FM_WATCHDOG_DEAD_CONFIRMATIONS:-2}" ]; then
        log "harness read as gone (observation $streak); waiting for the next poll to confirm before relaunching"
        return 0
      fi
      fm_watchdog_cooldown_clear || return 0
      fm_watchdog_record_action
      fm_watchdog_launch_primary "$target" "$backend"
      rc=$?
      fm_watchdog_dead_streak_clear
      return "$rc"
      ;;
  esac
  fm_watchdog_cooldown_clear || return 0
  if fm_watchdog_primary_accounts >/dev/null 2>&1 && ! fm_watchdog_switch_due; then
    return 0
  fi
  log "primary blocked (target=$target backend=$backend); computing reset wait"
  info=$(fm_watchdog_reset_wait_info) || {
    log "could not determine reset time; deferring to next poll"
    return 1
  }
  read -r wait reset used_up <<<"$info"
  if [ "$used_up" = healthy ]; then
    log "primary quota reads healthy (stale limit banner in scrollback); skipping sleep, switch, and reset"
    fm_watchdog_switch_clear
    return 0
  fi
  fm_watchdog_try_switch "$target" "$backend" "$wait" "$used_up"
  case $? in
    0) return 0 ;;
    1) ;;
    *) return 1 ;;
  esac
  fm_watchdog_reset_unhandled "$reset" || return 0
  if [ "${FM_WATCHDOG_SKIP_SLEEP:-0}" != 1 ] && [ "$wait" -gt 0 ]; then
    sleep "$wait"
  fi
  reason=$(fm_watchdog_primary_blocked "$target" "$backend") || {
    log "primary is no longer blocked at reset; abandoning this pass"
    return 0
  }
  [ "$reason" = limit ] || {
    log "primary condition changed to $reason at reset; abandoning this pass"
    return 0
  }
  fm_watchdog_record_action
  fm_watchdog_handle_reset "$target" "$backend" || return 1
  fm_watchdog_record_reset "$reset"
}

# --- always-on singleton + arm ----------------------------------------------
# One loop per home, tracked in a pidfile under this home's state/. The pid
# read is advisory (pid reuse is possible after a crash); the cooldown and
# reset-identity guards above bound the harm of a rare duplicate, and `arm` is
# the only spawner so steady state converges to exactly one loop.
FM_WATCHDOG_PIDFILE="$FM_WATCHDOG_STATE/.primary-watchdog.pid"

# Prints the live holder's pid and returns 0, or returns 1 when no live loop
# holds this home's pidfile.
fm_watchdog_singleton_live() {
  local pid
  [ -r "$FM_WATCHDOG_PIDFILE" ] || return 1
  pid=$(cat "$FM_WATCHDOG_PIDFILE" 2>/dev/null)
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  printf '%s\n' "$pid"
}

# fm_watchdog_arm: idempotent, best-effort, home-scoped. Attaches to a live
# loop, or starts one detached in its own session (setsid, so the caller's -
# typically a Stop hook's - process-group teardown cannot reap it) and
# verifies the loop claimed the pidfile. The disabled-flag refusal is reported
# here; the unverifiable-primary-pane refusal belongs to fm_watchdog_main,
# which exits immediately when the pane cannot be verified, so a loop armed
# against an unverifiable pane never reaches a cycle. Neither refusal is
# retried in a tight loop.
fm_watchdog_arm() {
  local live pid i
  fm_watchdog_enabled || { log "primary-continuity watchdog disabled (config/primary-continuity present)"; return 0; }
  fm_watchdog_pin_primary_transcript || log "could not pin the primary's transcript; context bands will be unreadable until the next arm"
  if live=$(fm_watchdog_singleton_live); then
    printf 'primary-watchdog: attached pid=%s\n' "$live"
    return 0
  fi
  mkdir -p "$FM_WATCHDOG_STATE" 2>/dev/null || return 1
  setsid "$FM_WATCHDOG_DIR/fm-primary-watchdog.sh" run \
    >>"$FM_WATCHDOG_STATE/.primary-watchdog.log" 2>&1 </dev/null &
  pid=$!
  i=0
  while [ "$i" -lt 20 ]; do
    if live=$(fm_watchdog_singleton_live); then
      printf 'primary-watchdog: started pid=%s\n' "$live"
      return 0
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.25
    i=$((i + 1))
  done
  printf 'primary-watchdog: FAILED - loop did not come up (see %s)\n' "$FM_WATCHDOG_STATE/.primary-watchdog.log"
  return 1
}

fm_watchdog_main() {
  local live
  fm_watchdog_enabled || { log "primary-continuity watchdog disabled (config/primary-continuity present)"; return 0; }
  fm_watchdog_verified_target >/dev/null
  [ "$?" -ne 1 ] || return 1
  if live=$(fm_watchdog_singleton_live) && [ "$live" != "$$" ]; then
    log "another watchdog loop (pid $live) already owns this home; exiting"
    return 0
  fi
  mkdir -p "$FM_WATCHDOG_STATE" 2>/dev/null || return 1
  printf '%s\n' "$$" >"$FM_WATCHDOG_PIDFILE" || return 1
  fm_watchdog_dead_streak_clear
  rm -f "$FM_WATCHDOG_STATE/.watchdog-harness-unknown" 2>/dev/null || true
  fm_watchdog_pin_primary_transcript || log "could not pin the primary's transcript at loop start; retrying on each context read"
  while true; do
    fm_watchdog_cycle
    sleep "${FM_WATCHDOG_POLL_INTERVAL:-60}"
  done
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  case "${1:-run}" in
    run) fm_watchdog_main ;;
    arm) fm_watchdog_arm ;;
    cycle) fm_watchdog_cycle ;;
    enabled)
      if fm_watchdog_enabled; then printf '1\n'; exit 0; else printf '0\n'; exit 1; fi
      ;;
    *)
      echo "usage: fm-primary-watchdog.sh [run|arm|cycle|enabled]" >&2
      exit 2
      ;;
  esac
fi
