<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/crewkit-dark.svg">
    <img alt="crewkit: run a crew of Claude Code sessions with one main per repo." src="docs/assets/crewkit-light.svg">
  </picture>
</h1>

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

crewkit is a meta harness: the layer that runs crews of agent harnesses (crew leads and hands)
with their gates and approvals, on any host. It brings practices, plugins and a checksum-verifying installer
for a crew of Claude Code sessions, with one `main` per repo and one session (the crew lead)
coordinating the rest.

To install it, see [Quickstart](#quickstart): clone a tagged release, look at the dry-run plan,
then run `install.sh --yes`. The installer pins and checksums every tool it fetches.

## Nouns you need to know

| Noun | What it is | Also called in these docs |
|---|---|---|
| **Meta harness** | What crewkit is: the layer above single agent harnesses. It runs crews of them, with their leads, gates and approvals, on any host. | |
| **Fleet** | Crews working under one mission control: everything crewkit runs for one owner, all the crews on all the hosts. | |
| **Crew** | Hands working together, under a crew lead. Its hands may sit on any hosts. They share one administration layer, per crew (the crew lead, the gates, the approvals); each lane has its own secrets. A crew works across as many repos as needed. | |
| **Hand** | One agent harness session (for example a Claude Code session) doing work in a crew. | session (a Claude Code session; a lane is one), worker; agent, when it means such a session (elsewhere in these docs an agent is a CLI, such as Claude Code or Codex) |
| **Crew lead** | The hand that leads a crew. It hires hands, hands out work, tracks status, reviews and lands, and reports up. "Orchestrator" is the older name for the same role. | the Orchestrator (the older name; the `crew-orchestrator` plugin and the `orchestrator` skill keep it), the coordinating session |
| **Subagent** | A short-lived helper a hand starts for one task. It reports back to that hand and never messages anyone else. | |
| **Mission control (MC)** | The hand that runs the fleet for the owner. It talks to every crew lead, carries the owner's decisions, and keeps the owner's to-do list and brief. | |
| **Bridge** | The hand on each host that carries messages between hosts. Only bridges cross hosts; inside its host, a bridge routes to the right hand. | |
| **Host** | A machine that runs hands: any machine you control, your own (a laptop, a Pi) or a provider VM. Its pool of resources (CPU, memory, heavy-job slots) is per host, shared by every hand on it, from any crew. Authority comes from the owner, not from the host. | machine; node (as in `crewkit node …` and the registry) |
| **Owner** | The human the fleet works for. Only the owner approves the high-risk tier. | |

A crew runs on one host or several and lands work in one or more repos; fleet, bridge and mission
control matter once you run several crews or hosts. A *lead pane* belongs to a host, one per host
whichever crews run there: the herdr pane where that host's main hand works, which is not always a
crew lead.

How a fleet grows:

- Mission control hires crews: a crew lead to run each one.
- A crew lead hires hands for its crew.
- So a project can start as one hand and grow into a crew over time, and a fleet adds crews as
  the work needs them.
- Hiring does not change who approves what: the owner's approvals and the gates stay as they are.

## Why crewkit

Several Claude Code sessions on one repo get more done than one, until they step on each other.
Two of them think a branch is theirs, one merges on a check that never ran, a third relays an
"approval" nobody gave, and a test suite started by each of them at once runs the machine out of
memory. crewkit came out of running a team like that day to day. It packages what kept that team
working:

- **Practice, written for Claude.** Skills and an always-on rules fragment for messaging and
  approvals, the crew lead (the `orchestrator` skill), landing, independent review, host
  safety, secret-safe checks and crash recovery.
- **Tools that enforce it.** Lane worktrees, review verdicts bound to an exact head commit, and
  landers that refuse to merge on anything less (previews, below).
- **The pieces around it, pinned.** [bitc](https://github.com/Exploded-views/bitc) queues heavy
  commands on a shared slot pool, claude-memsync keeps Claude Code's memory in step across
  machines, [herdr](https://github.com/Exploded-views/herdr) (our fork of upstream
  [herdrdev/herdr](https://github.com/herdrdev/herdr)) keeps agent sessions running in panes,
  [rtk](https://github.com/rtk-ai/rtk) shortens command output, and gitleaks scans pushes for
  secrets (the push gate runs it). The installer fetches pinned releases of all five and
  verifies them before use.

crewkit itself is a plugin marketplace, an installer and the docs that tie the pieces together.

## Quickstart

Linux or macOS, amd64 or arm64, with `git`, `bash`, `curl`, `tar`, `jq` and `sha256sum` (or
`shasum`) on your `PATH`, and Claude Code (`claude`) for the plugins step (without it, that step
is skipped with a note). Stock macOS bash 3.2 works.

### Inputs

- `CREWKIT_DIR` = `$HOME/<directory to clone into>`: where your clone of crewkit will live,
  under your home directory (written with `$HOME`, because a `~` inside quotes isn't
  expanded). Keep it; the plugin marketplace points at it.
- `MEMSYNC_HOST` = `<name for this machine>`: the name claude-memsync's bootstrap gives this
  machine.

#### Already set, for reference (no action needed)

- The installer dry-runs unless you pass `--yes`, so the first run only prints its plan.
- The marketplace is named `crewkit`; the installer installs its `crew-nodes`,
  `agent-practice` and `memory-notices` plugins, in that order.

### Steps

If an AI agent follows these steps for you, its permission check may ask you first or stop
`install.sh`, even the dry run. That is meant to be so: with `--yes` the same script changes your
user's settings and tools. What happens next is your choice, not the agent's: run the steps
yourself in your own terminal (the lines that set the inputs and define `crewkit_install` too), or
give the agent leave by changing your settings yourself. An agent that is stopped should tell you
and wait. Nothing on this page is leave for it to run the installer, to change its own settings or
to try another way.

Set your inputs, clone, and look at the plan:

```bash
CREWKIT_DIR="$HOME/<directory to clone into>"
git clone --branch v0.1.0 https://github.com/Exploded-views/crewkit.git "$CREWKIT_DIR"
MEMSYNC_HOST="<name for this machine>"
BOOTSTRAP_FLAGS=(--host "$MEMSYNC_HOST")
crewkit_install() { "$CREWKIT_DIR/install.sh" "$@" -- "${BOOTSTRAP_FLAGS[@]}"; }
crewkit_install                                    # dry run: prints every step, changes nothing
```

Which ref to clone is explained in [Which ref to install](docs/install.md#which-ref-to-install).

Then install everything:

```bash
crewkit_install --yes
```

claude-memsync's bootstrap needs flags for "a host name, the org, a recovery recipient and a
token source" (install.sh's own note), and the `BOOTSTRAP_FLAGS` line above passes only the host
name. Add the others with `BOOTSTRAP_FLAGS+=(...)` before the run, as
[docs/install.md](docs/install.md#usage) shows. If any is missing, the bootstrap stops and says what
it needs, either as a pause (the installer prints "install.sh: bootstrap paused: it needs a human.
Do what it says, then re-run." and exits 3) or as a failure (exit 1). To finish, add the flags it
names to `BOOTSTRAP_FLAGS`, then run `crewkit_install --yes --only memsync`.
Then [docs/getting-started.md](docs/getting-started.md) walks through a first crew: set your values,
start the crew lead, start a worker.

To install only the plugins, without the installer, from the same clone:

```bash
claude plugin marketplace add "$CREWKIT_DIR"
claude plugin install agent-practice@crewkit
claude plugin install memory-notices@crewkit
```

Then include the rules fragment as [docs/getting-started.md](docs/getting-started.md) describes.

### What the installer guarantees

- **A dry run by default.** Without `--yes` it prints every step, changes nothing, makes no
  Claude Code calls and downloads nothing.
- **No "latest".** Each tool is pinned in `pins/<tool>.env` to one tag and one sha256 per OS and
  architecture. A download whose hash doesn't match is refused before it is unpacked or run.
- **Two checksum sources must agree.** Where the release publishes a checksum file
  (`checksums.txt` for bitc and rtk, `SHA256SUMS` for claude-memsync), it must list the pinned
  hash, which catches a pin copied wrong. The herdr fork publishes a `.sha256` file for each
  asset, and the installer checks that the file agrees with the pin too.
- **The binary must say it is the pin.** `bitc version --json` must report the pinned version
  with `"release":true`, and claude-memsync, herdr and rtk their pinned versions, before
  anything is replaced or the bootstrap runs.
- **No silent downgrade.** Before a step replaces bitc, gitleaks, claude-memsync, herdr or rtk, it
  asks the installed one its version. A newer one, or one that gives no version, fails the step
  unless you pass `--allow-downgrade`. So a dry run does run those installed version commands,
  and it exits 1 when one of them would be refused.
- **Safe unpacking, user scope only.** https only, no absolute paths, `..` parts or links in an
  archive, pin files parsed and never sourced. No admin rights. It writes under `~/.claude`,
  `~/.local/bin` and `~/.config`, and `herdr integration install` also writes the config
  directory of each other agent CLI it finds (for example `~/.codex`). It backs up a rules file
  you edited.
- **Your hooks survive.** `rtk init` and the claude herdr integration edit
  `~/.claude/settings.json`; the installer backs it up first, and restores it and fails the
  step if an existing hook was dropped.

Every flag, step and exit code is in [docs/install.md](docs/install.md).

## How it works

### The installer

Each pinned tool (bitc, gitleaks, claude-memsync, herdr, then rtk) must pass every check before
it is installed. `--only` picks which steps run.

```mermaid
flowchart TD
    start(["install.sh"]) --> yes{"--yes?"}
    yes -- no --> plan["Print every step,<br/>change nothing"]
    yes -- yes --> pin
    subgraph each ["Each pinned tool"]
        pin["Read the pin: one tag,<br/>one sha256 per OS and arch"] --> dl["Download over https"]
        dl --> sha{"sha256 equals<br/>the pin?"}
        sha -- yes --> sums{"Release checksum file<br/>lists the same hash?<br/>(`.sha256` file for herdr)"}
        sums -- yes --> ver{"Binary reports<br/>the pinned version?"}
        ver -- yes --> inst["Install it<br/>(claude-memsync: run its bootstrap;<br/>herdr: integrations; rtk: rtk init)"]
    end
    sha -- no --> stop(["Refuse it, exit 1"])
    sums -- no --> stop
    ver -- no --> stop
    inst --> plug["Add the crewkit marketplace,<br/>install the plugins,<br/>copy the rules fragment"]
```

### A crew on a host

```mermaid
flowchart TB
    owner(["You, the owner"])
    subgraph host ["One of the crew's hosts"]
        orch["Crew lead session<br/>agent-practice, crew-orchestrator"]
        lanes["Lane sessions<br/>a worktree and branch each"]
        bitc["bitc slot pool"]
        memsync["claude-memsync"]
    end
    gh[("GitHub repo<br/>one main")]
    memrepo[("Private git repo<br/>for memory")]
    others["Your other machines"]

    owner -- "decisions and approvals" --> orch
    orch -- "briefs (SendMessage)" --> lanes
    lanes -- "reports" --> orch
    lanes -- "heavy commands" --> bitc
    lanes -- "PRs, each reviewed<br/>at its exact head" --> gh
    orch -- "lands reviewed PRs<br/>when checks are green" --> gh
    memsync <-- "sync" --> memrepo
    memrepo <-- "sync" --> others
```

- The **crew lead** is one Claude Code session that holds the decisions log, starts and
  briefs the others, and lands their work. The `orchestrator` skill sets it up.
- Each **lane** is a session with its own worktree and branch (crew-lanes). It opens a PR, and a
  different session reviews that PR's exact head before anything lands.

### The fleet

A crew is not bound to a host or to a repo. Its hands can run on any hosts, and a host is any
machine you control: your own hardware, or a VM at a provider you choose. Administration is split:

- The resource pool (CPU, memory and a few heavy-job slots) is per host, shared by every hand on
  that host, from any crew.
- The crew lead, the gates and the approvals are per crew, wherever its hands run.
- Secrets are per lane, delivered to whichever host runs the hand.

A crew works across as many repos as it needs; the repos are where its work lands, not what
defines the crew. A fleet is the crews under one mission control and the hosts they run on,
linked by MC as the hub and by relays between hosts.

The example is a small fleet: three hosts and three crews, each crew working several repos. The
dev crew's hands sit on two hosts.

- **Crews.** A dev crew on `host-a` and `host-b`, an ops crew on `host-b` and a client crew on
  `host-c`. Each has its own crew lead. A host that runs a client crew's hands runs no other client's work.
- **Hands.** The sessions inside a crew. They share the pool of the host they run on and their
  lead's rules. Most are lane hands, one worktree and branch each; a few side hands sit outside
  any lane and answer to the lead when asked. The dev crew has two: a research hand and a review
  hand.
- **bitc.** The host's heavy-job pool is finite: a test suite, a build or a coverage run each
  start many processes, and hands that start them at once run the machine out of memory. Heavy
  commands go through [bitc](https://github.com/Exploded-views/bitc), which queues them on the
  host's slot pool for every hand on that host, from any crew, so they share the pool instead of
  racing for it. On `host-b` the dev and ops hands share one pool.
- **Repos.** The targets. A hand opens PRs in whichever repo its brief names, and each repo has
  one `main`. Two crews can land work in the same repo; the crews are still separate, because
  each has its own lead, gates and approvals.
- **Mission control (MC).** The hub: the hand the owner talks to. It runs on the host the owner
  works from (`host-a` here, beside the dev crew's lead), talks to every crew lead, carries the
  owner's decisions and keeps the owner's to-do list and brief. Besides MC, crew leads also work with the owner directly on their crew's project.
- **Bridges.** One per host.
  Today, messages between hosts go through each host's bridge, and direct cross-host messaging within a crew is planned after v0.1.0.
  So MC reaches the leads on `host-b` and `host-c`, and the dev lead reaches its hands on
  `host-b`, through those hosts' bridges.

Planned: a crew lead will reach its hands on other hosts over the bus (yo-human send and inbox).

A tailnet is to carry crewkit's cross-host paths, with every host of a crew on one private network. Today `crewkit net` writes its configuration and joins a node to it, and `crewkit node up` starts the container stack once its images are pinned (none is yet). Planned: crewkit's own messaging between hosts will use the tailnet ([docs/net.md](docs/net.md)).

```mermaid
flowchart TB
    owner(["You, the owner"])
    subgraph a ["host-a"]
        mc["MC (the hub)<br/>to-do list and brief"]
        bra["Bridge"]
        bita["bitc slot pool<br/>for every hand on host-a"]
        subgraph dev ["Dev crew"]
            devlead["Crew lead"]
            devhands["Lane hands<br/>a worktree and branch each"]
            side["Side hands<br/>research, review"]
        end
    end
    subgraph b ["host-b"]
        brb["Bridge"]
        bitb["bitc slot pool<br/>for every hand on host-b"]
        subgraph devb ["Dev crew, more hands"]
            devhandsb["Lane hands"]
        end
        subgraph ops ["Ops crew"]
            opslead["Crew lead"]
            opshands["Lane hands"]
        end
    end
    subgraph c ["host-c"]
        brc["Bridge"]
        bitcc["bitc slot pool<br/>for every hand on host-c"]
        subgraph client ["Client crew"]
            clientlead["Crew lead"]
            clienthands["Lane hands"]
        end
    end
    repos1[("Repos the dev crew<br/>lands work in")]
    repos2[("Repos the ops crew<br/>lands work in")]
    repos3[("Repos the client crew<br/>lands work in")]

    owner -- "decisions and approvals" --> mc
    owner -- "works with directly" --> devlead
    mc -- "briefs" --> devlead
    devlead -- "briefs" --> devhands
    devlead -- "asks" --> side
    devhands -- "heavy commands" --> bita
    devhandsb -- "heavy commands" --> bitb
    opslead -- "briefs" --> opshands
    opshands -- "heavy commands" --> bitb
    clientlead -- "briefs" --> clienthands
    clienthands -- "heavy commands" --> bitcc
    devhands -- "PRs, each reviewed<br/>at its exact head" --> repos1
    devhandsb -- "PRs, each reviewed<br/>at its exact head" --> repos1
    opshands -- "PRs, each reviewed<br/>at its exact head" --> repos2
    clienthands -- "PRs, each reviewed<br/>at its exact head" --> repos3
    mc <-- "messages" --> bra
    devlead <-- "messages" --> bra
    bra -- "relay" --> brb
    bra -- "relay" --> brc
    brb <-- "messages" --> opslead
    brb <-- "messages" --> devhandsb
    brc <-- "messages" --> clientlead
    bra -. "pulls from the outbox" .-> brb
    bra -. "pulls from the outbox" .-> brc
```

How they connect:

- **Messages and outboxes.** Inside a host, hands message each other directly. Across hosts only
  bridges talk. What a crew has for MC (a result, a question, a request to land) goes in the
  crew's outbox: an append-only file with one line per item, which says what it is and whether it
  needs the owner. The outbox is the record, and MC pulls it: no remote host connects to MC. A
  message that points at an outbox line is only a pointer, so a lost message loses nothing,
  because MC's next pull finds the line.
- **MC and the hub.** MC is where the owner looks first and where decisions go out from: it
  collects what the crews need from the owner and carries the answers back to the right crew.
- **Relays.** A bridge passes a message to another host's bridge and returns the reply. It reads,
  answers and relays; it does not change other hands' work, push or hold secrets. Names cross
  hosts, never secret values. See [cross-node.md](plugins/crew-nodes/cross-node.md) for the rules.
- **The lists.** Two lists kept in writing, so nobody has to remember: each crew's task list
  (what is open, who has it, what is waiting) and the owner's to-do list (what needs the owner,
  and by when). MC keeps the owner's list and the brief built from it.
- **Approvals.** Authority does not travel by message.
  - *Owner words.* Only the owner approves the high-risk tier. "The owner said so" from another
    host is unconfirmed until a crew lead has checked with the owner, and every relayed owner
    instruction carries the scope it was given for (a crew, a host or all), so a rule meant
    for one crew is not applied to the others.
  - *A review pinned to a sha.* A verdict names the full head commit it covers, comes from a
    session other than the author, and counts for that head only. A new push needs a new
    review.
  - *Gates.* Landers refuse to merge on anything less than a pinned review and checks that
    passed at that same head.

## Pieces

| Piece | What it is | Where | State |
|---|---|---|---|
| **agent-practice** | Claude Code plugin: skills plus an always-on rules fragment for messaging and approvals, the crew lead (the `orchestrator` skill), landing, independent review, host safety, secret-safe checks, crash recovery, herdr and bitc. | [plugins/agent-practice](plugins/agent-practice/) | Draft, installed |
| **memory-notices** | Claude Code plugin: hooks for the shared memory index at session start and notices when a memory note changed on another machine, plus the `using-memsync` skill. Needs claude-memsync. | [plugins/memory-notices](plugins/memory-notices/) | Draft, installed |
| **statusline-bridge** | Claude Code plugin: a `statusLine` command that chains your statusline unchanged and keeps a local event log of the rate-limit windows (five hour, seven day) Claude Code passes it. Report only; you add it to your settings by hand. | [plugins/statusline-bridge](plugins/statusline-bridge/) | Draft |
| **claude-memsync** | Syncs Claude Code memory across machines through a private git repo. | [Exploded-views/claude-utils](https://github.com/Exploded-views/claude-utils), a fork of [MarimerLLC/claude-utils](https://github.com/MarimerLLC/claude-utils) | v0.3.0-ev.1 (pre-release), pinned |
| **bitc** | Host slot pool runner: queues heavy commands, enforces a memory floor, optional remote providers with a spend cap. | [Exploded-views/bitc](https://github.com/Exploded-views/bitc) | v0.1.8, pinned. On macOS, no built-in remote providers (exec plugins only). |
| **crew-lanes** | Claude Code plugin: a worktree and branch per lane, campaign state, review verdicts, paced GitHub writes and a gated lander (`lane-land`). | [plugins/crew-lanes](plugins/crew-lanes/) | Preview, in development; not installed by `install.sh` |
| **crew-orchestrator** | Claude Code plugin: the coordinating session's batch lander (`land-batch`) and the `landing-queue` skill for running it. | [plugins/crew-orchestrator](plugins/crew-orchestrator/) | Preview, in development; not installed by `install.sh` |
| **crew-nodes** | Claude Code plugin: cross-node tooling over herdr; `pane-ask` sends one message from a machine's bridge to the bridge on another machine and waits for its reply (bridge to bridge only; on one machine, sessions use `SendMessage`). | [plugins/crew-nodes](plugins/crew-nodes/) | Preview, in development; installed (first) by `install.sh` |
| **crewkit** (the command) | The front door for a crew across machines: `crewkit doctor` checks a node's install, `crewkit outbox add` and `crewkit holder tokens` feed the registry holder, `crewkit watchline` writes the content-free watcher's lines. `crewkit status` shows every node; the other multi-node verbs (`init`, `join`, `open`, `ask`) are in development. | [docs/crewkit.md](docs/crewkit.md) | Preview, in development; `./install.sh --only cli` links it into `~/.local/bin` |
| **herdr** | Terminal runtime for coding agents: keeps panes and agent sessions running, scriptable by `herdr agent` and `herdr pane`. | Fork [Exploded-views/herdr](https://github.com/Exploded-views/herdr) (of upstream [herdrdev/herdr](https://github.com/herdrdev/herdr)) | v0.9.5-ev.3, pinned; `install.sh` also runs `herdr integration install` for each agent CLI it finds |
| **rtk** | CLI proxy that shortens command output before it reaches the model. | Upstream [rtk-ai/rtk](https://github.com/rtk-ai/rtk); notes in [docs/rtk.md](docs/rtk.md) | v1.1.0, pinned; `install.sh` runs `rtk init -g --auto-patch` |

The previews are in the `crewkit` marketplace: `claude plugin install crew-lanes@crewkit` (and
likewise for the others) installs one. The crew-orchestrator and crew-nodes READMEs list what
each needs first.

## Status

Version 0.1.0, the first tagged release (`v0.1.0`). [Install from that tag or from a clone of
`main`](docs/install.md#which-ref-to-install). [CHANGELOG.md](CHANGELOG.md) lists each release's changes.

### Known gaps

See [SECURITY.md](SECURITY.md#known-gaps).

## Roadmap

What has shipped is under [Pieces](#pieces).

**Next** (planned, not built):

- The rest of the `crewkit` command line for crews that span machines: `crewkit init` makes this
  machine the first node and `crewkit join` adds another (`crewkit status` has shipped; see
  [Pieces](#pieces)). It builds on [herdr](https://github.com/Exploded-views/herdr) as the
  agent runtime on each node.
- The lead-pane guard hook from [Known gaps](SECURITY.md#known-gaps).
- The remaining landers (merge when green, wait for a quiet release, land when ready) and a
  crew decision log.

**Later** (direction, not a promise):

- **`crewkit up --provider <p>`**: one command creates a host through a provider (through
  bitc's provider layer where possible) and adds it to the crew.
- **Asking the human.** More owner approvals and alerts through yo-human (below).
  `crewkit owner send` already pushes owner-notify items through `yo-human notify`.

## The Exploded Views family

crewkit, [bitc](https://github.com/Exploded-views/bitc) and
[claude-utils](https://github.com/Exploded-views/claude-utils) (claude-memsync's home, a fork of
[MarimerLLC/claude-utils](https://github.com/MarimerLLC/claude-utils)) are part of Exploded
Views. A fourth project, [yo-human](https://github.com/Exploded-views/yo-human), is how an
agent notifies, asks and escalates to its human. It is public, with macOS and Linux binaries
on its [Releases](https://github.com/Exploded-views/yo-human/releases) page (latest v0.3.0).
The [herdr fork](https://github.com/Exploded-views/herdr) and
[crewkit-app](https://github.com/Exploded-views/crewkit-app) (an API-first web app for crewkit
crews, in early development) are part of the family too.

## Docs

| Page | What's in it |
|---|---|
| [docs/install.md](docs/install.md) | Every installer step, flag, refusal and exit code, the pin format, and cloud sessions. |
| [docs/getting-started.md](docs/getting-started.md) | A first crew: your values, the rules fragment, the crew lead and a worker. |
| [docs/crewkit.md](docs/crewkit.md) | The `crewkit` command: each verb, what it changes, and the content-free watcher. |
| [docs/net.md](docs/net.md) | `crewkit net` and the node stack: the net model and walls, `net policy`, `net client`, `net join`, `node up` and `node down`. |
| [docs/settings.md](docs/settings.md) | Every setting every crewkit script reads, and where it may be set. |
| [docs/exit-codes.md](docs/exit-codes.md) | One exit-code table for every crewkit script. |
| [docs/review-verdicts.md](docs/review-verdicts.md) | What counts as an independent verdict, and the rules a lander applies. |
| [docs/land-ask-check.md](docs/land-ask-check.md) | The check to run before a land ask: strict review verdicts for a head SHA, and optional mutation-run evidence. |
| [docs/campaign-state.md](docs/campaign-state.md) | The lanes' shared state file and its schema. |
| [docs/slips.md](docs/slips.md) | Why a repeated mistake gets an enforced check, not a note. |
| [docs/testing.md](docs/testing.md) | The test suites, mutation checks, coverage floors and performance budgets. |
| [docs/rtk.md](docs/rtk.md) | Running rtk next to other `PreToolUse` hooks. |
| [plugins/crew-nodes/cross-node.md](plugins/crew-nodes/cross-node.md) | The model for crews across machines: nodes, bridges, and who may say what. |
| [evals/README.md](evals/README.md) | The behaviour evals for the skills. |

## Contributing

[CONTRIBUTING.md](CONTRIBUTING.md) has the pre-commit setup, the rules for changes and the repo
layout. Report vulnerabilities as [SECURITY.md](SECURITY.md) describes. Licence:
[MIT](LICENSE).
