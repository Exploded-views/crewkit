#!/usr/bin/env python3
"""mutate.py: mutation check for one file's safety lines.

Usage: tools/mutate.py [--slice K/N] [--first K] SPEC.json... | --baseline SPEC.json...

A spec names the target, the suite that guards it, and the mutants:

  {"target": "lib/settings.sh",
   "suite": ["bats", "tests/settings.bats"],
   "mutant_timeout": 300,
   "mutants": [{"name": "...", "old": "exact text, may span lines", "new": "replacement"}]}

The tracked tree is copied to a temp directory and every run happens there, so the real tree
is never changed. The unmutated suite must pass first; when it fails, the run prints the spec's
suite command, the exit code and the last 60 lines of its output (stdout and stderr together),
each line behind `  | ` with escape sequences, control characters and `##[` made harmless and cut
at 500 characters. Each `old` must occur exactly once in
the target, and the mutated file must still parse (bash -n for shell, compile() for Python),
or the mutant is reported instead of counted. A mutant is killed when the suite fails; where the
output allows it (bats TAP, unittest) the line names the first failing test: `killed  <name>  [by: <test>]`.
Tracked links stay links in the copy: a relative one as it is, an absolute one into the repo
pointed at the same file in the copy. A link that leaves the tree, or a target that is itself a
link, is refused (the mutant could be written through it into the real tree).
"bats" as the suite's first word runs the pinned bats-core from tools/get-bats.sh.
Every suite run (the baseline too) gets BATS_TEST_TIMEOUT=$MUTATE_BATS_TEST_TIMEOUT (seconds,
default 45, 3x the slowest test measured) in place of the caller's: a mutant that hangs a test
is killed by bats's watchdog then, not after a bats file's own default (120 s) or the Linux
gate's (300 s). A test that is slow for that limit fails the baseline, so it stops the run
rather than count as a kill.
Every suite run also gets a new, empty TMPDIR of its own (mode 0700) and its own new, empty
PYTHONPYCACHEPREFIX directory, both outside the tree: cached bytecode is keyed by the source's mtime
in whole seconds and its size, so two same-size mutants written in the same second would share it. The
cache directory may be written (a caller's PYTHONDONTWRITEBYTECODE is dropped): a suite that starts
Python many times would otherwise compile the whole standard library part it uses at every start.
The target's own .pyc in the temp tree is also deleted before each run, for a suite child that
ignores the environment (python3 -I/-E, a reset environment).
Both directories are in one `mut-` folder per spec, in the runner's temp folder. They are removed
right after their run, so their space does not add up over the mutants. The temp tree and the `mut-`
folder are removed when the spec ends. Removal gives the owner's rights back to folders a suite
closed, then deletes. Both work by descriptor and follow no link, so a folder that a program still
running swaps for a link leads the removal nowhere else. If something stays, the spec ends with a
line that names it; the result and the exit code do not change. A very deep tree (more levels than
the process may have open files, or than an older Python can recurse) stays and is named. Not
covered: a suite that writes to /tmp by name or resets its environment. A program that left the
suite's process group may still write, and what it writes after a removal stays without being named.
A run whose folders can't be made ends the run like a suite that could not be started.
Each mutant's suite also has a per-mutant limit, the optional spec key "mutant_timeout" (whole
seconds, 1 to 3600, the length of a crew-heavy slot; default max(60, 3 x the unmutated suite's
wall time, rounded up) + 2 x MUTATE_BATS_TEST_TIMEOUT, room for two bats tests that each wait out
the watchdog, never more than 3600; MUTATE_BATS_TEST_TIMEOUT is 1 to 3600 too). A mutant that hangs more than two bats tests can still run past the default and be
a TIMEOUT: put a longer "mutant_timeout" in the spec for such a suite. The unmutated baseline is
bounded too, at 3600 s. The suite runs in its own process group; past the limit the group gets TERM, then KILL after 2 s, and the
mutant is reported `TIMEOUT`. A hung mutant is not a killed one: the suite may hang for a reason
unrelated to the mutated line (load, a stuck tool), so a timeout is counted apart from the kills
and fails the run like a survivor, to be looked at and either fixed or given a longer limit. The
line gives both figures: `TIMEOUT      <name> (limit L s, baseline B s)`, B the unmutated suite's
wall time in this run. When B is more than half of L, the first TIMEOUT of a spec is followed by a
`too loaded to judge` line: the suite was close to the limit before any mutant, so the TIMEOUT says
little about the mutated line. It still fails the run. The default L is 3 x B or more, up to the
3600 s ceiling, so this comes up with a "mutant_timeout" in the spec, or a baseline over 1800 s;
load that starts after the baseline doesn't show in B. (The
bats watchdog above still ends a test that hangs inside bats; that failure is a kill, so a mutant
that only makes a test slower than the watchdog under load is counted killed and can hide a
survivor: rerun a kill that looks too easy on an idle machine.)
Every line is flushed as it is printed, so a run stopped from outside leaves its lines behind.
SIGTERM, SIGHUP (the outer `timeout`, crew-heavy at its limit, a hangup) and SIGINT (Ctrl-C) end the
suite's process group and remove the temp tree before mutate.py exits (128 + the signal number);
the suite is in its own session and would otherwise outlive the heavy lock. The first of them makes
the three ignored, so a second one can't cut the cleanup short (the KILL after the 2 s grace still
happens), and one that arrives while the suite is being started is held until it has. A signal that
was already ignored when mutate.py started (nohup, a background job) stays ignored. What is left of the
suite's process group after a normal finish is ended too, so one mutant's leftovers can't fail the
next. The `[by: <test>]` name has escape sequences and every Unicode control, format, separator,
private-use and unassigned character removed.

--slice K/N runs only every Nth mutant from the Kth (1 <= K <= N, 1-based, by the spec's mutant
order), so a big spec can be split over several jobs that together run each mutant once: the same
meaning as the NAME.json@KofN tokens in tests/mutants/local-gate.txt and in the CI matrix. The
baseline still runs for each slice, and the summary names it ("slice 2/4: all 46 mutants killed").
With several specs the slice applies to each. --baseline runs only each spec's unmutated suite and
the up-front checks (each `old` occurs once and the mutant parses), never a mutant: the check that a
tree's suites are green, for the export checklist. It exits 0 when every baseline passes and every
mutant applies, 1 otherwise. --baseline can't be combined with --slice or --first.

--first K runs only the first K mutants of the selection (after --slice, when it is given; the
whole spec otherwise): a baseline and about 5 mutants are a cheap measurement of the seconds a mutant
takes. The up-front checks cover only the mutants it runs, and the summary doesn't claim the whole
spec ("first 5 of 242: all 5 mutants killed", "slice 2/4, first 5 of 61: ..."). K is a whole number of
at least 1, --first is given once, and it can't be combined with --baseline.

After each spec's summary a timing line is printed:
  timing: baseline 12.3 s; 5 mutants in 61.0 s, 12.2 s a mutant (max 15.1 s)
with the baseline rounded to the nearest 0.1 s and the mutant figures (T, P and X) rounded up to the next 0.1 s, so a measured rate never shows as 0.0. The mutant count is the mutants whose suite ran (not those that
did not apply or were invalid); a TIMEOUT counts at its limit. With --baseline the line is only
`timing: baseline B s`, and with no mutant run `timing: baseline B s; no mutants run`. If a signal
(a handled SIGTERM, SIGHUP or SIGINT, one not ignored when the run started: an outer `timeout`)
ends the run after the baseline finished, the line is still printed for the mutants that finished,
followed by `; cut short by signal N` (`timing: baseline B s; no mutants run; cut short by signal N`
when none had); the mutant running at the time is not counted,
and the exit status is still 128 + N. A signal before the baseline finished prints no timing line, and
under --baseline none is printed on a signal. A closed output pipe
drops the cut line; the exit is still 128 + N. The sizing
rule for CI slices (tools/mutant-budget.py) takes its figures from these lines.

A mutation run is a heavy job: it refuses to start unless it holds the machine's heavy lock
(~/.local/state/crew/heavy.lock, or the user-only `heavy_lock` setting), so run it as
  heavyq.sh <secs> python3 tools/mutate.py SPEC.json
(That is your own wrapper that runs one heavy job at a time (called heavyq.sh here).)
tools/heavy_lock.py proves the hold (an inherited descriptor on the lock file while the lock is
held; a crew-heavy run's shared lock also needs its slot) and passes where there is no crew state
dir and no bitc state (~/.local/state/bitc, ~/.config/bitc/bitc.toml) (CI, containers, public installs).

Every suite run (the baseline too) is confined by tools/signal_scope.py: Linux Landlock's signal
scope (ABI 6, kernel 6.12 or later) is set in the suite's process before it executes, so the suite
and everything it starts can signal only themselves, never mutate.py or any other process of the
user (a mutant that breaks a guard in front of a mocked process launch can signal pid 1 as a
process group). The suite and all it starts run with no_new_privs: sudo and other setuid programs
gain no rights. mutate.py, outside the scope, can still end the suite. There is no way to run
unconfined: where the scope cannot be set (macOS, an older kernel, no Landlock) mutate.py prints
`mutate.py: refusing to run: <why>` and exits 1, before it copies anything. It asks once, after the
heavy-lock check. (A mutate.py whose own parent is init is not refused: it runs, and each suite is
confined with mutate.py as its parent. Only the launcher form below refuses a parent of pid 1.
A mutate.py that is itself pid 1 is refused.)
A SIGCHLD inherited as ignored is set back to its default first thing in main(): with it ignored,
subprocess reads every suite result as 0. A launch that fails later (the confinement
refused in the child, or an OS error such as a missing suite command) ends the run with exit 1 and its
own line, which adds the likely reason from a second scope check ("no reason found on a second check"
when there is none), never as a kill or a survivor.
tools/signal_scope.py also runs as a launcher around one run: see its docstring.

Exit 0 = every mutant killed, 1 = a mutant survived, timed out, didn't apply, was invalid, the spec
is bad, or the baseline failed or timed out, or the heavy lock isn't held, or the suite cannot be
confined or started, 2 = usage (a bad option, --slice or --first, or a
bad MUTATE_BATS_TEST_TIMEOUT).
"""
import itertools
import json
import math
import os
import pathlib
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unicodedata

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import heavy_lock  # noqa: E402  (the one heavy-lock check, shared by every mutation runner)
import safe_kill  # noqa: E402  (the one way to signal a group: it refuses a mock, 0, 1 and negatives)
import signal_scope  # noqa: E402  (every suite runs where it can signal only itself)


def say(*args):
    """Print one line and flush it: stdout to a file is block-buffered, and a run stopped from
    outside (the outer timeout) must still leave the lines it got through."""
    print(*args, flush=True)


def say_or_drop(line):
    """say(LINE) where a failed print (a closed pipe) must not change how the run ends."""
    try:
        say(line)
    except OSError:
        # The bytes that failed to go out stay in stdout's buffer and the flush at shutdown
        # fails again (exit 120): send fd 1 to /dev/null so the exit stays what it was.
        try:
            null = os.open(os.devnull, os.O_WRONLY)
            try:
                os.dup2(null, sys.stdout.fileno())
            finally:
                os.close(null)
        except (OSError, ValueError):
            pass


def _open_up_by_o_path(name, dir_fd):
    """Give the owner's rights back to the folder NAME in DIR_FD. A link is refused by the open, and
    the mode that changes is that of exactly the folder that was opened."""
    fd = os.open(name, os.O_PATH | os.O_NOFOLLOW | os.O_DIRECTORY, dir_fd=dir_fd)
    try:
        mode = os.fstat(fd).st_mode
        if mode & stat.S_IRWXU != stat.S_IRWXU:
            os.chmod(f"/proc/self/fd/{fd}", stat.S_IMODE(mode) | stat.S_IRWXU)
    finally:
        os.close(fd)


def _open_up_by_name(name, dir_fd):
    """The same where there is no O_PATH (macOS): a chmod that does not follow a link."""
    mode = os.stat(name, dir_fd=dir_fd, follow_symlinks=False).st_mode
    if stat.S_ISDIR(mode) and mode & stat.S_IRWXU != stat.S_IRWXU:
        os.chmod(name, stat.S_IMODE(mode) | stat.S_IRWXU, dir_fd=dir_fd, follow_symlinks=False)


if hasattr(os, "O_PATH"):
    _open_up = _open_up_by_o_path
elif os.chmod in os.supports_dir_fd and os.chmod in os.supports_follow_symlinks:
    _open_up = _open_up_by_name
else:
    _open_up = None  # no safe way: a closed folder stays, and is named


def _give_rights(top):
    """The owner's rights on TOP and every folder below it, parents first, so each can be listed."""
    if _open_up is None:
        return
    _open_up(top, None)
    for _, folders, _, dir_fd in os.fwalk(top):  # follows no link
        for name in folders:
            try:
                _open_up(name, dir_fd)
            except OSError:
                pass  # fwalk names links to folders here too; the others still need their rights


def _delete_tree(top):
    """rmtree works by descriptor where it can (shutil.rmtree.avoids_symlink_attacks)."""
    shutil.rmtree(top, ignore_errors=True)


def remove_tree(top):
    """Remove the folder TOP and all in it; True when it is gone. Two passes at most, so it ends even
    while a program goes on writing there. No OSError leaves it; a signal's SystemExit does."""
    for _ in range(2):
        for step in (_give_rights, _delete_tree):
            try:
                step(os.fspath(top))
            except (OSError, RecursionError):  # older Pythons walk and delete with recursion
                pass
        try:
            os.lstat(top)
        except FileNotFoundError:
            return True
        except OSError:
            pass
    return False  # something stays


def remove_at_the_end(top, stays):
    """remove_tree for the last cleanup; TOP is added to STAYS when it is not gone, also when a signal
    goes on. A signal in the middle of the removal starts it once more, so it is not left half done."""
    gone = False
    try:
        try:
            gone = remove_tree(top)
        except SystemExit:
            gone = remove_tree(top)  # once more: the next signals are ignored by now
            raise
    finally:
        if not gone:
            stays.append(str(top))


MAX_MUTANT_TIMEOUT = 3600  # a crew-heavy slot; also the ceiling on the baseline run


def default_mutant_timeout(baseline_secs, test_timeout):
    """Whole seconds: max(60, 3 x the unmutated suite's wall time, rounded up), plus room for two
    tests that each wait out the bats watchdog (TEST_TIMEOUT seconds), at most MAX_MUTANT_TIMEOUT."""
    return min(MAX_MUTANT_TIMEOUT, max(60, math.ceil(3 * baseline_secs)) + 2 * int(test_timeout))


def valid_mutant_timeout(value):
    return (isinstance(value, int) and not isinstance(value, bool)
            and 1 <= value <= MAX_MUTANT_TIMEOUT)


BY_CAP = 120
_ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]"               # CSI
                   r"|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)"       # OSC
                   r"|\x9b[0-?]*[ -/]*[@-~]"                  # 8-bit CSI
                   r"|\x1b[@-Z\\-_]")                          # two-character sequences
_FAILING = (re.compile(r"^not ok \d+ (.*)"), re.compile(r"^(?:FAIL|ERROR): (\S+) \((\S+)\)"))


def clean_name(name):
    """A test name is data from the suite's output: escape sequences and every control, format,
    surrogate, private-use, unassigned, line and paragraph separator character out, at most BY_CAP long."""
    name = _ANSI.sub("", name)
    name = "".join(c for c in name if unicodedata.category(c)[0] != "C"
                   and unicodedata.category(c) not in ("Zl", "Zp"))
    return name[:BY_CAP].strip()


def first_failing(output):
    """The first failing test's name in a suite's output (bats TAP `not ok N name`, unittest
    `FAIL: test (module.Class.test)`), cleaned, or None when there is none to parse."""
    for line in output.split("\n"):
        line = line.rstrip("\r")
        m = _FAILING[0].match(line)
        if m:
            name = re.sub(r"\s+#.*$", "", m.group(1))
        else:
            m = _FAILING[1].match(line)
            if not m:
                continue
            test, where = m.groups()
            name = where if where.endswith("." + test) else f"{where}.{test}"
        name = clean_name(name)
        return name or None
    return None


def stop_group(proc):
    """End the suite's process group, by its exact pgid: TERM, then KILL after 2 s if any of it
    is still there. The KILL is in a `finally`: however the grace ends (a signal's SystemExit
    included) the group is not left running. A pid that is not a real int above 1 raises
    safe_kill.UnsafeTarget, which is not caught here."""
    pgid = proc.pid
    gone = False
    try:
        try:
            safe_kill.kill_group(pgid, signal.SIGTERM)
        except (ProcessLookupError, PermissionError):
            gone = True
            return
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            proc.poll()  # reap the leader, or the group never looks empty
            try:
                safe_kill.kill_group(pgid, 0)
            except (ProcessLookupError, PermissionError):  # macOS: EPERM once only zombies are left
                gone = True
                return
            time.sleep(0.05)
    finally:
        if not gone:
            try:
                safe_kill.kill_group(pgid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass


def sweep_group(pgid):
    """KILL whatever is left of a finished suite's group (a daemon it started). A pgid that is not a
    real int above 1 raises safe_kill.UnsafeTarget, which is not caught here."""
    try:
        safe_kill.kill_group(pgid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass


_HANDLED = []  # the signals main() took over (not those it found already ignored)
_STATE = {"spawning": False, "pending": None}


def on_signal(signum, frame):
    """End the run: the first signal makes the handled ones ignored (cleanup runs to the end), then
    exits 128 + SIGNUM through the cleanup paths. While the suite is being started it only notes
    the signal, so the child can't be left unowned between fork and exec."""
    for sig in _HANDLED:
        signal.signal(sig, signal.SIG_IGN)
    if _STATE["spawning"]:
        _STATE["pending"] = signum
        return
    sys.exit(128 + signum)


class LaunchError(Exception):
    """The suite could not be started: its confinement was refused in the child (SubprocessError) or the
    launch failed (OSError, for instance a suite command that is gone), or the run's folders could not
    be made (OSError). The original is __cause__."""


def run_suite(cmd, cwd, env, timeout=None):
    """Run the suite in its own process group, confined (signal_scope) so it can signal nothing outside
    itself. Returns (returncode, output, timed_out); LaunchError when it could not be started."""
    proc = None
    _STATE["pending"] = None
    _STATE["spawning"] = True
    try:
        try:
            proc = subprocess.Popen(cmd, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, text=True, errors="replace",
                                    start_new_session=True, preexec_fn=signal_scope.preexec())
        except (subprocess.SubprocessError, OSError) as e:  # the launch itself, nothing else
            raise LaunchError(str(e)) from e
        _STATE["spawning"] = False
        if _STATE["pending"] is not None:
            sys.exit(128 + _STATE["pending"])
        out, _ = proc.communicate(timeout=timeout)
        sweep_group(proc.pid)
        return proc.returncode, out, False
    except subprocess.TimeoutExpired:
        stop_group(proc)
        try:
            proc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            pass  # something outside the group still holds the pipe; the group is gone
        return proc.returncode, "", True
    except BaseException:
        _STATE["spawning"] = False
        held = _STATE["pending"]
        if proc is not None:
            stop_group(proc)
        if held is not None:
            sys.exit(128 + held)  # a signal held while the suite started, even if the start failed
        raise


TAIL_LINES = 60
TAIL_LINE_CAP = 500


def hidden(char):
    """True for a character a printed line must not carry: any control, format, surrogate,
    private-use or unassigned one, and the line and paragraph separators."""
    kind = unicodedata.category(char)
    return kind.startswith("C") or kind in ("Zl", "Zp")


def shown_line(line):
    """One line of a suite's output, made safe for a CI log and a terminal: no escape sequences or
    control characters but the tab, no `##[` (a workflow command anywhere in a line), and cut at
    TAIL_LINE_CAP. The caller puts text in front of it, so a leading `::` commands nothing."""
    line = _ANSI.sub("", line)
    line = "".join(c for c in line if c == "\t" or not hidden(c))
    return line.replace("##[", "## [")[:TAIL_LINE_CAP]


def failure_report(suite, rc, output):
    """What a failing unmutated suite did and said, as lines to print. Without them the run says only
    that it fails, and telling a flaky suite from a broken one takes another run."""
    lines = output.split("\n")
    if lines[-1] == "":
        lines.pop()
    report = [f"  suite: {shown_line(shlex.join(suite))}", f"  exit code: {rc}"]
    if not lines:
        return report + ["  the suite printed nothing"]
    tail = lines[-TAIL_LINES:]
    report.append(f"  last {len(tail)} of {len(lines)} lines of its output:")
    return report + [f"  | {shown_line(line)}" for line in tail]


def stays_line(paths):
    """The line that names the folders that could not be removed."""
    return "  could not be removed, stays: " + ", ".join(shown_line(p) for p in paths)


def parses(path, text):
    if path.suffix == ".py" or text.startswith("#!/usr/bin/env python"):
        try:
            compile(text, str(path), "exec")
            return True
        except SyntaxError:
            return False
    if path.suffix in (".sh", ".bash", "") or text.startswith("#!"):
        return subprocess.run(["bash", "-n"], input=text, text=True, capture_output=True).returncode == 0
    return True


class UnsafeLink(Exception):
    pass


def link_in_copy(root, dest, rel, link):
    """Where the copy of the link at REL should point: LINK itself if relative and inside the
    tree, the same file in DEST if absolute and inside the repo; UnsafeLink if it leaves."""
    real_root = os.path.realpath(root)
    if os.path.isabs(link):
        # Resolve the directory only: a link to a link stays a link to that link.
        to = os.path.join(os.path.realpath(os.path.dirname(link)), os.path.basename(link))
        inside = os.path.relpath(to, real_root)
        if inside == os.pardir or inside.startswith(os.pardir + os.sep):
            raise UnsafeLink(f"{rel} -> {link}: the link leaves the tree")
        return str(dest / inside)
    inside = os.path.normpath(os.path.join(os.path.dirname(rel), link))
    if inside == os.pardir or inside.startswith(os.pardir + os.sep):
        raise UnsafeLink(f"{rel} -> {link}: the link leaves the tree")
    return link


def copy_tree(root):
    dest = pathlib.Path(tempfile.mkdtemp(prefix="crewkit-mutate-"))
    try:
        files = subprocess.run(["git", "ls-files", "-co", "--exclude-standard"], cwd=root,
                               capture_output=True, text=True, check=True).stdout.splitlines()
        for rel in files:
            src = root / rel
            if src.is_symlink():
                # Kept a link (git hooks are links to one dispatcher): a copy of its target would
                # run the unmutated text, and every mutant of that target would survive.
                (dest / rel).parent.mkdir(parents=True, exist_ok=True)
                (dest / rel).symlink_to(link_in_copy(root, dest, rel, os.readlink(src)))
            elif src.is_file():
                (dest / rel).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src, dest / rel)
    except BaseException:
        stays = []
        try:
            remove_at_the_end(dest, stays)
        finally:
            if stays:
                say_or_drop(stays_line(stays))
        raise
    return dest


def suite_cmd(root, suite):
    if suite and suite[0] == "bats":
        bats = subprocess.run([str(root / "tools" / "get-bats.sh")], cwd=root,
                              capture_output=True, text=True, check=True).stdout.strip()
        return [bats] + suite[1:]
    return suite


SLICE = re.compile(r"([0-9]{1,6})/([0-9]{1,6})\Z")


class UsageError(Exception):
    pass


def parse_slice(text):
    """K/N as (K, N), 1 <= K <= N, or UsageError."""
    m = SLICE.match(text)
    if not m or not 1 <= int(m.group(1)) <= int(m.group(2)):
        raise UsageError(f"--slice wants K/N with 1 <= K <= N (whole numbers), not {text[:40]!r}")
    return int(m.group(1)), int(m.group(2))


def slice_of(items, k, n):
    """Every Nth of ITEMS from the Kth (1-based): the same meaning as NAME.json@KofN in the gate lists."""
    return items[k - 1::n]


FIRST = re.compile(r"([0-9]{1,6})\Z")


def parse_first(text):
    """K as a whole number >= 1, or UsageError."""
    m = FIRST.match(text)
    if not m or int(m.group(1)) < 1:
        raise UsageError(f"--first wants a whole number of at least 1, not {text[:40]!r}")
    return int(m.group(1))


def parse_args(argv):
    """(slice or None, baseline_only, first or None, specs), or UsageError."""
    slice_, baseline, first, specs = None, False, None, []
    args = list(argv)
    while args:
        a = args.pop(0)
        if a == "--slice" or a.startswith("--slice="):
            if slice_ is not None:
                raise UsageError("--slice given twice")
            if a == "--slice":
                if not args:
                    raise UsageError("--slice wants K/N")
                a = args.pop(0)
            else:
                a = a[len("--slice="):]
            slice_ = parse_slice(a)
        elif a == "--first" or a.startswith("--first="):
            if first is not None:
                raise UsageError("--first given twice")
            if a == "--first":
                if not args:
                    raise UsageError("--first wants a number K")
                a = args.pop(0)
            else:
                a = a[len("--first="):]
            first = parse_first(a)
        elif a == "--baseline":
            baseline = True
        elif a.startswith("-"):
            raise UsageError(f"unknown option {a[:40]!r}")
        else:
            specs.append(a)
    if slice_ and baseline:
        raise UsageError("--baseline and --slice can't be combined")
    if first is not None and baseline:
        raise UsageError("--baseline and --first can't be combined")
    if not specs:
        raise UsageError("--slice, --first and --baseline need a spec" if slice_ or baseline or first else "no spec given")
    return slice_, baseline, first, specs


def up(secs):
    """SECS rounded up to the next 0.1 s (a rate that was measured never shows as 0.0)."""
    return math.ceil(round(secs * 10, 6)) / 10


def timing_line(baseline_secs, durations, baseline_only):
    """The line after a spec's summary: the baseline, and K mutants in T s, P s a mutant (max X s)."""
    line = f"  timing: baseline {baseline_secs:.1f} s"
    if baseline_only:
        return line
    if not durations:
        return line + "; no mutants run"
    total = sum(durations)
    return (f"{line}; {len(durations)} mutants in {up(total):.1f} s, {up(total / len(durations)):.1f} s a mutant"
            f" (max {up(max(durations)):.1f} s)")


def run_spec(root, spec_path, test_timeout, slice_=None, baseline_only=False, first=None):
    spec = json.loads(spec_path.read_text())
    if "mutant_timeout" in spec and not valid_mutant_timeout(spec["mutant_timeout"]):
        say(f"{spec['target']}:\n  mutant_timeout must be a whole number of seconds, 1 to {MAX_MUTANT_TIMEOUT}")
        return 1
    if (root / spec["target"]).is_symlink():
        say(f"{spec['target']}:\n  the target is a symlink; name the file it points to")
        return 1
    try:
        tree = copy_tree(root)
    except UnsafeLink as e:
        say(f"{spec['target']}:\n  can't copy the tree: {e}")
        return 1
    work = None
    try:
        # Outside the tree, which is the suite's cwd. A short name: suites make Unix sockets below it.
        work = os.path.abspath(tempfile.mkdtemp(prefix="mut-"))
        target = tree / spec["target"]
        original = target.read_text()
        cmd = suite_cmd(root, spec["suite"])

        said = []  # the last run's output, for the report of a failing baseline

        clocked = [0.0]  # the last run's seconds: the suite alone, not the removal after it
        runs = itertools.count(1)

        def suite(timeout=None):
            # This run's TMPDIR, of one width in every run: a socket path that fits in one fits in all.
            own = os.path.join(work, f"{next(runs):04d}")
            try:
                os.mkdir(own, 0o700)
                os.chmod(own, 0o700)  # whatever the umask
                fresh = tempfile.mkdtemp(dir=work)
            except OSError as e:
                raise LaunchError(str(e)) from e  # no folders, no run: not a kill and not a survivor
            env = dict(os.environ, BATS_TEST_TIMEOUT=test_timeout)
            env["PYTHONPYCACHEPREFIX"] = fresh
            env["TMPDIR"] = own
            env.pop("PYTHONDONTWRITEBYTECODE", None)
            # A suite child that ignores the environment (python3 -I/-E, a reset env) ignores the prefix
            # too and uses the in-tree cache, so drop the target's own bytecode before each run.
            for stale in (target.parent / "__pycache__").glob(f"{target.stem}.*.pyc"):
                stale.unlink(missing_ok=True)
            try:
                began = time.monotonic()
                result = run_suite(cmd, tree, env, timeout)
                clocked[0] = time.monotonic() - began
            finally:
                # At once, so the space in use never adds up over the mutants.
                remove_tree(own)
                remove_tree(fresh)
            said[:] = [result[1]]
            return result

        say(f"{spec['target']}:")
        rc, _, timed_out = suite(MAX_MUTANT_TIMEOUT)
        baseline_secs = clocked[0]
        if timed_out:
            say(f"  the unmutated suite timed out after {MAX_MUTANT_TIMEOUT} s; fix it first")
            return 1
        if rc != 0:
            say("  the unmutated suite fails; fix it first")
            for line in failure_report(spec["suite"], rc, said[0]):
                say(line)
            return 1
        durations = []  # one per mutant whose suite ran, a TIMEOUT at its limit
        bad = 0
        timeouts = 0
        try:
            limit = spec.get("mutant_timeout") or default_mutant_timeout(baseline_secs, test_timeout)
            mutants = spec["mutants"] if slice_ is None else slice_of(spec["mutants"], *slice_)
            selected = len(mutants)
            if first is not None:
                mutants = mutants[:first]
            for m in mutants:
                n = original.count(m["old"])
                if n != 1:
                    say(f"  NOT APPLIED  {m['name']} (old text found {n} times)")
                    bad = 1
                    continue
                mutated = original.replace(m["old"], m["new"])
                if not parses(target, mutated):
                    say(f"  INVALID      {m['name']} (the mutant doesn't parse; fix it)")
                    bad = 1
                    continue
                if baseline_only:
                    continue
                target.write_text(mutated)
                rc, output, timed_out = suite(limit)
                durations.append(limit if timed_out else clocked[0])
                target.write_text(original)
                if timed_out:
                    timeouts += 1
                    bad = 1
                    say(f"  TIMEOUT      {m['name']} (limit {limit} s, baseline {baseline_secs:.1f} s)")
                    if timeouts == 1 and baseline_secs > limit / 2:
                        say(f"  too loaded to judge: the unmutated suite alone took {baseline_secs:.1f} s, more than"
                            f" half the {limit} s limit; a TIMEOUT still fails the run")
                    continue
                killed = rc != 0
                by = first_failing(output) if killed else None
                say(("  killed       " if killed else "  SURVIVED     ") + m["name"] + (f"  [by: {by}]" if by else ""))
                bad |= not killed
            total = len(mutants)
            tags = ([f"slice {slice_[0]}/{slice_[1]}"] if slice_ else []) + (
                [f"first {total} of {selected}"] if first is not None else [])
            tag = ", ".join(tags) + ": " if tags else ""
            if baseline_only:
                say("  a mutant did not apply or was invalid" if bad else f"  baseline passes; all {total} mutants apply")
            elif bad:
                note = f" ({timeouts} timed out)" if timeouts else ""
                say(f"  {tag}a mutant survived, timed out, did not apply or was invalid{note}")
            else:
                say(f"  {tag}all {total} mutants killed")
            say(timing_line(baseline_secs, durations, baseline_only))
        except SystemExit as e:
            # A handled signal (on_signal, run_suite) ends the run with 128 + N, here or anywhere after the
            # baseline up to the timing line: keep the measurement of the mutants that finished (the one
            # running is not counted). The exit status is unchanged, so a failed print (a closed pipe) is
            # ignored and its output sent to /dev/null (say_or_drop).
            if not baseline_only and isinstance(e.code, int) and e.code > 128:
                say_or_drop(timing_line(baseline_secs, durations, False) + f"; cut short by signal {e.code - 128}")
            raise
        return bad
    finally:
        stays = []
        try:
            remove_at_the_end(tree, stays)
        finally:
            try:
                if work is not None:
                    remove_at_the_end(work, stays)
            finally:
                if stays:
                    say_or_drop(stays_line(stays))


def main(argv):
    signal.signal(signal.SIGCHLD, signal.SIG_DFL)  # an ignored SIGCHLD makes subprocess read every result as 0
    if not argv or any(a in ("-h", "--help") for a in argv):
        print(__doc__.strip(), file=sys.stderr if not argv else sys.stdout)
        return 2 if not argv else 0
    try:
        slice_, baseline_only, first, specs = parse_args(argv)
    except UsageError as e:
        print(f"mutate.py: {e}", file=sys.stderr)
        return 2
    test_timeout = os.environ.get("MUTATE_BATS_TEST_TIMEOUT", "45")
    if not (test_timeout.isascii() and test_timeout.isdigit() and len(test_timeout) <= 4
            and 1 <= int(test_timeout) <= MAX_MUTANT_TIMEOUT):
        print(f"mutate.py: MUTATE_BATS_TEST_TIMEOUT must be a whole number of seconds, 1 to {MAX_MUTANT_TIMEOUT}",
              file=sys.stderr)
        return 2
    for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        if signal.getsignal(sig) is not signal.SIG_IGN:
            _HANDLED.append(sig)
            signal.signal(sig, on_signal)
    if not heavy_lock.proof():
        print(heavy_lock.refusal("mutate.py", "python3 tools/mutate.py SPEC.json"), file=sys.stderr)
        return 1
    reason = signal_scope.refusal_reason()
    if reason is not None:
        print(f"mutate.py: refusing to run: {reason}", file=sys.stderr)
        return 1
    root = pathlib.Path(subprocess.run(["git", "rev-parse", "--show-toplevel"],
                                       capture_output=True, text=True, check=True).stdout.strip())
    try:
        return max(run_spec(root, pathlib.Path(a), test_timeout, slice_, baseline_only, first) for a in specs)
    except LaunchError as e:
        again = signal_scope.refusal_reason()  # the likely reason: Popen reports only "preexec_fn"
        why = "no reason found on a second check" if again is None else again
        print(f"mutate.py: the suite could not be started, the run is stopped: {e} ({why})", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
