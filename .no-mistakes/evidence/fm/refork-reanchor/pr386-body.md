## Intent

Upstream syncs keep repeating and wasting resources. The chosen fix (2026-12-05, from data/upstream-refork-audit/report.md decision D1) is to re-anchor first: record the already-imported upstream sync as merged, and make sync PRs always land as true merges instead of squashes.

Why: sync PR #322 imported upstream through 427056c4 but landed as a single-parent squash (6672ba3f), so git still sees merge base 2c93247f and every later sync re-conflicts on upstream work already present in the tree. Recording 427056c4 as merged with `git merge -s ours 427056c4` leaves the tree unchanged while moving the merge base, and simulated conflicted files for the next full sync drop 224 -> 68.

What to do:
1. On the task branch, record 427056c4 as merged with a tree-preserving `git merge -s ours 427056c4`, citing PR #322 (squash 6672ba3f). Verify the re-anchor merge changes no files and that `git merge-base HEAD upstream/main` becomes 427056c4.
2. Make `bin/fm-pr-merge.sh` refuse a squash merge, including its default squash, when the PR head contains a merge commit whose non-first parent is reachable from an upstream/* ref or the configured upstream remote, and tell the operator to pass `-- --merge`. Add tests and document the guard in the script header.
3. In the PR body, list the 38 upstream commits inside #322's squash range that are only partial or absent (from data/upstream-refork-audit/upstream-pending.csv, in_pr322_squash_range=1 with the audit's partial/absent cut), confirm them against #322's recorded drop/converge list in data/upstream-catchup-plan/report.md:32-33, and flag any that do not match.

Out of scope: any upstream sync of the remaining 88 commits, pruning, test quarantine changes, and force-push. This re-anchor PR itself must be landed with `--merge`.

## What Changed

- `bin/fm-pr-merge.sh` now refuses a GitHub squash or rebase merge, including the default squash, when the pull request head adds a merge commit whose non-first parent is reachable from an `upstream/*` ref in the project checkout, and names `-- --merge` as the fix. The check fetches the live base from origin into a throwaway repository borrowing the checkout's objects, runs before any `--update-branch` write, and fails closed (also naming `-- --merge`) when the head or upstream refs cannot be read while an upstream source exists.
- Re-anchors upstream ancestry by recording 427056c4 (the upstream imported by PR #322, squashed as 6672ba3f) as a tree-preserving merge, leaving the tree unchanged while the merge base moves.
- Rewords the `bin/fm-fleet-sync.sh` prune rationale and `docs/gerrit-forge-integration.md` from "squash-merged" to "usually squash-merged", and extends `tests/fm-pr-merge.test.sh` with cases for the refusal (default and explicit squash), the `-- --merge` success path, fork-only merges staying squashable, and refusal ordering ahead of the branch update.

## Risk Assessment

✅ Low: The round-2 fixes are correct: the guard now steps aside before any fetch when there is no upstream source, it measures from a live base fetched from origin, and it fails closed with named steps. What remains is a test-coverage gap on the head-present path and a slightly imprecise diagnostic.

## Testing

Driven end to end: the real bin/fm-pr-merge.sh against disposable local git fixtures (GitHub as the suite's gh boundary mock) for default/explicit squash, rebase, true merge, fork-only merge, absent head, behind --update-branch, stale local base, no-upstream step-aside, and unreadable-head fail-closed; plus the full targeted tests/fm-pr-merge.test.sh and a completed configured --changed run (24/24). The configured command's reported exit 75 was heavy admission waiting on host load before any test ran; a re-run after load dropped passed. The re-anchor was verified from persisted git history. The PR body's 38-commit list is the only untested intent item: its audit CSV/report and the PR body are outside this worktree and are authored by the outer PR phase. This is a CLI-only change, so no screenshot was applicable; evidence is CLI transcripts and git state.

- Live validation: ✅ go - 11 of 12 scenarios driven live against the product

| Scenario | Result | Live | Evidence |
| --- | --- | --- | --- |
| Default squash of a PR whose head lands an upstream merge is refused with the `-- --merge` fix and no forge write | ✅ pass | live | squash-guard-manual-transcript.log scenario A; squash-guard-summary.txt |
| Explicit `--squash`, `--method squash`, and `--method=squash` are all refused over an upstream merge | ✅ pass | live | squash-guard-manual-transcript.log scenario B; fm-pr-merge-targeted-tests.log (squash method spellings case) |
| `--rebase` over an upstream merge is refused rather than dropping the ancestry | ✅ pass | live | squash-guard-manual-transcript.log scenario C; fm-pr-merge-targeted-tests.log (rebase case) |
| `-- --merge` on the same upstream merge proceeds and lands a true merge | ✅ pass | live | squash-guard-manual-transcript.log scenario D; squash-guard-summary.txt |
| A merge that brings in only fork commits is still squashed, so the guard does not over-refuse | ✅ pass | live | squash-guard-manual-transcript.log scenario E; fm-pr-merge-targeted-tests.log (fork merge case) |
| A forge head absent from the checkout but fetchable from origin is still refused (the post-update-branch production path) | ✅ pass | live | squash-guard-manual-transcript.log scenario F; fm-pr-merge-targeted-tests.log (absent head case) |
| A behind PR run with `--update-branch` refuses before the branch is updated | ✅ pass | live | squash-guard-manual-transcript.log scenario G; fm-pr-merge-targeted-tests.log (precedes branch update) |
| A stale local origin/main does not make an ordinary linear PR look like it lands a landed sync merge | ✅ pass | live | squash-guard-manual-transcript.log scenario H; fm-pr-merge-targeted-tests.log (live base case) |
| With no upstream remote or upstream ref, the guard steps aside without fetching, even when origin is unusable | ✅ pass | live | squash-guard-manual-transcript.log scenario I; fm-pr-merge-targeted-tests.log (step-aside cases) |
| When an upstream source exists but the head cannot be read or the refs cannot be compared, the guard fails closed with a named diagnostic | ✅ pass | live | squash-guard-manual-transcript.log scenario J; fm-pr-merge-targeted-tests.log (uncompared source and unreadable head cases) |
| The task branch records 427056c4 as merged with `-s ours`, changes no files, and moves the merge base to 427056c4 | ✅ pass | live | reanchor-git-history.txt |
| The PR body lists the 38 partial/absent #322 commits confirmed against the recorded drop/converge list | ⏸️ untested | no | Tried the run worktree (bounded find for upstream-pending.csv and the audit directories), the branch commits, and the branch diff; no PR body or audit CSV is present. Those data files live outside thi… |


<details>
<summary>Evidence: Manual end-to-end squash-guard transcript</summary>

Source: [Manual end-to-end squash-guard transcript](https://github.com/sKeLe100/firstmate/blob/a589cb8c0e4a6f4c44746f1a70de2c1a943a903f/.no-mistakes/evidence/fm/refork-reanchor/squash-guard-manual-transcript.log)

`Ten manual runs of the real bin/fm-pr-merge.sh against disposable local git fixtures: A default squash refused, B --squash refused, C --rebase refused, D -- --merge lands, E fork merge squashes, F absent head refused, G behind --update-branch refused before any update, H stale local base still squashes, I no upstream source steps aside, J unreadable head fails closed.`

```text
# Manual end-to-end run of bin/fm-pr-merge.sh against disposable local git fixtures.
# GitHub is the suite boundary mock (fakebin/gh); the product script itself is real.
# Exit codes, stderr diagnostics, and recorded forge-write invocations are shown.
# Repeated "WATCHER DOWN" supervision banner lines were removed for readability.

===== sync-merge squash guard: manual end-to-end run =====

########## A. default squash over an upstream merge is refused
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 
exit: 1
--- stderr ---
verified: https://github.com/example/repo/pull/9 is open and mergeable, with every unwaived required check reported and every unwaived check green at head 1da80d19ab411921e365aea6d5008c467c0dcfa2
error: refusing to squash https://github.com/example/repo/pull/9: this pull request lands a merge from an upstream ref, and that merge method would drop its upstream ancestry; pass -- --merge to land it as a true merge
--- gh invocations (mock forge boundary; empty means no forge write) ---
api repos/example/repo/branches/main
api --paginate repos/example/repo/rules/branches/main
--- update-branch invocations ---
(none)

########## B. explicit --squash over an upstream merge is refused
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 -- --squash
exit: 1
--- stderr ---
verified: https://github.com/example/repo/pull/9 is open and mergeable, with every unwaived required check reported and every unwaived check green at head 58fa158a72ae770441c00251db7cb4e178bbab47
error: refusing to squash https://github.com/example/repo/pull/9: this pull request lands a merge from an upstream ref, and that merge method would drop its upstream ancestry; pass -- --merge to land it as a true merge
--- gh invocations (mock forge boundary; empty means no forge write) ---
api repos/example/repo/branches/main
api --paginate repos/example/repo/rules/branches/main
--- update-branch invocations ---
(none)

########## C. --rebase over an upstream merge is refused
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 -- --rebase
exit: 1
--- stderr ---
verified: https://github.com/example/repo/pull/9 is open and mergeable, with every unwaived required check reported and every unwaived check green at head 08fc50c8c9c3fc580e7a8a57834f3434bae00c6d
error: refusing to rebase https://github.com/example/repo/pull/9: this pull request lands a merge from an upstream ref, and that merge method would drop its upstream ancestry; pass -- --merge to land it as a true merge
--- gh invocations (mock forge boundary; empty means no forge write) ---
api repos/example/repo/branches/main
api --paginate repos/example/repo/rules/branches/main
--- update-branch invocations ---
(none)

########## D. -- --merge over an upstream merge proceeds
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 -- --merge
exit: 0
--- stderr ---
verified: https://github.com/example/repo/pull/9 is open and mergeable, with every unwaived required check reported and every unwaived check green at head 1d06c52eeca72dca3e838dd02134fcd44ce4c291
--- gh invocations (mock forge boundary; empty means no forge write) ---
api repos/example/repo/branches/main
api --paginate repos/example/repo/rules/branches/main
pr merge 9 --repo example/repo --match-head-commit 1d06c52eeca72dca3e838dd02134fcd44ce4c291 --merge
api graphql -f query=query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){state merged isInMergeQueue baseRefName}}} -F owner=example -F repo=repo -F number=9 --jq .data.repository.pullRequest | "state=" + (.state // ""), "merged=" + (.merged | tostring), "queued=" + (.isInMergeQueue | tostring), "base=" + (.baseRefName // "")
--- update-branch invocations ---
(none)

########## E. fork-only merge still squashes (no false refusal)
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 
exit: 0
--- stderr ---
verified: https://github.com/example/repo/pull/9 is open and mergeable, with every unwaived required check reported and every unwaived check green at head 5c735f2dfe1de021fc6c112e69863d158400fa33
--- gh invocations (mock forge boundary; empty means no forge write) ---
api repos/example/repo/branches/main
api --paginate repos/example/repo/rules/branches/main
pr merge 9 --repo example/repo --match-head-commit 5c735f2dfe1de021fc6c112e69863d158400fa33 --squash
api graphql -f query=query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){state merged isInMergeQueue baseRefName}}} -F owner=example -F repo=repo -F number=9 --jq .data.repository.pullRequest | "state=" + (.state // ""), "merged=" + (.merged | tostring), "queued=" + (.isInMergeQueue | tostring), "base=" + (.baseRefName // "")
--- update-branch invocations ---
(none)

########## F. forge head absent from checkout but fetchable from origin is refused
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 
exit: 1
--- stderr ---
verified: https://github.com/example/repo/pull/9 is open and mergeable, with every unwaived required check reported and every unwaived check green at head 7af5d0995c902a21beb5ae9bad3eec8f8439274d
error: refusing to squash https://github.com/example/repo/pull/9: this pull request lands a merge from an upstream ref, and that merge method would drop its upstream ancestry; pass -- --merge to land it as a true merge
--- gh invocations (mock forge boundary; empty means no forge write) ---
api repos/example/repo/branches/main
api --paginate repos/example/repo/rules/branches/main
--- update-branch invocations ---
(none)

########## G. behind PR: refusal precedes the --update-branch write
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 --update-branch
exit: 1
--- stderr ---
verified: https://github.com/example/repo/pull/9 is open and mergeable, with every unwaived required check reported and every unwaived check green at head 4a3e2951d38cc1279214876e7d857c734692ac3f
error: refusing to squash https://github.com/example/repo/pull/9: this pull request lands a merge from an upstream ref, and that merge method would drop its upstream ancestry; pass -- --merge to land it as a true merge
--- gh invocations (mock forge boundary; empty means no forge write) ---
api repos/example/repo/branches/main
api --paginate repos/example/repo/rules/branches/main
--- update-branch invocations ---
(none)

########## H. stale local base: landed sync merge is not blamed on this PR
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 
exit: 0
--- stderr ---
verified: https://github.com/example/repo/pull/9 is open and mergeable, with every unwaived required check reported and every unwaived check green at head fbdd0722c5d190b102a688df97a4b8f7398a3820
--- gh invocations (mock forge boundary; empty means no forge write) ---
api repos/example/repo/branches/main
api --paginate repos/example/repo/rules/branches/main
pr merge 9 --repo example/repo --match-head-commit fbdd0722c5d190b102a688df97a4b8f7398a3820 --squash
api graphql -f query=query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){state merged isInMergeQueue baseRefName}}} -F owner=example -F repo=repo -F number=9 --jq .data.repository.pullRequest | "state=" + (.state // ""), "merged=" + (.merged | tostring), "queued=" + (.isInMergeQueue | tostring), "base=" + (.baseRefName // "")
--- update-branch invocations ---
(none)

########## I. no upstream remote or ref: guard steps aside and squashes
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 
exit: 0
--- stderr ---
verified: https://github.com/example/repo/pull/9 is open and mergeable, with every unwaived required check reported and every unwaived check green at head 119a0da023c0cde921486c5e45a2d94afc59c628
--- gh invocations (mock forge boundary; empty means no forge write) ---
api repos/example/repo/branches/main
api --paginate repos/example/repo/rules/branches/main
pr merge 9 --repo example/repo --match-head-commit 119a0da023c0cde921486c5e45a2d94afc59c628 --squash
api graphql -f query=query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){state merged isInMergeQueue baseRefName}}} -F owner=example -F repo=repo -F number=9 --jq .data.repository.pullRequest | "state=" + (.state // ""), "merged=" + (.merged | tostring), "queued=" + (.isInMergeQueue | tostring), "base=" + (.baseRefName // "")
--- update-branch invocations ---
(none)

########## J. upstream source present but head unreadable: fail closed
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 
exit: 1
--- stderr ---
verified: https://github.com/example/repo/pull/9 is open and mergeable, with every unwaived required check reported and every unwaived check green at head e4561c3d49023ccdb6c3bf97e48268520e101ad0
error: refusing to squash https://github.com/example/repo/pull/9: could not check whether this pull request lands a merge from an upstream ref (the pull request head could not be fetched from origin); pass -- --merge to land it as a true merge
--- gh invocations (mock forge boundary; empty means no forge write) ---
api repos/example/repo/branches/main
api --paginate repos/example/repo/rules/branches/main
--- update-branch invocations ---
(none)

===== done =====
```
</details>
<details>
<summary>Evidence: Squash-guard scenario summary</summary>

Source: [Squash-guard scenario summary](https://github.com/sKeLe100/firstmate/blob/a589cb8c0e4a6f4c44746f1a70de2c1a943a903f/.no-mistakes/evidence/fm/refork-reanchor/squash-guard-summary.txt)

`Per-scenario exit codes, the exact refusal/success diagnostic, whether any gh pr merge was issued, and whether --update-branch was touched.`

```text

########## A. default squash over an upstream merge is refused
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 
exit: 1
  error: refusing to squash https://github.com/example/repo/pull/9: this pull request lands a merge from an upstream ref, and that merge method would drop its upstream ancestry; pass -- --merge to land it as a true merge
  update-branch: none

########## B. explicit --squash over an upstream merge is refused
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 -- --squash
exit: 1
  error: refusing to squash https://github.com/example/repo/pull/9: this pull request lands a merge from an upstream ref, and that merge method would drop its upstream ancestry; pass -- --merge to land it as a true merge
  update-branch: none

########## C. --rebase over an upstream merge is refused
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 -- --rebase
exit: 1
  error: refusing to rebase https://github.com/example/repo/pull/9: this pull request lands a merge from an upstream ref, and that merge method would drop its upstream ancestry; pass -- --merge to land it as a true merge
  update-branch: none

########## D. -- --merge over an upstream merge proceeds
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 -- --merge
exit: 0
  forge write: pr merge 9 --repo example/repo --match-head-commit 1d06c52eeca72dca3e838dd02134fcd44ce4c291 --merge
  update-branch: none

########## E. fork-only merge still squashes (no false refusal)
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 
exit: 0
  forge write: pr merge 9 --repo example/repo --match-head-commit 5c735f2dfe1de021fc6c112e69863d158400fa33 --squash
  update-branch: none

########## F. forge head absent from checkout but fetchable from origin is refused
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 
exit: 1
  error: refusing to squash https://github.com/example/repo/pull/9: this pull request lands a merge from an upstream ref, and that merge method would drop its upstream ancestry; pass -- --merge to land it as a true merge
  update-branch: none

########## G. behind PR: refusal precedes the --update-branch write
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 --update-branch
exit: 1
  error: refusing to squash https://github.com/example/repo/pull/9: this pull request lands a merge from an upstream ref, and that merge method would drop its upstream ancestry; pass -- --merge to land it as a true merge
  update-branch: none

########## H. stale local base: landed sync merge is not blamed on this PR
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 
exit: 0
  forge write: pr merge 9 --repo example/repo --match-head-commit fbdd0722c5d190b102a688df97a4b8f7398a3820 --squash
  update-branch: none

########## I. no upstream remote or ref: guard steps aside and squashes
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 
exit: 0
  forge write: pr merge 9 --repo example/repo --match-head-commit 119a0da023c0cde921486c5e45a2d94afc59c628 --squash
  update-branch: none

########## J. upstream source present but head unreadable: fail closed
command: bin/fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9 
exit: 1
  error: refusing to squash https://github.com/example/repo/pull/9: could not check whether this pull request lands a merge from an upstream ref (the pull request head could not be fetched from origin); pass -- --merge to land it as a true merge
  update-branch: none
```
</details>
<details>
<summary>Evidence: Targeted fm-pr-merge suite result</summary>

Source: [Targeted fm-pr-merge suite result](https://github.com/sKeLe100/firstmate/blob/a589cb8c0e4a6f4c44746f1a70de2c1a943a903f/.no-mistakes/evidence/fm/refork-reanchor/fm-pr-merge-targeted-tests.log)

`Full tests/fm-pr-merge.test.sh exit 0, with the 12 guard cases (refuse default/explicit squash, true merge, fork merge, absent head, method spellings/rebase, step-aside, stale base, fail-closed, before update) all ok.`

```text
# Targeted suite: tests/fm-pr-merge.test.sh (exit 0, full file)
# Guard cases selected from the full TAP output:
ok - fm-pr-merge refuses a squash (default or explicit) that would drop upstream ancestry
ok - fm-pr-merge lands an upstream merge as a true merge when asked with -- --merge
ok - fm-pr-merge still squashes a PR whose merge brings in only fork commits
ok - fm-pr-merge refuses a squash when the forge head is absent but fetchable from origin
ok - fm-pr-merge refuses squash method spellings and rebase when an upstream merge is present
ok - fm-pr-merge steps aside when no upstream remote or upstream ref exists
ok - fm-pr-merge steps aside without fetching when no upstream source exists and origin is unusable
ok - fm-pr-merge still squashes an absent head when no upstream source exists
ok - fm-pr-merge measures the squash guard from the live base, not a stale local ref
ok - fm-pr-merge refuses when an upstream remote exists but no upstream ref can be compared
ok - fm-pr-merge refuses rather than silently squashing when an upstream source makes an unreadable head undecidable
ok - fm-pr-merge refuses a squash over an upstream merge before updating a behind branch

# Full-file tail:
ok - fm-pr-merge still squashes a PR whose merge brings in only fork commits
ok - fm-pr-merge refuses a squash when the forge head is absent but fetchable from origin
ok - fm-pr-merge refuses squash method spellings and rebase when an upstream merge is present
ok - fm-pr-merge steps aside when no upstream remote or upstream ref exists
ok - fm-pr-merge steps aside without fetching when no upstream source exists and origin is unusable
ok - fm-pr-merge still squashes an absent head when no upstream source exists
ok - fm-pr-merge measures the squash guard from the live base, not a stale local ref
ok - fm-pr-merge refuses when an upstream remote exists but no upstream ref can be compared
ok - fm-pr-merge refuses rather than silently squashing when an upstream source makes an unreadable head undecidable
ok - fm-pr-merge refuses a squash over an upstream merge before updating a behind branch
ok - fm-pr-merge checks gitignored paths before the branch update and again on the updated head
ok - fm-pr-merge fetches an absent head from origin and refuses one it cannot read
ok - fm-pr-merge applies the gitignored-path guard to GitLab diffs
ok - fm-pr-merge applies the gitignored-path guard to every Forgejo file page
ok - fm-pr-merge squash-merges with the PR title and only its What Changed section when opted in
ok - fm-pr-merge reads the What Changed section from a CRLF PR body
ok - fm-pr-merge keeps the repository's squash text when not opted in, the section is absent or empty, the PR text is unreadable, or the method is merge or rebase
ok - fm-pr-merge never adds the PR summary when the caller passed its own subject or body
ok - fm-pr-merge leaves GitLab and Forgejo merges unchanged under the squash-summary opt-in
ok - fm-pr-merge ignores headings inside fenced code, and treats a backtick run holding a backtick as inline code, when reading the What Changed section
```
</details>
<details>
<summary>Evidence: Configured --changed run summary</summary>

Source: [Configured --changed run summary](https://github.com/sKeLe100/firstmate/blob/a589cb8c0e4a6f4c44746f1a70de2c1a943a903f/.no-mistakes/evidence/fm/refork-reanchor/configured-changed-run-summary.log)

`Completed configured command exit 0: FM_TEST_SUMMARY total=24 failed=0 skipped_gate=0 duration_ms=2406115.`

```text
# Configured test command (completed run):
# bin/fm-test-run.sh --changed --exclude-family real-herdr-gated --exclude-quarantined --pc02-if-idle
# exit=0

FM_TEST_END 2026-12-05T20:42:08Z tests/fm-review-diff.test.sh exit=0 duration_ms=29096 gate_skip=false
FM_TEST_END 2026-12-05T20:42:51Z tests/fm-park.test.sh exit=0 duration_ms=72413 gate_skip=false
FM_TEST_END 2026-12-05T20:43:09Z tests/fm-x-mode.test.sh exit=0 duration_ms=60489 gate_skip=false
FM_TEST_END 2026-12-05T20:44:19Z tests/fm-test-run.test.sh exit=0 duration_ms=159515 gate_skip=false
FM_TEST_END 2026-12-05T20:54:08Z tests/fm-pr-merge.test.sh exit=0 duration_ms=748561 gate_skip=false
FM_TEST_END 2026-12-05T20:56:59Z tests/fm-captain-hold-reconcile.test.sh exit=0 duration_ms=171692 gate_skip=false
FM_TEST_END 2026-12-05T20:57:09Z tests/fm-captain-hold-merge-teardown.test.sh exit=0 duration_ms=181010 gate_skip=false
FM_TEST_END 2026-12-05T21:01:07Z tests/fm-captain-hold-lifecycle.test.sh exit=0 duration_ms=419575 gate_skip=false
FM_TEST_END 2026-12-05T21:01:25Z tests/fm-teardown-browsers.test.sh exit=0 duration_ms=17498 gate_skip=false
FM_TEST_END 2026-12-05T21:01:31Z tests/fm-pipeline-spend.test.sh exit=0 duration_ms=5861 gate_skip=false
FM_TEST_END 2026-12-05T21:01:32Z tests/fm-check-unregister.test.sh exit=0 duration_ms=1131 gate_skip=false
FM_TEST_END 2026-12-05T21:01:34Z tests/fm-pr-state.test.sh exit=0 duration_ms=1753 gate_skip=false
FM_TEST_END 2026-12-05T21:01:35Z tests/fm-pr-reviewers.test.sh exit=0 duration_ms=1420 gate_skip=false
FM_TEST_END 2026-12-05T21:02:27Z tests/fm-pr-health.test.sh exit=0 duration_ms=79480 gate_skip=false
FM_TEST_END 2026-12-05T21:11:19Z tests/fm-teardown.test.sh exit=0 duration_ms=611302 gate_skip=false
FM_TEST_END 2026-12-05T21:12:24Z tests/fm-pr-check-security.test.sh exit=0 duration_ms=676467 gate_skip=false
FM_TEST_END 2026-12-05T21:12:40Z tests/fm-test-fixtures.test.sh exit=0 duration_ms=16597 gate_skip=false
FM_TEST_END 2026-12-05T21:13:03Z tests/fm-branch-supervision.test.sh exit=0 duration_ms=39652 gate_skip=false
FM_TEST_END 2026-12-05T21:14:11Z tests/fm-pi-branch-extension.test.sh exit=0 duration_ms=107135 gate_skip=false
FM_TEST_END 2026-12-05T21:14:26Z tests/fm-afk-contract.test.sh exit=0 duration_ms=15183 gate_skip=false
FM_TEST_END 2026-12-05T21:14:42Z tests/fm-ci-workflow.test.sh exit=0 duration_ms=15844 gate_skip=false
FM_TEST_END 2026-12-05T21:19:28Z tests/fm-pc02-test-offload.test.sh exit=0 duration_ms=286318 gate_skip=false
FM_TEST_END 2026-12-05T21:21:23Z tests/fm-test-compute.test.sh exit=0 duration_ms=114970 gate_skip=false
FM_TEST_END 2026-12-05T21:21:38Z tests/fm-test-lib-watchdog-reap.test.sh exit=0 duration_ms=14633 gate_skip=false
FM_TEST_SUMMARY total=24 failed=0 skipped_gate=0 duration_ms=2406115
FM_TEST_SUMMARY_FAMILY family=afk count=1 duration_ms=15183 failed=0
FM_TEST_SUMMARY_FAMILY family=pr-forge count=12 duration_ms=2305471 failed=0
FM_TEST_SUMMARY_FAMILY family=pure-contract-unit count=4 duration_ms=931792 failed=0
FM_TEST_SUMMARY_FAMILY family=standalone count=3 duration_ms=163384 failed=0
FM_TEST_SUMMARY_FAMILY family=unclassified count=4 duration_ms=431765 failed=0
```
</details>
<details>
<summary>Evidence: Re-anchor git history verification</summary>

Source: [Re-anchor git history verification](https://github.com/sKeLe100/firstmate/blob/a589cb8c0e4a6f4c44746f1a70de2c1a943a903f/.no-mistakes/evidence/fm/refork-reanchor/reanchor-git-history.txt)

`7b234520 has parents c036696d and 427056c4, its tree equals c036696d's tree (git diff --exit-code 0), and git merge-base HEAD 427056c4 is 427056c4.`

```text
# Re-anchor commit recorded on the task branch (intent step 1)
# Surface: the persisted git history of the run worktree, inspected with git.

$ git rev-list --parents -n 1 7b234520
7b234520bf0bc2404fbf8bbce7d1669a1a919f00 c036696dfb54f102bc10fc034ddfdb10e52dc331 427056c4181c41074ad24f051f79919330df0fa5

$ git show -s --format="commit %H%nparents %P%ntree %T%nsubject %s" 7b234520
commit 7b234520bf0bc2404fbf8bbce7d1669a1a919f00
parents c036696dfb54f102bc10fc034ddfdb10e52dc331 427056c4181c41074ad24f051f79919330df0fa5
tree 3b8676b4059c427686d2fcddbfd71e5d7f5d2409
subject Re-anchor upstream ancestry from PR #322 (tree unchanged)

$ git rev-parse 7b234520^{tree} <first-parent>^{tree}
re-anchor tree: 3b8676b4059c427686d2fcddbfd71e5d7f5d2409
first-parent tree: 3b8676b4059c427686d2fcddbfd71e5d7f5d2409

$ git diff --stat <first-parent> 7b234520   # empty proves no file changed
(no output above means the re-anchor changed no files)

$ git diff --exit-code <first-parent> 7b234520; echo $?
exit=0

$ git merge-base HEAD 427056c4
427056c4181c41074ad24f051f79919330df0fa5

$ git merge-base --is-ancestor 427056c4 HEAD; echo $?
exit=0

$ git log --oneline --decorate -4
ce1a9b2a (HEAD) no-mistakes(review): Fix sync-merge guard base and fetch order
807ea42b no-mistakes(review): Fix sync-merge guard ordering, fetch, and tests
2021671d (fm/refork-reanchor) Merge remote-tracking branch 'origin/main' into fm/refork-reanchor
b0e6937d fix(bin): refuse squash-merging sync PRs with upstream merge commits

# Note: this worktree has no upstream remote or refs/remotes/upstream/*,
# so the named upstream/main tip cannot be read here. The recorded second
# parent of the re-anchor merge is exactly 427056c4, and it is now an
# ancestor of HEAD, which is the locally observable re-anchor contract.
```
</details>

- Outcome: ⚠️ 1 error across 1 run (1h49m21s)

## Pipeline

Updates from [git push no-mistakes](https://github.com/kunchenguid/no-mistakes)

<!-- no-mistakes-pipeline-attestation:v1 {"head_sha":"bb4349a3aae60f9e4bf218da3406a7426027a9f5","steps":[{"step":"intent","status":"completed"},{"step":"rebase","status":"completed"},{"step":"review","status":"completed"},{"step":"test","status":"completed","override_reason":"configured test command failed with exit code 75"},{"step":"document","status":"completed"},{"step":"lint","status":"completed"},{"step":"push","status":"completed"},{"step":"pr","status":"running"},{"step":"ci","status":"pending"}]} -->

<details>
<summary>✅ **Intent** - passed</summary>

✅ No issues found.
</details>

<details>
<summary>✅ **Rebase** - passed</summary>

✅ No issues found.
</details>

<details>
<summary>⚠️ **Review** - 9 issues (7 warnings, 2 infos)</summary>

- ⚠️ `bin/fm-pr-merge.sh:2133` - The squash guard runs after `github_update_behind_branch`, so a behind PR merged with `--update-branch` has two problems. (1) If the guard is going to refuse, GitHub has already moved the PR branch and started a new CI run before the refusal. (2) The guard then checks the head GitHub just created on its side. The project checkout never has that commit, so fm_pr_head_upstream_merge always takes the throwaway-repo path (bin/fm-pr-merge.sh:1716-1734). That path does a full, non-shallow fetch of the PR head&#39;s whole history from origin, plus every upstream branch. It does this for every behind squash merge, including ordinary fork PRs whenever an upstream remote exists, and it holds the merge/away locks the whole time with no time limit. That is a performance regression on the routine `--update-branch` path. The same path also ignores the project&#39;s own refs/remotes/upstream/* and refs/heads/upstream/* (the for-each-ref at 1752-1754 runs only in the temp repo). So when the head is not local and no remote is named `upstream`, the guard returns 1 and allows the squash, which contradicts the header&#39;s &#39;an upstream/* ref … in the task&#39;s project checkout&#39; (1024-1029). Suggested fix: run github_refuse_squash_over_upstream_merge before the `FM_PR_GITHUB_BEHIND` / update-branch block, against the head it had before the update. GitHub&#39;s update only adds a merge whose second parent is the base, so the upstream merge is already in the old head. For heads that really are absent, let the temp repo borrow the project&#39;s objects (objects/info/alternates), fetch only the PR head, and read upstream refs from the project, instead of re-downloading origin and upstream.
- ⚠️ `bin/fm-pr-merge.sh:1800` - When fm_pr_head_upstream_merge returns 2 (fetching the absent head from origin fails, fetching upstream fails, the base ref is missing, or merge-base/rev-list fails), `|| return 0` lets the squash go ahead with no message at all. Concrete case: a sync PR is behind, the caller passes `--update-branch` but not `--merge`, and the throwaway fetch of refs/pull/N/head or of upstream fails because of a network error or auth. The guard steps aside silently and gh squashes the upstream merge, which is exactly what this change exists to prevent. The header documents stepping aside on purpose, but the repository&#39;s bin/*.sh review instruction says &#39;a failure mode refuses with a concrete diagnostic rather than silently continuing&#39;. A human needs to decide: refuse (or at least warn) when the guard can&#39;t decide but upstream refs or an upstream remote exist, or keep failing open. If it stays fail-open, it should at least print a warning naming what could not be read.
- ⚠️ `bin/fm-pr-merge.sh:1795` - The guard only checks for a squash (`&#39;&#39;|[sS][qQ][uU][aA][sS][hH]`) and returns 0 for anything else, including `--rebase`. A GitHub rebase merge flattens the PR&#39;s commits and drops merge commits too, so `-- --rebase` on a sync PR loses the upstream ancestry in the same way and the next sync will re-conflict. The intent&#39;s stated goal is that &#39;sync PRs always land as true merges instead of squashes&#39;, but criterion 2 names only squash. Should the guard also refuse a rebase (narrowest form: allow only `merge` when an upstream merge is present)?
- ⚠️ `tests/fm-pr-merge.test.sh:6034` - All three new tests use a project that already has the head locally. Untested: (a) the throwaway-repo path taken when the head is not local, which is what happens after `--update-branch` and is the main production path for behind sync PRs; (b) the documented deliberate behaviour that the guard steps aside when the head or upstream refs can&#39;t be read (header lines 30-32). The tests/*.test.sh instruction requires a test pinning each documented limitation; (c) the `--method squash` / `--method=squash` spellings that caller_merge_method accepts. Add: a case where the forge head is absent from the project but fetchable from the origin fixture, which must still refuse; and a case with no upstream refs or an unreadable head, which must squash, so that whichever fail-open/fail-closed choice is made gets pinned.

🔧 Fix applied.
7 issues (6 warnings, 1 info) still open:

- ⚠️ `bin/fm-pr-merge.sh:2133` - The squash guard runs after `github_update_behind_branch`, so a behind PR merged with `--update-branch` has two problems. (1) If the guard is going to refuse, GitHub has already moved the PR branch and started a new CI run before the refusal. (2) The guard then checks the head GitHub just created on its side. The project checkout never has that commit, so fm_pr_head_upstream_merge always takes the throwaway-repo path (bin/fm-pr-merge.sh:1716-1734). That path does a full, non-shallow fetch of the PR head&#39;s whole history from origin, plus every upstream branch. It does this for every behind squash merge, including ordinary fork PRs whenever an upstream remote exists, and it holds the merge/away locks the whole time with no time limit. That is a performance regression on the routine `--update-branch` path. The same path also ignores the project&#39;s own refs/remotes/upstream/* and refs/heads/upstream/* (the for-each-ref at 1752-1754 runs only in the temp repo). So when the head is not local and no remote is named `upstream`, the guard returns 1 and allows the squash, which contradicts the header&#39;s &#39;an upstream/* ref … in the task&#39;s project checkout&#39; (1024-1029). Suggested fix: run github_refuse_squash_over_upstream_merge before the `FM_PR_GITHUB_BEHIND` / update-branch block, against the head it had before the update. GitHub&#39;s update only adds a merge whose second parent is the base, so the upstream merge is already in the old head. For heads that really are absent, let the temp repo borrow the project&#39;s objects (objects/info/alternates), fetch only the PR head, and read upstream refs from the project, instead of re-downloading origin and upstream.
- ⚠️ `bin/fm-pr-merge.sh:1800` - When fm_pr_head_upstream_merge returns 2 (fetching the absent head from origin fails, fetching upstream fails, the base ref is missing, or merge-base/rev-list fails), `|| return 0` lets the squash go ahead with no message at all. Concrete case: a sync PR is behind, the caller passes `--update-branch` but not `--merge`, and the throwaway fetch of refs/pull/N/head or of upstream fails because of a network error or auth. The guard steps aside silently and gh squashes the upstream merge, which is exactly what this change exists to prevent. The header documents stepping aside on purpose, but the repository&#39;s bin/*.sh review instruction says &#39;a failure mode refuses with a concrete diagnostic rather than silently continuing&#39;. A human needs to decide: refuse (or at least warn) when the guard can&#39;t decide but upstream refs or an upstream remote exist, or keep failing open. If it stays fail-open, it should at least print a warning naming what could not be read.
- ⚠️ `bin/fm-pr-merge.sh:1795` - The guard only checks for a squash (`&#39;&#39;|[sS][qQ][uU][aA][sS][hH]`) and returns 0 for anything else, including `--rebase`. A GitHub rebase merge flattens the PR&#39;s commits and drops merge commits too, so `-- --rebase` on a sync PR loses the upstream ancestry in the same way and the next sync will re-conflict. The intent&#39;s stated goal is that &#39;sync PRs always land as true merges instead of squashes&#39;, but criterion 2 names only squash. Should the guard also refuse a rebase (narrowest form: allow only `merge` when an upstream merge is present)?
- ⚠️ `tests/fm-pr-merge.test.sh:6034` - All three new tests use a project that already has the head locally. Untested: (a) the throwaway-repo path taken when the head is not local, which is what happens after `--update-branch` and is the main production path for behind sync PRs; (b) the documented deliberate behaviour that the guard steps aside when the head or upstream refs can&#39;t be read (header lines 30-32). The tests/*.test.sh instruction requires a test pinning each documented limitation; (c) the `--method squash` / `--method=squash` spellings that caller_merge_method accepts. Add: a case where the forge head is absent from the project but fetchable from the origin fixture, which must still refuse; and a case with no upstream refs or an unreadable head, which must squash, so that whichever fail-open/fail-closed choice is made gets pinned.
- ⚠️ `bin/fm-pr-merge.sh:1746` - fm_pr_head_upstream_merge reads the base from the project checkout&#39;s own refs/remotes/origin/$base, falling back to refs/heads/$base (lines 1746-1751). It never refreshes that ref and never asks GitHub for the base, yet it uses it as the lower bound of `rev-list --merges merge_base..head`. If the local origin/main is older than the main the PR head already contains, every merge GitHub has landed on main since then counts as &#39;added by this PR&#39;. Now that sync PRs land as true merges, that includes the sync merge, whose second parent is an upstream commit. Concrete sequence on the documented update-branch path: (1) a sync PR, or this re-anchor PR, lands on GitHub as a true merge, so a feature PR goes BEHIND. (2) `fm-pr-merge --update-branch` runs. The guard passes on the old head and GitHub merges the new main into the head, but checks are not ready, so github_update_behind_branch exits with &#39;run the merge again once its checks pass&#39;. (3) The operator reruns. The new head exists only on GitHub, so the temp repo fetches it, but base_sha is still the stale local origin/main. The range now includes the sync merge, and the guard refuses to squash an ordinary feature PR, telling the operator to `-- --merge` it. That is a wrong result (a feature PR forced into a true merge) with no error. This round-2 code introduced it: the absent-head path and its base lookup came from the fix for guard-after-update-branch. The same stale-base read affects the head-local path whenever the project has not fetched since main moved. Fix: compute the range against the live base. For example, fetch `refs/heads/$base` from origin in the same narrow fetch used for the head (and also in the head-local case), or compare against the base OID GitHub reports. Do not use the unrefreshed local ref.
- ⚠️ `tests/fm-pr-merge.test.sh:6178` - Both refusal messages contain &#39;pass -- --merge&#39;: the &#39;lands a merge from an upstream ref&#39; refusal (rc 0) and the &#39;could not check ...&#39; fail-closed refusal (rc 2). Every refusal test also leaves refs/remotes/upstream/main in place, so fm_pr_has_upstream_source is true. As a result, each detection test passes even if detection is broken and the guard simply fails closed. The weakest case is test_squash_of_absent_upstream_merge_is_refused (line 6178), the round-1 requested test of the alternates fetch path. If the fetch, the alternates file, or the merge-base inside the temp repo were broken, it would still get exit 1 and the same &#39;pass -- --merge&#39; text. Plausible wrong behavior these tests would accept: fm_pr_head_upstream_merge always returns 2. Each detection test should assert the detection text (&#39;lands a merge from an upstream ref&#39;) and assert that &#39;could not check&#39; is absent. Sites: tests/fm-pr-merge.test.sh:6090 and :6102 (default and explicit squash), :6178 (absent head), :6192/:6202/:6212 (--method squash, --method=squash, --rebase), :6292 (precedes branch update). These tests were added in round 1 and in the round-2 fix. Related gap: test_squash_steps_aside_without_upstream_source (:6219) covers only the rc=1 path (head readable, no merges compared). It does not cover the documented step-aside after a failure (head unreadable or origin fetch failing, with no upstream remote and no upstream refs, which must still squash), which round 1 asked to be pinned.
- ℹ️ `bin/fm-pr-merge.sh:1714` - When the head is absent, fm_pr_head_upstream_merge creates a temp repo and fetches refs/pull/N/head from origin (lines 1714-1742) before it checks whether any upstream ref or upstream remote exists (lines 1768-1779). If neither exists, the answer is always &#39;step aside&#39;, so ordinary forks with no upstream configured pay a network fetch on every merge whose head is absent, and in practice that fetch decides nothing. fm_pr_has_upstream_source (1820-1825) also restates the same remote/for-each-ref test that is inlined at 1768-1779. Simplification: in github_refuse_squash_over_upstream_merge, call fm_pr_has_upstream_source first and return 0 when it is false. Then remove the inline no-refs/no-remote branch from fm_pr_head_upstream_merge, keeping only the &#39;remote but no refs&#39; case that returns 2. This code was introduced in the round-2 fix.

🔧 Fix applied.
9 issues (7 warnings, 2 infos) still open:

- ⚠️ `bin/fm-pr-merge.sh:2133` - The squash guard runs after `github_update_behind_branch`, so a behind PR merged with `--update-branch` has two problems. (1) If the guard is going to refuse, GitHub has already moved the PR branch and started a new CI run before the refusal. (2) The guard then checks the head GitHub just created on its side. The project checkout never has that commit, so fm_pr_head_upstream_merge always takes the throwaway-repo path (bin/fm-pr-merge.sh:1716-1734). That path does a full, non-shallow fetch of the PR head&#39;s whole history from origin, plus every upstream branch. It does this for every behind squash merge, including ordinary fork PRs whenever an upstream remote exists, and it holds the merge/away locks the whole time with no time limit. That is a performance regression on the routine `--update-branch` path. The same path also ignores the project&#39;s own refs/remotes/upstream/* and refs/heads/upstream/* (the for-each-ref at 1752-1754 runs only in the temp repo). So when the head is not local and no remote is named `upstream`, the guard returns 1 and allows the squash, which contradicts the header&#39;s &#39;an upstream/* ref … in the task&#39;s project checkout&#39; (1024-1029). Suggested fix: run github_refuse_squash_over_upstream_merge before the `FM_PR_GITHUB_BEHIND` / update-branch block, against the head it had before the update. GitHub&#39;s update only adds a merge whose second parent is the base, so the upstream merge is already in the old head. For heads that really are absent, let the temp repo borrow the project&#39;s objects (objects/info/alternates), fetch only the PR head, and read upstream refs from the project, instead of re-downloading origin and upstream.
- ⚠️ `bin/fm-pr-merge.sh:1800` - When fm_pr_head_upstream_merge returns 2 (fetching the absent head from origin fails, fetching upstream fails, the base ref is missing, or merge-base/rev-list fails), `|| return 0` lets the squash go ahead with no message at all. Concrete case: a sync PR is behind, the caller passes `--update-branch` but not `--merge`, and the throwaway fetch of refs/pull/N/head or of upstream fails because of a network error or auth. The guard steps aside silently and gh squashes the upstream merge, which is exactly what this change exists to prevent. The header documents stepping aside on purpose, but the repository&#39;s bin/*.sh review instruction says &#39;a failure mode refuses with a concrete diagnostic rather than silently continuing&#39;. A human needs to decide: refuse (or at least warn) when the guard can&#39;t decide but upstream refs or an upstream remote exist, or keep failing open. If it stays fail-open, it should at least print a warning naming what could not be read.
- ⚠️ `bin/fm-pr-merge.sh:1795` - The guard only checks for a squash (`&#39;&#39;|[sS][qQ][uU][aA][sS][hH]`) and returns 0 for anything else, including `--rebase`. A GitHub rebase merge flattens the PR&#39;s commits and drops merge commits too, so `-- --rebase` on a sync PR loses the upstream ancestry in the same way and the next sync will re-conflict. The intent&#39;s stated goal is that &#39;sync PRs always land as true merges instead of squashes&#39;, but criterion 2 names only squash. Should the guard also refuse a rebase (narrowest form: allow only `merge` when an upstream merge is present)?
- ⚠️ `tests/fm-pr-merge.test.sh:6034` - All three new tests use a project that already has the head locally. Untested: (a) the throwaway-repo path taken when the head is not local, which is what happens after `--update-branch` and is the main production path for behind sync PRs; (b) the documented deliberate behaviour that the guard steps aside when the head or upstream refs can&#39;t be read (header lines 30-32). The tests/*.test.sh instruction requires a test pinning each documented limitation; (c) the `--method squash` / `--method=squash` spellings that caller_merge_method accepts. Add: a case where the forge head is absent from the project but fetchable from the origin fixture, which must still refuse; and a case with no upstream refs or an unreadable head, which must squash, so that whichever fail-open/fail-closed choice is made gets pinned.
- ⚠️ `bin/fm-pr-merge.sh:1746` - fm_pr_head_upstream_merge reads the base from the project checkout&#39;s own refs/remotes/origin/$base, falling back to refs/heads/$base (lines 1746-1751). It never refreshes that ref and never asks GitHub for the base, yet it uses it as the lower bound of `rev-list --merges merge_base..head`. If the local origin/main is older than the main the PR head already contains, every merge GitHub has landed on main since then counts as &#39;added by this PR&#39;. Now that sync PRs land as true merges, that includes the sync merge, whose second parent is an upstream commit. Concrete sequence on the documented update-branch path: (1) a sync PR, or this re-anchor PR, lands on GitHub as a true merge, so a feature PR goes BEHIND. (2) `fm-pr-merge --update-branch` runs. The guard passes on the old head and GitHub merges the new main into the head, but checks are not ready, so github_update_behind_branch exits with &#39;run the merge again once its checks pass&#39;. (3) The operator reruns. The new head exists only on GitHub, so the temp repo fetches it, but base_sha is still the stale local origin/main. The range now includes the sync merge, and the guard refuses to squash an ordinary feature PR, telling the operator to `-- --merge` it. That is a wrong result (a feature PR forced into a true merge) with no error. This round-2 code introduced it: the absent-head path and its base lookup came from the fix for guard-after-update-branch. The same stale-base read affects the head-local path whenever the project has not fetched since main moved. Fix: compute the range against the live base. For example, fetch `refs/heads/$base` from origin in the same narrow fetch used for the head (and also in the head-local case), or compare against the base OID GitHub reports. Do not use the unrefreshed local ref.
- ⚠️ `tests/fm-pr-merge.test.sh:6178` - Both refusal messages contain &#39;pass -- --merge&#39;: the &#39;lands a merge from an upstream ref&#39; refusal (rc 0) and the &#39;could not check ...&#39; fail-closed refusal (rc 2). Every refusal test also leaves refs/remotes/upstream/main in place, so fm_pr_has_upstream_source is true. As a result, each detection test passes even if detection is broken and the guard simply fails closed. The weakest case is test_squash_of_absent_upstream_merge_is_refused (line 6178), the round-1 requested test of the alternates fetch path. If the fetch, the alternates file, or the merge-base inside the temp repo were broken, it would still get exit 1 and the same &#39;pass -- --merge&#39; text. Plausible wrong behavior these tests would accept: fm_pr_head_upstream_merge always returns 2. Each detection test should assert the detection text (&#39;lands a merge from an upstream ref&#39;) and assert that &#39;could not check&#39; is absent. Sites: tests/fm-pr-merge.test.sh:6090 and :6102 (default and explicit squash), :6178 (absent head), :6192/:6202/:6212 (--method squash, --method=squash, --rebase), :6292 (precedes branch update). These tests were added in round 1 and in the round-2 fix. Related gap: test_squash_steps_aside_without_upstream_source (:6219) covers only the rc=1 path (head readable, no merges compared). It does not cover the documented step-aside after a failure (head unreadable or origin fetch failing, with no upstream remote and no upstream refs, which must still squash), which round 1 asked to be pinned.
- ℹ️ `bin/fm-pr-merge.sh:1714` - When the head is absent, fm_pr_head_upstream_merge creates a temp repo and fetches refs/pull/N/head from origin (lines 1714-1742) before it checks whether any upstream ref or upstream remote exists (lines 1768-1779). If neither exists, the answer is always &#39;step aside&#39;, so ordinary forks with no upstream configured pay a network fetch on every merge whose head is absent, and in practice that fetch decides nothing. fm_pr_has_upstream_source (1820-1825) also restates the same remote/for-each-ref test that is inlined at 1768-1779. Simplification: in github_refuse_squash_over_upstream_merge, call fm_pr_has_upstream_source first and return 0 when it is false. Then remove the inline no-refs/no-remote branch from fm_pr_head_upstream_merge, keeping only the &#39;remote but no refs&#39; case that returns 2. This code was introduced in the round-2 fix.
- ⚠️ `tests/fm-pr-merge.test.sh:6235` - The round-2 regression test for the stale-local-base fix (make_stale_base_upstream_case / test_squash_uses_live_base_not_stale_local_ref) re-clones the project, so the PR head is absent from it. That means the test only exercises the `head_present=false` branch of fm_pr_head_upstream_merge (bin/fm-pr-merge.sh:1755-1762), which fetches the PR ref and the base together. The routine path is the other one: the project checkout already holds the task branch, and the `head_present=true` branch (bin/fm-pr-merge.sh:1748-1754) fetches only refs/heads/$base. No test covers that branch against a stale refs/remotes/origin/&lt;base&gt;. Wrong behavior the test would miss: a later edit that puts the old local origin/&lt;base&gt; lookup back in only the head-present branch would falsely refuse ordinary feature PRs after a true-merge sync lands on main, and this test would still pass. Fix: add a variant of the fixture that keeps the head commit in the project checkout (skip the re-clone, or fetch pr-head into a local branch) while refs/remotes/origin/main stays at old_base, and assert that a squash goes ahead. The oracle is the live origin/main tip that already contains the sync merge. This test was added by the round-2 fixer and only partly closes the stale-local-base-false-refusal finding.
- ℹ️ `bin/fm-pr-merge.sh:1760` - In the absent-head branch, the PR head and refs/heads/$base are fetched in a single `git fetch`. If that fetch fails, the diagnostic always says &#34;the pull request head could not be fetched from origin&#34;, even when the real cause is a missing or renamed base branch. The head-present branch (line 1752) does name the base correctly. The repository&#39;s bin/*.sh instructions ask for a concrete diagnostic. Fix: either word the message to cover both refs (&#34;the pull request head or base branch $base could not be fetched from origin&#34;), or fetch the two refs separately so each failure is named. The existing test test_squash_refuses_when_upstream_head_cannot_be_read greps only for &#39;could not be fetched from origin&#39;, so it would still pass. This was introduced by the round-2 fix.
</details>

<details>
<summary>⚠️ **Test** - 1 error</summary>

- 🚨 configured test command failed with exit code 75
- Live validation: ✅ go - 11 of 12 scenarios driven live against the product

| Scenario | Result | Live | Evidence |
| --- | --- | --- | --- |
| Default squash of a PR whose head lands an upstream merge is refused with the `-- --merge` fix and no forge write | ✅ pass | live | squash-guard-manual-transcript.log scenario A; squash-guard-summary.txt |
| Explicit `--squash`, `--method squash`, and `--method=squash` are all refused over an upstream merge | ✅ pass | live | squash-guard-manual-transcript.log scenario B; fm-pr-merge-targeted-tests.log (squash method spellings case) |
| `--rebase` over an upstream merge is refused rather than dropping the ancestry | ✅ pass | live | squash-guard-manual-transcript.log scenario C; fm-pr-merge-targeted-tests.log (rebase case) |
| `-- --merge` on the same upstream merge proceeds and lands a true merge | ✅ pass | live | squash-guard-manual-transcript.log scenario D; squash-guard-summary.txt |
| A merge that brings in only fork commits is still squashed, so the guard does not over-refuse | ✅ pass | live | squash-guard-manual-transcript.log scenario E; fm-pr-merge-targeted-tests.log (fork merge case) |
| A forge head absent from the checkout but fetchable from origin is still refused (the post-update-branch production path) | ✅ pass | live | squash-guard-manual-transcript.log scenario F; fm-pr-merge-targeted-tests.log (absent head case) |
| A behind PR run with `--update-branch` refuses before the branch is updated | ✅ pass | live | squash-guard-manual-transcript.log scenario G; fm-pr-merge-targeted-tests.log (precedes branch update) |
| A stale local origin/main does not make an ordinary linear PR look like it lands a landed sync merge | ✅ pass | live | squash-guard-manual-transcript.log scenario H; fm-pr-merge-targeted-tests.log (live base case) |
| With no upstream remote or upstream ref, the guard steps aside without fetching, even when origin is unusable | ✅ pass | live | squash-guard-manual-transcript.log scenario I; fm-pr-merge-targeted-tests.log (step-aside cases) |
| When an upstream source exists but the head cannot be read or the refs cannot be compared, the guard fails closed with a named diagnostic | ✅ pass | live | squash-guard-manual-transcript.log scenario J; fm-pr-merge-targeted-tests.log (uncompared source and unreadable head cases) |
| The task branch records 427056c4 as merged with `-s ours`, changes no files, and moves the merge base to 427056c4 | ✅ pass | live | reanchor-git-history.txt |
| The PR body lists the 38 partial/absent #322 commits confirmed against the recorded drop/converge list | ⏸️ untested | no | Tried the run worktree (bounded find for upstream-pending.csv and the audit directories), the branch commits, and the branch diff; no PR body or audit CSV is present. Those data files live outside thi… |

- `bin/fm-test-run.sh --changed --exclude-family real-herdr-gated --exclude-quarantined --pc02-if-idle`
- <code>`bin/fm-test-run.sh --changed --exclude-family real-herdr-gated --exclude-quarantined --pc02-if-idle` (completed run: exit 0, FM_TEST_SUMMARY total=24 failed=0)</code>
- <code>`tests/fm-pr-merge.test.sh` (full file: exit 0, all 12 upstream-merge guard cases pass)</code>
- <code>Manual end-to-end driver of `bin/fm-pr-merge.sh` against disposable local git fixtures with the suite gh mock: default squash, --squash, --rebase, --merge, fork merge, absent head, behind --update-branch, stale base, no upstream source, unreadable head</code>
- <code>`git rev-list --parents -n 1 7b234520`, tree comparison, `git diff --exit-code &lt;first-parent&gt; 7b234520`, and `git merge-base HEAD 427056c4`</code>
</details>

<details>
<summary>⚠️ **Document** - 1 info</summary>

- ℹ️ `docs/gerrit-forge-integration.md:117` - The &#34;shape is load-bearing&#34; list still says only that `bin/fm-pr-merge.sh` defaults a GitHub merge to `--squash`, without noting that a squash or rebase is now refused when the PR lands an upstream merge. The default statement stays true, and the refusal contract is owned by the `fm-pr-merge.sh` header, so the bullet was left alone rather than duplicated; adding a fifth place to this Gerrit-shape argument would expand an unrelated maintainer document.
</details>

<details>
<summary>✅ **Lint** - passed</summary>

✅ No issues found.
</details>

<details>
<summary>✅ **Push** - passed</summary>

✅ No issues found.
</details>

