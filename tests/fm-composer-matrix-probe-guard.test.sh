#!/usr/bin/env bash
# tests/fm-composer-matrix-probe-guard.test.sh - the live composer-matrix
# guard's round-trip probe is gated and cannot confirm an unknown screen.
#
# The live guard (tests/fm-composer-matrix-live-e2e.test.sh) launches a real
# harness and, when its idle composer never reads `empty`, used to type a prompt
# and press Enter on whatever was on screen. On an update-available, trust, or
# login screen Enter activates the highlighted choice - on an update dialog that
# runs the upgrade - so that probe must run only under
# FM_COMPOSER_MATRIX_ROUND_TRIP=1 and only once the typed text is visibly
# present and no known modal text is shown. These cases drive the real guard
# against a synthetic harness in an isolated tmux server, so no model tokens are
# spent and no installed harness is launched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

GUARD="$ROOT/tests/fm-composer-matrix-live-e2e.test.sh"
TMP_ROOT=$(fm_test_tmproot fm-composer-matrix-probe-guard)

# make_harness <root> <version> <body>: a synthetic `opencode` that answers
# --version and otherwise runs <body>, with MARKER exported by each case.
make_harness() {
  local root=$1 version=$2 body=$3
  mkdir -p "$root/bin"
  {
    printf '#!/usr/bin/env bash\n'
    # shellcheck disable=SC2016 # The generated harness keeps $1 literal.
    printf 'if [ "${1:-}" = --version ]; then printf %%s\\n %q; exit 0; fi\n' "$version"
    printf '%s\n' "$body"
  } > "$root/bin/opencode"
  chmod 0755 "$root/bin/opencode"
}

modal_body() {  # <echo-off: 0|1>
  local echo_off=$1
  cat <<EOF
[ "$echo_off" = 1 ] && { stty -echo 2>/dev/null || true; }
printf '\n\n  Update available! Press Enter to upgrade now, Esc to skip\n\n'
while IFS= read -r line; do
  printf '%s\n' "\$line" >> "\$MARKER"
done
while :; do sleep 1; done
EOF
}

composer_body() {
  cat <<'EOF'
stty -echo -icanon 2>/dev/null || true
typed=
draw() {
  printf '\033[H\033[2J\n  Choose an option\n\n'
  printf '  ┃  %s\n  ┃  %s\n\n' "${typed:0:60}" "${typed:60}"
  printf '  ● Tip Run opencode upgrade to update, or /connect to\n  add API keys\n\n'
}
draw
while IFS= read -r -n 1 key; do
  if [ "$key" = $'\025' ]; then
    typed=
    draw
  elif [ -n "$key" ]; then
    [[ $key == [[:print:]] ]] || continue
    typed+=$key
    draw
  else
    printf '%s\n' "$typed" >> "$MARKER"
    printf 'FMCANARY-DONE\n'
  fi
done
while :; do sleep 1; done
EOF
}

# A launch still loading when the polls end: it draws its composer only once
# printable input arrives, and that composer reads `empty` when it holds no text.
late_composer_body() {
  cat <<'EOF'
stty -echo -icanon 2>/dev/null || true
typed=
draw() {
  local row=$'\033[38;2;128;128;128mAsk anything... "Fix broken tests"\033[0m'
  [ -z "$typed" ] || row=$typed
  printf '\033[H\033[2J  ┃\n  ┃  %s\n  ┃\n  ┃  Build · GPT-5.5 OpenAI\n  ╹▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀\033[2;6H' "$row"
}
printf '\n  Loading...\n'
while IFS= read -r -n 1 key; do
  if [ "$key" = $'\025' ]; then
    typed=
    draw
  elif [ -n "$key" ]; then
    [[ $key == [[:print:]] ]] || continue
    typed+=$key
    draw
  else
    printf '%s\n' "$typed" >> "$MARKER"
    printf 'FMCANARY-DONE\n'
  fi
done
while :; do sleep 1; done
EOF
}

# run_guard <root> <out> [<env assignment...>]: run the real live guard against
# the case's synthetic harness, returning its exit status.
run_guard() {
  local root=$1 out=$2 status=0
  shift 2
  fm_run_timed 60 env PATH="$root/bin:$PATH" MARKER="$root/entered" \
    FM_COMPOSER_MATRIX_LIVE=1 FM_COMPOSER_MATRIX_HARNESSES=opencode \
    FM_COMPOSER_MATRIX_LIVE_POLLS=3 FM_COMPOSER_MATRIX_ROUND_TRIP="${ROUND_TRIP:-0}" \
    "$@" bash "$GUARD" >"$out" 2>&1 || status=$?
  printf '%s\n' "$status"
}

tmux_ready() {
  command -v tmux >/dev/null 2>&1
}

test_without_round_trip_nothing_is_typed() {
  local root out status
  tmux_ready || { pass "skip: tmux absent"; return 0; }
  root="$TMP_ROOT/no-round-trip"
  make_harness "$root" 1.19.6 "$(modal_body 0)"
  out="$root/out.txt"

  status=$(run_guard "$root" "$out")
  expect_code 1 "$status" "a run without ROUND_TRIP stays a run without a verdict"
  assert_contains "$(cat "$out")" "idle composer never classified empty" "unexpected guard output"
  [ ! -e "$root/entered" ] || fail "a run without ROUND_TRIP typed and pressed Enter"
  assert_not_contains "$(cat "$out")" "observed a composer misread" "a run without ROUND_TRIP claimed a misread"
  pass "test_without_round_trip_nothing_is_typed"
}

test_round_trip_withholds_enter_on_modal_text() {
  local root out status
  tmux_ready || { pass "skip: tmux absent"; return 0; }
  root="$TMP_ROOT/modal-echo"
  make_harness "$root" 1.19.7 "$(modal_body 0)"
  out="$root/out.txt"

  status=$(ROUND_TRIP=1 run_guard "$root" "$out")
  expect_code 1 "$status" "a modal screen stays a run without a verdict"
  [ ! -e "$root/entered" ] || fail "the guard pressed Enter on a screen showing update-available text"
  assert_not_contains "$(cat "$out")" "observed a composer misread" "a modal screen was reported as a composer misread"
  pass "test_round_trip_withholds_enter_on_modal_text"
}

test_round_trip_withholds_enter_when_text_never_appears() {
  local root out status
  tmux_ready || { pass "skip: tmux absent"; return 0; }
  root="$TMP_ROOT/modal-silent"
  make_harness "$root" 1.19.8 "$(modal_body 1)"
  out="$root/out.txt"

  status=$(ROUND_TRIP=1 run_guard "$root" "$out")
  expect_code 1 "$status" "a screen that never echoes the prompt stays a run without a verdict"
  [ ! -e "$root/entered" ] || fail "the guard pressed Enter without seeing its typed prompt in the pane"
  assert_not_contains "$(cat "$out")" "observed a composer misread" "a screen without visible typed text was reported as a misread"
  pass "test_round_trip_withholds_enter_when_text_never_appears"
}

test_round_trip_sends_enter_on_a_visible_composer() {
  local root out status
  tmux_ready || { pass "skip: tmux absent"; return 0; }
  root="$TMP_ROOT/composer"
  make_harness "$root" 1.19.9 "$(composer_body)"
  out="$root/out.txt"

  status=$(ROUND_TRIP=1 run_guard "$root" "$out")
  expect_code 3 "$status" "a completed reply still proves a composer misread"
  assert_contains "$(cat "$out")" "observed a composer misread" "the guard did not report the misread"
  assert_contains "$(cat "$root/entered" 2>/dev/null)" "FMCANARY and DONE" "the guard did not submit its probe on a visible composer"
  pass "test_round_trip_sends_enter_on_a_visible_composer"
}

test_round_trip_counts_no_misread_for_a_slow_composer() {
  local root out status
  tmux_ready || { pass "skip: tmux absent"; return 0; }
  root="$TMP_ROOT/late-composer"
  make_harness "$root" 1.20.0 "$(late_composer_body)"
  out="$root/out.txt"

  status=$(ROUND_TRIP=1 run_guard "$root" "$out")
  expect_code 1 "$status" "a composer that was only slow to draw is not a misread"
  [ ! -e "$root/entered" ] || fail "the guard submitted its probe to a composer that reads empty"
  assert_not_contains "$(cat "$out")" "observed a composer misread" "a slow composer was reported as a misread"
  pass "test_round_trip_counts_no_misread_for_a_slow_composer"
}

fm_test_run \
  test_without_round_trip_nothing_is_typed \
  test_round_trip_withholds_enter_on_modal_text \
  test_round_trip_withholds_enter_when_text_never_appears \
  test_round_trip_sends_enter_on_a_visible_composer \
  test_round_trip_counts_no_misread_for_a_slow_composer
