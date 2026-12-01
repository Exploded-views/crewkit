# statusline-bridge

A Claude Code plugin with one command, `bin/statusline-bridge`, to use as the `statusLine` command.
Claude Code passes it a JSON object on stdin, and when it has them, a `rate_limits` object: the
`five_hour` and `seven_day` windows, each with `used_percentage` and `resets_at`. The bridge:

1. runs your existing statusline (`CREWKIT_STATUSLINE_CHAIN`, through `sh -c`, with the same stdin)
   and prints its output unchanged, byte for byte. Whatever that command exits with, the bridge exits 0.
2. appends one JSON line to a local event log whenever either window differs from this hand's last
   reading:

   ```json
   {"ts": "2026-11-04T10:00:00Z", "hand": "crewkit-b", "account": "acct-1",
    "five_hour": {"used_percentage": 12.5, "resets_at": 1793800000},
    "seven_day": {"used_percentage": 40, "resets_at": 1794200000}}
   ```

   A window that is missing or not a number is `null`; with neither window there is no line. The
   line holds nothing else from the input: no paths, session ids, model or cost.

It only reads and writes local files. It never opens a network connection and never edits any
settings. A failure to write the log is silent, so the statusline never breaks.

## Environment

| Variable | Meaning | Default |
|---|---|---|
| `CREWKIT_STATUSLINE_CHAIN` | your current statusline command, kept showing | none (nothing is printed) |
| `CREWKIT_HAND_ID` | this hand's name in the log | `unknown` |
| `CREWKIT_ACCOUNT` | the account label in the log | `unknown` |
| `CREWKIT_STATE_DIR` | the state directory | `~/.local/state/crewkit` |
| `CREWKIT_STATUSLINE_LOG` | the event log | `<state dir>/rate-limits.jsonl` |
| `CREWKIT_STATUSLINE_CHAIN_TIMEOUT` | seconds the chained command may take before it is stopped (zero, negative or not a number: the default) | `10` |
| `CREWKIT_STATUSLINE_NOW` | the timestamp to write, for tests only; anything in the environment can set it, so a tracker should not treat `ts` as proof | the UTC clock |

Names are limited to letters, digits, `.`, `_` and `-` (anything else becomes `_`). A log directory
the bridge makes is private (0700), one that is already there keeps its mode (point the log at its own
directory, not at `$HOME`); the log and the last-reading files are 0600, and the log is never written
through a symbolic link. The log is not rotated or capped: it grows by one line per change of a
reading, so rotate or truncate it from outside when it matters. The last
reading per hand is kept in `statusline-bridge-last/` beside the log.

## Install (by hand: the bridge does not edit your settings)

```bash
claude plugin install statusline-bridge@crewkit
```

Installing the plugin adds nothing at run time: Claude Code runs a `statusLine` command only when your
settings name one. Run `--print-install` from the script you want to keep (a clone of this repository,
for a path that does not change with the plugin's version):

```bash
plugins/statusline-bridge/bin/statusline-bridge --print-install
```

It prints the `statusLine` entry with the bridge's own path. Add it to your Claude
Code `settings.json`, and put your current statusline command in `CREWKIT_STATUSLINE_CHAIN` (the
`env` object of the same file works).

## Needs

`python3` (standard library only) and `sh`.
