#!/usr/bin/env python3
"""safe_kill.py: the one guarded way to send a signal to a process or a process group.

    import safe_kill
    safe_kill.kill_process(pid, signal.SIGTERM)
    safe_kill.kill_group(pgid, signal.SIGKILL)

Both send only when the target is a real int above 1 (`type(x) is int and x > 1`). Anything else
(a mock, a bool, a float, a str, None, an int subclass, 1, 0, a negative) raises UnsafeTarget, a
ValueError that names the type and the value, and sends nothing. Why: a mock used as an int is 1,
`os.killpg(1, SIGKILL)` is `kill(-1)`, and that ends every process of the user. A bool is refused
too, since True is 1, and so is an int subclass, which can lie about its value.

The group form refuses nothing else: the caller's own group is the caller's business. OS errors
(ProcessLookupError, PermissionError) pass through unchanged. The calls go through `os.kill` and
`os.killpg` on the module, so a test can patch them; tools/lint-kill.py keeps every other file from
calling them directly, except the frozen tools/signal_scope.py, whose two calls send signal 0 to a
checked parent pid and are allowed as they are.
"""
import os


class UnsafeTarget(ValueError):
    """A signal target that is not a real pid or pgid above 1."""


def _refusal(target):
    return UnsafeTarget(f"refusing to signal {type(target).__name__} {target!r}: a target must be an int above 1")


def kill_process(pid, sig):
    """os.kill(PID, SIG) for a real pid above 1; UnsafeTarget for anything else."""
    if not (type(pid) is int and pid > 1):
        raise _refusal(pid)
    os.kill(pid, sig)


def kill_group(pgid, sig):
    """os.killpg(PGID, SIG) for a real pgid above 1; UnsafeTarget for anything else."""
    if not (type(pgid) is int and pgid > 1):
        raise _refusal(pgid)
    os.killpg(pgid, sig)
