#!/usr/bin/env bash
# Live validation lab for the agy conversation-fence ordering change.
#
# phase1: drive the REAL Antigravity CLI (agy) as a primary in an isolated lab
#         home staged from the run worktree, capture the real SessionStart
#         payload, and observe state/.agy-active-conversation and the per-owner
#         ordering record after a fresh open, a second fresh conversation, and a
#         resume of the first conversation.
# phase2: drive the real bin/fm-sessionstart-agy.sh hook (real lock, real
#         ordering record, real digest) inside a process named `agy` so the
#         session-lock ancestry check sees a genuine harness ancestor, and
#         exercise the ordering record: an older re-fire after /clear, a gate
#         agent and an out-of-scope worktree refusing to write, and stale-owner
#         recovery plus retirement.
#
# Everything is disposable and isolated under $LAB; the operator's real home is
# only read for agy auth files, exactly as the shipped opt-in live guard does.
set -u
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE \
      FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE 2>/dev/null || true

ROOT=${1:?usage: agy-fence-live-lab.sh <worktree> <phase1|phase2>}
PHASE=${2:?usage: agy-fence-live-lab.sh <worktree> <phase1|phase2>}
EVID=/mnt/e/fm-validation/evidence/01M9BBP3T8N7QY7B36JFAHBCK0
AGY_BIN=${FM_AGY_BIN:-$(command -v agy 2>/dev/null || true)}

LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-agy-fence-lab.XXXXXX") || exit 1
FAILS=0
ok()   { printf 'ok - %s\n' "$*"; }
bad()  { printf 'FAIL - %s\n' "$*"; FAILS=$((FAILS + 1)); }
note() { printf '# %s\n' "$*"; }

cleanup() {
  for home in ${HOMES:-}; do
    [ -x "$home/bin/fm-watch-arm.sh" ] && FM_HOME="$home" "$home/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1
  done
  # Kill any process still holding this lab's unique path (bounded startup
  # network checks, watchers, the emulated agy) before removing the lab.
  local p
  for p in $(pgrep -f -- "$LAB" 2>/dev/null || true); do
    [ "$p" = "$$" ] || kill "$p" 2>/dev/null || true
  done
  sleep 1
  rm -rf -- "$LAB"
}
trap cleanup EXIT

stage_home() {  # <dir>
  local dir=$1
  mkdir -p "$dir"
  (cd "$ROOT" && tar --exclude=.git --exclude=state --exclude=projects --exclude=node_modules -cf - .) \
    | (cd "$dir" && tar -xf -) || return 1
  git init -q -b main "$dir" 2>/dev/null || return 1
  git -C "$dir" add -A >/dev/null 2>&1 || true
  git -C "$dir" -c user.email=fmtest@example.invalid -c user.name=fmtest \
    commit -q -m "live lab fixture" >/dev/null 2>&1 || true
  mkdir -p "$dir/state" "$dir/data" "$dir/config"
}

snapshot() {  # <label> <home>
  local label=$1 home=$2 f
  printf '### SNAPSHOT %s\n' "$label"
  printf 'lock=%s\n' "$(cat "$home/state/.lock" 2>/dev/null || echo '<absent>')"
  printf 'fence=%s\n' "$(cat "$home/state/.agy-active-conversation" 2>/dev/null || echo '<absent>')"
  printf 'session-start-conversation=%s\n' "$(cat "$home/state/.session-start-conversation" 2>/dev/null || echo '<absent>')"
  for f in "$home/state"/.agy-conversation-order.*; do
    [ -e "$f" ] || continue
    printf 'order[%s]:\n' "${f##*.agy-conversation-order.}"
    sed 's/^/  /' "$f"
  done
  printf 'state-files: %s\n' "$(ls -1 "$home/state" 2>/dev/null | tr '\n' ' ')"
}

# ---------------------------------------------------------------- phase 1 ----
phase1() {
  command -v "$AGY_BIN" >/dev/null 2>&1 || { bad "agy CLI not found"; return 1; }
  local home="$LAB/home" uhome="$LAB/user-home" cap="$LAB/cap"
  local conv_first conv_second brain_before brain_after new_brain fence fence_pid fence_conv n
  stage_home "$home" || { bad "could not stage the worktree into the lab home"; return 1; }
  mkdir -p "$cap" "$uhome/.gemini/antigravity-cli"
  local auth
  for auth in antigravity-oauth-token installation_id jetski_state.pbtxt settings.json; do
    [ -f "$HOME/.gemini/antigravity-cli/$auth" ] \
      && cp "$HOME/.gemini/antigravity-cli/$auth" "$uhome/.gemini/antigravity-cli/$auth"
  done
  # Independent oracle for the real conversation id: agy creates one brain dir
  # per conversation under its isolated user home.
  brain_before=$(ls -1 "$uhome/.gemini/antigravity-cli/brain" 2>/dev/null | sort)

  # Capture the real SessionStart payload and the hook's own stdout by teeing
  # the payload into the real firstmate hook, so the digest still receives its
  # stdin: the product under test is the unmodified staged hook script.
  local hookcmd
  hookcmd="sh -c 'tee -a $cap/payloads.log | $home/bin/fm-sessionstart-agy.sh > $cap/last-hookout.json'"
  jq --arg cmd "$hookcmd" \
    '.firstmate.SessionStart = [{type:"command", timeout:180, command:$cmd}]' \
    "$home/.agents/hooks.json" > "$home/.agents/hooks.json.new" \
    && mv "$home/.agents/hooks.json.new" "$home/.agents/hooks.json" \
    || { bad "could not install the payload capture hook command"; return 1; }

  run_agy() {  # <n> <prompt> [extra args...]
    n=$1; shift
    local prompt=$1; shift
    printf '\n===== RUN %s =====\n' "$n" >> "$cap/payloads.log"
    ( cd "$home" && env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS \
        HOME="$uhome" FM_HOME="$home" \
        timeout 600 "$AGY_BIN" -p "$prompt" --effort low --dangerously-skip-permissions "$@" 2>&1 ) \
      > "$LAB/agy-run$n.out" 2>&1
    [ -f "$cap/last-hookout.json" ] && cp "$cap/last-hookout.json" "$cap/hookout-run$n.json"
    printf '%s\n' "--- run $n model output ---"; cat "$LAB/agy-run$n.out"
    printf '%s\n' "--- run $n SessionStart hook output ---"; head -c 400 "$cap/hookout-run$n.json" 2>/dev/null; printf '\n'
    snapshot "after run $n" "$home"
    printf 'brain dirs: %s\n' "$(ls -1 "$uhome/.gemini/antigravity-cli/brain" 2>/dev/null | tr '\n' ' ')"
  }

  note "phase 1: fresh agy primary, conversation 1"
  run_agy 1 "Reply with the single word READY and nothing else."
  sleep 1
  brain_after=$(ls -1 "$uhome/.gemini/antigravity-cli/brain" 2>/dev/null | sort)
  conv_first=$(comm -13 <(printf '%s\n' "$brain_before") <(printf '%s\n' "$brain_after") | head -1)
  note "agy brain dir created by run 1: ${conv_first:-<none>}"
  fence=$(cat "$home/state/.agy-active-conversation" 2>/dev/null || true)
  fence_pid=${fence%% *}
  fence_conv=${fence#* }
  [ -s "$home/state/.agy-active-conversation" ] \
    && ok "a real agy primary open wrote state/.agy-active-conversation ($fence)" \
    || bad "a real agy primary open did not write the active-conversation fence"
  [ "$fence_pid" = "$(cat "$home/state/.lock" 2>/dev/null)" ] \
    && ok "the fence names the live state/.lock owner pid ($fence_pid)" \
    || bad "the fence owner ($fence_pid) is not the state/.lock owner ($(cat "$home/state/.lock" 2>/dev/null))"
  if [ -n "${conv_first:-}" ]; then
    [ "$fence_conv" = "$conv_first" ] \
      && ok "the fence names the conversation id agy actually created ($conv_first)" \
      || bad "the fence ($fence_conv) does not match the agy-created conversation ($conv_first)"
  else
    bad "no agy brain dir was created, so the fence conversation id has no independent oracle"
  fi
  grep -qxF -- "$fence_conv" "$home/state/.agy-conversation-order.${fence_pid//:/_}" 2>/dev/null \
    && ok "the per-owner ordering record lists the fence conversation as newest" \
    || bad "the per-owner ordering record does not list the fence conversation"

  note "phase 1: second fresh agy conversation"
  run_agy 2 "Reply with the single word READY and nothing else."
  sleep 1
  brain_after=$(ls -1 "$uhome/.gemini/antigravity-cli/brain" 2>/dev/null | sort)
  comm -13 <(printf '%s\n' "$brain_before") <(printf '%s\n' "$brain_after") > "$LAB/new-brain-dirs"
  conv_second=$(grep -vxF -- "${conv_first:-NONE}" "$LAB/new-brain-dirs" | grep -v '^$' | head -1)
  note "agy brain dir for run 2: ${conv_second:-<none>}"
  fence=$(cat "$home/state/.agy-active-conversation" 2>/dev/null || true)
  [ -n "${conv_second:-}" ] && [ "${fence#* }" = "$conv_second" ] \
    && ok "a newer agy process took the stale fence for its own conversation ($conv_second)" \
    || bad "the newer agy process did not take the fence: ${fence:-<absent>} vs ${conv_second:-<none>}"
  [ ! -e "$home/state/.agy-conversation-order.$fence_pid" ] \
    && ok "replacing a stale-owner fence pruned the dead owner's ordering record" \
    || bad "the dead owner's ordering record survived the stale-fence replacement"

  note "phase 1: resume the first (older) conversation in a new agy process"
  run_agy 3 "Reply with the single word READY and nothing else." --conversation "$conv_first"
  fence=$(cat "$home/state/.agy-active-conversation" 2>/dev/null || true)
  [ "${fence#* }" = "${conv_second:-}" ] \
    && ok "resuming the older conversation did not let it reclaim the fence" \
    || bad "resuming the older conversation reclaimed the fence: ${fence:-<absent>}"
  note "real SessionStart payload fields captured per run:"
  sed 's/^/  /' "$cap/payloads.log"

  cp "$LAB"/*.out "$cap"/*.json "$EVID"/ 2>/dev/null || true
  cp "$cap/payloads.log" "$EVID/agy-real-sessionstart-payloads.log" 2>/dev/null || true
  return 0
}

# ---------------------------------------------------------------- phase 2 ----
phase2() {
  local home="$LAB/home" cc
  stage_home "$home" || { bad "could not stage the worktree into the lab home"; return 1; }
  cc=$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null || true)
  [ -n "$cc" ] || { bad "no C compiler for the agy-named harness ancestor"; return 1; }
  mkdir -p "$LAB/agybin"
  cat > "$LAB/fake-agy.c" <<'C'
#include <errno.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
int main(int argc, char **argv) {
  int status; pid_t child;
  if (argc != 3 || strcmp(argv[1], "-c") != 0) return 64;
  child = fork();
  if (child < 0) return 70;
  if (child == 0) { execl("/bin/bash", "bash", "-c", argv[2], (char *)0); _exit(127); }
  while (waitpid(child, &status, 0) < 0) { if (errno != EINTR) return 71; }
  if (WIFEXITED(status)) return WEXITSTATUS(status);
  if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
  return 72;
}
C
  # The ancestor must carry the exact harness name `agy`: the session-lock
  # ancestry check matches that bare word, not a substring.
  "$cc" -o "$LAB/agybin/agy" "$LAB/fake-agy.c" || { bad "could not build the agy-named ancestor"; return 1; }
  local agy="$LAB/agybin/agy"
  local hook="$home/bin/fm-sessionstart-agy.sh"

  # Controls taken from the real history, not hand-edited: the change's base
  # commit (no ordering record at all) and the change's own pre-review-fix
  # commit (ordering record, but its owned-lock branch ran before the
  # eligibility checks).
  git -C "$ROOT" show a4a794ab9d396b32e52d1320cff667e6f308043d:bin/fm-sessionstart-agy.sh > "$LAB/hook-base" \
    || { bad "could not read the base hook"; return 1; }
  git -C "$ROOT" show f8015df2:bin/fm-sessionstart-agy.sh > "$LAB/hook-prior" \
    || { bad "could not read the prior hook"; return 1; }

  # Real agy delivers no `source` field (captured in phase 1), so every open is
  # a startup open: this sequence is the real /clear shape.
  cat > "$LAB/seq.sh" <<'SH'
#!/usr/bin/env bash
set -u
home=${HOME_DIR:?}
hook=${HOOK:?}
gate=${GATE:-0}
open_conv() {  # <conversation-id> <out-basename>
  local -a envs=(-u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS)
  local -a asg=(FM_HOME="$home")
  if [ "${gate:-0}" = 1 ]; then envs=(-u FM_GATE_REFUSE_BYPASS NO_MISTAKES_GATE=1); fi
  if [ -n "${scope_root:-}" ]; then asg+=(FM_ROOT_OVERRIDE="$scope_root"); fi
  printf '{"sessionId":"s-live","conversationId":"%s","workspacePaths":["%s"]}' "$1" "$home" \
    | env "${envs[@]}" "${asg[@]}" "$hook" > "$home/state/$2" 2>&1
}
case ${SEQ:-triple} in
  triple)
    open_conv cA out-cA.json
    open_conv cB out-cB.json
    open_conv cA out-cA-refire.json
    ;;
  # A gate agent or a linked crewmate open that still shares the lock-owning
  # agy process with the primary open: the eligible open runs first in the same
  # process so state/.lock stays owned by this ancestry.
  gate)
    open_conv cA out-cA.json
    gate=1
    open_conv cGate out-cGate.json
    ;;
  scope)
    open_conv cA out-cA.json
    scope_root=${SCOPE_ROOT:?}
    open_conv cCrewmate out-cCrewmate.json
    ;;
  one) open_conv "$CONV" out-one.json ;;
esac
printf 'FENCE=%s\n' "$(cat "$home/state/.agy-active-conversation" 2>/dev/null || echo absent)"
printf 'LOCK=%s\n' "$(cat "$home/state/.lock" 2>/dev/null || echo absent)"
lp=$(cat "$home/state/.lock" 2>/dev/null || true)
if [ -n "$lp" ] && [ -f "$home/state/.agy-conversation-order.$lp" ]; then
  printf 'ORDER=%s\n' "$(tr '\n' ' ' < "$home/state/.agy-conversation-order.$lp")"
else
  printf 'ORDER=<absent>\n'
fi
for f in out-cA.json out-cB.json out-cA-refire.json out-one.json; do
  [ -e "$home/state/$f" ] || continue
  if grep -q 'injectSteps' "$home/state/$f" 2>/dev/null; then d=digest; else d=none; fi
  printf 'OUT %s %s %s\n' "$f" "$(wc -c < "$home/state/$f")" "$d"
done
SH

  seq_run() {  # <label> [env...]
    local label=$1; shift
    env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS HOME_DIR="$home" HOOK="$hook" "$@" \
      "$agy" -c "bash $LAB/seq.sh" 2>&1 | tee "$LAB/seq-$label.log"
  }
  reset_state() { rm -rf "$home/state"; mkdir -p "$home/state"; }
  use_hook() {  # <path>
    cp "$1" "$hook" && chmod +x "$hook"
  }
  fence_of() { sed -n 's/^FENCE=//p' "$LAB/seq-$1.log" | tail -1; }
  order_of() { sed -n 's/^ORDER=//p' "$LAB/seq-$1.log" | tail -1; }
  lock_of() { sed -n 's/^LOCK=//p' "$LAB/seq-$1.log" | tail -1; }
  digests_of() { grep -c ' digest$' "$LAB/seq-$1.log" || true; }

  # ---- 1. target: /clear then the older conversation re-fires --------------
  reset_state
  note "phase 2: target hook, cA open, /clear to cB, older cA re-fires"
  seq_run target SEQ=triple
  local lock; lock=$(lock_of target)
  [ "$(fence_of target)" = "$lock cB" ] \
    && ok "the older un-retired conversation could not reclaim the fence after /clear (fence=$(fence_of target))" \
    || bad "the older conversation reclaimed the fence after /clear (fence=$(fence_of target))"
  [ "$(order_of target)" = "cA cB " ] \
    && ok "the ordering record kept cA older than cB" \
    || bad "the ordering record did not keep cA older than cB (order=$(order_of target))"
  [ "$(digests_of target)" = 3 ] \
    && ok "all three opens delivered a session-start digest, so the re-fire reached the post-digest path" \
    || bad "an open delivered no digest, so a refusal could be vacuous (digests=$(digests_of target))"

  # ---- 2. base control: the same sequence must reproduce the reclamation ---
  use_hook "$LAB/hook-base"
  reset_state
  note "phase 2 control: base-commit hook, same sequence (must reproduce the bug)"
  seq_run base SEQ=triple
  lock=$(lock_of base)
  [ "$(fence_of base)" = "$lock cA" ] \
    && ok "the base-commit hook lets the older conversation reclaim the fence after /clear (reproduces R3-1)" \
    || bad "the base-commit hook did not reproduce the reclamation (fence=$(fence_of base))"

  # ---- 3. target: a gate agent whose lock owner is an ancestor writes none --
  use_hook "$ROOT/bin/fm-sessionstart-agy.sh"
  reset_state
  note "phase 2: target hook, primary open then a gate-agent open in the same process"
  seq_run gate-target SEQ=gate
  [ "$(fence_of gate-target)" = "$(lock_of gate-target) cA" ] \
    && ok "a gate-agent SessionStart that shares the lock-owning ancestry never wrote the fence" \
    || bad "a gate-agent SessionStart claimed the fence: $(fence_of gate-target)"
  [ "$(order_of gate-target)" = "cA " ] \
    && ok "a gate-agent SessionStart never appended to the ordering record" \
    || bad "a gate-agent SessionStart appended to the ordering record ($(order_of gate-target))"

  # ---- 4. prior-fix control: the pre-fix owned branch did write -------------
  use_hook "$LAB/hook-prior"
  reset_state
  note "phase 2 control: pre-review-fix hook, same in-process gate-agent open (must write)"
  seq_run gate-prior SEQ=gate
  [ "$(fence_of gate-prior)" = "$(lock_of gate-prior) cGate" ] \
    && ok "the pre-review-fix hook let the gate agent claim the fence, so the eligibility fix is load-bearing" \
    || bad "the pre-review-fix hook did not claim the fence (fence=$(fence_of gate-prior))"

  # ---- 5. target and prior control: out-of-primary-scope linked worktree ----
  use_hook "$ROOT/bin/fm-sessionstart-agy.sh"
  reset_state
  git -C "$home" worktree add -q -b fm-lab-scope "$LAB/linked" >/dev/null 2>&1 \
    || bad "could not create the linked worktree for the scope case"
  note "phase 2: target hook, primary open then an out-of-primary-scope open in the same process"
  seq_run scope-target SEQ=scope SCOPE_ROOT="$LAB/linked"
  [ "$(fence_of scope-target)" = "$(lock_of scope-target) cA" ] \
    && ok "an out-of-primary-scope SessionStart that shares the lock-owning ancestry never wrote the fence" \
    || bad "an out-of-primary-scope SessionStart claimed the fence: $(fence_of scope-target)"
  [ "$(order_of scope-target)" = "cA " ] \
    && ok "an out-of-primary-scope SessionStart never appended to the ordering record" \
    || bad "an out-of-primary-scope SessionStart appended to the ordering record ($(order_of scope-target))"
  use_hook "$LAB/hook-prior"
  reset_state
  note "phase 2 control: pre-review-fix hook, same in-process out-of-scope open (must write)"
  seq_run scope-prior SEQ=scope SCOPE_ROOT="$LAB/linked"
  [ "$(fence_of scope-prior)" = "$(lock_of scope-prior) cCrewmate" ] \
    && ok "the pre-review-fix hook let the out-of-scope open claim the fence, so the scope check is load-bearing" \
    || bad "the pre-review-fix hook did not claim the fence for the out-of-scope open (fence=$(fence_of scope-prior))"

  # ---- 6. target: stale-owner recovery and retirement ----------------------
  reset_state
  note "phase 2: target hook, stale dead owner then a fresh process; retired conversation"
  printf '999999\n' > "$home/state/.lock"
  printf '999999 cDead\n' > "$home/state/.agy-active-conversation"
  printf 'cDead\ncOlder\n' > "$home/state/.agy-conversation-order.999999"
  printf 'cRetired\n' > "$home/state/.agy-retired-conversation.cRetired"
  seq_run recover SEQ=one CONV=cNew
  [ "$(fence_of recover)" = "$(lock_of recover) cNew" ] \
    && ok "a new primary process took the stale fence from a dead owner ($(fence_of recover))" \
    || bad "the stale fence was not recovered for the new process (fence=$(fence_of recover))"
  [ "$(order_of recover)" = "cNew " ] \
    && ok "the dead owner's ordering record was pruned and only the new conversation was recorded" \
    || bad "the dead owner's ordering record was not pruned (order=$(order_of recover))"
  [ ! -e "$home/state/.agy-conversation-order.999999" ] \
    && ok "the dead owner's stale ordering file is gone" \
    || bad "the dead owner's stale ordering file survived"
  fence=$(cat "$home/state/.agy-active-conversation" 2>/dev/null || true)
  seq_run retired SEQ=one CONV=cRetired
  [ "$(fence_of retired)" = "$fence" ] \
    && ok "a retired conversation never claimed the fence" \
    || bad "a retired conversation claimed the fence: $(fence_of retired)"
  grep -qxF -- 'cRetired' "$home/state/.agy-conversation-order.$(lock_of retired)" 2>/dev/null \
    && bad "a retired conversation was recorded in the ordering record" \
    || ok "a retired conversation was never recorded in the ordering record"

  cp "$LAB"/seq-*.log "$LAB"/hook-base "$LAB"/hook-prior "$EVID"/ 2>/dev/null || true
  return 0
}

case "$PHASE" in
  phase1) phase1 ;;
  phase2) phase2 ;;
  *) bad "unknown phase $PHASE" ;;
esac
printf 'RESULT fails=%s\n' "$FAILS"
[ "$FAILS" -eq 0 ]
