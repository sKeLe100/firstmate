#!/usr/bin/env bash
# Disposable lab world for driving bin/fm-versions-collect.sh and
# bin/fm-versions-snapshot.sh as an end user would (the /fleet and
# '/fleet versions' product surface).
#
#   lab-world.sh create <lab>   build the fixture home, fake bin dir, projects
#   lab-world.sh destroy <lab>  remove it
#
# Nothing outside <lab> is written. The fake bin dir stands in for the box's
# own installed commands and HTTP reachability so the sweep is deterministic.
set -eu

cmd=${1:-create}
lab=${2:?usage: lab-world.sh create|destroy <lab>}

if [ "$cmd" = destroy ]; then
  rm -rf -- "$lab"
  exit 0
fi

home=$lab/home
fb=$lab/bin
mkdir -p "$home/state" "$home/config" "$home/data" "$home/projects" "$lab/userhome" \
  "$lab/forgejo/custom/conf" "$fb" "$lab/pc02/alpha" "$lab/pc02/beta"

# --- the captain's config (see docs/configuration.md, "Fleet versions") -----
cat > "$home/config/watched-tools.json" <<'EOF'
{"tools":[
 {"name":"fakecli","command":"fakecli","version_args":["--version"],
  "published":{"source":"npm","package":"fakecli-pkg"}},
 {"name":"ghosttool","command":"ghosttool"},
 {"name":"brokencli","command":"brokencli"}
]}
EOF

cat > "$home/config/versions-snapshot.json" <<EOF
{
  "projects_dir": "$home/projects",
  "interval_seconds": 86400,
  "runtimes": [
    {"name":"uv","command":"fakecli","version_args":["--version"],
     "published":{"source":"github","repo":"astral-sh/uv"}}
  ],
  "services": [
    {"name":"pocket-id","command":"fakecli","version_args":["--version"],
     "published":{"source":"github","repo":"pocket-id/pocket-id"},
     "url":"https://pocket-id.lab.local","state_command":"printf running"}
  ]
}
EOF

printf 'ROOT_URL = https://forgejo.lab.local\n' > "$lab/forgejo/custom/conf/app.ini"

cat > "$home/data/projects.md" <<'EOF'
# Projects
- proj [no-mistakes] - node project
- pyproj [no-mistakes] - python project
- poly [no-mistakes] - node and python project
EOF

# --- the box's installed commands -------------------------------------------
cat > "$fb/fakecli" <<'EOF'
#!/usr/bin/env bash
printf 'fakecli 1.0.0\n'
EOF

cat > "$fb/brokencli" <<'EOF'
#!/usr/bin/env bash
echo 'brokencli: cannot read its own install record' >&2
exit 7
EOF

# One HTTP seam for every latest-release lookup the collector makes.
cat > "$fb/curl" <<'EOF'
#!/usr/bin/env bash
url=
for arg in "$@"; do case "$arg" in https://*) url=$arg ;; esac; done
case "$url" in
  */api/v1/version) printf '%s\n' '{"version":"9.0.1"}' ;;
  *registry.npmjs.org*fakecli-pkg*) printf '%s\n' '{"version":"9.9.9"}' ;;
  *registry.npmjs.org*) printf '%s\n' '{"version":"11.4.0"}' ;;
  *repos/astral-sh/uv*|*repos/pocket-id/pocket-id*|*repos/moby/moby*|*repos/tailscale/tailscale*|*repos/microsoft/WSL*)
    printf '%s\n' '{"tag_name":"v9.9.9"}' ;;
  *codeberg.org*) printf '%s\n' '{"tag_name":"v12.13.3"}' ;;
  *code.forgejo.org*) printf '%s\n' '{"tag_name":"v12.13.3"}' ;;
  *nodejs.org*) printf '%s\n' '[{"version":"v27.0.0-alpha.0"},{"version":"v9.9.9","lts":false}]' ;;
  *) exit 22 ;;
esac
EOF

cat > "$fb/node" <<'EOF'
#!/usr/bin/env bash
printf 'v2.0.0\n'
EOF

cat > "$fb/npm" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  --version) printf '11.0.0\n'; exit 0 ;;
  outdated)
    case "${PWD##*/}" in
      poly) printf '%s\n' '{"left-pad":{"current":"1.0.0","wanted":"1.0.3","latest":"1.0.3"}}' ;;
      *)    printf '%s\n' '{"left-pad":{"current":"1.0.0","wanted":"2.0.0","latest":"2.0.0"}}' ;;
    esac
    exit 1 ;;
  audit)
    printf '%s\n' '{"vulnerabilities":{"left-pad":{"severity":"high"}}}'
    exit 1 ;;
esac
exit 0
EOF

cat > "$fb/pip-audit" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '{"dependencies":[{"name":"requests","version":"2.19.0","vulns":[{"id":"CVE-2024-0001"}]}]}'
exit 1
EOF

cat > "$fb/gh" <<'EOF'
#!/usr/bin/env bash
# gh api "repos/<owner>/<repo>/pulls?state=closed&...&page=1"
case "$*" in
  *"page=2"*) printf '[]\n' ;;
  *) printf '%s\n' '[{"number":7,"merged_at":"2026-01-02T00:00:00Z","user":{"login":"worker1"},"html_url":"https://github.com/o/r/pull/7"}]' ;;
esac
EOF

# ssh stands in for the PC02 box: it drops the options and the host, then runs
# the collector's own remote batch locally against the fixture PC02 tree.
cat > "$fb/ssh" <<'EOF'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) shift ;;
  esac
done
[ "$#" -eq 0 ] || shift
exec "$@"
EOF
# A Linux-shaped host: one container runtime with two containers and a user
# systemd for the hosted service state.
cat > "$fb/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  --version) printf 'Docker version 27.0.0, build abc\n' ;;
  ps)
    case "$*" in
      *.State*) printf '%s\n' 'forgejo|codeberg.org/forgejo/forgejo:9.0.0|running' 'holyarrs|ghcr.io/lab/holyarrs:1.2.3|running' ;;
      *) printf '%s\n' 'forgejo|codeberg.org/forgejo/forgejo:9.0.0' 'holyarrs|ghcr.io/lab/holyarrs:1.2.3' ;;
    esac ;;
esac
EOF
cat > "$fb/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'active\n'
EOF
cat > "$fb/forgejo" <<'EOF'
#!/usr/bin/env bash
printf 'forgejo version 9.0.1 built with go\n'
EOF
cat > "$fb/forgejo-runner" <<'EOF'
#!/usr/bin/env bash
printf 'forgejo-runner version 12.0.0\n'
EOF
chmod +x "$fb"/*

# --- the projects ------------------------------------------------------------
GIT="git -c user.name=Test -c user.email=test@example.com"

init_proj() {  # <name> <origin-url> <tag?> <tag-date> <commit-date>
  local name=$1 origin=$2 tag=$3 tagdate=$4 commitdate=$5 d=$home/projects/$1
  mkdir -p "$d"
  git -C "$d" init -q
  git -C "$d" remote add origin "$origin"
  printf 'first\n' > "$d/README.md"
  git -C "$d" add README.md
  GIT_AUTHOR_DATE="$tagdate" GIT_COMMITTER_DATE="$tagdate" \
    $GIT -C "$d" commit -q -m 'first'
  [ -z "$tag" ] || git -C "$d" tag "$tag"
  printf 'second\n' >> "$d/README.md"
  git -C "$d" add README.md
  GIT_AUTHOR_DATE="$commitdate" GIT_COMMITTER_DATE="$commitdate" \
    $GIT -C "$d" commit -q -m 'second'
}

# proj: tagged at a -05:00 offset (so the rendered release date proves UTC
# normalization) with one commit merged since, and a GitHub origin for the
# merged-PR read.
init_proj proj https://github.com/o/r.git v1.0.0 '2026-12-03T10:49:52-05:00' '2026-01-01T12:00:00+02:00'
cat > "$home/projects/proj/package.json" <<'EOF'
{"name":"proj","dependencies":{"left-pad":"1.0.0"}}
EOF
printf '%s\n' '{"lockfileVersion":3}' > "$home/projects/proj/package-lock.json"

# pyproj: Python only.
init_proj pyproj https://git.example/pyproj.git '' '' '2026-01-03T00:00:00Z'
printf '[project]\nname = "pyproj"\n' > "$home/projects/pyproj/pyproject.toml"
mkdir -p "$home/projects/pyproj/.venv/bin"
cat > "$home/projects/pyproj/.venv/bin/pip" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *--outdated*) printf '%s\n' '[{"name":"requests","version":"2.19.0","latest_version":"2.32.0"}]' ;;
  *--format=json*) printf '%s\n' '[{"name":"requests","version":"2.19.0"},{"name":"flask","version":"3.0.0"}]' ;;
esac
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$home/projects/pyproj/.venv/bin/python"
chmod +x "$home/projects/pyproj/.venv/bin/pip" "$home/projects/pyproj/.venv/bin/python"

# poly: both ecosystems (the round-8 fix): a patch-level Node gap and a
# Python patch-level gap, so neither audit's findings are hidden by the other.
init_proj poly https://git.example/poly.git v0.1.0 '2026-03-01T00:00:00Z' '2026-03-02T00:00:00Z'
cat > "$home/projects/poly/package.json" <<'EOF'
{"name":"poly","dependencies":{"left-pad":"1.0.0"},"devDependencies":{"right-pad":"1.0.0"}}
EOF
printf '%s\n' '{"lockfileVersion":3}' > "$home/projects/poly/package-lock.json"
printf 'requests==2.19.0\n' > "$home/projects/poly/requirements.txt"
mkdir -p "$home/projects/poly/.venv/bin"
cat > "$home/projects/poly/.venv/bin/pip" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *--outdated*) printf '%s\n' '[{"name":"flask","version":"3.0.0","latest_version":"3.0.3"}]' ;;
  *--format=json*) printf '%s\n' '[{"name":"flask","version":"3.0.0"}]' ;;
esac
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$home/projects/poly/.venv/bin/python"
chmod +x "$home/projects/poly/.venv/bin/pip" "$home/projects/poly/.venv/bin/python"

# --- the PC02 fixture tree ---------------------------------------------------
cat > "$lab/pc02/alpha/.git-unused" <<'EOF'
EOF
rm -f "$lab/pc02/alpha/.git-unused"
for pair in 'alpha:v0.7.0' 'beta:'; do
  name=${pair%%:*}; tag=${pair#*:}; d=$lab/pc02/$name
  git -C "$d" init -q
  printf 'a\n' > "$d/a.txt"
  git -C "$d" add a.txt
  GIT_AUTHOR_DATE='2026-02-01T00:00:00Z' GIT_COMMITTER_DATE='2026-02-01T00:00:00Z' \
    $GIT -C "$d" commit -q -m first
  [ -z "$tag" ] || git -C "$d" tag "$tag"
done
cat > "$lab/pc02/alpha/package.json" <<'EOF'
{"name":"alpha","dependencies":{"left-pad":"1.0.0"}}
EOF
printf '%s\n' '{"lockfileVersion":3}' > "$lab/pc02/alpha/package-lock.json"
printf 'requests==2.19.0\n' > "$lab/pc02/beta/requirements.txt"
mkdir -p "$lab/pc02/beta/.venv/bin"
cat > "$lab/pc02/beta/.venv/bin/pip" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *--outdated*) printf '%s\n' '[{"name":"requests","version":"2.19.0","latest_version":"2.32.0"}]' ;;
  *--format=json*) printf '%s\n' '[{"name":"requests","version":"2.19.0"}]' ;;
esac
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$lab/pc02/beta/.venv/bin/python"
chmod +x "$lab/pc02/beta/.venv/bin/pip" "$lab/pc02/beta/.venv/bin/python"

printf 'lab ready: %s\n' "$lab"
printf '  home: %s\n  fake bin: %s\n' "$home" "$fb"
