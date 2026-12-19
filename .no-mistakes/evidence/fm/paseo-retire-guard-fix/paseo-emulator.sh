#!/usr/bin/env bash
# Stateful local emulator of the documented Paseo CLI JSON contract.
# Used only to drive the real firstmate Paseo adapter (bin/backends/paseo.sh)
# on a Linux host where the macOS-only Paseo app is unavailable.
set -u

STATE="${FM_LAB_PASEO_STATE:?}"
LOG="${FM_LAB_PASEO_LOG:?}"
printf '%s\n' "$*" >>"$LOG"

cmd=${1:-}
[ "$#" -gt 0 ] && shift

case "$cmd" in
-v)
  printf '0.9.2\n'
  ;;
status)
  printf '%s\n' '{"localDaemon":"running","connectedDaemon":"reachable"}'
  ;;
start)
  ;;
workspace)
  sub=${1:-}
  [ "$#" -gt 0 ] && shift
  case "$sub" in
  ls)
    jq -c '.workspaces' "$STATE"
    ;;
  archive)
    id=${1:-}
    printf 'archive %s\n' "$id" >>"$LOG"
    jq -c --arg id "$id" '.archived = ((.archived // []) + [.workspaces[] | select(.workspaceId == $id)]) | .workspaces = [.workspaces[] | select(.workspaceId != $id)] | .terminals = [.terminals[] | select(.workspaceId != $id)]' "$STATE" >"$STATE.new" && mv "$STATE.new" "$STATE"
    ;;
  create)
    printf 'unsupported workspace create\n' >&2
    exit 1
    ;;
  *)
    printf 'unsupported workspace subcommand: %s\n' "$sub" >&2
    exit 1
    ;;
  esac
  ;;
terminal)
  sub=${1:-}
  [ "$#" -gt 0 ] && shift
  case "$sub" in
  ls)
    jq -c '.terminals' "$STATE"
    ;;
  kill)
    id=${1:-}
    printf 'kill %s\n' "$id" >>"$LOG"
    jq -c --arg id "$id" '.terminals = [.terminals[] | select(.id != $id)]' "$STATE" >"$STATE.new" && mv "$STATE.new" "$STATE"
    ;;
  *)
    printf 'unsupported terminal subcommand: %s\n' "$sub" >&2
    exit 1
    ;;
  esac
  ;;
ls)
  if [ "$(jq -r '.failAgents // false' "$STATE")" = "true" ]; then
    printf 'emulated paseo ls --json failure\n' >&2
    exit 1
  fi
  jq -c '.agents' "$STATE"
  ;;
project)
  sub=${1:-}
  [ "$#" -gt 0 ] && shift
  case "$sub" in
  ls)
    jq -c '.projects' "$STATE"
    ;;
  delete)
    id=${1:-}
    printf 'delete %s\n' "$id" >>"$LOG"
    jq -c --arg id "$id" '.projects = [.projects[] | select(.projectId != $id)]' "$STATE" >"$STATE.new" && mv "$STATE.new" "$STATE"
    ;;
  *)
    printf 'unsupported project subcommand: %s\n' "$sub" >&2
    exit 1
    ;;
  esac
  ;;
*)
  printf 'unsupported paseo command: %s\n' "$cmd" >&2
  exit 1
  ;;
esac
