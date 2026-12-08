#!/usr/bin/env bash
# Sample the real agy pane's composer verdict + identity across a running turn.
# usage: poll-generic.sh <out-tsv> <duration-secs> [prefix]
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
OUT=$1
DURATION=$2
PREFIX=${3:-}
: > "$OUT"
start=$(date +%s); snaps=0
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
  case "$pane" in *'Waiting for'*) mark=waiting ;; esac
  rules=$(printf '%s\n' "$pane" | grep -c '^─\{20,\}') || rules=0
  printf '%s\t%s\t%s\t%s\t%s\trules=%s\n' "$((now - start))" "${ident//$'\t'//}" "$comp" "$busy" "$mark" "$rules" >> "$OUT"
  if [ -n "$PREFIX" ] && [ "$mark" = none ] && [ "$snaps" -lt 2 ]; then
    snaps=$((snaps + 1))
    printf '%s\n' "$pane" > "$EV/${PREFIX}-nomarker-$snaps.plain"
    tmux capture-pane -p -e -t "$TARGET" > "$EV/${PREFIX}-nomarker-$snaps.ansi" 2>/dev/null
  fi
  sleep 0.5
done
echo "samples=$(wc -l < "$OUT")"
echo "collapsed timeline (count start identity verdict busy mark rules):"
uniq -f1 -c "$OUT"
echo "empty samples:"
awk -F'\t' '$3=="empty"' "$OUT" | head -20
echo "snapshots=$snaps"
