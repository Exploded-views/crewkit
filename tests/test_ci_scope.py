"""Tests for tools/ci-scope.py: the scope job's decision (see docs/testing.md, "Trimming the
hosted CI").

It writes two outputs to $GITHUB_OUTPUT: `scope` (draft, docs or full) and `install` (true or
false). A push is always full with install; a draft pull request is draft; a pull request whose
every changed path is a Markdown file under docs/ that no tracked file under tests/, tools/ or
.github/ names is docs; the rest is full. `install` is true when the change could affect the
install.sh mutation check. Any error fails closed (full, true, exit 0). The tests build their own
temporary git repositories; nothing here reads a real path.
"""
import importlib.util
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "tools" / "ci-scope.py"

# Git in the temporary repositories ignores the caller's own configuration (hooks, signing).
GIT_ENV = {
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_CONFIG_SYSTEM": os.devnull,
    "GIT_AUTHOR_NAME": "scope-test",
    "GIT_AUTHOR_EMAIL": "t@example.com",
    "GIT_COMMITTER_NAME": "scope-test",
    "GIT_COMMITTER_EMAIL": "t@example.com",
}
UNKNOWN_SHA = ("0123456789abcdef" * 3)[:40]  # well formed, names no object; built so no hex literal sits here


def git(cwd, *args):
    r = subprocess.run(["git", *args], cwd=cwd, env=dict(os.environ, **GIT_ENV), capture_output=True, text=True)
    if r.returncode:
        raise AssertionError(f"git {' '.join(args)} failed: {r.stderr}")
    return r.stdout.strip()


def write(root, files):
    for rel, content in files.items():
        p = root / rel
        if content is None:
            p.unlink()
            continue
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content, encoding="utf-8")


def make_repo(base, change, moves=()):
    """A repository with a base commit holding `base`, then a second commit applying `change`
    (a path to new text, or None to delete) and `moves` (git mv pairs). -> (root, base, head)."""
    root = pathlib.Path(tempfile.mkdtemp())
    git(root, "init", "-q", "-b", "main")
    write(root, {"README.md": "base\n", **base})
    git(root, "add", "-A")
    git(root, "commit", "-q", "-m", "base")
    base_sha = git(root, "rev-parse", "HEAD")
    git(root, "checkout", "-q", "-b", "pr")
    for src, dst in moves:
        (root / dst).parent.mkdir(parents=True, exist_ok=True)
        git(root, "mv", src, dst)
    write(root, change)
    git(root, "add", "-A")
    git(root, "commit", "-q", "--allow-empty", "-m", "change")
    return root, base_sha, git(root, "rev-parse", "HEAD")


def run_scope(cwd, event="pull_request", draft="false", base=None, head=None, output=True, preset=""):
    """Run the script the way the scope job does. -> (process, {output name: value})."""
    out = pathlib.Path(tempfile.mkdtemp()) / "github-output"
    out.write_text(preset)
    env = {k: v for k, v in os.environ.items() if k not in ("EVENT", "DRAFT", "BASE", "HEAD", "GITHUB_OUTPUT")}
    env.update(GIT_ENV)
    env["EVENT"] = event
    for name, value in (("DRAFT", draft), ("BASE", base), ("HEAD", head)):
        if value is not None:
            env[name] = value
    if output:
        env["GITHUB_OUTPUT"] = str(out)
    r = subprocess.run([sys.executable, str(SCRIPT)], cwd=cwd, env=env, capture_output=True, text=True)
    parsed = {}
    for line in out.read_text().splitlines():
        k, _, v = line.partition("=")
        parsed[k] = v
    return r, parsed


def decide(base, change, moves=(), **kw):
    """(scope, install) for a pull request that makes `change` on top of `base`."""
    root, b, h = make_repo(base, change, moves)
    r, out = run_scope(root, base=b, head=h, **kw)
    assert r.returncode == 0, r.stdout + r.stderr
    return out.get("scope"), out.get("install")


def load():
    spec = importlib.util.spec_from_file_location("ci_scope", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Events(unittest.TestCase):
    def test_a_push_is_full_with_install(self):
        r, out = run_scope(tempfile.mkdtemp(), event="push", draft=None)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual((out["scope"], out["install"]), ("full", "true"))

    def test_any_event_that_is_not_a_pull_request_is_full_with_install(self):
        for event in ("workflow_dispatch", "schedule", "", "Pull_Request"):
            r, out = run_scope(tempfile.mkdtemp(), event=event, draft="true")
            self.assertEqual((r.returncode, out["scope"], out["install"]), (0, "full", "true"), event)

    def test_a_draft_pull_request_is_draft_without_install(self):
        root, b, h = make_repo({}, {"install.sh": "x\n"})
        r, out = run_scope(root, draft="true", base=b, head=h)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual((out["scope"], out["install"]), ("draft", "false"))

    def test_a_draft_needs_no_base_or_head(self):
        r, out = run_scope(tempfile.mkdtemp(), draft="true")
        self.assertEqual((r.returncode, out["scope"], out["install"]), (0, "draft", "false"))

    def test_outputs_are_appended_to_what_the_file_holds(self):
        r, out = run_scope(tempfile.mkdtemp(), event="push", preset="earlier=kept\n")
        self.assertEqual(r.returncode, 0)
        self.assertEqual(out["earlier"], "kept")
        self.assertEqual(out["scope"], "full")


class Docs(unittest.TestCase):
    BASE = {"docs/a.md": "a\n", "docs/b.md": "b\n", "tests/t.py": "nothing here\n"}

    def test_every_path_a_markdown_file_under_docs_is_docs(self):
        self.assertEqual(decide(self.BASE, {"docs/a.md": "new\n", "docs/sub/c.md": "c\n"}), ("docs", "false"))

    def test_a_deleted_docs_file_is_still_docs(self):
        self.assertEqual(decide(self.BASE, {"docs/a.md": None}), ("docs", "false"))

    def test_one_other_path_makes_it_full(self):
        self.assertEqual(decide(self.BASE, {"docs/a.md": "new\n", "README.md": "new\n"}), ("full", "false"))
        self.assertEqual(decide(self.BASE, {"docs/a.md": "new\n", "tools/x.py": "x\n"}), ("full", "false"))

    def test_a_docs_path_that_is_not_markdown_is_full(self):
        self.assertEqual(decide(self.BASE, {"docs/a.txt": "t\n"}), ("full", "false"))
        self.assertEqual(decide(self.BASE, {"docs/a.md.sh": "t\n"}), ("full", "false"))

    def test_a_markdown_path_that_is_not_under_docs_is_full(self):
        for path in ("README.md", "notdocs/a.md", "docsx/a.md", "docs.md", "sub/docs/a.md"):
            self.assertEqual(decide(self.BASE, {path: "x\n"}), ("full", "false"), path)

    def test_a_docs_path_a_tracked_test_file_names_is_full(self):
        for where in ("tests/t.py", "tests/sub/x.bats", "tools/x.py", ".github/workflows/ci.yml"):
            base = {**self.BASE, where: "reads docs/a.md here\n"}
            self.assertEqual(decide(base, {"docs/a.md": "new\n"}), ("full", "false"), where)

    def test_a_file_outside_tests_tools_and_github_naming_it_does_not_count(self):
        base = {**self.BASE, "README.md": "see docs/a.md\n", "lib/x.sh": "docs/a.md\n"}
        self.assertEqual(decide(base, {"docs/a.md": "new\n"}), ("docs", "false"))

    def test_the_naming_is_read_at_head_so_a_file_the_change_adds_counts(self):
        self.assertEqual(decide(self.BASE, {"docs/a.md": "new\n", "tests/new.py": "docs/a.md\n"}), ("full", "false"))

    def test_naming_only_one_of_several_docs_paths_is_full(self):
        base = {**self.BASE, "tools/x.py": "docs/b.md\n"}
        self.assertEqual(decide(base, {"docs/a.md": "new\n", "docs/b.md": "new\n"}), ("full", "false"))

    def test_a_repository_with_no_tests_tools_or_github_directory_still_decides(self):
        self.assertEqual(decide({"docs/a.md": "a\n"}, {"docs/a.md": "new\n"}), ("docs", "false"))

    def test_an_empty_diff_is_full(self):
        root, b, h = make_repo({}, {})
        r, out = run_scope(root, base=h, head=h)
        self.assertEqual((r.returncode, out["scope"], out["install"]), (0, "full", "false"))

    def test_paths_with_spaces_and_non_ascii_names_are_read_whole(self):
        change = {"docs/my guide.md": "x\n", "docs/café ünïcode.md": "x\n"}
        self.assertEqual(decide(self.BASE, change), ("docs", "false"))

    def test_a_non_ascii_name_is_not_read_as_a_quoted_path(self):
        # With line splitting and quoted paths ("docs/caf\303\251.md") the name would not start with docs/.
        self.assertEqual(decide(self.BASE, {"docs/café.md": "x\n"}), ("docs", "false"))

    def test_a_non_ascii_non_docs_name_is_full(self):
        self.assertEqual(decide(self.BASE, {"docs/a.md": "n\n", "café.sh": "x\n"}), ("full", "false"))

    def test_a_docs_name_with_a_newline_is_full(self):
        self.assertEqual(decide(self.BASE, {"docs/two\nlines.md": "x\n"}), ("full", "false"))

    def test_a_rename_out_of_a_code_file_into_docs_is_full(self):
        base = {**self.BASE, "tools/x.py": "code\n"}
        scope, _ = decide(base, {}, moves=[("tools/x.py", "docs/x.md")])
        self.assertEqual(scope, "full")


class Install(unittest.TestCase):
    BASE = {
        "install.sh": "i\n", "pins/gitleaks.env": "p\n", "tools/mutate.sh": "m\n", "tools/get-bats.sh": "g\n",
        "tools/heavy_lock.py": "h\n", "tests/install.bats": "b\n", "tools/other.py": "o\n", "docs/a.md": "a\n",
    }

    def test_each_install_path_turns_install_on(self):
        for path in ("install.sh", "pins/gitleaks.env", "pins/new-tool.env", "pins/sub/x", "tools/mutate.sh",
                     "tools/get-bats.sh", "tools/heavy_lock.py", "tests/install.bats", "tests/helpers.bash"):
            self.assertEqual(decide(self.BASE, {path: "changed\n"}), ("full", "true"), path)

    def test_every_file_install_bats_loads_is_listed(self):
        mod = load()
        text = (ROOT / "tests" / "install.bats").read_text()
        loads = {f"tests/{m}.bash" for m in re.findall(r"^load\s+(\S+)", text, re.M)}
        self.assertTrue(loads)
        self.assertEqual(loads - set(mod.BATS_LOADS), set())
        for rel in mod.BATS_LOADS:
            self.assertTrue((ROOT / rel).is_file(), rel)

    def test_a_deleted_install_path_turns_install_on(self):
        self.assertEqual(decide(self.BASE, {"install.sh": None}), ("full", "true"))

    def test_a_renamed_install_path_turns_install_on(self):
        self.assertEqual(decide(self.BASE, {}, moves=[("install.sh", "docs/install-notes.md")]), ("full", "true"))

    def test_other_code_leaves_install_off(self):
        for path in ("tools/other.py", "tests/other.bats", "lib/x.sh", "sub/install.sh", "tools/mutate.sh.bak",
                     "pinsx/a.env", "pins.txt", "install.shx"):
            self.assertEqual(decide(self.BASE, {path: "changed\n"}), ("full", "false"), path)

    def test_a_docs_scope_never_turns_install_on(self):
        self.assertEqual(decide(self.BASE, {"docs/a.md": "new\n"}), ("docs", "false"))

    def test_an_install_path_among_docs_paths_is_full_with_install(self):
        self.assertEqual(decide(self.BASE, {"docs/a.md": "new\n", "install.sh": "c\n"}), ("full", "true"))

    def test_the_listed_files_exist_and_tools_mutate_sh_names_each(self):
        mod = load()
        text = (ROOT / "tools" / "mutate.sh").read_text()
        self.assertTrue(mod.MUTATE_READS)
        for rel in mod.MUTATE_READS:
            self.assertTrue((ROOT / rel).is_file(), rel)
            self.assertIn(os.path.basename(rel), text, rel)
        self.assertTrue((ROOT / mod.MUTATE_SH).is_file())

    def test_every_file_tools_mutate_sh_names_by_path_is_listed(self):
        mod = load()
        text = (ROOT / "tools" / "mutate.sh").read_text()
        named = {m.rstrip(".") for m in re.findall(r"(?:tools|tests)/[A-Za-z0-9_./-]+|install\.sh", text)}
        self.assertTrue(named)
        self.assertEqual(named - set(mod.MUTATE_READS) - {mod.MUTATE_SH}, set())


class FailClosed(unittest.TestCase):
    def assertClosed(self, r, out, reason=None):
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual((out.get("scope"), out.get("install")), ("full", "true"), r.stdout)
        self.assertTrue(r.stdout.strip(), "the reason is printed")
        if reason:
            self.assertIn(reason, r.stdout)

    def test_a_base_that_names_no_object_fails_closed(self):
        root, b, h = make_repo({"docs/a.md": "a\n"}, {"docs/a.md": "n\n"})
        r, out = run_scope(root, base=UNKNOWN_SHA, head=h)
        self.assertClosed(r, out)

    def test_a_short_sha_fails_closed(self):
        root, b, h = make_repo({"docs/a.md": "a\n"}, {"docs/a.md": "n\n"})
        self.assertClosed(*run_scope(root, base=b[:12], head=h))
        self.assertClosed(*run_scope(root, base=b, head=h[:12]))

    def test_an_uppercase_sha_fails_closed(self):
        root, b, h = make_repo({"docs/a.md": "a\n"}, {"docs/a.md": "n\n"})
        self.assertClosed(*run_scope(root, base=b.upper(), head=h))
        self.assertClosed(*run_scope(root, base=b, head=h.upper()))

    def test_a_sha_that_is_not_hex_fails_closed(self):
        root, b, h = make_repo({"docs/a.md": "a\n"}, {"docs/a.md": "n\n"})
        self.assertClosed(*run_scope(root, base="HEAD~1", head=h))
        self.assertClosed(*run_scope(root, base="--output=x" + "0" * 30, head=h))
        self.assertClosed(*run_scope(root, base=b + "\n", head=h))

    def test_a_missing_or_empty_base_or_head_fails_closed(self):
        root, b, h = make_repo({"docs/a.md": "a\n"}, {"docs/a.md": "n\n"})
        self.assertClosed(*run_scope(root, base=None, head=h))
        self.assertClosed(*run_scope(root, base=b, head=None))
        self.assertClosed(*run_scope(root, base="", head=""))

    def test_an_unknown_draft_value_fails_closed(self):
        root, b, h = make_repo({"docs/a.md": "a\n"}, {"docs/a.md": "n\n"})
        for draft in ("maybe", "", "True", "TRUE", "1", " false"):
            self.assertClosed(*run_scope(root, draft=draft, base=b, head=h))
        self.assertClosed(*run_scope(root, draft=None, base=b, head=h))

    def test_a_git_failure_fails_closed(self):
        # Not a repository: the diff fails.
        d = tempfile.mkdtemp()
        self.assertClosed(*run_scope(d, base=UNKNOWN_SHA, head=UNKNOWN_SHA))

    def test_unrelated_histories_fail_closed(self):
        root, b, h = make_repo({"docs/a.md": "a\n"}, {"docs/a.md": "n\n"})
        git(root, "checkout", "-q", "--orphan", "other")
        git(root, "rm", "-rfq", ".")
        write(root, {"x.txt": "x\n"})
        git(root, "add", "-A")
        git(root, "commit", "-q", "-m", "unrelated")
        other = git(root, "rev-parse", "HEAD")
        self.assertClosed(*run_scope(root, base=other, head=h))

    def test_a_missing_output_file_is_a_failure_not_a_silent_pass(self):
        r, out = run_scope(tempfile.mkdtemp(), event="push", output=False)
        self.assertNotEqual(r.returncode, 0)

    def test_an_output_file_that_cannot_be_written_is_a_failure(self):
        d = tempfile.mkdtemp()
        env = dict(os.environ, EVENT="push", GITHUB_OUTPUT=d)  # a directory
        r = subprocess.run([sys.executable, str(SCRIPT)], cwd=d, env=env, capture_output=True, text=True)
        self.assertNotEqual(r.returncode, 0)

    def test_an_error_still_writes_install_true_with_scope_full_not_docs(self):
        root, b, h = make_repo({"docs/a.md": "a\n"}, {"docs/a.md": "n\n"})
        r, out = run_scope(root, base=UNKNOWN_SHA, head=h)
        self.assertNotEqual(out.get("scope"), "docs")
        self.assertEqual(out.get("install"), "true")


if __name__ == "__main__":
    unittest.main()
