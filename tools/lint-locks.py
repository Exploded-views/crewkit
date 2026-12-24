#!/usr/bin/env python3
"""lint-locks.py: refuse a mkdir used as a lock.

    tools/lint-locks.py [PATH...]   # PATH is a file or a directory; none = the repo's default scan

mkdir is not an exclusive step everywhere: two callers of uutils coreutils' mkdir can both succeed
on the same new path. Take a lock with ck_excl (lib/lock.sh) instead.

A finding is one line of a shell file (.sh, .bash, or an extensionless file with a sh or bash
shebang) where a mkdir without -p or --parents has its status decide something: it follows `if`,
`elif`, `while`, `until` or `!`, or is followed by `||` or `&&`. A mkdir that is not a lock says so
on its own line: `# not-a-lock: <why>`.

Known limits: one line is read at a time, so a status read on a later line ($?) is not seen, and
the trailing-comment strip is not quote-aware.

With no PATH it scans the tracked files (the files, outside a git checkout) under bin/, libexec/, lib/, tools/, plugins/, push-gate/
and install.sh. tests/ is left out: a test makes a lock's directory to play an older version.

Exit 0 nothing found; 1 findings on stdout; 2 usage or a PATH that is not there.
"""
import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DEFAULT = ("bin", "libexec", "lib", "tools", "plugins", "push-gate", "install.sh")
SHELL_EXT = {".sh", ".bash"}
MESSAGE = "mkdir used as a lock (use ck_excl from lib/lock.sh, or say `# not-a-lock: <why>`)"

SHEBANG = re.compile(r"^#!\s*(?:\S*/)?(?:env\s+(?:-\S+\s+)*)?(?:ba)?sh(?:\s|$)")
ALLOW = re.compile(r"#\s*not-a-lock:\s*\S")
# The command word, then its own arguments up to the next separator.
MKDIR = re.compile(r"(?:^|(?<=[\s;&|(!/]))mkdir(?=\s)((?:[^;&|]|>&|&>)*)")
DECIDES_BEFORE = re.compile(r"(?:^|[\s;&|(])(?:if|elif|while|until|!)\s+(?:!\s+)?(?:command\s+)?(?:\S*/)?$")
PARENTS = re.compile(r"(?:^|\s)(?:--parents|-[A-Za-z]*p[A-Za-z0-9]*)(?=\s|$)")


def is_lock(line):
    if ALLOW.search(line):
        return False
    code = re.sub(r"(^|\s)#.*$", "", line)
    for m in MKDIR.finditer(code):
        if PARENTS.search(m.group(1)):
            continue
        if DECIDES_BEFORE.search(code[:m.start()]) or code[m.end():].lstrip().startswith(("||", "&&")):
            return True
    return False


def scan_file(path, label):
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return []
    if path.suffix not in SHELL_EXT and not (not path.suffix and lines and SHEBANG.match(lines[0])):
        return []
    return [f"{label}:{n}: {MESSAGE}" for n, text in enumerate(lines, 1) if is_lock(text)]


def files(args):
    if args:
        for a in args:
            root = Path(a)
            for path in [root] if root.is_file() else sorted(root.rglob("*")):
                if path.is_file():
                    yield path, str(path)
        return
    if (REPO / ".git").exists():
        out = subprocess.run(["git", "-C", str(REPO), "ls-files", "-z", "--", *DEFAULT],
                             capture_output=True, check=True).stdout
        names = out.decode("utf-8", errors="replace").split("\0")
    else:  # a copy of the tree without git, such as the mutation runner's
        names = [str(p.relative_to(REPO)) for d in DEFAULT for p in
                 ([REPO / d] if (REPO / d).is_file() else (REPO / d).rglob("*"))]
    for name in sorted(names):
        if name and (REPO / name).is_file():
            yield REPO / name, name


def main(args):
    if any(a.startswith("-") for a in args):
        print("lint-locks: usage: lint-locks.py [PATH...]", file=sys.stderr)
        return 2
    for a in args:
        if not Path(a).exists():
            print(f"lint-locks: {a}: no such file or directory", file=sys.stderr)
            return 2
    findings = [f for path, label in files(args) for f in scan_file(path, label)]
    for f in findings:
        print(f)
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
