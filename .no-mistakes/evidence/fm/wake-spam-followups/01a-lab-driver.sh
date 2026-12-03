#!/usr/bin/env bash
# Live lab driver for the wake-spam follow-ups change. Drives the real
# bin/fm-wake-drain.sh and bin/fm-inactive-reconcile.sh against a disposable
# marked lab home with a synthetic crew-state boundary and synthetic status
# records supplied through the scripts' documented seams.
set -u

ROOT=$(cd "$(dirname "$0")" && pwd)
[ -f "$ROOT/bin/fm-wake-drain.sh" ] || ROOT=$PWD
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab-world.XXXXXX")
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
export GIT_AUTHOR_NAME=fmlab GIT_AUTHOR_EMAIL=fmlab@example.invalid
export GIT_COMMITTER_NAME=fmlab GIT_COMMITTER_EMAIL=fmlab@example.invalid

LABS=()
cleanup() {
  local lab
  for lab in "${LABS[@]:-}"; do
    [ -n "$lab" ] || continue
    bin/fm-lab-home.sh teardown "$lab" >/dev/null 2>&1 || true
    rm -rf "$lab"
  done
  rm -rf "$WORK"
}
trap cleanup EXIT

bin/fm-lab-home.sh create "$LAB" >/dev/null || { echo "FATAL: lab create failed"; exit 1; }
LABS+=("$LAB")
FAKE="$WORK/fakebin"
mkdir -p "$FAKE" "$WORK/root"
cat > "$FAKE/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf 'state: %s · source: fake\n' "${FM_FAKE_CREW_STATE:-unknown}"
SH
for tool in gh gh-axi curl; do
  cat > "$FAKE/$tool" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$(basename "$0")" >> "${FM_FORGE_LOG:?}"
exit 97
SH
done
chmod +x "$FAKE"/*
: > "$WORK/forge.log"

age() { local now; now=$(( $(date +%s) - 120 )); for p in "$@"; do touch -d "@$now" "$p" 2>/dev/null || touch -t "$(date -d "@$now" +%Y%m%d%H%M.%S)" "$p"; done; }

write_child() { # <home> <id> <status>
  local home=$1 id=$2 status=$3 sha
  mkdir -p "$home/projects/$id"
  git -C "$home/projects/$id" init -q
  git -C "$home/projects/$id" commit -q --allow-empty -m init
  sha=$(git -C "$home/projects/$id" rev-parse HEAD)
  git -C "$home/projects/$id" update-ref refs/remotes/origin/main "$sha"
  {
    echo "window=firstmate:fm-$id"
    echo "worktree=$home/projects/$id"
    echo "project=$home/projects/$id"
    echo 'harness=codex'
    echo 'kind=ship'
    echo 'mode=no-mistakes'
    echo 'yolo=off'
    echo "spawn_gen=s1.$RANDOM"
    echo 'pr=https://example.test/owner/repo/pull/1'
    echo "pr_head=$sha"
  } > "$home/state/$id.meta"
  printf '%s\n' "$status" > "$home/state/$id.status"
  : > "$home/state/$id.turn-ended"
  age "$home/state/$id.meta" "$home/state/$id.status" "$home/state/$id.turn-ended"
}

saturate_outcome_backstop() { # <home> [label]
  local home=$1 label=${2:-} i=1 filler id
  filler=$(printf '%244s' '' | tr ' ' 'x')
  while [ "$i" -le 20 ]; do
    id=$(printf 'aaa%02d' "$i")
    printf 'done: filler %s %s%s\n' "$i" "$label" "$filler" > "$home/state/$id.status"
    age "$home/state/$id.status"
    i=$((i + 1))
  done
}

queue_row() { # <home> <seq> <kind> <key> <payload>
  printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$2" "$3" "$4" "$5" >> "$1/state/.wake-queue"
  printf '%s\n' "$2" > "$1/state/.wake-queue.seq"
}

drain() { # <home> <out> [env...]
  local home=$1 out=$2
  shift 2
  env FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$@" "$ROOT/bin/fm-wake-drain.sh" > "$out" 2>"$out.err"
}

reconcile() { # <home> <out>
  local home=$1 out=$2
  env PATH="$FAKE:$PATH" FM_ROOT_OVERRIDE="$WORK/root" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_INACTIVE_RECONCILE_SECS=60 \
    FM_INACTIVE_CREW_STATE_BIN="$FAKE/fm-crew-state.sh" \
    FM_FAKE_CREW_STATE="$3" FM_FORGE_LOG="$WORK/forge.log" \
    "$ROOT/bin/fm-inactive-reconcile.sh" scan --startup > "$out" 2> "$out.err"
}

wakes() { # <home> <prefix>
  grep -c "$2" "$1/state/.wake-queue" 2>/dev/null || true
}
receipts() { # <home> <suffix>
  find "$1/state/terminal-outcomes" -type f -name "*.$2" 2>/dev/null | wc -l | tr -d ' '
}

fresh_lab() { # <name>
  local name=$1
  LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
  bin/fm-lab-home.sh create "$LAB" >/dev/null
  LABS+=("$LAB")
  echo "### $name: lab $LAB"
}

fail=0
assert() { # <desc> <cond...>
  local desc=$1
  shift
  if "$@"; then
    echo "PASS: $desc"
  else
    echo "FAIL: $desc"
    fail=$((fail + 1))
  fi
}

echo "=== ROOT=$ROOT"
echo "=== $(date -u +%FT%TZ)"

# ---------------------------------------------------------------- scenario 1
fresh_lab "S1 printed outcome is not re-presented"
L1=$LAB
write_child "$L1" child 'done: PR https://example.test/owner/repo/pull/1 checks green'
drain "$L1" "$WORK/s1-drain.out"
echo "--- S1 drain output (outcome backstop)"
grep -n 'STATUS OUTCOME BACKSTOP\|child done: PR' "$WORK/s1-drain.out" || true
assert "S1 the drain printed the child's done outcome" \
  grep -qF 'child done: PR' "$WORK/s1-drain.out"
reconcile "$L1" "$WORK/s1-recon.out" done
echo "--- S1 reconcile stderr"
cat "$WORK/s1-recon.out.err"
assert "S1 no duplicate inactive-outcome wake was queued" \
  [ "$(wakes "$L1" 'inactive-outcome:')" = 0 ]
assert "S1 the receipt was retired as presented" [ "$(receipts "$L1" presented)" = 1 ]
assert "S1 no pending receipt remains" [ "$(receipts "$L1" pending)" = 0 ]
echo "--- S1 wake queue"; cat "$L1/state/.wake-queue" 2>/dev/null || echo "(empty)"
echo "--- S1 receipts"; ls "$L1/state/terminal-outcomes" 2>/dev/null || echo "(none)"

# ---------------------------------------------------------------- scenario 2
fresh_lab "S2 annotation print alone retires the outcome"
L2=$LAB
write_child "$L2" child 'done: PR https://example.test/owner/repo/pull/1 checks green'
saturate_outcome_backstop "$L2"
queue_row "$L2" 1 signal child.status "signal:$L2/state/child.status"
drain "$L2" "$WORK/s2-drain.out"
echo "--- S2 saturated backstop / annotation output"
grep -n 'byte cap\|wake annotation:\|child done: PR' "$WORK/s2-drain.out" || true
assert "S2 the backstop omitted the child outcome" \
  bash -c '! grep -qF "child done: PR" "$1"' _ "$WORK/s2-drain.out"
assert "S2 the signal annotation printed the outcome line" \
  bash -c 'grep -F "wake annotation:" "$1" | grep -qF "child.status: done: PR"' _ "$WORK/s2-drain.out"
seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p' "$WORK/s2-drain.out.err")
gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$WORK/s2-drain.out.err")
assert "S2 the drain required a durable acknowledgement" [ -n "$seq" ]
env FM_HOME="$L2" FM_STATE_OVERRIDE="$L2/state" "$ROOT/bin/fm-wake-drain.sh" \
  --ack-through "$seq" --recovery-generation "$gen" >/dev/null 2>"$WORK/s2-ack.err" \
  || { echo "FAIL: S2 acknowledgement failed"; cat "$WORK/s2-ack.err"; fail=$((fail+1)); }
reconcile "$L2" "$WORK/s2-recon.out" done
echo "--- S2 reconcile stderr"; cat "$WORK/s2-recon.out.err"
assert "S2 no duplicate inactive-outcome wake after the annotation print" \
  [ "$(wakes "$L2" 'inactive-outcome:')" = 0 ]
assert "S2 the annotation-recorded receipt is presented" [ "$(receipts "$L2" presented)" = 1 ]

# ---------------------------------------------------------------- scenario 3
fresh_lab "S3 capture-only drain never retires the receipt"
L3=$LAB
write_child "$L3" child 'done: PR https://example.test/owner/repo/pull/1 checks green'
env FM_HOME="$L3" FM_STATE_OVERRIDE="$L3/state" FM_WAKE_DRAIN_CAPTURE_ONLY=1 \
  "$ROOT/bin/fm-wake-drain.sh" > "$WORK/s3-captured.out" 2>"$WORK/s3-captured.err"
echo "--- S3 capture-only drain (discarded by the supervisor daemon)"
grep -n 'child done: PR' "$WORK/s3-captured.out" || true
assert "S3 the capture-only drain output held the outcome" \
  grep -qF 'child done: PR' "$WORK/s3-captured.out"
reconcile "$L3" "$WORK/s3-recon.out" done
echo "--- S3 reconcile stderr"; cat "$WORK/s3-recon.out.err"
echo "--- S3 wake queue"; cat "$L3/state/.wake-queue" 2>/dev/null || echo "(empty)"
assert "S3 exactly one inactive-outcome wake was minted for the captain" \
  [ "$(wakes "$L3" 'inactive-outcome:')" = 1 ]
assert "S3 the receipt stayed pending" [ "$(receipts "$L3" pending)" = 1 ]
assert "S3 nothing was marked presented" [ "$(receipts "$L3" presented)" = 0 ]

# ---------------------------------------------------------------- scenario 4
fresh_lab "S4 an unprinted outcome is still surfaced"
L4=$LAB
write_child "$L4" child "$(printf 'note: summary of work\ndone: PR https://example.test/owner/repo/pull/1 checks green')"
saturate_outcome_backstop "$L4"
queue_row "$L4" 1 check other 'check: unrelated'
drain "$L4" "$WORK/s4-drain.out"
echo "--- S4 first drain (UNREAD STATUS prints the note, saturated backstop omits the outcome)"
grep -n 'child note: summary of work\|child done: PR\|byte cap' "$WORK/s4-drain.out" || true
assert "S4 the drain presented the informational note" \
  grep -qF 'child note: summary of work' "$WORK/s4-drain.out"
assert "S4 the drain did not print the terminal outcome" \
  bash -c '! grep -qF "child done: PR" "$1"' _ "$WORK/s4-drain.out"
reconcile "$L4" "$WORK/s4-recon.out" done
echo "--- S4 reconcile stderr"; cat "$WORK/s4-recon.out.err"
echo "--- S4 wake queue"; cat "$L4/state/.wake-queue" 2>/dev/null || echo "(empty)"
assert "S4 the unprinted outcome still produced one inactive-outcome wake" \
  [ "$(wakes "$L4" 'inactive-outcome:')" = 1 ]
assert "S4 the receipt stayed pending for the captain" [ "$(receipts "$L4" pending)" = 1 ]

echo
echo "=== S5 rewritten status file is a new presentation identity"
fresh_lab "S5 rewritten identity still wakes"
L5=$LAB
write_child "$L5" child 'done: PR https://example.test/owner/repo/pull/1 checks green'
queue_row "$L5" 1 signal child.status "signal:$L5/state/child.status"
drain "$L5" "$WORK/s5-drain.out"
seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p' "$WORK/s5-drain.out.err")
gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$WORK/s5-drain.out.err")
assert "S5 the signal presentation printed the outcome" \
  bash -c 'grep -F "wake annotation:" "$1" | grep -qF "child.status: done: PR"' _ "$WORK/s5-drain.out"
env FM_HOME="$L5" FM_STATE_OVERRIDE="$L5/state" "$ROOT/bin/fm-wake-drain.sh" \
  --ack-through "$seq" --recovery-generation "$gen" >/dev/null 2>"$WORK/s5-ack.err" \
  || { echo "FAIL: S5 acknowledgement failed"; cat "$WORK/s5-ack.err"; fail=$((fail+1)); }
cp "$L5/state/child.status" "$WORK/child.status.rewritten"
mv -f "$WORK/child.status.rewritten" "$L5/state/child.status"
age "$L5/state/child.status"
reconcile "$L5" "$WORK/s5-recon.out" done
echo "--- S5 reconcile stderr"; cat "$WORK/s5-recon.out.err"
echo "--- S5 wake queue"; cat "$L5/state/.wake-queue" 2>/dev/null || echo "(empty)"
assert "S5 a rewritten status file is not suppressed by the old print" \
  [ "$(wakes "$L5" 'inactive-outcome:')" = 1 ]
assert "S5 the rewritten outcome leaves a pending receipt" [ "$(receipts "$L5" pending)" = 1 ]

# ---------------------------------------------------------------- scenario 6
echo
echo "=== S6 prose after a printed outcome does not re-wake"
fresh_lab "S6 prose after printed outcome"
L6=$LAB
write_child "$L6" child 'done: PR https://example.test/owner/repo/pull/1 checks green'
drain "$L6" "$WORK/s6-drain.out"
assert "S6 the drain printed the child outcome" grep -qF 'child done: PR' "$WORK/s6-drain.out"
printf 'cleanup finished and workspace tidy\n' >> "$L6/state/child.status"
age "$L6/state/child.status"
reconcile "$L6" "$WORK/s6-recon.out" done
echo "--- S6 reconcile stderr"; cat "$WORK/s6-recon.out.err"
assert "S6 verbless prose after a printed outcome minted no duplicate wake" \
  [ "$(wakes "$L6" 'inactive-outcome:')" = 0 ]
assert "S6 the printed outcome's receipt is presented" [ "$(receipts "$L6" presented)" = 1 ]

echo
if [ "$fail" -eq 0 ]; then
  echo "LAB RESULT: all scenario assertions passed"
else
  echo "LAB RESULT: $fail assertion(s) failed"
fi
echo "=== $(date -u +%FT%TZ)"
exit "$fail"
