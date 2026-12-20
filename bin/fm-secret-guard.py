#!/usr/bin/env python3
"""fm-secret-guard.py - local secret redaction and command-line refusal.

This script is the single scanner used by the Claude hooks, the OpenCode
plugin, and the tests. It never prints a secret value: known values are
compared by SHA-256 hash (with an in-memory prefix index for locating
candidates in text), credential-shaped tokens are redacted by pattern, and a
refusal returns only a fixed reason label.

Known secret sources are read from local, gitignored configuration:

  config/secret-guard-sources   one file or directory path per line

The config path resolves from FM_CONFIG_OVERRIDE, then FM_HOME/config, then
the config directory beside this script's repository root. There is no
auto-discovery of credential stores; the operator provisions the file. For a
directory source, files named config or known_hosts and files ending in .pub
are skipped, along with README files and the .git and __pycache__ directories.

Subcommands:
  check-command   read a command line on stdin; exit 0 allow, exit 2 deny
  redact          redact stdin text to stdout
  hook-post       redact a Claude PostToolUse JSON payload
  hook-failure    redact a Claude PostToolUseFailure JSON payload
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import sys
from collections import defaultdict
from pathlib import Path

REDACTED = "[REDACTED:secret]"
MIN_SECRET_LEN = 8

PLACEHOLDER_RE = re.compile(
    r"^(?:\[?redacted[^\]]*\]?|\$\{?[A-Za-z_][A-Za-z0-9_]*\}?|<[^>]+>|"
    r"\*+|x{4,}|\.{3,}|[_-]+|null|none|true|false|example|changeme|placeholder|"
    r"your[_-].*)$",
    re.IGNORECASE,
)

ASSIGNMENT_RE = re.compile(
    r"^\s*(?:export\s+)?[A-Za-z_][A-Za-z0-9_.-]*\s*[:=]\s*(.+?)\s*$"
)
JSON_FIELD_RE = re.compile(r'"[^"\\]*"\s*:\s*"([^"\\]+)"')

HEX_RE = re.compile(r"^[0-9a-fA-F]+$")
UUID_RE = re.compile(
    r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-"
    r"[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
)
ULID_RE = re.compile(r"^[0-9A-HJKMNP-TV-Z]{26}$")

KEYWORDS = (
    r"(?:api[ _-]?key|apikey|access[_-]?token|refresh[_-]?token|id[_-]?token|"
    r"auth[_-]?token|client[_-]?secret|secret|token|password|passwd|"
    r"authorization|auth[_-]?header|credential|credentials)"
)
LONG_KEYWORDS = r"(?:key|token|secret|authorization|auth|credential|credentials)"

PATTERN_SPECS = [
    (
        re.compile(
            r"""(?i)(?<![A-Za-z0-9-])["']?(?P<prefix>(?:proxy-)?authorization|"""
            r"""authentication|x-(?:api|auth)-key|api[_-]?key|apikey)["']?\s*:\s*"""
            r"""["']?(?:(?:bearer|basic|token)\s+)?(?P<secret>[^\s"',;]{8,})"""
        ),
        "shape",
    ),
    (
        re.compile(
            r"(?i)(?<![A-Za-z0-9-])(?P<prefix>bearer\s+)"
            r"(?P<secret>[A-Za-z0-9._~+/=-]{8,})"
        ),
        "shape",
    ),
    (
        re.compile(
            rf"""(?i)(?<![A-Za-z0-9-])["']?{KEYWORDS}["']?\s*[=:]\s*"""
            rf"""["']?(?P<secret>[^"'\s,;]{{8,}})"""
        ),
        "shape",
    ),
    (
        re.compile(
            r"""(?i)(?<![A-Za-z0-9_-])(?P<prefix>--?(?:api[ _-]?key|token|secret|"""
            r"""password|passwd|client[_-]?secret)(?:=|\s+)["']?)"""
            r"""(?P<secret>[^"'\s,;]{8,})"""
        ),
        "shape",
    ),
    (
        re.compile(r"(?<![A-Za-z0-9_-])(?P<secret>hak_[A-Za-z0-9_-]{8,})"),
        "prefix",
    ),
    (
        re.compile(r"(?<![A-Za-z0-9_-])(?P<secret>sk-[A-Za-z0-9_-]{8,})"),
        "prefix",
    ),
    (
        re.compile(
            rf"""(?i)(?<![A-Za-z0-9-])["']?{LONG_KEYWORDS}["']?\s*[=:]\s*"""
            rf"""["']?(?P<secret>[A-Za-z0-9_-]{{24,}}={{0,2}})"""
        ),
        "long",
    ),
    (
        re.compile(
            r"""(?i)(?<![A-Za-z0-9-])(?P<prefix>(?:api[ _-]?key|key|token|secret|"""
            r"""authorization)\s+)(?P<secret>[A-Za-z0-9_-]{24,}={0,2})"""
        ),
        "long",
    ),
]


def _is_placeholder(value: str) -> bool:
    return bool(PLACEHOLDER_RE.match(value.strip()))


def _has_credential_shape(value: str) -> bool:
    value = value.strip().strip("\"'")
    if len(value) < MIN_SECRET_LEN or len(value) > 4096:
        return False
    if _is_placeholder(value):
        return False
    if not re.search(r"[A-Za-z0-9]", value):
        return False
    if value.isalpha() and value.islower():
        return False
    has_digit = any(ch.isdigit() for ch in value)
    has_upper = any(ch.isupper() for ch in value)
    has_lower = any(ch.islower() for ch in value)
    if has_digit:
        return True
    if has_upper and has_lower:
        return True
    if value.endswith("=") and has_lower:
        return True
    return False


def _has_long_credential_shape(value: str) -> bool:
    if len(value) < 24 or not _has_credential_shape(value):
        return False
    if HEX_RE.match(value) or UUID_RE.match(value) or ULID_RE.match(value):
        return False
    has_upper = any(ch.isupper() for ch in value)
    has_lower = any(ch.islower() for ch in value)
    if not (has_upper and has_lower):
        return False
    return any(ch.isdigit() or ch in "_-=" for ch in value)


def _config_candidates() -> list[Path]:
    override = os.environ.get("FM_CONFIG_OVERRIDE", "")
    home = os.environ.get("FM_HOME", "")
    script_root = Path(__file__).resolve().parent.parent
    if override:
        return [Path(override) / "secret-guard-sources"]
    if home:
        return [Path(home) / "config" / "secret-guard-sources"]
    return [script_root / "config" / "secret-guard-sources"]


def _load_source_entries() -> list[str]:
    for config_path in _config_candidates():
        try:
            text = config_path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        entries = []
        for line in text.splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            entries.append(line)
        return entries
    return []


def _expand_path(raw: str) -> str:
    return os.path.abspath(os.path.expanduser(raw))


def _extract_candidates(text: str) -> list[str]:
    candidates: list[str] = []

    def add(value: str) -> None:
        value = value.strip().strip("\"'")
        if len(value) < MIN_SECRET_LEN or len(value) > 4096:
            return
        if "\n" in value or "\r" in value or "\x00" in value:
            return
        if _is_placeholder(value):
            return
        candidates.append(value)

    stripped = text.strip()
    if stripped and "\n" not in stripped:
        add(stripped)

    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or line.startswith("//"):
            continue
        assignment = ASSIGNMENT_RE.match(line)
        if assignment:
            add(assignment.group(1))
        else:
            json_fields = list(JSON_FIELD_RE.finditer(line))
            if json_fields:
                for match in json_fields:
                    add(match.group(1))
            else:
                add(line)
    return candidates


class SecretIndex:
    def __init__(self) -> None:
        self._by_prefix: dict[str, list[tuple[int, str]]] = defaultdict(list)
        self._seen: set[tuple[int, str]] = set()

    def add(self, value: str) -> None:
        if len(value) < MIN_SECRET_LEN or _is_placeholder(value):
            return
        digest = hashlib.sha256(value.encode("utf-8", "surrogatepass")).hexdigest()
        key = (len(value), digest)
        if key in self._seen:
            return
        self._seen.add(key)
        self._by_prefix[value[:8]].append(key)

    def load(self, entries: list[str]) -> None:
        for raw in entries:
            path = _expand_path(raw)
            if os.path.isdir(path):
                for dirpath, dirnames, filenames in os.walk(
                    path, followlinks=False
                ):
                    dirnames[:] = [
                        d for d in dirnames if d not in (".git", "__pycache__")
                    ]
                    for name in filenames:
                        lowered = name.lower()
                        if lowered in ("config", "known_hosts"):
                            continue
                        if lowered.endswith(".pub") or lowered.startswith("readme"):
                            continue
                        self._load_file(os.path.join(dirpath, name))
            elif os.path.isfile(path):
                self._load_file(path)

    def _load_file(self, path: str) -> None:
        try:
            with open(path, "rb") as handle:
                data = handle.read(4 * 1024 * 1024 + 1)
        except OSError:
            return
        if not data or len(data) > 4 * 1024 * 1024 or b"\x00" in data:
            return
        text = data.decode("utf-8", "replace")
        for candidate in _extract_candidates(text):
            self.add(candidate)

    def find_spans(self, text: str) -> list[tuple[int, int]]:
        spans: list[tuple[int, int]] = []
        if not self._by_prefix or not text:
            return spans
        for prefix, entries in self._by_prefix.items():
            start = 0
            while True:
                pos = text.find(prefix, start)
                if pos < 0:
                    break
                for length, digest in entries:
                    end = pos + length
                    if end > len(text):
                        continue
                    fragment = text[pos:end]
                    if (
                        hashlib.sha256(
                            fragment.encode("utf-8", "surrogatepass")
                        ).hexdigest()
                        == digest
                    ):
                        spans.append((pos, end))
                start = pos + 1
        return spans

    def contains(self, text: str) -> bool:
        return bool(self.find_spans(text))


def _pattern_spans(text: str) -> list[tuple[int, int]]:
    spans: list[tuple[int, int]] = []
    for regex, check in PATTERN_SPECS:
        for match in regex.finditer(text):
            secret = match.group("secret")
            if not secret or _is_placeholder(secret):
                continue
            if check == "shape" and not _has_credential_shape(secret):
                continue
            if check == "long" and not _has_long_credential_shape(secret):
                continue
            spans.append(match.span("secret"))
    return spans


def _select_non_overlapping(spans: list[tuple[int, int]]) -> list[tuple[int, int]]:
    ordered = sorted(set(spans), key=lambda span: (span[0], -(span[1] - span[0])))
    selected: list[tuple[int, int]] = []
    last_end = -1
    for start, end in ordered:
        if start < last_end:
            continue
        selected.append((start, end))
        last_end = end
    return selected


def redact_text(text: str, index: SecretIndex) -> str:
    if not text:
        return text
    spans = index.find_spans(text) + _pattern_spans(text)
    selected = _select_non_overlapping(spans)
    if not selected:
        return text
    parts: list[str] = []
    last = 0
    for start, end in selected:
        parts.append(text[last:start])
        parts.append(REDACTED)
        last = end
    parts.append(text[last:])
    return "".join(parts)


def check_command(cmd: str, index: SecretIndex) -> str:
    if not cmd or not cmd.strip():
        return ""
    if index.contains(cmd):
        return "known-secret: command line contains a known secret value"
    if _pattern_spans(cmd):
        return "secret-pattern: command line contains a secret-looking credential"
    return ""


def _redact_json_value(value, index: SecretIndex):
    if isinstance(value, str):
        return redact_text(value, index)
    if isinstance(value, list):
        return [_redact_json_value(item, index) for item in value]
    if isinstance(value, dict):
        return {key: _redact_json_value(item, index) for key, item in value.items()}
    return value


def _hook_redact(payload_text: str, index: SecretIndex, mode: str) -> str:
    try:
        payload = json.loads(payload_text)
    except (ValueError, TypeError):
        return ""
    if not isinstance(payload, dict):
        return ""
    if mode == "failure":
        original = payload.get("error")
        if not isinstance(original, str):
            return ""
        redacted = redact_text(original, index)
        if redacted == original:
            return ""
        return json.dumps(
            {
                "hookSpecificOutput": {
                    "hookEventName": "PostToolUseFailure",
                    "updatedToolOutput": redacted,
                }
            },
            ensure_ascii=False,
        )
    if "tool_response" not in payload:
        return ""
    original = payload.get("tool_response")
    redacted = _redact_json_value(original, index)
    if redacted == original:
        return ""
    return json.dumps(
        {
            "hookSpecificOutput": {
                "hookEventName": "PostToolUse",
                "updatedToolOutput": redacted,
            }
        },
        ensure_ascii=False,
    )


def _build_index() -> SecretIndex:
    index = SecretIndex()
    index.load(_load_source_entries())
    return index


def main(argv: list[str]) -> int:
    if len(argv) < 2 or argv[1] in ("-h", "--help"):
        print(__doc__.strip())
        return 0
    mode = argv[1]
    if mode not in ("check-command", "redact", "hook-post", "hook-failure"):
        print("fm-secret-guard: unknown mode", file=sys.stderr)
        return 1
    index = _build_index()

    if mode == "check-command":
        reason = check_command(sys.stdin.read(), index)
        if reason:
            print(reason, file=sys.stderr)
            return 2
        return 0

    if mode == "redact":
        sys.stdout.write(redact_text(sys.stdin.read(), index))
        return 0

    if mode == "hook-post":
        output = _hook_redact(sys.stdin.read(), index, "post")
        if output:
            sys.stdout.write(output)
        return 0

    output = _hook_redact(sys.stdin.read(), index, "failure")
    if output:
        sys.stdout.write(output)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except BrokenPipeError:
        sys.exit(0)
