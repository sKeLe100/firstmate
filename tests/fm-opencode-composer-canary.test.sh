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
# Every case uses a synthetic OpenCode binary and a synthetic matrix command, so
# no case launches a real harness.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CANARY="$ROOT/bin/fm-opencode-composer-canary.sh"
TMP_ROOT=$(fm_test_tmproot fm-opencode-composer-canary)

# make_opencode <dir> <version-output> <exit>: an executable that answers
# --version with the given text and status, standing in for the installed CLI.
make_opencode() {
  local dir=$1 text=$2 status=${3:-0} bin
  mkdir -p "$dir"
  bin="$dir/opencode"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'printf %s %q\n' "'%s\\n'" "$text"
    printf 'exit %s\n' "$status"
  } > "$bin"
  chmod 0755 "$bin"
  printf '%s\n' "$bin"
}

# make_matrix <path> <exit> [<marker>]: a stand-in matrix command that records
# that it ran and exits with the requested status.
make_matrix() {
  local path=$1 status=$2 marker=${3:-}
  {
    printf '#!/usr/bin/env bash\n'
    [ -z "$marker" ] || printf 'printf ran > %q\n' "$marker"
    printf 'exit %s\n' "$status"
  } > "$path"
  chmod 0755 "$path"
}

# run_canary <home> <out> [<env assignment...>]: run one check against a private
# config directory, returning the exit status.
run_canary() {
  local cfg=$1 out=$2 status=0
  shift 2
  env FM_OPENCODE_CANARY_CONFIG_DIR="$cfg" "$@" "$CANARY" check >"$out" 2>&1 || status=$?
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

# --- 1. the regression: a changed version must be verified and reported -------

test_unchanged_version_is_silent_and_runs_no_matrix() {
  local root cfg bin matrix marker out status
  root="$TMP_ROOT/unchanged"
  cfg=$(make_cfg "$root/cfg" 1.19.5)
  bin=$(make_opencode "$root/bin" '1.19.5')
  matrix="$root/matrix.sh"
  marker="$root/matrix-ran"
  make_matrix "$matrix" 0 "$marker"
  out="$root/out.txt"

  status=$(run_canary "$cfg" "$out" FM_OPENCODE_BIN="$bin" \
    FM_OPENCODE_CANARY_LIVE_CMD="$matrix" FM_OPENCODE_CANARY_FIXTURE_CMD="$matrix")
  expect_code 0 "$status" "unchanged version check"
  [ ! -s "$out" ] || fail "an unchanged version printed something: $(cat "$out")"
  [ ! -e "$marker" ] || fail "an unchanged version still ran the composer matrix"
  assert_equals 1.19.5 "$(record_of "$cfg")" "an unchanged version changed the record"
  pass "test_unchanged_version_is_silent_and_runs_no_matrix"
}

test_changed_version_passing_matrix_updates_record() {
  local root cfg bin matrix out status line_count
  root="$TMP_ROOT/pass"
  cfg=$(make_cfg "$root/cfg" 1.18.0)
  bin=$(make_opencode "$root/bin" '1.19.6')
  matrix="$root/matrix.sh"
  make_matrix "$matrix" 0
  out="$root/out.txt"

  status=$(run_canary "$cfg" "$out" FM_OPENCODE_BIN="$bin" \
    FM_OPENCODE_CANARY_LIVE_CMD="$matrix" FM_OPENCODE_CANARY_FIXTURE_CMD="$matrix")
  expect_code 0 "$status" "passing matrix check"
  line_count=$(grep -c '^OPENCODE_CANARY:' "$out" 2>/dev/null || true)
  assert_equals 1 "$line_count" "a passing canary must report exactly one line"
  assert_contains "$(cat "$out")" "opencode 1.19.6 composer detection passed" \
    "the passing line does not name the changed version and result"
  assert_equals 1.19.6 "$(record_of "$cfg")" "a passing matrix did not record the new last-good version"
  pass "test_changed_version_passing_matrix_updates_record"
}

test_changed_version_failing_matrix_reports_once_and_keeps_record() {
  local root cfg bin matrix out status line_count
  root="$TMP_ROOT/fail"
  cfg=$(make_cfg "$root/cfg" 1.18.0)
  bin=$(make_opencode "$root/bin" '1.19.6')
  matrix="$root/matrix.sh"
  make_matrix "$matrix" 1
  out="$root/out.txt"

  status=$(run_canary "$cfg" "$out" FM_OPENCODE_BIN="$bin" \
    FM_OPENCODE_CANARY_LIVE_CMD="$matrix" FM_OPENCODE_CANARY_FIXTURE_CMD="$matrix")
  expect_code 0 "$status" "failing matrix check"
  line_count=$(grep -c '^OPENCODE_CANARY:' "$out" 2>/dev/null || true)
  assert_equals 1 "$line_count" "a failing canary must report exactly one line"
  assert_contains "$(cat "$out")" "opencode 1.19.6 composer detection failed" \
    "the failing line does not name the changed version and result"
  assert_contains "$(cat "$out")" "last-good stays 1.18.0" \
    "the failing line does not say the last-good record was kept"
  assert_equals 1.18.0 "$(record_of "$cfg")" "a failing matrix must keep the previous last-good version"
  pass "test_changed_version_failing_matrix_reports_once_and_keeps_record"
}

# --- 2. fallbacks, absence, and unreadable input -----------------------------

test_fixture_matrix_is_used_when_the_live_guard_cannot_run() {
  local root cfg bin fixture out status
  root="$TMP_ROOT/fixture"
  cfg=$(make_cfg "$root/cfg" 1.18.0)
  bin=$(make_opencode "$root/bin" '1.19.6')
  fixture="$root/fixture.sh"
  make_matrix "$fixture" 0
  out="$root/out.txt"

  status=$(run_canary "$cfg" "$out" FM_OPENCODE_BIN="$bin" \
    FM_OPENCODE_CANARY_LIVE_CMD="$root/no-live-guard" FM_OPENCODE_CANARY_FIXTURE_CMD="$fixture")
  expect_code 0 "$status" "fixture fallback check"
  assert_contains "$(cat "$out")" "fixture composer matrix, live unavailable" \
    "the fallback line does not say the fixture matrix ran"
  assert_equals 1.19.6 "$(record_of "$cfg")" "a passing fixture matrix did not record the new version"
  pass "test_fixture_matrix_is_used_when_the_live_guard_cannot_run"
}

test_no_runnable_matrix_reports_unverified_and_keeps_record() {
  local root cfg bin out status
  root="$TMP_ROOT/unverified"
  cfg=$(make_cfg "$root/cfg" 1.18.0)
  bin=$(make_opencode "$root/bin" '1.19.6')
  out="$root/out.txt"

  status=$(run_canary "$cfg" "$out" FM_OPENCODE_BIN="$bin" \
    FM_OPENCODE_CANARY_LIVE_CMD="$root/no-live" FM_OPENCODE_CANARY_FIXTURE_CMD="$root/no-fixture")
  expect_code 0 "$status" "no-matrix check"
  assert_contains "$(cat "$out")" "opencode 1.19.6 composer detection not verified" \
    "an unverifiable version was not reported"
  assert_equals 1.18.0 "$(record_of "$cfg")" "an unverifiable version overwrote the last-good record"
  pass "test_no_runnable_matrix_reports_unverified_and_keeps_record"
}

test_absent_opencode_is_silent() {
  local root cfg out status
  root="$TMP_ROOT/absent"
  cfg=$(make_cfg "$root/cfg" 1.18.0)
  out="$root/out.txt"

  status=$(run_canary "$cfg" "$out" FM_OPENCODE_BIN="$root/not-installed")
  expect_code 0 "$status" "absent OpenCode check"
  [ ! -s "$out" ] || fail "an absent OpenCode binary printed something: $(cat "$out")"
  assert_equals 1.18.0 "$(record_of "$cfg")" "an absent OpenCode binary rewrote the record"
  pass "test_absent_opencode_is_silent"
}

test_unreadable_version_is_reported_and_keeps_record() {
  local root cfg bin out status
  root="$TMP_ROOT/unreadable"
  cfg=$(make_cfg "$root/cfg" 1.18.0)
  bin=$(make_opencode "$root/bin" '' 1)
  out="$root/out.txt"

  status=$(run_canary "$cfg" "$out" FM_OPENCODE_BIN="$bin")
  expect_code 0 "$status" "unreadable version check"
  assert_contains "$(cat "$out")" "could not read the installed opencode version" \
    "an unreadable installed version was not reported"
  assert_equals 1.18.0 "$(record_of "$cfg")" "an unreadable version overwrote the last-good record"
  pass "test_unreadable_version_is_reported_and_keeps_record"
}

test_timed_out_matrix_keeps_record_and_says_so() {
  local root cfg bin slow out status
  root="$TMP_ROOT/timeout"
  cfg=$(make_cfg "$root/cfg" 1.18.0)
  bin=$(make_opencode "$root/bin" '1.19.6')
  slow="$root/slow.sh"
  printf '#!/usr/bin/env bash\nsleep 30\n' > "$slow"
  chmod 0755 "$slow"
  out="$root/out.txt"

  status=$(run_canary "$cfg" "$out" FM_OPENCODE_BIN="$bin" \
    FM_OPENCODE_CANARY_LIVE_CMD="$slow" FM_OPENCODE_CANARY_TIMEOUT=1)
  expect_code 0 "$status" "timed-out matrix check"
  assert_contains "$(cat "$out")" "composer detection timed out after 1s" \
    "a timed-out matrix was not named as a timeout"
  assert_equals 1.18.0 "$(record_of "$cfg")" "a timed-out matrix must keep the last-good version"
  pass "test_timed_out_matrix_keeps_record_and_says_so"
}

# --- 3. the record contract ---------------------------------------------------

test_a_fresh_home_seeds_the_default_last_good_record() {
  local root cfg bin out status
  root="$TMP_ROOT/seed"
  cfg=$(make_cfg "$root/cfg")
  bin=$(make_opencode "$root/bin" '1.19.5')
  out="$root/out.txt"

  status=$(run_canary "$cfg" "$out" FM_OPENCODE_BIN="$bin")
  expect_code 0 "$status" "fresh-home check"
  [ ! -s "$out" ] || fail "seeding the default record printed something: $(cat "$out")"
  assert_equals 1.19.5 "$(record_of "$cfg")" "a fresh home did not seed the known-good default"
  pass "test_a_fresh_home_seeds_the_default_last_good_record"
}

test_the_default_live_command_is_the_real_matrix_guard() {
  assert_grep 'tests/fm-composer-matrix-live-e2e.test.sh' "$CANARY" \
    "the default live command no longer names the real composer matrix guard"
  assert_grep 'tests/fm-composer-lib.test.sh' "$CANARY" \
    "the default fixture fallback no longer names the non-live composer suite"
  assert_grep 'FM_COMPOSER_MATRIX_HARNESSES=opencode' "$CANARY" \
    "the live canary no longer filters the matrix to OpenCode"
  pass "test_the_default_live_command_is_the_real_matrix_guard"
}

fm_test_run \
  test_unchanged_version_is_silent_and_runs_no_matrix \
  test_changed_version_passing_matrix_updates_record \
  test_changed_version_failing_matrix_reports_once_and_keeps_record \
  test_fixture_matrix_is_used_when_the_live_guard_cannot_run \
  test_no_runnable_matrix_reports_unverified_and_keeps_record \
  test_absent_opencode_is_silent \
  test_unreadable_version_is_reported_and_keeps_record \
  test_timed_out_matrix_keeps_record_and_says_so \
  test_a_fresh_home_seeds_the_default_last_good_record \
  test_the_default_live_command_is_the_real_matrix_guard
