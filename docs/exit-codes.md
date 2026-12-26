# Exit codes

Every crewkit script exits with a code from this one table, so a caller (a session, a lander,
a workflow) reads the same meaning from every tool. The common codes follow bitc's convention,
and a meaning shared by two tools uses the same number in both. A script's own header lists
the codes it can return.

## Common

| Code | Meaning | What the caller does |
|---|---|---|
| 0 | Done (or already done). | Carry on. |
| 1 | A step failed (a git or gh call, a write). | Read the message; fix or report. |
| 64 | Usage: a missing or malformed argument. | Fix the call. |
| 65 | Bad data: a value was refused (a wrong type for a state key, a self-review record). Nothing was written. | Fix the value. |
| 75 | Try again later: a lock stayed busy, or a resource is starved. | Wait, then run the same command again. Never treat it as a failure of the change. |
| 78 | Config: a required setting is missing or invalid. | Fix the settings ([settings.md](settings.md)). |

A code of 128+N means the script was stopped by signal N (130 for INT, 143 for TERM).

## Landing

Shared by `lane-land` (crew-lanes) and `land-batch` (crew-orchestrator).

| Code | Verdict | Meaning |
|---|---|---|
| 2 | NONE-ELIGIBLE | A batch lander found nothing it may land. |
| 7 | MAIN-MOVED | The main branch moved during the run; nothing more was merged. |
| 8 | MERGE-FAILED | The merge call failed, or returned without the PR becoming MERGED. |
| 9 | PR-CHANGED | A PR's head changed, or it became ineligible or not green, while it was being landed. |
| 10 | STRICT-PROTECTION | Branch protection requires up-to-date branches, which the batch lander can't satisfy. |
| 12 | POST-MERGE-MISMATCH | After a merge, the main branch's parent or tree isn't what was checked. Stop and investigate. |
| 14 | VERIFY-FAILED | The post-deploy verification failed. |
| 20 | PARTIAL | Some PRs landed and some were skipped (each with its reason). |
| 30 | PENDING | Checks on the head are still running, or the required check hasn't passed yet. |
| 31 | RED | A check on the head failed. |
| 32 | DIRTY | The PR conflicts with its base. |
| 33 | NO-VERDICT | No independent verdict accepts this exact head ([review-verdicts.md](review-verdicts.md)). |
| 34 | NEEDS-OWNER-PRESENT | Owner-gated, or the project's `high_risk_areas` aren't confirmed, and the owner isn't present. |
| 35 | MERGE-PAUSED | Landing is paused and the PR isn't exempt. |
| 36 | LANE-HEAD-STALE | The lane's recorded head isn't the PR's head. |
| 37 | NOT-READY | The PR is a draft, or not open. |
| 38 | PRECHECK-REFUSED | The project's `land.precheck_hook` refused it. |
| 39 | STATE-UNREADABLE | The campaign state doesn't parse or breaks its [schema](campaign-state.md). Every gate fails closed. |

## Installer

| Code | Tool | Meaning |
|---|---|---|
| 1 | `install.sh` | A step failed. One case, in a dry run too: an installed tool is newer than its pin, or gives no version, and `--allow-downgrade` was not given ([install.md](install.md#no-silent-downgrade)). |
| 3 | `install.sh` | Paused: it needs a human. Either claude-memsync's bootstrap paused (do what it says, then re-run), or the memsync step paused before its bootstrap because no bootstrap flags were given after `--` (the other steps still ran; the note gives the command to finish). |
| 1 | `tools/install-hooks.sh` | The clone sets its own `core.hooksPath`; no hook written. |
| 64 | `tools/install-hooks.sh` | Usage: any argument but `--only commit-msg`; no hook written. |
| 1 | `tools/install-live.sh` | A step failed. The live script was not replaced. |
| 65 | `tools/install-live.sh` | Refused: a hash, a file or a folder is not what it should be. The live script was not replaced. |
| 74 | `tools/install-live.sh` | The live script was replaced, or may have been, and something failed after that (its last line could not be written, for one). Look at the live script before you go on; the message, if it could be written, says where the old one is. |
| 75 | `tools/install-live.sh` | Another install holds the lock on the live script's folder, or made an archive file of the same name in this second. |
| 78 | `tools/install-live.sh` | `INSTALL_LIVE_ARCHIVE` is not set or names no folder, `INSTALL_LIVE_LOCK_WAIT` is no number, or `flock` or a sha256 command is missing. |
| 128+N | `tools/install-live.sh` | Stopped by signal N. HUP, INT and TERM leave the old script. After another one, such as KILL, the live script is either the whole old file or the whole new one: compare its sha256. |

## Push gate

`push-gate/push-gate.sh` ([push-gate.md](push-gate.md)).

| Code | Command | Meaning |
|---|---|---|
| 1 | `hook` | BLOCKED: a finding, or a gate error (fails closed). Fix the commits; only the owner may bypass. |
| 1 | `install` | Refused: someone else's global `core.hooksPath` is set, `--global-hooks` is missing while the global `core.hooksPath` would be set (use `--global-hooks` or `--repo-hooks-only`), or the copy failed. Nothing replaced. |
| 64 | `install` | Usage: `--global-hooks` and `--repo-hooks-only` together, or an unknown argument. |
| 1 | `shim` | Refused: the repository has no `core.hooksPath` and there is no global gate, so it is not gated, or its only `core.hooksPath` is another tool's global one, which `shim` will not edit (the output names the route: `install --global-hooks --yes` or a repository `core.hooksPath` for the first case, a repository `core.hooksPath` for the second). Nothing changed. |
| 1 | `--doctor`, `gate-check` | At least one check is FAIL. |
| 2 | `--doctor`, `gate-check` | Their own error (settings unreadable, the root can't be listed, not a repository). |
| 78 | `install` | An owner step comes first (the denylist, or the verified gitleaks); nothing changed. |
| 1 | `record` | No record written, or a part is recorded but could not be joined to the others; the line says which. The reasons: not a work tree, no commit, a file not committed, the command failed or was stopped, the run changed the clone, a bad report, or the record could not be written. |
| 1 | `record-status` | No full record for HEAD's tree (or no commit). |
| 1 | `record-check` | The record is asked and not there or is of another command than the rule names, the rules file or the settings can't be read, or the commit isn't here. |
| 64 | `record`, `record-status`, `record-check` | Usage. |
| 1 | `doctor-watch` | A FAIL (`--doctor` exited 1 with FAIL lines); a failed notify keeps this code. |
| 2 | `doctor-watch` | The doctor's own error: any `--doctor` exit but 0, or 1 with FAIL lines (2, a crash's 127, a signal's 137 or 143). Never read as ok. |
| 78 | `schedule` | The gate isn't installed yet (`install --global-hooks --yes`, or `install --repo-hooks-only --yes`, first). |

## Land-ask check

`tools/gate/land-ask-check.sh` ([land-ask-check.md](land-ask-check.md)).

| Code | Meaning |
|---|---|
| 0 | Every check passed; the evidence is on stdout. |
| 1 | A review or a mutation log failed a check; `FAIL:` lines on stderr say which. |
| 2 | Usage (a bad SHA, a missing argument, options that don't go together, `--mutants-only` not first), or a bash older than 4. |

## Local run

`tools/local-run.py` ([testing.md](testing.md#one-local-run-in-parts)).

| Code | Meaning |
|---|---|
| 0 | The part passed (or `--plan` or `--list` printed). |
| 1 | No pass; the last line says why: the steps that failed, nothing to run, only skipped tests, or a repository that changed during the run. Also a bad table of seconds. |
| 64 | Usage: a bad option, a bad `K/N`, or `--part` and `CREWKIT_RECORD_PART` that differ. |
| 129, 130, 143 | Stopped by HUP, INT or TERM, after the running step and its children were stopped. |

## crewkit

The `crewkit` command and its verbs ([crewkit.md](crewkit.md)). A verb that changes state is a dry
run without `--yes`.

| Code | Verdict | Meaning |
|---|---|---|
| 3 | PAUSED | Owner-only steps were printed and not run (folder trust, secrets, the push-gate denylist, ACLs). Do them, then run the same command again. |
| 42 | DRILL-FAILED | The end-of-join drill failed in one of its parts (the report pull, the lead pane's status, or the page to the owner); the message names the part. |
| 43 | NOT-A-TERMINAL | `crewkit open` attaches to a node's lead pane, which is for the owner at a terminal; it ran without one and attached nothing. |
| 44 | TOKEN-REFUSED | A join token was refused: unknown, already used, expired, or issued for another node. |
| 45 | NOT-A-BRIDGE | A herdr pane prompt that the transport rule doesn't allow (`pane-ask` is the sender; `crewkit ask` hands its message to the local hub-bridge, which runs `pane-ask`): the caller isn't this host's bridge, the target isn't the other node's configured bridge, or the target is on this host. Across hosts only bridge prompts bridge; on one host sessions use `SendMessage`. A guard rail, not enforcement. |
| 64 | USAGE | A missing or malformed argument, or no such verb. |
| 69 | UNAVAILABLE | `crewkit status` could not read the owner API (`owner_api.url`): unreachable, a timeout, a non-200 answer, a body over 64 KiB, or one that is not the v1 shape. The node rows and the line `OWNER  status unavailable` are printed. The one exception to "with `--json` stdout is empty on every exit but 0": the document is printed, with `owner` set to `{"reachable": false}`. Nothing of the answer is printed. Check the API and the token, then run `crewkit status` again. |
| 75 | BUSY | A lock stayed held for `lock_wait_seconds`, or a host limit (`limits.*`) refused the work. Wait, then run the same command again. |
| 78 | CONFIG | A required setting is missing or invalid, or the machine isn't set up for the verb. One case: bash older than 4.4 (on macOS: `brew install bash`, and put it first on `PATH`). |
| 129, 130, 143 | SIGNAL | A verb that uses the result library ([json.md](json.md)) was stopped by HUP, INT or TERM (128 plus the signal number). The cleanup ran first, and with `--json`, once the first step has started, the result was printed as `failed`. |

## Node tools

| Code | Tool | Meaning |
|---|---|---|
| 1 | `pane-ask` | An ssh or herdr call failed (with `--status`, the `agent get`). If the send itself failed, the message may still have been delivered: read the target before sending again. |
| 40 | `pane-ask` | REPLY-TIMEOUT: herdr's wait ended with `timeout` or `agent_prompt_stalled`. The message may have been delivered: never send it again blindly; read it later (`pane-ask --read`). |
| 41 | `pane-ask` | BLOCKED: the turn ended at an approval or question dialog, which waits for the owner. The screen is printed. |
| 45 | `pane-ask` | NOT-A-BRIDGE: the caller isn't this host's bridge (the `bridge` of a node marked `nodes.<name>.this_host`), the target isn't the node's configured bridge (`nodes.<name>.bridge`), or the target is on this host (sessions there use `SendMessage`; the one exception is a watch daemon, a caller with no `HERDR_PANE_ID`, sending to this host's bridge). Applies to `--read` too, but not to `--status`, a read-only `agent get` that any caller may run. Nothing was called on the node. This is a guard rail, not enforcement: a caller can claim another pane or unset the variable; real enforcement waits on a herdr feature. |
| 64 | `pane-ask` | Usage, including `--status` or `--read` with a message, `--read` with `--status`, `--read` with `--prefix` or `--timeout`, and `--status` with `--prefix`, `--timeout` or `--lines`. |
| 65 | `pane-ask` | The target is one of the node's lead panes (`nodes.<name>.lead_pane`); nothing sent. |
| 75 | `pane-ask` | The agent was busy or blocked and stayed so; nothing sent. |
| 78 | `pane-ask` | A setting is missing or invalid, among others: `nodes.<name>.session` that isn't a herdr session name, or set together with `nodes.<name>.machine` (herdr doesn't combine `--machine` with `--session`), or missing for a node marked `this_host` when several nodes are. |

## Watcher tools

| Code | Tool | Meaning |
|---|---|---|
| 1 | `public-watch` | A gh call failed; nothing was printed for that run (never "nothing new"). |
| 1 | `tools/check-watcher-settings.py` | The settings allow a write tool, or miss a required deny. |
| 2 | `tools/check-watcher-settings.py` | Usage, or the settings file can't be read. |
| 0 | `watchline.py check` | Done, whatever it dropped (the count is on stderr). |
| 2 | `watchline.py check` | Its input can't be read. |

## Heavy queue

`tools/heavy_lock.py --queue --runner ABS_RUNNER [--expect SECS] SECS CMD...` runs the runner once it
holds the one queue slot of its lane ([testing.md](testing.md)). Waiters are admitted in arrival order,
per lane. `tools/heavy_lock.py --queue-status` prints one `running=` and `waiting=` line for each lane and
exits 0.

| Code | Meaning |
|---|---|
| 64 | Usage: `--runner` missing or not an absolute path, `--expect` or SECS not a whole number from 1 to 3600, no command, an argument given to `--queue-status`, or a bad test setting (test only). Nothing ran. |
| 75 | The slot cannot be taken: it is a link, a directory, a FIFO or another type, or another user's file; it is the heavy lock itself; the crew state directory is missing (the queue makes none); it could not be made, opened or locked; or the `heavy_lock` setting could not be read; the job lost its place in the line (its ticket was removed or replaced); a ticket could not be made (no space or permission, no hard links); or the guard file is the heavy lock itself. `--queue-status` also gives 75 when the directory is missing or the setting cannot be read. Nothing ran. |
| 127 | The runner could not be run (missing, not executable). |
| 130 | Interrupted (Ctrl-C) while waiting for the guard or the slot. Nothing ran. |
| any other | The runner's own exit code, passed through. A signal that ended it shows as 128 plus its number in a shell; a parent that is not a shell sees the signal itself. |

The queue's own refusals are the ones with a line starting `heavy_lock:` on stderr; the same codes without that
line came from the runner. A runner that checks the slot itself can refuse a `--queue` job; then
start a heavy job with your own wrapper that runs one heavy job at a time (called heavyq.sh here).

## Fileroute

`crewkit fileroute add | run | list` ([crewkit.md](crewkit.md#fileroute)).

| Code | Command | Meaning |
|---|---|---|
| 1 | `add`, `run` | The record directory or a temporary copy of the script cannot be made. (A record that cannot be read or written is a refusal, 65.) |
| 64 | all | Usage: a missing, repeated or unknown argument, or a `run` SCRIPT that is not an absolute path. |
| 65 | all | Refused, with one stderr line starting `crewkit: fileroute:`; nothing was written or run: the words are empty or do not name the item, the relay is not one that `fileroute.relays` lists (none by default), the record cannot be read or written, the sha is malformed or already recorded, the caller is the session the row names, no row matches the script's bytes, the row is used or names another session, or this pane has no session name (`HERDR_PANE_ID` unset, empty, not listed by herdr, or the pane has no name). |
| 75 | `add`, `run` | The `fileroute` lock stayed held. |
| 78 | `add` | A bad setting: a `fileroute.relays` entry that is not a plain session name. |
| any other | `run` | The script's own exit code, passed through. |

## Hands

`crewkit hands check | start` ([crewkit.md](crewkit.md#hands)).

| Code | Command | Meaning |
|---|---|---|
| 1 | `check` | A hand lacks a restriction, or cannot be read, or a `hands.empty_dirs` entry is missing or not empty. |
| 1 | `start` | The check fails (nothing was started), herdr failed, the new process was not seen, or it fails the check. |
| 64 | all | Usage: a bad name, model or worktree, or an unknown argument. |
| 78 | all | A bad or missing `hands.*` setting, or a system without `/proc`. |

## Lane tools

| Code | Tool | Meaning |
|---|---|---|
| 1 | `lane-hygiene` | The worktree is not clean (the JSON says why). |
| 1 | `lane-verdict check`, `lane-state get` | Not accepted / no such key. |
| 3 | `lane-refresh` | A merge conflict (files listed); nothing pushed. |
| 4 | `lane-refresh` | Merging would change the PR's diff against main; nothing pushed. |
| 5 | `lane-refresh` | The push didn't land on the remote. |
| 6 | `lane-refresh` | A stacked PR's parent isn't merged. |
