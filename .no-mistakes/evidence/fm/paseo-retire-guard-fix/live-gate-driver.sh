#!/usr/bin/env bash
# Live validation driver for the Paseo workspace-retirement guard.
# Runs the REAL adapter dispatch (bin/fm-backend.sh -> fm_backend_kill paseo)
# against a disposable, stateful local emulator of the documented Paseo CLI.
set -u

WORKTREE="{run-worktree}"
EVID="~/.no-mistakes/evidence/01MA6GM9F90S9T4E80GANYKS95"
EMU="$EVID/paseo-emulator.sh"
OUT="$EVID/live-transcript.txt"
TARGET="tttttttt-1111-2222-3333-444444444444:wks_ff"

FIXDIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-paseo-fixtures.XXXXXX")
trap 'rm -rf "$FIXDIR"' EXIT

: >"$OUT"
{
  echo "Paseo workspace-retirement guard live validation"
  echo "date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "host: $(uname -srm)"
  echo "worktree: $WORKTREE"
  echo "head: $(git -C "$WORKTREE" rev-parse HEAD)"
  echo "paseo on PATH: $(command -v paseo 2>/dev/null || echo '<absent>')"
  echo "paseo bundle: $(ls /Applications/Paseo.app/Contents/Resources/bin/paseo 2>/dev/null || echo '<absent: macOS-only app, host is Linux>')"
  echo "surface: real bin/fm-backend.sh dispatch -> bin/backends/paseo.sh -> local stateful Paseo CLI emulator"
  echo "target: $TARGET"
  echo
} >>"$OUT"

write_fixture() { # <name> <json>
  printf '%s\n' "$2" >"$FIXDIR/$1.json"
}

write_fixture retire_agents_elsewhere '{
  "workspaces":[
    {"workspaceId":"wks_ff","name":"firstmate","cwd":"@DEMO@"},
    {"workspaceId":"wks_other","name":"firstmate","cwd":"/tmp/other-project"}
  ],
  "archived":[],
  "terminals":[{"id":"tttttttt-1111-2222-3333-444444444444","workspaceId":"wks_ff","name":"fm-home-task"}],
  "agents":[{"id":"a1","workspaceId":"wks_other","cwd":"/tmp/unrelated"}],
  "projects":[{"projectId":"prj_demo","name":"demo","path":"@DEMO@"}]
}'

write_fixture hold_agent_other_cwd '{
  "workspaces":[
    {"workspaceId":"wks_ff","name":"firstmate","cwd":"@DEMO@"},
    {"workspaceId":"wks_other","name":"firstmate","cwd":"/tmp/other-project"}
  ],
  "archived":[],
  "terminals":[{"id":"tttttttt-1111-2222-3333-444444444444","workspaceId":"wks_ff","name":"fm-home-task"}],
  "agents":[{"id":"a1","workspaceId":"wks_ff","cwd":"@DEMO@/nested"}],
  "projects":[{"projectId":"prj_demo","name":"demo","path":"@DEMO@"}]
}'

write_fixture hold_agent_unproven '{
  "workspaces":[{"workspaceId":"wks_ff","name":"firstmate","cwd":"@DEMO@"}],
  "archived":[],
  "terminals":[{"id":"tttttttt-1111-2222-3333-444444444444","workspaceId":"wks_ff","name":"fm-home-task"}],
  "agents":[
    {"id":"a1","cwd":"/tmp/unrelated"},
    {"id":"a2","workspaceId":"","cwd":"/tmp/unrelated2"}
  ],
  "projects":[{"projectId":"prj_demo","name":"demo","path":"@DEMO@"}]
}'

write_fixture hold_agent_workspace_folder '{
  "workspaces":[
    {"workspaceId":"wks_ff","name":"firstmate","cwd":"@DEMO@"},
    {"workspaceId":"wks_other","name":"firstmate","cwd":"/tmp/other-project"}
  ],
  "archived":[],
  "terminals":[{"id":"tttttttt-1111-2222-3333-444444444444","workspaceId":"wks_ff","name":"fm-home-task"}],
  "agents":[
    {"id":"a1","workspaceId":"wks_other","cwd":"@DEMO@"},
    {"id":"a2","workspaceId":"wks_other","cwd":"~/projects/demo"}
  ],
  "projects":[{"projectId":"prj_demo","name":"demo","path":"@DEMO@"}]
}'

write_fixture retire_empty '{
  "workspaces":[{"workspaceId":"wks_ff","name":"firstmate","cwd":"@DEMO@"}],
  "archived":[],
  "terminals":[{"id":"tttttttt-1111-2222-3333-444444444444","workspaceId":"wks_ff","name":"fm-home-task"}],
  "agents":[],
  "projects":[{"projectId":"prj_demo","name":"demo","path":"@DEMO@"}]
}'

write_fixture hold_sibling '{
  "workspaces":[{"workspaceId":"wks_ff","name":"firstmate","cwd":"@DEMO@"}],
  "archived":[],
  "terminals":[
    {"id":"tttttttt-1111-2222-3333-444444444444","workspaceId":"wks_ff","name":"fm-home-task"},
    {"id":"sibling-tab","workspaceId":"wks_ff","name":"fm-home-sibling"}
  ],
  "agents":[],
  "projects":[{"projectId":"prj_demo","name":"demo","path":"@DEMO@"}]
}'

write_fixture hold_unreadable_agents '{
  "workspaces":[{"workspaceId":"wks_ff","name":"firstmate","cwd":"@DEMO@"}],
  "archived":[],
  "terminals":[{"id":"tttttttt-1111-2222-3333-444444444444","workspaceId":"wks_ff","name":"fm-home-task"}],
  "agents":[],
  "projects":[{"projectId":"prj_demo","name":"demo","path":"@DEMO@"}],
  "failAgents":true
}'

write_fixture safety_human_title '{
  "workspaces":[{"workspaceId":"wks_ff","name":"Evidence Room","cwd":"@DEMO@"}],
  "archived":[],
  "terminals":[{"id":"tttttttt-1111-2222-3333-444444444444","workspaceId":"wks_ff","name":"fm-home-task"}],
  "agents":[],
  "projects":[{"projectId":"prj_demo","name":"demo","path":"@DEMO@"}]
}'

write_fixture safety_own_workspace '{
  "workspaces":[{"workspaceId":"wks_ff","name":"firstmate","cwd":"@DEMO@"}],
  "archived":[],
  "terminals":[{"id":"tttttttt-1111-2222-3333-444444444444","workspaceId":"wks_ff","name":"fm-home-task"}],
  "agents":[],
  "projects":[{"projectId":"prj_demo","name":"demo","path":"@DEMO@"}]
}'

write_fixture safety_outside_home '{
  "workspaces":[{"workspaceId":"wks_ff","name":"firstmate","cwd":"@LAB@/outside-project"}],
  "archived":[],
  "terminals":[{"id":"tttttttt-1111-2222-3333-444444444444","workspaceId":"wks_ff","name":"fm-home-task"}],
  "agents":[],
  "projects":[{"projectId":"prj_demo","name":"demo","path":"@LAB@/outside-project"}]
}'

run_fixture() { # <label> <fixture-name> <expect:retired|held|held-sibling> [extra-env-name extra-env-value]
  local label=$1 fixture=$2 expect=$3 extra_name=${4:-} extra_val=${5:-}
  local lab rc=0 initial final checks verdict reason="" ok=1
  lab=$(mktemp -d "${TMPDIR:-/tmp}/fm-paseo-live.XXXXXX")
  mkdir -p "$lab/bin" "$lab/home/projects/demo" "$lab/home/state"
  cp "$EMU" "$lab/bin/paseo"
  chmod +x "$lab/bin/paseo"
  sed -e "s|@DEMO@|$lab/home/projects/demo|g" -e "s|@LAB@|$lab|g" \
    "$FIXDIR/$fixture.json" >"$lab/state.json"
  initial=$(jq -c . "$lab/state.json")

  local env_args=(
    "PATH=$lab/bin:~/.local/bin:/usr/local/bin:/usr/bin:/bin"
    "HOME=$lab/home"
    "FM_HOME=$lab/home"
    "FM_LAB_PASEO_STATE=$lab/state.json"
    "FM_LAB_PASEO_LOG=$lab/paseo.log"
  )
  [ -z "$extra_name" ] || env_args+=("$extra_name=$extra_val")

  env -i "${env_args[@]}" /usr/bin/bash -c '
    . "$1/bin/fm-backend.sh" || exit 90
    fm_backend_kill paseo "tttttttt-1111-2222-3333-444444444444:wks_ff"
  ' _ "$WORKTREE" >"$lab/product.out" 2>"$lab/product.err" || rc=$?

  final=$(jq -c . "$lab/state.json")
  case "$expect" in
  retired)
    if jq -e '([.workspaces[]|select(.workspaceId=="wks_ff")]|length)==0 and ([.archived[]?|select(.workspaceId=="wks_ff")]|length)==1 and ([.projects[]|select(.projectId=="prj_demo")]|length)==0 and ([.terminals[]|select(.id=="tttttttt-1111-2222-3333-444444444444")]|length)==0' <<<"$final" >/dev/null; then
      checks="workspace archived and project deleted"
    else
      ok=0; checks="expected workspace archived and project deleted"
    fi
    ;;
  held)
    if jq -e '([.workspaces[]|select(.workspaceId=="wks_ff")]|length)==1 and ((.archived // [])|length)==0 and ([.projects[]|select(.projectId=="prj_demo")]|length)==1' <<<"$final" >/dev/null; then
      checks="workspace and project held back"
    else
      ok=0; checks="expected workspace and project held back"
    fi
    ;;
  held-sibling)
    if jq -e '([.workspaces[]|select(.workspaceId=="wks_ff")]|length)==1 and ((.archived // [])|length)==0 and ([.projects[]|select(.projectId=="prj_demo")]|length)==1 and ([.terminals[]|select(.id=="sibling-tab")]|length)==1' <<<"$final" >/dev/null; then
      checks="workspace held back and sibling tab preserved"
    else
      ok=0; checks="expected workspace held back with sibling tab preserved"
    fi
    ;;
  *)
    ok=0; checks="unknown expectation $expect"
    ;;
  esac
  if [ "$rc" -ne 0 ]; then
    ok=0; reason=" product exited $rc;"
  fi
  if [ "$ok" -eq 1 ]; then verdict="PASS"; else verdict="FAIL"; fi

  {
    echo "--- fixture: $label ---"
    echo "expect: $expect${extra_name:+ (env $extra_name=$extra_val)}"
    echo "initial: $initial"
    echo "invoke: fm_backend_kill paseo $TARGET"
    echo "product-exit: $rc"
    [ -s "$lab/product.out" ] && echo "product-stdout: $(cat "$lab/product.out")"
    [ -s "$lab/product.err" ] && echo "product-stderr: $(cat "$lab/product.err")"
    echo "paseo-calls:"
    sed 's/^/  /' "$lab/paseo.log" 2>/dev/null || true
    echo "final: $final"
    echo "assert: $checks -> $verdict$reason"
    echo
  } >>"$OUT"

  rm -rf "$lab"
  [ "$ok" -eq 1 ]
}

SCENARIOS_PASS=0
SCENARIOS_FAIL=0
scenario_result() { # <name> <ok> <detail>
  if [ "$2" -eq 1 ]; then
    SCENARIOS_PASS=$((SCENARIOS_PASS + 1))
    printf 'RESULT %s PASS %s\n' "$1" "$3" | tee -a "$OUT"
  else
    SCENARIOS_FAIL=$((SCENARIOS_FAIL + 1))
    printf 'RESULT %s FAIL %s\n' "$1" "$3" | tee -a "$OUT"
  fi
}

# S1: every listed agent provably belongs to a different workspace -> retire.
if run_fixture "retire_agents_elsewhere" retire_agents_elsewhere retired; then r=1; else r=0; fi
scenario_result "retire_when_every_agent_provably_belongs_elsewhere_local_emulator" "$r" "agent workspaceId=wks_other, cwd=/tmp/unrelated; workspace archived and project deleted"

# S2: adversarial F1 regression: agent owns the workspace but reports another cwd -> hold.
if run_fixture "hold_agent_other_cwd" hold_agent_other_cwd held; then r=1; else r=0; fi
scenario_result "hold_when_agent_belongs_to_workspace_despite_different_cwd_local_emulator" "$r" "agent workspaceId=wks_ff, cwd=workspace/nested; workspace and project retained"

# S3: unreadable/missing agent workspace association -> hold.
if run_fixture "hold_agent_unproven" hold_agent_unproven held; then r=1; else r=0; fi
scenario_result "hold_when_agent_workspace_association_missing_or_empty_local_emulator" "$r" "agents missing workspaceId and with empty workspaceId; workspace and project retained"

# S4: agent works in the workspace folder (literal and ~ path) -> hold.
if run_fixture "hold_agent_workspace_folder" hold_agent_workspace_folder held; then r=1; else r=0; fi
scenario_result "hold_when_agent_cwd_matches_workspace_folder_literal_and_tilde_local_emulator" "$r" "agents in @DEMO@ and ~/projects/demo; workspace and project retained"

# S5: empty agent inventory still retires the last-tab workspace.
if run_fixture "retire_empty" retire_empty retired; then r=1; else r=0; fi
scenario_result "retire_empty_workspace_after_last_tab_closes_local_emulator" "$r" "no agents, last task tab killed; workspace archived and project deleted"

# S6: sibling tab keeps the workspace alive.
if run_fixture "hold_sibling" hold_sibling held-sibling; then r=1; else r=0; fi
scenario_result "hold_when_sibling_tab_remains_in_workspace_local_emulator" "$r" "sibling tab alive; workspace and project retained"

# S7: unreadable agent inventory skips cleanup.
if run_fixture "hold_unreadable_agents" hold_unreadable_agents held; then r=1; else r=0; fi
scenario_result "hold_when_agent_inventory_unreadable_local_emulator" "$r" "emulated paseo ls --json failure; workspace and project retained"

# S8: pre-existing safety boundaries grouped: human title, own workspace, outside home.
s8=1
s8_detail=""
run_fixture "safety_human_title" safety_human_title held || { s8=0; s8_detail="$s8_detail human-title-failed"; }
run_fixture "safety_own_workspace" safety_own_workspace held PASEO_WORKSPACE_ID wks_ff || { s8=0; s8_detail="$s8_detail own-workspace-failed"; }
run_fixture "safety_outside_home" safety_outside_home held || { s8=0; s8_detail="$s8_detail outside-home-failed"; }
scenario_result "preserve_human_title_own_workspace_and_outside_home_guards_local_emulator" "$s8" "${s8_detail:-human title, own workspace, and outside-home clone all retained}"

{
  echo "=== SUMMARY ==="
  echo "scenarios passed: $SCENARIOS_PASS"
  echo "scenarios failed: $SCENARIOS_FAIL"
} >>"$OUT"

printf 'SUMMARY passed=%s failed=%s transcript=%s\n' "$SCENARIOS_PASS" "$SCENARIOS_FAIL" "$OUT"
[ "$SCENARIOS_FAIL" -eq 0 ]
