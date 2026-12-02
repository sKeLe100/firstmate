# Live scenarios: Antigravity pool pacing in fleet command

All commands ran from the gate worktree
(`{run-worktree}`)
against a disposable lab home under `/tmp/fm-test-lab.*`.

Synthetic input: the real `quota-axi` binary (v-npm global install) was pointed at
synthetic cache-format windows with `QUOTA_AXI_SNAPSHOT`, its documented
test/fixture seam. `quota-axi` itself computed each window's pace from the
synthetic `startsAt` / `resetsAt` / `percentUsed` values, so the pace evidence in
every scenario below is the vendor adapter's own output, not a hand-written
`pace` field. `quota-axi-computed-pace-mixed.json` is that computed output.

The consumers exercised are the real scripts: `bin/fm-queue-snapshot.sh` (the
`/queue` hierarchy-lane block) and `bin/fm-dispatch-resolve.sh` (dispatch
resolution). `fm-dispatch-resolve.sh` talked HTTP to a local resolver emulator
(`local-resolver-emulator.py` on 127.0.0.1:18099) through real `curl`; its quota
input came from the real `quota-axi` reading the same synthetic snapshot.

## S1/S3 - mixed pools (`s1-s3-queue-snapshot-mixed-pools.txt`)

Fixture: agy gemini 5h/weekly behind, agy claude_gpt 5h behind and weekly AHEAD;
claude five_hour AHEAD, seven_day behind.

```
  default,default (no rule matched),agy,gemini-4-neon-high,high,yes,90% remaining (agy:gemini)
  default,default (no rule matched),agy,claude-opus-5-5-medium,medium,no,35% remaining (agy:claude_gpt) [over pace: claude_gpt_weekly]
  default,default (no rule matched),claude,claude-opus-5,high,yes,35% remaining (all_models)
```

The agy Claude lane is gated by its pool's ahead weekly window and names that
window; the agy Gemini lane and the non-agy Claude lane keep their remaining
allowance (Claude's five_hour is ahead in this same snapshot).

Baseline on the base commit (`s1-baseline-base-commit.txt`) reports both agy
lanes `unknown,no quota-axi provider mapping for this worker runtime`.

## S2 - 5-hour window alone (`s2-queue-snapshot-5h-ahead.txt`)

```
  default,default (no rule matched),agy,gemini-4-neon-high,high,yes,90% remaining (agy:gemini)
  default,default (no rule matched),agy,claude-opus-5-5-medium,medium,no,35% remaining (agy:claude_gpt) [over pace: claude_gpt_5h]
```

## S4 - separate Argon pool and an unrecognized family (`s4-queue-snapshot-argon-and-unknown-family.txt`)

Fixture: gemini 5h/weekly behind, gemini_argon 5h/weekly AHEAD (quota-axi reports
the argon windows as unresolved and the gemini scope as `behind`).

```
  default,default (no rule matched),agy,gemini-4-neon-high,high,yes,90% remaining (agy:gemini)
  default,default (no rule matched),agy,antigravity-ultra-1,high,unknown,"agy model family not recognized (expected a gemini, claude, or gpt model)"
```

## S5 - dispatch refuses an over-pace agy candidate (`s5-dispatch-resolve-over-pace.txt`)

```
  candidate: agy:claude-opus-5-5-medium  provider=agy  scope=claude_gpt  remaining=35%  spendPriority=-  runway=projected_exhaustion  -> not eligible: over pace at claude_gpt (claude_gpt_weekly): [over pace]
  status: escalate
  reason: no rankable eligible candidate
```

## S6 - a declared quota_scope replaces the family pool (`s6-dispatch-resolve-declared-scope.txt`)

Fixture: agy gemini pool at 0% / `exhausted_now`, claude_gpt 90% / behind. The
gemini model declares `quota_scope: claude_gpt`.

```
  candidate: agy:gemini-4-neon-high  provider=agy  scope=claude_gpt  remaining=90%  spendPriority=0.8001  runway=through_reset  -> eligible
  status: clear
```

## S7 - both consumers read only `aheadWindowIds` (`s7-*.txt`)

Quota payload: the gemini scope carries `pace: {status:"ahead"}` with no
`aheadWindowIds`. Queue snapshot:

```
  default,default (no rule matched),agy,gemini-4-neon-high,high,yes,40% remaining (agy:gemini)
```

dispatch resolve:

```
  candidate: agy:gemini-4-neon-high  provider=agy  scope=gemini  remaining=40%  spendPriority=0.4  runway=through_reset  -> eligible
```

## S8 - the queue snapshot honours a declared quota_scope (`s8-queue-snapshot-declared-scope.txt`)

Same exhausted gemini fixture, two identical models, one declaring
`quota_scope: claude_gpt`:

```
  default,default (no rule matched),agy,gemini-4-neon-high,high,no,"0% remaining (agy:gemini) [over pace: gemini_5h, gemini_weekly]"
  default,default (no rule matched),agy,gemini-4-neon-high,high,yes,90% remaining (agy:claude_gpt)
```

## Configured test command

`bin/fm-test-run.sh --changed --exclude-family real-herdr-gated
--exclude-quarantined --pc02-if-idle` re-run on this head completed with
`FM_TEST_SUMMARY total=25 failed=0 skipped_gate=2` and exit 0
(`configured-test-command-summary.txt`, `configured-test-command-timings.json`).
The two gate skips are the live opt-in suites
(`fm-quota-array-dispatch-live-e2e`, `fm-pc02-test-offload-live-e2e`). The
changed suites `tests/fm-queue-snapshot.test.sh` and
`tests/fm-dispatch-resolve.test.sh` both passed.
