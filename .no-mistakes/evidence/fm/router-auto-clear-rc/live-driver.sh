#!/usr/bin/env bash
# Live driver: real fm-remote-control-restart.sh against real processes named claude.
set -u
S=$PWD/bin/fm-remote-control-restart.sh
LAB=$(mktemp -d /tmp/fm-lab.rc.XXXXXX)
mkdir -p "$LAB/bin" "$LAB/acct1-cwd" "$LAB/acct2-cwd" "$LAB/acct2cfg"
NAME="fm-lab-rc-$$"
cat > "$LAB/bin/claude" <<'C'
#!/usr/bin/env bash
# disposable stand-in router process: records its identity, exits on SIGINT
mode=${FAKE_MODE:-normal}
echo "start pid=$$ sid=$(ps -o sid= -p $$ | tr -d ' ') cwd=$PWD CCD=${CLAUDE_CONFIG_DIR:-<unset>} CLAUDECODE=${CLAUDECODE:-<unset>} argv=$*" >> "$FAKE_LOG"
if [ "$mode" = stubborn ]; then trap '' INT TERM; else trap 'echo "got INT pid=$$" >> "$FAKE_LOG"; exit 0' INT; fi
while :; do sleep 0.2; done
C
chmod +x "$LAB/bin/claude"
export FAKE_LOG="$LAB/fake.log"; : > "$FAKE_LOG"
export FM_RC_EXIT_TIMEOUT=3 FM_RC_KILL_TIMEOUT=2
pids_of() { pgrep -f "remote-control --name $1\$" | sort; }
step() { echo; echo "=== $* ==="; }
cleanup() { pkill -f "$NAME" 2>/dev/null; sleep 0.3; pkill -9 -f "$NAME" 2>/dev/null; rm -rf "$LAB"; }
trap cleanup EXIT

step "S1 detect: real process with '--name v' and '--name=v'; substring decoy ignored"
(cd "$LAB/acct1-cwd" && setsid "$LAB/bin/claude" remote-control --name "$NAME-a" </dev/null >/dev/null 2>&1 &)
(cd "$LAB/acct1-cwd" && setsid "$LAB/bin/claude" remote-control "--name=$NAME-b" </dev/null >/dev/null 2>&1 &)
(setsid bash -c "sleep 30 # remote-control /x/--name/$NAME-a-decoy" </dev/null >/dev/null 2>&1 &)
sleep 0.5
echo "expected a: $(pgrep -f "name $NAME-a\$")"; bash "$S" --detect --name "$NAME-a"; echo "detect a rc=$?"
echo "expected b: $(pgrep -f "name=$NAME-b\$")"; bash "$S" --detect --name "$NAME-b"; echo "detect b rc=$?"
bash "$S" --detect --name "$NAME-zzz"; echo "detect missing rc=$? (want 1)"
pkill -f "$NAME-b"; pkill -f "$NAME-a-decoy"

step "S2 --restart --launch: old stopped by SIGINT, fresh detached session, CLAUDECODE scrubbed"
OLD=$(pgrep -f "name $NAME-a\$"); echo "old=$OLD"
CLAUDECODE=1 CLAUDE_CODE_ENTRYPOINT=cli bash "$S" --restart --name "$NAME-a" --launch "cd $LAB/acct2-cwd && exec $LAB/bin/claude remote-control --name $NAME-a" --log "$LAB/launch.log"; echo "restart rc=$?"
sleep 0.8
kill -0 "$OLD" 2>/dev/null && echo "old STILL ALIVE (bad)" || echo "old gone"
NEW=$(pgrep -f "name $NAME-a\$"); echo "new=$NEW count=$(pgrep -fc "name $NAME-a\$")"
echo "caller sid=$(ps -o sid= -p $$|tr -d ' ') new sid=$(ps -o sid= -p "$NEW"|tr -d ' ')"
tail -3 "$FAKE_LOG"

step "S3 never-resume guard: -c after claude refused, old left running"
bash "$S" --restart --name "$NAME-a" --launch "$LAB/bin/claude -c remote-control --name $NAME-a"; echo "rc=$? (want 1)"
bash "$S" --restart --name "$NAME-a" --launch "claude --resume remote-control --name $NAME-a"; echo "rc=$? (want 1)"
kill -0 "$NEW" && echo "router $NEW still alive"

step "S4 ancestor guard: restart run from inside the router's own process tree refuses, no second session"
pkill -f "name $NAME-a\$"; sleep 0.3
cat > "$LAB/bin/hookrouter" <<H
#!/usr/bin/env bash
# a router process whose child (like a Claude hook) calls the restart
bash "$S" --restart --name "$NAME-h" --launch "$LAB/bin/claude remote-control --name $NAME-h" > "$LAB/hook.out" 2>&1
echo "hook rc=\$?" >> "$LAB/hook.out"
sleep 30
H
chmod +x "$LAB/bin/hookrouter"
(setsid "$LAB/bin/hookrouter" remote-control --name "$NAME-h" </dev/null >/dev/null 2>&1 &)
sleep 2
cat "$LAB/hook.out"; echo "sessions named $NAME-h: $(pgrep -fc "name $NAME-h\$")  (want 1: the original only)"
pkill -f "name $NAME-h\$"

step "S5 confirm-dead gate: SIGINT/SIGTERM-ignoring session -> refuse to launch"
(FAKE_MODE=stubborn setsid "$LAB/bin/claude" remote-control --name "$NAME-s" </dev/null >/dev/null 2>&1 &)
sleep 0.5; ST=$(pgrep -f "name $NAME-s\$"); echo "stubborn=$ST"
time bash "$S" --restart --name "$NAME-s" --launch "$LAB/bin/claude remote-control --name $NAME-s"; echo "rc=$? (want 1)"
echo "sessions named $NAME-s: $(pgrep -fc "name $NAME-s\$") (want 1: no second launch)"
kill -9 "$ST"

step "S6 --relaunch-same account 1 (CLAUDE_CONFIG_DIR unset, real claude auth status)"
(cd "$LAB/acct1-cwd" && env -u CLAUDE_CONFIG_DIR setsid "$LAB/bin/claude" remote-control --name "router-acct1-$$" --spawn session </dev/null >/dev/null 2>&1 &)
sleep 0.5; O1=$(pgrep -f "name router-acct1-$$ "); echo "old=$O1"
CLAUDECODE=1 bash "$S" --restart --name-glob "router-acct*-$$" --relaunch-same; echo "rc=$?"
sleep 0.8; N1=$(pgrep -f "name router-acct1-$$ "); echo "new=$N1"; kill -0 "$O1" 2>/dev/null && echo old alive || echo old gone
tail -1 "$FAKE_LOG"

step "S7 --relaunch-same account 2 (CLAUDE_CONFIG_DIR=$HOME/.claude-secondary, real auth status)"
(cd "$LAB/acct2-cwd" && CLAUDE_CONFIG_DIR="$HOME/.claude-secondary" setsid "$LAB/bin/claude" remote-control --name "router-acct2-$$" --spawn session </dev/null >/dev/null 2>&1 &)
pkill -f "name router-acct1-$$ "; sleep 0.5; O2=$(pgrep -f "name router-acct2-$$ "); echo "old=$O2"
bash "$S" --restart --name-glob "router-acct*-$$" --relaunch-same; echo "rc=$?"
sleep 0.8; N2=$(pgrep -f "name router-acct2-$$ "); echo "new=$N2"; kill -0 "$O2" 2>/dev/null && echo old alive || echo old gone
tail -1 "$FAKE_LOG"

step "S8 --relaunch-same with a logged-out account (empty CLAUDE_CONFIG_DIR) -> refuse, old left running"
pkill -f "name router-acct2-$$ "
(cd "$LAB/acct2-cwd" && CLAUDE_CONFIG_DIR="$LAB/acct2cfg" setsid "$LAB/bin/claude" remote-control --name "router-acct3-$$" </dev/null >/dev/null 2>&1 &)
sleep 0.5; O3=$(pgrep -f "name router-acct3-$$\$")
bash "$S" --restart --name "router-acct3-$$" --relaunch-same; echo "rc=$? (want 1)"
kill -0 "$O3" && echo "old $O3 still alive"; pkill -f "router-acct3-$$"

step "S9 CLI: trailing flag with no value exits 2 promptly"
timeout 5 bash "$S" --restart --launch x --name; echo "rc=$? (want 2, not 124)"
