#!/usr/bin/env bash
# Live end-user driver for the PR-merge gitignored-path guard, against a real
# Forgejo instance and a real tea CLI (see live-pr-forgejo-setup.sh).
#
# The product under test is the real bin/fm-pr-merge.sh entrypoint driven by a
# disposable firstmate home, a real project checkout, and a real pull request.
# Forgejo is served on 127.0.0.1:3017 with a self-signed certificate; the
# product's URL parser accepts no port, so the PR URL names only the host while
# tea (which performs every forge read and the merge) addresses the parsed
# login at https://127.0.0.1:3017 exactly as an operator's login would.
set -u

LAB=${LAB:?set LAB to the live-pr-forgejo-setup.sh output}
ROOT=${ROOT:?set ROOT to the run worktree}
PORT=${PORT:-3017}
TOKEN=$(cat "$LAB/token")
API="https://127.0.0.1:$PORT/api/v1"
H=$LAB/home2
LABPROJ=$LAB/labproj
WT=$LAB/wt
BASE_URL="https://127.0.0.1/labadmin/demo/pulls"

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_SSL_NO_VERIFY=1
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
export FM_GATE_REFUSE_BYPASS=1 FM_TEST_SEAM=1
FIXTURE_GIT=(-c user.name=lab -c user.email=lab@example.invalid)
failures=0
ok() { printf 'ASSERT pass: %s\n' "$1"; }
bad() { printf 'ASSERT FAIL: %s\n' "$1"; failures=$((failures + 1)); }
title() { printf '\n=== scenario: %s\n' "$1"; }
api() { curl -sk -H "Authorization: token $TOKEN" -H 'Content-Type: application/json' "$@"; }

# --- the forge side: repository, branches, pull requests, statuses ----------
rm -rf "$LABPROJ" "$WT" "$H" "$LAB/project-absent-head"
mkdir -p "$LABPROJ"
git -C "$LABPROJ" init -q -b main
printf '# demo\n' > "$LABPROJ/README.md"
printf 'data/\n' > "$LABPROJ/.gitignore"
mkdir -p "$LABPROJ/data"
printf 'old\n' > "$LABPROJ/data/old.md"
git -C "$LABPROJ" add README.md .gitignore
git -C "$LABPROJ" add -f data/old.md
git -C "$LABPROJ" "${FIXTURE_GIT[@]}" commit -qm base
git -C "$LABPROJ" remote add origin "https://labadmin:$TOKEN@127.0.0.1:$PORT/labadmin/demo.git"
api -X POST "$API/user/repos" -d '{"name":"demo","default_branch":"main","auto_init":false,"private":false}' > /dev/null
git -C "$LABPROJ" push -q -f origin main

make_branch() {  # <branch> <worktree-dir> <populate-fn...>
  local branch=$1 dir=$2
  shift 2
  git -C "$LABPROJ" worktree add -q -b "$branch" "$dir" main
  "$@" "$dir"
  git -C "$dir" add -A
  git -C "$dir" "${FIXTURE_GIT[@]}" commit -qm "$branch"
  git -C "$dir" push -q origin "$branch"
  git -C "$dir" rev-parse HEAD
}

add_ignored() { mkdir -p "$1/data"; printf 'leak\n' > "$1/data/leak.md"; git -C "$1" add -f data/leak.md; }
add_clean() { mkdir -p "$1/src"; printf 'app\n' > "$1/src/app.txt"; }
remove_tracked_ignored() { git -C "$1" rm -q data/old.md; }

GUARD_HEAD=$(make_branch fm/guard "$LAB/b-guard" add_ignored)
CLEAN_HEAD=$(make_branch fm/clean "$LAB/b-clean" add_clean)
REMOVAL_HEAD=$(make_branch fm/removal "$LAB/b-removal" remove_tracked_ignored)

open_pr() {  # <head-branch> <head-sha>
  local number='' body='' _tries
  for _tries in $(seq 1 30); do
    body=$(api -X POST "$API/repos/labadmin/demo/pulls" \
      -d "{\"head\":\"$1\",\"base\":\"main\",\"title\":\"$1\"}")
    number=$(printf '%s' "$body" | jq -r '.number // empty' 2>/dev/null)
    [ -n "$number" ] && break
    sleep 1
  done
  if [ -z "$number" ]; then
    printf 'open_pr failed for %s: %s\n' "$1" "$body" >&2
    return 1
  fi
  api -X POST "$API/repos/labadmin/demo/statuses/$2" \
    -d '{"state":"success","context":"lab-ci","description":"ok"}' > /dev/null
  printf '%s\n' "$number"
}
GUARD_PR=$(open_pr fm/guard "$GUARD_HEAD")
CLEAN_PR=$(open_pr fm/clean "$CLEAN_HEAD")
REMOVAL_PR=$(open_pr fm/removal "$REMOVAL_HEAD")

# --- the firstmate side: disposable home, task copy, task metadata ----------
mkdir -p "$H/state" "$H/data" "$H/config" "$H/bin"
printf '#!/bin/sh\nexit 0\n' > "$H/bin/fm-guard.sh"
chmod +x "$H/bin/fm-guard.sh"
cat > "$H/.tasks.toml" <<'TOML'
backend = "markdown"

[markdown]
path = "data/backlog.md"
archive = "data/done-archive.md"
done_keep = 10
TOML
printf '%s\n' '## In flight' '' '## Queued' '' '## Done' > "$H/data/backlog.md"

git clone -q "https://labadmin:$TOKEN@127.0.0.1:$PORT/labadmin/demo.git" "$WT"

write_meta() {  # <project-dir> <branch>
  printf 'window=fm-task-x1\nworktree=%s\nproject=%s\nkind=ship\nmode=no-mistakes\nbranch=%s\n' \
    "$WT" "$1" "$2" > "$H/state/task-x1.meta"
}

merge_pr() {  # <pr-number>
  env -u NO_MISTAKES_GATE \
    FM_ROOT_OVERRIDE="$H" FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" \
    HOME="$LAB/work/home" PATH="$LAB/bin:$PATH" \
    bash "$ROOT/bin/fm-pr-merge.sh" task-x1 "$BASE_URL/$1"
}

pr_state() {  # <pr-number>: "<state> merged=<bool>"
  api "$API/repos/labadmin/demo/pulls/$1" | jq -r '"\(.state) merged=\(.merged)"'
}

# 1. A pull request whose head force-tracks a path its own root .gitignore
#    ignores is refused before any forge write, naming the path.
title ignored-path-pull-request-refused
write_meta "$LABPROJ" fm/guard
git -C "$WT" fetch -q origin fm/guard
printf 'head under test: %s\npull request: %s/%s\n' "$GUARD_HEAD" "$BASE_URL" "$GUARD_PR"
rc=0; out=$(merge_pr "$GUARD_PR" 2>&1) || rc=$?
printf 'exit: %s\nstderr:\n' "$rc"; sed 's/^/  /' <<< "$out"
printf 'pull request state after: %s\n' "$(pr_state "$GUARD_PR")"
[ "$rc" -ne 0 ] && ok 'the merge was refused' || bad 'the pull request merged'
grep -F -- 'data/leak.md' <<< "$out" >/dev/null && ok 'the refusal names the ignored path' || bad 'the refusal did not name the path'
[ "$(pr_state "$GUARD_PR")" = 'open merged=false' ] && ok 'Forgejo still has the pull request open' || bad 'the pull request was merged'

# 2. A clean pull request still merges.
title clean-pull-request-merges
write_meta "$LABPROJ" fm/clean
git -C "$WT" fetch -q origin fm/clean
printf 'head under test: %s\npull request: %s/%s\n' "$CLEAN_HEAD" "$BASE_URL" "$CLEAN_PR"
rc=0; out=$(merge_pr "$CLEAN_PR" 2>&1) || rc=$?
printf 'exit: %s\nstdout+stderr:\n' "$rc"; sed 's/^/  /' <<< "$out"
printf 'pull request state after: %s\n' "$(pr_state "$CLEAN_PR")"
[ "$rc" -eq 0 ] && ok 'the clean pull request merged' || bad 'the clean pull request was refused'
[ "$(pr_state "$CLEAN_PR")" = 'closed merged=true' ] && ok 'Forgejo reports it merged' || bad 'Forgejo does not report it merged'
git -C "$LABPROJ" fetch -q origin
git -C "$LABPROJ" show origin/main:src/app.txt >/dev/null 2>&1 && ok 'the merged file is on main' || bad 'the merged file is not on main'

# 3. Deleting a stale tracked-but-ignored file does not refuse: Forgejo reports
#    that file with status "removed".
title deletion-pull-request-merges
write_meta "$LABPROJ" fm/removal
git -C "$WT" fetch -q origin fm/removal
printf 'head under test: %s\npull request: %s/%s\n' "$REMOVAL_HEAD" "$BASE_URL" "$REMOVAL_PR"
printf 'files page status: %s\n' "$(api "$API/repos/labadmin/demo/pulls/$REMOVAL_PR/files" | jq -c '[.[] | {filename, status}]')"
rc=0; out=$(merge_pr "$REMOVAL_PR" 2>&1) || rc=$?
printf 'exit: %s\nstdout+stderr:\n' "$rc"; sed 's/^/  /' <<< "$out"
printf 'pull request state after: %s\n' "$(pr_state "$REMOVAL_PR")"
[ "$rc" -eq 0 ] && ok 'the deletion-only pull request merged' || bad 'the deletion-only pull request was refused'
git -C "$LABPROJ" fetch -q origin
git -C "$LABPROJ" cat-file -e origin/main:data/old.md 2>/dev/null && bad 'the ignored file survived on main' || ok 'the ignored file is gone from main'

[ "$(pr_state "$GUARD_PR")" = 'open merged=false' ] || { echo "guard PR is not open; cannot drive the absent-head case" >&2; exit 1; }

# 4. A project checkout that does not have the head fetches it outside the
#    checkout and still refuses the ignored path.
title absent-head-is-fetched-and-refused
SECOND_PR=$GUARD_PR
git clone -q --single-branch --branch main "https://labadmin:$TOKEN@127.0.0.1:$PORT/labadmin/demo.git" "$LAB/project-absent-head"
write_meta "$LAB/project-absent-head" fm/guard
git -C "$WT" fetch -q origin fm/guard
! git -C "$LAB/project-absent-head" cat-file -e "$GUARD_HEAD" 2>/dev/null \
  && ok 'the project checkout does not have the head' || bad 'the fixture head was already present'
rc=0; out=$(merge_pr "$SECOND_PR" 2>&1) || rc=$?
printf 'exit: %s\nstderr:\n' "$rc"; sed 's/^/  /' <<< "$out"
printf 'pull request state after: %s\n' "$(pr_state "$SECOND_PR")"
[ "$rc" -ne 0 ] && ok 'the merge was refused' || bad 'the pull request merged'
grep -F -- 'data/leak.md' <<< "$out" >/dev/null && ok 'the refusal names the ignored path' || bad 'the refusal did not name the path'
! git -C "$LAB/project-absent-head" cat-file -e "$GUARD_HEAD" 2>/dev/null \
  && ok 'the head was fetched outside the project checkout' || bad 'the project checkout was written'

printf '\nTOTAL ASSERTION FAILURES: %s\n' "$failures"
[ "$failures" -eq 0 ]
