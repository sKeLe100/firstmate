# Live validation - startup wall-clock cap (branch fm/startup-hang-timeout)

Target commit c46c53c7700e259aa9dd4f4e734c2a85428871be, base 316121861b9f6b2eb6ee38403952e24f7ce7418b.

Surface driven: the real SessionStart hook command `bin/fm-sessionstart-run.sh` (plus the shared
`bin/fm-timeout-lib.sh` it sources), as a harness invokes it, against disposable primary fixtures
(own `bin/` copy, own `FM_HOME`, own git repo on `main`, bare PATH `/usr/bin:/bin:/usr/sbin:/sbin`).
Two fault injections were used, both downstream of the changed code: a digest that stalls and
ignores TERM (reproducing the reported "session-start child still sleeping" shape), and a digest
that kills its own parent (unexpected child death).

| # | Scenario | Result | Evidence |
|---|----------|--------|----------|
| S1 | A real, unstalled startup on a disposable primary completes normally, with no cap/FAILED line | pass | 02 |
| S1b | The real digest's own `STARTUP TRUNCATED` banner still arrives (cap does not preempt it) | pass | 03 |
| S2 | Hook with a stalled, TERM-ignoring digest gives up at its 150s cap, prints `STARTUP CAPPED`, exits 0, and the digest is dead (no wedge, no frozen session) | pass | 04 |
| S2b | Same stalled digest at the base commit never gives up (still running at 160s, no report) - regression proof | pass | 05 |
| S3 | Harness cancellation (SIGTERM to the hook's process group) ends the hook and the nested digest in ~2s, so no orphan keeps the fleet lock | pass | 06 |
| S4 | Uncatchable caller death (group SIGKILL, Pi retire path) ends the nested digest in ~2s | pass | 07 |
| S5 | In a no-mistakes gate worktree the hook still stands down silently (exit 0, and exit 3 for `--pi-prerequisite`) with no cap noise | pass | 08 |
| S6 | Unwritable TMPDIR with no perl makes the cap impossible: one `STARTUP FAILED ... status 125` line, exit 0, and the open never runs uncapped - including on a root that would otherwise stand down silently | pass | 09 |
| S7 | An unexpected bounded-child death (SIGKILL/SIGTERM) is reported with its real status (`137`/`143`), never as the cap; `--pi-prerequisite` returns that status so Pi settles it as failed | pass | 10 |
| S8 | `FM_SESSION_START_TIMEOUT=200` clamps the digest budget to 165s and raises the cap to 170s, which still fires and reports below the registered 180s hook timeout | pass | 11 |

Baseline: the configured changed-selection command had already run green for this change. The two
change-local suites were re-run here too (`tests/fm-timeout-lib.test.sh`, exit 0, 35 ok;
`tests/fm-sessionstart-nudge.test.sh`, exit 0, 35 ok), see 01.

Not driven: a full vendor CLI session (Claude/Codex) with the hook registered. The changed code is
the hook command itself and its shared timeout library; both were driven end-to-end here with the
same argv/stdin/env shape a harness uses, and this host's login was not needed for that surface.
