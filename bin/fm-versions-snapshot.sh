#!/usr/bin/env bash
# fm-versions-snapshot.sh - read the daily versions snapshot for /fleet.
#
# This is the fast, read-only half of bin/fm-versions-collect.sh. It never
# probes a tool, project, host, or network; it renders state/versions-snapshot.json
# so /fleet stays instant and a stale snapshot is labelled stale rather than
# silently presented as current. The collector owns the schema, the docs, and
# the schedule; docs/configuration.md's "Fleet versions" section is the schema
# owner and bin/fm-versions-collect.sh's header owns the mechanics.
#
# Usage:
#   fm-versions-snapshot.sh                 full text report
#   fm-versions-snapshot.sh --summary       one short line for the /fleet header
#   fm-versions-snapshot.sh --section <s>   one section: tools|runtimes|services|
#                                           projects|dependencies|unavailable
#   fm-versions-snapshot.sh --json          the snapshot verbatim
#   fm-versions-snapshot.sh --help
#
# Exit 0 when a snapshot rendered, 1 when none exists yet, 2 on a usage error.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_VERSIONS_STATE_DIR:-${FM_STATE_OVERRIDE:-$FM_HOME/state}}"
CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
CONFIG=${FM_VERSIONS_CONFIG:-$CONFIG_DIR/versions-snapshot.json}
SNAPSHOT="$STATE/versions-snapshot.json"
DEFAULT_INTERVAL=86400

usage() { sed -n '2,/^set -u$/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

now_epoch() {
  case "${FM_VERSIONS_NOW:-}" in
    ''|*[!0-9]*) date +%s ;;
    *) printf '%s\n' "$FM_VERSIONS_NOW" ;;
  esac
}

human_age() {  # <seconds>
  local s=$1
  if [ "$s" -lt 60 ]; then printf '%ds ago\n' "$s"
  elif [ "$s" -lt 3600 ]; then printf '%dm ago\n' $((s / 60))
  elif [ "$s" -lt 86400 ]; then printf '%dh ago\n' $((s / 3600))
  else printf '%dd ago\n' $((s / 86400)); fi
}

interval() {
  local v
  if [ -n "${FM_VERSIONS_INTERVAL-}" ]; then
    case "$FM_VERSIONS_INTERVAL" in
      *[!0-9]*) printf '%s\n' "$DEFAULT_INTERVAL" ;;
      *) printf '%s\n' "$FM_VERSIONS_INTERVAL" ;;
    esac
    return 0
  fi
  if [ -f "$CONFIG" ]; then
    v=$(jq -r '.interval_seconds // empty' "$CONFIG" 2>/dev/null)
    case "$v" in ''|*[!0-9]*) ;; *) printf '%s\n' "$v"; return 0 ;; esac
  fi
  printf '%s\n' "$DEFAULT_INTERVAL"
}

# status_words <generated_epoch> -> "<age>, fresh|stale" or "absent"
status_words() {
  local epoch=$1 now age lim
  if [ -z "$epoch" ] || [ "$epoch" = 0 ]; then printf 'never collected'; return 0; fi
  now=$(now_epoch)
  age=$((now - epoch))
  [ "$age" -ge 0 ] || age=0
  lim=$(interval)
  if [ "$lim" -le 0 ] || [ "$age" -le "$lim" ]; then
    printf '%s, fresh' "$(human_age "$age")"
  else
    printf '%s, stale' "$(human_age "$age")"
  fi
}

require_snapshot() {
  [ -f "$SNAPSHOT" ] && jq -e '.schema == "fm-versions-snapshot.v1"' "$SNAPSHOT" >/dev/null 2>&1
}

emit_summary() {
  local epoch age_word behind security major dep_sec projects unavailable
  if ! require_snapshot; then
    printf 'Versions: no snapshot yet (run bin/fm-versions-collect.sh start)\n'
    return 1
  fi
  epoch=$(jq -r '.generated_epoch // 0' "$SNAPSHOT")
  age_word=$(status_words "$epoch")
  behind=$(jq '[.tools[],.runtimes[],.services[]? | select(.behind=="patch" or .behind=="minor" or .behind=="major")] | length' "$SNAPSHOT")
  security=$(jq '[.tools[],.runtimes[],.services[]? | select(.security=="yes")] | length' "$SNAPSHOT")
  major=$(jq '[.dependency_findings[] | select(.kind=="major")] | length' "$SNAPSHOT")
  dep_sec=$(jq '[.dependency_findings[] | select(.kind=="security")] | length' "$SNAPSHOT")
  projects=$(jq '[.projects[] | select((.merged_unreleased // 0) > 0)] | length' "$SNAPSHOT")
  unavailable=$(jq '.unavailable | length' "$SNAPSHOT")
  printf 'Versions: %s behind (%s security) | %s projects with unreleased merges | deps: %s major, %s security | %s unreadable | %s\n' \
    "$behind" "$security" "$projects" "$major" "$dep_sec" "$unavailable" "$age_word"
}

# table <jq-row-filter> <header...>: jq prints tab-separated rows, awk aligns.
table() {
  local filter=$1
  shift
  local rows
  rows=$(jq -r "$filter" "$SNAPSHOT" 2>/dev/null)
  {
    printf '%s\n' "$rows" | awk -F'\t' -v header="$*" '
      BEGIN { n = split(header, h, "|"); for (i = 1; i <= n; i++) w[i] = length(h[i]) }
      NF { for (i = 1; i <= NF; i++) if (length($i) > w[i]) w[i] = length($i) }
      { lines[NR] = $0 }
      END {
        for (i = 1; i <= n; i++) printf "%-*s  ", w[i], h[i]
        printf "\n"
        for (r = 1; r <= NR; r++) {
          split(lines[r], f, "\t")
          for (i = 1; i <= n; i++) printf "%-*s  ", w[i], (f[i] == "" ? "-" : f[i])
          printf "\n"
        }
      }'
  } | sed 's/[[:space:]]*$//'
}

emit_section() {
  local section=$1
  case "$section" in
    tools)
      printf 'Tools and CLIs\n'
      table '.tools[] | [.machine,.name,(.installed // "-"),(.latest // "-"),.behind,.security,(.state // "-"),(.reason // "-")] | @tsv' \
        'MACHINE|NAME|INSTALLED|LATEST|BEHIND|SECURITY|STATE|REASON'
      ;;
    runtimes)
      printf 'Runtimes and system\n'
      table '.runtimes[] | [.machine,.name,(.installed // "-"),(.latest // "-"),.behind,(.state // "-"),(.reason // "-")] | @tsv' \
        'MACHINE|NAME|INSTALLED|LATEST|BEHIND|STATE|REASON'
      ;;
    services)
      printf 'Hosted services\n'
      table '.services[] | [.machine,.name,(.installed // "-"),(.latest // "-"),.behind,(.state // "-"),(.reason // "-"),(.url // "-")] | @tsv' \
        'MACHINE|NAME|INSTALLED|LATEST|BEHIND|STATE|REASON|URL'
      ;;
    projects)
      printf 'Projects\n'
      table '.projects[] | [.machine,.name,(.current_release // "-"),(.merged_unreleased|tostring),((.last_worked // "") | if . == "" then "-" else . end),((.last_change_author // "") | if . == "" then "-" else . end),(.last_merged_pr_url // "-")] | @tsv' \
        'MACHINE|PROJECT|RELEASE|UNRELEASED|LAST WORKED|WORKER|LAST MERGED PR'
      ;;
    dependencies)
      printf 'Project dependencies\n'
      table '.dependencies[] | [.machine,.project,.ecosystem,(.outdated|tostring),(.total|tostring),(.major|tostring),(.security|tostring),(.reason // "-")] | @tsv' \
        'MACHINE|PROJECT|ECOSYSTEM|OUTDATED|TOTAL|MAJOR|SECURITY|REASON'
      local findings
      findings=$(jq -r '.dependency_findings[] | [.project,.ecosystem,.name,(.installed // "-"),(.latest // "-"),.kind,(.severity // "-")] | @tsv' "$SNAPSHOT" 2>/dev/null)
      if [ -n "$findings" ]; then
        printf '\nNamed findings (security and major gaps)\n'
        printf '%s\n' "$findings" | awk -F'\t' -v h='PROJECT|ECOSYSTEM|PACKAGE|INSTALLED|LATEST|KIND|SEVERITY' '
          BEGIN { n = split(h, hd, "|"); for (i = 1; i <= n; i++) w[i] = length(hd[i]) }
          NF { for (i = 1; i <= NF; i++) if (length($i) > w[i]) w[i] = length($i) }
          { lines[NR] = $0 }
          END {
            for (i = 1; i <= n; i++) printf "%-*s  ", w[i], hd[i]
            printf "\n"
            for (r = 1; r <= NR; r++) {
              split(lines[r], f, "\t")
              for (i = 1; i <= n; i++) printf "%-*s  ", w[i], f[i]
              printf "\n"
            }
          }' | sed 's/[[:space:]]*$//'
      fi
      ;;
    unavailable)
      printf 'Unreadable sources\n'
      table '.unavailable[] | [.machine,.source,.reason] | @tsv' 'MACHINE|SOURCE|REASON'
      ;;
    *) printf 'fm-versions-snapshot: unknown section: %s\n' "$section" >&2; return 2 ;;
  esac
}

emit_all() {
  local epoch
  epoch=$(jq -r '.generated_epoch // 0' "$SNAPSHOT")
  printf 'Fleet versions - checked %s (%s)\n\n' \
    "$(jq -r '.generated // "-"' "$SNAPSHOT")" "$(status_words "$epoch")"
  emit_section tools; printf '\n'
  emit_section runtimes; printf '\n'
  emit_section services; printf '\n'
  emit_section projects; printf '\n'
  emit_section dependencies; printf '\n'
  emit_section unavailable
}

MODE=all
SECTION=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --summary) MODE=summary ;;
    --json) MODE=json ;;
    --section)
      [ "$#" -ge 2 ] || { printf 'fm-versions-snapshot: --section needs a name\n' >&2; exit 2; }
      MODE=section; SECTION=$2; shift ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'fm-versions-snapshot: unknown argument: %s\n' "$1" >&2; exit 2 ;;
  esac
  shift
done

case "$MODE" in
  summary) emit_summary ;;
  json)
    require_snapshot || { printf 'fm-versions-snapshot: no snapshot yet\n' >&2; exit 1; }
    cat "$SNAPSHOT" ;;
  section)
    require_snapshot || { printf 'fm-versions-snapshot: no snapshot yet\n' >&2; exit 1; }
    emit_section "$SECTION" ;;
  all)
    require_snapshot || { printf 'fm-versions-snapshot: no snapshot yet\n' >&2; exit 1; }
    emit_all ;;
esac
