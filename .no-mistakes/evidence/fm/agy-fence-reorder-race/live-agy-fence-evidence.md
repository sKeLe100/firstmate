# Live evidence: agy conversation-fence ordering (R3-1) + eligibility fix (R1)

Change: `bin/fm-sessionstart-agy.sh` on `fm/agy-fence-reorder-race`
(base `a4a794ab`, target `227b992e`). Two behaviors were driven live:

1. Only the newest conversation owns `state/.agy-active-conversation`; an
   older un-retired conversation cannot reclaim it after `/clear`
   (per-lock-owner `state/.agy-conversation-order.<pid>` record).
2. The fence writer refuses a no-mistakes gate agent or a home outside primary
   scope even when the lock owner is in its ancestry (review fix R1).

## Driver

`agy-fence-live-lab.sh <worktree> phase1|phase2` — disposable lab under
`$TMPDIR/fm-agy-fence-lab.*`, torn down in the same turn. Scripts are staged
from the run worktree; the operator's home is only read for agy auth files,
exactly as the shipped opt-in live guard does.

## Phase 1 — real Antigravity CLI (agy 1.4.9) as primary (`live-agy-phase1.log`)

Isolated HOME + isolated `FM_HOME` staged from the worktree, real
`.agents/hooks.json` (SessionStart hook command tees the real payload into the
unmodified staged hook so the digest still receives its stdin).

```
### SNAPSHOT after run 1
lock=165586
fence=165586 6b453738-06bf-438f-939f-b4158e28801a
order[165586]:
  6b453738-06bf-438f-939f-b4158e28801a
ok - a real agy primary open wrote state/.agy-active-conversation
ok - the fence names the live state/.lock owner pid
ok - the fence names the conversation id agy actually created   (oracle: agy's own brain/<id> dir)
ok - the per-owner ordering record lists the fence conversation as newest

### SNAPSHOT after run 2 (new process, dead owner)
fence=169500 8885558e-50d6-47c9-ad04-c1f777a497cb
order[169500]:
  8885558e-50d6-47c9-ad04-c1f777a497cb
ok - a newer agy process took the stale fence for its own conversation
ok - replacing a stale-owner fence pruned the dead owner's ordering record

### SNAPSHOT after run 3 (agy --conversation <older id>)
fence=169500 8885558e-50d6-47c9-ad04-c1f777a497cb
ok - resuming the older conversation did not let it reclaim the fence
```

Note: agy fires no SessionStart for `--conversation <id>` in print mode (captured
payload log has no third entry), so run 3 is an end-user result, not proof of the
ordering code; the ordering code is driven in phase 2.

Real SessionStart payload captured from agy (`agy-real-sessionstart-payloads.log`)
has no `source` field, so every real agy open is the startup path:

```
{"artifactDirectoryPath":...,"conversationId":"6b453738-...","cwd":".../home",
 "hookEventName":"SessionStart","lastUserInput":"Reply with ...",
 "modelName":"gemini-4-neon-low","rootConversationId":"6b453738-...",
 "transcriptPath":"...","workspacePaths":[".../home"]}
```

## Phase 2 — real hook + real lock + real digest, /clear then older re-fire (`live-agy-phase2.log`)

The product under test is the staged `bin/fm-sessionstart-agy.sh`; a compiled
process named exactly `agy` supplies the verified-harness ancestry that
`state/.lock` ownership is decided against (same shim the shipped portable test
uses). Payload shape matches the captured real payload (no `source`). Each open
runs the real `fm-sessionstart-run.sh` digest, so every open below delivered a
real digest.

Target (`seq-target.log`) — cA open, /clear to cB, older cA re-fires:

```
FENCE=242734 cB
LOCK=242734
ORDER=cA cB
OUT out-cA.json 10750 digest
OUT out-cB.json 10750 digest
OUT out-cA-refire.json 10751 digest      <- older re-fire got a digest, so the post-digest path ran
```

Base-commit control (`seq-base.log`, hook from `a4a794ab`) — same sequence:

```
FENCE=251519 cA        <- R3-1 reproduced: the older conversation reclaimed the fence
ORDER=<absent>
```

Target vs pre-review-fix control (hook from `f8015df2`, owned branch ran before
the eligibility checks), primary open then gate-agent / out-of-scope open in the
same lock-owning process:

```
seq-gate-target.log   FENCE=260410 cA          ORDER=cA          (refused)
seq-gate-prior.log    FENCE=263853 cGate       ORDER=cA cGate    (R1 bug)
seq-scope-target.log  FENCE=267843 cA          ORDER=cA          (refused)
seq-scope-prior.log   FENCE=271908 cCrewmate   ORDER=cA cCrewmate (R1 bug)
```

Stale-owner recovery and retirement (`seq-recover.log`, `seq-retired.log`):

```
dead owner: lock=999999, fence="999999 cDead", order=.agy-conversation-order.999999 = cDead cOlder
after a new primary open:
FENCE=276141 cNew   ORDER=cNew   (stale order file pruned)
retired conversation open (state/.agy-retired-conversation.cRetired present):
FENCE=276141 cNew   ORDER=<absent>   (never claimed or recorded)
```

## Live harness guard (opt-in)

`FM_AGY_PRIMARY_LIVE_E2E=1 bin/fm-test-run.sh tests/fm-agy-primary-live-e2e.test.sh`
→ exit 0, `FM_TEST_SUMMARY total=1 failed=0` (`live-agy-e2e-fm-test-run.log`):
SessionStart digest into live model context, PreToolUse deny, Stop-hook park +
wake, secondmate trust launch.

## Portable targeted tests

`bin/fm-test-run.sh tests/fm-agy-primary.test.sh` → exit 0,
`FM_TEST_SUMMARY total=1 failed=0`, including the new ordering/migration/
lock-contention/failed-write cases.

## Configured `--changed` command (outer run, `test.log`)

The only failure was `tests/fm-watch-triage-waits.test.sh` exit 124 after the
1500s per-script bound (watcher-wake-lock family, no agy fence code path). Not
reproduced here; unrelated to this change.
