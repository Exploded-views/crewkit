"""Every heavy job in .github/workflows/ci.yml is gated on the scope job.

The scope job decides draft or full. A job outside the light set below must list scope in its
needs and carry an `if:` that requires the full scope (or, for install-mutants, the install
output), so a job added later without a gate fails here and not in the hosted minutes bill.
ci.yml is read as text (no YAML library is assumed): jobs are the two-space-indented keys under
`jobs:`, and needs and if are the four-space-indented one-line keys of a job.
"""
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
CI = ROOT / ".github" / "workflows" / "ci.yml"

# Jobs that run on every scope, by design, with the reason each is not gated on the full scope.
LIGHT = {
    "scope": "decides the scope, so it cannot need itself",
    "scrub": "cheap secret-rule scrub; runs on a draft",
    "secrets": "gitleaks over every commit; runs on a draft",
    "lint": "skills and markdown lint; runs on a draft",
    "shell": "shellcheck and install dry run; runs on every pull request, draft or not",
    "ci-ok": "the required check; runs always and judges the others",
}

# Jobs gated on another scope output than scope == 'full'.
GATE = {"install-mutants": "needs.scope.outputs.install == 'true'"}
FULL = "needs.scope.outputs.scope == 'full'"


def parse_jobs():
    """{job: {"needs": [names], "if": str or None}} from ci.yml."""
    jobs = {}
    cur = None
    in_jobs = False
    for line in CI.read_text().splitlines():
        if re.match(r"^jobs:\s*$", line):
            in_jobs = True
            continue
        if not in_jobs:
            continue
        m = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
        if m:
            cur = jobs.setdefault(m.group(1), {"needs": [], "if": None})
            continue
        if cur is None:
            continue
        m = re.match(r"^    needs:\s*(.*?)\s*$", line)
        if m:
            cur["needs"] = re.findall(r"[A-Za-z0-9_-]+", m.group(1))
            continue
        m = re.match(r"^    if:\s*(.*?)\s*$", line)
        if m:
            cur["if"] = m.group(1)
    return jobs


class CiGates(unittest.TestCase):
    def test_light_set_names_only_jobs_that_exist(self):
        jobs = parse_jobs()
        missing = sorted(set(LIGHT) - set(jobs))
        self.assertEqual(missing, [], f"the light set names jobs ci.yml does not have (renamed?): {missing}")
        missing = sorted(set(GATE) - set(jobs))
        self.assertEqual(missing, [], f"the gate table names jobs ci.yml does not have (renamed?): {missing}")

    def test_every_heavy_job_needs_scope_and_requires_the_full_scope(self):
        jobs = parse_jobs()
        self.assertTrue(jobs, "no jobs parsed from ci.yml")
        bad = []
        for name, job in sorted(jobs.items()):
            if name in LIGHT:
                continue
            want = GATE.get(name, FULL)
            if "scope" not in job["needs"]:
                bad.append(f"{name}: scope is not in needs {job['needs']}")
            if job["if"] is None or want not in job["if"]:
                bad.append(f"{name}: if is {job['if']!r}, it must require {want}")
        self.assertEqual(bad, [], "heavy jobs without a scope gate:\n  " + "\n  ".join(bad))

    def test_ci_ok_needs_every_job(self):
        jobs = parse_jobs()
        got = set(jobs["ci-ok"]["needs"])
        want = set(jobs) - {"ci-ok"}
        self.assertEqual(sorted(want - got), [], "ci-ok does not need these jobs")


if __name__ == "__main__":
    unittest.main()
