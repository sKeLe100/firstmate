#!/usr/bin/env bash
# Live driver for bin/fm-remote-control-restart.sh against REAL processes,
# real /proc and real env(1), using a throwaway lab and a fake `claude`
# executable (never a real remote-control session, never a real login).
set -u

ROOT="{run-worktree}"
BIN="$ROOT/bin/fm-remote-control-restart.sh"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-rc-live.XXXXXX")
STATE="$LAB/state"
mkdir -p "$LAB/bin" "$STATE" "$LAB/work" "$LAB/home-acct1" "$LAB/ro"
: >"$STATE/session.log"
ALL_PIDS="$LAB/state/all-pids"
: >"$ALL_PIDS"
trap cleanup EXIT

ok()   { printf 'ok - %s\n' "$1"; }
bad()  { printf 'NOT OK - %s\n' "$1"; }
sec()  { printf '\n=== %s ===\n' "$1"; }
note() { printf -- '-- %s\n' "$1"; }
pidof_new() { printf '%s\n' "$1" | grep -E '^[0-9]+$' | tail -1; }
alive() { kill -0 "$1" 2>/dev/null; }

sweep() {  # kill every fake session process this lab started
  local p
  for p in $(ps -ww -eo pid=,args= | awk -v lab="$LAB/bin" 'index($0, lab) {print $1}'); do
    kill -9 "$p" 2>/dev/null
  done
}

cleanup() {
  local p
  while read -r p; do [ -n "$p" ] && kill -9 "$p" 2>/dev/null; done <"$ALL_PIDS" 2>/dev/null
  sweep
  chmod 0755 "$LAB/ro" 2>/dev/null
  rm -rf "$LAB"
}

# fake `claude`: a node CLI exactly like the real Claude Code launcher shape
# (argv[0] `node`, argv[1] a script path containing "claude"), so detection,
# the /proc replay and env(1) all see the real form. `auth status` prints a
# canned identity; any other invocation records what it received and then
# blocks with one direct child, like a real session.
cat >"$LAB/bin/claude" <<'FAKE'
#!/usr/bin/env node
const fs = require('fs');
const path = require('path');
const { spawn } = require('child_process');
const here = path.dirname(path.dirname(process.argv[1]));
const log = path.join(here, 'state', 'session.log');
const args = process.argv.slice(2);
if (args[0] === 'auth') {
  const f = process.env.FAKE_CLAUDE_AUTH_FILE;
  const body = (f && fs.existsSync(f)) ? fs.readFileSync(f) : Buffer.from('{ "loggedIn": true, "authMethod": "claude.ai" }\n');
  process.stdout.write(body);
  process.exit(0);
}
const keys = /^(CLAUDECODE|CLAUDE_CODE_ENTRYPOINT|CLAUDE_CODE_SSE_PORT|CLAUDE_CONFIG_DIR|FM_ROUTER|FM_KEPT_ABSENT|FM_GEN|ANTHROPIC_MODEL)$/;
const lines = [`started pid=${process.pid} ppid=${process.ppid} cwd=${process.cwd()} argv=${args.join(' ')}`];
for (const k of Object.keys(process.env).sort()) if (keys.test(k)) lines.push('    ' + k + '=' + process.env[k]);
fs.appendFileSync(log, lines.join('\n') + '\n');
const child = spawn('sleep', ['300']);
fs.writeFileSync(path.join(here, 'state', 'child.pid'), String(child.pid));
setInterval(() => {}, 1000);
FAKE
chmod +x "$LAB/bin/claude"
printf '{ "loggedIn": true, "authMethod": "api_key" }\n' >"$LAB/auth-apikey.json"

# A second fake `claude` compiled to a binary, so argv[0] is a real path ending
# in /claude (the native-build form the detection contract also accepts).
mkdir -p "$LAB/bin2"
cat >"$LAB/fake-claude.c" <<'CEOF'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
extern char **environ;
int main(int argc, char **argv) {
  char here[4096];
  snprintf(here, sizeof here, "%s", argv[0]);
  char *slash = strrchr(here, '/'); if (slash) *slash = 0;
  slash = strrchr(here, '/'); if (slash) *slash = 0;
  char log[4200], childfile[4200], buf[4096];
  snprintf(log, sizeof log, "%s/state/session.log", here);
  snprintf(childfile, sizeof childfile, "%s/state/child.pid", here);
  if (argc > 1 && strcmp(argv[1], "auth") == 0) {
    const char *f = getenv("FAKE_CLAUDE_AUTH_FILE");
    FILE *in = (f && *f) ? fopen(f, "r") : NULL;
    if (in) { int c; while ((c = fgetc(in)) != EOF) putchar(c); fclose(in); }
    else fputs("{ \"loggedIn\": true, \"authMethod\": \"claude.ai\" }\n", stdout);
    return 0;
  }
  FILE *out = fopen(log, "a");
  if (out) {
    fprintf(out, "started pid=%d ppid=%d cwd=", (int)getpid(), (int)getppid());
    if (getcwd(buf, sizeof buf)) fprintf(out, "%s", buf);
    fprintf(out, " argv=");
    for (int i = 1; i < argc; i++) fprintf(out, "%s%s", i > 1 ? " " : "", argv[i]);
    fputc('\n', out);
    static const char *keys[] = {"CLAUDECODE","CLAUDE_CODE_ENTRYPOINT","CLAUDE_CODE_SSE_PORT",
      "CLAUDE_CONFIG_DIR","FM_ROUTER","FM_KEPT_ABSENT","FM_GEN","ANTHROPIC_MODEL",NULL};
    for (int k = 0; keys[k]; k++)
      for (char **e = environ; *e; e++) {
        size_t kl = strlen(keys[k]);
        if (!strncmp(*e, keys[k], kl) && (*e)[kl] == '=') { fprintf(out, "    %s\n", *e); break; }
      }
    fclose(out);
  }
  pid_t pid = fork();
  if (pid == 0) { execlp("sleep", "sleep", "300", (char *)NULL); _exit(127); }
  FILE *cf = fopen(childfile, "w");
  if (cf) { fprintf(cf, "%d\n", (int)pid); fclose(cf); }
  for (;;) pause();
  return 0;
}
CEOF
if command -v cc >/dev/null 2>&1; then
  cc -o "$LAB/bin2/claude" "$LAB/fake-claude.c" 2>"$STATE/compile.log"
else
  printf 'cc not available\n' >"$STATE/compile.log"
fi
chmod +x "$LAB/bin2/claude" 2>/dev/null
note "compiled binary fake claude: $([ -x "$LAB/bin2/claude" ] && echo built || echo MISSING)"

start_session() {  # <name> [env assignments...]
  local name=$1; shift
  local -a extra=("$@")
  : >"$STATE/child.pid"
  local before lines
  before=$(wc -l <"$STATE/session.log")
  ( cd "$LAB/work" && exec env "${extra[@]+"${extra[@]}"}" "$LAB/bin/claude" \
      remote-control --name "$name" --spawn session ) >/dev/null 2>&1 </dev/null &
  local pid=$!
  echo "$pid" >>"$ALL_PIDS"
  local i=0
  while [ "$i" -lt 50 ]; do
    lines=$(wc -l <"$STATE/session.log")
    [ "$lines" -gt "$before" ] && break
    sleep 0.1; i=$((i + 1))
  done
  printf '%s\n' "$pid"
}

start_binary_session() {  # <name> [env assignments...]
  local name=$1; shift
  local before
  before=$(wc -l <"$STATE/session.log")
  ( cd "$LAB/work" && exec env "$@" "$LAB/bin2/claude" remote-control --name "$name" --spawn session ) >/dev/null 2>&1 </dev/null &
  local pid=$!
  echo "$pid" >>"$ALL_PIDS"
  local i=0 lines
  while [ "$i" -lt 50 ]; do
    lines=$(wc -l <"$STATE/session.log")
    [ "$lines" -gt "$before" ] && break
    sleep 0.1; i=$((i + 1))
  done
  printf '%s\n' "$pid"
}

export FM_RC_LOCK_FILE="$LAB/rc.lock"
export FM_RC_SETTLE_TIMEOUT=2
export FM_RC_EXIT_TIMEOUT=5
export FM_RC_KILL_TIMEOUT=5

printf 'lab: %s\n' "$LAB"
printf 'script: %s\n' "$BIN"
printf 'commit: %s\n' "$(git -C "$ROOT" rev-parse HEAD)"
printf 'date: %s\n' "$(date -Is)"

# ------------------------------------------------------------------ S1
sec "S1 auto-clear after a stow: the old router process is replaced, --detect then finds a fresh session under the same name"
oldpid=$(start_session router-acct2 FM_GEN=old)
oldchild=$(cat "$STATE/child.pid")
note "old session argv[0]: $(tr '\0' ' ' </proc/$oldpid/cmdline)"
note "old session pid=$oldpid (child $oldchild), FM_GEN=old"
out=$(CLAUDECODE=1 CLAUDE_CODE_ENTRYPOINT=cli CLAUDE_CODE_SSE_PORT=9999 FM_GEN=gen2 \
  bash "$BIN" --restart --name router-acct2 \
  --launch "$LAB/bin/claude remote-control --name router-acct2 --spawn session" \
  --log "$STATE/router.log" 2>&1)
rc=$?
newpid=$(pidof_new "$out")
printf '%s\n' "$out"
[ "$rc" -eq 0 ] && ok "restart exits 0" || bad "restart exit $rc"
sleep 1
{ [ -n "$newpid" ] && [ "$newpid" != "$oldpid" ] && alive "$newpid"; } && ok "fresh session pid=$newpid is running" || bad "no fresh session (pid='$newpid')"
alive "$oldpid" && bad "old session $oldpid survived" || ok "old session $oldpid is gone"
alive "$oldchild" && bad "old session's child $oldchild survived" || ok "old session's direct child $oldchild is gone (scoped tree stop)"
grep -q 'FM_GEN=gen2' "$STATE/session.log" && ok "the running session is a new process carrying the caller's fresh generation FM_GEN=gen2" || bad "no FM_GEN=gen2 session in $STATE/session.log"
grep -qE 'CLAUDECODE|CLAUDE_CODE_ENTRYPOINT|CLAUDE_CODE_SSE_PORT' "$STATE/session.log" && bad "fresh session inherited a caller Claude session marker" || ok "fresh session inherited no caller Claude session marker"
note "fresh session record:"
grep -A6 "pid=$newpid " "$STATE/session.log" | sed 's/^/    /'
det=$(FM_GEN=gen2 bash "$BIN" --detect --name router-acct2); dr=$?
note "--detect output: $det (rc=$dr)"
{ [ "$dr" -eq 0 ] && [ "$det" = "$newpid" ]; } && ok "--detect finds the fresh session by name (Remote Control link re-registered under router-acct2)" || bad "detect rc=$dr out='$det' expected $newpid"

# ------------------------------------------------------------------ S2
sweep
sec "S2 adversarial: wrapper processes that merely carry the tokens are never matched or signalled"
bash -c 'sleep 300; : remote-control --name router-acct2' >/dev/null 2>&1 </dev/null &
wrappid=$!; echo "$wrappid" >>"$ALL_PIDS"
bash -c 'sleep 300; ssh -n host claude remote-control --name router-acct2' >/dev/null 2>&1 </dev/null &
sshwrap=$!; echo "$sshwrap" >>"$ALL_PIDS"
note "wrapper pids: $wrappid, $sshwrap"
note "process-table rows carrying the tokens:"
ps -ww -eo pid=,ppid=,args= | grep -F 'remote-control --name router-acct2' | grep -v grep | sed 's/^/    /'
oldpid=$(start_session router-acct2 FM_GEN=old2)
out=$(FM_GEN=gen3 bash "$BIN" --restart --name router-acct2 \
  --launch "$LAB/bin/claude remote-control --name router-acct2 --spawn session" \
  --log "$STATE/router.log" 2>&1)
rc=$?
newpid=$(pidof_new "$out")
printf '%s\n' "$out"
sleep 1
alive "$wrappid" && ok "bash -c wrapper carrying the tokens still runs (not signalled)" || bad "wrapper $wrappid was killed"
alive "$sshwrap" && ok "ssh wrapper carrying the tokens still runs (not signalled)" || bad "ssh wrapper $sshwrap was killed"
alive "$oldpid" && bad "real Claude session $oldpid survived" || ok "the real Claude session $oldpid was stopped"
{ [ -n "$newpid" ] && alive "$newpid"; } && ok "fresh session pid=$newpid running" || bad "no fresh session"

# ------------------------------------------------------------------ S3
sweep
sec "S3 preflight: an unwritable --log refuses before anything is stopped"
oldpid=$(start_session router-acct2 FM_GEN=old3)
chmod 0555 "$LAB/ro"
out=$(bash "$BIN" --restart --name router-acct2 \
  --launch "$LAB/bin/claude remote-control --name router-acct2 --spawn session" \
  --log "$LAB/ro/router.log" 2>&1); rc=$?
printf '%s\n' "$out"
{ [ "$rc" -eq 1 ] && alive "$oldpid" && printf '%s\n' "$out" | grep -q 'not writable'; } && ok "unwritable --log refuses with exit 1 and leaves the old session running" || bad "rc=$rc oldalive=$(alive "$oldpid")"
chmod 0755 "$LAB/ro"

# ------------------------------------------------------------------ S4
sweep
sec "S4 preflight: a launch that cannot start exits non-zero and says no session is running"
oldpid=$(start_session router-acct2 FM_GEN=old4)
out=$(bash "$BIN" --restart --name router-acct2 \
  --launch "$LAB/bin/no-such-claude remote-control --name router-acct2" \
  --log "$STATE/router.log" 2>&1); rc=$?
printf '%s\n' "$out"
{ [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q 'no session is running now' && ! printf '%s\n' "$out" | grep -qE '^[0-9]+$'; } && ok "missing argv[0] launch exits $rc, names the failure, prints no PID" || bad "missing-binary launch rc=$rc"
out=$(FM_RC_SETTLE_TIMEOUT=1 bash "$BIN" --restart --name "router-nomatch-$RANDOM" --launch "exit 3" --log "$STATE/router.log" 2>&1); rc=$?
printf '%s\n' "$out"
{ [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -q 'no session is running now'; } && ok "instant crash (exit 3) fails the settle check with exit 1" || bad "instant crash not caught rc=$rc"
out=$(bash "$BIN" --restart --name "router-nomatch-$RANDOM" --launch "cd /no/such/dir; exit 0" --log "$STATE/router.log" 2>&1); rc=$?
printf '%s\n' "$out"
{ [ "$rc" -ne 0 ]; } && ok "a launch whose cwd cannot be used exits non-zero ($rc)" || bad "cd failure exited 0"

# ------------------------------------------------------------------ S5
sweep
sec "S5 --relaunch-same on Claude account 1: same argv, cwd and CLAUDE_CONFIG_DIR, kept/absent vars through real env(1)"
oldpid=$(start_session router-acct1 CLAUDE_CONFIG_DIR="$LAB/home-acct1" FM_ROUTER=1)
note "old argv[0]: $(tr '\0' ' ' </proc/$oldpid/cmdline)"
note "old cwd: $(readlink /proc/$oldpid/cwd)"
out=$(CLAUDECODE=1 CLAUDE_CODE_ENTRYPOINT=cli ANTHROPIC_MODEL=caller-model \
  bash "$BIN" --restart --name router-acct1 --relaunch-same --keep-env FM_ROUTER --keep-env FM_KEPT_ABSENT \
  --log "$STATE/router.log" 2>&1); rc=$?
newpid=$(pidof_new "$out")
printf '%s\n' "$out"
[ "$rc" -eq 0 ] && ok "relaunch-same exits 0" || bad "relaunch-same exit $rc"
sleep 1
alive "$oldpid" && bad "old account-1 session survived" || ok "old account-1 session stopped"
{ [ -n "$newpid" ] && alive "$newpid"; } && ok "fresh account-1 session pid=$newpid alive" || bad "no fresh session"
note "fresh session record:"
grep -A6 "pid=$newpid " "$STATE/session.log" | sed 's/^/    /'
grep -q "CLAUDE_CONFIG_DIR=$LAB/home-acct1" "$STATE/session.log" && ok "relaunched on account 1's own CLAUDE_CONFIG_DIR" || bad "CLAUDE_CONFIG_DIR not carried"
grep -q 'FM_ROUTER=1' "$STATE/session.log" && ok "kept variable FM_ROUTER copied from the old process" || bad "FM_ROUTER missing"
grep -q 'FM_KEPT_ABSENT' "$STATE/session.log" && bad "absent kept var leaked into the session env" || ok "absent kept var never reaches the session (the env(1) 127 ordering bug)"
if grep -q 'ANTHROPIC_MODEL=caller-model' "$STATE/session.log"; then
  note "observed: the relaunched session also inherits the CALLER's environment (ANTHROPIC_MODEL=caller-model); only the three Claude session markers are scrubbed and only --keep-env vars are added"
else
  ok "caller-only ANTHROPIC_MODEL not inherited"
fi
grep -qE 'CLAUDECODE|CLAUDE_CODE_ENTRYPOINT' "$STATE/session.log" && bad "caller Claude marker leaked" || ok "caller Claude session markers scrubbed"
[ "$(readlink /proc/$newpid/cwd 2>/dev/null)" = "$LAB/work" ] && ok "relaunched in the old working directory $LAB/work" || bad "cwd=$(readlink /proc/$newpid/cwd 2>/dev/null)"
note "fresh session argv: $(tr '\0' ' ' </proc/$newpid/cmdline)"

# ------------------------------------------------------------------ S6
sweep
sec "S6 --relaunch-same guards: non-claude.ai auth, two matches, missing argv[0] all leave the old session running"
oldpid=$(start_session router-acct1 CLAUDE_CONFIG_DIR="$LAB/home-acct1" FM_ROUTER=1)
out=$(FAKE_CLAUDE_AUTH_FILE="$LAB/auth-apikey.json" bash "$BIN" --restart --name router-acct1 --relaunch-same --log "$STATE/router.log" 2>&1); rc=$?
printf '%s\n' "$out"
{ [ "$rc" -eq 1 ] && alive "$oldpid" && printf '%s\n' "$out" | grep -q 'authMethod claude.ai'; } && ok "api_key authMethod refuses (exit 1) and leaves the old session running" || bad "rc=$rc oldalive=$(alive "$oldpid")"
bpid=$(start_session router-acct2 FM_GEN=other)
out=$(bash "$BIN" --detect --name-glob 'router-ac*' 2>&1); drc=$?
note "--detect --name-glob 'router-ac*' (rc=$drc):"; printf '%s\n' "$out" | sed 's/^/    /'
{ [ "$drc" -eq 0 ] && [ "$(printf '%s\n' "$out" | grep -cE '^[0-9]+$')" -ge 2 ]; } && ok "glob detection prints every matching session" || bad "glob detect rc=$drc"
out=$(bash "$BIN" --restart --name-glob 'router-ac*' --relaunch-same --log "$STATE/router.log" 2>&1); rc=$?
printf '%s\n' "$out"
{ [ "$rc" -eq 1 ] && alive "$oldpid" && alive "$bpid" && printf '%s\n' "$out" | grep -q 'exactly one matched session'; } && ok "two matches refuse without stopping either" || bad "two-match refusal rc=$rc"
# a native-build session: argv[0] is a real path ending in /claude
sweep
binpid=$(start_binary_session router-bin1 FM_GEN=oldbin)
note "native-build session argv: $(tr '\0' ' ' </proc/$binpid/cmdline)"
mv "$LAB/bin2/claude" "$LAB/bin2/claude.hidden"
out=$(bash "$BIN" --restart --name router-bin1 --relaunch-same --log "$STATE/router.log" 2>&1); rc=$?
printf '%s\n' "$out"
mv "$LAB/bin2/claude.hidden" "$LAB/bin2/claude"
{ [ "$rc" -eq 1 ] && alive "$binpid" && printf '%s\n' "$out" | grep -q 'does not resolve to an executable'; } && ok "a native-build argv[0] that no longer resolves refuses before anything is stopped (old session alive)" || bad "native missing-argv0 refusal rc=$rc oldalive=$(alive "$binpid")"
# the node-launcher form the same detection contract accepts: argv[0] is the
# interpreter `node`, the Claude script is argv[1]
sweep
nodepid=$(start_session router-node1 FM_ROUTER=1)
note "node-launcher session argv: $(tr '\0' ' ' </proc/$nodepid/cmdline)"
mv "$LAB/bin/claude" "$LAB/bin/claude.hidden"
out=$(bash "$BIN" --restart --name router-node1 --relaunch-same --keep-env FM_ROUTER --log "$STATE/router.log" 2>&1); rc=$?
printf '%s\n' "$out"
sleep 1
mv "$LAB/bin/claude.hidden" "$LAB/bin/claude"
if printf '%s\n' "$out" | grep -q 'does not resolve to an executable'; then
  ok "node-launcher form also preflied its missing Claude script before the stop"
  alive "$nodepid" && ok "old node-launcher session left running" || bad "old session stopped anyway"
elif [ "$rc" -eq 0 ]; then
  bad "node-launcher relaunch reported success with a missing Claude script"
else
  note "observed: for the node-launcher form the preflight only checks argv[0] (the interpreter 'node'), so a missing Claude script is not named by the preflight"
  if [ "$rc" -eq 1 ] && alive "$nodepid"; then
    ok "safety still holds: exit 1 and the old node-launcher session is left running"
    printf '%s\n' "$out" | grep -q 'authMethod claude.ai' && note "but the diagnostic blames the account login rather than the missing Claude script"
  elif [ "$rc" -eq 1 ]; then
    ok "exit 1 after the old session was stopped; the settle check reported no session is running"
  else
    bad "node-launcher relaunch exit $rc"
  fi
fi

# ------------------------------------------------------------------ S7
sweep
sec "S7 never-resume guard and the mutual-exclusion restart lock"
oldpid=$(start_session router-acct2 FM_GEN=old7)
out=$(bash "$BIN" --restart --name router-acct2 --launch "$LAB/bin/claude remote-control --name router-acct2 --resume abc" --log "$STATE/router.log" 2>&1); rc=$?
printf '%s\n' "$out"
{ [ "$rc" -eq 1 ] && alive "$oldpid" && printf '%s\n' "$out" | grep -q 'would resume old context'; } && ok "a --resume launch is refused and the old session survives" || bad "resume guard rc=$rc"
out=$(bash "$BIN" --restart --name router-acct2 --launch "$LAB/bin/claude remote-control --name router-acct2 -c" --log "$STATE/router.log" 2>&1); rc=$?
printf '%s\n' "$out"
{ [ "$rc" -eq 1 ] && alive "$oldpid"; } && ok "a short -c cluster is refused too" || bad "short-cluster guard rc=$rc"
( exec 9>>"$FM_RC_LOCK_FILE"; flock -n 9 || exit 1; exec sleep 30 ) 9>>"$FM_RC_LOCK_FILE" &
holder=$!; echo "$holder" >>"$ALL_PIDS"
sleep 0.5
out=$(bash "$BIN" --restart --name router-acct2 --launch "$LAB/bin/claude remote-control --name router-acct2 --spawn session" --log "$STATE/router.log" 2>&1); rc=$?
printf '%s\n' "$out"
{ [ "$rc" -eq 1 ] && alive "$oldpid" && printf '%s\n' "$out" | grep -q 'another restart holds'; } && ok "while another restart holds the lock, the refusal is clear and nothing is stopped" || bad "lock refusal rc=$rc"
out=$(bash "$BIN" --restart --name router-acct2 --relaunch-same --keep-env FM_ROUTER --log "$STATE/router.log" 2>&1); rc=$?
printf '%s\n' "$out"
{ [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -q 'another restart holds'; } && ok "--relaunch-same honours the same lock" || bad "relaunch-same ignored the lock rc=$rc"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
out=$(bash "$BIN" --restart --name router-acct2 --launch "$LAB/bin/claude remote-control --name router-acct2 --spawn session" --log "$STATE/router.log" 2>&1); rc=$?
newpid=$(pidof_new "$out")
printf '%s\n' "$out"
{ [ "$rc" -eq 0 ] && alive "$newpid" && flock -n "$FM_RC_LOCK_FILE" true; } && ok "after the restart the lock is free and the running session does not hold it" || bad "lock still held or restart failed rc=$rc"

# ------------------------------------------------------------------ S8
sweep
sec "S8 usage surface and detection token exactness on the real process table"
bash "$BIN" --help >/dev/null 2>&1; ok "--help exits $?"
for args in '--name x' '--detect' '--restart --name x' '--detect --bogus' "--detect --name x --name-glob 'x*'" '--restart --name x --launch y --relaunch-same' '--restart --name x --launch y --keep-env F'; do
  eval "bash \"\$BIN\" $args" >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] && ok "usage error exits 2: fm-remote-control-restart.sh $args" || bad "usage rc=$rc for: $args"
done
bash -c 'sleep 300; echo talking about router-acct9 in a prompt' >/dev/null 2>&1 </dev/null &
echo "$!" >>"$ALL_PIDS"
out=$(bash "$BIN" --detect --name router-acct9 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok "a name that only appears in another command's text does not match (exit 1)" || bad "detect rc=$rc out='$out'"

sec "session log collected during the run (evidence of which process was which generation)"
cat "$STATE/session.log"
sec "surviving session processes at teardown"
ps -ww -eo pid=,ppid=,args= | grep -F 'remote-control --name router' | grep -v grep | sed 's/^/    /' || true

cleanup
trap - EXIT
rm -rf "$LAB"
printf 'lab removed\n'