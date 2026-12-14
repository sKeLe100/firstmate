#!/usr/bin/env bash
# Behavior tests for Antigravity CLI (agy) as a firstmate PRIMARY and SECONDMATE
# harness (.agents/hooks.json, bin/fm-sessionstart-agy.sh,
# bin/fm-turnend-guard-agy.sh, bin/fm-turnend-guard.sh --agy,
# PreToolUse --agy seatbelts, session-lock agy ancestry, and supervision model).
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME expands inside the fake harness child
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-agy-primary)
fm_git_identity fmtest fmtest@example.invalid

FAKEBIN=$(fm_fakebin "$TMP_ROOT")
CC_BIN=$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null || true)
[ -n "$CC_BIN" ] || fail "a C compiler is required to build the fake agy process"
cat > "$TMP_ROOT/fake-agy.c" <<'C'
#include <errno.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

int main(int argc, char **argv) {
  int status;
  pid_t child;
  if (argc != 3 || strcmp(argv[1], "-c") != 0) return 64;
  child = fork();
  if (child < 0) return 70;
  if (child == 0) {
    execl("/bin/bash", "bash", "-c", argv[2], (char *)0);
    _exit(127);
  }
  while (waitpid(child, &status, 0) < 0) {
    if (errno != EINTR) return 71;
  }
  if (WIFEXITED(status)) return WEXITSTATUS(status);
  if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
  return 72;
}
C
"$CC_BIN" -o "$FAKEBIN/agy" "$TMP_ROOT/fake-agy.c" \
  || fail "could not build the fake agy process"
FAKE_AGY="$FAKEBIN/agy"

run_under_agy() {
  env -u CLAUDECODE -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID \
      -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
      -u GEMINI_CLI -u ATLASSIAN_AGENT_TYPE -u ROVODEV_CLI \
      -u PI_CODING_AGENT -u FM_PI_HARNESS -u FM_OMP_HARNESS -u GROK_AGENT \
      "$@" "$FAKE_AGY" -c "$AGY_CHILD_CMD"
}

install_scripts() {
  local dir=$1 f
  mkdir -p "$dir/bin" "$dir/docs" "$dir/.agents"
  for f in fm-sessionstart-agy.sh fm-turnend-guard-agy.sh \
           fm-turnend-guard.sh fm-sessionstart-run.sh fm-sessionstart-nudge.sh \
           fm-arm-pretool-check.sh fm-cd-pretool-check.sh fm-subagent-pretool-check.sh \
           fm-claude-stop-autoarm.sh fm-hook-host-lib.sh \
           fm-primary-scope-lib.sh fm-supervision-lib.sh fm-wake-lib.sh fm-path-lib.sh \
           fm-session-lock-lib.sh fm-omp-process-lib.sh fm-cursor-lib.sh fm-gemini-lib.sh fm-hermes-process-lib.sh fm-operational-input.sh \
           fm-supervision-instructions.sh fm-harness.sh fm-lock.sh \
           fm-gate-refuse-lib.sh fm-afk-contract.sh fm-classify-lib.sh fm-timeout-lib.sh \
           fm-supervision-engine-lib.sh fm-lease-lib.sh; do
    if [ -f "$ROOT/bin/$f" ]; then
      cp "$ROOT/bin/$f" "$dir/bin/$f"
      chmod +x "$dir/bin/$f"
    fi
  done
  cp "$ROOT/bin/fm-arm-command-policy.mjs" "$dir/bin/fm-arm-command-policy.mjs"
  cp "$ROOT/bin/fm-cd-command-policy.mjs" "$dir/bin/fm-cd-command-policy.mjs"
  cp -R "$ROOT/docs/supervision-protocols" "$dir/docs/supervision-protocols"
  if [ -f "$ROOT/.agents/hooks.json" ]; then
    cp "$ROOT/.agents/hooks.json" "$dir/.agents/hooks.json"
  fi
}

make_primary_dir() {
  local dir=$1
  mkdir -p "$dir/state" "$dir/data" "$dir/config"
  git init -q -b main "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  install_scripts "$dir"
  printf '%s\n' "$dir"
}

install_digest_fixture() {
  local dir=$1
  cat > "$dir/bin/fm-session-start.sh" <<'SH'
#!/usr/bin/env bash
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}"
printf '%s\n' "$*" >> "$FM_HOME/state/digest-args"
"$SCRIPT_DIR/fm-lock.sh" || true
"$SCRIPT_DIR/fm-supervision-instructions.sh"
# Mirror the real startup: a full locked startup publishes the completion proof,
# keyed to the lock-owning harness pid.
completion_pid=$(cat "$FM_HOME/state/.lock" 2>/dev/null || true)
[ -z "$completion_pid" ] || printf '%s\n' "$completion_pid" > "$FM_HOME/state/.session-start-complete"
SH
  chmod +x "$dir/bin/fm-session-start.sh"
}

# An arm fixture standing in for bin/fm-watch-arm.sh, speaking its real output
# contract: a "watcher: ..." status line, then the watcher's reason line on an
# actionable close, or a FAILED line and a nonzero exit.
write_arm_fixture() {  # <dir> <kind>
  local dir=$1 kind=$2
  case "$kind" in
    actionable)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: state/task1.status\n'
exit 0
SH
      ;;
    failed)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
exit 1
SH
      ;;
    slow-failed)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
sleep 1.5
printf 'watcher: FAILED - cycle ended without an actionable reason\n'
exit 1
SH
      ;;
    attached-close)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: attached pid=%s (beacon 1s)\n' "$$"
exit 0
SH
      ;;
    slow)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
i=0
while [ ! -e "$FM_HOME/state/arm-release" ] && [ "$i" -lt 600 ]; do
  sleep 0.05
  i=$((i + 1))
done
printf 'signal: state/task1.status\n'
exit 0
SH
      ;;
  esac
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

# A supervision host fixture standing in for bin/fm-supervision-host.sh: it
# records its primary pin and arguments, then closes the way <kind> says.
write_host_fixture() {  # <dir> <kind>
  local dir=$1 kind=$2
  {
    printf '#!/usr/bin/env bash\n'
    printf 'printf "%%s\\t%%s\\n" "${FM_SUPERVISION_HOST_PRIMARY:-}" "$*" >> "$FM_HOME/state/host-ran"\n'
    case "$kind" in
      handback)
        printf 'printf "watcher: started pid=%%s (beacon fresh)\\n" "$$"\n'
        printf 'printf "stale: fixture-win needs a look\\n"\n'
        printf 'printf "supervision-host: the away session could not take this wake: fixture; this wake is yours\\n"\n'
        ;;
      stood-down)
        printf 'printf "supervision-host stood down: this session no longer owns supervision\\n"\n'
        ;;
    esac
    printf 'exit 0\n'
  } > "$dir/bin/fm-supervision-host.sh"
  chmod +x "$dir/bin/fm-supervision-host.sh"
}

make_healthy_watcher() {
  local dir=$1 pid=${2:-$$} identity
  mkdir -p "$dir/state/.watch.lock"
  [ -f "$dir/bin/fm-watch.sh" ] || {
    printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/bin/fm-watch.sh"
    chmod +x "$dir/bin/fm-watch.sh"
  }
  identity=$(fm_test_pid_identity "$pid")
  printf '%s\n' "$pid" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$dir/bin/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$dir/state/.watch.lock/pid-identity"
  : > "$dir/state/.last-watcher-beat"
}

# Write a minimal agy transcript.jsonl fixture for the Stop-hook payload's
# transcriptPath. The shape is recorded live in docs/verification/agy.md:
# explicit user prompts are USER_INPUT/USER_EXPLICIT with a <USER_REQUEST>
# wrapper and an ISO 8601 UTC created_at, and model tool calls hang off a
# PLANNER_RESPONSE record's tool_calls array.
write_agy_transcript() {  # <path> <kind>
  local path=$1 kind=$2 now
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  mkdir -p "$(dirname "$path")"
  case "$kind" in
    plan-no-ask)
      cat > "$path" <<JSONL
{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"$now","content":"<USER_REQUEST>\nsession start: PLAN the session cleanly.\n</USER_REQUEST>"}
{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Captain, here is the recap.","tool_calls":[]}
JSONL
      ;;
    plan-asked)
      cat > "$path" <<JSONL
{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"$now","content":"<USER_REQUEST>\nsession start: PLAN the session cleanly.\n</USER_REQUEST>"}
{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"","tool_calls":[{"name":"ask_question","args":{"questions":"[]"}}]}
{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"recap","tool_calls":[]}
JSONL
      ;;
    normal-after-plan)
      cat > "$path" <<JSONL
{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"$now","content":"<USER_REQUEST>\nsession start: PLAN the session cleanly.\n</USER_REQUEST>"}
{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"","tool_calls":[{"name":"ask_question","args":{}}]}
{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"$now","content":"<USER_REQUEST>\nfocus on the PR queue\n</USER_REQUEST>"}
{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"done","tool_calls":[]}
JSONL
      ;;
    plan-no-ask-again)
      cat > "$path" <<JSONL
{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"$now","content":"<USER_REQUEST>\nsession start: PLAN the session cleanly.\n</USER_REQUEST>"}
{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Captain, here is the recap.","tool_calls":[]}
{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"$now","content":"<USER_REQUEST>\nsession start: PLAN the resumed session.\n</USER_REQUEST>"}
{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Captain, here is the resume recap.","tool_calls":[]}
JSONL
      ;;
    plan-mention)
      cat > "$path" <<JSONL
{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"$now","content":"<USER_REQUEST>\nwhy didn't session start: PLAN open the card yesterday?\n</USER_REQUEST>"}
{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"It did not run the card.","tool_calls":[]}
JSONL
      ;;
  esac
}

agy_stop_payload() {  # <transcript> [executionNum]
  printf '{"sessionId":"s-1","conversationId":"c-1","executionNum":%s,"terminationReason":"NO_TOOL_CALL","transcriptPath":"%s"}' \
    "${2:-1}" "$1"
}

# Write a startup-phase transcript whose PLAN prompt carries created_at (for
# the startup window) and whose turn ends after <interims> interim model
# messages. A non-empty fourth arg marks the last model message as the recap.
write_agy_startup_transcript() {  # <path> <created-at> <interims> [recap]
  local path=$1 ts=$2 interims=$3 recap=${4:-} i content
  mkdir -p "$(dirname "$path")"
  printf '{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"%s","content":"<USER_REQUEST>\\nsession start: PLAN the session cleanly.\\n</USER_REQUEST>"}\n' "$ts" > "$path"
  i=1
  while [ "$i" -le "$interims" ]; do
    content="Captain, waiting for the session-start digest and resource snapshot to finish."
    if [ -n "$recap" ] && [ "$i" -eq "$interims" ]; then
      content="Captain, here is the session-start recap and the proposed plan."
    fi
    printf '{"step_index":%s,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"%s","tool_calls":[]}\n' "$i" "$content" >> "$path"
    i=$((i + 1))
  done
}

# --- 1. .agents/hooks.json registration & CWD contract -----------------------

test_agents_hooks_json_registration_and_cwd_contract() {
  local reg dir cmd out status
  reg="$ROOT/.agents/hooks.json"
  [ -f "$reg" ] || fail "firstmate must ship a tracked .agents/hooks.json"
  # agy 1.4.9 reads every top-level key as a named hook spec and silently drops
  # the whole file on any other shape: SessionStart and Stop are flat handler
  # lists, PreToolUse is grouped under matcher/hooks.
  jq -e '
    type == "object" and length > 0
    and all(.[]; type == "object")
    and ([.[] | .SessionStart // empty | .[] | (.command | type) == "string"] | length > 0 and all)
    and ([.[] | .Stop // empty | .[] | (.command | type) == "string"] | length > 0 and all)
    and ([.[] | .PreToolUse // empty | .[] | (.matcher | type) == "string" and ([.hooks[].command | type == "string"] | length > 0 and all)] | length > 0 and all)
  ' "$reg" >/dev/null 2>&1 \
    || fail ".agents/hooks.json must be agy named hook specs with flat SessionStart/Stop and grouped PreToolUse handlers"
  jq -e '[.[] | .Stop // empty | .[].timeout] | length > 0 and all(. == 28800)' "$reg" >/dev/null 2>&1 \
    || fail ".agents/hooks.json Stop must allow the park the 28800s hook budget Cursor and Claude use"
  # fm-session-start.sh bounds itself at 120s by default, so the hook timeout
  # must outlast that bound or agy kills the wrapper before the digest can
  # report a truncation - the 30s value did exactly that on 2026-11-26.
  jq -e '[.[] | .SessionStart // empty | .[].timeout] | length > 0 and all(. > 120)' "$reg" >/dev/null 2>&1 \
    || fail ".agents/hooks.json SessionStart must outlast the digest's 120s runtime bound"

  dir=$(make_primary_dir "$TMP_ROOT/hooks-cwd")
  install_digest_fixture "$dir"

  cmd=$(jq -r '[.[] | .SessionStart // empty | .[].command][0] // empty' "$reg")
  [ -n "$cmd" ] || fail "SessionStart hook command missing from .agents/hooks.json"

  AGY_CHILD_CMD='cd "$FM_HOME/.agents" && eval "$HOOK_CMD"'
  out=$(printf '{"sessionId":"s-1","conversationId":"c-1","workspacePaths":["%s"],"source":"new"}' "$dir" \
    | run_under_agy FM_HOME="$dir" HOOK_CMD="$cmd" 2>/dev/null)
  status=$?
  expect_code 0 "$status" "SessionStart hook command must succeed from .agents/ CWD"
  printf '%s' "$out" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "SessionStart hook command from .agents/ CWD did not emit injectSteps JSON: $out"

  rm -f "$dir/state/.lock"
  AGY_CHILD_CMD='cd "$FM_HOME" && eval "$HOOK_CMD"'
  out=$(printf '{"sessionId":"s-1","conversationId":"c-1","workspacePaths":["%s"],"source":"new"}' "$dir" \
    | run_under_agy FM_HOME="$dir" HOOK_CMD="$cmd" 2>/dev/null)
  status=$?
  expect_code 0 "$status" "SessionStart hook command must succeed from repo root CWD"
  printf '%s' "$out" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "SessionStart hook command from repo root CWD did not emit injectSteps JSON: $out"

  pass ".agents/hooks.json: valid JSON and hook commands resolve from both .agents/ and repo root"
}

# --- 2. bin/fm-sessionstart-agy.sh -------------------------------------------

test_sessionstart_agy_primary_secondmate_and_worktree_scope() {
  local dir out msg base sm wt
  dir=$(make_primary_dir "$TMP_ROOT/session-primary")
  install_digest_fixture "$dir"
  [ -x "$dir/bin/fm-sessionstart-agy.sh" ] || fail "bin/fm-sessionstart-agy.sh is missing or not executable"

  AGY_CHILD_CMD='"$FM_HOME/bin/fm-sessionstart-agy.sh"'
  out=$(printf '{"sessionId":"s-1","conversationId":"c-1","workspacePaths":["%s"],"source":"new"}' "$dir" \
    | run_under_agy FM_HOME="$dir" 2>/dev/null)
  [ -f "$dir/state/.lock" ] || fail "fm-sessionstart-agy.sh must acquire state/.lock in primary checkout"
  msg=$(printf '%s' "$out" | jq -r '.injectSteps[0].systemMessage.systemMessage // empty' 2>/dev/null)
  assert_contains "$msg" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: agy" \
    "primary SessionStart must inject agy supervision instructions"

  base=$(make_primary_dir "$TMP_ROOT/session-base")
  sm="$TMP_ROOT/session-sm"
  fm_git_worktree "$base" "$sm" fm/agy-sm-home
  mkdir -p "$sm/state" "$sm/data" "$sm/config"
  : > "$sm/AGENTS.md"
  printf 'sm-agy\n' > "$sm/.fm-secondmate-home"
  install_scripts "$sm"
  install_digest_fixture "$sm"

  AGY_CHILD_CMD='"$FM_HOME/bin/fm-sessionstart-agy.sh"'
  out=$(printf '{"sessionId":"s-2","conversationId":"c-2","workspacePaths":["%s"],"source":"new"}' "$sm" \
    | run_under_agy FM_HOME="$sm" FM_ROOT_OVERRIDE="$sm" 2>/dev/null)
  [ -f "$sm/state/.lock" ] || fail "fm-sessionstart-agy.sh must acquire state/.lock in seeded secondmate worktree"
  msg=$(printf '%s' "$out" | jq -r '.injectSteps[0].systemMessage.systemMessage // empty' 2>/dev/null)
  assert_contains "$msg" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: agy" \
    "secondmate SessionStart must inject agy supervision instructions"

  wt="$TMP_ROOT/session-crew-wt"
  git -C "$base" worktree add --quiet -b fm/agy-crew-wt "$wt"
  mkdir -p "$wt/state"
  : > "$wt/AGENTS.md"
  install_scripts "$wt"
  install_digest_fixture "$wt"

  AGY_CHILD_CMD='"$FM_HOME/bin/fm-sessionstart-agy.sh"'
  out=$(printf '{"sessionId":"s-3","conversationId":"c-3","workspacePaths":["%s"],"source":"new"}' "$wt" \
    | run_under_agy FM_HOME="$wt" FM_ROOT_OVERRIDE="$wt" 2>/dev/null)
  assert_equals "{}" "$out" "crewmate worktree without .fm-secondmate-home must emit {}"
  [ ! -e "$wt/state/.lock" ] || fail "crewmate worktree must not create state/.lock"

  pass "fm-sessionstart-agy: runs in primary and seeded secondmate homes, stands down with {} in crewmate worktree"
}

test_sessionstart_agy_ineligible_open_never_claims_fence() {
  local dir gate_wt crew_wt owner out_gate out_crew fence after_gate after_crew p_gate p_crew
  dir=$(make_primary_dir "$TMP_ROOT/session-ineligible-fence")
  install_digest_fixture "$dir"
  gate_wt="$TMP_ROOT/session-gate-agent-wt"
  crew_wt="$TMP_ROOT/session-exported-home-wt"
  # Two sessions a primary agy can parent while state/.lock names that agy: a
  # no-mistakes gate agent whose own home is an otherwise eligible plain
  # checkout, and a task worktree whose exported FM_HOME is the primary home.
  # Both open this repo's SessionStart hook, both own the lock by ancestry, and
  # both stand down with no digest, so neither may claim the primary's fence
  # before or after that stand-down. The gate home is a plain checkout outside
  # the gate worktree layout so the gate marker, not the primary-scope check, is
  # the refusal that keeps it off the fence.
  git clone --quiet "$dir" "$gate_wt"
  git -C "$dir" worktree add --quiet -b fm/agy-exported-home-wt "$crew_wt"
  : > "$gate_wt/AGENTS.md"
  : > "$crew_wt/AGENTS.md"
  install_scripts "$gate_wt"
  install_scripts "$crew_wt"

  p_gate=$(printf '{"sessionId":"s-1","conversationId":"c-gate","workspacePaths":["%s"],"source":"new"}' "$gate_wt")
  p_crew=$(printf '{"sessionId":"s-1","conversationId":"c-crew","workspacePaths":["%s"],"source":"new"}' "$crew_wt")
  AGY_CHILD_CMD='
    printf "%s\n" "$PPID" > "$FM_HOME/state/owner"
    printf "%s c-primary\n" "$PPID" > "$FM_HOME/state/.agy-active-conversation"
    printf "%s\n" "$PPID" > "$FM_HOME/state/.lock"
    printf "%s" "$P_GATE" | env -u FM_GATE_REFUSE_BYPASS NO_MISTAKES_GATE=1 "$GATE_ROOT/bin/fm-sessionstart-agy.sh" > "$FM_HOME/state/out-gate"
    cp "$FM_HOME/state/.agy-active-conversation" "$FM_HOME/state/fence-after-gate" 2>/dev/null || true
    printf "%s" "$P_CREW" | "$CREW_ROOT/bin/fm-sessionstart-agy.sh" > "$FM_HOME/state/out-crew"
    cp "$FM_HOME/state/.agy-active-conversation" "$FM_HOME/state/fence-after-crew" 2>/dev/null || true
  '
  printf '' | run_under_agy FM_HOME="$dir" GATE_ROOT="$gate_wt" CREW_ROOT="$crew_wt" \
    P_GATE="$p_gate" P_CREW="$p_crew" 2>/dev/null

  owner=$(cat "$dir/state/owner" 2>/dev/null)
  [ -n "$owner" ] || fail "the ineligible opens never recorded their lock owner"
  fence="$owner c-primary"
  out_gate=$(cat "$dir/state/out-gate" 2>/dev/null)
  assert_equals "{}" "$out_gate" "a gate agent's SessionStart must stand down"
  out_crew=$(cat "$dir/state/out-crew" 2>/dev/null)
  assert_equals "{}" "$out_crew" "a worktree outside primary scope must stand down"
  after_gate=$(cat "$dir/state/fence-after-gate" 2>/dev/null)
  assert_equals "$fence" "$after_gate" "a gate agent's open must never claim the home fence"
  after_crew=$(cat "$dir/state/fence-after-crew" 2>/dev/null)
  assert_equals "$fence" "$after_crew" "an out-of-scope worktree's open must never claim the home fence"
  [ ! -e "$dir/state/.agy-conversation-order.$owner" ] \
    || fail "an open that stands down must never record arrival order for the home lock owner: $(cat "$dir/state/.agy-conversation-order.$owner" 2>/dev/null)"
  pass "fm-sessionstart-agy: a gate agent and an out-of-scope worktree stay off the fence their open stands down for"
}

test_sessionstart_agy_dedupes_a_mid_conversation_refire() {
  local dir p1 p2 p3
  dir=$(make_primary_dir "$TMP_ROOT/session-dedupe")
  install_digest_fixture "$dir"
  p1=$(printf '{"sessionId":"s-1","conversationId":"c-1","workspacePaths":["%s"],"source":"new"}' "$dir")
  p2=$p1
  p3=$(printf '{"sessionId":"s-1","conversationId":"c-2","workspacePaths":["%s"],"source":"new"}' "$dir")

  # All three opens must share ONE live agy process: a mid-conversation re-fire
  # keeps the harness pid, and the dedupe proof is keyed to it.
  AGY_CHILD_CMD='
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P1" | "$h" > "$FM_HOME/state/out1"
    cp "$FM_HOME/state/.session-start-conversation" "$FM_HOME/state/conv1" 2>/dev/null || true
    printf "%s" "$P2" | "$h" > "$FM_HOME/state/out2"
    printf "%s" "$P3" | "$h" > "$FM_HOME/state/out3"
    cp "$FM_HOME/state/.session-start-conversation" "$FM_HOME/state/conv3" 2>/dev/null || true
  '
  printf '' | run_under_agy FM_HOME="$dir" P1="$p1" P2="$p2" P3="$p3" 2>/dev/null

  jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' "$dir/state/out1" >/dev/null 2>&1 \
    || fail "the first conversation startup did not inject a digest: $(cat "$dir/state/out1")"
  [ "$(cat "$dir/state/conv1")" = c-1 ] \
    || fail "the completed startup did not record its conversation id"
  [ "$(wc -l < "$dir/state/digest-args")" -eq 2 ] \
    || fail "the digest ran an unexpected number of times: $(cat "$dir/state/digest-args")"

  assert_equals "{}" "$(cat "$dir/state/out2")" \
    "a repeated SessionStart for the same conversation must inject nothing"
  [ "$(wc -l < "$dir/state/digest-args")" -eq 2 ] \
    || fail "the deduplicated re-fire still ran fm-session-start.sh"

  jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' "$dir/state/out3" >/dev/null 2>&1 \
    || fail "a new conversation under the same live agy did not inject a digest: $(cat "$dir/state/out3")"
  assert_not_contains "$(tail -1 "$dir/state/digest-args")" "--reemit" \
    "a new conversation under the same live agy must get the full digest"
  [ "$(cat "$dir/state/conv3")" = c-2 ] \
    || fail "the new conversation's startup did not record its id"
  pass "fm-sessionstart-agy: a mid-conversation re-fire for the same conversation is silent, a new one gets the full digest"
}

test_sessionstart_agy_records_active_conversation() {
  local dir payload owner
  dir=$(make_primary_dir "$TMP_ROOT/session-active-conv")
  install_digest_fixture "$dir"

  AGY_CHILD_CMD='"$FM_HOME/bin/fm-sessionstart-agy.sh"'
  payload=$(printf '{"sessionId":"s-1","conversationId":"c-9","workspacePaths":["%s"],"source":"new"}' "$dir")
  printf '%s' "$payload" | run_under_agy FM_HOME="$dir" >/dev/null 2>&1
  owner=$(cat "$dir/state/.lock" 2>/dev/null)
  [ -n "$owner" ] || fail "the session start did not record a lock owner"
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$owner c-9" ] \
    || fail "a lock-owning session start must record its conversation beside the lock owner pid: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"

  payload=$(printf '{"sessionId":"s-1","conversationId":"c-10","workspacePaths":["%s"],"source":"new"}' "$dir")
  printf '%s' "$payload" | run_under_agy FM_HOME="$dir" >/dev/null 2>&1
  owner=$(cat "$dir/state/.lock" 2>/dev/null)
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$owner c-10" ] \
    || fail "a later session start must replace the active conversation with the newest id"

  pass "fm-sessionstart-agy: a fresh lock-owning session start records state/.agy-active-conversation"
}

test_sessionstart_agy_fence_refusals() {
  local dir payload out resume_payload foreign
  dir=$(make_primary_dir "$TMP_ROOT/session-fence-refuse")
  install_digest_fixture "$dir"

  AGY_CHILD_CMD='"$FM_HOME/bin/fm-sessionstart-agy.sh"'
  payload=$(printf '{"sessionId":"s-1","conversationId":"a/b","workspacePaths":["%s"],"source":"new"}' "$dir")
  out=$(printf '%s' "$payload" | run_under_agy FM_HOME="$dir" 2>/dev/null)
  printf '%s' "$out" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the malformed-id startup delivered no digest, so its refusal proves nothing: $out"
  [ ! -e "$dir/state/.agy-active-conversation" ] \
    || fail "a malformed conversation id must never write the fence"

  dir=$(make_primary_dir "$TMP_ROOT/session-fence-resume")
  install_digest_fixture "$dir"
  # The nudge is the transport boundary that normally stays silent for an open
  # whose lock is already in its ancestry; emit its text unconditionally so the
  # resumed open delivers a digest and only the fresh-open rule can refuse it.
  cat > "$dir/bin/fm-sessionstart-nudge.sh" <<'SH'
#!/usr/bin/env bash
printf 'Run `bin/fm-session-start.sh` now.\n'
SH
  chmod +x "$dir/bin/fm-sessionstart-nudge.sh"
  AGY_CHILD_CMD='
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new"
    printf "%s" "$P_RESUME" | "$h" > "$FM_HOME/state/out-resume"
  '
  payload=$(printf '{"sessionId":"s-1","conversationId":"c-1","workspacePaths":["%s"],"source":"new"}' "$dir")
  resume_payload=$(printf '{"sessionId":"s-1","conversationId":"c-9","workspacePaths":["%s"],"source":"resume"}' "$dir")
  printf '' | run_under_agy FM_HOME="$dir" P_NEW="$payload" P_RESUME="$resume_payload" 2>/dev/null
  out=$(cat "$dir/state/out-resume" 2>/dev/null)
  printf '%s' "$out" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the resumed open delivered no digest, so its refusal proves nothing: $out"
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$(cat "$dir/state/.lock") c-1" ] \
    || fail "a resumed open must never claim the fence for its conversation: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"

  dir=$(make_primary_dir "$TMP_ROOT/session-fence-foreign")
  install_digest_fixture "$dir"
  AGY_CHILD_CMD='"$FM_HOME/bin/fm-sessionstart-agy.sh"'
  "$FAKE_AGY" -c 'sleep 30' &
  foreign=$!
  printf '%s\n' "$foreign" > "$dir/state/.lock"
  payload=$(printf '{"sessionId":"s-1","conversationId":"c-7","workspacePaths":["%s"],"source":"new"}' "$dir")
  out=$(printf '%s' "$payload" | run_under_agy FM_HOME="$dir" 2>/dev/null)
  printf '%s' "$out" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the foreign-lock startup delivered no digest, so its refusal proves nothing: $out"
  [ ! -e "$dir/state/.agy-active-conversation" ] \
    || fail "a session that does not own state/.lock must never write the fence"
  assert_equals "$foreign" "$(cat "$dir/state/.lock")" \
    "the non-owned run must leave the foreign lock owner in place"
  kill "$foreign" 2>/dev/null || true
  wait "$foreign" 2>/dev/null || true

  pass "fm-sessionstart-agy: a malformed id, a resumed open, and a foreign lock owner never write the active-conversation fence"
}

test_sessionstart_agy_retired_conversation_cannot_reclaim_fence() {
  local dir payload refire stop out_refire out_stop
  dir=$(make_primary_dir "$TMP_ROOT/session-retired-refire")
  install_digest_fixture "$dir"
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable

  payload=$(printf '{"sessionId":"s-1","conversationId":"c-1","workspacePaths":["%s"],"source":"new"}' "$dir")
  refire=$(printf '{"sessionId":"s-1","conversationId":"c-9","workspacePaths":["%s"],"source":"new"}' "$dir")
  stop='{"sessionId":"s-1","conversationId":"c-9","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  # The retirement notice is a continue turn, so agy re-fires SessionStart for
  # the retired conversation c-9 under the same lock-owning agy process.
  AGY_CHILD_CMD='
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new"
    : > "$FM_HOME/state/.agy-retired-conversation.c-9"
    printf "%s" "$P_REFIRE" | "$h" > "$FM_HOME/state/out-refire"
    printf "%s" "$P_STOP" | "$FM_HOME/bin/fm-turnend-guard-agy.sh" > "$FM_HOME/state/out-stop"
  '
  printf '' | run_under_agy FM_HOME="$dir" FM_AGY_PARK_POLL=1 \
    P_NEW="$payload" P_REFIRE="$refire" P_STOP="$stop" 2>/dev/null

  out_refire=$(cat "$dir/state/out-refire" 2>/dev/null)
  printf '%s' "$out_refire" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the mid-conversation re-fire delivered no digest, so its refusal proves nothing: $out_refire"
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$(cat "$dir/state/.lock") c-1" ] \
    || fail "a retired conversation must never be recorded as active again: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"
  out_stop=$(cat "$dir/state/out-stop" 2>/dev/null)
  assert_equals "{}" "$out_stop" \
    "a retired conversation must not park or drain wakes after its SessionStart re-fire"
  [ ! -e "$dir/state/arm-ran" ] || fail "a retired conversation must never park on the watcher"
  pass "fm-sessionstart-agy: a retired conversation cannot reclaim the fence through its SessionStart re-fire, so it never parks"
}

test_sessionstart_agy_unretired_older_conversation_cannot_reclaim_fence() {
  local dir p_old p_new out_refire
  dir=$(make_primary_dir "$TMP_ROOT/session-unretired-refire")
  install_digest_fixture "$dir"

  p_old=$(printf '{"sessionId":"s-1","conversationId":"c-old","workspacePaths":["%s"],"source":"new"}' "$dir")
  p_new=$(printf '{"sessionId":"s-1","conversationId":"c-new","workspacePaths":["%s"],"source":"new"}' "$dir")
  # c-old starts first, then /clear starts c-new under the same lock-owning agy
  # process. Before c-old hits Stop (so .agy-retired-conversation.c-old does not
  # exist yet), c-old re-fires SessionStart and must not reclaim the fence.
  AGY_CHILD_CMD='
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-old"
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new"
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-refire"
  '
  printf '' | run_under_agy FM_HOME="$dir" \
    P_OLD="$p_old" P_NEW="$p_new" 2>/dev/null

  out_refire=$(cat "$dir/state/out-refire" 2>/dev/null)
  printf '%s' "$out_refire" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the un-retired older conversation re-fire delivered no digest, so its refusal proves nothing: $out_refire"
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$(cat "$dir/state/.lock") c-new" ] \
    || fail "an older un-retired conversation must never reclaim the fence after /clear: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"
  pass "fm-sessionstart-agy: an older un-retired conversation cannot reclaim the fence after /clear"
}

test_sessionstart_agy_failed_fence_write_keeps_newest_takeable() {
  local dir p_old p_new out_new fence_after_fail
  dir=$(make_primary_dir "$TMP_ROOT/session-fence-write-fail")
  install_digest_fixture "$dir"
  cat > "$dir/bin/fence-write-fails.sh" <<'SH'
#!/usr/bin/env bash
# Stand in for a state directory that cannot take the fence's temp file: the
# writer's own temp path is already an unusable directory.
mkdir "$FM_HOME/state/.agy-active-conversation.tmp.$$"
exec "$FM_HOME/bin/fm-sessionstart-agy.sh"
SH
  chmod +x "$dir/bin/fence-write-fails.sh"

  p_old=$(printf '{"sessionId":"s-1","conversationId":"c-old","workspacePaths":["%s"],"source":"new"}' "$dir")
  p_new=$(printf '{"sessionId":"s-1","conversationId":"c-new","workspacePaths":["%s"],"source":"new"}' "$dir")
  # c-old owns the fence, then /clear opens c-new while that fence write cannot
  # take effect, so the fence keeps naming c-old. The failed write must not
  # record c-new as seen: c-old's next re-fire keeps the fence and c-new's own
  # later open must still be able to claim it.
  AGY_CHILD_CMD='
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-old"
    printf "%s" "$P_NEW" | "$FM_HOME/bin/fence-write-fails.sh" > "$FM_HOME/state/out-new"
    cp "$FM_HOME/state/.agy-active-conversation" "$FM_HOME/state/fence-after-fail"
    rm -rf "$FM_HOME/state/.agy-active-conversation.tmp."*
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-old-refire"
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new-refire"
  '
  printf '' | run_under_agy FM_HOME="$dir" \
    P_OLD="$p_old" P_NEW="$p_new" 2>/dev/null

  out_new=$(cat "$dir/state/out-new" 2>/dev/null)
  printf '%s' "$out_new" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the failed-write open delivered no digest, so its recording proves nothing: $out_new"
  fence_after_fail=$(cat "$dir/state/fence-after-fail" 2>/dev/null)
  assert_equals "$(cat "$dir/state/.lock") c-old" "$fence_after_fail" \
    "the injected fence write failure must leave the previous fence in place"
  out_new=$(cat "$dir/state/out-new-refire" 2>/dev/null)
  printf '%s' "$out_new" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the refused-then-retried conversation delivered no digest, so its fence write proves nothing: $out_new"
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$(cat "$dir/state/.lock") c-new" ] \
    || fail "a conversation whose own fence write failed must still take the fence on its next open: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"
  pass "fm-sessionstart-agy: a failed fence write leaves that conversation able to take the fence later"
}

test_sessionstart_agy_cold_start_clear_takes_fence() {
  local dir p_old p_new out_new out_refire
  dir=$(make_primary_dir "$TMP_ROOT/session-coldstart-clear")
  install_digest_fixture "$dir"

  p_old=$(printf '{"sessionId":"s-1","conversationId":"c-old","workspacePaths":["%s"],"source":"new"}' "$dir")
  p_new=$(printf '{"sessionId":"s-1","conversationId":"c-new","workspacePaths":["%s"],"source":"new"}' "$dir")
  # c-old is the pre-existing fence written before the ordering record existed,
  # as on an existing home after an upgrade. The record is lost after c-old,
  # then /clear opens c-new with no order history; c-new is the first unseen
  # open, so it must take the fence, and c-old's later re-fire must not.
  AGY_CHILD_CMD='
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-old"
    rm -f "$FM_HOME/state/.agy-conversation-order."* "$FM_HOME/state/.agy-conversation-arrival."*
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new"
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-refire"
  '
  printf '' | run_under_agy FM_HOME="$dir" \
    P_OLD="$p_old" P_NEW="$p_new" 2>/dev/null

  out_new=$(cat "$dir/state/out-new" 2>/dev/null)
  printf '%s' "$out_new" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the cold-start /clear open delivered no digest, so its fence write proves nothing: $out_new"
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$(cat "$dir/state/.lock") c-new" ] \
    || fail "a /clear open with no ordering history must take the fence from the pre-existing conversation: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"

  out_refire=$(cat "$dir/state/out-refire" 2>/dev/null)
  printf '%s' "$out_refire" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the cold-start older conversation re-fire delivered no digest, so its refusal proves nothing: $out_refire"
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$(cat "$dir/state/.lock") c-new" ] \
    || fail "an older conversation already recorded before the fence moved must not reclaim it: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"
  pass "fm-sessionstart-agy: a cold-start /clear takes the fence and an older re-fire cannot reclaim it"
}

test_sessionstart_agy_cold_start_first_open_wins() {
  local dir p_old p_new out_old out_new
  dir=$(make_primary_dir "$TMP_ROOT/session-coldstart-first")
  install_digest_fixture "$dir"

  p_old=$(printf '{"sessionId":"s-1","conversationId":"c-old","workspacePaths":["%s"],"source":"new"}' "$dir")
  p_new=$(printf '{"sessionId":"s-1","conversationId":"c-new","workspacePaths":["%s"],"source":"new"}' "$dir")
  # The migration cannot order a pre-existing fence against an unseen open, so
  # it makes the first open after the record appears newest. Pin both sides of
  # that decision: an older re-fire first takes the fence and the recorded
  # pre-existing fence conversation cannot reclaim it afterwards.
  AGY_CHILD_CMD='
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-old"
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new"
    rm -f "$FM_HOME/state/.agy-conversation-order."* "$FM_HOME/state/.agy-conversation-arrival."*
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-old-first"
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new-refire"
  '
  printf '' | run_under_agy FM_HOME="$dir" \
    P_OLD="$p_old" P_NEW="$p_new" 2>/dev/null

  out_old=$(cat "$dir/state/out-old-first" 2>/dev/null)
  printf '%s' "$out_old" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the cold-start first open delivered no digest, so its fence write proves nothing: $out_old"
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$(cat "$dir/state/.lock") c-old" ] \
    || fail "the cold-start migration must treat its first open as newest: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"

  out_new=$(cat "$dir/state/out-new-refire" 2>/dev/null)
  printf '%s' "$out_new" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the recorded cold-start fence conversation re-fire delivered no digest, so its refusal proves nothing: $out_new"
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$(cat "$dir/state/.lock") c-old" ] \
    || fail "a conversation recorded as the cold-start seed must not reclaim the fence later: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"
  pass "fm-sessionstart-agy: the cold-start migration treats its first open as newest"
}

test_sessionstart_agy_resumed_conversation_never_reclaims_fence() {
  local dir p_old p_resume p_new p_refire out_refire
  dir=$(make_primary_dir "$TMP_ROOT/session-resumed-order")
  install_digest_fixture "$dir"

  p_old=$(printf '{"sessionId":"s-1","conversationId":"c-old","workspacePaths":["%s"],"source":"new"}' "$dir")
  p_resume=$(printf '{"sessionId":"s-1","conversationId":"c-res","workspacePaths":["%s"],"source":"resume"}' "$dir")
  p_new=$(printf '{"sessionId":"s-1","conversationId":"c-new","workspacePaths":["%s"],"source":"new"}' "$dir")
  p_refire=$(printf '{"sessionId":"s-1","conversationId":"c-res","workspacePaths":["%s"],"source":"new"}' "$dir")
  # A resumed conversation is seen while c-old owns the fence, then /clear opens
  # c-new. The resumed id is older, so its later re-fire must not take the fence
  # even though the resume open itself was silent.
  AGY_CHILD_CMD='
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_OLD" | "$h" > "$FM_HOME/state/out-old"
    printf "%s" "$P_RESUME" | "$h" > "$FM_HOME/state/out-resume"
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new"
    printf "%s" "$P_REFIRE" | "$h" > "$FM_HOME/state/out-refire"
  '
  printf '' | run_under_agy FM_HOME="$dir" \
    P_OLD="$p_old" P_RESUME="$p_resume" P_NEW="$p_new" P_REFIRE="$p_refire" 2>/dev/null

  out_refire=$(cat "$dir/state/out-refire" 2>/dev/null)
  printf '%s' "$out_refire" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the resumed conversation re-fire delivered no digest, so its refusal proves nothing: $out_refire"
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$(cat "$dir/state/.lock") c-new" ] \
    || fail "a resumed conversation must never reclaim the fence after /clear: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"
  pass "fm-sessionstart-agy: a resumed conversation cannot reclaim the fence after /clear"
}

test_sessionstart_agy_stale_fence_keeps_resumed_order() {
  local dir p_resume p_new p_refire dead out_new out_refire
  dir=$(make_primary_dir "$TMP_ROOT/session-stale-resume")
  install_digest_fixture "$dir"
  sh -c 'exit 0' &
  dead=$!
  wait "$dead" 2>/dev/null || true

  p_resume=$(printf '{"sessionId":"s-1","conversationId":"c-res","workspacePaths":["%s"],"source":"resume"}' "$dir")
  p_new=$(printf '{"sessionId":"s-1","conversationId":"c-new","workspacePaths":["%s"],"source":"new"}' "$dir")
  p_refire=$(printf '{"sessionId":"s-1","conversationId":"c-res","workspacePaths":["%s"],"source":"new"}' "$dir")
  # A fresh agy process starts with a stale state/.lock and stale fence from an
  # exited pid. On source=resume, fm-sessionstart-run.sh nudges without taking
  # state/.lock, so fm-sessionstart-agy.sh must record c-res under this
  # process's future anchor pid. Once the agent runs fm-session-start.sh and
  # /clear opens c-new, a later re-fire of c-res must not reclaim the fence.
  AGY_CHILD_CMD='
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    mkdir -p "$FM_HOME/state"
    printf "%s\n" "$P_DEAD" > "$FM_HOME/state/.lock"
    printf "%s c-old\n" "$P_DEAD" > "$FM_HOME/state/.agy-active-conversation"
    printf "c-old\n" > "$FM_HOME/state/.agy-conversation-order.$P_DEAD"
    printf "%s" "$P_RESUME" | "$h" > "$FM_HOME/state/out-resume"
    "$FM_HOME/bin/fm-session-start.sh" >/dev/null 2>&1 || true
    printf "%s" "$P_NEW" | "$h" > "$FM_HOME/state/out-new"
    printf "%s" "$P_REFIRE" | "$h" > "$FM_HOME/state/out-refire"
  '
  printf '' | run_under_agy FM_HOME="$dir" P_DEAD="$dead" \
    P_RESUME="$p_resume" P_NEW="$p_new" P_REFIRE="$p_refire" 2>/dev/null

  out_new=$(cat "$dir/state/out-new" 2>/dev/null)
  printf '%s' "$out_new" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the stale-fence /clear open delivered no digest, so its fence write proves nothing: $out_new"
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$(cat "$dir/state/.lock") c-new" ] \
    || fail "a /clear open after a stale fence must take the fence without losing the resumed order: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"
  [ ! -e "$dir/state/.agy-conversation-order.$dead" ] \
    || fail "replacing a stale fence must prune stale .agy-conversation-order.<dead> files"

  out_refire=$(cat "$dir/state/out-refire" 2>/dev/null)
  printf '%s' "$out_refire" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the resumed conversation re-fire delivered no digest, so its refusal proves nothing: $out_refire"
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$(cat "$dir/state/.lock") c-new" ] \
    || fail "a resumed conversation recorded before a stale fence was replaced must not reclaim the fence: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"
  pass "fm-sessionstart-agy: a stale fence keeps the resumed conversation older than the new open"
}

test_sessionstart_agy_overlapping_clear_keeps_newest_fence() {
  local dir p_1 p_2 p_3
  dir=$(make_primary_dir "$TMP_ROOT/session-overlap-clear")
  install_digest_fixture "$dir"
  # Wrap fm-session-start.sh so c-2's digest pauses until c-3 has finished,
  # reproducing an overlapping slow-digest open vs a fast /clear open.
  mv "$dir/bin/fm-session-start.sh" "$dir/bin/fm-session-start.real.sh"
  cat > "$dir/bin/fm-session-start.sh" <<'SH'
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
  chmod +x "$dir/bin/fm-session-start.sh"

  p_1=$(printf '{"sessionId":"s-1","conversationId":"c-1","workspacePaths":["%s"],"source":"new"}' "$dir")
  p_2=$(printf '{"sessionId":"s-1","conversationId":"c-2","workspacePaths":["%s"],"source":"new"}' "$dir")
  p_3=$(printf '{"sessionId":"s-1","conversationId":"c-3","workspacePaths":["%s"],"source":"clear"}' "$dir")
  AGY_CHILD_CMD='
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_1" | "$h" > "$FM_HOME/state/out-1"
    : > "$FM_HOME/state/slow-next"
    printf "%s" "$P_2" | "$h" > "$FM_HOME/state/out-2" &
    p2_pid=$!
    waited=0
    while [ ! -f "$FM_HOME/state/slow-started" ] && [ "$waited" -lt 100 ]; do
      sleep 0.05
      waited=$((waited + 1))
    done
    printf "%s" "$P_3" | "$h" > "$FM_HOME/state/out-3"
    : > "$FM_HOME/state/fast-done"
    wait "$p2_pid" || true
  '
  printf '' | run_under_agy FM_HOME="$dir" P_1="$p_1" P_2="$p_2" P_3="$p_3" 2>/dev/null

  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$(cat "$dir/state/.lock") c-3" ] \
    || fail "an older overlapping slow digest must not overwrite a newer /clear fence: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"
  pass "fm-sessionstart-agy: an overlapping slow digest cannot overwrite a newer /clear fence"
}

test_sessionstart_agy_first_open_slow_digest_keeps_newest_fence() {
  local dir p_1 p_3 lock_pid order
  dir=$(make_primary_dir "$TMP_ROOT/session-first-open-clear")
  install_digest_fixture "$dir"
  # c-1 is this process's first open: no state/.lock exists yet, so its arrival
  # cannot be recorded before its digest. Wrap fm-session-start.sh so c-1's
  # digest takes the lock for real and then pauses until a /clear (c-3) has
  # claimed the fence and finished.
  mv "$dir/bin/fm-session-start.sh" "$dir/bin/fm-session-start.real.sh"
  cat > "$dir/bin/fm-session-start.sh" <<'SH'
#!/usr/bin/env bash
if [ -f "$FM_HOME/state/slow-next" ]; then
  rm -f "$FM_HOME/state/slow-next"
  out=$("$FM_HOME/bin/fm-session-start.real.sh" "$@"); rc=$?
  : > "$FM_HOME/state/slow-started"
  waited=0
  while [ ! -f "$FM_HOME/state/fast-done" ] && [ "$waited" -lt 100 ]; do
    sleep 0.05
    waited=$((waited + 1))
  done
  printf '%s\n' "$out"
  exit "$rc"
fi
exec "$FM_HOME/bin/fm-session-start.real.sh" "$@"
SH
  chmod +x "$dir/bin/fm-session-start.sh"

  p_1=$(printf '{"sessionId":"s-1","conversationId":"c-1","workspacePaths":["%s"],"source":"new"}' "$dir")
  p_3=$(printf '{"sessionId":"s-1","conversationId":"c-3","workspacePaths":["%s"],"source":"clear"}' "$dir")
  AGY_CHILD_CMD='
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    mkdir -p "$FM_HOME/state"
    : > "$FM_HOME/state/slow-next"
    printf "%s" "$P_1" | "$h" > "$FM_HOME/state/out-1" &
    p1_pid=$!
    waited=0
    while [ ! -f "$FM_HOME/state/slow-started" ] && [ "$waited" -lt 200 ]; do
      sleep 0.05
      waited=$((waited + 1))
    done
    printf "%s" "$P_3" | "$h" > "$FM_HOME/state/out-3"
    cp "$FM_HOME/state/.agy-active-conversation" "$FM_HOME/state/fence-after-3" 2>/dev/null || true
    : > "$FM_HOME/state/fast-done"
    wait "$p1_pid" || true
  '
  printf '' | run_under_agy FM_HOME="$dir" P_1="$p_1" P_3="$p_3" 2>/dev/null

  [ -e "$dir/state/slow-started" ] || fail "the slow first-open digest never ran"
  lock_pid=$(cat "$dir/state/.lock" 2>/dev/null)
  [ -n "$lock_pid" ] || fail "the first open must acquire state/.lock during its digest"
  # Assert the race actually happened: c-3 owned the fence before c-1 finished.
  [ "$(cat "$dir/state/fence-after-3" 2>/dev/null)" = "$lock_pid c-3" ] \
    || fail "the /clear open must claim the fence while the first open's digest runs: $(cat "$dir/state/fence-after-3" 2>/dev/null)"
  jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' "$dir/state/out-1" >/dev/null \
    || fail "the slow first open must still deliver its digest"
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$lock_pid c-3" ] \
    || fail "a slow first-open digest must not overwrite a newer /clear fence: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"
  order=$(cat "$dir/state/.agy-conversation-order.$lock_pid" 2>/dev/null)
  printf '%s\n' "$order" | grep -qxF c-1 \
    || fail "the refused first open must be recorded as older so a re-fire cannot reclaim the fence: $order"
  pass "fm-sessionstart-agy: a slow first-open digest cannot overwrite a newer /clear fence"
}

# Both opens arrive before this process owns state/.lock (a fresh home, or the
# first open after a stale lock). $2 names the conversation whose digest
# finishes first; the newer /clear (c-3) must own the fence either way.
run_prelock_overlap_case() {  # <dir-name> <first-finisher: c-1|c-3>
  local dir p_1 p_3 lock_pid order out
  dir=$(make_primary_dir "$TMP_ROOT/$1")
  install_digest_fixture "$dir"
  mv "$dir/bin/fm-session-start.sh" "$dir/bin/fm-session-start.real.sh"
  cat > "$dir/bin/fm-session-start.sh" <<'SH'
#!/usr/bin/env bash
s="$FM_HOME/state"
wait_for() { n=0; while [ ! -f "$1" ] && [ "$n" -lt 200 ]; do sleep 0.05; n=$((n + 1)); done; }
if [ -f "$s/hold-1" ]; then
  rm -f "$s/hold-1"; me=c-1
  : > "$s/started-1"
  wait_for "$s/started-3"
elif [ -f "$s/hold-3" ]; then
  rm -f "$s/hold-3"; me=c-3
  [ -e "$s/.lock" ] && : > "$s/lock-before-3"
  : > "$s/started-3"
else
  exec "$FM_HOME/bin/fm-session-start.real.sh" "$@"
fi
[ "$me" = "$(cat "$s/first")" ] || wait_for "$s/done-first"
out=$("$FM_HOME/bin/fm-session-start.real.sh" "$@"); rc=$?
[ "$me" = "$(cat "$s/first")" ] && : > "$s/done-first"
printf '%s\n' "$out"
exit "$rc"
SH
  chmod +x "$dir/bin/fm-session-start.sh"

  p_1=$(printf '{"sessionId":"s-1","conversationId":"c-1","workspacePaths":["%s"],"source":"new"}' "$dir")
  p_3=$(printf '{"sessionId":"s-1","conversationId":"c-3","workspacePaths":["%s"],"source":"clear"}' "$dir")
  AGY_CHILD_CMD='
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    s="$FM_HOME/state"
    mkdir -p "$s"
    printf "%s\n" "$FIRST" > "$s/first"
    : > "$s/hold-1"
    printf "%s" "$P_1" | "$h" > "$s/out-1" &
    p1_pid=$!
    n=0; while [ ! -f "$s/started-1" ] && [ "$n" -lt 200 ]; do sleep 0.05; n=$((n + 1)); done
    : > "$s/hold-3"
    printf "%s" "$P_3" | "$h" > "$s/out-3" &
    p3_pid=$!
    wait "$p1_pid" || true
    wait "$p3_pid" || true
  '
  printf '' | run_under_agy FM_HOME="$dir" P_1="$p_1" P_3="$p_3" FIRST="$2" 2>/dev/null

  [ -e "$dir/state/started-1" ] && [ -e "$dir/state/started-3" ] \
    || fail "$2 first: both pre-lock digests must start"
  [ ! -e "$dir/state/lock-before-3" ] \
    || fail "$2 first: the /clear open must arrive before the process owns state/.lock"
  lock_pid=$(cat "$dir/state/.lock" 2>/dev/null)
  [ -n "$lock_pid" ] || fail "$2 first: a digest must acquire state/.lock"
  for out in out-1 out-3; do
    jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' "$dir/state/$out" >/dev/null \
      || fail "$2 first: $out delivered no digest, so the fence decision proves nothing"
  done
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$lock_pid c-3" ] \
    || fail "$2 first: the newer pre-lock /clear must own the fence: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"
  order=$(cat "$dir/state/.agy-conversation-order.$lock_pid" 2>/dev/null)
  printf '%s\n' "$order" | grep -qxF c-1 \
    || fail "$2 first: the older pre-lock open must be recorded as older: $order"
}

test_sessionstart_agy_prelock_overlap_newest_arrival_wins() {
  run_prelock_overlap_case session-prelock-older-first c-1
  run_prelock_overlap_case session-prelock-newer-first c-3
  pass "fm-sessionstart-agy: overlapping pre-lock opens leave the fence on the newest arrival whichever digest finishes first"
}

test_sessionstart_agy_same_id_no_rewrite_and_no_stderr_leak() {
  local dir p_1 p_compact ino1 ino2 stderr_out
  dir=$(make_primary_dir "$TMP_ROOT/session-same-id-inode")
  install_digest_fixture "$dir"

  p_1=$(printf '{"sessionId":"s-1","conversationId":"c-1","workspacePaths":["%s"],"source":"new"}' "$dir")
  p_compact=$(printf '{"sessionId":"s-1","conversationId":"c-1","workspacePaths":["%s"],"source":"compact"}' "$dir")
  AGY_CHILD_CMD='
    h="$FM_HOME/bin/fm-sessionstart-agy.sh"
    printf "%s" "$P_1" | "$h" > "$FM_HOME/state/out-1"
    ls -i "$FM_HOME/state/.agy-active-conversation" | awk "{print \$1}" > "$FM_HOME/state/ino-1"
    printf "%s" "$P_COMPACT" | "$h" > "$FM_HOME/state/out-2"
    ls -i "$FM_HOME/state/.agy-active-conversation" | awk "{print \$1}" > "$FM_HOME/state/ino-2"
    owner=$(cat "$FM_HOME/state/.lock")
    rm -f "$FM_HOME/state/.agy-conversation-order.$owner"
    mkdir -p "$FM_HOME/state/.agy-conversation-order.$owner"
    printf "%s" "$P_COMPACT" | "$h" > "$FM_HOME/state/out-3" 2> "$FM_HOME/state/err-3"
  '
  printf '' | run_under_agy FM_HOME="$dir" P_1="$p_1" P_COMPACT="$p_compact" 2>/dev/null

  ino1=$(cat "$dir/state/ino-1" 2>/dev/null)
  ino2=$(cat "$dir/state/ino-2" 2>/dev/null)
  [ -n "$ino1" ] && [ "$ino1" = "$ino2" ] \
    || fail "same-id re-fire must not rewrite .agy-active-conversation (inodes $ino1 -> $ino2)"
  stderr_out=$(cat "$dir/state/err-3" 2>/dev/null)
  [ -z "$stderr_out" ] \
    || fail "failed open on order file must not leak bash errors to stderr: $stderr_out"
  pass "fm-sessionstart-agy: same-id re-fire preserves fence inode and failed opens leak no stderr"
}

test_sessionstart_agy_fence_lock_fallback() {
  local dir payload out rc holder waited owner
  dir=$(make_primary_dir "$TMP_ROOT/session-lock-fallback")
  install_digest_fixture "$dir"
  bash -c '
    export FM_HOME=$1
    . "$FM_HOME/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$FM_HOME/state/.agy-conversation.lock" || exit 1
    : > "$FM_HOME/state/lock-held"
    sleep 30
  ' _ "$dir" >/dev/null 2>&1 &
  holder=$!
  waited=0
  while [ ! -e "$dir/state/lock-held" ]; do
    sleep 0.05
    waited=$((waited + 1))
    [ "$waited" -lt 100 ] || fail "the fence lock holder never started"
  done

  payload=$(printf '{"sessionId":"s-1","conversationId":"c-busy","workspacePaths":["%s"],"source":"new"}' "$dir")
  AGY_CHILD_CMD='"$FM_HOME/bin/fm-sessionstart-agy.sh"'
  out=$(printf '%s' "$payload" | run_under_agy FM_HOME="$dir" 2>/dev/null); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true

  expect_code 0 "$rc" "a held ordering lock must not stop the session-start hook"
  printf '%s' "$out" | jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' >/dev/null 2>&1 \
    || fail "the held ordering lock suppressed the digest: $out"
  owner=$(cat "$dir/state/.lock" 2>/dev/null)
  [ "$(cat "$dir/state/.agy-active-conversation" 2>/dev/null)" = "$owner c-busy" ] \
    || fail "a held ordering lock must fall back to the unlocked fence write: $(cat "$dir/state/.agy-active-conversation" 2>/dev/null)"
  pass "fm-sessionstart-agy: a held ordering lock falls back to the unlocked fence write"
}

test_agy_hook_transport_depth_resolves_agy() {
  local dir out
  dir=$(make_primary_dir "$TMP_ROOT/harness-depth")
  cat > "$dir/bin/depth-probe.sh" <<'SH'
#!/usr/bin/env bash
n=${1:-0}
if [ "$n" -gt 0 ]; then
  bash "$0" $((n - 1))
  exit $?
fi
exec "$FM_HOME/bin/fm-harness.sh"
SH
  chmod +x "$dir/bin/depth-probe.sh"
  # The real SessionStart chain sits much deeper than a bare harness child:
  # hooks.json sh -> agy adapter -> command-substitution subshell -> run wrapper
  # -> fm-session-start.sh's runtime-bound timeout/bash -c child -> fm-harness.sh.
  # Ten nested shells pin that depth against the ancestry walk shaping to it.
  AGY_CHILD_CMD='"$FM_HOME/bin/depth-probe.sh" 10'
  out=$(printf '{"sessionId":"s-1","conversationId":"c-1","source":"startup"}' \
    | run_under_agy FM_HOME="$dir" 2>/dev/null)
  assert_equals "agy" "$out" \
    "fm-harness.sh must still resolve agy through the agy SessionStart transport depth"
  pass "fm-harness.sh: resolves agy through the full SessionStart transport ancestry depth"
}

# --- 3. bin/fm-turnend-guard-agy.sh & bin/fm-turnend-guard.sh --agy ----------

run_agy_stop() {  # <dir> <payload> [fence-conversation]
  local dir=$1 payload=$2 fence=${3:-}
  AGY_CHILD_CMD='
    printf "%s\n" "$PPID" > "$FM_HOME/state/.lock"
    printf "%s\n" "$PPID" > "$FM_HOME/state/.lock-pid"
    [ -z "$FENCE_CONV" ] || printf "%s %s\n" "$PPID" "$FENCE_CONV" > "$FM_HOME/state/.agy-active-conversation"
    "$FM_HOME/bin/fm-turnend-guard-agy.sh"
  '
  printf '%s' "$payload" | run_under_agy FM_HOME="$dir" FM_AGY_PARK_POLL=1 FENCE_CONV="$fence" 2>/dev/null
}

test_turnend_guard_agy_actionable_wake_followup() {
  local dir payload out decision reason
  dir=$(make_primary_dir "$TMP_ROOT/stop-wake")
  [ -x "$dir/bin/fm-turnend-guard-agy.sh" ] || fail "bin/fm-turnend-guard-agy.sh is missing or not executable"
  : > "$dir/state/task1.meta"
  printf '2\n' > "$dir/state/.turnend-blocks"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" handback
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  out=$(run_agy_stop "$dir" "$payload")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "actionable wake must return decision=continue"
  assert_contains "$reason" "signal: state/task1.status" "reason must include the wake line"
  assert_contains "$reason" "bin/fm-wake-drain.sh" "reason must carry the drain instruction"
  [ -e "$dir/state/arm-ran" ] || fail "a home without config/supervision-host must park on bin/fm-watch-arm.sh"
  [ ! -e "$dir/state/host-ran" ] || fail "a home without config/supervision-host ran the supervision host"
  [ ! -e "$dir/state/.turnend-blocks" ] || fail "actionable wake must reset state/.turnend-blocks"
  pass "fm-turnend-guard-agy: actionable arm close returns continue decision and resets turnend-blocks"
}

test_turnend_guard_agy_supervision_host_park() {
  local dir payload out reason
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  dir=$(make_primary_dir "$TMP_ROOT/stop-host")
  : > "$dir/state/task1.meta"
  : > "$dir/config/supervision-host"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" handback
  out=$(run_agy_stop "$dir" "$payload")
  [ ! -e "$dir/state/arm-ran" ] || fail "an opted-in home ran the plain arm"
  [ "$(cat "$dir/state/host-ran")" = "$(printf 'agy\tpark')" ] \
    || fail "the park must run the host as 'park' with the agy primary pin: $(cat "$dir/state/host-ran")"
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_contains "$reason" "supervision-host: the away session could not take this wake" \
    "a handed-back wake must carry the supervision-host line"
  assert_contains "$reason" "stale: fixture-win needs a look" "a handed-back wake must carry the wake line"

  dir=$(make_primary_dir "$TMP_ROOT/stop-host-down")
  : > "$dir/state/task1.meta"
  : > "$dir/config/supervision-host"
  write_host_fixture "$dir" stood-down
  out=$(run_agy_stop "$dir" "$payload")
  assert_equals "{}" "$out" "a host that stood down must end the park with {}"
  pass "fm-turnend-guard-agy: an opted-in home parks on the supervision host with the agy pin"
}

test_turnend_guard_agy_park_timeout_rearms() {
  local dir payload out decision reason
  dir=$(make_primary_dir "$TMP_ROOT/stop-timeout")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" slow
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  out=$(FM_AGY_PARK_TIMEOUT=1 run_agy_stop "$dir" "$payload")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "park timeout must return decision=continue"
  assert_contains "$reason" "[supervision-park]" "park timeout reason must include [supervision-park]"
  ! kill -0 "$(cat "$dir/state/arm-ran")" 2>/dev/null || fail "park timeout must stop the arm child"

  dir=$(make_primary_dir "$TMP_ROOT/stop-timeout-total")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" slow-failed
  out=$(FM_AGY_PARK_TIMEOUT=2 run_agy_stop "$dir" "$payload")
  [ "$(wc -l < "$dir/state/arm-ran")" -eq 1 ] \
    || fail "FM_AGY_PARK_TIMEOUT must bound the total park, not grant each arm attempt a fresh budget"
  pass "fm-turnend-guard-agy: park timeout stops the arm and returns continue with [supervision-park]"
}

test_turnend_guard_agy_fleet_empty_and_healthy_close() {
  local dir payload out status
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  dir=$(make_primary_dir "$TMP_ROOT/stop-empty")
  write_arm_fixture "$dir" actionable
  out=$(run_agy_stop "$dir" "$payload")
  status=$?
  expect_code 0 "$status" "empty fleet must exit 0"
  assert_equals "{}" "$out" "empty fleet must return {}"
  [ ! -e "$dir/state/arm-ran" ] || fail "empty fleet must not park"

  dir=$(make_primary_dir "$TMP_ROOT/stop-healthy")
  : > "$dir/state/task1.meta"
  printf '2\n' > "$dir/state/.turnend-blocks"
  write_arm_fixture "$dir" attached-close
  make_healthy_watcher "$dir" "$$"
  out=$(run_agy_stop "$dir" "$payload")
  assert_equals "{}" "$out" "a non-actionable close beside a healthy watcher must return {}"
  [ ! -e "$dir/state/.turnend-blocks" ] || fail "a healthy close must reset state/.turnend-blocks"
  pass "fm-turnend-guard-agy: returns {} when the fleet is empty or a healthy watcher owns the home"
}

test_turnend_guard_agy_non_normal_termination_reasons() {
  local dir reason_code payload out status
  dir=$(make_primary_dir "$TMP_ROOT/stop-reasons")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  for reason_code in USER_CANCELED ERROR MAX_INVOCATIONS MAX_FORCED_INVOCATIONS MAX_TOKEN_BUDGET_EXCEEDED; do
    payload=$(printf '{"sessionId":"s-1","conversationId":"c-1","executionNum":1,"terminationReason":"%s"}' "$reason_code")
    out=$(run_agy_stop "$dir" "$payload")
    status=$?
    expect_code 0 "$status" "terminationReason=$reason_code must exit 0"
    assert_equals "{}" "$out" "terminationReason=$reason_code must return {}"
    [ ! -e "$dir/state/arm-ran" ] || fail "terminationReason=$reason_code must not park"
  done
  pass "fm-turnend-guard-agy: non-normal terminationReason values pass through with {}"
}

test_turnend_guard_agy_loop_ceiling() {
  local dir payload out decision reason
  dir=$(make_primary_dir "$TMP_ROOT/stop-ceiling")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":4,"terminationReason":"NO_TOOL_CALL"}'
  out=$(FM_AGY_TURNEND_LOOP_CEILING=4 run_agy_stop "$dir" "$payload")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "reaching the ceiling with work in flight must notify once"
  assert_contains "$reason" "CEILING REACHED" "the ceiling notice must name the ceiling"
  [ ! -e "$dir/state/arm-ran" ] || fail "the ceiling must not park"

  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":5,"terminationReason":"NO_TOOL_CALL"}'
  out=$(FM_AGY_TURNEND_LOOP_CEILING=4 run_agy_stop "$dir" "$payload")
  assert_equals "{}" "$out" "past the ceiling must return {}"
  [ ! -e "$dir/state/arm-ran" ] || fail "past the ceiling must not park"

  rm -f "$dir/state/task1.meta"
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":4,"terminationReason":"NO_TOOL_CALL"}'
  out=$(FM_AGY_TURNEND_LOOP_CEILING=4 run_agy_stop "$dir" "$payload")
  assert_equals "{}" "$out" "reaching the ceiling with nothing to supervise must return {}"
  pass "fm-turnend-guard-agy: the loop ceiling notifies once while supervision is needed, then passes through"
}

test_turnend_guard_agy_supersession() {
  local dir payload first_pid waited first_out
  dir=$(make_primary_dir "$TMP_ROOT/stop-supersede")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" slow
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  ( run_agy_stop "$dir" "$payload" > "$dir/state/first-out" ) &
  first_pid=$!
  waited=0
  while [ ! -s "$dir/state/.agy-park-owner" ] || [ ! -e "$dir/state/arm-ran" ]; do
    sleep 0.05
    waited=$((waited + 1))
    [ "$waited" -lt 100 ] || fail "first park never wrote state/.agy-park-owner"
  done
  printf 'superseded-owner\n' > "$dir/state/.agy-park-owner"
  wait "$first_pid" 2>/dev/null || true
  first_out=$(cat "$dir/state/first-out" 2>/dev/null || true)
  assert_equals "{}" "$first_out" "superseded park must return {}"
  ! kill -0 "$(cat "$dir/state/arm-ran")" 2>/dev/null || fail "a superseded park must stop its arm child"
  pass "fm-turnend-guard-agy: superseded park owner returns {}"
}

test_turnend_guard_agy_bounded_repair_nag() {
  local dir payload out decision i
  dir=$(make_primary_dir "$TMP_ROOT/stop-nag")
  : > "$dir/state/task1.meta"
  payload='{"sessionId":"s-1","conversationId":"c-1","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  for i in 1 2 3; do
    out=$(printf '%s' "$payload" | FM_HOME="$dir" FM_TURNEND_MAX_BLOCKS=3 bash "$dir/bin/fm-turnend-guard.sh" --agy 2>/dev/null)
    decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
    assert_equals "continue" "$decision" "repair nag $i from fm-turnend-guard.sh --agy must return decision=continue"
  done
  out=$(printf '%s' "$payload" | FM_HOME="$dir" FM_TURNEND_MAX_BLOCKS=3 bash "$dir/bin/fm-turnend-guard.sh" --agy 2>/dev/null)
  assert_equals "{}" "$out" "4th block from fm-turnend-guard.sh --agy must fail open with {}"

  dir=$(make_primary_dir "$TMP_ROOT/stop-park-nag")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" failed
  for i in 1 2 3; do
    out=$(run_agy_stop "$dir" "$payload")
    decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
    assert_equals "continue" "$decision" "repair nag $i from fm-turnend-guard-agy.sh must return decision=continue"
  done
  [ "$(wc -l < "$dir/state/arm-ran")" -eq 6 ] || fail "each failed park must make two bounded arm attempts"
  out=$(run_agy_stop "$dir" "$payload")
  assert_equals "{}" "$out" "4th block from fm-turnend-guard-agy.sh must fail open with {}"
  pass "fm-turnend-guard --agy & fm-turnend-guard-agy: bounded repair nag blocks 3 times then fails open with {}"
}

test_turnend_guard_agy_session_start_ask_guard() {
  local dir payload out decision reason
  dir=$(make_primary_dir "$TMP_ROOT/stop-session-ask")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  write_agy_transcript "$dir/transcript.jsonl" plan-no-ask
  payload=$(agy_stop_payload "$dir/transcript.jsonl")
  out=$(run_agy_stop "$dir" "$payload")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "an unfinished session start: PLAN turn must return decision=continue"
  assert_contains "$reason" "session-plan guard" "the guard reason must name the session-plan guard"
  assert_contains "$reason" "ask_question" "the guard reason must tell the agent to call ask_question"
  [ ! -e "$dir/state/arm-ran" ] || fail "the session-plan guard must not park on the watcher"

  # A later normal prompt is not a session start: PLAN turn and parks normally.
  write_agy_transcript "$dir/transcript.jsonl" normal-after-plan
  out=$(run_agy_stop "$dir" "$payload")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "a normal turn after the plan prompt must park normally"
  assert_contains "$reason" "signal: state/task1.status" "a normal turn must deliver the watcher wake, not the ask guard"
  [ -e "$dir/state/arm-ran" ] || fail "a normal turn must park on the watcher"
  pass "fm-turnend-guard-agy: session start: PLAN without ask_question continues; a later normal turn parks normally"
}

test_turnend_guard_agy_session_start_ask_guard_prompt_mention() {
  local dir payload out decision reason
  dir=$(make_primary_dir "$TMP_ROOT/stop-session-mention")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  write_agy_transcript "$dir/transcript.jsonl" plan-mention
  payload=$(agy_stop_payload "$dir/transcript.jsonl")
  out=$(run_agy_stop "$dir" "$payload")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "a prompt that only mentions session start: PLAN must park normally"
  assert_contains "$reason" "signal: state/task1.status" "an ordinary prompt must deliver the watcher wake, not the ask guard"
  [ -e "$dir/state/arm-ran" ] || fail "a prompt mentioning the plan phrase must park on the watcher"
  [ ! -e "$dir/state/.agy-session-start-ask.blocks" ] || fail "a prompt mentioning the plan phrase must not consume a guard block"
  pass "fm-turnend-guard-agy: a prompt that only mentions session start: PLAN parks normally"
}

test_turnend_guard_agy_session_start_ask_guard_after_asked() {
  local dir payload out decision reason
  dir=$(make_primary_dir "$TMP_ROOT/stop-session-asked")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  write_agy_transcript "$dir/transcript.jsonl" plan-asked
  payload=$(agy_stop_payload "$dir/transcript.jsonl")
  out=$(run_agy_stop "$dir" "$payload")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "a plan turn that already called ask_question must park normally"
  assert_contains "$reason" "signal: state/task1.status" "normal parking must deliver the watcher wake"
  [ -e "$dir/state/arm-ran" ] || fail "a plan turn after ask_question must park on the watcher"
  [ ! -e "$dir/state/.agy-session-start-ask.blocks" ] || fail "an answered plan turn must not consume a guard block"
  pass "fm-turnend-guard-agy: a session start: PLAN turn after ask_question parks normally"
}

test_turnend_guard_agy_session_start_ask_guard_afk() {
  local dir payload out
  dir=$(make_primary_dir "$TMP_ROOT/stop-session-afk")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.afk"
  write_arm_fixture "$dir" actionable
  write_agy_transcript "$dir/transcript.jsonl" plan-no-ask
  payload=$(agy_stop_payload "$dir/transcript.jsonl")
  out=$(run_agy_stop "$dir" "$payload")
  assert_equals "{}" "$out" "away mode must keep its ordinary pass-through"
  [ ! -e "$dir/state/arm-ran" ] || fail "away mode must not park on the watcher"
  [ ! -e "$dir/state/.agy-session-start-ask.blocks" ] || fail "away mode must not consume a guard block"
  pass "fm-turnend-guard-agy: away mode bypasses the session-plan ask guard"
}

test_turnend_guard_agy_session_start_ask_guard_missing_sid() {
  local dir payload out decision reason
  dir=$(make_primary_dir "$TMP_ROOT/stop-session-nosid")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  write_agy_transcript "$dir/transcript.jsonl" plan-no-ask
  payload=$(printf '{"executionNum":1,"terminationReason":"NO_TOOL_CALL","transcriptPath":"%s"}' "$dir/transcript.jsonl")
  out=$(run_agy_stop "$dir" "$payload")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "a plan turn without a conversation id must still park normally"
  assert_contains "$reason" "signal: state/task1.status" "a plan turn without a conversation id must deliver the watcher wake"
  [ -e "$dir/state/arm-ran" ] || fail "an unusable conversation id must fall through to parking"
  pass "fm-turnend-guard-agy: an unusable conversation id falls through to ordinary parking"
}

test_turnend_guard_agy_session_start_ask_guard_bound() {
  local dir payload out decision reason i
  dir=$(make_primary_dir "$TMP_ROOT/stop-session-bound")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  write_agy_transcript "$dir/transcript.jsonl" plan-no-ask
  payload=$(agy_stop_payload "$dir/transcript.jsonl")
  for i in $(seq 1 20); do
    out=$(run_agy_stop "$dir" "$payload")
    decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
    reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
    assert_equals "continue" "$decision" "guard block $i must return decision=continue"
    assert_contains "$reason" "session-plan guard" "guard block $i must carry the guard reason"
  done
  out=$(run_agy_stop "$dir" "$payload")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "past the block bound the turn parks normally and may wake"
  assert_contains "$reason" "signal: state/task1.status" "past the bound the normal watcher wake must be delivered"
  [ -e "$dir/state/arm-ran" ] || fail "past the block bound the guard must allow parking"

  # A new plan prompt in the same conversation gets a fresh block budget.
  write_agy_transcript "$dir/transcript.jsonl" plan-no-ask-again
  out=$(run_agy_stop "$dir" "$payload")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "a new plan prompt in the same conversation must return decision=continue"
  assert_contains "$reason" "session-plan guard" "a new plan prompt must get a fresh guard budget"
  pass "fm-turnend-guard-agy: the session-plan ask guard is bounded per prompt and resets for a new prompt"
}

test_turnend_guard_agy_session_start_ask_guard_interim_then_recap() {
  local dir out decision reason now_ts
  dir=$(make_primary_dir "$TMP_ROOT/stop-session-interim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  now_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)

  write_agy_startup_transcript "$dir/transcript.jsonl" "$now_ts" 1
  out=$(run_agy_stop "$dir" "$(agy_stop_payload "$dir/transcript.jsonl" 1)")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "the first interim startup turn must return decision=continue"
  assert_contains "$reason" "session-plan guard" "the first interim turn must carry the guard reason"

  write_agy_startup_transcript "$dir/transcript.jsonl" "$now_ts" 2
  out=$(run_agy_stop "$dir" "$(agy_stop_payload "$dir/transcript.jsonl" 2)")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "the second interim startup turn must return decision=continue"
  assert_contains "$reason" "session-plan guard" "the second interim turn must carry the guard reason"

  write_agy_startup_transcript "$dir/transcript.jsonl" "$now_ts" 3 recap
  out=$(run_agy_stop "$dir" "$(agy_stop_payload "$dir/transcript.jsonl" 3)")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "the recap turn after two interims must still be held open"
  assert_contains "$reason" "session-plan guard" "the recap turn must still carry the guard reason, not a watcher wake"
  [ ! -e "$dir/state/arm-ran" ] || fail "the recap turn after interims must not park on the watcher"
  pass "fm-turnend-guard-agy: interim startup turn-ends do not exhaust the guard; the recap turn is still blocked"
}

test_turnend_guard_agy_session_start_ask_guard_window_expired() {
  local dir out decision reason
  dir=$(make_primary_dir "$TMP_ROOT/stop-session-window")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  write_agy_startup_transcript "$dir/transcript.jsonl" "2020-01-01T00:00:00Z" 1 recap
  out=$(run_agy_stop "$dir" "$(agy_stop_payload "$dir/transcript.jsonl")")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "an expired startup window must fall through to ordinary parking"
  assert_contains "$reason" "signal: state/task1.status" "an expired window must deliver the watcher wake, not the guard"
  [ -e "$dir/state/arm-ran" ] || fail "an expired startup window must park on the watcher"
  [ ! -e "$dir/state/.agy-session-start-ask.blocks" ] || fail "an expired startup window must not consume a guard block"
  pass "fm-turnend-guard-agy: an expired startup window falls through to ordinary parking"
}

test_turnend_guard_agy_retired_conversation_fence() {
  local dir payload out decision reason
  dir=$(make_primary_dir "$TMP_ROOT/stop-retired")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  payload='{"sessionId":"s-1","conversationId":"c-retired","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'

  out=$(run_agy_stop "$dir" "$payload" c-active)
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "the first Stop from a retired conversation must return decision=continue"
  assert_contains "$reason" "CONVERSATION RETIRED" "the retirement notice must name the retirement"
  assert_contains "$reason" "Remote Control" "the retirement notice must reach Remote Control"
  assert_contains "$reason" "newest conversation" "the retirement notice must tell the captain to switch conversations"
  assert_contains "$reason" "c-active" "the retirement notice must name the active conversation"
  [ -e "$dir/state/.agy-retired-conversation.c-retired" ] \
    || fail "the first retired Stop must record a per-conversation retirement marker"
  [ ! -e "$dir/state/.agy-park-owner" ] || fail "a retired conversation must never claim state/.agy-park-owner"
  [ ! -e "$dir/state/arm-ran" ] || fail "a retired conversation must never park on the watcher"

  out=$(run_agy_stop "$dir" "$payload" c-active)
  assert_equals "{}" "$out" "every later Stop from a retired conversation must allow_stop"
  [ ! -e "$dir/state/.agy-park-owner" ] || fail "a later retired Stop must never claim state/.agy-park-owner"
  [ ! -e "$dir/state/arm-ran" ] || fail "a later retired Stop must never park on the watcher"

  dir=$(make_primary_dir "$TMP_ROOT/stop-active")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  payload='{"sessionId":"s-1","conversationId":"c-active","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  out=$(run_agy_stop "$dir" "$payload" c-active)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_contains "$reason" "signal: state/task1.status" "the active conversation must park and deliver its wake"
  [ -e "$dir/state/arm-ran" ] || fail "the active conversation must still park on the watcher"
  pass "fm-turnend-guard-agy: a retired conversation notices once and never parks; the active one parks normally"
}

test_turnend_guard_agy_stale_fence_does_not_retire() {
  local dir payload out reason dead
  dir=$(make_primary_dir "$TMP_ROOT/stop-stale-fence")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  # A fence left by an agy process that exited: the resumed conversation now
  # holding the home lock is the live one and must not be retired.
  sh -c 'exit 0' &
  dead=$!
  wait "$dead" 2>/dev/null || true
  printf '%s c-old\n' "$dead" > "$dir/state/.agy-active-conversation"
  payload='{"sessionId":"s-1","conversationId":"c-resumed","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  out=$(run_agy_stop "$dir" "$payload")
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_contains "$reason" "signal: state/task1.status" \
    "a fence written by an exited agy process must not retire the live conversation"
  [ -e "$dir/state/arm-ran" ] || fail "the resumed conversation must still park on the watcher"
  [ ! -e "$dir/state/.agy-retired-conversation.c-resumed" ] \
    || fail "a stale fence must not record a retirement marker for the resumed conversation"
  pass "fm-turnend-guard-agy: a fence left by an exited agy pid never retires the resumed live conversation"
}

test_turnend_guard_agy_park_retired_by_clear() {
  local dir payload out decision reason holder waited lock_pid arms
  dir=$(make_primary_dir "$TMP_ROOT/stop-park-retired")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" slow
  payload='{"sessionId":"s-1","conversationId":"c-old","executionNum":1,"terminationReason":"NO_TOOL_CALL"}'
  ( run_agy_stop "$dir" "$payload" c-old > "$dir/state/old-out" ) &
  holder=$!
  waited=0
  while [ ! -s "$dir/state/.lock-pid" ] || [ ! -e "$dir/state/arm-ran" ]; do
    sleep 0.05
    waited=$((waited + 1))
    [ "$waited" -lt 100 ] || fail "the park under test never started"
  done
  # /clear creates the newer conversation in the same agy process, so the fence
  # keeps the lock owner pid while the older conversation's park is waiting.
  lock_pid=$(cat "$dir/state/.lock-pid")
  printf '%s c-new\n' "$lock_pid" > "$dir/state/.agy-active-conversation"
  : > "$dir/state/arm-release"
  wait "$holder" 2>/dev/null || true
  out=$(cat "$dir/state/old-out")
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "continue" "$decision" "a park that /clear retired must return the one-time retirement notice"
  assert_contains "$reason" "CONVERSATION RETIRED" "the park retirement must name the retirement"
  assert_contains "$reason" "c-new" "the park retirement notice must name the active conversation"
  assert_not_contains "$out" "bin/fm-wake-drain.sh" \
    "a park retired by /clear must not deliver a wake to the retired conversation"
  [ -e "$dir/state/.agy-retired-conversation.c-old" ] \
    || fail "a park that /clear retired must record the per-conversation retirement marker"
  [ "$(cat "$dir/state/.agy-active-conversation")" = "$lock_pid c-new" ] \
    || fail "a park retirement must leave the fence on the newer active conversation"
  ! kill -0 "$(cat "$dir/state/arm-ran")" 2>/dev/null || fail "a park retired by /clear must stop its arm child"

  arms=$(wc -l < "$dir/state/arm-ran")
  out=$(run_agy_stop "$dir" "$payload" c-new)
  assert_equals "{}" "$out" "a Stop after the park retirement must only allow_stop"
  [ "$(wc -l < "$dir/state/arm-ran")" -eq "$arms" ] \
    || fail "a retired conversation's later Stop must never park on the watcher again"
  pass "fm-turnend-guard-agy: /clear during a park retires that conversation with the notice and marker, and it never parks again"
}

# --- 4. PreToolUse seatbelts (--agy mode) ------------------------------------

test_arm_pretool_check_agy() {
  local dir payload out status decision reason cmd
  dir=$(make_primary_dir "$TMP_ROOT/pretool-arm")

  payload='{"toolCall":{"name":"run_command","args":{"CommandLine":"bin/fm-watch.sh"}}}'
  out=$(printf '%s' "$payload" | FM_HOME="$dir" bash "$dir/bin/fm-arm-pretool-check.sh" --agy 2>/dev/null)
  status=$?
  expect_code 0 "$status" "fm-arm-pretool-check.sh --agy deny must exit 0"
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "deny" "$decision" "fm-arm-pretool-check.sh --agy must deny a direct foreground watcher"
  assert_contains "$reason" "[watcher-direct]" "direct watcher deny must carry the shared policy code"

  make_healthy_watcher "$dir" "$$"
  for cmd in "git status" "bin/fm-watch-arm.sh --stop" "cat bin/fm-watch-arm.sh"; do
    payload=$(jq -cn --arg c "$cmd" '{toolCall:{name:"run_command",args:{CommandLine:$c}}}')
    out=$(printf '%s' "$payload" | FM_HOME="$dir" bash "$dir/bin/fm-arm-pretool-check.sh" --agy 2>/dev/null)
    status=$?
    expect_code 0 "$status" "fm-arm-pretool-check.sh --agy allow must exit 0 for: $cmd"
    [ -z "$out" ] || fail "fm-arm-pretool-check.sh --agy must allow '$cmd', got: $out"
  done
  pass "fm-arm-pretool-check --agy: denies through the shared policy and allows ordinary commands"
}

test_cd_pretool_check_agy() {
  local dir wt payload out status decision reason
  dir=$(make_primary_dir "$TMP_ROOT/pretool-cd")

  payload='{"toolCall":{"name":"run_command","args":{"CommandLine":"cd projects/demo"}}}'
  out=$(printf '%s' "$payload" | FM_HOME="$dir" bash "$dir/bin/fm-cd-pretool-check.sh" --agy 2>/dev/null)
  status=$?
  expect_code 0 "$status" "fm-cd-pretool-check.sh --agy deny must exit 0"
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "deny" "$decision" "fm-cd-pretool-check.sh --agy must deny bare cd in primary checkout"
  assert_contains "$reason" "[persistent-cd]" "cd deny reason must contain [persistent-cd]"

  payload='{"toolCall":{"name":"run_command","args":{"CommandLine":"(cd projects/demo && pwd)"}}}'
  out=$(printf '%s' "$payload" | FM_HOME="$dir" bash "$dir/bin/fm-cd-pretool-check.sh" --agy 2>/dev/null)
  status=$?
  expect_code 0 "$status" "subshell cd must exit 0"
  [ -z "$out" ] || fail "subshell cd must produce empty stdout, got: $out"

  wt="$TMP_ROOT/pretool-cd-wt"
  fm_git_worktree "$dir" "$wt" fm/agy-cd-wt
  mkdir -p "$wt/state"
  : > "$wt/AGENTS.md"
  install_scripts "$wt"
  payload='{"toolCall":{"name":"run_command","args":{"CommandLine":"cd projects/demo"}}}'
  out=$(printf '%s' "$payload" | FM_HOME="$wt" FM_ROOT_OVERRIDE="$wt" bash "$wt/bin/fm-cd-pretool-check.sh" --agy 2>/dev/null)
  status=$?
  expect_code 0 "$status" "linked crewmate worktree cd check must exit 0"
  [ -z "$out" ] || fail "linked crewmate worktree cd check must be inert, got: $out"
  pass "fm-cd-pretool-check --agy: denies persistent cd in primary, allows subshell cd, inert in worktree"
}

test_subagent_pretool_check_agy() {
  local dir wt payload out status decision reason tool_name
  dir=$(make_primary_dir "$TMP_ROOT/pretool-subagent")

  payload='{"toolCall":{"name":"invoke_subagent","args":{"TypeName":"research"}}}'
  out=$(printf '%s' "$payload" | FM_HOME="$dir" bash "$dir/bin/fm-subagent-pretool-check.sh" --agy 2>/dev/null)
  status=$?
  expect_code 0 "$status" "fm-subagent-pretool-check.sh --agy deny must exit 0"
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  assert_equals "deny" "$decision" "fm-subagent-pretool-check.sh --agy must deny invoke_subagent in primary checkout"
  assert_contains "$reason" "[subagent-dispatch]" "subagent deny reason must contain [subagent-dispatch]"

  for tool_name in manage_subagents manage_task; do
    payload=$(printf '{"toolCall":{"name":"%s","args":{"Action":"list"}}}' "$tool_name")
    out=$(printf '%s' "$payload" | FM_HOME="$dir" bash "$dir/bin/fm-subagent-pretool-check.sh" --agy 2>/dev/null)
    status=$?
    expect_code 0 "$status" "$tool_name must exit 0"
    [ -z "$out" ] || fail "$tool_name must be allowed as observe-only, got: $out"
  done

  wt="$TMP_ROOT/pretool-subagent-wt"
  fm_git_worktree "$dir" "$wt" fm/agy-subagent-wt
  mkdir -p "$wt/state"
  : > "$wt/AGENTS.md"
  install_scripts "$wt"
  payload='{"toolCall":{"name":"invoke_subagent","args":{"TypeName":"research"}}}'
  out=$(printf '%s' "$payload" | FM_HOME="$wt" FM_ROOT_OVERRIDE="$wt" bash "$wt/bin/fm-subagent-pretool-check.sh" --agy 2>/dev/null)
  status=$?
  expect_code 0 "$status" "linked crewmate worktree subagent check must exit 0"
  [ -z "$out" ] || fail "linked crewmate worktree subagent check must be inert, got: $out"
  pass "fm-subagent-pretool-check --agy: denies invoke_subagent, allows observe-only tools, inert in worktree"
}

# --- 5. Session lock agy ancestry & Supervision model ------------------------

test_session_lock_agy_ancestry_and_supervision_model() {
  local dir out model block repair
  dir=$(make_primary_dir "$TMP_ROOT/lock-ancestry")

  AGY_CHILD_CMD='
    . "$FM_HOME/bin/fm-session-lock-lib.sh"
    anc=$(fm_harness_ancestry_pid) || exit 11
    [ "$anc" = "$PPID" ] || exit 12
    fm_harness_pid_alive "$anc" || exit 13
    printf "%s\n" "$anc" > "$FM_HOME/state/.lock"
    fm_session_lock_owned_by_self "$FM_HOME/state" || exit 14
    printf "owned:%s\n" "$anc"
  '
  out=$(run_under_agy FM_HOME="$dir" 2>/dev/null)
  assert_contains "$out" "owned:" "session-lock-lib must resolve agy ancestry, liveness, and ownership"

  AGY_CHILD_CMD='
    . "$FM_HOME/bin/fm-wake-lib.sh"
    fm_supervision_model
  '
  model=$(run_under_agy FM_HOME="$dir" 2>/dev/null)
  assert_equals "autoarm" "$model" "fm_supervision_model must return autoarm when fm-harness.sh detects agy"

  block=$("$ROOT/bin/fm-supervision-instructions.sh" --harness agy 2>/dev/null || true)
  assert_contains "$block" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: agy" \
    "fm-supervision-instructions.sh --harness agy must emit the agy header"
  assert_contains "$block" "Mode: Antigravity Stop-hook-owned supervision." \
    "fm-supervision-instructions.sh --harness agy must emit the Antigravity mode line"
  assert_contains "$block" "bin/fm-turnend-guard-agy.sh" \
    "fm-supervision-instructions.sh --harness agy must reference bin/fm-turnend-guard-agy.sh"

  repair=$("$ROOT/bin/fm-supervision-instructions.sh" --harness agy --repair-line 2>/dev/null || true)
  assert_contains "$repair" "Stop-hook park" \
    "fm-supervision-instructions.sh --harness agy --repair-line must mention Stop-hook park"

  pass "session-lock & supervision model: agy ancestry, autoarm model, and supervision instructions verified"
}

fm_test_run \
  test_agents_hooks_json_registration_and_cwd_contract \
  test_sessionstart_agy_primary_secondmate_and_worktree_scope \
  test_sessionstart_agy_ineligible_open_never_claims_fence \
  test_sessionstart_agy_dedupes_a_mid_conversation_refire \
  test_sessionstart_agy_records_active_conversation \
  test_sessionstart_agy_fence_refusals \
  test_sessionstart_agy_retired_conversation_cannot_reclaim_fence \
  test_sessionstart_agy_unretired_older_conversation_cannot_reclaim_fence \
  test_sessionstart_agy_failed_fence_write_keeps_newest_takeable \
  test_sessionstart_agy_cold_start_clear_takes_fence \
  test_sessionstart_agy_cold_start_first_open_wins \
  test_sessionstart_agy_resumed_conversation_never_reclaims_fence \
  test_sessionstart_agy_stale_fence_keeps_resumed_order \
  test_sessionstart_agy_overlapping_clear_keeps_newest_fence \
  test_sessionstart_agy_first_open_slow_digest_keeps_newest_fence \
  test_sessionstart_agy_prelock_overlap_newest_arrival_wins \
  test_sessionstart_agy_same_id_no_rewrite_and_no_stderr_leak \
  test_sessionstart_agy_fence_lock_fallback \
  test_agy_hook_transport_depth_resolves_agy \
  test_turnend_guard_agy_actionable_wake_followup \
  test_turnend_guard_agy_supervision_host_park \
  test_turnend_guard_agy_park_timeout_rearms \
  test_turnend_guard_agy_fleet_empty_and_healthy_close \
  test_turnend_guard_agy_non_normal_termination_reasons \
  test_turnend_guard_agy_loop_ceiling \
  test_turnend_guard_agy_supersession \
  test_turnend_guard_agy_bounded_repair_nag \
  test_turnend_guard_agy_session_start_ask_guard \
  test_turnend_guard_agy_session_start_ask_guard_prompt_mention \
  test_turnend_guard_agy_session_start_ask_guard_after_asked \
  test_turnend_guard_agy_session_start_ask_guard_afk \
  test_turnend_guard_agy_session_start_ask_guard_missing_sid \
  test_turnend_guard_agy_session_start_ask_guard_bound \
  test_turnend_guard_agy_session_start_ask_guard_interim_then_recap \
  test_turnend_guard_agy_session_start_ask_guard_window_expired \
  test_turnend_guard_agy_retired_conversation_fence \
  test_turnend_guard_agy_stale_fence_does_not_retire \
  test_turnend_guard_agy_park_retired_by_clear \
  test_arm_pretool_check_agy \
  test_cd_pretool_check_agy \
  test_subagent_pretool_check_agy \
  test_session_lock_agy_ancestry_and_supervision_model
