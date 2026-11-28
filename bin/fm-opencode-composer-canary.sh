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
#                                  the line says so.
#   changed, matrix fails          the last-good record is kept and the line
#                                  says idle-lane exit and park may refuse
#                                  OpenCode lanes.
#
# The matrix is the same live guard `tests/fm-composer-matrix-live-e2e.test.sh`
# that proves composer classification against real harnesses; it is filtered to
# OpenCode so one changed version does not launch every installed harness. When
# tmux or that live guard is unavailable, the non-live fixture matrix
# `tests/fm-composer-lib.test.sh` is the fallback, and the line says it was the
# fixture matrix.
#
# WHAT IT NEVER DOES. It never changes composer classification, never installs,
# upgrades, downgrades, or stops the OpenCode auto-updater, and never blocks
# dispatch: it only reports, and a failed canary leaves every other lane able to
# spawn. It writes only its own record file.
#
# An absent OpenCode binary is silent: there is nothing to classify. An
# unreadable installed version is reported once per check because it leaves the
# composer read unverified.
#
# `check` is read-mostly and is wired into the normal local bootstrap step
# (bin/fm-bootstrap.sh), so it runs at session start without a schedule or
# daemon of its own. A read-only bootstrap pass skips it so a session without
# the fleet lock writes no record.
#
# Usage:
#   fm-opencode-composer-canary.sh [check]   compare, verify, and report
#   fm-opencode-composer-canary.sh --help    print this help
#
# Environment:
#   FM_OPENCODE_BIN                 OpenCode executable to probe (default: opencode)
#   FM_OPENCODE_CANARY_TIMEOUT      seconds bounding one matrix run (default 45, 1..600)
#   FM_OPENCODE_CANARY_LIVE_CMD     live matrix guard (default: tests/fm-composer-matrix-live-e2e.test.sh)
#   FM_OPENCODE_CANARY_FIXTURE_CMD  fixture fallback (default: tests/fm-composer-lib.test.sh)
#   FM_OPENCODE_CANARY_DEFAULT_LAST_GOOD
#                                   last-good version when no record exists yet
#                                   (default 1.19.5, the version PRs 346/353 proved)
#   FM_OPENCODE_CANARY_CONFIG_DIR   directory holding the record (default: FM_HOME/config)
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG_DIR="${FM_OPENCODE_CANARY_CONFIG_DIR:-${FM_CONFIG_OVERRIDE:-$FM_HOME/config}}"
RECORD="$CONFIG_DIR/opencode-last-good-version"
OPENCODE_BIN=${FM_OPENCODE_BIN:-opencode}
DEFAULT_LAST_GOOD=${FM_OPENCODE_CANARY_DEFAULT_LAST_GOOD:-1.19.5}
LIVE_CMD=${FM_OPENCODE_CANARY_LIVE_CMD:-$FM_ROOT/tests/fm-composer-matrix-live-e2e.test.sh}
FIXTURE_CMD=${FM_OPENCODE_CANARY_FIXTURE_CMD:-$FM_ROOT/tests/fm-composer-lib.test.sh}

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

TIMEOUT=${FM_OPENCODE_CANARY_TIMEOUT:-45}
case "$TIMEOUT" in
  ''|*[!0-9]*) TIMEOUT=45 ;;
esac
[ "$TIMEOUT" -ge 1 ] 2>/dev/null && [ "$TIMEOUT" -le 600 ] 2>/dev/null || TIMEOUT=45

usage() {
  sed -n '2,60{s/^# \{0,1\}//;p;}' "$0"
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
  command -v "$OPENCODE_BIN" >/dev/null 2>&1 || return 1
  out=$("$OPENCODE_BIN" --version 2>/dev/null) || return 1
  normalize_version "$out"
}

record_version() {
  local line
  [ -f "$RECORD" ] && [ ! -L "$RECORD" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(normalize_version "$line")
    case "$line" in
      ''|'#'*) continue ;;
    esac
    printf '%s\n' "$line"
    return 0
  done < "$RECORD"
  return 0
}

record_write() {  # <version>
  local version=$1 tmp
  mkdir -p "$CONFIG_DIR" 2>/dev/null || return 1
  tmp=$(mktemp "$CONFIG_DIR/.opencode-last-good-version.XXXXXX" 2>/dev/null) || return 1
  chmod 0600 "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
  printf '%s\n' "$version" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$RECORD" || { rm -f -- "$tmp"; return 1; }
}

matrix_output=

run_matrix() {  # <matrix command...>
  local rc
  matrix_output=$(mktemp "${TMPDIR:-/tmp}/fm-opencode-canary.XXXXXX" 2>/dev/null) || {
    matrix_output=
    return 1
  }
  fm_run_timed "$TIMEOUT" "$@" >"$matrix_output" 2>&1
  rc=$?
  return "$rc"
}

action_check() {
  local installed last_good mode rc result
  # An absent OpenCode binary has no composer to classify, so the canary is silent.
  command -v "$OPENCODE_BIN" >/dev/null 2>&1 || return 0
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

  if [ "$installed" = "$last_good" ]; then
    # Seed the visible record on a fresh home whose installed version is already
    # the known-good default, so the captain can read what was proven.
    if [ ! -f "$RECORD" ] && [ "$installed" = "$DEFAULT_LAST_GOOD" ]; then
      record_write "$installed" || true
    fi
    return 0
  fi

  if [ -x "$LIVE_CMD" ] && command -v tmux >/dev/null 2>&1; then
    mode='live composer matrix'
    FM_COMPOSER_MATRIX_LIVE=1 FM_COMPOSER_MATRIX_HARNESSES=opencode \
      run_matrix "$LIVE_CMD"
    rc=$?
  elif [ -x "$FIXTURE_CMD" ]; then
    mode='fixture composer matrix, live unavailable'
    run_matrix "$FIXTURE_CMD"
    rc=$?
  else
    printf 'OPENCODE_CANARY: opencode %s composer detection not verified (no runnable composer matrix); last-good stays %s - idle-lane exit and park may refuse OpenCode lanes\n' \
      "$installed" "$last_good"
    return 0
  fi
  [ -z "$matrix_output" ] || rm -f -- "$matrix_output"
  matrix_output=

  if [ "$rc" -eq 0 ]; then
    if record_write "$installed"; then
      printf 'OPENCODE_CANARY: opencode %s composer detection passed (%s); recorded as last-good (was %s)\n' \
        "$installed" "$mode" "$last_good"
    else
      printf 'OPENCODE_CANARY: opencode %s composer detection passed (%s); could not record it as last-good (was %s)\n' \
        "$installed" "$mode" "$last_good"
    fi
  else
    result='failed'
    [ "$rc" -ne 124 ] || result="timed out after ${TIMEOUT}s"
    printf 'OPENCODE_CANARY: opencode %s composer detection %s (%s); last-good stays %s - idle-lane exit and park may refuse OpenCode lanes\n' \
      "$installed" "$result" "$mode" "$last_good"
  fi
  return 0
}

case "${1:-check}" in
  check) action_check ;;
  -h|--help) usage ;;
  *) printf 'fm-opencode-composer-canary: unknown action: %s\n' "$1" >&2; exit 2 ;;
esac
