# Push gate

`push-gate/push-gate.sh` is a host-wide pre-push hook. It refuses a push whose new commits or
pushed tree hold a term from your private denylist or a secret (gitleaks). It runs for every
repository on the machine through a global `core.hooksPath`, and it fails closed. It can also
refuse a push whose tree has no passing local run ([Local run records](#local-run-records)).

## Install on a node that has nothing else from crewkit

The gate stands alone: it needs bash, git, `curl`, `tar` and `sha256sum` (or `shasum`), on Linux
or macOS, amd64 or arm64. Nothing else from crewkit is installed or run. Run these on the node
itself, as the user who pushes.

INPUTS

- `CREWKIT` = `$HOME/<path for the crewkit clone>`: where to clone crewkit.
- `REPOS` = `$HOME/<directory holding your repositories>`: the gate's `push_gate.root`.
- The private denylist: one case-insensitive extended regex per line, put at
  `~/.config/crewkit/denylist.txt` by the owner (never pasted into a session or a message).

```bash
CREWKIT="$HOME/<path for the crewkit clone>"
REPOS="$HOME/<directory holding your repositories>"
git clone https://github.com/Exploded-views/crewkit.git "$CREWKIT"
"$CREWKIT/push-gate/push-gate.sh" --doctor                 # before: lists what is missing (exit 1)
```

Then, as the owner: put the denylist at `~/.config/crewkit/denylist.txt` (`chmod 600`), and set
the root in `~/.claude/crewkit.md`. If that file already exists, add the key inside its
frontmatter instead:

```bash
mkdir -p ~/.claude && [ ! -e ~/.claude/crewkit.md ] && printf -- '---\npush_gate.root: %s\n---\n' "$REPOS" > ~/.claude/crewkit.md
```

Then install gitleaks and the gate (each command without `--yes` first prints what it will do):

```bash
"$CREWKIT/install.sh" --only gitleaks --yes                # the pinned gitleaks, verified
"$CREWKIT/push-gate/push-gate.sh" install --global-hooks   # dry run
"$CREWKIT/push-gate/push-gate.sh" install --global-hooks --yes
"$CREWKIT/push-gate/push-gate.sh" --doctor                 # after: every line ok, exit 0
```

To keep each repository's own hooks instead, use `install --repo-hooks-only --yes` here, then
`shim <repo> --yes` in each repository that has its own `core.hooksPath` (see below). In that
mode there is no global gate: `--doctor` reports `global-gate ok repo-hooks-only: …`, and
`status --json` says `installed:true`, but a repository with no `core.hooksPath` of its own is
not gated. `shim` refuses such a repository (exit 1, "not gated"), and `--doctor` lists it as a
`repo:… FAIL not gated` line. Gate it by giving it a `core.hooksPath` (for example a hooks
manager) and running `shim` on it, or by switching to `install --global-hooks --yes`. `shim`
only edits a hooks directory the repository's own config sets, or one inside the repository;
under another tool's global `core.hooksPath` (a directory outside the repository) it refuses as
"not gated" and writes nothing.

To move a host from the global gate to per-repository hooks: `git config --global --unset
core.hooksPath`, then `push-gate.sh install --repo-hooks-only --yes`, then `shim` each repository
that has its own `core.hooksPath`. (`--repo-hooks-only` itself never reads or writes the global
setting.)

A `repo:… FAIL` line names a checkout whose `core.hooksPath` isn't the gate; shim it with
`"$CREWKIT/push-gate/push-gate.sh" shim <that repo> --yes`, then run `--doctor` again.

Last, schedule the doctor, so a repository whose hook tool (`husky install`) drops the shim later
is noticed within the hour. Optionally set `push_gate.notify_command` first, for example a
notice command that posts to the owner's phone:

```bash
"$CREWKIT/push-gate/push-gate.sh" schedule          # dry run: prints the unit and the command
"$CREWKIT/push-gate/push-gate.sh" schedule --yes    # macOS: a launch agent; Linux: a user timer
```

`install` copies the gate to `~/.local/share/crewkit/gate/`. With `--global-hooks` it also sets
`git config --global core.hooksPath ~/.local/share/crewkit/gate/push-gate/hooks`.

A global `core.hooksPath` makes git skip every repository's own hooks, so a clone whose pushes
rely on its own reviewed `pre-push` hook is then refused. So `install` refuses (exit 1, nothing
changed, the dry run too) to set it unless you give `--global-hooks` (the changed default; a
re-run when the gate is already the global `core.hooksPath` needs no flag). `--repo-hooks-only`
copies the gate and records it the same way but never reads or writes the global
`core.hooksPath`; gate each repository with `push-gate.sh shim REPO --yes`. The two flags together
are a usage error (exit 64); the flags may come in any order, with `--yes`. `install` changes
nothing and exits 78 while the denylist or the verified gitleaks is missing, and it refuses
(exit 1) to replace a global `core.hooksPath` that isn't its own. Re-run it after updating
crewkit: `--doctor`'s `dispatcher` check fails while the installed copy is older. The new copy
is built beside the old one, then switched in with two renames; a failure between them puts the
old copy back. That matters: git runs no hooks at all from a `core.hooksPath` that doesn't
exist, so a missing gate directory is no gate (`--doctor`'s `global-gate` check fails).

### The exempt file

`~/.config/crewkit/push-gate-exempt` (`push_gate.exempt`) holds extended regexes matched against
the whole push URL: a plain line skips the denylist for matching remotes (gitleaks still runs),
and a `skip-all <regex>` line skips every check. It is a bypass any process running as you can
edit, so anchor each pattern to a host and an owner, in each URL form you push to, for example
`^https://github\.com/client-org/` and `^git@github\.com:client-org/`; an unanchored
`client-org` also matches `https://evil.example/client-org/`. `--doctor` reports it as one
`exempt` line (pattern counts and a fingerprint), and the scheduled doctor notifies when it
changes.

### Vendored public test vectors

A repository that vendors a public conformance suite (published example and test keys, as test
suites hold) trips gitleaks on bytes that are public and were checked against their source. The
owner can pin such a directory so those exact bytes pass, and nothing else does. The allowance is
the owner's alone: `~/.config/crewkit/push-gate-vendored` (`push_gate.vendored`). A file or a list
committed to a repository relaxes nothing, because a repository could then allow itself anything.

**What is relaxed:** for a push URL an entry applies to, and for each new commit, a file that the
directory's `SOURCE` lists, whose bytes in that commit have the listed sha256, has its diff left
out of the text gitleaks reads (both scans and the 20,000-byte line check). A section goes only when
its header is exactly that file's and its `index` line names the matched blob as the new side; the
gate pins git's own diff prefixes (`diff.srcPrefix`, `diff.dstPrefix`, and the options on its `git
log`), so no repository config or environment can relabel another file's header. The `SOURCE` must
be the one the owner pinned, byte for byte (its sha256), and must pass the strict reading below.
The hashes compared are computed in the run itself: a cached value or a verdict exported in the
pusher's environment is dropped first, and a relative `TMPDIR` is made absolute so that no temp file
name can be misread.

**What is not:** the denylist (every term, path and message check) reads those files as for any
others. Files in the directory that `SOURCE` doesn't list, a listed file with a changed byte,
the `SOURCE` file itself, the tags, the commit messages, and every other path are all scanned as
usual. The allowance is decided per commit, not on the final tree: an earlier commit of the push
that held another version of a file is scanned. A `SOURCE` that is missing, is not the pinned
one, or is invalid relaxes nothing in that commit; the push says so
(`vendored: <dir>SOURCE at commit <sha> is not the pinned one; its files are scanned as usual`, or
`... is invalid (<reason>) ...`), once for each directory and `SOURCE`, and that line isn't a
finding by itself. Any git or sha256 failure on this path refuses the push.

**The owner's file.** `#` lines and blank lines are ignored; every other line is
`<dir> <sha256> <url-regex>`: fields split on runs of spaces and tabs, the regex is the rest of the
line (trailing spaces and tabs dropped), an extended regex matched against the whole push URL as
the exempt file's are. `<dir>` is a relative path ending in `/` (no leading `/`, no `//`, no `.` or
`..` component, no whitespace or backslash). `<sha256>` is 64 lowercase hex, the sha256 of that
directory's `SOURCE` file (`sha256sum <dir>SOURCE`). A missing file relaxes nothing. A file that
exists but can't be read, or any invalid line, refuses every push to a gated remote (`gate
error`, naming the line number, never its text), and `--doctor` fails.

**`SOURCE`** (at `<dir>SOURCE` in the commit) is strict: exactly one each of `url=<text>`,
`commit=<text>` and `licence=<text>` (each non-empty); one or more file lines, `<64 lowercase hex>`
then two spaces then a path relative to the directory (no leading `/`, no empty, `.` or `..`
component, no whitespace, not `SOURCE`, no duplicate); empty lines. Any other line, and any
carriage return, makes it invalid.

**Why the pin is owner-held:** the sha256 in the owner's file is what makes a reviewed list of
hashes mean something. The owner reads the suite against its upstream at its pinned commit once,
pins that `SOURCE`, and a later change to the list (a new file, a new hash) is a different `SOURCE`
that relaxes nothing until the owner pins it again. `--doctor` lists each entry, and the scheduled
doctor notifies when the file changes.

## Local run records

The rule: a push that starts CI should already be green here. A record says that a command passed
on a clean copy of one tree. The gate refuses a push to a listed repository when the pushed tree
has no record. It never runs anything from the repository. With no rules file, nothing changes.

Three commands, all of `push-gate.sh`:

- `record full [--part K/N] -- COMMAND [ARG...]` runs `COMMAND` and writes the record when it
  passes. `COMMAND` is the repository's own check.
- `record-status` prints `full yes (command <sum>)` or `full no` for HEAD's tree, then any part
  records and which parts are missing. It exits 0 when the full record is there, else 1.
- `record-check URL REF SHA` is the gate's reader alone, for another push script. It applies the
  rules file and nothing else (no exempt file, no local-path exit). It exits 0 when nothing is
  asked or the record is there, else 1 with the reason on stderr.

### Writing a record

`record` refuses outside a work tree, with no commit, and when git reports a staged, unstaged or
untracked file, whatever `status.showUntrackedFiles` says. It then clones the repository into a
private folder under `TMPDIR` (or `/tmp`). The clone is a full copy that shares no file with yours, so it
takes that much room, and your checkout stays free while the run goes on and
an ignored file cannot make a test pass. The clone gets your `origin` refs, has its push address
switched off and has HEAD checked out detached. Submodules are not filled in: a check that needs them
has to fetch them itself.

`COMMAND` runs in the clone with stdin from `/dev/null`, without git's local variables, `BASH_ENV`
or `ENV`, and in a process group of its own. When it ends, anything it left running in that group
is stopped (TERM, then KILL after 5 seconds). The private folder is then removed.

Two variables are set for it:

- `CREWKIT_RECORD_OUT`: a file outside the clone. The command may write `ran ...` and `left ...`
  lines to it, to say what it ran and what it left out. Each is the word `ran` or `left`, a space, and 1 to 200
  characters of `A-Za-z0-9 ._/@:+,-`, no word starting with `/`, at most 500 lines. With no
  report the record says `ran command ok`. The first line may be `plan <64 hex digits> K/N`: a sum
  of the way the command splits its work, and the part it ran (`1/1` for the whole). A command that ran
  another part than the one asked for is not recorded (see [Parts](#parts)).
- `CREWKIT_RECORD_PART`: `K/N` in a part run, else unset.

No record is written when the command fails, when the run changes the clone (HEAD, the index, a
tracked file or a new untracked file), when the report is bad, or when INT, TERM or HUP comes before
the record is in place. One line
says which. An older record stays. A later pass of another command replaces it.

### The record

`<tree id>.full` in `push_gate.records` (default `~/.local/state/crewkit/gate-records`), mode 0600
in a 0700 folder:

```text
crewkit-record 1
tree <tree id>
kind full
os <uname -s>
command <sha256 of the command's words, each followed by a NUL>
commit <commit id>
ran command ok
end 8
```

The reader takes only a regular file (no link) that you own, at most 64 KiB, whole and exact.
Anything else is no record. The tree is what counts: an amended message or a commit that changes
no file keeps the record. The commit is there for the person who reads it: the one the command ran
on, or the last part.

### Parts

A long check can run in up to 16 parts. `record full --part 2/4 -- COMMAND` writes a part record.
When all four parts of the same tree, command, system and plan are there, the last one writes the
full record and says so (`all 4 parts, one plan ...`). Parts whose reports name different plans never
join: a test could have fallen between them. The message names those made by another plan, and you
run them again. The full record comes with the `ran` and `left` lines in the order of the parts. Parts can run hours apart, in
any order, two at once included, and a part may be run again. The command's words must be the same
for every part, so let it read `CREWKIT_RECORD_PART`.

### The rules file

`~/.config/crewkit/push-gate-records` (`push_gate.record_rules`) is yours. One rule a line:
`<push URL regex> <ref regex> <what>`, where `<what>` is `none`, `full` or `full:<sum>`. The
regexes are extended, matched against the push URL
as git gives it and the full remote ref. `#` lines and blank lines are ignored. The first rule
whose two parts match decides. No file or no match asks for nothing.

```text
# archive branches start no CI
github\.com[:/]([0-9]+/)?owner/repo(\.git)?/?$ ^refs/heads/archive/ none
github\.com[:/]([0-9]+/)?owner/repo(\.git)?/?$ ^refs/             full
```

A push URL no rule matches is asked for nothing, so cover every form you push to. The pattern above
takes ssh with or without a port, https with or without a user name, and an ending `.git` or `/`. Letters
have to match in case. Patterns are matched byte by byte. The part for a port also takes a folder
whose name is a number, as in `git@example.com:22/owner/repo`: such a push is asked for a record too.

`full` takes a record of any command, so a run of `record full -- true` satisfies it. `full:<sum>`
takes only a record whose `command` line holds that sum, 64 lowercase hex: the sha256 of the
command's words, each followed by a NUL. A joined record holds the sum of its parts' command. Run
your check once and copy the sum from `record-status`. A record of another command refuses the
push and says so. The sum covers the words only, not what the files they name hold.

```text
# only the record of this one command counts (copy its sum from record-status)
github\.com[:/]([0-9]+/)?owner/repo(\.git)?/?$ ^refs/ full:<64 hex digits>
```

A file that cannot be read, a line of another shape, a carriage return, a NUL byte, an unknown
kind or an invalid regex refuses every push to a gated remote. The message names the line number,
never its text. `--doctor` has a `records` line, and the scheduled doctor says when the file
changes. `skip-all` remotes and local-path pushes are not asked.

Both settings must be absolute paths (a leading `~/` is fine).

### What it does not do

It catches an honest slip. It does not stop:

- a record written by hand;
- a merge button, or an edit on the website;
- a pull request opened from a branch pushed earlier.

CI tests a change merged with the main branch. The record is for the branch as it is. A record
speaks for the system it was made on (its `os` line): a pass on Linux says nothing about macOS or
bash 3.2, which stay with CI.

## Claude Code: refuse commands that skip the hooks

`push-gate/no-bypass-hook.py` is a Claude Code PreToolUse hook for Bash. It refuses a command that
would skip git's hooks, and with them this gate and the pre-commit scrub:

- `-c core.hooksPath=…`, or `-c include.path=` / `includeIf.*` (a config file that could set it),
  in any form: quoted, joined, `--config-env` and its abbreviations;
- the same keys in `GIT_CONFIG_PARAMETERS` or `GIT_CONFIG_KEY_<n>`;
- `git config <those keys> <value>`, `--unset`, `--unset-all` or `unset` of them, and
  `--remove-section` / `--rename-section` of `core`, `include` or `includeIf` (reading them
  passes: a read flag counts only when every word before it after `config` is a known no-argument
  option written in full, and never after `set`, `add`, `replace-all` (or `--add`, `--replace-all`).
  Any other word before the flag, whether an unknown or abbreviated option, an option taking a
  value such as `--file F`, or a positional, means the flag no longer counts as a read, so a hook
  key with a value after it is refused; a bare hook key with no value after it still passes);
- an alias whose command would be refused here: `-c alias.c='commit -n'`, `--config-env alias.*`,
  `git config alias.c 'commit -n'`, or one in `GIT_CONFIG_PARAMETERS`;
- `--no-verify` and the abbreviations git accepts (`--no-veri`), and `-n` among `git commit`'s
  short flags;
- `GIT_CONFIG_GLOBAL`, `GIT_CONFIG_SYSTEM`, `GIT_CONFIG`, `GIT_CONFIG_NOSYSTEM`, `HOME`,
  `XDG_CONFIG_HOME` or pre-commit's `SKIP` set for a command that runs git, and `env -i` or
  `env -u <one of them>` in front of git (`HOME=/tmp ls` passes);
- `git commit-tree`, `git send-pack` and `git http-push`, which commit or push with no hooks;
- a write (`>`, `>>`, `tee`, `sed -i`, `perl -i`) to `.gitconfig`, `.git/config`, `git/config` or
  `config.worktree` in a command that mentions `hooksPath` or `[include`;
- any of these inside `$(…)`, backticks, a subshell, or a word that is a command of its own
  (`bash -c "…"`, `ssh host '…'`), up to three levels deep; deeper nesting is refused;
- a command it can't parse (unbalanced quotes): refused, not guessed at.

It says why, and that only the owner may bypass. It reads the command the way bash does: a
backslash-newline joins the lines, a `#` that starts a word starts a comment, and `$'…'` is
decoded. A heredoc's body is checked as a command of its own (`bash <<'X'`, `ssh host <<'X'`,
`cat <<'X' | sh`), except a message's. So a commit message that mentions `--no-verify`, in `-m`,
`-am`, `--message=`, `-F` or the usual `-m "$(cat <<'EOF' … EOF)"` (or `-F - <<'EOF'`), passes, as
does a `gh` `--body`, `--title`, `-b` or `-t`; only when `git commit`, `tag`, `notes` or `merge`,
or `gh`, is the command itself (an argument of `bash -c`, `ssh`, `eval` or `xargs` is a command
whatever flag comes before it), and with no other `$(` before the heredoc. A variable set on a
heredoc's line (`HOME=/tmp bash <<'X'`) counts for its body. A word inside the command that can't
be parsed is refused if it holds a shell metacharacter and could run git: it names git (quotes and
backslashes taken out) or holds `$`, a backquote, a glob (`? * [ ]`) or a brace, which could build the name
(`bash -c "$G commit $F -m it's (x)"` is refused; to run such a command, put it in a script file).
Otherwise, like a heredoc body that can't be parsed (prose: `echo "don't (x)"`), it is searched as
plain text, without its quotes and backslashes, for these forms. `-n` counts only in `git commit`'s own flags:
`git push -n` (`--dry-run`), `git log --grep commit -n 5` and `grep commit f -n` pass, and a
redirection (`git config core.hooksPath 2>/dev/null`) is not a value. It runs beside other Bash
hooks, such as rtk's.

It is a guard against habit, not a sandbox; the push gate is what enforces. Out of its scope:

- a flag or key hidden in a variable (`$X`), a script, a Makefile, or any other program that runs
  git for it;
- a variable set for later commands (`export HOME=/tmp; git push`, or the assignment form `HOME=/tmp; git push`), or `unset HOME`;
- a shell function or alias that runs git (`git() { command git "$@" --no-verify; }`), defined before the command;
- an alias already in a config file (`git ci -n`, where `ci` is `commit`), and `hub` or other
  git wrappers;
- a config file replaced, copied, moved or deleted (`cp`, `mv`, `ln`, `rm`), edited in an editor
  (`git config --edit`), or written by any means but those above; a write whose content it can't
  see (a variable, a file);
- `git update-ref` and other plumbing that moves a ref to a commit made elsewhere, and
  `git push` through another tool's transport.

Install it (owner step) from the gate's installed copy, after `install --global-hooks --yes` (or `--repo-hooks-only`), so the path stays
the same when crewkit updates:

```bash
python3 ~/.local/share/crewkit/gate/push-gate/no-bypass-hook.py --install          # dry run
python3 ~/.local/share/crewkit/gate/push-gate/no-bypass-hook.py --install --yes    # backup first
```

## Claude Code: refuse recursive deletes

`push-gate/rm-guard-hook.py` is a Claude Code PreToolUse hook for Bash. The crew rule is "archive,
never delete"; the hook refuses a command that deletes recursively and says how to move the path
aside instead (`mv -n PATH "$ARCHIVE/$(date -u +%Y%m%dT%H%M%SZ)-NAME"`). It refuses, looking at command
words only:

- `rm` with `-r`, `-R` or `--recursive` among its options: any short cluster (`-rf`, `-fR`,
  `-rfv`), `--recursive` and the abbreviations GNU rm accepts (`--rec`, `--r`), also after the
  paths (`rm x -r`). After `--` every word is a path, so `rm -- -r` passes;
- the same behind `sudo` (also its clusters, `-iu root`), `env` (and `VAR=x` prefixes), `command`,
  `nice`, `nohup`, `time`, `timeout`, `exec`, `chronic`, `unbuffer`, `fakeroot`, `flock` (after its
  lock file, or in its `-c` string), `watch`, `parallel` (with no command its `:::` arguments are the commands), `xargs` (with `-0`, `-I{}`,
  `-n1` and the like), and `find ... -exec` / `-execdir` / `-ok` / `-okdir rm -r ... {} +` or `\;`;
- `find ... -delete`;
- a path-qualified or escaped rm: `/bin/rm -rf`, `\rm -rf`, `"rm" -rf`;
- `git clean` with `-d` among its short options in any cluster (`-fd`, `-fdx`, `-xdf`), also behind
  `git -C dir` or `git -c k=v`, unless `-n` or `--dry-run` is present (`git clean -n -d` passes,
  and so does `git clean -fx`);
- any of these inside `bash -c` (also `-c --` and `-lc`), `sh -c`, `eval`, `ssh host '...'` (ssh
  options and `--` after the host are skipped), `$(...)`, backticks, subshells, pipelines,
  `&&` / `||` / `;` lists and `function f { ...; }`, up to three levels deep (deeper is refused).

It reads the command the way the no-bypass hook does (the reading code is copied from it): a
backslash-newline joins lines, a `#` that starts a word starts a comment, `$'...'` is decoded.
A heredoc's body is a command only when the heredoc feeds something that runs it: its own command
is a shell, `ssh`, `eval`, `source` or `.` (behind `sudo`, `flock`, `watch`, `parallel` and the
like), or its pipeline ends in one (`cat <<'X' | bash`, also through `|&` and after a `{ ...; }` or
`( ... )` group that holds it), or it is the string of one (`bash -c "$(cat <<'X'`). With several
heredocs on a line each is matched to its own command. `xargs` counts only when it runs a shell
(`xargs sh -c <<'X'`); its command words are read, so `xargs rm -rf <<'X'` is refused and
`xargs echo <<'X'` passes. A heredoc on a group (`( bash ) <<'X'`) is read as the group's commands. Any other body is
data: `cat > f.sh <<'X'`, `tee f <<'X'` and a commit message pass, even with `rm -rf` in them. An
unquoted heredoc's `$(...)` and backticks are expanded by the shell, so those are still read as
commands. Text that only mentions the forms passes: `grep "rm -rf" file`, `echo 'rm -r x'`, `git commit -m "rm -rf old dir"`, a `gh` body, a
heredoc commit message. A command that can't be parsed, or hook input that can't be read, is
refused; so is any error in the hook. Exit 0 = allowed, 2 = refused with the reason on stderr.

It is a guard against habit, not against a determined actor. Out of its scope: a variable that
hides the flag or the name (`$F`), a script file that deletes, python `shutil.rmtree` or
`os.removedirs`, perl or ruby deletes, an alias or function defined elsewhere, text piped into a
shell (`echo 'rm -rf x' | bash`), a heredoc into a loop body (`while read l; do bash; done <<'X'`), a heredoc fed to python, perl or another interpreter, `git rm -r`
and `rmdir`.

Install it (owner step), same as the no-bypass hook:

```bash
python3 ~/.local/share/crewkit/gate/push-gate/rm-guard-hook.py --install          # dry run
python3 ~/.local/share/crewkit/gate/push-gate/rm-guard-hook.py --install --yes    # backup first (SETTINGS.bak-rm-guard)
```

`--install` leaves a settings file whose `hooks.PreToolUse` is not a list unchanged (exit 1), and
quotes the hook's path in the installed command. The no-bypass hook's `--install` does neither.

## Claude Code: refuse overwriting uncommitted edits

`push-gate/dirty-guard-hook.py` is a Claude Code PreToolUse hook for Bash. The slip it exists for: a
rule is removed to see its test fail, then undone with `git checkout FILE`, which takes every other
uncommitted edit in the file with it. The hook asks git what is uncommitted before the command runs,
and refuses:

- `git checkout [--] PATH`, `git restore PATH`, `git restore --source=X PATH`, `checkout -p` and
  `restore -p`, when a named path (or, with `-p` and no path, the tree) has an unstaged edit;
- `git checkout X -- PATH`, `git checkout COMMIT PATH` and `git restore -S -W PATH`, when a named path
  has an unstaged or a staged edit;
- `git reset --hard`, `git checkout -f`, `git switch -f` and `git switch --discard-changes`, when any
  tracked file has an unstaged or a staged edit. A single word after `checkout -f` is always taken for a
  branch, as only the remote may know it; for a file, write `git checkout -f -- FILE`.

It reads shortened long options and short clusters as git does, and finds the command where the
rm-guard hook would: behind `sudo`, `env`, `xargs`, `find -exec`, `bash -c`, `eval`, `$(...)`,
backticks, a heredoc or a here-string fed to a shell, and the like. The folder is the hook input's
`cwd`, then each `cd` in the command, then `git -C` and `env -C`. A `cd` to a folder that does not
exist counts only as far as `&&` carries it: in `cd typo; git reset --hard` the starting folder is
judged. A `cd` in a list of plain commands sent to the background (`cd srv && server &`) moves nothing
after it. A staged edit that `git reset` or `git restore --staged` unstages earlier in the command
(`git reset f && git checkout -- f`) counts as unstaged. A wildcard (`*`, `?`, `[ab]`) is read as git's
pattern and as the shell's, so `git checkout -- packages/*/src` covers the files in those folders.

What passes: `git restore --staged`, a switch that is not forced, a file that was only deleted,
`checkout --ours` or `--theirs` on a file still in conflict, a command with none of the four
subcommands (no git call is made), text that only mentions the forms, and `git clone U d && cd d &&
git checkout -- f`.

When it can't tell, it refuses:

- the folder is known but the paths are not (`$X`, a backtick, `{a,b}`, `--pathspec-from-file`,
  paths from `xargs` or `find -exec`): the whole tree must be clean;
- the folder is unknown (`cd "$D"`, `cd -`, `pushd`, a second `cd` after one that may fail, no `cwd`);
- the command sets a `GIT_*` variable (but for harmless ones such as `GIT_PAGER`), `--git-dir`, `--work-tree` or `core.worktree`, or the session
  has `GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE`, `GIT_COMMON_DIR` or `core.worktree` set;
- there is no repository, git fails, or it takes more than 3 seconds a call or 10 in all;
- the command names git and can't be parsed, the hook input can't be read, or the hook itself fails.

The refusal names the edited files, and says to commit first, or to test a removed rule on a copy, or
to put edits away with `git stash push -m WHY -- PATH`. Exit 0 = allowed, 2 = refused with the reason
on stderr. git is asked with the index write, lazy fetch, fsmonitor and every filter switched off, so
asking runs no program from the repository and writes nothing.

It is a guard against habit, not against a determined actor. Out of its scope: untracked files that
`checkout X -- PATH` or `reset --hard X` overwrites; edits made earlier in the same command; git
aliases; `ssh host '...'`; script files; `reset --merge`, `stash drop`, `clean`, `checkout-index`,
`read-tree`; `--recurse-submodules`; a variable that hides the command; a conflict half solved by
hand and dropped with `--ours` or `--theirs`; files marked assume-unchanged or skip-worktree;
`trap '...'`; a `cd` inside a piped `{ }` group; a `cd` to a folder that exists but is never reached
(`test -f x && cd d`, or in an `if` that is not taken), which is followed as if it ran, as is a `cd` in a
function's body; a `cd` in a background list that ends in a loop, an `if` or a `case`, and one after a
`case` inside a `( )`; a staged edit unstaged by other means (`git stash pop`, `read-tree`) or inside a
`$(...)`; a wildcard with a class (`[[:alpha:]]`); `! cd DIR && git ...`.

Install it (owner step):

```bash
python3 ~/.local/share/crewkit/gate/push-gate/dirty-guard-hook.py --install          # dry run
python3 ~/.local/share/crewkit/gate/push-gate/dirty-guard-hook.py --install --yes    # backup first (SETTINGS.bak-dirty-guard)
```

The settings file keeps its mode, a linked one stays a link, and a new one is made readable by its owner only.

## Claude Code: refuse GitHub writes outside the org

`push-gate/gh-target-hook.py` is a Claude Code PreToolUse hook for Bash. It refuses a `gh` write
whose target repo is not owned by `Exploded-views` (compared without regard to case). The slip it
exists for: in a fork's worktree, `gh pr create` or `gh issue create` with no `--repo` and no
`gh repo set-default` picks the fork's parent, and the text lands upstream.

**Threat model.** The guard stops accidental slips: `gh` falling back to the upstream parent of a
fork, or a write that names a repo outside the org. It does not stop deliberate obfuscation (`g""h`,
`{gh,}`, `${IFS}`, gh aliases, a quoted `GH_REPO` name). The backstop against a determined actor is
token scope. Some forms are left alone by kind:
nested quoting, names built by the shell, and `gh project item-edit`, which has no owner flag.

**Crew-wide rule: every `gh` write carries an explicit in-org target.** The hook resolves nothing by
default: not `gh repo set-default`, not a remote URL, not `cd`, not `GIT_DIR`, not `GH_REPO`. Add
`-R Exploded-views/<repo>` to every `gh pr`, `gh issue`, `gh release`, `gh label`, `gh run rerun` and so
on that writes. A write with no explicit target is refused with exactly:
`gh write needs an explicit target: add -R Exploded-views/<repo>`. Reads (`gh pr view|list|checks|diff|
status`, `gh run list|view|watch`, `gh api` GET, `gh issue view|list`, `gh repo view`, `gh auth status`,
`gh --version`) need no `-R`, in a fork or outside any repo.

- It fails closed. Every `gh` word anywhere in the command starts a `gh` invocation: also inside
  quotes, `$(…)`, backticks, `bash -c`, `eval`, `xargs`, `timeout`, `nice`, and after `do`, `then`,
  `{`, `!`, `(`, `;`, `&&`, `||` and `|`. Its arguments are the words after it up to the next
  separator. So `echo gh pr create -R x/y` and a commit message that says `gh pr create` are refused
  too: a mention reads as a run. Every word ending in `post-public.sh` (run as `bash post-public.sh`
  too) starts one whose `gh` arguments follow its first `--`. A heredoc body is data only when the
  command that receives it is a known data sink (`cat`, `tee`, `git`, `gh`, `grep`, `wc`, `jq`, `head`,
  `tail`, `sort`, `tr`, `diff`, `base64`: the `HEREDOC_DATA_SINKS` set in the hook), no shell is on
  the line (`cat <<EOF | sh` is read) and every other stage on the line is a data sink too: the command
  after each `|`, `|&` and process substitution `>(` or `<(` (`cat <<EOF | tee f` and `| grep x` are
  data; `cat <<'EOF' | ssh host` and `| python3` are read; `||` is not a pipe). `git` and `gh` are
  sinks only when the line holds no `alias` word and no `-c` word (`git -c alias.x=… x <<EOF` runs a
  configured command). A body that goes to anything else (`bash`, `ssh host`, `ksh`,
  `python3 -`, `echo`, an unknown command) is read as commands. So is a body when a `<<` is unclear (in
  quotes, a shift in `$(( ))`, no end line, a delimiter that isn't a plain word, optionally quoted, or
  a `$'...'` earlier in the command) or when the text before its opener leaves a single or double quote
  open (`git commit -m "fix`, then a `cat <<EOF` line inside that message). A `$(` inside double quotes
  opens a command, so a `"` in it doesn't close the outer quote: the usual `git commit -m "$(cat <<'EOF'
  … EOF)" && gh pr create … --body "$(cat <<'EOF' … EOF)"` keeps both bodies as data. The
  end line must match exactly (`<<-` strips leading tabs only). A `<<` in a comment (`# <<EOF`) or
  after a backslash (`\<<EOF`) isn't a heredoc, so the lines after it are read. `$'...'` and `$"..."` are read as
  bash reads them, so `$'gh'` is `gh`.
- A command the hook cannot read (a backtick or a substitution never closed, nesting too deep) gets a
  second look. This comes up with a quoted `python3` heredoc, whose body is read as shell
  text when it holds two or more backticks or odd quoting. The command passes only if all of these hold:
  it has a quoted `python3` or `python` heredoc with its end line (opener line with no trailing
  backslash and no open quote, and no heredoc with a missing end line); the whole command, bodies
  included, has no trace of `gh`; and the command without those python bodies is read and passes the
  usual check, with the unknown-word rule off. A trace is: `gh` with no letter or digit beside it; a
  lone `g` and a lone `h` anywhere; `post-public`, even in pieces (every character but letters and
  digits is deleted first); or a gh group word with one of its writes anywhere later in the text,
  however far away (for `api`, a write method or a write flag). Group words are also read with quotes,
  backslashes and backticks deleted, and again with dollar signs deleted too. Case is ignored, and
  each test also runs on copies with string escapes read (`\n`, `\x67`, `\147`, `\u0067`, `\u67`).
  So a plain edit whose text happens to hold such words in that order is still refused; put it in a
  script file. A refusal for a `gh` write is never looked at again. An error in the second look, or one
  over 2 seconds, keeps the first refusal. When the second look says no and there is no trace of `gh`,
  the message says to put the script in a file and run it from there. **What is given up:** in a python
  body that the hook cannot read, a `gh` call whose name or write word does not stand in the text as such
  is no longer refused. Most of these pass already when the hook can read the body. This guard stops
  slips; it does not stop hiding on purpose.
- Text that names a `gh` write with no target, or a target outside the org, is still refused wherever
  it appears (`echo`, `printf`, a commit message, `grep`). A command the hook refuses goes to the
  owner; the file route (write the text with a file tool, append the file) is only for a command
  the owner named.
- An unknown word after `gh` is not a gh call. `gh` followed by a first word (after any leading `-R`
  flags) that is no gh group, no configured gh alias and no installed gh extension is not a write (gh
  rejects it), but only when the whole gh segment is plain: every word a literal of letters,
  digits and `. _ - / = : ,` or a quoted string with no `$` or backtick, and no redirect (`>|`, `>&WORD`
  and `<&WORD` included), glob, brace, tilde or `$` anywhere in the segment. Any other segment gets the old
  check, unchanged. So `gh target hook` in prose passes. Known false refusals this brings back: prose where
  `gh` is followed by a word in a segment with a glob, a redirect or a `$` (a grep pattern such as
  `gh [A-Za-z-]+`, `gh <word>,` in prose, gh text in an HTML heredoc body among `(`, `<` and `>`, and
  an in-org issue create whose body prose trips the same rule). A descriptor dup (`2>&1`, `>&2`) is a redirect
  too. A quoted or escaped group word with a blank (`gh "p r" create`, `gh pr\ create`) counts as a plain
  unknown word, which gh rejects; a quoted word with a glob, brace, `~` or backslash in it is not plain.
  The loosening applies only to the bare command word `gh`; a path-qualified gh (`/tmp/x/gh`, `./gh`) gets
  the old check. A config name (`GH_CONFIG_DIR`, `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `HOME`) hidden by quotes,
  a backslash or a `$`-quote (`G'H'_CONFIG_DIR`, `XDG_DATA_HO\ME`, `HO$'M'E`) turns it off too; a name built by
  expansion is not seen (a parser differential, out of scope as in the threat model). A command that changes
  `PATH` (an assignment, `+=`, `env PATH=`, `export` or `declare` of it) or defines an alias or function named
  `gh` turns it off for the whole command: it may point `gh` at another program.
  Aliases are read from `config.yml` in
  `$GH_CONFIG_DIR`, else `$XDG_CONFIG_HOME/gh`, else `~/.config/gh`; extensions from
  `$XDG_DATA_HOME/gh/extensions`, else `~/.local/share/gh/extensions`. A config that can't be read,
  or an `aliases:` block that can't be parsed (flow style), fails closed: every such word is then
  checked as before. Only aliases and extensions the hook can read are checked this way: an alias
  defined anywhere it does not read passes unchecked. A command that sets gh's config or data dir (`GH_CONFIG_DIR`,
  `XDG_CONFIG_HOME`, `XDG_DATA_HOME`), sets `HOME`, writes `config.yml`, sets an alias or installs an
  extension gets the old check for every unknown word. A program copied into gh's extensions dir and
  then run is not seen (as any program that runs gh is not seen). A `config.yml` that names `aliases`
  anywhere but one plain top-level `aliases:` line, or any top-level key that is not a plain name, or an
  indented document, fails closed. A command that mentions gh's config or data path (`.config/gh`,
  `share/gh`, or a path ending in `.config` or `.local/share`; `/./` and runs of `/` are collapsed first) anywhere except as a plain argument of a bare-name reader (no path: `ls`, `cat`, `grep` ...) gets the old check for every unknown word;
  in a reader only a redirect target counts. Residual: a write to gh's config or data dir through a glob
  in the directory part, a variable path, or a `cd` into the dir followed by a relative write is
  not seen (`>|` is no longer a residual: it makes a segment not plain) (obfuscation, out of scope as in the threat model). This guard reads shell and YAML the way a
  habit-level check can; a command crafted to parse differently for the hook than for bash or gh (a
  parser differential) is out of scope, as in the threat model. A word that is one of gh's own
  top-level commands, built-in aliases or help topics (the list pinned to gh 2.103.0, from `gh help`
  and each command's ALIASES) is never an unknown word: one that is no gh group gets the old check
  (refused for want of a target unless it is a read). The rule applies only when the first `gh` on
  `PATH` reports a version of 2.103.0 or older; with a newer gh, an unreadable version or no gh,
  unknown words are checked as writes again until the list is updated (false refusals return, nothing
  slips through).
- A backtick that is never closed inside a quoted word the hook reads again as a command line (a
  `grep` pattern or a `bash -c` string that ends in a lone backtick) is read as a blank, and the text around
  it is still checked: bash would reject that line. At the top level of the command it is still
  refused (`a backtick is never closed`). Known false refusal: a `$(` never closed inside a quoted word
  that the hook reads again as a command line (a quoted word holding `gh` or `$(`) is refused, so
  `echo '$('` or a single-quoted regex holding `\$\(` and `gh` is refused.
- Everything is a write unless it is a known read. The reads are an allowlist of
  (group, subcommand): `pr` view, list, status, diff, checks, checkout; `issue` view, list, status;
  `release` view, list, download; `label` list; `repo` view, list, clone, set-default, gitignore,
  license, read-dir, read-file; `run` list, view, watch, download; `workflow` list, view; `secret` list; `variable`
  list, get; `cache` list; `ruleset` list, view, check; `gist` list, view, clone; `auth`,
  `config get|list`, `alias list`, `extension list|search|browse`, `ssh-key list`, `gpg-key list`,
  `org list`, `attestation`; `search`, `browse`, `status`, `completion`, `help`, `version`;
  `--version`, `--help`, `-h`; and `--help`/`-h` on any command. Everything else gets the target
  check: `run rerun|cancel|delete`, `workflow run|enable|disable`, `secret set|delete`,
  `variable set|delete`, `cache delete`, `pr update-branch|lock|unlock|revert`, `release
  delete-asset`, `repo create|sync|fork|deploy-key|autolink`, `issue transfer|develop`, and any
  command the hook doesn't know.
- The target of a write. Each of these must be owned by `Exploded-views` (compared without regard
  to case): every `-R`/`--repo` value (`-RX`, `-R=X`, `--repo=X`, also before the group, as in
  `gh -R x/y pr create`; a `HOST/OWNER/NAME` value uses `OWNER`); `--org`, and `-o`, which is `--org`
  for `gh secret` and `gh variable` (a non-org value is refused even beside an in-org `-R`, since gh
  then writes the org's secret and ignores `-R`; `-o` in other groups is not read); the selector, which is the
  word right after the subcommand when it is a `https://HOST/OWNER/…` URL (`pr`, `issue`, `release`,
  `repo`; the scheme in any case), or the repo positional of a `gh repo` write; `--owner` for
  `gh project`; `repos/OWNER/` in a `gh api` path; and every other URL word, and for `gh repo` and
  `issue transfer` every other `OWNER/NAME` word (the second repos: the destination of `gh issue
  transfer`, `--branch-repo` of `gh issue develop`). A URL that is a flag value
  (`gh pr comment --body URL 12`) or a later word never counts as the selector. A URL in a `-b` or
  `--body` value, or any other extra word, is an extra target that must pass too and is never the
  target. A repeated flag is checked at every value, and a flag value that looks like `-R` is checked
  too (it can refuse a command gh would allow; it never lets one through). A target value (`-R`/
  `--repo`, `--org`, `-o` for secret and variable, a URL selector) is read up to its first `<` or `>`,
  the text a shell passes gh (the rest is a redirect), and that text is what is judged:
  `-R upstream-org/herdr>out.txt` is refused as `upstream-org`, `-R Exploded-views/herdr>out.txt`
  passes. A value that starts with `<` or `>` is refused, "a target value starts with a redirect", and so
  is one that holds a `/` after its first `<` or `>`, "a target value holds a redirect"
  (`-R owner/bitc>/tmp/Exploded-views/bitc` would otherwise read as the owner `Exploded-views`). A
  `gh repo` positional that holds one is no `OWNER/NAME` word, so it is no target. Residual: text that
  names an in-org placeholder such as `-R Exploded-views/<repo>` passes everywhere, a real command
  written that way too, which the shell or gh then rejects; it never writes outside the org.
- One `gh api graphql` mutation is allowed, with no `--hostname` or
  `--hostname github.com`, and the command must not name `GH_HOST` at all, `GH_HOST=github.com` included (names hidden by quotes, backslashes or `$` are counted; a `GH_HOST` exported earlier in the shell is not seen, nor one built by expansion such as `GH_HOS${x}T`, a parser differential out of scope as in the threat model): adding an item to the one
  GitHub project that [the board file](#the-board-file-and-the-ledger-file) names. The query is one `addProjectV2ItemById`
  (no alias, no second field or operation, selection `item { id }`, optional `ID!` variables), the project
  is that id as a literal or a variable whose own `-f`/`-F` field is that id, the `contentId` is a
  string or a variable (its field may be read at run time: it is the issue's node id), the method is POST
  or none, and there is no other field. Anything else about a mutation is refused as before.
- A `(` or `)` inside quotes (or after a backslash) in a `$(...)` body is read as text, so
  `H=$(gh api ... --jq '[.a,(.b//"")]')` is read to its real closing `)`.
- `gh repo fork` writes outside the org unless `--org Exploded-views` is given (the fork would land in
  the personal account), so it is refused without `--org`: `gh repo fork needs --org Exploded-views`.
  For the `gh repo` commands that take a positional repo (`create`, `edit`, `delete`, `archive`,
  `unarchive`, `fork`, `sync`), a write with no target gets `gh write needs an explicit target: name
  the repo, as in gh repo <subcommand> Exploded-views/<repo>`, since they take no `-R`. Every other
  group, and `gh repo deploy-key`, `autolink` and `rename`, keep the `-R` text.
- With no such target the write is refused (the exact text above). Nothing else supplies one: a
  `gh repo set-default` in git config, a remote URL, a `cd` or `pushd`, `GIT_DIR`, `GIT_WORK_TREE`,
  `GIT_CONFIG*`, `GH_REPO` in the hook's environment or in the command, a default changed earlier in
  the same line, a value read at run time (`xargs`, `$PR`, a `-R` with no value). `-R` does not
  override a PR or issue URL held in a variable (gh takes the URL's repo), so `gh pr comment "$PR_URL"
  -R Exploded-views/herdr -b x` is read as an in-org write and the hook can't see where it lands: such
  a value is read at run time, like the others. Name the URL, or the number with `-R`.
- `GH_REPO` is never a target. Every assignment anywhere in the command is read: one set outside
  the org, or one that isn't a literal (it holds `$` or a backtick, or isn't one word), refuses
  every `gh` write in the command, `-R` or not.
- Short flag clusters are expanded before the words are read: `-dR X` is `-d -R X`, `-iX DELETE` is
  `-i -X DELETE`, `-if body=x` is `-i -f body=x`. A cluster with a letter the hook doesn't know
  refuses a write (and any `gh api` call), and so does any cluster with `R` after its first letter
  (`-dR X`, `-fR X`, `-tR`): `-f` is a switch for `pr create`, so `-fR` is `-f -R` and the last `-R`
  wins. There is no per-command flag table; it fails closed. Write `-R Exploded-views/<repo>` as its
  own word, or `-RExploded-views/<repo>`.
- Subcommand aliases are normalised before every check (gh 2.103.0, from each subcommand's own
  `--help`): `new` is `create`, `ls` is `list`, `co` is `checkout`, `remove` is `delete` (`extension
  uninstall` is `extension remove`). So `gh pr ls`, `gh issue ls` and `gh pr co 1` are reads, and
  `gh pr new`, `gh repo new` and `gh secret remove` are writes, also behind a substitution.
- A bare `OWNER/NAME` word (or URL) is the target of a `gh repo` command only for `create`, `edit`,
  `delete`, `archive`, `unarchive`, `fork`, `sync`, `rename` and `view`/`clone` (reads). For
  `deploy-key`, `autolink` and the rest, gh falls back to the default, so a write needs `-R`.
  `gh repo set-default` only writes local git config and is a read.
- A backtick substitution inside double quotes (``"`which gh`" pr create ...``) is a substitution word
  like an unquoted one. ``git commit -m "fix `foo` thing"`` and ``echo "`date`"`` pass. A quoted
  word whose text holds a backtick or `$(` is read as a command line of its own, as one holding `gh`
  is, so ``bash -c "`which gh` pr create -R x/y"`` and the single-quoted form are refused. A commit
  message that puts a backtick word before a real `gh` subcommand (``"fix `x` issue create"``) is
  refused too: fail closed. Prose that isn't a `gh` subcommand (``"fix `x` issue handling"``,
  ``"docs: `gh` pr notes"``) passes: after a substitution only a real subcommand of the group,
  from a table in the hook, that isn't a read counts as a write. A plain `gh pr handling` still
  fails closed.
- A word, in any position, that is a `$(...)` or backtick substitution or holds `$` (`$GH`,
  `"$(command -v gh)"`, as in `sudo -u x $(which gh) pr create`, `timeout 5 ...`, `xargs ...`) may be
  `gh`, and the hook keeps no list of wrappers to tell. It is refused, in-org `-R` or not, when the
  words after it look like a `gh` write: the first is a `gh` group (`pr`, `issue`, `release`, `label`,
  `repo`, `api`, `project`, `run`, `workflow`, `secret`, `variable`, and so on) and (group,
  subcommand) isn't a known read, or the group is `api` with a method or a field. A read through it
  (`$(which gh) pr view 1`) and anything that isn't a `gh` group (`$(which python3) -V`) pass. A
  command word that ends in a literal `/NAME` where NAME isn't `gh` is plainly not `gh` and passes
  (`$HOME/bin/tool`, `"$(git rev-parse --show-toplevel)"/tools/x.sh`); `$(which gh)/../gh` is `gh`.
  The hook can't tell `echo` from a wrapper, so `echo $(date) pr create` is refused too (fail
  closed); `echo $(date) now` passes.
- Accepted cost: a `gh` word anywhere reads as a run, so `git commit -m "... gh pr create ..."` is
  refused. Workaround: write the message to a file and commit with `git commit -F msg.txt`.
- Known false refusals (each is in-org or harmless, and left as it is): `gh repo delete --yes
  Exploded-views/bitc` (a positional after a flag isn't chosen; put the repo first), `gh repo fork
  upstream-org/herdr --org Exploded-views` (the source is judged as a target), `gh repo sync
  Exploded-views/herdr --source upstream-org/herdr`, `gh codespace list` (codespace has no reads entry),
  `gh release verify v1`, `gh api graphql -f o=$OWNER` (a variable field value), a multi-line graphql read written as
  `-f query="$(cat <<'EOF' … EOF)"` and a `-f o="$(gh repo view --json owner -q .owner.login)"` value
  (both are read at run time; the workaround is a multi-line single-quoted `-f query='…'`), a heredoc
  to a command that isn't a data sink (`echo x <<EOF`), whose body is read as commands, and a `gh alias
  list <<EOF` (the word `alias` on the line makes `gh` no sink).
- `gh api`: a write is `-X`/`--method` POST, PATCH, PUT or DELETE (`-X=POST` too; any of a repeated
  flag), or no method with any `-f`/`-F`/`--field`/`--raw-field`/`--input`. Its owner is the one in the
  path `repos/OWNER/…` (a `{owner}` placeholder names none); a write to a path with no owner is
  refused. An explicit GET is a read. `gh api graphql` is refused if a field holds a mutation or a
  subscription (the word at the start of the query or after a `}`, past blanks, commas and a byte
  order mark, with strings and comments taken out first; a query that only mentions the word passes), if a
  field is read from a file (`-F query=@file`), or with `--input`, or if a field's value (after the `=`
  of `-f`/`-F`/`--field`/`--raw-field`) is read at run time: it holds `$(…)`, a backtick or `${` (`-f
  query="$(cat <<'EOF' … EOF)"`, `query="$(cat m.graphql)"`, `query="${Q:-x}"`), is wholly a variable
  (`query="$Q"`, `-f o=$OWNER`), or holds `$NAME` and no brace (`query="$F$Q"`: a literal query always
  has a brace), so the query can't be checked. A literal query that holds a GraphQL `$var`
  (`-f query='query($o:String!){ … }' -f o=x`, `--paginate` with `$endCursor`) and other graphql queries
  pass.
- `gh project` writes (everything but list, view, item-list, field-list and item-edit) take their
  owner from `--owner` only (every value); none, or `@me`, is refused. `item-edit` names its item
  by node id and has no owner, so it passes.
- A command that `shlex` can't parse is read with its quotes dropped, by the same rules. Input that
  can't be read, or an error in the check, refuses.

It is a guard against habit, not a sandbox. Out of its scope: a repo in a variable (`-R $REPO`,
except a `GH_REPO` that isn't a literal, which refuses), a script that runs `gh`, `gh` under
another name, a target supplied on stdin, and the obfuscation listed in the threat model.
`post-public.sh`, the push gate and token scope are what enforce.

Install it (owner step) the same way as the hook above:

```bash
python3 ~/.local/share/crewkit/gate/push-gate/gh-target-hook.py --install          # dry run
python3 ~/.local/share/crewkit/gate/push-gate/gh-target-hook.py --install --yes    # backup first
```

### The board file and the ledger file

Two values belong to one installation and are not in the source. Each is read from a file of its own
under `~/.config/crewkit`, where `~` is your home in the passwd database, never `$HOME` or an XDG
variable, so a command can't point the tool at a file of its own. Each file is the owner's alone, like
`push-gate-exempt`: you write it, no session does. It is still a file any process running as you can
edit.

- `~/.config/crewkit/gh-target-board`, read by `gh-target-hook.py`: the node id of the one GitHub
  project to which items may be added (`PVT_` and then 1 to 64 of `A-Z a-z 0-9 _ -`). Without it no
  board add passes: each is refused as any other GraphQL mutation is, and nothing else changes. The
  hook reads it only for a board add that would otherwise pass.
- `~/.config/crewkit/run-approved-packet-ledger`, read by `push-gate/run-approved-packet.sh`: the
  absolute path of the directory that holds the packet runner's ledger (no `..` part, no control
  character, no blank at its start or end; blanks inside it are fine). Without it a real run is
  refused (exit 1) before anything is copied or run, naming the file. `--check` does not look at the
  ledger, so it does not read the file. The directory must exist; the runner never creates it.

A file counts only when it is a regular file, not a symlink, owned by the user who runs the tool and
not writable by group or others (`chmod 600`). Empty lines and lines that start with `#` are skipped,
and exactly one other line must remain, holding the value and nothing before or after it; a line of
only blanks counts as such a line. A file that does not count, or a bad value, is as if there were no
file, and the value is never printed.

## How it runs

- **The dispatcher** (`push-gate/hooks/_dispatch`, one symlink per hook name) runs the gate for
  `pre-push`, then chains every hook to the repository's own `<git-common-dir>/hooks/<name>`, so
  per-repo hooks keep working. If the gate refuses, the repository's own pre-push doesn't run.
  The receive-side names are there too (`pre-receive`, `update`, `proc-receive`,
  `post-receive`, `post-update`, and git-p4's), so a local bare repository you push to still
  runs its own server hooks.
- **A repository with its own `core.hooksPath`** (husky, lefthook) bypasses the global one.
  `push-gate.sh shim REPO --yes` adds one line to that repository's pre-push, which runs the gate
  first and hands the same stdin to the rest of the hook. A hook that isn't a shell script is
  moved to `pre-push.chained` and run after the shim. Running it twice changes nothing. The
  shim counts only as line 2 under a shell shebang: anything before it (an `exit 0`) would skip
  the gate, so the doctor fails such a hook, and `shim` adds the line again.
  `--doctor` lists every checkout under `push_gate.root` (each linked worktree too) whose
  `core.hooksPath` isn't the global one, and fails while one lacks the shim. It reads the value
  git itself uses there: a local one, `config.worktree`, an `include.path`, or an `includeIf` in
  `~/.gitconfig` (how a client tree often gets hooks of its own). A `core.hooksPath` set to
  empty, or none at all, means git runs no gate: a FAIL. A tool that regenerates its hooks
  (`husky install`) drops the shim; run `shim` again.
- **The ref list** git writes on stdin is read whole before anything is scanned. The push is
  refused when it can't be read (by the gate or by the dispatcher), and when the gate's loop
  doesn't reach every line of it (a command in the loop read the rest, or a time limit ended it).
  The gate unsets `TMOUT`, which bash would take as the time limit of its `read`. An empty list,
  which git gives for an up-to-date push, passes.
- **Each ref line** is `<source> <sha> <remote ref> <remote sha>`, and git writes the source as it
  was typed: a revision expression keeps its spaces and line breaks. So the gate reads a line from
  the right, where a ref name holds no space and a sha is exactly 40 or 64 hex digits. It is a
  delete only when the sha is all zeros at that length. A blank line is skipped; any other line
  refuses the push, which includes every push whose source holds a line break. Push such a commit
  by its sha.
- **Local run records** are checked next, before any scan, for each ref that is not a delete and
  that the rules file asks about ([Local run records](#local-run-records)). A missing record
  blocks the push and says so, naming the tree and never the ref or the URL. The scans run as
  before when the record is there.
- **What it scans,** for each pushed ref: the branch name; an annotated tag's message, tagger
  and signature (and those of any tag it points to); every new commit's author, committer,
  message and diff; every file and path in the pushed tree; and gitleaks over the tags, the
  new commits' headers and messages, and their added lines (a merge's own changes included; a
  line a hunk removes isn't a new leak). A remote matching an exempt regex skips
  the denylist but not gitleaks; `skip-all` skips everything. A push to a local path isn't
  gated, since nothing leaves the machine, but only when the path (symlinks resolved) is on the
  same device as `$HOME` and not in a synced folder (iCloud Drive, Dropbox, Google Drive,
  OneDrive, `~/Library/CloudStorage`, matched in any letter case, as APFS is case-insensitive).
  Any other mount (`/Volumes`, NFS, SMB, `//server`, a USB disk), and a path that can't be
  resolved, is gated: the check fails closed. On Linux a `/tmp` on its own tmpfs is gated too.
  So is a local push while `remote.<name>.receivepack` or `remote.<name>.vcs` is set for the
  remote being pushed, or git can't say whether it is: either can deliver the push somewhere
  other than the path.
- **Which commits are new:** for an update, those after the remote's old sha. For a new branch
  or tag, everything down to the commits the push URL already has, as `git ls-remote` lists them
  (what `git push` itself leaves out), not down to local tracking refs: any process can move
  one (`git update-ref`), and with a `pushurl` they track a different remote. When the URL
  can't be listed, the whole history is scanned. The listing is a second connection to the
  remote; it never prompts for an HTTP password (`GIT_TERMINAL_PROMPT=0`).
  The listing counts only when it comes from where the push goes. The whole history is scanned,
  and the gate says that git config may change who answers for the remote (or git failed), when
  any of these holds, or git can't answer the question:
  - `remote.<name>.receivepack` or `remote.<name>.vcs` is set for the remote being pushed
    (`<name>` is the URL when the push names one). Empty, or with no value, counts as set;
  - the push URL names a transport helper (`<helper>::...`, `ext::` included);
  - `core.sshCommand` is set in the repository's own config (local or worktree, a file they
    include too) and the URL isn't http, https, git, file or a local path. git before 2.26
    can't say where a setting comes from, so there any `core.sshCommand` counts;
  - a `url.<base>.insteadOf` rule rewrites the push URL again (`git ls-remote --get-url` prints
    something else);
  - any `remote.<push URL>.*` key is set.

  No setting is changed or ignored for the push or the listing. A first push can then take longer, and can be
  refused for an old finding. `git fetch --filter=... <URL>` leaves a section named after
  that URL, so later new refs pushed to it get a full scan (to see it:
  `git config --get-regexp '^remote\.'`). A common honest set-up gets a full scan too: fetching
  over https and pushing over ssh with a pair of `insteadOf` and `pushInsteadOf` rules that
  rewrite each other's address.

  ssh and proxy settings outside the repository are not checked.
- **What it prints:** commits, paths and counts, never the matched text. A path or branch name
  that itself holds a term is printed as a placeholder. Every run appends one line (time,
  PASS/BLOCKED/SKIP, repository, URL) to `push_gate.log`; a log failure never blocks. The URL
  is logged without its userinfo (a user and token before an `@` in the host part, where an
  https URL often carries a token).

### What a repository can't switch off

The scans read what git stores, not what the repository asks to be shown, and gitleaks runs on
the gate's terms:

- Diffs are read with `--text --no-textconv --no-ext-diff`, so a `binary` or `-diff` attribute
  (in `.gitattributes`, `.git/info/attributes` or `core.attributesFile`), a textconv driver or an
  external diff can't turn a diff into "Binary files differ" or nothing. A merge's `--cc` diff
  is the exception: there git ignores `--text` for a file that holds a NUL byte, and a `-diff`
  attribute still hides plain text. So the gate reads what a merge adds in a step of its own
  (next point).
- Every scan's git runs with `--no-replace-objects` and no grafts, so a replace ref can't swap a
  clean commit in for the pushed one; with `i18n.logOutputEncoding=UTF-8`, so the repository's
  output encoding can't garble the text; with `core.quotePath=false`, so a non-ASCII term in a
  path isn't escaped; with `core.precomposeUnicode=false`, so macOS doesn't change a name the
  gate passes on; and with `log.showRoot`, `log.showSignature`, `diff.noprefix`,
  `diff.mnemonicPrefix`, `diff.renames`, `diff.relative`, `diff.submodule`, `color.ui` and git
  grep's output keys pinned.
- A commit's own `encoding` header makes git re-encode its message and names into what the
  scans read, while the push sends the bytes as stored, so a header naming EBCDIC or UTF-16
  would turn a plain token into text no scan matches. A new commit whose header names anything
  but UTF-8 (`utf-8` or `utf8` in any letter case; an empty header re-encodes nothing) refuses
  the push to every gated remote, exempt ones included, naming the commit and never its text.
  Make it again with `i18n.commitEncoding` unset. Every new commit is checked, so pushing an
  older history that holds such commits (from an import, or an old git that wrote Latin-1) to a
  new or empty remote, or when the remote can't be listed, is refused too: that history has to
  be rewritten first, or the remote set to skip-all by the owner.
- gitleaks reads everything on stdin, where it knows no file path, so the path allowlist of its
  default config (which skips files such as `*.pdf`, `node_modules/`, `package-lock.json` or any
  name ending in `gitleaks.toml` when it scans files or `gitleaks git`) never applies, and no
  setting of the repository's or of `git -c` reaches a git that gitleaks runs itself. The gate
  writes the new commits' `git log -p --cc -U0` whole first, so a git error refuses the push. A
  merge is scanned as its `--cc` diff: what it holds that is in neither parent. Then, for each
  new merge, the gate lists from the trees the files that differ from every parent
  (`git log -c --raw`), diffs each against each parent with `--text`, and adds the lines that
  every parent's diff adds to the log, with a NUL byte read as a line break. Both gitleaks runs
  read them, and so does the denylist. `git log -p --cc` doesn't show these lines; to see them,
  run `git show -m --text <merge>`. A line over 20,000 bytes there refuses the push and names
  the merge, and a step that fails or is cut short refuses it too. So does a file that git
  doesn't show against every parent, and a diff with context lines: `GIT_DIFF_OPTS` and git's
  pathspec variables are unset first. A hand-made tree is refused when it holds a path with a
  `.` or `..` part, or shows one name twice. The gate doesn't run `git fsck`, so other
  trees that `git fsck` rejects aren't looked for. In a merge a `go.sum` line that follows a
  NUL byte is read as a line of its own (see `go.sum` below).
- `gitleaks stdin` reads up to 100,000 bytes (less from a pipe), then on to the next safe
  boundary or 25,000 bytes more, and scans each chunk alone. A safe boundary is two newlines
  with only spaces, tabs or CRs between them. If its first chunk holds a file type's magic,
  at the start (a PDF, a zip) or further in (a tar file's, at byte 257), it skips the whole
  input as binary. So it runs twice, and both runs must be clean. Each run's text starts with
  over 125,000 bytes of the gate's own lines, more than a first chunk can hold, so no pushed
  byte is where gitleaks looks for magic.
  - The first run reads the tags and the log (headers, messages, the diffs' file paths and
    their added lines, removed lines dropped), each line followed by an empty line, so a chunk
    end never cuts a line's text (at most it falls after the line's leading spaces).
  - The second run reads the tags' text, each commit's message and each file's added lines in
    each commit, each as its own block. A block comes in windows of up to 20,000 bytes that
    overlap by up to half, with an empty line after each window. A line of only spaces, tabs or
    CRs is written as `.` and counted as written, so a window never reaches the 25,000 bytes
    gitleaks looks ahead for a safe boundary, and no chunk ends inside one. A finding over
    several lines of up to 10,000 bytes (a private key block, with an empty line inside or not)
    is whole in one window.
  - A line over 20,000 bytes (an added line, a header, a message line or a tag line) refuses
    the push: no chunk end could then be kept off it.
- Both runs use the gate's own `push-gate/gitleaks-rules.toml` (`[extend] useDefault = true`:
  gitleaks's default rules, plus one allowance on `generic-api-key` for a public
  Ed25519 `did:key` identifier, `z6Mk` and 44 base58 characters; a private key in that encoding
  starts otherwise and still blocks), from an empty directory of their own that is also
  the ignore path, with every `GITLEAKS_*` variable unset and `--ignore-gitleaks-allow`. So a
  repository's `.gitleaksignore` or `.gitleaks.toml` (tracked or not), an inline
  `gitleaks:allow`, and `GITLEAKS_CONFIG` or `GITLEAKS_CONFIG_TOML` change nothing. A finding
  that is a false positive is for the owner to bypass, not for the repository to allow.
- **A `go.sum` checksum line is broken at `h1:`.** A module whose name holds a word like
  `credentials` makes gitleaks take its checksum for a key, because the `h1:` before the value
  reads as an assignment. So before both runs, each added line `<path> <version> h1:<value>` of a
  file named `go.sum` (in any folder) is given to gitleaks as two lines, `<path> <version>` and
  `<value>`. Only `h1:` is left out: the path, the version and the value are all still scanned, so
  a key with a known form is found in any of them. The break affects every gitleaks rule that
  needs a word before the value, not only `generic-api-key`.
  - The file is `go.sum` only when git's two headers agree (`diff --git a/P b/P`, or
    `diff --cc P` for a merge, and `+++ b/P`). A commit message or a line in another file that
    looks like a header names nothing. A name git quotes (a newline, tab, quote or backslash)
    never counts, nor does a symlink. In a merge whose parents all have it as a symlink, the
    `--cc` diff prints no mode, but the text the gate adds for that merge does, so the line is
    still scanned whole.
  - The line must be exactly that: one space each, a path whose first part holds a dot, a
    version `vN.N.N` with optional `-...` and `+...`, and 44 base64 characters that 32 bytes can
    give, ending in `=`; at most 20,000 bytes. Anything else is scanned as it is, and so is the
    `/go.mod` form, which gitleaks doesn't flag.
  - The step is tested with gawk and mawk, not with busybox awk.
  - The text of tags and the denylist are not touched. The `gitleaks stdin` command in the
    refusal shows good `go.sum` lines too, since only the gate breaks them: read its findings
    with that in mind.

Settings: the `push_gate.*` keys in [settings.md](settings.md), all user-only. Exit codes:
[exit-codes.md](exit-codes.md#push-gate).

## For other tools

- `push-gate.sh status --json` prints `{"installed":bool,"denylist":bool}`.
- `push-gate.sh --doctor`: see [Doctor output](#doctor-output); `doctor-watch` and `schedule`:
  see [The scheduled doctor](#the-scheduled-doctor).
- `push-gate.sh gate-check [REPO]` runs the checks that decide whether pushes from one
  repository are gated, in the same format, for that repository's own local `make ci`. It fails
  on a machine without the gate, such as a hosted CI runner, so don't call it there.

## The scheduled doctor

`push-gate.sh schedule --yes` installs an hourly job that runs the installed gate's
`doctor-watch`: a launch agent (`~/Library/LaunchAgents/com.crewkit.push-gate-doctor.plist`) on
macOS, a systemd user timer (`crewkit-push-gate-doctor.timer`) on Linux; the templates are in
`push-gate/templates/`, and each value is escaped for its file (XML for the plist; for systemd,
quoted, with `%` and, in `ExecStart`, `$` doubled). The job's `PATH` is yours at `schedule`
time, without its relative entries. Re-running replaces the job. On Linux a user timer runs
only while you are logged in, unless lingering is on for you (`loginctl enable-linger`, an
owner step). `doctor-watch` runs `--doctor` and keeps the
last set of FAIL checks in `~/.local/state/crewkit/push-gate-doctor.state`. Only a change sends
a pointer, check ids only: `push-gate: 2 FAIL: dispatcher global-gate`, `push-gate: ok`, or
`push-gate: doctor error (exit 2)`. So a FAIL is reported once, not every hour, and again when
it changes or clears. `doctor-watch` exits 0 healthy, 1 on a FAIL, 2 on the doctor's own
error: only `--doctor`'s 0, and its 1 with FAIL lines, are results, and any other exit (its own
error 2, 127 for a missing command, 137 or 143 for a signal, 1 with no FAIL line) is an error,
never ok. The `exempt` line is compared too: a changed exempt file (a `skip-all` line added)
sends `push-gate: the exempt file changed: 1 exempt, 2 skip-all`, counts only. The `vendored` line
is compared the same way (`push-gate: the vendored file changed: 2 dir(s) for 1 URL pattern(s)`);
a state file from before it existed reads as before, with no notice on the first run. The
`records` line is compared the same way (`push-gate: the record rules file changed: 2 rule(s)`),
with no notice from a state file that is older than it.

A repository's own hook tool can drop the shim (`husky install` rebuilds `.husky/_/`); the
scheduled doctor is what notices. If the gate's installed copy is removed, the shim refuses the
push and says why.

## Out of scope

- The gate scans what is pushed, as git stores it. It doesn't stop a process running as you from
  editing the exempt file, the denylist, the gate's installed copy or its gitleaks: those are
  yours, and the doctor (with the scheduled doctor's notices) is how a change is seen, not
  prevented.
- A finding that is a false positive is for the owner to bypass; nothing a repository holds can
  allow it.
- The dispatcher runs a repository's own hooks from `<git-common-dir>/hooks`; it never builds
  that path when no repository is found.

## Doctor output

`push-gate.sh --doctor` is the contract for `crewkit doctor`'s push-gate check. It takes no
arguments and reads only the user's settings.

- **Lines:** one per check on stdout, `<check-id> <ok|FAIL> <detail>`: the id has no spaces, then
  exactly one space, `ok` or `FAIL`, one space, and free text to the end of the line. Nothing else
  goes to stdout; its own errors go to stderr.
- **Ids, in this order:** `global-gate` (the global `core.hooksPath` is the installed
  dispatcher), `dispatcher` (the installed copy matches this crewkit, or, run from the installed
  copy as the scheduled doctor is, the clone it was installed from, which `install` records;
  detail: its 12-hex version), `denylist` (present, readable, at least one valid pattern; detail: its path only),
  `gitleaks` (matches the sha256 `install.sh` recorded beside it and, once the gate is
  installed, the copy of it the gate recorded at its own install; detail: path and the first 12
  hex),
  `exempt` (always `ok` unless unreadable or holding an invalid pattern; detail: the counts of
  exempt and `skip-all` patterns and the file's first 12 sha256 hex, or `none (every remote
  gated)`; never a pattern), `vendored` (the owner's vendored pins: `ok` unless unreadable or holding
  an invalid line, which is a `FAIL` naming the line number; detail: the counts of directories and
  URL patterns and the file's first 12 sha256 hex, or `none (nothing relaxed)`; then one
  `vendored:<dir>` line for each entry: `ok rule <N> (SOURCE <first 12 hex of its pin>)`, N being the
  line's place among the setting's rule lines, never its URL pattern), `records` (the record
  rules: `ok none (no repository asks for a record)`, or `ok <N> rule(s), <first 12 sha256 hex>`,
  or a `FAIL` naming the line number; never a pattern), `root`
  (`push_gate.root` is set and a directory; detail: how many repositories), then
  `repo:~/<path>`, one for each checkout under the root (linked worktrees included) whose
  `core.hooksPath`, as git reads it there, isn't the global one: `ok` with the shim, `FAIL`
  without, or when it is empty. Checkouts on the global one get no line: `global-gate` covers
  them.
- **Exit:** 0 when every line is `ok`; 1 when any is `FAIL`; 2 on its own error (the settings
  can't be read, the root can't be listed), possibly after some lines.
- **What it never prints:** a denylist term, a secret, or a path outside `~/` (such a path
  prints as `(outside ~)/<last part>`).

## Audit: where an empty result could read as clean

A gate that scans command output passes a push when that output is empty. Each place below
used to, or could, read a failed command's empty output as "nothing found". Now each one tells
an error from an empty result and refuses the push on an error ("gate error: refusing push").
Every row has its own test in `tests/push-gate.bats` and a mutant in `tests/mutants/push-gate.json`, `push-gate-2.json` or `push-gate-3.json` (one spec split in three so each Linux-gate claim stays under the heavy lock's 3600 s cap), or for the vendored file `push-gate-6.json`.

| Where | Empty when it fails because | Now | Test |
|---|---|---|---|
| `git rev-list` for the pushed range | `$(…)` of a failed command is empty: no commits scanned | its exit status is checked | fail-open (a): git rev-list failing |
| `git show` of each commit | piped into `grep -c`, the count came from grep alone | captured first, its status checked | git show failing on a commit |
| `grep -c` over each commit | exit 2 (an error) prints nothing; `(( n > 0 ))` read that as zero | 0 and 1 are results; anything else refuses | fail-open (b): grep exiting 2 on a commit |
| `git grep` over the pushed tree | stderr discarded and status ignored: no file hits | 0 and 1 are results; anything else refuses | git grep failing on the pushed tree |
| `git ls-tree` of the pushed tree | piped into `grep -c`: no path hits | captured first, its status checked | git ls-tree failing on the pushed tree |
| `grep -c` over the path list | as for commits | as for commits | grep exiting 2 on the path list |
| `grep` over the branch name | exit 2 read as "no term" | exit 2 refuses | grep exiting 2 on the branch name |
| `grep` over a hit's path, deciding whether to print it | exit 2 read as "no term": a path holding a term printed | exit 2 refuses, printing nothing | grep exiting 2 on a hit's path |
| git's ref list | a read that timed out (`TMOUT`) or failed, or a command in the loop that ate the list, ended the loop as if no ref, or no further ref, was pushed; a last line without a newline was dropped | `TMOUT` is unset, the list is read once with its status checked (in the dispatcher too), and every line of it must reach the loop | the `ref list:` tests (mutants in `push-gate-refs.json` and `push-gate-dispatch.json`) |
| A ref line | split into words, a source expression with spaces or line breaks shifted a word of it into the sha's place; a `0` there read as a delete, and the commit went unscanned | read from the right with full-length shas; a delete is all zeros at full length; any other non-blank line refuses | the `ref line:` tests (mutants in `push-gate-refs.json`) |
| The pushed sha | a sha missing from the repository gave an empty range | `git cat-file -e` on it, and the line's shape, are checked | a pushed sha that isn't in the repository |
| The denylist | missing, unreadable, comment-only or holding an invalid regex: no patterns, no hits | each refuses every push to a gated remote | a missing, comment-only or invalid denylist |
| The exempt file | an invalid regex made `grep -q` exit 2, read as "not exempt" (safe) or, for `skip-all`, could mask an error | an invalid pattern or an unreadable file refuses | an unreadable exempt file, or an invalid exempt pattern |
| The vendored file | an invalid line read as "nothing pinned" (safe, but it hides the owner's mistake) | an unreadable file or an invalid line refuses every push to a gated remote | an invalid line in the setting refuses the push… |
| The `go.sum` step | a failed awk, or a full disk that awk doesn't report, left an empty or cut log: nothing, or not all, scanned | its exit status is checked, and its last line, which counts the lines before it | go.sum: the step failing…; the step's output cut short… (mutants in `push-gate-gosum.json`) |
| gitleaks | missing, replaced, or erroring | must exist, match the sha256 recorded at install, and exit 0; any other exit refuses | no gitleaks, no recorded sha256…; gitleaks erroring |
| The settings | an empty setting, or a project or `CREWKIT_*` value, pointing the gate at an empty denylist | `push_gate.*` is user-only; a user file that fails the ownership checks falls back to the defaults | the settings are user-only…; a user settings file that fails the ownership checks… |
| The dispatcher | the gate script missing (`command not found`) | its non-zero exit refuses the push | the dispatcher fails closed when the gate script is missing |
| A repo's own `core.hooksPath` | the global dispatcher never runs: nothing scanned | `shim`, and `--doctor` fails while a repository lacks it | a local core.hooksPath bypasses the global gate; shim… |
| The same, from `config.worktree`, `include.path` or an `includeIf` | reading `--local` or `--global` alone sees none of these, so the doctor said ok | the doctor, `gate-check`, `shim` and `install-hooks.sh` read git's own value in each checkout | --doctor reads the effective core.hooksPath…; --doctor checks each linked worktree… |
| An empty `core.hooksPath` | read as "not set", so ok, while git runs no hooks at all | a FAIL | --doctor: a core.hooksPath set to empty… |
| Diff attributes, textconv, `log.showRoot` | "Binary files differ", or an empty diff, in both scans | `--text --no-textconv --no-ext-diff`, `-c log.showRoot=true` (a merge's diff: see the next row) | a -diff attribute can't hide…; a textconv driver…; log.showRoot=false… |
| What a merge itself adds | the `--cc` diff said "Binary files differ" for a file with a NUL byte, and for plain text under a `-diff` attribute, so a token that only the merge held was never read | the files that differ from every parent come from the trees, `diff-tree -m --text` shows their lines, and the new ones go to both scans and the denylist; a failing or cut-short step refuses | merge text: … |
| Replace refs, grafts, the output encoding, `core.quotePath` | a replace ref swapped a clean commit in; an EBCDIC `i18n.logOutputEncoding` garbled the text; a non-ASCII path was escaped | every scan's git runs with `--no-replace-objects`, no grafts, UTF-8 output and the output keys pinned | a replace ref can't swap…; the repository's log output encoding…; a non-ASCII term in a path… |
| A header line starting with `-` | dropped with the removed lines before gitleaks | only a hunk's removed lines are dropped | an author name that starts with '-'… |
| A new branch's range | `--not --remotes=<remote>` trusted local tracking refs, which `git update-ref` moves, and a `pushurl`'s fetch-side refs | down to what `git ls-remote <push URL>` lists | a new branch: a forged tracking ref…; with a pushurl… |
| The same range, from `git ls-remote` | `url.<base>.insteadOf`, a `remote.<push URL>.*` section, a `<helper>::` URL or the repository's `core.sshCommand` sent the listing to a local copy, or `receivepack` or `vcs` sent the push past the URL listed: every commit looked published, so none was scanned | the listing is used only when none applies and git can say so; else the whole history is scanned | remote answer: … |
| An annotated tag | only the commits under it were scanned | its message and tagger, and nested tags', go to both scans | an annotated tag's message and tagger… |
| `install` failing partway | the old copy moved aside, no new one: `core.hooksPath` pointed at nothing, no hooks ran | the old copy is put back | an install that fails partway… |
| A local push URL | every local path skipped; then a case-sensitive list of mounts and synced folders; `receivepack` or `vcs` delivered a skipped push elsewhere | skipped only on `$HOME`'s device, outside the synced folders in any letter case, and with neither set for the remote | a push to a local path on a mount…; a synced folder in any letter case…; a local path on another device…; remote answer: … |
| gitleaks's sidecar | the `.sha256` beside the binary could be rewritten with it, and `push_gate.gitleaks` can name any binary and sidecar | the binary must also match the gate's own copy of that sha256, written by `install` | a gitleaks swapped together with its sidecar… |
| `doctor-watch` | any exit but 2 with no FAIL line (127, 137) read as ok | only 0, and 1 with FAIL lines, are results; the rest is an error | doctor-watch: a doctor that crashes… |
| gitleaks's own config files and variables | a repository's `.gitleaks.toml` or `.gitleaksignore`, `gitleaks:allow`, `GITLEAKS_CONFIG*`: no findings | the gate's own config, an empty directory, no `GITLEAKS_*`, `--ignore-gitleaks-allow` | a repo's own .gitleaks.toml…can't switch gitleaks off; the end-to-end test |

Two empty results are clean by design: an empty pre-push stdin (nothing pushed) and a branch
deletion (the all-zero sha: 40 zeros, or 64 in a sha256 repository). Neither publishes
anything. Every other non-blank pre-push line must end in a local sha, a remote ref and a remote
sha, or the push is refused.

The tests run gitleaks as a stub that also does what the real one lets a repository do (its own
config and ignore files, `gitleaks:allow`, `GITLEAKS_CONFIG*`). One test runs the real binary
end to end, opt-in, with nothing downloaded: point `CREWKIT_E2E_GITLEAKS` at the pinned release
(`pins/gitleaks.env`), for example the one `install.sh --only gitleaks` installed:

```bash
CREWKIT_E2E_GITLEAKS=~/.local/share/crewkit/gitleaks/gitleaks "$(tools/get-bats.sh)" tests/push-gate.bats
```
