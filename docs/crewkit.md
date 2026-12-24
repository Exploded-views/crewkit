# crewkit

crewkit is a front door for crews that span machines: one command on your own machine that sets
up, checks and talks to the other nodes, built on herdr for the sessions and agents on each one.
A verb that changes anything is a dry run until you pass `--yes`.

Run `crewkit --version` to see the version. A verb is `crewkit <verb>`, or `crewkit registry
<verb>`, `crewkit node <verb>`, `crewkit holder <verb>`, `crewkit owner <verb>` and `crewkit net
<verb>` for the six groups. The command needs bash 4.4 or newer (on macOS: `brew install bash`).
`./install.sh --only cli` links it into `~/.local/bin`, after checking that the first bash on
`PATH` is 4.4 or newer.

## Verbs

- `crewkit init`: (added by a later change)
- `crewkit join`: (added by a later change)
- `crewkit status [NODE] [--json]`: one row per node, from the registry and each node's own report ([see below](#status)).
- `crewkit open`: (added by a later change)
- `crewkit ask`: (added by a later change)
- `crewkit doctor`: check this node's install, one line per check (`ok`, `warn` or `FAIL`); exit 1 if any check is a FAIL. Reads only, changes nothing. The checks and their order are listed at the top of `libexec/crewkit-doctor`. The `bitc-record` check hashes `~/.local/bin/bitc`, without running it, and FAILs when it no longer matches the sha256 `install.sh` recorded (`tools/heavy_lock.py` refuses a bitc hold then), or the record is missing or malformed; it warns when there is no bitc there. A `pin-` FAIL names `./install.sh --only <tool>`, which refuses to go back to an older version unless `--allow-downgrade` is given. The `session-dupes` check FAILs, naming both, when two live sessions on the host share an identity: two live herdr agents with one name or one `lead` or `bridge` role, one bus session or claude session id on two `wake.map` lines, or (Linux) two claude processes running one `--resume` id; it warns when herdr is absent or unreadable (the other views still run), and on macOS, which has no process view.
- `crewkit outbox add ID --owner yes|no "ONE LINE"`: record an item in this node's outbox and send the holder a pointer to it (see below).
- `crewkit owner send --notify-entry ENTRY [--rule R --level L [--note W]]`: push one owner-notify item through `yo-human notify` and print one line for mc-notify ([see below](#owner-send)).
- `crewkit holder tokens NODE --base-url URL`: on the hub, make the node's write-only ntfy user and token (see below).
- `crewkit holder run`: the registry holder image's entrypoint: it checks the secrets, starts tailscaled and ntfy, clones the sync repo, then pulls every node's report on a poll and one node's report when a pointer for it arrives ([holder.md](holder.md)).
- `crewkit tokens [--hours N] [--json]`: print the tokens this host's sessions used in the last N hours (default 1), from their transcripts: input, cache write and output, with cache reads apart, one count per API message. Counts only, never message text. Which folder and which sessions count are the user-only `tokens.*` keys ([settings.md](settings.md#token-counts)). `--json` prints `crewkit.tokens/v1` ([json.md](json.md)). Exit 0, 1 the counter failed, 64 usage, 78 a bad setting, no transcripts folder or no python3. A transcript file last written before the window is not read for counts, so a copy that keeps old file times is missed.
- `crewkit registry move`: (added by a later change)
- `crewkit node report [--session S]`: print this node's read-only report as one JSON line (version, platform, boot start, push gate, bridge status, agents with role and access, other sessions). It is the forced ssh command the hub runs on a node; it takes nothing from the caller and writes nothing. Exit 0 reported, 1 herdr failed or no scratch directory, 64 usage, 65 node state invalid, 78 not a crewkit node (see [exit-codes.md](exit-codes.md)).
- `crewkit node join`: (added by a later change)
- `crewkit node drill`: (added by a later change)
- `crewkit node authorize`: (added by a later change)
- `crewkit node take-registry`: (added by a later change)
- `crewkit net policy --model FILE`: print the tailnet coordinator's policy JSON from a net model. Pure generation: nothing is installed, joined or written ([net.md](net.md)). Exit 0, 1 jq failed, 64 usage (FILE neither absolute nor `~/`), 65 the model is refused.
- `crewkit net client --model FILE --node NAME`: print a node's client text (a user unit and ssh blocks for the lead) from a net model. Pure generation: nothing is installed, joined or written ([net.md](net.md)). Exit 0, 1 jq failed, 64 usage (FILE neither absolute nor `~/`), 65 the model is refused or has no node NAME, 78 HOME is not a plain path.
- `crewkit net join --mode userspace|system|container --node NAME --model FILE (--key-file FILE | --key-env NAME) [--dry-run]`: put one node on the tailnet with a key the owner minted; it mints none ([net.md](net.md)). Exit 0 joined, 64 usage, 65 the model or the key is invalid or `--mode` is not the model's, 78 a setting or the preflight refuses, 1 `tailscale up` or the check after it failed.
- `crewkit node stack render [--pins FILE] [--template FILE] | check [--pins FILE]`: the container stack a node runs, as files only: `render` prints the compose template with the two pinned images, `check` prints one line on the pins file; nothing runs docker or tailscale, and nothing is written ([net.md](net.md)). Exit 0 done (`check`: ok or warn), 1 the template could not be read or the output not written, 64 usage, 65 bad data, 78 an image is UNPINNED (`render`).
- `crewkit node up [--pins FILE] [--template FILE] [--dry-run]`: start the node stack with docker compose, as project `crewkit-node`; it joins nothing to the tailnet and reads no key ([net.md](net.md)). Exit 0 done, 1 docker compose failed (or the rendered template could not be written), 64 usage, 65 bad data, 78 an image is UNPINNED or docker compose is not available.
- `crewkit node down [--purge] [--dry-run]`: stop and remove the node stack's containers and network; the named volumes are kept unless `--purge` is given ([net.md](net.md)). Exit 0 done, 1 docker compose failed, 64 usage, 78 docker compose is not available.
- `crewkit sockwrite`: internal, run by the bus listener as `python3 -I libexec/crewkit-sockwrite`: write one user message, read from stdin, to a Claude session's messaging socket and print one JSON result line, never a refusal's text. Exit 0 the result is `ok`, else 1.
- `crewkit watchline repo|log|check`: [the content-free watcher](#the-content-free-watcher)
- `crewkit crewline check LINE | append NAME LINE | switch NAME [--offset N --at UTC] [--yes] | scan NAME [--from OFFSET] | share [NAME...] [--record]`: judge crew outbox lines against the strict envelope rule, append one line (refused once an outbox is switched to strict and the line is not; it prints `appended NAME ID`, where ID is the line's `<id>@<rev>` as written, or `-` when the first token is not one), record the switch, list each line as `strict`, `tolerated` or `malformed`, and count the daily strict share (`share --record` is meant to run once a day, from a schedule). It prints offsets, keys, counts and fixed words, never line text. The outboxes are `crewline.outboxes` ([settings.md](settings.md#crewline)). Exit 0, 1 a state file cannot be written or is damaged, or a state file or directory cannot be read, 64 usage, 65 a bad line, name, offset or file (a line that is not strict, or an outbox that now points at another file than its switch record or its share cursor, or an outbox that cannot be read), 75 the crewline lock is held, 78 a bad setting (a duplicate name or path too).
- `crewkit wake run [--once] | check`: [the bus waker](#the-bus-waker): follow the crew bus for this host's mapped sessions and prompt their herdr panes on news (sender, id and kind only). Exit 0, 1 herdr failed (`check`), 64 usage, 75 another waker runs, 78 a bad map, env file or setting, or the bus refused the token.
- `crewkit bus listen start --session-id ID | mode`: the per-claude-process delivery agent of the socket-first bus wake (Linux only; off unless `wake.listen` is `on`). `start` is the SessionStart hook's call: it finds the claude process among its ancestors and forks one detached listener for it (or, when one runs, only records the new session id). `mode` is the call of a hook that carries `permission_mode`: it records the mode. The listener has no bus access: it writes the one notice the waker drops in its spool to its claude process's own messaging socket and answers with a receipt. Both always exit 0, so a hook never fails; 64 usage.
- `crewkit staterow check LINE | check --file PATH | waits PATH [--record]`: check one crew state row (`<key> <owner> <eta> <status> next=<text>`) against the ETA-slot rules and print `ok` or `refused <key>: <why> (<rule>)`; check every row of a state file (`checked N rows, M refused`, first row of a key only); or print the rows that have waited on the owner longer than `staterow.wait_hours` as one `owner-waits: N older than Hh: <key> <days>d, ...` line (`--record` first rewrites the first-seen stamps in `<state_dir>/staterow/first-seen.tsv`). `check --file` also prints `refused file: no final newline (final-newline)` first when the file does not end in a newline, and `refused line-N: two row ids on one line, K1 and K2 (glued-row)` for a line holding a second row id `<scope>:<item>@<rev>` followed by an owner token, before that line's own answer and even for a repeated key; M counts every refused line. The path is never printed, so the newline line names no file. A second id found with no space before it carries the tail of the word before it. Known limit: an id anywhere after the key (in the title or the next text) followed by two more words reads as a glue. It prints a key only when it is a safe token (else `-`), never other row text, and never runs a row. The owner's name and the limit are the user-only `staterow.*` keys ([settings.md](settings.md#staterow)). PATH must be absolute (64 otherwise, before anything is read; the path is never printed). `waits --record` takes no lock: the last writer wins, so run it from one schedule. Exit 0, 1 the first-seen file cannot be written or its path is not a regular file, 64 usage, 65 a refused row or a state file that cannot be read (a NUL byte in it counts), 78 a bad or missing setting.
- `crewkit hands check | start NAME MODEL WORKTREE [--yes]`: check that every running agent process under `hands.root` has its restrictions, or start one that does ([see below](#hands)).
- `crewkit fileroute add --sha SHA --item ITEM --session NAME --relay RELAY --words-file FILE | run SCRIPT [ARGS] | list`: a single-use approval record for owner-approved scripts ([see below](#fileroute)). Exit 0, 1 the record directory or a temporary copy cannot be made, 64 usage, 65 a refusal, 75 the lock is held, 78 a bad setting; `run` passes the script's own exit code through.

## The bus waker

A bus message to an idle Claude session sits there until something wakes it: a session runs
no hooks while it is idle, and the bus itself never wakes a session (yo-human's design). `crewkit
wake run` is that something, one per herdr server, run as that server's user (a systemd user unit
on Linux with linger on, a launchd agent on macOS). For each session in the map it loops on
`yo-human inbox --hosted --as <session> --since <cursor> --wait 25`, and on news types one line
into the session's pane:

```text
bus: 2 new (<writer> #<id> <kind>, <writer> #<id>@<rev> <kind>), read your inbox
```

- **Only what the bus can vouch for.** The line carries the writer, the id (a short kind's `re`)
  and the kind, each checked against the bus's grammar (an id is `<prefix>-<n>`, optionally
  `@<rev>`; a kind is one of the bus's nine), anything else printed as `?`, and at most five of
  them. Never a body or a detail: those are free text from other sessions, read by the
  woken session as data, from the bus.
- **Only its own panes.** herdr is called with its own server only, never `--machine`,
  `--remote` or ssh. A waker never types into another host's or another user's panes.
- **Found by session id.** A map line names the bus session, the Claude session id herdr reports
  (`agent_session`, which herdr's Claude integration fills at session start and herdr resume keeps
  across restarts and reboots), and optionally a herdr agent name, the fallback: herdr clears a
  name when its agent exits. Install the integration (`herdr integration install claude`); a
  session started before it was installed has no id until it restarts, resumes or compacts. The
  name fallback matches Claude agents only.
  `crewkit wake check` prints the pane each session resolves to now, or why none, and fails
  loudly: 78 on what `run` would refuse (the env file, `wake.yo_human`), 1 when a mapped session
  has no live agent or its line is **stale** (the session's herdr name now runs another Claude
  session id; so give a map line both the session id and the herdr name, or a stale id can't be
  told apart from an agent that is simply gone). A fresh start, unlike a resume, gives a session a new id, so after one: read the
  new id from `herdr agent list` (the agent's `agent_session`), put it in the map line, and run
  `check` again. (A `/clear` in the same pane is followed by itself, with no map edit.)
- **Coalesced and rate-limited.** Every kind wakes. News is held 10 seconds after the first
  message, so a burst is one prompt, and a session is prompted at most once a minute. Claude Code
  queues typed input, so a session mid-turn reads it at its next turn.
- **Never into a dialog.** A pane herdr reports `blocked` (a permission or question dialog) is not
  prompted, and herdr's own `agent_blocked` refusal is handled the same way: the news is kept and
  retried.
- **Resumed only after a restore, as a fallback.** After a reboot or a herdr server restart,
  herdr restores its panes with the same pane ids in new terminals, and by default resumes the
  agents it detected there itself (`[session] resume_agents_on_restore`, see herdr's fork docs).
  The waker is the fallback for when it doesn't. On every pass it records where each session
  lives: its pane, that pane's terminal, the pane's directory and its Claude session id. When a
  session mapped with an id has no live agent, and its recorded pane is now a **new terminal**
  (restored) running a shell in the same directory, seen so on two passes at least 30 seconds
  apart (time for herdr's own resume), the waker resumes it there with `herdr agent start <name>
  --kind claude --pane <pane> -- --resume <id>` (the map's herdr name, else the bus session name).
- **Never typed twice into one shell.** A Claude that exits in its own terminal was stopped
  there: it is marked stopped and never resumed until it is seen live again. A resume attempt
  that may have typed anything (one stopped at the trust dialog, or a `claude --resume` that
  exited at once) takes that terminal as the session's own, so it is never typed again into a
  shell a person may now be using. A restored shell where a program runs (herdr's
  `agent_pane_busy`) is in use: the restore is used up, logged as needing a human. Only a refusal
  that says nothing about the pane (`agent_name_taken`, `access_bridge_input_mode` and herdr's
  other refusals before typing) is tried again, every 10 minutes, for an hour after the restore
  at most; then the restore is used up and the log says it needs a human. It never opens a pane, and never
  starts anything in a pane another agent holds.
  herdr types the command after whatever is on the pane's input line, so turn resuming off where
  someone types into restored panes in their first minute. A session quit in the last seconds
  before a restart, before the waker saw it gone, is resumed.
- **Following `/clear`.** A new session id in the session's own pane is adopted, unless another
  mapped session holds it; editing the map's id wins again. `wake.resume: off` turns resuming off.
- **A missing pane** is logged `undelivered` on every attempt; after `wake.missing_minutes` one
  alert goes to `wake.alert_to` on the bus (when the alert settings are set).
- **A pane held by a dialog** (a permission or trust prompt) is never typed into, and is looked
  at on every pass, news or not. Once it has been blocked for `wake.blocked_minutes` (15), an
  alert goes to `wake.alert_to`, again at most hourly while it lasts; never the dialog's text.
  Point `wake.alert_to` at mission control, which can clear a routine dialog over herdr.
- **Socket first (`wake.listen: on`, Linux only).** A session whose Claude process has a listener
  (`crewkit bus listen`, started by the SessionStart hook once the crew-wake plugin carries the hook;
  no plugin ships it yet) is woken through that process's own
  messaging socket, and typed into only as the fallback. The waker stays the only bus reader and the
  only decider: it offers a due batch of news to the listener as one request file in the
  listener's spool (named by the offer id; the text is the notice and nothing else, never a bus
  body) and the listener answers with a receipt. A listener qualifies for a row when its session id
  is the row's, its own and its Claude's pid and start time are alive, its contract is `ok` and its
  Claude version is in `wake.listen_versions` (the newest Claude process wins). The listener
  registers `held-setting`, and so never qualifies, when its Claude was started with a bypass flag
  or any settings file (the user file, `${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json`; the
  project and project-local files; the managed file) sets `permissions.defaultMode` to
  `bypassPermissions` or a `crossSessionInbound` other than unset, `null` or `accept` (`false`
  included), or when `CLAUDE_CONFIG_DIR` is a relative path (Claude resolves it from its own
  directory, so the listener can't read the same file); it reads them once, at start. The offer is made
  only when the pane is `idle` or `done`; a `working` pane, no herdr status, no listener, or a batch
  already refused or lost is typed, exactly as before. State is a list of batches per session
  (`pending`, `offered`, `taken`, `delivered`; new news always opens a new batch, and while one
  announcement is open nothing else is offered or typed for that session). The receipt decides an
  offer: `ok` is delivered, anything else is typed on that pass. At the 15 second deadline the
  waker moves an untaken request into `spool/late/` and types, or sees the listener has it
  (15 seconds more, then typed), or finds its receipt, or finds nothing and types. A receipt means
  "written", not "taken up": a delivered batch is done once the pane is seen `working` (or herdr's
  `state_change_seq` moved forward by 2 or more, or its `completion_seq` counted a finished turn);
  if the pane turns `blocked` first, or `GAP` seconds pass with none of that, it is typed once more
  (one allowed double announcement per batch). While a batch is open the worker samples the pane
  about once a second and reads the inbox with `--wait 0` at most once per 25 seconds of real time.
  The waker removes listener homes whose Claude process is gone once a day. With `wake.listen`
  off nothing here runs.
- **A stalled session.** The [crew-checkin](../plugins/crew-checkin/README.md) hook keeps a
  stamp per Claude session id (times only) with its last turn and its `next_by`, the time its
  check-in is next due; the waker reads it from this host only, from `wake.checkin_dir` (default
  `${XDG_STATE_HOME:-~/.local/state}/crewkit/checkin`). A mapped session past its `next_by` (with
  none: its last check-in plus `checkin.minutes`) whose pane is idle or done is typed one line,
  `checkin due: next_by <time> passed, post your check-in`, once per stall; never bus text. If it
  is still overdue `wake.stall_gap_minutes` (60) later with no newer turn or check-in, one alert
  goes to `wake.alert_to` (`<session> missed its check-in (next_by <time>), woken once at <time>,
  still quiet`), then at most hourly while it lasts. A working pane is not prompted (it is long,
  not stalled), but the alert after the gap still fires, counted from when it was first seen
  overdue, with the text `<session> missed its check-in (next_by <time>), overdue since <time>
  while <status>, not woken` (`<status>` is the pane status the waker saw: `working`, `unknown`,
  and so on; the other text above is for a session that was prompted): a long job past its own due time is worth a look. News typed into the
  pane counts as the nudge: no `checkin due:` line follows within a minute of it, and news waits a
  minute after one. An offered or open socket announcement counts as the nudge too: no `checkin due:`
  line is typed while one is open; if one held the line back until the alert is due, the alert reads
  `<session> missed its check-in (next_by <time>), overdue since <time> while <status>, a news
  notice was open, no check-in line typed`. A blocked pane is never prompted; the blocked-pane alert covers it. After
  `/clear` the new session has no stamp until it sends, so stall watching pauses until then. A session with no
  stamp is not a crew session yet and is left alone; `wake check` notes "no check-in stamp" for it
  (information, not a failure) and shows the stamp's `next_by` for the others.
- **Its own cursor.** The waker keeps a cursor per session under `<state_dir>/wake/`, apart from
  the session's own ack, written after every step, so a restart loses nothing. Its first read
  starts from the session's own cursor, so anything the session hasn't acked wakes it once. A step
  whose state can't be written stops before typing anything, is logged, and is retried. A bus
  answering below the cursor (a restarted bus) is logged; the cursor never moves back.
- **One per host.** `flock` on `<state_dir>/wake/run.lock`, which the kernel releases even after a
  crash or a power cut. `flock` is needed everywhere (macOS: `brew install flock`): without it the
  waker exits 78 naming it. A second waker exits 75. Only the main waker holds the lock's
  descriptor: not its workers, yo-human or herdr.
- **Stopping.** Each worker runs in its own process group; TERM, INT or HUP (or one worker's exit
  78) stops every group, so nothing in flight (a `yo-human --wait`, a herdr call) prompts or
  starts after. A main waker killed outright (SIGKILL) can't do that, so each worker checks at the
  top of its loop, and again after each inbox wait, that the waker is still its parent, and exits
  if not: an orphan makes no herdr call after its inbox wait ends, and is gone by its next loop.
  A `ps` that fails says nothing either way, so the worker carries on.
- **The token** is the crew's bus token, in a mode-600 env file (`wake.env`) that only the
  waker reads; yo-human gets it through its environment, never its argv (or any wrapper's).

### Installing it as a service

Templates for both service managers are in `templates/wake/`; fill their `@...@` values and
install them as the herdr server's user. Write `wake.env` (mode 600) and `wake.map` first, and run
`crewkit wake check` until it passes: the service gives no other sign of a config error.

- **Linux (systemd).** `templates/wake/crewkit-wake.service`: `@CREWKIT@` is `bin/crewkit` of a
  checkout at a landed commit, `@PATH@` holds yo-human, herdr, jq and flock. Copy it to
  `~/.config/systemd/user/crewkit-wake.service`, turn linger on (`loginctl enable-linger`), and
  `systemctl --user enable --now crewkit-wake`. A config error (exit 78) stops it rather than
  looping (`RestartPreventExitStatus=78`). Logs: `journalctl --user -u crewkit-wake`. Stop:
  `systemctl --user disable --now crewkit-wake`.
- **macOS (launchd).** `templates/wake/com.crewkit.wake.plist`: `@BASH@` is a bash 4.4 or newer
  (macOS ships 3.2, and `bin/crewkit` refuses it with 78; Homebrew's is
  `/opt/homebrew/bin/bash`), `@CREWKIT@` as above, `@PATH@` with that bash's directory first and `flock` on it (`brew install flock`),
  `@HOME@` the user's home, `@LOG@` a log file such as `~/Library/Logs/crewkit-wake.log` written
  out in full. Copy it to `~/Library/LaunchAgents/com.crewkit.wake.plist` and `launchctl bootstrap
  gui/$(id -u) ~/Library/LaunchAgents/com.crewkit.wake.plist`. launchd can't skip a restart on
  exit 78, so `ThrottleInterval` keeps a config error to one retry every 5 minutes. Check:
  `launchctl print gui/$(id -u)/com.crewkit.wake`. Stop: `launchctl bootout
  gui/$(id -u)/com.crewkit.wake`.

Neither template holds the bus token or URL: they stay in `wake.env`.

Settings: [settings.md](settings.md#wake).

## Status

```console
crewkit status            # a table: one row per registry node, then the bridge-only rows
crewkit status NODE       # the same for one node
crewkit status --json     # one crewkit.status/v1 document (docs/json.md)
```

On the registry holder (the machine whose node state names the registry's holder, with the nodes'
report keys under `<state_dir>/registry/keys/`) it takes the `status` lock, pulls the registry,
pulls every node's report at once (the holder's own node by `crewkit node report`, the others by
their own report key over ssh), stores each report in the node's file, commits and pushes. On any
other machine it pulls the registry and shows the synced state, with the note `not the registry
holder (<name>); showing synced state`, and makes no ssh call for a report.

- **The table** has the columns `NODE ROLE STATE AGE HERDR AGENTS BRIDGE NOTES`. `STATE` is the
  node's registry state, `unreachable` when this run could not pull its report (the row then shows
  its last report, and `AGE` says how old that is), or `bridge-only`. `AGENTS` is
  `<n> (<working>w <blocked>b)`. `NOTES` holds only crewkit's own words (`push gate absent`,
  `pull timed out`, `report too large`) and the names of the node's other herdr sessions. The header
  line is `registry <id> · synced <age> ago`, or `... sync repo unreachable; last synced <age> ago`.
- **Bridge-only rows** are the `nodes.<name>.bridge` settings that have no `nodes.<name>.node_id`
  and are no registry node (a client's bridge, reached through crew-nodes). Each is probed with
  `pane-ask --status --node <name>`, which prints the bridge's status word and never reads the
  screen.
- **The OWNER block** is there only when `owner_api.url` is set. After the node rows, one header line,
  `OWNER  needs <n>  oldest <age>  stale: <sources or none>`, then one line per client,
  indented by two spaces, `<codename>  <n> open  <n|unknown> blocked`: counts only, never a title, a url or an id. `needs` is the sum
  of the clients' open counts, `oldest` the age of the oldest waiting item (`-` if none), and a client in
  `owner_api.walled` (the clients whose effective level for the token is counts) shows `unknown` blocked. It is read from the crewkit-app owner API (`GET /api/v1/meta`
  and `/api/v1/home`, the bearer token only, 5 s and 64 KiB at most, v1 bodies of the exact shape).
  A codename must be 1 to 32 of `a-z 0-9 . _ -` and a source name 1 to 64 of `a-z 0-9 . _ / -`, each starting
  with a letter or digit, so no server text can carry a terminal escape; a body with any other name is a failure.
  The reader is stopped after 12 s in all (a slow name lookup can outlast its own 5 s alarm).
  Any failure is the one line `OWNER  status unavailable` (`owner` is `{"reachable": false}` in `--json`):
  the node rows and the document are still printed, and the run exits 69.
- **A pull is bounded.** Each runs in a job of its own, at most 4 at a time. A job that is not done
  after 3 x `registry.report_timeout_seconds` (the setting is the ssh connect timeout, and this is
  the bound on the whole pull) is stopped, with everything it started (by exact PIDs, never by
  name), and a reply over 1 MiB is refused: the node is `unreachable`, never an error of the run.
- **Settings are checked once, before the first pull.** A wrong `state_dir`,
  `registry.report_timeout_seconds`, `registry.sync_min_seconds` or `lock_wait_seconds` is one line
  and exit 78, not one per node.
- **The registry.** A pull that fails, a push that fails and a commit that fails are noted and the
  exit stays 0: a failed push keeps the commit, and the next status pushes it. A change of a
  report's time alone is committed at most every `registry.sync_min_seconds`.
- **Exit codes** (docs/exit-codes.md): 0 whenever it printed; 64 for a bad argument or a NODE that
  is not here; 75 when the status lock is busy; 1 when jq fails; 78 for a wrong setting, or no registry and no `nodes.*` setting (with `--json`, no
  registry at all). With `--json` stdout is empty on every exit but 0.

### `status --json`

The document is `crewkit.status/v1` ([json.md](json.md)). What a node reports reaches it only through
the patterns of that schema: a name that does not fit becomes `unnamed`, a status that is not one
of herdr's becomes `unknown`, a version that does not fit becomes `null`, a label value that is not
a codename is left out. Every field the schema requires is filled, with these exceptions, which
are `null` because a later phase fills them (the schema holds them as `null` so `/v1` does not
change when they arrive):

- `quiet`, on every node: phase 2 (expected-silent nodes, `crewkit pause`).
- `spend`, on every node: phase 3 (the spend cap's `today_usd` and `cap_usd`).
- `since`, on every agent: phase 2 (it comes from herdr events).

Three more fields are present and empty because a report does not carry them yet: `limits` and
`outbox` are `[]`, and an agent's `kind` is `unknown`. `role` of a node is its registry role when it
is a codename, else `other`. `reach` is in a node's entry only on a machine whose user settings
say how to reach a node (any `nodes.<name>.host`, `.machine`, `.node_id` or `.bridge`); its
`herdr_machine` is `nodes.<name>.machine` when that is a codename and the node is not a client,
else `null`. It is never stored in the registry, a report or a spoke's output.

## The content-free watcher

A watcher is a reader-only agent (`role=watcher access=reader`) that reads sources strangers can
write to (issues, pull requests, comments, logs). It never passes on what it reads. It writes one
line per item, made of fixed fields, and the crew lead reads those lines, not the sources.

```console
crewkit watchline repo SOURCE N TYPE ASSOCIATION URL [--author LOGIN] [--text TEXT]
crewkit watchline log SERVICE HOST LEVEL COUNT WINDOW
crewkit watchline check OWNER/REPO...   # lines on stdin
```

- `repo` prints `repo <source>#<N> <type> <association> <url>`. SOURCE is the url's repository name,
  lower-cased with `.` and `_` as `-`, so it carries no words of the writer's choosing (a repository whose name starts with `.`, or
  whose label would start with `--`, cannot be reported). TYPE is `issue`, `pr`, `comment`,
  `discussion` or `release`; ASSOCIATION is one of GitHub's author associations; the URL must be
  `https://github.com/<owner>/<repo>/(issues|pull|discussions)/<N>` for the same N, with no query
  string or fragment.
- `log` prints `log <service> <host> <level> <count> <window> sig:<16 hex digits>`. The signature
  is a checksum, not a secret: the first 16 digits of the sha256 of the line before it, computed
  here and never given, so that equal events have equal signatures.
- `--text` adds a space and `text:'...'` (shell-quoted, one line of printable ASCII, at most 200 characters), and only with `--author LOGIN` when that login is in
  [`watch.trusted_authors`](settings.md#watcher); the line then carries `author:<login>`. The
  association (OWNER, MEMBER, COLLABORATOR or any other) never grants a text: it is the watcher's
  own claim, and a watcher that was talked into writing OWNER would carry a stranger's words
  through. For anyone else, and with no `--author`, it is refused; `check` drops a text line with no
  trusted author.
- A `log` line's service and host are lower-case names of at most 64 characters, taken from the
  host's own configuration; they are not compared with a list.
- Every field that is not a fixed value is exit 65, nothing is printed, and the value is never
  echoed. A wrong number of arguments is 64.
- `check` prints the lines on stdin that are exactly what `repo` or `log` would have printed (and that
  point into one of the `OWNER/REPO` repositories given, at least one: pass the repositories you
  watch; a stream of `log` lines alone needs one too, any repository will do) and counts the others on stderr (`dropped N`, never their text). It also decides again whether a
  `text:` is allowed, from this machine's own `watch.trusted_authors`. The crew lead runs it;
  the watcher's settings do not allow it. A `text:` is only the watcher's claim about who wrote it,
  so look the item up again before acting on it.

`templates/watcher/` holds the watcher's `CLAUDE.md` and its `settings.json`: read and fetch only,
every write tool denied (edit, `git`, `gh` writes, `curl`, `ssh`, `herdr`, push, merge, release,
deploy), and only `crewkit watchline repo` and `log` allowed. `tools/check-watcher-settings.py`
proves a watcher's settings allow no write.

## The signal path

An item that needs attention goes through two steps. `crewkit outbox add` appends it to the node's
outbox (`<state_dir>/outbox/<session>.log`) and posts a pointer, `<id> owner:<yes|no>` and
nothing else, to the node's own topic on the holder's ntfy. The holder follows every node's
topic, drops anything that is not exactly a pointer (and counts it), and pulls that node's report;
the item's text reaches the holder only through the report. If the post fails, or the node has no
`nodes.hub.pointer_url` and `nodes.hub.pointer_token` settings, nothing is lost: the holder's
10-minute poll finds the item.

`crewkit holder tokens NODE` runs on the hub. It makes the node's ntfy user, which may only write
to its topic `crewkit-<node_id>`, and prints the node's two settings lines for `crewkit join` to
write. Run it again to rotate the token. The listener is `ck_pointer_listen` in
`libexec/ck/pointer.sh`, for the holder's entrypoint to run.

## Owner send

`crewkit owner send` is the sender that MC's `mc-notify` runs (argv only, no shell, 20 seconds, exit
0 needed) to push one item to the owner. It delivers through `yo-human notify --json` and prints
the one stdout line `mc-notify` reads. It sends without `--yes`, and sets no timeout of its own.

```console
crewkit owner send --notify-entry ID@REV:NONCE --rule RULE --level LEVEL [--note NOTE]   # the Bark form
crewkit owner send --notify-entry ID@REV:NONCE                                            # the ntfy form
```

- **Forms.** The Bark form takes its four arguments in any order, each at most once. The ntfy form
  is the entry alone, and sends the id and nonce only, never a rule or a note; a `--rule`,
  `--level` or `--note` without the pair that makes the Bark form is exit 64.
- **Values** (anything else is exit 65, and nothing is called). `ENTRY` is `<ref>:<nonce>`, where
  `<ref>` is what `mc-notify`'s `check_ref` accepts, ported exactly from MC's `lib/crewpatterns.py`:
  `<id>@<rev>` with an id of `[a-z]{1,8}-[0-9]{1,6}`, `ruling-<8 digits>-<1 to 4 digits>` or
  `(ob|th)-<1 to 5 digits>` and a revision of 1 to 4 digits, or one of the synthetic ids, each
  ending `@1`: `digest-<stamp>`, `hub-blind-<name>-<stamp>`, `bark-fail-<stamp>`, `bridge-<stamp>`,
  `baseline-<stamp>`, `herdr-<stamp>`, `wall-<stamp>`, `bark-orphan-<stamp>` (a stamp is
  `20261103T1200Z`; `bark-fail` and `bark-orphan` also take seconds, `20261103T120059Z`; a name is
  `[a-z][a-z0-9-]{0,39}`). The nonce is 16 lowercase hex digits. `RULE` is lowercase letters and
  hyphens, 30 at most. `LEVEL` is `passive`, `active` or `time-sensitive`. `NOTE` is one line of 200
  characters at most, with no control character.
- **The call.** `yo-human notify --level <mapped> --title "<ref> <RULE>" --dedup-key
  "<ref with @ as ->-<nonce>" --json [--body "<NOTE>"]` (the ntfy form: `--title "<ref>"`, no body,
  no `--ask`). The Bark form adds `--ask "<owner_send.ask>"` before the body (default `Open <ref> on
  the board`), with no shell and no stdin. The dedup key holds the nonce, so yo-human never
  suppresses a deliberate re-raise, and `mc-notify`'s own cap stays the only throttle. The levels and
  the channels come from the [`owner_send.*` settings](settings.md#owner-send); the script names no
  level of its own.
- **The line.** Only the channel in `owner_send.channels.bark` (the ntfy form: `.ntfy`) is read;
  the journal and every other channel in the result are ignored. A duplicate ping is cheap and a
  silent miss is not, so every outcome splits into two buckets and the tool always prints a line
  and exits 0 once it has found yo-human.

**Delivered, not delivered, or refused before any send.** `mc-notify` may resend a `failed -`. It
never resends a `refused config`: that raises one blocked item for the owner, deduplicated per
config problem.

| yo-human exit | The read channel | stdout |
|---|---|---|
| 0 | `sent`, not `unconfirmed` | `sent -` (delivered) |
| 69 | `dead`, `failed`, `skipped`, any other status, or absent | `failed -` |
| 64 | any | `refused config`, and yo-human's error text on stderr |
| binary missing or not executable | n/a | `refused config`, and a stderr line naming `owner_send.yo_human` |

yo-human refuses 64 (usage) before any network call, and a missing binary is also before the
network. 69 is a provider that refused for good, or a channel that was never built.

**Exit 78 is its own case: the read channel decides, and the line carries a `config` tag.** yo-human
exits 78 when any channel of the level could not be built (a missing secret, for one), even if the
channel this tool reads did send. A blanket `refused config` there would invite a retry and a
duplicate page. So:

| yo-human exit | The read channel | stdout |
|---|---|---|
| 78 | `sent`, not `unconfirmed` | `sent - config` |
| 78 | anything else, absent, or output that doesn't parse | `unknown - config` |

The caller never resends a `- config` line: it raises one blocked item for the owner, deduplicated
per (host, level), and a later clean send clears it. The stderr line keeps yo-human's error text:
`error.what` (a refusal), else `errors[0].what` (a result with problems), else a plain string
`error`, cut to one line of 300 characters.

**Ambiguous** (a request may have left: `unknown -`, so `mc-notify` never resends):

| yo-human exit | The read channel | stdout |
|---|---|---|
| 0 | `sent` and `unconfirmed`, or any other status | `unknown -` |
| 0 | absent from the result, or JSON that doesn't parse | `unknown -` |
| 75 (queued; yo-human retries it itself) | any | `unknown -` |
| 69 | `sent` (it contradicts the code), or JSON that doesn't parse | `unknown -` |
| 70 or 74 | any | `unknown -` |
| 1 to 63, 65 to 68, 71 to 73, 76, 77, 79 and above | any | `unknown -` |
| killed by a signal (above 128) | n/a | `unknown -` |

The tool itself exits 70 with no line only for its own error before it calls yo-human (no `jq`). A
bad entry, rule, level or note is 65, a usage error is 64, and a bad `owner_send.*` setting is 78,
each with nothing on stdout. Every diagnostic is on stderr.

**Runtime.** `mc-notify` runs its senders with `PATH=/usr/bin:/bin`, no shell and no profile, so:

- `bark_send` and `ntfy_send` must each be one absolute path to a small wrapper that does
  `exec <absolute bash 4.4 or newer> <absolute path>/bin/crewkit owner send "$@"` (macOS's
  `/bin/bash` is 3.2 and `crewkit` refuses it);
- `owner_send.yo_human` must be an absolute path, because `yo-human` is not on that `PATH`;
- `jq` is a dependency (`/usr/bin/jq` ships with macOS 15 and later; on Linux, install it). Any jq
  from 1.6 on works: jq 1.6 answers an empty input with exit 0 and no output, and the tool treats
  that as output that doesn't parse, as later versions do.

## Fileroute

`crewkit fileroute` is a single-use approval record for scripts the owner approved. A script runs
through `fileroute run` only when a row of `<state_dir>/fileroute/record.jsonl` names its exact
bytes, has not been used, and names the session that asks. The directory is mode 700 and the file
600, whatever the umask.

- **A row** holds `sha256` (of the exact script bytes), `words` (the owner's words, verbatim),
  `item` (the item id), `at` (UTC), `session` (the one session allowed to run it), `relay` (who
  relayed the approval), `added_by` (the session that ran `add`: its own name, found the same way
  `run` finds it, never an option) and `used_at` (null until used).
- **`add --sha SHA --item ITEM --session NAME --relay RELAY --words-file FILE`** writes one row.
  It is refused, with nothing written, when the words are empty or do not name the item, the relay is
  not one that [`fileroute.relays`](settings.md#fileroute) lists (none by default, so with nothing set
  every `add` is refused), the sha is not 64 lowercase hex digits or is already recorded, or the
  session that runs the command is the session named by `--session` (the hand that was refused never
  records its own approval).
- **`run SCRIPT [ARGS...]`** (SCRIPT an absolute path) reads the script's bytes once, into a private
  copy under the lock, hashes that copy, and runs `bash COPY ARGS` only when a row has that sha, is
  unused and names this session. The row is marked used before the script starts, so a crash never
  leaves it usable twice, and the bytes checked are the bytes run. The script's exit code is passed
  through. Anything else is a refusal and nothing runs.
- **`list`** prints one line per row: sha prefix, item, session, at, used. It never prints the words.
- **Exit codes.** 0 ok, 1 the record directory or a temporary copy cannot be made, 64 usage (a
  missing or unknown argument, a SCRIPT that is not absolute), 65 a refusal (one stderr line starting
  `crewkit: fileroute:`; a record that cannot be read or written is one), 75 the lock is held, 78 a
  bad setting (a `fileroute.relays` entry that is not a plain session name). See [exit-codes.md](exit-codes.md#fileroute).
- **Which session is running.** herdr's agent name for the pane in `HERDR_PANE_ID`, looked up in
  the herdr session `HERDR_SESSION` names (herdr sets it in a named session; pane ids are numbered
  per session), else in the default session. There is no fallback of any kind: no host name, no
  user name, no name taken from a row, and no default session when `HERDR_SESSION` is set. The tool
  refuses (65) when `HERDR_PANE_ID` is unset or empty, when `HERDR_SESSION` is set but empty, not a
  plain session name or not a session herdr has, when herdr does not list that pane, and when the
  pane has no name.
- **The limit.** It catches mistakes, not a hostile session.

## Hands

A hand is a session started with restrictions in its launch flags and environment variables. A
restore can bring it back as a bare resume with none of them. `crewkit hands check` reads each
running process, never a record of how it was started:

```text
---
hands.root: ~/work/trees
hands.flag.strict-mcp-config:
hands.env.GH_CONFIG_DIR: /home/<user>/.local/state/<crew>/no-gh
hands.empty_dirs: /home/<user>/.local/state/<crew>/no-gh
hands.workspace: <workspace-id>
---
```

- For each process of `hands.process_names` whose working folder is under `hands.root`, it prints
  `ok` or `FAIL` with the flag and variable names that are missing, different or forbidden. No
  value is ever printed.
- No such process is a pass. A process that is found but cannot be read is a failure. That
  includes an agent process of another user, wherever it works, since its folder cannot be read.
  The line then says so: `FAIL: pid N: another user's agent (user NAME), cannot read its working
  folder` (or `arguments`, `variables`). NAME is the account name, or `uid N` when there is none.
  There is no setting to skip a user.
- `CK_HANDS_PROC_ROOT` is for tests only: it points the check at a fake process tree instead of
  `/proc`. It can only make the check fail: while it is set, a check that would pass prints
  `FAIL: the proc root is overridden (a test setting)` and exits 1, and `start` refuses. A value
  that is not an absolute path is a config error (78). Nothing in normal use sets it.
- Exit 0 pass, 1 fail, 78 a bad setting or not Linux. Only Linux is supported: it reads `/proc`,
  and elsewhere it fails and checks nothing.

`crewkit hands start NAME MODEL WORKTREE --yes` refuses while the check fails, opens a herdr tab in
`WORKTREE` with the variables, starts the agent with the flags, waits for the new process and
checks again. Without `--yes` it prints the names it would apply and starts nothing. When the new
hand fails the check it says so and leaves the pane for you to close.

What a pass does not show:

- **Connectors and tools.** `--strict-mcp-config` drops local MCP servers only: an account's
  connectors can still load with it. The check sees the flag, not what
  loaded. No crewkit script lists a session's loaded tools yet; a follow-up is to add one and have
  `hands` require an expected list.
- **Later changes.** `/proc` shows the variables a process started with. A variable set afterwards,
  for example by the agent's own settings file, is not seen.
- **Exact flag parsing.** The check does not read the command line the way the agent does.
  Arguments after `--` do not count.
- **Hidden processes.** On a host that hides other users' processes (`hidepid`), those are not seen.
- **Time.** It is true when it ran. Run it after every restore, and on a schedule.

## Exit codes

See [exit-codes.md](exit-codes.md#crewkit).
