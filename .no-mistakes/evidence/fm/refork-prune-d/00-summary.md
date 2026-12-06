# Live validation: prune fork, category D splits + test-size ceiling removal, category B doc move

Branch fm/refork-prune-d (head f25658ef) over base ca6ac765. All suites below were run through the
repo's own runner (`bin/fm-test-run.sh <script>`) in this worktree; each log records the runner's
`FM_TEST_BEGIN`/`FM_TEST_END` markers with exit codes.

| Drive | Script | Result |
|---|---|---|
| 08 | tests/fm-watch-triage.test.sh (125 cases from inlined library) | exit=0, 1310s |
| 07 | tests/fm-control-relaunch.test.sh (116 cases incl. former account/move-session splits) | exit=0, 314s |
| 10 | tests/fm-teardown.test.sh (173 cases incl. 13 former fm-teardown-*.sh splits) | exit=0, 820s |
| 11 | tests/fm-captain-hold-lifecycle.test.sh (74 cases incl. reconcile/merge-teardown/lib) | exit=0, 1012s |
| 17 | tests/fm-backend-herdr.test.sh (262 cases incl. 4 former *-part.sh bodies) | exit=0, 57s |
| 09 | tests/fm-lint.test.sh (runs bin/fm-lint.sh; test-size guard gone) | exit=0, 146s |
| 06 | tests/fm-test-run.test.sh (coverage/shard/quarantine/clamp contracts) | exit=0, 189s |
| 12 | tests/fm-remote-secondmate-lifecycle-inherit-e2e.test.sh (preserved, unquarantined) | exit=0, 476s |
| 13 | tests/fm-supervision-host-2.test.sh (preserved, unquarantined) | exit=0, 708s |
| 18 | tests/fm-remote-secondmate-lifecycle-supervision-e2e.test.sh (preserved, unquarantined) | exit=0, 785s |
| 15 | tests/fm-teardown-browsers.test.sh | exit=0, 16s |
| 05 | fm-documentation-audiences / fm-upstream-batch / fm-upstream-behind-check / fm-upstream-sync-item / fm-ci-workflow | all exit=0 |

Inspection drives (01-04, 14, 16):
- `--check-coverage`: ok total=429 serial=387 serial_shards=19 serial_max_ms=1196801 <= serial_budget_ms=1200000;
  `portable_serial_timeout_secs` 2394 locally (2x slowest hint) vs 1980 with CI=1 (2400 - 420 reserve).
- `ci.yml` tests-portable-serial `timeout-minutes: 40` (ruby YAML parse) = 1980 + 420 = 2400 s.
- `--list --lane portable-serial --exclude-quarantined`: 16 in-lane quarantine rows reported, the four kept
  scripts (watch-triage-waits, supervision-host-2, remote-secondmate inherit/supervision e2e) still selected,
  no former split `-part.sh`/`-lib.sh`/`fm-teardown-*.sh` member left in the inventory;
  `tests/fm-test-quarantine.tsv` is byte-identical to base (no row retired).
- `--list --changed --base ca6ac765`: 137 suites, 0 `__unmapped__` lines.
- Category B: docs/pc02-*.md|txt, docs/windows-post-update-autorecovery.md deleted from the tracked tree;
  `bin/fm-doc-audience-check.sh` (via tests/fm-documentation-audiences.test.sh) still classifies every
  maintained prose surface exactly once and resolves local links on the real tree.
- Upstream-sync machinery (bin/fm-upstream-batch.sh, -behind-check.sh, -sync-item.sh) still present and green.
