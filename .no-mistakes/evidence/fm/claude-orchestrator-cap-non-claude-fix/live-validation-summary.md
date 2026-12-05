# Live validation — non-Claude orchestrator no longer triggers the Claude orchestrator-account worker cap

Change: `bin/fm-worker-account-lib.sh` (`fm_worker_account_orchestrator_cap_check` now returns 0
unless the resolved primary harness is `claude`, using the shared
`fm_supervision_host_primary` resolver from `bin/fm-supervision-engine-lib.sh`), plus its
`bin/fm-spawn.sh` / `bin/fm-control.sh` call sites and docs.

## How it was driven

Every scenario ran the real product in a throwaway lab home (`bin/fm-lab-home.sh create`) on a
private tmux server (`TMUX_TMPDIR=$LAB/tmux`, `tmux -L fm-lab`), inside a real 80x24 tmux pane
whose *shell executable is a copy of bash named `agy` or `claude`*. That makes the product's own
`bin/fm-harness.sh` ancestry walk — no `FM_TEST_SEAM`, no `FM_TEST_HARNESS` — report the primary
harness the scenario needs. The generated code itself was never patched for the fixture.

Real: `fm-spawn.sh`, `fm-control.sh`, `fm-harness.sh`, the tmux server/windows, git project +
worktree, `state/<id>.meta` records, exit codes.

Stubbed external boundaries only: the `claude` worker CLI (a small compiled program named `claude`
that answers `auth status` from the account root and then idles, so panes classify as a live agent),
the `treehouse` slot pool, and the Claude five-hour quota reading through the product's documented
`FM_DISPATCH_QUOTA_JSON` seam (a healthy window, so the runway gate is not what decides any case).

The BASE arm extracted the pre-change tree with
`git archive 15384722a227632b29a3de2bf047cff8454a4cb0` into the lab and ran that tree's
`bin/fm-spawn.sh` / `bin/fm-control.sh` against the identical home.

## Results

| # | Scenario | Observed |
|---|----------|----------|
| A | Gemini (`agy`) orchestrating; one live worker already on claude#2; direct order for a second worker on claude#2 | **pre-fix code: `deferred: ... admits at most 1 worker beside the orchestrator (one already holds its place); task two was not launched` / `SPAWNRC=75`, no record, no window. Fixed code: `spawned two ... account=.../accounts/reserved` / `SPAWNRC=0`, window `fm-two` exists, record carries the account, a second `CLAUDE_CONFIG_DIR=<claude#2>` worker launch is logged.** |
| B | Claude orchestrating, same home | **first worker `SPAWNRC=0`; second worker `SPAWNRC=75` with the cap deferral naming the holder, no `two.meta`, no `fm-two` window; a worker on the other declared account still `SPAWNRC=0`.** |
| C | `agy` orchestrating, adversarial config | **malformed `config/claude-orchestrator-account` still `SPAWNRC=1` (`must hold one absolute path`), no record; reserved account omitted from `config/claude-accounts` still `SPAWNRC=1` (`is not declared in config/claude-accounts`), no record.** |
| D | `fm-control.sh <id> relaunch --account claude#2` preflight, `agy` orchestrating | **pre-fix `fm-control`: `deferred: ... admits at most 1 worker beside the orchestrator` / `CTLRC=1`, task keeps its recorded account. Fixed: no cap refusal — the command proceeds past the preflight into the stop step.** |
| E | same relaunch, Claude orchestrating | **`CTLRC=1` with the cap deferral; the task keeps its recorded account.** |
| F | codex orchestrating (second non-Claude harness), same home | **`bin/fm-harness.sh` prints `codex`; first worker `SPAWNRC=0`; second worker on claude#2 `spawned two ... account=.../accounts/reserved` / `SPAWNRC=0`; window `fm-two` exists; record carries the account.** |

Pane harness probes recorded in the transcripts: the `agy` runs print `agy`, the `claude` runs
print `claude`, and the `codex` run prints `codex`, from `bin/fm-harness.sh` executed in the same
pane (both the working tree and the extracted base tree).

Files: `agy-second-worker.*`, `claude-orchestrator-cap.*`, `agy-config-refusals.*`,
`control-relaunch.*`, `control-relaunch-claude.*`, `codex-second-worker.*`
(`*.transcript.txt` = pane transcript, `*.pane.log` = raw pipe-pane log, ANSI included).
