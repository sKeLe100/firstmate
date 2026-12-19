#!/usr/bin/env bash
# fm-toolkit-health-lib.sh - launchability checks for the worker toolkit.
#
# A version string proves a tool is installed, not that a worker can use it.
# These checks answer the second question for the two toolkit surfaces that
# have silently broken before: the chrome-devtools-axi browser bridge and the
# Android emulator. bin/fm-versions-collect.sh sources this file for PC01 and
# ships the same functions to PC02 with `declare -f`, so both hosts run one
# implementation. Every function is read-only apart from the one short-lived
# browser it starts and stops; no emulator is ever booted.
#
# Each check prints one tab-separated record, an empty field written as "-":
#   K <name> <installed-version> <state> <detail>
# state is `launches` or `broken` for the browser, `launchable` or `broken`
# for each emulator binary found (named android-emulator:<sdk dir>, or for
# the binary path outside an SDK root). A host with no emulator binary under
# those roots prints no emulator record, because a missing optional toolkit
# is not a broken one. A check skipped because
# FM_TOOLKIT_DEADLINE left no time prints instead:
#   U toolkit <detail>
#
# Seams (tests): FM_TOOLKIT_BROWSER_SECS (default 90), FM_TOOLKIT_EMULATOR_SECS
# (default 20), FM_TOOLKIT_EMULATOR (explicit emulator path; empty means none),
# FM_TOOLKIT_ANDROID_ROOTS (colon-separated SDK roots replacing the defaults),
# FM_TOOLKIT_STABLE_CHROME (stable-channel Chrome path, default
# /opt/google/chrome/chrome), FM_TOOLKIT_DEADLINE (epoch seconds bounding every
# bounded probe).

if ! declare -F fm_run_timed >/dev/null 2>&1; then
  # shellcheck source=bin/fm-timeout-lib.sh
  case "${BASH_SOURCE[0]}" in
    */*) . "${BASH_SOURCE[0]%/*}/fm-timeout-lib.sh" ;;
    *) . ./fm-timeout-lib.sh ;;
  esac
fi

# fm_toolkit_bounded <secs> <command...>: combined output, stdin closed, NUL
# bytes and carriage returns stripped (Windows emulator.exe); status preserved.
fm_toolkit_bounded() {
  local bound=$1 rc rem
  shift
  local out
  case "${FM_TOOLKIT_DEADLINE:-}" in
    ''|*[!0-9]*) ;;
    *)
      rem=$(( FM_TOOLKIT_DEADLINE - $(date +%s) ))
      [ "$rem" -gt 0 ] || return 125
      [ "$bound" -le "$rem" ] || bound=$rem
      [ "$bound" -ge 1 ] || return 125
      ;;
  esac
  out=$(fm_run_timed "$bound" "$@" 2>&1 </dev/null | tr -d '\000\r'; exit "${PIPESTATUS[0]}")
  rc=$?
  printf '%s' "$out"
  return "$rc"
}

fm_toolkit_one_line() { printf '%s' "$1" | tr '\t\n' '  ' | sed 's/  */ /g; s/^ //; s/ $//' | cut -c1-300; }

fm_toolkit_record() {  # <name> <installed> <state> <detail>
  printf 'K\t%s\t%s\t%s\t%s\n' "$1" "${2:--}" "$3" "$(fm_toolkit_one_line "${4:--}")"
}

FM_TOOLKIT_UNAVAILABLE=0

fm_toolkit_unavailable() {  # <detail>
  [ "${FM_TOOLKIT_UNAVAILABLE:-0}" = 1 ] && return 0
  FM_TOOLKIT_UNAVAILABLE=1
  printf 'U\ttoolkit\t%s\n' "$(fm_toolkit_one_line "${1:--}")"
}

fm_toolkit_deadline_hit() {  # <status>
  case "${FM_TOOLKIT_DEADLINE:-}" in ''|*[!0-9]*) return 1 ;; esac
  [ "$1" -eq 125 ]
}

# fm_toolkit_browser_check: open about:blank through chrome-devtools-axi in a
# private session with the caller's own environment (so it sees exactly the
# CHROME_DEVTOOLS_AXI_* settings a worker launched from here would), then stop
# that session. Prints nothing when chrome-devtools-axi is not installed.
fm_toolkit_browser_check() {
  local axi ver out rc session detail stable open_bound rem
  axi=$(command -v chrome-devtools-axi 2>/dev/null) || return 0
  out=$(fm_toolkit_bounded 10 "$axi" --version)
  rc=$?
  if fm_toolkit_deadline_hit "$rc"; then
    fm_toolkit_unavailable 'toolkit check budget ran out before the browser check'
    return 0
  fi
  ver=$(printf '%s\n' "$out" | grep -oE '[0-9]+(\.[0-9]+)+' | head -n 1)
  session="fm-toolkit-health-$$-${RANDOM:-0}"
  open_bound=${FM_TOOLKIT_BROWSER_SECS:-90}
  case "${FM_TOOLKIT_DEADLINE:-}" in
    ''|*[!0-9]*) ;;
    *)
      rem=$(( FM_TOOLKIT_DEADLINE - $(date +%s) - 30 ))
      [ "$open_bound" -le "$rem" ] || open_bound=$rem
      ;;
  esac
  if [ "$open_bound" -lt 1 ]; then
    fm_toolkit_unavailable 'toolkit check budget ran out before the browser check'
    return 0
  fi
  out=$(CHROME_DEVTOOLS_AXI_SESSION=$session fm_toolkit_bounded "$open_bound" \
    "$axi" open about:blank)
  rc=$?
  if fm_toolkit_deadline_hit "$rc"; then
    fm_toolkit_unavailable 'toolkit check budget ran out before the browser check'
    return 0
  fi
  CHROME_DEVTOOLS_AXI_SESSION=$session fm_toolkit_bounded 30 "$axi" stop >/dev/null 2>&1
  if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -q 'url: "about:blank"'; then
    fm_toolkit_record browser-tool "$ver" launches 'chrome-devtools-axi opened about:blank'
    return 0
  fi
  detail=$(printf '%s\n' "$out" | grep -m1 -E '^(error|code):' || true)
  [ -n "$detail" ] || detail=$(printf '%s\n' "$out" | grep -m1 . || true)
  [ "$rc" -ne 124 ] || detail="open did not finish within ${open_bound}s"
  detail="open about:blank failed (status $rc): ${detail:-no output}"
  stable=${FM_TOOLKIT_STABLE_CHROME-/opt/google/chrome/chrome}
  if [ -z "${CHROME_DEVTOOLS_AXI_EXECUTABLE_PATH:-}" ] && [ ! -x "$stable" ]; then
    detail="no stable Chrome at $stable and CHROME_DEVTOOLS_AXI_EXECUTABLE_PATH is unset; $detail"
  fi
  fm_toolkit_record browser-tool "$ver" broken "$detail"
}

fm_toolkit_wsl_to_win() {  # <path>; a Windows drive path is returned unchanged
  local p=$1
  case "$p" in
    [A-Za-z]:[\\/]*) printf '%s' "$p" ;;
    *)
      if command -v wslpath >/dev/null 2>&1; then wslpath -w "$p" 2>/dev/null || printf '%s' "$p"
      else printf '%s' "$p"; fi ;;
  esac
}

fm_toolkit_env_json() {  # <file> <key> -> flat JSON string value, empty when absent
  local v=''
  if command -v jq >/dev/null 2>&1; then
    v=$(jq -r --arg k "$2" 'if type == "object" and (.[$k] | type) == "string" then .[$k] else empty end' "$1" 2>/dev/null | head -n 1)
  else
    v=$(awk -v key="$2" '
      BEGIN { RS = "\0" }
      {
        s = $0
        n = length(s)
        i = 1
        while (i <= n) {
          if (substr(s, i, 1) != "\"") { i++; continue }
          i++
          tok = ""
          while (i <= n) {
            c = substr(s, i, 1)
            if (c == "\\") { tok = tok c substr(s, i + 1, 1); i += 2; continue }
            if (c == "\"") { i++; break }
            tok = tok c
            i++
          }
          j = i
          while (j <= n && substr(s, j, 1) ~ /[ \t\r\n]/) j++
          if (substr(s, j, 1) != ":") continue
          j++
          while (j <= n && substr(s, j, 1) ~ /[ \t\r\n]/) j++
          if (substr(s, j, 1) != "\"") continue
          j++
          val = ""
          while (j <= n) {
            c = substr(s, j, 1)
            if (c == "\\") { val = val c substr(s, j + 1, 1); j += 2; continue }
            if (c == "\"") { j++; break }
            val = val c
            j++
          }
          if (tok == key) {
            gsub(/\\\\/, "\\", val)
            gsub(/\\"/, "\"", val)
            print val
            exit
          }
        }
      }
    ' "$1" 2>/dev/null)
  fi
  printf '%s' "$v"
}

# fm_toolkit_find_emulators: every distinct emulator binary, PATH first, then
# the usual SDK roots, including a Windows SDK reached through /mnt/<drive>.
# One path per line; nothing when there is no SDK.
fm_toolkit_find_emulators() {
  local c root f seen=$'\n'
  if [ "${FM_TOOLKIT_EMULATOR+x}" = x ]; then
    [ -n "$FM_TOOLKIT_EMULATOR" ] && [ -x "$FM_TOOLKIT_EMULATOR" ] && printf '%s\n' "$FM_TOOLKIT_EMULATOR"
    return 0
  fi
  local -a found=() roots=()
  for c in emulator emulator.exe; do
    c=$(command -v "$c" 2>/dev/null) && [ -n "$c" ] && found+=("$c")
  done
  if [ "${FM_TOOLKIT_ANDROID_ROOTS+x}" = x ]; then
    if [ -n "$FM_TOOLKIT_ANDROID_ROOTS" ]; then
      IFS=: read -r -a roots <<< "$FM_TOOLKIT_ANDROID_ROOTS"
    fi
  else
    for root in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" \
      "$HOME/Android/Sdk" "$HOME/android-sdk" /usr/lib/android-sdk /mnt/*/Android; do
      [ -n "$root" ] && [ -d "$root" ] && roots+=("$root")
    done
  fi
  for root in ${roots[@]+"${roots[@]}"}; do
    for f in "$root/emulator/emulator" "$root/emulator/emulator.exe" \
      "$root/Sdk/emulator/emulator" "$root/Sdk/emulator/emulator.exe"; do
      [ -f "$f" ] && [ -x "$f" ] && found+=("$f")
    done
  done
  for f in ${found[@]+"${found[@]}"}; do
    c=$(readlink -f -- "$f" 2>/dev/null) || c=$f
    case "$seen" in *$'\n'"$c"$'\n'*) continue ;; esac
    seen="$seen$c"$'\n'
    printf '%s\n' "$f"
  done
}

# fm_toolkit_emulator_one <path>: the binary runs, reports its version, finds a
# usable hardware accelerator, and lists at least one AVD - what a worker needs
# before it can boot a device. Nothing is booted here. The record is named for
# the SDK that holds the binary, so two SDKs on one host stay two rows.
fm_toolkit_emulator_one() {
  local emu=$1 bound ver out rc avds name where=''
  bound=${FM_TOOLKIT_EMULATOR_SECS:-20}
  name="android-emulator:${emu%/emulator/*}"
  case "$emu" in */emulator/*) ;; *) name="android-emulator:$emu" ;; esac
  command -v emulator >/dev/null 2>&1 || command -v emulator.exe >/dev/null 2>&1 \
    || where='; emulator is not on PATH'
  out=$(fm_toolkit_bounded "$bound" "$emu" -version)
  rc=$?
  if fm_toolkit_deadline_hit "$rc"; then
    fm_toolkit_unavailable 'toolkit check budget ran out before the emulator check'
    return 0
  fi
  ver=$(printf '%s\n' "$out" | grep -i 'emulator version' | grep -oE '[0-9]+(\.[0-9]+)+' | head -n 1)
  if [ "$rc" -ne 0 ] || [ -z "$ver" ]; then
    fm_toolkit_record "$name" "$ver" broken \
      "-version failed (status $rc): $(printf '%s\n' "$out" | grep -m1 . || true)$where"
    return 0
  fi
  out=$(fm_toolkit_bounded "$bound" "$emu" -accel-check)
  rc=$?
  if fm_toolkit_deadline_hit "$rc"; then
    fm_toolkit_unavailable 'toolkit check budget ran out before the emulator check'
    return 0
  fi
  if [ "$rc" -ne 0 ]; then
    fm_toolkit_record "$name" "$ver" broken \
      "no usable hardware accelerator (-accel-check status $rc): $(printf '%s\n' "$out" | grep -v '^accel' | grep -m1 . || true)$where"
    return 0
  fi
  local sdk_dir='' parent='' root='' env_json='' sdk_val='' avd_val=''
  local -a avd_env=()
  case "$emu" in
    */emulator/*)
      sdk_dir=${emu%/emulator/*}
      parent=${sdk_dir%/*}
      for root in "$parent" "$sdk_dir"; do
        [ -n "$root" ] && [ -d "$root" ] || continue
        if [ -f "$root/environment.json" ] && [ -r "$root/environment.json" ]; then
          env_json=$root/environment.json
          sdk_val=$(fm_toolkit_env_json "$env_json" ANDROID_SDK_ROOT)
          [ -n "$sdk_val" ] || sdk_val=$(fm_toolkit_env_json "$env_json" ANDROID_HOME)
          [ -n "$sdk_val" ] || sdk_val=$sdk_dir
          avd_val=$(fm_toolkit_env_json "$env_json" ANDROID_AVD_HOME)
          [ -n "$avd_val" ] || [ ! -d "$root/avd" ] || avd_val=$root/avd
          break
        fi
        if [ -d "$root/avd" ]; then
          sdk_val=$sdk_dir
          avd_val=$root/avd
          break
        fi
      done
      ;;
  esac
  if [ -n "$sdk_val" ] || [ -n "$avd_val" ]; then
    case "$emu" in
      *.exe|*.EXE)
        [ -z "$sdk_val" ] || sdk_val=$(fm_toolkit_wsl_to_win "$sdk_val")
        [ -z "$avd_val" ] || avd_val=$(fm_toolkit_wsl_to_win "$avd_val")
        [ -z "$avd_val" ] || avd_env+=("ANDROID_AVD_HOME=$avd_val")
        [ -z "$sdk_val" ] || avd_env+=("ANDROID_SDK_ROOT=$sdk_val" "ANDROID_HOME=$sdk_val")
        avd_env+=("WSLENV=${WSLENV:+${WSLENV}:}ANDROID_AVD_HOME:ANDROID_SDK_ROOT:ANDROID_HOME")
        ;;
      *)
        [ -z "$avd_val" ] || avd_env+=("ANDROID_AVD_HOME=$avd_val")
        [ -z "$sdk_val" ] || avd_env+=("ANDROID_SDK_ROOT=$sdk_val" "ANDROID_HOME=$sdk_val")
        ;;
    esac
    out=$(fm_toolkit_bounded "$bound" env "${avd_env[@]}" "$emu" -list-avds)
  else
    out=$(fm_toolkit_bounded "$bound" "$emu" -list-avds)
  fi
  rc=$?
  if fm_toolkit_deadline_hit "$rc"; then
    fm_toolkit_unavailable 'toolkit check budget ran out before the emulator check'
    return 0
  fi
  avds=$(printf '%s\n' "$out" | grep -E '^[A-Za-z0-9._-]+$' | paste -sd, -)
  if [ "$rc" -ne 0 ] || [ -z "$avds" ]; then
    fm_toolkit_record "$name" "$ver" broken "no AVD listed (-list-avds status $rc)$where"
    return 0
  fi
  fm_toolkit_record "$name" "$ver" launchable "AVDs: $avds$where"
}

fm_toolkit_emulator_check() {
  local emu
  while IFS= read -r emu; do
    [ -n "$emu" ] || continue
    fm_toolkit_emulator_one "$emu"
    if [ "${FM_TOOLKIT_UNAVAILABLE:-0}" = 1 ]; then break; fi
  done < <(fm_toolkit_find_emulators)
  return 0
}

fm_toolkit_checks() {
  FM_TOOLKIT_UNAVAILABLE=0
  fm_toolkit_browser_check
  if [ "${FM_TOOLKIT_UNAVAILABLE:-0}" != 1 ]; then
    fm_toolkit_emulator_check
  fi
  return 0
}
