#!/usr/bin/env bash
# fm-review-loop.sh - the independent review loop every ship task runs, in
# every project: implementor -> independent reviewer on a different lane ->
# the same implementor fixes -> repeat until a round leaves no medium or higher
# finding, or 3 rounds are recorded -> the selected delivery path (no-mistakes
# pipeline, direct PR, or local landing) and CI.
# docs/configuration.md "Review loop" owns the lane, report-header, clean, and
# cap rules and where findings still open at the cap are recorded; the
# ship-landing skill owns when firstmate runs each step.
#
# The loop applies to every ship task, including one that records no kind; any
# other recorded kind is never selected, and there is no configuration.
# bin/fm-pr-merge.sh, bin/fm-merge-local.sh, bin/fm-review-check.sh
# (forge=external), and bin/fm-pr-check.sh (Gerrit) refuse to finish delivery
# for a ship task until `gate` passes.
#
# Usage:
#   fm-review-loop.sh record <ship-task> <review-task>
#       Validate data/<review-task>/report.md's leading header and append one
#       entry to state/<ship-task>.review-loop. The reviewer lane, kind, and
#       project are read from state/<review-task>.meta, never from the report.
#       Refuses: a non-ship task; a review task that is not kind=scout, is the
#       ship task, has a mismatched or missing project, or is already recorded
#       for any task, including a ship task cleaned up since; a missing,
#       unreadable, or malformed leading header (including duplicate header or
#       findings keys); a reviewed-head missing from the ship's git
#       worktree/project when present; a reviewer lane equal to the
#       implementor's or containing whitespace; repeating a reviewed-head that
#       already had findings without a new fix commit; and any further round
#       once 3 assessed rounds are recorded. Incomplete or inconclusive reviews
#       are recorded for audit and reuse tracking without counting toward the
#       3-round cap. Concurrent records for one ship task are serialized, so
#       two reviews reported at once can never exceed the cap.
#   fm-review-loop.sh header-template
#       Print the leading report header a review-loop reviewer must write, with
#       its field rules; bin/fm-brief.sh --scout --review-loop embeds this
#       output so the reviewer brief and this validator share one format.
#   fm-review-loop.sh status <ship-task>
#       One line: review_loop=<on|off> rounds=<n> max=3
#       last=<none|clean|findings|incomplete|inconclusive> last_head=<sha|none>
#       open=<n> next=<off|review|fix|devops>
#       rounds counts complete, conclusive reviews only. open counts the last
#       entry's medium-or-higher findings. next=devops means the loop is
#       finished and delivery may proceed.
#   fm-review-loop.sh gate <ship-task>
#       exit 0 when the loop does not apply, its last review is clean, or 3
#       complete, conclusive rounds are recorded with no trailing incomplete or
#       inconclusive review; otherwise exit 1 naming the missing step. The gate
#       binds to the loop's rounds, not to a commit: the loop runs before
#       delivery, so commits the delivery path adds afterwards (pipeline fixes,
#       rebases, CI fixes) are that path's own gates' responsibility, and the
#       reviewed head stays in the record as evidence.
#
# The record lives in state/<ship-task>.review-loop, which bin/fm-teardown.sh
# removes with the task's other runtime state, so a later task that reuses the
# id starts with no rounds; a relaunch of the same task keeps them. A recorded
# review task is marked used in state/<review-task>.review-loop-used, which only
# that review task's own cleanup removes, so it stays used after the reviewed
# ship task is cleaned up.
set -u
# No path globbing anywhere.
set -f

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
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

valid_head() {
  [[ "$1" =~ ^[0-9a-f]{40}$|^[0-9a-f]{64}$ ]]
}

norm_path() {
  local p=$1
  while [ "${#p}" -gt 1 ] && [[ "$p" == */ ]]; do
    p=${p%/}
  done
  printf '%s\n' "$p"
}

# meta_get <meta-file> <key>: last value of key=, empty when absent.
meta_get() {
  [ -f "$1" ] || return 0
  awk -v k="$2" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { if (v != "") print v }' "$1"
}

# task_applies <ship-task>: 0 applies, 1 not. An absent kind counts as ship,
# as bin/fm-teardown.sh and bin/fm-fleet-snapshot.sh also read it. Exits 2 for
# a task with no metadata.
task_applies() {
  local meta="$STATE/$1.meta" kind
  [ -f "$meta" ] || die "no metadata for task $1"
  [ -r "$meta" ] || die "cannot read metadata for task $1 ($meta)"
  kind=$(meta_get "$meta" kind)
  [ -z "$kind" ] || [ "$kind" = ship ]
}

lane_of() {
  local meta="$STATE/$1.meta" harness model
  [ -f "$meta" ] || { printf 'error: no metadata for task %s\n' "$1" >&2; return 2; }
  [ -r "$meta" ] || { printf 'error: cannot read metadata for task %s (%s)\n' "$1" "$meta" >&2; return 2; }
  harness=$(meta_get "$meta" harness)
  model=$(meta_get "$meta" model)
  [ -n "$harness" ] || { printf 'error: task %s records no harness, so its lane is unknown\n' "$1" >&2; return 2; }
  model=${model:-default}
  case "$harness$model" in
    *[[:space:]]*)
      printf 'error: task %s records whitespace in its harness or model metadata\n' "$1" >&2
      return 2
      ;;
  esac
  printf '%s/%s\n' "$harness" "$model"
}

# model_family <model>: the model's family token, so alias spellings of one
# model compare equal: lowercase, drop any provider path (`anthropic/`), drop a
# leading routing prefix (`cursor-`) and `claude-`, then keep the leading run
# of letters (`claude-opus-5-5` and `opus` are both `opus`; `gpt-5.1-codex` is
# `gpt`; `cursor-grok-4.5-high` is `grok`). A model with no leading letters
# keeps its whole normalized spelling.
model_family() {
  local m fam
  m=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  m=${m##*/}
  m=${m#cursor-}
  m=${m#claude-}
  fam=${m%%[!a-z]*}
  printf '%s\n' "${fam:-$m}"
}

# same_lane <impl-lane> <rev-lane>: a lane is harness/model; a recorded
# `default` model names no distinct model, so it never separates two tasks on
# the same harness, and the same model family never separates them either.
same_lane() {
  local a=$1 b=$2 ma mb
  [ "$a" = "$b" ] && return 0
  ma=${a#*/} mb=${b#*/}
  if [ "${a%%/*}" = "${b%%/*}" ]; then
    { [ "$ma" = default ] || [ "$mb" = default ]; } && return 0
  fi
  [ "$ma" != default ] && [ "$mb" != default ] &&
    [ "$(model_family "$ma")" = "$(model_family "$mb")" ]
}

# with_record_lock <ship-task> <command...>: run the command while holding a
# per-ship mkdir lock, so the round-count check and the append are atomic
# across concurrent records. A lock older than 60 seconds is stale and removed.
with_record_lock() {
  local lock tries=0 rc
  lock="$(record_file "$1").lock"
  shift
  until mkdir "$lock" 2>/dev/null; do
    if [ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
      rmdir "$lock" 2>/dev/null || true
      continue
    fi
    tries=$((tries + 1))
    [ "$tries" -le 100 ] || die "review-loop record for $1 is locked by another record ($lock)"
    sleep 0.1
  done
  trap 'rmdir "$lock" 2>/dev/null || true' EXIT
  "$@"
  rc=$?
  rmdir "$lock" 2>/dev/null || true
  trap - EXIT
  return "$rc"
}

cmd_header_template() {
  cat <<'TEMPLATE'
verdict: <ship | ship-with-changes | rethink | inconclusive>
reviewed-head: <full 40- or 64-hex commit sha you reviewed>
coverage: <complete | incomplete>
findings: critical=<N> high=<N> medium=<N> low=<N>
TEMPLATE
  cat <<'RULES'

These four lines are the first lines of the report, each exactly once, followed by one blank line before any other content.
verdict uses only those four words; a zero-finding pass whose checkable claims you did not all measure is inconclusive.
reviewed-head is the full sha of the commit you diffed, not a branch name or abbreviation.
coverage is complete only when you reviewed the whole diff; otherwise incomplete.
findings counts every finding by severity, with each of the four severities given once, including zeros.
RULES
}

record_file() {
  printf '%s/%s.review-loop\n' "$STATE" "$1"
}

used_file() {
  printf '%s/%s.review-loop-used\n' "$STATE" "$1"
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

# check_reviewer_unused <review-task> <ship-task>: refuse if <review-task> has
# already recorded a round for any ship task, including one whose own record was
# removed by its cleanup.
check_reviewer_unused() {
  local review=$1 ship=$2 used used_ship other_file other_id line rev
  used=$(used_file "$review")
  if [ -e "$used" ] || [ -L "$used" ]; then
    [ -f "$used" ] || die "$used: review-loop use record is not a regular file"
    [ -r "$used" ] || die "$used: review-loop use record is not readable"
    used_ship=''
    while IFS= read -r line || [ -n "$line" ]; do
      used_ship=$(field "$line" ship)
      [ -z "$used_ship" ] || break
    done < "$used"
    die "review task $review was already used for a review${used_ship:+ of task $used_ship}; a review task reviews only one ship task"
  fi
  [ -d "$STATE" ] || return 0
  while IFS= read -r -d '' other_file; do
    [ -f "$other_file" ] || die "$other_file: review-loop record is not a regular file"
    [ -r "$other_file" ] || die "$other_file: review-loop record is not readable"
    other_id=${other_file##*/}
    other_id=${other_id%.review-loop}
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        'round '*)
          rev=$(field "$line" reviewer)
          if [ "$rev" = "$review" ]; then
            if [ "$other_id" = "$ship" ]; then
              die "review task $review is already recorded for $ship"
            else
              die "review task $review is already recorded for another task ($other_id)"
            fi
          fi
          ;;
      esac
    done < "$other_file"
  done < <(find "$STATE" -maxdepth 1 -name '*.review-loop' -print0 2>/dev/null)
}

# Loads ROUNDS (assessed), ENTRIES, LAST_STATUS (''|clean|findings|incomplete|inconclusive),
# LAST_HEAD, LAST_OPEN, FINDINGS_HEADS.
read_record() {
  local file line critical high medium low value clean_val cov_val verdict_val head_val rev_val open_val
  file=$(record_file "$1")
  ROUNDS=0 ENTRIES=0 LAST_STATUS='' LAST_HEAD='' LAST_OPEN=0 FINDINGS_HEADS=' '
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    return 0
  fi
  [ -f "$file" ] || die "$file: review-loop record for task $1 is not a regular file"
  [ -r "$file" ] || die "$file: review-loop record for task $1 is not readable"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      'round '*)
        critical=$(field "$line" critical)
        high=$(field "$line" high)
        medium=$(field "$line" medium)
        low=$(field "$line" low)
        for value in "$critical" "$high" "$medium" "$low"; do
          [[ "$value" =~ ^(0|[1-9][0-9]*)$ ]] ||
            die "$file: the round line for task $1 lacks a numeric critical, high, medium, or low count: $line"
        done
        clean_val=$(field "$line" clean)
        [ "$clean_val" = 0 ] || [ "$clean_val" = 1 ] ||
          die "$file: the round line for task $1 has invalid clean='$clean_val': $line"
        cov_val=$(field "$line" coverage)
        case "$cov_val" in
          complete | incomplete) ;;
          *) die "$file: the round line for task $1 has invalid coverage='$cov_val': $line" ;;
        esac
        verdict_val=$(field "$line" verdict)
        case "$verdict_val" in
          ship | ship-with-changes | rethink | inconclusive) ;;
          *) die "$file: the round line for task $1 has invalid verdict='$verdict_val': $line" ;;
        esac
        head_val=$(field "$line" head)
        valid_head "$head_val" ||
          die "$file: the round line for task $1 has invalid head='$head_val': $line"
        rev_val=$(field "$line" reviewer)
        [ -n "$rev_val" ] ||
          die "$file: the round line for task $1 lacks a reviewer: $line"
        open_val=$((critical + high + medium))
        if [ "$clean_val" = 1 ]; then
          if [ "$open_val" -ne 0 ] || [ "$cov_val" != complete ] ||
            { [ "$verdict_val" != ship ] && [ "$verdict_val" != ship-with-changes ]; }; then
            die "$file: inconsistent clean=1 round line for task $1: $line"
          fi
        fi
        ENTRIES=$((ENTRIES + 1))
        LAST_HEAD=$head_val
        LAST_OPEN=$open_val
        if [ "$cov_val" = incomplete ]; then
          LAST_STATUS=incomplete
        elif [ "$verdict_val" = inconclusive ]; then
          LAST_STATUS=inconclusive
        else
          ROUNDS=$((ROUNDS + 1))
          if [ "$clean_val" = 1 ]; then
            LAST_STATUS=clean
          else
            LAST_STATUS=findings
            FINDINGS_HEADS="$FINDINGS_HEADS$head_val "
          fi
        fi
        ;;
    esac
  done < "$file"
}

next_step() {
  if [ "$ROUNDS" -eq 0 ] || [ "$LAST_STATUS" = incomplete ] || [ "$LAST_STATUS" = inconclusive ]; then
    echo review
  elif [ "$LAST_STATUS" = clean ] || [ "$ROUNDS" -ge "$MAX_ROUNDS" ]; then
    echo devops
  else
    echo fix
  fi
}

# header_value <report> <key>: value of the single `key:` line in the leading
# header block (before the first blank line), trimmed. Exits 3 on duplicate key.
header_value() {
  awk -v k="$2" '
    { line = $0; sub(/\r$/, "", line) }
    line == "" { exit }
    index(line, k ":") == 1 {
      count++
      if (count > 1) exit 3
      v = substr(line, length(k) + 2)
      gsub(/^[ \t]+|[ \t]+$/, "", v)
    }
    END {
      if (count > 1) exit 3
      if (count == 1) print v
    }
  ' "$1"
}

# append_round <ship> <review> <lane> <head> <verdict> <coverage> <critical>
# <high> <medium> <low> <clean> <report>: the reuse, cap, and repeated-head
# checks plus the append; cmd_record runs it under with_record_lock.
append_round() {
  local ship=$1 review=$2 rev_lane=$3 head=$4 verdict=$5 coverage=$6
  local critical=$7 high=$8 medium=$9 low=${10} clean=${11} report=${12} file
  check_reviewer_unused "$review" "$ship"
  read_record "$ship"
  [ "$ROUNDS" -lt "$MAX_ROUNDS" ] || die "task $ship already has the $MAX_ROUNDS-round maximum recorded; no further round is recorded"
  if [[ "$FINDINGS_HEADS" == *" $head "* ]]; then
    die "$report: reviewed-head $head already had findings in an earlier round; commit a fix before recording the next review round"
  fi
  file=$(record_file "$ship")
  printf 'round n=%s reviewer=%s lane=%s head=%s verdict=%s coverage=%s critical=%s high=%s medium=%s low=%s clean=%s at=%s\n' \
    "$((ENTRIES + 1))" "$review" "$rev_lane" "$head" "$verdict" "$coverage" \
    "$critical" "$high" "$medium" "$low" "$clean" "$(date +%s)" >> "$file" ||
    die "cannot append to $file"
  printf 'ship=%s at=%s\n' "$ship" "$(date +%s)" > "$(used_file "$review")" ||
    die "cannot record review task $review as used at $(used_file "$review")"
}

cmd_record() {
  local ship=$1 review=$2 report impl_lane rev_lane verdict head coverage findings
  local rev_kind ship_project rev_project ship_wt repo
  local critical='' high='' medium='' low='' word key value open clean file
  fm_pr_task_id_valid "$ship" || die "invalid ship task id '$ship'"
  fm_pr_task_id_valid "$review" || die "invalid review task id '$review'"
  [ "$ship" != "$review" ] || die "the reviewer must be a separate task from the implementor"
  task_applies "$ship" || die "task $ship is not a ship task; the review loop applies only to ship tasks"
  [ -f "$STATE/$review.meta" ] || die "no metadata for review task $review; record before its cleanup"
  [ -r "$STATE/$review.meta" ] || die "cannot read metadata for review task $review ($STATE/$review.meta)"
  rev_kind=$(meta_get "$STATE/$review.meta" kind)
  [ "$rev_kind" = scout ] || die "review task $review must record kind=scout, got '${rev_kind:-missing}'"
  ship_project=$(meta_get "$STATE/$ship.meta" project)
  rev_project=$(meta_get "$STATE/$review.meta" project)
  [ -n "$ship_project" ] || die "task $ship records no project"
  [ -n "$rev_project" ] || die "review task $review records no project"
  ship_project=$(norm_path "$ship_project")
  rev_project=$(norm_path "$rev_project")
  [ "$ship_project" = "$rev_project" ] ||
    die "review task $review is for project $rev_project, not $ship's project $ship_project"
  impl_lane=$(lane_of "$ship") || exit 2
  rev_lane=$(lane_of "$review") || exit 2
  if same_lane "$impl_lane" "$rev_lane"; then
    die "reviewer lane $rev_lane is not independent of the implementor's lane $impl_lane; dispatch the review on a different harness and model"
  fi
  report="$DATA/$review/report.md"
  [ -f "$report" ] || die "review report $report does not exist"
  [ -r "$report" ] || die "review report $report is not readable"
  verdict=$(header_value "$report" verdict) || die "$report: duplicate verdict header"
  head=$(header_value "$report" reviewed-head) || die "$report: duplicate reviewed-head header"
  coverage=$(header_value "$report" coverage) || die "$report: duplicate coverage header"
  findings=$(header_value "$report" findings) || die "$report: duplicate findings header"
  case "$verdict" in
    ship | ship-with-changes | rethink | inconclusive) ;;
    *) die "$report: verdict must be ship, ship-with-changes, rethink, or inconclusive, got '${verdict:-missing}'" ;;
  esac
  valid_head "$head" || die "$report: reviewed-head must be the full commit reviewed, got '${head:-missing}'"
  ship_wt=$(meta_get "$STATE/$ship.meta" worktree)
  repo=''
  if [ -n "$ship_wt" ] && git -C "$ship_wt" rev-parse --git-dir >/dev/null 2>&1; then
    repo=$ship_wt
  elif [ -n "$ship_project" ] && git -C "$ship_project" rev-parse --git-dir >/dev/null 2>&1; then
    repo=$ship_project
  fi
  if [ -n "$repo" ]; then
    git -C "$repo" cat-file -e "${head}^{commit}" 2>/dev/null ||
      die "$report: reviewed-head $head is not a commit in $repo"
  fi
  case "$coverage" in
    complete | incomplete) ;;
    *) die "$report: coverage must be complete or incomplete, got '${coverage:-missing}'" ;;
  esac
  for word in $findings; do
    key=${word%%=*} value=${word#*=}
    [[ "$word" == *=* && "$value" =~ ^(0|[1-9][0-9]*)$ ]] || die "$report: malformed findings entry '$word'"
    case "$key" in
      critical) [ -z "$critical" ] || die "$report: duplicate findings severity '$key'"; critical=$value ;;
      high) [ -z "$high" ] || die "$report: duplicate findings severity '$key'"; high=$value ;;
      medium) [ -z "$medium" ] || die "$report: duplicate findings severity '$key'"; medium=$value ;;
      low) [ -z "$low" ] || die "$report: duplicate findings severity '$key'"; low=$value ;;
      *) die "$report: unknown findings severity '$key'" ;;
    esac
  done
  [ -n "$critical" ] && [ -n "$high" ] && [ -n "$medium" ] && [ -n "$low" ] ||
    die "$report: findings must give critical=N high=N medium=N low=N"
  open=$((critical + high + medium))
  clean=0
  if [ "$coverage" = complete ] && { [ "$verdict" = ship ] || [ "$verdict" = ship-with-changes ]; } &&
    [ "$open" -eq 0 ]; then
    clean=1
  fi
  with_record_lock "$ship" append_round "$ship" "$review" "$rev_lane" "$head" "$verdict" \
    "$coverage" "$critical" "$high" "$medium" "$low" "$clean" "$report" || exit $?
  read_record "$ship"
  if [ "$LAST_STATUS" = incomplete ] || [ "$LAST_STATUS" = inconclusive ]; then
    printf 'recorded uncounted %s review for %s (rounds=%s/%s, open medium+=%s), next=%s\n' \
      "$LAST_STATUS" "$ship" "$ROUNDS" "$MAX_ROUNDS" "$open" "$(next_step)"
  else
    printf 'recorded round %s for %s: %s (open medium+=%s), next=%s\n' \
      "$ROUNDS" "$ship" "$LAST_STATUS" "$open" "$(next_step)"
  fi
}

cmd_status() {
  local ship=$1 last
  fm_pr_task_id_valid "$ship" || die "invalid ship task id '$ship'"
  if ! task_applies "$ship"; then
    printf 'review_loop=off rounds=0 max=%s last=none last_head=none open=0 next=off\n' "$MAX_ROUNDS"
    return 0
  fi
  read_record "$ship"
  last=${LAST_STATUS:-none}
  printf 'review_loop=on rounds=%s max=%s last=%s last_head=%s open=%s next=%s\n' \
    "$ROUNDS" "$MAX_ROUNDS" "$last" "${LAST_HEAD:-none}" "$LAST_OPEN" "$(next_step)"
}

cmd_gate() {
  local ship=$1
  fm_pr_task_id_valid "$ship" || die "invalid ship task id '$ship'"
  task_applies "$ship" || return 0
  read_record "$ship"
  case "$(next_step)" in
    devops) return 0 ;;
    review)
      if [ "$ENTRIES" -eq 0 ]; then
        printf 'error: task %s has no independent review round recorded; every ship task needs one before landing (bin/fm-review-loop.sh record)\n' "$ship" >&2
      else
        printf 'error: task %s last review was %s (assessed rounds=%s/%s); next step: run another independent review\n' \
          "$ship" "$LAST_STATUS" "$ROUNDS" "$MAX_ROUNDS" >&2
      fi
      ;;
    *)
      printf 'error: task %s review round %s left medium or higher findings or a rethink verdict; next step: the same implementor fixes, then another review\n' \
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
  record)
    [ "$#" -eq 2 ] || die "usage: fm-review-loop.sh record <ship-task> <review-task>"
    cmd_record "$1" "$2"
    ;;
  header-template)
    [ "$#" -eq 0 ] || die "usage: fm-review-loop.sh header-template"
    cmd_header_template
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
