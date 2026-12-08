#!/usr/bin/env bash
# Live drive of the retained category C behavior: bin/fm-spawn.sh excludes
# .repowise/ from the spawned work area's git status only for a project listed
# in the home-local config/repowise.  Real fm-spawn.sh, real git, fake tmux pane.
set -u
ROOT={run-worktree}
# shellcheck source=tests/fixtures.sh
. "$ROOT/tests/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-repowise-drive)
trap 'chmod -R u+w "$TMP_ROOT" 2>/dev/null; rm -rf "$TMP_ROOT"' EXIT

run_case() {  # <name> <id> <repowise-config-body> <expect: excluded|visible>
  local name=$1 id=$2 body=$3 expect=$4
  local case_dir="$TMP_ROOT/$name" home="$TMP_ROOT/$name/home"
  local proj="$TMP_ROOT/$name/project" wt="$TMP_ROOT/$name/wt" fakebin
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake" pi opencode claude codex gemini kiro-cli)
  fm_test_spawn_home "$home" claude
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_test_spawn_brief "$home" "$id"
  if [ -n "$body" ]; then
    printf '%s\n' "$body" >"$home/config/repowise"
  else
    rm -f "$home/config/repowise"
  fi

  printf '\n=== spawn %s (id=%s) ===\n' "$name" "$id"
  printf 'config/repowise:\n%s\n' "${body:-<absent>}" | sed 's/^/  /'
  printf 'project basename: %s\n' "$(basename "$proj")"
  local out
  out=$(GROK_HOME="$home/grok-home" fm_test_run_spawn \
    "$home" "$wt" "$fakebin" "$id" "$proj" --mode no-mistakes --yolo off)
  printf 'spawn exit=%s\n' "$?"
  printf 'spawn output tail:\n%s\n' "$(printf '%s\n' "$out" | tail -6 | sed 's/^/  /')"

  mkdir -p "$wt/.repowise"
  printf 'index\n' >"$wt/.repowise/db"
  local status_dotrepowise worktree_exclude
  status_dotrepowise=$(git -C "$wt" status --porcelain | grep -F '.repowise' || true)
  worktree_exclude=$(git -C "$wt" rev-parse --git-path info/exclude)
  case "$worktree_exclude" in /*) ;; *) worktree_exclude="$wt/$worktree_exclude" ;; esac
  printf 'git status --porcelain lines mentioning .repowise: %s\n' \
    "${status_dotrepowise:+'$status_dotrepowise'}"
  printf 'info/exclude (.repowise/ line): %s\n' "$(grep -c '^\.repowise/$' "$worktree_exclude" 2>/dev/null || echo 0)"
  printf 'full git status --porcelain:\n%s\n' "$(git -C "$wt" status --porcelain | sed 's/^/  /')"

  if [ "$expect" = excluded ]; then
    [ -z "$status_dotrepowise" ] && printf 'RESULT: PASS - .repowise/ excluded\n' \
      || printf 'RESULT: FAIL - .repowise/ visible for a listed project\n'
  else
    [ -n "$status_dotrepowise" ] && printf 'RESULT: PASS - .repowise/ still visible\n' \
      || printf 'RESULT: FAIL - .repowise/ hidden for an unlisted project\n'
  fi
}

run_case listed busy-rw-1 \
  "endpoint=http://127.0.0.1:8090/v1/embeddings
projects=other-a,project" excluded

run_case unlisted busy-rw-2 \
  "endpoint=http://127.0.0.1:8090/v1/embeddings
projects=some-other-project" visible

run_case absent busy-rw-3 "" visible

# --- real scaffolded brief through the real brief -> spawn path -------------
# The pt-tracker law and the RepoWise opt-in are gone from bin/fm-brief.sh, so
# prove a brief it actually scaffolds today still dispatches through the guard.
real_brief_case() {
  local id=real-brief-1 name=real-brief
  local case_dir="$TMP_ROOT/$name" home="$TMP_ROOT/$name/home"
  local proj="$TMP_ROOT/$name/projects/pt-tracker" wt="$TMP_ROOT/$name/wt" fakebin
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake" pi opencode claude codex gemini kiro-cli)
  fm_test_spawn_home "$home" claude
  fm_git_worktree "$proj" "$wt" "wt-$name"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" pt-tracker --mode no-mistakes >/dev/null || {
    printf '\nREAL BRIEF: FAIL - scaffold refused\n'; return 1; }
  local brief="$home/data/$id/brief.md"
  printf '\n=== real scaffolded pt-tracker brief -> spawn ===\n'
  sed -i 's/^{TASK}$/Ship the fixture task./; s/^{FIRSTMATE_SPEC}$/Build the fixture deliverable./' "$brief"
  printf 'leftover placeholders: %s\n' "$(grep -c '{TASK}\|{FIRSTMATE_SPEC}' "$brief" || true)"
  printf 'tracker-entry law in brief: %s\n' "$(grep -c 'tracker-entry law' "$brief" || true)"
  printf '%s\n' "projects=pt-tracker" >"$home/config/repowise"
  local out
  out=$(GROK_HOME="$home/grok-home" fm_test_run_spawn \
    "$home" "$wt" "$fakebin" "$id" "$proj" --mode no-mistakes --yolo off)
  printf 'spawn exit=%s\n' "$?"
  printf 'spawn output:\n%s\n' "$(printf '%s\n' "$out" | sed 's/^/  /')"
  mkdir -p "$wt/.repowise"; printf 'index\n' >"$wt/.repowise/db"
  printf 'git status --porcelain:\n%s\n' "$(git -C "$wt" status --porcelain | sed 's/^/  /')"
  if [ -f "$home/data/$id/launch-brief.md" ]; then
    printf 'launch-brief overlay: bytes=%s tracker-law=%s repowise-context=%s\n' \
      "$(wc -c <"$home/data/$id/launch-brief.md" | tr -d ' ')" \
      "$(grep -c 'tracker-entry law' "$home/data/$id/launch-brief.md" || true)" \
      "$(grep -c '# Repository context' "$home/data/$id/launch-brief.md" || true)"
  fi
  if ! printf '%s\n' "$out" | grep -q '^spawned '; then
    printf 'RESULT: FAIL - the scaffolded brief was not accepted by spawn\n'
  elif [ -n "$(git -C "$wt" status --porcelain | grep -F .repowise || true)" ]; then
    printf 'RESULT: FAIL - .repowise/ visible for the listed project\n'
  else
    printf 'RESULT: PASS - current brief dispatches and excludes .repowise/\n'
  fi
}

real_brief_case
