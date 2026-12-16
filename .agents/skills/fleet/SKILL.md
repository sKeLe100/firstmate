---
name: fleet
description: >-
  Show every fleet resource and live worker when the captain invokes /fleet or asks what hosts, drives, quota lanes and accounts, workers, panes, secondmates, roles, testing environments, connected compute accounts, or tool, runtime, service, project, and dependency versions the fleet has, or whether the PC02 model is generating right now.
user-invocable: true
metadata:
  internal: true
---

# fleet

Answer "what does the fleet have and what is every worker doing" from one deterministic, read-only snapshot.
This is a resource and worker inventory, not a resume digest: use `bearings` for where the captain left off.

## What it does

1. **Gather with one deterministic command.**
   Run `bin/fm-resource-snapshot.sh` at invocation time and read its TOON output.
   It is the single bounded, read-only source for hosts, drives and per-disk SMART health, quota lanes, workers, Herdr panes and strays, secondmates, orchestrator/role assignment, testing environments, Android emulator availability, and connected compute accounts.
   Its header and `--help` output own the exact sections, fields, bounds, and fixture seams.
   Do not substitute a second fleet-state reader, a raw `/bearings` projection, or ad-hoc `gh`, `glab`, `ssh`, or `herdr` queries for what it already reports.
   Then run `bin/fm-versions-snapshot.sh --summary` (fast, cached) and hold its one line for step 2.
   It never probes anything: the daily background collector owns the snapshot, and a stale or absent one is reported as its own age, never refreshed from this skill.

2. **Render the sections the captain asked for.**
   Lead with the host and drive state, then the versions summary line, then quota lanes with every window in the order given, then the worker table with machine, lane, task, model, stage, age, context band, and PR, then panes and strays, then secondmates and roles, then testing environments and Android emulator availability, then compute accounts.
   When the versions summary says nothing is collected yet, say so and point at `bin/fm-versions-collect.sh arm` as the one-time setup; never run the collector synchronously inside /fleet.
   For the `google-api` quota row, also report its budget, remaining, spend, and call-count figures alongside its pace, and relay any `google-api` entry in `unavailable[]`.
   For drive health, report each disk's `smart` verdict with its `reason`: `stale`, `failed`, `unavailable`, `missing-tool`, and `not-set-up` are read states, never a healthy verdict or a zero count.
   For Android, name each host's AVDs, serials, adb device state, and boot completion: a `stopped` AVD exists but is not running, `none` means the probes read cleanly and found no emulator, and a missing adb or emulator, or a recorded Android root or AVD home that is missing or unreadable, is stated with its reason rather than reported as zero devices.
   Name the orchestrator, the supervision host and engine, and each secondmate explicitly so "who is orchestrating" is answered without inference.
   A `stale` or `failed` figure says so with its reason and read time; never restate it as zero or as current.
   Convert `read_utc` times to US Eastern when speaking to the captain.

3. **Stay observational.**
   Never spawn, steer, merge, tear down, reorder, edit backlog, or change a project, host, account, or test slot from this skill.
   Recommend the next action only when the snapshot itself exposes a decision the captain needs, and leave acting on it to the normal lifecycle.

## PC02 model status

When the captain asks whether the PC02 model (Qwen) is working, what it is generating, or whether the task holding its lane is finished, run `bin/fm-pc02-model-status.sh` and relay its one line in plain words; its header and `--help` own the verdicts and how each is measured.
A loaded model or an occupied lane alone is not evidence of generation, and an `unread`, `unknown`, or `unreachable` reading is reported as such, never as idle or 0%.

## /fleet versions

When the captain invokes `/fleet versions` (or asks for the version detail tables), run `bin/fm-versions-snapshot.sh` and render its report instead of the resource sections.
For one table only, `--section tools|runtimes|services|projects|dependencies|unavailable` renders just that section; `--json` prints the raw snapshot for a machine consumer.

Read the columns as follows:

- Every row carries its own `read_utc`; the report header states the snapshot time and whether it is fresh or stale against the daily interval.
- `behind` is `current`, `patch`, `minor`, `major`, `ahead`, or `unknown`, measured from `installed` to `latest`.
  A non-empty `reason` (for example `no update source configured`, `not installed (not on PATH)`, or a failed lookup) means the version or comparison was not readable, not that it is current.
- `security` is `unknown` on every tools, runtimes, and services row: the collector measures no advisories for them, and the summary line says `security unmeasured` instead of reporting a zero.
  Dependency findings carry their audit severity instead, such as `high`, `critical`, or `vulnerable`; a Node project's `security` of 0 means no high or critical advisory, while `pip-audit` counts every vulnerable package.
- Projects show the current release/tag, merged-but-unreleased commit count, the last worked date and the author of that change (the commit author, or the merged PR's author when the PR is later), and the last merged PR URL.
  An empty release with reason `no release tag` is a project that does not tag releases, not a failed read.
- Dependencies give one outdated/total count per project and ecosystem plus named rows only for security issues and major-version gaps; only Node and Python projects are audited, and a project without one of those manifests has no dependency row.
- PC02 rows arrive from the same collector's remote read; a `PC02` entry in `unavailable` names why, and its absence is never a zero.
- Convert read times to US Eastern when speaking to the captain, and never present a stale table as current.
