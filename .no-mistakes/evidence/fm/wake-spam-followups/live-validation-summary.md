# Live validation — wake-spam follow-ups (inactive-outcome / rearm-resurface de-duplication)

All live scenarios were driven in this run against the real product binaries from
the gate worktree, each inside a throwaway marked lab home
(`bin/fm-lab-home.sh create` under `/tmp`, removed in the same evidence turn):

- `bin/fm-wake-drain.sh` (real supervisor drain CLI)
- `bin/fm-inactive-reconcile.sh scan --startup` (real reconciler CLI)
- `bin/fm-watch.sh` (real watcher binary, started as a handling successor)

Nothing touched the operator primary checkout, the live fleet home, or the
default tmux/Herdr session. The only external probes replaced by fixtures are the
crew-state probe (`FM_INACTIVE_CREW_STATE_BIN`, the product's documented seam:
it answers "what is the crew's current state") and, for the watcher cycle, a
`tmux` stub on `PATH` plus the `fm-crew-state.sh` stub — both are external tool
boundaries, not the presentation logic under test. The reconcile/drain decision
logic, receipts, queue writes, and watcher resurface bound are the real code.

## Scenarios and observed results

| # | Scenario | Result | Transcript |
|---|----------|--------|------------|
| S1 | Backstop prints a done outcome; later reconcile scan absorbs it with no duplicate `inactive-outcome` wake and retires the receipt as presented | pass | `live-s1-drain.out`, `live-s1-reconcile.err` |
| S2 | Outcome backstop saturated (byte cap omits the done line); direct signal annotation prints it; after acknowledgement the reconcile scan absorbs it and queues nothing | pass | `live-s2-drain.out`, `live-s2-reconcile.err` |
| S3 | Adversarial: capture-only drain (`FM_WAKE_DRAIN_CAPTURE_ONLY=1`) prints the line into discarded output — reconcile still mints exactly one wake with a pending receipt | pass | `live-s3-captured.out`, `live-s3-reconcile.err` |
| S4 | Adversarial: routine non-captain-relevant prose appended after the done line; nothing printed it, so reconcile still delivers exactly one wake | pass | `live-s4-drain.out` |
| S5 | Adversarial: captain-relevant prose after a printed outcome — drain 2 and 3 do not reprint it (no unbounded re-presentation), and reconcile mints exactly one wake (the accepted single duplicate trade) | pass | `live-s5-drain{1,2,3}.out` |
| S6 | Adversarial: same done line from a new `spawn_gen` — the stale receipt does not suppress the new incarnation's outcome; one wake, pending receipt | pass | `live-s6-drain.out`, `live-s6-reconcile.err` |
| S7 | Adversarial: printed line names pull/1 while the outcome's PR is pull/2 — the foreign-PR line does not retire this outcome; one wake | pass | `live-s7-drain.out`, `live-s7-reconcile.err` |
| W1 | Real `bin/fm-watch.sh` handling successor over an unchanged, undrained queue (`FM_REARM_RESURFACE_LIMIT=2`): cycle 1–2 ordinary resurface, cycle 3 one stalled escalation, cycle 4 quiet but live, durable row never dropped | pass | `live-watch-resurface.txt`, `live-watch-cycle{1,2,3,4}.out`, `live-watch-queue.tsv` |

Full per-scenario assertion log: `live-scenarios.txt` (S1–S7) and
`live-watch-resurface.txt` (W1).

## Targeted suites run (head c4353c9d)

All exit 0, from this worktree with the runner's git/TMPDIR isolation:

- `tests/fm-inactive-reconcile.test.sh` (82 cases, incl. the new receipt/absorption cases)
- `tests/fm-watch-recovery-loop.test.sh` (8 cases, incl. the new bounded-successor case)
- `tests/fm-wake-drain-outcome-backstop.test.sh` (18)
- `tests/fm-wake-drain-open-decisions.test.sh` (11)
- `tests/fm-wake-drain-open-decisions-cursor.test.sh` (9)
- `tests/fm-wake-drain-unread-status.test.sh` (14)
- `tests/fm-pi-branch-extension.test.sh` (54, covers the presentation-cursor generation parse in `.pi/extensions/lib/fm-branch-dispatch.ts`)
- `tests/fm-classify-corr-token.test.sh` (16), `tests/fm-classify-decision-key.test.sh` (23)

Logs: `fm-*.test.sh.log`.
