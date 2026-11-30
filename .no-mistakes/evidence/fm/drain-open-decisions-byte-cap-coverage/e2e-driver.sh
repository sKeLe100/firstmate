#!/usr/bin/env bash
# usage: e2e.sh <repo-root> <tmp>
set -u
ROOT=$1; T=$2; WT=$3
export -n NO_MISTAKES_GATE; unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE TMUX
LABS=()
newlab() { LAB=$(mktemp -d "$T/lab.XXXXXX"); "$WT/bin/fm-lab-home.sh" create "$LAB" >/dev/null; S=$LAB/state; LABS+=("$LAB"); }
drain() { FM_HOME=$LAB timeout 60 "$ROOT/bin/fm-wake-drain.sh" "$@"; }
pe() { FM_HOME=$LAB FM_PROCEVENT_CLAIM_ROOT=$LAB/claims "$ROOT/bin/fm-procevent.sh" "$@"; }
seen() { FM_HOME=$LAB bash -c '. "$1"; fm_wake_status_mark_current "$2" "$3"' _ "$ROOT/bin/fm-wake-lib.sh" "$S" "$1"; }
watch() { # <seconds> [successor]
  FM_HOME=$LAB FM_PROCEVENT_CLAIM_ROOT=$LAB/claims FM_WATCH_HANDLING_SUCCESSOR=${2:-0} FM_PROCEVENT_SIGNAL_DEFER_GRACE=300 \
    FM_POLL=0.2 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 timeout "$1" "$ROOT/bin/fm-watch.sh" >"$LAB/watch.out" 2>"$LAB/watch.err"
  rc=$?; echo "  watcher rc=$rc $([ $rc = 124 ] && echo '(still waiting: no wake)')"; sed 's/^/  | /' "$LAB/watch.out" | cut -c1-200; }
signals() { awk -F'\t' '$3=="signal"{n++}END{print n+0}' "$S/.wake-queue" 2>/dev/null; }
capture() { pe register lavish "$1" -- /bin/sh -c 'printf "session:\n  file: /a.html\n  status: waiting\n"' >/dev/null; pe reconcile >/dev/null
  for i in $(seq 100); do [ -s "$S/.wake-queue" ] && break; sleep .1; done
  for i in $(seq 50); do pe retire "$1" >/dev/null 2>&1 && break; sleep .1; done; }
pad=$(printf '%0180d' 0)
filler() { for i in $(seq 10 33); do printf 'needs-decision [key=k%s]: pick %s\n' $i $pad > "$S/aaa$i.status"; seen "$S/aaa$i.status"; done; }
show() { grep -E "^($1) \[|more omitted" "$2" | cut -c1-110 | sed 's/^/  > /'; }

pipeline() { # <over|fits>
  newlab; [ "$1" = over ] && filler
  printf 'blocked: waiting on lavish review\n' > "$S/zzz-src.status"
  [ "$1" = over ] && printf 'blocked: waiting on lavish review %s\n' $pad > "$S/zzz-src.status"
  capture zzz-src
  echo " cycle1 (surface check wake):"; watch 30
  echo " cycle2 (not yet drained or acknowledged):"; watch 4 1; echo "  signal records=$(signals)"
  drain >"$LAB/drain.out" 2>"$LAB/drain.err"; echo " drain rc=$?"; show 'zzz-src' "$LAB/drain.out"
  echo "  zzz-src listed in OPEN DECISIONS: $(grep -c '^zzz-src \[key=' "$LAB/drain.out")"
  pe handled zzz-src 1 >/dev/null; echo " handled rc=$?"
  echo " cycle3 (acknowledged):"; watch 8 1; echo "  signal records=$(signals)"
  if [ "$(signals)" != 0 ]; then echo " next drain shows the omitted line:"; drain 2>/dev/null | grep 'waiting on lavish' | head -2 | cut -c1-120 | sed 's/^/  > /'; fi
}
echo "=== S1 over cap: omitted decision, generation acknowledged"; pipeline over
echo "=== S2 fits: presented decision, generation acknowledged"; pipeline fits

if true; then
echo "=== S3 real fm-send --resolve-key over omitted vs presented decision"
for case in omitted presented; do
  newlab; filler
  [ $case = omitted ] && id=zzz-ans || id=000-ans
  printf 'needs-decision [key=a]: first %s\n' $pad > "$S/$id.status"
  td=$("$WT/bin/fm-lab-home.sh" tmux-dir "$LAB"); export TMUX_TMPDIR=$td
  tmux -L fm-lab new-session -d -s lab -n "fm-$id" 'cat'
  printf 'window=lab:fm-%s\nbackend=tmux\nkind=ship\nharness=claude\n' $id > "$S/$id.meta"
  export TMUX="$(tmux -L fm-lab display-message -p '#{socket_path}'),1,0"
  drain >"$LAB/drain.out" 2>/dev/null
  echo " [$case] listed: $(grep -c "^$id \[key=a\]" "$LAB/drain.out")"
  FM_HOME=$LAB timeout 90 "$ROOT/bin/fm-send.sh" $id --resolve-key a 'go with A' >"$LAB/send.out" 2>&1; echo "  fm-send rc=$?"; tail -3 "$LAB/send.out" | cut -c1-200 | sed 's/^/  s /'
  grep -c '^resolved \[key=a\]' "$S/$id.status" | sed 's/^/  resolved lines=/'
  rm -f "$S/$id.meta"
  watch 8 1
  tmux -S "$td/tmux-$(id -u)/fm-lab" kill-server; unset TMUX TMUX_TMPDIR; "$WT/bin/fm-lab-home.sh" teardown "$LAB"
done

echo "=== S4 drains nobody reads do not record a presentation"
newlab; printf 'needs-decision [key=a]: pick one\n' > "$S/t1.status"
m=$S/.open-decisions-presented
st() { echo "  $1: record=$([ -f $m ] && tr '\t' '|' <$m || echo '<none>')"; }
echo 1 > "$S/.branch-eligible-rows"; FM_SUPERVISION_ACTOR=branch drain >/dev/null 2>&1; st "branch drain rc=$?"; rm -f "$S/.branch-eligible-rows"
FM_HOME=$LAB bash -c '. "$1"; handle_wake(){ :; }; handle_durable_wakes "heartbeat" "$2"' _ "$ROOT/bin/fm-supervise-daemon.sh" "$S" >/dev/null 2>&1; st "away daemon handle_durable_wakes rc=$?"
drain >/dev/full 2>"$LAB/e"; st "stdout /dev/full drain rc=$?"
drain >&- 2>"$LAB/e"; st "stdout closed drain rc=$?"
mkdir "$m"; drain >/dev/null 2>"$LAB/e"; echo "  record path is a directory: rc=$?"; grep open-decisions "$LAB/e" | sed 's/^/  e /'; rmdir "$m"
drain >/dev/null 2>&1; st "normal main drain rc=$?"
printf 'resolved [key=a]: done\n' >> "$S/t1.status"; drain >/dev/null 2>&1; st "after resolve rc=$?"

echo "=== S5 presented notes with tabs/backslash/unicode/over-long/stamped text still match"
newlab
printf 'needs-decision [key=a]: tab\there \\n back -- é ✓ .* [x]\n' > "$S/t1.status"
printf 'blocked [key=b]: %s%s\n' $pad $pad > "$S/t2.status"
printf -- 'needs-decision [key=c]: -n leading dash\n' > "$S/t3.status"
drain >/dev/null 2>&1
for t in t1 t2 t3; do FM_HOME=$LAB bash -c '. "$1/fm-wake-lib.sh"; . "$1/fm-classify-lib.sh"; . "$1/fm-watch.sh"; fm_watch_status_change_is_presented "$2"' _ "$ROOT/bin" "$S/$t.status"; echo "  $t presented rc=$?"; done
fi
for l in "${LABS[@]}"; do rm -rf "$l"; done
