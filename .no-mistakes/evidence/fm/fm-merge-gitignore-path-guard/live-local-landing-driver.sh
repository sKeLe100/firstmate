#!/usr/bin/env bash
# Live end-user driver for the gitignored-path landing guard.
# Runs the real bin/fm-merge-local.sh entrypoint (the captain's local merge
# gate action) against a disposable firstmate home and real git repositories.
# No product code is stubbed except a PATH shim that injects one failing git
# read for the fail-closed scenario. Writes a transcript to stdout.
set -u

ROOT=${ROOT:?set ROOT to the run worktree}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-guard.XXXXXX")
TRANSCRIPT_PREFIX=${TRANSCRIPT_PREFIX:-}
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
unset FM_HOME FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
unset HERDR_ENV HERDR_PANE_ID HERDR_SOCKET_PATH FM_BACKEND
# The run worktree is a gate worktree; the repo's own tests arm the same seam.
export FM_GATE_REFUSE_BYPASS=1
export FM_TEST_SEAM=1

# shellcheck source=/dev/null
. "$ROOT/bin/fm-dod-lib.sh"

failures=0
ok() { printf 'ASSERT pass: %s\n' "$1"; }
bad() { printf 'ASSERT FAIL: %s\n' "$1"; failures=$((failures + 1)); }
title() { printf '\n=== scenario: %s\n' "$1"; }

CASE= PROJ= WT= HOMEDIR= META= BASE= HEADID=
FIXTURE_GIT=(-c user.name='Live Fixture' -c user.email='fixture@example.invalid')

make_case() {  # <name> [<seed-fn>]
  local name=$1 seed=${2-}
  CASE="$WORK/$name"
  PROJ="$CASE/project"
  WT="$CASE/worker"
  HOMEDIR="$CASE/home"
  META="$HOMEDIR/state/local-task.meta"
  mkdir -p "$HOMEDIR/state" "$HOMEDIR/data" "$HOMEDIR/config" "$HOMEDIR/bin"
  printf '#!/bin/sh\nexit 0\n' > "$HOMEDIR/bin/fm-guard.sh"
  chmod +x "$HOMEDIR/bin/fm-guard.sh"
  mkdir -p "$PROJ"
  git -C "$PROJ" init -q -b main
  printf '# %s\n' "$(basename "$PROJ")" > "$PROJ/README.md"
  git -C "$PROJ" add README.md
  git -C "$PROJ" "${FIXTURE_GIT[@]}" commit -qm initial
  [ -z "$seed" ] || "$seed" "$PROJ"
  git clone -q --bare "$PROJ" "$PROJ.origin.git"
  git -C "$PROJ" remote add origin "file://$(cd "$PROJ.origin.git" && pwd)"
  git -C "$PROJ" worktree add --quiet -b fm/local-task "$WT"
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  printf 'approved X\n' > "$WT/approved.txt"
  git -C "$WT" add approved.txt
  git -C "$WT" "${FIXTURE_GIT[@]}" commit -q -m X
  printf 'kind=ship\nmode=local-only\nbranch=fm/local-task\nproject=%s\nworktree=%s\nspawn_gen=fixture-1\n' \
    "$PROJ" "$WT" > "$META"
}

seed_data_rule() {
  printf 'data/\n' > "$1/.gitignore"
  git -C "$1" add .gitignore
  git -C "$1" "${FIXTURE_GIT[@]}" commit -q -m gitignore
}

seed_tracked_ignored() {
  seed_data_rule "$1"
  mkdir -p "$1/data"
  printf 'old\n' > "$1/data/old.md"
  git -C "$1" add -f data/old.md
  git -C "$1" "${FIXTURE_GIT[@]}" commit -q -m tracked-old
}

record_done() {
  FM_HOME="$HOMEDIR" /usr/bin/env bash -c '
    . "$1/bin/fm-dod-lib.sh"
    fm_dod_accept_ship_done ship local-only "$2" "$3" \
      "done [at=1790000000]: ready in branch fm/local-task" \
      "$4" local-task "$5"
  ' _ "$ROOT" "$WT" "$PROJ" "$HOMEDIR/state" "$META"
}

advance_branch() {  # commit whatever the worker staged as the landing head
  git -C "$WT" "${FIXTURE_GIT[@]}" commit -q -m change
  HEADID=$(git -C "$WT" rev-parse HEAD)
  record_done || bad 'the done report was not accepted'
}

land() {
  env -u NO_MISTAKES_GATE \
    FM_ROOT_OVERRIDE="$HOMEDIR" FM_HOME="$HOMEDIR" FM_STATE_OVERRIDE="$HOMEDIR/state" \
    bash "$ROOT/bin/fm-merge-local.sh" local-task
}

dump() {
  printf 'exit: %s\n' "$1"
  printf 'stderr:\n'; sed 's/^/  /' <<< "$2"
  printf 'project head before: %s\nproject head after:  %s\n' "$BASE" "$(git -C "$PROJ" rev-parse HEAD 2>/dev/null)"
  printf 'project status: %s\n' "$(git -C "$PROJ" status --porcelain 2>/dev/null)"
}

# 1. A force-tracked path under an ignored top-level directory is refused.
title refuse-force-added-ignored-path
make_case refuse-ignored seed_data_rule
mkdir -p "$WT/data"
printf 'leak\n' > "$WT/data/leak.md"
git -C "$WT" add -f data/leak.md
advance_branch
rc=0; out=$(land 2>&1) || rc=$?
dump "$rc" "$out"
[ "$rc" -ne 0 ] && ok 'landing was refused' || bad 'landing was not refused'
[ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] && ok 'default branch did not move' || bad 'default branch moved'
[ ! -e "$PROJ/data/leak.md" ] && ok 'ignored file did not land' || bad 'ignored file landed'
grep -F -- 'data/leak.md' <<< "$out" >/dev/null && ok 'diagnostic names the offending path' || bad 'diagnostic did not name the path'
grep -F -- '.gitignore' <<< "$out" >/dev/null && ok 'diagnostic names the deciding rule' || bad 'diagnostic did not name the rule'

# 2. A normal branch still lands.
title clean-path-lands
make_case clean seed_data_rule
record_done || bad 'clean done report was not accepted'
rc=0; out=$(land 2>&1) || rc=$?
dump "$rc" "$out"
[ "$rc" -eq 0 ] && ok 'clean landing succeeded' || bad 'clean landing was refused'
[ "$(git -C "$PROJ" rev-parse HEAD)" = "$(git -C "$WT" rev-parse HEAD)" ] && ok 'default branch fast-forwarded to the head' || bad 'default branch did not move to the head'
[ "$(cat "$PROJ/approved.txt" 2>/dev/null)" = 'approved X' ] && ok 'checkout was updated' || bad 'checkout was not updated'

# 3. Rules committed in the landing head itself apply.
title branch-added-rule-refuses
make_case branch-rule
printf 'secrets/\n' > "$WT/.gitignore"
mkdir -p "$WT/secrets"
printf 'k\n' > "$WT/secrets/key"
git -C "$WT" add -f .gitignore secrets/key
advance_branch
rc=0; out=$(land 2>&1) || rc=$?
dump "$rc" "$out"
[ "$rc" -ne 0 ] && ok 'branch-added rule refused the landing' || bad 'branch-added rule did not refuse'
grep -F -- 'secrets/key' <<< "$out" >/dev/null && ok 'diagnostic names the path' || bad 'diagnostic did not name the path'

# 4. Deleting a stale tracked-but-ignored file is allowed (additions/modifications only).
title deletion-of-tracked-ignored-path-lands
make_case deletion seed_tracked_ignored
git -C "$WT" rm -q data/old.md
advance_branch
rc=0; out=$(land 2>&1) || rc=$?
dump "$rc" "$out"
[ "$rc" -eq 0 ] && ok 'removal landed' || bad 'removal was refused'
[ ! -e "$PROJ/data/old.md" ] && ok 'removal took effect' || bad 'removal did not take effect'

# 5. An untouched tracked-but-ignored file does not refuse a clean landing.
title untouched-tracked-ignored-path-lands
make_case untouched seed_tracked_ignored
printf 'new\n' > "$WT/other.txt"
git -C "$WT" add other.txt
advance_branch
rc=0; out=$(land 2>&1) || rc=$?
dump "$rc" "$out"
[ "$rc" -eq 0 ] && ok 'untouched ignored file did not refuse' || bad 'untouched ignored file refused'

# 6. Adversarial false-positive guard: a "!" re-include, info/exclude, and a
#    nested .gitignore must not decide the refusal.
title negation-info-exclude-and-nested-rules-do-not-refuse
make_case no-false-positive
printf 'data/*\n!data/keep.md\n' > "$WT/.gitignore"
mkdir -p "$WT/data" "$WT/vendor/lib"
printf 'kept\n' > "$WT/data/keep.md"
printf 'x\n' > "$WT/vendor/lib/helper.txt"
printf '*.snap\n' > "$WT/vendor/lib/.gitignore"
printf 'snap\n' > "$WT/vendor/lib/a.snap"
printf 'CLAUDE.local.md\n' >> "$PROJ/.git/info/exclude"
printf 'local\n' > "$WT/CLAUDE.local.md"
git -C "$WT" add -f .gitignore data/keep.md vendor/lib/.gitignore vendor/lib/helper.txt vendor/lib/a.snap CLAUDE.local.md
advance_branch
rc=0; out=$(land 2>&1) || rc=$?
dump "$rc" "$out"
[ "$rc" -eq 0 ] && ok 're-included, locally-excluded and nested-ignored paths all landed' || bad 'a path ignored only by local or nested state refused'
[ -e "$PROJ/data/keep.md" ] && ok 're-included path landed' || bad 're-included path did not land'

# 7. Adversarial directory edge: a submodule (gitlink) at a path ignored by a
#    directory-only rule is refused, even with diff.ignoreSubmodules set.
title gitlink-under-directory-rule-refuses
make_case gitlink
printf 'vendor/\n' > "$WT/.gitignore"
git -C "$WT" add .gitignore
git -C "$WT" update-index --add --cacheinfo "160000,$BASE,vendor"
mkdir "$WT/vendor"
advance_branch
git -C "$PROJ" config diff.ignoreSubmodules all
rc=0; out=$(land 2>&1) || rc=$?
dump "$rc" "$out"
[ "$rc" -ne 0 ] && ok 'ignored submodule was refused' || bad 'ignored submodule landed'
grep -F -- 'vendor' <<< "$out" >/dev/null && ok 'diagnostic names the submodule path' || bad 'diagnostic did not name the submodule'

# 8. Fail-closed: an unreadable changed-path list refuses instead of landing.
title unreadable-changed-path-list-refuses
make_case unreadable seed_data_rule
mkdir -p "$WT/data"
printf 'leak\n' > "$WT/data/leak.md"
git -C "$WT" add -f data/leak.md
advance_branch
shim="$CASE/fakebin"
mkdir -p "$shim"
cat > "$shim/git" <<SH
#!/usr/bin/env bash
case " \$* " in *" --diff-filter=d "*) echo 'injected: path list unreadable' >&2; exit 128 ;; esac
exec /usr/bin/git "\$@"
SH
chmod +x "$shim/git"
rc=0; out=$(PATH="$shim:$PATH" land 2>&1) || rc=$?
dump "$rc" "$out"
[ "$rc" -ne 0 ] && ok 'unreadable path list refused' || bad 'unreadable path list landed'
grep -F -- 'could not read the complete list of changed paths' <<< "$out" >/dev/null \
  && ok 'refusal named the failed read' || bad 'no diagnostic for the failed read'
[ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] && ok 'default branch did not move' || bad 'default branch moved'

# 9. A project with no root .gitignore is unaffected by the guard.
title no-gitignore-project-lands
make_case no-gitignore
record_done || bad 'no-gitignore done report was not accepted'
rc=0; out=$(land 2>&1) || rc=$?
dump "$rc" "$out"
[ "$rc" -eq 0 ] && ok 'project without .gitignore landed' || bad 'project without .gitignore was refused'

printf '\nTOTAL ASSERTION FAILURES: %s\n' "$failures"
[ "$failures" -eq 0 ]
