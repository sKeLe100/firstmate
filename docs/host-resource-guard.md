# Host resource guard

`bin/fm-host-resource-guard.py` is the pre-launch resource check for worker launches, PC02 test offloads, and no-mistakes validation starts.
It runs as the `check` command for callers and as a Claude `PreToolUse` Bash hook; the script header owns the exact verdict line, exit codes, and hook matching.

## Rules

- PC02 personal use must read `off` before any PC02 job or Qwen job is allowed; on or unreadable refuses.
- Qwen busy refuses another PC02 job while llama-swap has a running model and a live client exists.
- Validation refuses when the host's non-terminal runs reach its configured maximum.
- Worker lanes refuse when working or unknown-status worker panes reach `config/lane-capacity`; idle, done, parked, and blocked panes hold no lane.
- A fresh worker launch refuses when open worker panes on both machines reach `config/pane-ceiling` (default 14); idle and finished panes count, and a same-task `--relaunch` is exempt.
- PC01 heavy work refuses while the PC01 Plex server reports a transcode session.

Only the PC02 personal-use reading refuses when unreadable; any other unreadable source is reported `unknown` and never refuses.
The Plex token is read inside the process only and is never printed, logged, or placed in a URL.

## Configuration

The guard carries no machine home, token path, or private endpoint.
The guarded home comes from `FM_HOST_GUARD_HOME`, then `FM_HOME`, then `home` in an explicitly named config file.
There is no built-in home default: when no home is configured, `check` exits 2 naming the missing setting and the hook stands down without guessing a path.

Local settings are optional and live in `config/host-resource-guard` under the guarded home, or in the file named by `FM_HOST_GUARD_CONFIG`.
The file is `key=value` per line with blank lines and `#` comments; environment variables override its keys.

| key | environment override | meaning |
| --- | --- | --- |
| `home` | `FM_HOST_GUARD_HOME`, then `FM_HOME` | guarded home; `home` is read only when `FM_HOST_GUARD_CONFIG` names the file |
| `plex-token-file` | `FM_HOST_GUARD_PLEX_TOKEN_FILE` | Plex admin token file; unset is reported `unknown` |
| `llamaswap-url` | `FM_HOST_GUARD_LLAMASWAP` | llama-swap base URL; unset is reported `unknown` |
| `plex-url` | `FM_HOST_GUARD_PLEX` | Plex base URL; default `http://127.0.0.1:32400` |

An unset token file or llama-swap URL skips that source as `unknown` and never guesses a path or endpoint.
The guard also reads the home-local `config/validation-hosts`, `config/lane-capacity`, and `config/pane-ceiling` files. A validation host whose `nm_home` entry is absent is reported unknown and never guessed; the other files' absent or unreadable behavior is unchanged.

```text
# config/host-resource-guard (local, untracked, optional)
plex-token-file=<plex-admin-token-file>
llamaswap-url=<llama-swap-base-url>
plex-url=http://127.0.0.1:32400
```

```sh
export FM_HOST_GUARD_HOME=<firstmate-home>
export FM_HOST_GUARD_PLEX_TOKEN_FILE=<plex-admin-token-file>
export FM_HOST_GUARD_LLAMASWAP=<llama-swap-base-url>
```

## Tests

Run the offline suite with `tests/fm-host-resource-guard.test.sh` through `bin/fm-test-run.sh`, or directly with `python3 -I tests/fm-host-resource-guard.test.py`.
It starts local fixture servers to verify config reads and the no-config safe defaults without contacting live services.
