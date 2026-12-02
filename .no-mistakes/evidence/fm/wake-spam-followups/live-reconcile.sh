#!/usr/bin/env bash
# Live drive: the inactive-outcome reconciler must not re-present an outcome the
# drain's signal annotation already printed, and must still present one it did
# not print. Real bin/fm-wake-drain.sh and bin/fm-inactive-reconcile.sh run
# against disposable state directories in a marked lab home. fm-crew-state.sh is
# the only boundary fixture: it emits the documented one-line current-state
# contract ("state: done ...") because producing a real done verdict needs a
# merged forge PR and forge credentials.
set -u
ROOT={run-worktree}
BASE=95cc18939cde02b55f431b2912b9fd5497d9d468
cd "$ROOT" || exit 1
PASS=0
FAIL=0
say() { printf '%s\n' "$*"; }
ok() { PASS=$((PASS + 1)); say "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); say "FAIL: $*"; }

LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX") || exit 1
trap 'rm -rf "$LAB"' EXIT
bin/fm-lab-home.sh create "$LAB" >/dev/null || exit 1
mkdir -p "$LAB/data" "$LAB/config" "$LAB/bin" "$LAB/tmux" "$LAB/base"
TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab new-session -d -s primary -c "$ROOT" 'sleep 7200' || exit 1

# The boundary fixture: the documented fm-crew-state.sh one-line contract.
cat > "$LAB/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf 'state: done · source: fixture-contract\n'
SH
chmod +x "$LAB/bin/fm-crew-state.sh"

fmrun() { # <state> <cmd...>
  local state=$1
  shift
  env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE \
    -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE \
    -u FM_PROJECTS_OVERRIDE \
    FM_HOME="$LAB" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$LAB/data" \
    FM_CONFIG_OVERRIDE="$LAB/config" TMUX_TMPDIR="$LAB/tmux" "$@"
}

age() { touch -d '-180 seconds' "$@"; }

# One direct ship child in <statedir>, with a real git worktree and the meta a
# real spawn writes.
make_child() { # <statedir> <id>
  local state=$1 id=$2 sha
  mkdir -p "$LAB/projects/$state-$id"
  git -C "$LAB/projects/$state-$id" init -q
  git -C "$LAB/projects/$state-$id" commit -q --allow-empty -m init
  sha=$(git -C "$LAB/projects/$state-$id" rev-parse HEAD)
  git -C "$LAB/projects/$state-$id" update-ref refs/remotes/origin/main "$sha"
  printf 'window=firstmate:fm-%s\nworktree=%s\nproject=%s\nharness=codex\nkind=ship\nmode=no-mistakes\nyolo=off\nspawn_gen=s%s.1\npr=https://example.test/owner/repo/pull/1\npr_head=%s\n' \
    "$id" "$LAB/projects/state-$id" "$LAB/projects/state-$id" "$$" "$sha" > "$state/$id.meta"
  : > "$state/$id.turn-ended"
  age "$state/$id.meta" "$state/$id.turn-ended"
}

# Other tasks' captain-facing done events, each ~260 bytes, so the drain's
# bounded STATUS OUTCOME BACKSTOP output budget overflows and omits the task
# under test.
saturate_backstop() { # <statedir> [<label>]
  local state=$1 label=${2:-} i=1 filler id
  filler=$(printf '%244s' '' | tr ' ' 'x')
  while [ "$i" -le 20 ]; do
    id=$(printf 'aaa%02d' "$i")
    printf 'done: filler %s %s%s\n' "$i" "$label" "$filler" > "$state/$id.status"
    age "$state/$id.status"
    i=$((i + 1))
  done
}

ack_from() { # <statedir> <drain-stderr> <drain>
  local state=$1 err=$2 drain=$3 seq gen
  seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p' "$err")
  gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$seq" ] && [ -n "$gen" ] || return 1
  fmrun "$state" "$drain" --ack-through "$seq" --recovery-generation "$gen" >/dev/null 2>&1
}

inactive_wakes() { # <statedir>
  awk -F '\t' '$4 ~ /inactive-outcome:/ { n++ } END { print n + 0 }' "$1/.wake-queue" 2>/dev/null
}

wake_rows() { # <statedir>
  awk -F '\t' '$4 ~ /inactive-outcome:/ { print $4 "\t" $5 }' "$1/.wake-queue" 2>/dev/null
}

receipts() { # <statedir>
  local f
  for f in "$1"/terminal-outcomes/*; do
    [ -e "$f" ] || continue
    printf '%s\n' "${f##*/}"
  done
}

reconcile() { # <statedir> <bin-root>
  fmrun "$1" env PATH="$LAB/bin:$PATH" FM_INACTIVE_RECONCILE_SECS=60 \
    FM_INACTIVE_CREW_STATE_BIN="$LAB/bin/fm-crew-state.sh" \
    "$2/bin/fm-inactive-reconcile.sh" scan --startup
}

# ---------------------------------------------------------------------------
say "===== S3: a terminal line the annotation printed under a saturated backstop is not re-presented ====="
S3="$LAB/s3"
mkdir -p "$S3"
make_child "$S3" alpha
printf 'note: summary of work\n' > "$S3/alpha.status"
age "$S3/alpha.status"
saturate_backstop "$S3"
printf '%s\t1\tcheck\tother\tcheck: unrelated\n' "$(date +%s)" > "$S3/.wake-queue"
printf '1\n' > "$S3/.wake-queue.seq"
# First drain: the contiguous cursor advances over the informational note while
# the backstop is saturated, exactly the real sequence that precedes the bug.
fmrun "$S3" "$ROOT/bin/fm-wake-drain.sh" > /tmp/s3.d1.out 2> /tmp/s3.d1.err \
  || bad "S3 first drain failed"
grep -qF 'alpha note: summary of work' /tmp/s3.d1.out \
  && ok "S3 first drain presented the child's informational line" \
  || bad "S3 first drain did not present the note"
ack_from "$S3" /tmp/s3.d1.err "$ROOT/bin/fm-wake-drain.sh" \
  || bad "S3 first drain did not require/accept a durable acknowledgement"
# The child finishes, and a signal row arrives for its status file.
printf 'done: PR https://example.test/owner/repo/pull/1 checks green\n' >> "$S3/alpha.status"
age "$S3/alpha.status"
saturate_backstop "$S3" again
printf '%s\t2\tsignal\talpha.status\tsignal:%s/s3/alpha.status\n' "$(date +%s)" "$LAB" >> "$S3/.wake-queue"
printf '2\n' > "$S3/.wake-queue.seq"
fmrun "$S3" "$ROOT/bin/fm-wake-drain.sh" > /tmp/s3.d2.out 2> /tmp/s3.d2.err \
  || bad "S3 second drain failed"
grep -F 'wake annotation:' /tmp/s3.d2.out | grep -F 'alpha.status: done: PR' >/dev/null \
  && ok "S3 the signal annotation printed the terminal done line" \
  || bad "S3 fixture: the annotation did not print the done line"
grep -qF 'alpha done: PR' /tmp/s3.d2.out \
  && bad "S3 fixture: the backstop also printed the done line (not saturated)" \
  || ok "S3 the backstop omitted the done line (byte cap) while the annotation printed it"
grep -qF 'more omitted (byte cap)' /tmp/s3.d2.out \
  && ok "S3 the backstop reported its byte-cap omission" \
  || bad "S3 fixture: the backstop did not report a byte-cap omission"
ack_from "$S3" /tmp/s3.d2.err "$ROOT/bin/fm-wake-drain.sh" \
  || bad "S3 second drain did not require/accept a durable acknowledgement"
say "S3 cursors before reconcile: presentation=$(fmrun "$S3" bash -c '. "$1/bin/fm-classify-lib.sh"; status_presentation_cursor_offset "$2/alpha.status"' _ "$ROOT" "$S3") backstop=$(fmrun "$S3" bash -c '. "$1/bin/fm-classify-lib.sh"; status_outcome_backstop_cursor_offset "$2/alpha.status"' _ "$ROOT" "$S3")"
reconcile "$S3" "$ROOT" > /tmp/s3.rec.out 2> /tmp/s3.rec.err
say "S3 reconcile stderr: $(tr '\n' '|' < /tmp/s3.rec.err)"
[ "$(inactive_wakes "$S3")" = 0 ] \
  && ok "S3 reconcile minted no duplicate inactive-outcome wake for the already-printed done PR" \
  || bad "S3 reconcile minted $(inactive_wakes "$S3") inactive-outcome wake(s) for an outcome the annotation printed"
grep -qF 'absorbed inactive terminal outcome already presented by the signal path: child=alpha state=done' /tmp/s3.rec.err \
  && ok "S3 reconcile recorded the absorb as a signal-path presentation" \
  || bad "S3 reconcile did not report the signal-path absorb"
receipts "$S3" | grep -q '\.presented$' \
  && ok "S3 the receipt was retired as presented: $(receipts "$S3" | tr '\n' ' ')" \
  || bad "S3 no presented receipt: $(receipts "$S3" | tr '\n' ' ')"

say "----- S3 oracle: the same fixture against the base commit reproduces the duplicate wake -----"
git -C "$ROOT" archive "$BASE" | tar -x -C "$LAB/base" || bad "S3 could not export the base tree"
S3B="$LAB/s3-base"
mkdir -p "$S3B"
make_child "$S3B" alpha
printf 'note: summary of work\n' > "$S3B/alpha.status"
age "$S3B/alpha.status"
saturate_backstop "$S3B"
printf '%s\t1\tcheck\tother\tcheck: unrelated\n' "$(date +%s)" > "$S3B/.wake-queue"
printf '1\n' > "$S3B/.wake-queue.seq"
fmrun "$S3B" "$LAB/base/bin/fm-wake-drain.sh" > /tmp/s3b.d1.out 2> /tmp/s3b.d1.err || bad "S3 base first drain failed"
ack_from "$S3B" /tmp/s3b.d1.err "$LAB/base/bin/fm-wake-drain.sh" || bad "S3 base first ack failed"
printf 'done: PR https://example.test/owner/repo/pull/1 checks green\n' >> "$S3B/alpha.status"
age "$S3B/alpha.status"
saturate_backstop "$S3B" again
printf '%s\t2\tsignal\talpha.status\tsignal:%s/s3-base/alpha.status\n' "$(date +%s)" "$LAB" >> "$S3B/.wake-queue"
printf '2\n' > "$S3B/.wake-queue.seq"
fmrun "$S3B" "$LAB/base/bin/fm-wake-drain.sh" > /tmp/s3b.d2.out 2> /tmp/s3b.d2.err || bad "S3 base second drain failed"
grep -F 'wake annotation:' /tmp/s3b.d2.out | grep -F 'alpha.status: done: PR' >/dev/null \
  && ok "S3 oracle fixture: the base drain annotation also printed the done line" \
  || bad "S3 oracle fixture: base annotation did not print the done line"
ack_from "$S3B" /tmp/s3b.d2.err "$LAB/base/bin/fm-wake-drain.sh" || bad "S3 base second ack failed"
reconcile "$S3B" "$LAB/base" > /tmp/s3b.rec.out 2> /tmp/s3b.rec.err
[ "$(inactive_wakes "$S3B")" = 1 ] \
  && ok "S3 oracle: the base commit minted the duplicate inactive-outcome wake this change removes" \
  || bad "S3 oracle: the base commit did not reproduce the duplicate (got $(inactive_wakes "$S3B"))"

# ---------------------------------------------------------------------------
say "===== S3b: an earlier SIGNAL annotation of working: (not a note) does not hide the done line ====="
# The round-2 review's exact sequence: a signal row is drained while the child is
# still working, so the contiguous cursor moves to the working line's end while
# the backstop receipt stays at 0 (working: is not captain-relevant). The done
# line then starts exactly at that cursor.
S3C="$LAB/s3b"
mkdir -p "$S3C"
make_child "$S3C" alpha
printf 'working: implementing the fix\n' > "$S3C/alpha.status"
age "$S3C/alpha.status"
saturate_backstop "$S3C"
printf '%s\t1\tsignal\talpha.status\tsignal:%s/s3b/alpha.status\n' "$(date +%s)" "$LAB" > "$S3C/.wake-queue"
printf '1\n' > "$S3C/.wake-queue.seq"
fmrun "$S3C" "$ROOT/bin/fm-wake-drain.sh" > /tmp/s3c.d1.out 2> /tmp/s3c.d1.err || bad "S3b first drain failed"
grep -F 'wake annotation:' /tmp/s3c.d1.out | grep -F 'alpha.status: working: implementing the fix' >/dev/null \
  && ok "S3b the signal annotation presented the working line" \
  || bad "S3b the signal annotation did not present the working line"
grep -qF 'alpha working:' /tmp/s3c.d1.out \
  && bad "S3b fixture: the backstop also printed the working line" \
  || ok "S3b the backstop did not print the non-captain-relevant working line"
ack_from "$S3C" /tmp/s3c.d1.err "$ROOT/bin/fm-wake-drain.sh" || bad "S3b first ack failed"
say "S3b cursors after the working annotation: presentation=$(fmrun "$S3C" bash -c '. "$1/bin/fm-classify-lib.sh"; status_presentation_cursor_offset "$2/alpha.status"' _ "$ROOT" "$S3C") backstop=$(fmrun "$S3C" bash -c '. "$1/bin/fm-classify-lib.sh"; status_outcome_backstop_cursor_offset "$2/alpha.status"' _ "$ROOT" "$S3C")"
printf 'done: PR https://example.test/owner/repo/pull/1 checks green\n' >> "$S3C/alpha.status"
age "$S3C/alpha.status"
saturate_backstop "$S3C" again
printf '%s\t2\tsignal\talpha.status\tsignal:%s/s3b/alpha.status\n' "$(date +%s)" "$LAB" >> "$S3C/.wake-queue"
printf '2\n' > "$S3C/.wake-queue.seq"
fmrun "$S3C" "$ROOT/bin/fm-wake-drain.sh" > /tmp/s3c.d2.out 2> /tmp/s3c.d2.err || bad "S3b second drain failed"
grep -F 'wake annotation:' /tmp/s3c.d2.out | grep -F 'alpha.status: done: PR' >/dev/null \
  && ok "S3b the second annotation printed the done line that starts at the advanced cursor" \
  || bad "S3b the second annotation did not print the done line"
grep -qF 'alpha done:' /tmp/s3c.d2.out \
  && bad "S3b fixture: the backstop printed the done line" \
  || ok "S3b the saturated backstop omitted the done line"
ack_from "$S3C" /tmp/s3c.d2.err "$ROOT/bin/fm-wake-drain.sh" || bad "S3b second ack failed"
say "S3b cursors before reconcile: presentation=$(fmrun "$S3C" bash -c '. "$1/bin/fm-classify-lib.sh"; status_presentation_cursor_offset "$2/alpha.status"' _ "$ROOT" "$S3C") backstop=$(fmrun "$S3C" bash -c '. "$1/bin/fm-classify-lib.sh"; status_outcome_backstop_cursor_offset "$2/alpha.status"' _ "$ROOT" "$S3C")"
reconcile "$S3C" "$ROOT" > /tmp/s3c.rec.out 2> /tmp/s3c.rec.err
say "S3b reconcile stderr: $(tr '\n' '|' < /tmp/s3c.rec.err)"
[ "$(inactive_wakes "$S3C")" = 0 ] \
  && ok "S3b reconcile minted no duplicate wake although an earlier working annotation ran the cursor ahead" \
  || bad "S3b reconcile minted $(inactive_wakes "$S3C") duplicate wake(s) after a working annotation"
receipts "$S3C" | grep -q '\.presented$' \
  && ok "S3b the receipt was retired as presented" \
  || bad "S3b no presented receipt: $(receipts "$S3C" | tr '\n' ' ')"

# ---------------------------------------------------------------------------
say "===== S4: a cursor that advanced over an UNPRINTED terminal line still reaches the captain ====="
S4="$LAB/s4"
mkdir -p "$S4"
make_child "$S4" beta
printf 'note: summary of work\ndone: PR https://example.test/owner/repo/pull/1 checks green\n' > "$S4/beta.status"
age "$S4/beta.status"
saturate_backstop "$S4"
printf '%s\t1\tcheck\tother\tcheck: unrelated\n' "$(date +%s)" > "$S4/.wake-queue"
printf '1\n' > "$S4/.wake-queue.seq"
fmrun "$S4" "$ROOT/bin/fm-wake-drain.sh" > /tmp/s4.d1.out 2> /tmp/s4.d1.err || bad "S4 drain failed"
grep -qF 'beta note: summary of work' /tmp/s4.d1.out \
  && ok "S4 the drain presented the informational line" \
  || bad "S4 the drain did not present the informational line"
grep -qF 'beta done:' /tmp/s4.d1.out \
  && bad "S4 fixture: the drain also printed the terminal line" \
  || ok "S4 the saturated backstop did NOT print the terminal line"
ack_from "$S4" /tmp/s4.d1.err "$ROOT/bin/fm-wake-drain.sh" || bad "S4 ack failed"
reconcile "$S4" "$ROOT" > /tmp/s4.rec.out 2> /tmp/s4.rec.err
say "S4 reconcile stderr: $(tr '\n' '|' < /tmp/s4.rec.err)"
[ "$(inactive_wakes "$S4")" = 1 ] \
  && ok "S4 the unprinted terminal outcome still reached the captain: $(wake_rows "$S4" | tr '\n' '|')" \
  || bad "S4 the unprinted terminal outcome was suppressed (wakes=$(inactive_wakes "$S4"))"
receipts "$S4" | grep -q '\.pending$' \
  && ok "S4 the outcome stayed pending for the captain: $(receipts "$S4" | tr '\n' ' ')" \
  || bad "S4 the outcome was retired without being presented: $(receipts "$S4" | tr '\n' ' ')"

# ---------------------------------------------------------------------------
say "===== S5: a signal row drained behind the cursor cannot suppress a still-unprinted outcome ====="
S5="$LAB/s5"
mkdir -p "$S5"
make_child "$S5" gamma
printf 'note: summary of work\ndone: PR https://example.test/owner/repo/pull/1 checks green\n' > "$S5/gamma.status"
age "$S5/gamma.status"
saturate_backstop "$S5"
printf '%s\t1\tcheck\tother\tcheck: unrelated\n' "$(date +%s)" > "$S5/.wake-queue"
printf '1\n' > "$S5/.wake-queue.seq"
fmrun "$S5" "$ROOT/bin/fm-wake-drain.sh" > /tmp/s5.d1.out 2> /tmp/s5.d1.err || bad "S5 first drain failed"
grep -qF 'gamma done:' /tmp/s5.d1.out \
  && bad "S5 fixture: the first drain printed the terminal line" \
  || ok "S5 the first drain printed no terminal line"
saturate_backstop "$S5" again
printf '%s\t2\tsignal\tgamma.status\tsignal:%s/s5/gamma.status\n' "$(date +%s)" "$LAB" >> "$S5/.wake-queue"
printf '2\n' > "$S5/.wake-queue.seq"
fmrun "$S5" "$ROOT/bin/fm-wake-drain.sh" > /tmp/s5.d2.out 2> /tmp/s5.d2.err || bad "S5 second drain failed"
grep -F 'wake annotation:' /tmp/s5.d2.out | grep -F 'gamma.status: done:' >/dev/null \
  && bad "S5 fixture: the annotation printed the terminal line past the cursor" \
  || ok "S5 the drained signal row printed nothing: the cursor had already passed the terminal line"
grep -qF 'gamma done:' /tmp/s5.d2.out \
  && bad "S5 fixture: the backstop printed the terminal line" \
  || ok "S5 the backstop did not print the terminal line"
ack_from "$S5" /tmp/s5.d2.err "$ROOT/bin/fm-wake-drain.sh" || bad "S5 ack failed"
reconcile "$S5" "$ROOT" > /tmp/s5.rec.out 2> /tmp/s5.rec.err
[ "$(inactive_wakes "$S5")" = 1 ] \
  && ok "S5 a drain that printed nothing did not suppress the unfinished outcome: $(wake_rows "$S5" | tr '\n' '|')" \
  || bad "S5 a drain that printed nothing suppressed the outcome (wakes=$(inactive_wakes "$S5"))"
receipts "$S5" | grep -q '\.pending$' \
  && ok "S5 the outcome stayed pending for the captain" \
  || bad "S5 the outcome was retired without presentation"

say "===== SUMMARY reconcile: pass=$PASS fail=$FAIL ====="
TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab kill-server 2>/dev/null
[ "$FAIL" -eq 0 ]
