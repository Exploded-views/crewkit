#!/usr/bin/env python3
"""signal_scope.py: run a command that can signal only itself and what it starts later.

Usage:  python3 -I tools/signal_scope.py --check
        python3 -I tools/signal_scope.py -- CMD [ARG...]
        python3 -I tools/signal_scope.py --help

A mutation run executes a mutated copy of a program and its test suite. A mutant that breaks a guard
in front of a process launch can end up signalling a process group it never started (pid 1 as a
group is "every process I may signal"). On Linux, Landlock (ABI 6, kernel 6.12 or later) can take
that right away from an unprivileged process: after landlock_restrict_self with the signal scope, the
process can signal only processes in its own domain, itself and what it starts afterwards. The
process that started it, outside the domain, can still signal it, so a runner can end its suite.
No privilege is needed and nothing can be undone. This file is stdlib only and depends on nothing
else in the repository, so one copy runs from any directory.

The command form confines this process, then replaces it with CMD (exec): the pid stays the same,
and stdin, stdout, stderr, the other inherited descriptors, the working directory and the
environment pass through unchanged. The environment is the one the process was started with
(/proc/self/environ, read as bytes and used to find CMD on its PATH), not os.environ, which Python
may have added LC_CTYPE to at startup. SIGPIPE and SIGXFSZ, which Python ignores at startup, are
set back to their default action before the exec, so CMD does not inherit them ignored.

Exit contract (pinned: other projects rely on it):

  97   not contained. CMD was not started. This covers every reason the scope could not be set or
       proven (a Python without _ctypes or a libc that cannot be opened included, with the
       exception's text), any unexpected error before the exec, and a usage error (no `--`, no CMD,
       an unknown option). When the Python interpreter itself cannot start, the exit code is not
       this file's. The last stderr line starts with `signal_scope: not contained: ` and the reason, when
       stderr can be written: the exit code never depends on it (a full disk, a closed pipe or a
       closed descriptor change nothing). (`timeout` uses 125 for its own failures, so 97 is not that.)
  127  contained, but CMD was not found.
  126  contained, but CMD could not be executed.
  else CMD replaced the launcher: its exit code, or its death by a signal, is what the caller sees,
       unchanged. A CMD that itself exits 97 looks the same by code alone, so a caller that must be
       sure also reads that stderr line.

`--check` runs the same proof in a child process and exits 0, or 97 with the reason on stderr.
`--help` prints this text and exits 0.

Where it cannot work it refuses and says why: macOS has no way to limit which processes a run can
signal, so mutation runs are refused there; run them on Linux (kernel 6.12 or later). On Linux with
an older Landlock ABI the message names the ABI found and the one needed. A start with no usable
parent (os.getppid() of 1 or less, a detached start) is refused too.

A heavy run puts the launcher below the queue wrapper, around one run or one suite, never around a
whole gate that starts its own slot wrappers:
  heavyq.sh <secs> python3 -I tools/signal_scope.py -- python3 tools/mutate.py SPEC.json

Module use, for a runner that starts a suite:
  subprocess.Popen(cmd, preexec_fn=signal_scope.preexec())    # the suite is confined, or never starts
  signal_scope.refusal_reason()                                # None, or why a suite could not be confined
confine() runs between fork and exec there: it imports nothing, prints nothing and starts no thread,
and the syscall numbers and libc are resolved when this module is imported.

The tests prove containment with signal 0 only (it delivers nothing).
"""
import os
import signal
import struct
import sys

NOT_CONTAINED = 97
NOT_EXECUTABLE = 126
NOT_FOUND = 127

# landlock_create_ruleset and landlock_restrict_self: the same numbers on x86_64 and aarch64.
# On any other machine there is no known number, so there is no scope.
_NUMBERS = (444, 446) if os.uname().machine in ("x86_64", "aarch64") else None
_CREATE, _RESTRICT = _NUMBERS or (None, None)
_SCOPE_SIGNAL = 1 << 1
_ATTR = struct.pack("QQQ", 0, 0, _SCOPE_SIGNAL)  # handled fs access, handled net access, scoped
_VERSION = 1  # LANDLOCK_CREATE_RULESET_VERSION
_PR_SET_NO_NEW_PRIVS = 38
_NEEDED = 6
_SAY_IGNORES = ("SIGPIPE", "SIGXFSZ")  # a line about a launch that failed must not be ended by these
try:
    import ctypes
    libc = ctypes.CDLL(None, use_errno=True)
    _LOAD_ERROR = None
except Exception as e:  # noqa: BLE001  (a Python built without _ctypes, no libc to open: a refusal, not a crash)
    ctypes = None
    libc = None
    _LOAD_ERROR = f"{type(e).__name__}: {e}"


class ScopeError(Exception):
    """The message is the reason."""


def abi():
    """The Landlock ABI version, 0 where there is none (not Linux, no syscall, disabled)."""
    if sys.platform != "linux" or _NUMBERS is None or libc is None:
        return 0
    version = libc.syscall(_CREATE, None, ctypes.c_size_t(0), ctypes.c_uint32(_VERSION))
    return version if version > 0 else 0


def _step(name):
    code = ctypes.get_errno()
    return ScopeError(f"{name} failed: errno {code} ({os.strerror(code)})")


def confine(parent):
    """Take away this process's right to signal anything outside itself and what it starts later.
    PARENT is os.getppid(): the process that stays able to signal us. Raises ScopeError."""
    if type(parent) is not int:
        raise ScopeError("the parent pid is not an integer")
    if parent <= 1:
        raise ScopeError(f"the parent pid is {parent}: a detached start has no parent to leave able to "
                         "signal this process or to check the scope against")
    if parent != os.getppid():
        raise ScopeError("the parent pid given is not this process's parent")
    try:
        os.kill(parent, 0)
    except OSError as e:
        raise ScopeError(f"the parent {parent} cannot be signalled before confining ({e.strerror}): "
                         "the check would prove nothing") from None
    if libc is None and sys.platform == "linux":  # before abi(): it needs libc; a Mac still gets its own reason
        raise ScopeError(f"libc cannot be used, so the signal scope cannot be set ({_LOAD_ERROR})")
    found = abi()
    if found < _NEEDED:
        if sys.platform == "darwin":
            raise ScopeError("macOS has no way to limit which processes a run can signal, so mutation runs "
                             "are refused here; run them on Linux (kernel 6.12 or later)")
        if sys.platform != "linux":
            raise ScopeError(f"{sys.platform} has no way to limit which processes a run can signal, so "
                             "mutation runs are refused here; run them on Linux (kernel 6.12 or later)")
        if found == 0:
            raise ScopeError("no Landlock on this machine (the kernel lacks it or it is disabled, or this "
                             "is not an x86_64 or aarch64 machine): a run cannot be kept from signalling "
                             "other processes; Landlock ABI 6 needs Linux 6.12 or later")
        raise ScopeError(f"Landlock ABI {found} found, ABI {_NEEDED} needed for the signal scope "
                         "(Linux 6.12 or later): a run cannot be kept from signalling other processes")
    fd = libc.syscall(_CREATE, _ATTR, ctypes.c_size_t(len(_ATTR)), ctypes.c_uint32(0))
    if fd < 0:
        raise _step("landlock_create_ruleset")
    try:
        if libc.prctl(ctypes.c_ulong(_PR_SET_NO_NEW_PRIVS), ctypes.c_ulong(1), ctypes.c_ulong(0),
                      ctypes.c_ulong(0), ctypes.c_ulong(0)) != 0:
            raise _step("PR_SET_NO_NEW_PRIVS")
        if libc.syscall(_RESTRICT, ctypes.c_int(fd), ctypes.c_uint32(0)) != 0:
            raise _step("landlock_restrict_self")
    finally:
        os.close(fd)
    try:
        os.kill(parent, 0)
    except PermissionError:
        return
    except OSError as e:
        raise ScopeError(f"the scope could not be proven: the parent cannot be signalled ({e.strerror}) "
                         "but not for lack of the right") from None
    raise ScopeError("the scope is not in force: signal 0 to the parent still works after restricting")


def refusal_reason():
    """None when a process can be confined here, otherwise the reason. The proof runs in a forked child
    that always leaves with os._exit, so this process is never restricted."""
    try:
        r, w = os.pipe()
        pid = os.fork()
    except OSError as e:
        return f"could not start the check process: {e.strerror}"
    if pid == 0:
        try:
            os.close(r)
            try:
                confine(os.getppid())
                os.write(w, b"ok")
            except BaseException as e:  # noqa: BLE001  (any way out is a report, never a silent exit)
                text = str(e) if isinstance(e, ScopeError) else f"{type(e).__name__}: {e}"
                os.write(w, b"no:" + text.encode("utf-8", "replace"))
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
    try:
        _, wait = os.waitpid(pid, 0)
    except ChildProcessError:  # SIGCHLD is ignored here: the kernel reaped the child; the pipe data decides
        wait = None
    if data == b"ok":
        return None
    if data.startswith(b"no:"):
        return data[3:].decode("utf-8", "replace") or "the check failed with no reason"
    if wait is None:
        return "the check process ended without reporting a result"
    if os.WIFSIGNALED(wait):
        return f"the check process died of signal {os.WTERMSIG(wait)} without reporting"
    return f"the check process exited {os.WEXITSTATUS(wait)} without reporting"


def preexec():
    """For Popen's preexec_fn, called in the runner: the function confines the child to the runner's
    pid. An exception in it makes Popen raise SubprocessError, so the suite never starts."""
    runner = os.getpid()

    def confined():
        confine(runner)
    return confined


def say(text):
    """One line on fd 2, written directly (no buffer left to fail at interpreter shutdown) and never
    failing: the exit code must not depend on stderr (a full disk, the file-size limit, a closed pipe, a
    closed descriptor). It is reached only when nothing was exec'd, so the signals a failed write can
    raise are ignored here for good."""
    try:
        for name in _SAY_IGNORES:
            sig = getattr(signal, name, None)
            if sig is not None:
                signal.signal(sig, signal.SIG_IGN)
        os.write(2, (text + "\n").encode("utf-8", "replace"))
    except (OSError, ValueError):
        pass


def not_contained(reason):
    say(f"signal_scope: not contained: {reason}")
    return NOT_CONTAINED


def start_environment():
    """The environment the process was started with, as a dict of bytes (ScopeError when unreadable)."""
    try:
        with open("/proc/self/environ", "rb") as f:
            raw = f.read()
    except OSError as e:
        raise ScopeError(f"the starting environment cannot be read from /proc/self/environ ({e.strerror})") from None
    env = {}
    for entry in raw.split(b"\0"):
        key, eq, value = entry.partition(b"=")
        if eq and key:
            env[key] = value
    return env


def run(cmd):
    """Replace this process with CMD (a list of str), found on the starting environment's PATH.
    Returns an exit code only when CMD could not be started. Anything that goes wrong before the
    exec, expected or not, is a refusal (97)."""
    try:
        return start(cmd)
    except Exception as e:  # noqa: BLE001  (an unexpected error before the exec is a refusal too)
        return not_contained(f"{type(e).__name__}: {e}")


def start(cmd):
    try:
        confine(os.getppid())  # first: a Mac gets the macOS reason, not "no /proc"
        env = start_environment()
    except ScopeError as e:
        return not_contained(str(e))
    for sig_name in ("SIGPIPE", "SIGXFSZ"):  # Python ignores these at startup; an ignored signal stays so across exec
        sig = getattr(signal, sig_name, None)
        if sig is not None:
            signal.signal(sig, signal.SIG_DFL)
    argv = [os.fsencode(a) for a in cmd]
    name = argv[0]
    if b"/" in name:
        candidates = [name]
    else:
        path = env.get(b"PATH", os.fsencode(os.defpath))
        candidates = [os.path.join(d or b".", name) for d in path.split(b":")]
    denied = False
    for candidate in candidates:
        try:
            os.execve(candidate, argv, env)
        except (FileNotFoundError, NotADirectoryError):
            continue
        except OSError:
            denied = True
    say(f"signal_scope: {cmd[0]}: " + ("cannot be executed" if denied else "not found"))
    return NOT_EXECUTABLE if denied else NOT_FOUND


def main(argv):
    if argv in (["--help"], ["-h"]):
        print(__doc__.strip())
        return 0
    if argv == ["--check"]:
        try:
            reason = refusal_reason()
        except Exception as e:  # noqa: BLE001  (an unexpected error in --check is a refusal too)
            return not_contained(f"{type(e).__name__}: {e}")
        return 0 if reason is None else not_contained(reason)
    if argv[:1] == ["--"] and len(argv) >= 2:
        return run(argv[1:])
    if argv[:1] == ["--"]:
        return not_contained("usage: no command after --")
    return not_contained("usage: signal_scope.py --check | -- CMD [ARG...] | --help")


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
