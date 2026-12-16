#!/usr/bin/env bash
# Tests for bin/fm-review-shelf.sh: the eligibility check, the shelve
# transition, the reviewer queue, and the tick that relaunches a shelved lane
# once its review is recorded.
#
# The review loop, lane capacity, crew state, and agent control are faked
# through the script's documented FM_REVIEW_SHELF_*_BIN overrides; the slot
# lease runs through the real bin/fm-park.sh lease against a fake treehouse.
# Each case drives the real procedure and asserts what it did to the lane: its
# record, its carryover note, its status log, and the exact lifecycle calls.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

SHELF="$ROOT/bin/fm-review-shelf.sh"
TMP_ROOT=$(fm_test_tmproot fm-review-shelf-tests)
AT_REVIEW='review_loop=on rounds=0 max=3 last=none last_head=none open=0 next=review'

# A home with one ship lane at a committed head in a Treehouse-shaped pool
# slot, an idle Claude busy record, a done report, and a review loop waiting
# for a review. Echoes the world dir.
make_world() {
  local name=$1 world fakebin wt
  world="$TMP_ROOT/$name"
  fakebin="$world/fakebin"
  mkdir -p "$world/state" "$world/config" "$world/data" "$fakebin" "$world/root/.treehouse/repo-1/3"
  git init -q -b main "$world/project"
  git -C "$world/project" commit -q --allow-empty -m base
  printf '{}\n' > "$world/root/.treehouse/repo-1/treehouse-state.json"
  wt="$world/root/.treehouse/repo-1/3/repo"
  git -C "$world/project" worktree add -q -b fm/lane "$wt" main
  printf 'work\n' > "$wt/work.txt"
  git -C "$wt" add work.txt
  git -C "$wt" commit -q -m work
  git -C "$wt" rev-parse HEAD > "$world/head"
  fm_write_meta "$world/state/lane.meta" \
    "window=fm:fm-lane" "endpoint_task_id=lane" "worktree=$wt" \
    "project=$world/project" "kind=ship" "mode=no-mistakes" "harness=claude" "branch=fm/lane"
  printf 'gen1\n' > "$world/state/lane.busy-gen"
  printf 'v1 gen=gen1 seq=3 state=idle source=claude-hook event=Stop ts=%s\n' "$(date +%s)" \
    > "$world/state/lane.busy-state"
  printf 'done [at=1]: validated, ready for the review loop\n' > "$world/state/lane.status"
  printf '%s\n' "$AT_REVIEW" > "$world/loop"

  cat > "$fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$world/treehouse.log"
if [ "\${1:-} \${2:-}" = "status --json" ]; then echo '[]'; exit 0; fi
[ "\${1:-}" = lease ] || exit 1
[ ! -e "$world/treehouse.fail" ] || exit 1
printf '%s\n' "$wt"
SH
  cat > "$fakebin/fm-control.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$world/control.log"
if [ "\${2:-}" = relaunch ] && [ "\${3:-}" = --note-file ]; then cat "\$4" >> "$world/control.log"; fi
[ ! -e "$world/control.fail" ] || { echo "error: control refused"; exit 1; }
SH
  cat > "$fakebin/fm-review-loop.sh" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = status ] || exit 2
cat "$world/loop"
SH
  cat > "$fakebin/fm-capacity.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --admit ]; then [ ! -e "$world/capacity.full" ] || exit 1; exit 0; fi
printf 'capacity: free_lanes=%s reason=ok lanes=8 target=8\n' "\$(cat "$world/free" 2>/dev/null || echo unknown)"
SH
  cat > "$fakebin/fm-crew-state.sh" <<SH
#!/usr/bin/env bash
cat "$world/crew-state" 2>/dev/null || echo 'state: done · source: status-log · validated'
SH
  # The lane's tmux window: no server (the agent is dead) unless agent.alive.
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
[ -e "$world/agent.alive" ] || { echo "no server running on /tmp/tmux-fake/default" >&2; exit 1; }
case "\$1" in
  list-windows) echo fm-lane ;;
  display-message) echo /dev/ttysfake ;;
  *) exit 1 ;;
esac
SH
  cat > "$fakebin/ps" <<SH
#!/usr/bin/env bash
case " \$* " in *" -t ttysfake "*) echo "1 1 1 claude"; exit 0 ;; esac
exec /bin/ps "\$@"
SH
  # The PC02 lane: free unless pc02.holder names the task holding it.
  cat > "$fakebin/fm-autonomous-pc02-lane.sh" <<SH
#!/usr/bin/env bash
if [ -s "$world/pc02.holder" ]; then echo "occupied: \$(cat "$world/pc02.holder")"; exit 1; fi
echo free
SH
  chmod +x "$fakebin"/*
  printf '%s\n' "$world"
}

# Turns the fixture lane into a PC02 Qwen worker with no review loop running.
make_pc02_lane() {  # <world>
  printf 'model=pc02-llamaswap/qwen4-264k\n' >> "$1/state/lane.meta"
  printf 'review_loop=off rounds=0 max=3 last=none last_head=none open=0 next=off\n' > "$1/loop"
}

run_shelf() {  # <world> <args...>
  local world=$1
  shift
  FM_HOME="$world" FM_STATE_OVERRIDE="$world/state" FM_CONFIG_OVERRIDE="$world/config" \
    FM_DATA_OVERRIDE="$world/data" \
    FM_REVIEW_SHELF_CONTROL_BIN="$world/fakebin/fm-control.sh" \
    FM_REVIEW_SHELF_CREW_STATE_BIN="$world/fakebin/fm-crew-state.sh" \
    FM_REVIEW_SHELF_REVIEW_LOOP_BIN="$world/fakebin/fm-review-loop.sh" \
    FM_REVIEW_SHELF_CAPACITY_BIN="$world/fakebin/fm-capacity.sh" \
    FM_REVIEW_SHELF_PC02_LANE_BIN="$world/fakebin/fm-autonomous-pc02-lane.sh" \
    FM_REVIEW_SHELF_SETTLE_SECS="${FM_TEST_SETTLE:-300}" \
    PATH="$world/fakebin:$PATH" "$SHELF" "$@"
}

# Waits for a detached action to publish its outcome for the next tick.
wait_report() {  # <world> <label>
  for _ in $(seq 1 200); do
    ! compgen -G "$1/state/.review-shelf-report-*" >/dev/null || return 0
    sleep 0.1
  done
  fail "$2: no detached action reported within 20s"
}

shelve_lane() {  # <world>
  run_shelf "$1" shelve lane >/dev/null 2>&1 || fail "shelve_lane: shelving the fixture lane failed"
  rm -f "$1/control.log"
}

test_check_admits_only_a_quiet_validated_lane_waiting_for_review() {
  local w out
  w=$(make_world check)
  out=$(run_shelf "$w" check lane) || fail "check: a ready lane exits non-zero: $out"
  [ "$out" = eligible ] || fail "check: a ready lane prints '$out'"

  printf 'review_loop=on rounds=1 max=3 last=findings last_head=abc open=2 next=fix\n' > "$w/loop"
  out=$(run_shelf "$w" check lane) && fail "check: a lane at next=fix is eligible"
  case "$out" in "refused: the lane is not waiting for a review"*) ;; *) fail "check: next=fix refusal reads '$out'" ;; esac
  printf 'review_loop=off rounds=0 max=3 last=none last_head=none open=0 next=off\n' > "$w/loop"
  run_shelf "$w" check lane >/dev/null && fail "check: a lane with the loop off is eligible"
  printf '%s\n' "$AT_REVIEW" > "$w/loop"

  printf 'state: working · source: pane · editing\n' > "$w/crew-state"
  out=$(run_shelf "$w" check lane) && fail "check: a working lane is eligible"
  case "$out" in *"has not finished at a ready report"*) ;; *) fail "check: working refusal reads '$out'" ;; esac
  rm -f "$w/crew-state"

  printf 'unsaved\n' >> "$(fm_meta_get "$w/state/lane.meta" worktree 2>/dev/null || sed -n 's/^worktree=//p' "$w/state/lane.meta")/work.txt"
  out=$(run_shelf "$w" check lane) && fail "check: a lane with uncommitted changes is eligible"
  case "$out" in *"uncommitted changes"*) ;; *) fail "check: dirty refusal reads '$out'" ;; esac
  git -C "$(sed -n 's/^worktree=//p' "$w/state/lane.meta")" checkout -q -- work.txt

  printf 'v1 gen=gen1 seq=4 state=busy source=claude-hook event=UserPromptSubmit ts=%s\n' "$(date +%s)" \
    > "$w/state/lane.busy-state"
  out=$(run_shelf "$w" check lane) && fail "check: a busy agent is eligible"
  case "$out" in *"not idle"*) ;; *) fail "check: busy refusal reads '$out'" ;; esac
  printf 'v1 gen=gen1 seq=5 state=idle source=claude-hook event=Stop ts=%s\n' "$(date +%s)" \
    > "$w/state/lane.busy-state"

  mkdir -p "$w/state/lane.inbox"
  printf 'steer\n' > "$w/state/lane.inbox/1.msg"
  out=$(run_shelf "$w" check lane) && fail "check: a lane with a waiting instruction is eligible"
  case "$out" in *"steering inbox"*) ;; *) fail "check: inbox refusal reads '$out'" ;; esac
  rm -rf "$w/state/lane.inbox"

  : > "$w/state/lane.review-park"
  out=$(run_shelf "$w" check lane) && fail "check: a lane parked on review is eligible"
  rm -f "$w/state/lane.review-park"
  sed -i.bak 's/^kind=ship$/kind=scout/' "$w/state/lane.meta"
  run_shelf "$w" check lane >/dev/null && fail "check: a scout is eligible"
  [ ! -e "$w/control.log" ] || fail "check: a read-only check called agent control"
  pass "check admits only a quiet, committed, reported ship lane whose review loop waits for a review"
}

test_shelve_keeps_the_work_stops_the_agent_and_frees_the_slot() {
  local w out head rec
  w=$(make_world shelve)
  head=$(cat "$w/head")
  out=$(run_shelf "$w" shelve lane 2>&1) || fail "shelve: failed: $out"
  case "$out" in "shelved lane: fm/lane at ${head:0:12} waits for a reviewer; its slot is free") ;; *) fail "shelve: reports '$out'" ;; esac
  [ "$(cat "$w/control.log")" = "lane exit" ] || fail "shelve: control calls were '$(cat "$w/control.log")'"
  grep -q '^lease 3 --lease-holder lane' "$w/treehouse.log" || fail "shelve: the slot was not leased: $(cat "$w/treehouse.log" 2>/dev/null)"
  rec="$w/state/lane.review-shelf"
  [ -f "$rec" ] || fail "shelve: no record"
  grep -qx "head=$head" "$rec" || fail "shelve: record head wrong: $(cat "$rec")"
  grep -qx 'slot_leased=yes' "$rec" || fail "shelve: record does not note the lease"
  grep -qx "loop=$AT_REVIEW" "$rec" || fail "shelve: record does not keep the loop status"
  ! grep -q '^pending=' "$rec" || fail "shelve: record still pending after a confirmed stop"
  [ "$(stat -c %a "$rec" 2>/dev/null || stat -f %Lp "$rec")" = 600 ] || fail "shelve: record is not private"
  grep -q "Committed head: $head" "$w/state/lane.review-shelf.carryover" || fail "shelve: carryover lacks the head"
  grep -q 'validated, ready for the review loop' "$w/state/lane.review-shelf.carryover" || fail "shelve: carryover lacks the last report"
  tail -1 "$w/state/lane.status" | grep -q '^paused \[at=[0-9]*\]: shelved for review: fm/lane' \
    || fail "shelve: status line is '$(tail -1 "$w/state/lane.status")'"
  [ "$(git -C "$(sed -n 's/^worktree=//p' "$w/state/lane.meta")" rev-parse HEAD)" = "$head" ] || fail "shelve: the head moved"
  out=$(run_shelf "$w" queue)
  case "$out" in "lane"*"waiting for a reviewer"*) ;; *) fail "shelve: queue reads '$out'" ;; esac
  run_shelf "$w" shelve lane >/dev/null 2>&1 && fail "shelve: a second shelve succeeded"
  [ "$(wc -l < "$w/control.log")" -eq 1 ] || fail "shelve: a second shelve stopped the agent again"
  pass "shelve leases the slot, keeps head, loop status and carryover, stops the agent once, and declares the wait"
}

test_refused_or_failed_shelve_leaves_the_agent_running() {
  local w out
  w=$(make_world refuse)
  printf 'state: working · source: pane · editing\n' > "$w/crew-state"
  run_shelf "$w" shelve lane >/dev/null 2>&1 && fail "refuse: a working lane was shelved"
  [ ! -e "$w/state/lane.review-shelf" ] || fail "refuse: a refused shelve left a record"
  [ ! -e "$w/control.log" ] || fail "refuse: a refused shelve called agent control"
  rm -f "$w/crew-state"

  : > "$w/treehouse.fail"
  out=$(run_shelf "$w" shelve lane 2>&1) && fail "refuse: shelved without a lease"
  case "$out" in *"could not be leased"*) ;; *) fail "refuse: lease refusal reads '$out'" ;; esac
  [ ! -e "$w/control.log" ] && [ ! -e "$w/state/lane.review-shelf" ] || fail "refuse: a failed lease stopped the agent or left a record"
  rm -f "$w/treehouse.fail"

  : > "$w/control.fail"
  out=$(run_shelf "$w" shelve lane 2>&1) && fail "refuse: a failed stop reported success"
  case "$out" in *"could not stop lane for the shelf"*) ;; *) fail "refuse: failed stop reads '$out'" ;; esac
  grep -qx 'pending=1' "$w/state/lane.review-shelf" || fail "refuse: a failed stop did not leave a pending record"
  out=$(run_shelf "$w" queue)
  case "$out" in *"stop not yet confirmed"*) ;; *) fail "refuse: queue does not show the pending stop: '$out'" ;; esac
  # The agent is dead now (no tmux server), so the tick settles the record.
  rm -f "$w/control.fail"
  run_shelf "$w" tick >/dev/null
  if [ ! -f "$w/state/lane.review-shelf" ] || grep -q '^pending=' "$w/state/lane.review-shelf"; then
    fail "refuse: the tick did not settle a pending record for a dead agent"
  fi
  pass "a refused shelve leaves no record and the agent running; a failed stop is settled by the tick"
}

test_queue_asks_for_reviewers_oldest_first_within_free_slots() {
  local w out
  w=$(make_world queue)
  shelve_lane "$w"
  printf '0\n' > "$w/free"
  out=$(run_shelf "$w" tick)
  [ -z "$out" ] || fail "queue: no free lane still asked for a reviewer: $out"
  printf '1\n' > "$w/free"
  : > "$w/capacity.full"
  out=$(run_shelf "$w" tick)
  [ -z "$out" ] || fail "queue: an unadmitted tick asked for a reviewer: $out"
  rm -f "$w/capacity.full"
  out=$(run_shelf "$w" tick)
  case "$out" in "ready for a senior reviewer (oldest first): lane"*"fm-review-shelf.sh claim"*) ;; *) fail "queue: tick reads '$out'" ;; esac
  out=$(run_shelf "$w" tick)
  [ -z "$out" ] || fail "queue: the same lane was asked for again inside the window: $out"
  [ ! -e "$w/control.log" ] || fail "queue: the queue tick called agent control"
  pass "the queue names the oldest unclaimed shelved lane once a slot frees, and not again inside the window"
}

test_claim_stops_the_ask_and_a_lost_reviewer_requeues() {
  local w out
  w=$(make_world claim)
  shelve_lane "$w"
  run_shelf "$w" claim lane rev >/dev/null 2>&1 && fail "claim: a reviewer with no task record was accepted"
  fm_write_meta "$w/state/rev.meta" "kind=scout" "window=fm:fm-rev"
  out=$(run_shelf "$w" claim lane rev) || fail "claim: failed: $out"
  grep -qx 'claimed_by=rev' "$w/state/lane.review-shelf" || fail "claim: not recorded"
  out=$(run_shelf "$w" tick)
  [ -z "$out" ] || fail "claim: a claimed lane was asked for again: $out"
  rm -f "$w/state/rev.meta"
  out=$(run_shelf "$w" tick)
  case "$out" in *"reviewer rev for lane ended without recording a review"*"ready for a senior reviewer"*) ;; *) fail "claim: lost reviewer tick reads '$out'" ;; esac
  ! grep -q '^claimed_by=' "$w/state/lane.review-shelf" || fail "claim: the lost claim was kept"
  pass "a claim stops the reviewer ask, and a reviewer that ends without a review puts the lane back in the queue"
}

test_recorded_review_relaunches_the_same_lane_with_its_carryover() {
  local w out
  w=$(make_world relaunch)
  shelve_lane "$w"
  fm_write_meta "$w/state/rev.meta" "kind=scout" "window=fm:fm-rev"
  run_shelf "$w" claim lane rev >/dev/null
  mkdir -p "$w/data/rev"
  printf 'findings\n' > "$w/data/rev/report.md"
  printf 'review_loop=on rounds=1 max=3 last=findings last_head=%s open=2 next=fix\n' "$(cat "$w/head")" > "$w/loop"
  : > "$w/capacity.full"
  out=$(run_shelf "$w" tick)
  case "$out" in "review recorded for lane (next step: fix); it relaunches when a slot frees") ;; *) fail "relaunch: waiting tick reads '$out'" ;; esac
  out=$(run_shelf "$w" tick)
  [ -z "$out" ] || fail "relaunch: the slot wait was reported twice: $out"
  [ ! -e "$w/control.log" ] || fail "relaunch: relaunched without a free slot"
  rm -f "$w/capacity.full"
  run_shelf "$w" tick >/dev/null
  wait_report "$w" relaunch
  out=$(run_shelf "$w" tick)
  case "$out" in *"relaunched lane: the review is recorded (next step: fix)"*) ;; *) fail "relaunch: report reads '$out'" ;; esac
  head -1 "$w/control.log" | grep -q '^lane relaunch --note-file ' || fail "relaunch: control calls were '$(cat "$w/control.log")'"
  grep -q "Committed head: $(cat "$w/head")" "$w/control.log" || fail "relaunch: the note lacks the carryover"
  grep -q "$w/data/rev/report.md" "$w/control.log" || fail "relaunch: the note does not point at the review report"
  [ ! -e "$w/state/lane.review-shelf" ] && [ ! -e "$w/state/lane.review-shelf.carryover" ] \
    || fail "relaunch: the shelf record was kept after a successful relaunch"
  tail -1 "$w/state/lane.status" | grep -q '^working \[at=[0-9]*\]: relaunched from the review shelf' \
    || fail "relaunch: status line is '$(tail -1 "$w/state/lane.status")'"
  pass "a recorded review relaunches the same lane with its carryover and review report once a slot frees"
}

test_inconclusive_review_requeues_without_relaunching() {
  local w out
  w=$(make_world inconclusive)
  shelve_lane "$w"
  fm_write_meta "$w/state/rev.meta" "kind=scout" "window=fm:fm-rev"
  run_shelf "$w" claim lane rev >/dev/null
  printf 'review_loop=on rounds=0 max=3 last=incomplete last_head=none open=0 next=review\n' > "$w/loop"
  out=$(run_shelf "$w" tick)
  case "$out" in *"review for lane was not conclusive; it is back in the queue"*) ;; *) fail "inconclusive: tick reads '$out'" ;; esac
  ! grep -q '^claimed_by=' "$w/state/lane.review-shelf" || fail "inconclusive: the claim was kept"
  [ ! -e "$w/control.log" ] || fail "inconclusive: the lane was relaunched"
  pass "an inconclusive review drops the claim and requeues the lane without relaunching it"
}

test_a_steer_relaunches_and_a_failed_relaunch_stops_retrying() {
  local w out
  w=$(make_world steer)
  shelve_lane "$w"
  : > "$w/capacity.full"
  mkdir -p "$w/state/lane.inbox"
  printf 'please rebase\n' > "$w/state/lane.inbox/1.msg"
  : > "$w/control.fail"
  run_shelf "$w" tick >/dev/null
  wait_report "$w" steer
  out=$(run_shelf "$w" tick)
  case "$out" in *"relaunch-failed lane: firstmate sent it an instruction"*) ;; *) fail "steer: report reads '$out'" ;; esac
  grep -q '^resume_error=' "$w/state/lane.review-shelf" || fail "steer: a failed relaunch did not mark the record"
  rm -f "$w/control.log"
  run_shelf "$w" tick >/dev/null
  sleep 1
  [ ! -e "$w/control.log" ] || fail "steer: the tick retried a failed relaunch"
  out=$(run_shelf "$w" queue)
  case "$out" in *"relaunch failed"*) ;; *) fail "steer: queue does not show the failed relaunch: '$out'" ;; esac
  pass "a waiting instruction relaunches a shelved lane, and a failed relaunch is kept and not retried"
}

test_tick_shelves_by_default_unless_off_and_only_once_settled() {
  local w out
  w=$(make_world auto)
  printf 'off\n' > "$w/config/review-shelf"
  out=$(FM_TEST_SETTLE=0 run_shelf "$w" tick)
  [ -z "$out" ] || fail "auto: a tick switched off printed '$out'"
  sleep 1
  [ ! -e "$w/state/lane.review-shelf" ] || fail "auto: shelved with config/review-shelf reading off"
  rm -f "$w/config/review-shelf"
  FM_TEST_SETTLE=3600 run_shelf "$w" tick >/dev/null
  sleep 1
  [ ! -e "$w/state/lane.review-shelf" ] || fail "auto: shelved before the report settled"
  FM_TEST_SETTLE=0 run_shelf "$w" tick >/dev/null
  wait_report "$w" auto
  out=$(FM_TEST_SETTLE=0 run_shelf "$w" tick)
  case "$out" in *"shelved lane: fm/lane"*"waits for a reviewer"*) ;; *) fail "auto: report reads '$out'" ;; esac
  [ -f "$w/state/lane.review-shelf" ] || fail "auto: no record after a default tick"
  pass "the tick shelves an eligible lane by default, not when switched off, and only once its report settles"
}

test_pc02_lane_holder_is_shelved_and_its_lane_signalled_free() {
  local w out head
  w=$(make_world pc02)
  make_pc02_lane "$w"
  head=$(cat "$w/head")
  printf 'state: paused · source: status-log · waiting for an answer\n' > "$w/crew-state"
  out=$(run_shelf "$w" check lane) || fail "pc02: a paused PC02 lane is refused: $out"
  sed -i.bak '/^model=/d' "$w/state/lane.meta"
  run_shelf "$w" check lane >/dev/null && fail "pc02: a lane off PC02 with no review wait is eligible"
  make_pc02_lane "$w"
  printf 'x\n' >> "$w/root/.treehouse/repo-1/3/repo/work.txt"
  out=$(run_shelf "$w" check lane) && fail "pc02: a lane with uncommitted changes is eligible"
  case "$out" in *"uncommitted changes"*) ;; *) fail "pc02: dirty refusal reads '$out'" ;; esac
  git -C "$w/root/.treehouse/repo-1/3/repo" checkout -q -- work.txt
  rm -f "$w/state/lane.busy-state"
  run_shelf "$w" check lane >/dev/null && fail "pc02: a lane whose agent is not proved idle is eligible"
  printf 'v1 gen=gen1 seq=3 state=idle source=claude-hook event=Stop ts=%s\n' "$(date +%s)" > "$w/state/lane.busy-state"
  FM_TEST_SETTLE=0 run_shelf "$w" tick >/dev/null
  wait_report "$w" pc02
  out=$(FM_TEST_SETTLE=0 run_shelf "$w" tick)
  case "$out" in "shelved lane: fm/lane at ${head:0:12} waits for an instruction; its slot is free") ;; *) fail "pc02: tick reads '$out'" ;; esac
  grep -qx 'reason=lane' "$w/state/lane.review-shelf" || fail "pc02: the record lacks reason=lane"
  grep -q 'Shelved to free the PC02 lane' "$w/state/lane.review-shelf.carryover" || fail "pc02: carryover lacks its reason"
  grep -q 'shelved to free the PC02 lane' "$w/state/lane.status" || fail "pc02: no paused status line"
  [ "$(cat "$w/control.log")" = "lane exit" ] || fail "pc02: control calls were '$(cat "$w/control.log")'"
  rm -f "$w/control.log"
  printf '3\n' > "$w/free"
  out=$(FM_TEST_SETTLE=0 run_shelf "$w" tick)
  [ -z "$out" ] || fail "pc02: a lane-reason shelf was offered to a reviewer: '$out'"
  out=$(run_shelf "$w" queue)
  case "$out" in *"PC02 lane released, waiting for an instruction"*) ;; *) fail "pc02: queue reads '$out'" ;; esac
  out=$(FM_HOME="$w" FM_STATE_OVERRIDE="$w/state" FM_CONFIG_OVERRIDE="$w/config" \
    PATH="$w/fakebin:$PATH" "$ROOT/bin/fm-crew-state.sh" lane 2>/dev/null | head -1)
  case "$out" in "state: paused · source: review-shelf · shelved to free the PC02 lane"*) ;; *) fail "pc02: crew state reads '$out'" ;; esac
  [ ! -e "$w/control.log" ] || fail "pc02: the lane was relaunched without an instruction"
  pass "a finished or paused PC02 worker is shelved with its work and notes, and its lane is signalled free, not queued for review"
}

test_pc02_lane_relaunch_waits_for_the_lane() {
  local w out
  w=$(make_world pc02wait)
  make_pc02_lane "$w"
  shelve_lane "$w"
  printf 'other-qwen\n' > "$w/pc02.holder"
  mkdir -p "$w/state/lane.inbox"
  printf 'carry on\n' > "$w/state/lane.inbox/1.msg"
  out=$(run_shelf "$w" tick)
  case "$out" in "lane is ready to relaunch but waits for the PC02 lane (held by other-qwen)") ;; *) fail "wait: tick reads '$out'" ;; esac
  out=$(run_shelf "$w" tick)
  [ -z "$out" ] || fail "wait: the wait was reported twice: '$out'"
  sleep 1
  [ ! -e "$w/control.log" ] || fail "wait: relaunched while another task held the PC02 lane"
  out=$(run_shelf "$w" resume lane) && fail "wait: a manual resume ignored the held lane"
  case "$out" in "waiting-lane lane: the PC02 lane is held by other-qwen") ;; *) fail "wait: resume reads '$out'" ;; esac
  rm -f "$w/pc02.holder"
  run_shelf "$w" tick >/dev/null
  wait_report "$w" wait
  out=$(run_shelf "$w" tick)
  case "$out" in *"relaunched lane: firstmate sent it an instruction"*) ;; *) fail "wait: tick reads '$out'" ;; esac
  grep -q 'free the PC02 lane for another job' "$w/control.log" || fail "wait: the relaunch note lacks its reason"
  [ ! -e "$w/state/lane.review-shelf" ] || fail "wait: the record survived the relaunch"
  pass "a shelved PC02 worker relaunches on an instruction only once the PC02 lane is free"
}

test_shelved_lane_reads_as_paused_and_teardown_clears_it() {
  local w out
  w=$(make_world crew)
  shelve_lane "$w"
  out=$(FM_HOME="$w" FM_STATE_OVERRIDE="$w/state" FM_CONFIG_OVERRIDE="$w/config" \
    PATH="$w/fakebin:$PATH" "$ROOT/bin/fm-crew-state.sh" lane 2>/dev/null | head -1)
  case "$out" in "state: paused · source: review-shelf · shelved for review"*"waiting for a reviewer"*) ;; *) fail "crew: crew state reads '$out'" ;; esac
  # shellcheck disable=SC2016 # matches the literal variable names in fm-teardown.sh
  grep -q '"\$STATE/\$ID.review-shelf" "\$STATE/\$ID.review-shelf.carryover"' "$ROOT/bin/fm-teardown.sh" \
    || fail "crew: teardown does not clear the shelf record and carryover"
  pass "crew state reports a shelved lane as paused on the review shelf"
}

fm_test_run \
  test_check_admits_only_a_quiet_validated_lane_waiting_for_review \
  test_shelve_keeps_the_work_stops_the_agent_and_frees_the_slot \
  test_refused_or_failed_shelve_leaves_the_agent_running \
  test_queue_asks_for_reviewers_oldest_first_within_free_slots \
  test_claim_stops_the_ask_and_a_lost_reviewer_requeues \
  test_recorded_review_relaunches_the_same_lane_with_its_carryover \
  test_inconclusive_review_requeues_without_relaunching \
  test_a_steer_relaunches_and_a_failed_relaunch_stops_retrying \
  test_tick_shelves_by_default_unless_off_and_only_once_settled \
  test_pc02_lane_holder_is_shelved_and_its_lane_signalled_free \
  test_pc02_lane_relaunch_waits_for_the_lane \
  test_shelved_lane_reads_as_paused_and_teardown_clears_it
