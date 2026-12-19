# Firstmate portable test shards

`bin/fm-test-run.sh` owns portable lane composition and execution.
`bin/fm-test-isolation-proof.sh` owns the proven-isolated candidate set.

## Changed-path selection ownership

The runner's curated path map owns semantic integration coverage; execution families and portable CI partitions remain separate concerns.
Shared runner, backend, watcher-loop, and classifier changes retain broad integration mappings.
Reference evidence selects individual readers, including indirect bin, shared-helper, and wrapper-suite readers, without inheriting each reader's execution family.
The consumer walk follows executable references without a fixed depth limit and stops cycles.
Production-shell comments do not create dependencies, the runner's and isolation proof's candidate lists are selection metadata rather than executable references, and a plain filename mention in prose, a prompt, or generated brief text is not execution.
Quoted command payloads on an executed command line remain conservative references.
The walk stops at shared pass-through nodes: `bin/*-lib.sh`, `tests/lib.sh`, `tests/fixtures.sh`, `tests/*-helpers.sh`, and `tests/*-fixture.sh`.
A leaf named inside such a library is a definition site, so the walk does not climb through every file that sources it; a change to the shared file itself still selects its direct readers and curated family.
A widely invoked command (three or more direct consumers) is shared infrastructure: the walk stops there, so a leaf named by a shared command does not fan out into every suite that runs that command. At a thin hub (three or fewer direct executable `tests/*.test.sh` readers), the walk also selects and follows those readers, because they drive the path to the changed leaf; a wider hub's suites each cover one mode and are left to the curated map and full CI. A change to the shared command itself still selects its direct readers and curated family.
Curated mappings add coverage; only the wide-hub boundary above leaves a hub's suites to the curated map and full CI.
Documentation and skills select their structural contract owners and repository readers, with explicit mappings for dynamic skill and reference-directory readers.
They do not inherit browser, Pi, or runner integrations from the `pure-contract-unit` label.
Configuration and workflow files select the suites that read them: `.no-mistakes.yaml` selects its lint config contract and lint suite, `.github/` workflows select the workflow lint suite plus their repository readers, and `.tasks.toml` selects the tasks-axi suite plus repository readers; they do not inherit the `pure-contract-unit` family.

Maintain the mapping beside a new dynamic dependency that a literal reference cannot reveal, following the existing explicit Pi-extension mappings.
Keep a broad mapping where a shared implementation genuinely needs integration coverage, and add behavioral selection regressions when narrowing an owner.
Selection-count targets never justify dropping a test that executes changed code; a typical leaf change should select roughly 20-40 scripts. A core file sourced by many commands (backend, classifier, wake library, harness) may exceed 40 and relies on the broad core-change mapping plus required full CI. When pruning leaves an existing source with no executable reader, the walk falls back to the unpruned hub emission instead of failing closed.
An existing source without a mapping or a discoverable reader fails closed; deleting a source still selects remaining readers, while an unconsumed retirement selects nothing.
The runner's header and help own inspection flags such as `--list`.
The runner contract suite - [`tests/fm-test-run.test.sh`](../tests/fm-test-run.test.sh) - checks representative documentation, skill, leaf, watcher, shared-helper, shared-library, and multi-subsystem selections through the runner's public interface, with bounded counts for the recorded 18-file feature.
Required CI continues to cover the complete inventory independently of local changed-path selection.

## Verification inputs

Balance hints come from serial runs of the real lanes on `ubuntu-latest`, except where a dated refresh below records a provisional local canonical-runner sample in its place.
The concurrent isolation proof in [fm-test-isolation-proof.md](fm-test-isolation-proof.md) establishes concurrency safety, not serial CI duration.
Local timings are not interchangeable with CI timings: platform and machine load can affect each script differently and change their relative weights.

Both hint tables were refreshed on 2026-09-30 from five Ubuntu CI runs: [36583881812](https://github.com/kunchenguid/firstmate/actions/runs/36583881812), [36658498535](https://github.com/kunchenguid/firstmate/actions/runs/36658498535), [36663947738](https://github.com/kunchenguid/firstmate/actions/runs/36663947738), [36664663190](https://github.com/kunchenguid/firstmate/actions/runs/36664663190), and [36669175457](https://github.com/kunchenguid/firstmate/actions/runs/36669175457).
Use the slowest successful `duration_ms` per script across their uploaded portable timing artifacts and completed `FM_TEST_END` log markers, with the two version/platform exceptions below.
All artifact records were cross-checked against the corresponding job's markers.
This covered all 24 parallel and 201 serial members at that refresh; an existing live-capability skip is a portable-runner measurement, not a timing claim for the unavailable live integration.
Observed maxima provide conservative packing weights, not an upper bound on future durations.

Two serial-5 jobs were cancelled at their 30-minute cap and uploaded no artifact.
Their completed log markers supplement the complete runs, but a cancelled job's wall time is only a lower bound and its unfinished or never-started scripts have no completed sample.
A failed script's duration is excluded even when its lane uploaded an artifact.
In particular, run 36664663190's serial 5 finished in 22m15s with an assertion failure, not a timeout; treating that as a healthy whole-lane sample would hide the failure.
Collect successful per-script measurements for every member before calculating a split.

The single-file `tests/fm-supervision-host.test.sh` used 789123 ms from run 36669175457, after the merged [host runtime fix](https://github.com/kunchenguid/firstmate/pull/6179), rather than its pre-fix maximum of 1065298 ms.
That post-fix value had only one sample in this baseline.
The 2026-11-06 split replaced it with one PC02 offload sample per part: 267467 ms for `tests/fm-supervision-host.test.sh` and 525849 ms for `tests/fm-supervision-host-2.test.sh`, both passing, so both stay provisional until green CI artifacts replace them.
The supervision-host suite is four serial members so no one file occupies a whole CI shard: `tests/fm-supervision-host-2.test.sh` (the second half of the 2026-11-06 split above), `tests/fm-supervision-host-hook.test.sh` (Claude Stop-hook re-arm and hand-back; 24 tests, local 175562 ms, hint 403793 ms), `tests/fm-supervision-host.test.sh` (report surface, dispatch entry, BRANCH OUTCOMES, host loop wakes, closes, mirror, return), and `tests/fm-supervision-host-park.test.sh` (latch, park boundary, compaction, lock ownership; 20 tests, local 143185 ms, hint 329326 ms). Packing weights are local `duration_ms` scaled by ~2.3 for CI, replacing the 1192918 ms single-file sample from run [39642852135](https://github.com/kunchenguid/firstmate/actions/runs/39642852135) that sat alone in a serial shard and still overran: run 39765114423 cancelled that script at the 30-minute job cap. Refresh these four from Ubuntu timing artifacts on the next green run.
The native-Windows-only `tests/fm-pi-windows-shell-invocation.test.sh` retains its separate 5121 ms measurement from 2026-09-06T21:02Z instead of a portable capability skip.
The 2026-10-07 polytoken adapter tests postdate the 2026-09-30 baseline; `tests/fm-polytoken-harness.test.sh` carries 39004 ms from CI run 39357530812's timing artifacts, and the 2026-12-05 hint-drift refresh below replaced the live-guard skip's provisional local measurement with its CI-measured duration.
The 2026-10-20 hint-drift refresh from that run also raised `tests/fm-dod-lib.test.sh`, `tests/fm-git-strip-ai-trailers.test.sh`, `tests/fm-spawn-compact-adviser-disable.test.sh`, `tests/fm-spawn-orca-worktree.test.sh`, and `tests/fm-spawn-pool-base-freshen.test.sh` to their measured durations.
The 2026-11-13 hint-drift refresh from run 43535476595 raised `tests/fm-dod-lib.test.sh` from 3530 ms to its measured 11271 ms (repeated drift 3.19x).
The 2026-10-20 follow-up from run 39366488689 (portable serial 8 timing artifact) raised `tests/fm-commandcode-harness.test.sh` from 8182 ms to its measured 13970 ms (repeated drift 1.71x).
The 2026-10-28 hint-drift refresh from run 40623509626 raised `tests/fm-secondmate-liveness.test.sh` from 24564 ms to its measured 41663 ms (repeated drift 1.70x).
The 2026-10-29 hint-drift refresh from run 40913783081 (quiet re-run) raised `tests/fm-watch-triage-waits.test.sh` from 481243 ms to its measured 777719 ms (repeated drift 1.62x), and from PR 212's quiet CI run raised `tests/fm-tangle-guard.test.sh` from 8501 ms to its measured 13692 ms (repeated drift 1.61x).
The 2026-10-29 hint-drift refresh from run 40992718346 raised `tests/fm-daemon.test.sh` from 33606 ms to its measured 50984 ms (repeated drift 1.52x), and `tests/fm-llm-usage-telemetry-integration.test.sh` from 24413 ms to its measured 36848 ms (repeated drift 1.51x).
The 2026-10-29 hint-drift refresh from run 40995199128 raised `tests/fm-bootstrap.test.sh` from 50965 ms to its measured 79029 ms (repeated drift 1.55x).
The 2026-10-30 refresh raised `tests/fm-ci-workflow.test.sh` from 5833 ms to its measured 10072 ms, measured on CI run 40960822708 after this PR added the Lint aggregate and time-budget tests.
The 2026-11-02 local canonical-runner refresh provisionally raised `tests/fm-lint.test.sh` to 469094 ms and `tests/fm-test-run.test.sh` to 399453 ms; these local samples supersede the prior hints until successful CI artifacts provide replacements.
The 2026-11-03 follow-up remeasured `tests/fm-test-run.test.sh` at 141444 ms after its nested real subjects moved to fixtures, and the two parallel lanes were rebalanced for that lighter hint; the hint itself stays provisional until a green CI artifact replaces it.
The 2026-11-03 split of `tests/fm-captain-hold-lifecycle.test.sh` into three suites turned that file's 343658 ms parallel-lane hint into serial hints apportioned by measured case-time share (158600, 92900, and 92200 ms for the lifecycle, reconcile, and merge-teardown suites).
The 2026-11-03 hint-drift refresh from run 41726179368 raised those three split-suite hints to their measured durations after two consecutive runs: `tests/fm-captain-hold-lifecycle.test.sh` from 158600 ms to 243467 ms (1.54x), `tests/fm-captain-hold-reconcile.test.sh` from 92900 ms to 175140 ms (1.89x), and `tests/fm-captain-hold-merge-teardown.test.sh` from 92200 ms to 157397 ms (1.71x). That refresh moved the portable serial remainder to eleven shards (since twelve) so the packed maximum stays under the 1200000 ms target. The fork later folded the reconcile and merge-teardown cases back into `tests/fm-captain-hold-lifecycle.test.sh`, whose 856856 ms hint sums the three pre-merge table entries (483887, 187173, and 185796 ms).
The 2026-11-03 hint-drift refresh from run 41653979363 raised `tests/fm-teardown.test.sh` from 202132 ms to its measured 317102 ms (repeated drift 1.57x).
The 2026-11-04 hint-drift refresh from run 41788821296 raised `tests/fm-pr-state.test.sh` from 525 ms to its measured 862 ms (repeated drift 1.64x), and the same run's single-run warnings raised `tests/fm-operational-input.test.sh` to 3698 ms, `tests/fm-spawn-pc02-lane-guard.test.sh` to 17964 ms, `tests/fm-test-fixtures.test.sh` to 10194 ms, and `tests/fm-watch-retry-band.test.sh` to 13391 ms.
The 2026-11-04 hint-drift refresh from run 41821494108 raised `tests/fm-config-inherit-lane-caps.test.sh` from 417 ms to its measured 708 ms (repeated drift 1.70x) and `tests/fm-live-gate.test.sh` from 7452 ms to its measured 12207 ms (repeated drift 1.64x) after two consecutive runs, and `tests/fm-forge-detect.test.sh` from 193 ms to its measured 540 ms (single-run drift warning 2.80x).
The 2026-11-04 hint-drift refresh from run 41885594800 raised `tests/fm-heavy-admission.test.sh` from 2684 ms to its measured 10318 ms (repeated drift 3.84x).
The 2026-11-04 refresh from run 41889370230 raised `tests/fm-test-fixture-cleanup.test.sh` from 1446 ms to its measured 2182 ms (repeated drift 1.51x).
The 2026-11-04 hint-drift refresh from PR 238's run 41891378701 raised `tests/fm-control-relaunch.test.sh` from 114115 ms to its measured 171784 ms (1.51x), `tests/fm-muse-signals-live-e2e.test.sh` from 52 ms to 442 ms (8.50x), `tests/fm-questionnaire-refill-source.test.sh` from 139 ms to 534 ms (3.84x), `tests/fm-roundtable-coverage.test.sh` from 708 ms to 1168 ms (1.65x), `tests/fm-send-secondmate-marker-herdr-e2e.test.sh` from 80 ms to 444 ms (5.55x), `tests/fm-sessionstart-instruction-refresh-live-e2e.test.sh` from 49 ms to 434 ms (8.86x), and `tests/fm-stat-shadowing.test.sh` from 75 ms to 440 ms (5.87x); the same run also confirmed drift for `tests/fm-heavy-admission.test.sh` and `tests/fm-test-fixture-cleanup.test.sh`, whose earlier 2026-11-04 refreshes already carry those measured values.
The 2026-11-06 hint-drift refresh from PR 215's run 42159379751 raised `tests/fm-returning-session-check.test.sh` from 650 ms to its measured 1017 ms (repeated drift 1.56x) and `tests/fm-context-usage.test.sh` from 669 ms to 1125 ms (single-run drift warning 1.68x).
The 2026-11-06 hint-drift refresh from PR 248's run 42199886708 raised `tests/fm-remote-secondmate-lifecycle-inherit-e2e.test.sh` from 107758 ms to its measured 243941 ms (repeated drift 2.26x) and `tests/fm-remote-secondmate-lifecycle-supervision-e2e.test.sh` from 139257 ms to its measured 241524 ms (repeated drift 1.73x).
The 2026-11-09 hint-drift refresh from PR 251's run 42621736300 raised `tests/fm-devin-signals-live-e2e.test.sh` from 49 ms to its measured 306 ms (6.24x) and `tests/fm-test-fixture-cleanup.test.sh` from 2182 ms to its measured 3696 ms (1.69x).
The 2026-11-14 hint-drift refresh from PR 263's run 43616505698 raised `tests/fm-backend-tmux-smoke.test.sh` from 672 ms to its measured 1143 ms (repeated drift 1.70x).
The 2026-11-15 hint-drift refresh from PR 264's run 43681294435 raised `tests/fm-bootstrap-network-parallel.test.sh` from 30424 ms to its measured 67475 ms (repeated drift 2.22x) and `tests/fm-worker-account.test.sh` from 37445 ms to its measured 81494 ms (repeated drift 2.18x).
The 2026-11-16 hint-drift refresh from PR 270's run 43976918150 (ubuntu-latest moved to 26.04, a slower runner) raised the six repeated drifters, `tests/fm-lint-workflows.test.sh` (872 to 1591 ms), `tests/fm-remote-secondmate-lifecycle-inherit-e2e.test.sh` (243941 to 374937 ms), `tests/fm-spawn-compact-adviser-disable-remote.test.sh` (67968 to 108286 ms), `tests/fm-test-isolation-proof.test.sh` (2866 to 4403 ms), `tests/fm-tool-update-check.test.sh` (14383 to 25439 ms), and `tests/fm-trace-context-lib.test.sh` (221 to 491 ms), plus other drifters and unhinted scripts, and moved the portable serial remainder to twelve shards.
The 2026-11-20 hint-drift refresh from run 44807020340 raised `tests/fm-watch-triage-waits.test.sh` (777719 to 1196801 ms, 1.54x), `tests/fm-startup-growth-check.test.sh` (6479 to 9794 ms, 1.51x), and `tests/fm-harness-precedence.test.sh` (4283 to 6533 ms, 1.53x), and moved the portable serial remainder to thirteen shards because the waits hint alone nearly fills the 1200000 ms target.
The 2026-11-17 hint-drift refresh from PR 276's run 44006844023 raised `tests/fm-pc02-personal-use.test.sh` from 540 ms to its measured 910 ms (repeated drift 1.69x) and `tests/fm-review-check.test.sh` from 1255 ms to its measured 2006 ms (repeated drift 1.60x).
The 2026-11-17 hint-drift refresh from PR 276's run 44010176385 raised `tests/fm-on.test.sh` from 18589 ms to its measured 28836 ms (repeated drift 1.55x).
The 2026-11-23 hint-drift refresh from PR 328's run 45243724734 raised `tests/fm-claude-runway-admit.test.sh` from 1000 ms to its measured 1601 ms (repeated drift 1.60x).
The 2026-11-17 hint-drift refresh from PR 276's run 44013976090 raised `tests/fm-supervision-host-2.test.sh` from 525849 ms to its measured 974763 ms (repeated drift 1.85x).
The 2026-11-18 hint-drift refresh from PR 281's run 44215887347 raised the two repeated drifters, `tests/fm-fork-free-helpers.test.sh` from 995 ms to its measured 1626 ms (1.63x) and `tests/fm-test-sandbox-cache-race.test.sh` from 8977 ms to 13939 ms (1.55x), and the three single-run drifters it also recorded, `tests/fm-haiku-builder-example.test.sh` (715 to 1782 ms, 2.49x), `tests/fm-spawn-host-memory.test.sh` (6292 to 16340 ms, 2.60x, its new swap and parked-session cases), and `tests/fm-subagent-pretool-check.test.sh` (1290 to 1970 ms, 1.53x).
The 2026-11-19 hint-drift refresh from PR 280's run 44558016485 raised `tests/fm-ci-workflow.test.sh` from 10126 ms to its measured 16689 ms (repeated drift 1.65x).
The 2026-11-20 hint-drift refresh from PR 290's run 44744059932 raised `tests/fm-primary-herdr.test.sh` from 4000 ms to its measured 6030 ms (repeated drift 1.51x).
The 2026-11-20 hint-drift refresh from PR 295's run 44777981451 raised `tests/fm-remote-backlog-handoff.test.sh` from 97072 ms to its measured 152340 ms (repeated drift 1.57x). That refresh pushed the largest twelve-shard pack 455 ms over the 1200000 ms target, so it also moved the portable serial remainder to thirteen shards.
The 2026-11-21 upstream catch-up merge (upstream/main 427056c41) moved the portable serial remainder to sixteen shards: after removing the duplicated split-suite copies, the merged inventory still packed every one of thirteen shards at about 1398150 ms and fifteen at 1211735 ms, while sixteen packs at most 1196801 ms, the indivisible `tests/fm-watch-triage-waits.test.sh` hint. The `tests/fm-watch-triage-pause.test.sh`, `tests/fm-supervision-host-hook.test.sh`, and `tests/fm-supervision-host-park.test.sh` hints still describe upstream's larger files and should be refreshed from the next green run.
The 2026-12-02 hint-drift refresh from PR 380's run 46826867620 raised the one repeated drifter, `tests/fm-kimi-trust-prompt-live-e2e.test.sh` (771 to 977 ms, 1.27x), and the five single-run drifters it also recorded, `tests/fm-ask-user-authority.test.sh` (796 to 1268 ms, 1.59x), `tests/fm-backend-t3code-pr-tools-live-e2e.test.sh` (775 to 976 ms, 1.26x), `tests/fm-inactive-reconcile.test.sh` (84622 to 140618 ms, 1.66x), `tests/fm-project-origin.test.sh` (919 to 1136 ms, 1.24x), and `tests/fm-stalled-waits.test.sh` (26585 to 41952 ms, 1.58x).
The 2026-12-06 hint-drift refresh from PR 380's run 47584383278 raised the one repeated drifter, `tests/fm-inactive-reconcile.test.sh` (140618 to 254387 ms, 1.81x, after this branch's new inactive-outcome coverage), and the three single-run drifters it also recorded, `tests/fm-herdr-submit-confirm-live-e2e.test.sh` (452 to 800 ms, 1.77x), `tests/fm-no-mistakes-required.test.sh` (533 to 927 ms, 1.74x), and `tests/fm-pi-branch-live-e2e.test.sh` (408 to 810 ms, 1.99x).
The 2026-12-06 hint-drift refresh from PR 389's run 47711464689 raised the one repeated drifter, `tests/fm-send-agy-confirm.test.sh` (5752 to 8977 ms, 1.56x), and the one single-run drifter it also recorded, `tests/fm-grok-stop-live-e2e.test.sh` (400 to 680 ms, 1.70x).
The 2026-12-14 hint-drift refresh from runs 49375692686 and 49368448477, with runs 49252562226, 49243261949, 49201361749, and 49188183219 as context, raised the two scripts that drifted on consecutive runs, `tests/fm-warm-compact-herdr-live-e2e.test.sh` (274 to 633 ms, 2.31x) and `tests/fm-test-fixture-cleanup.test.sh` (4992 to 8989 ms, 1.80x), and the three single-run drifters in the same data, `tests/fm-devin-signals-live-e2e.test.sh` (342 to 629 ms, 1.84x), `tests/fm-grok-continuity-live-e2e.test.sh` (322 to 635 ms, 1.97x), and `tests/fm-host-mirror-live-e2e.test.sh` (313 to 606 ms, 1.94x), each to its slowest successful measured duration across those runs.
The 2026-12-15 coverage-guard refusal on PR 399's merged tree packed every one of nineteen shards at 1202104-1202319 ms, over the 1200000 ms target, because the newly added portable serial scripts (`tests/fm-remote-control-restart.test.sh` on the PR and `tests/fm-review-loop.test.sh` from main) each land on the 45000 ms unhinted default beside an already-saturated table; it moved the portable serial remainder to twenty shards, where the largest pack is the indivisible `tests/fm-watch-triage-waits.test.sh` hint of 1196801 ms.
The 2026-12-17 hint-drift refresh from PR 410 run 49895343620 (fm/router-context-slim, ubuntu-latest serial) raised `tests/fm-review-check.test.sh` from 2300 ms to its measured 3616 ms (repeated drift 1.57x).
The 2026-12-19 hint-drift refresh from PR 420 run 50465225492 (job 155729873563, ubuntu-latest serial) raised `tests/fm-pi-primary-live-e2e.test.sh` from 375 ms to its measured 683 ms (repeated drift 1.82x).
The 2026-11-21 hint-drift refresh raised the three repeated drifters `tests/fm-claim-check.test.sh` (550 to 844 ms), `tests/fm-precompact-checkpoint.test.sh` (179 to 499 ms), and `tests/fm-wake-drain-unread-status.test.sh` (24251 to 41228 ms) to their slowest successful measured durations across eleven portable-serial artifact sets, after the check refused on PR 301's run 44873589584 (fm-claim-check 839 ms, 1.53x) and main's run 44832131534 at 0e84eb97 (fm-precompact-checkpoint 453 ms, 2.53x; fm-wake-drain-unread-status 36801 ms, 1.52x).
The 2026-10-23 `tests/fm-approval-failover.test.sh` serial hint is a provisional local measurement of 5410 ms, the slowest of five local `bin/fm-test-run.sh` samples (4991-5410 ms), until the next CI refresh replaces it with an Ubuntu timing-artifact maximum.
The 2026-11-08 `tests/fm-capacity-auto.test.sh` (36243 ms), `tests/fm-lane-capacity-integration.test.sh` (48000 ms), and `tests/fm-lane-vitals.test.sh` (5077 ms) serial hints are provisional local measurements from one `bin/fm-test-run.sh` run on a loaded macOS host, until the next CI refresh replaces them with Ubuntu timing-artifact maxima.
The 2026-11-09 `tests/fm-stow-guard.test.sh` serial hint is a provisional local measurement of 30000 ms, above a 27436 ms `bin/fm-test-run.sh` sample on this macOS host, until the next CI refresh replaces it with an Ubuntu timing-artifact maximum.
The 2026-10-23 Kimi folder-prompt live guard, `tests/fm-kimi-trust-prompt-live-e2e.test.sh`, carried a provisional 60 ms skip measured on the Linux host that recorded its captures; the 2026-12-02 hint-drift refresh replaced it with its measured 977 ms on Ubuntu CI.
The 2026-11-03 `tests/fm-herdr-projected-cd-live-e2e.test.sh` serial hint is provisionally 28000 ms, above a successful 27692 ms local runner sample exercising Herdr 0.9.5 on macOS arm64, until the next CI refresh replaces it with an Ubuntu timing-artifact maximum.
The 2026-10-27 `tests/fm-claude-account-quota.test.sh` serial hint is a provisional local measurement of 2492 ms, the slowest of five local `bin/fm-test-run.sh` samples (1930-2492 ms) on a Linux host, until the next CI refresh replaces it with an Ubuntu timing-artifact maximum.
The 2026-11-04 `tests/fm-install-herdr.test.sh` serial hint is a provisional local measurement of 1000 ms, above the slowest of five `bin/fm-test-run.sh` samples (155-223 ms) on a Linux host, until the next CI refresh replaces it with an Ubuntu timing-artifact maximum.
The 2026-10-26 `tests/fm-test-tap-verify.test.sh` serial hint is a provisional local measurement of 1000 ms, above a 238 ms `bin/fm-test-run.sh` sample on this Linux host, until the next CI refresh replaces it with an Ubuntu timing-artifact maximum.
The 2026-11-08 `tests/fm-lavish-url.test.sh` serial hint is a provisional local measurement of 30000 ms, above the slowest of three `bin/fm-test-run.sh` samples (25148-26650 ms) on a Linux host, until the next CI refresh replaces it with an Ubuntu timing-artifact maximum.
The 2026-10-27 read-repetition suites carry provisional Linux x86_64 local runner maxima: 602 ms for `tests/fm-read-repetition.test.sh` (six successful samples, 528-602 ms) and 1110 ms for `tests/fm-read-repetition-live.test.sh` (five successful samples, 949-1110 ms).
`tests/fm-park.test.sh` is now a portable parallel member; its 70085 ms parallel hint is its completed passing Ubuntu `FM_TEST_END` sample from CI run [42730709201](https://github.com/kunchenguid/firstmate/actions/runs/42730709201), and `tests/fm-arm-pretool-check.test.sh` moved to parallel lane 2 to keep the lanes within 5%.
The live samples exercised installed Pi 1.4.0 RPC without capability skips; they are not CI timing evidence or timings for unavailable harnesses.
Both suites retain serial placement and full coverage; replace these provisional hints with Ubuntu timing-artifact maxima at the next CI refresh.
The 2026-10-29 `tests/fm-live-lab-isolation.test.sh` serial hint is a provisional local measurement of 6459 ms, the slowest of six `bin/fm-test-run.sh` samples (4308-6459 ms) taken inside a private `unshare -Urm` /tmp on this Linux host, until the next CI refresh replaces it with an Ubuntu timing-artifact maximum.
The 2026-10-27 `tests/fm-codex-stop-park.test.sh` serial hint is a provisional local measurement of 35000 ms, above the slowest of the `bin/fm-test-run.sh` samples (20170-34700 ms) on a macOS arm64 host, until the next CI refresh replaces it with an Ubuntu timing-artifact maximum.
The 2026-10-28 Antigravity primary tests entered the serial table as provisional hints until a CI refresh replaced them with Ubuntu timing-artifact maxima; the 2026-12-05 hint-drift refresh below replaced `tests/fm-agy-primary.test.sh`'s provisional 45000 ms with its measured duration.
The wedge-cap suite carries the Ubuntu measurements from CI run [39597689178](https://github.com/kunchenguid/firstmate/actions/runs/39597689178) - 374225 ms for `tests/fm-watch-wedge-cap.test.sh` and the 74 ms live-guard skip for `tests/fm-watch-wedge-cap-live.test.sh` - in place of the provisional local measurements the suite first carried (1003000 ms and the 155 ms skip), which overstated the CI cost of both.
They are not a formality: without a hint the suite is packed on the 45000 ms default, which puts it beside a shard already holding most of the `PORTABLE_SERIAL_MAX_WEIGHT_MS` (1200000 ms, 20 minutes) packing target, so that shard would really have run past it while the coverage guard still passed.
`test_portable_serial_packing_budget_boundary` now pins every other fixture script to 1 ms, so packing exactly at the 1200000 ms budget is accepted and one millisecond above it is refused even when real serial members have no hint.
The coverage-guard test owns modeled real-hint headroom under that budget.
The 2026-11-21 Claude-account relaunch cases are back in `tests/fm-control-relaunch.test.sh`, whose 283927 ms hint is the sum of the merged file's previous 256063 ms, the account split's provisional 16661 ms, and the move-session split's provisional 11203 ms; refresh it from an Ubuntu timing artifact at the next CI refresh.
The 2026-11-23 hint-drift refresh from PR 321's run 45115152783 raised `tests/fm-self-repo-role.test.sh` from 7363 ms to its measured 11958 ms (repeated drift 1.62x).
The 2026-11-27 hint-drift refresh from PR 349's run 45955146183 raised `tests/fm-check-unregister.test.sh` from 770 ms to its measured 1161 ms (repeated drift 1.51x).
The 2026-11-23 hint-drift refresh from PR 325's run 45220105051 and PR 323's run 45222983505 raised `tests/fm-haiku-builder-example.test.sh` from 1782 ms to its measured 3542 ms (repeated drift 1.99x), `tests/fm-worker-account.test.sh` from 87493 ms to its measured 133369 ms (repeated drift 1.52x), `tests/fm-cmux-claude-composer-live-e2e.test.sh` from 99 ms to its measured 361 ms (repeated drift 3.65x), and the single-run warning for `tests/fm-claude-runway-admit.test.sh` from 1000 ms to its measured 1502 ms (1.50x).
The session-start hint retains its pre-optimization maximum until CI measures the shorter fixture-only home-summary bound; do not discount a local speedup from CI packing weights.
The T3 Code backend suites carry the slowest successful Ubuntu samples from CI runs [39463576576](https://github.com/kunchenguid/firstmate/actions/runs/39463576576), [39814995718](https://github.com/kunchenguid/firstmate/actions/runs/39814995718), and [39883948163](https://github.com/kunchenguid/firstmate/actions/runs/39883948163) - 239245 ms for `tests/fm-backend-t3code.test.sh`, 57613 ms for `tests/fm-t3-mcp.test.sh`, 283 ms for `tests/fm-watch-inbox-meta.test.sh`, and the 51 ms and 52 ms live-guard skips for `tests/fm-backend-t3code-live-e2e.test.sh` and `tests/fm-backend-t3code-pr-tools-live-e2e.test.sh`.
`tests/fm-backend-t3code.test.sh` and `tests/fm-t3-mcp.test.sh` run in the portable parallel lanes, so those two values sit in `portable_parallel_weight_hints`: every case id the backend suite spawns carries a per-run suffix and its cleanup removes only the `/tmp/fm-<id>` directories that run created, and both suites passed running concurrently with each other and beside another parallel suite (see [`fm-test-isolation-proof.md`](fm-test-isolation-proof.md)).

The new `tests/fm-remote-herdr-identity.test.sh` serial hint is provisionally 6158 ms, from a successful local macOS arm64 `bin/fm-test-run.sh` sample on 2026-11-08. Replace it with an Ubuntu timing-artifact maximum at the next CI refresh; this is not whole-shard CI timing evidence.

### Provisional admission and browser cleanup hints

The admission and browser cleanup suites postdate the 2026-09-30 CI baseline and use provisional local serial hints until their next CI refresh.
On 2026-11-02, two complete focused runs on Linux WSL2 (kernel 6.18.33.2, Bash 5.3.9, ShellCheck 0.11.0) measured the following successful script durations in milliseconds.
Only these two entries use these local seeds; existing CI measurements are retained.

| Suite | Sample 1 | Sample 2 | Initial hint (maximum) |
| --- | ---: | ---: | ---: |
| `tests/fm-heavy-admission.test.sh` | 2528 | 2684 | 2684 |
| `tests/fm-teardown-browsers.test.sh` | 18597 | 24607 | 24607 |

Refresh with two serial focused runs, retaining the emitted JSON and `FM_TEST_END` markers in the chosen artifact directory:

```sh
timing_dir=$(mktemp -d)
for sample in 1 2; do
  bash bin/fm-test-run.sh --jobs 1 --per-script-timeout-secs 120 \
    --json "$timing_dir/timing-$sample.json" \
    tests/fm-heavy-admission.test.sh tests/fm-teardown-browsers.test.sh || exit
done
```

Both samples reported `FM_TEST_SUMMARY total=2 failed=0 skipped_gate=0`.
These weights replace the unmeasured fallback for the new suites without changing the coverage or packing limits.

## Parallel lanes

The two parallel lanes use longest-processing-time assignment over those hints.
[`tests/fm-pi-primary-types.test.sh`](../tests/fm-pi-primary-types.test.sh) owns its typecheck dependencies independently of the lane's installed Pi runtime.
[`bin/fm-test-run.sh`](../bin/fm-test-run.sh) holds the duration values in `portable_parallel_weight_hints` and the ordered memberships and lane-specific prerequisite constraints beside `list_portable_parallel_1` and `list_portable_parallel_2`.
Read the derived packing estimates with that runner's `--check-coverage`; its header and `--help` own the output fields and the selection-specific `--list-scheduled` weight rules.
The largest individual hint sets a lower bound on the estimated duration of any split, regardless of how evenly the remaining work is assigned.
The CI cap follows the three-tier timeout policy in [Timeouts](#timeouts) below.

The runner contract suite, in `test_portable_parallel_lanes_stay_duration_balanced`, requires every parallel member to have a hint and the lane sums to differ by no more than five percent of the larger sum.
Its scheduling regressions also check stored parallel lane order and preserve serial-weight scheduling for other selections.
These checks do not detect a script outgrowing an existing hint or establish measured job headroom.
Refresh `portable_parallel_weight_hints` with the slowest completed `duration_ms` per script from several green CI runs' `fm-test-timing-portable-parallel-*` artifacts whenever the parallel set gains scripts or a member grows materially.

The `tests/fm-remote-secondmate-lifecycle-e2e.test.sh` (98640 ms), `tests/fm-remote-secondmate-lifecycle-inherit-e2e.test.sh` (374937 ms), and `tests/fm-remote-secondmate-lifecycle-supervision-e2e.test.sh` (673928 ms) hints sum to 1147505 ms. Those values replaced the 1005249 ms completed, passing `FM_TEST_END` sample from Ubuntu run [41289019354](https://github.com/kunchenguid/firstmate/actions/runs/41289019354) and its 345655 ms predecessor after rex lifecycle coverage outgrew them, and serial shard 9 once reached the 30-minute job cap while running later tests. Nineteen serial shards accommodate those weights within the modeled budget and timeout policy. These are recorded per-script hints, not a successful whole-shard timing or a guarantee of future headroom.

## Portable serial remainder

`portable-serial` includes every `tests/*.test.sh` that is neither proven-isolated nor `real-herdr-gated`.
It keeps watcher, lock, AFK, real tmux, daemon, secondmate lifecycle, bootstrap, the `live-harness-optin` family, GUI-backend, and other unproven work serial.
Membership is derived rather than enumerated, so a newly added test lands here by default.

## Portable serial CI shards

On green CI run [30725985757](https://github.com/kunchenguid/firstmate/actions/runs/30725985757), that remainder accumulated 19m04s of script time against the 20-minute job timeout in force at the time.
On [PR 1495](https://github.com/kunchenguid/firstmate/pull/1495), its main step ran about 19m51s before the job was cancelled at that boundary.
`portable-serial-<k>of<n>` splits it across `n` separate CI runners.
Each shard is still strictly serial in itself, and separate runners mean no two of these stateful scripts ever share a machine, so the split needs no concurrency isolation proof.

`bin/fm-test-run.sh` owns `n` and refuses any lane whose `of<n>` disagrees with it.
`.github/workflows/ci.yml` derives the same `n` from `strategy.job-total` rather than a literal, so changing the shard count in either file without the other fails the lane loudly instead of leaving part of the required suite unrun.

Assignment is longest-processing-time bin packing over per-script duration hints embedded in `bin/fm-test-run.sh`.
[Verification inputs](#verification-inputs) owns the measurement provenance and exceptions.
A script with no hint gets the conservative `PORTABLE_SERIAL_DEFAULT_WEIGHT_MS` default.
Hints only affect balance: the coverage guard keeps the partition complete and disjoint whatever they say, so a stale hint costs a slower shard rather than lost coverage.
Balance is still worth keeping current, because enough unmeasured scripts let one shard carry more than twice another shard's real work and reach the job cap while another runner sits idle.
`bin/fm-test-run.sh --check-coverage` reports the unmeasured share as `serial_unhinted=` and refuses past `PORTABLE_SERIAL_MAX_UNHINTED_PERCENT`.
That catches missing hints, not stale existing hints: the host suite still had a 41512 ms hint after growing to over 1000 seconds in CI, so the old split placed it beside another 12 minutes of work while passing the guard.
Refresh the hints whenever a serial member grows materially or the lane gains scripts, rather than waiting for missing-hint coverage to trip.

`bin/fm-test-run.sh` owns the per-shard packing, so its `--check-coverage` output is the current account of lane size and coverage rather than a copied inventory.
Its header and `--help` own the modeled-budget check and output fields; read the current estimates from `--check-coverage` instead of retaining copied lane sums here.
The runner contract suite, in `test_portable_serial_packing_budget_boundary`, verifies acceptance exactly at the budget and refusal one millisecond above it through the executable runner.
The longest script, `tests/fm-watch-triage-waits.test.sh`, is the indivisible floor for this layout.
The watch-triage suite is three serial members so no one file occupies a whole CI shard: `tests/fm-watch-triage.test.sh` (classifier, signal/turn-end absorb, wedge ladder, gone endpoints, TERM, busy-pane age, timer repair, procevent, heartbeat/afk hand-off, exit picker; hint 592950 ms), `tests/fm-watch-triage-pause.test.sh` (declared waits, captain-call holds, pause transitions, away/quiet holds, paused-until and background-job waits; hint 466750 ms), and `tests/fm-watch-triage-waits.test.sh` (the earlier split, including the wedge-threshold deferrals).
Those hints are the per-file sums of per-test durations from the slowest CI sample, run [40280579086](https://github.com/kunchenguid/firstmate/actions/runs/40280579086), rounded up, replacing the 1074843 ms single-file sample that sat in a serial shard with about 27.8 minutes of tests against the 30-minute job cap.
The estimates use per-file maxima from different runs, not measured rebalanced jobs or an end-to-end latency guarantee.
The baseline watch-triage samples, taken before it was split with `tests/fm-watch-triage-waits.test.sh`, range from 944375 to 1074843 ms for both parts together, while each observed completed portable job adds at most 30 seconds beyond its summed scripts in these runs.
Even so, maxima from five runs do not establish a P95 or guarantee future headroom.
Job timeouts remain hang tripwires under the policy in [Timeouts](#timeouts) below; they are not the desired healthy duration.
`tests/fm-ci-workflow.test.sh` compares the parsed CI matrix to the executable runner lanes, and the runner rejects parallel `--jobs` on a serial lane even when that shard has only one member.

Refresh the CI-derived hints by downloading the per-shard timing artifacts from several green CI runs and replacing the `portable_serial_weight_hints` table in `bin/fm-test-run.sh` with the slowest measured `duration_ms` per `path`:

Run this from the home's own clone so `gh` resolves the repository whose CI
produced the artifacts (this home's runs live in its own fork, not the upstream
template); pass `-R <owner>/<repo>` only to target a different repository.

```sh
for run in <run-id> <run-id> <run-id>; do
  gh-axi run download "$run" -R kunchenguid/firstmate --dir "/tmp/fm-serial/$run"
done
jq -r '.scripts[] | select(.exit == 0) | [.path, .duration_ms] | @tsv' /tmp/fm-serial/*/fm-test-timing-portable-serial-*/*.json \
  | awk -F'\t' '$2 > m[$1] { m[$1] = $2 } END { for (p in m) print p, m[p] }' \
  | LC_ALL=C sort
bin/fm-test-run.sh --check-coverage
```

A timed-out shard may upload no artifact, so include a complete green run or the slowest scripts go unmeasured in exactly the shard that needs them most.
Completed shards from a partial run can supplement that complete baseline, but never treat missing tail scripts or the timeout duration as successful samples.
Measure native-Windows-only scripts through the focused Git Bash runner and retain that `duration_ms` separately, because the portable CI shards skip them.

## Coverage guard

`bin/fm-test-run.sh --check-coverage` verifies that both parallel lanes partition the proven-isolated set.
It also verifies that the parallel lanes, portable serial lane, and real-Herdr family are disjoint and cover every `tests/*.test.sh` script.
It separately verifies that the portable serial CI shards are non-empty, disjoint, and together equal the portable serial lane.
Its hint-coverage and modeled-budget checks are described in [Portable serial CI shards](#portable-serial-ci-shards); neither replaces inspection of actual CI timing artifacts.

`--check-coverage` only proves the shard partition is complete and disjoint; it says nothing about whether a *present* hint is still an honest number, so a hint could go stale for months without ever failing anything.
`bin/fm-test-run.sh --check-hint-drift [--hint-drift-history <path>] <lane.json> [more lane.json...]` closes that gap: given a green run's per-lane timing artifacts, it takes the slowest measured `duration_ms` per script across every input and flags it when that measured duration exceeds the script's recorded hint by more than `PORTABLE_SERIAL_HINT_DRIFT_MULTIPLIER` (1.5x).
A script that drifts on only one run is logged as a `::warning::`, not a failure - shared-runner noise can swing a single ordinary green run past the margin without the hint actually being stale (this is what forced the multiplier to 2x for a while; see git history).
The check also requires the measured duration to exceed its hint by at least `PORTABLE_SERIAL_HINT_DRIFT_FLOOR_MS` (250ms) before counting the ratio at all, so a ~50ms script crossing 1.5x on a ~30ms swing (51->88ms, 54->82ms) is scheduler noise, not drift; 250ms absorbs that noise while a script genuinely drifting in the 1-2s range (e.g. 1106->2985ms) still flags. `--hint-drift-history` persists this run's drift set to `<path>` and compares it against what was persisted there on the previous run; the check refuses only when the *same* script drifts on two consecutive runs, so a genuine, sustained regression still gets caught while a lone noisy run no longer produces a false red. Without `--hint-drift-history` nothing can ever be confirmed twice, so the check can only warn.
`.github/workflows/ci.yml`'s `Behavior timing aggregate` job runs this automatically against the just-completed portable-serial shard artifacts, after `tests-portable-serial`, restoring and saving the history file across runs via `actions/cache` (keyed per run, with a prefix `restore-keys` to pick up the latest prior one) so a hint drifting stale for two consecutive runs (as `fm-watch-triage`'s 262.6 s hint did against a real 444-484 s, and `fm-teardown`'s 97.6 s did against a real 136-161 s, both undetected until the 2026-09-14 red main) fails CI instead of only costing shard balance.
Refresh the table per the procedure above when this check fails.

## Timing artifacts

Portable shards, each portable serial shard, and the Herdr lane upload runner-generated timing JSON.
`bin/fm-test-run.sh --aggregate-json` creates the combined summary artifact.
`.github/workflows/ci.yml` owns the exact artifact names and aggregation wiring.

## Lint partitions and end-to-end latency

`bin/fm-lint.sh` owns the canonical CI partitions (CI runs every one), each attempting full source-aware ShellCheck analysis and running workflow validation and backend-purity checks.
Each partition also audits its selected roots once without source following, and the canonical partitions together cover the canonical roots exactly once for that audit; audit failures fail the required lint job.
CI requires its per-root bounds, so an unenforceable deadline or address-space limit refuses lint rather than running uncapped; the script header owns the envelope, per-root execution contract, and memory fallback.
Its `--list-files` interface exposes partition membership; `tests/fm-lint.test.sh` verifies complete/disjoint executed roots, source-aware analysis, the no-source audit, and fallback reporting with small real-ShellCheck fixtures.
The workflow uploads each partition's quiet telemetry plus its per-root lifecycle sidecar to distinguish analysis cost, memory use, and host contention.
[`CONTRIBUTING.md`](../CONTRIBUTING.md#maintaining-required-checks) documents the required `Lint` aggregate and its failure behavior when a partition does not succeed.
Each partition also runs `bin/fm-lint-budget.sh`, which warns at 50 percent and fails at 70 percent of the lint job's own `timeout-minutes`, so a slowdown surfaces before the cap cancels the job.
No fast mode, path skips, or paid runner provisioning is part of this layout.

The longer-term performance objective remains a complete green run under fifteen minutes including start delay, but the three watch-triage members still sum to about 26 minutes of CI test time.
The immediate packing target is the runner's modeled script budget, not a claim that more shards alone can make an indivisible script faster.
The layout uses long-lived Linux jobs (twenty serial, two parallel, Herdr, and one per canonical lint partition), plus short checks and macOS; insufficient shared account capacity can erase the packing gain.
Compare complete before/after runs, preserve cancelled and partial-run evidence, and measure a representative normal-run sample before claiming a P95 improvement.
The workflow retains per-PR supersession and keeps only the newest of close main pushes' runs, without changing the compliance workflow's event semantics.

## Local entry points

[CONTRIBUTING.md](../CONTRIBUTING.md) owns the local test policy and common entry points.
`bin/fm-test-run.sh --help` owns exact lane names, selection flags, and bounded `--jobs` mechanics.

## Timeouts

CI job timeouts follow one three-tier policy, so the workflow reads as a policy rather than as a collection of per-job numbers.
Every tier is a hang tripwire with headroom above the healthy duration, never a packing estimate or a runtime target.
A lane that reaches its tier bound needs investigation and a distribution or runtime fix, not a larger timeout to fit the same work.

| Tier | Jobs | Bound | Rationale |
|---|---|---|---|
| Fast | coverage guard, repo invariants, timing aggregate, Lint aggregate, Full suite verdict | 5 minutes | Seconds-long local work, so the tripwire only catches a hung runner. |
| Normal | portable parallel shards | 30 minutes, one value shared by every job in the tier | One shared hang tripwire keeps ordinary test lanes on the same policy instead of allowing per-lane packing estimates or one-off caps to set the bound. |
| Heavy | Herdr | family-run step 20 minutes under a 75-minute job-level last-resort backstop | Healthy runs finish in about 7-10 minutes, so the step tripwire fails a wedged suite while the `always()` cleanup and timing upload still run, and the job cap only catches a hang outside that step. |

This fork keeps two measured normal-tier overrides, each still a hang tripwire rather than a healthy duration:

| Job | Bound | Rationale |
|---|---|---|
| lint partitions | 45 minutes | This fork's merged script set measured 20-22 minutes on main and overran a 25-minute cap on the 2026-09-14 upstream sync. |
| portable serial 1-20 | job 40 minutes; per-script bound derived by `bin/fm-test-run.sh` | A merged lane previously measured 26.5 minutes. The per-script bound remains a second tripwire derived at `PORTABLE_SERIAL_TIMEOUT_MULTIPLIER` (2x) the slowest hint and clamped under CI to the job cap less its setup reserve (`PORTABLE_SERIAL_JOB_TIMEOUT_SECS` minus `PORTABLE_SERIAL_JOB_RESERVE_SECS`), so a wedged script fails with captured output before the job cap. `--check-coverage` reports the current environment's derived value as `portable_serial_timeout_secs` along with `portable_serial_reserve_secs`, and the runner contract suite checks the CI-clamped bound plus reserve against this cap parsed from the workflow. Pass `--per-script-timeout-secs` explicitly to override it for one invocation. |

The fork also removed the macOS stock Bash job (the workflow's own comment owns that ruling), so it belongs to no tier.
[`.github/workflows/ci.yml`](../.github/workflows/ci.yml) holds the executable values and names each job's tier or fork override beside its `timeout-minutes`; `bin/fm-test-run.sh` owns the portable-serial per-script bound, derived from the hint table so it cannot lose margin independently of a hint refresh.
[`tests/fm-ci-workflow.test.sh`](../tests/fm-ci-workflow.test.sh) holds the policy against the parsed workflow: every job belongs to exactly one tier or the fork override list, the tiers carry exactly three distinct job-level values, the fast tier stays within 5-10 minutes, the normal jobs share one 30-minute budget, the fork overrides keep their pinned caps, and the Herdr family-run step is the 20-minute tripwire below its job backstop with an `always()` teardown after it.
A passing coverage guard does not establish a healthy job duration; refresh the healthy figures above from the lanes' uploaded timing artifacts.

The suspected mechanism behind the wedged script that motivated the per-script bound above is a rare bash async-signal/trap race in `bin/fm-wake-lib.sh`'s lock-wait/handoff path (`_fm_lock_acquire_wait_handoff`, `fm_lock_acquire_wait_bounded`) under external process-group kill; it has not been reproduced locally and `fm-wake-lib.sh` is safety-critical, so no fix has been attempted there pending real reproduction.
The 2026-11-23 hint-drift refresh from PR 320's run 45127152954 raised `tests/fm-self-repo-role.test.sh` from 7363 ms to its measured 12589 ms (repeated drift 1.71x).
The 2026-11-23 upstream catch-up hint-drift refresh from PR 322's run 45187699838 raised the 38 suites the merge grew or that carried upstream-runner hints to their measured durations; the larger hints pushed the largest serial shard past the 1200000 ms target, so `PORTABLE_SERIAL_SHARDS` rose from 16 to 17 with the matching `shard` matrix in ci.yml.
The same refresh was repeated from run 45221055876: 20 more suites (the four repeated drifters, the eleven single-run warnings, and five just under the 1.5x line) were raised to their slowest measured duration across runs 45187699838 and 45221055876; the largest serial shard still packs under the target at 17 shards, so the shard count did not change.
The final 2026-11-23 full refresh raised every portable-serial hint below its slowest measured duration across PR 322's runs 45187699838, 45221055876 and 45229918921 and main's runs 45280273558 and 45290702828 (211 suites) to that measured value, so `PORTABLE_SERIAL_SHARDS` rose from 17 to 19 with the matching `shard` matrix in ci.yml. `tests/fm-supervision-host-2.test.sh` (974763 ms) and `tests/fm-watch-triage-waits.test.sh` (1196801 ms) keep main's hints: their slowest samples (1283519 ms and 1258730 ms) exceed the 1200000 ms shard target on their own, sit inside the 1.5x drift margin, and swung to about 540000 ms on other runs.
The 2026-11-25 hint-drift refresh from PR 344's run 45662342329 raised `tests/fm-mistakes-review.test.sh` from 290 ms to its measured 820 ms (repeated drift 2.83x).
The 2026-11-27 hint-drift refresh from PR 351's run 46069946007 raised `tests/fm-peek-remote.test.sh` from 1558 ms to its measured 2385 ms (repeated drift 1.53x) and `tests/fm-update.test.sh` from 18181 ms to its measured 28258 ms (repeated drift 1.55x).
The 2026-11-27 hint-drift refresh from PR 353's run 46104501087 and main's run 46087966919 raised `tests/fm-project-mode.test.sh` from 615 ms to its slowest measured 968 ms (repeated drift 1.57x) and `tests/fm-spawn-host-memory.test.sh` from 22430 ms to its slowest measured 36224 ms (repeated drift 1.61x).
The 2026-11-27 hint-drift refresh from PR 349's run 45955146183 raised `tests/fm-check-unregister.test.sh` from 770 ms to its measured 1161 ms (repeated drift 1.51x).
The 2026-11-28 hint-drift refresh from PR 360's run 46217147650 raised `tests/fm-rovo-signals-live-e2e.test.sh` from 291 ms to its measured 605 ms (repeated drift 2.08x).
The 2026-11-28 hint-drift refresh from main's run 46159789587 raised `tests/fm-guard-stale-banner.test.sh` from 21260 ms to its measured 38780 ms (repeated drift 1.82x); the largest serial shard still packs under the 1200000 ms target at 19 shards, so the shard count did not change.
The 2026-11-28 hint-drift refresh from PR 357's run 46182434148 timing-aggregate job 141114196890 (both attempts measured 98425 ms) raised `tests/fm-wake-drain-open-decisions-cursor.test.sh` from 65080 ms to its measured 98425 ms (repeated drift 1.51x); the largest serial shard still packs under the 1200000 ms target at 19 shards, so the shard count did not change.
The 2026-11-29 hint-drift refresh replaced the provisional local hint for `tests/fm-backlog-archive.test.sh` (4510 ms) with its slowest measured 19064 ms from PR 354's runs 46135294350 (19064 ms) and 46278647885 (15732 ms, repeated drift 3.49x).
The 2026-11-30 hint-drift refresh from PR 364's run 46432335441 raised `tests/fm-wake-drain-open-decisions.test.sh` from 12179 ms to its measured 39391 ms (repeated drift 3.23x, matching 38187 ms in run 46251714050) after the PR added presentation-coverage tests; the largest serial shard still packs under the 1200000 ms target at 19 shards, so the shard count did not change.
The 2026-12-02 hint-drift refresh from PR 375's run 46777805692 raised `tests/fm-teardown.test.sh` from 488962 ms to its measured 740019 ms (repeated drift 1.51x).
The 2026-12-02 hint-drift refresh from PR 379's run 46803455794 timing-aggregate job 143210052671 raised `tests/fm-kimi-trust-prompt-live-e2e.test.sh` from 339 ms to its measured 771 ms (repeated drift 2.27x) and `tests/fm-sessionstart-nudge.test.sh` from 90178 ms to its measured 135484 ms (repeated drift 1.50x), and the same run's single-run warnings raised `tests/fm-backend-t3code-pr-tools-live-e2e.test.sh` from 415 ms to its measured 775 ms (1.87x) and `tests/fm-project-origin.test.sh` from 490 ms to its measured 919 ms (1.88x), superseding the provisional Kimi folder-prompt and T3 Code PR-tools live-guard skips recorded above; the largest serial shard still packs under the 1200000 ms target at 19 shards, so the shard count did not change.
The 2026-12-02 hint-drift refresh from PR 378's run 46987696413 timing-aggregate job 143864098919 raised `tests/fm-cmux-claude-composer-live-e2e.test.sh` from 361 ms to its measured 796 ms (repeated drift 2.20x), and the same run's single-run warnings raised `tests/fm-send-secondmate-marker-herdr-e2e.test.sh` from 444 ms to its measured 803 ms (1.81x) and `tests/fm-trace-context-lib.test.sh` from 692 ms to its measured 1136 ms (1.64x); the largest serial shard still packs under the 1200000 ms target at 19 shards, so the shard count did not change.
The 2026-12-02 hint-drift refresh from PR 381's run 46896978232 raised `tests/fm-pr-state-live-e2e.test.sh` from 292 ms to its measured 585 ms (repeated drift 2.00x); the largest serial shard still packs under the 1200000 ms target at 19 shards, so the shard count did not change.
The 2026-12-05 hint-drift refresh from PR 384's run 47531204377 timing-aggregate job 145716728614 raised `tests/fm-agy-primary.test.sh` from 45000 ms to its slowest measured 74474 ms (repeated drift 1.60x), `tests/fm-polytoken-signals-live-e2e.test.sh` from 443 ms to its slowest measured 764 ms (repeated drift 1.70x), and `tests/fm-supervision-host-attended-live-e2e.test.sh` from 330 ms to its slowest measured 773 ms (repeated drift 2.31x), using the slowest samples across this branch's runs 47476139818 and 47531204377; the largest serial shard still packs under the 1200000 ms target at 19 shards, so the shard count did not change.
The 2026-12-05 hint-drift refresh from PR 386's run 47571641676 timing-aggregate job 145844263983 raised `tests/fm-calm-claude-mod-live-e2e.test.sh` from 399 ms to its measured 879 ms (repeated drift 2.20x) and `tests/fm-harness-adapter-instructions-live-e2e.test.sh` from 451 ms to its measured 874 ms (repeated drift 1.94x); the largest serial shard still packs under the 1200000 ms target at 19 shards, so the shard count did not change.
