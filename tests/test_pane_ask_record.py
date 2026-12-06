"""The pane-ask mutation record must agree with the spec and with ci.yml."""
import json
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
RECORD = ROOT / "docs" / "tdd" / "pane-ask-mutants.txt"
SPEC = ROOT / "tests" / "mutants" / "pane-ask.json"
CI = ROOT / ".github" / "workflows" / "ci.yml"


def header():
    lines = []
    for line in RECORD.read_text(encoding="utf-8").splitlines():
        if not line.startswith("#"):
            break
        lines.append(line.lstrip("#").strip())
    return " ".join(lines)


class PaneAskRecordTest(unittest.TestCase):
    def test_header_count_matches_spec(self):
        m = re.search(r"the whole tests/mutants/pane-ask\.json spec \((\d+) mutants\)", header())
        self.assertIsNotNone(m, f"{RECORD.name}: no 'the whole ... spec (N mutants)' in the header")
        n = len(json.loads(SPEC.read_text(encoding="utf-8"))["mutants"])
        self.assertEqual(int(m.group(1)), n, f"{RECORD.name} header count vs {SPEC.name} mutants")

    def test_slice_command_matches_ci(self):
        pairs = re.findall(r"pane-ask\.json@(\d+)of(\d+)", CI.read_text(encoding="utf-8"))
        totals = {int(n) for _, n in pairs}
        self.assertEqual(len(totals), 1, f"{CI.name}: distinct slice totals {sorted(totals)}")
        n = totals.pop()
        ks = {int(k) for k, _ in pairs}
        self.assertEqual(ks, set(range(1, n + 1)), f"{CI.name}: slices {sorted(ks)} vs 1..{n}")
        head = header()
        s = re.search(r"--slice K/(\d+)", head)
        r = re.search(r"for K = 1 to (\d+)", head)
        self.assertIsNotNone(s, f"{RECORD.name}: no '--slice K/M' in the header")
        self.assertIsNotNone(r, f"{RECORD.name}: no 'for K = 1 to M' in the header")
        self.assertEqual(int(s.group(1)), n, f"{RECORD.name} --slice M vs {CI.name} N")
        self.assertEqual(int(r.group(1)), n, f"{RECORD.name} 'for K = 1 to M' vs {CI.name} N")


if __name__ == "__main__":
    unittest.main()
