#!/usr/bin/env bash
# fm-versions-collect.sh - daily background collector for the fleet versions view.
#
# What it answers: how far behind is every tool, runtime, hosted service, and
# project dependency this home's projects rely on, and what did every project
# last change, release, and merge. It REPORTS only: it never installs, updates,
# upgrades, restarts, or edits a project, tool, service, or config.
#
# It writes ONE machine-readable snapshot, state/versions-snapshot.json, with a
# stable schema, a read time on every row, and a reason on anything it could not
# read. bin/fm-versions-snapshot.sh renders it for /fleet; a dashboard reads the
# JSON directly. docs/configuration.md's "Fleet versions" section owns the schema
# and the local config.
#
# Usage:
#   fm-versions-collect.sh run [--json]     collect now, write the snapshot
#                                           (--json also prints it to stdout)
#   fm-versions-collect.sh start [--force] [--quiet] [--emit-alerts]
#                                           detach a collection and return at
#                                           once; the lock keeps concurrent
#                                           starts single-flight and --force
#                                           skips only the interval gate, not the
#                                           lock; --emit-alerts prints and clears
#                                           any pending alert line (see Alerts)
#                                           before checking the interval gate,
#                                           and --quiet suppresses the detached
#                                           PID (the shim passes both, so the
#                                           watcher wakes only on an alert)
#   fm-versions-collect.sh arm              write and register the daily check
#                                           shim (bin/fm-check-register.sh)
#   fm-versions-collect.sh disarm           remove the shim, its trust binding,
#                                           the snapshot record, and pending
#                                           alerts
#   fm-versions-collect.sh status           print the snapshot's generated time,
#                                           behind-tool count, project count,
#                                           and unavailable count
#   fm-versions-collect.sh --help           print this help
#
# Cadence. `arm` writes state/versions.check.sh and binds its bytes with
# bin/fm-check-register.sh, so the existing watcher dispatches it on its normal
# FM_CHECK_INTERVAL cadence; no separate cron or Windows task is involved. The
# shim asks `start`, which is silent and cheap until the snapshot is due once
# every interval_seconds (or FM_VERSIONS_INTERVAL) seconds, default 86400, 0
# disables the gate. A collection can outlive the watcher's short per-check
# bound, so `start` detaches it with nohup in its own process group and the shim
# returns immediately. A lock file makes concurrent starts single-flight.
#
# Alerts. After writing a snapshot, `run` compares it with the one it replaced
# and appends one line to state/versions-alerts.pending naming every row newly
# behind (or behind a newer release) and every row newly broken or failed,
# plus, when config "queue_updates" is true (FM_VERSIONS_QUEUE=1/0 overrides),
# the result of bin/fm-versions-queue.sh file. The shim's next `start` prints
# and clears those lines, and the watcher turns that output into one check
# wake for firstmate. A collection that finds nothing new records nothing.
#
# Sources, reused rather than reimplemented:
#   tools      config/watched-tools.json (same schema as fm-tool-update-check;
#              docs/configuration.md's "Watched tool updates" owns it). Installed
#              is the first real PATH copy's --version; latest comes from the
#              entry's published/version_url source or its own announcement. An
#              entry with none of those uses the built-in release source selected
#              by the registry entry's name from a fixed list of verified tool
#              names (see default_latest_source); any other name stays
#              installed-only.
#   runtimes   config/versions-snapshot.json "runtimes", plus built-in node, npm,
#              python3, pip3, git, docker, wsl, ubuntu, windows, and nvidia
#              driver probes.
#   services   config/versions-snapshot.json "services", plus built-in tailscale,
#              forgejo, and forgejo-runner probes, plus kind=toolkit launch
#              checks (browser bridge, Android emulator) from
#              bin/fm-toolkit-health-lib.sh on PC01 and PC02.
#   projects   data/projects.md, each clone's git tags and log, and gh's latest
#              merged PR per GitHub project.
#   deps       each project's native tooling: npm outdated/audit for Node,
#              pip list --outdated / pip-audit for Python. A project with no
#              Node or Python manifest gets no dependency row.
#   PC02       one bounded ssh batch reading runtimes, services, toolkit
#              launch checks, project git facts, and project dependency
#              audits. Host comes from config
#              "pc02_host" or FM_VERSIONS_PC02_HOST; absent is reported as not
#              configured, never guessed.
#
# Configuration is optional local JSON at config/versions-snapshot.json:
#   {
#     "pc02_host": "pc02",
#     "pc02_projects_root": "/path/to/projects",
#     "projects_dir": "/home/user/firstmate/projects",
#     "interval_seconds": 86400,
#     "runtimes": [ <entry> ],
#     "services": [ <entry> ]
#   }
# <entry> is: {"name","command","version_args":[...],"published":{"source":
# "npm"|"github"|"codeberg"|"forgejo"|"nodejs","package"|"repo"},"version_url","url",
# "state_command"}.
# An entry may also carry "announce_pattern"/"announce_args" like watched-tools.
# Missing or malformed config never stops the sweep: the collector falls back to
# the built-ins and records the reason in unavailable[].
#
# Fixture seams (tests and deterministic replay):
#   FM_VERSIONS_HOME            home to read/write (default FM_HOME)
#   FM_VERSIONS_STATE_DIR       state directory override
#   FM_VERSIONS_CONFIG          config/versions-snapshot.json override
#   FM_VERSIONS_WATCHED_TOOLS   watched-tools.json override
#   FM_VERSIONS_PROJECTS_DIR    project clone root override
#   FM_VERSIONS_PROJECTS_REG    projects.md override
#   FM_VERSIONS_NOW             epoch seconds reported as now
#   FM_VERSIONS_PC02_HOST       PC02 ssh alias override; empty string skips PC02
#   FM_VERSIONS_PC02_PROJECTS_ROOT  PC02 project root when config has none
#   FM_VERSIONS_SKIP_REMOTE=1   skip PC02 collection
#   FM_VERSIONS_PROBE_SECS      per probe bound (default 8)
#   FM_VERSIONS_DEP_SECS        per dependency audit bound (default 25)
#   FM_VERSIONS_BUDGET_SECS     whole sweep budget (default 900)
#   FM_VERSIONS_INTERVAL        daily gate seconds override (default 86400)
#   FM_VERSIONS_MAX_PROJECTS    PC01 dependency-audit project cap (default 25)
#   FM_VERSIONS_GH              gh executable override (empty disables PR reads)
#   FM_VERSIONS_SSH             ssh executable override
#   FM_VERSIONS_QUEUE_BIN       queue command override (default bin/fm-versions-queue.sh)
#   FM_RESOURCE_FORGEJO_INI     Forgejo app.ini read for the service URL
set -u
export LC_ALL=C
export GIT_TERMINAL_PROMPT=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_VERSIONS_HOME:-${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}}"
STATE="${FM_VERSIONS_STATE_DIR:-${FM_STATE_OVERRIDE:-$FM_HOME/state}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
CONFIG=${FM_VERSIONS_CONFIG:-$CONFIG_DIR/versions-snapshot.json}
WATCHED=${FM_VERSIONS_WATCHED_TOOLS:-$CONFIG_DIR/watched-tools.json}
PROJECTS_DIR=
PROJECTS_REG=${FM_VERSIONS_PROJECTS_REG:-$DATA/projects.md}
SNAPSHOT="$STATE/versions-snapshot.json"
LOCKDIR="$STATE/.versions-snapshot.lock.d"
CHECK_ID=versions
CHECK_SHIM="$STATE/$CHECK_ID.check.sh"
CHECK_TRUST="$STATE/$CHECK_ID.check-trust"
ALERTS="$STATE/versions-alerts.pending"
ALERT_BASELINE="$STATE/versions-alerts.baseline.json"
QUEUE_BIN=${FM_VERSIONS_QUEUE_BIN:-$SCRIPT_DIR/fm-versions-queue.sh}
REGISTER_BIN="$SCRIPT_DIR/fm-check-register.sh"
GH_BIN=${FM_VERSIONS_GH-gh}
SSH_BIN=${FM_VERSIONS_SSH-ssh}
SCHEMA=fm-versions-snapshot.v1
PROBE_SECS=${FM_VERSIONS_PROBE_SECS:-8}
DEP_SECS=${FM_VERSIONS_DEP_SECS:-25}
BUDGET_SECS=${FM_VERSIONS_BUDGET_SECS:-900}
INTERVAL=
MAX_PROJECTS=${FM_VERSIONS_MAX_PROJECTS:-25}
FIELD_SEP=$(printf '\037')

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-forgejo-lib.sh
. "$SCRIPT_DIR/fm-forgejo-lib.sh"
# shellcheck source=bin/fm-toolkit-health-lib.sh
. "$SCRIPT_DIR/fm-toolkit-health-lib.sh"

usage() {
  sed -n '2,/^set -u$/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

die_usage() {
  printf 'fm-versions-collect: %s\n' "$1" >&2
  usage >&2
  exit 2
}

# A watcher check runs with a short bound, so every startup path must avoid
# shelling out to the full collector when a snapshot is already current.
num_or() {  # <value> <default>
  case "$1" in
    ''|*[!0-9]*) printf '%s' "$2" ;;
    *) printf '%s' "$1" ;;
  esac
}
PROBE_SECS=$(num_or "$PROBE_SECS" 8)
DEP_SECS=$(num_or "$DEP_SECS" 25)
BUDGET_SECS=$(num_or "$BUDGET_SECS" 900)
MAX_PROJECTS=$(num_or "$MAX_PROJECTS" 25)
[ "$PROBE_SECS" -ge 1 ] || PROBE_SECS=1
[ "$DEP_SECS" -ge 1 ] || DEP_SECS=1
[ "$BUDGET_SECS" -ge 1 ] || BUDGET_SECS=1

real_epoch() { date +%s; }
now_epoch() {
  case "${FM_VERSIONS_NOW:-}" in
    ''|*[!0-9]*) real_epoch ;;
    *) printf '%s\n' "$FM_VERSIONS_NOW" ;;
  esac
}
now_iso() {
  local epoch
  epoch=$(now_epoch)
  date -u -r "$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u +%Y-%m-%dT%H:%M:%SZ
}

# iso_utc <timestamp>: the same instant in UTC, so values recorded with
# different offsets order correctly as text.
iso_utc() {
  case "${1:-}" in '') return 0 ;; esac
  local stamp
  stamp=$(printf '%s\n' "$1" | sed -E 's/\.[0-9]+([+-][0-9]{2}:[0-9]{2}|Z)$/\1/; s/Z$/+0000/; s/([+-][0-9]{2}):([0-9]{2})$/\1\2/')
  date -j -u -f '%Y-%m-%dT%H:%M:%S%z' "$stamp" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u -d "$stamp" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || printf '%s\n' "$1"
}

TMP=
RUN_LOCK=${FM_VERSIONS_RUN_LOCK:-}
cleanup() {
  [ -z "$TMP" ] || rm -rf -- "$TMP"
  [ -z "$RUN_LOCK" ] || rm -rf -- "$RUN_LOCK"
}
# EXIT always cleans up. A signal must clean up and then actually stop, so it
# cannot leave the detached collector running against a deleted work directory.
trap cleanup EXIT
trap 'cleanup; exit 129' HUP
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# --- text and version helpers ----------------------------------------------

# Flatten a field to one safe line for the JSONL streams and tables.
clean() { printf '%s' "$1" | tr '\t\r\n' '   ' | sed 's/  */ /g; s/^ //; s/ $//'; }

parse_version() {
  printf '%s' "$1" | grep -oE '[0-9]+(\.[0-9]+)+' | head -n 1
}

parse_last_version() {
  printf '%s' "$1" | grep -oE '[0-9]+(\.[0-9]+)+' | tail -n 1
}

# version_newer <a> <b>: true when a is numerically newer than b. Decimal
# component comparison avoids overflowing shell arithmetic on huge components.
version_newer() {
  local a=$1 b=$2 i left right
  local -a ap bp
  IFS=. read -r -a ap <<< "$a"
  IFS=. read -r -a bp <<< "$b"
  i=0
  while [ "$i" -lt "${#ap[@]}" ] || [ "$i" -lt "${#bp[@]}" ]; do
    left=${ap[i]:-0}
    right=${bp[i]:-0}
    while [ "${#left}" -gt 1 ] && [ "${left#0}" != "$left" ]; do left=${left#0}; done
    while [ "${#right}" -gt 1 ] && [ "${right#0}" != "$right" ]; do right=${right#0}; done
    if [ "${#left}" -gt "${#right}" ] || { [ "${#left}" -eq "${#right}" ] && [[ "$left" > "$right" ]]; }; then
      return 0
    elif [ "$left" != "$right" ]; then
      return 1
    fi
    i=$((i + 1))
  done
  return 1
}

# behind_level <installed> <latest>: current|patch|minor|major|ahead|unknown.
behind_level() {
  local installed=$1 latest=$2
  [ -n "$installed" ] && [ -n "$latest" ] || { printf 'unknown\n'; return 0; }
  if [ "$installed" = "$latest" ]; then printf 'current\n'; return 0; fi
  if version_newer "$installed" "$latest"; then printf 'ahead\n'; return 0; fi
  if ! version_newer "$latest" "$installed"; then printf 'current\n'; return 0; fi
  local imaj=${installed%%.*} l maj=${latest%%.*}
  local irest=${installed#*.} lrest=${latest#*.}
  [ "$irest" = "$installed" ] && irest=0
  [ "$lrest" = "$latest" ] && lrest=0
  l=${lrest%%.*}
  if [ "$maj" != "$imaj" ]; then printf 'major\n'; return 0; fi
  if [ "$l" != "${irest%%.*}" ]; then printf 'minor\n'; return 0; fi
  printf 'patch\n'
}

# first_real_path <command>: first PATH copy that is not a WSL Windows-interop
# entry, deduplicated by device/inode.
first_real_path() {
  local command_name=$1 dir candidate identity seen=''
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    case "$dir" in
      /mnt/[A-Za-z]|/mnt/[A-Za-z]/*)
        # WSL appends the Windows PATH. A Windows copy of a Unix tool is not the
        # tool this host runs, but an explicitly Windows-only command (wsl.exe,
        # *.exe) is reachable only there and is kept.
        case "$command_name" in *.exe) ;; *) continue ;; esac
        ;;
    esac
    candidate="$dir/$command_name"
    [ -f "$candidate" ] && [ -x "$candidate" ] || continue
    identity=$(fm_pr_file_identity "$candidate" 2>/dev/null) || identity=
    [ -n "$identity" ] || identity=$candidate
    case " $seen " in *" $identity "*) continue ;; esac
    seen="$seen $identity"
    printf '%s\n' "$candidate"
  done < <(printf '%s\n' "$PATH" | tr ':' '\n')
}

# --- HTTP latest sources ----------------------------------------------------

fetch_latest_npm() {  # <package>
  local package=$1 url body version
  command -v curl >/dev/null 2>&1 || return 1
  url="https://registry.npmjs.org/$(jq -rn --arg p "$package" '$p | @uri')/latest"
  body=$(fm_run_timed "$PROBE_SECS" curl -qfsS --proto '=https' --connect-timeout "$PROBE_SECS" \
    --max-time "$PROBE_SECS" --url "$url" 2>/dev/null </dev/null) || return 1
  version=$(printf '%s' "$body" | jq -r '.version // empty' 2>/dev/null)
  [ -n "$version" ] || return 1
  printf '%s\n' "$version"
}

fetch_latest_github() {  # <owner/repo>
  local repo=$1 body tag
  command -v curl >/dev/null 2>&1 || return 1
  body=$(fm_run_timed "$PROBE_SECS" curl -qfsS --proto '=https' --connect-timeout "$PROBE_SECS" \
    --max-time "$PROBE_SECS" -H 'Accept: application/json' \
    --url "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null </dev/null) || return 1
  tag=$(printf '%s' "$body" | jq -r '.tag_name // empty' 2>/dev/null)
  [ -n "$tag" ] || return 1
  printf '%s\n' "$tag"
}

fetch_latest_url() {  # <url>
  local url=$1 body version
  command -v curl >/dev/null 2>&1 || return 1
  body=$(fm_run_timed "$PROBE_SECS" curl -qfsS --proto '=https' --connect-timeout "$PROBE_SECS" \
    --max-time "$PROBE_SECS" --url "$url" 2>/dev/null </dev/null) || return 1
  version=$(parse_version "$body")
  [ -n "$version" ] || return 1
  printf '%s\n' "$version"
}

fetch_json_field() {  # <url> <jq-filter>; a configured local service URL, not a public apex
  local url=$1 filter=$2 body
  command -v curl >/dev/null 2>&1 || return 1
  body=$(fm_run_timed "$PROBE_SECS" curl -qfsS --connect-timeout "$PROBE_SECS" \
    --max-time "$PROBE_SECS" --url "$url" 2>/dev/null </dev/null) || return 1
  printf '%s' "$body" | jq -r "$filter // empty" 2>/dev/null
}

fetch_latest_codeberg() {  # <owner/repo>
  local tag
  tag=$(fetch_json_field "https://codeberg.org/api/v1/repos/$1/releases/latest" '.tag_name') || return 1
  [ -n "$tag" ] || return 1
  printf '%s\n' "$tag"
}

# forgejo-runner and its siblings live on code.forgejo.org, not GitHub or
# Codeberg. Same Gitea-compatible releases API shape.
fetch_latest_forgejo() {  # <owner/repo>
  local tag
  tag=$(fetch_json_field "https://code.forgejo.org/api/v1/repos/$1/releases/latest" '.tag_name') || return 1
  [ -n "$tag" ] || return 1
  printf '%s\n' "$tag"
}

# The Node dist index leads with prereleases, so a first-dotted-number read
# reports an unreleased alpha as "latest". Select the first stable x.y.z entry
# from the JSON instead; this is the newest Current or LTS release, documented
# in docs/configuration.md.
fetch_latest_node() {
  local body version
  command -v curl >/dev/null 2>&1 || return 1
  body=$(fm_run_timed "$PROBE_SECS" curl -qfsS --proto '=https' --connect-timeout "$PROBE_SECS" \
    --max-time "$PROBE_SECS" --url 'https://nodejs.org/dist/index.json' 2>/dev/null </dev/null) || return 1
  version=$(printf '%s' "$body" | jq -r '[.[] | select(.version | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))][0].version // empty' 2>/dev/null)
  [ -n "$version" ] || return 1
  printf '%s\n' "$version"
}

# latest_for <published> <published_id> <version_url> prints
# "<latest>\037<source>\037<reason>"; an empty latest carries why.
latest_for() {
  local published=$1 published_id=$2 version_url=$3 latest='' source='' reason=''
  case "$published" in
    npm)
      if [ -n "$published_id" ]; then
        latest=$(fetch_latest_npm "$published_id") || reason='npm latest lookup failed'
        [ -n "$latest" ] && source="npm:$published_id"
      fi
      ;;
    github)
      if [ -n "$published_id" ]; then
        latest=$(fetch_latest_github "$published_id") || reason='GitHub latest release lookup failed'
        [ -n "$latest" ] && source="github:$published_id"
      fi
      ;;
    codeberg)
      if [ -n "$published_id" ]; then
        latest=$(fetch_latest_codeberg "$published_id") || reason='Codeberg latest release lookup failed'
        [ -n "$latest" ] && source="codeberg:$published_id"
      fi
      ;;
    forgejo)
      if [ -n "$published_id" ]; then
        latest=$(fetch_latest_forgejo "$published_id") || reason='Forgejo latest release lookup failed'
        [ -n "$latest" ] && source="forgejo:$published_id"
      fi
      ;;
    nodejs)
      latest=$(fetch_latest_node) || reason='Node dist index lookup failed'
      [ -n "$latest" ] && source=nodejs.org/dist/index.json
      ;;
  esac
  if [ -z "$latest" ] && [ -n "$version_url" ]; then
    latest=$(fetch_latest_url "$version_url") || reason="version URL lookup failed: $version_url"
    [ -n "$latest" ] && source=$version_url
  fi
  if [ -n "$latest" ]; then
    local raw=$latest
    latest=$(parse_version "$raw")
    if [ -n "$latest" ]; then
      reason=
    else
      source=
      reason="published version not parseable: $raw"
    fi
  fi
  printf '%s\037%s\037%s\n' "$latest" "$source" "$reason"
}

# --- config ----------------------------------------------------------------

CONFIG_PROBLEM=
config_ok=0
if [ -f "$CONFIG" ]; then
  if jq -e 'type == "object"' "$CONFIG" >/dev/null 2>&1; then
    config_ok=1
  else
    CONFIG_PROBLEM="config is not a valid JSON object: $CONFIG"
  fi
fi

cfg() {  # <jq-filter> -> empty when the config is absent or the value is null
  [ "$config_ok" -eq 1 ] || return 0
  jq -r "$1 // empty" "$CONFIG" 2>/dev/null
}

# The documented env seams outrank the config keys, which outrank the defaults.
if [ -n "${FM_VERSIONS_PROJECTS_DIR-}" ]; then
  PROJECTS_DIR=$FM_VERSIONS_PROJECTS_DIR
else
  PROJECTS_DIR=$(cfg '.projects_dir')
  [ -n "$PROJECTS_DIR" ] || PROJECTS_DIR=$FM_HOME/projects
fi
if [ -n "${FM_VERSIONS_INTERVAL-}" ]; then
  INTERVAL=$FM_VERSIONS_INTERVAL
else
  INTERVAL=$(cfg '.interval_seconds')
fi
INTERVAL=$(num_or "$INTERVAL" 86400)

# --- snapshot row emitters --------------------------------------------------

TOOLS=; RUNTIMES=; SERVICES=; PROJECTS=; DEPS=; DEP_FINDINGS=; UNAVAILABLE=
READ_ISO=
DEADLINE=0

init_streams() {
  TOOLS=$TMP/tools.jsonl; RUNTIMES=$TMP/runtimes.jsonl; SERVICES=$TMP/services.jsonl
  PROJECTS=$TMP/projects.jsonl; DEPS=$TMP/dependencies.jsonl
  DEP_FINDINGS=$TMP/dependency-findings.jsonl; UNAVAILABLE=$TMP/unavailable.jsonl
  : > "$TOOLS"; : > "$RUNTIMES"; : > "$SERVICES"; : > "$PROJECTS"
  : > "$DEPS"; : > "$DEP_FINDINGS"; : > "$UNAVAILABLE"
}

unavailable_row() {  # <machine> <source> <reason>
  jq -cn --arg machine "$(clean "${1:--}")" --arg source "$(clean "$2")" \
    --arg reason "$(clean "$3")" --arg read "$READ_ISO" \
    '{machine:$machine,source:$source,reason:$reason,read_utc:$read}' >> "$UNAVAILABLE"
}

# tool_row <stream> <machine> <kind> <name> <installed> <latest> <security>
#          <source> <reason> <url>
tool_row() {
  local stream=$1 machine=$2 kind=$3 name=$4 installed=$5 latest=$6 security=$7 source=$8 reason=$9 url=${10:-} state=${11:-}
  local behind
  [ -n "$state" ] || state=-
  behind=$(behind_level "$installed" "$latest")
  jq -cn --arg machine "$(clean "$machine")" --arg kind "$(clean "$kind")" \
    --arg name "$(clean "$name")" --arg installed "$(clean "$installed")" \
    --arg latest "$(clean "$latest")" --arg behind "$behind" --arg security "$(clean "$security")" \
    --arg source "$(clean "$source")" --arg reason "$(clean "$reason")" \
    --arg url "$(clean "$url")" --arg state "$(clean "$state")" --arg read "$READ_ISO" \
    '{machine:$machine,kind:$kind,name:$name,installed:$installed,latest:$latest,behind:$behind,security:$security,source:$source,url:$url,state:$state,reason:$reason,read_utc:$read}' >> "$stream"
}

budget_left() { [ $((DEADLINE - $(real_epoch))) -gt 0 ]; }

# Bound one probe and return its combined output with NUL bytes stripped, so a
# UTF-16 Windows tool (wsl.exe) cannot poison a command substitution. The bound's
# own status is preserved for the caller's reason column.
probe_output() {  # <secs> <command> <args...>
  local bound=$1 out status
  shift
  out=$TMP/.probe.$$.$RANDOM
  # A probed tool (notably wsl.exe/cmd.exe) may read stdin. The callers feed a
  # loop from stdin, so without this redirect one probe consumes every row that
  # follows it and the sweep silently drops them.
  fm_run_timed "$bound" "$@" >"$out" 2>&1 </dev/null
  status=$?
  tr -d '\000' < "$out"
  rm -f -- "$out"
  return "$status"
}

# probe_entry <stream> <machine> <kind> <name> <command> <args> <published> \
#            <published_id> <version_url> <announce> <announce_args> <url> \
#            <state_command>
probe_entry() {
  local stream=$1 machine=$2 kind=$3 name=$4 command_name=$5 args_joined=$6
  local published=$7 published_id=$8 version_url=$9 announce=${10} announce_args=${11}
  local url=${12} state_command=${13}
  local path='' out version installed='' latest='' source='' reason='' state='-' status
  local announce_status=-1 announce_match=-1 matched announce_out
  if [ -n "$command_name" ]; then
    path=$(first_real_path "$command_name" | head -n 1)
  fi
  if [ -z "$command_name" ]; then
    reason='no command configured'
  elif [ -z "$path" ]; then
    reason='not installed (not on PATH)'
  else
    # shellcheck disable=SC2086  # deliberate split; set -f stops a config glob
    out=$(set -f; probe_output "$PROBE_SECS" "$path" $args_joined)
    status=$?
    version=$(parse_version "$out")
    if [ "$status" -eq 124 ]; then
      reason="$path did not answer within ${PROBE_SECS}s"
    elif [ "$status" -ne 0 ]; then
      reason="$path exited $status; version not read"
    elif [ -z "$version" ]; then
      reason="$path did not report a version"
    else
      installed=$version
    fi
  fi

  if [ -n "$installed" ]; then
    IFS=$FIELD_SEP read -r latest source reason <<< "$(latest_for "$published" "$published_id" "$version_url")"
    if [ -z "$latest" ] && [ -n "$announce" ] && [ -n "$announce_args" ] && [ -n "$path" ]; then
      if [ "$announce_args" = "$args_joined" ]; then
        announce_out=$out
        announce_status=$status
      else
        # shellcheck disable=SC2086  # deliberate split; set -f stops a config glob
        announce_out=$(set -f; probe_output "$PROBE_SECS" "$path" $announce_args)
        announce_status=$?
      fi
      if [ "$announce_status" -ne 124 ]; then
        matched=$(printf '%s' "$announce_out" | grep -oE -- "$announce" 2>/dev/null)
        announce_match=$?
        latest=$(parse_last_version "$(printf '%s\n' "$matched" | head -n 1)")
        [ -n "$latest" ] && source=announcement
      fi
    fi
    if [ -n "$latest" ]; then
      reason=
    elif [ "$announce_status" -eq 124 ]; then
      reason="$path did not answer within ${PROBE_SECS}s"
    elif [ "$announce_status" -gt 0 ]; then
      [ -n "$reason" ] || reason="$path exited $announce_status; update check not read"
    elif [ "$announce_match" -eq 2 ]; then
      [ -n "$reason" ] || reason="announcement pattern is not a valid regex: $announce"
    elif [ "$announce_match" -eq 0 ]; then
      [ -n "$reason" ] || reason='announcement matched but reported no version'
    elif [ "$announce_match" -eq 1 ] && [ -z "$reason" ]; then
      # The probe ran cleanly and the pattern (which fires only when an update
      # exists) did not match, so the installed build is treated as current.
      latest=$installed
      source=announcement
    elif [ -z "$reason" ]; then
      reason='no update source configured'
    fi
  fi

  [ -z "$installed" ] || installed=${installed#v}
  if [ -n "$state_command" ]; then
    # shellcheck disable=SC2086
    state=$(probe_output "$PROBE_SECS" bash -c "$state_command")
    state=$(printf '%s' "$state" | head -n 1 | tr -d '[:space:]')
    [ -n "$state" ] || state=unknown
  fi
  tool_row "$stream" "$machine" "$kind" "$name" "$installed" "$latest" unknown "$source" "$reason" "$url" "$state"
}

# --- watched tools (reuse the existing registry) ---------------------------

# default_latest_source <tool>: one built-in public release source for a watched
# tool whose registry entry names none, so installed-vs-latest is reported for
# the fleet's own tooling without editing the private registry. The fallback is
# selected by the watched-tools entry's name from a fixed list of tool names
# whose CLI was verified to report the matching package; any other name stays
# installed-only rather than compared with a namesake.
default_latest_source() {
  case "$1" in
    gh) printf 'github\tcli/cli\n' ;;
    claude) printf 'npm\t@anthropic-ai/claude-code\n' ;;
    opencode) printf 'npm\topencode-ai\n' ;;
    herdr) printf 'github\therdrdev/herdr\n' ;;
    quota-axi) printf 'npm\tquota-axi\n' ;;
    gh-axi) printf 'npm\tgh-axi\n' ;;
    tasks-axi) printf 'npm\ttasks-axi\n' ;;
  esac
}

collect_watched_tools() {
  [ -f "$WATCHED" ] || { unavailable_row PC01 'watched-tools' "watched tool registry is absent: $WATCHED"; return 0; }
  if ! jq -e '.tools | type == "array"' "$WATCHED" >/dev/null 2>&1; then
    unavailable_row PC01 'watched-tools' "watched tool registry is not valid JSON: $WATCHED"
    return 0
  fi
  local name command_name args_joined announce announce_args pub_source pub_id version_url fallback rows
  if ! rows=$(jq -r '
    .tools[] | [
      .name,
      (.command // ""),
      ((.version_args // ["--version"]) | join(" ")),
      (.announce_pattern // ""),
      ((.announce_args // .version_args // ["--version"]) | join(" ")),
      (.published.source // ""),
      (.published.package // .published.repo // ""),
      (.version_url // "")
    ] | join("\u001f")
  ' "$WATCHED" 2>/dev/null); then
    unavailable_row PC01 'watched-tools' "watched tool registry entries could not be read: $WATCHED"
    return 0
  fi
  while IFS=$FIELD_SEP read -r name command_name args_joined announce announce_args pub_source pub_id version_url; do
    [ -n "$name" ] || continue
    budget_left || { unavailable_row PC01 'tools' 'time budget ran out before every watched tool was checked'; break; }
    if [ -z "$command_name" ]; then
      # A git-only watched tool is a clone comparison, not a version; it has no
      # row here and its update stays with fm-tool-update-check.
      continue
    fi
    if [ -z "$pub_source" ] && [ -z "$version_url" ] && [ -z "$announce" ]; then
      fallback=$(default_latest_source "$name")
      if [ -n "$fallback" ]; then
        pub_source=${fallback%%$'\t'*}
        pub_id=${fallback#*$'\t'}
      fi
    fi
    probe_entry "$TOOLS" PC01 tool "$name" "$command_name" "$args_joined" \
      "$pub_source" "$pub_id" "$version_url" "$announce" "$announce_args" '' ''
  done <<< "$rows"
}

# --- built-in runtimes and services ----------------------------------------

# builtin_row <name> <command> <args> <published> <published_id> <version_url>
#            <url> <state_command>
builtin_row() {
  local IFS=$FIELD_SEP
  printf '%s\n' "$*"
}

# builtin_entries <runtime|service>: one FIELD_SEP row per built-in probe. The
# same row feeds the local probe and the PC02 latest lookup, so a runtime or
# service resolves its published version from one source table on both
# machines.
builtin_entries() {
  case "$1" in
    runtime)
      builtin_row node node '--version' nodejs nodejs '' '' ''
      builtin_row npm npm '--version' npm npm '' '' ''
      builtin_row python3 python3 '--version' '' '' '' '' ''
      builtin_row pip3 pip3 '--version' '' '' '' '' ''
      builtin_row git git '--version' '' '' '' '' ''
      builtin_row docker docker '--version' github moby/moby '' '' ''
      builtin_row wsl wsl.exe '--version' github microsoft/WSL '' '' ''
      builtin_row ubuntu lsb_release '-ds' '' '' '' '' ''
      builtin_row windows cmd.exe '/c ver' '' '' '' '' ''
      builtin_row nvidia-driver nvidia-smi \
        '--query-gpu=driver_version --format=csv,noheader' '' '' '' '' ''
      ;;
    service)
      builtin_row tailscale tailscale 'version' github tailscale/tailscale '' \
        'https://login.tailscale.com' \
        'tailscale status --json 2>/dev/null | jq -r ".BackendState // \"unknown\""'
      builtin_row forgejo forgejo '--version' codeberg forgejo/forgejo '' '' \
        'systemctl --user is-active forgejo 2>/dev/null || echo inactive'
      builtin_row forgejo-runner forgejo-runner '--version' forgejo forgejo/runner '' '' \
        'systemctl --user is-active forgejo-runner 2>/dev/null || echo inactive'
      ;;
  esac
}

builtin_entry() {  # <runtime|service> <name> -> that built-in's row
  local row
  while IFS= read -r row; do
    case "$row" in "$2"$FIELD_SEP*) printf '%s\n' "$row"; return 0 ;; esac
  done < <(builtin_entries "$1")
  return 1
}

collect_builtin_runtimes() {
  local name command_name args_joined published published_id version_url url state_command
  while IFS=$FIELD_SEP read -r name command_name args_joined published published_id version_url url state_command; do
    [ -n "$name" ] || continue
    budget_left || { unavailable_row PC01 runtimes 'time budget ran out before every runtime was checked'; break; }
    probe_entry "$RUNTIMES" PC01 runtime "$name" "$command_name" "$args_joined" \
      "$published" "$published_id" "$version_url" '' '' "$url" "$state_command"
  done < <(builtin_entries runtime)
}

# Running containers are the host's deployed Docker services and web apps.
# The image tag is the installed version; a registry digest comparison is
# deliberately not invented here.
collect_docker_containers() {
  command -v docker >/dev/null 2>&1 || return 0
  local out status
  out=$(probe_output "$PROBE_SECS" docker ps --format '{{.Names}}|{{.Image}}|{{.State}}')
  status=$?
  if [ "$status" -ne 0 ]; then
    unavailable_row PC01 docker "docker ps failed (status $status); running containers not read"
    return 0
  fi
  [ -n "$out" ] || return 0
  local cname image cstate
  while IFS='|' read -r cname image cstate; do
    [ -n "$cname" ] || continue
    tool_row "$SERVICES" PC01 service "docker:$cname" "$image" '' unknown docker \
      'container image tag (registry digest not compared)' '' "${cstate:-running}"
  done <<< "$out"
}

collect_builtin_services() {
  local name command_name args_joined published published_id version_url url state_command
  local ver latest reason source state
  while IFS=$FIELD_SEP read -r name command_name args_joined published published_id version_url url state_command; do
    [ -n "$name" ] || continue
    budget_left || { unavailable_row PC01 services 'time budget ran out before every service was checked'; break; }
    [ "$name" = forgejo ] && [ -z "$url" ] && url=$(forgejo_discovered_url)
    # Forgejo's binary is often absent from PATH even while the service runs,
    # but its own API reports the running version. Prefer that native report.
    if [ "$name" = forgejo ] && [ -n "$url" ]; then
      ver=$(parse_version "$(fetch_json_field "$url/api/v1/version" '.version')")
      if [ -n "$ver" ]; then
        IFS=$FIELD_SEP read -r latest source reason \
          <<< "$(latest_for "$published" "$published_id" "$version_url")"
        [ -n "$latest" ] || reason=${reason:-'no update source configured'}
        state=$(probe_output "$PROBE_SECS" bash -c "$state_command")
        state=$(printf '%s' "$state" | head -n 1 | tr -d '[:space:]')
        tool_row "$SERVICES" PC01 service forgejo "$ver" "$latest" unknown \
          "$source" "$reason" "$url" "${state:-unknown}"
        continue
      fi
    fi
    probe_entry "$SERVICES" PC01 service "$name" "$command_name" "$args_joined" \
      "$published" "$published_id" "$version_url" '' '' "$url" "$state_command"
  done < <(builtin_entries service)
}

# toolkit_row <machine> <name> <installed> <state> <detail>: one launchability
# record from bin/fm-toolkit-health-lib.sh as a services[] row of kind toolkit.
toolkit_row() {
  local inst=$3 detail=$5
  [ "$inst" = - ] && inst=
  [ "$detail" = - ] && detail=
  tool_row "$SERVICES" "$1" toolkit "$2" "$inst" '' unknown launch-check "$detail" '' "$4"
}

collect_toolkit() {
  local tag name inst state detail
  budget_left || { unavailable_row PC01 toolkit 'sweep budget ran out before the toolkit checks'; return 0; }
  FM_TOOLKIT_DEADLINE=$DEADLINE
  while IFS=$'\t' read -r tag name inst state detail; do
    [ "$tag" = K ] || continue
    toolkit_row PC01 "$name" "$inst" "$state" "$detail"
  done < <(fm_toolkit_checks 2>/dev/null)
  unset FM_TOOLKIT_DEADLINE
}

collect_config_entries() {  # <section> <stream> <kind>
  local section=$1 stream=$2 kind=$3 rows
  [ "$config_ok" -eq 1 ] || return 0
  local name command_name args_joined published published_id version_url url announce announce_args state_command
  if ! rows=$(jq -r --arg section "$section" '
    (.[$section] // [])[] | [
      .name,
      (.command // ""),
      ((.version_args // ["--version"]) | join(" ")),
      (.published.source // ""),
      (.published.package // .published.repo // ""),
      (.version_url // ""),
      (.url // ""),
      (.announce_pattern // ""),
      ((.announce_args // .version_args // ["--version"]) | join(" ")),
      (.state_command // "")
    ] | join("\u001f")
  ' "$CONFIG" 2>/dev/null); then
    unavailable_row PC01 "$section" "configured $section entries could not be read: $CONFIG"
    return 0
  fi
  while IFS=$FIELD_SEP read -r name command_name args_joined published published_id version_url url announce announce_args state_command; do
    [ -n "$name" ] || continue
    budget_left || { unavailable_row PC01 "$section" 'time budget ran out before every configured entry was checked'; break; }
    probe_entry "$stream" "PC01" "$kind" "$name" "$command_name" "$args_joined" \
      "$published" "$published_id" "$version_url" "$announce" "$announce_args" "$url" "$state_command"
  done <<< "$rows"
}

# --- projects --------------------------------------------------------------

github_slug() {  # <dir>
  local remote
  remote=$(git -C "$1" remote get-url origin 2>/dev/null) || return 0
  case "$remote" in
    https://github.com/*) remote=${remote#https://github.com/} ;;
    http://github.com/*) remote=${remote#http://github.com/} ;;
    git@github.com:*) remote=${remote#git@github.com:} ;;
    ssh://git@github.com/*) remote=${remote#ssh://git@github.com/} ;;
    *) return 0 ;;
  esac
  remote=${remote%.git}
  case "$remote" in */*) printf '%s' "$remote" ;; esac
}

project_row() {  # <machine> <name> <dir>
  local machine=$1 name=$2 dir=$3
  local release='' release_date='' unreleased=0 last_change='' last_author=''
  local last_pr='' last_pr_author='' last_pr_url='' last_worked='' last_worked_author='' reason='' slug
  local pr_pages merged_in_window page page_json per_page=100
  if [ ! -d "$dir/.git" ] && ! git -C "$dir" rev-parse --git-dir >/dev/null 2>&1; then
    reason='project is not cloned locally'
    project_emit "$machine" "$name" '' '' 0 '' '' '' '' '' '' '' "$reason"
    return 0
  fi
  release=$(git -C "$dir" describe --tags --abbrev=0 2>/dev/null) || release=
  if [ -n "$release" ]; then
    release_date=$(git -C "$dir" log -1 --format=%cI "$release" 2>/dev/null) || release_date=
    unreleased=$(git -C "$dir" rev-list --count "$release"..HEAD 2>/dev/null) || unreleased=0
    case "$unreleased" in ''|*[!0-9]*) unreleased=0 ;; esac
  else
    reason='no release tag'
  fi
  last_change=$(git -C "$dir" log -1 --format=%cI 2>/dev/null) || last_change=
  last_author=$(git -C "$dir" log -1 --format=%an 2>/dev/null) || last_author=
  slug=$(github_slug "$dir")
  if [ -n "$slug" ] && [ -n "$GH_BIN" ]; then
    if ! command -v "$GH_BIN" >/dev/null 2>&1; then
      reason=${reason:+$reason; }"$GH_BIN not installed; last merged PR not read"
    else
      pr_pages=''
      for page in 1 2 3; do
        if [ "$page" -gt 1 ] && ! budget_left; then
          reason=${reason:+$reason; }'merged PR read stopped at the sweep budget'
          break
        fi
        page_json=$(fm_run_timed "$PROBE_SECS" "$GH_BIN" api \
          "repos/$slug/pulls?state=closed&sort=updated&direction=desc&per_page=$per_page&page=$page" \
          2>/dev/null </dev/null) || page_json=
        if ! printf '%s' "$page_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
          pr_pages=
          break
        fi
        pr_pages=${pr_pages:+$pr_pages$'\n'}$page_json
        printf '%s' "$page_json" | jq -e "length >= $per_page" >/dev/null 2>&1 || break
      done
      if [ -n "$pr_pages" ]; then
        # A merge bumps the pull request's update time, so these bounded pages
        # are ordered by the last merge rather than by creation; take the latest
        # merged one across all of them.
        IFS=$FIELD_SEP read -r merged_in_window last_pr last_pr_author last_pr_url \
          <<< "$(printf '%s' "$pr_pages" | jq -sr 'add | [.[] | select(.merged_at != null)] as $merged | (($merged | max_by(.merged_at)) // null) as $last | [($merged | length | tostring), ($last.merged_at // ""), ($last.user.login // ""), ($last.html_url // "")] | join("\u001f")' 2>/dev/null)"
        [ "$merged_in_window" != 0 ] \
          || reason=${reason:+$reason; }'no merged PR among the most recently updated closed pull requests'
      else
        reason=${reason:+$reason; }'last merged PR read failed'
      fi
    fi
  fi
  release_date=$(iso_utc "$release_date")
  last_change=$(iso_utc "$last_change")
  last_pr=$(iso_utc "$last_pr")
  if [ -n "$last_pr" ] && { [ -z "$last_change" ] || [[ "$last_pr" > "$last_change" ]]; }; then
    last_worked=$last_pr
    last_worked_author=$last_pr_author
  else
    last_worked=$last_change
    last_worked_author=$last_author
  fi
  project_emit "$machine" "$name" "$release" "$release_date" "$unreleased" "$last_change" \
    "$last_author" "$last_pr" "$last_pr_author" "$last_pr_url" "$last_worked" \
    "$last_worked_author" "$reason"
}

project_emit() {
  local machine=$1 name=$2 release=$3 release_date=$4 unreleased=$5 last_change=$6
  local last_author=$7 last_pr=$8 last_pr_author=$9 last_pr_url=${10}
  local last_worked=${11} last_worked_author=${12} reason=${13}
  jq -cn --arg machine "$(clean "$machine")" --arg name "$(clean "$name")" \
    --arg release "$(clean "$release")" --arg release_date "$(clean "$release_date")" \
    --arg unreleased "$unreleased" --arg last_change "$(clean "$last_change")" \
    --arg last_author "$(clean "$last_author")" --arg last_pr "$(clean "$last_pr")" \
    --arg last_pr_author "$(clean "$last_pr_author")" --arg last_pr_url "$(clean "$last_pr_url")" \
    --arg last_worked "$(clean "$last_worked")" \
    --arg last_worked_author "$(clean "$last_worked_author")" \
    --arg reason "$(clean "$reason")" --arg read "$READ_ISO" \
    '{machine:$machine,name:$name,current_release:$release,release_date:$release_date,merged_unreleased:($unreleased|tonumber),last_change:$last_change,last_change_author:$last_author,last_merged_pr:$last_pr,last_merged_pr_author:$last_pr_author,last_merged_pr_url:$last_pr_url,last_worked:$last_worked,last_worked_author:$last_worked_author,reason:$reason,read_utc:$read}' >> "$PROJECTS"
}

collect_projects() {
  [ -f "$PROJECTS_REG" ] || { unavailable_row PC01 projects 'project registry is absent'; return 0; }
  local line name dir
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '- '*) ;; *) continue ;; esac
    name=${line#- }
    name=${name%% \[*}
    name=${name%% - *}
    [ -n "$name" ] || continue
    budget_left || { unavailable_row PC01 projects 'time budget ran out before every project was read'; break; }
    dir=$PROJECTS_DIR/$name
    # The home's own repository is the code root, not a clone under projects/,
    # so its registered project row reads this checkout instead of reporting a
    # missing clone.
    if [ ! -d "$dir/.git" ] && [ "$name" = "$(basename "$FM_ROOT")" ] \
      && git -C "$FM_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
      dir=$FM_ROOT
    fi
    project_row PC01 "$name" "$dir"
  done < "$PROJECTS_REG"
}

# --- dependency audits -----------------------------------------------------

dep_row() {  # <machine> <project> <ecosystem> <outdated> <total> <major> <security> <reason>
  jq -cn --arg machine "$(clean "$1")" --arg project "$(clean "$2")" \
    --arg ecosystem "$(clean "$3")" --arg outdated "$4" --arg total "$5" \
    --arg major "$6" --arg security "$7" --arg reason "$(clean "$8")" --arg read "$READ_ISO" \
    '{machine:$machine,project:$project,ecosystem:$ecosystem,outdated:($outdated|tonumber),total:($total|tonumber),major:($major|tonumber),security:($security|tonumber),reason:$reason,read_utc:$read}' >> "$DEPS"
}

dep_finding() {  # <machine> <project> <ecosystem> <name> <installed> <latest> <kind> <severity>
  jq -cn --arg machine "$(clean "$1")" --arg project "$(clean "$2")" \
    --arg ecosystem "$(clean "$3")" --arg name "$(clean "$4")" \
    --arg installed "$(clean "$5")" --arg latest "$(clean "$6")" \
    --arg kind "$(clean "$7")" --arg severity "$(clean "$8")" --arg read "$READ_ISO" \
    '{machine:$machine,project:$project,ecosystem:$ecosystem,name:$name,installed:$installed,latest:$latest,kind:$kind,severity:$severity,read_utc:$read}' >> "$DEP_FINDINGS"
}

is_major_gap() {  # <current> <latest>; semver 0.x treats minor bumps as major
  local current=$1 latest=$2 c_maj l_maj c_rest l_rest c_min l_min
  [ -n "$current" ] && [ -n "$latest" ] || return 1
  c_maj=${current%%.*}
  l_maj=${latest%%.*}
  if [ "$c_maj" != "$l_maj" ]; then
    return 0
  fi
  if [ "$c_maj" = 0 ]; then
    c_rest=${current#*.}
    l_rest=${latest#*.}
    [ "$c_rest" != "$current" ] && [ "$l_rest" != "$latest" ] || return 1
    c_min=${c_rest%%.*}
    l_min=${l_rest%%.*}
    [ "$c_min" != "$l_min" ] && return 0
  fi
  return 1
}

audit_node_deps() {  # <machine> <project> <dir>
  local machine=$1 project=$2 dir=$3 outdated total major security reason='' out npm_bin
  outdated=0; total=0; major=0; security=0
  local manifest="$dir/package.json"
  if [ ! -f "$manifest" ]; then
    return 1
  fi
  total=$(jq -r '((.dependencies // {}) + (.devDependencies // {})) | length' "$manifest" 2>/dev/null) || total=0
  case "$total" in ''|*[!0-9]*) total=0 ;; esac
  npm_bin=$(first_real_path npm | head -n 1)
  if [ -z "$npm_bin" ]; then
    dep_row "$machine" "$project" node 0 "$total" 0 0 'npm not installed (not on PATH)'
    return 0
  fi
  if [ ! -f "$dir/package-lock.json" ] && [ ! -f "$dir/npm-shrinkwrap.json" ]; then
    reason='no package-lock.json; npm cannot compare against a resolved tree'
    dep_row "$machine" "$project" node 0 "$total" 0 0 "$reason"
    return 0
  fi
  if ! budget_left; then return 1; fi
  # npm outdated prints {} with exit 0 when current, the outdated object with
  # exit 1 when behind, and nothing with a nonzero status on failure.
  out=$( ( cd "$dir" && fm_run_timed "$DEP_SECS" "$npm_bin" outdated --json 2>/dev/null </dev/null ) ) || true
  if [ -z "$out" ]; then
    dep_row "$machine" "$project" node 0 "$total" 0 0 'npm outdated read failed'
    return 0
  fi
  if ! printf '%s' "$out" | jq -e 'type == "object"' >/dev/null 2>&1; then
    dep_row "$machine" "$project" node 0 "$total" 0 0 'npm outdated returned no JSON'
    return 0
  fi
  outdated=$(printf '%s' "$out" | jq 'length' 2>/dev/null) || outdated=0
  local row name current latest
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    name=$(printf '%s' "$row" | jq -r '.name')
    current=$(printf '%s' "$row" | jq -r '.current // ""')
    latest=$(printf '%s' "$row" | jq -r '.latest // ""')
    if is_major_gap "$current" "$latest"; then
      major=$((major + 1))
      dep_finding "$machine" "$project" node "$name" "$current" "$latest" major ''
    fi
  done < <(printf '%s' "$out" | jq -c 'to_entries[] | {name:.key, current:(.value.current // ""), latest:(.value.latest // "")}' 2>/dev/null)

  if ! budget_left; then

    dep_row "$machine" "$project" node "$outdated" "$total" "$major" 0 'time budget ran out before the security audit'
    return 0
  fi
  local audit
  audit=$( ( cd "$dir" && fm_run_timed "$DEP_SECS" "$npm_bin" audit --json 2>/dev/null </dev/null ) ) || true
  if printf '%s' "$audit" | jq -e '.vulnerabilities | type == "object"' >/dev/null 2>&1; then
    local vname severity
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      vname=$(printf '%s' "$row" | jq -r '.name')
      severity=$(printf '%s' "$row" | jq -r '.severity // "unknown"')
      case "$severity" in high|critical) ;; *) continue ;; esac
      security=$((security + 1))
      dep_finding "$machine" "$project" node "$vname" '' '' security "$severity"
    done < <(printf '%s' "$audit" | jq -c '.vulnerabilities | to_entries[] | {name:.key, severity:.value.severity}' 2>/dev/null)
  else
    reason=${reason:+$reason; }'npm audit returned no report (missing lock entries or offline)'
  fi
  dep_row "$machine" "$project" node "$outdated" "$total" "$major" "$security" "$reason"
  return 0
}

audit_python_deps() {  # <machine> <project> <dir>
  local machine=$1 project=$2 dir=$3 pip='' out outdated=0 total=0 major=0 security=0 reason='' row name current latest
  for candidate in "$dir/.venv/bin/pip" "$dir/venv/bin/pip"; do
    [ -x "$candidate" ] && { pip=$candidate; break; }
  done
  if [ -z "$pip" ]; then
    dep_row "$machine" "$project" python 0 0 0 0 'Python virtualenv not found; pip outdated/audit not run'
    return 0
  fi
  if ! budget_left; then return 1; fi
  out=$(fm_run_timed "$DEP_SECS" "$pip" list --outdated --format=json 2>/dev/null </dev/null) || reason='pip list --outdated failed'
  total=$(fm_run_timed "$DEP_SECS" "$pip" list --format=json 2>/dev/null </dev/null | jq 'length' 2>/dev/null) || total=0
  case "$total" in ''|*[!0-9]*) total=0 ;; esac
  if [ -n "$out" ] && printf '%s' "$out" | jq -e 'type == "array"' >/dev/null 2>&1; then
    outdated=$(printf '%s' "$out" | jq 'length' 2>/dev/null) || outdated=0
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      name=$(printf '%s' "$row" | jq -r '.name')
      current=$(printf '%s' "$row" | jq -r '.version // ""')
      latest=$(printf '%s' "$row" | jq -r '.latest_version // ""')
      if is_major_gap "$current" "$latest"; then
        major=$((major + 1))
        dep_finding "$machine" "$project" python "$name" "$current" "$latest" major ''
      fi
    done < <(printf '%s' "$out" | jq -c '.[] | {name, version, latest_version}' 2>/dev/null)
  elif [ -z "$reason" ]; then
    reason='pip list --outdated returned no JSON'
  fi
  local pydir=${pip%/pip} py='' candidate audit audit_rc=0
  for candidate in "$pydir/python" "$pydir/python3"; do
    [ -x "$candidate" ] && { py=$candidate; break; }
  done
  if ! command -v pip-audit >/dev/null 2>&1; then
    reason=${reason:+$reason; }'pip-audit not installed'
  elif [ -z "$py" ]; then
    reason=${reason:+$reason; }'virtualenv interpreter not found; pip-audit not run'
  elif ! budget_left; then
    reason=${reason:+$reason; }'time budget ran out before the security audit'
  else
    # Audit the project's own virtualenv, not whatever environment pip-audit
    # was installed into. pip-audit exits 1 when it finds vulnerabilities while
    # still printing the JSON report, so only a timeout or empty output is a
    # failed read; any other nonzero exit keeps its report.
    audit=$(fm_run_timed "$DEP_SECS" env PIPAPI_PYTHON_LOCATION="$py" pip-audit -f json 2>/dev/null </dev/null) || audit_rc=$?
    if [ "$audit_rc" -eq 124 ]; then
      reason=${reason:+$reason; }'pip-audit timed out'
    elif [ -n "$audit" ] && printf '%s' "$audit" | jq -e '.dependencies | type == "array"' >/dev/null 2>&1; then
      while IFS= read -r row; do
        [ -n "$row" ] || continue
        name=$(printf '%s' "$row" | jq -r '.name')
        security=$((security + 1))
        dep_finding "$machine" "$project" python "$name" "$(printf '%s' "$row" | jq -r '.version // ""')" '' security 'vulnerable'
      done < <(printf '%s' "$audit" | jq -c '.dependencies[] | select((.vulns // []) | length > 0) | {name, version}' 2>/dev/null)
    else
      reason=${reason:+$reason; }'pip-audit returned no report'
    fi
  fi
  dep_row "$machine" "$project" python "$outdated" "$total" "$major" "$security" "$reason"
  return 0
}

collect_dependencies() {
  [ -d "$PROJECTS_DIR" ] || { unavailable_row PC01 dependencies "project clone root is absent: $PROJECTS_DIR"; return 0; }
  [ -f "$PROJECTS_REG" ] || { unavailable_row PC01 dependencies "project registry is absent: $PROJECTS_REG"; return 0; }
  local count=0 line name dir
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '- '*) ;; *) continue ;; esac
    name=${line#- }
    name=${name%% \[*}
    name=${name%% - *}
    dir=$PROJECTS_DIR/$name
    [ -d "$dir" ] || continue
    [ -f "$dir/package.json" ] || [ -f "$dir/requirements.txt" ] || [ -f "$dir/pyproject.toml" ] || continue
    count=$((count + 1))
    if [ "$count" -gt "$MAX_PROJECTS" ]; then
      unavailable_row PC01 dependencies "dependency audit capped at $MAX_PROJECTS projects"
      break
    fi
    budget_left || { unavailable_row PC01 dependencies 'time budget ran out before every dependency audit'; break; }
    if [ -f "$dir/package.json" ]; then
      audit_node_deps PC01 "$name" "$dir"
    fi
    if [ -f "$dir/requirements.txt" ] || [ -f "$dir/pyproject.toml" ]; then
      audit_python_deps PC01 "$name" "$dir"
    fi
  done < "$PROJECTS_REG"
}

# --- PC02 ------------------------------------------------------------------

remote_script() {
  local root=${1:-}
  printf 'set -u\nexport LC_ALL=C\nroot=%q\n' "$root"
  # The toolkit checks ship as the same functions PC01 runs.
  declare -f fm_toolkit_bounded fm_toolkit_one_line fm_toolkit_record \
    fm_toolkit_wsl_to_win fm_toolkit_env_json \
    fm_toolkit_browser_check fm_toolkit_find_emulators fm_toolkit_emulator_one \
    fm_toolkit_emulator_check fm_toolkit_checks
  cat <<'REMOTE'
# This batch is delivered on stdin (`bash -s`), so every probe must read its
# own stdin from /dev/null. A Windows probe such as `wsl.exe --version` (or
# `cmd.exe /c ver`) otherwise consumes the rest of the script, and every row
# after it - services, projects, and dependency audits - silently disappears.
probe() {  # <bound> <command...>; combined output, NUL-free, for version reads
  local bound=$1; shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$bound" "$@" 2>&1 </dev/null
  else
    "$@" 2>&1 </dev/null
  fi | tr -d '\000'
}
# probe_json <bound> <command...>: stdout only, with the command's own exit
# status, so stderr cannot corrupt JSON and a failed state read (systemctl,
# docker ps) becomes an unavailable row instead of parsed as data.
probe_json() {
  local bound=$1; shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$bound" "$@" 2>/dev/null </dev/null
  else
    "$@" 2>/dev/null </dev/null
  fi
}
have_json() { command -v jq >/dev/null 2>&1; }
# real_path <command>: first PATH copy outside WSL's Windows-interop dirs, so a
# Windows copy of a Unix tool is never reported as this host's own. An
# explicitly Windows-only command (*.exe) lives only there and is kept.
real_path() {  # <command>
  local name=$1 dir candidate
  local IFS=:
  for dir in $PATH; do
    [ -n "$dir" ] || continue
    case "$dir" in
      /mnt/[A-Za-z]|/mnt/[A-Za-z]/*)
        case "$name" in *.exe) ;; *) continue ;; esac
        ;;
    esac
    candidate=$dir/$name
    [ -f "$candidate" ] && [ -x "$candidate" ] && { printf '%s\n' "$candidate"; return 0; }
  done
  return 1
}
# Fields joined by tabs, but an empty field is a literal "-" so the reader's
# IFS does not collapse adjacent tabs and shift the columns.
ver() {  # <name> <command> <args...>
  local name=$1; shift
  local p v
  p=$(real_path "$1" 2>/dev/null) || { printf 'R\t%s\t-\tnot installed\n' "$name"; return; }
  v=$(probe 6 "$p" "${@:2}" | grep -oE '[0-9]+(\.[0-9]+)+' | head -1)
  [ -n "$v" ] || { printf 'R\t%s\t-\tdid not report a version\n' "$name"; return; }
  printf 'R\t%s\t%s\t-\n' "$name" "$v"
}
batch_start=$(date +%s)
batch_deadline=$(( batch_start + 285 ))
ver node node --version
ver npm npm --version
ver python3 python3 --version
ver pip3 pip3 --version
ver git git --version
ver docker docker --version
ver wsl wsl.exe --version
ver ubuntu lsb_release -ds
ver windows cmd.exe /c ver
ver nvidia-driver nvidia-smi --query-gpu=driver_version --format=csv,noheader
p=$(real_path tailscale 2>/dev/null) && {
  v=$(probe 6 "$p" version | grep -oE '[0-9]+(\.[0-9]+)+' | head -1)
  [ -n "$v" ] || v=-
  s=$(probe 6 "$p" status --json 2>/dev/null | tr -d '\r' \
    | grep -o '"BackendState"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 \
    | sed 's/.*"\([^"]*\)"$/\1/')
  [ -n "$s" ] || s=-
  printf 'S\ttailscale\t%s\t%s\n' "$v" "$s"
}
for unit in forgejo forgejo-runner; do
  # is-active exits non-zero for any state but active, so the exit status
  # alone cannot tell a stopped unit from a failed read. A real answer is one
  # of systemd's state words on stdout; anything else is an unread unit.
  state=$(probe_json 6 systemctl --user is-active "$unit" | tr -d '\r' | head -1)
  case "$state" in
    active|inactive|failed|activating|deactivating|reloading|refreshing|maintenance) ;;
    '')
      command -v systemctl >/dev/null 2>&1 \
        && printf 'U\tservice:%s\tsystemctl --user is-active %s gave no state\n' "$unit" "$unit"
      continue ;;
    *) printf 'U\tservice:%s\tsystemctl --user is-active %s gave an unrecognized answer\n' "$unit" "$unit"; continue ;;
  esac
  unit_bin=$(real_path "$unit" 2>/dev/null) || unit_bin=
  v=-
  if [ -n "$unit_bin" ]; then
    v=$(probe 6 "$unit_bin" --version | grep -oE '[0-9]+(\.[0-9]+)+' | head -1)
    [ -n "$v" ] || v=-
  fi
  printf 'S\t%s\t%s\t%s\n' "$unit" "$v" "$state"
done
docker_bin=$(real_path docker 2>/dev/null) || docker_bin=
if [ -n "$docker_bin" ]; then
  containers=$(probe_json 8 "$docker_bin" ps --format '{{.Names}}|{{.Image}}')
  rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'U\tdocker\tdocker ps failed (status %s); running containers not read\n' "$rc"
  else
    printf '%s\n' "$containers" | tr -d '\r' | while IFS='|' read -r cname image; do
      [ -n "$cname" ] && printf 'S\tdocker:%s\t%s\trunning\n' "$cname" "${image:--}"
    done
  fi
fi
# dep_scan <dir> <name>: one D row plus an F row per major gap and security
# issue for one project, using that project's own npm/pip tooling.
dep_scan() {
  local dir=$1 name=$2 pip='' py='' entry out audit npm_bin='' total=0 outdated=0 major=0 security=0 reason=''
  if [ -f "$dir/package.json" ]; then
    if ! have_json; then
      printf 'D\t%s\tnode\t0\t0\t0\t0\tjq not installed on PC02\n' "$name"
    else
      npm_bin=$(real_path npm 2>/dev/null) || npm_bin=
      total=$(jq -r '((.dependencies // {}) + (.devDependencies // {})) | length' "$dir/package.json" 2>/dev/null)
      case "$total" in ''|*[!0-9]*) total=0 ;; esac
      if [ -z "$npm_bin" ]; then
        printf 'D\t%s\tnode\t0\t%s\t0\t0\tnpm not installed on PC02\n' "$name" "$total"
      elif [ ! -f "$dir/package-lock.json" ] && [ ! -f "$dir/npm-shrinkwrap.json" ]; then
        printf 'D\t%s\tnode\t0\t%s\t0\t0\tno package-lock.json; npm cannot compare against a resolved tree\n' "$name" "$total"
      else
        out=$( ( cd "$dir" && probe_json 25 "$npm_bin" outdated --json ) ) || true
        if [ -z "$out" ] || ! printf '%s' "$out" | jq -e 'type == "object"' >/dev/null 2>&1; then
          printf 'D\t%s\tnode\t0\t%s\t0\t0\tnpm outdated read failed\n' "$name" "$total"
        else
          outdated=$(printf '%s' "$out" | jq 'length' 2>/dev/null)
          case "$outdated" in ''|*[!0-9]*) outdated=0 ;; esac
          major=$(printf '%s' "$out" | jq 'def is_maj($c; $l): ($c != "" and $l != "") and (($c | split(".")) as $cs | ($l | split(".")) as $ls | ($cs[0] != $ls[0]) or ($cs[0] == "0" and ($cs[1] // "") != "" and ($ls[1] // "") != "" and $cs[1] != $ls[1])); [to_entries[] | select(is_maj(.value.current // ""; .value.latest // ""))] | length' 2>/dev/null)
          case "$major" in ''|*[!0-9]*) major=0 ;; esac
          printf '%s' "$out" | jq -r --arg n "$name" 'def is_maj($c; $l): ($c != "" and $l != "") and (($c | split(".")) as $cs | ($l | split(".")) as $ls | ($cs[0] != $ls[0]) or ($cs[0] == "0" and ($cs[1] // "") != "" and ($ls[1] // "") != "" and $cs[1] != $ls[1])); to_entries[] | select(is_maj(.value.current // ""; .value.latest // "")) | "F\t\($n)\tnode\t\(.key)\t\(.value.current)\t\(.value.latest)\tmajor\t-"'
          audit=$( ( cd "$dir" && probe_json 25 "$npm_bin" audit --json ) ) || true
          if printf '%s' "$audit" | jq -e '.vulnerabilities | type == "object"' >/dev/null 2>&1; then
            security=$(printf '%s' "$audit" | jq '[.vulnerabilities | to_entries[] | select(.value.severity == "high" or .value.severity == "critical")] | length' 2>/dev/null)
            case "$security" in ''|*[!0-9]*) security=0 ;; esac
            printf '%s' "$audit" | jq -r --arg n "$name" '.vulnerabilities | to_entries[] | select(.value.severity == "high" or .value.severity == "critical") | "F\t\($n)\tnode\t\(.key)\t-\t-\tsecurity\t\(.value.severity)"'
          else
            reason='npm audit returned no report'
          fi
          printf 'D\t%s\tnode\t%s\t%s\t%s\t%s\t%s\n' "$name" "$outdated" "$total" "$major" "$security" "${reason:--}"
        fi
      fi
    fi
  fi
  if [ ! -f "$dir/requirements.txt" ] && [ ! -f "$dir/pyproject.toml" ]; then
    return
  fi
  pip='' reason='' total=0 outdated=0 major=0 security=0
  for entry in "$dir/.venv/bin/pip" "$dir/venv/bin/pip"; do
    [ -x "$entry" ] && { pip=$entry; break; }
  done
  if [ -z "$pip" ]; then
    printf 'D\t%s\tpython\t0\t0\t0\t0\tPython virtualenv not found; pip outdated/audit not run\n' "$name"
    return
  fi
  py=${pip%/pip}/python
  [ -x "$py" ] || py=${pip%/pip}/python3
  [ -x "$py" ] || py=
  if ! have_json; then
    printf 'D\t%s\tpython\t0\t0\t0\t0\tjq not installed on PC02\n' "$name"; return
  fi
  total=$(probe_json 25 "$pip" list --format=json | jq 'length' 2>/dev/null)
  case "$total" in ''|*[!0-9]*) total=0 ;; esac
  out=$(probe_json 25 "$pip" list --outdated --format=json)
  if [ -n "$out" ] && printf '%s' "$out" | jq -e 'type == "array"' >/dev/null 2>&1; then
    outdated=$(printf '%s' "$out" | jq 'length' 2>/dev/null)
    case "$outdated" in ''|*[!0-9]*) outdated=0 ;; esac
    major=$(printf '%s' "$out" | jq 'def is_maj($c; $l): ($c != "" and $l != "") and (($c | split(".")) as $cs | ($l | split(".")) as $ls | ($cs[0] != $ls[0]) or ($cs[0] == "0" and ($cs[1] // "") != "" and ($ls[1] // "") != "" and $cs[1] != $ls[1])); [.[] | select(is_maj(.version // ""; .latest_version // ""))] | length' 2>/dev/null)
    case "$major" in ''|*[!0-9]*) major=0 ;; esac
    printf '%s' "$out" | jq -r --arg n "$name" 'def is_maj($c; $l): ($c != "" and $l != "") and (($c | split(".")) as $cs | ($l | split(".")) as $ls | ($cs[0] != $ls[0]) or ($cs[0] == "0" and ($cs[1] // "") != "" and ($ls[1] // "") != "" and $cs[1] != $ls[1])); .[] | select(is_maj(.version // ""; .latest_version // "")) | "F\t\($n)\tpython\t\(.name)\t\(.version)\t\(.latest_version)\tmajor\t-"'
  else
    reason='pip list --outdated returned no JSON'
  fi
  if [ -z "$py" ]; then
    reason="${reason:+$reason; }virtualenv interpreter not found; pip-audit not run"
  elif ! command -v pip-audit >/dev/null 2>&1; then
    reason="${reason:+$reason; }pip-audit not installed"
  else
    audit=$(probe_json 30 env PIPAPI_PYTHON_LOCATION="$py" pip-audit -f json)
    if printf '%s' "$audit" | jq -e '.dependencies | type == "array"' >/dev/null 2>&1; then
      security=$(printf '%s' "$audit" | jq '[.dependencies[] | select((.vulns // []) | length > 0)] | length' 2>/dev/null)
      case "$security" in ''|*[!0-9]*) security=0 ;; esac
      printf '%s' "$audit" | jq -r --arg n "$name" '.dependencies[] | select((.vulns // []) | length > 0) | "F\t\($n)\tpython\t\(.name)\t\(.version)\t-\tsecurity\tvulnerable"'
    else
      reason="${reason:+$reason; }pip-audit returned no report"
    fi
  fi
  printf 'D\t%s\tpython\t%s\t%s\t%s\t%s\t%s\n' "$name" "$outdated" "$total" "$major" "$security" "${reason:--}"
}

root=${1:-${root:-}}
if [ -z "$root" ] || [ ! -d "$root" ]; then
  [ -z "$root" ] || printf 'U\tprojects\t%s not found\n' "$root"
  FM_TOOLKIT_DEADLINE=$batch_deadline fm_toolkit_checks
  exit 0
fi
dep_end=$(( batch_start + 180 ))
[ "$dep_end" -le $(( batch_deadline - 30 )) ] || dep_end=$(( batch_deadline - 30 ))
deps=0 capped=0
find "$root" -maxdepth 3 -type d -name .git 2>/dev/null | while IFS= read -r g; do
  d=${g%/.git}
  name=${d##*/}
  rel=$(git -C "$d" describe --tags --abbrev=0 2>/dev/null)
  [ -n "$rel" ] || rel=-
  unrel=0
  [ "$rel" = - ] || unrel=$(git -C "$d" rev-list --count "$rel"..HEAD 2>/dev/null)
  case "$unrel" in ''|*[!0-9]*) unrel=0 ;; esac
  changed=$(git -C "$d" log -1 --format=%cI 2>/dev/null)
  [ -n "$changed" ] || changed=-
  author=$(git -C "$d" log -1 --format=%an 2>/dev/null)
  [ -n "$author" ] || author=-
  printf 'P\t%s\t%s\t%s\t%s\t%s\n' "$name" "$rel" "$unrel" "$changed" "$author"
  if [ -f "$d/package.json" ] || [ -f "$d/requirements.txt" ] || [ -f "$d/pyproject.toml" ]; then
    if [ "$deps" -ge 10 ]; then
      [ "$capped" = 1 ] || printf 'U\tdependencies\tdependency audit capped at 10 projects\n'
      capped=1
    elif [ "$(date +%s)" -ge "$dep_end" ]; then
      [ "$capped" = 1 ] || printf 'U\tdependencies\ttime budget ran out before every PC02 dependency audit\n'
      capped=1
    else
      deps=$((deps + 1))
      dep_scan "$d" "$name"
    fi
  fi
done
FM_TOOLKIT_DEADLINE=$batch_deadline fm_toolkit_checks
REMOTE
}

run_pc02_remote() {  # <host> <root>
  local host=$1 root=$2 runner stdin_file
  [ -n "$SSH_BIN" ] && command -v "$SSH_BIN" >/dev/null 2>&1 || return 1
  runner=$TMP/pc02.runner.$$.sh
  stdin_file=$TMP/pc02.stdin.$$
  remote_script "$root" > "$stdin_file" || return 1
  {
    printf '#!/usr/bin/env bash\nexec %q' "$SSH_BIN"
    printf ' %q' -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=2
    printf ' -- %q bash -s <%q\n' "$host" "$stdin_file"
  } > "$runner"
  chmod 0700 "$runner"
  fm_run_timed 300 bash "$runner"
}

pc02_host() {
  if [ -n "${FM_VERSIONS_PC02_HOST+set}" ]; then printf '%s' "$FM_VERSIONS_PC02_HOST"; return 0; fi
  cfg '.pc02_host'
}

collect_pc02() {
  [ "${FM_VERSIONS_SKIP_REMOTE:-0}" = 1 ] && return 0
  # An explicitly empty FM_VERSIONS_PC02_HOST skips PC02 rather than falling
  # back to config.
  [ -n "${FM_VERSIONS_PC02_HOST+set}" ] && [ -z "$FM_VERSIONS_PC02_HOST" ] && return 0
  local host root out rc
  host=$(pc02_host)
  if [ -z "$host" ]; then
    unavailable_row PC02 pc02 'no PC02 host configured (set pc02_host in config/versions-snapshot.json)'
    return 0
  fi
  case "$host" in
    -*|*[!A-Za-z0-9._-]*) unavailable_row PC02 pc02 "unsafe PC02 host name: $host"; return 0 ;;
  esac
  root=$(cfg '.pc02_projects_root')
  [ -n "$root" ] || root=${FM_VERSIONS_PC02_PROJECTS_ROOT:-}
  if [ -z "$root" ]; then
    unavailable_row PC02 projects 'no PC02 projects root configured (set pc02_projects_root in config/versions-snapshot.json)'
  fi
  out=$(run_pc02_remote "$host" "$root" 2>/dev/null; r=$?; printf .; exit "$r")
  rc=$?
  out=${out%.}
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ]; then
    unavailable_row PC02 pc02 "PC02 read failed (status $rc)"
    return 0
  fi
  [ "$rc" -ne 124 ] \
    || unavailable_row PC02 pc02 'PC02 read timed out; only the rows completed before the bound are reported'
  if [ "$rc" -eq 124 ]; then
    case "$out" in
      *$'\n') ;;
      *$'\n'*) out=${out%$'\n'*} ;;
      *) out= ;;
    esac
  fi
  local tag a b c d e f g inst state latest source reason release last
  local spec published published_id version_url url hit
  while IFS=$'\t' read -r tag a b c d e f g; do
    case "$tag" in
      R)
        inst=$b; [ "$inst" = - ] && inst=
        reason=$c; [ "$reason" = - ] && reason=
        latest='' source='' hit='' spec=
        spec=$(builtin_entry runtime "$a") || spec=
        if [ -n "$inst" ] && [ -n "$spec" ]; then
          IFS=$FIELD_SEP read -r _ _ _ published published_id version_url _ _ <<< "$spec"
          IFS=$FIELD_SEP read -r latest source hit <<< "$(latest_for "$published" "$published_id" "$version_url")"
        fi
        if [ -z "$inst" ]; then
          reason=${reason:-not installed}
        elif [ -n "$latest" ]; then
          reason=
        else
          reason=${reason:-${hit:-no update source configured}}
        fi
        tool_row "$RUNTIMES" PC02 runtime "$a" "$inst" "$latest" unknown "$source" "$reason" '' ''
        ;;
      S)
        inst=$b; [ "$inst" = - ] && inst=
        state=$c; [ -n "$state" ] || state=unknown
        latest='' source='' hit='' spec='' url=''
        case "$a" in
          docker:*) hit='container image tag (registry digest not compared)' ;;
        esac
        if [ -z "$hit" ]; then
          spec=$(builtin_entry service "$a") || spec=
          if [ -n "$spec" ]; then
            IFS=$FIELD_SEP read -r _ _ _ published published_id version_url url _ <<< "$spec"
            IFS=$FIELD_SEP read -r latest source hit <<< "$(latest_for "$published" "$published_id" "$version_url")"
          fi
        fi
        if [ -z "$inst" ]; then
          reason='installed version not reported'
        elif [ -n "$latest" ]; then
          reason=
        else
          reason=${hit:-no update source configured}
        fi
        tool_row "$SERVICES" PC02 service "$a" "$inst" "$latest" unknown "$source" "$reason" "$url" "$state"
        ;;
      P)
        release=$b; [ "$release" = - ] && release=
        last=$d; [ "$last" = - ] && last=
        last=$(iso_utc "$last")
        reason=
        [ -n "$release" ] || reason='no release tag'
        # The PC02 batch reads git facts only; the merged-PR columns stay empty
        # by design, so say so rather than leave a blank that reads as "none".
        reason=${reason:+$reason; }'merged PR not read on PC02'
        jq -cn --arg machine PC02 --arg name "$(clean "$a")" --arg release "$(clean "$release")" \
          --arg unreleased "$(num_or "$c" 0)" --arg last "$(clean "$last")" \
          --arg author "$(clean "$e")" --arg reason "$reason" --arg read "$READ_ISO" \
          '{machine:$machine,name:$name,current_release:$release,release_date:"",merged_unreleased:($unreleased|tonumber),last_change:$last,last_change_author:$author,last_merged_pr:"",last_merged_pr_author:"",last_merged_pr_url:"",last_worked:$last,last_worked_author:$author,reason:$reason,read_utc:$read}' >> "$PROJECTS"
        ;;
      D)
        reason=$g; [ "$reason" = - ] && reason=
        dep_row PC02 "$a" "$b" "$(num_or "$c" 0)" "$(num_or "$d" 0)" \
          "$(num_or "$e" 0)" "$(num_or "$f" 0)" "$reason"
        ;;
      F)
        inst=$d; [ "$inst" = - ] && inst=
        latest=$e; [ "$latest" = - ] && latest=
        reason=$g; [ "$reason" = - ] && reason=
        dep_finding PC02 "$a" "$b" "$c" "$inst" "$latest" "$f" "$reason"
        ;;
      K) toolkit_row PC02 "$a" "$b" "$c" "$d" ;;
      U) unavailable_row PC02 "$a" "$b" ;;
    esac
  done <<< "$out"
}

# --- alerts ----------------------------------------------------------------

# alert_eval <previous-snapshot> <new-snapshot>: JSON {line, baseline}. line
# names every row that became behind (or behind a newer release) or broken
# since the previous snapshot, else empty. baseline carries the known keys
# forward across a skipped or unavailable collection so a row that simply was
# not measured is not reported as new when it returns. A first or corrupt
# previous snapshot has no baseline, so everything behind or broken is new.
alert_eval() {
  local prev=$1 new=$2 baseline=$ALERT_BASELINE
  if [ ! -f "$prev" ] || ! jq -e . "$prev" >/dev/null 2>&1; then
    prev=/dev/null
    baseline=/dev/null
  fi
  if [ ! -f "$baseline" ] || ! jq -e . "$baseline" >/dev/null 2>&1; then
    baseline=/dev/null
  fi
  jq -cn --slurpfile p "$prev" --slurpfile n "$new" --slurpfile b "$baseline" '
    def rows($s): ($s[0] // {}) as $x
      | [ (($x.tools // []), ($x.runtimes // []), ($x.services // []))[] ];
    def behind_items($s): [ rows($s)[] | select(.behind == "patch" or .behind == "minor" or .behind == "major")
      | {t: "behind", id: "\(.machine)|\(.kind)|\(.name)", k: "\(.machine)|\(.kind)|\(.name)|\(.latest)",
         text: "\(.machine) \(.name) \(.installed) -> \(.latest) (\(.behind))"} ];
    def broken_items($s): [ rows($s)[] | select(.state == "broken" or .state == "failed")
      | {t: "broken", id: "\(.machine)|\(.kind)|\(.name)", k: "\(.machine)|\(.kind)|\(.name)",
         text: "\(.machine) \(.name) \(.state)\(if (.reason // "") != "" then ": " + (.reason | .[0:90]) else "" end)"} ];
    def prior($b): [ ($b[0].keys // [])[]
      | select(type == "object" and (.k | type == "string") and (.id | type == "string") and (.t | type == "string")) ];
    def observed($s; $e):
      if $e.t == "behind" then
        any(rows($s)[]; "\(.machine)|\(.kind)|\(.name)" == $e.id and .behind != "unknown")
      else
        any(rows($s)[]; "\(.machine)|\(.kind)|\(.name)" == $e.id)
      end;
    def list($xs): ($xs[0:6] | join(", ")) + (if ($xs | length) > 6 then ", and \(($xs | length) - 6) more" else "" end);
    (behind_items($p) + broken_items($p) + prior($b) | map(.k)) as $old
    | (behind_items($n) + broken_items($n)) as $new_items
    | ([ $new_items[] | select(.k as $k | $old | index($k) | not) ]) as $fresh
    | ([ $fresh[] | select(.t == "behind") | .text ]) as $fb
    | ([ $fresh[] | select(.t == "broken") | .text ]) as $fk
    | {
        line: ([ (if ($fb | length) > 0 then "\($fb | length) newly behind: \(list($fb))" else empty end),
                  (if ($fk | length) > 0 then "\($fk | length) newly broken: \(list($fk))" else empty end) ]
               | if length > 0 then "versions: " + join("; ") else "" end),
        baseline: {schema: "fm-versions-alerts.v1",
          keys: (([ (prior($b) + behind_items($p) + broken_items($p))[]
                    | select(observed($n; .) | not) ] + $new_items)
                 | map({t: .t, id: .id, k: .k}) | unique_by(.t, .k))}
      }' 2>/dev/null
}

queue_enabled() {
  case "${FM_VERSIONS_QUEUE:-}" in
    1) return 0 ;;
    0) return 1 ;;
  esac
  [ "$(cfg '.queue_updates')" = true ]
}

# queue_summary: run fm-versions-queue.sh file and condense its result lines.
queue_summary() {
  local out rc queued held failed
  out=$(env FM_HOME="$FM_HOME" FM_VERSIONS_HOME="$FM_HOME" FM_VERSIONS_STATE_DIR="$STATE" FM_VERSIONS_CONFIG="$CONFIG" \
    "$QUEUE_BIN" file 2>&1)
  rc=$?
  queued=$(printf '%s\n' "$out" | grep -c '^queued ')
  held=$(printf '%s\n' "$out" | grep -c '^held ')
  failed=$(printf '%s\n' "$out" | grep -c '^failed \|^fm-versions-queue: ')
  if [ "$rc" -ne 0 ] && [ "$failed" -eq 0 ]; then
    failed=1
  fi
  [ $((queued + held + failed)) -gt 0 ] || return 0
  printf 'update queue: %s queued, %s held for the captain%s' "$queued" "$held" \
    "$([ "$failed" -eq 0 ] || printf ', %s failed (run bin/fm-versions-queue.sh plan)' "$failed")"
}

# record_alerts <previous-snapshot>: append this run's alert as one pending
# line; `start` prints and clears pending lines so the watcher wakes on them.
record_alerts() {
  local prev=$1 result line queue='' tmp
  result=$(alert_eval "$prev" "$SNAPSHOT")
  line=$(printf '%s' "$result" | jq -r '.line // empty' 2>/dev/null)
  if [ -n "$result" ]; then
    tmp="$STATE/.versions-alerts.baseline.$$"
    if printf '%s' "$result" | jq -c '.baseline' > "$tmp" 2>/dev/null; then
      mv -f -- "$tmp" "$ALERT_BASELINE" 2>/dev/null || rm -f -- "$tmp"
    else
      rm -f -- "$tmp"
    fi
  fi
  if queue_enabled; then queue=$(queue_summary); fi
  if [ -n "$queue" ]; then
    if [ -n "$line" ]; then line="$line; $queue"; else line="versions: $queue"; fi
  fi
  [ -n "$line" ] || return 0
  printf '%s; full report: bin/fm-versions-snapshot.sh\n' "$line" >> "$ALERTS" 2>/dev/null \
    || printf 'fm-versions-collect: could not record alerts in %s\n' "$ALERTS" >&2
}

# emit_alerts: print pending alert lines once and clear them. The rename makes
# a concurrent run's append land in a fresh file instead of being lost.
emit_alerts() {
  local taken="$ALERTS.emitting.$$"
  [ -s "$ALERTS" ] || return 0
  mv -f -- "$ALERTS" "$taken" 2>/dev/null || return 0
  paste -sd'|' "$taken" | sed 's/|/ | /g'
  rm -f -- "$taken"
}

# --- assemble --------------------------------------------------------------

write_snapshot() {
  local epoch generated tmp
  epoch=$(now_epoch)
  generated=$READ_ISO
  mkdir -p "$STATE" 2>/dev/null || return 1
  tmp=$(mktemp "$STATE/.versions-snapshot.tmp.XXXXXX") || return 1
  if ! jq -n --arg schema "$SCHEMA" --arg generated "$generated" --arg epoch "$epoch" \
    --slurpfile tools "$TOOLS" --slurpfile runtimes "$RUNTIMES" \
    --slurpfile services "$SERVICES" --slurpfile projects "$PROJECTS" \
    --slurpfile dependencies "$DEPS" --slurpfile dependency_findings "$DEP_FINDINGS" \
    --slurpfile unavailable "$UNAVAILABLE" \
    'def dedupe($rows): $rows | group_by([.machine, .name]) | map(.[-1]);
     {schema:$schema,generated:$generated,generated_epoch:($epoch|tonumber),
      tools:(dedupe($tools)),runtimes:(dedupe($runtimes)),services:(dedupe($services)),
      projects:(dedupe($projects)),
      dependencies:$dependencies,dependency_findings:$dependency_findings,
      unavailable:$unavailable}' > "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  mv -f -- "$tmp" "$SNAPSHOT" || { rm -f -- "$tmp"; return 1; }
}

action_run() {  # <print-json>
  local print_json=$1
  READ_ISO=$(now_iso)
  DEADLINE=$(( $(real_epoch) + BUDGET_SECS ))
  TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-versions-collect.XXXXXX") || {
    printf 'fm-versions-collect: could not create a temporary work directory\n' >&2
    return 1
  }
  init_streams
  [ -z "$CONFIG_PROBLEM" ] || unavailable_row PC01 config "$CONFIG_PROBLEM"
  collect_watched_tools
  collect_builtin_runtimes
  collect_builtin_services
  collect_docker_containers
  collect_config_entries runtimes "$RUNTIMES" runtime
  collect_config_entries services "$SERVICES" service
  collect_projects
  collect_dependencies
  collect_toolkit
  collect_pc02
  mkdir -p "$STATE" 2>/dev/null || true
  if [ -f "$SNAPSHOT" ]; then cp -- "$SNAPSHOT" "$TMP/previous.json" 2>/dev/null || true; fi
  write_snapshot || { printf 'fm-versions-collect: could not write snapshot %s\n' "$SNAPSHOT" >&2; return 1; }
  record_alerts "$TMP/previous.json"
  if [ "$print_json" = 1 ]; then cat "$SNAPSHOT"; fi
  return 0
}

snapshot_epoch() {
  [ -f "$SNAPSHOT" ] || return 1
  jq -r '.generated_epoch // empty' "$SNAPSHOT" 2>/dev/null
}

# Portable single-flight lock: mkdir is atomic on every supported host and needs
# no flock. The detached child inherits the lock directory and its cleanup
# removes it, so the parent can return immediately. A dead owner's pid is
# reclaimed on the next start.
lock_dir_recent() {
  local mtime now
  mtime=$(stat -c %Y "$LOCKDIR" 2>/dev/null || stat -f %m "$LOCKDIR" 2>/dev/null) || return 1
  case "$mtime" in ''|*[!0-9]*) return 1 ;; esac
  now=$(real_epoch)
  [ $((now - mtime)) -lt 5 ]
}
write_lock_pid() {
  local pid=$1 tmp="$LOCKDIR/.pid.$$"
  printf '%s\n' "$pid" > "$tmp" 2>/dev/null && mv -f -- "$tmp" "$LOCKDIR/pid" 2>/dev/null
}
lock_owner_alive() {
  local pid
  if [ ! -e "$LOCKDIR/pid" ]; then
    lock_dir_recent && return 0
    return 1
  fi
  pid=$(head -n 1 "$LOCKDIR/pid" 2>/dev/null) || pid=
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null
}
take_run_lock() {
  mkdir -p "$STATE" 2>/dev/null || return 1
  if mkdir "$LOCKDIR" 2>/dev/null; then
    write_lock_pid "$$"
    return 0
  fi
  lock_owner_alive && return 2
  rm -rf -- "$LOCKDIR" 2>/dev/null || return 3
  if mkdir "$LOCKDIR" 2>/dev/null; then
    write_lock_pid "$$"
    return 0
  fi
  lock_owner_alive && return 2
  return 3
}
release_run_lock() { rm -rf -- "$LOCKDIR" 2>/dev/null || true; }

action_start() {  # <force> <quiet> <emit-alerts>
  local force=$1 quiet=${2:-0} emit=${3:-0} epoch now
  [ "$emit" = 1 ] && emit_alerts
  now=$(now_epoch)
  if [ "$force" != 1 ] && [ "$INTERVAL" -ne 0 ]; then
    epoch=$(snapshot_epoch) || epoch=0
    case "$epoch" in ''|*[!0-9]*) epoch=0 ;; esac
    if [ "$epoch" -gt 0 ] && [ "$now" -ge "$epoch" ] \
      && [ $((now - epoch)) -lt "$INTERVAL" ]; then
      return 0
    fi
  fi
  take_run_lock
  case $? in
    0) ;;
    2) return 0 ;;
    3) printf 'fm-versions-collect: could not create run lock %s; not collecting\n' "$LOCKDIR" >&2; return 1 ;;
    *) printf 'fm-versions-collect: could not create state directory %s\n' "$STATE" >&2; return 1 ;;
  esac
  # Detach three ways so the watcher's short per-check bound can never cut a
  # collection short: stdio to /dev/null, nohup, and its own process group.
  local monitor_was_on=0
  case $- in *m*) monitor_was_on=1 ;; esac
  set -m 2>/dev/null || true
  FM_VERSIONS_RUN_LOCK="$LOCKDIR" nohup "$SCRIPT_DIR/fm-versions-collect.sh" run >/dev/null 2>&1 </dev/null &
  local pid=$!
  [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true
  if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
    release_run_lock
    printf 'fm-versions-collect: could not detach the collection\n' >&2
    return 1
  fi
  # The child owns the lock now; its cleanup removes it. The parent must not,
  # and it records the child's pid so a future start can reclaim a dead owner.
  write_lock_pid "$pid"
  [ "$quiet" = 1 ] || printf '%s\n' "$pid"
  return 0
}

shim_content() {
  local home=$1
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    '# Auto-generated by fm-versions-collect.sh - daily versions snapshot shim.' \
    "export FM_HOME=$(printf '%q' "$home")" \
    "exec $(printf '%q' "$SCRIPT_DIR/fm-versions-collect.sh") start --quiet --emit-alerts"
}

action_arm() {
  local want home device tmp
  mkdir -p "$STATE" 2>/dev/null || {
    printf 'fm-versions-collect: could not create state directory %s\n' "$STATE" >&2
    return 1
  }
  case "$FM_HOME" in
    /*) home=$FM_HOME ;;
    *) home=$(CDPATH='' cd -- "$FM_HOME" 2>/dev/null && pwd -P) || {
      printf 'fm-versions-collect: could not resolve home directory %s\n' "$FM_HOME" >&2
      return 1
    } ;;
  esac
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || {
    printf 'fm-versions-collect: state directory is not a plain directory: %s\n' "$STATE" >&2
    return 1
  }
  device=$(fm_pr_file_device "$STATE") || {
    printf 'fm-versions-collect: could not read the state directory device: %s\n' "$STATE" >&2
    return 1
  }
  want=$(shim_content "$home")
  fm_pr_regular_destination_on_device_or_absent "$CHECK_SHIM" "$device" || {
    printf 'fm-versions-collect: check shim is not a regular file on the state device: %s\n' "$CHECK_SHIM" >&2
    return 1
  }
  if [ -f "$CHECK_SHIM" ] && [ ! -L "$CHECK_SHIM" ] && [ "$(cat "$CHECK_SHIM" 2>/dev/null)" = "$want" ] \
    && fm_custom_check_registered "$STATE" "$CHECK_ID" 2>/dev/null; then
    printf 'armed: state/%s.check.sh\n' "$CHECK_ID"
    return 0
  fi
  tmp=$(umask 077; mktemp "$STATE/.fm-versions-check.XXXXXX") || {
    printf 'fm-versions-collect: could not create a temporary check shim in %s\n' "$STATE" >&2
    return 1
  }
  if ! printf '%s\n' "$want" > "$tmp" || ! chmod 0700 "$tmp" \
    || ! fm_pr_private_file_valid "$tmp" 700 "$device"; then
    rm -f -- "$tmp"
    printf 'fm-versions-collect: could not write a private check shim %s\n' "$CHECK_SHIM" >&2
    return 1
  fi
  if ! fm_pr_regular_destination_on_device_or_absent "$CHECK_SHIM" "$device" \
    || ! mv -f -- "$tmp" "$CHECK_SHIM"; then
    rm -f -- "$tmp"
    printf 'fm-versions-collect: could not install the check shim %s\n' "$CHECK_SHIM" >&2
    return 1
  fi
  if ! FM_HOME="$home" FM_STATE_OVERRIDE="$STATE" "$REGISTER_BIN" "$CHECK_ID" >/dev/null; then
    rm -f -- "$CHECK_SHIM" "$CHECK_TRUST"
    printf 'fm-versions-collect: could not register the check shim with %s\n' "$REGISTER_BIN" >&2
    return 1
  fi
  printf 'armed: state/%s.check.sh\n' "$CHECK_ID"
}

action_disarm() {
  rm -f -- "$CHECK_SHIM" "$CHECK_TRUST" "$SNAPSHOT" "$ALERTS" "$ALERT_BASELINE"
  printf 'disarmed: state/%s.check.sh\n' "$CHECK_ID"
  printf 'removed: state/versions-snapshot.json\n'
}

action_status() {
  if [ ! -f "$SNAPSHOT" ]; then
    printf 'versions snapshot: absent\n'
    return 1
  fi
  jq -r '
    "generated=\(.generated) behind_tools=\([.tools[],.runtimes[],.services[] | select(.behind=="patch" or .behind=="minor" or .behind=="major")] | length) projects=\(.projects|length) unavailable=\(.unavailable|length)"
  ' "$SNAPSHOT" 2>/dev/null
}

# shellcheck source=bin/fm-check-lib.sh
. "$SCRIPT_DIR/fm-check-lib.sh"

case "${1:-run}" in
  run)
    shift || true
    pj=0
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --json) pj=1 ;;
        *) die_usage "unknown run option: $1" ;;
      esac
      shift
    done
    action_run "$pj"
    ;;
  start)
    shift || true
    f=0 q=0 e=0
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --force) f=1 ;;
        --quiet) q=1 ;;
        --emit-alerts) e=1 ;;
        *) die_usage "unknown start option: $1" ;;
      esac
      shift
    done
    action_start "$f" "$q" "$e"
    ;;
  arm) shift || true; [ "$#" -eq 0 ] || die_usage "unknown arm option: $1"; action_arm ;;
  disarm) shift || true; [ "$#" -eq 0 ] || die_usage "unknown disarm option: $1"; action_disarm ;;
  status) shift || true; [ "$#" -eq 0 ] || die_usage "unknown status option: $1"; action_status ;;
  -h|--help) usage ;;
  *) die_usage "unknown action: $1" ;;
esac
