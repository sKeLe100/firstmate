#!/usr/bin/env bash
# The independent review loop every ship task runs: always-on selection, lane
# independence, report validation, the 3-round cap, and the gate.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-review-loop)
HEAD_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HEAD_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
HEAD_C=cccccccccccccccccccccccccccccccccccccccc

make_home() {
  H="$TMP_ROOT/$1"
  mkdir -p "$H/state" "$H/data" "$H/config"
  printf 'kind=ship\nproject=/projects/app\nharness=opencode\nmodel=deepseek-v4\n' > "$H/state/ship.meta"
}

rl() {
  FM_ROOT_OVERRIDE="$H" FM_HOME="$H" bash "$ROOT/bin/fm-review-loop.sh" "$@"
}

# review <id> <harness> <model> <verdict> <coverage> <findings> [head]
review() {
  local head=${7:-$HEAD_A}
  printf 'kind=scout\nproject=/projects/app\nharness=%s\nmodel=%s\n' "$2" "$3" > "$H/state/$1.meta"
  mkdir -p "$H/data/$1"
  printf 'verdict: %s\nreviewed-head: %s\ncoverage: %s\nfindings: %s\n\n# Review\n' \
    "$4" "$head" "$5" "$6" > "$H/data/$1/report.md"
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
  review r2 claude deepseek-v4 ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r2 2>/dev/null && fail 'the same recorded model on another harness was accepted'
  review r3 opencode default ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r3 2>/dev/null && fail 'the implementor harness default model was accepted'
  rl record ship ship 2>/dev/null && fail 'the implementor was accepted as its own reviewer'
  [ ! -e "$H/state/ship.review-loop" ] || fail 'a refused reviewer recorded a round'
  review r4 opencode kimi-k2 ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r4 >/dev/null || fail 'a distinct explicit model on the implementor harness was refused'
  review r5 claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r5 >/dev/null || fail 'a different harness with a different model was refused'
  rl gate ship || fail 'independently reviewed rounds did not open the gate'
  pass 'the implementor lane, its harness default, or its recorded model is refused while a distinct harness and model pair is accepted'
}

# An implementor spawned with no explicit model records model=default, which
# names no distinct model: any reviewer on that harness is the same lane, so
# independence needs a different harness.
test_default_model_implementor_against_same_harness() {
  make_home default
  printf 'kind=ship\nproject=/projects/app\nharness=claude\n' > "$H/state/ship.meta"
  review r1 claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r1 2>/dev/null && fail 'a named model on the default-model implementor harness was accepted'
  review r2 codex default ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r2 >/dev/null || fail 'a default model on another harness was refused'
  rl gate ship || fail 'the accepted different-harness review did not open the gate'
  pass 'a default-model implementor refuses any reviewer on its own harness'
}

test_malformed_report_refused() {
  make_home report
  review r1 claude opus ship complete 'critical=0 high=0 medium=0'
  rl record ship r1 2>/dev/null && fail 'missing low count was accepted'
  review r2 claude opus maybe complete 'critical=0 high=0 medium=0 low=0'
  rl record ship r2 2>/dev/null && fail 'unknown verdict was accepted'
  review r3 claude opus ship complete 'critical=0 high=0 medium=0 low=0' 'not-a-sha'
  rl record ship r3 2>/dev/null && fail 'invalid reviewed-head was accepted'
  review r4 claude opus ship partial 'critical=0 high=0 medium=0 low=0'
  rl record ship r4 2>/dev/null && fail 'invalid coverage was accepted'
  review r5 claude opus ship complete 'critical=0 high=0 medium=0 low=0 bogus=1'
  rl record ship r5 2>/dev/null && fail 'unknown findings severity was accepted'
  review r6 claude opus ship complete 'critical=3 critical=0 high=0 medium=0 low=0'
  rl record ship r6 2>/dev/null && fail 'duplicate findings severity key was accepted'
  printf 'kind=scout\nproject=/projects/app\nharness=claude\nmodel=opus\n' > "$H/state/r7.meta"
  mkdir -p "$H/data/r7"
  printf 'verdict: ship\nverdict: ship\nreviewed-head: %s\ncoverage: complete\nfindings: critical=0 high=0 medium=0 low=0\n' \
    "$HEAD_A" > "$H/data/r7/report.md"
  rl record ship r7 2>/dev/null && fail 'duplicate verdict header was accepted'
  printf 'kind=scout\nproject=/projects/app\nharness=claude\nmodel=opus\n' > "$H/state/r8.meta"
  mkdir -p "$H/data/r8"
  printf '# Title\n\nverdict: ship\nreviewed-head: %s\ncoverage: complete\nfindings: critical=0 high=0 medium=0 low=0\n' \
    "$HEAD_A" > "$H/data/r8/report.md"
  rl record ship r8 2>/dev/null && fail 'headers after a blank line in the body were accepted'
  [ ! -e "$H/state/ship.review-loop" ] || fail 'a refused report recorded a round'
  pass 'a report without a valid leading header or with duplicate keys records no round'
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
  make_home clean-swc
  review r1 claude opus ship-with-changes complete 'critical=0 high=0 medium=0 low=2'
  rl record ship r1 >/dev/null || fail 'ship-with-changes zero-medium+ round was not recorded'
  rl gate ship || fail 'a complete ship-with-changes review with only low findings did not open the gate'
  case "$(rl status ship)" in
    *'rounds=1 '*'last=clean '*'open=0 next=devops') ;;
    *) fail "unexpected status after clean ship-with-changes: $(rl status ship)" ;;
  esac
  review r2 claude opus ship incomplete 'critical=0 high=0 medium=0 low=2'
  rl record ship r2 >/dev/null || fail 'incomplete round was not recorded'
  rl gate ship 2>/dev/null && fail 'an incomplete review opened the gate'
  [ "$(next_of)" = review ] || fail "an incomplete review did not ask for another review: $(rl status ship)"
  case "$(rl status ship)" in
    *'rounds=1 '*'last=incomplete '*'open=0 next=review') ;;
    *) fail "an incomplete review incremented rounds or had wrong status: $(rl status ship)" ;;
  esac
  review r3 claude opus rethink complete 'critical=0 high=0 medium=0 low=0'
  rl record ship r3 >/dev/null || fail 'rethink round was not recorded'
  rl gate ship 2>/dev/null && fail 'a rethink round opened the gate before cap'
  case "$(rl status ship)" in
    *'rounds=2 '*'last=findings '*'open=0 next=fix') ;;
    *) fail "an unclean verdict was reported clean: $(rl status ship)" ;;
  esac
  pass 'a complete review with no medium+ finding is clean for ship and ship-with-changes, while incomplete stays review and rethink stays findings'
}

test_review_task_binding_and_single_use() {
  make_home bind
  # Non-scout review task is refused.
  printf 'kind=ship\nproject=/projects/app\nharness=claude\nmodel=opus\n' > "$H/state/r-ship.meta"
  mkdir -p "$H/data/r-ship"
  printf 'verdict: ship\nreviewed-head: %s\ncoverage: complete\nfindings: critical=0 high=0 medium=0 low=0\n' \
    "$HEAD_A" > "$H/data/r-ship/report.md"
  rl record ship r-ship 2>/dev/null && fail 'a kind=ship task was accepted as a reviewer'
  printf 'project=/projects/app\nharness=claude\nmodel=opus\n' > "$H/state/r-nokind.meta"
  mkdir -p "$H/data/r-nokind"
  cp "$H/data/r-ship/report.md" "$H/data/r-nokind/report.md"
  rl record ship r-nokind 2>/dev/null && fail 'a task with no kind was accepted as a reviewer'

  # Mismatched or missing project is refused.
  printf 'kind=scout\nproject=/projects/other\nharness=claude\nmodel=opus\n' > "$H/state/r-proj.meta"
  mkdir -p "$H/data/r-proj"
  cp "$H/data/r-ship/report.md" "$H/data/r-proj/report.md"
  rl record ship r-proj 2>/dev/null && fail 'a reviewer for another project was accepted'
  printf 'kind=scout\nharness=claude\nmodel=opus\n' > "$H/state/r-noproj.meta"
  mkdir -p "$H/data/r-noproj"
  cp "$H/data/r-ship/report.md" "$H/data/r-noproj/report.md"
  rl record ship r-noproj 2>/dev/null && fail 'a reviewer with no project was accepted'

  # Single use across different ship tasks.
  printf 'kind=ship\nproject=/projects/app\nharness=opencode\nmodel=deepseek-v4\n' > "$H/state/ship2.meta"
  review r-once claude opus ship complete 'critical=0 high=0 medium=0 low=0'
  rl record ship r-once >/dev/null || fail 'first use of review task was refused'
  rl record ship2 r-once 2>/dev/null && fail 'the same review task unlocked a second ship task'

  # Real git repo verifies reviewed-head is an existing commit object.
  make_home bind-git
  local repo="$H/repo" head tree
  fm_git_init_commit "$repo"
  head=$(git -C "$repo" rev-parse HEAD)
  tree=$(git -C "$repo" rev-parse 'HEAD^{tree}')
  printf 'kind=ship\nproject=%s\nworktree=%s\nharness=opencode\nmodel=deepseek-v4\n' "$repo" "$repo" > "$H/state/ship.meta"
  printf 'kind=scout\nproject=%s/\nharness=claude\nmodel=opus\n' "$repo" > "$H/state/r-bogus.meta"
  mkdir -p "$H/data/r-bogus"
  printf 'verdict: ship\nreviewed-head: 0000000000000000000000000000000000000000\ncoverage: complete\nfindings: critical=0 high=0 medium=0 low=0\n' \
    > "$H/data/r-bogus/report.md"
  rl record ship r-bogus 2>/dev/null && fail 'a non-existent commit SHA was accepted against a real git repo'
  printf 'verdict: ship\nreviewed-head: %s\ncoverage: complete\nfindings: critical=0 high=0 medium=0 low=0\n' \
    "$tree" > "$H/data/r-bogus/report.md"
  rl record ship r-bogus 2>/dev/null && fail 'a tree SHA was accepted as reviewed-head'
  printf 'verdict: ship\nreviewed-head: %s\ncoverage: complete\nfindings: critical=0 high=0 medium=0 low=0\n' \
    "$head" > "$H/data/r-bogus/report.md"
  rl record ship r-bogus >/dev/null || fail 'a real commit SHA in the ship worktree was refused'
  rl gate ship || fail 'a verified real-commit clean review did not open the gate'
  pass 'record binds the reviewer to scout kind, matching project, existing commit head, and single use'
}

test_incomplete_and_inconclusive_never_burn_cap_or_open_gate() {
  make_home inc
  review r1 claude opus inconclusive incomplete 'critical=0 high=0 medium=0 low=0' "$HEAD_A"
  rl record ship r1 >/dev/null || fail 'first incomplete round was not recorded'
  review r2 claude opus inconclusive complete 'critical=0 high=0 medium=0 low=0' "$HEAD_A"
  rl record ship r2 >/dev/null || fail 'second inconclusive round was not recorded'
  review r3 claude opus ship incomplete 'critical=0 high=0 medium=0 low=0' "$HEAD_A"
  rl record ship r3 >/dev/null || fail 'third incomplete round was not recorded'
  rl gate ship 2>/dev/null && fail 'three incomplete/inconclusive rounds opened the gate'
  case "$(rl status ship)" in
    *'rounds=0 '*'last=incomplete '*'open=0 next=review') ;;
    *) fail "incomplete/inconclusive rounds burned the cap or asked for fix: $(rl status ship)" ;;
  esac
  # After an assessed findings round on HEAD_A, repeating HEAD_A is refused, while
  # fixing to HEAD_B then getting an incomplete review leaves next=review without burning rounds.
  review r4 claude opus rethink complete 'critical=0 high=0 medium=1 low=0' "$HEAD_A"
  rl record ship r4 >/dev/null || fail 'assessed findings round was not recorded'
  [ "$(next_of)" = fix ] || fail "findings round did not ask for fix: $(rl status ship)"
  review r5 claude opus rethink complete 'critical=0 high=0 medium=1 low=0' "$HEAD_A"
  rl record ship r5 2>/dev/null && fail 'repeating the same reviewed-head after findings was accepted'
  review r6 claude opus inconclusive incomplete 'critical=0 high=0 medium=0 low=0' "$HEAD_B"
  rl record ship r6 >/dev/null || fail 'incomplete round on fixed head was not recorded'
  rl gate ship 2>/dev/null && fail 'incomplete round on fixed head opened the gate'
  case "$(rl status ship)" in
    *'rounds=1 '*'last=incomplete '*'open=0 next=review') ;;
    *) fail "incomplete round on fixed head had wrong status: $(rl status ship)" ;;
  esac
  review r7 claude opus ship complete 'critical=0 high=0 medium=0 low=0' "$HEAD_B"
  rl record ship r7 >/dev/null || fail 'complete clean retry on fixed head was not recorded'
  rl gate ship || fail 'clean retry on fixed head did not open the gate'
  case "$(rl status ship)" in
    *'rounds=2 '*'last=clean '*'open=0 next=devops') ;;
    *) fail "unexpected status after clean retry: $(rl status ship)" ;;
  esac
  pass 'incomplete and inconclusive rounds do not burn the cap, stay next=review, and findings require a new head'
}

test_record_parsing_hardening() {
  local out
  # Final line without a trailing newline is read.
  make_home nonl
  printf 'round n=1 reviewer=r1 lane=claude/opus head=%s verdict=ship coverage=complete critical=0 high=0 medium=0 low=0 clean=1 at=1' \
    "$HEAD_A" > "$H/state/ship.review-loop"
  rl gate ship || fail 'a clean record line without a trailing newline was dropped'
  case "$(rl status ship)" in
    *'rounds=1 '*'last=clean '*'next=devops') ;;
    *) fail "trailing-newline-free line had wrong status: $(rl status ship)" ;;
  esac

  # Tampered clean=1 with critical>0 or invalid clean=bad is refused.
  make_home tamper
  printf 'round n=1 reviewer=r1 lane=claude/opus head=%s verdict=ship coverage=complete critical=5 high=0 medium=0 low=0 clean=1 at=1\n' \
    "$HEAD_A" > "$H/state/ship.review-loop"
  out=$(rl gate ship 2>&1) && fail "gate accepted inconsistent clean=1 with critical=5: $out"
  assert_contains "$out" 'inconsistent clean=1' 'tampered clean=1 diagnostic was missing'
  printf 'round n=1 reviewer=r1 lane=claude/opus head=%s verdict=ship coverage=complete critical=0 high=0 medium=0 low=0 clean=bad at=1\n' \
    "$HEAD_A" > "$H/state/ship.review-loop"
  out=$(rl status ship 2>&1) && fail "status accepted clean=bad: $out"
  assert_contains "$out" 'invalid clean' 'invalid clean diagnostic was missing'

  # Unreadable record file refuses cleanly rather than returning rounds=0 exit 0.
  make_home unreadable
  printf 'round n=1 reviewer=r1 lane=claude/opus head=%s verdict=ship coverage=complete critical=0 high=0 medium=0 low=0 clean=1 at=1\n' \
    "$HEAD_A" > "$H/state/ship.review-loop"
  chmod 000 "$H/state/ship.review-loop"
  if [ "$(id -u)" -ne 0 ]; then
    out=$(rl status ship 2>&1) && { chmod 600 "$H/state/ship.review-loop"; fail "status returned 0 on unreadable record: $out"; }
    assert_contains "$out" 'not readable' 'unreadable record diagnostic was missing'
  fi
  chmod 600 "$H/state/ship.review-loop"

  # Whitespace in harness or model metadata is refused.
  make_home ws
  printf 'kind=ship\nproject=/projects/app\nharness=open code\nmodel=deepseek-v4\n' > "$H/state/ship.meta"
  review r1 claude opus ship complete 'critical=0 high=0 medium=0 low=0'
  out=$(rl record ship r1 2>&1) && fail "record accepted whitespace in harness metadata: $out"
  assert_contains "$out" 'whitespace' 'whitespace lane diagnostic was missing'
  pass 'record parsing handles missing final newline, refuses tampered or unreadable records, and rejects whitespace lanes'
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
  review r1 claude opus ship complete 'critical=0 high=0 medium=1 low=0' "$HEAD_A"
  rl record ship r1 >/dev/null || fail 'round 1 not recorded'
  rl gate ship 2>/dev/null && fail 'a medium finding did not block'
  [ "$(next_of)" = fix ] || fail 'a medium finding did not ask for a fix'
  rl record ship r1 2>/dev/null && fail 'the same review task was recorded twice'
  review r2 claude opus rethink complete 'critical=0 high=2 medium=0 low=0' "$HEAD_B"
  rl record ship r2 >/dev/null || fail 'round 2 not recorded'
  rl gate ship 2>/dev/null && fail 'round 2 with findings opened the gate'
  review r3 claude opus ship complete 'critical=1 high=0 medium=1 low=0' "$HEAD_C"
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
# cleanup starts with no rounds, and the earlier instance's reviewer stays used
# until that review task's own cleanup removes its use marker.
test_teardown_record_does_not_leak_to_reused_id() {
  make_home reuse
  review r1 claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r1 >/dev/null || fail 'round not recorded'
  rl gate ship || fail 'clean round did not open the gate'
  [ -f "$H/state/ship.review-loop" ] || fail 'the record is not task-scoped runtime state'
  [ -f "$H/state/r1.review-loop-used" ] || fail 'a recorded reviewer was not marked used'
  rm -f "$H/state/ship.review-loop" "$H/state/ship.meta"
  printf 'kind=ship\nproject=/projects/app\nharness=opencode\nmodel=deepseek-v4\n' > "$H/state/ship.meta"
  rl gate ship 2>/dev/null && fail 'a reused id inherited an earlier clean round'
  review r1b claude opus ship complete 'critical=0 high=0 medium=0 low=1'
  rl record ship r1 2>/dev/null && fail 'a reused ship id accepted the earlier instance reviewer id'
  [ ! -e "$H/state/ship.review-loop" ] || fail 'the refused stale reviewer recorded a round'
  rl record ship r1b >/dev/null || fail 'a fresh reviewer was refused for a reused ship id'
  rl gate ship || fail 'the fresh reviewer round did not open the gate'
  pass 'a reused task id starts with no rounds and refuses its earlier reviewer until that reviewer is cleaned up'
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

# Alias spellings of one model are one lane: the same harness with `opus` and
# `claude-opus-5-5`, or a provider-prefixed spelling on another harness.
test_model_alias_spellings_are_one_lane() {
  make_home alias
  printf 'kind=ship\nproject=/projects/app\nharness=claude\nmodel=opus\n' > "$H/state/ship.meta"
  review r1 claude claude-opus-5-5 ship complete 'critical=0 high=0 medium=0 low=0'
  rl record ship r1 2>/dev/null && fail 'claude/claude-opus-5-5 was accepted as independent of claude/opus'
  review r2 pi anthropic/Claude-Opus-5-5 ship complete 'critical=0 high=0 medium=0 low=0'
  rl record ship r2 2>/dev/null && fail 'a provider-prefixed alias of the implementor model was accepted on another harness'
  [ ! -e "$H/state/ship.review-loop" ] || fail 'a refused alias reviewer recorded a round'
  review r3 claude sonnet ship complete 'critical=0 high=0 medium=0 low=0'
  rl record ship r3 >/dev/null || fail 'a different model family on the same harness was refused'
  pass 'alias spellings of the implementor model are refused as the same lane'
}

# Cursor routes another vendor's model as `cursor-<family>-*`, so a Cursor
# reviewer of a ship on that same family is not an independent lane.
test_cursor_routed_model_is_one_lane() {
  make_home cursor
  printf 'kind=ship\nproject=/projects/app\nharness=grok\nmodel=grok-4.7-build-fast\n' > "$H/state/ship.meta"
  review r1 cursor cursor-grok-4.5-high ship complete 'critical=0 high=0 medium=0 low=0'
  rl record ship r1 2>/dev/null && fail 'cursor/cursor-grok-4.5-high was accepted as independent of grok/grok-4.7-build-fast'
  [ ! -e "$H/state/ship.review-loop" ] || fail 'a refused Cursor-routed alias reviewer recorded a round'
  review r2 pi xai/grok-4 ship complete 'critical=0 high=0 medium=0 low=0'
  rl record ship r2 2>/dev/null && fail 'a provider-prefixed alias of the implementor model was accepted on another harness'
  review r3 cursor cursor-sonnet-4.5 ship complete 'critical=0 high=0 medium=0 low=0'
  rl record ship r3 >/dev/null || fail 'a Cursor-routed different model family was refused'
  pass 'a Cursor-routed alias of the implementor model is refused as the same lane'
}

# The reviewer brief embeds header-template; a report filled from it records.
test_header_template_round_trips_through_record() {
  local tpl
  make_home template
  tpl=$(rl header-template) || fail 'header-template failed'
  printf 'kind=scout\nproject=/projects/app\nharness=claude\nmodel=opus\n' > "$H/state/r1.meta"
  mkdir -p "$H/data/r1"
  printf '%s\n' "$tpl" | sed -n '1,/^$/p' | sed \
    -e 's/^verdict: .*/verdict: ship/' \
    -e "s/^reviewed-head: .*/reviewed-head: $HEAD_A/" \
    -e 's/^coverage: .*/coverage: complete/' \
    -e 's/^findings: .*/findings: critical=0 high=0 medium=0 low=2/' > "$H/data/r1/report.md"
  printf '# Review\n' >> "$H/data/r1/report.md"
  [ "$(grep -c ':' "$H/data/r1/report.md")" -eq 4 ] || fail "the template header did not have four field lines: $tpl"
  rl record ship r1 >/dev/null || fail 'a report filled from header-template was refused'
  rl gate ship || fail 'the clean templated round did not open the gate'
  pass 'a report filled from header-template is accepted by record'
}

# Two records reported at once can never push the loop past the cap.
test_concurrent_records_respect_cap() {
  local i ok=0 rounds
  make_home concurrent
  review r1 claude opus rethink complete 'critical=0 high=1 medium=0 low=0' "$HEAD_A"
  rl record ship r1 >/dev/null || fail 'round 1 was refused'
  review r2 claude opus rethink complete 'critical=0 high=1 medium=0 low=0' "$HEAD_B"
  rl record ship r2 >/dev/null || fail 'round 2 was refused'
  for i in 3 4 5 6; do
    review "r$i" claude opus rethink complete 'critical=0 high=1 medium=0 low=0' "$(printf "%040d" "$i")"
  done
  for i in 3 4 5 6; do
    ( rl record ship "r$i" >/dev/null 2>&1 && echo ok ) > "$H/out.$i" &
  done
  wait
  for i in 3 4 5 6; do
    grep -q ok "$H/out.$i" && ok=$((ok + 1))
  done
  rounds=$(grep -c '^round ' "$H/state/ship.review-loop")
  [ "$ok" -eq 1 ] || fail "concurrent records accepted $ok rounds past round 2, expected exactly 1"
  [ "$rounds" -eq 3 ] || fail "the record holds $rounds rounds after concurrent records, expected 3"
  [ ! -e "$H/state/ship.review-loop.lock" ] || fail 'the record lock was left behind'
  pass 'concurrent records stop at the 3-round cap and release their lock'
}

fm_test_run test_every_ship_task_is_gated_without_config test_task_without_recorded_kind_is_gated \
  test_same_lane_reviewer_refused test_default_model_implementor_against_same_harness \
  test_model_alias_spellings_are_one_lane test_cursor_routed_model_is_one_lane \
  test_header_template_round_trips_through_record \
  test_concurrent_records_respect_cap \
  test_malformed_report_refused \
  test_clean_rules_and_gate test_review_task_binding_and_single_use \
  test_incomplete_and_inconclusive_never_burn_cap_or_open_gate \
  test_record_parsing_hardening test_malformed_round_line_names_the_record \
  test_medium_blocks_and_cap_proceeds \
  test_clean_round_survives_a_later_head test_relaunch_keeps_the_rounds \
  test_teardown_record_does_not_leak_to_reused_id
