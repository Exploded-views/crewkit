"""Every mutation runner refuses to start without the heavy lock (tools/heavy_lock.py):
tools/mutate.py (see test_mutate.py), tools/mutate.sh and tools/mutate-check-workflows.py."""
import contextlib
import errno
import fcntl
import importlib.util
import io
import json
import os
import pathlib
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
import safe_kill  # noqa: E402  (the direct os.kill calls in this file's own code; not Popen.kill or code in strings)


def env(lock, **extra):
    e = {k: v for k, v in os.environ.items() if k not in ("CI", "GITHUB_ACTIONS") and not k.startswith("BITC")}
    e["CREWKIT_HEAVY_LOCK"] = str(lock)
    e["CREWKIT_HEAVY_LOCK_TEST"] = "1"   # the override works only behind this flag
    e.update(extra)
    return e


def load():
    spec = importlib.util.spec_from_file_location("heavy_lock", ROOT / "tools" / "heavy_lock.py")
    hl = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(hl)
    return hl


def fresh_flock(path, mode):
    """Try `mode` (| LOCK_NB) on a new open file description: what an outside process sees."""
    fd = os.open(path, os.O_RDWR)
    try:
        fcntl.flock(fd, mode | fcntl.LOCK_NB)
        return True
    except OSError:
        return False
    finally:
        os.close(fd)


def take(fd, path, mode):
    """flock `fd` (on `path`) without waiting. A lock this process or a child of it already holds
    through another open file description would make a blocking flock wait for ever, and a mutant
    that converts an inherited descriptor does exactly that: fail at once instead, so it is killed."""
    try:
        fcntl.flock(fd, mode | fcntl.LOCK_NB)
    except OSError as e:
        os.close(fd)
        raise AssertionError(f"{path} is already held by another open file description, "
                             f"a blocking flock here would wait for ever ({e.strerror})") from e


class CrewHeavyRun(unittest.TestCase):
    """`crew-heavy run` holds heavy.lock shared (one fd) and heavy.slot1 or heavy.slot2 exclusive (another)."""

    def setUp(self):
        self.dir = pathlib.Path(tempfile.mkdtemp())
        self.lock = self.dir / "heavy.lock"
        for n in ("heavy.lock", "heavy.slot1", "heavy.slot2"):
            (self.dir / n).touch()
        self.fds = []

    def tearDown(self):
        for fd in self.fds:
            os.close(fd)

    def hold(self, path, mode):
        fd = os.open(path, os.O_RDWR)
        take(fd, path, mode)
        self.fds.append(fd)
        return fd

    def cli(self, *fds):
        return subprocess.run([sys.executable, str(ROOT / "tools" / "heavy_lock.py")], cwd=ROOT,
                              capture_output=True, text=True, env=env(self.lock), pass_fds=fds)

    def proof_here(self):
        with mock.patch.dict(os.environ, env(self.lock), clear=True):
            return load().proof()

    def test_hold_fails_at_once_on_a_lock_it_cannot_take_instead_of_waiting(self):
        # flock locks belong to the open file description. A child handed a run-hold descriptor
        # (pass_fds) shares that description, so a child that converts it to exclusive converts the
        # test's own lock too, and the next blocking hold() on the same file waits forever. That is
        # how two mutants that flock an inherited descriptor timed out instead of being killed.
        # hold() must raise, and say why; the alarm only turns a hang into a quick failure here.
        self.hold(self.lock, fcntl.LOCK_EX)
        signal.signal(signal.SIGALRM, lambda *a: self.fail("hold() blocked on a lock it cannot take"))
        signal.alarm(5)
        try:
            with self.assertRaises(AssertionError) as cm:
                self.hold(self.lock, fcntl.LOCK_SH)
        finally:
            signal.alarm(0)
            signal.signal(signal.SIGALRM, signal.SIG_DFL)
        self.assertIn("already held", str(cm.exception))

    def test_a_shared_lock_plus_a_slot_is_a_crew_heavy_run_hold(self):
        sh = self.hold(self.lock, fcntl.LOCK_SH)
        slot = self.hold(self.dir / "heavy.slot1", fcntl.LOCK_EX)
        self.assertEqual(self.cli(sh, slot).returncode, 0)

    def test_either_slot_will_do_and_a_sibling_run_on_the_other_changes_nothing(self):
        # The sibling holds the lock shared too (its own description) and slot 1; we are slot 2.
        self.hold(self.lock, fcntl.LOCK_SH)
        self.hold(self.dir / "heavy.slot1", fcntl.LOCK_EX)
        fd = os.open(self.lock, os.O_RDWR)
        slot = os.open(self.dir / "heavy.slot2", os.O_RDWR)
        try:
            fcntl.flock(fd, fcntl.LOCK_SH)
            fcntl.flock(slot, fcntl.LOCK_EX)
            self.assertEqual(self.cli(fd, slot).returncode, 0)
        finally:
            os.close(fd)
            os.close(slot)

    def run_with_slot(self, name, make=None):
        """A hand-built run hold: the lock shared, and the file `name` in the lock's directory held
        exclusively. Returns the check's exit status."""
        path = self.dir / name
        if make:
            make(path)
        else:
            path.touch()
        sh = self.hold(self.lock, fcntl.LOCK_SH)
        slot = self.hold(path, fcntl.LOCK_EX)
        return self.cli(sh, slot).returncode

    def test_any_numbered_slot_is_a_slot(self):
        for name in ("heavy.slot3", "heavy.slot7", "heavy.slot10", "heavy.slot999"):
            with self.subTest(name):
                self.assertEqual(self.run_with_slot(name), 0)

    def test_names_that_are_not_a_slot_number_are_not_slots(self):
        for name in ("heavy.slot0", "heavy.slot01", "heavy.slotX", "heavy.slot1.bak", "xheavy.slot1", "heavy.slot1000", "heavy.slot"):
            with self.subTest(name):
                self.assertEqual(self.run_with_slot(name), 1)

    def test_a_slot_that_is_a_symlink_is_not_accepted(self):
        real = self.dir / "real-slot-target"
        real.touch()
        slot = self.hold(real, fcntl.LOCK_EX)
        os.symlink(real, self.dir / "heavy.slot3")
        sh = self.hold(self.lock, fcntl.LOCK_SH)
        self.assertEqual(self.cli(sh, slot).returncode, 1)

    def test_a_slot_that_is_a_fifo_or_a_directory_is_skipped_without_blocking(self):
        os.mkfifo(self.dir / "heavy.slot4")
        (self.dir / "heavy.slot5").mkdir()
        sh = self.hold(self.lock, fcntl.LOCK_SH)
        self.assertEqual(self.cli(sh).returncode, 1)

    def test_a_shared_lock_without_a_slot_is_refused_and_stays_held(self):
        sh = self.hold(self.lock, fcntl.LOCK_SH)
        r = self.cli(sh)
        self.assertEqual(r.returncode, 1)
        self.assertIn("heavy lock", r.stderr)
        self.assertFalse(fresh_flock(self.lock, fcntl.LOCK_EX))   # a check never gives the lock up

    def test_in_process_a_refused_shared_fd_is_never_converted_to_exclusive(self):
        self.hold(self.lock, fcntl.LOCK_SH)
        self.assertIsNone(self.proof_here())
        self.assertFalse(fresh_flock(self.lock, fcntl.LOCK_EX))
        self.assertTrue(fresh_flock(self.lock, fcntl.LOCK_SH))

    def test_a_shared_lock_beside_a_sibling_is_refused_without_a_slot_and_both_stay_held(self):
        self.hold(self.lock, fcntl.LOCK_SH)
        sib = self.hold(self.lock, fcntl.LOCK_SH)
        self.assertIsNone(self.proof_here())
        self.assertFalse(fresh_flock(self.lock, fcntl.LOCK_EX))
        os.close(sib)
        self.fds.remove(sib)
        self.assertFalse(fresh_flock(self.lock, fcntl.LOCK_EX))   # the first is still held

    def test_a_slot_without_the_lock_is_refused(self):
        slot = self.hold(self.dir / "heavy.slot1", fcntl.LOCK_EX)
        self.assertEqual(self.cli(slot).returncode, 1)

    def test_a_slot_from_another_directory_is_refused(self):
        other = pathlib.Path(tempfile.mkdtemp())
        sh = self.hold(self.lock, fcntl.LOCK_SH)
        slot = self.hold(other / "heavy.slot1", fcntl.LOCK_EX) if (other / "heavy.slot1").touch() is None else None
        self.assertEqual(self.cli(sh, slot).returncode, 1)

    def test_an_inherited_slot_fd_on_a_free_slot_is_no_hold(self):
        # The slot is held by nobody (the child's fd is open, not locked): the probe gets it, so refuse.
        sh = self.hold(self.lock, fcntl.LOCK_SH)
        ours = os.open(self.dir / "heavy.slot1", os.O_RDWR)
        self.fds.append(ours)
        self.assertEqual(self.cli(sh, ours).returncode, 1)
        self.assertTrue(fresh_flock(self.dir / "heavy.slot1", fcntl.LOCK_EX))   # and the probe let go

    def test_the_probes_leave_nothing_held(self):
        sh = self.hold(self.lock, fcntl.LOCK_SH)
        slot = self.hold(self.dir / "heavy.slot1", fcntl.LOCK_EX)
        self.assertIn("descriptor", self.proof_here())
        for fd in (sh, slot):
            os.close(fd)
            self.fds.remove(fd)
        self.assertTrue(fresh_flock(self.lock, fcntl.LOCK_EX))
        self.assertTrue(fresh_flock(self.dir / "heavy.slot1", fcntl.LOCK_EX))

    def test_an_exclusive_probe_that_wins_is_let_go_and_refused(self):
        os.close(os.open(self.lock, os.O_RDWR))
        fd = os.open(self.lock, os.O_RDWR)   # open, nobody holds the lock
        self.fds.append(fd)
        self.assertIsNone(self.proof_here())
        self.assertTrue(fresh_flock(self.lock, fcntl.LOCK_EX))

    def test_an_exclusive_holder_still_passes_and_stays_exclusive(self):
        # bench, or a raw `flock heavy.lock cmd`: no slot needed, and the check never downgrades it.
        self.hold(self.lock, fcntl.LOCK_EX)
        self.assertIn("descriptor", self.proof_here())
        self.assertFalse(fresh_flock(self.lock, fcntl.LOCK_SH))

    def test_residual_an_unlocked_fd_passes_while_someone_else_holds_the_lock(self):
        # Documented in heavy_lock.py: the check is advisory. Another process holds the lock
        # exclusively; our open-but-unlocked descriptor on it is taken for a hold.
        other = subprocess.Popen([sys.executable, "-c",
                                  "import fcntl,sys,time;f=open(sys.argv[1]);fcntl.flock(f,fcntl.LOCK_EX);print('x',flush=True);time.sleep(30)",
                                  str(self.lock)], stdout=subprocess.PIPE, text=True)
        try:
            other.stdout.readline()
            ours = os.open(self.lock, os.O_RDWR)
            self.fds.append(ours)
            self.assertEqual(self.cli(ours).returncode, 0)
            self.assertFalse(fresh_flock(self.lock, fcntl.LOCK_SH))   # and the holder keeps it exclusive
        finally:
            other.kill()
            other.wait()

    def test_a_lock_held_by_someone_else_is_no_hold_without_an_inherited_descriptor(self):
        other = subprocess.Popen([sys.executable, "-c",
                                  "import fcntl,sys,time;f=open(sys.argv[1]);fcntl.flock(f,fcntl.LOCK_EX);print('x',flush=True);time.sleep(30)",
                                  str(self.lock)], stdout=subprocess.PIPE, text=True)
        try:
            other.stdout.readline()
            r = self.cli()
            self.assertEqual(r.returncode, 1)
            self.assertIn("heavy lock", r.stderr)   # a refusal, not a crash
        finally:
            other.kill()
            other.wait()

    def test_a_free_lock_with_an_inherited_fd_is_refused_even_with_a_slot_held(self):
        slot = self.hold(self.dir / "heavy.slot1", fcntl.LOCK_EX)
        ours = os.open(self.lock, os.O_RDWR)
        self.fds.append(ours)
        self.assertEqual(self.cli(ours, slot).returncode, 1)


class HomeCase(unittest.TestCase):
    """A scratch password-database home, and proof() run as that user."""

    def setUp(self):
        self.home = pathlib.Path(tempfile.mkdtemp())
        self.state = self.home / ".local" / "state" / "crew"
        self.fds = []

    def tearDown(self):
        for fd in self.fds:
            os.close(fd)

    def hold(self, path, mode):
        path = pathlib.Path(path)
        path.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(path, os.O_RDWR | os.O_CREAT)
        take(fd, path, mode)
        self.fds.append(fd)
        return fd

    def setting(self, line):
        (self.home / ".claude").mkdir(exist_ok=True)
        f = self.home / ".claude" / "crewkit.md"
        f.write_text("---\n" + line + "\n---\n")
        f.chmod(0o600)

    def proof(self, attrs=None, **extra):
        """proof() as this uid with the password database's home = self.home; ATTRS patch the module."""
        e = {k: v for k, v in os.environ.items()
             if not k.startswith(("CREWKIT_", "BITC")) and k not in ("CI", "GITHUB_ACTIONS")}
        e["HOME"] = "/nonexistent"
        e.update(extra)
        entry = mock.Mock(pw_dir=str(self.home))
        hl = load()
        with mock.patch.dict(os.environ, e, clear=True), mock.patch("pwd.getpwuid", return_value=entry), \
                mock.patch.multiple(hl, create=True, **(attrs or {})) if attrs else mock.patch.dict(os.environ, {}):
            r = hl.proof()
            self.hl = hl
            self.why = hl.refusal("t", "t") if r is None else ""
            return r

    def script(self, name, body):
        f = self.home / name
        f.write_text("#!/bin/sh\n" + body + "\n")
        f.chmod(0o755)
        return str(f)


class Scope(HomeCase):
    """Where the check applies and which lock it looks at: the default crew state dir
    (~ from the password database), a user-only `heavy_lock` setting, a test-only override."""

    def test_no_default_crew_state_dir_means_unguarded(self):
        self.assertEqual(self.proof(), "no crew state dir: unguarded")

    def test_a_uid_with_no_password_entry_is_unguarded_not_a_crash(self):
        """A container run as the caller's uid has no entry: no home, so no crew state dir and no
        user file. HOME is not consulted, even where it names a crew state dir."""
        (self.home / ".local" / "state" / "crew").mkdir(parents=True)
        hl = load()
        with mock.patch.dict(os.environ, {"HOME": str(self.home)}, clear=True), \
                mock.patch("pwd.getpwuid", side_effect=KeyError("getpwuid(): uid not found")):
            self.assertIsNone(hl.home())
            self.assertIsNone(hl.default_lock())
            self.assertEqual(hl.configured_lock(), (None, None))
            self.assertEqual(hl.proof(), "no crew state dir: unguarded")

    def test_no_default_dir_also_when_ci_is_set_or_not(self):
        for e in ({}, {"CI": "true", "GITHUB_ACTIONS": "true"}):
            self.assertEqual(self.proof(**e), "no crew state dir: unguarded")

    def test_with_the_default_dir_a_free_lock_is_refused(self):
        self.state.mkdir(parents=True)
        (self.state / "heavy.lock").touch()
        self.assertIsNone(self.proof())

    def test_with_the_default_dir_ci_is_no_way_round(self):
        self.state.mkdir(parents=True)
        for e in ({"CI": "true", "GITHUB_ACTIONS": "true"},):
            self.assertIsNone(self.proof(**e))

    def test_the_default_lock_comes_from_the_password_database_not_HOME(self):
        # HOME holds a lock this process holds exclusively; the password database's home has a free one.
        decoy = pathlib.Path(tempfile.mkdtemp())
        self.hold(decoy / ".local" / "state" / "crew" / "heavy.lock", fcntl.LOCK_EX)
        self.state.mkdir(parents=True)
        (self.state / "heavy.lock").touch()
        self.assertIsNone(self.proof(HOME=str(decoy)))

    def test_the_default_lock_held_exclusively_passes(self):
        self.hold(self.state / "heavy.lock", fcntl.LOCK_EX)
        self.assertIn("descriptor", self.proof())

    def test_the_setting_moves_the_lock(self):
        elsewhere = self.home / "elsewhere" / "heavy.lock"
        self.setting(f"heavy_lock: {elsewhere}")
        self.state.mkdir(parents=True)
        self.hold(elsewhere, fcntl.LOCK_EX)
        self.assertIn(str(elsewhere), self.proof())

    def test_with_the_setting_the_default_lock_is_no_longer_the_one(self):
        self.setting(f"heavy_lock: {self.home / 'elsewhere' / 'heavy.lock'}")
        (self.home / "elsewhere").mkdir()
        (self.home / "elsewhere" / "heavy.lock").touch()
        self.hold(self.state / "heavy.lock", fcntl.LOCK_EX)
        self.assertIsNone(self.proof())

    def test_the_setting_takes_a_leading_tilde(self):
        self.setting('heavy_lock: "~/moved/heavy.lock"')
        self.hold(self.home / "moved" / "heavy.lock", fcntl.LOCK_EX)
        self.state.mkdir(parents=True)
        self.assertIn("moved", self.proof())

    def test_the_setting_cannot_switch_the_guard_off(self):
        # A path in a directory that doesn't exist, on a host that has the default dir: still enforced.
        self.state.mkdir(parents=True)
        self.setting(f"heavy_lock: {self.home / 'nowhere' / 'heavy.lock'}")
        self.assertIsNone(self.proof())

    def test_the_setting_is_read_only_from_the_user_file(self):
        # A project's .claude/crewkit.md can't redirect the lock: the check reads the user file alone.
        project = pathlib.Path(tempfile.mkdtemp())
        (project / ".claude").mkdir()
        (project / ".git").mkdir()
        (project / ".claude" / "crewkit.md").write_text(f"---\nheavy_lock: {project}/heavy.lock\n---\n")
        self.hold(project / "heavy.lock", fcntl.LOCK_EX)
        self.state.mkdir(parents=True)
        (self.state / "heavy.lock").touch()
        old = os.getcwd()
        os.chdir(project)
        try:
            self.assertIsNone(self.proof())
        finally:
            os.chdir(old)

    def test_the_env_override_is_ignored_without_the_test_flag(self):
        self.state.mkdir(parents=True)
        (self.state / "heavy.lock").touch()
        scratch = self.home / "scratch.lock"
        self.hold(scratch, fcntl.LOCK_EX)
        self.assertIsNone(self.proof(CREWKIT_HEAVY_LOCK=str(scratch)))
        self.assertIn("scratch.lock", self.proof(CREWKIT_HEAVY_LOCK=str(scratch), CREWKIT_HEAVY_LOCK_TEST="1"))

    def test_the_env_override_with_the_flag_is_enforced_even_without_a_crew_dir(self):
        scratch = self.home / "scratch.lock"
        scratch.touch()
        self.assertIsNone(self.proof(CREWKIT_HEAVY_LOCK=str(scratch), CREWKIT_HEAVY_LOCK_TEST="1"))


class Lookup(HomeCase):
    """The settings lookup: no way for the environment to redirect it, and a failure refuses."""

    def crew_host(self):
        self.state.mkdir(parents=True)
        (self.state / "heavy.lock").touch()
        self.setting("heavy_lock:")   # the key, no value: the lookup runs and finds no setting

    def decoy(self):
        d = self.home / "decoy"
        d.mkdir()
        self.hold(d / "heavy.lock", fcntl.LOCK_EX)   # a lock this process holds: the redirect's target
        return d / "heavy.lock"

    def test_BASH_ENV_cannot_redirect_the_lock(self):
        self.crew_host()
        d = self.decoy()
        self.assertIsNone(self.proof(BASH_ENV=self.script("benv.sh", f"echo {d}; exit 0")))

    def test_an_exported_function_cannot_redirect_the_lock(self):
        self.crew_host()
        d = self.decoy()
        self.assertIsNone(self.proof(**{"BASH_FUNC_awk%%": f'() {{ echo "F={d}"; }}'}))

    def test_a_bash_earlier_on_PATH_cannot_redirect_the_lock(self):
        self.crew_host()
        d = self.decoy()
        fake = self.home / "fakebin"
        fake.mkdir()
        (fake / "bash").write_text(f"#!/bin/sh\necho {d}\n")
        (fake / "bash").chmod(0o755)
        self.assertIsNone(self.proof(PATH=f"{fake}:{os.environ['PATH']}"))

    def test_only_the_last_line_of_the_output_is_the_setting(self):
        self.crew_host()
        elsewhere = self.home / "elsewhere"
        elsewhere.mkdir()
        self.hold(elsewhere / "heavy.lock", fcntl.LOCK_EX)
        noisy = self.script("noisy", f"echo noise; echo {self.home / 'noise.lock'}; echo {elsewhere / 'heavy.lock'}")
        self.assertIn("elsewhere", self.proof({"BASH": noisy}))

    def test_a_configured_dir_alone_enforces_the_guard(self):
        x = self.home / "x"
        x.mkdir()
        (x / "heavy.lock").touch()
        self.setting(f"heavy_lock: {x / 'heavy.lock'}")
        self.assertIsNone(self.proof())   # no default dir, but not "unguarded"
        self.hold(x / "heavy.lock", fcntl.LOCK_EX)
        self.assertIn("x/heavy.lock", self.proof())

    def test_a_failed_lookup_refuses_and_says_why(self):
        self.crew_host()
        (self.home / "rel").mkdir()
        self.hold(self.home / "rel" / "heavy.lock", fcntl.LOCK_EX)   # a relative value that would resolve from the home
        for name, bash in (("missing", str(self.home / "no-such-bash")), ("nonzero", self.script("bad", "exit 3")),
                           ("relative", self.script("relbash", "echo rel/heavy.lock"))):
            with self.subTest(name):
                old = os.getcwd()
                os.chdir(self.home)   # so a relative value would resolve to the held lock
                try:
                    self.assertIsNone(self.proof({"BASH": bash}))
                finally:
                    os.chdir(old)
                self.assertIn("heavy_lock", self.why)

    def test_a_failed_lookup_is_never_unguarded_even_with_only_a_configured_dir(self):
        x = self.home / "x"
        x.mkdir()
        self.setting(f"heavy_lock: {x / 'heavy.lock'}")
        for bash in (str(self.home / "no-such-bash"), self.script("bad", "exit 3")):
            self.assertIsNone(self.proof({"BASH": bash}))

    def test_a_slow_lookup_refuses_not_unguarded(self):
        x = self.home / "x"
        x.mkdir()
        self.setting(f"heavy_lock: {x / 'heavy.lock'}")
        slow = self.script("slow", "exec sleep 5")
        self.assertIsNone(self.proof({"BASH": slow, "LOOKUP_TIMEOUT": 0.5}))
        self.assertIn("heavy_lock", self.why)

    def test_a_fifo_or_a_symlink_or_a_directory_as_the_lock_is_refused_and_never_opened_blocking(self):
        self.crew_host()
        os.mkfifo(self.home / "fifo")
        (self.home / "real").touch()
        os.symlink(self.home / "real", self.home / "link")
        (self.home / "adir").mkdir()
        for target in ("fifo", "link", "adir"):
            with self.subTest(target):
                self.assertIsNone(self.proof({"BASH": self.script("v", f"echo {self.home / target}")}))

    def test_a_symlink_to_a_held_lock_is_not_the_setting(self):
        self.crew_host()
        self.hold(self.home / "real.lock", fcntl.LOCK_EX)
        os.symlink(self.home / "real.lock", self.home / "link.lock")
        self.assertIsNone(self.proof({"BASH": self.script("v", f"echo {self.home / 'link.lock'}")}))
        self.assertIn("heavy_lock", self.why)

    def test_the_lookup_runs_bash_with_no_profile_or_rc_and_a_minimal_environment(self):
        self.crew_host()
        rec = self.home / "rec"
        self.proof({"BASH": self.script("v", f'echo "$@" > {rec}; env | cut -d= -f1 | sort >> {rec}')}, BASH_ENV="/x", FOO="1")
        text = rec.read_text()
        self.assertIn("--noprofile --norc", text)
        for name in ("BASH_ENV", "FOO"):
            self.assertNotIn(name + "\n", text)
        for name in ("HOME", "PATH", "LC_ALL"):
            self.assertIn(name + "\n", text)

    def test_a_user_file_settings_sh_would_skip_refuses_never_unguarded(self):
        # Configured lock only (no default dir). A crewkit.md writable by others is skipped by
        # lib/settings.sh and would read as "no setting": the same home must refuse at 0600 and 0666.
        x = self.home / "x"
        x.mkdir()
        (x / "heavy.lock").touch()
        self.setting(f"heavy_lock: {x / 'heavy.lock'}")
        f = self.home / ".claude" / "crewkit.md"
        self.assertIsNone(self.proof())
        f.chmod(0o666)
        self.assertIsNone(self.proof())
        self.assertIn("writable", self.why)
        f.chmod(0o600)
        self.hold(x / "heavy.lock", fcntl.LOCK_EX)
        self.assertIn("x/heavy.lock", self.proof())

    def configured_only(self):
        """A host with no default dir and a heavy_lock setting; returns the lock file."""
        x = self.home / "x"
        x.mkdir()
        lock = x / "heavy.lock"
        lock.touch()
        self.setting(f"heavy_lock: {lock}")
        return lock

    def user_file_behind_a_link(self, target_mode, link_mode):
        f = self.home / ".claude" / "crewkit.md"
        target = self.home / "dotfiles-crewkit.md"
        f.rename(target)
        target.chmod(target_mode)
        os.symlink(target, f)
        if hasattr(os, "lchmod"):
            os.lchmod(f, link_mode)   # macOS; on Linux every link is 0777
        elif link_mode != 0o777:
            self.skipTest("a link's mode can't be set here (Linux links are always 0777)")

    def test_a_symlinked_user_file_whose_link_is_world_writable_refuses(self):
        # lib/settings.sh's `find -perm -002` looks at the link itself and skips such a file.
        lock = self.configured_only()
        self.user_file_behind_a_link(0o600, 0o777)
        self.assertIsNone(self.proof())
        self.assertIn("writable", self.why)
        self.hold(lock, fcntl.LOCK_EX)
        self.assertIsNone(self.proof())   # still: the setting can't be trusted, so no pass either

    def test_a_world_writable_target_behind_a_plain_link_refuses(self):
        self.configured_only()
        self.user_file_behind_a_link(0o666, 0o755)
        self.assertIsNone(self.proof())
        self.assertIn("writable", self.why)

    def test_a_group_writable_user_file_is_allowed_as_settings_sh_allows_it(self):
        lock = self.configured_only()
        (self.home / ".claude" / "crewkit.md").chmod(0o660)
        self.hold(lock, fcntl.LOCK_EX)
        self.assertIn("x/heavy.lock", self.proof())

    def test_a_user_file_that_is_not_ours_refuses(self):
        self.configured_only()
        with mock.patch("os.getuid", return_value=os.getuid() + 1):
            self.assertIsNone(self.proof())
        self.assertIn("isn't yours", self.why)

    def test_a_user_file_that_vanishes_after_the_check_refuses_cleanly(self):
        with mock.patch("os.path.isfile", return_value=True):   # the file is gone when it is stat'ed
            self.assertIsNone(self.proof())
        self.assertIn("heavy_lock", self.why)

    def test_a_user_file_with_no_heavy_lock_key_needs_no_bash(self):
        self.setting("repo: o/r")
        gone = str(self.home / "no-such-bash")
        self.assertEqual(self.proof({"BASH": gone}), "no crew state dir: unguarded")
        self.state.mkdir(parents=True)
        (self.state / "heavy.lock").touch()
        self.assertIsNone(self.proof({"BASH": gone}))   # the default lock, free: a plain refusal
        self.assertNotIn("lookup failed", self.why)

    def test_a_user_file_with_the_key_and_no_bash_still_refuses(self):
        x = self.home / "x"
        x.mkdir()
        self.setting(f"heavy_lock: {x / 'heavy.lock'}")
        self.assertIsNone(self.proof({"BASH": str(self.home / "no-such-bash")}))
        self.assertIn("lookup failed", self.why)

    def test_a_failed_lookup_names_the_configured_lock_not_the_default(self):
        self.crew_host()
        self.assertIsNone(self.proof({"BASH": self.script("bad", "exit 3")}))
        self.assertIn("the configured lock (lookup failed:", self.why)
        self.assertNotIn(str(self.state), self.why)

    def test_a_default_lock_that_is_a_symlink_is_followed_a_configured_one_is_not(self):
        # crew-heavy opens the default path and follows a link, so the check does too; a configured
        # path is refused when it is a link (see test_a_symlink_to_a_held_lock_is_not_the_setting).
        self.state.mkdir(parents=True)
        self.hold(self.home / "real.lock", fcntl.LOCK_EX)
        os.symlink(self.home / "real.lock", self.state / "heavy.lock")
        self.assertIn("descriptor", self.proof())

    def test_the_refusal_names_the_lock_that_was_checked(self):
        self.crew_host()
        moved = self.home / "moved"
        moved.mkdir()
        (moved / "heavy.lock").touch()
        self.setting(f"heavy_lock: {moved / 'heavy.lock'}")
        self.assertIsNone(self.proof())
        self.assertIn(str(moved / "heavy.lock"), self.why)
        self.assertIn("heavyq.sh <secs>", self.why)

    def test_the_default_lock_is_named_when_it_was_checked(self):
        self.crew_host()
        self.assertIsNone(self.proof())
        self.assertIn(str(self.state / "heavy.lock"), self.why)

    def test_the_gate_s_refusal_says_gate_never_a_run_hold(self):
        # a whole gate is one `crew-heavy gate` hold, or split across claims, never one `run` hold.
        self.crew_host()
        self.assertIsNone(self.proof())
        why = self.hl.refusal("linux-gate.sh", "tools/linux-gate.sh")
        self.assertIn("heavyq.sh --mode gate <secs> tools/linux-gate.sh", why)
        self.assertIn("split", why)
        self.assertNotIn("heavyq.sh <secs> tools/linux-gate.sh", why)

    def test_a_suite_or_mutation_refusal_still_says_run(self):
        self.crew_host()
        self.assertIsNone(self.proof())
        why = self.hl.refusal("mutate.py", "python3 tools/mutate.py")
        self.assertIn("heavyq.sh <secs> python3 tools/mutate.py", why)
        self.assertNotIn("--mode gate", why)

    def test_no_refusal_advises_starting_a_job_with_crew_heavy(self):
        self.crew_host()
        self.assertIsNone(self.proof())
        for why in (self.hl.refusal("linux-gate.sh", "tools/linux-gate.sh"),
                    self.hl.refusal("mutate.py", "python3 tools/mutate.py"), self.why):
            for verb in ("run", "gate", "bench"):
                self.assertNotIn(f"crew-heavy {verb} <secs>", why)


class HeavyLock(unittest.TestCase):
    def setUp(self):
        self.lock = pathlib.Path(tempfile.mkdtemp()) / "heavy.lock"
        self.lock.touch()

    def run_cmd(self, cmd, hold):
        fd = os.open(self.lock, os.O_RDWR)
        try:
            if hold:
                fcntl.flock(fd, fcntl.LOCK_EX)
            return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, env=env(self.lock),
                                  pass_fds=(fd,) if hold else ())
        finally:
            os.close(fd)

    def test_the_check_passes_with_the_lock_and_refuses_without(self):
        cmd = [sys.executable, str(ROOT / "tools" / "heavy_lock.py")]
        self.assertEqual(self.run_cmd(cmd, hold=True).returncode, 0)
        r = self.run_cmd(cmd, hold=False)
        self.assertEqual(r.returncode, 1)
        self.assertIn("heavy lock", r.stderr)

    def test_no_lock_file_at_all_is_refused(self):
        missing = self.lock.parent / "none.lock"
        r = subprocess.run([sys.executable, str(ROOT / "tools" / "heavy_lock.py")], cwd=ROOT, capture_output=True,
                           text=True, env=env(missing))
        self.assertEqual(r.returncode, 1)

    def test_a_descriptor_on_another_file_isnt_the_lock(self):
        other = self.lock.parent / "other"
        other.touch()
        fd = os.open(other, os.O_RDWR)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            r = subprocess.run([sys.executable, str(ROOT / "tools" / "heavy_lock.py")], cwd=ROOT, capture_output=True,
                               text=True, env=env(self.lock), pass_fds=(fd,))
        finally:
            os.close(fd)
        self.assertEqual(r.returncode, 1)

    def test_mutate_sh_refuses_before_anything_else(self):
        # From outside any repository: past the lock check, mutate.sh would fail on git (128).
        r = subprocess.run(["bash", str(ROOT / "tools" / "mutate.sh")], cwd=tempfile.mkdtemp(), capture_output=True,
                           text=True, env=env(self.lock))
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("heavy lock", r.stderr)

    def test_a_hostile_PYTHONPATH_cannot_make_the_shell_callers_guard_pass(self):
        evil = pathlib.Path(tempfile.mkdtemp())
        (evil / "subprocess.py").write_text("import sys\nsys.exit(0)\n")
        r = subprocess.run(["bash", str(ROOT / "tools" / "mutate.sh")], cwd=tempfile.mkdtemp(), capture_output=True,
                           text=True, env=env(self.lock, PYTHONPATH=str(evil)))
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("heavy lock", r.stderr)

    def test_mutate_sh_refuses_without_the_lock_and_runs_nothing(self):
        r = self.run_cmd(["bash", str(ROOT / "tools" / "mutate.sh")], hold=False)
        self.assertEqual(r.returncode, 1)
        self.assertIn("heavy lock", r.stderr)
        self.assertNotIn("killed", r.stdout + r.stderr)

    def test_mutate_check_workflows_refuses_without_the_lock_and_runs_nothing(self):
        r = self.run_cmd([sys.executable, str(ROOT / "tools" / "mutate-check-workflows.py")], hold=False)
        self.assertEqual(r.returncode, 1)
        self.assertIn("heavy lock", r.stderr)
        self.assertNotIn("killed", r.stdout + r.stderr)

    # After the heavy lock, the runners also refuse where they cannot confine their suites
    # (tools/signal_scope.py), and run every suite confined.
    SHIM = """#!/bin/sh
case "$*" in
  *signal_scope.py\\ --check*)
    if [ "$SHIM_MODE" = refuse-check ]; then echo "scope refused for the test" >&2; exit 97; fi ;;
  *signal_scope.py\\ --\\ *)
    if [ "$SHIM_MODE" = refuse-run ]; then echo "scope refused for the test" >&2; exit 97; fi ;;
esac
exec %(py)s "$@"
"""

    def mutate_sh(self, cwd, *args, **extra):
        """tools/mutate.sh ARGS holding the lock, with a python3 on PATH that refuses the scope as SHIM_MODE says."""
        shims = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(__import__("shutil").rmtree, shims, True)
        (shims / "python3").write_text(self.SHIM % {"py": sys.executable})
        (shims / "python3").chmod(0o755)
        fd = os.open(self.lock, os.O_RDWR)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            return subprocess.run(["bash", str(ROOT / "tools" / "mutate.sh"), *args], cwd=cwd, capture_output=True,
                                  text=True, timeout=120, pass_fds=(fd,),
                                  env=env(self.lock, PATH=f"{shims}:{os.environ['PATH']}", **extra))
        finally:
            os.close(fd)

    def fake_repo(self, bats_body, install="#!/usr/bin/env bash\n"):
        """A repository where mutate.sh finds an install.sh (by default no mutant applies), a get-bats.sh and a
        stand-in bats."""
        d = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(__import__("shutil").rmtree, d, True)
        subprocess.run(["git", "init", "-q"], cwd=d, check=True)
        (d / "install.sh").write_text(install)
        (d / "tools").mkdir()
        bats = d / "fake-bats"
        bats.write_text(f"#!{sys.executable}\n{bats_body}")
        bats.chmod(0o755)
        get = d / "tools" / "get-bats.sh"
        get.write_text(f"#!/bin/sh\necho {bats}\n")
        get.chmod(0o755)
        return d

    def test_mutate_sh_refuses_where_the_scope_is_refused_and_runs_nothing(self):
        # From outside any repository: past the scope check, mutate.sh would fail on git (128).
        r = self.mutate_sh(tempfile.mkdtemp(), SHIM_MODE="refuse-check")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("scope refused for the test", r.stderr)
        self.assertNotIn("killed", r.stdout + r.stderr)

    def test_a_refused_suite_run_stops_mutate_sh_with_an_error_not_a_kill(self):
        rec = pathlib.Path(tempfile.mkdtemp()) / "rec"
        self.addCleanup(__import__("shutil").rmtree, rec.parent, True)
        d = self.fake_repo(f"open({str(rec)!r}, 'a').write('ran\\n')\n")
        r = self.mutate_sh(d, SHIM_MODE="refuse-run")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertFalse(rec.exists(), "the suite ran although the scope refused it")
        self.assertIn("not contained", r.stdout + r.stderr)  # said as such, not as a failed baseline
        self.assertIn("scope refused for the test", r.stdout + r.stderr)
        for word in ("killed", "SURVIVED"):
            self.assertNotIn(word, r.stdout + r.stderr)

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_a_suite_that_cannot_be_started_on_a_later_run_stops_mutate_sh_with_an_error_not_a_kill(self):
        # The stand-in bats passes both unmutated runs, then removes itself: the first mutant's run gets 127 from the
        # launcher. (A 126 from a transient exec failure is handled the same way.) The stand-in install.sh
        # holds the text the first real mutant applies to.
        d = self.fake_repo("import os, sys\nprint('ok 1 a')\nif '--filter' not in sys.argv: os.unlink(sys.argv[0])\n",
                           install='#!/usr/bin/env bash\n[[ $got == "$2" ]] || exit 1\n')
        r = self.mutate_sh(d, SHIM_MODE="none")
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 1, out)
        self.assertIn("could not be started", out)
        self.assertIn("exit 127", out)
        for word in ("killed", "SURVIVED"):
            self.assertNotIn(word, out)

    @staticmethod
    def mutant_list():
        """The entries of mutate.sh's list, each as its @@ fields."""
        listed = subprocess.run(["bash", "-c", 'source <(sed -n "/^mutants=(/,/^)/p" "$1"); printf "%s\\0" "${mutants[@]}"',
                                 "-", str(ROOT / "tools" / "mutate.sh")], capture_output=True, text=True, check=True).stdout
        return [m.split("@@") for m in listed.split("\0")[:-1]]

    # A stand-in bats that passes on the unmutated script and fails on every mutant.
    KILLS = ("import os, sys\n"
             "mutant = bool(os.environ.get('INSTALL_SH'))\n"
             "print('not ok 1 a' if mutant else 'ok 1 a')\n"
             "sys.exit(int(mutant))\n")

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_mutate_sh_slices_give_every_entry_of_the_list_exactly_once(self):
        d = self.fake_repo("print('ok 1 a')\n")   # its install.sh holds no old text: each entry taken says so by name

        def taken(*args):
            r = self.mutate_sh(d, *args, SHIM_MODE="none", INSTALL_SH="")
            self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
            return re.findall(r"^  NOT APPLIED  (.*)$", r.stdout, re.M)

        every = taken()
        self.assertEqual(every, [m[0] for m in self.mutant_list()])
        self.assertEqual(len(set(every)), len(every), "a name is there twice")
        slices = []
        for k in range(1, 5):
            slices.append(taken("--slice", f"{k}/4"))
            self.assertEqual(slices[-1], every[k - 1::4], f"slice {k}/4")
        self.assertEqual(sorted(sum(slices, [])), sorted(every))
        self.assertEqual(taken("--slice=2/4"), every[1::4], "--slice=2/4")

    def test_mutate_sh_ends_with_status_2_on_bad_arguments_and_runs_nothing(self):
        # No lock held and outside any repository: past the argument check, mutate.sh would end with 1 (the lock).
        outside = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, outside, True)
        values = ("0/4", "5/4", "a/4", "1/0", "1", "", "1/4x")
        for args in (*(["--slice", v] for v in values), *([f"--slice={v}"] for v in values), ["--slice"],
                     ["--slice", "1/4", "--slice", "2/4"], ["--slice=1/4", "--slice=1/4"],
                     ["--nope"], ["1/4"], ["--slice", "1/4", "more"]):
            with self.subTest(args=args):
                r = subprocess.run(["bash", str(ROOT / "tools" / "mutate.sh"), *args], cwd=outside,
                                   capture_output=True, text=True, env=env(self.lock), timeout=120)
                self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
                self.assertEqual(r.stdout, "")

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_mutate_sh_closing_line_names_the_slice_and_counts_its_entries(self):
        n = len(self.mutant_list())   # slice 1/n takes the first entry only
        d = self.fake_repo(self.KILLS, install='#!/usr/bin/env bash\n[[ $got == "$2" ]] || exit 1\n')
        r = self.mutate_sh(d, "--slice", f"1/{n}", SHIM_MODE="none", INSTALL_SH="")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.splitlines()[-1], f"mutate: slice 1/{n}: all 1 mutants killed")

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_mutate_sh_closing_line_without_a_slice_names_none(self):
        # Every entry applies to the real install.sh, and the stand-in bats fails each one.
        d = self.fake_repo(self.KILLS, install=(ROOT / "install.sh").read_text())
        r = self.mutate_sh(d, SHIM_MODE="none", INSTALL_SH="")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.splitlines()[-1], f"mutate: all {len(self.mutant_list())} mutants killed")

    PASS = ("1..1\nok 1 downgrade: a", 0)

    def first_set(self, *filtered, alone=PASS, named_alone=PASS, named=PASS, full=0, install="allow_downgrade=0\n"):
        """mutate.sh with a stand-in bats. ALONE, NAMED_ALONE, NAMED and each of FILTERED is (output, exit code). A run
        whose --filter matches exactly one test of install.bats is "named", the one test a mutant names: it gives
        NAMED_ALONE on the unmutated script and NAMED on a mutant. The first run of the set, on the unmutated script,
        gives ALONE, and the ones after it give FILTERED in turn. The first unfiltered run, the
        baseline, passes, and each later one exits FULL. Returns the result and the runs in order, each with the
        install.sh it was given: "as-is" or "mutant". The stand-in install.sh holds the text of one real mutant
        ("downgrade: allowed without the flag" by default)."""
        rec = pathlib.Path(tempfile.mkdtemp()) / "rec"
        self.addCleanup(__import__("shutil").rmtree, rec.parent, True)
        rec.touch()
        install = "#!/usr/bin/env bash\n" + install
        body = ("import os, re, sys\n"
                f"rec, install, first = {str(rec)!r}, {install!r}, {[alone, *filtered]!r}\n"
                f"names, named = {self.bats_names()!r}, {{'as-is': {named_alone!r}, 'mutant': {named!r}}}\n"
                "runs = open(rec).read().split()\n"
                "f = '--filter' in sys.argv\n"
                "kind = 'first:' + sys.argv[sys.argv.index('--filter') + 1] if f else 'full'\n"
                "given = os.environ.get('INSTALL_SH')\n"
                "given = 'mutant' if given and open(given).read() != install else 'as-is'\n"
                "if f and sum(bool(re.search(sys.argv[sys.argv.index('--filter') + 1], n)) for n in names) == 1:\n"
                "    open(rec, 'a').write('named:' + given + '\\n')\n"
                "    print(named[given][0], end=''); sys.exit(named[given][1])\n"
                "open(rec, 'a').write(kind + ':' + given + '\\n')\n"
                "before = [r for r in runs if r.startswith('first:' if f else 'full:')]\n"
                "if f:\n"
                "    out, rc = first[len(before)]\n"
                "    print(out, end=''); sys.exit(rc)\n"
                f"print('1..1'); sys.exit({full} if before else 0)\n")
        r = self.mutate_sh(self.fake_repo(body, install=install), SHIM_MODE="none", INSTALL_SH="")
        return r, rec.read_text().split()

    NAME = "downgrade: allowed without the flag"
    UNMUTATED = ["first:^downgrade:as-is", "full:as-is"]   # what runs before any mutant
    NAMED = ["named:as-is", "named:mutant"]   # the test the mutant names: alone on the unmutated script, then on the mutant

    @staticmethod
    def bats_names():
        return re.findall(r'^@test "(downgrade.*)" \{$', (ROOT / "tests" / "install.bats").read_text(), re.M)

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_mutate_sh_counts_a_failure_of_the_test_a_mutant_names_as_the_kill_and_runs_nothing_more(self):
        r, runs = self.first_set(named=("1..1\nnot ok 1 downgrade: a", 1))
        self.assertRegex(r.stdout, rf"killed +{self.NAME}")
        self.assertEqual(runs, [*self.UNMUTATED, *self.NAMED])

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_mutate_sh_stops_when_the_test_a_mutant_names_is_not_there_or_fails_unmutated(self):
        for out, rc in (("1..0", 0), ("1..0", 1), ("", 0), ("", 1), ("1..1\nnot ok 1 downgrade: a", 1)):
            with self.subTest(out=out, rc=rc):
                r, runs = self.first_set(named_alone=(out, rc), named=("1..1\nnot ok 1 downgrade: a", 1))
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertIn(f"named by '{self.NAME}'", r.stderr)
                self.assertNotRegex(r.stdout + r.stderr, r"killed|SURVIVED")
                self.assertEqual(runs, [*self.UNMUTATED, "named:as-is"])

    def test_every_downgrade_mutant_names_one_test_that_exists(self):
        names = self.bats_names()
        self.assertGreater(len(names), 40)
        for m in self.mutant_list():
            with self.subTest(mutant=m[0]):
                if m[0].startswith("downgrade: "):
                    self.assertEqual(len(m), 4)
                    self.assertEqual(names.count(m[3]), 1, m[3])
                else:
                    self.assertEqual(len(m), 3)

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_mutate_sh_counts_a_failing_test_of_the_first_set_as_the_kill_and_skips_the_full_suite(self):
        r, runs = self.first_set(("1..2\nok 1 downgrade: a\nnot ok 2 downgrade: b", 1))
        self.assertRegex(r.stdout, rf"killed +{self.NAME}")
        self.assertEqual(runs, [*self.UNMUTATED, *self.NAMED, "first:^downgrade:mutant"])

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_mutate_sh_sends_a_mutant_the_first_set_misses_to_the_full_suite(self):
        for full, word in ((1, "killed"), (0, "SURVIVED")):
            with self.subTest(full=full):
                r, runs = self.first_set(("1..1\nok 1 downgrade: a", 0), full=full)
                self.assertRegex(r.stdout, rf"{word} +{self.NAME}")
                self.assertEqual(runs, [*self.UNMUTATED, *self.NAMED, "first:^downgrade:mutant", "full:mutant"])

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_mutate_sh_stops_with_an_error_when_the_first_set_proves_nothing(self):
        for out, rc in (("1..0", 0), ("1..0", 1), ("", 0), ("", 1), ("1..2\nok 1 downgrade: a", 1)):
            with self.subTest(out=out, rc=rc):
                r, runs = self.first_set((out, rc))
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertIn(self.NAME, r.stderr)
                self.assertIn("proves nothing", r.stderr)
                self.assertNotRegex(r.stdout + r.stderr, r"killed|SURVIVED")
                self.assertEqual(runs, [*self.UNMUTATED, *self.NAMED, "first:^downgrade:mutant"])

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_mutate_sh_reads_no_result_of_an_earlier_run(self):
        # The first mutant is killed; the second one's first set crashes without a word. A "not ok" left over from the
        # first would make that a kill.
        r, runs = self.first_set(("not ok 1 downgrade: a", 1), ("", 1), install="allow_downgrade=0\nasked=1\n")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertRegex(r.stdout, rf"killed +{self.NAME}")
        self.assertRegex(r.stderr, "'downgrade: on_exit not told that a version was asked'.*proves nothing")
        self.assertNotIn("not told that a version was asked", r.stdout)
        self.assertEqual(runs, [*self.UNMUTATED, *[*self.NAMED, "first:^downgrade:mutant"] * 2])

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_mutate_sh_stops_before_any_mutant_when_the_first_set_alone_does_not_pass_unmutated(self):
        # A downgrade test that needs one before it, outside the filter, fails for every mutant: 38 false kills.
        for out, rc in (("1..2\nok 1 downgrade: a\nnot ok 2 downgrade: b", 1), ("1..0", 0), ("", 0), ("", 1)):
            with self.subTest(out=out, rc=rc):
                r, runs = self.first_set(("not ok 1 downgrade: a", 1), alone=(out, rc))
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertIn("the downgrade tests alone", r.stderr)
                self.assertNotRegex(r.stdout + r.stderr, r"killed|SURVIVED")
                self.assertEqual(runs, self.UNMUTATED[:1])

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_mutate_sh_runs_only_the_full_suite_for_every_other_mutant(self):
        r, runs = self.first_set(full=1, install='[[ $got == "$2" ]] || exit 1\n')
        self.assertRegex(r.stdout, r"killed +sha256 compare always passes")
        self.assertEqual(runs, [*self.UNMUTATED, "full:mutant"])

    def test_the_first_set_is_there_to_run(self):
        """The filter mutate.sh uses matches tests that exist, and the names it is used for are in its list."""
        self.assertGreater(len(re.findall(r'^@test "downgrade', (ROOT / "tests" / "install.bats").read_text(), re.M)), 40)
        script = (ROOT / "tools" / "mutate.sh").read_text()
        self.assertGreater(len(re.findall(r"^  'downgrade: ", script, re.M)), 30)
        self.assertEqual(script.count("--filter '^downgrade'"), 1)

    @unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")
    def test_mutate_sh_runs_its_suite_in_a_scope_that_reaches_nothing_outside(self):
        rec = pathlib.Path(tempfile.mkdtemp()) / "rec"
        self.addCleanup(__import__("shutil").rmtree, rec.parent, True)
        sleeper = subprocess.Popen(["sleep", "120"])
        self.addCleanup(lambda: (sleeper.kill(), sleeper.wait()))
        body = ("import os\n"
                "print('ok 1 a')\n"
                "def p(pid):\n"
                "    try:\n        os.kill(pid, 0); return 'allowed'\n"
                "    except PermissionError: return 'refused'\n"
                f"open({str(rec)!r}, 'a').write(p(os.getppid()) + ' ' + p({sleeper.pid}) + '\\n')\n")
        d = self.fake_repo(body)
        r = self.mutate_sh(d, SHIM_MODE="none")
        self.assertIn(r.returncode, (0, 1), r.stdout + r.stderr)
        self.assertEqual(rec.read_text().split("\n")[:-1], ["refused refused"] * 2, r.stdout + r.stderr)  # both unmutated runs

    def runner(self):
        sys.path.insert(0, str(ROOT / "tools"))
        import heavy_lock
        import signal_scope
        loaded = importlib.util.spec_from_file_location("mutate_check_workflows_scope", ROOT / "tools" / "mutate-check-workflows.py")
        runner = importlib.util.module_from_spec(loaded)
        loaded.loader.exec_module(runner)
        return runner, heavy_lock, signal_scope

    def test_mutate_check_workflows_refuses_without_a_scope_before_any_copy_or_suite(self):
        runner, heavy_lock, signal_scope = self.runner()
        err = io.StringIO()
        with mock.patch.object(heavy_lock, "proof", return_value=True), \
                mock.patch.object(signal_scope, "refusal_reason", return_value="no scope, test"), \
                mock.patch.object(runner.subprocess, "run", side_effect=AssertionError("a suite ran")), \
                mock.patch.object(runner.shutil, "copytree", side_effect=AssertionError("a copy was made")), \
                contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(err):
            rc = runner.main()
        self.assertEqual(rc, 1)
        self.assertIn("mutate-check-workflows.py: refusing to run: no scope, test", err.getvalue())
        self.assertNotIn("killed", out.getvalue() + err.getvalue())

    def test_mutate_check_workflows_starts_every_suite_run_with_the_scope(self):
        runner, heavy_lock, signal_scope = self.runner()

        def confined():
            raise AssertionError("never called here: it would confine the test process")
        calls = []

        def fake_run(argv, **kw):
            calls.append(kw)
            return mock.Mock(returncode=0 if len(calls) == 1 else 1)  # the baseline passes, every mutant is killed

        with mock.patch.object(heavy_lock, "proof", return_value=True), \
                mock.patch.object(signal_scope, "refusal_reason", return_value=None), \
                mock.patch.object(signal_scope, "preexec", return_value=confined), \
                mock.patch.object(runner.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stdout(io.StringIO()):
            runner.main()
        self.assertGreaterEqual(len(calls), 3)
        for kw in calls:
            self.assertIs(kw.get("preexec_fn"), confined)

    def test_mutate_check_workflows_runs_every_suite_with_sigchld_at_its_default(self):
        # Started with SIGCHLD ignored, subprocess would read every suite result as 0: the baseline would
        # "pass" and every mutant "survive". main() sets the default back before it starts anything.
        runner, heavy_lock, signal_scope = self.runner()
        saved = signal.getsignal(signal.SIGCHLD)
        self.addCleanup(signal.signal, signal.SIGCHLD, saved)
        seen = []

        def fake_run(argv, **kw):
            seen.append(signal.getsignal(signal.SIGCHLD))
            return mock.Mock(returncode=1)  # the baseline fails: the run must say so and stop

        signal.signal(signal.SIGCHLD, signal.SIG_IGN)
        out = io.StringIO()
        with mock.patch.object(heavy_lock, "proof", return_value=True), \
                mock.patch.object(signal_scope, "refusal_reason", return_value=None), \
                mock.patch.object(signal_scope, "preexec", return_value=lambda: None), \
                mock.patch.object(runner.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stdout(out):
            rc = runner.main()
        self.assertEqual(rc, 1)
        self.assertEqual(seen, [signal.SIG_DFL])
        self.assertIn("the unmutated tests fail", out.getvalue())

    def second_launch_fails(self, failure, checks=(None, None)):
        """main() with the second suite launch raising FAILURE; refusal_reason() answers CHECKS in turn (the
        up-front check, then the second one). Returns (rc, stdout, stderr, number of launches, tmp)."""
        runner, heavy_lock, signal_scope = self.runner()
        tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(__import__("shutil").rmtree, tmp, True)
        calls = []

        def fake_run(argv, **kw):
            calls.append(kw)
            if len(calls) == 2:  # the first mutant's run
                raise failure
            return mock.Mock(returncode=0)

        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(tempfile, "tempdir", str(tmp)), \
                mock.patch.object(heavy_lock, "proof", return_value=True), \
                mock.patch.object(signal_scope, "refusal_reason", side_effect=list(checks)), \
                mock.patch.object(signal_scope, "preexec", return_value=lambda: None), \
                mock.patch.object(runner.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = runner.main()
        return rc, out.getvalue(), err.getvalue(), len(calls), tmp

    def test_mutate_check_workflows_stops_when_a_later_launch_fails_and_removes_its_tree(self):
        rc, out, err, launches, tmp = self.second_launch_fails(subprocess.SubprocessError("preexec boom"))
        self.assertEqual(rc, 1, out + err)
        self.assertEqual(launches, 2)
        for word in ("killed", "SURVIVED"):
            self.assertNotIn(word, out + err)
        self.assertIn("mutate-check-workflows.py: the suite could not be started, the run is stopped: ", err)
        self.assertIn("preexec boom", err)
        self.assertIn("no reason found on a second check", err)
        self.assertEqual(list(tmp.iterdir()), [], "the temp tree was left behind")

    def test_mutate_check_workflows_ends_a_launch_that_fails_with_an_os_error_the_same_way(self):
        rc, out, err, launches, tmp = self.second_launch_fails(FileNotFoundError(2, "python gone"))
        self.assertEqual(rc, 1, out + err)
        self.assertEqual(launches, 2)
        for word in ("killed", "SURVIVED"):
            self.assertNotIn(word, out + err)
        self.assertIn("the suite could not be started, the run is stopped: ", err)
        self.assertIn("python gone", err)
        self.assertEqual(list(tmp.iterdir()), [], "the temp tree was left behind")

    def test_mutate_check_workflows_names_the_likely_reason_from_a_second_check(self):
        rc, out, err, _, _ = self.second_launch_fails(subprocess.SubprocessError("preexec boom"),
                                                     checks=(None, "the scope went away, test"))
        self.assertEqual(rc, 1, out + err)
        self.assertIn("the scope went away, test", err)
        self.assertNotIn("no reason found", err)

    def test_an_os_error_that_is_not_the_launch_is_not_swallowed_as_one(self):
        # Only the launch is a launch error: a failed copy of the tests directory still raises.
        runner, heavy_lock, signal_scope = self.runner()
        with mock.patch.object(heavy_lock, "proof", return_value=True), \
                mock.patch.object(signal_scope, "refusal_reason", return_value=None), \
                mock.patch.object(runner.shutil, "copytree", side_effect=PermissionError(13, "no copy, test")), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(PermissionError):
                runner.main()


STUB = """#!%(py)s
import os, sys, time
if os.environ.get("FAKE_REC"):
    open(os.environ["FAKE_REC"], "a").write(repr((sys.argv[1:], os.environ.get("BITC_DIR"))) + "\\n")
a = sys.argv[1:]
if len(a) != 6 or a[0] != "--state-dir" or a[2] != "--config" or a[4:] != ["status", "--json"]:
    sys.exit(64)   # the global flags come before the subcommand, as in bitc itself
time.sleep(float(os.environ.get("FAKE_SLEEP", "0")))
sys.stdout.write(open(os.environ["FAKE_STATUS"]).read())
sys.exit(int(os.environ.get("FAKE_RC", "0")))
"""


class BitcHold(unittest.TestCase):
    """A hold verified through bitc: BITC_JOB names a holder, in heavy/gate/bench, whose pid is this
    process or an ancestor of it. Everything else falls through to the flock checks."""

    JOB = "c7c68d84"

    def setUp(self):
        self.dir = pathlib.Path(tempfile.mkdtemp())
        self.lock = self.dir / "heavy.lock"
        self.lock.touch()
        self.stub = self.dir / "bitc"
        self.stub.write_text(STUB % {"py": sys.executable})
        self.stub.chmod(0o755)
        self.status = self.dir / "status.json"
        self.kids = []
        self.home = self.dir / "home"   # the home the proof sees: never this machine's
        (self.home / ".config" / "bitc").mkdir(parents=True)
        self.config = self.home / ".config" / "bitc" / "bitc.toml"
        self.config.write_text("")
        self.config.chmod(0o644)

    def tearDown(self):
        for k in self.kids:
            k.kill()
            k.wait()

    def write(self, pool="heavy", job=None, pid=None, slot=1, slots=3):
        import json
        holders = [] if job is None else [{"job": job, "slot": slot, "pid": pid, "since": "2026-01-01T00:00:00Z"}]
        self.status.write_text(json.dumps({"version": "1", "pools": [
            {"name": "light", "slots": 8, "holders": []}, {"name": pool, "slots": slots, "holders": holders}]}))

    def proof(self, **extra):
        e = env(self.lock, BITC=str(self.stub), FAKE_STATUS=str(self.status), BITC_JOB=self.JOB,
                BITC_POOL="heavy", BITC_SLOT="heavy.1", BITC_HOLD="x:y")
        e.update(extra)
        for k in [k for k, v in e.items() if v is None]:
            del e[k]
        with mock.patch.dict(os.environ, e, clear=True):
            hl = load()
            hl.BITC_TIMEOUT = 1.5 if "FAKE_SLEEP" in extra else 10   # short only for the bitc that hangs
            hl.home = lambda: str(self.home)
            return hl.proof(), hl

    def child(self, code, **extra):
        """Run `code` in a child python that has loaded tools/heavy_lock.py as `m`, with the test
        switch on and a config file; its parent is THIS process (pid > 1 whoever started the runner)."""
        pre = ("import importlib.util as u, sys, json; sp = u.spec_from_file_location('hl', %r); "
               "m = u.module_from_spec(sp); sp.loader.exec_module(m); " % str(ROOT / "tools" / "heavy_lock.py"))
        e = env(self.lock, BITC=str(self.stub), FAKE_STATUS=str(self.status), BITC_JOB=self.JOB,
                BITC_CONFIG=str(self.config), **extra)
        return subprocess.run([sys.executable, "-c", pre + code], env=e, capture_output=True, text=True)

    def stranger(self):
        k = subprocess.Popen(["sleep", "30"])
        self.kids.append(k)
        return k.pid

    def test_a_holder_that_is_this_process_passes(self):
        self.write(job=self.JOB, pid=os.getpid())
        got, _ = self.proof()
        self.assertIn(self.JOB, got or "")

    def test_a_holder_that_is_the_parent_passes(self):
        # The holder is the PARENT of the checking process: a child of this test process checks.
        self.write(job=self.JOB, pid=os.getpid())
        r = self.child("sys.exit(0 if m.proof() else 1)")
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_pid_1_is_never_a_holder(self):
        # ancestors() stops before pid 1 (a container runner's parent is pid 1; a holder there proves nothing).
        self.write(job=self.JOB, pid=1)
        self.assertIsNone(self.proof()[0])
        r = self.child("sys.exit(0 if m.proof() else 1)")
        self.assertEqual(r.returncode, 1, r.stderr)

    def test_a_holder_two_levels_up_passes(self):
        self.write(job=self.JOB, pid=os.getpid())
        code = ("import importlib.util as u, sys; sp = u.spec_from_file_location('hl', %r); m = u.module_from_spec(sp); "
                "sp.loader.exec_module(m); sys.exit(0 if m.proof() else 1)" % str(ROOT / "tools" / "heavy_lock.py"))
        r = subprocess.run(["sh", "-c", f'"{sys.executable}" -c "$0"', code], env=env(self.lock, BITC=str(self.stub),
                           FAKE_STATUS=str(self.status), BITC_JOB=self.JOB, BITC_CONFIG=str(self.config)),
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_a_holder_that_is_an_unrelated_process_fails(self):
        self.write(job=self.JOB, pid=self.stranger())
        self.assertIsNone(self.proof()[0])

    def test_a_forged_job_held_by_another_process_fails(self):
        self.write(job="deadbeef", pid=self.stranger())
        self.assertIsNone(self.proof(BITC_JOB="deadbeef")[0])

    def test_no_matching_job_fails(self):
        self.write(job="deadbeef", pid=os.getpid())
        self.assertIsNone(self.proof()[0])

    def test_no_holders_at_all_fails(self):
        self.write()
        self.assertIsNone(self.proof()[0])

    def test_pools_that_count_are_heavy_gate_and_bench(self):
        for pool in ("heavy", "gate", "bench"):
            with self.subTest(pool):
                self.write(pool=pool, job=self.JOB, pid=os.getpid())
                self.assertTrue(self.proof()[0])

    def test_a_light_pool_holder_fails(self):
        for pool in ("light", "other"):
            with self.subTest(pool):
                self.write(pool=pool, job=self.JOB, pid=os.getpid())
                self.assertIsNone(self.proof()[0])

    def test_a_short_pool_holder_passes_and_light_still_does_not(self):
        self.write(pool="short", job=self.JOB, pid=os.getpid())
        got, hl = self.proof()
        self.assertIn(self.JOB, got or "")
        self.assertEqual(set(hl.BITC_POOLS), {"heavy", "gate", "bench", "short"})
        self.write(pool="light", job=self.JOB, pid=os.getpid())
        self.assertIsNone(self.proof()[0])

    def test_pool_slot_and_hold_variables_are_never_trusted(self):
        self.write(pool="light", job=self.JOB, pid=os.getpid())
        self.assertIsNone(self.proof(BITC_POOL="heavy", BITC_SLOT="heavy.1", BITC_HOLD="heavy:1")[0])

    def test_bitc_missing_fails(self):
        self.write(job=self.JOB, pid=os.getpid())
        self.assertIsNone(self.proof(BITC=str(self.dir / "nope"))[0])

    def test_with_the_test_switch_on_bitc_is_not_searched_on_PATH(self):
        self.write(job=self.JOB, pid=os.getpid())
        self.assertIsNone(self.proof(BITC=None, PATH=f"{self.dir}:/usr/bin:/bin")[0])

    def test_with_the_test_switch_on_BITC_DIR_reaches_bitc(self):
        self.write(job=self.JOB, pid=os.getpid())
        rec = self.dir / "rec"
        self.assertTrue(self.proof(FAKE_REC=str(rec), BITC_DIR="/scratch/state")[0])
        self.assertIn(f"['--state-dir', '/scratch/state', '--config', '{self.config}', 'status'", rec.read_text())

    def test_the_argv_the_proof_builds_has_the_global_flags_before_status(self):
        # The stub exits 64 (bitc's usage error) on any other shape, as bitc does.
        self.write(job=self.JOB, pid=os.getpid())
        rec = self.dir / "rec"
        self.assertTrue(self.proof(FAKE_REC=str(rec), BITC_CONFIG=str(self.dir / "bitc.toml"))[0])
        argv = eval(rec.read_text().splitlines()[0])[0]
        self.assertEqual([argv[0], argv[2], argv[-2], argv[-1]], ["--state-dir", "--config", "status", "--json"])

    REAL = pathlib.Path.home() / ".local" / "bin" / "bitc"

    @unittest.skipUnless(os.access(REAL, os.X_OK), "bitc is not installed at ~/.local/bin/bitc")
    def test_the_argv_the_proof_builds_is_accepted_by_the_real_bitc(self):
        # Read-only: `status --json` only. A stub can accept an order the real binary rejects (exit 64).
        hl = load()
        h = pathlib.Path(hl.home())
        config = h / ".config" / "bitc" / "bitc.toml"
        if not config.is_file():
            self.skipTest("no ~/.config/bitc/bitc.toml (bitc's host file) on this machine")
        argv = hl.bitc_argv(str(h / ".local" / "bin" / "bitc"), str(h / ".local" / "state" / "bitc"), str(config))
        r = subprocess.run(argv, capture_output=True, text=True, timeout=30, stdin=subprocess.DEVNULL)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("pools", __import__("json").loads(r.stdout))

    def test_a_usage_error_or_state_dir_refusal_exit_is_a_refusal(self):
        self.write(job=self.JOB, pid=os.getpid())
        for rc in ("64", "78"):
            with self.subTest(rc):
                self.assertIsNone(self.proof(FAKE_RC=rc)[0])

    def test_the_argv_always_has_the_canonical_config_of_the_home(self):
        self.write(job=self.JOB, pid=os.getpid())
        rec = self.dir / "rec"
        self.assertTrue(self.proof(FAKE_REC=str(rec))[0])
        self.assertIn(f"'--config', '{self.config}', 'status', '--json'", rec.read_text())

    def test_an_absent_config_refuses_the_hold_and_says_why(self):
        self.write(job=self.JOB, pid=os.getpid())
        self.config.unlink()
        rec = self.dir / "rec"
        got, hl = self.proof(FAKE_REC=str(rec))
        self.assertIsNone(got)
        self.assertFalse(rec.exists())   # decided before bitc runs
        text = hl.refusal("t", "t")
        self.assertIn(f"{self.config}", text)
        self.assertIn("host file", text)

    def test_the_outer_environments_bitc_variables_do_not_leak_into_these_tests(self):
        # The gate runs the suite inside a bitc job, which exports BITC_DIR, BITC_CONFIG and BITC_JOB.
        self.write(job=self.JOB, pid=os.getpid())
        rec = self.dir / "rec"
        with mock.patch.dict(os.environ, {"BITC_DIR": "/outer/state", "BITC_CONFIG": "/outer/bitc.toml"}):
            self.assertTrue(self.proof(FAKE_REC=str(rec))[0])
        self.assertNotIn("/outer", rec.read_text())

    def test_with_the_test_switch_on_BITC_CONFIG_reaches_bitc(self):
        self.write(job=self.JOB, pid=os.getpid())
        rec = self.dir / "rec"
        self.assertTrue(self.proof(FAKE_REC=str(rec), BITC_CONFIG="/scratch/bitc.toml")[0])
        self.assertIn("'--config', '/scratch/bitc.toml', 'status'", rec.read_text())

    def test_a_deeply_nested_status_is_a_refusal_not_a_traceback(self):
        self.status.write_text("[" * 200000)
        got, hl = self.proof()
        self.assertIsNone(got)
        self.assertIn("bitc", hl.refusal("t", "t"))

    def test_a_light_pool_without_a_size_does_not_hide_a_heavy_hold(self):
        import json
        self.status.write_text(json.dumps({"pools": [
            {"name": "light", "holders": []},
            {"name": "heavy", "slots": 3, "holders": [{"job": self.JOB, "slot": 1, "pid": os.getpid()}]}]}))
        self.assertTrue(self.proof()[0])

    def test_a_slot_outside_the_pools_size_fails(self):
        for slot in (0, 4, 99, "1", True, None):
            with self.subTest(slot=slot):
                self.write(job=self.JOB, pid=os.getpid(), slot=slot)
                self.assertIsNone(self.proof()[0])

    def test_a_pool_without_a_real_size_fails(self):
        for slots in ("3", None, 0, True):
            with self.subTest(slots=slots):
                self.write(job=self.JOB, pid=os.getpid(), slots=slots)
                self.assertIsNone(self.proof()[0])

    def test_the_parent_chain_is_read_with_one_ps_call(self):
        r = self.child("real = m.subprocess.run; calls = []\n"
                       "m.subprocess.run = lambda *a, **k: calls.append(a) or real(*a, **k)\n"
                       "print(json.dumps([m.ancestors(), len(calls)]))")
        self.assertEqual(r.returncode, 0, r.stderr)
        import json
        chain, calls = json.loads(r.stdout)
        self.assertIn(os.getpid(), chain)   # this test process: the child's parent, pid > 1 anywhere
        self.assertEqual(calls, 1)

    def test_a_refusal_names_the_bitc_reason_when_BITC_JOB_was_set(self):
        self.write(job=self.JOB, pid=os.getpid())
        got, hl = self.proof(BITC=str(self.dir / "nope"))
        self.assertIsNone(got)
        self.assertIn("bitc", hl.refusal("t", "t").split("run it as")[0])

    def test_a_failing_bitc_fails_even_with_a_matching_holder_on_stdout(self):
        self.write(job=self.JOB, pid=os.getpid())
        self.assertIsNone(self.proof(FAKE_RC="1")[0])

    def test_unparsable_or_oddly_shaped_status_fails(self):
        for text in ("not json", "[]", "{}", '{"pools": 3}', '{"pools": [3]}',
                     '{"pools": [{"name": "heavy", "holders": [{"job": "c7c68d84", "pid": "abc"}]}]}',
                     '{"pools": [{"name": "heavy", "holders": [{"job": "c7c68d84", "pid": true}]}]}'):
            with self.subTest(text):
                self.status.write_text(text)
                self.assertIsNone(self.proof()[0])

    def test_a_bitc_that_hangs_fails_at_the_timeout(self):
        self.write(job=self.JOB, pid=os.getpid())
        got, _ = self.proof(FAKE_SLEEP="10")
        self.assertIsNone(got)

    def test_no_BITC_JOB_falls_through_to_the_flock_path_and_never_runs_bitc(self):
        self.write(job=self.JOB, pid=os.getpid())
        rec = self.dir / "rec"
        got, _ = self.proof(BITC_JOB=None, FAKE_REC=str(rec))
        self.assertIsNone(got)
        self.assertFalse(rec.exists())

    def test_a_malformed_BITC_JOB_fails(self):
        self.write(job="x y", pid=os.getpid())
        for job in ("", "x y", "../../etc", "a" * 200, "c7c68d84\n"):
            with self.subTest(job):
                self.assertIsNone(self.proof(BITC_JOB=job)[0])

    def test_a_flock_hold_still_passes_with_no_bitc_at_all(self):
        fd = os.open(self.lock, os.O_RDWR)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            got, _ = self.proof(BITC=str(self.dir / "nope"), BITC_JOB=None)
            self.assertIn("descriptor", got or "")
        finally:
            os.close(fd)

    def test_a_flock_hold_still_passes_when_the_bitc_check_fails(self):
        fd = os.open(self.lock, os.O_RDWR)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            self.status.write_text("garbage")
            got, _ = self.proof()
            self.assertIn("descriptor", got or "")
        finally:
            os.close(fd)

    def test_the_cli_passes_on_a_bitc_hold(self):
        self.write(job=self.JOB, pid=os.getpid())   # the CLI's parent is this test process
        r = subprocess.run([sys.executable, str(ROOT / "tools" / "heavy_lock.py")], capture_output=True, text=True,
                           env=env(self.lock, BITC=str(self.stub), FAKE_STATUS=str(self.status), BITC_JOB=self.JOB,
                                    BITC_CONFIG=str(self.config)))
        self.assertEqual(r.returncode, 0, r.stderr)


class BitcProduction(HomeCase):
    """The test switch is OFF: the bitc binary is only <home>/.local/bin/bitc (home from the password
    database), run with an explicit --state-dir and a scrubbed environment. BITC, PATH and BITC_DIR
    from the caller change nothing."""

    JOB = "deadbeef"

    def setUp(self):
        # The proof refuses a group- or other-writable path, so the caller's umask must not set the modes.
        self.addCleanup(os.umask, os.umask(0o022))
        super().setUp()
        self.state.mkdir(parents=True)   # the default crew state dir exists: the guard is in force
        self.bin = self.home / ".local" / "bin"
        self.bin.mkdir(parents=True)
        self.rec = self.home / "rec"
        self.body = ("#!/bin/sh\n"
                     f"echo \"$0|$*|$(env | sort | tr '\\n' ' ')\" >> {self.rec}\n"
                     "printf '{\"pools\":[{\"name\":\"heavy\",\"slots\":3,\"holders\":"
                     "[{\"job\":\"%s\",\"slot\":1,\"pid\":%d}]}]}\\n' deadbeef $PPID\n")
        self.config()   # bitc's host file exists unless a test removes it

    def sha(self, text=None):
        import hashlib
        return hashlib.sha256((self.body if text is None else text).encode()).hexdigest()

    def record(self, text):
        """install.sh's record of the installed binary's sha256."""
        d = self.home / ".local" / "share" / "crewkit"
        d.mkdir(parents=True, exist_ok=True)
        (d / "bitc.sha256").write_text(text)
        (d / "bitc.sha256").chmod(0o644)


    def stub(self, path=None, record=True):
        path = pathlib.Path(path or self.bin / "bitc")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(self.body)
        path.chmod(0o755)
        if record:
            self.record(self.sha() + "\n")
        return path

    def check(self, **extra):
        return self.proof(BITC_JOB=self.JOB, **extra)

    def config(self, mode=0o644):
        d = self.home / ".config" / "bitc"
        d.mkdir(parents=True, exist_ok=True)
        (d / "bitc.toml").write_text("")
        (d / "bitc.toml").chmod(mode)

    def argv(self):
        return self.rec.read_text().splitlines()[0].split("|")[1]

    def test_a_missing_config_refuses_the_hold_before_bitc_runs_and_says_why(self):
        # Without bitc's host file bitc 0.1.4 reports no pools (or exits 78 with --config): no hold can exist.
        self.stub()
        (self.home / ".config" / "bitc" / "bitc.toml").unlink()
        self.assertIsNone(self.check())
        self.assertFalse(self.rec.exists())
        self.assertIn(f"{self.home}/.config/bitc/bitc.toml", self.why)
        self.assertIn("host file", self.why)

    def test_an_existing_config_is_passed(self):
        self.stub()
        self.config()
        self.assertTrue(self.check())
        self.assertEqual(self.argv(), f"--state-dir {self.home}/.local/state/bitc --config "
                                      f"{self.home}/.config/bitc/bitc.toml status --json")

    def test_an_unsafe_config_is_a_refusal_not_a_config_left_out(self):
        # Real bitc reads this same path and refuses an unsafe file itself; the proof refuses too.
        self.stub()
        for mode in (0o666, 0o664, 0o646):
            with self.subTest(oct(mode)):
                self.config(mode)
                self.assertIsNone(self.check())
                self.assertIn("bitc.toml is not yours", self.why)
        self.assertFalse(self.rec.exists())

    def test_a_symlinked_config_is_a_refusal(self):
        self.stub()
        self.config()
        cfg = self.home / ".config" / "bitc" / "bitc.toml"
        cfg.rename(cfg.with_name("real.toml"))
        cfg.symlink_to(cfg.with_name("real.toml"))
        self.assertIsNone(self.check())
        self.assertFalse(self.rec.exists())

    def test_a_config_owned_by_someone_else_is_a_refusal(self):
        self.stub()
        self.config()
        real = os.lstat
        cfg = str(self.home / ".config" / "bitc" / "bitc.toml")

        def foreign(path, *a, **k):
            st = real(path, *a, **k)
            if str(path) == cfg:
                return os.stat_result((st.st_mode, st.st_ino, st.st_dev, st.st_nlink, st.st_uid + 1, st.st_gid,
                                       st.st_size, st.st_atime, st.st_mtime, st.st_ctime))
            return st
        with mock.patch("os.lstat", side_effect=foreign):
            self.assertIsNone(self.check())
        self.assertFalse(self.rec.exists())

    def test_BITC_CONFIG_is_never_honoured_without_the_test_switch(self):
        self.stub()
        self.config()
        other = self.home / "other.toml"
        other.write_text("")
        self.assertTrue(self.check(BITC_CONFIG=str(other)))
        self.assertNotIn("other.toml", self.argv())
        self.assertIn(f"--config {self.home}/.config/bitc/bitc.toml", self.argv())

    def test_an_unreadable_parent_chain_is_a_refusal(self):
        self.stub()
        self.assertIsNone(self.proof(attrs={"ancestors": lambda: None}, BITC_JOB=self.JOB))
        self.assertIsNone(self.proof(attrs={"ancestors": lambda: []}, BITC_JOB=self.JOB))

    def test_a_binary_that_cannot_be_opened_is_a_refusal(self):
        # An executable script is unreadable-and-runnable only on paper (the kernel needs to read it),
        # so make the open itself fail for the binary, as a race or a device error would.
        self.stub()
        real = os.open

        def refuse(path, *a, **k):
            if str(path).endswith("/bin/bitc"):
                raise OSError(13, "Permission denied")
            return real(path, *a, **k)
        with mock.patch("os.open", side_effect=refuse):
            self.assertIsNone(self.check())
        self.assertFalse(self.rec.exists())
        self.assertIn("can't be opened", self.why)

    def test_a_read_error_while_hashing_is_a_refusal(self):
        class Broken:
            @staticmethod
            def sha256(data):
                raise OSError(5, "I/O error")
        self.stub()
        self.assertIsNone(self.proof(attrs={"hashlib": Broken}, BITC_JOB=self.JOB))
        self.assertFalse(self.rec.exists())

    def test_a_record_that_cannot_be_read_is_a_refusal(self):
        self.stub()
        (self.home / ".local" / "share" / "crewkit" / "bitc.sha256").chmod(0o200)
        self.assertIsNone(self.check())
        self.assertFalse(self.rec.exists())

    def test_an_unsafe_binary_says_which_path_and_why(self):
        self.stub().chmod(0o775)
        self.assertIsNone(self.check())
        self.assertIn(f"{self.bin}/bitc is not yours", self.why)
        self.assertIn("writable", self.why)

    def pinned_version(self):
        text = (ROOT / "pins" / "bitc.env").read_text(encoding="ascii")
        return re.search(r"^BITC_TAG=v(\S+)$", text, re.M).group(1)

    def assert_pin_advice(self, version):
        """The reason for a record that can't vouch for the binary: it names the pin, says
        the installed one was not run and how to see it, and that install.sh refuses a downgrade."""
        why = self.hl.BITC_WHY
        for part in (version, "not run", "~/.local/bin/bitc version", "install.sh", "refuses a downgrade",
                     "--allow-downgrade"):
            self.assertIn(part, why)
        self.assertNotIn("\n", why)
        self.assertIn(why, self.why)

    def test_a_mismatching_record_names_the_record_and_the_pinned_version(self):
        self.stub(record=False)
        self.record(self.sha("other") + "\n")
        self.assertIsNone(self.check())
        self.assertIn("does not match", self.why)
        self.assert_pin_advice(self.pinned_version())

    def test_a_binary_that_fails_its_hash_check_is_never_run(self):
        marker = self.home / "marker"
        self.body = f"#!/bin/sh\n: > {marker}\n"
        self.stub(record=False)
        for text in (None, "zz\n", self.sha("other") + "\n"):
            with self.subTest(record=text):
                if text is not None:
                    self.record(text)
                self.assertIsNone(self.check())
                self.assertFalse(marker.exists())
                self.assert_pin_advice(self.pinned_version())

    def check_in_tree(self, pin):
        """check() run by a copy of heavy_lock.py in a scratch tree whose pins/bitc.env holds PIN
        (None: no such file)."""
        tree = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tree, True)
        (tree / "tools").mkdir()
        (tree / "pins").mkdir()
        shutil.copy(ROOT / "tools" / "heavy_lock.py", tree / "tools" / "heavy_lock.py")
        if pin is not None:
            (tree / "pins" / "bitc.env").write_text(pin, encoding="utf-8")
        with mock.patch.object(sys.modules[__name__], "ROOT", tree):   # load() reads ROOT
            return self.check()

    def test_the_pinned_version_is_read_from_this_trees_pin_file_and_never_executed(self):
        self.stub(record=False)
        marker = self.home / "executed"
        self.assertIsNone(self.check_in_tree(f"touch {marker}\nX=$(touch {marker})\nBITC_TAG=v9.8.7-ev.1\n"))
        self.assert_pin_advice("9.8.7-ev.1")
        self.assertFalse(marker.exists())

    def test_an_unreadable_or_malformed_pin_reads_as_unknown(self):
        self.stub(record=False)
        for pin in (None, "", "BITC_URL=x\n", "BITC_TAG=TODO\n", "BITC_TAG=v1.2\n", "BITC_TAG=v1.2.3;x\n",
                    "BITC_TAG=v1.2.3-\u00e9\n", "BITC_TAG=v\u0661.2.3\n"):
            with self.subTest(pin=pin):
                self.assertIsNone(self.check_in_tree(pin))
                self.assert_pin_advice("unknown")

    def test_the_canonical_binary_is_used_with_an_explicit_state_dir_and_a_scrubbed_env(self):
        self.stub()
        self.config()
        self.assertTrue(self.check(BITC_DIR=str(self.home / ".local" / "state" / "bitc")))
        line = self.rec.read_text()
        self.assertIn(f"|--state-dir {self.home}/.local/state/bitc --config {self.home}/.config/bitc/bitc.toml status --json|", line)
        for var in ("BITC_DIR=", "BITC_CONFIG=", "BITC_JOB=", "BITC=", "FAKE_"):
            self.assertNotIn(var, line.split("|", 2)[2].replace("PATH=", ""))
        self.assertIn("HOME=" + str(self.home), line)
        self.assertIn("LC_ALL=C", line)

    def test_a_BITC_stub_is_never_run(self):
        other = self.stub(self.home / "elsewhere" / "bitc")
        self.assertIsNone(self.check(BITC=str(other)))
        self.assertFalse(self.rec.exists())

    def test_a_BITC_stub_is_never_run_even_with_the_test_flag_but_no_lock_override(self):
        other = self.stub(self.home / "elsewhere" / "bitc")
        self.assertIsNone(self.check(BITC=str(other), CREWKIT_HEAVY_LOCK_TEST="1"))
        self.assertFalse(self.rec.exists())

    def test_a_stub_first_on_PATH_is_never_run(self):
        self.stub(self.home / "evil" / "bitc")
        self.assertIsNone(self.check(PATH=f"{self.home}/evil:/usr/bin:/bin"))
        self.assertFalse(self.rec.exists())

    def test_a_scratch_BITC_DIR_is_refused_and_never_reaches_bitc(self):
        self.stub()
        scratch = self.home / "scratch"
        scratch.mkdir(mode=0o700)
        self.assertIsNone(self.check(BITC_DIR=str(scratch)))
        self.assertFalse(self.rec.exists())

    def test_BITC_DIR_set_to_the_canonical_dir_passes(self):
        self.stub()
        self.assertTrue(self.check(BITC_DIR=str(self.home / ".local" / "state" / "bitc")))

    def test_a_symlinked_binary_is_refused(self):
        real = self.stub(self.home / "real" / "bitc")
        (self.bin / "bitc").symlink_to(real)
        self.assertIsNone(self.check())
        self.assertFalse(self.rec.exists())

    def test_a_group_or_other_writable_binary_is_refused(self):
        for mode in (0o775, 0o757, 0o777):
            with self.subTest(oct(mode)):
                self.stub().chmod(mode)
                self.assertIsNone(self.check())
        self.assertFalse(self.rec.exists())

    def test_a_group_or_other_writable_directory_or_parent_is_refused(self):
        self.stub()
        for d in (self.bin, self.bin.parent):
            for mode in (0o775, 0o757):
                with self.subTest(str(d), mode=oct(mode)):
                    d.chmod(mode)
                    try:
                        self.assertIsNone(self.check())
                    finally:
                        d.chmod(0o755)
        self.assertFalse(self.rec.exists())

    def test_a_binary_owned_by_someone_else_is_refused(self):
        self.stub()
        with mock.patch("os.getuid", return_value=os.getuid() + 1):
            self.assertIsNone(self.check())
        self.assertFalse(self.rec.exists())

    def test_a_binary_replaced_after_install_is_refused(self):
        path = self.stub()
        path.write_text(self.body + "# replaced\n")   # same path, owner and mode; other bytes
        self.assertIsNone(self.check())
        self.assertFalse(self.rec.exists())

    def test_a_record_that_matches_passes_in_either_case(self):
        self.stub(record=False)
        for text in (self.sha(), self.sha() + "\n", self.sha().upper() + "\n"):
            with self.subTest(text):
                self.record(text)
                self.assertTrue(self.check())

    def test_a_missing_record_is_a_refusal_that_names_the_pinned_version(self):
        self.stub(record=False)
        self.assertIsNone(self.check())
        self.assertFalse(self.rec.exists())
        self.assert_pin_advice(self.pinned_version())

    def test_a_mismatching_record_is_a_refusal(self):
        self.stub(record=False)
        self.record(self.sha("something else") + "\n")
        self.assertIsNone(self.check())
        self.assertFalse(self.rec.exists())
        self.assert_pin_advice(self.pinned_version())

    def test_a_malformed_record_is_a_refusal(self):
        self.stub(record=False)
        for text in ("", "\n", "zz", self.sha()[:63], self.sha() + "0", self.sha() + "\n" + self.sha() + "\n",
                     self.sha() + " bitc\n", "0x" + self.sha()[2:]):
            with self.subTest(text):
                self.record(text)
                self.assertIsNone(self.check())
                self.assert_pin_advice(self.pinned_version())
        self.assertFalse(self.rec.exists())

    def test_a_record_writable_by_others_or_a_link_is_refused(self):
        self.stub()
        rec = self.home / ".local" / "share" / "crewkit" / "bitc.sha256"
        rec.chmod(0o666)
        self.assertIsNone(self.check())
        rec.chmod(0o644)
        real = rec.with_name("real")
        rec.rename(real)
        rec.symlink_to(real)
        self.assertIsNone(self.check())

    def test_a_missing_binary_is_a_refusal(self):
        self.assertIsNone(self.check())

    def test_the_outer_environments_bitc_variables_never_leak_into_the_proof(self):
        # The gate runs these tests inside a bitc job, which exports BITC_JOB, BITC_DIR and friends.
        self.stub()
        outer = {"BITC_JOB": "cafe0001", "BITC_POOL": "heavy", "BITC_SLOT": "heavy.1", "BITC_HOLD": "x:y"}
        with mock.patch.dict(os.environ, outer):
            self.assertIsNone(self.proof())
        self.assertFalse(self.rec.exists())

    def test_no_BITC_JOB_never_runs_bitc(self):
        self.stub()
        self.assertIsNone(self.proof())
        self.assertFalse(self.rec.exists())


class BitcProductionUmask(unittest.TestCase):
    """The proof refuses a group- or other-writable ~/.local/bin, so BitcProduction's fixture must set
    its own modes: the same tests pass whatever umask the session that runs them has."""

    def test_BitcProduction_passes_under_any_umask_and_puts_it_back(self):
        for umask in (0o002, 0o000, 0o077):
            with self.subTest(oct(umask)):
                old = os.umask(umask)
                try:
                    got = unittest.TestResult()
                    unittest.defaultTestLoader.loadTestsFromTestCase(BitcProduction).run(got)
                finally:
                    left = os.umask(old)
                self.assertGreater(got.testsRun, 0)
                self.assertEqual([str(t) for t, _ in got.failures + got.errors], [])
                self.assertEqual(oct(left), oct(umask))


class BitcHostGuard(HomeCase):
    """Where bitc keeps slots for this user (~/.local/state/bitc or ~/.config/bitc/bitc.toml exists, by
    lexists, ~ from the password database) the check applies even with no crew state dir; no environment
    variable switches it off; a bitc job whose check fails is refused with the reason, not "unguarded"."""

    JOB = "deadbeef"
    BODY = ("#!/bin/sh\n"
            "printf '{\"pools\":[{\"name\":\"heavy\",\"slots\":3,\"holders\":"
            "[{\"job\":\"%s\",\"slot\":1,\"pid\":%d}]}]}\\n' deadbeef $PPID\n")

    def setUp(self):
        self.addCleanup(os.umask, os.umask(0o022))   # the proof refuses group- or other-writable paths
        super().setUp()
        self.bitc_state = self.home / ".local" / "state" / "bitc"
        self.host_file = self.home / ".config" / "bitc" / "bitc.toml"

    def with_state(self):
        self.bitc_state.mkdir(parents=True)

    def with_host_file(self):
        self.host_file.parent.mkdir(parents=True)
        self.host_file.write_text("")
        self.host_file.chmod(0o644)

    def stub_bitc(self, record=True):
        import hashlib
        binary = self.home / ".local" / "bin" / "bitc"
        binary.parent.mkdir(parents=True, exist_ok=True)
        binary.write_text(self.BODY)
        binary.chmod(0o755)
        if record:
            rec = self.home / ".local" / "share" / "crewkit" / "bitc.sha256"
            rec.parent.mkdir(parents=True, exist_ok=True)
            rec.write_text(hashlib.sha256(self.BODY.encode()).hexdigest() + "\n")
            rec.chmod(0o644)

    def assert_refused(self, got):
        self.assertIsNone(got)
        self.assertIn("heavyq.sh", self.why)
        self.assertIn(str(self.state / "heavy.lock"), self.why)

    # ---- A1: where the check applies ----

    def test_only_bitcs_state_dir_enforces_the_check(self):
        self.with_state()
        self.assert_refused(self.proof())

    def test_only_bitcs_host_file_enforces_the_check(self):
        self.with_host_file()
        self.assert_refused(self.proof())

    def test_both_enforce_the_check(self):
        self.with_state()
        self.with_host_file()
        self.assert_refused(self.proof())

    def test_neither_is_still_unguarded(self):   # passes on the old code too: the unchanged rule, kept as its pin
        self.assertEqual(self.proof(), "no crew state dir: unguarded")

    def test_anything_that_exists_at_either_path_counts_even_a_dangling_link(self):
        for what in ("state file", "state dangling link", "host dangling link", "state link to a directory"):
            with self.subTest(what):
                shutil.rmtree(self.home, ignore_errors=True)
                self.home.mkdir()
                if what == "state file":
                    self.bitc_state.parent.mkdir(parents=True)
                    self.bitc_state.write_text("")
                elif what == "state dangling link":
                    self.bitc_state.parent.mkdir(parents=True)
                    os.symlink(self.home / "nowhere", self.bitc_state)
                elif what == "host dangling link":
                    self.host_file.parent.mkdir(parents=True)
                    os.symlink(self.home / "nowhere", self.host_file)
                else:
                    (self.home / "real").mkdir()
                    self.bitc_state.parent.mkdir(parents=True)
                    os.symlink(self.home / "real", self.bitc_state)
                self.assert_refused(self.proof())

    def test_the_bitc_paths_come_from_the_password_database_not_HOME(self):
        decoy = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, decoy, True)
        (decoy / ".local" / "state" / "bitc").mkdir(parents=True)
        self.assertEqual(self.proof(HOME=str(decoy)), "no crew state dir: unguarded")   # the decoy home is not the user's
        self.with_state()
        self.assert_refused(self.proof(HOME=str(decoy)))

    def test_a_valid_flock_hold_still_passes_there(self):   # passes on the old code too: kept as the "still passes" pin
        self.with_state()
        self.hold(self.state / "heavy.lock", fcntl.LOCK_EX)
        self.assertIn("descriptor", self.proof())

    def test_a_valid_bitc_hold_still_passes_there(self):   # passes on the old code too: kept as the "still passes" pin
        self.with_host_file()
        self.stub_bitc()
        self.assertIn(self.JOB, self.proof(BITC_JOB=self.JOB) or "")

    # ---- A2: a bitc job whose check fails, with none of the dirs ----

    def test_a_failed_bitc_check_with_none_of_the_dirs_is_a_refusal_with_the_reason(self):
        def reset():
            shutil.rmtree(self.home / ".local", ignore_errors=True)
            shutil.rmtree(self.home / ".config", ignore_errors=True)
        cases = {
            "no binary": (lambda: None, self.JOB),
            "no record": (lambda: self.stub_bitc(record=False), self.JOB),
            "a record that does not match": (lambda: (self.stub_bitc(record=False), self.write_record("0" * 64)), self.JOB),
            "no host file": (lambda: self.stub_bitc(), self.JOB),
            "a job id that is not one": (lambda: self.stub_bitc(), "not a job"),
            "an empty job id": (lambda: self.stub_bitc(), ""),
        }
        for name, (setup, job) in cases.items():
            with self.subTest(name):
                reset()
                setup()
                self.assertIsNone(self.proof(BITC_JOB=job))
                self.assertIn("; bitc: ", self.why)
                self.assertIn("heavyq.sh", self.why)
        self.assertFalse(self.host_file.exists())   # the cases really had none of the dirs

    def write_record(self, text):
        rec = self.home / ".local" / "share" / "crewkit" / "bitc.sha256"
        rec.parent.mkdir(parents=True, exist_ok=True)
        rec.write_text(text + "\n")
        rec.chmod(0o644)

    def test_a_bitc_job_with_no_password_entry_is_a_refusal_with_the_reason(self):
        hl = load()
        with mock.patch.dict(os.environ, {"HOME": str(self.home), "BITC_JOB": self.JOB}, clear=True), \
                mock.patch("pwd.getpwuid", side_effect=KeyError("getpwuid(): uid not found")):
            self.assertIsNone(hl.proof())
            text = hl.refusal("t", "t")
        self.assertIn("; bitc: no home directory", text)
        self.assertIn("heavyq.sh", text)

    def test_with_none_of_the_three_and_no_bitc_job_it_is_unguarded_with_the_same_string(self):
        # passes on the old code too: kept as the unchanged rule
        self.assertEqual(self.proof(), "no crew state dir: unguarded")
        self.stub_bitc()   # a binary alone is no reason to enforce
        self.assertEqual(self.proof(), "no crew state dir: unguarded")

    # ---- A4: no environment variable switches it off ----

    SWITCHES = {"BITC_DIR": "/nonexistent/state", "BITC_CONFIG": "/nonexistent/bitc.toml", "BITC": "/nonexistent/bitc",
                "HOME": "/nonexistent", "XDG_STATE_HOME": "/nonexistent", "XDG_CONFIG_HOME": "/nonexistent",
                "CI": "true", "GITHUB_ACTIONS": "true"}

    def every_switch_changes_nothing(self):
        scratch = self.home / "scratch.lock"
        scratch.touch()
        extras = dict(self.SWITCHES, CREWKIT_HEAVY_LOCK=str(scratch))   # the lock override needs its test flag
        for name, value in extras.items():
            for given in (value, ""):
                with self.subTest(name, value=given):
                    self.assert_refused(self.proof(**{name: given}))
        with self.subTest("the test flag alone"):
            self.assert_refused(self.proof(CREWKIT_HEAVY_LOCK_TEST="1"))

    def test_no_variable_switches_the_check_off_where_only_bitcs_state_exists(self):
        self.with_state()
        self.every_switch_changes_nothing()

    def test_no_variable_switches_the_check_off_where_only_bitcs_host_file_exists(self):
        self.with_host_file()
        self.every_switch_changes_nothing()

    def test_no_variable_turns_the_check_on_where_none_of_the_three_exists(self):
        # passes on the old code too: kept, so the variables stay inert in both directions
        other = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, other, True)
        (other / ".local" / "state" / "bitc").mkdir(parents=True)
        (other / ".config" / "bitc").mkdir(parents=True)
        (other / ".config" / "bitc" / "bitc.toml").write_text("")
        for name, value in (("BITC_DIR", other / ".local" / "state" / "bitc"),
                            ("BITC_CONFIG", other / ".config" / "bitc" / "bitc.toml"),
                            ("HOME", other), ("XDG_STATE_HOME", other / ".local" / "state"),
                            ("XDG_CONFIG_HOME", other / ".config")):
            with self.subTest(name):
                self.assertEqual(self.proof(**{name: str(value)}), "no crew state dir: unguarded")


HEAVY = ROOT / "tools" / "heavy_lock.py"

# A stand-in runner for `heavy_lock.py --queue`: it is run as `RUNNER run SECS CMD ARGS...`. It logs its
# argv, `start` and `end` lines (with a time and, for start, its pid), sleeps STUB_SLEEP seconds and exits
# STUB_RC. STUB_TERM makes it kill itself with SIGTERM instead; STUB_BG (a file path) makes it leave a
# background child (stdio on /dev/null, so no pipe is held) that keeps whatever descriptors it inherited
# until that file exists (the test creates it; the child gives up after its own 30 s deadline).
# STUB_HOLD (a file path) makes the runner itself run until that file exists (its own 60 s deadline), so a
# test ends a job when it chooses. Before `start` it logs one `fd TAG DEV INO` row for each inherited
# descriptor other than 0-2 (and its own log), so a test can tell which slot it holds and that it holds no other.
STUB_RUNNER = """#!%(py)s
import json, os, signal, sys, time
log = os.open(os.environ["STUB_LOG"], os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
tag = os.environ.get("STUB_TAG", "-")


def note(*words):
    os.write(log, (" ".join(str(w) for w in words) + "\\n").encode())


note("argv", tag, json.dumps(sys.argv[1:]))
for n in range(3, 64):
    if n == log:
        continue
    try:
        st = os.fstat(n)
    except OSError:
        continue
    note("fd", tag, st.st_dev, st.st_ino)
note("start", tag, os.getpid(), time.time())
bg = os.environ.get("STUB_BG")
if bg:
    kid = os.fork()
    if kid == 0:
        null = os.open(os.devnull, os.O_RDWR)
        for n in (0, 1, 2):
            os.dup2(null, n)
        deadline = time.time() + 30
        while not os.path.exists(bg) and time.time() < deadline:
            time.sleep(0.02)
        note("child-end", tag, os.getpid(), time.time())
        os._exit(0)
    note("child", tag, kid)
hold = os.environ.get("STUB_HOLD")
if hold:
    deadline = time.time() + 60
    while not os.path.exists(hold) and time.time() < deadline:
        time.sleep(0.02)
time.sleep(float(os.environ.get("STUB_SLEEP", "0")))
note("end", tag, time.time())
if os.environ.get("STUB_TERM"):
    os.kill(os.getpid(), signal.SIGTERM)
    time.sleep(10)
sys.exit(int(os.environ.get("STUB_RC", "0")))
"""


class HeavyQueue(unittest.TestCase):
    """`heavy_lock.py --queue --runner ABS_RUNNER SECS CMD...`: one heavy job running at a time, the rest
    waiting on one flock slot (heavy.queue, beside the heavy lock); the runner inherits the slot."""

    def setUp(self):
        self.dir = pathlib.Path(tempfile.mkdtemp())
        self.lock = self.dir / "heavy.lock"
        self.lock.touch()
        self.slot = self.dir / "heavy.queue"
        self.log = self.dir / "queue.log"
        self.runner = self.dir / "stub-runner"
        with open(self.runner, "w") as f:
            f.write(STUB_RUNNER % {"py": sys.executable})
        self.runner.chmod(0o755)
        self.procs = []
        self.fds = []
        self.stopped = []   # pids this test stopped with SIGSTOP

    def tearDown(self):
        for pid in self.stopped:   # by recorded pid: let a stopped job go, so it can be ended
            try:
                safe_kill.kill_process(pid, signal.SIGCONT)
            except OSError:
                pass
        mine = set()
        for p in self.procs:
            mine.add(p.pid)
            if p.poll() is None:
                p.kill()
            p.wait()
            p.stdout.close()
            p.stderr.close()
        for kind, ended in (("start", "end"), ("child", "child-end")):   # by recorded pid, never by name
            for r in self.rows():
                if r[0] == kind and int(r[2]) not in mine and self.row(ended, r[1]) is None:
                    try:
                        safe_kill.kill_process(int(r[2]), signal.SIGKILL)
                    except OSError:
                        pass
        for fd in self.fds:
            os.close(fd)

    def argv(self, *rest, runner=True):
        a = [sys.executable, str(HEAVY), "--queue"]
        if runner:
            a += ["--runner", str(self.runner) if runner is True else runner]
        return a + list(rest)

    def job_env(self, **extra):
        e = env(self.lock, STUB_LOG=str(self.log))
        e["CREWKIT_HEAVY_QUEUE"] = str(self.slot)
        e["CREWKIT_HEAVY_QUEUE_POLL"] = "0.05"   # a test may set its own
        e.update(extra)
        return e

    def cli(self, argv, timeout=15, cwd=None, **extra):
        """Run the CLI to the end, or fail the test if it blocks."""
        try:
            return subprocess.run(argv, cwd=cwd or ROOT, capture_output=True, text=True, timeout=timeout,
                                  env=self.job_env(**extra))
        except subprocess.TimeoutExpired:
            self.fail(f"{argv[2:]} blocked for {timeout}s")

    def spawn(self, tag, *rest, **extra):
        """Start a queued job (default: `60 job-TAG`) and return its Popen; STUB_* settings go in `extra`."""
        rest = rest or ("60", "job-" + tag)
        p = subprocess.Popen(self.argv(*rest), cwd=ROOT, env=self.job_env(STUB_TAG=tag, **extra),
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.procs.append(p)
        return p

    def finish(self, p, timeout=20):
        try:
            out, err = p.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            p.kill()
            p.communicate()
            self.fail("a queued job did not finish in time")
        return p.returncode, out, err

    def rows(self):
        try:
            lines = self.log.read_text().splitlines()
        except FileNotFoundError:
            return []
        return [ln.split(" ", 2) if ln.startswith("argv ") else ln.split(" ") for ln in lines]

    def row(self, kind, tag):
        return next((r for r in self.rows() if r[0] == kind and r[1] == tag), None)

    def when(self, kind, tag):
        r = self.row(kind, tag)
        self.assertIsNotNone(r, f"the runner never logged {kind} for {tag}")
        return float(r[-1])

    def wait_row(self, kind, tag, timeout=10):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            r = self.row(kind, tag)
            if r:
                return r
            time.sleep(0.02)
        self.fail(f"the runner never logged {kind} for {tag}")

    def span(self, tag):
        return self.when("start", tag), self.when("end", tag)

    @staticmethod
    def alive(pid):
        try:
            safe_kill.kill_process(pid, 0)   # signal 0: is there such a process
            return True
        except ProcessLookupError:
            return False

    def assert_one_at_a_time(self, tags):
        spans = sorted(self.span(t) for t in tags)
        for (s1, e1), (s2, e2) in zip(spans, spans[1:]):
            self.assertLessEqual(e1, s2, f"jobs overlapped: {spans}")

    def test_two_jobs_started_together_never_overlap(self):
        a = self.spawn("a", STUB_SLEEP="0.5")
        b = self.spawn("b", STUB_SLEEP="0.5")
        self.assertEqual(self.finish(a)[0], 0)
        self.assertEqual(self.finish(b)[0], 0)
        self.assert_one_at_a_time(("a", "b"))

    def test_three_jobs_started_together_run_one_at_a_time(self):
        jobs = [self.spawn(t, STUB_SLEEP="0.4") for t in ("a", "b", "c")]
        for p in jobs:
            self.assertEqual(self.finish(p)[0], 0)
        self.assert_one_at_a_time(("a", "b", "c"))

    def test_the_runner_s_exit_code_is_the_callers(self):
        p = self.spawn("a", STUB_RC="7")
        self.assertEqual(self.finish(p)[0], 7)

    def test_a_runner_killed_by_sigterm_shows_as_a_signal_exit(self):
        p = self.spawn("a", STUB_TERM="1")
        self.assertIn(self.finish(p)[0], (-signal.SIGTERM, 128 + signal.SIGTERM))

    def test_the_runner_gets_run_secs_and_the_command_unchanged(self):
        p = self.spawn("a", "90", "echo", "two words", "--flag", "-n", "")
        self.assertEqual(self.finish(p)[0], 0)
        got = json.loads(self.wait_row("argv", "a")[2])
        self.assertEqual(got, ["run", "90", "echo", "two words", "--flag", "-n", ""])

    def test_a_failed_job_frees_the_slot(self):
        a = self.spawn("a", STUB_SLEEP="0.4", STUB_RC="1")
        self.wait_row("start", "a")
        b = self.spawn("b")
        self.assertEqual(self.finish(a)[0], 1)
        self.assertEqual(self.finish(b)[0], 0)
        self.assertLessEqual(self.when("end", "a"), self.when("start", "b"))

    def test_a_killed_job_frees_the_slot(self):
        a = self.spawn("a", STUB_SLEEP="30")
        pid = int(self.wait_row("start", "a")[2])
        b = self.spawn("b")
        time.sleep(0.5)
        self.assertIsNone(self.row("start", "b"), "the second job ran while the first held the slot")
        killed_at = time.time()
        safe_kill.kill_process(pid, signal.SIGKILL)   # the recorded runner pid, never by name
        self.assertEqual(self.finish(b)[0], 0)
        self.assertGreaterEqual(self.when("start", "b"), killed_at)
        a.wait(timeout=10)

    def test_a_waiting_job_says_so_once_and_an_admitted_job_says_nothing(self):
        a = self.spawn("a")   # nobody holds the slot: admitted at once
        _, _, err_a = self.finish(a)
        self.assertEqual(err_a, "")
        holder = self.hold_slot()   # the test holds the slot itself, so b must wait, however slow its start is
        try:
            b = self.spawn("b")
            seen = self.wait_waiting(b)
        finally:
            os.close(holder)   # release: b is let in
        _, _, err_b = self.finish(b)
        self.assertEqual(seen + err_b, f"heavy_lock: waiting for the heavy slot ({self.slot})\n")

    def hold_slot(self, path=None):
        """The test's own exclusive hold on the slot file (or on another slot's `path`), on its own descriptor."""
        fd = os.open(path or self.slot, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            os.close(fd)
            raise
        return fd

    def wait_waiting(self, p, timeout=15):
        """Read p's stderr (a pipe) until the waiting line is there, or fail at the timeout. Returns what was read."""
        seen = ""
        end = time.monotonic() + timeout
        while "waiting for the heavy slot" not in seen:
            left = end - time.monotonic()
            if left <= 0:
                self.fail(f"no waiting line within {timeout}s; stderr so far: {seen!r}")
            if select.select([p.stderr], [], [], min(left, 0.2))[0]:
                chunk = os.read(p.stderr.fileno(), 4096)
                if not chunk:
                    self.fail(f"stderr closed with no waiting line; stderr so far: {seen!r}")
                seen += chunk.decode()
        return seen

    def test_ctrl_c_while_waiting_exits_130_with_one_line_and_no_traceback(self):
        holder = self.hold_slot()
        errfile = self.dir / "err.txt"
        p = None
        try:
            with open(errfile, "w") as ef:
                p = subprocess.Popen(self.argv("60", "job-e"), cwd=ROOT, env=self.job_env(STUB_TAG="e"),
                                     stdout=subprocess.DEVNULL, stderr=ef,
                                     preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))   # a caller may ignore it
            end = time.monotonic() + 15
            while "waiting for the heavy slot" not in errfile.read_text():
                self.assertLess(time.monotonic(), end, "no waiting line within 15s")
                time.sleep(0.02)
            safe_kill.kill_process(p.pid, signal.SIGINT)   # the child by its own pid
            rc = p.wait(timeout=15)
            text = errfile.read_text()
            self.assertEqual(rc, 130, text)
            self.assertNotIn("Traceback", text)
            lines = text.splitlines()
            self.assertEqual(len(lines), 2, text)   # the waiting line, then exactly one line about the interrupt
            self.assertTrue(lines[1].startswith("heavy_lock: "), text)
            self.assertFalse(self.log.exists(), "the runner ran")
        finally:
            os.close(holder)
            if p is not None and p.poll() is None:
                p.kill()   # by the recorded Popen, never by name
                p.wait()

    def test_ctrl_c_as_the_waiting_line_is_written_exits_130_with_one_line(self):
        """A SIGINT that lands during the print of the waiting line must not escape queue_main."""
        class Writer:
            def __init__(self):
                self.before = []
                self.after = []
                self.raised = False

            def write(self, s):
                if not self.raised and "waiting for the heavy slot" in s:
                    self.raised = True
                    self.before.append(s)
                    raise KeyboardInterrupt
                (self.after if self.raised else self.before).append(s)
                return len(s)

            def flush(self):
                pass

        hl = load()
        w = Writer()
        holder = self.hold_slot()   # the queue's non-blocking flock fails
        try:
            with mock.patch.dict(os.environ, self.job_env(), clear=True), mock.patch("sys.stderr", w):
                try:
                    rc = hl.queue_main(["--runner", str(self.runner), "60", "job-w"])
                except KeyboardInterrupt:
                    self.fail("KeyboardInterrupt escaped queue_main")
        finally:
            os.close(holder)
        self.assertTrue(w.raised, "the waiting line was never written")
        text = "".join(w.after)
        self.assertEqual(rc, 130, text)
        self.assertTrue(text.startswith("heavy_lock: "), text)
        self.assertEqual(len(text.splitlines()), 1, text)
        self.assertTrue(text.endswith("\n"), text)
        self.assertFalse(self.log.exists(), "the runner ran")
        self.assert_nothing_left()   # no ticket and no temporary file after the interrupt

    def refused(self, r, code=75):
        self.assertEqual(r.returncode, code, r.stderr)
        self.assertTrue(r.stderr.startswith("heavy_lock: "), r.stderr)
        self.assertFalse(self.log.exists(), "the runner ran")

    def test_a_slot_that_is_a_link_a_directory_or_a_fifo_is_refused_without_blocking(self):
        def link(slot):
            (slot.parent / "real").touch()
            os.symlink(slot.parent / "real", slot)
        for kind, make in (("symlink", link), ("directory", pathlib.Path.mkdir), ("fifo", os.mkfifo)):
            with self.subTest(kind):
                d = pathlib.Path(tempfile.mkdtemp())
                make(d / "heavy.queue")
                self.refused(self.cli(self.argv("60", "job"), timeout=10, CREWKIT_HEAVY_QUEUE=str(d / "heavy.queue")))

    def test_a_fifo_slot_with_a_reader_is_refused_as_not_a_regular_file(self):
        """With a reader, a non-blocking write open of a fifo succeeds, so only the file-type check refuses it."""
        slot = self.dir / "heavy.queue"
        os.mkfifo(slot)
        reader = os.open(slot, os.O_RDONLY | os.O_NONBLOCK)
        self.addCleanup(os.close, reader)
        r = self.cli(self.argv("60", "job"), timeout=10, CREWKIT_HEAVY_QUEUE=str(slot))
        self.refused(r)
        self.assertIn("not a regular file", r.stderr)

    def test_a_slot_that_cannot_be_opened_or_made_is_refused(self):
        (self.dir / "afile").touch()   # the slot's directory would have to be made inside a regular file
        self.refused(self.cli(self.argv("60", "job"), CREWKIT_HEAVY_QUEUE=str(self.dir / "afile" / "heavy.queue")))

    def test_the_slot_file_is_made_when_missing_in_an_existing_directory(self):
        self.assertFalse(self.slot.exists())
        p = self.spawn("a")
        self.assertEqual(self.finish(p)[0], 0)
        self.assertTrue(self.slot.is_file())
        self.assertEqual(os.stat(self.slot).st_mode & 0o777, 0o600)

    def test_a_slot_in_a_missing_directory_is_refused_and_no_directory_is_made(self):
        # The queue makes no directory, ever: making the default crew state directory would arm proof().
        missing = self.dir / "fresh"
        r = self.cli(self.argv("60", "job"), CREWKIT_HEAVY_QUEUE=str(missing / "crew" / "heavy.queue"))
        self.refused(r)
        self.assertFalse(missing.exists(), "the queue made a directory")

    def test_a_slot_that_is_the_lock_by_inode_is_refused_and_runs_nothing(self):
        # CREWKIT_HEAVY_LOCK is self.lock (env()); the slot is a hard link to the same file.
        linked = self.dir / "q"
        os.link(self.lock, linked)
        r = self.cli(self.argv("60", "job"), CREWKIT_HEAVY_QUEUE=str(linked))
        self.refused(r)

    def test_usage_errors_exit_64_and_run_nothing(self):
        """64 is usage in docs/exit-codes.md; 75 stays for a slot that is busy or cannot be taken."""
        cases = {
            "no runner": self.argv("60", "job", runner=False),
            "relative runner": self.argv("60", "job", runner=self.runner.name),   # exists in the cwd and on PATH
            "secs 0": self.argv("0", "job"),
            "secs x": self.argv("x", "job"),
            "secs negative": self.argv("-3", "job"),
            "secs fractional": self.argv("1.5", "job"),
            "no command": self.argv("60"),
            "nothing": self.argv(),
        }
        for name, argv in cases.items():
            with self.subTest(name):
                self.refused(self.cli(argv, cwd=self.dir, PATH=f"{self.dir}:{os.environ['PATH']}"), code=64)

    def test_secs_over_the_run_cap_exits_64_at_once_even_with_the_slot_held(self):
        """A run hold is capped at 3600 s, so a larger SECS is a usage error found before the slot is waited for."""
        holder = self.hold_slot()
        try:
            for name, secs in (("3601", "3601"), ("5400", "5400"), ("leading zeros", "00003601")):
                with self.subTest(name):
                    r = self.cli(self.argv(secs, "job"), timeout=15)   # a queue that waits times out and fails
                    self.refused(r, code=64)
                    self.assertNotIn("waiting", r.stderr)
        finally:
            os.close(holder)

    def test_secs_at_the_run_cap_is_accepted(self):
        p = self.spawn("a", "3600", "job-a")
        self.assertEqual(self.finish(p)[0], 0)
        got = json.loads(self.wait_row("argv", "a")[2])
        self.assertEqual(got[:2], ["run", "3600"])

    def test_a_secs_of_thousands_of_digits_is_a_usage_error_or_its_plain_value(self):
        with self.subTest("5000 nines"):
            r = self.cli(self.argv("9" * 5000, "job"))
            self.refused(r, code=64)
            self.assertIn("run cap", r.stderr)
        with self.subTest("5000 zeros then 60"):
            secs = "0" * 5000 + "60"
            p = self.spawn("z", secs, "job-z")
            rc, _, err = self.finish(p)
            self.assertEqual(rc, 0, err)
            got = json.loads(self.wait_row("argv", "z")[2])
            self.assertEqual(got[:2], ["run", secs])   # SECS reaches the runner as given

    def test_a_lock_without_read_access_is_still_caught_as_the_slot(self):
        if os.geteuid() == 0:
            self.skipTest("root reads a write-only file, so the lock stays readable")
        linked = self.dir / "q"
        os.link(self.lock, linked)   # the slot is a hard link to the lock: one inode
        # write-only (0o200): unreadable for the identity check, writable for the slot, so today the runner runs
        self.lock.chmod(0o200)
        self.addCleanup(self.lock.chmod, 0o600)   # so the temp files can be cleaned up
        r = self.cli(self.argv("60", "job"), CREWKIT_HEAVY_QUEUE=str(linked))
        self.refused(r)
        self.assertIn("heavy lock itself", r.stderr)

    def test_a_missing_lock_file_does_not_stop_the_queue(self):
        # A missing heavy lock cannot be the slot, so the queue runs; this pins stat_identity's OSError path.
        self.lock.unlink()
        p = self.spawn("m", "60", "job-m")
        rc, _, err = self.finish(p)
        self.assertEqual(rc, 0, err)
        self.assertNotIn("heavy_lock: ", err)
        got = json.loads(self.wait_row("argv", "m")[2])
        self.assertEqual(got[:2], ["run", "60"])

    def test_a_runner_that_cannot_be_run_exits_127(self):
        plain = self.dir / "not-executable"
        plain.write_text("#!/bin/sh\nexit 0\n")
        plain.chmod(0o644)
        for name, path in (("missing", self.dir / "no-such-runner"), ("not executable", plain)):
            with self.subTest(name):
                r = self.cli(self.argv("60", "job", runner=str(path)))
                self.assertEqual(r.returncode, 127, r.stderr)
                self.assertNotEqual(r.stderr.strip(), "")
                self.assertFalse(self.log.exists())

    def test_proof_is_not_fooled_by_an_inherited_queue_descriptor(self):
        # A process that holds only the queue slot is no heavy-lock holder: heavy.queue is not a heavy.slotN.
        slot = os.open(self.slot, os.O_RDWR | os.O_CREAT, 0o600)
        self.fds.append(slot)
        fcntl.flock(slot, fcntl.LOCK_EX)
        check = [sys.executable, str(HEAVY)]
        r = subprocess.run(check, cwd=ROOT, capture_output=True, text=True, env=env(self.lock), pass_fds=(slot,), timeout=20)
        self.assertEqual(r.returncode, 1)
        self.assertIn("heavy lock", r.stderr)
        sh = os.open(self.lock, os.O_RDWR)   # with the lock held shared too, still no run hold
        self.fds.append(sh)
        fcntl.flock(sh, fcntl.LOCK_SH)
        r = subprocess.run(check, cwd=ROOT, capture_output=True, text=True, env=env(self.lock), pass_fds=(sh, slot), timeout=20)
        self.assertEqual(r.returncode, 1)

    def test_the_plain_check_still_refuses_a_free_lock(self):
        for args in ([], ["mutate.py"]):
            with self.subTest(args):
                r = subprocess.run([sys.executable, str(HEAVY)] + args, cwd=ROOT, capture_output=True, text=True,
                                   env=env(self.lock), timeout=20)
                self.assertEqual(r.returncode, 1)
                self.assertIn("heavy lock", r.stderr)

    def test_a_background_child_keeps_the_slot_until_it_exits(self):
        # By design: the runner's children inherit the slot, so a job that leaves one behind keeps the slot busy.
        gate = self.dir / "release-the-child"   # the child lives until the test creates this file
        a = self.spawn("a", STUB_BG=str(gate))
        self.assertEqual(self.finish(a)[0], 0)
        kid = int(self.wait_row("child", "a")[2])
        b = self.spawn("b")
        self.wait_waiting(b)   # b is queued behind the leftover child
        self.assertIsNone(self.row("start", "b"), "the second job ran while a leftover child held the slot")
        self.assertTrue(self.alive(kid), "the child ended before the test let it")   # kill -0 by recorded pid
        gate.write_text("go\n")
        self.assertEqual(self.finish(b)[0], 0)
        self.wait_row("child-end", "a")
        self.assertLessEqual(self.when("child-end", "a"), self.when("start", "b"))

    # ---- first come, first served: tickets ----

    TICKET_NAME = re.compile(r"heavy\.queue\.t\.[0-9]{20}\.[0-9]+")
    TEMP_NAME = re.compile(r"heavy\.queue\.n\.[0-9]+\.[0-9a-f]+")

    def tickets(self, directory=None):
        return sorted(n for n in os.listdir(directory or self.dir) if self.TICKET_NAME.fullmatch(n))

    def temps(self, directory=None):
        return sorted(n for n in os.listdir(directory or self.dir) if self.TEMP_NAME.fullmatch(n))

    def assert_nothing_left(self, directory=None):
        self.assertEqual((self.tickets(directory), self.temps(directory)), ([], []), "a ticket or temporary file was left")

    def make_ticket(self, number, pid, locked=True):
        """A ticket of the test's own: held (LOCK_EX on its own descriptor) when `locked`, else dead (no lock)."""
        path = self.dir / f"heavy.queue.t.{number:020d}.{pid}"
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600)
        if not locked:
            os.close(fd)
            return path, None
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.fds.append(fd)
        return path, fd

    def release(self, fd):
        os.close(fd)
        if fd in self.fds:
            self.fds.remove(fd)

    def drop_ticket(self, path, fd):
        os.unlink(path)
        self.release(fd)

    def gate(self, tag):
        return self.dir / f"go-{tag}"

    def open_gate(self, tag):
        self.gate(tag).write_text("go\n")

    def spawn_held(self, tag, **extra):
        """A queued job whose runner runs until the test opens its gate."""
        return self.spawn(tag, STUB_HOLD=str(self.gate(tag)), **extra)

    def spawn_interruptible(self, tag, **extra):
        """Like spawn, but SIGINT is default in the child (a caller may ignore it)."""
        p = subprocess.Popen(self.argv("60", "job-" + tag), cwd=ROOT, env=self.job_env(STUB_TAG=tag, **extra),
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                             preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
        self.procs.append(p)
        return p

    def held(self, tag):
        """The (st_dev, st_ino) of every descriptor (other than 0-2) the runner of `tag` inherited."""
        return {(int(r[2]), int(r[3])) for r in self.rows() if r[0] == "fd" and r[1] == tag}

    @staticmethod
    def ident(path):
        st = os.stat(path)
        return (st.st_dev, st.st_ino)

    def stays_unstarted(self, tag, secs=0.5):
        """A short bounded negative check: the runner of `tag` does not start for `secs`."""
        end = time.monotonic() + secs
        while time.monotonic() < end:
            self.assertIsNone(self.row("start", tag), f"{tag} started")
            time.sleep(0.02)

    def wait_until(self, cond, what, timeout=20):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if cond():
                return
            time.sleep(0.02)
        self.fail(f"never: {what}")

    def wait_stderr(self, p, *needles, timeout=15):
        """Read p's stderr until every needle is there, or fail at the timeout. Returns what was read."""
        seen = ""
        end = time.monotonic() + timeout
        while not all(n in seen for n in needles):
            left = end - time.monotonic()
            if left <= 0:
                self.fail(f"not all of {needles} within {timeout}s; stderr so far: {seen!r}")
            if select.select([p.stderr], [], [], min(left, 0.2))[0]:
                chunk = os.read(p.stderr.fileno(), 4096)
                if not chunk:
                    self.fail(f"stderr closed before {needles}; stderr so far: {seen!r}")
                seen += chunk.decode()
        return seen

    def drain(self, p, secs):
        """Whatever p writes to stderr in the next `secs` seconds."""
        seen = ""
        end = time.monotonic() + secs
        while time.monotonic() < end:
            if select.select([p.stderr], [], [], 0.05)[0]:
                chunk = os.read(p.stderr.fileno(), 4096)
                if not chunk:
                    break
                seen += chunk.decode()
        return seen

    def wait_holding(self, p, name, timeout=15):
        """Wait until process p has a descriptor open on a file called `name` (Linux /proc)."""
        fd_dir = f"/proc/{p.pid}/fd"
        if not os.path.isdir(fd_dir):
            self.skipTest("no /proc to see the descriptors of a process")

        def has():
            try:
                names = os.listdir(fd_dir)
            except OSError:   # mid-exec or gone (PermissionError, FileNotFoundError, ProcessLookupError): not yet
                return False
            for n in names:
                try:
                    if os.readlink(f"{fd_dir}/{n}").endswith("/" + name):
                        return True
                except OSError:
                    pass
            return False
        self.wait_until(has, f"{name} opened by the job", timeout)

    # Fails if: the head check is missing, or the slot is tried before it (a job takes a free slot past a live ticket ahead of it).
    def test_a_live_ticket_ahead_keeps_a_job_waiting_though_the_slot_is_free(self):
        path, fd = self.make_ticket(0, os.getpid())   # a live ticket of the test's own; the slot is free
        b = self.spawn("b")
        self.wait_waiting(b)
        self.stays_unstarted("b")
        self.assertEqual(len(self.tickets()), 2, "b made no ticket of its own")
        self.drop_ticket(path, fd)
        self.wait_row("start", "b", 30)
        self.assertEqual(self.finish(b)[0], 0)
        self.assert_nothing_left()

    # Fails if: waiters are not served in the order their tickets were published (the old flock wake order).
    def test_one_slot_serves_waiters_in_the_order_they_arrived(self):
        holder = self.hold_slot()
        try:
            jobs = {}
            for tag in "abc":
                jobs[tag] = self.spawn_held(tag)
                self.wait_waiting(jobs[tag])   # its ticket is made before it prints this
        finally:
            os.close(holder)
        for tag, later in (("a", "bc"), ("b", "c"), ("c", "")):
            self.wait_row("start", tag, 30)
            for t in later:
                self.stays_unstarted(t, 0.3)
            self.open_gate(tag)
        for tag in "abc":
            self.assertEqual(self.finish(jobs[tag])[0], 0)
        self.assertLessEqual(self.when("end", "a"), self.when("start", "b"))
        self.assertLessEqual(self.when("end", "b"), self.when("start", "c"))
        self.assert_nothing_left()

    # Fails if: with two slots a later waiter overtakes an earlier one, or a job holds a slot it did not take.
    def test_two_slots_admit_the_head_of_the_line_into_the_first_slot_that_frees(self):
        two = {"CREWKIT_HEAVY_QUEUE_SLOTS": "2"}
        slot2 = self.dir / "heavy.queue.2"
        h1 = self.hold_slot()
        h2 = self.hold_slot(slot2)
        self.fds += [h1, h2]
        jobs = {}
        for tag in "abcd":
            jobs[tag] = self.spawn_held(tag, **two)
            seen = self.wait_waiting(jobs[tag])
            self.assertIn(f"({self.slot})", seen)   # the waiting line names the first slot
        self.release(h2)
        self.wait_row("start", "a", 30)
        self.assertEqual(self.held("a"), {self.ident(slot2)})
        self.stays_unstarted("b")   # slot 1 is still held by the test
        self.release(h1)
        self.wait_row("start", "b", 30)
        self.assertEqual(self.held("b"), {self.ident(self.slot)})
        self.stays_unstarted("c", 0.6)   # several poll intervals: both slots are busy
        self.open_gate("a")
        self.wait_row("start", "c", 30)
        self.assertIsNone(self.row("start", "d"), "d started before c")
        self.assertEqual(self.held("c"), {self.ident(slot2)})
        self.open_gate("b")
        self.wait_row("start", "d", 30)
        self.open_gate("c")
        self.open_gate("d")
        for tag in "abcd":
            self.assertEqual(self.finish(jobs[tag])[0], 0)
        starts = [self.when("start", t) for t in "abcd"]
        self.assertEqual(starts, sorted(starts))
        self.assert_nothing_left()

    # Fails if: a job tries the slot before checking it is the head (the shortcut), so a late arrival overtakes a stopped waiter.
    def test_a_late_arrival_does_not_take_a_free_slot_past_an_earlier_waiter(self):
        holder = self.hold_slot()
        a = self.spawn_held("a")
        try:
            self.wait_waiting(a)
            safe_kill.kill_process(a.pid, signal.SIGSTOP)   # a, by its own pid: alive, holding its place, but never polling
            self.stopped.append(a.pid)
        finally:
            os.close(holder)   # the slot is free now
        b = self.spawn_held("b")
        self.wait_waiting(b)   # b is not the head, so it does not take the free slot
        self.stays_unstarted("a")
        self.stays_unstarted("b")
        safe_kill.kill_process(a.pid, signal.SIGCONT)
        self.wait_row("start", "a", 30)
        self.stays_unstarted("b", 0.5)   # a holds the slot until its gate opens
        self.open_gate("a")
        self.wait_row("start", "b", 30)
        self.open_gate("b")
        self.assertEqual(self.finish(a)[0], 0)
        self.assertEqual(self.finish(b)[0], 0)
        self.assertLessEqual(self.when("end", "a"), self.when("start", "b"))

    # Fails if: a ticket whose owner is gone (no lock held) blocks the line, or is left in the directory.
    def test_a_dead_ticket_does_not_block_and_is_removed(self):
        dead, _ = self.make_ticket(0, 4242, locked=False)
        a = self.spawn("a")
        rc, _, err = self.finish(a)
        self.assertEqual((rc, err), (0, ""), "a was not admitted at once (a waiting line was printed)")
        self.assertFalse(dead.exists(), "the dead ticket was left")
        self.assert_nothing_left()

    # Fails if: only tickets below the waiter's own are probed, so a dead one with a higher number (a stale file after a reboot) stays.
    def test_a_dead_ticket_with_a_higher_number_is_removed_too(self):
        dead, _ = self.make_ticket(10 ** 20 - 1, 4242, locked=False)
        a = self.spawn("a")
        self.assertEqual(self.finish(a)[0], 0)
        self.assertFalse(dead.exists(), "the dead ticket was left")
        self.assert_nothing_left()

    # Fails if: a waiter killed with SIGTERM keeps the line (its dead ticket is not skipped or not removed).
    def test_a_waiter_killed_with_sigterm_lets_the_one_behind_in(self):
        holder = self.hold_slot()
        try:
            a = self.spawn_held("a")
            self.wait_waiting(a)
            mine = self.tickets()
            self.assertEqual(len(mine), 1, "a made no ticket")
            b = self.spawn_held("b")
            self.wait_waiting(b)
            safe_kill.kill_process(a.pid, signal.SIGTERM)   # no finally runs: the ticket file stays, its lock goes
            self.assertIn(a.wait(timeout=15), (-signal.SIGTERM, 128 + signal.SIGTERM))
        finally:
            os.close(holder)
        self.wait_row("start", "b", 30)
        self.assertIsNone(self.row("start", "a"))
        self.wait_until(lambda: mine[0] not in os.listdir(self.dir), "the dead ticket removed")
        self.open_gate("b")
        self.assertEqual(self.finish(b)[0], 0)
        self.assert_nothing_left()

    # Fails if: Ctrl-C while waiting leaves the waiter's ticket (it would block the line until the next probe).
    def test_ctrl_c_while_waiting_removes_the_ticket_and_the_one_behind_moves_up(self):
        holder = self.hold_slot()
        try:
            a = self.spawn_interruptible("a")
            seen = self.wait_waiting(a)
            b = self.spawn_held("b")
            self.wait_waiting(b)
            self.assertEqual(len(self.tickets()), 2)
            safe_kill.kill_process(a.pid, signal.SIGINT)
            rc, _, err = self.finish(a)
            self.assertEqual(rc, 130, seen + err)
            self.assertNotIn("Traceback", seen + err)
            self.assertEqual(len(self.tickets()), 1, "a's ticket was left (or b's is gone)")
        finally:
            os.close(holder)
        self.wait_row("start", "b", 30)
        self.assertIsNone(self.row("start", "a"))
        self.open_gate("b")
        self.assertEqual(self.finish(b)[0], 0)
        self.assert_nothing_left()

    def lost_place(self, damage):
        holder = self.hold_slot()
        try:
            a = self.spawn_held("a")
            seen = self.wait_waiting(a)
            (name,) = self.tickets()
            damage(self.dir / name)
            rc, _, err = self.finish(a)   # a notices on its next poll, with the slot still held
        finally:
            os.close(holder)
        self.assertEqual(rc, 75, seen + err)
        self.assertIn("lost my place in the heavy queue", seen + err)
        self.assertFalse(self.log.exists(), "the runner ran")

    # Fails if: a waiter whose ticket was removed by someone else keeps waiting, or takes a new place silently.
    def test_a_waiter_whose_ticket_was_removed_exits_75_and_runs_nothing(self):
        self.lost_place(os.unlink)

    # Fails if: the own-ticket check looks at the name only, so a ticket replaced by another file is still taken for the waiter's own.
    def test_a_waiter_whose_ticket_was_replaced_exits_75_and_runs_nothing(self):
        def replace(path):
            os.unlink(path)
            path.write_text("someone else\n")
        self.lost_place(replace)

    # Fails if: the head takes the slot without locking it (the runner then starts while another holds the slot,
    # and a running job leaves the slot free for anyone to lock).
    def test_the_head_does_not_run_while_the_slot_is_held_and_locks_it_once_it_does(self):
        holder = self.hold_slot()
        try:
            a = self.spawn_held("a")
            self.wait_waiting(a, timeout=8)   # a printed the line: its first try found the slot held
            self.stays_unstarted("a", 0.6)    # the marker (the runner's start row) must not appear
        finally:
            os.close(holder)
        self.wait_row("start", "a", 8)
        probe = os.open(self.slot, os.O_WRONLY | os.O_APPEND)
        try:
            with self.assertRaises(BlockingIOError, msg="the running job does not hold the slot"):
                fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            os.close(probe)
        self.open_gate("a")
        self.assertEqual(self.finish(a, timeout=8)[0], 0)
        self.assert_nothing_left()

    # Fails if: the slot try can block (no LOCK_NB): a head waiting on a held slot then never polls again,
    # so it never notices its ticket is gone. Every wait here is bounded, so a blocked job is a quick failure.
    def test_a_head_waiting_on_a_held_slot_still_notices_its_ticket_is_gone(self):
        holder = self.hold_slot()
        a = None
        try:
            a = self.spawn_held("a")
            self.wait_waiting(a, timeout=8)   # a printed the line: as head it tried the held slot
            self.assertIsNone(a.poll(), "a ended before its ticket was touched")
            (name,) = self.tickets()
            os.unlink(self.dir / name)
            try:
                rc = a.wait(timeout=4)
            except subprocess.TimeoutExpired:
                a.kill()   # by its own handle (its pid)
                a.wait()
                self.fail("a stayed blocked on the held slot and never noticed its ticket was gone")
            self.assertEqual(rc, 75)
            self.assertFalse(self.log.exists(), "the runner ran")
        finally:
            os.close(holder)

    # Fails if: a usage error leaves a ticket or a temporary file, or makes one first.
    def test_a_usage_error_leaves_no_ticket_and_no_temporary_file(self):
        self.refused(self.cli(self.argv("0", "job")), code=64)
        self.assert_nothing_left()

    # Fails if: a refusal found before waiting (the slot is the heavy lock) leaves a ticket or a temporary file.
    def test_a_refusal_before_waiting_leaves_no_ticket_and_no_temporary_file(self):
        linked = self.dir / "q"
        os.link(self.lock, linked)
        self.refused(self.cli(self.argv("60", "job"), CREWKIT_HEAVY_QUEUE=str(linked)))
        self.assert_nothing_left()

    # Fails if: a job admitted at once leaves its ticket in the line when the runner starts, or prints a waiting line.
    def test_a_job_admitted_at_once_leaves_no_ticket_and_prints_nothing(self):
        a = self.spawn_held("a")
        self.wait_row("start", "a", 30)
        self.assert_nothing_left()   # while the runner runs: the ticket was removed before the exec
        self.open_gate("a")
        rc, out, err = self.finish(a)
        self.assertEqual((rc, err), (0, ""))
        self.assert_nothing_left()

    # Fails if: Ctrl-C while waiting for the guard is not 130 with one line, or leaves a ticket or temporary file.
    def test_ctrl_c_while_waiting_for_the_guard_exits_130_and_leaves_nothing(self):
        g = os.open(self.dir / "heavy.queue.guard", os.O_RDWR | os.O_CREAT, 0o600)
        self.fds.append(g)
        fcntl.flock(g, fcntl.LOCK_EX)   # the test holds the guard: the job blocks on it, with no waiting line yet
        a = self.spawn_interruptible("a")
        self.wait_holding(a, "heavy.queue.guard")
        safe_kill.kill_process(a.pid, signal.SIGINT)
        rc, out, err = self.finish(a)
        self.assertEqual(rc, 130, err)
        self.assertNotIn("Traceback", err)
        self.assertTrue(err.startswith("heavy_lock: "), err)
        self.assertEqual(len(err.splitlines()), 1, err)
        self.assertFalse(self.log.exists(), "the runner ran")
        self.assert_nothing_left()

    # Fails if: an OSError while publishing the ticket (no hard links) is not a 75 refusal, or leaves a file, or falls back to a plain flock.
    def test_an_oserror_while_publishing_is_a_refusal_and_leaves_nothing_in_process(self):
        hl = load()
        err = io.StringIO()
        with mock.patch.dict(os.environ, self.job_env(), clear=True), \
                mock.patch("os.link", side_effect=OSError(errno.EPERM, "mocked")), \
                mock.patch("os.execv", side_effect=OSError(2, "mocked")) as ex, \
                contextlib.redirect_stderr(err):
            rc = hl.queue_main(["--runner", str(self.runner), "60", "job-w"])
        self.assertEqual(rc, 75, err.getvalue())
        self.assertTrue(err.getvalue().startswith("heavy_lock: "), err.getvalue())
        ex.assert_not_called()
        self.assert_nothing_left()

    # Fails if: a directory that cannot take a new file lets the job run (a plain flock fallback) or leaves a file.
    def test_a_directory_that_takes_no_new_file_is_a_refusal_and_leaves_nothing(self):
        if os.geteuid() == 0:
            self.skipTest("root writes into a read-only directory")
        for name in ("heavy.queue", "heavy.queue.guard"):
            os.close(os.open(self.dir / name, os.O_WRONLY | os.O_CREAT, 0o600))
        os.chmod(self.dir, 0o500)
        self.addCleanup(os.chmod, self.dir, 0o700)
        self.refused(self.cli(self.argv("60", "job")))
        self.assert_nothing_left()

    # Fails if: a ticket that cannot be probed (a symlink with a ticket name) is followed, removed, or treated as dead.
    def test_a_symlink_with_a_ticket_name_is_never_followed_or_removed_and_blocks_the_line(self):
        target = self.dir / "real-target"
        target.touch()
        link = self.dir / f"heavy.queue.t.{0:020d}.1"
        os.symlink(target, link)
        a = self.spawn("a")
        seen = self.wait_stderr(a, "waiting for the heavy slot", "which cannot be checked")
        seen += self.drain(a, 0.5)   # many polls: the lines come once each
        self.assertEqual(seen.count("waiting for the heavy slot"), 1, seen)
        self.assertEqual(seen.count("which cannot be checked"), 1, seen)
        self.assertIn("heavy_lock: the heavy queue is held by", seen)
        self.assertIn(link.name, seen)
        self.assertTrue(os.path.islink(link), "the symlink was removed")
        self.assertTrue(target.exists())
        self.stays_unstarted("a", 0.5)
        link.unlink()
        self.wait_row("start", "a", 30)
        self.assertEqual(self.finish(a)[0], 0)

    # Fails if: the ordering sorts the pid as text, keeps names that do not match in full, or sorts by name only.
    def test_ticket_order_sorts_by_number_then_pid_as_a_number_and_leaves_other_names_out(self):
        hl = load()

        def t(n, pid):
            return f"heavy.queue.t.{n:020d}.{pid}"
        names = [t(5, 100), t(5, 99), t(4, 1000), t(6, 1), "heavy.queue.t.5.7", t(5, 7) + "x", "x" + t(5, 7),
                 t(5, 7) + ".1", t(5, ""), "heavy.queue", "heavy.queue.2", "heavy.queue.guard", "heavy.slot1",
                 "heavy.queue.n.1.ab"]
        want = [t(4, 1000), t(5, 99), t(5, 100), t(6, 1)]
        self.assertEqual(hl.ticket_order(names), want)
        self.assertEqual(hl.ticket_order(list(reversed(names))), want)

    def enter(self, hl):
        guard = self.dir / "heavy.queue.guard"
        if not guard.exists():
            os.close(os.open(guard, os.O_WRONLY | os.O_CREAT, 0o600))
        return hl.enter_queue(str(self.dir), str(guard))

    # Fails if: the number is taken outside the guard hold, or the ticket is linked after the guard is released, so order and name order differ.
    def test_a_ticket_is_published_in_order_the_guard_then_the_stamp_then_the_link_then_the_release(self):
        hl = load()
        guard = self.dir / "heavy.queue.guard"
        os.close(os.open(guard, os.O_WRONLY | os.O_CREAT, 0o600))
        gid = self.ident(guard)
        real_flock, real_link, real_ns = fcntl.flock, os.link, time.monotonic_ns
        calls = []

        def flock(fd, op):
            st = os.fstat(fd)
            if (st.st_dev, st.st_ino) == gid:
                if op & ~fcntl.LOCK_NB == fcntl.LOCK_EX:
                    calls.append("guard-ex")
                elif op == fcntl.LOCK_UN:
                    calls.append("guard-un")
                else:
                    calls.append("guard-other")
            return real_flock(fd, op)

        def link(*a, **k):
            calls.append("link")
            return real_link(*a, **k)

        def stamp():
            calls.append("stamp")
            return real_ns()
        with mock.patch("fcntl.flock", side_effect=flock), mock.patch("os.link", side_effect=link), \
                mock.patch("time.monotonic_ns", side_effect=stamp):
            name, fd = hl.enter_queue(str(self.dir), str(guard))
        try:
            self.assertEqual((calls.count("link"), calls.count("stamp")), (1, 1), calls)
            order = [calls.index(k) for k in ("guard-ex", "stamp", "link", "guard-un")]
            self.assertEqual(order, sorted(order), calls)
            self.assertIsNotNone(self.TICKET_NAME.fullmatch(name), name)
            self.assertTrue(name.endswith(f".{os.getpid()}"), name)
            self.assertTrue((self.dir / name).exists())
            self.assertFalse(fresh_flock(self.dir / name, fcntl.LOCK_EX), "the ticket is not held locked")
            self.assertEqual(self.temps(), [], "the temporary name was left")
        finally:
            os.close(fd)
            (self.dir / name).unlink()

    # Fails if: a ticket made later sorts before one made earlier.
    def test_two_tickets_made_in_turn_sort_in_the_order_they_were_made(self):
        hl = load()
        n1, fd1 = self.enter(hl)
        n2, fd2 = self.enter(hl)
        try:
            self.assertNotEqual(n1, n2)   # same pid: only the number differs
            self.assertEqual(hl.ticket_order([n2, n1]), [n1, n2])
        finally:
            for n, fd in ((n1, fd1), (n2, fd2)):
                os.close(fd)
                os.unlink(self.dir / n)

    # Fails if: the number is the bare clock, so two tickets made in one clock tick tie (or collide on a name).
    def test_a_ticket_made_on_a_stopped_clock_still_gets_a_larger_number(self):
        hl = load()
        made = []
        try:
            with mock.patch("time.monotonic_ns", return_value=5):
                for _ in range(2):
                    made.append(self.enter(hl))
            numbers = [int(n.split(".")[3]) for n, _ in made]
            self.assertEqual(len(numbers), 2)
            self.assertEqual(numbers[0], 5)
            self.assertGreater(numbers[1], numbers[0])
        finally:
            for n, fd in made:
                os.close(fd)
                os.unlink(self.dir / n)

    # Fails if: the slot lock failing for a reason other than being held (ENOLCK) leaves the ticket, or is not exit 75.
    def test_a_slot_lock_that_fails_after_the_ticket_exists_is_a_refusal_and_leaves_nothing_in_process(self):
        hl = load()
        real_flock = fcntl.flock
        err = io.StringIO()

        def flock(fd, op):
            try:
                st, slot = os.fstat(fd), os.stat(self.slot)
            except OSError:
                return real_flock(fd, op)
            if (st.st_dev, st.st_ino) == (slot.st_dev, slot.st_ino):
                raise OSError(errno.ENOLCK, "mocked")
            return real_flock(fd, op)
        with mock.patch.dict(os.environ, self.job_env(), clear=True), \
                mock.patch("fcntl.flock", side_effect=flock), \
                mock.patch("os.execv", side_effect=OSError(2, "mocked")) as ex, \
                contextlib.redirect_stderr(err):
            rc = hl.queue_main(["--runner", str(self.runner), "60", "job-s"])
        self.assertEqual(rc, 75, err.getvalue())
        self.assertIn("cannot lock the slot", err.getvalue())
        ex.assert_not_called()
        self.assert_nothing_left()

    # Fails if: the poll and slot-count settings are read without the test flag (the flag guard dropped or split).
    def test_the_queue_settings_are_the_production_defaults_without_the_test_flag(self):
        hl = load()
        for poll, slots in (("abc", "2"), ("7", "3")):
            with self.subTest(f"POLL={poll} SLOTS={slots}"):
                with mock.patch.dict(os.environ, {"CREWKIT_HEAVY_QUEUE_POLL": poll,
                                                  "CREWKIT_HEAVY_QUEUE_SLOTS": slots}, clear=True):
                    self.assertEqual(hl.queue_settings(), (0.5, 1, None))

    # Fails if: the guard may be the heavy lock (by path or as a hard link), so the queue would flock the proof's lock.
    def test_a_guard_that_is_the_heavy_lock_is_refused_before_any_ticket(self):
        for kind in ("path", "hard link"):
            with self.subTest(kind):
                d = pathlib.Path(tempfile.mkdtemp())
                if kind == "path":
                    lock = d / "heavy.queue.guard"   # left missing: only the by-path check can refuse
                else:
                    lock = d / "heavy.lock"
                    lock.touch()
                    os.link(lock, d / "heavy.queue.guard")
                r = self.cli(self.argv("60", "job"), timeout=10, CREWKIT_HEAVY_LOCK=str(lock),
                             CREWKIT_HEAVY_QUEUE=str(d / "heavy.queue"))
                self.refused(r)
                self.assert_nothing_left(d)
                if kind == "path":
                    self.assertFalse(lock.exists(), "the guard was made at the heavy lock's path")

    # Fails if: a ticket-named or temporary-named file that is the heavy lock (a hard link) is probed, and so removed as dead.
    def test_a_ticket_or_temporary_file_that_is_the_heavy_lock_is_never_removed(self):
        links = [self.dir / f"heavy.queue.t.{0:020d}.1", self.dir / "heavy.queue.n.1.ab"]
        for link in links:
            os.link(self.lock, link)
        a = self.spawn("a")
        self.assertEqual(self.finish(a)[0], 0)   # a lock-file ticket is never counted as ahead
        for link in links:
            self.assertTrue(link.exists(), f"{link.name} was removed")
        self.assertTrue(self.lock.exists())

    # Fails if: a leftover temporary file (from a process that died between making it and linking it) is not removed by the next guard holder.
    def test_a_leftover_temporary_file_is_removed(self):
        left = self.dir / "heavy.queue.n.4242.deadbeef"
        left.write_text("")
        a = self.spawn("a")
        self.assertEqual(self.finish(a)[0], 0)
        self.assertFalse(left.exists(), "the leftover temporary file stays")

    # Fails if: cleanup touches a file that is not a ticket by its full name (another slot, the guard, a slot of the proof, near misses).
    def test_cleanup_never_removes_files_that_do_not_match_the_ticket_names(self):
        keep = {
            "heavy.queue.2": "slot two\n",
            "heavy.queue.guard": "",
            "heavy.slot1": "a heavy slot\n",
            "heavy.queue.t.5.7": "short number\n",
            f"heavy.queue.t.{5:020d}.x": "pid not digits\n",
            f"heavy.queue.t.{5:020d}.7.old": "suffix\n",
            f"x.heavy.queue.t.{5:020d}.7": "prefix\n",
            "heavy.queue.tx": "near miss\n",
            "heavy.queue.n.x.y": "temporary near miss\n",
            "heavy.queue.n.12.ABC": "upper-case hex\n",
        }
        for name, text in keep.items():
            (self.dir / name).write_text(text)
        a = self.spawn("a")
        self.assertEqual(self.finish(a)[0], 0)
        for name, text in keep.items():
            self.assertTrue((self.dir / name).exists(), f"{name} was removed")
            self.assertEqual((self.dir / name).read_text(), text)

    # Fails if: a bad CREWKIT_HEAVY_QUEUE_POLL or CREWKIT_HEAVY_QUEUE_SLOTS is accepted, or found only after a ticket is made.
    def test_bad_queue_test_settings_are_usage_errors_before_any_ticket(self):
        bad = [("CREWKIT_HEAVY_QUEUE_POLL", v) for v in ("0", "abc", "61")] + \
              [("CREWKIT_HEAVY_QUEUE_SLOTS", v) for v in ("0", "10", "abc")]
        for name, value in bad:
            with self.subTest(f"{name}={value}"):
                r = self.cli(self.argv("60", "job"), timeout=10, **{name: value})
                self.refused(r, code=64)
                self.assertNotIn("waiting", r.stderr)
                self.assert_nothing_left()

    # Fails if: the runner inherits a slot it did not take, or the ticket or the guard (the slots' other descriptors are not closed).
    def test_an_admitted_job_inherits_only_the_slot_it_took(self):
        h1 = self.hold_slot()   # slot 1 is busy, so the job takes slot 2
        self.fds.append(h1)
        a = self.spawn_held("a", CREWKIT_HEAVY_QUEUE_SLOTS="2")
        self.wait_row("start", "a", 30)
        self.assertEqual(self.held("a"), {self.ident(self.dir / "heavy.queue.2")})
        self.open_gate("a")
        self.assertEqual(self.finish(a)[0], 0)
        self.assert_nothing_left()


    # ---- the short lane: --expect, its own slot and tickets, the runner's argv, --queue-status ----

    SHORT_TICKET = re.compile(r"heavy\.queue\.s\.[0-9]{20}\.[0-9]+")
    WAIT_SHORT = "waiting for the short slot"

    @property
    def short_slot(self):
        return self.dir / "heavy.queue.short"

    def short_tickets(self):
        return sorted(n for n in os.listdir(self.dir) if self.SHORT_TICKET.fullmatch(n))

    def assert_no_tickets_at_all(self):
        self.assert_nothing_left()
        self.assertEqual(self.short_tickets(), [], "a short ticket was left")

    def make_short_ticket(self, number, pid, locked=True):
        """Like make_ticket, in the short lane."""
        path = self.dir / f"heavy.queue.s.{number:020d}.{pid}"
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600)
        if not locked:
            os.close(fd)
            return path, None
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.fds.append(fd)
        return path, fd

    def hold(self, path=None):
        """The test's own exclusive hold on a slot (default: the heavy one), closed by tearDown or release()."""
        fd = self.hold_slot(path)
        self.fds.append(fd)
        return fd

    def spawn_short(self, tag, secs="60", expect="30", held=False, **extra):
        """A queued job in the short lane (`--expect EXPECT SECS job-TAG`); `held`: its runner runs until its gate opens."""
        if held:
            extra["STUB_HOLD"] = str(self.gate(tag))
        return self.spawn(tag, "--expect", expect, secs, "job-" + tag, **extra)

    def snapshot(self):
        """Every entry of the directory by name: device, inode, mode, size, times. Nothing read follows a link."""
        out = {}
        for n in sorted(os.listdir(self.dir)):
            st = os.lstat(self.dir / n)
            out[n] = (st.st_dev, st.st_ino, st.st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns)
        return out

    def status(self, *args, **extra):
        return self.cli([sys.executable, str(HEAVY), "--queue-status", *args], timeout=15, **extra)

    # --expect

    def test_a_bad_expect_is_a_usage_error_before_any_ticket(self):
        # The control comes first: on code that does not know --expect every line below is a usage error too.
        rc, _, err = self.finish(self.spawn_short("ok"))
        self.assertEqual(rc, 0, err)
        self.log.unlink()   # refused() below asserts that no runner ran
        self.hold()
        self.hold(self.short_slot)   # a job that got as far as waiting would time out
        for value in ("0", "00", "3601", "5400", "x", "1.5", "-1", "+5", "", " 5", "5 ", "\u0663", "9" * 5000):
            with self.subTest(repr(value)[:24]):
                r = self.cli(self.argv("--expect", value, "60", "job"), timeout=10)
                self.refused(r, code=64)
                self.assertNotIn("waiting", r.stderr)
                self.assert_no_tickets_at_all()
        with self.subTest("no value"):
            self.refused(self.cli(self.argv("--expect"), timeout=10), code=64)
        with self.subTest("no SECS after it"):
            self.refused(self.cli(self.argv("--expect", "30"), timeout=10), code=64)
        with self.subTest("no command after SECS"):
            self.refused(self.cli(self.argv("--expect", "30", "60"), timeout=10), code=64)
        with self.subTest("before --runner"):   # passes on the old code too (a usage error there as well): kept as the order rule
            argv = [sys.executable, str(HEAVY), "--queue", "--expect", "30", "--runner", str(self.runner), "60", "job"]
            self.refused(self.cli(argv, timeout=10), code=64)

    def test_expect_after_secs_is_part_of_the_command_and_the_job_stays_heavy(self):
        # passes on the old code too: kept, --expect belongs between --runner's value and SECS only
        p = self.spawn("a", "60", "--expect", "30", "job")
        self.assertEqual(self.finish(p)[0], 0)
        self.assertEqual(json.loads(self.wait_row("argv", "a")[2]), ["run", "60", "--expect", "30", "job"])

    # the lane

    def test_the_lane_follows_the_declared_time_119_is_short_120_is_heavy_none_is_heavy(self):
        cases = [("1", "short"), ("30", "short"), ("119", "short"), ("0119", "short"), ("120", "heavy"),
                 ("0120", "heavy"), ("121", "heavy"), ("3600", "heavy"), (None, "heavy")]
        for i, (expect, lane) in enumerate(cases):
            with self.subTest(expect=expect):
                tag = f"l{i}"
                rest = (["--expect", expect] if expect is not None else []) + ["60", "job-" + tag]
                rc, _, err = self.finish(self.spawn(tag, *rest))
                self.assertEqual((rc, err), (0, ""), err)
                got = json.loads(self.wait_row("argv", tag)[2])
                if lane == "short":
                    self.assertEqual(got[:2], ["short", "60"])
                    self.assertEqual(self.held(tag), {self.ident(self.short_slot)})
                else:
                    self.assertEqual(got[:2], ["run", "60"])
                    self.assertEqual(self.held(tag), {self.ident(self.slot)})

    # the slots

    def test_a_short_job_runs_while_every_heavy_slot_is_held(self):
        self.hold()
        self.hold(self.dir / "heavy.queue.2")
        rc, _, err = self.finish(self.spawn_short("s", CREWKIT_HEAVY_QUEUE_SLOTS="2"))
        self.assertEqual((rc, err), (0, ""), err)   # no waiting line: it never needed a heavy slot
        self.assertEqual(self.held("s"), {self.ident(self.short_slot)})

    def test_a_heavy_job_runs_while_the_short_slot_is_held(self):
        self.hold(self.short_slot)
        rc, _, err = self.finish(self.spawn("h"))
        self.assertEqual((rc, err), (0, ""), err)
        self.assertEqual(self.held("h"), {self.ident(self.slot)})

    def test_a_short_job_waits_for_the_short_slot_though_the_heavy_one_is_free(self):
        holder = self.hold(self.short_slot)
        a = self.spawn_short("a")
        seen = self.wait_stderr(a, self.WAIT_SHORT)
        self.stays_unstarted("a")
        self.release(holder)
        rc, _, err = self.finish(a)
        self.assertEqual(rc, 0, err)
        self.assertEqual(seen + err, f"heavy_lock: waiting for the short slot ({self.slot}.short)\n")

    def test_a_heavy_job_waits_for_a_heavy_slot_though_the_short_one_is_free(self):
        # passes on the old code too (one lane): kept, a heavy job never takes the short slot
        holder = self.hold()
        a = self.spawn("a")
        seen = self.wait_waiting(a)
        self.stays_unstarted("a")
        self.release(holder)
        rc, _, err = self.finish(a)
        self.assertEqual(rc, 0, err)
        self.assertEqual(seen + err, f"heavy_lock: waiting for the heavy slot ({self.slot})\n")

    def test_a_short_job_runs_beside_a_running_heavy_job(self):
        h = self.spawn_held("h")
        self.wait_row("start", "h", 30)
        rc, _, err = self.finish(self.spawn_short("s"))
        self.assertEqual((rc, err), (0, ""), err)
        self.assertIsNone(self.row("end", "h"), "the heavy job ended before the short one finished")
        self.open_gate("h")
        self.assertEqual(self.finish(h)[0], 0)

    def test_a_heavy_job_runs_beside_a_running_short_job(self):
        s = self.spawn_short("s", held=True)
        self.wait_row("start", "s", 30)
        rc, _, err = self.finish(self.spawn("h"))
        self.assertEqual((rc, err), (0, ""), err)
        self.assertIsNone(self.row("end", "s"), "the short job ended before the heavy one finished")
        self.open_gate("s")
        self.assertEqual(self.finish(s)[0], 0)

    def test_two_short_jobs_never_overlap(self):
        a = self.spawn_short("a", STUB_SLEEP="0.5")
        b = self.spawn_short("b", STUB_SLEEP="0.5")
        self.assertEqual(self.finish(a)[0], 0)
        self.assertEqual(self.finish(b)[0], 0)
        self.assert_one_at_a_time(("a", "b"))

    def test_one_short_job_runs_beside_the_heavy_lane_whatever_the_slot_count(self):
        slots = {"CREWKIT_HEAVY_QUEUE_SLOTS": "3"}
        a = self.spawn_short("a", held=True, **slots)
        self.wait_row("start", "a", 30)
        b = self.spawn_short("b", **slots)
        self.wait_stderr(b, self.WAIT_SHORT)
        self.stays_unstarted("b", 0.6)
        for n in ("heavy.queue.short.2", "heavy.queue.short.3"):
            self.assertFalse((self.dir / n).exists(), f"{n}: a second short slot was made")
        self.open_gate("a")
        self.assertEqual(self.finish(a)[0], 0)
        self.wait_row("start", "b", 30)
        self.assertEqual(self.finish(b)[0], 0)
        self.assert_one_at_a_time(("a", "b"))

    def test_a_short_slot_that_is_a_link_a_directory_or_a_fifo_is_refused_without_blocking(self):
        def link(slot):
            (slot.parent / "real").touch()
            os.symlink(slot.parent / "real", slot)
        for kind, make in (("symlink", link), ("directory", pathlib.Path.mkdir), ("fifo", os.mkfifo)):
            with self.subTest(kind):
                d = pathlib.Path(tempfile.mkdtemp())
                self.addCleanup(shutil.rmtree, d, True)
                make(d / "heavy.queue.short")
                self.refused(self.cli(self.argv("--expect", "30", "60", "job"), timeout=10,
                                      CREWKIT_HEAVY_QUEUE=str(d / "heavy.queue")))

    def test_a_short_slot_that_is_the_heavy_lock_is_refused_by_file_and_by_path(self):
        with self.subTest("the same file"):
            os.link(self.lock, self.short_slot)
            r = self.cli(self.argv("--expect", "30", "60", "job"))
            self.refused(r)
            self.assertIn("heavy lock itself", r.stderr)
            os.unlink(self.short_slot)
        with self.subTest("the same path"):
            r = self.cli(self.argv("--expect", "30", "60", "job"), CREWKIT_HEAVY_LOCK=str(self.short_slot))
            self.refused(r)
            self.assertIn("heavy lock itself", r.stderr)

    # tickets

    def test_short_tickets_are_named_s_and_kept_apart_from_the_heavy_ones(self):
        holder = self.hold(self.short_slot)
        a = self.spawn_short("a")
        self.wait_stderr(a, self.WAIT_SHORT)
        names = self.short_tickets()
        self.assertEqual(len(names), 1, names)
        self.assertEqual(int(names[0].rsplit(".", 1)[1]), a.pid)
        self.assertEqual(self.tickets(), [], "a heavy ticket was made for a short job")
        self.release(holder)
        self.assertEqual(self.finish(a)[0], 0)
        self.assert_no_tickets_at_all()

    def test_one_guard_file_serves_both_lanes(self):
        self.assertEqual(self.finish(self.spawn_short("s"))[0], 0)
        self.assertEqual(self.finish(self.spawn("h"))[0], 0)
        self.assertEqual(sorted(os.listdir(self.dir)),
                         sorted(["heavy.lock", "heavy.queue", "heavy.queue.guard", "heavy.queue.short",
                                 "queue.log", "stub-runner"]))

    def test_the_short_lane_serves_waiters_in_the_order_they_arrived(self):
        holder = self.hold(self.short_slot)
        jobs = {}
        for tag in "abc":
            jobs[tag] = self.spawn_short(tag, held=True)
            self.wait_stderr(jobs[tag], self.WAIT_SHORT)   # its ticket is made before it prints this
        self.release(holder)
        for tag, later in (("a", "bc"), ("b", "c"), ("c", "")):
            self.wait_row("start", tag, 30)
            for t in later:
                self.stays_unstarted(t, 0.3)
            self.open_gate(tag)
        for tag in "abc":
            self.assertEqual(self.finish(jobs[tag])[0], 0)
        self.assertLessEqual(self.when("end", "a"), self.when("start", "b"))
        self.assertLessEqual(self.when("end", "b"), self.when("start", "c"))
        self.assert_no_tickets_at_all()

    def test_a_live_heavy_ticket_does_not_hold_up_a_short_job(self):
        path, _ = self.make_ticket(0, os.getpid())
        rc, _, err = self.finish(self.spawn_short("s"))
        self.assertEqual((rc, err), (0, ""), err)
        self.assertTrue(path.exists(), "the short job removed a live heavy ticket")

    def test_a_live_short_ticket_does_not_hold_up_a_heavy_job(self):
        path, _ = self.make_short_ticket(0, os.getpid())
        rc, _, err = self.finish(self.spawn("h"))
        self.assertEqual((rc, err), (0, ""), err)
        self.assertTrue(path.exists(), "the heavy job removed a live short ticket")

    def test_a_waiting_heavy_job_does_not_hold_up_a_short_job(self):
        holder = self.hold()
        h = self.spawn("h")
        self.wait_waiting(h)
        rc, _, err = self.finish(self.spawn_short("s"))
        self.assertEqual((rc, err), (0, ""), err)
        self.stays_unstarted("h", 0.3)
        self.release(holder)
        self.assertEqual(self.finish(h)[0], 0)

    def test_a_waiting_short_job_does_not_hold_up_a_heavy_job(self):
        holder = self.hold(self.short_slot)
        s = self.spawn_short("s")
        self.wait_stderr(s, self.WAIT_SHORT)
        rc, _, err = self.finish(self.spawn("h"))
        self.assertEqual((rc, err), (0, ""), err)
        self.stays_unstarted("s", 0.3)
        self.release(holder)
        self.assertEqual(self.finish(s)[0], 0)

    def test_a_dead_short_ticket_does_not_block_the_short_lane_and_is_removed(self):
        dead, _ = self.make_short_ticket(0, 4242, locked=False)
        rc, _, err = self.finish(self.spawn_short("s"))
        self.assertEqual((rc, err), (0, ""), "the job was not admitted at once")
        self.assertFalse(dead.exists(), "the dead short ticket was left")
        self.assert_no_tickets_at_all()

    def test_a_short_ticket_number_is_above_the_highest_ticket_of_both_lanes(self):
        big = 9 * 10 ** 19
        self.make_ticket(big, os.getpid())   # a live heavy ticket with a number no clock reaches
        holder = self.hold(self.short_slot)
        a = self.spawn_short("a")
        self.wait_stderr(a, self.WAIT_SHORT)
        (name,) = self.short_tickets()
        self.assertGreater(int(name.split(".")[3]), big)
        self.release(holder)
        self.assertEqual(self.finish(a)[0], 0)

    def test_a_heavy_ticket_number_is_above_the_highest_ticket_of_both_lanes(self):
        big = 9 * 10 ** 19
        self.make_short_ticket(big, os.getpid())
        holder = self.hold()
        a = self.spawn("a")
        self.wait_waiting(a)
        (name,) = self.tickets()
        self.assertGreater(int(name.split(".")[3]), big)
        self.release(holder)
        self.assertEqual(self.finish(a)[0], 0)

    # the runner's argv and cap

    def test_the_short_runner_gets_short_and_the_smaller_of_secs_and_120(self):
        for i, (secs, cap) in enumerate((("1", "1"), ("60", "60"), ("119", "119"), ("120", "120"),
                                         ("121", "120"), ("3600", "120"))):
            with self.subTest(secs=secs):
                tag = f"c{i}"
                p = self.spawn(tag, "--expect", "30", secs, "echo", "two words", "-n", "")
                self.assertEqual(self.finish(p)[0], 0)
                self.assertEqual(json.loads(self.wait_row("argv", tag)[2]),
                                 ["short", cap, "echo", "two words", "-n", ""])

    def test_a_heavy_job_is_called_as_today_whatever_expect_says(self):
        for i, rest in enumerate((["90"], ["--expect", "120", "90"], ["--expect", "3600", "3600"])):
            with self.subTest(rest):
                tag = f"r{i}"
                p = self.spawn(tag, *rest, "echo", "x")
                self.assertEqual(self.finish(p)[0], 0)
                self.assertEqual(json.loads(self.wait_row("argv", tag)[2]), ["run", rest[-1], "echo", "x"])

    def test_a_short_job_never_holds_a_heavy_slot_and_a_heavy_job_never_holds_the_short_one(self):
        s = self.spawn_short("s", secs="3600", held=True)   # declared short, allowed to run on to the lane's cap
        self.wait_row("start", "s", 30)
        probe = self.hold()   # the heavy slot is free: it would raise if the short job held it
        self.release(probe)
        self.open_gate("s")
        self.assertEqual(self.finish(s)[0], 0)
        h = self.spawn_held("h")
        self.wait_row("start", "h", 30)
        probe = self.hold(self.short_slot)
        self.release(probe)
        self.open_gate("h")
        self.assertEqual(self.finish(h)[0], 0)

    # --queue-status

    def test_status_of_an_idle_queue_is_two_lines_of_zeros_and_creates_nothing(self):
        before = self.snapshot()
        r = self.status()
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "heavy: running=0 waiting=0\nshort: running=0 waiting=0\n", ""))
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(sorted(before), ["heavy.lock", "stub-runner"], "the test's own directory is not what it was meant to be")

    def test_status_of_slot_files_that_exist_but_are_free_says_not_running_and_leaves_them(self):
        for n in ("heavy.queue", "heavy.queue.short", "heavy.queue.guard"):
            (self.dir / n).touch()
        before = self.snapshot()
        r = self.status()
        self.assertEqual((r.returncode, r.stdout), (0, "heavy: running=0 waiting=0\nshort: running=0 waiting=0\n"))
        self.assertEqual(self.snapshot(), before)

    def test_status_counts_what_runs_and_what_waits_and_changes_nothing(self):
        self.hold()
        self.hold(self.short_slot)
        self.make_ticket(1, 4242)
        self.make_ticket(2, 4243)
        self.make_ticket(3, 4244, locked=False)   # dead: not counted, and not removed
        self.make_short_ticket(1, 4245)
        self.make_short_ticket(2, 4246, locked=False)
        os.symlink(self.dir / "nowhere", self.dir / f"heavy.queue.s.{3:020d}.4247")   # cannot be probed: counts
        before = self.snapshot()
        r = self.status()
        self.assertEqual((r.returncode, r.stderr), (0, ""))
        self.assertEqual(r.stdout, "heavy: running=1 waiting=2\nshort: running=1 waiting=2\n")
        self.assertEqual(self.snapshot(), before, "status changed a file (name, inode, mode, size or time)")
        self.assertTrue((self.dir / f"heavy.queue.t.{3:020d}.4244").exists(), "the dead heavy ticket was removed")
        self.assertTrue((self.dir / f"heavy.queue.s.{2:020d}.4246").exists(), "the dead short ticket was removed")

    def test_status_counts_each_held_heavy_slot(self):
        self.hold()
        self.hold(self.dir / "heavy.queue.2")
        r = self.status(CREWKIT_HEAVY_QUEUE_SLOTS="2")
        self.assertEqual((r.returncode, r.stdout), (0, "heavy: running=2 waiting=0\nshort: running=0 waiting=0\n"))

    def test_status_sees_a_job_that_is_running_in_each_lane(self):
        h = self.spawn_held("h")
        s = self.spawn_short("s", held=True)
        self.wait_row("start", "h", 30)
        self.wait_row("start", "s", 30)
        r = self.status()
        self.assertEqual((r.returncode, r.stdout), (0, "heavy: running=1 waiting=0\nshort: running=1 waiting=0\n"))
        self.open_gate("h")
        self.open_gate("s")
        self.assertEqual(self.finish(h)[0], 0)
        self.assertEqual(self.finish(s)[0], 0)

    def test_status_takes_no_arguments(self):
        for args in (["x"], ["--runner", str(self.runner)], ["60"], ["--expect", "30"], [""]):
            with self.subTest(args):
                r = self.status(*args)
                self.assertEqual((r.returncode, r.stdout), (64, ""))
                self.assertTrue(r.stderr.startswith("heavy_lock: "), r.stderr)

    def test_status_in_a_missing_directory_is_75_with_a_line_and_makes_nothing(self):
        missing = self.dir / "fresh"
        r = self.status(CREWKIT_HEAVY_QUEUE=str(missing / "crew" / "heavy.queue"))
        self.assertEqual((r.returncode, r.stdout), (75, ""))
        self.assertTrue(r.stderr.startswith("heavy_lock: "), r.stderr)
        self.assertFalse(missing.exists(), "status made a directory")


class QueuePath(HomeCase):
    """Where the slot is: heavy.queue in the heavy lock's directory, found the way proof() finds the lock."""

    def queue_path(self, **extra):
        e = {k: v for k, v in os.environ.items()
             if not k.startswith(("CREWKIT_", "BITC")) and k not in ("CI", "GITHUB_ACTIONS")}
        e["HOME"] = "/nonexistent"
        e.update(extra)
        hl = load()
        with mock.patch.dict(os.environ, e, clear=True), \
                mock.patch("pwd.getpwuid", return_value=mock.Mock(pw_dir=str(self.home))):
            return str(hl.queue_path())

    RUNNER = "/nonexistent-dir/runner"   # never run: execv is mocked in queue_here()

    def mocked(self, nohome=False, **extra):
        """The password database's home = self.home (or no entry at all), and a clean environment."""
        e = {k: v for k, v in os.environ.items()
             if not k.startswith(("CREWKIT_", "BITC")) and k not in ("CI", "GITHUB_ACTIONS")}
        e["HOME"] = "/nonexistent"
        e.update(extra)
        stack = contextlib.ExitStack()
        stack.enter_context(mock.patch.dict(os.environ, e, clear=True))
        if nohome:
            stack.enter_context(mock.patch("pwd.getpwuid", side_effect=KeyError("getpwuid(): uid not found")))
        else:
            stack.enter_context(mock.patch("pwd.getpwuid", return_value=mock.Mock(pw_dir=str(self.home))))
        return stack

    def queue_here(self, hl, **extra):
        """hl.queue_main(a plain job) in this process, as the mocked user. execv is mocked (it raises, so a
        refusal that did not happen shows as 127 and the call is recorded): nothing is ever exec'd.
        Returns (exit code, stderr, the execv mock)."""
        err = io.StringIO()
        with self.mocked(**extra), mock.patch("os.execv", side_effect=OSError(2, "mocked")) as ex, \
                contextlib.redirect_stderr(err):
            rc = hl.queue_main(["--runner", self.RUNNER, "60", "job"])
        return rc, err.getvalue(), ex

    def test_without_the_default_crew_dir_the_queue_makes_none_and_refuses(self):
        hl = load()
        with self.mocked():
            with self.assertRaises(hl.QueueError) as cm:
                hl.queue_path()
            self.assertIn("crew", str(cm.exception))
            self.assertEqual(hl.proof(), "no crew state dir: unguarded")   # still unguarded: nothing was made
        self.assertFalse((self.home / ".local").exists())

    def test_without_the_default_crew_dir_the_cli_path_exits_75_and_runs_nothing(self):
        hl = load()
        rc, err, ex = self.queue_here(hl)
        self.assertEqual(rc, 75, err)
        self.assertTrue(err.startswith("heavy_lock: "), err)
        self.assertIn("crew", err)
        ex.assert_not_called()
        self.assertFalse((self.home / ".local").exists(), "the queue made a directory")

    def test_a_failed_lookup_is_a_refusal_with_its_reason_never_the_default(self):
        self.state.mkdir(parents=True)   # the default slot would be usable: the refusal is the lookup's
        hl = load()
        reason = "the heavy_lock settings lookup failed: a test reason"
        with mock.patch.object(hl, "configured_lock", return_value=(None, reason)):
            with self.mocked():
                with self.assertRaises(hl.QueueError) as cm:
                    hl.queue_path()
            self.assertIn(reason, str(cm.exception))
            rc, err, ex = self.queue_here(hl)
        self.assertEqual(rc, 75, err)
        self.assertIn(reason, err)
        ex.assert_not_called()
        self.assertFalse((self.state / "heavy.queue").exists(), "the default slot was used")

    def test_a_real_bad_setting_is_a_refusal_never_the_default(self):
        # A user settings file that is writable by others: configured_lock() reports it, and so must the queue.
        self.state.mkdir(parents=True)
        x = self.home / "x"
        x.mkdir()
        self.setting(f"heavy_lock: {x / 'heavy.lock'}")
        (self.home / ".claude" / "crewkit.md").chmod(0o666)
        hl = load()
        with self.mocked():
            with self.assertRaises(hl.QueueError) as cm:
                hl.queue_path()
        self.assertIn("writable", str(cm.exception))
        rc, err, ex = self.queue_here(hl)
        self.assertEqual(rc, 75, err)
        ex.assert_not_called()
        self.assertFalse((self.state / "heavy.queue").exists())

    def test_no_home_is_a_refusal(self):
        hl = load()
        with self.mocked(nohome=True):
            with self.assertRaises(hl.QueueError):
                hl.queue_path()

    def test_a_configured_lock_named_heavy_queue_makes_the_slot_the_lock_and_is_refused(self):
        x = self.home / "x"
        x.mkdir()
        hl = load()
        with mock.patch.object(hl, "configured_lock", return_value=(str(x / "heavy.queue"), None)):
            rc, err, ex = self.queue_here(hl)
        self.assertEqual(rc, 75, err)
        self.assertTrue(err.startswith("heavy_lock: "), err)
        ex.assert_not_called()

    def test_a_slot_of_another_owner_is_refused(self):
        slot = self.home / "heavy.queue"
        slot.touch()
        hl = load()
        with mock.patch("os.getuid", return_value=os.getuid() + 1):
            with self.assertRaises(hl.QueueError) as cm:
                hl.open_slot(str(slot))
        self.assertIn("of yours", str(cm.exception))

    def test_the_default_slot_is_beside_the_default_lock_from_the_password_database_not_HOME(self):
        self.state.mkdir(parents=True)   # the queue makes no directory: it must exist
        decoy = pathlib.Path(tempfile.mkdtemp())
        self.assertEqual(self.queue_path(HOME=str(decoy)), str(self.state / "heavy.queue"))

    def test_the_setting_moves_the_slot_with_the_lock(self):
        x = self.home / "x"
        x.mkdir()
        (x / "heavy.lock").touch()
        self.setting(f"heavy_lock: {x / 'heavy.lock'}")
        self.assertEqual(self.queue_path(), str(x / "heavy.queue"))

    def test_the_test_seam_names_the_slot_only_with_the_test_flag(self):
        seam = str(self.home / "seam" / "heavy.queue")
        self.assertEqual(self.queue_path(CREWKIT_HEAVY_LOCK_TEST="1", CREWKIT_HEAVY_QUEUE=seam), seam)

    def test_the_seam_is_ignored_without_the_test_flag(self):
        seam = str(self.home / "seam" / "heavy.queue")
        self.state.mkdir(parents=True)   # the queue makes no directory: it must exist
        for flag in (None, "0", ""):
            with self.subTest(flag):
                extra = {"CREWKIT_HEAVY_QUEUE": seam}
                if flag is not None:
                    extra["CREWKIT_HEAVY_LOCK_TEST"] = flag
                self.assertEqual(self.queue_path(**extra), str(self.state / "heavy.queue"))


# Runs tools/heavy_lock.py as __main__ in a child whose password database says the home is FAKE_HOME (the
# real home is never read), and, with FAKE_BASH_FAILS, with the settings lookup's shell replaced by one
# that always exits 1 (the only way to fail a lookup on demand without touching lib/settings.sh).
CLI_WRAP = """\
import os, pwd, sys, types
home = os.environ["FAKE_HOME"]
pwd.getpwuid = lambda uid: types.SimpleNamespace(pw_dir=home)
path = sys.argv[1]
src = open(path).read()
if os.environ.get("FAKE_BASH_FAILS"):
    assert 'BASH = "/bin/bash"' in src
    src = src.replace('BASH = "/bin/bash"', 'BASH = "/bin/false"')
sys.argv = [path] + sys.argv[2:]
exec(compile(src, path, "exec"), {"__name__": "__main__", "__file__": path})
"""

# A runner for those runs: it logs whether SIGCHLD is at its default in the runner, then its argv.
CLI_RUNNER = """#!%(py)s
import os, signal, sys
with open(os.environ["RUNNER_LOG"], "a") as f:
    f.write(" ".join(["dfl" if signal.getsignal(signal.SIGCHLD) == signal.SIG_DFL else "other"] + sys.argv[1:]) + "\\n")
"""


class CliWrapped(HomeCase):
    """The command line (`heavy_lock.py`, `--queue`, `--queue-status`) as another process, in a fake home:
    where bitc's state decides, and SIGCHLD ignored by whoever started it (the kernel then reaps children
    itself and subprocess reads every exit code as 0, so a failed settings lookup looks like "no setting")."""

    def setUp(self):
        super().setUp()
        self.runner = self.home / "runner"
        self.runner.write_text(CLI_RUNNER % {"py": sys.executable})
        self.runner.chmod(0o755)
        self.log = self.home / "runner.log"

    def run_cli(self, *argv, ignore_children=False, bash_fails=False, **extra):
        e = {k: v for k, v in os.environ.items()
             if not k.startswith(("CREWKIT_", "BITC")) and k not in ("CI", "GITHUB_ACTIONS")}
        e.update(HOME=str(self.home), FAKE_HOME=str(self.home), RUNNER_LOG=str(self.log))
        if bash_fails:
            e["FAKE_BASH_FAILS"] = "1"
        e.update(extra)

        def ignore():
            signal.signal(signal.SIGCHLD, signal.SIG_IGN)   # in the child only; it survives the exec
        return subprocess.run([sys.executable, "-I", "-c", CLI_WRAP, str(HEAVY), *argv], env=e, capture_output=True,
                              text=True, timeout=30, preexec_fn=ignore if ignore_children else None)

    def lines(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    # ---- A1 through the command line ----

    def test_the_check_refuses_where_only_bitcs_state_dir_exists(self):
        (self.home / ".local" / "state" / "bitc").mkdir(parents=True)
        r = self.run_cli()
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("heavyq.sh", r.stderr)

    def test_the_check_refuses_where_only_bitcs_host_file_exists(self):
        (self.home / ".config" / "bitc").mkdir(parents=True)
        (self.home / ".config" / "bitc" / "bitc.toml").write_text("")
        r = self.run_cli()
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("heavyq.sh", r.stderr)

    def test_the_check_passes_unguarded_where_none_of_the_three_exists(self):   # passes on the old code too: the unchanged rule
        r = self.run_cli()
        self.assertEqual((r.returncode, r.stderr), (0, ""))

    def test_the_check_with_a_bitc_job_that_cannot_be_checked_refuses_with_the_reason(self):
        r = self.run_cli(BITC_JOB="deadbeef")
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("; bitc: ", r.stderr)

    # ---- A6: SIGCHLD ----

    def test_a_failed_settings_lookup_still_refuses_the_check_when_sigchld_is_ignored(self):
        self.setting("heavy_lock:")   # the key is there, so the lookup runs
        for ignore in (False, True):
            with self.subTest(sigchld_ignored=ignore):
                r = self.run_cli(ignore_children=ignore, bash_fails=True)
                self.assertEqual(r.returncode, 1, r.stderr)
                self.assertIn("settings lookup failed", r.stderr)

    def test_a_failed_settings_lookup_still_refuses_the_queue_when_sigchld_is_ignored(self):
        self.state.mkdir(parents=True)   # the default slot would be usable: the refusal is the lookup's
        self.setting("heavy_lock:")
        for ignore in (False, True):
            with self.subTest(sigchld_ignored=ignore):
                r = self.run_cli("--queue", "--runner", str(self.runner), "60", "job", ignore_children=ignore, bash_fails=True)
                self.assertEqual(r.returncode, 75, r.stderr)
                self.assertTrue(r.stderr.startswith("heavy_lock: "), r.stderr)
                self.assertIn("settings lookup failed", r.stderr)
                self.assertEqual(self.lines(), [], "the runner ran")

    def test_a_failed_settings_lookup_still_refuses_the_status_when_sigchld_is_ignored(self):
        self.state.mkdir(parents=True)
        self.setting("heavy_lock:")
        for ignore in (False, True):
            with self.subTest(sigchld_ignored=ignore):
                r = self.run_cli("--queue-status", ignore_children=ignore, bash_fails=True)
                self.assertEqual((r.returncode, r.stdout), (75, ""), r.stderr)
                self.assertTrue(r.stderr.startswith("heavy_lock: "), r.stderr)
                self.assertIn("settings lookup failed", r.stderr)

    def test_the_runner_the_queue_starts_has_sigchld_at_its_default(self):
        self.state.mkdir(parents=True)
        with self.subTest("heavy"):
            r = self.run_cli("--queue", "--runner", str(self.runner), "60", "job", ignore_children=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(self.lines()[-1:], ["dfl run 60 job"])
        with self.subTest("short"):
            r = self.run_cli("--queue", "--runner", str(self.runner), "--expect", "30", "60", "job", ignore_children=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(self.lines()[-1:], ["dfl short 60 job"])


class HeavyqAdviceText(unittest.TestCase):
    """No advice says that a run through a wrapper of your own (here `heavyq.sh`) is shared."""

    def test_the_docstring_does_not_say_heavyq_runs_more_than_one_at_once(self):
        doc = (ROOT / "tools" / "heavy_lock.py").read_text().split('"""')[1]
        lines = [ln for ln in doc.splitlines() if ln.strip().startswith("heavyq.sh <secs> <command>")]
        self.assertEqual(len(lines), 1, lines)
        self.assertNotIn("more than one at once", lines[0])

    def test_the_testing_doc_does_not_say_heavyq_holds_the_lock_shared(self):
        text = " ".join((ROOT / "docs" / "testing.md").read_text().split())
        self.assertNotIn("heavyq.sh <secs> …`, which holds the lock shared", text)
        self.assertIn("heavyq.sh <secs> …`", text)


if __name__ == "__main__":
    unittest.main()
