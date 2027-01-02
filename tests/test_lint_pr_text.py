"""Tests for tools/lint-pr-text.py: the internal-text check over a pull request's title, body, branch
name and commit messages, and over a push's commit messages.

Every forbidden sample is built from parts, so this file passes the check. Every run has a made-up
HOME and no names variable, so no real list is read.
"""
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
TOOL = ROOT / "tools" / "lint-pr-text.py"
LINT = ROOT / "tools" / "lint-internal-text.py"


def j(*parts):
    return "".join(parts)


MESSAGE_ID = j("qz", "-", "417")
ADDRESS = j("10.", "20.30.40")
HOME_PATH = j("/ho", "me/", "pat", "/")
LINK = j("claude", ".ai/", "code/", "session_abc")
SAMPLES = (MESSAGE_ID, ADDRESS, HOME_PATH, LINK)
ZERO = "0" * 40


class Base(unittest.TestCase):
    def temp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        return pathlib.Path(d.name)

    def setUp(self):
        self.home = self.temp()
        self.scratch = self.temp()
        self.root = self.temp()
        self.git("init", "-q", "-b", "main")
        self.base = self.commit("start")

    def env(self, **more):
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("GIT_", "GITHUB_")) and k != "CREWKIT_INTERNAL_NAMES"}
        env.update(HOME=str(self.home), GIT_CONFIG_NOSYSTEM="1", TMPDIR=str(self.scratch),
                   GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.com",
                   GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.com")
        env.update(more)
        return env

    def git(self, *args, root=None):
        r = subprocess.run(["git", "-C", str(root or self.root), *args], check=True, capture_output=True,
                           text=True, env=self.env())
        return r.stdout.strip()

    def commit(self, message):
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")

    def branch(self, *messages):
        """A branch off the start with these commits; returns its head."""
        self.git("checkout", "-q", "-b", "work", self.base)
        head = None
        for message in messages or ("one", "two"):
            head = self.commit(message)
        return head

    def pull(self, head, title="A title", body="A body", ref="fix/a-thing", base=None):
        return {"pull_request": {"title": title, "body": body, "head": {"ref": ref, "sha": head},
                                 "base": {"sha": base or self.base}}}

    def run_tool(self, event, name="pull_request", root=None, raw=None, names=None):
        path = self.temp() / "event.json"
        path.write_text(raw if raw is not None else json.dumps(event), encoding="utf-8")
        more = {"GITHUB_EVENT_PATH": str(path)}
        if names is not None:
            listfile = self.temp() / "names.txt"
            listfile.write_text("".join(n + "\n" for n in names), encoding="utf-8")
            listfile.chmod(0o600)
            more["CREWKIT_INTERNAL_NAMES"] = str(listfile)
        if name is not None:
            more["GITHUB_EVENT_NAME"] = name
        return subprocess.run([sys.executable, "-I", str(TOOL), "--root", str(root or self.root)],
                              capture_output=True, text=True, env=self.env(**more), cwd=self.root)

    def passes(self, r, commits=2):
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out)
        self.assertIn(f"pr-text: commit messages read: {commits}\n", r.stdout)
        self.assertIn("internal-text: names NOT checked", r.stdout)
        self.assertIn("internal-text: clean (", r.stdout)
        return out

    def fails(self, r, *lines):
        """Every failing case goes through here: exit 1, the wanted output, no `clean`, no traceback
        and no forbidden sample."""
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 1, out)
        for line in lines:
            self.assertIn(line, out)
        self.assertNotIn("internal-text: clean", out)
        self.assertNotIn("Traceback", out)
        for bad in SAMPLES:
            self.assertNotIn(bad.lower(), out.lower())
        return out


class PullRequest(Base):
    def test_a_clean_pull_request_passes(self):
        head = self.branch()
        out = self.passes(self.run_tool(self.pull(head)))
        self.assertIn("internal-text: clean (5 files, names NOT checked)", out)
        self.assertEqual(list(self.scratch.iterdir()), [], "the temporary folder is left behind")

    def test_a_hit_in_the_title_body_and_branch_is_found(self):
        head = self.branch()
        for label, rule, more in (("title", "home-path", {"title": "fix " + HOME_PATH}),
                                  ("body", "private-address", {"body": "line\nsee " + ADDRESS}),
                                  ("body", "session-link", {"body": "https://" + LINK}),
                                  ("branch", "private-address", {"ref": ADDRESS})):
            with self.subTest(label=label, rule=rule):
                self.fails(self.run_tool(self.pull(head, **more)), f"internal-text: {label}: {rule}: 1 hits")

    def test_a_message_id_is_a_notice_and_does_not_fail(self):
        head = self.branch("see " + MESSAGE_ID, "two")
        bad = self.git("rev-parse", "HEAD~1")
        for label, more in (("title", {"title": "fix " + MESSAGE_ID}), ("body", {"body": MESSAGE_ID}),
                            ("branch", {"ref": MESSAGE_ID}), ("branch", {"ref": "fix/" + MESSAGE_ID}),
                            (f"commit {bad}", {})):
            with self.subTest(label=label, n=len(str(more))):
                out = self.passes(self.run_tool(self.pull(head, **more)))
                self.assertIn(f"internal-text: {label}: message-id: 1 hits (notice, does not fail)", out)
                self.assertNotIn(MESSAGE_ID, out)

    def test_a_branch_part_before_a_hyphen_is_not_a_hit(self):
        out = self.passes(self.run_tool(self.pull(self.branch(), ref="a/b/" + MESSAGE_ID + "-more/c")))
        self.assertNotIn("message-id", out)

    def test_a_notice_beside_a_failure_still_fails(self):
        head = self.branch()
        r = self.run_tool(self.pull(head, title=MESSAGE_ID + " " + ADDRESS))
        self.fails(r, "title: message-id: 1 hits (notice", "title: private-address: 1 hits (0 allowed)")

    def test_listed_names_and_ids_fail(self):
        head = self.branch()
        name, prefix = j("zor", "vex"), j("q", "zk")
        out = self.fails(self.run_tool(self.pull(head, title=name), names=[name]),
                         "title: internal-name: 1 hits (0 allowed)")
        self.assertNotIn(name, out)
        out = self.fails(self.run_tool(self.pull(head, body=prefix + "-417"), names=["id:" + prefix]),
                         "body: internal-id: 1 hits (0 allowed)", "body: message-id: 1 hits (notice")
        self.assertNotIn(prefix + "-", out)

    def test_each_notice_and_failure_says_what_to_do(self):
        head = self.branch("see " + ADDRESS, "see " + MESSAGE_ID)
        notice = "this does not fail the step, and nothing is needed unless it is an internal id; then "
        edit = "edit the {} on the pull request, then push a commit so that it is checked again."
        other = "push the work under another branch name and open a new pull request."
        reword = ("reword that commit message and force-push the branch; a message already on main stays, so tell "
                  "a maintainer.")
        bad, noted = self.git("rev-parse", "HEAD~1"), self.git("rev-parse", "HEAD")
        out = self.fails(self.run_tool(self.pull(head, title=ADDRESS, body=ADDRESS, ref="x/" + ADDRESS)),
                         f"internal-text: title: what to do: {edit.format('title')}\n",
                         f"internal-text: body: what to do: {edit.format('body')}\n",
                         f"internal-text: branch: what to do: {other}\n",
                         f"internal-text: commit {bad}: what to do: {reword}\n",
                         f"internal-text: commit {noted}: what to do: {notice}{reword}\n",
                         "internal-text: private-address: an IPv4 address")
        for sample in SAMPLES:
            self.assertNotIn(sample, out)
        self.assertNotIn(".internal-text-allow", out)
        head = self.git("rev-parse", "HEAD")
        out = self.passes(self.run_tool(self.pull(head, title=MESSAGE_ID, body=MESSAGE_ID, ref=MESSAGE_ID,
                                                  base=bad)), commits=1)
        for what in (edit.format("title"), edit.format("body"), other, reword):
            self.assertIn(f"what to do: {notice}{what}\n", out)
        self.assertIn("internal-text: message-id: a short lower-case prefix", out)

    def test_a_hit_in_any_commit_message_is_found(self):
        head = self.branch("clean", "subject\n\nfrom " + HOME_PATH + "x", "clean again")
        bad = self.git("rev-parse", "HEAD~1")
        r = self.run_tool(self.pull(head))
        out = self.fails(r, f"commit {bad}: home-path: 1 hits (0 allowed)", "commit messages read: 3")
        self.assertEqual(out.count("home-path: 1 hits"), 1, out)

    def test_text_after_a_nul_in_a_commit_object_is_read(self):
        # The digit matters: an address joined to a digit is no hit.
        tree = self.git("rev-parse", "HEAD^{tree}")
        raw = (f"tree {tree}\nparent {self.base}\nauthor t <t@example.com> 1 +0000\n"
               f"committer t <t@example.com> 1 +0000\n\nsubject\n").encode() + b"7\x00" + ADDRESS.encode() + b"\n"
        made = subprocess.run(["git", "-C", str(self.root), "hash-object", "-t", "commit", "-w", "--literally",
                               "--stdin"], input=raw, check=True, capture_output=True, env=self.env())
        head = made.stdout.decode().strip()
        self.fails(self.run_tool(self.pull(head)), f"commit {head}: private-address: 1 hits")

    def test_only_the_commits_since_the_merge_base_are_read(self):
        self.base = self.commit("on main before the fork " + ADDRESS)
        head = self.branch()
        self.git("checkout", "-q", "main")
        newer = self.commit("on main after the fork " + ADDRESS)
        self.passes(self.run_tool(self.pull(head, base=newer)))

    def test_an_empty_or_missing_body_is_read_as_empty(self):
        head = self.branch()
        for body in (None, ""):
            with self.subTest(body=body):
                self.passes(self.run_tool(self.pull(head, body=body)))
        event = self.pull(head)
        del event["pull_request"]["body"]
        self.passes(self.run_tool(event))

    def test_shell_syntax_in_a_title_is_text_and_nothing_runs(self):
        head = self.branch()
        title = 'a "b" \'c\'\nd $(touch ran1) `touch ran2`; touch ran3'
        self.passes(self.run_tool(self.pull(head, title=title, body=title, ref="x$(touch${IFS}ran4)")))
        self.fails(self.run_tool(self.pull(head, title=title + " " + ADDRESS)), "title: private-address: 1 hits")
        for folder in (self.root, self.scratch, ROOT):
            self.assertEqual(list(folder.glob("ran[1-4]*")), [])

    def test_what_cannot_be_read_fails(self):
        head = self.branch()
        self.git("checkout", "-q", "--orphan", "apart")
        apart = self.commit("apart")
        missing = "1234567890" * 4
        for name, event, why in (
                ("a head that is not there", self.pull(missing), "git merge-base failed"),
                ("a base that is not there", self.pull(head, base=missing), "git merge-base failed"),
                ("no merge base", self.pull(head, base=apart), "git merge-base failed"),
                ("no commit to read", self.pull(self.base), "no commit in the range"),
                ("a head that is an option", self.pull("--all"), "is not a commit id"),
                ("a head that is a ref", self.pull("HEAD"), "is not a commit id"),
                ("a zero head", self.pull(ZERO), "is not a commit id"),
                ("no title", self.pull(head, title=None), "pull_request.title"),
                ("a title that is a list", self.pull(head, title=["x"]), "pull_request.title"),
                ("a body that is a number", self.pull(head, body=7), "pull_request.body"),
                ("no branch", self.pull(head, ref=None), "pull_request.head.ref"),
                ("no pull request", {}, "pull_request.title"),
                ("a list", [], "pull_request.title")):
            with self.subTest(name):
                self.fails(self.run_tool(event), "pr-text: ", why,
                           "pr-text: what to do: a text could not be read; run the job again, and tell a maintainer "
                           "if it fails again.\n")

    def test_an_event_that_is_not_json_fails(self):
        self.fails(self.run_tool(None, raw="not json " + MESSAGE_ID), "can't be read as JSON")
        self.fails(self.run_tool(None, raw=""), "can't be read as JSON")

    def test_no_event_file_or_an_unknown_event_fails(self):
        head = self.branch()
        self.fails(self.run_tool(self.pull(head), name="workflow_dispatch"), "neither a pull request nor a push")
        self.fails(self.run_tool(self.pull(head), name=None), "neither a pull request nor a push")
        r = subprocess.run([sys.executable, "-I", str(TOOL), "--root", str(self.root)], capture_output=True,
                           text=True, env=self.env(GITHUB_EVENT_NAME="pull_request"))
        self.fails(r, "can't be read as JSON")

    def test_a_shallow_clone_fails(self):
        head = self.branch()
        shallow = self.temp() / "shallow"
        self.git("clone", "-q", "--depth", "1", "--branch", "work", self.root.as_uri(), str(shallow))
        self.fails(self.run_tool(self.pull(head), root=shallow), "shallow")


class Push(Base):
    def push(self, before, after):
        return {"before": before, "after": after}

    def test_the_pushed_commit_messages_are_read(self):
        before = self.commit("already there " + ADDRESS)
        self.commit("one")
        after = self.commit("two")
        out = self.passes(self.run_tool(self.push(before, after), name="push"))
        self.assertIn("internal-text: clean (2 files, names NOT checked)", out)
        bad = self.commit("see " + LINK)
        last = self.commit("three")
        self.fails(self.run_tool(self.push(after, last), name="push"), f"commit {bad}: session-link: 1 hits",
                   "commit messages read: 2")

    def test_a_push_with_a_zero_before_reads_every_commit(self):
        self.commit("one")
        after = self.commit("two")
        for zero in (ZERO, "0" * 64):
            with self.subTest(n=len(zero)):
                self.passes(self.run_tool(self.push(zero, after), name="push"), commits=3)
        self.git("checkout", "-q", "--orphan", "fresh")
        first = self.commit("the first commit " + ADDRESS)
        last = self.commit("more")
        self.fails(self.run_tool(self.push(ZERO, last), name="push"), f"commit {first}: private-address: 1 hits",
                   "commit messages read: 2")

    def test_what_cannot_be_read_fails(self):
        after = self.commit("one")
        for name, event, why in (
                ("a before that is not there", self.push("1234567890" * 4, after), "git rev-list failed"),
                ("a short zero before", self.push("0", after), "is not a commit id"),
                ("no before", {"after": after}, "before"),
                ("a deleted branch", self.push(after, ZERO), "is not a commit id"),
                ("nothing pushed", self.push(after, after), "no commit in the range"),
                ("no after", {"before": after}, "after")):
            with self.subTest(name):
                self.fails(self.run_tool(event, name="push"), "pr-text: ", why)


class ThisPiece(Base):
    def test_the_script_and_its_tests_pass_the_check(self):
        specs = [ROOT / "tests" / "mutants" / n for n in ("lint-pr-text.json", "lint-pr-text-ci.json")]
        paths = [TOOL, pathlib.Path(__file__).resolve()] + [p for p in specs if p.exists()]
        r = subprocess.run([sys.executable, "-I", str(LINT), "--text", *map(str, paths)], capture_output=True,
                           text=True, env=self.env())
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
