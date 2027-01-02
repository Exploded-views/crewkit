#!/usr/bin/env python3
"""lint-pr-text.py: check a pull request's texts, or a push's commit messages, for internal text.

  python3 -I tools/lint-pr-text.py [--root DIR]

For CI. The event is read from $GITHUB_EVENT_PATH with a JSON parser, its name from
$GITHUB_EVENT_NAME, and the commits from git in DIR (default: this repo). On a pull request it reads
the title, the body, the branch name and the message of every commit from the merge base to the
head; on a push, the messages of the pushed commits. Each text is written to a file of its own in a
temporary folder, named `title`, `body`, `branch` or `commit <id>`, and
tools/lint-internal-text.py --pr-texts --text checks them, so the output is those labels, rules,
counts and fixed sentences, never the text. A message-id hit is only a notice there. A commit
message is read from the raw commit object, and a NUL byte in any text is read as a line break. No
text goes through a shell. A push whose `before` is all zeros reads every commit reachable from
`after`.

The branch name is also read part by part, so its counts can be higher than the number of places.

It fails rather than pass with something unread: an event that isn't JSON or lacks a field, a
commit id that isn't one, a shallow clone, a commit or merge base git can't read, or a range with
no commit. Exit 0 clean, 1 hits or anything unread, 2 usage.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
LINT = HERE / "lint-internal-text.py"
# A full object id. Anything else from the event could be an option or another ref to git.
COMMIT_ID = re.compile(r"[0-9a-f]{40}(?:[0-9a-f]{24})?")
UNREAD_HOW = "a text could not be read; run the job again, and tell a maintainer if it fails again."


class Failed(Exception):
    """Something could not be read; the message is fixed text, never a value from the event."""


def field(event, path):
    value = event
    for key in path.split("."):
        if not isinstance(value, dict) or key not in value:
            raise Failed(f"the event has no {path}")
        value = value[key]
    return value


def string(event, path):
    value = field(event, path)
    if not isinstance(value, str):
        raise Failed(f"the event's {path} is not a string")
    return value


def commit_id(event, path):
    value = string(event, path)
    if not COMMIT_ID.fullmatch(value) or not value.strip("0"):
        raise Failed(f"the event's {path} is not a commit id")
    return value


def git(root, *args):
    r = subprocess.run(["git", "-C", str(root), *args], capture_output=True)
    if r.returncode != 0:
        raise Failed(f"git {args[0]} failed, so the commits can't all be read")
    return r.stdout


def messages(root, start, end):
    """{label: message bytes} of the commits in START..END, or of every commit reachable from END
    when START is None. The raw object is read: git log stops a message at a NUL byte."""
    ids = git(root, "rev-list", f"{start}..{end}" if start else end, "--").decode("ascii").split()
    if not ids:
        raise Failed("no commit in the range, so no message was read")
    return {f"commit {c}": git(root, "cat-file", "commit", c).partition(b"\n\n")[2] for c in ids}


def texts(name, event, root):
    """({label: bytes}, the number of commit messages among them) for the event."""
    if name not in ("pull_request", "push"):
        raise Failed("the event is neither a pull request nor a push")
    # In a shallow clone a range stops at the cut and looks complete.
    if git(root, "rev-parse", "--is-shallow-repository").strip() != b"false":
        raise Failed("the clone is shallow, so the commits can't all be read (fetch-depth: 0)")
    found = {}
    start = None  # None: every commit reachable from the end
    if name == "pull_request":
        found["title"] = string(event, "pull_request.title")
        body = field(event, "pull_request").get("body")
        if body is not None and not isinstance(body, str):
            raise Failed("the event's pull_request.body is not a string")
        found["body"] = body or ""
        branch = string(event, "pull_request.head.ref")
        found["branch"] = "\n".join([branch] + branch.split("/")[1:])
        base, end = commit_id(event, "pull_request.base.sha"), commit_id(event, "pull_request.head.sha")
        start = git(root, "merge-base", base, end).decode("ascii").strip()
    else:
        before, end = string(event, "before"), commit_id(event, "after")
        # All zeros: the ref is new, as on the first push of a repository.
        if not (COMMIT_ID.fullmatch(before) and not before.strip("0")):
            start = commit_id(event, "before")
    commits = messages(root, start, end)
    files = {label: text.encode("utf-8", errors="replace") for label, text in found.items()}
    files.update(commits)
    # A line break for a NUL, so that the words on both sides of it stay apart.
    return {label: data.replace(b"\x00", b"\n") for label, data in files.items()}, len(commits)


def read_event(path):
    try:
        with open(path, "rb") as f:
            return json.load(f)
    except (OSError, TypeError, ValueError, RecursionError):
        raise Failed("the event file ($GITHUB_EVENT_PATH) can't be read as JSON") from None


def run(root):
    event = read_event(os.environ.get("GITHUB_EVENT_PATH"))
    files, count = texts(os.environ.get("GITHUB_EVENT_NAME"), event, root)
    with tempfile.TemporaryDirectory() as folder:
        for label, data in files.items():
            Path(folder, label).write_bytes(data)
        print(f"pr-text: commit messages read: {count}", flush=True)
        # The labels are the paths, so the check names a text by its label.
        r = subprocess.run([sys.executable, "-I", str(LINT), "--pr-texts", "--text", *files], cwd=folder)
    return 0 if r.returncode == 0 else 1


def main(argv):
    p = argparse.ArgumentParser(prog="lint-pr-text.py", allow_abbrev=False,
                                description="Check a pull request's texts or a push's commit messages.")
    p.add_argument("--root", default=str(HERE.parent), help="the git work tree (default: this repo)")
    try:
        a = p.parse_args(argv)
    except SystemExit as e:
        return e.code
    try:
        return run(a.root)
    except Failed as e:
        print(f"pr-text: {e}", file=sys.stderr)
    except Exception as e:  # a traceback could quote a text
        print(f"pr-text: internal error ({type(e).__name__})", file=sys.stderr)
    print(f"pr-text: what to do: {UNREAD_HOW}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
