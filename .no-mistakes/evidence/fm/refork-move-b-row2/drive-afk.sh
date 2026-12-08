#!/usr/bin/env bash
# Live drive of the /afk entry path after the afk-standing-words doc lines were
# removed (.agents/skills/afk/SKILL.md, docs/configuration.md).
# Scenario: plain `/afk` (no words) is a valid entry whose announcement says no
# instructions were recorded; `--words-file` records the words verbatim; and a
# home-local config/afk-standing-words file no longer has any consumer.
set -u
ROOT={run-worktree}
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-drive.XXXXXX")
trap 'rm -rf "$T"' EXIT

fresh_home() {  # <name>
  local h="$T/$1"
  mkdir -p "$h/data" "$h/state" "$h/config"
  printf '%s\n' "$h"
}

printf '########## A. plain /afk with no words ##########\n'
H=$(fresh_home plain)
FM_HOME="$H" "$ROOT/bin/fm-afk-launch.sh" enter 2>&1 | sed 's/^/  /'
printf 'exit=%s\n' "${PIPESTATUS[0]}"
printf 'record state/.afk-contract:\n'
sed 's/^/  /' "$H/state/.afk-contract"

printf '\n########## B. /afk --words-file records the captain words verbatim ##########\n'
H=$(fresh_home words)
printf 'Hold the line on the fjord refactor; ship only the two agreed fixes.\n' >"$T/words.txt"
FM_HOME="$H" "$ROOT/bin/fm-afk-launch.sh" enter --words-file "$T/words.txt" 2>&1 | sed 's/^/  /'
printf 'exit=%s\n' "${PIPESTATUS[0]}"
printf 'record state/.afk-contract:\n'
sed 's/^/  /' "$H/state/.afk-contract"

printf '\n########## C. config/afk-standing-words present: entry records only the passed words ##########\n'
H=$(fresh_home standing)
printf 'Standing: never touch production credentials.\n' >"$H/config/afk-standing-words"
FM_HOME="$H" "$ROOT/bin/fm-afk-launch.sh" enter 2>&1 | sed 's/^/  /'
printf 'exit=%s\n' "${PIPESTATUS[0]}"
printf 'record state/.afk-contract:\n'
sed 's/^/  /' "$H/state/.afk-contract"
printf 'any consumer reads config/afk-standing-words now? '
if grep -rIl --exclude-dir=.git 'afk-standing-words' "$ROOT/bin" "$ROOT/.agents" "$ROOT/docs" "$ROOT/skills" 2>/dev/null | grep -q .; then
  grep -rIl --exclude-dir=.git 'afk-standing-words' "$ROOT/bin" "$ROOT/.agents" "$ROOT/docs" "$ROOT/skills" \
    || true
else
  printf 'no tracked reference remains\n'
fi

printf '\n########## D. record read-back and validation ##########\n'
H="$T/words"
FM_HOME="$H" "$ROOT/bin/fm-afk-contract.sh" readback 2>&1 | sed 's/^/  /'
printf 'readback exit=%s\n' "${PIPESTATUS[0]}"
FM_HOME="$H" "$ROOT/bin/fm-afk-contract.sh" validate 2>&1 | sed 's/^/  /'
printf 'validate exit=%s\n' "${PIPESTATUS[0]}"
FM_HOME="$H" "$ROOT/bin/fm-afk-contract.sh" words 2>&1 | sed 's/^/  /'
printf 'words exit=%s\n' "${PIPESTATUS[0]}"
