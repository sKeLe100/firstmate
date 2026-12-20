#!/usr/bin/env bash
# tests/fm-host-resource-guard.test.sh - runs the offline host resource guard
# suite (tests/fm-host-resource-guard.test.py) against bin/fm-host-resource-guard.py.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }
exec python3 -I "$ROOT/tests/fm-host-resource-guard.test.py" "$ROOT/bin/fm-host-resource-guard.py"
