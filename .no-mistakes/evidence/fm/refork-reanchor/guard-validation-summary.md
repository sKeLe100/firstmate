# Validation summary: sync-merge squash guard + upstream re-anchor

Product driven: the real `bin/fm-pr-merge.sh` CLI, once per scenario, against
disposable local git fixtures (git repos + a fake `gh` boundary mock), plus two
runs against the real GitHub origin (read-only fetches) and the persisted git
history of the run worktree for the re-anchor.

| # | Scenario | Result | Evidence |
|---|----------|--------|----------|
| 1 | Re-anchor merge keeps the tree and moves the merge base to 427056c4 | pass | reanchor-git-history.txt |
| 2 | Default squash of a PR that lands an upstream merge is refused with `-- --merge` and no forge write | pass | guard-manual-driver.log A; fm-pr-merge-test.log |
| 3 | `-- --merge` on the same upstream merge lands a true merge | pass | guard-manual-driver.log B |
| 4 | A merge that brings in only fork commits still squashes | pass | fm-pr-merge-test.log (fork case); guard-manual-driver.log F |
| 5 | `--squash`, `--method squash`, `--method=squash`, `--rebase` are all refused | pass | fm-pr-merge-test.log (spellings + rebase case) |
| 6 | Refusal happens before a `--update-branch` write | pass | fm-pr-merge-test.log (precedes branch update) |
| 7 | Head absent from the checkout but fetchable from origin is still refused | pass | fm-pr-merge-test.log (absent head case) |
| 8 | Stale local `origin/main` does not falsely refuse an ordinary linear PR (head present) | pass | guard-manual-driver.log D |
| 9 | Unreadable head / uncomparable upstream refs fail closed with a named cause | pass | fm-pr-merge-test.log (uncompared source, unreadable head) |
| 10 | With no upstream remote or ref the guard steps aside without fetching | pass | fm-pr-merge-test.log (step-aside cases) |
| 11 | Upstream ancestry named only by `refs/heads/upstream/main` is still detected | pass | guard-manual-driver.log C |
| 12 | The real PR #386 head (the re-anchor itself) is refused a squash against live GitHub main | pass | guard-manual-driver.log E |
| 13 | A PR that merges the fork's own live main is not mistaken for upstream ancestry | pass | guard-manual-driver.log F |
| 14 | PR body lists the 38 partial/absent #322 commits | untested | pr386-body-sections.txt, pr386-body.md |
