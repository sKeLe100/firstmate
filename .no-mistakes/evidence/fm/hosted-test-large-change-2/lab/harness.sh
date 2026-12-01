#!/usr/bin/env bash
# Disposable live lab for the over-cap Test offload change.
#
# It runs the real bin/fm-test-compute.sh from this worktree against a throwaway
# "public firstmate" origin repo, a real PC02 home directory, and a real local
# ssh side (the ssh emulator executes each remote command locally with PC02's
# HOME), so transfers are real files and restores are real git operations.
# Only the GitHub API and the runner daemon are emulated.
set -u
ROOT=${ROOT:?}
LABDIR=${LABDIR:?}          # evidence dir for logs
export JQ_BIN=$(command -v jq)
export LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX") || exit 1
export PC02HOME=$LAB/pc02home
FAILED=0
RESULTS=$LABDIR/logs/results.txt
: > "$RESULTS"

mkdir -p "$LAB/data" "$LAB/tools" "$PC02HOME" "$LABDIR/logs"
cp "$LABDIR/tools/gh-axi" "$LABDIR/tools/ssh" "$LABDIR/tools/glab" "$LAB/tools/"
cp "$LABDIR/runner.sh" "$LAB/runner.sh"
chmod +x "$LAB/tools/"* "$LAB/runner.sh"

pass() { printf 'PASS  %s\n' "$*" | tee -a "$RESULTS"; }
fail() { printf 'FAIL  %s\n' "$*" | tee -a "$RESULTS"; FAILED=1; }
expect_eq() { if [ "$2" = "$3" ]; then pass "$1 (=$3)"; else fail "$1: expected [$2] got [$3]"; fi; }
expect_contains() { case "$2" in *"$3"*) pass "$1" ;; *) fail "$1: missing [$3] in output" ;; esac; }
expect_not_contains() { case "$2" in *"$3"*) fail "$1: unexpectedly found [$3]" ;; *) pass "$1" ;; esac; }
expect_file() { if [ -e "$2" ]; then pass "$1"; else fail "$1: $2 is missing"; fi; }
expect_no_file() { if [ -e "$2" ]; then fail "$1: $2 should not exist"; else pass "$1"; fi; }

cleanup() {
  [ "${KEEP_LAB:-0}" = 1 ] || rm -rf "$LAB"
}
trap cleanup EXIT

# ---------------------------------------------------------------- public origin
src=$LAB/src
mkdir -p "$src/bin" "$src/tests" "$src/.github/workflows"
cp "$ROOT/bin/fm-test-compute.sh" "$ROOT/bin/fm-pc02-personal-use.sh" "$src/bin/"
cp "$ROOT/.github/workflows/test-compute.gitlab.template" "$src/.github/workflows/"
cat > "$src/bin/fm-test-run.sh" <<'RUN'
#!/usr/bin/env bash
case "$*" in
  '--list-lanes') printf '%s\n' portable-parallel-1 portable-parallel-9 portable-serial real-herdr-gated ;;
  '--changed --exclude-family real-herdr-gated --list'|'--changed --exclude-family real-herdr-gated --exclude-quarantined --list')
    printf '%s\n' tests/sample.test.sh tests/derived.test.sh ;;
  '--list --lane portable-parallel-1') printf '%s\n' tests/sample.test.sh ;;
  '--list --lane portable-parallel-9') printf '%s\n' tests/derived.test.sh ;;
  '--list --lane '*) : ;;
  *) printf 'ran:'; printf ' <%s>' "$@"; echo; exit "${SUITE_RC:-0}" ;;
esac
RUN
cat > "$src/bin/fm-pc02-test-offload.sh" <<'LOCAL'
#!/usr/bin/env bash
if [ "${1:-}" = --runner-slot ]; then
  shift
  FM_PC02_OFFLOAD_REMOTE=1 exec "$@"
fi
{ printf 'offload'; printf ' <%s>' "$@"; echo; } >> "${LAB}/data/offload-calls"
printf 'local:'; printf ' <%s>' "$@"; echo
exit "${LOCAL_RC:-0}"
LOCAL
cat > "$src/bin/fm-lint.sh" <<'LINT'
#!/usr/bin/env bash
if [ "$*" = --partition-count ]; then printf '4\n'; exit 0; fi
printf 'lint:'; printf ' <%s>' "$@"; echo
exit 0
LINT
chmod +x "$src/bin/"*.sh
git -C "$src" init -q
git -C "$src" add .
git -C "$src" -c user.name=Lab -c user.email=lab@example.invalid commit -qm base
base=$(git -C "$src" rev-parse HEAD)
git init -q --bare "$LAB/origin.git"
git -C "$src" remote add origin "$LAB/origin.git"
git -C "$src" push -q origin "HEAD:refs/heads/main"
# The origin now looks like the public repository, but every git remote
# operation is rewritten to the throwaway bare repo, so a push would be visible.
git -C "$LAB/origin.git" symbolic-ref HEAD refs/heads/main
git -C "$src" remote set-url origin https://github.com/example/firstmate
# A push would be rewritten to the throwaway bare repo, so it stays observable,
# while the fetch URL the router reads still looks like the public repository.
git -C "$src" config url."$LAB/origin.git".pushInsteadOf https://github.com/example/firstmate
git -C "$src" update-ref refs/remotes/origin/main "$base"
printf 'sample-v1\n' > "$src/tests/sample.test.sh"
git -C "$src" add .
git -C "$src" -c user.name=Lab -c user.email=lab@example.invalid commit -qm small
small=$(git -C "$src" rev-parse HEAD)
python3 -c 'import os,sys; sys.stdout.buffer.write(os.urandom(120000))' > "$src/tests/incompressible.bin"
git -C "$src" add .
git -C "$src" -c user.name=Lab -c user.email=lab@example.invalid commit -qm big
big=$(git -C "$src" rev-parse HEAD)
origin_refs_before=$(git -C "$LAB/origin.git" for-each-ref)
fixture_refs_before=$(git -C "$src" for-each-ref)
printf 'base=%s\nsmall=%s\nbig=%s\nlab=%s\n' "$base" "$small" "$big" "$LAB" > "$LABDIR/logs/lab-facts.txt"

export PATH="$LAB/tools:$PATH"
export FM_TEST_COMPUTE_QUEUE_SECS=2 FM_TEST_COMPUTE_POLL_SECS=1 FM_TEST_COMPUTE_API_SECS=5
export FM_TEST_COMPUTE_DISABLE=0 CI=true GITHUB_ACTIONS=false GITLAB_CI=false
export FM_PC02_WAKE_CI=0
unset FM_PC02_HOSTNAME
router=$src/bin/fm-test-compute.sh

# ------------------------------------------------------------------- scenarios
reset_run() {
  rm -rf "$LAB/data"/* "$LAB/payload.json" "$LAB/runner" "$PC02HOME/.fm-test-compute-transfer" "$PC02HOME/escape.bundle"
  mkdir -p "$LAB/data"
}
count_kind() { cat "$LAB/data/ssh-calls" 2>/dev/null | grep -c "kind=$1" || true; }

# S1: the worker-side restore of a transferred snapshot, no mocks in the path.
s1() {
  reset_run
  git -C "$src" checkout -q --detach "$big"
  worker=$LAB/s1-worker
  rm -rf "$worker"
  git clone -q "$LAB/origin.git" "$worker"
  if git -C "$worker" cat-file -e "$big" 2>/dev/null; then
    fail 'restore oracle: the worker clone already held the dispatched commit'
  else
    pass 'restore oracle: worker clone starts without the dispatched commit'
  fi
  mkdir -p "$PC02HOME/.fm-test-compute-transfer"
  tpath=$PC02HOME/.fm-test-compute-transfer/0123456789abcdef0123456789abcdef.bundle
  git -C "$src" bundle create "$tpath" HEAD "^$base" > "$LABDIR/logs/s1-bundle.log" 2>&1
  python3 - "$LAB/s1-payload.json" "$big" "$base" "$tpath" <<'PY'
import json, sys
json.dump(dict(version=1, sha=sys.argv[2], base=sys.argv[3], repo='example/firstmate',
               kind='test', partitions={}, bundle='', transfer=sys.argv[4]),
          open(sys.argv[1], 'w'))
PY
  ( cd "$worker" && HOME="$PC02HOME" "$worker/bin/fm-test-compute.sh" restore "$LAB/s1-payload.json" ) \
    > "$LABDIR/logs/s1-restore.log" 2>&1
  rc=$?
  expect_eq 'S1 worker restores from the PC02 transfer copy (exit)' 0 "$rc"
  expect_eq 'S1 restored head' "$big" "$(git -C "$worker" rev-parse HEAD)"
  expect_eq 'S1 restored file size' 120000 "$(wc -c < "$worker/tests/incompressible.bin" 2>/dev/null | tr -d ' ')"
}

# S2: the restore must refuse a transfer path outside the PC02 transfer dir.
s2() {
  expect_file 'S2 worker clone exists' "$LAB/s1-worker"
  worker=$LAB/s1-worker
  git -C "$worker" checkout -q --detach "$base" 2>/dev/null || true
  mkdir -p "$PC02HOME/.fm-test-compute-transfer"
  escape_bundle=$PC02HOME/escape.bundle
  git -C "$src" bundle create "$escape_bundle" "$big" "^$base" > /dev/null 2>&1
  bad1=$PC02HOME/.fm-test-compute-transfer/../escape.bundle
  python3 - "$LAB/s2-payload.json" "$big" "$base" "$bad1" <<'PY'
import json, sys
json.dump(dict(version=1, sha=sys.argv[2], base=sys.argv[3], repo='example/firstmate',
               kind='test', partitions={}, bundle='', transfer=sys.argv[4]),
          open(sys.argv[1], 'w'))
PY
  ( cd "$worker" && HOME="$PC02HOME" "$worker/bin/fm-test-compute.sh" restore "$LAB/s2-payload.json" ) \
    > "$LABDIR/logs/s2-traversal.log" 2>&1
  rc=$?
  [ "$rc" -ne 0 ] && pass "S2 traversal path refused (exit $rc)" || fail 'S2 accepted a transfer path outside the PC02 transfer dir'
  expect_eq 'S2 head unchanged after refusal' "$base" "$(git -C "$worker" rev-parse HEAD)"
  expect_contains 'S2 refusal names the reason' "$(cat "$LABDIR/logs/s2-traversal.log")" 'invalid transfer path'

  python3 - "$LAB/s2b-payload.json" "$big" "$base" "$escape_bundle" <<'PY'
import json, sys
json.dump(dict(version=1, sha=sys.argv[2], base=sys.argv[3], repo='example/firstmate',
               kind='test', partitions={}, bundle='', transfer=sys.argv[4]),
          open(sys.argv[1], 'w'))
PY
  ( cd "$worker" && HOME="$PC02HOME" "$worker/bin/fm-test-compute.sh" restore "$LAB/s2b-payload.json" ) \
    > "$LABDIR/logs/s2-outside.log" 2>&1
  rc=$?
  [ "$rc" -ne 0 ] && pass "S2 absolute path outside the transfer dir refused (exit $rc)" || fail 'S2 accepted an absolute transfer path outside the PC02 transfer dir'
  expect_eq 'S2 head unchanged after second refusal' "$base" "$(git -C "$worker" rev-parse HEAD)"
}

# S3: an over-cap --changed run transfers, dispatches to fm-pc02, restores, passes.
s3() {
  reset_run
  git -C "$src" checkout -q --detach "$big"
  local out rc
  out=$(RUNNERS='fm-pc02:online:idle' "$router" test --changed --exclude-family real-herdr-gated --exclude-quarantined 2>&1)
  rc=$?
  printf '%s\n' "$out" > "$LABDIR/logs/s3-router.log"
  cp "$LAB/data/ssh-calls" "$LABDIR/logs/s3-ssh.log" 2>/dev/null || :
  cp "$LAB/data/runner-before.log" "$LABDIR/logs/s3-runner-before.log" 2>/dev/null || :
  cp "$LAB/data/runner-restore.log" "$LABDIR/logs/s3-runner-restore.log" 2>/dev/null || :
  cp "$LAB/data/runner-after-restore.log" "$LABDIR/logs/s3-runner-after-restore.log" 2>/dev/null || :
  cp "$LAB/data/runner-worker-portable-parallel-1.log" "$LABDIR/logs/s3-worker-1.log" 2>/dev/null || :
  expect_eq 'S3 over-cap --changed run exit' 0 "$rc"
  expect_contains 'S3 run reports success' "$out" 'result: success'
  expect_contains 'S3 run names the transfer route' "$out" \
    'oversized snapshot transferred to pc02; routing to self-hosted label fm-pc02'
  cp "$LAB/data/request.json" "$LABDIR/logs/s3-dispatch.json" 2>/dev/null || :
  python3 - "$LAB/data/request.json" "$PC02HOME" "$big" > "$LABDIR/logs/s3-dispatch-check.log" 2>&1 <<'PY'
import json, os, re, sys
req = json.load(open(sys.argv[1]))
home, sha = sys.argv[2], sys.argv[3]
snap = json.loads(req['inputs']['snapshot'])
checks = []
checks.append(('dispatch head is the oversized commit', snap['sha'] == sha))
checks.append(('dispatch carries no inline bundle', not snap.get('bundle')))
checks.append(('transfer path is a uuid bundle under PC02 home',
               re.fullmatch(re.escape(home) + r'/\.fm-test-compute-transfer/[0-9a-f]{32}\.bundle',
                            snap.get('transfer', '')) is not None))
checks.append(('partition plan survived the transfer', bool(snap['partitions'])))
checks.append(('dispatch runner input is fm-pc02', req['inputs'].get('runner') == 'fm-pc02'))
checks.append(('dispatch payload stays under the input cap', len(req['inputs']['snapshot']) < 60000))
for name, ok in checks:
    print(('PASS  ' if ok else 'FAIL  ') + 'S3 ' + name + (' :: ' + json.dumps(snap.get('transfer', '')) if 'transfer path' in name else ''))
sys.exit(0 if all(ok for _, ok in checks) else 1)
PY
  cat "$LABDIR/logs/s3-dispatch-check.log" | tee -a "$RESULTS" > /dev/null
  if [ "$(grep -c '^PASS' "$LABDIR/logs/s3-dispatch-check.log")" = 6 ]; then :; else FAILED=1; fi
  expect_contains 'S3 runner clone lacked the commit (independent oracle)' \
    "$(cat "$LAB/data/runner-before.log" 2>/dev/null)" 'oracle=clone-lacks-commit'
  expect_eq 'S3 runner restored the dispatched commit' "head=$big" \
    "$(grep -m1 '^head=' "$LAB/data/runner-after-restore.log" 2>/dev/null)"
  expect_contains 'S3 PC02 copy existed when the runner restored' \
    "$(cat "$LAB/data/runner-after-restore.log" 2>/dev/null)" '.bundle'
  expect_contains 'S3 restored working tree carries the big blob' \
    "$(wc -c < "$LAB/runner/tests/incompressible.bin" 2>/dev/null | tr -d ' ')" '120000'
  local left; left=$(ls -A "$PC02HOME/.fm-test-compute-transfer" 2>/dev/null)
  expect_eq 'S3 PC02 copy removed after the run' '' "$left"
  expect_no_file 'S3 GitLab was never contacted' "$LAB/data/glab-calls"
  expect_contains 'S3 sha in the printed evidence' "$out" "$big"
}

# S4: nothing was published to the public origin (refs and objects unchanged).
s4() {
  expect_eq 'S4 public origin refs unchanged' "$origin_refs_before" "$(git -C "$LAB/origin.git" for-each-ref)"
  if git -C "$LAB/origin.git" cat-file -e "$big" 2>/dev/null; then
    fail 'S4 the public origin received the unreviewed commit object'
  else
    pass 'S4 public origin never received the unreviewed commit object'
  fi
  expect_eq 'S4 fixture repo gained no local ref for the snapshot' \
    "$fixture_refs_before" "$(git -C "$src" for-each-ref)"
}

# S5: a failed PC02 copy falls back to the existing local offload, unchanged.
s5() {
  reset_run
  git -C "$src" checkout -q --detach "$big"
  local out rc
  out=$(RUNNERS='fm-pc02:online:idle' FORCE_TRANSFER_FAIL=1 \
    "$router" test --changed --exclude-family real-herdr-gated --exclude-quarantined 2>&1)
  rc=$?
  printf '%s\n' "$out" > "$LABDIR/logs/s5-router.log"
  cp "$LAB/data/offload-calls" "$LABDIR/logs/s5-offload.log" 2>/dev/null || :
  expect_eq 'S5 failed transfer falls back locally (exit)' 0 "$rc"
  expect_contains 'S5 fallback names the failed PC02 copy' "$out" \
    'snapshot exceeds dispatch input limit and the PC02 transfer failed'
  expect_no_file 'S5 no hosted dispatch was made' "$LAB/data/request.json"
  expect_no_file 'S5 GitLab was never contacted' "$LAB/data/glab-calls"
  expect_eq 'S5 local fallback hands the whole selection to the offload unchanged' \
    'offload <--changed> <--exclude-family> <real-herdr-gated> <--exclude-quarantined>' \
    "$(cat "$LAB/data/offload-calls" 2>/dev/null)"
  local left; left=$(ls -A "$PC02HOME/.fm-test-compute-transfer" 2>/dev/null)
  expect_eq 'S5 no partial PC02 copy left behind' '' "$left"
}

# S6: no idle PC02 runner means local admission before any transfer.
s6() {
  reset_run
  git -C "$src" checkout -q --detach "$big"
  local out rc
  out=$(RUNNERS='fm-pc02:online:busy' "$router" test --changed --exclude-family real-herdr-gated --exclude-quarantined 2>&1)
  rc=$?
  printf '%s\n' "$out" > "$LABDIR/logs/s6-router.log"
  cp "$LAB/data/ssh-calls" "$LABDIR/logs/s6-ssh.log" 2>/dev/null || :
  cp "$LAB/data/offload-calls" "$LABDIR/logs/s6-offload.log" 2>/dev/null || :
  expect_eq 'S6 no idle runner falls back locally (exit)' 0 "$rc"
  expect_contains 'S6 fallback names the missing idle runner' "$out" \
    'snapshot exceeds dispatch input limit and no idle PC02 runner is available'
  expect_eq 'S6 no copy was ever attempted' '0' "$(count_kind cat)"
  expect_no_file 'S6 no hosted dispatch was made' "$LAB/data/request.json"
  expect_eq 'S6 local fallback hands the whole selection to the offload unchanged' \
    'offload <--changed> <--exclude-family> <real-herdr-gated> <--exclude-quarantined>' \
    "$(cat "$LAB/data/offload-calls" 2>/dev/null)"
}

# S7: a PC02 copy that cannot be removed is reported and does not change the result.
s7() {
  reset_run
  git -C "$src" checkout -q --detach "$big"
  local out rc
  out=$(RUNNERS='fm-pc02:online:idle' FORCE_RM_FAIL=1 \
    "$router" test --changed --exclude-family real-herdr-gated --exclude-quarantined 2>&1)
  rc=$?
  printf '%s\n' "$out" > "$LABDIR/logs/s7-router.log"
  expect_eq 'S7 successful run still exits 0 when the copy cannot be removed' 0 "$rc"
  expect_contains 'S7 run still reports success' "$out" 'result: success'
  expect_contains 'S7 stderr names the host and the copy' "$out" \
    'could not remove the snapshot copy pc02:'
  local left; left=$(ls -A "$PC02HOME/.fm-test-compute-transfer" 2>/dev/null)
  [ -n "$left" ] && pass "S7 the reported leftover copy really is still there ($left)" \
    || fail 'S7 the diagnostic claimed a leftover copy that does not exist'
  rm -rf "$PC02HOME/.fm-test-compute-transfer"
}

# S8: a transferred snapshot never falls through to GitLab.
s8() {
  reset_run
  git -C "$src" checkout -q --detach "$big"
  local out rc
  out=$(RUNNERS='fm-pc02:online:idle' WORKFLOW_STATE=inactive \
    "$router" test --changed --exclude-family real-herdr-gated --exclude-quarantined 2>&1)
  rc=$?
  printf '%s\n' "$out" > "$LABDIR/logs/s8-router.log"
  cp "$LAB/data/offload-calls" "$LABDIR/logs/s8-offload.log" 2>/dev/null || :
  expect_eq 'S8 unavailable PC02 dispatch falls back locally (exit)' 0 "$rc"
  expect_contains 'S8 fallback names why the transferred run cannot continue' "$out" \
    'transferred snapshot needs the PC02 runner'
  expect_not_contains 'S8 never tries GitLab' "$out" 'trying GitLab'
  expect_no_file 'S8 GitLab was never contacted' "$LAB/data/glab-calls"
  local left; left=$(ls -A "$PC02HOME/.fm-test-compute-transfer" 2>/dev/null)
  expect_eq 'S8 PC02 copy removed after the fallback' '' "$left"
  expect_eq 'S8 local fallback hands the whole selection to the offload unchanged' \
    'offload <--changed> <--exclude-family> <real-herdr-gated> <--exclude-quarantined>' \
    "$(cat "$LAB/data/offload-calls" 2>/dev/null)"
}

# S9: an under-cap snapshot keeps the existing inline-bundle hosted dispatch.
s9() {
  reset_run
  git -C "$src" checkout -q --detach "$small"
  local out rc
  out=$(RUNNERS='fm-pc02:online:idle' "$router" test --changed --exclude-family real-herdr-gated --exclude-quarantined 2>&1)
  rc=$?
  printf '%s\n' "$out" > "$LABDIR/logs/s9-router.log"
  cp "$LAB/data/request.json" "$LABDIR/logs/s9-dispatch.json" 2>/dev/null || :
  cp "$LAB/data/ssh-calls" "$LABDIR/logs/s9-ssh.log" 2>/dev/null || :
  expect_eq 'S9 under-cap run exit' 0 "$rc"
  expect_contains 'S9 under-cap run reports success' "$out" 'result: success'
  python3 - "$LAB/data/request.json" "$small" > "$LABDIR/logs/s9-dispatch-check.log" 2>&1 <<'PY'
import json, sys
req = json.load(open(sys.argv[1]))
snap = json.loads(req['inputs']['snapshot'])
checks = [
    ('under-cap dispatch keeps its inline bundle', bool(snap.get('bundle'))),
    ('under-cap dispatch has no transfer field', 'transfer' not in snap),
    ('under-cap dispatch is hosted (no runner input)', 'runner' not in req['inputs']),
    ('under-cap dispatch carries the right head', snap['sha'] == sys.argv[2]),
]
for name, ok in checks:
    print(('PASS  ' if ok else 'FAIL  ') + 'S9 ' + name)
sys.exit(0 if all(ok for _, ok in checks) else 1)
PY
  cat "$LABDIR/logs/s9-dispatch-check.log" | tee -a "$RESULTS" > /dev/null
  if [ "$(grep -c '^PASS' "$LABDIR/logs/s9-dispatch-check.log")" = 4 ]; then :; else FAILED=1; fi
  expect_eq 'S9 under-cap run never ssh-ed to PC02' '0' "$(count_kind cat)"
}

# S10: a failing PC02 partition keeps the failure and still removes the copy.
s10() {
  reset_run
  git -C "$src" checkout -q --detach "$big"
  local out rc
  out=$(RUNNERS='fm-pc02:online:idle' SUITE_RC=1 \
    "$router" test --changed --exclude-family real-herdr-gated --exclude-quarantined 2>&1)
  rc=$?
  printf '%s\n' "$out" > "$LABDIR/logs/s10-router.log"
  expect_eq 'S10 a failing transferred partition is not a no-verdict code' 1 "$rc"
  expect_contains 'S10 the failing partition is named' "$out" 'Hosted partition failed:'
  expect_not_contains 'S10 a failing transferred run does not rerun locally' "$out" 'falling back to local admission'
  local left; left=$(ls -A "$PC02HOME/.fm-test-compute-transfer" 2>/dev/null)
  expect_eq 'S10 PC02 copy removed after a failing run' '' "$left"
  expect_eq 'S10 exactly one PC02 copy was made and cleaned up' '1' "$(count_kind cat)"
}

s1; s2; s3; s4; s5; s6; s7; s8; s9; s10
printf '\nlab summary: %s\n' "$([ "$FAILED" = 0 ] && echo all-scenarios-passed || echo scenarios-failed)" | tee -a "$RESULTS"
cp -a "$LAB/data/gh-calls" "$LABDIR/logs/all-gh-calls.log" 2>/dev/null || :
exit "$FAILED"
