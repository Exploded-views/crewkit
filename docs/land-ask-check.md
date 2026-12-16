# Land-ask check

`tools/gate/land-ask-check.sh` is the check to run before asking for a pull request to be
landed. It reads the review files that cover the head commit and, optionally, the head's CI check
runs and the logs of a mutation run for that head, and prints one evidence line for each part. It fails closed: the
only way to exit 0 is for every check to pass.

It needs bash 4 or newer. Stock macOS ships bash 3.2: install a newer bash and put it first on
`PATH`. With `--mutants` and a spec that is a regular file it also needs `python3`, to count the
spec's mutants; `--checks` needs `python3` too, to read the JSON.

## What it checks

For each review file:

- The file exists (see [Where review files are found](#where-review-files-are-found)).
- It names the full 40-hex head SHA it covers on a head line: `Head: <sha>` or `Reviewed head: <sha>`,
  with any separator a verdict line takes (a colon, `=`, an em or en dash, or a hyphen and a space)
  (any case; the file is read as described below; leading spaces or `>` are
  allowed). A line is head-labelled when, after any leading run of characters that are not letters
  (spaces, `>`, `#`, list markers such as `-`, `+`, `*`, `1.` or `1)`), it starts with the head
  label and a separator. Every head-labelled line must be a strict head line: only spaces or `>`
  before the label, then a separator, one 40-hex SHA and nothing but spaces. A list-item
  (`- Head:`, `* Head:`), numbered (`1. Head:`) or heading (`### Head:`) head line, a label with no
  SHA after it, a second SHA or any other text after the SHA fails the review. Every head line must
  name that SHA, so a review of another head that names this SHA in a `delta from` or `Base:` line
  does not cover it.
- It holds at least one strict approval line, all of them carry the same approval, and the word
  `verdict` appears on no other line.

**Use the word `verdict` only on your verdict line.** The check is an allow-list, so it fails
closed. The file is read with its line endings normalised (a carriage return before a line feed is
dropped, and any other carriage return is read as a line break, as a renderer shows it), one
leading byte-order mark dropped, a leading star list bullet (`*` and a space) turned into a hyphen
bullet (`-` and a space), and then `*`, `_` and backticks removed. An HTML comment that holds
the word `verdict` (any case) or a head line,
or that is never closed, fails the review (`<!-->` and `<!--->` are empty comments, as in HTML; a
comment opener quoted in code still counts as one). Then every comment is removed, across lines.
After that, every line that holds the word (any case, any suffix, such as `Verdicts`) must read
exactly as below, so it holds no `<` at all and `>` only among its leading markers:

- optional leading spaces or `>` (no list marker, number or heading mark), and an optional
  `Overall` or `Final` followed by a space;
- the word, then a separator: a colon, `=`, an em or en dash, or a hyphen and a space (spaces
  before it are fine);
- `APPROVE`, `APPROVED`, `SAFE` or `MERGE`, in any case, optionally followed by `WITH NITS` (a
  space or a hyphen before each word), optionally followed by one `.` or `!`;
- optionally the head's own full 40-hex SHA, after a space (`verdict: APPROVE <sha>`);
- nothing else.

So `**Verdict:** MERGE`, `__Verdict__: MERGE`, `> Verdict: MERGE` and `Verdict — MERGE` pass. Any
other line holding the word fails the review: prose (`the verdict rule`), a `## Verdict` heading
and `## Verdict: MERGE`, a list item (`- Verdict: MERGE`, `* Verdict: MERGE`), a table cell, any
HTML tag or other angle bracket (`<b>Verdict</b>: MERGE`,
`Verdict: MERGE <https://example.com/x>`, `Verdict: MERGE < x >`), `Verdict: MERGE (rebased)` and
every refusal (`Verdict: FIX: (blocking items)`, `Verdict: CHANGES REQUESTED`). Use Markdown
emphasis, not HTML, on the verdict line. A refusal therefore cannot hide on, before or after a line
with the word.

The evidence line for a review has its file name, the first 12 hex digits of its sha256, the
verdict text and the SHA it covers. Because the file name is printed, the base name of a `REVIEW`
(the part after the last `/`) must be plain ASCII: a letter or digit first, then letters, digits,
`.`, `_` and `-`. Anything else is refused with exit 1, before the file is read: a space, a quote,
a semicolon (the evidence separator), `@`, `+`, a control character, any non-ASCII character
(invisible or lookalike ones included), and a leading dash or dot. A base name that holds the word
`verdict` in any case is refused too. The directory part is not held to the allowlist, but the
whole argument is refused for a control character or a byte in 0x80 to 0x9f before anything is
printed, so no `FAIL:` line can carry such a byte. The resolved path (which includes
`LAND_ASK_REVIEWS_DIR`) gets the same refusal. The `FAIL:` lines for these name the problem and
never echo the name.

## Usage

```bash
tools/gate/land-ask-check.sh SHA REVIEW... [--checks FILE [--pr FILE] [--alerts FILE]] [--mutants SPEC LOG... | --no-mutants REASON]
tools/gate/land-ask-check.sh --mutants-only SHA SPEC LOG...
```

`SHA` is the full 40-hex head. At most one of `--mutants` and `--no-mutants` may follow the
review files.

### Where review files are found

A `REVIEW` that is an existing file is read as given. Any other `REVIEW` is a bare name, and is
looked up under the directory in `LAND_ASK_REVIEWS_DIR`:

```bash
LAND_ASK_REVIEWS_DIR=reviews tools/gate/land-ask-check.sh SHA round1.md
```

There is no default directory. When `LAND_ASK_REVIEWS_DIR` is unset or empty, a `REVIEW` that is
not an existing file fails with a message that names the variable; the check never guesses
where reviews live.

## Mutation evidence

`--mutants SPEC LOG...` adds proof that the mutation check for this head passed. Each `LOG` is
the output of `python3 tools/mutate.py [--slice K/N] SPEC` with a frame around it. The frame (the
header, start, end and `mutants rc=` lines below) is written by the caller's own wrapper; neither
`tools/mutate.py` nor `tools/mutate.sh` prints it. A log must:

- exist, and start with `mutants head=<SHA> spec=<SPEC> slice=<all|K/N> count=C`, where the SHA
  and the spec are the ones given on the command line, and `C` (at most 4 digits) is the same in
  every log and, when `SPEC` is a readable file, equal to the number of mutants it lists (a spec
  file that cannot be read as JSON with a `mutants` list fails; a `SPEC` that exists but is not a
  regular file fails, and one that does not exist is compared by name only);
- end with the line `mutants rc=0`;
- hold mutate.py's summary (`all M mutants killed`, or `slice K/N: all M mutants killed` for the
  header's slice, indented by spaces, `M` at most 6 digits and above 0) as the last line of that
  form, followed only by lines that start with `bitc:` and a space before the end line;
- hold exactly `M` lines that start with two spaces and `killed` above the summary;
- carry the run timing: exactly one `mutants start=N` line, the first line after the header that
  does not start with `bitc:` and a space, and exactly one `mutants end=E run_secs=R` line,
  immediately before the `mutants rc=` line, with `N`, `E` and `R` at most 10 digits, `E >= N`
  and `R = E - N`;
- hold no bad status line: one that starts with two spaces and then `SURVIVED`, `TIMEOUT`,
  `INVALID` or `NOT` (not applied) and a space, or mutate.py's failure summary (two spaces, then
  `a mutant survived`, with an optional `slice K/N:` before it). A mutant whose name contains
  `survived` or `reported` on a killed line is fine.

Together the logs must cover the spec exactly once: one `all` log, or slices `1/N` to `N/N` for
one `N`, none missing and none repeated, and the `M` values must add up to `C`. A `SPEC` or
`LOG` path may carry no control character, no byte in 0x80 to 0x9f and the word `verdict` in any
case (also with `*` characters inside it), since it is echoed on the evidence line; the check
refuses such a path without echoing it.

The evidence line is `mutants: SPEC S/C killed in n log(s): LOG sha256 <12 hex> run Rs; ...`.

`--no-mutants REASON` skips the mutation evidence. `REASON` must carry an owner ruling id of the
form `WORD-N@M` (`WORD` is 1 to 16 letters, `N` and `M` are digits; for example `R-12@3`), be at
most 300 characters and hold no control character and no byte in 0x80 to 0x9f.
Only the form of the id is checked; it is not looked up. The evidence line is
`mutants: skipped (REASON)`.

## CI check runs

`--checks FILE` adds proof that the head's CI is green. `--pr FILE` and `--alerts FILE` enable the
one exception below; when given, a bad `--pr` file, or an `--alerts` file that is not an array or
is not empty, fails the check even when every run succeeded. Each takes exactly one operand
(which may not start with `--`) and at most once. The three may appear anywhere among the review
files, before `--mutants` or `--no-mutants`. `--pr` or
`--alerts` without `--checks`, an option twice or without an operand, one placed after
`--mutants` or `--no-mutants`, and any of the three in `--mutants-only` mode are usage (exit 2).

- `FILE` for `--checks` is the head's check runs as saved from the check-runs API: one strict JSON
  object (no second document, no `NaN` or `Infinity`, no repeated key) with an integer `total_count` equal to the
  number of runs listed, and at least one run. Every run has a string `name`, `head_sha` and
  `status`, and a `conclusion` that is a string or null.
- Every run must have `head_sha` equal to the SHA, status `completed` and conclusion `success`.
  All matches are exact and case-sensitive. A missing or unparsable file, a missing page, zero
  runs, or any other run fails with exit 1 and `FAIL: checks:` lines.
- `--pr` is the PR as saved by the PR view command (a string `author.login` and a string
  `headRefOid`); `--alerts` is the open code-scanning alerts as saved from the API (a JSON array).
  Both are read as strict JSON like the `--checks` file: one document, no `NaN` or `Infinity`, no
  repeated key.
  When given, each file is checked even if no run needs the exception: a bad `--pr` file, or an
  `--alerts` file that is not an array or holds any element, fails.

**The CodeQL exception.** A run named exactly `CodeQL`, completed with conclusion `neutral`,
whose `output.title` is exactly `N configurations not found` (`N` is 1 to 6 ASCII digits, nothing
before or after) does not block, only when all of these hold: `--pr` and `--alerts` are both
given and valid; the PR author login is exactly `app/dependabot` or `dependabot[bot]`; the PR's
`headRefOid` is the SHA; the alerts array is empty; exactly one run is named `CodeQL`; and every
other run is completed success on the SHA. Any other neutral run is not excused.

No `FAIL:` line or evidence line prints a run name, title, login or other text from the JSON, only
fixed words and counts. On a pass one line follows the `review:` line and comes before any
`mutants:` line:

```text
checks: R check runs, S success
checks: R check runs, S success; CodeQL neutral excused: dependabot PR, 0 open alerts
```

The JSON is read with `python3`, so it is needed with `--checks`.

## Mutants-only mode

`--mutants-only SHA SPEC LOG...` runs the same mutation checks with no review file, for a
change whose reviews come later. `--mutants-only` must be the first argument. On a pass it
prints exactly two lines:

```text
mutants-only: SPEC S/C killed in n log(s): LOG sha256 <12 hex> run Rs; ...
not a land-ask approval: no review was checked
```

Neither line starts with `review:` or contains `Verdict`, so the output cannot be mistaken for a
reviewed land ask, and passing it to the normal mode as a review fails.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Every check passed. The evidence is on stdout. |
| 1 | A review, a mutation log or the CI check runs failed a check. `FAIL:` lines on stderr say which (one or more can print). |
| 2 | Usage (a bad SHA, a missing argument, options that do not go together, `--mutants-only` not first), or a bash older than 4. |

## Fails closed

- A missing review, a review whose head line does not name the SHA (or that has no head line, or
  head lines naming two), no verdict line, two different verdict
  lines, and any text but the strict approval all fail.
- A bare review name with no `LAND_ASK_REVIEWS_DIR` fails; nothing is searched for.
- A mutation log that is cut short, in the old format, for another head or spec, short of a
  slice, or with any bad status line fails; so does a count that does not add up.
- A mutation log that is missing, or one of several logs that fails, fails the whole check: a
  good log never covers for a bad one.
- With `--checks`, a check-runs, `--pr` or `--alerts` file that is missing, not strict JSON or
  not the expected shape fails, as does any run that is not completed success on the head and not
  the one excused CodeQL run; if `python3` is missing or its reader does not exit 0, the check
  fails.
- Under a bash older than 4 the check exits 2 before it reads anything, instead of running with
  features that bash lacks.

## Known limits

- A head line in a table or behind an HTML tag is not read: beside a strict head line it is
  ignored, and alone it leaves the review with no head line, so the review fails.
- A head named under another label (such as `Head SHA:`, `Head commit:` or `Reviewed-head:`), or
  written with an HTML entity, a backslash escape before the separator (`Head\:`) or a Unicode
  lookalike separator (a fullwidth colon, a minus sign), split from its separator by a line break
  inside a paragraph, set after a Unicode line or paragraph separator (U+2028, U+2029) in the
  middle of a line, or led by a letter in any script (such as `é Head:`, which is read as a
  letter in a UTF-8 locale), is not read: beside a strict head line it is ignored.
- A word `verdict` written so the check cannot find it (a zero-width space, an HTML entity, an
  HTML tag or a line break inside it, such as `Verd&#105;ct` or `Ver<span></span>dict`) hides
  that line from the check.
- Two approvals that differ only in a final `.` (`Verdict: MERGE.` beside `> Verdict: MERGE`)
  count as two different approvals, and the review fails.
- A refusal written with no use of the word at all (a line such as `CHANGES` with no `verdict` on
  it) is not read; the review's own verdict line is the one the check trusts.
- A `SPEC` path that does not exist is compared by name only; its mutant count is not checked.
- The same review given twice is listed twice on the evidence line.
- With neither `sha256sum` nor `shasum` on the host, the hash on the evidence line is empty.
- `tests/land-ask-check-spec.bats` finds a suite that reads a mutant spec by the literal text
  `mutants/` only.

The spec and `tools/mutate.py` come from the pull request's own head, so a reviewer must check
any change to them.
