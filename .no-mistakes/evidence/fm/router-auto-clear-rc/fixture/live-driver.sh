#!/usr/bin/env bash
# Live driver: runs the real bin/fm-remote-control-restart.sh against disposable
# fake `claude` processes (compiled fixture) under a unique fm-lab name, a private
# lock file and temp dirs. Never touches real router/remote-control processes.
set -u
REPO=$1; EV=$2
S="$REPO/bin/fm-remote-control-restart.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab-rc.XXXXXX")
N="fm-lab-rc-$$"
mkdir -p "$T/bin" "$T/acct1" "$T/acct2" "$T/acctbad" "$T/w1" "$T/w2" "$T/w3" "$T/wn" "$T/claude-code"
gcc -O1 -w -o "$T/bin/claude" "$EV/fixture/fakeclaude.c"
cp "$T/bin/claude" "$T/bin/node"
echo claude.ai >"$T/acct1/authmethod"; echo claude.ai >"$T/acct2/authmethod"; echo apiKey >"$T/acctbad/authmethod"
export FM_RC_LOCK_FILE="$T/restart.lock" FM_RC_EXIT_TIMEOUT=3 FM_RC_KILL_TIMEOUT=2 FM_RC_SETTLE_TIMEOUT=1
export CLAUDECODE=1 CLAUDE_CODE_ENTRYPOINT=cli BAR=from-caller
PASS=0; FAIL=0
ok(){ printf 'PASS  %s\n' "$*"; PASS=$((PASS+1)); }
bad(){ printf 'FAIL  %s\n' "$*"; FAIL=$((FAIL+1)); }
chk(){ local d=$1; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
alive(){ kill -0 "$1" 2>/dev/null; }
# start_router <cwd> <cfg> <extra-env...> -- <argv...>: detached (parent=init), echo pid
start_router(){ local cwd=$1 cfg=$2; shift 2; local -a e=(); while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  ( cd "$cwd" && env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u BAR CLAUDE_CONFIG_DIR="$cfg" ${e[@]+"${e[@]}"} setsid -f "$@" </dev/null >/dev/null 2>&1 )
  local p i; for i in $(seq 50); do p=$(pgrep -nf -- "--name[= ]$N( |$)" ) && [ -n "$p" ] && break; sleep 0.1; done
  # pick newest matching pid with the requested argv0
  pgrep -n -f -- "^$1 .*$N" ; }
killall_lab(){ pkill -TERM -f -- "$N" 2>/dev/null; rm -f "$T"/w*/ignore-int; pkill -TERM -f -- "$N" 2>/dev/null; sleep 0.3; }
run(){ echo "\$ fm-remote-control-restart.sh $*"; OUT=$("$S" "$@" 2>"$T/err"); RC=$?; ERR=$(cat "$T/err"); printf '  rc=%s stdout=%s\n  stderr: %s\n' "$RC" "$OUT" "$(echo "$ERR" | tr '\n' '|')"; }

echo "== S1 detection: only Claude argv[0] with remote-control + --name/--name= =="
p1=$(start_router "$T/w1" "$T/acct1" -- "$T/bin/claude" remote-control --name "$N" --spawn session)
p2=$(start_router "$T/w2" "$T/acct1" -- "$T/bin/claude" remote-control "--name=$N")
p3=$(start_router "$T/wn" "$T/acct1" -- "$T/bin/node" "$T/claude-code/cli.js" remote-control --name "$N")
setsid -f bash -c "sleep 300; : claude remote-control --name $N" </dev/null >/dev/null 2>&1; sleep 0.3
pw=$(pgrep -n -f -- "^bash -c sleep 300; : claude remote-control --name $N")
ps -ww -o pid=,args= -p "$p1,$p2,$p3,$pw"
run --detect --name "$N"
chk "detect finds claude --name pid $p1" grep -qx "$p1" <<<"$OUT"
chk "detect finds claude --name= pid $p2" grep -qx "$p2" <<<"$OUT"
chk "detect finds node claude-script pid $p3" grep -qx "$p3" <<<"$OUT"
chk "detect ignores non-claude argv[0] wrapper pid $pw" bash -c "! grep -qx '$pw' <<<'$OUT'"
run --detect --name "${N}x"; chk "detect other name exits 1" [ "$RC" = 1 ]

echo; echo "== S6 restart --launch never signals the non-Claude wrapper carrying the tokens =="
run --restart --name "$N" --launch "cd $T/w3 && exec $T/bin/claude remote-control --name $N --spawn session" --log "$T/launch.log"
newp=$OUT
chk "restart rc=0" [ "$RC" = 0 ]
chk "old $p1/$p2/$p3 all gone" bash -c "! kill -0 $p1 2>/dev/null && ! kill -0 $p2 2>/dev/null && ! kill -0 $p3 2>/dev/null"
chk "wrapper $pw still alive (not signalled)" alive "$pw"
chk "new session $newp alive" alive "$newp"
chk "old session got SIGINT (graceful)" grep -q "got-INT-exiting pid=$p1" "$T/w1/fake.log"
echo "  launched session log line: $(grep -h "start pid=$newp" "$T"/*/fake.log /dev/null)"
killall_lab; kill "$pw" 2>/dev/null

for acct in acct1 acct2; do
echo; echo "== S2/S3 --relaunch-same on $acct with --keep-env FOO --keep-env BAR (FOO set, BAR absent in old) =="
rm -f "$T/w1/fake.log"
p=$(start_router "$T/w1" "$T/$acct" FOO=foo-$acct -- "$T/bin/claude" remote-control --name "$N" --spawn session)
run --restart --name "$N" --relaunch-same --keep-env FOO --keep-env BAR --log "$T/same.log"
newp=$OUT
chk "$acct relaunch rc=0" [ "$RC" = 0 ]
chk "$acct old $p gone" bash -c "! kill -0 $p 2>/dev/null"
chk "$acct new $newp alive" alive "$newp"
line=$(grep "start pid=$newp " "$T/w1/fake.log"); echo "  new: $line"
chk "$acct new cwd preserved" grep -q "cwd=$T/w1 " <<<"$line"
chk "$acct new CLAUDE_CONFIG_DIR=$acct (same account)" grep -q "CLAUDE_CONFIG_DIR=$T/$acct " <<<"$line"
chk "$acct FOO kept" grep -q "FOO=foo-$acct " <<<"$line"
chk "$acct BAR unset though caller had BAR (env -u before assignments)" grep -q "BAR=<unset> " <<<"$line"
chk "$acct CLAUDECODE scrubbed" grep -q "CLAUDECODE=<unset> " <<<"$line"
chk "$acct argv replayed" grep -q "argv=$T/bin/claude remote-control --name $N --spawn session$" <<<"$line"
chk "$acct new session does not hold restart lock" flock -n "$FM_RC_LOCK_FILE" true
killall_lab
done

echo; echo "== S4 auth preflight: non-claude.ai account refuses, old left running =="
p=$(start_router "$T/w1" "$T/acctbad" -- "$T/bin/claude" remote-control --name "$N")
run --restart --name "$N" --relaunch-same
chk "auth refusal rc=1" [ "$RC" = 1 ]; chk "old $p still alive" alive "$p"; killall_lab

echo; echo "== S5 launch-failure paths =="
p=$(start_router "$T/w1" "$T/acct1" -- "$T/bin/claude" remote-control --name "$N")
mkdir -p "$T/ro"; chmod 500 "$T/ro"
run --restart --name "$N" --launch "exec $T/bin/claude remote-control --name $N" --log "$T/ro/x.log"
chk "unwritable --log (launch) rc=1" [ "$RC" = 1 ]; chk "old $p alive after log refusal" alive "$p"
run --restart --name "$N" --relaunch-same --log "$T/ro/x.log"
chk "unwritable --log (relaunch-same) rc=1" [ "$RC" = 1 ]; chk "old $p still alive" alive "$p"
killall_lab
cp "$T/bin/claude" "$T/bin/claude-gone/" 2>/dev/null || { mkdir -p "$T/gone/claude"; cp "$T/bin/claude" "$T/gone/claude/2.9.9"; }
p=$(start_router "$T/w1" "$T/acct1" -- "$T/gone/claude/2.9.9" remote-control --name "$N"); sleep 0.2
rm -f "$T/gone/claude/2.9.9"
run --restart --name "$N" --relaunch-same
chk "missing argv[0] rc=1" [ "$RC" = 1 ]; chk "old $p alive after argv[0] refusal" alive "$p"; killall_lab
mkdir -p "$T/wdel"; p=$(start_router "$T/wdel" "$T/acct1" -- "$T/bin/claude" remote-control --name "$N"); rm -rf "$T/wdel"
run --restart --name "$N" --relaunch-same
chk "deleted cwd rc=1" [ "$RC" = 1 ]; chk "old $p alive after cwd refusal" alive "$p"; killall_lab
p=$(start_router "$T/w1" "$T/acct1" -- "$T/bin/claude" remote-control --name "$N")
run --restart --name "$N" --launch "exit 3" --log "$T/crash.log"
chk "immediate crash rc=1 (not 0)" [ "$RC" = 1 ]; chk "crash stdout prints no PID" [ -z "$OUT" ]
chk "crash diagnostic says no session running" grep -q "no session is running now" <<<"$ERR"
run --restart --name "$N" --launch "$T/bin/does-not-exist remote-control --name $N"
chk "missing binary in --launch rc=1" [ "$RC" = 1 ]; killall_lab

echo; echo "== S7 restart lock =="
p=$(start_router "$T/w1" "$T/acct1" -- "$T/bin/claude" remote-control --name "$N")
flock "$FM_RC_LOCK_FILE" sleep 4 & lk=$!; sleep 0.3
run --restart --name "$N" --launch "exec $T/bin/claude remote-control --name $N"
chk "lock held -> rc=1" [ "$RC" = 1 ]; chk "lock diagnostic" grep -q "another restart holds" <<<"$ERR"; chk "old $p alive" alive "$p"
wait $lk
echo "  two overlapping restarts:"; rm -f "$T/w2/fake.log"
touch "$T/w1/ignore-int"   # make the stop phase slow so the two overlap
( "$S" --restart --name "$N" --launch "cd $T/w2 && exec $T/bin/claude remote-control --name $N" >"$T/r1.out" 2>"$T/r1.err"; echo $? >"$T/r1.rc" ) &
j1=$!; sleep 0.3
( "$S" --restart --name "$N" --launch "cd $T/w2 && exec $T/bin/claude remote-control --name $N" >"$T/r2.out" 2>"$T/r2.err"; echo $? >"$T/r2.rc" ) &
j2=$!; wait $j1 $j2
echo "  r1 rc=$(cat $T/r1.rc) $(tr '\n' '|' <$T/r1.err)"; echo "  r2 rc=$(cat $T/r2.rc) $(tr '\n' '|' <$T/r2.err)"
# the old ignores INT and TERM -> first restart refuses fail-closed; second refused by lock
chk "second overlapping restart refused by lock" grep -q "another restart holds" "$T/r2.err"
chk "ignored-signal old session -> fail-closed rc=1, no launch" bash -c "[ \$(cat $T/r1.rc) = 1 ] && grep -q 'refusing to launch' $T/r1.err"
chk "no new session launched in w2" bash -c "! [ -s $T/w2/fake.log ] || ! grep -q start $T/w2/fake.log"
rm -f "$T/w1/ignore-int"; killall_lab; rm -f "$T/w2/fake.log"
p=$(start_router "$T/w1" "$T/acct1" -- "$T/bin/claude" remote-control --name "$N")
( "$S" --restart --name "$N" --launch "cd $T/w2 && exec $T/bin/claude remote-control --name $N" >"$T/r1.out" 2>"$T/r1.err"; echo $? >"$T/r1.rc" ) & j1=$!
( "$S" --restart --name "$N" --launch "cd $T/w2 && exec $T/bin/claude remote-control --name $N" >"$T/r2.out" 2>"$T/r2.err"; echo $? >"$T/r2.rc" ) & j2=$!
wait $j1 $j2
echo "  r1 rc=$(cat $T/r1.rc) $(tr '\n' '|' <$T/r1.err)"; echo "  r2 rc=$(cat $T/r2.rc) $(tr '\n' '|' <$T/r2.err)"
cnt=$(grep -c start "$T/w2/fake.log"); live=$(pgrep -f -- "remote-control --name $N$" | wc -l)
chk "simultaneous restarts launch exactly one replacement (launched=$cnt, running=$live)" bash -c "[ $cnt = 1 ] && [ $live = 1 ]"
killall_lab

echo; echo "== S8 never-resume guard =="
p=$(start_router "$T/w1" "$T/acct1" -- "$T/bin/claude" remote-control --name "$N")
for l in "$T/bin/claude -c remote-control --name $N" "$T/bin/claude --resume abc remote-control --name $N" "$HOME/.local/share/claude/versions/2.1.3 -r remote-control --name $N" "node /x/claude-code/cli.js -rc remote-control --name $N"; do
  run --restart --name "$N" --launch "$l"; chk "refuse '$l'" [ "$RC" = 1 ]; done
chk "old $p alive after all resume refusals" alive "$p"
killall_lab

echo; echo "== S9 ancestor guard: restart run inside the session's own process tree =="
FAKE_CHILD="FM_RC_LOCK_FILE=$FM_RC_LOCK_FILE '$S' --restart --name $N --launch 'exec $T/bin/claude remote-control --name $N' >$T/anc.out 2>$T/anc.err; echo \$? >$T/anc.rc"
p=$(start_router "$T/w1" "$T/acct1" FAKE_CHILD="$FAKE_CHILD" -- "$T/bin/claude" remote-control --name "$N")
for i in $(seq 50); do [ -s "$T/anc.rc" ] && break; sleep 0.2; done
echo "  rc=$(cat $T/anc.rc) stderr: $(cat $T/anc.err)"
chk "ancestor restart rc=1" [ "$(cat $T/anc.rc)" = 1 ]; chk "ancestor $p still alive" alive "$p"
chk "only one session after ancestor refusal" [ "$(pgrep -f -- "remote-control --name $N$" | wc -l)" = 1 ]
killall_lab

echo; echo "== S10 CLI usage exits =="
"$S" --restart --launch x --name </dev/null >/dev/null 2>&1; chk "trailing --name -> rc 2 (no hang)" [ $? = 2 ]
"$S" --restart --name x >/dev/null 2>&1; chk "missing --launch -> rc 2" [ $? = 2 ]
"$S" --bogus >/dev/null 2>&1; chk "unknown arg -> rc 2" [ $? = 2 ]
"$S" --restart --name x --relaunch-same --keep-env ANTHROPIC_API_KEY >/dev/null 2>&1; chk "credential keep-env -> rc 2" [ $? = 2 ]

leftover=$(pgrep -f -- "$N" | wc -l)
chmod 700 "$T/ro"; rm -rf "$T"
echo; echo "leftover lab processes: $leftover"
echo "TOTAL pass=$PASS fail=$FAIL"
[ "$FAIL" = 0 ]
