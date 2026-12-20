#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016
# Behavior tests for the secret-output guard (docs/secret-output-guard.md).
#
# The fixture plants obviously fake secrets in temporary files, then proves
# command lines with literals are refused and tool output is redacted without
# any fake value appearing in logs or test output. It also drives the Claude
# hook transport (including PostToolUseFailure), the OpenCode plugin in its
# 1.x and 2.x shapes, the worker wiring written by bin/fm-spawn.sh, and the
# ordinary inputs that must stay allowed.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

fm_git_identity fmtest fmtest@example.invalid
TMP_ROOT=$(fm_test_tmproot fm-secret-guard)

SCANNER="$ROOT/bin/fm-secret-guard.py"
HOOK="$ROOT/bin/fm-secret-guard-hook.sh"
PLUGIN="$ROOT/.opencode/plugins/fm-secret-guard.js"
CONFIG_DIR="$TMP_ROOT/config"
FIXTURE="$TMP_ROOT/fixture"
mkdir -p "$CONFIG_DIR" "$FIXTURE/secrets-dir"

FAKE_FILE_SECRET='FAKE_FILE_SECRET_6a5b4c3d2e1f00998877'
FAKE_DIR_SECRET='FAKE_DIR_SECRET_11223344556677889900'
FAKE_PATTERN_A='hak_FAKEpatternA9b8c7d6e5f4'
FAKE_PATTERN_B='sk-FAKEpatternB1a2b3c4d5e6'
FAKE_HEADER_VALUE='FAKE_HEADER_VALUE_00112233445566778899'
FAKE_KV_VALUE='FAKE_KV_VALUE_00998877665544332211'
FAKE_JSON_VALUE='ya29.FAKEjsonToken0123456789abcdefXYZ'
FAKE_LONG_TOKEN='FAKEbase64urlToken0123456789abcdefXYZ'
FAKE_FAILURE_VALUE='FAKE_FAILURE_ERROR_7766554433221100'
SKIP_CONFIG_VALUE='skippedconfigsecretvalue'
SKIP_HOSTS_VALUE='skippedknownhostsecretvalue'
SKIP_PUB_VALUE='skippedpublickeysecretvalue'
WORKTREE_PATH='/home/sean_/.treehouse/firstmate-0c6912/7/firstmate'
COMMIT_SHA='7ecde5d822eeb3f1c9b4dbfb662a569ff2dfc776'

printf '%s\n' "$FAKE_FILE_SECRET" > "$FIXTURE/secret.txt"
printf '%s\n' "$FAKE_DIR_SECRET" > "$FIXTURE/secrets-dir/pair.txt"
printf '%s\n' "$SKIP_CONFIG_VALUE" > "$FIXTURE/secrets-dir/config"
printf '%s\n' "$SKIP_HOSTS_VALUE" > "$FIXTURE/secrets-dir/known_hosts"
printf '%s\n' "$SKIP_PUB_VALUE" > "$FIXTURE/secrets-dir/id.pub"
printf '%s\n' "$FIXTURE/secret.txt" "$FIXTURE/secrets-dir" > "$CONFIG_DIR/secret-guard-sources"

must_not_contain() {  # <needle> <file> <message>
  ! grep -F -- "$1" "$2" >/dev/null 2>&1 || fail "$3"
}

must_contain() {  # <needle> <file> <message>
  grep -F -- "$1" "$2" >/dev/null 2>&1 || fail "$3"
}

run_check() {  # <command> <out> <err>
  printf '%s' "$1" | FM_CONFIG_OVERRIDE="$CONFIG_DIR" \
    python3 "$SCANNER" check-command > "$2" 2> "$3"
}

test_scanner_redacts_known_and_pattern_secrets() {
  local input="$FIXTURE/redact.in" out="$FIXTURE/redact.out" err="$FIXTURE/redact.err"
  {
    printf 'known=%s dir=%s\n' "$FAKE_FILE_SECRET" "$FAKE_DIR_SECRET"
    printf 'Authorization: Bearer %s\n' "$FAKE_HEADER_VALUE"
    printf 'X-Api-Key: %s\n' "$FAKE_HEADER_VALUE"
    printf 'OPENAI_API_KEY=%s\n' "$FAKE_KV_VALUE"
    printf '"access_token":"%s"\n' "$FAKE_JSON_VALUE"
    printf 'prefix=%s other=%s\n' "$FAKE_PATTERN_A" "$FAKE_PATTERN_B"
    printf 'api key %s\n' "$FAKE_LONG_TOKEN"
    printf 'skipped=%s %s %s\n' "$SKIP_CONFIG_VALUE" "$SKIP_HOSTS_VALUE" "$SKIP_PUB_VALUE"
  } > "$input"
  FM_CONFIG_OVERRIDE="$CONFIG_DIR" python3 "$SCANNER" redact \
    < "$input" > "$out" 2> "$err"
  expect_code 0 $? "scanner redact should succeed"
  assert_grep '[REDACTED:secret]' "$out" "scanner redact did not emit a redaction marker"
  must_not_contain "$FAKE_FILE_SECRET" "$out" "file secret remained in redacted output"
  must_not_contain "$FAKE_DIR_SECRET" "$out" "directory secret remained in redacted output"
  must_not_contain "$FAKE_HEADER_VALUE" "$out" "header secret remained in redacted output"
  must_not_contain "$FAKE_KV_VALUE" "$out" "key=value secret remained in redacted output"
  must_not_contain "$FAKE_JSON_VALUE" "$out" "JSON token remained in redacted output"
  must_not_contain "$FAKE_PATTERN_A" "$out" "hak_ pattern remained in redacted output"
  must_not_contain "$FAKE_PATTERN_B" "$out" "sk- pattern remained in redacted output"
  must_not_contain "$FAKE_LONG_TOKEN" "$out" "long token remained in redacted output"
  must_contain "$SKIP_CONFIG_VALUE" "$out" "directory source did not skip config"
  must_contain "$SKIP_HOSTS_VALUE" "$out" "directory source did not skip known_hosts"
  must_contain "$SKIP_PUB_VALUE" "$out" "directory source did not skip *.pub"
  [ ! -s "$err" ] || fail "scanner redact wrote unexpected diagnostics"
  pass "scanner redacts known file/directory secrets and credential-shaped tokens"
}

test_fm_home_config_and_inheritance() {
  local home="$TMP_ROOT/home" out="$FIXTURE/home-redact.out" err="$FIXTURE/home-redact.err"
  mkdir -p "$home/config"
  printf '%s\n' "$FIXTURE/secret.txt" > "$home/config/secret-guard-sources"
  printf 'known=%s\n' "$FAKE_FILE_SECRET" | \
    env -u FM_CONFIG_OVERRIDE FM_HOME="$home" python3 "$SCANNER" redact \
      > "$out" 2> "$err"
  expect_code 0 $? "scanner redact with FM_HOME should succeed"
  must_not_contain "$FAKE_FILE_SECRET" "$out" "FM_HOME config secret remained in output"
  assert_grep '[REDACTED:secret]' "$out" "FM_HOME config did not redact"
  if ! ( FM_INHERITABLE_CONFIG=; . "$ROOT/bin/fm-config-inherit-lib.sh"; \
      fm_config_inherit_items | grep -qx 'config/secret-guard-sources' ); then
    fail "config/secret-guard-sources must be in FM_INHERITABLE_CONFIG"
  fi
  pass "scanner reads FM_HOME config and secret-guard-sources is inheritable"
}

test_allowed_inputs_are_not_redacted_or_refused() {
  local input="$FIXTURE/allowed.in" out="$FIXTURE/allowed.out" err="$FIXTURE/allowed.err"
  local cmd check_out="$FIXTURE/check.out" check_err="$FIXTURE/check.err"
  {
    printf 'path=%s/tests/fm-secret-guard.test.sh\n' "$WORKTREE_PATH"
    printf '{"authentication": "disabled"}\n'
    printf '{"x-api-key": "required"}\n'
    printf 'token %s\n' "$COMMIT_SHA"
    printf 'echo $MAX_TOKENS\n'
  } > "$input"
  FM_CONFIG_OVERRIDE="$CONFIG_DIR" python3 "$SCANNER" redact \
    < "$input" > "$out" 2> "$err"
  expect_code 0 $? "scanner redact on allowed input should succeed"
  cmp -s "$input" "$out" || fail "allowed input was redacted"
  [ ! -s "$err" ] || fail "scanner redact on allowed input wrote diagnostics"

  for cmd in \
    "cat $WORKTREE_PATH/tests/fm-secret-guard.test.sh" \
    "ls $WORKTREE_PATH/bin/fm-secret-guard.py" \
    "git log --grep token" \
    "git log --grep token $COMMIT_SHA" \
    "git show $COMMIT_SHA" \
    'grep -rn '\''"authentication": "disabled"'\'' src' \
    "cat .git/config" \
    'echo $MAX_TOKENS' \
    "cat $FIXTURE/secret.txt" \
    'echo "$DEMO_API_KEY"'; do
    run_check "$cmd" "$check_out" "$check_err"
    expect_code 0 $? "allowed command was refused"
    [ ! -s "$check_out" ] || fail "allowed command check wrote to stdout"
    [ ! -s "$check_err" ] || fail "allowed command check wrote to stderr"
  done
  pass "ordinary worktree paths, grep token, commit SHAs, authentication disabled, .git/config, and MAX_TOKENS stay allowed"
}

test_command_check_refuses_literal_secret_and_credential_shape() {
  local out="$FIXTURE/check.out" err="$FIXTURE/check.err"
  local cmd

  cmd="echo $FAKE_FILE_SECRET"
  run_check "$cmd" "$out" "$err"
  expect_code 2 $? "literal known secret in a command must be refused"
  assert_grep 'known-secret' "$err" "known-secret refusal must name its rule"
  [ ! -s "$out" ] || fail "denied command check wrote to stdout"
  must_not_contain "$FAKE_FILE_SECRET" "$out" "known-secret denial leaked on stdout"
  must_not_contain "$FAKE_FILE_SECRET" "$err" "known-secret denial leaked on stderr"

  cmd="echo Authorization: Bearer $FAKE_HEADER_VALUE"
  run_check "$cmd" "$out" "$err"
  expect_code 2 $? "credential-shaped header in a command must be refused"
  assert_grep 'secret-pattern' "$err" "secret-pattern refusal must name its rule"
  [ ! -s "$out" ] || fail "pattern denial wrote to stdout"
  must_not_contain "$FAKE_HEADER_VALUE" "$out" "pattern denial leaked the fake value on stdout"
  must_not_contain "$FAKE_HEADER_VALUE" "$err" "pattern denial leaked the fake value on stderr"
  pass "command check refuses a literal known secret or credential-shaped token"
}

test_claude_hooks_refuse_and_redact() {
  local pre_in="$FIXTURE/pre.json" pre_out="$FIXTURE/pre.out" pre_err="$FIXTURE/pre.err"
  local post_in="$FIXTURE/post.json" post_out="$FIXTURE/post.out" post_err="$FIXTURE/post.err"
  local fail_in="$FIXTURE/fail.json" fail_out="$FIXTURE/fail.out" fail_err="$FIXTURE/fail.err"
  local ok_in="$FIXTURE/ok.json" ok_out="$FIXTURE/ok.out" ok_err="$FIXTURE/ok.err"
  local unchanged_in="$FIXTURE/unchanged.json" unchanged_out="$FIXTURE/unchanged.out"

  jq -cn --arg cmd "echo $FAKE_FILE_SECRET" \
    '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$cmd}}' > "$pre_in"
  FM_CONFIG_OVERRIDE="$CONFIG_DIR" "$HOOK" pre \
    < "$pre_in" > "$pre_out" 2> "$pre_err"
  expect_code 2 $? "PreToolUse must refuse a literal known secret"
  [ ! -s "$pre_out" ] || fail "PreToolUse deny must leave stdout empty"
  assert_grep '"permissionDecision":"deny"' "$pre_err" "PreToolUse must emit the deny decision"
  assert_grep 'known-secret' "$pre_err" "PreToolUse deny must carry the refusing rule"
  must_not_contain "$FAKE_FILE_SECRET" "$pre_out" "PreToolUse stdout leaked the fake secret"
  must_not_contain "$FAKE_FILE_SECRET" "$pre_err" "PreToolUse stderr leaked the fake secret"

  jq -cn --arg cmd "cat .git/config" \
    '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$cmd}}' > "$ok_in"
  FM_CONFIG_OVERRIDE="$CONFIG_DIR" "$HOOK" pre \
    < "$ok_in" > "$ok_out" 2> "$ok_err"
  expect_code 0 $? "PreToolUse must allow cat .git/config"
  [ ! -s "$ok_out" ] || fail "allowed PreToolUse wrote stdout"
  [ ! -s "$ok_err" ] || fail "allowed PreToolUse wrote stderr"

  jq -cn --arg out "token=$FAKE_FILE_SECRET" --arg err "Authorization: Bearer $FAKE_HEADER_VALUE" \
    '{hook_event_name:"PostToolUse",tool_name:"Bash",tool_response:{stdout:$out,stderr:$err,interrupted:false,isImage:false}}' > "$post_in"
  FM_CONFIG_OVERRIDE="$CONFIG_DIR" "$HOOK" post \
    < "$post_in" > "$post_out" 2> "$post_err"
  expect_code 0 $? "PostToolUse hook should succeed"
  jq -e '.hookSpecificOutput.hookEventName == "PostToolUse"' "$post_out" >/dev/null \
    || fail "PostToolUse hook did not return a PostToolUse replacement"
  jq -e '.hookSpecificOutput.updatedToolOutput.interrupted == false and .hookSpecificOutput.updatedToolOutput.isImage == false' "$post_out" >/dev/null \
    || fail "PostToolUse replacement did not preserve the Bash output shape"
  assert_grep '[REDACTED:secret]' "$post_out" "PostToolUse replacement lacked redaction markers"
  must_not_contain "$FAKE_FILE_SECRET" "$post_out" "PostToolUse output leaked the fake file secret"
  must_not_contain "$FAKE_HEADER_VALUE" "$post_out" "PostToolUse output leaked the fake header value"
  [ ! -s "$post_err" ] || fail "PostToolUse hook wrote unexpected diagnostics"

  jq -cn --arg err "Exit code 1\nAuthorization: Bearer $FAKE_FAILURE_VALUE" \
    '{hook_event_name:"PostToolUseFailure",tool_name:"Bash",tool_input:{command:"run"},error:$err,is_interrupt:false}' > "$fail_in"
  FM_CONFIG_OVERRIDE="$CONFIG_DIR" "$HOOK" failure \
    < "$fail_in" > "$fail_out" 2> "$fail_err"
  expect_code 0 $? "PostToolUseFailure hook should succeed"
  jq -e '.hookSpecificOutput.hookEventName == "PostToolUseFailure" and (.hookSpecificOutput.updatedToolOutput | type) == "string"' "$fail_out" >/dev/null \
    || fail "PostToolUseFailure hook did not return a string replacement"
  assert_grep '[REDACTED:secret]' "$fail_out" "PostToolUseFailure replacement lacked a redaction marker"
  must_not_contain "$FAKE_FAILURE_VALUE" "$fail_out" "PostToolUseFailure leaked the fake error value"
  [ ! -s "$fail_err" ] || fail "PostToolUseFailure hook wrote unexpected diagnostics"

  jq -cn '{hook_event_name:"PostToolUse",tool_name:"Bash",tool_response:{stdout:"nothing secret",stderr:"",interrupted:false,isImage:false}}' > "$unchanged_in"
  FM_CONFIG_OVERRIDE="$CONFIG_DIR" "$HOOK" post \
    < "$unchanged_in" > "$unchanged_out" 2>/dev/null
  expect_code 0 $? "unchanged PostToolUse payload should succeed"
  [ ! -s "$unchanged_out" ] || fail "unchanged PostToolUse output should stay empty"

  jq -cn '{hook_event_name:"PostToolUseFailure",tool_name:"Bash",error:"Exit code 1\nplain failure"}' > "$unchanged_in"
  FM_CONFIG_OVERRIDE="$CONFIG_DIR" "$HOOK" failure \
    < "$unchanged_in" > "$unchanged_out" 2>/dev/null
  expect_code 0 $? "unchanged PostToolUseFailure payload should succeed"
  [ ! -s "$unchanged_out" ] || fail "unchanged PostToolUseFailure output should stay empty"
  pass "Claude hooks refuse literal secrets and redact PostToolUse and PostToolUseFailure output"
}

test_tracked_claude_hooks_registered() {
  jq -e '.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[] | select(.command | contains("fm-secret-guard-hook.sh pre"))' \
    "$ROOT/.claude/settings.json" >/dev/null || fail "tracked settings lack the PreToolUse hook"
  jq -e '.hooks.PostToolUse[] | select(.matcher == ".*") | .hooks[] | select(.command | contains("fm-secret-guard-hook.sh post"))' \
    "$ROOT/.claude/settings.json" >/dev/null || fail "tracked settings lack the PostToolUse hook"
  jq -e '.hooks.PostToolUseFailure[] | select(.matcher == ".*") | .hooks[] | select(.command | contains("fm-secret-guard-hook.sh failure"))' \
    "$ROOT/.claude/settings.json" >/dev/null || fail "tracked settings lack the PostToolUseFailure hook"
  pass "tracked Claude settings register PreToolUse, PostToolUse, and PostToolUseFailure"
}

test_opencode_plugin_blocks_and_redacts() {
  local js="$FIXTURE/plugin-test.mjs" out="$FIXTURE/plugin.out" err="$FIXTURE/plugin.err"
  cat > "$js" <<'JS'
import { readFile } from "node:fs/promises";
import { pathToFileURL } from "node:url";

const plugin = await import(pathToFileURL(process.env.PLUGIN_PATH).href);
const secret = (await readFile(process.env.SECRET_FILE, "utf8")).trim();
const header = process.env.HEADER_VALUE;
const sha = process.env.COMMIT_SHA;
const fail = (message) => { throw new Error(message); };

const hooks = await plugin.FmSecretGuard();
let blocked = false;
try {
  await hooks["tool.execute.before"]({ tool: "bash" }, { args: { command: `echo Authorization: Bearer ${header}` } });
} catch (error) {
  blocked = String(error.message).includes("secret-pattern");
}
if (!blocked) fail("opencode 1.x before hook did not refuse the credential literal");
for (const command of [
  "cat .git/config",
  `git log --grep token ${sha}`,
  "cat /home/sean_/.treehouse/firstmate-0c6912/7/firstmate/tests/fm-secret-guard.test.sh",
  "echo $MAX_TOKENS",
]) {
  try {
    await hooks["tool.execute.before"]({ tool: "bash" }, { args: { command } });
  } catch {
    fail("opencode 1.x before hook refused an ordinary command");
  }
}
const v1Output = {
  title: "tool result",
  output: `token=${secret}`,
  metadata: { header: `Authorization: Bearer ${header}` },
};
await hooks["tool.execute.after"]({ tool: "bash" }, v1Output);
if (JSON.stringify(v1Output).includes(secret)) fail("opencode 1.x after hook leaked the secret");
if (JSON.stringify(v1Output).includes(header)) fail("opencode 1.x after hook leaked the header");
if (!JSON.stringify(v1Output).includes("[REDACTED:secret]")) fail("opencode 1.x after hook did not redact");

const callbacks = {};
const ctx = { tool: { hook(name, callback) { callbacks[name] = callback; } } };
plugin.default.setup(ctx);
let v2Blocked = false;
try {
  await callbacks["execute.before"]({ tool: "shell", input: { command: `echo Authorization: Bearer ${header}` } });
} catch (error) {
  v2Blocked = String(error.message).includes("secret-pattern");
}
if (!v2Blocked) fail("opencode 2.x before hook did not refuse the credential literal");
await callbacks["execute.before"]({ tool: "shell", input: { command: "cat .git/config" } });
const v2Event = {
  tool: "shell",
  status: "completed",
  result: { output: `key=${secret}`, metadata: { note: `Bearer ${header}` } },
};
await callbacks["execute.after"](v2Event);
if (JSON.stringify(v2Event.result).includes(secret)) fail("opencode 2.x after hook leaked the secret");
if (JSON.stringify(v2Event.result).includes(header)) fail("opencode 2.x after hook leaked the header");
if (!JSON.stringify(v2Event.result).includes("[REDACTED:secret]")) fail("opencode 2.x after hook did not redact");
const v2Error = { tool: "shell", status: "error", error: `failed with Authorization: Bearer ${header}` };
await callbacks["execute.after"](v2Error);
if (String(v2Error.error).includes(header)) fail("opencode 2.x error redaction leaked the header");
if (!String(v2Error.error).includes("[REDACTED:secret]")) fail("opencode 2.x error redaction did not redact");
console.log("plugin-ok");
JS
  PLUGIN_PATH="$PLUGIN" SECRET_FILE="$FIXTURE/secret.txt" \
    HEADER_VALUE="$FAKE_HEADER_VALUE" COMMIT_SHA="$COMMIT_SHA" \
    FM_CONFIG_OVERRIDE="$CONFIG_DIR" \
    node "$js" > "$out" 2> "$err"
  expect_code 0 $? "OpenCode plugin drive failed: $err"
  assert_grep 'plugin-ok' "$out" "OpenCode plugin did not complete its checks"
  must_not_contain "$FAKE_FILE_SECRET" "$out" "OpenCode plugin output leaked the fake secret"
  must_not_contain "$FAKE_HEADER_VALUE" "$out" "OpenCode plugin output leaked the fake header"
  must_not_contain "$FAKE_FILE_SECRET" "$err" "OpenCode plugin diagnostics leaked the fake secret"
  pass "OpenCode 1.x and 2.x plugin hooks refuse credential literals and redact results and errors"
}

make_worker_case() {  # <name> <harness> <id>
  local name=$1 harness=$2 id=$3 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(make_spawn_fakebin "$case_dir/fake" opencode claude grok)
  fm_test_spawn_home "$home" "$harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_test_spawn_brief "$home" "$id"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin"
}

test_spawn_wires_secret_guard_for_workers() {
  local rec case_dir home proj wt fakebin id out plugin js="$FIXTURE/worker-plugin-test.mjs" wout="$FIXTURE/worker-plugin.out" werr="$FIXTURE/worker-plugin.err"
  local settings hook_cmd payload pout perr fail_payload fail_out fail_err

  rec=$(make_worker_case worker-oc opencode secret-oc-1)
  IFS='|' read -r case_dir home proj wt fakebin <<< "$rec"
  cat > "$fakebin/opencode" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then printf '%s\n' 1.18.32; fi
exit 0
SH
  chmod +x "$fakebin/opencode"
  out=$(GROK_HOME="$home/grok-home" fm_test_run_spawn "$home" "$wt" "$fakebin" secret-oc-1 "$proj" --mode no-mistakes --yolo off)
  expect_code 0 $? "opencode worker spawn should succeed: $out"
  plugin="$wt/.opencode/plugins/fm-worker-secret-guard.js"
  assert_present "$plugin" "opencode worker did not get the secret guard plugin"

  cat > "$js" <<'JS'
import { readFile } from "node:fs/promises";
import { pathToFileURL } from "node:url";
const plugin = await import(pathToFileURL(process.env.PLUGIN_PATH).href);
const secret = (await readFile(process.env.SECRET_FILE, "utf8")).trim();
const hooks = await plugin.FmSecretGuard();
let blocked = false;
try {
  await hooks["tool.execute.before"]({ tool: "bash" }, { args: { command: `echo ${secret}` } });
} catch (error) {
  blocked = String(error.message).includes("known-secret");
}
if (!blocked) throw new Error("worker plugin before hook did not refuse");
const output = { title: "worker", output: `token=${secret}`, metadata: {} };
await hooks["tool.execute.after"]({ tool: "bash" }, output);
if (JSON.stringify(output).includes(secret)) throw new Error("worker plugin after hook leaked the secret");
if (!JSON.stringify(output).includes("[REDACTED:secret]")) throw new Error("worker plugin after hook did not redact");
console.log("worker-plugin-ok");
JS
  PLUGIN_PATH="$plugin" SECRET_FILE="$FIXTURE/secret.txt" \
    FM_CONFIG_OVERRIDE="$CONFIG_DIR" \
    node "$js" > "$wout" 2> "$werr"
  expect_code 0 $? "generated OpenCode worker plugin drive failed: $werr"
  assert_grep 'worker-plugin-ok' "$wout" "generated OpenCode worker plugin did not finish its checks"
  must_not_contain "$FAKE_FILE_SECRET" "$wout" "worker plugin output leaked the fake secret"
  must_not_contain "$FAKE_FILE_SECRET" "$werr" "worker plugin diagnostics leaked the fake secret"

  rec=$(make_worker_case worker-claude claude secret-cl-1)
  IFS='|' read -r case_dir home proj wt fakebin <<< "$rec"
  out=$(GROK_HOME="$home/grok-home" fm_test_run_spawn "$home" "$wt" "$fakebin" secret-cl-1 "$proj" --mode no-mistakes --yolo off)
  expect_code 0 $? "claude worker spawn should succeed: $out"
  settings="$wt/.claude/settings.local.json"
  assert_present "$settings" "claude worker did not get local settings hooks"
  jq -e '.hooks.PreToolUse[0].matcher == "Bash" and (.hooks.PreToolUse[0].hooks[0].command | contains("fm-secret-guard-hook.sh") and endswith(" pre"))' "$settings" >/dev/null \
    || fail "claude worker settings lack the secret guard PreToolUse hook"
  jq -e '.hooks.PostToolUse[0].matcher == ".*" and (.hooks.PostToolUse[0].hooks[0].command | contains("fm-secret-guard-hook.sh") and endswith(" post"))' "$settings" >/dev/null \
    || fail "claude worker settings lack the secret guard PostToolUse hook"
  jq -e '.hooks.PostToolUseFailure[0].matcher == ".*" and (.hooks.PostToolUseFailure[0].hooks[0].command | contains("fm-secret-guard-hook.sh") and endswith(" failure"))' "$settings" >/dev/null \
    || fail "claude worker settings lack the secret guard PostToolUseFailure hook"

  hook_cmd=$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$settings")
  payload="$FIXTURE/worker-pre.json"
  jq -cn --arg cmd "echo $FAKE_FILE_SECRET" \
    '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$cmd}}' > "$payload"
  pout="$FIXTURE/worker-pre.out"; perr="$FIXTURE/worker-pre.err"
  FM_CONFIG_OVERRIDE="$CONFIG_DIR" sh -c "$hook_cmd" < "$payload" > "$pout" 2> "$perr"
  expect_code 2 $? "generated Claude worker PreToolUse hook must refuse the literal secret"
  assert_grep 'known-secret' "$perr" "generated Claude worker hook did not name the refusing rule"
  must_not_contain "$FAKE_FILE_SECRET" "$perr" "generated Claude worker hook leaked the fake secret"

  fail_payload="$FIXTURE/worker-fail.json"
  jq -cn --arg err "Exit code 1\nAuthorization: Bearer $FAKE_FAILURE_VALUE" \
    '{hook_event_name:"PostToolUseFailure",tool_name:"Bash",error:$err}' > "$fail_payload"
  fail_out="$FIXTURE/worker-fail.out"; fail_err="$FIXTURE/worker-fail.err"
  hook_cmd=$(jq -r '.hooks.PostToolUseFailure[0].hooks[0].command' "$settings")
  FM_CONFIG_OVERRIDE="$CONFIG_DIR" sh -c "$hook_cmd" < "$fail_payload" > "$fail_out" 2> "$fail_err"
  expect_code 0 $? "generated Claude worker PostToolUseFailure hook should succeed"
  assert_grep '[REDACTED:secret]' "$fail_out" "generated worker failure hook did not redact"
  must_not_contain "$FAKE_FAILURE_VALUE" "$fail_out" "generated worker failure hook leaked the fake value"
  pass "spawn gives opencode and claude workers the secret-output guard hooks"
}

test_scanner_redacts_known_and_pattern_secrets
test_fm_home_config_and_inheritance
test_allowed_inputs_are_not_redacted_or_refused
test_command_check_refuses_literal_secret_and_credential_shape
test_claude_hooks_refuse_and_redact
test_tracked_claude_hooks_registered
test_opencode_plugin_blocks_and_redacts
test_spawn_wires_secret_guard_for_workers
