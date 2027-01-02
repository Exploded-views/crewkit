"""Tests for tools/local-run.py, the whole local run in parts.

The script runs in small made-up git trees with stand-ins for tests/run.sh, shellcheck, npx and the
lints, never this repository's own suites. The last class only reads this repository.
"""
import importlib.util
import json
import os
import pathlib
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "tools" / "local-run.py"

LINTS = ("lint-skills", "mutant-budget", "check-workflows", "lint-waiters", "lint-locks", "lint-slips", "lint-kill",
         "lint-internal-text")
QUICK = ("repo-names", "export-self-test", *LINTS, "markdown-lint", "shellcheck", "scrub-self-test", "scrub-secrets")
BATS = ("alpha.bats", "beta.bats", "gamma.bats")
MODULES = ("test_one.py", "test_repo_names.py", "test_export.py")

LINT = """import os, sys
name = os.path.basename(__file__)[:-3]
with open(os.environ["TRACE"], "a") as f:
    print("check", name, file=f)
if name in os.environ.get("FAIL", "").split():
    print("the", name, "stand-in failed")
    sys.exit(1)
"""

MODULE = """import os, unittest


class T(unittest.TestCase):
    def test_exporting_this_repo_changes_markdown_only(self):
        with open(os.environ["TRACE"], "a") as f:
            print("module", os.path.basename(__file__), file=f)
        print("a line on stdout")
        if os.environ.get("TOUCH"):
            with open(os.environ["TOUCH"], "a") as f:
                f.write("more")
        if os.environ.get("SKIP"):
            self.skipTest("told to")
        if os.path.basename(__file__) in os.environ.get("FAIL", "").split():
            self.fail("told to")
"""

RUN_SH = """#!/usr/bin/env bash
echo "bats $*" >> "$TRACE"
env | grep -E '^(CREWKIT_RECORD|PYTHONDONTWRITEBYTECODE)' >> "$TRACE"
echo "umask $(umask)" >> "$TRACE"
if read -r -t 1 _; then echo "stdin open" >> "$TRACE"; fi
if [ -n "${HANG:-}" ]; then
  set -m # the child gets a process group of its own, and nothing passes a signal on to it
  bash -c 'exec 3>"$HANG"; echo ready >&3; exec sleep 50' &
  set +m
  wait
fi
if [ -n "${BATS_OUT:-}" ]; then cat "$BATS_OUT"; exit "${BATS_RC:-0}"; fi
n=0
for a in "$@"; do case $a in *.bats) n=$((n + 1)) ;; esac; done
echo "1..$n"
i=0
while [ "$i" -lt "$n" ]; do
  i=$((i + 1))
  if [ "$i" = 1 ] && [ "$n" -gt 1 ]; then echo "ok $i a test # skip not here"; else echo "ok $i a test"; fi
done
exit "${BATS_RC:-0}"
"""


def load(path):
    spec = importlib.util.spec_from_file_location("local_run", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Tree(unittest.TestCase):
    """A made-up repository holding a copy of the script, and a PATH of stand-ins."""

    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.base = pathlib.Path(d.name)
        self.root = self.base / "repo"
        self.trace = self.base / "trace"
        self.stubs = self.base / "stubs"
        self.tools = self.base / "tools"
        for p in (self.root, self.stubs, self.tools, self.base / "home", self.base / "tmp"):
            p.mkdir()
        for name in ("local-run.py", "bats-shards.py", "safe_kill.py"):
            (self.root / "tools").mkdir(exist_ok=True)
            shutil.copy(ROOT / "tools" / name, self.root / "tools" / name)
        for name in LINTS:
            self.write(f"tools/{name}.py", LINT)
        for name in MODULES:
            self.write(f"tests/{name}", MODULE)
        self.write("tools/board/ob/test_ob.py", MODULE)
        for name in BATS:
            self.write(f"tests/{name}", '@test "x" { :; }\n')
        self.write("tests/run.sh", RUN_SH, 0o755)
        self.write("tools/scrub.sh", '#!/usr/bin/env bash\necho "scrub $*" >> "$TRACE"\n'
                                     'case " $FAIL " in *" scrub "*) exit 1 ;; esac\n', 0o755)
        self.write("tests/bats-times.json", json.dumps({"alpha.bats": 40, "beta.bats": 30, "gamma.bats": 20}))
        self.write("tests/mutants/a.json", json.dumps({"mutants": [{}, {}]}))
        self.write("tests/mutants/b.json", json.dumps({"mutants": [{}, {}, {}]}))
        self.write("README.md", "# x\n")
        # what the shellcheck commands name
        for name in ("install.sh", "bin/crewkit", "tools/a.sh", "tests/stub-gh", "evals/a.sh", "push-gate/push-gate.sh",
                     "push-gate/hooks/_dispatch", "push-gate/shim.sh", "tests/a.bash", "lib/settings.sh", "libexec/ck/a.sh"):
            self.write(name, "")
        for name in ("git", "bash", "env", "grep", "cat", "sleep", "timeout", "ps"):
            found = shutil.which(name)
            self.assertIsNotNone(found, name)
            (self.tools / name).symlink_to(found)
        for name in ("shellcheck", "npx", "node", "jq"):
            stub = self.stubs / name
            stub.write_text(f'#!/bin/sh\necho "{name} $*" >> "$TRACE"\n'
                            f'case " $FAIL " in *" {name} "*) exit 1 ;; esac\nexit 0\n')
            stub.chmod(0o755)
        self.env = {"PATH": f"{self.stubs}:{self.tools}", "HOME": str(self.base / "home"),
                    "TMPDIR": str(self.base / "tmp"), "TRACE": str(self.trace), "FAIL": "",
                    "GIT_CONFIG_NOSYSTEM": "1"}
        self.git("init", "-q")
        self.commit()

    def write(self, rel, text, mode=0o644):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        path.chmod(mode)

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.root), "-c", "user.name=t", "-c", "user.email=t@example.com", *args],
                              capture_output=True, text=True, check=True, env=self.env).stdout

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "tree", "--allow-empty")

    def run_script(self, *args, **env):
        return subprocess.run([sys.executable, str(self.root / "tools" / "local-run.py"), *args], cwd=self.base,
                              env={**self.env, **env}, capture_output=True, text=True, timeout=60,
                              input="not for the steps\n")

    def traced(self):
        return self.trace.read_text().splitlines() if self.trace.exists() else []

    def order(self):
        """What ran, in order: one word pair a stand-in."""
        out = []
        for line in self.traced():
            word = line.split()[0]
            if word in ("check", "module"):
                out.append(line)
            elif word in ("shellcheck", "npx", "bats", "scrub"):
                if not out or out[-1] != word:
                    out.append(word)
        return out

    def module(self):
        return load(self.root / "tools" / "local-run.py")


class Usage(Tree):
    def test_bad_usage_is_64_and_runs_nothing(self):
        for args in (["x"], ["--part"], ["--part", "0/2"], ["--part", "3/2"], ["--part", "1/17"], ["--part", "1/0"],
                     ["--part", "1"], ["--part", "1/2/3"], ["--part", "a/b"], ["--part", "1/2", "--part", "1/2"],
                     ["--plan", "0"], ["--plan", "17"], ["--plan", "2", "3"], ["--list", "x"], ["--part", "1/2", "--list"]):
            with self.subTest(args=args):
                r = self.run_script(*args)
                self.assertEqual(r.returncode, 64, r.stdout + r.stderr)
                self.assertIn("usage", r.stderr)
                self.assertEqual(self.traced(), [])

    def test_a_malformed_or_clashing_variable_is_64(self):
        for args, part in (([], "x"), ([], ""), ([], "3/2"), (["--part", "1/2"], "2/2"), (["--part", "1/2"], "x")):
            with self.subTest(args=args, part=part):
                r = self.run_script(*args, CREWKIT_RECORD_PART=part)
                self.assertEqual(r.returncode, 64, r.stdout + r.stderr)
                self.assertEqual(self.traced(), [])

    def test_the_part_comes_from_the_option_the_variable_or_both(self):
        for args, env in ((["--part", "2/2"], {}), ([], {"CREWKIT_RECORD_PART": "2/2"}),
                          (["--part", "2/2"], {"CREWKIT_RECORD_PART": "2/2"})):
            with self.subTest(args=args, env=env):
                r = self.run_script(*args, **env)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertEqual(r.stdout.splitlines()[-1].split(",")[0], "local-run: part 2/2 passed")

    def test_plan_and_list_run_nothing(self):
        for args in (["--plan"], ["--plan", "3"], ["--list"]):
            with self.subTest(args=args):
                r = self.run_script(*args)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertEqual(self.traced(), [])
        listed = self.run_script("--list").stdout
        for word in QUICK + BATS + ("tests/test_one.py", "tools/board/ob", "2 specs, 5 mutants", "coverage",
                                    "performance budgets", "lock race", "bash 3.2", "container gate", "denylist"):
            self.assertIn(word, listed)
        plan = self.run_script("--plan", "2").stdout
        self.assertRegex(plan, r"part 1/2: about \d+ s")
        self.assertRegex(plan, r"part 2/2: about \d+ s")


class Run(Tree):
    def test_everything_runs_quick_checks_first_and_in_order(self):
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        order = self.order()
        quick = ["module test_repo_names.py", "module test_export.py", *[f"check {n}" for n in LINTS],
                 "npx", "shellcheck", "scrub"]
        self.assertEqual(order[:len(quick)], quick)
        self.assertEqual([line for line in self.traced() if line.startswith("scrub")],
                         ["scrub --self-test", "scrub --secrets-only"])
        self.assertEqual(sorted(order[len(quick):]),
                         sorted(["bats", *[f"module {m}" for m in MODULES], "module test_ob.py"]))
        self.assertEqual(sum(1 for line in self.traced() if line.startswith("bats ")), 1)
        self.assertEqual(r.stdout.splitlines()[-1].split(",")[0], "local-run: part 1/1 passed")
        for name in QUICK + ("tests/test_one.py", "tools/board/ob", "bats"):
            self.assertRegex(r.stdout, rf"(?m)^{re.escape(name)}: ok .*\d+ s")

    def test_markdown_lint_names_the_tracked_pages(self):
        self.write("untracked.md", "x\n")
        self.run_script()
        line = [t for t in self.traced() if t.startswith("npx ")]
        self.assertEqual(line, ["npx -y markdownlint-cli2@0.18.1 :README.md"])

    def test_the_steps_get_umask_no_bytecode_no_stdin_and_no_record_variables(self):
        out = self.base / "record"
        os.umask(os.umask(0o022))
        old = os.umask(0o002)
        self.addCleanup(os.umask, old)
        r = self.run_script(CREWKIT_RECORD_OUT=str(out), CREWKIT_RECORD_PART="1/1")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("umask 0022", self.traced())
        self.assertIn("PYTHONDONTWRITEBYTECODE=1", self.traced())
        self.assertNotIn("stdin open", self.traced())
        self.assertFalse([t for t in self.traced() if t.startswith("CREWKIT_RECORD")])

    def test_no_tracked_file_changes_and_no_bytecode_is_left(self):
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.git("status", "--porcelain", "--untracked-files=all"), "")
        self.assertEqual(list(self.root.rglob("*.pyc")), [])

    def test_the_logs_are_in_a_folder_the_run_names(self):
        r = self.run_script()
        folder = re.search(r"(?m)^local-run: logs in (.+)$", r.stdout)
        self.assertIsNotNone(folder, r.stdout)
        self.assertTrue(list(pathlib.Path(folder.group(1)).glob("*.log")))

    def test_a_failing_quick_check_runs_the_others_and_stops_the_suites(self):
        out = self.base / "record"
        out.write_text("")
        r = self.run_script(FAIL="lint-locks", CREWKIT_RECORD_OUT=str(out))
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("the lint-locks stand-in failed", r.stdout)
        order = self.order()
        self.assertIn("check lint-kill", order)
        self.assertIn("shellcheck", order)
        self.assertNotIn("bats", order)
        self.assertNotIn("module test_one.py", order)
        self.assertEqual(r.stdout.splitlines()[-1], "local-run: part 1/1 FAILED: lint-locks")
        self.assertFalse(out.exists())

    def test_a_failing_unit_does_not_stop_the_others(self):
        out = self.base / "record"
        out.write_text("")
        r = self.run_script(FAIL="test_one.py", CREWKIT_RECORD_OUT=str(out), BATS_RC="1")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        for name in ("bats", "module test_one.py", "module test_ob.py", "module test_export.py"):
            self.assertIn(name, self.order())
        last = r.stdout.splitlines()[-1]
        self.assertTrue(last.startswith("local-run: part 1/1 FAILED: "), last)
        self.assertEqual(sorted(last.split("FAILED: ")[1].split(", ")), ["bats", "tests/test_one.py"])
        self.assertFalse(out.exists())

    def test_only_the_last_30_lines_of_a_failure_are_shown(self):
        out = self.base / "tap"
        out.write_text("1..1\n" + "".join(f"# line {i}\n" for i in range(100)) + "not ok 1 x\n")
        r = self.run_script(BATS_OUT=str(out), BATS_RC="1")
        self.assertIn("# line 99", r.stdout)
        self.assertIn("# line 71\n", r.stdout)
        self.assertNotIn("# line 69\n", r.stdout)

    def test_every_failed_bats_test_is_named_with_its_place_wherever_it_stands(self):
        out = self.base / "tap"
        out.write_text("1..200\nok 1 a\nnot ok 2 an early one\n# (in test file tests/alpha.bats, line 7)\n#   `false' failed\n"
                       + "".join(f"not ok {i} one of many\n" for i in range(3, 103))
                       + "".join(f"ok {i} a good one\n" for i in range(103, 201)))
        r = self.run_script(BATS_OUT=str(out), BATS_RC="1")
        lines = r.stdout.splitlines()
        at = lines.index("  not ok 2 an early one")
        self.assertTrue(lines[at - 1].startswith("bats: FAILED "), lines[at - 1])
        self.assertEqual(lines[at + 1:at + 3], ["  # (in test file tests/alpha.bats, line 7)", "  #   `false' failed"])
        self.assertEqual([x for x in lines if x.endswith("one of many")], [f"  not ok {i} one of many" for i in range(3, 103)])
        self.assertNotIn("ok 150 a good one", r.stdout)
        self.assertIn("    ok 200 a good one", lines)

    def test_every_failed_test_of_a_module_is_named(self):
        self.write("tests/test_one.py", "import unittest\n\n\nclass T(unittest.TestCase):\n"
                                        "    def test_a(self):\n        raise ValueError\n\n"
                                        "    def test_b(self):\n        self.fail('\\n'.join(['noise'] * 100))\n\n"
                                        "    def test_c(self):\n        self.fail('\\n'.join(['noise'] * 100))\n")
        self.commit()
        r = self.run_script()
        named = [x for x in r.stdout.splitlines() if re.match(r"  \S", x)]
        self.assertEqual([x.split(" (")[0] for x in named], ["  ERROR: test_a", "  FAIL: test_b", "  FAIL: test_c"], r.stdout)

    def test_a_test_that_passed_against_its_mark_is_named(self):
        self.write("tests/test_one.py", "import unittest\n\n\nclass T(unittest.TestCase):\n"
                                        "    @unittest.expectedFailure\n    def test_a(self):\n        pass\n")
        self.commit()
        r = self.run_script()
        self.assertEqual(r.returncode, 1, r.stdout)
        named = [x for x in r.stdout.splitlines() if re.match(r"  \S", x)]
        self.assertEqual([x.split(" (")[0] for x in named], ["  UNEXPECTED SUCCESS: test_a"], r.stdout)

    def test_no_more_than_three_lines_follow_the_name_of_a_failed_bats_test(self):
        out = self.base / "tap"
        out.write_text("1..100\nnot ok 1 x\n# one\n# two\n# three\n# four\n" + "".join(f"ok {i} y\n" for i in range(2, 101)))
        lines = self.run_script(BATS_OUT=str(out), BATS_RC="1").stdout.splitlines()
        at = lines.index("  not ok 1 x")
        self.assertEqual(lines[at + 1:at + 4], ["  # one", "  # two", "  # three"])
        self.assertNotIn("  # four", lines)

    def test_a_lints_own_error_lines_are_not_named_as_tests(self):
        self.write("tools/lint-kill.py", "print('ERROR: a page')\nraise SystemExit(1)\n")
        self.commit()
        lines = self.run_script().stdout.splitlines()
        self.assertIn("    ERROR: a page", lines)
        self.assertNotIn("  ERROR: a page", lines)

    def test_a_callers_colour_settings_do_not_reach_the_steps(self):
        # with FORCE_COLOR, Python 3.14 colours the last line of a good run, and it is no plain OK any more
        self.write("tests/test_one.py", "import os, unittest\n\n\nclass T(unittest.TestCase):\n    def test_a(self):\n"
                                        "        names = ('FORCE_COLOR', 'PYTHON_COLORS', 'NO_COLOR')\n"
                                        "        self.assertEqual([os.environ.get(n) for n in names], [None, None, '1'])\n")
        self.commit()
        r = self.run_script(FORCE_COLOR="1", PYTHON_COLORS="1")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_each_way_a_bats_pass_is_not_positive(self):
        cases = {
            "no plan": "ok 1 a\n",
            "two plans": "1..1\n1..1\nok 1 a\n",
            "fewer oks": "1..3\nok 1 a\nok 2 b\n",
            "more oks": "1..1\nok 1 a\nok 2 b\n",
            "zero tests": "1..0\n",
            "a not ok": "1..1\nok 1 a\nnot ok 2 b\n",
        }
        for name, tap in cases.items():
            with self.subTest(name=name):
                out = self.base / "tap"
                out.write_text(tap)
                r = self.run_script(BATS_OUT=str(out))
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertEqual(r.stdout.splitlines()[-1], "local-run: part 1/1 FAILED: bats")

    def test_judging(self):
        m = self.module()
        good = "Ran 2 tests in 0.1s\n\nOK (skipped=1)\n"
        self.assertEqual(m.judge_unittest(0, good), (None, 2, 1))
        self.assertEqual(m.judge_unittest(0, "Ran 1 test in 0.1s\n\nOK\n"), (None, 1, 0))
        for rc, text in ((1, good), (0, "Ran 0 tests in 0.0s\n\nOK\n"), (0, "OK\n"), (0, ""),
                         (0, "Ran 2 tests in 0.1s\n\nFAILED (failures=1)\n"), (0, good + "trailing\n")):
            with self.subTest(rc=rc, text=text):
                self.assertIsNotNone(m.judge_unittest(rc, text)[0])
        self.assertEqual(m.judge_bats(0, "1..2\nok 1 a # skip why\nok 2 b\n"), (None, 2, 1))
        self.assertIsNotNone(m.judge_bats(1, "1..1\nok 1 a\n")[0])

    def test_a_module_that_ran_no_test_fails(self):
        self.write("tests/test_none.py", "import unittest\n")
        self.commit()
        r = self.run_script()
        self.assertEqual(r.stdout.splitlines()[-1], "local-run: part 1/1 FAILED: tests/test_none.py")

    def test_a_missing_tool_fails_and_is_named(self):
        for tool, step in (("shellcheck", "shellcheck"), ("node", "markdown-lint"), ("npx", "markdown-lint"),
                           ("jq", "bats")):
            with self.subTest(tool=tool):
                stub = self.stubs / tool
                kept = stub.read_text()
                stub.unlink()
                r = self.run_script()
                stub.write_text(kept)
                stub.chmod(0o755)
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertRegex(r.stdout, rf"(?m)^{step}: FAILED .*missing tool: {tool}")

    def test_a_failing_tool_fails_its_step(self):
        for tool, step in (("shellcheck", "shellcheck"), ("npx", "markdown-lint")):
            with self.subTest(tool=tool):
                r = self.run_script(FAIL=tool)
                self.assertEqual(r.stdout.splitlines()[-1], f"local-run: part 1/1 FAILED: {step}")


class Seams(Tree):
    """Where the script meets the command that records its pass."""

    def test_a_part_with_nothing_to_run_is_no_pass(self):
        out = self.base / "report"
        r = self.run_script("--part", "16/16", CREWKIT_RECORD_OUT=str(out), CREWKIT_RECORD_PART="16/16")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(r.stdout.splitlines()[-1], "local-run: part 16/16 FAILED: nothing to run")
        self.assertEqual(self.traced(), [])
        self.assertFalse(out.exists())

    def test_its_grace_is_well_under_the_recorders(self):
        # push-gate.sh record gives the script 5 seconds after a TERM, then kills it: by then the
        # script must have killed its own steps, or they would be left
        self.assertLessEqual(self.module().GRACE, 2)

    def test_with_a_report_asked_for_the_part_is_the_recorders_to_say(self):
        out = self.base / "report"
        for args, env in ((["--part", "2/3"], {}), (["--list"], {}), (["--plan"], {}), (["--plan", "2"], {}),
                          (["--list"], {"CREWKIT_RECORD_PART": "1/2"})):
            with self.subTest(args=args, env=env):
                out.write_text("ran an older run\n")
                r = self.run_script(*args, CREWKIT_RECORD_OUT=str(out), **env)
                self.assertEqual(r.returncode, 64, r.stdout)
                self.assertIn("CREWKIT_RECORD_OUT", r.stderr)
                self.assertEqual(self.traced(), [])
                self.assertFalse(out.exists())
        for args, env in ((["--part", "2/3"], {"CREWKIT_RECORD_PART": "2/3"}), (["--part", "1/1"], {}), ([], {})):
            with self.subTest(args=args, env=env):
                self.assertEqual(self.run_script(*args, CREWKIT_RECORD_OUT=str(out), **env).returncode, 0)
                want = env.get("CREWKIT_RECORD_PART", "1/1")
                self.assertTrue(out.read_text().splitlines()[0].endswith(f" {want}"))

    def test_an_old_report_does_not_outlive_the_start(self):
        out = self.base / "report"
        for case, env in (("a failing unit", {"FAIL": "test_one.py"}), ("a failing check", {"FAIL": "lint-kill"})):
            with self.subTest(case=case):
                out.write_text("ran bats 1/1 ok 9 skipped 0 files 9\n")
                self.assertEqual(self.run_script(CREWKIT_RECORD_OUT=str(out), **env).returncode, 1)
                self.assertFalse(out.exists())
        with self.subTest(case="a bad table"):
            out.write_text("ran bats 1/1 ok 9 skipped 0 files 9\n")
            self.write("tests/bats-times.json", "no table")
            self.assertEqual(self.run_script(CREWKIT_RECORD_OUT=str(out)).returncode, 1)
            self.assertFalse(out.exists())

    def test_the_report_appears_whole_or_not_at_all(self):
        m, out = self.module(), self.base / "report"
        with mock.patch.object(m.os, "replace", side_effect=OSError("no space")), self.assertRaises(OSError):
            m.write_report(out, ["ran x"])
        self.assertEqual(list(self.base.glob("report*")), [])
        m.write_report(out, ["ran x", "ran y"])
        self.assertEqual(out.read_text(), "ran x\nran y\n")
        self.assertEqual([p.name for p in self.base.glob("*report*")], ["report"])

    def plan(self, *args):
        out = self.base / "report"
        r = self.run_script(*args, CREWKIT_RECORD_OUT=str(out), CREWKIT_RECORD_PART=args[1])
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        first = out.read_text().splitlines()[0]
        self.assertRegex(first, rf"\Aplan [0-9a-f]{{64}} {args[1]}\Z")
        self.assertIn(f", plan {first[5:17]}, commit ", r.stdout.splitlines()[-1])
        return first.split()[1]

    def test_the_parts_of_one_split_name_the_same_plan_and_any_other_split_another(self):
        one = self.plan("--part", "1/2")
        self.assertEqual(one, self.plan("--part", "2/2"))
        self.assertNotEqual(one, self.plan("--part", "1/3"))
        self.write("tests/bats-times.json", json.dumps({"alpha.bats": 41, "beta.bats": 30, "gamma.bats": 20}))
        heavier = self.plan("--part", "1/2")
        self.assertNotEqual(one, heavier)
        self.write("tests/delta.bats", '@test "x" { :; }\n')   # git does not know it, the split does
        self.assertNotEqual(heavier, self.plan("--part", "1/2"))
        # only a quick check's seconds change: every unit has its own in the table, so none takes the median
        times = {**{f"tests/{name}": 10 for name in MODULES}, "tools/board/ob": 10}
        units, plans = [], []
        for seconds in (10, 90):
            self.write("tests/local-run-times.json", json.dumps({**times, "check lint-kill": seconds}))
            units.append(self.module().unit_weights(self.root))
            plans.append(self.plan("--part", "1/2"))
        self.assertEqual(*units)
        self.assertNotEqual(*plans)

    def test_the_report_names_the_part_and_the_commit(self):
        out = self.base / "report"
        sha = self.git("rev-parse", "HEAD").strip()
        r = self.run_script("--part", "2/2", CREWKIT_RECORD_OUT=str(out), CREWKIT_RECORD_PART="2/2")
        self.assertIn(f"ran part 2/2 of commit {sha}", out.read_text().splitlines())
        self.assertRegex(r.stdout.splitlines()[-1], rf"\Alocal-run: part 2/2 passed, plan [0-9a-f]{{12}}, commit {sha[:12]}\Z")
        self.write("tests/new.txt", "x")
        r = self.run_script("--part", "2/2", CREWKIT_RECORD_OUT=str(out), CREWKIT_RECORD_PART="2/2")
        self.assertIn(f"ran part 2/2 of commit {sha} with uncommitted changes", out.read_text().splitlines())
        self.assertTrue(r.stdout.splitlines()[-1].endswith(f", commit {sha[:12]} with uncommitted changes"))

    def test_a_repository_that_changes_during_the_run_is_no_pass(self):
        out = self.base / "report"
        for rel in ("README.md", "tests/new.txt"):
            with self.subTest(rel=rel):
                r = self.run_script(CREWKIT_RECORD_OUT=str(out), TOUCH=str(self.root / rel))
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertEqual(r.stdout.splitlines()[-1],
                                 "local-run: part 1/1 FAILED: the repository changed during the run")
                self.assertFalse(out.exists())
                self.commit()

    def test_a_bats_file_without_a_test_fails_and_is_named(self):
        self.write("tests/beta.bats", "# @test in a comment is none\nsetup() { :; }\n")
        self.commit()
        out = self.base / "report"
        r = self.run_script(CREWKIT_RECORD_OUT=str(out))
        self.assertEqual(r.returncode, 1)
        self.assertEqual(r.stdout.splitlines()[-1], "local-run: part 1/1 FAILED: bats")
        self.assertIn("no test in tests/beta.bats", r.stdout)
        self.assertFalse(out.exists())

    def test_a_part_with_only_skips_is_no_pass(self):
        tap = self.base / "tap"
        tap.write_text("1..2\nok 1 a # skip no\nok 2 b # skip no\n")
        out = self.base / "report"
        r = self.run_script("--part", "1/1", CREWKIT_RECORD_OUT=str(out), BATS_OUT=str(tap), SKIP="1")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertEqual(r.stdout.splitlines()[-1], "local-run: part 1/1 FAILED: every test was skipped")
        self.assertFalse(out.exists())
        # one test that ran is enough: skips are counted, not judged
        self.assertEqual(self.run_script(BATS_OUT=str(tap)).returncode, 0)


class Report(Tree):
    SHAPE = re.compile(r"(ran|left) [A-Za-z0-9 ._/@:+,-]{1,200}|plan [0-9a-f]{64} [0-9]+/[0-9]+")

    def report(self, *args, **env):
        out = self.base / "record"
        out.write_text("")
        env.update({"CREWKIT_RECORD_PART": args[1]} if args else {})
        r = self.run_script(*args, CREWKIT_RECORD_OUT=str(out), **env)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        lines = out.read_text().splitlines()
        self.assertLessEqual(len(lines), 500)
        for line in lines:
            self.assertRegex(line, r"\A(?:" + self.SHAPE.pattern + r")\Z")
            self.assertFalse([w for w in line.split() if w.startswith("/")], line)
        return lines

    def test_a_whole_run(self):
        lines = self.report()
        self.assertIn("ran bats 1/1 ok 2 skipped 1 files 3", lines)
        self.assertIn("ran unittest 1/1 ok 4 skipped 0 modules 4", lines)
        for name in QUICK:
            self.assertIn(f"ran check {name}", lines)
        left = [line for line in lines if line.startswith("left ")]
        self.assertEqual(len(left), len(self.module().LEFT))
        self.assertIn("left mutation specs: 2 specs, 5 mutants", left)

    def test_only_part_1_names_the_checks_and_what_is_left(self):
        first = self.report("--part", "1/2")
        second = self.report("--part", "2/2")
        self.assertIn("ran check repo-names", first)
        self.assertTrue([line for line in first if line.startswith("left ")])
        self.assertFalse([line for line in second if line.startswith("left ") or line.startswith("ran check")])
        self.assertTrue([line for line in second if " 2/2 " in line])
        self.assertNotIn("check lint-kill", self.order()[self.order().index("shellcheck") + 1:])


class Split(Tree):
    def units(self, m, n):
        return m.split_units(self.root, n)

    def bigger_tree(self):
        table = {}
        for i in range(30):
            self.write(f"tests/test_m{i:02}.py", "")
            table[f"tests/test_m{i:02}.py"] = 5 + i % 7
        table.update({f"check {name}": 0.1 for name in QUICK})
        self.write("tests/local-run-times.json", json.dumps(table))

    def test_every_n_has_each_unit_once_the_same_twice_and_even(self):
        self.bigger_tree()
        m = self.module()
        everything = sorted([*BATS, *[f"tests/{p.name}" for p in (self.root / "tests").glob("test_*.py")],
                             "tools/board/ob"])
        weights = m.unit_weights(self.root)
        heaviest = max(weights.values())
        for n in range(1, 17):
            with self.subTest(n=n):
                parts = self.units(m, n)
                self.assertEqual(len(parts), n)
                self.assertEqual(sorted(u for names, _ in parts for u in names), everything)
                self.assertEqual(parts, self.units(m, n))
                seconds = [s for _, s in parts]
                self.assertLessEqual(max(seconds) - min(seconds), heaviest)

    def test_the_parts_run_what_the_plan_says(self):
        planned = self.run_script("--plan", "2").stdout
        second = planned.split("part 2/2:")[1]
        r = self.run_script("--part", "2/2")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        ran = [line.split(": ok")[0] for line in r.stdout.splitlines() if ": ok" in line]
        for name in ran:
            if name != "bats":
                self.assertIn(name, second)
        self.assertNotIn("repo-names", second)

    def test_it_is_the_rule_of_bats_shards(self):
        self.bigger_tree()
        m = self.module()
        shards = load(self.root / "tools" / "bats-shards.py")
        quick = sum(m.check_weights(self.root).values())
        self.assertEqual(self.units(m, 5), shards.split(m.unit_weights(self.root), 5, {1: quick}))

    def test_the_quick_checks_count_against_part_1(self):
        table = {f"tests/{name}": 1 for name in MODULES}
        table.update({"tools/board/ob": 1, "check shellcheck": 500})
        self.write("tests/local-run-times.json", json.dumps(table))
        m = self.module()
        names, seconds = self.units(m, 2)[0]
        self.assertEqual(names, [])
        self.assertGreater(seconds, 500)

    def test_an_unknown_unit_gets_the_median(self):
        self.write("tests/local-run-times.json", json.dumps(
            {"tests/test_one.py": 10, "tests/test_export.py": 20, "tools/board/ob": 60}))
        self.write("tests/new.bats", "")
        m = self.module()
        weights = m.unit_weights(self.root)
        self.assertEqual(weights["tests/test_repo_names.py"], 20)
        self.assertEqual(weights["new.bats"], 30)
        self.assertEqual(weights["alpha.bats"], 40)

    def test_a_bad_table_stops_the_run(self):
        for text in ("[]", "{\"tests/test_one.py\": 0}", "{\"tests/test_one.py\": true}", "nonsense"):
            with self.subTest(text=text):
                self.write("tests/local-run-times.json", text)
                r = self.run_script()
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertIn("local-run-times.json", r.stderr)
                self.assertEqual(self.traced(), [])


class Signals(Tree):
    def test_int_term_and_hup_stop_a_child_of_a_child_and_leave_nothing(self):
        for sig, code in ((signal.SIGTERM, 143), (signal.SIGINT, 130), (signal.SIGHUP, 129)):
            with self.subTest(sig=sig):
                fifo = self.base / f"fifo{code}"
                os.mkfifo(fifo)
                reader = os.open(fifo, os.O_RDONLY | os.O_NONBLOCK)
                self.addCleanup(os.close, reader)
                out = self.base / "record"
                out.write_text("")
                proc = subprocess.Popen(
                    [sys.executable, str(self.root / "tools" / "local-run.py")], cwd=self.base,
                    env={**self.env, "HANG": str(fifo), "CREWKIT_RECORD_OUT": str(out)},
                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                try:
                    self.assertTrue(select.select([reader], [], [], 30)[0], "the step never started")
                    self.assertEqual(os.read(reader, 100), b"ready\n")
                    proc.send_signal(sig)
                    stdout = proc.communicate(timeout=30)[0]
                finally:
                    if proc.poll() is None:
                        proc.send_signal(signal.SIGTERM)
                        proc.communicate(timeout=30)
                self.assertEqual(proc.returncode, code, stdout)
                # end of file: no process still holds the pipe open for writing
                self.assertTrue(select.select([reader], [], [], 10)[0], "a child of a child is still alive")
                self.assertEqual(os.read(reader, 100), b"")
                self.assertIn("FAILED", stdout.splitlines()[-1])
                self.assertFalse(out.exists())


class ThisRepository(unittest.TestCase):
    """Reading only: a new CI step or job cannot be forgotten."""

    SETUP = ("actions/checkout", "actions/setup-python")

    def test_every_tracked_test_file_is_a_unit_or_named_as_left_out(self):
        if os.path.lexists(ROOT / ".git"):
            files = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z"], capture_output=True, text=True,
                                   check=True).stdout.split("\0")
        else:  # the copy tools/mutate.py runs its mutants in has the files but no .git
            files = []
            for folder, folders, names in os.walk(ROOT):
                folders[:] = [f for f in folders if f not in (".cache", "__pycache__")]
                files += [pathlib.Path(folder, name).relative_to(ROOT).as_posix() for name in names]
        tests = [p for p in files if not p.startswith("tests/fixtures/")
                 and re.search(r"(^|/)(test_[^/]*\.py|[^/]*_test\.py|[^/]*\.bats|[^/]*[-_]test\.sh)$", p)]
        self.assertGreater(len(tests), 100)
        units = self.m.unit_weights(ROOT)
        left = " ".join(entry.report for entry in self.m.LEFT)
        for path in tests:
            with self.subTest(path=path):
                name = path.split("/")[-1] if path.endswith(".bats") and path.count("/") == 1 else path
                self.assertTrue(name in units or str(pathlib.PurePosixPath(path).parent) in units or path in left)

    @classmethod
    def setUpClass(cls):
        cls.m = load(SCRIPT)
        cls.ci = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")

    def jobs(self, text):
        """{job id: its lines}."""
        jobs, current = {}, None
        for line in text.split("\njobs:\n", 1)[1].splitlines():
            found = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
            if found:
                current = found.group(1)
                jobs[current] = []
            elif current:
                jobs[current].append(line)
        return jobs

    def steps(self, lines):
        """[(name or action, [run lines])] of one job."""
        steps, run = [], False
        for line in lines:
            found = re.match(r"^      - (name|uses): (.+?)\s*$", line)
            if found:
                key, value = found.groups()
                steps.append([value.split("@")[0] if key == "uses" else value, []])
                run = False
                continue
            found = re.match(r"^        run: (.*)$", line)
            if found and steps:
                run = found.group(1) == "|"
                if not run:
                    steps[-1][1].append(found.group(1))
                continue
            if run and line.startswith("          "):
                steps[-1][1].append(line.strip())
            elif line.strip():
                run = False
        return steps

    def forgotten(self, text):
        jobs = self.jobs(text)
        covered = set(self.m.RUN_JOBS) | {j for left in self.m.LEFT for j in left.jobs}
        out = [f"job {j}" for j in jobs if j not in covered]
        named = {c.ci_step for c in self.m.CHECKS} | {s for left in self.m.LEFT for s in left.steps} | set(self.m.RUN_STEPS)
        for job in self.m.RUN_JOBS:
            out += [f"{job} step {n}" for n, _ in self.steps(jobs[job]) if n not in named and n not in self.SETUP]
        return out

    def test_what_is_named_as_a_step_is_one(self):
        steps = {n for lines in self.jobs(self.ci).values() for n, _ in self.steps(lines)}
        named = [c.ci_step for c in self.m.CHECKS if c.ci_step] + [s for left in self.m.LEFT for s in left.steps]
        self.assertEqual([n for n in [*named, *self.m.RUN_STEPS] if n not in steps], [])

    def test_the_scrub_is_run_as_ci_runs_it(self):
        steps = dict(self.steps(self.jobs(self.ci)["scrub"]))
        ours = {c.ci_step: [" ".join(c.argv)] for c in self.m.CHECKS if c.name.startswith("scrub-")}
        self.assertEqual({n: run for n, run in steps.items() if n not in self.SETUP}, ours)

    def test_every_job_and_every_step_of_a_job_that_runs_is_run_or_left_out(self):
        self.assertEqual(self.forgotten(self.ci), [])

    def test_a_new_step_or_job_is_noticed(self):
        ci = self.ci.replace("      - name: No mkdir used as a lock\n",
                             "      - name: A new lint\n        run: true\n      - name: No mkdir used as a lock\n")
        ci = ci.replace("      - name: Self-test the scrub rules\n", "      - name: Another scrub\n        run: true\n      - name: Self-test the scrub rules\n")
        ci += "  brand-new:\n    runs-on: x\n"
        self.assertEqual(self.forgotten(ci), ["job brand-new", "lint step A new lint", "scrub step Another scrub"])

    def test_the_lint_commands_are_the_ci_commands(self):
        steps = dict(self.steps(self.jobs(self.ci)["lint"]))
        for check in self.m.CHECKS:
            if check.name in LINTS:
                with self.subTest(check=check.name):
                    self.assertEqual(steps[check.ci_step], [" ".join(check.argv)])

    def test_the_markdown_lint_is_the_pinned_one(self):
        text = (ROOT / "tools" / "lint-markdown.sh").read_text(encoding="utf-8")
        self.assertIn(f"pin={self.m.MARKDOWNLINT}\n", text)

    def test_the_shellcheck_commands_are_the_ci_commands(self):
        steps = self.steps(self.jobs(self.ci)["shell"])
        run = [lines for name, lines in steps if name.startswith("shellcheck")]
        self.assertEqual(len(run), 1)
        self.assertEqual(self.m.SHELLCHECK.splitlines(), [line for line in run[0] if not line.startswith("#")])

    def test_every_key_of_the_times_table_is_a_unit_that_exists(self):
        table = json.loads((ROOT / "tests" / "local-run-times.json").read_text(encoding="utf-8"))
        known = set(self.m.unit_weights(ROOT)) | {f"check {c.name}" for c in self.m.CHECKS}
        known -= {p.name for p in (ROOT / "tests").glob("*.bats")}
        self.assertEqual(sorted(set(table) - known), [])


if __name__ == "__main__":
    unittest.main()
