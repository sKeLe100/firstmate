# Secret-output guard

This document is the contract for the enforced secret-output guard.
`bin/fm-secret-guard.py` is the single scanner, `bin/fm-secret-guard-hook.sh` is the Claude hook transport, and `.opencode/plugins/fm-secret-guard.js` is the tracked OpenCode plugin.

## Scanner and local sources

The scanner redacts credential-shaped tokens and values from configured known secret sources.
It never prints a secret value: known values are compared by SHA-256 hash with a short in-memory prefix, and every replacement is the fixed marker `[REDACTED:secret]`.

Credential-shaped pattern matches cover API key headers, bearer tokens, `key=value` and quoted JSON assignments, command-line key flags, `hak_` and `sk-` prefixes, and long mixed-case base64url tokens next to credential keywords.
A value is credential-shaped only when it has a digit, mixed case, or base64 padding; plain lowercase words such as `disabled` after `authentication:` are left alone.
Ordinary worktree paths, `git log --grep token`, full commit SHAs, `cat .git/config`, and `$MAX_TOKENS` are not refused or redacted.

Local, gitignored configuration supplies known secret paths; there is no auto-discovery of credential stores:

- `config/secret-guard-sources` lists one file or directory path per line, with `#` comments ignored.
- The file resolves from `FM_CONFIG_OVERRIDE`, then `FM_HOME/config`, then the config directory beside the script's repository root.
- A directory source walks its regular files and skips files named `config` or `known_hosts`, files ending in `.pub`, README files, and the `.git` and `__pycache__` directories.
- A file source may hold a single value, one value per line, or `NAME=value` / `"key": "value"` entries.
- The operator provisions the file, and `bin/fm-config-inherit-lib.sh` includes `secret-guard-sources` so secondmate homes inherit it.

## Enforcement points

| Harness | Command-line refusal | Tool-output redaction | Limits |
| --- | --- | --- | --- |
| Claude Code primary and spawned Claude workers | PreToolUse `Bash` hook runs `fm-secret-guard-hook.sh pre` and denies with exit 2 when the command line contains a known secret value or a credential-shaped token. | PostToolUse `.*` runs `fm-secret-guard-hook.sh post` and PostToolUseFailure `.*` runs `fm-secret-guard-hook.sh failure`; both return `hookSpecificOutput.updatedToolOutput` with the tool response or error redacted. | The tool has already run when PostToolUse or PostToolUseFailure fires; the guard cannot undo executed commands, written files, or sent requests. Honoring of the redacted output field (`updatedToolOutput`) by Claude is unproven. |
| OpenCode primary and workers | `tool.execute.before` on `bash` or `shell` runs `check-command` and throws on deny; OpenCode 2 uses `ctx.tool.hook("execute.before")`. | `tool.execute.after` recursively redacts the returned output object; OpenCode 2 uses `ctx.tool.hook("execute.after")` and redacts both completed results and error values. | The tool has already run. Honoring of the redacted output object by OpenCode is unproven. |
| Other harnesses | Not wired by this change. | Not wired by this change. | A harness with no output hook is covered only by command-line refusal when wired; this change adds no other harness registrations. |

The hook transport fails open on a missing `jq`, `python3`, scanner, or malformed payload so a broken transport never wedges a session.
Neither the scanner nor the hook prints the command line or tool output when refusing or redacting.

## Worker and primary wiring

- The tracked `.claude/settings.json` registers the PreToolUse, PostToolUse, and PostToolUseFailure hooks for a Claude session in a firstmate checkout.
- `bin/fm-spawn.sh` writes the three hook entries into a spawned Claude worker's `.claude/settings.local.json` unless the worktree already carries the tracked hook entries, so spawned Claude workers in any project repository get the guard.
- The tracked `.opencode/plugins/fm-secret-guard.js` loads in every firstmate checkout.
- `bin/fm-spawn.sh` writes `.opencode/plugins/fm-worker-secret-guard.js` into every OpenCode worker worktree that does not already carry the tracked plugin; that wrapper imports the tracked implementation and points it at the firstmate scanner. OpenCode workers in firstmate worktrees carry the tracked plugin directly, and OpenCode workers in project worktrees get the generated wrapper.
- `bin/fm-control-lib.sh` and `bin/fm-teardown.sh` retire the generated worker plugin with the other per-task wiring files.
- Arbitrary clones outside a firstmate spawn do not receive the generated worker plugin.

## Validation

`tests/fm-secret-guard.test.sh` plants obviously fake secrets in temporary files and proves command refusal, output redaction, the PostToolUseFailure hook, the OpenCode plugin hooks, spawned worker wiring, config inheritance, and the allowed cases without any fake value appearing in test output.
No real secret value appears in this repository, its tests, or its PR text.
