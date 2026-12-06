# Live validation: fm-pr-merge upstream merge guard (F1-F3)

`drive.sh` + `fixture-lib.sh` drive the real `bin/fm-pr-merge.sh` from the gate
worktree against disposable real git repositories (bare `origin.git` and
`upstream.git` remotes, a project checkout, a task meta file, a lab-style
`FM_HOME`). Only GitHub itself is emulated: a PATH-level `gh`/`gh-axi` shim
returns plausible `pr view`/branch-protection/rules JSON and records the
`pr merge` invocation. Nothing else about the product is stubbed.

Each `live/<case>.txt` records: the git oracle (real `merge-base --all` output,
real upstream tips), the product's exit code, whether the guard refused or
allowed, the exact `gh pr merge` line the product issued (or `none`), and the
product's own stderr (the harness supervision banner is filtered out).

`pre-change/` runs the same fixtures against the product as it stands at the
gate's base commit (`bin/fm-pr-merge.sh` from `b361f0b`, copied outside the
worktree), showing the squash was issued there for the F1 and F3 fixtures.

Exit code 1 in the "allowed" cases is the shim's post-merge `pr view` state
(`OPEN`), not the guard: the guard allowed the merge and the product invoked
`gh pr merge ... --squash`, which is the observable result under test.

`fm-pr-merge-suite.log` is the repo's own focused suite for this script
(`bash tests/fm-pr-merge.test.sh`, 165 ok, exit 0).

Reproduce: put the two scripts anywhere, then
`OUT=<evidence-dir> bash drive.sh s1_first_parent_sync s2_base_already_has
s3_stale_refs s3b_deleted_branch s4_refspec_scope s5_multi_merge_base
s6_unreadable_history s7_no_upstream_source s8_broken_upstream_remote`.
The pre-change contrast additionally needs the base product at
`/tmp/fm-live/old/bin/fm-pr-merge.sh`, built as
`mkdir -p /tmp/fm-live/old/bin && cp <worktree>/bin/*.sh /tmp/fm-live/old/bin/ &&
git -C <worktree> show b361f0b:bin/fm-pr-merge.sh > /tmp/fm-live/old/bin/fm-pr-merge.sh`,
then run the same drivers with `RUNNER=run_pr_merge_old`.
