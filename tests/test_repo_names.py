"""A fast lint for repo names, run on the working tree.

tests/test_export.py exports the committed tree and takes about a minute, so a repo name that
isn't public only shows at the full run. tools/export.py's worktree_problems applies the export's
own rule (dev_problem, after the same export:drop transform) to the files on disk, so the normal
unit run catches it before a commit. No second list: the two can never disagree.
"""
import importlib.util
import os
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
EXPORT = ROOT / "tools" / "export.py"

# Assembled, so this file's own text names no repo that isn't public.
ORG = "Exploded" + "-views"


def load_export():
    spec = importlib.util.spec_from_file_location("export_tool", EXPORT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class RepoNames(unittest.TestCase):
    def root(self):
        """A temp root, removed when the test ends."""
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        return pathlib.Path(d.name)

    def planted(self, text, rel="tests/data.md"):
        """A temp root holding REL with TEXT; returns (root, [REL])."""
        root = self.root()
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        (root / rel).write_text(text + "\n")
        return root, [rel]

    def test_a_planted_non_public_slug_is_found(self):
        root, paths = self.planted("see " + ORG + "/" + "x here")
        found = load_export().worktree_problems(root, paths)
        self.assertEqual(len(found), 1, found)
        self.assertEqual(found[0][0], "tests/data.md")

    def test_a_public_slug_is_not_found(self):
        root, paths = self.planted("see " + ORG + "/" + "herdr here")
        self.assertEqual(load_export().worktree_problems(root, paths), [])

    def test_a_test_fixture_repo_link_is_fine_under_tests(self):
        root, paths = self.planted("see https://github.com/acme/widget here")
        self.assertEqual(load_export().worktree_problems(root, paths), [])

    def test_a_test_fixture_repo_link_is_found_outside_tests(self):
        root, paths = self.planted("see https://github.com/acme/widget here", "notes.md")
        found = load_export().worktree_problems(root, paths)
        self.assertEqual([f[0] for f in found], ["notes.md"])

    def test_a_binary_file_with_a_non_public_slug_is_found(self):
        root = self.root()
        (root / "tests").mkdir()
        (root / "tests" / "blob.bin").write_bytes(b"\x00\x01 see " + (ORG + "/" + "x").encode() + b" here\n")
        found = load_export().worktree_problems(root, ["tests/blob.bin"])
        self.assertEqual([f[0] for f in found], ["tests/blob.bin"])

    def test_a_symlink_to_a_non_public_slug_path_is_found(self):
        root = self.root()
        try:
            os.symlink(ORG + "/" + "x", root / "link.md")
        except (OSError, NotImplementedError):
            self.skipTest("symlinks are not allowed here")
        found = load_export().worktree_problems(root, ["link.md"])
        self.assertEqual([f[0] for f in found], ["link.md"])

    def test_a_may_name_file_is_read_raw(self):
        export = load_export()
        # A region around the slug drops it from a file the export transforms, but a file it
        # copies verbatim (MAY_NAME) is read whole.
        text = "\n".join([export.START, "see " + ORG + "/" + "x here", export.END, ""])
        rel = "tools/export.py"
        self.assertIn(rel, export.MAY_NAME)
        root = self.root()
        (root / "tools").mkdir()
        (root / "tools" / "export.py").write_text(text)
        (root / "tests").mkdir()
        (root / "tests" / "data.md").write_text(text)
        found = export.worktree_problems(root, [rel, "tests/data.md"])
        self.assertEqual([f[0] for f in found], [rel])

    def test_a_directory_export_ignore_rule_hides_its_files(self):
        # `hidden export-ignore` names the directory only, so no file under it matches the rule
        # itself: only the directory prefix filter in archived_paths hides them, as git archive does.
        root = self.root()
        (root / "hidden").mkdir()
        (root / ".gitattributes").write_text("hidden export-ignore\n")
        (root / "hidden" / "a.md").write_text("see " + ORG + "/" + "x here\n")
        (root / "shown.md").write_text("clean\n")
        git = ["git", "-C", str(root)]
        subprocess.run(git + ["init", "-q"], check=True)
        subprocess.run(git + ["add", "-A"], check=True)
        subprocess.run(git + ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "x"], check=True)
        export = load_export()
        paths = export.archived_paths(root)
        self.assertIn("shown.md", paths)
        self.assertEqual([p for p in paths if p.startswith("hidden/")], [])
        self.assertEqual(export.worktree_problems(root, paths), [])

    def test_this_working_tree_names_only_public_repos(self):
        export = load_export()
        paths = export.archived_paths(ROOT)  # the files the export takes: export-ignore applied
        if paths is None:
            self.skipTest("not a git checkout")
        found = export.worktree_problems(ROOT, paths)
        self.assertEqual(found, [], "\n".join(f"{rel}:{line}: {why}" for rel, line, why in found))


if __name__ == "__main__":
    unittest.main()
