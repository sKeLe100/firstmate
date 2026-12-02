#!/usr/bin/env bash
# Drives bin/fm-dispatch-resolve.sh: real script, real quota-axi producer fed by
# disposable snapshot fixtures, and a fake curl standing in for the TypeSafe
# HTTP API (external boundary). No network, no real account.
set -u
WORKTREE={run-worktree}
TOOL=$WORKTREE/bin/fm-dispatch-resolve.sh
ROOT=/tmp/fmtest
python3 "$ROOT/mkfix.py"
FIX=$ROOT/fix
RUN=$ROOT/res
rm -rf "$RUN"
mkdir -p "$RUN" "$ROOT/fakebin"
cat > "$ROOT/fakebin/curl" <<'SH'
#!/usr/bin/env bash
set -u
out=''
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    *) shift ;;
  esac
done
cat > "${FAKE_CURL_LOG:?}/body"
cp "${FAKE_CURL_RESPONSE:?}" "$out"
printf '200'
SH
chmod +x "$ROOT/fakebin/curl"

response() {  # <path>
  cat > "$1" <<'JSON'
{ "model": "jev-1.13.0",
  "answers": { "rule": { "type": "choice", "choice": "rule_1", "confidence": 0.95,
    "probabilities": { "rule_1": 0.95, "default": 0.05 } } },
  "usage": { "input_tokens": 640, "output_tokens": 40 } }
JSON
}
RESPONSE=$RUN/response.json
response "$RESPONSE"
printf '# Task\nReview the pager diff and confirm the off-by-one is gone.\n' > "$RUN/brief.md"

make_home() {  # <name> <dispatch-json>
  local home="$RUN/$1"
  mkdir -p "$home/config" "$home/data" "$home/state" "$home/projects"
  printf '%s\n' "$2" > "$home/config/crew-dispatch.json"
  printf '%s\n' "$home"
}

run_resolve() {  # <label> <home> <fixture|stub>
  local label=$1 home=$2 fixture=$3
  local out rc=0
  mkdir -p "$RUN/log"
  if [ "$fixture" = stub ]; then
    out=$(PATH="$ROOT/stubbin:$ROOT/fakebin:$PATH" TYPESAFE_API_KEY=test-key \
      FAKE_CURL_LOG="$RUN/log" FAKE_CURL_RESPONSE="$RESPONSE" \
      FM_HOME="$home" "$TOOL" "$RUN/brief.md" 2>&1) || rc=$?
  else
    out=$(PATH="$ROOT/fakebin:$PATH" TYPESAFE_API_KEY=test-key \
      FAKE_CURL_LOG="$RUN/log" FAKE_CURL_RESPONSE="$RESPONSE" \
      QUOTA_AXI_SNAPSHOT="$FIX/$fixture" FM_HOME="$home" \
      "$TOOL" "$RUN/brief.md" 2>&1) || rc=$?
  fi
  printf '===== %s  (fixture: %s, exit %s)\n' "$label" "$fixture" "$rc"
  printf '%s\n' "$out" | sed 's/^/  /'
  printf '\n'
}

AGY_CLAUDE_RULE='{"rules":[{"when":"Agy Claude review work.","use":{"harness":"agy","model":"claude-opus-5-5-medium"}}],"default":[{"harness":"claude","model":"opus"}]}'
AGY_GEMINI_RULE='{"rules":[{"when":"Agy Gemini work.","use":{"harness":"agy","model":"gemini-4-neon-high"}}],"default":[{"harness":"claude","model":"opus"}]}'
CLAUDE_RULE='{"rules":[{"when":"Claude review work.","use":{"harness":"claude","model":"claude-opus-5"}}],"default":[{"harness":"cursor","model":"cursor-grok-4.6-high"}]}'
AGY_GEMINI_DECLARED='{"rules":[{"when":"Agy Gemini work.","use":{"harness":"agy","model":"gemini-4-neon-high","quota_scope":"claude_gpt"}}],"default":[{"harness":"claude","model":"opus"}]}'

echo "### dispatch resolve, real quota-axi 0.1.69 producer + fake TypeSafe HTTP boundary"
run_resolve "S8 agy Claude candidate whose claude_gpt weekly window is ahead" \
  "$(make_home claude "$AGY_CLAUDE_RULE")" pools.json
run_resolve "S9 agy Gemini candidate on the healthy gemini pool" \
  "$(make_home gemini "$AGY_GEMINI_RULE")" pools.json
run_resolve "S10a agy Gemini candidate when its gemini pool is exhausted at 0%" \
  "$(make_home gemini-exhausted "$AGY_GEMINI_RULE")" gemini-exhausted.json
run_resolve "S10b declared quota_scope claude_gpt replaces that exhausted family pool" \
  "$(make_home gemini-declared "$AGY_GEMINI_DECLARED")" gemini-exhausted.json
run_resolve "S11 pace.status ahead naming no ahead window never blocks the candidate" \
  "$(make_home statusonly "$AGY_GEMINI_RULE")" stub
run_resolve "S12 claude candidate at 70% with a five-hour window ahead is not gated on pace" \
  "$(make_home claude-family "$CLAUDE_RULE")" claude-pace.json
