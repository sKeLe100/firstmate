#!/usr/bin/env bash
# Behavior tests for bin/fm-opencode-composer-canary.sh, the OpenCode
# composer-update canary.
#
# The case that matters most is the one that stalled the fleet on 2026-11-27: an
# OpenCode release redrew the status/composer rail, every idle OpenCode lane
# then refused to exit or park, and panes piled up until the classifier was fixed
# (PRs 346 and 353). A canary must notice a changed installed version, run the
# composer matrix once, and report exactly one line naming the version and the
# result. It must also stay silent when nothing changed, update its last-good
# record only on a pass, and never let a broken composer read block dispatch.
# Every case uses a synthetic OpenCode binary on PATH and a synthetic matrix
# guard in a fixture tree, so no case launches a real harness.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CANARY="$ROOT/bin/fm-opencode-composer-canary.sh"
TMP_ROOT=$(fm_test_tmproot fm-opencode-composer-canary)

export FM_TEST_OPENCODE_CANARY_SKIP=0

# The canary only requires tmux to exist; the synthetic matrix never calls it.
mkdir -p "$TMP_ROOT/toolbin"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP_ROOT/toolbin/tmux"
chmod 0755 "$TMP_ROOT/toolbin/tmux"
BASE_PATH="$TMP_ROOT/toolbin:/usr/bin:/bin"

# make_opencode <root> <version-output> <exit>: a synthetic `opencode` in
# <root>/bin that answers --version with the given text and status.
make_opencode() {
  local bin="$1/bin/opencode" text=$2 status=${3:-0}
  mkdir -p "$1/bin"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'printf %s %q\n' "'%s\\n'" "$text"
    printf 'exit %s\n' "$status"
  } > "$bin"
  chmod 0755 "$bin"
}

# make_matrix <root> <shell body>: the matrix guard in <root>'s fixture tree.
make_matrix() {
  local path="$1/tree/tests/fm-composer-matrix-live-e2e.test.sh"
  mkdir -p "$(dirname "$path")"
  printf '#!/usr/bin/env bash\n%s\n' "$2" > "$path"
  chmod 0755 "$path"
}

# run_canary <root> <out> [<env assignment...>]: run one check against the
# case's private config, PATH, and fixture tree, returning the exit status.
run_canary() {
  local root=$1 out=$2 status=0
  shift 2
  env PATH="$root/bin:$BASE_PATH" FM_CONFIG_OVERRIDE="$root/cfg" FM_ROOT_OVERRIDE="$root/tree" \
    "$@" "$CANARY" check >"$out" 2>&1 || status=$?
  printf '%s\n' "$status"
}

make_cfg() {
  local dir=$1 version=${2:-}
  mkdir -p "$dir"
  [ -z "$version" ] || printf '%s\n' "$version" > "$dir/opencode-last-good-version"
  printf '%s\n' "$dir"
}

record_of() {
  cat "$1/opencode-last-good-version" 2>/dev/null || true
}

# new_case <name> <last-good> <installed>: print the root of a fresh case.
new_case() {
  local root="$TMP_ROOT/$1"
  make_cfg "$root/cfg" "$2" >/dev/null
  make_opencode "$root" "$3"
  printf '%s\n' "$root"
}

# check_report <root> <expected line fragment> <expected record> [<env...>]
check_report() {
  local root=$1 expected=$2 record=$3 out status
  shift 3
  out="$root/out.txt"
  status=$(run_canary "$root" "$out" "$@")
  expect_code 0 "$status" "canary check"
  assert_equals 1 "$(grep -Ec '^(BOOTSTRAP_INFO: )?OPENCODE_CANARY:' "$out" || true)" "expected exactly one line: $(cat "$out")"
  assert_contains "$(cat "$out")" "$expected" "unexpected canary line"
  assert_equals "$record" "$(record_of "$root/cfg")" "unexpected last-good record"
}

# --- 1. the regression: a changed version must be verified and reported -------

test_unchanged_version_is_silent_and_runs_no_matrix() {
  local root out status
  root=$(new_case unchanged 1.19.5 1.19.5)
  make_matrix "$root" "printf ran > '$root/matrix-ran'"
  out="$root/out.txt"

  status=$(run_canary "$root" "$out")
  expect_code 0 "$status" "unchanged version check"
  [ ! -s "$out" ] || fail "an unchanged version printed something: $(cat "$out")"
  [ ! -e "$root/matrix-ran" ] || fail "an unchanged version still ran the composer matrix"
  assert_equals 1.19.5 "$(record_of "$root/cfg")" "an unchanged version changed the record"
  pass "test_unchanged_version_is_silent_and_runs_no_matrix"
}

test_changed_version_passing_matrix_updates_record() {
  local root
  root=$(new_case pass 1.18.0 1.19.6)
  make_matrix "$root" 'exit 0'
  check_report "$root" "opencode 1.19.6 composer detection passed" 1.19.6
  assert_equals 'BOOTSTRAP_INFO:' "$(cut -d' ' -f1 "$root/out.txt")" "a clean pass was not a no-action record"
  pass "test_changed_version_passing_matrix_updates_record"
}

test_composer_misread_reports_failure_with_cause_and_strict_settings() {
  local root
  root=$(new_case misread 1.18.0 1.19.6)
  make_matrix "$root" "printf '%s %s %s %s %s' \"\$FM_COMPOSER_MATRIX_LIVE\" \"\$FM_COMPOSER_MATRIX_HARNESSES\" \"\$CMX_REQUIRE_CURSORLESS_EMPTY\" \"\$FM_COMPOSER_MATRIX_ROUND_TRIP\" \"\$OPENCODE_DISABLE_AUTOUPDATE\" > '$root/guard-env'
echo 'not ok - synthetic misread' >&2
exit 3"
  check_report "$root" "composer detection failed (live composer matrix: synthetic misread); last-good stays 1.18.0 - idle-lane exit and park may refuse" 1.18.0
  assert_equals '1 opencode 1 1 1' "$(cat "$root/guard-env")" "the guard did not receive the strict OpenCode settings with auto-update disabled"
  pass "test_composer_misread_reports_failure_with_cause_and_strict_settings"
}

test_passing_matrix_with_unwritable_record_stays_actionable() {
  local root
  root=$(new_case unwritable 1.18.0 1.19.6)
  make_matrix "$root" 'exit 0'
  printf '#!/usr/bin/env bash\nexit 1\n' > "$root/bin/mv"
  chmod 0755 "$root/bin/mv"
  check_report "$root" "composer detection passed (live composer matrix); could not record it as last-good" 1.18.0
  assert_not_contains "$(cat "$root/out.txt")" "BOOTSTRAP_INFO:" "an unrecorded pass was marked no-action"
  pass "test_passing_matrix_with_unwritable_record_stays_actionable"
}

# --- 2. no verdict, absence, and unreadable input ----------------------------

test_non_detection_failure_is_could_not_run_without_the_lane_warning() {
  local root
  root=$(new_case no-reply 1.18.0 1.19.6)
  make_matrix "$root" "echo 'not ok - synthetic no reply' >&2
exit 1"
  check_report "$root" "canary could not run: synthetic no reply" 1.18.0
  assert_not_contains "$(cat "$root/out.txt")" "may refuse" "a run with no verdict warned about lanes"
  pass "test_non_detection_failure_is_could_not_run_without_the_lane_warning"
}

test_missing_matrix_could_not_run() {
  local root
  root=$(new_case no-guard 1.18.0 1.19.6)
  check_report "$root" "canary could not run: tmux or the live composer matrix is unavailable" 1.18.0
  pass "test_missing_matrix_could_not_run"
}

test_too_little_caller_budget_runs_no_matrix() {
  local root
  root=$(new_case short-budget 1.18.0 1.19.6)
  make_matrix "$root" "printf ran > '$root/matrix-ran'"
  check_report "$root" "canary could not run: too little of the startup stage budget is left" 1.18.0 \
    FM_OPENCODE_CANARY_BUDGET=20
  [ ! -e "$root/matrix-ran" ] || fail "the matrix ran without enough budget"
  pass "test_too_little_caller_budget_runs_no_matrix"
}

test_absent_opencode_is_silent() {
  local root out status
  root="$TMP_ROOT/absent"
  make_cfg "$root/cfg" 1.18.0 >/dev/null
  out="$root/out.txt"

  status=$(run_canary "$root" "$out")
  expect_code 0 "$status" "absent OpenCode check"
  [ ! -s "$out" ] || fail "an absent OpenCode binary printed something: $(cat "$out")"
  assert_equals 1.18.0 "$(record_of "$root/cfg")" "an absent OpenCode binary rewrote the record"
  pass "test_absent_opencode_is_silent"
}

test_unreadable_version_is_reported_and_keeps_record() {
  local root
  root=$(new_case unreadable 1.18.0 '')
  make_opencode "$root" '' 1
  check_report "$root" "could not read the installed opencode version" 1.18.0
  pass "test_unreadable_version_is_reported_and_keeps_record"
}

test_timed_out_matrix_could_not_run() {
  local root
  root=$(new_case timeout 1.18.0 1.19.6)
  make_matrix "$root" 'exit 124'
  check_report "$root" "canary could not run: timed out after 90s" 1.18.0
  pass "test_timed_out_matrix_could_not_run"
}

fm_test_run \
  test_unchanged_version_is_silent_and_runs_no_matrix \
  test_changed_version_passing_matrix_updates_record \
  test_passing_matrix_with_unwritable_record_stays_actionable \
  test_composer_misread_reports_failure_with_cause_and_strict_settings \
  test_non_detection_failure_is_could_not_run_without_the_lane_warning \
  test_missing_matrix_could_not_run \
  test_too_little_caller_budget_runs_no_matrix \
  test_absent_opencode_is_silent \
  test_unreadable_version_is_reported_and_keeps_record \
  test_timed_out_matrix_could_not_run
