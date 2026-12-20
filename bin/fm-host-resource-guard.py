#!/usr/bin/env python3
"""Host resource guard (captain 2026-12-12): one check before every worker launch,
PC02/PC01 test offload and no-mistakes validation start.

  check --host pc01|pc02 --kind worker|test|validation|qwen [--heavy] [--json]
      Prints one verdict line, `allow` (optionally `allow (unknown: ...)`) or
      `refuse: <reason>`, exit 0 / 1. --json prints the verdict and every fact read.
  hook (default with no args)
      Claude PreToolUse hook (Bash). Denies bin/fm-spawn.sh launches, PC02 test
      offload (fm-pc02-test-offload.sh) and no-mistakes run starts (axi run|retry|
      rerun, bare or via fm-nm-host.sh exec) when the check refuses.

Rules (parts as chosen 2026-12-12):
  1 PC02 personal use: any PC02 job (host pc02, or kind qwen) needs
    `fm-pc02-personal-use.sh status` == off; on or unreadable refuses.
  2 Qwen busy: llama-swap /running non-empty AND a live client (an open no-mistakes
    agent invocation on a qwen model on either host, or a live worker pane on a
    pc02-llamaswap model) refuses any further PC02 job (second Qwen job, and a
    PC02 test/validation overlapping it - FM-20261209-pc02-test-overlap-01).
  3 Lanes: validation refuses when the host's non-terminal runs >= its max
    (config/validation-hosts); worker refuses when working (or unknown-status)
    worker panes on both PCs >= config/lane-capacity. Idle, done, parked and
    blocked panes keep their place but hold no lane; unknown or unrecognised
    statuses count conservatively so a lane is never silently freed. Live = run
    with an open agent invocation younger than
    FM_HOST_GUARD_LIVE_MAX_AGE (default 6h); worker pane with an agent process.
    Qwen/PC02 checks still read every pane regardless of status, and the
    all-pane pc01/pc02 totals stay complete for any other consumer.
  3b Pane cap (captain 2026-12-19, RAM budget): a worker launch refuses once the open
    worker panes on both PCs (every pane with an agent and a task, idle, done, parked
    and blocked included) reach config/pane-ceiling (first number; default 14). Idle
    panes still hold no lane. A same-task --relaunch is exempt, as it is for the
    host-memory floor. Unreadable snapshot = unknown, never a refusal.
  4 Plex: PC01 heavy work (test, validation, or --heavy) refuses while the PC01
    Plex server reports any transcode session.
  Only part 1 refuses on an unreadable source; any other unreadable source is
  reported `unknown` and does not refuse. The Plex token is read inside this
  process only and never printed, logged or put in a URL.

Hook stands down: FM_TASK_ID set (worker sessions), cwd outside the home,
FM_HOST_GUARD_DISABLE=1, non-Bash tools, and any parse error (allows).

Env: FM_HOST_GUARD_HOME, then FM_HOME, then `home` in the file named by
FM_HOST_GUARD_CONFIG names the guarded home directory; there is no built-in
default, and when none is configured `check` exits 2 naming the missing
setting while the hook stands down. Optional local config
config/host-resource-guard under that home (or the file named by
FM_HOST_GUARD_CONFIG) holds one `key=value` per line with # comments:
home, plex-token-file, llamaswap-url and plex-url. Environment variables
override the config keys: FM_HOST_GUARD_PLEX_TOKEN_FILE,
FM_HOST_GUARD_LLAMASWAP and FM_HOST_GUARD_PLEX. An unset token file or
llama-swap URL is reported `unknown` and never guessed; plex-url alone keeps
the local default http://127.0.0.1:32400. FM_HOST_GUARD_FAKE=<dir>
(tests: pu.out, running.json, nm-pc01.sqlite, nm-pc02.sqlite, snapshot.json,
plex-sessions.json, plex-transcode.json; a missing file = unreachable source),
FM_HOST_GUARD_NOW (epoch, tests), FM_HOST_GUARD_LIVE_MAX_AGE (seconds).
Test: tests/fm-host-resource-guard.test.py via tests/fm-host-resource-guard.test.sh.
"""
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor


def _env(name):
    value = os.environ.get(name)
    return value if value else None


def _load_guard_config():
    """Optional home-local key=value settings; absent/unreadable is empty."""
    path = _env("FM_HOST_GUARD_CONFIG")
    if not path:
        home = _env("FM_HOST_GUARD_HOME") or _env("FM_HOME")
        if home:
            path = os.path.join(home, "config", "host-resource-guard")
    if not path:
        return {}
    out = {}
    try:
        with open(path) as f:
            for line in f:
                line = line.split("#", 1)[0].strip()
                key, sep, value = line.partition("=")
                key, value = key.strip(), value.strip()
                if sep and key and value:
                    out[key] = value
    except OSError:
        pass
    return out


_CONFIG = _load_guard_config()


def _configured(env_name, config_key, default=None):
    return _env(env_name) or _CONFIG.get(config_key) or default


HOME = _env("FM_HOST_GUARD_HOME") or _env("FM_HOME") or _CONFIG.get("home") or None
FAKE = _env("FM_HOST_GUARD_FAKE")
LLAMASWAP = _configured("FM_HOST_GUARD_LLAMASWAP", "llamaswap-url")
PLEX = _configured("FM_HOST_GUARD_PLEX", "plex-url", "http://127.0.0.1:32400")
PLEX_TOKEN_FILE = _configured("FM_HOST_GUARD_PLEX_TOKEN_FILE", "plex-token-file")
LIVE_MAX_AGE = int(os.environ.get("FM_HOST_GUARD_LIVE_MAX_AGE", "21600"))
TERMINAL = ("completed", "failed", "cancelled", "checks_passed", "ci_monitor_interrupted", "handed_off")
NON_WORKING = ("idle", "done", "parked", "blocked")
HOSTS = ("pc01", "pc02")
KINDS = ("worker", "test", "validation", "qwen")


def now():
    return int(os.environ.get("FM_HOST_GUARD_NOW") or time.time())


def fake(name):
    p = os.path.join(FAKE, name)
    return p if os.path.exists(p) else None


def fake_json(name):
    p = fake(name)
    if not p:
        raise OSError("unreachable (fake)")
    with open(p) as f:
        return json.load(f)


# ---------------------------------------------------------------- readers
# Each returns (value, None) or (None, "<short reason>"); never raises.

def read_pu():
    if not HOME:
        return None, "home unset"
    try:
        if FAKE:
            p = fake("pu.out")
            out, rc = (open(p).read(), 0) if p else ("", 1)
        else:
            r = subprocess.run([os.path.join(HOME, "bin", "fm-pc02-personal-use.sh"), "status"],
                               capture_output=True, text=True, timeout=20, cwd=HOME)
            out, rc = r.stdout, r.returncode
        s = out.strip().split()
        if rc == 0 and s and s[0] in ("on", "off"):
            return s[0], None
        return None, "status unreadable"
    except (OSError, subprocess.TimeoutExpired) as e:
        return None, f"status unreadable ({type(e).__name__})"


def read_running():
    try:
        if FAKE:
            d = fake_json("running.json")
        elif not LLAMASWAP:
            return None, "llama-swap URL unset"
        else:
            with urllib.request.urlopen(LLAMASWAP.rstrip("/") + "/running", timeout=5) as r:
                d = json.load(r)
        return [x.get("model") or "?" for x in d.get("running") or [] if isinstance(x, dict)], None
    except Exception as e:
        return None, f"llama-swap unreachable ({type(e).__name__})"


RUNS_SQL = r"""
import json, sqlite3, sys
db, terminal, cutoff = sys.argv[1], tuple(json.loads(sys.argv[2])), int(sys.argv[3])
c = sqlite3.connect('file:' + db + '?mode=ro', uri=True)
m = ','.join('?' * len(terminal))
rows = c.execute('select r.id, r.branch, r.awaiting_agent_since, '
  '(select count(*) from agent_invocations a where a.run_id = r.id and a.completed_at is null and a.started_at >= ?), '
  '(select count(*) from agent_invocations a where a.run_id = r.id and a.completed_at is null and a.started_at >= ? '
  " and lower(coalesce(a.model,'') || ' ' || coalesce(a.configured_model,'')) like '%qwen%') "
  'from runs r where r.status not in (' + m + ')', (cutoff, cutoff) + terminal).fetchall()
print(json.dumps({'active': len(rows), 'live': sum(1 for r in rows if r[3]),
                  'qwen_live': sum(1 for r in rows if r[4]), 'branches': [r[1] for r in rows if r[3]]}))
"""


def validation_hosts():
    """{name: (nm_home, ssh or '', max)} from config/validation-hosts."""
    cfg = {}
    if HOME:
        try:
            for line in open(os.path.join(HOME, "config", "validation-hosts")):
                k, _, v = line.split("#", 1)[0].strip().partition("=")
                if v:
                    cfg[k.strip()] = v.strip()
        except OSError:
            pass
    out = {}
    for role in ("primary", "overflow"):
        n = cfg.get(role + "_name")
        if n:
            try:
                mx = int(cfg.get(role + "_max", ""))
            except ValueError:
                mx = None
            out[n] = (cfg.get(role + "_nm_home", ""), cfg.get(role + "_ssh", ""), mx)
    return out


def read_runs(host):
    cutoff = now() - LIVE_MAX_AGE
    if not HOME and not FAKE:
        return None, "home unset"
    home, ssh, mx = validation_hosts().get(host, ("", "", None))
    try:
        if FAKE:
            db = fake(f"nm-{host}.sqlite")
            if not db:
                return None, "state unreadable"
            cmd, inp = [sys.executable, "-I", "-c", RUNS_SQL, db, json.dumps(TERMINAL), str(cutoff)], None
        elif not home:
            return None, f"{host} nm home unconfigured (config/validation-hosts)"
        elif ssh:
            q = lambda s: "'" + s.replace("'", "'\\''") + "'"
            cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", ssh,
                   "python3 - " + " ".join(q(a) for a in (home + "/state.sqlite", json.dumps(TERMINAL), str(cutoff)))]
            inp = RUNS_SQL
        else:
            cmd, inp = [sys.executable, "-I", "-c", RUNS_SQL, home + "/state.sqlite", json.dumps(TERMINAL), str(cutoff)], None
        r = subprocess.run(cmd, input=inp, capture_output=True, text=True, timeout=20)
        d = json.loads(r.stdout) if r.returncode == 0 else None
        if not isinstance(d, dict):
            return None, "state unreadable"
        d["max"] = mx
        return d, None
    except (OSError, ValueError, subprocess.TimeoutExpired) as e:
        return None, f"state unreadable ({type(e).__name__})"


RELAUNCH = False  # set by hook() for a same-task --relaunch; exempts the pane cap only


def pane_ceiling():
    try:
        for line in open(os.path.join(HOME, "config", "pane-ceiling")):
            line = line.split("#", 1)[0].strip()
            if line:
                return int(line.split()[0])
    except (OSError, ValueError, IndexError):
        return 14
    return 14


def lane_target():
    try:
        for line in open(os.path.join(HOME, "config", "lane-capacity")):
            line = line.split("#", 1)[0].strip()
            if line:
                return int(line.split()[0])
    except (OSError, ValueError, IndexError):
        pass
    return None


def read_workers():
    """Worker panes per machine from fm-resource-snapshot.sh --json.

    pc01/pc02/qwen_live/tasks count every pane with an agent and task, so
    Qwen/PC02 logic and any memory or CPU reader of these facts keep seeing
    idle panes. The *_working, *_unknown and *_idle fields split those panes by
    agent_status for the lane check: known non-working statuses are idle, done,
    parked and blocked; working counts; unknown (or any unrecognised) status
    counts conservatively so an unreadable agent state never silently frees a
    lane.
    """
    if not HOME and not FAKE:
        return None, "home unset"
    try:
        if FAKE:
            d = fake_json("snapshot.json")
        else:
            r = subprocess.run([os.path.join(HOME, "bin", "fm-resource-snapshot.sh"), "--home", HOME, "--json"],
                               capture_output=True, text=True, timeout=60, cwd=HOME)
            d = json.loads(r.stdout)
        models = {w.get("task"): w.get("model") or "" for w in d.get("workers") or []}
        out = {"pc01": 0, "pc02": 0, "qwen_live": 0, "tasks": [],
               "pc01_working": 0, "pc02_working": 0,
               "pc01_unknown": 0, "pc02_unknown": 0,
               "pc01_idle": 0, "pc02_idle": 0}
        for p in d.get("panes") or []:
            task, agent = p.get("task") or "-", p.get("agent") or "-"
            if task == "-" or agent == "-":
                continue
            m = models.get(task, "")
            on_pc02 = m.startswith("pc02-llamaswap") or (p.get("machine") or "").upper() == "PC02"
            host = "pc02" if on_pc02 else "pc01"
            out[host] += 1
            if m.startswith("pc02-llamaswap"):
                out["qwen_live"] += 1
            out["tasks"].append(task)
            status = p.get("agent_status")
            if status == "working":
                out[host + "_working"] += 1
            elif status in NON_WORKING:
                out[host + "_idle"] += 1
            else:
                out[host + "_unknown"] += 1
        return out, None
    except Exception as e:
        return None, f"worker snapshot unreadable ({type(e).__name__})"


def read_plex():
    try:
        if FAKE:
            sess, tc = fake_json("plex-sessions.json"), fake_json("plex-transcode.json")
        elif not PLEX_TOKEN_FILE:
            return None, "Plex token file unset"
        else:
            with open(PLEX_TOKEN_FILE) as f:
                tok = f.read().strip()

            def get(path):
                req = urllib.request.Request(PLEX.rstrip("/") + path,
                                             headers={"X-Plex-Token": tok, "Accept": "application/json"})
                with urllib.request.urlopen(req, timeout=5) as r:
                    return json.load(r)
            sess, tc = get("/status/sessions"), get("/transcode/sessions")
        mc = sess.get("MediaContainer") or {}
        meta = mc.get("Metadata") or []
        listed = int((tc.get("MediaContainer") or {}).get("size") or 0)
        in_sessions = sum(1 for m in meta if m.get("TranscodeSession") or any(
            pt.get("decision") == "transcode" for md in m.get("Media") or [] for pt in md.get("Part") or []))
        return {"sessions": len(meta), "transcodes": max(listed, in_sessions)}, None
    except Exception as e:  # token never in the message: only the exception class name
        return None, f"Plex unreachable ({type(e).__name__})"


# ---------------------------------------------------------------- check

def check(host, kind, heavy=False):
    pc02_job = host == "pc02" or kind == "qwen"
    plex_job = host == "pc01" and kind != "qwen" and (heavy or kind in ("test", "validation"))
    jobs = {}
    if pc02_job:
        jobs.update(pu=read_pu, running=read_running, workers=read_workers,
                    runs_pc01=lambda: read_runs("pc01"), runs_pc02=lambda: read_runs("pc02"))
    if kind == "validation":
        jobs["runs_" + host] = lambda: read_runs(host)
    if kind == "worker":
        jobs["workers"] = read_workers
    if plex_job:
        jobs["plex"] = read_plex
    with ThreadPoolExecutor(max_workers=max(1, len(jobs))) as ex:
        futs = {k: ex.submit(f) for k, f in jobs.items()}
        res = {k: f.result() for k, f in futs.items()}
    facts = {k: (v if v is not None else "unknown") for k, (v, _) in res.items()}
    errs = {k: e for k, (_, e) in res.items() if e}
    refuse, unknown = [], [f"{k}: {e}" for k, e in errs.items() if k != "pu"]

    # Part 1
    if pc02_job:
        pu, e = res["pu"]
        if pu != "off":
            refuse.append(f"PC02 personal use is {pu or 'unreadable'}; PC02 is the captain's while it is on")
    # Part 2
    if pc02_job and not refuse:
        running = res["running"][0]
        clients = sum((res[k][0] or {}).get("qwen_live", 0) for k in ("runs_pc01", "runs_pc02", "workers"))
        facts["qwen_clients"] = clients
        if running and clients:
            refuse.append(f"Qwen already loaded and working on PC02 ({', '.join(running)}; {clients} live client(s))")
    # Part 3
    if kind == "validation":
        runs = res["runs_" + host][0]
        if runs and runs.get("max") is not None and runs["active"] >= runs["max"]:
            refuse.append(f"{host} validation slots full ({runs['active']}/{runs['max']} non-terminal runs, "
                          f"{runs['live']} with a live agent)")
    if kind == "worker":
        w, tgt = res["workers"][0], lane_target()
        facts["lane_target"] = tgt
        if w:
            working = w["pc01_working"] + w["pc02_working"]
            counted_unknown = w["pc01_unknown"] + w["pc02_unknown"]
            idle = w["pc01_idle"] + w["pc02_idle"]
            facts["lanes_working"] = working
            facts["lanes_unknown"] = counted_unknown
            facts["lanes_idle"] = idle
        if w and tgt is not None and working + counted_unknown >= tgt:
            refuse.append(f"worker lanes full ({w['pc01_working']} PC01 + {w['pc02_working']} PC02 working, "
                          f"{counted_unknown} unknown counted, {idle} idle of {tgt})")
        elif tgt is None:
            unknown.append("lane_target: config/lane-capacity unreadable")
        if w:
            open_panes = w["pc01"] + w["pc02"]
            cap = pane_ceiling()
            facts["panes_open"] = open_panes
            facts["pane_ceiling"] = cap
            if not RELAUNCH and open_panes >= cap:
                refuse.append(f"open worker panes at the cap ({open_panes} of {cap}, idle and finished panes count; "
                              f"they hold no lane but still hold memory); close finished panes or ask the captain")
    # Part 4
    if plex_job:
        plex = res["plex"][0]
        if plex and plex["transcodes"]:
            refuse.append(f"PC01 Plex is transcoding ({plex['transcodes']} session(s)); heavy PC01 work holds")
    if refuse:
        line = "refuse: " + "; ".join(refuse)
    else:
        line = "allow" + (f" (unknown: {'; '.join(unknown)})" if unknown else "")
    return {"verdict": "refuse" if refuse else "allow", "line": line, "host": host, "kind": kind,
            "heavy": heavy, "facts": facts, "unknown": unknown}


# ---------------------------------------------------------------- hook

NM_START = re.compile(r"(?:\bno-mistakes\b|\bfm-nm-host\.sh\s+exec\b)[^;&|\n]*?\b(?:axi\s+(?:run|retry|rerun)|rerun)\b")


def targets(cmd):
    """[(host, kind, heavy)] alternatives for one command; any one allowing is enough."""
    if re.search(r"\bfm-spawn\.sh\b", cmd) and not re.search(r"fm-spawn\.sh\s+(--help|-h)\b", cmd):
        if re.search(r"pc02-llamaswap|--model[= ]\S*qwen", cmd, re.I):
            return [("pc02", "qwen", False)]
        return [("pc01", "worker", False)]
    if re.search(r"\bfm-pc02-test-offload\.sh\b", cmd) and not re.search(r"offload\.sh\s+(--help|-h)\b", cmd):
        return [("pc02", "test", False)]
    if NM_START.search(cmd):
        m = re.search(r"--host[= ](pc01|pc02)\b", cmd)
        if m:
            return [(m.group(1), "validation", False)]
        if "fm-nm-host.sh" in cmd:  # router picks a host: either one passing is enough
            return [("pc01", "validation", False), ("pc02", "validation", False)]
        return [("pc01", "validation", False)]
    return []


def hook(p):
    if os.environ.get("FM_HOST_GUARD_DISABLE") == "1" or os.environ.get("FM_TASK_ID"):
        return None
    if not HOME:
        return None
    guard_home = os.path.realpath(HOME)
    cwd = os.path.realpath(p.get("cwd") or "")
    if cwd != guard_home and not cwd.startswith(guard_home + os.sep):
        return None
    if p.get("tool_name") != "Bash":
        return None
    cmd = (p.get("tool_input") or {}).get("command") or ""
    alts = targets(cmd)
    if not alts:
        return None
    global RELAUNCH
    RELAUNCH = bool(re.search(r"fm-spawn\.sh\b[^;&|\n]*\s--relaunch\b", cmd))
    lines = []
    for host, kind, heavy in alts:
        r = check(host, kind, heavy)
        if r["verdict"] == "allow":
            return None
        lines.append(f"{host} {kind}: {r['line']}")
    return ("Host resource guard: " + " | ".join(lines)
            + ". Wait for the resource to clear or pick another host; only the captain can waive this.")


def main(argv):
    if argv and argv[0] == "check":
        if not HOME:
            print("host-resource-guard: home is not configured; set FM_HOST_GUARD_HOME or FM_HOME "
                  "(or home= in FM_HOST_GUARD_CONFIG)", file=sys.stderr)
            return 2
        args, host, kind = argv[1:], None, None
        try:
            host = args[args.index("--host") + 1]
            kind = args[args.index("--kind") + 1]
        except (ValueError, IndexError):
            pass
        if host not in HOSTS or kind not in KINDS:
            print("usage: fm-host-resource-guard.py check --host pc01|pc02 --kind worker|test|validation|qwen "
                  "[--heavy] [--json]", file=sys.stderr)
            return 2
        r = check(host, kind, "--heavy" in args)
        print(json.dumps(r) if "--json" in args else r["line"])
        return 0 if r["verdict"] == "allow" else 1
    if argv and argv[0] not in ("hook",):
        print(__doc__.strip().split("\n\n")[1], file=sys.stderr)
        return 2
    try:
        ev = json.load(sys.stdin)
        why = hook(ev)
    except Exception:
        return 0
    if why:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                                 "permissionDecisionReason": why}}))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
