"""Tests for tools/lint-locks.py: a new mkdir used as a lock is refused."""
import contextlib
import importlib.util
import io
import pathlib
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "tools" / "lint-locks.py"


def load():
    spec = importlib.util.spec_from_file_location("lint_locks", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class LintLocks(unittest.TestCase):
    def run_on(self, text, name="x.sh"):
        path = pathlib.Path(tempfile.mkdtemp()) / name
        path.write_text(text)
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = load().main([str(path)])
        return rc, out.getvalue()

    def test_a_mkdir_whose_status_decides_is_refused(self):
        for line in (
            'if ! mkdir "$d" 2>/dev/null; then exit; fi',
            'if mkdir "$d"; then :; fi',
            'until mkdir "$reap" 2>/dev/null; do sleep 1; done',
            'while ! /bin/mkdir "$d"; do sleep 1; done',
            'mkdir "$d" 2>/dev/null || return 1',
            'x=1; mkdir -m 700 "$d" && held=1',
            'elif command mkdir -- "$d"; then :',
        ):
            with self.subTest(line=line):
                rc, out = self.run_on("#!/bin/sh\n" + line + "\n")
                self.assertEqual(rc, 1)
                self.assertIn(":2:", out)

    def test_other_mkdirs_pass(self):
        for line in (
            'mkdir -p "$d" || exit 1',
            'mkdir -pm 700 "$d" || exit 1',
            'mkdir --parents "$d" && cd "$d"',
            '(umask 077 && mkdir -p "$d") || return 0',
            'mkdir "$a" "$b"',
            '# if ! mkdir "$d"; then',
            'echo "$d"  # mkdir "$d" || exit',
            'mkdir "$d" || return 1  # not-a-lock: a name of this run\'s own',
            'rmdir "$d" || true',
        ):
            with self.subTest(line=line):
                self.assertEqual(self.run_on("#!/bin/sh\n" + line + "\n"), (0, ""))

    def test_an_allow_comment_needs_a_reason(self):
        rc, _ = self.run_on('mkdir "$d" || exit  # not-a-lock:\n')
        self.assertEqual(rc, 1)

    def test_an_extensionless_shell_script_is_read(self):
        rc, _ = self.run_on('#!/usr/bin/env bash\nmkdir "$d" || exit\n', name="hook")
        self.assertEqual(rc, 1)

    def test_a_missing_path_is_an_error(self):
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(load().main(["/nonexistent/x.sh"]), 2)

    def test_the_tree_is_clean(self):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            rc = load().main([])
        self.assertEqual((rc, out.getvalue()), (0, ""))

    def test_a_tree_without_git_is_walked(self):
        root = pathlib.Path(tempfile.mkdtemp())
        (root / "lib").mkdir()
        (root / "lib" / "x.sh").write_text("if ! mkdir /tmp/l; then :; fi\n")
        (root / "lib" / "ok.sh").write_text("mkdir -p /tmp/d\n")
        mod = load()
        mod.REPO = root
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = mod.main([])
        self.assertEqual((rc, out.getvalue().count("\n")), (1, 1))
        self.assertIn("lib/x.sh:1:", out.getvalue())


if __name__ == "__main__":
    unittest.main()
