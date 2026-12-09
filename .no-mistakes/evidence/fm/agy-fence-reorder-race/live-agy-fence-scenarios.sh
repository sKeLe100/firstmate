#!/usr/bin/env bash
# Live end-to-end driver for the agy conversation-fence ordering change.
#
# Runs the REAL bin/fm-sessionstart-agy.sh (and the real Stop guard for the
# retirement boundary) byte-for-byte from the run worktree, copied unmodified
# into a disposable plain-checkout lab home, under a synthetic `agy` process so
# the product's own lock-ancestry detection is exercised. SessionStart payloads
# are synthetic; the home fixture's bin/fm-session-start.sh stands in for the
# heavy digest and mirrors the real startup's lock acquisition, exactly as the
# repo's own behavior suite does.
#
# Each scenario is one user-visible behavior: which conversation the fence names
# after a timeline of opens. Expected values are derived from the product's
# stated contract ("only the newest conversation owns the fence"), never from
# the implementation's ordering-record internals.
set -u

WT={run-worktree}
EV=~/.no-mistakes/evidence/01M9BN9AAMY5G5RV512W67S0RR
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX") || exit 1
TEMPLATE=$LAB/template
FAKEBIN=$LAB/fakebin
mkdir -p "$TEMPLATE" "$FAKEBIN"

PASSED=0
FAILED=0
S_NAME=
S_FAIL=0
S_CHECKS=0

cleanup() {
  # stop any leftover background holders
  jobs -p 2>/dev/null | while read -r p; do kill "$p" 2>/dev/null || true; done
  rm -rf "$LAB"
}
trap cleanup EXIT INT TERM

ok() { printf '  PASS: %s\n' "$*"; }
bad() { printf '  FAIL: %s\n' "$*"; S_FAIL=$((S_FAIL + 1)); }
note() { printf '  note: %s\n' "$*"; }

check_eq() {  # <expected> <actual> <label>
  S_CHECKS=$((S_CHECKS + 1))
  if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (expected [$1], got [$2])"; fi
}
check_ne() {
  S_CHECKS=$((S_CHECKS + 1))
  if [ "$1" != "$2" ]; then ok "$3"; else bad "$3 (unexpected [$1])"; fi
}
check_nonempty() {  # <value> <label>
  S_CHECKS=$((S_CHECKS + 1))
  if [ -n "$1" ]; then ok "$2"; else bad "$2 (empty)"; fi
}
digest_ok() {  # <file> <label>
  if jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' "$1" >/dev/null 2>&1; then
    S_CHECKS=$((S_CHECKS + 1)); ok "$2"
  else
    S_CHECKS=$((S_CHECKS + 1)); bad "$2 (no digest: $(head -c 300 "$1" 2>/dev/null))"
  fi
}

scenario_begin() {
  S_NAME=$1
  S_FAIL=0
  S_CHECKS=0
  printf '\n=== SCENARIO: %s\n' "$S_NAME"
}
scenario_end() {
  if [ "$S_FAIL" -eq 0 ]; then
    printf 'RESULT %s: PASS (%s checks)\n' "$S_NAME" "$S_CHECKS"
    PASSED=$((PASSED + 1))
  else
    printf 'RESULT %s: FAIL (%s of %s checks failed)\n' "$S_NAME" "$S_FAIL" "$S_CHECKS"
    FAILED=$((FAILED + 1))
  fi
}

# --- fixture assembly -------------------------------------------------------
printf 'worktree HEAD: %s\n' "$(git -C "$WT" rev-parse HEAD)"
build_template() {
  : > "$TEMPLATE/AGENTS.md"
  mkdir -p "$TEMPLATE/docs"
  cp -a "$WT/bin" "$TEMPLATE/bin"
  cp -a "$WT/.agents" "$TEMPLATE/.agents"
  cp -a "$WT/docs/supervision-protocols" "$TEMPLATE/docs/supervision-protocols"
  cat > "$TEMPLATE/bin/fm-session-start.sh" <<'SH'
#!/usr/bin/env bash
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}"
printf '%s\n' "$*" >> "$FM_HOME/state/digest-args"
"$SCRIPT_DIR/fm-lock.sh" || true
"$SCRIPT_DIR/fm-supervision-instructions.sh"
completion_pid=$(cat "$FM_HOME/state/.lock" 2>/dev/null || true)
[ -z "$completion_pid" ] || printf '%s\n' "$completion_pid" > "$FM_HOME/state/.session-start-complete"
SH
  chmod +x "$TEMPLATE/bin/fm-session-start.sh"
}
build_template

# Prove the hook that runs is the reviewed one, unmodified.
for f in fm-sessionstart-agy.sh fm-turnend-guard-agy.sh; do
  if [ "$(sha256sum "$WT/bin/$f" | awk '{print $1}')" = "$(sha256sum "$TEMPLATE/bin/$f" | awk '{print $1}')" ]; then
    printf 'script identity ok: bin/%s sha256=%s\n' "$f" "$(sha256sum "$WT/bin/$f" | awk '{print $1}')"
  else
    printf 'FATAL: bin/%s in the lab differs from the worktree\n' "$f"
    exit 1
  fi
done

# Synthetic harness process named `agy`: forks bash -c <command> and waits, so
# bin/fm-session-lock-lib.sh sees a genuine agy ancestry entry.
cat > "$LAB/fake-agy.c" <<'C'
#include <errno.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
int main(int argc, char **argv) {
  int status; pid_t child;
  if (argc != 3 || strcmp(argv[1], "-c") != 0) return 64;
  child = fork();
  if (child < 0) return 70;
  if (child == 0) { execl("/bin/bash", "bash", "-c", argv[2], (char *)0); _exit(127); }
  while (waitpid(child, &status, 0) < 0) { if (errno != EINTR) return 71; }
  if (WIFEXITED(status)) return WEXITSTATUS(status);
  if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
  return 72;
}
C
cc -o "$FAKEBIN/agy" "$LAB/fake-agy.c" || { echo "FATAL: cannot build fake agy"; exit 1; }

new_home() {  # <name> -> prints path
  local home=$LAB/$1
  mkdir -p "$home"
  cp -al "$TEMPLATE"/. "$home"/
  mkdir -p "$home/state" "$home/data" "$home/config"
  git init -q -b main "$home"
  printf '%s\n' "$home"
}

run_agy() {  # <home> <child-command> [VAR=value ...]
  local home=$1 cmd=$2
  shift 2
  timeout 90 env \
    -u CLAUDECODE -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID \
    -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
    -u GEMINI_CLI -u ATLASSIAN_AGENT_TYPE -u ROVODEV_CLI \
    -u PI_CODING_AGENT -u FM_PI_HARNESS -u FM_OMP_HARNESS -u GROK_AGENT \
    -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS \
    -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE \
    -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
    -u FM_SESSIONSTART_BOUNDED \
    "$@" FM_HOME="$home" PATH="$FAKEBIN:$PATH" "$FAKEBIN/agy" -c "$cmd"
}

payload() {  # <home> <id> <source>
  printf '{"sessionId":"s-1","conversationId":"%s","workspacePaths":["%s"],"source":"%s"}' "$2" "$1" "$3"
}

fence() { cat "$1/state/.agy-active-conversation" 2>/dev/null; }
owner() { cat "$1/state/.lock" 2>/dev/null; }

write_arm_fixture() {  # <home>
  cat > "$1/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: state/task1.status\n'
exit 0
SH
  chmod +x "$1/bin/fm-watch-arm.sh"
}

# --- scenarios --------------------------------------------------------------

s1_fresh_open_records_newest() {
  local home p1 p2 own
  scenario_begin "fresh open records the newest conversation as the fence owner"
  home=$(new_home s1)
  p1=$(payload "$home" c-1 new)
  p2=$(payload "$home" c-2 new)
  run_agy "$home" '
    printf "%s" "$P1" | "$FM_HOME/bin/fm-sessionstart-agy.sh" > "$FM_HOME/state/out1"
    cp "$FM_HOME/state/.agy-active-conversation" "$FM_HOME/state/fence1"
    printf "%s" "$P2" | "$FM_HOME/bin/fm-sessionstart-agy.sh" > "$FM_HOME/state/out2"
    cp "$FM_HOME/state/.agy-active-conversation" "$FM_HOME/state/fence2"
    cat "$FM_HOME/state/.lock" > "$FM_HOME/state/owner"
  ' P1="$p1" P2="$p2" >/dev/null 2>&1
  local own
  own=$(cat "$home/state/owner" 2>/dev/null)
  digest_ok "$home/state/out1" "the first fresh open delivered the digest"
  digest_ok "$home/state/out2" "the second fresh open delivered the digest"
  check_nonempty "$own" "the startup acquired a lock owner"
  check_eq "$own c-1" "$(cat "$home/state/fence1" 2>/dev/null)" "the first conversation is recorded as the newest"
  check_eq "$own c-2" "$(cat "$home/state/fence2" 2>/dev/null)" "a later conversation replaces it as the newest"
  check_eq "$own c-2" "$(fence "$home")" "the live fence names the newest conversation"
  scenario_end
}

s2_unretired_older_refire() {
  local home p_old p_new own
  scenario_begin "un-retired older conversation cannot reclaim the fence after /clear (R3-1)"
  home=$(new_home s2)
  p_old=$(payload "$home" c-old new)
  p_new=$(payload "$home" c-new new)
  run_agy "$home" '
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-old"
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new"
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-refire"
    cat "$FM_HOME/state/.lock" > "$FM_HOME/state/owner"
  ' P_OLD="$p_old" P_NEW="$p_new" >/dev/null 2>&1
  own=$(cat "$home/state/owner" 2>/dev/null)
  digest_ok "$home/state/out-refire" "the older conversation's re-fire still delivers a digest"
  check_eq "$own c-new" "$(fence "$home")" "the /clear conversation keeps the fence after the older un-retired re-fire"
  scenario_end
}

s3_overlapping_slow_older() {
  local home p_1 p_2 p_3 own
  scenario_begin "slower older open finishing second cannot overwrite a newer /clear fence"
  home=$(new_home s3)
  mv "$home/bin/fm-session-start.sh" "$home/bin/fm-session-start.real.sh"
  cat > "$home/bin/fm-session-start.sh" <<'SH'
#!/usr/bin/env bash
if [ -f "$FM_HOME/state/slow-next" ]; then
  rm -f "$FM_HOME/state/slow-next"
  : > "$FM_HOME/state/slow-started"
  waited=0
  while [ ! -f "$FM_HOME/state/fast-done" ] && [ "$waited" -lt 100 ]; do
    sleep 0.05
    waited=$((waited + 1))
  done
fi
exec "$FM_HOME/bin/fm-session-start.real.sh" "$@"
SH
  chmod +x "$home/bin/fm-session-start.sh"
  p_1=$(payload "$home" c-1 new)
  p_2=$(payload "$home" c-2 new)
  p_3=$(payload "$home" c-3 clear)
  run_agy "$home" '
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_1" | "$h" > "$FM_HOME/state/out-1"
    : > "$FM_HOME/state/slow-next"
    printf "%s" "$P_2" | "$h" > "$FM_HOME/state/out-2" &
    p2=$!
    waited=0
    while [ ! -f "$FM_HOME/state/slow-started" ] && [ "$waited" -lt 100 ]; do
      sleep 0.05
      waited=$((waited + 1))
    done
    printf "%s" "$P_3" | "$h" > "$FM_HOME/state/out-3"
    : > "$FM_HOME/state/fast-done"
    wait "$p2" || true
    cat "$FM_HOME/state/.lock" > "$FM_HOME/state/owner"
  ' P_1="$p_1" P_2="$p_2" P_3="$p_3" >/dev/null 2>&1
  own=$(cat "$home/state/owner" 2>/dev/null)
  [ -e "$home/state/slow-started" ] && { S_CHECKS=$((S_CHECKS+1)); ok "the older open's digest really was slow (race actually overlapped)"; } \
    || { S_CHECKS=$((S_CHECKS+1)); bad "the older open's digest never overlapped the newer open"; }
  digest_ok "$home/state/out-3" "the newer /clear open delivered its digest"
  check_eq "$own c-3" "$(fence "$home")" "the slow older digest finishing later does not overwrite the newer /clear fence"
  scenario_end
}

s4_resumed_cannot_reclaim() {
  local home p_old p_res p_new p_refire own
  scenario_begin "resumed conversation cannot reclaim the fence after /clear"
  home=$(new_home s4)
  p_old=$(payload "$home" c-old new)
  p_res=$(payload "$home" c-res resume)
  p_new=$(payload "$home" c-new new)
  p_refire=$(payload "$home" c-res new)
  run_agy "$home" '
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-old"
    printf "%s" "$P_RES" | "$h" > "$FM_HOME/state/out-resume"
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new"
    printf "%s" "$P_REFIRE" | "$h" > "$FM_HOME/state/out-refire"
    cat "$FM_HOME/state/.lock" > "$FM_HOME/state/owner"
  ' P_OLD="$p_old" P_RES="$p_res" P_NEW="$p_new" P_REFIRE="$p_refire" >/dev/null 2>&1
  own=$(cat "$home/state/owner" 2>/dev/null)
  digest_ok "$home/state/out-refire" "the resumed conversation's later re-fire delivers a digest"
  check_eq "$own c-new" "$(fence "$home")" "the resume stays older than the /clear conversation"
  scenario_end
}

s5_retired_cannot_reclaim() {
  local home p1 p_refire stop own
  scenario_begin "retired conversation cannot reclaim the fence or park on re-fire"
  home=$(new_home s5)
  : > "$home/state/task1.meta"
  write_arm_fixture "$home"
  p1=$(payload "$home" c-1 new)
  p_refire=$(payload "$home" c-9 new)
  stop='{"sessionId":"s-1","conversationId":"c-9","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  run_agy "$home" '
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P1" | "$h" > "$FM_HOME/state/out-new"
    : > "$FM_HOME/state/.agy-retired-conversation.c-9"
    printf "%s" "$P_REFIRE" | "$h" > "$FM_HOME/state/out-refire"
    printf "%s" "$P_STOP" | "$FM_HOME/bin/fm-turnend-guard-agy.sh" > "$FM_HOME/state/out-stop"
    cat "$FM_HOME/state/.lock" > "$FM_HOME/state/owner"
  ' P1="$p1" P_REFIRE="$p_refire" P_STOP="$stop" FM_AGY_PARK_POLL=1 >/dev/null 2>&1
  own=$(cat "$home/state/owner" 2>/dev/null)
  check_eq "$own c-1" "$(fence "$home")" "the retired conversation cannot reclaim the fence"
  check_eq "{}" "$(cat "$home/state/out-stop" 2>/dev/null)" "the retired conversation's Stop neither parks nor drains wakes"
  [ ! -e "$home/state/arm-ran" ] && { S_CHECKS=$((S_CHECKS+1)); ok "the retired conversation never armed the watcher"; } \
    || { S_CHECKS=$((S_CHECKS+1)); bad "the retired conversation armed the watcher"; }
  scenario_end
}

s6_ineligible_never_writes() {
  local home gate crew p_gate p_crew p_owner own before_gate before_crew
  scenario_begin "gate agent and out-of-scope worktree never write the fence"
  home=$(new_home s6)
  git -C "$home" commit -q --allow-empty -m init
  gate=$LAB/s6-gate
  crew=$LAB/s6-crew
  git clone -q "$home" "$gate"
  : > "$gate/AGENTS.md"
  cp -a "$TEMPLATE/bin" "$gate/bin"
  cp -a "$TEMPLATE/.agents" "$gate/.agents"
  git -C "$home" worktree add -q -b fm/agy-exported-home-wt "$crew"
  : > "$crew/AGENTS.md"
  cp -a "$TEMPLATE/bin" "$crew/bin"
  cp -a "$TEMPLATE/.agents" "$crew/.agents"
  p_gate=$(payload "$gate" c-gate new)
  p_crew=$(payload "$crew" c-crew new)
  run_agy "$home" '
    printf "%s\n" "$PPID" > "$FM_HOME/state/owner"
    printf "%s c-primary\n" "$PPID" > "$FM_HOME/state/.agy-active-conversation"
    printf "%s\n" "$PPID" > "$FM_HOME/state/.lock"
    printf "%s" "$P_GATE" | env -u FM_GATE_REFUSE_BYPASS NO_MISTAKES_GATE=1 "$GATE_ROOT/bin/fm-sessionstart-agy.sh" > "$FM_HOME/state/out-gate"
    cp "$FM_HOME/state/.agy-active-conversation" "$FM_HOME/state/fence-after-gate" 2>/dev/null || true
    printf "%s" "$P_CREW" | "$CREW_ROOT/bin/fm-sessionstart-agy.sh" > "$FM_HOME/state/out-crew"
    cp "$FM_HOME/state/.agy-active-conversation" "$FM_HOME/state/fence-after-crew" 2>/dev/null || true
  ' P_GATE="$p_gate" P_CREW="$p_crew" GATE_ROOT="$gate" CREW_ROOT="$crew" >/dev/null 2>&1
  own=$(cat "$home/state/owner" 2>/dev/null)
  check_nonempty "$own" "the ineligible opens resolved a lock owner"
  check_eq "{}" "$(cat "$home/state/out-gate" 2>/dev/null)" "a gate agent's SessionStart stands down"
  check_eq "{}" "$(cat "$home/state/out-crew" 2>/dev/null)" "an out-of-scope worktree's SessionStart stands down"
  check_eq "$own c-primary" "$(cat "$home/state/fence-after-gate" 2>/dev/null)" "the gate agent never claims the home fence"
  check_eq "$own c-primary" "$(cat "$home/state/fence-after-crew" 2>/dev/null)" "the out-of-scope worktree never claims the home fence"
  [ ! -e "$home/state/.agy-conversation-order.$own" ] \
    && { S_CHECKS=$((S_CHECKS+1)); ok "an ineligible open records no arrival order for the home owner"; } \
    || { S_CHECKS=$((S_CHECKS+1)); bad "an ineligible open recorded arrival order"; }
  scenario_end
}

s7_same_id_no_rewrite() {
  local home p1 p_compact own ino1 ino2
  scenario_begin "same-id re-fire keeps the fence in place and leaks no stderr"
  home=$(new_home s7)
  p1=$(payload "$home" c-1 new)
  p_compact=$(payload "$home" c-1 compact)
  run_agy "$home" '
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_1" | "$h" > "$FM_HOME/state/out-1"
    stat -c %i "$FM_HOME/state/.agy-active-conversation" > "$FM_HOME/state/ino-1"
    printf "%s" "$P_COMPACT" | "$h" > "$FM_HOME/state/out-2"
    stat -c %i "$FM_HOME/state/.agy-active-conversation" > "$FM_HOME/state/ino-2"
    owner=$(cat "$FM_HOME/state/.lock")
    rm -f "$FM_HOME/state/.agy-conversation-order.$owner"
    mkdir -p "$FM_HOME/state/.agy-conversation-order.$owner"
    printf "%s" "$P_COMPACT" | "$h" > "$FM_HOME/state/out-3" 2> "$FM_HOME/state/err-3"
    cp "$FM_HOME/state/.agy-active-conversation" "$FM_HOME/state/fence-3"
    printf "%s\n" "$owner" > "$FM_HOME/state/owner"
  ' P_1="$p1" P_COMPACT="$p_compact" >/dev/null 2>&1
  own=$(cat "$home/state/owner" 2>/dev/null)
  ino1=$(cat "$home/state/ino-1" 2>/dev/null)
  ino2=$(cat "$home/state/ino-2" 2>/dev/null)
  check_nonempty "$ino1" "the fence exists after the first open"
  check_eq "$ino1" "$ino2" "a same-id re-fire does not rewrite the fence inode"
  check_eq "" "$(cat "$home/state/err-3" 2>/dev/null)" "an unusable ordering record leaks no stderr from the hook"
  check_eq "$own c-1" "$(cat "$home/state/fence-3" 2>/dev/null)" "the failed same-id open leaves the fence naming its conversation"
  scenario_end
}

s8_cold_start_migration() {
  local home p_old p_new own
  scenario_begin "cold-start migration: first open after the record appears becomes newest"
  home=$(new_home s8)
  p_old=$(payload "$home" c-old new)
  p_new=$(payload "$home" c-new new)
  run_agy "$home" '
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-old"
    rm -f "$FM_HOME/state/.agy-conversation-order."*
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new"
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-refire"
    cat "$FM_HOME/state/.lock" > "$FM_HOME/state/owner"
  ' P_OLD="$p_old" P_NEW="$p_new" >/dev/null 2>&1
  own=$(cat "$home/state/owner" 2>/dev/null)
  digest_ok "$home/state/out-new" "the first open after the record's loss delivered a digest"
  check_eq "$own c-new" "$(fence "$home")" "a /clear open with no ordering history takes the fence from the pre-existing conversation"
  check_eq "$own c-new" "$(fence "$home")" "the pre-existing conversation's later re-fire cannot reclaim it"
  # first-open-wins side of the same documented migration decision
  home=$(new_home s8b)
  p_old=$(payload "$home" c-old new)
  p_new=$(payload "$home" c-new new)
  run_agy "$home" '
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-old"
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new"
    rm -f "$FM_HOME/state/.agy-conversation-order."*
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-old-first"
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new-refire"
    cat "$FM_HOME/state/.lock" > "$FM_HOME/state/owner"
  ' P_OLD="$p_old" P_NEW="$p_new" >/dev/null 2>&1
  own=$(cat "$home/state/owner" 2>/dev/null)
  check_eq "$own c-old" "$(fence "$home")" "the migration treats its first open after the record's loss as newest"
  check_eq "$own c-old" "$(fence "$home")" "the recorded pre-existing conversation cannot reclaim the fence later"
  scenario_end
}

s9_failed_fence_write() {
  local home p_old p_new own
  scenario_begin "a failed fence write leaves the conversation able to take the fence later"
  home=$(new_home s9)
  cat > "$home/bin/fence-write-fails.sh" <<'SH'
#!/usr/bin/env bash
mkdir "$FM_HOME/state/.agy-active-conversation.tmp.$$"
exec "$FM_HOME/bin/fm-sessionstart-agy.sh"
SH
  chmod +x "$home/bin/fence-write-fails.sh"
  p_old=$(payload "$home" c-old new)
  p_new=$(payload "$home" c-new new)
  run_agy "$home" '
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-old"
    printf "%s" "$P_NEW" | "$FM_HOME/bin/fence-write-fails.sh" > "$FM_HOME/state/out-new"
    cp "$FM_HOME/state/.agy-active-conversation" "$FM_HOME/state/fence-after-fail"
    rm -rf "$FM_HOME/state/.agy-active-conversation.tmp."*
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new-refire"
    cat "$FM_HOME/state/.lock" > "$FM_HOME/state/owner"
  ' P_OLD="$p_old" P_NEW="$p_new" >/dev/null 2>&1
  own=$(cat "$home/state/owner" 2>/dev/null)
  check_eq "$own c-old" "$(cat "$home/state/fence-after-fail" 2>/dev/null)" "the injected write failure leaves the previous fence in place"
  digest_ok "$home/state/out-new" "the conversation whose fence write failed still delivered its digest"
  check_eq "$own c-new" "$(fence "$home")" "the conversation whose own fence write failed still takes the fence on its next open"
  scenario_end
}

s10_held_ordering_lock() {
  local home payload_c holder out rc own
  scenario_begin "a held ordering lock falls back without suppressing the digest"
  home=$(new_home s10)
  bash -c '
    FM_HOME=$1
    . "$FM_HOME/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$FM_HOME/state/.agy-conversation.lock" || exit 1
    : > "$FM_HOME/state/lock-held"
    sleep 30
  ' _ "$home" >/dev/null 2>&1 &
  holder=$!
  local waited=0
  while [ ! -e "$home/state/lock-held" ]; do
    sleep 0.05; waited=$((waited + 1))
    [ "$waited" -lt 100 ] || { bad "the ordering lock holder never started"; scenario_end; return; }
  done
  payload_c=$(payload "$home" c-busy new)
  out=$(run_agy "$home" '
    printf "%s" "$P" | "$FM_HOME/bin/fm-sessionstart-agy.sh"
  ' P="$payload_c" 2>/dev/null)
  rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  own=$(owner "$home")
  check_eq "0" "$rc" "the session-start hook still exits 0"
  check_nonempty "$out" "a held ordering lock does not suppress the hook output"
  printf '%s' "$out" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    && { S_CHECKS=$((S_CHECKS+1)); ok "the held ordering lock does not suppress the digest"; } \
    || { S_CHECKS=$((S_CHECKS+1)); bad "the held ordering lock suppressed the digest"; }
  check_eq "$own c-busy" "$(fence "$home")" "the unlocked fallback still writes the fence"
  scenario_end
}

s11_stale_fence_resume() {
  local home p_res p_new p_refire dead own
  scenario_begin "a stale fence keeps the resumed conversation older than the new open"
  home=$(new_home s11)
  sh -c 'exit 0' &
  dead=$!
  wait "$dead" 2>/dev/null || true
  p_res=$(payload "$home" c-res resume)
  p_new=$(payload "$home" c-new new)
  p_refire=$(payload "$home" c-res new)
  run_agy "$home" '
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s\n" "$P_DEAD" > "$FM_HOME/state/.lock"
    printf "%s c-old\n" "$P_DEAD" > "$FM_HOME/state/.agy-active-conversation"
    printf "c-old\n" > "$FM_HOME/state/.agy-conversation-order.$P_DEAD"
    printf "%s" "$P_RES" | "$h" > "$FM_HOME/state/out-resume"
    "$FM_HOME/bin/fm-session-start.sh" >/dev/null 2>&1 || true
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new"
    printf "%s" "$P_REFIRE" | "$h" > "$FM_HOME/state/out-refire"
    cat "$FM_HOME/state/.lock" > "$FM_HOME/state/owner"
  ' P_DEAD="$dead" P_RES="$p_res" P_NEW="$p_new" P_REFIRE="$p_refire" >/dev/null 2>&1
  own=$(cat "$home/state/owner" 2>/dev/null)
  digest_ok "$home/state/out-new" "the /clear open after a stale fence delivered its digest"
  check_eq "$own c-new" "$(fence "$home")" "the /clear open takes the fence from the stale one"
  [ ! -e "$home/state/.agy-conversation-order.$dead" ] \
    && { S_CHECKS=$((S_CHECKS+1)); ok "the stale owner's ordering record is pruned"; } \
    || { S_CHECKS=$((S_CHECKS+1)); bad "the stale owner's ordering record survived"; }
  digest_ok "$home/state/out-refire" "the resumed conversation's re-fire still delivers a digest"
  check_eq "$own c-new" "$(fence "$home")" "the resumed conversation cannot reclaim the fence"
  scenario_end
}

s1_fresh_open_records_newest
s2_unretired_older_refire
s3_overlapping_slow_older
s4_resumed_cannot_reclaim
s5_retired_cannot_reclaim
s6_ineligible_never_writes
s7_same_id_no_rewrite
s8_cold_start_migration
s9_failed_fence_write
s10_held_ordering_lock
s11_stale_fence_resume

printf '\nSUMMARY: %s scenarios passed, %s failed\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
