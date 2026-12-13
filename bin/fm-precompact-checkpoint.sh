#!/usr/bin/env bash
# PreCompact hook: write a non-blocking compaction checkpoint under state/.
# Records open wake queue rows (list only, never ack), open decisions, and in-flight tasks.
# Always exits 0; bounded runtime; never blocks or fails compaction.
set -u

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
mkdir -p "$STATE" 2>/dev/null || echo "fm-precompact-checkpoint: failed to create state dir $STATE" >&2

TS="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="$STATE/precompact-checkpoint-$TS.json"

# Open wake queue rows: read .wake-queue directly, never ack or mutate
WAKE_QUEUE="$STATE/.wake-queue"
WAKE_ROWS="[]"
if [ -f "$WAKE_QUEUE" ]; then
  WAKE_ROWS="$(awk -F'\t' 'NF>=5 { printf "{\"seq\":%s,\"ts\":\"%s\",\"kind\":\"%s\"}\n",$2,$1,$3 }' "$WAKE_QUEUE" | jq -s . 2>/dev/null)"
  if [ -z "$WAKE_ROWS" ] || [ "$WAKE_ROWS" = "null" ]; then
    echo "fm-precompact-checkpoint: failed to parse $WAKE_QUEUE, falling back to []" >&2
    WAKE_ROWS="[]"
  fi
fi

# Open decisions: bounded read of needs-decision lines from status files (never ack)
DECISIONS="$(find "$STATE" -maxdepth 1 -name '*.status' -exec grep -l 'needs-decision' {} + 2>/dev/null | head -20 | while read -r f; do
  grep 'needs-decision' "$f" 2>/dev/null | tail -3
done | jq -R . | jq -s . 2>/dev/null)"
if [ -z "$DECISIONS" ] || [ "$DECISIONS" = "null" ]; then
  echo "fm-precompact-checkpoint: failed to collect open decisions, falling back to []" >&2
  DECISIONS="[]"
fi

# Tasks in flight: every state/<id>.meta
IN_FLIGHT="$(find "$STATE" -maxdepth 1 -name '*.meta' -printf '%f\n' 2>/dev/null | sed 's/\.meta$//' | jq -R . | jq -s . 2>/dev/null)"
if [ -z "$IN_FLIGHT" ] || [ "$IN_FLIGHT" = "null" ]; then
  echo "fm-precompact-checkpoint: failed to collect tasks in flight, falling back to []" >&2
  IN_FLIGHT="[]"
fi

write_checkpoint_atomic() {
  local src=$1 tmp
  tmp=$(mktemp "$STATE/.precompact-checkpoint.XXXXXX" 2>/dev/null) || return 1
  if chmod 600 "$tmp" 2>/dev/null && cat "$src" > "$tmp" 2>/dev/null && mv -f "$tmp" "$OUT" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

JSON_TRANSPORT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/fm-precompact-checkpoint.XXXXXX" 2>/dev/null)"
if [ -n "$JSON_TRANSPORT_DIR" ]; then
  trap 'rm -rf "$JSON_TRANSPORT_DIR"' EXIT
  WAKE_ROWS_FILE="$JSON_TRANSPORT_DIR/wake.json"
  DECISIONS_FILE="$JSON_TRANSPORT_DIR/decisions.json"
  IN_FLIGHT_FILE="$JSON_TRANSPORT_DIR/inflight.json"
  OUT_FILE="$JSON_TRANSPORT_DIR/out.json"
  printf '%s\n' "$WAKE_ROWS" > "$WAKE_ROWS_FILE"
  printf '%s\n' "$DECISIONS" > "$DECISIONS_FILE"
  printf '%s\n' "$IN_FLIGHT" > "$IN_FLIGHT_FILE"

  if ! jq -n \
    --arg ts "$TS" \
    --slurpfile wake "$WAKE_ROWS_FILE" \
    --slurpfile decisions "$DECISIONS_FILE" \
    --slurpfile inflight "$IN_FLIGHT_FILE" \
    '{timestamp:$ts, wake_queue:$wake[0], open_decisions:$decisions[0], tasks_in_flight:$inflight[0]}' \
    > "$OUT_FILE" 2>/dev/null; then
    echo "fm-precompact-checkpoint: jq failed, writing empty checkpoint to $OUT" >&2
    printf '{}\n' > "$OUT_FILE"
  fi
  write_checkpoint_atomic "$OUT_FILE" \
    || echo "fm-precompact-checkpoint: failed to write checkpoint atomically to $OUT" >&2
else
  echo "fm-precompact-checkpoint: failed to create temp transport dir, writing empty checkpoint to $OUT" >&2
  tmp=$(mktemp "$STATE/.precompact-checkpoint.XXXXXX" 2>/dev/null || true)
  if [ -n "$tmp" ]; then
    if ! { chmod 600 "$tmp" 2>/dev/null && printf '{}\n' > "$tmp" 2>/dev/null && mv -f "$tmp" "$OUT" 2>/dev/null; }; then
      rm -f "$tmp" 2>/dev/null || true
    fi
  fi
fi

exit 0
