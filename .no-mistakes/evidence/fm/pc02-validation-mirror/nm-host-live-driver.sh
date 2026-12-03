#!/usr/bin/env bash
# Live end-to-end driver for bin/fm-nm-host.sh.
#
# Builds a disposable two-host world per scenario: a real bare origin and real
# project checkout, the real router CLI under test, the real
# bin/fm-pc02-personal-use.sh switch owner, a local ssh shim that runs the
# "remote" command on this machine (analysed exactly like the suite's fake ssh:
# it is the transport boundary, and the router's own prepared worktree, mirror
# clone and forwarded command all really execute), and a no-mistakes CLI double
# that records the NM_HOME, arguments, PC02 environment and stdin it receives.
# MODE=prefix re-drives the stdin and environment scenarios against an earlier
# revision of the router to show the regression those fixes remove.
set -u

ROUTER=${ROUTER:?ROUTER must name the bin/fm-nm-host.sh under test}
WT=${WT:?WT must name the run worktree}
MODE=${MODE:-current}

WS=$(mktemp -d "${TMPDIR:-/tmp}/nm-host-live.XXXXXX")
PASS=0
FAIL=0
cleanup() { cd / 2>/dev/null; rm -rf "$WS"; }
trap cleanup EXIT

ok() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$*"; }
sn() { printf '\n== %s\n' "$*"; }
step() { printf '   - %s\n' "$*"; }
show() {
  if [ -s "${W_LOG:-/nonexistent}" ]; then
    sed 's/^/     nm.log| /' "$W_LOG"
  else
    printf '     nm.log| (no forwarded no-mistakes command)\n'
  fi
}

db_init() {
  python3 - "$1" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute('create table repos (id text primary key, working_path text unique, upstream_url text)')
c.execute('create table runs (id text, repo_id text, branch text, status text)')
c.commit()
PY
}
db_repo() {  # <db> <id> <working-path>
  python3 - "$1" "$2" "$3" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute('insert or replace into repos values (?,?,?)', (sys.argv[2], sys.argv[3], 'origin'))
c.commit()
PY
}
db_run() {  # <db> <id> <repo-id> <branch> <status>
  python3 - "$1" "$2" "$3" "$4" "$5" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute('insert into runs values (?,?,?,?)', tuple(sys.argv[2:6]))
c.commit()
PY
}
db_update() {  # <db> <sql>
  python3 - "$1" "$2" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute(sys.argv[2])
c.commit()
PY
}

install_nm() {
  cat > "$W/bin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = daemon ]; then
  [ -e "${NM_DOWN:-/nonexistent}" ] && exit 1
  exit 0
fi
stdin=""
if [ ! -t 0 ]; then stdin=$(cat); fi
printf 'NM_HOME=%s ARGS=%s ENV[FM_PC02_OFFLOAD_DISABLE=%s][FM_PC02_HOSTNAME=%s] STDIN=%s\n' \
  "${NM_HOME:-}" "$*" "${FM_PC02_OFFLOAD_DISABLE-unset}" "${FM_PC02_HOSTNAME-unset}" "$stdin" \
  >> "${NM_LOG:-/dev/null}"
exit "${NM_EXIT:-0}"
SH
  chmod +x "$W/bin/no-mistakes"
  NM_LOG=$W/nm.log
  NM_DOWN=$W/daemon-down
  export NM_LOG NM_DOWN
  export NM_EXIT="${NM_EXIT:-0}"
}

# ssh shim: drop options and the host, run the command here. Drain stdin the way
# a real ssh client does, except for the commands that genuinely read it.
install_ssh() {
  cat > "$W/sshbin/ssh" <<'SH'
#!/usr/bin/env bash
if [ "${FFS_FAIL_OWNER:-0}" = 1 ]; then
  case "$*" in
    *.fm-pc02-personal-use*) exit 255 ;;
  esac
fi
case "$*" in
  *exec*no-mistakes*|*python3*|*git-receive-pack*|*git-upload-pack*|*git-upload-archive*) : ;;
  *) cat >/dev/null ;;
esac
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -o*) shift ;;
    -*) shift ;;
    *) shift; break ;;
  esac
done
exec bash -c "$*"
SH
  chmod +x "$W/sshbin/ssh"
}

# world <name> <primary_max> <overflow_max>: fresh disposable two-host world.
world() {
  local n=$1 pm=${2:-4} om=${3:-4}
  W=$WS/$n
  W_CFG=$W/cfg
  W_PRIM=$W/primary-nm-home
  W_OVER=$W/overflow-nm-home
  W_LOG=$W/nm.log
  mkdir -p "$W_CFG" "$W/bin" "$W/sshbin" "$W/home" "$W_PRIM" "$W_OVER"
  db_init "$W_PRIM/state.sqlite"
  db_init "$W_OVER/state.sqlite"
  git init -q --bare "$W/origin.git"
  git -C "$W/origin.git" symbolic-ref HEAD refs/heads/main
  mkdir -p "$W/repo"
  git -C "$W/repo" init -q -b main
  git -C "$W/repo" remote add origin "$W/origin.git"
  printf 'base\n' > "$W/repo/file.txt"
  git -C "$W/repo" add file.txt
  git -C "$W/repo" -c user.email=t@t -c user.name=t commit -qm base
  git -C "$W/repo" push -q origin main
  cat > "$W_CFG/validation-hosts" <<CFG
primary_name=pc01
primary_nm_home=$W_PRIM
primary_max=$pm
overflow_name=pc02
overflow_ssh=pc02
overflow_nm_home=$W_OVER
overflow_max=$om
overflow_mirror_root=$W_CFG/mirror-root
CFG
  install_nm
  install_ssh
}

# run_router <world> <dir> <router args...>: drive the router as a worker does.
EXTRA_ENV=""
run_router() {
  local w=$1 dir=$2
  shift 2
  (
    cd "$dir" &&
      env -u FM_PC02_OFFLOAD_DISABLE -u FM_PC02_HOSTNAME -u FM_HOME -u FM_ROOT_OVERRIDE \
        PATH="$w/bin:$w/sshbin:$PATH" HOME="$w/home" \
        FM_CONFIG_OVERRIDE="$w/cfg" FM_PC02_OFFLOAD_PERSONAL_USE_FLAG=.fm-pc02-personal-use \
        $EXTRA_ENV "$ROUTER" "$@"
  )
}

mirror() { find "$W_CFG/mirror-root" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -n 1; }
remote_wt() { find "$W/worktrees" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | head -n 1; }
sticky() { git -C "$W/repo" rev-parse --absolute-git-dir 2>/dev/null | sed 's#$#/fm-nm-host#'; }
sticky_val() { tr -d '\n' < "$(sticky)" 2>/dev/null; }
switch_on() { : > "$W/home/.fm-pc02-personal-use"; }
switch_off() { rm -f "$W/home/.fm-pc02-personal-use"; }

prepare_prefix() {  # <rev> -> prints router path for that revision
  local rev=$1 dir="$WS/prefix-$1"
  if [ ! -x "$dir/bin/fm-nm-host.sh" ]; then
    mkdir -p "$dir"
    cp -a "$WT/bin" "$dir/bin"
    git -C "$WT" show "$rev:bin/fm-nm-host.sh" > "$dir/bin/fm-nm-host.sh"
    chmod +x "$dir/bin/fm-nm-host.sh"
  fi
  printf '%s\n' "$dir/bin/fm-nm-host.sh"
}

# ---------------------------------------------------------------- scenarios

s1_free_slot_routing() {
  sn "S1  PC01 holds all 4 slots -> a new validation run routes to PC02's mirror"
  world s1 4 4
  local i rc=0 wt mir
  for i in 1 2 3 4; do db_run "$W_PRIM/state.sqlite" "p$i" '' '' running; done
  step "pc01 active=4 max=4, pc02 empty; run: exec -- axi run"
  run_router "$W" "$W/repo" exec -- axi run </dev/null >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ] && ok "the validation run started (exit 0)" || bad "the run exited $rc: $(show)"
  grep -q "NM_HOME=$W_OVER ARGS=axi run" "$W_LOG" && ok "the run reached PC02's daemon home" \
    || { bad "the run did not reach PC02"; show; }
  mir=$(mirror)
  [ -n "$mir" ] && [ -d "$mir/.git" ] && ok "PC02 mirror clone created: $mir" \
    || bad "no PC02 mirror clone was created"
  wt=$(remote_wt)
  [ -n "$wt" ] && [ -e "$wt/.git" ] && ok "per-branch worktree created on PC02: $wt" \
    || bad "no per-branch worktree was created on PC02"
  if [ -n "$wt" ]; then
    [ "$(git -C "$wt" rev-parse HEAD)" = "$(git -C "$W/repo" rev-parse HEAD)" ] \
      && ok "the worktree runs the commit the worker pushed" \
      || bad "the worktree is not at the pushed commit"
    [ "$(git -C "$wt" rev-parse --abbrev-ref HEAD)" = main ] \
      && ok "the worktree is on the worker's branch (main)" || bad "wrong branch in the worktree"
  fi
  [ "$(sticky_val)" = pc02 ] && ok "the worktree recorded PC02 for later commands" \
    || bad "the worktree recorded '$(sticky_val)' instead of pc02"
}

s2_primary_first_and_queue() {
  sn "S2  slot accounting: primary first when free, primary queue when every host is full"
  local out rc=0 out2
  world s2 4 4
  step "pc01 empty, pc02 empty; run: exec -- axi run"
  run_router "$W" "$W/repo" exec -- axi run </dev/null >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ] && grep -q "NM_HOME=$W_PRIM ARGS=axi run" "$W_LOG" \
    && ok "with a free slot the run stays on PC01" \
    || { bad "the run did not stay on PC01"; show; }
  [ -e "$W_CFG/mirror-root" ] && bad "PC01 run prepared a PC02 mirror" \
    || ok "no PC02 mirror was prepared for a local run"
  out=$(run_router "$W" "$W/repo" status 2>&1) && ok "status exited 0 with a healthy host" \
    || bad "status exited nonzero: $out"
  printf '%s\n' "$out" | grep -qx 'pc01 health=ok active=0 max=4 free=4' \
    && ok "status reports pc01 0/4 used, 4 free" || bad "unexpected pc01 status line: $out"

  world s2b 4 1
  local i
  for i in 1 2 3 4; do db_run "$W_PRIM/state.sqlite" "p$i" '' '' running; done
  db_run "$W_OVER/state.sqlite" o1 '' '' running
  step "pc01 4/4 and pc02 1/1 full; run: exec -- axi run"
  out2=$(run_router "$W" "$W/repo" exec -- axi run </dev/null 2>&1 >/dev/null) || rc=$?
  [ "$rc" = 0 ] && ok "an all-full fleet still starts the run instead of refusing" \
    || bad "an all-full fleet exited $rc: $out2"
  printf '%s\n' "$out2" | grep -q 'queueing on pc01' \
    && ok "the router says it queues on pc01: $(printf '%s' "$out2" | tr '\n' ' ')" \
    || bad "no queueing message: $out2"
  grep -q "NM_HOME=$W_PRIM ARGS=axi run" "$W_LOG" \
    && ok "the queued run went to PC01's own queue" || { bad "the queued run did not land on PC01"; show; }
  grep -q "NM_HOME=$W_OVER ARGS=axi run" "$W_LOG" \
    && bad "the queued run was pushed onto a full PC02" || ok "the full PC02 was not used"
  if run_router "$W" "$W/repo" select >/dev/null 2>&1; then
    bad "select succeeded while every host is full"
  else
    ok "select exits nonzero when every host is full"
  fi
}

s3_personal_use_switch() {
  sn "S3  the captain's PC02 personal-use switch stops automatic overflow work"
  world s3 4 4
  local i out rc=0 err wt before n_primary_run_before n_primary_run_after
  for i in 1 2 3 4; do db_run "$W_PRIM/state.sqlite" "p$i" '' '' running; done
  out=$(run_router "$W" "$W/repo" select 2>&1) || true
  [ "$out" = pc02 ] && ok "switch off: select picks PC02 while PC01 is full" \
    || bad "switch off: select printed '$out'"
  switch_on
  out=$(run_router "$W" "$W/repo" status 2>&1) || true
  printf '%s\n' "$out" | grep -q '^pc02 .*unavailable=yes' \
    && ok "switch on: status marks PC02 unavailable=yes" || bad "status did not mark PC02 unavailable: $out"
  if run_router "$W" "$W/repo" select >/dev/null 2>&1; then
    bad "switch on: select still chose a host while PC01 is full and PC02 is switched off"
  else
    ok "switch on: select finds no free slot"
  fi
  err=$(run_router "$W" "$W/repo" exec -- axi run </dev/null 2>&1 >/dev/null) || rc=$?
  [ "$rc" = 0 ] && ok "switch on: a fresh run is still accepted (queued on PC01)" \
    || bad "switch on: a fresh run exited $rc: $err"
  printf '%s\n' "$err" | grep -q 'queueing on pc01' \
    && ok "switch on: the fresh run queued on PC01" || bad "switch on: no PC01 queueing message: $err"
  grep -q "NM_HOME=$W_OVER ARGS=axi run" "$W_LOG" \
    && bad "switch on: a fresh run started on PC02 anyway" || ok "switch on: no new work started on PC02"
  [ -e "$W_CFG/mirror-root" ] && bad "switch on: PC02 mirror was prepared anyway" \
    || ok "switch on: no PC02 mirror was prepared"

  # A recorded PC02 worktree: the switch must stop fresh work there but must not
  # destroy the checkout the earlier run left behind.
  switch_off
  run_router "$W" "$W/repo" exec --host pc02 -- axi run </dev/null >/dev/null 2>&1 \
    || bad "a forced PC02 run failed during setup"
  wt=$(remote_wt)
  [ -n "$wt" ] && ok "setup: forced PC02 run prepared $wt" || bad "setup: no PC02 worktree"
  db_repo "$W_OVER/state.sqlite" repo "$(mirror)"
  [ -n "$wt" ] && : > "$wt/.inflight"
  before=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
  switch_on
  rc=0
  err=$(run_router "$W" "$W/repo" exec -- axi retry </dev/null 2>&1 >/dev/null) || rc=$?
  [ "$rc" = 3 ] && ok "switch on: axi retry that needs PC02 is refused with exit 3" \
    || bad "switch on: axi retry exited $rc instead of 3: $err"
  printf '%s\n' "$err" | grep -qi 'unavailable' \
    && ok "switch on: the retry refusal names PC02 as unavailable" || bad "switch on: unclear retry refusal: $err"
  rc=0
  err=$(run_router "$W" "$W/repo" exec -- rerun </dev/null 2>&1 >/dev/null) || rc=$?
  [ "$rc" = 3 ] && ok "switch on: rerun that needs PC02 is refused with exit 3" \
    || bad "switch on: rerun exited $rc instead of 3: $err"
  grep -q 'ARGS=axi retry\|ARGS=rerun' "$W_LOG" \
    && bad "switch on: a refused retry/rerun still reached no-mistakes" \
    || ok "switch on: neither refused command reached a daemon"
  n_primary_run_before=$(grep -c "NM_HOME=$W_PRIM ARGS=axi run" "$W_LOG")
  run_router "$W" "$W/repo" exec -- axi run </dev/null >/dev/null 2>&1 \
    || bad "switch on: a recorded PC02 worktree could not be routed at all"
  n_primary_run_after=$(grep -c "NM_HOME=$W_PRIM ARGS=axi run" "$W_LOG")
  [ "$n_primary_run_after" = "$((n_primary_run_before + 1))" ] \
    && ok "switch on: the fresh run re-routed to PC01 instead of opening PC02" \
    || { bad "switch on: the fresh run did not re-route to PC01 ($n_primary_run_before -> $n_primary_run_after)"; show; }
  [ "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" = "$before" ] \
    && [ -f "$wt/.inflight" ] && ok "switch on: the PC02 worktree was left untouched" \
    || bad "switch on: the PC02 worktree was rebuilt"

  step "switch reading unreadable (owner probe fails): fail closed"
  FFS_FAIL_OWNER=1
  export FFS_FAIL_OWNER
  out=$(run_router "$W" "$W/repo" status 2>&1) || true
  printf '%s\n' "$out" | grep -q '^pc02 .*unavailable=yes' \
    && ok "an unreadable switch read counts PC02 unavailable" || bad "unreadable switch did not fail closed: $out"
  FFS_FAIL_OWNER=0
  export FFS_FAIL_OWNER

  step "documented manual placement: --host still overrides the switch"
  rc=0
  run_router "$W" "$W/repo" exec --host pc02 -- axi run </dev/null >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ] && ok "a forced --host pc02 run still runs (documented manual placement)" \
    || bad "a forced --host pc02 run exited $rc"
}

s4_sticky_follow_and_reselect() {
  sn "S4  the recorded host follows non-run commands, and a fresh run re-selects"
  world s4 4 4
  local i wt before n_remote n_primary n_primary_before rc=0
  for i in 1 2 3 4; do db_run "$W_PRIM/state.sqlite" "p$i" '' '' running; done
  run_router "$W" "$W/repo" exec --host pc02 -- axi run </dev/null >/dev/null 2>&1 \
    || bad "setup: forced PC02 run failed"
  wt=$(remote_wt)
  : > "$wt/.marker"
  step "recorded pc02; run: exec -- axi status"
  run_router "$W" "$W/repo" exec -- axi status </dev/null >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ] && grep -q "NM_HOME=$W_OVER ARGS=axi status" "$W_LOG" \
    && ok "status followed the record to PC02" || { bad "status did not follow the record"; show; }
  [ -f "$wt/.marker" ] && ok "status reused the prepared PC02 worktree (not reset)" \
    || bad "a non-run command rebuilt the PC02 worktree"
  step "forced non-run on pc01; run: exec --host pc01 -- axi status"
  run_router "$W" "$W/repo" exec --host pc01 -- axi status </dev/null >/dev/null 2>&1 || true
  n_primary_before=$(grep -c "NM_HOME=$W_PRIM ARGS=axi status" "$W_LOG")
  [ "$(sticky_val)" = pc02 ] && ok "a forced non-run command leaves the pc02 record" \
    || bad "a forced non-run moved the record to '$(sticky_val)'"
  run_router "$W" "$W/repo" exec -- axi status </dev/null >/dev/null 2>&1 || true
  n_remote=$(grep -c "NM_HOME=$W_OVER ARGS=axi status" "$W_LOG")
  [ "$n_remote" = 2 ] && ok "the next status still reached PC02 (record unchanged)" \
    || { bad "the next status did not reach PC02 (count $n_remote)"; show; }

  step "branch has an active PC02 run; run: exec -- axi run --wait 5m"
  db_repo "$W_OVER/state.sqlite" repo "$(mirror)"
  db_run "$W_OVER/state.sqlite" r1 repo main running
  git -C "$wt" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'pipeline correction'
  before=$(git -C "$wt" rev-parse HEAD)
  run_router "$W" "$W/repo" exec -- axi run --wait 5m </dev/null >/dev/null 2>&1 || true
  grep -q "NM_HOME=$W_OVER ARGS=axi run --wait 5m" "$W_LOG" \
    && ok "a repeated run reattached on PC02" || { bad "the repeated run did not reattach on PC02"; show; }
  [ "$(git -C "$wt" rev-parse HEAD)" = "$before" ] && [ -f "$wt/.marker" ] \
    && ok "the reattach left the active PC02 worktree and its corrections intact" \
    || bad "the reattach rebuilt the active PC02 worktree"
  grep -q "NM_HOME=$W_PRIM ARGS=axi run --wait 5m" "$W_LOG" \
    && bad "the repeated run also started a duplicate on PC01" \
    || ok "no duplicate run was started on PC01"

  step "PC02 run finished, a PC01 slot freed; run: exec -- axi run"
  db_update "$W_OVER/state.sqlite" "update runs set status='completed' where id='r1'"
  db_update "$W_PRIM/state.sqlite" "delete from runs where id='p1'"
  run_router "$W" "$W/repo" exec -- axi run </dev/null >/dev/null 2>&1 || true
  grep -q "NM_HOME=$W_PRIM ARGS=axi run" "$W_LOG" \
    && ok "a fresh run re-selected the slot that freed on PC01" \
    || { bad "a finished PC02 run pinned the fresh run to PC02"; show; }
  [ "$(sticky_val)" = pc01 ] && ok "the re-selection was recorded for later commands" \
    || bad "the re-selection was not recorded (record '$(sticky_val)')"
  run_router "$W" "$W/repo" exec -- axi status </dev/null >/dev/null 2>&1 || true
  n_primary=$(grep -c "NM_HOME=$W_PRIM ARGS=axi status" "$W_LOG")
  [ "$n_primary" = "$((n_primary_before + 1))" ] && ok "the next status reached the newly recorded PC01" \
    || { bad "status did not follow the re-selection (count $n_primary, was $n_primary_before)"; show; }
}

s5_piped_stdin() {
  sn "S5  a caller's piped --instructions - survives the router's own remote probes"
  world s5 4 4
  local wt
  printf 'fix X\n' > "$W/instructions.txt"
  run_router "$W" "$W/repo" exec --host pc02 -- axi run </dev/null >/dev/null 2>&1 \
    || bad "setup: forced PC02 run failed"
  wt=$(remote_wt)
  step "recorded pc02; run: printf 'fix X\n' | exec -- axi respond --action fix --instructions -"
  ( cd "$W/repo" && printf 'fix X\n' | env -u FM_PC02_OFFLOAD_DISABLE -u FM_PC02_HOSTNAME \
      PATH="$W/bin:$W/sshbin:$PATH" HOME="$W/home" FM_CONFIG_OVERRIDE="$W_CFG" \
      FM_PC02_OFFLOAD_PERSONAL_USE_FLAG=.fm-pc02-personal-use \
      "$ROUTER" exec -- axi respond --action fix --instructions - ) >/dev/null 2>&1 \
    || bad "the piped respond failed"
  grep "ARGS=axi respond --action fix --instructions -" "$W_LOG" | grep -q 'STDIN=fix X' \
    && ok "PC02's no-mistakes received the piped instructions" \
    || { bad "the piped instructions did not reach PC02's no-mistakes"; show; }
  [ -n "$wt" ] && ok "the recorded PC02 worktree was used" || bad "no PC02 worktree"
}

s6_file_flags() {
  sn "S6  file flags are rewritten to stdin, and a contended stdin is refused up front"
  world s6 4 4
  local rc=0 err before
  printf 'notes body\n' > "$W/notes.txt"
  printf '{"f":1}\n' > "$W/f.json"
  run_router "$W" "$W/repo" exec --host pc02 -- axi run </dev/null >/dev/null 2>&1 \
    || bad "setup: forced PC02 run failed"
  step "run: exec -- axi respond --action fix --instructions-file $W/notes.txt"
  run_router "$W" "$W/repo" exec -- axi respond --action fix --instructions-file "$W/notes.txt" \
    </dev/null >/dev/null 2>&1 || bad "the file-flag respond failed"
  grep 'ARGS=axi respond --action fix --instructions -' "$W_LOG" | grep -q 'STDIN=notes body' \
    && ok "the file flag became stdin and the file content arrived on PC02" \
    || { bad "the file flag was not rewritten to stdin"; show; }
  before=$(wc -l < "$W_LOG")
  step "run: exec -- axi respond --intent-file a --instructions-file b  (two stdin consumers)"
  rc=0
  err=$(run_router "$W" "$W/repo" exec -- axi respond --action fix \
    --intent-file "$W/notes.txt" --instructions-file "$W/f.json" </dev/null 2>&1) || rc=$?
  [ "$rc" = 3 ] && ok "two file flags are refused with exit 3" || bad "two file flags exited $rc instead of 3"
  printf '%s\n' "$err" | grep -qi 'only one' \
    && ok "the refusal explains the single stdin stream" || bad "unclear two-file refusal: $err"
  [ "$(wc -l < "$W_LOG")" = "$before" ] && ok "the refused command never reached a daemon" \
    || { bad "a refused two-file command reached the remote daemon"; show; }
  local order
  for order in file-first stdin-first; do
    case "$order" in
      file-first) set -- axi respond --action fix --add-finding-file "$W/f.json" --instructions - ;;
      stdin-first) set -- axi respond --action fix --instructions - --add-finding-file "$W/f.json" ;;
    esac
    rc=0
    err=$(run_router "$W" "$W/repo" exec -- "$@" </dev/null 2>&1) || rc=$?
    [ "$rc" = 3 ] && ok "$order: a caller stdin flag plus a file flag is refused with exit 3" \
      || bad "$order: exited $rc instead of 3: $err"
    printf '%s\n' "$err" | grep -qi 'stdin' \
      && ok "$order: the refusal names stdin" || bad "$order: refusal does not name stdin: $err"
  done
  [ "$(wc -l < "$W_LOG")" = "$before" ] && ok "no contended command reached a daemon" \
    || { bad "a contended command still reached the remote daemon"; show; }
}

s7_env_sanitized() {
  sn "S7  a run sent to PC02 does not inherit PC02's own test-offload worker settings"
  world s7 4 1
  local i
  for i in 1 2 3 4; do db_run "$W_PRIM/state.sqlite" "p$i" '' '' running; done
  step "caller env has FM_PC02_OFFLOAD_DISABLE=1 FM_PC02_HOSTNAME=pc02-worker; run: exec -- axi run"
  EXTRA_ENV="FM_PC02_OFFLOAD_DISABLE=1 FM_PC02_HOSTNAME=pc02-worker"
  run_router "$W" "$W/repo" exec -- axi run </dev/null >/dev/null 2>&1 || bad "the routed run failed"
  EXTRA_ENV=""
  grep -qF 'ARGS=axi run ENV[FM_PC02_OFFLOAD_DISABLE=unset][FM_PC02_HOSTNAME=unset]' "$W_LOG" \
    && ok "PC02's no-mistakes ran without the worker's disable switch and host identity" \
    || { bad "the forwarded command inherited the worker's PC02 settings"; show; }
}

s8_exit_contracts() {
  sn "S8  documented exits: a forwarded status is passed through, no healthy host exits 1"
  world s8 4 4
  local rc=0 out
  NM_EXIT=7
  export NM_EXIT
  step "no-mistakes exits 7; run: exec --host pc01 -- axi run"
  run_router "$W" "$W/repo" exec --host pc01 -- axi run </dev/null >/dev/null 2>&1 || rc=$?
  NM_EXIT=0
  export NM_EXIT
  [ "$rc" = 7 ] && ok "exec returned the forwarded no-mistakes status 7 unchanged" \
    || bad "exec remapped status 7 to $rc"
  step "all daemons failing; run: status"
  world s8b 4 4
  local out2
  : > "$W/daemon-down"
  rc=0
  out2=$(run_router "$W" "$W/repo" status 2>&1) || rc=$?
  [ "$rc" = 1 ] && ok "status exits 1 when no configured host daemon is healthy" \
    || bad "status exited $rc instead of 1: $out2"
  printf '%s\n' "$out2" | grep -q '^pc01 health=down active=? max=4 free=?' \
    && ok "status reports every host down" || bad "unexpected status output: $out2"
  if run_router "$W" "$W/repo" select >/dev/null 2>&1; then
    bad "select succeeded while every daemon was down"
  else
    ok "select exits nonzero while every daemon is down"
  fi

  step "real no-mistakes CLI on a disposable daemon home; run: status and select"
  mkdir -p "$W/cfg-real" "$W/home2/nm-home"
  cat > "$W/cfg-real/validation-hosts" <<CFG
primary_name=pc01
primary_nm_home=$W/home2/nm-home
primary_max=4
CFG
  rc=0
  out2=$( cd "$W/repo" && env -u FM_PC02_OFFLOAD_DISABLE -u FM_PC02_HOSTNAME -u FM_HOME \
      -u FM_ROOT_OVERRIDE PATH="$PATH" HOME="$W/home2" FM_CONFIG_OVERRIDE="$W/cfg-real" \
      "$ROUTER" status 2>&1 ) || rc=$?
  printf '%s\n' "$out2" | sed 's/^/       real-cli| /'
  printf '%s\n' "$out2" | grep -qx 'pc01 health=ok active=? max=4 free=?' \
    && ok "the real CLI's disposable daemon reads as an unknown slot count (fail closed)" \
    || bad "unexpected status line from the real CLI: $out2"
  rc=0
  out2=$( cd "$W/repo" && env -u FM_PC02_OFFLOAD_DISABLE -u FM_PC02_HOSTNAME -u FM_HOME \
      -u FM_ROOT_OVERRIDE PATH="$PATH" HOME="$W/home2" FM_CONFIG_OVERRIDE="$W/cfg-real" \
      "$ROUTER" select 2>&1 ) || rc=$?
  [ "$rc" = 1 ] && ok "the real CLI's unknown slot count is not selected (select exits 1)" \
    || bad "select exited $rc instead of 1: $out2"
  ps -eo pid,cmd | grep -F "no-mistakes daemon run --root $W/home2" | grep -v grep \
    && bad "the real CLI started a daemon for the disposable home" \
    || ok "no daemon was started for the disposable home"
}

s9_local_rerun() {
  sn "S9  a local rerun is forwarded to the local daemon instead of being refused"
  world s9 1 1
  local rc=0
  db_repo "$W_PRIM/state.sqlite" repo "$W/repo"
  run_router "$W" "$W/repo" exec -- axi run </dev/null >/dev/null 2>&1 \
    || bad "setup: local run failed"
  db_run "$W_PRIM/state.sqlite" r1 repo main running
  step "recorded pc01 with the branch's run active; run: exec -- rerun"
  run_router "$W" "$W/repo" exec -- rerun </dev/null >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ] && ok "the local rerun was forwarded (exit 0)" || bad "the local rerun exited $rc"
  grep -q "NM_HOME=$W_PRIM ARGS=rerun" "$W_LOG" \
    && ok "PC01's daemon received the rerun" || { bad "the rerun did not reach PC01's daemon"; show; }
  grep -q "NM_HOME=$W_OVER ARGS=rerun" "$W_LOG" \
    && bad "the local rerun was routed to PC02" || ok "the local rerun was not rerouted to PC02"
}

# ------------------------------------------- counterfactuals (older revisions)

cf_headless() {
  local rev=$1
  ROUTER=$(prepare_prefix "$rev")
  printf '\n   (router under test for counterfactual: %s -> %s)\n' "$rev" "$ROUTER"
  case "$MODE" in
    stdin)
      world cf5 4 4
      local wt
      run_router "$W" "$W/repo" exec --host pc02 -- axi run </dev/null >/dev/null 2>&1
      wt=$(remote_wt)
      ( cd "$W/repo" && printf 'fix X\n' | env -u FM_PC02_OFFLOAD_DISABLE -u FM_PC02_HOSTNAME \
          PATH="$W/bin:$W/sshbin:$PATH" HOME="$W/home" FM_CONFIG_OVERRIDE="$W_CFG" \
          FM_PC02_OFFLOAD_PERSONAL_USE_FLAG=.fm-pc02-personal-use \
          "$ROUTER" exec -- axi respond --action fix --instructions - ) >/dev/null 2>&1
      show
      grep -q 'STDIN=fix X' "$W_LOG" \
        && ok "the earlier revision delivers the piped instructions (regression absent)" \
        || ok "the earlier revision loses the piped instructions to its own probes (regression reproduced)"
      ;;
    env)
      world cf7 4 1
      local i
      for i in 1 2 3 4; do db_run "$W_PRIM/state.sqlite" "p$i" '' '' running; done
      EXTRA_ENV="FM_PC02_OFFLOAD_DISABLE=1 FM_PC02_HOSTNAME=pc02-worker"
      run_router "$W" "$W/repo" exec -- axi run </dev/null >/dev/null 2>&1
      EXTRA_ENV=""
      show
      grep -qF 'FM_PC02_OFFLOAD_DISABLE=1][FM_PC02_HOSTNAME=pc02-worker' "$W_LOG" \
        && ok "the earlier revision hands the host's worker settings to the validation (regression reproduced)" \
        || ok "the earlier revision already strips the worker settings (regression absent)"
      ;;
  esac
}

run_scenarios() {
  s1_free_slot_routing
  s2_primary_first_and_queue
  s3_personal_use_switch
  s4_sticky_follow_and_reselect
  s5_piped_stdin
  s6_file_flags
  s7_env_sanitized
  s8_exit_contracts
  s9_local_rerun
}

printf 'router under test: %s\n' "$ROUTER"
printf 'worktree:          %s\n' "$WT"
printf 'mode:              %s\n' "$MODE"
case "$MODE" in
  current) run_scenarios ;;
  stdin) cf_headless 42175378 ;;
  env) cf_headless 78330332 ;;
  *) echo "unknown MODE: $MODE" >&2; exit 2 ;;
esac

printf '\n----\nPASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ] || exit 1
