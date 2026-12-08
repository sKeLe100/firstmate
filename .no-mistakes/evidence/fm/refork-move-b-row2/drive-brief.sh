#!/usr/bin/env bash
# Live drive of bin/fm-brief.sh in throwaway firstmate homes.
# Scenarios: pt-tracker law removed, repo-spelling robustness, RepoWise opt-in removed.
set -u
ROOT={run-worktree}
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-brief-drive.XXXXXX")
trap 'rm -rf "$T"' EXIT
HOME1="$T/home"
mkdir -p "$HOME1/data" "$HOME1/config"

brief() {  # <id> <repo> [flags...]
  local id=$1 repo=$2
  shift 2
  FM_HOME="$HOME1" "$ROOT/bin/fm-brief.sh" "$id" "$repo" "$@" 2>"$T/$id.stderr"
  printf 'exit=%s\n' "$?"
  printf 'stderr: %s\n' "$(tr '\n' '|' <"$T/$id.stderr")"
}

report() {  # <id> <label>
  local id=$1 label=$2 f="$HOME1/data/$1/brief.md"
  printf '\n=== %s (id=%s) ===\n' "$label" "$id"
  [ -f "$f" ] || { printf 'MISSING BRIEF\n'; return; }
  printf 'bytes=%s\n' "$(wc -c <"$f" | tr -d ' ')"
  printf 'headings:\n'
  grep -n '^#\{1,2\} ' "$f" | sed 's/^/  /'
  printf 'tracker-entry-law occurrences: %s\n' "$(grep -c 'tracker-entry law' "$f" || true)"
  printf 'ROADMAP execution prompt occurrences: %s\n' "$(grep -c 'ROADMAP execution prompt' "$f" || true)"
  printf 'Repository context occurrences: %s\n' "$(grep -c '# Repository context' "$f" || true)"
  printf 'Embedding endpoint occurrences: %s\n' "$(grep -c 'Embedding endpoint:' "$f" || true)"
  printf 'placeholder slots left: %s\n' "$(grep -c '{TASK}\|{FIRSTMATE_SPEC}' "$f" || true)"
  printf 'project-memory section intact: %s\n' "$(grep -c '^# Project memory$' "$f" || true)"
}

printf '########## A. pt-tracker ship brief (no-mistakes) ##########\n'
brief s1-pt-ship pt-tracker --mode no-mistakes
report s1-pt-ship "pt-tracker ship brief"

printf '\n########## B. pt-tracker scout brief ##########\n'
brief s1-pt-scout pt-tracker --scout
report s1-pt-scout "pt-tracker scout brief"

printf '\n########## C. alternate repo spellings still scaffold, still no law ##########\n'
i=0
for spelling in sKeLe100/pt-tracker pt-tracker.git "$T/repos/pt-tracker"; do
  i=$((i + 1))
  brief "s2-${i}" "$spelling" --mode no-mistakes
  report "s2-${i}" "spelling $spelling"
done

printf '\n########## D. unrelated project unaffected ##########\n'
brief s2-other some-repo --mode no-mistakes
report s2-other "unrelated repo"

printf '\n########## E. config/repowise listing the project: no Repository context, no warning ##########\n'
printf 'projects=%s,other-project\nendpoint=http://127.0.0.1:8090/v1/embeddings\n' repo-listed >"$HOME1/config/repowise"
brief s3-listed repo-listed --scout
report s3-listed "listed project scout brief with config/repowise"
brief s3-listed-ship repo-listed --mode no-mistakes
report s3-listed-ship "listed project ship brief with config/repowise"

printf '\n########## F. malformed / unreadable config/repowise: still no warning ##########\n'
printf 'projects=repo-bad\nendpoint=ftp://example.invalid/x\n' >"$HOME1/config/repowise"
brief s3-bad repo-bad --scout
report s3-bad "malformed config/repowise"
rm -f "$HOME1/config/repowise"
mkdir -p "$HOME1/config/repowise"
brief s3-unreadable repo-unreadable --scout
report s3-unreadable "config/repowise is a directory (unreadable)"
rmdir "$HOME1/config/repowise"

printf '\n########## G. brief files written under the throwaway home only ##########\n'
printf 'home=%s\n' "$HOME1"
find "$HOME1" -path "$HOME1/data" -prune -o -print | sed 's/^/  /'
ls "$HOME1/data" | sed 's/^/  data\//'

printf '\n########## H. moved content lands through config/brief-include.md ##########\n'
cat >"$HOME1/config/brief-include.md" <<'MD'
# pt-tracker tracker-entry law
Before any work begins on pt-tracker complete the ROADMAP execution prompt plan
and record a CURRENT.md tracker entry; this is a pre-dispatch precondition.

# Repository context
Use the `repowise` skill for repository context; embedding endpoint:
http://100.67.55.77:8090/v1/embeddings
MD
brief h1-pt-ship pt-tracker --mode no-mistakes
report h1-pt-ship "pt-tracker ship brief with home include"
printf 'home-include section line: '
grep -n '^# Home brief additions$' "$HOME1/data/h1-pt-ship/brief.md" | sed 's/^/  /' | tail -1
printf 'law text delivered via include: %s\n' "$(grep -c 'tracker-entry law' "$HOME1/data/h1-pt-ship/brief.md" || true)"
printf 'repowise endpoint delivered via include: %s\n' "$(grep -c '100.67.55.77:8090' "$HOME1/data/h1-pt-ship/brief.md" || true)"
printf 'include is the last section: '
tail -3 "$HOME1/data/h1-pt-ship/brief.md" | sed 's/^/  /'
brief h1-pt-scout pt-tracker --scout
printf 'scout brief carries the include: %s\n' "$(grep -c '^# Home brief additions$' "$HOME1/data/h1-pt-scout/brief.md" || true)"
FM_HOME="$HOME1" FM_SECONDMATE_CHARTER='charter text' "$ROOT/bin/fm-brief.sh" h1-secondmate --secondmate --no-projects >/dev/null 2>&1
printf 'secondmate charter carries the include (expected 0): %s\n' \
  "$(grep -c '^# Home brief additions$' "$HOME1/data/h1-secondmate/brief.md" || true)"
rm -f "$HOME1/config/brief-include.md"
