#!/usr/bin/env bash
# Live validation driver: drives the real agy 1.5.26 TUI on the private fm-lab
# tmux socket and asks the real firstmate product functions for their verdicts.
set -u
EV=~/.no-mistakes/evidence/01M9B02PWH4T11QZFQGPTW2RAF
REPO={run-worktree}
. "$EV/env.sh"
export PATH="$LAB/bin:$PATH"
export TMUX_TMPDIR="$TMD"
export FM_HOME="$LAB"
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE \
      FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE FM_BUSY_REGEX
cd "$REPO" || exit 1
# shellcheck source=/dev/null
. bin/fm-supervise-daemon.sh
# shellcheck source=/dev/null
. bin/fm-task-inbox-lib.sh
TARGET=${TARGET:-agy}

case "${1:-}" in
  verdicts)
    echo "== identity =="
    fm_tmux_composer_identity "$TARGET" || echo "(no identity)"
    echo "== composer state =="
    fm_backend_composer_state tmux "$TARGET"
    echo "== tmux pane busy state (agy harness) =="
    fm_pane_busy_state "$TARGET" agy
    echo "== busy-row matcher on the pane tail (agy harness) =="
    if fm_backend_capture tmux "$TARGET" 40 2>/dev/null | grep -v '^[[:space:]]*$' | tail -12 \
         | fm_busy_lines_match agy; then echo busy; else echo not-busy; fi
    echo "== daemon busy guard pane_is_busy (primary harness agy) =="
    if FM_DAEMON_PRIMARY_HARNESS=agy pane_is_busy "$TARGET" tmux; then echo busy; else echo not-busy; fi
    echo "== daemon composer guard (inject_msg step b predicate) =="
    c=$(fm_backend_composer_state tmux "$TARGET" 2>/dev/null)
    if [ "$c" = empty ]; then echo "would-inject (composer=empty)"; else echo "defer (composer=${c:-unknown})"; fi
    ;;
  capture)
    out=$2
    tmux capture-pane -p -t "$TARGET" > "$out.plain" 2>/dev/null
    tmux capture-pane -p -e -t "$TARGET" > "$out.ansi" 2>/dev/null
    echo "captured $out.plain and $out.ansi"
    ;;
  inject)
    msg=${2:-firstmate away check}
    mkdir -p "$LAB/state"
    : > "$LAB/state/.afk"
    FM_SUPERVISOR_TARGET="$TARGET" FM_SUPERVISOR_BACKEND=tmux \
      inject_msg "$msg" "$LAB/state"
    echo "inject_rc=$?"
    echo "INJECT_LAST_FAILURE=${INJECT_LAST_FAILURE:-}"
    echo "INJECT_LAST_VERDICT=${INJECT_LAST_VERDICT:-}"
    echo "INJECT_SENT_MSG=${INJECT_SENT_MSG:-}"
    ;;
  line)
    fm_task_inbox_doorbell_line "$2"
    ;;
  holds)
    line=$2
    if fm_task_inbox_composer_holds tmux "$TARGET" "$line"; then
      echo "holds=yes"
    else
      echo "holds=no"
    fi
    echo "extracted=[$(fm_composer_extract_selected_content styled=0 "$(fm_backend_capture tmux "$TARGET" "$FM_COMPOSER_CAPTURE_LINES" 2>/dev/null)")]"
    ;;
  *)
    echo "usage: $0 verdicts|capture <base>|inject [msg]|holds <line>" >&2
    exit 2
    ;;
esac
