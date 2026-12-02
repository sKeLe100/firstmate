#!/usr/bin/env bash
# Behavioral coverage for bin/fm-versions-collect.sh and bin/fm-versions-snapshot.sh:
# a fixture sweep produces the documented snapshot shape, the reader renders its
# summary and sections, an absent or stale snapshot is stated as such, and every
# failure mode (bad config, unreachable or unsafe PC02, a missing tool, the
# single-flight lock, an unknown section) is reported instead of silently zeroed.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-versions-snapshot)
COLLECT="$ROOT/bin/fm-versions-collect.sh"
READER="$ROOT/bin/fm-versions-snapshot.sh"
NOW=1795123200
JQ_DIR=$(dirname "$(command -v jq)")
GIT_AUTHOR="git -c user.name=Test -c user.email=test@example.com"

setup_world() {
  local home=$1 fb=$2 proj
  mkdir -p "$home/state" "$home/config" "$home/data" "$home/projects" "$fb"
  proj="$home/projects/proj"
  mkdir -p "$proj"
  cat > "$home/config/watched-tools.json" <<'EOF'
{"tools":[{"name":"fake","command":"fake","version_args":["--version"],"published":{"source":"npm","package":"fake-pkg"}}]}
EOF
  cat > "$home/data/projects.md" <<'EOF'
- proj [no-mistakes] - fixture project
EOF
  cat > "$home/projects/proj/package.json" <<'EOF'
{"name":"proj","dependencies":{"left-pad":"1.0.0"}}
EOF
  cat > "$home/projects/proj/package-lock.json" <<'EOF'
{"lockfileVersion":3}
EOF

  cat > "$fb/fake" <<'EOF'
#!/usr/bin/env bash
printf 'fake 1.0.0\n'
EOF
  cat > "$fb/node" <<'EOF'
#!/usr/bin/env bash
printf 'v9.0.0\n'
EOF
  cat > "$fb/python3" <<'EOF'
#!/usr/bin/env bash
printf 'Python 3.14.0\n'
EOF
  cat > "$fb/npm" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  --version) printf '11.0.0\n' ;;
  outdated) printf '%s\n' '{"left-pad":{"current":"1.0.0","wanted":"1.3.0","latest":"2.0.0"}}' ;;
  audit) printf '%s\n' '{"vulnerabilities":{"left-pad":{"severity":"high"}}}' ;;
esac
EOF
  cat > "$fb/forgejo" <<'EOF'
#!/usr/bin/env bash
printf 'forgejo version 9.0.1 built with go\n'
EOF
  cat > "$fb/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  ps) printf 'forgejo|codeberg.org/forgejo/forgejo:9.0.0|running\n' ;;
  --version) printf 'Docker version 27.0.0, build abc\n' ;;
esac
EOF
  cat > "$fb/curl" <<'EOF'
#!/usr/bin/env bash
url=
for arg in "$@"; do case "$arg" in https://*) url=$arg ;; esac; done
case "$url" in
  *registry.npmjs.org*) printf '%s\n' '{"version":"9.9.9"}' ;;
  *api.github.com*) printf '%s\n' '{"tag_name":"v9.9.9"}' ;;
  *codeberg.org*) printf '%s\n' '{"tag_name":"v9.9.9"}' ;;
  *nodejs.org*) printf '%s\n' '[{"version":"v9.9.9"}]' ;;
  *) exit 22 ;;
esac
EOF
  cat > "$fb/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[{"number":1,"mergedAt":"2026-01-02T00:00:00Z","author":{"login":"worker1"},"url":"https://github.com/o/r/pull/1"}]'
EOF
  cat > "$fb/ssh" <<'EOF'
#!/usr/bin/env bash
exit 255
EOF
  chmod +x "$fb/fake" "$fb/node" "$fb/python3" "$fb/npm" "$fb/forgejo" \
    "$fb/docker" "$fb/curl" "$fb/gh" "$fb/ssh"

  git -C "$proj" init -q
  git -C "$proj" remote add origin https://github.com/o/r.git
  printf 'a\n' > "$proj/a.txt"
  git -C "$proj" add a.txt
  GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z" \
    $GIT_AUTHOR -C "$proj" commit -q -m first
  git -C "$proj" tag v1.0.0
  printf 'b\n' > "$proj/b.txt"
  git -C "$proj" add b.txt
  GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z" \
    $GIT_AUTHOR -C "$proj" commit -q -m second
}

# run_fixture <home> <fb> <command...>: the collector/reader with every
# FM_VERSIONS_* seam pinned to the fixture, so no run can reach the real home,
# PATH, network, or a real ssh host. FIXTURE_* variables override one seam.
run_fixture() {
  local home=$1 fb=$2
  shift 2
  local -a vars=(
    "PATH=$fb:$JQ_DIR:$BASE_PATH"
    "FM_VERSIONS_HOME=$home"
    "FM_VERSIONS_STATE_DIR=$home/state"
    "FM_VERSIONS_CONFIG=${FIXTURE_CONFIG-$home/config/versions-snapshot.json}"
    "FM_VERSIONS_WATCHED_TOOLS=$home/config/watched-tools.json"
    "FM_VERSIONS_PROJECTS_DIR=${FIXTURE_PROJECTS_DIR-$home/projects}"
    "FM_VERSIONS_PROJECTS_REG=$home/data/projects.md"
    "FM_VERSIONS_PC02_PROJECTS_ROOT=$home/pc02"
    "FM_VERSIONS_GH=$fb/gh"
    "FM_VERSIONS_SSH=$fb/ssh"
    "FM_VERSIONS_SKIP_REMOTE=${FIXTURE_SKIP_REMOTE-1}"
    "FM_VERSIONS_INTERVAL=${FIXTURE_INTERVAL-}"
    "FM_VERSIONS_NOW=${FIXTURE_NOW-$NOW}"
    "FM_VERSIONS_PROBE_SECS=5"
    "FM_VERSIONS_DEP_SECS=10"
    "FM_VERSIONS_BUDGET_SECS=${FIXTURE_BUDGET-60}"
    "FM_VERSIONS_MAX_PROJECTS=${FIXTURE_MAX_PROJECTS-5}"
  )
  [ "${FIXTURE_PC02_HOST+set}" = set ] && vars+=("FM_VERSIONS_PC02_HOST=$FIXTURE_PC02_HOST")
  env -u FM_VERSIONS_PC02_HOST "${vars[@]}" "$@"
}

snapshot() { printf '%s\n' "${1:-$TMP_ROOT/shape/home}/state/versions-snapshot.json"; }

test_fixture_snapshot_shape() {
  local home="$TMP_ROOT/shape/home" fb="$TMP_ROOT/shape/bin" snap tool row
  setup_world "$home" "$fb"
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "collector run failed"; return 1; }
  snap=$(snapshot "$home")
  [ -s "$snap" ] || { fail "collector wrote no snapshot"; return 1; }
  assert_equals 'fm-versions-snapshot.v1' "$(jq -r .schema "$snap")" 'schema'

  tool=$(jq -c '.tools[] | select(.name=="fake")' "$snap")
  assert_contains "$tool" '"installed":"1.0.0"' 'installed version'
  assert_contains "$tool" '"latest":"9.9.9"' 'latest version'
  assert_contains "$tool" '"behind":"major"' 'behind level'

  row=$(jq -c '.runtimes[] | select(.machine=="PC01" and .name=="node")' "$snap")
  assert_contains "$row" '"installed":"9.0.0"' 'runtime installed version'
  assert_contains "$row" '"latest":"9.9.9"' 'runtime latest version'
  assert_contains "$row" '"behind":"minor"' 'runtime behind level'

  assert_equals '1' "$(jq '[.services[] | select(.name=="forgejo" and .machine=="PC01" and .installed=="9.0.1")] | length' "$snap")" \
    'built-in service row keeps its version'
  assert_equals '1' "$(jq '[.services[] | select(.name=="docker:forgejo" and .installed=="codeberg.org/forgejo/forgejo:9.0.0")] | length' "$snap")" \
    'container row is keyed docker:<name>'
  assert_equals '9.9.9' "$(jq -r '.services[] | select(.name=="forgejo" and .machine=="PC01") | .latest' "$snap")" \
    'built-in service row keeps its latest version'

  row=$(jq -c '.projects[] | select(.name=="proj")' "$snap")
  assert_contains "$row" '"current_release":"v1.0.0"' 'current release'
  assert_contains "$row" '"merged_unreleased":1' 'unreleased count'
  assert_contains "$row" '"last_merged_pr_author":"worker1"' 'last PR worker'
  assert_contains "$row" '"last_worked":"2026-01-02T00:00:00Z"' 'last worked'

  row=$(jq -c '.dependencies[] | select(.project=="proj")' "$snap")
  assert_contains "$row" '"outdated":1' 'outdated count'
  assert_contains "$row" '"major":1' 'major count'
  assert_contains "$row" '"security":1' 'security count'

  assert_equals '1' "$(jq '[.dependency_findings[] | select(.kind=="major")] | length' "$snap")" 'major finding'
  assert_equals '1' "$(jq '[.dependency_findings[] | select(.kind=="security" and .severity=="high")] | length' "$snap")" 'security finding'
  pass "fixture sweep writes the documented shape"
}

test_reader_summary_and_sections() {
  local home="$TMP_ROOT/shape/home" out
  out=$(run_fixture "$home" "$TMP_ROOT/shape/bin" "$READER" --summary)
  assert_contains "$out" 'Versions:' 'summary prefix'
  assert_contains "$out" 'behind' 'summary behind'
  assert_contains "$out" 'unreadable' 'summary unreadable'
  out=$(run_fixture "$home" "$TMP_ROOT/shape/bin" "$READER" --section projects)
  assert_contains "$out" 'proj' 'projects section name'
  assert_contains "$out" 'v1.0.0' 'projects section release'
  out=$(run_fixture "$home" "$TMP_ROOT/shape/bin" "$READER" --section dependencies)
  assert_contains "$out" 'left-pad' 'dependency finding name'
  assert_contains "$out" 'major' 'dependency finding kind'
  pass "reader renders summary and named sections"
}

test_unknown_section_is_a_usage_error() {
  local home="$TMP_ROOT/shape/home" out status
  out=$(run_fixture "$home" "$TMP_ROOT/shape/bin" "$READER" --section nope 2>&1)
  status=$?
  assert_equals '2' "$status" 'unknown section exit'
  assert_contains "$out" 'unknown section' 'unknown section message'
  pass "an unknown --section is a usage error, not an empty table"
}

test_absent_snapshot_is_stated() {
  local out status
  out=$(FM_VERSIONS_STATE_DIR="$TMP_ROOT/empty" "$READER" --summary)
  assert_contains "$out" 'no snapshot yet' 'absent summary'
  FM_VERSIONS_STATE_DIR="$TMP_ROOT/empty" "$READER" >/dev/null 2>&1
  status=$?
  assert_equals '1' "$status" 'absent exit'
  pass "an absent snapshot is stated, not rendered as zero"
}

test_stale_snapshot_is_labelled() {
  local home="$TMP_ROOT/stale/home" out
  mkdir -p "$home/state"
  cat > "$home/state/versions-snapshot.json" <<EOF
{"schema":"fm-versions-snapshot.v1","generated":"2026-11-01T00:00:00Z","generated_epoch":$((NOW - 200000)),"tools":[],"runtimes":[],"services":[],"projects":[],"dependencies":[],"dependency_findings":[],"unavailable":[]}
EOF
  out=$(FM_VERSIONS_STATE_DIR="$home/state" FM_VERSIONS_NOW="$NOW" "$READER" --summary)
  assert_contains "$out" 'stale' 'stale label'
  pass "a stale snapshot is labelled stale"
}

test_daily_gate_skips_a_current_snapshot() {
  local home="$TMP_ROOT/shape/home" out
  out=$(run_fixture "$home" "$TMP_ROOT/shape/bin" "$COLLECT" start)
  assert_equals '' "$out" 'silent gate'
  pass "start is silent while the snapshot is within its interval"
}

test_malformed_config_falls_back() {
  local home="$TMP_ROOT/badconfig/home" fb="$TMP_ROOT/badconfig/bin" snap
  setup_world "$home" "$fb"
  printf 'not json\n' > "$home/config/versions-snapshot.json"
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "collector run failed on a malformed config"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(jq '[.unavailable[] | select(.source=="config" and (.reason|contains("not a valid JSON object")))] | length' "$snap")" \
    'malformed config reason'
  assert_equals '1' "$(jq '[.runtimes[] | select(.machine=="PC01" and .name=="node" and .installed=="9.0.0")] | length' "$snap")" \
    'built-in probes still run'
  pass "a malformed config falls back to the built-ins with a reason"
}

test_missing_tool_is_a_reason_not_a_version() {
  local home="$TMP_ROOT/missing/home" fb="$TMP_ROOT/missing/bin" snap row
  setup_world "$home" "$fb"
  cat > "$home/config/versions-snapshot.json" <<'EOF'
{"runtimes":[{"name":"ghost","command":"fm-no-such-tool-xyz"}]}
EOF
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "collector run failed"; return 1; }
  snap=$(snapshot "$home")
  row=$(jq -c '.runtimes[] | select(.name=="ghost")' "$snap")
  assert_contains "$row" '"installed":""' 'missing tool installs nothing'
  assert_contains "$row" '"reason":"not installed (not on PATH)"' 'missing tool reason'
  assert_contains "$row" '"behind":"unknown"' 'missing tool is not behind'
  pass "a missing tool is reported with its reason"
}

test_pc02_rows_carry_versions_and_dependency_audits() {
  local home="$TMP_ROOT/pc02/home" fb="$TMP_ROOT/pc02/bin" snap row
  setup_world "$home" "$fb"
  cat > "$fb/ssh" <<'EOF'
#!/usr/bin/env bash
printf 'R\tnode\t9.0.0\t-\n'
printf 'R\tpython3\t-\tnot installed\n'
printf 'S\ttailscale\t2.0.0\tRunning\n'
printf 'S\tforgejo\t-\tactive\n'
printf 'S\tdocker:forgejo\t17.0.0\trunning\n'
printf 'P\tshipped\tv2.0.0\t3\t2026-01-03T00:00:00Z\tworker2\n'
printf 'D\tshipped\tnode\t1\t2\t1\t1\t-\n'
printf 'F\tshipped\tnode\tleft-pad\t1.0.0\t2.0.0\tmajor\t-\n'
printf 'F\tshipped\tnode\tleft-pad\t-\t-\tsecurity\thigh\n'
EOF
  chmod +x "$fb/ssh"
  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed with a PC02 batch"; return 1; }
  snap=$(snapshot "$home")
  row=$(jq -c '.runtimes[] | select(.machine=="PC02" and .name=="node")' "$snap")
  assert_contains "$row" '"installed":"9.0.0"' 'PC02 runtime installed'
  assert_contains "$row" '"latest":"9.9.9"' 'PC02 runtime latest'
  assert_contains "$row" '"behind":"minor"' 'PC02 runtime behind'
  row=$(jq -c '.runtimes[] | select(.machine=="PC02" and .name=="python3")' "$snap")
  assert_contains "$row" '"reason":"not installed"' 'PC02 missing runtime reason'
  row=$(jq -c '.services[] | select(.machine=="PC02" and .name=="tailscale")' "$snap")
  assert_contains "$row" '"latest":"9.9.9"' 'PC02 service latest'
  assert_contains "$row" '"state":"Running"' 'PC02 tailscale state'
  row=$(jq -c '.services[] | select(.machine=="PC02" and .name=="forgejo")' "$snap")
  assert_contains "$row" '"latest":"9.9.9"' 'PC02 forgejo latest'
  assert_contains "$row" '"reason":"installed version not reported"' 'PC02 forgejo installed reason'
  assert_equals '1' "$(jq '[.services[] | select(.machine=="PC02" and .name=="docker:forgejo" and .installed=="17.0.0")] | length' "$snap")" \
    'PC02 container row'
  assert_equals '1' "$(jq '[.projects[] | select(.machine=="PC02" and .name=="shipped" and .current_release=="v2.0.0")] | length' "$snap")" \
    'PC02 project row'
  row=$(jq -c '.dependencies[] | select(.machine=="PC02" and .project=="shipped")' "$snap")
  assert_contains "$row" '"outdated":1' 'PC02 outdated count'
  assert_contains "$row" '"total":2' 'PC02 total count'
  assert_contains "$row" '"major":1' 'PC02 major count'
  assert_contains "$row" '"security":1' 'PC02 security count'
  assert_equals '2' "$(jq '[.dependency_findings[] | select(.machine=="PC02" and .project=="shipped")] | length' "$snap")" \
    'PC02 named findings'
  pass "the PC02 batch feeds runtimes, services, projects, and dependency audits"
}

test_pc02_failures_are_named() {
  local home="$TMP_ROOT/pc02fail/home" fb="$TMP_ROOT/pc02fail/bin" snap
  setup_world "$home" "$fb"
  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on an unreachable PC02"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC02" and (.reason|contains("PC02 read failed")))] | length' "$snap")" \
    'unreachable PC02 reason'
  assert_equals '0' "$(jq '[.runtimes[] | select(.machine=="PC02")] | length' "$snap")" 'no PC02 rows when the read fails'

  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST='-oProxyCommand=rm' run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on an unsafe PC02 host"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC02" and (.reason|contains("unsafe PC02 host name")))] | length' "$snap")" \
    'unsafe PC02 host reason'
  pass "an unreachable or unsafe PC02 is named, never guessed"
}

test_pc02_host_precedence_and_skip() {
  local home="$TMP_ROOT/pc02host/home" fb="$TMP_ROOT/pc02host/bin" snap
  setup_world "$home" "$fb"
  cat > "$home/config/versions-snapshot.json" <<'EOF'
{"pc02_host":"bad host"}
EOF
  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST='' run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed when PC02 was skipped"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '0' "$(jq '[.unavailable[] | select(.machine=="PC02")] | length' "$snap")" \
    'an explicitly empty FM_VERSIONS_PC02_HOST skips PC02'

  cat > "$fb/ssh" <<'EOF'
#!/usr/bin/env bash
printf 'R\tnode\t9.0.0\t-\n'
EOF
  chmod +x "$fb/ssh"
  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed with a PC02 host override"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(jq '[.runtimes[] | select(.machine=="PC02" and .name=="node")] | length' "$snap")" \
    'FM_VERSIONS_PC02_HOST outranks pc02_host'
  assert_equals '0' "$(jq '[.unavailable[] | select(.machine=="PC02")] | length' "$snap")" \
    'the config host is not read once the override is set'
  pass "the PC02 host seam outranks config and an empty value skips"
}

test_pc02_host_is_never_guessed() {
  local home="$TMP_ROOT/pc02guess/home" fb="$TMP_ROOT/pc02guess/bin" snap
  setup_world "$home" "$fb"
  printf -- '- bob host: pc02 [secondmate] - remote machine\n' > "$home/data/secondmates.md"
  FIXTURE_SKIP_REMOTE=0 run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC02" and (.reason|contains("no PC02 host configured")))] | length' "$snap")" \
    'an unconfigured PC02 is reported, not guessed'
  assert_equals '0' "$(jq '[.runtimes[] | select(.machine=="PC02")] | length' "$snap")" 'no guessed PC02 rows'
  pass "PC02 is never guessed from the secondmate records"
}

test_config_projects_dir_and_interval_gate() {
  local home="$TMP_ROOT/seams/home" fb="$TMP_ROOT/seams/bin" snap out pid i
  setup_world "$home" "$fb"
  mkdir -p "$home/alt"
  mv "$home/projects/proj" "$home/alt/proj"
  cat > "$home/config/versions-snapshot.json" <<EOF
{"projects_dir":"$home/alt","interval_seconds":3600}
EOF
  snap=$(snapshot "$home")
  jq -n --argjson epoch "$((NOW - 7200))" \
    '{schema:"fm-versions-snapshot.v1",generated:"2026-11-01T00:00:00Z",generated_epoch:$epoch,tools:[],runtimes:[],services:[],projects:[],dependencies:[],dependency_findings:[],unavailable:[]}' \
    > "$snap"

  FIXTURE_PROJECTS_DIR=''
  FIXTURE_INTERVAL=86400
  out=$(run_fixture "$home" "$fb" "$COLLECT" start)
  assert_equals '' "$out" 'FM_VERSIONS_INTERVAL outranks config interval_seconds'

  FIXTURE_INTERVAL=''
  out=$(run_fixture "$home" "$fb" "$COLLECT" start)
  case "$out" in ''|*[!0-9]*) fail "config interval_seconds did not allow a collection: $out"; pid= ;; *) pid=$out ;; esac
  i=0
  while [ "$(jq -r '.generated_epoch // 0' "$snap" 2>/dev/null)" != "$NOW" ] && [ "$i" -lt 100 ]; do
    sleep 0.1; i=$((i + 1))
  done
  assert_equals "$NOW" "$(jq -r '.generated_epoch // 0' "$snap")" 'config interval_seconds gated the collection'
  [ "$i" -lt 100 ] || [ -z "$pid" ] || kill "$pid" 2>/dev/null || true

  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "collector run failed"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(jq '[.projects[] | select(.machine=="PC01" and .name=="proj" and .current_release=="v1.0.0")] | length' "$snap")" \
    'config projects_dir is read'
  assert_equals '1' "$(jq '[.dependencies[] | select(.project=="proj" and .outdated==1)] | length' "$snap")" \
    'config projects_dir feeds the dependency audit'
  pass "config projects_dir and interval_seconds are honored with the env seam first"
}

test_start_is_single_flight_and_reclaims_a_dead_owner() {
  local home="$TMP_ROOT/lock/home" fb="$TMP_ROOT/lock/bin" lock out pid dead i
  setup_world "$home" "$fb"
  lock="$home/state/.versions-snapshot.lock.d"
  mkdir -p "$lock"
  printf '%s\n' "$$" > "$lock/pid"
  out=$(run_fixture "$home" "$fb" "$COLLECT" start)
  assert_equals '0' "$?" 'a live owner keeps start successful'
  assert_equals '' "$out" 'a live owner keeps start silent'
  assert_equals "$$" "$(cat "$lock/pid")" 'a live owner keeps the lock'
  assert_absent "$home/state/versions-snapshot.json" 'no collection while a live owner holds the lock'

  rm -rf "$lock"
  mkdir -p "$lock"
  ( exit 0 ) &
  dead=$!
  wait "$dead" 2>/dev/null || true
  printf '%s\n' "$dead" > "$lock/pid"
  out=$(run_fixture "$home" "$fb" "$COLLECT" start --force)
  case "$out" in ''|*[!0-9]*) fail "a dead owner was not reclaimed: $out"; pid= ;; *) pid=$out ;; esac
  assert_not_equals "$dead" "$out" 'the dead owner is replaced'
  i=0
  while [ -d "$lock" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  assert_present "$home/state/versions-snapshot.json" 'the reclaimed start collected a snapshot'
  [ ! -d "$lock" ] || [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
  pass "start is single-flight and reclaims a dead owner"
}

test_disarm_removes_the_snapshot_record() {
  local home="$TMP_ROOT/disarm/home" fb="$TMP_ROOT/disarm/bin" out
  setup_world "$home" "$fb"
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "collector run failed"; return 1; }
  printf '#!/usr/bin/env bash\n' > "$home/state/versions.check.sh"
  printf 'trust\n' > "$home/state/versions.check-trust"
  out=$(run_fixture "$home" "$fb" "$COLLECT" disarm)
  assert_contains "$out" 'disarmed' 'disarm report'
  assert_absent "$home/state/versions.check.sh" 'shim removed'
  assert_absent "$home/state/versions.check-trust" 'trust binding removed'
  assert_absent "$home/state/versions-snapshot.json" 'snapshot record removed'
  out=$(run_fixture "$home" "$fb" "$READER" --summary)
  assert_contains "$out" 'no snapshot yet' 'reader sees the removed snapshot'
  pass "disarm removes the shim, its trust binding, and the snapshot record"
}

fm_test_run test_fixture_snapshot_shape test_reader_summary_and_sections \
  test_unknown_section_is_a_usage_error test_absent_snapshot_is_stated \
  test_stale_snapshot_is_labelled test_daily_gate_skips_a_current_snapshot \
  test_malformed_config_falls_back test_missing_tool_is_a_reason_not_a_version \
  test_pc02_rows_carry_versions_and_dependency_audits test_pc02_failures_are_named \
  test_pc02_host_precedence_and_skip test_pc02_host_is_never_guessed \
  test_config_projects_dir_and_interval_gate \
  test_start_is_single_flight_and_reclaims_a_dead_owner \
  test_disarm_removes_the_snapshot_record
