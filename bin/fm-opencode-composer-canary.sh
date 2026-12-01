#!/usr/bin/env bash
# fm-opencode-composer-canary.sh - re-verify OpenCode composer detection after
# the installed OpenCode version changes.
#
# WHAT THIS PROTECTS. firstmate reads an OpenCode pane's composer to decide
# whether it is safe to type a steer and whether an idle lane may exit or park.
# That read is built from vendor-rendered signals, so an OpenCode release that
# redraws its status bar or composer footer can silently invert the verdict: on
# 2026-11-27 OpenCode changed its rail, every idle OpenCode lane then refused to
# exit or park, and panes piled up until the composer classifier was fixed
# (PRs 346 and 353). This canary turns that failure into one notice naming the
# version instead of a fleet-wide stall discovered hours later.
#
# HOW IT DECIDES. config/opencode-last-good-version (local, gitignored) records
# the OpenCode version last proven to classify an idle composer correctly. On
# every `check` the installed `opencode --version` is compared with that
# record; a mismatch runs the real composer matrix bounded to OpenCode and
# prints exactly one OPENCODE_CANARY line:
#
#   version unchanged              nothing is printed and nothing runs.
#   changed, matrix passes         the new version is recorded as last-good and
#                                  the line says so, prefixed `BOOTSTRAP_INFO:`
#                                  so it wakes nobody. If the record cannot be
#                                  written, the line has no prefix, says so, and
#                                  every later check runs the matrix again.
#   changed, composer misread      the guard exits 3; the last-good record is
#                                  kept and the line says detection failed,
#                                  names the guard's first failure, and says
#                                  idle-lane exit and park may refuse OpenCode
#                                  lanes.
#   changed, anything else         no tmux or guard, too little time, a launch,
#                                  setup, quota, auth, or reply failure, or a
#                                  timeout: the line says "canary could not run:
#                                  <reason>" and the record is kept, so every
#                                  later check tries again.
#
# The matrix is the same live guard `tests/fm-composer-matrix-live-e2e.test.sh`
# that proves composer classification against real harnesses; it is filtered to
# OpenCode so one changed version does not launch every installed harness. The
# canary requires the cursorless read to prove `empty` too, and submits one short
# prompt so the post-turn idle composer is checked; that spends model tokens.
# One matrix run is bounded to 90 seconds, cut further to fit the caller's
# remaining startup-stage budget.
#
# COVERAGE LIMIT. OpenCode is launched at 220x50 in a non-git scratch directory
# with a long name, and only the post-turn idle composer is re-read at 80x40.
# Not covered: git-repository lane screens (including a branch in the footer),
# other narrow widths or wrapped-footer shapes, and a narrow fresh-launch
# screen. A pass does not prove those.
#
# WHAT IT NEVER DOES. It never changes composer classification, never installs,
# upgrades, or downgrades OpenCode, and never blocks dispatch: it only reports,
# and a failed canary leaves every other lane able to spawn. Its matrix never
# presses Enter blind: the idle-failure prompt is submitted only once its typed
# text is visibly present in a pane with no known modal text, and the post-turn
# prompt is typed only into a composer already proven empty, so it cannot accept
# an update or trust dialog; its launch also runs with OpenCode's own auto-update
# disabled so the canary cannot trigger a self-upgrade mid-run; the user's
# configuration is not touched. It writes only its own record file.
#
# An absent OpenCode binary is silent: there is nothing to classify. An
# unreadable installed version is reported once per check because it leaves the
# composer read unverified.
#
# `check` is wired into the deferred startup stage (bin/fm-startup-network.sh),
# so it runs after a locked session start without a schedule or daemon of its own
# and never delays the digest. A session without the fleet lock skips it.
#
# Usage:
#   fm-opencode-composer-canary.sh [check]   compare, verify, and report
#   fm-opencode-composer-canary.sh --help    print this help
#
# Environment:
#   FM_OPENCODE_CANARY_BUDGET       seconds the caller has left, set by the
#                                   deferred startup stage; the matrix bound is
#                                   cut to fit, and under 30s it is not run
#   FM_TEST_OPENCODE_CANARY_SKIP    test seam: 1 with FM_TEST_SEAM=1 does nothing
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
RECORD="$CONFIG_DIR/opencode-last-good-version"
DEFAULT_LAST_GOOD=1.19.5
LIVE_CMD="$FM_ROOT/tests/fm-composer-matrix-live-e2e.test.sh"

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

TIMEOUT=90

usage() {
  sed -n '2,/^set -u$/p' "$0" | sed 's/^# \{0,1\}//; $d'
}

normalize_version() {  # <raw text>
  printf '%s\n' "$1" | sed -n '1{
    s/^[[:space:]]*//
    s/[[:space:]]*$//
    s/^opencode[[:space:]]*//
    s/^[vV]//
    p
  }'
}

installed_version() {
  local out
  out=$(fm_run_timed 10 opencode --version 2>/dev/null) || return 1
  normalize_version "$out"
}

record_version() {
  local line=
  [ -f "$RECORD" ] && [ ! -L "$RECORD" ] || return 0
  IFS= read -r line < "$RECORD" || true
  normalize_version "$line"
}

record_write() {  # <version>
  local version=$1 tmp
  mkdir -p "$CONFIG_DIR" 2>/dev/null || return 1
  tmp=$(mktemp "$CONFIG_DIR/.opencode-last-good-version.XXXXXX" 2>/dev/null) || return 1
  chmod 0600 "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
  printf '%s\n' "$version" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$RECORD" || { rm -f -- "$tmp"; return 1; }
}

could_not_run() {  # <installed> <last-good> <reason>
  printf 'OPENCODE_CANARY: opencode %s canary could not run: %s; composer detection stays unverified, last-good stays %s\n' \
    "$1" "$3" "$2"
}

action_check() {
  local installed last_good rc output cause bound=$TIMEOUT left
  [ "${FM_TEST_SEAM:-}" != 1 ] || [ "${FM_TEST_OPENCODE_CANARY_SKIP:-}" != 1 ] || return 0
  # An absent OpenCode binary has no composer to classify, so the canary is silent.
  command -v opencode >/dev/null 2>&1 || return 0
  installed=$(installed_version) || installed=
  if [ -z "$installed" ]; then
    last_good=$(record_version)
    [ -n "$last_good" ] || last_good=$DEFAULT_LAST_GOOD
    printf 'OPENCODE_CANARY: could not read the installed opencode version; composer detection stays unverified against last-good %s\n' \
      "$last_good"
    return 0
  fi

  last_good=$(record_version)
  [ -n "$last_good" ] || last_good=$DEFAULT_LAST_GOOD

  [ "$installed" != "$last_good" ] || return 0

  if [ ! -x "$LIVE_CMD" ] || ! command -v tmux >/dev/null 2>&1; then
    could_not_run "$installed" "$last_good" 'tmux or the live composer matrix is unavailable'
    return 0
  fi

  if [ -n "${FM_OPENCODE_CANARY_BUDGET:-}" ]; then
    left=$((FM_OPENCODE_CANARY_BUDGET - SECONDS - 5))
    if [ "$left" -lt 30 ]; then
      could_not_run "$installed" "$last_good" 'too little of the startup stage budget is left'
      return 0
    fi
    [ "$left" -ge "$bound" ] || bound=$left
  fi

  output=$(FM_COMPOSER_MATRIX_LIVE=1 FM_COMPOSER_MATRIX_HARNESSES=opencode \
    CMX_REQUIRE_CURSORLESS_EMPTY=1 FM_COMPOSER_MATRIX_ROUND_TRIP=1 \
    FM_COMPOSER_MATRIX_LIVE_POLLS=20 OPENCODE_DISABLE_AUTOUPDATE=1 \
    fm_run_timed "$bound" "$LIVE_CMD" 2>&1)
  rc=$?

  if [ "$rc" -eq 0 ]; then
    if record_write "$installed"; then
      printf 'BOOTSTRAP_INFO: OPENCODE_CANARY: opencode %s composer detection passed (live composer matrix); recorded as last-good (was %s)\n' \
        "$installed" "$last_good"
    else
      printf 'OPENCODE_CANARY: opencode %s composer detection passed (live composer matrix); could not record it as last-good (was %s)\n' \
        "$installed" "$last_good"
    fi
    return 0
  fi

  cause=$(printf '%s\n' "$output" | sed -n 's/^not ok - //p' | head -n 1)
  if [ "$rc" -eq 3 ]; then
    printf 'OPENCODE_CANARY: opencode %s composer detection failed (live composer matrix%s); last-good stays %s - idle-lane exit and park may refuse OpenCode lanes\n' \
      "$installed" "${cause:+: $cause}" "$last_good"
    return 0
  fi
  [ "$rc" -ne 124 ] || cause="timed out after ${bound}s"
  could_not_run "$installed" "$last_good" "${cause:-the live composer matrix exited $rc}"
  return 0
}

case "${1:-check}" in
  check) action_check ;;
  -h|--help) usage ;;
  *) printf 'fm-opencode-composer-canary: unknown action: %s\n' "$1" >&2; exit 2 ;;
esac
