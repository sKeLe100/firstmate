#!/usr/bin/env bash
# drive.sh: end-to-end drive of the fleet versions product (the /fleet summary
# line and the '/fleet versions' full report) against one disposable lab.
#
# Each scenario is run the way an end user runs it: the shipped scripts, a lab
# home, and fixture inputs. Artifacts land beside this script.
set -u
EVID=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=${ROOT:-/home/sean_/.no-mistakes/worktrees/4936102b4bcf/01M8WF10W2A9979X1KHB8DRMEE}
COLLECT="$ROOT/bin/fm-versions-collect.sh"
READER="$ROOT/bin/fm-versions-snapshot.sh"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-versions-lab.XXXXXX")
trap 'stop_children; rm -rf -- "$LAB"' EXIT
LOCKHOLD=
DETACHED=
stop_children() {
  [ -z "$LOCKHOLD" ] || kill "$LOCKHOLD" 2>/dev/null
  if [ -n "${DETACHED:-}" ]; then
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
      kill -0 "$DETACHED" 2>/dev/null || return 0
      sleep 1
    done
    kill "$DETACHED" 2>/dev/null
  fi
}
bash "$EVID/lab-world.sh" create "$LAB" >/dev/null
HOME_LAB=$LAB/home
SNAP=$HOME_LAB/state/versions-snapshot.json

run() { bash "$EVID/run-lab.sh" "$LAB" "$@"; }

say() { printf '\n$ %s\n' "$*"; }
show() { "$@" 2>&1; printf '[exit %s]\n' "$?"; }

# --- A. the daily collection ------------------------------------------------
{
  echo "Lab home: \$LAB/home  (disposable)"
  echo "Run: bin/fm-versions-collect.sh run --json   with the PC02 read served by a"
  echo "local ssh stand-in that executes the collector's own remote batch against the"
  echo "fixture PC02 tree, so no real host is touched."
  say "bin/fm-versions-collect.sh run   (FM_VERSIONS_PC02_HOST=pc02lab)"
  run FM_VERSIONS_PC02_HOST=pc02lab "$COLLECT" run
  echo "[exit $?]"
  echo
  echo '--- snapshot shape and counts'
  jq '{schema,generated,generated_epoch,
       counts:{tools:(.tools|length),runtimes:(.runtimes|length),
               services:(.services|length),projects:(.projects|length),
               dependencies:(.dependencies|length),
               dependency_findings:(.dependency_findings|length),
               unavailable:(.unavailable|length)}}' "$SNAP"
  echo
  echo '--- tools and CLIs (installed vs latest, behind, reason)'
  jq -r '.tools[]|[.machine,.name,.installed,.latest,.behind,.security,.reason]|@tsv' "$SNAP" \
    | column -t -s $'\t'
  echo
  echo '--- runtimes: sample of PC01 and PC02 rows'
  jq -r '.runtimes[]|select(.name=="node" or .name=="npm" or .name=="wsl" or .name=="uv")|[.machine,.name,.installed,.latest,.behind,.reason]|@tsv' "$SNAP" \
    | column -t -s $'\t'
  echo
  echo '--- hosted services, including docker:<container> rows and PC02'
  jq -r '.services[]|[.machine,.name,.installed,.latest,.behind,.state,.reason]|@tsv' "$SNAP" \
    | column -t -s $'\t'
  echo
  echo '--- projects: release, unreleased merges, last worked + author, last merged PR'
  jq -r '.projects[]|[.machine,.name,.current_release,.release_date,(.merged_unreleased|tostring),.last_worked,.last_worked_author,(.last_merged_pr_url//"-"),.reason]|@tsv' "$SNAP" \
    | column -t -s $'\t'
  echo
  echo '--- dependencies: one row per ecosystem, including the polyglot project'
  jq -r '.dependencies[]|[.machine,.project,.ecosystem,(.outdated|tostring),(.total|tostring),(.major|tostring),(.security|tostring),.reason]|@tsv' "$SNAP" \
    | column -t -s $'\t'
  echo
  echo '--- named findings (security and major gaps only)'
  jq -r '.dependency_findings[]|[.machine,.project,.ecosystem,.name,(.installed//"-"),(.latest//"-"),.kind,(.severity//"-")]|@tsv' "$SNAP" \
    | column -t -s $'\t'
  echo
  echo '--- unavailable[] on a clean sweep'
  jq -c '.unavailable' "$SNAP"
  echo
  echo '--- every row carries its own read_utc (count of rows without one)'
  jq '[.tools[],.runtimes[],.services[],.projects[],.dependencies[],.dependency_findings[]]
      | map(select(.read_utc == null or .read_utc == "")) | length' "$SNAP"
} > "$EVID/01-collection.txt" 2>&1

# --- B. '/fleet versions' full report ---------------------------------------
{
  say "bin/fm-versions-snapshot.sh     (the /fleet versions full report)"
  show run "$READER"
} > "$EVID/02-fleet-versions-report.txt" 2>&1

# --- C. the /fleet summary line, absence, staleness, usage errors -----------
{
  say "bin/fm-versions-snapshot.sh --summary    (the one line /fleet holds)"
  show run "$READER" --summary
  EP=$(jq -r .generated_epoch "$SNAP")
  echo
  echo '--- three days after the collection: the same line, labelled stale'
  say "FM_VERSIONS_NOW=$((EP + 3*86400)) bin/fm-versions-snapshot.sh --summary"
  show run FM_VERSIONS_NOW=$((EP + 3 * 86400)) "$READER" --summary
  say "FM_VERSIONS_NOW=$((EP + 3*86400)) bin/fm-versions-snapshot.sh | head -2"
  run FM_VERSIONS_NOW=$((EP + 3 * 86400)) "$READER" | head -2
  echo
  echo '--- a home that has never collected: /fleet must say so, not show zeros'
  EMPTY=$LAB/emptyhome
  mkdir -p "$EMPTY/home/state" "$EMPTY/home/config" "$EMPTY/home/data"
  say "bin/fm-versions-snapshot.sh --summary   (no snapshot yet)"
  show bash "$EVID/run-lab.sh" "$EMPTY" -- "$READER" --summary
  say "bin/fm-versions-snapshot.sh"
  show bash "$EVID/run-lab.sh" "$EMPTY" -- "$READER"
  say "bin/fm-versions-collect.sh status"
  show bash "$EVID/run-lab.sh" "$EMPTY" -- "$COLLECT" status
  echo
  echo '--- /fleet stays fast: the summary is a cached read of the snapshot, and'
  echo '    never runs the sweep (three timed summary reads, then one timed sweep)'
  for _ in 1 2 3; do
    /usr/bin/time -p bash "$EVID/run-lab.sh" "$LAB" -- "$READER" --summary >/dev/null 2>"$LAB/t.err"
    grep '^real' "$LAB/t.err"
  done
  /usr/bin/time -p bash "$EVID/run-lab.sh" "$LAB" FM_VERSIONS_PC02_HOST=pc02lab -- \
    "$COLLECT" run >/dev/null 2>"$LAB/t2.err"
  grep '^real' "$LAB/t2.err" | sed 's/^real /real (one full sweep) /' 
  echo
  echo '--- misuse is refused, not silently ignored'
  say "bin/fm-versions-snapshot.sh --section bogus"
  show run "$READER" --section bogus
  say "bin/fm-versions-collect.sh run --jsno     (a typo must not collect silently)"
  run "$COLLECT" run --jsno >"$LAB/typo.out" 2>"$LAB/typo.err"
  echo "[exit $?]  stdout bytes: $(wc -c <"$LAB/typo.out")  first stderr line: $(head -1 "$LAB/typo.err")"
} > "$EVID/03-fleet-summary-and-absence.txt" 2>&1

# --- D. unreadable sources are named, never folded into a zero --------------
BROKEN=$LAB/broken
BH=$BROKEN/home
mkdir -p "$BH/state" "$BH/config" "$BH/data" "$BH/projects" "$BROKEN/bin"
printf '{\n  "projects_dir": "%s/projects",\n' "$BH" > "$BH/config/versions-snapshot.json"
cat > "$BH/config/watched-tools.json" <<'EOF'
{"tools":[{"name":"fakecli","command":"fakecli","version_args":"--version"}]}
EOF
printf -- '- gproj [no-mistakes] - github project\n' > "$BH/data/projects.md"
g=$BH/projects/gproj
mkdir -p "$g"
git -C "$g" init -q
git -C "$g" remote add origin https://github.com/o/r.git
printf 'a\n' > "$g/a.txt"
git -C "$g" add a.txt
GIT_AUTHOR_DATE='2026-01-01T00:00:00Z' GIT_COMMITTER_DATE='2026-01-01T00:00:00Z' \
  git -c user.name=T -c user.email=t@e -C "$g" commit -q -m first
git -C "$g" tag v1.0.0
printf 'b\n' >> "$g/a.txt"
git -C "$g" add a.txt
GIT_AUTHOR_DATE='2026-01-02T00:00:00Z' GIT_COMMITTER_DATE='2026-01-02T00:00:00Z' \
  git -c user.name=T -c user.email=t@e -C "$g" commit -q -m second

{
  echo 'A mistyped config, a mistyped watched-tools entry, no gh binary, and a'
  echo 'missing project clone root must all be named, not reported as a clean zero.'
  say "bin/fm-versions-collect.sh run   (bad config JSON, version_args as a string, gh not installed)"
  bash "$EVID/run-lab.sh" "$BROKEN" "FM_VERSIONS_GH=$BROKEN/bin/missing-gh" -- "$COLLECT" run
  echo "[exit $?]"
  S=$BH/state/versions-snapshot.json
  echo
  echo '--- unavailable[]'
  jq -r '.unavailable[]|[.machine,.source,.reason]|@tsv' "$S" | column -t -s $'\t'
  echo
  echo '--- the project row states why its merged PR was not read'
  jq -r '.projects[]|[.name,.current_release,.last_merged_pr_url,.reason]|@tsv' "$S" | column -t -s $'\t'
  echo
  echo '--- tools: the unreadable registry leaves no invented row'
  jq -c '.tools' "$S"
  echo
  echo '--- the sweep still produced the built-in runtime/service rows'
  jq -r '[.runtimes[]|select(.machine=="PC01")]|length' "$S" | sed 's/^/PC01 runtime rows: /'
  echo
  echo '--- a watched-tools registry and project clone root that do not exist'
  say "bin/fm-versions-collect.sh run   (FM_VERSIONS_WATCHED_TOOLS and FM_VERSIONS_PROJECTS_DIR absent)"
  bash "$EVID/run-lab.sh" "$BROKEN" "FM_VERSIONS_WATCHED_TOOLS=$BH/config/absent.json" \
    "FM_VERSIONS_PROJECTS_DIR=$BH/nope" -- "$COLLECT" run
  echo "[exit $?]"
  echo
  echo '--- unavailable[] and how the report renders it'
  jq -r '.unavailable[]|[.machine,.source,.reason]|@tsv' "$S" | column -t -s $'\t'
  say "bin/fm-versions-snapshot.sh --section unavailable"
  bash "$EVID/run-lab.sh" "$BROKEN" -- "$READER" --section unavailable
  echo
  echo '--- the dependencies section is empty because the clone root is absent,'
  echo '    and the section says so instead of printing an invented dash row'
  jq -c '.dependencies' "$S"
  echo
  echo '--- the registered project whose clone is under the absent root is still'
  echo '    named, with the reason its data is missing'
  jq -r '.projects[]|[.name,(.current_release//"-"),.reason]|@tsv' "$S" | column -t -s $'\t' 
} > "$EVID/04-unreadable-sources.txt" 2>&1

# --- E. the daily schedule, the interval gate, and single flight ------------
{
  echo 'The daily check is armed once, gated on the interval, and single-flight.'
  say "bin/fm-versions-collect.sh status"
  show run "$COLLECT" status
  echo
  GEN_BEFORE=$(jq -r .generated "$SNAP")
  echo "fresh snapshot generated: $GEN_BEFORE"
  say "bin/fm-versions-collect.sh start          (snapshot is fresh: the interval gate must skip it)"
  run "$COLLECT" start >"$LAB/gate.out" 2>"$LAB/gate.err"
  echo "[exit $?]  stdout bytes: $(wc -c <"$LAB/gate.out")  stderr bytes: $(wc -c <"$LAB/gate.err")"
  echo "snapshot generated after start: $(jq -r .generated "$SNAP")"
  echo
  echo '--- a live owner holds the run lock, so --force must still not collect'
  mkdir -p "$HOME_LAB/state/.versions-snapshot.lock.d"
  sleep 60 &
  LOCKHOLD=$!
  printf '%s\n' "$LOCKHOLD" > "$HOME_LAB/state/.versions-snapshot.lock.d/pid"
  echo "lock owner pid: $LOCKHOLD"
  say "bin/fm-versions-collect.sh start --force  (live owner: single-flight wins over --force)"
  run FM_VERSIONS_INTERVAL=0 "$COLLECT" start --force >"$LAB/force.out" 2>"$LAB/force.err"
  echo "[exit $?]  stdout bytes: $(wc -c <"$LAB/force.out")  stderr bytes: $(wc -c <"$LAB/force.err")"
  echo "lock pid after start --force: $(cat "$HOME_LAB/state/.versions-snapshot.lock.d/pid")"
  echo "snapshot generated after start --force: $(jq -r .generated "$SNAP")"
  kill "$LOCKHOLD" 2>/dev/null
  LOCKHOLD=
  rm -rf "$HOME_LAB/state/.versions-snapshot.lock.d"
  echo
  echo '--- a stale snapshot with --force does collect'
  EP=$(jq -r .generated_epoch "$SNAP")
  say "bin/fm-versions-collect.sh start --force   (snapshot is a day and a half old)"
  run FM_VERSIONS_NOW=$((EP + 129600)) "$COLLECT" start --force >"$LAB/forced.out" 2>"$LAB/forced.err"
  echo "[exit $?]  detached pid: $(cat "$LAB/forced.out")  stderr: $(cat "$LAB/forced.err")"
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
    [ "$(jq -r .generated "$SNAP")" = "$GEN_BEFORE" ] || break
    sleep 1
  done
  echo "snapshot generated after start --force: $(jq -r .generated "$SNAP")"
  DETACHED=$(cat "$LAB/forced.out")
  echo
  echo '--- arm writes and registers the check shim; the shim then runs the gate'
  say "bin/fm-versions-collect.sh arm"
  show run "$COLLECT" arm
  ls -l "$HOME_LAB/state/versions.check.sh" "$HOME_LAB/state/versions.check-trust" 2>&1
  say "state/versions.check.sh                (what the watcher dispatches)"
  show "$HOME_LAB/state/versions.check.sh"
  echo
  echo '--- a state directory that cannot be written refuses with a diagnostic'
  RO=$LAB/ro
  mkdir -p "$RO/state"
  chmod 0500 "$RO/state"
  say "bin/fm-versions-collect.sh run          (state dir not writable)"
  show run "FM_VERSIONS_STATE_DIR=$RO/state" "$COLLECT" run
  chmod 0700 "$RO/state"
  echo
  echo '--- disarm stops the schedule and removes the snapshot record'
  say "bin/fm-versions-collect.sh disarm"
  show run "$COLLECT" disarm
  ls "$HOME_LAB/state" 2>&1
  say "bin/fm-versions-snapshot.sh --summary   (after disarm)"
  show run "$READER" --summary
} > "$EVID/05-schedule-and-single-flight.txt" 2>&1

# --- F. an unreachable PC02 is named, never a silent zero -------------------
mkdir -p "$LAB/failbin"
cat > "$LAB/failbin/ssh" <<'EOF'
#!/usr/bin/env bash
echo 'ssh: connect to host pc02lab port 22: Network is unreachable' >&2
exit 255
EOF
chmod +x "$LAB/failbin/ssh"
{
  echo 'The PC02 half of the sweep comes from one ssh batch; when that read fails the'
  echo 'snapshot names it and reports no PC02 rows rather than zeros.'
  say "bin/fm-versions-collect.sh run   (FM_VERSIONS_PC02_HOST=pc02lab, ssh fails with 255)"
  bash "$EVID/run-lab.sh" "$LAB" "FM_VERSIONS_PC02_HOST=pc02lab" \
    "FM_VERSIONS_SSH=$LAB/failbin/ssh" -- "$COLLECT" run
  echo "[exit $?]"
  echo
  echo '--- unavailable[]'
  jq -r '.unavailable[]|[.machine,.source,.reason]|@tsv' "$SNAP" | column -t -s $'\t'
  echo
  echo '--- rows per machine (PC02 must be absent, not zeroed)'
  jq -r '[.tools[],.runtimes[],.services[],.projects[],.dependencies[]]|group_by(.machine)[]|"\(.[0].machine): \(length) rows"' "$SNAP"
  echo
  echo '--- the summary line counts the unreadable source'
  say "bin/fm-versions-snapshot.sh --summary"
  show run "$READER" --summary
  say "bin/fm-versions-snapshot.sh --section unavailable"
  run "$READER" --section unavailable
} > "$EVID/06-pc02-unreachable.txt" 2>&1

stop_children
echo "artifacts written to $EVID"
ls -l "$EVID"/*.txt
