#!/usr/bin/env bash
# tests/fm-composer-matrix-live-e2e.test.sh - the live composer-matrix guard
# (live-harness-optin family; task fm-composer-thin-adapter-refactor-r1).
#
# The shared composer classifier's shape catalogue (bin/fm-composer-lib.sh) is
# built entirely from vendor-rendered signals, so per
# .agents/skills/firstmate-coding-guidelines it must be proven against the
# REAL harnesses: a stub can only confirm the assumption already written into
# the stub. This guard launches every INSTALLED verified harness idle in an
# isolated tmux server and requires the real fm_tmux_composer_state to reach
# `empty`, failing loudly with the harness name and version. It also proves:
#   - the strict blank-row posture live: a plain shell pane with a blank
#     cursor row must classify unknown and defer injection;
#   - the zellij false-positive regression live (when zellij is installed): a
#     pane whose content changes for reasons unrelated to submission must NOT
#     report a delivered send, and a real claude-in-zellij `dump-screen
#     --ansi` capture must classify empty through the zellij thin adapter;
#   - the CURSORLESS read of the same real idle pane, which is the read every
#     non-tmux backend performs and the one a vendor's own footer rows can
#     break: a harness that renders a statusLine or mode hint below its
#     composer must never make an idle composer read `pending`, because that
#     verdict is what skips a steer's doorbell fleet-wide.
#
# Run explicitly with FM_COMPOSER_MATRIX_LIVE=1. No prompt is submitted to any
# harness, so no model tokens are spent, unless FM_COMPOSER_MATRIX_ROUND_TRIP=1:
# then each selected harness is launched in an empty scratch directory, answers
# one short prompt, and its post-turn composer must also read `empty`, at the
# launch width and again resized to a narrow lane width.
# A launch that never reaches `empty` is asked the same prompt only under
# FM_COMPOSER_MATRIX_ROUND_TRIP=1, and Enter is pressed only after the typed
# text is visibly present in the pane and no known modal text is shown. The typed
# text is first cleared and the composer re-read: `empty` means it was only slow
# to draw, which exits 1. Otherwise only a completed reply proves a live composer
# was drawn, so only then is an unread idle pane a misread (exit 3). Without ROUND_TRIP, nothing is typed, so
# no prompt is spent and such a launch exits 1 as a run without a verdict, as
# do a loading, migration, login, onboarding, trust, or config-error screen.
# Exit 3 means a live, drawn composer was misread; any other failure exits 1.
# An absent harness is reported
# explicitly and skipped; a run that verified nothing fails rather than
# passing vacuously. FM_COMPOSER_MATRIX_HARNESSES names the one harness to
# verify (bin/fm-opencode-composer-canary.sh asks for `opencode` only after that
# harness's version changes). Refresh
# docs/verification/runtime-backends.md ("Composer
# classification matrix") from this guard's output after any harness upgrade.
#
# Folder trust: harnesses are launched with the repo root as cwd, which the
# operator's machine has normally already trusted; a trust dialog is a real
# unreadable-composer state and correctly fails that harness's check.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fm_live_gate opt-in FM_COMPOSER_MATRIX_LIVE tmux

# FM_COMPOSER_MATRIX_HARNESSES restricts the sweep to the one harness name it
# exactly matches, skipping the shell/zellij probes that are
# irrelevant to a single-harness question. bin/fm-opencode-composer-canary.sh
# sets it to `opencode` so an OpenCode update re-verifies only the harness whose
# version changed, instead of launching every installed harness.
MATRIX_HARNESSES=${FM_COMPOSER_MATRIX_HARNESSES:-}
matrix_harness_selected() {  # <name>
  [ -z "$MATRIX_HARNESSES" ] || [ "$MATRIX_HARNESSES" = "$1" ]
}

SOCKET="fm-cmx-live-$$"
SESSION="cmxlive"
ZELLIJ_SESSION="fm-cmx-live-zj-$$"
CHECKED=0
FAILED=0
MISREAD=0

fail() { printf 'not ok - %s\n' "$1" >&2; cleanup; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }
note() { printf '# %s\n' "$1"; }

cleanup() {
  tmux -L "$SOCKET" kill-server 2>/dev/null || true
  [ -z "${ZJ_BG:-}" ] || kill "$ZJ_BG" 2>/dev/null || true
  if command -v zellij >/dev/null 2>&1; then
    zellij delete-session --force "$ZELLIJ_SESSION" >/dev/null 2>&1 || true
  fi
  [ -z "${SHIM_DIR:-}" ] || rm -rf "$SHIM_DIR"
}
trap cleanup EXIT

# The library under test, driven against the private socket through a PATH
# shim so its bare `tmux` calls stay isolated from any live fleet.
SHIM_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-cmx-live.XXXXXX")
REAL_TMUX=$(command -v tmux)
cat > "$SHIM_DIR/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$SHIM_DIR/tmux"
PATH="$SHIM_DIR:$PATH"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-tmux-lib.sh"

tmux -L "$SOCKET" new-session -d -s "$SESSION" -x 220 -y 50 -c "$ROOT"

HARNESS_CWD=$ROOT
if [ "${FM_COMPOSER_MATRIX_ROUND_TRIP:-0}" = 1 ]; then
  # Long enough that a lane-width footer has to wrap around the path.
  HARNESS_CWD="$SHIM_DIR/composer-matrix-lane-with-a-long-directory-name"
  mkdir "$HARNESS_CWD"
fi

harness_version() {  # <binary>
  "$1" --version 2>/dev/null | head -1 || printf 'version-unknown'
}

ROUND_TRIP_PROMPT='No tools. Reply FMCANARY and DONE joined by a hyphen.'

# A screen that offers a choice - folder trust, login, onboarding, or an
# update-available dialog - is not a composer even when it echoes keys: Enter
# there activates the highlighted choice, and on an update dialog that runs the
# upgrade. Treating any of them as a composer could also confirm the choice the
# guard exists to decline.
known_modal_screen() {  # <captured pane>
  printf '%s\n' "$1" | sed '/● Tip /,/^[[:space:]]*$/d' | grep -Eiq \
    'trust|sign[ _-]?in|log[ _-]?in|login|onboard|api[ _-]?key|authenticate|update available|update now|upgrade to|install update|new version'
}

# Ask one short prompt whose answer proves the harness's composer accepted and
# completed input, pressing Enter only when the pane proves a composer took the
# text. A modal that ignores keys never shows the literal prompt; a login field
# echoes it too, so known modal text also withholds Enter. A composer proven that
# way may only have been slow to draw, so the prompt is cleared and the idle
# composer re-read before it is typed again and submitted. Returns 0 when Enter
# was sent and 1 when it was withheld: no composer was proven, or the re-read
# was `empty`.
type_round_trip_prompt_visibly() {  # <target>
  local target=$1 screen
  tmux -L "$SOCKET" send-keys -t "$target" -l "$ROUND_TRIP_PROMPT" 2>/dev/null || return 1
  sleep 1
  screen=$(tmux -L "$SOCKET" capture-pane -p -t "$target" 2>/dev/null) || return 1
  printf '%s\n' "$screen" | grep -Fq -- "$ROUND_TRIP_PROMPT" || return 1
  ! known_modal_screen "$screen"
}

send_round_trip_prompt_if_safe() {  # <target>
  local target=$1
  type_round_trip_prompt_visibly "$target" || return 1
  tmux -L "$SOCKET" send-keys -t "$target" C-u 2>/dev/null || return 1
  sleep 1
  [ "$(fm_tmux_composer_state "$target")" != empty ] || return 1
  type_round_trip_prompt_visibly "$target" || return 1
  tmux -L "$SOCKET" send-keys -t "$target" Enter 2>/dev/null
}

# The post-turn check runs only on a pane already proven empty, so it can send
# the prompt directly.
send_round_trip_prompt() {  # <target>
  tmux -L "$SOCKET" send-keys -t "$1" -l "$ROUND_TRIP_PROMPT"
  sleep 1
  tmux -L "$SOCKET" send-keys -t "$1" Enter
}

wait_for_round_trip_reply() {  # <name> <target>; 0 if the harness answered
  local name=$1 target=$2 i=0
  while [ "$i" -lt 45 ]; do
    if tmux -L "$SOCKET" capture-pane -p -t "$target" -S -200 2>/dev/null | grep -q 'FMCANARY-DONE' \
      && ! fm_pane_is_busy "$target" "$name"; then
      return 0
    fi
    i=$((i + 1))
    sleep 1
  done
  return 1
}

check_harness_idle_empty() {  # <name> <launch-cmd...>
  local name=$1 win="hx-$1" verdict='' i=0 budget=${FM_COMPOSER_MATRIX_LIVE_POLLS:-45} version dismissed=0 startup_screen
  shift
  version=$(harness_version "$1")
  tmux -L "$SOCKET" new-window -d -t "$SESSION:" -n "$win" -c "$HARNESS_CWD" -- "$@" \
    || fail "$name ($version): could not launch in the isolated tmux server"
  while [ "$i" -lt "$budget" ]; do
    verdict=$(fm_tmux_composer_state "$SESSION:$win")
    [ "$verdict" = empty ] && break
    i=$((i + 1))
    # A fresh harness may park on a vendor update-available modal (observed
    # live: codex 0.146.0 and opencode 1.14.46), which the strict classifier
    # correctly refuses to call a composer. Dismiss it once, mid-budget, with
    # a single Escape - the one key that submits nothing anywhere and is how
    # the audit declined the same prompts. Never Enter: on codex's dialog
    # Enter would RUN the upgrade.
    if [ "$dismissed" -eq 0 ] && [ "$i" -ge $((budget / 3)) ]; then
      # Trust prompts also accept Escape, but there it exits the harness and
      # erases the actionable failure surface. Preserve those prompts; only
      # dismiss a non-trust startup modal.
      startup_screen=$(tmux -L "$SOCKET" capture-pane -p -t "$SESSION:$win" 2>/dev/null || true)
      if ! printf '%s\n' "$startup_screen" | grep -qi 'trust'; then
        tmux -L "$SOCKET" send-keys -t "$SESSION:$win" Escape 2>/dev/null || true
      fi
      dismissed=1
    fi
    sleep 1
  done
  if [ "$verdict" != empty ]; then
    printf '# %s pane tail at failure:\n' "$name" >&2
    tmux -L "$SOCKET" capture-pane -p -t "$SESSION:$win" 2>/dev/null \
      | grep '[^[:space:]]' | tail -8 | sed 's/^/#   /' >&2
    FAILED=1
    # A non-empty screen alone does not prove a composer was drawn: a launch
    # still on a loading or migration screen, a login or onboarding screen, an
    # update or trust modal Escape did not clear, or a config error all show
    # text without one. The prompt probe that tells a drawn-but-misread composer
    # from such a screen types keys and presses Enter, so it runs only under
    # FM_COMPOSER_MATRIX_ROUND_TRIP=1; without it nothing is typed or spent and
    # the launch stays a run without a verdict (exit 1).
    if [ "${FM_COMPOSER_MATRIX_ROUND_TRIP:-0}" = 1 ] \
      && send_round_trip_prompt_if_safe "$SESSION:$win" \
      && wait_for_round_trip_reply "$name" "$SESSION:$win"; then
      MISREAD=1
    fi
    printf 'not ok - %s (%s): idle composer never classified empty (last verdict: %s)\n' \
      "$name" "$version" "${verdict:-unreadable}" >&2
  else
    CHECKED=$((CHECKED + 1))
    pass "$name ($version): real idle composer classifies empty"
    check_harness_idle_cursorless "$name" "$version" "$SESSION:$win"
    if [ "${FM_COMPOSER_MATRIX_ROUND_TRIP:-0}" = 1 ] && [ "$FAILED" -eq 0 ]; then
      check_harness_post_turn "$name" "$version" "$SESSION:$win"
    fi
  fi
  tmux -L "$SOCKET" kill-window -t "$SESSION:$win" 2>/dev/null || true
}

# The idle composer after a completed turn, which is the screen a finished lane
# shows. The expected reply never appears in the prompt text, so seeing it proves
# the harness answered. That screen is then re-read at a narrow lane width,
# where a vendor footer wraps into shapes the wide launch never draws.
check_harness_post_turn() {  # <name> <version> <target>
  local name=$1 version=$2 target=$3 verdict='' i=0 replied=0
  send_round_trip_prompt "$target"
  if wait_for_round_trip_reply "$name" "$target"; then
    replied=1
  fi
  i=0
  while [ "$replied" -eq 1 ] && [ "$i" -lt 10 ]; do
    sleep 1
    verdict=$(fm_tmux_composer_state "$target")
    [ "$verdict" != empty ] || break
    i=$((i + 1))
  done
  if [ "$verdict" = empty ]; then
    CHECKED=$((CHECKED + 1))
    pass "$name ($version): post-turn idle composer classifies empty"
    check_harness_idle_cursorless "$name" "$version" "$target"
    check_harness_narrow "$name" "$version" "$target"
    return 0
  fi
  printf '# %s pane tail at failure:\n' "$name" >&2
  tmux -L "$SOCKET" capture-pane -p -t "$target" 2>/dev/null \
    | grep '[^[:space:]]' | tail -8 | sed 's/^/#   /' >&2
  FAILED=1
  if [ "$replied" -eq 1 ]; then
    MISREAD=1
    printf 'not ok - %s (%s): post-turn idle composer never classified empty (last verdict: %s)\n' \
      "$name" "$version" "${verdict:-unreadable}" >&2
  else
    printf 'not ok - %s (%s): no completed reply to the round-trip prompt\n' "$name" "$version" >&2
  fi
}

check_harness_narrow() {  # <name> <version> <target>
  local name=$1 version=$2 target=$3 verdict='' i=0
  tmux -L "$SOCKET" resize-window -t "$target" -x 80 -y 40 \
    || fail "$name ($version): could not resize to a narrow lane width"
  while [ "$i" -lt 10 ]; do
    sleep 1
    verdict=$(fm_tmux_composer_state "$target")
    [ "$verdict" != empty ] || break
    i=$((i + 1))
  done
  if [ "$verdict" = empty ]; then
    CHECKED=$((CHECKED + 1))
    pass "$name ($version): narrow post-turn idle composer classifies empty"
    check_harness_idle_cursorless "$name" "$version" "$target"
    return 0
  fi
  FAILED=1
  MISREAD=1
  printf 'not ok - %s (%s): narrow post-turn idle composer never classified empty (last verdict: %s)\n' \
    "$name" "$version" "${verdict:-unreadable}" >&2
}

# The same proven-idle pane read the way every cursorless backend reads it
# (herdr, zellij, cmux, orca): no #{cursor_y} to anchor the shape, so the
# bottom-most shape on the screen wins. A vendor footer drawn BELOW the
# composer - a statusLine, a permission-mode hint - lives exactly where that
# rule looks, and a footer row opening with an agent prompt glyph used to be
# selected as a composer holding typed text, skipping every doorbell to that
# worker (live regression, claude 2.x on herdr 0.8.0, 2026-09-20).
# `pending` is the one verdict that blocks a steer, so that is what this
# refuses; `unknown` stays legitimate for a shape only identity can prove,
# unless CMX_REQUIRE_CURSORLESS_EMPTY=1 names a shape that must prove itself.
check_harness_idle_cursorless() {  # <name> <version> <target>
  local name=$1 version=$2 target=$3 pane caps verdict identity
  pane=$(fm_tmux_composer_capture "$target") || {
    FAILED=1
    printf 'not ok - %s (%s): cursorless re-read could not capture the proven-idle pane\n' \
      "$name" "$version" >&2
    return 0
  }
  caps=$(printf 'styled=1\ncursor=0\nidentity=1\nrows=0')
  verdict=$(fm_composer_classify_screen "$caps" "$pane")
  if [ "$verdict" = need-identity ]; then
    if ! identity=$(fm_tmux_composer_identity "$target") || [ -z "$identity" ]; then
      identity='probe-absent'
    fi
    verdict=$(fm_composer_classify_screen "$caps" "$pane" '' "$identity")
    [ "$verdict" != need-identity ] || verdict=unknown
  fi
  if [ "$verdict" = pending ]; then
    printf '# %s cursorless pane tail:\n' "$name" >&2
    tmux -L "$SOCKET" capture-pane -p -t "$target" 2>/dev/null \
      | grep '[^[:space:]]' | tail -8 | sed 's/^/#   /' >&2
    FAILED=1
    MISREAD=1
    printf 'not ok - %s (%s): a proven-idle composer read cursorless as pending; every steer to this harness would skip its doorbell\n' \
      "$name" "$version" >&2
  elif [ "${CMX_REQUIRE_CURSORLESS_EMPTY:-0}" = 1 ] && [ "$verdict" != empty ]; then
    printf '# %s cursorless pane tail:\n' "$name" >&2
    tmux -L "$SOCKET" capture-pane -p -t "$target" 2>/dev/null \
      | grep '[^[:space:]]' | tail -8 | sed 's/^/#   /' >&2
    FAILED=1
    MISREAD=1
    printf 'not ok - %s (%s): a proven-idle composer read cursorless as %s, expected empty; away-mode delivery to this pane would defer forever\n' \
      "$name" "$version" "${verdict:-unreadable}" >&2
  else
    CHECKED=$((CHECKED + 1))
    pass "$name ($version): the same idle pane read cursorless is not pending (verdict: $verdict)"
  fi
}

# --- 1. Every installed verified harness must reach a proven-empty composer --
for h in claude codex opencode pi grok kimi muse; do
  if ! matrix_harness_selected "$h"; then
    note "harness outside FM_COMPOSER_MATRIX_HARNESSES, not verified here: $h"
  elif command -v "$h" >/dev/null 2>&1; then
    check_harness_idle_empty "$h" "$h"
  else
    note "harness absent, not verified here: $h"
  fi
done
# A named claude session (`claude -n <name>`) right-aligns that name in the
# rule above its composer; the cursorless read must still prove it empty, or
# away-mode delivery to a named primary on a cursorless backend defers forever.
if ! matrix_harness_selected claude-named; then
  note "harness outside FM_COMPOSER_MATRIX_HARNESSES, not verified here: claude-named"
elif command -v claude >/dev/null 2>&1; then
  CMX_REQUIRE_CURSORLESS_EMPTY=1 check_harness_idle_empty claude-named claude -n fm-cmx-named
else
  note "harness absent, not verified here: claude-named"
fi

# --- 2. The strict blank-row posture, live ----------------------------------
if matrix_harness_selected shell; then
# A plain shell pane parked on a blank line between two rules (the audit's
# sleep-pane counterexample): the permissive rule read this empty; strict must
# defer.
tmux -L "$SOCKET" new-window -d -t "$SESSION:" -n strictblank -c "$ROOT" \
  -- bash -c 'printf "────────────────────────\n\n"; printf "\033[A"; exec sleep 300'
sleep 1
verdict=$(fm_tmux_composer_state "$SESSION:strictblank")
if [ "$verdict" = unknown ]; then
  if fm_pane_input_pending "$SESSION:strictblank"; then
    CHECKED=$((CHECKED + 1))
    pass "strict posture live: a blank shell row classifies unknown and injection defers"
  else
    FAILED=1
    printf 'not ok - strict posture live: pane_input_pending did not defer on an unknown verdict\n' >&2
  fi
else
  FAILED=1
  printf 'not ok - strict posture live: blank shell row classified %s, expected unknown\n' "${verdict:-unreadable}" >&2
fi
tmux -L "$SOCKET" kill-window -t "$SESSION:strictblank" 2>/dev/null || true
else
  note "shell strict-blank-row probe outside FM_COMPOSER_MATRIX_HARNESSES, not verified here"
fi

# --- 3. zellij: real classifier + the false-positive regression -------------
if ! matrix_harness_selected zellij; then
  note "harness outside FM_COMPOSER_MATRIX_HARNESSES, not verified here: zellij (false-positive regression not exercised)"
elif command -v zellij >/dev/null 2>&1; then
  zj_version=$(zellij --version 2>/dev/null | head -1)
  [ -n "$zj_version" ] || zj_version='version-unknown'
  export FM_ROOT_OVERRIDE="$ROOT"
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-backend.sh"
  fm_backend_source zellij 2>/dev/null \
    || fail "zellij ($zj_version): adapter source failed"

  zellij delete-session --force "$ZELLIJ_SESSION" >/dev/null 2>&1 || true
  zellij --session "$ZELLIJ_SESSION" options --default-shell bash >/dev/null 2>&1 &
  ZJ_BG=$!
  i=0
  while [ "$i" -lt 10 ] && ! fm_backend_zellij_session_exists "$ZELLIJ_SESSION"; do
    i=$((i + 1))
    sleep 0.5
  done
  fm_backend_zellij_session_exists "$ZELLIJ_SESSION" \
    || fail "zellij ($zj_version): probe session setup failed"
  panes=$(fm_backend_zellij_cli "$ZELLIJ_SESSION" action list-panes --json 2>/dev/null) \
    || fail "zellij ($zj_version): pane discovery command failed"
  pane_id=$(printf '%s' "$panes" | jq -r '.[]? | select(.is_plugin == false) | .id' 2>/dev/null | head -1)
  case "$pane_id" in
    ''|*[!0-9]*) fail "zellij ($zj_version): pane discovery returned no terminal pane" ;;
  esac
  target="$ZELLIJ_SESSION:$pane_id"

  fm_backend_zellij_send_literal "$target" 'while sleep 1; do date; done' \
    || fail "zellij ($zj_version): clock probe setup write failed"
  fm_backend_zellij_send_key "$target" Enter \
    || fail "zellij ($zj_version): clock probe setup submit failed"
  sleep 2
  probe='# audit-probe-never-submitted'
  fm_backend_zellij_send_literal "$target" "$probe" \
    || fail "zellij ($zj_version): false-positive probe write failed"
  sleep 0.5
  probe_capture=$(fm_backend_zellij_capture "$target" 40 2>/dev/null) \
    || fail "zellij ($zj_version): false-positive probe capture failed"
  case "$probe_capture" in
    *"$probe"*) ;;
    *) fail "zellij ($zj_version): false-positive probe text was not visible after typing" ;;
  esac
  verdict=$(fm_composer_submit_retry_core fm_backend_zellij_send_key fm_backend_zellij_composer_state \
    "$target" 2 0.5 2>/dev/null)
  case "$verdict" in
    pending|unknown)
      CHECKED=$((CHECKED + 1))
      pass "zellij ($zj_version): unrelated pane change never confirms delivery (verdict: $verdict)"
      ;;
    send-failed)
      FAILED=1
      printf 'not ok - zellij (%s): false-positive probe text was not typed (send-failed)\n' "$zj_version" >&2
      ;;
    *)
      FAILED=1
      printf 'not ok - zellij (%s): false-positive probe returned unexpected verdict %s (expected pending or unknown)\n' \
        "$zj_version" "${verdict:-none}" >&2
      ;;
  esac
  kill "$ZJ_BG" 2>/dev/null || true
  ZJ_BG=
  zellij delete-session --force "$ZELLIJ_SESSION" >/dev/null 2>&1 || true
else
  note "harness absent, not verified here: zellij (false-positive regression not exercised)"
fi

# --- refuse a vacuous pass ---------------------------------------------------
if [ "$MISREAD" -eq 1 ]; then
  printf 'not ok - live composer-matrix guard observed a composer misread above\n' >&2
  exit 3
fi
[ "$FAILED" -eq 0 ] || fail "live composer-matrix guard observed failures above"
[ "$CHECKED" -gt 0 ] || fail "live composer-matrix guard verified nothing (no harness installed?); refusing a vacuous pass"
pass "live composer-matrix guard verified $CHECKED live surface(s)"
