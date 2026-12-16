#!/usr/bin/env bash
# Live drive of the real bin/fm-worker-account-lib.sh cap check against a
# disposable synthetic home: tonight's 2-worker allowance, default-of-1
# regression, and adversarial malformed cap files.
set -u
REPO="$1"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/cap-lab.XXXXXX")
trap 'rm -rf "$LAB"' EXIT
mkdir -p "$LAB/state" "$LAB/config" "$LAB/claude-root"
printf '%s\n' "$LAB/claude-root" > "$LAB/config/claude-orchestrator-account"
# A live lane already holds the orchestrator account: one worker is running.
printf 'harness=claude\nkind=ship\naccount=%s\n' "$LAB/claude-root" > "$LAB/state/existing.meta"

cap_rc() { # cap-content-file-or-absent ; prints rc, launches new task 't2'
  local capfile=$1
  rm -f "$LAB/config/claude-orchestrator-worker-cap"
  if [ -n "$capfile" ]; then cp "$capfile" "$LAB/config/claude-orchestrator-worker-cap"; fi
  env -u ANTHROPIC_API_KEY FM_TEST_SEAM=1 FM_TEST_HARNESS=claude HOME="$LAB" \
    bash -c '. "$1/bin/fm-worker-account-lib.sh"; . "$1/bin/fm-backend.sh";
      fm_worker_account_orchestrator_cap_check "$2/state" "$2/config" "$3" "$4"' \
    _ "$REPO" "$LAB" "$LAB/claude-root" t2 2>&1
  echo "rc=$?"
}

printf '== Scenario A: default cap of 1 -> second worker deferred (regression)\n'
printf 'out: %s\n' "$(cap_rc '')"
printf '== Scenario B: cap file "2" -> second worker admitted\n'
printf '2\n' > "$LAB/cap2"
printf 'out: %s\n' "$(cap_rc "$LAB/cap2")"
printf '== Scenario C: cap file with comment + 2 -> admitted\n'
printf '# one night\n2\n' > "$LAB/cap-comment"
printf 'out: %s\n' "$(cap_rc "$LAB/cap-comment")"
printf '== Scenario D: adversarial two-line "2\\n3" must REFUSE (old bug: concatenated to 23)\n'
printf '2\n3\n' > "$LAB/cap-23"
printf 'out: %s\n' "$(cap_rc "$LAB/cap-23")"
printf '== Scenario E: adversarial "2 3" one-line must REFUSE\n'
printf '2 3\n' > "$LAB/cap-sp"
printf 'out: %s\n' "$(cap_rc "$LAB/cap-sp")"
printf '== Scenario F: INT64_MAX accepted\n'
printf '9223372036854775807\n' > "$LAB/cap-max"
printf 'out: %s\n' "$(cap_rc "$LAB/cap-max")"
printf '== Scenario G: INT64_MAX+1 refused (bash overflow would admit pre-fix)\n'
printf '9223372036854775808\n' > "$LAB/cap-over"
printf 'out: %s\n' "$(cap_rc "$LAB/cap-over")"
printf '== Scenario H: "0", "-1", "abc", "" refused\n'
for v in 0 -1 abc ''; do
  printf '%s\n' "$v" > "$LAB/cap-bad"
  printf 'out: %s\n' "$(cap_rc "$LAB/cap-bad")"
done
printf '== Scenario I: cap path is a directory -> rc 2 refusal\n'
rm -f "$LAB/config/claude-orchestrator-worker-cap"
mkdir -p "$LAB/config/claude-orchestrator-worker-cap"
printf 'out: %s\n' "$(env -u ANTHROPIC_API_KEY FM_TEST_SEAM=1 FM_TEST_HARNESS=claude HOME="$LAB" \
  bash -c '. "$1/bin/fm-worker-account-lib.sh"; . "$1/bin/fm-backend.sh";
    fm_worker_account_orchestrator_cap_check "$2/state" "$2/config" "$3" "$4"' \
    _ "$REPO" "$LAB" "$LAB/claude-root" t2 2>&1; echo "rc=$?")"
rmdir "$LAB/config/claude-orchestrator-worker-cap"
printf '== Scenario J: launch guard hint names the cap file\n'
printf 'out: %s\n' "$(env FM_TEST_SEAM=1 HOME="$LAB" \
  bash -c '. "$1/bin/fm-worker-account-lib.sh"; . "$1/bin/fm-backend.sh";
    fm_worker_account_orchestrator_guard "$2/config" "$3"' \
    _ "$REPO" "$LAB" "$LAB/claude-root" 2>&1; echo "rc=$?")"
