# Wake-spam follow-ups — live scenario evidence

All scenarios drove the real Firstmate scripts (`bin/fm-wake-drain.sh`,
`bin/fm-inactive-reconcile.sh`, `bin/fm-watch.sh`, and `bin/fm-wake-lib.sh`)
against disposable homes created under `$TMPDIR` and removed by the driver's
EXIT trap. Only external boundaries were fixtures: a canned `fm-crew-state.sh`
verdict, a fake tmux, and non-network `gh`/`curl` stubs that exit non-zero.

| Driver log | Scenarios |
| --- | --- |
| `inactive-outcome-scenarios.log` | S1 annotation-presented outcome not re-queued; S2 routine prose printed by a later annotation keeps the earlier receipt (the head commit's regression); S3 out-of-window terminal outcome still wakes once; S4 capture-only drain is not a presentation; S5 older spawn generation cannot absorb the new outcome; S6 another PR's printed line cannot absorb the run-step outcome; S7 captain-facing non-event prose is recorded once by its annotation and not repeated by the same or a later drain |
| `rearm-resurface-bound-scenarios.log` | S8 real `fm-watch.sh` handling-successor cycles: ordinary rearm-resurface delivered twice, one stalled escalation at the bound (limit 2), then the successor stays live and quiet with the durable wake still queued |
| `f1-wedge-defer-default-off-scenarios.log` | S9 real `fm-watch.sh` wedge/merge-wait ladder: with `config/wedge-defer-validating` absent a green-awaiting-merge stale surfaces and a running validation keeps the unchanged wedge ladder with zero current-state reads; with the flag armed the same merge-wait is absorbed on the long recheck cadence |

Targeted changed behavior suites also ran green:

- `bin/fm-test-run.sh tests/fm-inactive-reconcile.test.sh` — includes the new `test_annotation_receipt_keeps_earlier_presented_outcome`.
- `bin/fm-test-run.sh tests/fm-watch-recovery-loop.test.sh` — includes the new bounded-successor and interrupted-handling resurface cases.
- `bin/fm-test-run.sh tests/fm-pi-branch-extension.test.sh` — branch dispatch still delivers outcomes exactly once.

No transient files were left in the worktree.
