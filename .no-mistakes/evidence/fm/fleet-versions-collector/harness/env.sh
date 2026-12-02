# Source before every scenario: pins every seam to the disposable lab.
EVID=~/.no-mistakes/evidence/01M8VAVHDYS1TNEY6RRFPPXZC0
. "$EVID/lab/lab.env"
PATH="$FB:$LAB/toolsbin:$BASE_PATH"
export PATH
# The lab home is HOME too, so the collector's app.ini discovery stays inside
# the lab. gh keeps the machine's existing login through XDG_CONFIG_HOME.
export HOME="$HOME_LAB"
export XDG_CONFIG_HOME=~/.config
export FM_VERSIONS_HOME="$HOME_LAB"
export FM_VERSIONS_CONFIG="$HOME_LAB/config/versions-snapshot.json"
export FM_VERSIONS_WATCHED_TOOLS="$HOME_LAB/config/watched-tools.json"
export FM_VERSIONS_PROJECTS_DIR="$HOME_LAB/projects"
export FM_VERSIONS_PROJECTS_REG="$HOME_LAB/data/projects.md"
export FM_VERSIONS_PC02_PROJECTS_ROOT="$LAB/pc02root"
export FM_VERSIONS_GH=gh
export FM_VERSIONS_SSH="$FB/ssh"
export FM_VERSIONS_SKIP_REMOTE=1
export FM_VERSIONS_PROBE_SECS=8
export FM_VERSIONS_DEP_SECS=30
export FM_VERSIONS_BUDGET_SECS=300
export FM_VERSIONS_MAX_PROJECTS=10
export FM_LIVE_PC02_PATH="$PCFB"
unset FM_VERSIONS_STATE_DIR FM_VERSIONS_INTERVAL FM_VERSIONS_NOW FM_VERSIONS_PC02_HOST
COLLECT="$WT/bin/fm-versions-collect.sh"
READER="$WT/bin/fm-versions-snapshot.sh"
SNAP="$HOME_LAB/state/versions-snapshot.json"

forgejo_stub_start() {
  python3 "$LAB/forgejo_stub.py" "$FORGEJO_PORT" >/dev/null 2>&1 &
  echo $! > "$LAB/forgejo.pid"
  for _ in $(seq 1 50); do
    curl -qfsS --max-time 1 "http://127.0.0.1:$FORGEJO_PORT/api/v1/version" >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  return 1
}
forgejo_stub_stop() {
  [ -f "$LAB/forgejo.pid" ] || return 0
  kill "$(cat "$LAB/forgejo.pid")" 2>/dev/null || true
  rm -f "$LAB/forgejo.pid"
}
