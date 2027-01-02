# Testing

crewkit is built test first: a failing test before the code, recorded, then the code that
makes it pass. Key safety lines also get a mutation check, and coverage can only move up.

## Run everything

```bash
tests/run.sh                                          # bats suite for install.sh
python3 -m unittest discover -s tests -p 'test_*.py'  # tests for the repo's Python tools (tests/test_repo_names.py runs the export's repo-name rule on the working tree, in seconds)
tools/mutate.sh                                       # mutation check (the suite, or for a downgrade mutant the test it names first, once per mutant)
tools/coverage.sh                                     # coverage under kcov, in its container
tools/coverage-floors.py --report .cache/coverage/bats.*/coverage.json
python3 tools/lint-skills.py                          # skills, manifests, hooks, evals, pins, setup pages
python3 tools/check-workflows.py                      # GitHub-hosted runners, no pull_request_target, SHA pins
python3 tools/status-brief.py CONFIG.json [NOW]       # render the redacted status page (tests/status-brief.bats; fails closed, exit 2)
python3 -I tools/token-prefix-scan.py DIR             # provider token prefixes in a tree (the export checklist runs it; exempt list: .github/secret_scanning.yml)
python3 -I tools/lint-internal-text.py                # text that must not reach the public repo (see Internal text)
flock ~/.local/state/crew/heavy.lock python3 tools/mutate-check-workflows.py   # the workflow lint's mutants
flock ~/.local/state/crew/heavy.lock python3 tools/mutate.py tests/mutants/*.json   # mutation checks (heavy: under the lock)
heavyq.sh 3600 python3 tools/mutate.py --slice 1/4 tests/mutants/export.json   # one interleaved slice of a spec (your own wrapper that runs one heavy job at a time (called heavyq.sh here))
heavyq.sh 3600 python3 tools/mutate.py --baseline SPEC.json...   # only each spec's unmutated suite
```

Each `tools/board/<name>/` folder's own tests (`test_*.py`) run in their own `python3 -I -m unittest discover -s tools/board/<name>`, one discover per folder, in CI and in `tools/linux-gate.sh` (its `board-tests` step); the step fails if any folder fails or none is found.

The suite needs GNU tools (`sed -i`, `sha256sum`), so run it on Linux. CI dry-runs the
installer under bash 3.2 (macOS's stock `/bin/bash`) on every PR, in the `bash:3.2` image pinned
by digest (job `bash32`); on a public repo it also dry-runs it on macOS itself.
Both jobs end with `tools/downgrade-cases.sh 3.2`, which dry-runs the rtk step with a fake
installed rtk that is older, newer, slow or hanging, since a dry run with nothing installed never
reaches the downgrade check. In `bash32` that shows bash 3.2, not macOS's own `sleep` and `ps`.

`tests/run.sh` fetches the pinned bats-core release into `.cache/` the first time
(`tools/get-bats.sh` tries a failed download up to 3 times and checks its sha256 before
unpacking). `tools/coverage.sh` needs Docker: it runs the bats suites under kcov, as your
user, unprivileged, with no network and the repo mounted read-only, and covers `install.sh` and
the plugins' bash scripts. `docs.bats` and `settings.bats` are left out, because kcov's trace
hook breaks under `bash -u -c`.

`tests/run.sh` sets `umask 022` itself, and `tools/coverage.sh` sets it inside the kcov container
(a container does not inherit the caller's umask), so a shell with umask 0002 runs the suite fine. Running bats directly (not through `tests/run.sh`) under 0002 makes the
permission tests fail, because the files they make are group-writable.

## One local run, in parts

`tools/local-run.py` is one command for the whole local run. It can run as N parts, so a slot that
other jobs share is never held for the whole run.

```bash
tools/local-run.py                  # everything
tools/local-run.py --part 2/8       # part 2 of 8 (or set CREWKIT_RECORD_PART=2/8)
tools/local-run.py --plan 8         # what each of 8 parts runs, and its estimated seconds
tools/local-run.py --list           # every step, and everything left out with the reason
```

Part 1 runs the quick checks first: the repo-name tests, the export self-test, the lint job's
checks that are not mutation runs, `ci.yml`'s shellcheck commands, and its scrub with the secret
rules. If one fails, the rest of
them still run and no suite starts. Then each part runs its units: every `tests/test_*.py` module
by itself, every `tools/board/*/` folder with tests, and its bats files in one `tests/run.sh` call.
A failing unit does not stop the others, and a part that finds nothing to run fails. Units are dealt out by measured seconds, with the rule of
`tools/bats-shards.py` (`tests/bats-times.json`, `tests/local-run-times.json`). A unit with no
entry counts as the median.

The script takes no slot or lock. Put each call through your own queue. It needs shellcheck, jq,
Node.js (`node` and `npx`) and the tools the suites use. It needs the network for the pinned bats and
the pinned markdownlint; in a private clone, that is each part.

It goes together with `push-gate.sh record` ([Local run records](push-gate.md#local-run-records)). `record` runs the script in a
clean private clone. The part reaches the script in `CREWKIT_RECORD_PART`, and the script writes
its `ran` and `left` lines to `CREWKIT_RECORD_OUT` when the part passes. The command words are the
same for every part, so the last part to pass joins them into the full record. So don't give `--part` to
the script there: `record` says which part, and a report of another one is refused. Eight parts, with
other jobs in between (`heavyq.sh` is your own wrapper that runs one heavy job at a time):

```bash
heavyq.sh 3600 push-gate/push-gate.sh record full --part 1/8 -- tools/local-run.py
# other queued jobs run here
heavyq.sh 3600 push-gate/push-gate.sh record full --part 2/8 -- tools/local-run.py
# and so on, up to
heavyq.sh 3600 push-gate/push-gate.sh record full --part 8/8 -- tools/local-run.py
```

A pass is positive. A bats run needs exit 0, one plan line, as many `ok` lines as the plan says, no
`not ok` and at least one test. A unittest run needs exit 0, `Ran N tests` with N at least 1 and a
last line `OK`. A missing tool fails the step and is named. Skipped tests are counted and reported.
A part in which every test was skipped fails, and so does a part with a bats file that holds no test.
The run also fails when the repository changes while it goes on. A failed step names each failed test,
then shows the last 30 lines of its output. Each step writes a log in a temporary folder that the run
names.

The last line names the plan, a sum of how the units were split, and the commit. The parts of one
run have the same plan: only then is every unit in exactly one of them. The report for `record`
starts with the plan, and `record` joins only parts that name the same one. By hand, compare them
yourself. A report left from an earlier run is removed at the start.

Left out, so a pass does not cover them: the mutation specs and `install.sh`'s mutants (long heavy
runs), coverage and its floors (Docker), the performance budgets (a busy machine fails them), the
looped lock race, the bash 3.2 and macOS jobs, the container gate, `tools/holder-image-test.sh`
(Docker), the private denylist (the push gate reads it, at the push), the scan of every commit (the push
gate scans what is pushed, not the whole history), a pull request's texts and the pushed commit
messages (they exist only in the event), the `shell` job's `install.sh`
dry run and bad usage steps, and the CI scope and `ci-ok` jobs.

## Writing bats assertions

Use the `none` helper from `tests/helpers.bash` to assert that something did **not** happen
(`none -q '^curl' "$CALLS"`). A bare `! grep …` only counts on a test's last line: bats
ignores a negated command anywhere else, so it would assert nothing.

In a `$'…'` string, a `printf` format or a `%b` argument, or an `echo -e` argument, spell non-ASCII bytes
as hex escapes, for example `$'\xe2\x80\xae'`, never as `\u` or `\U` escapes, which can stay literal
backslash text in a Linux container with no UTF-8 locale (`tests/docs.bats` fails on them in
`tests/*.bats`, `tests/*.bash` and `tools/*.sh`).

## How the install.sh tests work

Each test copies a small installer tree into a temp directory, with `install.sh` linked in,
an empty `$HOME`, and stub `curl`, `claude` and `uname` first on `PATH`. The `curl` stub
serves release archives the test built, and refuses to run unless the installer asked for
https only. Nothing touches the network or your real home directory.

## The required check

`ci-ok` is the one check meant to be required: a job that needs every other job, runs
`if: always()`, and passes only when every needed job's result is `success`
(`tools/ci-ok.py`), or `skipped` for a job that is off while the repo is private or by the
scope job's output (see Jobs that are off while the repo is private and Trimming the hosted
CI). It reads `toJSON(needs)`, never a plain list: the `scope` job must be in it with result
`success` and a `scope` output of `draft` or `full`, or ci-ok fails (there is no `docs` scope: it
is an unknown scope and fails). `draft` always fails (`ci-ok: draft: the full CI has not run
(mark the PR ready)`). Under `full` only an install-guarded job may be skipped, when the
`install` output is `false`, and a private-guarded job while the repo is private. The pass line
names the scope and the skipped jobs. `tools/lint-skills.py` fails if a job is
missing from its `needs`, so a new job can't skip the required check.

The ruleset that requires it, "main-ci", is currently disabled. Today main requires a pull
request (and blocks force pushes and deletion) but no status check. Enabling "main-ci" is the
owner's step, in the repo's ruleset settings. Until then the land evidence is the hosted `ci`
result at the exact head plus the local gate.

To check what protects main, use the rulesets API
(`gh api repos/<owner>/<repo>/rules/branches/main`), not the classic branch-protection API,
which doesn't see rulesets.

## Denylist classes and `--private-infra`

A denylist line may end in a class tag after a space, `#class=<name>` (`[a-z][a-z0-9-]{0,31}`); the tag is
not part of the pattern. An untagged line, or one with a class the scrub doesn't know, applies
everywhere (it fails closed). A malformed tag (bad name, two tags) is a malformed line: the scrub
exits 1 naming the line number only. A line that is only whitespace and a tag is a comment. The
separator is ASCII spaces or tabs only (read as bytes, in the C locale); `#class=` after any other
character that isn't printable ASCII, such as a Unicode space, is malformed, not a tag. So is any
variant of the keyword, with or without something before it: `#`, then spaces, tabs or characters
that aren't printable ASCII (NBSP, U+2003, VT, FF), `class` in any case, the same again, then `=`
(`#CLASS=x`, `# class=x`, `#class =x`, `term#class=x`), that isn't exactly a well-formed tag, since
the line would otherwise silently check nothing. `tools/export.py` reads tags
the same way, strips them, and never skips a class: its target is public.
A comment or blank line is ASCII spaces and tabs then `#` (or nothing), in both tools; any other space
before `#` makes the line a pattern. A denylist line ending in a carriage return (a CRLF file) is
refused as `line N: CR` in both tools, since the CR would make it match nothing. A denylist or
private-remote list whose real path is inside the repository being scanned is refused (exit 2).

The known classes are `crew-host` and `firm`; `firm` is never skipped by anything in the scrub or the export.

`tools/scrub.sh --private-infra` skips only `class=crew-host` lines. Every other denylist line and
every secret and personal rule still runs, and findings still show a rule, place and count only. It
is allowed only when every remote of the repo (fetch and push URLs, as git resolves them) is listed
in the private-remote file, `~/.config/crewkit/private-remotes.txt` (tests set
`$SCRUB_PRIVATE_REMOTES`): one URL per line, a trailing `.git` or `/` ignored, `#` comments, and
the line `@no-remote` to allow a repo that has no remote at all. Anything else counts as public:
an unlisted remote, a missing file, no remote without `@no-remote`. The scrub then exits 2 with a
fixed message and prints no URL. No network call is made, because the scrub runs offline in hooks
and containers; the list is the user's own statement of which remotes are private. It must be a
regular file (not a symlink) that you own and no one else can write, and git's legacy
`.git/remotes/*` and `.git/branches/*` definitions are refused, since `git remote` doesn't list
them. The check is made at scan time against what git resolves then: it can't see a later
`git push <url>`, a remote added afterwards, push-time config, an ssh alias to a public host, or a
listed repo made public later. If `--private-infra` leaves no active denylist pattern the scrub
warns (`active=0 skipped=N`), and under `--require-denylist` it exits 2.

With `--secrets-only` the denylist is off anyway, but the remote check still applies. With
`--history` crew-host lines are skipped in every version. With `--require-denylist` the file must
still exist. `--self-test` can't be combined with it (exit 2). A path that matches any denylist
line, crew-host ones included, is still not printed.

## Scrub evidence

A run that loads the denylist prints `scrub: denylist loaded: N patterns` on stderr, where N is
the number of pattern lines the scan uses (no blanks, comments or class tags; under
`--private-infra` without the skipped class). It prints the count only, never a pattern. A clean
run ends `scrub: clean (N denylist patterns, M files)`, M being the files scanned (the blobs, for
`--history`); the line always starts with exactly `scrub: clean`, which scripts such as the Linux
gate match on. With `--secrets-only` no denylist is loaded and no `denylist loaded` line is
printed; the clean line reads `scrub: clean (secrets only, M files)`. Without `--require-denylist`
a missing list still warns (`WARNING no private denylist found`) and the run can end clean, with
`(0 denylist patterns, M files)`: that line is the evidence that no private term was checked.
With `--require-denylist` a missing, unreadable or comment-only list still exits 1. Cite the
loaded count in land evidence, not only "clean". `tests/scrub-count.bats` covers it, and
`tests/mutants/scrub-count.json` is its mutation check.

## History scrub

`tools/scrub.sh --history` runs the scrub's rules over every commit reachable from any ref:
every blob (each version of each file, binary ones too); every full path in every commit's tree,
and in any tree a ref or tag points at directly (so a renamed file's old name, a path that
shares its content with another, a submodule entry and a name with a newline are all read);
every commit or tag header other than a well-formed tree, parent, author, committer, object,
type, tag or tagger line (a `mergetag` carries a whole tag); commit and annotated-tag messages (tags on any
ref, tags of tags followed); author, committer and tagger identities; and ref and tag names. It
prints rule, place and count only: a file's content is named by its blob SHA
(`history:blob <sha>`), never by a path that could hold a term. A full SHA of one of the repo's
own objects and GitHub's merge identity (exactly the local part `noreply` at the domain `github.com`) are allowed; a
path-based exemption (a pin file, `tools/scrub-known-versions.txt`) applies to a blob only if
every path it ever had qualifies. Versions of `tools/scrub.sh` itself are exempt from its own
rules only when their blob SHA is in `tools/scrub-known-versions.txt` (the lint checks the
current one is). A denylist with an invalid pattern, or none, fails the scan, and so does a git
command that fails mid-scan (exit 1). Not covered: reflog-only objects, such as a stash that was
never pushed (they aren't reachable from a ref), and text in UTF-16 (grep reads bytes). The
history is extracted in the C locale, so a name or header in Latin-1 or any other encoding
that isn't valid UTF-8 is still read, and a header holding a NUL byte is read as text. A commit
stored in another encoding (an `encoding` header) is also read as git shows it, re-encoded to
UTF-8, so a non-ASCII term in its message or names is found. Still not covered: with Latin-1
bytes and no `encoding` header, only ASCII denylist terms match (the bytes can't be told from
other encodings); tag messages are not re-encoded; and a non-ASCII denylist term loses case
folding when the scan runs under `LC_ALL=C`. Unicode normalization (NFD), homoglyphs and
Turkish case folding are out of scope.
`tests/scrub-history.bats` plants a canary in each place in a throwaway repo.

The history scan fails closed. Before it reads anything, it runs each extraction (identities,
tagger, tree paths) on a known commit, tag and tree entry, and refuses to scan (exit 1) when
one gives the wrong answer: a GNU-only `sed` form on BSD sed (macOS) once matched no identity
at all, and the scan passed. `--self-test` also runs a history scan of a throwaway repo with a
denylisted author name and committer email, and fails unless both are found. It runs with
every `GIT_*` variable that selects a repository unset, so a hook or a `--git-dir` caller's
repository is never touched. The suite runs
those tests with a BSD-like `sed` first on `PATH` (GNU sed in `--posix` mode), so Linux CI
catches a GNU-only form too.

The tree scan reads tracked files by NUL-separated name (so non-ASCII names are read too), scans
their paths, and doesn't print a path that matches the denylist or any rule. On a line marked
`scrub:pinned-hash`, only a sha256-length value (64 hex) is exempt from the long-hex rule.
In a file named `Cargo.lock` (a lockfile can't carry the marker), a line that is exactly
`checksum = "<64 lowercase hex>"` is exempt from long-hex too; every other line and every other rule
still applies there.
A 64-hex value on an exact `checksum = "…"` line passes by design: a Cargo.lock has hundreds of them and
the scrub does not check that the package is a registry crate (the trade-off for not parsing TOML).

## The exact-value allowlist

A repo that has to commit a few non-secret identifiers as literals (an account id, a zone id, a
UUID) lists them in `.scrub-allow` at the repo root, one reviewed value per line:

```text
sha256:<64 lowercase hex>  <rule>  <short reason>
```

The columns are separated by exactly two spaces; `#` comment lines and blank lines are allowed. The
rule in this form must be `long-hex` or `uuid`, the two whose values (128 bits or more) can't be recovered from a
published hash. Any other rule, credential or private (a phone number, an address, a path, an
email, a token), is refused with the reason code `rule-not-allowed`: a low-entropy value's hash
can be brute-forced back, and a credential must never be exemptible. A
finding is exempt only if the sha256 of the exact text the rule matched is listed for that rule.
There is no path, prefix or pattern exemption, so a new id still trips, and so does the same value
under another rule or one character changed. The denylist can never be allowlisted: a line naming
`denylist` is refused. A malformed line (bad prefix, a hash that isn't 64 lowercase hex, an unknown
rule, a missing reason, other separators, a NUL byte) fails the scrub with exit 1, naming the line
number and never printing the line.

An email address is listed as itself, in a second form that takes the `email` rule only:

```text
literal:<address>  email  <short reason>
```

The value is one exact address, case-sensitive, that fully matches the email rule's own pattern. A
wildcard (`*@host.test`), a bare domain or an empty value is refused as malformed, so there is no
domain-wide allow, and the `sha256:` form still refuses `email`. A match is exempt only if it equals
a listed literal byte for byte; counting stays per match. The denylist still wins: a literal holding
a denylisted term trips the denylist everywhere. The address is visible in the reviewed diff by
design. A listed address is exempt only when its boundaries are real. On the left, the byte before
it must not be one of ``! # $ & ' * / = ? ^ ` { | } ~`` or a byte at or above 0x80 or a NUL, address
characters the email pattern leaves out: a listed address preceded by an apostrophe, equals sign,
slash, a non-ASCII byte or another such character still counts, because the match is then a longer
address than the listed one. On the right, the byte after it must not be `_`, `-`, a digit, a NUL or a byte
at or above 0x80, and not a `.` followed by a letter, digit, `_`, `-` or a byte at or above 0x80: a
listed address followed by an underscore, hyphen, digit, NUL, non-ASCII byte, or a dot and a word
character or non-ASCII byte still counts. The two sides are checked separately, so one byte can count as both the right side of one address and the left side of the next. Punctuation attached to a listed address counts, by design: a `-` right after it (prose such as `<address>-based`) or a `.` right before it (then the match is a longer address). When a listed address and the same address with one more domain label are both listed, every occurrence of the longer one counts, because the dot and letter after the shorter one are a bad right boundary. Such a match counts even though listed, so `email=<address>` counts, while
`email: <address>` and `email = <address>` are exempt. The cases are in `tests/scrub-allow.bats`
(the "email literal:" tests). A listed address is exempt in
every file, `.scrub-allow` included. There is no
self-exemption for the allow file: an address the current list does not hold counts wherever it is,
in a reason, a comment, a file under another name or directory, or an old literal line that
`--history` reads from a version since changed.

The locale tests in `tests/scrub-allow.bats` need a UTF-8 locale. In CI (`CI` non-empty) a host with no
UTF-8 locale fails those tests instead of skipping them.

Decisions:

- The unit is the match. `count_rule` has always counted matches (`grep -o`), not lines, and the
  allowlist is applied per match: a line with one allowed value and one other match of the same
  rule still counts the other, and the numbers reported keep meaning "matches".
- The value is the regex match. For `long-hex` that is the hex run itself (the delimiter the
  pattern needs before it isn't part of the value); for other rules it is the whole match, so
  `secret-assign` hashes the whole `key = "value"` text. The case is as written.
- A tree or pre-commit scan reads the file from the index (`git cat-file blob :.scrub-allow`), not
  the work tree, so an untracked or unstaged file exempts nothing: what is exempt is what is about
  to be committed. Only the root file counts; `sub/.scrub-allow` or any other name is an ordinary
  file.
- `--history` is about commits, not staged state, so it reads `HEAD:.scrub-allow` instead, and
  applies that one file to every text it scans, with the same per-rule exact-value rule: a value
  allowed today is not a finding in an old version. A malformed file fails a history scan too.
- The file is scanned like any file. Only the first hash of each line the loader would accept
  (the same regex, `long-hex` or `uuid` only) is exempt from `long-hex`, in the file named exactly
  `.scrub-allow` at the root; hex in a reason, a comment, elsewhere, or on a line with a refused
  rule or a bad shape (including in an old version in `--history`) trips.
- A hash line looks like any 64-hex secret, and the scrub can't tell the two apart in this file.
  A change to `.scrub-allow` therefore needs human review (consider a CODEOWNERS entry); the
  review is the control.
- Hashing uses `sha256sum`, else `shasum -a 256` (macOS), as `tools/get-bats.sh` does.

To compute a hash without putting the value in a log or your shell history, read it silently and
print only the hash (bash):

```bash
IFS= read -rs -p 'value: ' v; echo
printf %s "$v" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1; unset v
```

`tests/scrub-allow.bats` and the `allow:` cases of `tools/scrub.sh --self-test` cover it;
`tests/mutants/scrub-allow.json` is its mutation check.

## Jobs that are off while the repo is private

Actions minutes are billed on a private repo (macOS at 10x) and free on a public one. A job
whose own `if:` is `${{ !github.event.repository.private }}`, alone or with
`&& needs.scope.outputs.scope == 'full'`, is skipped while the repo
is private: today `macos`, `lock-race-macos` and the `mutants` matrix (run the mutation checks locally, see below).
`ci-ok` accepts `skipped` from such a job only when `github.event.repository.private` is true;
it reads the guarded jobs from `ci.yml` itself, so a skip of any other job, or of a guarded job
on a public repo, still fails. `tools/check-workflows.py` fails a macOS job without the guard.
For `mutants`, the local gate is the land evidence: the mutation specs run there under the
shared heavy slot. For `macos`, the `bash32` job covers bash 3.2 on every PR; nothing runs on
macOS itself until the repo is public. A land ask says so.

## Trimming the hosted CI

The hosted bill is mostly the coverage shards, the `install.sh` mutation check (more than an hour
of runner time a run) and the bats suites, so the first job, `scope`, decides what the rest need
(`tools/ci-scope.py`, inputs by environment only). On a pull request the scope job runs the BASE
commit's copy of that script (`git show "$BASE:tools/ci-scope.py"` into `$RUNNER_TEMP`, then
`python3 -I` on that file), never the pull request's own, so a pull request can't pick its own
scope; `tools/check-workflows.py` fails a scope job that runs the checkout's copy. When the base
has no copy, or `BASE` is empty or not a full SHA, or `git show` fails, the job writes `full` with
`install` itself and says why; on a push it writes them without running any script. The base copy
writes to a temp file, and the step takes that file only when the copy exits 0 and the file holds
exactly one `scope` line (`draft` or `full`) and one `install` line (`true` or `false`); a broken
copy (it crashes, exits non-zero, writes nothing or nonsense, or runs past its time limit of
60 s, `CI_SCOPE_TIMEOUT`) gets the same `full` fallback and the step still passes, so the pull
request that fixes the script is never locked out. Nothing is
filtered at the workflow level:
`ci-ok` is required and must report on every pull request and push, so `tools/check-workflows.py`
fails a `pull_request` trigger with `paths`, `paths-ignore` or `branches-ignore`, or whose `types`
omit `ready_for_review` (a draft marked ready is a new run). Each job carries one exact `if:`
guard instead.

- `draft`: a draft pull request. Only `scope`, `scrub`, `secrets`, `lint` and `shell` (shellcheck
  and the install dry run) run; `ci-ok` fails until the PR is marked ready.
- `full`: every other pull request, and every push to main. There is no docs-only scope: a test or
  a tool can read any page, so a change that touches only `docs/` is `full` too.
- `install`: true on a push, and when a full-scope change touches `install.sh`, `pins/`,
  `tools/mutate.sh`, what it reads or runs, what `tests/install.bats` loads (`MUTATE_READS` and
  `BATS_LOADS`, each held by a test), or `.github/workflows/ci.yml` (it defines the
  `install-mutants` job).
- Any error in the script (git failure, a short, uppercase or non-hex SHA, an unknown draft flag)
  fails closed: `full` with `install`.

| Job | draft | full, no install paths | full, install paths | push to main |
|---|---|---|---|---|
| `scope`, `scrub`, `secrets`, `lint`, `shell` | runs | runs | runs | runs |
| `tests`, `lock-race`, `kcov-image`, `kcov`, `coverage-py`, `coverage`, `bash32` | skipped | runs | runs | runs |
| `install-mutants` | skipped | skipped | runs | runs |
| `mutants`, `macos`, `lock-race-macos` (public repo only) | skipped | runs | runs | runs |
| `ci-ok` | fails | passes | passes | passes |

`tests/test_ci_gates.py` holds every job outside the light set (`scope`, `scrub`, `secrets`, `lint`,
`shell`, `ci-ok`) to `needs: scope` and exactly one of the scope guards above, using
`tools/check-workflows.py`'s own parser, so a new heavy job without the gate fails the suite.

The script's tests build temporary repositories (`python3 -m unittest tests.test_ci_scope`), and
`tests/mutants/ci-scope.json` is its mutation check. The scope step of `ci.yml` itself (the base
copy, the fallbacks) is run by the `ScopeStep` tests, and `tests/mutants/ci-scope-step.json` is its
mutation check.

## Mutation check

`tools/mutate.sh` breaks one key line of `install.sh` at a time (accept any sha256, allow
links in an archive, source the pin file, and so on) and runs the suite against each mutant.
Every mutant must fail the suite. It runs the unmutated suite first and stops if that fails, so
a broken suite can't count as "every mutant killed", and it rejects a mutant that doesn't parse
(`bash -n`), which would fail every test for the wrong reason. A mutant named `downgrade: ...` names,
as its last part, the test that kills it. It meets that test first, then all the tests whose names start
with `downgrade`, and the full suite only when those all pass: they come last in the file, so the full
run would cost minutes per mutant. A name that went stale costs time and hides nothing. A named test
that is not there, or fails alone on the unmutated `install.sh`, stops the script with an error, and so
does a first set that runs no test: neither is ever a kill. The script starts with that set on the unmutated
`install.sh` and stops unless it passes on its own: a test in it that needs one outside it would count
every downgrade mutant as killed. `tools/mutate-check-workflows.py` does the same as `tools/mutate.sh`
for the workflow lint, without a first set.

A mutation run is a heavy job, and `tools/mutate.py`, `tools/mutate.sh` and
`tools/mutate-check-workflows.py` refuse to start unless they hold the
machine's heavy lock: run it as `flock ~/.local/state/crew/heavy.lock python3 tools/mutate.py
<spec>` (or `heavyq.sh <secs> …`, your wrapper that runs one heavy job at a time, as does
`heavyq.sh --mode bench <secs> …`; a raw flock holds the lock exclusively). Where `~/.local/state/crew` doesn't exist (GitHub-hosted runs, the
Linux gate's container, public installs) nothing shares a lock and the check passes. The default
lock's `~` is the home directory in the password database, not `$HOME`; the user-only
`heavy_lock` setting moves it. The check is advisory: it stops a heavy job started by mistake
without the lock, not one meant to get past it (an open, unlocked descriptor passes while someone
else holds the lock; `CREWKIT_HEAVY_LOCK` works only with `CREWKIT_HEAVY_LOCK_TEST=1`, which the
tests set).

A mutation run also confines its suites. A mutant can break a guard in front of a process launch,
and a suite that then signals a process group it never started can end every process of the user.
So `tools/mutate.py`, `tools/mutate.sh` and `tools/mutate-check-workflows.py` start every suite run
(the baseline too) through `tools/signal_scope.py`: Linux Landlock's signal scope (ABI 6, kernel 6.12
or later, no privilege needed) is set in the suite's process before it executes, and from then on the
suite and what it starts can signal only themselves; the runner, outside the scope, can still end the
suite. The suite, and everything it starts, also runs with `no_new_privs` (Landlock needs it), so
`sudo` and other setuid programs gain no rights there. There is no way to run unconfined. Where the
scope cannot be set (macOS, an older kernel, no Landlock) the runner prints why and exits 1 before it
copies anything (`mutate.py: refusing to run: ...`). A `mutate.py` whose own parent is init is not
refused: it runs, and each suite is confined with `mutate.py` as its parent (only the launcher form
below refuses a parent of pid 1; a `mutate.py` that is itself pid 1 is refused). Both Python runners set a SIGCHLD inherited as ignored back to its
default first (with it ignored, `subprocess` reads every suite result as 0). A launch that fails later (refused in the child, or an
OS error such as a missing suite command) ends the run with its own line, which adds the likely reason
from a second scope check, never as a kill or a survivor. `tools/mutate.sh` stops with an error when a
suite run exits 97, 126 or 127 (not contained, not executable, not found). The tests prove containment with signal 0 only, which delivers
nothing; the spec `tests/mutants/signal-scope.json` is the launcher's mutation check.

`tools/signal_scope.py` is also a tool of its own, from any directory and with nothing else from the
repository: `python3 -I tools/signal_scope.py --check` exits 0 or 97, and
`python3 -I tools/signal_scope.py -- CMD [ARG...]` confines itself, then execs CMD (which runs with
`no_new_privs`, as does all it starts: `sudo` and other setuid programs gain no rights) with the
environment it was started with (so the pid, descriptors, working directory and environment pass
through). Exit 97 means not contained and CMD was not started (every refusal, a Python without
`_ctypes` or a libc that cannot be opened (the exception's text is the reason), any unexpected error
before the exec and every usage error, whatever state stderr is in; the last stderr line, when it can
be written, starts `signal_scope: not contained:`; an interpreter that cannot start at all is outside
the contract), 127 CMD was not found, 126 it could not
be executed, anything else is CMD's own code or signal. `--check` proves the machine, not the
caller's parent: where the launcher's parent is pid 1 or another user's process, `--check` exits 0
and `-- CMD` from the same place exits 97. A heavy run puts the launcher below the queue
wrapper and around one run or one suite, never around a whole gate that starts its own slot wrappers:
`heavyq.sh <secs> python3 -I tools/signal_scope.py -- python3 tools/mutate.py SPEC.json`.

The scope confines a suite; the code refuses on its own side too. A mock used as an int is 1, so
`os.killpg(<mock>, SIGKILL)` is `kill(-1)`. `tools/safe_kill.py` is the one way to send a signal:
`kill_process(pid, sig)` and `kill_group(pgid, sig)` call `os.kill` / `os.killpg` only when the target
is a real int above 1 (`type(x) is int and x > 1`). A mock, a bool, a float, a str, `None`, an int
subclass, 0, 1 or a negative raises `UnsafeTarget` (a `ValueError` that names the type and value) and
sends nothing; OS errors pass through unchanged. `tools/mutate.py` and the direct `os.kill` /
`os.killpg` calls in the tests' own code go through it (`Popen.send_signal`, `Popen.kill` and code in
strings are not covered), and `UnsafeTarget` is not caught in `stop_group` or `sweep_group`.
`python3 tools/lint-kill.py [PATH...]` (the `lint` job runs it on the tracked `.py` files) refuses any
use of `os.kill` or `os.killpg` (also through `posix`) outside `tools/safe_kill.py`, which is the
guard, and `tools/signal_scope.py` (frozen: it sends only signal 0 to a checked parent pid), and a
function or class that mocks `Popen` or the whole `subprocess` module without also patching a kill on
`os` or `safe_kill` in the same scope. Its docstring lists what it cannot see (code in strings,
`getattr`, patches split over `setUp` and a test). Every test that passes a mock, 0, 1 or a negative
target patches `os.kill` and `os.killpg` first and asserts that neither was called. The mutation checks are
`tests/mutants/safe-kill.json` and `tests/mutants/lint-kill.json`, and `tests/mutants/mutate.json`
holds the call sites.

To keep heavy jobs from running side by side, start one as
`python3 tools/heavy_lock.py --queue --runner <abs path to crew-heavy> <secs> <cmd>`. It runs
`crew-heavy run <secs> <cmd>` once it holds a single slot file (`heavy.queue`, beside the heavy
lock; the crew state directory must already exist, the queue never makes it): one job runs at a
time per user, more may wait, and a waiting one says so on stderr. Waiters are admitted in arrival
order: each makes a ticket file beside the slot, and only the oldest live ticket tries the slot (a
ticket whose owner has died is removed). A job that loses its place (its ticket is removed) exits
75, and so does one whose ticket cannot be made or whose guard file is the heavy lock; Ctrl-C while
waiting for the guard or the slot is 130. A runner that checks the slot itself can
refuse a `--queue` job; start jobs with your own wrapper (`heavyq.sh` here) then.
A short lane sits beside it: `--expect SECS` (after `--runner`'s value, before SECS; 1 to 3600) below 120
sends the job to its own single slot (`heavy.queue.short`, with its own tickets, first come first served
within the lane); with no `--expect`, or 120 and more, the job takes the heavy lane. So one short job
can run beside the heavy lane, and neither lane holds up the other. The runner is called as
`short <cap> <cmd>` (cap: the smaller of SECS and 120) for a short job, and ends it at that limit; a job
that outruns its declaration is not moved to the heavy lane. `python3 tools/heavy_lock.py --queue-status`
prints `heavy: running=N waiting=N` and `short: running=N waiting=N` and changes nothing. The heavy-lock check also
applies where bitc keeps slots for the user (`~/.local/state/bitc` or `~/.config/bitc/bitc.toml`
exists), and the command line resets an ignored SIGCHLD to its default first.
The job's exit code is the caller's; the exit codes are in [exit-codes.md](exit-codes.md), and the
limits are in the script's docstring.

New scripts use `tools/mutate.py` with a spec in `tests/mutants/<name>.json` (target, suite,
and mutants as exact old/new text, which may span lines). It copies the tracked tree to a temp
directory, so the real tree is never changed (tracked links stay links, an absolute one into the
repo pointed into the copy; a link that leaves the tree, or a target that is a link, is refused),
and applies the same rules: a passing baseline,
each mutant's text found exactly once, and mutants that parse. When you add a safety line, add its
mutant too. Every suite run in a mutation check, the baseline included, gets
`BATS_TEST_TIMEOUT=$MUTATE_BATS_TEST_TIMEOUT` (default 45 seconds, 3x the slowest test measured): most mutants that change
behavior hang some test, and bats's watchdog then kills it in seconds instead of after a bats
file's own default or the gate's 300. A test too slow for the limit fails the baseline, which
stops the run; it never counts as a kill.
`tools/mutate.py` also limits each mutant's whole suite run (the spec's `mutant_timeout`; the
default comes from the baseline, see its docstring). A run past the limit is
`TIMEOUT      <name> (limit L s, baseline B s)`, B the unmutated suite's wall time: not a kill, and
it fails the run. When B is more than half of L, one `too loaded to judge` line per spec follows
the first TIMEOUT: rerun on a quieter machine, or give the spec a longer `mutant_timeout`. The
default L is 3 x B or more, up to the 3600 s ceiling, so the line comes up with a set
`mutant_timeout` or a baseline over 1800 s; load that starts after the baseline doesn't show in B.
Both `tools/mutate.py` and `tools/mutate-check-workflows.py` also run every suite with
a new, empty `PYTHONPYCACHEPREFIX` directory outside the tree, removed when that run ends: cached
bytecode is keyed by the source's mtime in whole seconds and its size, so two same-size mutants of
an imported module written in the same second would otherwise share it, and a survivor could be
reported killed. The directory may be written (a caller's `PYTHONDONTWRITEBYTECODE` is dropped), so
a suite that starts Python many times compiles each module once a run, not at every start.
`tools/mutate.py` also deletes the target's own `.pyc` in its temp tree before each run,
for a suite child that ignores the environment (`python3 -I`/`-E`, a reset environment). Not
covered: a suite child that sets its own cache prefix; one that drops the prefix or ignores the
environment and imports the target through a link in another directory; and a suite that rewrites a
Python module and imports it again within the same second at the same size (give it a new mtime or
another name). A program that outlives its run may make its directory again; no later run uses it.

Both also give each suite run a new, empty `TMPDIR` of its own and remove it right after that run. A
folder that cannot be removed is named (by `tools/mutate.py` on the last line of the spec, by
`tools/mutate-check-workflows.py` right after the run). A suite that writes
to `/tmp` by name or resets its environment is outside of this, and so is what a program that left
the suite's process group writes after the removal.

In CI each spec runs as its own job (the `mutants` matrix in `.github/workflows/ci.yml`), so a
slow suite can't time out the others. The job has 90 minutes (`timeout-minutes`), and mutate.py runs
its mutants one at a time, so a spec that would take over an hour is sliced: a matrix entry
`NAME.json@KofN` runs `tools/mutate.py --slice K/N tests/mutants/NAME.json`, the Kth of N interleaved
slices (every Nth mutant from the Kth, by the spec's mutant order; the baseline still runs in each
slice, and the summary names it: `slice 2/4: all 46 mutants killed`). A sliced spec is listed as all
`@1ofN` to `@NofN` for one N. One rule sizes every spec: its largest slice, the baseline plus
ceil(M/N) mutants at the measured seconds a mutant (M is the spec's mutant count, N its slice count,
1 when it is listed whole), multiplied by `ci_headroom` (`perf-budgets.json`), must not exceed the
job's `timeout-minutes` x 60. `tests/mutant-times.json` holds the measurements, one entry per spec file
name (`baseline_s`, `per_mutant_s`, `mutants_measured`, `machine` as a class such as "Apple-silicon
laptop" and never a host or session name, `measured` as a date, `source`), and `python3
tools/mutant-budget.py` checks the rule in the lint job: a spec over budget fails and the output names
the smallest N that fits. A spec with no entry is judged by a bound (the table's largest baseline and
slowest mutant; a planning aid only: it assumes the spec is no slower than the measured ones and is
not proof of fit) and is listed as "cleared by bound" or "needs measuring"; until the measurements land
those don't fail the check (`--strict` makes both an error, since the bound is not proof, and, when
any spec lacks a measurement, ends with a stderr line counting them; CI runs without it until the table
is filled). To measure a spec, run a baseline and five mutants, which is cheap, and copy the baseline
and per-mutant figures of the `timing:` line into the table:
`heavyq.sh 3600 python3 tools/mutate.py --first 5 [--slice 1/N] tests/mutants/<spec>.json`
(`first 5 of 242: all 5 mutants killed`, then `timing: baseline 12.3 s; 5 mutants in 61.0 s, 12.2 s a
mutant (max 15.1 s)`). `--first K` runs only the first K mutants of the selection (after `--slice`),
checks only those, and can't be combined with `--baseline`; a TIMEOUT counts at its limit in the line.
If an outer `timeout` (a handled SIGTERM, SIGHUP or SIGINT: one not ignored when the run started)
ends the run after the baseline, the line is still printed for the mutants that finished and ends
`; cut short by signal N` (the mutant running at the time is not counted; the exit status is still
128 + N; if the output pipe is closed, the cut line is dropped and the exit is still 128 + N). A signal
before the baseline finished, or under `--baseline`, prints no timing line. If a signal lands while the
normal timing line is being written, a second timing line with the cut marker may follow: the last
timing line wins.
A plain `--slice` run is the same as
the matrix job's, so a slice can be run locally: `heavyq.sh 3600 python3 tools/mutate.py --slice
2/4 tests/mutants/export.json`. Bad slices (K above N, N below 1, no spec, junk) exit 2.
`tools/mutate.py --baseline SPEC.json...` runs only each spec's unmutated suite and the up-front
checks (each `old` text occurs once and the mutant parses), never a mutant: exit 0 if every baseline
passes, 1 if any fails or times out. The export checklist uses it, to prove the public tree's tests
pass without its export-ignored files. The matrix is off while the repo is private: run the specs
locally before pushing. The required check's own specs (`ci-ok.json`, `lint-ci-ok.json`) also
run in the `lint` job, so they run either way. `tools/lint-skills.py` fails when a spec in
`tests/mutants/` is missing from that matrix, so add each new spec there. A bats suite always
passes `--abort` (`["bats", "--abort", "tests/x.bats"]`), so a killed mutant stops at its first
failing test; the lint fails a spec without it. The lint also fails a mutant whose `old` text
doesn't occur exactly once in its target, so editing a guarded line shows the mutant to update
at lint time, not after a mutation run. Keep each spec well inside the job's
`timeout-minutes`: when one grows past about ten minutes, split its mutants into specs by area,
with the same target and suite, as lane-land's `-checks`, `-config`, `-gates`, `-verdict` and
`-merge` specs and the landing-lib and land-batch specs do. Those run two bats suites per mutant,
about a minute each on CI's runners, so keep each of those specs to about ten mutants. `tools/mutate.sh` (install.sh's mutants) runs in a job
of its own too, against `tests/install.bats` only, the suite that runs `install.sh`. That job,
`install-mutants`, runs in four parts: part K runs `tools/mutate.sh --slice K/4`, which takes every
fourth entry of the script's list from the Kth and ends `mutate: slice K/4: all M mutants killed`.
To run one part locally: `heavyq.sh 3600 tools/mutate.sh --slice 2/4`. To run them all at once:
`heavyq.sh 7200 tools/mutate.sh`.

A spec that can't finish inside the job's time limit (hours, not minutes) may leave the matrix
through an explicit tag, never a blanket exemption: it carries `"local_gate_only": "<reason>"` (a
non-empty string) and is held in `tests/mutants/local-gate.txt`, the local gate's hold list. The
file has one hold per line (blank lines and `#` lines are ignored), each line space-separated
tokens `NAME.json` or `NAME.json@KofN`, an interleaved slice (every Nth mutant from the Kth, so
one spec can be split across runs). A spec is held by its plain token, or by all of
`@1ofN` to `@NofN` for one N. `tools/lint-skills.py` fails a spec outside the matrix that is untagged
or not held, a tagged spec that is still in the matrix, an empty or non-string reason, a partial
or mixed set of slices, a repeated token, and a hold naming a missing or untagged spec. The matrix's
entries are read by the same parser and held to the same rule: a spec is covered by its plain entry
or by all of `@1ofN` to `@NofN` for one N, and a partial or mixed set, a K above N, an entry naming
no spec, a repeated entry, and a spec named in both the matrix and the hold list all fail the lint.

## The checks invariant

`tests/checks_invariant.py` checks `lib/checks.py`'s answer against an oracle written from its
rule (an allow-list: green only when everything that decides says "success"). Its states aren't
hand labels: they come from GitHub's documented run, job and commit-status values, held as tables
in the file with links to the docs, plus one undocumented value and a missing field. Three grids
(the required run x its required job x another job; another workflow's run x its job x the status
contexts; histories of older and newer runs) and a list of named cells, the situations reviews
found, each with its answer written down so the oracle is checked as well. `tests/checks.bats`
runs it, so every mutant in `tests/mutants/checks.json` has to get past all of it. To cover a new
situation, add a named cell; when GitHub documents a new value, add it to the tables.

## Conflict markers

`tools/lint-skills.py` fails on merge-conflict markers in any tracked file: a `<<<<<<<` or
`>>>>>>>` line, and a `=======` line in a file that has one (alone, that line is also a Markdown
heading underline). Suites that never parse a file can't catch a merge that left markers in it, so
the lint does. A fixture that needs markers goes in `tools/conflict-markers-allowed.txt`.

## Bare negation in bats tests

`tools/lint-skills.py` refuses a line that starts with `!` and a space in the middle of a multi-line `@test` or
`name() {` body in a tracked `tests/*.bats` file. bats runs a test with errexit on, but bash ignores
errexit for a negated command, so such a line asserts nothing. Two forms pass: the body's last
command line (its status is the function's status), and a line that contains `||`. To fix a
refused line, append `|| false`, write `run ! cmd`, or make it the last line of the test.
The lint reads lines, not shell, so it does not see: a one-line body (`f() { ! a; b; }`), a `!` that
isn't first on its line (`x; ! cmd`), a `function name {` body, or anything after a heredoc line that
is exactly `}` (the body ends there). Any `||` exempts a line, including `|| true` and a `||` inside
a quoted pattern, so write `|| false` or `|| { …; return 1; }`.

## Workflow lint

`tools/check-workflows.py` reads `.github/workflows/*.yml` (or the files you pass) and fails on
a `runs-on` that isn't a GitHub-hosted label (`ubuntu-*`, `macos-*`, `windows-*`), on
`pull_request_target`, on a `uses:` not pinned to a full commit SHA (docker images need a
digest), and on a job that can run on `macos-*` without the job-level guard
`if: ${{ !github.event.repository.private }}`. It resolves `${{ matrix.X }}` from the workflow's matrix and refuses any other
expression or runner group rather than guess. It is stdlib Python in one file, so another repo
can vendor it and pin it by sha256.

Runner images are pinned, not floating: `runs-on` names an image (`ubuntu-26.04`, `macos-26`),
never `ubuntu-latest` or `macos-latest`, because a floating image once changed `jq` under a
green tree. The pin moves deliberately, in a PR, and the lint refuses any `*-latest` label (the
larger-runner forms such as `macos-latest-xlarge`, and any capitalisation, too). The "Available
Images" table in GitHub's runner-images README says `macos-latest` points to the macOS 26 Arm64
image (`macos-26`) and `ubuntu-latest` to Ubuntu 26.04, so those are the two pins. The Ubuntu
26.04 image ships ShellCheck 0.11.0, `jq` 1.8.1 and Python 3.14.4 (per that README); Ubuntu
24.04 shipped ShellCheck 0.9.0, whose false SC2317 findings failed the lint job, which is why CI
is not on 24.04.

The local Linux gate (`tools/linux-gate.sh`, `docker/crewkit-ubuntu.Dockerfile`) stays on Ubuntu
24.04 and so differs from CI, as it did before the pin; bumping it to match is a follow-up.
On `macos-26`, the `macos` job runs `install.sh` alone and `lock-race-macos` runs only the two
ck_lock tests (no `jq`), so the bats suites and the shipped scripts run under the `jq` of the
Ubuntu image: moving the pin is what moves that `jq`.

## Waiter lint

`tools/lint-waiters.py` refuses a wait written as a `while` or `until` loop over `pgrep` with `-f`
(or `--full`): the pattern is also in the waiting shell's own command line, so the search finds the
waiter and the loop never ends. It reads scripts (`.sh`, `.bash`, `.bats`, and extensionless files
with a sh or bash shebang) and the fenced code blocks of `.md` briefs, never prose. The fix is a
loop on a recorded pid with a timeout (`kill -0 "$pid"`) or a task notification. It reads the loop
condition up to its `do`, and a loop inside the quoted argument of any command's `-c` (`bash -c`,
`sh -c`, `zsh -c`, `python3 -c`) counts. A `while true` loop whose body runs
`pgrep -f X || break`, and a condition split over lines, are out of scope. With no argument it
scans the tracked files (`git ls-files`; a filesystem walk outside a git checkout, or, with a note
on stderr, in one where git lists none of these paths) under `roles/`, `plugins/`, `docs/`,
`tools/`, `tests/`, `bin/`, `libexec/`, `push-gate/` and `install.sh`, except
`tests/fixtures/lint-waiters/`, which holds its deliberate findings; the `lint` job runs it and
`tests/lint-waiters.bats` tests it.

## Performance budgets

Tooling sits on hot paths (memory-notices runs at every session start and every prompt), so
`perf-budgets.json` sets a p95 budget per scenario and `tools/perf.py` enforces it:
`shared-index` over 150 notes, the guarded change hook when claude-memsync is absent (its cost
over a bare `sh`), the installer's dry run, a no-op `--yes --only plugins` re-run with a
stub `claude`, land-batch's eligibility checks over one PR with the stub gh (the checks it
repeats before every merge), and crew-nodes' `pane-ask --read` with the stub ssh and herdr (what
each of its herdr calls costs, before the network). Each scenario runs `runs` times; in CI every budget is multiplied by
`ci_headroom`, because shared runners are noisier. A scenario without a budget, or a budget
without a scenario, fails too. Tighten a budget when a path gets faster; loosening one is a
reviewed change with a reason.

```bash
python3 tools/perf.py
```

## Coverage ratchet

`coverage-floors.json` holds a line-coverage floor per file. CI fails when a file drops below
its floor, when a floored file is missing from the report, or when a change lowers or removes
a floor: a pull request is compared with its merge base and a push with the commit it
replaced.

Coverage runs in CI, in its own job. The pinned kcov image has no git, jq or ps, which the plugin
suites need, so the job builds a derived image on the GitHub-hosted runner: the same digest plus
git, jq and procps (bats needs ps for its test timeout) from a dated snapshot of the Debian
archive. The image is never pushed anywhere.
`tools/coverage.sh` prints each covered file's percentage. A new script's first floor is the
value CI first measures for it; take it from that log.

The plugins' Python tools (`lane-state`, `lane-verdict`, `shared-index`) are covered by
coverage.py in the same job: `tools/coverage-py.sh` runs every bats suite and the Python unit
tests with a startup hook in a venv, so each tool they start is measured, and `tools/coverage-py-report.py` writes its
report in kcov's shape. coverage.py comes from `tools/requirements-coverage.txt`, pinned by
version and sha256 (`pip install --require-hashes`), and is installed only on the runner.
`tools/coverage-floors.py` takes both reports (`--report` twice), so one ratchet file holds the
floors for bash and Python. To raise floors after adding tests:

```bash
tools/coverage-floors.py --report .cache/coverage/bats.*/coverage.json --update
```

That needs a local report, from `KCOV_IMAGE=<an image with git, jq and procps> tools/coverage.sh`;
without one, raise the floors by hand from the CI log. Commit the floors change on its own so it
is easy to see.

## Hosted CI shards

The hosted `tests` job runs the bats files in 4 shards (`tests/run.sh --shard K/4`), and the hosted
coverage runs as 4 kcov shards (`tools/coverage.sh --shard K/4`), 4 coverage.py shards and one small job
that merges the kcov shards (`tools/coverage.sh --merge 4`, in the pinned base image only, which needs no
apt), combines the coverage.py ones and checks the floors (`coverage`). `ci-ok` needs all of them. The split is by measured time:
`tests/bats-times.json` holds each bats file's seconds, and `tools/bats-shards.py` deals the files
out heaviest first, each into the shard with the least time so far. A new bats file needs an entry
(`python3 tools/bats-shards.py check` fails, in CI too, until it has one). The table holds seconds
measured on a hosted Linux runner (the sum of each file's test times in a `tests` job log, which
carries them because the job passes `--timing`); a Mac's times differ a lot. Time a new file with
`time tests/run.sh tests/NEW.bats` on a Linux runner or the Linux gate. `python3 tools/bats-shards.py
totals 4` shows each shard's seconds.

Shard 1 also does work that is not a bats file: in the `tests` job the `ck_lock` race loop, the Python unit tests and
`tools/perf.py`, in the coverage.py run the Python unit tests under coverage. `tests/shard-extra.json` holds
that time, in seconds, for each job (`{"tests": {"1": 690}, "coverage-py": {"1": 1900}}`), and
`tests/run.sh --shard` and `tools/coverage-py.sh --shard` start that shard with it (`--extra K=SECONDS` of
`tools/bats-shards.py`), so the bats files go to the other shards until the totals are even. When the extra is
longer than an even share, the shard gets no bats files and only does its extra work (the coverage.py
shard 1 today: its 1900 is above an even share, so `tools/coverage-py.sh --shard 1/4` runs no bats files). For
`tests/run.sh --shard`, an empty shard passes, runs nothing and says so only when that shard has a row in the
table; any other empty shard is exit 64. A shard that other jobs use without extra work (the kcov shards)
passes none.

After its suites pass, `tools/coverage-py.sh` prints each bats file's seconds under coverage, slowest first,
and their total (from the junit report bats writes into a `junit/` directory under `.cache/coverage-py/`).
Coverage slows some files much more than others, so these are the numbers to use when balancing the
coverage.py shards; the split still goes by `tests/bats-times.json`. A shard with no bats files prints none,
and a report that can't be read is said in one line and fails nothing.

To refresh the extra from a CI run, take each shard's duration D (the job's step times, in seconds) and the
bats seconds each shard was dealt (`python3 tools/bats-shards.py totals 4 --extra 1=<the extra in the table>`,
whose shard 1 line is the extra plus its bats seconds, so subtract the extra there). The table can come from
another machine: on the hosted runners one table second of bats then takes a rate r of hosted seconds. Measure r from
shards 2 to 4 as the mean of (D minus the setup that every shard pays) over that shard's bats seconds (the setup
is the job's steps before the bats step), then:

```text
overhead = mean(D2 - r*bats2, D3 - r*bats3, D4 - r*bats4)
extra    = (D1 - overhead - r*bats1) / r      (table seconds)
```

The table and both extras are hosted seconds today, added up from the per-test times that `--timing` prints in the
logs of hosted runs, so r is 1. The `tests` value is the race loop (up to 215 s), the unit tests (about 430 s) and
`tools/perf.py` (about 45 s) of shard 1. When the table is refreshed from another kind of machine, measure r first.

The `coverage-py` value is the time of shard 1 in a run where it also had some bats files, so it is on the high side.
That does not matter while it is above the even share (the table's total plus the extra, over 4): shard 1 then gets no
bats files. If the unit tests become fast enough that this stops being true, measure shard 1 alone.
`python3 tools/bats-shards.py check` validates the file, and `totals 4
--extra 1=SECONDS` shows the split.

The kcov shards need the derived image (git, jq, procps, openssh-client), built from a dated Debian
snapshot, which has timed out and stalled. So the recipe gives apt retries and timeouts, the hosted job
tries the build three times with a limit of its own, and keeps the built image in the Actions cache (keyed by
the recipe and the pinned base), so a run that finds it builds nothing. Locally,
`tools/coverage.sh --shard K/N` for each K, then `tools/coverage.sh --merge N`, give the same report as
the unsharded run (`.cache/coverage/bats.merged/coverage.json`); `--merge` refuses a missing, unfinished or
stale shard, or shards whose suites together are not `tests/*.bats` minus `docs.bats` and `settings.bats`.

The Python coverage run can be split across machines when one job would outrun a slot's time cap.
Run `tools/coverage-py.sh --shard K/N` for each K in 1..N (N at most 16), each with
`COVERAGE_VENV` set; shard K runs its share of `tests/*.bats`, split by measured file time (`tools/bats-shards.py` and the table `tests/bats-times.json`, the same split that `tests/run.sh --shard K/N` and the hosted bats job use),
and shard 1 also runs the Python unit tests. Each writes `.cache/coverage-py/shard-K/` (data, logs,
and a `done` marker on success) and no report. Gather all N directories into one checkout, then run
`tools/coverage-py.sh --combine N`: it refuses (exit 1) a missing or unfinished shard, a shard from
a run with another N or another commit than this checkout's HEAD, a shard directory holding data
files its run did not write (copy each directory over clean), and bats files that, taken together,
are not exactly this checkout's `tests/*.bats`. Otherwise it writes
`.cache/coverage-py/report.json` as the unsharded run does. (`tests/run.sh` given existing `.bats`
files runs only those; with none it runs the whole directory.) With no arguments the script runs everything
in one go, as CI does today.

## The crewkit command's suites

`tests/crewkit*.bats` test the `crewkit` command (`bin/crewkit`, `libexec/crewkit-*`,
`libexec/ck/*.sh`). Each one loads `tests/helpers.bash` and `tests/crewkit-helpers.bash`.
`ck_setup` builds a private tree the way a checkout looks to `bin/crewkit` (links to the real
`bin`, `libexec`, `lib`, `plugins`, `templates` and `install.sh`, a real copy of `pins/`, the push
gate fixture), points `$HOME` at an empty temp home, and puts the stub `ssh` first on `PATH`
(`herdr_session` adds the stub `herdr` the same way). `ck ARGS` runs the tree's command. Nothing touches a real host, key, settings file or
network.

| Suite | What it holds |
|---|---|
| `crewkit.bats` | The dispatcher: `--version`, usage (64), the verb and group-word rules. |
| `crewkit-registry.bats`, `crewkit-herdr.bats` | The registry store and its git sync; herdr discovery, sanitizing and tagging. |
| `crewkit-node-report.bats` | `crewkit node report`: the read-only report a node prints. |
| `crewkit-reach.bats` | `ck_reach_report`: the hub's pull of a node's report over the node's own key, with the stub `ssh`. |
| `crewkit-status.bats` | `crewkit status`: the table and the `crewkit.status/v1` document, on a hub and on a spoke. `join_homebox` and `as_spoke` (tests/crewkit-helpers.bash) build the joined state directly; the stub `ssh` has a `stall` toggle (a pull that never answers) and the per-session stub `herdr` answers `agent get` and `--machine`. |
| `crewkit-status-owner.bats`, `owner-api-stub.bats` | The owner section of `crewkit status` (the counts of the crewkit-app owner API, exit 69 when it is unavailable) against `tests/stubs/owner-api`, a 127.0.0.1 server (random port) that serves the vendored golden bodies of `tests/fixtures/owner-api/` and has a toggle for each failure (status, stall, drip, endless stream, override body) and a request log; the second suite checks the stub and that the vendored files match their `MANIFEST` pins. |
| `status-brief-api.bats` | `tools/status-brief.py` with the `api` config key: the needs and projects rows come from the owner API (docs/clients.md of crewkit-app) read from `tests/stubs/owner-api` on 127.0.0.1 (its `page` toggle serves the needs-owner pages by cursor): the config rules, the mapping, paging, the redaction of API strings, stale sources, the one `status unavailable` state for every failure, and no cache. Its mutation specs are `status-brief-api.json` (the tool) and `owner-api-brief.json` (the shared reader's new paths). |
| `crewkit-doctor.bats` | `crewkit doctor`: one line per check, with stub tools at the versions the pins name. |
| `crewkit-holder.bats`, `crewkit-pointer.bats`, `crewkit-spend.bats` | The registry holder, the outbox pointers and the spend cap. |
| `crewkit-json.bats` | The `--json` layer: the schemas are pinned, `libexec/ck/json.sh` and the step catalog are driven through a stand-in verb (`tests/fixtures/json-verb`), and every plan and result it prints is validated against `schemas/`. |
| `crewkit-watchline.bats` | The content-free watcher's lines. |
| `crewkit-usersettings.bats`, `crewkit-claudesettings.bats` | Reading and writing the user settings file and Claude's own settings. |
| `herdr-stub.bats`, `ssh-stub.bats` | The stubs themselves, so a stub cannot drift from what it stands in for. |
| `crewkit-acceptance.bats` | The v0.1.0 acceptance scenario (below). |

**The stubs.** `tests/stubs/herdr` answers the `herdr agent` commands in herdr's JSON shape from
state under `$PSTUB`, and logs every call. `tests/stubs/ssh` logs its arguments and runs the
remote command in a fake home (`fake_host`), under `env -i`, as sshd would. Helpers such as
`herdr_session`, `herdr_agent` and `user_setting` set up their state.

**The acceptance scenario.** `crewkit-acceptance.bats` is one node, offline, with stubs only. On a
fresh empty home it runs `install.sh --yes --only cli`, then `crewkit --version`, `crewkit doctor`
on a stubbed healthy node (exit 0, one `ok` or `warn` line per check, in order) and `crewkit node
report` (the agents, with no path, title or hostname), and checks that an unknown verb and
`node-report` as one word are usage (64). `ssh` and `curl` are stubs that record a call and fail,
and the suite ends by checking they were never called. It covers only what v0.1.0 ships; each later
verb (`init`, `join`, `status`, `open`, `ask`, `--json`) brings its own acceptance with its row.
Four mutant specs (`tests/mutants/crewkit-acceptance-*.json`) hold it to the code it walks.

## Skills

Skills are tested with the behaviour evals in [evals/](../evals/README.md). The RED step for a
skill is the eval run without the plugin: the baseline should miss what the skill teaches.

## Internal text

`tools/lint-internal-text.py` refuses text that `tools/scrub.sh` passes because it doesn't know the
kind: our message ids, private paths, and the names of our crews, sessions and hosts. The `lint` job runs it
without the names, and the commit hook (`tools/check-staged.sh`) runs it on the staged copy.

```bash
python3 -I tools/lint-internal-text.py [--root DIR] [--require-names]   # every tracked file, path and text
python3 -I tools/lint-internal-text.py --text FILE... [--require-names] # a PR body, a commit message
```

`--pr-texts`, with `--text`, is what the pull request step adds (see below). An empty `--root` and a
tree with no tracked file are refused.

| Rule | What it matches |
|---|---|
| `message-id` | 2 to 4 lower-case letters, a hyphen, 3 to 5 digits, as a whole word (in a tracked file's path each part is read on its own); a few ordinary words (`iso`, `rfc`, `utf`, `fix`, `http`, `sha` and others) are left out |
| `followup-id` | `fu` and at least two more parts, joined by hyphens |
| `home-path` | a path into a person's home folder (the Linux, macOS and Windows forms, and the Linux and macOS forms with hyphens for slashes, as in session folder names; the placeholders `user`, `you`, `me`, `runner`, `ubuntu`, `root` and `linuxbrew`, and the made-up users `crewkit`, `crew`, `t` and `u` of the images and tests, aside), the code and projects folders under `~`, and the crew state and worktree folders |
| `private-address` | an IPv4 address in 10/8, 172.16/12, 192.168/16 or 100.64/10 |
| `session-link` | a `claude.ai` link to a code session, chat, share or artifact, and a session trailer line |
| `internal-name` | a name from the local list |
| `internal-id` | a numbered id of an `id:` line of the local list |

**The list** is read from `$CREWKIT_INTERNAL_NAMES`, default `~/.config/crewkit/internal-names.txt`,
and is never in the tree. One entry a line: a name (letters, digits, `.`, `_`, `-`) or `id:<prefix>`
(2 to 4 lower-case letters: that prefix, a hyphen and any number of digits); `#` and blank lines are
skipped, and any other line refuses the whole list. A name is a whole word in any case, also split by
markup or percent-encoded. The file must be a regular file of yours with mode 600 or stricter, as the
private-repos list must. Without a list the other rules still run and the output says the names were
not checked; `--require-names` refuses instead, as does a list with no entry, or a variable that
names a missing file.

**Test data** is listed in `.internal-text-allow` at the root (tracked), one line per file and rule,
with two spaces between the columns:

```text
<path>  <rule>  <count>  <reason>
```

The count is exact: one more hit fails, and so does one fewer, so lower it when a sample goes. The
allow file is checked too, and nothing is allowed under `--text`.

**Names and ids** are two rules over the one list. `internal-id` can be allowed, because a product may
use a numbered prefix in public on purpose, and the tree must still pass a run that requires names.
`internal-name` can't: a name never goes out, and an allow line for it refuses the whole file. Where
a text is both, it counts as a name, so an allowance for ids never covers a name. No hit in a file's
path can be allowed, under any rule: only hits in the text are, and a file whose path holds one has
to be renamed. An id that `message-id` matches too counts under both rules, and each needs its own
line.

A run without the list checks neither names nor ids, and leaves an `internal-id` line alone, neither
used nor stale. With a list that has no `id:` line for it, such a line is stale and fails.

The output is `internal-text: path: rule: N hits (M allowed)`, then one sentence for each rule that
was hit, saying which form it looks for, and how an allowance is written. It never holds the matched
text or a name; a path that holds a hit prints as `<path hidden> #N`, its place in the sorted file
list (a `--text` path is read part by part for this, as a tracked path is). A path is printed with
control characters, a leading `::` and `##[` escaped, so a file name can't write a command into a CI
log. Exit 0 clean, 1 hits, a refused list or allowance, or a file that can't be read, 2 usage.

**What it can't find:** an incident retold, a private fact in plain words, and a name that isn't on
the list. The check does not find everything, and review
still has to look.

**Pull request texts and commit messages.** A clean tree can still be published beside a title, a
body or a commit message that holds an id or a session link, so the `lint` job also runs
`tools/lint-pr-text.py`. On a pull request it checks the title, the body, the branch name and the
message of every commit from the merge base to the head; on a push to main, the messages of the
pushed commits, or of every commit reachable from the new tip when the push has no `before` (the
first push of a repository). It reads the event file with a JSON parser and the commits from git,
as raw commit objects (the job checks out the whole history), so no text reaches a shell line. The
output names a text as `title`, `body`, `branch` or `commit <id>`, with the rule and the count, and
says how many messages it read. It fails on anything it can't read: a shallow clone, a missing
commit or merge base, an event that isn't JSON. The branch name is read part by part too, so its
counts can be higher than the places.

A `message-id` hit is only a notice here, since ordinary words match it (the tree check stays strict,
because a file can have an allowance). The other rules fail the step.

**When the step fails,** the log names the text and the rule, says which form the rule looks for,
and what to do:

- the title or the body: edit it on the pull request, then push a commit, or close and reopen the
  pull request, so that it is checked again;
- the branch name: push the work under another branch name and open a new pull request;
- a commit message: reword it and force-push the branch. A message already on main stays, so tell a
  maintainer;
- a text that could not be read: run the job again, and tell a maintainer if it fails again.

This step finds a text that is already public: the title, the body and the pushed commits can be read
before CI starts. To keep a text from going out, check it first:
`python3 -I tools/lint-internal-text.py --text FILE`.

After an edit, push a commit or close and reopen the pull request, so that the new text is checked. A
push to main has its commit messages checked too.

The mutation checks are `tests/mutants/lint-internal-text.json` and
`tests/mutants/lint-internal-text-trust.json` (the trust rule in `tools/export.py`), and for the pull
request step `tests/mutants/lint-pr-text.json` and `tests/mutants/lint-pr-text-ci.json` (ci.yml).

## RED records

[docs/tdd/](tdd/) keeps failing runs that came before a change. A record says what was run and what failed, and nothing else.

## The Linux gate

`tools/linux-gate.sh` runs what CI runs, on your machine, in a pinned Linux container, from a
fresh clone of a branch: `heavyq.sh --mode gate <secs> tools/linux-gate.sh BRANCH OUTDIR
[SPEC.json...]` (a whole gate is one hold in the `gate` pool, never a `run` hold; or split it
across claims, as below). It is the evidence for a branch while the repository has no CI runners. Its
images are built from `docker/` (`tools/linux-gate.sh --build-images`, once, and after any change
there): `crewkit-ubuntu` (ubuntu 24.04 by digest, with an en_US.UTF-8 locale, which the gate
checks as the container's first step), `crewkit-ubuntu-amd64` for coverage.py, and `crewkit-kcov` (the file
CI's coverage job builds too). The gate runs only those local builds: its containers run with
`--pull never`, there is no image override, and it checks that `crewkit-kcov` exists before
`tools/coverage.sh` (which would otherwise pull a missing image by that name). The `bash32` step,
in every mode (after the native checks and kcov, before the container; required in a mutants-only
base, so it is in the base's steps and in the end check), runs the five checks of ci.yml's `bash32`
job: install.sh's full dry run (exit 1, the cli refusal, a plan for each other step), every step
but cli (exit 0), `bin/crewkit --version` (exit 78), the memsync-pinned dry run (exit 0, on a
copy of the clone's tracked files, taken with `git ls-files` so `.gitattributes` can't drop any, with
ci.yml's pins) and `tools/downgrade-cases.sh 3.2` (exit 0, on the clone). The copy keeps symlinks as links and the gate refuses a branch whose `pins` or
`pins/memsync.env` is one (by path, as a failing bash32 line), then writes the pins file with
noclobber, so a branch can't steer that write out of the tree. After a timeout the step does no more
host work. It uses the image pinned in the gate's own
`.github/workflows/ci.yml` (the `BASH32` line of that job, the one place the digest is written; it
must be `bash:3.2` at a sha256 digest), mounts the clone read-only with no network, and never pulls:
without the image locally the step line says so (`no local bash:3.2 image`) and the gate fails.
`tools/linux-gate.sh --build-images` pulls that exact reference. The ubuntu
images' apt packages aren't from a dated snapshot yet (the kcov image's are), and nothing
checks that a local image was built from the current recipe: rebuild after any change to
`docker/`. `FULL=1` adds install.sh's mutants, kcov, coverage.py and the
floors; coverage.py needs the pinned wheel in `LINUX_GATE_WHEELS` (default
`~/.cache/crewkit/wheels`). Every bats test in the container (and under kcov) stops after
`LINUX_GATE_TEST_TIMEOUT` seconds (default 300, as `BATS_TEST_TIMEOUT`; mutation runs use their own,
shorter one), so a hung test fails the
gate instead of holding the heavy lock. The whole run has a limit too, `LINUX_GATE_TIMEOUT`
seconds (default 7200), shared by every step after the clone: at the limit the running step is
stopped (a container is killed by its name, `docker kill`), summary.txt gets a `timeout STEP`
line, no further step starts, and the gate fails. The gate passes only if every step it started left a
passing line and the container exited 0, so a run that stopped early is a failure, not a pass:

```bash
python3 -m pip download coverage==7.16.2 --platform manylinux_2_17_x86_64 --platform manylinux2014_x86_64 \
  --python-version 3.12 --implementation cp --abi cp312 --only-binary :all: --no-deps -d ~/.cache/crewkit/wheels
```

pip checks it against `tools/requirements-coverage.txt` when the gate installs it. The gate exits 1
and names the failed steps when any step fails or the scrub isn't clean. Change it here, in review,
like any other gate: never a private copy.

A run can be split across heavy-lock claims: `LINUX_GATE_MUTANTS_ONLY=1` makes the container run
only `tools/mutate.py` for each SPEC (at least one; not with `FULL=1`, exit 64), after the same
native checks and with the same head line first in `summary.txt`. Each spec's baseline still
runs, and a failing one fails that spec's step. It needs `LINUX_GATE_BASE=<the base run's
summary.txt>` and checks it before it uses the clone: the file must exist, its first line must
be this run's head line (the same branch and full SHA), and it must record no failed step, no
step that never ran and no timeout, by the check that ends every run. Otherwise the gate exits
1 and prints why, and of the file only its head line. A summary with a `mode` line (a
mutants-only run's, whose line may end `hold=N/M`) is not a full run and is no base, and the base can't be the run's own
`summary.txt`. The base is trusted as named: the gate can't tell a forged summary from a real
one, but binds the one it used by writing `mode mutants-only base-sha256=HASH` as the new
summary's second line, so a reader (the lander) can tell a mutants-only summary from a full run
and see which base it stands on: anything that reads a summary as a full gate's must check line 2, and a `mode` line there means it is not a full run. The base is read once, into a copy, so the hash covers exactly the bytes the checks saw. A mutation run that stops a mutant by the test time limit
counts it as killed, so under heavy load a timeout can hide a survivor: rerun a surprising
kill-by-timeout alone.

The local gate's holds are the mutation specs that left CI's matrix for its time limit, listed in
`tests/mutants/local-gate.txt`: one hold per line (blank and `#` lines are not holds), each a line of
space-separated `NAME.json` or `NAME.json@KofN` tokens (the lint's grammar). The gate reads the list
from the clone's gated head by git, never from the caller's tree, and checks it in every run (plain,
`FULL=1` and mutants-only): the file must be a regular file with no NUL byte or CR, every line must
fit the grammar, every `NAME.json` must be a regular file in `tests/mutants` at the head, no entry
under `tests/mutants` may have an `@` in its name (it would alias a slice), and without the file
`tests` and `tests/mutants` must each be absent or a plain directory. Anything else exits 1 before
anything runs, naming the file's line number (never its text) and leaving a failing `holds` line in
`summary.txt`. A plain or `FULL=1` run writes `holds M` as its summary's second line, M being the
number of holds at that head (0 without the file). Each hold is its own claim:
`LINUX_GATE_MUTANTS_ONLY=1 LINUX_GATE_HOLD=N tools/linux-gate.sh BRANCH OUTDIR` (no SPEC; N counts
holds, not file lines) runs the Nth hold's tokens as the SPECs, steps `mutants-NAME` (the `.json`
dropped, `@KofN` kept, and run as `tools/mutate.py --slice K/N tests/mutants/NAME.json`), and ends the summary's mode line
with `hold=N/M`. N must be a whole number from 1 to M, else exit 64 (past M with a failing `holds`
line in `summary.txt`); `LINUX_GATE_HOLD` with a SPEC, without `LINUX_GATE_MUTANTS_ONLY=1` or with
`FULL=1` is exit 64 too. `tools/linux-gate.sh --holds BRANCH` (a branch, tag or full SHA of the
source repository) prints M and runs nothing, so it needs no lock. A plain run given SPECs says on
stderr that a non-empty list was skipped. A lander checks the holds like this: M is the `holds` line
of the base summary, and for every N in 1..M there must be a passing mutants-only summary whose head
line equals the base's and whose mode line ends `hold=N/M` (and names the base's hash); a missing N,
a different M or a different head means the holds did not all run. A mutants-only run refuses a base whose `holds` line (exactly one) is not this head's M, so the M in `hold=N/M` is the base's by construction.

The order, and which copy of each tool runs, keep the branch's own code from changing what the
host checks. The native checks run first, on the clone as cloned: shellcheck (which only reads
the branch's scripts), the scrub with the private denylist, and the secrets scan (the gate's own
`tools/secrets-scan.sh`: the pinned, sha256-checked gitleaks, the gate's config, every ref and
merges' changes, the branch's `.gitleaks.toml` refused). With `FULL=1`, kcov follows (its
container mounts the clone read-only); the floors' base (the merge base of the cloned head with
main) is taken before any container runs. The scrub, the secrets scan, `coverage.sh` and
`coverage-floors.py` are the gate's own copies, run against the clone, never the clone's, so no
branch code runs on the host: shellcheck only reads the scripts (`--norc`), the scrub exempts
`tools/scrub.sh` only when it is byte-identical to the running scrub or a known reviewed version,
and `coverage.sh` finds bats through its own `get-bats.sh` and runs python with `-I`. Because the
scan covers every ref in the clone, a leak on any other local branch of the source checkout
fails the gate too. A branch that tracks anything under `.cache` (the gate stages bats there, and
`coverage.sh` removes and writes under it on the host) is refused with a `cache rc=1` line before
anything is staged, and `coverage.sh` itself refuses a `.cache`, `.cache/coverage` or log that is a
symlink. Only then does the gate's container run, with the clone writable. It writes its step
lines to an out directory of its own; the host writes `OUTDIR/summary.txt`, whose first line is
`head BRANCH SHA` (checked again at the end), and copies in only the container's own steps'
lines and logs.
Whenever the gate exits, and on INT, TERM or HUP, it kills its named containers (`docker kill`,
errors ignored) before removing its work directory, so a step killed from outside can't leave a
container running outside the heavy lock.
