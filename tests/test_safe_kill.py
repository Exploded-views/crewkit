"""Tests for tools/safe_kill.py: a signal goes out only to a real int above 1.

HARD RULE for every test here: os.kill and os.killpg are patched before any call that is not a plain
positive one, and the refusal tests assert that neither was called. No test signals -1, 0, 1 or a pid
it did not start; the one real signal goes to a child this file starts."""
import os
import pathlib
import signal
import subprocess
import sys
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
import safe_kill  # noqa: E402


class IntSub(int):
    """An int subclass: a real number, but not `type(x) is int`."""


def refused_targets():
    """(label, value) for every target that must be refused. MagicMock as an int is 1."""
    return [
        ("mock", mock.MagicMock()),
        ("one", 1),
        ("zero", 0),
        ("minus one", -1),
        ("minus five", -5),
        ("true", True),
        ("false", False),
        ("float", 4242.0),
        ("str", "4242"),
        ("bytes", b"4242"),
        ("none", None),
        ("int subclass", IntSub(4242)),
        ("signal enum", signal.SIGTERM),
    ]


class Patched(unittest.TestCase):
    """Every test starts with os.kill and os.killpg patched, so nothing here can reach a process."""

    def setUp(self):
        kill = mock.patch.object(os, "kill")
        killpg = mock.patch.object(os, "killpg")
        self.kill = kill.start()
        self.killpg = killpg.start()
        self.addCleanup(kill.stop)
        self.addCleanup(killpg.stop)

    def assertNothingSent(self):
        self.assertEqual(self.kill.call_count, 0, "os.kill was called")
        self.assertEqual(self.killpg.call_count, 0, "os.killpg was called")


class Refusals(Patched):
    def test_unsafe_target_is_a_value_error(self):
        self.assertTrue(issubclass(safe_kill.UnsafeTarget, ValueError))

    def test_kill_process_refuses_every_unsafe_target_and_sends_nothing(self):
        for label, target in refused_targets():
            with self.subTest(target=label):
                with self.assertRaises(safe_kill.UnsafeTarget):
                    safe_kill.kill_process(target, signal.SIGTERM)
                self.assertNothingSent()

    def test_kill_group_refuses_every_unsafe_target_and_sends_nothing(self):
        for label, target in refused_targets():
            with self.subTest(target=label):
                with self.assertRaises(safe_kill.UnsafeTarget):
                    safe_kill.kill_group(target, signal.SIGKILL)
                self.assertNothingSent()

    def test_the_bound_is_above_one_not_above_zero(self):
        with self.assertRaises(safe_kill.UnsafeTarget):
            safe_kill.kill_group(1, signal.SIGKILL)
        with self.assertRaises(safe_kill.UnsafeTarget):
            safe_kill.kill_process(1, signal.SIGKILL)
        self.assertNothingSent()
        safe_kill.kill_process(2, signal.SIGTERM)
        safe_kill.kill_group(2, signal.SIGTERM)
        self.kill.assert_called_once_with(2, signal.SIGTERM)
        self.killpg.assert_called_once_with(2, signal.SIGTERM)

    def test_signal_zero_is_refused_for_an_unsafe_target_too(self):
        with self.assertRaises(safe_kill.UnsafeTarget):
            safe_kill.kill_process(-1, 0)
        with self.assertRaises(safe_kill.UnsafeTarget):
            safe_kill.kill_group(mock.MagicMock(), 0)
        self.assertNothingSent()

    def test_the_message_names_the_type_and_the_value(self):
        for label, target in refused_targets():
            for call in (safe_kill.kill_process, safe_kill.kill_group):
                with self.subTest(target=label, call=call.__name__):
                    with self.assertRaises(safe_kill.UnsafeTarget) as caught:
                        call(target, signal.SIGTERM)
                    message = str(caught.exception)
                    self.assertIn(type(target).__name__, message)
                    self.assertIn(repr(target), message)
        self.assertNothingSent()


class Sends(Patched):
    def test_kill_process_sends_one_signal_to_a_real_pid(self):
        safe_kill.kill_process(4242, signal.SIGTERM)
        self.kill.assert_called_once_with(4242, signal.SIGTERM)
        self.assertEqual(self.killpg.call_count, 0)

    def test_kill_group_sends_one_signal_to_a_real_pgid(self):
        safe_kill.kill_group(4243, signal.SIGKILL)
        self.killpg.assert_called_once_with(4243, signal.SIGKILL)
        self.assertEqual(self.kill.call_count, 0)

    def test_signal_zero_goes_through_to_a_real_target(self):
        safe_kill.kill_process(4242, 0)
        safe_kill.kill_group(4243, 0)
        self.kill.assert_called_once_with(4242, 0)
        self.killpg.assert_called_once_with(4243, 0)

    def test_the_group_form_refuses_nothing_else(self):
        # The caller's own group is the caller's business: any int above 1 goes out.
        safe_kill.kill_group(4244, signal.SIGTERM)
        self.killpg.assert_called_once_with(4244, signal.SIGTERM)

    def test_an_os_error_passes_through_unchanged(self):
        for error in (ProcessLookupError(3, "gone"), PermissionError(1, "denied")):
            for call, patched in ((safe_kill.kill_process, self.kill), (safe_kill.kill_group, self.killpg)):
                with self.subTest(error=type(error).__name__, call=call.__name__):
                    patched.side_effect = error
                    with self.assertRaises(type(error)) as caught:
                        call(4242, signal.SIGTERM)
                    self.assertIs(caught.exception, error)


class RealChild(unittest.TestCase):
    """The one test that does not patch: it ends a child it started itself."""

    def test_kill_process_ends_a_child_this_test_started(self):
        child = subprocess.Popen(["sleep", "60"])
        self.addCleanup(lambda: (child.kill(), child.wait()))
        self.assertGreater(child.pid, 1)
        safe_kill.kill_process(child.pid, signal.SIGKILL)
        self.assertEqual(child.wait(timeout=10), -signal.SIGKILL)


if __name__ == "__main__":
    unittest.main()
