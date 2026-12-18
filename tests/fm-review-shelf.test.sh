#!/usr/bin/env bash
# Tests for bin/fm-review-shelf.sh: the eligibility check, the shelve
# transition, the reviewer queue, and the tick that relaunches a shelved lane
# once its review is recorded.
#
# The review loop, lane capacity, and agent control are faked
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
if [ -f "$world/park-during-lease" ]; then
  : > "$world/state/\$(cat "$world/park-during-lease").review-park"
fi
if [ -f "$world/after-lease-touch" ]; then
  : > "$world/\$(cat "$world/after-lease-touch")"
fi
printf '%s\n' "$world/root/.treehouse/repo-1/\${2:-3}/repo"
SH
  cat > "$fakebin/fm-crew-state.sh" <<SH
#!/usr/bin/env bash
cat "$world/crew-state" 2>/dev/null || echo 'state: done · source: status-log · validated'
SH
  cat > "$fakebin/fm-control.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$world/control.log"
if [ "\${2:-}" = relaunch ] && grep -qx 'resuming=1' "$world/state/lane.review-shelf" 2>/dev/null; then
  : > "$world/saw-resuming"
fi
if [ "\${2:-}" = relaunch ] && [ "\${3:-}" = --note-file ]; then cat "\$4" >> "$world/control.log"; fi
[ ! -e "$world/control.fail" ] || { echo "error: control refused"; exit 1; }
SH
  cat > "$fakebin/fm-review-loop.sh" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = status ] || exit 2
if [ -f "$world/loop-\$2" ]; then cat "$world/loop-\$2"; else cat "$world/loop"; fi
SH
  cat > "$fakebin/fm-capacity.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --admit ]; then [ ! -e "$world/capacity.full" ] || exit 1; exit 0; fi
printf 'capacity: free_lanes=%s reason=ok lanes=8 target=8\n' "\$(cat "$world/free" 2>/dev/null || echo unknown)"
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
  chmod +x "$fakebin"/*
  printf '%s\n' "$world"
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
    FM_REVIEW_SHELF_SETTLE_SECS="${FM_TEST_SETTLE:-300}" \
    PATH="$world/fakebin:$PATH" "$SHELF" "$@"
}

# A home whose ship lane has landed on origin, so the real bin/fm-teardown.sh
# admits it, and which carries a shelf record and carryover note for the lane.
make_landed_world() {
  local name=$1 w fakebin
  w="$TMP_ROOT/$name"; fakebin="$w/fakebin"
  mkdir -p "$w/state" "$w/config" "$w/data" "$fakebin"
  for t in treehouse tmux; do printf '#!/usr/bin/env bash\nexit 0\n' > "$fakebin/$t"; done
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 0 (showing first 0)" "pull_requests[]: []"; exit 0 ;;
  "pr view") echo "error: pull request not found" >&2; exit 1 ;;
esac
exit 0
SH
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr view") echo "error: pull request not found" >&2; exit 1 ;;
esac
exit 0
SH
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin"/*
  git init -q --bare "$w/origin.git"
  git -C "$w/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$w/origin.git" "$w/_seed"
  git -C "$w/_seed" commit -q --allow-empty -m baseline
  git -C "$w/_seed" push -q origin main
  rm -rf "$w/_seed"
  git clone -q "$w/origin.git" "$w/project"
  git -C "$w/project" remote set-head origin main 2>/dev/null || true
  git -C "$w/project" worktree add -q -b fm/lane "$w/wt" main
  git -C "$w/wt" commit -q --allow-empty -m work
  git -C "$w/wt" push -q origin fm/lane
  git -C "$w/project" fetch -q origin
  fm_write_meta "$w/state/lane.meta" \
    "window=firstmate:fm-lane" "endpoint_task_id=lane" \
    "worktree=$w/wt" "project=$w/project" \
    "kind=ship" "mode=no-mistakes"
  touch "$w/state/.last-watcher-beat"
  printf 'shelved_at=%s\nhead=%s\nbranch=fm/lane\n' "$(date +%s)" "$(git -C "$w/wt" rev-parse HEAD)" \
    > "$w/state/lane.review-shelf"
  printf 'Shelved for review.\n' > "$w/state/lane.review-shelf.carryover"
  printf '%s\n' "$w"
}

# Adds a second eligible ship lane (lane2) in its own pool slot to a world.
add_second_lane() {  # <world>
  local world=$1 wt2
  wt2="$world/root/.treehouse/repo-1/4/repo"
  git -C "$world/project" worktree add -q -b fm/lane2 "$wt2" main
  printf 'work2\n' > "$wt2/work.txt"
  git -C "$wt2" add work.txt
  git -C "$wt2" commit -q -m work2
  fm_write_meta "$world/state/lane2.meta" \
    "window=fm:fm-lane2" "endpoint_task_id=lane2" "worktree=$wt2" \
    "project=$world/project" "kind=ship" "mode=no-mistakes" "harness=claude" "branch=fm/lane2"
  printf 'gen1\n' > "$world/state/lane2.busy-gen"
  printf 'v1 gen=gen1 seq=3 state=idle source=claude-hook event=Stop ts=%s\n' "$(date +%s)" \
    > "$world/state/lane2.busy-state"
  printf 'done [at=1]: validated, ready for the review loop\n' > "$world/state/lane2.status"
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

  cp "$w/state/lane.status" "$w/status.done"
  printf 'paused [at=2]: waiting on the session limit\n' >> "$w/state/lane.status"
  out=$(run_shelf "$w" check lane) && fail "check: a paused lane is eligible"
  case "$out" in *"has not finished at a ready report"*) ;; *) fail "check: paused refusal reads '$out'" ;; esac
  cp "$w/status.done" "$w/state/lane.status"
  printf 'working [at=2]: editing\n' >> "$w/state/lane.status"
  out=$(run_shelf "$w" check lane) && fail "check: a working lane is eligible"
  case "$out" in *"has not finished at a ready report"*) ;; *) fail "check: working refusal reads '$out'" ;; esac
  cp "$w/status.done" "$w/state/lane.status"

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
  case "$out" in "shelved lane: fm/lane at ${head:0:12}"*) ;; *) fail "shelve: reports '$out'" ;; esac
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
  cp "$w/state/lane.status" "$w/status.done"
  printf 'paused [at=2]: waiting on the session limit\n' >> "$w/state/lane.status"
  run_shelf "$w" shelve lane >/dev/null 2>&1 && fail "refuse: a paused lane was shelved"
  [ ! -e "$w/state/lane.review-shelf" ] || fail "refuse: a refused shelve left a record"
  [ ! -e "$w/control.log" ] || fail "refuse: a refused shelve called agent control"
  cp "$w/status.done" "$w/state/lane.status"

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
  add_second_lane "$w"
  shelve_lane "$w"
  sleep 1
  run_shelf "$w" shelve lane2 >/dev/null 2>&1 || fail "queue: shelving the second lane failed"
  rm -f "$w/control.log"
  printf '0\n' > "$w/free"
  out=$(run_shelf "$w" tick)
  [ -z "$out" ] || fail "queue: no free lane still asked for a reviewer: $out"
  printf '1\n' > "$w/free"
  : > "$w/capacity.full"
  out=$(run_shelf "$w" tick)
  [ -z "$out" ] || fail "queue: an unadmitted tick asked for a reviewer: $out"
  rm -f "$w/capacity.full"
  out=$(run_shelf "$w" tick)
  case "$out" in "ready for a senior reviewer (oldest first): lane - dispatch"*) ;; *) fail "queue: tick reads '$out'" ;; esac
  case "$out" in *lane2*) fail "queue: the second lane was named with one free slot: '$out'" ;; esac
  grep -q '^notified_at=' "$w/state/lane.review-shelf" || fail "queue: the named lane was not stamped"
  ! grep -q '^notified_at=' "$w/state/lane2.review-shelf" || fail "queue: the unnamed lane was stamped"
  out=$(run_shelf "$w" tick)
  case "$out" in *"oldest first): lane2 - dispatch"*) ;; *) fail "queue: the waiting lane was not named next: '$out'" ;; esac
  out=$(run_shelf "$w" tick)
  [ -z "$out" ] || fail "queue: a lane was asked for again inside the window: $out"
  [ ! -e "$w/control.log" ] || fail "queue: the queue tick called agent control"
  pass "the queue names at most free_lanes shelved lanes, oldest first, and not again inside the window"
}

test_claim_stops_the_ask_and_a_lost_reviewer_requeues() {
  local w out
  w=$(make_world claim)
  shelve_lane "$w"
  run_shelf "$w" claim lane rev >/dev/null 2>&1 && fail "claim: a reviewer with no task record was accepted"
  fm_write_meta "$w/state/rev.meta" "kind=scout" "window=fm:fm-rev"
  out=$(run_shelf "$w" claim lane rev) || fail "claim: failed: $out"
  grep -qx 'claimed_by=rev' "$w/state/lane.review-shelf" || fail "claim: not recorded"
  out=$(run_shelf "$w" queue)
  case "$out" in *"reviewer rev"*) ;; *) fail "claim: queue reads '$out'" ;; esac
  ! grep -q 'revrev' <<<"$out" || fail "claim: queue doubled the reviewer label: '$out'"
  ! grep -q 'waiting for a reviewer' <<<"$out" || fail "claim: queue still asks for a reviewer: '$out'"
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

test_tick_shelves_only_when_opted_in_and_settled() {
  local w out
  w=$(make_world auto)
  out=$(FM_TEST_SETTLE=0 run_shelf "$w" tick)
  [ -z "$out" ] || fail "auto: a tick without config printed '$out'"
  [ ! -e "$w/state/lane.review-shelf" ] || fail "auto: shelved without config/review-shelf"
  : > "$w/config/review-shelf"
  FM_TEST_SETTLE=3600 run_shelf "$w" tick >/dev/null
  sleep 1
  [ ! -e "$w/state/lane.review-shelf" ] || fail "auto: shelved before the report settled"
  FM_TEST_SETTLE=0 run_shelf "$w" tick >/dev/null
  wait_report "$w" auto
  out=$(FM_TEST_SETTLE=0 run_shelf "$w" tick)
  case "$out" in *"shelved lane: fm/lane"*) ;; *) fail "auto: report reads '$out'" ;; esac
  [ -f "$w/state/lane.review-shelf" ] || fail "auto: no record after an opted-in tick"
  pass "the tick shelves an eligible lane only with config/review-shelf and after its report settles"
}

test_shelved_lane_reads_as_paused_and_claimed() {
  local w out
  w=$(make_world crew)
  shelve_lane "$w"
  out=$(FM_HOME="$w" FM_STATE_OVERRIDE="$w/state" FM_CONFIG_OVERRIDE="$w/config" \
    PATH="$w/fakebin:$PATH" "$ROOT/bin/fm-crew-state.sh" lane 2>/dev/null | head -1)
  case "$out" in "state: paused · source: review-shelf · shelved for review"*"waiting for a reviewer"*) ;; *) fail "crew: crew state reads '$out'" ;; esac
  printf 'claimed_by=rev\nclaimed_at=2\n' >> "$w/state/lane.review-shelf"
  out=$(FM_HOME="$w" FM_STATE_OVERRIDE="$w/state" FM_CONFIG_OVERRIDE="$w/config" \
    PATH="$w/fakebin:$PATH" "$ROOT/bin/fm-crew-state.sh" lane 2>/dev/null | head -1)
  case "$out" in *"reviewer rev"*) ;; *) fail "crew: claimed crew state reads '$out'" ;; esac
  ! grep -q 'revrev' <<<"$out" || fail "crew: crew state doubled the reviewer label: '$out'"
  pass "crew state reports a shelved lane as paused on the review shelf, claimed or not"
}

test_teardown_clears_the_shelf_record_and_carryover() {
  local w out
  w=$(make_landed_world teardown-shelf)
  [ -f "$w/state/lane.review-shelf" ] && [ -f "$w/state/lane.review-shelf.carryover" ] \
    || fail "teardown: the fixture lacks its shelf record or carryover"
  out=$( ( cd "$w" && env -u NO_MISTAKES_GATE \
    FM_HOME="$w" FM_ROOT_OVERRIDE="$ROOT" PATH="$w/fakebin:$PATH" \
    "$ROOT/bin/fm-teardown.sh" lane ) 2>&1 ) || fail "teardown: failed: $out"
  [ ! -e "$w/state/lane.review-shelf" ] || fail "teardown: the shelf record survived"
  [ ! -e "$w/state/lane.review-shelf.carryover" ] || fail "teardown: the carryover note survived"
  [ ! -e "$w/state/lane.meta" ] || fail "teardown: the task record survived"
  pass "teardown clears the shelf record and carryover with the rest of the lane"
}

test_tick_does_not_offer_reviewers_for_resuming_lanes_or_steal_their_slot() {
  local w out fix_loop
  w=$(make_world race)
  add_second_lane "$w"
  shelve_lane "$w"
  sleep 1
  run_shelf "$w" shelve lane2 >/dev/null 2>&1 || fail "race: shelving the second lane failed"
  rm -f "$w/control.log"
  fix_loop="review_loop=on rounds=1 max=3 last=findings last_head=$(cat "$w/head") open=2 next=fix"
  printf '%s\n' "$fix_loop" > "$w/loop-lane"
  printf '%s\n' "$fix_loop" > "$w/loop-lane2"
  printf '1\n' > "$w/free"
  out=$(run_shelf "$w" tick)
  case "$out" in *"ready for a senior reviewer"*) fail "race: tick offered a reviewer while resuming a lane: $out" ;; esac
  case "$out" in *"review recorded for lane2 (next step: fix); it relaunches when a slot frees"*) ;; *) fail "race: second lane past the slot cap reads '$out'" ;; esac
  wait_report "$w" race
  grep -q '^waiting_slot=' "$w/state/lane2.review-shelf" \
    || fail "race: the second lane was not left waiting for a slot: $(cat "$w/state/lane2.review-shelf")"
  grep -q '^lane relaunch' "$w/control.log" || fail "race: the first lane was not relaunched: $(cat "$w/control.log")"
  ! grep -q '^lane2 relaunch' "$w/control.log" || fail "race: the second lane relaunched past the slot cap: $(cat "$w/control.log")"
  out=$(run_shelf "$w" tick)
  case "$out" in *"relaunched lane: the review is recorded (next step: fix)"*) ;; *) fail "race: resume outcome missing: $out" ;; esac
  [ ! -e "$w/state/lane.review-shelf" ] || fail "race: the resumed lane kept its shelf record"

  w=$(make_world raceslots)
  add_second_lane "$w"
  shelve_lane "$w"
  sleep 1
  run_shelf "$w" shelve lane2 >/dev/null 2>&1 || fail "raceslots: shelving the second lane failed"
  rm -f "$w/control.log"
  fix_loop="review_loop=on rounds=1 max=3 last=findings last_head=$(cat "$w/head") open=2 next=fix"
  printf '%s\n' "$fix_loop" > "$w/loop-lane"
  printf '%s\n' "$AT_REVIEW" > "$w/loop-lane2"
  printf '1\n' > "$w/free"
  out=$(run_shelf "$w" tick)
  [ -z "$out" ] || fail "raceslots: a tick resuming one lane with one free slot printed '$out'"
  wait_report "$w" raceslots
  head -1 "$w/control.log" | grep -q '^lane relaunch' || fail "raceslots: the first lane was not relaunched: $(cat "$w/control.log")"
  ! grep -q '^notified_at=' "$w/state/lane2.review-shelf" || fail "raceslots: the second lane was offered despite the slot being resumed"

  w=$(make_world waitingslot)
  shelve_lane "$w"
  printf 'waiting_slot=%s\n' "$(date +%s)" >> "$w/state/lane.review-shelf"
  printf '1\n' > "$w/free"
  out=$(run_shelf "$w" tick)
  [ -z "$out" ] || fail "race: a lane waiting for a slot was offered for review: $out"

  w=$(make_world inboxwait)
  shelve_lane "$w"
  mkdir -p "$w/state/lane.inbox"
  printf 'please rebase\n' > "$w/state/lane.inbox/1.msg"
  printf '1\n' > "$w/free"
  out=$(run_shelf "$w" tick)
  case "$out" in *"ready for a senior reviewer"*) fail "race: an inbox-waiting lane was offered for review: $out" ;; esac
  wait_report "$w" inboxwait
  pass "the tick never offers a reviewer for a lane it is resuming or waiting on, and subtracts its resumed slots"
}

test_shelved_lane_steer_is_exempt_from_watch_escalation_and_cache_guard() {
  local w out err
  w=$(make_world watchsteer)
  shelve_lane "$w"
  mkdir -p "$w/state/lane.inbox"
  printf 'please rebase\n' > "$w/state/lane.inbox/1.msg"
  fm_touch_epoch "$(( $(date +%s) - 600 ))" "$w/state/lane.inbox/1.msg"
  PATH="$w/fakebin:$PATH" FM_HOME="$w" FM_STATE_OVERRIDE="$w/state" \
    FM_CONFIG_OVERRIDE="$w/config" FM_DATA_OVERRIDE="$w/data" \
    FM_TASK_INBOX_GRACE_SECS=1 \
    bash -c '. "$1" && inbox_steer_check fm:fm-lane lane' _ "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1
  [ ! -s "$w/state/.wake-queue" ] \
    || fail "watch: steering a shelved lane queued a stale wake: $(cat "$w/state/.wake-queue")"
  rm -f "$w/state/lane.review-shelf"
  PATH="$w/fakebin:$PATH" FM_HOME="$w" FM_STATE_OVERRIDE="$w/state" \
    FM_CONFIG_OVERRIDE="$w/config" FM_DATA_OVERRIDE="$w/data" \
    FM_TASK_INBOX_GRACE_SECS=1 \
    bash -c '. "$1" && inbox_steer_check fm:fm-lane lane' _ "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1 || true
  grep -q 'stale:' "$w/state/.wake-queue" \
    || fail "watch: the dead-pane fixture did not reproduce a stale wake without the shelf record"

  w=$(make_world sendguard)
  shelve_lane "$w"
  rm -rf "$w/state/lane.inbox"
  printf '60\n' > "$w/config/cache-ttl-seconds"
  : > "$w/state/lane.turn-ended"
  fm_touch_epoch "$(( $(date +%s) - 3600 ))" "$w/state/lane.meta" "$w/state/lane.status" "$w/state/lane.turn-ended"
  err="$w/send.err"
  PATH="$w/fakebin:$PATH" FM_ROOT_OVERRIDE="$w" FM_HOME="$w" \
    FM_STATE_OVERRIDE="$w/state" FM_CONFIG_OVERRIDE="$w/config" FM_DATA_OVERRIDE="$w/data" \
    FM_SEND_SETTLE=0 "$ROOT/bin/fm-send.sh" lane "please resume from the shelf" >/dev/null 2>"$err" \
    || fail "send: steering a shelved lane was refused: $(cat "$err")"
  [ -f "$w/state/lane.inbox/001.msg" ] || fail "send: the shelved-lane steer was not recorded"
  ! grep -q 'fm-control.sh' "$err" || fail "send: the shelved-lane steer advised a raw relaunch: $(cat "$err")"

  w=$(make_world sendguard-noshelf)
  rm -rf "$w/state/lane.inbox"
  printf '60\n' > "$w/config/cache-ttl-seconds"
  : > "$w/state/lane.turn-ended"
  fm_touch_epoch "$(( $(date +%s) - 3600 ))" "$w/state/lane.meta" "$w/state/lane.status" "$w/state/lane.turn-ended"
  err="$w/send.err"
  if PATH="$w/fakebin:$PATH" FM_ROOT_OVERRIDE="$w" FM_HOME="$w" \
    FM_STATE_OVERRIDE="$w/state" FM_CONFIG_OVERRIDE="$w/config" FM_DATA_OVERRIDE="$w/data" \
    FM_SEND_SETTLE=0 "$ROOT/bin/fm-send.sh" lane "please resume from the shelf" >/dev/null 2>"$err"; then
    fail "send: a stale steer to an unshelved lane was not refused"
  fi
  grep -q 'steer refused' "$err" || fail "send: the unshelved stale-steer refusal reads '$(cat "$err")'"
  [ ! -e "$w/state/lane.inbox/001.msg" ] || fail "send: the refused stale steer was still recorded"
  pass "a shelved lane is exempt from watcher dead-pane escalation and routes a stale steer through the shelf resume path"
}

test_resuming_marker_prevents_double_relaunch_of_a_live_worker() {
  local w out
  w=$(make_world resuming)
  shelve_lane "$w"
  : > "$w/control.fail"
  out=$(run_shelf "$w" resume lane --reason "test marker" 2>&1) && fail "resuming: a failed relaunch reported success"
  case "$out" in *"relaunch-failed lane"*) ;; *) fail "resuming: failure reads '$out'" ;; esac
  [ -e "$w/saw-resuming" ] || fail "resuming: the relaunch started before resuming=1 was recorded"
  grep -q '^resume_error=' "$w/state/lane.review-shelf" || fail "resuming: failure did not record resume_error"
  ! grep -q '^resuming=' "$w/state/lane.review-shelf" || fail "resuming: failure kept the resuming marker"

  w=$(make_world crashalive)
  shelve_lane "$w"
  : > "$w/agent.alive"
  printf 'resuming=1\n' >> "$w/state/lane.review-shelf"
  rm -f "$w/control.log"
  out=$(run_shelf "$w" tick)
  [ -z "$out" ] || fail "resuming: settling a live resuming marker printed '$out'"
  [ ! -e "$w/state/lane.review-shelf" ] || fail "resuming: a live crashed resume kept its shelf record"
  [ ! -e "$w/state/lane.review-shelf.carryover" ] || fail "resuming: a live crashed resume kept its carryover"
  [ ! -e "$w/control.log" ] || fail "resuming: a live crashed resume relaunched the live worker again: $(cat "$w/control.log")"

  w=$(make_world crashdead)
  shelve_lane "$w"
  printf 'resuming=1\n' >> "$w/state/lane.review-shelf"
  printf 'review_loop=on rounds=1 max=3 last=findings last_head=%s open=2 next=fix\n' "$(cat "$w/head")" > "$w/loop"
  printf '1\n' > "$w/free"
  run_shelf "$w" tick >/dev/null
  wait_report "$w" crashdead
  out=$(run_shelf "$w" tick)
  case "$out" in *"relaunched lane: the review is recorded (next step: fix)"*) ;; *) fail "resuming: a dead crashed resume did not retry: $out" ;; esac
  [ ! -e "$w/state/lane.review-shelf" ] || fail "resuming: a retried crashed resume kept its shelf record"
  pass "a resuming marker prevents double-relaunch of a live worker and retries only after a confirmed dead agent"
}

test_git_status_errors_refuse_instead_of_reading_clean() {
  local w out real_git
  real_git=$(command -v git)
  w=$(make_world giterr)
  cat > "$w/fakebin/git" <<SH
#!/usr/bin/env bash
if [ -f "$w/git-status-fail" ] && [ "\${1:-}" = -C ] && [ "\${3:-}" = status ]; then exit 128; fi
exec "$real_git" "\$@"
SH
  chmod +x "$w/fakebin/git"
  : > "$w/git-status-fail"
  out=$(run_shelf "$w" check lane) && fail "giterr: a failing git status was read as clean"
  case "$out" in *"git status could not be read"*) ;; *) fail "giterr: refusal reads '$out'" ;; esac
  run_shelf "$w" shelve lane >/dev/null 2>&1 && fail "giterr: shelved with a failing git status"
  [ ! -e "$w/state/lane.review-shelf" ] && [ ! -e "$w/control.log" ] || fail "giterr: a failed status check left a record or stopped the agent"

  w=$(make_world giterr-after-lock)
  cat > "$w/fakebin/git" <<SH
#!/usr/bin/env bash
if [ -f "$w/git-status-fail" ] && [ "\${1:-}" = -C ] && [ "\${3:-}" = status ]; then exit 128; fi
exec "$real_git" "\$@"
SH
  chmod +x "$w/fakebin/git"
  printf 'git-status-fail\n' > "$w/after-lease-touch"
  out=$(run_shelf "$w" shelve lane 2>&1) && fail "giterr: the post-lock status check read a git error as clean"
  case "$out" in *"git status could not be read"*) ;; *) fail "giterr: post-lock refusal reads '$out'" ;; esac
  [ ! -e "$w/state/lane.review-shelf" ] || fail "giterr: a post-lock status failure left a shelf record"
  [ ! -e "$w/state/lane.review-shelf.carryover" ] || fail "giterr: a post-lock status failure left a carryover note"
  [ ! -e "$w/control.log" ] || fail "giterr: a post-lock status failure stopped the agent"
  pass "a git status error refuses the lane at both readiness checks instead of reading as clean"
}

test_shelve_refuses_an_active_no_mistakes_run_and_a_park_that_lands_while_shelving() {
  local w out
  w=$(make_world active-run)
  printf 'state: working · source: run-step · validating (running)\n' > "$w/crew-state"
  out=$(run_shelf "$w" check lane) && fail "m5: a lane with an active no-mistakes run is eligible"
  case "$out" in *"no-mistakes run is active"*) ;; *) fail "m5: active-run refusal reads '$out'" ;; esac
  run_shelf "$w" shelve lane >/dev/null 2>&1 && fail "m5: a lane with an active no-mistakes run was shelved"
  [ ! -e "$w/state/lane.review-shelf" ] && [ ! -e "$w/control.log" ] || fail "m5: an active run lane left a record or stopped the agent"

  printf 'state: failed · source: run-step · run failed\n' > "$w/crew-state"
  out=$(run_shelf "$w" check lane) && fail "m5: a lane with an unresolved no-mistakes run is eligible"
  case "$out" in *"no-mistakes run is active"*) ;; *) fail "m5: unresolved-run refusal reads '$out'" ;; esac

  : > "$w/crew-state"
  out=$(run_shelf "$w" check lane) && fail "m5: an unreadable crew state was treated as no active run"
  case "$out" in *"crew state could not be read"*) ;; *) fail "m5: unreadable crew state refusal reads '$out'" ;; esac
  run_shelf "$w" shelve lane >/dev/null 2>&1 && fail "m5: a lane with an unreadable crew state was shelved"
  [ ! -e "$w/state/lane.review-shelf" ] && [ ! -e "$w/control.log" ] || fail "m5: an unreadable crew state left a record or stopped the agent"

  printf 'error: timed out\n' > "$w/crew-state"
  out=$(run_shelf "$w" check lane) && fail "m5: a malformed crew state was treated as no active run"
  case "$out" in *"crew state could not be read"*) ;; *) fail "m5: malformed crew state refusal reads '$out'" ;; esac

  w=$(make_world park-race)
  printf 'lane\n' > "$w/park-during-lease"
  out=$(run_shelf "$w" shelve lane 2>&1) && fail "m5: shelving succeeded after a park record appeared"
  case "$out" in *"parked on review"*) ;; *) fail "m5: park re-check refusal reads '$out'" ;; esac
  [ ! -e "$w/state/lane.review-shelf" ] || fail "m5: a park race left a shelf record"
  [ ! -e "$w/state/lane.review-shelf.carryover" ] || fail "m5: a park race left a carryover note"
  [ ! -e "$w/control.log" ] || fail "m5: a park race stopped the agent"
  pass "shelving refuses an active no-mistakes run and re-checks for review-parking after taking the inbox lock"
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
  test_tick_shelves_only_when_opted_in_and_settled \
  test_shelved_lane_reads_as_paused_and_claimed \
  test_teardown_clears_the_shelf_record_and_carryover \
  test_tick_does_not_offer_reviewers_for_resuming_lanes_or_steal_their_slot \
  test_shelved_lane_steer_is_exempt_from_watch_escalation_and_cache_guard \
  test_resuming_marker_prevents_double_relaunch_of_a_live_worker \
  test_git_status_errors_refuse_instead_of_reading_clean \
  test_shelve_refuses_an_active_no_mistakes_run_and_a_park_that_lands_while_shelving
