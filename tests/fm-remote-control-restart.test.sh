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
fm_rc_spawn() {
  FAKE_SPAWNED="$1"
  FM_RC_SPAWN_PID="$FAKE_NEWPID"
}
_reset() {
  FAKE_ALIVE=""
  FAKE_SIGINT_KILLS=1
  FAKE_SIGTERM_KILLS=1
  FAKE_SIGNALS=""
  FAKE_SPAWNED=""
  FM_TEST_TABLE="$FM_TABLE_DEFAULT"
}
# Run the script under test with stdout+stderr to a file, no subshell.
_run() { fm_rc_cmd "$@" >"$OUTF" 2>&1; }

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

# --- 9. wait-dead timeout returns non-zero -----------------------------------
_reset
FAKE_ALIVE="5555"
FAKE_SIGINT_KILLS=0
FAKE_SIGTERM_KILLS=0
if fm_rc_stop_tree 5555; then
  fail "wait-dead: a surviving pid must time out non-zero"
else
  pass "wait-dead: a surviving pid times out non-zero"
fi

if [ "$FAILED" -ne 0 ]; then
  echo "not ok - fm-remote-control-restart: one or more checks failed" >&2
  exit 1
fi
echo "ok - fm-remote-control-restart: all checks passed"
