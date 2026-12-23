# crew-checkin

A Claude Code plugin with one hook script, run on `PostToolUse` and on `Stop`: it reminds a crew
session when its hourly check-in to its lead is due, and stamps its heartbeat when a turn ends.
It runs after every tool call, so a session busy in a long turn (a test suite, a mutation run)
still sees the reminder; a session cron fires only when the session is idle, and dies with it.

## What it does

- A session joins the crew on its first send that the bus accepted (the result says
  `"outcome": "created"`, or `"superseded"` for a new rev): a call of an MCP send tool named in
  `checkin.send_tools` (by default `yo-human-bus`'s), or a Bash call of
  `yo-human send --hosted`, whose stdout is the bus's one line of JSON. Sessions that never send
  on the bus are never reminded and leave no state.
- An accepted send whose body starts with `checkin.prefix` (default `checkin:`) is a check-in. A
  refused send is not, and neither is any other tool's output with the same words (an `echo`, a
  file that quotes one).
- After any tool call, when the last check-in (or, with none yet, the joining) is
  `checkin.minutes` old (default 55) or more, the hook adds a one-line reminder to the session's
  context, at most once per 5 minutes. The reminder waits only for a horizon the session set
  (a `next_by` or idle, below). It never blocks a call: every path exits 0.
- The hook also runs on `Stop` (a turn ended). For a session that has joined, it stamps a
  heartbeat: `last_turn` is now, and `next_by` is the time the session set for itself in its last
  check-in while that is still ahead, else now plus `checkin.minutes`. It prints nothing and never
  touches the network; the bus heartbeat is the check-in send the session already makes.
- A check-in body may name its own next due time, `next_by=2026-12-11T02:00Z` (ISO 8601, UTC,
  minutes, the form shown; in the future and at most 24 hours ahead, else ignored), for example
  `checkin: running the full suite, next_by=2026-12-11T02:00Z`. A body holding `idle` as a word
  (`checkin: idle, nothing to do`) sets `next_by` to now plus `checkin.idle_minutes` (default 240),
  so an idle session is not chased hourly. `crewkit wake` reads these stamps: a session past its
  `next_by` in an idle pane is typed a one-line `checkin due:` prompt, and an alert follows if it
  stays quiet (see [the bus waker](../../docs/crewkit.md#the-bus-waker)). A working pane past its
  `next_by` is not prompted, but the alert after the gap still fires (its text says the session
  was not woken).

## State

One file per Claude session id under `${XDG_STATE_HOME:-~/.local/state}/crewkit/checkin/`
(directory and files private to you), holding times: when the session joined, its last
check-in, its last reminder, and (once there is a heartbeat, or a check-in set a `next_by`) its
last turn and its `next_by`. An older stamp holds the first three; it is still read, and written
with five fields at the next heartbeat. No message text, writer name or token is written there or
put in the reminder: digits and spaces only. Writing a stamp removes stamp files untouched for 7
days.

## Settings

`checkin.minutes`, `checkin.idle_minutes`, `checkin.prefix`, `checkin.to` (the lead's name, for the reminder's text) and
`checkin.send_tools` (the MCP send tools' names), user-only: read only from `~/.claude/crewkit.md`. See [docs/settings.md](../../docs/settings.md#check-in).

## Needs

- `bash` (macOS's stock 3.2 is enough) and `jq`; without `jq` the hook does nothing.
- For `next_by`, a `jq` with `strptime` and `mktime` (jq 1.5 or later). Without them check-ins
  still stamp; only `next_by` and `idle` are lost.
- The bus's MCP server (its send tool named in `checkin.send_tools`), or the `yo-human` CLI.

## Install

Installing it is the owner's choice per host (hooks run on every tool call):

```bash
claude plugin install crew-checkin@crewkit
```
