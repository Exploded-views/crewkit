"""Tests for check_bats_negation in tools/lint-skills.py: a bare mid-body `! cmd` asserts nothing."""
import importlib.util
import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "tools" / "lint-skills.py"


def load():
    spec = importlib.util.spec_from_file_location("lint_skills", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class CheckBatsNegation(unittest.TestCase):
    def check(self, files, track=True):
        lint = load()
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        root = pathlib.Path(d.name)
        subprocess.run(["git", "init", "-q", str(root)], check=True)
        for rel, text in files.items():
            (root / rel).parent.mkdir(parents=True, exist_ok=True)
            (root / rel).write_text(text)
        if track:
            subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
        lint.ROOT = root
        lint.errors.clear()
        lint.check_bats_negation()
        return lint.errors

    def bats(self, text):
        return self.check({"tests/t.bats": text})

    def test_a_mid_test_bang_is_refused_with_its_line(self):
        errs = self.bats('@test "a" {\n  ! grep -q x f\n  true\n}\n')
        self.assertEqual(len(errs), 1, errs)
        self.assertIn("t.bats", errs[0])
        self.assertIn("line 2:", errs[0])

    def test_a_bang_as_the_last_line_passes(self):
        self.assertEqual(self.bats('@test "a" {\n  true\n  ! grep -q x f\n}\n'), [])

    def test_a_bang_with_an_or_handler_passes(self):
        self.assertEqual(self.bats('@test "a" {\n  ! grep -q x f || false\n  true\n}\n'), [])
        text = (
            '@test "b" {\n'
            '  for n in 1 2; do\n'
            '    ! ok "$n" || { echo bad; return 1; }\n'
            '  done\n'
            '  true\n'
            '}\n'
        )
        self.assertEqual(self.bats(text), [])

    def test_a_bang_inside_a_loop_or_if_is_refused(self):
        text = (
            '@test "a" {\n'
            '  for n in 1 2; do\n'
            '    ! grep -q x f\n'
            '  done\n'
            '}\n'
        )
        errs = self.bats(text)
        self.assertEqual(len(errs), 1, errs)
        self.assertIn("line 3:", errs[0])

    def test_a_mid_function_bang_is_refused(self):
        errs = self.bats('check() {\n  ! grep -q x f\n  true\n}\n')
        self.assertEqual(len(errs), 1, errs)
        self.assertIn("line 2:", errs[0])

    def test_comments_and_blank_lines_do_not_count(self):
        self.assertEqual(self.bats('@test "a" {\n  true\n  ! grep -q x f\n\n  # note\n}\n'), [])
        self.assertEqual(self.bats('@test "b" {\n  # ! grep -q x f\n  true\n}\n'), [])

    def test_run_bang_and_a_bang_inside_a_word_pass(self):
        text = (
            '@test "a" {\n'
            '  run ! grep -q x f\n'
            '  [ "$a" != "$b" ]\n'
            '  true\n'
            '}\n'
        )
        self.assertEqual(self.bats(text), [])

    def test_only_tracked_bats_files_under_tests_count(self):
        bad = '@test "a" {\n  ! grep -q x f\n  true\n}\n'
        lint_files = {"tests/u.bats": bad}
        self.assertEqual(self.check(lint_files, track=False), [])
        self.assertEqual(self.check({"tests/x.sh": bad}), [])

    def test_the_real_tree_is_clean(self):
        lint = load()
        lint.ROOT = pathlib.Path(__file__).resolve().parent.parent
        lint.errors.clear()
        lint.check_bats_negation()
        self.assertEqual(lint.errors, [])


if __name__ == "__main__":
    unittest.main()
