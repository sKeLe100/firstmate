#!/usr/bin/env bash
# Behavioral coverage for bin/fm-nm-host.sh: slot counting from each host's
# no-mistakes state database (including terminal statuses that must not hold a
# slot), primary-then-overflow selection, the all-full and unhealthy refusals,
# the all-full queue fallback, malformed-config refusal, unreadable-database
# fail-closed behavior, local exec forwarding, and the per-worktree sticky host
# record surviving a slot change until reset.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-nm-host)
HOST="$ROOT/bin/fm-nm-host.sh"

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

# install_fake_nm <dir> [down]: a no-mistakes that reports a daemon (healthy, or
# down when "down") and logs every other invocation with the NM_HOME it saw.
install_fake_nm() {
  local dir=$1 down=${2:-} fakebin log
  fakebin=$(fm_fakebin "$dir")
  log="$dir/nm.log"
  cat > "$fakebin/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = daemon ]; then
  [ "${down}" = down ] && exit 1
  exit 0
fi
printf 'NM_HOME=%s ARGS=%s\n' "\${NM_HOME:-}" "\$*" >> "$log"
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

sticky_survives_slot_change_until_reset() {
  local cfg="$TMP_ROOT/c10" fakebin repo primary_home overflow_home
  make_config "$cfg/validation-hosts" 1 -- --
  fakebin=$(install_fake_nm "$cfg")
  primary_home=$(sed -n 's/^primary_nm_home=//p' "$cfg/validation-hosts")
  overflow_home=$(sed -n 's/^overflow_nm_home=//p' "$cfg/validation-hosts")
  repo="$cfg/repo"
  mkdir -p "$repo"
  git -C "$repo" init -q

  ( cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec -- axi status ) \
    || fail "first exec failed"
  grep -q "NM_HOME=$primary_home ARGS=axi status" "$cfg/nm.log" || fail "first exec not on primary"

  # Fill the primary. The sticky record must still route there.
  python3 - "$primary_home/state.sqlite" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("insert into runs values ('extra','running')")
c.commit()
PY
  ( cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec -- axi status ) \
    || fail "second exec failed"
  [ "$(grep -c "NM_HOME=$primary_home ARGS=axi status" "$cfg/nm.log")" = 2 ] \
    || fail "sticky host was not kept after the primary filled"

  # After reset the next exec must re-select and now overflow.
  ( cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" reset ) >/dev/null \
    || fail "reset failed"
  ( cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$cfg" "$HOST" exec -- axi status ) \
    || fail "third exec failed"
  grep -q "NM_HOME=$overflow_home ARGS=axi status" "$cfg/nm.log" \
    || fail "reset did not re-select the overflow host"
  pass "the sticky host survives a slot change until reset"
}

fm_test_run \
  handed_off_is_terminal \
  select_prefers_primary \
  select_overflows_when_primary_full \
  select_fails_when_all_full \
  unhealthy_host_is_not_selected \
  unreadable_db_fails_closed \
  bad_config_is_usage_error \
  exec_forwards_with_host_nm_home \
  exec_queues_on_primary_when_all_full \
  sticky_survives_slot_change_until_reset
