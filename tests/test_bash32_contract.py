"""Tests that ci.yml's bash 3.2 jobs (bash32 and macos) assert install.sh's contract there.

Under bash 3.2 install.sh's cli step refuses (exit 1: "need bash 4.4 or newer"), after every
other step is planned. So a plain dry run under 3.2 no longer exits 0. Each job must instead
  - run the full dry run, assert exit 1, the refusal text and every other step's plan header;
  - run every step but cli with --only, once each, and assert exit 0;
  - not keep a step that runs a plain `install.sh` and expects success.
The step list is read from install.sh's usage comment, so a new step that isn't added to the
CI list fails here.

A dry run with no tool installed never reaches install.sh's downgrade check, so each job also
runs tools/downgrade-cases.sh, which gives the installer a fake installed rtk, four ways. Tested here: that each job has that step, and, by running the script with the bash on
PATH in a temp copy of the tree, that it passes on the real install.sh and fails the right case
on a broken one. Stand-in installers cover the script's checks that no small break of the real
one reaches. The runs are started together, and no test sends a signal to anything.
"""
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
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


DOWNGRADE_NAME = "the downgrade check"
DOWNGRADE_RUN = {
    "bash32": 'docker run --rm --network none -v "$PWD:/w:ro" -w /w "$BASH32" '
              "bash tools/downgrade-cases.sh 3.2",
    "macos": "/bin/bash tools/downgrade-cases.sh 3.2",
}


class DowngradeStep(unittest.TestCase):
    def test_each_job_runs_the_downgrade_cases_in_one_step(self):
        for job, command in DOWNGRADE_RUN.items():
            with self.subTest(job=job):
                found = step_named(job, DOWNGRADE_NAME)
                self.assertEqual(len(found), 1, f"{job}: need one step named for the downgrade check")
                run = found[0][1].strip()
                self.assertEqual(run, command)
                if job == "bash32":
                    self.assertIn('-v "$PWD:/w:ro"', run)
                    self.assertIn("--network none", run)


SCRIPT = ROOT / "tools" / "downgrade-cases.sh"
CASES = ("older", "newer", "slow", "hangs")
RTK_PIN_TEXT = (ROOT / "pins" / "rtk.env").read_text()
PIN = re.search(r"^RTK_TAG=v(\S+)$", RTK_PIN_TEXT, re.M).group(1)
NEWER = f"{int(PIN.split('.')[0]) + 1}.0.0"
LIMIT = 90

KILL_LINE = '  if still_running "$pid"; then kill -KILL "$pid" || true; fi\n'
WAIT_LINE = '  wait "$pid" || rc=$?\n'
POLL_LINE = "  local pid polls=0 limit=50 nap=0.1 rc=0\n"

# name: (old, new), one exact replacement in install.sh.
BROKEN = {
    "no-kill": (KILL_LINE, ""),
    "left-running": (KILL_LINE + WAIT_LINE, ""),
    "newer-let-through": ('  if version_newer "$installed" "$against"; then\n', "  if false; then\n"),
    "never-asks": ("  installed='' unknown_build=0\n", "  installed='' unknown_build=0; return 0\n"),
    "short-limit": (POLL_LINE, POLL_LINE.replace("limit=50", "limit=5")),
}

# An installer that does what the four cases expect, at once: the fake is run with a `sleep` of
# its own that returns immediately, so no case waits and no fake is left.
STAND_IN = """#!/usr/bin/env bash
[[ "$*" == "--only rtk" ]] || exit 64
mkdir -p "$HOME/nap"
printf '#!/bin/sh\\nexit 0\\n' > "$HOME/nap/sleep"
chmod +x "$HOME/nap/sleep"
said=$(PATH="$HOME/nap:$PATH" "$HOME/.local/bin/rtk" --version)
case $said in
  'rtk 0.0.0') exit 0 ;;
  '')
    echo "the installed rtk version can't be read" >&2
    exit 1 ;;
  *)
    echo "the installed rtk is ${said#rtk }, newer than the pinned @PIN@" >&2
    echo "(--allow-downgrade replaces it)" >&2
    exit 1 ;;
esac
""".replace("@PIN@", PIN)

ASK_LINE = 'said=$(PATH="$HOME/nap:$PATH" "$HOME/.local/bin/rtk" --version)\n'
# The right answers, read from the fake's text: it is never run.
GUESS_LINES = f"""body=$(cat "$HOME/.local/bin/rtk")
case $body in
  *'sleep 20'*) said='' ;;
  *'rtk 0.0.0'*) said='rtk 0.0.0' ;;
  *) said='rtk {NEWER}' ;;
esac
"""

# name: (old, new, the cases that must fail), one exact replacement in the stand-in.
STAND_INS = {
    "older-exit-1": ("'rtk 0.0.0') exit 0 ;;", "'rtk 0.0.0') exit 1 ;;", ("older", "slow")),
    "newer-exit-0": ('replaces it)" >&2\n    exit 1 ;;', 'replaces it)" >&2\n    exit 0 ;;', ("newer",)),
    "newer-no-versions": (f"newer than the pinned {PIN}", "too new", ("newer",)),
    "newer-no-flag": ("--allow-downgrade replaces it", "see the docs", ("newer",)),
    "hangs-exit-0": ('read" >&2\n    exit 1 ;;', 'read" >&2\n    exit 0 ;;', ("hangs",)),
    "hangs-no-reason": ("version can't be read", "version is a mystery", ("hangs",)),
    "fake-never-asked": (ASK_LINE, GUESS_LINES, CASES),
}


class DowngradeCases(unittest.TestCase):
    """tools/downgrade-cases.sh, run against the real install.sh and against broken ones."""

    @classmethod
    def setUpClass(cls):
        cls.runs = {}
        if not SCRIPT.is_file():
            return
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.base = pathlib.Path(tmp.name)
        cls.bash = shutil.which("bash")
        cls.version = subprocess.run(
            [cls.bash, "-c", 'echo "${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}"'],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, check=True,
        ).stdout.strip()
        major, minor = cls.version.split(".")
        cls.other_version = f"{int(major) + 1}.{minor}"

        started = {"real": cls.start("real", INSTALL, relative=True)}
        for name, (old, new) in BROKEN.items():
            started[name] = cls.start(name, INSTALL.replace(old, new, 1))
        started["stand-in"] = cls.start("stand-in", STAND_IN)
        for name, (old, new, _) in STAND_INS.items():
            started[name] = cls.start(name, STAND_IN.replace(old, new, 1))
        tag = f"RTK_TAG=v{PIN}\n"
        started["new-pin"] = cls.start("new-pin", INSTALL, pin=RTK_PIN_TEXT.replace(tag, "RTK_TAG=v7.8.9\n"))
        started["no-pin"] = cls.start("no-pin", INSTALL, pin=RTK_PIN_TEXT.replace(tag, ""))
        for name, args in (("wrong-version", [cls.other_version]), ("no-argument", []),
                           ("two-arguments", [cls.version, cls.version]), ("one-number", ["3"])):
            started[name] = cls.start(name, INSTALL, args=args)
        cls.runs = {name: cls.finish(*run) for name, run in started.items()}

    @classmethod
    def start(cls, name, install, pin=None, args=None, relative=False):
        """Start the script in its own copy of the tree: (process, the run's directory)."""
        top = cls.base / name
        tree, home, scratch = top / "tree", top / "home", top / "scratch"
        for d in (tree / "tools", home, scratch):
            d.mkdir(parents=True)
        shutil.copytree(ROOT / "pins", tree / "pins")
        if pin is not None:
            (tree / "pins" / "rtk.env").write_text(pin)
        (tree / "install.sh").write_text(install)
        shutil.copy(SCRIPT, tree / "tools" / SCRIPT.name)
        env = {k: v for k, v in os.environ.items() if k != "BASH_ENV"}
        env.update(HOME=str(home), TMPDIR=str(scratch))
        script = f"tools/{SCRIPT.name}" if relative else str(tree / "tools" / SCRIPT.name)
        # Into files, not pipes: a fake that is left running can't hold the collection up.
        with open(top / "out", "wb") as out, open(top / "err", "wb") as err:
            proc = subprocess.Popen(
                [cls.bash, script, *([cls.version] if args is None else args)],
                cwd=tree if relative else top, env=env,
                stdin=subprocess.DEVNULL, stdout=out, stderr=err,
            )
        return proc, top

    @staticmethod
    def finish(proc, top):
        try:
            code = proc.wait(timeout=LIMIT)
        except subprocess.TimeoutExpired:
            code = None  # not signalled: the test fails and the run ends by itself
        return {
            "code": code,
            "out": (top / "out").read_text(errors="replace"),
            "err": (top / "err").read_text(errors="replace"),
            "home": sorted(p.name for p in (top / "home").iterdir()),
            "scratch": sorted(p.name for p in (top / "scratch").iterdir()),
        }

    def setUp(self):
        self.assertTrue(SCRIPT.is_file(), "tools/downgrade-cases.sh is missing")

    def case_lines(self, run):
        """[(ok or FAIL, case name, why)] in the order printed."""
        return re.findall(r"^(ok|FAIL): (\S+?)(?:: (.*))?$", run["out"], re.M)

    def assert_cases(self, name, failed=()):
        """The run printed all four cases, failing exactly those in `failed`; returns the reasons."""
        run = self.runs[name]
        said = f"{name}: exit {run['code']}\n{run['out']}{run['err']}"
        got = [(status, case) for status, case, _ in self.case_lines(run)]
        self.assertEqual(got, [("FAIL" if c in failed else "ok", c) for c in CASES], said)
        self.assertEqual(run["code"], 1 if failed else 0, said)
        summary = f"downgrade cases: all 4 passed under bash {self.version}"
        if failed:
            self.assertNotIn("all 4 passed", run["out"], said)
        else:
            self.assertTrue(run["out"].rstrip("\n").split("\n")[-1].startswith(summary), said)
        return {case: why for status, case, why in self.case_lines(run) if status == "FAIL"}

    def assert_broken(self, name, failed):
        old = BROKEN[name][0]
        self.assertEqual(INSTALL.count(old), 1, f"install.sh no longer holds exactly once: {old!r}")
        return self.assert_cases(name, failed)

    def assert_refused(self, name, code):
        """The script stopped with `code` before any case."""
        run = self.runs[name]
        said = f"{name}: exit {run['code']}\n{run['out']}{run['err']}"
        self.assertEqual(run["code"], code, said)
        self.assertEqual(self.case_lines(run), [], said)
        return said

    def test_the_real_install_sh_passes_all_four_cases(self):
        self.assert_cases("real")

    def test_nothing_is_left_in_the_callers_home_or_temp_directory(self):
        self.assert_cases("real")
        self.assertEqual(self.runs["real"]["home"], [])
        self.assertEqual(self.runs["real"]["scratch"], [])

    def test_without_the_kill_only_the_hanging_tool_fails(self):
        why = self.assert_broken("no-kill", ("hangs",))
        # It ran to its own end, so it is the time limit that catches this one.
        self.assertNotIn("still running", why["hangs"])

    def test_a_version_command_left_running_is_reported(self):
        why = self.assert_broken("left-running", ("hangs",))
        self.assertIn("still running", why["hangs"])

    def test_letting_a_newer_tool_through_fails_the_newer_case(self):
        self.assert_broken("newer-let-through", ("newer",))
        self.assertRegex(self.runs["newer-let-through"]["out"], r"(?m)^\s+rtk:$",
                         "a failed case shows the installer's output, indented")

    def test_never_asking_the_tool_fails_all_four(self):
        self.assert_broken("never-asks", CASES)

    def test_a_poll_limit_too_short_for_a_slow_tool_fails_the_slow_case(self):
        self.assert_broken("short-limit", ("slow",))

    def test_the_stand_in_installer_passes_all_four_cases(self):
        self.assert_cases("stand-in")

    def test_each_of_the_scripts_checks_fails_its_own_case(self):
        for name, (old, _, failed) in STAND_INS.items():
            with self.subTest(stand_in=name):
                self.assertEqual(STAND_IN.count(old), 1, f"the stand-in holds other than once: {old!r}")
                self.assert_cases(name, failed)

    def test_a_changed_pin_still_passes(self):
        self.assertEqual(RTK_PIN_TEXT.count(f"RTK_TAG=v{PIN}\n"), 1)
        self.assert_cases("new-pin")

    def test_a_pin_file_with_no_tag_stops_before_any_case(self):
        said = self.assert_refused("no-pin", 1)
        self.assertTrue(self.runs["no-pin"]["err"].strip(), said)

    def test_another_bash_than_the_one_asked_for_stops_before_any_case(self):
        said = self.assert_refused("wrong-version", 1)
        err = self.runs["wrong-version"]["err"]
        self.assertIn(self.other_version, err, said)
        self.assertIn(self.version, err, said)

    def test_bad_usage_exits_2(self):
        for name in ("no-argument", "two-arguments", "one-number"):
            with self.subTest(run=name):
                said = self.assert_refused(name, 2)
                self.assertTrue(self.runs[name]["err"].strip(), said)


if __name__ == "__main__":
    unittest.main()
