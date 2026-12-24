"""Tests for tools/ci-scope.py: the scope job's decision (see docs/testing.md, "Trimming the
hosted CI").

It writes two outputs to $GITHUB_OUTPUT: `scope` (draft or full) and `install` (true or false).
A push is always full with install; a draft pull request is draft; every other pull request is
full (there is no docs scope: a change that touches only docs/ is full too). `install` is true
when the change could affect the install.sh mutation check (including a change to ci.yml, which
defines that job). Any error fails closed (full, true, exit 0). The scope job runs the BASE
commit's copy of the script, never the pull request's own (the ScopeStep tests run the real
ci.yml step). The tests build their own temporary git repositories; nothing here reads a real path.
"""
import importlib.util
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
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


class NoDocsScope(unittest.TestCase):
    """There is no docs scope: what used to be docs-only is full, whatever the pages are named by."""
    BASE = {"docs/a.md": "a\n", "docs/b.md": "b\n", "tests/t.py": "nothing here\n"}

    def test_a_run_that_would_have_been_docs_only_is_now_full(self):
        self.assertEqual(decide(self.BASE, {"docs/a.md": "new\n", "docs/sub/c.md": "c\n"}), ("full", "false"))

    def test_a_deleted_docs_file_is_full(self):
        self.assertEqual(decide(self.BASE, {"docs/a.md": None}), ("full", "false"))

    def test_one_other_path_is_full_too(self):
        self.assertEqual(decide(self.BASE, {"docs/a.md": "new\n", "README.md": "new\n"}), ("full", "false"))
        self.assertEqual(decide(self.BASE, {"docs/a.md": "new\n", "tools/x.py": "x\n"}), ("full", "false"))

    def test_a_docs_path_that_is_not_markdown_is_full(self):
        self.assertEqual(decide(self.BASE, {"docs/a.txt": "t\n"}), ("full", "false"))

    def test_a_docs_path_a_tracked_test_file_names_is_full(self):
        for where in ("tests/t.py", "tools/x.py", ".github/workflows/other.yml"):
            base = {**self.BASE, where: "reads docs/a.md here\n"}
            self.assertEqual(decide(base, {"docs/a.md": "new\n"}), ("full", "false"), where)

    def test_a_docs_path_nothing_names_is_full(self):
        base = {**self.BASE, "README.md": "see docs/a.md\n", "lib/x.sh": "docs/a.md\n"}
        self.assertEqual(decide(base, {"docs/a.md": "new\n"}), ("full", "false"))

    def test_a_repository_with_no_tests_tools_or_github_directory_is_full(self):
        self.assertEqual(decide({"docs/a.md": "a\n"}, {"docs/a.md": "new\n"}), ("full", "false"))

    def test_an_empty_diff_is_full(self):
        root, b, h = make_repo({}, {})
        r, out = run_scope(root, base=h, head=h)
        self.assertEqual((r.returncode, out["scope"], out["install"]), (0, "full", "false"))

    def test_paths_with_spaces_non_ascii_and_newlines_are_read_whole_and_full(self):
        for change in ({"docs/my guide.md": "x\n", "docs/café ünïcode.md": "x\n"}, {"docs/café.md": "x\n"},
                       {"docs/two\nlines.md": "x\n"}, {"docs/a.md": "n\n", "café.sh": "x\n"}):
            self.assertEqual(decide(self.BASE, change), ("full", "false"), change)

    def test_a_rename_between_code_and_docs_is_full(self):
        base = {**self.BASE, "tools/x.py": "code\n"}
        self.assertEqual(decide(base, {}, moves=[("tools/x.py", "docs/x.md")])[0], "full")

    def test_a_pull_request_never_gets_a_scope_other_than_draft_or_full(self):
        for change in ({"docs/a.md": "new\n"}, {"docs/a.md": None}, {"README.md": "x\n"}, {}):
            for draft in ("false", "true"):
                self.assertIn(decide(self.BASE, change, draft=draft)[0], ("draft", "full"), (change, draft))

    def test_the_script_has_no_docs_classification_left(self):
        mod = load()
        for name in ("is_doc", "is_named", "NAMING_DIRS"):
            self.assertFalse(hasattr(mod, name), name)


class Install(unittest.TestCase):
    BASE = {
        "install.sh": "i\n", "pins/gitleaks.env": "p\n", "tools/mutate.sh": "m\n", "tools/get-bats.sh": "g\n",
        "tools/heavy_lock.py": "h\n", "tests/install.bats": "b\n", "tools/other.py": "o\n", "docs/a.md": "a\n",
    }

    def test_each_install_path_turns_install_on(self):
        for path in ("install.sh", "pins/gitleaks.env", "pins/new-tool.env", "pins/sub/x", "tools/mutate.sh",
                     "tools/get-bats.sh", "tools/heavy_lock.py", "tests/install.bats", "tests/helpers.bash",
                     ".github/workflows/ci.yml"):
            self.assertEqual(decide(self.BASE, {path: "changed\n"}), ("full", "true"), path)

    def test_a_change_to_ci_yml_alone_turns_install_on_because_it_defines_the_install_job(self):
        self.assertEqual(decide(self.BASE, {".github/workflows/ci.yml": "jobs:\n"}), ("full", "true"))
        self.assertEqual(decide({**self.BASE, ".github/workflows/ci.yml": "a\n"}, {".github/workflows/ci.yml": None}),
                         ("full", "true"))

    def test_only_ci_yml_among_the_workflows_turns_install_on(self):
        for path in (".github/workflows/other.yml", ".github/workflows/ci.yaml", ".github/workflows/sub/ci.yml",
                     "ci.yml", ".github/ci.yml"):
            self.assertEqual(decide(self.BASE, {path: "changed\n"}), ("full", "false"), path)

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

    def test_a_docs_only_change_leaves_install_off(self):
        self.assertEqual(decide(self.BASE, {"docs/a.md": "new\n"}), ("full", "false"))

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


CI_YML = ROOT / ".github" / "workflows" / "ci.yml"
# The scope job's own tool as it stands at the base commit of a test repository.
REAL_TOOL = SCRIPT.read_text(encoding="utf-8")
# A pull request's own copy of the tool that, if it were ever run, would write a different decision.
PLANTED_TOOL = ("import os\n"
                "open(os.environ['GITHUB_OUTPUT'], 'a').write('scope=draft\\ninstall=false\\n')\n")


def scope_step_script():
    """The `run: |` block of the scope job's step (id: scope) in ci.yml, dedented."""
    lines = CI_YML.read_text(encoding="utf-8").splitlines()
    ids = [i for i, l in enumerate(lines) if l.strip() == "id: scope"]
    if len(ids) != 1:
        raise AssertionError("ci.yml has no single step with `id: scope`")
    run = next((i for i in range(ids[0], len(lines)) if re.match(r"^\s*run:\s*\|\s*$", lines[i])), None)
    if run is None or run - ids[0] > 12:
        raise AssertionError("the scope step does not have a `run: |` block")
    indent = len(lines[run]) - len(lines[run].lstrip())
    body = []
    for line in lines[run + 1:]:
        if line.strip() and len(line) - len(line.lstrip()) <= indent:
            break
        body.append(line[indent + 2:] if line.strip() else "")
    return "\n".join(body) + "\n"


def run_step(cwd, event="pull_request", draft="false", base="", head="", extra=None):
    """Run ci.yml's scope step the way a runner does (bash -e). -> (process, outputs, RUNNER_TEMP)."""
    runner_temp = pathlib.Path(tempfile.mkdtemp())
    out = pathlib.Path(tempfile.mkdtemp()) / "github-output"
    out.write_text("")
    env = {k: v for k, v in os.environ.items() if k not in ("EVENT", "DRAFT", "BASE", "HEAD", "GITHUB_OUTPUT")}
    env.update(GIT_ENV)
    env.update(EVENT=event, DRAFT=draft, BASE=base, HEAD=head, RUNNER_TEMP=str(runner_temp), GITHUB_OUTPUT=str(out))
    env.update(extra or {})
    r = subprocess.run(["bash", "-e", "-c", scope_step_script()], cwd=cwd, env=env, capture_output=True, text=True)
    lines = out.read_text().splitlines()
    return r, lines, runner_temp


@unittest.skipUnless(shutil.which("timeout"),
                     "no `timeout` on PATH: the scope step runs on Linux in CI and needs GNU timeout (macOS: coreutils)")
class ScopeStep(unittest.TestCase):
    """The scope job runs the BASE commit's copy of tools/ci-scope.py, never the pull request's own,
    and falls back to full and install when it can't."""

    BASE = {"tools/ci-scope.py": REAL_TOOL, "docs/a.md": "a\n"}

    def assertFallback(self, r, lines, reason=None):
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(lines, ["scope=full", "install=true"], r.stdout)
        self.assertIn("ci-scope", r.stdout)
        if reason:
            self.assertIn(reason, r.stdout)

    def test_a_push_writes_full_and_install_without_running_any_script(self):
        r, lines, _ = run_step(tempfile.mkdtemp(), event="push")  # no repository, no script
        self.assertFallback(r, lines)

    def test_any_event_that_is_not_a_pull_request_writes_full_and_install(self):
        for event in ("workflow_dispatch", "schedule", ""):
            r, lines, _ = run_step(tempfile.mkdtemp(), event=event, draft="true")
            self.assertFallback(r, lines)

    def test_a_pull_request_runs_the_base_commits_copy_and_takes_its_decision(self):
        for change, want in (({"install.sh": "x\n"}, ["scope=full", "install=true"]),
                             ({"README.md": "x\n"}, ["scope=full", "install=false"]),
                             ({"docs/a.md": "new\n"}, ["scope=full", "install=false"])):
            root, b, h = make_repo(self.BASE, change)
            r, lines, _ = run_step(root, base=b, head=h)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(lines, want, change)

    def test_a_draft_pull_request_is_decided_by_the_base_commits_copy(self):
        root, b, h = make_repo(self.BASE, {"README.md": "x\n"})
        r, lines, _ = run_step(root, draft="true", base=b, head=h)
        self.assertEqual((r.returncode, lines), (0, ["scope=draft", "install=false"]), r.stdout + r.stderr)

    def test_the_base_copy_is_written_under_runner_temp_and_the_checkouts_copy_is_not_run(self):
        root, b, h = make_repo(self.BASE, {"README.md": "x\n", "tools/ci-scope.py": PLANTED_TOOL})
        r, lines, runner_temp = run_step(root, base=b, head=h)
        self.assertEqual((r.returncode, lines), (0, ["scope=full", "install=false"]), r.stdout + r.stderr)
        self.assertEqual((root / "tools" / "ci-scope.py").read_text(), PLANTED_TOOL)  # head's copy is the planted one
        self.assertEqual((runner_temp / "ci-scope.py").read_text(), REAL_TOOL)

    def test_a_pull_request_that_rewrites_the_tool_cannot_pick_its_own_scope(self):
        root, b, h = make_repo(self.BASE, {"tools/ci-scope.py": PLANTED_TOOL, "install.sh": "x\n"})
        r, lines, _ = run_step(root, base=b, head=h)
        self.assertEqual(lines, ["scope=full", "install=true"], r.stdout + r.stderr)

    def test_a_base_without_the_script_writes_full_and_install_and_says_why(self):
        root, b, h = make_repo({"docs/a.md": "a\n"}, {"tools/ci-scope.py": PLANTED_TOOL})
        r, lines, _ = run_step(root, base=b, head=h)
        self.assertFallback(r, lines, "tools/ci-scope.py")

    def test_a_missing_or_malformed_base_writes_full_and_install_and_says_why(self):
        root, b, h = make_repo(self.BASE, {"README.md": "x\n"})
        for base in ("", "main", b[:12], b.upper(), b + "0", b[:-1] + "g"):
            r, lines, _ = run_step(root, base=base, head=h)
            self.assertFallback(r, lines, "BASE")

    def test_a_base_that_names_no_object_writes_full_and_install(self):
        root, b, h = make_repo(self.BASE, {"README.md": "x\n"})
        r, lines, _ = run_step(root, base=UNKNOWN_SHA, head=h)
        self.assertFallback(r, lines)

    # A base copy that is broken must not fail the scope job (that would lock out the pull request that
    # fixes it): the step runs it into a temp file, and takes the file only when the copy exits 0 and
    # the file holds exactly one scope line (draft or full) and one install line (true or false).
    WRITE = "import os\nopen(os.environ['GITHUB_OUTPUT'], 'a').write(%r)\n"

    def assertBrokenCopyFallsBack(self, tool, reason=None):
        root, b, h = make_repo({"docs/a.md": "a\n", "tools/ci-scope.py": tool}, {"README.md": "x\n"})
        r, lines, _ = run_step(root, base=b, head=h)
        self.assertFallback(r, lines, reason)

    def test_a_base_copy_that_exits_non_zero_falls_back_to_full_and_install(self):
        self.assertBrokenCopyFallsBack("raise SystemExit(3)\n")
        self.assertBrokenCopyFallsBack("import sys\nsys.exit(1)\n")

    def test_a_base_copy_that_crashes_on_import_or_syntax_falls_back(self):
        self.assertBrokenCopyFallsBack("import a_module_that_does_not_exist\n")
        self.assertBrokenCopyFallsBack("def (:\n")
        self.assertBrokenCopyFallsBack("raise RuntimeError('boom')\n")

    def test_a_base_copy_that_writes_a_decision_and_then_fails_falls_back(self):
        self.assertBrokenCopyFallsBack(self.WRITE % "scope=draft\ninstall=false\n" + "raise SystemExit(1)\n")

    def test_a_base_copy_that_exits_zero_and_writes_nothing_falls_back(self):
        self.assertBrokenCopyFallsBack("pass\n")
        self.assertBrokenCopyFallsBack(self.WRITE % "")

    def test_a_base_copy_that_exits_zero_with_a_bad_value_falls_back(self):
        for text in ("scope=docs\ninstall=false\n", "scope=full\ninstall=maybe\n", "scope=\ninstall=true\n",
                     "scope=Full\ninstall=true\n", "scope=full\ninstall=\n", "scope=full \ninstall=true\n"):
            self.assertBrokenCopyFallsBack(self.WRITE % text)

    def test_a_base_copy_that_exits_zero_with_a_missing_duplicate_or_extra_line_falls_back(self):
        for text in ("scope=full\n", "install=true\n", "scope=full\nscope=draft\ninstall=true\n",
                     "scope=full\ninstall=true\ninstall=false\n", "scope=full\ninstall=true\nother=1\n",
                     "scope=full\ninstall=true\n\n", "::set-output name=x::y\nscope=full\ninstall=true\n"):
            self.assertBrokenCopyFallsBack(self.WRITE % text)

    def test_a_base_copy_that_writes_a_valid_decision_is_taken_as_it_is(self):
        for text, want in (("scope=full\ninstall=false\n", ["scope=full", "install=false"]),
                           ("scope=draft\ninstall=false\n", ["scope=draft", "install=false"]),
                           ("install=true\nscope=full\n", ["install=true", "scope=full"])):
            root, b, h = make_repo({"tools/ci-scope.py": self.WRITE % text}, {"README.md": "x\n"})
            r, lines, _ = run_step(root, base=b, head=h)
            self.assertEqual((r.returncode, lines), (0, want), r.stdout + r.stderr)

    # A base copy that hangs must not hold the job until its timeout cancels it: the pull request that fixes it
    # would run the same copy. The copies below end by themselves after 20 s, so a step with no limit fails the
    # test instead of hanging it.
    HANG = "import time\nend = time.monotonic() + 20\nwhile time.monotonic() < end:\n    time.sleep(0.1)\n"

    def assertHangFallsBack(self, tool):
        root, b, h = make_repo({"docs/a.md": "a\n", "tools/ci-scope.py": tool}, {"README.md": "x\n"})
        started = time.monotonic()
        r, lines, _ = run_step(root, base=b, head=h, extra={"CI_SCOPE_TIMEOUT": "1"})
        self.assertLess(time.monotonic() - started, 15, r.stdout + r.stderr)
        self.assertFallback(r, lines, "time limit of 1 s")

    def test_a_base_copy_that_hangs_falls_back_at_the_time_limit(self):
        self.assertHangFallsBack(self.HANG)

    def test_a_base_copy_that_ignores_term_is_killed_and_falls_back(self):
        self.assertHangFallsBack("import signal\nsignal.signal(signal.SIGTERM, signal.SIG_IGN)\n" + self.HANG)

    def test_the_default_time_limit_is_well_under_the_jobs(self):
        default = re.findall(r"CI_SCOPE_TIMEOUT:-(\d+)", scope_step_script())
        self.assertEqual(len(default), 1)
        self.assertLessEqual(int(default[0]), 120)  # the job itself is cancelled at 5 minutes

    def test_the_fallback_writes_each_output_once_and_nothing_else(self):
        root, b, h = make_repo({"docs/a.md": "a\n"}, {"README.md": "x\n"})
        r, lines, _ = run_step(root, base=b, head=h)
        self.assertEqual(sorted(lines), ["install=true", "scope=full"])


if __name__ == "__main__":
    unittest.main()
