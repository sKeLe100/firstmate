#!/usr/bin/env bash
# Behavioral coverage for bin/fm-nm-host.sh: slot counting from each host's
# no-mistakes state database (including terminal statuses that must not hold a
# slot), primary-then-overflow selection, the all-full and unhealthy refusals,
# the all-full queue fallback, malformed-config refusal, unreadable-database
# fail-closed behavior, local exec forwarding, the recorded host following
# non-run commands until reset (including a host forced with --host), a fresh
# run re-selecting by current slot availability once its earlier run finished,
# the documented failure exits (a forwarded no-mistakes status and a status with
# no healthy host), and the PC02 personal-use switch stopping overflow routing
# through bin/fm-pc02-personal-use.sh, both for selection and for a recorded
# overflow host.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-nm-host)
HOST="$ROOT/bin/fm-nm-host.sh"

# A private HOME and cleared personal-use overrides keep the switch reading out
# of the host's real environment, so selection never depends on it.
HOME="$TMP_ROOT/home"
mkdir -p "$HOME"
export HOME
unset FM_PC02_HOSTNAME FM_PC02_OFFLOAD_PERSONAL_USE_FLAG

# make_host <status>...: a fresh fake no-mistakes home whose database holds one
# run per given status.
make_host() {
  local home
  home=$(mktemp -d "$TMP_ROOT/host.XXXXXX")
  python3 - "$home/state.sqlite" "$@" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute('create table runs (id text, status text)')
for i, status in enumerate(sys.argv[2:]):
    c.execute('insert into runs values (?, ?)', ('r%d' % i, status))
c.commit()
PY
  printf '%s\n' "$home"
}

# make_config <file> <primary-max> <primary-status...> -- <overflow-status...>
make_config() {
  local file=$1 max=$2
  shift 2
  local primary=() overflow=() seen=0 s home overflow_home
  for s in "$@"; do
    if [ "$s" = "--" ]; then seen=1; continue; fi
    if [ "$seen" = 1 ]; then overflow+=("$s"); else primary+=("$s"); fi
  done
  mkdir -p "$(dirname "$file")"
  if [ "${#primary[@]}" -gt 0 ]; then
    home=$(make_host "${primary[@]}")
  else
    home=$(make_host)
  fi
  if [ "${#overflow[@]}" -gt 0 ]; then
    overflow_home=$(make_host "${overflow[@]}")
  else
    overflow_home=$(make_host)
  fi
  cat > "$file" <<CFG
primary_name=pc01
primary_ssh=
primary_nm_home=$home
primary_max=$max
overflow_name=pc02
overflow_ssh=
overflow_nm_home=$overflow_home
overflow_max=1
CFG
}

# install_fake_nm <dir> [down] [exit-code]: a no-mistakes that reports a daemon
# (healthy, or down when "down") and logs every other invocation with the
# NM_HOME it saw, then exits exit-code.
install_fake_nm() {
  local dir=$1 down=${2:-} rc=${3:-0} fakebin log
  fakebin=$(fm_fakebin "$dir")
  log="$dir/nm.log"
  cat > "$fakebin/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = daemon ]; then
  [ "${down}" = down ] && exit 1
  exit 0
fi
printf 'NM_HOME=%s ARGS=%s\n' "\${NM_HOME:-}" "\$*" >> "$log"
exit $rc
SH
  chmod +x "$fakebin/no-mistakes"
  printf '%s\n' "$fakebin"
}

# install_fake_nm_stdin <dir> <log>: like install_fake_nm but also records the
# standard input it received, so a test can prove a file flag was rewritten to
# the stdin form and its content fed through ssh rather than forwarded as a path.
install_fake_nm_stdin() {
  local dir=$1 log=$2 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = daemon ]; then exit 0; fi
stdin=""
if [ ! -t 0 ]; then stdin=\$(cat); fi
printf 'NM_HOME=%s ARGS=%s STDIN=%s\n' "\${NM_HOME:-}" "\$*" "\$stdin" >> "$log"
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
  printf '%s\n' "$fakebin"
}

# install_fake_nm_env <dir>: like install_fake_nm, but also records whether the
# overflow host's own PC02 test-offload settings reached the invocation, so a
# test can prove the router strips them before a validation runs there.
install_fake_nm_env() {
  local dir=$1 fakebin log
  fakebin=$(fm_fakebin "$dir")
  log="$dir/nm.log"
  cat > "$fakebin/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = daemon ]; then exit 0; fi
printf 'NM_HOME=%s ARGS=%s PC02_ENV[FM_PC02_OFFLOAD_DISABLE=%s][FM_PC02_HOSTNAME=%s]\n' \\
  "\${NM_HOME:-}" "\$*" "\${FM_PC02_OFFLOAD_DISABLE-unset}" "\${FM_PC02_HOSTNAME-unset}" >> "$log"
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
  printf '%s\n' "$fakebin"
}

run_status() {  # <config-dir> <fakebin> [host]
  local cfg=$1 fakebin=$2
  shift 2
  PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" status "$@"
}

handed_off_is_terminal() {
  make_config "$TMP_ROOT/c1/validation-hosts" 2 handed_off -- --
  local fakebin out
  fakebin=$(install_fake_nm "$TMP_ROOT/c1")
  out=$(run_status "$TMP_ROOT/c1" "$fakebin") || fail "status exited nonzero"
  printf '%s\n' "$out" | grep -qx 'pc01 health=ok active=0 max=2 free=2' \
    || fail "handed_off run counted as active: $out"
  pass "a terminal handed_off run does not hold a slot"
}

select_prefers_primary() {
  make_config "$TMP_ROOT/c2/validation-hosts" 1 -- --
  local fakebin out
  fakebin=$(install_fake_nm "$TMP_ROOT/c2")
  out=$(PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c2" "$HOST" select) || fail "select exited nonzero"
  [ "$out" = pc01 ] || fail "expected primary pc01, got '$out'"
  pass "select prefers the primary host when it has a free slot"
}

select_overflows_when_primary_full() {
  make_config "$TMP_ROOT/c3/validation-hosts" 1 running -- --
  local fakebin out
  fakebin=$(install_fake_nm "$TMP_ROOT/c3")
  out=$(PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c3" "$HOST" select) || fail "select exited nonzero"
  [ "$out" = pc02 ] || fail "expected overflow pc02, got '$out'"
  pass "select overflows to the secondary host when the primary is full"
}

select_fails_when_all_full() {
  make_config "$TMP_ROOT/c4/validation-hosts" 1 running -- running
  local fakebin
  fakebin=$(install_fake_nm "$TMP_ROOT/c4")
  if PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c4" "$HOST" select >/dev/null 2>&1; then
    fail "select succeeded with every host full"
  fi
  pass "select exits nonzero when every host is full"
}

unhealthy_host_is_not_selected() {
  make_config "$TMP_ROOT/c5/validation-hosts" 1 -- --
  local fakebin
  fakebin=$(install_fake_nm "$TMP_ROOT/c5" down)
  if PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c5" "$HOST" select >/dev/null 2>&1; then
    fail "select chose an unhealthy host"
  fi
  pass "select refuses when no host daemon is healthy"
}

unreadable_db_fails_closed() {
  mkdir -p "$TMP_ROOT/c6"
  local fakebin out
  fakebin=$(install_fake_nm "$TMP_ROOT/c6")
  cat > "$TMP_ROOT/c6/validation-hosts" <<CFG
primary_name=pc01
primary_nm_home=$TMP_ROOT/c6/missing-home
primary_max=4
CFG
  out=$(run_status "$TMP_ROOT/c6" "$fakebin") || fail "status exited nonzero"
  printf '%s\n' "$out" | grep -q 'active=? max=4 free=?' || fail "unreadable db was not fail-closed: $out"
  if PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c6" "$HOST" select >/dev/null 2>&1; then
    fail "select chose a host with an unreadable slot reading"
  fi
  pass "an unreadable slot reading counts as full"
}

status_fails_when_no_host_healthy() {
  make_config "$TMP_ROOT/c18/validation-hosts" 1 -- --
  local fakebin rc=0
  fakebin=$(install_fake_nm "$TMP_ROOT/c18" down)
  run_status "$TMP_ROOT/c18" "$fakebin" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ] || fail "status exited $rc instead of 1 with every daemon down"
  pass "status exits 1 when no configured host daemon is healthy"
}

bad_config_is_usage_error() {
  mkdir -p "$TMP_ROOT/c7"
  printf 'primary_nm_home=/tmp/x\nprimary_max=zero\n' > "$TMP_ROOT/c7/validation-hosts"
  if FM_CONFIG_OVERRIDE="$TMP_ROOT/c7" "$HOST" status >/dev/null 2>&1; then
    fail "malformed max was accepted"
  fi
  pass "a non-numeric max is a usage error"
}

exec_forwards_with_host_nm_home() {
  make_config "$TMP_ROOT/c8/validation-hosts" 1 -- --
  local fakebin out primary_home
  fakebin=$(install_fake_nm "$TMP_ROOT/c8")
  primary_home=$(sed -n 's/^primary_nm_home=//p' "$TMP_ROOT/c8/validation-hosts")
  out=$(PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c8" "$HOST" exec --host pc01 -- axi status)
  [ -z "$out" ] || fail "fake no-mistakes wrote to stdout unexpectedly: $out"
  grep -q "NM_HOME=$primary_home ARGS=axi status" "$TMP_ROOT/c8/nm.log" \
    || fail "exec did not forward with the host NM_HOME: $(cat "$TMP_ROOT/c8/nm.log" 2>/dev/null)"
  pass "exec forwards the command with the selected host's NM_HOME"
}

exec_queues_on_primary_when_all_full() {
  make_config "$TMP_ROOT/c9/validation-hosts" 1 running -- running
  local fakebin primary_home
  fakebin=$(install_fake_nm "$TMP_ROOT/c9")
  primary_home=$(sed -n 's/^primary_nm_home=//p' "$TMP_ROOT/c9/validation-hosts")
  PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c9" "$HOST" exec -- axi run >/dev/null 2>&1
  grep -q "NM_HOME=$primary_home ARGS=axi run" "$TMP_ROOT/c9/nm.log" \
    || fail "exec did not queue on the primary when every host was full"
  pass "exec queues on the primary when every host is full"
}

exec_returns_forwarded_status() {
  make_config "$TMP_ROOT/c19/validation-hosts" 1 -- --
  local fakebin rc=0
  fakebin=$(install_fake_nm "$TMP_ROOT/c19" "" 7)
  PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c19" "$HOST" exec --host pc01 -- axi run >/dev/null 2>&1 || rc=$?
  [ "$rc" = 7 ] || fail "exec remapped the forwarded no-mistakes status 7 to $rc"
  pass "exec returns the forwarded no-mistakes status unchanged"
}

# make_scoped_host <home> <project-root>: a host database whose runs are scoped
# to the project registered at the given working path, as the daemon records
# them. It holds no runs.
make_scoped_host() {
  local home=$1 root=$2
  mkdir -p "$home"
  python3 - "$home/state.sqlite" "$root" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute('create table repos (id text primary key, working_path text unique, upstream_url text)')
c.execute('create table runs (id text, repo_id text, branch text, status text)')
c.execute('insert into repos values (?, ?, ?)', ('repo', sys.argv[2], 'origin'))
c.commit()
PY
}

# add_scoped_run <home> <branch> <status>: record one run of the project on the
# branch in that host's database.
add_scoped_run() {
  python3 - "$1/state.sqlite" "$2" "$3" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute('insert into runs values (?, ?, ?, ?)', ('r', 'repo', sys.argv[2], sys.argv[3]))
c.commit()
PY
}

# write_scoped_config <cfg> <primary-home> <overflow-home>: primary and a local
# overflow host, one slot each.
write_scoped_config() {
  cat > "$1/validation-hosts" <<CFG
primary_name=pc01
primary_nm_home=$2
primary_max=1
overflow_name=pc02
overflow_ssh=
overflow_nm_home=$3
overflow_max=1
CFG
}

# scoped_world <cfg>: a project checkout on a branch, a primary host with this
# project's earlier run already finished, and an empty overflow host. Sets
# scoped_repo, scoped_root, scoped_branch, scoped_primary, scoped_overflow.
scoped_world() {
  local cfg=$1
  scoped_repo="$cfg/repo"
  mkdir -p "$scoped_repo"
  git -C "$scoped_repo" init -q
  printf 'base\n' > "$scoped_repo/file.txt"
  git -C "$scoped_repo" add file.txt
  git -C "$scoped_repo" -c user.email=t@t -c user.name=t commit -qm base
  scoped_root=$(dirname "$(git -C "$scoped_repo" rev-parse --path-format=absolute --git-common-dir)")
  scoped_branch=$(git -C "$scoped_repo" rev-parse --abbrev-ref HEAD)
  scoped_primary="$cfg/primary-home"
  scoped_overflow="$cfg/overflow-home"
  make_scoped_host "$scoped_primary" "$scoped_root"
  make_scoped_host "$scoped_overflow" "$scoped_root"
  write_scoped_config "$cfg" "$scoped_primary" "$scoped_overflow"
}

# The usual worker loop runs, fails, fixes, and runs again. Once the earlier run
# on the primary is finished, a fresh run must follow the current slot counts
# again instead of inheriting the recorded host, or it queues for hours behind
# a full primary while the overflow host sits idle.
finished_primary_run_reselects_overflow() {
  local cfg="$TMP_ROOT/c20" fakebin
  scoped_world "$cfg"
  # The branch's earlier run on the primary is terminal, so it holds no slot.
  add_scoped_run "$scoped_primary" "$scoped_branch" failed
  fakebin=$(install_fake_nm "$cfg")
  ( cd "$scoped_repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec -- axi run ) \
    || fail "the first run failed"
  grep -q "NM_HOME=$scoped_primary ARGS=axi run" "$cfg/nm.log" \
    || fail "the first run did not take the free primary"
  # Another branch's run now fills the primary's only slot.
  add_scoped_run "$scoped_primary" other-branch running
  ( cd "$scoped_repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec -- axi run ) \
    || fail "the second run failed"
  grep -q "NM_HOME=$scoped_overflow ARGS=axi run" "$cfg/nm.log" \
    || fail "a finished primary run kept a fresh run queueing on the full primary: $(cat "$cfg/nm.log")"
  ( cd "$scoped_repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec -- axi status ) \
    || fail "status after the re-selected run failed"
  grep -q "NM_HOME=$scoped_overflow ARGS=axi status" "$cfg/nm.log" \
    || fail "the re-selected host was not recorded for later commands"
  pass "a fresh run re-selects the overflow host once the recorded run has finished"
}

# A repeated `axi run` while the branch has an active run on the recorded
# primary must reattach there. The primary is full because of that very run, so
# a reading that missed it would start a second, duplicate validation on the
# free overflow host.
local_reattach_keeps_recorded_primary() {
  local cfg="$TMP_ROOT/c21" fakebin runs
  scoped_world "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  ( cd "$scoped_repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec -- axi run ) \
    || fail "the first run failed"
  add_scoped_run "$scoped_primary" "$scoped_branch" running
  ( cd "$scoped_repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec -- axi run ) \
    || fail "the repeated run failed"
  runs=$(grep -c "NM_HOME=$scoped_primary ARGS=axi run" "$cfg/nm.log")
  [ "$runs" = 2 ] \
    || fail "a repeated run did not reattach on the recorded primary: $(cat "$cfg/nm.log")"
  if grep -q "NM_HOME=$scoped_overflow ARGS=axi run" "$cfg/nm.log"; then
    fail "a repeated run on an active branch also started on the overflow host: $(cat "$cfg/nm.log")"
  fi
  pass "a repeated axi run reattaches on the recorded primary instead of overflowing"
}

# The local primary rebuilds nothing for a rerun, so a rerun there is forwarded
# to that daemon unchanged even while the branch has an active run: the refusal
# protects only the remote rebuild path, and the local daemon owns its own run.
local_rerun_forwards_while_branch_active() {
  local cfg="$TMP_ROOT/r22" fakebin rc=0
  scoped_world "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  ( cd "$scoped_repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec -- axi run ) \
    || fail "the first run failed"
  add_scoped_run "$scoped_primary" "$scoped_branch" running
  ( cd "$scoped_repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec -- rerun ) \
    >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ] || fail "a local rerun with an active run exited $rc instead of forwarding"
  grep -q "NM_HOME=$scoped_primary ARGS=rerun" "$cfg/nm.log" \
    || fail "a local rerun did not reach the recorded primary's daemon: $(cat "$cfg/nm.log")"
  if grep -q "NM_HOME=$scoped_overflow ARGS=rerun" "$cfg/nm.log"; then
    fail "a local rerun was routed to the other host: $(cat "$cfg/nm.log")"
  fi
  pass "a local rerun forwards to the recorded daemon while the branch is active"
}

sticky_survives_slot_change_until_reset() {
  local cfg="$TMP_ROOT/c10" fakebin repo primary_home overflow_home
  make_config "$cfg/validation-hosts" 1 -- --
  fakebin=$(install_fake_nm "$cfg")
  primary_home=$(sed -n 's/^primary_nm_home=//p' "$cfg/validation-hosts")
  overflow_home=$(sed -n 's/^overflow_nm_home=//p' "$cfg/validation-hosts")
  repo="$cfg/repo"
  mkdir -p "$repo"
  git -C "$repo" init -q

  ( cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec -- axi run ) \
    || fail "first exec failed"
  grep -q "NM_HOME=$primary_home ARGS=axi run" "$cfg/nm.log" || fail "first run not on primary"

  # Fill the primary. The sticky record must still route there.
  python3 - "$primary_home/state.sqlite" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("insert into runs values ('extra','running')")
c.commit()
PY
  ( cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec -- axi status ) \
    || fail "second exec failed"
  grep -q "NM_HOME=$primary_home ARGS=axi status" "$cfg/nm.log" \
    || fail "sticky host was not kept after the primary filled"

  # After reset a fresh run must re-select and now overflow.
  ( cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" reset ) >/dev/null \
    || fail "reset failed"
  ( cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec -- axi run ) \
    || fail "third exec failed"
  grep -q "NM_HOME=$overflow_home ARGS=axi run" "$cfg/nm.log" \
    || fail "reset did not re-select the overflow host"
  pass "the sticky host survives a slot change until reset"
}

config_refusals() {
  mkdir -p "$TMP_ROOT/c11"
  printf 'primary_nm_home=/tmp/x\nprimary_ssh=buildhost\n' > "$TMP_ROOT/c11/validation-hosts"
  if FM_CONFIG_OVERRIDE="$TMP_ROOT/c11" "$HOST" status >/dev/null 2>&1; then
    fail "a non-empty primary_ssh was accepted"
  fi
  printf 'primary_nm_home=/tmp/x\nsurprise_key=1\n' > "$TMP_ROOT/c11/validation-hosts"
  if FM_CONFIG_OVERRIDE="$TMP_ROOT/c11" "$HOST" status >/dev/null 2>&1; then
    fail "an unknown config key was accepted"
  fi
  pass "an unsupported primary_ssh and an unknown key are usage errors"
}

unknown_host_is_usage_error() {
  make_config "$TMP_ROOT/c12/validation-hosts" 1 -- --
  local fakebin rc=0
  fakebin=$(install_fake_nm "$TMP_ROOT/c12")
  PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c12" "$HOST" exec --host nope -- axi status >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || fail "an unknown --host exited $rc instead of the usage error 2"
  pass "an unknown --host is a usage error"
}

forced_run_records_host() {
  local cfg="$TMP_ROOT/c14" fakebin repo overflow_home
  make_config "$cfg/validation-hosts" 1 -- --
  fakebin=$(install_fake_nm "$cfg")
  overflow_home=$(sed -n 's/^overflow_nm_home=//p' "$cfg/validation-hosts")
  repo="$cfg/repo"
  mkdir -p "$repo"
  git -C "$repo" init -q
  ( cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec --host pc02 -- axi run ) \
    || fail "forced local run failed"
  ( cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec -- axi status ) \
    || fail "follow-up command failed"
  grep -q "NM_HOME=$overflow_home ARGS=axi status" "$cfg/nm.log" \
    || fail "a run forced with --host was not recorded: $(cat "$cfg/nm.log" 2>/dev/null)"
  pass "a forced local run records its host for later commands"
}

detached_head_is_refused_remotely() {
  local cfg="$TMP_ROOT/r4" fakebin sshbin repo
  setup_remote_world "$cfg"
  write_remote_config "$cfg" running
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  git -C "$repo" checkout -q --detach HEAD
  if ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1; then
    fail "a detached HEAD was routed"
  fi
  pass "a detached HEAD is refused on the remote path"
}


# install_fake_ssh <dir> [fail|ownerfail|probefail|drain]: a fake ssh that drops
# options and the host and runs the remote command locally, so the remote path
# is exercised without a second host. "fail" makes every call fail;
# "ownerfail" fails only the personal-use owner's status probe, which is the one
# command that reads the switch's flag file; "probefail" fails only a
# worktree-presence probe; "drain" models a real ssh client, which reads its own
# stdin and forwards it to whatever it runs, so a remote command that ignores
# stdin still consumes it. The commands that really read stdin - the forwarded
# no-mistakes command, the state-database program fed on stdin, and git's
# transport - are exempt, because there ssh's forwarding is the interface.
install_fake_ssh() {
  local dir=$1 fail=${2:-} fakebin drain=""
  fakebin=$(fm_fakebin "$dir")
  if [ "$fail" = drain ]; then
    drain='case "$*" in
  *exec*no-mistakes*|*python3*|*git-receive-pack*|*git-upload-pack*|*git-upload-archive*) : ;;
  *) cat >/dev/null ;;
esac'
  fi
  cat > "$fakebin/ssh" <<SH
#!/usr/bin/env bash
case "$fail" in
  fail) exit 255 ;;
  ownerfail)
    for arg in "\$@"; do
      case "\$arg" in
        *fm-pc02-personal-use*) exit 255 ;;
      esac
    done
    ;;
  probefail)
    for arg in "\$@"; do
      case "\$arg" in
        *'test\ -d'*) exit 255 ;;
      esac
    done
    ;;
esac
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    -o) shift 2 ;;
    -o*) shift ;;
    -*) shift ;;
    *) shift; break ;;
  esac
done
$drain
exec bash -c "\$*"
SH
  chmod +x "$fakebin/ssh"
  printf '%s\n' "$fakebin"
}

# make_project <dir> <origin>: a checkout of branch main whose origin is the
# given repository, with one pushed commit.
make_project() {
  local dir=$1 origin=$2
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  git -C "$dir" remote add origin "$origin"
  printf 'base\n' > "$dir/file.txt"
  git -C "$dir" add file.txt
  git -C "$dir" -c user.email=t@t -c user.name=t commit -qm base
  git -C "$dir" push -q origin main
}

# setup_remote_world <cfg>: a local bare origin whose HEAD is main, and a
# checkout of branch main. The origin's own HEAD is main, so the mirror's clone
# checks out main and preparation must cope with owning that branch.
setup_remote_world() {
  local cfg=$1
  mkdir -p "$cfg"
  git init -q --bare "$cfg/origin.git"
  git -C "$cfg/origin.git" symbolic-ref HEAD refs/heads/main
  make_project "$cfg/repo" "$cfg/origin.git"
}

# write_remote_config <cfg> <primary-status...>: primary max 1, overflow remote.
write_remote_config() {
  local cfg=$1
  shift
  local home
  if [ "$#" -gt 0 ]; then home=$(make_host "$@"); else home=$(make_host); fi
  mkdir -p "$cfg/nm-home"
  python3 - "$cfg/nm-home/state.sqlite" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute('create table repos (id text primary key, working_path text unique, upstream_url text)')
c.execute('create table runs (id text, repo_id text, branch text, status text)')
c.commit()
PY
  cat > "$cfg/validation-hosts" <<CFG
primary_name=pc01
primary_nm_home=$home
primary_max=1
overflow_name=pc02
overflow_ssh=pc02
overflow_nm_home=$cfg/nm-home
overflow_max=1
overflow_mirror_root=$cfg/mirror-root
CFG
}

# remote_mirrors <cfg>: every mirror clone the router created under the
# configured root, discovered from the filesystem rather than re-derived from
# its naming.
remote_mirrors() {
  local dir found=1
  for dir in "$1"/mirror-root/*/; do
    [ -d "$dir/.git" ] || continue
    printf '%s\n' "${dir%/}"
    found=0
  done
  return "$found"
}

# remote_mirror <cfg>: the single mirror clone the router created.
remote_mirror() {
  remote_mirrors "$1" | head -n 1
}

# remote_worktrees <cfg>: every per-branch worktree the router created.
remote_worktrees() {
  local dir found=1
  for dir in "$1"/worktrees/*/*/; do
    [ -d "$dir" ] || continue
    printf '%s\n' "${dir%/}"
    found=0
  done
  return "$found"
}

# remote_worktree <cfg>: the single per-branch worktree the router created.
remote_worktree() {
  remote_worktrees "$1" | head -n 1
}

# add_remote_repo <cfg> <id> <working-path> <upstream-url>: register a mirrored
# repository in the overflow daemon's database.
add_remote_repo() {
  python3 - "$1/nm-home/state.sqlite" "$2" "$3" "$4" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute('insert or ignore into repos values (?, ?, ?)', sys.argv[2:5])
c.commit()
PY
}

# add_remote_run <cfg> <repo-id> <branch> <status>: record one overflow run so
# the routing code can tell a reattach (non-terminal) from a new run.
add_remote_run() {
  python3 - "$1/nm-home/state.sqlite" "$2" "$3" "$4" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute('insert into runs values (?, ?, ?, ?)', ('r-' + sys.argv[4], sys.argv[2], sys.argv[3], sys.argv[4]))
c.commit()
PY
}

# add_current_repo <cfg>: register this project's mirror as no-mistakes would.
add_current_repo() {
  add_remote_repo "$1" repo "$(remote_mirror "$1")" "$1/origin.git"
}

remote_exec_prepares_and_reuses_worktree() {
  local cfg="$TMP_ROOT/r1" fakebin repo wt marker
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "remote run failed"
  wt=$(remote_worktree "$cfg")
  [ -n "$wt" ] || fail "remote worktree was not created"
  [ -d "$(remote_mirror "$cfg")/.git" ] || fail "mirror was not cloned"
  marker="$wt/.keep-marker"
  : > "$marker"
  # No --host: the forced run above must be recorded, and the primary still has
  # a free slot, so only the record can route this back to PC02.
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- axi status ) || fail "remote status failed"
  [ -f "$marker" ] || fail "a non-run command rebuilt the remote worktree"
  grep -q "ARGS=axi run" "$cfg/nm.log" || fail "run command did not reach the remote no-mistakes"
  grep -q "ARGS=axi status" "$cfg/nm.log" || fail "status command did not reach the remote no-mistakes"
  pass "remote exec prepares a worktree for a run and reuses it for status"
}

remote_failure_does_not_pin_host() {
  local cfg="$TMP_ROOT/r2" fakebin repo rc=0
  setup_remote_world "$cfg"
  # Primary full; overflow healthy but with no mirror root so preparation fails.
  write_remote_config "$cfg" running
  sed -i '/^overflow_mirror_root=/d' "$cfg/validation-hosts"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- axi run ) >/dev/null 2>&1 || rc=$?
  [ "$rc" = 3 ] || fail "a remote preparation failure exited $rc instead of 3"
  local sticky
  sticky=$(git -C "$repo" rev-parse --absolute-git-dir)/fm-nm-host
  [ ! -e "$sticky" ] || fail "a failed remote preparation pinned the host"
  pass "a failed remote preparation exits 3 and does not record the host"
}

remote_nonrun_without_worktree_is_refused() {
  local cfg="$TMP_ROOT/r6" fakebin sshbin repo rc=0 err
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  err=$( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi status 2>&1 >/dev/null ) || rc=$?
  [ "$rc" = 3 ] || fail "a remote non-run command without a worktree exited $rc instead of 3"
  printf '%s\n' "$err" | grep -q 'no remote worktree' \
    || fail "the refusal did not name the missing remote worktree: $err"
  if [ -e "$cfg/nm.log" ] && grep -q 'ARGS=axi status' "$cfg/nm.log"; then
    fail "a refused non-run command still reached no-mistakes"
  fi
  pass "a remote non-run command without a prepared worktree is refused"
}

# A re-cloned mirror (the mirror clone lives on the external drive while the
# worktrees live beside the daemon home) cannot remove the previous worktree,
# and git refuses to add one over an existing directory. Preparation must clear
# that leftover instead of failing every later run on the branch with exit 3.
remote_preparation_recovers_after_mirror_reclone() {
  local cfg="$TMP_ROOT/r9" fakebin sshbin repo wt head
  setup_remote_world "$cfg"
  write_remote_config "$cfg" running
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "first remote run failed"
  wt=$(remote_worktree "$cfg")
  [ -d "$wt" ] || fail "remote worktree was not created"
  add_current_repo "$cfg"
  rm -rf "$(remote_mirror "$cfg")"
  printf 'second\n' >> "$repo/file.txt"
  git -C "$repo" add file.txt
  git -C "$repo" -c user.email=t@t -c user.name=t commit -qm second
  head=$(git -C "$repo" rev-parse HEAD)
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 \
    || fail "preparation failed after the mirror was re-cloned"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$head" ] \
    || fail "the worktree was not reset to the pushed commit"
  [ "$(cat "$wt/file.txt")" = "base
second" ] \
    || fail "the worktree does not carry the pushed content"
  pass "preparation recovers after the mirror clone is re-created"
}

sync_fast_forwards_from_origin() {
  local cfg="$TMP_ROOT/r3" fakebin repo sha
  setup_remote_world "$cfg"
  write_remote_config "$cfg" running
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- axi run ) >/dev/null 2>&1 || fail "remote run failed"
  # Advance origin from a second clone, then sync must fast-forward.
  local other="$cfg/other"
  git -C "$cfg" init -q -b main other
  git -C "$other" remote add origin "$cfg/origin.git"
  git -C "$other" fetch -q origin
  git -C "$other" reset -q --hard origin/main
  printf 'next\n' >> "$other/file.txt"
  git -C "$other" add file.txt
  git -C "$other" -c user.email=t@t -c user.name=t commit -qm next
  git -C "$other" push -q origin main
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" sync ) >/dev/null 2>&1 || fail "sync failed"
  sha=$(git -C "$cfg/origin.git" rev-parse main)
  [ "$(git -C "$repo" rev-parse HEAD)" = "$sha" ] || fail "sync did not fast-forward to origin"
  pass "sync fast-forwards the routed branch from origin"
}

unavailable_flag_blocks_overflow() {
  local cfg="$TMP_ROOT/r5" fakebin sshbin out
  setup_remote_world "$cfg"
  # Primary full, so only the overflow host can take the run.
  write_remote_config "$cfg" running
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  : > "$HOME/.fm-pc02-personal-use"
  out=$( cd "$cfg/repo" && PATH="$fakebin:$sshbin:$PATH" \
    FM_CONFIG_OVERRIDE="$cfg" "$HOST" status ) || fail "status exited nonzero"
  printf '%s\n' "$out" | grep -q '^pc02 .*unavailable=yes' \
    || fail "status did not mark the overflow unavailable while PC02 personal use was on: $out"
  if ( cd "$cfg/repo" && PATH="$fakebin:$sshbin:$PATH" \
      FM_CONFIG_OVERRIDE="$cfg" "$HOST" select ) >/dev/null 2>&1; then
    fail "select chose the overflow host while PC02 personal use was on"
  fi
  rm -f "$HOME/.fm-pc02-personal-use"
  out=$( cd "$cfg/repo" && PATH="$fakebin:$sshbin:$PATH" \
    FM_CONFIG_OVERRIDE="$cfg" "$HOST" select ) || fail "select failed after the switch cleared"
  [ "$out" = pc02 ] || fail "expected the overflow host after the switch cleared, got '$out'"
  pass "the PC02 personal-use switch blocks overflow routing until it clears"
}

# A worktree whose earlier run was routed to the overflow host must not start a
# new run there while the captain's personal-use switch is on: the record
# continues work already there, it never opens PC02 for fresh work.
switch_blocks_recorded_overflow_run() {
  local cfg="$TMP_ROOT/r19" fakebin sshbin repo primary_home wt before
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  primary_home=$(sed -n 's/^primary_nm_home=//p' "$cfg/validation-hosts")
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "first remote run failed"
  wt=$(remote_worktree "$cfg")
  add_current_repo "$cfg"
  git -C "$wt" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'pipeline correction'
  before=$(git -C "$wt" rev-parse HEAD)
  : > "$HOME/.fm-pc02-personal-use"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- axi run ) >/dev/null 2>&1 \
    || fail "a run with the switch on failed instead of routing to the primary"
  rm -f "$HOME/.fm-pc02-personal-use"
  grep -q "NM_HOME=$primary_home ARGS=axi run" "$cfg/nm.log" \
    || fail "a recorded overflow host took a fresh run while PC02 personal use was on: $(cat "$cfg/nm.log")"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$before" ] \
    || fail "the overflow worktree was rebuilt while PC02 personal use was on"
  pass "a recorded overflow host never takes a fresh run while PC02 personal use is on"
}

# axi retry and the top-level rerun continue the run whose state and worktree
# were left on the recorded host, so while that host is unavailable they refuse
# rather than start new work there or lose the preserved run.
switch_refuses_recorded_overflow_retry() {
  local cfg="$TMP_ROOT/r20" fakebin sshbin repo wt before rc=0 rerun_rc=0
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "first remote run failed"
  wt=$(remote_worktree "$cfg")
  git -C "$wt" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'pipeline correction'
  before=$(git -C "$wt" rev-parse HEAD)
  : > "$HOME/.fm-pc02-personal-use"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- axi retry ) >/dev/null 2>&1 || rc=$?
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- rerun ) >/dev/null 2>&1 || rerun_rc=$?
  rm -f "$HOME/.fm-pc02-personal-use"
  [ "$rc" = 3 ] || fail "axi retry on an unavailable recorded host exited $rc instead of 3"
  [ "$rerun_rc" = 3 ] || fail "rerun on an unavailable recorded host exited $rerun_rc instead of 3"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$before" ] \
    || fail "a refused retry or rerun rebuilt the overflow worktree"
  if grep -q 'ARGS=axi retry' "$cfg/nm.log" || grep -q 'ARGS=rerun' "$cfg/nm.log"; then
    fail "a refused retry or rerun still reached no-mistakes"
  fi
  pass "the PC02 personal-use switch refuses a retry or rerun that needs the overflow host"
}

personal_use_reading_fails_closed() {
  local cfg="$TMP_ROOT/r8" fakebin sshbin out
  setup_remote_world "$cfg"
  write_remote_config "$cfg" running
  fakebin=$(install_fake_nm "$cfg")
  # Health and slot reads succeed; only the owner's status probe fails.
  sshbin=$(install_fake_ssh "$cfg/ssh" ownerfail)
  out=$( cd "$cfg/repo" && PATH="$fakebin:$sshbin:$PATH" \
    FM_CONFIG_OVERRIDE="$cfg" "$HOST" status ) || fail "status exited nonzero"
  printf '%s\n' "$out" | grep -q '^pc02 health=ok active=0 max=1 free=1 unavailable=yes' \
    || fail "an unreadable personal-use reading did not fail closed: $out"
  if ( cd "$cfg/repo" && PATH="$fakebin:$sshbin:$PATH" \
      FM_CONFIG_OVERRIDE="$cfg" "$HOST" select ) >/dev/null 2>&1; then
    fail "select routed to the overflow host while its personal-use reading was unreadable"
  fi
  pass "an unreadable personal-use reading blocks overflow routing"
}

sync_refusals() {
  local cfg="$TMP_ROOT/r7" fakebin sshbin repo err rc
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"

  rc=0
  err=$( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" sync 2>&1 >/dev/null ) || rc=$?
  [ "$rc" = 1 ] || fail "sync without a recorded host exited $rc instead of 1: $err"
  printf '%s\n' "$err" | grep -q 'sync needs a routed worktree' \
    || fail "sync without a recorded host did not say it needs a routed worktree: $err"

  git -C "$repo" checkout -q -b feature
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc01 -- axi run ) >/dev/null 2>&1 || fail "forced local run failed"
  rc=0
  err=$( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" sync 2>&1 >/dev/null ) || rc=$?
  [ "$rc" = 1 ] || fail "sync on a local host exited $rc instead of 1: $err"
  printf '%s\n' "$err" | grep -q 'is local' \
    || fail "sync on a recorded local host did not say it is local: $err"

  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "forced remote run failed"
  rc=0
  err=$( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" sync 2>&1 >/dev/null ) || rc=$?
  [ "$rc" = 1 ] || fail "sync without an origin branch exited $rc instead of 1: $err"
  printf '%s\n' "$err" | grep -q 'origin has no branch' \
    || fail "sync without an origin branch did not name the missing branch: $err"
  pass "sync refuses without a recorded host, on a local host, and without an origin branch"
}

# A repeated `axi run` after --wait elapses (or after respond) must reattach to
# the active run instead of rebuilding and resetting the daemon's registered
# worktree. This reproduces the pre-merge F1 defect.
remote_reattach_preserves_active_worktree() {
  local cfg="$TMP_ROOT/r10" fakebin sshbin repo wt before after primary_home
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  primary_home=$(sed -n 's/^primary_nm_home=//p' "$cfg/validation-hosts")
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "first remote run failed"
  wt=$(remote_worktree "$cfg")
  [ -d "$wt" ] || fail "remote worktree was not created"
  printf 'inflight\n' > "$wt/.inflight"
  git -C "$wt" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'pipeline correction'
  before=$(git -C "$wt" rev-parse HEAD)
  add_current_repo "$cfg"
  add_remote_run "$cfg" repo main running
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- axi run --wait 9m ) >/dev/null 2>&1 || fail "reattach failed"
  [ -f "$wt/.inflight" ] \
    || fail "a reattach rebuilt the active worktree and discarded its files"
  after=$(git -C "$wt" rev-parse HEAD)
  [ "$before" = "$after" ] \
    || fail "a reattach reset the active worktree HEAD ($before -> $after)"
  grep -q "NM_HOME=$cfg/nm-home ARGS=axi run --wait 9m" "$cfg/nm.log" \
    || fail "the repeated run did not reach the recorded overflow host: $(cat "$cfg/nm.log")"
  if grep -q "NM_HOME=$primary_home ARGS=axi run --wait 9m" "$cfg/nm.log"; then
    fail "the repeated run on an active branch also started on the free primary"
  fi
  pass "a repeated axi run reattaches to the active worktree without rebuilding it"
}

# Only a run records its host. A forced non-run command inspects another host's
# daemon without moving the worktree's record, so a run waiting on the recorded
# host still receives the next respond, status or logs.
forced_nonrun_keeps_record() {
  local cfg="$TMP_ROOT/r21" fakebin sshbin repo primary_home remote_status
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  primary_home=$(sed -n 's/^primary_nm_home=//p' "$cfg/validation-hosts")
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "forced remote run failed"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc01 -- axi run ) >/dev/null 2>&1 || fail "forced local run failed"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi status ) >/dev/null 2>&1 || fail "forced remote status failed"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- axi status ) >/dev/null 2>&1 || fail "status on the recorded host failed"
  remote_status=$(grep -c "NM_HOME=$cfg/nm-home ARGS=axi status" "$cfg/nm.log")
  [ "$remote_status" = 1 ] \
    || fail "a forced non-run command moved the record to the overflow host: $(cat "$cfg/nm.log")"
  grep -q "NM_HOME=$primary_home ARGS=axi status" "$cfg/nm.log" \
    || fail "the command after a forced non-run did not reach the recorded primary: $(cat "$cfg/nm.log")"
  pass "a forced non-run command leaves the recorded host unchanged"
}

# axi retry validates the failed run's preserved head, so it must reuse the
# worktree the run left behind and never rebuild it at the local head.
remote_retry_reuses_worktree() {
  local cfg="$TMP_ROOT/r11" fakebin sshbin repo wt head
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "first remote run failed"
  wt=$(remote_worktree "$cfg")
  printf 'preserved\n' > "$wt/.preserved"
  git -C "$wt" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'pipeline correction'
  head=$(git -C "$wt" rev-parse HEAD)
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- axi retry ) >/dev/null 2>&1 || fail "remote retry failed"
  [ -f "$wt/.preserved" ] || fail "axi retry rebuilt the worktree and discarded its files"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$head" ] || fail "axi retry reset the worktree HEAD"
  grep -q 'ARGS=axi retry' "$cfg/nm.log" || fail "retry did not reach the remote no-mistakes"
  pass "axi retry reuses the existing worktree instead of rebuilding it"
}

remote_retry_without_worktree_is_refused() {
  local cfg="$TMP_ROOT/r12" fakebin sshbin repo rc=0 err
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  err=$( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi retry 2>&1 >/dev/null ) || rc=$?
  [ "$rc" = 3 ] || fail "axi retry without a remote worktree exited $rc instead of 3: $err"
  printf '%s\n' "$err" | grep -q 'no remote worktree' \
    || fail "the retry refusal did not name the missing remote worktree: $err"
  pass "axi retry without a prepared worktree is refused"
}

# The top-level `rerun` is the real rerun command; `axi` has no rerun. With no
# recorded host it must go to the primary, whose daemon owns the selected prior
# run, never to an overflow host that never ran the branch.
unrecorded_rerun_routes_to_primary() {
  local cfg="$TMP_ROOT/r13" fakebin sshbin repo primary_home
  setup_remote_world "$cfg"
  # Primary full, so selection would pick the overflow if rerun routed like run.
  write_remote_config "$cfg" running
  primary_home=$(sed -n 's/^primary_nm_home=//p' "$cfg/validation-hosts")
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- rerun ) >/dev/null 2>&1 || fail "top-level rerun failed"
  grep -q "NM_HOME=$primary_home ARGS=rerun" "$cfg/nm.log" \
    || fail "an unrecorded rerun did not go to the primary: $(cat "$cfg/nm.log" 2>/dev/null)"
  if remote_mirrors "$cfg" >/dev/null 2>&1; then
    fail "an unrecorded rerun prepared an overflow mirror"
  fi
  pass "an unrecorded top-level rerun goes to the primary, not a new host"
}

# A rerun on a host that already ran the branch keeps that daemon and rebuilds
# its worktree from the local commit once the branch has no active run there.
recorded_rerun_rebuilds_overflow_worktree() {
  local cfg="$TMP_ROOT/r25" fakebin sshbin repo marker rc=0
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "setup run failed"
  add_current_repo "$cfg"
  marker=$(remote_worktree "$cfg")/marker
  : > "$marker"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- rerun ) >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ] || fail "a recorded rerun with no active run exited $rc"
  [ -e "$marker" ] && fail "a recorded rerun did not rebuild the overflow worktree"
  grep -q 'ARGS=rerun' "$cfg/nm.log" || fail "a recorded rerun did not reach the remote no-mistakes"
  pass "a recorded rerun keeps the daemon and rebuilds the overflow worktree"
}

# A rerun must never destroy a live checkout: while the branch has an active
# run on the recorded host, rerun refuses instead of rebuilding the worktree.
rerun_refuses_while_branch_active() {
  local cfg="$TMP_ROOT/r26" fakebin sshbin repo marker rc=0
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "setup run failed"
  add_current_repo "$cfg"
  add_remote_run "$cfg" repo main running
  marker=$(remote_worktree "$cfg")/marker
  : > "$marker"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- rerun ) >/dev/null 2>&1
  rc=$?
  [ "$rc" = 3 ] || fail "a rerun on an active branch exited $rc instead of 3 (0 would mean it rebuilt)"
  [ -e "$marker" ] || fail "a refused rerun still rebuilt the active worktree"
  grep -q 'ARGS=rerun' "$cfg/nm.log" && fail "a refused rerun still reached no-mistakes"
  pass "a rerun refuses while the branch has an active run on its host"
}

# File-valued flags name files on this host. A remote command runs in its own
# worktree root, so a local relative path does not exist there; the router must
# rewrite the flag to stdin and feed the local file through ssh.
remote_file_flag_uses_stdin() {
  local cfg="$TMP_ROOT/r27" fakebin sshbin repo
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  printf 'intent-from-local-host\n' > "$cfg/repo/remote-intent.txt"
  fakebin=$(install_fake_nm_stdin "$cfg/stdinfake" "$cfg/nm.log")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run --intent-file=remote-intent.txt ) >/dev/null 2>&1 \
    || fail "a remote run with --intent-file failed"
  grep -q 'ARGS=axi run --intent -' "$cfg/nm.log" \
    || fail "intent-file was not rewritten to stdin: $(cat "$cfg/nm.log" 2>/dev/null)"
  grep -q 'STDIN=intent-from-local-host' "$cfg/nm.log" \
    || fail "intent content did not reach the remote no-mistakes on stdin"
  pass "a remote run rewrites --intent-file to stdin and feeds the local file"
}

# A real ssh client forwards its stdin to whatever it runs, so a presence or
# run-state probe swallows a caller's pipe before the forwarded command sees it.
# Oracle: bin/fm-timeout-lib.sh's contract that a pipe on standard input reaches
# the bounded command, and the header's stdin-flag support. A router that lets
# the probes inherit stdin delivers an empty --instructions or --intent.
piped_stdin_reaches_the_forwarded_command() {
  local cfg="$TMP_ROOT/r30" fakebin sshbin repo err=""
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm_stdin "$cfg/stdinfake" "$cfg/nm.log")
  sshbin=$(install_fake_ssh "$cfg/ssh" drain)
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run </dev/null ) >/dev/null 2>&1 || fail "the setup run failed"
  err=$( printf 'fix X\n' | ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- axi respond --action fix --instructions - ) 2>&1 >/dev/null ) \
    || fail "a remote command with a piped stdin flag failed: $err"
  grep -q 'ARGS=axi respond --action fix --instructions - STDIN=fix X' "$cfg/nm.log" \
    || fail "a probe consumed the caller's piped instructions: $(cat "$cfg/nm.log")"
  add_current_repo "$cfg"
  add_remote_run "$cfg" repo main running
  err=$( printf 'intent Y\n' | ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- axi run --intent - ) 2>&1 >/dev/null ) \
    || fail "a remote run with a piped intent failed: $err"
  grep -q 'ARGS=axi run --intent - STDIN=intent Y' "$cfg/nm.log" \
    || fail "a probe consumed the caller's piped intent: $(cat "$cfg/nm.log")"
  pass "a caller's piped stdin reaches the forwarded command past the probes"
}

# A validation started on the overflow host must not inherit that host's own
# PC02 test-offload settings: FM_PC02_OFFLOAD_DISABLE and FM_PC02_HOSTNAME
# describe the host's test worker, so a validation's test step that saw them
# would run the same change's suites in a different mode than on PC01. Oracle:
# bin/fm-pc02-test-offload.sh's documented env overrides.
remote_run_strips_pc02_offload_environment() {
  local cfg="$TMP_ROOT/r31" fakebin sshbin repo
  setup_remote_world "$cfg"
  write_remote_config "$cfg" running
  fakebin=$(install_fake_nm_env "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && FM_PC02_OFFLOAD_DISABLE=1 FM_PC02_HOSTNAME=pc02-worker \
      PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 \
    || fail "the remote run failed"
  grep -qF 'ARGS=axi run PC02_ENV[FM_PC02_OFFLOAD_DISABLE=unset][FM_PC02_HOSTNAME=unset]' "$cfg/nm.log" \
    || fail "the forwarded command inherited the host's PC02 test-offload settings: $(cat "$cfg/nm.log")"
  pass "a remote run strips the overflow host's PC02 test-offload settings"
}

# Two file flags cannot share one stdin stream: refuse before preparation so a
# refusal never builds a worktree only to fail.
remote_two_file_flags_refused() {
  local cfg="$TMP_ROOT/r28" fakebin sshbin repo rc=0 err
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  : > "$repo/a.txt"
  : > "$repo/b.txt"
  err=$( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run --intent-file a.txt --instructions-file b.txt 2>&1 )
  rc=$?
  [ "$rc" = 3 ] || fail "two remote file flags exited $rc instead of 3"
  printf '%s\n' "$err" | grep -qi 'only one' \
    || fail "the two-file refusal did not explain the single stdin stream: $err"
  if remote_mirrors "$cfg" >/dev/null 2>&1; then
    fail "a refused two-file remote command still prepared a mirror"
  fi
  pass "two file flags routed to a remote host are refused before preparation"
}

# A stdin flag the caller already passed holds the single stream a rewritten
# file flag would need, so the rewrite must refuse instead of silently feeding
# its own file and dropping the caller's piped input. Both argument orders are
# covered because the collision is only visible once both are seen.
remote_file_flag_collides_with_caller_stdin() {
  local cfg="$TMP_ROOT/r29" fakebin sshbin repo order rc=0 err before after
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  : > "$repo/f.json"
  # A prepared run makes the record remote, so an unrefused collision would
  # reach the overflow daemon and silently replace the caller's stdin.
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "the setup run failed"
  before=$(wc -l < "$cfg/nm.log")
  for order in file-first stdin-first; do
    case "$order" in
      file-first) set -- axi respond --action fix --add-finding-file f.json --instructions - ;;
      stdin-first) set -- axi respond --action fix --instructions - --add-finding-file f.json ;;
    esac
    rc=0
    err=$( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
        "$HOST" exec -- "$@" 2>&1 ) || rc=$?
    [ "$rc" = 3 ] || fail "a $order stdin collision exited $rc instead of 3: $err"
    printf '%s\n' "$err" | grep -qi 'stdin' \
      || fail "the $order refusal did not name the contended stdin stream: $err"
    after=$(wc -l < "$cfg/nm.log")
    [ "$after" = "$before" ] \
      || fail "a $order stdin collision still reached the remote no-mistakes: $(cat "$cfg/nm.log")"
  done
  pass "a rewritten file flag refuses to share stdin with a stdin flag the caller passed"
}

# A live run in another mirrored project on the same branch name must not make
# this project's leftover worktree look attached: reattaching would validate
# stale code instead of the pushed commit.
remote_reattach_is_scoped_to_this_project() {
  local cfg="$TMP_ROOT/r14" fakebin sshbin repo wt head
  setup_remote_world "$cfg"
  # Primary full, so the fresh run below must re-select the overflow host, which
  # keeps a second slot free of the other project's live run.
  write_remote_config "$cfg" running
  sed -i 's/^overflow_max=1$/overflow_max=2/' "$cfg/validation-hosts"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "first remote run failed"
  wt=$(remote_worktree "$cfg")
  [ -d "$wt" ] || fail "remote worktree was not created"
  printf 'stale\n' > "$wt/.stale"
  add_current_repo "$cfg"
  add_remote_repo "$cfg" other "$cfg/mirror-root/other" "$cfg/other.git"
  add_remote_run "$cfg" other main running
  printf 'next\n' >> "$repo/file.txt"
  git -C "$repo" add file.txt
  git -C "$repo" -c user.email=t@t -c user.name=t commit -qm next
  head=$(git -C "$repo" rev-parse HEAD)
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- axi run ) >/dev/null 2>&1 || fail "second remote run failed"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$head" ] \
    || fail "another project's run made this worktree look attached; it was not reset to the pushed commit"
  [ ! -e "$wt/.stale" ] \
    || fail "another project's run made this worktree look attached; its stale files were kept"
  pass "a live run in another project on the same branch does not reattach this project"
}

# A presence probe that could not be read must not pass for an absent worktree:
# rebuilding then would discard a live run's pipeline corrections.
remote_worktree_probe_failure_is_refused() {
  local cfg="$TMP_ROOT/r17" fakebin sshbin repo wt marker before rc=0 err
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "first remote run failed"
  wt=$(remote_worktree "$cfg")
  marker="$wt/.inflight"
  : > "$marker"
  git -C "$wt" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'pipeline correction'
  before=$(git -C "$wt" rev-parse HEAD)
  add_current_repo "$cfg"
  add_remote_run "$cfg" repo main running
  sshbin=$(install_fake_ssh "$cfg/ssh-probefail" probefail)
  err=$( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- axi run 2>&1 >/dev/null ) || rc=$?
  [ "$rc" = 3 ] || fail "an unreadable presence probe exited $rc instead of 3: $err"
  printf '%s\n' "$err" | grep -q 'could not read the worktree state' \
    || fail "the refusal did not name the unreadable worktree state: $err"
  [ -f "$marker" ] || fail "an unreadable presence probe rebuilt the active worktree"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$before" ] \
    || fail "an unreadable presence probe reset the active worktree"
  pass "an unreadable worktree presence probe refuses instead of rebuilding"
}

# A mirror identity the daemon does not record must refuse rather than read as
# "no active run" and rebuild the checkout at the pushed commit.
remote_identity_mismatch_is_refused() {
  local cfg="$TMP_ROOT/r18" fakebin sshbin repo wt marker before rc=0 err
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "first remote run failed"
  wt=$(remote_worktree "$cfg")
  marker="$wt/.inflight"
  : > "$marker"
  git -C "$wt" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'pipeline correction'
  before=$(git -C "$wt" rev-parse HEAD)
  add_remote_repo "$cfg" repo "$cfg/mirror-root/elsewhere" "$cfg/origin.git"
  add_remote_run "$cfg" repo main running
  printf 'next\n' >> "$repo/file.txt"
  git -C "$repo" add file.txt
  git -C "$repo" -c user.email=t@t -c user.name=t commit -qm next
  err=$( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec -- axi run 2>&1 >/dev/null ) || rc=$?
  [ "$rc" = 3 ] || fail "an unregistered mirror identity exited $rc instead of 3: $err"
  printf '%s\n' "$err" | grep -q 'run state' \
    || fail "the refusal did not name the unreadable run state: $err"
  [ -f "$marker" ] || fail "an unregistered mirror identity rebuilt the active worktree"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$before" ] \
    || fail "an unregistered mirror identity reset the active worktree"
  pass "a mirror identity the daemon does not record refuses instead of rebuilding"
}

# Two projects whose repositories share a name must get separate mirrors: a
# shared mirror would keep the first origin and push the second project's run
# there.
project_mirrors_are_distinct() {
  local cfg="$TMP_ROOT/r15" fakebin sshbin count origins
  setup_remote_world "$cfg"
  mkdir -p "$cfg/remotes/org1" "$cfg/remotes/org2"
  git init -q --bare "$cfg/remotes/org1/api.git"
  git -C "$cfg/remotes/org1/api.git" symbolic-ref HEAD refs/heads/main
  git init -q --bare "$cfg/remotes/org2/api.git"
  git -C "$cfg/remotes/org2/api.git" symbolic-ref HEAD refs/heads/main
  make_project "$cfg/one/api" "$cfg/remotes/org1/api.git"
  make_project "$cfg/two/api" "$cfg/remotes/org2/api.git"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  ( cd "$cfg/one/api" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "first project's run failed"
  ( cd "$cfg/two/api" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "second project's run failed"
  count=$(remote_mirrors "$cfg" | wc -l | tr -d ' ')
  [ "$count" = 2 ] || fail "two projects sharing a repository name shared a mirror ($count mirror(s))"
  origins=$(remote_mirrors "$cfg" | while IFS= read -r d; do git -C "$d" remote get-url origin; done)
  printf '%s\n' "$origins" | grep -Fqx "$cfg/remotes/org1/api.git" \
    || fail "the first project's mirror does not carry its own origin: $origins"
  printf '%s\n' "$origins" | grep -Fqx "$cfg/remotes/org2/api.git" \
    || fail "the second project's mirror does not carry its own origin: $origins"
  pass "projects sharing a repository name keep separate mirrors with their own origins"
}

# Two branches whose names sanitize alike must keep separate worktrees: a shared
# checkout would let one run remove the other's worktree.
branch_worktrees_are_distinct() {
  local cfg="$TMP_ROOT/r16" fakebin sshbin repo branches
  setup_remote_world "$cfg"
  write_remote_config "$cfg"
  fakebin=$(install_fake_nm "$cfg")
  sshbin=$(install_fake_ssh "$cfg/ssh")
  repo="$cfg/repo"
  git -C "$repo" checkout -q -b fm/a/b
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "first branch's run failed"
  git -C "$repo" checkout -q -b fm/a_b main
  ( cd "$repo" && PATH="$fakebin:$sshbin:$PATH" FM_CONFIG_OVERRIDE="$cfg" \
      "$HOST" exec --host pc02 -- axi run ) >/dev/null 2>&1 || fail "second branch's run failed"
  branches=$(remote_worktrees "$cfg" | while IFS= read -r d; do git -C "$d" rev-parse --abbrev-ref HEAD; done)
  printf '%s\n' "$branches" | grep -qx 'fm/a/b' \
    || fail "the fm/a/b worktree was replaced by the colliding branch: $branches"
  printf '%s\n' "$branches" | grep -qx 'fm/a_b' \
    || fail "the fm/a_b worktree is missing: $branches"
  pass "branches whose names sanitize alike keep separate worktrees"
}

fm_test_run \
  handed_off_is_terminal \
  select_prefers_primary \
  select_overflows_when_primary_full \
  select_fails_when_all_full \
  unhealthy_host_is_not_selected \
  unreadable_db_fails_closed \
  status_fails_when_no_host_healthy \
  bad_config_is_usage_error \
  exec_forwards_with_host_nm_home \
  exec_queues_on_primary_when_all_full \
  exec_returns_forwarded_status \
  sticky_survives_slot_change_until_reset \
  finished_primary_run_reselects_overflow \
  local_reattach_keeps_recorded_primary \
  local_rerun_forwards_while_branch_active \
  config_refusals \
  unknown_host_is_usage_error \
  forced_run_records_host \
  remote_exec_prepares_and_reuses_worktree \
  detached_head_is_refused_remotely \
  unavailable_flag_blocks_overflow \
  switch_blocks_recorded_overflow_run \
  switch_refuses_recorded_overflow_retry \
  personal_use_reading_fails_closed \
  remote_failure_does_not_pin_host \
  remote_nonrun_without_worktree_is_refused \
  remote_preparation_recovers_after_mirror_reclone \
  remote_reattach_preserves_active_worktree \
  forced_nonrun_keeps_record \
  remote_reattach_is_scoped_to_this_project \
  remote_worktree_probe_failure_is_refused \
  remote_identity_mismatch_is_refused \
  project_mirrors_are_distinct \
  branch_worktrees_are_distinct \
  remote_retry_reuses_worktree \
  remote_retry_without_worktree_is_refused \
  unrecorded_rerun_routes_to_primary \
  recorded_rerun_rebuilds_overflow_worktree \
  rerun_refuses_while_branch_active \
  remote_file_flag_uses_stdin \
  remote_run_strips_pc02_offload_environment \
  piped_stdin_reaches_the_forwarded_command \
  remote_two_file_flags_refused \
  remote_file_flag_collides_with_caller_stdin \
  sync_refusals \
  sync_fast_forwards_from_origin
