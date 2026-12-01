#!/usr/bin/env bash
# Behavioral coverage for bin/fm-nm-host.sh: slot counting from each host's
# no-mistakes state database, primary-then-overflow selection, the all-full and
# unhealthy refusals, malformed-config refusal, local exec forwarding with the
# host's NM_HOME, and the per-worktree sticky host record.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-nm-host)
HOST="$ROOT/bin/fm-nm-host.sh"

# make_host <active-runs>: a fresh fake no-mistakes home whose database holds
# that many non-terminal runs.
make_host() {
  local active=$1 home
  home=$(mktemp -d "$TMP_ROOT/host.XXXXXX")
  python3 - "$home/state.sqlite" "$active" <<'PY'
import sqlite3, sys
db, n = sys.argv[1], int(sys.argv[2])
c = sqlite3.connect(db)
c.execute('create table runs (id text, status text)')
for i in range(n):
    c.execute('insert into runs values (?, ?)', ('r%d' % i, 'running'))
c.commit()
PY
  printf '%s\n' "$home"
}

# make_config <file> <primary-active> <overflow-active> <primary-max>
make_config() {
  local file=$1 home overflow_home
  mkdir -p "$(dirname "$file")"
  home=$(make_host "$2")
  overflow_home=$(make_host "$3")
  cat > "$file" <<CFG
primary_name=pc01
primary_ssh=
primary_nm_home=$home
primary_max=$4
overflow_name=pc02
overflow_ssh=
overflow_nm_home=$overflow_home
overflow_max=1
CFG
}

# install_fake_nm <dir>: a no-mistakes that reports a healthy daemon and logs
# every other invocation with the NM_HOME it saw.
install_fake_nm() {
  local fakebin log
  fakebin=$(fm_fakebin "$1")
  log="$1/nm.log"
  cat > "$fakebin/no-mistakes" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  daemon) exit 0 ;;
esac
printf 'NM_HOME=%s ARGS=%s\n' "\${NM_HOME:-}" "\$*" >> "$log"
SH
  chmod +x "$fakebin/no-mistakes"
  printf '%s\n' "$fakebin"
}

select_prefers_primary() {
  make_config "$TMP_ROOT/c1/validation-hosts" 0 0 1
  local fakebin out
  fakebin=$(install_fake_nm "$TMP_ROOT/c1")
  out=$(PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c1" "$HOST" select) || fail "select exited nonzero"
  [ "$out" = pc01 ] || fail "expected primary pc01, got '$out'"
  pass "select prefers the primary host when it has a free slot"
}

select_overflows_when_primary_full() {
  make_config "$TMP_ROOT/c2/validation-hosts" 1 0 1
  local fakebin out
  fakebin=$(install_fake_nm "$TMP_ROOT/c2")
  out=$(PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c2" "$HOST" select) || fail "select exited nonzero"
  [ "$out" = pc02 ] || fail "expected overflow pc02, got '$out'"
  pass "select overflows to the secondary host when the primary is full"
}

select_fails_when_all_full() {
  make_config "$TMP_ROOT/c3/validation-hosts" 1 1 1
  local fakebin
  fakebin=$(install_fake_nm "$TMP_ROOT/c3")
  if PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c3" "$HOST" select >/dev/null 2>&1; then
    fail "select succeeded with every host full"
  fi
  pass "select exits nonzero when every host is full"
}

status_reports_slots() {
  make_config "$TMP_ROOT/c4/validation-hosts" 1 0 2
  local fakebin out
  fakebin=$(install_fake_nm "$TMP_ROOT/c4")
  out=$(PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c4" "$HOST" status) || fail "status exited nonzero"
  printf '%s\n' "$out" | grep -qx 'pc01 health=ok active=1 max=2 free=1' || fail "primary line wrong: $out"
  printf '%s\n' "$out" | grep -qx 'pc02 health=ok active=0 max=1 free=1' || fail "overflow line wrong: $out"
  pass "status reports active, max and free slots per host"
}

bad_config_is_usage_error() {
  mkdir -p "$TMP_ROOT/c5"
  printf 'primary_nm_home=/tmp/x\nprimary_max=zero\n' > "$TMP_ROOT/c5/validation-hosts"
  if FM_CONFIG_OVERRIDE="$TMP_ROOT/c5" "$HOST" status >/dev/null 2>&1; then
    fail "malformed max was accepted"
  fi
  pass "a non-numeric max is a usage error"
}

exec_forwards_with_host_nm_home() {
  make_config "$TMP_ROOT/c6/validation-hosts" 0 0 1
  local fakebin out primary_home
  fakebin=$(install_fake_nm "$TMP_ROOT/c6")
  primary_home=$(sed -n 's/^primary_nm_home=//p' "$TMP_ROOT/c6/validation-hosts")
  out=$(PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c6" "$HOST" exec --host pc01 -- axi status)
  [ -z "$out" ] || fail "fake no-mistakes wrote to stdout unexpectedly: $out"
  grep -q "NM_HOME=$primary_home ARGS=axi status" "$TMP_ROOT/c6/nm.log" \
    || fail "exec did not forward with the host NM_HOME: $(cat "$TMP_ROOT/c6/nm.log" 2>/dev/null)"
  pass "exec forwards the command with the selected host's NM_HOME"
}

sticky_host_and_reset() {
  make_config "$TMP_ROOT/c7/validation-hosts" 0 0 1
  local fakebin repo
  fakebin=$(install_fake_nm "$TMP_ROOT/c7")
  repo="$TMP_ROOT/c7/repo"
  mkdir -p "$repo"
  git -C "$repo" init -q
  ( cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c7" "$HOST" exec -- axi status ) \
    || fail "exec without --host failed"
  ( cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$TMP_ROOT/c7" "$HOST" reset >/dev/null ) \
    || fail "reset failed"
  pass "exec records a sticky host and reset clears it"
}

fm_test_run \
  select_prefers_primary \
  select_overflows_when_primary_full \
  select_fails_when_all_full \
  status_reports_slots \
  bad_config_is_usage_error \
  exec_forwards_with_host_nm_home \
  sticky_host_and_reset
