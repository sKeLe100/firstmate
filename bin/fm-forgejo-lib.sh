#!/usr/bin/env bash
# fm-forgejo-lib.sh - the single owner of local Forgejo app.ini discovery.
#
# Sourced, never executed. bin/fm-resource-snapshot.sh and
# bin/fm-versions-collect.sh both read the same local app.ini for the
# instance's URL and repository root, so one reader keeps them from reporting
# two different values for one file. Callers read their own configured value
# first and use these helpers only to fill an absent one.
#
#   forgejo_ini               path to app.ini, FM_RESOURCE_FORGEJO_INI first
#   forgejo_ini_value <key>   one bare trimmed value, empty when absent
#   forgejo_repo_root         the local repository root
#   forgejo_discovered_url    the instance's own ROOT_URL without a final slash
#   forgejo_discovered_slug   owner/repo only when exactly one repository exists

forgejo_ini() {
  printf '%s' "${FM_RESOURCE_FORGEJO_INI:-$HOME/forgejo/custom/conf/app.ini}"
}

# forgejo_ini_value <key>: one bare value from the app.ini, trimmed. The value
# is taken from the first '=' onward, so a URL that itself carries '=' is kept
# whole rather than truncated at its first query or fragment separator.
forgejo_ini_value() {
  local ini
  ini=$(forgejo_ini)
  [ -f "$ini" ] || return 0
  awk -F'=' -v k="$1" '
    { key = $1; gsub(/^[[:space:]]+|[[:space:]]+$/, "", key) }
    key == k { value = $0; sub(/^[^=]*=/, "", value); gsub(/^[[:space:]]+|[[:space:]]+$/, "", value); print value; exit }
  ' "$ini" 2>/dev/null
}

forgejo_repo_root() {
  local root
  root=$(forgejo_ini_value ROOT)
  printf '%s' "${FM_RESOURCE_FORGEJO_REPO_ROOT:-${root:-$HOME/forgejo/data/forgejo-repositories}}"
}

# forgejo_discovered_url: the local instance's own ROOT_URL.
forgejo_discovered_url() {
  local url
  url=$(forgejo_ini_value ROOT_URL)
  [ -z "$url" ] || printf '%s' "${url%/}"
}

# forgejo_discovered_slug: owner/repo only when the repository root holds
# exactly one repository, so a multi-repository instance is never guessed.
forgejo_discovered_slug() {
  local root hit='' d count=0 owner repo
  root=$(forgejo_repo_root)
  for d in "$root"/*/*.git; do
    [ -d "$d" ] || continue
    count=$((count + 1))
    hit=$d
  done
  [ "$count" -eq 1 ] || return 0
  owner=${hit%/*}; owner=${owner##*/}
  repo=${hit##*/}; repo=${repo%.git}
  [ -n "$owner" ] && [ -n "$repo" ] && printf '%s/%s' "$owner" "$repo"
}
