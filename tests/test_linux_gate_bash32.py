"""Parity of tools/linux-gate.sh's bash32 step with ci.yml's bash32 job.

ci.yml runs install.sh under bash 3.2 in a pinned image; the local gate has to run the same five
checks, from the same image reference (ci.yml's, read by the gate, never a second copy of the
digest), or a bash 3.2 break passes the gate and fails only on hosted CI. Everything compared here
is read from the two files, not typed twice. The step's behaviour is tests/linux-gate.bats.
"""
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
CI = (ROOT / ".github" / "workflows" / "ci.yml").read_text()
GATE = (ROOT / "tools" / "linux-gate.sh").read_text()

IMAGE_RE = re.compile(r"bash:3\.2@sha256:[0-9a-f]{64}")


def ci_job(name):
    lines = CI.splitlines()
    start = next(i for i, ln in enumerate(lines) if ln == f"  {name}:")
    end = next((i for i in range(start + 1, len(lines)) if re.match(r"  \S", lines[i])), len(lines))
    return "\n".join(lines[start:end])


def gate_step():
    """The body of run_bash32 in the gate, or None while there is none."""
    m = re.search(r"^run_bash32\(\) \{\n(.*?)^\}\n", GATE, re.S | re.M)
    return m.group(1) if m else None


def need_step(test):
    body = gate_step()
    if body is None:
        test.fail("tools/linux-gate.sh has no run_bash32 function")
    return body


def ci_commands(job):
    """The five commands ci.yml runs in the image, in order, as the text after the image name."""
    return re.findall(r"(?:\"\$BASH32\"|&&) (bash (?:\./install\.sh|bin/crewkit|tools/)[^'\n]*)", job)


def only_lists(text):
    """Each line with more than one --only, as a set of step names."""
    return [set(re.findall(r"--only (\w+)", ln)) for ln in text.splitlines() if ln.count("--only") > 1]


class Bash32Parity(unittest.TestCase):
    def test_ci_pins_the_image_in_the_bash32_job(self):
        m = re.search(r"^\s+BASH32: (\S+)", ci_job("bash32"), re.M)
        self.assertIsNotNone(m, "the bash32 job has no BASH32 line")
        self.assertRegex(m.group(1), r"^" + IMAGE_RE.pattern + r"$")

    def test_the_gate_holds_no_digest_of_its_own(self):
        self.assertIsNone(re.search(r"[0-9a-f]{64}", GATE), "a 64-hex digest in tools/linux-gate.sh")
        digest = re.search(r"BASH32: (\S+)", ci_job("bash32")).group(1)
        self.assertNotIn(digest, GATE)

    def test_the_gate_reads_the_image_from_its_own_ci_yml(self):
        self.assertIn(".github/workflows/ci.yml", GATE)
        self.assertRegex(GATE, r"\^bash:3\\\.2@sha256:\[0-9a-f\]\{64\}\$", "no check of the pattern")

    def test_the_gate_has_a_bash32_step(self):
        need_step(self)

    def test_the_five_commands_match_ci_in_order(self):
        body = need_step(self)
        want = ci_commands(ci_job("bash32"))
        self.assertEqual(len(want), 5, want)
        got = re.findall(r"^\s*b32 (\d+) (\S+) (bash .+)$", body, re.M)
        self.assertEqual([c for _, _, c in got], want)

    def test_the_expected_exit_codes_are_ci_s(self):
        body = need_step(self)
        job = ci_job("bash32")
        self.assertRegex(job, r"-eq 1\b")
        self.assertRegex(job, r"-eq 78\b")
        got = re.findall(r"^\s*b32 (\d+) (\S+) (bash .+)$", body, re.M)
        self.assertEqual([int(r) for r, _, _ in got], [1, 0, 78, 0, 0])

    def test_the_refusal_text_is_ci_s(self):
        body = need_step(self)
        text = re.search(r"grep -qF '([^']+)'", ci_job("bash32")).group(1)
        self.assertIn(text, body)

    def test_the_plan_names_are_ci_s(self):
        body = need_step(self)
        want = set(re.search(r"for h in ([a-z ]+); do", ci_job("bash32")).group(1).split())
        m = re.search(r"for h in ([a-z ]+); do", body)
        self.assertIsNotNone(m, "no plan-name loop in run_bash32")
        self.assertEqual(set(m.group(1).split()), want)
        self.assertEqual(len(want), 6)

    def test_the_only_lists_are_ci_s(self):
        body = need_step(self)
        want = only_lists(ci_job("bash32"))
        self.assertEqual(len(want), 1, "ci.yml's bash32 job has one multi --only line")
        self.assertEqual(only_lists(body), want)
        self.assertEqual(len(want[0]), 6)
        self.assertNotIn("cli", want[0])

    def test_the_memsync_pins_are_ci_s(self):
        body = need_step(self)
        job = ci_job("bash32")
        pins = re.findall(r'echo "(MEMSYNC_[^"]+)"', job)
        self.assertEqual(len(pins), 3, pins)
        self.assertEqual(re.findall(r'echo "(MEMSYNC_[^"]+)"', body), pins)
        want = re.search(r"for t in ([a-z0-9_ ]+); do", job).group(1)
        self.assertEqual(re.search(r"for t in ([a-z0-9_ ]+); do", body).group(1), want)
        self.assertIn("printf 'a%.0s' $(seq 64)", job)
        self.assertIn("printf 'a%.0s' $(seq 64)", body)
        self.assertIn("pins/memsync.env", body)

    def test_the_copy_is_ls_files_not_git_archive_not_gnu_cp(self):
        body = need_step(self)
        self.assertRegex(body, r"git ls-files -z \|[\s\S]*printf '\./%s\\0'[\s\S]*? \| tar --null -T - -cf -")
        self.assertNotIn(" archive ", body)
        self.assertNotIn("--parents", body)
        self.assertNotRegex(body, r"tar -\w*h|cp -\w*L")  # symlinks stay links

    def test_pins_is_checked_and_written_with_noclobber(self):
        body = need_step(self)
        self.assertRegex(body, r"-L \$tree/pins\b")
        self.assertRegex(body, r"-L \$tree/pins/memsync\.env")
        self.assertIn("set -C", body)

    def test_each_run_is_named_pinned_offline_and_read_only(self):
        body = need_step(self)
        for part in ('--name "$name-bash32"', "--pull never", "--rm", "--network none", ":/w:ro", "-w /w"):
            self.assertIn(part, body)
        self.assertRegex(body, r"limited bash32 docker run")

    def test_the_container_is_killed_on_exit_and_on_timeout(self):
        body = need_step(self)
        self.assertRegex(body, r'kill_container "\$name-bash32"')
        m = re.search(r"^cleanup\(\) \{\n(.*?)^\}\n", GATE, re.S | re.M)
        self.assertIn('"$name-bash32"', m.group(1))

    def test_the_image_is_checked_locally_and_never_pulled_at_gate_time(self):
        body = need_step(self)
        self.assertRegex(body, r"docker image inspect")
        self.assertIn("not pulled", body)
        self.assertNotRegex(body, r"docker pull")

    def test_build_images_pulls_that_image(self):
        m = re.search(r"--build-images \]\]; then\n(.*?)^fi\n", GATE, re.S | re.M)
        self.assertRegex(m.group(1), r"docker pull")

    def test_the_step_is_required(self):
        self.assertRegex(GATE, r"base_steps=\([^)]*\bbash32\b")
        self.assertRegex(GATE, r"expected\+=\([^)]*\bbash32\b")

    def test_the_step_runs_after_the_native_checks_and_before_the_container(self):
        i = [GATE.rfind(w) for w in ("\nrun_native\n", "\nrun_bash32\n", "\nrun_container\n")]
        self.assertTrue(all(n >= 0 for n in i), i)
        self.assertEqual(i, sorted(i))

    def test_the_headers_and_docs_name_the_step(self):
        head = GATE.split("set -uo pipefail", 1)[0]
        self.assertIn("bash 3.2", head)
        docs = (ROOT / "docs" / "testing.md").read_text()
        self.assertIn("bash32", docs.split("## The Linux gate", 1)[1])


if __name__ == "__main__":
    unittest.main()
