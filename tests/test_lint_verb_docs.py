"""Tests for check_verb_docs in tools/lint-skills.py: every libexec/crewkit-* script has an entry in
the verb list of docs/crewkit.md, and an entry that says "added by a later change" is for a verb
that has no script yet."""
import contextlib
import importlib.util
import io
import pathlib
import shutil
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


# The part of bin/crewkit that names the groups: the verbs that take a second word.
BIN = """#!/usr/bin/env bash
script=crewkit-$1
case $1 in
  %s)
    { [ $# -ge 2 ] && ck_word "$2"; } || ck_usage
    script=$script-$2
    shift 2 ;;
  *) shift ;;
esac
"""
DEFAULT_BIN = BIN % "registry|node|holder|owner"


def tree(case, scripts, doc=DOC, bin=DEFAULT_BIN):
    root = pathlib.Path(tempfile.mkdtemp())
    case.addCleanup(shutil.rmtree, root, ignore_errors=True)
    subprocess.run(["git", "init", "-q", str(root)], check=True)
    (root / "libexec").mkdir()
    for name in scripts:
        (root / "libexec" / name).write_text("#!/usr/bin/env bash\n")
    if doc is not None:
        (root / "docs").mkdir()
        (root / "docs" / "crewkit.md").write_text(doc)
    if bin is not None:
        (root / "bin").mkdir()
        (root / "bin" / "crewkit").write_text(bin)
    return root


class CheckVerbDocs(unittest.TestCase):
    def check(self, scripts, doc=DOC, bin=DEFAULT_BIN):
        lint = load()
        lint.ROOT = tree(self, scripts, doc, bin)
        lint.errors.clear()
        lint.check_verb_docs()
        return lint.errors

    def test_a_group_is_read_from_the_dispatcher(self):
        doc = DOC.replace("- `crewkit open`", "- `crewkit foo bar`: x\n- `crewkit open`")
        self.assertEqual(self.check(["crewkit-foo-bar"], doc, BIN % "registry|foo"), [])
        # Without foo among the groups, the same script can never be reached.
        errs = self.check(["crewkit-foo-bar"], doc)
        self.assertTrue(any("foo-bar" in e for e in errs), errs)

    def test_a_hyphenated_script_that_is_not_in_a_group_is_refused_as_unreachable(self):
        doc = DOC.replace("- `crewkit open`", "- `crewkit zap-up`: x\n- `crewkit open`")
        errs = self.check(["crewkit-zap-up"], doc)
        self.assertEqual(len(errs), 1, errs)
        self.assertIn("zap-up", errs[0])
        self.assertIn("unreachable", errs[0])

    def test_a_dispatcher_with_no_group_line_is_refused_naming_it(self):
        errs = self.check(["crewkit-status"], bin="#!/usr/bin/env bash\necho hi\n")
        self.assertTrue(any("bin/crewkit" in e for e in errs), errs)

    def test_a_missing_dispatcher_is_refused_naming_it(self):
        errs = self.check(["crewkit-status"], bin=None)
        self.assertTrue(any("bin/crewkit" in e for e in errs), errs)

    def test_scripts_with_no_verb_doc_are_refused_naming_the_doc(self):
        errs = self.check(["crewkit-status"], doc=None)
        self.assertEqual(len(errs), 1, errs)
        self.assertIn("docs/crewkit.md", errs[0])

    def test_no_scripts_and_no_doc_is_fine(self):
        self.assertEqual(self.check([], doc=None, bin=None), [])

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
        lint.ROOT = tree(self, ["crewkit-status", "VERSION"])
        (lint.ROOT / "libexec" / "ck").mkdir()
        (lint.ROOT / "libexec" / "crewkit-dir").mkdir()
        lint.errors.clear()
        lint.check_verb_docs()
        self.assertEqual(lint.errors, [])

    def test_the_lint_runs_the_check(self):
        lint = load()
        lint.ROOT = tree(self, ["crewkit-status", "crewkit-zzz"])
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
