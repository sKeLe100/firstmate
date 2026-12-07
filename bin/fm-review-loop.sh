#!/usr/bin/env bash
# fm-review-loop.sh - the independent review loop every ship task runs, in
# every project: implementor -> independent reviewer on a different lane ->
# the same implementor fixes -> repeat until a round leaves no medium or higher
# finding, or 3 rounds are recorded -> the selected delivery path (no-mistakes
# pipeline, direct PR, or local landing) and CI.
# docs/configuration.md "Review loop" owns the reviewer report header; the
# ship-landing skill owns when firstmate runs each step.
#
# The loop applies to every kind=ship task; scouts and secondmates are never
# selected and there is no configuration. bin/fm-pr-merge.sh and
# bin/fm-merge-local.sh refuse to land a ship task until `gate` passes.
#
# Usage:
#   fm-review-loop.sh applies <ship-task>
#       exit 0 when the loop applies, 1 when it does not, 2 on error.
#   fm-review-loop.sh record <ship-task> <review-task>
#       Validate data/<review-task>/report.md's header and append one round to
#       state/<ship-task>.review-loop. The reviewer lane is read from
#       state/<review-task>.meta, never from the report. Refuses: a non-ship
#       task; the review task being the ship task or already recorded; a
#       missing or malformed header; a reviewer lane equal to the
#       implementor's; and a fourth round.
#   fm-review-loop.sh status <ship-task>
#       One line: review_loop=<on|off> rounds=<n> max=3 last=<none|clean|findings>
#       last_head=<sha|none> open=<n> next=<off|review|fix|devops>
#       open counts the last round's medium-or-higher findings. next=devops
#       means the loop is finished and delivery may proceed; when it is
#       reached at the cap with open > 0, those findings go in the PR
#       description.
#   fm-review-loop.sh gate <ship-task>
#       exit 0 when the loop does not apply, its last round is clean, or 3
#       rounds are recorded; otherwise exit 1 naming the missing step. The gate
#       binds to the loop's rounds, not to a commit: the loop runs before
#       delivery, so commits the delivery path adds afterwards (pipeline fixes,
#       rebases, CI fixes) are that path's own gates' responsibility, and the
#       reviewed head stays in the record as evidence.
#
# The record lives in state/<ship-task>.review-loop, which bin/fm-teardown.sh
# removes with the task's other runtime state, so a later task that reuses the
# id starts with no rounds; a relaunch of the same task keeps them.
#
# Lane identity is <harness>/<model> from task metadata, with model `default`
# when none is recorded. Two lanes are the same when that pair matches, when
# both record the same named model under different harnesses, or when they
# share a harness and either records `default`, because the harness default may
# be the other model: the same model reviewing its own work is not independent.
#
# A round is clean when coverage is complete, the verdict is ship or
# ship-with-changes, no finding is medium or higher, and a zero-finding report
# also records at least one recount: a review with no findings and no measured
# evidence is inconclusive, not clean.
set -u
# No path globbing anywhere.
set -f

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

MAX_ROUNDS=3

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

# meta_get <meta-file> <key>: last value of key=, empty when absent.
meta_get() {
  [ -f "$1" ] || return 0
  awk -v k="$2" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { if (v != "") print v }' "$1"
}

# task_applies <ship-task>: 0 applies, 1 not. Exits 2 for a task with no
# metadata.
task_applies() {
  local meta="$STATE/$1.meta"
  [ -f "$meta" ] || die "no metadata for task $1"
  [ "$(meta_get "$meta" kind)" = ship ]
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
  if [ "${a%%/*}" = "${b%%/*}" ]; then
    [ "${a#*/}" = default ] || [ "${b#*/}" = default ] && return 0
  fi
  [ "${a#*/}" != default ] && [ "${a#*/}" = "${b#*/}" ]
}

record_file() {
  printf '%s/%s.review-loop\n' "$STATE" "$1"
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

# Loads ROUNDS, LAST_CLEAN (0|1|''), LAST_HEAD, LAST_OPEN, REVIEWERS.
read_record() {
  local file line
  file=$(record_file "$1")
  ROUNDS=0 LAST_CLEAN='' LAST_HEAD='' LAST_OPEN=0 REVIEWERS=' '
  [ -f "$file" ] || return 0
  while IFS= read -r line; do
    case "$line" in
      'round '*)
        ROUNDS=$((ROUNDS + 1))
        LAST_CLEAN=$(field "$line" clean)
        LAST_HEAD=$(field "$line" head)
        LAST_OPEN=$(($(field "$line" critical) + $(field "$line" high) + $(field "$line" medium)))
        REVIEWERS="$REVIEWERS$(field "$line" reviewer) "
        ;;
    esac
  done < "$file"
}

next_step() {
  if [ "$ROUNDS" -eq 0 ]; then
    echo review
  elif [ "$LAST_CLEAN" = 1 ] || [ "$ROUNDS" -ge "$MAX_ROUNDS" ]; then
    echo devops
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
  local critical='' high='' medium='' low='' word key value total open clean file
  valid_id "$ship" || die "invalid ship task id '$ship'"
  valid_id "$review" || die "invalid review task id '$review'"
  [ "$ship" != "$review" ] || die "the reviewer must be a separate task from the implementor"
  task_applies "$ship" || die "task $ship is not a ship task; the review loop applies only to ship tasks"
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
  open=$((critical + high + medium))
  total=$((open + low))
  clean=0
  if [ "$coverage" = complete ] && { [ "$verdict" = ship ] || [ "$verdict" = ship-with-changes ]; } &&
    [ "$open" -eq 0 ] && { [ "$total" -gt 0 ] || [ "$recounts" -gt 0 ]; }; then
    clean=1
  fi
  read_record "$ship"
  [[ "$REVIEWERS" != *" $review "* ]] || die "review task $review is already recorded for $ship"
  [ "$ROUNDS" -lt "$MAX_ROUNDS" ] || die "task $ship already has the $MAX_ROUNDS-round maximum recorded; no further round is recorded"
  file=$(record_file "$ship")
  printf 'round n=%s reviewer=%s lane=%s head=%s verdict=%s coverage=%s critical=%s high=%s medium=%s low=%s recounts=%s clean=%s at=%s\n' \
    "$((ROUNDS + 1))" "$review" "$rev_lane" "$head" "$verdict" "$coverage" \
    "$critical" "$high" "$medium" "$low" "$recounts" "$clean" "$(date +%s)" >> "$file" ||
    die "cannot append to $file"
  read_record "$ship"
  printf 'recorded round %s for %s: %s (open medium+=%s), next=%s\n' \
    "$ROUNDS" "$ship" "$([ "$clean" = 1 ] && echo clean || echo findings)" "$open" "$(next_step)"
}

cmd_status() {
  local ship=$1 last
  valid_id "$ship" || die "invalid ship task id '$ship'"
  if ! task_applies "$ship"; then
    printf 'review_loop=off rounds=0 max=%s last=none last_head=none open=0 next=off\n' "$MAX_ROUNDS"
    return 0
  fi
  read_record "$ship"
  case "$LAST_CLEAN" in
    1) last=clean ;;
    0) last=findings ;;
    *) last=none ;;
  esac
  printf 'review_loop=on rounds=%s max=%s last=%s last_head=%s open=%s next=%s\n' \
    "$ROUNDS" "$MAX_ROUNDS" "$last" "${LAST_HEAD:-none}" "$LAST_OPEN" "$(next_step)"
}

cmd_gate() {
  local ship=$1
  valid_id "$ship" || die "invalid ship task id '$ship'"
  task_applies "$ship" || return 0
  read_record "$ship"
  case "$(next_step)" in
    devops) return 0 ;;
    review)
      printf 'error: task %s has no independent review round recorded; every ship task needs one before landing (bin/fm-review-loop.sh record)\n' "$ship" >&2
      ;;
    *)
      printf 'error: task %s review round %s left medium or higher findings, or its review was incomplete or inconclusive; next step: the same implementor fixes, then another review\n' \
        "$ship" "$ROUNDS" >&2
      ;;
  esac
  return 1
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
  *) usage >&2; exit 2 ;;
esac
