#!/usr/bin/env bash
# fm-remote-control-restart.sh - safely replace a `claude remote-control` session
# process so the session comes back with a fresh context and a fresh Remote
# Control registration (a new link that shows in the Claude app), instead of a
# typed /clear that a remote-control pane can never deliver.
#
# Why this exists (evidence, data/router-auto-clear-rc/design.md): a router
# launched as `claude remote-control --name <name> --spawn session` presents a
# Remote Control status screen in its pane, not a conversation input. Typed
# commands (/clear, /stow) land on that screen and never reach the session, and
# the idle/composer gate the auto-clear hook waits on can never pass there, so
# the driver's typed clear never lands and the context rides up until the
# vendor's own auto-compact catches it. Replacing the process is the only
# mechanism that guarantees a fresh context: a new `remote-control` run starts
# an empty session and re-registers the name, producing a new app link.
#
# This script is the tracked mechanism; the private auto-clear hook decides WHEN
# to call it (hook.patch) and supplies the router's own boot command via
# --launch. It carries no router-specific names or paths of its own.
#
# Usage:
#   fm-remote-control-restart.sh --detect --name <name>
#       Print the PID of every process whose argv contains the token
#       `remote-control` together with the pair `--name <name>`, one per line;
#       exit 0 if at least one matched, exit 1 if none. Matches the whole argv
#       by token, so a path or prompt that merely mentions the name cannot match.
#
#   fm-remote-control-restart.sh --restart --name <name> --launch <cmd> [--log <path>]
#       Stop the old session, then launch <cmd> detached so the new session
#       survives the caller's exit.
#         1. Refuse --launch containing --resume or --continue (a restart must
#            never carry the old context forward).
#         2. Detect the old PID(s). Stop each matched tree: SIGINT to the process
#            and its direct children, wait FM_RC_EXIT_TIMEOUT seconds, then SIGTERM
#            and wait FM_RC_KILL_TIMEOUT seconds. If anything is still alive, the
#            script REFUSES to launch and exits 1 - it never types a launch into a
#            session it cannot prove is gone.
#         3. Launch <cmd> detached (nohup, backgrounded, stdout/stderr to --log or
#            /dev/null) and print the new PID.
#       Exits 0 on a successful stop-or-already-gone plus launch, 1 on any refusal.
#
#   fm-remote-control-restart.sh --help
#       Print this usage.
#
# Safety, non-negotiable:
#   - Never-resume: --launch may not contain --resume/--continue.
#   - Confirm-dead before launch: a launch is refused while any matched old
#     process is still alive, so two sessions can never race for one name.
#   - Scoped kill: only the matched PID and its DIRECT children are signalled;
#     nothing else on the host is touched. Deeper descendant trees are out of
#     scope for this first version (the known remote-control topology is one
#     bridge child).
#   - No merge, credential, or destructive capability; this script only stops a
#     matched remote-control process tree and launches a caller-provided command.
#
# Operator-tunable env knobs (owned here, listed in docs/configuration.md):
#   FM_RC_EXIT_TIMEOUT   seconds to wait after SIGINT before escalating (default 30)
#   FM_RC_KILL_TIMEOUT   seconds to wait after SIGTERM before refusing (default 15)
#
# Test seams: FM_RC_PS overrides the process-table command (default
# `ps -eo pid=,ppid=,args=`); fm_rc_pid_alive / fm_rc_send_signal / fm_rc_sleep
# / fm_rc_spawn are the overridable process primitives a portable test doubles.
set -u

FM_RC_EXIT_TIMEOUT="${FM_RC_EXIT_TIMEOUT:-30}"
FM_RC_KILL_TIMEOUT="${FM_RC_KILL_TIMEOUT:-15}"

fm_rc_log() { printf 'remote-control-restart: %s\n' "$*" >&2; }

# fm_rc_usage: print the header comment block (the single source of truth for
# behavior) on stdout, with the leading "# " markers stripped.
fm_rc_usage() {
  sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
}

# fm_rc_proc_table: raw process table, one "pid ppid args" line per process.
fm_rc_proc_table() {
  if [ -n "${FM_RC_PS:-}" ]; then
    "$FM_RC_PS"
  else
    ps -eo pid=,ppid=,args= 2>/dev/null
  fi
}

# fm_rc_matches <args> <name>: 0 when the argv string contains the token
# `remote-control` and the pair `--name <name>`; token-exact, so a substring in
# a path or prompt cannot match.
fm_rc_matches() {
  local args=$1 name=$2
  local -a words=()
  local word found_rc=0 i
  read -r -a words <<<"$args"
  for word in ${words[@]+"${words[@]}"}; do
    [ "$word" = remote-control ] && found_rc=1
  done
  [ "$found_rc" = 1 ] || return 1
  # Find --name immediately followed by <name>.
  local n=${#words[@]}
  i=0
  while [ "$i" -lt "$n" ]; do
    if [ "${words[$i]}" = --name ] && [ $((i + 1)) -lt "$n" ] && [ "${words[$((i + 1))]}" = "$name" ]; then
      return 0
    fi
    i=$((i + 1))
  done
  return 1
}

# fm_rc_find <name>: print matching PIDs, one per line; exit 1 if none.
fm_rc_find() {
  local name=$1 pid ppid rest
  local found=0
  while IFS= read -r line; do
    read -r pid ppid rest <<<"$line"
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    [ "$pid" = "$$" ] && continue
    fm_rc_matches "$rest" "$name" || continue
    printf '%s\n' "$pid"
    found=1
  done < <(fm_rc_proc_table)
  [ "$found" = 1 ] || return 1
}

# fm_rc_tree <pid>: print <pid> plus its direct children's PIDs, one per line.
fm_rc_tree() {
  local root=$1 pid ppid rest
  printf '%s\n' "$root"
  while IFS= read -r line; do
    read -r pid ppid rest <<<"$line"
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    [ "$ppid" = "$root" ] && printf '%s\n' "$pid"
  done < <(fm_rc_proc_table)
}

# --- overridable process primitives (test doubles replace these) -------------
# fm_rc_spawn records the launched PID in the FM_RC_SPAWN_PID global rather than
# printing it, so callers (and test doubles) read it without a command
# substitution that would isolate the assignment in a subshell.
FM_RC_SPAWN_PID=""
fm_rc_pid_alive() { kill -0 "$1" 2>/dev/null; }
fm_rc_send_signal() { kill "-$1" "$2" 2>/dev/null || true; }
fm_rc_sleep() { sleep "$1"; }
fm_rc_spawn() {  # <cmd> <logfile>; sets FM_RC_SPAWN_PID
  local cmd=$1 logfile=${2:-/dev/null}
  nohup bash -c "$cmd" >"$logfile" 2>&1 </dev/null &
  FM_RC_SPAWN_PID=$!
  disown "$FM_RC_SPAWN_PID" 2>/dev/null || true
}

# fm_rc_wait_dead <tree...>: 0 once none of the listed PIDs is alive, 1 on
# timeout. Polls at 1s granularity.
fm_rc_wait_dead() {
  local timeout=$1
  shift
  local -a pids=("$@")
  local waited=0 any_alive pid
  while [ "$waited" -lt "$timeout" ]; do
    any_alive=0
    for pid in ${pids[@]+"${pids[@]}"}; do
      fm_rc_pid_alive "$pid" && any_alive=1
    done
    [ "$any_alive" = 0 ] && return 0
    fm_rc_sleep 1
    waited=$((waited + 1))
  done
  return 1
}

# fm_rc_stop_tree <pid>: SIGINT then SIGTERM the process and its direct children;
# 0 when all are gone, 1 if any survives (caller must refuse to launch).
fm_rc_stop_tree() {
  local root=$1
  local -a tree=()
  local pid
  mapfile -t tree < <(fm_rc_tree "$root")
  [ "${#tree[@]}" -gt 0 ] || return 0
  for pid in "${tree[@]}"; do fm_rc_send_signal INT "$pid"; done
  fm_rc_wait_dead "$FM_RC_EXIT_TIMEOUT" "${tree[@]}" && return 0
  for pid in "${tree[@]}"; do fm_rc_send_signal TERM "$pid"; done
  fm_rc_wait_dead "$FM_RC_KILL_TIMEOUT" "${tree[@]}" && return 0
  return 1
}

fm_rc_cmd() {
  local mode=$1 name=${2:-} launch=${3:-} logfile=${4:-}
  case "$mode" in
    detect)
      [ -n "$name" ] || { fm_rc_log "--detect requires --name"; return 2; }
      fm_rc_find "$name"
      ;;
    restart)
      [ -n "$name" ] || { fm_rc_log "--restart requires --name"; return 2; }
      [ -n "$launch" ] || { fm_rc_log "--restart requires --launch"; return 2; }
      case " $launch " in
        *' --resume'*|*' --continue'*)
          fm_rc_log "refusing to restart: --launch must never include --resume/--continue (either --flag value or --flag=value)"
          return 1
          ;;
      esac
      local -a old=()
      mapfile -t old < <(fm_rc_find "$name" || true)
      local pid stopped=1
      for pid in ${old[@]+"${old[@]}"}; do
        if fm_rc_stop_tree "$pid"; then
          fm_rc_log "stopped old session pid=$pid"
        else
          fm_rc_log "old session pid=$pid still alive after SIGINT/SIGTERM; refusing to launch"
          stopped=0
        fi
      done
      [ "$stopped" = 1 ] || return 1
      FM_RC_SPAWN_PID=""
      fm_rc_spawn "$launch" "$logfile"
      fm_rc_log "launched fresh session pid=$FM_RC_SPAWN_PID name=$name"
      printf '%s\n' "$FM_RC_SPAWN_PID"
      ;;
    *)
      fm_rc_log "unknown mode: $mode"
      return 2
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  mode=""
  name=""
  launch=""
  logfile=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --detect) mode=detect; shift ;;
      --restart) mode=restart; shift ;;
      --name) name=${2:-}; shift 2 ;;
      --launch) launch=${2:-}; shift 2 ;;
      --log) logfile=${2:-}; shift 2 ;;
      --help|-h) fm_rc_usage; exit 0 ;;
      *) printf 'fm-remote-control-restart.sh: unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
  done
  [ -n "$mode" ] || { fm_rc_usage >&2; exit 2; }
  fm_rc_cmd "$mode" "$name" "$launch" "$logfile"
  exit $?
fi
