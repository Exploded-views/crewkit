# Slips get a mechanism

A slip is a mistake that reached, or nearly reached, something it shouldn't have: a push before
a check ran, a gate read as green when it hadn't run, a step skipped. The first slip happens.
The same slip a second time is the team's fault, because it knew and didn't prevent it. A note
that says "be careful next time" prevents nothing. An enforced check does.

## The rule

- **Every slip gets an enforced mechanism** that makes it impossible, or at least loud: a git
  hook, a CI or local gate, a lint, or a test. Write it test-first, like any other change: the
  failing test that reproduces the slip comes first.
- **Prefer a mechanism that covers new repos and sessions by default** (a host-wide hook, a
  shared template, a lint every repo runs) over one each repo must remember to install.
- **Check first whether a mechanism already failed.** If one existed and the slip got past it,
  fix the mechanism and its test, not the note.
- **Every slip gets a slip-log entry**: what happened, the root cause, the mechanism, and the
  test that proves the mechanism works. An entry without a mechanism and a test isn't finished.
- **Never bypass a mechanism.** No `--no-verify`, no `-c core.hooksPath=`, no skipping a gate,
  no "just this once". Only the owner may bypass, and the owner does it themself.
- **Tell the owner plainly** when a slip happens, before the fix, not after it.

## The slip log

`crewkit init` and `join` will create (planned) a slip log on each node, from `templates/slips.md`. One entry
per slip:

```markdown
## <date>: <one-line title>

- **What happened:** the slip, in one or two sentences.
- **Root cause:** why it could happen at all (not who did it).
- **Mechanism:** <name of the hook, gate, lint or test>, then what it does.
- **Test:** <name of its test>, then what fails without the mechanism and passes with it.
- **Was there an earlier mechanism?** If one failed, what was wrong with it and how it was fixed.
```

`crewkit doctor` will check (planned) that the log exists and that every entry names its
mechanism and its test.

## Checking the log

`tools/lint-slips.py` checks that every entry names its mechanism and its test:

```sh
tools/lint-slips.py slips.md --ratchet slips-ratchet.json
```

**Entries.** Two shapes are read. A heading entry, as above, starts at a `##` heading that begins
with the date. A one-line entry is a bullet at the left margin that begins with the date:

```markdown
- 2026-01-28: the tea was poured early. Mechanism: `kettle-gate`. Test: tests/test_kettle.py.
```

An entry runs to the next one, or to a `#` heading. A heading with no real date is an undated
entry, and so is an undated bullet at the left margin unless it sits under a heading entry. An
undated entry is never complete. Text in HTML comments and code fences supplies no fields. Any
Unicode line break ends a line, and invisible format characters are ignored.

A line whose first word is a date, such as a `###` heading, a `+` bullet or an indented line, is
reported as an entry of its own, so that a new slip written that way cannot pass as part of the
one above. Start it with `-` or `##` at the left margin, or, if it belongs to the text above, move
the date off the start of the line. A dated line inside a comment or code fence is reported the
same way: move it out, or take the date off the start of the line. A date is written `YYYY-MM-DD`.
Its near forms at the start of such a line are reported too: one or two digits for month and day,
with `-` or `/` twice. A slash form with another `/` after it is a path.

**The bar.** The lint catches what an honest writer gets wrong by accident, not someone who sets
out to fool it.

**Fields.** `Mechanism:` (or `Mechanisms:`) and `Test:` (or `Tests:`) each have to **start** with a
name: a code or config file, an issue or pull request (`#N`, `repo#N`, `owner/repo#N`), or a name
in backticks of at least three characters. A lone filler word in backticks, such as `none`, `n/a`,
`pending` or `not yet`, is not a name. Blanks, list markers, task boxes and punctuation may stand
before the name, and any prose after it; words or a `?` before it mean the field names nothing. A
document (`.md`, `.markdown`, `.txt`, `.rst`, `.adoc`) does not count: a note is not a mechanism.
A field ends at the next `Mechanism:` or `Test:` label, a labelled bullet, a `#` heading or the end
of the entry. A label on a list item's own line also ends its field at the next item at the same or
a smaller indent. A label anywhere in a list item (the innermost one, a one-line entry included)
ends it at a blank line followed by text indented no deeper than the item's marker. A file with no
common code extension, such as `hooks/pre-push` or `Makefile`, goes in backticks. A label inside a code span is not a label.

**No mechanism yet.** Say so, with something to follow up and a date to look again. No test is
needed until there is a mechanism:

```markdown
- **Mechanism:** none yet (follow-up: fu-12, look again: 2026-02-15)
```

The id is `#N`, `repo#N`, `owner/repo#N` or a hyphenated id, in backticks or not. The date may not
be past, and may be at most 30 days after the entry's own date. A `Mechanism:` value that says
"none yet" anywhere has to start with this form, and a `Test:` cannot say "none yet".

**The ratchet.** A log that already has unfinished entries can adopt the check without rewriting
them. The ratchet file holds two keys:

```json
{"since": "2026-01-01", "incomplete": 1}
```

Every incomplete entry dated `since` or later is a finding. Incomplete entries dated earlier, and
undated ones, are only counted. More than `incomplete` is a finding, which names the last 10 and
says why. Fewer is a finding too, until `--lower` writes the new number; it writes only when there
is no other finding. The tool never raises the number. An entry's date later than tomorrow is
always a finding; a line reported for its shape gets only that reason.

**Exit status.** 0 clean, 1 findings (line, date and reason, never the entry's text), 2 cannot
judge: bad usage, a missing or malformed file, or a log with no entries, such as a new one. A new
log from the template exits 2 until its first entry, so a caller such as `crewkit doctor` has to
treat that as a new log.

**Limits.** It checks that a mechanism and a test are named, not that they exist or catch the slip.
A name in backticks, Node.js, a colour such as `#123456` and a word such as `TBD-#12` are taken on
trust. A word before a label ("Failed Test:") does not stop it being read, labels inside ordinary
quotes are read, and a code span is read one line at a time. A name in a deeper bullet under an
empty label counts as the field's name. List items and fences inside a blockquote are not seen as
such. A bullet with a bold label nested in a field ends the field. A stray backtick earlier on a
line can hide the labels after it. `__Mechanism:__` is not a label. A `#` heading right under a list
item ends the field but does not close the item. A date in an HTML tag or in another form
(`03/02/2026`, `2 March`) is not seen as a date, so such a bullet under a heading entry is part of
it. The count cannot see one old entry fixed while a new one is added with an old date or none. A
look-again date moved by an edit shows only in the log's own history.

## A worked example: an empty scan read as clean

- **What happened:** a privacy scan was run through a wrapper against a mistyped path to its
  private term list. The scan failed, but the wrapper threw away its exit status and its error
  output. Nothing was printed, and the empty output was read as "0 hits".
- **Root cause:** the caller read empty output as a pass. It didn't check the exit status, and a
  clean result didn't show its own coverage.
- **Mechanism:** `tools/scrub.sh` prints the number of patterns it loaded on every run, and its
  clean line carries that count; evidence of a clean scan must quote the count. Callers check the
  exit status.
- **Test:** `tests/scrub-count.bats` checks that every run prints the loaded pattern count and that
  the clean line carries it, and that a missing or comment-only list still fails.
- **Was there an earlier mechanism?** Yes: the scan already failed on a missing or empty list. The
  wrapper threw that failure away, so the fix is to make the result show its coverage and to
  check the exit status, not to add another failure the wrapper could also discard.

The same shape applies to any check: a check whose silence means "pass" must show its own
coverage (how many patterns, files, commits or cases it read) and fail when that's zero.
