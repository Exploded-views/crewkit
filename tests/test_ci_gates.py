"""Every heavy job in .github/workflows/ci.yml is gated on the scope job.

The scope job decides draft or full. A job outside the light set below must list scope in its
needs and carry an `if:` that is exactly one of the scope guards tools/check-workflows.py knows
(`full`, or `private-full` for a job also off while the repo is private; install-mutants carries
the `install` guard), so a job added later without a gate fails here and not in the hosted
minutes bill. The check reuses check-workflows' own job parser and guard classifier, the code
ci-ok reads the guards with, so `scope == 'full' || true` is not a gate and a job key with a
trailing comment is still followed.
"""
import importlib.util
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
CI = ROOT / ".github" / "workflows" / "ci.yml"
CHECK_WORKFLOWS = ROOT / "tools" / "check-workflows.py"

# Jobs that run on every scope, by design, with the reason each is not gated on the full scope.
LIGHT = {
    "scope": "decides the scope, so it cannot need itself",
    "scrub": "cheap secret-rule scrub; runs on a draft",
    "secrets": "gitleaks over every commit; runs on a draft",
    "lint": "skills and markdown lint; runs on a draft",
    "shell": "shellcheck and install dry run; runs on every pull request, draft or not",
    "ci-ok": "the required check; runs always and judges the others",
}

# The guard kinds (tools/check-workflows.py SCOPE_GUARDS) a heavy job may carry.
FULL_KINDS = {"full", "private-full"}
KINDS = {"install-mutants": {"install"}}


def load_check_workflows():
    spec = importlib.util.spec_from_file_location("check_workflows", CHECK_WORKFLOWS)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def strict_gate_findings(text):
    """What is wrong with the heavy jobs of a workflow's text: [] if every one needs scope and
    carries exactly a scope guard of its kind."""
    cw = load_check_workflows()
    lines = [cw.strip_comment(l) for l in text.splitlines()]
    bad = []
    found = cw.jobs(lines, bad)
    if bad:
        return [f"line {bad[0] + 1}: a job key the check cannot follow; write it as a bare `name:`"]
    try:
        guards = cw.job_guards(lines)
    except ValueError as e:
        return [str(e)]
    out = []
    for name, first, end in found:
        if name in LIGHT:
            continue
        body = [l for l in lines[first:end] if l.strip()]
        top = [l for l in body if body and cw.indent(l) == cw.indent(body[0])]
        needs = []
        for l in top:
            if l.lstrip().startswith("needs:"):
                needs = re.findall(r"[A-Za-z0-9_-]+", l.split(":", 1)[1])
        if "scope" not in needs:
            out.append(f"{name}: scope is not in needs {needs}")
        want = KINDS.get(name, FULL_KINDS)
        if guards.get(name) not in want:
            out.append(f"{name}: its if is not exactly a scope guard of kind {sorted(want)} (kind {guards.get(name)!r})")
    return out


def parse_jobs(text):
    """{job: {"needs": [names], "if": str or None}}, by a line match with no comment stripping."""
    jobs = {}
    cur = None
    in_jobs = False
    for line in text.splitlines():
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


CLEAN = """name: ci
jobs:
  scope:
    runs-on: ubuntu-latest
  heavy:
    needs: scope
    if: ${{ needs.scope.outputs.scope == 'full' }}
    runs-on: ubuntu-latest
  heavy-mac:
    needs: scope
    if: ${{ !github.event.repository.private && needs.scope.outputs.scope == 'full' }}
    runs-on: macos-latest
  install-mutants:
    needs: scope
    if: ${{ needs.scope.outputs.install == 'true' }}
    runs-on: ubuntu-latest
"""

OR_TRUE = CLEAN + """  sneaky:
    needs: scope
    if: ${{ needs.scope.outputs.scope == 'full' || true }}
    runs-on: ubuntu-latest
"""

COMMENTED_KEY = CLEAN + """  sneaky:  # heavy
    runs-on: ubuntu-latest
"""


class CiGates(unittest.TestCase):
    def test_light_set_names_only_jobs_that_exist(self):
        jobs = parse_jobs(CI.read_text())
        missing = sorted(set(LIGHT) - set(jobs))
        self.assertEqual(missing, [], f"the light set names jobs ci.yml does not have (renamed?): {missing}")
        missing = sorted(set(KINDS) - set(jobs))
        self.assertEqual(missing, [], f"the gate table names jobs ci.yml does not have (renamed?): {missing}")

    def test_every_heavy_job_needs_scope_and_requires_the_full_scope(self):
        self.assertTrue(parse_jobs(CI.read_text()), "no jobs parsed from ci.yml")
        bad = strict_gate_findings(CI.read_text())
        self.assertEqual(bad, [], "heavy jobs without a scope gate:\n  " + "\n  ".join(bad))

    def test_ci_ok_needs_every_job(self):
        jobs = parse_jobs(CI.read_text())
        got = set(jobs["ci-ok"]["needs"])
        want = set(jobs) - {"ci-ok"}
        self.assertEqual(sorted(want - got), [], "ci-ok does not need these jobs")

    def test_the_install_mutants_matrix_holds_every_slice_its_step_divides_into(self):
        cw = load_check_workflows()
        lines = [cw.strip_comment(l).rstrip() for l in CI.read_text().splitlines()]
        first, end = next((f, e) for name, f, e in cw.jobs(lines, []) if name == "install-mutants")
        body = "\n".join(l for l in lines[first:end] if l)
        runs = re.findall(r"^\s*(?:- )?run:\s*(.*)$", body, re.M)
        self.assertEqual(len(runs), 1, runs)
        step = re.fullmatch(r"tools/mutate\.sh --slice \$\{\{ matrix\.slice \}\}/([1-9][0-9]*)", runs[0])
        self.assertIsNotNone(step, f"the step does not pass its matrix slice to tools/mutate.sh: {runs[0]!r}")
        # slice is the matrix's only key: an include or exclude could add or drop a run
        matrix = re.search(r"^    strategy:\n(?:      .*\n)*?      matrix:\n        slice: \[([^\]\n]*)\]$(?!\n        )",
                           body, re.M)
        self.assertIsNotNone(matrix, "no matrix of one `slice: [...]` list")
        slices = sorted(v.strip() for v in matrix.group(1).split(","))
        self.assertEqual(slices, sorted(str(k) for k in range(1, int(step.group(1)) + 1)))

    def test_a_clean_workflow_has_no_findings(self):
        self.assertEqual(strict_gate_findings(CLEAN), [])

    def test_a_guard_that_or_s_in_true_is_flagged(self):
        found = strict_gate_findings(OR_TRUE)
        self.assertTrue(any(f.startswith("sneaky:") for f in found), found)

    def test_a_job_key_with_a_trailing_comment_and_no_gate_is_flagged(self):
        found = strict_gate_findings(COMMENTED_KEY)
        self.assertTrue(any(f.startswith("sneaky:") for f in found), found)


if __name__ == "__main__":
    unittest.main()
