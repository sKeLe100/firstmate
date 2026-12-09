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

# review <id> <harness> <model> <verdict> <coverage> <findings>
review() {
  printf 'kind=scout\nproject=/projects/app\nharness=%s\nmodel=%s\n' "$2" "$3" > "$H/state/$1.meta"
  mkdir -p "$H/data/$1"
  printf 'verdict: %s\nreviewed-head: %s\ncoverage: %s\nfindings: %s\n\n# Review\n' \
    "$4" "$HEAD_A" "$5" "$6" > "$H/data/$1/report.md"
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
  rl record ship r1 2>/dev/null && fail 'the same harness and recorded model was accepted'
  rl record ship ship 2>/dev/null && fail 'the implementor was accepted as its own reviewer'
  [ ! -e "$H/state/ship.review-loop" ] || fail 'a refused reviewer recorded a round'
  review r2 claude deepseek-v4 ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r2 >/dev/null || fail 'a different harness was refused'
  review r3 opencode default ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r3 >/dev/null || fail 'another recorded model on the same harness was refused'
  pass 'only an exactly matching harness and recorded model is the implementor lane'
}

# A home with one crew harness records model=default on every spawn, so the
# same harness at another recorded model must still count as a separate lane or
# the always-on gate would deadlock there.
test_default_model_implementor_is_reviewed_on_its_harness() {
  make_home default
  printf 'kind=ship\nproject=/projects/app\nharness=claude\n' > "$H/state/ship.meta"
  review r1 claude default ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r1 2>/dev/null && fail 'the same harness and recorded default model was accepted'
  review r2 claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r2 >/dev/null || fail 'a named model on the default-model implementor harness was refused'
  rl gate ship || fail 'a single-harness home could not satisfy the gate'
  pass 'a single-harness default-model implementor can be reviewed on another model of that harness'
}

test_malformed_report_refused() {
  make_home report
  review r1 claude opus ship complete 'critical=0 high=0 medium=0'
  rl record ship r1 2>/dev/null && fail 'missing low count was accepted'
  review r2 claude opus maybe complete 'critical=0 high=0 medium=0 low=0'
  rl record ship r2 2>/dev/null && fail 'unknown verdict was accepted'
  [ ! -e "$H/state/ship.review-loop" ] || fail 'a refused report recorded a round'
  pass 'a report without the full header records no round'
}

test_clean_rules_and_gate() {
  make_home clean
  review r1 claude opus ship complete 'critical=0 high=0 medium=0 low=0'
  rl record ship r1 >/dev/null || fail 'zero-finding round was not recorded'
  rl gate ship || fail 'a complete zero-finding ship review did not open the gate'
  case "$(rl status ship)" in
    *'rounds=1 '*'last=clean '*'open=0 next=devops') ;;
    *) fail "unexpected status after a clean round: $(rl status ship)" ;;
  esac
  review r2 claude opus ship incomplete 'critical=0 high=0 medium=0 low=2'
  rl record ship r2 >/dev/null || fail 'incomplete round was not recorded'
  rl gate ship 2>/dev/null && fail 'an incomplete review opened the gate'
  [ "$(next_of)" = fix ] || fail 'an incomplete review did not ask for another round'
  review r3 claude opus rethink complete 'critical=0 high=0 medium=0 low=0'
  rl record ship r3 >/dev/null || fail 'rethink round was not recorded'
  case "$(rl status ship)" in
    *'last=findings '*'open=0 next=devops') ;;
    *) fail "an unclean verdict was reported clean: $(rl status ship)" ;;
  esac
  pass 'a complete review with no medium+ finding is clean only for a ship verdict'
}

# A truncated or hand-edited round line must refuse with a diagnostic naming the
# record, not kill the shell with a bare arithmetic error.
test_malformed_round_line_names_the_record() {
  make_home badline
  printf 'round n=2\n' >> "$H/state/ship.review-loop"
  local out
  out=$(rl status ship 2>&1) && fail "status accepted a round line without counts: $out"
  assert_contains "$out" "$H/state/ship.review-loop" 'the diagnostic did not name the record file'
  assert_contains "$out" 'ship' 'the diagnostic did not name the task'
  out=$(rl gate ship 2>&1) && fail "gate accepted a round line without counts: $out"
  assert_contains "$out" "$H/state/ship.review-loop" 'the gate diagnostic did not name the record file'
  make_home badcount
  printf 'round n=1 reviewer=r lane=claude/opus head=%s verdict=ship coverage=complete critical= high=0 medium=0 low=0 clean=1 at=1\n' \
    "$HEAD_A" > "$H/state/ship.review-loop"
  out=$(rl status ship 2>&1) && fail "status accepted a round line with an empty count: $out"
  assert_contains "$out" 'critical' 'the diagnostic did not name the empty count field'
  pass 'a malformed round line refuses with a diagnostic naming the record file and task'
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
  test_same_lane_reviewer_refused test_default_model_implementor_is_reviewed_on_its_harness \
  test_malformed_report_refused \
  test_clean_rules_and_gate test_malformed_round_line_names_the_record \
  test_medium_blocks_and_cap_proceeds \
  test_clean_round_survives_a_later_head test_relaunch_keeps_the_rounds \
  test_teardown_record_does_not_leak_to_reused_id
