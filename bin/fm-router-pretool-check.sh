#!/usr/bin/env bash
# PreToolUse guard for router sessions: the router dispatches and tracks and
# does no task work itself (captain ruling [router-no-task-work]).
#
# Active only when FM_ROUTER=1.  The router launchers
# (data/router/start-router-1.sh and -2.sh) export FM_ROUTER=1 before exec'ing
# Claude Code, and Claude Code passes its environment to PreToolUse hook
# processes; the router handover/restart path preserves the same environment.
# Any other value, including an unset variable, is a silent no-op with no config
# read and no output.
#
# When active, the guard denies Edit, Write, NotebookEdit, and MultiEdit on a
# target outside the router's own state, and denies obvious Bash file-writing
# forms - output redirections, tee, sed/perl/awk in-place edits, cp, mv, rm,
# ln, install, touch, mkdir, truncate, chmod/chown/chgrp, dd of=, find -delete,
# and mutating git subcommands such as commit/checkout/switch/reset/restore -
# when a written target is outside the allow-list.  Unknown helper scripts such
# as bin/fm-tasks-axi.sh (which edits the backlog) are not classified as
# writers, so the router keeps its normal dispatch and tracking commands.  Bash
# read-only commands and the router's own state paths stay allowed.
#
# The allow-list lives in bin/fm-router-pretool-allowlist.conf beside this
# script, one path pattern per line relative to the firstmate home, so it can
# be changed without editing code.  It covers only the router's own state
# (data/router/jobs/, data/router/closed/, data/plans/, data/advisor-calls.md,
# data/mistakes.md, data/mistakes-index.md, state/, and the ordered config/
# files) plus the pre-spawn task inputs data/*/brief.md,
# data/*/dispatch-evidence.md, and data/*/dispatch-resolution.json.  Launchers
# and settings under data/router/, data/extensions/, and per-task deliverables
# are excluded.  If that config is missing, unreadable, empty, or contains no
# valid entries, the guard fails open with a visible warning on stderr and
# exit 0: a broken config must never lock the router out of its own state.
#
# Scope: the router session, identified by FM_ROUTER=1, not a worktree/repo
# shape; the router runs in the firstmate home.  A router session started by a
# supported harness other than Claude is not a shipped configuration: the
# tracked launcher uses `claude remote-control`, and no other primary harness
# launcher exports FM_ROUTER=1.  The Claude entry is registered in
# .claude/settings.json with the standard Grok-inert wrapper used by the other
# tracked Claude hooks.  Codex (.codex/hooks.json), Cursor (.cursor/hooks.json),
# Grok (.grok/hooks/), Antigravity (.agents/hooks.json), Pi, OpenCode, omp, and
# Kimi have their own hook surfaces and are not applicable because they never
# start a router session here.
#
# Spawned workers do not inherit this scope: bin/fm-spawn.sh unsets FM_ROUTER at
# every launch boundary, and the tmux backend scrubs it from the shared server
# and session environments so a long-lived server cannot hand it to new panes.
#
# Usage:
#   <PreToolUse JSON on stdin> | bin/fm-router-pretool-check.sh [--claude]
#
# Stdin mode extracts the Claude payload's .tool_name/.tool_input (with
# toolName/toolInput fallbacks).  --claude is accepted for the tracked
# registration and is also the only output shape: a deny writes Claude's
# permission decision object to stderr, leaves stdout empty, and exits 2.
# Allow, no-op, and fail-open all exit 0; fail-open config errors warn on stderr.
set -u

usage() {
  cat <<'EOF'
Usage: fm-router-pretool-check.sh [--claude]

Reads a Claude PreToolUse-style JSON payload on stdin.
With FM_ROUTER=1, denies file edits/writes outside the router allow-list in
bin/fm-router-pretool-allowlist.conf (relative to the firstmate home), which
covers the router's own state and pre-spawn task inputs, and denies obvious
Bash file-writing forms whose target is outside that list.
Without FM_ROUTER=1 it is a silent no-op.
Exits 0 to allow and 2 to deny, naming the [router-no-task-work] rule and
telling the router to dispatch a worker.  A missing or unreadable allow-list
fails open with a visible warning on stderr.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --claude)
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

# No-op for every session that is not a router; do not read the config here.
if [ "${FM_ROUTER:-}" != "1" ]; then
  exit 0
fi

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || {
  echo "warning: [router-no-task-work] could not resolve the hook directory; allowing this tool call (fail-open)" >&2
  exit 0
}
ALLOWLIST="$SCRIPT_DIR/fm-router-pretool-allowlist.conf"
if [ -n "${FM_HOME:-}" ]; then
  FM_HOME_ROOT=$FM_HOME
elif [ -n "${CLAUDE_PROJECT_DIR:-}" ]; then
  FM_HOME_ROOT=$CLAUDE_PROJECT_DIR
else
  FM_HOME_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/.." 2>/dev/null && pwd -P) || FM_HOME_ROOT=$SCRIPT_DIR
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "warning: [router-no-task-work] python3 is unavailable; allowing this tool call (fail-open)" >&2
  exit 0
fi

PY_GUARD=$(cat <<'PY'
import fnmatch
import json
import os
import re
import shlex
import sys

ROOT = os.path.realpath(sys.argv[1] if sys.argv[1] else os.getcwd())
ALLOWLIST_PATH = sys.argv[2]

SEPARATORS = {";", "&&", "||", "|", "|&", "&", "(", ")", "\n"}
REDIR_OUT = {">", ">>", ">|", "&>", "&>>", "<>"}
REDIR_FD = {">&"}
REDIR_IN = {"<", "<<", "<<-", "<<<"}
OPERATORS = (
    "<<<", "<<-", "&>>", "&>", "<<", ">>", ">|", ">&", "<>", "&&", "||",
    "|&", ";", "|", "&", ">", "<", "(", ")",
)
DEVICE_OK = {"/dev/null", "/dev/stdout", "/dev/stderr", "/dev/tty"}
ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
SHELLS = {"sh", "bash", "dash", "zsh", "ksh", "mksh"}
GIT_MUTATING = {
    "commit", "checkout", "switch", "reset", "restore", "clean", "merge",
    "rebase", "cherry-pick", "revert", "apply", "am", "add", "rm", "mv",
}


def warn_fail_open(message):
    sys.stderr.write("warning: [router-no-task-work] %s; allowing this tool call (fail-open)\n" % message)
    sys.exit(0)


def compile_pattern(raw):
    p = raw.strip().replace("\\", "/")
    if not p or p.startswith("#"):
        return None
    if p.startswith("./"):
        p = p[2:]
    is_dir = p.endswith("/")
    while p.endswith("/"):
        p = p[:-1]
    if not p or p.startswith("/"):
        return None
    has_wildcard = any(char in p for char in "*?")
    out = []
    i = 0
    while i < len(p):
        char = p[i]
        if char == "*":
            if i + 1 < len(p) and p[i + 1] == "*":
                out.append(".*")
                i += 2
                continue
            out.append("[^/]*")
        elif char == "?":
            out.append("[^/]")
        else:
            out.append(re.escape(char))
        i += 1
    body = "".join(out)
    if is_dir and has_wildcard:
        return re.compile("^" + body + "/.*$")
    if is_dir:
        return re.compile("^" + body + "(?:/.*)?$")
    return re.compile("^" + body + "$")


def load_allowlist():
    try:
        with open(ALLOWLIST_PATH, "r", encoding="utf-8") as handle:
            lines = handle.read().splitlines()
    except (OSError, UnicodeError) as exc:
        detail = getattr(exc, "strerror", None) or str(exc)
        warn_fail_open("allow-list %s is unreadable (%s)" % (ALLOWLIST_PATH, detail))
    patterns = []
    for line in lines:
        compiled = compile_pattern(line)
        if compiled is not None:
            patterns.append(compiled)
    if not patterns:
        warn_fail_open("allow-list %s has no usable entries" % ALLOWLIST_PATH)
    return patterns


PATTERNS = load_allowlist()


def resolve_target(raw, cwd):
    path = os.path.expanduser(raw)
    if not os.path.isabs(path):
        path = os.path.join(cwd, path)
    return os.path.realpath(path)


def is_allowed(real_path):
    try:
        rel = os.path.relpath(real_path, ROOT)
    except ValueError:
        return False
    rel = rel.replace(os.sep, "/")
    if rel == ".." or rel.startswith("../") or os.path.isabs(rel):
        return False
    return any(pattern.match(rel) for pattern in PATTERNS)


def deny_reason(form, target):
    return (
        "[router-no-task-work] the router dispatches and tracks and does no task "
        "work itself; %s is blocked (%s). Dispatch a worker with bin/fm-brief.sh "
        "and bin/fm-spawn.sh instead." % (form, target)
    )


def check_paths(raw_paths, cwd, form):
    for raw in raw_paths:
        if raw is None or raw == "" or raw == "-":
            continue
        if raw in DEVICE_OK:
            continue
        real = resolve_target(raw, cwd)
        if raw in DEVICE_OK or real in DEVICE_OK:
            continue
        if is_allowed(real):
            continue
        if raw.endswith("/") and is_allowed(os.path.join(real, "__child__")):
            continue
        return deny_reason(form, raw)
    return None


def tokenize(source):
    tokens = []
    i = 0
    n = len(source)
    after_heredoc_op = None
    pending_heredocs = []

    def add_word(value, start, end):
        nonlocal after_heredoc_op
        tokens.append(("word", value, start, end))
        if after_heredoc_op is not None:
            strip_tabs, op = after_heredoc_op
            pending_heredocs.append((value, strip_tabs))
            after_heredoc_op = None

    while i < n:
        ch = source[i]
        if ch in " \t\r":
            i += 1
            continue
        if ch == "\n":
            tokens.append(("op", "\n", i, i + 1))
            i += 1
            for delim, strip_tabs in pending_heredocs:
                while i < n:
                    nl = source.find("\n", i)
                    end = n if nl == -1 else nl
                    line = source[i:end]
                    i = end + 1 if nl != -1 else n
                    candidate = line.lstrip("\t") if strip_tabs else line
                    if candidate == delim:
                        break
            pending_heredocs = []
            continue
        if ch == "#":
            while i < n and source[i] != "\n":
                i += 1
            continue
        matched_op = None
        for op in OPERATORS:
            if source.startswith(op, i):
                matched_op = op
                break
        if matched_op is not None:
            start = i
            i += len(matched_op)
            tokens.append(("op", matched_op, start, i))
            if matched_op in ("<<", "<<-"):
                after_heredoc_op = (matched_op == "<<-", matched_op)
            continue

        start = i
        buf = []
        while i < n:
            ch = source[i]
            if ch in " \t\r\n":
                break
            if any(source.startswith(op, i) for op in OPERATORS):
                break
            if ch == "\\":
                if i + 1 < n and source[i + 1] == "\n":
                    i += 2
                    continue
                if i + 1 < n:
                    buf.append(source[i + 1])
                    i += 2
                    continue
                i += 1
                continue
            if ch == "'":
                j = source.find("'", i + 1)
                if j == -1:
                    buf.append(source[i + 1:])
                    i = n
                    break
                buf.append(source[i + 1:j])
                i = j + 1
                continue
            if ch == '"':
                i += 1
                while i < n:
                    c2 = source[i]
                    if c2 == '"':
                        i += 1
                        break
                    if c2 == "\\" and i + 1 < n:
                        nxt = source[i + 1]
                        if nxt in '"\\$`\n':
                            if nxt != "\n":
                                buf.append(nxt)
                            i += 2
                            continue
                        buf.append("\\")
                        buf.append(nxt)
                        i += 2
                        continue
                    buf.append(c2)
                    i += 1
                continue
            if ch == "$" and i + 1 < n and source[i + 1] == "'":
                i += 2
                while i < n:
                    c2 = source[i]
                    if c2 == "'":
                        i += 1
                        break
                    if c2 == "\\" and i + 1 < n:
                        nxt = source[i + 1]
                        simple = {"n": "\n", "t": "\t", "r": "\r", "\\": "\\", "'": "'", '"': '"'}
                        if nxt in simple:
                            buf.append(simple[nxt])
                            i += 2
                            continue
                        buf.append(source[i + 1:i + 3])
                        i += 2
                        continue
                    buf.append(c2)
                    i += 1
                continue
            buf.append(ch)
            i += 1
        add_word("".join(buf), start, i)
    return tokens


def parse_commands(tokens):
    commands = []
    words = []
    redirs = []
    last_end = -1
    i = 0
    n = len(tokens)
    while i < n:
        kind, value, start, end = tokens[i]
        if kind == "op" and value in SEPARATORS:
            if words or redirs:
                commands.append((words, redirs))
                words = []
                redirs = []
            last_end = -1
            i += 1
            continue
        if kind == "op" and (value in REDIR_OUT or value in REDIR_FD or value in REDIR_IN):
            if words and words[-1].isdigit() and last_end == start:
                words.pop()
            last_end = -1
            if value in REDIR_IN:
                if i + 1 < n and tokens[i + 1][0] == "word":
                    i += 2
                else:
                    i += 1
                continue
            if i + 1 < n and tokens[i + 1][0] == "word":
                target = tokens[i + 1][1]
                if value == ">&" and re.fullmatch(r"\d+|-", target):
                    i += 2
                    continue
                redirs.append((value, target))
                i += 2
                continue
            i += 1
            continue
        if kind == "word":
            words.append(value)
            last_end = end
            i += 1
            continue
        i += 1
    if words or redirs:
        commands.append((words, redirs))
    return commands


def strip_prefix(words):
    i = 0
    while i < len(words):
        word = words[i]
        if ASSIGN_RE.match(word):
            i += 1
            continue
        if word in ("if", "then", "else", "elif", "do", "while", "until", "!", "{", "}"):
            i += 1
            continue
        if word in ("time", "nohup", "builtin", "exec", "command"):
            i += 1
            while i < len(words) and words[i].startswith("-") and words[i] != "--":
                i += 1
            if i < len(words) and words[i] == "--":
                i += 1
            continue
        if word == "env":
            i += 1
            while i < len(words):
                arg = words[i]
                if arg == "--":
                    i += 1
                    break
                if arg.startswith("-") or ASSIGN_RE.match(arg):
                    i += 1
                    continue
                break
            continue
        if word == "sudo":
            i += 1
            while i < len(words):
                arg = words[i]
                if arg == "--":
                    i += 1
                    break
                if arg in ("-u", "-g", "-h", "-p", "-C", "-D", "-R", "-T", "-U"):
                    i += 2
                    continue
                if arg.startswith("-"):
                    i += 1
                    continue
                break
            continue
        if word == "timeout":
            i += 1
            while i < len(words) and words[i].startswith("-"):
                i += 1
            if i < len(words):
                i += 1
            continue
        if word in ("nice", "ionice", "stdbuf"):
            i += 1
            while i < len(words) and words[i].startswith("-"):
                i += 1
            continue
        break
    return words[i:]


def parse_operands(args, value_opts=(), target_opts=()):
    operands = []
    target = None
    i = 0
    end_opts = False
    while i < len(args):
        arg = args[i]
        if end_opts:
            operands.append(arg)
            i += 1
            continue
        if arg == "--":
            end_opts = True
            i += 1
            continue
        if arg.startswith("-") and arg != "-":
            base = arg.split("=", 1)[0]
            if base in target_opts:
                if "=" in arg:
                    target = arg.split("=", 1)[1]
                    i += 1
                    continue
                if i + 1 < len(args):
                    target = args[i + 1]
                    i += 2
                    continue
                i += 1
                continue
            for opt in target_opts:
                if len(opt) == 2 and opt.startswith("-") and arg.startswith(opt) and len(arg) > 2:
                    target = arg[2:]
                    i += 1
                    break
            else:
                if base in value_opts:
                    if "=" not in arg and i + 1 < len(args):
                        i += 2
                        continue
                    i += 1
                    continue
                i += 1
                continue
            continue
        operands.append(arg)
        i += 1
    return operands, target


def sed_like_targets(args):
    inplace = False
    has_script_opt = False
    operands = []
    i = 0
    end_opts = False
    while i < len(args):
        arg = args[i]
        if end_opts:
            operands.append(arg)
            i += 1
            continue
        if arg == "--":
            end_opts = True
            i += 1
            continue
        if arg.startswith("--"):
            if arg == "--in-place" or arg.startswith("--in-place="):
                inplace = True
            elif arg in ("--expression", "--file"):
                has_script_opt = True
                if i + 1 < len(args):
                    i += 2
                    continue
            i += 1
            continue
        if arg.startswith("-") and arg != "-":
            opts = arg[1:]
            j = 0
            while j < len(opts):
                ch = opts[j]
                if ch == "i":
                    inplace = True
                elif ch in ("e", "f"):
                    has_script_opt = True
                    if j == len(opts) - 1 and i + 1 < len(args):
                        i += 1
                    break
                j += 1
            i += 1
            continue
        operands.append(arg)
        i += 1
    if not has_script_opt and operands:
        operands.pop(0)
    return inplace, operands


def shell_c_script(args):
    i = 0
    while i < len(args):
        arg = args[i]
        if arg == "--":
            return None
        if arg.startswith("-") and arg != "-":
            if "c" in arg[1:]:
                return args[i + 1] if i + 1 < len(args) else None
            i += 1
            continue
        return None
    return None


def mutating_git(core, cwd):
    args = core[1:]
    repo_cwd = cwd
    repo_raw = None
    i = 0
    sub = None
    while i < len(args):
        arg = args[i]
        if arg == "-C":
            if i + 1 < len(args):
                repo_raw = args[i + 1]
                repo_cwd = resolve_target(args[i + 1], cwd)
                i += 2
                continue
            i += 1
            continue
        if arg.startswith("-C") and len(arg) > 2:
            repo_raw = arg[2:]
            repo_cwd = resolve_target(arg[2:], cwd)
            i += 1
            continue
        if arg.startswith("--git-dir=") or arg.startswith("--work-tree="):
            i += 1
            continue
        if arg in ("--git-dir", "--work-tree"):
            i += 2
            continue
        if arg == "-c":
            i += 2
            continue
        if arg.startswith("-") and arg != "-":
            i += 1
            continue
        sub = arg
        break
    if sub in GIT_MUTATING:
        target = repo_raw if repo_raw is not None else repo_cwd
        return "git " + sub, [target]
    if sub == "stash" and i + 1 < len(args) and args[i + 1] in ("list", "show"):
        return None
    return None


def classify(command, base_cwd, depth=0):
    if depth > 4:
        return None
    try:
        tokens = tokenize(command)
    except Exception:
        return None
    cwd = base_cwd
    for words, redirs in parse_commands(tokens):
        for op, target in redirs:
            reason = check_paths([target], cwd, "Bash output redirection " + op)
            if reason:
                return reason
        if not words:
            continue
        core = strip_prefix(words)
        if not core:
            continue
        cmd = core[0]
        args = core[1:]
        base = os.path.basename(cmd)

        if base in ("cd", "pushd"):
            if len(args) == 1 and args[0] != "-" and not args[0].startswith("-"):
                cwd = resolve_target(args[0], cwd)
            continue

        if base in SHELLS:
            script = shell_c_script(args)
            if script is not None:
                reason = classify(script, cwd, depth + 1)
                if reason:
                    return reason
            continue
        if base == "eval":
            reason = classify(" ".join(args), cwd, depth + 1)
            if reason:
                return reason
            continue

        if base == "tee":
            operands, _ = parse_operands(args)
            reason = check_paths(operands, cwd, "tee write")
            if reason:
                return reason
            continue
        if base in ("cp", "install"):
            operands, target = parse_operands(
                args,
                value_opts=("-m", "--mode", "-o", "--owner", "-g", "--group", "-S", "--suffix"),
                target_opts=("-t", "--target-directory"),
            )
            if base == "install" and "-d" in args:
                reason = check_paths(operands, cwd, "install -d")
            elif target is not None:
                reason = check_paths([target], cwd, base + " write")
            elif len(operands) >= 2:
                reason = check_paths([operands[-1]], cwd, base + " write")
            else:
                reason = None
            if reason:
                return reason
            continue
        if base == "mv":
            operands, target = parse_operands(
                args,
                value_opts=("-S", "--suffix"),
                target_opts=("-t", "--target-directory"),
            )
            paths = list(operands)
            if target is not None:
                paths.append(target)
            reason = check_paths(paths, cwd, "mv")
            if reason:
                return reason
            continue
        if base == "rm":
            operands, _ = parse_operands(args)
            reason = check_paths(operands, cwd, "rm")
            if reason:
                return reason
            continue
        if base in ("mkdir", "rmdir", "touch", "truncate"):
            value_opts = ()
            if base == "mkdir":
                value_opts = ("-m", "--mode")
            elif base == "touch":
                value_opts = ("-d", "--date", "-t", "-r", "--reference")
            elif base == "truncate":
                value_opts = ("-s", "--size", "-r", "--reference")
            operands, _ = parse_operands(args, value_opts=value_opts)
            reason = check_paths(operands, cwd, base)
            if reason:
                return reason
            continue
        if base in ("chmod", "chown", "chgrp"):
            operands, _ = parse_operands(args)
            if any(arg.startswith("--reference") for arg in args):
                paths = operands
            else:
                paths = operands[1:] if len(operands) >= 2 else []
            reason = check_paths(paths, cwd, base)
            if reason:
                return reason
            continue
        if base == "ln":
            operands, target = parse_operands(
                args,
                value_opts=("-S", "--suffix"),
                target_opts=("-t", "--target-directory"),
            )
            paths = list(operands)
            if target is not None:
                paths.append(target)
            reason = check_paths(paths, cwd, "ln")
            if reason:
                return reason
            continue
        if base == "dd":
            targets = [arg[3:] for arg in args if arg.startswith("of=")]
            reason = check_paths(targets, cwd, "dd of=")
            if reason:
                return reason
            continue
        if base == "sed":
            inplace, targets = sed_like_targets(args)
            if inplace:
                reason = check_paths(targets, cwd, "sed -i")
                if reason:
                    return reason
            continue
        if base == "perl":
            opted = [arg for arg in args if arg.startswith("-") and "i" in arg[1:]]
            if opted:
                inplace, targets = sed_like_targets(args)
                reason = check_paths(targets, cwd, "perl -i")
                if reason:
                    return reason
            continue
        if base == "find" and "-delete" in args:
            paths = []
            started = False
            for arg in args:
                if arg in ("-L", "-H", "-P") and not started:
                    continue
                if arg.startswith("-") or arg in ("(", "!", ",", ")"):
                    started = True
                    continue
                if not started:
                    paths.append(arg)
            if not paths:
                paths = ["."]
            reason = check_paths(paths, cwd, "find -delete")
            if reason:
                return reason
            continue
        if base == "git":
            hit = mutating_git(core, cwd)
            if hit:
                form, paths = hit
                reason = check_paths(paths, cwd, form)
                if reason:
                    return reason
            continue
    return None


def emit_deny(reason):
    payload = {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
        },
        "systemMessage": reason,
    }
    sys.stderr.write(json.dumps(payload, separators=(",", ":")) + "\n")
    sys.exit(2)


def main():
    raw = sys.stdin.read()
    if not raw.strip():
        return 0
    try:
        data = json.loads(raw)
    except ValueError:
        return 0
    if not isinstance(data, dict):
        return 0
    tool = data.get("tool_name")
    if not isinstance(tool, str) or not tool:
        tool = data.get("toolName")
    if not isinstance(tool, str) or not tool:
        return 0
    tool_input = data.get("tool_input")
    if not isinstance(tool_input, dict):
        tool_input = data.get("toolInput")
    if not isinstance(tool_input, dict):
        tool_input = {}
    cwd = data.get("cwd")
    if not isinstance(cwd, str) or not cwd:
        cwd = os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd()
    if not os.path.isabs(cwd):
        cwd = os.path.abspath(cwd)
    cwd = os.path.realpath(cwd)

    normalized = tool.lower()
    if normalized in ("edit", "write", "notebookedit", "multiedit"):
        path = None
        for key in ("file_path", "filePath", "notebook_path", "notebookPath", "path"):
            value = tool_input.get(key)
            if isinstance(value, str) and value:
                path = value
                break
        if path is None:
            return 0
        if path in DEVICE_OK:
            return 0
        real = resolve_target(path, cwd)
        if real in DEVICE_OK or is_allowed(real):
            return 0
        emit_deny(deny_reason(tool + " write", path))

    if normalized == "bash":
        command = tool_input.get("command")
        if not isinstance(command, str) or not command.strip():
            return 0
        reason = classify(command, cwd)
        if reason:
            emit_deny(reason)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except SystemExit:
        raise
    except Exception as exc:
        warn_fail_open("unexpected hook error (%s)" % exc)
PY
)

exec python3 -c "$PY_GUARD" "$FM_HOME_ROOT" "$ALLOWLIST"
