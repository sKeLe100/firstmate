#!/usr/bin/env bash
# fm-remote-control-restart.sh - safely replace a `claude remote-control` session
# process so the session comes back with a fresh context and a fresh Remote
# Control registration (a new link that shows in the Claude app), instead of a
# typed /clear that a remote-control pane can never deliver.
#
# Why this exists: a session launched as `claude remote-control --name <name>
# --spawn session` presents a Remote Control status screen in its pane, not a
# conversation input. Typed commands (/clear, /stow) land on that screen and
# never reach the session, so a driver's typed clear never lands and the
# context rides up until the vendor's own auto-compact catches it. Replacing
# the process is the only mechanism that guarantees a fresh context: a new
# `remote-control` run starts an empty session and re-registers the name,
# producing a new app link.
#
# This script is the tracked mechanism only. Deciding WHEN to restart belongs
# to the caller (for example a home's private auto-clear hook); nothing tracked
# calls it today. It carries no session-specific names, paths, or accounts.
#
# Usage:
#   fm-remote-control-restart.sh --detect (--name <name> | --name-glob <pattern> | --pane <pane-id>)
#                                    [--pane <pane-id>]
#       Print the PID of every Claude process (argv[0] is `claude`, a path
#       ending in /claude or under a /claude/ directory, or `node` running a
#       script path containing "claude") whose argv holds the token
#       `remote-control` and a name option (`--name <v>` or `--name=<v>`) whose
#       value equals <name> or matches the shell glob <pattern>, one per line;
#       exit 0 if at least one matched, 1 if none. Matching is token-exact, so
#       a path, prompt, or wrapper shell that merely mentions the name cannot
#       match. This script's own process, its descendants, and any ancestor
#       whose argv names this script never match.
#       With --pane, a match must also belong to that pane: the process
#       environment must carry HERDR_PANE_ID or TMUX_PANE exactly equal to
#       <pane-id> (the backend's own pane value, for example `wGF:p2P` or
#       `%3`), and --name/--name-glob may be omitted to match any name on that
#       pane. A process whose environment cannot be read never matches, so an
#       unprovable pane fails closed.
#
#   fm-remote-control-restart.sh --restart (--name <n> | --name-glob <p> | --pane <pane-id>)
#                                (--launch <cmd> | --relaunch-same [--keep-env <VAR>]...)
#                                [--pane <pane-id>] [--expect-pid <pid>]
#                                [--log <path>]
#       Stop the old session, then launch a fresh one detached so it survives
#       the caller's exit. Exits 0 when the old session is gone and the new one
#       is still running after the settle check, 1 on any refusal or failed
#       launch, 2 on a usage error.
#         --launch <cmd>   run <cmd> through `bash -c`; the caller supplies the
#                          session's boot command.
#         --relaunch-same  account-agnostic replay: require exactly one matched
#                          process and relaunch its own argv in its own working
#                          directory with its own CLAUDE_CONFIG_DIR (unset when
#                          it had none), so the session returns on whichever
#                          Claude account it was running on. Each --keep-env
#                          names one more variable copied from the old process
#                          (unset when absent there); credential-like names
#                          (*KEY*, *TOKEN*, *SECRET*, *PASS*, *AUTH*, *COOKIE*,
#                          *CRED*) are refused. Linux /proc only. Before stopping
#                          anything, the replayed argv[0] must resolve to an
#                          executable, and `auth status` run through the
#                          replayed Claude command under that account must
#                          report authMethod claude.ai (Remote Control
#                          requires a claude.ai login); otherwise the old
#                          session is left running and the script exits 1.
#                          When --pane is given, a pane variable the old
#                          process carried (HERDR_PANE_ID or TMUX_PANE) is
#                          copied to the replacement automatically.
#         --expect-pid     require the matched session set to be exactly this
#                          one PID before anything is stopped or launched; a
#                          different set refuses and leaves every session
#                          untouched. A retry after another caller already
#                          replaced the old PID therefore does nothing instead
#                          of replacing the fresh session again (idempotence).
#         --pane           with --restart --launch, refuse when the pane-scoped
#                          match set is empty (a session whose pane is
#                          unprovable is never matched, and launching beside it
#                          could create a duplicate under the same name). An
#                          explicitly empty --pane or --expect-pid value, and
#                          --expect-pid 0, are usage errors (exit 2) rather
#                          than silently disabling the guard.
#       Steps:
#         0. Restart lock: take a non-blocking lock shared by every restart this
#            user runs (FM_RC_LOCK_FILE, default
#            /tmp/fm-remote-control-restart.<uid>.lock, via flock(1)). One
#            lock rather than one per name because two different globs can
#            match the same session. When another restart holds it, or flock(1)
#            is not installed, refuse before touching anything and exit 1. The
#            lock is released when the restart returns and is never inherited
#            by the launched session.
#         1. Never-resume guard: refuse a launch whose words include
#            --resume*/--continue*, or a short flag cluster containing r or c
#            (-r, -c, -rc, ...) after a Claude executable (the same argv[0]
#            forms detection accepts); the refusal names the word.
#         2. Ancestor guard: refuse when a matched session is an ancestor of this
#            script (for example a hook running inside the router's own process
#            tree), because stopping it would kill the caller before the launch.
#            Run the restart from outside the session's process tree.
#         3. Log preflight: before stopping anything, --log must be appendable;
#            otherwise the old session is left running and the script exits 1.
#         4. Stop each matched tree: SIGINT to the process and its direct
#            children, wait FM_RC_EXIT_TIMEOUT seconds, then SIGTERM and wait
#            FM_RC_KILL_TIMEOUT seconds. If anything is still alive, refuse to
#            launch and exit 1.
#         5. Launch detached (setsid when available, nohup, stdin /dev/null,
#            stdout/stderr to --log or /dev/null) with the caller's Claude session
#            markers (CLAUDECODE, CLAUDE_CODE_ENTRYPOINT, CLAUDE_CODE_SSE_PORT)
#            unset. The --relaunch-same auth check runs under the same scrubbed
#            environment.
#         6. Settle check: wait FM_RC_SETTLE_TIMEOUT seconds; if the new process
#            has already exited (bad cwd, missing binary, immediate crash), say
#            that no session is running now and exit 1. Otherwise print the new
#            PID. The launched command must therefore stay in the foreground
#            (`exec claude ...`), not background the session and exit.
#
#   fm-remote-control-restart.sh --help
#       Print this usage.
#
# Safety, non-negotiable:
#   - Never-resume: the launch may not carry --resume/--continue/-r/-c.
#   - Confirm-dead before launch: a launch is refused while any matched old
#     process is still alive, and the restart lock refuses a second concurrent
#     restart, so two sessions can never race for one name.
#   - Scoped kill: only the matched PID and its DIRECT children are signalled;
#     nothing else on the host is touched. No SIGKILL.
#   - No merge, credential, or destructive capability; credentials are never
#     read, copied, or printed.
#
# Operator-tunable env knobs (listed in docs/configuration.md "Session context
# thresholds"):
#   FM_RC_EXIT_TIMEOUT   seconds to wait after SIGINT before escalating (default 30)
#   FM_RC_KILL_TIMEOUT   seconds to wait after SIGTERM before refusing (default 15)
#   FM_RC_AUTH_TIMEOUT   seconds to allow `claude auth status` (default 15)
#   FM_RC_SETTLE_TIMEOUT seconds a new session must survive before success
#                        (default 3)
#   FM_RC_LOCK_FILE      restart lock path (default
#                        /tmp/fm-remote-control-restart.<uid>.lock)
#
# Test seams: FM_RC_PS overrides the process-table command (default
# `ps -ww -eo pid=,ppid=,args=`); FM_RC_PROC_ROOT overrides /proc;
# fm_rc_pid_alive / fm_rc_send_signal / fm_rc_sleep / fm_rc_spawn /
# fm_rc_spawn_argv / fm_rc_auth_status / fm_rc_exec_ok are overridable process
# primitives.
set -u

FM_RC_EXIT_TIMEOUT="${FM_RC_EXIT_TIMEOUT:-30}"
FM_RC_KILL_TIMEOUT="${FM_RC_KILL_TIMEOUT:-15}"
FM_RC_AUTH_TIMEOUT="${FM_RC_AUTH_TIMEOUT:-15}"
FM_RC_SETTLE_TIMEOUT="${FM_RC_SETTLE_TIMEOUT:-3}"
FM_RC_PROC_ROOT="${FM_RC_PROC_ROOT:-/proc}"
FM_RC_OPT_PANE=""
FM_RC_OPT_EXPECT_PID=""
FM_RC_SCRIPT_NAME=$(basename "${BASH_SOURCE[0]}")
FM_RC_SCRUB_ENV=(-u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u CLAUDE_CODE_SSE_PORT)

fm_rc_log() { printf 'remote-control-restart: %s\n' "$*" >&2; }

# fm_rc_usage: print the header comment block (the single source of truth for
# behavior) on stdout, with the leading "# " markers stripped.
fm_rc_usage() {
  sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
}

# fm_rc_proc_table: raw process table, one "pid ppid args" line per process.
# -ww keeps args untruncated whatever COLUMNS says.
fm_rc_proc_table() {
  if [ -n "${FM_RC_PS:-}" ]; then
    "$FM_RC_PS"
  else
    ps -ww -eo pid=,ppid=,args= 2>/dev/null
  fi
}

# fm_rc_name_ok <value> <name> <glob>: 0 when value equals name, or matches glob.
fm_rc_name_ok() {
  local value=$1 name=$2 glob=$3
  if [ -n "$name" ]; then
    [ "$value" = "$name" ]
  elif [ -n "$glob" ]; then
    # shellcheck disable=SC2053 # deliberate glob match
    [[ "$value" == $glob ]]
  else
    [ -n "$value" ]
  fi
}

# fm_rc_claude_words <word...>: print how many leading words name the Claude
# executable - 1 for `claude`, a path ending in /claude, or a native build under
# a /claude/ directory (.../claude/versions/<v>); 2 for `node` (or */node)
# followed by a script path containing "claude" - and return 0; return 1 when
# the command is not Claude (a wrapper shell, ssh, or any other program).
fm_rc_claude_words() {
  case "${1:-}" in
    claude|*/claude|*/claude/*) printf '1\n'; return 0 ;;
    node|*/node)
      case "${2:-}" in *claude*) printf '2\n'; return 0 ;; esac ;;
  esac
  return 1
}

# fm_rc_matches <args> <name> [glob]: 0 when argv[0] is a Claude executable
# (fm_rc_claude_words), the argv string contains the token `remote-control`,
# and a name option (`--name v` or `--name=v`) is accepted by fm_rc_name_ok;
# token-exact, so a substring in a path, prompt, or wrapper command cannot match.
fm_rc_matches() {
  local args=$1 name=$2 glob=${3:-}
  local -a words=()
  local word found_rc=0 i n
  read -r -a words <<<"$args"
  fm_rc_claude_words ${words[@]+"${words[@]}"} >/dev/null || return 1
  for word in ${words[@]+"${words[@]}"}; do
    [ "$word" = remote-control ] && found_rc=1
  done
  [ "$found_rc" = 1 ] || return 1
  n=${#words[@]}
  i=0
  while [ "$i" -lt "$n" ]; do
    word=${words[$i]}
    if [ "$word" = --name ] && [ $((i + 1)) -lt "$n" ] && fm_rc_name_ok "${words[$((i + 1))]}" "$name" "$glob"; then
      return 0
    fi
    case "$word" in
      --name=*) fm_rc_name_ok "${word#--name=}" "$name" "$glob" && return 0 ;;
    esac
    i=$((i + 1))
  done
  return 1
}

# Snapshot of the process table, filled by fm_rc_snapshot.
FM_RC_T_PID=()
FM_RC_T_PPID=()
FM_RC_T_ARGS=()
fm_rc_snapshot() {
  local line pid ppid rest
  FM_RC_T_PID=()
  FM_RC_T_PPID=()
  FM_RC_T_ARGS=()
  while IFS= read -r line; do
    read -r pid ppid rest <<<"$line"
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    FM_RC_T_PID+=("$pid")
    FM_RC_T_PPID+=("$ppid")
    FM_RC_T_ARGS+=("$rest")
  done < <(fm_rc_proc_table)
}

# fm_rc_ppid_of <pid>: print the parent PID from the snapshot, or nothing.
fm_rc_ppid_of() {
  local want=$1 i
  for i in "${!FM_RC_T_PID[@]}"; do
    if [ "${FM_RC_T_PID[$i]}" = "$want" ]; then
      printf '%s\n' "${FM_RC_T_PPID[$i]}"
      return 0
    fi
  done
  return 1
}

# fm_rc_is_ancestor <pid>: 0 when <pid> is an ancestor of this script
# (FM_RC_SELF_PID, default $$) in the current snapshot.
fm_rc_is_ancestor() {
  local pid=$1 cur=${FM_RC_SELF_PID:-$$} depth=0
  while [ "$depth" -lt 64 ]; do
    cur=$(fm_rc_ppid_of "$cur") || return 1
    case "$cur" in ''|0) return 1 ;; esac
    [ "$cur" = "$pid" ] && return 0
    depth=$((depth + 1))
  done
  return 1
}

# fm_rc_is_self_or_descendant <pid>: 0 when <pid> is this script ($$ or
# $BASHPID) or one of its descendants (process and command substitutions).
fm_rc_is_self_or_descendant() {
  local pid=$1 self=${FM_RC_SELF_PID:-$$} cur depth=0
  [ "$pid" = "$self" ] && return 0
  [ "$pid" = "${BASHPID:-$$}" ] && return 0
  cur=$pid
  while [ "$depth" -lt 64 ]; do
    cur=$(fm_rc_ppid_of "$cur") || return 1
    case "$cur" in ''|0|1) return 1 ;; esac
    [ "$cur" = "$self" ] && return 0
    depth=$((depth + 1))
  done
  return 1
}

# fm_rc_pane_matches <pid> <pane>: 0 when the process environment belongs to
# <pane> (HERDR_PANE_ID or TMUX_PANE exactly equals it). An unreadable
# environment never matches.
fm_rc_pane_matches() {
  local pid=$1 pane=$2 val
  if val=$(fm_rc_proc_env "$pid" HERDR_PANE_ID) && [ "$val" = "$pane" ]; then
    return 0
  fi
  if val=$(fm_rc_proc_env "$pid" TMUX_PANE) && [ "$val" = "$pane" ]; then
    return 0
  fi
  return 1
}

# fm_rc_check_expected <pid...>: 0 when no --expect-pid was given or the matched
# set is exactly that one PID; otherwise log a refusal and return 1.
fm_rc_check_expected() {
  local want=${FM_RC_OPT_EXPECT_PID:-}
  [ -n "$want" ] || return 0
  if [ "$#" -ne 1 ] || [ "${1:-}" != "$want" ]; then
    fm_rc_log "refusing to restart: --expect-pid $want does not match the current session set (${*:-none}); nothing was stopped"
    return 1
  fi
  return 0
}

# fm_rc_find <name> [glob] [pane]: print matching PIDs, one per line; exit 1 if
# none. Skips this script, its descendants, and an ancestor whose argv names
# this script: a --launch that inlines the boot command puts
# `remote-control --name <name>` into those argvs. A matching ancestor that is
# not such a caller shell is a real session and is printed. With a pane, only
# processes whose environment belongs to that pane match.
fm_rc_find() {
  local name=$1 glob=${2:-} pane=${3:-$FM_RC_OPT_PANE} i pid found=0
  fm_rc_snapshot
  for i in "${!FM_RC_T_PID[@]}"; do
    pid=${FM_RC_T_PID[$i]}
    fm_rc_matches "${FM_RC_T_ARGS[$i]}" "$name" "$glob" || continue
    [ -z "$pane" ] || fm_rc_pane_matches "$pid" "$pane" || continue
    fm_rc_is_self_or_descendant "$pid" && continue
    case " ${FM_RC_T_ARGS[$i]} " in
      *"$FM_RC_SCRIPT_NAME"*) fm_rc_is_ancestor "$pid" && continue ;;
    esac
    printf '%s\n' "$pid"
    found=1
  done
  [ "$found" = 1 ] || return 1
}

# fm_rc_refuse_ancestors <pid...>: 1 (with a diagnostic) when any listed PID is
# an ancestor of this script, since stopping it would kill the caller.
fm_rc_refuse_ancestors() {
  local pid
  fm_rc_snapshot
  for pid in "$@"; do
    if fm_rc_is_ancestor "$pid"; then
      fm_rc_log "refusing to restart: session pid=$pid is an ancestor of this caller; run the restart from outside the session's process tree"
      return 1
    fi
  done
  return 0
}

# fm_rc_tree <pid>: print <pid> plus its direct children's PIDs, one per line.
fm_rc_tree() {
  local root=$1 i
  fm_rc_snapshot
  printf '%s\n' "$root"
  for i in "${!FM_RC_T_PID[@]}"; do
    [ "${FM_RC_T_PPID[$i]}" = "$root" ] || continue
    printf '%s\n' "${FM_RC_T_PID[$i]}"
  done
}

# fm_rc_resume_words <word...>: 0 when any word would carry old context forward,
# printing that word. Long forms count anywhere; a short cluster holding r or c
# counts only after a Claude executable (fm_rc_claude_words), so wrapper flags
# such as `bash -c` pass.
fm_rc_resume_words() {
  local -a orig=("$@") bare=()
  local w i=0 n=$# skip after_claude=0
  for w in "$@"; do
    w=${w#[\'\"]}
    bare+=("${w%[\'\"]}")
  done
  while [ "$i" -lt "$n" ]; do
    if skip=$(fm_rc_claude_words "${bare[@]:$i}"); then
      after_claude=1
      i=$((i + skip))
      continue
    fi
    case "${bare[$i]}" in
      --resume|--resume=*|--continue|--continue=*) printf '%s\n' "${orig[$i]}"; return 0 ;;
      --*) ;;
      -*[rc]*) [ "$after_claude" = 1 ] && { printf '%s\n' "${orig[$i]}"; return 0; } ;;
    esac
    i=$((i + 1))
  done
  return 1
}

# fm_rc_env_name_ok <VAR>: 0 for a plain, non-credential-like variable name.
fm_rc_env_name_ok() {
  local v=$1 upper
  case "$v" in ''|[0-9]*|*[!A-Za-z0-9_]*) return 1 ;; esac
  upper=$(printf '%s' "$v" | tr '[:lower:]' '[:upper:]')
  case "$upper" in *KEY*|*TOKEN*|*SECRET*|*PASS*|*AUTH*|*COOKIE*|*CRED*) return 1 ;; esac
  return 0
}

# fm_rc_proc_env <pid> <VAR>: print VAR's value from the process environment
# and return 0, or return 1 when it is not set there. Reads only that variable.
fm_rc_proc_env() {
  local pid=$1 var=$2 entry
  [ -r "$FM_RC_PROC_ROOT/$pid/environ" ] || return 1
  while IFS= read -r -d '' entry; do
    case "$entry" in
      "$var="*) printf '%s' "${entry#"$var="}"; return 0 ;;
    esac
  done <"$FM_RC_PROC_ROOT/$pid/environ"
  return 1
}

# --- restart lock -------------------------------------------------------------
FM_RC_LOCK_FD=""
fm_rc_lock_path() {
  printf '%s\n' "${FM_RC_LOCK_FILE:-/tmp/fm-remote-control-restart.$(id -u).lock}"
}
# fm_rc_lock: 0 holding the restart lock; 1 (with a diagnostic) when another
# restart holds it, it cannot be opened, or flock(1) is not installed.
fm_rc_lock() {
  local path
  path=$(fm_rc_lock_path)
  if ! command -v flock >/dev/null 2>&1; then
    fm_rc_log "refusing to restart: flock(1) is not installed, so the restart lock cannot be taken; nothing was stopped"
    return 1
  fi
  if ! { exec {FM_RC_LOCK_FD}>>"$path"; } 2>/dev/null; then
    FM_RC_LOCK_FD=""
    fm_rc_log "refusing to restart: cannot open restart lock $path"
    return 1
  fi
  if ! flock -n "$FM_RC_LOCK_FD"; then
    exec {FM_RC_LOCK_FD}>&-
    FM_RC_LOCK_FD=""
    fm_rc_log "refusing to restart: another restart holds $path; nothing was stopped"
    return 1
  fi
  return 0
}
fm_rc_unlock() {
  if [ -n "$FM_RC_LOCK_FD" ]; then
    exec {FM_RC_LOCK_FD}>&-
    FM_RC_LOCK_FD=""
  fi
}
# fm_rc_drop_lock_fd: close the inherited lock descriptor in a child that is
# about to exec, so a launched session never holds the restart lock.
fm_rc_drop_lock_fd() {
  [ -z "$FM_RC_LOCK_FD" ] || exec {FM_RC_LOCK_FD}>&-
}

# --- overridable process primitives (test doubles replace these) -------------
# The spawn primitives record the launched PID in FM_RC_SPAWN_PID rather than
# printing it, so callers read it without a subshell.
FM_RC_SPAWN_PID=""
fm_rc_pid_alive() { kill -0 "$1" 2>/dev/null; }
fm_rc_send_signal() { kill "-$1" "$2" 2>/dev/null || true; }
fm_rc_sleep() { sleep "$1"; }
fm_rc_spawn() {  # <cmd> <logfile>; sets FM_RC_SPAWN_PID
  local cmd=$1 logfile=${2:-}
  local detach=''
  command -v setsid >/dev/null 2>&1 && detach=setsid
  [ -n "$logfile" ] || logfile=/dev/null
  (fm_rc_drop_lock_fd; exec $detach nohup env "${FM_RC_SCRUB_ENV[@]}" bash -c "$cmd") >"$logfile" 2>&1 </dev/null &
  FM_RC_SPAWN_PID=$!
  disown "$FM_RC_SPAWN_PID" 2>/dev/null || true
}
# fm_rc_spawn_argv <cwd> <logfile> <env-arg...> -- <argv...>: launch argv in cwd
# through env(1), where the env-args are -u NAME options followed by NAME=value
# assignments (env(1) treats anything after the first assignment as the command).
fm_rc_spawn_argv() {
  local cwd=$1 logfile=${2:-}
  shift 2
  local -a envargs=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do envargs+=("$1"); shift; done
  [ "$#" -gt 0 ] && shift
  local detach=''
  command -v setsid >/dev/null 2>&1 && detach=setsid
  [ -n "$logfile" ] || logfile=/dev/null
  (fm_rc_drop_lock_fd; cd "$cwd" && exec $detach nohup env ${envargs[@]+"${envargs[@]}"} "$@") >"$logfile" 2>&1 </dev/null &
  FM_RC_SPAWN_PID=$!
  disown "$FM_RC_SPAWN_PID" 2>/dev/null || true
}
# fm_rc_auth_status <env-arg...> -- <claude-cmd...>: print `<claude-cmd> auth
# status` output under the given env adjustments; bounded by FM_RC_AUTH_TIMEOUT
# when timeout(1) exists.
fm_rc_auth_status() {
  local -a envargs=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do envargs+=("$1"); shift; done
  [ "$#" -gt 0 ] && shift
  fm_rc_drop_lock_fd  # runs in the caller's $(...) subshell
  if command -v timeout >/dev/null 2>&1; then
    env ${envargs[@]+"${envargs[@]}"} timeout "$FM_RC_AUTH_TIMEOUT" "$@" auth status 2>/dev/null </dev/null
  else
    env ${envargs[@]+"${envargs[@]}"} "$@" auth status 2>/dev/null </dev/null
  fi
}
# fm_rc_exec_ok <cmd>: 0 when <cmd> (a path or a PATH name) resolves to an
# executable.
fm_rc_exec_ok() { command -v -- "$1" >/dev/null 2>&1; }

# fm_rc_auth_ok <env-arg...> -- <claude-cmd...>: 0 when auth status reports authMethod claude.ai
# (JSON `"authMethod": "claude.ai"` or text `authMethod=claude.ai`). The status
# output is inspected in memory and never printed.
fm_rc_auth_ok() {
  local out
  out=$(fm_rc_auth_status "$@") || out=''
  printf '%s' "$out" | grep -Eq '"authMethod"[[:space:]]*:[[:space:]]*"claude\.ai"|authMethod=claude\.ai([[:space:]]|$)'
}

# fm_rc_log_ok <logfile>: 0 when <logfile> is empty (meaning /dev/null) or can
# be opened for append; never truncates.
fm_rc_log_ok() {
  [ -z "$1" ] && return 0
  { : >>"$1"; } 2>/dev/null
}

# fm_rc_settled: 0 when the just-launched FM_RC_SPAWN_PID is still alive after
# FM_RC_SETTLE_TIMEOUT seconds; 1 (with a diagnostic) when it already exited.
fm_rc_settled() {
  local logfile=$1
  if [ -n "$FM_RC_SPAWN_PID" ]; then
    fm_rc_sleep "$FM_RC_SETTLE_TIMEOUT"
    fm_rc_pid_alive "$FM_RC_SPAWN_PID" && return 0
  fi
  fm_rc_log "launch failed: new session pid=${FM_RC_SPAWN_PID:-none} exited within ${FM_RC_SETTLE_TIMEOUT}s, so no session is running now; see ${logfile:-the launch command (no --log given)}"
  return 1
}

# fm_rc_wait_dead <timeout> <pid...>: 0 once none of the listed PIDs is alive,
# 1 on timeout. Polls at 1s granularity.
fm_rc_wait_dead() {
  local timeout=$1
  shift
  local -a pids=("$@")
  local waited=0 any_alive pid
  while :; do
    any_alive=0
    for pid in ${pids[@]+"${pids[@]}"}; do
      fm_rc_pid_alive "$pid" && any_alive=1
    done
    [ "$any_alive" = 0 ] && return 0
    [ "$waited" -lt "$timeout" ] || return 1
    fm_rc_sleep 1
    waited=$((waited + 1))
  done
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

# fm_rc_stop_all <pid...>: stop every listed tree; 1 if any survived.
fm_rc_stop_all() {
  local pid stopped=0
  for pid in "$@"; do
    if fm_rc_stop_tree "$pid"; then
      fm_rc_log "stopped old session pid=$pid"
    else
      fm_rc_log "old session pid=$pid still alive after SIGINT/SIGTERM; refusing to launch"
      stopped=1
    fi
  done
  return "$stopped"
}

# fm_rc_restart_launch <name> <glob> <cmd> <logfile>: the --launch restart,
# run under the restart lock.
fm_rc_restart_launch() {
  local rc
  fm_rc_lock || return 1
  _fm_rc_restart_launch "$@"
  rc=$?
  fm_rc_unlock
  return "$rc"
}
_fm_rc_restart_launch() {
  local name=$1 glob=$2 launch=$3 logfile=$4
  local -a words=() old=()
  local bad
  read -r -a words <<<"$launch"
  if bad=$(fm_rc_resume_words ${words[@]+"${words[@]}"}); then
    fm_rc_log "refusing to restart: --launch word '$bad' would resume old context (--resume/--continue/-r/-c are never allowed)"
    return 1
  fi
  mapfile -t old < <(fm_rc_find "$name" "$glob" || true)
  if [ -n "$FM_RC_OPT_PANE" ] && [ "${#old[@]}" -eq 0 ]; then
    fm_rc_log "refusing to restart: --pane $FM_RC_OPT_PANE matched no provable session; nothing was stopped or launched"
    return 1
  fi
  fm_rc_check_expected ${old[@]+"${old[@]}"} || return 1
  fm_rc_refuse_ancestors ${old[@]+"${old[@]}"} || return 1
  if ! fm_rc_log_ok "$logfile"; then
    fm_rc_log "refusing to restart: --log '$logfile' is not writable; old session left running"
    return 1
  fi
  fm_rc_stop_all ${old[@]+"${old[@]}"} || return 1
  FM_RC_SPAWN_PID=""
  fm_rc_spawn "$launch" "$logfile"
  fm_rc_settled "$logfile" || return 1
  fm_rc_log "launched fresh session pid=$FM_RC_SPAWN_PID"
  printf '%s\n' "$FM_RC_SPAWN_PID"
}

# fm_rc_restart_same <name> <glob> <logfile> <keep-var...>: the --relaunch-same
# restart, run under the restart lock.
fm_rc_restart_same() {
  local rc
  fm_rc_lock || return 1
  _fm_rc_restart_same "$@"
  rc=$?
  fm_rc_unlock
  return "$rc"
}
_fm_rc_restart_same() {
  local name=$1 glob=$2 logfile=$3
  shift 3
  local -a keep=(CLAUDE_CONFIG_DIR) old=() argv=() unsets=("${FM_RC_SCRUB_ENV[@]}") sets=() envargs=()
  local var pid cwd val bad nclaude
  for var in "$@"; do
    if ! fm_rc_env_name_ok "$var"; then
      fm_rc_log "refusing to restart: --keep-env '$var' is not a plain non-credential variable name"
      return 2
    fi
    [ "$var" = CLAUDE_CONFIG_DIR ] || keep+=("$var")
  done
  mapfile -t old < <(fm_rc_find "$name" "$glob" || true)
  if [ "${#old[@]}" -ne 1 ]; then
    fm_rc_log "refusing to restart: --relaunch-same needs exactly one matched session, found ${#old[@]}"
    return 1
  fi
  pid=${old[0]}
  fm_rc_check_expected "$pid" || return 1
  fm_rc_refuse_ancestors "$pid" || return 1
  if [ ! -r "$FM_RC_PROC_ROOT/$pid/cmdline" ]; then
    fm_rc_log "refusing to restart: cannot read $FM_RC_PROC_ROOT/$pid/cmdline"
    return 1
  fi
  mapfile -d '' -t argv <"$FM_RC_PROC_ROOT/$pid/cmdline"
  if [ "${#argv[@]}" -eq 0 ]; then
    fm_rc_log "refusing to restart: empty argv for pid=$pid"
    return 1
  fi
  if ! nclaude=$(fm_rc_claude_words "${argv[@]}"); then
    fm_rc_log "refusing to restart: pid=$pid argv[0] '${argv[0]}' is not a Claude executable"
    return 1
  fi
  if bad=$(fm_rc_resume_words claude "${argv[@]:$nclaude}"); then
    fm_rc_log "refusing to restart: pid=$pid argv word '$bad' would resume old context (--resume/--continue/-r/-c)"
    return 1
  fi
  if ! fm_rc_exec_ok "${argv[0]}"; then
    fm_rc_log "refusing to restart: pid=$pid argv[0] '${argv[0]}' does not resolve to an executable here; old session left running"
    return 1
  fi
  cwd=$(readlink "$FM_RC_PROC_ROOT/$pid/cwd" 2>/dev/null) || cwd=''
  if [ -z "$cwd" ] || [ ! -d "$cwd" ]; then
    fm_rc_log "refusing to restart: cannot read working directory of pid=$pid"
    return 1
  fi
  if [ ! -r "$FM_RC_PROC_ROOT/$pid/environ" ]; then
    fm_rc_log "refusing to restart: cannot read environment of pid=$pid"
    return 1
  fi
  # A pane-scoped restart keeps the pane identity variables the old process
  # carried, so the replacement still belongs to that pane on later reads.
  if [ -n "$FM_RC_OPT_PANE" ]; then
    for var in HERDR_PANE_ID TMUX_PANE; do
      if fm_rc_proc_env "$pid" "$var" >/dev/null 2>&1; then
        case " ${keep[*]} " in *" $var "*) ;; *) keep+=("$var") ;; esac
      fi
    done
  fi
  # env(1) stops reading options at its first NAME=VALUE, so every -u must
  # precede every assignment.
  for var in "${keep[@]}"; do
    if val=$(fm_rc_proc_env "$pid" "$var"); then
      sets+=("$var=$val")
    else
      unsets+=(-u "$var")
    fi
  done
  envargs=("${unsets[@]}" ${sets[@]+"${sets[@]}"})
  if ! fm_rc_log_ok "$logfile"; then
    fm_rc_log "refusing to restart: --log '$logfile' is not writable; old session left running"
    return 1
  fi
  if ! fm_rc_auth_ok "${envargs[@]}" -- "${argv[@]:0:$nclaude}"; then
    fm_rc_log "refusing to restart: claude auth status for pid=$pid's account does not report authMethod claude.ai, so Remote Control could not re-register; old session left running"
    return 1
  fi
  fm_rc_stop_all "$pid" || return 1
  FM_RC_SPAWN_PID=""
  fm_rc_spawn_argv "$cwd" "$logfile" "${envargs[@]}" -- "${argv[@]}"
  fm_rc_settled "$logfile" || return 1
  fm_rc_log "relaunched same session command pid=$FM_RC_SPAWN_PID"
  printf '%s\n' "$FM_RC_SPAWN_PID"
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  mode=""
  name=""
  glob=""
  launch=""
  same=0
  logfile=""
  keep=()
  need_value() {
    if [ "$2" -lt 2 ]; then
      printf 'fm-remote-control-restart.sh: %s needs a value\n' "$1" >&2
      exit 2
    fi
  }
  need_nonempty() {  # <option> <value>
    if [ -z "$2" ]; then
      printf 'fm-remote-control-restart.sh: %s needs a non-empty value\n' "$1" >&2
      exit 2
    fi
  }
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --detect) mode=detect; shift ;;
      --restart) mode=restart; shift ;;
      --name) need_value "$1" "$#"; need_nonempty "$1" "${2:-}"; name=$2; shift 2 ;;
      --name-glob) need_value "$1" "$#"; need_nonempty "$1" "${2:-}"; glob=$2; shift 2 ;;
      --launch) need_value "$1" "$#"; launch=$2; shift 2 ;;
      --relaunch-same) same=1; shift ;;
      --keep-env) need_value "$1" "$#"; keep+=("$2"); shift 2 ;;
      --pane) need_value "$1" "$#"; need_nonempty "$1" "${2:-}"; FM_RC_OPT_PANE=$2; shift 2 ;;
      --expect-pid) need_value "$1" "$#"; need_nonempty "$1" "${2:-}"; FM_RC_OPT_EXPECT_PID=$2; shift 2 ;;
      --log) need_value "$1" "$#"; logfile=$2; shift 2 ;;
      --help|-h) fm_rc_usage; exit 0 ;;
      *) printf 'fm-remote-control-restart.sh: unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
  done
  [ -n "$mode" ] || { fm_rc_usage >&2; exit 2; }
  if [ -n "$name" ] && [ -n "$glob" ]; then
    fm_rc_log "--name and --name-glob are mutually exclusive"; exit 2
  fi
  [ -n "$name$glob" ] || [ -n "$FM_RC_OPT_PANE" ] || { fm_rc_log "--$mode requires --name, --name-glob or --pane"; exit 2; }
  case "$FM_RC_OPT_EXPECT_PID" in
    '') ;;
    *[!0-9]*|0) fm_rc_log "--expect-pid must be a positive integer"; exit 2 ;;
  esac
  if [ -n "$FM_RC_OPT_EXPECT_PID" ] && [ "$mode" != restart ]; then
    fm_rc_log "--expect-pid applies only to --restart"; exit 2
  fi
  case "$mode" in
    detect)
      fm_rc_find "$name" "$glob"
      exit $?
      ;;
    restart)
      if [ "$same" = 1 ] && [ -n "$launch" ]; then
        fm_rc_log "--launch and --relaunch-same are mutually exclusive"; exit 2
      fi
      if [ "$same" = 1 ]; then
        fm_rc_restart_same "$name" "$glob" "$logfile" ${keep[@]+"${keep[@]}"}
        exit $?
      fi
      [ -n "$launch" ] || { fm_rc_log "--restart requires --launch or --relaunch-same"; exit 2; }
      [ "${#keep[@]}" -eq 0 ] || { fm_rc_log "--keep-env applies only to --relaunch-same"; exit 2; }
      fm_rc_restart_launch "$name" "$glob" "$launch" "$logfile"
      exit $?
      ;;
  esac
fi
