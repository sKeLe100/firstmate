#!/usr/bin/env bash
# Stable hook entry for the secret-output guard.
#
# Usage:
#   <Claude PreToolUse JSON on stdin> | bin/fm-secret-guard-hook.sh pre
#   <Claude PostToolUse JSON on stdin> | bin/fm-secret-guard-hook.sh post
#   <Claude PostToolUseFailure JSON on stdin> | bin/fm-secret-guard-hook.sh failure
#
# Pre mode extracts Claude's tool_input.command, runs
# bin/fm-secret-guard.py check-command, and blocks with a Claude-shaped
# PreToolUse deny object on stderr and exit 2 when the scanner returns deny.
# Post and failure modes pipe the Claude payload through the scanner, which
# returns updatedToolOutput only when a secret was redacted.
# Empty or malformed payloads, a missing scanner, and scanner failures fail
# open (exit 0, no output). No secret value, command line, or tool output is
# ever printed by this wrapper.
set -u

MODE=""
for arg in "$@"; do
  case "$arg" in
    pre|post|failure) MODE=$arg ;;
    -h|--help)
      sed -n '2,/^set -u$/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "error: unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

[ -n "$MODE" ] || { echo "error: expected pre, post, or failure" >&2; exit 2; }

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || exit 0
SCANNER="$SCRIPT_DIR/fm-secret-guard.py"
command -v python3 >/dev/null 2>&1 || exit 0
[ -f "$SCANNER" ] || exit 0

PAYLOAD=$(cat 2>/dev/null || true)
[ -n "$PAYLOAD" ] || exit 0

if [ "$MODE" = post ]; then
  printf '%s' "$PAYLOAD" | python3 "$SCANNER" hook-post 2>/dev/null || exit 0
  exit 0
fi
if [ "$MODE" = failure ]; then
  printf '%s' "$PAYLOAD" | python3 "$SCANNER" hook-failure 2>/dev/null || exit 0
  exit 0
fi

command -v jq >/dev/null 2>&1 || exit 0
CMD=$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.command // empty' 2>/dev/null) || exit 0
[ -n "$CMD" ] || exit 0

ERR_FILE=$(mktemp 2>/dev/null) || exit 0
trap 'rm -f "$ERR_FILE"' EXIT
printf '%s' "$CMD" | python3 "$SCANNER" check-command >/dev/null 2>"$ERR_FILE"
RC=$?
[ "$RC" -eq 2 ] || exit 0

REASON=$(tr '\n' ' ' <"$ERR_FILE" 2>/dev/null | sed 's/[[:space:]]*$//')
[ -n "$REASON" ] || REASON="denied: command would expose a secret"
json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}
ESCAPED=$(json_escape "$REASON")
printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"},"systemMessage":"%s"}\n' "$ESCAPED" "$ESCAPED" >&2
exit 2
