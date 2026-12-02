#!/usr/bin/env bash
# Live drive of bin/fm-nm-host.sh against a disposable two-host world.
#
# The product under test is the real bin/fm-nm-host.sh from the worktree. It is
# driven with real git (bare origin, project checkout, mirror clone, per-branch
# worktree, real `git push` over the ssh transport seam) and a real sqlite
# no-mistakes state database. No sshd exists in this sandbox, so the `ssh`
# binary on PATH is a local command executor that runs the same remote command
# string in a separate disposable tree; the no-mistakes CLI is a recorder that
# answers `daemon status` and logs the cwd/NM_HOME/args of each forwarded
# command, because no PC02 daemon is reachable from here.
set -u

ROOT=${1:?worktree root}
OUT=${2:?evidence dir}
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-nm-live.XXXXXX") || exit 1
cleanup() { rm -rf "$LAB"; }
trap cleanup EXIT

LOG="$OUT/transcript.log"
: > "$LOG"
say() { printf '%s\n' "$*" | tee -a "$LOG"; }
failures=0
check() {  # <description> <command...>
  local desc=$1; shift
  if "$@"; then say "PASS: $desc"; else say "FAIL: $desc"; failures=$((failures+1)); fi
}
check_out() {  # <description> <needle> <file>
  local desc=$1 needle=$2 file=$3
  if grep -Fq -- "$needle" "$file"; then say "PASS: $desc"; else
    say "FAIL: $desc"; say "  expected to find: $needle"; say "  in: $(tr '\n' '|' < "$file")"; failures=$((failures+1)); fi
}
check_file() {  # <description> <path>
  if [ -e "$2" ]; then say "PASS: $1"; else say "FAIL: $1 (missing $2)"; failures=$((failures+1)); fi
}
check_absent() {  # <description> <path>
  if [ ! -e "$2" ]; then say "PASS: $1"; else say "FAIL: $1 (still present $2)"; failures=$((failures+1)); fi
}
run_router() {  # <workdir> <args...>
  local wt=$1; shift
  ( cd "$wt" && env HOME="$LAB/home" FM_CONFIG_OVERRIDE="$LAB/config" \
      PATH="$LAB/bin:$PATH" \
      env -u FM_PC02_HOSTNAME -u FM_PC02_OFFLOAD_PERSONAL_USE_FLAG -u FM_PC02_OFFLOAD_HOST \
      "$ROOT/bin/fm-nm-host.sh" "$@" )
}

say "== disposable lab: $LAB"
say "== product: $ROOT/bin/fm-nm-host.sh"
say "== transport: local ssh executor at $LAB/bin/ssh; no-mistakes recorder at $LAB/bin/no-mistakes"
mkdir -p "$LAB/home" "$LAB/bin" "$LAB/config" "$LAB/nm/primary" "$LAB/nm/overflow" "$LAB/mirror-root"

# --- ssh transport seam: strip options and host, run the remote command here.
SSH_MODE="$LAB/ssh-mode"
printf 'ok\n' > "$SSH_MODE"
cat > "$LAB/bin/ssh" <<SH
#!/usr/bin/env bash
mode=\$(cat "$SSH_MODE" 2>/dev/null || echo ok)
for arg in "\$@"; do
  case "\$mode:\$arg" in
    probefail:*'test -d'*|probefail:*'test\ -d'*) exit 255 ;;
    ownerfail:*fm-pc02-personal-use*) exit 255 ;;
    fail:*) exit 255 ;;
  esac
done
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    -o) shift 2 ;;
    -o*) shift ;;
    -*) shift ;;
    *) shift; break ;;
  esac
done
exec bash -c "\$*"
SH
chmod +x "$LAB/bin/ssh"

# --- no-mistakes seam: healthy daemon for every disposable home; every real
# invocation is recorded with its cwd, NM_HOME and argv.
NM_LOG="$LAB/nm.log"
: > "$NM_LOG"
cat > "$LAB/bin/no-mistakes" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  daemon) exit 0 ;;
  init) printf 'cwd=%s NM_HOME=%s ARGS=%s\n' "\$PWD" "\${NM_HOME:-}" "\$*" >> "$NM_LOG"; exit 0 ;;
  *) printf 'cwd=%s NM_HOME=%s ARGS=%s\n' "\$PWD" "\${NM_HOME:-}" "\$*" >> "$NM_LOG"; exit 0 ;;
esac
SH
chmod +x "$LAB/bin/no-mistakes"

# --- state databases.
make_db() {  # <path> <scoped>
  python3 - "$1" "$2" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
if sys.argv[2] == 'scoped':
    c.execute('create table repos (id text primary key, working_path text unique, upstream_url text)')
    c.execute('create table runs (id text, repo_id text, branch text, status text)')
else:
    c.execute('create table runs (id text, status text)')
c.commit()
PY
}
make_db "$LAB/nm/primary/state.sqlite" plain
make_db "$LAB/nm/overflow/state.sqlite" scoped

set_runs() {  # <db> <scoped|plain> <status> <count>
  python3 - "$1" "$2" "$3" "$4" <<'PY'
import sqlite3, sys
db, scoped, status, count = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
c = sqlite3.connect(db)
c.execute('delete from runs')
for i in range(count):
    if scoped == 'scoped':
        c.execute('insert into runs values (?, ?, ?, ?)', ('r%d' % i, 'repo', 'main', status))
    else:
        c.execute('insert into runs values (?, ?)', ('r%d' % i, status))
c.commit()
PY
}

cat > "$LAB/config/validation-hosts" <<CFG
primary_name=pc01
primary_nm_home=$LAB/nm/primary
primary_max=4
overflow_name=pc02
overflow_ssh=pc02
overflow_nm_home=$LAB/nm/overflow
overflow_max=4
overflow_mirror_root=$LAB/mirror-root
CFG

# --- real git world: bare origin with HEAD main, plus a project checkout.
git init -q --bare "$LAB/origin.git"
git -C "$LAB/origin.git" symbolic-ref HEAD refs/heads/main
PROJECT="$LAB/project"
mkdir -p "$PROJECT"
git -C "$PROJECT" init -q -b main
git -C "$PROJECT" remote add origin "$LAB/origin.git"
printf 'base\n' > "$PROJECT/file.txt"
git -C "$PROJECT" add file.txt
git -C "$PROJECT" -c user.email=t@t -c user.name=t commit -qm base
git -C "$PROJECT" push -q origin main

mirror_dir() { find "$LAB/mirror-root" -mindepth 1 -maxdepth 1 -type d -name '.git' -prune -o -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null | head -n 1; }
worktree_dir() { find "$LAB/nm/worktrees" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | head -n 1; }

# =====================================================================
say ""
say "== scenario 1: primary full, overflow free -> status and select free a slot"
set_runs "$LAB/nm/primary/state.sqlite" plain running 4
set_runs "$LAB/nm/overflow/state.sqlite" scoped running 0
run_router "$PROJECT" status > "$OUT/s1-status.txt" 2>&1
say "--- fm-nm-host.sh status"
sed 's/^/    /' "$OUT/s1-status.txt" | tee -a "$LOG"
check_out "status reports pc01 full (4/4, free=0)" "pc01 health=ok active=4 max=4 free=0" "$OUT/s1-status.txt"
check_out "status reports pc02 with 4 free slots" "pc02 health=ok active=0 max=4 free=4" "$OUT/s1-status.txt"
run_router "$PROJECT" select > "$OUT/s1-select.txt" 2>&1
say "--- fm-nm-host.sh select -> $(cat "$OUT/s1-select.txt")"
check_out "select routes new work to pc02" "pc02" "$OUT/s1-select.txt"
set_runs "$LAB/nm/overflow/state.sqlite" scoped running 4
if run_router "$PROJECT" select >/dev/null 2>&1; then say "FAIL: select succeeded with both hosts full"; failures=$((failures+1)); else say "PASS: select refuses when both hosts are full"; fi
set_runs "$LAB/nm/overflow/state.sqlite" scoped running 0

# =====================================================================
say ""
say "== scenario 2: overflow exec mirrors the project and runs there"
proj_head=$(git -C "$PROJECT" rev-parse HEAD)
run_router "$PROJECT" exec -- axi run > "$OUT/s2-exec.txt" 2>&1
rc=$?
say "--- exec -- axi run (primary full) exit=$rc"
sed 's/^/    /' "$OUT/s2-exec.txt" | tee -a "$LOG"
check "overflow exec exits 0" [ "$rc" = 0 ]
MIRROR=$(mirror_dir)
WT=$(worktree_dir)
say "    mirror=$MIRROR"
say "    worktree=$WT"
check_file "a mirror clone was created under overflow_mirror_root" "$MIRROR/.git"
check_file "a per-branch worktree was created beside the overflow daemon home" "$WT/.git"
[ -n "$MIRROR" ] && check_out "the mirror keeps the project's own origin" "$LAB/origin.git" <(git -C "$MIRROR" remote get-url origin)
[ -n "$WT" ] && check "the worktree is at the pushed project commit" [ "$(git -C "$WT" rev-parse HEAD)" = "$proj_head" ]
[ -n "$WT" ] && check "the worktree carries the project content" [ "$(cat "$WT/file.txt" 2>/dev/null)" = base ]
grep -F "cwd=$WT NM_HOME=$LAB/nm/overflow ARGS=axi run" "$NM_LOG" >/dev/null \
  && say "PASS: the run command executed inside the prepared worktree with the overflow NM_HOME" \
  || { say "FAIL: run command not recorded with the prepared worktree"; say "  log: $(tr '\n' '|' < "$NM_LOG")"; failures=$((failures+1)); }
sticky=$(git -C "$PROJECT" rev-parse --absolute-git-dir)/fm-nm-host
check "the routed host is recorded as pc02 for this worktree" [ "$(cat "$sticky" 2>/dev/null)" = pc02 ]

# =====================================================================
say ""
say "== scenario 3: repeated axi run on an active branch reattaches, no rebuild"
python3 - "$LAB/nm/overflow/state.sqlite" "$MIRROR" "$LAB/origin.git" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute('insert into repos values (?, ?, ?)', ('repo', sys.argv[2], sys.argv[3]))
c.execute('insert into runs values (?, ?, ?, ?)', ('active', 'repo', 'main', 'running'))
c.commit()
PY
: > "$WT/.inflight"
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'pipeline correction'
inflight_head=$(git -C "$WT" rev-parse HEAD)
run_router "$PROJECT" exec -- axi run --wait 9m > "$OUT/s3-reattach.txt" 2>&1
rc=$?
say "--- exec -- axi run --wait 9m (active run) exit=$rc"
sed 's/^/    /' "$OUT/s3-reattach.txt" | tee -a "$LOG"
check "reattach exits 0" [ "$rc" = 0 ]
check_file "the active worktree's in-flight marker survived" "$WT/.inflight"
check "the active worktree HEAD was not reset" [ "$(git -C "$WT" rev-parse HEAD)" = "$inflight_head" ]

# =====================================================================
say ""
say "== scenario 4: another project's same-branch run does not reattach this project"
git -C "$PROJECT" checkout -q main
printf 'next\n' >> "$PROJECT/file.txt"
git -C "$PROJECT" add file.txt
git -C "$PROJECT" -c user.email=t@t -c user.name=t commit -qm next
next_head=$(git -C "$PROJECT" rev-parse HEAD)
python3 - "$LAB/nm/overflow/state.sqlite" "$MIRROR" "$LAB/origin.git" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("update runs set status='completed' where repo_id='repo'")
c.execute('insert or ignore into repos values (?, ?, ?)', ('other', sys.argv[2] + '-other', sys.argv[3]))
c.execute('insert or ignore into runs values (?, ?, ?, ?)', ('other-active', 'other', 'main', 'running'))
c.commit()
PY
run_router "$PROJECT" exec -- axi run > "$OUT/s4-scope.txt" 2>&1
rc=$?
say "--- exec -- axi run (this project idle, another project active on main) exit=$rc"
sed 's/^/    /' "$OUT/s4-scope.txt" | tee -a "$LOG"
check "scoped run exits 0" [ "$rc" = 0 ]
check "this project's worktree was rebuilt at the newly pushed commit" [ "$(git -C "$WT" rev-parse HEAD)" = "$next_head" ]
check_absent "the stale in-flight marker was cleared by the rebuild" "$WT/.inflight"

# =====================================================================
say ""
say "== scenario 5: an unreadable worktree probe refuses and preserves the live run"
: > "$WT/.inflight"
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'pipeline correction 2'
before_probe=$(git -C "$WT" rev-parse HEAD)
python3 - "$LAB/nm/overflow/state.sqlite" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("update runs set status='completed' where repo_id='repo'")
c.execute('insert into runs values (?, ?, ?, ?)', ('active2', 'repo', 'main', 'running'))
c.commit()
PY
printf 'probefail\n' > "$SSH_MODE"
run_router "$PROJECT" exec -- axi run > "$OUT/s5-probefail.txt" 2>&1
rc=$?
printf 'ok\n' > "$SSH_MODE"
say "--- exec -- axi run (presence probe unreadable) exit=$rc"
sed 's/^/    /' "$OUT/s5-probefail.txt" | tee -a "$LOG"
check "unreadable probe exits 3" [ "$rc" = 3 ]
check_out "the refusal names the unreadable worktree state" "could not read the worktree state" "$OUT/s5-probefail.txt"
check_file "the live worktree's marker survived the refusal" "$WT/.inflight"
check "the live worktree HEAD survived the refusal" [ "$(git -C "$WT" rev-parse HEAD)" = "$before_probe" ]

# =====================================================================
say ""
say "== scenario 6: the PC02 personal-use switch blocks overflow placement"
run_router "$PROJECT" reset > /dev/null 2>&1
: > "$LAB/home/.fm-pc02-personal-use"
run_router "$PROJECT" status > "$OUT/s6-status.txt" 2>&1
say "--- status with PC02 personal use on"
sed 's/^/    /' "$OUT/s6-status.txt" | tee -a "$LOG"
check_out "status marks pc02 unavailable" "pc02 health=ok active=" "$OUT/s6-status.txt"
check_out "status carries unavailable=yes" "unavailable=yes" "$OUT/s6-status.txt"
if run_router "$PROJECT" select >/dev/null 2>&1; then say "FAIL: select used pc02 while personal use was on"; failures=$((failures+1)); else say "PASS: select refuses pc02 while personal use is on"; fi
: > "$NM_LOG"
run_router "$PROJECT" exec -- axi run > "$OUT/s6-exec.txt" 2>&1
rc=$?
say "--- exec -- axi run with pc02 unavailable exit=$rc"
sed 's/^/    /' "$OUT/s6-exec.txt" | tee -a "$LOG"
check "exec queues rather than failing" [ "$rc" = 0 ]
check_out "exec says it is queueing on the primary" "queueing on pc01" "$OUT/s6-exec.txt"
grep -F "NM_HOME=$LAB/nm/primary ARGS=axi run" "$NM_LOG" >/dev/null \
  && say "PASS: the queued run was forwarded to the primary daemon" \
  || { say "FAIL: the queued run did not reach the primary"; say "  log: $(tr '\n' '|' < "$NM_LOG")"; failures=$((failures+1)); }
rm -f "$LAB/home/.fm-pc02-personal-use"
run_router "$PROJECT" select > "$OUT/s6-select-after.txt" 2>&1
check_out "after the switch clears, select chooses pc02 again" "pc02" "$OUT/s6-select-after.txt"

# =====================================================================
say ""
say "== scenario 7: the sticky host survives a slot change until reset"
run_router "$PROJECT" reset > /dev/null 2>&1
set_runs "$LAB/nm/primary/state.sqlite" plain running 0
set_runs "$LAB/nm/overflow/state.sqlite" scoped running 0
: > "$NM_LOG"
run_router "$PROJECT" exec -- axi run > /dev/null 2>&1 || true
grep -F "NM_HOME=$LAB/nm/primary ARGS=axi run" "$NM_LOG" >/dev/null \
  && say "PASS: a fresh run starts on the primary while it has free slots" \
  || { say "FAIL: fresh run did not start on the primary"; failures=$((failures+1)); }
set_runs "$LAB/nm/primary/state.sqlite" plain running 4
: > "$NM_LOG"
run_router "$PROJECT" exec -- axi status > /dev/null 2>&1 || true
grep -F "NM_HOME=$LAB/nm/primary ARGS=axi status" "$NM_LOG" >/dev/null \
  && say "PASS: post-run commands keep the recorded primary even after it fills" \
  || { say "FAIL: sticky primary was lost after the primary filled"; failures=$((failures+1)); }
run_router "$PROJECT" reset > /dev/null 2>&1
: > "$NM_LOG"
run_router "$PROJECT" exec -- axi run > /dev/null 2>&1 || true
grep -F "NM_HOME=$LAB/nm/overflow ARGS=axi run" "$NM_LOG" >/dev/null \
  && say "PASS: after reset the run re-selects and overflows to pc02" \
  || { say "FAIL: reset did not re-select pc02"; failures=$((failures+1)); }

# =====================================================================
say ""
say "== scenario 8: every host full -> the run queues on the primary"
run_router "$PROJECT" reset > /dev/null 2>&1
set_runs "$LAB/nm/primary/state.sqlite" plain running 4
set_runs "$LAB/nm/overflow/state.sqlite" scoped running 4
: > "$NM_LOG"
run_router "$PROJECT" exec -- axi run > "$OUT/s8-full.txt" 2>&1
rc=$?
say "--- exec -- axi run (both hosts full) exit=$rc"
sed 's/^/    /' "$OUT/s8-full.txt" | tee -a "$LOG"
check "all-full run is not refused" [ "$rc" = 0 ]
check_out "exec reports queueing on the primary" "all validation hosts are full; queueing on pc01" "$OUT/s8-full.txt"
grep -F "NM_HOME=$LAB/nm/primary ARGS=axi run" "$NM_LOG" >/dev/null \
  && say "PASS: the all-full run went to the primary daemon queue" \
  || { say "FAIL: the all-full run did not reach the primary"; failures=$((failures+1)); }

say ""
say "== result: $failures failed check(s)"
say "== nm invocation log"
sed 's/^/    /' "$NM_LOG" | tee -a "$LOG"
[ "$failures" = 0 ]
