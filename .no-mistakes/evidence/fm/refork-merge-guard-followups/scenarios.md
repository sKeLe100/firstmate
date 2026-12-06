# Live validation: fm-pr-merge upstream-merge guard follow-ups

Change under test: `bin/fm-pr-merge.sh` (base `b361f0b` -> target `23ca124`) and `tests/fm-pr-merge.test.sh`.

Intent items exercised: (1) the stale-base case now covers the head-present path as well as the
absent-head path, and (2) the absent-head fetch failure names the ref that actually failed (base
branch vs pull request head) instead of always blaming the PR head. Recorded human decision:
F1-F3 were deferred, so they are out of scope for this validation.

How it was driven: `drive.sh` in this evidence directory builds a disposable local fixture per
scenario (a bare `origin` holding `refs/heads/main` and `refs/pull/9/head`, a project checkout
holding `upstream/*` refs, task meta under a throwaway FM_HOME, and a `fakebin` `gh`/`gh-axi` standing
in for the GitHub forge boundary) and runs the real product, `bin/fm-pr-merge.sh`, against it. The
fixtures are the suite's disposable case builders; every assertion below is this driver's own and
comes from the intent, not from the product's code.

## Results on the target commit (23ca124)

| scenario | observable result | verdict |
| --- | --- | --- |
| s1 absent PR head + base ref unreadable at origin | exit 1, refusal says `base branch main could not be fetched from origin`, never mentions the pull request head, no `gh pr merge` | PASS |
| s2 absent PR head + `refs/pull/9/head` unreadable at origin | exit 1, refusal says `the pull request head could not be fetched from origin`, does not blame the base branch, no `gh pr merge` | PASS |
| s3 PR head already in the project checkout, stale local `origin/main`, live base already holds the landed sync merge | guard measures from the live base: exit 0 and `gh pr merge 9 --repo example/repo --match-head-commit <head> --squash` | PASS |
| s4 (adversarial) absent head that really lands an upstream merge | still refused before any forge write: `lands a merge from an upstream ref` + `pass -- --merge`, no `gh pr merge` | PASS |
| s5 (adversarial) head present and the PR itself adds an upstream merge | still refused: `lands a merge from an upstream ref`, no `gh pr merge` | PASS |

## Regression reproduction with the pre-fix script (b361f0b:bin/fm-pr-merge.sh)

Same driver, same fixtures, pre-fix product:

- s1 FAILS pre-fix: the refusal for an unreadable **base** ref reads
  `(the pull request head could not be fetched from origin)` - exactly the misnaming the change
  fixes. It passes on the target.
- s2, s3, s4, s5 pass pre-fix as well: the head-present stale-base path behaved the same before
  this change (item 1 was a test-coverage gap), and upstream-merge detection was not regressed by
  splitting the fetches.

So the new behavior is attributable to the change and the guard's existing refusals are intact.
