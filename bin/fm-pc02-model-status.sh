#!/usr/bin/env bash
# fm-pc02-model-status.sh - one line that says whether the PC02 model lane is
# actually generating right now, which task holds the lane, and whether that
# task's own work is finished.
#
# Why: "Qwen busy" elsewhere means a model is loaded and some task holds the
# PC02 lane (bin/fm-autonomous-pc02-lane.sh), which stays true while the model
# sits idle and while a finished worker keeps the lane. That cannot answer
# "is Qwen generating, on what, and is that work done". This script asks the
# model server itself, reads the GPU, and joins both to the lane holder and its
# current state, so the answer is measured rather than inferred.
#
# Usage:
#   fm-pc02-model-status.sh [--host HOST] [--home FIRSTMATE_HOME]
#   fm-pc02-model-status.sh --help
#
# Runs on PC01. Two bounded `ssh -n` reads to PC02 (never a wake: an asleep
# PC02 reads as unreachable), then local reads of this home's lane and crew
# state. Read-only everywhere: the remote probe only GETs and writes no temp
# file or other state on PC02.
#
#   1. llama-swap's /running (llama-swap URL default http://127.0.0.1:8080 on
#      PC02) lists loaded models and their state, and the GPU is read with
#      nvidia-smi from PATH, else /usr/lib/wsl/lib/nvidia-smi, else
#      /mnt/c/Windows/System32/nvidia-smi.exe (it is not on a non-interactive
#      ssh PATH in PC02's WSL; nothing needs installing).
#   2. For each ready model whose /running entry names a loopback `proxy`, the
#      model server's own /slots is read straight from that port. A slot with
#      is_processing true is generating. A /slots read that times out means the
#      server's main loop is inside a long prefill or batch, which is busy, not
#      idle. llama-swap's /upstream route is never used, because it can load a
#      model that has just unloaded; with no proxy named, generation is unknown.
#
# Output (stdout, exactly one line):
#   pc02-model: <verdict> · <model detail> · gpu <util>% <used>/<total> GiB · lane: <holder>
# where <verdict> is one of:
#   generating   - at least one slot is processing a request
#   busy         - the slot read timed out: a long prefill or batch is running
#   idle         - a model is loaded and every slot is idle
#   unloaded     - llama-swap answered and no model is loaded
#   unknown      - llama-swap or the slot read did not give a usable answer
#   unreachable  - PC02 did not answer ssh (asleep or off the network)
# <holder> is `free`, `held by <task> (state: <state>)` from
# bin/fm-autonomous-pc02-lane.sh and bin/fm-crew-state.sh, or `unreadable`.
# When the model is idle or unloaded while the holder's state is done, paused,
# parked, blocked, or failed, the line ends with
# `· idle holder: <task> holds the lane without using it`.
# A GPU that could not be read says `gpu unread (<reason>)`, never 0%.
#
# Exit status: 0 when evaluated (any verdict but unreachable), 3 when PC02 did
# not answer ssh, 2 on a usage error.
#
# Env overrides (tests and unusual homes):
#   FM_PC02_MODEL_STATUS_HOST       ssh target (default: $FM_PC02_WAKE_HOST, else pc02)
#   FM_PC02_MODEL_STATUS_SWAP_URL   llama-swap base URL on PC02
#                                   (default: http://127.0.0.1:8080)
#   FM_PC02_MODEL_STATUS_TIMEOUT    seconds for each remote HTTP read (default: 3)
#   FM_PC02_MODEL_STATUS_SSH_TIMEOUT  seconds for each ssh call (default: 12)
#   FM_PC02_MODEL_STATUS_SSH        ssh command (default: ssh)
#   FM_PC02_MODEL_STATUS_CREW_STATE crew-state command (default: bin/fm-crew-state.sh)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  sed -n '2,/^set -u$/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

HOST=${FM_PC02_MODEL_STATUS_HOST:-${FM_PC02_WAKE_HOST:-pc02}}
HOME_ARG=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help) usage; exit 0 ;;
    --host)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "fm-pc02-model-status.sh: --host requires a value" >&2; exit 2; }
      HOST=$2; shift 2 ;;
    --home)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "fm-pc02-model-status.sh: --home requires a path" >&2; exit 2; }
      HOME_ARG=$2; shift 2 ;;
    *) echo "fm-pc02-model-status.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done

# An ssh target is a host alias or user@host, never an option.
case "$HOST" in
  -* | *[!A-Za-z0-9._@-]*) echo "fm-pc02-model-status.sh: refusing unsafe host: $HOST" >&2; exit 2 ;;
esac

SWAP_URL=${FM_PC02_MODEL_STATUS_SWAP_URL:-http://127.0.0.1:8080}
case "$SWAP_URL" in
  http://127.0.0.1:[0-9]* | http://localhost:[0-9]*) ;;
  *) echo "fm-pc02-model-status.sh: llama-swap URL must be a loopback http URL: $SWAP_URL" >&2; exit 2 ;;
esac
case "$SWAP_URL" in *[!A-Za-z0-9.:/]*) echo "fm-pc02-model-status.sh: unsafe llama-swap URL: $SWAP_URL" >&2; exit 2 ;; esac
HTTP_TIMEOUT=${FM_PC02_MODEL_STATUS_TIMEOUT:-3}
SSH_TIMEOUT=${FM_PC02_MODEL_STATUS_SSH_TIMEOUT:-12}
for n in "$HTTP_TIMEOUT" "$SSH_TIMEOUT"; do
  case "$n" in '' | *[!0-9]*) echo "fm-pc02-model-status.sh: timeouts must be whole seconds" >&2; exit 2 ;; esac
done
SSH_BIN=${FM_PC02_MODEL_STATUS_SSH:-ssh}
CREW_STATE=${FM_PC02_MODEL_STATUS_CREW_STATE:-$SCRIPT_DIR/fm-crew-state.sh}

command -v jq >/dev/null 2>&1 || { echo "fm-pc02-model-status.sh: jq is required" >&2; exit 2; }

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

remote() {  # <script> -> runs on PC02, stdout passed through
  fm_run_timed "$SSH_TIMEOUT" "$SSH_BIN" -n -o BatchMode=yes -o ConnectTimeout=3 \
    -o ConnectionAttempts=1 "$HOST" "bash -c $(printf '%q' "$1")"
}

# --- read 1: loaded models and GPU ------------------------------------------
read1=$(remote "
printf 'RUNNING '; curl -fsS --max-time $HTTP_TIMEOUT '$SWAP_URL/running' 2>/dev/null | tr -d '\n'; printf '\n'
smi=
if command -v nvidia-smi >/dev/null 2>&1; then smi=\$(command -v nvidia-smi)
elif [ -x /usr/lib/wsl/lib/nvidia-smi ]; then smi=/usr/lib/wsl/lib/nvidia-smi
elif [ -x /mnt/c/Windows/System32/nvidia-smi.exe ]; then smi=/mnt/c/Windows/System32/nvidia-smi.exe
fi
if [ -z \"\$smi\" ]; then echo 'GPU missing-tool'
else printf 'GPU '; timeout 3 \"\$smi\" --query-gpu=utilization.gpu,memory.used,memory.total --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -d ' \r'; printf '\n'
fi
")
rc=$?
if [ "$rc" -ne 0 ] && ! printf '%s\n' "$read1" | grep -q '^RUNNING'; then
  echo "pc02-model: unreachable · PC02 did not answer ssh at $HOST (asleep or off the network)"
  exit 3
fi

running_json=$(printf '%s\n' "$read1" | sed -n 's/^RUNNING //p' | head -1)
gpu_raw=$(printf '%s\n' "$read1" | sed -n 's/^GPU //p' | head -1)

gpu_clause() {
  local util used total
  case "$gpu_raw" in
    missing-tool) echo "gpu unread (no nvidia-smi on PC02)"; return ;;
    '') echo "gpu unread (nvidia-smi gave no answer)"; return ;;
  esac
  IFS=, read -r util used total <<EOF
$gpu_raw
EOF
  case "$util$used$total" in
    '' | *[!0-9.]*) echo "gpu unread (unexpected nvidia-smi output)"; return ;;
  esac
  awk -v u="$util" -v a="$used" -v t="$total" 'BEGIN { printf "gpu %s%% %.1f/%.1f GiB\n", u, a / 1024, t / 1024 }'
}

# --- read 2: each ready model's own slots -----------------------------------
verdict=unknown
detail="llama-swap did not answer on PC02"
if [ -n "$running_json" ]; then
  if ! printf '%s' "$running_json" | jq -e 'type == "object" and (.running | type == "array") and all(.running[]; type == "object")' >/dev/null 2>&1; then
    detail="llama-swap gave an unusable /running reply"
  else
    models=$(printf '%s' "$running_json" | jq -r '.running[] | [(.model // ""), (.state // ""), (.proxy // "")] | @tsv' 2>/dev/null)
    if [ -z "$models" ]; then
      verdict=unloaded
      detail="no model loaded"
    else
      probe=
      names=
      while IFS=$'\t' read -r model state proxy; do
        case "$model" in '' | *[!A-Za-z0-9._:/-]*) model=unnamed ;; esac
        names="${names:+$names, }$model ($state)"
        [ "$state" = ready ] || continue
        case "$proxy" in
          http://127.0.0.1:[0-9]* | http://localhost:[0-9]*) ;;
          *) continue ;;
        esac
        case "$proxy" in *[!A-Za-z0-9.:/]*) continue ;; esac
        probe="${probe}printf 'SLOTS %s ' '$model'; slot_out=\$(curl -sS -w '\n%{http_code}' --max-time $HTTP_TIMEOUT '${proxy%/}/slots' 2>/dev/null); slot_rc=\$?; slot_code=\${slot_out##*\$'\n'}; slot_body=\${slot_out%\$'\n'*}; printf '%s %s ' \"\$slot_code\" \"\$slot_rc\"; printf '%s' \"\$slot_body\" | tr -d '\n'; printf '\n';"
      done <<EOF
$models
EOF
      detail="model $names"
      if [ -z "$probe" ]; then
        detail="$detail, slots unread (no ready model named a loopback proxy)"
      else
      read2=$(remote "$probe")
      gen=0 busy=0 idle=0 unread=0 decoded=
      while read -r tag model code curl_rc body; do
        [ "$tag" = SLOTS ] || continue
        if [ "$curl_rc" = 28 ]; then busy=$((busy + 1)); continue; fi
        if [ "$code" != 200 ] || ! printf '%s' "$body" | jq -e 'type == "array" and length > 0 and all(.[]; type == "object")' >/dev/null 2>&1; then
          unread=$((unread + 1)); continue
        fi
        p=$(printf '%s' "$body" | jq '[.[] | select(.is_processing == true)] | length' 2>/dev/null)
        if [ "$p" -gt 0 ]; then
          gen=$((gen + 1))
          total=$(printf '%s' "$body" | jq 'length' 2>/dev/null)
          d=$(printf '%s' "$body" | jq -r '[.[] | select(.is_processing == true) | (.next_token[0].n_decoded? // empty)] | first // empty' 2>/dev/null)
          decoded="$p/$total slots processing${d:+, $d tokens decoded}"
        else
          idle=$((idle + 1))
        fi
      done <<EOF
$read2
EOF
      if [ "$gen" -gt 0 ]; then verdict=generating; detail="$detail, $decoded"
      elif [ "$busy" -gt 0 ]; then verdict=busy; detail="$detail, slots did not answer in ${HTTP_TIMEOUT}s (long prefill or batch)"
      elif [ "$idle" -gt 0 ] && [ "$unread" -eq 0 ]; then verdict=idle; detail="$detail, every slot idle"
      else detail="$detail, slots unread (slot monitoring off or no answer)"
      fi
      fi
    fi
  fi
fi

# --- lane holder and its own state ------------------------------------------
lane_args=()
[ -n "$HOME_ARG" ] && lane_args=(--home "$HOME_ARG")
lane_out=$("$SCRIPT_DIR/fm-autonomous-pc02-lane.sh" "${lane_args[@]}" 2>/dev/null)
lane_rc=$?
holder=
case "$lane_rc:$lane_out" in
  0:free) lane="free" ;;
  1:"occupied: "*)
    holder=${lane_out#occupied: }
    cs=$( { [ -n "$HOME_ARG" ] && export FM_HOME="$HOME_ARG"; fm_run_timed 20 "$CREW_STATE" "$holder"; } 2>/dev/null | head -1)
    hstate=$(printf '%s' "$cs" | sed -n 's/^state: \([a-z-]*\).*/\1/p')
    lane="held by $holder (state: ${hstate:-unknown})"
    ;;
  *) lane="unreadable" ;;
esac

line="pc02-model: $verdict · $detail · $(gpu_clause) · lane: $lane"
if [ -n "$holder" ]; then
  case "$verdict:${hstate:-}" in
    idle:done | idle:paused | idle:parked | idle:blocked | idle:failed | \
    unloaded:done | unloaded:paused | unloaded:parked | unloaded:blocked | unloaded:failed)
      line="$line · idle holder: $holder holds the lane without using it" ;;
  esac
fi
printf '%s\n' "$line"
exit 0
