#!/usr/bin/env bash
# fm-bearings-snapshot.sh - compact, bounded, TOON-by-default bearings projection.
#
# A thin wrapper OVER the canonical bin/fm-fleet-snapshot.sh. It does not parse
# fleet state itself: it shells out to `fm-fleet-snapshot.sh --json`, projects that
# complete structured contract down to the small set of fields a "pick up where I
# left off" read needs, and renders TOON at the output boundary. The internal data
# model stays JSON (`--json` prints it verbatim); TOON is the default agent-facing
# format per the AXI standard, and TOON/JSON are parity representations of the same
# projected model. The projection is view-specific: it DROPS fields from the bearings
# output, it never removes them from - or otherwise weakens - the canonical snapshot,
# which stays complete.
# Open decision rows retain a bounded summary for overview use and a full question
# for decision presentation, including all options recorded in the hold reason.
#
# By default the canonical snapshot performs bounded concurrent remote-ledger reads
# for registered remote homes under one shared collection budget and may atomically
# refresh its parent-side ledger cache. It MAY surface PR URLs already recorded in
# task meta (recorded_prs), but performs no live GitHub discovery or checks. Live PR
# discovery/checks happen ONLY under --include-prs; all gh coupling lives in that
# branch and never in the canonical snapshot. The default output states explicitly
# (the prs: line and the omitted[] surfaces) what was not requested, so an absence is
# never ambiguous.
#
# This wrapper consumes canonical status decisions plus canonically normalized
# backlog roles, unresolved blockers, and captain actionability.
# Contributions project cached coverage and required actors from fm-contributions.sh;
# only captain rows are exposed, with counts for the other actors and unmeasured homes. It never infers
# decisions from report or visual-review prose or reimplements snapshot semantics.
# Underway (in_flight) projects every main live worker plus every active child
# from every readable secondmate ledger, independently of that home's
# bearings_state. Each row's name is the durable task title when nonblank and
# its durable task id otherwise, so renderers always receive a task-identifying
# label instead of having to substitute run status. Each row's lane is a
# mechanical machine-and-model label derived from the recorded harness and model
# (opencode-go/* -> opencode-go/<short-model>, pc02-llamaswap/* -> pc02,
# otherwise <harness>/<short-model>), falling back to the bare harness when the
# recorded model is absent or `default`; lane is null when that fallback has no
# recorded harness. Non-string harness or model fields from a foreign ledger are
# treated as absent, and the label is whitespace-normalized and length-bounded
# like the other row text.
# A home classified
# captain_decision because it has an open
# captain hold still contributes each working child as its own Underway row;
# the home row on secondmates[] keeps the decision and gate classification.
# Captain-hold placement follows the canonical snapshot's hold_bucket and
# nothing else; this wrapper never inspects hold reason or body prose. The
# buckets are total and mutually exclusive, so every captain hold appears in
# exactly one decision bucket and none can fall through both. An actively worked
# held task may also appear in Underway. A "live" hold is a default Captain's Call
# entry; "blocked", "dated", and "aged" leave the default Captain's Call, render
# as Charted Next gates stating why (the blocking work, the until date, or the
# floored age), and are counted in omitted[].
# --all-decisions reveals every captain hold available within the bounded snapshot
# and drops its gate, so a hold is never in both Captain's Call and Charted Next.
# Aging is a projection safety net only; the durable
# deferral remains re-holding with --until.
#
# Ordinary Charted Next gates are ordered by durable filed date, newest first,
# before the FM_BEARINGS_GATES bound is applied. Gates without a comparable filed
# date keep their input order after dated gates. The synthetic (return-catchup)
# posture row is reserved ahead of that ordering and bound so it always surfaces.
#
# Main-home inventory validity comes from the canonical snapshot's main_inventory
# object (orphan structured in-flight without meta, unstructured current rows).
# Bearings never invents Underway rows from backlog-only ids; it discloses those
# gaps in omitted[] and, when invalid, a Charted Next gate line so the four-section
# chat cannot claim an empty fleet while main current state is broken.
#
# An open away-return catch-up is disclosed the same way, as a single action-free
# (return-catchup) gate row naming the blockers left to clear or the reason the
# catch-up was retained. Reporting is not ordinary captain work, so the gate never
# suppresses the digest; an ACTIVE away window still refuses, because the right
# answer there is to run the return first. bin/fm-afk-return.sh owns the gate.
#
# The landed section merges this home's Done with the canonical snapshot's
# secondmate_landed roll-up (fm-fleet-snapshot.sh), so merges a secondmate managed -
# recorded in ITS OWN backlog, never the main one - are visible. It stays bounded by
# a per-home cap and an overall cap, with omitted[] disclosure of both and of any
# secondmate home whose backlog was unreadable; no live GitHub call is involved.
# The default landed baseline is balanced across homes: each home keeps its internal
# newest-first ordering, homes iterate in deterministic id order, sparse homes do not
# waste capacity, and --all-landed switches back to the complete global newest-first
# order. Which closed rows either side contributes is bin/fm-landed-lib.sh's rule.
#
# Flags:
#   (default)        compact projection with bounded remote-ledger collection, TOON
#   --json           the same projected model as JSON (machine/debug; parity form)
#   --include-prs    ALSO do live GitHub open-PR discovery + checks
#   --fields <list>  opt in to dropped surfaces: bodies,paths,actions,endpoints
#   --all-in-flight  include every in-flight task
#   --all-decisions  include every open decision and captain hold in the bounded snapshot
#   --all-secondmates include every aggregated secondmate record
#   --all-landed     include every landed record from every home (default: bounded)
#   --all-reports    include the full scout-report inventory (default: relevant only)
#   --all-queued     include every queued gate present in the bounded snapshot
#   --all-recorded-prs include every locally recorded PR
#   --all-unhealthy  include every unhealthy endpoint
#   --all-pr-repos   query every discovered repository under --include-prs
#   -h,--help        usage
#
# Output contract: `fm-bearings.v1`. No locks or reports; the underlying snapshot's
# parent-side remote-ledger cache refresh is the only default fleet-state mutation.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLEET="$SCRIPT_DIR/fm-fleet-snapshot.sh"
# shellcheck source=bin/fm-timeout-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-landed-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-landed-lib.sh"  # FM_LANDED_JQ_DEFS: the shared landed selector
# shellcheck source=bin/fm-quota-axi-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"  # FM_QUOTA_ROW_JQ, fm_quota_json_valid

# Bounds (overridable for tests / large fleets).
FM_BEARINGS_LANDED=${FM_BEARINGS_LANDED:-6}
FM_BEARINGS_LANDED_PER_HOME=${FM_BEARINGS_LANDED_PER_HOME:-$FM_BEARINGS_LANDED}
FM_BEARINGS_IN_FLIGHT=${FM_BEARINGS_IN_FLIGHT:-20}
FM_BEARINGS_DECISIONS=${FM_BEARINGS_DECISIONS:-20}
FM_BEARINGS_SECONDMATES=${FM_BEARINGS_SECONDMATES:-20}
FM_BEARINGS_SECONDMATE_STALE_SECONDS=${FM_BEARINGS_SECONDMATE_STALE_SECONDS:-900}
FM_BEARINGS_GATES=${FM_BEARINGS_GATES:-20}
FM_BEARINGS_REPORTS=${FM_BEARINGS_REPORTS:-20}
FM_BEARINGS_RECORDED_PRS=${FM_BEARINGS_RECORDED_PRS:-20}
FM_BEARINGS_UNHEALTHY=${FM_BEARINGS_UNHEALTHY:-20}
FM_BEARINGS_PR_REPOS=${FM_BEARINGS_PR_REPOS:-10}
FM_BEARINGS_PR_LIMIT=${FM_BEARINGS_PR_LIMIT:-20}
FM_BEARINGS_PR_TIMEOUT=${FM_BEARINGS_PR_TIMEOUT:-20}
case "$FM_BEARINGS_PR_TIMEOUT" in ''|*[!0-9]*|0) FM_BEARINGS_PR_TIMEOUT=20 ;; esac
validate_bound() {  # <name> <value>
  case "$2" in ''|*[!0-9]*|0) echo "fm-bearings-snapshot: $1 must be a positive integer" >&2; exit 2 ;; esac
}
validate_bound FM_BEARINGS_LANDED "$FM_BEARINGS_LANDED"
validate_bound FM_BEARINGS_LANDED_PER_HOME "$FM_BEARINGS_LANDED_PER_HOME"
validate_bound FM_BEARINGS_IN_FLIGHT "$FM_BEARINGS_IN_FLIGHT"
validate_bound FM_BEARINGS_DECISIONS "$FM_BEARINGS_DECISIONS"
validate_bound FM_BEARINGS_SECONDMATES "$FM_BEARINGS_SECONDMATES"
validate_bound FM_BEARINGS_SECONDMATE_STALE_SECONDS "$FM_BEARINGS_SECONDMATE_STALE_SECONDS"
validate_bound FM_BEARINGS_GATES "$FM_BEARINGS_GATES"
validate_bound FM_BEARINGS_REPORTS "$FM_BEARINGS_REPORTS"
validate_bound FM_BEARINGS_RECORDED_PRS "$FM_BEARINGS_RECORDED_PRS"
validate_bound FM_BEARINGS_UNHEALTHY "$FM_BEARINGS_UNHEALTHY"
validate_bound FM_BEARINGS_PR_REPOS "$FM_BEARINGS_PR_REPOS"
validate_bound FM_BEARINGS_PR_LIMIT "$FM_BEARINGS_PR_LIMIT"

usage() {
  cat <<'EOF'
usage: fm-bearings-snapshot.sh [--json] [--include-prs] [--fields <list>]
                               [--all-in-flight] [--all-decisions]
                               [--all-secondmates] [--all-landed]
                               [--all-reports] [--all-queued]
                               [--all-recorded-prs] [--all-unhealthy]
                               [--all-pr-repos]

Compact bearings projection over fm-fleet-snapshot.sh. TOON by default.
Default collection performs bounded concurrent remote-ledger reads for registered
remote homes under one shared snapshot budget and may refresh the parent-side cache.
--include-prs additionally performs live GitHub discovery and checks.

Default fields: schema, home, generated, prs,
  claude_accounts{label,dir,status,reason,five_hour_percent_remaining,
  five_hour_resets_at,seven_day_percent_remaining,seven_day_resets_at,read_at},
  in_flight{id,kind,state,repo,name,doing,lane},
  secondmates{id,state,doing,provenance,freshness,stale,invalid_ids,age_seconds,contradiction,reason},
  secondmate_reconcile{id,spawn_gen,host,kind,ids},
  decisions_open{id,key,verb,summary,question,owner,declared_priority,since,created_at},
  landed{id,what,artifact,owner},
  gates{id,title,blocked_by,reason,owner,deferred_since,filed}, reports{id,path}, recorded_prs{id,url},
  unhealthy_endpoints{...} (only when non-empty),
  storage_alert{line,percent,as_of,checked_at}
  (only when the local artifact-storage warning record reports one), omitted{surface,reveal}.
Default gates are selected newest filed first before their bound; undated gates
  retain input order after dated gates.
Decision presentation uses question, the full title and hold reason; summary
  remains a bounded overview and must not substitute for the question/options.
landed merges this home's Done with registered secondmate homes' Done, bounded by
  a per-home cap (FM_BEARINGS_LANDED_PER_HOME) and an overall cap (FM_BEARINGS_LANDED),
  with omitted[] disclosure. Default selection is balanced across deterministic home
  order while preserving each home's internal newest-first order; sparse homes do
  not waste capacity. --all-landed reveals the full global newest-first set.
For every registered secondmate, readable structured facts from its own home are
  authoritative, including independently trustworthy surfaces from a partial summary.
  Parent events and bounded terminal reads are labeled fallback or contradiction
  evidence and never become current work. The provenance and freshness fields
  distinguish live and cached ledgers; a home without either is explicitly unreadable.
A local ledger past FM_BEARINGS_SECONDMATE_STALE_SECONDS (default 900) is labeled
  with its age ("ledger 57m old") instead of "fresh", and one action-free
  (secondmate-stale) warning names it; unknown/invalid child ids are named in full.
Opt-in surfaces: --fields bodies|paths|actions|endpoints, --all-in-flight,
  --all-decisions (all open decisions and captain holds in the bounded snapshot),
  --all-secondmates, --all-landed, --all-reports, --all-queued, --all-recorded-prs,
  --all-unhealthy, --all-pr-repos, --include-prs (adds candidate_prs).
Raise FM_BEARINGS_PR_LIMIT to expand per-repository open-PR results.
storage_alert is a bounded local read of this home's state/.actions-storage-check
  record, written by bin/fm-actions-storage-check.sh; bearings makes no network
  call for it and shows nothing while that record reports no warning.
claude_accounts reads up to four accounts (FM_BEARINGS_CLAUDE_ACCOUNTS_MAX; the rest are unknown rows) listed in config/claude-accounts
  (one `ordinary` or absolute path per line, its documented format, plus `label:dir`
  lines where dir `ordinary` or $HOME/.claude is the ordinary login; a plain line's
  label is `ordinary` or its basename;
  an absent file falls back to the current CLAUDE_CONFIG_DIR; an unparseable line
  becomes an unknown row naming the file and line) in parallel under one shared FM_BEARINGS_CLAUDE_TIMEOUT budget (default 20s).
  A slow, failed, or unauthenticated read is an unknown row with its reason,
  never a snapshot error.
EOF
}

FORMAT=toon
INCLUDE_PRS=0
ALL_REPORTS=0
ALL_QUEUED=0
ALL_IN_FLIGHT=0
ALL_DECISIONS=0
ALL_SECONDMATES=0
ALL_LANDED=0
ALL_RECORDED_PRS=0
ALL_UNHEALTHY=0
ALL_PR_REPOS=0
FIELDS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --json) FORMAT=json ;;
    --include-prs) INCLUDE_PRS=1 ;;
    --all-reports) ALL_REPORTS=1 ;;
    --all-queued) ALL_QUEUED=1 ;;
    --all-in-flight) ALL_IN_FLIGHT=1 ;;
    --all-decisions) ALL_DECISIONS=1 ;;
    --all-secondmates) ALL_SECONDMATES=1 ;;
    --all-landed) ALL_LANDED=1 ;;
    --all-recorded-prs) ALL_RECORDED_PRS=1 ;;
    --all-unhealthy) ALL_UNHEALTHY=1 ;;
    --all-pr-repos) ALL_PR_REPOS=1 ;;
    --fields) shift; FIELDS=${1:-} ;;
    --fields=*) FIELDS=${1#--fields=} ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

command -v jq >/dev/null 2>&1 || { echo "fm-bearings-snapshot: jq not found" >&2; exit 1; }

# The shared read-only away-return owner is consulted, not obeyed. An active
# away window still refuses here: the correct answer to a bearings request then
# is to run the return first. Return CATCH-UP is different - the captain is
# back and asking for the picture, so the catch-up posture is reported as
# content (a Charted Next gate row) and collection continues. bin/fm-afk-return.sh
# owns both the gate format and the branch distinction; bearings reproduces
# neither. Acting on the fleet still waits for its `check`.
RETURN_CATCHUP=null
GUARD_RC=0
GUARD_ERR=$("$SCRIPT_DIR/fm-afk-return.sh" guard 2>&1 >/dev/null) || GUARD_RC=$?
if [ "$GUARD_RC" -ne 0 ] && [ "$GUARD_RC" -ne 4 ]; then
  [ -z "$GUARD_ERR" ] || printf '%s\n' "$GUARD_ERR" >&2
  exit "$GUARD_RC"
fi
if [ "$GUARD_RC" -eq 4 ]; then
  CATCHUP_LINE=$("$SCRIPT_DIR/fm-afk-return.sh" catchup-summary) || CATCHUP_LINE=""
  CATCHUP_BLOCKERS=${CATCHUP_LINE%%$'\t'*}
  case "$CATCHUP_BLOCKERS" in ''|*[!0-9]*) CATCHUP_BLOCKERS=0 ;; esac
  CATCHUP_REASON=""
  case "$CATCHUP_LINE" in *"$(printf '\t')"*) CATCHUP_REASON=${CATCHUP_LINE#*$'\t'} ;; esac
  RETURN_CATCHUP=$(jq -n --argjson blockers "$CATCHUP_BLOCKERS" --arg reason "$CATCHUP_REASON" \
    '{pending:true,blockers:$blockers,reason:$reason}')
fi

NOW=${FM_BEARINGS_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
if [ "$ALL_LANDED" = 1 ] || [ "$ALL_SECONDMATES" = 1 ]; then
  if [ "$ALL_LANDED" = 1 ]; then
    SNAP=$(FM_SNAPSHOT_NOW="$NOW" FM_SNAPSHOT_SECONDMATES=0 FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME=0 "$FLEET" --json) || exit $?
  else
    SNAP=$(FM_SNAPSHOT_NOW="$NOW" FM_SNAPSHOT_SECONDMATES=0 "$FLEET" --json) || exit $?
  fi
else
  SNAP=$(FM_SNAPSHOT_NOW="$NOW" "$FLEET" --json) || exit $?
fi
HOME_LABEL=$(printf '%s' "$SNAP" | jq -er '.fm_home | strings | split("/") | (.[-2:] | join("/"))') \
  || { echo "fm-bearings-snapshot: invalid canonical snapshot" >&2; exit 1; }

# --- cached upstream-position read (local file, no network) -----------------
UPSTREAM_JSON=null
UPSTREAM_REPORT="$(printf '%s' "$SNAP" | jq -r '.fm_home')/state/.upstream-behind-check.report"
if [ -f "$UPSTREAM_REPORT" ]; then
  ustatus='' ubehind='' uahead='' unewest='' ureason='' uchecked=''
  uarea_skills='' uarea_bin='' uarea_docs='' uarea_tests='' uarea_other=''
  uskills_total='' uskills_shown='' udetail_hint=''
  ustale_behind='' ustale_ahead='' ustale_newest='' ustale_checked=''
  UPSTREAM_SKILLS_JSON='[]'
  skill_names=()
  while IFS= read -r kv || [ -n "$kv" ]; do
    case "$kv" in
      status=*) ustatus=${kv#status=} ;;
      behind=*) ubehind=${kv#behind=} ;;
      ahead=*) uahead=${kv#ahead=} ;;
      newest_upstream_date=*) unewest=${kv#newest_upstream_date=} ;;
      reason=*) ureason=${kv#reason=} ;;
      checked_at=*) uchecked=${kv#checked_at=} ;;
      area_count_agents_skills=*) uarea_skills=${kv#area_count_agents_skills=} ;;
      area_count_bin=*) uarea_bin=${kv#area_count_bin=} ;;
      area_count_docs=*) uarea_docs=${kv#area_count_docs=} ;;
      area_count_tests=*) uarea_tests=${kv#area_count_tests=} ;;
      area_count_other=*) uarea_other=${kv#area_count_other=} ;;
      skills_total=*) uskills_total=${kv#skills_total=} ;;
      skills_shown=*) uskills_shown=${kv#skills_shown=} ;;
      detail_hint=*) udetail_hint=${kv#detail_hint=} ;;
      stale_behind=*) ustale_behind=${kv#stale_behind=} ;;
      stale_ahead=*) ustale_ahead=${kv#stale_ahead=} ;;
      stale_newest_upstream_date=*) ustale_newest=${kv#stale_newest_upstream_date=} ;;
      stale_checked_at=*) ustale_checked=${kv#stale_checked_at=} ;;
      skill=*) skill_names+=("${kv#skill=}") ;;
    esac
  done < "$UPSTREAM_REPORT"
  if [ ${#skill_names[@]} -gt 0 ]; then
    UPSTREAM_SKILLS_JSON=$(printf '%s\n' "${skill_names[@]}" | jq -R . | jq -s .)
  fi
  if [ -n "$ustatus" ]; then
    UPSTREAM_JSON=$(jq -n \
      --arg status "$ustatus" --arg behind "$ubehind" --arg ahead "$uahead" \
      --arg newest "$unewest" --arg reason "$ureason" --arg checked_at "$uchecked" \
      --arg a_skills "$uarea_skills" --arg a_bin "$uarea_bin" --arg a_docs "$uarea_docs" \
      --arg a_tests "$uarea_tests" --arg a_other "$uarea_other" \
      --arg skills_total "$uskills_total" --arg skills_shown "$uskills_shown" \
      --arg detail_hint "$udetail_hint" \
      --arg s_behind "$ustale_behind" --arg s_ahead "$ustale_ahead" \
      --arg s_newest "$ustale_newest" --arg s_checked "$ustale_checked" \
      --arg skills "$UPSTREAM_SKILLS_JSON" '
      ({status:$status}
       + (if $behind != "" then {behind:($behind|tonumber)} else {} end)
       + (if $ahead != "" then {ahead:($ahead|tonumber)} else {} end)
       + (if $newest != "" then {newest_upstream_date:$newest} else {} end)
       + (if $reason != "" then {reason:$reason} else {} end)
       + (if $checked_at != "" then {checked_at:($checked_at|tonumber)} else {} end)
       + (if $skills_total != "" then {skills_total:($skills_total|tonumber)} else {} end)
       + (if $skills_shown != "" then {skills_shown:($skills_shown|tonumber)} else {} end)
       + (if $detail_hint != "" then {detail_hint:$detail_hint} else {} end)
       + (if ($skills|fromjson|length) > 0 then {skills:($skills|fromjson)} else {} end)
       + (if $s_behind != "" then {stale_behind:($s_behind|tonumber)} else {} end)
       + (if $s_ahead != "" then {stale_ahead:($s_ahead|tonumber)} else {} end)
       + (if $s_newest != "" then {stale_newest_upstream_date:$s_newest} else {} end)
       + (if $s_checked != "" then {stale_checked_at:($s_checked|tonumber)} else {} end)
      ) as $base
      | ([{k:"agents_skills",v:$a_skills},{k:"bin",v:$a_bin},{k:"docs",v:$a_docs},
          {k:"tests",v:$a_tests},{k:"other",v:$a_other}]
         | map(select(.v != "")) | map({(.k):(.v|tonumber)}) | add) as $areas
      | $base + (if $areas != null then {areas:$areas} else {} end)' 2>/dev/null) || UPSTREAM_JSON=null
    [ -n "$UPSTREAM_JSON" ] || UPSTREAM_JSON=null
  fi
fi

# --- cached artifact-storage warning (local file, no network) ----------------
# bin/fm-actions-storage-check.sh owns the daily probe, its report record, and
# the wording; bearings only reads that record so a storage warning shows up
# without a second network call. A record with no reported finding (under the
# threshold) surfaces nothing.
STORAGE_LINE='' STORAGE_PERCENT='' STORAGE_AS_OF='' STORAGE_CHECKED=''
STORAGE_REPORT="$(printf '%s' "$SNAP" | jq -r '.fm_home')/state/.actions-storage-check"
if [ -f "$STORAGE_REPORT" ] && [ ! -L "$STORAGE_REPORT" ]; then
  storage_field() {  # <key>
    awk -F '\t' -v k="$1" '$1 == k { print substr($0, index($0, "\t") + 1); exit }' "$STORAGE_REPORT" 2>/dev/null
  }
  STORAGE_LINE=$(storage_field reported)
  STORAGE_PERCENT=$(storage_field percent)
  STORAGE_AS_OF=$(storage_field as_of)
  STORAGE_CHECKED=$(storage_field last_eval)
  [ -z "$STORAGE_LINE" ] || STORAGE_LINE=${STORAGE_LINE:0:400}
fi

# --- Claude account quota display (local quota-axi, shared budget) ----------
# quota-axi reads only the ambient CLAUDE_CONFIG_DIR, so a bearings digest built
# from one read is blind to the other Claude accounts the fleet spends. Read every
# account listed in config/claude-accounts (one `ordinary` or absolute path per
# line, the documented format, plus `label:dir` lines; an absent file
# falls back to the current CLAUDE_CONFIG_DIR) in parallel under one bounded
# budget, and project only the five-hour and weekly percent remaining with their
# reset times. A failed, slow, or unauthenticated read becomes an unknown row
# with its reason; it never fails the snapshot.
FM_BEARINGS_CLAUDE_TIMEOUT=${FM_BEARINGS_CLAUDE_TIMEOUT:-20}
case "$FM_BEARINGS_CLAUDE_TIMEOUT" in ''|*[!0-9]*|0) FM_BEARINGS_CLAUDE_TIMEOUT=20 ;; esac
FM_BEARINGS_CLAUDE_ACCOUNTS_MAX=${FM_BEARINGS_CLAUDE_ACCOUNTS_MAX:-4}
case "$FM_BEARINGS_CLAUDE_ACCOUNTS_MAX" in ''|*[!0-9]*|0) FM_BEARINGS_CLAUDE_ACCOUNTS_MAX=4 ;; esac

BEARINGS_HOME=$(printf '%s' "$SNAP" | jq -r '.fm_home // empty')
[ -n "$BEARINGS_HOME" ] || BEARINGS_HOME=${FM_HOME:-}

bearings_trim() {  # <value>
  local v=${1-}
  v=${v#"${v%%[![:space:]]*}"}
  v=${v%"${v##*[![:space:]]}"}
  printf '%s' "$v"
}
bearings_normalize_dir() {  # <value>
  local d=${1-}
  while [ "${#d}" -gt 1 ] && [ "${d%/}" != "$d" ]; do d=${d%/}; done
  printf '%s' "$d"
}
bearings_canonical_dir() {  # <value>
  local d
  d=$(bearings_trim "${1-}")
  case "$d" in
    ''|ordinary) d="$HOME/.claude" ;;
  esac
  case "$d" in
    '~') d="$HOME" ;;
    *) [ "${d#\~/}" = "$d" ] || d="$HOME/${d#\~/}" ;;
  esac
  case "$d" in
    /*) ;;
    *) d="$PWD/$d" ;;
  esac
  d=$(bearings_normalize_dir "$d")
  if [ -d "$d" ]; then
    d=$(CDPATH='' cd -- "$d" 2>/dev/null && pwd -P) || d=$(bearings_normalize_dir "$d")
  fi
  printf '%s' "$d"
}

# The ordinary login ($HOME/.claude, or a literal `ordinary`) is read ambiently;
# every other account is a pinned profile (bin/fm-quota-choose.sh convention).
ORDINARY_ACCOUNT_DIR=$(bearings_canonical_dir ordinary)
DEFAULT_ACCOUNT_DIR=$(bearings_canonical_dir "${CLAUDE_CONFIG_DIR:-}")
DEFAULT_ACCOUNT_AMBIENT=0
[ "$DEFAULT_ACCOUNT_DIR" = "$ORDINARY_ACCOUNT_DIR" ] && DEFAULT_ACCOUNT_AMBIENT=1

# shellcheck disable=SC2016  # jq program text, not shell expansion
BEARINGS_CLAUDE_ROW_JQ='
  def bearings_window($p; $id):
    if $p == null then null else ([$p.windows[]? | select(.id == $id)] | first) end;
  def bearings_claude_row($label; $dir; $status; $reason; $p; $read):
    {label:$label, dir:$dir, status:$status, reason:$reason,
     five_hour_percent_remaining:((bearings_window($p; "five_hour")).percentRemaining // null),
     five_hour_resets_at:((bearings_window($p; "five_hour")).resetsAt // null),
     seven_day_percent_remaining:((bearings_window($p; "seven_day")).percentRemaining // null),
     seven_day_resets_at:((bearings_window($p; "seven_day")).resetsAt // null),
     read_at:$read};
  def bearings_unknown_claude_row($label; $dir; $reason):
    bearings_claude_row($label; $dir; "unknown"; $reason; null; null);
'

bearings_quota_unknown_row() {  # <label> <dir> <reason>
  jq -cn --arg label "$1" --arg dir "$2" --arg reason "$3" \
    "$BEARINGS_CLAUDE_ROW_JQ"' bearings_unknown_claude_row($label; $dir; $reason)'
}

bearings_quota_account_row() {  # <label> <dir> <timeout> <ambient>
  local label=$1 dir=$2 timeout=$3 ambient=$4 out rc
  if ! command -v quota-axi >/dev/null 2>&1; then
    bearings_quota_unknown_row "$label" "$dir" "quota-axi not found"
    return 0
  fi
  if [ "$ambient" -eq 1 ]; then
    out=$(fm_run_timed "$timeout" \
      env -u CLAUDE_CONFIG_DIR quota-axi --provider claude --json 2>/dev/null </dev/null)
  else
    out=$(fm_run_timed "$timeout" \
      env CLAUDE_CONFIG_DIR="$dir" quota-axi --provider claude --profile-only --json 2>/dev/null </dev/null)
  fi
  rc=$?
  if fm_timed_out "$rc"; then
    bearings_quota_unknown_row "$label" "$dir" "quota-axi timed out after ${timeout}s"
    return 0
  fi
  if [ -z "$out" ]; then
    if [ "$rc" -ne 0 ]; then
      bearings_quota_unknown_row "$label" "$dir" "quota-axi exited $rc"
    else
      bearings_quota_unknown_row "$label" "$dir" "quota-axi returned no output"
    fi
    return 0
  fi
  if ! printf '%s' "$out" | fm_quota_json_valid; then
    if [ "$rc" -ne 0 ]; then
      bearings_quota_unknown_row "$label" "$dir" "quota-axi exited $rc"
    else
      bearings_quota_unknown_row "$label" "$dir" "quota-axi returned invalid JSON"
    fi
    return 0
  fi
  printf '%s' "$out" | jq -c --arg label "$label" --arg dir "$dir" \
    "$FM_QUOTA_ROW_JQ$BEARINGS_CLAUDE_ROW_JQ"'
      (.generatedAt // null) as $read
      | quota_row(.; "claude"; "") as $p
      | if $p == null then
          bearings_unknown_claude_row($label; $dir; "quota-axi reported no claude provider")
        else
          ($p.state.status // "") as $state
          | (if ($state == "fresh" or $state == "ok") then "ok" else "unknown" end) as $status
          | bearings_claude_row($label; $dir; $status;
              (if $status == "unknown" then
                 (($p.state.error // "") as $e
                  | if $e != "" then $e
                    elif $state != "" then $state
                    else "quota unavailable" end)
               else null end);
              $p; ($p.state.refreshedAt // $read))
        end
    ' 2>/dev/null || bearings_quota_unknown_row "$label" "$dir" "quota-axi returned invalid JSON"
}

BEARINGS_ACCOUNTS_FILE="$BEARINGS_HOME/config/claude-accounts"
ACCOUNT_LABELS=()
ACCOUNT_DIRS=()
ACCOUNT_AMBIENT=()
ACCOUNT_SEEN=$'\n'
ACCOUNTS_PROBLEM=''
ACCOUNT_BAD_ROWS='[]'
bearings_bad_account_line() {  # <line-number> <reason>
  local r
  r=$(bearings_quota_unknown_row "config/claude-accounts:$1" "-" "$2")
  ACCOUNT_BAD_ROWS=$(jq -cn --argjson a "$ACCOUNT_BAD_ROWS" --argjson r "$r" '$a + [$r]')
}
if [ -n "$BEARINGS_ACCOUNTS_FILE" ] && [ -e "$BEARINGS_ACCOUNTS_FILE" ]; then
  if [ ! -f "$BEARINGS_ACCOUNTS_FILE" ] || [ ! -r "$BEARINGS_ACCOUNTS_FILE" ]; then
    ACCOUNTS_PROBLEM="config/claude-accounts is not readable"
  else
    alineno=0
    while IFS= read -r aline || [ -n "$aline" ]; do
      alineno=$((alineno + 1))
      aline=${aline%$'\r'}
      aline=$(bearings_trim "$aline")
      [ -n "$aline" ] || continue
      case "$aline" in
        ordinary|/*)
          adir=$aline
          if [ "$aline" = ordinary ]; then
            alabel=ordinary
          else
            alabel=$(basename -- "$aline")
          fi
          ;;
        *:*) alabel=$(bearings_trim "${aline%%:*}"); adir=$(bearings_trim "${aline#*:}") ;;
        *) bearings_bad_account_line "$alineno" "line is not 'ordinary', an absolute path, or label:dir, so this account was not read"; continue ;;
      esac
      if [ -z "$adir" ]; then
        bearings_bad_account_line "$alineno" "line has an empty dir, so this account was not read"
        continue
      fi
      [ -n "$alabel" ] || alabel=$adir
      adir=$(bearings_canonical_dir "$adir")
      acct_ambient=0
      [ "$adir" = "$ORDINARY_ACCOUNT_DIR" ] && acct_ambient=1
      case "$ACCOUNT_SEEN" in *$'\n'"$adir"$'\n'*) continue ;; esac
      ACCOUNT_SEEN="$ACCOUNT_SEEN$adir"$'\n'
      ACCOUNT_LABELS+=("$alabel")
      ACCOUNT_DIRS+=("$adir")
      ACCOUNT_AMBIENT+=("$acct_ambient")
    done < "$BEARINGS_ACCOUNTS_FILE"
    if [ ${#ACCOUNT_DIRS[@]} -eq 0 ] && [ "$ACCOUNT_BAD_ROWS" = '[]' ]; then
      ACCOUNTS_PROBLEM="config/claude-accounts has no usable account lines"
    fi
  fi
fi
if [ -z "$ACCOUNTS_PROBLEM" ] && [ ${#ACCOUNT_DIRS[@]} -eq 0 ] && [ "$ACCOUNT_BAD_ROWS" = '[]' ]; then
  ACCOUNT_LABELS=("default")
  ACCOUNT_DIRS=("$DEFAULT_ACCOUNT_DIR")
  ACCOUNT_AMBIENT=("$DEFAULT_ACCOUNT_AMBIENT")
fi

CLAUDE_ACCOUNTS_JSON='[]'
if [ -n "$ACCOUNTS_PROBLEM" ]; then
  acct_row=$(bearings_quota_unknown_row "config/claude-accounts" "-" "$ACCOUNTS_PROBLEM")
  CLAUDE_ACCOUNTS_JSON=$(jq -cn --argjson r "$acct_row" '[$r]')
elif [ ${#ACCOUNT_DIRS[@]} -gt 0 ] || [ "$ACCOUNT_BAD_ROWS" != '[]' ]; then
  ACCOUNT_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-bearings-claude.XXXXXX") \
    || ACCOUNT_TMP="${TMPDIR:-/tmp}/fm-bearings-claude.$$"
  mkdir -p "$ACCOUNT_TMP" 2>/dev/null || true
  ACCOUNT_PIDS=()
  ACCOUNT_STARTED=$SECONDS
  for ((acct_i = 0; acct_i < ${#ACCOUNT_DIRS[@]}; acct_i++)); do
    acct_label=${ACCOUNT_LABELS[$acct_i]}
    acct_dir=${ACCOUNT_DIRS[$acct_i]}
    acct_ambient=${ACCOUNT_AMBIENT[$acct_i]}
    remaining=$((FM_BEARINGS_CLAUDE_TIMEOUT - (SECONDS - ACCOUNT_STARTED)))
    if [ "$acct_i" -ge "$FM_BEARINGS_CLAUDE_ACCOUNTS_MAX" ]; then
      bearings_quota_unknown_row "$acct_label" "$acct_dir" \
        "quota-axi not read: at most $FM_BEARINGS_CLAUDE_ACCOUNTS_MAX accounts are measured (raise FM_BEARINGS_CLAUDE_ACCOUNTS_MAX)" \
        > "$ACCOUNT_TMP/$acct_i.json" &
    elif [ "$remaining" -le 0 ]; then
      bearings_quota_unknown_row "$acct_label" "$acct_dir" \
        "quota-axi timed out after ${FM_BEARINGS_CLAUDE_TIMEOUT}s" > "$ACCOUNT_TMP/$acct_i.json" &
    else
      bearings_quota_account_row "$acct_label" "$acct_dir" "$remaining" "$acct_ambient" \
        > "$ACCOUNT_TMP/$acct_i.json" &
    fi
    ACCOUNT_PIDS+=("$!")
  done
  for acct_pid in ${ACCOUNT_PIDS[@]+"${ACCOUNT_PIDS[@]}"}; do
    wait "$acct_pid" 2>/dev/null || true
  done
  for ((acct_i = 0; acct_i < ${#ACCOUNT_DIRS[@]}; acct_i++)); do
    acct_row=$(cat "$ACCOUNT_TMP/$acct_i.json" 2>/dev/null) || acct_row=''
    [ -n "$acct_row" ] || acct_row=$(bearings_quota_unknown_row \
      "${ACCOUNT_LABELS[$acct_i]}" "${ACCOUNT_DIRS[$acct_i]}" "quota-axi read failed")
    CLAUDE_ACCOUNTS_JSON=$(jq -cn --argjson a "$CLAUDE_ACCOUNTS_JSON" --argjson r "$acct_row" '$a + [$r]')
  done
  rm -rf "$ACCOUNT_TMP"
  CLAUDE_ACCOUNTS_JSON=$(jq -cn --argjson a "$CLAUDE_ACCOUNTS_JSON" --argjson b "$ACCOUNT_BAD_ROWS" '$a + $b')
fi

# --- optional live GitHub PR enrichment -------------------------------------
PR_STATUS='not_requested (run: /bearings include PRs)'
CANDIDATE_PRS='[]'
PR_REPOS_TOTAL=0
PR_REPOS_SHOWN=0
PR_ROWS_CAPPED=0
PR_ROWS_MIN_TOTAL=0

# Parse owner/repo from an https or ssh GitHub remote/PR URL; empty if not GitHub.
repo_slug() {  # <url>
  printf '%s' "$1" | sed -n 's#.*github\.com[:/]\([^/]*/[^/]*\)#\1#p' | sed 's#\.git$##; s#/pull/.*$##; s#/$##'
}

# Bounded gh call; prints stdout, non-zero on timeout/failure. gh only.
# bin/fm-timeout-lib.sh owns the bound itself.
gh_bounded() {  # <args...>
  fm_run_timed "$FM_BEARINGS_PR_TIMEOUT" \
    env GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1 gh "$@"
}

if [ "$INCLUDE_PRS" = 1 ]; then
  if ! command -v gh >/dev/null 2>&1; then
    PR_STATUS='unavailable (gh not found)'
  else
    # Candidate repos: recorded pr= URLs plus live worktree origins. Deduped.
    repos=""
    while IFS= read -r u; do
      [ -n "$u" ] || continue
      s=$(repo_slug "$u"); [ -n "$s" ] || continue
      case " $repos " in *" $s "*) : ;; *) repos="$repos $s" ;; esac
    done <<EOF
$(printf '%s' "$SNAP" | jq -r '.tasks[].pr.url // empty')
EOF
    while IFS= read -r wt; do
      [ -n "$wt" ] || continue
      [ -d "$wt" ] || continue
      u=$(git -C "$wt" remote get-url origin 2>/dev/null) || continue
      s=$(repo_slug "$u"); [ -n "$s" ] || continue
      case " $repos " in *" $s "*) : ;; *) repos="$repos $s" ;; esac
    done <<EOF
$(printf '%s' "$SNAP" | jq -r '.tasks[] | select(.kind != "secondmate") | .paths.worktree.path // empty')
EOF

    for repo in $repos; do PR_REPOS_TOTAL=$((PR_REPOS_TOTAL + 1)); done
    nrepos=0; npr=0; nwarn=0; ncapped=0; rows='[]'
    pr_fetch_limit=$((FM_BEARINGS_PR_LIMIT + 1))
    # The task side of the mapping rides a temp file, not an argv element: a
    # fleet snapshot exceeds the ~128KB per-argument exec cap on large fleets,
    # and an E2BIG there would drop the repo's PR rows into the warning count.
    tasks_file=$(mktemp "${TMPDIR:-/tmp}/fm-bearings-tasks.XXXXXX") \
      || { echo "fm-bearings-snapshot: cannot create a temporary tasks file" >&2; exit 1; }
    printf '%s' "$SNAP" | jq '.tasks // []' > "$tasks_file"
    for repo in $repos; do
      if [ "$ALL_PR_REPOS" != 1 ] && [ "$nrepos" -ge "$FM_BEARINGS_PR_REPOS" ]; then break; fi
      nrepos=$((nrepos + 1))
      out=$(gh_bounded pr list --repo "$repo" --state open --limit "$pr_fetch_limit" \
        --json number,title,url,headRefName,reviewDecision,mergeable,statusCheckRollup 2>/dev/null) \
        || { nwarn=$((nwarn + 1)); continue; }
      [ -n "$out" ] || out='[]'
      repo_result=$(printf '%s' "$out" | jq --arg repo "$repo" --argjson limit "$FM_BEARINGS_PR_LIMIT" --slurpfile tasks "$tasks_file" '
        ($tasks[0] // []) as $all_tasks
        | def task_for_branch($ref):
            ( [ $all_tasks[] | select((.branch // ("fm/" + .id)) == $ref) | .id ] | .[0] )
            // (if ($ref | startswith("fm/")) then ($ref | ltrimstr("fm/")) else "-" end);
        [ .[] | {
          num:(.number|tostring),
          repo:$repo,
          task:task_for_branch(.headRefName // ""),
          url:(.url // "-"),
          review:(.reviewDecision // "none"),
          mergeable:(.mergeable // "UNKNOWN"),
          checks:(
            (.statusCheckRollup // []) as $c
            | if ($c|length) == 0 then "none"
              elif any($c[]; (.conclusion // .state // "") as $s | ($s=="FAILURE" or $s=="ERROR" or $s=="TIMED_OUT" or $s=="CANCELLED" or $s=="ACTION_REQUIRED")) then "failing"
              elif any($c[]; ((.status // "") != "COMPLETED") and ((.state // "") != "SUCCESS")) then "pending"
              else "passing" end)
        } ] as $rows | {returned:($rows | length), rows:$rows[:$limit]}') || { nwarn=$((nwarn + 1)); continue; }
      returned=$(printf '%s' "$repo_result" | jq '.returned')
      repo_rows=$(printf '%s' "$repo_result" | jq '.rows')
      cnt=$(printf '%s' "$repo_rows" | jq 'length')
      [ "$returned" -gt "$FM_BEARINGS_PR_LIMIT" ] && ncapped=$((ncapped + 1))
      npr=$((npr + cnt))
      rows=$(jq -n --argjson a "$rows" --argjson b "$repo_rows" '$a + $b')
    done
    rm -f "$tasks_file"
    PR_REPOS_SHOWN=$nrepos
    PR_ROWS_CAPPED=$ncapped
    PR_ROWS_MIN_TOTAL=$((npr + ncapped))
    CANDIDATE_PRS=$rows
    warnnote=""
    [ "$nwarn" -gt 0 ] && warnnote="; ${nwarn} repo(s) unavailable"
    cappednote=""
    [ "$ncapped" -gt 0 ] && cappednote="; ${npr} shown, at least ${PR_ROWS_MIN_TOTAL} open; capped in ${ncapped} repo(s)"
    if [ "$ncapped" -gt 0 ]; then
      PR_STATUS="checked (${nrepos} repos${cappednote}${warnnote})"
    else
      PR_STATUS="checked (${nrepos} repos, ${npr} open${warnnote})"
    fi
  fi
fi

# --- projection: canonical snapshot -> fm-bearings.v1 model (JSON) ----------
BEARINGS_TODAY=${NOW%%T*}
case "$BEARINGS_TODAY" in
  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
  *) BEARINGS_TODAY=$(date -u +%Y-%m-%d) ;;
esac
MODEL=$(printf '%s' "$SNAP" | jq \
  --arg home "$HOME_LABEL" \
  --arg now "$NOW" \
  --arg today "$BEARINGS_TODAY" \
  --arg prs "$PR_STATUS" \
  --arg upstream "$UPSTREAM_JSON" \
  --arg storage_line "$STORAGE_LINE" \
  --arg storage_percent "$STORAGE_PERCENT" \
  --arg storage_as_of "$STORAGE_AS_OF" \
  --arg storage_checked "$STORAGE_CHECKED" \
  --arg fields "$FIELDS" \
  --argjson landed_n "$FM_BEARINGS_LANDED" \
  --argjson landed_per_home_n "$FM_BEARINGS_LANDED_PER_HOME" \
  --argjson in_flight_n "$FM_BEARINGS_IN_FLIGHT" \
  --argjson decisions_n "$FM_BEARINGS_DECISIONS" \
  --argjson secondmates_n "$FM_BEARINGS_SECONDMATES" \
  --argjson secondmate_stale_s "$FM_BEARINGS_SECONDMATE_STALE_SECONDS" \
  --argjson gates_n "$FM_BEARINGS_GATES" \
  --argjson reports_n "$FM_BEARINGS_REPORTS" \
  --argjson recorded_prs_n "$FM_BEARINGS_RECORDED_PRS" \
  --argjson unhealthy_n "$FM_BEARINGS_UNHEALTHY" \
  --argjson include_prs "$INCLUDE_PRS" \
  --argjson all_in_flight "$ALL_IN_FLIGHT" \
  --argjson all_decisions "$ALL_DECISIONS" \
  --argjson all_secondmates "$ALL_SECONDMATES" \
  --argjson all_landed "$ALL_LANDED" \
  --argjson all_reports "$ALL_REPORTS" \
  --argjson all_queued "$ALL_QUEUED" \
  --argjson all_recorded_prs "$ALL_RECORDED_PRS" \
  --argjson all_unhealthy "$ALL_UNHEALTHY" \
  --argjson pr_repos_total "$PR_REPOS_TOTAL" \
  --argjson pr_repos_shown "$PR_REPOS_SHOWN" \
  --argjson pr_rows_capped "$PR_ROWS_CAPPED" \
  --argjson pr_rows_min_total "$PR_ROWS_MIN_TOTAL" \
  --argjson return_catchup "$RETURN_CATCHUP" \
  --argjson claude_accounts "$CLAUDE_ACCOUNTS_JSON" \
  --argjson candidate_prs "$CANDIDATE_PRS" "$FM_LANDED_JQ_DEFS"'
  def trunc($n): if . == null then null else
    (tostring | gsub("\\s+"; " ") | if (length > $n) then (.[:$n] + "…") else . end) end;
  def fit($n):
    tostring | gsub("\\s+"; " ")
    | if $n <= 0 then ""
      elif length > $n then (if $n == 1 then "…" else (.[:($n - 1)] + "…") end)
      else . end;
  def short_age($s):
    if $s == null then "unknown"
    elif $s < 60 then (($s | floor) | tostring) + "s"
    elif $s < 3600 then (((($s / 60) + 0.5) | floor) | tostring) + "m"
    elif $s < 86400 then (((($s / 3600) + 0.5) | floor) | tostring) + "h"
    else (((($s / 86400) + 0.5) | floor) | tostring) + "d" end;
  def short_model($harness; $model):
    ($model | tostring | split("/") | last) as $base
    | if $harness == "claude" and ($base | startswith("claude-"))
      then ($base | ltrimstr("claude-"))
      else $base end;
  def lane_of($harness; $model):
    (if ($harness | type) == "string" then $harness else "" end) as $h
    | (if ($model | type) == "string" then $model else "" end) as $m
    | if $m == "" or $m == "default" then (if $h == "" then null else $h end)
      elif ($m | startswith("pc02-llamaswap/")) then "pc02"
      else short_model($h; $m) as $short
        | if ($m | startswith("opencode-go/")) then ("opencode-go/" + $short)
          elif $h != "" then ($h + "/" + $short)
          else $short end
      end;
  def stale_ledger($bound):
    .freshness.status == "fresh"
    and (.freshness.age_seconds != null)
    and (.freshness.age_seconds > $bound);
  def name_ids($reason; $ids):
    ($ids | map(select(type == "string" and . != ""))) as $clean
    | ($reason | [splits("[\\s,;:()\\[\\]]+")]) as $tokens
    | reduce ($clean | unique)[] as $id ($reason;
        if ($tokens | index($id)) != null then .
        else (if . == "" then $id
              else (. + (if (. | test("[,:;] *$")) then " " else ", " end)) + $id end)
        end);
  def live_captain_call: .hold_bucket == "live";
  def projected_deferred_hold:
    .hold_bucket != null and .hold_bucket != "live";
  def bounded_blocker_note($n):
    ((.unresolved_blocker_ids // []) | map(tostring)) as $ids
    | reduce range(0; $ids | length) as $i
        ({shown:[]};
         ($ids[0:($i + 1)]) as $candidate
         | (($ids | length) - ($i + 1)) as $remaining
         | ("blocked-by " + ($candidate | join(","))
            + (if $remaining > 0 then " +\($remaining) more" else "" end)) as $rendered
         | if ($rendered | length) <= $n then .shown = $candidate else . end)
    | .shown as $shown
    | (($ids | length) - ($shown | length)) as $remaining
    | if ($shown | length) == 0 then "blocked-by +\($remaining) more"
      else ("blocked-by " + ($shown | join(","))
            + (if $remaining > 0 then " +\($remaining) more" else "" end))
      end;
  def hold_note:
    if .hold_bucket == "blocked" then bounded_blocker_note(70)
    elif .hold_bucket == "dated" then ("until " + (.hold_until // "-"))
    elif .hold_bucket == "aged" and .hold_age_days != null then
      ("held " + (.hold_age_days | tostring) + "d")
    else null end;
  def hold_gate_reason:
    (.hold_reason // .blocked_reason // "-") as $base
    | (hold_note) as $note
    | if $note == null then $base else ($note + ": " + $base) end;
  def hold_summary($title; $base):
    (hold_note) as $note
    | if $note == null then (($title + ": " + $base) | trunc(90))
      else ($note | length) as $note_n
      | (86 - $note_n) as $context_n
      | if $context_n < 2 then ($note | fit(90))
        else ([46, ($context_n / 2 | floor)] | min) as $title_n
        | (($title | fit($title_n)) + ": " + $note + ": "
           + ($base | fit($context_n - $title_n)))
        end
      end;
  def as_gate($owner):
    {id, title:(.title | trunc(60)),
     blocked_by:((.unresolved_blocker_ids // []) | if length > 0 then join(",") else "-" end | trunc(120)),
     reason:(hold_gate_reason | trunc(40)), owner:$owner,
     deferred_since:(.deferred_since // null),
     filed:((.since // null) | trunc(40))};
  def round_robin_landed($n):
    . as $groups
    | [range(0; (($groups | map(length) | max) // 0)) as $i
       | $groups[]
       | select(length > $i)
       | .[$i]][:$n];
  ($fields | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""))) as $fl
  | (($fl | index("bodies")) != null) as $f_bodies
  | (($fl | index("paths")) != null) as $f_paths
  | (($fl | index("actions")) != null) as $f_actions
  | (($fl | index("endpoints")) != null) as $f_endpoints
  | ([ .backlog.records[] | select(landed_record)
       | {id, title, kind, hold_kind, pr_url, report_path, local_note, completion,
          home:"(main)", home_id:"(main)"} ]) as $main_done
  | ((.secondmate_landed.records) // []) as $mate_done
  | ($main_done + $mate_done) as $all_landed_rows
  | ([ $all_landed_rows | group_by(.home_id)[]
       | sort_by([(.completion.date // ""), .id]) | reverse
       | (if $all_landed == 1 then . else .[:$landed_per_home_n] end) ]) as $per_home_groups
  | ($per_home_groups | add // []) as $per_home_capped
  | ([ $all_landed_rows | group_by(.home_id)[] | select(length > $landed_per_home_n) ] | length) as $home_cap_dropped
  | ($per_home_capped | sort_by([(.completion.date // ""), .id]) | reverse) as $landed_sorted
  | (if $all_landed == 1 then $landed_sorted else ($per_home_groups | round_robin_landed($landed_n)) end) as $done
  | ($done | map(.id)) as $done_ids
  | ([.tasks[] | select(.kind != "secondmate") | .id]) as $live_ids
  | ([.tasks[] | select(.kind != "secondmate" and .current_state.state == "working") | .id]) as $working_ids
  | ($live_ids + $done_ids) as $rel_ids
  | ([ .tasks[]
       | select(.endpoint.exists == false or .endpoint.agent_alive == "dead")
       | {id, backend, target:(.endpoint.target // "-"), exists:.endpoint.exists, agent:.endpoint.agent_alive} ]
     + [ (.secondmate_current.records // [])[] as $m | $m.endpoints[]?
         | select(.endpoint.exists == false or .endpoint.agent_alive == "dead")
         | {id:($m.id + "/" + .id),backend:"secondmate-home",target:(.endpoint.target // "-"),exists:.endpoint.exists,agent:.endpoint.agent_alive} ]) as $unhealthy_all
  | ([ (.secondmate_current.records // [])[]
       | ([.decisions_open[]? | select(.source == "backlog" and .verb == "captain-hold"
            and live_captain_call)]) as $captain_holds
       | ([.holds[]? | select(.source == "backlog")]) as $backlog_holds
       | . + {
           bearings_captain_holds:$captain_holds,
           bearings_holds:(if .current.state == "captain_decision" then $backlog_holds else .holds end),
           bearings_state:(
             if .current.state == "captain_decision" then
               if ($captain_holds | length) > 0 then "captain_decision"
               elif (.active_children | length) > 0 then "active_child_work"
               elif ($backlog_holds | length) > 0 then "externally_held"
               else "unknown" end
             else .current.state end)
         } ]) as $secondmate_views
  | ([ if .secondmate_current.registry.available == false then
         {id:"(registry)",state:"unknown",doing:(.secondmate_current.registry.reason // "Registered secondmate table unavailable"),
          provenance:(.secondmate_current.registry.provenance // "registered-table"),
          freshness:(.secondmate_current.registry.freshness.status // "unavailable"),
          age_seconds:null,contradiction:false,reason:(.secondmate_current.registry.reason // "Registered secondmate table unavailable")}
       else empty end ]
     + [ $secondmate_views[]
        | .bearings_state as $bstate
        | (((.invalidity.ids // []) + (.reconcile_inventory.ids // []))
            | map(select(type == "string")) | unique) as $unknown_ids
        | ((if $bstate == "active_child_work" then
              ([.active_children[] | .id + ": " + (.doing // .state)] | join("; "))
            elif $bstate == "captain_decision" then
              ([.bearings_captain_holds[] | .summary] | join("; "))
            elif $bstate == "externally_held" then
              ([.bearings_holds[] | .id + ": " + (.reason // "held")] | join("; "))
            elif $bstate == "no_active_work" then "No active child work"
            else name_ids((.current.reason // "Current home state unavailable"); $unknown_ids)
            end)
           | if $bstate == "unknown" then . else trunc(120) end) as $doing
        | (stale_ledger($secondmate_stale_s)) as $stale
        | {id,state:$bstate,
           doing:$doing,
           provenance:(if .provenance.summary_source == "remote-ledger-cache" then "structured-home-cache"
                       else .provenance.selected end),
           freshness:(if $stale then ("ledger " + short_age(.freshness.age_seconds) + " old")
                      else .freshness.status end),
           stale:$stale,
           invalid_ids:($unknown_ids | join(",")),
           age_seconds:.freshness.age_seconds,contradiction:(.contradiction // false),
           reason:(.current.reason // "-")} ]) as $secondmates_all
  | ([ $secondmates_all[] | select(.stale == true) ]) as $stale_secondmates
  | ([ .tasks[]
       | select(.kind != "secondmate")
       | select(.backlog.current_role != "program")
       | select(.backlog.current_role != "held" or .current_state.state == "working")
       | {id, kind,
        state: .current_state.state,
        repo:(.backlog.repo // .project // null),
        name:((.backlog.title // "") as $name
              | (if ($name | test("[^[:space:]]")) then $name else .id end) | trunc(70)),
        doing: ((.current_state.detail // "") as $d
                | (if $d != "" then $d else (.hints.last_event_text // "") end) | trunc(90)),
        lane: (lane_of(.harness; .model) | trunc(40))
      } ]
     + [ $secondmate_views[] as $m
         | $m.active_children[]?
         | {id:($m.id + "/" + .id),
            kind:(.kind // "secondmate"),
            state:(.state // "working"),
            repo:(.repo // null),
            name:((.name // "") as $name
                  | (if (($name | type) == "string" and ($name | test("[^[:space:]]")))
                     then $name else ($m.id + "/" + .id) end) | trunc(70)),
            doing:((.doing // .state) | trunc(90)),
            lane: (lane_of(.harness; .model) | trunc(40))} ]) as $in_flight_all
  | def is_declared_next_session_priority:
      (.priority // null) == "0"
      and ((.hold_reason // "") | test("^NEXT-SESSION PRIORITY:"));
    ([ .backlog.records[]
         | . as $record
         | select(.structured and .hold_bucket != null)
         | select(($all_decisions == 1) or live_captain_call)
         | {id,key:.id,verb:"captain-hold",
            summary:hold_summary(.title; .hold_reason),
            question:(.title + ": " + .hold_reason),owner:"(main)",
            declared_priority:is_declared_next_session_priority,
            since:((.held_since // .since) // null),
            created_at:((.hold_set // .held_since // .since) as $since | if $since then (try ($since | fromdateiso8601) catch (try ($since | strptime("%Y-%m-%d") | mktime) catch null)) else null end)} ]
     + [ (.secondmate_current.records // [])[] as $m
         | ([ $m.decisions_open[]?
              | select(.source == "backlog" and .verb == "captain-hold")
              | select(($all_decisions == 1) or live_captain_call)
              | {id:($m.id + "/" + .id),key,verb,
                 summary:hold_summary((.summary // .id);
                                      (.reason // "captain decision pending")),
                 question:(.question // ((.summary // .id) + ": " + (.reason // "captain decision pending"))),owner:$m.id,
                 declared_priority:(.declared_priority // false),
                 since:((.held_since // .since) // null),
                 created_at:((.hold_set // .held_since // .since) as $since | if $since then (try ($since | fromdateiso8601) catch (try ($since | strptime("%Y-%m-%d") | mktime) catch null)) else null end)} ]
            + [ $m.queued[]?
                | select($all_decisions == 1 and .hold_kind == "captain")
                | select(.id as $id
                         | [$m.decisions_open[]?
                            | select(.source == "backlog" and .verb == "captain-hold")
                            | .id]
                         | index($id) | not)
                | {id:($m.id + "/" + .id),key:.id,verb:"captain-hold",
                   summary:hold_summary((.title // .id);
                                        (.hold_reason // "captain decision pending")),
                   question:(.question // ((.title // .id) + ": " + (.hold_reason // "captain decision pending"))),owner:$m.id,
                   declared_priority:(.declared_priority // false),
                   since:((.held_since // .since) // null),
                   created_at:((.hold_set // .held_since // .since) as $since | if $since then (try ($since | fromdateiso8601) catch (try ($since | strptime("%Y-%m-%d") | mktime) catch null)) else null end)} ])[] ]
     | sort_by(if .declared_priority then 0 else 1 end)) as $decisions_all
  | ([ .backlog.records[]
         | . as $record
         | select(.structured and projected_deferred_hold) ]
     + [ (.secondmate_current.records // [])[] | .queued[]?
         | select(.hold_kind == "captain" and projected_deferred_hold) ]
     | length) as $decisions_marked_deferred
  | (if ($return_catchup.pending // false) then
       [{id:"(return-catchup)",
         title:((if ($return_catchup.blockers // 0) > 0 then
                   "\($return_catchup.blockers) blocker(s) to clear before ordinary work"
                 elif (($return_catchup.reason // "") != "") then
                   ("catch-up retained: " +
                    ($return_catchup.reason | sub("[,;] *catch-up stays gated$"; "")))
                 else "away-return catch-up is still open" end) | trunc(60)),
         blocked_by:"-",
         reason:"away-return catch-up",
         owner:"(main)",
         filed:null}]
     else [] end) as $return_catchup_gate
  | (if ($stale_secondmates | length) > 0 then
       [{id:"(secondmate-stale)",
         title:("stale secondmate ledger: "
                + ($stale_secondmates | map(.id + " " + .freshness) | join(", "))),
         blocked_by:"-",
         reason:("secondmate ledger older than "
                 + ($secondmate_stale_s | tostring) + "s"
                 + (([ $stale_secondmates[] | select(.invalid_ids != "")
                       | .id + " unknown children: " + .invalid_ids ] | join("; ")) as $unknown
                    | if $unknown == "" then "" else "; " + $unknown end)),
         owner:"(main)",
         filed:null}]
     else [] end) as $secondmate_stale_gate
  | ((if (.main_inventory.valid == false) then
        [{id:"(main-inventory)",
          title:((.main_inventory.reason // "main inventory invalid") | trunc(60)),
          blocked_by:"-",
          reason:"main inventory",
          owner:"(main)",
          filed:null}]
      else [] end)
     + [ .backlog.records[]
         | . as $record
         | select(.structured and
             (.hold_bucket != null or .state == "queued" or
              (.state == "in_flight" and .current_role == "held" and ($working_ids | index($record.id) | not))))
         | select(.captain_actionable != true)
         | select((.hold_bucket == null) or ($all_decisions == 0))
         | as_gate("(main)") ]
     + [ (.secondmate_current.records // [])[] as $m
         | select($m.provenance.selected == "structured-home")
         | $m.queued[]?
         | select(.captain_actionable != true)
         | select((.hold_bucket == null) or ($all_decisions == 0))
         | as_gate($m.id) ]) as $gates_all
  | ([ .scout_reports[]
       | . as $r
       | select(($all_reports == 1) or (($rel_ids | index($r.id)) != null))
       | {id, path} ]) as $reports_all
  | ([ .tasks[] | select(.kind != "secondmate" and .pr.url != null and .pr.source == "meta") | {id, url:.pr.url} ]) as $recorded_prs_all
  | def filed_epoch:
      (.filed // null) as $filed
      | if ($filed | type) != "string" then null
        elif ($filed | test("T")) then try ($filed | fromdateiso8601) catch null
        else try (($filed + "T00:00:00Z") | fromdateiso8601) catch null end;
    def newest_filed_first:
      to_entries
      | sort_by((.value | filed_epoch) as $epoch
          | if $epoch == null then [1, 0, .key] else [0, -$epoch, .key] end)
      | map(.value);
    . as $snap
  | {
      schema: "fm-bearings.v1",
      home: $home,
      generated: $now,
      prs: $prs,
      claude_accounts: $claude_accounts,
      contributions:(
        ([$snap.contributions + {owner:"(main)"}]
          + [($snap.secondmate_current.records // [])[] as $m | if $m.contributions == null then null else $m.contributions + {owner:$m.id} end])
        | map(if . != null and .owner != "(main)" and .known > 0 and (.valid_until // 0) < ($now | fromdateiso8601)
              then .complete=false | .proven_clear=false | .checked=0 | .captain=[]
                | .unmeasured=(.unmeasured // 0)
                | .counts={captain:0,fleet:(.known - .unmeasured),maintainer:0,nobody:0}
              else . end) as $homes
        | ([$homes[] | select(. != null)]) as $measured
        | {scope:"owned contributions per home",known:([$measured[].known] | add // 0),
           checked:([$measured[].checked] | add // 0),
           counts:{captain:([$measured[].counts.captain] | add // 0),fleet:([$measured[].counts.fleet] | add // 0),
                   maintainer:([$measured[].counts.maintainer] | add // 0),nobody:([$measured[].counts.nobody] | add // 0)},
           complete:(all($homes[]; . != null and .complete) and ($snap.secondmate_current.truncated // 0) == 0
                     and $snap.secondmate_current.registry.available != false
                     and $snap.secondmate_current.registry.input_truncated != true
                     and $snap.secondmate_current.registry.records_truncated != true),
           proven_clear:(all($homes[]; . != null and .proven_clear) and ($snap.secondmate_current.truncated // 0) == 0
                     and $snap.secondmate_current.registry.available != false
                     and $snap.secondmate_current.registry.input_truncated != true
                     and $snap.secondmate_current.registry.records_truncated != true),
           unmeasured_homes:([$homes[] | select(. == null)] | length),
           unreadable_records:([$measured[].unreadable_records] | add // 0),
           unmeasured:([$measured[].unmeasured] | add // 0),
           stale_verdicts:([$measured[].stale_verdicts] | add // 0),
           missing_verdicts:([$measured[].missing_verdicts] | add // 0),
           captain_omitted:([$measured[].captain_omitted] | add // 0),
           captain:[$measured[] as $h | $h.captain[]? | . + {owner:$h.owner}]}),
      in_flight: (if $all_in_flight == 1 then $in_flight_all else $in_flight_all[:$in_flight_n] end),
      secondmates: (if $all_secondmates == 1 then $secondmates_all else $secondmates_all[:$secondmates_n] end),
      secondmate_reconcile: [ (.secondmate_current.records // [])[]
        | select(.reconcile_inventory != null)
        | {id, spawn_gen:(.spawn_gen // null), host:(.host // null), kind:(.reconcile_inventory.kind // null), ids:((.reconcile_inventory.ids // []) | map(select(type == "string")) | sort)} ],
      decisions_open: (if $all_decisions == 1 then $decisions_all else $decisions_all[:$decisions_n] end),
      landed: ($done | map({id, what:(.title | trunc(70)),
                            artifact:(landed_artifact // "-"),owner:.home_id})),
      gates: ($return_catchup_gate
              + $secondmate_stale_gate
              + ($gates_all | newest_filed_first
                 | if $all_queued == 1 then . else .[:$gates_n] end)),
      reports: (if $all_reports == 1 then $reports_all else $reports_all[:$reports_n] end),
      recorded_prs: (if $all_recorded_prs == 1 then $recorded_prs_all else $recorded_prs_all[:$recorded_prs_n] end)
    }
  | . + (if ($unhealthy_all | length) > 0 then
           {unhealthy_endpoints:(if $all_unhealthy == 1 then $unhealthy_all else $unhealthy_all[:$unhealthy_n] end)}
         else {} end)
  | . + (($upstream|fromjson) as $u | if $u != null then {upstream:$u} else {} end)
  | . + (if $storage_line == "" then {} else {storage_alert:
        ({line:$storage_line}
         + (if ($storage_percent | test("^[0-9]+(\\.[0-9]+)?$")) then {percent:($storage_percent|tonumber)} else {} end)
         + (if ($storage_as_of | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) then {as_of:$storage_as_of} else {} end)
         + (if ($storage_checked | test("^[0-9]+$")) then {checked_at:($storage_checked|tonumber)} else {} end))} end)
  | . + (if $include_prs == 1 then {candidate_prs:$candidate_prs} else {} end)
  | . + (if $f_bodies then {bodies:[ $snap.backlog.records[] | select(.structured and (.state == "queued" or .state == "done")) | {id, body:((.body_excerpt // .raw // "-") | trunc(200))} ]} else {} end)
  | . + (if $f_paths then {paths:[ $snap.tasks[] | {id, worktree:(.paths.worktree.path // "-"), home:(.paths.home.path // "-"), status:.paths.status_log.path, report:.paths.report.path} ]} else {} end)
  | . + (if $f_actions then {actions:[ $snap.tasks[] | {id, watch:(.actions.watch // .actions.send // "-"), steer:(.actions.steer // .actions.send // "-")} ]} else {} end)
  | . + (if $f_endpoints then {endpoints:[ $snap.tasks[] | {id, backend, target:(.endpoint.target // "-"), exists:.endpoint.exists, agent:.endpoint.agent_alive} ]} else {} end)
  | . + {omitted: (
      [ (if $f_bodies then empty else {surface:"backlog item bodies", reveal:"--fields bodies"} end),
        (if $f_paths then empty else {surface:"task paths", reveal:"--fields paths"} end),
        (if $f_actions then empty else {surface:"watch/steer actions", reveal:"--fields actions"} end),
        (if $f_endpoints then empty else {surface:"healthy endpoint detail", reveal:"--fields endpoints"} end),
        (if $all_reports == 1 then empty else {surface:"full scout-report inventory", reveal:"--all-reports"} end),
        (if $all_landed == 0 and ($per_home_capped | length) > ($done | length) then {surface:("landed showing \($done | length) of \($per_home_capped | length)" + (($done | map(.home_id) | unique | map(select(. != "(main)")) | length) as $k | if $k > 0 then " (incl. \($k) secondmate home(s))" else "" end)), reveal:"--all-landed"} else empty end),
        (if $all_landed == 0 and $home_cap_dropped > 0 then {surface:("landed per-home capped at \($landed_per_home_n) for \($home_cap_dropped) home(s)"), reveal:"--all-landed"} else empty end),
        (if (($snap.secondmate_landed.unreadable // []) | length) > 0 then {surface:("secondmate home(s) with unreadable structured state: \(($snap.secondmate_landed.unreadable // []) | length)"), reveal:"inspect the listed secondmate home ledgers"} else empty end),
        (if $all_landed == 0 and (($snap.secondmate_landed.truncated // []) | length) > 0 then {surface:("secondmate home Done capped at the snapshot layer for \(($snap.secondmate_landed.truncated // []) | length) home(s)"), reveal:"--all-landed"} else empty end),
        ((($snap.main_inventory.orphan_in_flight // []) | length) as $n
         | if $n > 0 then {surface:("main in-flight backlog item(s) have no child metadata: \($n)"), reveal:"inspect main data/backlog.md In flight vs state/*.meta"} else empty end),
        ((($snap.main_inventory.unstructured_current_count // 0)) as $n
         | if $n > 0 then {surface:("main unstructured current backlog row(s): \($n)"), reveal:"inspect main data/backlog.md In flight and Queued free-form rows"} else empty end),
        (if $all_in_flight == 0 and ($in_flight_all | length) > $in_flight_n then {surface:("in_flight showing \($in_flight_n) of \($in_flight_all | length)"), reveal:"--all-in-flight"} else empty end),
        (($snap.secondmate_current.records // [])[] as $m
         | ([($m.omitted // [])[] | select(.surface == "active_children") | .count] | add // 0) as $n
         | if $n > 0 then {surface:("secondmate " + $m.id + " active children omitted by snapshot bound: \($n)"), reveal:"raise FM_SNAPSHOT_SECONDMATE_CHILDREN"} else empty end),
        (if $all_secondmates == 0 and ($secondmates_all | length) > $secondmates_n then {surface:("secondmates showing \($secondmates_n) of \($secondmates_all | length)"), reveal:"--all-secondmates"} else empty end),
        (if (($snap.secondmate_current.truncated // 0) > 0) then {surface:("registered secondmates omitted by snapshot bound: \($snap.secondmate_current.truncated)"), reveal:"raise FM_SNAPSHOT_SECONDMATES"} else empty end),
        (if $snap.secondmate_current.registry.input_truncated == true then {surface:"secondmate registry input truncated by bounded read", reveal:"raise FM_SNAPSHOT_REGISTRY_LINES or FM_SNAPSHOT_REGISTRY_BYTES"} else empty end),
        (if $snap.secondmate_current.registry.records_truncated == true then {surface:"secondmate registry records omitted by bounded read", reveal:"raise FM_SNAPSHOT_REGISTRY_RECORDS"} else empty end),
        (if $snap.secondmate_current.registry.available == false then {surface:("secondmate registry unavailable: " + ($snap.secondmate_current.registry.reason // "read failed")), reveal:"inspect data/secondmates.md"} else empty end),
        (($snap.secondmate_current.records // [])[]
         | select(.provenance.summary_source == "remote-ledger-cache")
         | {surface:("secondmate " + .id + " served from cached home ledger"),reveal:"inspect the home ledger publication and remote route"}),
        (([($snap.secondmate_current.records // [])[] | select(.parent_event.activity_scan.input_truncated == true or .parent_event.activity_scan.retained_truncated == true)] | length) as $n | if $n > 0 then {surface:("secondmate parent activity evidence truncated for \($n) record(s)"), reveal:"raise FM_SNAPSHOT_PARENT_ACTIVITY_LINES, FM_SNAPSHOT_PARENT_ACTIVITY_BYTES, or FM_SNAPSHOT_PARENT_ACTIVITIES"} else empty end),
        (([($snap.secondmate_current.records // [])[] | select(.parent_event.activity_scan.available == false)] | length) as $n | if $n > 0 then {surface:("secondmate parent activity evidence unavailable for \($n) record(s)"), reveal:"inspect the parent status logs"} else empty end),
        (if $all_decisions == 0 and ($decisions_all | length) > $decisions_n then {surface:("decisions_open showing \($decisions_n) of \($decisions_all | length)"), reveal:"--all-decisions"} else empty end),
        (if $all_decisions == 0 and $decisions_marked_deferred > 0 then {surface:("captain holds bucketed blocked, dated, or aged: \($decisions_marked_deferred)"), reveal:"--all-decisions"} else empty end),
        (if $all_queued == 0 and ($gates_all | length) > $gates_n then {surface:("gates showing \($gates_n) of \($gates_all | length)"), reveal:"--all-queued"} else empty end),
        (if $all_reports == 0 and ($reports_all | length) > $reports_n then {surface:("reports showing \($reports_n) of \($reports_all | length)"), reveal:"--all-reports"} else empty end),
        (if $all_recorded_prs == 0 and ($recorded_prs_all | length) > $recorded_prs_n then {surface:("recorded_prs showing \($recorded_prs_n) of \($recorded_prs_all | length)"), reveal:"--all-recorded-prs"} else empty end),
        (if $all_unhealthy == 0 and ($unhealthy_all | length) > $unhealthy_n then {surface:("unhealthy_endpoints showing \($unhealthy_n) of \($unhealthy_all | length)"), reveal:"--all-unhealthy"} else empty end),
        (if $include_prs == 1 and $pr_repos_total > $pr_repos_shown then {surface:("PR repositories showing \($pr_repos_shown) of \($pr_repos_total)"), reveal:"--all-pr-repos"} else empty end),
        (if $include_prs == 1 and $pr_rows_capped > 0 then {surface:("candidate_prs showing \($candidate_prs | length) of at least \($pr_rows_min_total); capped in \($pr_rows_capped) repo(s)"), reveal:"raise FM_BEARINGS_PR_LIMIT"} else empty end),
        (if $include_prs == 1 then empty else {surface:"live PR discovery + checks", reveal:"--include-prs"} end) ]) }
') || { echo "fm-bearings-snapshot: projection failed" >&2; exit 1; }

if [ "$FORMAT" = json ]; then
  printf '%s\n' "$MODEL"
  exit 0
fi

# --- TOON renderer (output boundary; parity with the JSON model) ------------
# Nested objects use indented keys; arrays of scalars use the inline primitive
# form (key[N]: + comma values); arrays of uniform scalar objects use the tabular
# array form (key[N]{fields}: + comma rows at +2 indent); and the empty-array form
# (key: []), per the TOON spec. Quoting follows the spec exactly.
TOON=$(printf '%s\n' "$MODEL" | jq -r '
  def q:
    tostring
    | if (. == "")
        or test("^\\s|\\s$")
        or (. == "true" or . == "false" or . == "null")
        or test("^-?[0-9]+(\\.[0-9]+)?([eE][+-]?[0-9]+)?$")
        or test("[:\"\\\\\\[\\]{},]")
        or test("[[:cntrl:]]")
        or test("^-")
      then "\"" + (gsub("\\\\"; "\\\\") | gsub("\""; "\\\"") | gsub("\n"; "\\n") | gsub("\r"; "\\r") | gsub("\t"; "\\t")) + "\""
      else . end;
  def scal:
    if . == null then "null"
    elif type == "boolean" then (if . then "true" else "false" end)
    elif type == "number" then tostring
    else q end;
  def emit($k; $v):
    if ($v | type) == "object" then
      "\($k): ", ($v | to_entries[] | emit(.key;.value) | "  " + .)
    elif ($v | type) == "array" then
      if ($v | length) == 0 then "\($k): []"
      elif all($v[]; type != "object" and type != "array") then
        "\($k)[\($v | length)]: " + ([$v[] | scal] | join(","))
      else
        ($v[0] | keys_unsorted) as $ks
        | ( "\($k)[\($v | length)]{\($ks | map(q) | join(","))}:",
            ($v[] as $row | "  " + ([ $ks[] as $kk | ($row[$kk] | scal) ] | join(","))) )
      end
    else "\($k): " + ($v | scal)
    end;
  [ to_entries[] | emit(.key; .value) ] | join("\n")
') || { echo "fm-bearings-snapshot: TOON rendering failed" >&2; exit 1; }
printf '%s\n' "$TOON"
