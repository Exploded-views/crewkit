"""Tests for tools/lint-kill.py: no direct os.kill / os.killpg, and no mocked Popen without a mocked kill.

Every fixture is source text written to a temp file and only parsed by the lint: nothing here runs it
and nothing here signals a process."""
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
LINT = ROOT / "tools" / "lint-kill.py"


class LintCase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = pathlib.Path(tmp.name)

    def write(self, name, text):
        path = self.tmp / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path

    def lint(self, *args, cwd=None):
        return subprocess.run([sys.executable, str(LINT), *map(str, args)], capture_output=True, text=True,
                              cwd=cwd or self.tmp)

    def findings(self, result, path):
        """The (line, message) pairs printed for PATH."""
        out = []
        for line in result.stdout.splitlines():
            m = re.match(re.escape(str(path)) + r":(\d+): (.+)$", line)
            if m:
                out.append((int(m.group(1)), m.group(2)))
        return out

    def assertClean(self, source):
        path = self.write("clean.py", source)
        r = self.lint(path)
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""), source)

    def assertFlagged(self, source, lines):
        path = self.write("flagged.py", source)
        r = self.lint(path)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr + "\n" + source)
        self.assertEqual([n for n, _ in self.findings(r, path)], lines, r.stdout)
        self.assertEqual(len(r.stdout.splitlines()), len(lines), r.stdout)


class DirectKill(LintCase):
    def test_a_call_to_os_kill_is_a_finding(self):
        self.assertFlagged("import os\nos.kill(5, 0)\n", [2])

    def test_a_call_to_os_killpg_is_a_finding(self):
        self.assertFlagged("import os\nos.killpg(5, 9)\n", [2])

    def test_a_plain_reference_is_a_finding(self):
        self.assertFlagged("import os\nsend = os.kill\ngroup = os.killpg\n", [2, 3])

    def test_a_reference_passed_as_an_argument_is_a_finding(self):
        self.assertFlagged("import os\nrun(os.kill)\n", [2])

    def test_from_os_import_kill_is_a_finding(self):
        self.assertFlagged("from os import kill\n", [1])

    def test_from_os_import_killpg_is_a_finding(self):
        self.assertFlagged("from os import killpg\n", [1])

    def test_from_os_import_with_an_alias_or_a_list_is_a_finding(self):
        self.assertFlagged("from os import getpid, kill as k\n", [1])
        self.assertFlagged("from os import (\n    getpid,\n    killpg as group,\n)\n", [3])

    def test_import_os_as_another_name_is_followed(self):
        self.assertFlagged("import os as x\nx.kill(5, 0)\nx.killpg(5, 9)\n", [2, 3])

    def test_a_use_through_another_modules_os_attribute_is_a_finding(self):
        self.assertFlagged("import m\nm.os.kill(5, 0)\nm.os.killpg(5, 9)\n", [2, 3])

    def test_an_import_of_kill_from_another_module_is_clean(self):
        self.assertClean("from signal import kill\nfrom mod import killpg, kill as k\n")

    def test_a_star_import_from_os_is_a_finding(self):
        self.assertFlagged("from os import *\n", [1])

    def test_the_posix_module_counts_like_os(self):
        self.assertFlagged("import posix\nposix.kill(5, 0)\n", [2])
        self.assertFlagged("import posix as p\np.killpg(5, 9)\n", [2])
        self.assertFlagged("from posix import kill\n", [1])
        self.assertFlagged("from posix import *\n", [1])

    def test_a_call_inside_a_function_or_a_class_is_a_finding(self):
        self.assertFlagged("import os\n\n\nclass A:\n    def f(self):\n        os.kill(5, 0)\n", [6])

    def test_each_use_is_its_own_finding(self):
        self.assertFlagged("import os\nos.kill(5, 0)\nos.kill(6, 0)\n", [2, 3])

    def test_the_message_says_what_to_use_instead(self):
        path = self.write("a.py", "import os\nos.kill(5, 0)\n")
        r = self.lint(path)
        self.assertEqual(r.returncode, 1)
        [(n, message)] = self.findings(r, path)
        self.assertIn("safe_kill", message)

    def test_the_helper_and_other_kills_are_not_findings(self):
        self.assertClean(
            "import safe_kill\nsafe_kill.kill_process(5, 15)\nsafe_kill.kill_group(5, 15)\n"
            "proc.kill()\nproc.send_signal(15)\nkill = 3\nos = None\nother.kill(5, 0)\n")

    def test_a_patch_by_name_is_not_a_finding(self):
        self.assertClean(
            "import os\nfrom unittest import mock\n"
            "with mock.patch('os.kill'), mock.patch('os.killpg'):\n    pass\n"
            "with mock.patch.object(os, 'kill'), mock.patch.object(os, 'killpg'):\n    pass\n")

    def test_the_allow_list_names_the_helper_and_the_scope_module(self):
        for name in ("safe_kill.py", "signal_scope.py"):
            with self.subTest(name=name):
                r = self.lint(ROOT / "tools" / name)
                self.assertEqual((r.returncode, r.stdout), (0, ""), r.stderr)

    def test_the_same_file_name_outside_the_repo_is_not_allowed(self):
        for name in ("safe_kill.py", "signal_scope.py"):
            with self.subTest(name=name):
                path = self.write("elsewhere/" + name, "import os\nos.kill(5, 0)\n")
                r = self.lint(path)
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertEqual([n for n, _ in self.findings(r, path)], [2])

    def test_a_file_that_does_not_parse_is_a_finding_not_a_skip(self):
        path = self.write("broken.py", "def f(:\n    pass\n")
        r = self.lint(path)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(len(self.findings(r, path)), 1, r.stdout)

    def test_a_directory_is_walked_and_only_py_files_are_read(self):
        bad = self.write("tree/sub/bad.py", "import os\nos.kill(5, 0)\n")
        self.write("tree/sub/notes.txt", "os.kill(5, 0)\n")
        self.write("tree/sub/run.sh", "os.kill(5, 0)\n")
        self.write("tree/ok.py", "x = 1\n")
        r = self.lint(self.tmp / "tree")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual([n for n, _ in self.findings(r, bad)], [2])
        self.assertEqual(len(r.stdout.splitlines()), 1, r.stdout)

    def test_findings_from_several_files_are_all_printed(self):
        a = self.write("a.py", "import os\nos.kill(5, 0)\n")
        b = self.write("b.py", "from os import killpg\n")
        r = self.lint(a, b)
        self.assertEqual(r.returncode, 1)
        self.assertEqual(len(self.findings(r, a)), 1, r.stdout)
        self.assertEqual(len(self.findings(r, b)), 1, r.stdout)


class MockedLauncher(LintCase):
    def test_a_with_patch_of_popen_without_a_kill_patch_is_a_finding(self):
        self.assertFlagged(
            "from unittest import mock\n\n\ndef test_x():\n"
            "    with mock.patch('subprocess.Popen'):\n        run()\n", [5])

    def test_patch_object_of_popen_is_a_finding(self):
        self.assertFlagged(
            "from unittest import mock\n\n\ndef test_x():\n"
            "    with mock.patch.object(mod.subprocess, 'Popen', fake):\n        run()\n", [5])

    def test_an_assignment_to_popen_is_a_finding(self):
        self.assertFlagged("def test_x():\n    mod.subprocess.Popen = fake\n    run()\n", [2])

    def test_a_decorator_patching_popen_is_a_finding(self):
        path = self.write(
            "d.py", """from unittest import mock


@mock.patch('mod.subprocess.Popen')
def test_x(popen):
    run()
""")
        r = self.lint(path)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(len(self.findings(r, path)), 1, r.stdout)

    def test_a_method_in_a_class_is_checked_like_a_function(self):
        self.assertFlagged(
            "from unittest import mock\n\n\nclass T:\n    def test_x(self):\n"
            "        with mock.patch('subprocess.Popen'):\n            run()\n", [6])

    def test_a_patch_stored_with_a_statement_is_a_finding(self):
        self.assertFlagged(
            "from unittest import mock\n\n\ndef test_x():\n    p = mock.patch('subprocess.Popen')\n    p.start()\n",
            [5])

    def test_a_kill_patch_in_the_same_function_clears_it(self):
        for kill in ("mock.patch('os.kill')", "mock.patch('os.killpg')",
                     "mock.patch('safe_kill.kill_process')", "mock.patch('safe_kill.kill_group')",
                     "mock.patch.object(os, 'kill')", "mock.patch.object(os, 'killpg')",
                     "mock.patch.object(safe_kill, 'kill_process')", "mock.patch.object(safe_kill, 'kill_group')"):
            with self.subTest(kill=kill):
                self.assertClean(
                    "import os\nfrom unittest import mock\n\n\ndef test_x():\n"
                    f"    with mock.patch('subprocess.Popen'), {kill}:\n        run()\n")

    def test_the_kill_patch_may_come_before_the_popen_patch_or_on_another_line(self):
        self.assertClean(
            "import os\nfrom unittest import mock\n\n\ndef test_x():\n"
            "    with mock.patch.object(os, 'killpg'):\n"
            "        with mock.patch.object(mod.subprocess, 'Popen', fake):\n            run()\n")

    def test_a_decorator_kill_patch_clears_a_with_popen_patch(self):
        self.assertClean(
            """from unittest import mock


@mock.patch('os.killpg')
def test_x(killpg):
    with mock.patch('subprocess.Popen'):
        run()
""")

    def test_a_kill_patch_in_another_function_does_not_clear_it(self):
        self.assertFlagged(
            "from unittest import mock\n\n\ndef test_a():\n    with mock.patch('os.kill'):\n        run()\n\n\n"
            "def test_b():\n    with mock.patch('subprocess.Popen'):\n        run()\n", [10])

    def test_a_bare_patch_name_is_recognised(self):
        self.assertFlagged(
            "from unittest.mock import patch\n\n\ndef t():\n    with patch('subprocess.Popen'):\n        run()\n", [5])
        self.assertClean(
            "from unittest.mock import patch\n\n\ndef t():\n"
            "    with patch('subprocess.Popen'), patch('os.killpg'):\n        run()\n")

    def test_a_kill_patch_in_an_enclosing_function_or_the_module_clears_it(self):
        self.assertClean(
            "from unittest import mock\n\n\ndef outer():\n    with mock.patch('os.kill'):\n"
            "        def inner():\n            with mock.patch('subprocess.Popen'):\n                run()\n"
            "        inner()\n")
        self.assertClean(
            "from unittest import mock\n\nmock.patch('os.kill').start()\n\n\n"
            "def t():\n    with mock.patch('subprocess.Popen'):\n        run()\n")

    def test_findings_of_both_kinds_come_in_line_order(self):
        self.assertFlagged(
            "import os\nfrom unittest import mock\n\n\ndef t():\n    with mock.patch('subprocess.Popen'):\n"
            "        os.kill(5, 0)\n", [6, 7])

    def test_a_mock_of_the_whole_subprocess_module_is_a_finding(self):
        self.assertFlagged(
            "from unittest import mock\n\n\ndef test_x():\n    with mock.patch('mod.subprocess'):\n        run()\n", [5])
        self.assertFlagged(
            "from unittest import mock\n\n\ndef test_x():\n"
            "    with mock.patch.object(mod, 'subprocess'):\n        run()\n", [5])

    def test_setattr_of_popen_is_a_finding_unless_it_restores_popen(self):
        self.assertFlagged("def t():\n    setattr(mod.subprocess, 'Popen', fake)\n", [2])
        self.assertClean("def t():\n    setattr(mod.subprocess, 'Popen', subprocess.Popen)\n")
        self.assertClean("def t():\n    setattr(mod, 'other', fake)\n    setattr(mod)\n")

    def test_an_assignment_whose_value_is_popen_itself_is_no_mock(self):
        self.assertClean(
            "import subprocess\n\n\nclass A:\n    def setUp(self):\n        self.Popen = subprocess.Popen\n")

    def test_a_simple_alias_of_patch_is_followed(self):
        head = "from unittest.mock import patch as p\n\n\ndef t():\n"
        self.assertFlagged(head + "    with p('subprocess.Popen'):\n        run()\n", [5])
        self.assertFlagged(head + "    with p.object(mod, 'Popen'):\n        run()\n", [5])
        self.assertClean(head + "    with p('subprocess.Popen'), p('os.killpg'):\n        run()\n")

    def test_a_class_decorator_kill_patch_counts_only_inside_that_class(self):
        path = self.write("c.py", """from unittest import mock


@mock.patch('os.kill')
class A:
    def test_x(self):
        with mock.patch('subprocess.Popen'):
            run()


class B:
    def test_y(self):
        with mock.patch('subprocess.Popen'):
            run()
""")
        r = self.lint(path)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual([n for n, _ in self.findings(r, path)], [13], r.stdout)

    def test_a_kill_patch_must_target_os_or_safe_kill(self):
        for kill in ("mock.patch('subprocess.Popen.kill')", "mock.patch.object(proc, 'kill')",
                     "mock.patch('mod.kill')", "mock.patch('kill')", "mock.patch.object(mod.proc, 'killpg')",
                     "mock.patch.object(make(), 'kill')"):
            with self.subTest(kill=kill):
                self.assertFlagged(
                    "import os\nfrom unittest import mock\n\n\ndef test_x():\n"
                    f"    with mock.patch('subprocess.Popen'), {kill}:\n        run()\n", [6])

    def test_a_kill_patch_on_an_alias_an_attribute_or_posix_clears_it(self):
        for kill in ("mock.patch('mod.os.killpg')", "mock.patch('tools.safe_kill.kill_group')",
                     "mock.patch('posix.kill')", "mock.patch.object(m.os, 'kill')",
                     "mock.patch.object(m.safe_kill, 'kill_process')", "mock.patch.object(x, 'killpg')",
                     "mock.patch.object(posix, 'kill')",
                     "mock.patch.object(safe_kill, 'kill_group', wraps=safe_kill.kill_group)"):
            with self.subTest(kill=kill):
                self.assertClean(
                    "import os as x\nfrom unittest import mock\n\n\ndef test_x():\n"
                    f"    with mock.patch('subprocess.Popen'), {kill}:\n        run()\n")

    def test_a_kill_patch_of_a_different_name_does_not_clear_it(self):
        self.assertFlagged(
            "from unittest import mock\n\n\ndef test_x():\n"
            "    with mock.patch('subprocess.Popen'), mock.patch('os.getpid'), mock.patch('mod.killer'):\n"
            "        run()\n", [5])

    def test_a_function_that_does_not_patch_popen_is_clean(self):
        self.assertClean(
            "from unittest import mock\n\n\ndef test_x():\n    with mock.patch('subprocess.run'):\n        run()\n"
            "    with mock.patch('mod.Popener'):\n        run()\n    with mock.patch('os.kill'):\n        run()\n")

    def test_using_popen_for_real_is_clean(self):
        self.assertClean("import subprocess\n\n\ndef f():\n    return subprocess.Popen(['true'])\n")

    def test_the_message_names_the_missing_kill_patch(self):
        path = self.write("m.py", "from unittest import mock\n\n\ndef t():\n    mock.patch('subprocess.Popen')\n")
        r = self.lint(path)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        [(n, message)] = self.findings(r, path)
        self.assertIn("Popen", message)
        self.assertIn("kill", message)


class Usage(LintCase):
    def test_an_unknown_option_exits_2(self):
        r = self.lint("--bogus")
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertEqual(r.stdout, "")
        self.assertIn("usage", r.stderr)

    def test_a_missing_path_exits_2(self):
        r = self.lint(self.tmp / "no-such-file.py")
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertEqual(r.stdout, "")
        self.assertIn("no-such-file.py", r.stderr)

    def test_a_missing_path_among_good_ones_still_exits_2(self):
        good = self.write("good.py", "x = 1\n")
        r = self.lint(good, self.tmp / "no-such-file.py")
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)


class Repository(LintCase):
    def test_the_real_repository_has_no_finding(self):
        r = self.lint(cwd=ROOT)
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))

    def test_the_default_scan_does_not_depend_on_the_working_directory(self):
        r = self.lint(cwd=self.tmp)
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))

    def checkout(self, git):
        """A tree with its own copy of the lint under tools/ and one bad file: the default scan reads
        the tree the lint is in. With GIT, it is a git checkout whose index lists the files."""
        root = self.tmp / "checkout"
        (root / "tools").mkdir(parents=True)
        shutil.copy(LINT, root / "tools" / "lint-kill.py")
        self.write("checkout/bad.py", "import os\nos.kill(5, 0)\n")
        self.write("checkout/sub/ok.py", "x = 1\n")
        if git:
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            subprocess.run(["git", "add", "."], cwd=root, check=True)
        return root

    def scan(self, root):
        return subprocess.run([sys.executable, str(root / "tools" / "lint-kill.py")], capture_output=True,
                              text=True, cwd=self.tmp)

    def test_the_same_file_name_elsewhere_in_the_repo_is_not_allowed(self):
        # The copied lint's repository is the copy, so tools/NAME is the allowed path and elsewhere/NAME is
        # a same-named file inside the repository: only the second is a finding.
        root = self.checkout(git=False)
        allowed, elsewhere = [], []
        for name in ("safe_kill.py", "signal_scope.py"):
            allowed.append(self.write("checkout/tools/" + name, "import os\nos.kill(5, 0)\n"))
            elsewhere.append(self.write("checkout/elsewhere/" + name, "import os\nos.kill(5, 0)\n"))
        r = subprocess.run([sys.executable, str(root / "tools" / "lint-kill.py"), *map(str, allowed + elsewhere)],
                           capture_output=True, text=True, cwd=self.tmp)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        for path in elsewhere:
            self.assertEqual([n for n, _ in self.findings(r, path)], [2], r.stdout)
        for path in allowed:
            self.assertEqual(self.findings(r, path), [], r.stdout)
        self.assertEqual(len(r.stdout.splitlines()), 2, r.stdout)

    def test_the_default_scan_of_a_checkout_reads_the_tracked_files_as_repo_relative_paths(self):
        r = self.scan(self.checkout(git=True))
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(len(r.stdout.splitlines()), 1, r.stdout)
        self.assertRegex(r.stdout, r"^bad\.py:2: ")

    def test_the_default_scan_of_a_checkout_leaves_an_untracked_file_alone(self):
        root = self.checkout(git=True)
        subprocess.run(["git", "rm", "-q", "--cached", "bad.py"], cwd=root, check=True)
        r = self.scan(root)
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))

    def test_the_default_scan_outside_a_checkout_walks_the_tree(self):
        r = self.scan(self.checkout(git=False))
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(len(r.stdout.splitlines()), 1, r.stdout)
        self.assertRegex(r.stdout, r"^bad\.py:2: ")


if __name__ == "__main__":
    unittest.main()
