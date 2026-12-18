#!/usr/bin/env bash
# shellcheck disable=SC2016
# Behavior tests for the router-session no-task-work PreToolUse guard
# (bin/fm-router-pretool-check.sh and bin/fm-router-pretool-allowlist.txt).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-router-pretool-check)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/bin" "$HOME_DIR/data/router/jobs" "$HOME_DIR/data/plans" \
  "$HOME_DIR/data/task-1" "$HOME_DIR/state" "$HOME_DIR/config" \
  "$HOME_DIR/projects/demo" "$HOME_DIR/docs" "$HOME_DIR/tests" \
  "$HOME_DIR/.agents/skills/router"
cp "$ROOT/bin/fm-router-pretool-check.sh" "$ROOT/bin/fm-router-pretool-allowlist.txt" "$HOME_DIR/bin/"
chmod +x "$HOME_DIR/bin/fm-router-pretool-check.sh"
CHECK="$HOME_DIR/bin/fm-router-pretool-check.sh"
OUT="$TMP_ROOT/out"
ERR="$TMP_ROOT/err"

stage_home() {
  local dir=$1 allowlist=${2:-yes}
  mkdir -p "$dir/bin"
  cp "$ROOT/bin/fm-router-pretool-check.sh" "$dir/bin/"
  chmod +x "$dir/bin/fm-router-pretool-check.sh"
  if [ "$allowlist" = yes ]; then
    cp "$ROOT/bin/fm-router-pretool-allowlist.txt" "$dir/bin/"
  fi
  printf '%s\n' "$dir/bin/fm-router-pretool-check.sh"
}

# Build a Claude PreToolUse payload for one tool call.
payload_for() {  # <tool> <path-or-command> [cwd]
  local tool=$1 value=$2 cwd=${3:-$HOME_DIR}
  case "$tool" in
    Bash)
      jq -cn --arg t "$tool" --arg c "$value" --arg cwd "$cwd" \
        '{tool_name:$t,tool_input:{command:$c},cwd:$cwd}'
      ;;
    NotebookEdit)
      jq -cn --arg t "$tool" --arg p "$value" --arg cwd "$cwd" \
        '{tool_name:$t,tool_input:{notebook_path:$p},cwd:$cwd}'
      ;;
    *)
      jq -cn --arg t "$tool" --arg p "$value" --arg cwd "$cwd" \
        '{tool_name:$t,tool_input:{file_path:$p},cwd:$cwd}'
      ;;
  esac
}

# Run one hook invocation.  Router value "UNSET" leaves FM_ROUTER absent.
run_hook() {  # <router> <payload> [check] [home]
  local router=$1 payload=$2 check=${3:-$CHECK} home=${4:-$HOME_DIR} rc=0
  : > "$OUT"
  : > "$ERR"
  if [ "$router" = UNSET ]; then
    printf '%s' "$payload" | env -u FM_ROUTER -u FM_HOME CLAUDE_PROJECT_DIR="$home" \
      "$check" --claude > "$OUT" 2> "$ERR" || rc=$?
  else
    printf '%s' "$payload" | env -u FM_HOME FM_ROUTER="$router" CLAUDE_PROJECT_DIR="$home" \
      "$check" --claude > "$OUT" 2> "$ERR" || rc=$?
  fi
  return "$rc"
}

expect_allow() {  # <label> <tool> <value> [cwd]
  local label=$1 tool=$2 value=$3 cwd=${4:-$HOME_DIR} rc=0 payload
  payload=$(payload_for "$tool" "$value" "$cwd")
  run_hook 1 "$payload" || rc=$?
  [ "$rc" -eq 0 ] || fail "$label ($tool $value) must allow, got exit $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "$label ($tool $value) allow wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "$label ($tool $value) allow wrote stderr: $(cat "$ERR")"
}

expect_deny() {  # <label> <tool> <value> [cwd]
  local label=$1 tool=$2 value=$3 cwd=${4:-$HOME_DIR} rc=0 payload
  payload=$(payload_for "$tool" "$value" "$cwd")
  run_hook 1 "$payload" || rc=$?
  [ "$rc" -eq 2 ] || fail "$label ($tool $value) must deny with exit 2, got $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "$label ($tool $value) deny wrote stdout, which Claude ignores: $(cat "$OUT")"
  jq -e '.hookSpecificOutput.hookEventName == "PreToolUse"
    and .hookSpecificOutput.permissionDecision == "deny"
    and (.systemMessage | contains("[router-no-task-work]"))
    and (.systemMessage | contains("Dispatch a worker"))' "$ERR" >/dev/null 2>&1 \
    || fail "$label ($tool $value) deny omitted the rule or dispatch guidance: $(cat "$ERR")"
}

test_noop_without_router_env() {
  local noconfig rc payload value
  noconfig=$(stage_home "$TMP_ROOT/noconfig" no)
  for value in UNSET 0 yes true; do
    for tool in Edit Bash; do
      if [ "$tool" = Edit ]; then payload=$(payload_for Edit bin/fm-brief.sh); else payload=$(payload_for Bash 'rm -rf projects/demo'); fi
      rc=0
      run_hook "$value" "$payload" "$noconfig" "$HOME_DIR" || rc=$?
      [ "$rc" -eq 0 ] || fail "FM_ROUTER=$value $tool must be a silent no-op, got exit $rc: $(cat "$ERR")"
      [ ! -s "$OUT" ] || fail "FM_ROUTER=$value $tool no-op wrote stdout: $(cat "$OUT")"
      [ ! -s "$ERR" ] || fail "FM_ROUTER=$value $tool no-op wrote stderr or read config: $(cat "$ERR")"
    done
  done
  pass "the guard is a silent no-op for every session without FM_ROUTER=1"
}

test_edit_write_and_notebook_paths() {
  local path tool
  for path in \
    data/router/jobs/note.md data/router/closed/old.md data/plans/carryover.md \
    data/advisor-calls.md data/mistakes.md data/mistakes-index.md state/demo.status \
    config/claude-roles config/claude-roles.bak-20261217 config/claude-accounts \
    config/claude-orchestrator-account config/supervision-engine-account \
    config/supervision-host-off data/task-1/brief.md; do
    expect_allow "router-state path" Write "$path"
  done
  for tool in Edit Write NotebookEdit MultiEdit; do
    expect_allow "allowed tool write" "$tool" data/router/jobs/note.md
  done

  for path in bin/fm-brief.sh .agents/skills/router/SKILL.md docs/router-instructions.md \
    AGENTS.md projects/demo/README.md tests/fm-router-pretool-check.test.sh \
    /tmp/outside-router.txt data/backlog.md config/crew-dispatch.json; do
    expect_deny "blocked path" Edit "$path"
  done
  for tool in Write NotebookEdit MultiEdit; do
    expect_deny "blocked tool write" "$tool" projects/demo/file.txt
  done
  expect_deny "traversal escape" Write 'data/router/../backlog.md'
  expect_deny "relative path from home cwd" Bash 'rm README.md' "$HOME_DIR/projects/demo"
  expect_deny "relative path write from project cwd" Write 'README.md' "$HOME_DIR/projects/demo"
  pass "Edit, Write, NotebookEdit, and MultiEdit allow only the router state paths"
}

test_bash_writers() {
  local cmd
  ALLOWED_BASH=(
    'echo hi > data/router/jobs/note.md'
    "printf '%s\n' x >> data/advisor-calls.md"
    $'cat > data/plans/plan.md <<\'EOF\'\nline with > bin/not-a-write\nEOF'
    'echo hi | tee data/router/jobs/note.md'
    "sed -i 's/a/b/' data/router/jobs/note.md"
    'cp bin/fm-brief.sh data/plans/copy.md'
    'mv data/router/jobs/a.md data/router/jobs/b.md'
    'rm -f data/router/jobs/b.md'
    'touch data/task-1/evidence.txt'
    'mkdir -p data/task-1/sub'
    'chmod +x data/plans/check.sh'
    'echo hi 2>/dev/null > data/router/jobs/note.md'
    'bin/fm-tasks-axi.sh add foo'
    'bin/fm-tasks-axi.sh done foo'
    'cat bin/fm-brief.sh'
    'grep -n router AGENTS.md'
    'git status'
    'git -C projects/demo status'
    'ls projects/demo'
    'cd data/router && echo hi > jobs/c.md'
    'echo hi # > bin/not-a-write'
    'echo hi > data/task-1/brief.md'
  )
  for cmd in "${ALLOWED_BASH[@]}"; do
    expect_allow "allowed Bash write" Bash "$cmd"
  done

  DENIED_BASH=(
    'echo hi > bin/foo'
    'echo hi >> AGENTS.md'
    $'cat > projects/demo/file <<\'EOF\'\nhi\nEOF'
    'echo hi | tee data/backlog.md'
    'echo hi > data/backlog.md'
    "sed -i 's/a/b/' bin/fm-brief.sh"
    'cp data/router/jobs/a.md bin/foo'
    'mv projects/demo/a data/router/jobs/a'
    'rm -rf projects/demo'
    'rm data/backlog.md'
    'touch docs/new.md'
    'mkdir -p tests/newdir'
    'git commit -m fixture'
    'git checkout -b fixture'
    'git -C projects/demo checkout main'
    'cd projects/demo && echo hi > file'
    "bash -c 'rm -rf projects/demo'"
    'echo $(rm projects/demo/x)'
    'bin/fm-tasks-axi.sh add foo && rm -rf projects/demo'
    'echo hi 2>bin/err.txt'
    'dd if=/dev/zero of=bin/blob count=1'
    'find projects/demo -name x -delete'
    'echo hi | tee -a /tmp/router-out'
  )
  for cmd in "${DENIED_BASH[@]}"; do
    expect_deny "blocked Bash write" Bash "$cmd"
  done
  pass "Bash obvious writes are allowed only on router state and unknown helper commands stay allowed"
}

test_allowlist_file_controls_behavior() {
  local home check payload rc=0
  home="$TMP_ROOT/custom-allowlist"
  check=$(stage_home "$home")
  payload=$(payload_for Write custom/note.md "$home")
  rc=0
  run_hook 1 "$payload" "$check" "$home" || rc=$?
  [ "$rc" -eq 2 ] || fail "custom path must be denied before the allow-list names it, got $rc"
  printf '# custom test list\n\ncustom/\n' > "$home/bin/fm-router-pretool-allowlist.txt"
  rc=0
  run_hook 1 "$payload" "$check" "$home" || rc=$?
  [ "$rc" -eq 0 ] || fail "custom path must be allowed once the data file names it, got $rc: $(cat "$ERR")"
  payload=$(payload_for Write data/router/jobs/note.md "$home")
  rc=0
  run_hook 1 "$payload" "$check" "$home" || rc=$?
  [ "$rc" -eq 2 ] || fail "replacing the data file must remove hardcoded router state paths, got $rc"
  pass "the allow-list data file alone controls which router paths are allowed"
}

test_unreadable_or_empty_config_fails_open_visible() {
  local home check payload rc=0
  home="$TMP_ROOT/no-allowlist"
  check=$(stage_home "$home" no)
  payload=$(payload_for Write bin/fm-brief.sh "$home")
  rc=0
  run_hook 1 "$payload" "$check" "$home" || rc=$?
  [ "$rc" -eq 0 ] || fail "missing config must fail open, got exit $rc"
  [ ! -s "$OUT" ] || fail "missing config fail-open wrote stdout"
  grep -q '^warning: \[router-no-task-work\]' "$ERR" || fail "missing config warning was not visible: $(cat "$ERR")"
  grep -q 'unreadable' "$ERR" || fail "missing config warning did not say unreadable: $(cat "$ERR")"

  payload=$(payload_for Write data/router/jobs/note.md "$home")
  rc=0
  run_hook 1 "$payload" "$check" "$home" || rc=$?
  [ "$rc" -eq 0 ] || fail "missing config must never lock the router out of its own state, got exit $rc"
  grep -q 'unreadable' "$ERR" || fail "missing config must stay visibly fail-open on own-state writes: $(cat "$ERR")"

  printf '# only comments\n\n' > "$home/bin/fm-router-pretool-allowlist.txt"
  payload=$(payload_for Write bin/fm-brief.sh "$home")
  rc=0
  run_hook 1 "$payload" "$check" "$home" || rc=$?
  [ "$rc" -eq 0 ] || fail "empty config must fail open, got exit $rc"
  grep -q 'no usable entries' "$ERR" || fail "empty config must warn visibly: $(cat "$ERR")"

  rm -f "$home/bin/fm-router-pretool-allowlist.txt"
  mkdir -p "$home/bin/fm-router-pretool-allowlist.txt"
  rc=0
  run_hook 1 "$payload" "$check" "$home" || rc=$?
  [ "$rc" -eq 0 ] || fail "unreadable config directory must fail open, got exit $rc"
  grep -q 'unreadable' "$ERR" || fail "directory config warning did not say unreadable: $(cat "$ERR")"
  pass "a missing, empty, or unreadable allow-list warns visibly and fails open"
}

test_symlink_escape_is_denied() {
  local home check
  home="$TMP_ROOT/symlink-home"
  check=$(stage_home "$home")
  mkdir -p "$home/data/router/jobs" "$home/projects/demo"
  ln -s "$home/projects/demo" "$home/data/router/escape"
  expect_deny "symlink escape edit" Write "$home/data/router/escape/file.txt"
  expect_deny "symlink escape bash" Bash "echo hi > $home/data/router/escape/file.txt"
  pass "a symlink inside the allow-list cannot escape to a project path"
}

test_tracked_settings_registration() {
  local matches
  matches=$(jq -r '
    [.hooks.PreToolUse[]
      | select(.matcher == ".*")
      | .hooks[]
      | select(.command | contains("fm-router-pretool-check.sh"))
      | select(.command | contains("--claude"))
      | select(.command | contains("${GROK_AGENT:-}${GROK_HOOK_EVENT:-}"))]
    | length' "$ROOT/.claude/settings.json") \
    || fail "tracked .claude/settings.json could not be read"
  [ "$matches" -eq 1 ] || fail "expected one tracked Claude router guard registration, saw $matches"
  [ -r "$ROOT/bin/fm-router-pretool-allowlist.txt" ] || fail "tracked router allow-list data file is missing"
  pass "the router guard is registered once as the tracked Claude PreToolUse hook with its allow-list file"
}

test_noop_without_router_env
test_edit_write_and_notebook_paths
test_bash_writers
test_allowlist_file_controls_behavior
test_unreadable_or_empty_config_fails_open_visible
test_symlink_escape_is_denied
test_tracked_settings_registration
