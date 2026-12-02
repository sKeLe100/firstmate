# Live validation: fleet versions collector

The collector and reader were driven as an end user runs them, from a disposable
lab home built by `harness/setup.sh`. Nothing touched the operator home: the lab
set `FM_HOME`/`HOME` to its own directory, `XDG_CONFIG_HOME` kept only the machine's
existing `gh` login, `FM_VERSIONS_SSH` pointed at a fake ssh, and a local HTTP
stand-in served the Forgejo `/api/v1/version` endpoint.

Real inputs: the host's own `node`, `npm`, `python3`, `git`, `docker` (daemon and
running containers), `gh`, `wsl.exe` (UTF-16 output) and the real npm/pip registries,
GitHub, Codeberg and nodejs.org feeds. Only PC02's ssh transport was faked (it
executes the collector's real delivered remote script locally).

| Scenario | Artifact |
| --- | --- |
| cold home states absence and points at `arm` | `outputs/s1-cold-home.txt` |
| `arm` registers the daily check; the watch shim collects once per interval | `outputs/s2-arm-shim-status.txt` |
| real sweep: installed vs latest for tools and runtimes | `outputs/s3-tools-runtimes-services.txt`, `outputs/report-full.txt` |
| a container named like a configured service keeps both rows | `outputs/report-full.txt` (PC01 `pocket-id` service + `docker:pocket-id`) |
| projects: release, merged-unreleased, last worked, real merged PR | `outputs/s4-s5-projects-dependencies.txt` |
| dependencies: outdated count, named security/major rows only | `outputs/s4-s5-projects-dependencies.txt`, `outputs/snapshot.json` |
| python audit targets the project virtualenv, not pip-audit's env | `outputs/s5-pip-audit-targeting.txt` |
| unreadable sources are named; empty tables stay empty | `outputs/s6-unreadable-sources.txt`, `outputs/s6-snapshot.json` |
| PC02 batch reports runtimes, services, projects, dependencies | `outputs/s7-pc02.txt`, `outputs/final-report.txt` |
| PC02 failures are named, not zeroed (unreachable and unsafe host) | `outputs/s7-pc02.txt` |
| freshness, interval seams, and the `start` gate | `outputs/s8-freshness-interval-lock.txt` |
| `start` is single-flight; `--force` does not break the lock | `outputs/s8-freshness-interval-lock.txt` |
| usage errors refuse and `disarm` removes the record | `outputs/s9-usage-errors-disarm.txt` |
| final combined snapshot (PC01 + PC02) | `outputs/snapshot-final.json`, `outputs/final-report.txt` |
| collector + test change made by this phase | `outputs/fix.diff` |

The first live PC02 run exposed a real defect: the remote batch arrives on stdin
(`bash -s`), and `wsl.exe --version` consumes the rest of it, so every row after
the WSL probe (services, projects, dependency audits) silently vanished. The
collector's remote `probe`/`probe_json` now read their own stdin from `/dev/null`,
and `tests/fm-versions-snapshot.test.sh` gained a behavioural regression test
(`test_pc02_stdin_hungry_probe_keeps_the_batch`) that fails on the old code and
passes on the fix. `outputs/s7-pc02.txt` is the post-fix live run.
