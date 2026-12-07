#!/usr/bin/env bash
# The per-project independent review loop: config selection, lane
# independence, report validation, the round cap, waivers, and the gate.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-review-loop)
HEAD_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

make_home() {
  H="$TMP_ROOT/$1"
  mkdir -p "$H/state" "$H/data" "$H/config"
  printf 'kind=ship\nproject=/projects/app\nharness=opencode\nmodel=deepseek-v4\n' > "$H/state/ship.meta"
}

rl() {
  FM_ROOT_OVERRIDE="$H" FM_HOME="$H" bash "$ROOT/bin/fm-review-loop.sh" "$@"
}

# review <id> <harness> <model> <verdict> <coverage> <findings> [recounts]
review() {
  printf 'kind=scout\nproject=/projects/app\nharness=%s\nmodel=%s\n' "$2" "$3" > "$H/state/$1.meta"
  mkdir -p "$H/data/$1"
  {
    printf 'verdict: %s\nreviewed-head: %s\ncoverage: %s\nfindings: %s\n' "$4" "$HEAD_A" "$5" "$6"
    [ -z "${7-}" ] || printf 'recounts: %s\n' "$7"
    printf '\n# Review\n'
  } > "$H/data/$1/report.md"
}

test_absent_config_is_off() {
  make_home off
  rl applies ship && fail 'loop applied without config/review-loop'
  rl gate ship || fail 'gate refused with the loop off'
  [ "$(rl status ship)" = 'review_loop=off rounds=0 max=3 block=medium last=none last_head=none waived=0 next=off' ] ||
    fail "unexpected off status: $(rl status ship)"
  pass 'an absent config/review-loop leaves the loop off and the gate open'
}

test_selection_and_malformed_config() {
  make_home select
  : > "$H/config/review-loop"
  rl applies ship || fail 'empty config did not select every project'
  printf 'projects other\n' > "$H/config/review-loop"
  rl applies ship && fail 'a project not named was selected'
  rl gate ship || fail 'gate refused an unselected project'
  printf 'projects other app\n' > "$H/config/review-loop"
  rl applies ship || fail 'a named project was not selected'
  printf 'kind=scout\nproject=/projects/app\nharness=x\n' > "$H/state/scout.meta"
  rl applies scout && fail 'a scout task was selected'
  local rc=0
  printf 'max_rounds 0\n' > "$H/config/review-loop"
  rl gate ship 2>/dev/null || rc=$?
  [ "$rc" = 2 ] || fail "malformed max_rounds did not error (rc=$rc)"
  rc=0
  printf 'bogus 1\n' > "$H/config/review-loop"
  rl gate ship 2>/dev/null || rc=$?
  [ "$rc" = 2 ] || fail "unknown key did not error (rc=$rc)"
  pass 'projects selects ship tasks by name, and a malformed file errors instead of defaulting'
}

test_same_lane_reviewer_refused() {
  make_home lane
  : > "$H/config/review-loop"
  review r1 opencode deepseek-v4 ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r1 2>/dev/null && fail 'same harness and model was accepted'
  review r2 claude deepseek-v4 ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r2 2>/dev/null && fail 'same model under another harness was accepted'
  rl record ship ship 2>/dev/null && fail 'the implementor was accepted as its own reviewer'
  review r3 claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r3 >/dev/null || fail 'a different lane was refused'
  pass 'a reviewer on the implementor lane, or the same model, is refused'
}

test_malformed_report_refused() {
  make_home report
  : > "$H/config/review-loop"
  review r1 claude opus ship complete 'critical=0 high=0 medium=0'
  rl record ship r1 2>/dev/null && fail 'missing low count was accepted'
  review r2 claude opus maybe complete 'critical=0 high=0 medium=0 low=0' 1
  rl record ship r2 2>/dev/null && fail 'unknown verdict was accepted'
  [ ! -e "$H/data/ship/review-loop.log" ] || fail 'a refused report recorded a round'
  pass 'a report without the full header records no round'
}

test_clean_rules_and_gate() {
  make_home clean
  : > "$H/config/review-loop"
  rl gate ship 2>/dev/null && fail 'gate passed with no round'
  review r1 claude opus ship complete 'critical=0 high=0 medium=0 low=0'
  rl record ship r1 >/dev/null || fail 'zero-finding round was not recorded'
  rl gate ship 2>/dev/null && fail 'a zero-finding review without recounts counted as clean'
  review r2 claude opus ship incomplete 'critical=0 high=0 medium=0 low=2'
  rl record ship r2 >/dev/null || fail 'incomplete round was not recorded'
  rl gate ship 2>/dev/null && fail 'an incomplete review counted as clean'
  review r3 claude opus ship-with-changes complete 'critical=0 high=0 medium=0 low=2'
  rl record ship r3 >/dev/null || fail 'clean round was not recorded'
  rl gate ship || fail 'gate refused a clean last round'
  case "$(rl status ship)" in
    *'rounds=3 '*'last=clean '*"last_head=$HEAD_A "*'next=devops') ;;
    *) fail "unexpected status after clean round: $(rl status ship)" ;;
  esac
  pass 'only a complete review with no blocking findings and some evidence opens the gate'
}

test_cap_and_waiver() {
  make_home cap
  printf 'max_rounds 2\nblock_severity high\n' > "$H/config/review-loop"
  review r1 claude opus rethink complete 'critical=0 high=1 medium=3 low=0'
  rl record ship r1 >/dev/null || fail 'round 1 not recorded'
  [ "$(rl status ship | sed 's/.*next=//')" = fix ] || fail 'blocking round did not ask for a fix'
  review r2 claude opus ship complete 'critical=1 high=0 medium=0 low=0'
  rl record ship r2 >/dev/null || fail 'round 2 not recorded'
  [ "$(rl status ship | sed 's/.*next=//')" = cap-reached ] || fail 'cap was not reached'
  review r3 claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r3 2>/dev/null && fail 'a round beyond the cap was recorded'
  rl gate ship 2>/dev/null && fail 'gate passed at the cap with blocking findings'
  : > "$H/state/.afk"
  rl waive ship --reason 'land it' 2>/dev/null && fail 'waiver accepted while away'
  rm -f "$H/state/.afk"
  rl waive ship 2>/dev/null && fail 'waiver accepted without captain words'
  rl waive ship --reason 'land it as is' >/dev/null || fail 'waiver refused'
  rl gate ship || fail 'gate refused a waived last round'
  pass 'the round cap stops recording, and only a present-captain waiver opens the gate'
}

test_medium_blocks_by_default() {
  make_home medium
  : > "$H/config/review-loop"
  review r1 claude opus ship complete 'critical=0 high=0 medium=1 low=0'
  rl record ship r1 >/dev/null || fail 'round not recorded'
  rl gate ship 2>/dev/null && fail 'a medium finding did not block by default'
  rl record ship r1 2>/dev/null && fail 'the same review task was recorded twice'
  pass 'a medium finding keeps the loop going by default'
}

fm_test_run test_absent_config_is_off test_selection_and_malformed_config \
  test_same_lane_reviewer_refused test_malformed_report_refused \
  test_clean_rules_and_gate test_cap_and_waiver test_medium_blocks_by_default
