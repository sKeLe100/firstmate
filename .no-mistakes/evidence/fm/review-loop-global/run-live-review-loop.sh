#!/usr/bin/env bash
# Live product driver for the always-on independent review loop.
# Runs the real bin/*.sh entrypoints against disposable homes under $TMPBASE.
# Evidence only: never writes into the source worktree.
set -u
set -o pipefail
ROOT=${ROOT:?set ROOT to the gate worktree}
EVID=${EVID:?set EVID to the evidence directory}
OUT="$EVID/live-review-loop-transcript.log"
TMPBASE=$(mktemp -d "${TMPDIR:-/tmp}/rl-live.XXXXXX") || exit 1
cleanup() { rm -rf "$TMPBASE"; }
trap cleanup EXIT INT TERM

PASS=0
FAILS=0
say() { printf '%s\n' "$*" | tee -a "$OUT" >&2; }
pass() { PASS=$((PASS + 1)); say "PASS: $*"; }
fail() { FAILS=$((FAILS + 1)); say "FAIL: $*"; }

# run_show <label> <command...>: run a command, echo its output and rc.
run_show() {
  local label=$1 rc
  shift
  say "--- $label: $*"
  "$@" 2>&1 | sed 's/^/    /' | tee -a "$OUT" >&2
  rc=${PIPESTATUS[0]}
  say "    rc=$rc"
  return "$rc"
}

new_home() {
  local d="$TMPBASE/home.$1"
  mkdir -p "$d/state" "$d/data" "$d/config"
  printf '%s\n' "$d"
}

rl() {
  local home=$1
  shift
  FM_ROOT_OVERRIDE="$home" FM_HOME="$home" bash "$ROOT/bin/fm-review-loop.sh" "$@"
}

ship_meta() {  # <home> <id> <harness> <model> [extra lines...]
  local home=$1 id=$2 harness=$3 model=$4
  shift 4
  {
    printf 'kind=ship\nproject=/projects/app\nharness=%s\nmodel=%s\n' "$harness" "$model"
    [ "$#" -eq 0 ] || printf '%s\n' "$@"
  } > "$home/state/$id.meta"
}

review_meta() {  # <home> <id> <harness> <model>
  printf 'kind=scout\nproject=/projects/app\nharness=%s\nmodel=%s\n' "$3" "$4" \
    > "$1/state/$2.meta"
}

review_report() {  # <home> <id> <verdict> <coverage> <findings> [head]
  local home=$1 id=$2 head=${6:-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}
  mkdir -p "$home/data/$id"
  printf 'verdict: %s\nreviewed-head: %s\ncoverage: %s\nfindings: %s\n\n# Review\n' \
    "$3" "$head" "$4" "$5" > "$home/data/$id/report.md"
}

seed_clean_review() {  # <home> <ship> <review-id> [harness] [model] [head]
  local home=$1 ship=$2 rid=$3 harness=${4:-claude} model=${5:-opus}
  local head=${6:-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}
  review_meta "$home" "$rid" "$harness" "$model"
  review_report "$home" "$rid" ship complete 'critical=0 high=0 medium=0 low=1' "$head"
}

: > "$OUT"
say "=== live review-loop validation: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
say "worktree=$ROOT"
git -C "$ROOT" rev-parse --short HEAD | sed 's/^/head=/'

say ""
say "=== S1: every ship task is gated with no configuration and no opt-out"
H=$(new_home always-on)
ship_meta "$H" ship opencode deepseek-v4
out=$(rl "$H" status ship 2>&1) && pass "status with no config file: $out" || fail "status failed: $out"
if rl "$H" gate ship >"$TMPBASE/s1-gate.out" 2>&1; then
  fail "gate passed a ship task with no review round"
else
  pass "gate refused an unreviewed ship task: $(cat "$TMPBASE/s1-gate.out")"
fi
mkdir -p "$H/config"
printf 'off\n' > "$H/config/review-loop"
out=$(rl "$H" status ship 2>&1)
case "$out" in
  *'review_loop=on'*) pass "a config/review-loop opt-out file has no effect: $out" ;;
  *) fail "a config/review-loop opt-out disabled the loop: $out" ;;
esac
rl "$H" gate ship >/dev/null 2>&1 && fail "an opt-out file opened the gate" || pass "the gate still refuses with an opt-out file present"
printf 'kind=scout\nproject=/projects/app\nharness=claude\nmodel=opus\n' > "$H/state/scout.meta"
rl "$H" gate scout >/dev/null 2>&1 && pass "a scout task is not gated" || fail "gate refused a scout task"
out=$(rl "$H" status scout 2>&1)
case "$out" in *'review_loop=off'*) pass "scout status is review_loop=off: $out" ;; *) fail "scout status selected the loop: $out" ;; esac
seed_clean_review "$H" ship r-clean
run_show "S1 record clean independent review" rl "$H" record ship r-clean
out=$(rl "$H" status ship 2>&1)
case "$out" in
  *'rounds=1 '*'last=clean '*'next=devops'*) pass "clean review reaches devops: $out" ;;
  *) fail "clean review did not reach devops: $out" ;;
esac
rl "$H" gate ship >/dev/null 2>&1 && pass "the gate opens after a clean independent review" || fail "the gate stayed closed after a clean review"

say ""
say "=== S2: reviewer lane independence, including aliases and Cursor routing"
# capture the diagnostic while keeping the exit status
lane_case_diag() {  # same args; one shared implementation with output captured
  local name=$1 ih=$2 im=$3 rh=$4 rm=$5 want=$6 home out rc
  home=$(new_home "lane.$name")
  ship_meta "$home" ship "$ih" "$im"
  review_meta "$home" reviewer "$rh" "$rm"
  review_report "$home" reviewer ship complete 'critical=0 high=0 medium=0 low=0'
  out=$(FM_ROOT_OVERRIDE="$home" FM_HOME="$home" bash "$ROOT/bin/fm-review-loop.sh" record ship reviewer 2>&1)
  rc=$?
  if [ "$want" = refused ]; then
    if [ "$rc" -eq 0 ]; then
      fail "$name: $rh/$rm was accepted as independent of $ih/$im"
    else
      pass "$name: $rh/$rm refused against $ih/$im: $out"
    fi
  else
    if [ "$rc" -ne 0 ]; then
      fail "$name: $rh/$rm was refused against $ih/$im: $out"
    else
      pass "$name: $rh/$rm accepted as independent of $ih/$im: $out"
    fi
  fi
}
lane_case_diag same-harness-model opencode deepseek-v4 opencode deepseek-v4 refused
lane_case_diag same-model-other-harness opencode deepseek-v4 claude deepseek-v4 refused
lane_case_diag default-model-same-harness claude default claude opus refused
lane_case_diag opus-alias claude opus claude claude-opus-5-5 refused
lane_case_diag provider-prefixed-opus claude opus pi anthropic/Claude-Opus-5-5 refused
lane_case_diag cursor-routed-grok grok grok-4.7-build-fast cursor cursor-grok-4.5-high refused
lane_case_diag distinct-lane opencode deepseek-v4 claude opus accepted
lane_case_diag distinct-family-same-harness opencode deepseek-v4 opencode kimi-k2 accepted

say ""
say "=== S3: reviewer brief header round-trips through the real record command"
H=$(new_home brief)
ship_meta "$H" ship opencode deepseek-v4
FM_HOME="$H" bash "$ROOT/bin/fm-brief.sh" brief-review firstmate --scout --review-loop \
  >"$TMPBASE/s3-brief.out" 2>&1
rc=$?
BRIEF="$H/data/brief-review/brief.md"
if [ "$rc" -eq 0 ] && [ -f "$BRIEF" ]; then
  pass "fm-brief --scout --review-loop scaffolded the reviewer brief"
else
  fail "fm-brief --scout --review-loop failed rc=$rc: $(cat "$TMPBASE/s3-brief.out")"
fi
grep -F 'Perspective: independent-reviewer' "$BRIEF" >/dev/null \
  && pass "the reviewer brief selects the independent-reviewer perspective" \
  || fail "the reviewer brief lacks the independent-reviewer perspective"
grep -F 'reviewed-head:' "$BRIEF" >/dev/null \
  && pass "the reviewer brief carries the required reviewed-head header" \
  || fail "the reviewer brief lacks the required header"
# Extract the ```text header block and fill its placeholders.
awk '
  /This is an independent review-loop round/ { armed = 1; next }
  armed && /^```text$/ { copy = 1; next }
  copy && /^```$/ { exit }
  copy { print }
' "$BRIEF" | sed \
  -e 's/^verdict: .*/verdict: ship/' \
  -e 's/^reviewed-head: .*/reviewed-head: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' \
  -e 's/^coverage: .*/coverage: complete/' \
  -e 's/^findings: .*/findings: critical=0 high=0 medium=0 low=2/' \
  > "$TMPBASE/s3-report.md"
printf '\n# Review body\n' >> "$TMPBASE/s3-report.md"
review_meta "$H" brief-review claude opus
mkdir -p "$H/data/brief-review"
cp "$TMPBASE/s3-report.md" "$H/data/brief-review/report.md"
head -4 "$H/data/brief-review/report.md" | sed 's/^/    brief header: /' | tee -a "$OUT" >&2
out=$(rl "$H" record ship brief-review 2>&1) && pass "a report filled from the brief header records: $out" \
  || fail "a report filled from the brief header was refused: $out"
rl "$H" gate ship >/dev/null 2>&1 && pass "the templated clean round opens the gate" || fail "the templated round did not open the gate"
# Adversarial: a duplicated header key must record no round.
cp "$H/data/brief-review/report.md" "$H/data/brief-review/report.good"
printf 'verdict: ship\n' > "$H/data/brief-review/report.md"
cat "$H/data/brief-review/report.good" >> "$H/data/brief-review/report.md"
rm -f "$H/state/ship.review-loop"
out=$(rl "$H" record ship brief-review 2>&1) && fail "a duplicate verdict header was accepted: $out" \
  || pass "a duplicate header key is refused: $out"
[ ! -e "$H/state/ship.review-loop" ] && pass "the refused duplicate header recorded no round" \
  || fail "the refused duplicate header still recorded a round"

say ""
say "=== S4: medium findings, the 3-round cap, and incomplete reviews"
H=$(new_home rounds)
ship_meta "$H" ship opencode deepseek-v4
for n in 1 2 3; do
  case "$n" in
    1) head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; findings='critical=0 high=0 medium=1 low=0'; verdict=ship ;;
    2) head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; findings='critical=0 high=2 medium=0 low=0'; verdict=rethink ;;
    3) head=cccccccccccccccccccccccccccccccccccccccc; findings='critical=1 high=0 medium=1 low=0'; verdict=ship ;;
  esac
  review_meta "$H" "r$n" claude opus
  review_report "$H" "r$n" "$verdict" complete "$findings" "$head"
  out=$(rl "$H" record ship "r$n" 2>&1) && pass "round $n recorded: $out" || fail "round $n refused: $out"
  out=$(rl "$H" status ship 2>&1)
  say "    after round $n: $out"
  if [ "$n" -lt 3 ]; then
    rl "$H" gate ship >/dev/null 2>&1 && fail "round $n with findings opened the gate" || pass "round $n with findings keeps the gate closed"
    case "$out" in *'next=fix'*) pass "round $n asks the same implementor to fix" ;; *) fail "round $n did not ask for a fix: $out" ;; esac
  fi
done
case "$out" in
  *'rounds=3 '*'last=findings '*'open=2 next=devops'*) pass "the 3-round cap proceeds to devops with open findings: $out" ;;
  *) fail "the 3-round cap status was wrong: $out" ;;
esac
rl "$H" gate ship >/dev/null 2>&1 && pass "the gate passes at the 3-round cap" || fail "the gate refused at the 3-round cap"
review_meta "$H" r4 claude opus
review_report "$H" r4 ship complete 'critical=0 high=0 medium=0 low=0' dddddddddddddddddddddddddddddddddddddddd
out=$(rl "$H" record ship r4 2>&1) && fail "a fourth assessed round was accepted: $out" || pass "a fourth assessed round is refused at the cap: $out"
# Incomplete and inconclusive reviews never count or open the gate.
H=$(new_home incomplete)
ship_meta "$H" ship opencode deepseek-v4
review_meta "$H" i1 claude opus
review_report "$H" i1 inconclusive complete 'critical=0 high=0 medium=0 low=0' aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
out=$(rl "$H" record ship i1 2>&1) && pass "an inconclusive review is recorded: $out" || fail "inconclusive review refused: $out"
review_meta "$H" i2 claude opus
review_report "$H" i2 ship incomplete 'critical=0 high=0 medium=0 low=0' bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
out=$(rl "$H" record ship i2 2>&1) && pass "an incomplete review is recorded: $out" || fail "incomplete review refused: $out"
out=$(rl "$H" status ship 2>&1)
case "$out" in
  *'rounds=0 '*'last=incomplete '*'next=review'*) pass "incomplete and inconclusive reviews do not burn the cap and ask for another review: $out" ;;
  *) fail "incomplete/inconclusive status was wrong: $out" ;;
esac
rl "$H" gate ship >/dev/null 2>&1 && fail "incomplete/inconclusive reviews opened the gate" || pass "incomplete and inconclusive reviews keep the gate closed"

say ""
say "=== S5: real local landing refuses until the loop is clean, then lands"
CASE="$TMPBASE/landing"
PROJ="$CASE/project"
WT="$CASE/worker"
H="$CASE/home"
mkdir -p "$H/state" "$H/data" "$H/config" "$H/bin"
printf '#!/bin/sh\nexit 0\n' > "$H/bin/fm-guard.sh"
chmod +x "$H/bin/fm-guard.sh"
git init -q -b main "$PROJ"
printf '# project\n' > "$PROJ/README.md"
git -C "$PROJ" add README.md
git -C "$PROJ" -c user.name='Live Tests' -c user.email='live@example.invalid' commit -qm initial
git clone --quiet --bare "$PROJ" "$PROJ.origin.git"
git -C "$PROJ" remote add origin "file://$PROJ.origin.git"
git -C "$PROJ" worktree add --quiet -b fm/live-task "$WT"
BASE=$(git -C "$PROJ" rev-parse HEAD)
printf 'approved X\n' > "$WT/approved.txt"
git -C "$WT" add approved.txt
git -C "$WT" -c user.name='Live Tests' -c user.email='live@example.invalid' commit -qm X
X=$(git -C "$WT" rev-parse HEAD)
printf 'kind=ship\nmode=local-only\nbranch=fm/live-task\nproject=%s\nworktree=%s\nspawn_gen=live-1\nharness=opencode\nmodel=deepseek-v4\n' \
  "$PROJ" "$WT" > "$H/state/live-task.meta"
FM_HOME="$H" bash -c '. "$0"; fm_dod_accept_ship_done ship local-only "$1" "$2" "done [at=1790000000]: ready in branch fm/live-task" "$3" live-task "$4"' \
  "$ROOT/bin/fm-dod-lib.sh" "$WT" "$PROJ" "$H/state" "$H/state/live-task.meta" \
  && pass "the local-only done head $X was accepted" \
  || fail "the local-only done head was refused"
land() {
  FM_ROOT_OVERRIDE="$H" FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" \
    bash "$ROOT/bin/fm-merge-local.sh" live-task
}
out=$(land 2>&1)
rc=$?
if [ "$rc" -ne 0 ]; then
  pass "fm-merge-local refused an unreviewed ship: $out"
else
  fail "fm-merge-local landed without a review round: $out"
fi
[ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] && pass "the refusal left main at the pre-landing commit" \
  || fail "the review-loop refusal moved main"
# A report by a reviewer on a genuinely different lane records a clean round.
printf 'kind=scout\nproject=%s\nharness=claude\nmodel=opus\n' "$PROJ" > "$H/state/live-review.meta"
mkdir -p "$H/data/live-review"
printf 'verdict: ship\nreviewed-head: %s\ncoverage: complete\nfindings: critical=0 high=0 medium=0 low=1\n' \
  "$X" > "$H/data/live-review/report.md"
out=$(rl "$H" record live-task live-review 2>&1) && pass "clean independent round recorded: $out" \
  || fail "clean independent round refused: $out"
out=$(rl "$H" status live-task 2>&1)
case "$out" in *'next=devops'*) pass "status advanced to devops: $out" ;; *) fail "status did not advance: $out" ;; esac
out=$(land 2>&1) && pass "fm-merge-local landed the reviewed commit after the clean round" \
  || fail "fm-merge-local still refused after a clean round: $out"
[ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] && pass "landing used the reviewed commit X" \
  || fail "landing did not use the reviewed commit"

say ""
say "=== S6: a reused task id starts clean and cannot reuse its old reviewer"
H=$(new_home reuse)
ship_meta "$H" ship opencode deepseek-v4 spawn_gen=1
seed_clean_review "$H" ship old-review
out=$(rl "$H" record ship old-review 2>&1) && pass "the first instance records a clean round: $out" \
  || fail "the first instance's clean round was refused: $out"
rl "$H" gate ship >/dev/null 2>&1 && pass "the first instance's clean round opens the gate" \
  || fail "the first instance's clean round did not open the gate"
# bin/fm-teardown.sh removes state/<id>.review-loop; the focused teardown test
# below drives the real removal. Do the same file removal here so the CLI can be
# asked what a freshly spawned instance sharing the id sees.
rm -f "$H/state/ship.review-loop"
ship_meta "$H" ship opencode deepseek-v4 spawn_gen=2
out=$(rl "$H" status ship 2>&1)
case "$out" in
  *'rounds=0 '*'last=none '*'next=review'*) pass "a reused id starts with no rounds: $out" ;;
  *) fail "a reused id inherited an earlier round: $out" ;;
esac
rl "$H" gate ship >/dev/null 2>&1 && fail "a reused id inherited an earlier clean round" \
  || pass "a reused id is gated again"
out=$(rl "$H" record ship old-review 2>&1) && fail "the earlier reviewer was accepted for the reused id: $out" \
  || pass "the earlier reviewer is refused while its use marker remains: $out"
[ ! -e "$H/state/ship.review-loop" ] && pass "the refused stale reviewer recorded no round" \
  || fail "the refused stale reviewer still recorded a round"
seed_clean_review "$H" ship fresh-review
out=$(rl "$H" record ship fresh-review 2>&1) && pass "a fresh reviewer records for the reused id: $out" \
  || fail "a fresh reviewer was refused for the reused id: $out"
rl "$H" gate ship >/dev/null 2>&1 && pass "the fresh reviewer opens the loop for the reused id" \
  || fail "the fresh reviewer did not open the loop"

say ""
say "SUMMARY pass=$PASS fail=$FAILS"
if [ "$FAILS" -eq 0 ]; then
  exit 0
else
  exit 1
fi
