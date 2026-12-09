#!/usr/bin/env bash
# fm-test-run.sh - single owner of Firstmate's behavior-test runner, lane
# composition for portable CI shards, local --jobs for proven-concurrent work,
# timing markers, and the complete-regression coverage guard.
#
# Selection modes (exactly one of: --all, --family, --changed, --lane,
# --proven-isolated, or script paths):
#   fm-test-run.sh --all
#   fm-test-run.sh --family <name>
#   fm-test-run.sh --changed [--base <git-ref>]
#   fm-test-run.sh --lane portable-parallel-1|portable-parallel-2|portable-serial
#   fm-test-run.sh --lane portable-serial-<k>of<n>   (one CI serial shard)
#   fm-test-run.sh --proven-isolated
#   fm-test-run.sh tests/<name>.test.sh [more scripts...]
#
# Heavy execution selections share host admission with full lint.
# bin/fm-heavy-admission-lib.sh owns the slot, resource floors, and wait knobs.
# Explicit script paths (one or more named scripts, used for quick targeted
# checks) and inspection modes are exempt; full selections take the shared slot.
#
# Inspection (no execution):
#   fm-test-run.sh --list --all
#   fm-test-run.sh --list --family <name>
#   fm-test-run.sh --list --lane portable-parallel-1
#   fm-test-run.sh --list-scheduled --family <name>
#   fm-test-run.sh --list-scheduled --lane portable-parallel-1
#   fm-test-run.sh --list-families
#   fm-test-run.sh --list-concurrent-safe-families
#   fm-test-run.sh --concurrent-safe-family-jobs-max <name>
#   fm-test-run.sh --list-lanes
#   fm-test-run.sh --check-coverage
#
# Aggregation (no suite execution):
#   fm-test-run.sh --aggregate-json <out.json> <lane.json> [more lane.json...]
#
# Hint staleness (no suite execution):
#   fm-test-run.sh --check-hint-drift [--hint-drift-history <path>] \
#                   <lane.json> [more lane.json...]
#                   Flags when a green run's own measured duration for a
#                   hinted portable-serial script exceeds that hint by more
#                   than PORTABLE_SERIAL_HINT_DRIFT_MULTIPLIER (1.5x) and by
#                   at least PORTABLE_SERIAL_HINT_DRIFT_FLOOR_MS (250ms),
#                   taking the slowest measured duration per script across
#                   every input given. A script that drifts on only this run is
#                   logged as a warning, not a failure - noise on one run is
#                   expected. --hint-drift-history persists this run's drift
#                   set to <path> and compares it against what was persisted
#                   there last time; the check refuses only when the SAME
#                   script drifts on two consecutive runs, so a genuine
#                   regression still gets caught without one noisy run
#                   failing the check. Without --hint-drift-history nothing
#                   can ever be confirmed, so the check only ever warns.
#                   --check-coverage only proves the shard partition is
#                   complete; it does not prove the balance hints are still
#                   honest (docs/fm-test-portable-shards.md "Coverage guard").
#
# Options:
#   --json <path>   write a deterministic timing artifact after the run. Each
#                   script record carries its family, expected gate-skip class,
#                   exit, duration, whether it gate-skipped, and the reason it
#                   gave (empty when it ran), so a lane can say which harness or
#                   tool this host could not exercise.
#   --list          print selected script paths (one per line) and exit 0
#   --list-scheduled
#                   print selected paths longest-hint-first and exit 0.
#                   Only --lane portable-parallel-1 or portable-parallel-2 uses
#                   parallel hints, falling back to serial weights if missing.
#                   Every other selection uses serial weights alone.
#                   Equal weights are ordered by path under LC_ALL=C.
#   --base <ref>    with --changed, compare against this ref (default: origin/main)
#   --exclude-family <name>
#                   drop scripts whose primary family matches <name> after selection
#                   (repeatable; portable CI lanes exclude real-herdr-gated so the
#                   dedicated required Herdr lane owns that coverage)
#   --exclude-quarantined
#                   drop listed scripts from the selection and report each
#                   FM_TEST_QUARANTINED plus FM_TEST_QUARANTINE_SUMMARY.
#   --diagnose-quarantined
#                   run only quarantined scripts intersecting the selection,
#                   serially, once, with a required positive per-script bound.
#                   Report FM_TEST_QUARANTINE_DIAGNOSTIC status=matched,
#                   changed, newly-passing, or skipped; failing test exits remain
#                   visible in FM_TEST_END/JSON but do not fail this diagnostic
#                   invocation. Never combine with --exclude-quarantined.
#                   Signature comparison uses a literal substring of output and
#                   flags extra "not ok" assertions when the signature names
#                   an assertion. A match is
#                   evidence of the recorded symptom, not proof of root cause.
#   --quarantine-file <path>
#                   override tests/fm-test-quarantine.tsv (also available via
#                   FM_TEST_QUARANTINE_FILE). Explicit unreadable files fail;
#                   an absent default logs and quarantines nothing.
#                   TSV columns: script, literal signature, reason, owner,
#                   base context, head context, host context, reproduced date
#                   (YYYY-MM-DD, the last successful reproduction of failure).
#                   Context records immutable SHA plus observed outcome, and
#                   host plus relevant tools/conditions. Legacy four-column
#                   rows remain valid; extended rows require all eight fields.
#                   Historical gaps use "unrecorded" and emit
#                   FM_TEST_QUARANTINE_EVIDENCE_INCOMPLETE; never infer a date
#                   from a commit date. Duplicate paths/malformed rows fail.
#                   docs/configuration.md "Upstream autosync" owns policy.
#   --fail-on-gate-skip <token>
#                   after each script, fail the run if any output line contains
#                   "skip: <token>" (e.g. --fail-on-gate-skip 'herdr not found').
#                   The required Herdr CI lane uses this so a missing pin cannot
#                   silently pass as a gate skip.
#   --jobs N        run the selected scripts with up to N concurrent workers.
#                   Plain --changed and a plain list of script paths use
#                   min(FM_TEST_RUN_AUTO_JOBS_MAX, cpus) workers (default cap 4)
#                   when multiple selected scripts are admissible, then throttled
#                   down for host contention: 2
#                   workers when the 5-minute load average exceeds cpus, 1
#                   when it exceeds 2x cpus (FM_TEST_HOST_LOAD reports the
#                   inputs and the result). Curated selections stay serial
#                   unless asked for concurrency as described below; an
#                   explicit --jobs N is never throttled.
#                   N>1 is allowed only when every selected script is proven
#                   safe to run concurrently: individually in the proven-isolated
#                   set (bin/fm-test-isolation-proof.sh --list), or in a family
#                   carrying a recorded concurrent proof
#                   (list_concurrent_safe_families below). Overall cap is 8;
#                   family proofs may impose a lower cap. Individually proven
#                   scripts share one phase; scripts admitted only by a family
#                   proof run in a separate phase for each family. Concurrent
#                   phases use serial weights, longest-hint-first. Unproven stateful
#                   scripts run serially after all concurrent phases. Default is
#                   1 (serial) except for plain --changed and a plain list of
#                   script paths, which use the bounded automatic scheduler.
#                   FM_TEST_RUN_AUTO_JOBS_MAX (1..8) overrides its ceiling and
#                   opts --all/--family into that same scheduler; serial lanes
#                   and explicit --jobs retain their contracts. Proven-isolated
#                   phases may use eight; family phases keep their proven caps.
#   --fail-fast     opt-in; stop the run at the first failing script instead of
#                   continuing through every remaining selected script. Off by
#                   default so CI keeps seeing the complete result set.
#                   FM_TEST_FAIL_FAST is the equivalent env var; it accepts
#                   1/true/yes/on and 0/false/no/off, and any other value is a
#                   hard error rather than a silent no-op. Under
#                   --jobs>1, in-flight workers still finish but no new worker
#                   is scheduled once a failure is seen.
#   --per-script-timeout-secs N
#                   terminate a script that runs longer than N seconds and
#                   record it as exit 124 (0 disables, the default). The
#                   --changed applies 1500s automatically, above the current
#                   slowest CI hint with margin, except
#                   tests/fm-captain-hold-lifecycle.test.sh, which keeps its
#                   own 2606s base and tests/fm-watch-triage-waits.test.sh its
#                   own 2394s base; exceeding a bound becomes a bounded
#                   failure, not proof of a hang. --max-wall-ms is checked
#                   after the run and so cannot catch a hang on its own.
#                   External interruption cleanup is outside this runner's
#                   guarantee; configured per-script bounds remain authoritative.
#   --max-wall-ms N fail the run when its measured invocation wall clock exceeds
#                   N milliseconds, including an empty selection. It is
#                   evaluated after selection and suite execution and cannot
#                   interrupt a running script; per-script hangs are
#                   bounded by --per-script-timeout-secs. Pathological output
#                   sinks that block finalization are explicitly out of scope.
#   --pc02-if-idle  try hosted compute first, then the existing PC02/PC01
#                   admission and fallback path. bin/fm-test-compute.sh owns
#                   hosted routing; bin/fm-pc02-test-offload.sh owns local
#                   admission. Inspection flags never contact hosted services.
#   -h, --help      print this header
#
# Per-script machine-parseable markers (stdout):
#   FM_TEST_BEGIN <iso8601> <script> family=<family> expected_gate_skip=<class>
#   FM_TEST_END <iso8601> <script> exit=<code> duration_ms=<n> gate_skip=<true|false>
#
# Once per automatic --changed/scripts run, before scheduling (stdout):
#   FM_TEST_HOST_LOAD load5=<n> cpus=<n> jobs=<n> per_script_timeout_secs=<n> watch_triage_timeout_secs=<n> watch_triage_waits_timeout_secs=<n> captain_hold_timeout_secs=<n>
#     Lets a later reader tell a load kill from a genuine hang.
#   FM_TEST_ENV_RECORD v=1 ... FM_TEST_ENV_RECORD_END
#     One bounded snapshot from the actual test shell before execution;
#     bin/fm-test-env-record.sh owns its fields and token-free probes.
#
# After all scripts (stdout):
#   FM_TEST_SUMMARY total=<n> failed=<n> skipped_gate=<n> duration_ms=<n>
#   FM_TEST_SUMMARY_FAMILY family=<name> count=<n> duration_ms=<n> failed=<n>
#   FM_TEST_SLOWEST rank=<k> script=<path> duration_ms=<n>
#   FM_TEST_BUDGET max_wall_ms=<n> duration_ms=<n>   (only with --max-wall-ms)
#
# Placement refusal:
#   A task worker is assigned an isolated worktree, and that placement is
#   checked only when its task starts. When FM_TASK_ID marks such a worker and
#   this runner resolves to the repository's PRIMARY checkout, every executing
#   mode refuses before selecting a suite: the suite creates and switches
#   branches, and the primary is the checkout every linked worktree resolves
#   against. Inspection modes execute nothing and stay available, and a run with
#   no FM_TASK_ID set is unchanged.
#
# Exit status is non-zero if any selected script exits non-zero, a configured
# --fail-on-gate-skip token appears, the measured duration exceeds
# --max-wall-ms, timing-artifact finalization fails, or a concurrent worker
# violates its isolation check. Other gate skips (first meaningful line
# matching ^skip:) remain successful and are counted as skipped_gate; each one
# is logged with its reason and recorded in the timing artifact.
#
# expected_gate_skip classes name why a family is allowed to skip: herdr (the
# pinned real-Herdr lane), optional-binary (a backend whose binary is optional),
# live-capability (a live-harness guard governed by fm_live_gate, which records
# unavailable tools and explicit policy skips; see tests/lib.sh), or none.
#
# Every selected script runs isolated from the host's global and system Git
# configuration, including one that sources no test helper of its own;
# tests/git-config-helpers.sh owns that contract and its limits.
#
# Family labels, the changed-file map, and production portable-shard composition
# live in this script only (one owner). The proven-isolated candidate set remains
# owned by bin/fm-test-isolation-proof.sh; portable parallel shards are a
# duration-balanced partition of that exact set, packed from the measured hints
# in portable_parallel_weight_hints (see docs/fm-test-portable-shards.md).
# --check-coverage reports parallel_max_ms (the larger lane hint sum),
# parallel_imbalance_ms (the absolute difference between the sums), and
# parallel_unhinted (the number of members missing a parallel hint).
# These sums exclude unhinted members and are estimates, not measured job wall
# times. Missing parallel hints are reported without failing this guard.
#
# portable-serial stays strictly serial. Its CI shards (portable-serial-<k>of<n>)
# split it across separate runners, so two of its stateful scripts still never
# share a machine. This script owns <n>: a lane whose <n> disagrees with the
# configured shard count is refused, so a CI matrix cannot silently drop a shard.
# --check-coverage also reports serial_max_ms (largest packed hint sum, including
# default weights), serial_budget_ms (PORTABLE_SERIAL_MAX_WEIGHT_MS, the packing
# target it refuses a split above), portable_serial_timeout_secs (the
# per-script hang tripwire a portable-serial lane derives in the current
# environment, clamped under CI by PORTABLE_SERIAL_JOB_TIMEOUT_SECS and
# PORTABLE_SERIAL_JOB_RESERVE_SECS), and portable_serial_reserve_secs (the CI
# job setup/teardown reserve). None of these figures is an execution
# timeout or proof of observed headroom: refresh growing files from CI
# measurements.
# --changed combines curated broad mappings for shared infrastructure with
# per-script reference closure for leaf sources and test helpers. Production
# comments do not create consumer edges. Unmapped live sources fail closed.
# Add explicit per-script mappings for dynamic readers invisible to references;
# keep execution families and CI partition/concurrency admission independent of
# changed-path selection. docs/fm-test-portable-shards.md owns contributor rules.
# tests/lib.sh, tests/fixtures.sh, tests/*-helpers.sh and tests/*-fixture.sh are
# shared files that map to the suites naming them; a fixture under
# tests/fixtures/<dir>/ or a recorded capture under tests/captures/<dir>/ is
# mapped by that directory instead.
set -eu

now_ms() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import time; print(int(time.time() * 1000))'
  else
    echo $(($(date +%s) * 1000))
  fi
}

RUN_STARTED_ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
RUN_STARTED_MS=$(now_ms)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1

# --pc02-if-idle routes this run through bin/fm-test-compute.sh instead
# of running here; strip it out before the option parser below (which has no
# case arm for it) ever sees it.
PC02_IF_IDLE=0
FM_TEST_RUN_FILTERED_ARGS=()
for fm_test_run_arg in "$@"; do
  if [ "$fm_test_run_arg" = "--pc02-if-idle" ]; then
    PC02_IF_IDLE=1
  else
    FM_TEST_RUN_FILTERED_ARGS+=("$fm_test_run_arg")
  fi
done
unset fm_test_run_arg
if [ "$PC02_IF_IDLE" -eq 1 ]; then
  exec "$ROOT/bin/fm-test-compute.sh" test "${FM_TEST_RUN_FILTERED_ARGS[@]}"
fi
set -- "${FM_TEST_RUN_FILTERED_ARGS[@]}"

MODE=
LIST_ONLY=0
LIST_SCHEDULED=0
LIST_FAMILIES=0
LIST_CONCURRENT_SAFE_FAMILIES=0
LIST_LANES=0
CHECK_COVERAGE=0
AGGREGATE_OUT=
HINT_DRIFT_HISTORY=
FAMILY=
LANE=
BASE_REF=origin/main
JSON_PATH=
SCRIPTS=()
EXCLUDE_FAMILIES=()
EXCLUDE_QUARANTINED=0
DIAGNOSE_QUARANTINED=0
QUARANTINE_ENTRIES=()
QUARANTINE_FILE=
QUARANTINED_COUNT=0
FAIL_ON_GATE_SKIP=
JOBS=1
FAIL_FAST=
JOBS_EXPLICIT=0
JOBS_MAX=8
# Automatic scheduling stays at four locally; offload supplies its per-slot
# cap (up to eight).
AUTO_JOBS_MAX="${FM_TEST_RUN_AUTO_JOBS_MAX:-4}"
MAX_WALL_MS=
PER_SCRIPT_TIMEOUT_SECS=0
# Bound applied automatically on the automatic --changed path, derived from
# measured healthy runtimes with margin rather than picked: most scripts stay
# well under 1500s, which keeps them under the 30-minute normal CI tier so a
# wedged script fails here, with its output, before the job cap cancels the
# lane. It is a guard, not a speed control: a HUNG script becomes a bounded
# failure instead of an unbounded suite, which is the shape that silently
# outruns a caller's invocation budget.
CHANGED_DEFAULT_TIMEOUT_SECS=1500
# Base for tests/fm-watch-triage.test.sh on the same automatic --changed path,
# scaled the same way: it measured 924s on PC01 under full-suite load against
# the 1500s base.
CHANGED_WATCH_TRIAGE_TIMEOUT_SECS=1500
WATCH_TRIAGE_PER_SCRIPT_TIMEOUT_SECS=
# Base for tests/fm-watch-triage-waits.test.sh on the same automatic --changed
# path. It is the largest split member and the slowest script in the suite:
# its hint is 1196801 ms, while a healthy hosted partition measured 1163201 ms
# for it and the next loaded partition was killed at the 1500s default
# (test.log, 2026-12-08). The base is the portable-serial derivation for that
# script - 2x its hint, 2393602 ms rounded up - so the bound stays a hang guard
# rather than a speed control.
CHANGED_WATCH_TRIAGE_WAITS_TIMEOUT_SECS=2394
WATCH_TRIAGE_WAITS_PER_SCRIPT_TIMEOUT_SECS=
# A wider base for tests/fm-captain-hold-lifecycle.test.sh only. The folded
# suite's hint-table entry is 856856 ms (the three split-suite hints summed).
# 1500s was too thin for it: the file before the split measured 296s standalone
# but hit the then-900s --changed base under full-suite load on a busy local
# host, a recorded blow-up of 900/296 (~3.04x) over its own hint. Applying that
# same recorded factor to the folded suite's 856856 ms hint gives ~2605s,
# rounded up to 2606s, so a loaded local --changed run gets the margin the
# pre-split file needed rather than a picked number. load_scaled_timeout_secs
# never engages on that host, so this base carries the margin; a CI lane keeps
# its own hint-derived, job-cap-clamped bound because it runs --lane, not
# --changed. Other tests/fm-captain-hold-*.test.sh scripts are not covered by
# that derivation and keep the 1500s default.
CHANGED_CAPTAIN_HOLD_TIMEOUT_SECS=2606
CAPTAIN_HOLD_PER_SCRIPT_TIMEOUT_SECS=

# Bound and cadence for the token-free retry's wait for load5 to drop back
# under cpus before re-running exactly the load-plausible failures once,
# serially. FM_TEST_RUN_LOAD_RETRY_WAIT_MAX_SECS/_POLL_SECS override for tests
# so the contract does not depend on a real 10-minute wait.
HOST_LOAD_RETRY_WAIT_MAX_SECS=${FM_TEST_RUN_LOAD_RETRY_WAIT_MAX_SECS:-600}
HOST_LOAD_RETRY_POLL_SECS=${FM_TEST_RUN_LOAD_RETRY_POLL_SECS:-10}

# How many separate-runner shards the portable serial remainder splits into.
# One owner: CI lane names carry this count and are refused when they disagree.
PORTABLE_SERIAL_SHARDS=19

# Conservative balance hint for a portable-serial script with no measurement.
# Rounded above the current CI mean, including the capability-skipped scripts.
PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=45000

# Packing target, not an execution timeout: leave at least ten minutes of the
# normal CI tier for setup and runtime variance. --check-coverage refuses a
# modeled serial shard above this target; refresh hints or rebalance instead.
PORTABLE_SERIAL_MAX_WEIGHT_MS=1200000

# Multiplier applied to the slowest measured portable-serial hint to derive
# the default per-script hang tripwire for a portable-serial lane (see
# portable_serial_default_timeout_secs). 2x keeps comfortable margin above a
# healthy slow script, and the derived bound is clamped below the lane's job
# cap so a wedged script still fails with its captured output before the cap
# cancels the job (PORTABLE_SERIAL_JOB_TIMEOUT_SECS).
PORTABLE_SERIAL_TIMEOUT_MULTIPLIER=2

# The tests-portable-serial job's own timeout-minutes in ci.yml, and the slice
# of it taken by checkout, tool setup, and the timing upload. A derived
# per-script tripwire at or above the remaining budget could never fire, so a
# single huge consolidated suite must clamp the bound instead of losing it.
PORTABLE_SERIAL_JOB_TIMEOUT_SECS=2400
PORTABLE_SERIAL_JOB_RESERVE_SECS=420

# How far a green run's measured duration may exceed its recorded hint before
# --check-hint-drift counts it as drift for that run. A hint is a balance
# number, not an alarm, so some slack is expected; past this the hint is stale
# enough that a shard can be meaningfully unbalanced without any failure ever
# saying so (docs/fm-test-portable-shards.md "Coverage guard"). Widened to 2x
# once, then reverted to the original 1.5x: same-day shared-runner noise could
# swing a single run past a tight margin, but --check-hint-drift now only
# refuses when the SAME script drifts past the multiplier on two consecutive
# runs (see HINT_DRIFT_HISTORY below), so a lone noisy run no longer fails the
# check and the tighter 1.5x margin is safe again.
PORTABLE_SERIAL_HINT_DRIFT_MULTIPLIER=1.5

# Absolute floor, in milliseconds, a measured duration must exceed its hint by
# before --check-hint-drift counts it as drift, even past the ratio above. A
# ~50ms script crossing the 1.5x ratio on a ~30ms swing (51->88ms, 54->82ms) is
# scheduler noise, not a script that grew; 250ms absorbs that noise while a
# script genuinely drifting in the 1-2s range (e.g. 1106->2985ms) still flags.
PORTABLE_SERIAL_HINT_DRIFT_FLOOR_MS=250

# Largest share of the serial lane allowed to run on the default weight above.
# Hints are what keep the shards balanced, so once too much of the lane is
# unmeasured the balance is guesswork and one shard can reach its CI job cap
# while another sits idle. The coverage guard refuses past this share, which
# leaves room for newly added tests while making a stale hint table fail loudly
# instead of silently. docs/fm-test-portable-shards.md owns the refresh.
PORTABLE_SERIAL_MAX_UNHINTED_PERCENT=15

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0" >&2
}

die() {
  printf 'fm-test-run: %s\n' "$*" >&2
  exit 2
}

log() {
  printf 'fm-test-run: %s\n' "$*" >&2
}

# FAIL_FAST is compared with `-eq`, so a non-numeric FM_TEST_FAIL_FAST=true
# would spray "integer expression expected" once per script and silently
# behave as off. Normalize the usual truthy/falsy spellings and reject
# anything else outright.
case "$(printf '%s' "${FM_TEST_FAIL_FAST:-0}" | tr '[:upper:]' '[:lower:]')" in
  1 | true | yes | on) FAIL_FAST=1 ;;
  0 | false | no | off | '') FAIL_FAST=0 ;;
  *) die "FM_TEST_FAIL_FAST: expected one of 1/true/yes/on or 0/false/no/off, got '$FM_TEST_FAIL_FAST'" ;;
esac

now_iso() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# Enforce the placement refusal described in this script's header.
#
# The primary checkout is the working tree whose own git dir IS the repository's
# common git dir; every linked worktree has a git dir under it instead. That is
# the same predicate bin/fm-spawn.sh uses to keep a launch out of the primary,
# and unlike comparing top-level paths it still holds when the primary is
# reached through a different path. When git resolves neither directory - a
# non-repository fixture, a detached copy - nothing proves this is the primary,
# so the run proceeds.
refuse_primary_checkout_for_task() {
  local task_id git_dir common_dir top
  task_id=${FM_TASK_ID:-}
  [ -n "$task_id" ] || return 0
  git_dir=$(git -C "$ROOT" rev-parse --absolute-git-dir 2>/dev/null) \
    && git_dir=$(cd "$git_dir" 2>/dev/null && pwd -P) || git_dir=
  common_dir=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
    && common_dir=$(cd "$common_dir" 2>/dev/null && pwd -P) || common_dir=
  [ -n "$git_dir" ] && [ -n "$common_dir" ] || return 0
  [ "$git_dir" = "$common_dir" ] || return 0
  top=$(cd "$ROOT" && pwd -P)
  die "refusing to run in the repository primary checkout $top while FM_TASK_ID=$task_id is set; run from the assigned task worktree instead"
}

cpu_count() {
  local n
  if [ -n "${FM_TEST_RUN_CPU_COUNT_OVERRIDE:-}" ]; then
    n=$FM_TEST_RUN_CPU_COUNT_OVERRIDE
  else
    n=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
  fi
  case "$n" in
    ''|*[!0-9]*) n=1 ;;
  esac
  [ "$n" -ge 1 ] || n=1
  printf '%s\n' "$n"
}

# 5-minute load average as a bare decimal (e.g. "1.23"), or "0" when it cannot
# be read. FM_TEST_RUN_LOAD5_OVERRIDE lets tests pin a value deterministically
# instead of depending on the real host's contention at run time.
load5() {
  local v=
  if [ -n "${FM_TEST_RUN_LOAD5_OVERRIDE:-}" ]; then
    v=$FM_TEST_RUN_LOAD5_OVERRIDE
  elif [ -r /proc/loadavg ]; then
    v=$(awk '{print $2}' /proc/loadavg 2>/dev/null)
  elif command -v sysctl >/dev/null 2>&1; then
    v=$(sysctl -n vm.loadavg 2>/dev/null | awk '{gsub(/[{}]/, ""); print $2}')
  fi
  case "$v" in
    ''|*[!0-9.]*) v=0 ;;
  esac
  printf '%s\n' "$v"
}

# Throttle base_jobs down for host contention: never up, since --jobs picks
# the ceiling and load is only ever a reason to ask for less. >2x cpus load5
# drops to 1 worker (effectively serial); >1x cpus drops to at most 2.
load_scaled_jobs() {
  local base_jobs=$1 load=$2 cpus=$3 capped=$1
  if awk -v l="$load" -v c="$cpus" 'BEGIN { exit !(l + 0 > 2 * c) }' </dev/null; then
    capped=1
  elif awk -v l="$load" -v c="$cpus" 'BEGIN { exit !(l + 0 > c) }' </dev/null; then
    capped=2
  fi
  [ "$capped" -lt "$base_jobs" ] && printf '%s\n' "$capped" || printf '%s\n' "$base_jobs"
}

# Scale a base timeout bound by max(1, load5/cpus), rounded to the nearest
# second, so a healthy script under host contention gets proportionally more
# time before the per-script bound calls it a hang.
load_scaled_timeout_secs() {
  local base_secs=$1 load=$2 cpus=$3
  awk -v b="$base_secs" -v l="$load" -v c="$cpus" '
    BEGIN {
      ratio = (c > 0) ? l / c : 1
      if (ratio < 1) ratio = 1
      printf "%d\n", (b * ratio) + 0.5
    }
  '
}

# Scripts whose behavior tests assert on wall-clock timing against internal
# watcher/wake state, so they fail under host contention rather than genuine
# regression (data/ci-pipeline-review-scout/report.md P2/P4). Kept as a small
# declared set rather than inferred, so admission to the token-free retry
# stays deliberate.
is_load_sensitive_script() {
  case "$(basename "$1")" in
    fm-watch-triage.test.sh | fm-watch-triage-waits.test.sh | fm-wake-queue.test.sh | \
      fm-watcher-lock.test.sh | fm-watch-checkpoint.test.sh | fm-inactive-reconcile.test.sh | \
      fm-wake-daemon-lifecycle-e2e.test.sh | fm-task-inbox.test.sh)
      return 0
      ;;
    *) return 1 ;;
  esac
}

# Primary family for one tests/*.test.sh basename. Unmapped scripts are
# unclassified so new tests are still runnable and visible in summaries.
#
# `standalone` is the residual family: scripts that belong to no subsystem
# family above but each own their own surface. Its membership is enumerated
# rather than inherited from the `*)` catch-all precisely because the catch-all
# also swallows every test nobody has classified yet. Keeping the two separate
# is what lets `standalone` carry a concurrent proof while a brand-new test
# lands in `unclassified` and stays serial until someone proves it.
family_for_basename() {
  case "$1" in
    fm-arm-pretool-check.test.sh|fm-ask-user-authority.test.sh|\
    fm-bearings-board.test.sh|\
    fm-brief.test.sh|fm-dod-lib.test.sh|fm-merge-local.test.sh|fm-vendor-auth-probe.test.sh|\
    fm-calm-pi-extension.test.sh|fm-cd-pretool-check.test.sh|\
    fm-classify-decision-key.test.sh|\
    fm-composer-ghost.test.sh|fm-composer-lib.test.sh|fm-primary-herdr.test.sh|\
    fm-crew-state.test.sh|fm-crew-state-ci.test.sh|fm-captain-hold-lifecycle.test.sh|\
    fm-documentation-audiences.test.sh|fm-ensure-agents-md.test.sh|fm-forge-detect.test.sh|fm-grok-harness.test.sh|\
    fm-fork-free-helpers.test.sh|\
    fm-harness-precedence.test.sh|fm-install-herdr.test.sh|\
    fm-kimi-harness.test.sh|fm-devin-harness.test.sh|fm-commandcode-harness.test.sh|fm-cortex-harness.test.sh|fm-hermes-harness.test.sh|fm-muse-harness.test.sh|fm-rovo-harness.test.sh|fm-agy-harness.test.sh|fm-kiro-harness.test.sh|fm-omp-harness.test.sh|fm-polytoken-harness.test.sh|fm-herdr-lab.test.sh|fm-lint.test.sh|\
    fm-lint-workflows.test.sh|\
    fm-operational-input.test.sh|fm-pi-primary-types.test.sh|fm-read-repetition.test.sh|\
    fm-calm-claude-mod.test.sh|\
    fm-harness-adapter-references.test.sh|fm-project-mode.test.sh|\
    fm-send-popup-settle.test.sh|fm-send-settle.test.sh|\
    fm-subagent-pretool-check.test.sh|\
    fm-supervision-instructions.test.sh|fm-task-delivery.test.sh|\
    fm-heavy-admission.test.sh|fm-timeout-lib.test.sh|fm-remote-inherit-generation.test.sh|\
    fm-tmux-submit-busy.test.sh|fm-trace-context-lib.test.sh|\
    fm-transition-lib.test.sh|\
    fm-host-memory.test.sh|\
    fm-test-run.test.sh|fm-test-isolation-proof.test.sh|fm-test-tap-verify.test.sh|\
    fm-test-linux.test.sh|fm-opencode-composer-canary.test.sh|\
    fm-composer-matrix-probe-guard.test.sh)
      printf '%s\n' pure-contract-unit
      ;;
    fm-daemon.test.sh|fm-guard-stale-banner.test.sh|fm-pi-watch-extension.test.sh|\
    fm-session-lock-ancestry.test.sh|fm-cursor-primary.test.sh|fm-agy-primary.test.sh|\
    fm-parent-channel-scan-exclusion.test.sh|\
    fm-supervision-events.test.sh|fm-turnend-guard.test.sh|fm-wake-daemon-lifecycle-e2e.test.sh|\
    fm-wake-drain-unread-status.test.sh|fm-wake-pair-dedup.test.sh|\
    fm-tool-update-check.test.sh|\
    fm-mail.test.sh|fm-mail-check.test.sh|\
    fm-turnend-foreign-owner-arm-fix.test.sh|\
    fm-wake-queue.test.sh|fm-watch-arm.test.sh|fm-watch-checkpoint.test.sh|fm-watch-recovery-loop.test.sh|\
    fm-codex-stop-park.test.sh|\
    fm-watch-inbox-meta.test.sh|fm-watch-open-decisions.test.sh|\
    fm-watch-triage.test.sh|fm-watch-triage-waits.test.sh|fm-watch-triage-pause.test.sh|\
    fm-watch-retry-band.test.sh|fm-task-inbox.test.sh|\
    fm-watcher-lock.test.sh|fm-inactive-reconcile.test.sh|fm-watch-wedge-cap.test.sh)
      printf '%s\n' watcher-wake-lock
      ;;
    fm-afk-inject-herdr-e2e.test.sh|fm-afk-launch.test.sh|fm-backend-autodetect-smoke.test.sh|\
    fm-backend-herdr-eventwait-smoke.test.sh|fm-backend-herdr-presentation-e2e.test.sh|\
    fm-backend-herdr-launcher-workspace-e2e.test.sh|\
    fm-backend-herdr-prune-safety-e2e.test.sh|fm-backend-herdr-respawn-idem-e2e.test.sh|\
    fm-backend-herdr-focus-flash-e2e.test.sh|\
    fm-backend-herdr-stale-active-tab-e2e.test.sh|\
    fm-backend-herdr-agent-exit-shell-e2e.test.sh|\
    fm-herdr-attached-viewer-live-e2e.test.sh|fm-herdr-session-cleanup-e2e.test.sh|\
    fm-backend-herdr-smoke.test.sh|fm-backend-herdr-workspace-per-home-e2e.test.sh|\
    fm-control-herdr-smoke.test.sh)
      printf '%s\n' real-herdr-gated
      ;;
    fm-backlog-handoff.test.sh|fm-on.test.sh|fm-remote-backlog-handoff.test.sh|\
    fm-remote-doctor.test.sh|fm-remote-herdr-guard.test.sh|fm-remote-job.test.sh|fm-remote-job-orphan-reap.test.sh|fm-remote-job-process-start.test.sh|\
    fm-remote-transport-lanes.test.sh|\
    fm-remote-reply.test.sh|fm-remote-secondmate-lifecycle-e2e.test.sh|\
    fm-remote-secondmate-lifecycle-inherit-e2e.test.sh|\
    fm-remote-secondmate-lifecycle-supervision-e2e.test.sh|\
    fm-remote-secondmate-trace-context.test.sh|\
    fm-secondmate-harness.test.sh|fm-secondmate-lifecycle-e2e.test.sh|\
    fm-secondmate-liveness.test.sh|fm-secondmate-reconcile.test.sh|\
    fm-secondmate-restart.test.sh|fm-remote-secondmate-relaunch.test.sh|\
    fm-secondmate-safety.test.sh|fm-secondmate-sync.test.sh|\
    fm-startup-memory-budget.test.sh|fm-stow-cascade.test.sh|\
    fm-send-secondmate-marker.test.sh|fm-shared-captain-inheritance.test.sh)
      printf '%s\n' secondmate
      ;;
    fm-backlog-atomicity.test.sh|\
    fm-bootstrap.test.sh|fm-bootstrap-network-parallel.test.sh|fm-fleet-sync.test.sh|fm-gate-refuse.test.sh|fm-gotmp.test.sh|\
    fm-session-start.test.sh|fm-sessionstart-nudge.test.sh|fm-startup-network.test.sh|\
    fm-tangle-guard.test.sh|fm-update.test.sh)
      printf '%s\n' session-bootstrap
      ;;
    fm-afk-pi-herdr-return-e2e.test.sh|\
    fm-bearings-board-lavish-live-e2e.test.sh|\
    fm-claude-stop-autoarm-live-e2e.test.sh|\
    fm-cmux-claude-composer-live-e2e.test.sh|\
    fm-composer-matrix-live-e2e.test.sh|\
    fm-composer-codex-idle-live-e2e.test.sh|\
    fm-codex-continuity-live-e2e.test.sh|fm-codex-hook-layer-live-e2e.test.sh|\
    fm-grok-continuity-live-e2e.test.sh|\
    fm-cursor-primary-live-e2e.test.sh|fm-agy-primary-live-e2e.test.sh|\
    fm-grok-stop-live-e2e.test.sh|fm-harness-adapter-instructions-live-e2e.test.sh|\
    fm-harness-liveness-drift-live-e2e.test.sh|fm-backend-hc-liveness-live-e2e.test.sh|\
    fm-kimi-trust-prompt-live-e2e.test.sh|\
    fm-devin-signals-live-e2e.test.sh|fm-commandcode-signals-live-e2e.test.sh|fm-cortex-signals-live-e2e.test.sh|fm-hermes-signals-live-e2e.test.sh|fm-hermes-profile-safety-live-e2e.test.sh|fm-hermes-gateway-coexistence-live-e2e.test.sh|fm-muse-signals-live-e2e.test.sh|fm-rovo-signals-live-e2e.test.sh|fm-agy-signals-live-e2e.test.sh|fm-kiro-signals-live-e2e.test.sh|fm-polytoken-signals-live-e2e.test.sh|\
    fm-launch-prompt-signals-live-e2e.test.sh|fm-backend-t3code-live-e2e.test.sh|\
    fm-backend-t3code-pr-tools-live-e2e.test.sh|\
    fm-pi-seeded-home-trust-live-e2e.test.sh|\
    fm-herdr-version-floor-live-e2e.test.sh|\
    fm-herdr-projected-cd-live-e2e.test.sh|\
    fm-herdr-pi-stale-registration-live-e2e.test.sh|\
    fm-worker-account-live-e2e.test.sh|\
    fm-opencode-primary-live-e2e.test.sh|fm-pi-branch-live-e2e.test.sh|\
    fm-pi-branch-responsiveness-live-e2e.test.sh|\
    fm-pi-primary-live-e2e.test.sh|fm-pi-worker-stream-live-e2e.test.sh|fm-pi-codex-native.test.sh|fm-omp-primary-live-e2e.test.sh|\
    fm-pr-state-live-e2e.test.sh|\
    fm-sessionstart-hook-live-e2e.test.sh|fm-sessionstart-instruction-refresh-live-e2e.test.sh|\
    fm-supervision-host-live-e2e.test.sh|fm-supervision-host-attended-live-e2e.test.sh|\
    fm-host-mirror-live-e2e.test.sh|\
    fm-quota-array-dispatch-live-e2e.test.sh|fm-send-secondmate-marker-herdr-e2e.test.sh|\
    fm-send-inbox-doorbell-live-e2e.test.sh|\
    fm-secondmate-busy-contract-live-e2e.test.sh|\
    fm-calm-claude-mod-plugin.test.sh|fm-calm-claude-mod-live-e2e.test.sh|\
    fm-calm-pi-queue-retention-live-e2e.test.sh|\
    fm-herdr-submit-confirm-live-e2e.test.sh|\
    fm-backend-rex-composer-live-e2e.test.sh|\
    fm-watch-wedge-cap-live.test.sh|fm-read-repetition-live.test.sh|\
    fm-claude-tool-exclude-live.test.sh)
      printf '%s\n' live-harness-optin
      ;;
    fm-backend-herdr.test.sh|fm-backend-tmux-smoke.test.sh|fm-backend.test.sh|\
    fm-backend-t3code.test.sh|fm-t3-mcp.test.sh|fm-tmux-agent-liveness.test.sh|\
    fm-control.test.sh|fm-control-relaunch.test.sh|\
    fm-herdr-session-cleanup.test.sh|fm-send-resolve-key.test.sh|fm-send-strict.test.sh|\
    fm-send-inbox.test.sh|fm-spawn-batch.test.sh|\
    fm-spawn-dispatch-profile.test.sh|fm-spawn-host-memory.test.sh|fm-claude-trust.test.sh|\
    fm-spawn-claude-runway.test.sh|\
    fm-worker-account.test.sh|\
    fm-git-strip-ai-trailers.test.sh|\
    fm-trace-context-spawn.test.sh|fm-spawn-worktree-settle.test.sh|\
    fm-spawn-compact-adviser-disable.test.sh|\
    fm-spawn-compact-adviser-disable-remote.test.sh|\
    fm-project-capacity.test.sh|fm-lane-capacity-integration.test.sh|\
    fm-teardown-endpoint-safety.test.sh)
      printf '%s\n' backend-dispatch
      ;;
    fm-check-unregister.test.sh|fm-park.test.sh|fm-pipeline-spend.test.sh|fm-pr-check-security.test.sh|\
    fm-pr-health.test.sh|fm-pr-merge.test.sh|fm-pr-reviewers.test.sh|fm-pr-state.test.sh|\
    fm-review-diff.test.sh|fm-teardown.test.sh|fm-teardown-browsers.test.sh|fm-x-mode.test.sh)
      printf '%s\n' pr-forge
      ;;
    fm-afk-contract.test.sh|fm-afk-inject-e2e.test.sh|fm-afk-return.test.sh|\
    fm-supervision-host.test.sh|fm-supervision-host-2.test.sh|\
    fm-supervision-host-hook.test.sh|fm-supervision-host-park.test.sh|\
    fm-host-mirror.test.sh)
      printf '%s\n' afk
      ;;
    fm-bearings-board-render.test.sh|fm-bearings-snapshot.test.sh|fm-contributions.test.sh|\
    fm-fleet-snapshot-view.test.sh|fm-home-summary-refresh.test.sh)
      printf '%s\n' snapshot-bearings
      ;;
    fm-backend-cmux.test.sh|fm-backend-cmux-smoke.test.sh)
      printf '%s\n' cmux
      ;;
    fm-backend-paseo.test.sh|fm-backend-paseo-smoke.test.sh)
      printf '%s\n' paseo
      ;;
    fm-backend-rex.test.sh|fm-backend-rex-smoke.test.sh|fm-backend-rex-eventwait-smoke.test.sh)
      printf '%s\n' rex
      ;;
    fm-backend-zellij.test.sh|fm-backend-zellij-smoke.test.sh)
      printf '%s\n' zellij
      ;;
    fm-backend-orca.test.sh)
      printf '%s\n' orca
      ;;
    fm-backend-tern.test.sh|fm-backend-tern-smoke.test.sh)
      printf '%s\n' tern
      ;;
    fm-backend-hc.test.sh|fm-backend-hc-smoke.test.sh|fm-backend-hc-appdetect-smoke.test.sh)
      printf '%s\n' hc
      ;;
    fm-branch-supervision.test.sh|fm-busy-adapter-wiring.test.sh|\
    fm-busy-state.test.sh|fm-capacity.test.sh|fm-capacity-auto.test.sh|fm-lane-vitals.test.sh|\
    fm-classify-corr-token.test.sh|\
    fm-claude-account-quota.test.sh|\
    fm-claude-stop-autoarm.test.sh|fm-cursor-harness.test.sh|\
    fm-dispatch-resolve.test.sh|fm-dispatch-calibration.test.sh|\
    fm-extension-binding.test.sh|fm-gitignore-config.test.sh|\
    fm-no-mistakes-required.test.sh|fm-peek-remote.test.sh|\
    fm-pending-reply.test.sh|fm-pi-branch-extension.test.sh|\
    fm-procevent-extension-errors.test.sh|fm-procevent-quota.test.sh|fm-procevent-when.test.sh|fm-procevent.test.sh|\
    fm-timed-dispatch.test.sh|\
    fm-live-gate.test.sh|\
    fm-project-origin.test.sh|fm-public-followup.test.sh|fm-quota-choose.test.sh|\
    fm-remote-entrypoint.test.sh|fm-remote-secondmate-parent-binding.test.sh|\
    fm-send-remote-delivery.test.sh|fm-spawn-pool-base-freshen.test.sh|\
    fm-test-fixture-cleanup.test.sh|fm-test-fixtures.test.sh|\
    fm-voice-relay.test.sh|fm-wake-drain-open-decisions-cursor.test.sh|\
    fm-wake-drain-open-decisions.test.sh|fm-wake-drain-outcome-backstop.test.sh)
      printf '%s\n' standalone
      ;;
    *)
      printf '%s\n' unclassified
      ;;
  esac
}

expected_gate_skip_for_family() {
  case "$1" in
    real-herdr-gated) printf '%s\n' herdr ;;
    live-harness-optin) printf '%s\n' live-capability ;;
    cmux|zellij|orca|paseo|rex|tern|hc) printf '%s\n' optional-binary ;;
    snapshot-bearings) printf '%s\n' optional-binary ;;
    *) printf '%s\n' none ;;
  esac
}

list_known_families() {
  cat <<'EOF'
pure-contract-unit
watcher-wake-lock
real-herdr-gated
secondmate
session-bootstrap
live-harness-optin
backend-dispatch
pr-forge
afk
snapshot-bearings
cmux
zellij
orca
paseo
rex
tern
hc
standalone
unclassified
EOF
}

list_known_lanes() {
  local i
  printf '%s\n' portable-parallel-1
  printf '%s\n' portable-parallel-2
  printf '%s\n' portable-serial
  i=1
  while [ "$i" -le "$PORTABLE_SERIAL_SHARDS" ]; do
    printf 'portable-serial-%sof%s\n' "$i" "$PORTABLE_SERIAL_SHARDS"
    i=$((i + 1))
  done
  printf '%s\n' real-herdr-gated
}

# Exact proven-isolated candidate set (same paths as
# bin/fm-test-isolation-proof.sh --list). Do not expand without a new concurrent
# isolation proof archive.
list_proven_isolated() {
  cat <<'EOF'
tests/fm-arm-pretool-check.test.sh
tests/fm-backend-herdr.test.sh
tests/fm-backend-t3code.test.sh
tests/fm-brief.test.sh
tests/fm-cd-pretool-check.test.sh
tests/fm-composer-ghost.test.sh
tests/fm-composer-lib.test.sh
tests/fm-crew-state.test.sh
tests/fm-ensure-agents-md.test.sh
tests/fm-grok-harness.test.sh
tests/fm-herdr-lab.test.sh
tests/fm-lint.test.sh
tests/fm-park.test.sh
tests/fm-pi-primary-types.test.sh
tests/fm-pr-merge.test.sh
tests/fm-review-diff.test.sh
tests/fm-send-popup-settle.test.sh
tests/fm-send-settle.test.sh
tests/fm-send-strict.test.sh
tests/fm-spawn-batch.test.sh
tests/fm-supervision-instructions.test.sh
tests/fm-t3-mcp.test.sh
tests/fm-test-run.test.sh
tests/fm-tmux-submit-busy.test.sh
tests/fm-transition-lib.test.sh
tests/fm-x-mode.test.sh
EOF
}

# Per-script serial CI duration hints, one "<path> <ms>" per line, used to
# pack only the two portable parallel lanes. Measurement provenance and the
# refresh procedure are owned by docs/fm-test-portable-shards.md.
# Lint and runner hints use local canonical-runner measurements taken
# 2026-11-02, with the runner remeasured 2026-11-03.
# These provisional samples should be refreshed from green CI artifacts.
portable_parallel_weight_hints() {
  cat <<'EOF'
tests/fm-arm-pretool-check.test.sh 33778
tests/fm-backend-herdr.test.sh 36331
tests/fm-backend-t3code.test.sh 239245
tests/fm-brief.test.sh 10594
tests/fm-cd-pretool-check.test.sh 16801
tests/fm-composer-ghost.test.sh 2292
tests/fm-composer-lib.test.sh 9521
tests/fm-crew-state.test.sh 82058
tests/fm-ensure-agents-md.test.sh 895
tests/fm-grok-harness.test.sh 7666
tests/fm-herdr-lab.test.sh 18325
tests/fm-lint.test.sh 469094
tests/fm-park.test.sh 70085
tests/fm-pi-primary-types.test.sh 5426
tests/fm-pr-merge.test.sh 300199
tests/fm-review-diff.test.sh 4134
tests/fm-send-popup-settle.test.sh 6624
tests/fm-send-settle.test.sh 2310
tests/fm-send-strict.test.sh 4804
tests/fm-spawn-batch.test.sh 2987
tests/fm-supervision-instructions.test.sh 809
tests/fm-t3-mcp.test.sh 57613
tests/fm-test-run.test.sh 141444
tests/fm-tmux-submit-busy.test.sh 2600
tests/fm-transition-lib.test.sh 101
tests/fm-x-mode.test.sh 29896
EOF
}

# Sum the hints above for the scripts read on stdin, and report how many of
# them had no hint at all, as "<summed_ms> <unhinted_count>".
portable_parallel_lane_weight() {
  awk '
    NR == FNR { if (NF) { hint[$1] = $2 } ; next }
    NF {
      if ($1 in hint) { total += hint[$1] } else { unhinted++ }
    }
    END { printf "%d %d\n", total + 0, unhinted + 0 }
  ' <(portable_parallel_weight_hints) -
}

# Portable parallel shard 1: one half of the proven-isolated set, packed within
# 5% of shard 2 over the hints above (an LPT split whose two shard swaps kept the
# lane diff small). Stored order agrees with this lane's --list-scheduled output.
# tests/fm-pi-primary-types.test.sh runs the production-consumer typecheck here;
# its own header owns temporary dependency provisioning.
list_portable_parallel_1() {
  cat <<'EOF'
tests/fm-pr-merge.test.sh
tests/fm-test-run.test.sh
tests/fm-park.test.sh
tests/fm-t3-mcp.test.sh
tests/fm-backend-herdr.test.sh
tests/fm-arm-pretool-check.test.sh
tests/fm-x-mode.test.sh
tests/fm-herdr-lab.test.sh
tests/fm-cd-pretool-check.test.sh
tests/fm-brief.test.sh
tests/fm-composer-lib.test.sh
tests/fm-grok-harness.test.sh
tests/fm-send-popup-settle.test.sh
tests/fm-pi-primary-types.test.sh
tests/fm-send-strict.test.sh
tests/fm-review-diff.test.sh
tests/fm-spawn-batch.test.sh
tests/fm-tmux-submit-busy.test.sh
tests/fm-send-settle.test.sh
tests/fm-composer-ghost.test.sh
tests/fm-ensure-agents-md.test.sh
tests/fm-transition-lib.test.sh
EOF
}

# Portable parallel shard 2: the complementary LPT half of the proven set.
list_portable_parallel_2() {
  cat <<'EOF'
tests/fm-lint.test.sh
tests/fm-backend-t3code.test.sh
tests/fm-crew-state.test.sh
tests/fm-supervision-instructions.test.sh
EOF
}

# Families whose scripts are proven safe to run concurrently WITH EACH OTHER
# under the bounded local scheduler. Deliberately separate from the
# proven-isolated set, which must stay exactly equal to the portable CI shard
# union (see the coverage guard); these families keep their serial CI lane and
# only gain concurrency for a local run.
#
# Membership is empirical, never assumed:
# `bin/fm-test-isolation-proof.sh --pool <family> --jobs 4` is the owner of the
# proof, and docs/fm-test-isolation-proof.md records the dated result.
list_concurrent_safe_families() {
  cat <<'EOF'
watcher-wake-lock
pure-contract-unit
pr-forge
secondmate
session-bootstrap
standalone
EOF
}

family_is_concurrent_safe() {
  local want=$1 line
  while IFS= read -r line; do
    [ "$line" = "$want" ] && return 0
  done < <(list_concurrent_safe_families)
  return 1
}

concurrent_safe_family_jobs_max() {
  case "$1" in
    watcher-wake-lock|pure-contract-unit|pr-forge) printf '4\n' ;;
    secondmate|session-bootstrap|standalone) printf '4\n' ;;
    *) printf '1\n' ;;
  esac
}

# A script may run under --jobs when it is individually proven isolated or is
# an exact repository member of a family carrying a recorded concurrent proof.
script_allows_concurrency() {
  local s=$1 family repo_script
  is_proven_isolated_script "$s" && return 0
  family=$(family_for_basename "$(basename "$s")")
  family_is_concurrent_safe "$family" || return 1
  while IFS= read -r repo_script; do
    [ "$repo_script" = "$s" ] && return 0
  done < <(all_repo_tests)
  return 1
}

is_proven_isolated_script() {
  local want=$1 line
  while IFS= read -r line; do
    [ "$line" = "$want" ] && return 0
  done < <(list_proven_isolated)
  return 1
}

# The portable serial remainder: every tests/*.test.sh that is neither
# proven-isolated nor real-herdr-gated. Watcher, lock, AFK, real tmux, daemon,
# secondmate lifecycle, bootstrap, the live-harness-optin family, GUI-backend,
# and other unproven work stays here. Derived rather than enumerated so a newly added test
# lands here by default instead of falling out of every lane.
list_portable_serial() {
  local s base fam
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    base=$(basename "$s")
    fam=$(family_for_basename "$base")
    if [ "$fam" = "real-herdr-gated" ]; then
      continue
    fi
    if is_proven_isolated_script "$s"; then
      continue
    fi
    printf '%s\n' "$s"
  done < <(all_repo_tests)
}

# Measured portable-serial script durations in milliseconds.
# docs/fm-test-portable-shards.md owns their measurement provenance - the CI
# timing artifacts, the provisional local canonical-runner samples, and the
# version-specific host and native-Windows exceptions - plus the refresh
# procedure.
# These are balance hints only: the shard partition stays complete and disjoint
# whatever they say, so a stale hint costs balance rather than coverage.
portable_serial_weight_hints() {
  cat <<'EOF'
tests/fm-afk-contract.test.sh 19169
tests/fm-afk-inject-e2e.test.sh 42008
tests/fm-afk-pi-herdr-return-e2e.test.sh 643
tests/fm-afk-return.test.sh 75323
tests/fm-agentsmd-size.test.sh 123
tests/fm-agy-harness.test.sh 50959
tests/fm-agy-primary-live-e2e.test.sh 460
tests/fm-agy-primary.test.sh 74474
tests/fm-agy-signals-live-e2e.test.sh 454
tests/fm-approval-failover.test.sh 5410
tests/fm-ask-user-authority.test.sh 1268
tests/fm-autonomous-pc02-lane.test.sh 916
tests/fm-autonomous-thresholds.test.sh 1993
tests/fm-backend-cmux-smoke.test.sh 57
tests/fm-backend-cmux.test.sh 5193
tests/fm-backend-hc-liveness-live-e2e.test.sh 9000
tests/fm-backend-hc-smoke.test.sh 3700
tests/fm-backend-hc.test.sh 4000
tests/fm-backend-orca.test.sh 39111
tests/fm-backend-paseo-smoke.test.sh 51
tests/fm-backend-paseo.test.sh 9155
tests/fm-backend-t3code-live-e2e.test.sh 411
tests/fm-backend-t3code-pr-tools-live-e2e.test.sh 976
tests/fm-backend-tern-smoke.test.sh 60
tests/fm-backend-tern.test.sh 23168
tests/fm-backend-tmux-smoke.test.sh 1392
tests/fm-backend-zellij-smoke.test.sh 38
tests/fm-backend-zellij.test.sh 13794
tests/fm-backend.test.sh 33285
tests/fm-backlog-archive.test.sh 19064
tests/fm-backlog-atomicity.test.sh 285816
tests/fm-backlog-handoff.test.sh 70279
tests/fm-backlog-read-bound.test.sh 26229
tests/fm-backlog-routing.test.sh 59043
tests/fm-bearings-board-lavish-live-e2e.test.sh 447
tests/fm-bearings-board-render.test.sh 22634
tests/fm-bearings-board.test.sh 53971
tests/fm-bearings-snapshot.test.sh 210662
tests/fm-bootstrap-network-parallel.test.sh 90610
tests/fm-bootstrap.test.sh 136154
tests/fm-branch-supervision.test.sh 30691
tests/fm-busy-adapter-wiring.test.sh 182930
tests/fm-busy-state.test.sh 12748
tests/fm-calm-claude-mod-live-e2e.test.sh 879
tests/fm-calm-claude-mod-plugin.test.sh 449
tests/fm-calm-claude-mod.test.sh 4211
tests/fm-calm-pi-extension.test.sh 56463
tests/fm-calm-pi-queue-retention-live-e2e.test.sh 1723
tests/fm-capacity-auto.test.sh 36243
tests/fm-capacity.test.sh 11569
tests/fm-captain-hold-lifecycle.test.sh 856856
tests/fm-captain-window.test.sh 498
tests/fm-check-unregister.test.sh 1161
tests/fm-ci-workflow.test.sh 16689
tests/fm-claim-check.test.sh 844
tests/fm-classify-corr-token.test.sh 36780
tests/fm-classify-decision-key.test.sh 5577
tests/fm-claude-account-quota.test.sh 2492
tests/fm-claude-runway-admit.test.sh 1639
tests/fm-claude-stop-autoarm-live-e2e.test.sh 455
tests/fm-claude-stop-autoarm.test.sh 81663
tests/fm-claude-tool-exclude-live.test.sh 458
tests/fm-claude-stop-autostow.test.sh 8987
tests/fm-claude-trust.test.sh 15566
tests/fm-cmux-claude-composer-live-e2e.test.sh 796
tests/fm-codex-continuity-live-e2e.test.sh 320
tests/fm-codex-hook-layer-live-e2e.test.sh 479
tests/fm-codex-stop-park.test.sh 35000
tests/fm-codex-usage.test.sh 61912
tests/fm-commandcode-harness.test.sh 13970
tests/fm-commandcode-signals-live-e2e.test.sh 443
tests/fm-composer-codex-idle-live-e2e.test.sh 77
tests/fm-composer-matrix-live-e2e.test.sh 323
tests/fm-config-inherit-lane-caps.test.sh 1067
tests/fm-context-usage.test.sh 1177
tests/fm-contributions.test.sh 305398
tests/fm-control-relaunch.test.sh 283927
tests/fm-control.test.sh 72794
tests/fm-cortex-harness.test.sh 9317
tests/fm-cortex-signals-live-e2e.test.sh 488
tests/fm-crew-state-ci.test.sh 12000
tests/fm-crew-state-env-leak.test.sh 4878
tests/fm-cursor-harness.test.sh 30238
tests/fm-cursor-primary-live-e2e.test.sh 440
tests/fm-cursor-primary.test.sh 83045
tests/fm-daemon.test.sh 103143
tests/fm-devin-harness.test.sh 5116
tests/fm-devin-signals-live-e2e.test.sh 342
tests/fm-dispatch-calibration.test.sh 5000
tests/fm-dispatch-quota-cap.test.sh 11272
tests/fm-dispatch-resolve.test.sh 34659
tests/fm-documentation-audiences.test.sh 2945
tests/fm-dod-lib.test.sh 12906
tests/fm-extension-binding.test.sh 11105
tests/fm-fleet-ledger.test.sh 30401
tests/fm-fleet-snapshot-view.test.sh 111786
tests/fm-fleet-sync.test.sh 41845
tests/fm-forge-detect.test.sh 607
tests/fm-fork-free-helpers.test.sh 1635
tests/fm-free-model-probe.test.sh 36885
tests/fm-gate-refuse.test.sh 15336
tests/fm-gemini-harness.test.sh 1773
tests/fm-git-push-guard.test.sh 1856
tests/fm-git-strip-ai-trailers.test.sh 5733
tests/fm-gitignore-config.test.sh 76
tests/fm-gotmp.test.sh 3439
tests/fm-grok-continuity-live-e2e.test.sh 322
tests/fm-grok-stop-live-e2e.test.sh 680
tests/fm-guard-stale-banner.test.sh 38780
tests/fm-haiku-alarm-hook.test.sh 1245
tests/fm-haiku-builder-example.test.sh 3542
tests/fm-handoff-guard-hook.test.sh 1935
tests/fm-harness-adapter-instructions-live-e2e.test.sh 874
tests/fm-harness-adapter-references.test.sh 599
tests/fm-harness-liveness-drift-live-e2e.test.sh 1309
tests/fm-harness-precedence.test.sh 6533
tests/fm-heavy-admission.test.sh 10751
tests/fm-herdr-attached-viewer-live-e2e.test.sh 19000
tests/fm-herdr-groups.test.sh 5418
tests/fm-herdr-pi-stale-registration-live-e2e.test.sh 391
tests/fm-herdr-projected-cd-live-e2e.test.sh 28000
tests/fm-herdr-session-cleanup.test.sh 11017
tests/fm-herdr-submit-confirm-live-e2e.test.sh 800
tests/fm-herdr-version-floor-live-e2e.test.sh 410
tests/fm-hold-diagnostics.test.sh 5975
tests/fm-home-summary-refresh.test.sh 57341
tests/fm-host-memory.test.sh 959
tests/fm-host-mirror-live-e2e.test.sh 313
tests/fm-host-mirror.test.sh 20129
tests/fm-inactive-reconcile.test.sh 254387
tests/fm-inbox.test.sh 9106
tests/fm-install-herdr.test.sh 1000
tests/fm-jev-mem-guard.test.sh 410
tests/fm-kimi-harness.test.sh 95093
tests/fm-kimi-trust-prompt-live-e2e.test.sh 977
tests/fm-lane-capacity-integration.test.sh 60393
tests/fm-lane-vitals.test.sh 5077
tests/fm-launch-prompt-signals-live-e2e.test.sh 207
tests/fm-lavish-url.test.sh 30000
tests/fm-lint-nomistakes-config.test.sh 1133
tests/fm-lint-workflows.test.sh 2629
tests/fm-live-gate.test.sh 29439
tests/fm-live-lab-isolation.test.sh 6459
tests/fm-live-lab-up-mate.test.sh 18230
tests/fm-live-lab.test.sh 86201
tests/fm-llm-usage-lib.test.sh 2046
tests/fm-llm-usage-telemetry-integration.test.sh 51680
tests/fm-mail-check.test.sh 9338
tests/fm-mail.test.sh 13791
tests/fm-mistakes-review.test.sh 820
tests/fm-muse-harness.test.sh 63424
tests/fm-muse-signals-live-e2e.test.sh 491
tests/fm-nm-test-contract.test.sh 853
tests/fm-no-mistakes-required-live-lookup.test.sh 1725
tests/fm-no-mistakes-required.test.sh 927
tests/fm-nomistakes-gate-check.test.sh 2985
tests/fm-nomistakes-poll-lib.test.sh 8966
tests/fm-omp-harness.test.sh 84338
tests/fm-omp-primary-live-e2e.test.sh 403
tests/fm-on.test.sh 31524
tests/fm-opencode-abs-cwd-rail-live-e2e.test.sh 443
tests/fm-opencode-composer-canary.test.sh 2500
tests/fm-opencode-primary-live-e2e.test.sh 416
tests/fm-opencode-session-sweep.test.sh 564
tests/fm-operational-input.test.sh 4057
tests/fm-osc7501.test.sh 85926
tests/fm-orphan-pane-sweep.test.sh 830
tests/fm-parent-channel-scan-exclusion.test.sh 5492
tests/fm-pc02-churn-e2e.test.sh 21689
tests/fm-pc02-fair-order.test.sh 44123
tests/fm-pc02-hygiene.test.sh 10268
tests/fm-pc02-personal-use.test.sh 989
tests/fm-pc02-test-offload-live-e2e.test.sh 403
tests/fm-pc02-test-offload.test.sh 344886
tests/fm-peek-remote.test.sh 2385
tests/fm-pending-reply.test.sh 61975
tests/fm-pi-branch-extension.test.sh 139896
tests/fm-pi-branch-live-e2e.test.sh 810
tests/fm-pi-branch-responsiveness-live-e2e.test.sh 13639
tests/fm-pi-codex-native.test.sh 335
tests/fm-pi-primary-live-e2e.test.sh 375
tests/fm-pi-seeded-home-trust-live-e2e.test.sh 2624
tests/fm-pi-watch-extension.test.sh 79345
tests/fm-pi-windows-shell-invocation.test.sh 5121
tests/fm-pipeline-spend.test.sh 4008
tests/fm-polytoken-harness.test.sh 43990
tests/fm-polytoken-signals-live-e2e.test.sh 764
tests/fm-pr-check-security.test.sh 692514
tests/fm-pr-reviewers.test.sh 690
tests/fm-pr-state-live-e2e.test.sh 585
tests/fm-pr-state.test.sh 1124
tests/fm-precompact-checkpoint.test.sh 594
tests/fm-primary-herdr.test.sh 6651
tests/fm-primary-scope-lib.test.sh 562
tests/fm-primary-watchdog.test.sh 31045
tests/fm-procevent-quota.test.sh 2459
tests/fm-procevent-when.test.sh 30175
tests/fm-procevent.test.sh 292297
tests/fm-project-capacity.test.sh 98481
tests/fm-project-mode.test.sh 968
tests/fm-project-origin.test.sh 1136
tests/fm-public-followup.test.sh 381564
tests/fm-questionnaire-refill-source.test.sh 534
tests/fm-queue-snapshot.test.sh 33266
tests/fm-quota-array-dispatch-live-e2e.test.sh 410
tests/fm-quota-choose.test.sh 4154
tests/fm-read-repetition-live.test.sh 1192
tests/fm-read-repetition.test.sh 760
tests/fm-remote-backlog-handoff.test.sh 152340
tests/fm-remote-delta-read.test.sh 6496
tests/fm-remote-doctor.test.sh 37506
tests/fm-remote-entrypoint.test.sh 511
tests/fm-remote-herdr-guard.test.sh 3425
tests/fm-remote-herdr-identity.test.sh 6216
tests/fm-remote-job-claim-reap.test.sh 3844
tests/fm-remote-job-claim-retention.test.sh 373
tests/fm-remote-job-launchagent.test.sh 64873
tests/fm-remote-job-orphan-reap.test.sh 3609
tests/fm-remote-job-process-start.test.sh 11871
tests/fm-remote-job.test.sh 147014
tests/fm-remote-reply.test.sh 283390
tests/fm-remote-secondmate-control-launch-settle.test.sh 1281
tests/fm-remote-secondmate-lifecycle-e2e.test.sh 98640
tests/fm-remote-secondmate-lifecycle-inherit-e2e.test.sh 374937
tests/fm-remote-secondmate-lifecycle-supervision-e2e.test.sh 673928
tests/fm-remote-secondmate-parent-binding.test.sh 126415
tests/fm-remote-secondmate-relaunch.test.sh 1538
tests/fm-remote-secondmate-trace-context.test.sh 225781
tests/fm-remote-transport-lanes.test.sh 66089
tests/fm-retry-pressure.test.sh 1596
tests/fm-returning-session-check.test.sh 1377
tests/fm-review-check.test.sh 2300
tests/fm-roundtable-coverage.test.sh 1168
tests/fm-roundtable-factsheet.test.sh 988
tests/fm-routing-ledger-metrics.test.sh 15993
tests/fm-rovo-harness.test.sh 22779
tests/fm-rovo-signals-live-e2e.test.sh 605
tests/fm-secondmate-harness.test.sh 188187
tests/fm-secondmate-busy-contract-live-e2e.test.sh 90000
tests/fm-secondmate-lifecycle-e2e.test.sh 15905
tests/fm-secondmate-liveness.test.sh 60103
tests/fm-secondmate-reconcile.test.sh 100853
tests/fm-secondmate-restart.test.sh 77562
tests/fm-secondmate-safety.test.sh 92093
tests/fm-secondmate-sync.test.sh 75456
tests/fm-self-repo-role.test.sh 12838
tests/fm-send-agy-confirm.test.sh 8977
tests/fm-send-cache-stale-guard.test.sh 20398
tests/fm-send-inbox-doorbell-live-e2e.test.sh 422
tests/fm-send-inbox.test.sh 50042
tests/fm-send-remote-delivery.test.sh 36755
tests/fm-send-resolve-key.test.sh 84222
tests/fm-send-secondmate-marker-herdr-e2e.test.sh 803
tests/fm-send-secondmate-marker.test.sh 10224
tests/fm-session-lock-ancestry.test.sh 18918
tests/fm-session-lock-ps-denied.test.sh 3026
tests/fm-session-start.test.sh 434480
tests/fm-sessionstart-hook-live-e2e.test.sh 452
tests/fm-sessionstart-instruction-refresh-live-e2e.test.sh 625
tests/fm-sessionstart-nudge.test.sh 135484
tests/fm-shared-captain-inheritance.test.sh 22283
tests/fm-spawn-claude-runway.test.sh 21000
tests/fm-spawn-compact-adviser-disable-remote.test.sh 112218
tests/fm-spawn-compact-adviser-disable.test.sh 47785
tests/fm-spawn-dispatch-profile.test.sh 693418
tests/fm-spawn-external-review.test.sh 8881
tests/fm-spawn-host-memory.test.sh 36224
tests/fm-spawn-orca-worktree.test.sh 77580
tests/fm-spawn-pc02-lane-guard.test.sh 18053
tests/fm-spawn-pool-base-freshen.test.sh 173224
tests/fm-spawn-worktree-settle.test.sh 16005
tests/fm-stalled-waits.test.sh 41952
tests/fm-startup-growth-check.test.sh 9794
tests/fm-startup-memory-budget.test.sh 19499
tests/fm-startup-network.test.sh 114459
tests/fm-stat-shadowing.test.sh 440
tests/fm-stow-cascade.test.sh 12358
tests/fm-stow-guard.test.sh 30000
tests/fm-subagent-context.test.sh 401
tests/fm-subagent-pretool-check.test.sh 2125
tests/fm-supervision-events.test.sh 1992
tests/fm-supervision-host-2.test.sh 974763
tests/fm-supervision-host-attended-live-e2e.test.sh 773
tests/fm-supervision-host-hook.test.sh 403793
tests/fm-supervision-host-live-e2e.test.sh 642
tests/fm-supervision-host-park.test.sh 329326
tests/fm-supervision-host.test.sh 267467
tests/fm-tangle-guard.test.sh 14190
tests/fm-task-delivery.test.sh 32789
tests/fm-task-inbox.test.sh 94097
tests/fm-tasks-axi.test.sh 5159
tests/fm-teardown-browsers.test.sh 24607
tests/fm-teardown-endpoint-safety.test.sh 70380
tests/fm-teardown.test.sh 740019
tests/fm-test-compute.test.sh 117607
tests/fm-test-fixture-cleanup.test.sh 4992
tests/fm-test-fixtures.test.sh 15518
tests/fm-test-isolation-proof.test.sh 4824
tests/fm-test-linux.test.sh 1500
tests/fm-test-tap-verify.test.sh 2531
tests/fm-test-lib-watchdog-reap.test.sh 15593
tests/fm-test-run-stop.test.sh 7694
tests/fm-test-sandbox-cache-race.test.sh 13939
tests/fm-timed-dispatch.test.sh 35556
tests/fm-timeout-lib.test.sh 33616
tests/fm-tmux-agent-liveness.test.sh 7225
tests/fm-tool-update-check.test.sh 32850
tests/fm-trace-context-lib.test.sh 1136
tests/fm-trace-context-spawn.test.sh 78531
tests/fm-turnend-foreign-owner-arm-fix.test.sh 7204
tests/fm-turnend-guard.test.sh 104307
tests/fm-update.test.sh 28258
tests/fm-upstream-batch.test.sh 3500
tests/fm-upstream-behind-check.test.sh 27230
tests/fm-upstream-sync-item.test.sh 13801
tests/fm-vendor-auth-probe.test.sh 53434
tests/fm-voice-relay.test.sh 29229
tests/fm-wake-daemon-lifecycle-e2e.test.sh 10833
tests/fm-wake-drain-open-decisions-cursor.test.sh 98425
tests/fm-wake-drain-open-decisions.test.sh 39391
tests/fm-wake-drain-outcome-backstop.test.sh 58165
tests/fm-wake-drain-unread-status.test.sh 41228
tests/fm-wake-pair-dedup.test.sh 61865
tests/fm-wake-queue.test.sh 165906
tests/fm-warm-compact-herdr-live-e2e.test.sh 274
tests/fm-warm-compact.test.sh 1500
tests/fm-watch-arm.test.sh 324685
tests/fm-watch-checkpoint.test.sh 27227
tests/fm-watch-inbox-meta.test.sh 829
tests/fm-watch-pc02-cadence.test.sh 17332
tests/fm-watch-recovery-loop.test.sh 80565
tests/fm-watch-triage-pause.test.sh 466750
tests/fm-watch-retry-band.test.sh 13391
tests/fm-watch-triage-waits.test.sh 1196801
tests/fm-watch-triage.test.sh 593600
tests/fm-watch-wedge-cap.test.sh 488040
tests/fm-watch-wedge-cap-live.test.sh 654
tests/fm-watcher-lock.test.sh 152739
tests/fm-worker-account-live-e2e.test.sh 4346
tests/fm-worker-account.test.sh 136656
tests/fm-worktree-guard.test.sh 4194
EOF
}

# The portable-serial scripts with no measured hint, one per line. These fall
# back to PORTABLE_SERIAL_DEFAULT_WEIGHT_MS, so they are balanced on a guess
# rather than on evidence; the coverage guard bounds how many there may be.
portable_serial_unhinted() {
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-unhinted.XXXXXX") || return 1
  portable_serial_weight_hints | awk 'NF { print $1 }' | LC_ALL=C sort -u >"$tmp/hinted"
  list_portable_serial | LC_ALL=C sort -u >"$tmp/serial"
  LC_ALL=C comm -23 "$tmp/serial" "$tmp/hinted"
  rm -rf "$tmp"
}

portable_parallel_weight_for() {
  local want=$1 ms
  ms=$(portable_parallel_weight_hints | awk -v want="$want" '$1 == want { print $2; exit }')
  if [ -n "$ms" ]; then
    printf '%s\n' "$ms"
    return 0
  fi
  portable_serial_weight_for "$want"
}

portable_serial_weight_for() {
  local want=$1 path ms
  while read -r path ms; do
    if [ "$path" = "$want" ]; then
      printf '%s\n' "$ms"
      return 0
    fi
  done < <(portable_serial_weight_hints)
  printf '%s\n' "$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS"
}

# Derives the per-script hang tripwire from the hint table itself, at
# PORTABLE_SERIAL_TIMEOUT_MULTIPLIER times the slowest measured hint, so
# raising --per-script-timeout-secs in ci.yml is never a separate step a
# hint-table refresh can forget and silently lose margin on
# (docs/fm-test-portable-shards.md "Timeouts"). Only the hint table is
# consulted, not PORTABLE_SERIAL_DEFAULT_WEIGHT_MS, since an unhinted script's
# guessed weight must never shrink the tripwire below what measured scripts need.
portable_serial_max_hint_ms() {
  portable_serial_weight_hints | awk '{ if ($2 > m) m = $2 } END { print m + 0 }'
}

portable_serial_default_timeout_secs() {
  local max_ms limit clamp=0
  if [ -n "${CI:-}" ] || [ -n "${GITHUB_ACTIONS:-}" ]; then
    clamp=1
  fi
  max_ms=$(portable_serial_max_hint_ms)
  [ "$max_ms" -gt 0 ] || max_ms=$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS
  limit=$((PORTABLE_SERIAL_JOB_TIMEOUT_SECS - PORTABLE_SERIAL_JOB_RESERVE_SECS))
  awk -v ms="$max_ms" -v mult="$PORTABLE_SERIAL_TIMEOUT_MULTIPLIER" -v limit="$limit" -v clamp="$clamp" \
    'BEGIN {
      secs = (ms * mult) / 1000
      secs = (secs == int(secs)) ? int(secs) : int(secs) + 1
      if (clamp == 1 && limit > 0 && secs > limit) secs = limit
      printf "%d\n", secs
    }'
}

# Longest-processing-time assignment of the serial remainder to
# PORTABLE_SERIAL_SHARDS bins, printing "<shard>\t<script>" for every script.
# Deterministic: candidates are ordered by hint descending then path, and ties
# between equally loaded bins always take the lowest bin index.
portable_serial_assignments() {
  local ms script i best best_load
  local -a loads=()
  i=1
  while [ "$i" -le "$PORTABLE_SERIAL_SHARDS" ]; do
    loads[i]=0
    i=$((i + 1))
  done
  while IFS=$'\t' read -r ms script; do
    [ -n "$script" ] || continue
    best=1
    best_load=${loads[1]}
    i=2
    while [ "$i" -le "$PORTABLE_SERIAL_SHARDS" ]; do
      if [ "${loads[i]}" -lt "$best_load" ]; then
        best_load=${loads[i]}
        best=$i
      fi
      i=$((i + 1))
    done
    loads[best]=$((best_load + ms))
    printf '%s\t%s\n' "$best" "$script"
  done < <(
    while IFS= read -r script; do
      [ -n "$script" ] || continue
      printf '%s\t%s\n' "$(portable_serial_weight_for "$script")" "$script"
    done < <(list_portable_serial) | LC_ALL=C sort -t$'\t' -k1,1nr -k2,2
  )
}

# Parse "<k>of<n>" from a portable-serial shard lane and echo <k>, refusing when
# <n> disagrees with this script's configured count so a CI matrix built for a
# different shard count fails loudly instead of dropping tests.
portable_serial_shard_index() {
  local lane=$1 spec index count
  spec=${lane#portable-serial-}
  index=${spec%%of*}
  count=${spec#*of}
  case "$spec" in
    *of*) ;;
    *) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  case "$index" in
    ''|*[!0-9]*) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  case "$count" in
    ''|*[!0-9]*) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  if [ "$count" -ne "$PORTABLE_SERIAL_SHARDS" ]; then
    die "lane '$lane' asks for $count portable serial shards but this runner is configured for $PORTABLE_SERIAL_SHARDS (see --list-lanes)"
  fi
  if [ "$index" -lt 1 ] || [ "$index" -gt "$PORTABLE_SERIAL_SHARDS" ]; then
    die "lane '$lane' shard index is outside 1..$PORTABLE_SERIAL_SHARDS (see --list-lanes)"
  fi
  printf '%s\n' "$index"
}

select_proven_isolated() {
  local s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    add_script "$s"
  done < <(list_proven_isolated)
}

select_lane() {
  local want=$1 s shard idx found=0
  case "$want" in
    portable-parallel-1)
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        add_script "$s"
        found=1
      done < <(list_portable_parallel_1)
      ;;
    portable-parallel-2)
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        add_script "$s"
        found=1
      done < <(list_portable_parallel_2)
      ;;
    portable-serial)
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        add_script "$s"
        found=1
      done < <(list_portable_serial)
      ;;
    portable-serial-*)
      # One separate-runner shard of the same remainder, still serial in itself.
      shard=$(portable_serial_shard_index "$want")
      while IFS=$'\t' read -r idx s; do
        [ -n "$s" ] || continue
        if [ "$idx" = "$shard" ]; then
          add_script "$s"
          found=1
        fi
      done < <(portable_serial_assignments)
      ;;
    real-herdr-gated)
      select_family real-herdr-gated
      found=1
      ;;
    *)
      die "unknown lane '$want' (see --list-lanes)"
      ;;
  esac
  [ "$found" -eq 1 ] || die "lane '$want' selected no tests"
}

run_coverage_guard() {
  local tmp missing extra a b shard unhinted serial_total serial_ms serial_max_ms=0
  local p1_ms p1_unhinted p2_ms p2_unhinted parallel_max_ms parallel_imbalance_ms
  local -a saved_scripts=()
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-coverage.XXXXXX")

  all_repo_tests | LC_ALL=C sort -u >"$tmp/all"
  list_proven_isolated | LC_ALL=C sort -u >"$tmp/proven"
  list_portable_parallel_1 | LC_ALL=C sort -u >"$tmp/s1"
  list_portable_parallel_2 | LC_ALL=C sort -u >"$tmp/s2"

  cat "$tmp/s1" "$tmp/s2" | LC_ALL=C sort | uniq -d >"$tmp/shard_dups"
  if [ -s "$tmp/shard_dups" ]; then
    log "coverage guard: portable parallel shards share scripts:"
    cat "$tmp/shard_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  cat "$tmp/s1" "$tmp/s2" | LC_ALL=C sort -u >"$tmp/shards_union"
  missing=$(LC_ALL=C comm -23 "$tmp/proven" "$tmp/shards_union" || true)
  extra=$(LC_ALL=C comm -13 "$tmp/proven" "$tmp/shards_union" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: portable shards must equal the proven-isolated set"
    [ -z "$missing" ] || { log "missing from shards:"; printf '%s\n' "$missing" >&2; }
    [ -z "$extra" ] || { log "extra beyond proven:"; printf '%s\n' "$extra" >&2; }
    rm -rf "$tmp"
    return 1
  fi

  # Serial (whole lane and each CI shard) + Herdr lane listings without
  # disturbing a caller's selection. Computing the assignments once and slicing
  # them per shard avoids re-deriving the whole lane PORTABLE_SERIAL_SHARDS
  # times, which made this guard the dominant cost of every coverage check.
  saved_scripts=("${SCRIPTS[@]+"${SCRIPTS[@]}"}")
  portable_serial_assignments >"$tmp/serial_assignments"
  portable_serial_weight_hints >"$tmp/serial_hints"
  awk -F'\t' 'NF { print $2 }' "$tmp/serial_assignments" | LC_ALL=C sort -u >"$tmp/serial"
  : >"$tmp/serial_shards_raw"
  shard=1
  while [ "$shard" -le "$PORTABLE_SERIAL_SHARDS" ]; do
    awk -F'\t' -v want="$shard" '$1 == want { print $2 }' \
      "$tmp/serial_assignments" >"$tmp/shard_scripts"
    if [ ! -s "$tmp/shard_scripts" ]; then
      log "coverage guard: portable serial shard $shard of $PORTABLE_SERIAL_SHARDS is empty"
      SCRIPTS=("${saved_scripts[@]+"${saved_scripts[@]}"}")
      rm -rf "$tmp"
      return 1
    fi
    cat "$tmp/shard_scripts" >>"$tmp/serial_shards_raw"
    serial_ms=$(awk -v fallback="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" '
      NR == FNR { if (NF) { hint[$1] = $2 }; next }
      NF { total += ($1 in hint) ? hint[$1] : fallback }
      END { printf "%d\n", total + 0 }
    ' "$tmp/serial_hints" "$tmp/shard_scripts")
    [ "$serial_ms" -le "$serial_max_ms" ] || serial_max_ms=$serial_ms
    shard=$((shard + 1))
  done
  SCRIPTS=()
  select_family real-herdr-gated
  printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" | LC_ALL=C sort -u >"$tmp/herdr"
  SCRIPTS=("${saved_scripts[@]+"${saved_scripts[@]}"}")

  # Every serial script runs in exactly one CI shard: no duplicate work across
  # runners, and no script silently left out of the required lane.
  LC_ALL=C sort "$tmp/serial_shards_raw" | uniq -d >"$tmp/serial_shard_dups"
  if [ -s "$tmp/serial_shard_dups" ]; then
    log "coverage guard: portable serial shards share scripts:"
    cat "$tmp/serial_shard_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  LC_ALL=C sort -u "$tmp/serial_shards_raw" >"$tmp/serial_shards"
  missing=$(LC_ALL=C comm -23 "$tmp/serial" "$tmp/serial_shards" || true)
  extra=$(LC_ALL=C comm -13 "$tmp/serial" "$tmp/serial_shards" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: portable serial shards must equal the portable serial lane"
    [ -z "$missing" ] || { log "missing from serial shards:"; printf '%s\n' "$missing" >&2; }
    [ -z "$extra" ] || { log "extra beyond serial lane:"; printf '%s\n' "$extra" >&2; }
    rm -rf "$tmp"
    return 1
  fi

  for pair in "shards_union:serial" "shards_union:herdr" "serial:herdr"; do
    a=${pair%%:*}
    b=${pair#*:}
    LC_ALL=C comm -12 "$tmp/$a" "$tmp/$b" >"$tmp/overlap"
    if [ -s "$tmp/overlap" ]; then
      log "coverage guard: overlap between $a and $b:"
      cat "$tmp/overlap" >&2
      rm -rf "$tmp"
      return 1
    fi
  done

  cat "$tmp/shards_union" "$tmp/serial" "$tmp/herdr" | LC_ALL=C sort >"$tmp/union_raw"
  uniq -d "$tmp/union_raw" >"$tmp/union_dups"
  if [ -s "$tmp/union_dups" ]; then
    log "coverage guard: duplicate scripts across lanes:"
    cat "$tmp/union_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  LC_ALL=C sort -u "$tmp/union_raw" >"$tmp/union"
  missing=$(LC_ALL=C comm -23 "$tmp/all" "$tmp/union" || true)
  extra=$(LC_ALL=C comm -13 "$tmp/all" "$tmp/union" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: union of portable shards + portable serial + Herdr must equal tests/*.test.sh"
    [ -z "$missing" ] || { log "missing from union:"; printf '%s\n' "$missing" >&2; }
    [ -z "$extra" ] || { log "extra beyond inventory:"; printf '%s\n' "$extra" >&2; }
    rm -rf "$tmp"
    return 1
  fi

  # Hint drift is what makes a balanced-looking partition run unbalanced: the
  # shards are packed from hints, so every unmeasured script is balanced on a
  # guess and enough of them let one shard reach its CI job cap while another
  # runner sits idle. Bound the unmeasured share here rather than waiting for a
  # shard to time out.
  portable_serial_unhinted >"$tmp/unhinted"
  unhinted=$(wc -l <"$tmp/unhinted" | tr -d ' ')
  serial_total=$(wc -l <"$tmp/serial" | tr -d ' ')
  if [ "$serial_total" -gt 0 ] &&
    [ "$((unhinted * 100))" -gt "$((serial_total * PORTABLE_SERIAL_MAX_UNHINTED_PERCENT))" ]; then
    log "coverage guard: $unhinted of $serial_total portable serial scripts have no measured duration hint (max ${PORTABLE_SERIAL_MAX_UNHINTED_PERCENT}%)"
    log "refresh the hints from a green run's timing artifacts: docs/fm-test-portable-shards.md"
    cat "$tmp/unhinted" >&2
    rm -rf "$tmp"
    return 1
  fi

  if [ "$serial_max_ms" -gt "$PORTABLE_SERIAL_MAX_WEIGHT_MS" ]; then
    log "coverage guard: largest portable serial shard packs ${serial_max_ms}ms above the ${PORTABLE_SERIAL_MAX_WEIGHT_MS}ms target"
    log "refresh CI hints and rebalance or add shards; do not raise the job timeout: docs/fm-test-portable-shards.md"
    rm -rf "$tmp"
    return 1
  fi

  if [ -x "$ROOT/bin/fm-test-isolation-proof.sh" ]; then
    "$ROOT/bin/fm-test-isolation-proof.sh" --list | LC_ALL=C sort -u >"$tmp/proof_list"
    if ! cmp -s "$tmp/proven" "$tmp/proof_list"; then
      log "coverage guard: embedded proven-isolated set diverges from bin/fm-test-isolation-proof.sh --list"
      LC_ALL=C comm -3 "$tmp/proven" "$tmp/proof_list" >&2 || true
      rm -rf "$tmp"
      return 1
    fi
  fi

  # Keep these estimates derived from the membership and hint owners; see the
  # header for the distinction between packed weights and measured job time.
  read -r p1_ms p1_unhinted <<<"$(list_portable_parallel_1 | portable_parallel_lane_weight)"
  read -r p2_ms p2_unhinted <<<"$(list_portable_parallel_2 | portable_parallel_lane_weight)"
  parallel_max_ms=$p1_ms
  [ "$p2_ms" -le "$parallel_max_ms" ] || parallel_max_ms=$p2_ms
  parallel_imbalance_ms=$((p1_ms - p2_ms))
  [ "$parallel_imbalance_ms" -ge 0 ] || parallel_imbalance_ms=$((-parallel_imbalance_ms))

  printf 'FM_TEST_COVERAGE ok total=%s parallel=%s parallel_max_ms=%s parallel_imbalance_ms=%s parallel_unhinted=%s serial=%s serial_shards=%s serial_unhinted=%s serial_max_ms=%s serial_budget_ms=%s portable_serial_timeout_secs=%s portable_serial_reserve_secs=%s herdr=%s\n' \
    "$(wc -l <"$tmp/all" | tr -d ' ')" \
    "$(wc -l <"$tmp/shards_union" | tr -d ' ')" \
    "$parallel_max_ms" \
    "$parallel_imbalance_ms" \
    "$((p1_unhinted + p2_unhinted))" \
    "$(wc -l <"$tmp/serial" | tr -d ' ')" \
    "$PORTABLE_SERIAL_SHARDS" \
    "$unhinted" \
    "$serial_max_ms" \
    "$PORTABLE_SERIAL_MAX_WEIGHT_MS" \
    "$(portable_serial_default_timeout_secs)" \
    "$PORTABLE_SERIAL_JOB_RESERVE_SECS" \
    "$(wc -l <"$tmp/herdr" | tr -d ' ')"
  rm -rf "$tmp"
  return 0
}

aggregate_timing_json() {
  local out=$1
  shift
  [ "$#" -gt 0 ] || die "--aggregate-json requires at least one input timing JSON"
  command -v python3 >/dev/null 2>&1 || die "--aggregate-json requires python3"
  python3 - "$out" "$@" <<'PY'
import json, sys
from pathlib import Path

out = Path(sys.argv[1])
inputs = [Path(p) for p in sys.argv[2:]]
lanes = []
all_scripts = []
failed = 0
skipped = 0
total = 0
wall_ms = 0
for path in inputs:
    doc = json.loads(path.read_text(encoding="utf-8"))
    summary = doc.get("summary") or {}
    lane = {
        "path": str(path),
        "run_id": doc.get("run_id"),
        "selection": doc.get("selection"),
        "started_at": doc.get("started_at"),
        "finished_at": doc.get("finished_at"),
        "summary": summary,
    }
    lanes.append(lane)
    total += int(summary.get("total") or 0)
    failed += int(summary.get("failed") or 0)
    skipped += int(summary.get("skipped_gate") or 0)
    wall_ms = max(wall_ms, int(summary.get("duration_ms") or 0))
    for s in doc.get("scripts") or []:
        row = dict(s)
        row["lane_selection"] = doc.get("selection")
        row["lane_run_id"] = doc.get("run_id")
        all_scripts.append(row)

all_scripts.sort(key=lambda s: (-int(s.get("duration_ms") or 0), s.get("path") or ""))
agg = {
    "kind": "aggregate",
    "lanes": lanes,
    "summary": {
        "lanes": len(lanes),
        "total": total,
        "failed": failed,
        "skipped_gate": skipped,
        "critical_path_duration_ms": wall_ms,
    },
    "scripts": all_scripts,
    "slowest": all_scripts[:15],
}
out.parent.mkdir(parents=True, exist_ok=True)
out.write_text(json.dumps(agg, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print(f"FM_TEST_AGGREGATE lanes={len(lanes)} total={total} failed={failed} skipped_gate={skipped} critical_path_duration_ms={wall_ms}")
PY
}

# Refuses only when a hinted portable-serial script's measured duration
# exceeds its hint by more than PORTABLE_SERIAL_HINT_DRIFT_MULTIPLIER and by at
# least PORTABLE_SERIAL_HINT_DRIFT_FLOOR_MS on two consecutive runs (via
# --hint-drift-history); a single drifting run is logged as a warning, not a
# failure, since shared-runner noise can swing one run past the margin without
# the hint actually being stale. --check-coverage only proves the partition is
# complete, not that the balance hints are still honest; this is the check
# that catches a hint that stays wrong run after run
# (docs/fm-test-portable-shards.md "Coverage guard").
check_hint_drift() {
  [ "$#" -gt 0 ] || die "--check-hint-drift requires at least one input timing JSON"
  command -v python3 >/dev/null 2>&1 || die "--check-hint-drift requires python3"
  local hints_tmp rc
  hints_tmp=$(mktemp "${TMPDIR:-/tmp}/fm-test-hints.XXXXXX") || die "--check-hint-drift: could not create temp file"
  portable_serial_weight_hints >"$hints_tmp"
  python3 - "$hints_tmp" "$PORTABLE_SERIAL_HINT_DRIFT_MULTIPLIER" "$PORTABLE_SERIAL_HINT_DRIFT_FLOOR_MS" "$HINT_DRIFT_HISTORY" "$@" <<'PY'
import json
import sys
from pathlib import Path

hints_path = Path(sys.argv[1])
multiplier = float(sys.argv[2])
floor_ms = int(sys.argv[3])
history_path = Path(sys.argv[4]) if sys.argv[4] else None
inputs = [Path(p) for p in sys.argv[5:]]

hints = {}
for line in hints_path.read_text(encoding="utf-8").splitlines():
    line = line.strip()
    if not line:
        continue
    path, ms = line.rsplit(None, 1)
    hints[path] = int(ms)

# Slowest measured duration per script across every input file given, the same
# "slowest of several runs" honesty rule the hint table itself is built on.
measured = {}
for p in inputs:
    doc = json.loads(p.read_text(encoding="utf-8"))
    for s in doc.get("scripts") or []:
        path = s.get("path")
        if path is None:
            continue
        ms = int(s.get("duration_ms") or 0)
        if ms > measured.get(path, -1):
            measured[path] = ms

checked = 0
drift = {}
for path, hint_ms in hints.items():
    if path not in measured:
        continue
    checked += 1
    m = measured[path]
    if hint_ms > 0 and m > hint_ms * multiplier and (m - hint_ms) >= floor_ms:
        drift[path] = m / hint_ms

prior_drift = {}
if history_path is not None and history_path.exists():
    try:
        prior_drift = json.loads(history_path.read_text(encoding="utf-8")).get("drift", {})
    except (json.JSONDecodeError, OSError):
        prior_drift = {}

confirmed = sorted(p for p in drift if p in prior_drift)
warned_only = sorted(p for p in drift if p not in prior_drift)

if warned_only:
    print(
        f"::warning::fm-test-run: hint drift: measured duration exceeded hint by "
        f"more than {multiplier:g}x and by at least {floor_ms}ms on this run only for {len(warned_only)} "
        "script(s); will refuse only if this recurs on the next run:",
        file=sys.stderr,
    )
    for path in warned_only:
        print(f"  {path}: hint={hints[path]}ms measured={measured[path]}ms ratio={drift[path]:.2f}x", file=sys.stderr)

if history_path is not None:
    history_path.parent.mkdir(parents=True, exist_ok=True)
    history_path.write_text(json.dumps({"drift": drift}, sort_keys=True) + "\n", encoding="utf-8")

if confirmed:
    print(
        f"fm-test-run: hint drift: measured duration exceeded hint by more than "
        f"{multiplier:g}x and by at least {floor_ms}ms on two consecutive runs for {len(confirmed)} script(s):",
        file=sys.stderr,
    )
    for path in confirmed:
        print(f"  {path}: hint={hints[path]}ms measured={measured[path]}ms ratio={drift[path]:.2f}x", file=sys.stderr)
    print("fm-test-run: refresh the hints: docs/fm-test-portable-shards.md", file=sys.stderr)
    sys.exit(1)

print(f"FM_TEST_HINT_DRIFT ok checked={checked} confirmed=0 warned={len(warned_only)}")
PY
  rc=$?
  rm -f "$hints_tmp"
  return "$rc"
}

all_repo_tests() {
  # Deterministic lexical order (same as bash glob expansion under LC_ALL=C).
  local f
  # shellcheck disable=SC2035
  for f in tests/*.test.sh; do
    [ -f "$f" ] || continue
    printf '%s\n' "$f"
  done | LC_ALL=C sort
}

normalize_script_path() {
  local p=$1
  case "$p" in
    /*) printf '%s\n' "$p" ;;
    tests/*|./tests/*)
      p=${p#./}
      printf '%s\n' "$p"
      ;;
    *.test.sh)
      if [ -f "tests/$p" ]; then
        printf 'tests/%s\n' "$p"
      else
        printf '%s\n' "$p"
      fi
      ;;
    *)
      printf '%s\n' "$p"
      ;;
  esac
}

# Append unique relative-or-absolute script paths to SCRIPTS.
add_script() {
  local p existing
  p=$(normalize_script_path "$1")
  for existing in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    [ "$existing" = "$p" ] && return 0
  done
  SCRIPTS+=("$p")
}

select_all() {
  local s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    add_script "$s"
  done < <(all_repo_tests)
}

select_family() {
  local want=$1 s base fam found=0
  [ -n "$want" ] || die "--family requires a name"
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    base=$(basename "$s")
    fam=$(family_for_basename "$base")
    if [ "$fam" = "$want" ]; then
      add_script "$s"
      found=1
    fi
  done < <(all_repo_tests)
  [ "$found" -eq 1 ] || die "no tests mapped to family '$want'"
}

# Literal references select scripts, never the referencing script's family.
# Test comments remain conservative evidence (fixtures often declare readers
# there); production-shell comments are removed by the dependency index below.
scripts_for_test_reference() {  # <needle>...
  local s needle found=0
  local -a needles=()
  for needle in "$@"; do needles+=(-e "$needle"); done
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    if grep -Fq "${needles[@]}" "$s"; then
      printf '__script__:%s\n' "$(basename "$s")"
      found=1
    fi
  done < <(all_repo_tests)
  [ "$found" -eq 1 ]
}

# Build once when changed executable/helper paths need reference discovery.
# Curated mappings add integration coverage; they never terminate this walk.
# Ambiguous references remain conservative, including quoted/generated commands.
build_reference_index() {
  python3 - "$@" <<'PYREF'
from collections import defaultdict, deque
from pathlib import Path
import re
import shlex
import sys

NAME_RE = re.compile(r"[\w.+-]+\.(?:sh|py|pl|jq|mjs|js|ts)\b")


def shell_code(text, keep_heredocs=True):
    # Retain heredoc payload verbatim: it can generate another executable.
    # Prompt renderers emit heredoc prose, not commands, so they drop it.
    # Strip only comments outside quotes, preserving literal/parameter #.
    quote = None
    escaped = False
    heredocs = deque()
    result = []
    for line in text.splitlines(keepends=True):
        if heredocs:
            delimiter, strip_tabs = heredocs[0]
            if keep_heredocs or re.search(r"(?<!\\)(?:\$\(|`)", line):
                result.append(line)
            if (line.lstrip("\t") if strip_tabs else line).rstrip("\r\n") == delimiter:
                heredocs.popleft()
            continue
        code = []
        for i, char in enumerate(line):
            if escaped:
                code.append(char)
                escaped = False
            elif char == "\\" and quote != "'":
                code.append(char)
                escaped = True
            elif char in ("'", '"'):
                if quote is None:
                    quote = char
                elif quote == char:
                    quote = None
                code.append(char)
            elif char == "#" and quote is None and (i == 0 or line[i-1].isspace() or line[i-1] in ";|&()"):
                code.append("\n")
                break
            else:
                code.append(char)
        code = "".join(code)
        result.append(code)
        for match in re.finditer(r"(?<!<)<<(-?)(?!<)\s*(?:'([^']+)'|\"([^\"]+)\"|([A-Za-z_][\w]*))", code):
            heredocs.append((next(group for group in match.groups()[1:] if group), bool(match[1])))
    return "".join(result)


def shell_executable_names(text):
    # A filename in ordinary prose is not an executed dependency. Keep names
    # from command lines (source/./bash/exec/...), command-position scripts,
    # and assignments whose value is a script path later run; drop prose.
    names = []
    declarations = ("local", "declare", "readonly", "export", "typeset")
    control_words = ("if", "then", "elif", "else", "while", "until", "do", "!", "time")
    exec_words = (".", "source", "exec", "bash", "sh", "zsh", "dash", "env",
                  "command", "eval", "python", "python3", "node", "perl",
                  "ruby", "timeout", "nohup", "setsid", "xargs")
    for line in text.replace("\\\n", " ").splitlines():
        stripped = line.strip()
        if not stripped or not NAME_RE.search(line):
            continue
        try:
            lexer = shlex.shlex(line, posix=True, punctuation_chars=True)
            lexer.whitespace_split = True
            lexer.commenters = ""
            tokens = list(lexer)
        except ValueError:
            tokens = []
        expect_command = True
        command_payload = False
        for token in tokens:
            if token in declarations:
                expect_command = False
                continue
            if re.match(r"^[A-Za-z_]\w*=", token):
                value = token.split("=", 1)[1]
                if re.search(r"[\w.+-]+\.(?:sh|py|pl|jq|mjs|js|ts)[\"'}]?$", value):
                    names.extend(NAME_RE.findall(value))
                continue
            if token in control_words or (
                token and all(char in "();<>|&{}" for char in token)
            ):
                expect_command = True
                continue
            if expect_command:
                if token in exec_words:
                    command_payload = True
                if NAME_RE.fullmatch(Path(token).name):
                    names.extend(NAME_RE.findall(token))
                expect_command = False
        if command_payload or "`" in line or "$(" in line:
            names.extend(NAME_RE.findall(line))
    return names


files = sorted({p for directory in ("bin", "tests")
                for p in Path(directory).rglob("*")
                if p.is_file() and p.suffix in (".sh", ".py", ".pl", ".jq", ".mjs", ".js", ".ts")})
by_name = defaultdict(list)
for path in files:
    by_name[path.name].append(str(path))
for changed in sys.argv[1:]:
    if changed.startswith(("bin/", "tests/")) and changed not in by_name[Path(changed).name]:
        by_name[Path(changed).name].append(changed)
consumers = defaultdict(set)
executable_consumers = defaultdict(set)
# The runner's own contract suite.
RUNNER_CONTRACT_SUITE = (
    "tests/fm-test-run.test.sh",
)
for path in files:
    text = path.read_text(errors="replace")
    if path.suffix == ".sh" and not path.name.endswith(".test.sh"):
        text = shell_code(text, keep_heredocs=str(path) not in (
            "bin/fm-brief.sh", "bin/fm-branch-prompt.sh", "bin/fm-supervision-instructions.sh"))
    if str(path) in ("bin/fm-test-run.sh", "bin/fm-test-isolation-proof.sh") + RUNNER_CONTRACT_SUITE:
        # These drivers' candidate lists are metadata, like the --list calls
        # in the contract suite. Keep runtime paths/commands, and account for
        # real nested subject invocations at the calling suite rather than
        # becoming a literal-reference consumer.
        names = re.findall(r"\$\{?ROOT\}?/(?:bin|tests)/([\w.+-]+)", text)
        if str(path).startswith("bin/"):
            names.extend(re.findall(r"\$\{?\w+\}?/(?:[\w.+${}-]+/)*([\w.+-]+\.(?:sh|py|pl|jq|mjs|js|ts))\b", text))
            for line in text.replace("\\\n", " ").splitlines():
                if re.search(r"(?:^|[\s;&|])(?:exec|source|bash|sh|env|command|eval|python3?|node|perl|\.)\s|(?:^|[\s;])\w+=", line):
                    names.extend(re.findall(r"[\w.+-]+\.(?:sh|py|pl|jq|mjs|js|ts)\b", line))
        if str(path) in RUNNER_CONTRACT_SUITE:
            for line in shell_code(text).replace("\\\n", " ").splitlines():
                if re.search(r"(?:^|[\s;&|])(?:source|bash|\.)\s", line):
                    names.extend(re.findall(r"[\w.+-]+\.(?:sh|py|pl|jq|mjs|js|ts)\b", line))
                if not re.search(r"\$\{?RUNNER\}?", line):
                    continue
                try:
                    tokens = shlex.split(line, comments=False)
                except ValueError:
                    tokens = []
                if any(token in ("--list", "--list-scheduled", "--list-families", "--list-lanes", "--check-coverage") for token in tokens):
                    continue
                names.extend(re.findall(r"tests/([\w.+-]+\.test\.sh)", line))
    else:
        if str(path).startswith("bin/") and path.suffix == ".sh":
            names = shell_executable_names(text)
        else:
            # Test files keep literal references, including a fixture's
            # comment naming the reader it stands in for.
            names = NAME_RE.findall(text)
    executable_names = set(
        names if str(path).startswith("bin/") and path.suffix == ".sh"
        else shell_executable_names(
            text if path.suffix != ".sh" else shell_code(text, keep_heredocs=False)
        )
    )
    for name in set(names):
        for dependency in by_name.get(name, ()):
            if dependency == str(path):
                continue
            consumers[dependency].add(str(path))
            if name in executable_names:
                executable_consumers[dependency].add(str(path))


def shared_pass_through(node):
    # Shared libraries and the universal test harness define helpers that may
    # name a changed leaf. Following their importers to a fixed point turns any
    # leaf mention into whole-suite fan-out, so the walk stops at these nodes.
    # A change to the shared file itself still selects its direct readers.
    path = Path(node)
    if path.parent == Path("tests"):
        name = path.name
        return name in ("lib.sh", "fixtures.sh") or name.endswith(
            ("-helpers.sh", "-fixture.sh")
        )
    if path.parent == Path("bin"):
        return path.name.endswith("-lib.sh")
    return False


# A command consumed from more than one place is shared infrastructure, not a
# leaf: walking its callers turns a leaf mention into whole-suite fan-out.
HUB_FANIN = 3
# A thin hub's suites directly drive the path to the leaf. A wider hub's suites
# each cover one mode, so they are left to the curated map and full CI.
HUB_THIN_READERS = 3


def direct_test_readers(node):
    return sorted(
        reader for reader in executable_consumers[node]
        if reader.startswith("tests/") and reader.endswith(".test.sh")
    )


def walk_reference(dependency, emit_fat_hubs):
    queue = deque([dependency])
    queued = {dependency}
    printed = set()
    executable_printed = set()
    fallback = set()
    while queue:
        source = queue.popleft()
        for consumer in sorted(consumers[source]):
            if consumer.startswith("tests/") and consumer.endswith(".test.sh"):
                executable = consumer in executable_consumers[source]
                if source.startswith("tests/") and source.endswith(".test.sh") \
                        and not executable:
                    continue
                if consumer not in printed:
                    print(dependency + "\t__script__:" + Path(consumer).name)
                    printed.add(consumer)
                # A suite is a terminal reader unless it actually executes the
                # other suite as a wrapper; a comment or fixture mention is not
                # a reason to fan out through it.
                if executable:
                    executable_printed.add(consumer)
                    if consumer not in queued:
                        queued.add(consumer)
                        queue.append(consumer)
                continue
            if consumer in queued:
                continue
            if shared_pass_through(consumer):
                # A leaf mention inside a shared library or test harness is a
                # definition site, not proof that every importer executes it.
                continue
            if len(consumers[consumer]) >= HUB_FANIN:
                # A command invoked from more than one place is shared; walking
                # its callers fans a single leaf out into the whole suite.
                readers = direct_test_readers(consumer)
                if emit_fat_hubs or len(readers) <= HUB_THIN_READERS:
                    for reader in readers:
                        if reader not in printed:
                            print(dependency + "\t__script__:" + Path(reader).name)
                            printed.add(reader)
                        executable_printed.add(reader)
                        if reader not in queued:
                            queued.add(reader)
                            queue.append(reader)
                else:
                    fallback.update(readers)
                continue
            queued.add(consumer)
            queue.append(consumer)
    return printed, fallback, executable_printed


for dependency in sorted(set(sys.argv[1:])):
    printed, fallback, executable_printed = walk_reference(dependency, False)
    if not executable_printed and fallback:
        walk_reference(dependency, True)
PYREF
}

scripts_for_path_reference() {
  local path=$1
  awk -F '\t' -v path="$path" '$1 == path { print $2; found=1 } END { exit !found }' \
    <<<"$REFERENCE_INDEX"
}

# bin/ scripts other than <needle> itself that name <needle>.
bin_consumers_of() {
  local needle=$1 b
  for b in bin/*.sh bin/backends/*.sh; do
    [ -f "$b" ] || continue
    [ "$(basename "$b")" = "$needle" ] || ! grep -Fq "$needle" "$b" || printf '%s\n' "$b"
  done
}

# The base runner's broad coverage for a source the reference walk cannot map:
# its literal direct test readers plus the curated families of the bin scripts
# that consume it. Used only when the pruned walk would otherwise leave an
# existing tracked source with no reader at all.
broad_family_fallback() {
  local path=$1 needle out consumer
  needle=$(basename "$path")
  if out=$(scripts_for_test_reference "$needle"); then
    printf '%s\n' "$out"
  fi
  BIN_FALLBACK_DEPTH=${BIN_FALLBACK_DEPTH:-0}
  [ "$BIN_FALLBACK_DEPTH" -lt 2 ] || return 0
  BIN_FALLBACK_DEPTH=$((BIN_FALLBACK_DEPTH + 1))
  while IFS= read -r consumer; do
    [ -n "$consumer" ] || continue
    [ "$consumer" = "$path" ] && continue
    out=$(families_for_changed_path "$consumer" | grep -v '^__unmapped__:' || true)
    [ -n "$out" ] && printf '%s\n' "$out"
  done < <(bin_consumers_of "$needle")
  BIN_FALLBACK_DEPTH=$((BIN_FALLBACK_DEPTH - 1))
}

# An existing tracked source must never fail closed because the pruned walk has
# no reader left for it; fall back to the broad mapping with one diagnostic.
# An untracked new source or a deleted path keeps the previous behavior.
reference_or_broad_fallback() {
  local path=$1 out
  if scripts_for_path_reference "$path"; then
    return 0
  fi
  [ -f "$path" ] || return 0
  if git -C "$ROOT" ls-files --error-unmatch -- "$path" >/dev/null 2>&1; then
    [ "${BIN_FALLBACK_DEPTH:-0}" -gt 0 ] \
      || printf 'broad fallback: %s\n' "$path" >&2
    out=$(broad_family_fallback "$path")
    if [ -n "$out" ]; then
      printf '%s\n' "$out"
    else
      # A tracked source with no fallback reader still fails closed.
      printf '%s\n' "__unmapped__:$path"
    fi
  else
    # A new untracked source still fails closed: no reader can be inferred.
    printf '%s\n' "__unmapped__:$path"
  fi
  return 0
}

# Documentation has explicit contract owners and literal repository readers.
# Do not treat a fixture's mention of a skill or a copied supervisor contract as
# evidence for its entire runtime family. Dynamic skill/reference readers are
# listed by the curated map below.
scripts_for_document_readers() {
  python3 - "$1" <<'PYDOC'
from pathlib import Path
import re
import sys
path = re.escape(sys.argv[1])
for test in sorted(Path("tests").glob("*.test.sh")):
    if re.search(r"(?:\$\{?ROOT\}?/|\.\./)" + path + r"(?:[\s\"'`]|$)", test.read_text()):
        print("__script__:" + test.name)
PYDOC
}

# Conservative path → family map. Over-selects rather than under-selects.
# Unknown paths fail closed rather than substituting --all.
families_for_changed_path() {
  local path=$1 fixture_ref capture_ref
  case "$path" in
    bin/fm-remote*|bin/fm-secondmate*)
      printf '%s\n' "__script__:fm-remote-inherit-generation.test.sh"
      ;;
  esac
  case "$path" in
    tests/fm-backend-herdr-eventwait.test.py)
      printf '%s\n' real-herdr-gated
      printf '%s\n' backend-dispatch
      ;;
    tests/fm-teardown-browsers.test.sh)
      printf '%s\n' __script__:fm-teardown-browsers.test.sh
      ;;
    tests/fm-crew-state-lib.sh)
      # Shared harness sourced by both crew-state test files; a change to it
      # must re-run both suites.
      printf '%s\n' "__script__:fm-crew-state.test.sh"
      printf '%s\n' "__script__:fm-crew-state-ci.test.sh"
      ;;
    tests/fm-watch-triage-lib.sh)
      # Shared cases sourced by both watch-triage test files, which each run
      # part of them; a change to it must re-run both.
      printf '%s\n' "__script__:fm-watch-triage.test.sh"
      printf '%s\n' "__script__:fm-watch-triage-waits.test.sh"
      ;;
    tests/fm-remote-secondmate-lifecycle-lib.sh)
      # Shared fixture sourced by the three remote lifecycle test files, which
      # each run one stretch of the lifecycle; a change to it must re-run all.
      printf '%s\n' "__script__:fm-remote-secondmate-lifecycle-e2e.test.sh"
      printf '%s\n' "__script__:fm-remote-secondmate-lifecycle-inherit-e2e.test.sh"
      printf '%s\n' "__script__:fm-remote-secondmate-lifecycle-supervision-e2e.test.sh"
      ;;
    tests/fm-hold-diagnostics-lib.sh)
      # Shared diagnostics harness sourced by the captain-hold suite and its own
      # behavioral test; a change to it must re-run both.
      printf '%s\n' "__script__:fm-hold-diagnostics.test.sh"
      printf '%s\n' "__script__:fm-captain-hold-lifecycle.test.sh"
      ;;
    tests/fm-supervision-host-lib.sh)
      # Shared harness sourced by both supervision-host suites; a change to it
      # must re-run each of them.
      printf '%s\n' "__script__:fm-supervision-host.test.sh"
      printf '%s\n' "__script__:fm-supervision-host-2.test.sh"
      ;;
    tests/fm-composer-matrix-live-e2e.test.sh)
      # The live guard's own script plus the synthetic-harness suite that proves
      # its round-trip probe is gated and withholds Enter on an unknown screen.
      printf '%s\n' "__script__:$(basename "$path")"
      printf '%s\n' "__script__:fm-composer-matrix-probe-guard.test.sh"
      ;;
    tests/*.test.sh)
      # A single test file change selects only that script via basename family
      # resolution in the caller; emit a marker family of __script__
      printf '%s\n' "__script__:$(basename "$path")"
      ;;
    bin/fm-test-run.sh)
      # Deliberately the WHOLE family, not just the two contract tests. This
      # runner executes every pure-contract-unit script, so a change to it is
      # only proven by running them: its own contract test passing says the
      # runner's logic is right, not that the suite it drives still runs.
      printf '%s\n' pure-contract-unit
      # Only this script wraps each suite in run_script_bounded's fixture Git
      # isolation, and only a standalone-family script proves it.
      printf '%s\n' "__script__:fm-test-fixtures.test.sh"
      ;;
    bin/fm-test-isolation-proof.sh)
      # Same reason as the runner above: the proof drives every
      # pure-contract-unit script. It runs each candidate directly, never
      # through run_script_bounded, so it cannot regress fixture Git isolation.
      printf '%s\n' pure-contract-unit
      ;;
    bin/fm-test-tap-verify.sh)
      printf '%s\n' "__script__:fm-test-tap-verify.test.sh"
      ;;
    bin/fm-test-linux.sh|tests/linux/Dockerfile)
      printf '%s\n' "__script__:fm-test-linux.test.sh"
      ;;
    bin/backends/herdr*|bin/fm-herdr-lab.sh|tests/herdr-test-safety.sh|tests/herdr-client-pair-fixture.sh)
      printf '%s\n' real-herdr-gated
      printf '%s\n' backend-dispatch
      printf '%s\n' pure-contract-unit
      ;;
    bin/fm-herdr-session-cleanup.sh)
      printf '%s\n' session-bootstrap
      printf '%s\n' real-herdr-gated
      printf '%s\n' backend-dispatch
      ;;
    bin/backends/zellij*|tests/zellij-test-safety.sh)
      printf '%s\n' zellij
      printf '%s\n' backend-dispatch
      ;;
    bin/backends/cmux*|tests/cmux-test-safety.sh)
      printf '%s\n' cmux
      printf '%s\n' backend-dispatch
      ;;
    bin/backends/paseo*)
      printf '%s\n' paseo
      printf '%s\n' backend-dispatch
      ;;
    bin/backends/rex*|bin/fm-rex-marks.sh|tests/rex-test-safety.sh)
      printf '%s\n' rex
      printf '%s\n' backend-dispatch
      ;;
    bin/backends/tern*|tests/tern-test-safety.sh)
      printf '%s\n' tern
      printf '%s\n' backend-dispatch
      ;;
    bin/backends/hc.sh|bin/fm-hc-lab.sh|tests/hc-test-safety.sh)
      printf '%s\n' hc
      printf '%s\n' backend-dispatch
      printf '%s\n' "__script__:fm-backend-hc-liveness-live-e2e.test.sh"
      ;;
    bin/fm-install-hc.sh|bin/fm-hc-ci-cleanup.sh)
      printf '%s\n' pure-contract-unit
      # Pin or cleanup changes also select the hc family so the real lane's
      # coverage re-runs, mirroring the real-herdr-gated arm above.
      printf '%s\n' hc
      ;;
    bin/backends/orca*|bin/backends/tmux.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' orca
      ;;
    bin/backends/t3code*|bin/fm-t3-mcp.mjs)
      printf '%s\n' backend-dispatch
      broad_family_fallback "$path" || true
      ;;
    tests/t3-fake-*)
      scripts_for_test_reference "$(basename "$path")" t3-fake-lib.sh \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    bin/fm-backend.sh|bin/fm-backend-hometag-lib.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' real-herdr-gated
      ;;
    bin/fm-agent-process-lib.sh)
      # The shared harness-process classifier feeds both the tmux and Herdr
      # liveness verdicts, so a change to it is proven by both backends' suites.
      printf '%s\n' backend-dispatch
      printf '%s\n' real-herdr-gated
      printf '%s\n' pure-contract-unit
      ;;
    bin/fm-watch-checkpoint.sh)
      printf '%s\n' __script__:fm-watch-checkpoint.test.sh
      printf '%s\n' __script__:fm-arm-pretool-check.test.sh
      ;;
    bin/fm-context-usage.sh)
      printf '%s\n' __script__:fm-watch-triage.test.sh
      printf '%s\n' __script__:fm-watch-triage-waits.test.sh
      ;;
    bin/fm-watch.sh|bin/fm-classify-lib.sh)
      # Shared loop/classification changes retain broad watcher coverage, plus
      # readers outside the watcher family (for example crew-state).
      printf '%s\n' "__script__:fm-backend-t3code.test.sh"
      printf '%s\n' watcher-wake-lock
      reference_or_broad_fallback "$path"
      ;;
    bin/fm-watch*|bin/fm-wake*|bin/fm-inactive-reconcile.sh|\
    bin/fm-daemon*|bin/fm-turnend-guard*|bin/fm-guard.sh)
      reference_or_broad_fallback "$path"
      ;;
    bin/fm-afk*)
      reference_or_broad_fallback "$path"
      ;;
    bin/fm-supervision-host.sh|bin/fm-supervision-handoff.sh|bin/fm-supervision-engine-lib.sh|\
    bin/fm-branch-report.sh|bin/fm-branch-dispatch.mjs)
      # The supervision host and its parts: its own suite and live guard, plus
      # the Claude Stop hook that runs it.
      printf '%s\n' afk
      printf '%s\n' "__script__:fm-claude-stop-autoarm.test.sh"
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-supervisor-target-lib.sh)
      printf '%s\n' watcher-wake-lock
      printf '%s\n' real-herdr-gated
      printf '%s\n' live-harness-optin
      printf '%s\n' afk
      ;;
    bin/fm-startup-memory-budget.sh|bin/fm-startup-memory-budget-lib.sh)
      printf '%s\n' secondmate
      printf '%s\n' session-bootstrap
      ;;
    bin/fm-secondmate*)
      printf '%s\n' secondmate
      printf '%s\n' "__script__:fm-backend-t3code.test.sh"
      ;;
    bin/fm-remote*|bin/fm-on.sh|bin/fm-home-seed.sh|\
    bin/fm-backlog-handoff.sh|bin/fm-backlog-receive.sh|bin/fm-procevent-remote-reply.sh|\
    bin/fm-config-inherit-lib.sh|bin/fm-config-push.sh|bin/fm-shared*|\
    bin/fm-stow-cascade.sh)
      printf '%s\n' secondmate
      ;;
    bin/fm-session-start.sh|bin/fm-fleet-sync.sh|\
    bin/fm-sessionstart-nudge.sh|bin/fm-startup-network.sh|bin/fm-tangle*|bin/fm-update.sh|\
    bin/fm-gate-refuse*|bin/fm-lock*)
      printf '%s\n' session-bootstrap
      ;;
    bin/fm-bootstrap.sh)
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-brief.test.sh"
      ;;
    bin/fm-quota-axi-lib.sh)
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-procevent-quota.test.sh"
      printf '%s\n' "__script__:fm-quota-choose.test.sh"
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      printf '%s\n' "__script__:fm-claude-account-quota.test.sh"
      ;;
    bin/fm-procevent-quota.sh)
      printf '%s\n' "__script__:fm-procevent-quota.test.sh"
      ;;
    bin/fm-quota-choose.sh)
      printf '%s\n' "__script__:fm-quota-choose.test.sh"
      ;;
    bin/fm-claude-account-quota.sh)
      printf '%s\n' "__script__:fm-claude-account-quota.test.sh"
      ;;
    bin/fm-dispatch-resolve.sh)
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      ;;
    bin/fm-capacity.sh)
      printf '%s\n' "__script__:fm-capacity.test.sh"
      printf '%s\n' "__script__:fm-capacity-auto.test.sh"
      printf '%s\n' "__script__:fm-project-capacity.test.sh"
      printf '%s\n' "__script__:fm-lane-capacity-integration.test.sh"
      ;;
    bin/fm-lane-vitals-lib.sh)
      printf '%s\n' "__script__:fm-lane-vitals.test.sh"
      printf '%s\n' "__script__:fm-capacity-auto.test.sh"
      printf '%s\n' "__script__:fm-lane-capacity-integration.test.sh"
      ;;
    bin/fm-dispatch-calibration.sh)
      printf '%s\n' "__script__:fm-dispatch-calibration.test.sh"
      ;;
    bin/fm-llm-usage-lib.sh)
      printf '%s\n' "__script__:fm-llm-usage-lib.test.sh"
      printf '%s\n' "__script__:fm-llm-usage-telemetry-integration.test.sh"
      ;;
    bin/fm-env-lib.sh)
      # The one .env accessor, sourced by bin/fm-x-lib.sh (Relay token) and
      # bin/fm-dispatch-resolve.sh (TYPESAFE_API_KEY).
      printf '%s\n' pr-forge
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      ;;
    .pi/extensions/fm-primary-read-repetition.ts|.pi/extensions/lib/fm-primary-read-repetition-policy.ts|tests/fixtures/fm-read-repetition-sdk.mjs|tests/fixtures/fm-read-repetition-live.mjs)
      printf '%s\n' __script__:fm-read-repetition.test.sh
      printf '%s\n' __script__:fm-read-repetition-live.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      ;;
    tests/fixtures/fm-claude-request-capture.py)
      printf '%s\n' __script__:fm-claude-tool-exclude-live.test.sh
      ;;
    .opencode/plugins/*)
      # OpenCode loads every plugin here from the primary checkout, and the
      # package.json module type applies to all of them, so a change to any one
      # re-runs every portable suite that exercises a plugin plus the live
      # OpenCode guard. The cd and pretool seatbelts delegate to the bin owners
      # their own suites cover.
      printf '%s\n' __script__:fm-busy-state.test.sh
      printf '%s\n' __script__:fm-busy-adapter-wiring.test.sh
      printf '%s\n' __script__:fm-control-relaunch.test.sh
      printf '%s\n' __script__:fm-operational-input.test.sh
      printf '%s\n' __script__:fm-sessionstart-nudge.test.sh
      printf '%s\n' __script__:fm-turnend-guard.test.sh
      printf '%s\n' __script__:fm-pi-watch-extension.test.sh
      printf '%s\n' __script__:fm-watch-arm.test.sh
      printf '%s\n' __script__:fm-worktree-guard.test.sh
      printf '%s\n' __script__:fm-cd-pretool-check.test.sh
      printf '%s\n' __script__:fm-arm-pretool-check.test.sh
      printf '%s\n' __script__:fm-opencode-primary-live-e2e.test.sh
      ;;
    .pi/extensions/fm-branch-supervision.ts|.pi/extensions/lib/fm-async-exec.ts|\
    .pi/extensions/lib/fm-branch-dispatch.ts|.pi/extensions/lib/fm-native-contract.ts)
      # The portable suites that actually load these files, named one by one.
      # Explicit owners also capture dynamically composed extension imports;
      # their execution-family labels do not widen the portable selection.
      printf '%s\n' __script__:fm-pi-branch-extension.test.sh
      printf '%s\n' __script__:fm-pi-watch-extension.test.sh
      printf '%s\n' __script__:fm-calm-pi-extension.test.sh
      printf '%s\n' __script__:fm-watch-recovery-loop.test.sh
      printf '%s\n' __script__:fm-wake-queue.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      printf '%s\n' __script__:fm-supervision-host.test.sh
      printf '%s\n' __script__:fm-supervision-host-2.test.sh
      printf '%s\n' __script__:fm-supervision-host-hook.test.sh
      printf '%s\n' __script__:fm-supervision-host-park.test.sh
      # Whether an arriving outcome still lets the captain type is a fact only
      # a real Pi TUI can answer, so the live guards are selected too.
      printf '%s\n' live-harness-optin
      ;;
    .pi/extensions/lib/fm-operational-input.ts)
      # The same rule for the operational-input library, whose reach is wider:
      # every Pi extension that classifies or encodes operational text.
      printf '%s\n' __script__:fm-pi-windows-shell-invocation.test.sh
      printf '%s\n' __script__:fm-pi-branch-extension.test.sh
      printf '%s\n' __script__:fm-pi-watch-extension.test.sh
      printf '%s\n' __script__:fm-calm-pi-extension.test.sh
      printf '%s\n' __script__:fm-watch-recovery-loop.test.sh
      printf '%s\n' __script__:fm-turnend-guard.test.sh
      printf '%s\n' __script__:fm-sessionstart-nudge.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      printf '%s\n' live-harness-optin
      ;;
    .claude/mods/firstmate-calm/*|.pi/extensions/lib/fm-calm-working-ship.ts|\
    .pi/extensions/lib/fm-calm-working-ship-sprite.ts)
      # The Claude Code Calm mod and the sprite core it shares with the Pi Calm
      # extension: the portable Node checks, the Pi suites that draw the shared
      # sprite, the Pi typecheck, and the Claude-dependent guards.
      printf '%s\n' __script__:fm-calm-claude-mod.test.sh
      printf '%s\n' __script__:fm-calm-pi-extension.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      printf '%s\n' live-harness-optin
      ;;
    .agents/hooks.json|bin/fm-sessionstart-agy.sh)
      printf '%s\n' session-bootstrap
      printf '%s\n' watcher-wake-lock
      printf '%s\n' pure-contract-unit
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-sessionstart-run.sh|.claude/settings.json|.codex/hooks.json|\
    .pi/extensions/fm-primary-turnend-guard.ts)
      # The run tier's two harness-supplied facts (source vocabulary and
      # context-reset stdout injection) only show up against a real harness.
      printf '%s\n' __script__:fm-pi-windows-shell-invocation.test.sh
      printf '%s\n' session-bootstrap
      printf '%s\n' live-harness-optin
      scripts_for_test_reference "$path" || true
      ;;
    bin/fm-extension*.mjs|bin/fm-extension.sh|docs/examples/process-event-extension/*)
      printf '%s\n' __script__:fm-extension-binding.test.sh
      printf '%s\n' __script__:fm-procevent-extension-errors.test.sh
      ;;
    bin/fm-procevent.sh|bin/fm-procevent-lib.sh|bin/fm-procevent-extension-capture.pl)
      printf '%s\n' __script__:fm-extension-binding.test.sh
      printf '%s\n' __script__:fm-procevent-extension-errors.test.sh
      printf '%s\n' __script__:fm-procevent.test.sh
      printf '%s\n' __script__:fm-procevent-when.test.sh
      printf '%s\n' __script__:fm-remote-reply.test.sh
      ;;
    bin/fm-timed-dispatch.sh)
      printf '%s\n' "__script__:fm-timed-dispatch.test.sh"
      ;;
    bin/fm-heavy-admission-lib.sh)
      printf '%s\n' __script__:fm-heavy-admission.test.sh __script__:fm-test-run.test.sh __script__:fm-lint.test.sh
      ;;
    bin/fm-timeout-lib.sh)
      # The shared hard bound: session start's runtime bound, the fleet/bearings
      # snapshots, the vendor auth probe, the stow cascade's per-home step, and
      # the wedge detector's worktree write probe all depend on it.
      printf '%s\n' session-bootstrap
      printf '%s\n' snapshot-bearings
      printf '%s\n' pure-contract-unit
      printf '%s\n' secondmate
      printf '%s\n' watcher-wake-lock
      printf '%s\n' "__script__:fm-procevent-quota.test.sh"
      ;;
    bin/fm-teardown.sh)
      printf '%s\n' pr-forge
      printf '%s\n' "__script__:fm-backend-t3code.test.sh"
      ;;
    bin/fm-pr-*|bin/fm-merge-local.sh|bin/fm-review-diff.sh|\
    bin/fm-x-*|bin/fm-check*|bin/fm-pipeline-spend.sh)
      printf '%s\n' pr-forge
      ;;
    bin/fm-nm-run-lib.sh|bin/fm-nm-conclude-lib.sh)
      # Shared no-mistakes run-attribution primitives, sourced by
      # bin/fm-crew-state.sh (pure-contract-unit), bin/fm-teardown.sh's
      # pre-teardown run abort (pr-forge), and bin/fm-rex-marks.sh's
      # validation progress (rex).
      printf '%s\n' pure-contract-unit
      printf '%s\n' pr-forge
      printf '%s\n' rex
      ;;
    bin/fm-control-lib.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-quota-choose.test.sh"
      ;;
    bin/fm-composer-lib.sh)
      # The shared shape catalogue is vendor-rendered signal; a change to it
      # re-selects the live guard (fm-composer-matrix-live-e2e) alongside the
      # portable families.
      printf '%s\n' backend-dispatch
      printf '%s\n' pure-contract-unit
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-spawn.sh|bin/fm-send.sh|bin/fm-harness.sh|\
    bin/fm-peek.sh|bin/fm-composer*)
      printf '%s\n' backend-dispatch
      printf '%s\n' pure-contract-unit
      printf '%s\n' "__script__:fm-llm-usage-telemetry-integration.test.sh"
      ;;
    bin/fm-primary-herdr.sh)
      printf '%s\n' __script__:fm-primary-herdr.test.sh
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-kimi-trust-lib.sh)
      # Kimi's folder-prompt predicates are vendor-rendered signal: the Kimi
      # suite replays recorded prompts, and the live guard
      # (fm-kimi-trust-prompt-live-e2e) asks the installed binary.
      printf '%s\n' pure-contract-unit
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-task-inbox-lib.sh)
      # The steering-inbox record/doorbell/ladder owner: fm-send's data plane
      # (backend-dispatch), the watcher's re-ring check (watcher-wake-lock),
      # and the live doorbell guard against real harnesses.
      printf '%s\n' backend-dispatch
      printf '%s\n' watcher-wake-lock
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-bearings-snapshot.sh|bin/fm-fleet-snapshot.sh|bin/fm-fleet-view.sh|bin/fm-contributions.sh|bin/fm-contributions.jq|\
    bin/fm-home-summary-refresh.sh)
      printf '%s\n' snapshot-bearings
      ;;
    bin/fm-install-herdr.sh|bin/fm-install-treehouse.sh|bin/fm-herdr-ci-cleanup.sh)
      printf '%s\n' pure-contract-unit
      # Pin or cleanup changes also select the real-Herdr family so the required
      # lane's contract coverage re-runs.
      printf '%s\n' real-herdr-gated
      ;;
    bin/fm-lint.sh|bin/fm-lint-workflows.sh|bin/fm-install-shellcheck.sh|\
    bin/fm-install-actionlint.sh|\
    bin/fm-brief.sh|bin/fm-ensure-agents-md.sh|bin/fm-crew-state.sh|\
    bin/fm-captain-hold.sh|bin/fm-hold-reason-lib.sh|bin/fm-decision-hold.sh|bin/fm-supervision*|bin/fm-transition-lib.sh|\
    bin/fm-tmux-lib.sh|bin/fm-marker-lib.sh|bin/fm-operational-input.sh|bin/fm-tasks-axi-lib.sh|\
    bin/fm-vendor-auth-probe.sh|\
    bin/fm-primary-scope-lib.sh|bin/fm-project-mode.sh|bin/fm-forge-detect.sh|bin/fm-promote.sh|\
    bin/fm-ff-lib.sh|bin/fm-gotmp*|bin/*pretool*)
      reference_or_broad_fallback "$path"
      ;;
    .agents/skills/quota-array-dispatch/SKILL.md)
      printf '%s\n' __script__:fm-quota-array-dispatch-live-e2e.test.sh
      printf '%s\n' __script__:fm-documentation-audiences.test.sh
      scripts_for_document_readers "$path"
      ;;
    .agents/skills/harness-adapters/SKILL.md|.agents/skills/harness-adapters/references/*)
      printf '%s\n' __script__:fm-harness-adapter-references.test.sh
      printf '%s\n' __script__:fm-harness-adapter-instructions-live-e2e.test.sh
      printf '%s\n' __script__:fm-documentation-audiences.test.sh
      ;;
    .agents/skills/*/agents/*.yaml)
      printf '%s\n' __script__:fm-documentation-audiences.test.sh
      ;;
    .agents/skills/lavish-url/assets/*|.agents/skills/lavish-url/enhancers/*)
      # The layers bin/fm-lavish-url.sh injects into every snapshot.
      printf '%s\n' "__script__:fm-lavish-url.test.sh"
      ;;
    .agents/skills/*/SKILL.md|.agents/skills/*/references/*)
      printf '%s\n' __script__:fm-documentation-audiences.test.sh
      scripts_for_document_readers "$path"
      case "$path" in
        .agents/skills/perspective-catalog/*)
          printf '%s\n' __script__:fm-brief.test.sh ;;
        .agents/skills/stuck-crewmate-recovery/*|.agents/skills/ask-user-authority/*|\
        .agents/skills/scout-completion/*|.agents/skills/captain-hold-lifecycle/*)
          printf '%s\n' __script__:fm-branch-supervision.test.sh ;;
      esac
      ;;
    .github/workflows/test-compute.yml|.github/workflows/test-compute.gitlab.template)
      printf '%s\n' "__script__:fm-test-compute.test.sh"
      ;;
    .no-mistakes.yaml)
      printf '%s\n' __script__:fm-lint-nomistakes-config.test.sh
      printf '%s\n' __script__:fm-lint.test.sh
      ;;
    .gitattributes)
      printf '%s\n' __script__:fm-test-run.test.sh
      ;;
    docs/supervision-protocols/*)
      printf '%s\n' __script__:fm-supervision-instructions.test.sh
      printf '%s\n' __script__:fm-session-start.test.sh
      printf '%s\n' __script__:fm-documentation-audiences.test.sh
      scripts_for_document_readers "$path"
      ;;
    AGENTS.md)
      printf '%s\n' __script__:fm-documentation-audiences.test.sh
      printf '%s\n' __script__:fm-agentsmd-size.test.sh
      scripts_for_document_readers "$path"
      ;;
    CLAUDE.md|CONTRIBUTING.md|docs/*)
      printf '%s\n' __script__:fm-documentation-audiences.test.sh
      scripts_for_document_readers "$path"
      ;;
    .tasks.toml)
      printf '%s\n' __script__:fm-tasks-axi.test.sh
      scripts_for_document_readers "$path"
      ;;
    .github/*)
      printf '%s\n' __script__:fm-lint-workflows.test.sh
      scripts_for_document_readers "$path"
      ;;
    tests/git-config-helpers.sh)
      # The canonical helpers source this one, even in minimal fixture repos
      # that replace their contents. Select their readers per script.
      scripts_for_test_reference git-config-helpers.sh lib.sh herdr-test-safety.sh \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    tests/fixtures/*/*)
      # A fixture belongs to whichever suite reads its directory, found by the
      # same reference scan used for shared helpers. Keyed on the directory
      # rather than the file so adding a fixture selects the same suite.
      # A removed fixture directory has no consuming suite left to select.
      fixture_ref=${path#tests/fixtures/}
      fixture_ref=${fixture_ref%%/*}
      if [ -d "tests/fixtures/$fixture_ref" ]; then
        scripts_for_test_reference "fixtures/$fixture_ref" \
          || printf '%s\n' "__unmapped__:$path"
      fi
      ;;
    tests/captures/*/*)
      # A recorded capture selects the suites that read its directory, by the
      # same rule as a fixture directory.
      capture_ref=${path#tests/captures/}
      capture_ref=${capture_ref%%/*}
      if [ -d "tests/captures/$capture_ref" ]; then
        scripts_for_test_reference "captures/$capture_ref" \
          || printf '%s\n' "__unmapped__:$path"
      fi
      ;;
    tests/lib.sh|tests/*-helpers.sh|tests/fixtures.sh|tests/*-fixture.sh)
      # Shared top-level test files, selected by the suites that name them.
      # Must stay below the tests/fixtures/*/* arm: a case glob's * spans /, so
      # tests/*-fixture.sh would otherwise swallow a nested
      # tests/fixtures/<dir>/<name>-fixture.sh and scan for its basename
      # instead of the fixture directory its readers actually name.
      scripts_for_path_reference "$path" \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    tests/*-part.sh)
      # Split-test blocks are sourced or run by their wrapper suites. Resolve
      # consumers from their references so adding a new part needs no map edit.
      scripts_for_path_reference "$path" \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    bin/fm-opencode-composer-canary.sh)
      printf '%s\n' pure-contract-unit
      printf '%s\n' "__script__:fm-opencode-composer-canary.test.sh"
      ;;
    bin/*)
      # Keep readers of a removed source; an unconsumed retirement is empty.
      # An existing tracked source falls back to the broad mapping.
      reference_or_broad_fallback "$path"
      ;;
    tests/fm-test-quarantine.tsv)
      # --exclude-quarantined's tracked list, whose format and runner
      # behavior are exercised by the runner's own contract test.
      printf '%s\n' "__script__:fm-test-run.test.sh"
      ;;
    tests/*.py|tests/*.mjs|tests/assets/*)
      # A python repro/driver is selected by the suites that name it.
      scripts_for_path_reference "$path" \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    tests/*)
      printf '%s\n' "__unmapped__:$path"
      ;;
    README.md|VISION.md|LICENSE|assets/*|.gitignore)
      ;;
    *-edited)
      # Record-only snapshot of an already-deployed, already-smoke-tested
      # remote config (see the "Record:" commit convention). It documents a
      # change made outside this repo, so no test in this repo consumes it.
      ;;
    *)
      if [ -e "$path" ]; then
        scripts_for_test_reference "$path" \
          || printf '%s\n' "__unmapped__:$path"
      else
        # A retired source path with no remaining test consumer cannot select
        # a runnable suite. Known source paths above retain their mappings,
        # and a still-referenced removal is found by the same reference scan.
        scripts_for_test_reference "$path" || true
      fi
      ;;
  esac
}

select_changed() {
  local base=$1 path entry target s resolved_selection need_references=0 missing
  local -a changed_paths=() selected_targets=()
  if ! git -C "$ROOT" rev-parse --verify "$base" >/dev/null 2>&1; then
    die "changed-file base ref not found: $base (pass --base <ref>)"
  fi
  while IFS= read -r path; do changed_paths+=("$path"); done < <(
    { git -C "$ROOT" diff --name-only "${base}...HEAD" 2>/dev/null
      git -C "$ROOT" diff --name-only HEAD 2>/dev/null
      git -C "$ROOT" ls-files --others --exclude-standard 2>/dev/null; } | LC_ALL=C sort -u)
  # Documentation mappings do not need the executable graph.
  REFERENCE_INDEX=
  need_references=0
  for path in "${changed_paths[@]+"${changed_paths[@]}"}"; do
    case "$path" in bin/*|tests/*) need_references=1; break ;; esac
  done
  if [ "$need_references" -eq 1 ]; then
    REFERENCE_INDEX=$(build_reference_index "${changed_paths[@]+"${changed_paths[@]}"}") \
      || die "could not build changed-test reference index"
  fi

  while IFS= read -r path; do
    [ -n "$path" ] || continue
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      target=$entry
      case "$target" in
        __unmapped__:*)
          # An unconsumed retirement selects nothing; an existing source with
          # no mapping or reader still fails closed.
          missing=${target#__unmapped__:}
          [ ! -e "$missing" ] || die "no changed-test mapping for source path: $missing"
          ;;
        *) selected_targets+=("$target") ;;
      esac
    done < <(
      families_for_changed_path "$path"
      case "$path" in bin/*|tests/*) scripts_for_path_reference "$path" || true ;; esac
    )
  done < <(printf '%s\n' "${changed_paths[@]+"${changed_paths[@]}"}")

  # Resolve each family once, not once per path/consumer that selected it.
  resolved_selection=$(python3 - 3< <(printf '%s\n' "${selected_targets[@]+"${selected_targets[@]}"}") \
    4< <(while IFS= read -r s; do
      printf '%s\t%s\n' "$s" "$(family_for_basename "${s##*/}")"
    done < <(all_repo_tests)) <<'PYSELECT'
from collections import defaultdict
import os

families = defaultdict(list)
scripts = set()
with os.fdopen(4) as inventory:
    for row in inventory:
        script, family = row.rstrip("\n").split("\t")
        families[family].append(script)
        scripts.add(script)
chosen = {}
with os.fdopen(3) as targets:
    for target in targets:
        target = target.strip()
        if not target:
            continue
        selected = ["tests/" + target[len("__script__:"):]] if target.startswith("__script__:") else families[target]
        for script in selected:
            if script in scripts:
                chosen.setdefault(script, None)
for script in chosen:
    print(script)
PYSELECT
  ) || die "could not resolve changed-test selection"
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    add_script "$s"
  done <<<"$resolved_selection"
  if [ "${#SCRIPTS[@]}" -eq 0 ]; then
    log "no tests selected for changes vs $base (map is conservative; use --all for the complete suite)"
  fi
}

detect_gate_skip() {
  # True when the first non-empty output line is a skip: gate message.
  local file=$1 first
  first=$(awk 'NF { print; exit }' "$file" 2>/dev/null || true)
  case "$first" in
    skip:*) return 0 ;;
    *) return 1 ;;
  esac
}

# Echo the reason a gate skip gave, i.e. the first meaningful output line with
# its leading "skip:" removed. Tabs and stray whitespace are folded so the
# reason stays one field of the tab-separated record the JSON artifact is built
# from. Callers only use this once detect_gate_skip has already said yes.
gate_skip_reason() {
  local file=$1 first
  first=$(awk 'NF { print; exit }' "$file" 2>/dev/null || true)
  first=${first#skip:}
  printf '%s\n' "$first" | tr '\t' ' ' | sed -e 's/^ *//' -e 's/ *$//'
}

# True when any output line contains "skip: <token>" (token may contain spaces).
detect_gate_skip_token() {
  local file=$1 token=$2
  [ -n "$token" ] || return 1
  grep -F -q "skip: $token" "$file" 2>/dev/null
}

apply_exclude_families() {
  local s fam keep ex
  local -a kept=()
  [ "${#EXCLUDE_FAMILIES[@]}" -gt 0 ] || return 0
  for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    fam=$(family_for_basename "$(basename "$s")")
    keep=1
    for ex in "${EXCLUDE_FAMILIES[@]+"${EXCLUDE_FAMILIES[@]}"}"; do
      if [ "$fam" = "$ex" ]; then
        keep=0
        break
      fi
    done
    [ "$keep" -eq 1 ] && kept+=("$s")
  done
  SCRIPTS=("${kept[@]+"${kept[@]}"}")
}

# Validate before consuming: process-substitution errors must not turn a
# malformed ledger into a successful empty selection.
load_quarantine_entries() {
  local file entry
  file=${QUARANTINE_FILE:-${FM_TEST_QUARANTINE_FILE:-}}
  if [ -n "$file" ]; then
    [ -f "$file" ] && [ -r "$file" ] || die "quarantine list not readable: $file (set by --quarantine-file or FM_TEST_QUARANTINE_FILE)"
  else
    file="$ROOT/tests/fm-test-quarantine.tsv"
    if [ ! -r "$file" ]; then
      log "quarantine list not readable: $file (nothing quarantined)"
      return 0
    fi
  fi
  awk -F'\t' '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    {
      if (NF != 4 && NF != 8) { print "invalid quarantine field count at line " NR > "/dev/stderr"; bad=1 }
      for (i=1; i<=NF; i++) if ($i == "") { print "empty quarantine field at line " NR > "/dev/stderr"; bad=1 }
      if (seen[$1]++) { print "duplicate quarantine path: " $1 > "/dev/stderr"; bad=1 }
      if (NF == 8 && $8 != "unrecorded" && $8 !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/) {
        print "invalid quarantine reproduction date at line " NR > "/dev/stderr"; bad=1
      }
    }
    END { exit bad }
  ' "$file" || die "invalid quarantine list: $file"
  while IFS= read -r entry; do
    case "$entry" in ''|\#*) continue ;; esac
    [ -n "${entry//[[:space:]]/}" ] || continue
    local script=${entry%%$'\t'*}
    case "$script" in tests/*.test.sh) ;; *) die "invalid quarantine script: $script" ;; esac
    [ -f "$ROOT/$script" ] || die "quarantine script missing: $script"
    QUARANTINE_ENTRIES+=("$entry")
    if [ "$(printf '%s' "$entry" | awk -F'\t' '{print NF}')" -eq 4 ] || [[ "$entry" == *unrecorded* ]]; then
      log "FM_TEST_QUARANTINE_EVIDENCE_INCOMPLETE $script"
    fi
  done < <(awk '!/^[[:space:]]*#/ && !/^[[:space:]]*$/ {print}' "$file")
}

select_diagnostic_quarantines() {
  local s entry
  local -a selected=()
  for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    for entry in "${QUARANTINE_ENTRIES[@]+"${QUARANTINE_ENTRIES[@]}"}"; do
      if [ "$s" = "${entry%%$'\t'*}" ]; then
        selected+=("$s")
        break
      fi
    done
  done
  SCRIPTS=("${selected[@]+"${selected[@]}"}")
}

report_quarantine_signature() {
  local script=$1 rc=$2 out=$3 entry signature rest status
  for entry in "${QUARANTINE_ENTRIES[@]}"; do
    [ "$script" = "${entry%%$'\t'*}" ] || continue
    rest=${entry#*$'\t'}
    signature=${rest%%$'\t'*}
    status=changed
    if [ "$rc" -eq 0 ]; then
      if detect_gate_skip "$out"; then status=skipped; else status=newly-passing; fi
    elif grep -Fq -- "$signature" "$out"; then
      status=matched
      if awk '/^not ok([[:space:]]|$)/' "$out" | grep -Fq -- "$signature"; then
        if awk '/^not ok([[:space:]]|$)/' "$out" | grep -Fv -- "$signature" | grep -q .; then status=changed; fi
      fi
    fi
    printf 'FM_TEST_QUARANTINE_DIAGNOSTIC %s status=%s exit=%s signature=%s\n' "$script" "$status" "$rc" "$signature"
    return
  done
}

# Drop every selected script named in the quarantine list, printing one loud
# FM_TEST_QUARANTINED line per dropped script so a quarantine exclusion is never
# hidden. A quarantined script that is not in the current selection is not a
# skip of this run, so it is not reported here.
apply_exclude_quarantined() {
  local s script signature reason owner entry
  local -a kept=()
  QUARANTINED_COUNT=0
  [ "$EXCLUDE_QUARANTINED" -eq 1 ] || return 0
  for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    for entry in "${QUARANTINE_ENTRIES[@]+"${QUARANTINE_ENTRIES[@]}"}"; do
      IFS=$'\t' read -r script signature reason owner _ <<<"$entry"
      [ -n "$script" ] || continue
      if [ "$script" = "$s" ]; then
        signature=${signature:-}
        reason=${reason:-}
        owner=${owner:-}
        # The machine-parseable marker rides stdout in a real run and stderr
        # under --list and --list-scheduled, which keep stdout a clean path
        # list, so a quarantine skip is never hidden.
        if [ "$LIST_ONLY" -eq 0 ] && [ "$LIST_SCHEDULED" -eq 0 ]; then
          printf 'FM_TEST_QUARANTINED %s signature=%s reason=%s owner=%s\n' \
            "$script" "$signature" "$reason" "$owner"
        else
          printf 'FM_TEST_QUARANTINED %s signature=%s reason=%s owner=%s\n' \
            "$script" "$signature" "$reason" "$owner" >&2
        fi
        log "quarantined skip: $script (signature: ${signature:-<none>}, owner: ${owner:-<none>})"
        QUARANTINED_COUNT=$((QUARANTINED_COUNT + 1))
        s=
        break
      fi
    done
    [ -n "$s" ] && kept+=("$s")
  done
  SCRIPTS=("${kept[@]+"${kept[@]}"}")
}

write_json_artifact() {
  local out=$1
  local started=$2
  local finished=$3
  local run_id=$4
  local total=$5
  local failed=$6
  local skipped=$7
  local duration=$8
  local selection=$9
  local records_file=${10}
  local families_file=${11}

  if ! command -v python3 >/dev/null 2>&1; then
    die "--json requires python3 to emit a valid timing artifact"
  fi

  python3 - "$out" "$started" "$finished" "$run_id" "$total" "$failed" "$skipped" "$duration" "$selection" "$records_file" "$families_file" <<'PY'
import json, sys

out, started, finished, run_id, total, failed, skipped, duration, selection, records_file, families_file = sys.argv[1:]

scripts = []
with open(records_file, encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        path, family, expected, exit_s, dur_s, gate, reason = line.split("\t")
        scripts.append({
            "path": path,
            "family": family,
            "expected_gate_skip": expected,
            "duration_ms": int(dur_s),
            "exit": int(exit_s),
            "gate_skip": gate == "true",
            "gate_skip_reason": reason,
        })

families = []
with open(families_file, encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        name, count_s, dur_s, failed_s = line.split("\t")
        families.append({
            "name": name,
            "count": int(count_s),
            "duration_ms": int(dur_s),
            "failed": int(failed_s),
        })

doc = {
    "run_id": run_id,
    "started_at": started,
    "finished_at": finished,
    "selection": selection,
    "summary": {
        "total": int(total),
        "failed": int(failed),
        "skipped_gate": int(skipped),
        "duration_ms": int(duration),
    },
    "scripts": scripts,
    "families": families,
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --all)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=all
      shift
      ;;
    --family)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      [ "$#" -gt 1 ] || die "--family requires a name"
      MODE=family
      FAMILY=$2
      shift 2
      ;;
    --family=*)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=family
      FAMILY=${1#--family=}
      shift
      ;;
    --lane)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      [ "$#" -gt 1 ] || die "--lane requires a name (see --list-lanes)"
      MODE=lane
      LANE=$2
      shift 2
      ;;
    --lane=*)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=lane
      LANE=${1#--lane=}
      shift
      ;;
    --proven-isolated)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=proven-isolated
      shift
      ;;
    --changed)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=changed
      shift
      ;;
    --base)
      [ "$#" -gt 1 ] || die "--base requires a git ref"
      BASE_REF=$2
      shift 2
      ;;
    --base=*)
      BASE_REF=${1#--base=}
      shift
      ;;
    --json)
      [ "$#" -gt 1 ] || die "--json requires a path"
      JSON_PATH=$2
      shift 2
      ;;
    --json=*)
      JSON_PATH=${1#--json=}
      shift
      ;;
    --jobs)
      [ "$#" -gt 1 ] || die "--jobs requires a positive integer"
      JOBS=$2
      JOBS_EXPLICIT=1
      shift 2
      ;;
    --jobs=*)
      JOBS=${1#--jobs=}
      JOBS_EXPLICIT=1
      shift
      ;;
    --max-wall-ms)
      [ "$#" -gt 1 ] || die "--max-wall-ms requires a positive integer"
      MAX_WALL_MS=$2
      shift 2
      ;;
    --max-wall-ms=*)
      MAX_WALL_MS=${1#--max-wall-ms=}
      shift
      ;;
    --per-script-timeout-secs)
      [ "$#" -gt 1 ] || die "--per-script-timeout-secs requires a whole number of seconds"
      PER_SCRIPT_TIMEOUT_SECS=$2
      shift 2
      ;;
    --per-script-timeout-secs=*)
      PER_SCRIPT_TIMEOUT_SECS=${1#--per-script-timeout-secs=}
      shift
      ;;
    --fail-fast)
      FAIL_FAST=1
      shift
      ;;
    --list)
      LIST_ONLY=1
      shift
      ;;
    --list-scheduled)
      LIST_SCHEDULED=1
      shift
      ;;
    --list-families)
      LIST_FAMILIES=1
      shift
      ;;
    --list-concurrent-safe-families)
      LIST_CONCURRENT_SAFE_FAMILIES=1
      shift
      ;;
    --concurrent-safe-family-jobs-max)
      [ "$#" -gt 1 ] || die "--concurrent-safe-family-jobs-max requires a family name"
      concurrent_safe_family_jobs_max "$2"
      exit 0
      ;;
    --concurrent-safe-family-jobs-max=*)
      concurrent_safe_family_jobs_max "${1#--concurrent-safe-family-jobs-max=}"
      exit 0
      ;;
    --list-lanes)
      LIST_LANES=1
      shift
      ;;
    --check-coverage)
      CHECK_COVERAGE=1
      shift
      ;;
    --aggregate-json)
      [ "$#" -gt 1 ] || die "--aggregate-json requires an output path"
      AGGREGATE_OUT=$2
      shift 2
      # Remaining args after options will be collected as inputs below via MODE.
      # For aggregation we accept only input JSON paths as free args after this.
      MODE=aggregate
      ;;
    --check-hint-drift)
      shift
      # Remaining free args are input timing JSON paths, collected below via MODE.
      MODE=hint-drift
      ;;
    --hint-drift-history)
      [ "$#" -gt 1 ] || die "--hint-drift-history requires a path"
      HINT_DRIFT_HISTORY=$2
      shift 2
      ;;
    --hint-drift-history=*)
      HINT_DRIFT_HISTORY=${1#--hint-drift-history=}
      shift
      ;;
    --exclude-family)
      [ "$#" -gt 1 ] || die "--exclude-family requires a name"
      EXCLUDE_FAMILIES+=("$2")
      shift 2
      ;;
    --exclude-family=*)
      EXCLUDE_FAMILIES+=("${1#--exclude-family=}")
      shift
      ;;
    --diagnose-quarantined)
      DIAGNOSE_QUARANTINED=1
      shift
      ;;
    --exclude-quarantined)
      EXCLUDE_QUARANTINED=1
      shift
      ;;
    --quarantine-file)
      [ "$#" -gt 1 ] || die "--quarantine-file requires a path"
      QUARANTINE_FILE=$2
      shift 2
      ;;
    --quarantine-file=*)
      QUARANTINE_FILE=${1#--quarantine-file=}
      shift
      ;;
    --fail-on-gate-skip)
      [ "$#" -gt 1 ] || die "--fail-on-gate-skip requires a token (e.g. 'herdr not found')"
      FAIL_ON_GATE_SKIP=$2
      shift 2
      ;;
    --fail-on-gate-skip=*)
      FAIL_ON_GATE_SKIP=${1#--fail-on-gate-skip=}
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        SCRIPTS+=("$1")
        shift
      done
      ;;
    -*)
      die "unknown option: $1"
      ;;
    *)
      if [ "${MODE:-}" = "aggregate" ] || [ "${MODE:-}" = "hint-drift" ]; then
        SCRIPTS+=("$1")
      elif [ -z "$MODE" ] || [ "$MODE" = scripts ]; then
        MODE=scripts
        SCRIPTS+=("$1")
      else
        die "script paths cannot be combined with --$MODE"
      fi
      shift
      ;;
  esac
done

if [ "$LIST_FAMILIES" -eq 1 ]; then
  list_known_families
  exit 0
fi

if [ "$LIST_CONCURRENT_SAFE_FAMILIES" -eq 1 ]; then
  list_concurrent_safe_families
  exit 0
fi

if [ "$LIST_LANES" -eq 1 ]; then
  list_known_lanes
  exit 0
fi

if [ "$CHECK_COVERAGE" -eq 1 ]; then
  run_coverage_guard
  exit $?
fi

if [ "${MODE:-}" = "aggregate" ]; then
  [ -n "$AGGREGATE_OUT" ] || die "--aggregate-json requires an output path"
  [ "${#SCRIPTS[@]}" -gt 0 ] || die "--aggregate-json requires at least one input timing JSON"
  for s in "${SCRIPTS[@]}"; do
    [ -f "$s" ] || die "aggregate input not found: $s"
  done
  aggregate_timing_json "$AGGREGATE_OUT" "${SCRIPTS[@]}"
  exit 0
fi

if [ "${MODE:-}" = "hint-drift" ]; then
  [ "${#SCRIPTS[@]}" -gt 0 ] || die "--check-hint-drift requires at least one input timing JSON"
  for s in "${SCRIPTS[@]}"; do
    [ -f "$s" ] || die "hint drift input not found: $s"
  done
  check_hint_drift "${SCRIPTS[@]}"
  exit $?
fi

case "$AUTO_JOBS_MAX" in
  [1-8]) ;;
  *) die "FM_TEST_RUN_AUTO_JOBS_MAX must be an integer from 1 to $JOBS_MAX" ;;
esac
case "$JOBS" in
  ''|*[!0-9]*) die "--jobs must be a positive integer" ;;
esac
[ "$JOBS" -ge 1 ] || die "--jobs must be >= 1"
[ "$JOBS" -le "$JOBS_MAX" ] || die "--jobs is capped at $JOBS_MAX (got $JOBS)"

if [ -n "$MAX_WALL_MS" ]; then
  case "$MAX_WALL_MS" in
    ''|*[!0-9]*) die "--max-wall-ms requires a positive integer" ;;
  esac
  [ "$MAX_WALL_MS" -gt 0 ] || die "--max-wall-ms requires a positive integer"
fi

case "$PER_SCRIPT_TIMEOUT_SECS" in
  ''|*[!0-9]*) die "--per-script-timeout-secs requires a whole number of seconds (0 disables)" ;;
esac

# Refuse before any suite is selected or run. The inspection modes execute
# nothing: --list-families, --list-concurrent-safe-families, --list-lanes,
# --check-coverage, --concurrent-safe-family-jobs-max and --aggregate-json have
# already exited above, and --list/--list-scheduled print their selection and
# exit below. An unset MODE still falls through to the usage error, so a caller
# who named no selection mode is told that rather than this.
if [ -n "${MODE:-}" ] && [ "$LIST_ONLY" -eq 0 ] && [ "$LIST_SCHEDULED" -eq 0 ]; then
  refuse_primary_checkout_for_task
fi

# Inspection modes and explicit script paths do not take the heavy host slot.
# Admit before the environment probe can launch Chrome, on the execution host.
if [ "$LIST_ONLY" -eq 0 ] && [ "$LIST_SCHEDULED" -eq 0 ]; then
  case "$MODE" in
    all|family|changed|lane|proven-isolated)
      # shellcheck source=bin/fm-heavy-admission-lib.sh
      . "$ROOT/bin/fm-heavy-admission-lib.sh"
      fm_heavy_admit "tests:$MODE" || exit $?
      ;;
  esac
fi

# Emit the actual runner shell's bounded environment snapshot once, before
# selecting or starting tests. Offloaded invocations reach this point on PC02.
if [ -n "${MODE:-}" ] && [ "$LIST_ONLY" -eq 0 ] && [ "$LIST_SCHEDULED" -eq 0 ] \
  && [ -f "$ROOT/bin/fm-test-env-record.sh" ]; then
  . "$ROOT/bin/fm-test-env-record.sh"
  fm_test_env_record_main || echo 'FM_TEST_ENV_RECORD unavailable (snapshot helper failed)'
fi

case "${MODE:-}" in
  all)
    select_all
    SELECTION_DESC="all"
    ;;
  family)
    select_family "$FAMILY"
    SELECTION_DESC="family=$FAMILY"
    ;;
  lane)
    select_lane "$LANE"
    SELECTION_DESC="lane=$LANE"
    case "$LANE" in
      portable-serial | portable-serial-*)
        if [ "$PER_SCRIPT_TIMEOUT_SECS" -eq 0 ]; then
          PER_SCRIPT_TIMEOUT_SECS=$(portable_serial_default_timeout_secs)
        fi
        ;;
    esac
    ;;
  proven-isolated)
    select_proven_isolated
    SELECTION_DESC="proven-isolated"
    ;;
  changed)
    select_changed "$BASE_REF"
    SELECTION_DESC="changed:base=$BASE_REF"
    ;;
  scripts)
    # Normalize and re-add through add_script for consistent paths.
    raw=("${SCRIPTS[@]+"${SCRIPTS[@]}"}")
    SCRIPTS=()
    for s in "${raw[@]}"; do
      add_script "$s"
    done
    SELECTION_DESC="scripts"
    ;;
  *)
    die "select with --all, --family <name>, --lane <name>, --proven-isolated, --changed, or one or more script paths (see --help)"
    ;;
esac

apply_exclude_families
if [ "${#EXCLUDE_FAMILIES[@]}" -gt 0 ]; then
  SELECTION_DESC="${SELECTION_DESC};exclude-family=$(IFS=,; printf '%s' "${EXCLUDE_FAMILIES[*]}")"
fi
if [ "$DIAGNOSE_QUARANTINED" -eq 1 ]; then
  [ "$EXCLUDE_QUARANTINED" -eq 0 ] || die "--diagnose-quarantined conflicts with --exclude-quarantined"
  [ "$PER_SCRIPT_TIMEOUT_SECS" -gt 0 ] || die "--diagnose-quarantined requires a positive --per-script-timeout-secs"
  JOBS=1
  JOBS_EXPLICIT=1
  FAIL_FAST=0
  AUTO_CHANGED_RETRY_ELIGIBLE=0
fi
if [ "$EXCLUDE_QUARANTINED" -eq 1 ] || [ "$DIAGNOSE_QUARANTINED" -eq 1 ]; then
  load_quarantine_entries
fi
if [ "$DIAGNOSE_QUARANTINED" -eq 1 ]; then
  select_diagnostic_quarantines
  SELECTION_DESC="${SELECTION_DESC};diagnose-quarantined"
fi
apply_exclude_quarantined
if [ "$EXCLUDE_QUARANTINED" -eq 1 ]; then
  SELECTION_DESC="${SELECTION_DESC};exclude-quarantined"
  if [ "$LIST_ONLY" -eq 0 ] && [ "$LIST_SCHEDULED" -eq 0 ]; then
    printf 'FM_TEST_QUARANTINE_SUMMARY quarantined=%s\n' "${QUARANTINED_COUNT:-0}"
  else
    printf 'FM_TEST_QUARANTINE_SUMMARY quarantined=%s\n' "${QUARANTINED_COUNT:-0}" >&2
  fi
fi
if [ -n "$FAIL_ON_GATE_SKIP" ]; then
  SELECTION_DESC="${SELECTION_DESC};fail-on-gate-skip=$FAIL_ON_GATE_SKIP"
fi
if [ "$LIST_ONLY" -eq 1 ] || [ "$LIST_SCHEDULED" -eq 1 ]; then
  if [ "$LIST_SCHEDULED" -eq 1 ]; then
    for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
      case "$MODE:$LANE" in
        lane:portable-parallel-1|lane:portable-parallel-2)
          printf '%s\t%s\n' "$(portable_parallel_weight_for "$s")" "$s"
          ;;
        *)
          printf '%s\t%s\n' "$(portable_serial_weight_for "$s")" "$s"
          ;;
      esac
    done | LC_ALL=C sort -t"$(printf '\t')" -k1,1nr -k2,2 | cut -f2-
  else
    for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
      printf '%s\n' "$s"
    done
  fi
  exit 0
fi

# An empty selection is a clean result, not a no-op that falls through. Exiting
# here also keeps every array expansion below off the empty-array path: under
# `set -u`, bash 3.2 (the stock macOS shell) treats "${arr[@]}" on an empty
# array as an unbound-variable error, while bash 4.4+ makes it a harmless no-op.
# A contributor on stock macOS who changes only documentation must still get
# total=0 and exit 0 rather than a crash.
if [ "${#SCRIPTS[@]}" -eq 0 ]; then
  log "nothing to run"
  empty_finished_ms=$(now_ms)
  empty_duration=$((empty_finished_ms - RUN_STARTED_MS))
  [ "$empty_duration" -ge 0 ] || empty_duration=0
  empty_rc=0
  printf 'FM_TEST_SUMMARY total=0 failed=0 skipped_gate=0 duration_ms=%s\n' "$empty_duration"
  # The budget covers the whole invocation, so a selection phase that outran it
  # still fails - reporting zero work is not the same as reporting no time.
  if [ -n "$MAX_WALL_MS" ]; then
    printf 'FM_TEST_BUDGET max_wall_ms=%s duration_ms=%s\n' "$MAX_WALL_MS" "$empty_duration"
    if [ "$empty_duration" -gt "$MAX_WALL_MS" ]; then
      log "wall-clock budget exceeded: ${empty_duration}ms > ${MAX_WALL_MS}ms for $SELECTION_DESC"
      empty_rc=1
    fi
  fi
  if [ -n "$JSON_PATH" ]; then
    empty_rec=$(mktemp)
    empty_fam=$(mktemp)
    : >"$empty_rec"
    : >"$empty_fam"
    empty_finished_iso=$(now_iso)
    mkdir -p "$(dirname "$JSON_PATH")"
    write_json_artifact "$JSON_PATH" "$RUN_STARTED_ISO" "$empty_finished_iso" \
      "fm-test-run-${RUN_STARTED_MS}-$$" 0 0 0 "$empty_duration" \
      "$SELECTION_DESC" "$empty_rec" "$empty_fam"
    rm -f "$empty_rec" "$empty_fam"
  fi
  exit "$empty_rc"
fi

# Verify selected scripts exist before starting.
for s in "${SCRIPTS[@]}"; do
  [ -f "$s" ] || die "test script not found: $s"
  [ -x "$s" ] || [ -r "$s" ] || die "test script not readable: $s"
done

# Plain --changed and a plain list of script paths both use the bounded
# representative-suite scheduler; numeric --jobs retains the strict all-script
# admission rule below. Naming scripts is how a local verification round asks
# for exactly those subjects, so it gets bounded concurrency rather than a
# serial chain of separate runs.
# The curated selections stay untouched: --lane composes CI shards whose serial
# lane must stay strictly serial, --family is what the required Herdr lane runs,
# and --all is a deliberate complete regression. An environment-supplied
# automatic ceiling also opts --all/--family into the same phased scheduler.
AUTO_CONCURRENCY=0
AUTO_CHANGED_RETRY_ELIGIBLE=0
HOST_LOAD5=0
HOST_CPUS=$(cpu_count)
if { [ "$MODE" = changed ] || [ "$MODE" = scripts ] ||
     { [ -n "${FM_TEST_RUN_AUTO_JOBS_MAX:-}" ] && { [ "$MODE" = all ] || [ "$MODE" = family ]; }; }; } &&
   [ "$JOBS_EXPLICIT" -eq 0 ]; then
  AUTO_CHANGED_RETRY_ELIGIBLE=1
  HOST_LOAD5=$(load5)
  if [ "$MODE" = changed ] && [ "${#SCRIPTS[@]}" -gt 0 ] && [ "$PER_SCRIPT_TIMEOUT_SECS" -eq 0 ]; then
    PER_SCRIPT_TIMEOUT_SECS=$(load_scaled_timeout_secs "$CHANGED_DEFAULT_TIMEOUT_SECS" "$HOST_LOAD5" "$HOST_CPUS")
    WATCH_TRIAGE_PER_SCRIPT_TIMEOUT_SECS=$(load_scaled_timeout_secs "$CHANGED_WATCH_TRIAGE_TIMEOUT_SECS" "$HOST_LOAD5" "$HOST_CPUS")
    WATCH_TRIAGE_WAITS_PER_SCRIPT_TIMEOUT_SECS=$(load_scaled_timeout_secs "$CHANGED_WATCH_TRIAGE_WAITS_TIMEOUT_SECS" "$HOST_LOAD5" "$HOST_CPUS")
    CAPTAIN_HOLD_PER_SCRIPT_TIMEOUT_SECS=$(load_scaled_timeout_secs "$CHANGED_CAPTAIN_HOLD_TIMEOUT_SECS" "$HOST_LOAD5" "$HOST_CPUS")
  fi
  auto_admissible=0
  for s in "${SCRIPTS[@]}"; do
    script_allows_concurrency "$s" && auto_admissible=$((auto_admissible + 1))
  done
  if [ "$auto_admissible" -gt 1 ]; then
    JOBS=$HOST_CPUS
    [ "$JOBS" -le "$AUTO_JOBS_MAX" ] || JOBS=$AUTO_JOBS_MAX
    [ "$JOBS" -ge 1 ] || JOBS=1
    JOBS=$(load_scaled_jobs "$JOBS" "$HOST_LOAD5" "$HOST_CPUS")
    [ "$JOBS" -eq 1 ] || AUTO_CONCURRENCY=1
  fi
  printf 'FM_TEST_HOST_LOAD load5=%s cpus=%s jobs=%s per_script_timeout_secs=%s watch_triage_timeout_secs=%s watch_triage_waits_timeout_secs=%s captain_hold_timeout_secs=%s\n' \
    "$HOST_LOAD5" "$HOST_CPUS" "$JOBS" "$PER_SCRIPT_TIMEOUT_SECS" \
    "${WATCH_TRIAGE_PER_SCRIPT_TIMEOUT_SECS:-$PER_SCRIPT_TIMEOUT_SECS}" \
    "${WATCH_TRIAGE_WAITS_PER_SCRIPT_TIMEOUT_SECS:-$PER_SCRIPT_TIMEOUT_SECS}" \
    "${CAPTAIN_HOLD_PER_SCRIPT_TIMEOUT_SECS:-$PER_SCRIPT_TIMEOUT_SECS}"
fi
if [ "$JOBS" -gt 1 ] || [ "$MODE" = changed ] || [ "$MODE" = scripts ]; then
  SELECTION_DESC="${SELECTION_DESC};jobs=$JOBS"
fi

# An explicit --jobs names a concurrency for exactly the selection given, so an
# unproven script in it is a refusal rather than something to schedule around.
if [ "$JOBS" -gt 1 ] && [ "$AUTO_CONCURRENCY" -eq 0 ]; then
  # A single heavy suite can occupy a whole serial shard. Its family may have
  # a separate concurrency proof, but that never changes this lane's contract.
  if [ "$MODE" = lane ]; then
    case "$LANE" in
      portable-serial|portable-serial-*) die "--jobs $JOBS refused: portable serial lanes stay serial; use --jobs 1" ;;
    esac
  fi
  for s in "${SCRIPTS[@]}"; do
    if ! script_allows_concurrency "$s"; then
      die "--jobs $JOBS refused: $s is not in the proven-isolated set (see bin/fm-test-isolation-proof.sh --list) and its family has no recorded concurrent proof. Unproven stateful scripts stay serial."
    fi
    if ! is_proven_isolated_script "$s"; then
      family=$(family_for_basename "$(basename "$s")")
      family_jobs_max=$(concurrent_safe_family_jobs_max "$family")
      [ "$JOBS" -le "$family_jobs_max" ] \
        || die "--jobs $JOBS refused: family $family is proven only up to $family_jobs_max concurrent workers"
    fi
  done
fi

# Split the run into proven concurrent phases and an unproven remainder.
# Individually proven scripts share one phase. Scripts admitted only by a family
# proof get a separate phase per family, because that proof establishes safety
# only among members of that family. The serial remainder runs after every
# concurrent phase, never beside another test.
CONCURRENT_SCRIPTS=()
SERIAL_TAIL_SCRIPTS=()
CONCURRENT_PHASE_BREAK=__fm_test_concurrent_phase_break__
if [ "$JOBS" -gt 1 ]; then
  SCHEDULE_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-test-sched.XXXXXX")
  : >"$SCHEDULE_TMP"
  for s in "${SCRIPTS[@]}"; do
    if script_allows_concurrency "$s"; then
      if is_proven_isolated_script "$s"; then
        phase=0
      else
        family=$(family_for_basename "$(basename "$s")")
        phase=1
        while IFS= read -r admitted_family; do
          [ "$family" = "$admitted_family" ] && break
          phase=$((phase + 1))
        done < <(list_concurrent_safe_families)
      fi
      # Longest first within each isolation phase: workers are handed scripts
      # in order, so starting the longest last strands it at the tail.
      printf '%s\t%s\t%s\n' "$phase" "$(portable_serial_weight_for "$s")" "$s" >>"$SCHEDULE_TMP"
    else
      SERIAL_TAIL_SCRIPTS+=("$s")
    fi
  done
  previous_phase=
  while IFS=$'\t' read -r phase _weight s; do
    [ -n "$s" ] || continue
    if [ -n "$previous_phase" ] && [ "$phase" != "$previous_phase" ]; then
      CONCURRENT_SCRIPTS+=("$CONCURRENT_PHASE_BREAK")
    fi
    CONCURRENT_SCRIPTS+=("$s")
    previous_phase=$phase
  done < <(LC_ALL=C sort -t"$(printf '\t')" -k1,1n -k2,2nr -k3,3 "$SCHEDULE_TMP")
  rm -f "$SCHEDULE_TMP"
fi

if [ "$PER_SCRIPT_TIMEOUT_SECS" -gt 0 ]; then
  [ -r "$ROOT/bin/fm-timeout-lib.sh" ] || die "per-script timeout helper not found: bin/fm-timeout-lib.sh"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$ROOT/bin/fm-timeout-lib.sh"
fi

RUN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run.XXXXXX") || die "could not create run temp dir"
RUN_TMP=$(cd -P -- "$RUN_TMP" && pwd -P) || die "could not resolve run temp dir"
# Publishes this run root to a later run's stale sweep (tests/lib.sh
# fm_test_run_roots), so the marker must survive until the run root is removed.
: > "$RUN_TMP/.fm-test-run-root" || die "could not mark run temp dir"
RECORDS="$RUN_TMP/records.tsv"
FAMILIES_TSV="$RUN_TMP/families.tsv"
: >"$RECORDS"
declare -a WORKER_PIDS=()
declare -a WORKER_IDX=()
declare -a WORKER_SCRIPTS=()

# Fixture homes a suite killed past the TERM grace can leave a detached
# primary-watchdog loop under. Each script's TMPDIR is inside this run root, so
# a run-scoped reap reaches every script without touching a sibling run's loops.
# shellcheck disable=SC2329 # Reached from the EXIT cleanup trap.
run_fixture_watchdog_pids() {
  local pid env_home
  for pid in $(pgrep -f 'fm-primary-watchdog\.sh' 2>/dev/null || true); do
    [ "$pid" != "$$" ] || continue
    tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q 'fm-primary-watchdog\.sh run' || continue
    env_home=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^FM_HOME=//p' | head -n 1)
    case "$env_home" in "$RUN_TMP"|"$RUN_TMP"/*) printf '%s\n' "$pid" ;; esac
  done
}

# shellcheck disable=SC2329 # Reached from the EXIT cleanup trap.
reap_run_fixture_watchdogs() {
  local pids pid i=0
  pids=$(run_fixture_watchdog_pids)
  [ -n "$pids" ] || return 0
  for pid in $pids; do kill -TERM "$pid" 2>/dev/null || true; done
  while [ "$i" -lt 20 ]; do
    sleep 0.1
    pids=$(run_fixture_watchdog_pids)
    [ -n "$pids" ] || return 0
    i=$((i + 1))
  done
  for pid in $pids; do kill -KILL "$pid" 2>/dev/null || true; done
}

# Invoked indirectly by the EXIT trap below. Suites can leave read-only
# directories under the run root, so restore owner write first, and never let a
# cleanup failure under set -e replace the suite's aggregate exit status.
# shellcheck disable=SC2329
cleanup_run() {
  # A stop signal runs this trap from inside bash's signal handling, where a
  # command substitution can hang past the caller's kill deadline.
  RUN_TMP="$RUN_TMP" "$BASH" -c "$REAP_PROGRAM" || true
  chmod -R u+w "$RUN_TMP" 2>/dev/null || true
  rm -rf "$RUN_TMP" 2>/dev/null || true
}

REAP_PROGRAM="$(declare -f run_fixture_watchdog_pids reap_run_fixture_watchdogs)
reap_run_fixture_watchdogs"
trap cleanup_run EXIT

RUN_ID="fm-test-run-${RUN_STARTED_MS}-$$"
TOTAL=0
FAILED=0
SKIPPED_GATE=0
AGG_RC=0

# Family accumulators as TSV lines updated in-memory via temp files.
# family -> count, duration_ms, failed
family_bump() {
  local fam=$1 dur=$2 failed_delta=$3
  local line name count duration failed_count rest
  local found=0
  local tmp="$RUN_TMP/families.new"
  : >"$tmp"
  if [ -s "$FAMILIES_TSV" ]; then
    while IFS= read -r line; do
      name=${line%%$'\t'*}
      rest=${line#*$'\t'}
      count=${rest%%$'\t'*}
      rest=${rest#*$'\t'}
      duration=${rest%%$'\t'*}
      failed_count=${rest#*$'\t'}
      if [ "$name" = "$fam" ]; then
        count=$((count + 1))
        duration=$((duration + dur))
        failed_count=$((failed_count + failed_delta))
        found=1
      fi
      printf '%s\t%s\t%s\t%s\n' "$name" "$count" "$duration" "$failed_count" >>"$tmp"
    done <"$FAMILIES_TSV"
  fi
  if [ "$found" -eq 0 ]; then
    printf '%s\t%s\t%s\t%s\n' "$fam" 1 "$dur" "$failed_delta" >>"$tmp"
  fi
  mv "$tmp" "$FAMILIES_TSV"
}

# Inverse of family_bump, for retracting one script's already-recorded
# contribution (count, duration, failed) before recording its token-free
# retry result in its place.
family_unbump() {
  local fam=$1 dur=$2 failed_delta=$3
  local line name count duration failed_count rest
  local tmp="$RUN_TMP/families.new"
  : >"$tmp"
  [ -s "$FAMILIES_TSV" ] || return 0
  while IFS= read -r line; do
    name=${line%%$'\t'*}
    rest=${line#*$'\t'}
    count=${rest%%$'\t'*}
    rest=${rest#*$'\t'}
    duration=${rest%%$'\t'*}
    failed_count=${rest#*$'\t'}
    if [ "$name" = "$fam" ]; then
      count=$((count - 1))
      duration=$((duration - dur))
      failed_count=$((failed_count - failed_delta))
      [ "$count" -ge 0 ] || count=0
      [ "$duration" -ge 0 ] || duration=0
      [ "$failed_count" -ge 0 ] || failed_count=0
    fi
    printf '%s\t%s\t%s\t%s\n' "$name" "$count" "$duration" "$failed_count" >>"$tmp"
  done <"$FAMILIES_TSV"
  mv "$tmp" "$FAMILIES_TSV"
}

# Remove <script>'s existing RECORDS entry (and its family/TOTAL/FAILED
# contribution) so a token-free retry can record its replacement result in
# its place instead of double-counting the script.
retry_purge_record() {
  local script=$1
  local tmp="$RUN_TMP/records.filtered"
  local rscript rfamily rexpected rrc rdur rgate
  : >"$tmp"
  while IFS=$'\t' read -r rscript rfamily rexpected rrc rdur rgate; do
    if [ "$rscript" = "$script" ]; then
      local failed_delta=0
      [ "$rrc" -ne 0 ] && failed_delta=1
      family_unbump "$rfamily" "$rdur" "$failed_delta"
      TOTAL=$((TOTAL - 1))
      [ "$failed_delta" -eq 0 ] || FAILED=$((FAILED - 1))
      continue
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$rscript" "$rfamily" "$rexpected" "$rrc" "$rdur" "$rgate" >>"$tmp"
  done <"$RECORDS"
  mv "$tmp" "$RECORDS"
}

record_script_result() {
  local script=$1 rc=$2 duration=$3 out=$4 end_iso=$5
  local base family expected gate_skip gate_reason fail_delta
  base=$(basename "$script")
  family=$(family_for_basename "$base")
  expected=$(expected_gate_skip_for_family "$family")

  if [ -n "$FAIL_ON_GATE_SKIP" ] && detect_gate_skip_token "$out" "$FAIL_ON_GATE_SKIP"; then
    log "required gate skip token seen in $script: skip: $FAIL_ON_GATE_SKIP"
    rc=1
  fi

  gate_skip=false
  gate_reason=
  if [ "$rc" -eq 0 ] && detect_gate_skip "$out"; then
    gate_skip=true
    gate_reason=$(gate_skip_reason "$out")
    SKIPPED_GATE=$((SKIPPED_GATE + 1))
    # A capability skip is the runner's only record of what this host could not
    # exercise, so name it rather than leaving a silent green.
    log "gate skip: $script: ${gate_reason:-<no reason given>}"
  fi

  printf 'FM_TEST_END %s %s exit=%s duration_ms=%s gate_skip=%s\n' \
    "$end_iso" "$script" "$rc" "$duration" "$gate_skip"

  fail_delta=0
  if [ "$rc" -ne 0 ]; then
    FAILED=$((FAILED + 1))
    fail_delta=1
    [ "$DIAGNOSE_QUARANTINED" -eq 1 ] || AGG_RC=1
  fi
  if [ "$DIAGNOSE_QUARANTINED" -eq 1 ]; then
    report_quarantine_signature "$script" "$rc" "$out"
  fi

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$script" "$family" "$expected" "$rc" "$duration" "$gate_skip" "$gate_reason" >>"$RECORDS"
  family_bump "$family" "$duration" "$fail_delta"
  TOTAL=$((TOTAL + 1))
}

# Run <script>, capturing output to <out>. <stream> 1 also echoes it live.
# <id> only has to be unique within this run. When PER_SCRIPT_TIMEOUT_SECS is
# positive, a script that outruns it is terminated and reported as exit 124: a
# hung script must become a bounded failure rather than an unbounded suite,
# because an unbounded suite is what silently outruns its caller's budget.
run_script_bounded() {  # <script> <out> <stream> <id>
  local script=$1 out=$2 stream=$3 id=$4
  # Declaring the variables local first keeps the helper's export scoped to this
  # call and its child script, so the runner's own environment is left as the
  # caller had it.
  local GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM
  # shellcheck source=tests/git-config-helpers.sh
  . "$ROOT/tests/git-config-helpers.sh" || return
  local rc bound=$PER_SCRIPT_TIMEOUT_SECS
  : "$id"
  if [ -n "$WATCH_TRIAGE_PER_SCRIPT_TIMEOUT_SECS" ] && [ "$(basename "$script")" = fm-watch-triage.test.sh ]; then
    bound=$WATCH_TRIAGE_PER_SCRIPT_TIMEOUT_SECS
  elif [ -n "$WATCH_TRIAGE_WAITS_PER_SCRIPT_TIMEOUT_SECS" ] && [ "$(basename "$script")" = fm-watch-triage-waits.test.sh ]; then
    bound=$WATCH_TRIAGE_WAITS_PER_SCRIPT_TIMEOUT_SECS
  elif [ -n "$CAPTAIN_HOLD_PER_SCRIPT_TIMEOUT_SECS" ] && [ "$(basename "$script")" = fm-captain-hold-lifecycle.test.sh ]; then
    bound=$CAPTAIN_HOLD_PER_SCRIPT_TIMEOUT_SECS
  fi
  set +e
  if [ "$stream" -eq 1 ]; then
    if [ "$bound" -gt 0 ]; then
      # Expansion is intentionally deferred to the child bash passed to -c.
      # shellcheck disable=SC2016
      fm_run_timed "$bound" bash -c \
        'bash "$1" 2>&1 | tee "$2"; exit "${PIPESTATUS[0]}"' _ "$script" "$out"
      rc=$?
    else
      bash "$script" 2>&1 | tee "$out"
      rc=${PIPESTATUS[0]}
    fi
  elif [ "$bound" -gt 0 ]; then
    fm_run_timed "$bound" bash "$script" >"$out" 2>&1
    rc=$?
  else
    bash "$script" >"$out" 2>&1
    rc=$?
  fi
  if [ "$bound" -gt 0 ] && [ "$rc" -eq 124 ]; then
    printf 'not ok - %s exceeded the per-script bound of %ss and was terminated\n' \
      "$script" "$bound" >>"$out"
    [ "$stream" -eq 1 ] && tail -1 "$out"
  fi
  return "$rc"
}

run_one_serial() {
  local script=$1
  local base family expected out begin_iso begin_ms end_ms end_iso duration rc work
  base=$(basename "$script")
  family=$(family_for_basename "$base")
  expected=$(expected_gate_skip_for_family "$family")
  out="$RUN_TMP/out.$TOTAL"
  work="$RUN_TMP/s$TOTAL"
  # Run-scoped TMPDIR like the concurrent worker's, so cleanup_run's watchdog
  # reap reaches a serial script killed past its TERM grace.
  mkdir -p "$work/tmp"
  chmod 0700 "$work" "$work/tmp" || die "could not chmod 0700 serial root $work"
  begin_iso=$(now_iso)
  begin_ms=$(now_ms)

  printf 'FM_TEST_BEGIN %s %s family=%s expected_gate_skip=%s\n' \
    "$begin_iso" "$script" "$family" "$expected"

  set +e
  # Stream live output while retaining a copy for gate-skip detection.
  # shellcheck disable=SC2030 # TMPDIR/TMP scoped deliberately to this script subshell.
  (
    export TMPDIR="$work/tmp"
    export TMP="$work/tmp"
    export FM_TEST_RUN_ROOT="$RUN_TMP"
    run_script_bounded "$script" "$out" 1 "s$TOTAL"
  )
  rc=$?
  set -e
  : "${rc:=1}"

  end_ms=$(now_ms)
  end_iso=$(now_iso)
  duration=$((end_ms - begin_ms))
  if [ "$duration" -lt 0 ]; then
    duration=0
  fi
  record_script_result "$script" "$rc" "$duration" "$out" "$end_iso"
}

if [ "$JOBS" -eq 1 ]; then
  for script in "${SCRIPTS[@]}"; do
    run_one_serial "$script"
    if [ "$FAIL_FAST" -eq 1 ] && [ "$FAILED" -gt 0 ]; then
      log "fail-fast: stopping after first failing script ($script)"
      break
    fi
  done
else
  # Bounded concurrent execution for admitted scripts. Each worker gets a
  # private mode-0700 TMPDIR so mktemp roots cannot collide. Native Windows
  # Bash layers report synthetic POSIX modes, so retain chmod there but enforce
  # its observed mode only where the host reports real POSIX permissions.
  # Retries are never used as a green strategy.
  worker_n=0
  active_workers=0

  worker_root_mode_is_enforceable() {
    case "$(uname -s)" in
      MINGW*|MSYS*) return 1 ;;
      *) return 0 ;;
    esac
  }

  wait_one_job_worker() {
    local slot=$1 pid idx work script rc duration mode out end_iso
    pid=${WORKER_PIDS[$slot]}
    idx=${WORKER_IDX[$slot]}
    script=${WORKER_SCRIPTS[$slot]}
    set +e
    wait "$pid"
    set -e
    unset 'WORKER_PIDS[slot]'
    unset 'WORKER_IDX[slot]'
    unset 'WORKER_SCRIPTS[slot]'
    active_workers=$((active_workers - 1))
    work="$RUN_TMP/w$idx"
    rc=$(cat "$work/exit" 2>/dev/null || echo 1)
    duration=$(cat "$work/duration_ms" 2>/dev/null || echo 0)
    out="$work/output"
    end_iso=$(now_iso)
    # Replay captured output after the worker finishes so markers stay ordered.
    if [ -s "$out" ]; then
      cat "$out"
    fi
    if worker_root_mode_is_enforceable; then
      mode=$(stat -c %a "$work" 2>/dev/null || /usr/bin/stat -f %Lp "$work" 2>/dev/null || echo unknown)
      case "$mode" in
        700|0700) ;;
        *)
          log "isolation failure: worker root mode is $mode, expected 0700 ($work)"
          rc=1
          ;;
      esac
    fi
    record_script_result "$script" "$rc" "$duration" "$out" "$end_iso"
  }

  worker_pid_is_running() {
    local want=$1 running inventory="$RUN_TMP/running-pids"
    # Keep `jobs` in this shell. A process substitution runs it in a subshell
    # without this shell's job table on Bash 3.2/5.x, falsely reporting every
    # worker complete and making the scheduler wait for the oldest PID.
    jobs -r -p >"$inventory"
    while IFS= read -r running; do
      [ "$running" = "$want" ] && return 0
    done <"$inventory"
    return 1
  }

  wait_one_completed_job_worker() {
    local slot work
    while :; do
      for slot in "${!WORKER_PIDS[@]}"; do
        work="$RUN_TMP/w${WORKER_IDX[$slot]}"
        if [ -f "$work/exit" ] || ! worker_pid_is_running "${WORKER_PIDS[$slot]}"; then
          wait_one_job_worker "$slot"
          return
        fi
      done
      sleep 0.01
    done
  }

  for script in "${CONCURRENT_SCRIPTS[@]+"${CONCURRENT_SCRIPTS[@]}"}"; do
    if [ "$FAIL_FAST" -eq 1 ] && [ "$FAILED" -gt 0 ]; then
      log "fail-fast: not scheduling remaining scripts after a failure"
      break
    fi
    if [ "$script" = "$CONCURRENT_PHASE_BREAK" ]; then
      while [ "$active_workers" -gt 0 ]; do
        wait_one_completed_job_worker
      done
      continue
    fi
    phase_jobs=$JOBS
    if ! is_proven_isolated_script "$script"; then
      family_jobs_max=$(concurrent_safe_family_jobs_max "$(family_for_basename "$(basename "$script")")")
      [ "$phase_jobs" -le "$family_jobs_max" ] || phase_jobs=$family_jobs_max
    fi
    while [ "$active_workers" -ge "$phase_jobs" ]; do
      wait_one_completed_job_worker
    done
    worker_n=$((worker_n + 1))
    work="$RUN_TMP/w$worker_n"
    mkdir -p "$work/tmp"
    chmod 0700 "$work" "$work/tmp" || die "could not chmod 0700 worker root $work"
    base=$(basename "$script")
    family=$(family_for_basename "$base")
    expected=$(expected_gate_skip_for_family "$family")
    printf 'FM_TEST_BEGIN %s %s family=%s expected_gate_skip=%s\n' \
      "$(now_iso)" "$script" "$family" "$expected"
    # shellcheck disable=SC2031 # TMPDIR/TMP scoped deliberately to this worker subshell.
    (
      trap - EXIT HUP INT TERM
      set +e
      export TMPDIR="$work/tmp"
      export TMP="$work/tmp"
      export FM_TEST_RUN_ROOT="$RUN_TMP"
      unset FM_HOME FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_ROOT_OVERRIDE \
        FM_PROJECTS_OVERRIDE FM_CONFIG_OVERRIDE FM_BACKEND 2>/dev/null || true
      cd "$ROOT" || exit 1
      begin_ms=$(now_ms)
      set +e
      run_script_bounded "$script" "$work/output" 0 "w$worker_n"
      rc=$?
      set -e
      end_ms=$(now_ms)
      duration=$((end_ms - begin_ms))
      if [ "$duration" -lt 0 ]; then
        duration=0
      fi
      printf '%s\n' "$duration" >"$work/duration_ms"
      printf '%s\n' "$rc" >"$work/exit"
      exit 0
    ) &
    worker_pid=$!
    WORKER_PIDS[worker_n]=$worker_pid
    WORKER_IDX[worker_n]=$worker_n
    WORKER_SCRIPTS[worker_n]=$script
    active_workers=$((active_workers + 1))
  done
  while [ "$active_workers" -gt 0 ]; do
    wait_one_completed_job_worker
  done
  # Unproven remainder, after every concurrent worker has finished.
  for script in "${SERIAL_TAIL_SCRIPTS[@]+"${SERIAL_TAIL_SCRIPTS[@]}"}"; do
    if [ "$FAIL_FAST" -eq 1 ] && [ "$FAILED" -gt 0 ]; then
      log "fail-fast: not scheduling remaining scripts after a failure"
      break
    fi
    run_one_serial "$script"
  done
fi

# Token-free retry (P2 item 3, data/ci-pipeline-review-scout/report.md): when
# an automatic --changed run's only failures are exit=124 timeouts or scripts
# in the declared load-sensitive set, host contention -- not a real
# regression -- is the more plausible cause. Wait (bounded) for load5 to drop
# back under cpus, then re-run exactly those scripts once, serially, before
# returning non-zero: no agent round-trip, and a run carrying any other kind
# of failure never qualifies, so a genuine red still returns fast. No gate
# changes: the run still fails if the re-check fails.
if [ "$AUTO_CHANGED_RETRY_ELIGIBLE" -eq 1 ] && [ "$MODE" = changed ] && [ "$FAILED" -gt 0 ]; then
  RETRY_CANDIDATES=()
  retry_all_eligible=1
  while IFS=$'\t' read -r rscript _rfamily _rexpected rrc _rdur _rgate; do
    [ "$rrc" -ne 0 ] || continue
    if [ "$rrc" -eq 124 ] || is_load_sensitive_script "$rscript"; then
      RETRY_CANDIDATES+=("$rscript")
    else
      retry_all_eligible=0
    fi
  done <"$RECORDS"
  if [ "$retry_all_eligible" -eq 1 ] && [ "${#RETRY_CANDIDATES[@]}" -gt 0 ]; then
    log "token-free retry: waiting for load5 < cpus ($HOST_CPUS) to re-run ${#RETRY_CANDIDATES[@]} load-plausible failure(s): ${RETRY_CANDIDATES[*]}"
    retry_waited=0
    RETRY_LOAD5=$(load5)
    while :; do
      RETRY_LOAD5=$(load5)
      awk -v l="$RETRY_LOAD5" -v c="$HOST_CPUS" 'BEGIN { exit !(l + 0 < c) }' </dev/null && break
      [ "$retry_waited" -lt "$HOST_LOAD_RETRY_WAIT_MAX_SECS" ] || break
      sleep "$HOST_LOAD_RETRY_POLL_SECS"
      retry_waited=$((retry_waited + HOST_LOAD_RETRY_POLL_SECS))
    done
    log "token-free retry: re-running after ${retry_waited}s wait (load5=$RETRY_LOAD5, cpus=$HOST_CPUS)"
    for retry_script in "${RETRY_CANDIDATES[@]}"; do
      retry_purge_record "$retry_script"
      run_one_serial "$retry_script"
    done
    [ "$FAILED" -eq 0 ] && AGG_RC=0
  fi
fi

RUN_FINISHED_ISO=$(now_iso)
RUN_FINISHED_MS=$(now_ms)
RUN_DURATION=$((RUN_FINISHED_MS - RUN_STARTED_MS))
if [ "$RUN_DURATION" -lt 0 ]; then
  RUN_DURATION=0
fi

printf 'FM_TEST_SUMMARY total=%s failed=%s skipped_gate=%s duration_ms=%s\n' \
  "$TOTAL" "$FAILED" "$SKIPPED_GATE" "$RUN_DURATION"

if [ -s "$FAMILIES_TSV" ]; then
  # Stable family summary order by name.
  sort -t$'\t' -k1,1 "$FAMILIES_TSV" | while IFS=$'\t' read -r name count duration failed_count; do
    printf 'FM_TEST_SUMMARY_FAMILY family=%s count=%s duration_ms=%s failed=%s\n' \
      "$name" "$count" "$duration" "$failed_count"
  done
fi

# Slowest scripts (top 15) from records.
if [ -s "$RECORDS" ]; then
  rank=1
  sort -t$'\t' -k5,5nr "$RECORDS" | head -n 15 | while IFS=$'\t' read -r path _family _expected _rc duration _gate; do
    printf 'FM_TEST_SLOWEST rank=%s script=%s duration_ms=%s\n' \
      "$rank" "$path" "$duration"
    rank=$((rank + 1))
  done
fi

if [ -n "$JSON_PATH" ]; then
  mkdir -p "$(dirname "$JSON_PATH")"
  # Families file may be unsorted; write_json reads as-is (deterministic sort in python).
  if [ -s "$FAMILIES_TSV" ]; then
    sort -t$'\t' -k1,1 "$FAMILIES_TSV" -o "$FAMILIES_TSV"
  else
    : >"$FAMILIES_TSV"
  fi
  set +e
  write_json_artifact "$JSON_PATH" \
    "$RUN_STARTED_ISO" "$RUN_FINISHED_ISO" "$RUN_ID" \
    "$TOTAL" "$FAILED" "$SKIPPED_GATE" "$RUN_DURATION" \
    "$SELECTION_DESC" "$RECORDS" "$FAMILIES_TSV"
  json_rc=$?
  set -e
  if [ "$json_rc" -eq 0 ]; then
    log "wrote timing artifact: $JSON_PATH"
  else
    log "timing artifact finalization failed: $JSON_PATH"
    AGG_RC=1
  fi
fi

if [ -n "$MAX_WALL_MS" ]; then
  printf 'FM_TEST_BUDGET max_wall_ms=%s duration_ms=%s\n' "$MAX_WALL_MS" "$RUN_DURATION"
  if [ "$RUN_DURATION" -gt "$MAX_WALL_MS" ]; then
    log "wall-clock budget exceeded: ${RUN_DURATION}ms > ${MAX_WALL_MS}ms for $SELECTION_DESC"
    AGG_RC=1
  fi
fi

exit "$AGG_RC"
