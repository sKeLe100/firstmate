#!/usr/bin/env python3
"""Build a quota-axi cache-format snapshot with synthetic Antigravity windows.

Usage: make-snapshot.py <out.json> <window-spec> [<window-spec> ...]

<window-spec> is id:pace[:elapsed_fraction] where pace is ahead|behind|on_pace
and elapsed_fraction is how much of the window cycle has elapsed (default 0.25).
The 5-hour and weekly cycle lengths follow quota-axi's own agy constants.
"""
import json
import sys
import time

FIVE_HOURS = 18_000
WEEK = 7 * 24 * 60 * 60


def cycle_for(window_id):
    return FIVE_HOURS if window_id.endswith("_5h") else WEEK


def build_window(spec, now):
    parts = spec.split(":")
    window_id = parts[0]
    pace = parts[1]
    elapsed_fraction = float(parts[2]) if len(parts) > 2 else 0.25
    cycle = cycle_for(window_id)
    starts = now - int(cycle * elapsed_fraction)
    resets = starts + cycle
    elapsed_percent = elapsed_fraction * 100
    if pace == "ahead":
        used = min(99, elapsed_percent + 40)
    elif pace == "behind":
        used = max(1, elapsed_percent - 15)
    elif pace == "on_pace":
        used = elapsed_percent
    else:
        raise SystemExit(f"unknown pace {pace}")
    kind = "session" if window_id.endswith("_5h") else "weekly"
    return {
        "id": window_id,
        "label": window_id,
        "kind": kind,
        "percentUsed": round(used, 2),
        "percentRemaining": round(100 - used, 2),
        "startsAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(starts)),
        "resetsAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(resets)),
        "windowSeconds": cycle,
    }


def main():
    out = sys.argv[1]
    specs = sys.argv[2:]
    now = int(time.time())
    payload = {
        "schemaVersion": 3,
        "providers": [
            {
                "provider": "agy",
                "label": "Antigravity",
                "source": "cli",
                "plan": "Pro",
                "state": {
                    "status": "fresh",
                    "stale": False,
                    "sourcesTried": ["cli"],
                    "refreshedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)),
                },
                "windows": [build_window(spec, now) for spec in specs],
            }
        ],
    }
    with open(out, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, indent=2)


if __name__ == "__main__":
    main()
