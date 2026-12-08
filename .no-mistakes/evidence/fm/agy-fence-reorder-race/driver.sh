#!/usr/bin/env bash
# Live driver for the agy session-start fence-ordering change.
#
# Each scenario runs one long-lived agy-named process (a real bash binary copied
# to the name `agy`, which is how the session-lock ancestry check identifies the
# harness) that interprets a scenario script. Every hook invocation is a child of
# that process, so the home's lock owner pid is stable across /clear, a re-fire
# and both Stop hooks - exactly as one agy process serves a whole session.
#
# The hooks themselves are the literal commands from the tracked
# .agents/hooks.json, run against a disposable marked lab home built from this
# worktree's bin/.
set -u
ROOT=${ROOT:?worktree}
EVID=${EVID:?evidence dir}
AGY=/tmp/agylab/bin/agy
mkdir -p "$EVID"
FAILS=0
LABS=()

mk_lab() {  # <name> -> prints lab dir
  local lab
  lab=$(mktemp -d "/tmp/fm-lab-$1.XXXXXX") || return 1
  "$ROOT/bin/fm-lab-home.sh" create "$lab" >/dev/null || return 1
  cp -R "$ROOT/bin" "$lab/bin" || return 1
  mkdir -p "$lab/docs" "$lab/.agents" "$lab/run" "$lab/payloads"
  cp -R "$ROOT/docs/supervision-protocols" "$lab/docs/supervision-protocols" || return 1
  cp "$ROOT/.agents/hooks.json" "$lab/.agents/hooks.json" || return 1
  : > "$lab/AGENTS.md"
  git init -q -b main "$lab" >/dev/null 2>&1
  git -C "$lab" commit -q --allow-empty -m init >/dev/null 2>&1
  LABS+=("$lab")
  printf '%s\n' "$lab"
}

# run_in_agy <lab> <script-file>: the whole scenario inside one agy process
run_in_agy() {
  local lab=$1 script=$2
  ( cd "$lab" || exit 1
    exec env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE \
      -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE \
      -u FM_PROJECTS_OVERRIDE -u FM_BACKEND \
      FM_HOME="$lab" LAB="$lab" "$AGY" "$script" ) \
    > "$lab/run/scenario.out" 2> "$lab/run/scenario.err"
}

# Payload writers (only the fields the hook and guard actually read).
session_payload() {  # <lab> <name> <conversation-id> <source>
  printf '{"sessionId":"agy-session-1","conversationId":"%s","workspacePaths":["%s"],"source":"%s","transcriptPath":"%s/brain/%s/transcript.jsonl"}\n' \
    "$3" "$1" "$4" "$1" "$3" > "$1/payloads/$2.json"
}
stop_payload() {  # <lab> <name> <conversation-id>
  printf '{"conversationId":"%s","transcriptPath":"%s/brain/%s/.system_generated/logs/transcript.jsonl","executionNum":2,"terminationReason":"NO_TOOL_CALL"}\n' \
    "$3" "$1" "$3" > "$1/payloads/$2.json"
}

# The shared in-process step helper used by every scenario script.
STEP_LIB='
step() {  # <name> <payload-name> <hook|stop>
  local name=$1 payload=$2 kind=$3
  case "$kind" in
    hook) ./bin/fm-sessionstart-agy.sh < "$LAB/payloads/$payload.json" \
            > "$LAB/run/$name.out" 2> "$LAB/run/$name.err" ;;
    stop) FM_AGY_PARK_TIMEOUT=3 ./bin/fm-turnend-guard-agy.sh < "$LAB/payloads/$payload.json" \
            > "$LAB/run/$name.out" 2> "$LAB/run/$name.err" ;;
  esac
  echo $? > "$LAB/run/$name.rc"
  if [ -f "$LAB/state/.agy-active-conversation" ]; then
    cat "$LAB/state/.agy-active-conversation" > "$LAB/run/$name.fence"
  else
    : > "$LAB/run/$name.fence"
  fi
  ls -A "$LAB/state" > "$LAB/run/$name.state" 2>/dev/null || true
}
echo $$ > "$LAB/owner_pid"
'

fence() { cat "$1/run/$2.fence" 2>/dev/null; }
rc_of() { cat "$1/run/$2.rc" 2>/dev/null; }
out_of() { cat "$1/run/$2.out" 2>/dev/null; }
err_of() { cat "$1/run/$2.err" 2>/dev/null; }
digest_present() { jq -e '.injectSteps[0].systemMessage.systemMessage | length > 0' "$1/run/$2.out" >/dev/null 2>&1; }
has_marker() { grep -qx "$1" "$2/run/$3.state" 2>/dev/null; }

check() { if [ "$1" = ok ]; then printf 'PASS %s\n' "$2"; else printf 'FAIL %s\n' "$2"; FAILS=$((FAILS+1)); fi; }
assert_eq() { if [ "$1" = "$2" ]; then check ok "$3"; else check bad "$3 (expected [$1] got [$2])"; fi; }

cleanup_labs() { local l; for l in "${LABS[@]:-}"; do [ -n "$l" ] && rm -rf "$l"; done; }
trap cleanup_labs EXIT INT TERM

# ---------------------------------------------------------------- scenario 1
scenario_core() {
  local lab owner evd="$EVID/01-core-fence-after-clear" c_old c_new
  mkdir -p "$evd"
  lab=$(mk_lab core) || { check bad "lab create"; return; }
  c_old=4f1c0a11-1111-4aaa-8bbb-000000000001
  c_new=4f1c0a11-1111-4aaa-8bbb-000000000002
  session_payload "$lab" c-old-open "$c_old" new
  session_payload "$lab" c-new-clear "$c_new" clear
  session_payload "$lab" c-new-refire "$c_new" new
  session_payload "$lab" c-old-refire "$c_old" new
  stop_payload "$lab" c-old-stop "$c_old"
  stop_payload "$lab" c-new-stop "$c_new"

  cat > "$lab/scenario.sh" <<SH
#!/usr/bin/env bash
set -u
$STEP_LIB
step old-open   c-old-open   hook
step new-clear  c-new-clear  hook
step new-refire c-new-refire hook
step old-refire c-old-refire hook
step old-stop   c-old-stop   stop
step new-stop   c-new-stop   stop
SH
  run_in_agy "$lab" "$lab/scenario.sh"
  owner=$(cat "$lab/owner_pid" 2>/dev/null)

  digest_present "$lab" old-open && check ok "c-old's first open delivered the digest" || check bad "c-old's first open delivered the digest"
  assert_eq "$owner $c_old" "$(fence "$lab" old-open)" "first open fences its own conversation"
  digest_present "$lab" new-clear && check ok "/clear open delivered the digest" || check bad "/clear open delivered the digest"
  assert_eq "$owner $c_new" "$(fence "$lab" new-clear)" "/clear conversation took the fence"
  digest_present "$lab" new-refire && check ok "the /clear conversation's re-fire delivered the digest" || check bad "the /clear conversation's re-fire delivered the digest"
  assert_eq "$owner $c_new" "$(fence "$lab" new-refire)" "the /clear conversation still owns the fence after its re-fire"
  digest_present "$lab" old-refire && check ok "the older re-fire still delivered its digest (refusal is not silence)" || check bad "the older re-fire still delivered its digest"
  assert_eq "$owner $c_new" "$(fence "$lab" old-refire)" "the older un-retired conversation did NOT reclaim the fence"
  assert_eq "$c_old" "$(sed -n '1p' "$lab/state/.agy-conversation-order.$owner" 2>/dev/null)" "ordering record lists the older conversation first"
  assert_eq "$c_new" "$(sed -n '2p' "$lab/state/.agy-conversation-order.$owner" 2>/dev/null)" "ordering record lists the newest conversation last"
  case "$(out_of "$lab" old-stop)" in *"FIRSTMATE CONVERSATION RETIRED"*) check ok "the older conversation's Stop was retired with the one notice" ;; *) check bad "the older conversation's Stop was retired with the one notice (got: $(out_of "$lab" old-stop))" ;; esac
  has_marker ".agy-retired-conversation.$c_old" "$lab" old-stop && check ok "the older conversation got its retirement marker" || check bad "the older conversation got its retirement marker"
  has_marker ".agy-retired-conversation.$c_new" "$lab" new-stop && check bad "the newest conversation was NOT retired" || check ok "the newest conversation was NOT retired"
  case "$(out_of "$lab" new-stop)" in *"FIRSTMATE CONVERSATION RETIRED"*) check bad "the newest conversation's Stop is not a retirement (got: $(out_of "$lab" new-stop))" ;; *) check ok "the newest conversation's Stop is not a retirement" ;; esac

  {
    echo "# core fence-after-clear scenario (live lab: $lab, harness pid $owner)"
    echo "## SessionStart command driven (from .agents/hooks.json):"
    jq -r '.firstmate.SessionStart[0].command' "$lab/.agents/hooks.json"
    echo "## fence after c-old open:          $(fence "$lab" old-open)"
    echo "## fence after /clear opens c-new:  $(fence "$lab" new-clear)"
    echo "## fence after c-new re-fires:      $(fence "$lab" new-refire)"
    echo "## fence after c-old re-fires:      $(fence "$lab" old-refire)"
    echo "## c-old re-fire still delivered a digest: $(digest_present "$lab" old-refire && echo yes || echo no)"
    echo "## ordering record state/.agy-conversation-order.$owner"
    cat "$lab/state/.agy-conversation-order.$owner" 2>/dev/null
    echo "## c-old Stop hook stdout: $(out_of "$lab" old-stop)"
    echo "## c-new Stop hook stdout: $(out_of "$lab" new-stop)"
    echo "## retirement markers: $(grep retired "$lab/run/new-stop.state" | tr '\n' ' ')"
    echo "## c-old re-fire hook output (digest injected):"
    head -c 300 "$lab/run/old-refire.out"; echo
  } > "$evd/core.txt"
  cp "$lab/run/old-refire.out" "$evd/old-refire-output.json" 2>/dev/null
  cp "$lab/run/old-stop.out" "$evd/old-stop-output.json" 2>/dev/null
  [ "${KEEP:-0}" = 1 ] || rm -rf "$lab"
  echo "lab handled: $lab"
}

# ---------------------------------------------------------------- scenario 2
scenario_resumed() {
  local lab owner evd="$EVID/02-resumed-cannot-reclaim" c_old c_res c_new
  mkdir -p "$evd"
  lab=$(mk_lab resumed) || return
  c_old=5a2d0b22-1111-4aaa-8bbb-000000000001
  c_res=5a2d0b22-1111-4aaa-8bbb-000000000003
  c_new=5a2d0b22-1111-4aaa-8bbb-000000000002
  session_payload "$lab" c-old-open "$c_old" new
  session_payload "$lab" c-res-resume "$c_res" resume
  session_payload "$lab" c-new-clear "$c_new" clear
  session_payload "$lab" c-res-refire "$c_res" new
  cat > "$lab/scenario.sh" <<SH
#!/usr/bin/env bash
set -u
$STEP_LIB
step old-open   c-old-open   hook
step res-resume c-res-resume hook
step new-clear  c-new-clear  hook
step res-refire c-res-refire hook
SH
  run_in_agy "$lab" "$lab/scenario.sh"
  owner=$(cat "$lab/owner_pid")
  digest_present "$lab" res-refire && check ok "the resumed conversation's re-fire delivered its digest" || check bad "the resumed conversation's re-fire delivered its digest"
  assert_eq "$owner $c_old" "$(fence "$lab" res-resume)" "a resumed open does not take the fence"
  assert_eq "$owner $c_new" "$(fence "$lab" res-refire)" "the resumed conversation did NOT reclaim the fence after /clear"
  {
    echo "# resumed conversation scenario (live lab: $lab)"
    echo "## fence after c-res resume:                  $(fence "$lab" res-resume)"
    echo "## fence after /clear c-new then c-res re-fire: $(fence "$lab" res-refire)"
    echo "## ordering record:"; cat "$lab/state/.agy-conversation-order.$owner"
    echo "## c-res re-fire output:"; head -c 300 "$lab/run/res-refire.out"; echo
  } > "$evd/resumed.txt"
  [ "${KEEP:-0}" = 1 ] || rm -rf "$lab"; echo "lab handled: $lab"
}

# ---------------------------------------------------------------- scenario 3
scenario_lock_contended() {
  local lab owner evd="$EVID/03-contended-ordering-lock" c_busy holder i=0
  mkdir -p "$evd"
  lab=$(mk_lab contended) || return
  c_busy=6b3e1c33-1111-4aaa-8bbb-000000000001
  session_payload "$lab" c-busy-open "$c_busy" new
  # A live holder of the real ordering lock, held across the whole open.
  env FM_HOME="$lab" bash -c '
    . "$FM_HOME/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$FM_HOME/state/.agy-conversation.lock" || exit 1
    : > "$FM_HOME/state/lock-held"
    sleep 120
  ' >/dev/null 2>&1 &
  holder=$!
  while [ ! -e "$lab/state/lock-held" ]; do sleep 0.1; i=$((i+1)); [ "$i" -lt 300 ] || { check bad "ordering-lock holder started"; break; }; done
  [ -e "$lab/state/lock-held" ] && check ok "the ordering lock is held by a live holder (pid $holder)"
  cat > "$lab/scenario.sh" <<SH
#!/usr/bin/env bash
set -u
$STEP_LIB
step busy-open c-busy-open hook
SH
  run_in_agy "$lab" "$lab/scenario.sh"
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
  owner=$(cat "$lab/owner_pid")
  assert_eq 0 "$(rc_of "$lab" busy-open)" "the hook exits 0 while the ordering lock is contended"
  digest_present "$lab" busy-open && check ok "the digest was still delivered under contention" || check bad "the digest was still delivered under contention"
  assert_eq "$owner $c_busy" "$(fence "$lab" busy-open)" "the fence was still written under contention (unlocked fallback)"
  assert_eq "" "$(err_of "$lab" busy-open)" "the hook wrote nothing to stderr under contention"
  {
    echo "# contended ordering lock scenario (live lab: $lab; lock held by live pid $holder)"
    echo "## hook exit: $(rc_of "$lab" busy-open) ; stderr: '$(err_of "$lab" busy-open)'"
    echo "## fence: $(fence "$lab" busy-open)"
    echo "## hook stdout (digest injected):"; head -c 300 "$lab/run/busy-open.out"; echo
  } > "$evd/contended.txt"
  [ "${KEEP:-0}" = 1 ] || rm -rf "$lab"; echo "lab handled: $lab"
}

# ---------------------------------------------------------------- scenario 4
scenario_failed_write() {
  local lab owner evd="$EVID/04-failed-fence-write" c_old c_new
  mkdir -p "$evd"
  lab=$(mk_lab failedwrite) || return
  c_old=7c4f2d44-1111-4aaa-8bbb-000000000001
  c_new=7c4f2d44-1111-4aaa-8bbb-000000000002
  session_payload "$lab" c-old-open "$c_old" new
  session_payload "$lab" c-new-clear "$c_new" clear
  session_payload "$lab" c-old-refire "$c_old" new
  # A wrapper whose pid the hook reuses (exec keeps the pid), so the hook's own
  # fence temp path is an unusable directory for exactly this one open.
  cat > "$lab/bin/fence-write-fails.sh" <<'SH'
#!/usr/bin/env bash
mkdir -p "$FM_HOME/state/.agy-active-conversation.tmp.$$" 2>/dev/null
exec "$FM_HOME/bin/fm-sessionstart-agy.sh"
SH
  chmod +x "$lab/bin/fence-write-fails.sh"
  cat > "$lab/scenario.sh" <<SH
#!/usr/bin/env bash
set -u
$STEP_LIB
step old-open c-old-open hook
./bin/fence-write-fails.sh < "\$LAB/payloads/c-new-clear.json" \\
  > "\$LAB/run/blocked-open.out" 2> "\$LAB/run/blocked-open.err"
echo \$? > "\$LAB/run/blocked-open.rc"
cat "\$LAB/state/.agy-active-conversation" > "\$LAB/run/blocked-open.fence" 2>/dev/null
rm -rf "\$LAB/state/.agy-active-conversation.tmp."*
step old-refire c-old-refire hook
step retry-open c-new-clear hook
SH
  run_in_agy "$lab" "$lab/scenario.sh"
  owner=$(cat "$lab/owner_pid")
  assert_eq "$owner $c_old" "$(fence "$lab" blocked-open)" "the injected fence write failure left the previous fence in place"
  assert_eq "$owner $c_old" "$(fence "$lab" old-refire)" "the older conversation's re-fire kept the fence after the failed write"
  assert_eq "$owner $c_new" "$(fence "$lab" retry-open)" "the conversation whose fence write failed still took the fence on its next open"
  {
    echo "# failed fence write scenario (live lab: $lab)"
    echo "## fence after the failed write:      $(fence "$lab" blocked-open)"
    echo "## fence after the older re-fire:     $(fence "$lab" old-refire)"
    echo "## fence after the newest retried open: $(fence "$lab" retry-open)"
    echo "## ordering record:"; cat "$lab/state/.agy-conversation-order.$owner" 2>/dev/null
  } > "$evd/failed-write.txt"
  [ "${KEEP:-0}" = 1 ] || rm -rf "$lab"; echo "lab handled: $lab"
}

# ---------------------------------------------------------------- scenario 5
scenario_quiet_contract() {
  local lab evd="$EVID/05-hook-output-contract"
  mkdir -p "$evd"
  lab=$(mk_lab contract) || return
  session_payload "$lab" first-open 8d5a3e55-1111-4aaa-8bbb-000000000001 new
  printf '{"sessionId":"s","conversationId":"bad id/../x","workspacePaths":["%s"],"source":"new"}\n' "$lab" > "$lab/payloads/bad-id.json"
  cat > "$lab/scenario.sh" <<SH
#!/usr/bin/env bash
set -u
$STEP_LIB
step first-open first-open hook
rm -f "\$LAB/state/.agy-active-conversation"
step bad-id bad-id hook
SH
  run_in_agy "$lab" "$lab/scenario.sh"
  assert_eq 0 "$(rc_of "$lab" first-open)" "first session start on a fresh home exits 0"
  digest_present "$lab" first-open && check ok "first session start prints valid digest JSON" || check bad "first session start prints valid digest JSON"
  assert_eq "" "$(err_of "$lab" first-open)" "first session start writes nothing to stderr"
  assert_eq 0 "$(rc_of "$lab" bad-id)" "a malformed conversation id still exits 0"
  assert_eq "" "$(err_of "$lab" bad-id)" "a malformed conversation id writes nothing to stderr"
  assert_eq "" "$(fence "$lab" bad-id)" "a malformed conversation id never writes the fence"
  {
    echo "# fresh-home hook output contract (live lab: $lab)"
    echo "## first open: exit $(rc_of "$lab" first-open), stderr bytes $(err_of "$lab" first-open | wc -c), fence '$(cat "$lab/run/first-open.fence")'"
    echo "## malformed-id open: exit $(rc_of "$lab" bad-id), stderr bytes $(err_of "$lab" bad-id | wc -c), fence '$(fence "$lab" bad-id)'"
    echo "## stdout (digest injected):"; head -c 200 "$lab/run/first-open.out"; echo
  } > "$evd/contract.txt"
  [ "${KEEP:-0}" = 1 ] || rm -rf "$lab"; echo "lab handled: $lab"
}

# ---------------------------------------------------------------- scenario 6
scenario_foreign() {
  local lab owner evd="$EVID/06-foreign-session-refused" c_owner c_foreign i=0
  mkdir -p "$evd"
  lab=$(mk_lab foreign) || return
  c_owner=9e6b4f66-1111-4aaa-8bbb-000000000001
  c_foreign=9e6b4f66-1111-4aaa-8bbb-000000000009
  session_payload "$lab" owner-open "$c_owner" new
  session_payload "$lab" foreign-open "$c_foreign" new
  # The owner session holds the fence and stays alive; a second, genuinely
  # separate agy process (not in the owner's ancestry) opens on the same home.
  cat > "$lab/scenario.sh" <<SH
#!/usr/bin/env bash
set -u
$STEP_LIB
step owner-open owner-open hook
: > "\$LAB/owner-ready"
while [ ! -e "\$LAB/foreign-done" ]; do sleep 0.2; done
cat "\$LAB/state/.agy-active-conversation" > "\$LAB/run/after-foreign.fence" 2>/dev/null
ls -A "\$LAB/state" > "\$LAB/run/after-foreign.state"
SH
  run_in_agy "$lab" "$lab/scenario.sh" &
  local owner_pid=$!
  while [ ! -e "$lab/owner-ready" ]; do sleep 0.2; i=$((i+1)); [ "$i" -lt 600 ] || { check bad "owner session reached its fence"; break; }; done
  owner=$(cat "$lab/owner_pid" 2>/dev/null)
  ( cd "$lab" && exec env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS \
      FM_HOME="$lab" "$AGY" -c "./bin/fm-sessionstart-agy.sh < '$lab/payloads/foreign-open.json'" ) \
      > "$lab/run/foreign-open.out" 2> "$lab/run/foreign-open.err"
  echo $? > "$lab/run/foreign-open.rc"
  cp "$lab/state/.agy-active-conversation" "$lab/run/foreign-open.fence" 2>/dev/null
  : > "$lab/foreign-done"
  wait "$owner_pid" 2>/dev/null
  assert_eq "$owner $c_owner" "$(fence "$lab" owner-open)" "the owner's open established the fence"
  assert_eq "$owner $c_owner" "$(fence "$lab" foreign-open)" "a foreign agy session that does not own the home lock never overwrites the fence"
  assert_eq "$owner $c_owner" "$(fence "$lab" after-foreign)" "the fence still names the owner after the foreign session's open"
  assert_eq 0 "$(rc_of "$lab" foreign-open)" "the foreign session's open still exits 0"
  {
    echo "# foreign session scenario (live lab: $lab)"
    echo "## owner lock pid: $owner ; fence after the owner's open: $(fence "$lab" owner-open)"
    echo "## fence after the foreign agy session's open:          $(fence "$lab" foreign-open)"
    echo "## fence when the owner session resumed:                $(fence "$lab" after-foreign)"
    echo "## foreign open exit: $(rc_of "$lab" foreign-open)"
    echo "## ordering records present:"; ls -A "$lab/state" | grep agy
  } > "$evd/foreign.txt"
  [ "${KEEP:-0}" = 1 ] || rm -rf "$lab"; echo "lab handled: $lab"
}

# ------------------------------------------------------- regression (base side)
scenario_base_repro() {
  local lab owner evd="$EVID/07-base-reproduces-defect" c_old c_new
  mkdir -p "$evd"
  lab=$(mk_lab baserepro) || return
  c_old=4f1c0a11-1111-4aaa-8bbb-000000000001
  c_new=4f1c0a11-1111-4aaa-8bbb-000000000002
  git -C "$ROOT" show ed3dcf287ee16c5debd0b23f1c72352524ce0702:bin/fm-sessionstart-agy.sh > "$lab/bin/fm-sessionstart-agy.sh"
  chmod +x "$lab/bin/fm-sessionstart-agy.sh"
  session_payload "$lab" c-old-open "$c_old" new
  session_payload "$lab" c-new-clear "$c_new" clear
  session_payload "$lab" c-new-refire "$c_new" new
  session_payload "$lab" c-old-refire "$c_old" new
  cat > "$lab/scenario.sh" <<SH
#!/usr/bin/env bash
set -u
$STEP_LIB
step old-open   c-old-open   hook
step new-clear  c-new-clear  hook
step new-refire c-new-refire hook
step old-refire c-old-refire hook
SH
  run_in_agy "$lab" "$lab/scenario.sh"
  owner=$(cat "$lab/owner_pid")
  assert_eq "$owner $c_new" "$(fence "$lab" new-clear)" "BASE: the /clear conversation takes the fence"
  assert_eq "$owner $c_old" "$(fence "$lab" old-refire)" "BASE reproduces the R3-1 defect: the older un-retired conversation reclaims the fence"
  {
    echo "# base-commit reproduction of the R3-1 defect (live lab: $lab)"
    echo "## hook used: git show ed3dcf287ee16c5debd0b23f1c72352524ce0702:bin/fm-sessionstart-agy.sh"
    echo "## fence after /clear opens c-new: $(fence "$lab" new-clear)"
    echo "## fence after c-old re-fires:     $(fence "$lab" old-refire)   <- c-old: the older conversation reclaimed it"
  } > "$evd/base-repro.txt"
  [ "${KEEP:-0}" = 1 ] || rm -rf "$lab"; echo "lab handled: $lab"
}

"$@"
echo "TOTAL_FAILURES=$FAILS"
