#!/usr/bin/env bash
# Drive bin/fm-capacity.sh's lane count against a disposable home that holds one
# live ship, one captain-held ship, and one engineer-held ship, under two PATH
# layouts:
#   hosted : the tasks-axi launcher's bin dir is on PATH (as the test's own
#            `command -v tasks-axi` finds it) but node is NOT on the base path
#            and NOT in that launcher's bin dir - the GitHub-runner layout the
#            bug report describes.
#   fixed  : the same, plus node's own directory (exactly what the change adds).
# Oracle, from bin/fm-capacity.sh's header and bin/fm-afk-contract.sh: "a done
# or failed record, an unknown record whose endpoint is gone, and a
# captain-held record hold no lane" and "only a captain hold frees the seat".
# So a home with live ship-0, captain-held held-ship, and engineer-held
# queued-ship must read lanes=2. A hold read that cannot answer must never free
# a seat, so the hosted layout is expected to read lanes=3.
set -u
ROOT={run-worktree}
CAPACITY=$ROOT/bin/fm-capacity.sh
BASE_PATH=${FM_PROBE_BASE:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-hold-probe.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

home=$TMP/home
mkdir -p "$home/state" "$home/config" "$home/data"
cat > "$home/.tasks.toml" <<'TOML'
backend = "markdown"

[markdown]
path = "data/backlog.md"
done_keep = 10
TOML
cat > "$home/data/backlog.md" <<'BACKLOG'
# Backlog

## In flight
- [ ] held-ship - work held for the captain (kind: ship) (since 2026-11-20) (hold: fm-hold-v1:cmVhc29u) (hold-kind: captain)
- [ ] queued-ship - work held for engineering (kind: ship) (since 2026-11-20) (hold: fm-hold-v1:cmVhc29u) (hold-kind: engineer)

## Queued

## Done
BACKLOG

fakebin=$TMP/fakebin
mkdir -p "$fakebin"
printf '#!/usr/bin/env bash\necho Darwin\n' > "$fakebin/uname"
cat > "$fakebin/sysctl" <<'SH'
#!/usr/bin/env bash
case "$2" in
  vm.loadavg) echo "{ 0.50 1.00 1.00 }" ;;
  kern.memorystatus_level) echo 60 ;;
  hw.logicalcpu) echo 8 ;;
esac
SH
printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/getconf"
cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-panes) printf '%%live-pane\n' ;;
  list-windows) printf "can't find session: absent\n" >&2; exit 1 ;;
  *) exit 1 ;;
esac
SH
cat > "$fakebin/df" <<'SH'
#!/usr/bin/env bash
echo "Filesystem 1024-blocks Used Available Capacity Mounted"
echo "/dev/fake 999999999 1 20971520 1% /"
SH
chmod +x "$fakebin"/*

for id in ship-0 held-ship queued-ship; do
  cat > "$home/state/$id.meta" <<META
window=%live-pane
worktree=$home
project=$home
kind=ship
mode=no-mistakes
META
  printf 'working [at=1700000000]: busy\n' > "$home/state/$id.status"
done
printf '5\n' > "$home/config/lane-capacity"

TASKS_AXI_DIR=$(dirname "$(command -v tasks-axi)")
NODE_DIR=$(dirname "$(command -v node)")
echo "base path:              $BASE_PATH"
echo "tasks-axi launcher dir: $TASKS_AXI_DIR"
echo "node dir:               $NODE_DIR"
echo "node beside launcher:   $([ -x "$TASKS_AXI_DIR/node" ] && echo yes || echo no)"
echo "node reachable from base path: $(PATH="$BASE_PATH" bash -c 'command -v node || echo no')"
echo

echo '### layout: hosted (base path + tasks-axi launcher dir, no node dir)'
PATH="$fakebin:$BASE_PATH:$TASKS_AXI_DIR" FM_HOME="$home" "$CAPACITY" 2>&1 | sed 's/^/  /'
echo
echo '### layout: fixed (base path + tasks-axi launcher dir + node dir)'
PATH="$fakebin:$BASE_PATH:$TASKS_AXI_DIR:$NODE_DIR" FM_HOME="$home" "$CAPACITY" 2>&1 | sed 's/^/  /'
echo
echo '### raw captain-held read through the shipped helper, both layouts'
for layout in hosted fixed; do
  if [ "$layout" = hosted ]; then p="$fakebin:$BASE_PATH:$TASKS_AXI_DIR"; else p="$fakebin:$BASE_PATH:$TASKS_AXI_DIR:$NODE_DIR"; fi
  echo "  [$layout]"
  PATH="$p" FM_HOME="$home" bash -c '
    . '"$ROOT"'/bin/fm-tasks-axi-lib.sh
    . '"$ROOT"'/bin/fm-backlog-transition-lib.sh
    fm_backlog_row_list '"$home"'/data --state held --fields hold_kind 2>&1 | sed "s/^/    /"
    echo "    row-list exit=${PIPESTATUS[0]}"' 2>&1
done
