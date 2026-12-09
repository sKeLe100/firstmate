# Verification: the agy (Antigravity CLI) full harness adapter

Active empirical facts for firstmate's agy adapter.
The skill tree rooted at [`.agents/skills/harness-adapters/SKILL.md`](../../.agents/skills/harness-adapters/SKILL.md) owns the operating facts through [`references/harness/agy.md`](../../.agents/skills/harness-adapters/references/harness/agy.md); this record owns how they were established and what is still unproven.

## Subject

| Field | Value |
|---|---|
| Version | `agy 1.2.0`; a section that re-observed a later build names its own `agy --version` and date, such as the send-confirmation timing on `agy 1.2.1` (2026-09-12) |
| Verified | 2026-09-10 |
| Binary | `/home/andpod/.local/bin/agy`, an ELF 64-bit Go-compiled single executable |
| Platform | Linux x64 (Arch, kernel 7.2.3) |
| Backend | Herdr, in an isolated non-`default` lab session (`fm-lab-firstmate-agy-ad-*` via `bin/fm-herdr-lab.sh`); the live `default` session was unchanged throughout |

Every command below ran inside the disposable firstmate task worktree or the named Herdr lab session.
No captain fleet state was touched.

## Detection: ancestry only, no marker

```
$ agy --version
1.2.0
```

A live TUI's `/proc/<pid>/environ` carries no `AGY_*` or `ANTIGRAVITY_*` variable.
It does carry `AGENT=1` and `CLAUDECODE=1`, both inherited from the launching environment, so neither is an agy identity and neither is promoted to a marker.
Herdr's `pane process-info` for the same pane reports the foreground process as `name=agy` with `argv=["agy", ...]`, and `ps -o comm=` reports `agy`.
`bin/fm-harness.sh` therefore matches the anchored process name `agy` alone, and the spawn clears `CLAUDECODE`, `PI_CODING_AGENT`, `GROK_AGENT`, and `FM_PI_HARNESS` at the launch boundary.
`tests/fm-agy-harness.test.sh` pins the anchored match, the rejection of unrelated names containing the fragment, and that an inherited `CLAUDECODE` never outranks a real `agy` ancestor once the spawn clears it.

## Launch: positional prompt-interactive with auto-submit

```
$ agy --prompt-interactive "Reply with exactly AGY_LIVE_PROBE_OK and nothing else" --model gemini-3.8-flash-low --effort low --dangerously-skip-permissions
```

The brief submitted itself with no extra Enter, the turn ran, and the reply rendered in the pane.
A second launch into the same directory answered a fresh prompt the same way, so the shape is repeatable, not a first-run accident.
The footer rendered `Gemini 3.8 Flash · low`, proving both flags were accepted together.

## Trust dialog: pre-registered before launch, gated on a busy turn as the backstop

A first launch in a fresh worktree shows this dialog:

```
Accessing workspace:

/home/andpod/.treehouse/firstmate-7bab20/1/firstmate/agy-probe-tmp

Do you trust the contents of this project?

Antigravity CLI requires permission to read, edit, and execute files here.

> Yes, I trust this folder
  No, exit
```
`agy --help` (1.2.0) lists no trust flag or pre-registration command, but agy honours a `trustedWorkspaces` entry written to `~/.gemini/antigravity-cli/settings.json` ahead of launch.
Verified under a throwaway `HOME` holding a copy of `~/.gemini` (the real settings file was never written): a folder appended to that array by hand launched `--prompt-interactive` straight into its turn and rendered the reply with no dialog, while an unregistered sibling folder launched the same way parked on the dialog.
agy compares the pane's logical working directory, not its resolved path: a symlinked cwd whose real path alone was registered still parked on the dialog, so `bin/fm-agy-trust.sh` records both the logical path and its resolved form when they differ.
`bin/fm-spawn.sh` runs that helper before launch at the same point it pre-registers claude trust; the helper applies the same structural scope test (a linked worktree of the spawning project, never a primary checkout, a subdirectory, a plain directory, or the home directory), preserves every other key in the store, and writes atomically with a fingerprint check.
A failed registration is a stderr warning rather than a refusal, because agy's dialog preselects the safe answer and the gate below can answer it.
Two supervised Herdr runs in treehouse worktrees completed file-writing turns while the dialog was still unanswered at observation time (worker file and `done:` status line both verified on disk before Enter was ever sent to those panes).
Isolated runs in untrusted `/tmp` directories never reached the workspace until Enter: the turn spun through exploratory tool calls in agy's own scratch directory instead, and only the queued prompt ran after the answer.
One run left unanswered for several minutes wrote its file to agy's scratch directory instead of the workspace once finally answered.
The mechanism behind the difference was not established; path, backend, and latency were all varied across runs without isolating a single cause.
The spawn therefore does not depend on it: after pre-registration, `bin/fm-spawn.sh` runs a post-launch readiness gate (`agy_wait_for_working`) in the rovo/kimi launch-then-confirm shape as the backstop.
It polls the pane capture, answers the dialog with a single Enter the first time the `Do you trust the contents of this project?` text renders, and reports success only once `fm_busy_classify` returns a busy verdict for the pane (Herdr's native `working` status or one of the pinned busy status rows recorded below).
Because Herdr's native `working` verdict is known to coexist with an unanswered dialog, the gate is strict about order: a busy verdict counts as ready only when the worktree was pre-registered before launch or the dialog has already been seen and answered; on an unregistered path it keeps polling for the dialog instead of accepting the early busy verdict.
When the brief cannot be confirmed to run within the window (an answered dialog never turns busy, a pre-trusted pane never turns busy, or an unregistered pane never shows the dialog), the spawn fails, records `failed:` in the task status, and closes the endpoint so no orphan worker survives outside task control.
`tests/fm-agy-harness.test.sh` covers the helper's registration and scope refusals against a throwaway store, and drives a fake pane whose dialog decision reads the store the spawn just wrote: the pre-trusted launch with no dialog, a dialog that renders anyway answered exactly once, the premature busy verdict on an unregistered path waiting for the dialog, and both fail-and-close paths.

## Model and effort

```
$ agy models
Fetching available models...
gemini-3.8-flash-high	Gemini 3.8 Flash (High)
gemini-3.8-flash-medium	Gemini 3.8 Flash (Medium)
gemini-3.8-flash-low	Gemini 3.8 Flash (Low)
...
```

`agy --help` documents `--effort` as `low|medium|high` and `--model` as the model for the session.
The bare `gemini-3.8-flash` id from this home's previous config is not listed; only the suffixed `-high`, `-medium`, and `-low` variants are.
`bin/fm-spawn.sh`'s `agy_model_validate` refuses a requested id a reachable `agy models` listing omits, and launches unvalidated with a stderr notice when the listing is unreachable.
The listing is a remote fetch (`Fetching available models...`), so the probe runs with stdin detached under the shared hard bound from `bin/fm-timeout-lib.sh` (15 seconds by default, `FM_AGY_MODELS_TIMEOUT`; a non-positive or non-numeric value clamps back to that default); a stalled fetch or a sign-in prompt is cut off and falls through to the unvalidated launch instead of blocking the spawn before any pane exists.
Print mode (`agy -p "Reply with exactly: AGY_PRINT_PROBE_OK" --model gemini-3.8-flash-low`) returned the exact reply with exit 0 in about 8 seconds, proving the credential path without a pane.

## Busy state: the pinned status row, unknown on absence

Mid-turn the pane rendered the status row and a spinner line at once:

```
⣯  Generating...
└ Tip: When reviewing a file edit, press f to see the full diff.
...
esc to cancel                                                           Gemini 3.8 Flash · low
```

The completed turn showed the reply, then the idle composer:

```
>
──────────────────────────────────────────────────────────────────────────────
? for shortcuts                                                         Gemini 3.8 Flash · low
```

`fm_busy_agy_tail_busy` and the delivery guard in `bin/fm-composer-lib.sh` match that `esc to cancel` token: the TUI pins the status row to the bottom of the pane for the whole turn, and the idle row replaces it with `? for shortcuts`.
A later capture on `agy 1.5.26` (2026-12-08) shows the pinned row moved onto the active status line itself during a Bash tool `sleep 25` turn:

```
● Bash(sleep 25; echo FINISHED) (ctrl+o to expand)
⡿  Running command... 7s
──────────────────────────────────────────────────────────────────────────────
>
──────────────────────────────────────────────────────────────────────────────
```

The same turn also rendered `⣾  Working...` before the command elapsed cell appeared.
Both matchers therefore accept a braille spinner followed by `Working...` or `Running command...`, in addition to the 1.2.0 `esc to cancel` token.
The spinner anchor is required on the newer row because both phrases are ordinary words a worker can echo; the free-floating `Generating...` spinner word remains deliberately unmatched, so ordinary worker output such as `Generating report...` cannot classify an idle worker as busy or acknowledge a submit that did not land.
No busy phase without one of these pinned rows was observed live; every captured mid-turn frame carried one.
`fm_busy_classify` reports `unknown agy-regex` when none is present, because a long turn can scroll the marker out of the captured tail.
The signature is hardcoded with no environment override, so a stray variable can never change worker-state classification.
Herdr's own registry agreed throughout: `agent get` reported `agent_status=working` mid-turn and `idle` after, so on Herdr the native verdict carries busy with no new code.

## Interrupt and exit

A single `Escape` sent mid-turn through `herdr pane send-keys` cancelled it and printed this row, with the composer back at idle and no repolluted text:

```
  ⎿  Interrupted · What should Antigravity CLI do instead?
```

Sending `/quit` plus Enter exited the process; the pane closed under the `exec` launch, and Herdr reported the pane gone.
`bin/fm-control-lib.sh` records `Escape` once, no clear key, no ack source, and `/quit` for agy.

## Backend liveness: Herdr recognizes agy, tmux names it

```
$ herdr agent get w2:p1 --session fm-lab-firstmate-agy-ad-1599574-8823
{"result":{"agent":{"agent":"agy","agent_status":"idle",...,"agent_session":{"agent":"agy","kind":"id","source":"herdr:antigravity_cli",...}}}}
```

Herdr tracks agy natively (`antigravity-cli` integration, detected as `agent=agy`), so `fm_backend_herdr_pane_agent_state` returns `live` for every registered agy status and no exit-detection hardening was needed.
The tmux adapter classifies the anchored process name `agy` as `agent` through the shared name vocabulary in `bin/fm-agent-process-lib.sh`, the muse/omp precedent for short bare-word names.
agy is included in the session-lock name vocabulary in `bin/fm-session-lock-lib.sh` (`FM_HARNESS_RE` and `FM_HARNESS_NAMES`), recognizing an agy ancestor process as a verified session-lock holder.

## Composer: identity-gated empty

Byte-level capture of the idle pane on `agy 1.2.0` (2026-09-10) shows a bare unstyled `>` between two full-width `─` rules, with an unstyled `? for shortcuts` cell and a dim (`SGR 2`) model cell in the status row below.
On its own that bare `>` is the dead-shell row and the shared classifier keeps it `unknown`.
The separated pair is proven empty only through an agy identity: Herdr's native `agent get` reports `agent=agy`, and the tmux and Rex process-identity probes match the anchored foreground process name `agy`, so an idle agy reads `empty` between the rules while a working or blocked agy stays `unknown`.
The 1.5.26 working row is still an empty-looking `>` between the rules, so that safety depends on the updated busy signature in the section above; the live run that captured the working pane also confirmed the identity probe reports `agy working` and the composer stays `unknown` there.
A later capture on `agy 1.5.25` (2026-12-07) shows a bright-blue (`SGR 94`) `>` followed by a dim (`SGR 90`) `Auto mode: edits & safe commands auto-approved (shift+tab to cycle)` placeholder and a `🤖 ...` footer below the closing rule; the live `agy 1.5.26` idle pane driven on 2026-12-08 rendered the identical `SGR 94`/`SGR 90` row and classified `empty`.
Between the rules, the classifier requires at least one bare `>` or named-placeholder row (matched after ANSI stripping, so blank-only or zero-row separator pairs stay `unknown`), and any other non-blank row - including typed text in that same dim colour, non-Auto `shift+tab` modes, or a narrow wrapped placeholder - stays `pending`, refusing rather than risking a false empty.
On backends with no identity probe the pair still reads `unknown`, the same as pi.
A live `agy 1.5.26` run on 2026-12-08 drove the away/quiet daemon's own `inject_msg` on the tmux backend: the idle pane's `empty` verdict let the digest land, while a spinner-bearing mid-turn pane, a spinner-less mid-turn frame, and a composer holding a typed draft each deferred on `unknown` or `pending`; the same run confirmed `fm_task_inbox_composer_holds` matches a doorbell line left stuck in that composer through agy's leading `>` glyph.
Steering also confirms delivery through the Herdr `idle`-to-`working` transition, and the delivery footer regex covers the tmux path.
agy renders the busy footer late for that confirm loop - about 1.5 s after Enter for a short steer and 4-5 s for a realistic longer brief, measured live on `agy 1.2.1` (2026-09-12) against the shared budget's 3 x 0.4 s - so `bin/fm-send.sh` gives agy typed targets a longer default submit-confirm budget (20 retries, about 8 s at the default cadence); an explicit `FM_SEND_RETRIES` still wins and every other harness keeps the shared 3-retry default.
`tests/fm-send-agy-confirm.test.sh` pins the raised default, `tests/fm-tmux-agent-liveness.test.sh` drives the tmux identity probe and the composer verdict on lab panes rendering agy's captured screens, `tests/fm-composer-lib.test.sh` pins the portable byte-capture verdicts, and `tests/fm-agy-harness.test.sh` pins the Herdr transition path.
The composer shape is owned once by `bin/fm-composer-lib.sh`: the identity conjunction is the one pi and polytoken use, and agy adds only its own named idle literals to that shared owner rather than a backend-specific path.
agy is not yet an arm of the live empty-composer matrix (`tests/fm-composer-matrix-live-e2e.test.sh`), so nothing re-checks that placeholder wording automatically; until agy joins the matrix the literal is held by the regression fixtures plus the dated 1.5.25 and 1.5.26 observations above.

## Supervised task: spawn, steer, relaunch, and exit through the new path

A trivial scout ran end to end through `bin/fm-spawn.sh --harness agy` against the same isolated lab session: `spawned agy-e2e1 harness=agy kind=scout` with a treehouse-provisioned worktree, `--model gemini-3.8-flash-low`, and `--effort low` all recorded in task metadata.
The worker wrote its worktree file and appended `done: agy e2e turn complete` to its status file, which lives outside the worktree, proving prompt processing, tool execution, outside-workspace file access, and a new completion event.
Durable steering held: a `bin/fm-send.sh` message landed in the task inbox, the worker appended the steered lines to both files, and its inbox record moved to `handled/`.
Same-copy relaunch held: `bin/fm-control.sh relaunch --note` replaced the worker in place on the identical worktree, model, and effort, the replacement verified both prior lines intact and appended `relaunched: done`.
Exit held: `bin/fm-control.sh exit` stopped the worker, the registry returned `agent_not_found`, and the pane remained a lone shell in the worktree with all work intact.
No automatic quota failover was exercised or claimed; every handoff above was an explicit supervised relaunch.

## Primary and secondmate integration

Primary and persistent secondmate execution is verified through native `.agents/hooks.json` integration.
Session-open digest injection is implemented by `bin/fm-sessionstart-agy.sh` on the `SessionStart` event, under a 180s hook timeout so the digest's own 120s runtime bound reports a slow stage before agy can kill the wrapper.
The wrapper forwards the payload's `conversationId` for the [repeated-startup rule](../sessionstart-nudge.md#repeated-startup-for-one-conversation).
`bin/fm-harness.sh` resolves such a deep hook chain to `agy` through a 16-hop ancestry walk, matching `bin/fm-session-lock-lib.sh`.
PreToolUse seatbelts enforce execution safety through `bin/fm-arm-pretool-check.sh --agy`, `bin/fm-cd-pretool-check.sh --agy`, and `bin/fm-subagent-pretool-check.sh --agy`.
In primary and secondmate homes, watcher commands are classified by the shared arm-command policy, `cd` commands are denied in favor of absolute paths or `cwd`, and subagent invocations (`invoke_subagent`, `define_subagent`) are denied while inspection tools (`manage_subagents`, `manage_task`) remain permitted.
Supervision continuity uses synchronous Stop-hook parking via `bin/fm-turnend-guard-agy.sh`, running `bin/fm-watch-arm.sh` (or the supervision host) which waits under the 28800s hook timeout until woken by an incoming event (bounded only when the optional `FM_AGY_PARK_TIMEOUT` is set) and falls back to bounded repair nagging via `bin/fm-turnend-guard.sh --agy`.
Session lock verification recognizes `agy` process ancestry via `bin/fm-session-lock-lib.sh`.

The active-conversation fence and its per-conversation retirement markers are specified in [`configuration.md`](../configuration.md), and the retirement behavior in [`turnend-guard.md`](../turnend-guard.md); this record covers the evidence for that guarantee, which is still only portable-test evidence ([what is still unproven](#what-is-still-unproven)).
`tests/fm-agy-primary.test.sh` pins the session-start write and its refusals (malformed id, resumed open, foreign lock owner), a retirement's one notice and the later `{}`, the stale fence a dead agy pid left behind, the park that `/clear` retires, the Stop after that park, and the retired conversation that cannot reclaim the fence through its `SessionStart` re-fire.
Each retirement path writes the conversation's marker and gives it one `continue` notice; every later Stop from it returns `{}` without parking on the watcher or claiming `state/.agy-park-owner`.

## Stop payload and transcript schema for the session-start ask guard

A Stop payload carries the conversation in `conversationId` and the absolute log path in `transcriptPath`, which points at `~/.gemini/antigravity-cli/brain/<conversationId>/.system_generated/logs/transcript.jsonl`; a silent turn ends with `terminationReason: "NO_TOOL_CALL"`.
The shape the guard consumes is:

```json
{"conversationId":"519528dc-499c-480f-8e03-7a19d99ccb65","transcriptPath":"/home/sean/.gemini/antigravity-cli/brain/519528dc-499c-480f-8e03-7a19d99ccb65/.system_generated/logs/transcript.jsonl","executionNum":1,"terminationReason":"NO_TOOL_CALL"}
```

The transcript is JSON Lines, one record per step.
Observed 2026-12-03 on `agy 1.5.23` (`agy --version`), Linux x64, in the transcript file at that path: a `session start: PLAN ...` prompt is a `USER_INPUT` record whose `source` is `USER_EXPLICIT` and whose `content` starts with the optional `<USER_REQUEST>` wrapper followed by the prompt text, and model output is a `PLANNER_RESPONSE` record whose `source` is `MODEL`.
On the same `agy 1.5.23` build the `USER_EXPLICIT` `USER_INPUT` record also carries `created_at` in ISO 8601 UTC with a `Z` suffix - `2026-12-03T14:08:49Z` on the live prompt whose body recorded the local time `2026-12-03T09:08:49-05:00` - and `PLANNER_RESPONSE` records carry the same field.
An `ask_question` call appears as `tool_calls[].name == "ask_question"` on a model record after that prompt.
The unfinished shape - the plan prompt with no later `ask_question` call - is:

```jsonl
{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-03T13:03:44Z","content":"<USER_REQUEST>\nsession start: PLAN the session cleanly.\n</USER_REQUEST>"}
{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Captain, here is the recap.","tool_calls":[]}
```

The finished shape - the same prompt followed by an `ask_question` call - is:

```jsonl
{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-03T13:03:44Z","content":"<USER_REQUEST>\nsession start: PLAN the session cleanly.\n</USER_REQUEST>"}
{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"","tool_calls":[{"name":"ask_question","args":{}}]}
{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"recap","tool_calls":[]}
```

`bin/fm-turnend-guard-agy.sh` resolves the transcript from the payload's `transcriptPath`, keys its block budget by `conversationId` and the prompt's transcript row, and reads only the transcript fields above.
It parses that prompt's `created_at` as the start of a fixed 1800-second startup window, on GNU and BSD `date` alike; when the field is absent or unparseable the window check is skipped and only the per-prompt block ceiling bounds the guard.
`tests/fm-agy-primary.test.sh` builds its fixtures from this shape.

## Sandbox: host-level scripts need bypass

Observed 2026-11-26 on `agy 1.5.18` (`agy --version`, binary `/home/sean/.local/bin/agy`), Linux x64 through the Herdr backend in a `~/.treehouse` task worktree.
`bin/fm-bearings-snapshot.sh` was invoked through agy's `run_command` tool with `BypassSandbox: false`.
The sandboxed command did not fail fast: it exited 0 but produced 17037 bytes of wrong output.
Its `claude_accounts` rows read `quota-axi not found` and its `in_flight` rows read `worktree gone (torn down?)`, because the sandbox hid the host's tree, Herdr, and IPC state.
The same command retried with `BypassSandbox: true` returned the correct snapshot, with `quota-axi` status `ok` and real backend targets.

## What is still unproven

The unauthenticated failure mode was never observed; this host's agy runs signed in, so any auth prompt is a fail-loud credential blocker, not a handled dialog.
No slash-skill invocation form was verified, so skill invocation stays natural language.
`--continue` and `--conversation` resume were never exercised; recovery uses deterministic relaunch from the brief on disk.
A live `session start: PLAN` turn was never observed being held by the session-start ask guard; its decision logic is proven only against the transcript fixtures recorded above, so an agy change to that transcript schema would leave the guard silently inert instead of failing loudly.
The active-conversation fence is proven only against synthetic payloads and the portable hook tests; no real `agy` hook payload was exercised for it, because a real `agy` print run evaluated neither `SessionStart` nor `Stop` and the TUI lab launch stopped at first-run onboarding.
The `/clear` that moves the fence - a new conversation whose own `SessionStart` rewrites the file - was therefore never observed on the real harness, so an agy change to hook evaluation or to `/clear` semantics would leave the fence silently inert instead of failing loudly.
Only the tmux arm of the identity-gated composer was driven live: Herdr and Rex supply the same agy identity through their own probes into the shared classifier, but no live Herdr or Rex pane was driven for the empty verdict, and no portable fixture pins those two probes' agy mapping either.

## Refreshing this record

Run the portable suites and the live guard after any agy upgrade, because the process name, marker set, trust dialog text, rendered busy/interrupt text, and composer placeholder literal are all vendor-controlled surfaces that the spawn gate, the busy fallback, and the composer classifier match verbatim, and the Stop payload's `transcriptPath` with its transcript record fields is the vendor-controlled surface the session-start ask guard parses:

```
bin/fm-test-run.sh tests/fm-agy-harness.test.sh
bin/fm-test-run.sh tests/fm-agy-primary.test.sh
bin/fm-test-run.sh tests/fm-composer-lib.test.sh
FM_AGY_SIGNALS_LIVE=1 bin/fm-test-run.sh tests/fm-agy-signals-live-e2e.test.sh
```
