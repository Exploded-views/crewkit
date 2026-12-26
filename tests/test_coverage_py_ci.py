"""Tests that ci.yml's coverage-py job bounds its shard step and keeps the bats log when it dies."""
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
CI = (ROOT / ".github" / "workflows" / "ci.yml").read_text().splitlines()


def job_lines():
    start = next(i for i, ln in enumerate(CI) if ln == "  coverage-py:")
    end = next((i for i in range(start + 1, len(CI)) if re.match(r"  \S", CI[i])), len(CI))
    return CI[start:end]


def job_timeout():
    for ln in job_lines():
        m = re.fullmatch(r"    timeout-minutes: (\d+)", ln)
        if m:
            return int(m.group(1))
    return None


def steps():
    """The job's steps, each a list of lines (from its "      - " line)."""
    out = []
    for ln in job_lines():
        if re.match(r"      - ", ln):
            out.append([ln])
        elif out and (ln.startswith("        ") or not ln.strip()):
            out[-1].append(ln)
    return out


def shard_step_index():
    for i, s in enumerate(steps()):
        if s[0].strip() == "- name: this shard":
            return i
    return None


class CoveragePyCi(unittest.TestCase):
    def test_shard_step_has_a_lower_timeout(self):
        job = job_timeout()
        self.assertIsNotNone(job, "the coverage-py job has no timeout-minutes")
        i = shard_step_index()
        self.assertIsNotNone(i, "no 'this shard' step in the coverage-py job")
        found = [int(m.group(1)) for ln in steps()[i]
                 if (m := re.fullmatch(r"        timeout-minutes: (\d+)", ln))]
        self.assertEqual(len(found), 1, "the 'this shard' step needs its own timeout-minutes")
        self.assertLess(found[0], job)

    def test_log_uploaded_always(self):
        i = shard_step_index()
        self.assertIsNotNone(i, "no 'this shard' step in the coverage-py job")
        want = ".cache/coverage-py/shard-${{ matrix.shard }}/bats.log"
        hits = []
        for s in steps()[i + 1:]:
            text = "\n".join(s)
            if not re.search(r"^\s+(- )?if: always\(\)\s*$", text, re.M):
                continue
            if "actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a" not in text:
                continue
            if not re.search(r"^          path: " + re.escape(want) + r"\s*$", text, re.M):
                continue
            hits.append(text)
        self.assertTrue(hits, "no later always() upload of " + want)
        for text in hits:
            m = re.search(r"^          name: (.*)$", text, re.M)
            self.assertIsNotNone(m, "the log upload has no artifact name")
            self.assertFalse(m.group(1).startswith("coverage-py-shard-"),
                             "the ratchet downloads coverage-py-shard-*; the log needs another name")


if __name__ == "__main__":
    unittest.main()
