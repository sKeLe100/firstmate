#!/usr/bin/env bash
# shellcheck disable=SC2016
# Behavior tests for the router-session no-task-work PreToolUse guard
# (bin/fm-router-pretool-check.sh and bin/fm-router-pretool-allowlist.conf).
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-router-pretool-check)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/bin" "$HOME_DIR/data/router/jobs" "$HOME_DIR/data/router/closed" \
  "$HOME_DIR/data/plans" "$HOME_DIR/data/task-1" "$HOME_DIR/data/extensions/packages" \
  "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/projects/demo" "$HOME_DIR/docs" \
  "$HOME_DIR/tests" "$HOME_DIR/.agents/skills/router"
cp "$ROOT/bin/fm-router-pretool-check.sh" "$ROOT/bin/fm-router-pretool-allowlist.conf" "$HOME_DIR/bin/"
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
    cp "$ROOT/bin/fm-router-pretool-allowlist.conf" "$dir/bin/"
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
    config/supervision-host-off data/task-1/brief.md \
    data/task-1/dispatch-evidence.md data/task-1/dispatch-resolution.json; do
    expect_allow "router-state path" Write "$path"
  done
  for tool in Edit Write NotebookEdit MultiEdit; do
    expect_allow "allowed tool write" "$tool" data/router/jobs/note.md
  done

  for path in bin/fm-brief.sh .agents/skills/router/SKILL.md docs/router-instructions.md \
    AGENTS.md projects/demo/README.md tests/fm-router-pretool-check.test.sh \
    /tmp/outside-router.txt data/backlog.md config/crew-dispatch.json \
    data/router/start-router-1.sh data/router/start-router-2.sh \
    data/router/router-settings.json data/router/router-settings-1.json \
    data/extensions/packages/router-extension.js data/task-1/report.md \
    data/task-1/analysis.md data/task-2/deliverable.txt; do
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
    'touch data/router/jobs/evidence.txt'
    'mkdir -p data/router/jobs/sub'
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
    'echo hi > data/task-1/dispatch-evidence.md'
    "printf '{}' > data/task-1/dispatch-resolution.json"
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
    'echo hi > data/router/start-router-1.sh'
    'echo hi > data/router/router-settings.json'
    'echo hi > data/extensions/packages/router-extension.js'
    'touch data/task-1/evidence.txt'
    'mkdir -p data/task-1/sub'
    'echo hi > data/task-1/report.md'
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
  printf '# custom test list\n\ncustom/\n' > "$home/bin/fm-router-pretool-allowlist.conf"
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

  printf '# only comments\n\n' > "$home/bin/fm-router-pretool-allowlist.conf"
  payload=$(payload_for Write bin/fm-brief.sh "$home")
  rc=0
  run_hook 1 "$payload" "$check" "$home" || rc=$?
  [ "$rc" -eq 0 ] || fail "empty config must fail open, got exit $rc"
  grep -q 'no usable entries' "$ERR" || fail "empty config must warn visibly: $(cat "$ERR")"

  rm -f "$home/bin/fm-router-pretool-allowlist.conf"
  mkdir -p "$home/bin/fm-router-pretool-allowlist.conf"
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
  local command home payload rc=0
  command=$(jq -r '
    [.hooks.PreToolUse[]
      | select(.matcher == ".*")
      | .hooks[]
      | select(.command | contains("fm-router-pretool-check.sh"))
      | .command]
    | if length == 1 then .[0] else empty end' "$ROOT/.claude/settings.json") \
    || fail "tracked .claude/settings.json could not be read"
  [ -n "$command" ] || fail "expected one tracked Claude router guard registration"
  [ -r "$ROOT/bin/fm-router-pretool-allowlist.conf" ] || fail "tracked router allow-list data file is missing"

  home="$TMP_ROOT/registered-home"
  stage_home "$home" >/dev/null
  mkdir -p "$home/data/router/jobs"

  payload=$(payload_for Write bin/foo "$home")
  rc=0
  printf '%s' "$payload" | env -u FM_HOME -u GROK_AGENT -u GROK_HOOK_EVENT \
    FM_ROUTER=1 CLAUDE_PROJECT_DIR="$home" sh -c "$command" >"$OUT" 2>"$ERR" || rc=$?
  [ "$rc" -eq 2 ] || fail "registered command must deny Write bin/foo with exit 2, got $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "registered command deny wrote stdout: $(cat "$OUT")"
  jq -e '.hookSpecificOutput.hookEventName == "PreToolUse"
    and .hookSpecificOutput.permissionDecision == "deny"
    and (.systemMessage | contains("[router-no-task-work]"))' "$ERR" >/dev/null 2>&1 \
    || fail "registered command omit the Claude deny JSON: $(cat "$ERR")"

  payload=$(payload_for Write data/router/jobs/x.md "$home")
  rc=0
  printf '%s' "$payload" | env -u FM_HOME -u GROK_AGENT -u GROK_HOOK_EVENT \
    FM_ROUTER=1 CLAUDE_PROJECT_DIR="$home" sh -c "$command" >"$OUT" 2>"$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "registered command must allow Write data/router/jobs/x.md, got $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "registered command allow wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "registered command allow wrote stderr: $(cat "$ERR")"

  payload=$(payload_for Write bin/foo "$home")
  rc=0
  printf '%s' "$payload" | env -u FM_HOME -u GROK_HOOK_EVENT \
    FM_ROUTER=1 GROK_AGENT=1 CLAUDE_PROJECT_DIR="$home" sh -c "$command" >"$OUT" 2>"$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "registered command must be inert under GROK_AGENT, got $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "registered command under GROK_AGENT wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "registered command under GROK_AGENT wrote stderr: $(cat "$ERR")"
  pass "the tracked registration denies router edits, allows router state, and stays inert under Grok"
}

test_worker_dispatch_clears_router_env_and_keeps_router_guard() {
  local case_dir home proj wt fakebin launchlog panelog task_id out status launch prefix
  local worker_probe seen
  case_dir="$TMP_ROOT/worker-router-leak"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  launchlog="$case_dir/launch.log"
  panelog="$case_dir/panel.log"
  worker_probe="$case_dir/worker-probe"
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake")
  fm_test_spawn_home "$home" codex
  fm_git_worktree "$proj" "$wt" "wt-router-leak"
  task_id="router-leak-x1"
  fm_test_spawn_brief "$home" "$task_id"
  : > "$launchlog"
  : > "$panelog"

  out=$(FM_ROUTER=1 FM_FAKE_LAUNCH_LOG="$launchlog" FM_FAKE_PANE_LOG="$panelog" \
    fm_test_run_spawn "$home" "$wt" "$fakebin" "$task_id" "$proj" \
      --mode no-mistakes --yolo off --model gpt-5 --effort medium)
  status=$?
  expect_code 0 "$status" "spawn from an FM_ROUTER=1 environment should succeed: $out"
  launch=$(cat "$launchlog")
  [ -n "$launch" ] || fail "spawn sent no launch command"

  mkdir -p "$wt/bin"
  cp "$ROOT/bin/fm-router-pretool-check.sh" "$ROOT/bin/fm-router-pretool-allowlist.conf" "$wt/bin/"
  chmod +x "$wt/bin/fm-router-pretool-check.sh"
  cat > "$fakebin/codex" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "${FM_ROUTER-unset}" > "$FM_TEST_WORKER_PROBE"
payload=$(jq -cn --arg p "$PWD/bin/worker-edit.txt" --arg cwd "$PWD" \
  '{tool_name:"Write",tool_input:{file_path:$p},cwd:$cwd}')
rc=0
printf '%s' "$payload" | env -u FM_HOME CLAUDE_PROJECT_DIR="$PWD" \
  "$PWD/bin/fm-router-pretool-check.sh" --claude >/dev/null 2>&1 || rc=$?
printf '%s\n' "$rc" >> "$FM_TEST_WORKER_PROBE"
if [ "$rc" -eq 0 ]; then
  : > "$PWD/bin/worker-edit.txt"
  printf 'edited\n' >> "$FM_TEST_WORKER_PROBE"
fi
SH
  chmod +x "$fakebin/codex"

  prefix=$(grep '^export ' "$panelog")
  seen=$(cd "$wt" && env -i HOME="$home/user-home" PATH="$fakebin:$PATH" TERM=xterm \
    TMUX=synthetic-pane FM_ROUTER=1 FM_TEST_WORKER_PROBE="$worker_probe" \
    /bin/sh -c "$prefix
$launch" 2>&1)
  status=$?
  expect_code 0 "$status" "the emitted launch should run as the pane would: $seen"
  [ "$(sed -n '1p' "$worker_probe")" = unset ] \
    || fail "worker inherited FM_ROUTER=$(sed -n '1p' "$worker_probe")"
  [ "$(sed -n '2p' "$worker_probe")" = 0 ] \
    || fail "worker edit in its own tree was denied (hook exit $(sed -n '2p' "$worker_probe"))"
  grep -qx edited "$worker_probe" || fail "worker did not complete its tree edit"
  [ -f "$wt/bin/worker-edit.txt" ] || fail "worker edit did not land in its own tree"

  expect_deny "router session stays guarded" Write bin/foo
  pass "a worker launched from an FM_ROUTER=1 router session clears FM_ROUTER and can edit its tree while the router stays guarded"
}

test_raw_launch_assignments_survive_fm_router_unset() {
  local case_dir home proj wt sm fakebin launchlog panelog probe claude_dir
  local task_id out status launch prefix seen
  case_dir="$TMP_ROOT/raw-launch-assignments"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  sm="$case_dir/secondmate-home"
  launchlog="$case_dir/launch.log"
  panelog="$case_dir/pane.log"
  probe="$case_dir/probe.out"
  claude_dir="$case_dir/claude-work"
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake")
  fm_test_spawn_home "$home" claude
  fm_git_worktree "$proj" "$wt" "wt-raw-assign"
  mkdir -p "$claude_dir"
  task_id="raw-config-x1"
  fm_test_spawn_brief "$home" "$task_id"
  : > "$launchlog"
  : > "$panelog"

  out=$(FM_ROUTER=1 FM_TEST_CLAUDE_CONFIG_DIR="$claude_dir" \
    FM_FAKE_LAUNCH_LOG="$launchlog" FM_FAKE_PANE_LOG="$panelog" \
    fm_test_run_spawn "$home" "$wt" "$fakebin" "$task_id" "$proj" \
      "claude --print raw" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "raw claude spawn with CLAUDE_CONFIG_DIR should succeed: $out"
  cat > "$fakebin/claude" <<'SH'
#!/usr/bin/env bash
printf '%s|%s\n' "${FM_ROUTER-unset}" "${CLAUDE_CONFIG_DIR-unset}" > "$FM_TEST_PROBE_OUT"
SH
  chmod +x "$fakebin/claude"
  launch=$(cat "$launchlog")
  [ -n "$launch" ] || fail "raw claude spawn sent no launch command"
  prefix=$(grep '^export ' "$panelog")
  seen=$(env -i HOME="$home/user-home" PATH="$fakebin:$PATH" TERM=xterm \
    TMUX=synthetic-pane FM_ROUTER=1 FM_TEST_PROBE_OUT="$probe" \
    /bin/sh -c "$prefix
$launch" 2>&1)
  status=$?
  expect_code 0 "$status" "raw claude launch failed to run: $seen"
  assert_equals "unset|$claude_dir" "$(cat "$probe")" \
    "raw claude worker must clear FM_ROUTER and keep its CLAUDE_CONFIG_DIR assignment"

  task_id="raw-mate-x1"
  fm_test_spawn_brief "$home" "$task_id"
  mkdir -p "$sm/bin" "$sm/data"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf '%s\n' "$task_id" > "$sm/.fm-secondmate-home"
  printf 'charter for %s\n' "$task_id" > "$sm/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
  git -C "$sm" init -q -b main
  : > "$launchlog"
  : > "$panelog"
  rm -f "$probe"
  cat > "$fakebin/claude" <<'SH'
#!/usr/bin/env bash
printf '%s|%s|%s|%s|%s\n' "${FM_ROUTER-unset}" "${FM_ROOT_OVERRIDE-unset}" \
  "${FM_STATE_OVERRIDE-unset}" "${FM_HOME-unset}" "${FM_SUPERVISION_MODEL-unset}" \
  > "$FM_TEST_PROBE_OUT"
SH
  chmod +x "$fakebin/claude"

  out=$(FM_ROUTER=1 FM_FAKE_LAUNCH_LOG="$launchlog" FM_FAKE_PANE_LOG="$panelog" \
    fm_test_run_spawn "$home" "$wt" "$fakebin" "$task_id" "$sm" \
      --secondmate "claude --print raw")
  status=$?
  expect_code 0 "$status" "raw secondmate claude spawn should succeed: $out"
  launch=$(cat "$launchlog")
  [ -n "$launch" ] || fail "raw secondmate spawn sent no launch command"
  prefix=$(grep '^export ' "$panelog")
  seen=$(env -i HOME="$home/user-home" PATH="$fakebin:$PATH" TERM=xterm \
    TMUX=synthetic-pane FM_ROUTER=1 FM_TEST_PROBE_OUT="$probe" \
    /bin/sh -c "$prefix
$launch" 2>&1)
  status=$?
  expect_code 0 "$status" "raw secondmate launch failed to run: $seen"
  assert_equals "unset|||$sm|autoarm" "$(cat "$probe")" \
    "raw secondmate worker must clear FM_ROUTER and keep its FM_* assignments"
  pass "raw launches keep CLAUDE_CONFIG_DIR and secondmate FM_* assignments while clearing FM_ROUTER"
}

make_router_env_tmux_stub() {
  local fakebin=$1
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=${FM_FAKE_TMUX_STATE:?}
cmd=${1:-}
shift || true
case "$cmd" in
  has-session)
    ses=firstmate
    while [ "$#" -gt 0 ]; do
      case "$1" in -t) ses=$2; shift 2 ;; *) shift ;; esac
    done
    [ -f "$D/session.$ses.present" ]
    ;;
  new-session)
    ses=firstmate
    while [ "$#" -gt 0 ]; do
      case "$1" in -s) ses=$2; shift 2 ;; *) shift ;; esac
    done
    if [ ! -f "$D/server.router" ]; then
      printf '%s\n' "${FM_ROUTER-unset}" > "$D/server.router"
    fi
    cp "$D/server.router" "$D/session.$ses.router"
    : > "$D/session.$ses.present"
    ;;
  set-environment)
    global=0
    ses=firstmate
    unsetvar=0
    name=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -g) global=1; shift ;;
        -u) unsetvar=1; shift ;;
        -t) ses=$2; shift 2 ;;
        *) name=$1; shift ;;
      esac
    done
    if [ "$name" = FM_ROUTER ] && [ "$unsetvar" = 1 ]; then
      if [ "$global" = 1 ]; then
        printf 'unset\n' > "$D/server.router"
      else
        printf 'unset\n' > "$D/session.$ses.router"
      fi
    fi
    ;;
  list-windows) : ;;
  new-window)
    ses=firstmate
    while [ "$#" -gt 0 ]; do
      case "$1" in -t) ses=${2%:}; shift 2 ;; *) shift ;; esac
    done
    printf 'server=%s session=%s\n' \
      "$(cat "$D/server.router" 2>/dev/null || printf unset)" \
      "$(cat "$D/session.$ses.router" 2>/dev/null || printf unset)" > "$D/window.router"
    printf '@1\n'
    ;;
  set-window-option) : ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
}

run_tmux_router_case() {
  local name=$1 preseed=$2 case_dir state fakebin
  case_dir="$TMP_ROOT/tmux-router-$name"
  state="$case_dir/state"
  mkdir -p "$case_dir/home/config" "$state"
  fakebin=$(fm_fakebin "$case_dir/fake")
  make_router_env_tmux_stub "$fakebin"
  if [ "$preseed" = yes ]; then
    printf '1\n' > "$state/server.router"
    printf '1\n' > "$state/session.firstmate.router"
    : > "$state/session.firstmate.present"
  fi
  env -u TMUX -u TMUX_PANE FM_ROUTER=1 FM_FAKE_TMUX_STATE="$state" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/home" \
    FM_CONFIG_OVERRIDE="$case_dir/home/config" PATH="$fakebin:$PATH" \
    bash -c '
      . "$1/bin/fm-backend.sh"
      fm_backend_source tmux || exit 20
      [ "$(fm_backend_tmux_container_ensure)" = firstmate ] || exit 21
      fm_backend_tmux_create_task firstmate fm-worker "$2" >/dev/null || exit 22
      [ "$FM_ROUTER" = 1 ] || exit 23
    ' _ "$ROOT" "$case_dir" || fail "tmux backend scenario '$name' failed"
  [ "$(cat "$state/window.router")" = "server=unset session=unset" ] \
    || fail "tmux backend scenario '$name' leaked FM_ROUTER into the worker window: $(cat "$state/window.router")"
}

test_tmux_backend_clears_router_env_for_workers() {
  run_tmux_router_case fresh no
  run_tmux_router_case existing yes
  pass "the tmux backend keeps FM_ROUTER out of shared-server and new-task windows while the router session keeps it"
}

test_noop_without_router_env
test_edit_write_and_notebook_paths
test_bash_writers
test_allowlist_file_controls_behavior
test_unreadable_or_empty_config_fails_open_visible
test_symlink_escape_is_denied
test_tracked_settings_registration
test_worker_dispatch_clears_router_env_and_keeps_router_guard
test_raw_launch_assignments_survive_fm_router_unset
test_tmux_backend_clears_router_env_for_workers
