# Session-start `ask_question` guard - live validation evidence

Change under test: `bin/fm-turnend-guard-agy.sh` + `tests/fm-agy-primary.test.sh` (branch `fm/agy-session-start-ask-guard`, `e0e3ca5`).

## Live agy 1.5.23 primary (disposable lab home + private tmux socket)

- `agy-live-pane.log` - TUI capture of the real primary. The `session start: PLAN ...` prompts end with a
  recap and no `ask_question`; the Stop hook answers with a continuation (agy prints
  "Guard constraints successfully enforced on the previous turn"), so the turn is not parked.
- `agy-live-question-card.log` - the same session once the follow-up makes the model open the
  session-plan questions card (`Question 1/4` ...).
- `agy-live-stop-payloads.jsonl` - the **real** Stop payloads agy sent (one per turn end). Note
  `conversationId`, `terminationReason: NO_TOOL_CALL`, and `transcriptPath` pointing at
  `.../.system_generated/logs/transcript_full.jsonl`; `executionNum` counts agy's own continuations
  (agy stops honouring `decision: continue` after `executionNum` 10).
- `agy-live-stop-responses.jsonl` - what the real hook returned for each of those payloads:
  one `{}` for the ordinary "reply with one short sentence" turn, then the session-plan guard
  continuation for the PLAN turns.
- `agy-live-transcript-full.jsonl` - the real agy 1.5.23 transcript of that conversation
  (`USER_INPUT`/`USER_EXPLICIT` with `created_at`, `PLANNER_RESPONSE` with `tool_calls`).
- `agy-live-transcript-before-ask.jsonl` - the same real transcript truncated at the record before
  the `ask_question` tool call: the reported incident shape, built from vendor records, not from
  hand-written fixtures.

## Real hook entrypoint driven with those payloads (disposable primary lab homes)

`hook-scenarios.log` records verbatim `bin/fm-turnend-guard-agy.sh` stdin/stdout for each case in a lab
home that is a plain git checkout (so the primary-scope check passes), with a stale numeric
`state/.lock` the hook reclaims exactly as after a SessionStart lock:

- real agy transcript before `ask_question` -> fixed hook: `{"decision":"continue", ... session-plan guard ...}`
- the same input -> the pre-change hook (base commit `130ead2`): `{}` (the reported silent park)
- the same conversation after the real `ask_question` call -> `{}` (guard stands down)
- interim turn-ends and the recap turn after them -> guard continuation each time
- mention-only prompt, later normal prompt, expired 1800s window, away mode, missing
  `transcriptPath` -> `{}` (no guard, no block consumed)
- a new PLAN prompt after an earlier `ask_question` -> guard continuation
- 20 guard blocks for one prompt, then ordinary parking; a new prompt in the same conversation
  gets a fresh budget
- no `conversationId` while supervision is needed -> the hook parks (real watcher wake), it does not
  pass through with `{}`
- BSD/macOS `date` shim (rejects `-d`, serves `-j -u -f`) -> expired window still parks, fresh window
  still guards

`fm-agy-primary.test.log` - `bin/fm-test-run.sh tests/fm-agy-primary.test.sh` (exit 0), including the
eight new session-start ask-guard tests.
