#!/usr/bin/env bash
# fm-test-compute.sh - hosted Test/lint routing, then existing PC02/PC01 fallback.
#
# Usage:
#   fm-test-compute.sh test --changed --exclude-family real-herdr-gated [--exclude-quarantined]
#   fm-test-compute.sh test --all [--exclude-quarantined]
#   fm-test-compute.sh lint
#   fm-test-compute.sh local-lint                   (PC02/local worker only)
#   fm-test-compute.sh restore <payload-file>       (hosted worker only)
#   fm-test-compute.sh worker <partition> <output-dir> <payload-file>
#   fm-test-compute.sh --help
#
# The pinned no-mistakes Test baseline (fm-test-run.sh --changed
# --exclude-family real-herdr-gated) and the full-suite/post-merge regression
# selection (fm-test-run.sh --all) enter through --pc02-if-idle. Only those two
# exact selections, each with or without the canonical --exclude-quarantined
# filter, are distributed; other arguments (including --json, inspection and
# custom selection) retain the existing PC02/local behavior.
# The selection is split into hosted-capable and local-only scripts; no tests
# are omitted. Scripts outside the portable lanes (the real-herdr-gated family)
# and the host-facility scripts below run locally after the hosted subset
# succeeds. The hosted subset is partitioned by the lanes reported
# by fm-test-run.sh --list-lanes, only non-empty partitions are dispatched, and
# an exact partition check gates dispatch. `test` dispatches portable test
# partitions only; `lint` runs every canonical lint partition alone on
# hosted compute or PC02, while PC01's last-resort lint is the changed-file
# subset.
# `local-lint` runs the canonical partitions and may fan them out
# concurrently: FM_PC02_LINT_PARALLEL sets how many partitions run at once
# (a positive integer; default 1, the serial behavior), capped at the
# canonical count. Each partition keeps bin/fm-lint.sh's own worker count and
# writes its own log; the aggregate status is the serial one, so any failing
# partition fails the run and every partition still runs. The offload owner
# computes that bound from PC02's slot and thread ceilings. A failing run
# keeps its logs and prints their directory; FM_PC02_LINT_LOG_DIR chooses that
# directory instead of a temporary one.
#
# GitHub Actions standard ubuntu-latest is tried first, then GitLab.com on a
# dedicated project, only after `glab auth status` succeeds, then PC02/PC01.
# When GitHub-hosted runners are saturated, the same workflow is dispatched to
# an idle fm-pc02 self-hosted runner instead, unless PC02's personal-use switch
# is on or unreadable. The broader fm-parallel label is never used: it reaches
# PC01 runners outside heavy admission and PC02 regardless of that switch.
# Saturation means the repository already has queued runs at dispatch time, or
# no job of our run got a runner within the queue bound. A run with any admitted
# job is never cancelled for queueing, even while its run-level status reads
# queued, and a rerouted run starts only after the hosted run's cancellation is
# confirmed, so a suite never runs twice. A self-hosted run that cannot get a
# runner, or no idle runner, continues down the tier order above.
# This first delivery accepts only public firstmate repositories on github.com;
# private repositories and other projects use the existing local path, never a
# public relay or mirror. No paid runner label or quota purchase is requested.
#
# A clean committed HEAD travels as a git bundle over the dispatch inputs. The
# payload is capped at 60000 bytes (below GitHub's 65535-character input limit).
# A snapshot over that cap is copied directly into the PC02 user home that the
# fm-pc02 self-hosted runner runs under and dispatched to that runner, which
# restores from the local bundle; nothing is published to the source repository.
# The router removes the copy after the run and reports on stderr a copy it
# could not remove. An unavailable PC02 runner or a failed copy falls back to
# local admission. An oversized Test selection of two or more scripts that falls
# back is split between the two hosts and run at once: half through the PC02
# then PC01 offload order, half on PC01. Every PC01 execution of a half takes
# the heavy-run slot (waiting up to the run bound), so when PC02 cannot be used
# the halves run one after the other. A --changed selection keeps its automatic
# per-script bounds on PC01. A failure in
# either half fails the run, else a no-verdict 75 or 77 in either half is returned.
# Lint and every other fallback keep the existing PC02 then PC01 order.
# An oversized snapshot never uses a GitHub-hosted or GitLab runner,
# because neither can read the PC02 copy. Dirty and unsupported snapshots fall
# back before dispatch. The bundle requires the locally known origin/main base
# to be fetchable from the source repository. The workflow must first land on
# the source default branch; before that, dispatch automatically falls back.
#
# GitLab uses an existing dedicated project (default below), bootstrapping its
# empty repository with the public CI template on firstmate-compute. An existing
# project must have that dedicated branch installed; other branches are preserved.
# It never creates projects
# or accounts. Pipeline variables carry the same bounded public-source snapshot,
# so an oversized snapshot never enters this tier.
# No token is read, printed or saved by this script; glab owns authentication.
#
# Three scripts depend on local host facilities that the hosted runners do not
# provide: tests/fm-devin-harness.test.sh (jq/config-writer),
# tests/fm-calm-pi-extension.test.sh (ANSI yellow), and
# tests/fm-captain-hold-lifecycle.test.sh (request retirement). The
# real-herdr-gated family needs a real tmux/herdr host. They are removed from
# the hosted payload and run through the existing PC02/PC01 admission path
# after the hosted subset succeeds; every other selected script keeps the
# GitHub then GitLab order. A local-only failure fails the routed run too.
#
# Result receipts bind every hosted partition to HEAD and the exact selected
# scripts. A test/lint failure is terminal, never grounds for a greener local
# rerun. Indeterminate infrastructure, monitoring, and completion faults fail
# closed with exit 77 so a gate can tell infrastructure from a test or lint
# verdict. Unavailable tiers fall through to local admission instead:
# GitHub workflow state, startup failure, or dispatch rejection; a GitHub
# ambiguous POST whose run never appears within the queue bound (treated as
# not started, so it may race a later tier); GitLab authentication, project
# reads, dispatch rejection, quota rejection, or missing receipts; and a
# cancellation confirmed after a queue timeout or a GitLab execution timeout.
# An accepted GitHub dispatch that stays undiscovered fails closed rather than
# being duplicated.
# Every API call is bounded. Interrupts cancel only this invocation's run.
# stdout forwards suite evidence; routing diagnostics go to stderr.
#
# Environment:
#   FM_TEST_COMPUTE_DISABLE=1   bypass hosted tiers (also in hosted workers)
# GitHub/GitLab CI environments bypass automatically; generic CI=true does not
# disable routing because no-mistakes may use it for its pre-push commands.
#   FM_TEST_COMPUTE_QUEUE_SECS  pending admission bound (default 180)
#   FM_TEST_COMPUTE_RUN_SECS    execution/monitor bound (default 10800)
#   FM_TEST_COMPUTE_POLL_SECS   foreground poll cadence (default 10)
#   FM_TEST_COMPUTE_API_SECS    per API request bound (default 30)
#   FM_PC02_OFFLOAD_HOST        ssh target for an oversized snapshot's direct
#                              copy to the PC02 runner (default: pc02)
#   FM_PC02_OFFLOAD_SYNC_TIMEOUT_SECS bound for that direct copy (default: 180)
#   FM_TEST_COMPUTE_GITLAB_PROJECT existing dedicated GitLab project
#                              (default sean.morden1993/firstmate-ci)
#   FM_TEST_COMPUTE_RUNNER_LABEL the workflow's resolved runs-on label, set by
#                              the GitHub workflow on a worker job. Exactly
#                              fm-pc02 means a PC02 self-hosted runner, so the
#                              worker claims one of the PC02 test/lint slot
#                              locks before its partition runs and marks the
#                              run FM_PC02_OFFLOAD_REMOTE=1, sharing the slot
#                              pool with local offloads. Any other value or
#                              unset keeps a worker exactly as before.
# Exit: 0 proven success; 1 failed hosted evidence, a failed hosted receipt, or
# an unreadable canonical lint partition count; 2 usage error; 77 indeterminate
# hosted outcome that is never a test or lint verdict (GitHub discovery,
# monitoring, receipt, and undiscovered-dispatch faults; GitLab bootstrap,
# pipeline-response, monitoring, and artifact faults; a dispatched run that may
# still be executing; or a completed run whose conclusion is not success despite
# verified receipts). Unavailable hosted tiers fall through to PC02/PC01
# admission: Test and remote lint return the executed command's status, while
# PC01's last-resort lint returns bin/fm-lint.sh's changed-file status. An
# unreadable count is the exception: local-lint, lint dispatch, and lint workers
# fail closed instead of running only some of the canonical partitions. A PC02
# self-hosted worker that gets no slot exits 75 (no verdict), or 2 on a slot
# configuration error, without writing result.json.
# Exit 77 means no verdict: never approve or override a Test or Lint gate over it.
set -u
SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SELF_DIR/.." && pwd)
usage() { sed -n '2,/^set -u/{ /^#/s/^# \{0,1\}//p; }' "$0"; }
error() { printf 'error: %s\nhelp: fm-test-compute.sh --help\n' "$1"; exit 2; }
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  -v|-V|--version) echo 1; exit 0 ;;
  '') printf 'bin: %s\ndescription: Route Firstmate Test and canonical lint to hosted compute.\nhelp: fm-test-compute.sh --help\n' "$0"; exit 0 ;;
  test|lint|local-lint|restore|worker) mode=$1; shift ;;
  *) error "unknown command: $1" ;;
esac
cd "$ROOT" || exit 1
# bin/fm-lint.sh owns the canonical lint partition count; read it, never restate it.
# An empty, non-numeric, or zero count is a failure, never a silent zero-partition run;
# bin/fm-lint.sh owns the partition ceiling.
lint_partition_count() {
  local count
  count=$("$SELF_DIR/fm-lint.sh" --partition-count) || return 1
  case "$count" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$count" -gt 0 ] || return 1
  printf '%s\n' "$count"
}

if [ "$mode" = local-lint ]; then
  [ "$#" = 0 ] || error 'local-lint accepts no arguments'
  count=$(lint_partition_count) || { echo 'fm-test-compute: canonical lint partition count unavailable' >&2; exit 1; }
  # Canonical partitions are independent jobs, so run several at once when the
  # offload passes a bound; each keeps bin/fm-lint.sh's own worker count and
  # writes its own log, and the aggregate status is unchanged from a serial
  # run: any failing partition fails the whole lint, and every partition still
  # runs. FM_PC02_LINT_PARALLEL=1 (the default) keeps the serial behavior.
  parallel=${FM_PC02_LINT_PARALLEL:-1}
  case "$parallel" in
    ''|*[!0-9]*|0) echo "fm-test-compute: FM_PC02_LINT_PARALLEL must be a positive integer, got '$parallel'" >&2; exit 1 ;;
  esac
  [ "$parallel" -le "$count" ] || parallel=$count
  log_dir=${FM_PC02_LINT_LOG_DIR:-}
  if [ -n "$log_dir" ]; then
    mkdir -p "$log_dir" || { echo "fm-test-compute: cannot create lint log directory $log_dir" >&2; exit 1; }
  else
    log_dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-lint-partitions.XXXXXX") \
      || { echo 'fm-test-compute: cannot create a canonical lint log directory' >&2; exit 1; }
  fi
  rc=0
  n=1
  while [ "$n" -le "$count" ]; do
    wave_end=$((n + parallel - 1))
    [ "$wave_end" -le "$count" ] || wave_end=$count
    pids=
    w=$n
    while [ "$w" -le "$wave_end" ]; do
      log="$log_dir/partition-${w}-of-${count}.log"
      "$SELF_DIR/fm-lint.sh" --partition "${w}of${count}" >"$log" 2>&1 &
      pids="$pids $!"
      w=$((w + 1))
    done
    w=$n
    for pid in $pids; do
      wait "$pid" || rc=1
      log="$log_dir/partition-${w}-of-${count}.log"
      [ ! -f "$log" ] || cat "$log"
      w=$((w + 1))
    done
    n=$((wave_end + 1))
  done
  if [ "$rc" -eq 0 ] && [ -z "${FM_PC02_LINT_LOG_DIR:-}" ]; then
    rm -rf "$log_dir"
  elif [ "$rc" -ne 0 ]; then
    echo "fm-test-compute: canonical lint partition logs retained in $log_dir" >&2
  fi
  exit "$rc"
fi
# Payload unpacking uses JSON files, never shell evaluation or argv-sized JSON.
if [ "$mode" = restore ]; then
  [ "$#" = 1 ] || error 'restore requires a payload file'
  python3 - "$1" <<'PY'
import base64, json, os, pathlib, subprocess, sys
p=json.load(open(sys.argv[1]))
assert p['version']==1 and len(p['sha'])==40 and len(p['base'])==40
bundle=pathlib.Path(sys.argv[1]).with_suffix('.bundle')
bundle.write_bytes(base64.b64decode(p.get('bundle',''), validate=True))
if p.get('bundle'):
    subprocess.run(['git','bundle','verify',str(bundle)],check=True)
    subprocess.run(['git','fetch',str(bundle),'HEAD'],check=True)
elif p.get('transfer'):
    path=p['transfer']
    expected=os.path.join(os.path.expanduser('~'),'.fm-test-compute-transfer')
    assert os.path.dirname(path)==expected and path.endswith('.bundle'), 'invalid transfer path'
    subprocess.run(['git','bundle','verify',path],check=True)
    subprocess.run(['git','fetch',path,'HEAD'],check=True)
subprocess.run(['git','checkout','--detach',p['sha']],check=True)
assert subprocess.check_output(['git','rev-parse','HEAD'],text=True).strip()==p['sha']
subprocess.run(['git','update-ref','refs/remotes/origin/main',p['base']],check=True)
PY
  exit $?
fi
if [ "$mode" = worker ]; then
  [ "$#" = 3 ] || error 'worker requires partition, output directory, payload file'
  partition=$1; output=$2; payload=$3
  mkdir -p "$output" || exit 1
  export FM_TEST_COMPUTE_DISABLE=1
  # A job on a PC02 self-hosted runner claims a slot through the offload owner
  # and re-execs this worker under it. Only the exact fm-pc02 label claims:
  # other self-hosted runners must not take PC02 slots.
  # FM_PC02_OFFLOAD_REMOTE=1 means this run already holds a slot.
  if [ "${FM_TEST_COMPUTE_RUNNER_LABEL:-}" = fm-pc02 ] && [ "${FM_PC02_OFFLOAD_REMOTE:-}" != 1 ]; then
    exec "$SELF_DIR/fm-pc02-test-offload.sh" --runner-slot \
      "$SELF_DIR/fm-test-compute.sh" worker "$partition" "$output" "$payload"
  fi
  lint_count=0
  case "$partition" in
    lint-*) lint_count=$(lint_partition_count) || { echo 'fm-test-compute: canonical lint partition count unavailable' >&2; exit 1; } ;;
  esac
  python3 - "$partition" "$output" "$payload" "$lint_count" <<'PY'
import json, os, pathlib, subprocess, sys
part, out, payload, lint_count=sys.argv[1:]
p=json.load(open(payload)); out=pathlib.Path(out)
assert subprocess.check_output(['git','rev-parse','HEAD'],text=True).strip()==p['sha']
selected=[]
if part.startswith('lint-'):
    n=int(part[5:]); count=int(lint_count); assert 1<=n<=count
    cmd=['bin/fm-lint.sh','--partition',f'{n}of{count}','--telemetry',str(out/'lint.tsv')]
else:
    selected=p['partitions'][part]
    cmd=['bin/fm-test-run.sh',*selected,'--jobs','1','--per-script-timeout-secs','1500','--json',str(out/'timing.json')]
rc=0
if part.startswith('lint-') or selected:
    with open(out/'run.log','w') as log:
        env=os.environ.copy()
        if part.startswith('lint-'):
            env['FM_LINT_REQUIRE_BOUNDS']='1'
            env['FM_LINT_JOBS']='1'
        rc=subprocess.run(cmd,stdout=log,stderr=subprocess.STDOUT,env=env).returncode
    print((out/'run.log').read_text(),end='')
(out/'result.json').write_text(json.dumps(dict(version=1,sha=p['sha'],partition=part,scripts=selected,exit=rc)))
sys.exit(0 if rc==0 else 1)
PY
  exit $?
fi
ARGS=("$@")
# These tests need local host facilities the hosted runners do not provide.
# Their assertions stay in the selection; they run on PC02/PC01 instead.
NOT_HOSTED_SCRIPTS=(
  tests/fm-devin-harness.test.sh
  tests/fm-calm-pi-extension.test.sh
  tests/fm-captain-hold-lifecycle.test.sh
)
if [ "$mode" = lint ] && [ "$#" != 0 ]; then error 'lint accepts no arguments'; fi
for name in QUEUE RUN POLL API; do
  case "$name" in QUEUE) value=${FM_TEST_COMPUTE_QUEUE_SECS:-180} ;; RUN) value=${FM_TEST_COMPUTE_RUN_SECS:-10800} ;; POLL) value=${FM_TEST_COMPUTE_POLL_SECS:-10} ;; API) value=${FM_TEST_COMPUTE_API_SECS:-30} ;; esac
  case "$value" in ''|*[!0-9]*|0) error "FM_TEST_COMPUTE_${name}_SECS must be a positive integer" ;; esac
  printf -v "$name" '%s' "$value"
done
# An oversized snapshot is copied directly to the PC02 runner host, and that
# copy is removed on every exit path, including the exec into local admission
# where an EXIT trap never runs.
transfer_host=${FM_PC02_OFFLOAD_HOST:-pc02}
transfer_sync=${FM_PC02_OFFLOAD_SYNC_TIMEOUT_SECS:-180}
case "$transfer_sync" in ''|*[!0-9]*|0) error 'FM_PC02_OFFLOAD_SYNC_TIMEOUT_SECS must be a positive integer' ;; esac
transfer_path=
drop_transfer() {
  [ -n "$transfer_path" ] || return 0
  timeout "$API" ssh -o BatchMode=yes -o ConnectTimeout=15 "$transfer_host" \
    "rm -f $(printf '%q' "$transfer_path")" > /dev/null 2>&1 \
    || echo "fm-test-compute: could not remove the snapshot copy $transfer_host:$transfer_path" >&2
  transfer_path=
}
over_cap=0
spread_run() {
  local script i=0 pids pid status rc=0 pc01=() pc02=() bounds=()
  case " ${ARGS[*]} " in *' --changed '*) bounds=(--changed-bounds) ;; esac
  while IFS= read -r script; do
    if [ $((i % 2)) = 0 ]; then pc02+=("$script"); else pc01+=("$script"); fi
    i=$((i + 1))
  done < "$work/list"
  grep -E '^FM_TEST_QUARANTIN(ED|E_SUMMARY) ' "$work/list.err" || true
  rm -rf "$work"
  trap - EXIT
  echo "fm-test-compute: spreading the oversized selection: ${#pc02[@]} script(s) through PC02 admission, ${#pc01[@]} on PC01" >&2
  FM_PC02_OFFLOAD_LOCAL_ADMIT_WAIT_SECS=$RUN \
    "$SELF_DIR/fm-pc02-test-offload.sh" ${bounds[@]+"${bounds[@]}"} "${pc02[@]}" &
  pids=$!
  # shellcheck disable=SC2016 # expands in the child shell.
  bash -c '. "$1" || exit; FM_HEAVY_WAIT_SECS=$2 fm_heavy_admit tests:spread || exit; shift 2; exec "$@"' \
    fm-test-compute-spread "$SELF_DIR/fm-heavy-admission-lib.sh" "$RUN" \
    "$SELF_DIR/fm-test-run.sh" ${bounds[@]+"${bounds[@]}"} "${pc01[@]}" &
  pids="$pids $!"
  # shellcheck disable=SC2064 # Both child pids are fixed from here on.
  trap "kill $pids 2>/dev/null; exit 130" INT
  # shellcheck disable=SC2064
  trap "kill $pids 2>/dev/null; exit 143" TERM
  for pid in $pids; do
    wait "$pid"
    status=$?
    case "$status" in
      0) ;;
      75|77) [ "$rc" != 0 ] || rc=$status ;;
      *) rc=$status ;;
    esac
  done
  exit "$rc"
}
local_run() {
  echo "fm-test-compute: $1; falling back to local admission" >&2
  drop_transfer
  if [ "$over_cap" = 1 ] && [ "$mode" = test ] && [ "$(wc -l < "$work/list")" -gt 1 ]; then spread_run; fi
  if [ -n "${work:-}" ]; then rm -rf "$work"; fi
  if [ "$mode" = test ]; then exec "$SELF_DIR/fm-pc02-test-offload.sh" "${ARGS[@]}"; fi
  exec "$SELF_DIR/fm-pc02-test-offload.sh" --lint-partitions
}
# Preserve all semantics for unsupported commands; inspection never contacts APIs.
if [ "$mode" = test ]; then
  case " $* " in
    " --changed --exclude-family real-herdr-gated " | " --changed --exclude-family real-herdr-gated --exclude-quarantined " | " --all " | " --all --exclude-quarantined ") ;;
    *) exec "$SELF_DIR/fm-pc02-test-offload.sh" "${ARGS[@]}" ;;
  esac
fi
[ "${FM_TEST_COMPUTE_DISABLE:-}" != 1 ] && [ "${GITHUB_ACTIONS:-}" != true ] && [ "${GITLAB_CI:-}" != true ] || local_run 'hosted routing disabled'
for tool in python3 git timeout gh-axi; do command -v "$tool" >/dev/null || local_run "$tool unavailable"; done
[ -z "$(git status --porcelain)" ] || local_run 'snapshot is not committed and clean'
remote=$(git remote get-url origin 2>/dev/null) || local_run 'no source origin'
case "$remote" in
  https://github.com/*) repo=${remote#https://github.com/} ;;
  git@github.com:*) repo=${remote#git@github.com:} ;;
  *) local_run 'source is not github.com' ;;
esac
repo=${repo%.git}
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/firstmate$ ]] || local_run 'source is outside public Firstmate scope'
api() { timeout "$API" gh-axi api "$@" --full; }
base=$(git rev-parse --verify origin/main 2>/dev/null) || local_run 'origin/main unavailable'
sha=$(git rev-parse HEAD) || exit 1
git merge-base --is-ancestor "$base" "$sha" || local_run 'origin/main is not an ancestor of HEAD'
work=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-compute.XXXXXX") || exit 1
chmod 700 "$work"
run_id=; tier=; finished=0
cancel() {
  [ -n "$run_id" ] || return 0
  if [ "$tier" = github ]; then
    api POST "/repos/$repo/actions/runs/$run_id/cancel" > /dev/null 2>&1 || true
    local state attempt
    for attempt in 1 2 3 4 5 6; do
      state=$(api "/repos/$repo/actions/runs/$run_id" --jq '[.status,.conclusion] | @tsv') || return 1
      local conclusion
      IFS=$'\t' read -r state conclusion <<< "$state"
      if [ "$state" = completed ]; then
        [ "$conclusion" = cancelled ] && return 0
        return 1
      fi
      echo "fm-test-compute: waiting for owned run cancellation ($attempt/6)" >&2
      sleep "$POLL"
    done
    return 1
  else
    timeout "$API" glab api --hostname gitlab.com --method POST "projects/$project/pipelines/$run_id/cancel" > /dev/null 2>&1 || return 1
    local state attempt
    for attempt in 1 2 3 4 5 6; do
      state=$(timeout "$API" glab api --hostname gitlab.com "projects/$project/pipelines/$run_id" | python3 -c 'import json,sys; print(json.load(sys.stdin)["status"])') || return 1
      [ "$state" = canceled ] && return 0
      case "$state" in success|failed|skipped) return 1 ;; esac
      echo "fm-test-compute: waiting for owned run cancellation ($attempt/6)" >&2
      sleep "$POLL"
    done
    return 1
  fi
}
# shellcheck disable=SC2329 # Invoked by EXIT trap.
cleanup() { if [ "$finished" = 0 ]; then cancel || true; fi; drop_transfer; rm -rf "$work"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [ "$base" != "$sha" ]; then
  git bundle create "$work/source.bundle" HEAD "^$base" || local_run 'cannot bundle snapshot'
else
  : > "$work/source.bundle"
fi
if [ "$mode" = test ]; then
  list_rc=0
  "$SELF_DIR/fm-test-run.sh" "${ARGS[@]}" --list > "$work/list" 2> "$work/list.err" || list_rc=$?
  cat "$work/list.err" >&2
  [ "$list_rc" = 0 ] || local_run 'test selection cannot be listed'
  # Derive the dispatchable lane set from the runner that owns lane composition.
  "$SELF_DIR/fm-test-run.sh" --list-lanes > "$work/lane-names" || local_run 'lane listing unavailable'
  python3 - "$work/lane-names" "$work/dispatch-lanes" <<'PY' || local_run 'lane listing is not dispatchable'
import pathlib,re,sys
lanes=pathlib.Path(sys.argv[1]).read_text().splitlines()
dispatch=[l for l in lanes if re.fullmatch(r'portable-(?:parallel|serial)-[0-9]+(?:of[0-9]+)?', l)]
if not dispatch: raise SystemExit(1)
pathlib.Path(sys.argv[2]).write_text(''.join(l+'\n' for l in dispatch))
PY
  mkdir -p "$work/lanes"
  while IFS= read -r lane; do
    "$SELF_DIR/fm-test-run.sh" --list --lane "$lane" > "$work/lanes/$lane" || local_run "lane $lane cannot be listed"
  done < "$work/dispatch-lanes"
  # Split the selection into hosted portable-lane scripts and the local-only
  # remainder: the host-facility scripts above and any selected script outside
  # the portable lanes (the real-herdr-gated family). No test is omitted.
  python3 - "$work" "${NOT_HOSTED_SCRIPTS[@]}" <<'PY' || local_run 'selection cannot be split without loss'
import pathlib, sys
w=pathlib.Path(sys.argv[1]); non_hosted=set(sys.argv[2:])
listed=(w/'list').read_text().splitlines()
portable={s for f in (w/'lanes').iterdir() for s in f.read_text().splitlines() if s}
hosted=[s for s in listed if s in portable and s not in non_hosted]
(w/'selected').write_text(''.join(s+'\n' for s in hosted))
(w/'local-only').write_text(''.join(s+'\n' for s in listed if s not in hosted))
PY
else
  : > "$work/selected"
  : > "$work/local-only"
fi
lint_count=
if [ "$mode" = lint ]; then
  lint_count=$(lint_partition_count) || { echo 'fm-test-compute: canonical lint partition count unavailable; failing closed' >&2; exit 1; }
fi
if ! python3 - "$work" "$sha" "$base" "$repo" "$mode" "$lint_count" <<'PY'
import base64, collections, json, pathlib, sys
w=pathlib.Path(sys.argv[1]); sha,base,repo,mode,lint_count=sys.argv[2:]
selected=(w/'selected').read_text().splitlines()
if mode=='test':
    parts={}
    for f in sorted((w/'lanes').iterdir()):
        scripts=[s for s in f.read_text().splitlines() if s in selected]
        if scripts: parts[f.name]=scripts
    assert collections.Counter(s for v in parts.values() for s in v)==collections.Counter(selected), 'selected tests do not exactly partition into portable lanes'
else:
    parts={f'lint-{n}':[] for n in range(1,int(lint_count)+1)}
p=dict(version=1,sha=sha,base=base,repo=repo,kind=mode,partitions=parts,bundle=base64.b64encode((w/'source.bundle').read_bytes()).decode())
(w/'payload.json').write_text(json.dumps(p,separators=(',',':')))
PY
then local_run 'selection cannot be distributed without loss'; fi
# An oversized bundle cannot ride the dispatch input. It is transferred to the
# PC02 runner host just before dispatch, once an idle self-hosted runner is
# known, and that copy is removed after the run.
[ "$(wc -c < "$work/payload.json")" -lt 60000 ] || over_cap=1
if [ "$mode" = test ] && ! python3 -c 'import json,sys; raise SystemExit(not json.load(open(sys.argv[1]))["partitions"])' "$work/payload.json"; then
  local_run 'test selection has no hosted-capable partitions'
fi
metadata=$(api "/repos/$repo" --jq '[.private,.default_branch] | @tsv') || local_run 'source visibility unavailable'
IFS=$'\t' read -r private default_branch <<< "$metadata"
[ "$private" = false ] && [[ "$default_branch" =~ ^[A-Za-z0-9_./-]+$ ]] || local_run 'private or unverified source: hosted relay forbidden'
runner_label=; saturated=0
# Each dispatch gets a fresh request id so discovery never finds a cancelled run.
# The runner input is sent only when routing to self-hosted, so a hosted dispatch
# is unchanged and a workflow without that input refuses it as tier-unavailable.
prepare_dispatch() {
  request_id=$(python3 -c 'import uuid; print(uuid.uuid4().hex)')
  python3 - "$work" "$default_branch" "$request_id" "$runner_label" <<'PY'
import json,pathlib,sys
w=pathlib.Path(sys.argv[1]); ref,rid,label=sys.argv[2:]
p=json.load(open(w/'payload.json'))
inputs=dict(snapshot=(w/'payload.json').read_text(),request_id=rid,partitions=json.dumps(list(p['partitions'])))
if label: inputs['runner']=label
(w/'dispatch.json').write_text(json.dumps(dict(ref=ref,inputs=inputs)))
PY
}
repo_has_queued_runs() {
  local count
  count=$(api "/repos/$repo/actions/runs?status=queued&per_page=1" --jq '.total_count' 2>/dev/null) || return 1
  [[ "$count" =~ ^[0-9]+$ ]] && [ "$count" -gt 0 ]
}
idle_runner_label() {
  local labels switch
  labels=$(api "/repos/$repo/actions/runners?per_page=100" --jq '.runners[] | select(.status == "online" and (.busy | not)) | .labels[].name' 2>/dev/null) || return 1
  if ! grep -Fxq fm-pc02 <<< "$labels"; then
    # Only an asleep host is worth waiting for; an awake host whose runner is
    # busy or offline falls back immediately.
    [ "${FM_PC02_WAKE_CI:-1}" != 0 ] || return 1
    [ -x "$SELF_DIR/fm-pc02-wake.sh" ] || return 1
    [ "$("$SELF_DIR/fm-pc02-wake.sh" status --if-managed --quiet 2>/dev/null)" = asleep ] || return 1
    "$SELF_DIR/fm-pc02-wake.sh" ensure --if-managed --quiet || return 1
    local wait=${FM_PC02_CI_RUNNER_WAIT:-90} waited=0
    case "$wait" in '' | *[!0-9]*) wait=90 ;; esac
    while [ "$waited" -lt "$wait" ]; do
      labels=$(api "/repos/$repo/actions/runners?per_page=100" --jq '.runners[] | select(.status == "online" and (.busy | not)) | .labels[].name' 2>/dev/null) || return 1
      grep -Fxq fm-pc02 <<< "$labels" && break
      sleep 5
      waited=$((waited + 5))
    done
    grep -Fxq fm-pc02 <<< "$labels" || return 1
  fi
  switch=$(timeout "$API" "$SELF_DIR/fm-pc02-personal-use.sh" status 2>/dev/null) || return 1
  [ "$switch" = off ] || return 1
  echo fm-pc02
}
# Run-level status can read queued while jobs hold runners, and a job's
# started_at is set even if it never ran, so only job status and runner decide.
# Returns 0 when any job is admitted, 1 when none is, 2 when unobservable.
run_admitted() {
  local count
  count=$(api "/repos/$repo/actions/runs/$run_id/jobs?per_page=100" --jq '[.jobs[] | select(.status == "in_progress" or .status == "completed" or ((.runner_name // "") != ""))] | length') || return 2
  [[ "$count" =~ ^[0-9]+$ ]] || return 2
  [ "$count" -gt 0 ]
}
# 75 means the tier could not produce a verdict and falls back; remaining
# hosted faults fail closed with 77 so a gate can tell infrastructure from a
# test or lint verdict.
indeterminate() { echo "fm-test-compute: $1; failing closed" >&2; return 77; }
verify_results() {
  python3 - "$work" "$sha" "${1:-}" <<'PY'
import json,pathlib,sys
w=pathlib.Path(sys.argv[1]); p=json.load(open(w/'payload.json'))
found={}
for f in (w/'results').rglob('result.json'):
    r=json.load(open(f)); k=r['partition']
    assert k not in found and r['sha']==sys.argv[2] and r['version']==1
    assert r['scripts']==p['partitions'][k]
    found[k]=r
    if r['exit']!=0: print(f'Hosted partition failed: {k}',file=sys.stderr); sys.exit(1)
missing=set(p['partitions'])-set(found)
if missing:
    if sys.argv[3]:
        jobs=json.load(open(sys.argv[3]))
        if not found and any(j.get('failure_reason')=='ci_quota_exceeded' and not j.get('started_at') for j in jobs):
            print('GitLab free compute quota unavailable before execution',file=sys.stderr); sys.exit(75)
    print('missing hosted partition receipts: '+' '.join(sorted(missing)),file=sys.stderr)
    sys.exit(76)
print('receipts: verified\nhead: '+sys.argv[2])
PY
}
try_github() {
  tier=github
  api "/repos/$repo/actions/workflows/test-compute.yml" --jq '.state' > "$work/workflow-state" 2>/dev/null || return 75
  [ "$(cat "$work/workflow-state")" = active ] || return 75
  # A dispatch confirmed accepted (ambiguous=0) is never duplicated. A
  # transport-ambiguous POST may race the next tier when no run is listed.
  local ambiguous=0
  if ! api POST "/repos/$repo/actions/workflows/test-compute.yml/dispatches" --input "$work/dispatch.json" > "$work/dispatch.out" 2>&1; then
    # A definitive HTTP rejection did not accept work; transport ambiguity may have.
    if grep -Eq 'HTTP (401|402|403|404|422|429)|^code: (FORBIDDEN|NOT_FOUND|UNAUTHORIZED|UNPROCESSABLE_ENTITY|RATE_LIMITED)$' "$work/dispatch.out"; then return 75; fi
    # Look for the run by request id within the queue bound before deciding.
    ambiguous=1
    echo 'fm-test-compute: GitHub dispatch outcome is ambiguous; looking for the run' >&2
  fi
  local start now state conclusion row admitted=0
  start=$(date +%s)
  while :; do
    row=$(api "/repos/$repo/actions/workflows/test-compute.yml/runs?event=workflow_dispatch&per_page=100" --jq ".workflow_runs[] | select(.display_title == \"fm-test-compute-$request_id\") | [.id,.status,.conclusion] | @tsv") || { indeterminate 'GitHub run discovery request failed'; return; }
    if [ -n "$row" ]; then
      IFS=$'\t' read -r run_id state conclusion <<< "$row"
      [[ "$run_id" =~ ^[0-9]+$ ]] || { indeterminate 'GitHub returned an invalid run id'; return; }
      echo "fm-test-compute: https://github.com/$repo/actions/runs/$run_id ($state)" >&2
      break
    fi
    now=$(date +%s)
    # An accepted dispatch may still start, so only an ambiguous POST falls
    # back; an accepted but undiscovered run stays fail-closed, never duplicated.
    if [ "$((now-start))" -ge "$QUEUE" ]; then
      [ "$ambiguous" = 1 ] || { indeterminate "GitHub dispatch was accepted but no run appeared within ${QUEUE}s"; return; }
      echo "fm-test-compute: GitHub dispatch outcome stayed ambiguous and no run appeared within ${QUEUE}s; treating as not started" >&2
      return 75
    fi
    sleep "$POLL"
  done
  start=$(date +%s)
  while :; do
    row=$(api "/repos/$repo/actions/runs/$run_id" --jq '[.status,.conclusion] | @tsv') || { indeterminate "GitHub run observation failed for run $run_id"; return; }
    IFS=$'\t' read -r state conclusion <<< "$row"
    [ "$state" != completed ] || break
    now=$(date +%s)
    case "$state" in queued|waiting|requested|pending)
      if [ "$admitted" = 0 ] && [ "$((now-start))" -ge "$QUEUE" ]; then
        run_admitted
        case $? in
          0) admitted=1 ;;
          1)
            cancel || { indeterminate "GitHub run $run_id cancellation was not confirmed"; return; }
            finished=1; saturated=1; return 75 ;;
          *) indeterminate "GitHub job observation failed for run $run_id"; return ;;
        esac
      fi ;;
    esac
    if [ "$((now-start))" -ge "$RUN" ]; then
      if cancel; then
        indeterminate "GitHub run $run_id exceeded ${RUN}s"
      else
        indeterminate "GitHub run $run_id exceeded ${RUN}s and cancellation was not confirmed"
      fi
      return
    fi
    sleep "$POLL"
  done
  finished=1
  case "$conclusion" in startup_failure|action_required) return 75 ;; esac
  timeout "$API" gh-axi run download "$run_id" -R "$repo" --dir "$work/results" > /dev/null || { indeterminate "GitHub evidence download failed for run $run_id"; return; }
  verify_results
  case $? in 0) ;; 1) return 1 ;; *) return 77 ;; esac
  [ "$conclusion" = success ] || { indeterminate "GitHub run $run_id finished $conclusion with verified receipts"; return; }
}
try_gitlab() {
  tier=gitlab; run_id=; finished=0
  command -v glab >/dev/null || return 75
  timeout "$API" glab auth status --hostname gitlab.com > /dev/null 2>&1 || return 75
  local info empty ref state start now job_id
  project=${FM_TEST_COMPUTE_GITLAB_PROJECT:-sean.morden1993/firstmate-ci}
  [[ "$project" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 75
  project=${project//\//%2F}
  info=$(timeout "$API" glab api --hostname gitlab.com "projects/$project") || return 75
  empty=$(printf '%s' "$info" | python3 -c 'import json,sys; print(str(json.load(sys.stdin)["empty_repo"]).lower())') || return 75
  if [ "$empty" = true ]; then
    python3 - "$ROOT" "$work" <<'PY'
import json,pathlib,sys
root,w=map(pathlib.Path,sys.argv[1:])
(w/'bootstrap.json').write_text(json.dumps(dict(branch='firstmate-compute',commit_message='ci: bootstrap public Firstmate compute relay',actions=[dict(action='create',file_path='.gitlab-ci.yml',content=(root/'.github/workflows/test-compute.gitlab.template').read_text())])))
PY
    timeout "$API" glab api --hostname gitlab.com --method POST "projects/$project/repository/commits" --input "$work/bootstrap.json" > /dev/null || { indeterminate 'GitLab bootstrap commit failed'; return; }
    ref=firstmate-compute
  else
    ref=firstmate-compute
    timeout "$API" glab api --hostname gitlab.com "projects/$project/repository/branches/$ref" > /dev/null 2>&1 || return 75
  fi
  python3 - "$work" "$ref" <<'PY'
import json,pathlib,sys
w=pathlib.Path(sys.argv[1]); p=json.load(open(w/'payload.json'))
(w/'gitlab.json').write_text(json.dumps(dict(ref=sys.argv[2],variables=[dict(key='FM_COMPUTE_SNAPSHOT',value=(w/'payload.json').read_text()),dict(key='FM_COMPUTE_REPO',value=p['repo'])])))
PY
  if ! timeout "$API" glab api --hostname gitlab.com --method POST "projects/$project/pipeline" --input "$work/gitlab.json" > "$work/pipeline.json" 2> "$work/gitlab-error"; then
    if grep -Eq '(HTTP |status code: |status: )(400|401|402|403|404|422|429)' "$work/gitlab-error"; then return 75; fi
    # glab emits some definitive API rejections as a map without HTTP status.
    # Match the structured server refusal, never a transport timeout or 5xx.
    if python3 - "$work/pipeline.json" <<'PY_REJECTION'
import json,sys
try:
    p=json.load(open(sys.argv[1]))
    refused=p.get('message',{}).get('base',[])
    sys.exit(0 if 'Insufficient permissions to set pipeline variables' in refused else 1)
except (ValueError,AttributeError):
    sys.exit(1)
PY_REJECTION
    then return 75; fi
    indeterminate 'GitLab pipeline dispatch outcome is ambiguous'; return
  fi
  run_id=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$work/pipeline.json") || { indeterminate 'GitLab returned an invalid pipeline response'; return; }
  [[ "$run_id" =~ ^[0-9]+$ ]] || { indeterminate 'GitLab returned an invalid pipeline id'; return; }
  echo "fm-test-compute: GitLab pipeline $run_id in ${project//%2F/\/}" >&2
  start=$(date +%s)
  while :; do
    state=$(timeout "$API" glab api --hostname gitlab.com "projects/$project/pipelines/$run_id" | python3 -c 'import json,sys; print(json.load(sys.stdin)["status"])') || { indeterminate "GitLab pipeline $run_id status unavailable"; return; }
    case "$state" in success|failed|canceled|skipped) break ;; esac
    now=$(date +%s)
    case "$state" in pending|created|manual|scheduled|waiting_for_resource)
      if [ "$((now-start))" -ge "$QUEUE" ]; then cancel || { indeterminate "GitLab pipeline $run_id cancellation was not confirmed"; return; }; finished=1; return 75; fi ;;
    esac
    if [ "$((now-start))" -ge "$RUN" ]; then
      if cancel; then
        finished=1
        echo "fm-test-compute: GitLab run exceeded ${RUN}s; falling back to local admission" >&2
        return 75
      fi
      indeterminate "GitLab run exceeded ${RUN}s and cancellation was not confirmed"; return
    fi
    sleep "$POLL"
  done
  finished=1
  timeout "$API" glab api --hostname gitlab.com "projects/$project/pipelines/$run_id/jobs?per_page=100" > "$work/jobs.json" || { indeterminate "GitLab job listing failed for pipeline $run_id"; return; }
  python3 - "$work/jobs.json" <<'PY' > "$work/jobs" || { indeterminate "GitLab returned an invalid job listing for pipeline $run_id"; return; }
import json,sys
for j in json.load(open(sys.argv[1])):
    if j.get('artifacts_file'): print(j['id'])
PY
  mkdir -p "$work/results"
  while IFS= read -r job_id; do
    [[ "$job_id" =~ ^[0-9]+$ ]] || { indeterminate 'GitLab returned an invalid job id'; return; }
    timeout "$API" glab api --hostname gitlab.com "projects/$project/jobs/$job_id/artifacts" > "$work/$job_id.zip" || { indeterminate "GitLab artifact download failed for job $job_id"; return; }
    python3 - "$work" "$job_id" <<'PY' || { indeterminate "GitLab artifact extraction failed for job $job_id"; return; }
import pathlib,sys,zipfile
w=pathlib.Path(sys.argv[1]); out=w/'results'/sys.argv[2]; out.mkdir()
with zipfile.ZipFile(w/(sys.argv[2]+'.zip')) as z:
    for name in z.namelist():
        rel=pathlib.PurePosixPath(name)
        if rel.is_absolute() or '..' in rel.parts or rel.name not in ('result.json','run.log'): continue
        target=out.joinpath(*rel.parts); target.parent.mkdir(parents=True,exist_ok=True)
        target.write_bytes(z.read(name))
PY
  done < "$work/jobs"
  local result_rc
  verify_results "$work/jobs.json"
  result_rc=$?
  if [ "$result_rc" = 76 ]; then
    echo 'fm-test-compute: GitLab returned incomplete receipts; falling back to local admission' >&2
    return 75
  fi
  [ "$result_rc" = 0 ] || return "$result_rc"
  [ "$state" = success ] || { indeterminate "GitLab pipeline $run_id finished $state without a failing receipt"; return; }
}
if [ "$over_cap" = 1 ]; then
  command -v ssh >/dev/null 2>&1 || local_run 'snapshot exceeds dispatch input limit and ssh is unavailable'
  runner_label=$(idle_runner_label) || local_run 'snapshot exceeds dispatch input limit and no idle PC02 runner is available'
  # shellcheck disable=SC2016 # remote expansion: the PC02 shell resolves $HOME.
  remote_home=$(timeout "$API" ssh -o BatchMode=yes -o ConnectTimeout=15 "$transfer_host" 'printf %s "$HOME"' 2>/dev/null) \
    || local_run 'snapshot exceeds dispatch input limit and PC02 is unreachable'
  remote_home=${remote_home%$'\r'}
  case "$remote_home" in /*) ;; *) local_run 'snapshot exceeds dispatch input limit and PC02 reported no home directory' ;; esac
  transfer_dir=$remote_home/.fm-test-compute-transfer
  transfer_id=$(python3 -c 'import uuid; print(uuid.uuid4().hex)') || exit 1
  transfer_path=$transfer_dir/$transfer_id.bundle
  if ! timeout "$API" ssh -o BatchMode=yes -o ConnectTimeout=15 "$transfer_host" \
      "mkdir -p $(printf '%q' "$transfer_dir") && chmod 700 $(printf '%q' "$transfer_dir")" > /dev/null 2>&1 \
    || ! timeout "$transfer_sync" ssh -o BatchMode=yes -o ConnectTimeout=15 "$transfer_host" \
      "cat > $(printf '%q' "$transfer_path") && test -s $(printf '%q' "$transfer_path")" < "$work/source.bundle" > /dev/null 2>&1; then
    local_run 'snapshot exceeds dispatch input limit and the PC02 transfer failed'
  fi
  python3 - "$work" "$transfer_path" <<'PY'
import json,pathlib,sys
w=pathlib.Path(sys.argv[1]); p=json.load(open(w/'payload.json'))
p['bundle']=''; p['transfer']=sys.argv[2]
(w/'payload.json').write_text(json.dumps(p,separators=(',',':')))
PY
  [ "$(wc -c < "$work/payload.json")" -lt 60000 ] || local_run 'snapshot plan exceeds dispatch input limit'
  echo "fm-test-compute: oversized snapshot transferred to $transfer_host; routing to self-hosted label $runner_label" >&2
elif repo_has_queued_runs && runner_label=$(idle_runner_label); then
  echo "fm-test-compute: repository has queued runs; routing to idle self-hosted label $runner_label" >&2
fi
prepare_dispatch
try_github
rc=$?
# A transferred snapshot can only run on the PC02 runner that holds its copy,
# so a fallback there is local admission, never GitLab or a second hosted try.
if [ "$rc" = 75 ] && [ "$over_cap" = 1 ]; then
  local_run 'transferred snapshot needs the PC02 runner'
fi
# Only a confirmed saturation cancel reroutes; other 75s keep the tier order.
if [ "$rc" = 75 ] && [ "$saturated" = 1 ] && [ -z "$runner_label" ] && runner_label=$(idle_runner_label); then
  run_id=; finished=0
  echo "fm-test-compute: hosted runners saturated; routing to idle self-hosted label $runner_label" >&2
  prepare_dispatch
  try_github
  rc=$?
fi
if [ "$rc" = 75 ]; then
  run_id=; finished=1
  echo 'fm-test-compute: GitHub unavailable; trying GitLab' >&2
  try_gitlab
  rc=$?
fi
if [ "$rc" = 75 ]; then
  run_id=; finished=1
  rm -rf "$work"
  local_run 'hosted tiers unavailable'
fi
# Complete the selection on the existing local admission path only after the
# hosted subset succeeded; a local-only failure is still the routed result.
if [ "$rc" = 0 ] && [ -s "$work/local-only" ]; then
  local_scripts=()
  while IFS= read -r script; do local_scripts+=("$script"); done < "$work/local-only"
  "$SELF_DIR/fm-pc02-test-offload.sh" "${local_scripts[@]}"
  rc=$?
fi
# Re-emit the selection's quarantine markers that --list keeps off stdout.
if [ -s "$work/list.err" ]; then
  grep -E '^FM_TEST_QUARANTIN(ED|E_SUMMARY) ' "$work/list.err" || true
fi
# Print test evidence on failure too; never turn a failing hosted suite green.
if [ -d "$work/results" ]; then
  while IFS= read -r log; do cat "$log"; done < <(find "$work/results" -name run.log -type f | LC_ALL=C sort)
fi
if [ "$rc" = 0 ]; then printf 'result: success\nhead: %s\n' "$sha"; fi
exit "$rc"
