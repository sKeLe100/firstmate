#!/usr/bin/env bash
# fm-versions-queue.sh - turn the versions snapshot into queued update work.
#
# Reads state/versions-snapshot.json (bin/fm-versions-collect.sh) and files,
# through this home's own backlog tooling, one work item per update firstmate
# may start without asking, and one captain hold per update the captain must
# approve first. It queues work only: it never installs, upgrades, restarts,
# or edits a tool, runtime, service, or project.
#
# Usage:
#   fm-versions-queue.sh plan     print what `file` would do; changes nothing
#   fm-versions-queue.sh file     file the plan; one result line per update
#   fm-versions-queue.sh --help
#
# Classification (the [safe-updates] standing rule this script serves lets
# firstmate start patch/minor CLI and AI-tool updates and project security
# fixes, and asks first for services, runtimes, the OS, drivers, and any major
# version):
#   - tools[] row behind by patch or minor        -> queued work item  (vu-)
#     unless config sets "update_class" != "cli"  -> captain hold      (vh-)
#   - runtimes[]/services[] row behind by patch or minor whose config entry
#     declares "update_class": "cli"              -> queued work item  (vu-)
#   - any other runtimes[]/services[] row behind by patch or minor, and any
#     tools/runtimes/services row behind by major -> captain hold      (vh-)
#   - dependencies[] row with security > 0, deduped across machines by project
#     and ecosystem                               -> queued work item  (vs-)
#                                                    in that project's repo
#   - dependency_findings[] major gaps, deduped across machines by project and
#     ecosystem                                   -> captain hold      (vm-)
# A row with an unknown or ahead comparison, or with no published latest, is
# never filed.
#
# Identity and deduplication. Tool/runtime/service ids use the stem
# <prefix>-<machine>-<subject> plus .v<latest> (for example
# vu-pc01-gh.v2-107-0). Repo-scoped dependency ids use <prefix>-<project>-<eco>
# plus .f<8-hex> (a deterministic fingerprint of the sorted findings). Stems
# are lowercase [a-z0-9-] up to 48 chars, full ids up to 64 chars; the dot
# cannot occur in a stem, so gh never matches gh-axi. An update is skipped
# while any open backlog item (state != done) has that exact stem or that stem
# followed by a dot, so a newer upstream release does not stack a second item
# beside one still open. For captain holds (vh-, vm-), an exact-id done item
# (live or in the tasks-axi Done archive) is skipped because the captain
# already decided that exact target or finding set; a newer version or changed
# finding set produces a new id. For work items (vu-, vs-), an exact-id done
# item whose update still appears in a fresh snapshot advances to a fresh
# -r2/-r3/... suffix so recurring updates are never silently swallowed by
# tasks-axi's already-exists response.
#
# config/versions-snapshot.json "queue_updates": true makes
# `fm-versions-collect.sh run` call `file` after every collection; absent or
# false keeps filing manual. docs/configuration.md's "Fleet versions" section
# owns that key and the update_class entry field.
#
# Seams (tests): FM_VERSIONS_HOME, FM_VERSIONS_STATE_DIR, FM_VERSIONS_CONFIG,
# FM_VERSIONS_WATCHED_TOOLS as in the collector; FM_VERSIONS_QUEUE_TASKS
# (backlog command, default bin/fm-tasks-axi.sh) and FM_VERSIONS_QUEUE_HOLD
# (hold command, default bin/fm-captain-hold.sh).
#
# Exit 0 when every planned update was filed or skipped, 1 when the snapshot is
# missing or any filing failed, 2 on a usage error.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
if [ -n "${FM_VERSIONS_HOME:-}" ]; then
  FM_HOME="$FM_VERSIONS_HOME"
  unset FM_DATA_OVERRIDE
else
  FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
fi
export FM_HOME
STATE="${FM_VERSIONS_STATE_DIR:-${FM_STATE_OVERRIDE:-$FM_HOME/state}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
CONFIG=${FM_VERSIONS_CONFIG:-$CONFIG_DIR/versions-snapshot.json}
WATCHED=${FM_VERSIONS_WATCHED_TOOLS:-$CONFIG_DIR/watched-tools.json}
SNAPSHOT="$STATE/versions-snapshot.json"
TASKS_BIN=${FM_VERSIONS_QUEUE_TASKS:-$SCRIPT_DIR/fm-tasks-axi.sh}
HOLD_BIN=${FM_VERSIONS_QUEUE_HOLD:-$SCRIPT_DIR/fm-captain-hold.sh}

usage() { sed -n '2,/^set -u$/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

slug() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]\{1,\}/-/g; s/^-//; s/-$//'; }

short_hash() {
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | cut -c1-8
  elif command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | cut -c1-8
  else
    printf '%08x' "$(printf '%s' "$1" | cksum | awk '{print $1}')"
  fi
}

# make_id <prefix> <machine|-> <subject> [<target|f:fingerprint-input>] -> "<stem>\t<id>"
make_id() {
  local prefix=$1 machine=$2 subject=$3 raw_target=${4:-} stem suffix='' id
  if [ -n "$machine" ] && [ "$machine" != - ]; then
    stem="$prefix-$(slug "$machine")-$(slug "$subject")"
  else
    stem="$prefix-$(slug "$subject")"
  fi
  stem=${stem:0:48}
  stem=${stem%-}
  case "$raw_target" in
    ''|-) ;;
    f:*) suffix=".f$(short_hash "${raw_target#f:}")" ;;
    *)
      local t
      t=$(slug "$raw_target")
      [ -n "$t" ] && suffix=".v$t"
      ;;
  esac
  id=$stem$suffix
  id=${id:0:64}
  id=${id%-}
  printf '%s\t%s\n' "$stem" "$id"
}

# next_recurrence_id <base_id> <all_tasks>: pick <base>-r2, -r3, ... not in
# all_tasks while keeping the id <= 64 chars and preserving <stem>.
next_recurrence_id() {
  local base=$1 tasks=$2 n=2 cand prefix max_base
  while :; do
    max_base=$((64 - ${#n} - 2))
    prefix=${base:0:max_base}
    prefix=${prefix%-}
    cand="${prefix}-r${n}"
    if ! printf '%s\n' "$tasks" | awk -v id="$cand" '$1 == id { found=1; exit } END { exit !found }'; then
      printf '%s\n' "$cand"
      return 0
    fi
    n=$((n + 1))
  done
}

# plan_rows: one tab-separated row per update to consider:
#   <action item|hold> <prefix> <machine|-> <subject> <target> <repo> <title> <body>
# An empty field is written "-" because read collapses adjacent tab separators.
plan_rows() {
  local cfg_file=/dev/null watched_file=/dev/null
  if [ -f "$CONFIG" ] && jq -e 'type == "object"' "$CONFIG" >/dev/null 2>&1; then
    cfg_file=$CONFIG
  fi
  if [ -f "$WATCHED" ] && jq -e 'type == "object"' "$WATCHED" >/dev/null 2>&1; then
    watched_file=$WATCHED
  fi
  jq -r --slurpfile cfg "$cfg_file" --slurpfile watched "$watched_file" '
    ($cfg[0] // {}) as $c
    | ($watched[0] // {}) as $w
    | ([ ($c.runtimes // [])[], ($c.services // [])[] ]
       | map(select(type == "object" and .update_class == "cli") | .name // empty)) as $clis
    | ([ ($c.tools // [])[], ($w.tools // [])[] ]
       | map(select(type == "object" and (.update_class // "cli") != "cli") | .name // empty)) as $tool_holds
    | def line: "\(.machine) \(.name) \(.installed) -> \(.latest) (\(.behind))";
    ( [ (.tools // [])[] | . + {section:"tools"} ],
      [ (.runtimes // [])[] | . + {section:"runtimes"} ],
      [ (.services // [])[] | . + {section:"services"} ] ) | .[]
    | select(.behind == "patch" or .behind == "minor" or .behind == "major")
    | select((.latest // "") != "")
    | (if .behind != "major" and (
          (.section == "tools" and (((.name) as $n | $tool_holds | index($n)) | not))
          or (.section != "tools" and ((.name) as $n | $clis | index($n)))
        )
       then "item" else "hold" end) as $act
    | [ $act, (if $act == "item" then "vu" else "vh" end), .machine, .name, .latest, "firstmate",
        (if $act == "item"
         then "Update \(.name) on \(.machine): \(.installed) -> \(.latest) (\(.behind))"
         else "Captain decision: update \(.name) on \(.machine) \(.installed) -> \(.latest) (\(.behind))" end),
        "Filed by bin/fm-versions-queue.sh from the versions snapshot: \(line). Kind \(.kind), source \(.source // "-")." ]
    | @tsv' "$SNAPSHOT"
  jq -r '
    (.dependency_findings // []) as $f
    | [ (.dependencies // [])[] | select((.security // 0) > 0) ]
    | group_by([.project, .ecosystem])[]
    | . as $g | $g[0] as $h
    | ([ $g[].machine ] | unique | sort | join(", ")) as $machines
    | ([ $g[].security ] | max) as $sec
    | [ $f[] | select(.project == $h.project and .ecosystem == $h.ecosystem and .kind == "security") ] as $sf
    | ([ $sf[].name ] | unique | sort | join(", ")) as $names
    | (if ($sf | length) > 0
       then ([ $sf[] | "\(.name)|\(.installed // "")|\(.latest // "")|\(.severity // "")" ] | unique | sort | join(";"))
       else "security=\($sec)" end) as $fp
    | [ "item", "vs", "-", "\($h.project)-\($h.ecosystem)", "f:\($fp)", $h.project,
        "Security dependency fixes: \($h.project) \($h.ecosystem) (\($sec) vulnerable)",
        "Filed by bin/fm-versions-queue.sh from the versions snapshot: \($sec) security finding(s) in \($h.project) (\($h.ecosystem); machines: \($machines)): \(if $names == "" then "see the snapshot" else $names end). Fix through a PR." ]
    | @tsv' "$SNAPSHOT"
  jq -r '
    [ (.dependency_findings // [])[] | select(.kind == "major") ]
    | group_by([.project, .ecosystem])[]
    | . as $g | $g[0] as $h
    | ([ $g[].machine ] | unique | sort | join(", ")) as $machines
    | ([ $g[] | {name: .name, installed: (.installed // "?"), latest: (.latest // "?")} ]
       | unique_by([.name, .installed, .latest]) | sort_by(.name, .installed, .latest)) as $pkgs
    | ([ $pkgs[] | "\(.name)|\(.installed)|\(.latest)" ] | join(";")) as $fp
    | ([ $pkgs[] | "\(.name) \(.installed) -> \(.latest)" ] | join(", ")) as $summary
    | [ "hold", "vm", "-", "\($h.project)-\($h.ecosystem)", "f:\($fp)", $h.project,
        "Captain decision: \($pkgs | length) major dependency update(s) in \($h.project) \($h.ecosystem)",
        "Filed by bin/fm-versions-queue.sh from the versions snapshot: major gaps in \($h.project) (\($h.ecosystem); machines: \($machines)): \($summary)." ]
    | @tsv' "$SNAPSHOT"
}

toml_markdown_archive() {  # <toml-file>
  [ -f "$1" ] || return 0
  LC_ALL=C awk '
    function trim(v) { sub(/^[[:space:]]+/, "", v); sub(/[[:space:]]+$/, "", v); return v }
    BEGIN { insection = 0 }
    {
      line = $0
      sub(/[[:space:]]*#.*/, "", line)
      line = trim(line)
      if (line ~ /^\[[^]]+\]$/) { insection = (line == "[markdown]"); next }
      if (!insection) next
      if (line ~ /^archive[[:space:]]*=/) {
        sub(/^[^=]*=[[:space:]]*/, "", line)
        line = trim(line)
        gsub(/^"|"$/, "", line); gsub(/^\047|\047$/, "", line)
        print line
        exit
      }
    }
  ' "$1"
}

done_archive_path() {
  local data=$1 root archive=''
  root=$(CDPATH='' cd -- "$data/.." 2>/dev/null && pwd -P) || root=${data%/*}
  archive=$(toml_markdown_archive "$root/.tasks.toml")
  if [ -z "$archive" ] && [ -n "${HOME:-}" ]; then
    archive=$(toml_markdown_archive "$HOME/.tasks-axi/config.toml")
  fi
  case "$archive" in
    '') printf '%s/done-archive.md\n' "$data" ;;
    /*) printf '%s\n' "$archive" ;;
    *) printf '%s/%s\n' "$root" "$archive" ;;
  esac
}

# all_task_states: "<id> <state>" for every backlog item (including done and
# done-archived); status 1 when the backlog cannot be read, so an unread
# backlog never looks empty.
all_task_states() {
  local listing archive
  listing=$("$TASKS_BIN" list --limit 100000 2>/dev/null) || return 1
  printf '%s\n' "$listing" | grep -q '^count: ' || return 1
  printf '%s\n' "$listing" \
    | sed -n 's/^  \([A-Za-z0-9._-]\{1,\}\),\([a-z_]\{1,\}\),.*/\1 \2/p'
  archive=$(done_archive_path "$DATA")
  [ -f "$archive" ] || return 0
  awk '
    /^- \[[ x]\] / {
      id = substr($0, 7)
      sub(/[ \t].*/, "", id)
      if (id ~ /^[A-Za-z0-9._-]+$/) print id " done"
      next
    }
    /^- \*\*/ {
      id = substr($0, 4)
      sub(/\*\*.*/, "", id)
      if (id ~ /^[A-Za-z0-9._-]+$/) print id " done"
    }
  ' "$archive"
}

run() {  # <plan|file>
  local mode=$1 tasks act prefix machine subject target repo title body pair stem id hit done_hit add_out failed=0 n=0
  if [ ! -f "$SNAPSHOT" ] || ! jq -e '.schema == "fm-versions-snapshot.v1"' "$SNAPSHOT" >/dev/null 2>&1; then
    printf 'fm-versions-queue: no versions snapshot at %s\n' "$SNAPSHOT" >&2
    return 1
  fi
  if ! tasks=$(all_task_states); then
    printf 'fm-versions-queue: could not read the backlog through %s\n' "$TASKS_BIN" >&2
    return 1
  fi
  while IFS=$'\t' read -r act prefix machine subject target repo title body; do
    [ -n "$act" ] || continue
    n=$((n + 1))
    [ "$target" != - ] || target=
    pair=$(make_id "$prefix" "$machine" "$subject" "$target")
    stem=${pair%%$'\t'*}
    id=${pair#*$'\t'}
    hit=$(printf '%s\n' "$tasks" | awk -v s="$stem" '$2 != "done" && ($1 == s || index($1, s ".") == 1) { print $1; exit }')
    if [ -n "$hit" ]; then
      printf 'skip %s: open item %s\n' "$id" "$hit"
      continue
    fi
    done_hit=$(printf '%s\n' "$tasks" | awk -v id="$id" '$2 == "done" && $1 == id { print $1; exit }')
    if [ -n "$done_hit" ]; then
      if [ "$act" = hold ]; then
        printf 'skip %s: already decided (done)\n' "$id"
        continue
      fi
      id=$(next_recurrence_id "$id" "$tasks")
    fi
    if [ "$mode" = plan ]; then
      printf 'would-%s %s: %s\n' "$act" "$id" "$title"
      continue
    fi
    if [ "$act" = item ]; then
      if add_out=$("$TASKS_BIN" add "$id" "$title" --kind task --repo "$repo" --priority 2 --body "$body" --queue 2>&1); then
        if printf '%s\n' "$add_out" | grep -q '^already: true$'; then
          printf 'failed %s: backlog add reported already exists\n' "$id"; failed=1
        else
          printf 'queued %s: %s\n' "$id" "$title"
          tasks=$(printf '%s\n%s queued\n' "$tasks" "$id")
        fi
      else
        printf 'failed %s: backlog add refused\n' "$id"; failed=1
      fi
    else
      if "$HOLD_BIN" hold "$id" --title "$title" --repo "$repo" --reason "$body" >/dev/null 2>&1; then
        printf 'held %s: %s\n' "$id" "$title"
        tasks=$(printf '%s\n%s queued\n' "$tasks" "$id")
      else
        printf 'failed %s: captain hold refused\n' "$id"; failed=1
      fi
    fi
  done < <(plan_rows)
  [ "$n" -gt 0 ] || printf 'nothing to queue\n'
  return "$failed"
}

case "${1:-}" in
  plan|file) [ "$#" -eq 1 ] || { usage >&2; exit 2; }; run "$1" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
