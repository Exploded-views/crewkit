"""Tests for tools/signal_scope.py: a process that confines itself can signal only itself and what it
starts later (Linux Landlock signal scope, ABI 6 or later).

HARD RULE for every test here: no real signal to -1, 0 or 1 or to any pid the test did not start.
Containment is proved with signal 0 only (it delivers nothing); the one real signal is KILL to a
confined child the test itself forked."""
import ctypes
import errno
import fcntl
import importlib.util
import json
import os
import pathlib
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parent.parent
TOOL = ROOT / "tools" / "signal_scope.py"
sys.path.insert(0, str(TOOL.parent))
import safe_kill  # noqa: E402  (the direct os.kill calls in this file's own code; not Popen.kill or code in strings)
import signal_scope  # noqa: E402

# On Linux a missing scope must fail these tests, so they skip only elsewhere.
linux_only = unittest.skipUnless(sys.platform == "linux", "Landlock signal scope is Linux only")

PARENT = 4242  # a pid the mocked tests pretend is the parent; os.kill is always mocked there


def load_tests_module(name):
    """A sibling test module by path (tests/ is not a package): its fixtures, not its tests."""
    path = ROOT / "tests" / f"{name}.py"
    loaded = importlib.util.spec_from_file_location(f"{name}_fixtures", path)
    module = importlib.util.module_from_spec(loaded)
    loaded.loader.exec_module(module)
    return module


def probe(pid):
    """Signal 0 to PID: 'allowed', 'refused' (the scope) or 'gone'."""
    try:
        safe_kill.kill_process(pid, 0)
        return "allowed"
    except PermissionError:
        return "refused"
    except ProcessLookupError:
        return "gone"


def in_child(fn):
    """Run FN in a forked child and return {'ok': its value} or {'error': text}. The child always
    leaves with os._exit; a child that dies without reporting is an error, not a pass."""
    r, w = os.pipe()
    pid = os.fork()
    if pid == 0:
        try:
            os.close(r)
            try:
                out = {"ok": fn()}
            except BaseException as e:  # noqa: BLE001
                out = {"error": f"{type(e).__name__}: {e}"}
            os.write(w, json.dumps(out).encode())
        finally:
            os._exit(0)
    os.close(w)
    data = b""
    while True:
        chunk = os.read(r, 65536)
        if not chunk:
            break
        data += chunk
    os.close(r)
    os.waitpid(pid, 0)
    return json.loads(data) if data else {"error": "the child died without reporting"}


def child_raises(fn):
    """In a forked child: {'ok': the ScopeError message FN raised, or None when it raised nothing}."""
    def run():
        try:
            fn()
        except signal_scope.ScopeError as e:
            return str(e)
        return None
    return in_child(run)


class Sleeper(unittest.TestCase):
    """A process the test starts, outside any scope: the thing a confined child must not reach."""

    def setUp(self):
        self.sleeper = subprocess.Popen(["sleep", "120"])
        self.addCleanup(self.stop_sleeper)

    def stop_sleeper(self):
        self.sleeper.kill()  # by the exact Popen handle
        self.sleeper.wait()


@linux_only
class Confined(Sleeper):
    def test_a_confined_child_cannot_signal_outside_but_can_signal_itself_and_its_own_child(self):
        outside = self.sleeper.pid

        def child():
            parent = os.getppid()
            signal_scope.confine(parent)
            r, w = os.pipe()
            g = os.fork()
            if g == 0:
                os.close(w)
                os.read(r, 1)
                os._exit(0)
            os.close(r)
            res = {"parent": probe(parent), "sleeper": probe(outside),
                   "own_child": probe(g), "self": probe(os.getpid())}
            os.close(w)
            os.waitpid(g, 0)
            return res

        self.assertEqual(in_child(child), {"ok": {"parent": "refused", "sleeper": "refused",
                                                  "own_child": "allowed", "self": "allowed"}})

    def test_the_parent_can_still_end_a_confined_child(self):
        r, w = os.pipe()
        pid = os.fork()
        if pid == 0:
            try:
                os.close(r)
                try:
                    signal_scope.confine(os.getppid())
                    msg = "ready:" + probe(os.getppid())
                except BaseException as e:  # noqa: BLE001
                    msg = f"error:{type(e).__name__}: {e}"
                os.write(w, msg.encode())
                time.sleep(120)
            finally:
                os._exit(0)
        os.close(w)

        reaped = []

        def reap():
            if reaped:  # already waited for: the pid may belong to someone else now
                return
            try:
                safe_kill.kill_process(pid, signal.SIGKILL)  # the child this test forked, not yet reaped
            except ProcessLookupError:
                pass
            os.waitpid(pid, 0)
            reaped.append(pid)
        self.addCleanup(reap)
        got = os.read(r, 200)
        os.close(r)
        self.assertEqual(got, b"ready:refused")
        self.assertEqual(probe(pid), "allowed")
        safe_kill.kill_process(pid, signal.SIGKILL)
        _, status = os.waitpid(pid, 0)
        reaped.append(pid)
        self.assertTrue(os.WIFSIGNALED(status) and os.WTERMSIG(status) == signal.SIGKILL, status)

    def test_a_confined_child_can_confine_its_own_child_which_cannot_reach_it(self):
        def child():
            top = os.getppid()
            signal_scope.confine(top)
            me = os.getpid()

            def grandchild():
                signal_scope.confine(os.getppid())
                return {"child": probe(me), "top": probe(top), "self": probe(os.getpid())}
            return in_child(grandchild)

        self.assertEqual(in_child(child), {"ok": {"ok": {"child": "refused", "top": "refused",
                                                          "self": "allowed"}}})

    def test_confine_failures_in_a_real_child(self):
        for name, fn in (("a pid that is not the parent", lambda: signal_scope.confine(os.getpid())),
                         ("parent 1", lambda: signal_scope.confine(1)),
                         ("a bool", lambda: signal_scope.confine(True))):
            with self.subTest(name):
                res = child_raises(fn)
                self.assertIsInstance(res.get("ok"), str, res)
                self.assertTrue(res["ok"], res)


class FakeLibc:
    """Stands in for libc: records each call and fails the ones asked for."""

    def __init__(self, version=6, create_errno=0, prctl_errno=0, restrict_errno=0):
        self.version = version
        self.errno = {"create": create_errno, "prctl": prctl_errno, "restrict": restrict_errno}
        self.calls = []
        self.fds = []

    @staticmethod
    def val(a):
        return getattr(a, "value", a)

    def fail(self, step):
        ctypes.set_errno(self.errno[step])
        return -1

    def syscall(self, nr, *args):
        args = [self.val(a) for a in args]
        if nr == 444:
            if args[0] is None:
                return self.version
            self.calls.append(("create", bytes(args[0]), args[1], args[2]))
            if self.errno["create"]:
                return self.fail("create")
            fd = os.open(os.devnull, os.O_RDONLY)
            self.fds.append(fd)
            return fd
        if nr == 446:
            self.calls.append(("restrict", args[0], args[1]))
            if self.errno["restrict"]:
                return self.fail("restrict")
            return 0
        raise AssertionError(f"unexpected syscall {nr}")

    def prctl(self, *args):
        self.calls.append(("prctl", tuple(self.val(a) for a in args)))
        if self.errno["prctl"]:
            return self.fail("prctl")
        return 0

    def names(self):
        return [c[0] for c in self.calls]

    def close_all(self):
        for fd in self.fds:
            try:
                os.close(fd)
            except OSError:
                pass


class Mocked(unittest.TestCase):
    """confine() with abi, libc, os.kill and os.getppid mocked: nothing here is ever restricted
    and os.kill is only ever called with signal 0."""

    def run_confine(self, parent=PARENT, kills=(None, PermissionError(errno.EPERM, "scope")), getppid=PARENT,
                    abi_version=6, platform=None, **fake):
        libc = FakeLibc(**fake)
        self.addCleanup(libc.close_all)
        patches = [mock.patch.object(signal_scope, "abi", return_value=abi_version),
                   mock.patch.object(signal_scope, "libc", libc),
                   mock.patch.object(signal_scope.os, "getppid", return_value=getppid)]
        if platform:
            patches.append(mock.patch.object(signal_scope.sys, "platform", platform))
        kill = mock.patch.object(signal_scope.os, "kill", side_effect=list(kills))
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        k = kill.start()
        self.addCleanup(kill.stop)
        err = None
        try:
            signal_scope.confine(parent)
        except signal_scope.ScopeError as e:
            err = e
        for c in k.call_args_list:
            self.assertEqual(c.args[1], 0, f"os.kill was called with a real signal: {c}")
            self.assertEqual(c.args[0], PARENT, f"os.kill was called on pid {c.args[0]}")
        return err, libc, k

    def test_scope_error_is_an_exception_whose_message_is_the_reason(self):
        self.assertTrue(issubclass(signal_scope.ScopeError, Exception))

    def test_a_good_confine_creates_sets_no_new_privs_restricts_and_proves_it_in_that_order(self):
        err, libc, k = self.run_confine()
        self.assertIsNone(err)
        self.assertEqual(libc.names(), ["create", "prctl", "restrict"])
        create, prctl, restrict = libc.calls
        self.assertEqual(create[1], struct.pack("QQQ", 0, 0, 1 << 1))  # only the signal scope
        self.assertEqual((create[2], create[3]), (24, 0))
        self.assertEqual(prctl[1], (38, 1, 0, 0, 0))  # PR_SET_NO_NEW_PRIVS
        self.assertEqual(restrict[1:], (libc.fds[0], 0))
        self.assertEqual([c.args for c in k.call_args_list], [(PARENT, 0), (PARENT, 0)])
        for fd in libc.fds:
            with self.assertRaises(OSError):
                os.fstat(fd)  # the ruleset fd was closed

    def test_a_parent_that_is_not_a_real_int_above_one_equal_to_getppid_is_refused_before_anything(self):
        cases = [("not the parent", 4243, PARENT), ("zero", 0, 0), ("one", 1, 1), ("minus one", -1, -1),
                 ("a bool", True, 1), ("a float", 4242.0, PARENT), ("a string", "4242", PARENT),
                 ("None", None, PARENT), ("a mock", mock.Mock(), PARENT)]
        for name, parent, getppid in cases:
            with self.subTest(name):
                err, libc, k = self.run_confine(parent=parent, getppid=getppid, kills=())
                self.assertIsInstance(err, signal_scope.ScopeError)
                self.assertTrue(str(err))
                self.assertEqual(k.call_count, 0)
                self.assertEqual(libc.calls, [])

    def test_a_detached_start_says_so(self):
        err, _, _ = self.run_confine(parent=1, getppid=1, kills=())
        self.assertIn("detached", str(err).lower())

    def test_a_parent_that_cannot_be_signalled_first_proves_nothing(self):
        for name, exc in (("gone", ProcessLookupError(errno.ESRCH, "no")),
                          ("not allowed", PermissionError(errno.EPERM, "no"))):
            with self.subTest(name):
                err, libc, k = self.run_confine(kills=[exc])
                self.assertIsInstance(err, signal_scope.ScopeError)
                self.assertIn("prove nothing", str(err))
                self.assertEqual(libc.calls, [])
                self.assertEqual(k.call_count, 1)

    def test_abi_5_is_refused_and_names_both_versions(self):
        err, libc, k = self.run_confine(abi_version=5, kills=[None])
        self.assertIsInstance(err, signal_scope.ScopeError)
        self.assertRegex(str(err), r"\b5\b")
        self.assertRegex(str(err), r"\b6\b")
        self.assertEqual(libc.calls, [])

    def test_no_landlock_at_all_says_why(self):
        err, libc, _ = self.run_confine(abi_version=0, kills=[None])
        self.assertIsInstance(err, signal_scope.ScopeError)
        self.assertIn("Landlock", str(err))
        self.assertEqual(libc.calls, [])

    def test_macos_says_why_and_what_to_do(self):
        err, libc, _ = self.run_confine(abi_version=0, kills=[None], platform="darwin")
        self.assertIsInstance(err, signal_scope.ScopeError)
        for word in ("macOS", "Linux", "6.12"):
            self.assertIn(word, str(err))
        self.assertEqual(libc.calls, [])

    def confine_without_libc(self, platform=None):
        """confine() where libc could not be loaded; abi() must not be reached on Linux."""
        patches = [mock.patch.object(signal_scope, "libc", None),
                   mock.patch.object(signal_scope, "_LOAD_ERROR", "ImportError: no _ctypes, test"),
                   mock.patch.object(signal_scope.os, "getppid", return_value=PARENT)]
        if platform:
            patches.append(mock.patch.object(signal_scope.sys, "platform", platform))
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        with mock.patch.object(signal_scope.os, "kill", side_effect=[None]) as k:
            with self.assertRaises(signal_scope.ScopeError) as cm:
                signal_scope.confine(PARENT)
        self.assertEqual([c.args for c in k.call_args_list], [(PARENT, 0)])
        return str(cm.exception)

    @linux_only
    def test_a_libc_that_could_not_be_loaded_is_a_reason_with_the_exceptions_text(self):
        with mock.patch.object(signal_scope, "abi", side_effect=AssertionError("abi() reached before the libc check")):
            self.assertIn("no _ctypes, test", self.confine_without_libc())

    def test_a_mac_without_ctypes_still_gets_the_macos_reason(self):
        msg = self.confine_without_libc(platform="darwin")
        self.assertIn("macOS", msg)
        self.assertNotIn("no _ctypes", msg)

    def test_a_ruleset_failure_names_the_step_and_errno_and_goes_no_further(self):
        err, libc, _ = self.run_confine(kills=[None], create_errno=errno.EACCES)
        self.assertIsInstance(err, signal_scope.ScopeError)
        self.assertIn("landlock_create_ruleset", str(err))
        self.assertIn(f"errno {errno.EACCES}", str(err))
        self.assertEqual(libc.names(), ["create"])

    def test_a_prctl_failure_names_the_step_and_errno_and_does_not_restrict(self):
        err, libc, _ = self.run_confine(kills=[None], prctl_errno=errno.EBUSY)
        self.assertIsInstance(err, signal_scope.ScopeError)
        self.assertIn("PR_SET_NO_NEW_PRIVS", str(err))
        self.assertIn(f"errno {errno.EBUSY}", str(err))
        self.assertNotIn("restrict", libc.names())
        for fd in libc.fds:
            with self.assertRaises(OSError):
                os.fstat(fd)  # the ruleset fd is closed on the failure path too

    def test_a_restrict_failure_names_the_step_and_errno(self):
        err, libc, k = self.run_confine(kills=[None], restrict_errno=errno.EINVAL)
        self.assertIsInstance(err, signal_scope.ScopeError)
        self.assertIn("landlock_restrict_self", str(err))
        self.assertIn(f"errno {errno.EINVAL}", str(err))
        self.assertEqual(k.call_count, 1)  # no proof after a failed restrict
        for fd in libc.fds:
            with self.assertRaises(OSError):
                os.fstat(fd)

    def test_a_restrict_that_succeeds_but_does_nothing_is_caught_by_the_proof(self):
        err, libc, k = self.run_confine(kills=[None, None])
        self.assertIsInstance(err, signal_scope.ScopeError)
        self.assertIn("not in force", str(err))
        self.assertEqual(libc.names(), ["create", "prctl", "restrict"])
        self.assertEqual(k.call_count, 2)

    def test_a_proof_that_fails_some_other_way_is_not_a_proof(self):
        err, _, _ = self.run_confine(kills=[None, ProcessLookupError(errno.ESRCH, "gone")])
        self.assertIsInstance(err, signal_scope.ScopeError)

    @unittest.skipUnless(sys.platform == "linux" and os.uname().machine in ("x86_64", "aarch64"),
                         "the syscall numbers are known for x86_64 and aarch64 Linux")
    def test_abi_reads_the_version_and_is_zero_when_the_syscall_fails(self):
        for version, want in ((6, 6), (7, 7), (-1, 0)):
            with self.subTest(version):
                fake = FakeLibc(version=version)
                if version < 0:
                    fake.syscall = lambda nr, *a: (ctypes.set_errno(errno.ENOSYS), -1)[1]
                with mock.patch.object(signal_scope, "libc", fake):
                    self.assertEqual(signal_scope.abi(), want)

    def test_abi_is_zero_off_linux_without_touching_libc(self):
        fake = FakeLibc()
        with mock.patch.object(signal_scope, "libc", fake), mock.patch.object(signal_scope.sys, "platform", "darwin"):
            self.assertEqual(signal_scope.abi(), 0)
        self.assertEqual(fake.calls, [])


@linux_only
class Refusal(Sleeper):
    def test_none_when_containment_works(self):
        self.assertIsNone(signal_scope.refusal_reason())

    def test_the_reason_when_libc_could_not_be_loaded(self):
        with mock.patch.object(signal_scope, "libc", None), \
                mock.patch.object(signal_scope, "_LOAD_ERROR", "ImportError: no _ctypes, test"):
            reason = signal_scope.refusal_reason()
        self.assertIn("no _ctypes, test", reason)

    def reaped_elsewhere(self):
        """os.waitpid as it is with SIGCHLD ignored: the child is gone (waited for here, so no zombie)
        and the call raises ChildProcessError."""
        real = os.waitpid

        def waitpid(pid, flags):
            real(pid, flags)
            raise ChildProcessError(errno.ECHILD, "No child processes")
        return mock.patch.object(signal_scope.os, "waitpid", side_effect=waitpid)

    def test_a_check_child_reaped_by_the_kernel_is_decided_by_what_it_reported(self):
        with self.reaped_elsewhere():
            self.assertIsNone(signal_scope.refusal_reason())
        with self.reaped_elsewhere(), mock.patch.object(
                signal_scope, "confine", side_effect=signal_scope.ScopeError("no scope, test")):
            self.assertIn("no scope, test", signal_scope.refusal_reason())

    def test_a_silent_check_child_reaped_by_the_kernel_is_a_refusal_never_a_pass(self):
        with self.reaped_elsewhere(), mock.patch.object(signal_scope, "confine", side_effect=lambda p: os._exit(7)):
            reason = signal_scope.refusal_reason()
        self.assertIsInstance(reason, str)
        self.assertTrue(reason)

    def test_the_reason_when_confine_fails(self):
        with mock.patch.object(signal_scope, "confine", side_effect=signal_scope.ScopeError("no scope, test")):
            reason = signal_scope.refusal_reason()
        self.assertIn("no scope, test", reason)

    def test_a_child_that_dies_without_reporting_is_a_reason(self):
        for name, how in (("_exit", lambda p: os._exit(7)), ("SystemExit", lambda p: sys.exit(0)),
                          ("other error", lambda p: 1 / 0)):
            with self.subTest(name):
                with mock.patch.object(signal_scope, "confine", side_effect=how):
                    reason = signal_scope.refusal_reason()
                self.assertIsInstance(reason, str)
                self.assertTrue(reason)

    def test_refusal_reason_does_not_confine_this_process(self):
        signal_scope.refusal_reason()
        self.assertEqual(probe(self.sleeper.pid), "allowed")

    def test_preexec_returns_a_function_that_confines_to_the_pid_that_asked(self):
        seen = []
        with mock.patch.object(signal_scope, "confine", side_effect=seen.append):
            fn = signal_scope.preexec()
            self.assertTrue(callable(fn))
            fn()
        self.assertEqual(seen, [os.getpid()])

    def test_a_suite_started_with_preexec_is_confined(self):
        code = ("import os,sys\n"
                "def p(pid):\n"
                "    try:\n        os.kill(pid, 0); return 'allowed'\n"
                "    except PermissionError: return 'refused'\n"
                "print(p(os.getppid()), p(int(sys.argv[1])))\n")
        r = subprocess.run([sys.executable, "-c", code, str(self.sleeper.pid)], capture_output=True, text=True,
                           preexec_fn=signal_scope.preexec())
        self.assertEqual(r.stdout.split(), ["refused", "refused"], r.stderr)

    def test_a_refusal_in_preexec_means_the_suite_never_starts(self):
        marker = pathlib.Path(tempfile.mkdtemp()) / "ran"
        self.addCleanup(shutil.rmtree, marker.parent, True)
        fn = signal_scope.preexec()
        with mock.patch.object(signal_scope, "confine", side_effect=signal_scope.ScopeError("refused for the test")):
            with self.assertRaises(subprocess.SubprocessError):
                subprocess.run([sys.executable, "-c", f"open({str(marker)!r}, 'w')"], preexec_fn=fn)
        self.assertFalse(marker.exists())


# Run the launcher as if the machine could not confine: libc has no calls to make, the parent is 1,
# or the platform is macOS. The script is run by runpy, so it is the real file.
FORCE = """
import os, runpy, sys
mode, script = sys.argv[1], sys.argv[2]
if mode == "noctypes":
    sys.modules["_ctypes"] = None  # before anything imports ctypes: `import ctypes` then fails
else:
    import ctypes
class Dead:
    def syscall(self, *a):
        ctypes.set_errno(38)
        return -1
    def prctl(self, *a):
        ctypes.set_errno(1)
        return -1
def boom(*a, **k):
    raise RuntimeError("fork boom")
if mode == "noscope":
    ctypes.CDLL = lambda *a, **k: Dead()
elif mode == "detached":
    os.getppid = lambda: 1
elif mode == "darwin":
    sys.platform = "darwin"
elif mode == "checkboom":
    os.fork = boom
elif mode in ("envboom", "darwin-noenv"):
    import builtins
    real_open = builtins.open
    def fake_open(path, *a, **k):
        if path == "/proc/self/environ":
            raise RuntimeError("boom") if mode == "envboom" else PermissionError(13, "no")
        return real_open(path, *a, **k)
    builtins.open = fake_open
    if mode == "darwin-noenv":
        sys.platform = "darwin"
sys.argv = [script] + sys.argv[3:]
runpy.run_path(script, run_name="__main__")
"""
TOUCH = "import sys; open(sys.argv[1], 'w').close()"
PROBE_CODE = ("import os,sys\n"
              "def p(pid):\n"
              "    try:\n        os.kill(pid, 0); return 'allowed'\n"
              "    except PermissionError: return 'refused'\n")


class Command(Sleeper):
    def setUp(self):
        super().setUp()
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)

    @staticmethod
    def defaults(kw):
        if "stderr" in kw or "preexec_fn" in kw:  # the test sets up stderr itself: only stdout is captured
            kw.setdefault("stdout", subprocess.PIPE)
        else:
            kw.setdefault("capture_output", True)
        kw.setdefault("text", True)
        kw.setdefault("timeout", 60)
        return kw

    def launch(self, *args, **kw):
        return subprocess.run([sys.executable, "-I", str(TOOL), *args], **self.defaults(kw))

    def forced(self, mode, *args, **kw):
        return subprocess.run([sys.executable, "-I", "-c", FORCE, mode, str(TOOL), *args], **self.defaults(kw))

    @linux_only
    def test_check_passes_where_the_scope_works(self):
        r = self.launch("--check")
        self.assertEqual((r.returncode, r.stderr), (0, ""))

    @linux_only
    def test_the_command_runs_confined_and_its_exit_code_comes_through(self):
        code = PROBE_CODE + "print(p(os.getppid()), p(int(sys.argv[1])))\nsys.exit(9)\n"
        r = self.launch("--", sys.executable, "-c", code, str(self.sleeper.pid))
        self.assertEqual(r.stdout.split(), ["refused", "refused"], r.stderr)
        self.assertEqual(r.returncode, 9)

    @linux_only
    def test_an_exit_code_of_the_command_passes_through(self):
        for code in (0, 1, 2, 75, 97, 130):
            with self.subTest(code):
                self.assertEqual(self.launch("--", "sh", "-c", f"exit {code}").returncode, code)

    @linux_only
    def test_a_command_that_kills_itself_shows_as_that_signal(self):
        r = self.launch("--", "sh", "-c", "kill -KILL $$")  # its own pid
        self.assertEqual(r.returncode, -signal.SIGKILL)

    def assert_not_contained(self, r, marker):
        self.assertEqual(signal_scope.NOT_CONTAINED, 97)
        self.assertEqual(r.returncode, 97, r.stderr)
        lines = r.stderr.strip().splitlines()
        self.assertTrue(lines and lines[-1].startswith("signal_scope: not contained: "), r.stderr)
        self.assertFalse(marker.exists(), "the command ran although it was not contained")

    @linux_only
    def test_a_refusal_is_97_with_the_reason_and_the_command_never_runs(self):
        marker = self.tmp / "ran"
        r = self.forced("noscope", "--", sys.executable, "-c", TOUCH, str(marker))
        self.assert_not_contained(r, marker)

    @linux_only
    def test_check_refused_is_97_with_the_reason_on_stderr(self):
        r = self.forced("noscope", "--check")
        self.assert_not_contained(r, self.tmp / "none")
        self.assertEqual(r.stdout, "")

    @linux_only
    def test_a_detached_start_is_refused_and_says_so(self):
        marker = self.tmp / "ran"
        r = self.forced("detached", "--", sys.executable, "-c", TOUCH, str(marker))
        self.assert_not_contained(r, marker)
        self.assertIn("detached", r.stderr.lower())

    @linux_only
    def test_macos_is_refused_with_why_and_what_to_do(self):
        marker = self.tmp / "ran"
        r = self.forced("darwin", "--", sys.executable, "-c", TOUCH, str(marker))
        self.assert_not_contained(r, marker)
        for word in ("macOS", "Linux", "6.12"):
            self.assertIn(word, r.stderr)

    @linux_only
    def test_the_platform_reason_comes_before_the_environment_one(self):
        # On a Mac there is no /proc: the scope is set first, so the reason is the macOS one.
        marker = self.tmp / "ran"
        r = self.forced("darwin-noenv", "--", sys.executable, "-c", TOUCH, str(marker))
        self.assert_not_contained(r, marker)
        self.assertIn("macOS", r.stderr)
        self.assertNotIn("/proc/self/environ", r.stderr)

    @linux_only
    def test_an_unexpected_error_before_the_exec_is_97_and_the_command_never_runs(self):
        marker = self.tmp / "ran"
        r = self.forced("envboom", "--", sys.executable, "-c", TOUCH, str(marker))
        self.assert_not_contained(r, marker)
        self.assertIn("boom", r.stderr)

    @unittest.skipUnless(os.path.exists("/dev/full"), "needs /dev/full")
    @linux_only
    def test_a_refusal_is_97_even_when_stderr_is_full_or_closed(self):
        marker = self.tmp / "ran"
        touch = [sys.executable, "-c", TOUCH, str(marker)]
        with open("/dev/full", "w") as full:
            r = self.forced("noscope", "--", *touch, stderr=full)
        self.assertEqual(r.returncode, 97, "stderr on /dev/full")
        self.assertFalse(marker.exists())
        r = self.forced("noscope", "--", *touch, preexec_fn=lambda: os.close(2))  # no stderr at all
        self.assertEqual(r.returncode, 97, "stderr closed")
        self.assertFalse(marker.exists())
        with open("/dev/full", "w") as full:
            r = self.forced("noscope", "--check", stderr=full)
        self.assertEqual(r.returncode, 97, "--check with stderr on /dev/full")
        with open("/dev/full", "w") as full:
            r = self.forced("envboom", "--", *touch, stderr=full)
        self.assertEqual(r.returncode, 97, "an unexpected error with stderr on /dev/full")
        self.assertFalse(marker.exists())
        with open("/dev/full", "w") as full:
            r = self.launch("--bogus", stderr=full)
        self.assertEqual(r.returncode, 97, "a usage error with stderr on /dev/full")

    @unittest.skipUnless(os.path.exists("/dev/full"), "needs /dev/full")
    @linux_only
    def test_a_missing_or_unexecutable_command_is_127_or_126_even_when_stderr_is_full(self):
        plain = self.tmp / "plain"
        plain.write_text("echo hi\n")
        plain.chmod(0o644)
        for cmd, want in (("no-such-command-for-signal-scope", 127), (str(plain), 126)):
            with self.subTest(cmd):
                with open("/dev/full", "w") as full:
                    self.assertEqual(self.launch("--", cmd, stderr=full).returncode, want)

    @linux_only
    def test_a_missing_command_is_127_even_when_stderr_is_a_closed_pipe(self):
        # SIGPIPE is back at its default by then, for CMD; the launcher's own line must not die of it.
        r, w = os.pipe()
        os.close(r)
        try:
            self.assertEqual(self.launch("--", "no-such-command-for-signal-scope", stderr=w).returncode, 127)
        finally:
            os.close(w)

    @linux_only
    def test_a_missing_or_unexecutable_command_is_127_or_126_even_at_the_file_size_limit(self):
        # A write past RLIMIT_FSIZE raises SIGXFSZ, which ends a process that does not ignore it.
        import resource
        plain = self.tmp / "plain"
        plain.write_text("echo hi\n")
        plain.chmod(0o644)

        def no_files():
            resource.setrlimit(resource.RLIMIT_FSIZE, (0, 0))  # in the child only
        # The coverage lane starts coverage.py in every Python. Under this limit it cannot write its data at
        # exit, and its error text makes Python exit 120. That is not the launcher's code, so leave it out here.
        env = {k: v for k, v in os.environ.items() if k != "COVERAGE_PROCESS_START"}
        for cmd, want in (("no-such-command-for-signal-scope", 127), (str(plain), 126)):
            with self.subTest(cmd):
                with open(self.tmp / "err.log", "w") as log:
                    r = self.launch("--", cmd, stderr=log, preexec_fn=no_files, env=env)
                self.assertEqual(r.returncode, want)

    @linux_only
    def test_an_import_time_failure_of_ctypes_is_97_and_the_command_never_runs(self):
        marker = self.tmp / "ran"
        r = self.forced("noctypes", "--", sys.executable, "-c", TOUCH, str(marker))
        self.assert_not_contained(r, marker)
        self.assertIn("_ctypes", r.stderr)  # the exception's text is kept

    @linux_only
    def test_check_is_97_when_ctypes_cannot_be_imported(self):
        r = self.forced("noctypes", "--check")
        self.assert_not_contained(r, self.tmp / "none")
        self.assertIn("_ctypes", r.stderr)

    @linux_only
    def test_check_passes_when_sigchld_is_inherited_as_ignored(self):
        def ignore_children():
            signal.signal(signal.SIGCHLD, signal.SIG_IGN)  # in the child only; it survives the exec
        r = self.launch("--check", preexec_fn=ignore_children)
        self.assertEqual(r.returncode, 0)

    @linux_only
    def test_an_unexpected_error_in_check_is_97(self):
        r = self.forced("checkboom", "--check")
        self.assert_not_contained(r, self.tmp / "none")
        self.assertIn("fork boom", r.stderr)

    def test_help_exits_0_and_states_the_codes(self):
        r = self.launch("--help")
        self.assertEqual(r.returncode, 0, r.stderr)
        for word in ("97", "126", "127", "not contained"):
            self.assertIn(word, r.stdout)

    @linux_only
    def test_a_missing_command_is_127(self):
        for cmd in (str(self.tmp / "nope"), "no-such-command-for-signal-scope"):
            with self.subTest(cmd):
                self.assertEqual(self.launch("--", cmd).returncode, 127)

    @linux_only
    def test_a_command_that_is_not_executable_is_126(self):
        f = self.tmp / "plain"
        f.write_text("echo hi\n")
        f.chmod(0o644)
        self.assertEqual(self.launch("--", str(f)).returncode, 126)

    def test_every_usage_error_is_97_with_the_stderr_line_and_the_command_never_runs(self):
        marker = self.tmp / "ran"
        touch = [sys.executable, "-c", TOUCH, str(marker)]
        usage = "usage: signal_scope.py --check | -- CMD [ARG...] | --help"
        for name, args, reason in (("nothing", [], usage), ("no CMD", ["--"], "usage: no command after --"),
                                   ("no --", touch, usage), ("unknown option", ["--bogus", "--", *touch], usage),
                                   ("--check with a command", ["--check", *touch], usage)):
            with self.subTest(name):
                r = self.launch(*args)
                self.assert_not_contained(r, marker)
                # The reason too: `--` alone must be refused as a usage error, not by an error further on.
                self.assertEqual(r.stderr.strip().splitlines()[-1], f"signal_scope: not contained: {reason}")

    @linux_only
    def test_the_command_gets_the_environment_the_process_started_with_and_no_lc_ctype(self):
        env_bin = shutil.which("env")
        base = {"PATH": os.environ["PATH"], "FOO": "bar"}
        r = self.launch("--", env_bin, env=base)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(set(r.stdout.splitlines()), {f"{k}={v}" for k, v in base.items()}, r.stdout)
        explicit = dict(base, LC_CTYPE="C.UTF-8")
        r = self.launch("--", env_bin, env=explicit)
        self.assertEqual(set(r.stdout.splitlines()), {f"{k}={v}" for k, v in explicit.items()}, r.stdout)

    @linux_only
    def test_the_command_does_not_inherit_sigpipe_or_sigxfsz_ignored(self):
        # Python ignores both at startup and an ignored signal stays ignored across exec. The launcher
        # is started by Popen with its default restore_signals, so only its own startup ignores them.
        r = self.launch("--", "grep", "^SigIgn:", "/proc/self/status")  # grep does not change them
        self.assertEqual(r.returncode, 0, r.stderr)
        mask = int(r.stdout.split()[1], 16)
        for sig in (signal.SIGPIPE, signal.SIGXFSZ):
            self.assertFalse(mask & (1 << (sig - 1)), f"{sig.name} is ignored in the command: {r.stdout}")

    # The launcher is a tool of its own: a copy of the one file runs from anywhere.
    @linux_only
    def test_the_launcher_alone_passes_everything_through_and_keeps_the_pid(self):
        alone = self.tmp / "alone"
        alone.mkdir()
        shutil.copy2(TOOL, alone / "signal_scope.py")
        elsewhere = self.tmp / "elsewhere"
        elsewhere.mkdir()
        data = self.tmp / "fd-data"
        data.write_text("fd-content")
        fd = os.open(data, os.O_RDONLY)
        self.addCleanup(os.close, fd)
        prog = self.tmp / "prog.py"
        prog.write_text(
            "import json, os, sys\n"
            "fd = int(sys.argv[1])\n"
            "json.dump({'argv': sys.argv[2:], 'stdin': sys.stdin.read(), 'fd': os.read(fd, 100).decode(),\n"
            "           'pid': os.getpid(), 'cwd': os.getcwd(), 'foo': os.environ.get('FOO')}, sys.stdout)\n"
            "sys.stderr.write('to-stderr')\n"
            "sys.exit(7)\n")
        args = ["a b", "--check", "", "tab\there", "--"]
        p = subprocess.Popen([sys.executable, "-I", str(alone / "signal_scope.py"), "--", sys.executable,
                              str(prog), str(fd), *args], cwd=elsewhere, stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, pass_fds=(fd,),
                             env=dict(os.environ, FOO="bar"))
        out, err = p.communicate("hello stdin", timeout=60)
        self.assertEqual(p.returncode, 7, err)
        got = json.loads(out)
        self.assertEqual(got["argv"], args)
        self.assertEqual(got["stdin"], "hello stdin")
        self.assertEqual(got["fd"], "fd-content")
        self.assertEqual(got["pid"], p.pid, "the command must be exec'd, not a child")
        self.assertEqual(os.path.realpath(got["cwd"]), os.path.realpath(elsewhere))
        self.assertEqual(got["foo"], "bar")
        self.assertEqual(err, "to-stderr")

    RUNNER = """import json, os, signal, subprocess, sys
record, sleeper = sys.argv[1], int(sys.argv[2])
out = {}
try:
    os.kill(sleeper, 0)
    out["sleeper"] = "allowed"
except PermissionError:
    out["sleeper"] = "refused"
hang = ("import signal, sys, time\\n"
        "signal.signal(signal.SIGTERM, signal.SIG_IGN)\\n"
        "print('r', flush=True)\\n"
        "time.sleep(120)\\n")
proc = subprocess.Popen([sys.executable, "-c", hang], start_new_session=True, stdin=subprocess.DEVNULL,
                        stdout=subprocess.PIPE, text=True)
proc.stdout.readline()
try:
    proc.wait(timeout=0.5)
except subprocess.TimeoutExpired:
    pass
os.killpg(proc.pid, signal.SIGTERM)
try:
    proc.wait(timeout=1)
except subprocess.TimeoutExpired:
    out["term_ignored"] = True
os.killpg(proc.pid, signal.SIGKILL)
proc.wait()
out["returncode"] = proc.returncode
try:
    os.killpg(proc.pid, 0)
    out["group_gone"] = False
except ProcessLookupError:
    out["group_gone"] = True
with open(record, "w") as fh:
    json.dump(out, fh)
"""

    @linux_only
    def test_a_confined_runner_still_ends_its_own_suites_group_but_cannot_reach_outside(self):
        runner = self.tmp / "runner.py"
        runner.write_text(self.RUNNER)
        record = self.tmp / "record.json"
        r = self.launch("--", sys.executable, str(runner), str(record), str(self.sleeper.pid))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(json.loads(record.read_text()),
                         {"sleeper": "refused", "term_ignored": True, "returncode": -signal.SIGKILL,
                          "group_gone": True})

    @linux_only
    def test_mutate_py_run_through_the_launcher_times_out_a_hung_mutant_and_leaves_nothing(self):
        fx = load_tests_module("test_mutate").Mutate("env")
        d, spec, pidfile = fx.hanging_repo(mutant_timeout=2)
        self.addCleanup(shutil.rmtree, d, True)
        lock = d / "heavy.lock"
        fd = os.open(lock, os.O_RDWR | os.O_CREAT)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            try:
                r = subprocess.run([sys.executable, "-I", str(TOOL), "--", sys.executable,
                                    str(ROOT / "tools" / "mutate.py"), str(spec)], cwd=d, capture_output=True,
                                   text=True, timeout=120, pass_fds=(fd,), env=fx.env(lock))
            finally:
                left = fx.reap(pidfile)
        finally:
            os.close(fd)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("TIMEOUT      hangs (limit 2 s, baseline ", r.stdout)
        self.assertNotIn("killed", r.stdout)
        self.assertFalse(left, "the hung suite was left running")


@linux_only
class LockInsideTheScope(unittest.TestCase):
    """The heavy-lock proofs still work for a process started through the launcher. Only the stand-in
    bitc and the CREWKIT_*_TEST settings of tests/test_heavy_lock.py are used: never the machine's
    real bitc or its state."""

    def setUp(self):
        self.hl = load_tests_module("test_heavy_lock")
        self.bitc = self.hl.BitcHold("setUp")
        self.bitc.setUp()
        self.addCleanup(self.bitc.tearDown)

    def run_proof(self, via_launcher, holder_pid):
        """heavy_lock.proof() in a python child of this test process; exit 0 = a hold, 1 = none,
        3 = the child could still signal the holder (so it was not inside the scope)."""
        pre = ("import importlib.util as u, sys, os; sp = u.spec_from_file_location('hl', %r); "
               "m = u.module_from_spec(sp); sp.loader.exec_module(m)\n" % str(ROOT / "tools" / "heavy_lock.py"))
        scoped = ("try:\n    os.kill(%d, 0)\n    sys.exit(3)\nexcept PermissionError:\n    pass\n" % holder_pid
                  if via_launcher else "")
        code = pre + scoped + "sys.exit(0 if m.proof() else 1)\n"
        e = self.hl.env(self.bitc.lock, BITC=str(self.bitc.stub), FAKE_STATUS=str(self.bitc.status),
                        BITC_JOB=self.bitc.JOB, BITC_CONFIG=str(self.bitc.config))
        argv = [sys.executable, "-I", str(TOOL), "--"] if via_launcher else []
        return subprocess.run([*argv, sys.executable, "-c", code], env=e, capture_output=True, text=True, timeout=60)

    def test_a_holder_that_is_an_ancestor_outside_the_scope_gives_the_same_answer(self):
        self.bitc.write(job=self.bitc.JOB, pid=os.getpid())
        plain = self.run_proof(False, os.getpid())
        scoped = self.run_proof(True, os.getpid())
        self.assertEqual(plain.returncode, 0, plain.stderr)
        self.assertEqual(scoped.returncode, 0, scoped.stdout + scoped.stderr)

    def test_a_holder_that_is_not_an_ancestor_is_refused_both_ways(self):
        stranger = self.bitc.stranger()
        self.bitc.write(job=self.bitc.JOB, pid=stranger)
        plain = self.run_proof(False, stranger)
        scoped = self.run_proof(True, stranger)
        self.assertEqual(plain.returncode, 1, plain.stderr)
        self.assertEqual(scoped.returncode, 1, scoped.stdout + scoped.stderr)

    def test_inherited_lock_descriptors_stay_open_through_the_launcher_and_no_ruleset_descriptor_does(self):
        lock = pathlib.Path(tempfile.mkdtemp()) / "heavy.lock"
        self.addCleanup(shutil.rmtree, lock.parent, True)
        lock.touch()
        code = ("import json, os, sys\n"
                "fd = int(sys.argv[1])\n"
                "st = os.fstat(fd)\n"
                "open_fds = []\n"
                "for n in os.listdir('/proc/self/fd'):\n"
                "    try:\n        os.fstat(int(n)); open_fds.append(int(n))\n"
                "    except OSError:\n        pass\n"
                "print(json.dumps({'dev': st.st_dev, 'ino': st.st_ino, 'open': sorted(open_fds)}))\n")
        fd = os.open(lock, os.O_RDWR)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            want = os.fstat(fd)
            e = self.hl.env(lock)
            r = subprocess.run([sys.executable, "-I", str(TOOL), "--", sys.executable, "-c", code, str(fd)],
                               env=e, capture_output=True, text=True, timeout=60, pass_fds=(fd,))
            self.assertEqual(r.returncode, 0, r.stderr)
            got = json.loads(r.stdout)
            self.assertEqual((got["dev"], got["ino"]), (want.st_dev, want.st_ino))
            self.assertEqual(got["open"], sorted({0, 1, 2, fd}), "a descriptor of the launcher's own was left open")
            held = subprocess.run([sys.executable, "-I", str(TOOL), "--", sys.executable,
                                   str(ROOT / "tools" / "heavy_lock.py")], env=e, capture_output=True, text=True,
                                  timeout=60, pass_fds=(fd,))
            self.assertEqual(held.returncode, 0, held.stderr)
            bare = subprocess.run([sys.executable, "-I", str(TOOL), "--", sys.executable,
                                   str(ROOT / "tools" / "heavy_lock.py")], env=e, capture_output=True, text=True,
                                  timeout=60)
            self.assertEqual(bare.returncode, 1, "without the descriptor there is no hold")
        finally:
            os.close(fd)


if __name__ == "__main__":
    unittest.main()
