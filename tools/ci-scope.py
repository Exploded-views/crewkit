#!/usr/bin/env python3
"""ci-scope.py: the decision behind ci.yml's scope job (see docs/testing.md, "Trimming the
hosted CI"). It writes two outputs to $GITHUB_OUTPUT:

  scope    draft, docs or full: which jobs ci.yml runs. `draft` is a draft pull request (nothing
           heavy runs, and ci-ok fails until it is marked ready); `docs` is a change to Markdown
           under docs/ that nothing under tests/, tools/ or .github/ names (only the
           always-on jobs run); `full` is everything else.
  install  true or false: whether the install.sh mutation check (the install-mutants job) must run.

Inputs come from the environment only: EVENT (github.event_name), DRAFT (the pull request's draft
flag, `true` or `false`), BASE and HEAD (the pull request's base and head commits, full hex
SHAs; empty on a push).

  - Any event that is not pull_request (a push to main): scope full, install true.
  - A pull request with DRAFT true: scope draft, install false.
  - Otherwise the changed paths are `git diff --name-only BASE...HEAD` (NUL-separated, so any
    file name reads whole; renames listed as a delete and an add). scope is docs only if there is
    at least one path and every path starts with `docs/`, ends with `.md`, and is not named, as a
    literal string, by any tracked file under tests/, tools/ or .github/ at HEAD (a test or
    tool that reads that page must run when the page changes). Anything else is full.
  - install is true when the scope is full and a changed path is install.sh, is under pins/, is
    tools/mutate.sh, a file tools/mutate.sh reads or runs (MUTATE_READS: tests check each
    still exists and that tools/mutate.sh still names it), or a file tests/install.bats loads
    (BATS_LOADS: a test checks it lists every `load`).

It fails closed: any error (a git failure, a missing, short, uppercase or non-hex BASE or HEAD on
a pull request, an unknown DRAFT, bytes that are not a file name) prints the reason and writes
scope full and install true, exit 0. It exits non-zero only when it cannot write the outputs.
"""
import os
import re
import subprocess
import sys

# tools/mutate.sh, and every file it reads or runs (it says so itself: the suite is
# tests/install.bats, and it calls tools/get-bats.sh and tools/heavy_lock.py).
MUTATE_SH = "tools/mutate.sh"
MUTATE_READS = ("install.sh", "tools/get-bats.sh", "tools/heavy_lock.py", "tests/install.bats")
# What tests/install.bats (the suite tools/mutate.sh runs) loads: a test checks it is every `load`.
BATS_LOADS = ("tests/helpers.bash",)
INSTALL_PREFIXES = ("pins/",)
NAMING_DIRS = ("tests", "tools", ".github")
SHA = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")


class Refused(Exception):
    """An input or a git call we can't trust: the caller runs everything."""


def git(*args):
    return subprocess.run(["git", "-c", "core.quotepath=off", *args], capture_output=True)


def changed_paths(base, head):
    r = git("diff", "--name-only", "--no-renames", "-z", f"{base}...{head}", "--")
    if r.returncode != 0:
        raise Refused(f"git diff {base[:12]}...{head[:12]} failed (exit {r.returncode})")
    names = r.stdout.split(b"\0")
    if names and names[-1] == b"":
        names.pop()
    return [os.fsdecode(n) for n in names]


def is_doc(path):
    return path.startswith("docs/") and path.endswith(".md") and "\n" not in path


def is_named(path, head):
    """True if a tracked file under tests/, tools/ or .github/ at head holds path as a literal string."""
    r = git("grep", "-q", "-a", "-F", "-e", path, head, "--", *NAMING_DIRS)
    if r.returncode not in (0, 1):
        raise Refused(f"git grep for {path!r} failed (exit {r.returncode})")
    return r.returncode == 0


def needs_install(path):
    return path == MUTATE_SH or path in MUTATE_READS or path in BATS_LOADS or path.startswith(INSTALL_PREFIXES)


def decide(env):
    """(scope, install) for the event in env. Raises Refused for anything it can't trust."""
    if env.get("EVENT") != "pull_request":
        return "full", "true"
    draft = env.get("DRAFT")
    if draft == "true":
        return "draft", "false"
    if draft != "false":
        raise Refused(f"DRAFT is {draft!r}, not true or false")
    base, head = env.get("BASE", ""), env.get("HEAD", "")
    for name, value in (("BASE", base), ("HEAD", head)):
        if not SHA.fullmatch(value):
            raise Refused(f"{name} is not a full lowercase hex commit SHA")
    paths = changed_paths(base, head)
    if paths and all(is_doc(p) for p in paths) and not any(is_named(p, head) for p in paths):
        return "docs", "false"
    return "full", "true" if any(needs_install(p) for p in paths) else "false"


def main():
    try:
        scope, install = decide(os.environ)
    except Exception as e:  # fail closed: run everything, whatever went wrong
        print(f"ci-scope: {e if isinstance(e, Refused) else e.__class__.__name__}; running everything")
        scope, install = "full", "true"
    print(f"ci-scope: scope={scope} install={install}")
    out = os.environ.get("GITHUB_OUTPUT")
    if not out:
        print("ci-scope: GITHUB_OUTPUT is not set", file=sys.stderr)
        return 1
    try:
        with open(out, "a", encoding="utf-8") as f:
            f.write(f"scope={scope}\ninstall={install}\n")
    except OSError as e:
        print(f"ci-scope: cannot write the outputs ({e.__class__.__name__})", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
