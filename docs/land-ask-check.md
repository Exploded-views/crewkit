# Land-ask check

`tools/gate/land-ask-check.sh` is the check to run before asking for a pull request to be
landed. It reads the review files that cover the head commit and, optionally, the logs of a
mutation run for that head, and prints one evidence line for each part. It fails closed: the
only way to exit 0 is for every check to pass.

It needs bash 4 or newer. Stock macOS ships bash 3.2: install a newer bash and put it first on
`PATH`. With `--mutants` and a spec that is a regular file it also needs `python3`, to count the
spec's mutants.

## What it checks

For each review file:

- The file exists (see [Where review files are found](#where-review-files-are-found)).
- It names the full 40-hex head SHA it covers on a head line: `Head: <sha>` or `Reviewed head: <sha>`,
  with any separator a verdict line takes (a colon, `=`, an em or en dash, or a hyphen and a space)
  (any case; `*`, `_`, backticks and carriage returns are removed first; leading spaces or `>` are
  allowed). Every head line in the file must name that SHA and nothing else, so a review of another
  head that names this SHA in a `delta from` or `Base:` line does not cover it.
- It holds at least one `Verdict:` line, and every such line is a strict approval.
- All its `Verdict:` lines say the same thing.

A line counts when it holds the word `verdict` in any case, optional spaces, and a separator: a
colon, `=`, an em or en dash, or a hyphen followed by a space, anywhere on the line. `*`, `_`,
backticks, carriage returns and HTML tags are removed before the line is read, so `**Verdict:**`,
`__Verdict__:`, `` `Verdict`: `` and `<b>Verdict</b>:` all count. A quoted line, a fenced line, a
list item and `Overall Verdict:` count too, so a refusal cannot hide under an approval. Each line
is reduced to the text after the separator, with the ends trimmed. That text must be exactly one of:

- `APPROVE`, `APPROVED`, `SAFE` or `MERGE`, in any case;
- optionally followed by `WITH NITS` (a space or a hyphen before each word);
- optionally followed by one `.` or `!`.

Nothing else may follow: no parenthetical, no comment. `Verdict: MERGE (rebased)` fails. A
refusal term anywhere in the text fails it too: `CHANGES`, `UNSAFE`, `BLOCK`, `REJECT`, a
question mark, `NOT READY`, and the words `FIX`, `FIXES`, `NO`, `NOT`, `NEVER`, `DONT`,
`DON'T`, `HOLD` and `YET`. A `## Verdict` heading with no separator is not a verdict line.

Separately, any line that holds the word `verdict` (any case, any suffix; read with `*`, `_`,
backticks and carriage returns removed and HTML tags kept) fails the review when a refusal term
follows the word on that line, whatever separator or markup comes between: a table cell, `is`, a
parenthetical, an escaped or full-width colon, a link, an HTML comment or an attribute. An approval
inside an HTML comment or an attribute is not read as a verdict line.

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
tools/gate/land-ask-check.sh SHA REVIEW... [--mutants SPEC LOG... | --no-mutants REASON]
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
| 1 | A review or a mutation log failed a check. `FAIL:` lines on stderr say which (one or more can print). |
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
- Under a bash older than 4 the check exits 2 before it reads anything, instead of running with
  features that bash lacks.

## Known limits

- A head line is read only as a plain line: `Head:` or `Reviewed head:` at its start, after spaces
  or `>`. A list item, a heading or a tag around the label is not read, and an upper-case SHA does
  not match, so such a review fails.
- An invisible character (a zero-width space) inside the word `verdict` hides that line from both
  verdict checks.
- A review that quotes a refusal term on a line with the word `verdict` fails, even in prose.
- A `SPEC` path that does not exist is compared by name only; its mutant count is not checked.
- The same review given twice is listed twice on the evidence line.
- With neither `sha256sum` nor `shasum` on the host, the hash on the evidence line is empty.
- `tests/land-ask-check-spec.bats` finds a suite that reads a mutant spec by the literal text
  `mutants/` only.

The spec and `tools/mutate.py` come from the pull request's own head, so a reviewer must check
any change to them.
