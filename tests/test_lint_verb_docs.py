"""Tests for check_verb_docs in tools/lint-skills.py: every libexec/crewkit-* script has an entry in
the verb list of docs/crewkit.md, and an entry that says "added by a later change" is for a verb
that has no script yet."""
import contextlib
import importlib.util
import io
import pathlib
import subprocess
import tempfile
import unittest

REAL = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = REAL / "tools" / "lint-skills.py"
DOC = """# crewkit

## Verbs

- `crewkit status [NODE] [--json]`: one row per node.
- `crewkit open`: (added by a later change)
- `crewkit doctor`: check this node's install.
- `crewkit node report [--session S]`: print this node's report.
- `crewkit node join`: (added by a later change)

## Status

Text.
"""


def load():
    spec = importlib.util.spec_from_file_location("lint_skills", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def tree(scripts, doc=DOC):
    root = pathlib.Path(tempfile.mkdtemp())
    subprocess.run(["git", "init", "-q", str(root)], check=True)
    (root / "libexec").mkdir()
    for name in scripts:
        (root / "libexec" / name).write_text("#!/usr/bin/env bash\n")
    (root / "docs").mkdir()
    (root / "docs" / "crewkit.md").write_text(doc)
    return root


class CheckVerbDocs(unittest.TestCase):
    def check(self, scripts, doc=DOC):
        lint = load()
        lint.ROOT = tree(scripts, doc)
        lint.errors.clear()
        lint.check_verb_docs()
        return lint.errors

    def test_verbs_with_an_entry_pass(self):
        self.assertEqual(self.check(["crewkit-status", "crewkit-doctor", "crewkit-node-report"]), [])

    def test_a_verb_with_no_entry_is_refused_by_name(self):
        errs = self.check(["crewkit-status", "crewkit-zzz"])
        self.assertEqual(len(errs), 1, errs)
        self.assertIn("zzz", errs[0])

    def test_every_verb_is_checked_not_just_one(self):
        # The first and the last script in name order, each alone without an entry.
        self.assertTrue(any("aaa" in e for e in self.check(["crewkit-aaa", "crewkit-status", "crewkit-zzz"],
                                                           DOC.replace("- `crewkit open`", "- `crewkit zzz`: x\n- `crewkit open`"))))
        self.assertTrue(any("zzz" in e for e in self.check(["crewkit-aaa", "crewkit-status", "crewkit-zzz"],
                                                           DOC.replace("- `crewkit open`", "- `crewkit aaa`: x\n- `crewkit open`"))))

    def test_a_group_verb_is_named_with_a_space(self):
        errs = self.check(["crewkit-node-report", "crewkit-node-zzz"])
        self.assertEqual(len(errs), 1, errs)
        self.assertIn("node zzz", errs[0])

    def test_an_entry_for_a_longer_word_is_not_an_entry(self):
        errs = self.check(["crewkit-stat"])
        self.assertTrue(any("stat" in e for e in errs), errs)

    def test_an_entry_outside_the_verb_list_is_not_an_entry(self):
        doc = DOC.replace("## Status", "## Status\n\n- `crewkit zzz`: somewhere else.\n")
        errs = self.check(["crewkit-zzz"], doc)
        self.assertTrue(any("zzz" in e for e in errs), errs)

    def test_a_verb_with_a_script_cannot_say_it_is_added_later(self):
        errs = self.check(["crewkit-open"])
        self.assertTrue(any("open" in e and "later change" in e for e in errs), errs)

    def test_a_missing_verb_list_is_refused(self):
        errs = self.check(["crewkit-status"], "# crewkit\n")
        self.assertTrue(any("Verbs" in e for e in errs), errs)

    def test_the_helper_directory_and_other_files_are_not_verbs(self):
        lint = load()
        lint.ROOT = tree(["crewkit-status", "VERSION"])
        (lint.ROOT / "libexec" / "ck").mkdir()
        (lint.ROOT / "libexec" / "crewkit-dir").mkdir()
        lint.errors.clear()
        lint.check_verb_docs()
        self.assertEqual(lint.errors, [])

    def test_the_lint_runs_the_check(self):
        lint = load()
        lint.ROOT = tree(["crewkit-status", "crewkit-zzz"])
        (lint.ROOT / "plugins").mkdir()
        lint.errors.clear()
        lint.warnings.clear()
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            lint.main()
        self.assertTrue(any("zzz" in line for line in out.getvalue().splitlines() if line.startswith("error:")), out.getvalue())

    def test_the_real_tree_passes(self):
        lint = load()
        lint.ROOT = REAL
        lint.errors.clear()
        lint.check_verb_docs()
        self.assertEqual(lint.errors, [])


if __name__ == "__main__":
    unittest.main()
