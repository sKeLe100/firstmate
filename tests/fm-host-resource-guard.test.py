#!/usr/bin/env python3
"""Offline tests for fm-host-resource-guard.py; every live read is stubbed via FM_HOST_GUARD_FAKE.
Run: python3 -I tests/fm-host-resource-guard.test.py [<guard-path>]"""
import json, os, sqlite3, subprocess, sys, tempfile, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
G = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.path.join(ROOT, "bin", "fm-host-resource-guard.py")
F, C = [], [0]
NOW = 1797134000


def check(n, c, d=""):
    C[0] += 1
    if not c:
        F.append(n); print("FAIL", n, d)


def home():
    d = tempfile.mkdtemp(prefix="hrg-"); os.makedirs(d + "/config"); os.makedirs(d + "/fake")
    open(d + "/config/validation-hosts", "w").write("primary_name=pc01\nprimary_max=2\noverflow_name=pc02\noverflow_ssh=pc02\noverflow_max=4\n")
    open(d + "/config/lane-capacity", "w").write("# cap\n3\n")
    return d


def put(d, name, obj):
    p = os.path.join(d, "fake", name)
    if obj is None:
        os.path.exists(p) and os.remove(p)
    else:
        open(p, "w").write(obj if isinstance(obj, str) else json.dumps(obj))


def db(d, host, runs):
    """runs: [(status, [(started_at, completed_at, model)])]"""
    p = os.path.join(d, "fake", f"nm-{host}.sqlite")
    os.path.exists(p) and os.remove(p)
    c = sqlite3.connect(p)
    c.execute("create table runs (id text, branch text, status text, awaiting_agent_since integer)")
    c.execute("create table agent_invocations (id text, run_id text, started_at integer, completed_at integer, model text, configured_model text)")
    for i, (st, invs) in enumerate(runs):
        c.execute("insert into runs values (?,?,?,?)", (f"r{i}", f"b{i}", st, None))
        for j, (s, e, m) in enumerate(invs):
            c.execute("insert into agent_invocations values (?,?,?,?,?,?)", (f"a{i}{j}", f"r{i}", s, e, m, None))
    c.commit(); c.close()


def base(d):
    """Quiet fleet: personal use off, llama-swap empty, no runs, one PC01 worker, Plex direct play."""
    put(d, "pu.out", "off\n"); put(d, "running.json", {"running": []})
    db(d, "pc01", []); db(d, "pc02", [])
    put(d, "snapshot.json", {"workers": [{"task": "w1", "model": "claude-opus-5-5"}],
                             "panes": [{"machine": "PC01", "task": "w1", "agent": "claude", "agent_status": "working"}]})
    put(d, "plex-sessions.json", {"MediaContainer": {"size": 1, "Metadata": [{"Player": {"state": "playing"}, "Media": [{"Part": [{"decision": "directplay"}]}]}]}})
    put(d, "plex-transcode.json", {"MediaContainer": {"size": 0}})


def env(d, **kw):
    e = {k: v for k, v in os.environ.items() if not k.startswith("FM_")}
    e.update(dict(FM_HOST_GUARD_HOME=d, FM_HOST_GUARD_FAKE=d + "/fake", FM_HOST_GUARD_NOW=str(NOW)))
    e.update(kw)
    return e


def clean_env(**kw):
    e = {k: v for k, v in os.environ.items() if not k.startswith("FM_")}
    e.update(kw)
    return e


def module_call(d, expr, **kw):
    e = env(d)
    e["FM_HOST_GUARD_FAKE"] = ""
    e.update(kw)
    code = ("import importlib.util,json,sys;"
            "s=importlib.util.spec_from_file_location('g',sys.argv[1]);"
            "g=importlib.util.module_from_spec(s);s.loader.exec_module(g);"
            "print(json.dumps(eval(sys.argv[2])))")
    p = subprocess.run([sys.executable, "-I", "-c", code, G, expr],
                       capture_output=True, text=True, env=e)
    return p.stdout.strip(), p.stderr.strip()


def json_server(routes, seen=None):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if seen is not None:
                seen.append(self.headers.get("X-Plex-Token"))
            body = routes.get(self.path)
            if body is None:
                self.send_response(404)
                self.end_headers()
                return
            raw = json.dumps(body).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def log_message(self, *args):
            pass

    srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, srv.server_address[1]


def run(d, host, kind, *extra, **kw):
    p = subprocess.run([sys.executable, "-I", G, "check", "--host", host, "--kind", kind, *extra],
                       capture_output=True, text=True, env=env(d, **kw))
    return p.returncode, p.stdout.strip()


def hook(d, cmd, cwd=None, tool="Bash", raw=None, **kw):
    ev = raw if raw is not None else json.dumps({"cwd": cwd or d, "tool_name": tool, "tool_input": {"command": cmd}})
    p = subprocess.run([sys.executable, "-I", G], input=ev, capture_output=True, text=True, env=env(d, **kw))
    o = json.loads(p.stdout) if p.stdout.strip() else None
    return o["hookSpecificOutput"]["permissionDecisionReason"] if o else None


d = home(); base(d)
# quiet fleet
for h, k in (("pc01", "worker"), ("pc01", "test"), ("pc01", "validation"), ("pc02", "qwen"), ("pc02", "test"), ("pc02", "validation")):
    rc, out = run(d, h, k)
    check(f"quiet fleet allows {h} {k}", rc == 0 and out == "allow", out)

# Part 1: personal use
put(d, "pu.out", "on\n")
for h, k in (("pc02", "qwen"), ("pc02", "test"), ("pc02", "validation"), ("pc02", "worker"), ("pc01", "qwen")):
    rc, out = run(d, h, k)
    check(f"P1 personal use on refuses {h} {k}", rc == 1 and "personal use is on" in out, out)
rc, out = run(d, "pc01", "worker")
check("P1 personal use on leaves PC01 worker alone", rc == 0, out)
put(d, "pu.out", None)
rc, out = run(d, "pc02", "test")
check("P1 personal use unreadable refuses", rc == 1 and "unreadable" in out, out)
put(d, "pu.out", "garbage\n")
rc, out = run(d, "pc02", "qwen")
check("P1 personal use garbage counts unreadable", rc == 1 and "unreadable" in out, out)
put(d, "pu.out", "off\n")

# Part 2: Qwen busy
put(d, "running.json", {"running": [{"model": "qwen4-35b-a3b-164k", "state": "ready"}]})
rc, out = run(d, "pc02", "qwen")
check("P2 loaded but no live client allows", rc == 0, out)
db(d, "pc01", [("running", [(NOW - 60, None, "pc02-llamaswap/qwen4-35b-a3b-164k")])])
rc, out = run(d, "pc02", "qwen")
check("P2 loaded + live nm qwen agent refuses second qwen", rc == 1 and "Qwen already loaded and working" in out, out)
rc, out = run(d, "pc02", "test")
check("P2 PC02 test refused while Qwen works", rc == 1 and "Qwen" in out, out)
db(d, "pc01", [("running", [(NOW - 60, NOW - 30, "qwen4")])])
check("P2 finished invocation is not a live client", run(d, "pc02", "qwen")[0] == 0)
db(d, "pc01", [("running", [(NOW - 7 * 3600, None, "qwen4")])])
check("P2 stale open invocation (>6h) is not live", run(d, "pc02", "qwen")[0] == 0)
db(d, "pc01", [])
put(d, "snapshot.json", {"workers": [{"task": "q", "model": "pc02-llamaswap/qwen4-35b-a3b-164k"}],
                         "panes": [{"machine": "PC01", "task": "q", "agent": "opencode", "agent_status": "working"}]})
rc, out = run(d, "pc02", "qwen")
check("P2 live qwen worker pane counts as client", rc == 1 and "1 live client" in out, out)
put(d, "snapshot.json", {"workers": [{"task": "q", "model": "pc02-llamaswap/qwen4"}],
                         "panes": [{"machine": "PC01", "task": "q", "agent": "-", "agent_status": "unknown"}]})
check("P2 exited qwen worker pane is not a client", run(d, "pc02", "qwen")[0] == 0)
put(d, "running.json", {"running": []})
db(d, "pc02", [("running", [(NOW - 60, None, "qwen4")])])
check("P2 llama-swap empty allows even with a client row", run(d, "pc02", "qwen")[0] == 0)
db(d, "pc02", [])
put(d, "running.json", None)
rc, out = run(d, "pc02", "qwen")
check("P2 llama-swap unreachable reports unknown, allows", rc == 0 and "unknown" in out and "llama-swap" in out, out)
put(d, "running.json", {"running": []}); base(d)

# Part 3: lanes
db(d, "pc01", [("running", [(NOW - 60, None, "claude")]), ("fixing", []), ("completed", [(NOW - 60, None, "x")])])
rc, out = run(d, "pc01", "validation")
check("P3 PC01 slots full (2 non-terminal of 2) refuses", rc == 1 and "2/2" in out and "1 with a live agent" in out, out)
db(d, "pc01", [("running", []), ("failed", []), ("cancelled", [])])
check("P3 terminal runs do not count", run(d, "pc01", "validation")[0] == 0)
db(d, "pc02", [("running", [])] * 4)
rc, out = run(d, "pc02", "validation")
check("P3 PC02 slots full refuses", rc == 1 and "pc02 validation slots full (4/4" in out, out)
os.remove(d + "/fake/nm-pc01.sqlite")
rc, out = run(d, "pc01", "validation")
check("P3 sqlite unreadable -> unknown, allows", rc == 0 and "unknown" in out, out)
base(d)
panes = [{"machine": "PC01", "task": f"w{i}", "agent": "claude", "agent_status": "working"} for i in range(2)]
panes.append({"machine": "PC01", "task": "q", "agent": "opencode", "agent_status": "working"})
panes.append({"machine": "PC01", "task": "gone", "agent": "-", "agent_status": "unknown"})
put(d, "snapshot.json", {"workers": [{"task": "q", "model": "pc02-llamaswap/qwen4"}], "panes": panes})
rc, out = run(d, "pc01", "worker")
check("P3 worker lanes full counts PC02 rows", rc == 1 and "2 PC01 + 1 PC02 working, 0 unknown counted, 0 idle of 3" in out, out)
# Idle/done/parked/blocked panes keep their place but hold no lane; all-pane facts stay complete.
idle_panes = [
    {"machine": "PC01", "task": "w1", "agent": "claude", "agent_status": "working"},
    {"machine": "PC01", "task": "w2", "agent": "claude", "agent_status": "working"},
    {"machine": "PC01", "task": "i1", "agent": "claude", "agent_status": "idle"},
    {"machine": "PC01", "task": "d1", "agent": "claude", "agent_status": "done"},
    {"machine": "PC01", "task": "p1", "agent": "claude", "agent_status": "parked"},
    {"machine": "PC01", "task": "b1", "agent": "claude", "agent_status": "blocked"},
    {"machine": "PC02", "task": "qidle", "agent": "opencode", "agent_status": "idle"},
]
put(d, "snapshot.json", {"workers": [{"task": "qidle", "model": "pc02-llamaswap/qwen4"}], "panes": idle_panes})
rc, out = run(d, "pc01", "worker", "--json")
j = json.loads(out)
check("P3 idle/done/parked/blocked panes do not count toward lanes", rc == 0 and j["verdict"] == "allow", out)
check("P3 working panes counted separately from idle", j["facts"]["lanes_working"] == 2 and j["facts"]["lanes_idle"] == 5, out)
check("P3 idle panes still count in all-pane facts for memory/CPU/Qwen",
      j["facts"]["workers"]["pc01"] == 6 and j["facts"]["workers"]["pc02"] == 1 and j["facts"]["workers"]["qwen_live"] == 1, out)
put(d, "running.json", {"running": [{"model": "qwen4-35b-a3b-164k", "state": "ready"}]})
put(d, "snapshot.json", {"workers": [{"task": "qidle", "model": "pc02-llamaswap/qwen4"}],
                         "panes": [{"machine": "PC01", "task": "qidle", "agent": "opencode", "agent_status": "idle"}]})
rc, out = run(d, "pc02", "qwen")
check("P2 idle qwen pane still counts as a Qwen client", rc == 1 and "1 live client" in out, out)
put(d, "running.json", {"running": []})
# Working panes fill the target; the refusal names working and idle counts.
put(d, "snapshot.json", {"workers": [{"task": f"w{i}", "model": "claude"} for i in range(3)] + [{"task": "i1", "model": "claude"}],
                         "panes": [{"machine": "PC01", "task": f"w{i}", "agent": "claude", "agent_status": "working"} for i in range(3)]
                                  + [{"machine": "PC01", "task": "i1", "agent": "claude", "agent_status": "idle"}]})
rc, out = run(d, "pc01", "worker")
check("P3 working panes fill lane target", rc == 1 and "3 PC01 + 0 PC02 working, 0 unknown counted, 1 idle of 3" in out, out)
# Unknown (or missing) status counts conservatively so a lane never silently drops out.
put(d, "snapshot.json", {"workers": [{"task": "w1", "model": "claude"}, {"task": "w2", "model": "claude"}, {"task": "u1", "model": "claude"}],
                         "panes": [{"machine": "PC01", "task": "w1", "agent": "claude", "agent_status": "working"},
                                   {"machine": "PC01", "task": "w2", "agent": "claude", "agent_status": "working"},
                                   {"machine": "PC01", "task": "u1", "agent": "claude", "agent_status": "unknown"}]})
rc, out = run(d, "pc01", "worker")
check("P3 unknown-status pane counts toward lane target",
      rc == 1 and "2 PC01 + 0 PC02 working, 1 unknown counted, 0 idle of 3" in out, out)
put(d, "snapshot.json", {"workers": [{"task": "w1", "model": "claude"}, {"task": "w2", "model": "claude"}, {"task": "m1", "model": "claude"}],
                         "panes": [{"machine": "PC01", "task": "w1", "agent": "claude", "agent_status": "working"},
                                   {"machine": "PC01", "task": "w2", "agent": "claude", "agent_status": "working"},
                                   {"machine": "PC01", "task": "m1", "agent": "claude"}]})
rc, out = run(d, "pc01", "worker")
check("P3 missing-status pane counts toward lane target", rc == 1 and "1 unknown counted" in out, out)
put(d, "snapshot.json", None)
rc, out = run(d, "pc01", "worker")
check("P3 worker snapshot unreadable -> unknown, allows", rc == 0 and "unknown" in out, out)
base(d)

# Part 4: Plex
put(d, "plex-transcode.json", {"MediaContainer": {"size": 1, "TranscodeSession": [{"key": "x"}]}})
rc, out = run(d, "pc01", "test")
check("P4 transcode holds PC01 test", rc == 1 and "Plex is transcoding" in out, out)
check("P4 transcode holds PC01 validation", run(d, "pc01", "validation")[0] == 1)
check("P4 transcode holds --heavy worker", run(d, "pc01", "worker", "--heavy")[0] == 1)
check("P4 transcode leaves a light worker alone", run(d, "pc01", "worker")[0] == 0)
check("P4 transcode does not touch PC02 jobs", run(d, "pc02", "test")[0] == 0)
put(d, "plex-transcode.json", {"MediaContainer": {"size": 0}})
put(d, "plex-sessions.json", {"MediaContainer": {"Metadata": [{"TranscodeSession": {"videoDecision": "transcode"}}]}})
check("P4 transcode inside a session counts", run(d, "pc01", "test")[0] == 1)
put(d, "plex-sessions.json", {"MediaContainer": {"Metadata": [{"Media": [{"Part": [{"decision": "transcode"}]}]}]}})
check("P4 part decision transcode counts", run(d, "pc01", "test")[0] == 1)
base(d)
check("P4 direct play allows", run(d, "pc01", "test")[0] == 0)
put(d, "plex-sessions.json", None)
rc, out = run(d, "pc01", "test")
check("P4 Plex unreachable -> unknown, allows", rc == 0 and "Plex unreachable" in out, out)
base(d)
# Plex token never printed: real-mode read against a closed port with a token file
tok = os.path.join(d, "tok"); canary = "fixture-plex-canary-123"; open(tok, "w").write(canary)
e = env(d, FM_HOST_GUARD_PLEX="http://127.0.0.1:9", FM_HOST_GUARD_PLEX_TOKEN_FILE=tok)
del e["FM_HOST_GUARD_FAKE"]
p = subprocess.run([sys.executable, "-I", "-c",
                    "import importlib.util,json,sys;s=importlib.util.spec_from_file_location('g',sys.argv[1]);"
                    "g=importlib.util.module_from_spec(s);s.loader.exec_module(g);print(json.dumps(g.read_plex()))", G],
                   capture_output=True, text=True, env=e)
check("P4 token never in output", canary not in p.stdout + p.stderr and "unreachable" in p.stdout, p.stdout + p.stderr)

# PC02 unreachable (personal use read fails too, every PC02 source missing)
for n in ("pu.out", "running.json", "nm-pc02.sqlite"):
    put(d, n, None) if n != "nm-pc02.sqlite" else os.remove(d + "/fake/nm-pc02.sqlite")
for k in ("qwen", "test", "validation"):
    rc, out = run(d, "pc02", k)
    check(f"PC02 unreachable refuses {k}", rc == 1 and "unreadable" in out, out)
check("PC02 unreachable leaves PC01 validation alone", run(d, "pc01", "validation")[0] == 0)
base(d)

# --json and usage
rc, out = run(d, "pc01", "worker", "--json")
j = json.loads(out)
check("--json carries verdict and facts", rc == 0 and j["verdict"] == "allow" and j["facts"]["lane_target"] == 3, out)
check("bad kind is a usage error", run(d, "pc01", "nope")[0] == 2)


# Pane cap (captain 2026-12-19): open worker panes, idle and finished included, refuse at config/pane-ceiling
base(d)
put(d, "snapshot.json", {"workers": [], "panes": [{"machine": "PC01", "task": "t%d" % i, "agent": "opencode", "agent_status": "idle"} for i in range(14)]})
rc, out = run(d, "pc01", "worker")
check("pane cap refuses at 14 open idle panes (they hold no lane)", rc == 1 and "open worker panes at the cap (14 of 14" in out and "lanes full" not in out, out)
put(d, "snapshot.json", {"workers": [], "panes": [{"machine": "PC01", "task": "t%d" % i, "agent": "opencode", "agent_status": "idle"} for i in range(13)]})
check("pane cap allows 13 open panes", run(d, "pc01", "worker")[0] == 0)
put(d, "snapshot.json", {"workers": [], "panes": [{"machine": "PC01", "task": "t%d" % i, "agent": "opencode", "agent_status": "idle"} for i in range(14)]})
check("hook denies a fresh launch at the pane cap", hook(d, "bin/fm-spawn.sh t /p --harness claude") is not None)
check("hook exempts a same-task --relaunch from the pane cap", hook(d, "bin/fm-spawn.sh t --relaunch --harness claude") is None)
os.makedirs(d + "/config", exist_ok=True)
open(d + "/config/pane-ceiling", "w").write("20  # test\n")
check("config/pane-ceiling raises the cap", run(d, "pc01", "worker")[0] == 0)
os.remove(d + "/config/pane-ceiling")
base(d)

# hook
put(d, "pu.out", "on\n")
r = hook(d, "bin/fm-spawn.sh t /p --harness opencode --model pc02-llamaswap/qwen4-35b-a3b-164k")
check("hook denies PC02 model spawn while personal use on", r and "personal use is on" in r, r)
check("hook allows Claude spawn on PC01", hook(d, "bin/fm-spawn.sh t /p --harness claude") is None)
r = hook(d, "bin/fm-pc02-test-offload.sh --project x -- bin/fm-test.sh")
check("hook denies PC02 test offload", r and "pc02 test" in r, r)
r = hook(d, "bin/fm-nm-host.sh exec --host pc02 -- axi run --intent-file i.md")
check("hook denies forced PC02 validation", r and "pc02 validation" in r, r)
check("hook router run allowed when PC01 has a slot", hook(d, "bin/fm-nm-host.sh exec -- axi run --intent-file i.md") is None)
db(d, "pc01", [("running", [])] * 2)
r = hook(d, "bin/fm-nm-host.sh exec -- axi run --intent-file i.md")
check("hook router run denied when PC01 full and PC02 personal use on", r and "pc01 validation" in r and "pc02 validation" in r, r)
r = hook(d, "no-mistakes axi run --intent-file i.md")
check("hook denies bare run when PC01 full", r and "slots full" in r, r)
check("hook ignores status reads", hook(d, "no-mistakes axi status") is None)
check("hook ignores spawn --help", hook(d, "bin/fm-spawn.sh --help") is None)
check("hook stands down for workers", hook(d, "no-mistakes axi run", FM_TASK_ID="w") is None)
check("hook stands down outside home", hook(d, "no-mistakes axi run", cwd="/tmp") is None)
os.makedirs(d + "/sub", exist_ok=True)
r = hook(d, "no-mistakes axi run --intent-file i.md", cwd=d + "/sub")
check("hook guards a Bash cwd inside the home, not just the home root", r is not None and "pc01 validation" in r, r)
check("hook bypass env", hook(d, "no-mistakes axi run", FM_HOST_GUARD_DISABLE="1") is None)
check("hook parse error allows", hook(d, "", raw="{not json") is None)
check("hook ignores non-Bash tools", hook(d, "no-mistakes axi run", tool="Edit") is None)

# Configuration: home, Plex token location and llama-swap URL come from local
# config or env, never hard-coded; absent config skips safely and never guesses.
c = home(); base(c)
tok = os.path.join(c, "tok"); canary = "fixture-canary-plex-42"; open(tok, "w").write(canary)
seen = []
plex_srv, pport = json_server({"/status/sessions": {"MediaContainer": {"Metadata": []}},
                              "/transcode/sessions": {"MediaContainer": {"size": 0}}}, seen)
llama_srv, lport = json_server({"/running": {"running": [{"model": "qwen4"}]}})
cfg = os.path.join(c, "config", "host-resource-guard")
open(cfg, "w").write(f"# local\nplex-token-file={tok}\nplex-url=http://127.0.0.1:{pport}\n"
                     f"llamaswap-url=http://127.0.0.1:{lport}\n")
out, err = module_call(c, "g.read_plex()")
check("config reads plex-token-file and plex-url",
      json.loads(out) == [{"sessions": 0, "transcodes": 0}, None] and seen == [canary, canary]
      and canary not in out + err, out + err)
out, err = module_call(c, "g.read_running()")
check("config reads llamaswap-url", json.loads(out) == [["qwen4"], None], out + err)
open(cfg, "w").write(f"plex-token-file=/nonexistent\nplex-url=http://127.0.0.1:{pport}\n"
                     f"llamaswap-url=http://127.0.0.1:9\n")
env_tok = os.path.join(c, "envtok"); open(env_tok, "w").write("fixture-env-canary-43")
seen.clear()
out, err = module_call(c, "g.read_plex()", FM_HOST_GUARD_PLEX_TOKEN_FILE=env_tok)
check("env overrides plex-token-file config",
      json.loads(out) == [{"sessions": 0, "transcodes": 0}, None] and seen == ["fixture-env-canary-43"] * 2,
      out + err)
out, err = module_call(c, "g.read_running()", FM_HOST_GUARD_LLAMASWAP=f"http://127.0.0.1:{lport}")
check("env overrides llamaswap-url config", json.loads(out) == [["qwen4"], None], out + err)
plex_srv.shutdown(); plex_srv.server_close()
llama_srv.shutdown(); llama_srv.server_close()
c2 = home(); base(c2)
out, err = module_call(c2, "g.read_plex()", FM_HOST_GUARD_PLEX="http://127.0.0.1:9")
check("no config: Plex token file unset is unknown, never guessed",
      json.loads(out) == [None, "Plex token file unset"], out + err)
out, err = module_call(c2, "g.read_running()")
check("no config: llama-swap URL unset is unknown, never guessed",
      json.loads(out) == [None, "llama-swap URL unset"], out + err)
UNCFG = [None, "pc01 nm home unconfigured (config/validation-hosts)"]
out, err = module_call(d, "g.read_runs('pc01')")
check("validation-hosts without nm_home reports unconfigured, never guessed", json.loads(out) == UNCFG, out + err)
d4 = tempfile.mkdtemp(prefix="hrg-nohosts-")
out, err = module_call(d4, "g.read_runs('pc01')")
check("no validation-hosts file reports unconfigured, never guessed", json.loads(out) == UNCFG, out + err)
c5 = tempfile.mkdtemp(prefix="hrg-snap-"); os.makedirs(c5 + "/bin"); os.makedirs(c5 + "/config")
snap = c5 + "/bin/fm-resource-snapshot.sh"
open(snap, "w").write("#!/bin/sh\n"
                      "while [ \"$#\" -gt 0 ]; do case \"$1\" in\n"
                      "  --home) FM_HOME=$2; shift 2; continue ;; esac; shift; done\n"
                      "if [ \"$FM_HOME\" = \"%s\" ]; then\n"
                      "  echo '{\"workers\": [], \"panes\": [{\"machine\": \"PC01\", \"task\": \"t1\", \"agent\": \"claude\", \"agent_status\": \"working\"}]}'\n"
                      "else echo '{\"workers\": [], \"panes\": []}'\n"
                      "fi\n" % c5)
os.chmod(snap, 0o755)
other = tempfile.mkdtemp(prefix="hrg-snap-other-")
out, err = module_call(c5, "g.read_workers()", FM_HOME=other)
j = json.loads(out)
check("worker snapshot reads the guarded home even when FM_HOME points elsewhere",
      j[1] is None and j[0]["pc01"] == 1 and j[0]["tasks"] == ["t1"], out + err)
e = clean_env(FM_HOST_GUARD_FAKE=c2 + "/fake", FM_HOST_GUARD_NOW=str(NOW))
p = subprocess.run([sys.executable, "-I", G, "check", "--host", "pc01", "--kind", "worker"],
                   capture_output=True, text=True, env=e)
check("no configured home refuses check instead of guessing",
      p.returncode == 2 and p.stdout.strip() == "" and "FM_HOST_GUARD_HOME" in p.stderr
      and "FM_HOME" in p.stderr, p.stdout + p.stderr)
p = subprocess.run([sys.executable, "-I", G],
                   input=json.dumps({"cwd": c2, "tool_name": "Bash",
                                     "tool_input": {"command": "bin/fm-spawn.sh t /p --harness claude"}}),
                   capture_output=True, text=True, env=e)
check("no configured home skips hook safely", p.returncode == 0 and p.stdout.strip() == "",
      p.stdout + p.stderr)
c3 = home(); base(c3)
alt = os.path.join(c3, "guard.conf")
open(alt, "w").write(f"home={c3}\n")
e3 = clean_env(FM_HOST_GUARD_CONFIG=alt, FM_HOST_GUARD_FAKE=c3 + "/fake", FM_HOST_GUARD_NOW=str(NOW))
p = subprocess.run([sys.executable, "-I", G, "check", "--host", "pc01", "--kind", "worker"],
                   capture_output=True, text=True, env=e3)
check("FM_HOST_GUARD_CONFIG home= configures the home",
      p.returncode == 0 and p.stdout.strip() == "allow", p.stdout + p.stderr)
print(f"{C[0]-len(F)}/{C[0]} passed"); sys.exit(1 if F else 0)
