#!/usr/bin/env python3
"""Build a quota-axi cache-format snapshot for live scenarios.

Usage: make-quota-fixture.py <out.json> '<spec-json>'

spec-json is {"providers": {"agy": ["gemini_5h:behind", ...], "claude":
["five_hour:ahead", ...]}}. Each window spec is id:pace[:elapsed_fraction].
cycle length comes from the window id (5h suffix / five_hour = 5 hours,
everything else = 7 days). pace ahead|behind|on_pace sets percent used
relative to the elapsed fraction of the cycle, so quota-axi's own pace
computation (reserve = remaining - time remaining) produces that status.
"""
import json
import sys
import time

FIVE_HOURS = 18_000
WEEK = 7 * 24 * 60 * 60

PROVIDER_META = {
    "agy": ("Antigravity", "cli", "Pro"),
    "claude": ("Claude", "oauth", None),
    "codex": ("Codex", "oauth", None),
}


def cycle_for(window_id):
    return FIVE_HOURS if window_id.endswith("_5h") or window_id == "five_hour" else WEEK


def iso(epoch):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(epoch))


def build_window(spec, now):
    parts = spec.split(":")
    window_id, pace = parts[0], parts[1]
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
    return {
        "id": window_id,
        "label": window_id,
        "kind": "session" if cycle == FIVE_HOURS else "weekly",
        "percentUsed": round(used, 2),
        "percentRemaining": round(100 - used, 2),
        "startsAt": iso(starts),
        "resetsAt": iso(resets),
        "windowSeconds": cycle,
    }


def main():
    out, spec = sys.argv[1], json.loads(sys.argv[2])
    now = int(time.time())
    providers = []
    for provider_id, specs in spec["providers"].items():
        label, source, plan = PROVIDER_META.get(provider_id, (provider_id, "cli", None))
        entry = {
            "provider": provider_id,
            "label": label,
            "source": source,
            "state": {
                "status": "fresh",
                "stale": False,
                "sourcesTried": [source],
                "refreshedAt": iso(now),
            },
            "windows": [build_window(s, now) for s in specs],
        }
        if plan:
            entry["plan"] = plan
        providers.append(entry)
    with open(out, "w", encoding="utf-8") as handle:
        json.dump({"schemaVersion": 3, "providers": providers}, handle, indent=2)


if __name__ == "__main__":
    main()
