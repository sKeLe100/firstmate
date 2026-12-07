#!/usr/bin/env bash
# fm-review-loop.sh - the per-project independent review loop for ship tasks:
# implementor -> independent reviewer on a different lane -> the same
# implementor fixes -> repeat until a round leaves no finding at or above the
# blocking severity, or the round cap is reached -> the selected delivery path
# (no-mistakes pipeline, direct PR, or local landing) and CI.
# docs/configuration.md "Review loop" owns the config schema and the reviewer
# report header; the ship-landing skill owns when firstmate runs each step.
#
# The loop is selected per home by the optional, gitignored config/review-loop
# file. With the file absent nothing changes: every subcommand reports the loop
# off and `gate` passes. With it present the loop applies to every kind=ship
# task whose project matches its `projects` line, in any repository, and
# bin/fm-pr-merge.sh and bin/fm-merge-local.sh refuse to land such a task until
# `gate` passes. A malformed file is an error, never a silent default.
#
# Usage:
#   fm-review-loop.sh applies <ship-task>
#       exit 0 when the loop applies, 1 when it does not, 2 on error.
#   fm-review-loop.sh record <ship-task> <review-task>
#       Validate data/<review-task>/report.md's header and append one round to
#       data/<ship-task>/review-loop.log. The reviewer lane is read from
#       state/<review-task>.meta, never from the report. Refuses: the loop off
#       for the task; the review task being the ship task or already recorded;
#       a missing or malformed header; a reviewer lane equal to the
#       implementor's; and any round beyond max_rounds (at the cap with
#       blocking findings, waiving or redirecting is the captain's decision).
#   fm-review-loop.sh status <ship-task>
#       One line: review_loop=<on|off> rounds=<n> max=<n> block=<severity>
#       last=<none|clean|findings> last_head=<sha|none> waived=<0|1>
#       next=<off|review|fix|devops|cap-reached>
#       next=devops means the loop is finished and delivery may proceed.
#   fm-review-loop.sh gate <ship-task>
#       exit 0 when the loop is off for the task, its last round is clean, or
#       a captain waiver covers its last round; otherwise exit 1 naming the
#       missing step. The gate binds to the loop's rounds, not to a commit:
#       the loop runs before delivery, so commits the delivery path adds
#       afterwards (pipeline fixes, rebases, CI fixes) are that path's own
#       gates' responsibility, and the reviewed head stays in the log as
#       evidence.
#   fm-review-loop.sh waive <ship-task> --reason <captain words>
#       Record the captain's explicit word to deliver with the loop's current
#       last round unfinished (a later round needs its own waiver). Refused
#       with no round recorded, and while the away-posture record exists,
#       because a waiver needs the captain present.
#
# Lane identity is <harness>/<model> from task metadata, with model `default`
# when none is recorded. Two lanes are the same when that pair matches, or when
# both record the same model under different harnesses, because the same model
# reviewing its own work is not independent.
#
# A round is clean when coverage is complete, the verdict is ship or
# ship-with-changes, no finding is at or above the blocking severity, and a
# zero-finding report also records at least one recount: a review with no
# findings and no measured evidence is inconclusive, not clean.
set -u
# No path globbing anywhere: config words such as `*` are literal.
set -f

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

usage() {
  sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
}

die() {
  printf 'error: %s\n' "$1" >&2
  exit 2
}

valid_id() {
  case "$1" in
    '' | *[!A-Za-z0-9._-]* | .*) return 1 ;;
  esac
}

valid_head() {
  [[ "$1" =~ ^[0-9a-f]{40}$|^[0-9a-f]{64}$ ]]
}

severity_rank() {
  case "$1" in
    critical) echo 4 ;;
    high) echo 3 ;;
    medium) echo 2 ;;
    low) echo 1 ;;
    *) return 1 ;;
  esac
}

# meta_get <meta-file> <key>: last value of key=, empty when absent.
meta_get() {
  [ -f "$1" ] || return 0
  awk -v k="$2" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { if (v != "") print v }' "$1"
}

# Loads RL_PROJECTS, RL_MAX, RL_BLOCK. Returns 1 when the file is absent,
# exits 2 when it is malformed.
load_config() {
  local file="$CONFIG/review-loop" line key value extra n=0
  RL_PROJECTS='*'
  RL_MAX=3
  RL_BLOCK=medium
  [ -e "$file" ] || return 1
  [ -f "$file" ] && [ -r "$file" ] || die "config/review-loop exists but is not a readable file"
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line=${line%%#*}
    # shellcheck disable=SC2086 # deliberate word split of one config line
    set -- $line
    [ "$#" -gt 0 ] || continue
    key=$1
    shift
    [ "$#" -gt 0 ] || die "config/review-loop line $n: '$key' needs a value"
    case "$key" in
      projects)
        RL_PROJECTS="$*"
        for value in "$@"; do
          [ "$value" = '*' ] || valid_id "$value" ||
            die "config/review-loop line $n: invalid project name '$value'"
        done
        ;;
      max_rounds)
        value=$1 extra=${2-}
        [ -z "$extra" ] || die "config/review-loop line $n: max_rounds takes one value"
        [[ "$value" =~ ^[1-9]$ ]] || die "config/review-loop line $n: max_rounds must be 1-9, got '$value'"
        RL_MAX=$value
        ;;
      block_severity)
        value=$1 extra=${2-}
        [ -z "$extra" ] || die "config/review-loop line $n: block_severity takes one value"
        severity_rank "$value" >/dev/null ||
          die "config/review-loop line $n: block_severity must be critical, high, medium, or low"
        RL_BLOCK=$value
        ;;
      *) die "config/review-loop line $n: unknown key '$key'" ;;
    esac
  done < "$file"
  return 0
}

# task_applies <ship-task>: 0 applies, 1 not. Exits 2 on a malformed config or
# a task with no metadata.
task_applies() {
  local meta="$STATE/$1.meta" kind project name p
  load_config || return 1
  [ -f "$meta" ] || die "no metadata for task $1"
  kind=$(meta_get "$meta" kind)
  [ "$kind" = ship ] || return 1
  project=$(meta_get "$meta" project)
  name=${project%/}
  name=${name##*/}
  for p in $RL_PROJECTS; do
    [ "$p" = '*' ] && return 0
    [ -n "$name" ] && [ "$p" = "$name" ] && return 0
  done
  return 1
}

lane_of() {
  local meta="$STATE/$1.meta" harness model
  harness=$(meta_get "$meta" harness)
  model=$(meta_get "$meta" model)
  [ -n "$harness" ] || return 1
  printf '%s/%s\n' "$harness" "${model:-default}"
}

same_lane() {
  local a=$1 b=$2
  [ "$a" = "$b" ] && return 0
  [ "${a#*/}" != default ] && [ "${a#*/}" = "${b#*/}" ]
}

log_file() {
  printf '%s/%s/review-loop.log\n' "$DATA" "$1"
}

# field <line> <key>: value of key= in a space-separated record line.
field() {
  local word
  for word in $1; do
    case "$word" in
      "$2"=*) printf '%s\n' "${word#*=}"; return 0 ;;
    esac
  done
}

# Loads ROUNDS, LAST_CLEAN (0|1|''), LAST_HEAD, WAIVED (1 when a waiver
# names the current last round, else 0).
read_log() {
  local log line
  log=$(log_file "$1")
  ROUNDS=0 LAST_CLEAN='' LAST_HEAD='' WAIVED=0
  [ -f "$log" ] || return 0
  while IFS= read -r line; do
    case "$line" in
      'round '*)
        ROUNDS=$((ROUNDS + 1))
        LAST_CLEAN=$(field "$line" clean)
        LAST_HEAD=$(field "$line" head)
        WAIVED=0
        ;;
      'waive '*)
        [ "$(field "$line" round)" != "$ROUNDS" ] || WAIVED=1
        ;;
    esac
  done < "$log"
}

next_step() {
  if [ "$ROUNDS" -eq 0 ]; then
    echo review
  elif [ "$LAST_CLEAN" = 1 ]; then
    echo devops
  elif [ "$WAIVED" = 1 ]; then
    echo devops
  elif [ "$ROUNDS" -ge "$RL_MAX" ]; then
    echo cap-reached
  else
    echo fix
  fi
}

# header_value <report> <key>: value of the first `key:` line, trimmed.
header_value() {
  awk -v k="$2" '
    { line = $0; sub(/\r$/, "", line) }
    index(line, k ":") == 1 { v = substr(line, length(k) + 2); gsub(/^[ \t]+|[ \t]+$/, "", v); print v; exit }
  ' "$1"
}

cmd_record() {
  local ship=$1 review=$2 report impl_lane rev_lane verdict head coverage findings recounts
  local critical='' high='' medium='' low='' word key value total blocking=0 rank block_rank clean log line
  valid_id "$ship" || die "invalid ship task id '$ship'"
  valid_id "$review" || die "invalid review task id '$review'"
  [ "$ship" != "$review" ] || die "the reviewer must be a separate task from the implementor"
  task_applies "$ship" || die "the review loop does not apply to task $ship (config/review-loop absent or project not selected)"
  [ -f "$STATE/$review.meta" ] || die "no metadata for review task $review; record before its cleanup"
  impl_lane=$(lane_of "$ship") || die "task $ship records no harness, so its lane is unknown"
  rev_lane=$(lane_of "$review") || die "review task $review records no harness, so its lane is unknown"
  if same_lane "$impl_lane" "$rev_lane"; then
    die "reviewer lane $rev_lane is the implementor's lane $impl_lane; dispatch the review on a different lane"
  fi
  report="$DATA/$review/report.md"
  [ -f "$report" ] || die "review report $report does not exist"
  verdict=$(header_value "$report" verdict)
  head=$(header_value "$report" reviewed-head)
  coverage=$(header_value "$report" coverage)
  findings=$(header_value "$report" findings)
  recounts=$(header_value "$report" recounts)
  case "$verdict" in
    ship | ship-with-changes | rethink | inconclusive) ;;
    *) die "$report: verdict must be ship, ship-with-changes, rethink, or inconclusive, got '${verdict:-missing}'" ;;
  esac
  valid_head "$head" || die "$report: reviewed-head must be the full commit reviewed, got '${head:-missing}'"
  case "$coverage" in
    complete | incomplete) ;;
    *) die "$report: coverage must be complete or incomplete, got '${coverage:-missing}'" ;;
  esac
  for word in $findings; do
    key=${word%%=*} value=${word#*=}
    [[ "$word" == *=* && "$value" =~ ^(0|[1-9][0-9]*)$ ]] || die "$report: malformed findings entry '$word'"
    case "$key" in
      critical) critical=$value ;;
      high) high=$value ;;
      medium) medium=$value ;;
      low) low=$value ;;
      *) die "$report: unknown findings severity '$key'" ;;
    esac
  done
  [ -n "$critical" ] && [ -n "$high" ] && [ -n "$medium" ] && [ -n "$low" ] ||
    die "$report: findings must give critical=N high=N medium=N low=N"
  [ -z "$recounts" ] || [[ "$recounts" =~ ^(0|[1-9][0-9]*)$ ]] || die "$report: recounts must be a count, got '$recounts'"
  recounts=${recounts:-0}
  block_rank=$(severity_rank "$RL_BLOCK")
  for key in critical high medium low; do
    rank=$(severity_rank "$key")
    [ "$rank" -ge "$block_rank" ] || continue
    case "$key" in
      critical) blocking=$((blocking + critical)) ;;
      high) blocking=$((blocking + high)) ;;
      medium) blocking=$((blocking + medium)) ;;
      low) blocking=$((blocking + low)) ;;
    esac
  done
  total=$((critical + high + medium + low))
  clean=0
  if [ "$coverage" = complete ] && { [ "$verdict" = ship ] || [ "$verdict" = ship-with-changes ]; } &&
    [ "$blocking" -eq 0 ] && { [ "$total" -gt 0 ] || [ "$recounts" -gt 0 ]; }; then
    clean=1
  fi
  read_log "$ship"
  log=$(log_file "$ship")
  if [ -f "$log" ]; then
    while IFS= read -r line; do
      case "$line" in
        'round '*)
          [ "$(field "$line" reviewer)" != "$review" ] || die "review task $review is already recorded for $ship"
          ;;
      esac
    done < "$log"
  fi
  if [ "$ROUNDS" -ge "$RL_MAX" ]; then
    [ "$(next_step)" != cap-reached ] || die "task $ship reached the $RL_MAX-round cap with blocking findings; the captain decides (waive, or redirect the work)"
    die "task $ship already has the $RL_MAX-round maximum recorded; no further round is recorded"
  fi
  mkdir -p "${log%/*}" || die "cannot create ${log%/*}"
  printf 'round n=%s reviewer=%s lane=%s head=%s verdict=%s coverage=%s critical=%s high=%s medium=%s low=%s recounts=%s clean=%s at=%s\n' \
    "$((ROUNDS + 1))" "$review" "$rev_lane" "$head" "$verdict" "$coverage" \
    "$critical" "$high" "$medium" "$low" "$recounts" "$clean" "$(date +%s)" >> "$log" ||
    die "cannot append to $log"
  read_log "$ship"
  printf 'recorded round %s for %s: %s (blocking=%s at %s+), next=%s\n' \
    "$ROUNDS" "$ship" "$([ "$clean" = 1 ] && echo clean || echo findings)" "$blocking" "$RL_BLOCK" "$(next_step)"
}

cmd_status() {
  local ship=$1 last
  valid_id "$ship" || die "invalid ship task id '$ship'"
  if ! task_applies "$ship"; then
    printf 'review_loop=off rounds=0 max=%s block=%s last=none last_head=none waived=0 next=off\n' "$RL_MAX" "$RL_BLOCK"
    return 0
  fi
  read_log "$ship"
  case "$LAST_CLEAN" in
    1) last=clean ;;
    0) last=findings ;;
    *) last=none ;;
  esac
  printf 'review_loop=on rounds=%s max=%s block=%s last=%s last_head=%s waived=%s next=%s\n' \
    "$ROUNDS" "$RL_MAX" "$RL_BLOCK" "$last" "${LAST_HEAD:-none}" "$WAIVED" "$(next_step)"
}

cmd_gate() {
  local ship=$1
  valid_id "$ship" || die "invalid ship task id '$ship'"
  task_applies "$ship" || return 0
  read_log "$ship"
  if [ "$ROUNDS" -eq 0 ]; then
    printf 'error: task %s has no independent review round recorded; the review loop (config/review-loop) requires one before landing (bin/fm-review-loop.sh record)\n' "$ship" >&2
    return 1
  fi
  [ "$LAST_CLEAN" = 1 ] || [ "$WAIVED" = 1 ] || {
    printf 'error: task %s review round %s left findings at %s or above, or its review was incomplete or inconclusive; next step: %s\n' \
      "$ship" "$ROUNDS" "$RL_BLOCK" "$(next_step)" >&2
    return 1
  }
  return 0
}

cmd_waive() {
  local ship=$1 reason='' log
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason) [ "$#" -ge 2 ] || die "--reason needs a value"; reason=$2; shift 2 ;;
      *) die "unknown waive argument '$1'" ;;
    esac
  done
  valid_id "$ship" || die "invalid ship task id '$ship'"
  reason=$(printf '%s' "$reason" | tr '\n\r\t' '   ')
  [ -n "${reason// /}" ] || die "waive needs --reason with the captain's words"
  [ ! -e "$STATE/.afk" ] || die "a review-loop waiver needs the captain present; refused while the away-posture record exists"
  task_applies "$ship" || die "the review loop does not apply to task $ship"
  read_log "$ship"
  [ "$ROUNDS" -gt 0 ] || die "task $ship has no review round to waive; run the independent review first"
  log=$(log_file "$ship")
  printf 'waive round=%s at=%s reason=%s\n' "$ROUNDS" "$(date +%s)" "$reason" >> "$log" || die "cannot append to $log"
  printf 'recorded captain waiver for %s round %s\n' "$ship" "$ROUNDS"
}

[ "$#" -ge 1 ] || { usage >&2; exit 2; }
sub=$1
shift
case "$sub" in
  -h | --help) usage; exit 0 ;;
  applies)
    [ "$#" -eq 1 ] || die "usage: fm-review-loop.sh applies <ship-task>"
    valid_id "$1" || die "invalid ship task id '$1'"
    task_applies "$1"
    ;;
  record)
    [ "$#" -eq 2 ] || die "usage: fm-review-loop.sh record <ship-task> <review-task>"
    cmd_record "$1" "$2"
    ;;
  status)
    [ "$#" -eq 1 ] || die "usage: fm-review-loop.sh status <ship-task>"
    cmd_status "$1"
    ;;
  gate)
    [ "$#" -eq 1 ] || die "usage: fm-review-loop.sh gate <ship-task>"
    cmd_gate "$1"
    ;;
  waive)
    [ "$#" -ge 1 ] || die "usage: fm-review-loop.sh waive <ship-task> --reason <words>"
    cmd_waive "$@"
    ;;
  *) usage >&2; exit 2 ;;
esac
