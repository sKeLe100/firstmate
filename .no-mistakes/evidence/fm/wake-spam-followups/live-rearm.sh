#!/usr/bin/env bash
# Live drive: rearm-resurface bound and recovery after an interrupted handling
# turn, against the real bin/fm-watch.sh in a disposable marked lab home, with a
# real private tmux server (the lab primary's socket) present.
set -u
ROOT={run-worktree}
cd "$ROOT" || exit 1
PASS=0
FAIL=0
say() { printf '%s\n' "$*"; }
ok() { PASS=$((PASS + 1)); say "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); say "FAIL: $*"; }

LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX") || exit 1
cleanup() {
  [ -n "${FRESH_PID:-}" ] && kill -TERM "$FRESH_PID" 2>/dev/null
  [ -n "${FRESH_PID:-}" ] && wait "$FRESH_PID" 2>/dev/null
  TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab kill-server 2>/dev/null
  rm -rf "$LAB"
}
trap cleanup EXIT
bin/fm-lab-home.sh create "$LAB" >/dev/null || exit 1
STATE="$LAB/state"
mkdir -p "$LAB/tmux" "$LAB/data"
# Real private tmux server on the lab socket: the watcher's tmux reads are real,
# and it owns no fleet pane.
TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab new-session -d -s primary -c "$ROOT" 'sleep 7200' || exit 1

fmrun() { # <state> <cmd...>
  local state=$1
  shift
  env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE \
    -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE \
    -u FM_PROJECTS_OVERRIDE \
    FM_HOME="$LAB" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$LAB/data" \
    FM_CONFIG_OVERRIDE="$LAB/config" TMUX_TMPDIR="$LAB/tmux" "$@"
}

append_wake() { # <state> <kind> <key> <payload>
  fmrun "$1" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_append "$2" "$3" "$4"' _ "$ROOT" "$2" "$3" "$4"
}

settle_episode() { # <state>
  fmrun "$1" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_recovery_marker_begin_handling "$2/.watcher-down" || exit 1
    fm_recovery_marker_handling_settled "$2/.watcher-down"
  ' _ "$ROOT" "$1"
}

streak() { sed -n '1s/.*\t//p' "$STATE/.rearm-resurface-streak" 2>/dev/null; }

# One handling-successor cycle: start the real watcher, let the host settle the
# handled turn mid-loop, then record whether the cycle closed on a wake or
# stayed live and supervising.
run_successor_cycle() { # <label> <out>
  local label=$1 out=$2 i=0
  rm -f "$STATE/.last-watcher-beat"
  fmrun "$STATE" env FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 \
    FM_HEARTBEAT=999999 FM_WATCH_HANDLING_SUCCESSOR=1 \
    "$ROOT/bin/fm-watch.sh" > "$out" 2>&1 &
  FRESH_PID=$!
  while [ "$i" -lt 80 ] && [ ! -e "$STATE/.last-watcher-beat" ]; do
    kill -0 "$FRESH_PID" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  settle_episode "$STATE"
  i=0
  while [ "$i" -lt 150 ] && kill -0 "$FRESH_PID" 2>/dev/null; do
    sleep 0.1
    i=$((i + 1))
  done
  if kill -0 "$FRESH_PID" 2>/dev/null; then
    sleep 2
    say "[$label] still live after settle, no wake delivered (streak=$(streak))"
    kill -TERM "$FRESH_PID" 2>/dev/null
    wait "$FRESH_PID" 2>/dev/null
    FRESH_PID=
    return 10
  fi
  wait "$FRESH_PID" 2>/dev/null
  local rc=$?
  FRESH_PID=
  say "[$label] exit=$rc output: $(tr '\n' '|' < "$out")"
  return 0
}

say "===== S1: handling successor rearm-resurface is bounded ====="
append_wake "$STATE" check seed 'check: seed wake the model cannot drain' \
  || { bad "could not seed the durable wake"; exit 1; }
queue_before=$(cat "$STATE/.wake-queue")
say "seeded queue: $queue_before"

for cyc in 1 2 3 4 5 6; do
  run_successor_cycle "cycle$cyc" "/tmp/live-rearm.c$cyc.out"
  rc=$?
  out="/tmp/live-rearm.c$cyc.out"
  case $cyc in
    1|2|3)
      if [ "$rc" -eq 0 ] && [ "$(tr -d '\n' < "$out")" = 'check: rearm-resurface' ]; then
        ok "cycle $cyc delivered the ordinary bounded resurface"
      else
        bad "cycle $cyc did not deliver exactly 'check: rearm-resurface'"
      fi
      ;;
    4)
      if [ "$rc" -eq 0 ] && grep -qF 'check: rearm-resurface stalled' "$out"; then
        ok "cycle 4 escalated once with the distinct stalled reason at the bound (streak=$(streak))"
      else
        bad "cycle 4 did not escalate with 'check: rearm-resurface stalled'"
      fi
      ;;
    5|6)
      if [ "$rc" -eq 10 ] && ! grep -q 'check: rearm-resurface' "$out"; then
        ok "cycle $cyc stayed live and absorbing after the bound (streak=$(streak))"
      else
        bad "cycle $cyc did not stay live without a wake"
      fi
      ;;
  esac
done
[ "$(cat "$STATE/.wake-queue")" = "$queue_before" ] \
  && ok "bounded successor resurfacing never dropped or rewrote the durable wake" \
  || bad "bounded successor resurfacing changed the durable queue"

say "===== S1b: a new wake restores ordinary delivery after the bound ====="
append_wake "$STATE" check second 'check: a new wake arrived' \
  || bad "could not append a new wake"
run_successor_cycle "after-new-wake" /tmp/live-rearm.after.out
if grep -qF 'check: rearm-resurface' /tmp/live-rearm.after.out \
   && ! grep -qF 'stalled' /tmp/live-rearm.after.out; then
  ok "a new queue row reset the bound and delivered an ordinary resurface (streak=$(streak))"
else
  bad "a new queue row did not restore ordinary resurface delivery"
fi

say "===== S2: interrupted handling turn still resurfaces the durable row ====="
STATE2="$LAB/state2"
mkdir -p "$STATE2"
append_wake "$STATE2" stale 'fm-remote:demo:p1' \
  'stale: fm-remote:demo:p1 (idle 10s, possible wedge, escalation 1)' \
  || bad "could not seed the presented stale wake"
fmrun "$STATE2" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_recovery_transition "$2/.watcher-down" arm-check' \
  _ "$ROOT" "$STATE2" || bad "fixture: arm-check transition failed"
fmrun "$STATE2" "$ROOT/bin/fm-wake-drain.sh" > /tmp/live-rearm.drain.out 2> /tmp/live-rearm.drain.err \
  || bad "drain failed"
say "drain presented: $(grep -c 'fm-remote:demo:p1' /tmp/live-rearm.drain.out) row(s)"
fmrun "$STATE2" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_recovery_transition "$2/.watcher-down" publish' \
  _ "$ROOT" "$STATE2" || bad "fixture: watcher-close publish failed"
marker=$(cat "$STATE2/.watcher-down" 2>/dev/null)
case "$marker" in
  pending:downtime:*|announced:downtime:*) ok "watcher close republished the episode as deliverable downtime: $marker" ;;
  *) bad "watcher close did not republish downtime (marker: $marker)" ;;
esac
rm -f "$STATE2/.last-watcher-beat"
fmrun "$STATE2" env FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 \
  FM_HEARTBEAT=999999 "$ROOT/bin/fm-watch.sh" > /tmp/live-rearm.recovery.out 2>&1 &
FRESH_PID=$!
i=0
while [ "$i" -lt 150 ] && kill -0 "$FRESH_PID" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
if kill -0 "$FRESH_PID" 2>/dev/null; then
  bad "the re-arm after an interrupted handling turn stayed silent: $(cat /tmp/live-rearm.recovery.out)"
  kill -TERM "$FRESH_PID" 2>/dev/null
  wait "$FRESH_PID" 2>/dev/null
else
  wait "$FRESH_PID" 2>/dev/null
  if grep -qF 'check: rearm-resurface' /tmp/live-rearm.recovery.out; then
    ok "the re-arm after an interrupted handling turn still resurfaced the presented outcome"
  else
    bad "the re-arm after an interrupted handling turn delivered nothing: $(cat /tmp/live-rearm.recovery.out)"
  fi
fi
FRESH_PID=
grep -F 'fm-remote:demo:p1' "$STATE2/.wake-queue" >/dev/null \
  && ok "the interrupted handling turn kept its durable wake row" \
  || bad "the interrupted handling turn lost its durable wake row"

say "===== SUMMARY rearm: pass=$PASS fail=$FAIL ====="
[ "$FAIL" -eq 0 ]
