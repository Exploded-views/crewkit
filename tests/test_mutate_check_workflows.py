"""tools/mutate-check-workflows.py runs tests.test_check_workflows in a temp tree. That suite reads
the real .github/workflows, so the tree must carry them: without them the unmutated run fails
("no workflow files found") and the tool refuses to start. This builds the tree without the heavy
lock (build_tree is the part of main() that needs none) and runs the suite in it."""
import importlib.util
import pathlib
import shutil
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
TOOL = ROOT / "tools" / "mutate-check-workflows.py"


def load():
    spec = importlib.util.spec_from_file_location("mutate_check_workflows", TOOL)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class TempTree(unittest.TestCase):
    def setUp(self):
        self.mod = load()
        self.tree, self.target = self.mod.build_tree()
        self.addCleanup(shutil.rmtree, self.tree, ignore_errors=True)

    def test_the_tree_carries_the_real_workflows(self):
        self.assertTrue(any((self.tree / ".github" / "workflows").glob("*.yml")))

    def test_the_unmutated_suite_passes_in_the_tree(self):
        self.assertEqual(self.mod.suite(self.tree), 0)

    def test_the_tree_holds_the_unmutated_lint(self):
        self.assertEqual(self.target.read_text(), (ROOT / "tools" / "check-workflows.py").read_text())


if __name__ == "__main__":
    unittest.main()
