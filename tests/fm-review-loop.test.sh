#!/usr/bin/env bash
# The independent review loop every ship task runs: always-on selection, lane
# independence, report validation, the 3-round cap, and the gate.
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

next_of() {
  rl status ship | sed 's/.*next=//'
}

test_every_ship_task_is_gated_without_config() {
  make_home on
  rl gate ship 2>/dev/null && fail 'gate passed a ship task with no review round'
  [ "$(rl status ship)" = 'review_loop=on rounds=0 max=3 last=none last_head=none open=0 next=review' ] ||
    fail "unexpected initial status: $(rl status ship)"
  printf 'kind=scout\nproject=/projects/app\nharness=x\n' > "$H/state/scout.meta"
  rl gate scout || fail 'gate refused a scout task'
  [ "$(rl status scout)" = 'review_loop=off rounds=0 max=3 last=none last_head=none open=0 next=off' ] ||
    fail "a scout task was selected: $(rl status scout)"
  pass 'every ship task is gated with no configuration, and scouts are not'
}

# bin/fm-teardown.sh and bin/fm-fleet-snapshot.sh read an absent kind as ship,
# so the gate must too rather than let such a task land unreviewed.
test_task_without_recorded_kind_is_gated() {
  make_home nokind
  printf 'project=/projects/app\nharness=opencode\nmodel=deepseek-v4\n' > "$H/state/ship.meta"
  [ "$(rl status ship)" = 'review_loop=on rounds=0 max=3 last=none last_head=none open=0 next=review' ] ||
    fail "a task with no recorded kind was not gated: $(rl status ship)"
  rl gate ship 2>/dev/null && fail 'gate passed a task with no recorded kind and no review round'
  review r1 claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r1 >/dev/null || fail 'a review round was refused for a task with no recorded kind'
  rl gate ship || fail 'a clean round did not open the gate for a task with no recorded kind'
  printf 'kind=secondmate\nproject=/projects/app\nharness=opencode\n' > "$H/state/mate.meta"
  rl gate mate || fail 'gate refused a secondmate task'
  [ "$(rl status mate)" = 'review_loop=off rounds=0 max=3 last=none last_head=none open=0 next=off' ] ||
    fail "a secondmate task was selected: $(rl status mate)"
  pass 'a task with no recorded kind is gated as a ship while an explicit non-ship kind is not'
}

test_same_lane_reviewer_refused() {
  make_home lane
  review r1 opencode deepseek-v4 ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r1 2>/dev/null && fail 'same harness and model was accepted'
  review r2 claude deepseek-v4 ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r2 2>/dev/null && fail 'same model under another harness was accepted'
  review r3 opencode default ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r3 2>/dev/null && fail 'the implementor harness default model was accepted'
  rl record ship ship 2>/dev/null && fail 'the implementor was accepted as its own reviewer'
  [ ! -e "$H/state/ship.review-loop" ] || fail 'a refused reviewer recorded a round'
  review r4 claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r4 >/dev/null || fail 'a different lane was refused'
  pass 'a reviewer on the implementor lane, the same model, or its harness default is refused'
}

test_default_model_implementor_against_same_harness() {
  make_home default
  printf 'kind=ship\nproject=/projects/app\nharness=claude\nmodel=default\n' > "$H/state/ship.meta"
  review r1 claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r1 2>/dev/null && fail 'a named model on the default-model implementor harness was accepted'
  review r2 codex default ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r2 >/dev/null || fail 'a default model on another harness was refused'
  pass 'a default-model implementor refuses any reviewer on its own harness'
}

test_malformed_report_refused() {
  make_home report
  review r1 claude opus ship complete 'critical=0 high=0 medium=0'
  rl record ship r1 2>/dev/null && fail 'missing low count was accepted'
  review r2 claude opus maybe complete 'critical=0 high=0 medium=0 low=0' 1
  rl record ship r2 2>/dev/null && fail 'unknown verdict was accepted'
  [ ! -e "$H/state/ship.review-loop" ] || fail 'a refused report recorded a round'
  pass 'a report without the full header records no round'
}

test_clean_rules_and_gate() {
  make_home clean
  review r1 claude opus ship complete 'critical=0 high=0 medium=0 low=0'
  rl record ship r1 >/dev/null || fail 'zero-finding round was not recorded'
  rl gate ship 2>/dev/null && fail 'a zero-finding review without recounts counted as clean'
  [ "$(next_of)" = fix ] || fail 'an evidence-free review did not ask for another round'
  review r2 claude opus ship incomplete 'critical=0 high=0 medium=0 low=2'
  rl record ship r2 >/dev/null || fail 'incomplete round was not recorded'
  rl gate ship 2>/dev/null && fail 'an incomplete review counted as clean'
  review r3 claude opus ship-with-changes complete 'critical=0 high=0 medium=0 low=2'
  rl record ship r3 >/dev/null || fail 'clean round was not recorded'
  rl gate ship || fail 'gate refused a clean last round'
  case "$(rl status ship)" in
    *'rounds=3 '*'last=clean '*"last_head=$HEAD_A "*'open=0 next=devops') ;;
    *) fail "unexpected status after clean round: $(rl status ship)" ;;
  esac
  pass 'only a complete review with no medium+ findings and some evidence counts as clean'
}

test_medium_blocks_and_cap_proceeds() {
  make_home cap
  review r1 claude opus ship complete 'critical=0 high=0 medium=1 low=0'
  rl record ship r1 >/dev/null || fail 'round 1 not recorded'
  rl gate ship 2>/dev/null && fail 'a medium finding did not block'
  [ "$(next_of)" = fix ] || fail 'a medium finding did not ask for a fix'
  rl record ship r1 2>/dev/null && fail 'the same review task was recorded twice'
  review r2 claude opus rethink complete 'critical=0 high=2 medium=0 low=0'
  rl record ship r2 >/dev/null || fail 'round 2 not recorded'
  rl gate ship 2>/dev/null && fail 'round 2 with findings opened the gate'
  review r3 claude opus ship complete 'critical=1 high=0 medium=1 low=0'
  rl record ship r3 >/dev/null || fail 'round 3 not recorded'
  rl gate ship || fail 'the 3-round cap did not let the task proceed'
  case "$(rl status ship)" in
    *'rounds=3 '*'last=findings '*'open=2 next=devops') ;;
    *) fail "cap status did not report the open findings: $(rl status ship)" ;;
  esac
  review r4 claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r4 2>/dev/null && fail 'a fourth round was recorded'
  pass 'medium findings keep the loop going, and the 3-round cap proceeds reporting open findings'
}

# The record is task-scoped runtime state, so a fresh task reusing the id after
# cleanup starts with no rounds.
test_teardown_record_does_not_leak_to_reused_id() {
  make_home reuse
  review r1 claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r1 >/dev/null || fail 'round not recorded'
  rl gate ship || fail 'clean round did not open the gate'
  [ -f "$H/state/ship.review-loop" ] || fail 'the record is not task-scoped runtime state'
  rm -f "$H/state/ship.review-loop" "$H/state/ship.meta"
  printf 'kind=ship\nproject=/projects/app\nharness=opencode\nmodel=deepseek-v4\n' > "$H/state/ship.meta"
  rl gate ship 2>/dev/null && fail 'a reused id inherited an earlier clean round'
  review r1b claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r1 >/dev/null || fail 'a reused id refused an earlier instance reviewer id'
  pass 'a reused task id starts with no rounds once the old record is retired'
}

# The gate binds to the loop's recorded rounds rather than to a commit, and the
# record is task runtime state: a clean round keeps opening the gate after the
# ship advances its head or is relaunched on another lane.
test_clean_round_survives_a_later_head() {
  make_home later
  review r1 claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r1 >/dev/null || fail 'clean round was not recorded'
  printf 'kind=ship\nproject=/projects/app\nharness=opencode\nmodel=deepseek-v4\nlocal_done_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n' \
    > "$H/state/ship.meta"
  rl gate ship || fail 'a head the review never saw closed the gate'
  case "$(rl status ship)" in
    *'rounds=1 '*'last=clean '*"last_head=$HEAD_A "*) ;;
    *) fail "a later head changed the recorded round: $(rl status ship)" ;;
  esac
  pass 'a clean round keeps the gate open when the ship advances to a later head'
}

test_relaunch_keeps_the_rounds() {
  make_home relaunch
  review r1 claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r1 >/dev/null || fail 'clean round was not recorded'
  printf 'kind=ship\nproject=/projects/app\nharness=codex\nmodel=gpt-5\nspawn_gen=2\n' \
    > "$H/state/ship.meta"
  rl gate ship || fail 'a relaunch on another lane discarded the recorded rounds'
  case "$(rl status ship)" in
    *'rounds=1 '*'last=clean '*) ;;
    *) fail "a relaunch discarded the recorded rounds: $(rl status ship)" ;;
  esac
  pass 'a relaunch of the same task keeps its recorded rounds'
}

fm_test_run test_every_ship_task_is_gated_without_config test_task_without_recorded_kind_is_gated \
  test_same_lane_reviewer_refused \
  test_default_model_implementor_against_same_harness test_malformed_report_refused \
  test_clean_rules_and_gate test_medium_blocks_and_cap_proceeds \
  test_clean_round_survives_a_later_head test_relaunch_keeps_the_rounds \
  test_teardown_record_does_not_leak_to_reused_id
