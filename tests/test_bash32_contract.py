"""Tests that ci.yml's bash 3.2 jobs (bash32 and macos) assert install.sh's contract there.

Under bash 3.2 install.sh's cli step refuses (exit 1: "need bash 4.4 or newer"), after every
other step is planned. So a plain dry run under 3.2 no longer exits 0. Each job must instead
  - run the full dry run, assert exit 1, the refusal text and every other step's plan header;
  - run every step but cli with --only, once each, and assert exit 0;
  - not keep a step that runs a plain `install.sh` and expects success.
The step list is read from install.sh's usage comment, so a new step that isn't added to the
CI list fails here.
"""
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
CI = (ROOT / ".github" / "workflows" / "ci.yml").read_text().splitlines()
INSTALL = (ROOT / "install.sh").read_text()

REFUSAL_NAME = "the cli step refuses"
REST_NAME = "every step but cli"
REFUSAL_TEXT = "the cli step needs bash 4.4 or newer"


def only_steps():
    m = re.search(r"--only plugins\s+# one step: (.*?) \(repeatable\)", INSTALL)
    assert m, "install.sh's usage comment no longer lists the --only steps"
    return [s for s in re.split(r",\s*|\s+or\s+", m.group(1)) if s]


def job_steps(job):
    """[(name, run text)] for each step of a top-level job, read line by line."""
    start = next(i for i, ln in enumerate(CI) if ln == f"  {job}:")
    end = next((i for i in range(start + 1, len(CI)) if re.match(r"  \S", CI[i])), len(CI))
    steps, cur = [], None
    for i in range(start, end):
        ln = CI[i]
        m = re.match(r"      - (?:name: (.*)|uses: .*)$", ln)
        if m:
            cur = [m.group(1) or "", ""]
            steps.append(cur)
        elif cur is not None:
            r = re.match(r"        run: (.*)$", ln)
            if r:
                cur[1] += ("" if r.group(1) == "|" else r.group(1)) + "\n"
            elif ln.startswith("          ") or not ln.strip():
                cur[1] += ln.strip() + "\n"
    return [(n, r) for n, r in steps]


def step_named(job, fragment):
    found = [(n, r) for n, r in job_steps(job) if fragment in n]
    return found


class Bash32Contract(unittest.TestCase):
    def test_the_refusal_text_is_install_shs_actual_wording(self):
        self.assertIn(REFUSAL_TEXT, INSTALL)

    def test_the_usage_list_matches_the_default_steps_array(self):
        arrays = re.findall(r"\|\| steps=\(([a-z ]+)\)", INSTALL)
        self.assertEqual(len(arrays), 1, "install.sh's default steps array moved")
        self.assertEqual(arrays[0].split(), only_steps())

    def test_the_macos_refusal_step_puts_bin_first_on_path(self):
        run = step_named("macos", REFUSAL_NAME)[0][1]
        self.assertRegex(run, r'PATH="/bin:\$PATH"\s+/bin/bash \./install\.sh')

    def test_the_step_list_is_read_from_install_sh(self):
        steps = only_steps()
        self.assertIn("cli", steps)
        self.assertIn("bitc", steps)
        self.assertEqual(len(steps), len(set(steps)))

    def jobs(self):
        return ("bash32", "macos")

    def test_the_refusal_step_asserts_exit_1_the_text_and_every_other_plan(self):
        rest = [s for s in only_steps() if s != "cli"]
        for job in self.jobs():
            with self.subTest(job=job):
                found = step_named(job, REFUSAL_NAME)
                self.assertEqual(len(found), 1, f"{job}: need one step named for the refusal")
                run = found[0][1]
                self.assertIn("set +e", run)
                self.assertRegex(run, r"-eq 1\b")
                self.assertIn(REFUSAL_TEXT, run)
                self.assertRegex(run, r"install\.sh\b")
                self.assertNotIn("--only", run, "the refusal step runs the full dry run")
                for s in rest:
                    self.assertRegex(run, rf"\b{s}\b", f"{job}: refusal step misses the {s} header")

    def test_the_rest_step_lists_exactly_the_non_cli_steps_once_each(self):
        rest = [s for s in only_steps() if s != "cli"]
        for job in self.jobs():
            with self.subTest(job=job):
                found = step_named(job, REST_NAME)
                self.assertEqual(len(found), 1, f"{job}: need one every-step-but-cli step")
                run = found[0][1]
                listed = re.findall(r"--only\s+(\S+)", run)
                self.assertEqual(sorted(listed), sorted(rest))
                self.assertNotIn("--only cli", run)
                self.assertNotRegex(run, r"set \+e", "this step must fail on a non-zero exit")

    def test_no_other_step_runs_a_plain_install_sh_expecting_success(self):
        plain = re.compile(r"install\.sh\s*($|['\"]|&&|\|\||;)", re.M)
        for job in self.jobs():
            for name, run in job_steps(job):
                if REFUSAL_NAME in name:
                    continue
                with self.subTest(job=job, step=name):
                    self.assertIsNone(plain.search(run), "plain install.sh with no arguments")


if __name__ == "__main__":
    unittest.main()
