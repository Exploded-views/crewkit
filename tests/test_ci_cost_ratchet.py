"""Tests for tools/ci-cost-ratchet.py: CI job cost may only stay equal or go down."""
import json
import os
import pathlib
import stat
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "tools" / "ci-cost-ratchet.py"
PREFIX = "ci-cost-ratchet: "


class Ratchet(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = pathlib.Path(tmp.name)
        self.budget = self.dir / "budget.json"
        self.measured = self.dir / "measured.json"

    def put(self, path, data):
        """Write bytes or str as they are; dump anything else as compact JSON."""
        if isinstance(data, bytes):
            path.write_bytes(data)
        else:
            path.write_text(data if isinstance(data, str) else json.dumps(data), encoding="utf-8")

    def both(self, budget, measured):
        self.put(self.budget, budget)
        self.put(self.measured, measured)

    def tool(self, *args, timeout=30):
        return subprocess.run(
            [sys.executable, "-I", str(SCRIPT), *map(str, args)],
            capture_output=True, text=True, encoding="utf-8", cwd=self.dir, timeout=timeout,
        )

    def ratchet(self, *flags):
        return self.tool(self.budget, self.measured, *flags)

    def assert_clean(self, result, lines=()):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), list(lines))
        self.assertEqual(result.stderr, "")

    def assert_findings(self, result, findings):
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [*findings, f"{len(findings)} finding(s)"])
        self.assertEqual(result.stderr, "")

    def assert_refused(self, result):
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertTrue(result.stderr.startswith(PREFIX), repr(result.stderr))
        self.assertTrue(result.stderr.endswith("\n"), repr(result.stderr))
        self.assertEqual(len(result.stderr[:-1].splitlines()), 1, repr(result.stderr))
        self.assertEqual(result.stdout, "")

    def snapshot(self, path):
        """Pin an old mtime, so that any later write shows."""
        os.utime(path, ns=(1_000_000_000, 1_000_000_000))
        info = path.stat()
        return path.read_bytes(), info.st_mtime_ns, info.st_ino

    def assert_untouched(self, path, before):
        info = path.stat()
        self.assertEqual((path.read_bytes(), info.st_mtime_ns, info.st_ino), before)

    def test_equal_or_lower_cost_passes(self):
        self.both({"lint": 60, "unit": 120.5}, {"unit": 100, "lint": 60})
        before = self.snapshot(self.budget)
        self.assert_clean(self.ratchet())
        # Without --tighten an improvement is never written back.
        self.assert_untouched(self.budget, before)

    def test_over_budget_is_a_finding(self):
        self.both({"unit": 120}, {"unit": 121})
        self.assert_findings(self.ratchet(), ["over: unit: measured 121 > budget 120"])

    def test_job_missing_from_either_file_is_a_finding(self):
        self.both({"kept": 10, "gone": 10}, {"kept": 10, "new": 5})
        self.assert_findings(self.ratchet(), ["not-measured: gone", "no-budget: new"])

    def test_findings_are_sorted_by_job_across_kinds(self):
        self.both({"d": 1, "b": 10, "c": 10}, {"d": 2, "c": 10, "a": 1})
        self.assert_findings(self.ratchet(), [
            "no-budget: a",
            "not-measured: b",
            "over: d: measured 2 > budget 1",
        ])

    def test_integers_print_as_integers_and_others_as_repr(self):
        self.both('{"a": 120.0, "b": 0.1}', '{"a": 130.0, "b": 0.30000000000000004}')
        self.assert_findings(self.ratchet(), [
            "over: a: measured 130 > budget 120",
            "over: b: measured 0.30000000000000004 > budget 0.1",
        ])

    def test_wrong_usage_or_unknown_option_is_refused(self):
        self.both({"a": 1}, {"a": 1})
        before = self.snapshot(self.budget)
        cases = {
            "no arguments": (),
            "one file": (self.budget,),
            "three files": (self.budget, self.measured, self.measured),
            "unknown option": (self.budget, self.measured, "--bogus"),
            "unknown option with --tighten": (self.budget, self.measured, "--tighten", "--bogus"),
            "only the flag": ("--tighten",),
        }
        for label, args in cases.items():
            with self.subTest(label):
                self.assert_refused(self.tool(*args))
                self.assert_untouched(self.budget, before)

    def test_unreadable_file_is_refused(self):
        a_directory = self.dir / "a-directory"
        a_directory.mkdir()
        good = self.dir / "good.json"
        self.put(good, {"a": 1})
        for bad in (self.dir / "absent.json", a_directory):
            with self.subTest(side="budget", path=bad.name):
                self.assert_refused(self.tool(bad, good))
            with self.subTest(side="measured", path=bad.name):
                self.assert_refused(self.tool(good, bad))

    def test_bad_document_is_refused_on_either_side(self):
        cases = {
            "empty file": b"",
            "not JSON": b"{a: 1}",
            "trailing text": b'{"a": 1} x',
            "not UTF-8": b'{"\xff": 1}',
            "UTF-16": '{"a": 1}'.encode("utf-16"),
            "array": b'[["a", 1]]',
            "number": b"1",
            "string": b'"a"',
            "null": b"null",
            "empty object": b"{}",
            "empty job name": b'{"": 1}',
            "duplicate key, same value": b'{"a": 1, "a": 1}',
            "duplicate key, new value": b'{"a": 2, "b": 1, "a": 1}',
            "duplicate key, escaped spelling": b'{"a": 1, "\\u0061": 1}',
        }
        for label, data in cases.items():
            for side in ("budget", "measured"):
                with self.subTest(label, side=side):
                    self.both({"a": 1}, {"a": 1})
                    self.put(getattr(self, side), data)
                    self.assert_refused(self.ratchet())

    def test_bad_value_is_refused_on_either_side(self):
        values = ("true", "false", '"1"', "null", "[1]", "[]", '{"s": 1}', "{}",
                  "0", "0.0", "-0.0", "-1", "-0.5", "NaN", "Infinity", "-Infinity", "1e999")
        for value in values:
            for side in ("budget", "measured"):
                with self.subTest(value=value, side=side):
                    self.both({"a": 1, "b": 1}, {"a": 1, "b": 1})
                    self.put(getattr(self, side), '{"a": 1, "b": %s}' % value)
                    self.assert_refused(self.ratchet())

    def test_job_names_cannot_add_lines_or_raw_control_characters(self):
        hostile = ["a\nover: forged", "b\x1b[31m", "c\r\td", "e\x00\x7f\x85", "f g h"]
        over, only_budget, only_measured = hostile[:2], hostile[2:4], hostile[4:]
        self.both({name: 1 for name in over + only_budget},
                  {name: 2 for name in over + only_measured})
        result = self.ratchet()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assert_printable(result.stdout)
        lines = result.stdout[:-1].split("\n")
        self.assertEqual([line.split(":")[0] for line in lines[:-1]],
                         ["over", "over", "not-measured", "not-measured", "no-budget"], lines)
        self.assertEqual(lines[-1], "5 finding(s)")

        self.both({name: 2 for name in hostile}, {name: 1 for name in hostile})
        result = self.ratchet("--tighten")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_printable(result.stdout)
        lines = result.stdout[:-1].split("\n")
        self.assertEqual(len(lines), len(hostile), lines)
        self.assertTrue(all(line.startswith("tightened: ") for line in lines), lines)
        # Escaping is for display only: the names in the file do not change.
        self.assertEqual(json.loads(self.budget.read_text(encoding="utf-8")),
                         {name: 1 for name in hostile})

    def assert_printable(self, text):
        self.assertTrue(text.endswith("\n"), repr(text))
        raw = [c for c in text.replace("\n", "") if ord(c) < 32 or 127 <= ord(c) < 160
               or c in "  "]
        self.assertEqual(raw, [], repr(text))

    def test_tighten_lowers_only_improved_budgets_and_keeps_key_order(self):
        self.both({"zeta": 100, "mid": 50, "alpha": 30.5},
                  {"alpha": 20.25, "mid": 50, "zeta": 90.0})
        measured_before = self.snapshot(self.measured)
        self.assert_clean(self.ratchet("--tighten"), [
            "tightened: alpha: 30.5 -> 20.25",
            "tightened: zeta: 100 -> 90",
        ])
        text = self.budget.read_text(encoding="utf-8")
        written = json.loads(text)
        self.assertEqual(list(written), ["zeta", "mid", "alpha"])
        self.assertEqual(written, {"zeta": 90, "mid": 50, "alpha": 20.25})
        self.assertEqual(text, json.dumps(json.loads(text), indent=2) + "\n")
        self.assert_untouched(self.measured, measured_before)

    def test_tighten_replaces_the_file_and_keeps_its_permission_bits(self):
        for mode in (0o640, 0o604):
            with self.subTest(mode=oct(mode)):
                self.both({"a": 10}, {"a": 9})
                os.chmod(self.budget, mode)
                # A second link keeps the old inode: an in-place write would change it too.
                old = self.dir / f"old-{mode:o}.json"
                os.link(self.budget, old)
                old_bytes = old.read_bytes()
                names = sorted(os.listdir(self.dir))
                self.assert_clean(self.ratchet("--tighten"), ["tightened: a: 10 -> 9"])
                self.assertEqual(json.loads(self.budget.read_text(encoding="utf-8")), {"a": 9})
                self.assertEqual(stat.S_IMODE(self.budget.stat().st_mode), mode)
                self.assertEqual(old.read_bytes(), old_bytes)
                self.assertEqual(sorted(os.listdir(self.dir)), names, "temp file left behind")

    def test_tighten_with_nothing_to_improve_does_not_rewrite(self):
        # Not in the tool's output format, so a rewrite would change the bytes too.
        self.both('{"a":10,   "b":2.0}', {"a": 10, "b": 2})
        before = self.snapshot(self.budget)
        self.assert_clean(self.ratchet("--tighten"))
        self.assert_untouched(self.budget, before)

    def test_tighten_with_any_finding_leaves_the_budget_untouched(self):
        cases = {
            "over": ({"better": 10, "x": 10}, {"better": 5, "x": 11},
                     "over: x: measured 11 > budget 10"),
            "no-budget": ({"better": 10}, {"better": 5, "x": 1}, "no-budget: x"),
            "not-measured": ({"better": 10, "x": 1}, {"better": 5}, "not-measured: x"),
        }
        for label, (budget, measured, finding) in cases.items():
            with self.subTest(label):
                self.both(budget, measured)
                before = self.snapshot(self.budget)
                self.assert_findings(self.ratchet("--tighten"), [finding])
                self.assert_untouched(self.budget, before)

    def test_tighten_refuses_a_symlinked_budget(self):
        target = self.dir / "target.json"
        self.put(self.measured, {"a": 5})
        for label, measured in (("improves", 5), ("nothing improves", 10)):
            with self.subTest(label):
                self.put(target, {"a": 10})
                self.put(self.measured, {"a": measured})
                if not self.budget.is_symlink():
                    self.budget.symlink_to(target.name)
                before = self.snapshot(target)
                names = sorted(os.listdir(self.dir))
                self.assert_refused(self.ratchet("--tighten"))
                self.assertTrue(self.budget.is_symlink())
                self.assertEqual(os.readlink(self.budget), target.name)
                self.assert_untouched(target, before)
                self.assertEqual(sorted(os.listdir(self.dir)), names)

    def test_tighten_never_writes_the_measured_file(self):
        self.both({"a": 10}, '{"a":3}')
        os.chmod(self.measured, 0o444)
        before = self.snapshot(self.measured)
        self.assert_clean(self.ratchet("--tighten"), ["tightened: a: 10 -> 3"])
        self.assert_untouched(self.measured, before)
        self.assertEqual(stat.S_IMODE(self.measured.stat().st_mode), 0o444)

    def test_tighten_that_cannot_rewrite_the_budget_is_refused(self):
        self.both({"a": 10}, {"a": 9})
        before = self.snapshot(self.budget)
        names = sorted(os.listdir(self.dir))
        # Cleanups run last in, first out: the mode is back before the directory is removed.
        self.addCleanup(os.chmod, self.dir, stat.S_IMODE(self.dir.stat().st_mode))
        os.chmod(self.dir, 0o500)
        result = self.ratchet("--tighten")
        self.assert_refused(result)
        self.assertIn("can't rewrite", result.stderr)
        self.assert_untouched(self.budget, before)
        self.assertEqual(sorted(os.listdir(self.dir)), names, "temp file left behind")

    def test_a_fifo_is_refused_without_waiting_for_a_writer(self):
        fifo = self.dir / "a-fifo"
        os.mkfifo(fifo)
        good = self.dir / "good.json"
        self.put(good, {"a": 1})
        for side, args in (("budget", (fifo, good)), ("measured", (good, fifo))):
            with self.subTest(side=side):
                # Nothing ever opens the write end: a blocking open runs into the timeout.
                result = self.tool(*args, timeout=10)
                self.assert_refused(result)
                self.assertIn("not a regular file", result.stderr)

    def test_a_file_over_one_mib_is_refused_on_either_side(self):
        for side in ("budget", "measured"):
            for size, accepted in ((1 << 20, True), ((1 << 20) + 1, False)):
                with self.subTest(side=side, size=size):
                    self.both({"a": 1}, {"a": 1})
                    # Trailing spaces keep the document valid, so only the size can refuse it.
                    self.put(getattr(self, side), b'{"a": 1}'.ljust(size))
                    result = self.ratchet()
                    if accepted:
                        self.assert_clean(result)
                    else:
                        self.assert_refused(result)
                        self.assertIn("larger than 1 MiB", result.stderr)

    def test_budget_and_measured_being_one_file_is_refused(self):
        self.put(self.budget, {"a": 1})
        symlink = self.dir / "symlink.json"
        symlink.symlink_to(self.budget.name)
        hard_link = self.dir / "hard-link.json"
        os.link(self.budget, hard_link)
        before = self.snapshot(self.budget)
        cases = {"same path": self.budget, "symlink": symlink, "hard link": hard_link}
        for label, measured in cases.items():
            for flags in ((), ("--tighten",)):
                with self.subTest(label, flags=flags):
                    result = self.tool(self.budget, measured, *flags)
                    self.assert_refused(result)
                    self.assertIn("must be different files", result.stderr)
                    self.assert_untouched(self.budget, before)


if __name__ == "__main__":
    unittest.main()
