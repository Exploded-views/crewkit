#!/usr/bin/env python3
"""lint-slips.py: every entry of a slip log names its mechanism and its test.

    tools/lint-slips.py LOG --ratchet FILE [--today YYYY-MM-DD] [--lower]

LOG is UTF-8 Markdown; any Unicode line break ends a line and invisible format characters are
deleted. The bar: it catches what an honest writer gets wrong by accident, not someone who sets
out to fool it. An entry starts at a `## ` heading, or at a bullet at the left margin (`- ` or
`* `) that starts with a date (`**` may come first), and runs to the next entry or `# ` heading.
A heading with no real date is an undated entry, and so is an undated left-margin bullet that does
not follow a heading entry (under one it is part of that entry). Text in HTML comments and code
fences supplies nothing, and neither does other text before the first entry.

A line that starts with a date (after blanks, punctuation or a list number) and is no entry start,
such as `### <date>`, `+ <date>` or an indented bullet, is an entry of its own, never complete: a
new slip written that way must not pass as the text above. So is such a line, or an entry start,
inside a comment or a code fence. A date later in a line is just text. A date is written
YYYY-MM-DD, but its near forms at the start of a line are seen too: one or two digits for month and
day, with `-` or `/` twice (a slash form with another `/` after it is a path).

An entry is complete when its `Mechanism:` (or `Mechanisms:`) and `Test:` (or `Tests:`) fields each
start with a name: a code or config file, an issue or PR (`#N`, `repo#N`, `owner/repo#N`), or a
name in backticks (a lone filler word such as `none`, `n/a` or `pending` is none). Blanks, list
markers, task boxes and punctuation, but no `?`, may stand before it, and any prose after it. A file
with no common code extension, such as hooks/pre-push or Makefile, goes in backticks. Documents
(.md .markdown .txt .rst .adoc) do not count. A field ends at the next Mechanism or Test label, a
labelled bullet, a `#` heading or the end of the entry. A label on a list item's own line also ends
its field at the next item at the same or a smaller indent. A label anywhere in a list item (the
innermost one, a one-line entry included) ends it at a blank line followed by text indented no
deeper than the item's marker. With no mechanism yet, and no test needed, write:

    Mechanism: none yet (follow-up: <id>, look again: YYYY-MM-DD)

<id> is `#N`, `repo#N` or a hyphenated id such as fu-12. The look-again date may not be past, or
more than 30 days after the entry's date. "none yet" anywhere in a Mechanism value has to be that
form, and a Test cannot say it. An undated entry is never complete.

FILE is JSON, {"since": "YYYY-MM-DD", "incomplete": N}. An incomplete entry dated `since` or later
is a finding. Older and undated ones are counted: more than N is a finding, which also says why for
the last 10 of them, and so is fewer, until --lower writes the new count (only when there is no
other finding). Nothing here raises N. An entry's date later than tomorrow is always a finding (a
misshaped line gets only its own reason).

Known limits: it checks that a mechanism and a test are named, not that they exist or catch the
slip. A backticked name, Node.js, a colour such as #123456 and a word such as TBD-#12 are taken on
trust. A word before a label ("Failed Test:") does not stop it being read, labels inside ordinary
quotes are read, and a code span is read one line at a time. A name in a deeper bullet under an empty
label counts as the field's name. List items and fences inside a blockquote are not seen as such. A
bullet with a bold label nested in a field ends the field. A stray backtick earlier on a line can
hide the labels after it. `__Mechanism:__` is not a label. A `#` heading right under a list item ends
the field but does not close the item. A date in an HTML tag or in another form (03/02/2026, 2 March)
is not seen as a date, so such a bullet under a heading entry is part of it. A path such as
2026/03/03.md at the start of a wrapped line is taken for a date and reported. An inverted or a
full-width question mark before a name is skipped as punctuation. The count cannot see one old entry
fixed while a new one is added with an old date or none. An N above the real count is a finding, but
one that passes as soon as more old entries fill it, new ones or ones a later version of this lint
begins to catch: lower it at once. A look-again date moved by an edit is only visible in the log's
own history.

Exit 0 clean; 1 findings on stdout (line, date, reason; never the entry's text); 2 cannot judge
(usage, a bad --today, LOG or FILE missing, unreadable or malformed, no entries), on stderr.
"""
import datetime
import heapq
import json
import os
import re
import shlex
import stat
import sys
import tempfile
import unicodedata
from bisect import bisect_left, bisect_right
from pathlib import Path

USAGE = "usage: lint-slips.py LOG --ratchet FILE [--today YYYY-MM-DD] [--lower]"
FORM = "'Mechanism: none yet (follow-up: <id>, look again: YYYY-MM-DD)'"
EXTENSIONS = ("py|sh|bash|zsh|bats|awk|sed|js|mjs|cjs|ts|tsx|jsx|go|rs|rb|pl|php|java|kt|swift|cc|cpp|hpp|"
              "sql|tf|yml|yaml|json|toml|ini|cfg|conf|mk|nix|ps1|service|timer")
DOCUMENTS = "md|markdown|txt|rst|adoc"
FILLER = {"none", "n/a", "tbd", "todo", "unknown", "not applicable",
          "pending", "later", "not yet", "to do", "tba", "to be done", "to be written"}

FENCE = re.compile(r"[ \t]*(?:(?:[-*+]|[0-9]{1,9}[.)])[ \t]+)*(`{3,}(?=[^`]*$)|~{3,})")
# A run of backticks, or the end of a line: what code spans are made of.
RUN = re.compile(r"`+|\n")
TOP_HEADING = re.compile(r"#(?:[ \t]|$)")
HEADING = re.compile(r"##[ \t]+")
BULLET = re.compile(r"[-*][ \t]+(?:\*\*)?")
DATE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}(?![0-9])")
# A line whose first word is a date: only blanks, punctuation, list numbers and task boxes before it.
# Its near forms count: one or two digits for month and day, with `-` or `/` twice. A slash form with
# another `/` after it is a path.
DATED_LINE = re.compile(r"(?:\[[xX]\]|[0-9]{1,9}[.)]|[\W_])*"
                        r"([0-9]{4}(?:-[0-9]{1,2}-[0-9]{1,2}(?![0-9])|/[0-9]{1,2}/[0-9]{1,2}(?![0-9/])))")
MISSHAPED = ("a line that starts with a date must be an entry, '- <date>' or '## <date>' at the left margin; "
             "if it is part of the text above, move the date off the start of the line; "
             "a date is written YYYY-MM-DD")
HIDDEN = ("a dated line inside a comment or code fence is not read as an entry; "
          "move it out, or take the date off the start of the line")
LABEL = re.compile(r"(?<![\w`-])(?:\*\*)?(Mechanism|Test)s?(?:\*\*)?:(?:\*\*)?")
# A list item's marker, after its indent.
ITEM = re.compile(r"^([ \t]*)(?:[-*+]|[0-9]{1,9}[.)])(?=[ \t]|$)", re.MULTILINE)
# One or more blank lines, and the indent of what follows. It takes a whole run at once, so stays linear.
BREAK = re.compile(r"\n(?:[^\S\n]*\n)+([^\S\n]*)")
# A `#` heading of any level ends a field.
ANY_HEADING = re.compile(r"^[ \t]*#{1,6}(?:[ \t]|$)", re.MULTILINE)
# A bullet with a label of its own (**Root cause:**, Root cause:) ends the field before it.
LABELLED_BULLET = re.compile(r"^[ \t]*[-*][ \t]+(?:\*\*[^*\n]+?(?:[:?]\*\*|\*\*:)|[A-Z][A-Za-z' ]{0,40}[:?](?=\s|$))",
                             re.MULTILINE)
TO_BUILD = re.compile(r"(?<![\w-])Mechanism to build(?:\*\*)?:")
NONE_YET = re.compile(r"(?<![A-Za-z0-9])none\s*yet(?![A-Za-z0-9])", re.IGNORECASE)
# What may stand before a value's name: blanks, list markers and numbers, task boxes and punctuation,
# but not what a name starts with (a backtick, `#12`, `.github/`, `/etc/`, `~/`).
SKIPPED = r"\s|\[[ xX]\]|[0-9]{1,9}[.)](?=\s)|~(?!/)|\.(?![\w/])|/(?![\w.])|#(?![0-9])|&(?!#)|[^\w\s`#./~&?]|_"
# A `?` is not skipped: what starts with one names nothing.
SKIP = re.compile(rf"(?:{SKIPPED})*")
# "none yet" is looked for behind backticks and a `?` too.
LEAD = re.compile(rf"(?:{SKIPPED}|[?`])*")
NONE_FORM = re.compile(r"none\s+yet\s*\(\s*follow-up:([^,()]*),\s*look\s+again:([^,()]*)\)", re.IGNORECASE)
ISSUE = r"(?:(?:[A-Za-z0-9][\w.-]*/)?[A-Za-z0-9][\w.-]*)?#[0-9]+(?![\w-])"
ISSUE_NAME = re.compile(ISSUE)
FOLLOW_UP = re.compile(rf"{ISSUE}|[A-Za-z][A-Za-z0-9]*(?:-[A-Za-z0-9]+)+")
SPAN_NAME = re.compile(r"`+([^`\n]+)`+")
DOCUMENT_PATH = rf"[\w./~\\-]*\.(?:{DOCUMENTS})(?![\w-]|\.\w)"
DOCUMENT_AT = re.compile(DOCUMENT_PATH, re.IGNORECASE)
# The lookbehind keeps a search from starting inside a run, so a long span stays linear.
DOCUMENT = re.compile(rf"(?<![\w./~\\-]){DOCUMENT_PATH}", re.IGNORECASE)
PATH_TOKEN = re.compile(r"[\w./~\\@+-]+")
# .c and .h need a stem that reads as one: section 4.c is no file.
CODE_FILE = re.compile(rf"(?:[\w-]\.(?:{EXTENSIONS})|(?<![\w-])(?=[\w-]*[^\W\d_])[\w-]{{2,}}\.[ch])\Z")


class CannotJudge(Exception):
    pass


def real_date(text):
    """The date TEXT spells as YYYY-MM-DD, or None."""
    if not DATE.fullmatch(text):
        return None
    try:
        return datetime.date.fromisoformat(text)
    except ValueError:
        return None


def spelled(text):
    """The date TEXT, a near form included, spells, or None."""
    try:
        return datetime.date(*map(int, re.split("[-/]", text)))
    except ValueError:
        return None


def openers(text):
    """[(start, end)] of the code span each backtick run of TEXT would open, in order.

    A run opens one when a later run of exactly its length is on the same line; the next such run
    closes it. One pass, from the end."""
    found, later = [], {}
    for run in reversed(list(RUN.finditer(text))):
        if run.group() == "\n":
            later.clear()
            continue
        length = len(run.group())
        if length in later:
            found.append((run.start(), later[length]))
        later[length] = run.end()
    return found[::-1]


def code_spans(text):
    """[(start, end)] of TEXT's code spans: a run inside one opens no other."""
    spans, at = [], 0
    for start, end in openers(text):
        if start >= at:
            spans.append((start, end))
            at = end
    return spans


def uncommented(line, inside):
    """LINE without its commented text, and whether a comment is still open at its end.

    A `<!--` quoted in a code span hides nothing."""
    out, at = [], 0
    spans, next_span, comment = openers(line), 0, line.find("<!--")
    while at < len(line):
        if inside:
            end = line.find("-->", at)
            if end < 0:
                break
            out.append(" ")
            at, inside = end + 3, False
            continue
        while next_span < len(spans) and spans[next_span][0] < at:
            next_span += 1
        if 0 <= comment < at:
            comment = line.find("<!--", at)
        span = spans[next_span] if next_span < len(spans) else None
        if span and (comment < 0 or span[0] < comment):
            out.append(line[at:span[1]])
            at = span[1]
        elif comment >= 0:
            out.append(line[at:comment])
            at, inside = comment + 4, True
        else:
            out.append(line[at:])
            break
    return "".join(out), inside


def visible(lines):
    """LINES with fenced and commented text blanked, so line numbers hold."""
    shown, fence, comment = [], None, False
    for line in lines:
        if fence:
            if re.fullmatch(rf"[ \t]*{fence[0]}{{{len(fence)},}}[ \t]*", line):
                fence = None
            shown.append("")
            continue
        opener = None if comment else FENCE.match(line)
        if opener:
            fence = opener.group(1)
            shown.append("")
            continue
        text, comment = uncommented(line, comment)
        shown.append(text)
    if fence or comment:
        raise CannotJudge("a comment or a code fence is still open at the end of the log")
    return shown


def entries(lines, shown):
    """[(line number, date or None, text, stray)] of the log's entries, in file order.

    SHOWN is LINES without their hidden text. A dated line that is misshaped or hidden is an entry
    too: its text is None and `stray` says why. A misshaped one also stays in the entry above."""
    found, strays, body, under_heading = [], [], None, False
    for number, (raw, line) in enumerate(zip(lines, shown), 1):
        heading, bullet = HEADING.match(line), BULLET.match(line)
        start = heading or bullet
        day = DATE.match(line, start.end()) if start else None
        dated = None
        if heading or (bullet and (day or not under_heading)):
            under_heading = bool(heading)
            body = [line]
            found.append((number, real_date(day.group()) if day else None, body))
        else:
            if TOP_HEADING.match(line):
                body, under_heading = None, False
            elif body is not None:
                body.append(line)
            dated = DATED_LINE.match(line)
            if dated:
                strays.append((number, spelled(dated.group(1)), None, MISSHAPED))
        hidden = DATED_LINE.match(raw)
        seen = DATED_LINE.match(line)
        if hidden and not (seen and seen.group(1) == hidden.group(1)):
            strays.append((number, spelled(hidden.group(1)), None, HIDDEN))
    whole = [(number, day, "\n".join(body), None) for number, day, body in found]
    return sorted(whole + strays, key=lambda entry: entry[0])


def width(blanks):
    """The indent BLANKS make, a tab counting as 4."""
    return len(blanks) + 3 * blanks.count("\t")


def list_ends(text, labels):
    """For each position of LABELS (ascending), where TEXT's lists end a field that starts there.

    A label belongs to the innermost list item still open where it stands. A blank line followed by
    text indented no deeper than that item's marker ends its field; so does the next item at its
    indent or less, but only for a label on the item's own line. An item on the first line is a
    one-line entry itself, which no other item ends."""
    breaks, marks, label = 0, 1, 2
    events = [(m.start(), marks, width(m.group(1))) for m in ITEM.finditer(text)]
    events += [(m.start(), breaks, width(m.group(1))) for m in BREAK.finditer(text) if m.end() < len(text)]
    events += [(at, label, 0) for at in labels]
    items, still_open, unbroken, holders = [], [], [], []
    for at, kind, indent in sorted(events):
        if kind == label:
            holders.append((at, still_open[-1] if still_open else None))
            continue
        while still_open and still_open[-1]["indent"] >= indent:
            if kind == marks and still_open[-1]["start"] == 0:
                break
            still_open.pop()["end"] = at
        if kind == breaks:
            while unbroken and -unbroken[0][0] >= indent:
                items[heapq.heappop(unbroken)[1]]["blank"] = at
            continue
        line_end = text.find("\n", at)
        item = {"indent": indent, "start": at, "line": len(text) if line_end < 0 else line_end,
                "end": len(text), "blank": len(text)}
        heapq.heappush(unbroken, (-indent, len(items)))
        items.append(item)
        still_open.append(item)
    return [len(text) if item is None else item["end"] if at < item["line"] else item["blank"]
            for at, item in holders]


def fields(text):
    """{"Mechanism": [value, ...], "Test": [value, ...]} of one entry."""
    spans = code_spans(text)
    opens = [start for start, _ in spans]

    def quoted(at):
        i = bisect_right(opens, at) - 1
        return i >= 0 and at < spans[i][1]

    labels = [m for m in LABEL.finditer(text) if not quoted(m.start(1))]
    stops = sorted([m.start() for m in labels] + [m.start() for m in LABELLED_BULLET.finditer(text)]
                   + [m.start() for m in ANY_HEADING.finditer(text)])
    values = {"Mechanism": [], "Test": []}
    for m, list_end in zip(labels, list_ends(text, [m.start() for m in labels])):
        i = bisect_left(stops, m.end())
        end = min(stops[i] if i < len(stops) else len(text), list_end)
        values[m.group(1)].append(text[m.end():end])
    return values


def bare(value):
    """VALUE from its first word on."""
    return value[LEAD.match(value).end():]


def names(value):
    """(VALUE starts with a name, VALUE starts with a document). Prose may follow, never come first."""
    at = SKIP.match(value).end()
    span = SPAN_NAME.match(value, at)
    if span:
        inner = span.group(1).strip()
        if DOCUMENT.search(inner):
            return False, True
        word = (len(inner) >= 3 and any(c.isalpha() for c in inner)
                and " ".join(inner.casefold().split()) not in FILLER)
        return word or bool(ISSUE_NAME.fullmatch(inner)), False
    if DOCUMENT_AT.match(value, at):
        return False, True
    if ISSUE_NAME.match(value, at):
        return True, False
    token = PATH_TOKEN.match(value, at)
    return bool(token and CODE_FILE.search(token.group().rstrip("._~"))), False


def none_yet_reasons(value, day, today):
    form = NONE_FORM.match(value)
    if not form:
        return [f"'none yet' must read {FORM}"]
    out = []
    ident = form.group(1).strip()
    if len(ident) > 1 and ident[0] == ident[-1] == "`":
        ident = ident[1:-1]
    if not FOLLOW_UP.fullmatch(ident):
        out.append("'none yet' follow-up id is missing or malformed")
    again = real_date(form.group(2).strip())
    if not again:
        return out + ["'none yet' look-again date is missing or malformed"]
    if again < today:
        out.append("'none yet' look-again date is past")
    if (again - day).days > 30:
        out.append("'none yet' look-again date is more than 30 days after the entry's date")
    return out


def reasons(day, text, today):
    """Why the entry is incomplete; [] when it is complete."""
    if day is None:
        return ["undated entry (start it with a real date, YYYY-MM-DD)"]
    values = fields(text)
    none_yet = [v for v in values["Mechanism"] if NONE_YET.search(v)]
    if none_yet:
        return list(dict.fromkeys(why for v in none_yet for why in none_yet_reasons(bare(v), day, today)))
    out = []
    for kind, found in values.items():
        judged = [names(v) for v in found]
        named, document = any(n for n, _ in judged), any(d for _, d in judged)
        if kind == "Test" and any(NONE_YET.search(v) for v in found):
            out.append(f"Test says 'none yet'; a mechanism without a test is logged as {FORM}; a field runs on "
                       "to the next label, so a remark such as 'none yet' about something else has to go before "
                       "both the Mechanism and the Test label, or in a bullet with a label of its own")
        elif not found and kind == "Mechanism" and TO_BUILD.search(text):
            out.append(f"'Mechanism to build:' is not a mechanism; until one exists, log it as {FORM}")
        elif not found:
            out.append(f"no {kind} field")
        elif not named and document:
            out.append(f"{kind} names only a document (a note is not a {kind.lower()}); "
                       f"put the name of a real one first, or until one exists log it as {FORM}")
        elif not named:
            empty = all(SKIP.match(v).end() == len(v) for v in found)
            out.append(f"{kind} names nothing: it does not start with a name "
                       "(a code file, #N or a name in backticks); put the name first; a file with no common "
                       "code extension, such as hooks/pre-push, Makefile or tests/page.html, goes in backticks"
                       + ("; put the name on the label's line, or indent it under the label" if empty else ""))
    return out


def read(path):
    try:
        return Path(path).read_bytes()
    except OSError as e:
        raise CannotJudge(f"{path}: cannot read ({e.strerror})") from None


def read_log(path):
    try:
        text = read(path).decode("utf-8")
    except UnicodeDecodeError:
        raise CannotJudge(f"{path}: not UTF-8") from None
    # Format characters (a byte order mark, a zero-width space, a soft hyphen) show nothing.
    lines = "".join(c for c in text if unicodedata.category(c) != "Cf").splitlines()
    found = entries(lines, visible(lines))
    if not found:
        raise CannotJudge(f"{path}: no entries read")
    return found


def unique(pairs):
    if len(dict(pairs)) != len(pairs):
        raise ValueError("a key is repeated")
    return dict(pairs)


def read_ratchet(path, today):
    data = read(path)
    try:
        table = json.loads(data.decode("utf-8"), object_pairs_hook=unique)
    except (ValueError, RecursionError):
        raise CannotJudge(f"{path}: not JSON with each key once") from None
    if not isinstance(table, dict) or set(table) != {"since", "incomplete"}:
        raise CannotJudge(f"{path}: needs exactly the keys since and incomplete")
    since = real_date(table["since"]) if isinstance(table["since"], str) else None
    count = table["incomplete"]
    if not since or since > today:
        raise CannotJudge(f"{path}: since must be a date, YYYY-MM-DD, not later than today")
    if type(count) is not int or count < 0:
        raise CannotJudge(f"{path}: incomplete must be a whole number of 0 or more")
    return since, count


def write_ratchet(path, since, count):
    target, temp = os.path.realpath(path), None
    try:
        handle, temp = tempfile.mkstemp(dir=os.path.dirname(target), prefix=".ratchet-")
        with os.fdopen(handle, "w", encoding="utf-8") as out:
            out.write(json.dumps({"since": since.isoformat(), "incomplete": count}) + "\n")
        os.chmod(temp, stat.S_IMODE(os.stat(target).st_mode))
        os.replace(temp, target)
    except OSError as e:
        if temp and os.path.exists(temp):
            os.unlink(temp)
        raise CannotJudge(f"{path}: cannot write ({e.strerror})") from None


def parse(args):
    """(log, ratchet, today, lower), or raise CannotJudge."""
    options, logs, lower, rest = {}, [], False, iter(args)
    for arg in rest:
        if arg == "--lower":
            lower = True
        elif arg in ("--ratchet", "--today") and arg not in options:
            options[arg] = next(rest, None)
            if options[arg] is None:
                raise CannotJudge(USAGE)
        elif arg.startswith("-"):
            raise CannotJudge(USAGE)
        else:
            logs.append(arg)
    if len(logs) != 1 or "--ratchet" not in options:
        raise CannotJudge(USAGE)
    today = datetime.datetime.now(datetime.timezone.utc).date()
    if "--today" in options:
        today = real_date(options["--today"])
        if not today:
            raise CannotJudge("--today must be a date, YYYY-MM-DD")
    return logs[0], options["--ratchet"], today, lower


def say(text, stream):
    """Print TEXT, escaping what STREAM cannot encode (a path that is not UTF-8)."""
    encoding = stream.encoding or "utf-8"
    print(text.encode(encoding, "backslashreplace").decode(encoding), file=stream)


def judge(args):
    log, ratchet, today, lower = parse(args)
    found = read_log(log)
    since, allowed = read_ratchet(ratchet, today)
    findings, older, recent = [], [], 0
    for number, day, text, stray in found:
        why = [stray] if stray else reasons(day, text, today)
        label = f"line {number}: {day or 'undated'}: "
        if day and not stray and (day - today).days > 1:
            findings.append(label + "dated in the future (later than tomorrow)")
        if day and day >= since:
            recent += 1
            findings += [label + reason for reason in why]
        elif why:
            older.append((number, label + "; ".join(why)))
    count = len(older)
    if count > allowed:
        counted = older[-10:]
        last = ", ".join(str(number) for number, _ in counted)
        findings.append(f"ratchet: {count} incomplete entries before {since} or undated, "
                        f"the ratchet allows {allowed} (lines {last})")
        findings += [line for _, line in counted]
    elif count < allowed and (findings or not lower):
        command = shlex.join(["python3", str(Path(__file__).resolve()), log, "--ratchet", ratchet, "--lower"])
        findings.append(f"ratchet: {count} incomplete entries, below the {allowed} allowed; lower it with: {command}")
    if findings:
        say("\n".join(findings), sys.stdout)
        return 1
    summary = f"lint-slips: {len(found)} entries read, {recent} dated on or after {since}, {count} grandfathered"
    if count < allowed:
        write_ratchet(ratchet, since, count)
        summary += f"; ratchet lowered from {allowed} to {count}"
    say(summary, sys.stdout)
    return 0


def main(args):
    try:
        return judge(args)
    except CannotJudge as e:
        say(f"lint-slips: {e}", sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
