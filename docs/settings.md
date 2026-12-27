# Settings

Rows that name `merge-when-green`, `wait-release-quiet`, `land-when-ready` or `crew-log`
describe planned crew-orchestrator tools that aren't in this release.

Every crewkit script reads its settings through one reader, `lib/settings.sh`, so they all
behave the same way. This page is the schema: `tools/lint-skills.py` fails on any key a script
reads, or a settings file sets, that isn't listed here.

## Where settings come from

First match wins; a key set to an empty value counts as set.

1. **Environment:** `CREWKIT_<KEY>`, the key upper-cased with dots as underscores
   (`gates.test` is `CREWKIT_GATES_TEST`), for operational keys only. Every **gate setting**,
   anything that changes whether or what merges, is **file-only**: its `CREWKIT_*` is ignored,
   since any session can set its own environment. `lib/settings.sh` declares the two lists
   (`CREW_FILE_ONLY`, `CREW_ENV_OK`); a key in neither is file-only, and the lint fails unless
   every key in this table is in exactly one. `CREW_ENV_OK` names exact keys; its only
   prefixes are placeholder families whose row says "Never gates a merge", so a new key can't
   slip in under a broad prefix. The lists in `lib/settings.sh` are the one record of which
   keys are which.
2. **`.claude/crewkit.local.md`** in the project: this checkout only, git-ignored.
3. **`.claude/crewkit.md`** in the project: committed and shared by the team. Project policy
   such as `high_risk_areas` lives here.
4. **`~/.claude/crewkit.md`:** your defaults across projects.
5. The default in the table below.

A few keys describe your machine rather than a project, and are **user-only**: they are read
only from `~/.claude/crewkit.md` (layer 4), never from the environment or a project's
`.claude/crewkit.md` or `.claude/crewkit.local.md`, so a repository or a lane's worktree can't
widen, shrink or redirect them. `lib/settings.sh` declares them in a third list,
`CREW_USER_ONLY` (today `nodes.*`, `registry.*`, `limits.*`, `push_gate.*`, `owner_api.*`, `crewline.*`, `staterow.*`, `wake.*`, `checkin.*`, `net.*`, `fileroute.*`, `hands.*` and `tokens.*`); `crew_keys`
lists them only from the user file too, and the lint fails unless every entry is also file-only
and names a documented key.

The project files are found from the current directory upwards. A settings file is Markdown
whose frontmatter holds flat `key: value` lines; notes can follow the frontmatter. Values may be
quoted, and an unquoted comment (a `#` after a space) is dropped. Nothing in a settings file is ever run.

```text
---
repo: OWNER/REPO
required_check: ci-ok
gates.test: "make test"
high_risk_areas.billing.paths: "src/billing/**, migrations/**"
high_risk_areas.billing.why: calls the payment provider
---

Anything below the frontmatter is notes.
```

### Settings are code

Some settings name commands to run (`lane.setup_hook`, `lane.db_hook`, `gates.<name>`,
`page_command`), so treat a project's `.claude/crewkit.md` like its build scripts: review
changes to it, and run crewkit's scripts only in checkouts whose code you'd run anyway. The
reader protects the edges:

- The project search stops at the repository root, so a settings file in a directory above
  the repo never applies to it.
- A settings file not owned by you, or writable by everyone, is skipped with a warning.
  Group-writable is allowed: with a user-private group (the usual `umask 002`) the group is
  just you.

The file list is found once per directory and cached for the life of the process.

A script that can't run without a key uses `crew_require`, which exits 78 ("config") and names
the key. `<name>` in a key below stands for one name you choose (letters, digits, `_`, `-`).

## Keys

### Project

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `repo` | none (required) | landers, lanes | The GitHub repo, `OWNER/REPO`. Always passed as `-R`. |
| `main_branch` | `main` | landers, lanes | The branch work lands on. |
| `checkout` | the current repo | lanes | Path of the main checkout lanes branch from. |
| `required_check` | `ci-ok` | landers | The single aggregate check that must pass on the exact head. |
| `ci.workflow` | none (required) | landers | The workflow file (for example `.github/workflows/ci.yml`) whose runs carry `required_check`. |
| `ci.event` | `pull_request` | landers | The event those runs must come from. Empty: any event. |
| `ci.noise_step_prefix` | none | landers | A run with a job that ran a step starting with this text only mirrors another run, and is passed over. (A run that finished `skipped` with every job skipped is passed over too.) |
| `min_green_checks` | `1` | landers | Other successful checks required on the head besides the aggregate one. |
| `ignored_checks` | none | landers | Comma-separated check names that never block (for example a deploy-provider status). Only `success` is green: a skipped or neutral job blocks until it is named here, because a job that didn't run proved nothing, and only a person knows which ones may not run. Name any job that is skipped by `if:` or paths, or that may fail, and the jobs that `needs:` it. Can't name `required_check` (exit 78). |
| `release_workflows` | none | wait-release-quiet, land-when-ready | Comma-separated workflow names that make up the release chain on `main_branch`. |
| `health_url` | none | land-when-ready | Production endpoint that reports the deployed commit SHA. |

### Risk and review

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `high_risk_areas.<area>.paths` | none | landers, review | Comma-separated path globs for one high-risk area. A change touching one always gets an independent review on `review_model` and lands alone. |
| `high_risk_areas.<area>.why` | none | setup, review | One line on why the area is high risk. |
| `high_risk_areas.confirmed_by` | none | landers | Who confirmed the list. Until it is set, the landers refuse to batch anything. |
| `high_risk_areas.confirmed_on` | none | landers | When the list was confirmed (`YYYY-MM-DD`). |
| `review_model` | `opus` | review, landers | Model for independent reviews and verdicts. Verdicts for high-risk PRs (and every `lane-land` verdict, until lane gates classify risk) must name it. Empty in a settings file: no model is checked. File-only, like every gate setting: `CREWKIT_REVIEW_MODEL` is ignored. See [review-verdicts.md](review-verdicts.md#the-review-model). |
| `implement_model` | `sonnet` | lanes | Model for implementation steps. |
| `review.markers` | `Verdict: MERGE` | landers | Comma-separated phrases that open an independent verdict. |
| `review.require_sha` | `true` | landers | A verdict must name the head commit it reviewed. |
| `review.source` | `comments` | landers | Where verdicts come from: `comments` (PR comments) or `records` (verdict records). See [review-verdicts.md](review-verdicts.md). |
| `review.reviewers` | none | landers, lane-verdict | Comma-separated reviewers whose verdicts count (logins for `comments`, session or agent names for `records`). Unset means any reviewer who isn't the author or implementer. |
| `review.verdict_dir` | `<state_dir>/verdicts` | lane-verdict, landers | Where verdict records are kept. Keep it outside every lane's worktree. |

`high_risk_areas` has no default list, because what is high risk depends on the project.

#### Choosing `high_risk_areas` for a project

The setup agent sets the list once per project, with the human:

1. **Inspect.** It reads the repo for areas where a mistake costs money, access, data or trust:
   payments and billing, authentication and authorization, secrets and credentials,
   infrastructure and deploy config, migrations and data deletion, equity or ownership
   records, personal data, and anything the project's own docs call critical. It cites the paths
   and the evidence for each (for example "`src/billing/` calls a payment provider's API").
2. **Propose.** It shows a short list: each area, its paths, one line on why, and the areas it
   considered and left out.
3. **Confirm.** The human edits and confirms. Nothing is stored until they do.
4. **Store.** The confirmed areas go into the project's committed `.claude/crewkit.md` as
   `high_risk_areas.<area>.paths` and `.why`, with `high_risk_areas.confirmed_by` and
   `.confirmed_on`. Changing the list later is the same flow.

Until `high_risk_areas.confirmed_by` is set, the landers treat every change as needing the
owner: they refuse to batch anything.

### Lanes

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `campaign_dir` | `~/.local/state/crewkit/campaign` | lanes | Lane packets, results, the journal and `state.json`. Never under `/tmp`. |
| `branch_prefix.lane` | `lane/` | lanes | Branch name prefix for a lane. |
| `branch_prefix.refresh` | `lane-refresh/` | lane-refresh | Prefix for temporary refresh branches. |
| `branch_prefix.batch` | `batch/` | land-batch | Prefix for batch branches. |
| `lane.worktree_dir` | `.claude/worktrees` | lane-new | Where lane worktrees go, relative to `checkout`. |
| `lane.note_dir` | `docs/lanes` | lane-new | Where each lane's note is committed, inside the worktree. |
| `gates.<name>` | none | lane-gates | A gate command, run through `pool_command` in the lane's worktree (for example `gates.lint_changed`, `gates.test`). Never gates a merge. |
| `lane.setup_hook` | none | lane-new | Command run after a lane's worktree is created (dependencies, generated code). |
| `lane.db_hook` | none | lane-gates | Command that provisions a private database for a lane whose schema differs. |
| `pool_command` | none | lanes, gates | Prefix that runs a heavy command in a shared slot, for example `bitc run heavy --`. |

### GitHub writes

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `gh_write.min_gap_ms` | `1500` | gh-write | Minimum time between GitHub writes (secondary rate limits punish bursts). |
| `gh_write.retries` | `4` | gh-write | Tries per write before giving up. |
| `gh_write.backoff_seconds` | `15` | gh-write | Backoff step between tries (the wait grows by this much each time). |
| `gh_write.max_body_bytes` | `1800` | gh-write | A PR comment or review longer than this is posted as a summary with a pointer to the full text. |

### Labels

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `labels.do_not_merge` | `do-not-merge` | landers | A PR with this label is never landed. |
| `labels.awaiting_approval` | `awaiting-approval` | landers | Waiting for the owner; never landed. |
| `labels.fixed_in_main` | none | lane-land | Label added to a lane's closing issues once its PR has landed (through gh-write). After the merge, so it never gates one. |
| `labels.<name>` | none | lanes | Other labels the lanes apply; one that code reads by name gets its own row, as `labels.fixed_in_main` does (the lint checks). Never gates a merge. |

### Landing

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `flakes_file` | `<state_dir>/flakes.txt` | land-batch | Known flakes, one literal text per line (4 characters or more; `#` starts a comment). A failed batch is rerun once only if every FAIL line of every failed job contains one. |
| `merge_retries` | `3` | land-batch | Retries of a squash refused with "Base branch was modified", which is transient. |
| `land.honor_merge_pause` | `true` | landers | Hold every PR not in `mergePauseExempt` while the campaign state has `mergePaused` ([campaign state](campaign-state.md)). Set `false` only for a pause meant for the lanes alone. |
| `land.precheck_hook` | none | lane-land | A project's own landing gate, run with `PR`, `HEAD` and `LANE` set, from the root of the main checkout (so relative paths resolve there, wherever lane-land was started). A non-zero exit refuses the landing (PRECHECK-REFUSED) and its output is shown. |
| `land.precheck_timeout_seconds` | `300` | lane-land | How long `land.precheck_hook` may run; a timeout refuses the landing. |

### Coordination

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `state_dir` | `~/.local/state/crewkit` | orchestrator, agent-practice skills, gh-write, lane-verdict, `crewkit` verbs (locks, registry state) | The coordinator's durable files: `decisions.md` (append-only decision log), `state.md` (overwritten current state), locks, verdict records. Never under `/tmp`. It replaces agent-practice's old `log_dir`, `decisions_log` and `state_file`, which the lint now rejects. |
| `owner_name` | `the owner` | all | The human with final authority. |
| `orchestrator_name` | `orchestrator` | all | The coordinating session's name as `ListAgents` shows it. |
| `page_command` | none | watch roles, landers | Command that pages the owner; the message is its last argument. |
| `notify_command` | none | watch roles | Command for a non-urgent notice. |

### Nodes

crew-nodes' `pane-ask` sends one message from this host's bridge to the bridge of another node (a
machine in the crew) and waits for its reply, where `SendMessage` can't reach. It is bridge to
bridge only: any other caller or target is refused (exit 45), and on one host sessions use
`SendMessage`. That is a guard rail, not enforcement: it is an environment check that stops accidents, not a determined caller. A caller can claim another pane or unset the variable, and real enforcement waits on a herdr feature. Each node is a name you
choose, `<name>` below. Every `nodes.*` key is user-only: it is read only from
`~/.claude/crewkit.md`, since a node's settings decide where commands run and which sessions are
never typed into, so neither `CREWKIT_*` nor a project's settings files can change them. None of
them gates a merge.

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `nodes.<name>.this_host` | none | pane-ask | `true` or `false` (anything else is exit 78). `true` marks a node as this host's own, and only on the host itself: a wrong flag lets that node's bridge name send from here. A local node has neither `host` nor `machine` (both is exit 78). Several nodes may be local (a host with several herdr sessions). `pane-ask` runs a local node's herdr directly, with no ssh, in the node's `session` (with several local nodes the target's `session` must be set, else 78). A caller is a bridge when it matches the `bridge` of a local node; with one local node that is enough, and with several `HERDR_SESSION` (absent means `default`) must equal a local node's `session`, else 45. If no node is local, or this host's bridge is unset, pane-ask exits 78 (not for `--status`, which needs no local node). |
| `nodes.default` | none | pane-ask | The node used when no `--node`, `--host` or `--machine` is given. |
| `nodes.<name>.machine` | none | pane-ask | The node's saved herdr machine profile (a label from `herdr machine list --json`). When set, pane-ask uses `herdr --machine <label>` (herdr 0.9.1 or later on both sides) and no ssh. |
| `nodes.<name>.host` | none | pane-ask | The ssh target (`[user@]host` or an ssh config alias) for a node without `machine`. |
| `nodes.<name>.herdr` | `~/.local/bin/herdr` | pane-ask | herdr's path on the node, over ssh. A non-interactive ssh shell usually doesn't have it on `PATH`; a leading `~/` is the node's home. No backslash (exit 78). |
| `nodes.<name>.node_id` | none | crewkit | The registered node's ID (written by init and join). |
| `nodes.<name>.role` | none | crewkit | `hub` or `spoke`, on the node with `this_host: true`. `crewkit doctor` runs its `hub-inbound` check only when the role is `hub`; unset or `spoke` is not a hub, and any other value is a doctor FAIL (`bad-role`). |
| `nodes.<name>.owner_keys` | none | crewkit | On a hub: the fingerprints (`SHA256:...`, separated by commas) of the ssh keys that may log in to this machine, which are the owner's own. `crewkit doctor` fails any key in `~/.ssh/authorized_keys` or `authorized_keys2` that is not listed. Set by the owner, one key at a time; doctor only reads it. |
| `nodes.<name>.session` | the herdr default session (required for a `this_host` node when several nodes are `this_host`) | crewkit, pane-ask | The herdr session that is this node (over ssh, not with `machine`: pane-ask exits 78 when both are set, and for a name outside letters, digits, `_`, `.` and `-`). pane-ask passes `--session <session>` on every herdr call to a remote node, `--status` included. It also selects the local herdr session for a node marked `this_host`: pane-ask runs the local herdr with `--session <session>`, and matches it against `HERDR_SESSION` to tell which local node a caller is in. When several nodes are `this_host`, each needs it (exit 78 otherwise). |
| `nodes.<name>.crewkit` | none | crewkit | Absolute path of crewkit on that node, recorded at join; every remote crewkit call runs `<bash> <crewkit>`. |
| `nodes.<name>.bash` | none | crewkit | Absolute path of a bash 4.4 or newer on that node, recorded at join; every remote crewkit call runs `<bash> <crewkit>`. |
| `nodes.hub.pointer_url` | none | crewkit | On a node: the full URL of this node's topic on the holder's ntfy (`http(s)://` and plain URL characters only), written by `crewkit join` from `crewkit holder tokens`. `crewkit outbox add` posts the pointer here. Unset: no pointer is sent and the holder's poll finds the item. |
| `nodes.hub.pointer_token` | none | crewkit | On a node: the post-only ntfy token for that topic (letters, digits, `_`, `.`, `-`). Sent to curl on stdin, never in argv, and never printed. A bad value is exit 78. |
| `nodes.<name>.bridge` | none | pane-ask | The agent name or pane id of that node's bridge. It is the only target `pane-ask` sends to or reads on that node (exit 45 for any other; `--status` takes any target), and the default when no target is given. For this host's own node it is the only caller that may send. |
| `nodes.<name>.lead_pane` | none | pane-ask | Agent names or pane ids on that node, separated by commas or spaces, that pane-ask never sends to (exit 65): the node's lead sessions. Checked against the target as typed and against what `herdr agent get` resolves it to: its `pane_id`, and its `name` when it has one (not `agent`, the agent's kind, such as `claude`), ignoring case. A guard against mistakes, not a security boundary. |
| `nodes.local_herdr` | `herdr` | pane-ask | The local herdr binary: used with a machine profile, for a node marked `this_host`, and for the read-only lookup of the caller's own pane. |
| `nodes.prefix` | `orchestrator_name` | pane-ask | The sender name put before each message (`NAME: MESSAGE`). `--prefix` overrides it. |
| `nodes.timeout_seconds` | `900` | pane-ask | How long herdr waits for a busy agent to settle before the send (then exit 75, nothing sent), and for the reply (then exit 40). The two waits are separate, so one pane-ask can take up to twice this (plus the ssh round trips). `--timeout` overrides it. |
| `nodes.wait_idle` | `true` | pane-ask | `false`: refuse a busy agent at once (exit 75) instead of waiting for it. |
| `nodes.idle_statuses` | `idle,done` | pane-ask | Comma- or space-separated herdr `agent_status` values that mean ready. Anything else (`working`, `blocked`, `unknown`) is busy; `blocked` is refused without waiting. |
| `nodes.read_lines` | `80` | pane-ask | Lines `--read` prints. `--lines` overrides it. |
| `nodes.scan_lines` | `1000` | pane-ask | Lines read back after a reply to find the sent message. `--lines` overrides it. |
| `net.coordinator` | none | crewkit doctor | The tailnet's coordinator: `headscale` or `tailscale`. Unset: `crewkit doctor` reports the tailnet as not configured and checks nothing else about it. User file only. |
| `net.mode` | `userspace` | crewkit doctor, net join | How this node's tailscale client joins. `userspace`: a crewkit-run tailscaled with userspace networking and no TUN device. `system`: the system's own tailscaled, with a TUN device. `container`: a tailscaled in a sidecar container, with no TUN device. Anything else is a doctor FAIL. User file only. |
| `net.socket` | userspace: `~/.local/state/crewkit/tailnet/tailscaled.sock`; container: not used | crewkit doctor | The client's tailscaled socket, passed as `--socket` in `userspace` mode (`system` uses the client's default socket; `container` mode ignores it, the client is the node stack's sidecar). An absolute path, or one starting with `~/` for the home directory; anything else is a doctor FAIL (not checked in `container` mode). Never printed by the doctor or net client; `net client` does not read it and always writes the default path. User file only. |
| `net.login_server` | none | crewkit net join | The coordinator's `https://` URL (host and optional port and path; no userinfo, no query) that `crewkit net join` passes to `tailscale up --login-server`. Unset or any other form: join exits 78. User file only. |

### Registry

The registry is a private git repo that the nodes of a crew sync through. Every `registry.*` key is
user-only, like `nodes.*`: it is read only from `~/.claude/crewkit.md`, since it decides which
repo is pushed to and with which key. None of them gates a merge.

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `registry.dir` | `~/.local/share/crewkit/registry` | crewkit | Local clone of the sync repo, on the holder and on any node that keeps a read clone (only the holder pushes). |
| `registry.remote` | none | crewkit | The private sync repo's git URL, on any node that has a clone (only the holder pushes). |
| `registry.ssh_key` | none | crewkit | An ssh identity file for registry pulls and pushes; the holder sets it to its deploy key. |
| `registry.report_timeout_seconds` | `10` | crewkit | ssh ConnectTimeout for one report pull. |
| `registry.sync_min_seconds` | `300` | crewkit | A report change that is only its timestamp is committed at most this often. |
| `registry.spend_cap_usd` | `5` | crewkit | The holder's monthly spend cap in dollars (a plain decimal, at most 99999.99). The holder's estimated spend is its monthly machine price times the fraction of the month it has run (time without ticks is not counted; a lost state file counts as a whole month so far); at 80% it alerts once a month, at 100% it stops. A machine price over the cap, or of zero, is refused at start, which is the main protection: see `docs/holder-spend.md`. A value that is not a price is an error, never "no cap". |
| `registry.alert_command` | none | crewkit | A command the holder runs once a month when its spend reaches 80% of the cap (for example the owner's page command). It runs through `bash -c`; a failure is retried at the next check. |

### Host limits

Every `limits.*` key is user-only, like `nodes.*`: it is read only from `~/.claude/crewkit.md`,
since a project must not raise what its host allows. None of them gates a merge.

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `limits.max_sessions` | none (computed from host size at init) | crewkit | The most agent sessions on the node at once. |
| `limits.reserve_cpu_pct` | none (computed at init) | crewkit | Headroom that must stay free for the host and its human. |
| `limits.reserve_mem_mb` | none (computed at init) | crewkit | Headroom that must stay free for the host and its human. |
| `limits.reserve_disk_gb` | none (computed at init) | crewkit | Headroom that must stay free for the host and its human. |

### Owner API

Every `owner_api.*` key is user-only, like `nodes.*`: it is read only from `~/.claude/crewkit.md`,
since it decides where a bearer token is sent. None of them gates a merge. With `owner_api.url`
unset there is no OWNER block, no `owner` key in `crewkit status --json` and no request, and the
other two keys are not read. With it set, all three are checked once, before any pull: a bad one is
one line naming the key and exit 78 (the token is never printed).

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `owner_api.url` | none | crewkit | The base URL of the crewkit-app owner API, with an optional path: the scheme is exactly lowercase `http` or `https`; no user info, query or fragment; a host with an optional `:port` of 1 to 65535, the host being a name of letters, digits, `.`, `_` and `-` or an IPv6 address in brackets; printable ASCII only; plain `http://` only when the host, lowercased, is exactly `127.0.0.1`, `[::1]` or `localhost`, `https://` to any other host (anything else is exit 78; `tools/status-brief.py` refuses `api.url` by the same rule). `crewkit status` reads `GET /api/v1/meta` and `GET /api/v1/home` under it and shows the OWNER block after the node rows ([crewkit.md](crewkit.md#status)). |
| `owner_api.token_file` | none (required with the url) | crewkit | Absolute path (or `~/`) of the file holding the read-only bearer token: a file of yours, not empty, mode `0600` (any group or world permission bit is exit 78). The token goes only in the `Authorization` header to the url's host, never in an argument. |
| `owner_api.walled` | none | crewkit | Codenames separated by commas (no spaces) of the clients whose effective level for this token is counts: the lower of the server's level for the client and the token's ceiling. They show `unknown` blocked, because the server has no item rows for them and `0` would be a guess. A name that no client has changes nothing. |

### Token counts

`crewkit tokens` reads these. They describe the machine, so every `tokens.*` key is user-only.
A list is comma-separated; a title matches whole, or by prefix when it ends in `*`, without
regard to case. A session's title is its last custom title, else its agent name, else the first
eight characters of its id, and its subagents count with it.

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `tokens.projects_dir` | `~/.claude/projects` | crewkit | The transcripts folder: absolute, or starting with `~/`. |
| `tokens.window_hours` | `1` | crewkit | The window when `--hours` is not given, 1 to 8760. |
| `tokens.exclude_titles` | none | crewkit | Titles of sessions to leave out. |
| `tokens.exclude_sessions` | none | crewkit | Session id prefixes to leave out. |
| `tokens.exclude_projects` | none | crewkit | Project folder names to leave out. |

### Heavy lock

`heavy_lock` is user-only: read only from `~/.claude/crewkit.md`, so no repository, worktree or
environment can point the heavy-lock check (`tools/heavy_lock.py`) at a different lock. It moves
the lock; it can't switch the check off, which holds while `~/.local/state/crew` exists or where
bitc keeps slots for the user (`~/.local/state/bitc` or `~/.config/bitc/bitc.toml` exists). No
environment variable (`BITC_DIR`, `BITC_CONFIG`, `BITC`, `HOME`, `XDG_*`, `CI`, `GITHUB_ACTIONS`)
turns the check off. Where none of those exists the check passes as unguarded, unless the run
carries a `BITC_JOB` whose bitc check failed: then it is refused with the bitc reason.

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `heavy_lock` | `~/.local/state/crew/heavy.lock` | mutation runners, Linux gate | The machine's heavy lock file (absolute, or starting with `~/`). `heavy.slot1` and `heavy.slot2` are looked for beside it. |

### Watcher

`watch.trusted_authors` is user-only, like `nodes.*`: read only from `~/.claude/crewkit.md`, so
no repository or environment can add a login to it. A watcher that names a listed login falsely
can still pass a stranger's text, because the login on the line is its own claim
([crewkit.md](crewkit.md#the-content-free-watcher)); logins are compared as GitHub spells them,
upper and lower case included.

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `watch.trusted_authors` | none | crewkit | GitHub logins, separated by spaces or commas, whose free text `crewkit watchline` may pass on, and the only ones: an author association never grants a text ([crewkit.md](crewkit.md#the-content-free-watcher)). |

### Crewline

`crewkit crewline` checks and counts the lines of crew outbox files. Every `crewline.*` key is
user-only, like `nodes.*`: it is read only from `~/.claude/crewkit.md`, so no repository,
worktree or environment can point the verb at another file or move the share target. None of
them gates a merge. A bad value is exit 78 naming the key, and the value is never printed.

`switch` records the outbox's path with its offset and time. If `crewline.outboxes` later points
that name at another file, `append`, `scan` and `share` refuse with exit 65 and write nothing; two
names on one path are exit 78, as a duplicate name is. A damaged state file is exit 1, and so is a
state file or directory that cannot be read (the crewkit state directory above the crewline one
included), and so is a dangling symlink in place of a state file; no path is printed. An outbox
that cannot be read is exit 65, with no path printed. Paths are compared as written:
`~/out/a.log` and `~/out//a.log` are different files to crewline.
`share --record` counts lines per day of the run, so it is meant to run once a day, from a
schedule. Its cursor holds the name, the offset and the path the offset belongs to, and it
refuses a name that now points at another path (exit 65, before anything is counted or written).
To move an outbox to another file, give it a new name in `crewline.outboxes`: the old name's
records stay, and a repointed name is refused with 65. To move back, give the outbox a new name
again. `switch` on a repointed name that is already switched prints "already switched" and exits 0;
the next `append` is 65. If the outbox is shorter than the cursor, `share --record` prints
`shrank; cursor kept` and exits 0, on every run, until the file grows past the cursor. If the cursor is inside the file but not at a line start,
it prints `cursor not at a line start; cursor kept`, counts nothing and exits 0, on every run,
until the cursor is fixed by hand. A crash
between writing the share row and moving the cursor can count those lines twice. `append` is safe only when every writer of that outbox uses it: its symlink check and its
write are separate steps, and a writer that does not take the crewline lock can interleave with it.

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `crewline.outboxes` | none | `crewkit crewline` | The outbox files, as `name=path` pairs separated by spaces or commas (so a path holds neither). A name is a lowercase letter, then lowercase letters, digits and `-`, 40 characters at most; a path is absolute or starts with `~/`. Each file must be a regular file and not a symlink (exit 65 otherwise). The order is the order of `share`. |
| `crewline.id_prefix` | none | `crewkit crewline` | A prefix that marks an id relayed from another host: with `ab`, an `ob-` or `th-` id may also be written `ab:ob-12`. 1 to 8 lowercase letters (exit 78 otherwise); unset, no prefix is taken. |
| `crewline.share_target` | `95` | `crewkit crewline share` | The percent of a day's non-blank lines that must be strict for the day to count: a whole number, 1 to 100. |
| `crewline.share_days` | `7` | `crewkit crewline share` | The run of qualifying days that makes an outbox ready: a whole number, 1 to 30. |

### Wake

`crewkit wake` ([crewkit.md](crewkit.md#the-bus-waker)) follows the crew bus for the sessions of
this host's herdr server and prompts their panes when news comes in. Every `wake.*` key is
user-only, like `nodes.*`: read only from `~/.claude/crewkit.md`, so no repository, worktree or
environment can point the waker at other panes, another map or another token. None of them gates
a merge. A bad value is exit 78 naming the key.

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `wake.map` | `~/.config/crewkit/wake.map` | `crewkit wake` | The map from bus session to pane: one `<bus-session> <claude-session-id or -> <herdr-agent-name or ->` line each. The session id is matched first (herdr's `agent_session`, kept across restarts); the name is the fallback. An absolute path or `~/...`. |
| `wake.env` | `~/.config/crewkit/wake.env` | `crewkit wake` | `YH_BUS_URL=` and `YH_BUS_TOKEN=` lines and nothing else; a regular file you own, mode 600 or 400, else exit 78. The values go to yo-human's environment only and are never printed. |
| `wake.yo_human` | `yo-human` | `crewkit wake` | The yo-human binary (one with `inbox --hosted`): an absolute path, or a command name looked up on `PATH`. A service's `PATH` is short, so give an absolute path there. |
| `wake.alert_from` | none | `crewkit wake` | The bus session the missing-pane and blocked-pane alerts are written as. Alerts are sent only when `wake.alert_from`, `wake.alert_prefix` and `wake.alert_to` are all set. |
| `wake.alert_prefix` | none | `crewkit wake` | `wake.alert_from`'s id prefix (1 to 8 lowercase letters). Alert ids are `<prefix>-900001` and up, kept apart from the session's own low ids. |
| `wake.alert_to` | none | `crewkit wake` | The bus session told when a mapped session has had no pane for `wake.missing_minutes`, or its pane has been held by a dialog for `wake.blocked_minutes`. |
| `wake.missing_minutes` | `10` | `crewkit wake` | Minutes a session with pending news may have no live pane before the one alert: a whole number, 1 to 9999. |
| `wake.blocked_minutes` | `15` | `crewkit wake` | Minutes a mapped session's pane may be held by a dialog before an alert, repeated at most hourly while it lasts: a whole number, 1 to 9999. |
| `wake.checkin_dir` | `${XDG_STATE_HOME:-~/.local/state}/crewkit/checkin` | `crewkit wake` | The directory of the crew-checkin hook's stamps (one file per Claude session id) this host's waker reads to find a stalled session. An absolute path or `~/...`; never another host's. |
| `wake.stall_gap_minutes` | `60` | `crewkit wake` | Minutes a session may stay overdue after it was typed the `checkin due:` line (or, a working pane never typed, after it was first seen overdue) before the alert to `wake.alert_to` (when the alert settings are set), repeated at most hourly: a whole number, 1 to 9999. One prompt per stall; after the gap, the alert (if alert settings are set). A working pane past its `next_by` is not prompted, but this alert still fires, worded as not woken; when an open news notice held the prompt back, it says so instead. |
| `wake.resume` | `on` | `crewkit wake` | `on` or `off`. When `on`, a session mapped with a Claude session id that has no live agent is resumed (`herdr agent start <name> --kind claude --pane <pane> -- --resume <id>`) in the pane it was last seen in, only when herdr restored that pane (a new terminal under the same pane id), it is a shell in the same directory, and it is still so on a second look 30 seconds or more later (herdr resumes agents on restore itself by default; this is the fallback). Never typed twice into one terminal: a Claude that exits in its own terminal, or an attempt that may have typed, is not resumed there again; a restored shell where a program runs (herdr's `agent_pane_busy`) is in use, and the restore is used up; only a refusal that typed nothing and says nothing about the pane is retried, every 10 minutes for an hour after the restore at most. It never opens a pane and never starts an agent in a pane another agent holds. Anything else is exit 78. |
| `wake.listen` | `off` | `crewkit bus listen`, `crewkit wake` | `on` or `off`. When `on` (Linux only), the SessionStart hook's `crewkit bus listen start --session-id ID` starts one detached listener per Claude process, which delivers a notice the waker hands it to that process's own messaging socket; and the waker offers a due batch of news to the session's listener instead of typing it, typing only when no listener qualifies, the pane is not idle or done, the offer fails, or the notice shows no sign of being taken up. Off (the default), the waker never looks at a listener and types as it always did. For `start`, anything other than `on` is off: it exits 0 and starts nothing, so a hook never fails. For the waker, any other value is exit 78. |
| `wake.listen_versions` | `2.1.346` | `crewkit wake` | The Claude Code versions whose sockets the waker will offer a notice to: version names (as in `.../claude/versions/<v>`) separated by spaces or commas. A listener of another version never qualifies, so its session is typed to. Add a version only after the scratch demo has passed on it. An empty or malformed list is exit 78. |

### Check-in

The [crew-checkin](../plugins/crew-checkin/README.md) plugin's hook reminds a crew session when
its hourly check-in to its lead is due. Every `checkin.*` key is user-only, like `nodes.*`: read
only from `~/.claude/crewkit.md`, so no repository, worktree or environment can silence or
redirect the reminder. None of them gates a merge. A bad value falls back to the default (a hook
never fails a call).

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `checkin.minutes` | `55` | crew-checkin hook | How old the last check-in (or, with none yet, the session's first accepted bus send) may get before the reminder: a whole number, 1 to 1440. |
| `checkin.idle_minutes` | `240` | crew-checkin hook | How far ahead a check-in that holds the word `idle` sets the session's `next_by`, so a declared-idle session is not chased hourly: a whole number, 1 to 1440. |
| `checkin.prefix` | `checkin:` | crew-checkin hook | An accepted bus send whose body starts with this text is a check-in. |
| `checkin.send_tools` | `mcp__*yo-human-bus__send` | crew-checkin hook | The MCP tools that send on the bus, as names or globs (letters, digits, `_`, `-` and `*`), space-separated: what your bus's MCP server is registered as. A Bash call of `yo-human send --hosted` always counts. |
| `checkin.to` | none | crew-checkin hook | The lead's bus name, named in the reminder's text (letters, digits, `.`, `_` and `-`); unset, the text says "your lead". |

### Staterow

`crewkit staterow` checks crew state rows and reports the rows that wait on the owner. Every
`staterow.*` key is user-only, like `nodes.*`: it is read only from `~/.claude/crewkit.md`, so no
repository, worktree or environment can change whose rows are exempt. None of them gates a merge. A
bad value is exit 78 naming the key, and the value is never printed. `check` reads only
`staterow.human`; `staterow.wait_hours` is read by `waits` only. `waits --record` keeps its stamps in
`<state_dir>/staterow/first-seen.tsv` (directory mode 700, file mode 600); a first-seen path that exists
and is not a regular file (a directory, a symlink) is exit 1 and nothing is moved into it. `--record`
takes no lock: the last writer wins, so run it from one schedule. The state file PATH must be absolute
(exit 64 otherwise, before any setting is read), and a NUL byte in it is exit 65.

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `staterow.human` | none | `crewkit staterow` | The owner's name: a letter, then letters, digits and `-`, 40 characters at most. A row owned by the name, naming it as a whole word in the status, or saying in its next text that the name runs, reruns, types, says, decides or stores something is exempt from `check`, and `waits` lists the rows that wait on it. Unset or empty: `check` has no exemption and `waits` is exit 78. |
| `staterow.wait_hours` | `48` | `crewkit staterow waits` | A row is listed once it has waited more than this many whole hours: an integer from 1 to 720. Empty is the default. |

### Fileroute

`crewkit fileroute` ([crewkit.md](crewkit.md#fileroute)) records owner approvals that a relay
passed on. `fileroute.relays` is user-only, like `nodes.*`: it is read only from
`~/.claude/crewkit.md`, so no repository, worktree or environment can add a relay. It does not gate
a merge. An entry that is not a plain session name is exit 78 naming the key, and the entry is never
printed.

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `fileroute.relays` | none | `crewkit fileroute add` | The sessions that may relay an owner approval, separated by spaces or commas, for example `fileroute.relays: lead, coordinator`. Each is a letter or digit, then letters, digits, `.`, `_`, `:` and `-`, 80 characters at most. Unset or empty, every `add` is refused (65). |

### Hands

`crewkit hands` ([crewkit.md](crewkit.md#hands)) checks the running agent processes under one
folder and starts new ones restricted. Every `hands.*` key is user-only, like `nodes.*`, so a
worktree cannot loosen the restrictions on the session working in it. The values of `hands.env.<name>`
and `hands.flag.<name>` are never printed, but they are given to herdr as arguments, which other
users of the host can read: put no secret in them.

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `hands.root` | none (required) | `crewkit hands` | The folder whose processes are hands: it and everything below it. An absolute path, or `~/`. |
| `hands.flag.<name>` | none | `crewkit hands` | A flag every hand needs, without its `--`. The value is what `start` gives it; empty for a flag that takes none. `check` looks for the flag, not its value. |
| `hands.env.<name>` | none | `crewkit hands` | A variable every hand needs, with this value. At least one `hands.flag.<name>` or `hands.env.<name>` must be set. |
| `hands.forbidden_env` | none | `crewkit hands check` | Variables no hand may have, added to `GH_TOKEN` and `GITHUB_TOKEN`, which are always forbidden. Separated by spaces or commas. |
| `hands.empty_dirs` | none | `crewkit hands` | Folders that must exist and be empty, such as an empty `GH_CONFIG_DIR`. Separated by spaces or commas. |
| `hands.process_names` | `claude` | `crewkit hands` | A process is a hand when its name, or the file name of its first argument, is one of these. |
| `hands.workspace` | none (required by `start`) | `crewkit hands start` | The herdr workspace for the new tab. |
| `hands.kind` | `claude` | `crewkit hands start` | The herdr agent kind. |
| `hands.models` | none (any) | `crewkit hands start` | The models `start` accepts. |
| `hands.start_wait_seconds` | `30` | `crewkit hands start` | How long `start` waits to see the new process. |

### Owner send

`owner_send.*` is file-only: its `CREWKIT_*` variables are ignored, so no environment can point
`crewkit owner send` at another program or channel. The `crewkit` command runs every verb from
`$HOME`, so in practice the settings come from `~/.claude/crewkit.md`. The level and channel values are the names in the owner's own yo-human config (`yo-human levels --json`,
`yo-human config`); the Bark form passes `--ask` (`owner_send.ask`), the ntfy form none, so the ntfy level must be `ask: optional`.

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `owner_send.yo_human` | `yo-human` | owner send | The yo-human binary: an absolute path, or a command name looked up on `PATH`. Under `mc-notify` (`PATH=/usr/bin:/bin`) it must be an absolute path. A bad value is exit 78; one that isn't there or isn't executable prints `refused config`. |
| `owner_send.ask` | `Open <id>@<rev> on the board` | owner send | The `--ask` text of the Bark form (the ntfy form passes none), because the owner's `ask` and `urgent` levels are `ask: required` in yo-human. `<id>@<rev>` is replaced by the entry's id and revision and is the only placeholder allowed. One line, 1 to 200 characters, no control character, else exit 78. |
| `owner_send.levels.passive` | `fyi` | owner send | The yo-human level for `--level passive`. A plain name (letters, digits, `_`, `-`), else exit 78. |
| `owner_send.levels.active` | `ask` | owner send | The yo-human level for `--level active`. |
| `owner_send.levels.time_sensitive` | `urgent` | owner send | The yo-human level for `--level time-sensitive`. |
| `owner_send.levels.ntfy` | `wake` | owner send | The yo-human level for the ntfy form. |
| `owner_send.channels.bark` | `iphone` | owner send | The yo-human channel instance whose result decides the line for the Bark form. Every other channel in the result, the journal included, is ignored. |
| `owner_send.channels.ntfy` | `phone` | owner send | The same, for the ntfy form. |

### Push gate

`push-gate/push-gate.sh` refuses a push that holds a private denylist term or a secret
([push-gate.md](push-gate.md)). Every `push_gate.*` key is user-only: read only from
`~/.claude/crewkit.md`, so no repository, worktree or environment can point the gate at an empty
denylist, a different gitleaks or a different log. A leading `~/` is your home.

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `push_gate.denylist` | `~/.config/crewkit/denylist.txt` | push gate | The private denylist: one case-insensitive extended regex per line; `#` lines and blank lines are ignored. Missing, empty or invalid blocks every push to a gated remote. The same file as the scrub's default. |
| `push_gate.exempt` | `~/.config/crewkit/push-gate-exempt` | push gate | Push URLs that skip checks: a regex line skips the denylist (gitleaks still runs); `skip-all <regex>` skips every check. Missing means nothing is exempt. Anchor each pattern (`^https://github\.com/owner/`): it matches the whole URL. `--doctor` reports its counts and fingerprint. |
| `push_gate.vendored` | `~/.config/crewkit/push-gate-vendored` | push gate | The owner's pins for vendored public test vectors: one `<dir> <sha256> <url-regex>` line each (`#` lines and blank lines ignored). A file the directory's `SOURCE` lists is left out of the gitleaks scans, for matching push URLs, only when its bytes match the listed sha256 in that commit and `SOURCE` has the pinned sha256. The denylist still reads those files. Missing relaxes nothing; unreadable or an invalid line refuses every push to a gated remote and fails `--doctor`. Formats: [push-gate.md](push-gate.md#vendored-public-test-vectors). |
| `push_gate.records` | `~/.local/state/crewkit/gate-records` | push gate | The folder of the local run records that `push-gate.sh record` writes and the gate reads. Must be an absolute path. See [push-gate.md](push-gate.md#local-run-records). |
| `push_gate.record_rules` | `~/.config/crewkit/push-gate-records` | push gate | Which pushes need a local run record: one `<url-regex> <ref-regex> none\|full\|full:<sum>` line each, first match wins; `full:<sum>` takes only the record of the command with that sha256. Missing asks for nothing; unreadable or an invalid line refuses every push to a gated remote and fails `--doctor`. Must be an absolute path. |
| `push_gate.gitleaks` | `~/.local/share/crewkit/gitleaks/gitleaks` | push gate | The gitleaks binary. It must match the sha256 that `install.sh --only gitleaks` recorded beside it (`<path>.sha256`), and the copy of it the gate recorded at `push-gate.sh install`, or every push is refused: after a new gitleaks, run `install` again. |
| `push_gate.log` | `~/.local/state/crewkit/push-gate.log` | push gate | One line per push: time, PASS/BLOCKED/SKIP, repository, URL. A log failure never blocks. |
| `push_gate.root` | none | push gate `--doctor` | The directory whose repositories (up to 4 levels down) `--doctor` checks for a `core.hooksPath` (as git reads it in each checkout) that isn't the gate and lacks the shim. Unset is a FAIL. |
| `push_gate.notify_command` | none | push gate `doctor-watch` | The command for the scheduled doctor's pointer (`push-gate: 1 FAIL: repo:~/code/x`), its last argument; sent only when the set of FAIL checks changes. A failed notify isn't recorded, so the next run sends it again. Unset: the pointer goes to the schedule's log. Use the owner's notice path (not a page). |

Two files of the push gate's tools are read from `~/.config/crewkit` under the passwd home and are
not settings (no key moves them): `gh-target-board` (the `gh` target hook) and
`run-approved-packet-ledger` (the packet runner). See
[push-gate.md](push-gate.md#the-board-file-and-the-ledger-file).

### Timing

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `poll_seconds` | `60` | landers | Seconds between CI polls. |
| `poll_max` | `90` | landers | Polls before giving up (exit 75, try again later). |
| `lock_wait_seconds` | `3600` | landers; `crewkit` verbs (default `30`) | How long to wait for a lock: the landing lock, or a `crewkit` lock under `state_dir` (then exit 75). A `crewkit` lock is an `flock`, which the kernel releases when its holder dies ([how those locks work](campaign-state.md#crewkits-own-locks)). One key serves both: a value set for landing (default 3600) also applies to `crewkit` verbs. |
| `stale_seconds` | `7200` | land-batch | Age after which leftover batch branches are swept. |
