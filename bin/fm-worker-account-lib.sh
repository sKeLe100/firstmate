#!/usr/bin/env bash
# fm-worker-account-lib.sh - the single owner of the opt-in per-home worker
# and per-secondmate account pins: which runners can be pinned, how a pin file
# is parsed and resolved, the launch-time sign-in check under it, and the
# environment credentials a pinned Claude launch sheds.
#
# docs/configuration.md "Worker account pin" owns the operator-facing contract.
# Sourced by bin/fm-spawn.sh and bin/fm-control.sh.
#
# Pinnable runners, each a credential store inside a root its vendor lets a
# process select:
#   claude          CLAUDE_CONFIG_DIR     config/claude-account
#   pi, pi-signed   PI_CODING_AGENT_DIR   config/pi-account
#
# The pin is opt-in: an absent file is no pin, and the launch keeps today's
# ambient behavior byte for byte. A present file must resolve, or the launch
# refuses; nothing falls back to an ambient or vendor-default login once a
# home has declared one. `ordinary` selects the vendor default: for Claude
# that is CLAUDE_CONFIG_DIR unset, because Claude reads $CLAUDE_CONFIG_DIR/
# .claude.json and keys its macOS Keychain entry to any CLAUDE_CONFIG_DIR that
# is set, even $HOME/.claude; for Pi it is $HOME/.pi/agent. Any other value is
# one absolute path to an existing readable, searchable directory. Firstmate
# never copies credentials or changes a global login.
#
# A Pi root can hold several provider identities, so config/pi-account names
# the root on line 1 and the providers that home may spend on line 2,
# separated by spaces. A pinned Pi launch must name its provider explicitly as
# --model <provider>/<id>, and that provider must be declared; Firstmate never
# guesses a provider for an unqualified model. The canonical launch also
# passes --provider <that provider>, because without it Pi may resolve a
# provider-prefixed model under another authenticated provider. A raw Pi
# launch command is launched verbatim and cannot receive that flag, so a home
# with config/pi-account refuses raw Pi launches. A raw Claude launch command
# runs after the pinned root and shed credentials are applied, so its own
# leading CLAUDE_CONFIG_DIR or shed-credential assignment would override the
# pin; a home with config/claude-account refuses such a command.
#
# The sign-in check asks the runner itself, with only HOME, PATH, TMPDIR,
# USER, LOGNAME, and the selected root in its environment, so a credential
# variable left in the caller cannot answer for a root that has no login:
#   Claude: `claude auth status`, which exits 0 only when signed in.
#   Pi:     `pi auth check --provider <p> --json --no-refresh`; status "ready"
#           passes. `pi auth check` loads no extensions, so it answers
#           not_ready/provider_not_found for an extension-registered provider,
#           and a Pi without the command (before 0.84.1) prints no JSON. Both
#           fall through to `pi --list-models <p>`, which lists only the models
#           a root can authenticate; a row whose provider column is exactly
#           <p> passes. --no-refresh keeps the check from rewriting a root's
#           tokens while other workers use them.
# A pinned Claude launch also unsets the environment credentials Claude ranks
# above the root's stored login, so an ambient API key or token cannot outrank
# the pin. Pi ranks a root's stored credentials above environment variables,
# and the check refuses a provider the root has not stored, so a pinned Pi
# launch unsets nothing.
#
# A home that spends several Claude subscriptions declares them instead in
# config/claude-accounts: one entry per line, each `ordinary` or an absolute
# path exactly as config/claude-account would hold it, with no blank lines,
# duplicates, or control characters, and an optional final newline. The list is
# opt-in in the same way: absent, nothing here changes. Present, it replaces the
# home-wide pin, which must then be absent, and every Claude ship or scout
# launch names one declared entry with --account; Firstmate chooses it at
# intake (bin/fm-claude-account-quota.sh measures each entry) and never
# defaults to the first entry, another entry, or the ambient account. The named
# entry passes the same root, raw-command, and sign-in refusals as a pin and is
# recorded as account=, which a ship or scout relaunch reuses unless an
# explicit --account moves it. A local secondmate's agent never draws from the
# list: it needs its own per-secondmate pin.
#
# The list may include the account the orchestrator runs on
# (config/claude-orchestrator-account). A home that declares it there opts in to
# a worker allowance beside the orchestrator: the launch guard above admits that
# root only because the list declares it, and bin/fm-spawn.sh defers launches
# past the allowance. Without the declaration the guard keeps refusing the
# reserved account outright. The allowance defaults to one worker and is
# harness-aware; fm_worker_account_orchestrator_cap_check below owns it, when
# it applies, and why.

# shellcheck source=bin/fm-timeout-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-timeout-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-supervision-engine-lib.sh"

FM_WORKER_ACCOUNT_CHECK_SECONDS=${FM_WORKER_ACCOUNT_CHECK_SECONDS:-30}

# Credentials Claude Code ranks above the /login stored in its config root
# (code.claude.com/docs/en/authentication, "Authentication precedence"; the
# Claude Platform on AWS and Bedrock Mantle switches from
# code.claude.com/docs/en/env-vars).
FM_WORKER_ACCOUNT_CLAUDE_SHED="CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY CLAUDE_CODE_USE_ANTHROPIC_AWS CLAUDE_CODE_USE_MANTLE ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_PROFILE ANTHROPIC_FEDERATION_RULE_ID"

# fm_worker_account_file <harness>
# Prints the pin file name for a pinnable runner; returns 1 for any other.
fm_worker_account_file() {
  case "$1" in
  claude) printf '%s\n' claude-account ;;
  pi | pi-signed) printf '%s\n' pi-account ;;
  *) return 1 ;;
  esac
}

# fm_worker_account_read <harness> <file>
# Prints "declared<TAB>providers" for a valid pin, where declared is
# `ordinary` or the absolute path and providers is empty for Claude. The final
# newline is optional; any other control byte, including a CR, is malformed.
# Parses bytes before the shell can drop NULs or trailing newlines; paths are
# literal, never shell expressions. Returns 0 on success, 3 when the file does
# not exist, 4 when it cannot be inspected (one error already printed), 5 when
# it is not a readable regular file, and 6 when it is malformed.
fm_worker_account_read() {
  perl -MErrno=ENOENT -e '
    my ($harness, $f) = @ARGV;
    unless (lstat $f) {
      exit 3 if $! == ENOENT;
      print STDERR "error: cannot inspect configuration source at $f: $!\n";
      exit 4;
    }
    (-f $f && -r _) or exit 5;
    open(my $fh, "<", $f) or exit 5;
    my $body = do { local $/; <$fh> } // "";
    if ($harness eq "claude") {
      $body =~ /\A(ordinary|\/[^\x00-\x1f\x7f]*)\n?\z/ or exit 6;
      print $1, "\t";
    } else {
      $body =~ /\A(ordinary|\/[^\x00-\x1f\x7f]*)\n([A-Za-z0-9][A-Za-z0-9._-]*(?: +[A-Za-z0-9][A-Za-z0-9._-]*)*)\n?\z/ or exit 6;
      print $1, "\t", $2;
    }
  ' -- "$1" "$2"
}

# fm_worker_account_config <harness> <config-dir> [<secondmate-id>]
# Prints the directory containing the applicable pin. Only a missing per-mate
# file falls back to the home pin; unreadable or malformed files still select
# the override so the ordinary parser refuses them. Non-pinnable runners and
# ordinary workers keep the supplied directory unchanged.
fm_worker_account_config() {
  local harness=$1 config=$2 mate=${3:-} file candidate rc
  if [ -z "$mate" ] || ! file=$(fm_worker_account_file "$harness"); then
    printf '%s\n' "$config"
    return 0
  fi
  candidate="$config/secondmate-accounts/$mate"
  fm_worker_account_read "$harness" "$candidate/$file" >/dev/null
  rc=$?
  case "$rc" in
  3) printf '%s\n' "$config" ;;
  4) return 1 ;;
  *) printf '%s\n' "$candidate" ;;
  esac
}

# fm_worker_account_resolve <harness> <config-dir> <setting>
# Prints "declared<TAB>root<TAB>providers" for a valid pin, where root is the
# directory the launch selects (empty for ordinary Claude, meaning
# CLAUDE_CONFIG_DIR unset). Prints nothing and returns 0 when the runner is
# not pinnable or the home has no pin. On refusal prints one error naming the
# file and returns 1.
fm_worker_account_resolve() {
  local harness=$1 config=$2 setting=$3 file cfg token rc declared root fallback
  file=$(fm_worker_account_file "$harness") || return 0
  cfg="$config/$file"
  token=$(fm_worker_account_read "$harness" "$cfg")
  rc=$?
  case "$rc" in
  0) ;;
  3) return 0 ;;
  4) return 1 ;;
  5)
    echo "error: $setting must be a readable regular file: $cfg" >&2
    return 1
    ;;
  *)
    if [ "$file" = pi-account ]; then
      echo "error: $setting must hold 'ordinary' or one absolute path on line 1 and the providers this home may spend on line 2, separated by spaces, with no other lines or control characters: $cfg" >&2
    else
      echo "error: $setting must hold 'ordinary' or one absolute path on a single line with no control characters: $cfg" >&2
    fi
    return 1
    ;;
  esac
  declared=${token%%$'\t'*}
  root=$declared
  # shellcheck disable=SC2088  # The fallbacks are literal text for the refusal.
  case "$harness" in
  claude) fallback='~/.claude with CLAUDE_CONFIG_DIR unset' ;;
  *) fallback='~/.pi/agent' ;;
  esac
  if [ "$declared" = ordinary ]; then
    case "$harness" in
    claude) root= ;;
    *) root="${HOME:?HOME is required to resolve an ordinary Pi account}/.pi/agent" ;;
    esac
  fi
  if [ -n "$root" ] && { [ ! -d "$root" ] || [ ! -r "$root" ] || [ ! -x "$root" ]; }; then
    echo "error: $setting must name a readable, searchable existing directory (ordinary means $fallback): $cfg -> $root" >&2
    return 1
  fi
  printf '%s\t%s\t%s\n' "$declared" "$root" "${token#*$'\t'}"
}

# fm_worker_account_list <harness> <config-dir>
# Prints the entries config/claude-accounts declares, one per line, for a
# Claude launch. Prints nothing and returns 0 for another runner or when the
# list is absent. On a malformed or unreadable list prints one error naming the
# file and returns 1.
fm_worker_account_list() {
  local harness=$1 cfg="$2/claude-accounts" out rc
  [ "$harness" = claude ] || return 0
  out=$(perl -MErrno=ENOENT -e '
    my ($f) = @ARGV;
    unless (lstat $f) {
      exit 3 if $! == ENOENT;
      print STDERR "error: cannot inspect configuration source at $f: $!\n";
      exit 4;
    }
    (-f $f && -r _) or exit 5;
    open(my $fh, "<", $f) or exit 5;
    my $body = do { local $/; <$fh> } // "";
    $body =~ /\A(?:(?:ordinary|\/[^\x00-\x1f\x7f]*)\n)*(?:ordinary|\/[^\x00-\x1f\x7f]*)\n?\z/ or exit 6;
    my %seen;
    for my $entry (split /\n/, $body) {
      exit 7 if $seen{$entry}++;
      print $entry, "\n";
    }
  ' -- "$cfg")
  rc=$?
  case "$rc" in
  0) printf '%s\n' "$out" ;;
  3) return 0 ;;
  4) return 1 ;;
  5)
    echo "error: config/claude-accounts must be a readable regular file: $cfg" >&2
    return 1
    ;;
  7)
    echo "error: config/claude-accounts declares the same account twice: $cfg" >&2
    return 1
    ;;
  *)
    echo "error: config/claude-accounts must hold one account per line, each 'ordinary' or an absolute path, with no blank lines or control characters: $cfg" >&2
    return 1
    ;;
  esac
}

# fm_worker_account_relaunch_request <harness> <config-dir> <prior-harness> <recorded-account> <explicit-account> [<secondmate-id>]
# Prints the declared account a relaunch asks fm_worker_account_select for:
# the explicit one when given, otherwise the task's recorded account when the
# home declares config/claude-accounts and a Claude ship or scout stays on
# Claude. Prints nothing otherwise, so a relaunch without a list re-reads the
# pin exactly as before. Returns 1 when the explicit account holds a control
# character or the list cannot be read.
fm_worker_account_relaunch_request() {
  local harness=$1 config=$2 prior=$3 recorded=$4 explicit=$5 mate=${6:-} listed
  fm_worker_account_request_valid "$explicit" || return 1
  if [ -n "$explicit" ] || [ -n "$mate" ]; then
    printf '%s\n' "$explicit"
    return 0
  fi
  listed=$(fm_worker_account_list "$harness" "$config") || return 1
  [ -n "$listed" ] && [ "$prior" = claude ] || return 0
  printf '%s\n' "$recorded"
}

# fm_worker_account_pi_provider <model>
# Prints the provider an explicit Pi --model <provider>/<id> names. Returns 1,
# silently, for anything else, so no caller can fall back to a guess.
fm_worker_account_pi_provider() {
  local model=$1
  case "$model" in
  */*)
    [ -n "${model%%/*}" ] && [ -n "${model#*/}" ] || return 1
    printf '%s\n' "${model%%/*}"
    ;;
  *) return 1 ;;
  esac
}

# fm_worker_account_check <harness> <declared> <root> <executable> [<provider>] [<setting>]
# Returns 0 only when the runner's own check says the selected root is signed
# in for this launch; otherwise prints one error and returns 1.
fm_worker_account_check() {
  local harness=$1 declared=$2 root=$3 executable=$4 provider=${5:-} setting=${6:-} out verdict name
  [ -n "$setting" ] || setting="config/$(fm_worker_account_file "$harness")"
  local -a clean=(env -i "HOME=${HOME:-}" "PATH=${PATH:-}")
  for name in TMPDIR USER LOGNAME; do
    [ -z "${!name:-}" ] || clean+=("$name=${!name}")
  done
  case "$harness" in
  claude)
    [ -z "$root" ] || clean+=("CLAUDE_CONFIG_DIR=$root")
    if fm_run_timed "$FM_WORKER_ACCOUNT_CHECK_SECONDS" "${clean[@]}" \
      "$executable" auth status >/dev/null 2>&1 </dev/null; then
      return 0
    fi
    if [ -n "$root" ]; then
      echo "error: $setting pins Claude workers to $root, which is not signed in (claude auth status); sign in with CLAUDE_CONFIG_DIR=$root claude, then /login, or change the pin" >&2
    else
      echo "error: $setting pins Claude workers to the ordinary account, which is not signed in (claude auth status); sign in with env -u CLAUDE_CONFIG_DIR claude, then /login, or change the pin" >&2
    fi
    return 1
    ;;
  pi | pi-signed)
    clean+=("PI_CODING_AGENT_DIR=$root")
    out=$(fm_run_timed "$FM_WORKER_ACCOUNT_CHECK_SECONDS" "${clean[@]}" \
      "$executable" auth check --provider "$provider" --json --no-refresh 2>/dev/null </dev/null)
    verdict=$(printf '%s\n' "$out" | jq -r '
      if type != "object" or (has("status") | not) then "list"
      elif .status == "ready" then "ready"
      elif .status == "not_ready" and .reason == "provider_not_found" then "list"
      else "\(.status) \(.reason // "")"
      end' 2>/dev/null)
    case "${verdict:-list}" in
    ready) return 0 ;;
    list)
      if out=$(fm_run_timed "$FM_WORKER_ACCOUNT_CHECK_SECONDS" "${clean[@]}" \
        "$executable" --list-models "$provider" 2>/dev/null </dev/null) &&
        printf '%s\n' "$out" | awk -v p="$provider" 'NR > 1 && $1 == p { found = 1; exit } END { exit !found }'; then
        return 0
      fi
      verdict="no model listed for provider $provider"
      ;;
    esac
    echo "error: $setting pins Pi workers to $declared, which is not signed in for provider '$provider' ($verdict); sign in with PI_CODING_AGENT_DIR=$root $harness, then /login, or change the pin" >&2
    return 1
    ;;
  esac
  return 0
}

# fm_worker_account_orchestrator_root <config-dir>
# Prints the absolute Claude config root named by the home's optional
# config/claude-orchestrator-account file. An absent file prints nothing
# and returns 0, so a home that has not declared an orchestrator account keeps
# today's behavior. A malformed file prints one error naming it and returns 1.
fm_worker_account_orchestrator_root() {
  local config=$1 file="$1/claude-orchestrator-account" body
  [ -e "$file" ] || return 0
  body=$(cat "$file" 2>/dev/null) || body=
  if [ -z "$body" ] || [ "${body#/}" = "$body" ] || [ "$(printf '%s\n' "$body" | wc -l)" -ne 1 ]; then
    echo "error: config/claude-orchestrator-account must hold one absolute path on a single line: $file" >&2
    return 1
  fi
  printf '%s\n' "$body"
}

# fm_worker_account_root <entry>
# Prints the config root an account entry selects: `ordinary` is the vendor
# default ($HOME/.claude for Claude), any other entry is its own absolute path.
fm_worker_account_root() {
  local entry=$1
  if [ "$entry" = ordinary ]; then
    printf '%s\n' "${HOME:-}/.claude"
  else
    printf '%s\n' "$entry"
  fi
}

# fm_worker_account_task_finished <state-dir> <task-id>
# Returns 0 when <state-dir>/<task-id>.status is a regular non-symlink file
# whose latest non-empty status line has leading verb `done` or `failed`.
# Absent, unreadable, empty, or non-terminal status files return 1 so a task
# without a recorded terminal state still counts as active.
fm_worker_account_task_finished() {
  local status_file="$1/$2.status" last
  [ -f "$status_file" ] && [ ! -L "$status_file" ] || return 1
  last=$(awk 'NF { line = $0 } END { print line }' "$status_file" 2>/dev/null) || return 1
  case "$last" in
  done:* | "done "* | failed:* | "failed "*)
    printf '%s\n' "$last" | grep -Eq '^(done|failed)([[:space:]]*\[[^]]*\])*[[:space:]]*:'
    return $?
    ;;
  esac
  return 1
}

# fm_worker_account_orchestrator_quota_cap <root>
# Derives the orchestrator account's allowed worker count (1, 2, or 3) from
# that account's isolated quota-axi reading (--provider claude --profile-only
# --json). Keeps the floor of 1 when quota-axi is absent, fails, or reports
# unknown, tight, or exhausted quota/runway; expands to 2 or 3 when remaining
# quota and usable runway comfortably outlast running work.
fm_worker_account_orchestrator_quota_cap() {
  local root=$1 snap cap
  if ! command -v quota-axi >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    printf '1\n'
    return 0
  fi
  snap=$(fm_run_timed "${FM_ORCHESTRATOR_QUOTA_SECONDS:-30}" \
    env -u QUOTA_AXI_SNAPSHOT CLAUDE_CONFIG_DIR="$root" \
    quota-axi --provider claude --profile-only --json 2>/dev/null </dev/null) || true
  [ -n "$snap" ] || { printf '1\n'; return 0; }
  cap=$(printf '%s\n' "$snap" | jq -r '
    if type != "object" or (.providers | type) != "array" then 1
    else
      ([.providers[]? | select(type == "object" and .provider == "claude")] | first) as $row |
      if $row == null then 1
      elif (["known", "partial"] | index($row.quotaSemantics.status)) == null then 1
      else
        ([$row.quotaSemantics.effectiveAvailability[]? | select(type == "object" and (.scope == "all_models" or .scope == "all_products"))] | first) as $scope |
        ([$row.windows[]? | select(type == "object" and .id == "five_hour")] | first) as $w5 |
        ([$row.windows[]? | select(type == "object" and .id == "seven_day")] | first) as $w7 |
        if $scope == null then 1
        elif (["known", "partial"] | index($scope.status)) == null then 1
        elif ($scope.effectivePercentRemaining | type) != "number" or $scope.effectivePercentRemaining < 25 then 1
        elif ($w5 != null and ($w5.percentRemaining | type) == "number" and $w5.percentRemaining < 25) then 1
        elif ($w7 != null and ($w7.percentRemaining | type) == "number" and $w7.percentRemaining < 20) then 1
        elif ($scope.runway.status == null or $scope.runway.status == "exhausted_now" or $scope.runway.status == "exhausted" or $scope.runway.status == "unknown") then 1
        elif $scope.runway.status == "projected_exhaustion" then
          if ($scope.runway.usableRunwaySeconds | type) != "number" or $scope.runway.usableRunwaySeconds < 14400 then 1
          elif $scope.runway.usableRunwaySeconds < 43200 then 2
          elif $scope.effectivePercentRemaining >= 50 then 3
          else 2
          end
        elif $scope.effectivePercentRemaining >= 50 then 3
        else 2
        end
      end
    end
  ' 2>/dev/null) || cap=1
  case "$cap" in
  1 | 2 | 3) printf '%s\n' "$cap" ;;
  *) printf '1\n' ;;
  esac
}

# fm_worker_account_orchestrator_cap_check <state-dir> <config-dir> <root> <task-id>
# The launch of <task-id> onto Claude config root <root> (empty selects
# $HOME/.claude). While the primary orchestrator is Claude or its harness could
# not be identified (`unknown`), that account's worker allowance is derived from
# its measured quota and runway (fm_worker_account_orchestrator_quota_cap):
# floor of 1 when quota or runway is unknown, tight, or exhausted, expanding to
# 2 or 3 while headroom and runway comfortably outlast running work, bounded
# above by config/claude-orchestrator-worker-cap when present (default ceiling 3).
# An undetected harness (for example a manual launch from a plain terminal) is
# treated like claude, because dropping the cap on unknown evidence would fail
# open and silently oversubscribe the account. Under a positively detected
# non-Claude orchestrator (agy, codex, pi, ...) the account hosts no Claude
# orchestrator, so it is not capped (captain 2026-12-04). Returns 0 when the root
# is not that account, has room, or a non-Claude orchestrator is positively
# detected; prints the deferral reason and returns 1 when it is held; returns 2
# on a malformed config/claude-orchestrator-account or
# config/claude-orchestrator-worker-cap (or a cap path that is not a readable
# regular file).
# Counts this home's active non-secondmate Claude records on the root, excluding
# any with a recorded PR handoff, any whose latest status line is terminal
# (`done` or `failed`), and the task's own record; advisory under concurrent
# launches.
# An optional <config-dir>/claude-orchestrator-worker-cap holding one positive
# integer (comment lines allowed) sets the upper bound for this home, and a
# malformed value returns 2 rather than guessing.
fm_worker_account_orchestrator_cap_check() {
  local state=$1 config=$2 root=${3:-${HOME:-}/.claude} id=$4
  local max_cap=3 cap=1 quota_cap reserved count=0 holders='' meta holder_id account cap_file
  reserved=$(fm_worker_account_orchestrator_root "$config") || return 2
  [ -n "$reserved" ] || return 0
  reserved=$(realpath -m -- "$reserved" 2>/dev/null || printf '%s\n' "$reserved")
  root=$(realpath -m -- "$root" 2>/dev/null || printf '%s\n' "$root")
  [ "$reserved" = "$root" ] || return 0
  case "$(fm_supervision_host_primary)" in
  claude | unknown) ;;
  *) return 0 ;;
  esac
  cap_file="$config/claude-orchestrator-worker-cap"
  if [ -e "$cap_file" ] || [ -L "$cap_file" ]; then
    if [ ! -f "$cap_file" ] || [ ! -r "$cap_file" ]; then
      printf 'error: %s must be a readable regular file\n' "$cap_file" >&2
      return 2
    fi
    # Parse bytes directly so a NUL or control byte cannot smuggle a second
    # value past a line tool, and bound the integer to bash's arithmetic range
    # so an overflow can never reach the comparison below.
    max_cap=$(perl -e '
      open(my $fh, "<", $ARGV[0]) or exit 1;
      my $body = do { local $/; <$fh> } // "";
      $body =~ s/^[^\S\n]*#[^\n]*(?:\n|\z)//mg;
      my @token = $body =~ /(\S+)/g;
      exit 1 unless @token == 1;
      my $value = $token[0];
      exit 1 unless $value =~ /\A[1-9][0-9]*\z/;
      exit 1 if length($value) > 19
        || (length($value) == 19 && $value gt "9223372036854775807");
      print $value;
    ' -- "$cap_file") || {
      printf 'error: %s must hold one positive integer\n' "$cap_file" >&2
      return 2
    }
  fi
  for meta in "$state"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    [ "$meta" != "$state/$id.meta" ] || continue
    [ "$(fm_meta_get "$meta" harness)" = claude ] || continue
    [ "$(fm_meta_get "$meta" kind)" != secondmate ] || continue
    [ -z "$(fm_meta_get "$meta" pr)" ] || continue
    holder_id=$(basename "$meta" .meta)
    fm_worker_account_task_finished "$state" "$holder_id" && continue
    account=$(fm_meta_get "$meta" account)
    [ -n "$account" ] || continue
    account=$(fm_worker_account_root "$account")
    account=$(realpath -m -- "$account" 2>/dev/null || printf '%s\n' "$account")
    [ "$account" = "$root" ] || continue
    count=$((count + 1))
    holders="${holders:+$holders, }$holder_id"
  done
  if [ "$count" -eq 0 ]; then
    return 0
  fi
  if [ "$max_cap" -le 1 ]; then
    cap=1
  else
    quota_cap=$(fm_worker_account_orchestrator_quota_cap "$root")
    cap=$quota_cap
    [ "$cap" -le "$max_cap" ] || cap=$max_cap
  fi
  if [ "$count" -ge "$cap" ]; then
    printf 'deferred: Claude account %s is the orchestrator account and admits at most %s worker beside the orchestrator (%s already holds its place); task %s was not launched and its backlog item stays queued - dispatch it on another declared account or again once that worker finishes\n' \
      "$root" "$cap" "$holders" "$id"
    return 1
  fi
  return 0
}

# fm_worker_account_orchestrator_declared <config-dir> <root>
# Returns 0 when config/claude-accounts declares an entry that resolves to
# <root>, so a declared list may name the account the orchestrator runs on and
# the spawn-time worker cap in bin/fm-spawn.sh governs it. Returns 1 for an
# absent, refused, or unrelated list, so an undeclared orchestrator account
# keeps the strict refusal.
fm_worker_account_orchestrator_declared() {
  local config=$1 want=$2 listed entry eff real
  listed=$(fm_worker_account_list claude "$config") || return 1
  [ -n "$listed" ] || return 1
  real=$(realpath -m -- "$want" 2>/dev/null) && want=$real
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    eff=$(fm_worker_account_root "$entry")
    real=$(realpath -m -- "$eff" 2>/dev/null) && eff=$real
    [ "$eff" != "$want" ] || return 0
  done <<< "$listed"
  return 1
}

# fm_worker_account_orchestrator_guard <config-dir> <effective-root>
# Opt-in launch guard: when the home has config/claude-orchestrator-account
# (one absolute path), a Claude launch whose effective config root equals it is
# refused unless config/claude-accounts declares that same account, in which
# case the spawn-time worker cap on that account (one by default, raised by
# config/claude-orchestrator-worker-cap) governs it (bin/fm-spawn.sh owns that
# gate). An absent file returns 0 and changes nothing. Prints one error
# naming the file and returns 1 on an undeclared match or a malformed file.
fm_worker_account_orchestrator_guard() {
  local config=$1 effective=$2 root reserved
  root=$(fm_worker_account_orchestrator_root "$config") || return 1
  [ -n "$root" ] || return 0
  reserved=$(realpath -m -- "$root" 2>/dev/null) || reserved=$root
  effective=$(realpath -m -- "$effective" 2>/dev/null || printf '%s\n' "$effective")
  if [ "$reserved" = "$effective" ]; then
    fm_worker_account_orchestrator_declared "$config" "$effective" && return 0
    echo "error: this Claude launch would run on $effective, the orchestrator account reserved by $config/claude-orchestrator-account; declare it in config/claude-accounts to run up to one worker beside the orchestrator, which $config/claude-orchestrator-worker-cap can raise, choose another account, or remove $config/claude-orchestrator-account" >&2
    return 1
  fi
  return 0
}

# fm_worker_account_request_valid <account>
# Refuses an --account value holding a control character. Declared entries
# never hold one, and a newline would otherwise split the value before the
# whole-entry membership check or the account= record sees it.
fm_worker_account_request_valid() {
  case "$1" in
  *[[:cntrl:]]*)
    echo "error: --account must name one config/claude-accounts entry exactly, with no control characters" >&2
    return 1
    ;;
  esac
}

# fm_worker_account_select <harness> <config-dir> <model> <executable> [<raw-command>] [<secondmate-id>] [<account>]
# The whole launch-time decision. Prints nothing for an unpinned runner, so
# the caller keeps today's launch unchanged. For a pinned one, or a Claude
# ship or scout launching on a declared config/claude-accounts entry named by
# <account>, prints "declared<TAB>root<TAB>provider", where provider is the
# Pi launch model's own (empty for Claude), after the model guard and the
# sign-in check pass. On refusal prints one error and returns 1.
# bin/fm-spawn.sh runs it before any endpoint exists, and bin/fm-control.sh
# before a relaunch stops the live agent.
fm_worker_account_select() {
  local harness=$1 config=$2 model=$3 executable=$4 raw=${5:-} mate=${6:-} account=${7:-}
  local selection declared root providers word provider='' selected_config setting listed count effective
  fm_worker_account_request_valid "$account" || return 1
  if [ -n "$account" ] && [ "$harness" != claude ]; then
    echo "error: --account names one of config/claude-accounts and applies to Claude workers only, not $harness" >&2
    return 1
  fi
  if [ -n "$account" ] && [ -n "$mate" ]; then
    echo "error: --account applies to ships and scouts; secondmate $mate launches on its own config/secondmate-accounts/$mate/claude-account pin" >&2
    return 1
  fi
  listed=$(fm_worker_account_list "$harness" "$config") || return 1
  if [ -z "$listed" ] && [ -n "$account" ]; then
    echo "error: --account '$account' needs config/claude-accounts, which this home does not declare" >&2
    return 1
  fi
  if [ -n "$listed" ] && { [ -e "$config/claude-account" ] || [ -L "$config/claude-account" ]; }; then
    echo "error: config/claude-accounts and config/claude-account are both present; keep the account list or the single pin, not both" >&2
    return 1
  fi
  selected_config=$(fm_worker_account_config "$harness" "$config" "$mate") || return 1
  setting="config/$(fm_worker_account_file "$harness")"
  [ "$selected_config" = "$config" ] || setting="$selected_config/$(fm_worker_account_file "$harness")"
  if [ -n "$listed" ] && [ -n "$mate" ] && [ "$selected_config" = "$config" ]; then
    echo "error: config/claude-accounts chooses accounts for ships and scouts only; secondmate $mate needs its own pin in config/secondmate-accounts/$mate/claude-account" >&2
    return 1
  elif [ -n "$listed" ] && [ -z "$mate" ]; then
    setting=config/claude-accounts
    if [ -z "$account" ]; then
      count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
      echo "error: config/claude-accounts declares $count Claude accounts, so a Claude ship or scout launch must name one with --account; bin/fm-claude-account-quota.sh measures each, and Firstmate never picks a default" >&2
      return 1
    fi
    declared=
    while IFS= read -r word; do
      [ "$word" != "$account" ] || { declared=$account; break; }
    done <<< "$listed"
    [ -n "$declared" ] || {
      echo "error: account '$account' is not declared in config/claude-accounts; name a declared entry with --account" >&2
      return 1
    }
    declared=$account
    root=$account
    [ "$declared" != ordinary ] || root=
    if [ -n "$root" ] && { [ ! -d "$root" ] || [ ! -r "$root" ] || [ ! -x "$root" ]; }; then
      # shellcheck disable=SC2088  # Literal text for the refusal.
      echo "error: $setting must name readable, searchable existing directories (ordinary means ~/.claude with CLAUDE_CONFIG_DIR unset): $root" >&2
      return 1
    fi
    providers=
  else
    selection=$(fm_worker_account_resolve "$harness" "$selected_config" "$setting") || return 1
    if [ -z "$selection" ]; then
      if [ "$harness" = claude ] && [ "$selected_config" = "$config" ]; then
        effective=${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}
        for word in $raw; do
          case "$word" in
          CLAUDE_CONFIG_DIR=*) effective=${word#CLAUDE_CONFIG_DIR=} ;;
          [A-Za-z_]*=*) ;;
          *) break ;;
          esac
        done
        effective=${effective#[\"\']}
        effective=${effective%[\"\']}
        effective=${effective//\$\{HOME\}/${HOME:-}}
        effective=${effective//\$HOME/${HOME:-}}
        [ -n "$effective" ] || effective=${HOME:-}/.claude
        fm_worker_account_orchestrator_guard "$config" "$effective" || return 1
        return 0
      fi
      [ "$selected_config" = "$config" ] && return 0
      echo "error: secondmate account pin disappeared during selection: $setting" >&2
      return 1
    fi
    declared=${selection%%$'\t'*}
    root=${selection#*$'\t'}
    providers=${root#*$'\t'}
    root=${root%%$'\t'*}
  fi
  if [ "$harness" = claude ]; then
    fm_worker_account_orchestrator_guard "$config" "${root:-${HOME:-}/.claude}" || return 1
    for word in $raw; do
      case "$word" in
      [A-Za-z_]*=*)
        case " CLAUDE_CONFIG_DIR $FM_WORKER_ACCOUNT_CLAUDE_SHED " in
        *" ${word%%=*} "*)
          echo "error: $setting pins Claude workers, but the raw launch command sets ${word%%=*}, which would override the pinned account; remove ${word%%=*} from the raw command, or change or remove $setting" >&2
          return 1
          ;;
        esac
        ;;
      *) break ;;
      esac
    done
  else
    if [ -n "$raw" ]; then
      echo "error: $setting pins Pi workers, and a raw Pi launch command runs verbatim, so it cannot carry the pinned --provider; launch with --harness $harness and --model <provider>/<id> instead" >&2
      return 1
    fi
    provider=$(fm_worker_account_pi_provider "$model") || {
      echo "error: $setting pins Pi workers to providers ($providers), so a Pi launch needs --model <provider>/<id> naming one of them; '${model:-none}' names no provider, and Firstmate does not guess one" >&2
      return 1
    }
    case " $providers " in
    *" $provider "*) ;;
    *)
      echo "error: $setting pins Pi workers to providers ($providers), but --model '$model' names provider '$provider'" >&2
      return 1
      ;;
    esac
  fi
  fm_worker_account_check "$harness" "$declared" "$root" "$executable" "$provider" "$setting" || return 1
  printf '%s\t%s\t%s\n' "$declared" "$root" "$provider"
}

# fm_worker_account_claude_shed
# Prints the `env` launch prefix that unsets the environment credentials Claude
# ranks above a pinned root's stored login. The caller appends the root
# assignment, or -u CLAUDE_CONFIG_DIR for the ordinary account.
fm_worker_account_claude_shed() {
  local var prefix=env
  for var in $FM_WORKER_ACCOUNT_CLAUDE_SHED; do
    prefix="$prefix -u $var"
  done
  printf '%s\n' "$prefix"
}
