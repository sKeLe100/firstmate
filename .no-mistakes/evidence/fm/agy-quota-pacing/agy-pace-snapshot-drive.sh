#!/usr/bin/env bash
# Drives bin/fm-queue-snapshot.sh against the real quota-axi producer fed by
# disposable snapshot fixtures. Read-only; no network, no real account.
set -u
WORKTREE={run-worktree}
SNAPSHOT=$WORKTREE/bin/fm-queue-snapshot.sh
ROOT=/tmp/fmtest
python3 "$ROOT/mkfix.py"
FIX=$ROOT/fix
BIN=$ROOT/bin
rm -rf "$ROOT/run" "$ROOT/bin"
mkdir -p "$ROOT/run" "$BIN"

# A stub quota-axi that publishes a scope whose pace status says "ahead" while
# naming no ahead window. Used only for the case the real producer cannot emit.
mkdir -p "$ROOT/stubbin"
cat > "$ROOT/stubbin/quota-axi" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{"schemaVersion":5,"providers":[{"provider":"agy","state":{"status":"fresh"},"quotaSemantics":{"status":"known","effectiveAvailability":[
  {"scope":"gemini","status":"known","effectivePercentRemaining":40,
   "pace":{"status":"ahead","aheadWindowIds":[]},
   "runway":{"status":"through_reset"},"selection":{"spendPriority":0.4}},
  {"scope":"claude_gpt","status":"known","effectivePercentRemaining":55,
   "pace":{"status":"behind"},"runway":{"status":"through_reset"},"selection":{"spendPriority":0.2}}
]}}]}
JSON
SH
chmod +x "$ROOT/stubbin/quota-axi"

make_home() {  # <name> <dispatch-json>
  local name=$1 cfg=$2 home="/tmp/fmtest/run/$1"
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  cp "$WORKTREE/.tasks.toml" "$home/.tasks.toml"
  : > "$home/data/projects.md"
  printf '%s\n' "$cfg" > "$home/config/crew-dispatch.json"
  printf '%s\n' "$home"
}

run_snapshot() {  # <label> <home> [fixture|stub]
  local label=$1 home=$2 fixture=${3:-}
  local out rc=0
  if [ "$fixture" = stub ]; then
    out=$(PATH="$ROOT/stubbin:$PATH" FM_ROOT_OVERRIDE="$home" FM_HOME="$home" \
      "$SNAPSHOT" 2>&1) || rc=$?
  else
    out=$(QUOTA_AXI_SNAPSHOT="$FIX/$fixture" FM_ROOT_OVERRIDE="$home" FM_HOME="$home" \
      "$SNAPSHOT" 2>&1) || rc=$?
  fi
  printf '===== %s  (fixture: %s, exit %s)\n' "$label" "${fixture:-none}" "$rc"
  printf '%s\n' "$out" | grep -E '^(dispatch_config|hierarchy_lanes|  default|  rule)' || printf '%s\n' "$out"
  printf '\n'
}

BOTH_IMMEDIATE='{"default":[
 {"harness":"agy","model":"gemini-4-neon-high","effort":"high"},
 {"harness":"agy","model":"claude-opus-5-5-medium","effort":"medium"}]}'
GEMINI_ONLY='{"default":{"harness":"agy","model":"gemini-4-neon-high","effort":"high"}}'
GEMINI_DECLARED='{"default":{"harness":"agy","model":"gemini-4-neon-high","effort":"high","quota_scope":"claude_gpt"}}'
GEMINI_UNKNOWN_FAMILY='{"default":{"harness":"agy","model":"antigravity-pro-preview","effort":"high"}}'
CLAUDE_ONLY='{"default":{"harness":"claude","model":"claude-opus-5","effort":"high"}}'

echo "### queue snapshot, real quota-axi 0.1.69 reading disposable snapshot fixtures"
run_snapshot "S1/S2 two agy pools: gemini healthy, claude_gpt weekly ahead" \
  "$(make_home pools "$BOTH_IMMEDIATE")" pools.json
run_snapshot "S2b separate Gemini Argon pool ahead, gemini pool healthy" \
  "$(make_home argon "$GEMINI_ONLY")" argon.json
run_snapshot "S3 gemini pool exhausted at 0%" \
  "$(make_home exhausted "$GEMINI_ONLY")" gemini-exhausted.json
run_snapshot "S4a declared quota_scope claude_gpt replaces the exhausted gemini family pool" \
  "$(make_home declared "$GEMINI_DECLARED")" gemini-exhausted.json
run_snapshot "S5 claude lane at 70% with a five-hour window ahead is not gated on pace" \
  "$(make_home claude "$CLAUDE_ONLY")" claude-pace.json
run_snapshot "S6 agy lane with an unrecognized model family and no quota_scope" \
  "$(make_home unknownfam "$GEMINI_UNKNOWN_FAMILY")" pools.json
run_snapshot "S7 pace.status ahead naming no ahead window never gates" \
  "$(make_home statusonly "$GEMINI_ONLY")" stub
