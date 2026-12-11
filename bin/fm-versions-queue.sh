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
#   - runtimes[]/services[] row behind by patch or minor whose config entry
#     declares "update_class": "cli"              -> queued work item  (vu-)
#   - any other runtimes[]/services[] row behind by patch or minor, and any
#     tools/runtimes/services row behind by major -> captain hold      (vh-)
#   - dependencies[] row with security > 0        -> queued work item  (vs-)
#                                                    in that project's repo
#   - dependency_findings[] major gaps, one per project and ecosystem
#                                                 -> captain hold      (vm-)
# A row with an unknown or ahead comparison, or with no published latest, is
# never filed.
#
# Identity and deduplication. Every id is the stem <prefix>-<machine>-<subject>
# (lowercase [a-z0-9-]) plus, for a tool row, .v<latest> (for example
# vu-pc01-gh.v2-107-0), at most 64 characters; the dot cannot occur in a stem,
# so gh never matches gh-axi. An update is skipped while any open backlog item
# (not done) has that exact stem or that stem followed by a dot, so a newer
# upstream release does not stack a second item beside one still open, and a
# filed item is never filed twice.
#
# config/versions-snapshot.json "queue_updates": true makes
# `fm-versions-collect.sh run` call `file` after every collection; absent or
# false keeps filing manual. docs/configuration.md's "Fleet versions" section
# owns that key and the update_class entry field.
#
# Seams (tests): FM_VERSIONS_HOME, FM_VERSIONS_STATE_DIR, FM_VERSIONS_CONFIG as
# in the collector; FM_VERSIONS_QUEUE_TASKS (backlog command, default
# bin/fm-tasks-axi.sh) and FM_VERSIONS_QUEUE_HOLD (hold command, default
# bin/fm-captain-hold.sh).
#
# Exit 0 when every planned update was filed or skipped, 1 when the snapshot is
# missing or any filing failed, 2 on a usage error.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_VERSIONS_HOME:-${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}}"
STATE="${FM_VERSIONS_STATE_DIR:-${FM_STATE_OVERRIDE:-$FM_HOME/state}}"
CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
CONFIG=${FM_VERSIONS_CONFIG:-$CONFIG_DIR/versions-snapshot.json}
SNAPSHOT="$STATE/versions-snapshot.json"
TASKS_BIN=${FM_VERSIONS_QUEUE_TASKS:-$SCRIPT_DIR/fm-tasks-axi.sh}
HOLD_BIN=${FM_VERSIONS_QUEUE_HOLD:-$SCRIPT_DIR/fm-captain-hold.sh}

usage() { sed -n '2,/^set -u$/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

slug() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]\{1,\}/-/g; s/^-//; s/-$//'; }

# make_id <prefix> <machine> <subject> [<target>] -> "<stem>\t<id>"
make_id() {
  local stem target id
  stem="$1-$(slug "$2")-$(slug "$3")"
  stem=${stem:0:48}
  stem=${stem%-}
  target=$(slug "${4:-}")
  id=$stem${target:+.v$target}
  id=${id:0:64}
  id=${id%-}
  printf '%s\t%s\n' "$stem" "$id"
}

# cli_names: config runtimes/services entries that declare update_class "cli".
cli_names() {
  [ -f "$CONFIG" ] || return 0
  jq -r '[(.runtimes // [])[], (.services // [])[]] | .[] | select(type == "object" and .update_class == "cli") | .name // empty' \
    "$CONFIG" 2>/dev/null
}

# plan_rows: one tab-separated row per update to consider:
#   <action item|hold> <prefix> <machine> <subject> <target> <repo> <title> <body>
# An empty field is written "-" because read collapses adjacent tab separators.
plan_rows() {
  local clis
  clis=$(cli_names | jq -R . | jq -sc .)
  [ -n "$clis" ] || clis='[]'
  jq -r --argjson clis "$clis" '
    def lvl: .behind;
    def line: "\(.machine) \(.name) \(.installed) -> \(.latest) (\(.behind))";
    ( [ (.tools // [])[] | . + {section:"tools"} ],
      [ (.runtimes // [])[] | . + {section:"runtimes"} ],
      [ (.services // [])[] | . + {section:"services"} ] ) | .[]
    | select(.behind == "patch" or .behind == "minor" or .behind == "major")
    | select((.latest // "") != "")
    | (if .behind != "major" and (.section == "tools" or ((.name) as $n | $clis | index($n)))
       then "item" else "hold" end) as $act
    | [ $act, (if $act == "item" then "vu" else "vh" end), .machine, .name, .latest, "firstmate",
        (if $act == "item"
         then "Update \(.name) on \(.machine): \(.installed) -> \(.latest) (\(.behind))"
         else "Captain decision: update \(.name) on \(.machine) \(.installed) -> \(.latest) (\(.behind))" end),
        "Filed by bin/fm-versions-queue.sh from the versions snapshot: \(line). Kind \(.kind), source \(.source // "-")." ]
    | @tsv' "$SNAPSHOT"
  jq -r '
    (.dependency_findings // []) as $f
    | (.dependencies // [])[] | select((.security // 0) > 0)
    | . as $d
    | ([ $f[] | select(.machine == $d.machine and .project == $d.project and .ecosystem == $d.ecosystem and .kind == "security") | .name ] | unique | join(", ")) as $names
    | [ "item", "vs", .machine, "\(.project)-\(.ecosystem)", "-", .project,
        "Security dependency fixes: \(.project) \(.ecosystem) on \(.machine) (\(.security) vulnerable)",
        "Filed by bin/fm-versions-queue.sh from the versions snapshot: \(.security) security finding(s) in \(.project) (\(.ecosystem), \(.machine)): \(if $names == "" then "see the snapshot" else $names end). Fix through a PR." ]
    | @tsv' "$SNAPSHOT"
  jq -r '
    [ (.dependency_findings // [])[] | select(.kind == "major") ]
    | group_by([.machine, .project, .ecosystem])[]
    | . as $g | $g[0] as $h
    | [ "hold", "vm", $h.machine, "\($h.project)-\($h.ecosystem)", "-", $h.project,
        "Captain decision: \($g | length) major dependency update(s) in \($h.project) \($h.ecosystem) on \($h.machine)",
        "Filed by bin/fm-versions-queue.sh from the versions snapshot: major gaps in \($h.project) (\($h.ecosystem), \($h.machine)): \([ $g[] | "\(.name) \(.installed // "?") -> \(.latest // "?")" ] | join(", "))." ]
    | @tsv' "$SNAPSHOT"
}

# open_ids: ids of every backlog item that is not done; status 1 when the
# backlog cannot be read, so an unread backlog never looks empty.
open_ids() {
  local listing
  listing=$("$TASKS_BIN" list --limit 100000 2>/dev/null) || return 1
  printf '%s\n' "$listing" | grep -q '^count: ' || return 1
  printf '%s\n' "$listing" \
    | sed -n 's/^  \([A-Za-z0-9._-]\{1,\}\),\([a-z_]\{1,\}\),.*/\1 \2/p' \
    | awk '$2 != "done" { print $1 }'
}

run() {  # <plan|file>
  local mode=$1 open act prefix machine subject target repo title body pair stem id hit failed=0 n=0
  if [ ! -f "$SNAPSHOT" ] || ! jq -e '.schema == "fm-versions-snapshot.v1"' "$SNAPSHOT" >/dev/null 2>&1; then
    printf 'fm-versions-queue: no versions snapshot at %s\n' "$SNAPSHOT" >&2
    return 1
  fi
  if ! open=$(open_ids); then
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
    hit=$(printf '%s\n' "$open" | awk -v s="$stem" '$0 == s || index($0, s ".") == 1 { print; exit }')
    if [ -n "$hit" ]; then
      printf 'skip %s: open item %s\n' "$id" "$hit"
      continue
    fi
    if [ "$mode" = plan ]; then
      printf 'would-%s %s: %s\n' "$act" "$id" "$title"
      continue
    fi
    if [ "$act" = item ]; then
      if "$TASKS_BIN" add "$id" "$title" --kind task --repo "$repo" --priority 2 --body "$body" --queue >/dev/null 2>&1; then
        printf 'queued %s: %s\n' "$id" "$title"
        open=$(printf '%s\n%s\n' "$open" "$id")
      else
        printf 'failed %s: backlog add refused\n' "$id"; failed=1
      fi
    else
      if "$HOLD_BIN" hold "$id" --title "$title" --repo "$repo" --reason "$body" >/dev/null 2>&1; then
        printf 'held %s: %s\n' "$id" "$title"
        open=$(printf '%s\n%s\n' "$open" "$id")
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
