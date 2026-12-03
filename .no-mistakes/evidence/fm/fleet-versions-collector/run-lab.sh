#!/usr/bin/env bash
# run-lab.sh <lab> [VAR=value ...] -- <command...>
# Run the versions collector/reader against the disposable lab world only.
# Every home, state, config, data, PATH, HTTP, gh, and ssh seam is pinned inside
# <lab>, so no run can reach the real fleet home, the real machine's tools, the
# network, or a real PC02.
set -eu
lab=$1
shift
extra=()
while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
  extra+=("$1")
  shift
done
[ "$#" -gt 0 ] && shift
home=$lab/home
fb=$lab/bin
jqdir=$(dirname "$(command -v jq)")
exec env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE \
  -u FM_ROOT_OVERRIDE -u FM_HOME -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS \
  -u FM_VERSIONS_PC02_HOST -u FM_VERSIONS_INTERVAL \
  "PATH=$fb:$jqdir:/usr/bin:/bin:/usr/sbin:/sbin" \
  "HOME=$lab/userhome" \
  "FM_RESOURCE_FORGEJO_INI=$lab/forgejo/custom/conf/app.ini" \
  "FM_VERSIONS_HOME=$home" \
  "FM_VERSIONS_STATE_DIR=$home/state" \
  "FM_VERSIONS_CONFIG=$home/config/versions-snapshot.json" \
  "FM_VERSIONS_WATCHED_TOOLS=$home/config/watched-tools.json" \
  "FM_VERSIONS_PROJECTS_DIR=$home/projects" \
  "FM_VERSIONS_PROJECTS_REG=$home/data/projects.md" \
  "FM_VERSIONS_PC02_PROJECTS_ROOT=$lab/pc02" \
  "FM_VERSIONS_GH=$fb/gh" \
  "FM_VERSIONS_SSH=$fb/ssh" \
  "FM_VERSIONS_PROBE_SECS=${LAB_PROBE_SECS:-5}" \
  "FM_VERSIONS_DEP_SECS=${LAB_DEP_SECS:-10}" \
  "FM_VERSIONS_BUDGET_SECS=${LAB_BUDGET_SECS:-120}" \
  "FM_VERSIONS_MAX_PROJECTS=${LAB_MAX_PROJECTS:-25}" \
  "${extra[@]}" \
  "$@"
