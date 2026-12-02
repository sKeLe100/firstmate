#!/usr/bin/env bash
# Build a disposable lab that drives the real fleet versions collector/reader.
# Nothing here is written outside $LAB; the collector source stays the gate worktree.
set -eu

WT=${1:?usage: setup.sh <worktree>}
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-versions-live.XXXXXX")
HOME_LAB="$LAB/home"
FB="$LAB/fb"            # PC01 fixture boundary stubs (fake ssh, maybe gh/curl)
PCFB="$LAB/fb-pc02"     # PATH for the fake PC02 host
mkdir -p "$HOME_LAB"/{state,config,data,projects} "$FB" "$PCFB" "$LAB/pc02root" "$LAB/tools"

# --- watched tools: real binaries, plus one that isn't installed -------------
cat > "$HOME_LAB/config/watched-tools.json" <<'EOF'
{"tools":[
 {"name":"gh","command":"gh","version_args":["--version"],"published":{"source":"github","repo":"cli/cli"}},
 {"name":"fm-nope-tool","command":"fm-nope-tool","version_args":["--version"]}
]}
EOF

# --- configured entries: a real runtime and a service nothing installs ------
cat > "$HOME_LAB/config/versions-snapshot.json" <<'EOF'
{"interval_seconds":86400,
 "runtimes":[{"name":"jq","command":"jq","version_args":["--version"],"published":{"source":"github","repo":"jqlang/jq"}}],
 "services":[{"name":"pocket-id","command":"fm-nope-pocketid","version_args":["--version"],"published":{"source":"github","repo":"pocket-id/pocket-id"},"url":"http://127.0.0.1:1411"}]}
EOF

cat > "$HOME_LAB/data/projects.md" <<'EOF'
- cli [no-mistakes] - node project with a GitHub origin
- pyproj [no-mistakes] - python project with its own virtualenv
- ghost [no-mistakes] - registered but not cloned
EOF

# --- project "cli": real git history, real GitHub origin, real npm lock -----
proj="$HOME_LAB/projects/cli"
mkdir -p "$proj"
cat > "$proj/package.json" <<'EOF'
{"name":"cli","version":"1.0.0","dependencies":{"chalk":"4.1.2","lodash":"4.17.20"}}
EOF
git -C "$proj" init -q
git -C "$proj" remote add origin https://github.com/cli/cli.git
printf 'a\n' > "$proj/a.txt"
git -C "$proj" add a.txt
GIT_AUTHOR_DATE="2026-01-05T10:00:00Z" GIT_COMMITTER_DATE="2026-01-05T10:00:00Z" \
  git -C "$proj" -c user.name='Fixture Worker' -c user.email=fx@example.com commit -q -m first
git -C "$proj" tag v1.5.0
printf 'b\n' > "$proj/b.txt"
git -C "$proj" add b.txt
GIT_AUTHOR_DATE="2026-01-07T10:00:00Z" GIT_COMMITTER_DATE="2026-01-07T10:00:00Z" \
  git -C "$proj" -c user.name='Second Worker' -c user.email=fx2@example.com commit -q -m second
(cd "$proj" && npm install --no-audit --no-fund --ignore-scripts >/dev/null 2>&1) \
  && echo "npm install: node_modules + lock generated" || echo "npm install: failed"

# --- project "pyproj": real virtualenv with a genuinely old package ---------
pyproj="$HOME_LAB/projects/pyproj"
mkdir -p "$pyproj"
printf '[project]\nname = "pyproj"\nversion = "0.1.0"\n' > "$pyproj/pyproject.toml"
git -C "$pyproj" init -q
printf 'x\n' > "$pyproj/x.txt"
git -C "$pyproj" add x.txt
GIT_AUTHOR_DATE="2026-01-08T09:00:00Z" GIT_COMMITTER_DATE="2026-01-08T09:00:00Z" \
  git -C "$pyproj" -c user.name='Py Worker' -c user.email=py@example.com commit -q -m py
git -C "$pyproj" tag v0.9.0
printf 'y\n' > "$pyproj/y.txt"
git -C "$pyproj" add y.txt
GIT_AUTHOR_DATE="2026-01-11T09:00:00Z" GIT_COMMITTER_DATE="2026-01-11T09:00:00Z" \
  git -C "$pyproj" -c user.name='Py Worker' -c user.email=py@example.com commit -q -m py2
python3 -m venv "$pyproj/.venv" >/dev/null 2>&1 \
  && "$pyproj/.venv/bin/pip" install -q requests==2.19.0 >/dev/null 2>&1 \
  && echo "python venv: requests 2.19.0 installed" || echo "python venv: install failed"

# pip-audit lives in its own clean environment, never in the project venv, so a
# correct run must audit the project venv through PIPAPI_PYTHON_LOCATION.
python3 -m venv "$LAB/tools" >/dev/null 2>&1 \
  && "$LAB/tools/bin/pip" install -q pip-audit >/dev/null 2>&1 \
  && echo "pip-audit: installed in the tools env" || echo "pip-audit: install failed"

# --- fake PC02 host: executes the delivered stdin, like the real ssh does ---
cat > "$FB/ssh" <<'EOF'
#!/usr/bin/env bash
# Stand-in for an ssh alias: run the delivered remote script locally on the
# fixture PC02 root, with the fixture PC02 PATH first.
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) shift ;;
  esac
done
[ "$#" -gt 0 ] || exit 255
shift  # drop the ssh host alias; the rest is the remote command
[ -n "${FM_LIVE_PC02_PATH:-}" ] && PATH="$FM_LIVE_PC02_PATH:$PATH"
export PATH
exec "$@"
EOF
chmod +x "$FB/ssh"

cat > "$PCFB/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'active\n'
EOF
cat > "$PCFB/forgejo" <<'EOF'
#!/usr/bin/env bash
printf 'forgejo version 14.0.0 built with go\n'
EOF
cat > "$PCFB/forgejo-runner" <<'EOF'
#!/usr/bin/env bash
printf 'forgejo-runner version 12.0.0\n'
EOF
cat > "$PCFB/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  ps) printf "forgejo|codeberg.org/forgejo/forgejo:14.0.0\n" ;;
  --version) printf 'Docker version 28.0.0, build abc\n' ;;
esac
EOF
cat > "$PCFB/npm" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  --version) printf '11.0.0\n' ;;
  outdated) printf '%s\n' '{"left-pad":{"current":"1.0.0","wanted":"1.3.0","latest":"2.0.0"}}' ;;
  audit) printf '%s\n' '{"vulnerabilities":{"left-pad":{"severity":"high"},"tiny":{"severity":"moderate"}}}' ;;
esac
EOF
chmod +x "$PCFB/systemctl" "$PCFB/forgejo" "$PCFB/forgejo-runner" "$PCFB/docker" "$PCFB/npm"

# PC02 project root: one tagged repo + one node project + one unaudited python project
mkdir -p "$LAB/pc02root/shipped" "$LAB/pc02root/pybound"
cat > "$LAB/pc02root/shipped/package.json" <<'EOF'
{"name":"shipped","dependencies":{"left-pad":"1.0.0"}}
EOF
printf '{"lockfileVersion":3}\n' > "$LAB/pc02root/shipped/package-lock.json"
printf '[project]\nname = "pybound"\n' > "$LAB/pc02root/pybound/pyproject.toml"
git -C "$LAB/pc02root/shipped" init -q
printf 'a\n' > "$LAB/pc02root/shipped/a.txt"
git -C "$LAB/pc02root/shipped" add a.txt
GIT_AUTHOR_DATE="2026-01-09T19:00:00-05:00" GIT_COMMITTER_DATE="2026-01-09T19:00:00-05:00" \
  git -C "$LAB/pc02root/shipped" -c user.name='Remote Worker' -c user.email=rw@example.com commit -q -m remote
git -C "$LAB/pc02root/shipped" tag v2.0.0
printf 'b\n' > "$LAB/pc02root/shipped/b.txt"
git -C "$LAB/pc02root/shipped" add b.txt
GIT_AUTHOR_DATE="2026-01-10T19:00:00-05:00" GIT_COMMITTER_DATE="2026-01-10T19:00:00-05:00" \
  git -C "$LAB/pc02root/shipped" -c user.name='Remote Worker' -c user.email=rw@example.com commit -q -m remote2

# --- a local Forgejo API stand-in, reached through the lab home's app.ini ---
mkdir -p "$HOME_LAB/forgejo/custom/conf"
cat > "$LAB/forgejo_stub.py" <<'PY'
import http.server, json, sys
PORT = int(sys.argv[1])
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        payload = {"version": "16.0.0+0-gabc"} if self.path.startswith("/api/v1/version") else {}
        body = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass
http.server.HTTPServer(("127.0.0.1", PORT), H).serve_forever()
PY
PORT=$(python3 - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
)
printf '[server]\nROOT_URL = http://127.0.0.1:%s\n' "$PORT" > "$HOME_LAB/forgejo/custom/conf/app.ini"

cat > "$LAB/lab.env" <<EOF
LAB=$LAB
HOME_LAB=$HOME_LAB
FB=$FB
PCFB=$PCFB
FORGEJO_PORT=$PORT
WT=$WT
BASE_PATH=~/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/mnt/c/Windows/system32
EOF
printf '%s\n' "$LAB"
