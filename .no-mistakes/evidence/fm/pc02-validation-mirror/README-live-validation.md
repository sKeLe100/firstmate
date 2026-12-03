# Validation-mirror routing (`bin/fm-nm-host.sh`) — live validation, current head

Commit under test: `355aa7d8` (branch `fm/pc02-validation-mirror`).

## What was driven

`nm-host-live-driver.sh` builds a disposable two-host world per scenario and
drives the real router CLI (`bin/fm-nm-host.sh`) the way a worker does:

* a real bare origin plus a real project checkout, so the mirror clone, the
  per-branch `git worktree`, the commit push and the HEAD the validation sees
  are all real git operations;
* the real `bin/fm-pc02-personal-use.sh` switch owner (the switch is read
  through its `status`, and the flag file lives in the disposable HOME);
* the local ssh boundary is a shim that runs the "remote" command on this
  machine (the transport is the only emulated piece; everything the router
  sends it — clone, init, worktree add, the forwarded no-mistakes command —
  executes for real);
* a no-mistakes CLI double that records the `NM_HOME`, arguments, the
  `FM_PC02_OFFLOAD_DISABLE`/`FM_PC02_HOSTNAME` it received, and the stdin it was
  fed. That recorded invocation is the artifact the router produces;
* one check uses the **real** `no-mistakes` CLI on an empty disposable daemon
  home (no daemon is started; the operator's daemons and homes are untouched).

`live-driver-prefix-*.log` re-drives the two scenarios that this run's fixes
changed against the earlier revision of the router, to show the regression each
fix removes (see below).

## Scenarios and results (live-driver-current.log: 64 assertions, 0 failures)

| # | Scenario | Observable result |
|---|----------|-------------------|
| S1 | PC01 holds all 4 slots -> `exec -- axi run` | run reaches PC02's daemon home, PC02 mirror clone + branch worktree created at the pushed commit, record = pc02 |
| S2 | PC01 has a free slot; then both hosts full | run stays on PC01 with no PC02 mirror; all-full run is queued on PC01 (`all validation hosts are full; queueing on pc01`), `select` exits nonzero |
| S3 | captain's PC02 personal-use switch | `status` marks `pc02 ... unavailable=yes`; `select` finds nothing; a fresh run queues on PC01 and prepares no PC02 mirror; a recorded PC02 worktree is not rebuilt; `axi retry`/`rerun` that need PC02 are refused with exit 3 and never reach a daemon; an unreadable switch read fails closed; `--host pc02` still runs (documented manual placement) |
| S4 | record follows non-run commands, fresh run re-selects | `status` goes to the recorded PC02 without rebuilding the worktree; a forced non-run does not move the record; an active branch reattaches on PC02 with no duplicate PC01 run; after the PC02 run finishes and a PC01 slot frees, a fresh run re-selects PC01 and later commands follow it |
| S5 | piped `--instructions -` | piped text reaches PC02's no-mistakes after the router's own probes |
| S6 | file flags | `--instructions-file` becomes `--instructions -` on the remote command with the file content on stdin; two file flags and a caller-stdin + file-flag collision are refused with exit 3 before any daemon is contacted (both argument orders) |
| S7 | PC02 worker environment | a routed run's no-mistakes sees `FM_PC02_OFFLOAD_DISABLE`/`FM_PC02_HOSTNAME` unset |
| S8 | documented exits | `exec` returns the forwarded status 7 unchanged; all daemons failing -> `status` exits 1 with `health=down`; real CLI on a disposable daemon home reads as `active=? free=?` and is not selected |
| S9 | local rerun | `exec -- rerun` on a recorded local primary with an active run is forwarded to PC01 (exit 0), not refused and not rerouted |

## Regression reproduction (earlier revisions of the router)

* `live-driver-prefix-stdin.log` — revision `42175378`: the same piped
  `--instructions -` arrives at PC02 as `STDIN=` (empty); its own ssh probes
  consumed the caller's pipe. At the current head the content arrives.
* `live-driver-prefix-env.log` — revision `78330332`: the forwarded run sees
  `ENV[FM_PC02_OFFLOAD_DISABLE=1][FM_PC02_HOSTNAME=pc02-worker]` from the
  caller (the PC02 worker settings); at the current head both are unset.

## Suites

* `tests/fm-nm-host.test.sh`: passes.
* `tests/fm-pc02-test-offload.test.sh` with the ambient
  `FM_PC02_OFFLOAD_DISABLE=1 FM_PC02_HOSTNAME=pc02-worker` that used to leak into
  it: 62/62 okay (the suite header now clears that inherited setting), which is
  the failure the configured `--changed` run hit before this commit.

## Not covered here

The operational install (PC02 daemon, the real external-drive
`overflow_mirror_root`) is a gitignored config + machine setup step, recorded as
out of source scope by an earlier human decision.
