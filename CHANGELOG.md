# Changelog

All notable changes are listed here. Versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Fixed

- `tools/get-bats.sh` tries the bats download up to 3 times, each try with a 20-second connect limit and a 2-minute limit in all. It was one `curl` call with neither, so one stalled connection failed a CI job after 5 minutes, before any test ran. The sha256 check is unchanged, and a wrong checksum is never tried again.
- `tools/mutate.py`: a `TIMEOUT` line showed the limit alone. It now shows the unmutated suite's time too, each with its label (`(limit L s, baseline B s)`), and when the baseline took more than half the limit, one `too loaded to judge` line per spec says so. A TIMEOUT still fails the run, with the same exit status (issue 5).
- `install.sh`: a TERM or INT right after an installed tool's version command starts no longer leaves that command running, and the closing line is printed then too. Its pid was saved two lines after the start; the exit trap now reads bash's own job list (issue 83).
- `tools/mutate.py`: the temp folders a suite left behind piled up, once per mutant. Every suite run, the baseline included, now gets its own empty `TMPDIR`, removed right after the run, also when the suite took the rights from folders in it, by descriptor and without following a link; a folder that cannot be removed is named on the last line of the spec, and the result stays. A run whose folders cannot be made ends the run like a suite that could not be started. `tools/mutate-check-workflows.py` removes each run's `TMPDIR` the same way and names one that stays right after the run. A suite that writes to `/tmp` by name or resets its environment is not covered.
- `install.sh`'s bitc, gitleaks, herdr and rtk steps no longer download a pinned release that is installed already: the step says so and ends "already current", in a dry run too. It is current only when the binary gives the pinned version, matches the sha256 record of what was installed, and that came from the archive the pin names now; the archive's sha256 was not recorded before, so the first run after this one downloads all four once more. With `--yes` the file modes are still set, herdr's integrations still run, and `rtk init` still runs when its set-up is missing. memsync is not skipped (issue 69).
- The README quickstart and `docs/install.md` say that an AI agent's permission check may stop `install.sh`, even the dry run, that a stopped agent tells the person and waits, and that the person then runs the steps or gives leave in their own settings (issue 33).
- `tools/status-brief.py`: an `api.token_file` with mode 0600 that belongs to another user is now refused.
- `tools/lint-slips.py`: small gaps closed, each only stricter or clearer. A near form of a date at the start of a line (`2026-3-3`, `2026/03/03`) is reported like a misshaped date; a leading `?` no longer lets the name after it count; `pending`, `later`, `not yet`, `to do`, `tba`, `to be done` and `to be written` in backticks are no names; the reasons for an empty field, a file with no common code extension and a `Test` that says "none yet" say more; and a line with many backtick runs no longer takes more than linear time.
- The README quickstart now defines the same `crewkit_install` as `docs/install.md`, passing the bootstrap flags, and says what to do when the claude-memsync bootstrap pauses; `docs/install.md` says which ref to install; a lint keeps the two definitions the same (issue 31).
- The u-escape lint in `tests/docs.bats` also reads the arguments of a `printf` whose format has `%b`, and of `echo -e`, which expand a `\u` or `\U` escape by the locale too (issue 65).
- The u-escape lint in `tests/docs.bats` also reads `tests/*.bash` and `tools/*.sh`, and a `printf` format, where a `\u` or `\U` escape depends on the locale the same way as in a `$'…'` string (issue 3).
- The tests that check the fixed `GIT_MESSAGE_LINE` and `CLASS_TRIGGER` patterns against the old ones no longer keep the old regexes, which backtrack exponentially (CodeQL py/redos). `old_git_message_line` and `old_class_trigger` read the same old patterns piece by piece, with no ambiguous quantifier, and `OLD_CHAR` is the old alternation for one character (issue 62).
- The test stubs (`tests/stubs/gh`, `tests/stub-gh`, `tests/stubs/herdr`) stop with a message naming the stub when a jq filter of their own fails, instead of falling back to an empty answer (`[]`, no labels, `agent_not_found`, a pane that "isn't there"). Fallbacks for a missing data file are kept, and a filter that is a call's last command already reports its own exit status. `tests/stub-jq-loud.bats` breaks each filter through a jq shim, and three mutation specs pin the fixes.
- `push-gate/gh-target-hook.py` refused plain file edits it could not read: a quoted python heredoc with odd quoting or backticks got "a backtick is never closed" and the like, with no `gh` in the command. Such a command now passes when it has no trace of `gh` anywhere, heredoc bodies included, and everything outside the python bodies passes the usual check. Otherwise the refusal stands; with no trace of `gh` its text now says to put the script in a file. A refusal for a `gh` write is unchanged. A trace of `gh` is its name standing alone, `post-public` even in pieces, or a gh group word with one of its writes anywhere later in the text, however far; a word split by quotes, backslashes, backticks, dollar signs or string escapes alone does not hide it. Given up, in a python body the hook cannot read: a `gh` call whose name or write word does not stand in the text as such. The hook is an installed file, and this loosens a guard.
- CI: the `gh-target-hook.json` mutation job runs as 16 slices, so that each fits the job's time limit.
- Push gate: what a merge itself adds could go unscanned. For a merge, git prints "Binary files differ" for a file that holds a NUL byte, `--text` or not, and a `-diff` attribute did the same to plain text, so a token that only the merge held reached neither gitleaks nor the denylist. The gate now lists the files that differ from every parent, reads them against each parent with `--text`, and scans the lines that are new to all of them, a NUL byte read as a line break. `git log -p --cc` doesn't show these lines; `git show -m --text <merge>` does. A line over 20,000 bytes that a merge adds this way now refuses the push, naming the merge.
- Push gate: a `go.sum` checksum of a module whose name holds a word like `credentials` was refused as a key. An added line `<path> <version> h1:<value>` of a file named `go.sum` is now given to gitleaks as two lines, with only `h1:` left out; the path, version and value are still scanned.
- `install.sh` no longer downgrades a tool silently: before the bitc, gitleaks, memsync, herdr or rtk step replaces a tool it asks the installed one its version (5 second limit) and fails when that is newer than the pin or can't be read, in a dry run too (exit 1). `--allow-downgrade` lets it through. herdr's build number can't be compared, and the step says so. When bitc's record can't vouch for the binary, `tools/heavy_lock.py` now names the pinned version and the downgrade refusal, and still never runs that binary. `crewkit doctor` gains a `bitc-record` line (does `~/.local/bin/bitc` still match the recorded sha256; it only hashes the file), and its pin advice says that `install.sh` refuses a downgrade. A herdr that prints a pre-release build is compared with the pin's tag, a directory at a tool's path is refused even with `--allow-downgrade`, stopping the installer also kills the version command it is waiting on, and the limit holds where `sleep` takes no fractions.
- Push gate: a push whose source is a revision expression could pass unscanned. git writes the source into the ref line as it was typed, and the gate split the line into words, so a word of an expression such as `'bad^{/fix 0 thing}'` took the sha's place; a `0` there read as a delete. Each line is now read from the right: the last three fields are the local sha, the remote ref and the remote sha, and a sha is exactly 40 or 64 hex digits. A delete is all zeros at full length only, and any other non-blank line refuses the push, which includes a source that holds a line break.
- Two locks no longer rely on `mkdir` being exclusive, which it is not under uutils coreutils (two callers can both succeed): the memory-notices hook's stale-lock break mutex and `tools/idle-hand-watch.sh`'s run lock are now files made with `set -C` (`ck_excl` in `lib/lock.sh`). A lock directory left by an older version still counts as held. An older version cannot clear a mutex file left by a killed newer one: remove it by hand, and two older versions racing each other can still both win until both are upgraded. `tools/lint-locks.py` refuses a new `mkdir` used as a lock.
- `tests/test_heavy_lock.py`: the `BitcProduction` tests no longer depend on the caller's umask. Under umask 0002 their fixture directories were group-writable, so the heavy lock refused them and 15 checks failed; the fixture now sets umask 022 and puts the old one back, and a new test runs the class under 0002, 0000 and 0077.
- `tools/mutate.py` and `tools/mutate-check-workflows.py`: a surviving mutant could be reported killed. When the suite imports the target, Python reuses cached bytecode whose source mtime (whole seconds) and size match, so two same-size mutants written in the same second could share it, and the second ran the first's code. Every suite run, the baseline included, now gets its own new, empty `PYTHONPYCACHEPREFIX` directory outside the tree, which may be written and is removed when that run ends (`tools/mutate.py` also deletes the target's own `.pyc` before each run, for a suite child that ignores the environment, such as `python3 -I`). New mutants in `tests/mutants/mutate.json` and `tests/mutants/mutate-check-workflows-lock.json` prove it.
- Push gate: a commit's `encoding` header could hide its message and names from the scans. git log and git show re-encode them from that header, while the push sends the bytes as stored, so a token under an EBCDIC or UTF-16 header never reached gitleaks or the denylist. A new commit whose header names anything but UTF-8 (`utf-8` or `utf8` in any letter case; an empty header re-encodes nothing) now refuses the push, exempt remotes included, naming the commit and not its text; a git failure reading the headers refuses too.
- Push gate: a secret in a large push could pass gitleaks. `gitleaks stdin` scans its input in chunks of about 100,000 bytes with no overlap, so a token that a chunk end cut in two matched in neither chunk. gitleaks now runs twice on stdin, and both runs must be clean: once on every line with an empty line after it, so a chunk ends only on a line's edge, and once on the tags, each commit's message and each file's added lines, each as a block in overlapping windows, so a private key block is seen whole. Each run's text starts with over 125,000 bytes of the gate's own lines, because gitleaks skips input as binary when its first chunk holds a file type's magic, at the start or further in. A line of only spaces, tabs or CRs is written as `.` in the blocks, and a window counts it as written, because gitleaks may end a chunk at such a line. A line over 20,000 bytes refuses the push, and so does a git error while the log is read. Scanning on stdin keeps file paths away from gitleaks's default path allowlist, which `gitleaks git` would apply.
- `crewkit staterow` matches the owner's name (`staterow.human`) in a row's status only as a whole word (no letter, digit or `_` on either side), in both `check` and `waits`; before, a status such as `stalled` exempted a row with no ETA when the name was `Al`.
- `crewkit staterow` no longer prints the state file's path when it cannot read it: the message is now `cannot read the state file`, so it still holds `cannot read` for callers that match on it.
- `tools/heavy_lock.py --queue`: a Ctrl-C that lands while the waiting line is being written now exits 130 with one `heavy_lock:` line, as it does during the wait (the print is inside the interrupt handler's try); a SECS of thousands of digits is a usage error (64, over the run cap) instead of a traceback, and leading zeros no longer count toward its length (SECS is still passed to the runner as given); the check that the slot is not the heavy lock compares device and inode by `stat`, so a lock the queue cannot read is still caught (75). 7 mutants are new or changed in `tests/mutants/heavy-lock.json` (89 in all).
- `docs/tdd/pane-ask-mutants.txt` lists the 63 mutants of the current `tests/mutants/pane-ask.json` spec (63 mutants, 63 killed, 0 survived, from a prior run at 27c6f7bb) in place of the stale older set.
- `pane-ask` waits for, prompts and reads the `pane_id` herdr resolved for the lead check, not the typed target, so an agent renamed between the check and the send can't redirect the send, or the reply read, to a lead pane (a missing or unusable `pane_id` refuses the send, exit 1).
- `lib/checks.py` prints the `attempt:` line only for a whole-number `run_attempt`, and `ci_state` in `plugins/crew-orchestrator/lib/landing.sh` reads any attempt that is not a whole number as 0, so API text never reaches `land-batch`'s bash arithmetic.
- `libexec/ck/registry.sh`: a node record is refused for a control character in an object key nested inside `report`, and for C1 controls (U+0080..U+009F) in strings and keys; `ck_reg_commit` reads `git status --porcelain=v1 -z` and handles rename and copy records, so a staged rename no longer fails the commit and a rename away from `tokens.tsv` is still refused.
- `tests/settings.bats`: the not-owned settings file test uses `/etc/hosts` (present on macOS and Linux) and skips with a message if it is absent or owned by the runner.
- `land-batch`: the stale-batch sweep read a batch branch's date with GNU `date -d`, which BSD `date` on macOS lacks, so on macOS it never closed or deleted anything and failed silently. The date is now converted by arithmetic (`utc_epoch`), so it needs neither.

### Added

- `tools/install-live.sh REVIEWED LIVE SHA256`: replaces a script that may be running. It archives the old copy with its hash, writes a temp file in the same folder, checks the hashes and renames it over the name, so a running shell keeps the old file. It refuses on any mismatch, never makes a folder, and needs `INSTALL_LIVE_ARCHIVE`, the folder for old copies. It does not replace a stricter tool of your own.
- Push gate: local run records. `push-gate.sh record full -- COMMAND` runs a check on a private clean clone of HEAD and records a pass for its tree, in parts if wanted; `record-status` and `record-check` read it. An owner rules file (`push_gate.record_rules`) lists which pushes need a record, and of which command if wanted, and the gate refuses one without it. With no rules file nothing changes.
- `tools/local-run.py` is one command for the whole local run: the quick checks, the Python test modules, the board tools' tests and the bats files, whole or as up to 16 parts split by measured time, for `push-gate.sh record` or by hand ([docs/testing.md](docs/testing.md#one-local-run-in-parts)).
- `install.sh`'s herdr step names every `herdr` on `PATH` that is not `~/.local/bin/herdr` (a Homebrew one, say) and which one the command `herdr` runs, in a dry run too; it runs none of them to learn a version, which it reads only from a Homebrew link, and removes none; the older downgrade check still runs whatever `~/.local/bin/herdr` is (issue 35).
- `tools/lint-internal-text.py`: a check for text that must not reach the public repo (message and followup ids, private paths and addresses, Claude session links, and the names on a local list that is never in the tree), over a tree or over given files. The CI `lint` job and the commit hook run it, and the `lint` job also checks pull request texts and commit messages (`tools/lint-pr-text.py`).
- CI runs `install.sh`'s downgrade check under bash 3.2 with a fake installed rtk: `tools/downgrade-cases.sh MAJOR.MINOR` dry-runs the rtk step with an older, a newer, a slow and a hanging one, as a step of the `bash32` and `macos` jobs. `macos` is off while the repo is private.
- `tools/lint-skills.py` refuses a bare mid-body `! cmd` line in a tracked `tests/*.bats` file (errexit ignores a negated command, so it asserts nothing); the last line of a body and a line with `||` pass. The 17 silent lines in the suite, and 3 negations inside one-line loops that the lint cannot see yet, now end in `|| false`, and `tests/mutants/lint-bats-negation.json` pins the rule.
- `install.sh` ends every run with one closing line naming the outcome and the exit code: `done`, `dry run`, `paused`, `failed` or `interrupted` (INT exits 130, TERM 143), and removes its work directory in every case (issue 36).
- `crewkit status` shows the owner section: with `owner_api.url` set (user settings, with `owner_api.token_file` of mode 0600 and `owner_api.walled`), an OWNER block after the node rows with the needs total, the oldest waiting item's age, the stale sources and one line of open and blocked counts per client, and an optional closed `owner` object in `crewkit.status/v1`. `libexec/ck/owner-api.py` reads `GET /api/v1/meta` and `/api/v1/home` (bearer token, no redirects, proxies ignored, 5 s and 64 KiB, exact v1 shapes); any failure is `OWNER  status unavailable` and exit 69, the one `--json` run that prints a document on a non-zero exit. `tests/stubs/owner-api` and the golden bodies under `tests/fixtures/owner-api/` pin it. `owner_api.url` and the status brief's `api.url` follow one rule, and anything else is the existing refusal: the scheme is exactly lowercase `http` or `https`; no user info, query or fragment; a host with an optional `:port` of 1 to 65535, the host being a name of letters, digits, `.`, `_` and `-` or an IPv6 address in brackets; printable ASCII only; plain `http://` only when the host, lowercased, is exactly `127.0.0.1`, `[::1]` or `localhost`, `https://` to any other host.
- `tools/status-brief.py` (issue 130): renders one status page from crew files, redacting every rendered string against a denylist and the containment lists, with the timezone from config. It refuses with exit 2 and writes nothing when it cannot be sure of the redaction. `tests/status-brief.bats` covers it.
- `tools/status-brief.py` reads its needs and projects rows from the crewkit-app owner API: the config key `api` (`url`, `token_file` of mode 0600, optional `walled`) replaces `items` and `projects` (giving both is refused, exit 2). It loads the one validator, `libexec/ck/owner-api.py`, by path (new `bodies()`, the needs-owner page check, a refusal of any control byte in a body); reads `/api/v1/meta`, `/home`, and up to 3 needs-owner pages only when `/home.needs` holds 50 rows; shows stale sources and "more not shown"; and on any failure writes the page with the one line "status unavailable" and exits 0. Nothing is cached. `tests/status-brief-api.bats` covers it; mutants in `tests/mutants/status-brief-api.json` and `owner-api-brief.json`.
- `tools/lint-slips.py LOG --ratchet FILE`: fails a slip-log entry that does not name its mechanism and its test (documents do not count; "none yet" with a follow-up and a look-again date does). Older incomplete entries are counted against a ratchet that only goes down (`docs/slips.md`).
- `crewkit tokens [--hours N] [--json]`: the tokens this host's sessions used in the last N hours, from the usage fields of their transcripts (input + cache write + output, cache reads apart, one count per API message). Counts only. The folder, window and excluded sessions are the user-only `tokens.*` settings.
- `crewkit hands check` reads every running agent process under `hands.root` and fails when a required flag or variable is missing or different, a forbidden variable (`GH_TOKEN`, `GITHUB_TOKEN`, `hands.forbidden_env`) is set, or a process cannot be read (when it is another user's, the line says so, with the user's name); it prints names only. `crewkit hands start NAME MODEL WORKTREE` starts a restricted hand through herdr and refuses while the check fails (a dry run without `--yes`). New user-only `hands.*` settings. Linux only. It checks flags and variables, not which connectors loaded.
- `tools/heavy_lock.py`: the heavy-lock check also applies where bitc keeps slots for the user (`~/.local/state/bitc` or `~/.config/bitc/bitc.toml` exists, links included), a bitc job whose check fails is refused with the reason where it was passed as unguarded, `short` joins the bitc pools that count, and the command line resets an ignored SIGCHLD first; `--queue` gains `--expect SECS` and a short lane (below 120 s: its own single slot `heavy.queue.short`, its own tickets, the runner called as `short <cap> <cmd>`), and `--queue-status` prints each lane's running and waiting counts without changing a file.
- `tools/safe_kill.py` and `tools/lint-kill.py`: the code itself refuses what a mutant can make a suite do (a mocked `Popen` has a mock for a pid, a mock used as an int is 1, and `os.killpg(1, SIGKILL)` is `kill(-1)`, which ends every process of the user). `kill_process(pid, sig)` and `kill_group(pgid, sig)` send only to a real int above 1; a mock, a bool, a float, a str, `None`, an int subclass, 0, 1 or a negative raises `UnsafeTarget` (a `ValueError` naming the type and value) and sends nothing, and OS errors pass through unchanged. `tools/mutate.py` and the direct `os.kill` / `os.killpg` calls in the tests' own code go through them (`Popen.send_signal`, `Popen.kill` and code in strings are not covered; `UnsafeTarget` is not caught in `stop_group` or `sweep_group`). The `lint` job runs `python3 tools/lint-kill.py [PATH...]` (exit 0, 1 or 2, `PATH:LINE: message`), which refuses any direct `os.kill` / `os.killpg` (also through `posix`) outside `tools/safe_kill.py` and the frozen `tools/signal_scope.py`, and a function or class that mocks `Popen` or the whole `subprocess` module without also patching a kill on `os` or `safe_kill`; a `.py` file that does not parse is a finding. Tests in `tests/test_safe_kill.py` and `tests/test_lint_kill.py` (every refusal test patches `os.kill` and `os.killpg` first and asserts neither was called), mutants in `tests/mutants/safe-kill.json`, `tests/mutants/lint-kill.json` and `tests/mutants/mutate.json`.
- `tools/signal_scope.py`: a suite started by a mutation runner can signal only itself and what it starts. It uses Linux Landlock's signal scope (ABI 6, kernel 6.12 or later, no privilege): the process restricts itself before it executes, and the runner outside the scope can still end it. `tools/mutate.py`, `tools/mutate.sh` and `tools/mutate-check-workflows.py` run every suite, the baseline too, that way and refuse to start (exit 1, `refusing to run: ...`) where the scope cannot be set (macOS, an older kernel, no Landlock); there is no unconfined mode. A suite, and everything it starts, runs with `no_new_privs`, so `sudo` and other setuid programs gain no rights there. A `mutate.py` whose own parent is init is not refused (only the launcher form refuses a parent of pid 1; a `mutate.py` that is itself pid 1 is refused), and `mutate.py` and `mutate-check-workflows.py` set a SIGCHLD inherited as ignored back to its default, since `subprocess` would otherwise read every suite result as 0. A suite launch that fails later (refused in the child, or an OS error such as a missing suite command) ends the run with exit 1 and its own line, which adds the likely reason from a second scope check, never as a kill or a survivor; `mutate.sh` stops with an error on a suite exit of 97, 126 or 127. The file is also a launcher of its own, `python3 -I tools/signal_scope.py [--check | -- CMD...]`: exit 97 not contained (CMD not started: every refusal, a Python without `_ctypes` or a libc that cannot be opened, any unexpected error before the exec and every usage error, whatever state stderr is in, even a full disk, the file-size limit or a closed pipe; `--check` also works when SIGCHLD was inherited as ignored; only an interpreter that cannot start at all is outside the contract; `--check` proves the machine, not the caller's parent, so under a parent of pid 1 or another user's it gives 0 where `-- CMD` gives 97), 126 or 127 CMD could not be run or found, otherwise CMD's own code or signal, with the pid, descriptors, working directory and the starting environment passed through. Tests in `tests/test_signal_scope.py`, mutants in `tests/mutants/signal-scope.json`, `docs/testing.md` follows.
- `crewkit doctor` checks the tailnet: `net`, `net-client`, `net-coordinator`, `net-mode` and `net-headscale`, with new user-only settings `net.coordinator` (`headscale` or `tailscale`; unset is `ok net: not configured` and no other net line), `net.mode` (`userspace`, the default, `system` or `container`) and `net.socket` (absolute or `~/`; required in `container` mode). `net-client` holds the tailscale daemon's version to `TAILSCALE_MIN` in `libexec/ck/tailnet-floors.env` and fails closed when it cannot be read; `net-coordinator` fails unless the client is `Running` and warns when it reports the coordination server unreachable; `net-mode` fails when the client's TUN device does not match `net.mode`; `net-headscale` holds headscale to `HEADSCALE_MIN` where it is the coordinator and on `PATH`.
- `crewkit net policy --model FILE`: print the Headscale policy as JSON from a net model, the same model giving the same bytes: each crew reaches only itself, the lead reaches each crew on port 22 only (ssh as the model's `link_user`), a rented job reaches only its target nodes, and every tag is owned by the model's one owner. A model that does not fit the rules is exit 65. Nothing is installed, pushed or written. `docs/net.md` follows.
- `crewkit net client --model FILE --node NAME`: print the lead node's client text from the same model: in `userspace` mode a systemd user unit for `tailscaled` (not on macOS), and in every mode one ssh `Host` block per crew member node, with a `ProxyCommand` through crewkit's default socket path in `userspace` and `container` mode. A member or rented node gets nothing. Nothing is installed or written.
- `crewkit net join --mode userspace|system|container --node NAME --model FILE (--key-file FILE | --key-env NAME) [--dry-run]`: put one node on the tailnet with a key the owner minted (the new user-only setting `net.login_server`, an `https://` URL, names the coordinator). It runs the doctor's net checks first (a node that has not joined yet is the one `FAIL` let through), then `tailscale up`, which gets the key only as a file and never advertises tags or routes, then checks that the node is `Running` with exactly the model's tags for its role; a mismatch is exit 1 and the node is not logged out. A rented node gets `tag:rented-<job>` alone and `--shields-up`. The verb mints no key and does not check a key's kind, so making a rented node's key single-use and ephemeral is up to the owner who mints it. `--dry-run` prints the plan and reads no key.
- `crewkit node up` and `crewkit node down`: start and stop the node stack with `docker compose`, as project `crewkit-node`. `up` checks the files as `node stack render` does and gives compose exactly its output on stdin; `down` keeps the volumes unless `--purge` is given; both take `--dry-run`. A missing docker or compose command is exit 78 and nothing is installed (`up` names `crewkit net join --mode userspace` as the way without docker). `up` does not join the node to the tailnet. Both images are still `UNPINNED`, so `up` exits 78 with the tree's own files. `docs/net.md` follows.
- `push-gate/rm-guard-hook.py`: a Claude Code PreToolUse Bash hook that refuses a recursive delete (the crew rule is archive, never delete): `rm` with `-r`, `-R` or `--recursive` (any cluster, the GNU abbreviations, a path-qualified or escaped rm), the same behind `sudo`, `env`, `command`, `nice`, `nohup`, `time`, `timeout`, `xargs` and `find -exec`, `find -delete`, and `git clean` with `-d` unless `-n` or `--dry-run`, also inside `bash -c`, `eval`, `ssh host '...'`, `$(...)` and backticks, also behind `flock`, `watch`, `parallel`, `chronic`, `unbuffer`, `fakeroot` and `sudo` clusters. A heredoc body is read as commands only when the heredoc feeds a shell, ssh, eval or source (or xargs running a shell) (a file written with `cat > f <<'X'` passes). Text that only mentions the forms passes. It reads the command as the no-bypass hook does, fails closed, and installs with `--install [--yes] [SETTINGS]` (backup `SETTINGS.bak-rm-guard`). Tests in `tests/test_rm_guard_hook.py`, 89 mutants in `tests/mutants/rm-guard-hook.json`, docs in `docs/push-gate.md`.
- `push-gate/dirty-guard-hook.py`: a Claude Code PreToolUse Bash hook that refuses a git command which would overwrite uncommitted edits: `checkout` of a path, `restore`, `reset --hard`, `checkout -f` and a forced `switch`, judged against what git reports in the folder the command runs in. It refuses too when it can't tell the folder or the state. `--install` adds it beside the other hooks, dry run without `--yes`. `docs/push-gate.md` has what is refused, what passes and what is out of scope.
- `tools/heavy_lock.py --queue --runner ABS_RUNNER SECS CMD...`: a one-running-slot queue for heavy jobs. It takes a flock on `heavy.queue` beside the heavy lock (waiting, with one stderr line, when another job holds it), then execs `ABS_RUNNER run SECS CMD...` with the slot descriptor inherited, so one heavy job runs at a time per user and the exit code is the job's. The queue makes no directory (a missing crew state directory is a refusal, so `--queue` never turns `proof()` from unguarded to enforced) and refuses a slot that is the lock itself. Exit 64 is usage (including a SECS over 3600, the `run` cap, found before the wait), 75 a slot that cannot be taken (a link, directory, FIFO, another owner, the lock itself, a missing crew state directory, an open or flock failure, or a failed `heavy_lock` lookup), 127 a runner that cannot be run, 130 an interrupt while waiting; `queue_path()` finds the slot, and the seam `CREWKIT_HEAVY_QUEUE` works only with `CREWKIT_HEAVY_LOCK_TEST=1`. `proof()` never counts `heavy.queue` as a hold. `docs/exit-codes.md` and `docs/testing.md` follow, and 23 mutants are added to `tests/mutants/heavy-lock.json`.
- `tools/mutate.py` prints a `timing:` line after each spec (baseline, mutants run, seconds a mutant, the slowest) and takes `--first K` to run only the first K mutants for a cheap rate measurement; when a signal (an outer `timeout`) ends a run after the baseline it still prints the timing of the mutants that finished, marked `cut short by signal N`; `tools/mutant-budget.py` checks that every spec in the CI `mutants` matrix has a largest slice that fits the job (`ci_headroom` included) from `tests/mutant-times.json`, and lists specs with no measurement yet as needing one.
- `crewkit staterow check --file` refuses a file with no final newline (`refused file: no final newline (final-newline)`, no path printed) and a line holding a second row id `<scope>:<item>@<rev>` followed by an owner token (`refused line-N: two row ids on one line, K1 and K2 (glued-row)`, before the line's own answer, even for a repeated key); each counts in M. A second id with no space before it carries the tail of the word before it; known limit: an id anywhere after the key (in the title or the next text) followed by two more words reads as a glue.
- The pre-commit hook written by `tools/install-hooks.sh` now checks the staged content, not the working tree: it copies the index to a private temp dir (removed on every exit path) and runs the scrub and the skills lint there, so an unstaged edit can neither refuse a clean commit nor rescue a dirty one.
- `tools/install-hooks.sh --only commit-msg` writes the commit-msg hook alone and leaves every other hook as it is, so a clone whose pre-commit hook comes from elsewhere (the pre-commit framework) keeps it and its merges run no new checks. Any other argument is a usage error (64) that writes no hook.
- `tools/install-hooks.sh` also writes a commit-msg hook: when the clone sets `crewkit.mergeTrailer` to a trailer key, a merge commit (a `git merge`, or a `git commit` that finishes a conflicted one) is refused unless its closing trailer block, as `git interpret-trailers --parse` reads it, holds a trailer with that key (any case). Ordinary commits, and clones without the key, are left alone.
- `tools/check-staged.sh` holds those checks for both install routes (the installed hooks and `.pre-commit-config.yaml`); a pre-merge-commit hook now runs them on merge commits too, so a merge that brings in a finding is refused; symlinks are checked by their link text; the staged scrub runs through bash, so its file mode doesn't matter.
- `worktree_problems(root, paths)` in `tools/export.py` and `tests/test_repo_names.py`: the export's own repo-name rule (`dev_problem`, after the same drop regions) run on the working tree's files in seconds, so test data naming a non-public repo fails the normal unit run, not only the full export test.
- `--json` contract, first slice (front door Task 12a): the four checked-in schemas `schemas/crewkit.{status,doctor,plan,result}.v1.json`, `tools/json-schema-check.py` (a stdlib validator for the subset they use), one valid fixture per schema under `tests/fixtures/json/`, and `docs/json.md`. The verbs' `--json` flags come with the verbs.
- `libexec/ck/json.sh` and `libexec/ck/catalog.tsv` (front door Task 12a, the rest): the `--json` library the verbs will call. It checks names, roles, versions and labels against the schemas' patterns, looks plan and owner step text up by id in the catalog (a slot is filled only with a codename), and prints `crewkit.plan/v1` and `crewkit.result/v1`, the result on every exit once the first step has started, TERM, INT and HUP included. `tests/crewkit-json.bats` pins the four schemas and drives a stand-in verb; no real verb has `--json` yet.
- `crewkit node stack render|check` (tailnet step 4a): the container stack definition and its digest check, no run yet. `docker/node-stack.env` pins two images by digest (both `UNPINNED` today, since images come only from CI), `docker/node-stack.compose.yml` is the template (a userspace tailnet sidecar and the crew container in its network namespace, named volumes only), and `libexec/ck/nodestack.sh` is the shared reader. `render` prints the filled template (65 for a bad file, 78 while an image is `UNPINNED`), `check` prints one `ok`, `warn` or `FAIL node-stack` line, and the doctor prints the same line as its `node-stack` check (a tree with no node stack is a warn). `tools/lint-skills.py` refuses a tag, a bad hash or key, and any refused compose option in the two files. The template check accepts only the crew stack's own shape, with the same rules and texts in the shell and the lint: only the `tailnet` and `crew` services (both present), each with its own image variable, `network_mode: "service:tailnet"` in `crew` only and required there, `TS_USERSPACE=true` in `tailnet`, `tailnet` mounting only `tailnet-state` (which `crew` may not mount), and a top-level `volumes:` block; the lint reports each problem once. `render` exits 1 with a fixed message when the output cannot be written. `docs/net.md` follows.
- `tools/scrub.sh` now also checks the private denylist against the export check's extra views of each scanned file (folded, percent-decoded, markup-stripped, kept), so a line only the export would refuse (a percent-encoded or HTML-entity spelling, a term split by an asterisk) can no longer pass the scrub. It makes one call to the new `tools/export.py --denylist-views` mode (NUL-separated paths on stdin, an input index, a tab and a count out, counting a line that matches in any view, the raw one included; never text or a path) and takes the larger of that count and grep's as the file's `denylist` finding; an output line that isn't `<index>`, a tab and `<count>`, an index out of range or a repeated one fails the scrub, and so does a failed call. A second call (`--denylist-names`) checks each file's own name the same way, so a path that matches only in a view is never printed. A tree scan with a denylist and no `export.py` beside the scrub exits 1 (a fixed message), since the views can't be checked; `--private-infra` still leaves out `class=crew-host` lines, `--secrets-only` still runs no denylist, and `--history` still checks the raw text only.
- `crewkit wake run [--once] | check`: the bus waker. When messages arrive on the crew bus for a session named in its map file, it types one line into that session's herdr pane, on this host only and never into an open dialog. The line holds the number of messages and, for up to five, the sender, the id and the kind, never the text of a message. For a session that the map names by its Claude session id, it does two more things. It types a reminder when the check-in is overdue and the pane is idle, if the `crew-checkin` plugin keeps a stamp for the session. And, unless `wake.resume` is `off`, it resumes the session in its last pane, when herdr restored that pane but did not resume the session itself. It needs herdr, `jq`, `flock`, a `yo-human` that has `inbox --hosted`, the map file, and an env file with the bus address and token (mode 600) (`docs/crewkit.md`, `docs/settings.md`).
- `crewkit bus listen start --session-id ID | mode`: a listener beside one Claude process (Linux only, off unless `wake.listen` is `on`). It hands the waker's notice of new messages to that process's own messaging socket instead of having it typed into the pane. The waker still types when the listener cannot take the notice, when the session is busy, when the notice shows no sign of being taken up, or when the Claude Code version is not in `wake.listen_versions` (one version by default). The listener never calls the bus. `mode` records the session's permission mode for it. No plugin ships the hooks that call these commands yet (`docs/crewkit.md`, `docs/settings.md`).
- `crewkit crewline check | append | switch | scan | share`: checks and counts the lines of a crew's outbox files, and appends to them. After `switch NAME --yes`, `append` refuses a line that is not in the strict form; a program that writes to the file directly is not stopped. Of a line it prints at most its id, its offset and the names of wrong or missing keys, never its text. The outbox files are named in `crewline.outboxes` (`docs/settings.md`).
- `crewkit fileroute add | run | list`: single-use approval records for scripts. `run` starts a script only when an unused record names its exact content (sha256) and the session that asks. `add` refuses everything until `fileroute.relays` is set, and both need a named herdr agent. It guards against mistakes, not against a hostile session (`docs/crewkit.md`).
- `plugins/crew-checkin`: a Claude Code plugin for sessions that have sent at least one message on the crew bus. It reminds such a session when its check-in is due (55 minutes after the last one by default) and stamps a heartbeat at the end of each of its turns. Other sessions are left alone. It never blocks a call. It needs `jq`.
- `push-gate/retry-guard.py`: a Claude Code hook that refuses, for 60 minutes, a Bash, Write, Edit or NotebookEdit call that closely repeats one refused in the same session. Nothing installs it: register it yourself for `PreToolUse` and `PermissionDenied`. It knows only the refusals of Claude Code's own permission classifier (the `PermissionDenied` event) and those of hooks that you connect to it (`retry-guard.py wrap` or `record`). When such a hook names trigger words, any call that holds all of them is refused too. After a hook refused a Bash command, the same words unchanged in a file pass. It is a speed bump against carelessness, not a wall.
- `tools/board/ob/ob.py`: appends one line in the crew's outbox form (id, kind, recipient, scope, whether it needs the owner, due time, sender, text) to the file that its config names. It numbers the line one above the owner's highest number in that file and stamps the UTC time. It takes no lock, so use one writer at a time (`tools/board/ob/README.md`).

### Changed

- Two values that belong to one installation are no longer in the source. `push-gate/gh-target-hook.py`
  reads the node id of the one GitHub project to which items may be added from
  `~/.config/crewkit/gh-target-board`, and `push-gate/run-approved-packet.sh` reads its ledger
  directory from `~/.config/crewkit/run-approved-packet-ledger`. Both are under the passwd home, and
  each counts only as a regular file you own that no one else can write. Before you update an
  installed copy, write the files: without the first every board add is refused, and without the
  second every real packet run is refused (`docs/push-gate.md`).
- The `install.sh` closing line now groups the steps by outcome, keeping their names: `done: 3 steps run (1 installed: plugins; 1 already current: cli; 1 skipped: memsync), exit 0`, with `to install` for `installed` in a dry run (issue 67).
- `ck_lock` and `ck_unlock` (`libexec/ck/common.sh`) now use `flock` on `<state_dir>/locks/NAME.flock` instead of an `ln -s` symlink with a `mkdir` reap mutex, because `mkdir` in uutils coreutils exited 0 for several racing callers and let two holders in. `flock` is required (exit 78 without it; on a Mac, `brew install flock`). A crewkit from before this change and one from after it do not exclude each other, so stop long-running crewkit processes (the holder) before upgrading; the old `NAME.lock` and `NAME.reap` files are ignored and can be deleted. The locks directory is made mode 700 when it is created.
- CI: every `runs-on` names a pinned image (`ubuntu-26.04`, what `ubuntu-latest` pointed to, with ShellCheck 0.11.0 and `jq` 1.8.1, and `macos-26`) instead of `ubuntu-latest` or `macos-latest`, so a runner image can't change `jq` under a green tree. `tools/check-workflows.py` refuses any floating `-latest` label (`ubuntu-LATEST` and `macos-latest-xlarge` too), naming the file and line; `docs/testing.md` says how the pin moves and that the local Linux gate stays on Ubuntu 24.04 (a follow-up bumps it). `tools/mutate-check-workflows.py` copies `.github/workflows` into its temp tree, which its unmutated run needs.
- `pins/bitc.env`: bitc v0.1.7 to v0.1.8, whose agent no longer removes a real user's `~/.ssh`
  (releases 0.1.0 through 0.1.7 are affected). Each of the four tarballs was downloaded and hashed
  here, and the hashes match the release's own `checksums.txt`. `tests/test_pin_bitc.py`, the README
  and `docs/install.md` name the new tag; the macOS notes are unchanged, as 0.1.8 has the same limits.
- `pins/bitc.env`: bitc v0.1.4 to v0.1.7, so `install.sh` cannot set a host that already runs a
  newer release back to 0.1.4. Each of the four tarballs was downloaded and hashed here,
  and the hashes match the release's own `checksums.txt`. `tests/test_pin_bitc.py` holds the
  expected tag and hashes, and checks that the README and `docs/install.md` name the pinned tag.
  The macOS notes follow bitc 0.1.7: exec plugin providers run there behind
  `[host] experimental_remote = true`; the built-in remote providers and a pool's `memory` floor
  are still refused (exit 78).
- `tools/heavy_lock.py --queue` admits waiters first come, first served. Each job makes a ticket (`heavy.queue.t.<number>.<pid>`, beside the slot) under a guard file (`heavy.queue.guard`) that gives the number and publishes the name in one hold, and only the oldest live ticket tries the slot (a non-blocking flock; nobody blocks in flock on the slot, they poll every 0.5 s). A ticket is live while its owner holds a flock on it, so a dead waiter (any signal, kill -9) drops out and its ticket is removed by the next poll; a ticket that cannot be probed counts as live and is named once on stderr. A job admitted at once still makes and removes a ticket and prints nothing. Exit 75 now also covers a lost place, a ticket that cannot be made and a guard that is the heavy lock; 130 also covers Ctrl-C while waiting for the guard. The runner inherits only the slot it took. Test-only `CREWKIT_HEAVY_QUEUE_POLL` and `CREWKIT_HEAVY_QUEUE_SLOTS` (with `CREWKIT_HEAVY_LOCK_TEST=1`; a bad value is 64) set the poll interval and a slot count. Residual (c) is replaced (local filesystem only, order per host, a stopped waiter holds the line); `docs/testing.md` and `docs/exit-codes.md` follow.
- `tools/mutant-budget.py --strict` now also fails a spec reported as "cleared by bound" (the bound is a planning aid, not proof), and ends with one stderr line counting the specs that have no measurement; without `--strict` both still exit 0, and CI still runs without it.
- Start advice for heavy jobs names your own wrapper that runs one heavy job at a time (called heavyq.sh here): `heavyq.sh <secs> <cmd>` for a run, `heavyq.sh --mode gate <secs> <cmd>` for a whole gate, `heavyq.sh --mode bench <secs> <cmd>` for a benchmark. `tools/heavy_lock.py` (its refusal text and docstring), `tools/linux-gate.sh`, `tools/mutate.py`, `tools/holder-image-test.sh`, `docs/testing.md`, `docs/exit-codes.md` and the CI comment follow; the lock check itself is unchanged. The `tests/linux-gate.bats` cases that held the lock through a real `crew-heavy` now use a shared holder made with `flock`.
- The scrub's email-literal boundary check now reads a NUL byte as a bad boundary on both sides; a NUL right before a listed address now counts (a tightening; a NUL after one already counted), and the check no longer prints bash's "ignored null byte" warning or the script's path. The locale tests in tests/scrub-allow.bats fail instead of skipping in CI when the host lists no UTF-8 locale.
- `push-gate/gh-target-hook.py`: the one allowed `gh api graphql` mutation is adding an item to one set project (with no `--hostname` or `--hostname github.com`, and the command must not name `GH_HOST` at all, `GH_HOST=github.com` included (names hidden by quotes, backslashes or `$` are counted; a `GH_HOST` exported earlier in the shell, or built by expansion, is not seen); a `GH_HOST` exported earlier in the shell is not seen) (`contentId` may be a variable); a `(` or `)` inside quotes in a `$(...)` body is read as text; a `-R`/`--repo`/`--org` value or URL selector is read up to its first `<` or `>`, so text that names `-R Exploded-views/<repo>` passes. Every earlier refusal still refuses, and `docs/push-gate.md` and the mutant spec follow. Text that names a gh write with no target or an out-of-org target is still refused wherever it appears; a command the hook refuses goes to the owner, and the file route (write the text with a file tool, then append the file) is only for a command the owner named. `gh` followed by a word that is no gh group, configured alias or installed extension is no longer a gh call, but only when the whole gh segment is plain (literal words of letters, digits and `. _ - / = : ,` or quoted strings with no `$` or backtick, and no redirect, glob, brace, tilde or `$`; any other segment gets the old check, unchanged); known false refusals this brings back: prose where `gh` is followed by a word in a segment with a glob, a redirect or a `$` (a grep pattern, a placeholder in angle brackets, an HTML heredoc body, an in-org issue create whose body prose trips the rule; a descriptor dup such as `2>&1` is a redirect too). The loosening applies only to the bare command word `gh`, so a path-qualified gh gets the old check; a config name hidden by quotes, a backslash or a `$`-quote turns it off too, as does a command that changes `PATH` (an assignment, `+=`, `env PATH=`, `export` or `declare` of it) or defines an alias or function named `gh`, for the whole command; a name built by expansion is not seen (aliases from `config.yml` in `$GH_CONFIG_DIR`, `$XDG_CONFIG_HOME/gh` or `~/.config/gh`, extensions from `$XDG_DATA_HOME/gh/extensions` or `~/.local/share/gh/extensions`; an unreadable or unparsable config fails closed). An alias defined anywhere the hook does not read passes unchecked. A command that sets gh's config or data dir, or HOME, or writes `config.yml`, or sets an alias or installs an extension, gets the old check for every unknown word; a program copied into gh's extensions dir and then run is not seen (as any program that runs gh is not seen). A `config.yml` that names `aliases` anywhere but one plain top-level `aliases:` line, or holds any top-level key that is not a plain name, or is an indented document, fails closed, and a command that mentions gh's config or data path (`.config/gh`, `share/gh`, or a path ending in `.config` or `.local/share`; `/./` and runs of `/` are collapsed first) anywhere except as a plain argument of a bare-name reader (no path: `ls`, `cat`, `grep` ...) gets the old check for every unknown word (in a reader only a redirect target counts); a write to gh's config or data dir through a glob in the directory part, a variable path, or a `cd` into the dir followed by a relative write is not seen (`>|` makes a segment not plain) (obfuscation, out of scope as in the threat model). This guard reads shell and YAML the way a habit-level check can; a command crafted to parse differently for the hook than for bash or gh (a parser differential) is out of scope, as in the threat model. A backtick never closed inside a quoted word read again as a command line is read as a blank (the rest is still checked); at the top level it is still refused. Known false refusal: a `$(` never closed inside a quoted word that the hook reads again as a command line (a quoted word holding `gh` or `$(`) is refused, so `echo '$('` or a single-quoted regex holding `\$\(` and `gh` is refused. gh's own top-level commands, built-in aliases and help topics (pinned to gh 2.103.0) are never unknown words, and the unknown-word rule holds only while the first `gh` on `PATH` is 2.103.0 or older: with a newer gh, an unreadable version or no gh, unknown words are checked as writes again until the list is updated (false refusals return, nothing slips through).
- `push-gate.sh install` now refuses to set a global core.hooksPath unless `--global-hooks` is given; `--repo-hooks-only` installs for per-repository hooks (the changed default is that install refuses without one of the two flags). A global core.hooksPath makes git skip every repository's own hooks, so a clone that relies on its own pre-push hook was refused after an install. `--global-hooks` with `--repo-hooks-only` is a usage error.
- `push-gate.sh shim REPO` on a repository with no `core.hooksPath` of its own now exits 1 ("not gated") unless the global `core.hooksPath` is the gate, instead of reporting it covered; `install --repo-hooks-only` records a `mode` file, and `--doctor` and `status --json` treat that install as healthy while listing each ungated repository.
- `push-gate.sh shim REPO` no longer writes into a hooks directory that comes from another tool's global `core.hooksPath`: `shim` only edits a hooks directory the repository's own config sets, or one inside the repository; any other is refused as "not gated" (exit 1, nothing written), with or without `--yes`.
- `run-approved-packet.sh` (`--check` and the real run) refuses a packet whose PACKET.md has no `Global settings:` section, or whose INSTALL makes a global change (`git config --global|--system`, `defaults write`, `launchctl`, `crontab`, a write to a settings.json) that section does not name; it also detects `--global-hooks`, `*-hook.py --install`, `git -C/-c`, and escaped or attached forms (`\git`, `settings.json>file`, `settings.json&`); INSTALL lines may not end in a backslash (a packet with a continued line is refused: write each command on one line), and each line is read as written, with separators inside quotes removed, and split only at the top-level `; & && || |` (a nesting-aware reading: a separator inside a quote, `$(...)` or backticks does not split, so `git -C "$(cd .. && pwd)" config --global ...` is seen); a line with an unclosed quote, `$(` or backtick is refused; a line holding `git`, `config` and a global scope that the lint cannot place (for example `g=git; $g config --global ...`) is refused as "git config --global" unless that is declared; comments are read too, redirections (`2>&1`, `>&2`, `&>`) are kept whole, and abbreviated `--g`/`--glob`/`--s`/`--sys`/`--inst` flags count. A lint, not proof.
- `docs/push-gate.md`: states the no-bypass hook's `git config` read rule (a read flag counts only when every word before it after `config` is a known no-argument option written in full, and never after `set`, `add` or `replace-all`; otherwise a hook key with a value after it is refused).
- `pins/herdr.env` moves the herdr pin to the Exploded-views fork release `v0.9.5-ev.3` (new per-target sha256 values; `HERDR_VERSION` stays 0.9.5).
- `tools/export.py`: the refusal hint for a short `<repo>#N` reference names every repo on the public list, built from it. A `herdr#N` short reference passes the check (the check exempts a repo by name, whatever the owner), and the private-repos list can't catch a private repo that shares a public repo's name.
- README: the quickstart clones the `v0.1.0` tag.

## [0.1.0] - 2026-11-09

The first tagged release. Its earlier draft was first exported, untagged, to the public repo on 2026-10-24.

### Changed

- `tools/heavy_lock.py`: `proof()` also accepts a hold verified through bitc: `BITC_JOB` must name a holder in the heavy,
  gate or bench pool (per `bitc status --json`) whose pid is this process or one of its ancestors; any doubt falls through to
  the unchanged flock checks. The bitc binary is only `~/.local/bin/bitc`, checked for ownership and mode, hashed against
  the record `install.sh` now writes to `~/.local/share/crewkit/bitc.sha256`, and run with explicit `--state-dir` and
  `--config` and a scrubbed environment; `BITC`, `PATH` and `BITC_DIR` count only behind the test switch. `--config` is always passed, and an absent or unsafe bitc host file refuses the hold with a reason; `install.sh` fixes the record's and a new `~/.local/bin`'s modes whatever the umask. This lets the heavy-job wrapper drop its exclusive `heavy.lock`, so bitc's pools give the concurrency.
- `tools/export.py`: the Exploded-views fork of herdr is on the public repo list, so the README and `pins/herdr.env` links to it pass the export check.
- `install.sh` installs herdr from the Exploded-views fork release `v0.9.5-ev.2`: a per-target tarball checked against the pin and the release's `.sha256` file (the bare-binary path is gone). `pins/herdr.env` gains an optional `HERDR_VERSION` (the fork's binary still prints `herdr 0.9.5`), and `tools/lint-skills.py` allows it.
- `crewkit owner send`: the sender `mc-notify` runs for owner pushes. It delivers
  through `yo-human notify --json` (a Bark form with a rule, level and optional note, and an ntfy
  form with the entry alone), reads only the configured channel's result, and prints one line for
  `mc-notify`: `sent -`, `unknown -`, `failed -`, `refused config`, or `sent - config` and
  `unknown - config` for a yo-human config problem (exit 78); an outcome that may have sent is
  `unknown -`, so mc-notify never resends. New file-only `owner_send.*` settings (the yo-human binary, the level
  names, the channels read and `owner_send.ask`), a new `owner` group word in the dispatcher.
- `pins/bitc.env`: bitc v0.1.0 to v0.1.4, the release the heavy-pool cutover installs. Each of the four
  tarballs was downloaded and hashed here, and the hashes match the release's own `checksums.txt`.
- `pane-ask` is bridge to bridge only (exit 45, NOT-A-BRIDGE, new in `docs/exit-codes.md`): it
  refuses, before calling the node, a caller that isn't this host's bridge, a target that isn't
  the other node's configured bridge, and any local target. On one host, sessions use
  `SendMessage`; the one local case is a watch daemon (a caller with no `HERDR_PANE_ID`) waking
  its own host's bridge. `--read` follows the same rule. New per-node setting `nodes.<name>.this_host: true` (this host's own nodes; a local node runs the local herdr with no ssh). A guard rail,
  not enforcement: a caller can claim another pane or unset the variable; real enforcement waits
  on a herdr feature. The docs, the `herdr` skill (a started session is briefed with
  `SendMessage`) and the front-door design say the same.
- README: a theme-aware banner, a quickstart verified against the installer (dry run, then
  `--only bitc --only plugins`; claude-memsync's bootstrap flags are in `docs/install.md`), the
  installer's guarantees, Mermaid diagrams of the installer and of a crew on one host, a
  roadmap and the project family. The contributing rules and repo layout move to
  `CONTRIBUTING.md`, and the rtk notes to `docs/rtk.md`.
- The scrub's default denylist path is `~/.config/crewkit/denylist.txt`.
- Manifests and skills no longer link to a hosting org; docs use placeholders.
- `host-safety`: bitc's exit 64 is "refused, fix the call" and 69 is "unavailable, stop and
  report" (it said 69 meant refused).
- `session-bootstrap` is folded into `orchestrator` as `orchestrator/new-session.md`; the plugin
  has one skill fewer.
- Estimates: the rules fragment and the `orchestrator` skill base estimates on measured
  merge velocity (`velocity_file`), quoted in hours with gating waits listed separately.
  New eval `orch-estimate-hours`.

### Security

- Denylist class tags: a line whose tag keyword was spelled `#CLASS=`, `#Class=`, `# class=`,
  `#class =`, with a VT, FF, NBSP or U+2003 inside it, or with nothing before it (`term#class=x`),
  was read as no tag, so the whole line became the regex and its term went unchecked while the
  scrub printed "clean". Both `tools/scrub.sh` and `tools/export.py` now refuse any `#`, spaces,
  tabs or non-printable-ASCII characters, `class` in any case, the same again, `=` that isn't
  exactly a well-formed tag, as a malformed class tag naming the line number only. Well-formed tags
  and unknown classes are unchanged.

Hardening from the Opus review of the gate stack (linux-gate@d9834b4), before any of it shipped:

- Push gate: gitleaks runs on `git log -p` piped to `gitleaks stdin`, with the gate's own config
  (`push-gate/gitleaks-rules.toml`, default rules, nothing allowed), every `GITLEAKS_*` variable unset
  and `gitleaks:allow` ignored, so a repository's `.gitleaks.toml`/`.gitleaksignore` can't switch
  it off. Both scans read diffs as text (no textconv, no external diff, `-diff` attributes
  ignored), merges' own changes, annotated tags (nested too), non-ASCII paths unquoted, and
  replace refs and the log encoding have no effect. A new branch is scanned down to what the push
  URL lists (`git ls-remote`), not the local tracking refs. The effective `core.hooksPath`
  (includes, `includeIf`, `config.worktree`, each linked worktree; empty is a FAIL) is what the
  doctor and `install-hooks.sh` read. The log drops a URL's credential; install switches in
  atomically and restores the old gate on failure; gitleaks's sha256 is also recorded inside the
  gate; doctor-watch treats a crash as an error; `--doctor` gains an `exempt` line (counts and a
  fingerprint, never patterns). Local-path pushes skip the gate only on `$HOME`'s device outside
  synced folders. sha256 repositories, receive-side hooks and escaped schedule templates are
  handled.
- No-bypass hook: also refuses unsetting or hiding the global `core.hooksPath` (`--unset`,
  `--remove-section`, `GIT_CONFIG_GLOBAL`/`HOME`/`XDG_CONFIG_HOME`… for git, `env -i`/`-u`), an
  alias that runs a refused command, `commit-tree`/`send-pack`/`http-push`, `SKIP=`, writes to a
  git config file naming `hooksPath` or `[include`, a command it can't parse (a nested
  word only when it could run git: prose like `echo "don't (x)"` passes), and nesting deeper
  than three. It reads commands as bash does (line continuations, `$'…'`, comments, heredocs
  checked as commands unless they are a git/gh message), and no longer refuses `-am`, `-F`,
  `--message=`, heredoc commit messages, `gh --body`, `git log --grep commit -n` or a redirected
  `git config` read.
- CI secrets scan: the config and ignore file come from `tools/secrets-scan.sh`, never the
  scanned tree (a tree holding either fails); history is read as text, merges included (`-m`).
  gitleaks is pinned (v8.30.1, the four hashes unchanged).
- `tools/linux-gate.sh`: the whole run is bounded by `LINUX_GATE_TIMEOUT` (default 7200 s; the
  running step's container is killed by name, summary.txt gets `timeout STEP`, and the gate
  fails). The native checks run first, on the clone as cloned; the host writes summary.txt from
  the container's own step lines and confirms the head line; the scrub records its rc; images
  run with `--pull never` (the `IMAGE` override is gone); a relative OUTDIR works.
- `tools/linux-gate.sh`, trust and interruption: the secrets step now runs the gate's own
  `tools/secrets-scan.sh` (the pinned, sha256-checked gitleaks, the gate's config, every ref and
  merges' changes, `gitleaks:allow` ignored, every `GITLEAKS_*` variable unset, a clone holding a
  `.gitleaks.toml` or `.gitleaksignore` refused) instead of a bare `gitleaks git`, which took its
  config from the branch under test. The scrub, `coverage.sh` and `coverage-floors.py` are also
  the gate's copies, run against the clone (`LINUX_GATE_TOOLS` names another directory for them,
  for the tests, and it must be absolute); no code of the branch runs on the host: `coverage.sh`
  finds bats through its own `get-bats.sh` and runs python with `-I`, shellcheck ignores the
  clone's rc file, and the scrub exempts `tools/scrub.sh` only when it is byte-identical to the
  running scrub or a known reviewed version (read from the running script's directory). On exit,
  and on INT, TERM or HUP, the gate kills its named containers (`docker kill`, errors ignored)
  before removing its work directory, instead of leaving them running outside the heavy lock.
  A branch that tracks anything under `.cache` (a committed symlink there could steer the gate's
  host-side writes and an `rm -rf` outside its work directory) is refused with a `cache rc=1`
  summary line, and `coverage.sh` refuses a `.cache`, `.cache/coverage` or log that is a symlink.
- `tools/linux-gate.sh`, interface: `LINUX_GATE_TEST_TIMEOUT` (default 300 s; reaches the
  container's bats and kcov as `BATS_TEST_TIMEOUT`); `LINUX_GATE_MUTANTS_ONLY=1` with
  `LINUX_GATE_BASE=<summary.txt of a passed full run of the same head>` runs only the mutation
  specs. A mutants-only summary has `mode mutants-only base-sha256=HASH` as its second line: a
  reader of a summary (the lander) must check line 2, and a `mode` line there means it is not a
  full run. `tools/coverage.sh` now covers `push-gate/`, takes `KCOV_NAME` (the container's
  name, so the gate can kill it) and passes `BATS_TEST_TIMEOUT` through; CI's shellcheck covers
  `push-gate/` too.
- `tools/mutate.py` gives every suite run a short `BATS_TEST_TIMEOUT` (`MUTATE_BATS_TEST_TIMEOUT`,
  default 45 s), so a mutant that hangs a test costs seconds, not the file's 120 s or the gate's
  300 s (the watcher specs' mutant phase was about 1h45m on the heavy lock). It refuses a
  symlinked target or a link leaving the tree; the heavy-lock check
  takes home from the password database and is documented as advisory. The markdown lint checks
  the staged copies, every path literal.
- Heavy lock: `tools/heavy_lock.py` is the one guard for the mutation runners and the Linux gate,
  and it now accepts a `crew-heavy run` hold (heavy.lock shared plus a held heavy.slot1/2 beside
  it) as well as an exclusive one (`bench`, a raw flock); before, a run with the other slot busy
  was refused. It never calls flock on an inherited descriptor (that converts a held lock, and on
  Linux a failed attempt can drop it): it opens fresh descriptors to probe, and releases each
  probe at once. It applies only where `~/.local/state/crew` exists (CI, containers and public
  installs pass as unguarded), so the CI and gate-token acceptances are gone; the lock path is the
  user-only `heavy_lock` setting, which moves the lock but can't disable the check;
  `CREWKIT_HEAVY_LOCK` works only with `CREWKIT_HEAVY_LOCK_TEST=1`. New launcher tests prove
  `tools/linux-gate.sh` starts its container only under a crew-heavy, bench or raw-flock hold.
  The `heavy_lock` lookup runs `/bin/bash --noprofile --norc` with a minimal environment (the
  caller's `BASH_ENV`, exported functions and `PATH` can't redirect the lock), reads only the last
  output line, and any failed lookup or bad value refuses instead of passing as unguarded. The
  refusal names the lock it checked; the container no longer gets the unused
  `CREWKIT_HEAVY_LOCK_HELD` token.
  A user file that settings.sh would skip (writable by others, not yours) refuses instead of
  passing as unguarded; a user file without a `heavy_lock` key needs no bash; the shell callers
  run the check as `python3 -I`. A symlinked `~/.claude/crewkit.md` is checked as the link and as its target, so
  a link settings.sh would skip refuses too.
  Any `heavy.slotN` counts as a slot (a `crew-heavy run` in slot 3 is accepted), not just the first two.

### Added

- `tools/linux-gate.sh` and the local-gate holds (`tests/mutants/local-gate.txt`, the mutation specs
  that left CI's matrix for its time limit). Each hold is its own mutants-only claim:
  `LINUX_GATE_MUTANTS_ONLY=1 LINUX_GATE_HOLD=N tools/linux-gate.sh BRANCH OUTDIR` (no SPEC) runs
  the tokens of the Nth hold (blank and `#` lines not counted) as the SPECs, one step
  `mutants-NAME` each (`NAME.json@KofN` passed on to `tools/mutate.py` as it is), and ends the
  summary's mode line with `hold=N/M`; a bad N, a SPEC beside it, `FULL=1` or no
  `LINUX_GATE_MUTANTS_ONLY` is exit 64 (N past M also leaves a failing `holds` line in
  `summary.txt`). A plain or `FULL=1` summary gets a `holds M` second line, which is what a
  lander takes M from (docs/testing.md has its check). `tools/linux-gate.sh --holds BRANCH` (a
  branch, tag or full SHA) prints M and runs nothing. The list is read at the gated head by git
  (no replace refs, no caller pathspec or object-directory settings), never from the caller's
  tree, and checked in every run: the lint's grammar; each `NAME.json` a regular file under
  `tests/mutants`; no entry there with an `@` in its name; without the file, `tests` and
  `tests/mutants` plain directories; no NUL byte or CR. A failure exits 1 before anything runs,
  naming the line number of the file only and leaving a failing summary. A plain run given SPECs
  notes on stderr that a non-empty list was skipped. A clone whose work tree is not the head
  (two paths that differ only in case collide on a case-folding filesystem) fails closed
  (`checkout rc=1`); a mutants-only run needs a base with exactly one `holds M` line equal to the
  head's M, and a base that is its own OUTDIR's `summary.txt` is refused before any refusal can
  overwrite it. The holds tests moved into
  `tests/linux-gate-holds.bats` (setup shared in `tests/linux-gate-helpers.bash`), with their
  mutants in `tests/mutants/linux-gate-holds.json` and `linux-gate-holds-run.json` (two specs,
  so each fits a CI job).

- `tools/scrub.sh` denylist classes: a line may end in a space and `#class=<name>`, and `--private-infra`
  skips only `class=crew-host` lines while every other line and all secret and personal rules still
  run. It refuses (exit 2, fixed message, no URL) unless every git remote is on the user's
  private-remote file (`~/.config/crewkit/private-remotes.txt`; `@no-remote` allows no remote). An
  untagged or unknown-class line applies everywhere; a malformed tag fails the scrub by line
  number. See docs/testing.md.

- `tools/scrub.sh` now refuses (exit 2, fixed message) a denylist or private-remote list whose real
  path is inside the repository being scanned, in a plain scrub and in the pre-commit hook too,
  since the change being scanned could edit the list. A home directory that is itself a git repo and
  holds the list will hit this: keep the lists outside any repository you scan.

- `tools/linux-gate.sh` and `docker/`: the local CI-equivalent gate moves into the repository
  (from a shared, unreviewed script), with its three image recipes (bases pinned by digest; the
  kcov one is now the file CI builds). It runs as the caller's uid, needs the heavy lock, checks
  the image's locale, and exits 1 naming any failed step.

- CI job `secrets`: gitleaks over every commit on every ref with the pinned, sha256-checked
  build (`./install.sh --only gitleaks`, then `tools/secrets-scan.sh`), on every push and pull
  request, next to the scrub's secret rules. It fails closed: if the pinned binary is missing or
  changed (`pins/gitleaks.env` pins v8.30.1), or the clone is shallow, it fails rather than pass.

- `push-gate/no-bypass-hook.py`: a Claude Code PreToolUse Bash hook that refuses `-c
  core.hooksPath=…` (any form), `GIT_CONFIG_PARAMETERS`/`GIT_CONFIG_KEY_<n>` naming it,
  `--no-verify`, and `git commit -n`, and says that only the owner may bypass; `--install [--yes]`
  adds it to `~/.claude/settings.json` beside existing hooks, once, with a backup.

- The push gate (`push-gate/push-gate.sh`, [docs/push-gate.md](docs/push-gate.md)): a host-wide
  pre-push hook, installed through a global `core.hooksPath` dispatcher that chains each
  repository's own hooks. It refuses a push whose new commits, pushed tree, paths or branch name
  hold a private denylist term, or whose commits hold a secret (gitleaks, which must match the
  sha256 recorded at install). It fails closed: any git or grep error refuses the push ("gate
  error: refusing push"), and every place where an empty result could read as clean is listed
  with its own test. `install [--yes]`, `status --json`, `--doctor` (one `<check-id> <ok|FAIL>
  <detail>` line per check), `gate-check [REPO]`, and `shim REPO [--yes]` for repositories with
  their own `core.hooksPath`. Settings `push_gate.*`, all user-only.
- The pre-commit hook (and the pre-commit framework config) runs markdownlint-cli2 0.18.1 on
  staged Markdown (`tools/lint-markdown.sh`), so a doc can't land lint-red; with staged
  Markdown and no `npx` it refuses the commit.
- `install.sh` step `gitleaks`: the push gate's pinned gitleaks, verified like bitc (pin,
  the release's checksums file, `gitleaks version`), into `~/.local/share/crewkit/gitleaks/`
  with the binary's sha256 recorded beside it. `pins/gitleaks.env` pins no release yet.

- Mutation specs may carry `"local_gate_only": "<reason>"` to leave CI's `mutants` matrix when
  they take too long for its time limit. The spec must be held in the new
  `tests/mutants/local-gate.txt` (whole, or as `NAME.json@KofN` slices that together cover it), and
  `tools/lint-skills.py` checks the tag, the hold list and the matrix against each other.
- `tools/scrub.sh` exact-value allowlist: `.scrub-allow` at the repo root lists
  `sha256:<64 hex>  <rule>  <reason>` lines, and a finding is exempt only when the hash of its exact
  matched value is listed for that rule (per match, never per path or pattern). The denylist can't
  be allowlisted, and a malformed line fails the scrub closed, naming its line number only.
  Only the `long-hex` and `uuid` rules can be listed. `--history` honours the file at HEAD; a tree
  scan reads the index. Changes to `.scrub-allow` need human review. See docs/testing.md.

- `public-watch` (crew-orchestrator) and `tools/check-watcher-settings.py`: a public-repo watcher
  that reads no stranger's text. GET-only, field-selecting reads; one content-free line per item,
  with URLs built from validated numbers and a sanitized title only for OWNER, MEMBER or
  COLLABORATOR items; and a check that a watcher's settings allow no write tool.
  `tests/watcher-injection.bats` runs both against injection fixtures for any list of repositories.

- The `crew-nodes` plugin (a preview the installer doesn't install): cross-node tooling layered
  over herdr. Its first tool, `pane-ask`, sends one message to an agent session on another
  machine, where `SendMessage` can't reach, with `herdr agent prompt --wait` (over ssh, or a saved
  herdr machine profile), then prints only the reply; `--read` prints a session's tail. It never
  sends to a node's lead panes (as typed or as herdr resolves the target), and never resends
  after a timeout. Settings `nodes.*`, all user-only: read from `~/.claude/crewkit.md` alone
  (a new `CREW_USER_ONLY` list in `lib/settings.sh`), never from a project or `CREWKIT_*`. `tools/lint-skills.py` accepts a plugin whose only content is an executable in `bin/`.
- `tools/export.py` copies its own files (the tool, its lint and their tests) verbatim, and a
  test checks that exporting the repo changes Markdown prose only. The export had dropped a
  fixture from the public copy of its own tests, which let a mutant live there.
- CI runs install.sh's dry runs under bash 3.2 on Linux (`bash32`, the `bash:3.2` image pinned
  by digest) on every PR. The `macos` job and the `mutants` matrix are off while the repo is
  private, and `ci-ok` accepts their skip only then. `tools/check-workflows.py` fails a macOS
  job without the `if: ${{ !github.event.repository.private }}` guard.

- `install.sh` pins claude-memsync v0.3.0-ev.1 (Linux and macOS, amd64 and arm64), accepts a
  pre-release tag suffix, and refuses an unpacked `claude-memsync` whose `version` isn't the
  pinned tag before running its bootstrap.
- `install.sh` installs bitc on macOS too (bitc ships darwin builds since v0.1.0), checks the
  release's `checksums.txt` lists the pinned hash, and refuses a binary whose `bitc version --json`
  isn't the pinned release with `"release":true`, leaving any existing bitc in place.
- Coverage covers the plugins' bash scripts, not just `install.sh`. It runs in its own CI job
  on a kcov image derived on the runner (the pinned digest plus git and jq from a dated Debian
  snapshot, never pushed), over every suite except `docs.bats` and `settings.bats`, and prints
  each file's percentage so new floors can be set from CI's first measurement.
- Python coverage in the same CI job: coverage.py (pinned by sha256, installed on the runner)
  measures the plugins' Python tools while the bats suites run, with floors in the same ratchet
  file (`tools/coverage-floors.py` takes several reports).
- The repo becomes **crewkit**: the marketplace is renamed `crewkit` (was `agent-toolkit`) and
  now also lists `memory-notices`, the hooks-only plugin for claude-memsync's shared index and
  change notices.
- `install.sh` skeleton (dry run by default, `--yes`, `--only`, bootstrap flags after `--`)
  and stub release pins in `pins/`. The plugins step works; the bitc and claude-memsync steps
  are skipped until releases are pinned.
- `docs/install.md` and `docs/getting-started.md`.
- Skills: `herdr` and `using-bitc` in agent-practice; `using-memsync` (a draft) in
  memory-notices. Eval cases for each.
- `tools/lint-skills.py` checks plugin hooks and the pin files, and accepts hooks-only plugins.
- CI: shellcheck and an installer dry run.
- install.sh fetches and installs the pinned bitc and claude-memsync releases: https only,
  sha256 checked before unpacking, safe unpacking (no absolute paths, `..` or links), pin
  files parsed rather than sourced, bootstrap exit 3 passed through, and an edited rules file
  backed up. Pins gain a `*_URL` key; bitc's list Linux targets only.
- Tests: a bats suite for install.sh (pinned bats-core), unit tests for the coverage tool, a
  mutation check (`tools/mutate.sh`), coverage under a digest-pinned kcov image, and a coverage
  ratchet (`coverage-floors.json`, `tools/coverage-floors.py`). See `docs/testing.md`.
- `.github/CODEOWNERS` for review routing.
- `tools/export.py`: builds the public copy as a fresh one-commit export of a reviewed commit.
- `using-bitc`: a spent retry budget means report, not retry (eval-driven).
- memory-notices: `shared-index` shows a note only under a slug name (falling back to the file
  stem) and skips, with a count, notes whose file names aren't slug-safe, since notes come
  from other hosts. The change-notice hooks are a no-op when claude-memsync isn't installed.
- CI: actions/checkout v7.0.1.
- Setup docs: path inputs are written `$HOME/<…>` (a `~` inside quotes isn't expanded; the
  lint requires it), and install.md's bootstrap flags live in one `BOOTSTRAP_FLAGS` list so
  adding one never produces a second `--` (a bats test runs the page's own blocks).
- `lib/settings.sh`: one settings reader for every crewkit script (environment, the project's
  `.claude/crewkit.local.md` and `.claude/crewkit.md`, `~/.claude/crewkit.md`, then defaults),
  with `docs/settings.md` as its schema. The lint checks documented keys and byte-identical
  vendored copies; a lookup stays under 5 ms (one awk). `high_risk_areas` has no default: the
  setup agent proposes areas from the repo and the human confirms them.
- `crew-lanes` plugin (M1, in development): `lane-new` creates or reuses a lane's worktree and
  branch, writes the packet's exemptions, commits and pushes the lane note, and runs
  `lane.setup_hook`; `.lane/` scratch is ignored through the shared exclude, written once. The `lanes` skill starts here.
- The settings reader treats settings as code: the project search stops at the repository root,
  and a settings file not owned by you or world-writable is skipped with a warning (raised by an
  automated security review of `lane.setup_hook`). The file list is found once per directory and
  cached, primed when sourced, so ten lookups cost about 29 ms.
- `tools/perf.py` takes the best of 3 trials per scenario, so load from other sessions doesn't
  fail a budget while a real slowdown still does.
- agent-practice uses crewkit's single `state_dir` (with `decisions.md` and `state.md` in it) in
  place of `log_dir`, `decisions_log` and `state_file`; the lint rejects the retired keys. Its
  default moves to `~/.local/state/crewkit`: set `state_dir` to keep an existing directory.
- `lane-land`: the gated lander for one lane's PR, under the shared landing lock: merge pause,
  PR state, the lane's recorded head, checks on the exact head, mergeability, the owner gate
  (every PR needs the owner until `high_risk_areas` is confirmed), `land.precheck_hook`, and an
  independent verdict for the exact head (records, or comments only from `review.reviewers`
  that name the full head and whose marker ends at a word boundary, newest by `createdAt`).
  Squash pinned with `--match-head-commit`, verified MERGED, recorded, labelled. A corrupt
  campaign state fails closed. The PR author's own comments never count, a verdict must name
  the full head SHA, a marker must end at a word boundary, and the state is written under a lock.
- `lib/verdict.py`: the one verdict implementation every lander uses (shared with
  crew-orchestrator's land-batch, so the landers can't drift apart), vendored by `tools/vendor-lib.sh`
  (was `vendor-settings.sh`) and lint-checked byte for byte. Fixes from the M1 review:
  only the first `Verdict:` line of a comment counts (a CHANGES comment that mentioned "Verdict:
  MERGE" later in its body approved); `<sha>.1.json` and `<sha>.02.json` are refused instead of
  colliding with real rounds; every JSON value in a record file counts, and every record at the
  top round must pass; the PR author's comments never count. One suite, `tests/verdict.bats`,
  over shared record and comment fixtures; `lane-verdict check` and `lane-land` call it. A record's
  round must be an integer: `"round": true` equals 1 in Python and is refused.
- `lane-land` (from the M1 review): the required check must come from `ci.workflow` when
  set; commit status contexts are read by their state (a failing one was silently ignored); a
  merge call that errors after merging is recorded, not reported as a failure; the pre-check
  hook has a timeout; a merged PR whose state or journal can't be written fails loudly after
  retries.
- `install.sh` exits 64 for usage errors, per the shared table (it used 2).
- `docs/exit-codes.md`: one exit-code table for every crewkit script, shared with
  crew-orchestrator. crew-lanes now uses 64 for usage and 65 for refused values (it used 2).
- `lane-verdict check` refuses a record whose implementer isn't the lane's, and any record
  whose body round disagrees with its file name (a faked tie); the shared fixture gains a tie
  case.
- `lane-refresh`: merges main into a lane PR in a temporary worktree and pushes only if the
  patch-id of the diff against main still equals the PR's own change; never force-pushes,
  verifies the push with ls-remote, and handles a PR stacked on a squash-merged parent by
  applying its own change onto main and retargeting it first. Distinct exit codes per outcome.
- `gh-write`: the one path for the lanes' GitHub writes (comments and reviews idempotent by
  header, capped bodies, labels, ready), serialised under a lock, spaced, retried and journalled.
  Its duplicate check captures `gh` output before grepping: piping into `grep -q` under
  `pipefail` fails when `gh` gets SIGPIPE, which would double-post (a deterministic test).
  `tests/stub-gh` keeps comments, reviews and labels on disk for the lane tests.
- Campaign state: lanes record their `implementer`, so a lander can check a verdict record
  against it, and `headSha`/`mergedSha` must be full 40-hex SHAs. The shared fixture is now a
  generator (`tests/fixtures/campaign-state.py`).
- Security: `lane-state` and `lane-verdict` pass settings keys and defaults to the reader as
  arguments; `lane-verdict` had interpolated a default built from another setting into shell
  text (found by an automated review; a hostile `state_dir` test now guards it).
- Review verdict records (`docs/review-verdicts.md`, shared with crew-orchestrator): one file per
  round per head, schema 1, accepted only at the highest round with verdict merge and a reviewer
  who isn't the implementer; `lane-verdict` writes and checks them, with a shared fixture
  generator. New settings `review.source`, `review.reviewers`, `review.verdict_dir`.
- The settings lint fails on a non-literal key (a variable or a wrapper's `$1`) unless the line
  says `# settings-keys: ...`; it found an untagged wrapper in `lane-state`.
- `lane-hygiene`: the deterministic clean-worktree check after every agent step, ported with its
  fixture tests (now in bats); it writes JSON in pure bash and makes one `rev-parse`, so it runs
  in about 18 ms against a 25 ms budget (the first version took 49 ms).
- `crew-orchestrator` plugin (M2, in development): `land-batch` lands several reviewed PRs on
  one batch CI run, built test first from 31 landing scenarios. Repo, checks and labels
  are all settings. It is a dry run unless given `--yes`, and exit codes follow bitc
  (64, 75, 78). New rules: nothing is batched until `high_risk_areas` is confirmed, and a PR
  touching a high-risk area lands alone, only with an independent verdict bound to its exact
  head. The verdict comes from an allow-listed reviewer's comment or a review-workflow record,
  never from the PR's own author. Owner gates also cover gated lanes and merge-pause
  exemptions. The `landing-queue` skill starts here.
- `lib/checks.py`: one "green on the exact head" for every lander, covering Actions jobs (the
  required workflow's newest run and every other workflow's) and commit status contexts. Nothing
  else red or pending may count. land-batch's landers use it and `lib/verdict.py`, and their own
  copies of that logic are gone.
- `lane-state` and `docs/campaign-state.md`: the campaign's shared `state.json` with a schema,
  written only under a lock through a temp file and an atomic rename, with a shared fixture for the writers' and readers' tests.
- `tools/mutate.py`: a generic mutation runner driven by `tests/mutants/*.json`, run in CI.
- Performance budgets: `perf-budgets.json` and `tools/perf.py` (test first) hold p95 budgets
  for shared-index (150 notes, under 100 ms), the guarded change hook with memsync absent,
  the installer's dry run, and a no-op plugins re-run; CI enforces them with headroom.
- install.sh's plugins step asks once what is already added and installed and skips it, and
  leaves a current rules file alone; a dry run makes no Claude Code calls. The perf budget
  caught the dry run at 1.5 s before that.
- Tests: a `none` helper replaces `! grep`, which bats doesn't enforce mid-test (four such
  assertions, one of them committed, asserted nothing). The coverage floor rises to 97.7.
- `tools/check-workflows.py`: a reusable workflow lint (GitHub-hosted runners only, no
  `pull_request_target`, every action pinned by SHA), with unit tests and its own mutation
  check, run in CI. Both mutation runners reject a mutant that doesn't parse.
- Public-export checklist: the hosted-runners rule, and fork-PR workflow approval for all
  outside collaborators right after the repo goes public.
- Setup docs are Inputs first and DRY: the README quick start, `docs/install.md` and
  `docs/getting-started.md` declare each value once and use `$NAME` in the steps. The lint
  checks it (declared, quoted and used placeholders; no bare `/path/to/` or `OWNER`; no
  repeated long literal or command), with unit tests. getting-started's settings step no
  longer overwrites an existing settings file.
- `evals/run_cases.py` and `evals/leakcheck.sh`: run eval arms with identical isolation and a
  fake shared-memory index, and check the output names no real notes.
- The scrub exempts the `<TOOL>_SHA256_<os>_<arch>` lines of `pins/*.env` from long-hex, and
  nothing else in those files.
- install.sh hands claude-memsync's unpacked release to its `bootstrap.sh --prebuilt-dir`
  (bootstrap installs the binaries) and cross-checks the release's `SHA256SUMS`.
- From the install.sh review: archives may hold only files and directories; an inherited
  `tmp` variable can't redirect the work dir; a failing command exits 1, never its own code;
  bash 3.2 (stock macOS) no longer trips on an empty flag list; rules backups never overwrite
  an earlier one; the plan doesn't echo bootstrap flags; flags after `--` are reported when
  the memsync step doesn't run; downloads time out and retry.
- The pin lint rejects duplicate keys and CR line endings, and requires a hash for every
  target a tool ships (bitc: Linux; memsync: Linux and macOS).
- CI: the coverage ratchet fails closed (merge base for PRs, the previous commit for pushes),
  kcov runs with no network on a read-only repo, a macOS job dry-runs install.sh on bash 3.2,
  and the mutation check runs the unmutated suite first.
- `agent-practice` plugin with eight skills: cross-session-messaging, orchestrator, landing,
  independent-review, host-safety, secret-safe-checks, crash-recovery, session-bootstrap.
- `rules/CLAUDE-fragment.md`: always-on rules to include from `CLAUDE.md`.
- Settings file with documented placeholders (`settings.example.md`) instead of hard-coded
  names, paths, check names and models.
- Plugin marketplace manifest.
- `evals/cases.json`: behaviour evals, including permission laundering and unquoted approvals.
- `tools/scrub.sh` (counts and file names only, private denylist, `--secrets-only` for CI,
  `--self-test`), `tools/lint-skills.py`, pre-commit config and hook installer.
- CI workflow with SHA-pinned actions.

### Fixed

- `tests/stubs/gh`: the issue-comments pages no longer use jq's internal `_nwise`, which jq 1.8 removed (it broke the
  comment-verdict tests on runners with jq 1.8). A test runs the stub's pages under the host jq.
- CI: the `install-mutants` job's timeout is 40 minutes (it hit 20 on the ubuntu-26.04 runner image).
- `lane-land`'s merge-pause gate fails closed: an empty, null, non-list or unreadable `mergePauseExempt` no longer
  exempts the PR (jq 1.6 exits 0 on `-e` with empty input), and a failed read of `mergePaused` is
  STATE-UNREADABLE (39), not "not paused".
- The Linux gate images (`docker/*.Dockerfile`) install openssh-client: `crewkit doctor` needs
  `ssh` and `ssh-keygen`, and without them its tests failed in every container run. The gate
  and kcov containers also get a passwd entry for the host uid, which `ssh-keygen` needs and
  the images lack.
- `tools/mutate.py`: a per-mutant timeout (optional spec key `mutant_timeout`, default max(60 s, 3x the
  baseline); a hung mutant, its process group ended TERM then KILL, is reported `TIMEOUT`, counted apart from
  the kills and fails the run. Every line is flushed. A kill names the first failing test
  (`[by: <test>]`, from bats TAP or unittest output).
- `tools/install-hooks.sh` works from a linked worktree, and refuses only a `core.hooksPath` set
  in the clone itself (`--local`); a global one (the push-gate dispatcher) chains to its hook.
- The Linux gate's shellcheck step checks what ci.yml's shellcheck job checks (`bin/crewkit`, `libexec/`,
  `push-gate/` and the shim as `sh`), so a hosted shellcheck failure can't pass locally;
  `tests/test_shellcheck_parity.py` fails when the two lists drift.
- Test fixtures, docs and a RED record no longer carry a private host label, a machine's temp path
  or a private note name.
- The push gate's gitleaks config is now `push-gate/gitleaks-rules.toml` (it was
  `push-gate/gitleaks.toml` in the untagged export).
- Tests that read an export-ignored doc skip in the public tree instead of failing, and a scrub test that took
  100 s is split into cases of about 15 s, so the mutation baseline fits its per-test timeout.
- The CI mutation job has a 90-minute budget and slices its big specs (`tools/mutate.py --slice K/N`; `--baseline`
  runs only the unmutated suites); the matrix lint accepts `NAME.json@KofN` entries on the hold list's rule.
- Two regexes (the denylist class-tag trigger in `tools/export.py` and the git message line in the no-bypass
  hook) no longer backtrack exponentially on a long run of tabs or `-C` options.
- The export checklist runs `tools/token-prefix-scan.py`, a scan for provider token prefixes that gitleaks's defaults lack (Tailscale for one); `.github/secret_scanning.yml` exempts two fake test fixtures from GitHub's secret scanning, and is the scan's exempt list.
