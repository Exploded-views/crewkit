"""Tests for tools/mutate.py, the generic mutation runner."""
import errno
import fcntl
import contextlib
import importlib.util
import io
import json
import os
import pathlib
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "tools" / "mutate.py"
sys.path.insert(0, str(SCRIPT.parent))
import mutate  # noqa: E402  (the pure helpers are tested directly)
import signal_scope  # noqa: E402  (patched where a test needs a refusal; never confined in this process)
import safe_kill  # noqa: E402  (the guarded signal helper mutate.py sends through)

# Run a script as if this machine could not confine (libc has no call to make): argv is SCRIPT ARGS...
NOSCOPE = """
import ctypes, runpy, sys
class Dead:
    def syscall(self, *a):
        ctypes.set_errno(38)
        return -1
    def prctl(self, *a):
        ctypes.set_errno(1)
        return -1
ctypes.CDLL = lambda *a, **k: Dead()
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")
"""
# A suite that records, outside the tree, whether it may signal its parent and a process the test started.
SCOPE_SUITE = """import os
def p(pid):
    try:
        os.kill(pid, 0)
        return 'allowed'
    except PermissionError:
        return 'refused'
with open(RECORD, 'a') as fh:
    fh.write(p(os.getppid()) + ' ' + p(int(os.environ['OUTSIDE_PID'])) + '\\n')
"""

TARGET = """#!/usr/bin/env bash
check() { [[ $1 -gt 10 ]] || return 1; echo ok; }
check "$1"
"""
SUITE = """#!/usr/bin/env bash
set -e
bash t.sh 11 >/dev/null
! bash t.sh 5 >/dev/null
"""


class Mutate(unittest.TestCase):
    def repo(self, mutants, suite=SUITE, target=TARGET, **spec_extra):
        d = pathlib.Path(tempfile.mkdtemp())
        (d / "t.sh").write_text(target)
        (d / "suite.sh").write_text(suite)
        subprocess.run(["git", "init", "-q"], cwd=d, check=True)
        subprocess.run(["git", "add", "."], cwd=d, check=True)
        spec = d / "m.json"
        spec.write_text(json.dumps({"target": "t.sh", "suite": ["bash", "suite.sh"], "mutants": mutants,
                                    **spec_extra}))
        return d, spec

    def env(self, lock, **extra):
        """The environment without any lock token, pointing mutate.py at LOCK."""
        e = {k: v for k, v in os.environ.items() if k not in ("CI", "GITHUB_ACTIONS") and not k.startswith("BITC")}
        e["CREWKIT_HEAVY_LOCK"] = str(lock)
        e["CREWKIT_HEAVY_LOCK_TEST"] = "1"
        e.update(extra)
        return e

    def test_the_outer_bitc_variables_are_not_passed_to_mutate(self):
        # The gate runs the suite inside a bitc job, which exports BITC_JOB, BITC_DIR and friends.
        with mock.patch.dict(os.environ, {"BITC_JOB": "cafe0001", "BITC_DIR": "/outer"}):
            e = self.env("/x/heavy.lock")
        self.assertEqual([k for k in e if k.startswith("BITC")], [])

    def run_tool(self, d, spec, hold=True, args=(), **extra):
        """Run mutate.py on SPEC; with HOLD, as a child that inherits a descriptor holding the lock
        (as `flock <lock> python3 tools/mutate.py ...` gives it)."""
        lock = d / "heavy.lock"
        fd = os.open(lock, os.O_RDWR | os.O_CREAT)
        try:
            if hold:
                fcntl.flock(fd, fcntl.LOCK_EX)
            argv = [*args, str(spec)] if spec is not None else list(args)
            return subprocess.run([sys.executable, str(SCRIPT), *argv], cwd=d, capture_output=True, text=True,
                                  pass_fds=(fd,) if hold else (), env=self.env(lock, **extra))
        finally:
            os.close(fd)

    def test_without_the_heavy_lock_it_refuses_and_runs_nothing(self):
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}])
        r = self.run_tool(d, spec, hold=False)
        self.assertEqual(r.returncode, 1)
        self.assertIn("heavy lock", r.stderr)
        self.assertIn("heavyq.sh", r.stderr)
        self.assertNotIn("killed", r.stdout)

    def test_ci_is_no_way_round_a_guarded_host(self):
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}])
        self.assertEqual(self.run_tool(d, spec, hold=False, CI="true", GITHUB_ACTIONS="true").returncode, 1)

    def test_a_guarded_line_is_killed(self):
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}])
        r = self.run_tool(d, spec)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("killed", r.stdout)

    def test_a_survivor_fails_the_run(self):
        d, spec = self.repo([{"name": "harmless", "old": "echo ok", "new": "echo fine"}])
        r = self.run_tool(d, spec)
        self.assertEqual(r.returncode, 1)
        self.assertIn("SURVIVED", r.stdout)

    PINNED_MTIME_SUITE = """import os
import sys

# Pin the module's mtime BEFORE importing it, so every run sees the same whole second.
os.utime(os.path.join("lib", "m.py"), (1000000000, 1000000000))
sys.path.insert(0, "lib")
import m

sys.exit(1 if m.f() == 20 else 0)
"""

    def test_same_size_mutants_of_an_imported_module_do_not_share_cached_bytecode(self):
        # The suite imports the target. Python reuses lib/__pycache__/m.*.pyc when the source's
        # mtime (whole seconds) and size equal what the .pyc recorded, so two same-size mutants
        # written in one second could share a .pyc: the second would run the first's code.
        # The suite pins the mtime, so "the same second" holds on every run.
        # Order, with the mtime pinned each time:
        #   baseline  (return 1,  size S):   no .pyc yet; compiled and cached as (T, S); passes.
        #   mutant 1  (return 20, size S+1): size differs from the cached S, so it is recompiled and
        #             cached as (T, S+1); f() == 20, the suite rejects it: killed.
        #   mutant 2  (return 30, size S+1): mtime and size match the cached .pyc, so a runner that
        #             leaves the cache alone runs mutant 1's code, f() == 20, and wrongly reports it
        #             killed. With the cache neutralised, f() == 30, which the suite accepts: SURVIVED.
        # The original is deliberately a different size from the mutants, so the baseline's .pyc
        # cannot be reused by mutant 1 and the only reuse left is between the two mutants.
        d = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, d, True)
        (d / "lib").mkdir()
        (d / "lib" / "m.py").write_text("def f():\n    return 1\n")
        (d / "suite.py").write_text(self.PINNED_MTIME_SUITE)
        subprocess.run(["git", "init", "-q"], cwd=d, check=True)
        subprocess.run(["git", "add", "."], cwd=d, check=True)
        spec = d / "m.json"
        spec.write_text(json.dumps({
            "target": "lib/m.py", "suite": [sys.executable, "suite.py"],
            "mutants": [{"name": "rejected value", "old": "return 1", "new": "return 20"},
                        {"name": "accepted value", "old": "return 1", "new": "return 30"}]}))
        # A caller's own bytecode settings would hide the bug.
        clean = {k: v for k, v in os.environ.items() if k not in ("PYTHONDONTWRITEBYTECODE", "PYTHONPYCACHEPREFIX")}
        with mock.patch.dict(os.environ, clean, clear=True):
            r = self.run_tool(d, spec)
        self.assertRegex(r.stdout, r"(?m)^  killed {7}rejected value$")
        self.assertRegex(r.stdout, r"(?m)^  SURVIVED {5}accepted value$")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)

    ISOLATED_CHILD = """import os
import sys

# Pin the module's mtime BEFORE importing it, in the child that does the import, so every
# run sees the same whole second. -I drops the script directory and PYTHONPATH, so the
# module's directory is put on sys.path here.
os.utime(os.path.join("lib", "m.py"), (1000000000, 1000000000))
sys.path.insert(0, "lib")
import m

sys.exit(1 if m.f() == 20 else 0)
"""

    ISOLATED_SUITE = """import subprocess
import sys

# The check runs in a child started with -I, which ignores every PYTHON* variable.
sys.exit(subprocess.run([sys.executable, "-I", "child.py"]).returncode)
"""

    def test_same_size_mutants_do_not_share_bytecode_with_a_suite_child_that_ignores_the_environment(self):
        # Same arrangement as the same-size test above, but the suite's check runs in a child
        # started with `python -I`. Such a child ignores PYTHONDONTWRITEBYTECODE and
        # PYTHONPYCACHEPREFIX, so settings that reach the suite only through the environment do
        # not reach it. It writes and reads the in-tree lib/__pycache__/m.*.pyc, keyed by mtime
        # and size, so the second same-size mutant could run the first one's code. Expected:
        # killed, then SURVIVED, exit 1; with shared bytecode it would be killed twice, exit 0.
        d = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, d, True)
        (d / "lib").mkdir()
        (d / "lib" / "m.py").write_text("def f():\n    return 1\n")
        (d / "child.py").write_text(self.ISOLATED_CHILD)
        (d / "suite.py").write_text(self.ISOLATED_SUITE)
        subprocess.run(["git", "init", "-q"], cwd=d, check=True)
        subprocess.run(["git", "add", "."], cwd=d, check=True)
        spec = d / "m.json"
        spec.write_text(json.dumps({
            "target": "lib/m.py", "suite": [sys.executable, "suite.py"],
            "mutants": [{"name": "rejected value", "old": "return 1", "new": "return 20"},
                        {"name": "accepted value", "old": "return 1", "new": "return 30"}]}))
        clean = {k: v for k, v in os.environ.items() if k not in ("PYTHONDONTWRITEBYTECODE", "PYTHONPYCACHEPREFIX")}
        with mock.patch.dict(os.environ, clean, clear=True):
            r = self.run_tool(d, spec)
        self.assertRegex(r.stdout, r"(?m)^  killed {7}rejected value$")
        self.assertRegex(r.stdout, r"(?m)^  SURVIVED {5}accepted value$")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)

    CACHE_SUITE = """import json
import os
import pathlib
import subprocess
import sys

record = pathlib.Path(sys.argv[1])
earlier = [json.loads(l)["prefix"] for l in record.read_text().splitlines()] if record.exists() else []
prefix = os.environ.get("PYTHONPYCACHEPREFIX")
seen = {"prefix": prefix, "flag": os.environ.get("PYTHONDONTWRITEBYTECODE"),
        # not the whole folder: this program has compiled its own imports into it by now
        "start": len(list(pathlib.Path(prefix).rglob("m.*.pyc"))) if prefix else None,
        "in_tree": bool(prefix) and pathlib.Path(prefix).resolve().is_relative_to(pathlib.Path.cwd().resolve()),
        "earlier_left": [p for p in earlier if p and os.path.exists(p)]}
# a program that the suite starts, as a bats suite starts the tool under test
subprocess.run([sys.executable, "-c", "import sys; sys.path.insert(0, 'lib'); import m"], check=True)
seen["compiled"] = len(list(pathlib.Path(prefix).rglob("m.*.pyc"))) if prefix else None
with record.open("a") as fh:
    fh.write(json.dumps(seen) + "\\n")
"""

    def test_no_compiled_file_goes_from_one_suite_run_into_the_next(self):
        # Each run (the baseline and every mutant) gets a cache folder of its own: outside the tree,
        # with nothing of the target in it when the run starts, gone before the next one starts.
        # Nothing compiled in one run can then stand in for a mutant of another. The folder may be
        # written: a suite that starts many Python programs compiles each module once a run, not
        # again at every start.
        d = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, d, True)
        tree = d / "tree"
        tree.mkdir()
        record = d / "record.txt"  # outside the tree
        (tree / "lib").mkdir()
        (tree / "lib" / "m.py").write_text("def f():\n    return 1\n")
        (tree / "suite.py").write_text(self.CACHE_SUITE)
        subprocess.run(["git", "init", "-q"], cwd=tree, check=True)
        subprocess.run(["git", "add", "."], cwd=tree, check=True)
        spec = tree / "m.json"
        spec.write_text(json.dumps({
            "target": "lib/m.py", "suite": [sys.executable, "suite.py", str(record)],
            "mutants": [{"name": "first value", "old": "return 1", "new": "return 20"},
                        {"name": "second value", "old": "return 1", "new": "return 30"}]}))
        # The caller's own settings must not reach the suite: writing off, and a folder shared by all runs.
        shared = d / "callers-cache"
        shared.mkdir()
        with mock.patch.dict(os.environ, {"PYTHONDONTWRITEBYTECODE": "1", "PYTHONPYCACHEPREFIX": str(shared)}):
            r = self.run_tool(tree, spec)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)  # the suite accepts both mutants
        self.assertEqual(r.stdout.count("SURVIVED"), 2, r.stdout + r.stderr)
        runs = [json.loads(line) for line in record.read_text().splitlines()]
        self.assertEqual(len(runs), 3, runs)  # the baseline and two mutants
        for run in runs:
            self.assertIsNone(run["flag"], runs)
            self.assertTrue(run["prefix"], runs)
            self.assertNotEqual(run["prefix"], str(shared), runs)
            self.assertFalse(run["in_tree"], runs)
            self.assertEqual(run["start"], 0, runs)
            self.assertEqual(run["compiled"], 1, runs)
            self.assertEqual(run["earlier_left"], [], runs)
        self.assertEqual(len({run["prefix"] for run in runs}), 3, runs)
        self.assertFalse(os.path.exists(runs[-1]["prefix"]), "the last run's cache folder is left behind")

    def test_the_check_workflows_runner_gives_each_suite_run_a_new_empty_cache_folder(self):
        # tools/mutate-check-workflows.py has a fixed target, mutants and suite, and its tree is its
        # own temp copy, so a same-size reuse cannot be arranged from outside. What can be checked
        # without running the real suites is what each suite process gets: a cache folder of its own
        # that is empty, may be written, and is gone before the next run.
        path = SCRIPT.parent / "mutate-check-workflows.py"
        loaded = importlib.util.spec_from_file_location("mutate_check_workflows_under_test", path)
        runner = importlib.util.module_from_spec(loaded)
        loaded.loader.exec_module(runner)
        import heavy_lock
        seen = []

        def fake_run(argv, **kw):
            env = kw.get("env")
            self.assertIsNotNone(env, "the suite runs with the caller's environment unchanged")
            prefix = env.get("PYTHONPYCACHEPREFIX")
            self.assertTrue(prefix)
            # not assertNotIn: on a failure it would print the whole environment into the log
            self.assertFalse("PYTHONDONTWRITEBYTECODE" in env, "the caller's PYTHONDONTWRITEBYTECODE reaches the suite")
            self.assertEqual(os.listdir(prefix), [], "the cache folder isn't empty when the run starts")
            self.assertEqual([p for p in seen if os.path.exists(p)], [], "an earlier run's cache folder is still there")
            pathlib.Path(prefix, "compiled.pyc").write_bytes(b"from this run")
            seen.append(prefix)
            # the unmutated baseline passes, every mutant "fails the suite" (is killed)
            return mock.Mock(returncode=0 if len(seen) == 1 else 1)

        with tempfile.TemporaryDirectory() as shared, \
                mock.patch.object(heavy_lock, "proof", return_value=True), \
                mock.patch.object(runner.subprocess, "run", side_effect=fake_run), \
                mock.patch.dict(os.environ, {"PYTHONDONTWRITEBYTECODE": "1", "PYTHONPYCACHEPREFIX": shared}), \
                contextlib.redirect_stdout(io.StringIO()):
            runner.main()
            self.assertNotIn(shared, seen)
        self.assertGreaterEqual(len(seen), 3)
        self.assertEqual(len(set(seen)), len(seen), "a cache folder is reused between suite runs")
        self.assertFalse(os.path.exists(seen[-1]), "the last run's cache folder is left behind")

    def test_the_check_workflows_runner_gives_each_suite_run_its_own_temp_folder_and_removes_it(self):
        path = SCRIPT.parent / "mutate-check-workflows.py"
        loaded = importlib.util.spec_from_file_location("mutate_check_workflows_temp_folders", path)
        runner = importlib.util.module_from_spec(loaded)
        loaded.loader.exec_module(runner)
        import heavy_lock
        base = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(MutateTempFolders.drop, base)
        seen = []

        def fake_run(argv, **kw):
            # The suite: it leaves a folder with a file in its temp folder, and takes the rights from it.
            own = kw["env"].get("TMPDIR") or str(base)
            seen.append((own, sorted(os.listdir(own)), [t for t, _, _ in seen if os.path.lexists(t)]))
            shut = pathlib.Path(tempfile.mkdtemp(dir=own))
            (shut / "file").write_text("x")
            shut.chmod(0)
            return mock.Mock(returncode=0 if len(seen) == 1 else 1)

        with mock.patch.object(heavy_lock, "proof", return_value=True), \
                mock.patch.object(runner.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(tempfile, "tempdir", str(base)), \
                mock.patch.dict(os.environ, {"TMPDIR": str(base)}), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(runner.main(), 0)
        self.assertGreaterEqual(len(seen), 3)
        self.assertEqual(os.listdir(base), [])
        self.assertEqual(len({own for own, _, _ in seen}), len(seen), "a temp folder is reused between suite runs")
        for own, held, earlier in seen:
            self.assertTrue(own.startswith(str(base) + os.sep), own)
            self.assertEqual((held, earlier), ([], []), "something of an earlier run was still there")

    # Containment: a suite started by mutate.py cannot signal anything outside itself.
    def scope_repo(self):
        d = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, d, True)
        record = pathlib.Path(tempfile.mkdtemp()) / "record.txt"  # outside the tree
        self.addCleanup(shutil.rmtree, record.parent, True)
        (d / "lib").mkdir()
        (d / "lib" / "m.py").write_text("def f():\n    return 1\n")
        (d / "suite.py").write_text(SCOPE_SUITE.replace("RECORD", repr(str(record))))
        subprocess.run(["git", "init", "-q"], cwd=d, check=True)
        subprocess.run(["git", "add", "."], cwd=d, check=True)
        spec = d / "m.json"
        spec.write_text(json.dumps({"target": "lib/m.py", "suite": [sys.executable, "suite.py"],
                                    "mutants": [{"name": "other value", "old": "return 1", "new": "return 20"}]}))
        return d, spec, record

    def outside_process(self):
        sleeper = subprocess.Popen(["sleep", "120"])
        self.addCleanup(lambda: (sleeper.kill(), sleeper.wait()))
        return sleeper.pid

    def run_held(self, d, argv, hold=True, preexec_fn=None, **extra):
        lock = d / "heavy.lock"
        fd = os.open(lock, os.O_RDWR | os.O_CREAT)
        try:
            if hold:
                fcntl.flock(fd, fcntl.LOCK_EX)
            return subprocess.run(argv, cwd=d, capture_output=True, text=True, timeout=120,
                                  pass_fds=(fd,) if hold else (), env=self.env(lock, **extra),
                                  preexec_fn=preexec_fn)
        finally:
            os.close(fd)

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_the_baseline_and_every_mutant_run_in_a_scope_that_reaches_neither_the_runner_nor_anything_outside(self):
        d, spec, record = self.scope_repo()
        outside = self.outside_process()
        r = self.run_tool(d, spec, OUTSIDE_PID=str(outside))
        self.assertIn(r.returncode, (0, 1), r.stdout + r.stderr)
        self.assertEqual(record.read_text().splitlines(), ["refused refused"] * 2, r.stdout + r.stderr)  # baseline, mutant

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_a_refusal_before_the_run_exits_1_with_the_reason_before_any_copy_and_runs_no_suite(self):
        d, spec, record = self.scope_repo()
        tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        r = self.run_held(d, [sys.executable, "-I", "-c", NOSCOPE, str(SCRIPT), str(spec)],
                          TMPDIR=str(tmp), OUTSIDE_PID=str(os.getpid()))
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("mutate.py: refusing to run: ", r.stderr)
        self.assertFalse(record.exists(), "a suite ran although the scope was refused")
        self.assertNotIn("killed", r.stdout)
        self.assertNotIn("SURVIVED", r.stdout)
        self.assertEqual(list(tmp.iterdir()), [], "a copy was made before the refusal")

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_a_failing_baseline_still_fails_when_sigchld_is_inherited_as_ignored(self):
        # With SIGCHLD ignored the kernel reaps the children itself and subprocess reads every result as 0:
        # a failing baseline would "pass" and every mutant "survive".
        def ignore_children():
            signal.signal(signal.SIGCHLD, signal.SIG_IGN)  # in the child only; it survives the exec
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}],
                            suite="exit 1\n")
        r = self.run_held(d, [sys.executable, str(SCRIPT), str(spec)], preexec_fn=ignore_children)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("the unmutated suite fails", r.stdout)
        self.assertNotIn("SURVIVED", r.stdout)
        self.assertNotIn("killed", r.stdout)

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_the_heavy_lock_refusal_comes_first(self):
        d, spec, record = self.scope_repo()
        r = self.run_held(d, [sys.executable, "-I", "-c", NOSCOPE, str(SCRIPT), str(spec)], hold=False,
                          OUTSIDE_PID=str(os.getpid()))
        self.assertEqual(r.returncode, 1)
        self.assertIn("heavy lock", r.stderr)
        self.assertNotIn("refusing to run", r.stderr)

    def second_launch_fails(self, failure, checks=(None, None)):
        """Run main() in-process with the second suite launch raising FAILURE; refusal_reason() answers
        CHECKS in turn (the up-front check, then the second one after the failure). Returns
        (rc, stdout, stderr, starts, tmp): tmp is the directory every temp tree was made in."""
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}])
        tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        real = subprocess.Popen
        starts = []

        def popen(*a, **kw):
            if kw.get("start_new_session"):  # a suite launch (git and bash -n are not)
                starts.append(1)
                if len(starts) == 2:
                    raise failure
            return real(*a, **kw)

        sigs = (signal.SIGTERM, signal.SIGHUP, signal.SIGINT)
        saved = {s: signal.getsignal(s) for s in sigs}
        cwd = os.getcwd()

        def restore():
            os.chdir(cwd)
            mutate._HANDLED.clear()
            for s, h in saved.items():
                signal.signal(s, h)
        self.addCleanup(restore)
        out, err = io.StringIO(), io.StringIO()
        os.chdir(d)
        with mock.patch.object(tempfile, "tempdir", str(tmp)), \
                mock.patch.object(mutate.heavy_lock, "proof", return_value=True), \
                mock.patch.object(signal_scope, "refusal_reason", side_effect=list(checks)), \
                mock.patch.object(mutate.subprocess, "Popen", popen), \
                mock.patch.object(safe_kill, "kill_group", wraps=safe_kill.kill_group), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = mutate.main([str(spec)])
        return rc, out.getvalue(), err.getvalue(), starts, tmp

    def test_a_launch_that_fails_on_the_second_suite_run_ends_the_run_with_no_kill_and_no_survivor(self):
        rc, out, err, starts, tmp = self.second_launch_fails(subprocess.SubprocessError("preexec boom"))
        self.assertEqual(rc, 1, out + err)
        self.assertEqual(len(starts), 2)
        self.assertNotIn("killed", out)
        self.assertNotIn("SURVIVED", out)
        self.assertIn("mutate.py: ", err)
        self.assertIn("preexec boom", err)
        self.assertIn("no reason found on a second check", err)
        self.assertEqual(list(tmp.iterdir()), [], "the temp tree was left behind")

    def test_a_launch_that_fails_with_an_os_error_ends_the_run_the_same_way(self):
        rc, out, err, starts, tmp = self.second_launch_fails(FileNotFoundError(2, "suite binary gone"))
        self.assertEqual(rc, 1, out + err)
        self.assertEqual(len(starts), 2)
        self.assertNotIn("killed", out)
        self.assertNotIn("SURVIVED", out)
        self.assertNotIn("Traceback", err)
        self.assertIn("mutate.py: the suite could not be started, the run is stopped: ", err)
        self.assertIn("suite binary gone", err)
        self.assertEqual(list(tmp.iterdir()), [], "a temp tree was left behind")

    def test_stop_group_and_sweep_group_refuse_a_target_that_is_not_a_real_pgid_and_send_nothing(self):
        # A mocked Popen has a mock for a pid, which counts as 1: that becomes kill(-1). os.kill and
        # os.killpg are patched first, so even a failing test cannot signal anything.
        proc_with = lambda pid: mock.Mock(pid=pid, **{"poll.return_value": None})
        with mock.patch.object(os, "kill") as kill, mock.patch.object(os, "killpg") as killpg, \
                mock.patch.object(mutate.time, "sleep"):
            for label, pid in (("mock", mock.MagicMock()), ("one", 1), ("zero", 0), ("minus one", -1)):
                with self.subTest(call="stop_group", pid=label):
                    with self.assertRaises(safe_kill.UnsafeTarget):
                        mutate.stop_group(proc_with(pid))
                with self.subTest(call="sweep_group", pid=label):
                    with self.assertRaises(safe_kill.UnsafeTarget):
                        mutate.sweep_group(pid)
            self.assertEqual(kill.call_count, 0, "os.kill was called")
            self.assertEqual(killpg.call_count, 0, "os.killpg was called")

    def test_a_refused_launch_names_the_likely_reason_from_a_second_check(self):
        rc, out, err, _, _ = self.second_launch_fails(subprocess.SubprocessError("preexec boom"),
                                                     checks=(None, "the scope went away, test"))
        self.assertEqual(rc, 1, out + err)
        self.assertIn("the scope went away, test", err)
        self.assertNotIn("no reason found", err)

    def test_an_old_string_that_isnt_unique_fails(self):
        d, spec = self.repo([{"name": "ambiguous", "old": "1", "new": "2"}])
        r = self.run_tool(d, spec)
        self.assertEqual(r.returncode, 1)
        self.assertIn("NOT APPLIED", r.stdout)

    def test_a_mutant_that_doesnt_parse_is_invalid_not_killed(self):
        d, spec = self.repo([{"name": "broken", "old": "echo ok; }", "new": "echo ok; ( }"}])
        r = self.run_tool(d, spec)
        self.assertEqual(r.returncode, 1)
        self.assertIn("INVALID", r.stdout)

    def test_a_symlink_to_the_target_runs_the_mutant(self):
        # The suite runs the target through a tracked symlink (as git hooks are): the copy must
        # keep it a link, or the suite runs an unmutated copy and every mutant survives.
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}],
                            suite=SUITE.replace("t.sh", "link.sh"))
        (d / "link.sh").symlink_to("t.sh")
        subprocess.run(["git", "add", "link.sh"], cwd=d, check=True)
        r = self.run_tool(d, spec)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("killed", r.stdout)

    def test_a_target_that_is_a_symlink_is_refused(self):
        # The mutant would be written through the link: into the real tree, if it is absolute.
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}])
        (d / "link.sh").symlink_to(d / "t.sh")
        subprocess.run(["git", "add", "link.sh"], cwd=d, check=True)
        spec.write_text(spec.read_text().replace('"target": "t.sh"', '"target": "link.sh"'))
        r = self.run_tool(d, spec)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("symlink", r.stdout)
        self.assertNotIn("killed", r.stdout)
        self.assertEqual((d / "t.sh").read_text(), TARGET)

    def test_an_absolute_link_into_the_repo_points_into_the_copy(self):
        # A copied absolute link would run the real, unmutated file: every mutant would survive.
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}],
                            suite=SUITE.replace("t.sh", "link.sh"))
        (d / "link.sh").symlink_to(d / "t.sh")
        subprocess.run(["git", "add", "link.sh"], cwd=d, check=True)
        r = self.run_tool(d, spec)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("killed", r.stdout)
        self.assertEqual((d / "t.sh").read_text(), TARGET)

    def test_a_link_that_leaves_the_tree_is_refused(self):
        for dest in ("../outside.sh", "/etc/hosts"):
            with self.subTest(dest=dest):
                d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}])
                (d / "out.sh").symlink_to(dest)
                subprocess.run(["git", "add", "out.sh"], cwd=d, check=True)
                r = self.run_tool(d, spec)
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertIn("out.sh", r.stdout)
                self.assertIn("leaves the tree", r.stdout)
                self.assertNotIn("killed", r.stdout)

    def test_a_failing_baseline_stops_everything(self):
        d, spec = self.repo([{"name": "x", "old": "echo ok", "new": "echo no"}], suite="exit 1\n")
        r = self.run_tool(d, spec)
        self.assertEqual(r.returncode, 1)
        self.assertIn("unmutated suite fails", r.stdout)

    def test_the_real_tree_is_never_changed(self):
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}])
        self.run_tool(d, spec)
        self.assertEqual((d / "t.sh").read_text(), TARGET)

    def test_multi_line_old_strings_work(self):
        target = TARGET.replace("check \"$1\"\n", "check \"$1\"\nexit $?\n")
        d, spec = self.repo([{"name": "two lines", "old": "check \"$1\"\nexit $?", "new": "exit 0"}], target=target)
        r = self.run_tool(d, spec)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


    # A bats file's own watchdog (BATS_TEST_TIMEOUT, as tests/watcher-injection.bats sets with
    # ${BATS_TEST_TIMEOUT:-120}) decides how long a hung mutant costs; mutate.py sets it short.
    WATCHDOG_SUITE = """#!/usr/bin/env bash
set -e
echo "${BATS_TEST_TIMEOUT:-unset}" >> seen
timeout "${BATS_TEST_TIMEOUT:-60}" bash t.sh 11 >/dev/null
! timeout "${BATS_TEST_TIMEOUT:-60}" bash t.sh 5 >/dev/null
"""

    def test_suites_get_a_short_bats_test_timeout_whatever_the_caller_set(self):
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}],
                            suite=self.WATCHDOG_SUITE)
        seen = pathlib.Path(tempfile.mkdtemp()) / "seen"
        suite = (d / "suite.sh").read_text().replace(">> seen", f">> {seen}")
        (d / "suite.sh").write_text(suite)
        subprocess.run(["git", "add", "."], cwd=d, check=True)
        r = self.run_tool(d, spec, BATS_TEST_TIMEOUT="300")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        # The baseline and the mutant both ran with the mutation-run default.
        self.assertEqual(seen.read_text().split(), ["45", "45"])
        seen.unlink()
        r = self.run_tool(d, spec, MUTATE_BATS_TEST_TIMEOUT="7")
        self.assertEqual(seen.read_text().split(), ["7", "7"])

    def test_a_bad_mutate_bats_test_timeout_is_usage(self):
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}])
        for bad in ("0", "soon", "-3", "1.5", ""):
            r = self.run_tool(d, spec, MUTATE_BATS_TEST_TIMEOUT=bad)
            self.assertEqual(r.returncode, 2, bad)
            self.assertIn("MUTATE_BATS_TEST_TIMEOUT", r.stderr)

    def test_a_hung_mutant_is_killed_at_the_short_limit_and_counts_as_killed(self):
        d, spec = self.repo([{"name": "hangs", "old": "echo ok;", "new": "sleep 600;"}], suite=self.WATCHDOG_SUITE)
        import time
        t0 = time.monotonic()
        r = self.run_tool(d, spec, MUTATE_BATS_TEST_TIMEOUT="2")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("killed       hangs", r.stdout)
        # Not the file's own 60 s watchdog.
        self.assertLess(time.monotonic() - t0, 30)

    # Item 1 of the owner's issue: a per-mutant timeout.
    HANG = "echo $$ > {pidfile}; exec sleep 30;"

    def hanging_repo(self, **spec_extra):
        pidfile = pathlib.Path(tempfile.mkdtemp()) / "pid"
        d, spec = self.repo([{"name": "hangs", "old": "echo ok;", "new": self.HANG.format(pidfile=pidfile)}],
                            **spec_extra)
        return d, spec, pidfile

    def reap(self, pidfile):
        """Kill the recorded hung process (by exact pid) if the tool left it running."""
        try:
            pid = int(pidfile.read_text())
        except (OSError, ValueError):
            return False
        try:
            safe_kill.kill_process(pid, 0)
        except ProcessLookupError:
            return False
        safe_kill.kill_process(pid, signal.SIGKILL)
        return True

    def test_a_mutant_that_outlasts_mutant_timeout_is_a_timeout_not_a_kill(self):
        d, spec, pidfile = self.hanging_repo(mutant_timeout=2)
        t0 = time.monotonic()
        try:
            r = self.run_tool(d, spec)
        finally:
            left = self.reap(pidfile)
        took = time.monotonic() - t0
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("TIMEOUT      hangs (limit 2 s, baseline ", r.stdout)
        self.assertNotIn("killed", r.stdout)
        self.assertIn("1 timed out", r.stdout)
        self.assertFalse(left, "the hung suite was left running")
        self.assertLess(took, 2 + 5)

    def test_a_suite_that_ignores_term_is_killed_after_two_seconds(self):
        pidfile = pathlib.Path(tempfile.mkdtemp()) / "pid"
        stubborn = "echo $$ > %s; trap '' TERM; for i in $(seq 40); do sleep 1; done;" % pidfile
        d, spec = self.repo([{"name": "stubborn", "old": "echo ok;", "new": stubborn}], mutant_timeout=1)
        t0 = time.monotonic()
        try:
            r = self.run_tool(d, spec)
        finally:
            left = self.reap(pidfile)
        self.assertIn("TIMEOUT      stubborn (limit 1 s, baseline ", r.stdout)
        self.assertFalse(left, "TERM was ignored and nothing sent KILL")
        self.assertLess(time.monotonic() - t0, 1 + 2 + 5)

    def test_a_timeout_run_fails_even_when_every_other_mutant_is_killed(self):
        pidfile = pathlib.Path(tempfile.mkdtemp()) / "pid"
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"},
                             {"name": "hangs", "old": "echo ok;", "new": self.HANG.format(pidfile=pidfile)}],
                            mutant_timeout=2)
        try:
            r = self.run_tool(d, spec)
        finally:
            self.reap(pidfile)
        self.assertEqual(r.returncode, 1)
        self.assertIn("killed       bound removed", r.stdout)
        self.assertIn("TIMEOUT      hangs", r.stdout)

    def test_the_default_mutant_timeout_comes_from_the_baseline(self):
        for secs, want in ((0.2, 60), (19.9, 60), (20, 60), (20.1, 61), (95, 285), (95.2, 286)):
            with self.subTest(baseline=secs):
                self.assertEqual(mutate.default_mutant_timeout(secs, 0), want)

    def test_the_default_mutant_timeout_leaves_room_for_two_watchdog_hits(self):
        self.assertEqual(mutate.default_mutant_timeout(0.2, 45), 60 + 90)
        self.assertEqual(mutate.default_mutant_timeout(95.2, 7), 286 + 14)

    def test_two_tests_that_hit_the_bats_watchdog_are_a_kill_not_a_timeout(self):
        # Each hung test costs the watchdog's 31 s; two of them (62 s) pass the 60 s floor, and the
        # default must still let that mutant end as a kill.
        suite = """#!/usr/bin/env bash
a=0
timeout "$BATS_TEST_TIMEOUT" bash t.sh 11 >/dev/null || a=1
timeout "$BATS_TEST_TIMEOUT" bash t.sh 11 >/dev/null || a=1
exit $a
"""
        d, spec = self.repo([{"name": "hangs two", "old": "echo ok;", "new": "sleep 600;"}], suite=suite)
        r = self.run_tool(d, spec, MUTATE_BATS_TEST_TIMEOUT="31")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("killed       hangs two", r.stdout)

    def test_a_bad_mutant_timeout_is_a_spec_error(self):
        for bad in (0, -5, 1.5, 2.0, "30", True, None, [3], 3601, 10 ** 30):
            with self.subTest(bad=bad):
                d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}],
                                    mutant_timeout=bad)
                r = self.run_tool(d, spec)
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertIn("mutant_timeout", r.stdout)
                self.assertNotIn("killed", r.stdout)

    def test_a_good_mutant_timeout_is_accepted(self):
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}],
                            mutant_timeout=30)
        r = self.run_tool(d, spec)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    # Item 2: every line is flushed, so a run stopped from outside leaves its lines. The hang
    # outlasts the wait by far, and the line must be read while mutate.py still runs: its exit
    # flushes too, so a line read after the exit proves nothing (a late wake under load did that).
    def test_lines_are_flushed_when_stdout_is_a_file(self):
        pidfile = pathlib.Path(tempfile.mkdtemp()) / "pid"
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"},
                             {"name": "hangs", "old": "echo ok;", "new": f"echo $$ > {pidfile}; exec sleep 300;"}],
                            mutant_timeout=120)
        lock = d / "heavy.lock"
        out = d / "out.log"
        fd = os.open(lock, os.O_RDWR | os.O_CREAT)
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            with open(out, "w") as f:
                p = subprocess.Popen([sys.executable, str(SCRIPT), str(spec)], cwd=d, stdout=f,
                                     stderr=subprocess.STDOUT, pass_fds=(fd,), env=self.env(lock))
                try:
                    deadline = time.monotonic() + 30
                    while "killed       bound removed" not in out.read_text() and time.monotonic() < deadline:
                        time.sleep(0.1)
                    seen = out.read_text()
                    running = p.poll() is None
                finally:
                    p.send_signal(signal.SIGTERM)  # a background job's SIGINT may be ignored, and stays so
                    try:
                        p.wait(timeout=15)
                    except subprocess.TimeoutExpired:
                        p.kill()
                        p.wait()
                    self.reap(pidfile)
        finally:
            os.close(fd)
        self.assertTrue(running, "mutate.py ended before the line was read, so its exit may have flushed it")
        self.assertIn("killed       bound removed", seen)

    # Item 3: the first failing test, next to each kill.
    def test_first_failing_test_from_bats_tap(self):
        tap = "1..3\nok 1 fine\nnot ok 2 the guard refuses a bad head # in file x, line 3\nnot ok 3 later\n"
        self.assertEqual(mutate.first_failing(tap), "the guard refuses a bad head")

    def test_first_failing_test_from_unittest(self):
        out = ("..F\n====\nFAIL: test_b (tests.test_x.Case.test_b)\n----\nERROR: test_c (tests.test_x.Case.test_c)\n")
        self.assertEqual(mutate.first_failing(out), "tests.test_x.Case.test_b")
        old = "ERROR: test_c (tests.test_x.Case)\n"
        self.assertEqual(mutate.first_failing(old), "tests.test_x.Case.test_c")

    def test_first_failing_test_is_none_when_unparseable(self):
        self.assertIsNone(mutate.first_failing("boom\nexit 1\n"))
        self.assertIsNone(mutate.first_failing("ok 1 fine\n"))

    def test_first_failing_test_is_sanitised_and_capped(self):
        name = mutate.first_failing("not ok 1 \x1b[31mred\x07\x00 name\rx\n")
        self.assertEqual(name, "red namex")
        long = mutate.first_failing("not ok 1 " + "a" * 500 + "\n")
        self.assertEqual(len(long), 120)

    def test_a_kill_line_names_the_bats_test_that_caught_it(self):
        suite = SUITE.replace("set -e\n", "").replace("bash t.sh 11 >/dev/null\n",
                              "bash t.sh 11 >/dev/null || { echo '1..1'; echo 'not ok 1 accepts eleven # note'; exit 1; }\n")
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "return 1"}],
                            suite=suite)
        r = self.run_tool(d, spec)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("  killed       bound removed  [by: accepts eleven]\n", r.stdout)

    def test_a_kill_line_names_the_unittest_test_that_caught_it(self):
        suite = ("bash t.sh 11 >/dev/null || { echo 'FAIL: test_eleven (tests.test_t.Case.test_eleven)' >&2; exit 1; }\n")
        d, spec = self.repo([{"name": "m", "old": "echo ok;", "new": "exit 3;"}], suite=suite)
        r = self.run_tool(d, spec)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("  killed       m  [by: tests.test_t.Case.test_eleven]\n", r.stdout)

    def test_a_kill_without_a_parseable_test_has_no_by_part(self):
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}])
        r = self.run_tool(d, spec)
        self.assertIn("  killed       bound removed\n", r.stdout)
        self.assertNotIn("[by:", r.stdout)

    def test_a_hostile_test_name_cannot_inject_into_the_kill_line(self):
        suite = SUITE.replace("set -e\n", "").replace("bash t.sh 11 >/dev/null\n",
                              "bash t.sh 11 >/dev/null || { printf 'not ok 1 x\\033]0;pwned\\007 y\\n'; exit 1; }\n")
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "return 1"}],
                            suite=suite)
        r = self.run_tool(d, spec)
        self.assertNotIn("\x1b", r.stdout)
        self.assertNotIn("\x07", r.stdout)
        self.assertIn("[by: x y]", r.stdout)

    def test_the_largest_mutant_timeout_is_accepted(self):
        self.assertTrue(mutate.valid_mutant_timeout(3600))
        self.assertFalse(mutate.valid_mutant_timeout(3601))

    def test_ansi_sequences_are_removed_from_a_test_name(self):
        name = mutate.first_failing("not ok 1 a\x1b[1;31mb\x1b]8;;http://x\x07c\x1b]0;t\x1b\\d\x9b31me\n")
        self.assertEqual(name, "abcde")

    def test_every_unicode_other_and_separator_character_is_removed(self):
        for ch in ("\u202e", "\u2066", "\u200b", "\u2028", "\u2029", "\ue000", "\u0378", "\ud800", "\x7f", "\x85"):
            with self.subTest(ch=hex(ord(ch))):
                self.assertEqual(mutate.first_failing(f"not ok 1 a{ch}b\n"), "ab")

    # Signals: the suite lives in its own session, so mutate.py must end it itself.
    def start_tool(self, d, spec, tmp):
        lock = d / "heavy.lock"
        fd = os.open(lock, os.O_RDWR | os.O_CREAT)
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            return subprocess.Popen([sys.executable, str(SCRIPT), str(spec)], cwd=d, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL, pass_fds=(fd,), env=self.env(lock, TMPDIR=str(tmp)))
        finally:
            os.close(fd)

    def wait_for(self, path):
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            try:
                if path.read_text().strip():
                    return
            except OSError:
                pass
            time.sleep(0.05)
        self.fail("the suite never started")

    def alive(self, pidfile):
        """Whether the recorded process is still there (it gets a moment to go)."""
        pid = int(pidfile.read_text())
        for _ in range(40):
            try:
                safe_kill.kill_process(pid, 0)
            except ProcessLookupError:
                return False
            time.sleep(0.05)
        safe_kill.kill_process(pid, signal.SIGKILL)
        return True

    def test_a_signal_during_a_hung_mutant_ends_the_suite_and_removes_the_tree(self):
        for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            with self.subTest(sig=sig.name):
                d, spec, pidfile = self.hanging_repo(mutant_timeout=60)
                tmp = pathlib.Path(tempfile.mkdtemp())
                p = self.start_tool(d, spec, tmp)
                try:
                    self.wait_for(pidfile)
                    p.send_signal(sig)
                    p.wait(timeout=15)
                finally:
                    if p.poll() is None:
                        p.kill()
                        p.wait()
                self.assertFalse(self.alive(pidfile), "the hung suite outlived mutate.py")
                self.assertEqual(list(tmp.glob("crewkit-mutate-*")), [])
                self.assertEqual(p.returncode, 128 + sig)

    def test_a_signal_during_a_hung_baseline_ends_the_suite_and_removes_the_tree(self):
        for sig in (signal.SIGTERM, signal.SIGHUP):
            with self.subTest(sig=sig.name):
                pidfile = pathlib.Path(tempfile.mkdtemp()) / "pid"
                d, spec = self.repo([{"name": "m", "old": "echo ok;", "new": "echo fine;"}],
                                    suite=f"echo $$ > {pidfile}; exec sleep 30\n")
                tmp = pathlib.Path(tempfile.mkdtemp())
                p = self.start_tool(d, spec, tmp)
                try:
                    self.wait_for(pidfile)
                    p.send_signal(sig)
                    p.wait(timeout=15)
                finally:
                    if p.poll() is None:
                        p.kill()
                        p.wait()
                self.assertFalse(self.alive(pidfile), "the hung baseline outlived mutate.py")
                self.assertEqual(list(tmp.glob("crewkit-mutate-*")), [])

    def test_a_baseline_that_hangs_past_the_ceiling_stops_the_run(self):
        pidfile = pathlib.Path(tempfile.mkdtemp()) / "pid"
        d, spec = self.repo([{"name": "m", "old": "echo ok;", "new": "echo fine;"}],
                            suite=f"echo $$ > {pidfile}; exec sleep 30\n")
        saved = mutate.MAX_MUTANT_TIMEOUT
        mutate.MAX_MUTANT_TIMEOUT = 2
        out = io.StringIO()
        t0 = time.monotonic()
        try:
            with contextlib.redirect_stdout(out):
                rc = mutate.run_spec(d, spec, "45")
        finally:
            mutate.MAX_MUTANT_TIMEOUT = saved
        self.assertEqual(rc, 1)
        self.assertIn("the unmutated suite timed out", out.getvalue())
        self.assertLess(time.monotonic() - t0, 15)
        self.assertFalse(self.alive(pidfile))

    def test_a_process_left_behind_by_a_finished_suite_is_ended(self):
        pidfile = pathlib.Path(tempfile.mkdtemp()) / "pid"
        d, spec = self.repo([{"name": "leaves one", "old": "echo ok;",
                              "new": f"sleep 30 >/dev/null 2>&1 </dev/null & echo $! > {pidfile};"}])
        self.run_tool(d, spec)
        self.assertFalse(self.alive(pidfile), "a daemon of the finished suite was left running")

    # Fix round 2.
    STUBBORN = "echo $$ > {pidfile}; trap '' TERM; for i in $(seq 300); do sleep 0.1; done;"

    def test_a_second_signal_during_the_kill_grace_does_not_stop_the_cleanup(self):
        for sigs in ((signal.SIGTERM, signal.SIGTERM), (signal.SIGINT, signal.SIGINT), (signal.SIGHUP, signal.SIGTERM)):
            with self.subTest(sigs=[x.name for x in sigs]):
                pidfile = pathlib.Path(tempfile.mkdtemp()) / "pid"
                d, spec = self.repo([{"name": "stubborn", "old": "echo ok;", "new": self.STUBBORN.format(pidfile=pidfile)}],
                                    mutant_timeout=60)
                tmp = pathlib.Path(tempfile.mkdtemp())
                p = self.start_tool(d, spec, tmp)
                try:
                    self.wait_for(pidfile)
                    p.send_signal(sigs[0])
                    time.sleep(0.5)
                    if p.poll() is None:
                        p.send_signal(sigs[1])
                    p.wait(timeout=15)
                finally:
                    if p.poll() is None:
                        p.kill()
                        p.wait()
                self.assertFalse(self.alive(pidfile), "the TERM-ignoring suite outlived mutate.py")
                self.assertEqual(list(tmp.glob("crewkit-mutate-*")), [])
                self.assertEqual((d / "t.sh").read_text(), TARGET)

    def test_a_signal_while_the_suite_is_being_started_still_ends_it(self):
        d, spec = self.repo([{"name": "m", "old": "echo ok;", "new": "echo fine;"}], suite="exec sleep 30\n")
        real = mutate.subprocess.Popen
        started = []

        def popen_hit_by_a_signal(*a, **kw):
            mutate.on_signal(signal.SIGTERM, None)  # arrives while the child is being started
            started.append(real(*a, **kw))
            return started[-1]

        # A spy, not a stand-in: the Popen wrapper starts a real suite and the real group kill is wanted.
        spy = mock.patch.object(safe_kill, "kill_group", wraps=safe_kill.kill_group)
        mutate.subprocess.Popen = popen_hit_by_a_signal
        try:
            with spy, self.assertRaises(SystemExit) as cm:
                mutate.run_suite(["bash", str(d / "suite.sh")], d, dict(os.environ), 60)
        finally:
            mutate.subprocess.Popen = real
        self.assertEqual(cm.exception.code, 128 + signal.SIGTERM)
        gone = False
        for _ in range(60):
            try:
                safe_kill.kill_group(started[0].pid, 0)
            except (ProcessLookupError, PermissionError):
                gone = True
                break
            time.sleep(0.05)
        if not gone:
            safe_kill.kill_group(started[0].pid, signal.SIGKILL)
        self.assertTrue(gone, "the suite started by a signalled Popen was left running")

    # The kill grace ends in a finally, so a second signal there is survived either way; what the
    # first signal must do is ignore the handled ones, so nothing can cut the cleanup short later.
    def test_the_first_signal_makes_every_handled_signal_ignored(self):
        sigs = (signal.SIGTERM, signal.SIGHUP, signal.SIGINT)
        saved = {s: signal.getsignal(s) for s in sigs}
        try:
            for s in sigs:
                signal.signal(s, mutate.on_signal)
            mutate._HANDLED[:] = sigs
            with self.assertRaises(SystemExit) as cm:
                mutate.on_signal(signal.SIGTERM, None)
            self.assertEqual(cm.exception.code, 128 + signal.SIGTERM)
            for s in sigs:
                self.assertIs(signal.getsignal(s), signal.SIG_IGN, s.name)
        finally:
            mutate._HANDLED.clear()
            for s, h in saved.items():
                signal.signal(s, h)

    def test_a_signal_that_was_ignored_at_startup_stays_ignored(self):
        # nohup, or a background job's SIGINT: the run must not be ended by what its launcher ignored.
        for sig in (signal.SIGHUP, signal.SIGINT):
            with self.subTest(sig=sig.name):
                d, spec, pidfile = self.hanging_repo(mutant_timeout=60)
                lock = d / "heavy.lock"
                fd = os.open(lock, os.O_RDWR | os.O_CREAT)
                fcntl.flock(fd, fcntl.LOCK_EX)
                tmp = pathlib.Path(tempfile.mkdtemp())
                try:
                    p = subprocess.Popen([sys.executable, str(SCRIPT), str(spec)], cwd=d, stdout=subprocess.DEVNULL,
                                         stderr=subprocess.DEVNULL, pass_fds=(fd,), env=self.env(lock, TMPDIR=str(tmp)),
                                         preexec_fn=lambda: signal.signal(sig, signal.SIG_IGN))
                finally:
                    os.close(fd)
                try:
                    self.wait_for(pidfile)
                    p.send_signal(sig)
                    time.sleep(1)
                    self.assertIsNone(p.poll(), f"{sig.name} ended a run that started with it ignored")
                    p.send_signal(signal.SIGTERM)
                    p.wait(timeout=15)
                finally:
                    if p.poll() is None:
                        p.kill()
                        p.wait()
                self.assertFalse(self.alive(pidfile))

    def test_the_spec_error_names_the_range(self):
        d, spec = self.repo([{"name": "m", "old": "echo ok;", "new": "echo fine;"}], mutant_timeout=0)
        r = self.run_tool(d, spec)
        self.assertIn("1 to 3600", r.stdout)

    def test_the_default_mutant_timeout_is_capped_at_the_ceiling(self):
        self.assertEqual(mutate.default_mutant_timeout(2000, 45), 3600)
        self.assertEqual(mutate.default_mutant_timeout(0.2, 3600), 3600)
        self.assertEqual(mutate.default_mutant_timeout(10, 45), 150)

    def test_mutate_bats_test_timeout_has_an_upper_bound(self):
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}])
        for bad in ("3601", "1" + "0" * 30):
            r = self.run_tool(d, spec, MUTATE_BATS_TEST_TIMEOUT=bad)
            self.assertEqual(r.returncode, 2, bad)
            self.assertIn("1 to 3600", r.stderr)
        self.assertEqual(self.run_tool(d, spec, MUTATE_BATS_TEST_TIMEOUT="3600").returncode, 0)

    # Fix round 3.
    def test_one_signal_during_the_timeout_kill_grace_still_kills_the_group(self):
        pidfile = pathlib.Path(tempfile.mkdtemp()) / "pid"
        d, spec = self.repo([{"name": "stubborn", "old": "echo ok;", "new": self.STUBBORN.format(pidfile=pidfile)}],
                            mutant_timeout=1)
        tmp = pathlib.Path(tempfile.mkdtemp())
        p = self.start_tool(d, spec, tmp)
        try:
            self.wait_for(pidfile)
            time.sleep(1.7)  # past the 1 s limit, inside the 2 s grace after TERM
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=15)
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()
        self.assertFalse(self.alive(pidfile), "the TERM-ignoring suite outlived a signal in the grace")
        self.assertEqual(p.returncode, 128 + signal.SIGTERM)
        self.assertEqual(list(tmp.glob("crewkit-mutate-*")), [])

    def test_a_failed_start_with_a_signal_held_exits_with_the_signal(self):
        real = mutate.subprocess.Popen

        def failing_popen(*a, **kw):
            mutate.on_signal(signal.SIGHUP, None)
            raise FileNotFoundError("no such suite")

        mutate.subprocess.Popen = failing_popen
        try:
            # No suite starts here, so there is nothing to signal: a refused call is the failure.
            with mock.patch.object(safe_kill, "kill_group") as kill_group, self.assertRaises(SystemExit) as cm:
                mutate.run_suite(["nothing"], ".", dict(os.environ), 60)
        finally:
            mutate.subprocess.Popen = real
        self.assertEqual(cm.exception.code, 128 + signal.SIGHUP)
        kill_group.assert_not_called()

    def test_a_failed_start_without_a_signal_still_raises_the_error(self):
        # Raised, not swallowed: a LaunchError that carries the original, which main() turns into its own line.
        with self.assertRaises(mutate.LaunchError) as cm:
            mutate.run_suite(["/nonexistent/suite"], ".", dict(os.environ), 60)
        self.assertIsInstance(cm.exception.__cause__, FileNotFoundError)
        self.assertIn("/nonexistent/suite", str(cm.exception))

    # --slice K/N and --baseline.
    def seven(self, **spec_extra):
        """A spec with seven mutants n1..n7, each killed by the suite."""
        return self.repo([{"name": f"n{i}", "old": "[[ $1 -gt 10 ]] || return 1", "new": f"true; : {i}"}
                          for i in range(1, 8)], **spec_extra)

    def ran(self, r):
        return [line.split()[1] for line in r.stdout.splitlines() if line.startswith("  killed ")]

    def test_a_slice_is_every_nth_mutant_from_the_kth(self):
        self.assertEqual(mutate.slice_of(list("abcdefg"), 1, 3), list("adg"))
        self.assertEqual(mutate.slice_of(list("abcdefg"), 2, 3), list("be"))
        self.assertEqual(mutate.slice_of(list("abcdefg"), 3, 3), list("cf"))
        self.assertEqual(mutate.slice_of(list("abc"), 1, 1), list("abc"))
        self.assertEqual(mutate.slice_of(list("ab"), 3, 3), [])

    def test_the_slices_together_run_every_mutant_exactly_once(self):
        d, spec = self.seven()
        got = []
        for k, want in ((1, ["n1", "n4", "n7"]), (2, ["n2", "n5"]), (3, ["n3", "n6"])):
            r = self.run_tool(d, spec, args=("--slice", f"{k}/3"))
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(self.ran(r), want)
            got += self.ran(r)
        self.assertEqual(sorted(got), [f"n{i}" for i in range(1, 8)])

    def test_the_slice_summary_names_the_slice(self):
        d, spec = self.seven()
        r = self.run_tool(d, spec, args=("--slice", "2/3"))
        self.assertIn("slice 2/3: all 2 mutants killed", r.stdout)
        r = self.run_tool(d, spec, args=("--slice=1/3",))
        self.assertIn("slice 1/3: all 3 mutants killed", r.stdout)

    def test_no_slice_runs_all_and_the_summary_is_unchanged(self):
        d, spec = self.seven()
        r = self.run_tool(d, spec)
        self.assertEqual(self.ran(r), [f"n{i}" for i in range(1, 8)])
        self.assertIn("  all 7 mutants killed", r.stdout)
        self.assertNotIn("slice", r.stdout)

    def test_a_slice_still_runs_the_baseline_first(self):
        d, spec = self.repo([{"name": "x", "old": "echo ok", "new": "echo no"}], suite="exit 1\n")
        r = self.run_tool(d, spec, args=("--slice", "1/2"))
        self.assertEqual(r.returncode, 1)
        self.assertIn("unmutated suite fails", r.stdout)

    def test_a_survivor_in_a_slice_fails_it_and_the_line_names_the_slice(self):
        d, spec = self.repo([{"name": "harmless", "old": "echo ok", "new": "echo fine"}])
        r = self.run_tool(d, spec, args=("--slice", "1/1"))
        self.assertEqual(r.returncode, 1)
        self.assertIn("SURVIVED", r.stdout)
        self.assertIn("slice 1/1: a mutant survived", r.stdout)

    def test_a_bad_slice_is_usage(self):
        d, spec = self.seven()
        for bad in ("0/3", "4/3", "1/0", "0/0", "-1/3", "1/-3", "2", "a/b", "1/2/3", "", "1/", "/2", "1.5/3", " 1/3",
                    "١/٣", "1" * 400 + "/3"):
            r = self.run_tool(d, spec, args=("--slice", bad))
            self.assertEqual(r.returncode, 2, bad)
            self.assertIn("--slice", r.stderr)
            self.assertNotIn("Traceback", r.stderr)
            self.assertNotIn("killed", r.stdout)

    def test_slice_without_a_spec_or_a_value_is_usage(self):
        d, spec = self.seven()
        for args in (("--slice", "1/2"), ("--slice=1/2",), ("--slice",), ("--slice", "1/2", "--slice", "2/2")):
            r = self.run_tool(d, None, args=args)
            self.assertEqual(r.returncode, 2, args)
            self.assertNotIn("Traceback", r.stderr)
        r = self.run_tool(d, spec, args=("--slice", "1/2", "--slice", "2/2"))
        self.assertEqual(r.returncode, 2)

    def test_an_unknown_option_is_usage(self):
        d, spec = self.seven()
        r = self.run_tool(d, spec, args=("--sliced", "1/2"))
        self.assertEqual(r.returncode, 2)
        self.assertIn("--sliced", r.stderr)
        self.assertEqual(self.run_tool(d, spec, args=("--nonsense",)).returncode, 2)

    def test_a_single_dash_argument_is_an_unknown_option_not_a_spec(self):
        d, spec = self.seven()
        for args in (("-s", "1/2"), ("-x",), ("-", ), ("-slice", "1/2")):
            r = self.run_tool(d, spec, args=args)
            self.assertEqual(r.returncode, 2, args)
            self.assertNotIn("Traceback", r.stderr)
            self.assertIn(args[0], r.stderr)

    def test_usage_errors_come_before_the_heavy_lock_check(self):
        d, spec = self.seven()
        r = self.run_tool(d, spec, hold=False, args=("--slice", "4/3"))
        self.assertEqual(r.returncode, 2)

    def test_baseline_and_slice_together_are_usage(self):
        d, spec = self.seven()
        r = self.run_tool(d, spec, args=("--baseline", "--slice", "1/2"))
        self.assertEqual(r.returncode, 2)
        self.assertIn("--baseline", r.stderr)

    def test_baseline_without_a_spec_is_usage(self):
        d, _ = self.seven()
        r = self.run_tool(d, None, args=("--baseline",))
        self.assertEqual(r.returncode, 2)

    def test_baseline_runs_only_the_unmutated_suite(self):
        d, spec = self.seven(suite=SUITE + 'echo run >> "$MARK"\n')
        mark = d / "mark"
        r = self.run_tool(d, spec, args=("--baseline",), MARK=str(mark))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(mark.read_text().splitlines(), ["run"])
        self.assertNotIn("killed", r.stdout)
        self.assertIn("baseline passes", r.stdout)
        self.assertIn("7 mutants apply", r.stdout)

    def test_baseline_fails_when_the_suite_fails(self):
        d, spec = self.repo([{"name": "x", "old": "echo ok", "new": "echo no"}], suite="exit 1\n")
        r = self.run_tool(d, spec, args=("--baseline",))
        self.assertEqual(r.returncode, 1)
        self.assertIn("unmutated suite fails", r.stdout)

    def test_baseline_fails_when_the_suite_hangs_past_the_ceiling(self):
        d, spec = self.repo([{"name": "x", "old": "echo ok", "new": "echo no"}], suite="sleep 30\n")
        with mock.patch.object(mutate, "MAX_MUTANT_TIMEOUT", 1):
            self.assertEqual(mutate.run_spec(d, spec, "45", baseline_only=True), 1)

    def test_baseline_fails_when_a_mutant_does_not_apply_or_parse(self):
        d, spec = self.repo([{"name": "ambiguous", "old": "1", "new": "2"}])
        r = self.run_tool(d, spec, args=("--baseline",))
        self.assertEqual(r.returncode, 1)
        self.assertIn("NOT APPLIED", r.stdout)
        self.assertIn("a mutant did not apply or was invalid", r.stdout)
        self.assertNotIn("baseline passes", r.stdout)
        d, spec = self.repo([{"name": "broken", "old": "echo ok; }", "new": "echo ok; ( }"}])
        r = self.run_tool(d, spec, args=("--baseline",))
        self.assertEqual(r.returncode, 1)
        self.assertIn("INVALID", r.stdout)
        self.assertNotIn("baseline passes", r.stdout)

    def test_baseline_over_several_specs_fails_if_any_fails(self):
        d, good = self.seven()
        bad = d / "bad.json"
        bad.write_text(json.dumps({"target": "t.sh", "suite": ["bash", "-c", "exit 1"],
                                   "mutants": [{"name": "x", "old": "echo ok", "new": "echo no"}]}))
        lock = d / "heavy.lock"
        fd = os.open(lock, os.O_RDWR | os.O_CREAT)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            r = subprocess.run([sys.executable, str(SCRIPT), "--baseline", str(good), str(bad)], cwd=d,
                               capture_output=True, text=True, pass_fds=(fd,), env=self.env(lock))
        finally:
            os.close(fd)
        self.assertEqual(r.returncode, 1)
        self.assertIn("baseline passes", r.stdout)
        self.assertIn("unmutated suite fails", r.stdout)

    def test_baseline_needs_the_heavy_lock_too(self):
        d, spec = self.seven()
        r = self.run_tool(d, spec, hold=False, args=("--baseline",))
        self.assertEqual(r.returncode, 1)
        self.assertIn("heavy lock", r.stderr)

    def test_the_help_names_both_options(self):
        r = subprocess.run([sys.executable, str(SCRIPT), "--help"], capture_output=True, text=True)
        self.assertIn("--slice", r.stdout)
        self.assertIn("--baseline", r.stdout)

    def test_the_slice_semantics_match_the_gate_lists(self):
        # One meaning for NAME.json@KofN in tests/mutants/local-gate.txt and for --slice K/N.
        self.assertEqual(mutate.slice_of(list(range(10)), 2, 4), [1, 5, 9])

    # --- a failing unmutated suite shows what it said ---

    def failing_baseline(self, suite, **kw):
        d, spec = self.repo([{"name": "x", "old": "echo ok", "new": "echo no"}], suite=suite)
        r = self.run_tool(d, spec, **kw)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertNotIn("Traceback", r.stderr)
        self.assertIn("unmutated suite fails", r.stdout)
        self.assertNotIn("killed", r.stdout)
        return r.stdout.split("\n")

    def test_a_failing_baseline_shows_the_command_the_exit_code_and_both_streams(self):
        out = self.failing_baseline("echo known-out-line\necho known-err-line >&2\nexit 3\n")
        self.assertEqual(out[out.index("  the unmutated suite fails; fix it first"):], [
            "  the unmutated suite fails; fix it first",
            "  suite: bash suite.sh",
            "  exit code: 3",
            "  last 2 of 2 lines of its output:",
            "  | known-out-line",
            "  | known-err-line",
            "",
        ])

    def test_a_failing_baseline_shows_only_the_last_60_lines(self):
        out = self.failing_baseline('for i in $(seq 1 200); do echo "line-$i."; done\nexit 1\n')
        self.assertIn("  last 60 of 200 lines of its output:", out)
        shown = [line for line in out if line.startswith("  | ")]
        self.assertEqual(shown, [f"  | line-{i}." for i in range(141, 201)])

    def test_a_failing_baseline_that_printed_nothing_says_so(self):
        out = self.failing_baseline("exit 7\n")
        self.assertIn("  exit code: 7", out)
        self.assertIn("  the suite printed nothing", out)
        self.assertEqual([line for line in out if line.startswith("  | ")], [])

    def test_the_shown_output_cannot_command_the_ci_log_or_the_terminal(self):
        out = self.failing_baseline(
            "printf '::error::made up\\n'\n"
            "printf 'mid ##[group]made up ##[error]x\\n'\n"
            "printf '\\033[31mred\\033[0m\\007 bell\\ttab\\r\\n'\n"
            "printf 'over\\rwritten\\n'\n"
            "exit 1\n")
        self.assertEqual([line for line in out if line.startswith("  | ")], [
            "  | ::error::made up",
            "  | mid ## [group]made up ## [error]x",
            "  | red bell\ttab",
            "  | over",  # a lone carriage return ends a line, as the suite's output is read as text
            "  | written",
        ])
        self.assertEqual([line for line in out if line.lstrip().startswith("::") or "##[" in line], [])

    def test_a_very_long_output_line_is_cut(self):
        out = self.failing_baseline("printf 'a%.0s' $(seq 1 3000)\necho\nexit 1\n")
        self.assertIn("  | " + "a" * 500, out)

    def test_a_suite_command_with_spaces_is_shown_quoted(self):
        d, spec = self.repo([{"name": "x", "old": "echo ok", "new": "echo no"}])
        data = json.loads(spec.read_text())
        data["suite"] = ["bash", "-c", "exit 4"]
        spec.write_text(json.dumps(data))
        r = self.run_tool(d, spec)
        self.assertIn("  suite: bash -c 'exit 4'", r.stdout.split("\n"))

    def test_the_baseline_option_shows_the_output_too(self):
        out = self.failing_baseline("echo known-line\nexit 1\n", args=("--baseline",))
        self.assertIn("  | known-line", out)

    def test_a_passing_baseline_and_a_kill_show_no_suite_output(self):
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}],
                            suite="echo noisy-line\n" + SUITE)
        r = self.run_tool(d, spec)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("noisy-line", r.stdout)
        self.assertNotIn("exit code", r.stdout)

    # The timing line and --first.
    def timed(self, mutants, clock, suites, **kw):
        """run_spec in this process with a stubbed clock and stubbed suite runs: the clock is read once
        before the baseline, once after it, then twice (start, end) around each suite run of a mutant.
        SUITES are the (rc, output, timed_out) of the baseline, then of each mutant that runs."""
        d, spec = self.repo(mutants, **kw.pop("spec_extra", {}))
        out = io.StringIO()
        with mock.patch("mutate.time.monotonic", side_effect=list(clock)), \
                mock.patch("mutate.run_suite", side_effect=list(suites)), contextlib.redirect_stdout(out):
            rc = mutate.run_spec(d, spec, "45", **kw)
        return rc, out.getvalue()

    OK = (0, "", False)
    KILL = (1, "FAIL: test_x (m.T.test_x)", False)
    M = {"name": "m", "old": "echo ok", "new": "echo no"}

    def three(self):
        return [{"name": f"m{i}", "old": "echo ok", "new": f"echo {i}"} for i in range(3)]

    def test_the_timing_line_follows_the_summary_with_exact_figures(self):
        # baseline 12.34 s; mutants take 2.0, 4.0 and 3.0 s: 3 mutants in 9.0 s, 3.0 s a mutant, max 4.0 s.
        clock = [100.0, 112.34, 113.0, 115.0, 116.0, 120.0, 121.0, 124.0]
        rc, out = self.timed(self.three(), clock, [self.OK, self.KILL, self.KILL, self.KILL])
        self.assertEqual(rc, 0, out)
        lines = out.splitlines()
        self.assertEqual(lines[-2], "  all 3 mutants killed")
        self.assertEqual(lines[-1], "  timing: baseline 12.3 s; 3 mutants in 9.0 s, 3.0 s a mutant (max 4.0 s)")

    def test_the_timing_figures_are_rounded_to_a_tenth(self):
        clock = [0.0, 0.04, 1.0, 1.26, 2.0, 2.0 + 0.5]
        rc, out = self.timed(self.three()[:2], clock, [self.OK, self.KILL, self.KILL])
        # T = 0.26 + 0.5 = 0.76 -> 0.8; P = 0.38 -> 0.4; X = 0.5; baseline 0.04 -> 0.0
        self.assertEqual(out.splitlines()[-1],
                         "  timing: baseline 0.0 s; 2 mutants in 0.8 s, 0.4 s a mutant (max 0.5 s)")

    def test_the_mutant_figures_round_up_so_a_rate_is_never_zero(self):
        # One mutant took 0.01 s: the rate shows 0.1, not 0.0 (the baseline rounds to the nearest).
        rc, out = self.timed([self.M], [0.0, 2.04, 3.0, 3.01], [self.OK, self.KILL])
        self.assertEqual(out.splitlines()[-1],
                         "  timing: baseline 2.0 s; 1 mutants in 0.1 s, 0.1 s a mutant (max 0.1 s)")

    def test_a_float_wobble_does_not_push_a_figure_up_a_tenth(self):
        # 10.3 - 10.0 is 0.3000000000000007 in floating point: the figure is 0.3, not 0.4.
        rc, out = self.timed([self.M], [0.0, 2.0, 10.0, 10.3], [self.OK, self.KILL])
        self.assertEqual(out.splitlines()[-1],
                         "  timing: baseline 2.0 s; 1 mutants in 0.3 s, 0.3 s a mutant (max 0.3 s)")

    def test_the_timing_line_is_printed_for_a_failing_run_too(self):
        clock = [0.0, 5.0, 5.0, 7.0]
        rc, out = self.timed([self.M], clock, [self.OK, self.OK])
        self.assertEqual(rc, 1)
        self.assertIn("SURVIVED", out)
        self.assertEqual(out.splitlines()[-1],
                         "  timing: baseline 5.0 s; 1 mutants in 2.0 s, 2.0 s a mutant (max 2.0 s)")

    def test_k_counts_only_the_mutants_whose_suite_ran(self):
        ms = [self.M, {"name": "gone", "old": "no such text", "new": "x"},
              {"name": "broken", "old": "echo ok; }", "new": "echo ok; ( }"}]
        clock = [0.0, 10.0, 10.0, 16.0]  # only one mutant reads the clock
        rc, out = self.timed(ms, clock, [self.OK, self.KILL])
        self.assertEqual(rc, 1)
        self.assertIn("NOT APPLIED", out)
        self.assertEqual(out.splitlines()[-1],
                         "  timing: baseline 10.0 s; 1 mutants in 6.0 s, 6.0 s a mutant (max 6.0 s)")

    def test_a_timeout_counts_at_its_limit(self):
        # mutant_timeout 30: the TIMEOUT counts 30 s however long the clock says it took.
        ms = self.three()[:2]
        clock = [0.0, 4.0, 5.0, 99.0, 100.0, 102.0]
        rc, out = self.timed(ms, clock, [self.OK, (None, "", True), self.KILL], spec_extra={"mutant_timeout": 30})
        self.assertEqual(rc, 1)
        self.assertIn("TIMEOUT", out)
        self.assertEqual(out.splitlines()[-1],
                         "  timing: baseline 4.0 s; 2 mutants in 32.0 s, 16.0 s a mutant (max 30.0 s)")

    # A TIMEOUT says what the baseline took and what the limit was.
    LOADED = "too loaded to judge"

    def timeouts(self, baseline, count=1, limit=30):
        """A run whose baseline takes BASELINE s and whose COUNT mutants all time out at LIMIT s."""
        clock = [0.0, baseline] + [100.0, 100.0 + limit] * count
        rc, out = self.timed(self.three()[:count], clock, [self.OK] + [(None, "", True)] * count,
                             spec_extra={"mutant_timeout": limit})
        self.assertEqual(rc, 1, out)
        self.assertIn(f"({count} timed out)", out)
        return out.splitlines()

    def test_a_timeout_line_shows_the_limit_and_the_baseline_time(self):
        lines = self.timeouts(4.0)
        self.assertIn("  TIMEOUT      m0 (limit 30 s, baseline 4.0 s)", lines)
        self.assertNotIn(self.LOADED, "\n".join(lines))

    def test_a_baseline_over_half_the_limit_says_the_run_was_too_loaded_to_judge(self):
        lines = self.timeouts(16.0)
        at = lines.index("  TIMEOUT      m0 (limit 30 s, baseline 16.0 s)")
        self.assertEqual(lines[at + 1], "  too loaded to judge: the unmutated suite alone took 16.0 s, more than half "
                                        "the 30 s limit; a TIMEOUT still fails the run")

    def test_a_baseline_of_exactly_half_the_limit_is_not_too_loaded(self):
        self.assertNotIn(self.LOADED, "\n".join(self.timeouts(15.0)))

    def test_too_loaded_is_said_once_however_many_mutants_time_out(self):
        out = "\n".join(self.timeouts(16.0, count=3))
        self.assertEqual(out.count("  TIMEOUT      "), 3, out)
        self.assertEqual(out.count(self.LOADED), 1, out)

    def test_a_slow_baseline_with_no_timeout_says_nothing_about_load(self):
        rc, out = self.timed([self.M], [0.0, 16.0, 20.0, 21.0], [self.OK, self.KILL],
                             spec_extra={"mutant_timeout": 30})
        self.assertEqual(rc, 0, out)
        self.assertNotIn(self.LOADED, out)

    def test_no_mutant_run_says_so(self):
        ms = [{"name": "gone", "old": "no such text", "new": "x"}]
        rc, out = self.timed(ms, [0.0, 3.0], [self.OK])
        self.assertEqual(rc, 1)
        self.assertEqual(out.splitlines()[-1], "  timing: baseline 3.0 s; no mutants run")

    # A signal that ends the run after the baseline still prints the timing of the finished mutants.
    def timed_cut(self, mutants, clock, suites, **kw):
        """Like timed, but the run ends with a SystemExit: returns (the exit code, the output, the repo)."""
        d, spec = self.repo(mutants)
        out = io.StringIO()
        with mock.patch("mutate.time.monotonic", side_effect=list(clock)), \
                mock.patch("mutate.run_suite", side_effect=list(suites)), contextlib.redirect_stdout(out):
            with self.assertRaises(SystemExit) as cm:
                mutate.run_spec(d, spec, "45", **kw)
        return cm.exception.code, out.getvalue(), d

    def test_a_signal_after_k_mutants_prints_their_timing_and_the_cut(self):
        # baseline 12.34 s; two mutants finish (2.0 s, 4.0 s); the third is running when SIGTERM arrives.
        clock = [100.0, 112.34, 113.0, 115.0, 116.0, 120.0, 121.0]
        code, out, d = self.timed_cut(self.three(), clock,
                                      [self.OK, self.KILL, self.KILL, SystemExit(128 + signal.SIGTERM)])
        self.assertEqual(code, 128 + signal.SIGTERM)
        self.assertEqual(out.splitlines()[-1], "  timing: baseline 12.3 s; 2 mutants in 6.0 s, 3.0 s a mutant "
                                               "(max 4.0 s); cut short by signal 15")

    def test_the_mutant_running_at_the_signal_is_not_counted(self):
        # One finished (2.0 s); the second hung for a long time before the signal: not in the figures.
        clock = [0.0, 5.0, 5.0, 7.0, 7.0]
        code, out, d = self.timed_cut(self.three()[:2], clock, [self.OK, self.KILL, SystemExit(130)])
        self.assertEqual(code, 130)
        self.assertEqual(out.splitlines()[-1], "  timing: baseline 5.0 s; 1 mutants in 2.0 s, 2.0 s a mutant "
                                               "(max 2.0 s); cut short by signal 2")

    def test_a_signal_in_the_first_mutant_says_no_mutants_run(self):
        code, out, d = self.timed_cut(self.three(), [0.0, 3.0, 3.0], [self.OK, SystemExit(128 + signal.SIGHUP)])
        self.assertEqual(code, 128 + signal.SIGHUP)
        self.assertEqual(out.splitlines()[-1], "  timing: baseline 3.0 s; no mutants run; cut short by signal 1")

    def test_a_signal_before_the_baseline_finished_prints_no_timing(self):
        code, out, d = self.timed_cut(self.three(), [0.0], [SystemExit(128 + signal.SIGTERM)])
        self.assertEqual(code, 128 + signal.SIGTERM)
        self.assertNotIn("timing", out)
        self.assertNotIn("cut short", out)

    def test_a_closed_pipe_on_the_cut_line_keeps_the_signal_exit_in_a_real_run(self):
        # Output piped to a reader that is gone (a tee a Ctrl-C killed too): the cut line's print fails with
        # EPIPE, and the bytes left in stdout's buffer must not make the interpreter exit 120 at shutdown.
        suite = ("if grep -q hangme t.sh; then echo $$ > %s; exec sleep 30; fi\n"
                 "bash t.sh 11 >/dev/null && ! bash t.sh 5 >/dev/null\n")
        pidfile = pathlib.Path(tempfile.mkdtemp()) / "pid"
        d, spec = self.repo([{"name": "hangs", "old": "echo ok;", "new": "echo hangme;"}],
                            suite=suite % pidfile, mutant_timeout=60)
        tmp = pathlib.Path(tempfile.mkdtemp())
        errfile = d / "err.txt"
        lock = d / "heavy.lock"
        fd = os.open(lock, os.O_RDWR | os.O_CREAT)
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            with open(errfile, "w") as e:
                p = subprocess.Popen([sys.executable, str(SCRIPT), str(spec)], cwd=d, stdout=subprocess.PIPE,
                                     stderr=e, pass_fds=(fd,), env=self.env(lock, TMPDIR=str(tmp)))
        finally:
            os.close(fd)
        try:
            self.wait_for(pidfile)  # the baseline is done and the mutant hangs: the cut line is still to come
            p.stdout.close()
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=15)
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()
        self.assertFalse(self.alive(pidfile))
        self.assertEqual(p.returncode, 128 + signal.SIGTERM, errfile.read_text())
        self.assertNotIn("Exception ignored", errfile.read_text())

    def test_no_cut_line_is_printed_under_baseline(self):
        with mock.patch("mutate.parses", side_effect=SystemExit(143)):
            code, out, d = self.timed_cut(self.three(), [0.0, 3.0], [self.OK], baseline_only=True)
        self.assertEqual(code, 143)
        self.assertNotIn("timing", out)
        self.assertNotIn("cut short", out)

    def test_an_exit_that_is_no_signal_prints_no_cut_line(self):
        code, out, d = self.timed_cut(self.three(), [0.0, 3.0, 3.0], [self.OK, SystemExit(1)])
        self.assertEqual(code, 1)
        self.assertNotIn("timing", out)
        self.assertNotIn("cut short", out)

    def test_a_signal_between_the_baseline_and_the_first_mutant_is_reported(self):
        d, spec = self.repo(self.three())
        out = io.StringIO()
        with mock.patch("mutate.time.monotonic", side_effect=[0.0, 3.0]), \
                mock.patch("mutate.default_mutant_timeout", side_effect=SystemExit(143)), \
                mock.patch("mutate.run_suite", side_effect=[self.OK]), contextlib.redirect_stdout(out):
            with self.assertRaises(SystemExit) as cm:
                mutate.run_spec(d, spec, "45")
        self.assertEqual(cm.exception.code, 143)
        self.assertEqual(out.getvalue().splitlines()[-1],
                         "  timing: baseline 3.0 s; no mutants run; cut short by signal 15")

    def test_a_signal_after_the_last_mutant_but_before_the_timing_line_is_reported(self):
        real = mutate.say

        def say(*args):
            if args and args[0] == "  all 2 mutants killed":
                raise SystemExit(143)
            real(*args)
        d, spec = self.repo(self.three()[:2])
        out = io.StringIO()
        with mock.patch("mutate.say", side_effect=say), \
                mock.patch("mutate.time.monotonic", side_effect=[0.0, 5.0, 5.0, 7.0, 7.0, 10.0]), \
                mock.patch("mutate.run_suite", side_effect=[self.OK, self.KILL, self.KILL]), \
                contextlib.redirect_stdout(out):
            with self.assertRaises(SystemExit):
                mutate.run_spec(d, spec, "45")
        self.assertEqual(out.getvalue().splitlines()[-1], "  timing: baseline 5.0 s; 2 mutants in 5.0 s, "
                                                          "2.5 s a mutant (max 3.0 s); cut short by signal 15")

    def test_a_signal_while_a_runs_cache_folder_is_removed_ends_the_check_and_leaves_nothing(self):
        real, own, left = mutate.remove_tree, [], []

        def remove_tree(path):
            path = pathlib.Path(path)
            if path.name.startswith("tmp"):  # a suite run's own cache folder
                own.append(path)
                if len(own) == 2:  # the first mutant's
                    raise SystemExit(143)
            elif not path.name.isdigit():  # not a suite run's TMPDIR
                left.append(path)
            return real(path)

        with mock.patch("mutate.remove_tree", side_effect=remove_tree):
            code, out, d = self.timed_cut(self.three(), [0.0, 5.0, 5.0, 7.0, 7.0, 9.0, 9.0, 11.0], [self.OK] + [self.KILL] * 3)
        self.assertEqual(code, 143)
        self.assertNotIn("killed", out)
        self.assertEqual(out.splitlines()[-1], "  timing: baseline 5.0 s; no mutants run; cut short by signal 15")
        self.assertIn(own[1].parent, left)  # the check's own folder, with that run's folder in it
        self.assertEqual(len(left), 2, left)  # the tree and that folder
        self.assertEqual([p for p in own + left if p.exists()], [])

    def test_a_signal_after_the_timing_line_prints_nothing_more(self):
        d, spec = self.repo(self.three()[:1])
        out = io.StringIO()
        real, stopped = mutate.remove_tree, []

        def stopped_at_the_copy(path):
            if os.path.basename(path).startswith("crewkit-mutate-") and not stopped:
                stopped.append(path)
                raise SystemExit(143)
            return real(path)

        with mock.patch("mutate.time.monotonic", side_effect=[0.0, 5.0, 5.0, 7.0]), \
                mock.patch("mutate.remove_tree", side_effect=stopped_at_the_copy), \
                mock.patch("mutate.run_suite", side_effect=[self.OK, self.KILL]), contextlib.redirect_stdout(out):
            with self.assertRaises(SystemExit):
                mutate.run_spec(d, spec, "45")
        self.assertEqual(out.getvalue().splitlines()[-1],
                         "  timing: baseline 5.0 s; 1 mutants in 2.0 s, 2.0 s a mutant (max 2.0 s)")

    def test_a_signal_during_a_mutant_prints_the_partial_timing_from_a_real_run(self):
        suite = ("if grep -q hangme t.sh; then echo $$ > %s; exec sleep 30; fi\n"
                 "bash t.sh 11 >/dev/null && ! bash t.sh 5 >/dev/null\n")
        pidfile = pathlib.Path(tempfile.mkdtemp()) / "pid"
        d, spec = self.repo([{"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "return 1"},
                             {"name": "hangs", "old": "echo ok;", "new": "echo hangme;"}],
                            suite=suite % pidfile, mutant_timeout=60)
        tmp = pathlib.Path(tempfile.mkdtemp())
        outfile = d / "out.txt"
        lock = d / "heavy.lock"
        fd = os.open(lock, os.O_RDWR | os.O_CREAT)
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            with open(outfile, "w") as o:
                p = subprocess.Popen([sys.executable, str(SCRIPT), str(spec)], cwd=d, stdout=o,
                                     stderr=subprocess.DEVNULL, pass_fds=(fd,), env=self.env(lock, TMPDIR=str(tmp)))
        finally:
            os.close(fd)
        try:
            self.wait_for(pidfile)
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=15)
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()
        self.assertEqual(p.returncode, 128 + signal.SIGTERM)
        self.assertFalse(self.alive(pidfile))
        self.assertEqual(list(tmp.glob("crewkit-mutate-*")), [])
        self.assertEqual((d / "t.sh").read_text(), TARGET)
        lines = outfile.read_text().splitlines()
        self.assertRegex(lines[-1], r"^  timing: baseline \d+\.\d s; 1 mutants in \d+\.\d s, \d+\.\d s a mutant "
                                    r"\(max \d+\.\d s\); cut short by signal 15$")

    def test_baseline_prints_only_the_baseline_time(self):
        rc, out = self.timed(self.three(), [0.0, 7.25], [self.OK], baseline_only=True)
        self.assertEqual(rc, 0, out)
        lines = out.splitlines()
        self.assertEqual(lines[-2], "  baseline passes; all 3 mutants apply")
        self.assertEqual(lines[-1], "  timing: baseline 7.2 s")

    def test_baseline_timing_through_the_command_line(self):
        d, spec = self.seven()
        r = self.run_tool(d, spec, args=("--baseline",))
        self.assertRegex(r.stdout.splitlines()[-1], r"^  timing: baseline \d+\.\d s$")

    def test_the_timing_line_comes_out_of_a_real_run(self):
        d, spec = self.seven()
        r = self.run_tool(d, spec)
        self.assertRegex(r.stdout.splitlines()[-1],
                         r"^  timing: baseline \d+\.\d s; 7 mutants in \d+\.\d s, \d+\.\d s a mutant \(max \d+\.\d s\)$")

    def test_first_runs_only_the_first_k_mutants(self):
        d, spec = self.seven()
        r = self.run_tool(d, spec, args=("--first", "3"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.ran(r), ["n1", "n2", "n3"])
        self.assertIn("first 3 of 7: all 3 mutants killed", r.stdout)
        self.assertNotIn("  all 7", r.stdout)
        self.assertRegex(r.stdout.splitlines()[-1], r"; 3 mutants in ")
        r = self.run_tool(d, spec, args=("--first=2",))
        self.assertEqual(self.ran(r), ["n1", "n2"])
        self.assertIn("first 2 of 7: all 2 mutants killed", r.stdout)

    def test_first_after_a_slice_takes_the_first_of_the_slice(self):
        d, spec = self.seven()
        r = self.run_tool(d, spec, args=("--slice", "2/3", "--first", "1"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.ran(r), ["n2"])
        self.assertIn("slice 2/3, first 1 of 2: all 1 mutants killed", r.stdout)
        r = self.run_tool(d, spec, args=("--first", "2", "--slice", "1/3"))
        self.assertEqual(self.ran(r), ["n1", "n4"])

    def test_first_larger_than_the_selection_runs_all_of_it(self):
        d, spec = self.seven()
        r = self.run_tool(d, spec, args=("--first", "50"))
        self.assertEqual(len(self.ran(r)), 7)
        self.assertIn("first 7 of 7: all 7 mutants killed", r.stdout)

    def test_first_checks_only_the_mutants_it_runs(self):
        ms = [self.M, {"name": "gone", "old": "no such text", "new": "x"}]
        d, spec = self.repo(ms)
        r = self.run_tool(d, spec, args=("--first", "1"))
        self.assertNotIn("NOT APPLIED", r.stdout)
        self.assertEqual(r.returncode, 1)  # M itself survives (harmless)
        r = self.run_tool(d, spec, args=("--first", "2"))
        self.assertIn("NOT APPLIED", r.stdout)

    def test_a_survivor_under_first_says_first(self):
        d, spec = self.repo([self.M])
        r = self.run_tool(d, spec, args=("--first", "1"))
        self.assertEqual(r.returncode, 1)
        self.assertIn("first 1 of 1: a mutant survived", r.stdout)

    def test_a_bad_first_is_usage(self):
        d, spec = self.seven()
        for bad in ("0", "-1", "1.5", "x", "", "1e2", " 3", "٣", "1" * 400):
            r = self.run_tool(d, spec, args=("--first", bad))
            self.assertEqual(r.returncode, 2, bad)
            self.assertIn("--first", r.stderr)
            self.assertNotIn("unknown option", r.stderr)
            self.assertNotIn("Traceback", r.stderr)
            self.assertNotIn("killed", r.stdout)

    def test_first_given_twice_is_usage(self):
        d, spec = self.seven()
        for args in (("--first", "1", "--first", "2"), ("--first=1", "--first", "2")):
            r = self.run_tool(d, spec, args=args)
            self.assertEqual(r.returncode, 2, args)
            self.assertIn("--first", r.stderr)
            self.assertNotIn("unknown option", r.stderr)

    def test_first_without_a_value_or_a_spec_is_usage(self):
        d, spec = self.seven()
        self.assertEqual(self.run_tool(d, None, args=("--first",)).returncode, 2)
        self.assertEqual(self.run_tool(d, None, args=("--first", "2")).returncode, 2)
        r = self.run_tool(d, spec, args=("--first",))
        self.assertEqual(r.returncode, 2)
        self.assertNotIn("unknown option", r.stderr)

    def test_first_with_baseline_is_usage(self):
        d, spec = self.seven()
        for args in (("--baseline", "--first", "2"), ("--first", "2", "--baseline")):
            r = self.run_tool(d, spec, args=args)
            self.assertEqual(r.returncode, 2, args)
            self.assertIn("--first", r.stderr)
            self.assertIn("--baseline", r.stderr)
            self.assertNotIn("unknown option", r.stderr)

    def test_the_help_names_first(self):
        r = subprocess.run([sys.executable, str(SCRIPT), "--help"], capture_output=True, text=True)
        self.assertIn("--first", r.stdout)
        self.assertIn("timing:", r.stdout)
        self.assertIn("[--slice K/N] [--first K] SPEC.json... | --baseline SPEC.json...", r.stdout)


# Run at the start of each suite run: argv is RECORD, a file outside the tree and outside the runner's
# temp folder. It notes the temp folder it was given, as found, then makes a folder with a file in it
# there and leaves it, as many test files do.
PROBE = """import json, os, stat, sys, tempfile
record = sys.argv[1]
before = []
if os.path.exists(record):
    with open(record) as fh:
        before = [json.loads(line) for line in fh]
tmp = os.environ['TMPDIR']
seen = {'tmp': tmp, 'prefix': os.environ.get('PYTHONPYCACHEPREFIX'),
        'held': sorted(os.listdir(tmp)), 'mode': stat.S_IMODE(os.stat(tmp).st_mode),
        'left': [p for r in before for p in (r['made'], r['tmp'], r['prefix']) if os.path.lexists(p)]}
made = seen['made'] = tempfile.mkdtemp()
with open(os.path.join(made, 'file'), 'w') as fh:
    fh.write('x')
"""
PROBE_END = """with open(record, 'a') as fh:
    fh.write(json.dumps(seen) + '\\n')
"""

# Run mutate.py where one folder name cannot be removed, as on a file system that refuses: argv is
# SCRIPT ARGS... (shutil is imported first: it looks at os.rmdir when it is loaded.)
REFUSE_RMDIR = """
import errno, os, runpy, shutil, sys, tempfile
real = os.rmdir
def rmdir(path, *a, **k):
    if os.path.basename(os.fsdecode(path)) == "stuck-folder":
        raise OSError(errno.EBUSY, "made busy by the test", path)
    return real(path, *a, **k)
os.rmdir = rmdir
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")
"""

NOTICED = {"name": "bound removed", "old": "[[ $1 -gt 10 ]] || return 1", "new": "true"}
UNNOTICED = {"name": "harmless", "old": "echo ok", "new": "echo fine"}


class MutateTempFolders(unittest.TestCase):
    """Each suite run gets a temp folder of its own, and nothing a suite leaves there stays."""

    # Mutate's helpers, without running Mutate's tests a second time.
    repo = Mutate.repo
    env = Mutate.env
    run_held = Mutate.run_held
    HANG = Mutate.HANG
    hanging_repo = Mutate.hanging_repo
    reap = Mutate.reap
    start_tool = Mutate.start_tool
    wait_for = Mutate.wait_for
    alive = Mutate.alive

    @staticmethod
    def drop(path):
        """Remove a test's own folder, whatever rights a suite or the test took from folders in it."""
        for folder, names, _ in os.walk(path):
            for name in names:
                sub = os.path.join(folder, name)
                if not os.path.islink(sub):
                    os.chmod(sub, 0o700)
        shutil.rmtree(path, ignore_errors=True)

    def probe(self, body=""):
        """(base, tmp, record, line): a folder of the test, the runner's empty temp folder in it, the
        record of the suite runs, and the suite line that runs PROBE with BODY."""
        base = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(self.drop, base)
        tmp = base / "tmp"
        tmp.mkdir()
        script, record = base / "probe.py", base / "record.jsonl"
        script.write_text(PROBE + body + PROBE_END)
        line = f"{shlex.quote(sys.executable)} {shlex.quote(str(script))} {shlex.quote(str(record))} || exit 9\n"
        return base, tmp, record, line

    def piling_repo(self, line, mutants=(NOTICED, UNNOTICED), tail=SUITE, **spec_extra):
        d, spec = self.repo(list(mutants), suite=line + tail, **spec_extra)
        self.addCleanup(self.drop, d)
        return d, spec

    def run_piled(self, d, spec, tmp, *python):
        """mutate.py with TMP as its temp folder, under run_held's time limit."""
        return self.run_held(d, [sys.executable, *python, str(SCRIPT), str(spec)], TMPDIR=str(tmp))

    def runs(self, record, count, r=None):
        said = "" if r is None else r.stdout + r.stderr
        seen = [json.loads(line) for line in record.read_text().splitlines()]
        self.assertEqual(len(seen), count, said)
        return seen

    def test_the_folders_a_suite_leaves_do_not_pile_up_in_the_runners_temp_folder(self):
        _, tmp, record, line = self.probe()
        d, spec = self.piling_repo(line)
        self.assertEqual(os.listdir(tmp), [])
        r = self.run_piled(d, spec, tmp)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("killed       bound removed", r.stdout)
        self.assertIn("SURVIVED     harmless", r.stdout)
        seen = self.runs(record, 3, r)  # the baseline and two mutants
        self.assertEqual(len({s["made"] for s in seen}), 3, seen)
        for s in seen:
            self.assertEqual(os.path.dirname(s["made"]), s["tmp"], seen)
        self.assertEqual(os.listdir(tmp), [])

    def test_each_suite_run_gets_a_new_empty_private_temp_folder_and_the_one_before_is_gone(self):
        _, tmp, record, line = self.probe()
        d, spec = self.piling_repo(line)
        r = self.run_piled(d, spec, tmp)
        seen = self.runs(record, 3, r)
        for number, s in enumerate(seen):
            with self.subTest(run=number):
                self.assertEqual(s["held"], [], "the temp folder was not empty at the start of the run")
                self.assertEqual(s["mode"], 0o700)
                self.assertTrue(s["tmp"].startswith(str(tmp) + os.sep), s["tmp"])
                self.assertEqual(s["left"], [], "something of an earlier run was still there")
        self.assertEqual(len({s["tmp"] for s in seen}), 3, seen)

    def test_nothing_stays_when_the_unmutated_suite_fails(self):
        _, tmp, record, line = self.probe()
        d, spec = self.piling_repo(line, tail="exit 1\n")
        r = self.run_piled(d, spec, tmp)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("the unmutated suite fails", r.stdout)
        self.runs(record, 1, r)
        self.assertEqual(os.listdir(tmp), [])

    def test_nothing_stays_of_a_mutant_that_timed_out_and_it_is_gone_before_the_next_run(self):
        base, tmp, record, line = self.probe()
        pidfile = base / "pid"
        hangs = {"name": "hangs", "old": "echo ok;", "new": self.HANG.format(pidfile=pidfile)}
        d, spec = self.piling_repo(line, mutants=(hangs, NOTICED), mutant_timeout=5)
        try:
            r = self.run_piled(d, spec, tmp)
        finally:
            left = self.reap(pidfile)
        self.assertFalse(left, "the hung suite was left running")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("TIMEOUT      hangs (limit 5 s, baseline ", r.stdout)
        self.assertIn("killed       bound removed", r.stdout)
        seen = self.runs(record, 3, r)
        self.assertEqual(seen[2]["left"], [], "something of an earlier run was still there")
        self.assertEqual(os.listdir(tmp), [])

    # Folders without rights, one inside another, and a read-only one, each holding a file.
    SHUT = """outer = os.path.join(made, 'shut')
inner = os.path.join(outer, 'shut-too')
read_only = os.path.join(made, 'read-only')
os.makedirs(inner)
os.mkdir(read_only)
for folder in (outer, inner, read_only):
    with open(os.path.join(folder, 'file'), 'w') as fh:
        fh.write('x')
os.chmod(inner, 0)
os.chmod(outer, 0)
os.chmod(read_only, 0o500)
"""

    @unittest.skipIf(os.geteuid() == 0, "root removes a folder whatever its mode: the test would prove nothing")
    def test_folders_a_suite_left_without_rights_are_removed_too(self):
        _, tmp, record, line = self.probe(self.SHUT)
        d, spec = self.piling_repo(line)
        r = self.run_piled(d, spec, tmp)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertNotIn("Traceback", r.stderr)
        self.assertIn("SURVIVED     harmless", r.stdout)
        self.runs(record, 3, r)
        self.assertEqual(os.listdir(tmp), [])

    def test_a_link_a_suite_left_is_removed_and_never_followed(self):
        base, tmp, record, line = self.probe()
        kept, lone = base / "kept", base / "lone"
        kept.mkdir()
        (kept / "inner").write_text("inner")
        lone.write_text("lone")
        # Modes a removal that gave "the rights back" through a link would change.
        os.chmod(kept / "inner", 0o400)
        os.chmod(kept, 0o500)
        os.chmod(lone, 0o400)
        body = ("read_only = os.path.join(made, 'read-only')\n"
                "os.mkdir(read_only)\n"
                "for folder in (tmp, made, read_only):\n"
                "    name = os.path.join(folder, os.path.basename(made))\n"  # new in every run
                f"    os.symlink({str(kept)!r}, name + '-to-folder')\n"
                f"    os.symlink({str(lone)!r}, name + '-to-file')\n"
                "os.chmod(read_only, 0o500)\n")
        (base / "probe.py").write_text(PROBE + body + PROBE_END)  # the same suite line, with the links
        d, spec = self.piling_repo(line)
        r = self.run_piled(d, spec, tmp)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.runs(record, 3, r)
        self.assertEqual(sorted(os.listdir(kept)), ["inner"])
        self.assertEqual((kept / "inner").read_text(), "inner")
        self.assertEqual(lone.read_text(), "lone")
        for path, mode in ((kept, 0o500), (kept / "inner", 0o400), (lone, 0o400)):
            self.assertEqual(os.stat(path).st_mode & 0o7777, mode, str(path))
        self.assertEqual(os.listdir(tmp), [])

    def test_a_signal_during_a_hung_mutant_leaves_nothing_in_the_runners_temp_folder(self):
        _, tmp, record, line = self.probe()
        d, spec, pidfile = self.hanging_repo(suite=line + SUITE, mutant_timeout=60)
        self.addCleanup(self.drop, d)
        self.addCleanup(self.drop, pidfile.parent)
        p = self.start_tool(d, spec, tmp)
        try:
            self.wait_for(pidfile)
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=15)
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()
        self.assertFalse(self.alive(pidfile), "the hung suite outlived mutate.py")
        self.assertEqual(p.returncode, 128 + signal.SIGTERM)
        self.runs(record, 2)
        self.assertEqual(os.listdir(tmp), [])

    def test_the_temp_folder_a_suite_sees_is_at_most_20_characters_longer_than_the_runners(self):
        # Some suites make Unix sockets, whose path may have only about 100 characters.
        _, tmp, record, line = self.probe()
        d, spec = self.piling_repo(line)
        r = self.run_piled(d, spec, tmp)
        for s in self.runs(record, 3, r):
            self.assertLessEqual(len(s["tmp"]) - len(str(tmp)), 20, s["tmp"])

    def test_a_folder_that_cannot_be_removed_is_named_and_changes_no_result(self):
        base, tmp, record, line = self.probe("os.mkdir(os.path.join(made, 'stuck-folder'))\n")
        d, spec = self.piling_repo(line)
        control = base / "control"
        control.mkdir()
        plain = self.run_piled(d, spec, control)
        refused = self.run_piled(d, spec, tmp, "-c", REFUSE_RMDIR)
        self.runs(record, 6, refused)
        left = os.listdir(tmp)
        self.assertNotEqual(left, [], "the refusal took no effect")
        self.assertNotIn("Traceback", refused.stderr)
        self.assertEqual(refused.returncode, plain.returncode, refused.stdout + refused.stderr)

        def results(out):
            return [x for x in out.splitlines() if not x.startswith("  timing:") and str(base) not in x]

        self.assertEqual(results(refused.stdout), results(plain.stdout))
        lines = refused.stdout.splitlines()
        named = [x for x in lines if str(tmp) in x]
        self.assertEqual(len(named), 1, refused.stdout + refused.stderr)
        self.assertEqual(lines[-1], named[0], "the line comes at the end of the spec")
        self.assertEqual(len(left), 1, left)
        self.assertIn(os.path.join(str(tmp), left[0]), named[0])

    def stubbed(self, mutants):
        """(d, spec, tmp) for a run_spec in this process: TMP is to be the runner's temp folder."""
        base = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(self.drop, base)
        tmp = base / "tmp"
        tmp.mkdir()
        d, spec = self.repo(list(mutants))
        self.addCleanup(self.drop, d)
        return d, spec, tmp

    def run_stubbed(self, d, spec, tmp, run_suite, out):
        """run_spec with RUN_SUITE in place of mutate.run_suite, printing to OUT."""
        with mock.patch.object(tempfile, "tempdir", str(tmp)), \
                mock.patch.object(mutate, "run_suite", run_suite), contextlib.redirect_stdout(out):
            return mutate.run_spec(d, spec, "45")

    def test_the_temp_folder_is_as_long_in_every_run_as_in_the_first(self):
        # A socket path that just fits in the unmutated run must fit in every later one, or the
        # mutant counts as killed for the length alone. 101 runs: past the 10th and the 100th.
        d, spec, tmp = self.stubbed([{**NOTICED, "name": f"n{i}", "new": f"true; : {i}"} for i in range(100)])
        given = []

        def run_suite(cmd, cwd, env, timeout=None):
            given.append(env["TMPDIR"])
            return 0, "", False

        out = io.StringIO()
        self.run_stubbed(d, spec, tmp, run_suite, out)
        self.assertEqual(len(given), 101, out.getvalue())
        self.assertEqual(len(set(given)), 101, "a temp folder was given to two runs")
        self.assertEqual(sorted({len(path) for path in given}), [len(given[0])])
        self.assertLessEqual(len(given[0]) - len(str(tmp)), 20, given[0])

    def swap_trees(self):
        """(tree, outside): TREE/a/sub/file to be removed, and OUTSIDE/sub/file which must be left."""
        base = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(self.drop, base)
        tree, outside = base / "tree", base / "outside"
        for folder in (tree / "a" / "sub", outside / "sub"):
            folder.mkdir(parents=True)
            (folder / "file").write_text("x")
        return tree, outside

    def remove_with_a_swap(self, tree, outside, name):
        """remove_tree(TREE) while another program moves TREE/a aside and puts a link to OUTSIDE in
        its place, at the first call of the os module on something called NAME: after that call when
        it only looks (stat, lstat), before it when it does anything else. Returns whether it did."""
        swapped = []

        def watch(real, looks):
            def call(*args, **kwargs):
                path = args[0] if args else kwargs.get("path", ".")
                hit = (not swapped and not isinstance(path, int)
                       and os.path.basename(os.fsdecode(path)) == name)

                def swap():
                    swapped.append(True)
                    # Aside within TREE: a folder without rights cannot be moved to another parent.
                    os.rename(tree / "a", tree / "moved")
                    os.symlink(outside, tree / "a")

                if hit and not looks:
                    swap()
                result = real(*args, **kwargs)
                if hit and looks:
                    swap()
                return result
            return call

        calls = ("stat", "lstat", "open", "chmod", "scandir", "listdir", "unlink", "rmdir")
        with mock.patch.multiple(os, **{c: watch(getattr(os, c), c in ("stat", "lstat")) for c in calls}):
            mutate.remove_tree(tree)
        return bool(swapped)

    def modes(self, *paths):
        return [os.lstat(path).st_mode & 0o7777 for path in paths]

    def test_a_folder_swapped_for_a_link_during_the_removal_deletes_nothing_behind_the_link(self):
        tree, outside = self.swap_trees()
        kept = (outside, outside / "sub", outside / "sub" / "file")
        before = self.modes(*kept)
        # At the first touch of `sub`: `a` has been looked at and listed, its entry is next.
        self.assertTrue(self.remove_with_a_swap(tree, outside, "sub"), "the swap never took place")
        self.assertTrue((outside / "sub" / "file").exists(), "a file outside the tree was deleted")
        self.assertEqual((outside / "sub" / "file").read_text(), "x")
        self.assertEqual(self.modes(*kept), before)

    def test_a_folder_swapped_for_a_link_gets_no_rights_given_through_the_link(self):
        tree, outside = self.swap_trees()
        os.chmod(tree / "a", 0)
        os.chmod(outside, 0o500)
        # At the first touch of `a`: looked at as a folder without rights, the rights come next.
        self.assertTrue(self.remove_with_a_swap(tree, outside, "a"), "the swap never took place")
        self.assertEqual(self.modes(outside), [0o500], "the folder outside the tree changed its mode")
        self.assertEqual((outside / "sub" / "file").read_text(), "x")

    def test_a_signal_in_the_last_removal_still_names_everything_that_stays(self):
        d, spec, tmp = self.stubbed([NOTICED])
        real = os.rmdir
        signalled = []

        def rmdir(path, *args, **kwargs):
            # Neither the copy of the tree nor the spec's one folder can be removed, and the signal
            # arrives at the first try on the latter, after the copy was found to stay.
            name = os.path.basename(os.fsdecode(path))
            if name.startswith("mut-") and not signalled:
                signalled.append(True)
                raise SystemExit(143)
            if name.startswith(("mut-", "crewkit-mutate-")):
                raise OSError(errno.EBUSY, "made busy by the test", path)
            return real(path, *args, **kwargs)

        def run_suite(cmd, cwd, env, timeout=None):
            return 0, "", False

        out = io.StringIO()
        with mock.patch.object(os, "rmdir", rmdir), self.assertRaises(SystemExit) as cm:
            self.run_stubbed(d, spec, tmp, run_suite, out)
        self.assertEqual(cm.exception.code, 143)
        self.assertTrue(signalled, "the signal never arrived")
        left = sorted(os.listdir(tmp))
        self.assertEqual(len(left), 2, left)  # the copy of the tree and the spec's folder
        named = [line for line in out.getvalue().splitlines() if str(tmp) in line]
        self.assertEqual(len(named), 1, out.getvalue())
        for name in left:
            self.assertIn(os.path.join(str(tmp), name), named[0])

    @unittest.skipIf(os.geteuid() == 0, "root makes a folder in one without write rights: nothing would fail")
    def test_a_run_whose_folders_cannot_be_made_ends_the_run_as_a_failed_launch(self):
        # The unmutated run takes the write right from the folder above its own temp folder.
        _, tmp, record, line = self.probe("if not before:\n    os.chmod(os.path.dirname(tmp), 0o500)\n")
        d, spec = self.piling_repo(line)
        r = self.run_piled(d, spec, tmp)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertNotIn("Traceback", r.stderr)
        self.assertIn("mutate.py: the suite could not be started, the run is stopped: ", r.stderr)
        self.assertNotIn("killed", r.stdout)
        self.assertNotIn("SURVIVED", r.stdout)
        self.runs(record, 1, r)
        self.assertEqual(os.listdir(tmp), [])

    def test_a_signal_in_the_middle_of_the_last_cleanup_still_removes_everything(self):
        _, tmp, _, line = self.probe()
        d, spec = self.piling_repo(line)
        real, stopped = mutate._delete_tree, []

        def stopped_once(top):
            if os.path.basename(top).startswith("crewkit-mutate-") and not stopped:
                stopped.append(top)
                raise SystemExit(143)
            real(top)

        with mock.patch.object(tempfile, "tempdir", str(tmp)), \
                mock.patch("mutate._delete_tree", side_effect=stopped_once), \
                mock.patch("mutate.run_suite", side_effect=[Mutate.OK, Mutate.KILL, Mutate.KILL]), \
                contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(SystemExit) as end:
                mutate.run_spec(d, spec, "45")
        self.assertEqual(end.exception.code, 143)
        self.assertEqual(len(stopped), 1, "the signal never came")
        self.assertEqual(os.listdir(tmp), [])

    def test_a_removal_tries_a_second_time_and_then_gives_up(self):
        _, tmp, _, _ = self.probe()
        real, tops = mutate._delete_tree, []

        def fails_first(top):
            tops.append(top)
            if len(tops) == 2:
                real(top)

        with mock.patch("mutate._delete_tree", side_effect=fails_first):
            self.assertTrue(mutate.remove_tree(str(tmp)))
        self.assertFalse(tmp.exists())
        tmp.mkdir()
        with mock.patch("mutate._delete_tree") as never_removes:
            self.assertFalse(mutate.remove_tree(str(tmp)))
        self.assertEqual(never_removes.call_count, 2)


if __name__ == "__main__":
    unittest.main()
