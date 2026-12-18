#!/usr/bin/env bash
# Behavior tests for bin/fm-pc02-model-status.sh: the one-line answer to "is
# the PC02 model generating, which task holds the lane, and is that task's
# work finished". ssh, curl, nvidia-smi and tmux are faked; ssh runs the remote
# script locally so the real remote shell text is exercised.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SCRIPT="$ROOT/bin/fm-pc02-model-status.sh"
TMP_ROOT=$(fm_test_tmproot fm-pc02-model-status)

RUNNING_READY='{"running":[{"model":"qwen3.6-35b-a3b-dispatch","state":"ready","proxy":"http://127.0.0.1:5800"}]}'
SLOTS_BUSY='[{"id":0,"is_processing":true,"next_token":[{"n_decoded":412}]}]'
SLOTS_IDLE='[{"id":0,"is_processing":false}]'

make_env() {  # <name> -> prints "<home>|<fakebin>"
  local name=$1 home fakebin
  home="$TMP_ROOT/$name/home"
  fakebin=$(fm_fakebin "$TMP_ROOT/$name/fake")
  mkdir -p "$home/state"
  cat > "$fakebin/ssh" <<'SH'
#!/usr/bin/env bash
set -u
[ -n "${FM_FAKE_SSH_DOWN:-}" ] && exit 255
[ -n "${FM_FAKE_SSH_EMPTY:-}" ] && exit 0
exec bash -c "${@: -1}"
SH
  cat > "$fakebin/curl" <<'SH'
#!/usr/bin/env bash
set -u
out='' fmt='' url=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -w) fmt=$2; shift 2 ;;
    --max-time) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
printf '%s\n' "$url" >> "$FM_FAKE_CURL_LOG"
emit() {  # <body> <http_code>
  local body=$1 code=$2 rendered
  if [ -n "$out" ]; then printf '%s' "$body" > "$out"; else printf '%s' "$body"; fi
  if [ -n "$fmt" ]; then
    rendered=${fmt//'%{http_code}'/$code}
    printf '%b' "$rendered"
  fi
}
case "$url" in
  */running)
    [ -n "${FM_FAKE_SWAP_DOWN:-}" ] && exit 7
    emit "${FM_FAKE_RUNNING:-}" 200 ;;
  */slots)
    if [ "${FM_FAKE_SLOTS:-}" = timeout ]; then printf '000'; exit 28; fi
    if [ "${FM_FAKE_SLOTS:-}" = off ]; then emit '{"error":"slots disabled"}' 501; exit 0; fi
    emit "${FM_FAKE_SLOTS:-}" 200 ;;
  *) exit 22 ;;
esac
SH
  cat > "$fakebin/nvidia-smi" <<'SH'
#!/usr/bin/env bash
[ -n "${FM_FAKE_SMI_FAIL:-}" ] && exit 9
printf '87, 10077, 12288\n'
SH
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) printf '%s' "${FM_FAKE_WINDOWS:-}"; exit 0 ;;
esac
exit 0
SH
  cat > "$fakebin/crew-state" <<'SH'
#!/usr/bin/env bash
printf 'state: %s · source: status-log · fake\n' "${FM_FAKE_CREW_STATE:-working}"
SH
  chmod +x "$fakebin"/*
  printf '%s|%s\n' "$home" "$fakebin"
}

hold_lane() {  # <home> <task>
  local home=$1 task=$2
  {
    printf 'window=firstmate:fm-%s\n' "$task"
    printf 'endpoint_task_id=%s\n' "$task"
    printf 'harness=opencode\nkind=ship\n'
    printf 'model=pc02-llamaswap/qwen3.6-35b-a3b-dispatch\n'
    printf 'worktree=%s\n' "$home/wt-$task"
  } > "$home/state/$task.meta"
  mkdir -p "$home/wt-$task"
}

run_status() {  # <home> <fakebin> [env assignments...]
  local home=$1 fakebin=$2
  shift 2
  : > "$home/curl.log"
  env FM_ROOT_OVERRIDE='' FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    PATH="$fakebin:$PATH" TMUX="fake,1,0" FM_FAKE_CURL_LOG="$home/curl.log" \
    FM_PC02_MODEL_STATUS_HOST=pc02 FM_PC02_MODEL_STATUS_CREW_STATE="$fakebin/crew-state" \
    "$@" "$SCRIPT" 2>&1
}

test_help_prints_the_contract() {
  local out
  out=$("$SCRIPT" --help)
  expect_code 0 $? "--help should exit 0"
  assert_contains "$out" "generating" "help should list the verdicts"
  assert_contains "$out" "/upstream" "help should say /upstream is never used"
  pass "--help prints the documented contract"
}

test_unknown_argument_is_usage_error() {
  "$SCRIPT" --bogus >/dev/null 2>&1
  expect_code 2 $? "an unknown argument must be a usage error"
  "$SCRIPT" --host '-oProxyCommand=x' >/dev/null 2>&1
  expect_code 2 $? "an option-shaped host must be refused"
  pass "bad arguments are usage errors"
}

test_generating_names_model_tokens_gpu_and_working_holder() {
  local rec home fakebin out
  rec=$(make_env generating)
  IFS='|' read -r home fakebin <<< "$rec"
  hold_lane "$home" qwen-task
  out=$(run_status "$home" "$fakebin" FM_FAKE_RUNNING="$RUNNING_READY" FM_FAKE_SLOTS="$SLOTS_BUSY" \
    FM_FAKE_WINDOWS="fm-qwen-task
")
  expect_code 0 $? "generating should exit 0: $out"
  assert_contains "$out" "pc02-model: generating" "verdict: $out"
  assert_contains "$out" "qwen3.6-35b-a3b-dispatch (ready)" "model: $out"
  assert_contains "$out" "1/1 slots processing, 412 tokens decoded" "slots: $out"
  assert_contains "$out" "gpu 87% 9.8/12.0 GiB" "gpu: $out"
  assert_contains "$out" "lane: held by qwen-task (state: working)" "lane: $out"
  assert_not_contains "$out" "idle holder" "a generating lane is not idle: $out"
  assert_no_grep "/upstream" "$home/curl.log"
  assert_grep "127.0.0.1:5800/slots" "$home/curl.log"
  pass "a processing slot reads generating with model, tokens, GPU and holder"
}

test_slot_timeout_reads_busy() {
  local rec home fakebin out
  rec=$(make_env busy)
  IFS='|' read -r home fakebin <<< "$rec"
  out=$(run_status "$home" "$fakebin" FM_FAKE_RUNNING="$RUNNING_READY" FM_FAKE_SLOTS=timeout)
  expect_code 0 $? "busy should exit 0: $out"
  assert_contains "$out" "pc02-model: busy" "verdict: $out"
  assert_contains "$out" "long prefill or batch" "detail: $out"
  assert_contains "$out" "lane: free" "lane: $out"
  pass "a /slots read that times out reads busy, not idle"
}

test_idle_model_with_finished_holder_is_flagged() {
  local rec home fakebin out
  rec=$(make_env idle-holder)
  IFS='|' read -r home fakebin <<< "$rec"
  hold_lane "$home" pr45-worker
  out=$(run_status "$home" "$fakebin" FM_FAKE_RUNNING="$RUNNING_READY" FM_FAKE_SLOTS="$SLOTS_IDLE" FM_FAKE_CREW_STATE=paused \
    FM_FAKE_WINDOWS="fm-pr45-worker
")
  expect_code 0 $? "idle should exit 0: $out"
  assert_contains "$out" "pc02-model: idle" "verdict: $out"
  assert_contains "$out" "every slot idle" "detail: $out"
  assert_contains "$out" "lane: held by pr45-worker (state: paused)" "holder state: $out"
  assert_contains "$out" "idle holder: pr45-worker holds the lane without using it" "flag: $out"
  pass "an idle model held by a paused task is flagged as an idle holder"
}

test_nothing_loaded_reads_unloaded() {
  local rec home fakebin out
  rec=$(make_env unloaded)
  IFS='|' read -r home fakebin <<< "$rec"
  out=$(run_status "$home" "$fakebin" FM_FAKE_RUNNING='{"running":[]}')
  expect_code 0 $? "unloaded should exit 0: $out"
  assert_contains "$out" "pc02-model: unloaded · no model loaded" "verdict: $out"
  assert_no_grep "/slots" "$home/curl.log"
  pass "an empty llama-swap list reads unloaded and reads no slots"
}

test_unknown_when_swap_silent_slots_off_or_no_proxy() {
  local rec home fakebin out status
  rec=$(make_env unknown)
  IFS='|' read -r home fakebin <<< "$rec"
  out=$(run_status "$home" "$fakebin" FM_FAKE_SWAP_DOWN=1)
  status=$?
  expect_code 0 "$status" "swap down should exit 0: $out"
  assert_contains "$out" "pc02-model: unknown · llama-swap did not answer" "swap down: $out"
  out=$(run_status "$home" "$fakebin" FM_FAKE_RUNNING="$RUNNING_READY" FM_FAKE_SLOTS=off)
  status=$?
  expect_code 0 "$status" "slots off should exit 0: $out"
  assert_contains "$out" "pc02-model: unknown" "slots off verdict: $out"
  assert_contains "$out" "slot monitoring off" "slots off detail: $out"
  out=$(run_status "$home" "$fakebin" \
    FM_FAKE_RUNNING='{"running":[{"model":"qwen","state":"ready"}]}')
  status=$?
  expect_code 0 "$status" "no proxy should exit 0: $out"
  assert_contains "$out" "pc02-model: unknown" "no proxy verdict: $out"
  assert_contains "$out" "no ready model named a loopback proxy" "no proxy detail: $out"
  assert_no_grep "/slots" "$home/curl.log"
  out=$(run_status "$home" "$fakebin" \
    FM_FAKE_RUNNING='{"running":[{"model":"qwen","state":"ready","proxy":"http://10.0.0.9:5800"}]}')
  status=$?
  expect_code 0 "$status" "non-loopback proxy should exit 0: $out"
  assert_contains "$out" "pc02-model: unknown" "non-loopback proxy verdict: $out"
  assert_contains "$out" "no ready model named a loopback proxy" "non-loopback proxy detail: $out"
  assert_no_grep "10.0.0.9" "$home/curl.log"
  out=$(run_status "$home" "$fakebin" \
    FM_FAKE_RUNNING='{"running":[{"model":"qwen","state":"loading","proxy":"http://127.0.0.1:5800"}]}')
  status=$?
  expect_code 0 "$status" "non-ready model should exit 0: $out"
  assert_contains "$out" "pc02-model: unknown" "non-ready model verdict: $out"
  assert_contains "$out" "qwen (loading)" "non-ready model detail: $out"
  assert_contains "$out" "no ready model named a loopback proxy" "non-ready model detail: $out"
  assert_no_grep "/slots" "$home/curl.log"
  pass "unanswered, disabled or unnamed slot reads say unknown instead of guessing"
}

test_malformed_replies_read_unknown_with_exit_zero() {
  local rec home fakebin out status
  rec=$(make_env malformed)
  IFS='|' read -r home fakebin <<< "$rec"
  out=$(run_status "$home" "$fakebin" FM_FAKE_RUNNING='not json')
  status=$?
  expect_code 0 "$status" "invalid /running JSON should exit 0: $out"
  assert_contains "$out" "pc02-model: unknown" "invalid /running JSON verdict: $out"
  assert_not_contains "$out" "jq:" "invalid /running JSON leaks no jq error: $out"
  out=$(run_status "$home" "$fakebin" FM_FAKE_RUNNING='{"running":[1]}')
  status=$?
  expect_code 0 "$status" "non-object .running element should exit 0: $out"
  assert_contains "$out" "pc02-model: unknown" "non-object .running element verdict: $out"
  assert_not_contains "$out" "unloaded" "non-object .running element is not unloaded: $out"
  assert_not_contains "$out" "jq:" "non-object .running element leaks no jq error: $out"
  out=$(run_status "$home" "$fakebin" FM_FAKE_RUNNING="$RUNNING_READY" \
    FM_FAKE_SLOTS='{"error":"not an array"}')
  status=$?
  expect_code 0 "$status" "non-array /slots body should exit 0: $out"
  assert_contains "$out" "pc02-model: unknown" "non-array /slots body verdict: $out"
  assert_contains "$out" "slots unread" "non-array /slots body detail: $out"
  out=$(run_status "$home" "$fakebin" FM_FAKE_RUNNING="$RUNNING_READY" \
    FM_FAKE_SLOTS='[1]')
  status=$?
  expect_code 0 "$status" "non-object /slots element should exit 0: $out"
  assert_contains "$out" "pc02-model: unknown" "non-object /slots element verdict: $out"
  assert_contains "$out" "slots unread" "non-object /slots element detail: $out"
  assert_not_contains "$out" "jq:" "non-object /slots element leaks no jq error: $out"
  out=$(run_status "$home" "$fakebin" FM_FAKE_RUNNING="$RUNNING_READY" \
    FM_FAKE_SLOTS='[]')
  status=$?
  expect_code 0 "$status" "empty /slots array should exit 0: $out"
  assert_contains "$out" "pc02-model: unknown" "empty /slots array verdict: $out"
  assert_contains "$out" "slots unread" "empty /slots array detail: $out"
  out=$(run_status "$home" "$fakebin" FM_FAKE_SSH_EMPTY=1)
  status=$?
  expect_code 0 "$status" "empty ssh reply should exit 0: $out"
  assert_contains "$out" "pc02-model: unknown" "empty ssh reply verdict: $out"
  assert_not_contains "$out" "unreachable" "empty ssh reply is not unreachable: $out"
  pass "malformed /running JSON, non-object elements, non-array slots and an empty ssh reply read unknown with exit 0"
}

test_unreadable_gpu_never_reads_zero() {
  local rec home fakebin out
  rec=$(make_env gpu-fail)
  IFS='|' read -r home fakebin <<< "$rec"
  out=$(run_status "$home" "$fakebin" FM_FAKE_RUNNING='{"running":[]}' FM_FAKE_SMI_FAIL=1)
  assert_contains "$out" "gpu unread (nvidia-smi gave no answer)" "gpu: $out"
  assert_not_contains "$out" "gpu 0%" "an unread GPU must not read as 0%: $out"
  pass "an unreadable GPU says unread, never 0%"
}

test_ssh_down_reads_unreachable() {
  local rec home fakebin out status
  rec=$(make_env down)
  IFS='|' read -r home fakebin <<< "$rec"
  out=$(run_status "$home" "$fakebin" FM_FAKE_SSH_DOWN=1)
  status=$?
  expect_code 3 "$status" "ssh failure should exit 3: $out"
  assert_contains "$out" "pc02-model: unreachable" "verdict: $out"
  pass "PC02 not answering ssh reads unreachable with exit 3"
}

test_help_prints_the_contract
test_unknown_argument_is_usage_error
test_generating_names_model_tokens_gpu_and_working_holder
test_slot_timeout_reads_busy
test_idle_model_with_finished_holder_is_flagged
test_nothing_loaded_reads_unloaded
test_unknown_when_swap_silent_slots_off_or_no_proxy
test_malformed_replies_read_unknown_with_exit_zero
test_unreadable_gpu_never_reads_zero
test_ssh_down_reads_unreachable

echo "# all fm-pc02-model-status tests passed"
