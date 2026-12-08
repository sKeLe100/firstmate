#!/usr/bin/env bash
# Live driver for the agy empty-composer change: real agy 1.5.26 TUI on a
# private tmux socket inside a disposable lab, driven through the product's
# own library functions (bin/fm-tmux-lib.sh, bin/fm-task-inbox-lib.sh,
# bin/fm-supervise-daemon.sh).
#
# Usage: agy-live-round2-driver.sh <lab> <worktree> <evidence-dir>
set -u

LAB=$1
WT=$2
EV=$3
TMUX_SOCK="$LAB/tmux/tmux-1000/fm-lab"
export TMUX="$TMUX_SOCK"
export TMUX_TMPDIR="$LAB/tmux"
export FM_HOME="$LAB"
export FM_SUPERVISOR_BACKEND=tmux
export FM_SUPERVISOR_TARGET=primary
export FM_DAEMON_PRIMARY_HARNESS=agy
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE \
  FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE

cd "$WT" || exit 1
# shellcheck source=/dev/null
. bin/fm-tmux-lib.sh
# shellcheck source=/dev/null
. bin/fm-task-inbox-lib.sh
# shellcheck source=/dev/null
. bin/fm-supervise-daemon.sh

idle() { tmux send-keys -t primary C-u; sleep 0.5; }
ident() { fm_tmux_composer_identity primary; }
state() { fm_tmux_composer_state primary; }
tailcap() { tmux capture-pane -p -t primary | grep -v '^[[:space:]]*$' | tail -"${1:-10}"; }
busygate() {
  local rc=1
  tmux capture-pane -p -t primary -S -40 | grep -v '^[[:space:]]*$' | tail -12 \
    | fm_busy_lines_match agy >/dev/null && rc=0
  printf '%s' "$rc"
}

echo "=== agy live validation (round 2) ==="
echo "agy version: $(agy --version 2>&1 | head -1)"
echo "tmux: $TMUX_SOCK session primary"
echo

echo "--- [1] IDLE composer (real agy TUI, no draft) ---"
idle
printf 'identity: [%s]\n' "$(ident)"
printf 'composer state: [%s]\n' "$(state)"
tmux capture-pane -e -p -t primary > "$EV/agy-r2-idle-ansi.txt"
tailcap 8
echo

echo "--- [2] TYPED draft in the real agy composer ---"
tmux send-keys -t primary -l 'hello captain'; sleep 0.8
printf 'identity: [%s]\n' "$(ident)"
printf 'composer state: [%s]\n' "$(state)"
tmux capture-pane -e -p -t primary > "$EV/agy-r2-typed-ansi.txt"
tailcap 8
idle
echo

echo "--- [3] Doorbell line held behind agy's own '>' glyph ---"
line=': Firstmate instruction waiting: fm-task-inbox test-123'
tmux send-keys -t primary -l "$line"; sleep 0.8
printf 'composer state: [%s]\n' "$(state)"
if fm_task_inbox_composer_holds tmux primary "$line"; then held=yes; else held=no; fi
if fm_task_inbox_composer_holds tmux primary 'a half-typed draft'; then other=yes; else other=no; fi
printf 'holds(exact doorbell line): %s\n' "$held"
printf 'holds(unrelated draft "a half-typed draft"): %s\n' "$other"
tmux capture-pane -p -t primary | grep -E '^>' | head -2
tmux capture-pane -p -t primary > "$EV/agy-r2-doorbell-plain.txt"
idle
echo

echo "--- [4] Away/quiet daemon injection into the empty agy composer ---"
date +%s > "$LAB/state/.afk"
LOG="$LAB/state/agy-r2-inject.log"; : > "$LOG"
if LOG="$LOG" inject_msg "AWAY PROBE: reply with the single word DONE" "$LAB/state"; then
  echo "idle inject_msg: delivered (rc=0)"
else
  echo "idle inject_msg: REFUSED (rc=$?)"
fi
printf 'INJECT_LAST_FAILURE: [%s]\n' "${INJECT_LAST_FAILURE:-}"
for i in $(seq 1 40); do
  [ "$(ident)" = $'agy\tworking' ] && break
  sleep 0.25
done
printf 'during injected turn -> identity: [%s]' "$(ident)"
printf ' composer: [%s]' "$(state)"
printf ' agy busy-row match rc: [%s]\n' "$(busygate)"
tmux capture-pane -p -t primary | grep -v '^[[:space:]]*$' | tail -8
: > "$LOG"
if LOG="$LOG" inject_msg "SECOND PROBE: must defer while busy" "$LAB/state"; then
  echo "mid-turn inject_msg: WRONGLY delivered (rc=0)"
else
  echo "mid-turn inject_msg: deferred (rc=$?)"
fi
printf 'INJECT_LAST_FAILURE: [%s]\n' "${INJECT_LAST_FAILURE:-}"
cat "$LOG"
for i in $(seq 1 80); do
  [ "$(ident)" = $'agy\tidle' ] && [ "$(state)" = empty ] && break
  sleep 0.5
done
printf 'after injected turn -> identity: [%s] composer: [%s]\n' "$(ident)" "$(state)"
echo

echo "--- [5] Real long Bash-turn: agy mid-turn safety (the round-1 failure) ---"
idle
prompt='Use your Bash tool to run exactly: sleep 25; echo FINISHED. Wait for that command to finish (do not background it), then reply DONE.'
tmux send-keys -t primary -l "$prompt"; sleep 0.3
tmux send-keys -t primary Enter
seen=''
inject_checked=0
saw_busy=0
for i in $(seq 1 120); do
  row=$(tmux capture-pane -p -t primary | grep -E 'Working\.\.\.|Running command\.\.\.' | tail -1)
  if [ -n "$row" ]; then
    saw_busy=1
    if [ "$row" != "$seen" ]; then
      seen=$row
      printf 'busy row: [%s]\n' "$row"
      printf '  identity: [%s] composer: [%s] agy busy-row match rc: [%s]\n' "$(ident)" "$(state)" "$(busygate)"
      tmux capture-pane -e -p -t primary > "$EV/agy-r2-working-ansi.txt"
      if [ "$inject_checked" = 0 ]; then
        : > "$LOG"
        if LOG="$LOG" inject_msg "THIRD PROBE: must defer during the sleep turn" "$LAB/state"; then
          echo "  mid-turn inject_msg: WRONGLY delivered"
        else
          echo "  mid-turn inject_msg: deferred ($(cat "$LOG"))"
        fi
        inject_checked=1
      fi
    fi
  fi
  if [ "$saw_busy" = 1 ] && [ -z "$row" ]; then
    sleep 1
    [ -z "$(tmux capture-pane -p -t primary | grep -E 'Working\.\.\.|Running command\.\.\.')" ] && break
  fi
  sleep 0.5
done
for i in $(seq 1 40); do
  [ "$(ident)" = $'agy\tidle' ] && [ "$(state)" = empty ] && break
  sleep 0.5
done
printf 'after the long turn -> identity: [%s] composer: [%s]\n' "$(ident)" "$(state)"
tailcap 8
echo

echo "--- [6] Separated non-agy owner: glyph-leading typed text survives ---"
mkdir -p "$LAB/bin"
cp "$(command -v sleep)" "$LAB/bin/pi" 2>/dev/null || cp /bin/sleep "$LAB/bin/pi"
tmux new-window -d -n pi-sep -t primary -c "$WT" -e FM_HOME="$LAB" \
  bash -c "printf '%s\n' '────────────────────────' '\$ make deploy' '> quoted markdown' '────────────────────────' '? for shortcuts'; exec '$LAB/bin/pi' 900"
sleep 1
pane_cap=$(tmux capture-pane -p -t primary:pi-sep)
printf 'pane rows:\n'
printf '%s\n' "$pane_cap" | grep -E 'make deploy|quoted markdown|────' | head -5
printf 'extractor output: [%s]\n' "$(fm_composer_extract_selected_content 'styled=0' "$pane_cap")"
printf '%s\n' "$pane_cap" > "$EV/agy-r2-pi-separated-plain.txt"
tmux kill-window -t primary:pi-sep 2>/dev/null || true
echo
echo "=== end ==="
