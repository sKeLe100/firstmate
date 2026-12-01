#!/usr/bin/env bash
# fm-nm-host.sh - choose a no-mistakes validation host with a free slot and
# run a no-mistakes command there, or report slot availability.
#
# Why: PC01's no-mistakes daemon has a fixed number of concurrent run slots
# (max_concurrent_runs). When every slot is held, new runs queue for hours
# behind them. PC02 already carries test/lint offload work, and a second
# no-mistakes daemon there adds validation slots in parallel with PC01's. This
# script is the routing seam: it reads each host's fresh slot usage and sends a
# new run to the first host with a free slot, so the two daemons are used
# together instead of PC01 alone.
#
# The second daemon and its mirrored files live on PC02; a project validated
# there is mirrored into a clone on PC02's largest external drive (see
# config/validation-hosts below). Commands run on the chosen host, so the
# no-mistakes CLI, its daemon socket and its gate repository all live on that
# host; nothing relies on a filesystem being shared between the two machines.
#
# Usage:
#   fm-nm-host.sh status
#   fm-nm-host.sh select
#   fm-nm-host.sh exec [--host <name>] [--] <no-mistakes args...>
#   fm-nm-host.sh sync
#   fm-nm-host.sh reset
#
# status   Prints one line per configured host:
#            <name> health=<ok|down> active=<n> max=<n> free=<n>
#          Exit 0 when at least one host is healthy, 1 otherwise.
# select   Prints the name of the first healthy host with a free slot, primary
#          first. Exit 1 when no configured host has a free slot.
# exec     Runs a no-mistakes command on the chosen host. The host choice is
#          sticky per worktree: the first exec selects a host and records it, so
#          later status/respond/sync calls for the same worktree keep talking to
#          the same daemon even when slot counts change. --host forces a host
#          for that invocation. For a remote host the current commit is pushed
#          into that host's project mirror, a per-branch worktree is created
#          there, and the command runs in it.
# sync     Fast-forwards the current branch from origin after a remote run
#          pushed fixes (the pipeline push target), refusing a non-fast-forward.
# reset    Clears the sticky host choice for this worktree.
#
# config/validation-hosts is home-local, gitignored and optional. Without it the
# only host is the local no-mistakes daemon (PC01) and behavior is unchanged.
# It is a key=value file; the primary block is this host, the overflow block is
# the second daemon:
#
#   primary_name=pc01
#   primary_ssh=                       # empty or "-" means this host
#   primary_nm_home=/home/sean/.no-mistakes
#   primary_max=4
#   overflow_name=pc02
#   overflow_ssh=pc02
#   overflow_nm_home=/home/sean_/fm-validation/nm-home
#   overflow_max=4
#   overflow_mirror_root=/mnt/e/fm-validation/clones
#
# <phase>_max is the daemon's max_concurrent_runs for that host. A missing or
# unreadable slot reading is treated as no free slot (fail closed) so a blip
# cannot overfill a host. A missing overflow block disables overflow. Remote
# project mirrors live under overflow_mirror_root; their per-branch worktrees
# live beside it under ../worktrees.
#
# Environment overrides (for tests):
#   FM_CONFIG_OVERRIDE   config directory holding validation-hosts
#   FM_NM_HOST_STATE_DIR directory for the per-worktree sticky host record
#
# Exit codes: 0 success; 1 no host free / not healthy; 2 usage or config error;
# 3 remote mirroring failure.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
# Config lives in the Firstmate home, not the disposable task worktree: when a
# worker runs this from a worktree, resolve the home from the shared git common
# dir so the operationally configured overflow host is visible.
if [ -n "${FM_CONFIG_OVERRIDE:-}" ]; then
  CONFIG_DIR=$FM_CONFIG_OVERRIDE
else
  CONFIG_HOME="${FM_HOME:-}"
  if [ -z "$CONFIG_HOME" ]; then
    common=$(git -C "$SCRIPT_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common=""
    case "$common" in
      */.git) CONFIG_HOME=$(dirname "$common") ;;
    esac
  fi
  [ -n "$CONFIG_HOME" ] || CONFIG_HOME=$FM_ROOT
  CONFIG_DIR="$CONFIG_HOME/config"
fi
CONFIG_FILE="$CONFIG_DIR/validation-hosts"

usage() {
  awk 'NR > 1 { if ($0 == "set -u") exit; sub(/^# ?/, ""); print }' "$0"
}

die_usage() { echo "fm-nm-host.sh: $*" >&2; exit 2; }

trim() {
  local s=${1:-}
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Host records, filled by load_config in primary-then-overflow order.
HOST_NAMES=()
HOST_SSH=()
HOST_HOMES=()
HOST_MAX=()
HOST_MIRROR=()

add_host() {  # <name> <ssh> <home> <max> <mirror>
  local name ssh home max mirror
  name=$(trim "$1"); ssh=$(trim "$2"); home=$(trim "$3"); max=$(trim "$4"); mirror=$(trim "$5")
  [ -n "$name" ] || die_usage "host name is empty"
  [ -n "$home" ] || die_usage "host $name has no nm_home"
  case "$max" in ''|*[!0-9]*) die_usage "host $name max must be a positive integer: $max" ;; esac
  [ "$max" -gt 0 ] || die_usage "host $name max must be positive"
  case "$ssh" in -) ssh="" ;; esac
  HOST_NAMES+=("$name")
  HOST_SSH+=("$ssh")
  HOST_HOMES+=("$home")
  HOST_MAX+=("$max")
  HOST_MIRROR+=("$mirror")
}

load_config() {
  local name=pc01 ssh="" home="${NM_HOME:-$HOME/.no-mistakes}" max=4 mirror=""
  local oname="" ossh="" ohome="" omax="" omirror=""
  local line key value
  if [ -f "$CONFIG_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line=$(trim "$line")
      case "$line" in ''|\#*) continue ;; esac
      case "$line" in
        *=*) ;;
        *) die_usage "malformed line in $CONFIG_FILE: $line" ;;
      esac
      key=${line%%=*}
      value=$(trim "${line#*=}")
      case "$key" in
        primary_name) name=$value ;;
        primary_ssh) ssh=$value ;;
        primary_nm_home) home=$value ;;
        primary_max) max=$value ;;
        primary_mirror_root) mirror=$value ;;
        overflow_name) oname=$value ;;
        overflow_ssh) ossh=$value ;;
        overflow_nm_home) ohome=$value ;;
        overflow_max) omax=$value ;;
        overflow_mirror_root) omirror=$value ;;
        *) die_usage "unknown key in $CONFIG_FILE: $key" ;;
      esac
    done < "$CONFIG_FILE"
  fi
  add_host "$name" "$ssh" "$home" "$max" "$mirror"
  if [ -n "$oname" ]; then
    add_host "$oname" "$ossh" "${ohome:-}" "${omax:-4}" "$omirror"
  fi
}

host_is_remote() {  # <index>
  [ -n "${HOST_SSH[$1]}" ]
}

# Count the non-terminal runs in a state database. Every such run holds a
# validation slot, including one parked at an approval gate. Prints the count,
# or nothing when the read fails (the caller then treats the host as full).
count_active_runs() {  # <db>
  python3 - "$1" <<'PY' 2>/dev/null
import sqlite3, sys
try:
    c = sqlite3.connect('file:' + sys.argv[1] + '?mode=ro', uri=True)
    print(c.execute(
        "select count(*) from runs where status not in ('completed','failed','cancelled')"
    ).fetchone()[0])
except Exception:
    pass
PY
}

host_active() {  # <index>
  local home=${HOST_HOMES[$1]} ssh=${HOST_SSH[$1]}
  if [ -z "$ssh" ]; then
    count_active_runs "$home/state.sqlite"
  else
    ssh -o BatchMode=yes -o ConnectTimeout=5 "$ssh" "python3 - '$home/state.sqlite'" <<'PY' 2>/dev/null
import sqlite3, sys
try:
    c = sqlite3.connect('file:' + sys.argv[1] + '?mode=ro', uri=True)
    print(c.execute(
        "select count(*) from runs where status not in ('completed','failed','cancelled')"
    ).fetchone()[0])
except Exception:
    pass
PY
  fi
}

host_healthy() {  # <index>
  local home=${HOST_HOMES[$1]} ssh=${HOST_SSH[$1]}
  if [ -z "$ssh" ]; then
    NM_HOME="$home" no-mistakes daemon status >/dev/null 2>&1
  else
    ssh -o BatchMode=yes -o ConnectTimeout=5 "$ssh" \
      "NM_HOME='$home' no-mistakes daemon status" >/dev/null 2>&1
  fi
}

# Free slot count, or empty when health or the reading is unavailable.
host_free() {  # <index>
  local i=$1 active free
  host_healthy "$i" || return 0
  active=$(host_active "$i")
  case "$active" in ''|*[!0-9]*) return 0 ;; esac
  free=$(( HOST_MAX[i] - active ))
  [ "$free" -ge 0 ] || free=0
  printf '%s' "$free"
}

cmd_status() {
  local i healthy_any=1 health active free
  for i in "${!HOST_NAMES[@]}"; do
    health=down active='?' free='?'
    if host_healthy "$i"; then
      health=ok
      active=$(host_active "$i")
      case "$active" in ''|*[!0-9]*) active='?' ;; esac
    fi
    if [ "$health" = ok ] && [ "$active" != "?" ]; then
      free=$(( HOST_MAX[i] - active ))
      [ "$free" -ge 0 ] || free=0
    fi
    printf '%s health=%s active=%s max=%s free=%s\n' \
      "${HOST_NAMES[$i]}" "$health" "$active" "${HOST_MAX[$i]}" "$free"
    [ "$health" = ok ] && healthy_any=0
  done
  return "$healthy_any"
}

cmd_select() {
  local i free
  for i in "${!HOST_NAMES[@]}"; do
    free=$(host_free "$i")
    if [ -n "$free" ] && [ "$free" -gt 0 ]; then
      printf '%s\n' "${HOST_NAMES[$i]}"
      return 0
    fi
  done
  echo "fm-nm-host.sh: no validation host has a free slot" >&2
  return 1
}

host_index_by_name() {  # <name>
  local i
  for i in "${!HOST_NAMES[@]}"; do
    if [ "${HOST_NAMES[$i]}" = "$1" ]; then printf '%s\n' "$i"; return 0; fi
  done
  return 1
}

# Per-worktree sticky host record, stored in the worktree's own git dir so two
# task worktrees never share a choice.
sticky_file() {
  local wt=${1:-.} gitdir
  if [ -n "${FM_NM_HOST_STATE_DIR:-}" ]; then
    printf '%s/%s\n' "$FM_NM_HOST_STATE_DIR" "$(printf '%s' "$(cd "$wt" && pwd -P)" | cksum | cut -d' ' -f1)"
    return 0
  fi
  gitdir=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null) || return 1
  printf '%s/fm-nm-host\n' "$gitdir"
}

read_sticky() {  # <worktree>
  local f
  f=$(sticky_file "$1") || return 1
  [ -r "$f" ] || return 1
  tr -d '\n' < "$f"
}

write_sticky() {  # <worktree> <host>
  local f
  f=$(sticky_file "$1") || return 1
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 1
  printf '%s\n' "$2" > "$f"
}

clear_sticky() {  # <worktree>
  local f
  f=$(sticky_file "$1") || return 1
  rm -f "$f"
}

# Project mirror name from the worktree's origin URL basename, falling back to
# the main-repo directory name.
project_key() {  # <worktree>
  local wt=$1 url name
  url=$(git -C "$wt" remote get-url origin 2>/dev/null) || url=""
  name=${url##*/}
  name=${name%.git}
  if [ -z "$name" ]; then
    name=$(basename "$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null)")
  fi
  printf '%s\n' "${name//[^A-Za-z0-9._-]/_}"
}

# Ensure the remote project mirror clone exists and is a no-mistakes gate.
ensure_remote_mirror() {  # <index> <worktree>
  local i=$1 wt=$2 ssh=${HOST_SSH[$1]} home=${HOST_HOMES[$1]} root=${HOST_MIRROR[$1]}
  local key mirror origin
  [ -n "$root" ] || { echo "fm-nm-host.sh: host ${HOST_NAMES[$i]} has no mirror root" >&2; return 3; }
  key=$(project_key "$wt")
  mirror="$root/$key"
  origin=$(git -C "$wt" remote get-url origin 2>/dev/null) || origin=""
  if ! ssh -o BatchMode=yes -o ConnectTimeout=8 "$ssh" "test -d '$mirror/.git'" 2>/dev/null; then
    [ -n "$origin" ] || { echo "fm-nm-host.sh: worktree has no origin to mirror" >&2; return 3; }
    if ! ssh -o BatchMode=yes "$ssh" "mkdir -p '$root' && git clone -q '$origin' '$mirror'" 2>/dev/null; then
      echo "fm-nm-host.sh: failed to create mirror $ssh:$mirror" >&2
      return 3
    fi
    ssh -o BatchMode=yes "$ssh" "cd '$mirror' && NM_HOME='$home' no-mistakes init" >/dev/null 2>&1 \
      || { echo "fm-nm-host.sh: failed to init gate in $ssh:$mirror" >&2; return 3; }
  fi
  printf '%s\n' "$mirror"
}

# Push the current commit and run a command in a per-branch worktree on the
# remote host.
exec_remote() {  # <index> <worktree> <args...>
  local i=$1 wt=$2
  shift 2
  local ssh=${HOST_SSH[$i]} home=${HOST_HOMES[$i]} root=${HOST_MIRROR[$i]}
  local mirror branch sha slug remote_wt quoted parent
  mirror=$(ensure_remote_mirror "$i" "$wt") || return $?
  branch=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null) || { echo "fm-nm-host.sh: cannot read current branch" >&2; return 3; }
  [ "$branch" != HEAD ] || { echo "fm-nm-host.sh: cannot route a detached HEAD" >&2; return 3; }
  sha=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || { echo "fm-nm-host.sh: cannot read HEAD" >&2; return 3; }
  slug=${branch//\//_}
  parent=$(dirname "$root")
  remote_wt="${parent%/}/worktrees/$(project_key "$wt")/$slug"
  if ! git -C "$wt" push --force "$ssh:$mirror" "$sha:refs/fmvalidation/$branch" >/dev/null 2>&1; then
    echo "fm-nm-host.sh: failed to push $branch to $ssh:$mirror" >&2
    return 3
  fi
  if ! ssh -o BatchMode=yes "$ssh" \
      "mkdir -p '$(dirname "$remote_wt")' && cd '$mirror' && git worktree remove --force '$remote_wt' >/dev/null 2>&1; git worktree prune; git worktree add --force -B '$branch' '$remote_wt' 'refs/fmvalidation/$branch'" >/dev/null 2>&1; then
    echo "fm-nm-host.sh: failed to prepare worktree $ssh:$remote_wt" >&2
    return 3
  fi
  quoted=$(printf '%q ' "$@")
  ssh -o BatchMode=yes "$ssh" "cd '$remote_wt' && NM_HOME='$home' no-mistakes $quoted"
}

cmd_exec() {
  local forced="" i host wt
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --host) [ "$#" -ge 2 ] || die_usage "--host requires a name"; forced=$2; shift 2 ;;
      --) shift; break ;;
      *) break ;;
    esac
  done
  [ "$#" -gt 0 ] || die_usage "exec requires a no-mistakes command"
  wt=$(pwd -P)
  if [ -n "$forced" ]; then
    host=$forced
  else
    host=$(read_sticky "$wt" 2>/dev/null) || host=""
    [ -n "$host" ] || host=$(cmd_select) || return 1
  fi
  i=$(host_index_by_name "$host") || die_usage "unknown host: $host"
  [ -n "$forced" ] || write_sticky "$wt" "$host" 2>/dev/null || true
  if host_is_remote "$i"; then
    exec_remote "$i" "$wt" "$@"
  else
    NM_HOME="${HOST_HOMES[$i]}" no-mistakes "$@"
  fi
}

cmd_sync() {
  local wt host i branch
  wt=$(pwd -P)
  host=$(read_sticky "$wt" 2>/dev/null) || host=""
  [ -n "$host" ] || die_usage "sync needs a routed worktree; run exec first"
  i=$(host_index_by_name "$host") || die_usage "unknown host: $host"
  host_is_remote "$i" || { echo "fm-nm-host.sh: $host is local; use no-mistakes axi sync" >&2; return 1; }
  branch=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null) || return 1
  git -C "$wt" fetch -q origin "$branch" 2>/dev/null || return 1
  git -C "$wt" merge --ff-only "origin/$branch" 2>&1
}

cmd_reset() {
  clear_sticky "$(pwd -P)" && echo "cleared"
}

main() {
  [ "$#" -gt 0 ] || { usage >&2; exit 2; }
  local cmd=$1
  shift
  case "$cmd" in
    -h|--help|help) usage; exit 0 ;;
    status) load_config; cmd_status ;;
    select) load_config; cmd_select ;;
    exec) load_config; cmd_exec "$@" ;;
    sync) load_config; cmd_sync ;;
    reset) cmd_reset ;;
    *) die_usage "unknown command: $cmd" ;;
  esac
}

main "$@"
