#!/usr/bin/env bash
# Live check of the recorded config/wedge-defer-validating decision: the flag
# stays default-off, and only a home that arms it defers a live validating run.
# Runs the real bin/fm-watch.sh through the shipped triage cases for both arms.
set -u
WT={run-worktree}
cd "$WT" || exit 1
# shellcheck source=/dev/null
. tests/fm-watch-triage-lib.sh
fm_test_run \
  test_terminal_stale_awaiting_merge_absorbed \
  test_terminal_stale_awaiting_merge_is_off_until_armed
