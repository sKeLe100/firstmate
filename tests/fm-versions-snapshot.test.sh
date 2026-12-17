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
  mkdir -p "$home/state" "$home/config" "$home/data" "$home/projects" "$home/pc02" "$fb"
  proj="$home/projects/proj"
  mkdir -p "$proj"
  cat > "$home/config/watched-tools.json" <<'EOF'
{"tools":[{"name":"fake","command":"fake","version_args":["--version"],"published":{"source":"npm","package":"fake-pkg"}}]}
EOF
  cat > "$home/data/projects.md" <<'EOF'
- proj [no-mistakes] - fixture project
- pyproj [no-mistakes] - fixture python project
EOF
  cat > "$home/projects/proj/package.json" <<'EOF'
{"name":"proj","dependencies":{"left-pad":"1.0.0"}}
EOF
  cat > "$home/projects/proj/package-lock.json" <<'EOF'
{"lockfileVersion":3}
EOF
  mkdir -p "$home/projects/pyproj/.venv/bin"
  printf '[project]\nname = "pyproj"\n' > "$home/projects/pyproj/pyproject.toml"
  cat > "$home/projects/pyproj/.venv/bin/pip" <<'PYEOF'
#!/usr/bin/env bash
case "$*" in
  *--outdated*) printf '%s\n' '[{"name":"requests","version":"2.19.0","latest_version":"2.32.0"}]' ;;
  *) printf '%s\n' '[{"name":"requests","version":"2.19.0"}]' ;;
esac
PYEOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "$home/projects/pyproj/.venv/bin/python"
  chmod +x "$home/projects/pyproj/.venv/bin/pip" "$home/projects/pyproj/.venv/bin/python"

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
  cat > "$fb/forgejo-runner" <<'EOF'
#!/usr/bin/env bash
printf 'forgejo-runner version 12.0.0\n'
EOF
  cat > "$fb/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  ps)
    case "$*" in
      *State*) printf 'forgejo|codeberg.org/forgejo/forgejo:9.0.0|running\n' ;;
      *) printf 'forgejo|codeberg.org/forgejo/forgejo:9.0.0\n' ;;
    esac
    ;;
  --version) printf 'Docker version 27.0.0, build abc\n' ;;
esac
EOF
  cat > "$fb/nvidia-smi" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 'NVIDIA-SMI has failed because it could not communicate with the NVIDIA driver.'
EOF
  cat > "$fb/wsl.exe" <<'EOF'
#!/usr/bin/env bash
printf 'W\000S\000L\000 \000v\000e\000r\000s\000i\000o\000n\000:\000 \0002\000.\0003\000.\0002\0006\000.\0000\000\n\000'
EOF
  cat > "$fb/pip-audit" <<'EOF'
#!/usr/bin/env bash
case "${PIPAPI_PYTHON_LOCATION:-}" in
  */.venv/bin/python|*/.venv/bin/python3)
    printf '%s\n' '{"dependencies":[{"name":"requests","version":"2.19.0","vulns":[{"id":"CVE-1"}]}]}'
    exit 1 ;;
  *)
    printf '%s\n' '{"dependencies":[]}' ;;
esac
EOF
  cat > "$fb/curl" <<'EOF'
#!/usr/bin/env bash
url=
for arg in "$@"; do case "$arg" in https://*) url=$arg ;; esac; done
case "$url" in
  *registry.npmjs.org*) printf '%s\n' '{"version":"9.9.9"}' ;;
  *repos/microsoft/WSL*) printf '%s\n' '{"tag_name":"v2.3.26"}' ;;
  *api.github.com*) printf '%s\n' '{"tag_name":"v9.9.9-rc.1"}' ;;
  *codeberg.org*) printf '%s\n' '{"tag_name":"v9.9.9"}' ;;
  *code.forgejo.org*) printf '%s\n' '{"tag_name":"v12.13.3"}' ;;
  *nodejs.org*) printf '%s\n' '[{"version":"v27.0.0-alpha.0.2.0"},{"version":"v9.9.9","lts":false},{"version":"v9.8.0","lts":"Jod"}]' ;;
  *) exit 22 ;;
esac
EOF
  cat > "$fb/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[{"number":1,"merged_at":"2026-01-02T00:00:00Z","user":{"login":"worker1"},"html_url":"https://github.com/o/r/pull/1"}]'
EOF
  cat > "$fb/ssh" <<'EOF'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) shift ;;
  esac
done
[ "$#" -eq 0 ] || shift
exec "$@"
EOF
  chmod +x "$fb/fake" "$fb/node" "$fb/python3" "$fb/npm" "$fb/forgejo" "$fb/forgejo-runner" \
    "$fb/docker" "$fb/nvidia-smi" "$fb/wsl.exe" "$fb/pip-audit" "$fb/curl" \
    "$fb/gh" "$fb/ssh"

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
    "FM_VERSIONS_STATE_DIR=${FIXTURE_STATE_DIR-$home/state}"
    "FM_VERSIONS_CONFIG=${FIXTURE_CONFIG-$home/config/versions-snapshot.json}"
    "FM_VERSIONS_WATCHED_TOOLS=$home/config/watched-tools.json"
    "FM_VERSIONS_PROJECTS_DIR=${FIXTURE_PROJECTS_DIR-$home/projects}"
    "FM_VERSIONS_PROJECTS_REG=$home/data/projects.md"
    "FM_VERSIONS_PC02_PROJECTS_ROOT=${FIXTURE_PC02_ROOT-$home/pc02}"
    "FM_VERSIONS_GH=${FIXTURE_GH-$fb/gh}"
    "FM_VERSIONS_SSH=$fb/ssh"
    "FM_VERSIONS_SKIP_REMOTE=${FIXTURE_SKIP_REMOTE-1}"
    "FM_VERSIONS_INTERVAL=${FIXTURE_INTERVAL-}"
    "FM_VERSIONS_NOW=${FIXTURE_NOW-$NOW}"
    "FM_VERSIONS_PROBE_SECS=5"
    "FM_VERSIONS_DEP_SECS=10"
    "FM_VERSIONS_BUDGET_SECS=${FIXTURE_BUDGET-60}"
    "FM_VERSIONS_MAX_PROJECTS=${FIXTURE_MAX_PROJECTS-5}"
    "FM_VERSIONS_QUEUE=${FIXTURE_QUEUE-0}"
    "FM_TOOLKIT_EMULATOR=${FIXTURE_EMULATOR-}"
    "FM_TOOLKIT_STABLE_CHROME=${FIXTURE_STABLE_CHROME-/nonexistent/chrome}"
    "FM_TOOLKIT_BROWSER_SECS=10"
    "FM_TOOLKIT_EMULATOR_SECS=5"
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
  assert_contains "$row" '"latest":"9.9.9"' 'runtime latest is the first stable release, not the prerelease'
  assert_not_contains "$row" '27.0.0' 'a prerelease at the top of the Node index is not latest'
  assert_contains "$row" '"behind":"minor"' 'runtime behind level'

  row=$(jq -c '.runtimes[] | select(.machine=="PC01" and .name=="python3")' "$snap")
  assert_contains "$row" '"latest":""' 'a runtime without a verified source has no latest'
  assert_contains "$row" '"reason":"no update source configured"' 'runtime without a source names why'
  assert_equals '9.9.9' "$(jq -r '.runtimes[] | select(.machine=="PC01" and .name=="docker") | .latest' "$snap")" \
    'a tagged release is compared as a plain version'
  assert_equals 'current' "$(jq -r '.runtimes[] | select(.machine=="PC01" and .name=="wsl") | .behind' "$snap")" \
    'a version that differs only by a trailing zero component is current'
  row=$(jq -c '.runtimes[] | select(.machine=="PC01" and .name=="nvidia-driver")' "$snap")
  assert_contains "$row" '"installed":""' 'a silent probe installs nothing'
  assert_contains "$row" 'did not report a version' 'a silent probe is not called missing'

  assert_equals '1' "$(jq '[.services[] | select(.name=="forgejo" and .machine=="PC01" and .installed=="9.0.1")] | length' "$snap")" \
    'built-in service row keeps its version'
  assert_equals '1' "$(jq '[.services[] | select(.name=="docker:forgejo" and .installed=="codeberg.org/forgejo/forgejo:9.0.0")] | length' "$snap")" \
    'container row is keyed docker:<name>'
  row=$(jq -c '.services[] | select(.name=="docker:forgejo" and .machine=="PC01")' "$snap")
  assert_contains "$row" 'registry digest not compared' \
    'a container row states that its image tag is not compared with a digest'
  assert_equals '9.9.9' "$(jq -r '.services[] | select(.name=="forgejo" and .machine=="PC01") | .latest' "$snap")" \
    'built-in service row keeps its latest version'
  row=$(jq -c '.services[] | select(.name=="forgejo-runner" and .machine=="PC01")' "$snap")
  assert_contains "$row" '"latest":"12.13.3"' 'forgejo-runner resolves its release from code.forgejo.org'
  assert_contains "$row" '"source":"forgejo:forgejo/runner"' 'forgejo-runner names the Forgejo release source'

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

  row=$(jq -c '.dependencies[] | select(.project=="pyproj")' "$snap")
  assert_contains "$row" '"security":1' 'PC01 python security count survives pip-audit exit 1'
  assert_equals '1' "$(jq '[.dependency_findings[] | select(.project=="pyproj" and .kind=="security" and .severity=="vulnerable")] | length' "$snap")" 'PC01 python vulnerability finding'
  pass "fixture sweep writes the documented shape"
}

test_reader_summary_and_sections() {
  local home="$TMP_ROOT/shape/home" out
  out=$(run_fixture "$home" "$TMP_ROOT/shape/bin" "$READER" --summary)
  assert_contains "$out" 'Versions:' 'summary prefix'
  assert_contains "$out" 'behind' 'summary behind'
  assert_contains "$out" 'unreadable' 'summary unreadable'
  assert_contains "$out" 'security unmeasured' 'summary says tool security is unmeasured'
  assert_not_contains "$out" '0 security)' 'summary never claims a measured zero tool security'
  out=$(run_fixture "$home" "$TMP_ROOT/shape/bin" "$READER" --section projects)
  assert_contains "$out" 'proj' 'projects section name'
  assert_contains "$out" 'v1.0.0' 'projects section release'
  assert_contains "$out" 'worker1' 'projects worker is the author behind last worked'
  assert_contains "$out" 'REASON' 'projects table has a reason column'
  assert_contains "$out" 'project is not cloned locally' 'projects table renders the per-row reason cell'
  out=$(run_fixture "$home" "$TMP_ROOT/shape/bin" "$READER" --section dependencies)
  assert_contains "$out" 'left-pad' 'dependency finding name'
  assert_contains "$out" 'major' 'dependency finding kind'
  local bad_epoch_dir="$TMP_ROOT/shape/bad-epoch"
  mkdir -p "$bad_epoch_dir"
  jq '.generated_epoch = "not-a-number"' "$(snapshot "$home")" > "$bad_epoch_dir/versions-snapshot.json"
  out=$(FM_VERSIONS_STATE_DIR="$bad_epoch_dir" FM_VERSIONS_NOW="$NOW" "$READER" --summary)
  assert_contains "$out" 'never collected' 'a non-numeric generated_epoch is handled safely without arithmetic error'
  pass "reader renders summary and named sections"
}

test_empty_sections_render_no_fabricated_rows() {
  local home="$TMP_ROOT/emptytables/home" section out lines
  mkdir -p "$home/state"
  cat > "$home/state/versions-snapshot.json" <<EOF
{"schema":"fm-versions-snapshot.v1","generated":"2026-11-19T00:00:00Z","generated_epoch":$((NOW - 60)),"tools":[],"runtimes":[],"services":[],"projects":[],"dependencies":[],"dependency_findings":[],"unavailable":[]}
EOF
  for section in tools runtimes services projects dependencies unavailable; do
    out=$(FM_VERSIONS_STATE_DIR="$home/state" FM_VERSIONS_NOW="$NOW" \
      FM_VERSIONS_CONFIG="$home/absent.json" "$READER" --section "$section")
    lines=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
    assert_equals '2' "$lines" "empty $section section renders only its title and header"
  done
  pass "an empty section renders no fabricated dash row"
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
  assert_contains "$out" 'fm-versions-collect.sh arm' 'absent summary names the arm setup'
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
  out=$(FM_VERSIONS_STATE_DIR="$home/state" FM_VERSIONS_NOW="$NOW" \
    FM_VERSIONS_CONFIG="$home/absent.json" "$READER" --summary)
  assert_contains "$out" 'stale' 'stale label'
  pass "a stale snapshot is labelled stale"
}

test_reader_freshness_follows_the_interval_seams() {
  local home="$TMP_ROOT/figint/home" cfg="$TMP_ROOT/figint/config.json" out
  mkdir -p "$home/state"
  cat > "$home/state/versions-snapshot.json" <<EOF
{"schema":"fm-versions-snapshot.v1","generated":"2026-11-19T00:00:00Z","generated_epoch":$((NOW - 7200)),"tools":[],"runtimes":[],"services":[],"projects":[],"dependencies":[],"dependency_findings":[],"unavailable":[]}
EOF
  out=$(FM_VERSIONS_STATE_DIR="$home/state" FM_VERSIONS_NOW="$NOW" \
    FM_VERSIONS_CONFIG="$home/absent.json" "$READER" --summary)
  assert_contains "$out" 'fresh' 'the default interval keeps two hours fresh'
  out=$(FM_VERSIONS_STATE_DIR="$home/state" FM_VERSIONS_NOW="$NOW" \
    FM_VERSIONS_CONFIG="$home/absent.json" FM_VERSIONS_INTERVAL=3600 "$READER" --summary)
  assert_contains "$out" 'stale' 'FM_VERSIONS_INTERVAL drives the freshness label'
  printf '{"interval_seconds":3600}\n' > "$cfg"
  out=$(FM_VERSIONS_STATE_DIR="$home/state" FM_VERSIONS_NOW="$NOW" \
    FM_VERSIONS_CONFIG="$cfg" "$READER" --summary)
  assert_contains "$out" 'stale' 'FM_VERSIONS_CONFIG drives the freshness label'
  pass "the reader labels freshness with the collector's interval seams"
}

test_daily_gate_skips_a_current_snapshot() {
  local home="$TMP_ROOT/shape/home" out
  out=$(run_fixture "$home" "$TMP_ROOT/shape/bin" "$COLLECT" start --quiet)
  assert_equals '' "$out" 'start without --emit-alerts does not emit pending alerts'
  assert_present "$home/state/versions-alerts.pending" 'start without --emit-alerts leaves pending alerts intact'
  out=$(run_fixture "$home" "$TMP_ROOT/shape/bin" "$COLLECT" start --quiet --emit-alerts)
  assert_contains "$out" 'versions: ' 'start --emit-alerts reports the first snapshot alert'
  out=$(run_fixture "$home" "$TMP_ROOT/shape/bin" "$COLLECT" start)
  assert_equals '' "$out" 'silent gate'
  pass "start is silent while the snapshot is within its interval"
}

# fake_axi <fb> <ok|broken|timeout>: a chrome-devtools-axi stand-in that logs
# every call with its session, so a test can prove the check stops what it opened.
fake_axi() {
  local fb=$1 mode=$2
  cat > "$fb/chrome-devtools-axi" <<EOF
#!/usr/bin/env bash
printf '%s %s\n' "\${CHROME_DEVTOOLS_AXI_SESSION:-none}" "\$*" >> "$fb/axi.log"
case "\$1" in
  --version) printf '0.1.46\n' ;;
  stop) printf 'status: stopped\n' ;;
  open)
    if [ "$mode" = ok ]; then printf 'page:\n  url: "about:blank"\n'
    elif [ "$mode" = timeout ]; then exit 124
    else printf 'error: Bridge is running but the attached CDP target appears to have gone away\ncode: BRIDGE_NOT_READY\n'; exit 1; fi ;;
esac
EOF
  chmod +x "$fb/chrome-devtools-axi"
}

# fake_emulator <path> <ok|nolib|noaccel|noavd|envavd>
fake_emulator() {
  local path=$1 mode=$2
  mkdir -p "$(dirname "$path")"
  cat > "$path" <<EOF
#!/usr/bin/env bash
case "\$1" in
  -version)
    [ "$mode" != nolib ] || { printf 'qemu-system-x86_64: error while loading shared libraries: libpulse.so.0\n'; exit 127; }
    printf 'Android emulator version 37.1.11.0 (build_id 1)\r\n' ;;
  -accel-check)
    [ "$mode" != noaccel ] || { printf 'accel:\n1\nKVM is not available.\naccel\n'; exit 1; }
    printf 'accel:\n0\nWHPX is installed and usable.\naccel\n' ;;
  -list-avds)
    if [ "$mode" = noavd ]; then exit 0
    elif [ "$mode" = envavd ]; then
      if [ -n "\${ANDROID_AVD_HOME:-}" ] && [ -n "\${ANDROID_SDK_ROOT:-}" ]; then
        printf 'env_avd_ok\r\n'
      fi
    else printf 'pixel_fixture\r\n'; fi ;;
esac
EOF
  chmod +x "$path"
}

test_toolkit_checks_report_launchability() {
  local home="$TMP_ROOT/toolkit/home" fb="$TMP_ROOT/toolkit/bin" sdk="$TMP_ROOT/toolkit/sdk" snap row session
  setup_world "$home" "$fb"
  fake_axi "$fb" ok
  fake_emulator "$sdk/emulator/emulator" ok
  FIXTURE_EMULATOR="$sdk/emulator/emulator" run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed with toolkit checks"; return 1; }
  snap=$(snapshot "$home")
  row=$(jq -c '.services[] | select(.machine=="PC01" and .name=="browser-tool")' "$snap")
  assert_contains "$row" '"kind":"toolkit"' 'the browser check is a toolkit row'
  assert_contains "$row" '"state":"launches"' 'a browser that opens a page launches'
  assert_contains "$row" '"installed":"0.1.46"' 'the browser row names the bridge version'
  session=$(awk '$2 == "open" { print $1; exit }' "$fb/axi.log")
  assert_contains "$session" 'fm-toolkit-health-' 'the check opens a private session'
  assert_equals '1' "$(awk -v s="$session" '$1 == s && $2 == "stop"' "$fb/axi.log" | wc -l | tr -d ' ')" \
    'the check stops the session it opened'
  row=$(jq -c --arg n "android-emulator:$sdk" '.services[] | select(.machine=="PC01" and .name==$n)' "$snap")
  assert_contains "$row" '"state":"launchable"' 'an emulator with an accelerator and an AVD is launchable'
  assert_contains "$row" '"installed":"37.1.11.0"' 'the emulator row names its version'
  assert_contains "$row" 'AVDs: pixel_fixture; emulator is not on PATH' 'an off-PATH emulator is named and its AVDs listed'

  fake_axi "$fb" broken
  fake_emulator "$sdk/emulator/emulator" nolib
  FIXTURE_EMULATOR="$sdk/emulator/emulator" FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 \
    FIXTURE_PC02_ROOT="$TMP_ROOT/toolkit/none" run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed with broken toolkit checks"; return 1; }
  snap=$(snapshot "$home")
  row=$(jq -c '.services[] | select(.machine=="PC01" and .name=="browser-tool")' "$snap")
  assert_contains "$row" '"state":"broken"' 'a browser that cannot open a page is broken'
  assert_contains "$row" 'no stable Chrome at /nonexistent/chrome and CHROME_DEVTOOLS_AXI_EXECUTABLE_PATH is unset' \
    'a broken browser names the missing stable Chrome first'
  assert_contains "$row" 'error: Bridge is running but the attached CDP target' 'a broken browser keeps the bridge error'
  row=$(jq -c --arg n "android-emulator:$sdk" '.services[] | select(.machine=="PC01" and .name==$n)' "$snap")
  assert_contains "$row" '"state":"broken"' 'an emulator that cannot start is broken'
  assert_contains "$row" 'libpulse.so.0' 'a broken emulator names the loader error'
  assert_equals 'broken' "$(jq -r '.services[] | select(.machine=="PC02" and .name=="browser-tool") | .state' "$snap")" \
    'PC02 runs the same browser check in its batch'
  assert_equals 'broken' "$(jq -r --arg n "android-emulator:$sdk" '.services[] | select(.machine=="PC02" and .name==$n) | .state' "$snap")" \
    'PC02 runs the same emulator check in its batch'

  fake_emulator "$sdk/emulator/emulator" noavd
  FIXTURE_EMULATOR="$sdk/emulator/emulator" run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed with no AVD"; return 1; }
  assert_contains "$(jq -r --arg n "android-emulator:$sdk" '.services[] | select(.machine=="PC01" and .name==$n) | .reason' "$(snapshot "$home")")" \
    'no AVD listed' 'an emulator with no AVD is named broken'

  fake_emulator "$sdk/emulator/emulator" noaccel
  fake_axi "$fb" timeout
  FIXTURE_EMULATOR="$sdk/emulator/emulator" run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed with noaccel and browser timeout"; return 1; }
  snap=$(snapshot "$home")
  assert_contains "$(jq -r --arg n "android-emulator:$sdk" '.services[] | select(.machine=="PC01" and .name==$n) | .reason' "$snap")" \
    'no usable hardware accelerator' 'a failed -accel-check is named broken'
  assert_contains "$(jq -r '.services[] | select(.machine=="PC01" and .name=="browser-tool") | .reason' "$snap")" \
    'open did not finish within' 'a timed-out browser check names the timeout'

  # FM_TOOLKIT_ANDROID_ROOTS (including a space) + sibling environment.json / avd.
  local env_root="$TMP_ROOT/toolkit/Android Root"
  mkdir -p "$env_root/Sdk/emulator" "$env_root/avd"
  printf '{"ANDROID_SDK_ROOT":"%s/Sdk","ANDROID_AVD_HOME":"%s/avd"}\n' "$env_root" "$env_root" > "$env_root/environment.json"
  fake_emulator "$env_root/Sdk/emulator/emulator.exe" envavd
  local env_out
  env_out=$(FM_TOOLKIT_ANDROID_ROOTS="$env_root" bash -c ". '$ROOT/bin/fm-toolkit-health-lib.sh'; fm_toolkit_emulator_check")
  assert_contains "$env_out" 'launchable' 'emulator under FM_TOOLKIT_ANDROID_ROOTS receives ANDROID_AVD_HOME/ANDROID_SDK_ROOT from environment.json'
  assert_contains "$env_out" 'AVDs: env_avd_ok' 'sibling environment.json AVD is listed'

  rm -f "$fb/chrome-devtools-axi"
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "collector run failed with no toolkit"; return 1; }
  assert_equals '0' "$(jq '[.services[] | select(.kind=="toolkit")] | length' "$(snapshot "$home")")" \
    'a host without the toolkit gets no toolkit row'
  pass "toolkit checks report whether the browser and emulator can launch, on PC01 and PC02"
}

test_alerts_wake_once_on_new_behind_and_broken_rows() {
  local home="$TMP_ROOT/alerts/home" fb="$TMP_ROOT/alerts/bin" out
  setup_world "$home" "$fb"
  fake_axi "$fb" ok
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "first collection failed"; return 1; }
  out=$(cat "$home/state/versions-alerts.pending")
  assert_contains "$out" 'newly behind: PC01 fake 1.0.0 -> 9.9.9 (major)' 'a first snapshot alerts on what is behind'
  assert_not_contains "$out" 'newly broken' 'a working toolkit is not an alert'
  out=$(FIXTURE_INTERVAL=86400 run_fixture "$home" "$fb" "$COLLECT" start --quiet)
  assert_equals '' "$out" 'plain start --quiet does not consume pending alerts'
  assert_present "$home/state/versions-alerts.pending" 'pending alerts survive manual start'
  out=$(FIXTURE_INTERVAL=86400 run_fixture "$home" "$fb" "$COLLECT" start --quiet --emit-alerts)
  assert_contains "$out" 'versions: 4 newly behind' 'start --emit-alerts prints the pending alert even when quiet'
  assert_contains "$out" 'full report: bin/fm-versions-snapshot.sh' 'the alert points at the full report'
  assert_equals '1' "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" 'the alert is one wake line'
  assert_absent "$home/state/versions-alerts.pending" 'a printed alert is cleared'
  out=$(FIXTURE_INTERVAL=86400 run_fixture "$home" "$fb" "$COLLECT" start --quiet --emit-alerts)
  assert_equals '' "$out" 'an alert is printed only once'

  # Multi-line pending alerts are joined with " | ".
  printf 'versions: line one\nversions: line two\n' > "$home/state/versions-alerts.pending"
  out=$(FIXTURE_INTERVAL=86400 run_fixture "$home" "$fb" "$COLLECT" start --quiet --emit-alerts)
  assert_equals 'versions: line one | versions: line two' "$out" 'multiple pending alert lines join with pipe'

  # A corrupt previous snapshot falls back to /dev/null instead of dropping alerts.
  printf 'not valid json\n' > "$home/state/versions-snapshot.json"
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "collection after corrupt snapshot failed"; return 1; }
  out=$(cat "$home/state/versions-alerts.pending")
  assert_contains "$out" 'newly behind: PC01 fake 1.0.0 -> 9.9.9 (major)' 'corrupt previous snapshot still emits alerts'
  FIXTURE_INTERVAL=86400 run_fixture "$home" "$fb" "$COLLECT" start --quiet --emit-alerts >/dev/null

  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "unchanged collection failed"; return 1; }
  assert_absent "$home/state/versions-alerts.pending" 'an unchanged snapshot records no alert'

  fake_axi "$fb" broken
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "broken collection failed"; return 1; }
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "repeat broken collection failed"; return 1; }
  out=$(FIXTURE_INTERVAL=86400 run_fixture "$home" "$fb" "$COLLECT" start --quiet --emit-alerts)
  assert_contains "$out" 'versions: 1 newly broken: PC01 browser-tool broken: no stable Chrome' \
    'a toolkit that breaks wakes firstmate'
  assert_not_contains "$out" 'newly behind' 'an already-reported behind row is not repeated'
  assert_not_contains "$out" ' | ' 'a row that stays broken is reported once, not per collection'

  printf '{"queue_updates": true}\n' > "$home/config/versions-snapshot.json"
  cat > "$fb/fake-tasks" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  list) printf 'count: 0 of 0 total\ntasks[0]{id,state,kind,repo,title}:\n' ;;
  add) printf '%s\n' "$2" >> "${0%/*}/tasks.log" ;;
esac
EOF
  cat > "$fb/fake-hold" <<'EOF'
#!/usr/bin/env bash
printf 'hold %s\n' "$2" >> "${0%/*}/tasks.log"
EOF
  chmod +x "$fb/fake-tasks" "$fb/fake-hold"
  FIXTURE_QUEUE='' FM_VERSIONS_QUEUE_TASKS="$fb/fake-tasks" FM_VERSIONS_QUEUE_HOLD="$fb/fake-hold" \
    run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "queueing collection failed"; return 1; }
  out=$(cat "$home/state/versions-alerts.pending")
  assert_contains "$out" 'versions: update queue: 2 queued, 5 held for the captain' \
    'queue_updates files the plan and reports it in the alert'
  assert_contains "$(cat "$fb/tasks.log")" 'vs-proj-node.f' 'the repo-scoped security dependency item was filed'
  rm -f "$home/state/versions-alerts.pending"

  # A silent non-zero exit from the queue binary still reports 1 failed.
  cat > "$fb/failing-queue" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "$fb/failing-queue"
  FIXTURE_QUEUE='' FM_VERSIONS_QUEUE_BIN="$fb/failing-queue" \
    run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "failing queue collection failed"; return 1; }
  out=$(cat "$home/state/versions-alerts.pending")
  assert_contains "$out" '1 failed (run bin/fm-versions-queue.sh plan)' \
    'a silent non-zero queue exit is surfaced as a failure in the alert'
  pass "new behind and broken rows wake firstmate once, with the update queue result"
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

test_forgejo_api_row_uses_the_shared_latest_resolver() {
  local home="$TMP_ROOT/forgejo/home" fb="$TMP_ROOT/forgejo/bin" snap row
  setup_world "$home" "$fb"
  printf '[server]\nROOT_URL = http://forgejo.local/base?x=1\n' > "$home/forgejo.ini"
  cat > "$fb/curl" <<'EOF'
#!/usr/bin/env bash
url=
for arg in "$@"; do case "$arg" in http://*|https://*) url=$arg ;; esac; done
case "$url" in
  */api/v1/version) printf '%s\n' '{"version":"9.0.2+0-gabc"}' ;;
  *codeberg.org*) printf '%s\n' '{"tag_name":"v9.9.9"}' ;;
  *) exit 22 ;;
esac
EOF
  chmod +x "$fb/curl"
  FM_RESOURCE_FORGEJO_INI="$home/forgejo.ini" run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on a Forgejo API read"; return 1; }
  snap=$(snapshot "$home")
  row=$(jq -c '.services[] | select(.machine=="PC01" and .name=="forgejo")' "$snap")
  assert_contains "$row" '"installed":"9.0.2"' 'Forgejo reports its running version'
  assert_contains "$row" '"latest":"9.9.9"' 'Forgejo latest from Codeberg'
  assert_contains "$row" '"source":"codeberg:forgejo/forgejo"' 'Forgejo latest source'
  assert_contains "$row" '"url":"http://forgejo.local/base?x=1"' 'the shared app.ini reader keeps the whole ROOT_URL value'
  pass "a Forgejo API row resolves its latest through the shared resolver"
}

test_polyglot_project_audits_both_ecosystems() {
  local home="$TMP_ROOT/polyglot/home" fb="$TMP_ROOT/polyglot/bin" snap poly row
  setup_world "$home" "$fb"
  poly="$home/projects/poly"
  mkdir -p "$poly/.venv/bin"
  cat > "$poly/package.json" <<'EOF'
{"name":"poly","dependencies":{"left-pad":"1.0.0"}}
EOF
  printf '{"lockfileVersion":3}\n' > "$poly/package-lock.json"
  printf '[project]\nname = "poly"\n' > "$poly/pyproject.toml"
  cp "$home/projects/pyproj/.venv/bin/pip" "$poly/.venv/bin/pip"
  cp "$home/projects/pyproj/.venv/bin/python" "$poly/.venv/bin/python"
  chmod +x "$poly/.venv/bin/pip" "$poly/.venv/bin/python"
  printf -- '- poly [no-mistakes] - polyglot project\n' >> "$home/data/projects.md"
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on a polyglot project"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(jq '[.dependencies[] | select(.project=="poly" and .ecosystem=="node")] | length' "$snap")" \
    'a polyglot project gets a node dependency row'
  assert_equals '1' "$(jq '[.dependencies[] | select(.project=="poly" and .ecosystem=="python")] | length' "$snap")" \
    'a polyglot project gets a python dependency row'
  row=$(jq -c '.dependencies[] | select(.project=="poly" and .ecosystem=="node")' "$snap")
  assert_contains "$row" '"outdated":1' 'the node audit still reports its outdated count'
  row=$(jq -c '.dependencies[] | select(.project=="poly" and .ecosystem=="python")' "$snap")
  assert_contains "$row" '"security":1' 'the python audit still reports its security finding'
  pass "a polyglot project is audited for both Node and Python"
}

test_pc02_batch_runs_against_the_remote_root() {
  local home="$TMP_ROOT/pc02/home" fb="$TMP_ROOT/pc02/bin" root="$TMP_ROOT/pc02/remote" snap row proj
  setup_world "$home" "$fb"
  cat > "$fb/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'active\n'
EOF
  chmod +x "$fb/systemctl"
  mkdir -p "$root/shipped" "$root/pybound" "$root/pyvenv/.venv/bin" "$root/poly/.venv/bin"
  cat > "$root/shipped/package.json" <<'EOF'
{"name":"shipped","dependencies":{"left-pad":"1.0.0"}}
EOF
  cat > "$root/shipped/package-lock.json" <<'EOF'
{"lockfileVersion":3}
EOF
  printf '[project]\nname = "pybound"\n' > "$root/pybound/pyproject.toml"
  printf '[project]\nname = "pyvenv"\n' > "$root/pyvenv/pyproject.toml"
  cat > "$root/pyvenv/.venv/bin/pip" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *--outdated*) printf '%s\n' '[{"name":"requests","version":"2.19.0","latest_version":"2.32.0"}]' ;;
  *) printf '%s\n' '[{"name":"requests","version":"2.19.0"}]' ;;
esac
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "$root/pyvenv/.venv/bin/python"
  chmod +x "$root/pyvenv/.venv/bin/pip" "$root/pyvenv/.venv/bin/python"
  cat > "$root/poly/package.json" <<'EOF'
{"name":"poly","dependencies":{"left-pad":"1.0.0"}}
EOF
  printf '{"lockfileVersion":3}\n' > "$root/poly/package-lock.json"
  printf '[project]\nname = "poly"\n' > "$root/poly/pyproject.toml"
  cp "$root/pyvenv/.venv/bin/pip" "$root/poly/.venv/bin/pip"
  cp "$root/pyvenv/.venv/bin/python" "$root/poly/.venv/bin/python"
  chmod +x "$root/poly/.venv/bin/pip" "$root/poly/.venv/bin/python"
  for proj in shipped pybound pyvenv poly; do
    git -C "$root/$proj" init -q
  done
  printf 'a\n' > "$root/shipped/a.txt"
  git -C "$root/shipped" add a.txt
  GIT_AUTHOR_DATE="2026-12-01T19:00:00-05:00" GIT_COMMITTER_DATE="2026-12-01T19:00:00-05:00" \
    $GIT_AUTHOR -C "$root/shipped" commit -q -m first
  git -C "$root/shipped" tag v1.0.0

  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 FIXTURE_PC02_ROOT="$root" \
    run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed with a PC02 batch"; return 1; }
  snap=$(snapshot "$home")

  row=$(jq -c '.runtimes[] | select(.machine=="PC02" and .name=="node")' "$snap")
  assert_contains "$row" '"installed":"9.0.0"' 'PC02 runtime installed'
  assert_contains "$row" '"latest":"9.9.9"' 'PC02 runtime latest'
  assert_contains "$row" '"behind":"minor"' 'PC02 runtime behind'
  assert_equals '2.3.26.0' "$(jq -r '.runtimes[] | select(.machine=="PC02" and .name=="wsl") | .installed' "$snap")" \
    'the batch decodes NUL-interleaved wsl output'
  assert_equals 'current' "$(jq -r '.runtimes[] | select(.machine=="PC02" and .name=="wsl") | .behind' "$snap")" \
    'the batch sees a trailing-zero version as current'
  assert_equals 'did not report a version' "$(jq -r '.runtimes[] | select(.machine=="PC02" and .name=="nvidia-driver") | .reason' "$snap")" \
    'a silent remote probe is not called missing'
  assert_equals '1' "$(jq '[.services[] | select(.machine=="PC02" and .name=="docker:forgejo" and .installed=="codeberg.org/forgejo/forgejo:9.0.0")] | length' "$snap")" \
    'the batch reports remote containers'
  assert_equals '9.0.1' "$(jq -r '.services[] | select(.machine=="PC02" and .name=="forgejo") | .installed' "$snap")" \
    'the batch reads the remote Forgejo version'
  assert_equals '12.0.0' "$(jq -r '.services[] | select(.machine=="PC02" and .name=="forgejo-runner") | .installed' "$snap")" \
    'the batch reads the remote Forgejo runner version'
  assert_equals '1' "$(jq '[.projects[] | select(.machine=="PC02" and .name=="shipped")] | length' "$snap")" \
    'the batch reports remote projects'
  assert_equals '2026-12-02T00:00:00Z' \
    "$(jq -r '.projects[] | select(.machine=="PC02" and .name=="shipped") | .last_worked' "$snap")" \
    'a remote commit recorded with an offset is stored in UTC'
  assert_equals 'merged PR not read on PC02' \
    "$(jq -r '.projects[] | select(.machine=="PC02" and .name=="shipped") | .reason' "$snap")" \
    'a tagged PC02 project says why its merged-PR columns are empty'
  assert_equals 'no release tag; merged PR not read on PC02' \
    "$(jq -r '.projects[] | select(.machine=="PC02" and .name=="pybound") | .reason' "$snap")" \
    'an untagged PC02 project keeps both reasons'

  row=$(jq -c '.dependencies[] | select(.machine=="PC02" and .project=="shipped")' "$snap")
  assert_contains "$row" '"outdated":1' 'PC02 outdated count'
  assert_contains "$row" '"total":1' 'PC02 total count'
  assert_contains "$row" '"major":1' 'PC02 major count'
  assert_contains "$row" '"security":1' 'PC02 security count'

  row=$(jq -c '.dependencies[] | select(.machine=="PC02" and .project=="pyvenv")' "$snap")
  assert_contains "$row" '"outdated":1' 'PC02 python outdated count'
  assert_contains "$row" '"major":0' 'PC02 python major count'
  assert_contains "$row" '"security":1' 'pip-audit runs against the remote venv'

  row=$(jq -c '.dependencies[] | select(.machine=="PC02" and .project=="pybound")' "$snap")
  assert_contains "$row" '"reason":"Python virtualenv not found; pip outdated/audit not run"' \
    'an unaudited PC02 python project names its reason'

  assert_equals '1' "$(jq '[.dependencies[] | select(.machine=="PC02" and .project=="poly" and .ecosystem=="node")] | length' "$snap")" \
    'a PC02 polyglot project keeps its node audit'
  assert_equals '1' "$(jq '[.dependencies[] | select(.machine=="PC02" and .project=="poly" and .ecosystem=="python")] | length' "$snap")" \
    'a PC02 polyglot project keeps its python audit'

  assert_equals '6' "$(jq '[.dependency_findings[] | select(.machine=="PC02")] | length' "$snap")" \
    'PC02 named findings'
  assert_equals '1' "$(jq '[.dependency_findings[] | select(.machine=="PC02" and .project=="pyvenv" and .kind=="security")] | length' "$snap")" \
    'PC02 python security finding'
  pass "the PC02 batch executes the remote probes and dependency audits"
}

test_pc02_stdin_hungry_probe_keeps_the_batch() {
  local home="$TMP_ROOT/stdineat/home" fb="$TMP_ROOT/stdineat/bin" root="$TMP_ROOT/stdineat/remote"
  local eater="$TMP_ROOT/stdineat/eater" snap
  setup_world "$home" "$fb"
  mkdir -p "$root/shipped" "$eater"
  # A Windows interop probe that reads stdin, like the real wsl.exe. The PC02
  # batch arrives on stdin (`bash -s`), so a probe that consumes it swallows
  # every row after it: services, projects, and dependency audits disappear.
  cat > "$eater/wsl.exe" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null 2>&1
printf 'W\000S\000L\000 \000v\000e\000r\000s\000i\000o\000n\000:\000 \0002\000.\0003\000.\0002\0006\000.\0000\000\n\000'
EOF
  cat > "$eater/lsb_release" <<'EOF'
#!/usr/bin/env bash
printf 'Ubuntu 24.04.1 LTS\n'
EOF
  cat > "$eater/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'active\n'
EOF
  chmod +x "$eater/wsl.exe" "$eater/lsb_release" "$eater/systemctl"
  cat > "$fb/ssh" <<EOF
#!/usr/bin/env bash
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) shift ;;
  esac
done
[ "\$#" -gt 0 ] || exit 255
shift
PATH="$eater:\$PATH" exec "\$@"
EOF
  chmod +x "$fb/ssh"
  cat > "$root/shipped/package.json" <<'EOF'
{"name":"shipped","dependencies":{"left-pad":"1.0.0"}}
EOF
  printf '{"lockfileVersion":3}\n' > "$root/shipped/package-lock.json"
  git -C "$root/shipped" init -q
  printf 'a\n' > "$root/shipped/a.txt"
  git -C "$root/shipped" add a.txt
  GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z" \
    $GIT_AUTHOR -C "$root/shipped" commit -q -m first
  git -C "$root/shipped" tag v2.0.0

  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 FIXTURE_PC02_ROOT="$root" \
    run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed with a stdin-hungry remote probe"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '2.3.26.0' "$(jq -r '.runtimes[] | select(.machine=="PC02" and .name=="wsl") | .installed' "$snap")" \
    'the NUL-interleaved remote probe still reports its version'
  assert_equals '24.04.1' "$(jq -r '.runtimes[] | select(.machine=="PC02" and .name=="ubuntu") | .installed' "$snap")" \
    'a remote probe after the Windows probe still reports its version'
  assert_equals '1' "$(jq '[.services[] | select(.machine=="PC02" and .name=="forgejo")] | length' "$snap")" \
    'remote service rows survive a probe that reads stdin'
  assert_equals '1' "$(jq '[.projects[] | select(.machine=="PC02" and .name=="shipped")] | length' "$snap")" \
    'remote project rows survive a probe that reads stdin'
  assert_equals '1' "$(jq '[.dependencies[] | select(.machine=="PC02" and .project=="shipped" and .outdated==1)] | length' "$snap")" \
    'remote dependency audits survive a probe that reads stdin'
  pass "a remote probe that reads stdin cannot swallow the rest of the batch"
}

test_pc01_stdin_hungry_probe_keeps_runtime_rows() {
  local home="$TMP_ROOT/pc01stdin/home" fb="$TMP_ROOT/pc01stdin/bin" snap
  setup_world "$home" "$fb"
  # A Windows interop probe that reads stdin, like the real wsl.exe. On PC01 the
  # built-in runtime loop is fed from stdin, so a probe that consumes it swallows
  # every row after wsl: ubuntu, windows, and nvidia-driver all vanish silently.
  cat > "$fb/wsl.exe" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null 2>&1
printf 'W\000S\000L\000 \000v\000e\000r\000s\000i\000o\000n\000:\000 \0002\000.\0003\000.\0002\0006\000.\0000\000\n\000'
EOF
  cat > "$fb/lsb_release" <<'EOF'
#!/usr/bin/env bash
printf 'Ubuntu 24.04.1 LTS\n'
EOF
  cat > "$fb/cmd.exe" <<'EOF'
#!/usr/bin/env bash
printf 'Microsoft Windows [Version 10.0.26100.1]\n'
EOF
  chmod +x "$fb/wsl.exe" "$fb/lsb_release" "$fb/cmd.exe"
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed with a stdin-hungry local probe"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '2.3.26.0' "$(jq -r '.runtimes[] | select(.machine=="PC01" and .name=="wsl") | .installed' "$snap")" \
    'the stdin-hungry PC01 Windows probe still reports its version'
  assert_equals '24.04.1' "$(jq -r '.runtimes[] | select(.machine=="PC01" and .name=="ubuntu") | .installed' "$snap")" \
    'a local runtime after the Windows probe still reports its version'
  assert_equals '10.0.26100.1' "$(jq -r '.runtimes[] | select(.machine=="PC01" and .name=="windows") | .installed' "$snap")" \
    'the local Windows runtime row survives a probe that reads stdin'
  assert_equals '1' "$(jq '[.runtimes[] | select(.machine=="PC01" and .name=="nvidia-driver")] | length' "$snap")" \
    'the last local runtime row survives a probe that reads stdin'
  pass "a local probe that reads stdin cannot swallow the remaining runtime rows"
}

test_pc02_failures_are_named() {
  local home="$TMP_ROOT/pc02fail/home" fb="$TMP_ROOT/pc02fail/bin" snap
  setup_world "$home" "$fb"
  cat > "$fb/ssh" <<'EOF'
#!/usr/bin/env bash
exit 255
EOF
  chmod +x "$fb/ssh"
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

test_pc02_failed_state_reads_are_unavailable_not_services() {
  local home="$TMP_ROOT/pc02state/home" fb="$TMP_ROOT/pc02state/bin" root="$TMP_ROOT/pc02state/remote" snap
  setup_world "$home" "$fb"
  mkdir -p "$root"
  cat > "$fb/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'Failed to connect to bus: No medium found\n' >&2
exit 1
EOF
  cat > "$fb/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  ps) printf 'Cannot connect to the Docker daemon at unix:///var/run/docker.sock\n' >&2; exit 1 ;;
  --version) printf 'Docker version 27.0.0, build abc\n' ;;
esac
EOF
  chmod +x "$fb/systemctl" "$fb/docker"
  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 FIXTURE_PC02_ROOT="$root" \
    run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed with failing PC02 state reads"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '0' "$(jq '[.services[] | select(.machine=="PC02")] | length' "$snap")" \
    'a failed systemctl or docker ps read fabricates no PC02 service row'
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC02" and .source=="service:forgejo")] | length' "$snap")" \
    'a failed forgejo state read is an unavailable row'
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC02" and .source=="docker" and (.reason|contains("docker ps failed (status 1)")))] | length' "$snap")" \
    'a failed docker ps is an unavailable row with its status'

  cat > "$fb/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'inactive\n'
exit 3
EOF
  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 FIXTURE_PC02_ROOT="$root" \
    run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed with a stopped PC02 unit"; return 1; }
  snap=$(snapshot "$home")
  assert_equals 'inactive' "$(jq -r '.services[] | select(.machine=="PC02" and .name=="forgejo") | .state' "$snap")" \
    'a stopped unit still reports its state despite the non-zero exit'
  pass "failed PC02 state reads become unavailable rows, not fabricated services"
}

test_unavailable_machine_does_not_realert() {
  local home="$TMP_ROOT/alertgap/home" fb="$TMP_ROOT/alertgap/bin" root="$TMP_ROOT/alertgap/remote"
  setup_world "$home" "$fb"
  mkdir -p "$root/p1"
  printf '{"name":"p1","dependencies":{"left-pad":"1.0.0"}}\n' > "$root/p1/package.json"
  printf '{"lockfileVersion":3}\n' > "$root/p1/package-lock.json"
  git -C "$root/p1" init -q
  cat > "$fb/ssh" <<EOF
#!/usr/bin/env bash
[ -f "$fb/ssh-down" ] && exit 255
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) shift ;;
  esac
done
[ "\$#" -eq 0 ] || shift
exec "\$@"
EOF
  chmod +x "$fb/ssh"

  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 FIXTURE_PC02_ROOT="$root" \
    run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "first collection failed"; return 1; }
  assert_contains "$(cat "$home/state/versions-alerts.pending")" 'PC02 node 9.0.0 -> 9.9.9 (minor)' \
    'the first run alerts on the PC02 behind row that the outage will hide'
  rm -f "$home/state/versions-alerts.pending"

  touch "$fb/ssh-down"
  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 FIXTURE_PC02_ROOT="$root" \
    run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "unreachable collection failed"; return 1; }
  assert_equals '0' "$(jq '[.runtimes[] | select(.machine=="PC02" and .name=="node")] | length' "$(snapshot "$home")")" \
    'the missing collection dropped the PC02 rows'
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC02")] | length' "$(snapshot "$home")")" \
    'the missing collection marks PC02 unavailable'
  assert_absent "$home/state/versions-alerts.pending" 'a missing collection records no new alert'

  rm -f "$fb/ssh-down"
  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 FIXTURE_PC02_ROOT="$root" \
    run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "recovered collection failed"; return 1; }
  assert_absent "$home/state/versions-alerts.pending" 'returned PC02 rows are not reported as newly behind'
  pass "an unavailable machine does not trigger a fresh alert when it returns"
}

test_toolkit_probes_respect_the_deadline() {
  local start end rc out d="$TMP_ROOT/toolkitdeadline"
  start=$(date +%s)
  FM_TOOLKIT_DEADLINE=$((start - 1)) bash -c ". '$ROOT/bin/fm-toolkit-health-lib.sh'; fm_toolkit_bounded 10 sleep 5" >/dev/null
  rc=$?
  end=$(date +%s)
  assert_equals '125' "$rc" 'a probe past the toolkit deadline reports deadline exhaustion'
  [ $((end - start)) -lt 4 ] || fail "a probe ran past the toolkit deadline"

  mkdir -p "$d"
  fake_axi "$d" ok
  fake_emulator "$d/sdk/emulator/emulator" ok
  out=$(PATH="$d:$PATH" FM_TOOLKIT_EMULATOR="$d/sdk/emulator/emulator" \
    FM_TOOLKIT_DEADLINE=$(( $(date +%s) - 1 )) \
    bash -c ". '$ROOT/bin/fm-toolkit-health-lib.sh'; fm_toolkit_checks")
  assert_contains "$out" $'U\ttoolkit\t' 'a check with no time left emits an unavailable toolkit record'
  assert_not_contains "$out" $'K\t' 'a check with no time left emits no toolkit record'
  assert_not_contains "$out" 'broken' 'a check with no time left is never called broken'
  pass "toolkit probes are bounded by the collector deadline without false broken rows"
}

test_pc02_dependency_cap_and_budget_are_named_once() {
  local home="$TMP_ROOT/pc02deps/home" fb="$TMP_ROOT/pc02deps/bin" root="$TMP_ROOT/pc02deps/remote"
  local budget_root="$TMP_ROOT/pc02deps/remote-budget" clock="$TMP_ROOT/pc02deps/clock" snap i
  setup_world "$home" "$fb"
  mkdir -p "$root" "$budget_root" "$clock"
  for i in $(seq 1 12); do
    mkdir -p "$root/p$i"
    printf '{"name":"p%s","dependencies":{"left-pad":"1.0.0"}}\n' "$i" > "$root/p$i/package.json"
    printf '{"lockfileVersion":3}\n' > "$root/p$i/package-lock.json"
    git -C "$root/p$i" init -q
  done
  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 FIXTURE_PC02_ROOT="$root" \
    run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on a full PC02 dependency scan"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '10' "$(jq '[.dependencies[] | select(.machine=="PC02")] | length' "$snap")" \
    'the PC02 dependency cap stops at ten audits'
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC02" and (.reason|contains("capped at 10 projects")))] | length' "$snap")" \
    'the PC02 dependency cap is named once'

  for i in 1 2 3; do
    mkdir -p "$budget_root/q$i"
    printf '{"name":"q%s","dependencies":{"left-pad":"1.0.0"}}\n' "$i" > "$budget_root/q$i/package.json"
    printf '{"lockfileVersion":3}\n' > "$budget_root/q$i/package-lock.json"
    git -C "$budget_root/q$i" init -q
  done
  # The batch reads its start epoch once, then the clock in the loop; jumping
  # past the bound after the first read exercises the budget accounting.
  cat > "$clock/date" <<EOF
#!/usr/bin/env bash
n=0
[ -f "$clock/count" ] && n=\$(cat "$clock/count")
n=\$((n + 1))
printf '%s' "\$n" > "$clock/count"
[ "\$n" -le 1 ] && { printf '0\n'; exit 0; }
printf '1000\n'
EOF
  chmod +x "$clock/date"
  cat > "$fb/ssh" <<EOF
#!/usr/bin/env bash
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) shift ;;
  esac
done
[ "\$#" -gt 0 ] || exit 255
shift
PATH="$clock:\$PATH" exec "\$@"
EOF
  chmod +x "$fb/ssh"
  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 FIXTURE_PC02_ROOT="$budget_root" \
    run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on a PC02 time budget"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC02" and (.reason|contains("time budget ran out")))] | length' "$snap")" \
    'the PC02 dependency time budget is named once'
  assert_equals '0' "$(jq '[.dependencies[] | select(.machine=="PC02")] | length' "$snap")" \
    'no PC02 audit runs past the time budget'
  pass "the PC02 dependency cap and time budget are accounted once"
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
  while [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && [ "$i" -lt 600 ]; do
    sleep 0.1; i=$((i + 1))
  done
  assert_equals "$NOW" "$(jq -r '.generated_epoch // 0' "$snap")" 'config interval_seconds gated the collection'
  [ "$i" -lt 600 ] || [ -z "$pid" ] || kill "$pid" 2>/dev/null || true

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

  out=$(run_fixture "$home" "$fb" "$COLLECT" start --force)
  assert_equals '0' "$?" 'a live owner keeps start --force successful'
  assert_equals '' "$out" 'a live owner keeps start --force silent'
  assert_equals "$$" "$(cat "$lock/pid")" '--force does not break the lock'
  assert_absent "$home/state/versions-snapshot.json" 'no collection while --force meets a live owner'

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
  while { [ -d "$lock" ] || { [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; }; } && [ "$i" -lt 600 ]; do sleep 0.1; i=$((i + 1)); done
  assert_present "$home/state/versions-snapshot.json" 'the reclaimed start collected a snapshot'
  [ ! -d "$lock" ] || [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
  pass "start is single-flight and reclaims a dead owner"
}

test_start_lock_failure_refuses_with_a_diagnostic() {
  local home="$TMP_ROOT/lockfail/home" fb="$TMP_ROOT/lockfail/bin" lock out err status
  setup_world "$home" "$fb"
  lock="$home/state/.versions-snapshot.lock.d"
  mkdir -p "$lock"
  : > "$lock/pid"
  chmod 0500 "$home/state"
  out=$(FIXTURE_INTERVAL=0 run_fixture "$home" "$fb" "$COLLECT" start --quiet 2>"$home/lock.err")
  status=$?
  chmod 0755 "$home/state"
  err=$(cat "$home/lock.err")
  assert_equals '1' "$status" 'a start that cannot take the lock fails'
  assert_equals '' "$out" 'a start that cannot take the lock prints nothing on stdout'
  assert_contains "$err" 'could not create run lock' 'a failed lock names the lock'
  assert_absent "$home/state/versions-snapshot.json" 'no collection starts without the lock'
  pass "a start that cannot take the lock refuses with a diagnostic"
}

test_disarm_removes_the_snapshot_record() {
  local home="$TMP_ROOT/disarm/home" fb="$TMP_ROOT/disarm/bin" out
  setup_world "$home" "$fb"
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "collector run failed"; return 1; }
  printf '#!/usr/bin/env bash\n' > "$home/state/versions.check.sh"
  printf 'trust\n' > "$home/state/versions.check-trust"
  printf 'versions: pending alert\n' > "$home/state/versions-alerts.pending"
  out=$(run_fixture "$home" "$fb" "$COLLECT" disarm)
  assert_contains "$out" 'disarmed' 'disarm report'
  assert_absent "$home/state/versions.check.sh" 'shim removed'
  assert_absent "$home/state/versions.check-trust" 'trust binding removed'
  assert_absent "$home/state/versions-snapshot.json" 'snapshot record removed'
  assert_absent "$home/state/versions-alerts.pending" 'pending alerts removed'
  out=$(run_fixture "$home" "$fb" "$READER" --summary)
  assert_contains "$out" 'no snapshot yet' 'reader sees the removed snapshot'
  pass "disarm removes the shim, its trust binding, and the snapshot record"
}

test_pc02_timeout_keeps_the_partial_output() {
  local home="$TMP_ROOT/pc02timeout/home" fb="$TMP_ROOT/pc02timeout/bin" snap
  setup_world "$home" "$fb"
  cat > "$fb/ssh" <<'EOF'
#!/usr/bin/env bash
printf 'R\tnode\t9.0.0\t-\n'
printf 'P\tshipped\tv1.0.0\t2\t2026-01-02T00:00:00Z\tworker1\n'
printf 'R\tgit\t2.4'
exit 124
EOF
  chmod +x "$fb/ssh"
  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on a timed-out PC02 batch"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(jq '[.runtimes[] | select(.machine=="PC02" and .name=="node" and .installed=="9.0.0")] | length' "$snap")" \
    'a timed-out batch keeps the rows it already printed'
  assert_equals '1' "$(jq '[.projects[] | select(.machine=="PC02" and .name=="shipped" and .merged_unreleased==2)] | length' "$snap")" \
    'a timed-out batch keeps the project rows it already printed'
  assert_equals '0' "$(jq '[.runtimes[] | select(.machine=="PC02" and .name=="git")] | length' "$snap")" \
    'a record cut off by the bound is dropped, not reported as a version'
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC02" and (.reason|contains("timed out")))] | length' "$snap")" \
    'a timed-out batch names the timeout'
  pass "a timed-out PC02 batch keeps its partial output and names the timeout"
}

test_pc02_timeout_keeps_a_complete_last_row() {
  local home="$TMP_ROOT/pc02complete/home" fb="$TMP_ROOT/pc02complete/bin" snap
  setup_world "$home" "$fb"
  cat > "$fb/ssh" <<'EOF'
#!/usr/bin/env bash
printf 'R\tnode\t9.0.0\t-\n'
printf 'P\tshipped\tv1.0.0\t2\t2026-01-02T00:00:00Z\tworker1\n'
exit 124
EOF
  chmod +x "$fb/ssh"
  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on a timed-out PC02 batch"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(jq '[.runtimes[] | select(.machine=="PC02" and .name=="node" and .installed=="9.0.0")] | length' "$snap")" \
    'a timed-out batch keeps its first complete row'
  assert_equals '1' "$(jq '[.projects[] | select(.machine=="PC02" and .name=="shipped" and .merged_unreleased==2)] | length' "$snap")" \
    'a complete last row received before the bound is kept'
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC02" and (.reason|contains("timed out")))] | length' "$snap")" \
    'a batch that times out between records names the timeout'
  pass "a timed-out PC02 batch keeps a complete last row"
}

test_last_worked_compares_utc_and_names_its_author() {
  local home="$TMP_ROOT/offset/home" fb="$TMP_ROOT/offset/bin" snap proj out
  setup_world "$home" "$fb"
  proj="$home/projects/proj"
  cat > "$fb/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[{"number":7,"merged_at":"2026-12-01T23:00:00Z","user":{"login":"worker1"},"html_url":"https://github.com/o/r/pull/7"}]'
EOF
  chmod +x "$fb/gh"
  printf 'c\n' > "$proj/c.txt"
  git -C "$proj" add c.txt
  GIT_AUTHOR_DATE="2026-12-01T19:00:00-05:00" GIT_COMMITTER_DATE="2026-12-01T19:00:00-05:00" \
    $GIT_AUTHOR -C "$proj" commit -q -m evening
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "collector run failed"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '2026-12-02T00:00:00Z' "$(jq -r '.projects[] | select(.name=="proj") | .last_worked' "$snap")" \
    'an evening commit after an earlier merged PR is the last worked change'
  assert_equals 'Test' "$(jq -r '.projects[] | select(.name=="proj") | .last_worked_author' "$snap")" \
    'the worker is the commit author when the commit is the last worked change'
  out=$(run_fixture "$home" "$fb" "$READER" --section projects)
  assert_contains "$out" 'Test' 'the projects table names the author behind last worked'
  pass "last worked compares UTC instants and names its author"
}

test_release_date_is_emitted_in_utc() {
  local home="$TMP_ROOT/releasedate/home" fb="$TMP_ROOT/releasedate/bin" snap proj
  setup_world "$home" "$fb"
  proj="$home/projects/proj"
  printf 'd\n' > "$proj/d.txt"
  git -C "$proj" add d.txt
  GIT_AUTHOR_DATE="2026-12-03T10:49:52-05:00" GIT_COMMITTER_DATE="2026-12-03T10:49:52-05:00" \
    $GIT_AUTHOR -C "$proj" commit -q -m release
  git -C "$proj" tag v1.2.0
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "collector run failed"; return 1; }
  snap=$(snapshot "$home")
  assert_equals 'v1.2.0' "$(jq -r '.projects[] | select(.name=="proj") | .current_release' "$snap")" \
    'the nearest tag is the current release'
  assert_equals '2026-12-03T15:49:52Z' "$(jq -r '.projects[] | select(.name=="proj") | .release_date' "$snap")" \
    'a release date recorded with an offset is emitted in UTC'
  pass "the release date is emitted in UTC"
}

test_iso_utc_uses_the_native_date_form() {
  local home="$TMP_ROOT/bsddate/home" fb="$TMP_ROOT/bsddate/bin" snap proj real_date
  setup_world "$home" "$fb"
  real_date=$(command -v date)
  cat > "$fb/date" <<EOF
#!/usr/bin/env bash
# BSD/macOS date: -j -f parses an instant, -r reads an epoch, and -d is not an option.
case " \$* " in
  *' -j '*)
    fmt= input= out=
    while [ "\$#" -gt 0 ]; do
      case "\$1" in
        -j|-u) shift ;;
        -f) fmt=\$2; shift 2 ;;
        +*) out=\$1; shift ;;
        *) input=\$1; shift ;;
      esac
    done
    exec "$real_date" -u -d "\$input" "\$out" ;;
  *' -r '*)
    epoch= out=
    while [ "\$#" -gt 0 ]; do
      case "\$1" in
        -u) shift ;;
        -r) epoch=\$2; shift 2 ;;
        +*) out=\$1; shift ;;
        *) shift ;;
      esac
    done
    exec "$real_date" -u -d "@\$epoch" "\$out" ;;
  *' -d '*) printf 'date: illegal option -- d\n' >&2; exit 1 ;;
esac
exec "$real_date" "\$@"
EOF
  chmod +x "$fb/date"
  proj="$home/projects/proj"
  cat > "$fb/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[{"number":7,"merged_at":"2026-12-01T23:00:00Z","user":{"login":"worker1"},"html_url":"https://github.com/o/r/pull/7"}]'
EOF
  chmod +x "$fb/gh"
  printf 'c\n' > "$proj/c.txt"
  git -C "$proj" add c.txt
  GIT_AUTHOR_DATE="2026-12-01T19:00:00-05:00" GIT_COMMITTER_DATE="2026-12-01T19:00:00-05:00" \
    $GIT_AUTHOR -C "$proj" commit -q -m evening
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed without GNU date"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '2026-11-19T21:20:00Z' "$(jq -r .generated "$snap")" \
    'the native epoch form keeps the pinned read time'
  assert_equals '2026-12-02T00:00:00Z' "$(jq -r '.projects[] | select(.name=="proj") | .last_worked' "$snap")" \
    'the native ISO form normalizes an offset commit before the merge comparison'
  assert_equals 'Test' "$(jq -r '.projects[] | select(.name=="proj") | .last_worked_author' "$snap")" \
    'the commit author is the last worked change with the native date form'
  pass "the UTC helpers use the native date form when GNU date is absent"
}

test_probe_status_follows_the_watched_tools_contract() {
  local home="$TMP_ROOT/probestatus/home" fb="$TMP_ROOT/probestatus/bin" snap row
  setup_world "$home" "$fb"
  cat > "$fb/selfupdate" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  check) printf 'update available: v2.0.0\n'; exit 1 ;;
  *) printf 'selfupdate 1.0.0\n' ;;
esac
EOF
  cat > "$fb/brokenver" <<'EOF'
#!/usr/bin/env bash
printf 'error 5.0.0: cannot start\n' >&2
exit 3
EOF
  chmod +x "$fb/selfupdate" "$fb/brokenver"
  cat > "$home/config/watched-tools.json" <<'EOF'
{"tools":[
  {"name":"selfupdate","command":"selfupdate","version_args":["--version"],"announce_pattern":"update available: v[0-9.]+","announce_args":["check"]},
  {"name":"brokenver","command":"brokenver"}
]}
EOF
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on nonzero probe exits"; return 1; }
  snap=$(snapshot "$home")
  row=$(jq -c '.tools[] | select(.name=="selfupdate")' "$snap")
  assert_contains "$row" '"installed":"1.0.0"' 'the version probe still reports its version'
  assert_contains "$row" '"latest":"2.0.0"' 'a nonzero announce exit still reports its announcement'
  assert_contains "$row" '"behind":"major"' 'the announced version is compared with the installed one'
  assert_contains "$row" '"source":"announcement"' 'the announcement is named as the latest source'
  assert_contains "$row" '"reason":""' 'a reported announcement carries no failure reason'
  row=$(jq -c '.tools[] | select(.name=="brokenver")' "$snap")
  assert_contains "$row" '"installed":""' 'a failed version probe installs nothing'
  assert_contains "$row" 'exited 3' 'a failed version probe names its exit status'

  cat > "$fb/failcheck" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  check) printf 'network unreachable\n' >&2; exit 2 ;;
  *) printf 'failcheck 1.0.0\n' ;;
esac
EOF
  chmod +x "$fb/failcheck"
  cat > "$home/config/watched-tools.json" <<'EOF'
{"tools":[
  {"name":"failcheck","command":"failcheck","version_args":["--version"],"announce_pattern":"update available: v[0-9.]+","announce_args":["check"]}
]}
EOF
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on failing announce probe"; return 1; }
  snap=$(snapshot "$home")
  row=$(jq -c '.tools[] | select(.name=="failcheck")' "$snap")
  assert_contains "$row" '"behind":"unknown"' 'a failed announce probe is never reported current'
  assert_contains "$row" 'exited 2; update check not read' 'a failed announce probe names its exit status'
  assert_contains "$row" '"behind":"unknown"' 'a failed version probe is not compared'
  pass "probe exit statuses follow the watched-tools contract"
}

test_builtin_latest_source_fallback() {
  local home="$TMP_ROOT/builtinlatest/home" fb="$TMP_ROOT/builtinlatest/bin" snap row
  setup_world "$home" "$fb"
  cat > "$home/config/watched-tools.json" <<'EOF'
{"tools":[{"name":"gh","command":"fake"}]}
EOF
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on a built-in latest source"; return 1; }
  snap=$(snapshot "$home")
  row=$(jq -c '.tools[] | select(.name=="gh")' "$snap")
  assert_contains "$row" '"installed":"1.0.0"' 'the installed version comes from the command'
  assert_contains "$row" '"latest":"9.9.9"' 'an entry with no source uses the built-in release source'
  assert_contains "$row" '"source":"github:cli/cli"' 'the built-in source names its verified package'
  assert_contains "$row" '"behind":"major"' 'the built-in source is compared with the installed version'
  pass "a verified tool name falls back to its built-in latest source"
}

test_unreadable_sources_are_named() {
  local home="$TMP_ROOT/unreadable/home" fb="$TMP_ROOT/unreadable/bin" snap
  setup_world "$home" "$fb"
  cat > "$home/config/watched-tools.json" <<'EOF'
{"tools":[{"name":"fake","command":"fake","version_args":"--version"}]}
EOF
  cat > "$home/config/versions-snapshot.json" <<'EOF'
{"runtimes":[{"name":"custom","command":"fake","version_args":"--version"}]}
EOF
  cat > "$fb/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  --version) printf 'Docker version 27.0.0, build abc\n' ;;
  *) printf 'Cannot connect to the Docker daemon\n' >&2; exit 1 ;;
esac
EOF
  chmod +x "$fb/docker"
  FIXTURE_PROJECTS_DIR="$home/missing-projects" run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on unreadable sources"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC01" and .source=="watched-tools")] | length' "$snap")" \
    'a malformed watched tool registry is named'
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC01" and .source=="runtimes" and (.reason|contains("could not be read")))] | length' "$snap")" \
    'a malformed configured runtime section is named'
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC01" and .source=="docker")] | length' "$snap")" \
    'a failed docker ps read is named'
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC01" and .source=="dependencies" and (.reason|contains("clone root")))] | length' "$snap")" \
    'a missing project clone root is named for dependencies'
  assert_equals '0' "$(jq '[.tools[] | select(.name=="fake")] | length' "$snap")" \
    'a malformed watched tool entry produces no invented row'
  pass "every unreadable source is named instead of folded into a zero"
}

test_setup_failures_name_their_reason() {
  local home="$TMP_ROOT/failures/home" fb="$TMP_ROOT/failures/bin" out status
  setup_world "$home" "$fb"
  printf 'not a directory\n' > "$home/blocked"
  out=$(FIXTURE_STATE_DIR="$home/blocked/state" run_fixture "$home" "$fb" "$COLLECT" run --json 2>&1)
  status=$?
  assert_equals '1' "$status" 'a run that cannot write its snapshot fails'
  assert_contains "$out" 'could not write snapshot' 'a failed snapshot write names the reason'
  out=$(FIXTURE_STATE_DIR="$home/blocked/state" run_fixture "$home" "$fb" "$COLLECT" arm 2>&1)
  status=$?
  assert_equals '1' "$status" 'arm with an unusable state directory fails'
  assert_contains "$out" 'could not create state directory' 'a failed arm names the state directory'
  out=$(FIXTURE_STATE_DIR="$home/blocked/state" run_fixture "$home" "$fb" "$COLLECT" start 2>&1)
  status=$?
  assert_equals '1' "$status" 'start with an unusable state directory fails'
  assert_contains "$out" 'could not create state directory' 'a failed start names the state directory'
  pass "setup failures refuse with a concrete diagnostic"
}

test_missing_pr_source_and_tool_registry_are_named() {
  local home="$TMP_ROOT/absent-sources/home" fb="$TMP_ROOT/absent-sources/bin" snap row
  setup_world "$home" "$fb"
  rm -f "$home/config/watched-tools.json" "$fb/gh"
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed with absent tool and PR sources"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(jq '[.unavailable[] | select(.machine=="PC01" and .source=="watched-tools" and (.reason|contains("absent")))] | length' "$snap")" \
    'an absent watched tool registry is named'
  row=$(jq -c '.projects[] | select(.name=="proj")' "$snap")
  assert_contains "$row" 'last merged PR not read' 'a missing gh binary names the unread merged PR'

  FIXTURE_GH='' run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed with the gh off switch"; return 1; }
  snap=$(snapshot "$home")
  row=$(jq -c '.projects[] | select(.name=="proj")' "$snap")
  assert_not_contains "$row" 'last merged PR not read' 'the deliberate gh off switch stays silent'
  pass "absent tool and PR sources are named without turning off the explicit seam"
}

test_unknown_options_are_usage_errors() {
  local home="$TMP_ROOT/runopt/home" fb="$TMP_ROOT/runopt/bin" invocation out status
  setup_world "$home" "$fb"
  for invocation in 'run --jsno' 'arm extra' 'status extra' 'disarm extra'; do
    # shellcheck disable=SC2086  # deliberate split of the fixture invocation
    out=$(run_fixture "$home" "$fb" "$COLLECT" $invocation 2>&1)
    status=$?
    assert_equals '2' "$status" "unknown option on $invocation exits as a usage error"
    assert_contains "$out" 'unknown' "unknown option on $invocation is named"
  done
  assert_absent "$home/state/versions-snapshot.json" 'unknown options run no collection'
  pass "unknown options are usage errors, not silent full work"
}

test_unreadable_latest_source_is_not_reported_current() {
  local home="$TMP_ROOT/latestfail/home" fb="$TMP_ROOT/latestfail/bin" snap row
  setup_world "$home" "$fb"
  cat > "$fb/announcer" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  --help) printf 'usage: announcer\n' ;;
  *) printf 'announcer 1.0.0\n' ;;
esac
EOF
  chmod +x "$fb/announcer"
  cat > "$fb/curl" <<'EOF'
#!/usr/bin/env bash
url=
for arg in "$@"; do case "$arg" in https://*) url=$arg ;; esac; done
case "$url" in
  *registry.npmjs.org*) printf '%s\n' '{}' ;;
  *) exit 22 ;;
esac
EOF
  chmod +x "$fb/curl"
  cat > "$home/config/watched-tools.json" <<'EOF'
{"tools":[
  {"name":"fake","command":"fake","version_args":["--version"],"announce_pattern":"update available","published":{"source":"npm","package":"fake-pkg"}},
  {"name":"announce-clean","command":"fake","version_args":["--version"],"announce_pattern":"update available"},
  {"name":"announce-invalid","command":"announcer","version_args":["--version"],"announce_pattern":"[unterminated"},
  {"name":"announce-noversion","command":"announcer","version_args":["--version"],"announce_pattern":"usage","announce_args":["--help"]}
]}
EOF
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed with a failed latest source"; return 1; }
  snap=$(snapshot "$home")
  row=$(jq -c '.tools[] | select(.name=="fake")' "$snap")
  assert_contains "$row" '"latest":""' 'a failed published read reports no latest'
  assert_contains "$row" '"behind":"unknown"' 'a failed published read is not reported current'
  assert_contains "$row" 'npm latest lookup failed' 'a failed published read names its reason'
  row=$(jq -c '.tools[] | select(.name=="announce-clean")' "$snap")
  assert_contains "$row" '"latest":"1.0.0"' 'a clean announcement keeps the installed version as latest'
  assert_contains "$row" '"behind":"current"' 'a clean announcement reports current'
  assert_contains "$row" '"reason":""' 'a current row carries no reason'
  row=$(jq -c '.tools[] | select(.name=="announce-invalid")' "$snap")
  assert_contains "$row" '"behind":"unknown"' 'an invalid announce pattern is not reported current'
  assert_contains "$row" 'not a valid regex' 'an invalid announce pattern names its reason'
  row=$(jq -c '.tools[] | select(.name=="announce-noversion")' "$snap")
  assert_contains "$row" '"behind":"unknown"' 'an announcement without a version is not reported current'
  assert_contains "$row" 'reported no version' 'an announcement without a version names its reason'
  pass "an unreadable latest source stays unknown instead of reporting current"
}

test_last_merged_pr_is_the_latest_merge() {
  local home="$TMP_ROOT/mergeorder/home" fb="$TMP_ROOT/mergeorder/bin" snap row
  setup_world "$home" "$fb"
  # The pulls endpoint is ordered by update time, which a merge bumps; gh pr
  # list is ordered by creation. The long-lived #100 is created before 35 newer
  # PRs but merged after all of them, so a creation-ordered window cannot see
  # it while an update-ordered one leads with it.
  jq -n '
    def two: tostring | if length == 1 then "0" + . else . end;
    def pr($n; $created; $merged; $updated; $who):
      {number:$n, created_at:$created, updated_at:$updated, merged_at:$merged,
       html_url:("https://github.com/o/r/pull/\($n)"), user:{login:$who}};
    [range(0; 120) as $i
      | pr(300 + $i;
           "2026-01-15T00:00:\($i % 60 | two)Z";
           "2026-02-0\(1 + ($i / 60 | floor))T00:\($i % 60 | two):00Z";
           "2026-03-02T00:\($i % 60 | two):00Z";
           "worker-\($i)")] as $newer
    | {created_order: (($newer | sort_by(.created_at) | reverse)
                       + [pr(100; "2026-01-01T00:00:00Z"; "2026-03-01T00:00:00Z"; "2026-03-01T00:00:00Z"; "long-lived")]),
       updated_order: (($newer | sort_by(.updated_at) | reverse)
                       + [pr(100; "2026-01-01T00:00:00Z"; "2026-03-01T00:00:00Z"; "2026-03-01T00:00:00Z"; "long-lived")])}
  ' > "$fb/prs.json"
  cat > "$fb/gh" <<'EOF'
#!/usr/bin/env bash
limit=100 page=1 prev=
for arg in "$@"; do
  case "$arg" in
    --limit) prev=--limit; continue ;;
  esac
  case "$arg" in *per_page=*) limit=${arg##*per_page=}; limit=${limit%%&*} ;; esac
  case "$arg" in *'&page='*) page=${arg##*&page=}; page=${page%%&*} ;; esac
  [ "$prev" = --limit ] && { limit=$arg; prev=; }
done
from=$(( (page - 1) * limit ))
case "$1" in
  api) jq -c ".updated_order[$from:($from + $limit)]" "$(dirname "$0")/prs.json" ;;
  pr) jq -c ".created_order[0:$limit] | map({number, mergedAt: .merged_at, author: .user, url: .html_url})" \
        "$(dirname "$0")/prs.json" ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$fb/gh"
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "collector run failed"; return 1; }
  snap=$(snapshot "$home")
  row=$(jq -c '.projects[] | select(.name=="proj")' "$snap")
  assert_contains "$row" '"last_merged_pr":"2026-03-01T00:00:00Z"' \
    'the last merged PR is the latest merge, even beyond the first page'
  assert_contains "$row" '"last_merged_pr_author":"long-lived"' 'the last merged PR names the later merger'
  assert_contains "$row" '"last_merged_pr_url":"https://github.com/o/r/pull/100"' 'the last merged PR URL is the later merge'
  assert_contains "$row" '"last_worked":"2026-03-01T00:00:00Z"' 'the latest merge is the last worked change'
  assert_contains "$row" '"last_worked_author":"long-lived"' 'the last worked author is the later merger'
  pass "the last merged PR is selected by merge time across the bounded pages"
}

test_merged_pr_paging_stops_early() {
  local home="$TMP_ROOT/prpaging/home" fb="$TMP_ROOT/prpaging/bin" snap row real_date
  setup_world "$home" "$fb"
  real_date=$(command -v date)

  cat > "$fb/gh" <<'EOF'
#!/usr/bin/env bash
printf 'call\n' >> "$(dirname "$0")/calls"
printf '%s\n' '[{"number":5,"merged_at":"2026-05-01T00:00:00Z","user":{"login":"short-page"},"html_url":"https://github.com/o/r/pull/5"}]'
EOF
  chmod +x "$fb/gh"
  : > "$fb/calls"
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on a short merged-PR page"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(wc -l < "$fb/calls" | tr -d ' ')" 'a short page ends the merged-PR read'
  row=$(jq -c '.projects[] | select(.name=="proj")' "$snap")
  assert_contains "$row" '"last_merged_pr":"2026-05-01T00:00:00Z"' 'a short page still reports its merged PR'

  jq -n '[range(0;100) as $i | {number:(500+$i), merged_at:"2026-04-01T00:00:00Z", user:{login:"pager"}, html_url:("https://github.com/o/r/pull/\(500+$i)")}]' \
    > "$fb/page1.json"
  cat > "$fb/gh" <<'EOF'
#!/usr/bin/env bash
printf 'call\n' >> "$(dirname "$0")/calls"
: > "$(dirname "$0")/budget-hit"
cat "$(dirname "$0")/page1.json"
EOF
  chmod +x "$fb/gh"
  : > "$fb/calls"
  rm -f "$fb/budget-hit"
  cat > "$fb/date" <<EOF
#!/usr/bin/env bash
case "\$*" in
  '+%s') if [ -f "$fb/budget-hit" ]; then printf '999999\\n'; else printf '1000\\n'; fi ;;
  *) exec "$real_date" "\$@" ;;
esac
EOF
  chmod +x "$fb/date"
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on an exhausted sweep budget"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(wc -l < "$fb/calls" | tr -d ' ')" 'an exhausted budget stops further merged-PR pages'
  row=$(jq -c '.projects[] | select(.name=="proj")' "$snap")
  assert_contains "$row" '"last_merged_pr":"2026-04-01T00:00:00Z"' 'the first page keeps its merged PR when paging stops'
  assert_contains "$row" 'merged PR read stopped at the sweep budget' 'a budget-stopped PR read names why'
  pass "the merged-PR read stops at a short page or the sweep budget"
}

test_failed_pr_read_appends_to_the_project_reason() {
  local home="$TMP_ROOT/prreason/home" fb="$TMP_ROOT/prreason/bin" snap row proj
  setup_world "$home" "$fb"
  proj="$home/projects/proj"
  git -C "$proj" tag -d v1.0.0 >/dev/null
  cat > "$fb/gh" <<'EOF'
#!/usr/bin/env bash
printf 'gh: HTTP 502\n' >&2
exit 4
EOF
  chmod +x "$fb/gh"
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "collector run failed"; return 1; }
  snap=$(snapshot "$home")
  row=$(jq -c '.projects[] | select(.name=="proj")' "$snap")
  assert_contains "$row" 'no release tag' 'a project without a tag keeps its release reason'
  assert_contains "$row" 'last merged PR read failed' 'a failed merged-PR read is appended to the reason'
  cat > "$fb/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[]'
EOF
  chmod +x "$fb/gh"
  run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 || { fail "collector run failed"; return 1; }
  snap=$(snapshot "$home")
  row=$(jq -c '.projects[] | select(.name=="proj")' "$snap")
  assert_contains "$row" 'no release tag' 'a project without a tag keeps its release reason'
  assert_contains "$row" 'no merged PR among' 'an empty merged-PR window is appended to the reason'
  pass "merged-PR diagnostics append to a project's existing reason"
}

test_pc02_root_with_spaces_and_zero_x_major_gaps() {
  local home="$TMP_ROOT/space0x/home" fb="$TMP_ROOT/space0x/bin" root="$TMP_ROOT/space0x/My Projects" snap
  setup_world "$home" "$fb"
  mkdir -p "$root/zerox"
  printf '{"name":"zerox","dependencies":{"alpha":"0.3.1","beta":"0.3.1"}}\n' > "$root/zerox/package.json"
  printf '{"lockfileVersion":3}\n' > "$root/zerox/package-lock.json"
  git -C "$root/zerox" init -q
  printf 'x\n' > "$root/zerox/x.txt"
  git -C "$root/zerox" add x.txt
  $GIT_AUTHOR -C "$root/zerox" commit -q -m init
  cat > "$fb/npm" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  --version) printf '11.0.0\n' ;;
  outdated) printf '%s\n' '{"alpha":{"current":"0.3.1","wanted":"0.3.1","latest":"0.4.0"},"beta":{"current":"0.3.1","wanted":"0.3.2","latest":"0.3.2"}}' ;;
  audit) printf '%s\n' '{"vulnerabilities":{}}' ;;
esac
EOF
  chmod +x "$fb/npm"
  FIXTURE_SKIP_REMOTE=0 FIXTURE_PC02_HOST=pc02 FIXTURE_PC02_ROOT="$root" \
    run_fixture "$home" "$fb" "$COLLECT" run >/dev/null 2>&1 \
    || { fail "collector run failed on space root and 0.x deps"; return 1; }
  snap=$(snapshot "$home")
  assert_equals '1' "$(jq '[.projects[] | select(.machine=="PC02" and .name=="zerox")] | length' "$snap")" \
    'PC02 projects root with spaces is read cleanly'
  assert_equals '1' "$(jq '[.dependency_findings[] | select(.machine=="PC01" and .project=="proj" and .name=="alpha" and .kind=="major")] | length' "$snap")" \
    '0.3.1 -> 0.4.0 is counted as a major gap on PC01'
  assert_equals '0' "$(jq '[.dependency_findings[] | select(.machine=="PC01" and .project=="proj" and .name=="beta" and .kind=="major")] | length' "$snap")" \
    '0.3.1 -> 0.3.2 is not counted as a major gap on PC01'
  assert_equals '1' "$(jq '[.dependency_findings[] | select(.machine=="PC02" and .project=="zerox" and .name=="alpha" and .kind=="major")] | length' "$snap")" \
    '0.3.1 -> 0.4.0 is counted as a major gap on PC02'
  assert_equals '0' "$(jq '[.dependency_findings[] | select(.machine=="PC02" and .project=="zerox" and .name=="beta" and .kind=="major")] | length' "$snap")" \
    '0.3.1 -> 0.3.2 is not counted as a major gap on PC02'
  pass "PC02 root with spaces works and 0.x minor bumps are treated as major gaps"
}

fm_test_run test_fixture_snapshot_shape test_reader_summary_and_sections \
  test_polyglot_project_audits_both_ecosystems \
  test_unknown_section_is_a_usage_error test_absent_snapshot_is_stated \
  test_empty_sections_render_no_fabricated_rows \
  test_stale_snapshot_is_labelled test_reader_freshness_follows_the_interval_seams \
  test_daily_gate_skips_a_current_snapshot \
  test_malformed_config_falls_back test_missing_tool_is_a_reason_not_a_version \
  test_unreadable_sources_are_named test_setup_failures_name_their_reason \
  test_missing_pr_source_and_tool_registry_are_named \
  test_unknown_options_are_usage_errors \
  test_forgejo_api_row_uses_the_shared_latest_resolver \
  test_pc02_batch_runs_against_the_remote_root \
  test_pc02_stdin_hungry_probe_keeps_the_batch \
  test_pc01_stdin_hungry_probe_keeps_runtime_rows \
  test_pc02_failures_are_named \
  test_pc02_failed_state_reads_are_unavailable_not_services \
  test_toolkit_checks_report_launchability \
  test_alerts_wake_once_on_new_behind_and_broken_rows \
  test_unavailable_machine_does_not_realert \
  test_toolkit_probes_respect_the_deadline \
  test_pc02_dependency_cap_and_budget_are_named_once \
  test_pc02_timeout_keeps_the_partial_output \
  test_pc02_timeout_keeps_a_complete_last_row \
  test_last_worked_compares_utc_and_names_its_author \
  test_release_date_is_emitted_in_utc \
  test_iso_utc_uses_the_native_date_form \
  test_probe_status_follows_the_watched_tools_contract \
  test_builtin_latest_source_fallback \
  test_unreadable_latest_source_is_not_reported_current \
  test_last_merged_pr_is_the_latest_merge \
  test_merged_pr_paging_stops_early \
  test_failed_pr_read_appends_to_the_project_reason \
  test_pc02_host_precedence_and_skip test_pc02_host_is_never_guessed \
  test_config_projects_dir_and_interval_gate \
  test_start_is_single_flight_and_reclaims_a_dead_owner \
  test_start_lock_failure_refuses_with_a_diagnostic \
  test_disarm_removes_the_snapshot_record \
  test_pc02_root_with_spaces_and_zero_x_major_gaps
