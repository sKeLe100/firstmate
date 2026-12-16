---
name: ship-landing
description: Load when a ship reports a PR or ready branch, or a ship's first done (its independent review loop), on a check review-shelf notification naming lanes ready for a senior reviewer, when deciding or monitoring landing, and before task cleanup.
user-invocable: false
metadata:
  internal: true
---

# Ship landing

For PR-based ship tasks, the ready signal depends on mode: `no-mistakes` reports `done [at=<epoch>]: PR <url> checks green` after CI is green, while `direct-PR` reports `done [at=<epoch>]: PR <url>` after opening the PR, each only for a non-draft PR; a lane that deliberately holds a draft declares a wait instead, and `bin/fm-pr-check.sh` refuses to arm merge monitoring on a draft.
Run `bin/fm-pr-check.sh <id> <PR url>` with the URL copied from that ready signal or the resolved checks-green `fm-crew-state.sh` line - it records `pr=` and the forge's `pr_head=` when available in the task's meta and arms the watcher's merge poll, which also wakes the supervisor if the ready PR/MR later degrades (failing check, failed head pipeline, merge-train drop) so the worker can be steered to fix it.
With `config/pr-register-scan` present, the watcher can record ready task PRs during its check sweep, including replacing a named PR; see [`docs/configuration.md`](../../../docs/configuration.md#pr-registration-scan-configpr-register-scan) for the full rule. Handle a `check: pr-register:` notification as you would the same result from a manual run.
`bin/fm-dod-lib.sh` owns the named-head gate on that ready signal: a ship `done:` whose named head exists only in the worker's disposable copy is not ready (`bin/fm-crew-state.sh` reports blocked, `bin/fm-pr-check.sh` refuses to register, and a secondmate does not publish that done upstream).
Of those readers only `bin/fm-pr-check.sh` fetches the copy's remotes before it decides, and a no-mistakes pipeline pushes from its own clone, so a no-mistakes ready signal can read blocked until that registration has run: register it before steering.
A refusal that says it could not refresh a remote decided on the last-known refs, so retry it once that remote is reachable.
Otherwise that blocked reading is the gate working, not a stuck worker, so steer the worker on the commit the refusal names rather than waiting.
A `forge=external` task reports `done [at=<epoch>]: review <url> uploaded for review` instead: run `bin/fm-review-check.sh <id> <review url>` rather than `bin/fm-pr-check.sh`, which arms no merge watch, then always escalate the review URL to the captain whatever the yolo setting, because firstmate can neither observe nor perform its approval or merge.
A direct-PR worker pushes that commit to its PR branch, and a local-only worker commits it on its ship branch.
A no-mistakes worker re-validates it with /no-mistakes so the pipeline stays the one publisher; it never pushes from its copy.
Every ship task runs the independent review loop ([`docs/configuration.md`](../../../docs/configuration.md#review-loop) owns the report header, clean rule, lane rule, 3-round cap, and where findings still open at the cap are recorded); run it on the ship's first `done:` - the pipeline handoff, the opened PR, or the ready branch - before steering it into the pipeline or asking for a merge:

1. Before each review dispatch, check the dispatch matrix: the `config/crew-dispatch.json` rule whose `when` describes a read-only review of a diff, PR, or authority record, resolved through `bin/fm-dispatch-resolve.sh` and `quota-array-dispatch` with its `independent-reviewer` perspective, plus published benchmark evidence for the candidate profiles and current `/fleet` resources, and choose a reviewer on a different lane from the implementor's ([`docs/configuration.md`](../../../docs/configuration.md#review-loop)).
2. Spawn the reviewer as a separate read-only review task on the ship's current head, scaffolded with `bin/fm-brief.sh --scout --review-loop` so its brief carries the required report header, and briefed to diff with `bin/fm-review-diff.sh`; it never edits the ship's branch. When the ship is shelved for review (`bin/fm-crew-state.sh` reads `source: review-shelf`), run `bin/fm-review-shelf.sh claim <ship-id> <review-id>` right after the spawn; the watcher relaunches the ship once the review is recorded ([Review shelf](../../../docs/configuration.md#review-shelf-configreview-shelf)).
3. When the reviewer reports, run `bin/fm-review-loop.sh record <ship-id> <review-id>` before cleaning up the review task; file backlog items only for deferred, out-of-scope, or cap-surviving actionable findings rather than findings the implementor is about to fix in-loop.
4. When `bin/fm-review-loop.sh status <ship-id>` reads `next=review` (an incomplete or inconclusive review), repeat from step 1 without steering the implementor; while it reads `next=fix`, steer the same implementor with the medium or higher findings, and on its next `done:` repeat from step 1; never hand the fixes to another worker.
5. At `next=devops`, continue the selected delivery path (steer a no-mistakes worker to /no-mistakes, or proceed to the merge decision); when status also reads `open=` above 0, the cap was reached with findings still open, so record those medium or higher findings from the last review report where that delivery mode's reviewer reads them: PR-delivered tasks (no-mistakes, direct-PR) record them in the PR description, while local-only tasks and PR-less forges (`forge=external`, Gerrit) record them in the task's ready status note and `data/<task>/review-loop.md`.

A `check: review-shelf:` notification that names lanes ready for a senior reviewer is the shelf saying a slot freed; route each named lane, oldest first, before taking new work for that slot:

1. Confirm it with `bin/fm-review-shelf.sh ready <lane>`. A `not-ready` answer names why (claimed, review loop moved, local copy changed, relaunch failed); act on that reason and do not spend a reviewer on the lane.
2. Read the current `/fleet` resources and `bin/fm-capacity.sh`, then resolve the dispatch matrix review rule as in step 1 above. Keep the candidates to the senior review class that `data/captain.md` names, or the senior tier of the dispatch-cap quota ladder when it names none, on a lane different from the `implementor=` lane that `ready` printed.
3. When a senior candidate has room, spawn the review as in step 2 above; that step's `claim` stops the shelf asking for the lane.
4. When no senior candidate has room (quota or pace out, or no free lane), keep the lane shelved with `bin/fm-review-shelf.sh defer <lane> --reason <why> [--until <time>]`, the until time being the reset or free time the evidence shows. Never move the review out of the senior class to keep work flowing, and never resume the implementor to wait. A deferred lane stops counting against free slots, so the next lane in the notification can still be offered; the shelf names the deferred lane again with its reason once the time passes.

A refusal from the merge paths that names the review loop is this gate working: finish the loop rather than working around it.
In no-mistakes mode the earlier `done [at=<epoch>]: {summary}` is the pipeline handoff and the named-head gate does not apply, but `bin/fm-crew-state.sh` reads it as blocked (missing PR) until a PR URL is in the done note or the task's meta records `pr=`; once the review loop reaches `next=devops`, steer the worker to run the pipeline rather than waiting.
Tell the captain the PR's full `https://...` URL copied from the worker's ready line, the resolved checks-green crew-state line, or the task's `pr=` metadata, a concise outcome summary, and the no-mistakes risk level when applicable.
A captain instruction to merge is explicit authority; `yolo` is the only standing routine merge authority.
For any custom `state/<id>.check.sh` you write yourself, keep it an ordinary single-link mode-`0700` file, print one line only when firstmate should wake, print nothing otherwise, finish before `FM_CHECK_TIMEOUT`, then bind its current bytes with `bin/fm-check-register.sh <id>` before the watcher may execute it.
Retire a custom check only through `bin/fm-check-unregister.sh <id>` (or `bin/fm-teardown.sh` for a spawned task); never hand-compose an `rm` with `$STATE`/`$ID`.

The watcher owns teardown of a merged lane whose merge poll is armed, including a PR merged through `bin/fm-pr-merge.sh`, when the lane is parked or its home has `config/auto-land` ([`docs/configuration.md`](../../../docs/configuration.md#park-on-review)). Otherwise, firstmate tears it down after landing is confirmed.
A lane parked on review (`bin/fm-park.sh`) has no agent and relaunches itself on review activity; `bin/fm-park.sh park <id>` parks one clean lane on request and `bin/fm-park.sh resume <id> --trigger <text>` relaunches one by hand.

Tear down any other ship task only after landing is confirmed.
When a finished fix PR addresses a problem in `data/mistakes.md`, check the ledger first and update the existing entry's state to landed rather than adding a duplicate, before teardown.
A teardown refusal for uncommitted or unlanded work is a stop-and-investigate result, never an obstacle to bypass.
Never force teardown without explicit discard authority.
After successful teardown, record completion, retain only the configured recent Done history, and re-evaluate queued work whose blockers and time gates have cleared.

A secondmate is persistent and an empty queue is healthy.
Retire one only on an explicit captain or main-firstmate decision, after loading `secondmate-provisioning`; its home must contain no work under way, and forced discard still requires explicit captain authority.
