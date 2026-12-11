#!/usr/bin/env bash
# Behavioral coverage for bin/fm-versions-queue.sh: the versions snapshot is
# classified under the safe-updates rule (CLI patch/minor and security
# dependency fixes become queued items; runtimes, services, and majors become
# captain holds), ids are stable and deduplicated against open backlog items,
# `plan` writes nothing, and an unreadable backlog or failed filing is reported.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-versions-queue)
QUEUE="$ROOT/bin/fm-versions-queue.sh"

# world <dir> <open-listing-rows>: a snapshot, a config, and fake backlog and
# hold commands that log every mutation to <dir>/calls.log.
world() {
  local dir=$1 rows=${2:-}
  mkdir -p "$dir/state" "$dir/config" "$dir/bin"
  cat > "$dir/state/versions-snapshot.json" <<'EOF'
{"schema":"fm-versions-snapshot.v1","generated":"2026-12-11T00:00:00Z","generated_epoch":1,
 "tools":[
  {"machine":"PC01","kind":"tool","name":"gh","installed":"2.104.0","latest":"2.107.0","behind":"minor","source":"github"},
  {"machine":"PC01","kind":"tool","name":"gh-axi","installed":"0.1.50","latest":"0.1.53","behind":"patch","source":"npm"},
  {"machine":"PC01","kind":"tool","name":"claude","installed":"2.0.0","latest":"3.0.0","behind":"major","source":"npm"},
  {"machine":"PC01","kind":"tool","name":"herdr","installed":"1.0.0","latest":"","behind":"unknown"},
  {"machine":"PC01","kind":"tool","name":"tasks-axi","installed":"1.0.0","latest":"1.0.0","behind":"current"}],
 "runtimes":[
  {"machine":"PC01","kind":"runtime","name":"node","installed":"26.14.0","latest":"26.15.0","behind":"minor"},
  {"machine":"PC01","kind":"runtime","name":"pi","installed":"1.8.0","latest":"1.9.1","behind":"minor"},
  {"machine":"PC02","kind":"runtime","name":"node","installed":"26.14.0","latest":"26.15.0","behind":"minor"}],
 "services":[
  {"machine":"PC01","kind":"service","name":"forgejo","installed":"9.0.1","latest":"9.0.2","behind":"patch"},
  {"machine":"PC01","kind":"toolkit","name":"browser-tool","installed":"0.1.46","latest":"","behind":"unknown","state":"broken"}],
 "projects":[],
 "dependencies":[
  {"machine":"PC01","project":"shop","ecosystem":"node","outdated":3,"total":9,"major":2,"security":2},
  {"machine":"PC02","project":"lab","ecosystem":"python","outdated":1,"total":4,"major":0,"security":0}],
 "dependency_findings":[
  {"machine":"PC01","project":"shop","ecosystem":"node","name":"next","installed":"14.0.0","latest":"15.0.0","kind":"major","severity":""},
  {"machine":"PC01","project":"shop","ecosystem":"node","name":"react","installed":"18.0.0","latest":"19.0.0","kind":"major","severity":""},
  {"machine":"PC01","project":"shop","ecosystem":"node","name":"lodash","installed":"","latest":"","kind":"security","severity":"high"},
  {"machine":"PC01","project":"shop","ecosystem":"node","name":"axios","installed":"","latest":"","kind":"security","severity":"critical"}],
 "unavailable":[]}
EOF
  printf '{"runtimes":[{"name":"pi","command":"pi","update_class":"cli"}]}\n' > "$dir/config/versions-snapshot.json"
  {
    printf 'count: 2 of 2 total\ntasks[2]{id,state,kind,repo,title}:\n'
    printf '  unrelated-item,queued,task,firstmate,"x"\n'
    [ -z "$rows" ] || printf '%s\n' "$rows"
    printf 'help[1]:\n  - Run tasks-axi show <id>\n'
  } > "$dir/listing"
  cat > "$dir/bin/tasks" <<EOF
#!/usr/bin/env bash
case "\$1" in
  list) [ -f "$dir/list-fails" ] && exit 1; cat "$dir/listing" ;;
  add) printf 'add %s|%s|%s\n' "\$2" "\$3" "\$*" >> "$dir/calls.log"; [ ! -f "$dir/add-fails" ] ;;
esac
EOF
  cat > "$dir/bin/hold" <<EOF
#!/usr/bin/env bash
printf 'hold %s|%s\n' "\$2" "\$*" >> "$dir/calls.log"
EOF
  chmod +x "$dir/bin/tasks" "$dir/bin/hold"
}

q() {  # <dir> <mode>
  FM_VERSIONS_HOME="$1" FM_VERSIONS_STATE_DIR="$1/state" FM_VERSIONS_CONFIG="$1/config/versions-snapshot.json" \
    FM_VERSIONS_QUEUE_TASKS="$1/bin/tasks" FM_VERSIONS_QUEUE_HOLD="$1/bin/hold" "$QUEUE" "$2"
}

test_plan_classifies_under_the_safe_updates_rule() {
  local dir="$TMP_ROOT/plan" out
  world "$dir"
  out=$(q "$dir" plan) || { fail "plan failed: $out"; return 1; }
  assert_contains "$out" 'would-item vu-pc01-gh.v2-107-0: Update gh on PC01: 2.104.0 -> 2.107.0 (minor)' 'a CLI minor update is queued'
  assert_contains "$out" 'would-item vu-pc01-gh-axi.v0-1-53:' 'a CLI patch update is queued'
  assert_contains "$out" 'would-item vu-pc01-pi.v1-9-1:' 'a config entry marked update_class cli is queued'
  assert_contains "$out" 'would-hold vh-pc01-claude.v3-0-0: Captain decision:' 'a major CLI update is held'
  assert_contains "$out" 'would-hold vh-pc01-node.v26-15-0:' 'a runtime update is held'
  assert_contains "$out" 'would-hold vh-pc02-node.v26-15-0:' 'each machine gets its own hold'
  assert_contains "$out" 'would-hold vh-pc01-forgejo.v9-0-2:' 'a service update is held'
  assert_contains "$out" 'would-item vs-pc01-shop-node: Security dependency fixes: shop node on PC01 (2 vulnerable)' \
    'a security dependency fix is queued'
  assert_contains "$out" 'would-hold vm-pc01-shop-node: Captain decision: 2 major dependency update(s) in shop node on PC01' \
    'major dependency gaps are one hold per project'
  assert_not_contains "$out" 'herdr' 'a row with no published latest is never filed'
  assert_not_contains "$out" 'tasks-axi' 'a current row is never filed'
  assert_not_contains "$out" 'browser-tool' 'a toolkit row is never an update'
  assert_not_contains "$out" 'lab' 'a project with no security finding is never filed'
  assert_absent "$dir/calls.log" 'plan changes nothing'
  pass "plan classifies updates under the safe-updates rule and writes nothing"
}

test_file_queues_holds_and_deduplicates() {
  local dir="$TMP_ROOT/file" out log open
  open='  vu-pc01-gh.v2-105-0,queued,task,firstmate,"older gh"
  vh-pc01-node,in_flight,captain,firstmate,"stem-only id"
  vs-pc01-shop-node,done,task,shop,"fixed earlier"'
  world "$dir" "$open"
  out=$(q "$dir" file) || { fail "file failed: $out"; return 1; }
  log=$(cat "$dir/calls.log")
  assert_contains "$out" 'skip vu-pc01-gh.v2-107-0: open item vu-pc01-gh.v2-105-0' 'an open item for an older target blocks a new one'
  assert_contains "$out" 'skip vh-pc01-node.v26-15-0: open item vh-pc01-node' 'an open item with the bare stem blocks the update'
  assert_contains "$out" 'queued vu-pc01-gh-axi.v0-1-53:' 'gh-axi is not mistaken for the open gh item'
  assert_contains "$out" 'queued vs-pc01-shop-node:' 'a done item does not block a new filing'
  assert_contains "$out" 'held vh-pc01-claude.v3-0-0:' 'a major update is held'
  assert_contains "$log" 'add vs-pc01-shop-node|Security dependency fixes: shop node on PC01 (2 vulnerable)|' 'the security item is added'
  assert_contains "$log" '--repo shop' 'the security item is filed in the project repo'
  assert_contains "$log" 'axios, lodash' 'the security item names the vulnerable packages'
  assert_contains "$log" 'hold vm-pc01-shop-node|' 'the dependency major hold is created'
  assert_contains "$log" 'next 14.0.0 -> 15.0.0' 'the hold names each major gap'
  assert_not_contains "$log" 'add vu-pc01-gh.' 'no duplicate gh item'

  world "$dir" "$open
$(sed -n 's/^\(queued\|held\) \([^:]*\):.*/  \2,queued,task,firstmate,"filed"/p' <<< "$out")"
  rm -f "$dir/calls.log"
  out=$(q "$dir" file) || { fail "second file failed: $out"; return 1; }
  assert_not_contains "$out" 'queued ' 'a second run queues nothing new'
  assert_not_contains "$out" 'held ' 'a second run holds nothing new'
  assert_absent "$dir/calls.log" 'a second run changes nothing'
  pass "file queues safe updates, holds the rest, and never files an open update twice"
}

test_failures_are_reported() {
  local dir="$TMP_ROOT/fail" out rc
  world "$dir"
  touch "$dir/list-fails"
  out=$(q "$dir" file 2>&1); rc=$?
  assert_equals '1' "$rc" 'an unreadable backlog fails'
  assert_contains "$out" 'could not read the backlog' 'an unreadable backlog is named, never treated as empty'
  assert_absent "$dir/calls.log" 'nothing is filed against an unread backlog'
  rm -f "$dir/list-fails"
  touch "$dir/add-fails"
  out=$(q "$dir" file 2>&1); rc=$?
  assert_equals '1' "$rc" 'a refused filing fails the run'
  assert_contains "$out" 'failed vu-pc01-gh.v2-107-0: backlog add refused' 'a refused filing is named'
  rm -f "$dir/state/versions-snapshot.json"
  out=$(q "$dir" plan 2>&1); rc=$?
  assert_equals '1' "$rc" 'a missing snapshot fails'
  assert_contains "$out" 'no versions snapshot' 'a missing snapshot is named'
  out=$("$QUEUE" bogus 2>&1); rc=$?
  assert_equals '2' "$rc" 'an unknown mode is a usage error'
  pass "unreadable backlogs, refused filings, and missing snapshots are reported"
}

fm_test_run test_plan_classifies_under_the_safe_updates_rule \
  test_file_queues_holds_and_deduplicates test_failures_are_reported
