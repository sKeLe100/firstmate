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
  {"machine":"PC01","kind":"tool","name":"held-tool","installed":"1.0.0","latest":"1.1.0","behind":"minor","source":"npm"},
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
  {"machine":"PC02","project":"shop","ecosystem":"node","outdated":3,"total":9,"major":2,"security":2},
  {"machine":"PC02","project":"lab","ecosystem":"python","outdated":1,"total":4,"major":0,"security":0}],
 "dependency_findings":[
  {"machine":"PC01","project":"shop","ecosystem":"node","name":"next","installed":"14.0.0","latest":"15.0.0","kind":"major","severity":""},
  {"machine":"PC01","project":"shop","ecosystem":"node","name":"react","installed":"18.0.0","latest":"19.0.0","kind":"major","severity":""},
  {"machine":"PC02","project":"shop","ecosystem":"node","name":"react","installed":"18.0.0","latest":"19.0.0","kind":"major","severity":""},
  {"machine":"PC01","project":"shop","ecosystem":"node","name":"lodash","installed":"","latest":"","kind":"security","severity":"high"},
  {"machine":"PC02","project":"shop","ecosystem":"node","name":"lodash","installed":"","latest":"","kind":"security","severity":"high"},
  {"machine":"PC01","project":"shop","ecosystem":"node","name":"axios","installed":"","latest":"","kind":"security","severity":"critical"}],
 "unavailable":[]}
EOF
  printf '{"tools":[{"name":"held-tool","update_class":"hold"}],"runtimes":[{"name":"pi","command":"pi","update_class":"cli"}]}\n' > "$dir/config/versions-snapshot.json"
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
  add)
    printf 'add %s|%s|%s\n' "\$2" "\$3" "\$*" >> "$dir/calls.log"
    if [ -f "$dir/add-already" ]; then
      printf 'ok: add %s already exists -> Done\nalready: true\n' "\$2"
      exit 0
    fi
    [ ! -f "$dir/add-fails" ] ;;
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
  assert_contains "$out" 'would-hold vh-pc01-held-tool.v1-1-0:' 'a tool entry with update_class hold is held'
  assert_contains "$out" 'would-item vu-pc01-pi.v1-9-1:' 'a config entry marked update_class cli is queued'
  assert_contains "$out" 'would-hold vh-pc01-claude.v3-0-0: Captain decision:' 'a major CLI update is held'
  assert_contains "$out" 'would-hold vh-pc01-node.v26-15-0:' 'a runtime update is held'
  assert_contains "$out" 'would-hold vh-pc02-node.v26-15-0:' 'each machine gets its own hold'
  assert_contains "$out" 'would-hold vh-pc01-forgejo.v9-0-2:' 'a service update is held'
  assert_equals '1' "$(printf '%s\n' "$out" | grep -c 'would-item vs-shop-node\.f[0-9a-f]\{8\}: Security dependency fixes: shop node (2 vulnerable)')" \
    'a security dependency fix is deduped across machines with a fingerprint suffix'
  assert_equals '1' "$(printf '%s\n' "$out" | grep -c 'would-hold vm-shop-node\.f[0-9a-f]\{8\}: Captain decision: 2 major dependency update(s) in shop node')" \
    'major dependency gaps are deduped across machines with a fingerprint suffix'
  assert_not_contains "$out" 'herdr' 'a row with no published latest is never filed'
  assert_not_contains "$out" 'tasks-axi' 'a current row is never filed'
  assert_not_contains "$out" 'browser-tool' 'a toolkit row is never an update'
  assert_not_contains "$out" 'lab' 'a project with no security finding is never filed'
  assert_absent "$dir/calls.log" 'plan changes nothing'
  pass "plan classifies updates under the safe-updates rule and writes nothing"
}

test_file_queues_holds_and_deduplicates() {
  local dir="$TMP_ROOT/file" out log open vs_id vm_id
  world "$dir"
  out=$(q "$dir" plan) || { fail "plan failed: $out"; return 1; }
  vs_id=$(printf '%s\n' "$out" | sed -n 's/^would-item \(vs-shop-node\.f[0-9a-f]\{8\}\):.*/\1/p')
  vm_id=$(printf '%s\n' "$out" | sed -n 's/^would-hold \(vm-shop-node\.f[0-9a-f]\{8\}\):.*/\1/p')
  open="  vu-pc01-gh.v2-105-0,queued,task,firstmate,\"older gh\"
  vh-pc01-node,in_flight,captain,firstmate,\"stem-only id\"
  $vs_id,done,task,shop,\"fixed earlier\"
  vh-pc01-forgejo.v9-0-2,done,captain,firstmate,\"captain answered\""
  world "$dir" "$open"
  out=$(q "$dir" file) || { fail "file failed: $out"; return 1; }
  log=$(cat "$dir/calls.log")
  assert_contains "$out" 'skip vu-pc01-gh.v2-107-0: open item vu-pc01-gh.v2-105-0' 'an open item for an older target blocks a new one'
  assert_contains "$out" 'skip vh-pc01-node.v26-15-0: open item vh-pc01-node' 'an open item with the bare stem blocks the update'
  assert_contains "$out" 'skip vh-pc01-forgejo.v9-0-2: already decided (done)' 'an answered captain hold for the same target is skipped'
  assert_contains "$out" 'queued vu-pc01-gh-axi.v0-1-53:' 'gh-axi is not mistaken for the open gh item'
  assert_contains "$out" "queued ${vs_id}-r2:" 'a done security item recurs under a fresh -r2 id'
  assert_contains "$out" 'held vh-pc01-claude.v3-0-0:' 'a major update is held'
  assert_contains "$log" "add ${vs_id}-r2|Security dependency fixes: shop node (2 vulnerable)|" 'the recurring security item is added'
  assert_contains "$log" '--repo shop' 'the security item is filed in the project repo'
  assert_contains "$log" 'machines: PC01, PC02' 'the deduped dependency item lists all affected machines'
  assert_contains "$log" 'axios, lodash' 'the security item names the vulnerable packages'
  assert_contains "$log" "hold ${vm_id}|" 'the dependency major hold is created'
  assert_contains "$log" 'next 14.0.0 -> 15.0.0' 'the hold names each major gap'
  assert_not_contains "$log" 'add vu-pc01-gh.' 'no duplicate gh item'
  assert_not_contains "$log" 'hold vh-pc01-forgejo.' 'no duplicate hold for an answered target'

  world "$dir" "$open
$(sed -n 's/^\(queued\|held\) \([^:]*\):.*/  \2,queued,task,firstmate,"filed"/p' <<< "$out")"
  rm -f "$dir/calls.log"
  out=$(q "$dir" file) || { fail "second file failed: $out"; return 1; }
  assert_not_contains "$out" 'queued ' 'a second run queues nothing new'
  assert_not_contains "$out" 'held ' 'a second run holds nothing new'
  assert_absent "$dir/calls.log" 'a second run changes nothing'
  pass "file queues safe updates, holds the rest, and never files an open update twice"
}

test_long_ids_disambiguate_truncation() {
  local dir="$TMP_ROOT/longid" out ids id1 id_a id_b p
  local long_p="very-long-watched-tool-name-exceeding-forty-eight-characters"
  world "$dir"
  cat > "$dir/state/versions-snapshot.json" <<EOF
{"schema":"fm-versions-snapshot.v1","generated":"2026-12-11T00:00:00Z","generated_epoch":1,
 "tools":[
  {"machine":"PC01","kind":"tool","name":"${long_p}-one","installed":"1.0.0","latest":"2.0.0","behind":"minor","source":"npm"},
  {"machine":"PC01","kind":"tool","name":"${long_p}-two","installed":"1.0.0","latest":"2.0.0","behind":"minor","source":"npm"}],
 "runtimes":[],"services":[],"projects":[],"dependencies":[],"dependency_findings":[],"unavailable":[]}
EOF
  out=$(q "$dir" plan) || { fail "plan failed on long subjects: $out"; return 1; }
  ids=$(printf '%s\n' "$out" | sed -n 's/^would-item \([^:]*\):.*/\1/p' | sort -u)
  assert_equals '2' "$(printf '%s\n' "$ids" | grep -c .)" 'two long tool names sharing a 48-char prefix get distinct ids'
  assert_equals '2' "$(printf '%s\n' "$ids" | sed 's/\..*//' | sort -u | grep -c .)" 'their stems stay distinct so an open item cannot suppress the sibling'
  id1=$(printf '%s\n' "$ids" | sed -n '1p')
  world "$dir" "  ${id1},queued,task,firstmate,\"open\""
  cat > "$dir/state/versions-snapshot.json" <<EOF
{"schema":"fm-versions-snapshot.v1","generated":"2026-12-11T00:00:00Z","generated_epoch":1,
 "tools":[
  {"machine":"PC01","kind":"tool","name":"${long_p}-one","installed":"1.0.0","latest":"2.0.0","behind":"minor","source":"npm"},
  {"machine":"PC01","kind":"tool","name":"${long_p}-two","installed":"1.0.0","latest":"2.0.0","behind":"minor","source":"npm"}],
 "runtimes":[],"services":[],"projects":[],"dependencies":[],"dependency_findings":[],"unavailable":[]}
EOF
  out=$(q "$dir" plan) || { fail "plan failed with an open long-subject item: $out"; return 1; }
  assert_contains "$out" "skip ${id1}:" 'the open long-subject item is matched by its full stem'
  assert_equals '1' "$(printf '%s\n' "$out" | grep -c '^would-item ')" 'the sibling long subject stays fileable while one is open'

  world "$dir"
  cat > "$dir/state/versions-snapshot.json" <<EOF
{"schema":"fm-versions-snapshot.v1","generated":"2026-12-11T00:00:00Z","generated_epoch":1,
 "tools":[{"machine":"PC01","kind":"tool","name":"${long_p}-one","installed":"1.0.0","latest":"1.2.3-build.20261214.extra.long.version","behind":"major","source":"npm"}],
 "runtimes":[],"services":[],"projects":[],"dependencies":[],"dependency_findings":[],"unavailable":[]}
EOF
  out=$(q "$dir" plan) || { fail "plan failed on long target: $out"; return 1; }
  id_a=$(printf '%s\n' "$out" | sed -n 's/^would-hold \([^:]*\):.*/\1/p')
  [ -n "$id_a" ] || { fail "expected a hold id for the long target: $out"; return 1; }
  cat > "$dir/state/versions-snapshot.json" <<EOF
{"schema":"fm-versions-snapshot.v1","generated":"2026-12-11T00:00:00Z","generated_epoch":1,
 "tools":[{"machine":"PC01","kind":"tool","name":"${long_p}-one","installed":"1.0.0","latest":"1.2.3-build.20261215.extra.long.version","behind":"major","source":"npm"}],
 "runtimes":[],"services":[],"projects":[],"dependencies":[],"dependency_findings":[],"unavailable":[]}
EOF
  out=$(q "$dir" plan) || { fail "plan failed on second long target: $out"; return 1; }
  id_b=$(printf '%s\n' "$out" | sed -n 's/^would-hold \([^:]*\):.*/\1/p')
  [ -n "$id_b" ] || { fail "expected a hold id for the second long target: $out"; return 1; }
  [ "$id_a" != "$id_b" ] || { fail "long targets with different tails collapsed to $id_a"; return 1; }
  world "$dir" "  ${id_a},done,captain,firstmate,\"answered\""
  cat > "$dir/state/versions-snapshot.json" <<EOF
{"schema":"fm-versions-snapshot.v1","generated":"2026-12-11T00:00:00Z","generated_epoch":1,
 "tools":[{"machine":"PC01","kind":"tool","name":"${long_p}-one","installed":"1.0.0","latest":"1.2.3-build.20261215.extra.long.version","behind":"major","source":"npm"}],
 "runtimes":[],"services":[],"projects":[],"dependencies":[],"dependency_findings":[],"unavailable":[]}
EOF
  out=$(q "$dir" plan) || { fail "plan failed after answered long hold: $out"; return 1; }
  assert_contains "$out" "would-hold ${id_b}:" 'a decided long hold does not suppress a different long target'
  assert_not_contains "$out" "skip ${id_b}:" 'the new long target is not mistaken for the answered one'
  pass "truncated stems and targets keep a disambiguating hash so distinct updates never collide"
}

test_failures_and_edge_cases() {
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
  rm -f "$dir/add-fails"
  touch "$dir/add-already"
  out=$(q "$dir" file 2>&1); rc=$?
  assert_equals '1' "$rc" 'already: true from tasks-axi add fails instead of claiming queued'
  assert_contains "$out" 'failed vu-pc01-gh.v2-107-0: backlog add reported already exists' 'already: true is reported as a failure'
  rm -f "$dir/add-already"

  # Malformed config fails closed: pi (a runtime) becomes a hold instead of an item.
  printf 'not json\n' > "$dir/config/versions-snapshot.json"
  out=$(q "$dir" plan) || { fail "plan failed on malformed config: $out"; return 1; }
  assert_contains "$out" 'would-hold vh-pc01-pi.v1-9-1:' 'malformed config fails closed to holds for runtimes'

  # Long tool name and version truncate cleanly to <=48 stem and <=64 full id.
  cat > "$dir/state/versions-snapshot.json" <<'EOF'
{"schema":"fm-versions-snapshot.v1","generated":"2026-12-11T00:00:00Z","generated_epoch":1,
 "tools":[{"machine":"PC01","kind":"tool","name":"very-long-watched-tool-name-exceeding-forty-eight-characters-easily","installed":"1.0.0","latest":"1.2.3-build.20261214.extra.long.version","behind":"minor","source":"npm"}],
 "runtimes":[],"services":[],"projects":[],"dependencies":[],"dependency_findings":[],"unavailable":[]}
EOF
  out=$(q "$dir" plan) || { fail "plan failed on long id: $out"; return 1; }
  local long_id stem
  long_id=$(printf '%s\n' "$out" | sed -n 's/^would-item \([^:]*\):.*/\1/p')
  stem=${long_id%%.*}
  [ "${#stem}" -le 48 ] || { fail "stem exceeded 48 chars (${#stem}): $stem"; return 1; }
  [ "${#long_id}" -le 64 ] || { fail "id exceeded 64 chars (${#long_id}): $long_id"; return 1; }

  # Empty snapshot prints nothing to queue.
  cat > "$dir/state/versions-snapshot.json" <<'EOF'
{"schema":"fm-versions-snapshot.v1","generated":"2026-12-11T00:00:00Z","generated_epoch":1,
 "tools":[],"runtimes":[],"services":[],"projects":[],"dependencies":[],"dependency_findings":[],"unavailable":[]}
EOF
  out=$(q "$dir" plan) || { fail "empty plan failed: $out"; return 1; }
  assert_equals 'nothing to queue' "$out" 'an empty plan prints nothing to queue'

  rm -f "$dir/state/versions-snapshot.json"
  out=$(q "$dir" plan 2>&1); rc=$?
  assert_equals '1' "$rc" 'a missing snapshot fails'
  assert_contains "$out" 'no versions snapshot' 'a missing snapshot is named'
  out=$("$QUEUE" bogus 2>&1); rc=$?
  assert_equals '2' "$rc" 'an unknown mode is a usage error'
  pass "unreadable backlogs, refused filings, malformed config, truncation, and empty plans are handled"
}

test_real_tasks_and_holds_round_trip() {
  command -v tasks-axi >/dev/null 2>&1 || { skip "tasks-axi not installed"; return 0; }
  local dir="$TMP_ROOT/real-home" other="$TMP_ROOT/other-home" out list_out vs_id vm_id dec="$TMP_ROOT/real-decision.txt"
  mkdir -p "$dir/state" "$dir/config" "$dir/data" "$other/data"
  printf '# Backlog\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  printf '# Backlog\n\n## Queued\n\n## Done\n' > "$other/data/backlog.md"
  cat > "$dir/state/versions-snapshot.json" <<'EOF'
{"schema":"fm-versions-snapshot.v1","generated":"2026-12-11T00:00:00Z","generated_epoch":1,
 "tools":[{"machine":"PC01","kind":"tool","name":"gh","installed":"2.104.0","latest":"2.107.0","behind":"minor","source":"github"}],
 "runtimes":[{"machine":"PC01","kind":"runtime","name":"node","installed":"26.14.0","latest":"26.15.0","behind":"minor"}],
 "services":[],
 "projects":[],
 "dependencies":[{"machine":"PC01","project":"shop","ecosystem":"node","outdated":2,"total":5,"major":1,"security":1}],
 "dependency_findings":[
  {"machine":"PC01","project":"shop","ecosystem":"node","name":"react","installed":"18.0.0","latest":"19.0.0","kind":"major","severity":""},
  {"machine":"PC01","project":"shop","ecosystem":"node","name":"lodash","installed":"","latest":"","kind":"security","severity":"high"}],
 "unavailable":[]}
EOF
  # Point FM_HOME and FM_DATA_OVERRIDE at a decoy home to prove FM_VERSIONS_HOME
  # overrides both and never touches the wrong home.
  out=$(FM_HOME="$other" FM_DATA_OVERRIDE="$other/data" FM_VERSIONS_HOME="$dir" "$QUEUE" file) \
    || { fail "real-tool file failed: $out"; return 1; }
  assert_contains "$out" 'queued vu-pc01-gh.v2-107-0:' 'real tasks-axi queued the tool update'
  assert_contains "$out" 'held vh-pc01-node.v26-15-0:' 'real captain-hold held the runtime update'
  vs_id=$(printf '%s\n' "$out" | sed -n 's/^queued \(vs-shop-node\.f[0-9a-f]\{8\}\):.*/\1/p')
  vm_id=$(printf '%s\n' "$out" | sed -n 's/^held \(vm-shop-node\.f[0-9a-f]\{8\}\):.*/\1/p')
  [ -n "$vs_id" ] || { fail "expected vs-shop-node.f* id in: $out"; return 1; }
  [ -n "$vm_id" ] || { fail "expected vm-shop-node.f* id in: $out"; return 1; }
  assert_not_contains "$(cat "$other/data/backlog.md")" 'vu-pc01-gh' 'decoy home backlog was untouched'

  # Answer both captain holds (closing them done) and mark both work items done.
  printf 'Hold off on upgrading for now.\n' > "$dec"
  FM_HOME="$dir" "$ROOT/bin/fm-captain-hold.sh" answer vh-pc01-node.v26-15-0 --decision-file "$dec" >/dev/null \
    || { fail "could not answer vh hold"; return 1; }
  FM_HOME="$dir" "$ROOT/bin/fm-captain-hold.sh" answer "$vm_id" --decision-file "$dec" >/dev/null \
    || { fail "could not answer vm hold"; return 1; }
  FM_HOME="$dir" "$ROOT/bin/fm-tasks-axi.sh" 'done' vu-pc01-gh.v2-107-0 >/dev/null \
    || { fail "could not close vu item"; return 1; }
  FM_HOME="$dir" "$ROOT/bin/fm-tasks-axi.sh" 'done' "$vs_id" >/dev/null \
    || { fail "could not close vs item"; return 1; }

  # Second sweep with the same snapshot: answered holds are skipped (no failure
  # loop!), while still-present work items recur under -r2 and land in Queued.
  out=$(FM_HOME="$other" FM_DATA_OVERRIDE="$other/data" FM_VERSIONS_HOME="$dir" "$QUEUE" file) \
    || { fail "second real-tool file failed: $out"; return 1; }
  assert_contains "$out" 'skip vh-pc01-node.v26-15-0: already decided (done)' 'answered vh hold is skipped without error'
  assert_contains "$out" "skip ${vm_id}: already decided (done)" 'answered vm hold is skipped without error'
  assert_contains "$out" 'queued vu-pc01-gh.v2-107-0-r2:' 'recurring tool update queues under -r2'
  assert_contains "$out" "queued ${vs_id}-r2:" 'recurring security fix queues under -r2'
  list_out=$(FM_HOME="$dir" "$ROOT/bin/fm-tasks-axi.sh" list --limit 100000)
  assert_contains "$list_out" "${vs_id}-r2,queued," 'recurring security fix is genuinely queued in real backlog'

  # Done retention archives every closed row; the archived answers must still
  # dedupe holds instead of re-asking the captain after the rotation.
  cat > "$dir/.tasks.toml" <<'TOML'
backend = "markdown"

[markdown]
path = "data/backlog.md"
archive = "data/done-archive.md"
done_keep = 0
TOML
  FM_HOME="$dir" "$ROOT/bin/fm-tasks-axi.sh" add archive-trigger "Trigger Done retention" >/dev/null \
    || { fail "could not add archive trigger"; return 1; }
  FM_HOME="$dir" "$ROOT/bin/fm-tasks-axi.sh" 'done' archive-trigger >/dev/null \
    || { fail "could not close archive trigger"; return 1; }
  assert_grep "vh-pc01-node.v26-15-0" "$dir/data/done-archive.md" "the answered hold was not archived"
  list_out=$(FM_HOME="$dir" "$ROOT/bin/fm-tasks-axi.sh" list --limit 100000)
  assert_not_contains "$list_out" "vh-pc01-node.v26-15-0,done," 'the archived hold is no longer listed live'
  out=$(FM_HOME="$other" FM_DATA_OVERRIDE="$other/data" FM_VERSIONS_HOME="$dir" "$QUEUE" file) \
    || { fail "archived-hold file failed: $out"; return 1; }
  assert_contains "$out" 'skip vh-pc01-node.v26-15-0: already decided (done)' 'an archived answered vh hold stays skipped'
  assert_contains "$out" "skip ${vm_id}: already decided (done)" 'an archived answered vm hold stays skipped'

  # A new major dependency finding produces a new vm-* fingerprint and files a new hold.
  jq '.dependency_findings += [{"machine":"PC01","project":"shop","ecosystem":"node","name":"next","installed":"14.0.0","latest":"15.0.0","kind":"major","severity":""}]' \
    "$dir/state/versions-snapshot.json" > "$dir/state/versions-snapshot.json.tmp"
  mv "$dir/state/versions-snapshot.json.tmp" "$dir/state/versions-snapshot.json"
  out=$(FM_HOME="$other" FM_DATA_OVERRIDE="$other/data" FM_VERSIONS_HOME="$dir" "$QUEUE" file) \
    || { fail "third real-tool file failed: $out"; return 1; }
  assert_contains "$out" 'held vm-shop-node.f' 'a changed major-dep finding set files a new hold'
  assert_not_contains "$out" "held ${vm_id}:" 'the new hold uses a new fingerprint id'
  pass "real fm-tasks-axi and fm-captain-hold round-trip respects FM_VERSIONS_HOME, done, and archived states"
}

fm_test_run test_plan_classifies_under_the_safe_updates_rule \
  test_file_queues_holds_and_deduplicates test_long_ids_disambiguate_truncation \
  test_failures_and_edge_cases test_real_tasks_and_holds_round_trip
