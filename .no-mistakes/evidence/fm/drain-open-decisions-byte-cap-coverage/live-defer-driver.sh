set -u
R=$1
. "$R/tests/lib.sh"; . "$R/tests/wake-helpers.sh"
ROOT=$R; TMP_ROOT=$(fm_test_tmproot dfr); WATCH=$R/bin/fm-watch.sh
eval "$(sed -n '/^pe_case()/,/^# --- Test 1:/p' "$R/tests/fm-wake-pair-dedup.test.sh")"
dir=$(make_case d); state=$dir/state
printf 'blocked: waiting on lavish review\n' > $state/delivery-src.status
seed_captured_procevent_result "$dir" delivery-src || { echo SEEDFAIL; exit 1; }
watch_bg "$dir" $dir/w1; wait_for_exit $! 300; echo "cycle1: $(cat $dir/w1)"
DRAIN=$R/bin/fm-wake-drain.sh
consume_rows() { # drain nobody reads, then ack the queue rows; presents nothing to a supervisor
  FM_STATE_OVERRIDE=$state FM_WAKE_DRAIN_CAPTURE_ONLY=1 "$DRAIN" >$dir/c.out 2>$dir/c.err
  a=$(sed -n 's/^WAKE_ACK_REQUIRED:.*\(--ack-through [0-9]* --recovery-generation [A-Za-z0-9._-]*\)$/\1/p' $dir/c.err | tail -1)
  FM_STATE_OVERRIDE=$state "$DRAIN" $a >/dev/null 2>&1; echo "capture-only drain, then queue ack rc=$? ($a)"; }
cycle() { watch_bg "$dir" $dir/$1 1; p=$!; sleep 8
  if is_live_non_zombie $p; then live=yes; else live=no; fi; kill $p 2>/dev/null; wait $p 2>/dev/null
  echo "$1: still_supervising=$live out='$(sed "s#$dir#HOME#g" $dir/$1)' signal_records=$(queue_kind_count $state signal)"; }
for n in 1 2 3 4 5 6; do
  watch_bg "$dir" $dir/p$n 0; p=$!; sleep 12
  if is_live_non_zombie $p; then live=yes; else live=no; fi; kill $p 2>/dev/null; wait $p 2>/dev/null
  echo "pre-drain start $n: still_supervising=$live out='$(cat $dir/p$n)' signal_records=$(queue_kind_count $state signal) seen_markers=$(ls -a $state | grep -c '^\.seen-delivery')"
  [ $live = yes ] && break
done
grep -iE 'resurface|defer' $state/.watch-triage.log | tail -3 | sed "s#$dir#HOME#g"
pe_case "$dir" handled delivery-src 1 >/dev/null && echo "handled delivery-src 1 (never drained, so never presented)"
for n in 1 2 3 4 5 6; do
  watch_bg "$dir" $dir/a$n 0; p=$!; for i in $(seq 120); do is_live_non_zombie $p || break; sleep 0.1; done; kill $p 2>/dev/null; wait $p 2>/dev/null
  echo "after handled start $n: out='$(sed "s#$dir#HOME#g" $dir/a$n)' signal_records=$(queue_kind_count $state signal)"
  [ "$(queue_kind_count $state signal)" -gt 0 ] && break
done
