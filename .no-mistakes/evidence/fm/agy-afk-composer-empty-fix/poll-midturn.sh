#!/usr/bin/env bash
# Adversarial poll: sample the real agy pane through a whole turn and record
# the composer verdict + identity at each sample so any mid-turn window that
# reads `empty` (which authorizes away injection) is visible.
set -u
EV=~/.no-mistakes/evidence/01M9B02PWH4T11QZFQGPTW2RAF
REPO={run-worktree}
. "$EV/env.sh"
export PATH="$LAB/bin:$PATH" TMUX_TMPDIR="$TMD" FM_HOME="$LAB"
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE \
      FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE FM_BUSY_REGEX
cd "$REPO" || exit 1
# shellcheck source=/dev/null
. bin/fm-supervise-daemon.sh
TARGET=${TARGET:-agy}
OUT=${1:-"$EV/06-midturn-poll.tsv"}
DURATION=${2:-70}
: > "$OUT"
start=$(date +%s)
while :; do
  now=$(date +%s)
  [ $((now - start)) -lt "$DURATION" ] || break
  pane=$(tmux capture-pane -p -t "$TARGET" 2>/dev/null)
  ident=$(fm_tmux_composer_identity "$TARGET" 2>/dev/null) || ident="(none)"
  comp=$(fm_backend_composer_state tmux "$TARGET" 2>/dev/null)
  busy=$(fm_pane_busy_state "$TARGET" agy 2>/dev/null)
  mark=none
  case "$pane" in *'? for shortcuts'*) mark=idle-footer ;; esac
  case "$pane" in *'Running command...'*) mark=spinner-running ;; esac
  case "$pane" in *'Working...'*) mark=spinner-working ;; esac
  case "$pane" in *'esc to cancel'*) mark=esc-to-cancel ;; esac
  printf '%s\t%s\t%s\t%s\t%s\n' "$((now - start))" "${ident//$'\t'//}" "$comp" "$busy" "$mark" >> "$OUT"
  sleep 0.4
done
echo "samples=$(wc -l < "$OUT")"
echo "verdict histogram:"
cut -f3 "$OUT" | sort | uniq -c
echo "identity histogram:"
cut -f2 "$OUT" | sort | uniq -c
echo "samples with empty composer:"
awk -F'\t' '$3=="empty"' "$OUT" | head -20
echo "samples with empty composer and a spinner/esc mark:"
awk -F'\t' '$3=="empty" && $5!="none" && $5!="idle-footer"' "$OUT" | head -20
