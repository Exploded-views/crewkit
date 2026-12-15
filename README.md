<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/crewkit-dark.svg">
    <img alt="crewkit: run a crew of Claude Code sessions on one host, with one main per repo." src="docs/assets/crewkit-light.svg">
  </picture>
</h1>

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Practices, plugins and a checksum-verifying installer for running a crew of Claude Code sessions
on one host, with one `main` per repo and one session (the Orchestrator) coordinating the
rest.

To install it, see [Quickstart](#quickstart): clone a tagged release, look at the dry-run plan,
then run `install.sh --yes`. The installer pins and checksums every tool it fetches.

## Nouns you need to know

| Noun | What it is | Also called in these docs |
|---|---|---|
| **Fleet** | Everything crewkit runs for one owner: all the crews, on all the hosts. | |
| **Crew** | A group of hands bound to one host: they share its finite pool of resources and one administration layer (the crew lead, gates, secrets, approvals), and work across as many repos as needed. Led by a crew lead. | |
| **Hand** | One Claude Code session doing work in a crew. | session (a Claude Code session; a lane is one), worker; agent, when it means such a session (elsewhere in these docs an agent is a CLI, such as Claude Code or Codex) |
| **Crew lead** | The hand that orchestrates a crew. It hands out work, tracks status, reviews and lands, and reports up. | the Orchestrator (the `crew-orchestrator` plugin), the coordinating session |
| **Subagent** | A short-lived helper a hand starts for one task. It reports back to that hand and never messages anyone else. | |
| **Mission control (MC)** | The hand that runs the fleet for the owner. It talks to every crew lead, carries the owner's decisions, and keeps the owner's to-do list and brief. | |
| **Bridge** | The hand on each host that carries messages between hosts. Only bridges cross hosts; inside its host, a bridge routes to the right hand. | |
| **Host** | A machine that runs hands: a laptop, a Pi, a VM. A host is where hands run and the pool of resources they share; authority comes from the owner, not from the host. | machine; node (as in `crewkit node …` and the registry) |
| **Owner** | The human the fleet works for. Only the owner approves the high-risk tier. | |

One crew runs on one host and lands work in one or more repos; fleet, bridge and mission control
matter once you run several crews or hosts. A *lead pane* belongs to a host: the herdr pane where that host's main hand
works, which is not always a crew lead.

## Why crewkit

Several Claude Code sessions on one repo get more done than one, until they step on each other.
Two of them think a branch is theirs, one merges on a check that never ran, a third relays an
"approval" nobody gave, and a test suite started by each of them at once runs the machine out of
memory. crewkit came out of running a team like that day to day. It packages what kept that team
working:

- **Practice, written for Claude.** Skills and an always-on rules fragment for messaging and
  approvals, the Orchestrator, landing, independent review, host safety, secret-safe checks
  and crash recovery.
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
start the Orchestrator, start a worker.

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

### A crew on one host

```mermaid
flowchart TB
    owner(["You, the owner"])
    subgraph host ["One host"]
        orch["Orchestrator session<br/>agent-practice, crew-orchestrator"]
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

- The **Orchestrator** is one Claude Code session that holds the decisions log, starts and
  briefs the others, and lands their work. The `orchestrator` skill sets it up.
- Each **lane** is a session with its own worktree and branch (crew-lanes). It opens a PR, and a
  different session reviews that PR's exact head before anything lands.

### The fleet

A crew is bound to a host, not to a repo. The host is a finite pool of resources, CPU and memory
plus a few heavy-job slots, and every hand in the crew shares that pool and one administration
layer: the crew lead (the Orchestrator), the gates, the secrets and the approvals. A crew works
across as many repos as it needs; the repos are where its work lands, not what defines the crew.
A fleet is the set of crews and hosts, linked by MC as the hub and by relays between hosts.

The example is a small fleet: three hosts, one crew per host, each crew working several repos.

- **Crews.** A dev crew on `host-a`, an ops crew on `host-b` and a client crew on `host-c`. Each
  has its own crew lead. Client work stays on the client crew's host.
- **Hands.** The sessions inside a crew. They share its host's pool and its lead's rules. Most are
  lane hands, one worktree and branch each; a few side hands sit outside any lane and answer to
  the lead when asked. The dev crew has two: a research hand and a review hand.
- **bitc.** The host's heavy-job pool is finite: a test suite, a build or a coverage run each
  start many processes, and hands that start them at once run the machine out of memory. Heavy
  commands go through [bitc](https://github.com/Exploded-views/bitc), which queues them on the
  host's slot pool, so the hands of one crew share the pool instead of racing for it.
- **Repos.** The targets. A hand opens PRs in whichever repo its brief names, and each repo has
  one `main`. Two crews can land work in the same repo; the crews are still separate, because
  each has its own host, pool and administration layer.
- **Mission control (MC).** The hub: the hand the owner talks to. It runs on the host the owner
  works from (`host-a` here, beside the dev crew), talks to every crew lead, carries the owner's
  decisions and keeps the owner's to-do list and brief.
- **Bridges.** One per host. Only bridges cross hosts, so MC reaches the leads on `host-b` and
  `host-c` through their hosts' bridges.

```mermaid
flowchart TB
    owner(["You, the owner"])
    subgraph a ["host-a"]
        mc["MC (the hub)<br/>to-do list and brief"]
        bra["Bridge"]
        subgraph dev ["Dev crew"]
            devlead["Crew lead"]
            devhands["Lane hands<br/>a worktree and branch each"]
            side["Side hands<br/>research, review"]
            bita["bitc slot pool"]
        end
    end
    subgraph b ["host-b"]
        brb["Bridge"]
        subgraph ops ["Ops crew"]
            opslead["Crew lead"]
            opshands["Lane hands"]
            bitb["bitc slot pool"]
        end
    end
    subgraph c ["host-c"]
        brc["Bridge"]
        subgraph client ["Client crew"]
            clientlead["Crew lead"]
            clienthands["Lane hands"]
            bitcc["bitc slot pool"]
        end
    end
    repos1[("Repos the dev crew<br/>lands work in")]
    repos2[("Repos the ops crew<br/>lands work in")]
    repos3[("Repos the client crew<br/>lands work in")]

    owner -- "decisions and approvals" --> mc
    mc -- "briefs" --> devlead
    devlead -- "briefs" --> devhands
    devlead -- "asks" --> side
    devhands -- "heavy commands" --> bita
    opslead -- "briefs" --> opshands
    opshands -- "heavy commands" --> bitb
    clientlead -- "briefs" --> clienthands
    clienthands -- "heavy commands" --> bitcc
    devhands -- "PRs, each reviewed<br/>at its exact head" --> repos1
    opshands -- "PRs, each reviewed<br/>at its exact head" --> repos2
    clienthands -- "PRs, each reviewed<br/>at its exact head" --> repos3
    mc <-- "messages" --> bra
    bra -- "relay" --> brb
    bra -- "relay" --> brc
    brb <-- "messages" --> opslead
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
| **agent-practice** | Claude Code plugin: skills plus an always-on rules fragment for messaging and approvals, the Orchestrator, landing, independent review, host safety, secret-safe checks, crash recovery, herdr and bitc. | [plugins/agent-practice](plugins/agent-practice/) | Draft, installed |
| **memory-notices** | Claude Code plugin: hooks for the shared memory index at session start and notices when a memory note changed on another machine, plus the `using-memsync` skill. Needs claude-memsync. | [plugins/memory-notices](plugins/memory-notices/) | Draft, installed |
| **statusline-bridge** | Claude Code plugin: a `statusLine` command that chains your statusline unchanged and keeps a local event log of the rate-limit windows (five hour, seven day) Claude Code passes it. Report only; you add it to your settings by hand. | [plugins/statusline-bridge](plugins/statusline-bridge/) | Draft |
| **claude-memsync** | Syncs Claude Code memory across machines through a private git repo. | [Exploded-views/claude-utils](https://github.com/Exploded-views/claude-utils), a fork of [MarimerLLC/claude-utils](https://github.com/MarimerLLC/claude-utils) | v0.3.0-ev.1 (pre-release), pinned |
| **bitc** | Host slot pool runner: queues heavy commands, enforces a memory floor, optional remote providers with a spend cap. | [Exploded-views/bitc](https://github.com/Exploded-views/bitc) | v0.1.4, pinned. On macOS, local pools only. |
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
| [docs/getting-started.md](docs/getting-started.md) | A first crew: your values, the rules fragment, the Orchestrator and a worker. |
| [docs/crewkit.md](docs/crewkit.md) | The `crewkit` command: each verb, what it changes, and the content-free watcher. |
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
