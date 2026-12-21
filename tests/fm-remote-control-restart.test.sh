#!/usr/bin/env bash
# tests/fm-remote-control-restart.test.sh - portable unit coverage for
# bin/fm-remote-control-restart.sh. Sources the script in library mode
# (BASH_SOURCE != 0) and replaces its process primitives and process table with
# test doubles, so the whole detect / stop-tree / restart decision path is
# exercised without a real remote-control session, a real pane, or a real kill.
# This is the portable-regression half of firstmate-coding-guidelines'
# harness-dependent-check split; the live behaviour of a real
# `claude remote-control` restart is verified separately at cutover.
#
# Side-effect assertions read the doubles' state as shell variables. The script
# under test is therefore invoked with output redirected to a file (never
# command substitution), because $(...) would run it in a subshell and the
# doubles' variable updates would not propagate back to these assertions.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAILED=0
fail() { printf 'not ok - %s\n' "$1" >&2; FAILED=1; }
pass() { printf 'ok - %s\n' "$1"; }

TMPDIR_TEST=$(mktemp -d "${TMPDIR:-/tmp}/fm-rc-restart-test.XXXXXX")
OUTF="$TMPDIR_TEST/out"
# shellcheck disable=SC2064
trap "rm -rf '$TMPDIR_TEST'" EXIT
# Every restart in this file, in-process or CLI, uses a private restart lock.
export FM_RC_LOCK_FILE="$TMPDIR_TEST/rc.lock"

# shellcheck source=bin/fm-remote-control-restart.sh
. "$ROOT/bin/fm-remote-control-restart.sh"

# --- canned process table ----------------------------------------------------
# 1000: the remote-control router (matches remote-control + --name router-acct2)
# 1001: its bridge child (child of 1000; no remote-control token)
# 2000: an unrelated process
# 3000: a remote-control session under a different name
# 4000: carries --name router-acct2 but is NOT a remote-control process
FM_TABLE_DEFAULT='1000 1 claude --model sonnet remote-control --name router-acct2 --spawn session
1001 1000 claude --print --sdk-url https://x --session-id cse_1 --resume=abc
2000 1 bash -c echo hi
3000 3000 claude remote-control --name other-session
4000 1 claude --name router-acct2'
# A table with no remote-control router, for the "nothing to stop" case.
FM_TABLE_NOMATCH='2000 1 bash -c echo hi
3000 3000 claude remote-control --name other-session'
FM_TEST_TABLE="$FM_TABLE_DEFAULT"
fm_rc_proc_table() { printf '%s\n' "$FM_TEST_TABLE"; }

# --- process-primitive doubles -----------------------------------------------
# FAKE_ALIVE: space-separated PIDs currently alive (updated in-shell).
# FAKE_SIGINT_KILLS / FAKE_SIGTERM_KILLS: 1 when that signal removes a PID.
FAKE_ALIVE=""
FAKE_SIGINT_KILLS=1
FAKE_SIGTERM_KILLS=1
FAKE_SIGNALS=""
FAKE_SPAWNED=""
FAKE_NEWPID=9999

fm_rc_pid_alive() {
  local pid=$1 p
  for p in $FAKE_ALIVE; do
    [ "$p" = "$pid" ] && return 0
  done
  return 1
}
fm_rc_send_signal() {
  local sig=$1 pid=$2
  FAKE_SIGNALS="$FAKE_SIGNALS $sig:$pid"
  case "$sig" in
    INT) [ "$FAKE_SIGINT_KILLS" = 1 ] && _fm_rc_drop "$pid" ;;
    TERM) [ "$FAKE_SIGTERM_KILLS" = 1 ] && _fm_rc_drop "$pid" ;;
  esac
  return 0
}
_fm_rc_drop() {
  local target=$1 out="" p
  for p in $FAKE_ALIVE; do
    [ "$p" = "$target" ] || out="$out $p"
  done
  FAKE_ALIVE="${out# }"
}
fm_rc_sleep() { return 0; }
# FAKE_SPAWN_DIES=1 makes the launched process exit before the settle check.
FAKE_SPAWN_DIES=0
_fake_launched() {
  FM_RC_SPAWN_PID="$FAKE_NEWPID"
  [ "$FAKE_SPAWN_DIES" = 1 ] || FAKE_ALIVE="$FAKE_ALIVE $FAKE_NEWPID"
}
fm_rc_spawn() {
  FAKE_SPAWNED="$1"
  _fake_launched
}
_reset() {
  FAKE_ALIVE=""
  FAKE_SIGINT_KILLS=1
  FAKE_SIGTERM_KILLS=1
  FAKE_SIGNALS=""
  FAKE_SPAWNED=""
  FAKE_SPAWN_DIES=0
  FM_TEST_TABLE="$FM_TABLE_DEFAULT"
}
# Run a --launch restart with stdout+stderr to a file, no subshell.
# Usage: _run restart <name> <launch>
_run() { fm_rc_restart_launch "$2" "" "$3" "" >"$OUTF" 2>&1; }

# --- 1. detect: fm_rc_matches token exactness --------------------------------
if fm_rc_matches "claude --model sonnet remote-control --name router-acct2 --spawn session" router-acct2; then
  pass "matches: remote-control + --name pair matches"
else
  fail "matches: remote-control + --name pair must match"
fi
if fm_rc_matches "claude --name router-acct2" router-acct2; then
  fail "matches: --name without remote-control token must not match"
else
  pass "matches: --name without remote-control token does not match"
fi
if fm_rc_matches "claude remote-control --name other-session" router-acct2; then
  fail "matches: a different --name must not match"
else
  pass "matches: a different --name does not match"
fi
if fm_rc_matches "vim /home/sean/router-acct2/notes.md remote-control-ish" router-acct2; then
  fail "matches: the name as a bare path token must not match"
else
  pass "matches: the name as a bare path token does not match"
fi
if fm_rc_matches "claude --display-name router-acct2 remote-control" router-acct2; then
  fail "matches: --display-name must not be read as --name"
else
  pass "matches: --display-name is not read as --name"
fi

# --- 2. detect: fm_rc_find against the canned table --------------------------
out=$(fm_rc_find router-acct2)
if [ "$out" = 1000 ]; then
  pass "find: returns only the remote-control router pid"
else
  fail "find: expected 1000, got '$out'"
fi
out=$(fm_rc_find other-session)
if [ "$out" = 3000 ]; then
  pass "find: matches the other-name remote-control pid"
else
  fail "find: expected 3000, got '$out'"
fi
if fm_rc_find does-not-exist >/dev/null; then
  fail "find: a missing name must exit non-zero"
else
  pass "find: a missing name exits non-zero"
fi

# --- 3. tree: fm_rc_tree includes direct children only -----------------------
out=$(fm_rc_tree 1000 | paste -sd ' ' -)
if [ "$out" = "1000 1001" ]; then
  pass "tree: router pid plus its direct bridge child"
else
  fail "tree: expected '1000 1001', got '$out'"
fi
out=$(fm_rc_tree 2000 | paste -sd ' ' -)
if [ "$out" = "2000" ]; then
  pass "tree: a childless pid is its own tree"
else
  fail "tree: expected '2000', got '$out'"
fi

# --- 4. stop-tree: success, escalation, and fail-closed ----------------------
_reset
FAKE_ALIVE="1000 1001"
if fm_rc_stop_tree 1000; then
  pass "stop-tree: SIGINT clears the tree, returns 0"
else
  fail "stop-tree: expected success when SIGINT kills"
fi
case "$FAKE_SIGNALS" in
  *"INT:1000"*"INT:1001"*) pass "stop-tree: SIGINT sent to pid and child" ;;
  *) fail "stop-tree: expected INT to 1000 and 1001, got '$FAKE_SIGNALS'" ;;
esac

# SIGINT does not kill, SIGTERM does -> escalation, still success.
_reset
FAKE_ALIVE="1000 1001"
FAKE_SIGINT_KILLS=0
FAKE_SIGTERM_KILLS=1
if fm_rc_stop_tree 1000; then
  pass "stop-tree: escalates SIGINT->SIGTERM and returns 0"
else
  fail "stop-tree: expected success after SIGTERM escalation"
fi
case "$FAKE_SIGNALS" in
  *"INT:1000"*"TERM:1000"*) pass "stop-tree: TERM sent to the same pid after INT" ;;
  *) fail "stop-tree: expected INT then TERM to 1000, got '$FAKE_SIGNALS'" ;;
esac

# Neither signal kills -> fail closed (caller must not launch).
_reset
FAKE_ALIVE="1000"
FAKE_SIGINT_KILLS=0
FAKE_SIGTERM_KILLS=0
if fm_rc_stop_tree 1000; then
  fail "stop-tree: must fail closed when nothing kills the tree"
else
  pass "stop-tree: fails closed when the tree survives both signals"
fi

# --- 5. restart: refuses resume/continue (both value forms) ------------------
_reset
_run restart router-acct2 "claude --resume=abc remote-control --name router-acct2"
rc=$?
if [ "$rc" -ne 0 ] && grep -q -- '--resume/--continue' "$OUTF"; then
  pass "restart: refuses a --launch carrying --resume=value"
else
  fail "restart: expected refusal for --resume=value, rc=$rc"
fi
_run restart router-acct2 "claude --resume abc remote-control --name router-acct2"
rc=$?
if [ "$rc" -ne 0 ]; then
  pass "restart: refuses a --launch carrying separate --resume value"
else
  fail "restart: expected refusal for --resume value, rc=$rc"
fi
_run restart router-acct2 "claude --continue remote-control --name router-acct2"
rc=$?
if [ "$rc" -ne 0 ]; then
  pass "restart: refuses a --launch carrying --continue"
else
  fail "restart: expected refusal for --continue, rc=$rc"
fi

# --- 6. restart: confirm-dead gate blocks the launch -------------------------
_reset
FAKE_ALIVE="1000"
FAKE_SIGINT_KILLS=0
FAKE_SIGTERM_KILLS=0
_run restart router-acct2 "bash /boot/start-router.sh"
rc=$?
if [ "$rc" -ne 0 ] && [ -z "$FAKE_SPAWNED" ]; then
  pass "restart: refuses to launch while the old tree is still alive"
else
  fail "restart: expected no launch when stop fails, rc=$rc spawned='$FAKE_SPAWNED'"
fi

# --- 7. restart: happy path stops old, launches new --------------------------
_reset
FAKE_ALIVE="1000 1001"
_run restart router-acct2 "bash /boot/start-router.sh"
rc=$?
if [ "$rc" -eq 0 ] && [ "$FAKE_SPAWNED" = "bash /boot/start-router.sh" ] && grep -q 9999 "$OUTF"; then
  pass "restart: stops the old tree then launches --launch and prints the new pid"
else
  fail "restart: expected success + launch + new pid, rc=$rc spawned='$FAKE_SPAWNED'"
fi
case "$FAKE_SIGNALS" in
  *"INT:1000"*"INT:1001"*) pass "restart: signalled the old router tree before launching" ;;
  *) fail "restart: expected INT to old tree, got '$FAKE_SIGNALS'" ;;
esac

# --- 8. restart: no old process found still launches (crashed-router case) ---
_reset
FM_TEST_TABLE="$FM_TABLE_NOMATCH"
FAKE_ALIVE=""
_run restart router-acct2 "bash /boot/start-router.sh"
rc=$?
if [ "$rc" -eq 0 ] && [ "$FAKE_SPAWNED" = "bash /boot/start-router.sh" ] && [ -z "$FAKE_SIGNALS" ]; then
  pass "restart: with no old process, launches without signalling (nothing to stop)"
else
  fail "restart: expected launch with no old process, rc=$rc spawned='$FAKE_SPAWNED' signals='$FAKE_SIGNALS'"
fi

# --- 8b. restart: a launch that dies at once fails; an unwritable log refuses --
_reset
FAKE_ALIVE="1000 1001"
FAKE_SPAWN_DIES=1
_run restart router-acct2 "bash start-router-2.sh"
rc=$?
if [ "$rc" -eq 1 ] && grep -q 'no session is running now' "$OUTF" && ! grep -qx 9999 "$OUTF"; then
  pass "restart: a launch that exits before the settle check fails and prints no PID"
else
  fail "restart: expected settle failure, rc=$rc out='$(cat "$OUTF")'"
fi
_reset
FAKE_ALIVE="1000 1001"
fm_rc_restart_launch router-acct2 "" "bash start-router-2.sh" "$TMPDIR_TEST/no-such-dir/rc.log" >"$OUTF" 2>&1
rc=$?
if [ "$rc" -eq 1 ] && [ -z "$FAKE_SIGNALS" ] && [ -z "$FAKE_SPAWNED" ] && grep -q 'not writable' "$OUTF"; then
  pass "restart: an unwritable --log refuses before stopping the old session"
else
  fail "restart: expected --log refusal before stop, rc=$rc signals='$FAKE_SIGNALS'"
fi

# --- 8c. restart lock: a concurrent restart refuses before touching anything --
if command -v flock >/dev/null 2>&1; then
  (exec 9>>"$FM_RC_LOCK_FILE"; flock 9; exec sleep 30) &
  holder=$!
  i=0
  while flock -n "$FM_RC_LOCK_FILE" true 2>/dev/null && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  _reset
  FAKE_ALIVE="1000 1001"
  _run restart router-acct2 "bash start-router-2.sh"
  rc=$?
  if [ "$rc" -eq 1 ] && [ -z "$FAKE_SIGNALS" ] && [ -z "$FAKE_SPAWNED" ] && grep -q 'another restart holds' "$OUTF"; then
    pass "lock: a --launch restart refuses while another restart holds the flock"
  else
    fail "lock: expected flock refusal, rc=$rc signals='$FAKE_SIGNALS' out='$(cat "$OUTF")'"
  fi
  kill "$holder" 2>/dev/null
  wait "$holder" 2>/dev/null
  _reset
  FAKE_ALIVE="1000 1001"
  _run restart router-acct2 "bash start-router-2.sh"
  rc=$?
  _run restart router-acct2 "bash start-router-2.sh"
  rc2=$?
  if [ "$rc" -eq 0 ] && [ "$rc2" -eq 0 ]; then
    pass "lock: released after the holder exits and after each restart returns"
  else
    fail "lock: expected restarts to proceed once free, rc=$rc rc2=$rc2 out='$(cat "$OUTF")'"
  fi
fi
mkdir -p "$TMPDIR_TEST/noflock"
_reset
FAKE_ALIVE="1000 1001"
PATH="$TMPDIR_TEST/noflock" _run restart router-acct2 "bash start-router-2.sh"
rc=$?
if [ "$rc" -eq 1 ] && [ -z "$FAKE_SIGNALS" ] && [ -z "$FAKE_SPAWNED" ] && [ "$FAKE_ALIVE" = "1000 1001" ] && grep -q 'flock(1) is not installed' "$OUTF"; then
  pass "lock: without flock(1), a restart refuses before stopping the old session"
else
  fail "lock: expected missing-flock refusal, rc=$rc signals='$FAKE_SIGNALS' out='$(cat "$OUTF")'"
fi

# --- 9. wait-dead timeout returns non-zero -----------------------------------
_reset
FAKE_ALIVE="5555"
if fm_rc_wait_dead 3 5555; then
  fail "wait-dead: a surviving pid must time out non-zero"
else
  pass "wait-dead: a surviving pid times out non-zero"
fi
FAKE_ALIVE=""
if fm_rc_wait_dead 0 5555; then
  pass "wait-dead: an already-dead pid returns 0 even with a zero timeout"
else
  fail "wait-dead: an already-dead pid must return 0"
fi

# --- 10. detect: --name=value form and glob ----------------------------------
if fm_rc_matches "claude remote-control --name=router-acct2 --spawn session" router-acct2; then
  pass "matches: --name=value form matches"
else
  fail "matches: --name=value form must match"
fi
if fm_rc_matches "claude remote-control --name=router-acct1" "" 'router-acct*'; then
  pass "matches: --name-glob matches another account's router name"
else
  fail "matches: --name-glob router-acct* must match router-acct1"
fi
if fm_rc_matches "claude remote-control --name other" "" 'router-acct*'; then
  fail "matches: --name-glob must not match an unrelated name"
else
  pass "matches: --name-glob does not match an unrelated name"
fi

# --- 10b. detect: argv[0] must be a Claude executable ------------------------
for args in "node /usr/lib/node_modules/@anthropic-ai/claude-code/cli.js remote-control --name router-acct2" \
  "/home/u/.local/share/claude/versions/2.1.3 remote-control --name router-acct2" \
  "/home/u/.local/bin/claude remote-control --name router-acct2"; do
  if fm_rc_matches "$args" router-acct2; then
    pass "matches: Claude executable form '${args%% *}' matches"
  else
    fail "matches: Claude executable form '${args%% *}' must match"
  fi
done
for args in "bash -c claude remote-control --name router-acct2" \
  "ssh host claude remote-control --name router-acct2" \
  "node /srv/other.js remote-control --name router-acct2" \
  "/opt/claude-wrapper.sh remote-control --name router-acct2"; do
  if fm_rc_matches "$args" router-acct2; then
    fail "matches: non-Claude argv[0] in '$args' must not match"
  else
    pass "matches: non-Claude argv[0] in '$args' does not match"
  fi
done
_reset
FM_TEST_TABLE='5000 1 bash -c claude remote-control --name router-acct2
5100 1 claude remote-control --name router-acct2'
FAKE_ALIVE="5000 5100"
_run restart router-acct2 "bash start-router-2.sh"
case "$FAKE_SIGNALS" in
  *":5000"*) fail "restart: a wrapper shell carrying the router's words was signalled: '$FAKE_SIGNALS'" ;;
  *"INT:5100"*) pass "restart: only the Claude process is stopped, never a wrapper shell" ;;
  *) fail "restart: expected INT to 5100 only, got '$FAKE_SIGNALS'" ;;
esac
FM_TEST_TABLE="$FM_TABLE_DEFAULT"

# --- 11. detect: never matches this script, its caller shell or descendants --
# 7000 is the caller shell (ancestor) and 7100 this script; 7200 is a subshell
# of it. All three carry the matching words because --launch inlined the boot
# command, and the caller's argv names this script.
FM_TEST_TABLE='1000 1 claude remote-control --name router-acct2
7000 1 bash -c fm-remote-control-restart.sh --restart --launch "claude remote-control --name router-acct2" --name router-acct2
7100 7000 bash fm-remote-control-restart.sh --restart --name router-acct2 --launch claude remote-control --name router-acct2
7200 7100 bash fm-remote-control-restart.sh --restart --name router-acct2 --launch claude remote-control --name router-acct2'
out=$(FM_RC_SELF_PID=7100 fm_rc_find router-acct2 | paste -sd ' ' -)
if [ "$out" = 1000 ]; then
  pass "find: excludes self, ancestor and descendant processes"
else
  fail "find: expected only 1000 with self exclusion, got '$out'"
fi

# --- 11b. restart from inside the router's own tree refuses -----------------
# A hook (7100) runs under the bridge child 1001 of router 1000. The router is
# an ancestor of the caller: it must be detected, and restart must refuse
# without signalling (which would kill the caller) or launching a second one.
ANCESTOR_TABLE='1000 1 claude remote-control --name router-acct2 --spawn session
1001 1000 claude --print --sdk-url https://x
7100 1001 bash fm-remote-control-restart.sh --restart --name router-acct2 --launch bash start-router-2.sh'
FM_TEST_TABLE="$ANCESTOR_TABLE"
out=$(FM_RC_SELF_PID=7100 fm_rc_find router-acct2 | paste -sd ' ' -)
if [ "$out" = 1000 ]; then
  pass "find: a router that is an ancestor of the caller is still detected"
else
  fail "find: expected ancestor router 1000, got '$out'"
fi
_reset
FM_TEST_TABLE="$ANCESTOR_TABLE"
FAKE_ALIVE="1000 1001"
FM_RC_SELF_PID=7100
_run restart router-acct2 "bash start-router-2.sh"
rc=$?
unset FM_RC_SELF_PID
if [ "$rc" -eq 1 ] && [ -z "$FAKE_SIGNALS" ] && [ -z "$FAKE_SPAWNED" ] && grep -q 'ancestor' "$OUTF"; then
  pass "restart: refuses when the router is an ancestor of the caller"
else
  fail "restart: expected ancestor refusal, rc=$rc signals='$FAKE_SIGNALS' spawned='$FAKE_SPAWNED'"
fi
FM_TEST_TABLE="$FM_TABLE_DEFAULT"

# --- 12. never-resume guard: short flags --------------------------------------
for launch in "claude -c remote-control --name x" "claude -r abc remote-control --name x" "claude -rc remote-control" "bash -c 'claude -c remote-control --name x'" "/opt/bin/claude	-r abc remote-control" "/home/u/.local/share/claude/versions/2.1.3 -c remote-control --name router-acct1" "node /usr/lib/node_modules/@anthropic-ai/claude-code/cli.js -r remote-control --name X"; do
  _reset
  _run restart router-acct2 "$launch"
  rc=$?
  if [ "$rc" -ne 0 ] && [ -z "$FAKE_SPAWNED" ] && [ -z "$FAKE_SIGNALS" ] && grep -q -- "word '-[rc]" "$OUTF"; then
    pass "restart: refuses short resume flag in '$launch' before signalling"
  else
    fail "restart: expected refusal for '$launch', rc=$rc"
  fi
done
if fm_rc_resume_words claude --model sonnet remote-control --name r --spawn session; then
  fail "resume-guard: the router's ordinary argv must pass"
else
  pass "resume-guard: the router's ordinary argv passes"
fi
_reset
FM_TEST_TABLE="$FM_TABLE_NOMATCH"
launch="/home/u/.local/share/claude/versions/2.1.3 remote-control --name router-acct1"
_run restart router-acct1 "$launch"
rc=$?
if [ "$rc" -eq 0 ] && [ "$FAKE_SPAWNED" = "$launch" ]; then
  pass "restart: a native-path launch without resume flags is accepted"
else
  fail "restart: native-path launch must be accepted, rc=$rc out='$(cat "$OUTF")'"
fi
# Wrapper shells' own short flags are not claude's -r/-c.
for launch in "bash -c 'start-router-2.sh'" "bash -lc start-router-2.sh"; do
  _reset
  FM_TEST_TABLE="$FM_TABLE_NOMATCH"
  _run restart router-acct2 "$launch"
  rc=$?
  if [ "$rc" -eq 0 ] && [ "$FAKE_SPAWNED" = "$launch" ]; then
    pass "restart: wrapper launch '$launch' is not mistaken for a resume"
  else
    fail "restart: wrapper launch '$launch' must be accepted, rc=$rc"
  fi
done

# --- 13. relaunch-same: replays argv, cwd and account on either account -------
# A fake /proc: argv, environ and cwd per pid. Router 1000 runs on account 1
# (CLAUDE_CONFIG_DIR=$HOME/.claude), router 3500 on account 2.
PROCR="$TMPDIR_TEST/proc"
_mkproc() {  # <pid> <cwd> <environ-entry...> -- <argv...>
  local pid=$1 cwd=$2
  shift 2
  mkdir -p "$PROCR/$pid"
  : >"$PROCR/$pid/environ"
  while [ "$1" != -- ]; do printf '%s\0' "$1" >>"$PROCR/$pid/environ"; shift; done
  shift
  : >"$PROCR/$pid/cmdline"
  for a in "$@"; do printf '%s\0' "$a" >>"$PROCR/$pid/cmdline"; done
  ln -sfn "$cwd" "$PROCR/$pid/cwd"
}
mkdir -p "$TMPDIR_TEST/home"
_mkproc 1000 "$TMPDIR_TEST/home" CLAUDE_CONFIG_DIR=/h/.claude FM_ROUTER=1 ANTHROPIC_MODEL=sonnet ANTHROPIC_API_KEY=never-copied -- \
  claude --model sonnet remote-control --name router-acct1 --spawn session
_mkproc 3500 "$TMPDIR_TEST/home" CLAUDE_CONFIG_DIR=/h/.claude-secondary FM_ROUTER=1 -- \
  claude --model sonnet remote-control --name router-acct2 --spawn session
_mkproc 3600 "$TMPDIR_TEST/home" FM_ROUTER=1 -- \
  claude remote-control --name router-default
FM_RC_PROC_ROOT="$PROCR"
FAKE_AUTH_OUT='{ "loggedIn": true, "authMethod": "claude.ai" }'
# fm_rc_auth_ok reads auth status through $(...), so the double records its
# environment in a file rather than a variable.
AUTH_ENV_F="$TMPDIR_TEST/auth-env"
fm_rc_auth_status() { printf '%s' "$*" >"$AUTH_ENV_F"; printf '%s\n' "$FAKE_AUTH_OUT"; }
FAKE_SPAWN_CWD=""
FAKE_SPAWN_ARGS=""
fm_rc_spawn_argv() {
  FAKE_SPAWN_CWD=$1
  shift 2
  FAKE_SPAWN_ARGS="$*"
  _fake_launched
}
fm_rc_exec_ok() { return 0; }
_reset_same() {
  _reset
  FAKE_SPAWN_CWD=""
  FAKE_SPAWN_ARGS=""
  : >"$AUTH_ENV_F"
  FAKE_AUTH_OUT='{ "loggedIn": true, "authMethod": "claude.ai" }'
  FM_TEST_TABLE='1000 1 claude --model sonnet remote-control --name router-acct1 --spawn session
1001 1000 claude --print --sdk-url https://x --resume=abc
3500 1 claude --model sonnet remote-control --name router-acct2 --spawn session
3600 1 claude remote-control --name router-default'
}
_same() { fm_rc_restart_same "$@" >"$OUTF" 2>&1; }

_reset_same
FAKE_ALIVE="1000 1001"
_same "" 'router-acct1' "" FM_ROUTER ANTHROPIC_MODEL
rc=$?
if [ "$rc" -eq 0 ] \
  && [ "$FAKE_SPAWN_ARGS" = "-u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u CLAUDE_CODE_SSE_PORT CLAUDE_CONFIG_DIR=/h/.claude FM_ROUTER=1 ANTHROPIC_MODEL=sonnet -- claude --model sonnet remote-control --name router-acct1 --spawn session" ] \
  && [ "$FAKE_SPAWN_CWD" = "$TMPDIR_TEST/home" ] && grep -q 9999 "$OUTF"; then
  pass "relaunch-same: account-1 router comes back on account 1 with its own argv and cwd"
else
  fail "relaunch-same: account 1 replay wrong, rc=$rc cwd='$FAKE_SPAWN_CWD' args='$FAKE_SPAWN_ARGS'"
fi
case "$FAKE_SPAWN_ARGS" in
  *API_KEY*|*never-copied*) fail "relaunch-same: a credential variable leaked into the relaunch" ;;
  *) pass "relaunch-same: only kept variables are copied" ;;
esac
case "$FAKE_SIGNALS" in
  *"INT:1000"*"INT:1001"*) pass "relaunch-same: stopped the old account-1 tree first" ;;
  *) fail "relaunch-same: expected INT to 1000/1001, got '$FAKE_SIGNALS'" ;;
esac
auth_env=$(cat "$AUTH_ENV_F")
case "$auth_env" in
  "-u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u CLAUDE_CODE_SSE_PORT CLAUDE_CONFIG_DIR=/h/.claude "*) pass "relaunch-same: auth preflight checked account 1 without the caller's session markers" ;;
  *) fail "relaunch-same: auth preflight env wrong: '$auth_env'" ;;
esac

_reset_same
FAKE_ALIVE="3500"
_same router-acct2 "" "" FM_ROUTER ANTHROPIC_MODEL
rc=$?
if [ "$rc" -eq 0 ] && [ "$FAKE_SPAWN_ARGS" = "-u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u CLAUDE_CODE_SSE_PORT -u ANTHROPIC_MODEL CLAUDE_CONFIG_DIR=/h/.claude-secondary FM_ROUTER=1 -- claude --model sonnet remote-control --name router-acct2 --spawn session" ]; then
  pass "relaunch-same: account-2 router comes back on account 2; absent kept var is unset before any assignment"
else
  fail "relaunch-same: account 2 replay wrong, rc=$rc args='$FAKE_SPAWN_ARGS'"
fi

_reset_same
FAKE_ALIVE="3600"
_same router-default "" ""
rc=$?
if [ "$rc" -eq 0 ] && [ "$FAKE_SPAWN_ARGS" = "-u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u CLAUDE_CODE_SSE_PORT -u CLAUDE_CONFIG_DIR -- claude remote-control --name router-default" ]; then
  pass "relaunch-same: a default-account session relaunches with CLAUDE_CONFIG_DIR unset"
else
  fail "relaunch-same: default account replay wrong, rc=$rc args='$FAKE_SPAWN_ARGS'"
fi

# Auth preflight refuses before anything is stopped (Remote Control could not
# re-register), for the text form too.
for out in '{ "authMethod": "api_key" }' '' 'authMethod=none'; do
  _reset_same
  FAKE_ALIVE="1000 1001"
  FAKE_AUTH_OUT=$out
  _same router-acct1 "" ""
  rc=$?
  if [ "$rc" -eq 1 ] && [ -z "$FAKE_SIGNALS" ] && [ -z "$FAKE_SPAWN_ARGS" ] && grep -q 'claude.ai' "$OUTF"; then
    pass "relaunch-same: auth status '$out' refuses and leaves the old session running"
  else
    fail "relaunch-same: expected auth refusal for '$out', rc=$rc signals='$FAKE_SIGNALS'"
  fi
done
_reset_same
FAKE_ALIVE="1000 1001"
FAKE_AUTH_OUT='authMethod=claude.ai'
if _same router-acct1 "" ""; then
  pass "relaunch-same: text-form authMethod=claude.ai is accepted"
else
  fail "relaunch-same: text-form authMethod=claude.ai must be accepted"
fi

# Ambiguity, credential keep-env, and unreadable proc entries refuse.
_reset_same
FAKE_ALIVE="1000 3500"
_same "" 'router-acct*' ""
rc=$?
if [ "$rc" -eq 1 ] && [ -z "$FAKE_SIGNALS" ] && grep -q 'exactly one' "$OUTF"; then
  pass "relaunch-same: two matches refuse without signalling"
else
  fail "relaunch-same: expected ambiguity refusal, rc=$rc"
fi
_reset_same
_same router-acct1 "" "" ANTHROPIC_API_KEY
rc=$?
if [ "$rc" -eq 2 ] && [ -z "$FAKE_SIGNALS" ]; then
  pass "relaunch-same: a credential-like --keep-env is refused"
else
  fail "relaunch-same: expected --keep-env refusal, rc=$rc"
fi
_reset_same
FM_TEST_TABLE='4100 1 claude remote-control --name ghost'
_same ghost "" ""
rc=$?
if [ "$rc" -eq 1 ] && [ -z "$FAKE_SIGNALS" ]; then
  pass "relaunch-same: unreadable /proc entry refuses without signalling"
else
  fail "relaunch-same: expected /proc refusal, rc=$rc"
fi
_mkproc 4200 "$TMPDIR_TEST/home" -- claude --continue remote-control --name resumer
_reset_same
FM_TEST_TABLE='4200 1 claude --continue remote-control --name resumer'
_same resumer "" ""
rc=$?
if [ "$rc" -eq 1 ] && [ -z "$FAKE_SIGNALS" ] && [ -z "$FAKE_SPAWN_ARGS" ]; then
  pass "relaunch-same: an old argv carrying --continue is never replayed"
else
  fail "relaunch-same: expected never-resume refusal on replay, rc=$rc"
fi
if command -v flock >/dev/null 2>&1; then
  (exec 9>>"$FM_RC_LOCK_FILE"; flock 9; exec sleep 30) &
  holder=$!
  i=0
  while flock -n "$FM_RC_LOCK_FILE" true 2>/dev/null && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  _reset_same
  FAKE_ALIVE="1000 1001"
  _same router-acct1 "" ""
  rc=$?
  kill "$holder" 2>/dev/null
  wait "$holder" 2>/dev/null
  if [ "$rc" -eq 1 ] && [ -z "$FAKE_SIGNALS" ] && [ -z "$FAKE_SPAWN_ARGS" ] && grep -q 'another restart holds' "$OUTF"; then
    pass "relaunch-same: refuses while another restart holds the lock"
  else
    fail "relaunch-same: expected lock refusal, rc=$rc"
  fi
fi
_mkproc 4300 "$TMPDIR_TEST/home" -- bash -c 'claude remote-control --name wrapped'
_reset_same
FM_TEST_TABLE='4300 1 claude remote-control --name wrapped'
_same wrapped "" ""
rc=$?
if [ "$rc" -eq 1 ] && [ -z "$FAKE_SIGNALS" ] && grep -q 'not a Claude executable' "$OUTF"; then
  pass "relaunch-same: a /proc argv whose argv[0] is not Claude is never replayed"
else
  fail "relaunch-same: expected argv[0] refusal, rc=$rc"
fi
_reset_same
FAKE_ALIVE="1000 1001"
FAKE_SPAWN_DIES=1
_same router-acct1 "" ""
rc=$?
if [ "$rc" -eq 1 ] && grep -q 'no session is running now' "$OUTF"; then
  pass "relaunch-same: a relaunch that exits before the settle check fails"
else
  fail "relaunch-same: expected settle failure, rc=$rc"
fi
# --- 13b. restart --launch with --pane fails closed on an unprovable pane ----
# No env variable proves pid 5000's pane, so a pane-scoped launch must refuse
# instead of launching a second router beside the live one.
_mkproc 5000 "$TMPDIR_TEST/home" FM_ROUTER=1 -- claude remote-control --name pane-router
_mkproc 5001 "$TMPDIR_TEST/home" HERDR_PANE_ID=wTEST:p1 FM_ROUTER=1 -- claude remote-control --name pane-router-on
_mkproc 5002 "$TMPDIR_TEST/home" TMUX_PANE=wTEST:p2 FM_ROUTER=1 -- claude remote-control --name pane-router-other
_reset
FM_TEST_TABLE='5000 1 claude remote-control --name pane-router
5001 1 claude remote-control --name pane-router-on
5002 1 claude remote-control --name pane-router-other'
FM_RC_OPT_PANE=wTEST:p1
FAKE_ALIVE="5000"
_run restart pane-router "bash start-router.sh"
rc=$?
if [ "$rc" -eq 1 ] && [ -z "$FAKE_SIGNALS" ] && [ -z "$FAKE_SPAWNED" ] && grep -q 'matched no provable session' "$OUTF"; then
  pass "restart: --pane --launch refuses when the only name match cannot prove its pane"
else
  fail "restart: expected unprovable-pane refusal, rc=$rc signals='$FAKE_SIGNALS' spawned='$FAKE_SPAWNED' out='$(cat "$OUTF")'"
fi
_reset
FM_TEST_TABLE="$FM_TABLE_NOMATCH"
FM_RC_OPT_PANE=wTEST:p1
FAKE_ALIVE=""
_run restart router-acct2 "bash start-router.sh"
rc=$?
if [ "$rc" -eq 1 ] && [ -z "$FAKE_SIGNALS" ] && [ -z "$FAKE_SPAWNED" ] && grep -q 'matched no provable session' "$OUTF"; then
  pass "restart: --pane --launch refuses an empty pane-scoped match set"
else
  fail "restart: expected empty-pane-match refusal, rc=$rc signals='$FAKE_SIGNALS' spawned='$FAKE_SPAWNED' out='$(cat "$OUTF")'"
fi
_reset
FM_TEST_TABLE='5001 1 claude remote-control --name pane-router-on'
FM_RC_OPT_PANE=wTEST:p1
FAKE_ALIVE="5001"
_run restart pane-router-on "bash start-router.sh"
rc=$?
if [ "$rc" -eq 0 ] && [ "$FAKE_SPAWNED" = "bash start-router.sh" ] && case "$FAKE_SIGNALS" in *"INT:5001"*) true ;; *) false ;; esac; then
  pass "restart: --pane --launch replaces the session provably on that pane"
else
  fail "restart: expected pane-scoped launch success, rc=$rc signals='$FAKE_SIGNALS' spawned='$FAKE_SPAWNED' out='$(cat "$OUTF")'"
fi
FM_RC_OPT_PANE=""
_reset
FM_RC_PROC_ROOT=/proc

# --- 14. CLI: usage errors exit 2, --help exits 0, nothing hangs -------------
BIN="$ROOT/bin/fm-remote-control-restart.sh"
_cli() {  # <expected-rc> <label> <args...>
  local want=$1 label=$2 rc
  shift 2
  if command -v timeout >/dev/null 2>&1; then
    timeout 10 bash "$BIN" "$@" >"$OUTF" 2>&1
  else
    bash "$BIN" "$@" >"$OUTF" 2>&1
  fi
  rc=$?
  if [ "$rc" -eq "$want" ]; then
    pass "cli: $label exits $want"
  else
    fail "cli: $label expected exit $want, got $rc"
  fi
}
_cli 0 "--help" --help
_cli 2 "no mode" --name x
_cli 2 "unknown argument" --detect --bogus
_cli 2 "--detect without a name" --detect
_cli 2 "--restart without a name" --restart --launch true
_cli 2 "--restart without a launch" --restart --name x
_cli 2 "trailing --name with no value" --restart --launch x --name
_cli 2 "trailing --launch with no value" --restart --name x --launch
_cli 2 "trailing --log with no value" --restart --name x --launch true --log
_cli 2 "--name with --name-glob" --detect --name x --name-glob 'x*'
_cli 2 "--launch with --relaunch-same" --restart --name x --launch true --relaunch-same
_cli 2 "--keep-env without --relaunch-same" --restart --name x --launch true --keep-env FOO
_cli 2 "--pane with no value" --detect --name x --pane
_cli 2 "--pane with an empty value" --detect --name x --pane ""
_cli 2 "--name with an empty value" --detect --pane wTEST:p1 --name ""
_cli 2 "--name-glob with an empty value" --detect --pane wTEST:p1 --name-glob ""
_cli 2 "--expect-pid with no value" --restart --name x --launch true --expect-pid
_cli 2 "--expect-pid with an empty value" --restart --name x --launch true --expect-pid ""
_cli 2 "non-numeric --expect-pid" --restart --name x --launch true --expect-pid abc
_cli 2 "zero --expect-pid" --restart --name x --launch true --expect-pid 0
_cli 2 "--expect-pid with --detect" --detect --name x --expect-pid 123
_cli 1 "--detect with no live match" --detect --name fm-rc-test-no-such-session-$$

# --- 15. real launch: scrubbed Claude markers and a detached session ---------
# No session matches the unique name, so the real fm_rc_spawn launches the
# command, which records its environment and session id, then stays in the
# foreground (as `exec claude ...` would) past the settle check.
PROBE="$TMPDIR_TEST/probe"
REAL_PIDS=()
_kill_real() {  # stop only the processes this test launched
  local p
  for p in ${REAL_PIDS[@]+"${REAL_PIDS[@]}"}; do kill "$p" 2>/dev/null || true; done
  REAL_PIDS=()
}
CLAUDECODE=1 CLAUDE_CODE_ENTRYPOINT=cli CLAUDE_CODE_SSE_PORT=1234 FM_RC_PROBE_KEEP=kept FM_RC_SETTLE_TIMEOUT=1 \
  bash "$BIN" --restart --name "fm-rc-test-none-$$" \
  --launch "printf '%s|%s|%s|%s|%s\n' \"\${CLAUDECODE-unset}\" \"\${CLAUDE_CODE_ENTRYPOINT-unset}\" \"\${CLAUDE_CODE_SSE_PORT-unset}\" \"\${FM_RC_PROBE_KEEP-unset}\" \"\$(ps -o sid= -p \$\$ | tr -d ' ')\" >'$PROBE.tmp'; mv '$PROBE.tmp' '$PROBE'; exec sleep 30" \
  >"$OUTF" 2>&1
rc=$?
newpid=$(grep -E '^[0-9]+$' "$OUTF" | tail -1)
[ -n "$newpid" ] && REAL_PIDS+=("$newpid")
i=0
while [ ! -s "$PROBE" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
IFS='|' read -r p_cc p_ep p_sse p_keep p_sid <"$PROBE" 2>/dev/null || true
if [ "$rc" -eq 0 ] && [ "${p_cc:-}" = unset ] && [ "${p_ep:-}" = unset ] && [ "${p_sse:-}" = unset ] && [ "${p_keep:-}" = kept ]; then
  pass "launch: the new session does not inherit the caller's Claude session markers"
else
  fail "launch: env scrub wrong, rc=$rc probe='$(cat "$PROBE" 2>/dev/null)'"
fi
if command -v setsid >/dev/null 2>&1; then
  my_sid=$(ps -o sid= -p $$ | tr -d ' ')
  if [ -n "${p_sid:-}" ] && [ "$p_sid" != "$my_sid" ]; then
    pass "launch: the new session runs in its own session (setsid)"
  else
    fail "launch: expected a new session id, got '${p_sid:-}' vs caller '$my_sid'"
  fi
fi
if command -v flock >/dev/null 2>&1; then
  if [ -n "$newpid" ] && kill -0 "$newpid" 2>/dev/null && flock -n "$FM_RC_LOCK_FILE" true; then
    pass "launch: the running new session does not hold the restart lock"
  else
    fail "launch: restart lock still held while the new session runs (pid=${newpid:-none})"
  fi
fi
_kill_real
FM_RC_SETTLE_TIMEOUT=1 bash "$BIN" --restart --name "fm-rc-test-none-$$" --launch "exit 3" >"$OUTF" 2>&1
rc=$?
if [ "$rc" -eq 1 ] && grep -q 'no session is running now' "$OUTF"; then
  pass "launch: a real command that exits at once fails the settle check (exit 1)"
else
  fail "launch: expected real settle failure, rc=$rc out='$(cat "$OUTF")'"
fi

# --- 16. real env(1): --relaunch-same auth probe and launch, failure paths ----
# A subshell re-sources the script so the REAL fm_rc_auth_status,
# fm_rc_spawn_argv, fm_rc_exec_ok and fm_rc_settled run, with real env(1) and a
# mock `claude` executable. Only the process table, /proc and the old session's
# signals are faked: nothing real is ever signalled except what this test starts.
MOCKB="$TMPDIR_TEST/mockbin"
MOCKO="$TMPDIR_TEST/mockout"
mkdir -p "$MOCKB" "$MOCKO" "$TMPDIR_TEST/work"
cat >"$MOCKB/claude" <<MOCK
#!/usr/bin/env bash
if [ "\${1:-}" = auth ]; then
  env >'$MOCKO/auth-env'
  printf '{ "loggedIn": true, "authMethod": "claude.ai" }\n'
  exit 0
fi
[ -e '$MOCKO/crash' ] && exit 3
{ pwd; printf '%s\n' "\$@"; } >'$MOCKO/run-args.tmp'
env >'$MOCKO/run-env.tmp'
mv '$MOCKO/run-env.tmp' '$MOCKO/run-env'
mv '$MOCKO/run-args.tmp' '$MOCKO/run-args'
exec sleep 30
MOCK
chmod +x "$MOCKB/claude"
RPROC="$TMPDIR_TEST/rproc"
mkdir -p "$RPROC/4242"
printf '%s\0' CLAUDE_CONFIG_DIR=/h/.claude-secondary FM_ROUTER=1 >"$RPROC/4242/environ"
ln -sfn "$TMPDIR_TEST/work" "$RPROC/4242/cwd"
_rcmd() {  # <argv...>: write pid 4242's cmdline
  : >"$RPROC/4242/cmdline"
  local a
  for a in "$@"; do printf '%s\0' "$a" >>"$RPROC/4242/cmdline"; done
}
# _real_same <logfile>: run --relaunch-same on pid 4242 with real primitives.
# The caller carries Claude session markers and an ANTHROPIC_MODEL that the
# old session did not have, so a correct env(1) call must unset all of them.
_real_same() {
  rm -f "$MOCKO/signals" "$MOCKO/auth-env" "$MOCKO/run-env" "$MOCKO/run-args"
  (
    # shellcheck source=bin/fm-remote-control-restart.sh
    . "$ROOT/bin/fm-remote-control-restart.sh"
    FM_RC_PROC_ROOT=$RPROC
    FM_RC_SETTLE_TIMEOUT=1
    export CLAUDECODE=1 CLAUDE_CODE_ENTRYPOINT=cli ANTHROPIC_MODEL=caller-model
    # shellcheck disable=SC2329 # invoked by the re-sourced script
    fm_rc_proc_table() { printf '4242 1 %s remote-control --name rt-real --spawn session\n' "$(head -c 200 "$RPROC/4242/cmdline" | tr '\0' ' ' | cut -d' ' -f1)"; }
    fm_rc_send_signal() { printf '%s:%s\n' "$1" "$2" >>"$MOCKO/signals"; }
    fm_rc_pid_alive() { [ "$1" = 4242 ] && return 1; kill -0 "$1" 2>/dev/null; }
    fm_rc_restart_same rt-real "" "$1" FM_ROUTER ANTHROPIC_MODEL
  ) >"$OUTF" 2>&1
}
_rcmd "$MOCKB/claude" remote-control --name rt-real --spawn session
_real_same "$TMPDIR_TEST/rc.log"
rc=$?
newpid=$(grep -E '^[0-9]+$' "$OUTF" | tail -1)
[ -n "$newpid" ] && REAL_PIDS+=("$newpid")
i=0
while [ ! -s "$MOCKO/run-args" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
if [ "$rc" -eq 0 ] && [ -n "$newpid" ] && kill -0 "$newpid" 2>/dev/null; then
  pass "real-env: --relaunch-same with an absent --keep-env var launches and survives (no env(1) 127)"
else
  fail "real-env: relaunch failed, rc=$rc out='$(cat "$OUTF")'"
fi
for f in auth-env run-env; do
  if grep -qx 'CLAUDE_CONFIG_DIR=/h/.claude-secondary' "$MOCKO/$f" 2>/dev/null \
    && grep -qx 'FM_ROUTER=1' "$MOCKO/$f" \
    && ! grep -q '^ANTHROPIC_MODEL=' "$MOCKO/$f" \
    && ! grep -q '^CLAUDECODE=' "$MOCKO/$f" \
    && ! grep -q '^CLAUDE_CODE_ENTRYPOINT=' "$MOCKO/$f"; then
    pass "real-env: $f has the old account and kept vars, no absent var or caller markers"
  else
    fail "real-env: $f wrong or missing"
  fi
done
if [ "$(head -1 "$MOCKO/run-args" 2>/dev/null)" = "$TMPDIR_TEST/work" ] && grep -qx rt-real "$MOCKO/run-args"; then
  pass "real-env: the relaunch runs the old argv in the old working directory"
else
  fail "real-env: relaunch cwd/argv wrong: '$({ tr '\n' ' ' <"$MOCKO/run-args"; } 2>/dev/null)'"
fi
_kill_real

_rcmd "$MOCKB/missing/claude" remote-control --name rt-real --spawn session
_real_same ""
rc=$?
if [ "$rc" -eq 1 ] && [ ! -e "$MOCKO/signals" ] && grep -q 'does not resolve to an executable' "$OUTF"; then
  pass "real-env: a missing argv[0] refuses before the old session is stopped"
else
  fail "real-env: expected missing-binary refusal before stop, rc=$rc out='$(cat "$OUTF")'"
fi
_rcmd "$MOCKB/claude" remote-control --name rt-real --spawn session
_real_same "$TMPDIR_TEST/no-such-dir/rc.log"
rc=$?
if [ "$rc" -eq 1 ] && [ ! -e "$MOCKO/signals" ] && grep -q 'not writable' "$OUTF"; then
  pass "real-env: an unwritable --log refuses before the old session is stopped"
else
  fail "real-env: expected --log refusal before stop, rc=$rc out='$(cat "$OUTF")'"
fi
: >"$MOCKO/crash"
_real_same "$TMPDIR_TEST/rc.log"
rc=$?
rm -f "$MOCKO/crash"
if [ "$rc" -eq 1 ] && [ -s "$MOCKO/signals" ] && grep -q 'no session is running now' "$OUTF" && ! grep -qE '^[0-9]+$' "$OUTF"; then
  pass "real-env: a relaunch that crashes at once exits 1 and prints no PID"
else
  fail "real-env: expected crash detection, rc=$rc out='$(cat "$OUTF")'"
fi

# --- 17. real processes: pane-scoped detect, restart, expect-pid idempotence ---
# Reproduces the observed remote-control auto-clear sequence with real OS
# processes and no Claude harness: a `/bin/bash` symlink named `claude` executes
# a fake router script whose process argv is that Claude path followed by the
# real router flags (`--model sonnet remote-control --name ... --spawn
# session`). The script records its cwd/argv/env and keeps a direct child alive,
# as the real router/bridge tree does. Nothing here types into a pane or needs
# a composer: the status-screen pane is represented only by its pane identity
# (HERDR_PANE_ID). Only processes this test starts are signalled or killed.
RPROC_BIN="$TMPDIR_TEST/realbin"
RPROC_OUT="$TMPDIR_TEST/realout"
RPROC_WORK="$TMPDIR_TEST/realwork"
RPROC_CONFIG="$TMPDIR_TEST/realclaude"
RPROC_AUTH="$TMPDIR_TEST/realauth"
RPROC_ROUTER="$TMPDIR_TEST/fake-router.sh"
RPROC_LOG="$TMPDIR_TEST/real-rc.log"
mkdir -p "$RPROC_BIN" "$RPROC_OUT" "$RPROC_WORK" "$RPROC_CONFIG" "$RPROC_AUTH"
# A symlink to a binary preserves the caller's argv[0], so ps sees the real
# Claude path as argv[0] (a #! script would show the interpreter instead).
ln -s /bin/bash "$RPROC_BIN/claude"
cat >"$RPROC_ROUTER" <<'ROUTERSCRIPT'
out="${FM_RC_REAL_OUT:?}/proc.$$"
{
  printf 'pid=%s\n' "$$"
  printf 'cwd=%s\n' "$(pwd)"
  printf 'argv0=%s\n' "$0"
  printf 'args=%s\n' "$*"
  printf 'env_HERDR_PANE_ID=%s\n' "${HERDR_PANE_ID-unset}"
  printf 'env_TMUX_PANE=%s\n' "${TMUX_PANE-unset}"
  printf 'env_CLAUDE_CONFIG_DIR=%s\n' "${CLAUDE_CONFIG_DIR-unset}"
  printf 'env_FM_ROUTER=%s\n' "${FM_ROUTER-unset}"
  printf 'env_ANTHROPIC_MODEL=%s\n' "${ANTHROPIC_MODEL-unset}"
} >"$out.tmp" && mv "$out.tmp" "$out"
sleep 30 &
child=$!
printf '%s\n' "$child" >"$out.child"
trap 'kill "$child" 2>/dev/null; exit 0' INT TERM
wait "$child"
ROUTERSCRIPT
# The auth preflight invokes `<claude path> auth status` from the caller's cwd;
# bash reads the file named `auth` there, so an auth-only script lives in a
# private cwd the restart runs from.
cat >"$RPROC_AUTH/auth" <<'AUTHSCRIPT'
printf '{"loggedIn":true,"authMethod":"claude.ai"}\n'
AUTHSCRIPT
chmod +x "$RPROC_AUTH/auth"
start_fake_router() {  # <pane> <name> <pidfile>: sets STARTED_PID
  local pane=$1 name=$2 pidf=$3
  (
    cd "$RPROC_WORK" || exit 1
    HERDR_PANE_ID="$pane" HERDR_ENV=1 FM_ROUTER=1 ANTHROPIC_MODEL=sonnet \
      CLAUDE_CONFIG_DIR="$RPROC_CONFIG" FM_RC_REAL_OUT="$RPROC_OUT" \
      exec "$RPROC_BIN/claude" "$RPROC_ROUTER" --model sonnet remote-control --name "$name" --spawn session
  ) >"$TMPDIR_TEST/real-$name.log" 2>&1 &
  STARTED_PID=$!
  printf '%s\n' "$STARTED_PID" >"$pidf"
  REAL_PIDS+=("$STARTED_PID")
}
_wait_proc_record() {  # <pid>
  local pid=$1 i=0
  while [ ! -s "$RPROC_OUT/proc.$pid" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
  [ -s "$RPROC_OUT/proc.$pid" ]
}
_wait_pid_gone() {  # <pid>
  local pid=$1 i=0
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 80 ]; do sleep 0.05; i=$((i + 1)); done
  ! kill -0 "$pid" 2>/dev/null
}
start_fake_router wTEST:p9 rc-test-router-acct2 "$TMPDIR_TEST/pid-old"
old_real=$STARTED_PID
start_fake_router wTEST:p8 rc-test-router-other "$TMPDIR_TEST/pid-other"
other_real=$STARTED_PID
_wait_proc_record "$old_real" || fail "real-process: old router never wrote its record"
_wait_proc_record "$other_real" || fail "real-process: other router never wrote its record"
old_child=$(cat "$RPROC_OUT/proc.$old_real.child" 2>/dev/null)
other_child=$(cat "$RPROC_OUT/proc.$other_real.child" 2>/dev/null)

if command -v timeout >/dev/null 2>&1; then
  timeout 10 bash "$BIN" --detect --name-glob 'rc-test-router-*' >"$OUTF" 2>&1
else
  bash "$BIN" --detect --name-glob 'rc-test-router-*' >"$OUTF" 2>&1
fi
if grep -qx "$old_real" "$OUTF" && grep -qx "$other_real" "$OUTF"; then
  pass "real-process: without --pane both real routers are detected"
else
  fail "real-process: unfiltered detect missed a router: '$(cat "$OUTF" | tr '\n' ' ')'"
fi
if command -v timeout >/dev/null 2>&1; then
  timeout 10 bash "$BIN" --detect --name-glob 'rc-test-router-*' --pane wTEST:p9 >"$OUTF" 2>&1
else
  bash "$BIN" --detect --name-glob 'rc-test-router-*' --pane wTEST:p9 >"$OUTF" 2>&1
fi
rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$OUTF")" = "$old_real" ]; then
  pass "real-process: --pane selects only the router in that pane"
else
  fail "real-process: --pane detect expected $old_real only, rc=$rc out='$(cat "$OUTF" | tr '\n' ' ')'"
fi
if command -v timeout >/dev/null 2>&1; then
  timeout 10 bash "$BIN" --detect --pane wTEST:p9 >"$OUTF" 2>&1
else
  bash "$BIN" --detect --pane wTEST:p9 >"$OUTF" 2>&1
fi
rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$OUTF")" = "$old_real" ]; then
  pass "real-process: --pane alone matches the remote-control session on that pane"
else
  fail "real-process: pane-only detect expected $old_real only, rc=$rc out='$(cat "$OUTF" | tr '\n' ' ')'"
fi
if command -v timeout >/dev/null 2>&1; then
  timeout 10 bash "$BIN" --detect --name-glob 'rc-test-router-*' --pane wTEST:no-such >"$OUTF" 2>&1
else
  bash "$BIN" --detect --name-glob 'rc-test-router-*' --pane wTEST:no-such >"$OUTF" 2>&1
fi
rc=$?
if [ "$rc" -eq 1 ] && [ ! -s "$OUTF" ]; then
  pass "real-process: a pane no router belongs to detects nothing (fails closed)"
else
  fail "real-process: unexpected pane miss result, rc=$rc out='$(cat "$OUTF" | tr '\n' ' ')'"
fi

# Restart the target pane's router only, with real env(1), real /proc and the
# real stop/launch/settle path. The waiter carries no pane env itself; the
# replacement's pane identity must come from the old process via --pane.
( cd "$RPROC_AUTH" && env -u HERDR_PANE_ID -u TMUX_PANE -u HERDR_ENV -u FM_ROUTER -u ANTHROPIC_MODEL \
  FM_RC_SETTLE_TIMEOUT=1 FM_RC_EXIT_TIMEOUT=1 FM_RC_KILL_TIMEOUT=1 \
  FM_RC_LOCK_FILE="$TMPDIR_TEST/real-rc.lock" PATH="$RPROC_BIN:$PATH" FM_RC_REAL_OUT="$RPROC_OUT" \
  bash "$BIN" --restart --name-glob 'rc-test-router-*' --pane wTEST:p9 \
    --expect-pid "$old_real" --relaunch-same \
    --keep-env FM_ROUTER --keep-env ANTHROPIC_MODEL --log "$RPROC_LOG" ) >"$OUTF" 2>&1
rc=$?
new_real=$(grep -E '^[0-9]+$' "$OUTF" | tail -1)
[ -n "$new_real" ] && REAL_PIDS+=("$new_real")
if [ "$rc" -eq 0 ] && [ -n "$new_real" ] && [ "$new_real" != "$old_real" ] \
  && _wait_pid_gone "$old_real" && _wait_pid_gone "$old_child" \
  && kill -0 "$new_real" 2>/dev/null; then
  pass "real-process: --pane --expect-pid --relaunch-same replaces the old tree with a fresh router"
else
  fail "real-process: restart failed, rc=$rc new='${new_real:-none}' out='$(cat "$OUTF")'"
fi
if _wait_proc_record "$new_real"; then
  rec="$RPROC_OUT/proc.$new_real"
  if grep -qx "cwd=$RPROC_WORK" "$rec" \
    && grep -qx "env_HERDR_PANE_ID=wTEST:p9" "$rec" \
    && grep -qx "env_FM_ROUTER=1" "$rec" \
    && grep -qx "env_ANTHROPIC_MODEL=sonnet" "$rec" \
    && grep -qx "env_CLAUDE_CONFIG_DIR=$RPROC_CONFIG" "$rec" \
    && grep -q -- "args=--model sonnet remote-control --name rc-test-router-acct2 --spawn session" "$rec"; then
    pass "real-process: replacement keeps argv, cwd, account and pane identity"
  else
    fail "real-process: replacement record wrong: '$(tr '\n' '|' <"$rec")'"
  fi
else
  fail "real-process: replacement never wrote its record"
fi
if kill -0 "$other_real" 2>/dev/null && kill -0 "$other_child" 2>/dev/null; then
  pass "real-process: the router in another pane is untouched"
else
  fail "real-process: another pane's router was killed"
fi
# A duplicate waiter for the same old receipt retries with the same old PID:
# the fresh router matches the pane but not --expect-pid, so nothing is killed
# or launched again (idempotent, fail-closed).
before_records=$(find "$RPROC_OUT" -maxdepth 1 -name 'proc.*' ! -name '*.child' | wc -l | tr -d ' ')
( cd "$RPROC_AUTH" && env FM_RC_SETTLE_TIMEOUT=1 FM_RC_EXIT_TIMEOUT=1 FM_RC_KILL_TIMEOUT=1 \
  FM_RC_LOCK_FILE="$TMPDIR_TEST/real-rc.lock" PATH="$RPROC_BIN:$PATH" FM_RC_REAL_OUT="$RPROC_OUT" \
  bash "$BIN" --restart --name-glob 'rc-test-router-*' --pane wTEST:p9 \
    --expect-pid "$old_real" --relaunch-same --log "$RPROC_LOG" ) >"$OUTF" 2>&1
rc=$?
after_records=$(find "$RPROC_OUT" -maxdepth 1 -name 'proc.*' ! -name '*.child' | wc -l | tr -d ' ')
if [ "$rc" -eq 1 ] && kill -0 "$new_real" 2>/dev/null && [ "$before_records" = "$after_records" ] \
  && grep -q -- "--expect-pid $old_real" "$OUTF"; then
  pass "real-process: a stale same-receipt retry refuses and leaves the fresh router running"
else
  fail "real-process: expected stale-retry refusal, rc=$rc out='$(cat "$OUTF")'"
fi
_kill_real
for p in "$old_child" "$other_child" "$(cat "$RPROC_OUT/proc.$new_real.child" 2>/dev/null)"; do
  [ -n "$p" ] && kill "$p" 2>/dev/null || true
done

if [ "$FAILED" -ne 0 ]; then
  echo "not ok - fm-remote-control-restart: one or more checks failed" >&2
  exit 1
fi
echo "ok - fm-remote-control-restart: all checks passed"
