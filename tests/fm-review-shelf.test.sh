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
printf '%s\n' "$world/root/.treehouse/repo-1/\${2:-3}/repo"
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
  test_teardown_clears_the_shelf_record_and_carryover
