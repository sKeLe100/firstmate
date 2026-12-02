#!/usr/bin/env bash
# Live Forgejo lab for the PR-merge gitignored-path guard.
# Starts a real Forgejo 17.0.2 (TLS, self-signed, 127.0.0.1:3017) and a real
# tea 0.16.0 login, creates an admin user, one repository, and prints the lab
# directory. Deleting the printed directory tears the lab down.
set -eu

BIN_SRC=${BIN_SRC:-/tmp/fm-lab-forgejo/bin}
PORT=${PORT:-3017}
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab-forgejo.XXXXXX")
mkdir -p "$LAB/bin" "$LAB/work/custom/conf" "$LAB/work/data" "$LAB/work/home" "$LAB/home"

copy_tool() {  # <name>
  local name=$1
  if [ -x "$BIN_SRC/$name" ]; then
    cp "$BIN_SRC/$name" "$LAB/bin/$name"
    return 0
  fi
  return 1
}
copy_tool forgejo || {
  curl -sSL -m 300 -o "$LAB/bin/forgejo" \
    "https://codeberg.org/forgejo/forgejo/releases/download/v17.0.2/forgejo-17.0.2-linux-amd64"
  chmod +x "$LAB/bin/forgejo"
}
copy_tool tea || {
  curl -sSL -m 300 -o "$LAB/bin/tea" "https://dl.gitea.com/tea/0.16.0/tea-0.16.0-linux-amd64"
  chmod +x "$LAB/bin/tea"
}

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$LAB/work/key.pem" -out "$LAB/work/cert.pem" -days 2 \
  -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1" 2>/dev/null

cat > "$LAB/work/custom/conf/app.ini" <<EOF
APP_NAME = lab
RUN_USER = $(id -un)
RUN_MODE = prod
[server]
PROTOCOL = https
HTTP_PORT = $PORT
CERT_FILE = $LAB/work/cert.pem
KEY_FILE = $LAB/work/key.pem
ROOT_URL = https://127.0.0.1:$PORT/
DOMAIN = 127.0.0.1
SSH_DOMAIN = 127.0.0.1
DISABLE_SSH = true
START_SSH_SERVER = false
OFFLINE_MODE = true
[repository]
ROOT = $LAB/work/gitea-repositories
[database]
DB_TYPE = sqlite3
PATH = $LAB/work/data/forgejo.db
[security]
INSTALL_LOCK = true
[service]
DISABLE_REGISTRATION = true
[mailer]
ENABLED = false
[log]
MODE = console
LEVEL = warn
[cron]
ENABLED = false
EOF

GITEA_WORK_DIR="$LAB/work" HOME="$LAB/work/home" \
  nohup "$LAB/bin/forgejo" web -c "$LAB/work/custom/conf/app.ini" \
  > "$LAB/forgejo.log" 2>&1 &
echo $! > "$LAB/forgejo.pid"

for _ in $(seq 1 60); do
  if curl -sk -m 2 "https://127.0.0.1:$PORT/api/v1/version" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
curl -sk -m 5 "https://127.0.0.1:$PORT/api/v1/version" >/dev/null || {
  echo "forgejo did not start" >&2
  tail -20 "$LAB/forgejo.log" >&2
  exit 1
}

export GITEA_WORK_DIR="$LAB/work" HOME="$LAB/work/home"
"$LAB/bin/forgejo" admin user create --admin --username labadmin \
  --password 'LabPassw0rd!' --email lab@example.invalid --must-change-password=false >/dev/null 2>&1
TOKEN=$("$LAB/bin/forgejo" admin user generate-access-token \
  --username labadmin --token-name lab --scopes all 2>/dev/null | sed -n 's/^Access token was successfully created: //p')
[ -n "$TOKEN" ] || { echo "no token" >&2; exit 1; }
printf '%s\n' "$TOKEN" > "$LAB/token"

"$LAB/bin/tea" login add --name lab --url "https://127.0.0.1:$PORT" --token "$TOKEN" --insecure >/dev/null
printf '%s\n' "$LAB"
