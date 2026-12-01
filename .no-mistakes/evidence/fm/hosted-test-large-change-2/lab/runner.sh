#!/usr/bin/env bash
# PC02 self-hosted runner emulation: a fresh clone of the public origin (which
# does NOT have the dispatched commit), then the production restore + worker
# commands, exactly as .github/workflows/test-compute.yml runs them.
set -u
LAB=${LAB}
cd "$LAB" || exit 1
DATA=$LAB/data
runner=$LAB/runner
rm -rf "$runner" "$LAB/payload.json"
git clone -q "$LAB/origin.git" "$runner" || exit 1

python3 - "$DATA/request.json" "$LAB/payload.json" <<'PY' || exit 1
import json, sys
req = json.load(open(sys.argv[1]))
payload = req['inputs']['snapshot']
open(sys.argv[2], 'w').write(payload)
PY
sha=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["sha"])' "$LAB/payload.json")

{
  echo "runner=clone-of-origin"
  echo "dispatch-runner-input=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["inputs"].get("runner","<absent>"))' "$DATA/request.json")"
  if git -C "$runner" cat-file -e "$sha" 2>/dev/null; then
    echo "oracle=FAILED-clone-already-had-commit"
  else
    echo "oracle=clone-lacks-commit"
  fi
  echo "transfer-dir-at-dispatch:"
  ls -l "$PC02HOME/.fm-test-compute-transfer" 2>&1 | sed 's/^/  /'
} > "$DATA/runner-before.log" 2>&1

export FM_TEST_COMPUTE_RUNNER_LABEL=fm-pc02
export FM_TEST_COMPUTE_DISABLE=1
export HOME=$PC02HOME
cd "$runner" || exit 1
bin/fm-test-compute.sh restore "$LAB/payload.json" > "$DATA/runner-restore.log" 2>&1
restore_rc=$?
echo "restore-rc=$restore_rc head=$(git rev-parse HEAD 2>/dev/null)" >> "$DATA/runner-restore.log"
[ "$restore_rc" = 0 ] || exit 1
{
  echo "head=$(git rev-parse HEAD)"
  echo "head-file:"; sed -n 1,2p tests/sample.test.sh 2>/dev/null
  echo "transfer-dir-at-restore:"
  ls -l "$PC02HOME/.fm-test-compute-transfer" 2>&1 | sed 's/^/  /'
} > "$DATA/runner-after-restore.log" 2>&1

mkdir -p "$runner/.out"
for part in $(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1]))["partitions"]))' "$LAB/payload.json"); do
  bin/fm-test-compute.sh worker "$part" "$runner/.out/$part" "$LAB/payload.json" \
    > "$DATA/runner-worker-$part.log" 2>&1 || exit 1
done
exit 0
