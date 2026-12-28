"""tools/status-brief.py reads api.token_file only when the running user owns it, as `crewkit status`
asks of owner_api.token_file. Another owner can't be made without a second account, so the running
user's id is what is faked."""
import importlib.util
import os
import pathlib
import sys
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parent.parent


def load():
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("status_brief_under_test", ROOT / "tools" / "status-brief.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class TokenOwner(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.path = os.path.join(d.name, "token")
        with open(self.path, "w", encoding="ascii") as f:
            f.write("made-up-token\n")
        os.chmod(self.path, 0o600)
        self.mod = load()
        self.oa = self.mod.owner_api()

    def test_a_token_file_of_the_running_user_is_read(self):
        self.assertEqual(self.mod.read_api_token(self.path, self.oa), "made-up-token")

    def test_a_token_file_of_another_user_is_refused_by_name_and_without_its_text(self):
        with mock.patch.object(self.mod.os, "geteuid", return_value=os.geteuid() + 1):
            with self.assertRaises(self.mod.Refusal) as caught:
                self.mod.read_api_token(self.path, self.oa)
        said = str(caught.exception)
        self.assertIn("api.token_file", said)
        self.assertIn("another user", said)
        self.assertNotIn("made-up-token", said)


if __name__ == "__main__":
    unittest.main()
