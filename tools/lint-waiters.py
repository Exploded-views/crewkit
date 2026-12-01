#!/usr/bin/env python3
"""lint-waiters.py: refuse a wait written as a loop over the full-command-line process search.

    tools/lint-waiters.py [PATH...]   # PATH is a file or a directory; none = the repo's default scan

A wait such as `while <search> -f <pattern>; do sleep N; done` can match its own shell: when the
pattern is also in that shell's command line, the search finds the waiter itself and the loop never
ends. Wait on a recorded pid with a timeout instead (`for _ in $(seq 1 50); do kill -0 "$pid"
2>/dev/null || break; sleep 0.1; done`), or on a task notification.

What it scans:
  - shell: files ending .sh, .bash or .bats, and extensionless files whose first line is a sh or
    bash shebang;
  - briefs: .md files, only inside fenced code blocks (``` or ~~~, with any info string). Prose is
    never scanned, so a brief may name the search in a sentence.

A finding is one line where a `while` or `until` loop condition runs `pgrep` with an option cluster
that includes `f` (-f, -af, -fl, -fx) or `--full`, after a trailing `#` comment is dropped. The
condition is read from the loop word up to the first `do` in command position, so `while sleep 1;
pgrep -f X; do` counts. The negated form (`while ! ...`) and the forms inside [ ], [[ ]] and $( )
on the condition line count. A loop inside the quoted argument of `bash -c '...'` or `sh -c "..."`
(also after `timeout N`) counts, and so does one after any command's `-c` argument (for example
`zsh -c`, `python3 -c`): the start of the quote after `-c` is a command position.
`pgrep -x name`, `pgrep name` and a search that is not in a loop condition do not.

Out of scope (known limits):
  - a condition split over several lines (a backslash continuation, or the loop word alone on its
    line): only a single line is read;
  - a `while true` body that runs `pgrep -f X || break`: only the condition is read;
  - the comment strip is not quote-aware, so a ` #` inside a string earlier on the line hides the
    rest of that line;
  - a prose line that starts with inline triple backticks opens a "fence" in a brief;
  - an unreadable file is skipped without a message.

With no PATH it scans the repo's tracked files (`git ls-files`) where briefs and scripts live:
roles/, plugins/, docs/, tools/, tests/, bin/, libexec/, push-gate/ and install.sh, leaving out
tests/fixtures/lint-waiters/, which holds deliberate findings for tests/lint-waiters.bats. Outside a
git checkout it walks those same paths on the filesystem instead. In a checkout where `git
ls-files` lists none of those paths it does the same walk and prints one line to stderr that says
so, rather than scanning nothing in silence.

Every finding is printed as `PATH:LINE: pgrep -f waiter loop (wait on a recorded pid with a timeout
instead)`. Exit 0 = clean, 1 = findings, 2 = usage (an unknown option or a path that does not exist).
"""
import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DEFAULT = ("roles", "plugins", "docs", "tools", "tests", "bin", "libexec", "push-gate", "install.sh")
EXCLUDED = ("tests/fixtures/lint-waiters",)
SKIP_DIRS = {".git", "node_modules", ".cache"}
SHELL_EXT = {".sh", ".bash", ".bats"}
MESSAGE = "pgrep -f waiter loop (wait on a recorded pid with a timeout instead)"

SHEBANG = re.compile(r"^#!\s*(?:\S*/)?(?:env\s+(?:-\S+\s+)*)?(?:ba)?sh(?:\s|$)")
FENCE = re.compile(r"^\s*(`{3,}|~{3,})")
COMMENT = re.compile(r"(^|\s)#.*$")
# a loop word in command position: after the line start, a separator, or a reserved word
LOOP = re.compile(r"(?:^|[;&|({!]|\b(?:do|then|else|elif)\b|\s-c\s+['\"])\s*(?:while|until)\s+(.*)")
# the end of a loop condition: the first `do` as a word in command position
DO = re.compile(r"(?:^|[;&|(\s])do(?=\s|;|$)")
SEARCH = re.compile(r"(?<![\w-])pgrep(?![\w-])((?:\s+[^\s;|&)\]`]+)*)")
FULL_OPTION = re.compile(r"^(?:-[A-Za-z]*f[A-Za-z]*|--full)$")


def is_waiter(line):
    """True if the line has a while or until condition that runs pgrep with the full option."""
    line = COMMENT.sub(r"\1", line)
    for loop in LOOP.finditer(line):
        condition = DO.split(loop.group(1))[0]
        for search in SEARCH.finditer(condition):
            if any(FULL_OPTION.match(word) for word in search.group(1).split()):
                return True
    return False


def fenced_lines(lines):
    """Yield (number, text) for the lines inside fenced code blocks of a Markdown file."""
    fence = None
    for number, text in enumerate(lines, 1):
        m = FENCE.match(text)
        if fence is None:
            if m:
                fence = m.group(1)
            continue
        if m and len(m.group(1)) >= len(fence) and not text.strip().strip(fence[0]):
            fence = None
            continue
        yield number, text


def is_shell(path, lines):
    """True for a file the shell rule scans: a shell extension, or no extension and a sh/bash shebang."""
    if path.suffix in SHELL_EXT:
        return True
    return path.suffix == "" and bool(lines) and bool(SHEBANG.match(lines[0]))


def scan_file(path, label):
    """The findings of one file, as `LABEL:LINE: MESSAGE`."""
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return []
    if path.suffix == ".md":
        scanned = fenced_lines(lines)
    elif is_shell(path, lines):
        scanned = enumerate(lines, 1)
    else:
        return []
    return [f"{label}:{n}: {MESSAGE}" for n, text in scanned if is_waiter(text)]


def walk(root):
    """Yield (file, label) for a file or for every file under a directory; label is the path as walked."""
    if root.is_file():
        yield root, str(root)
        return
    for path in sorted(root.rglob("*")):
        if any(part in SKIP_DIRS for part in path.relative_to(root).parts) or not path.is_file():
            continue
        yield path, str(path)


def tracked():
    """The tracked files under the default roots as repo-relative paths, or None outside a git checkout."""
    try:
        out = subprocess.run(["git", "-C", str(REPO), "ls-files", "-z", "--", *DEFAULT],
                             capture_output=True, check=True).stdout
    except (OSError, subprocess.CalledProcessError):
        return None
    return sorted(p for p in out.decode("utf-8", errors="replace").split("\0") if p)


def default_files():
    """Yield (file, label) for the default scan, the fixtures with deliberate findings left out."""
    names = tracked()
    if not names:
        if names is not None:
            print("lint-waiters: git lists no file under the default roots; scanning the filesystem instead",
                  file=sys.stderr)
        names = [p.relative_to(REPO).as_posix()
                 for d in DEFAULT if (REPO / d).exists() for p, _ in walk(REPO / d)]
    for name in names:
        if any(name == e or name.startswith(e + "/") for e in EXCLUDED):
            continue
        if (REPO / name).is_file():
            yield REPO / name, name


def main(argv):
    args = argv[1:]
    if any(a.startswith("-") for a in args):
        print(__doc__.split("\n\n")[0], file=sys.stderr)
        print("lint-waiters: usage: lint-waiters.py [PATH...]", file=sys.stderr)
        return 2
    for a in args:
        if not Path(a).exists():
            print(f"lint-waiters: {a}: no such file or directory", file=sys.stderr)
            return 2
    files = (f for a in args for f in walk(Path(a))) if args else default_files()
    findings = []
    for path, label in files:
        findings.extend(scan_file(path, label))
    for f in findings:
        print(f)
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
