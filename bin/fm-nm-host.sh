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
#            <name> health=<ok|down> active=<n|?> max=<n> free=<n|?>
#            [unavailable=yes]
#          `active` and `free` print `?` when that reading cannot be taken.
#          `unavailable=yes` marks the overflow host while the captain's PC02
#          personal-use switch is on or unreadable, which selection treats as
#          full.
#          Exit 0 when at least one host is healthy, 1 otherwise.
# select   Prints the name of the first healthy host with a free slot, primary
#          first. Exit 1 when no configured host has a free slot.
# exec     Runs a no-mistakes command on the chosen host and records that host
#          in the worktree once the command is ready to run, so later
#          status/respond/logs/sync calls keep talking to the same daemon even
#          when slot counts change. A run-starting command keeps the record only
#          while it continues work already on the recorded host: `axi retry`
#          reuses that run's preserved worktree, and the top-level `rerun` on a
#          remote host keeps the same daemon but rebuilds the worktree from the
#          local commit (it refuses while the branch has an active run there),
#          while a repeated `axi run` reattaches while the branch has an active
#          run there. A local `rerun` is forwarded to the local primary daemon
#          unchanged, leaving its own active run for that daemon to decide. Any
#          other `axi run` selects a host again by current slot availability and
#          records the new choice, so a finished run never pins later runs to a
#          full host; a `rerun` with no recorded host goes to the primary, whose
#          daemon owns the selected prior run. A non-run
#          exec records nothing: it follows the recorded host, or the local
#          primary when there is none. --host forces a host for that invocation,
#          and a forced run is recorded like a selected one, so later calls
#          without --host reach it too. A forced host is used as given: it
#          overrides the personal-use check below, so a forced run still starts
#          on the overflow host while the switch is on. When no host has a free
#          slot, a run is queued on the primary host (the daemon's own queue)
#          instead of being refused.
#          For a remote host, a new run (one with no active run for this project
#          on the branch) pushes the current commit into that host's project
#          mirror, refreshes the mirror from origin, and starts in a per-branch
#          worktree. A repeated `axi run` while that branch has an active run
#          reattaches to the existing worktree untouched, and `axi retry` always
#          reuses it; every non-run command reuses it too, so polling and
#          answering never rebuild or reset the checkout a run was started from.
#          File-valued flags name files on this host, so a remote command cannot
#          read them as paths: --intent-file, --instructions-file and
#          --add-finding-file (and their =PATH forms) are rewritten to the
#          corresponding stdin form (--intent -, etc.) and the local file is fed
#          on stdin. One stdin stream cannot serve two consumers, so a rewrite
#          that would share it with another rewritten flag or with a stdin flag
#          the caller already passed (--intent -, --instructions -,
#          --add-finding -, and their =- forms) is refused with exit 3 before
#          any preparation. A stdin flag that is not contended keeps the
#          caller's piped input: it is held aside for the forwarded command, and
#          every probe and preparation step reads an empty stdin instead.
#          The forwarded command runs without the overflow host's own PC02
#          test-offload settings (FM_PC02_OFFLOAD_DISABLE, FM_PC02_HOSTNAME):
#          those describe the host's test worker, not this validation, and a
#          validation's test step must not inherit its worker's disable switch
#          or host identity.
#          A routed run-starting command never opens the overflow host for new
#          work while the captain's PC02 personal-use switch is on: a fresh run
#          selects another host, and a retry or rerun that needs that host's run
#          state is refused with exit 3 (a run forced with --host is manual
#          placement and overrides that refusal). A worktree-presence or
#          run-state reading that cannot be taken also refuses with exit 3
#          instead of reading as an absent worktree, except on the local
#          primary, where it keeps the recorded host so the local daemon
#          decides between reattaching and a new run itself.
# sync     Fast-forwards the current branch from origin after a remote run
#          pushed fixes (the pipeline push target), refusing a non-fast-forward.
# reset    Clears the sticky host choice for this worktree.
#
# config/validation-hosts is home-local, gitignored and optional. Without it the
# only host is the local no-mistakes daemon (PC01) and behavior is unchanged.
# It is a key=value file; the primary block is always this host, the overflow
# block is the second daemon:
#
#   primary_name=pc01
#   primary_nm_home=/home/<user>/.no-mistakes
#   primary_max=4
#   overflow_name=pc02
#   overflow_ssh=pc02
#   overflow_nm_home=/home/<user>/fm-validation/nm-home
#   overflow_max=4
#   overflow_mirror_root=/mnt/<drive>/fm-validation/clones
#
# The captain's PC02 personal-use switch stops validation routing too, not only
# test offload: bin/fm-pc02-personal-use.sh owns that switch, and its status for
# the overflow host is asked fresh here, so selection treats the host as full
# while the switch is on, and a routed run-starting command that can only
# continue on the overflow host is refused instead of starting new work there
# (a run forced with --host is manual placement and overrides that refusal).
#
# <phase>_max is the daemon's max_concurrent_runs for that host. A missing or
# unreadable slot reading is treated as no free slot (fail closed) so a blip
# cannot overfill a host. A missing overflow block disables overflow. Remote
# project mirrors live under overflow_mirror_root, named from the project's
# origin URL; their per-branch worktrees live beside that host's no-mistakes
# home under ../worktrees, on its POSIX filesystem.
#
# Every remote command runs through the remote login shell, where the host's
# no-mistakes and python3 are installed, and through bin/fm-timeout-lib.sh, so a
# wedged probe or preparation cannot block selection indefinitely.
#
# Environment overrides:
#   FM_CONFIG_OVERRIDE   config directory holding validation-hosts
#   FM_HOME              Firstmate home used to find config from a worktree
#   FM_ROOT_OVERRIDE     fallback home when neither of the above resolves
#
# Exit codes: 0 status has a healthy host; 1 select found no free slot;
# 2 usage or config error; 3 remote preparation failure, an unavailable routed
# host for new work (the PC02 personal-use switch is on or unreadable), a
# worktree/run-state reading that could not be taken or shows the worktree
# absent, for a command that needs it, or a stdin-contended file flag routed
# to a remote host (stdin is a single stream). exec otherwise returns the forwarded
# no-mistakes (or ssh) status unchanged, so a command's own 1 or higher code is
# not remapped.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

# Remote phase bounds in seconds. A probe or a preparation step must never
# block selection indefinitely, while a validation run may legitimately last
# hours.
REMOTE_PROBE_SECS=10
REMOTE_PREP_SECS=900
REMOTE_RUN_SECS=86400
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
warn() { echo "fm-nm-host.sh: $*" >&2; }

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
        primary_ssh) [ -z "$value" ] || [ "$value" = - ] || die_usage "primary_ssh must be empty: the primary is always this host (use overflow_ssh for the second host)" ;;
        primary_nm_home) home=$value ;;
        primary_max) max=$value ;;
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

# One owner for every remote invocation: the remote login shell carries the
# PATH where no-mistakes and python3 are installed, and the repo's bounded
# runner keeps a wedged connection from blocking selection or preparation.
remote_ssh() {  # <seconds> <ssh-target> <command>
  fm_run_timed "$1" ssh -o BatchMode=yes -o ConnectTimeout=8 "$2" \
    "bash -lc $(printf '%q' "$3")"
}

# The no-mistakes terminal run statuses, kept in step with
# internal/types.RunStatus.Terminal in the no-mistakes source. A run in any
# other status still holds a daemon slot, including one parked at a gate.
# With a database alone this counts every non-terminal run on the host. With a
# repository's working path and a branch it counts only that repository's runs
# on that branch, so a run in another mirrored project never marks this
# project's worktree as attached. A scoped count prints nothing when that
# repository is not registered, so an unverifiable identity is never read as
# "no active run".
active_query() {
  cat <<'PY'
import sqlite3, sys
TERMINAL = ('completed', 'failed', 'cancelled', 'checks_passed',
            'ci_monitor_interrupted', 'handed_off')
try:
    c = sqlite3.connect('file:' + sys.argv[1] + '?mode=ro', uri=True)
    marks = ','.join('?' * len(TERMINAL))
    if len(sys.argv) > 2:
        repo = c.execute('select id from repos where working_path = ?',
                         (sys.argv[2],)).fetchone()
        if repo is None:
            raise LookupError('repository identity is not registered')
        sql = ('select count(*) from runs where repo_id = ? and branch = ?'
               ' and status not in (' + marks + ')')
        args = (repo[0], sys.argv[3]) + TERMINAL
    else:
        sql = 'select count(*) from runs where status not in (' + marks + ')'
        args = TERMINAL
    print(c.execute(sql, args).fetchone()[0])
except Exception:
    pass
PY
}

host_active() {  # <index>
  local home=${HOST_HOMES[$1]} ssh=${HOST_SSH[$1]}
  if [ -z "$ssh" ]; then
    active_query | python3 - "$home/state.sqlite" 2>/dev/null
  else
    active_query | remote_ssh "$REMOTE_PROBE_SECS" "$ssh" \
      "python3 - $(printf '%q' "$home/state.sqlite")" 2>/dev/null
  fi
}

host_healthy() {  # <index>
  local home=${HOST_HOMES[$1]} ssh=${HOST_SSH[$1]}
  if [ -z "$ssh" ]; then
    NM_HOME="$home" no-mistakes daemon status >/dev/null 2>&1
  else
    remote_ssh "$REMOTE_PROBE_SECS" "$ssh" \
      "NM_HOME=$(printf '%q' "$home") no-mistakes daemon status" >/dev/null 2>&1
  fi
}

# 0 when the overflow host is manually unavailable for validation because the
# captain's PC02 personal-use switch is on. bin/fm-pc02-personal-use.sh owns
# that switch, so this asks it for the overflow host's status instead of
# restating the flag rule; anything other than a clean "off" counts as
# unavailable, matching the fail-closed rule for slot readings.
host_unavailable() {  # <index>
  local i=$1 ssh=${HOST_SSH[$1]:-} owner="$SCRIPT_DIR/fm-pc02-personal-use.sh" switch
  [ "$i" -gt 0 ] || return 1
  [ -n "$ssh" ] || return 1
  [ -x "$owner" ] || return 0
  switch=$(FM_PC02_OFFLOAD_HOST="$ssh" fm_run_timed 10 "$owner" status 2>/dev/null) || return 0
  [ "$switch" != off ]
}

# Free slot count, or empty when health or the reading is unavailable.
host_free() {  # <index>
  local i=$1 active free
  host_unavailable "$i" && return 0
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
    if [ "$health" = ok ] && [ "$active" != '?' ]; then
      free=$(( HOST_MAX[i] - active ))
      [ "$free" -ge 0 ] || free=0
    fi
    local extra=""
    host_unavailable "$i" && extra=" unavailable=yes"
    printf '%s health=%s active=%s max=%s free=%s%s\n' \
      "${HOST_NAMES[$i]}" "$health" "$active" "${HOST_MAX[$i]}" "$free" "$extra"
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
  warn "no validation host has a free slot"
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
  f=$(sticky_file "$1") || { warn "no git dir under $1; host choice not recorded"; return 1; }
  mkdir -p "$(dirname "$f")" 2>/dev/null || { warn "could not create $f"; return 1; }
  printf '%s\n' "$2" > "$f" || { warn "could not write $f"; return 1; }
}

clear_sticky() {  # <worktree>
  local f
  f=$(sticky_file "$1") || { warn "no git dir under $1"; return 1; }
  rm -f "$f"
}

# Short, filesystem-safe identity for a string, using git's own hasher so it
# is available everywhere this script can run.
identity_hash() {  # <worktree> <text>
  printf '%s' "$2" | git -C "$1" hash-object --stdin 2>/dev/null | cut -c1-12
}

# Project mirror name: the origin URL basename for readability plus a hash of
# the whole URL, so two projects sharing a repository name never share a mirror
# or worktree path. Falls back to the main-repo directory name.
project_key() {  # <worktree>
  local wt=$1 url name
  url=$(git -C "$wt" remote get-url origin 2>/dev/null) || url=""
  name=${url##*/}
  name=${name%.git}
  if [ -z "$name" ]; then
    name=$(basename "$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null)")
  fi
  name=${name//[^A-Za-z0-9._-]/_}
  printf '%s-%s\n' "${name:-repo}" "$(identity_hash "$wt" "${url:-$name}")"
}

# Per-branch worktree name: the branch made filesystem-safe plus a hash of the
# whole branch, so `fm/a/b` and `fm/a_b` never share a checkout.
branch_dir() {  # <worktree> <branch>
  local name=${2//[^A-Za-z0-9._-]/_}
  printf '%s-%s\n' "$name" "$(identity_hash "$1" "$2")"
}

# Mirror clone path on one host: the configured root plus the project identity.
mirror_path() {  # <index> <worktree>
  [ -n "${HOST_MIRROR[$1]}" ] || return 1
  printf '%s/%s\n' "${HOST_MIRROR[$1]%/}" "$(project_key "$2")"
}

# Ensure the remote project mirror clone exists and is a no-mistakes gate.
# Readiness is the gate remote, not merely .git, so an interrupted first use
# (clone succeeded, init failed) is repaired on the next call instead of being
# trusted forever.
ensure_remote_mirror() {  # <index> <worktree>
  local i=$1 wt=$2 ssh=${HOST_SSH[$1]} home=${HOST_HOMES[$1]}
  local mirror origin out
  mirror=$(mirror_path "$i" "$wt") \
    || { warn "host ${HOST_NAMES[$i]} has no mirror root"; return 3; }
  origin=$(git -C "$wt" remote get-url origin 2>/dev/null) || origin=""
  if ! remote_ssh "$REMOTE_PROBE_SECS" "$ssh" \
      "test -d $(printf '%q' "$mirror/.git")" 2>/dev/null; then
    [ -n "$origin" ] || { warn "worktree has no origin to mirror"; return 3; }
    if ! out=$(remote_ssh "$REMOTE_PREP_SECS" "$ssh" \
        "mkdir -p $(printf '%q' "$(dirname "$mirror")") && git clone -q $(printf '%q' "$origin") $(printf '%q' "$mirror")" 2>&1); then
      warn "failed to clone mirror $ssh:$mirror: $out"
      return 3
    fi
  fi
  # Repair a mirror whose gate is missing (gnu: the no-mistakes remote).
  if ! remote_ssh "$REMOTE_PROBE_SECS" "$ssh" \
      "git -C $(printf '%q' "$mirror") remote get-url no-mistakes" >/dev/null 2>&1; then
    if ! out=$(remote_ssh "$REMOTE_PREP_SECS" "$ssh" \
        "cd $(printf '%q' "$mirror") && NM_HOME=$(printf '%q' "$home") no-mistakes init" 2>&1); then
      warn "failed to init gate in $ssh:$mirror: $out"
      return 3
    fi
  fi
  printf '%s\n' "$mirror"
}

# Classify a no-mistakes command: a run-starting command prints its kind and
# returns 0, so the caller can decide whether the remote worktree needs
# preparing. A new `axi run` or a top-level `rerun` may rebuild it; a repeated
# `axi run` on an active branch reattaches, and `axi retry` always reuses it.
starts_run() {  # <args...>
  # Print the run kind so the caller can tell a fresh run (rebuild the remote
  # worktree), an active-run reattach (reuse it untouched), a retry (reuse it,
  # never rebuild) and a top-level rerun (rebuild from the local commit) apart.
  # `retry` and `rerun` are top-level no-mistakes commands; `axi` has no rerun.
  if [ "${1:-}" = rerun ]; then printf 'rerun\n'; return 0; fi
  if [ "${1:-}" = axi ]; then
    case "${2:-}" in
      run) printf 'run\n'; return 0 ;;
      retry) printf 'retry\n'; return 0 ;;
    esac
  fi
  return 1
}

any_host_healthy() {
  local i
  for i in "${!HOST_NAMES[@]}"; do
    host_healthy "$i" && return 0
  done
  return 1
}

# Host for a run that is not continuing a recorded one: the first host with a
# free slot, or the primary host's own queue when every host is full or
# unreachable. Selection asks the personal-use switch, so an unavailable
# overflow host is never chosen here.
select_run_host() {
  local host
  if host=$(cmd_select 2>/dev/null); then
    printf '%s\n' "$host"
    return 0
  fi
  host=${HOST_NAMES[0]}
  if any_host_healthy; then
    warn "all validation hosts are full; queueing on $host"
  else
    warn "no validation host daemon is healthy; queueing on $host"
  fi
  printf '%s\n' "$host"
}

# Resolve the remote identity and per-branch worktree path without contacting
# the host, so a non-run command can reuse the worktree a run prepared.
set_remote_paths() {  # <index> <worktree>
  local i=$1 wt=$2 branch
  branch=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null) || { warn "cannot read current branch"; return 3; }
  [ "$branch" != HEAD ] || { warn "cannot route a detached HEAD"; return 3; }
  REMOTE_SSH=${HOST_SSH[$i]}
  REMOTE_HOME=${HOST_HOMES[$i]}
  REMOTE_BRANCH=$branch
  # Client worktrees stay beside the mirror host's daemon home on its POSIX
  # filesystem, not on the mirror drive: the project mirror clone lives on the
  # large external drive, but a git worktree on drvfs reports mode-only changes
  # and would look dirty.
  REMOTE_WT="$(dirname "${HOST_HOMES[$i]}")/worktrees/$(project_key "$wt")/$(branch_dir "$wt" "$branch")"
  REMOTE_MIRROR=$(mirror_path "$i" "$wt" 2>/dev/null) || REMOTE_MIRROR=""
}

# Push the current commit and prepare the per-branch remote worktree. Returns 3
# when preparation fails, before anything runs, so a caller records the host
# only after this succeeds and the run's own exit status stays unambiguous.
prepare_remote() {  # <index> <worktree>
  local i=$1 wt=$2 mirror sha out
  local remote_cmd
  set_remote_paths "$i" "$wt" || return 3
  mirror=$(ensure_remote_mirror "$i" "$wt") || return 3
  sha=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || { warn "cannot read HEAD"; return 3; }
  if ! out=$(fm_run_timed "$REMOTE_PREP_SECS" git -C "$wt" push --force "$REMOTE_SSH:$mirror" \
      "$sha:refs/fmvalidation/$REMOTE_BRANCH" 2>&1); then
    warn "failed to push $REMOTE_BRANCH to $REMOTE_SSH:$mirror: $out"
    return 3
  fi
  # git refuses to add a worktree over an existing directory, and a re-cloned
  # mirror (the mirror lives on the external drive, the worktrees beside the
  # daemon home) does not know the old one, so `worktree remove` cannot clear
  # it. Drop that leftover directory too: a run always starts from the pushed
  # commit, so nothing in it is kept anyway, and leaving it would wedge every
  # later run on the branch at exit 3.
  remote_cmd="mkdir -p $(printf '%q' "$(dirname "$REMOTE_WT")") && cd $(printf '%q' "$mirror") &&
    git checkout -q --detach &&
    git fetch -q origin &&
    { git worktree remove --force $(printf '%q' "$REMOTE_WT") >/dev/null 2>&1; git worktree prune; } &&
    { [ ! -e $(printf '%q' "$REMOTE_WT") ] || rm -rf -- $(printf '%q' "$REMOTE_WT"); } &&
    git worktree add --force -B $(printf '%q' "$REMOTE_BRANCH") $(printf '%q' "$REMOTE_WT") $(printf '%q' "refs/fmvalidation/$REMOTE_BRANCH")"
  if ! out=$(remote_ssh "$REMOTE_PREP_SECS" "$REMOTE_SSH" "$remote_cmd" 2>&1); then
    warn "failed to prepare worktree $REMOTE_SSH:$REMOTE_WT: $out"
    return 3
  fi
}

# Per-branch worktree presence on the remote host: 0 present, 1 genuinely
# absent, 3 when the reading could not be taken. A bounded probe that fires or
# a transport failure must never read as an absent worktree, or a live run's
# checkout would be rebuilt and reset.
remote_worktree_state() {
  remote_ssh "$REMOTE_PROBE_SECS" "$REMOTE_SSH" \
    "test -d $(printf '%q' "$REMOTE_WT")" 2>/dev/null
  case "$?" in
    0) return 0 ;;
    1) return 1 ;;
    *) return 3 ;;
  esac
}

# 0 when the per-branch worktree exists, else 3 with a diagnostic. $1 explains
# what needed the worktree, for the genuinely absent case.
require_remote_worktree() {  # <absence hint>
  local status
  remote_worktree_state
  status=$?
  case "$status" in
    0) return 0 ;;
    1)
      warn "no remote worktree for $REMOTE_BRANCH on $REMOTE_SSH; $1"
      return 3
      ;;
    *)
      warn "could not read the worktree state on $REMOTE_SSH (status $status); refusing to treat $REMOTE_BRANCH as prepared"
      return 3
      ;;
  esac
}

# Non-terminal run count for REMOTE_BRANCH in this project's mirror on the
# remote daemon, or empty when the reading cannot be taken. Uses the remote
# host's own state database so the answer matches the daemon that would receive
# a reissued run, and the mirror's repository identity so a run in another
# mirrored project on the same branch name never counts here. Prints nothing
# when the identity is unavailable, so the caller refuses to rebuild.
remote_branch_active() {
  [ -n "$REMOTE_MIRROR" ] || return 0
  active_query | remote_ssh "$REMOTE_PROBE_SECS" "$REMOTE_SSH" \
    "python3 - $(printf '%q' "$REMOTE_HOME/state.sqlite") $(printf '%q' "$REMOTE_MIRROR") $(printf '%q' "$REMOTE_BRANCH")" 2>/dev/null
}

# 0 when this worktree's branch still has a non-terminal run on host i (so a
# run command reattaches or reuses it there), 1 when that host has no run left
# for the branch, and 3 when the reading cannot be taken so nothing may be
# rebuilt. A local host whose repository identity or branch cannot be read also
# answers 3: the local daemon then decides for itself, which is the safe
# direction. A remote host's paths are set for it on the way in.
host_run_attached() {  # <index> <worktree>
  local i=$1 wt=$2 home=${HOST_HOMES[$1]} active root branch
  if host_is_remote "$i"; then
    set_remote_paths "$i" "$wt" || return 3
    remote_worktree_state
    case "$?" in
      0) active=$(remote_branch_active) ;;
      1) return 1 ;;
      *)
        warn "could not read the worktree state on $REMOTE_SSH; refusing to rebuild an active worktree"
        return 3
        ;;
    esac
    case "$active" in
      '' | *[!0-9]*)
        warn "could not read this project's run state on $REMOTE_SSH; refusing to rebuild an active worktree"
        return 3
        ;;
      0) return 1 ;;
      *) return 0 ;;
    esac
  fi
  root=$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 3
  branch=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null) || return 3
  active=$(active_query | python3 - "$home/state.sqlite" "$(dirname "$root")" "$branch" 2>/dev/null)
  case "$active" in
    '' | *[!0-9]*) return 3 ;;
    0) return 1 ;;
    *) return 0 ;;
  esac
}

# File-valued flags name files on this host; a remote command cannot read those
# paths. Rewrite --intent-file/--instructions-file/--add-finding-file (and their
# =PATH forms) into the matching stdin flag and record the one local file to
# feed on stdin. A single stdin stream cannot serve two consumers, so a rewrite
# that would collide with another rewritten flag or with a stdin flag the caller
# already passed (--intent -, --instructions -, --add-finding -, and their =-
# forms) is refused; this runs before any preparation so a refusal never builds
# a worktree first.
REMOTE_STDIN_FILE=""
REWRITTEN_ARGS=()
rewrite_remote_file_args() {  # <no-mistakes args...>
  local -a out=()
  local arg flag path files=0 stdin_taken=""
  REMOTE_STDIN_FILE=""
  while [ "$#" -gt 0 ]; do
    arg=$1; shift
    case "$arg" in
      --intent-file|--instructions-file|--add-finding-file)
        flag=${arg%-file}
        [ "$#" -gt 0 ] || { warn "$arg needs a path"; return 3; }
        path=$1; shift
        ;;
      --intent-file=*|--instructions-file=*|--add-finding-file=*)
        flag=${arg%%-file=*}
        path=${arg#*=}
        ;;
      --intent|--instructions|--add-finding)
        out+=("$arg")
        if [ "${1:-}" = - ]; then
          out+=(-)
          stdin_taken=1
          shift
        fi
        continue
        ;;
      --intent=-|--instructions=-|--add-finding=-)
        out+=("$arg")
        stdin_taken=1
        continue
        ;;
      *)
        out+=("$arg")
        continue
        ;;
    esac
    [ -f "$path" ] || { warn "$arg file does not exist on this host: $path"; return 3; }
    REMOTE_STDIN_FILE=$path
    files=$((files + 1))
    out+=("$flag" -)
  done
  if [ "$files" -gt 1 ] || { [ "$files" -eq 1 ] && [ -n "$stdin_taken" ]; }; then
    warn "only one of --intent, --instructions and --add-finding can read stdin for a remote host, counting their -file form (stdin is one stream)"
    return 3
  fi
  REWRITTEN_ARGS=("${out[@]}")
  return 0
}

# Run the command in the prepared remote worktree and return its own status.
# When a file flag was rewritten to stdin, feed that local file to the remote
# command through the ssh stdin stream; otherwise feed the caller's own stdin
# held on fd 9, so probing never consumed it first.
run_remote() {  # <args...>
  local quoted cmd
  quoted=$(printf '%q ' "$@")
  # The overflow host's own PC02 test-offload worker exports the disable switch
  # and host identity that describe its worker, not this validation, so the
  # forwarded command's test step must not inherit them.
  cmd="cd $(printf '%q' "$REMOTE_WT") && exec env -u FM_PC02_OFFLOAD_DISABLE -u FM_PC02_HOSTNAME NM_HOME=$(printf '%q' "$REMOTE_HOME") no-mistakes $quoted"
  if [ -n "${REMOTE_STDIN_FILE:-}" ]; then
    remote_ssh "$REMOTE_RUN_SECS" "$REMOTE_SSH" "$cmd" < "$REMOTE_STDIN_FILE"
  else
    remote_ssh "$REMOTE_RUN_SECS" "$REMOTE_SSH" "$cmd" <&9
  fi
}

cmd_exec() {
  local forced="" host="" wt run=0 kind="" recorded="" reattach=0 i attached
  if [ -e /dev/fd/0 ]; then exec 9<&0; else exec 9</dev/null; fi
  exec 0</dev/null
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --host) [ "$#" -ge 2 ] || die_usage "--host requires a name"; forced=$2; shift 2 ;;
      --) shift; break ;;
      *) break ;;
    esac
  done
  [ "$#" -gt 0 ] || die_usage "exec requires a no-mistakes command"
  kind=$(starts_run "$@") || kind=""
  [ -n "$kind" ] && run=1
  wt=$(pwd -P)
  if [ -n "$forced" ]; then
    host=$forced
  else
    recorded=$(read_sticky "$wt" 2>/dev/null) || recorded=""
    host=$recorded
  fi
  if { [ "$kind" = run ] || [ "$kind" = rerun ]; } && [ -n "$host" ]; then
    i=$(host_index_by_name "$host") || die_usage "unknown host: $host (run reset if the host was removed)"
    attached=0
    host_run_attached "$i" "$wt" || attached=$?
    case "$attached" in
      0)
        if [ "$kind" = rerun ]; then
          if host_is_remote "$i"; then
            warn "refusing to rerun on $host while this branch has an active run there (rerun would rebuild its worktree); use axi run to reattach or wait for it to finish"
            return 3
          fi
        else
          reattach=1
        fi
        ;;
      1)
        # No active run on the recorded host. A plain run re-selects by slots;
        # a rerun keeps the recorded host because its selected prior run lives
        # there and the worktree is rebuilt from the local commit.
        if [ "$kind" = run ]; then
          [ -n "$forced" ] || host=""
        fi
        ;;
      3)
        if host_is_remote "$i"; then return 3; fi
        ;;
    esac
  fi
  if [ -z "$host" ]; then
    if [ "$run" = 1 ]; then
      if [ "$kind" = rerun ]; then
        # Rerun selects a prior run of this branch; with no record it belongs to
        # the primary, whose daemon owns that selection, not a host that never
        # ran the branch.
        host=${HOST_NAMES[0]}
      else
        host=$(select_run_host)
      fi
    else
      # A non-run command with no routed run belongs to the local primary.
      host=${HOST_NAMES[0]}
    fi
  fi
  i=$(host_index_by_name "$host") || die_usage "unknown host: $host (run reset if the host was removed)"
  if ! host_is_remote "$i"; then
    if [ "$run" = 1 ]; then write_sticky "$wt" "$host" || true; fi
    NM_HOME="${HOST_HOMES[$i]}" no-mistakes "$@" <&9
    return
  fi
  # A remote command cannot read file flags that name paths on this host:
  # rewrite them to stdin form (and refuse more than one) before preparing.
  rewrite_remote_file_args "$@" || return 3
  set -- "${REWRITTEN_ARGS[@]}"
  if [ -z "$forced" ] && [ "$run" = 1 ] && [ "$reattach" != 1 ] && host_unavailable "$i"; then
    warn "${HOST_NAMES[$i]} is unavailable (PC02 personal use is on, or its switch reading failed); not starting new work there"
    return 3
  fi
  if [ "$kind" = retry ]; then
    # retry validates the failed run's preserved head, so it must reuse the
    # existing worktree; rebuilding at the local head would break that
    # precondition and discard the pipeline's corrections.
    set_remote_paths "$i" "$wt" || return 3
    require_remote_worktree "axi retry needs the run's existing worktree (or reset to re-select a host)" || return 3
  elif [ "$run" = 1 ]; then
    set_remote_paths "$i" "$wt" || return 3
    if [ "$reattach" != 1 ]; then
      prepare_remote "$i" "$wt" || { warn "not recording $host after a failed preparation; rerun the command to retry"; return 3; }
    fi
  else
    set_remote_paths "$i" "$wt" || return 3
    require_remote_worktree "start a run with exec first (or reset to re-select a host)" || return 3
  fi
  if [ "$run" = 1 ]; then write_sticky "$wt" "$host" || true; fi
  run_remote "$@"
}

cmd_sync() {
  local wt host i branch
  wt=$(pwd -P)
  host=$(read_sticky "$wt" 2>/dev/null) || host=""
  [ -n "$host" ] || { warn "sync needs a routed worktree; run exec first"; return 1; }
  i=$(host_index_by_name "$host") || die_usage "unknown host: $host"
  host_is_remote "$i" || { warn "$host is local; use no-mistakes axi sync"; return 1; }
  branch=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null) || { warn "cannot read current branch"; return 1; }
  if ! git -C "$wt" fetch -q origin "$branch" 2>/dev/null; then
    warn "origin has no branch $branch to sync from"
    return 1
  fi
  git -C "$wt" merge --ff-only "origin/$branch"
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
