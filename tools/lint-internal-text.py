#!/usr/bin/env python3
"""lint-internal-text.py: keep our internal text out of the public repo.

  python3 -I tools/lint-internal-text.py [--root DIR] [--require-names]
  python3 -I tools/lint-internal-text.py --text FILE... [--require-names] [--pr-texts]

The first form checks every tracked file of the git work tree DIR (default: this repo), its path as
well as its text; in the path, message-id and followup-id read each part on its own. A symlink's
target is text. A file that isn't UTF-8 text (or holds NUL bytes) is
read as tools/export.py reads it, in several encodings, so one hit in a UTF-16 file can count twice.
The second form checks files outside the tree, such as a PR body or a commit message: no allowance
applies there, and a given path is not counted, only hidden when it holds a hit (read part by part,
as a tracked path is). With --pr-texts (tools/lint-pr-text.py) a message-id hit is only a notice, and
each notice and failure says what a contributor can do. An empty --root and a tree with no tracked
file are refused.

The rules that stand here name nobody (see RULES): message-id, followup-id, home-path,
private-address and session-link. They read the text as it is. The names (the internal-name rule)
and the listed ids (internal-id)
come from a local list that is never in the tree: $CREWKIT_INTERNAL_NAMES, default
~/.config/crewkit/internal-names.txt, `#` and blank lines skipped, each line a name (letters,
digits, `.`, `_`, `-`) or `id:<prefix>` (2 to 4 lower-case letters: the prefix, a hyphen and any
number of digits). Each is a whole word in any case, in every view export.name_views gives; a `name`
line counts as internal-name and an `id:` line as internal-id, and where both match, the name wins. The
list is trusted as the private-repos list is (export.read_trusted). A missing list is warned about
and the other rules run; with --require-names, or when the variable names it, it refuses. A list
with no entry always refuses.

`.internal-text-allow` at the root of the tree, a tracked file, lists test data: one line per file and
rule, `<path>  <rule>  <count>  <reason>` (two spaces between the columns; `#` and blank lines
skipped). The count is exact: more hits fail, and fewer fail too, so an allowance can't outlive its
reason. internal-name can't be allowed. internal-id can. Only hits in a file's text can be allowed: a
hit in a path never is, so such a file has to be renamed. A run without the list leaves an
internal-id line alone. The allow file is checked like any other.

Prints one line per file and rule, `internal-text: path: rule: N hits (M allowed)`, then one sentence
for each rule that was hit (FORMS), and how an allowance is written. Never the matched text, a
name or a list line; a path that holds a hit prints as `<path hidden> #N`, its place in the sorted
list of files, and a path is escaped so a CI log can't read it as a command. Exit 0 clean, 1 hits, a
refused list or allowance, or a file that can't be read, 2 usage.
"""
import argparse
import importlib.util
import os
import re
import stat
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
DEFAULT_ROOT = HERE.parent
ALLOW_FILE = ".internal-text-allow"
VARIABLE = "CREWKIT_INTERNAL_NAMES"
NAMES_RULE = "internal-name"
IDS_RULE = "internal-id"  # an id: line of the list; unlike a name, it may be allowed
LIST = "the internal-names list"


def load_export():
    """tools/export.py beside this file (-I leaves this folder off sys.path)."""
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("export_tool", HERE / "export.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


export = load_export()

# The patterns are spelled with classes like [.] and [:] where needed, so this file isn't a hit.
ORDINARY = ("non", "mode", "home", "iso", "rfc", "utf", "fix", "bug", "feat", "gh", "pr", "sha", "aes", "rsa",
            "pep", "http", "port", "line")
# Usual sample names, and the made-up users of this repo's images and tests.
_PLACEHOLDER = r"(?:user|you|me|runner|ubuntu|root|linuxbrew|crewkit|crew|t|u)"
_OCTET = r"(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])"
_PRIVATE = (r"(?:10[.]" + _OCTET
            + r"|172[.](?:1[6-9]|2[0-9]|3[01])"
            + r"|192[.]168"
            + r"|100[.](?:6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7]))")
RULES = (
    ("message-id", re.compile(r"(?<![\w/.-])([a-z]{2,4})-[0-9]{3,5}(?![\w-])")),
    ("followup-id", re.compile(r"(?<![\w-])fu(?:-[A-Za-z0-9]+){2,}(?![\w-])")),
    # A home folder, in the Unix and Windows forms (the name ends where a name can't go on; dots
    # that nothing follows end it too) and in the form a session folder's name takes.
    ("home-path", re.compile(r"(?:/(?:home|Users)/|(?<![A-Za-z])[A-Za-z]:\\+(?i:users)\\+)"
                             r"(?!" + _PLACEHOLDER + r"(?![.]*[\w-]))(?=[.-]*\w)[\w.-]+"
                             r"|(?<![\w.-])-(?:home|Users)-(?!" + _PLACEHOLDER + r"-)(?=[.]*\w)[\w.]+-"
                             r"|(?<![\w.~-])~/(?:code|projects)/"
                             r"|(?<![\w.-])[.](?:crew/|wt-)")),
    ("private-address", re.compile(r"(?<![0-9])(?<![0-9][.])" + _PRIVATE + r"[.]" + _OCTET + r"[.]" + _OCTET
                                   + r"(?![.]?[0-9])")),
    ("session-link", re.compile(r"(?<![\w-])claude[.]ai/(?:code|chat|share|artifact)/"
                                r"|^[^\w\n]*Claude-Session[:]", re.IGNORECASE | re.MULTILINE)),
)
RULE_NAMES = tuple(rule for rule, _ in RULES)
NOTICE_RULES = ("message-id",)  # with --pr-texts these are said but don't fail: ordinary words match

# What a refusal says. No sentence holds a sample, so none of them is a hit.
FORMS = {
    "message-id": "a short lower-case prefix, a hyphen and 3 to 5 digits, as in an internal message id.",
    "followup-id": "the two letters fu and two or more further parts, joined by hyphens, as in an internal "
                   "follow-up id.",
    "home-path": "a path that names a user's home folder, or a code, projects, crew state or worktree folder.",
    "private-address": "an IPv4 address from a private or carrier-grade range.",
    "session-link": "a link to a Claude session, chat, share or artifact, or a session trailer line.",
    NAMES_RULE: "a name on the local list of internal names; a name can't be allowed.",
    IDS_RULE: "a numbered id with a prefix from the local list.",
}
ALLOW_HOW = (f"test data is allowed by one line in {ALLOW_FILE}: the path, the rule, the exact count and a reason, "
             "with two spaces between them.")
HIDDEN_HOW = ("hidden path: the path holds a hit itself and is shown by its place in the sorted list of tracked "
              "files (git ls-files); a path can't be allowed, so rename the file.")
# What a contributor can do about a hit in a pull request text, by the text's kind (the label's first word).
_EDIT = "edit the {} on the pull request, then push a commit so that it is checked again."
ACTIONS = {
    "title": _EDIT.format("title"),
    "body": _EDIT.format("body"),
    "branch": "push the work under another branch name and open a new pull request.",
    "commit": "reword that commit message and force-push the branch; a message already on main stays, so tell a "
              "maintainer.",
}
NOTICE_HOW = "this does not fail the step, and nothing is needed unless it is an internal id; then "

NAME_LINE = re.compile(r"[A-Za-z0-9._-]+")
ID_LINE = re.compile(r"id:([a-z]{2,4})")


class Refused(Exception):
    """A list or allowance that can't be used; the message holds no name and no line of either."""


def names_path():
    return os.environ.get(VARIABLE) or os.path.expanduser("~/.config/crewkit/internal-names.txt")


def load_names(path):
    """The list as (names, ids), two frozensets of regex alternatives, or None when there is no such
    file."""
    raw = export.read_trusted(path, LIST, "check", Refused)
    if raw is None:
        return None
    names, ids = set(), set()
    for n, line in enumerate(raw.decode("utf-8", errors="replace").removeprefix("\ufeff").split("\n"), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        prefix = ID_LINE.fullmatch(line)
        if prefix:
            ids.add(prefix.group(1) + "-[0-9]+")
        elif NAME_LINE.fullmatch(line):
            names.add(re.escape(line.lower()))
        else:
            raise Refused(f"line {n} of {LIST} is neither a name nor an id:<prefix> line")
    if not names and not ids:
        raise Refused(f"{LIST} holds no entry, so it would check nothing")
    return frozenset(names), frozenset(ids)


def names_pattern(entries):
    """One regex over ENTRIES, or None for none: whole word and any case, as export.private_pattern matches (which
    leaves the public repo names out and escapes every entry, so it can't be called here)."""
    if not entries:
        return None
    return re.compile(r"(?<![A-Za-z0-9_-])(?:" + "|".join(sorted(entries, key=len, reverse=True))
                      + r")(?![A-Za-z0-9_-])", re.IGNORECASE)


def count_hits(text, names):
    """{rule: hits} of TEXT. NAMES is the list's (names pattern, ids pattern), either may be None; or
    None without a list."""
    found = {}
    for rule, pattern in RULES:
        n = sum(1 for m in pattern.finditer(text) if rule != "message-id" or m.group(1) not in ORDINARY)
        if n:
            found[rule] = n
    if names:
        name_pattern, id_pattern = names
        most_names = most_ids = 0
        # The most any one view holds: the views are the same text, so summing would count a hit again.
        for view in dict.fromkeys(export.name_views(text)):
            spans = [m.span() for m in name_pattern.finditer(view)] if name_pattern else []
            ids = id_pattern.finditer(view) if id_pattern else ()
            # A name wins: an id that touches one is part of the name, so no allowance can reach it.
            apart = sum(1 for m in ids if not any(m.start() < end and start < m.end() for start, end in spans))
            most_names, most_ids = max(most_names, len(spans)), max(most_ids, apart)
        for rule, n in ((NAMES_RULE, most_names), (IDS_RULE, most_ids)):
            if n:
                found[rule] = n
    return found


def decoded(raw):
    """A file's text as tools/export.py reads it."""
    if b"\x00" not in raw:
        try:
            return raw.decode("utf-8")
        except UnicodeDecodeError:
            pass
    return export.scannable_bytes(raw)


def read_file(path, follow):
    """(text, None), or (None, why) when PATH can't be read. Without FOLLOW a symlink's target is its
    text. Nothing but a regular file is opened in a tree, so a FIFO is never waited on."""
    try:
        if not follow:
            mode = os.lstat(path).st_mode
            if stat.S_ISLNK(mode):
                return decoded(os.fsencode(os.readlink(path))), None
            if not stat.S_ISREG(mode):
                return None, "not a regular file"
        with open(path, "rb") as f:
            return decoded(f.read()), None
    except OSError as e:
        return None, e.strerror


def printable(path):
    """PATH as it may stand in a CI log: control characters escaped, and the two forms the runner
    reads as a workflow command (a leading `::`, and `##[` anywhere) broken."""
    shown = "".join(c if c.isprintable() else c.encode("unicode_escape", "backslashreplace").decode("ascii")
                    for c in path).replace("##[", "#\\x23[")
    return "\\x3a" + shown[1:] if shown.startswith("::") else shown


def tracked(root):
    """The tracked paths of the work tree whose top is ROOT, sorted; None when ROOT isn't one."""
    def git(*args):
        return subprocess.run(["git", "-C", str(root), *args], capture_output=True)

    try:
        top = git("rev-parse", "--show-toplevel")
        if top.returncode != 0 or os.path.realpath(os.fsdecode(top.stdout.rstrip(b"\n"))) != os.path.realpath(root):
            return None
        ls = git("ls-files", "-z")
    except OSError:
        return None
    if ls.returncode != 0:
        return None
    return sorted({os.fsdecode(p) for p in ls.stdout.split(b"\0") if p})


def allowances(root, paths):
    """{(path, rule): count} from the tree's allow file, or raise Refused naming each bad line."""
    if ALLOW_FILE not in paths:
        return {}  # an untracked file is not checked, so it may not allow anything
    full = os.path.join(root, ALLOW_FILE)
    try:
        if not stat.S_ISREG(os.lstat(full).st_mode):
            raise Refused(f"{ALLOW_FILE} is not a regular file")
        with open(full, "rb") as f:
            text = f.read().decode("utf-8")
    except (OSError, UnicodeDecodeError):
        raise Refused(f"{ALLOW_FILE} can't be read as UTF-8 text") from None
    allowed, problems = {}, []
    for n, line in enumerate(text.split("\n"), 1):
        line = line.removesuffix("\r")
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        columns = line.split("  ", 3)
        why = None
        if len(columns) == 3:
            columns.append("")
        if len(columns) != 4 or not columns[0]:
            why = "malformed (want: <path>  <rule>  <count>  <reason>)"
        else:
            path, rule, count, reason = columns
            if rule == NAMES_RULE:
                why = "the names rule can't be allowed"
            elif rule not in (*RULE_NAMES, IDS_RULE):
                why = "unknown rule"
            elif not re.fullmatch(r"[1-9][0-9]*", count):
                why = "the count is not a whole number of at least 1"
            elif not reason.strip():
                why = "no reason"
            elif path not in paths:
                why = "its path is not a tracked file"
            elif (path, rule) in allowed:
                why = "a duplicate of an earlier line's file and rule"
            else:
                allowed[path, rule] = int(count)
        if why:
            problems.append(f"{ALLOW_FILE} line {n}: {why}")
    if problems:
        raise Refused("\ninternal-text: ".join(problems))
    return allowed


def check(files, allowed, in_tree, pr_texts):
    """FILES is scan()'s entries in sorted order. Prints a line per file and rule, then what each rule
    that was hit looks for, and returns whether anything failed."""
    failed = hidden = allowable = False
    said = set()  # the rules that failed or were noticed
    for place, (path, hits, why, path_has_hit, barred) in enumerate(files, 1):
        shown = f"<path hidden> #{place}" if path_has_hit else printable(path)
        hidden = hidden or (in_tree and path_has_hit)
        if why is not None:
            print(f"internal-text: {shown}: unreadable ({why})")
            failed = True
            continue
        for rule in (*RULE_NAMES, NAMES_RULE, IDS_RULE):
            n, limit = hits.get(rule, 0), allowed.get((path, rule), 0)
            in_path = barred.get(rule, 0)  # a hit in a tracked path is never allowed
            if not n and not limit and not in_path:
                continue
            bad = n != limit or bool(in_path)
            notice = bad and pr_texts and rule in NOTICE_RULES
            if notice:
                print(f"internal-text: {shown}: {rule}: {n} hits (notice, does not fail)")
            else:
                lower = ": lower the count in " + ALLOW_FILE if n < limit else ""
                ids = f", and {in_path} in the path, which can't be allowed" if in_path and rule == IDS_RULE else ""
                print(f"internal-text: {shown}: {rule}: {n} hits ({limit} allowed){lower}{ids}")
                failed = failed or bad
                allowable = allowable or (bad and rule != NAMES_RULE)
            if bad:
                said.add(rule)
                action = ACTIONS.get(path.split(" ")[0]) if pr_texts else None
                if action:
                    print(f"internal-text: {shown}: what to do: {NOTICE_HOW if notice else ''}{action}")
    for rule in (*RULE_NAMES, NAMES_RULE, IDS_RULE):
        if rule in said:
            print(f"internal-text: {rule}: {FORMS[rule]}")
    if hidden:
        print(f"internal-text: {HIDDEN_HOW}")
    if in_tree and allowable:
        print(f"internal-text: {ALLOW_HOW}")
    return failed


def path_hits(path, names):
    """count_hits of a tracked path, except that the two id rules read each part on its own, so a file
    or folder named after an id is found at any depth."""
    found = count_hits(path, names)
    parts = [count_hits(part, None) for part in path.split("/")]
    for rule in ("message-id", "followup-id"):
        n = sum(part.get(rule, 0) for part in parts)
        if n:
            found[rule] = n
    return found


def scan(path, full, names, in_tree):
    """One entry of check()'s FILES: (path, hits, why it is unreadable, whether to hide the path, the
    path's own hits, which can't be allowed). In a tree the path is checked too and counts; a path
    given with --text is only looked at to decide whether it may be printed. The ids of a tracked path
    are not counted with those of its text, which alone can be allowed."""
    in_path = path_hits(path, names)
    text, why = read_file(full, follow=not in_tree)
    hits = dict(in_path) if in_tree else {}
    hits.pop(IDS_RULE, None)
    if text is not None:
        for rule, n in count_hits(text, names).items():
            hits[rule] = hits.get(rule, 0) + n
    return path, hits, why, bool(in_path), in_path if in_tree else {}


def run(a):
    if a.pr_texts and not a.text:
        print("internal-text: --pr-texts needs --text", file=sys.stderr)
        return 2
    if a.root == "":  # it would be read as the current folder
        print("internal-text: --root is empty", file=sys.stderr)
        return 2
    path = names_path()
    entries = load_names(path)
    if entries is None:
        if a.require_names or os.environ.get(VARIABLE):
            raise Refused(f"no internal-names list at the path given (--require-names or {VARIABLE})")
        print(f"internal-text: WARNING no internal-names list, so names are not checked ({VARIABLE})",
              file=sys.stderr)
        print("internal-text: names NOT checked")
        names, state = None, "names NOT checked"
    else:
        print(f"internal-text: names loaded: {len(entries[0]) + len(entries[1])}")
        names, state = tuple(map(names_pattern, entries)), "names checked"
    if a.text:
        files = [scan(p, p, names, in_tree=False) for p in sorted(a.text)]
        allowed = {}
    else:
        root = os.path.abspath(a.root if a.root is not None else DEFAULT_ROOT)
        paths = tracked(root)
        if paths is None:
            print("internal-text: --root is not the top of a git work tree", file=sys.stderr)
            return 2
        if not paths:
            raise Refused("the tree has no tracked file, so nothing was checked")
        allowed = allowances(root, paths)
        if names is None:  # not checked, so an allowance for them is neither used nor stale
            allowed = {key: n for key, n in allowed.items() if key[1] != IDS_RULE}
        files = [scan(p, os.path.join(root, p), names, in_tree=True) for p in paths]
    failed = check(files, allowed, not a.text, a.pr_texts)
    print(f"internal-text: {'FAILED' if failed else 'clean'} ({len(files)} files, {state})")
    return 1 if failed else 0


def main(argv):
    p = argparse.ArgumentParser(prog="lint-internal-text.py", allow_abbrev=False,
                                description="Check that no internal text is in the tree or in a text.")
    what = p.add_mutually_exclusive_group()
    what.add_argument("--root", help="the git work tree to check (default: this repo)")
    what.add_argument("--text", nargs="+", metavar="FILE", help="check these files instead of a tree")
    p.add_argument("--require-names", action="store_true", help="fail when the names list is missing")
    p.add_argument("--pr-texts", action="store_true",
                   help="the --text files are a pull request's texts: message-id is only a notice, and each "
                        "hit says what a contributor can do")
    try:
        a = p.parse_args(argv)
    except SystemExit as e:
        return e.code
    try:
        return run(a)
    except Refused as e:
        print(f"internal-text: {e}", file=sys.stderr)
        return 1
    except Exception as e:  # a traceback could quote what was being read
        print(f"internal-text: internal error ({type(e).__name__})", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
