"""Tests for check_install_function in tools/lint-skills.py: README.md and docs/install.md carry the same
crewkit_install function and the same BOOTSTRAP_FLAGS=( line, each exactly once."""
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

FUNC = 'crewkit_install() { "$CREWKIT_DIR/install.sh" "$@"; }'
FLAGS = 'BOOTSTRAP_FLAGS=(--name "<name for this machine>" --repo "<private memory repo>")'
CALL = "crewkit_install --yes"


def page(*lines):
    """A page of prose around the given lines."""
    body = "\n".join(lines)
    return (
        "# Title\n\nSome text.\n\n```bash\n"
        'CREWKIT_DIR="$HOME/<path>"\n'
        'MEMSYNC_HOST="<name for this machine>"\n'
        f"{body}\n"
        "```\n\nMore text.\n"
    )


GOOD = page(FUNC, FLAGS, CALL)


def load():
    spec = importlib.util.spec_from_file_location("lint_skills", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def tree(case, readme=GOOD, install=GOOD):
    root = pathlib.Path(tempfile.mkdtemp())
    case.addCleanup(shutil.rmtree, root, ignore_errors=True)
    subprocess.run(["git", "init", "-q", str(root)], check=True)
    (root / "docs").mkdir()
    if readme is not None:
        (root / "README.md").write_text(readme)
    if install is not None:
        (root / "docs" / "install.md").write_text(install)
    return root


class CheckInstallFunction(unittest.TestCase):
    def check(self, readme=GOOD, install=GOOD):
        lint = load()
        lint.ROOT = tree(self, readme, install)
        lint.errors.clear()
        lint.check_install_function()
        # The check must have read the temp tree, not the real repo.
        self.assertNotEqual(lint.ROOT, REAL)
        return lint.errors

    def test_identical_definitions_pass(self):
        self.assertEqual(self.check(), [])

    def test_a_different_function_in_readme_is_refused(self):
        other = 'crewkit_install() { "$CREWKIT_DIR/install.sh" --yes "$@"; }'
        errs = self.check(readme=page(other, FLAGS, CALL))
        self.assertTrue(any("README.md" in e and "crewkit_install differs from docs/install.md" in e for e in errs), errs)
        self.assertFalse(any("--yes \"$@\"" in e for e in errs), errs)

    def test_readme_with_only_a_call_defines_no_function(self):
        errs = self.check(readme=page(FLAGS, CALL))
        self.assertTrue(any("README.md" in e and "defines no crewkit_install" in e for e in errs), errs)

    def test_install_doc_with_no_definition_is_refused(self):
        errs = self.check(install=page(FLAGS, CALL))
        self.assertTrue(any("docs/install.md" in e and "defines no crewkit_install" in e for e in errs), errs)

    def test_two_definitions_in_one_file_are_refused(self):
        errs = self.check(readme=page(FUNC, FUNC, FLAGS, CALL))
        self.assertTrue(any("README.md" in e and "defines crewkit_install 2 times" in e for e in errs), errs)

    def test_a_different_bootstrap_flags_line_is_refused(self):
        other = 'BOOTSTRAP_FLAGS=(--name "<other>")'
        errs = self.check(readme=page(FUNC, other, CALL))
        self.assertTrue(any("README.md" in e and "BOOTSTRAP_FLAGS differs from docs/install.md" in e for e in errs), errs)
        self.assertFalse(any("<other>" in e for e in errs), errs)

    def test_missing_bootstrap_flags_in_readme_is_refused(self):
        errs = self.check(readme=page(FUNC, CALL))
        self.assertTrue(any("README.md" in e and "sets no BOOTSTRAP_FLAGS" in e for e in errs), errs)

    def test_two_bootstrap_flags_lines_are_refused(self):
        errs = self.check(install=page(FUNC, FLAGS, FLAGS, CALL))
        self.assertTrue(any("docs/install.md" in e and "sets BOOTSTRAP_FLAGS 2 times" in e for e in errs), errs)

    def test_a_flags_append_line_is_not_a_definition(self):
        errs = self.check(readme=page(FUNC, FLAGS, "BOOTSTRAP_FLAGS+=(--role x)", CALL))
        self.assertEqual(errs, [])

    def test_leading_indentation_does_not_matter(self):
        errs = self.check(readme=page("  " + FUNC, "\t" + FLAGS, CALL))
        self.assertEqual(errs, [])

    def test_a_missing_file_is_refused_naming_it(self):
        errs = self.check(install=None)
        self.assertTrue(any("docs/install.md" in e and "is missing" in e for e in errs), errs)
        errs = self.check(readme=None)
        self.assertTrue(any("README.md" in e and "is missing" in e for e in errs), errs)

    def test_the_lint_runs_the_check(self):
        lint = load()
        other = 'crewkit_install() { "$CREWKIT_DIR/install.sh" --yes "$@"; }'
        lint.ROOT = tree(self, readme=page(other, FLAGS, CALL))
        (lint.ROOT / "plugins").mkdir()
        lint.errors.clear()
        lint.warnings.clear()
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            lint.main()
        self.assertTrue(
            any("crewkit_install differs" in line for line in out.getvalue().splitlines() if line.startswith("error:")),
            out.getvalue(),
        )

    def test_the_real_tree_passes(self):
        lint = load()
        lint.ROOT = REAL
        lint.errors.clear()
        lint.check_install_function()
        self.assertEqual(lint.errors, [])


if __name__ == "__main__":
    unittest.main()
