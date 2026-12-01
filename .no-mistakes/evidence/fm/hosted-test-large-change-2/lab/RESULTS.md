# Large-change Test offload: live lab evidence

Driven against the real `bin/fm-test-compute.sh` from the worktree at commit
`0906f710503e948758f3378c5c66274a12d7cd8b`, in a throwaway lab:

* a real git repo whose `origin` is `https://github.com/example/firstmate`, with a
  real `origin/main` base and a real 120 KB incompressible commit (over the
  60,000-byte dispatch cap);
* a real PC02 home directory (`$PC02HOME`), where an ssh emulator executes each
  remote command locally with that HOME, so `mkdir -p`, `cat > file` and `rm -f`
  are real filesystem operations performed by the real router;
* a GitHub Actions API emulator that reads the real dispatch inputs and then runs
  the PC02 runner side: a fresh clone of the public origin (which does NOT contain
  the dispatched commit), the production `restore`, then the production `worker`
  for each partition, with its receipts downloaded back to the router;
* a `pushInsteadOf` rewrite, so any push to the "public" origin would land in a
  local bare repo and be visible.

Only the GitHub Actions API, the PC02 runner daemon and `glab` are emulated: a
real dispatch would create runs on the operator's public repository and touch the
real PC02 host, which the run boundary forbids. Every git operation, file
transfer, cleanup, restore and worker run below is the production code path.

## Scenario results

```
PASS  restore oracle: worker clone starts without the dispatched commit
PASS  S1 worker restores from the PC02 transfer copy (exit) (=0)
PASS  S1 restored head (=d25566d81985b6e5a5a7db71b520d6ce08665c27)
PASS  S1 restored file size (=120000)
PASS  S2 worker clone exists
PASS  S2 traversal path refused (exit 1)
PASS  S2 head unchanged after refusal (=065327f672d2aff7ac3a1b730e70b7cf1219da68)
PASS  S2 refusal names the reason
PASS  S2 absolute path outside the transfer dir refused (exit 1)
PASS  S2 head unchanged after second refusal (=065327f672d2aff7ac3a1b730e70b7cf1219da68)
PASS  S3 over-cap --changed run exit (=0)
PASS  S3 run reports success
PASS  S3 run names the transfer route
PASS  S3 dispatch head is the oversized commit
PASS  S3 dispatch carries no inline bundle
PASS  S3 transfer path is a uuid bundle under PC02 home :: "/var/tmp/nm-daemon-tmp/fm-lab.10MDgx/pc02home/.fm-test-compute-transfer/b66ed4d695344893ac6deeabeaad24f1.bundle"
PASS  S3 partition plan survived the transfer
PASS  S3 dispatch runner input is fm-pc02
PASS  S3 dispatch payload stays under the input cap
PASS  S3 runner clone lacked the commit (independent oracle)
PASS  S3 runner restored the dispatched commit (=head=d25566d81985b6e5a5a7db71b520d6ce08665c27)
PASS  S3 PC02 copy existed when the runner restored
PASS  S3 restored working tree carries the big blob
PASS  S3 PC02 copy removed after the run (=)
PASS  S3 GitLab was never contacted
PASS  S3 sha in the printed evidence
PASS  S4 public origin refs unchanged (=065327f672d2aff7ac3a1b730e70b7cf1219da68 commit	refs/heads/main)
PASS  S4 public origin never received the unreviewed commit object
PASS  S4 fixture repo gained no local ref for the snapshot (=d25566d81985b6e5a5a7db71b520d6ce08665c27 commit	refs/heads/master
065327f672d2aff7ac3a1b730e70b7cf1219da68 commit	refs/remotes/origin/main)
PASS  S5 failed transfer falls back locally (exit) (=0)
PASS  S5 fallback names the failed PC02 copy
PASS  S5 no hosted dispatch was made
PASS  S5 GitLab was never contacted
PASS  S5 local fallback hands the whole selection to the offload unchanged (=offload <--changed> <--exclude-family> <real-herdr-gated> <--exclude-quarantined>)
PASS  S5 no partial PC02 copy left behind (=)
PASS  S6 no idle runner falls back locally (exit) (=0)
PASS  S6 fallback names the missing idle runner
PASS  S6 no copy was ever attempted (=0)
PASS  S6 no hosted dispatch was made
PASS  S6 local fallback hands the whole selection to the offload unchanged (=offload <--changed> <--exclude-family> <real-herdr-gated> <--exclude-quarantined>)
PASS  S7 successful run still exits 0 when the copy cannot be removed (=0)
PASS  S7 run still reports success
PASS  S7 stderr names the host and the copy
PASS  S7 the reported leftover copy really is still there (0dbd7cc7e9f446dd80406e8fc50f3f46.bundle)
PASS  S8 unavailable PC02 dispatch falls back locally (exit) (=0)
PASS  S8 fallback names why the transferred run cannot continue
PASS  S8 never tries GitLab
PASS  S8 GitLab was never contacted
PASS  S8 PC02 copy removed after the fallback (=)
PASS  S8 local fallback hands the whole selection to the offload unchanged (=offload <--changed> <--exclude-family> <real-herdr-gated> <--exclude-quarantined>)
PASS  S9 under-cap run exit (=0)
PASS  S9 under-cap run reports success
PASS  S9 under-cap dispatch keeps its inline bundle
PASS  S9 under-cap dispatch has no transfer field
PASS  S9 under-cap dispatch is hosted (no runner input)
PASS  S9 under-cap dispatch carries the right head
PASS  S9 under-cap run never ssh-ed to PC02 (=0)
PASS  S10 a failing transferred partition is not a no-verdict code (=1)
PASS  S10 the failing partition is named
PASS  S10 a failing transferred run does not rerun locally
PASS  S10 PC02 copy removed after a failing run (=)
PASS  S10 exactly one PC02 copy was made and cleaned up (=1)

lab summary: all-scenarios-passed
```

## Key excerpts

S3 dispatch input (the dispatched payload is now 400 bytes; the 120 KB bundle
travels only over the PC02 copy):

```
runner      = fm-pc02
sha         = d25566d81985b6e5a5a7db71b520d6ce08665c27
transfer    = /var/tmp/nm-daemon-tmp/fm-lab.10MDgx/pc02home/.fm-test-compute-transfer/b66ed4d695344893ac6deeabeaad24f1.bundle
bundle      = ''
partitions  = {'portable-parallel-1': ['tests/sample.test.sh'], 'portable-parallel-9': ['tests/derived.test.sh']}
payload len = 400 bytes

```

S3 router transcript:

```
fm-test-compute: oversized snapshot transferred to pc02; routing to self-hosted label fm-pc02
fm-test-compute: https://github.com/example/firstmate/actions/runs/600 (queued)
receipts: verified
head: d25566d81985b6e5a5a7db71b520d6ce08665c27
ran: <tests/sample.test.sh> <--jobs> <1> <--per-script-timeout-secs> <1500> <--json> </var/tmp/nm-daemon-tmp/fm-lab.10MDgx/runner/.out/portable-parallel-1/timing.json>
ran: <tests/derived.test.sh> <--jobs> <1> <--per-script-timeout-secs> <1500> <--json> </var/tmp/nm-daemon-tmp/fm-lab.10MDgx/runner/.out/portable-parallel-9/timing.json>
result: success
head: d25566d81985b6e5a5a7db71b520d6ce08665c27
```

S3 ssh side (real transfer, then real cleanup):

```
kind=switch host=pc02 cmd=bash -lc \[\ -f\ \"\$HOME/.fm-pc02-personal-use\"\ \]\ \&\&\ echo\ on\ \|\|\ echo\ off
kind=home host=pc02 cmd=printf %s "$HOME"
kind=mkdir host=pc02 cmd=mkdir -p /var/tmp/nm-daemon-tmp/fm-lab.10MDgx/pc02home/.fm-test-compute-transfer && chmod 700 /var/tmp/nm-daemon-tmp/fm-lab.10MDgx/pc02home/.fm-test-compute-transfer
kind=cat host=pc02 cmd=cat > /var/tmp/nm-daemon-tmp/fm-lab.10MDgx/pc02home/.fm-test-compute-transfer/b66ed4d695344893ac6deeabeaad24f1.bundle && test -s /var/tmp/nm-daemon-tmp/fm-lab.10MDgx/pc02home/.fm-test-compute-transfer/b66ed4d695344893ac6deeabeaad24f1.bundle
kind=rm host=pc02 cmd=rm -f /var/tmp/nm-daemon-tmp/fm-lab.10MDgx/pc02home/.fm-test-compute-transfer/b66ed4d695344893ac6deeabeaad24f1.bundle
```

S3 PC02 runner: the clone lacked the commit, the copy existed, restore fetched it:

```
runner=clone-of-origin
dispatch-runner-input=fm-pc02
oracle=clone-lacks-commit
transfer-dir-at-dispatch:
  total 120
  -rw-r--r-- 1 sean_ sean_ 120785 Dec  1 06:58 b66ed4d695344893ac6deeabeaad24f1.bundle

/var/tmp/nm-daemon-tmp/fm-lab.10MDgx/pc02home/.fm-test-compute-transfer/b66ed4d695344893ac6deeabeaad24f1.bundle is okay
The bundle contains this ref:
d25566d81985b6e5a5a7db71b520d6ce08665c27 HEAD
The bundle requires this ref:
065327f672d2aff7ac3a1b730e70b7cf1219da68 
The bundle uses this hash algorithm: sha1
From /var/tmp/nm-daemon-tmp/fm-lab.10MDgx/pc02home/.fm-test-compute-transfer/b66ed4d695344893ac6deeabeaad24f1.bundle
 * branch            HEAD       -> FETCH_HEAD
HEAD is now at d25566d big
restore-rc=0 head=d25566d81985b6e5a5a7db71b520d6ce08665c27

head=d25566d81985b6e5a5a7db71b520d6ce08665c27
head-file:
sample-v1
transfer-dir-at-restore:
  total 120
  -rw-r--r-- 1 sean_ sean_ 120785 Dec  1 06:58 b66ed4d695344893ac6deeabeaad24f1.bundle
```

S5 failed-copy fallback keeps the whole selection for the existing offload:

```
fm-test-compute: snapshot exceeds dispatch input limit and the PC02 transfer failed; falling back to local admission
local: <--changed> <--exclude-family> <real-herdr-gated> <--exclude-quarantined>
offload <--changed> <--exclude-family> <real-herdr-gated> <--exclude-quarantined>
```

S6 no idle runner means no copy attempt at all:

```
fm-test-compute: snapshot exceeds dispatch input limit and no idle PC02 runner is available; falling back to local admission
local: <--changed> <--exclude-family> <real-herdr-gated> <--exclude-quarantined>
offload <--changed> <--exclude-family> <real-herdr-gated> <--exclude-quarantined>
```

S7 an unremovable copy is named and the run still succeeds:

```
fm-test-compute: could not remove the snapshot copy pc02:/var/tmp/nm-daemon-tmp/fm-lab.10MDgx/pc02home/.fm-test-compute-transfer/0dbd7cc7e9f446dd80406e8fc50f3f46.bundle
```

S8 a transferred snapshot falls back locally instead of trying GitLab:

```
fm-test-compute: oversized snapshot transferred to pc02; routing to self-hosted label fm-pc02
fm-test-compute: transferred snapshot needs the PC02 runner; falling back to local admission
local: <--changed> <--exclude-family> <real-herdr-gated> <--exclude-quarantined>
```

S9 an under-cap snapshot keeps the inline-bundle hosted dispatch:

```
PASS  S9 under-cap dispatch keeps its inline bundle
PASS  S9 under-cap dispatch has no transfer field
PASS  S9 under-cap dispatch is hosted (no runner input)
PASS  S9 under-cap dispatch carries the right head
```

S10 a failing transferred partition exits 1 and still cleans up:

```
fm-test-compute: oversized snapshot transferred to pc02; routing to self-hosted label fm-pc02
fm-test-compute: https://github.com/example/firstmate/actions/runs/600 (queued)
Hosted partition failed: portable-parallel-1
ran: <tests/sample.test.sh> <--jobs> <1> <--per-script-timeout-secs> <1500> <--json> </var/tmp/nm-daemon-tmp/fm-lab.10MDgx/runner/.out/portable-parallel-1/timing.json>
```

The project's own targeted suite for this script passes on the same tree
(`logs/targeted-test-suite.log` ends with `# all test-compute tests passed`).
