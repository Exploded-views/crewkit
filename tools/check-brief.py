#!/usr/bin/env python3
"""check-brief.py: check a builder brief before it is sent (Refs #142).

Usage: tools/check-brief.py BRIEF_FILE [--template]

Sections start with a line exactly `== NAME ==`, where NAME is HARD RULES, STOP
CONDITIONS, TASK or TEST COMMANDS; lines starting with `#` (after optional spaces) are
comments. Any other line starting with `==` is reported, and so is a known name (in any
case or spacing, with or without a trailing S) between other runs of = - * _. Control
characters except tab, format characters and U+2028/U+2029 are reported, comments included.
After the first recognised header, a line outside TEST COMMANDS that starts with `cd`
(spaces may come first) and has a later `&&` is reported. Lines before the first header
are NOT checked, and neither is such a line with anything else in front of the `cd`, such
as a list mark or a backtick.
HARD RULES must declare one dispatch type on a line `dispatch-type: NAME` (a leading `- ` is
allowed), and no section may declare a second. NAME is crew-builder or crew-reviewer (bare, or
after `crew-orchestrator:`). Another single name passes only if HARD RULES also has a line
`test-runner exception: REASON`. `crew-role: builder` or `crew-role: reviewer` is the same
declaration in another form and counts as the one; no exception allows another role. This checks the brief's words only: it does not see the type
the agent is really dispatched with, or the tools that type has.
The part of a test command after `cd PATH && ` must be one plain command. This is a lint,
not a sandbox. It rejects shell control characters; the common directory-change words; a
short-flag group with C; --directory, --chdir, --work-tree, --git-dir, --cwd and --prefix,
also cut to 3 or more letters; core.worktree; a command starting NAME=value; after `env`,
a NAME=value word, a short-flag group with S, or --split-string (also shortened); and the
listed shells, $SHELL or $BASH with a c flag. Most are rejected wherever they appear, so
some harmless commands are refused too. NOT detected: a program or script that changes
directory by itself, arguments pointing outside the directory, other options or settings
that name a directory (a config file included), and other shells or other variables.
--template also accepts `<worktree>` as a cd target and `<test command>` as a command.
Required rules are matched as substrings, so the checker can't tell a negated or hedged
rule from a real one; review the brief too.
Output is `LINE: [rule-id]` lines and a count, never a path or text from the brief.
Exit 0 = clean, 1 = findings, 2 = usage, or the file can't be read or decoded, isn't a
regular file, or is over 262144 bytes.
"""
import os
import re
import stat
import sys
import unicodedata

MAX_BYTES = 262144

REQUIRED_SECTIONS = ("HARD RULES", "STOP CONDITIONS", "TEST COMMANDS")
REQUIRED_RULES = (
    ("edit-write-line-missing", "Edit and Write only for repo files"),
    ("hard-rule-missing", "no rm"),
    ("hard-rule-missing", "no pkill"),
    ("hard-rule-missing", "no-verdict = stop, no re-send, report"),
    ("hard-rule-missing", "a refused commit ends the run"),
    ("hard-rule-missing", "at most one heavy job"),
    ("hard-rule-missing", "Read/Grep"),
    ("hard-rule-missing", "a classifier/permission refusal means STOP and report"),
)
KNOWN_SECTIONS = REQUIRED_SECTIONS + ("TASK",)
# The crew agent types, whose tool lists are fixed in their definitions; a plugin may name them.
CREW_TYPES = ("crew-builder", "crew-reviewer")
CREW_PLUGIN = "crew-orchestrator:"
# `crew-role: ROLE` is the other way to declare the same type: builder or reviewer.
CREW_ROLES = ("builder", "reviewer")
DISPATCH = re.compile(r"\s*(?:- )?(?P<key>dispatch-type|crew-role):(?P<name>.*)")
# A reason is required; a template placeholder such as <why> is not one.
EXCEPTION = re.compile(r"\s*(?:- )?test-runner exception:\s*[^\s<].*")
PLACEHOLDER = "<worktree>"
COMMAND_PLACEHOLDER = "<test command>"
HEADER = re.compile(r"== ([A-Z]+(?: [A-Z]+)*) ==")
DELIMITERS = "=-*_"
SHELL_CHARS = re.compile(r"[;&|(){}<>`\\]|\$\(")
LONG_OPTIONS = ("directory", "chdir", "work-tree", "git-dir", "cwd", "prefix")
# getopt_long accepts a shortened long option, so every cut of 3 or more letters counts.
LONG_SPELLINGS = "|".join(
    name[:end] for name in LONG_OPTIONS for end in range(3, len(name) + 1)
)
# Words and flags that run the command, or part of it, somewhere else.
DIRECTORY_CHANGE = re.compile(
    r"\b(?:cd|pushd|popd|eval|source|exec|builtin|command)\b"
    # A shell, bare or at the end of a path, with c in any later short-flag cluster.
    r"|(?<![^\s/])(?:(?:sh|bash|zsh|dash|ksh|fish|mksh|ash|csh|tcsh|yash|rbash)[0-9.]*"
    r"|\$SHELL|\$BASH)(?=\s)(?=.*\s-[A-Za-z]*c)"
    # C anywhere in a short-flag group.
    r"|(?<!\S)-[A-Za-z]*C"
    r"|(?<!\S)--(?:" + LONG_SPELLINGS + r")(?![^\s=])"
    r"|(?i:core\.worktree)"
    # A leading assignment sets a variable for the command.
    r"|^[A-Za-z_][A-Za-z0-9_]*\+?="
    # env: -S or --split-string hides further flags in one word; NAME=value sets a variable.
    r"|(?<![^\s/])env(?=\s)(?=.*\s(?:"
    r"-[A-Za-z0-9]*S"
    r"|--s(?:p[a-z-]*)?(?![\w-])"
    r"|[A-Za-z_][A-Za-z0-9_]*=))"
)
# A `cd ... &&` line, which a reader may take as a test command wherever it stands.
CD_LINE = re.compile(r"\s*cd\s.*&&")
# The path excludes what a shell would expand or split on, so the checked text is the real target.
TEST_COMMAND = re.compile(
    r'cd (?:"(?P<quoted>(?:/[^"$`\\]*|<worktree>))"'
    r"|(?P<bare>(?:/[^\s\"'$`\\;&|<>()]*|<worktree>)))"
    r" && (?P<command>.*)"
)


def parse(text):
    """(sections, findings about single lines).

    sections is [(name, header line number, [(line number, line)])], comments and blanks
    left out.
    """
    sections = []
    findings = []
    for number, line in enumerate(split_lines(text), 1):
        if has_control_char(line):
            findings.append((number, "control-char"))
        header = HEADER.fullmatch(line)
        if header and header.group(1) in KNOWN_SECTIONS:
            sections.append((header.group(1), number, []))
        elif line.strip().startswith("==") or looks_like_header(line):
            findings.append((number, "section-header-malformed"))
        elif sections and line.strip() and not line.lstrip().startswith("#"):
            sections[-1][2].append((number, line))
    return sections, findings


def split_lines(text):
    """Split on LF, removing only the one CR that belongs to a CRLF."""
    *ended, last = text.split("\n")
    return [line.removesuffix("\r") for line in ended] + [last]


def has_control_char(line):
    # Zl and Zp are U+2028 and U+2029; Cc includes U+0085; Cf has bidi and zero-width.
    return any(
        c != "\t" and unicodedata.category(c) in ("Cc", "Cf", "Zl", "Zp") for c in line
    )


def header_key(text):
    """A name without its case, spacing and trailing S."""
    return "".join(text.split()).upper().removesuffix("S")


def looks_like_header(line):
    """True for a known section name with delimiters at both ends."""
    squeezed = "".join(line.split())
    if not (squeezed and squeezed[0] in DELIMITERS and squeezed[-1] in DELIMITERS):
        return False
    name = header_key(squeezed.strip(DELIMITERS))
    return any(name == header_key(wanted) for wanted in KNOWN_SECTIONS)


def is_plain(command):
    """False if the command has a shell character or a listed directory-change word or flag."""
    if SHELL_CHARS.search(command):
        return False
    # Also look with quotes removed, so that c''d is still seen.
    unquoted = command.replace('"', "").replace("'", "")
    return not (DIRECTORY_CHANGE.search(command) or DIRECTORY_CHANGE.search(unquoted))


def path_rule(path, template):
    """The rule a cd target breaks, or None."""
    if path == PLACEHOLDER:
        return None if template else "cd-path-missing"
    if ".." in path.split("/"):
        return "cd-path-escapes"
    if not os.path.isdir(path):
        return "cd-path-missing"
    if os.path.realpath(path) != (path.rstrip("/") or "/"):
        return "cd-path-escapes"
    return None


def command_rule(line, template):
    """The rule a TEST COMMANDS line breaks, or None."""
    match = TEST_COMMAND.fullmatch(line.lstrip())
    if not match:
        return "test-command-no-cd"
    command = match.group("command").strip()
    if not command:
        return "test-command-no-cd"
    if not (template and command == COMMAND_PLACEHOLDER) and not is_plain(command):
        return "command-not-plain"
    return path_rule(match.group("quoted") or match.group("bare"), template)


def dispatch_findings(sections, where, excepted):
    """The brief declares one dispatch type, in HARD RULES: a crew type, unless EXCEPTED."""
    findings = []
    declared = []
    in_rules = False
    for name, _, lines in sections:
        for number, line in lines:
            match = DISPATCH.fullmatch(line)
            if not match:
                continue
            declared.append(number)
            in_rules = in_rules or name == "HARD RULES"
            kind = match.group("name").strip()
            if match.group("key") == "crew-role":
                # No exception widens this form.
                refused = kind not in CREW_ROLES
            else:
                # A type is one word, so an exception can't excuse an empty name or a list.
                refused = len(kind.split()) != 1 or not (
                    excepted or kind.removeprefix(CREW_PLUGIN) in CREW_TYPES
                )
            if refused:
                findings.append((number, "dispatch-type-not-allowed"))
    findings += [(number, "dispatch-type-repeated") for number in declared[1:]]
    if not in_rules:
        findings.append((where, "dispatch-type-missing"))
    return findings


def check(text, template):
    """[(line number, rule id)] in line order."""
    sections, line_findings = parse(text)
    names = {name for name, _, _ in sections}
    findings = [(0, "section-missing") for name in REQUIRED_SECTIONS if name not in names]
    findings += line_findings

    rules = [s for s in sections if s[0] == "HARD RULES"]
    where = rules[0][1] if rules else 0
    body = [line for _, _, lines in rules for _, line in lines]
    for rule_id, wanted in REQUIRED_RULES:
        if not any(wanted in line for line in body):
            findings.append((where, rule_id))
    findings += dispatch_findings(
        sections, where, any(EXCEPTION.fullmatch(line) for line in body)
    )

    for name, header, lines in sections:
        if name != "TEST COMMANDS":
            findings += [
                (number, "cd-line-outside-test-commands")
                for number, line in lines
                if CD_LINE.match(line)
            ]
            continue
        if not lines:
            findings.append((header, "test-command-no-cd"))
        for number, line in lines:
            rule_id = command_rule(line, template)
            if rule_id:
                findings.append((number, rule_id))

    return sorted(findings, key=lambda f: f[0])


def fail(message):
    print(f"check-brief: {message}", file=sys.stderr)
    return 2


def main(argv):
    template = "--template" in argv
    files = [a for a in argv if a != "--template"]
    if len(files) != 1 or files[0].startswith("-"):
        return fail("usage: check-brief.py BRIEF_FILE [--template]")
    try:
        # Checked before open(), which blocks on a FIFO.
        if not stat.S_ISREG(os.stat(files[0]).st_mode):
            return fail("the brief is not a regular file")
        with open(files[0], "rb") as handle:
            data = handle.read(MAX_BYTES + 1)
        if len(data) > MAX_BYTES:
            return fail("the brief file is too large")
        text = data.decode("utf-8")
    except OSError:
        return fail("cannot read the brief file")
    except UnicodeDecodeError:
        return fail("the brief file is not valid UTF-8")
    findings = check(text, template)
    for number, rule_id in findings:
        print(f"{number}: [{rule_id}]")
    if findings:
        print(f"{len(findings)} finding(s)")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
