# Roadmap

This is where this fork of Firstmate is heading, in plain words.
It is a plan by theme, not a task list.

**Last checked:** 2026-12-15, against `main` at `34d9ea9` and the open pull requests on that day.

## How this file is kept

- **One list of tasks, one plan.**
  The task list is the private backlog (`data/backlog.md`, never committed).
  This file only groups that work into themes and order, so nothing is planned twice.
- **One roadmap per project.**
  The backlog also queues work for other projects that Firstmate dispatches to.
  That work belongs in each project's own roadmap, not here.
  Only Firstmate's own tool work is on this page.
- **Checked, not trusted.**
  Before this file is updated, each claim is checked against merged and open pull requests and recent commits on `main`.
  The backlog's own notes can be out of date; the repository wins.
- **Related backlog items.**
  The queue fan-out plan decides how queued items are spread across worker lanes.
  The sources-of-truth index lists where each project keeps its roadmap and open items.
  This page does neither; it only says what Firstmate itself should become, and in what order.
- The purpose and principles behind every theme are in [VISION.md](VISION.md).

## Now: open pull requests

| PR | What it does | Where it stands on 2026-12-15 |
|---|---|---|
| #393 | An idle Antigravity window whose composer is empty is correctly read as empty | Checks pass; waits for a merge decision |
| #395 | After `/clear`, an older Antigravity conversation can no longer take the session back | Checks pass except the no-mistakes origin check; on hold for a decision |
| #396 | GPU and video-memory rows in the fleet snapshot; remote host reads no longer depend on secondmates | Has a merge conflict with `main`; needs a rebase before review |
| #397 | The worker cap for the orchestrating account can be raised from an optional config file | Checks pass; waits for a merge decision |
| #399 | A tool that replaces a remote-control session, so a router can clear its context on its own | Checks were running; the no-mistakes origin check has failed before |
| #400 | Reads Claude's sign-in method from JSON, ending a false "not signed in" notice | Checks pass except the no-mistakes origin check |
| #402 | Wording fix in the test shard docs (review follow-up of #401) | Checks pass except the no-mistakes origin check |
| #403 | Recovers a Windows host after an update restarts it (draft) | Draft; not yet in the backlog |

The no-mistakes origin check fails on any pull request that was not raised through the no-mistakes pipeline.
For each PR above that fails only that check, the owner decides whether to re-raise it through the pipeline or merge over it.

## Now: priority work in flight

1. **Workers finish what they start.**
   A ship task must not stop before validation, its report must match its scope, and the independent review loop (merged in #394) must run every time.
   Open follow-ups: two review findings and a few small fixes from #394's reviews.
2. **Guards that stop mistakes before they happen.**
   Dispatch guards and start hooks, guards that misread quoted text, and the merge gates.
3. **A router that keeps going on its own.**
   Clear its context automatically (#399), keep a fresh session small, and restart cleanly after a login expiry or a host restart (#403).
4. **Antigravity as a full worker runtime.**
   Fix the wedge in away mode, the empty-composer reading (#393), the conversation fence race (#395), relaunches that never submit their instructions, and the remaining hook gaps.
5. **One source of truth for rules.**
   Audit the rule and memory files so there is one place for each standing rule and no two files contradict each other.

## Next

- **Fleet visibility.**
  The `/fleet` snapshot gains GPU and video memory (#396), tool versions pushed from each host, quota runway, and drive health that does not go stale.
- **Spread tests and validation across machines.**
  Route no-mistakes runs by each host's real capacity, keep a host the owner is using free, and move long tests off the main machine.
- **A calmer, cheaper session.**
  Fewer wake-ups that need no action, a shorter session-start digest, and a smaller instruction budget.
- **Test suite health.**
  Fix flaky suites at their root instead of retrying them, and finish the quarantine clean-up.
- **Host resource guards.**
  Wire the host resource guard into every place that starts heavy work.

## Later

- Revive the closed #127 (confirm Claude's exit dialog by sight instead of blind key presses) and #124 (a durable log of backlog moves), each rebased on `main` and validated.
- Backlog hygiene: shrink the backlog, an audit mode for the queue, and an index of the private data library.
- Smaller review follow-ups, doc wording and cleanup items.

## Waiting

- **Upstream sync.**
  This fork is well behind upstream.
  Syncing is on hold for a decision, and many items above wait on it because upstream fixes come first.
  When it runs, it runs in bounded batches through the upstream-sync tooling.
- **Owner decisions.**
  Items held for a decision stay in the backlog with their reason.
  They move onto this page once the decision is made.

## Recently landed (December 2026)

- #394 every ship task now goes through an independent review loop before delivery.
- #398 the primary watchdog switches Claude accounts when one hits a usage limit.
- #401 test timing hints refreshed from recent CI runs.
- #392 large resources are indexed page by page into a durable archive.
- #391 the decision-hold tool derives its `--changed` bound itself; a dead flag is gone.
- #389 and #390 fork-only docs and brief content pruned.
- #386, #387 and #388 squash and rebase merges refuse to drop upstream history.
- #380 wake outcomes already shown are not shown again.
