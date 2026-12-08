# Live validation: agy conversation fence ordering (per-pid record)

Change under test: `bin/fm-sessionstart-agy.sh` (branch `fm/agy-fence-reorder-race`,
base `ed3dcf2`, target `72345e26`).
Intent: R3-1 — an older, not-yet-retired Antigravity conversation could reclaim
`state/.agy-active-conversation` after `/clear`; a per-lock-owner conversation
ordering record (`state/.agy-conversation-order.<lock-owner-pid>`) must leave the
newest conversation owning the fence.

## How the scenarios were driven

Each scenario ran in a throwaway marked lab home (`bin/fm-lab-home.sh create`)
built from this worktree's `bin/` and tracked `.agents/hooks.json`, on a private
`/tmp/fm-lab-*` path, and was removed in the same turn.

The hook was driven as a child of one long-lived `agy`-named process (a copy of
the machine's `/bin/bash` under the name `agy`), so the session-lock ancestry
check sees a real harness process and the home's lock owner pid stays stable
across `/clear`, re-fires and both `Stop` hooks — the way one agy process serves a
whole session. `driver.sh` in this directory is the exact script that ran.

The commands driven are the literal registrations from `.agents/hooks.json`:

```
SessionStart: sh -c "[ -x ./bin/fm-sessionstart-agy.sh ] && exec ./bin/fm-sessionstart-agy.sh || exec ../bin/fm-sessionstart-agy.sh" || cd .
Stop:         sh -c "[ -x ./bin/fm-turnend-guard-agy.sh ] && exec ./bin/fm-turnend-guard-agy.sh || exec ../bin/fm-turnend-guard-agy.sh" || cd .
```

The digest is the real one: `bin/fm-sessionstart-run.sh` -> `bin/fm-session-start.sh`
(runs, takes the session lock, emits the digest that the hook injects).

The real `agy` binary could not be used as the harness itself: with a throwaway
`HOME` it stops at `Authentication required ... Google OAuth` before any
`SessionStart` hook fires, and this run must not touch the operator's agy
credentials or sign in. The hook and its Stop consumer — the surface this change
alters — were driven live; the CLI's own payload delivery was not.

## Scenarios

| # | Scenario | Result | Evidence |
|---|---|---|---|
| 1 | `/clear` conversation keeps the fence when the older un-retired conversation re-fires `SessionStart`, and the older one's `Stop` is retired while the newest is not | pass | `01-core-fence-after-clear/core.txt` |
| 2 | A resumed conversation never owns the fence, including when it re-fires after `/clear` | pass | `02-resumed-cannot-reclaim/resumed.txt` |
| 3 | A contended ordering lock still lets the hook exit 0, inject the digest and write the fence | pass | `03-contended-ordering-lock/contended.txt` |
| 4 | A failed fence write does not lock the conversation out: its next open still takes the fence | pass | `04-failed-fence-write/failed-write.txt` |
| 5 | Fresh-home hook output contract: exit 0, valid JSON, empty stderr; a malformed id writes no fence | pass | `05-hook-output-contract/contract.txt` |
| 6 | A foreign agy session that does not own the lock never overwrites the fence | pass | `06-foreign-session-refused/foreign.txt` |
| 7 | Regression check: the base-commit hook still lets the older conversation reclaim the fence | pass (defect reproduced on base) | `07-base-reproduces-defect/base-repro.txt` |
| 8 | Targeted suite `bin/fm-test-run.sh tests/fm-agy-primary.test.sh` | pass (37 ok, 0 not ok) | `08-targeted-suite.log` |
