#!/usr/bin/env bash
# usage: drive.sh <repo-root>  -- real drain + watcher + procevent against disposable homes
set -u
R=$1
. "$R/tests/lib.sh"; . "$R/tests/wake-helpers.sh"
ROOT=$R; TMP_ROOT=$(fm_test_tmproot drv); WATCH=$R/bin/fm-watch.sh; DRAIN=$R/bin/fm-wake-drain.sh
eval "$(sed -n '/^pe_case()/,/^# --- Test 1:/p' "$R/tests/fm-wake-pair-dedup.test.sh")"
cap=$(printf '%0180d' 0)
drain() { env FM_STATE_OVERRIDE="$state" "$@" "$DRAIN"; }
ack() { # acknowledge queue rows as the supervisor would, using the drain's own printed command
  local a; a=$(grep -o -- '--ack-through [0-9]* --generation [A-Za-z0-9._-]*' "$1" | tail -1)
  [ -z "$a" ] || FM_STATE_OVERRIDE="$state" "$DRAIN" $a >/dev/null 2>&1; echo "queue ack: ${a:-none printed}"; }

scenario_watch() { # <label> <target-task>  : 24 earlier decisions iff over=1
  local over=$1 i dir
  dir=$(make_case "w$over"); state=$dir/state
  if [ "$over" = 1 ]; then for i in $(seq 10 33); do printf 'needs-decision [key=k%s]: pick %s\n' $i $cap > $state/aaa$i.status; prime_status_seen "$state" $state/aaa$i.status; done; fi
  printf 'blocked: waiting on lavish review %s\n' "$cap" > $state/delivery-src.status
  seed_captured_procevent_result "$dir" delivery-src || { echo SEEDFAIL; return; }
  watch_bg "$dir" $dir/w1.out; wait_for_exit $! 300; echo "cycle1: $(head -c 150 $dir/w1.out)"
  # before any drain: fresh decision beside surfaced generation must be deferred
  watch_bg "$dir" $dir/wd.out 1; p=$!; sleep 5; kill $p 2>/dev/null; wait $p 2>/dev/null
  echo "pre-drain cycle: out='$(head -c 150 $dir/wd.out)' signal_records=$(queue_kind_count $state signal)"
  drain > $dir/drain.out 2>$dir/drain.err
  echo "--- drain output (decision lines clipped)"; grep -E 'OPEN DECISIONS|^delivery-src \[|more omitted' $dir/drain.out | cut -c1-110
  echo "target listed in OPEN DECISIONS: $(grep -c '^delivery-src \[key=' $dir/drain.out)"
  pe_case "$dir" handled delivery-src 1 >/dev/null && echo "handled delivery-src 1"
  watch_bg "$dir" $dir/w2.out 1; p=$!; for i in $(seq 1 150); do is_live_non_zombie $p || break; sleep 0.1; done
  kill $p 2>/dev/null; wait $p 2>/dev/null
  echo "post-ack cycle: out='$(sed "s#$dir#HOME#g" $dir/w2.out | head -c 200)' signal_records=$(queue_kind_count $state signal)"
}
echo "=== A over-cap: omitted decision, generation acknowledged"; scenario_watch 1
echo "=== B under-cap control: presented (truncated) decision, generation acknowledged"; scenario_watch 0

announce() { local rc=0; FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_status_append_self_announced "$2" "$3" "$4"; rc=$?; fm_wake_signal_seen_current "$2" "$3"; echo "  append rc=$rc seen_current_rc=$?"' _ "$R/bin/fm-wake-lib.sh" "$state" "$state/$1.status" "resolved [key=$2]: answered: x"; }
echo "=== C answering an omitted vs a presented decision (rc 1 = will still wake)"
dir=$(make_case ans); state=$dir/state
for i in $(seq 10 33); do printf 'needs-decision [key=k%s]: pick %s\n' $i $cap > $state/t$i.status; done
drain >$dir/d.out 2>&1; grep 'more omitted' $dir/d.out
echo " omitted t33:"; announce t33 k33
echo " presented t10:"; announce t10 k10

echo "=== D drains no supervisor reads"
record() { if [ -f $state/.open-decisions-presented ]; then echo "  recorded rows=$(wc -l < $state/.open-decisions-presented)"; else echo "  no record"; fi; }
dir=$(make_case unseen); state=$dir/state; printf 'needs-decision [key=k1]: pick\n' > $state/t1.status
echo " capture-only (away daemon):"; drain FM_WAKE_DRAIN_CAPTURE_ONLY=1 >/dev/null 2>&1; echo "  rc=$?"; record
echo " branch actor:"; printf '1\n' > $state/.branch-eligible-rows; drain FM_SUPERVISION_ACTOR=branch >/dev/null 2>&1; echo "  rc=$?"; record
echo " stdout /dev/full:"; drain >/dev/full 2>$dir/e; echo "  rc=$?"; record
echo " stdout closed:"; drain >&- 2>$dir/e; echo "  rc=$?"; record
echo " announce after only unseen drains:"; announce t1 k1
echo "=== E unusable record path"
dir=$(make_case bad); state=$dir/state; printf 'needs-decision [key=k1]: pick\n' > $state/t1.status
mkdir $state/.open-decisions-presented; drain >$dir/o 2>$dir/e; echo "directory: rc=$? listed=$(grep -c '^t1 ' $dir/o)"; sed "s#$dir#HOME#" $dir/e
announce t1 k1; rmdir $state/.open-decisions-presented
: > $dir/victim; ln -s $dir/victim $state/.open-decisions-presented
printf 'needs-decision [key=k2]: other\n' > $state/t2.status
drain >$dir/o 2>$dir/e; echo "symlink: rc=$? victim_bytes=$(wc -c < $dir/victim)"; sed "s#$dir#HOME#" $dir/e
