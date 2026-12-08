#!/usr/bin/env bash
# Live drive of the docs surfaces this change edits: the documentation audience
# inventory consumer, the configuration routing-table pointer for config/repowise,
# and dangling-reference safety after removing docs/repowise.md, the RepoWise
# skill, and the afk-standing-words lines.
set -u
ROOT={run-worktree}
cd "$ROOT"

printf '########## A. documentation audience inventory consumer ##########\n'
bin/fm-doc-audience-check.sh 2>&1 | sed 's/^/  /'
printf 'exit=%s\n' "${PIPESTATUS[0]}"

printf '\n########## B. routing-table pointer for config/repowise ##########\n'
grep -n '^config/repowise' docs/configuration.md | sed 's/^/  /'
printf 'owner header (bin/fm-spawn.sh) documents the key:\n'
grep -n 'config/repowise' bin/fm-spawn.sh | sed 's/^/  /'
printf '\nSection cross-reference still resolves (there is no RepoWise section left)?\n'
grep -n 'RepoWise project opt-in\|Optioneel' docs/configuration.md | sed 's/^/  /'
printf 'remaining RepoWise mentions in docs/configuration.md:\n'
grep -n 'RepoWise\|repowise' docs/configuration.md | sed 's/^/  /'

printf '\n########## C. removed paths are gone from the tracked tree ##########\n'
for p in docs/repowise.md .agents/skills/repowise/SKILL.md .agents/skills/repowise/agents/openai.yaml; do
  if git ls-files --error-unmatch "$p" >/dev/null 2>&1; then
    printf '  STILL TRACKED: %s\n' "$p"
  else
    printf '  untracked/gone: %s\n' "$p"
  fi
done
printf 'inventory entries naming those paths: %s\n' \
  "$(grep -c 'repowise' docs/documentation-audiences.json || true)"

printf '\n########## D. dangling local links anywhere in tracked docs ##########\n'
printf '(fm-doc-audience-check above validates 1324+ local links; a link to a\n removed file would fail it)\n'
if grep -rn --include=*.md --include=*.json -I 'docs/repowise\.md\|skills/repowise' . 2>/dev/null \
  | grep -v '^./.git/' | grep -q .; then
  grep -rn --include=*.md --include=*.json -I 'docs/repowise\.md\|skills/repowise' . 2>/dev/null \
    | grep -v '^./.git/' | sed 's/^/  DANGLING: /'
else
  printf '  no tracked reference to the removed RepoWise docs or skill remains\n'
fi

printf '\n########## E. brief no longer advertises the removed skill or law ##########\n'
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-docs-drive.XXXXXX")
mkdir -p "$T/data" "$T/config"
FM_HOME="$T" bin/fm-brief.sh docs-check pt-tracker --mode no-mistakes >/dev/null
printf '  "Repository context"/repowise mentions in a fresh ship brief: %s\n' \
  "$(grep -ci 'repowise' "$T/data/docs-check/brief.md" || true)"
printf '  "tracker-entry law" mentions: %s\n' \
  "$(grep -c 'tracker-entry law' "$T/data/docs-check/brief.md" || true)"
printf '  standard sections present:\n'
grep -c '^# Setup$\|^# Rules$\|^# Project memory$\|^# Definition of done$' "$T/data/docs-check/brief.md" | sed 's/^/    /'
rm -rf "$T"
