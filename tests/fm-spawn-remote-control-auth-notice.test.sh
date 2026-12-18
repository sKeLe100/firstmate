#!/usr/bin/env bash
# tests/fm-spawn-remote-control-auth-notice.test.sh - the claude Remote Control
# eligibility preflight must parse the JSON `claude auth status` actually prints.
#
# With config/claude-remote-control on and a launch that resolves to the claude
# harness, fm-spawn.sh probes `claude auth status` and notices unless the
# reported auth method is claude.ai. The real CLI prints JSON by default, with
# the method under the "authMethod" key; a key=value parse of that JSON matched
# nothing and printed the false notice on every signed-in claude.ai account.
# These tests drive a real fm-spawn.sh against a mock claude on PATH that
# supplies the status shape, so the verdict is observed as behavior; no test
# reaches the real CLI, an account, or the network.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-rc-auth-notice)

make_case() {  # <name> <task-id>
  local name=$1 id=$2 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(fm_fakebin "$case_dir/fake")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
window_state=${BASH_SOURCE[0]}.window
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
  *pane_current_command*) printf '%s\n' "${FM_FAKE_PANE_CMD:-firstmate}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows)
    [ -z "${FM_FAKE_WINDOWS:-}" ] || printf '%s\n' "$FM_FAKE_WINDOWS"
    [ ! -f "$window_state" ] || cat "$window_state"
    exit 0 ;;
  new-window)
    previous=
    for arg in "$@"; do
      [ "$previous" != -n ] || printf '%s\n' "$arg" > "$window_state"
      previous=$arg
    done
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse
  # Mock `claude auth status`: the real CLI prints JSON by default and answers
  # the method under the "authMethod" key. The case fixture supplies the status
  # body and the exit code, so an unreachable status is observable too.
  cat > "$fakebin/claude" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = auth ] && [ "${2:-}" = status ]; then
  [ -z "${FM_FAKE_CLAUDE_AUTH_STATUS_FILE:-}" ] || cat "$FM_FAKE_CLAUDE_AUTH_STATUS_FILE"
  exit "${FM_FAKE_CLAUDE_AUTH_STATUS_RC:-0}"
fi
exit 0
SH
  chmod +x "$fakebin/claude"
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf 'claude\n' > "$home/config/crew-harness"
  printf 'on\n' > "$home/config/claude-remote-control"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  touch "$home/state/.last-watcher-beat"
  mkdir -p "$home/data/$id"
  printf '# Task\n## Captain'"'"'s intent\nbrief for %s\n\n## Firstmate spec\nExercise the Remote Control preflight.\n' "$id" > "$home/data/$id/brief.md"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin"
}

run_spawn() {  # <home> <proj> <wt> <fakebin> <id> [<auth-file>] [<auth-rc>]
  local home=$1 proj=$2 wt=$3 fakebin=$4 id=$5 auth_file=${6:-} auth_rc=${7:-0}
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$wt" TMUX="fake,1,0" \
    CLAUDE_CONFIG_DIR='' PATH="$fakebin:$PATH" \
    FM_MEMINFO_OVERRIDE="$home/meminfo" \
    FM_FAKE_CLAUDE_AUTH_STATUS_FILE="$auth_file" FM_FAKE_CLAUDE_AUTH_STATUS_RC="$auth_rc" \
    "$SPAWN" "$id" "$proj" --mode no-mistakes --yolo off 2>&1
}

read_case() {  # <record> -> sets CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR <<EOF2
$1
EOF2
}

test_claude_ai_status_raises_no_notice() {
  local rec id out status
  id="rc-notice-claudeai"
  rec=$(make_case claudeai "$id")
  read_case "$rec"
  # Pretty-printed JSON, the shape the real CLI prints: the method is a JSON
  # string under "authMethod", never a literal authMethod= pair.
  cat > "$CASE_DIR/auth-status.json" <<'JSON'
{
  "loggedIn": true,
  "authMethod": "claude.ai",
  "apiProvider": "firstParty",
  "subscriptionType": "max",
  "storedClaudeAiLogin": true
}
JSON
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$CASE_DIR/auth-status.json")
  status=$?
  expect_code 0 "$status" "a signed-in claude.ai account must launch: $out"
  assert_not_contains "$out" "does not report authMethod" \
    "a claude.ai login must not raise the false auth notice: $out"
  pass "fm-spawn.sh: a claude.ai auth method in the JSON status raises no Remote Control notice"
}
test_claude_ai_status_raises_no_notice

test_other_auth_method_notices_with_the_value() {
  local rec id out status
  id="rc-notice-other"
  rec=$(make_case other "$id")
  read_case "$rec"
  # Compact JSON carrying a different method: the notice must survive and name
  # the value actually reported, not fall back to 'none'.
  printf '{"loggedIn":true,"authMethod":"apiKey","subscriptionType":"pro"}\n' > "$CASE_DIR/auth-status.json"
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$CASE_DIR/auth-status.json")
  status=$?
  expect_code 0 "$status" "a non-claude.ai login must still launch: $out"
  assert_contains "$out" "got 'apiKey'" \
    "the notice must carry the reported method: $out"
  pass "fm-spawn.sh: a non-claude.ai auth method in the JSON status still notices with the value"
}
test_other_auth_method_notices_with_the_value

test_unreachable_status_keeps_the_none_notice() {
  local rec id out status
  id="rc-notice-unreachable"
  rec=$(make_case unreachable "$id")
  read_case "$rec"
  # The probe fails and prints nothing: an unknown status must keep noticing
  # as 'none', the pre-existing behavior for an unreachable probe.
  out=$(run_spawn "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" '' 1)
  status=$?
  expect_code 0 "$status" "an unreachable status must not block the launch: $out"
  assert_contains "$out" "got 'none'" \
    "an unreachable status must keep the none notice: $out"
  pass "fm-spawn.sh: an unreachable auth status keeps the 'none' notice"
}
test_unreachable_status_keeps_the_none_notice

printf '# all fm-spawn-remote-control-auth-notice tests passed\n'