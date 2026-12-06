#!/usr/bin/env bash
# Independent live driver for the bin/fm-pr-merge.sh upstream-guard follow-ups.
#
# It drives the REAL product (bin/fm-pr-merge.sh, via $ROOT/bin/fm-pr-merge.sh)
# against disposable local git fixtures: a bare "origin" holding refs/heads/main
# and refs/pull/9/head, a project checkout holding upstream refs, and a fakebin
# gh/gh-axi standing in for the GitHub forge boundary. Nothing here is the
# author's test assertions: each scenario checks the observable product result
# (exit code, refusal text, forge command log) against the intent.
#
# Env: FM_DRIVER_LABEL (evidence filename prefix, default empty),
#      FM_DRIVER_SCENARIOS (space separated: s1 s2 s3 s4 s5)
set -u

REPO={run-worktree}
EVID=~/.no-mistakes/evidence/01M95M0RN8J45NCZZQ6PE1NHDN
LABEL=${FM_DRIVER_LABEL:-}
SCENARIOS=${FM_DRIVER_SCENARIOS:-s1 s2 s3 s4 s5}

cd "$REPO" || exit 1
# shellcheck source=tests/lib.sh
. tests/lib.sh
# Load the case builders and forge mocks from the suite without running its
# tests: drop its own lib source line and every bare test-name invocation line
# (the suite registers its tests by listing names on their own lines).
eval "$(sed -E -e '/^\. "\$\(dirname/d' -e '/^test_[a-z0-9_]+$/d' \
  tests/fm-pr-merge.test.sh)"

RESULTS="$EVID/${LABEL}results.txt"
: > "$RESULTS"
failed=0

record() { printf '%s\t%s\n' "$1" "$2" >> "$RESULTS"; }
pass_ck() { record PASS "$1"; }
fail_ck() { failed=$((failed + 1)); record FAIL "$1"; }
has() { grep -qF -- "$2" "$1"; }
hasnt() { ! grep -qF -- "$2" "$1"; }
eq() { [ "$1" = "$2" ]; }

ck_eq() { # <label> <actual> <expected>
  if eq "$2" "$3"; then pass_ck "$1"; else fail_ck "$1 (got '$2', want '$3')"; fi
}
ck_has() { # <label> <file> <literal>
  if has "$2" "$3"; then pass_ck "$1"; else fail_ck "$1 (missing '$3' in $(basename "$2"))"; fi
}
ck_hasnt() { # <label> <file> <literal>
  if hasnt "$2" "$3"; then pass_ck "$1"; else fail_ck "$1 (unexpected '$3' in $(basename "$2"))"; fi
}

# run_case <case_dir> <evidence_name>: run the real merge CLI and save every
# observable output. Echoes the exit code.
run_case() {
  local d=$1 name=$2 rc=0
  run_pr_merge "$d" task-x1 https://github.com/example/repo/pull/9 \
    > "$EVID/${LABEL}$name.stdout" 2> "$EVID/${LABEL}$name.stderr" || rc=$?
  printf '%s\n' "$rc" > "$EVID/${LABEL}$name.rc"
  cp "$d/gh.log" "$EVID/${LABEL}$name.gh.log" 2>/dev/null || : > "$EVID/${LABEL}$name.gh.log"
  printf '%s\n' "$rc"
}

# facts <case_dir> <evidence_name>: record the fixture's git shape, so the
# scenario's premise is visible in the evidence rather than asserted blindly.
facts() {
  local d=$1 name=$2
  {
    printf '## project refs (head/base presence)\n'
    git -C "$d/project" for-each-ref --format='%(refname) %(objectname)' \
      refs/heads refs/remotes 2>/dev/null | sort
    printf '## origin refs\n'
    git -C "$d/origin" for-each-ref --format='%(refname) %(objectname)' 2>/dev/null | sort
    printf '## forge head\n'
    cat "$d/github-head" 2>/dev/null
    printf '## project holds forge head?\n'
    if git -C "$d/project" cat-file -e "$(cat "$d/github-head")^{commit}" 2>/dev/null; then
      echo yes
    else
      echo no
    fi
  } > "$EVID/${LABEL}$name.facts"
}

s1() { # absent head, base ref unreadable at origin -> refusal names the base
  local d rc
  d=$(make_absent_upstream_merge_case s1-base-fetch-fails)
  git -C "$d/origin" update-ref -d refs/heads/main
  facts "$d" s1
  rc=$(run_case "$d" s1)
  ck_eq "s1: refusal exit status" "$rc" 1
  ck_has "s1: guard reported it could not decide" "$EVID/${LABEL}s1.stderr" 'could not check'
  ck_has "s1: refusal names the base branch that failed" "$EVID/${LABEL}s1.stderr" 'base branch main could not be fetched from origin'
  ck_hasnt "s1: refusal does not misname the pull request head" "$EVID/${LABEL}s1.stderr" 'pull request head'
  ck_has "s1: refusal names the -- --merge remedy" "$EVID/${LABEL}s1.stderr" 'pass -- --merge'
  ck_hasnt "s1: no forge merge ran" "$EVID/${LABEL}s1.gh.log" 'pr merge'
}

s2() { # absent head, PR head ref unreadable at origin -> refusal names the head
  local d rc
  d=$(make_absent_upstream_merge_case s2-head-fetch-fails)
  git -C "$d/origin" update-ref -d refs/pull/9/head
  facts "$d" s2
  rc=$(run_case "$d" s2)
  ck_eq "s2: refusal exit status" "$rc" 1
  ck_has "s2: guard reported it could not decide" "$EVID/${LABEL}s2.stderr" 'could not check'
  ck_has "s2: refusal names the pull request head that failed" "$EVID/${LABEL}s2.stderr" 'the pull request head could not be fetched from origin'
  ck_hasnt "s2: refusal does not misname the base branch" "$EVID/${LABEL}s2.stderr" 'base branch main could not be fetched'
  ck_hasnt "s2: no forge merge ran" "$EVID/${LABEL}s2.gh.log" 'pr merge'
}

s3() { # head already in the checkout, local base ref stale -> squash allowed
  local d rc head base_ref live_base mb merges
  d=$(make_stale_base_upstream_case s3-head-present-stale-base head-present)
  head=$(cat "$d/github-head")
  base_ref=$(git -C "$d/project" rev-parse refs/remotes/origin/main)
  live_base=$(git -C "$d/origin" rev-parse refs/heads/main)
  facts "$d" s3
  # Premise, from the fixtures themselves: the head is in the checkout, the
  # checkout's base ref is stale, and the PR adds no merge commit measured from
  # the live base, so a squash cannot drop upstream ancestry.
  if git -C "$d/project" cat-file -e "$head^{commit}" 2>/dev/null; then
    pass_ck "s3: premise - forge head is present in the project checkout"
  else
    fail_ck "s3: premise - forge head is present in the project checkout"
  fi
  if [ "$base_ref" != "$live_base" ]; then
    pass_ck "s3: premise - checkout's origin/main ref is stale against origin"
  else
    fail_ck "s3: premise - checkout's origin/main ref is stale against origin"
  fi
  mb=$(git -C "$d/origin" merge-base "$head" "$live_base")
  merges=$(git -C "$d/origin" rev-list --merges "$mb..$head")
  if [ -z "$merges" ]; then
    pass_ck "s3: premise - PR adds no merge commit measured from the live base"
  else
    fail_ck "s3: premise - PR adds no merge commit measured from the live base"
  fi
  rc=$(run_case "$d" s3)
  ck_eq "s3: squash lands (exit status)" "$rc" 0
  ck_has "s3: forge received the squash merge for PR 9" "$EVID/${LABEL}s3.gh.log" \
    "pr merge 9 --repo example/repo --match-head-commit $head --squash"
  ck_hasnt "s3: no false upstream-merge refusal" "$EVID/${LABEL}s3.stderr" \
    'lands a merge from an upstream ref'
  ck_hasnt "s3: guard did not fail closed" "$EVID/${LABEL}s3.stderr" 'could not check'
}

s4() { # adversarial: absent head that really lands an upstream merge -> refuse
  local d rc
  d=$(make_absent_upstream_merge_case s4-absent-head-upstream-merge)
  facts "$d" s4
  rc=$(run_case "$d" s4)
  ck_eq "s4: refusal exit status" "$rc" 1
  ck_has "s4: refusal names the landed upstream merge" "$EVID/${LABEL}s4.stderr" \
    'lands a merge from an upstream ref'
  ck_hasnt "s4: refusal is not a failed check" "$EVID/${LABEL}s4.stderr" 'could not check'
  ck_has "s4: refusal names the -- --merge remedy" "$EVID/${LABEL}s4.stderr" 'pass -- --merge'
  ck_hasnt "s4: no forge merge ran" "$EVID/${LABEL}s4.gh.log" 'pr merge'
}

s5() { # adversarial: head present and the PR adds an upstream merge -> refuse
  local d rc head
  d=$(make_upstream_merge_case s5-present-head-upstream-merge)
  head=$(cat "$d/github-head")
  facts "$d" s5
  if git -C "$d/project" cat-file -e "$head^{commit}" 2>/dev/null; then
    pass_ck "s5: premise - forge head is present in the project checkout"
  else
    fail_ck "s5: premise - forge head is present in the project checkout"
  fi
  rc=$(run_case "$d" s5)
  ck_eq "s5: refusal exit status" "$rc" 1
  ck_has "s5: refusal names the landed upstream merge" "$EVID/${LABEL}s5.stderr" \
    'lands a merge from an upstream ref'
  ck_hasnt "s5: no forge merge ran" "$EVID/${LABEL}s5.gh.log" 'pr merge'
}

for s in $SCENARIOS; do
  printf '### scenario %s (%s)\n' "$s" "$(date -u +%FT%TZ)"
  "$s"
done

printf '\n## summary\n'
cat "$RESULTS"
if [ "$failed" -gt 0 ]; then
  printf 'FAILED_CHECKS=%s\n' "$failed"
  exit 1
fi
printf 'ALL_CHECKS_PASSED\n'
