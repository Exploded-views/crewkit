# Installing crewkit

`install.sh` sets up one machine: your user's `~/.claude`, `~/.local/bin`,
`~/.local/share/crewkit` and `~/.config`.
It needs no admin rights and writes no org-managed settings.

## Before you start

- Linux or macOS, on amd64 or arm64. Stock macOS bash (3.2) runs the installer itself, but the
  `crewkit` command needs bash 4.4 or newer first on your `PATH`: the cli step checks that and,
  if it isn't, fails (exit 1) naming `brew install bash` and links nothing.
- Claude Code (`claude`) on your `PATH`.
- A umask of 022 (or stricter) in your shell. `crewkit doctor` warns on a looser one, such as
  0002, which makes new files group- or other-writable; to fix it, put `umask 022` in your shell profile
  (`~/.profile`, `~/.bashrc` or `~/.zshrc`).
- `bash`, `curl`, `tar` and `sha256sum` (or `shasum` on macOS).
- For the crew-orchestrator landers only: bash 4.4 or later (stock macOS bash is 3.2, so on a
  Mac run `brew install bash`), plus `gh`, `git`, `jq` and `flock` (on a Mac, `brew install flock`).
  The installer itself doesn't need them. `crewkit`'s own locks (`ck_lock`) also need `flock`: they
  exit 78 naming it when it is missing.
- For claude-memsync: a private git repo for your memory, and the details its bootstrap asks
  for (see claude-memsync's own docs).

If an AI agent runs the installer for you, its permission check may ask you first or stop
`install.sh`, even the dry run. That is meant to be so: with `--yes` the same script changes your
user's settings and tools. What happens next is your choice, not the agent's: run it yourself in
your own terminal (the lines under [Usage](#usage) that set the inputs and define
`crewkit_install` too), or give the agent leave by changing your settings yourself. An agent that
is stopped should tell you and wait. Nothing on this page is leave for it to run the installer, to
change its own settings or to try another way.

## Inputs

- `CREWKIT_DIR` = `$HOME/<path to your crewkit clone>`: the clone you are installing from,
  under your home directory (written with `$HOME`, because a `~` inside quotes isn't
  expanded).
- `MEMSYNC_HOST` = `<name for this machine>`: the name claude-memsync's bootstrap gives this
  machine.

### Which ref to install

Install from the latest release tag (`git clone --branch <tag>`; the README's quickstart clones
`v0.1.0`) for a set of versions that was released together. Use `main` for changes
not yet in a release, or to contribute. A clone of either works with this installer.

### Already set, for reference (no action needed)

- A dry run is the default: without `--yes`, nothing is changed.
- All seven steps run unless you pass `--only`.
- `BOOTSTRAP_FLAGS` holds the flags for claude-memsync's bootstrap. It starts with
  `--host "$MEMSYNC_HOST"`; add others to it (see claude-memsync's docs), never after a second
  `--`.

## Usage

Set your inputs once, then define the run once, with everything but the flag that differs:

```bash
CREWKIT_DIR="$HOME/<path to your crewkit clone>"
MEMSYNC_HOST="<name for this machine>"
BOOTSTRAP_FLAGS=(--host "$MEMSYNC_HOST")
crewkit_install() { "$CREWKIT_DIR/install.sh" "$@" -- "${BOOTSTRAP_FLAGS[@]}"; }
```

To pass another bootstrap flag, add it to the list before you run, for example
`BOOTSTRAP_FLAGS+=(--role personal-dev)`.

Look at the plan, then run it:

```bash
crewkit_install          # dry run: print what would happen
crewkit_install --yes    # do it, once the plan looks right
```

Flags after `--` go to claude-memsync's bootstrap; the plan shows how many, not their values.
To run one step, add `--only bitc`, `--only gitleaks`, `--only memsync`, `--only herdr`,
`--only rtk`, `--only plugins` or `--only cli` (repeatable), for example
`crewkit_install --yes --only plugins`. The installer exits 0 when everything is done, 1
when a step failed, and 3 when it paused for a human (see [exit-codes.md](exit-codes.md)).

## No silent downgrade

The bitc, gitleaks, claude-memsync, herdr and rtk steps replace a tool only after asking the
installed one its version. They ask the binary at the path they would replace, never the one on
`PATH`:

| Tool | Path under `$HOME` | Command |
|---|---|---|
| bitc | `.local/bin/bitc` | `version --json` (with `"release":true`) |
| gitleaks | `.local/share/crewkit/gitleaks/gitleaks` | `version` |
| claude-memsync | `.local/bin/claude-memsync` | `version` |
| herdr | `.local/bin/herdr` | `--version` |
| rtk | `.local/bin/rtk` | `--version` |

- Nothing there, or a version older than or equal to the pin (by semver precedence): the step
  installs as usual, so a stale record is put right. The exception is an equal version whose
  records match, which is not downloaded again (see
  [A release that is installed already](#a-release-that-is-installed-already)).
- A version newer than the pin: the step fails (exit 1), naming both versions, and changes
  nothing.
- Something there that gives no version (a dangling link, a file that isn't executable, a failing
  command, unexpected output, a bitc without `"release":true`, or no answer within 5 seconds, after
  which the command is killed): the step fails the same way.
- A directory at the path, or a link to one: the step fails with or without `--allow-downgrade`,
  since the new file would land inside it. Move it away, then re-run.

The check comes before that step's download. Steps run in order, so an earlier step may already
have installed its tool when a later one is refused. A dry run makes it too, so it runs the installed tool's
version command, and it exits 1 with the same message when the check fails. `--allow-downgrade`
lets both cases through for the steps being run, printing what is replaced. It does not imply
`--yes`, and `--yes` alone does not let either through.

claude-memsync is checked only when its bootstrap would run (flags after `--`): without flags the
step replaces nothing.

**The time limit.** Only the command the installer started is killed, when it runs past the limit
or when the installer itself is stopped. If the installed tool is a wrapper script, a process the
script started can outlive it.

**herdr.** The fork's binary prints only its base version today, so the step reads the installed
version against one of two things. The base version is the pin's `HERDR_VERSION`, or else the tag
without its pre-release part.

- A version with a pre-release part (`0.9.5-ev.4`) is compared with the tag, as for any other
  tool: a newer build is refused.
- A bare version that equals the base, under a tag with a pre-release part: the build is unknown.
  The step installs, and when the file differs from the download it says that the build number
  cannot be compared, so it might go back a build. A dry run has no download, so it always says so.
  Neither happens when `herdr.sha256` names that file and the pinned archive: the build is then
  known, and the step says it is installed already.
- A bare version that differs from the base is compared with the base: a newer one is refused.
- Under a tag without a pre-release part, a version equal to the tag is simply equal.

So a downgrade between two fork builds that both print the bare base is not seen.

## A release that is installed already

The bitc, gitleaks, herdr and rtk steps download nothing when the pinned release is installed
already. The step says so and counts as already current, in a dry run too. All of these must hold:

- the installed binary gives the pinned version to the same version command as above (herdr:
  `herdr <version>`, as in step 4 below);
- the binary and its record are plain files of yours, not links;
- the record holds the binary's sha256. bitc's record is `~/.local/share/crewkit/bitc.sha256`,
  gitleaks's is `gitleaks.sha256` beside the binary, and herdr and rtk have `herdr.sha256` and
  `rtk.sha256` in `~/.local/share/crewkit/`;
- the pinned archive's sha256 is recorded too, so a newly pinned build that prints the same
  version is installed: after the binary's in `herdr.sha256` and `rtk.sha256`. bitc's and
  gitleaks's records hold one hash only, so each of them has a second file beside it
  (`bitc.pin.sha256` and `gitleaks.pin.sha256`) with one line of both: the binary's sha256, then
  the archive's.

Otherwise the step installs the release, as far as the downgrade check above lets it. A tool
installed before the record of its archive existed is downloaded once more.

With `--yes`, a step that downloads nothing still gives the binary mode 0755 (and bitc's two
records 0644). herdr still runs its integration for each agent CLI on PATH, so one added since gets its
own; the step counts as already current all the same. rtk still runs `rtk init` when its hook or
the `@RTK.md` line is missing, and then counts as installed.

The claude-memsync step is not skipped: its bootstrap writes host config and routes from your
flags.

## What it does

1. **bitc.** Downloads `bitc_<version>_<os>_<arch>.tar.gz` and the release's `checksums.txt`,
   checks the archive's sha256 against the pin and that `checksums.txt` lists the same hash,
   then runs the new binary's `bitc version --json`: it must report the pinned version with
   `"release":true` before it replaces any existing `bitc` in `~/.local/bin`. On macOS, the pinned
   bitc refuses the built-in remote providers (`ssh`, `runpod` and `sprites`, exit 78); only
   exec plugin providers run there, behind `[host] experimental_remote = true`. A pool's
   `memory` floor is also refused there (exit 78).
2. **gitleaks,** for the [push gate](push-gate.md). Downloads
   `gitleaks_<version>_<os>_<x64|arm64>.tar.gz` and the release's
   `gitleaks_<version>_checksums.txt`, checks the archive's sha256 against the pin and that the
   checksums file lists the same hash; `gitleaks version` must print the pinned version. It goes
   in `~/.local/share/crewkit/gitleaks/`, with the binary's own sha256 in `gitleaks.sha256`
   beside it: the gate refuses every push while the binary doesn't match it. Skipped while
   `pins/gitleaks.env` pins no release.
3. **claude-memsync.** Downloads `claude-utils-<tag>-<os>-<arch>.tar.gz` and the release's
   `SHA256SUMS`, checks the archive's sha256 against the pin and that `SHA256SUMS` lists the
   same hash, and unpacks it in a private temp directory. The unpacked `claude-memsync version`
   must print exactly `claude-memsync <pinned tag>`. Then it runs that release's
   `scripts/bootstrap.sh --prebuilt-dir <unpacked dir>` with any flags you passed after `--`.
   The bootstrap installs the binaries under `~/.local/lib/claude-memsync/<version>/`, links
   them into `~/.local/bin`, and writes host config and memory routes. Its exit 3 (paused,
   needs a human) stops the installer with exit 3. The plan shows how many flags you passed,
   not their values, since they can name keys.

   With nothing after `--`, bootstrap would only fail (it needs a host name, the org, a
   recovery recipient and a token source), so the step does everything above except run it:
   it prints `paused: claude-memsync's bootstrap needs flags ...` with the command to finish
   (this installer's own path, as you ran it, then `--yes --only memsync -- <bootstrap flags>`),
   and the other steps still run. The
   installer then exits 3 (paused, needs a human) instead of 0, naming the paused step. The dry
   run shows the note (as "would pause") in its memsync plan. A re-run of a machine whose
   memsync is already set up, without flags, also exits 3 for this reason. Run the finishing command with your flags (see
   claude-memsync's `docs/bootstrap.md`); the steps already done are skipped or re-checked as
   on any re-run.
4. **herdr.** The step names any other `herdr` on your `PATH` (one installed by Homebrew, for
   example) and says which one the command `herdr` runs, or will run once installed. It does not
   run them to learn their version, which is shown only when a Homebrew link gives it, and it
   removes none of them (its older downgrade check still runs whatever `~/.local/bin/herdr` is, a
   link to another copy included). A herdr server that is already running keeps its build until it
   is restarted. Stopping it ends every session in its panes: when you can lose them, run
   `herdr server stop`, then start herdr again. Removing a Homebrew copy is suggested only when
   the pinned build is installed already. The step downloads the Exploded-views fork's release tarball
   `herdr-<tag>-<triple>.tar.gz` (triple `x86_64-unknown-linux-musl`,
   `aarch64-unknown-linux-musl`, `x86_64-apple-darwin` or `aarch64-apple-darwin`) and checks its
   sha256 against the pin. It then fetches the release's `<asset>.sha256` file, which must
   contain the line `<pinned sha256>  <asset>`, or the step stops. Only then is the tarball
   unpacked (links, `..` and absolute paths are refused); it must hold a plain file `herdr`.
   That binary is run before it replaces any existing `herdr` in `~/.local/bin`: the first line
   of `herdr --version` must be exactly `herdr <version>`, where `<version>` is the pin's
   optional `HERDR_VERSION` and otherwise the tag without its `v`. The fork's binary still
   reports its base version (`herdr 0.9.5`), not the tag, so the pin sets `HERDR_VERSION=0.9.5`.
   Upstream prints the same line, so the pinned tarball sha256 is the real identity check, not
   the version line. The fork defers a tagged version line (fork issue 20 is closed); drop
   `HERDR_VERSION` with the first pin whose binary reports its tag.
   Then, for each agent CLI on PATH (`claude`, `codex`, `opencode`, `copilot`, `cursor-agent`,
   `droid`, `qwen`, `kimi`, `pi`), it runs `herdr integration install <agent>` (`cursor` for
   `cursor-agent`). With none of them on PATH it installs herdr only; that is not a failure. An
   agent that is installed but has never been run has no config directory, so herdr refuses its
   integration ("directory not found"); the step prints a note and carries on. Run the agent
   once and re-run `--only herdr`. Any other integration failure fails the step. The claude
   integration adds a hook to `~/.claude/settings.json`, so it gets the same guard as rtk
   (below): your other hooks must survive it or the file is restored and the step fails; this
   needs `jq`.
5. **rtk.** Downloads `rtk-<triple>.tar.gz` (`x86_64-unknown-linux-musl`,
   `aarch64-unknown-linux-gnu`, `x86_64-apple-darwin` or `aarch64-apple-darwin`) and the
   release's `checksums.txt`, checks the hash the way the bitc step does, and requires
   `rtk --version` to print exactly `rtk <pinned version>` before replacing any existing `rtk`.
   Then it runs `rtk init -g --auto-patch`, which registers the `rtk hook claude` PreToolUse hook
   in `~/.claude/settings.json` and adds `@RTK.md` to `~/.claude/CLAUDE.md`. Without
   `--auto-patch` a non-interactive rtk leaves an existing settings.json alone. The step needs
   `jq`: it lists every hook command in settings.json first, and if any is missing afterwards it
   puts the file back and fails (a backup, `settings.json.crewkit-before`, sits next to it only
   while rtk runs). A re-run where the hook and `@RTK.md` are already there does
   not call `rtk init`. The hook runs `rtk` by name, so `~/.local/bin` must be on PATH.
6. **Plugins.** Skipped, with a note, when `claude` isn't on PATH. Otherwise adds this clone as
   the `crewkit` marketplace, installs `crew-nodes`, `agent-practice` and `memory-notices` (the
   marketplace also lists `crew-lanes` and `crew-orchestrator`, previews this installer doesn't
   install), and copies the agent-practice rules fragment to
   `~/.claude/rules/agent-practice.md`. If you edited that file, your copy is saved first as
   `agent-practice.md.bak` (or `.bak.1`, `.bak.2`, … so an earlier backup is never
   overwritten). With `--yes` it first asks Claude Code once what is already added and
   installed (two read-only calls) and skips those, so a re-run installs nothing twice; a
   rules file that is already current is left alone. A dry run makes no Claude Code calls at
   all and lists every step as "skipped if already added or installed".
7. **CLI.** First checks that the first `bash` on `PATH` (the one `crewkit`'s `#!/usr/bin/env
   bash` line runs) is 4.4 or newer, in a dry run too. If it isn't, the step fails (exit 1)
   naming `brew install bash` and links nothing; if a Homebrew bash is 4.4 or newer, the
   message names its directory to put first on `PATH` instead. Then links
   `~/.local/bin/crewkit` to this clone's `bin/crewkit`. A `crewkit` already there that is not
   that link is refused (exit 1) and left alone. The step comes last, so on stock macOS a
   full run that would pause at claude-memsync ends at this failure (exit 1) instead, without
   the closing "paused" summary line.

A tool whose pin file still says `TAG=TODO` is skipped. bitc is pinned at v0.1.8, gitleaks at
v8.30.1, herdr at v0.9.5-ev.3 (the Exploded-views fork), rtk at v1.1.0 and claude-memsync at v0.3.0-ev.1 (a pre-release of the fork its pin's URL names).

### What it refuses

- Downloads over anything but https (`curl --proto =https`).
- An archive whose sha256 doesn't match the pin, before it is unpacked or run, and a
  claude-memsync archive its own `SHA256SUMS` disagrees with.
- A pinned tool with no hash for your OS and architecture, a malformed hash, a non-https URL
  or a tag that isn't `vMAJOR.MINOR.PATCH`, optionally with a pre-release suffix of ASCII
  letters, digits, dots and hyphens (`v0.3.0-ev.1`). Every pin check is ASCII-only, whatever
  your locale.
- Archive members with absolute paths or `..` parts, and anything but plain files and
  directories (links, devices, FIFOs).
- Replacing an installed tool that is newer than its pin, or gives no version, without
  `--allow-downgrade` (see [No silent downgrade](#no-silent-downgrade)).
- A claude-memsync release without `claude-memsync`, `claude-memmerge` and
  `scripts/bootstrap.sh` in its `claude-utils-<tag>-<os>-<arch>/` directory, or whose
  `claude-memsync version` isn't the pinned tag (its bootstrap never runs).
- A herdr or rtk binary whose `--version` isn't exactly the pinned version (see step 4 for
  herdr's `HERDR_VERSION`), a herdr tarball without a plain `herdr` file or whose `.sha256`
  file disagrees with the pin or lacks the asset, an rtk archive its `checksums.txt`
  disagrees with or lacks, and an `rtk init` that drops a hook from your settings.json (the
  file is restored).
- The CLI step when the first `bash` on `PATH` is older than 4.4 (or reports no usable
  version): nothing is linked.

Pin files are read as `KEY=value` lines; they are never sourced, so nothing in them runs.

## Pins

Each file in `pins/` names a download URL, one release tag and one sha256 per supported
target (Linux and macOS, amd64 and arm64):

```text
MEMSYNC_URL=https://github.com/OWNER/claude-utils/releases/download
MEMSYNC_TAG=v0.1.0
MEMSYNC_SHA256_linux_amd64=<64 hex characters>
MEMSYNC_SHA256_linux_arm64=<64 hex characters>
MEMSYNC_SHA256_darwin_amd64=<64 hex characters>
MEMSYNC_SHA256_darwin_arm64=<64 hex characters>
```

A pin file may also carry one optional `<PREFIX>_VERSION=X.Y.Z[-pre]` line (only herdr's is
read): the version the binary prints when that is not the tag. It is blank or absent in an
unpinned file; `tools/lint-skills.py` rejects a malformed or duplicate one.

The installer never fetches "latest", and it refuses an archive whose hash doesn't match the
pin before unpacking or running anything from it. To move to a new release, change the tag and
every hash in one commit. Download each asset and hash it yourself (`shasum -a 256`), then
compare with the release's `SHA256SUMS` or `checksums.txt` (herdr: each asset's own `.sha256` file). An unpinned file
keeps `TAG=TODO` with a blank URL and blank hashes; `tools/lint-skills.py` rejects anything in
between.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Done, or the dry run printed its plan. |
| 1 | A step failed. Nothing after it ran. A failing command never leaks its own exit code. A dry run exits 1 too when an installed tool is newer than its pin or gives no version (without `--allow-downgrade`), and when the cli step finds no bash 4.4. |
| 64 | Usage error (the codes are shared by every crewkit script; see [exit-codes.md](exit-codes.md)). |
| 3 | Paused: claude-memsync's bootstrap needs a human. Do what it says, then re-run. |
| 130 | Interrupted (SIGINT). The work directory is removed first. |
| 143 | Stopped (SIGTERM). The work directory is removed first. |

Every run that gets past its options ends with one closing line: `done: N steps run (GROUPS), exit 0`,
`dry run: N steps planned (GROUPS), nothing changed, exit 0`, `paused: the S step, exit 3`,
`paused: the S step (its bootstrap), exit 3` (bootstrap.sh's own pause), `failed: the S step, exit 1`,
`failed: before any step, exit 1` or `interrupted: the S step (SIGINT|SIGTERM), exit 130|143`. Done
and dry run go to stdout, the others to stderr. Usage errors (64) and `--help` print none.

GROUPS sorts the steps by outcome, in this order, each as `K label: name, name` (names in run
order), joined by a semicolon and a space, with empty groups left out:

- `K installed` (`K to install` in a dry run): the step installed or changed something, or would.
- `K already current`: the step checked and found nothing to do.
- `K skipped`: the step did nothing and said why (an unpinned tool, or no `claude` on PATH for plugins).

For example, `done: 3 steps run (1 installed: plugins; 1 already current: cli; 1 skipped: memsync), exit 0`.
A step that paused (memsync without bootstrap flags) is in no group; the run exits 3 with its
`paused` line instead. bitc, gitleaks, herdr and rtk can be already current (see
[A release that is installed already](#a-release-that-is-installed-already)), as can plugins (the
marketplace, the three plugins and the rules fragment all already present) and cli (the link
already in place). memsync has no such check: it reports installed on every run that runs its
bootstrap. A dry run never reports already current for plugins, since it makes no Claude Code
calls.

A TERM sent to install.sh's process alone takes effect when the command it is running ends (a
download can take minutes); Ctrl-C, or a TERM to its process group (as timeout(1) sends), stops the
running command too, at once.

## Cloud sessions and containers

Don't run `install.sh` there. Commit a `.claude/settings.json` with the hooks you want to the
repo, and have the environment's setup script fetch the same pinned releases (or point
`CLAUDE_CODE_PLUGIN_SEED_DIR` at a prepared plugin directory). Cloud sessions are for
experiments: pull memory only, and give them no private keys.
