#!/usr/bin/env bash
# Behavioral coverage for bin/fm-versions-collect.sh and bin/fm-versions-snapshot.sh:
# a fixture sweep produces the documented snapshot shape, the reader renders its
# summary and sections, and an absent or stale snapshot is stated as such.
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
  cat > "$fb/curl" <<'EOF'
#!/usr/bin/env bash
url=
for arg in "$@"; do case "$arg" in https://*) url=$arg ;; esac; done
case "$url" in
  *registry.npmjs.org*) printf '%s\n' '{"version":"9.9.9"}' ;;
  *api.github.com*) printf '%s\n' '{"tag_name":"v9.9.9"}' ;;
  *nodejs.org*) printf '%s\n' '[{"version":"v9.9.9"}]' ;;
  *) exit 22 ;;
esac
EOF
  cat > "$fb/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[{"number":1,"mergedAt":"2026-01-02T00:00:00Z","author":{"login":"worker1"},"url":"https://github.com/o/r/pull/1"}]'
EOF
  chmod +x "$fb/fake" "$fb/node" "$fb/python3" "$fb/npm" "$fb/curl" "$fb/gh"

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

run_collector() {  # <home> <fb>
  local home=$1 fb=$2
  PATH="$fb:$JQ_DIR:$BASE_PATH" \
  FM_VERSIONS_STATE_DIR="$home/state" \
  FM_VERSIONS_PROJECTS_DIR="$home/projects" \
  FM_VERSIONS_PROJECTS_REG="$home/data/projects.md" \
  FM_VERSIONS_WATCHED_TOOLS="$home/config/watched-tools.json" \
  FM_VERSIONS_CONFIG="$home/config/versions-snapshot.json" \
  FM_VERSIONS_GH="$fb/gh" \
  FM_VERSIONS_SKIP_REMOTE=1 \
  FM_VERSIONS_NOW="$NOW" \
  FM_VERSIONS_BUDGET_SECS=60 \
  FM_VERSIONS_MAX_PROJECTS=5 \
  "$COLLECT" run
}

test_fixture_snapshot_shape() {
  local home="$TMP_ROOT/shape/home" fb="$TMP_ROOT/shape/bin" snap tool row
  setup_world "$home" "$fb"
  run_collector "$home" "$fb" >/dev/null 2>&1 || { fail "collector run failed"; return 1; }
  snap="$home/state/versions-snapshot.json"
  [ -s "$snap" ] || { fail "collector wrote no snapshot"; return 1; }
  assert_equals 'fm-versions-snapshot.v1' "$(jq -r .schema "$snap")" 'schema'

  tool=$(jq -c '.tools[] | select(.name=="fake")' "$snap")
  assert_contains "$tool" '"installed":"1.0.0"' 'installed version'
  assert_contains "$tool" '"latest":"9.9.9"' 'latest version'
  assert_contains "$tool" '"behind":"major"' 'behind level'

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
  out=$(FM_VERSIONS_STATE_DIR="$home/state" FM_VERSIONS_NOW="$NOW" "$READER" --summary)
  assert_contains "$out" 'Versions:' 'summary prefix'
  assert_contains "$out" 'behind' 'summary behind'
  assert_contains "$out" 'unreadable' 'summary unreadable'
  out=$(FM_VERSIONS_STATE_DIR="$home/state" FM_VERSIONS_NOW="$NOW" "$READER" --section projects)
  assert_contains "$out" 'proj' 'projects section name'
  assert_contains "$out" 'v1.0.0' 'projects section release'
  out=$(FM_VERSIONS_STATE_DIR="$home/state" FM_VERSIONS_NOW="$NOW" "$READER" --section dependencies)
  assert_contains "$out" 'left-pad' 'dependency finding name'
  assert_contains "$out" 'major' 'dependency finding kind'
  pass "reader renders summary and named sections"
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
  out=$(FM_VERSIONS_STATE_DIR="$home/state" FM_VERSIONS_NOW="$NOW" "$COLLECT" start)
  assert_equals '' "$out" 'silent gate'
  pass "start is silent while the snapshot is within its interval"
}

fm_test_run test_fixture_snapshot_shape test_reader_summary_and_sections \
  test_absent_snapshot_is_stated test_stale_snapshot_is_labelled \
  test_daily_gate_skips_a_current_snapshot
