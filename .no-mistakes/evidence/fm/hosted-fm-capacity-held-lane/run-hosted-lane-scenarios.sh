#!/usr/bin/env bash
# Reproduce the hosted-compute lane-count failure and prove the change fixes it,
# for tests/fm-capacity.test.sh case 'a captain-held record must not hold a lane'.
#
# Evidence turn: every disposable path here is created under ${TMPDIR:-/tmp}
# and removed on exit. Nothing outside the run worktree is modified.
#
# The GitHub runner runs this suite with BASE_PATH=/usr/bin:/bin:/usr/sbin:/sbin
# and node on PATH from its toolcache, so tasks-axi's `#!/usr/bin/env node`
# interpreter is neither on the base path nor beside the npm launcher. A host
# whose /usr/bin has node (a normal desktop, PC01) cannot reproduce that, so
# this script builds a shadow base path: symlinks to the real /usr/bin, /bin,
# /usr/sbin and /sbin entries, minus every node* entry, and feeds it through the
# suite's own FM_TEST_BASE_PATH knob.
set -u
ROOT={run-worktree}
EVIDENCE=~/.no-mistakes/evidence/01M8SXRCJBZMQFQR7QEKC15J3R
BASE_COMMIT=316121861b9f6b2eb6ee38403952e24f7ce7418b
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-hosted-lane.XXXXXX")
cleanup() { rm -rf "$TMP"; rm -f "$ROOT/tests/fm-capacity-base.test.sh"; }
trap cleanup EXIT
cd "$ROOT" || exit 1

# 1. Shadow base path without any node binary.
SHADOW=$TMP/base
mkdir -p "$SHADOW"
for d in /usr/bin /usr/sbin /bin /sbin; do
  for f in "$d"/*; do
    b=${f##*/}
    case "$b" in node|nodejs|node-gyp|node-coveralls|npm|npx) continue ;; esac
    [ -e "$SHADOW/$b" ] || ln -s "$f" "$SHADOW/$b"
  done
done
echo "shadow base path:  $SHADOW"
echo "node in base path: $(PATH="$SHADOW" bash -c 'command -v node || echo no')"
echo "ambient node:      $(command -v node || echo no)"
echo "tasks-axi:         $(command -v tasks-axi || echo no)"
echo

run() {  # <label> <logfile> <script> [extra env assignments...]
  local label=$1 log=$2 script=$3
  shift 3
  echo "### $label"
  env "$@" FM_TEST_BASE_PATH="$SHADOW" bash "$script" >"$EVIDENCE/$log" 2>&1
  local rc=$?
  echo "exit=$rc  log=$EVIDENCE/$log"
  grep -E '^(ok|not ok)' "$EVIDENCE/$log" | head -4 | sed 's/^/  /'
  grep -E '^(not ok|skip)' "$EVIDENCE/$log" | sed 's/^/  /'
  tail -1 "$EVIDENCE/$log" | sed 's/^/  /'
  echo
  return $rc
}

# S2 (pre-change, expected to fail): the base commit's test file, hosted layout.
git show "$BASE_COMMIT:tests/fm-capacity.test.sh" > "$ROOT/tests/fm-capacity-base.test.sh"
run "pre-change test file, hosted-compute base path (expected: FAIL lanes=2)" \
  base-fm-capacity-hosted-path.log tests/fm-capacity-base.test.sh
rm -f "$ROOT/tests/fm-capacity-base.test.sh"

# S1 (post-change, expected to pass).
run "post-change test file, hosted-compute base path (expected: PASS)" \
  target-fm-capacity-hosted-path.log tests/fm-capacity.test.sh

# S3 (post-change on a local host whose base path has node, PC01-like).
echo "### post-change test file, local base path with node (expected: PASS)"
bash tests/fm-capacity.test.sh > "$EVIDENCE/target-fm-capacity-local-path.log" 2>&1
echo "exit=$?  log=$EVIDENCE/target-fm-capacity-local-path.log"
tail -1 "$EVIDENCE/target-fm-capacity-local-path.log" | sed 's/^/  /'
echo

# S4 (guard strength): node resolvable but unusable, so the hold read cannot
# answer. The assertion must still fail loudly, not pass and not skip.
BROKEN=$TMP/broken-node
mkdir -p "$BROKEN"
printf '#!/usr/bin/env bash\necho "node: interpreter unavailable" >&2\nexit 127\n' > "$BROKEN/node"
chmod +x "$BROKEN/node"
echo "### post-change test file, unusable node interpreter (expected: FAIL lanes=2, no skip)"
env PATH="$BROKEN:$SHADOW:$PATH" FM_TEST_BASE_PATH="$SHADOW" bash tests/fm-capacity.test.sh \
  > "$EVIDENCE/target-fm-capacity-broken-node-guard.log" 2>&1
echo "exit=$?  log=$EVIDENCE/target-fm-capacity-broken-node-guard.log"
grep -E '^(not ok|skip)' "$EVIDENCE/target-fm-capacity-broken-node-guard.log" | sed 's/^/  /'
echo

# S5: the same home at the product level, both layouts.
FM_PROBE_BASE="$SHADOW" "$EVIDENCE/hosted-lane-hold-probe.sh" \
  > "$EVIDENCE/hosted-lane-hold-probe.out" 2>&1
echo "### product-level lane count under both layouts"
echo "  log=$EVIDENCE/hosted-lane-hold-probe.out"
sed -n 's/^  capacity: \(free_lanes=[^ ]*\) \(reason=[^ ]*\) \(lanes=[^ ]*\).*/  \1 \2 \3/p' \
  "$EVIDENCE/hosted-lane-hold-probe.out" | sed 's/^/  /'
