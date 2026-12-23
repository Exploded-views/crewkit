#!/usr/bin/env python3
"""heavy_lock.py: does this process hold the machine's heavy lock? The one check for every heavy
runner (tools/mutate.py, tools/mutate.sh, tools/mutate-check-workflows.py, tools/linux-gate.sh).

A heavy job (a mutation run, a full suite, coverage, perf) runs one at a time per machine under
  heavyq.sh <secs> <command>                suites, mutants, builds
  heavyq.sh --mode gate <secs> <command>    a whole gate (make ci, the Linux gate): one hold with a longer time cap than `run`
  heavyq.sh --mode bench <secs> <command>   benchmarks: exclusive
(Here and in the advice below: your own wrapper that runs one heavy job at a time (called heavyq.sh here).)
or, the legacy way, flock ~/.local/state/crew/heavy.lock <command>. `run` holds heavy.lock SHARED
on one inherited descriptor and heavy.slotN (N = 1, 2, 3, ...; same directory) EXCLUSIVE on another;
`bench` and a raw flock hold heavy.lock EXCLUSIVE. heavy.queue (same directory) is the one slot of
`--queue` (see "The queue" below); proof() never treats a hold on it as a heavy-lock hold.

What counts as a hold. This process has an inherited descriptor on the heavy lock file (same
st_dev/st_ino), AND the lock is held right now. "Held" is read with FRESH descriptors this check
opens itself, never with flock on an inherited one: flock converts a descriptor's lock in place
(and on Linux a failed non-blocking conversion can drop the lock), so touching an inherited
descriptor could downgrade a bench or give up a run's share. A probe is a new open file
description, so it conflicts with every inherited lock, ours included, and each probe lock is
released at once.
  1. LOCK_EX|LOCK_NB on a fresh descriptor must fail with EWOULDBLOCK. If it succeeds nobody holds
     the lock: release it and refuse.
  2. LOCK_SH|LOCK_NB on a fresh descriptor: if it fails, the holder is exclusive (bench, raw flock)
     and that is a hold. If it succeeds, the holder is shared (a `crew-heavy run`, ours or a
     sibling's), and a shared lock alone proves nothing about which run holds a slot, so also
     require an inherited descriptor on a heavy.slotN file (N = 1-999) in the lock's directory whose
     LOCK_EX|LOCK_NB on a fresh descriptor fails (the slot is held).

Where it applies. Only where the DEFAULT crew state dir (~/.local/state/crew, ~ from the password
database, not $HOME) exists, or where a valid configured lock is named, or where bitc keeps slots
for this user (~/.local/state/bitc or ~/.config/bitc/bitc.toml exists, by os.path.lexists, so a
dangling link counts): elsewhere (public installs, GitHub-hosted runs, containers) nothing shares a
lock and the check passes as "no crew state dir: unguarded". Where only bitc's state exists, the
check applies to the default lock path and, with no hold, refuses (it makes no directory). Where
none of the three exists but BITC_JOB is set and the bitc check refused (also with no password
database entry), the result is a refusal that carries the bitc reason, not "unguarded". No
environment variable switches the check off (BITC_DIR, BITC_CONFIG, BITC, HOME, XDG_*, CI,
GITHUB_ACTIONS change nothing). So CI and the old gate-container token are no longer accepted
reasons: where the dir exists they would let an environment variable switch the guard off. The
lock path is the user-only crewkit setting `heavy_lock` (read only from ~/.claude/crewkit.md by
lib/settings.sh; a leading ~/ is the home), else the default. A configured path moves the lock
but cannot switch the guard off: the default dir's existence enforces it. CREWKIT_HEAVY_LOCK
overrides the path, and enforces the check regardless of any dir, only with
CREWKIT_HEAVY_LOCK_TEST=1 (the tests).

A bitc hold. crew-heavy is a wrapper over `bitc run`, the machine's slot pool runner, and a job it
starts may hold no flock at all. `bitc run` exports BITC_JOB (the job id) into the job; that counts as
a hold only when ALL of these are true, and any doubt is "not a bitc hold" (the flock checks above then
decide, unchanged, so old and new callers both pass during the switch):
  - BITC_JOB is set and well formed (6-32 lowercase hex digits);
  - the bitc binary is ONLY <home>/.local/bin/bitc (home from the password database); it, its
    directory and that directory's parent must be ours, not links, not group- or other-writable, and
    its sha256 must equal the one install.sh recorded in ~/.local/share/crewkit/bitc.sha256. A missing,
    malformed or mismatching record, or a replaced binary, is a refusal, and that binary is never run,
    not even to ask its version: the reason names the version this tree's pins/bitc.env pins (read as
    text; "unknown" when it can't be), gives the command that shows the installed one, and says that
    ./install.sh --only bitc --yes reinstalls the pin but refuses a downgrade unless
    --allow-downgrade is given. BITC, PATH and BITC_CONFIG are never used to find the binary or
    its config, and a BITC_DIR that is not the canonical state dir is refused;
  - it runs as `bitc --state-dir ~/.local/state/bitc --config ~/.config/bitc/bitc.toml status --json`
    (global flags before the subcommand; --config is always passed: an absent host file refuses the
    hold with a reason naming it, since bitc 0.1.4 then lists no pools or exits 78, and an existing
    one that is not ours, is a link, or is group- or other-writable refuses it too) with an environment of HOME, PATH and LC_ALL only, under a
    timeout (BITC_TIMEOUT), exits 0, and lists a holder whose job is exactly BITC_JOB in the heavy,
    gate, bench or short pool (never light), in a slot within that pool's size;
  - that holder's pid is this process or one of its ancestors, read from one `ps` snapshot of the real
    parent chain, never from an environment variable. A job id copied into a process bitc did not
    start fails here.
BITC_POOL, BITC_SLOT and BITC_HOLD are not read. Bitc missing or unsafe, a timeout, any non-zero
exit (usage 64, state dir refused 78), unparsable or oddly shaped JSON, and a pid that is not an
ancestor are all refusals of this path, never a pass; the refusal text then adds "bitc: <why>".
Tests only: with CREWKIT_HEAVY_LOCK_TEST=1 and CREWKIT_HEAVY_LOCK set (the flock path's switch),
BITC, BITC_DIR and BITC_CONFIG name the binary and its state, run with the caller's environment.
Residuals: the hash catches an accidental or wrong replacement of the binary, not a same-user
writer who also rewrites the record (the flock path has the same limit, as does "a python3 earlier
on PATH"); the hash is read from the opened file but the file is exec'd by path afterwards. Pid reuse: a listed holder whose `bitc run`
died and whose pid an ancestor of a job-id copier reuses would pass; bitc lists a holder only while
its ticket exists, which was not verified to be tied to the slot lock.

A failed lookup of the setting refuses (never "unguarded"): when ~/.claude/crewkit.md exists and
names `heavy_lock` (a file without that key needs no lookup and no bash), a user file that isn't
ours or is writable by others (lib/settings.sh would skip it), a
timeout, a missing or failing bash, a non-zero exit, or a value that is not an absolute path to a
regular, non-symlink file in an existing directory is a refusal that names the failure. The
lookup runs /bin/bash --noprofile --norc with only HOME (from the password database), PATH
and LC_ALL set, so the caller's environment (BASH_ENV, exported functions, PATH) cannot change
its answer; only the last line of its output is read.

The check is advisory: it stops a heavy job started by mistake without the lock, not one that
means to get past it. Every residual within the check:
  - an inherited descriptor on heavy.lock that is open but NOT locked passes while someone else
    holds the lock (the probes see a held lock, not whose it is);
  - likewise a slot descriptor, open but not locked, passes while a SIBLING run holds that slot
    (shared lock plus a slot held by anyone that this process also has open);
  - CREWKIT_HEAVY_LOCK with CREWKIT_HEAVY_LOCK_TEST=1 points the check at any file. That is a
    bypass by design: anyone who can set two environment variables can set them. It exists for
    the tests only;
  - the lock file is identified once and the probes check they opened the same inode, but a lock
    file replaced after the check isn't noticed, and a configured path is lstat'ed once and
    reopened (following links) later, so a same-user swap in between moves the check;
  - the default lock is followed through a symlink (crew-heavy opens that path and follows it
    too); a configured one is refused when it is a link;
  - a probe that wins a free lock or slot holds it for a moment (microseconds) before releasing;
    a concurrent `crew-heavy run` choosing a slot at that instant fails its non-blocking try and
    polls again (CREW_HEAVY_POLL). Harmless, and left as is.
And outside the check, the interpreter that runs it: the shell callers (tools/linux-gate.sh,
tools/mutate.sh) run `python3 -I`, which ignores PYTHON* variables and the user site, but a
python3 earlier on PATH still replaces the check. The in-process callers (tools/mutate.py,
tools/mutate-check-workflows.py) run it in their own interpreter, so PYTHONPATH, PYTHONHOME and
a python3 on PATH, set by whoever starts them, can replace it too.

  python3 tools/heavy_lock.py [NAME]   exit 0 if the lock is held, else 1 with why on stderr

The command line (every form below) first sets SIGCHLD to its default, as tools/mutate.py does: with
it ignored, subprocess reads every exit code as 0, and a failed settings lookup would be taken for "no
setting". The runner that --queue execs then starts with the default too. Importing this file changes no signal.

The queue. One heavy job running at a time per user, the rest waiting their turn:
  python3 tools/heavy_lock.py --queue --runner ABS_RUNNER [--expect SECS] SECS CMD [ARGS...]
runs `ABS_RUNNER run SECS CMD [ARGS...]` (ABS_RUNNER: a queue wrapper of your own) once it holds the slot.
  - The short lane. --expect is the declared expected duration (plain decimal, 1 to 3600, the same rules
    as SECS; a bad one is usage, 64, before any ticket; it comes after --runner's value and before SECS).
    Below SHORT_LANE_SECS (120) the job goes to the short lane; with no --expect, or 120 and more, to the
    heavy lane (119 is short, 120 heavy). The short lane has its own slot, <heavy slot>.short, exactly one
    whatever CREWKIT_HEAVY_QUEUE_SLOTS says, opened and checked like the heavy slot; a short job never opens
    a heavy slot and a heavy job never opens the short one, so one short job runs beside the heavy lane.
    Each lane is first come, first served on its own: short tickets are heavy.queue.s.<20 digits>.<pid>, a
    waiter looks only at its own lane's tickets, one guard file serves both, and the next ticket number is
    above the highest of both lanes. The runner is called as `ABS_RUNNER short CAP CMD [ARGS...]`, CAP the
    smaller of SECS and 120 (as a plain decimal number): the runner ends a short job at the lane's limit, and
    a job between its declared time and 120 s runs on, never moved to the heavy lane (that could put two
    jobs in one slot). A heavy job is called as `run SECS`, SECS as given. The waiting line of a short job is
    `heavy_lock: waiting for the short slot (<path>)`.
  - python3 tools/heavy_lock.py --queue-status prints `heavy: running=N waiting=N` and
    `short: running=N waiting=N` and exits 0 (running = the slots of the lane held now; waiting = its live
    tickets, one that cannot be probed counts). It is read only: it creates and removes nothing, not even a
    dead ticket, and probes with a shared non-blocking lock on a fresh descriptor, released at once; it never
    probes the heavy lock's own file. A slot file that does not exist is running=0. Any argument is usage
    (64); a missing directory or a failed settings lookup is 75 with a `heavy_lock: ` line.
  - The slot is the file heavy.queue in the directory of the heavy lock (the configured `heavy_lock`
    setting's directory, else the default lock's, home from the password database). The queue makes no
    directory, ever: when the crew state directory is missing it refuses (75), because making it would
    turn proof() from "unguarded" to enforced for every heavy runner on that host. The file is made
    0600 when missing, opened without following a link, and must be a regular file that is ours (a link,
    directory, FIFO, other type or another owner is refused, and a FIFO never blocks the open). A failed
    lookup of the setting is a refusal too, never the default.
  - The slot must not be the lock proof() would check (CREWKIT_HEAVY_LOCK under the test flag, else the
    setting, else the default): a slot with the lock's path, or the same file as the lock (a hard link),
    is refused (75) before any flock. A lock that does not exist cannot match by file, and is no error.
  - Admission is in arrival order. Every job first makes a ticket, a file in the slot's directory named
    heavy.queue.t.<20-digit number>.<pid> (matched in full; nothing else in the directory is ever
    touched). The number is time.monotonic_ns(), or one above the highest ticket number there is when
    that is larger (so it is strictly the largest, whatever the clock's tick). It is taken and the name
    published (a hard link of a private temporary file, heavy.queue.n.<pid>.<hex>, which holds an
    exclusive flock from before the link) while holding an exclusive flock on the guard file
    heavy.queue.guard (same directory, opened like the slot, made 0600 when missing, and not the
    heavy lock by path or file), so a later ticket always sorts later.
    The tickets sort by number, then by pid as a number. Only the head of the line, the lowest LIVE ticket,
    tries the slot, with a non-blocking exclusive flock; a job never blocks in flock on a slot, it polls
    (every 0.5 s). No shortcut: a job admitted on its first try still made a ticket and removed it.
  - A ticket is live when a non-blocking exclusive flock on a fresh descriptor fails: its owner holds that
    lock for as long as it waits, and the kernel drops it when the owner dies (any signal, kill -9), so no
    pid, clock or boot time enters into it. Each poll probes every ticket and removes the dead ones. A
    ticket that cannot be probed (a link, not a regular file, not ours, not openable) is not removed and
    counts as live; when one is ahead of this job it prints once
    `heavy_lock: the heavy queue is held by <path>, which cannot be checked`. A ticket or temporary file
    that is the heavy lock's own file is never probed or removed. The guard holder removes leftover
    temporary files. Each poll also checks the job's own ticket is still the file it made: if it is gone or
    replaced the job exits 75 ("lost my place in the heavy queue") and never takes a new place.
  - If a ticket cannot be made (no space, no permission, no hard links, the guard cannot be opened or is
    the heavy lock), the exit is 75 and the job never falls back to a plain blocking flock. Every way
    out (admitted, 130, 75) removes the job's own ticket and closes its descriptors; SIGTERM and SIGHUP
    end the process without that, and the leftover ticket is removed as dead by the next poll.
  - Waiting: if the first try does not admit the job, this prints exactly one line,
    `heavy_lock: waiting for the heavy slot (<path>)`, on stderr. A job that was admitted at once prints
    nothing.
  - Then the process removes its ticket and execs the runner (no shell, no PATH lookup), and the runner
    inherits the one slot descriptor it took (and no other), so the slot stays held for as long as the job
    (and anything it starts that keeps the descriptor) lives, however the job ends. The exit code is the
    job's own: the runner's, or 128+n when a signal ended it, as the shell shows it.
  - Test only, with CREWKIT_HEAVY_LOCK_TEST=1: CREWKIT_HEAVY_QUEUE_POLL (decimal seconds, above 0, at most
    60) sets the poll interval, and CREWKIT_HEAVY_QUEUE_SLOTS (1 to 9) makes the slots <slot>, <slot>.2 ...
    <slot>.N. How a production multi-slot queue names its slots is not decided here: the code takes a list
    of slot paths. A bad value is a usage error (64), found before any ticket.
  - SECS is a whole number from 1 to 3600 (the `run` cap), in plain decimal. It is checked before any
    ticket is made, so a usage error never waits.
  - Exit codes: 64 usage (--runner missing or not absolute, SECS not a whole number from 1 to 3600 in
    plain decimal, no CMD, a bad test setting); 75 the slot cannot be taken, the place was lost, or a
    ticket cannot be made (see docs/exit-codes.md); 127 the runner could not be run; 130 an interrupt
    (Ctrl-C) while waiting for the guard or the slot.
    Each prints a `heavy_lock: ` line on stderr and runs nothing. The runner may return 64, 75 or 127 on
    its own: only the ones with a `heavy_lock: ` line came from here.
Residuals:
  (a) One running job per OS user, not per host: the slot lives in that user's state directory, and the
      jobs of other users are not counted.
  (b) By design, a background child that the job leaves holding the descriptor keeps the slot busy until
      it exits.
  (c) Waiters are served in the order their tickets were published (under the guard), per host and on a
      local filesystem only (flock over NFS is emulated and per process; a filesystem without hard links
      makes every arrival exit 75). A waiter that is alive but never polls (stopped with SIGSTOP) holds
      the line until it ends or continues; a process stopped while holding the guard (a window of
      microseconds) stops new arrivals, which print nothing. A same-user process can forge or hold a low
      ticket, or leave a ticket that cannot be probed, and so hold the line: like the rest of this module,
      the queue is advisory against mistakes, not against a hostile process of the same user. A non-queue
      holder of a slot (a raw flock on heavy.queue) is still respected; it is not in the line.
  (d) There is no PATH lookup and no default runner: ABS_RUNNER is always given.
  (e) The seam CREWKIT_HEAVY_QUEUE (the slot's path) works only with CREWKIT_HEAVY_LOCK_TEST=1.
  (f) The slot file must not be deleted or replaced while a job runs or waits: a new file is a new
      lock, and lets a second job in. (The guard, likewise: a replaced guard lets two arrivals publish
      at once, and their order is then not kept.)
  (g) The slot is held only while some process keeps the inherited descriptor open: the runner and its
      children must not close or reuse it (a runner that closes inherited descriptors, or dup2s over
      the slot's number, frees the slot while the job still runs).
"""
import errno
import fcntl
import hashlib
import json
import os
import pwd
import re
import signal
import stat
import subprocess
import sys
import time

TICKET_NAME = re.compile(r"heavy\.queue\.t\.([0-9]{20})\.([0-9]+)")   # a waiter's ticket, matched in full
SHORT_TICKET_NAME = re.compile(r"heavy\.queue\.s\.([0-9]{20})\.([0-9]+)")   # a short-lane waiter's ticket
LANES = {"t": TICKET_NAME, "s": SHORT_TICKET_NAME}   # the ticket kind of each lane: heavy, short
SHORT_LANE_SECS = 120   # a declared time below this goes to the short lane
TEMP_NAME = re.compile(r"heavy\.queue\.n\.[0-9]+\.[0-9a-f]+")   # a ticket's temporary name, matched in full
GUARD_NAME = "heavy.queue.guard"
QUEUE_POLL_SECS = 0.5   # how often a waiter looks at the line
QUEUE_POLL_MAX = 60     # the most the test setting CREWKIT_HEAVY_QUEUE_POLL may name
TEST_FLAG = "CREWKIT_HEAVY_LOCK_TEST"
SLOT_NAME = re.compile(r"heavy\.slot[1-9][0-9]{0,2}")   # heavy.slotN: any count of slots
UNGUARDED = "no crew state dir: unguarded"
BASH = "/bin/bash"
LOOKUP_TIMEOUT = 10
BITC_JOB = re.compile(r"[0-9a-f]{6,32}")
BITC_POOLS = ("heavy", "gate", "bench", "short")   # the pools whose holders are heavy jobs (not light)
BITC_TIMEOUT = 10
RUN_CAP_SECS = 3600   # the time cap of a `run` hold: a larger SECS is a usage error
BITC_WHY = None   # why the last bitc check refused, when BITC_JOB was set
CHECKED = None   # the lock path the last proof() looked at
WHY = None       # why the last proof() refused, when it is more than "not held"


def home():
    """The home directory from the password database (HOME can point anywhere), or None."""
    try:
        return pwd.getpwuid(os.getuid()).pw_dir
    except KeyError:   # a uid with no passwd entry
        return None


def default_lock():
    """~/.local/state/crew/heavy.lock, or None with no home."""
    h = home()
    return os.path.join(h, ".local", "state", "crew", "heavy.lock") if h else None


def configured_lock():
    """(path, error): the user-only `heavy_lock` setting (lib/settings.sh reads it from
    ~/.claude/crewkit.md only). (None, None) when there is no user file or no setting; an error
    string for any failed lookup or bad value, which the caller must treat as a refusal."""
    h = home()
    user_file = os.path.join(h, ".claude", "crewkit.md") if h else ""
    if not h or not os.path.isfile(user_file):
        return None, None
    # lib/settings.sh skips a user file that isn't ours or is writable by others, and the setting
    # would then read as empty: fail closed here instead, by a rule that covers both views of the
    # file. settings.sh tests ownership through a link (-O) but world-writability on the link
    # itself (find -perm -002; every symlink is 0777 on Linux), and a world-writable target behind
    # a plain link passes it on some systems. Here the file fails if EITHER the link or its target
    # is not ours or is world-writable.
    try:
        views = (os.lstat(user_file), os.stat(user_file))
    except OSError as e:
        return None, f"the heavy_lock settings lookup failed: can't read ~/.claude/crewkit.md ({e.strerror})"
    if any(v.st_uid != os.getuid() or v.st_mode & stat.S_IWOTH for v in views):
        return None, "the heavy_lock settings lookup failed: ~/.claude/crewkit.md isn't yours or is writable by others"
    try:
        with open(user_file, encoding="utf-8", errors="replace") as f:
            has_key = re.search(r'^\s*["\']?heavy_lock["\']?\s*:', f.read(), re.M) is not None
    except OSError as e:
        return None, f"the heavy_lock settings lookup failed: can't read ~/.claude/crewkit.md ({e.strerror})"
    if not has_key:   # a superset of what settings.sh can match: no key, no setting, no bash needed
        return None, None
    sh = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "lib", "settings.sh")
    env = {"HOME": h, "PATH": "/usr/bin:/bin", "LC_ALL": "C"}   # nothing from the caller's environment
    try:
        r = subprocess.run([BASH, "--noprofile", "--norc", "-c", 'source "$1" && crew_setting heavy_lock', "_", sh],
                           cwd=h, env=env, capture_output=True, text=True, timeout=LOOKUP_TIMEOUT)
    except subprocess.TimeoutExpired:
        return None, "the heavy_lock settings lookup failed: timed out"
    except OSError as e:
        return None, f"the heavy_lock settings lookup failed: could not run bash ({e.strerror})"
    if r.returncode != 0:
        return None, f"the heavy_lock settings lookup failed: exit {r.returncode}"
    lines = r.stdout.strip().splitlines()
    if not lines or not lines[-1].strip():
        return None, None
    value = lines[-1].strip()
    if value.startswith("~/"):
        value = os.path.join(h, value[2:])
    if not os.path.isabs(value):
        return None, f"the heavy_lock settings lookup failed: the value is not an absolute path: {value}"
    try:
        st = os.lstat(value)
    except OSError:
        return None, f"the heavy_lock settings lookup failed: the value names no file: {value}"
    if not stat.S_ISREG(st.st_mode):
        return None, f"the heavy_lock settings lookup failed: the value is not a regular file (or is a symlink): {value}"
    if not os.path.isdir(os.path.dirname(value)):
        return None, f"the heavy_lock settings lookup failed: the value is in no existing directory: {value}"
    return value, None


def identity(path):
    """(st_dev, st_ino) of the regular file at `path`, opened without blocking; else None."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOCTTY)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        return (st.st_dev, st.st_ino) if stat.S_ISREG(st.st_mode) else None
    finally:
        os.close(fd)


def stat_identity(path):
    """(st_dev, st_ino) of the regular file at `path` by stat, no open (the queue's slot-is-the-lock check must work on a lock it cannot read); else None."""
    try:
        st = os.stat(path)
    except OSError:
        return None
    return (st.st_dev, st.st_ino) if stat.S_ISREG(st.st_mode) else None


def probe(path, mode, ident):
    """Try `mode` | LOCK_NB on a FRESH descriptor, release it at once. True: it was free for `mode`;
    False: it was held (EWOULDBLOCK); None: could not tell (including: not the file `ident`)."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOCTTY)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if (st.st_dev, st.st_ino) != ident or not stat.S_ISREG(st.st_mode):
            return None
        try:
            fcntl.flock(fd, mode | fcntl.LOCK_NB)
        except OSError as e:
            return False if e.errno in (errno.EWOULDBLOCK, errno.EAGAIN) else None
        fcntl.flock(fd, fcntl.LOCK_UN)
        return True
    finally:
        os.close(fd)


def inherited(ident):
    """The descriptors this process has open on the file `ident` (device, inode)."""
    if ident is None:
        return []
    fd_dir = "/proc/self/fd" if os.path.isdir("/proc/self/fd") else "/dev/fd"
    found = []
    for name in os.listdir(fd_dir):
        try:
            fd = int(name)
            st = os.fstat(fd)
        except (ValueError, OSError):
            continue
        if (st.st_dev, st.st_ino) == ident:
            found.append(fd)
    return found


def slot_files(directory):
    """The heavy.slotN files in `directory` (N = 1-999, the whole name), regular files only: a
    symlink, directory or FIFO is skipped and never opened."""
    try:
        names = sorted(n for n in os.listdir(directory) if SLOT_NAME.fullmatch(n))
    except OSError:
        return []
    found = []
    for n in names:
        path = os.path.join(directory, n)
        try:
            if stat.S_ISREG(os.lstat(path).st_mode):
                found.append(path)
        except OSError:
            pass
    return found


def ancestors():
    """The pids of this process and its parents, from ONE `ps` snapshot walked in memory (never from
    the environment), or None when the chain can't be read to the top."""
    ps = next((p for p in ("/bin/ps", "/usr/bin/ps") if os.access(p, os.X_OK)), None)
    if ps is None:
        return None
    try:
        r = subprocess.run([ps, "-A", "-o", "pid=,ppid="], capture_output=True, text=True, timeout=BITC_TIMEOUT)
        if r.returncode != 0:
            return None
        parent = {}
        for line in r.stdout.splitlines():
            pid, ppid = line.split()
            parent[int(pid)] = int(ppid)
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None
    chain, pid = [], os.getpid()
    while pid > 1 and pid not in chain:
        if pid not in parent:
            return None
        chain.append(pid)
        pid = parent[pid]
    return chain


def pinned_bitc_version():
    """The version this tree's pins/bitc.env pins (its last BITC_TAG line, as install.sh reads it),
    taken as text and never run; "unknown" when the file or the tag can't be read."""
    path = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "pins", "bitc.env")
    try:
        with open(path, encoding="ascii", errors="replace") as f:
            tags = re.findall(r"^BITC_TAG=(.*)$", f.read(65536), re.M)
    except OSError:
        return "unknown"
    m = re.fullmatch(r"v([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z][0-9A-Za-z.-]*)?)", tags[-1] if tags else "")
    return m.group(1) if m else "unknown"


def reinstall_advice():
    """What to say when the record can't vouch for the binary: it may be NEWER than the pin, so
    reinstalling is never advised without saying so."""
    return (f"this tree pins bitc {pinned_bitc_version()}; the installed one was not run "
            "(`~/.local/bin/bitc version` shows its version). ./install.sh --only bitc --yes reinstalls "
            "the pin; install.sh refuses a downgrade unless --allow-downgrade is given")


def recorded_bitc_sha256(h):
    """The sha256 install.sh recorded for the bitc it installed (<home>/.local/share/crewkit/bitc.sha256,
    a fixed path, no override), or None when the record is missing, unreadable, not ours, writable by
    others, or not exactly one 64-digit hex line."""
    path = os.path.join(h, ".local", "share", "crewkit", "bitc.sha256")
    if not owned_private(path, stat.S_ISREG):
        return None
    try:
        with open(path, encoding="ascii") as f:
            text = f.read(200)
    except (OSError, ValueError):
        return None
    return text.strip() if re.fullmatch(r"[0-9a-fA-F]{64}\n?", text) else None


def bitc_argv(binary, state, config):
    """The command line: the global flags (--state-dir, --config) go BEFORE the subcommand."""
    return [binary, "--state-dir", state, "--config", config, "status", "--json"]


def owned_private(path, kind):
    """True when `path` (not followed if a link) is a `kind` (stat.S_ISREG or S_ISDIR), is ours, and
    is not group- or other-writable."""
    try:
        st = os.lstat(path)
    except OSError:
        return False
    return bool(kind(st.st_mode)) and st.st_uid == os.getuid() and not st.st_mode & (stat.S_IWGRP | stat.S_IWOTH)


def pinned_bitc(h):
    """(path, None) for <home>/.local/bin/bitc if it, its directory and that directory's parent are
    ours, not links and not group- or other-writable, and its sha256 equals recorded_bitc_sha256(h);
    else (None, why)."""
    path = os.path.join(h, ".local", "bin", "bitc")
    for p, kind in ((path, stat.S_ISREG), (os.path.dirname(path), stat.S_ISDIR),
                    (os.path.dirname(os.path.dirname(path)), stat.S_ISDIR)):
        if not owned_private(p, kind):
            return None, f"{p} is not yours, is a link or the wrong kind, is missing, or is group- or other-writable"
    want = recorded_bitc_sha256(h)
    if want is None:
        return None, f"install.sh's record (~/.local/share/crewkit/bitc.sha256) is missing, unreadable or malformed; {reinstall_advice()}"
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY)
    except OSError as e:
        return None, f"{path} can't be opened ({e.strerror})"
    try:
        with os.fdopen(fd, "rb", closefd=False) as f:
            digest = hashlib.sha256(f.read()).hexdigest()
    except OSError as e:
        return None, f"{path} can't be read ({e.strerror})"
    finally:
        os.close(fd)
    if digest != want.lower():
        return None, f"{path} does not match install.sh's record; {reinstall_advice()}"
    return path, None


def test_switch():
    """True only with the flock path's own test switch (CREWKIT_HEAVY_LOCK_TEST=1 and CREWKIT_HEAVY_LOCK)."""
    return os.environ.get(TEST_FLAG) == "1" and bool(os.environ.get("CREWKIT_HEAVY_LOCK"))


def bitc_refusal(why):
    global BITC_WHY
    BITC_WHY = why
    return None


def bitc_proof():
    """A description of the bitc hold this process is under, or None (see the docstring)."""
    job = os.environ.get("BITC_JOB")
    if job is None:
        return None
    if not BITC_JOB.fullmatch(job):
        return bitc_refusal("BITC_JOB is not a job id")
    h = home()
    if not h:
        return bitc_refusal("no home directory")
    state = os.path.join(h, ".local", "state", "bitc")
    config = os.path.join(h, ".config", "bitc", "bitc.toml")
    check_config = True
    if test_switch():   # the tests only
        binary = os.environ.get("BITC")
        state = os.environ.get("BITC_DIR") or state
        if os.environ.get("BITC_CONFIG"):
            config, check_config = os.environ["BITC_CONFIG"], False
        run_env = None
        if not binary:
            return bitc_refusal("no bitc binary")
    else:
        binary, why = pinned_bitc(h)
        run_env = {"HOME": h, "PATH": "/usr/bin:/bin", "LC_ALL": "C"}
        if not binary:
            return bitc_refusal(why)
        given = os.environ.get("BITC_DIR")
        if given and os.path.realpath(given) != os.path.realpath(state):
            return bitc_refusal("BITC_DIR is not the machine's bitc state directory")
    if check_config:   # decided here, not from bitc's stderr
        if not os.path.lexists(config):
            return bitc_refusal(f"bitc's host file {config} does not exist (bitc 0.1.4 then lists no pools or "
                                f"exits 78): install and configure bitc first (the heavy-pool cutover)")
        if not owned_private(config, stat.S_ISREG):   # bitc reads this same file and refuses an unsafe one too
            return bitc_refusal(f"{config} is not yours, is a link or the wrong kind, or is group- or other-writable")
    try:
        r = subprocess.run(bitc_argv(binary, state, config), capture_output=True, text=True,
                           timeout=BITC_TIMEOUT, stdin=subprocess.DEVNULL, env=run_env)
        if r.returncode != 0:
            return bitc_refusal(f"bitc status exited {r.returncode}")
        pools = json.loads(r.stdout)["pools"]
        pids = []
        for p in pools:
            if p["name"] not in BITC_POOLS:
                continue
            size = p["slots"]
            if type(size) is not int:
                continue
            pids += [hd["pid"] for hd in p["holders"]
                     if hd["job"] == job and type(hd["slot"]) is int and 1 <= hd["slot"] <= size]
    except (OSError, ValueError, KeyError, TypeError, RecursionError, subprocess.TimeoutExpired):
        return bitc_refusal("bitc status could not be read")
    chain = ancestors()
    if not chain:
        return bitc_refusal("the parent chain could not be read")
    for pid in pids:
        if type(pid) is int and pid in chain:
            return f"bitc job {job} (pid {pid})"
    return bitc_refusal("no bitc holder of this job is this process or an ancestor")


def bitc_host():
    """True where bitc keeps slots for this user: ~/.local/state/bitc or ~/.config/bitc/bitc.toml exists
    (lexists: a link counts, even a dangling one; ~ from the password database). Looks only; makes nothing."""
    h = home()
    if not h:
        return False
    return (os.path.lexists(os.path.join(h, ".local", "state", "bitc"))
            or os.path.lexists(os.path.join(h, ".config", "bitc", "bitc.toml")))


def proof():
    """How this run holds the heavy lock (or why none is needed), or None. CHECKED and WHY say
    which lock was looked at and, for a refusal that isn't a plain "not held", why."""
    global CHECKED, WHY, BITC_WHY
    CHECKED = WHY = BITC_WHY = None
    held = bitc_proof()
    if held:
        return held
    if os.environ.get(TEST_FLAG) == "1" and os.environ.get("CREWKIT_HEAVY_LOCK"):
        lock = os.environ["CREWKIT_HEAVY_LOCK"]
    else:
        default = default_lock()
        configured, err = configured_lock()
        if err:
            WHY = err
            return None
        lock = configured or default
        if not (default and os.path.isdir(os.path.dirname(default))) and not configured:
            if not bitc_host():
                if BITC_WHY:   # a bitc job whose check failed: refuse with the reason, never "unguarded"
                    return None
                return UNGUARDED
    CHECKED = lock
    ident = identity(lock)
    fds = inherited(ident)
    if not fds:
        return None
    if probe(lock, fcntl.LOCK_EX, ident) is not False:   # free (or unreadable): nobody holds it
        return None
    shared = probe(lock, fcntl.LOCK_SH, ident)
    if shared is None:
        return None
    if shared:   # a shared holder: a crew-heavy run, which also holds a slot
        directory = os.path.dirname(lock)
        for path in slot_files(directory):
            sid = identity(path)
            if inherited(sid) and probe(path, fcntl.LOCK_EX, sid) is False:
                break
        else:
            return None
    return f"descriptor {fds[0]} on {lock}"


GATES = ("linux-gate.sh",)   # the callers that are a whole gate


def refusal(name, how):
    """The refusal text. It reads CHECKED and WHY, which proof() set: call it right after proof()
    in the same module instance (every caller does)."""
    if CHECKED:
        lock = CHECKED
    elif WHY:
        lock = f"the configured lock (lookup failed: {WHY})"
    else:
        lock = default_lock() or "~/.local/state/crew/heavy.lock"
    bitc = f"; bitc: {BITC_WHY}" if BITC_WHY else ""
    if name in GATES:   # a whole gate is one `gate` hold, never one `run` hold (a `run` hold's time cap is shorter than a gate's)
        return (f"{name}: refused: a heavy job must hold the heavy lock and this one doesn't ({lock}){bitc}; "
                f"run it as: heavyq.sh --mode gate <secs> tools/{name} BRANCH OUTDIR [SPEC...] (never one run hold (heavyq.sh without --mode gate); or split it across "
                f"claims, see docs/testing.md; an image build, --build-images, takes no BRANCH/OUTDIR and stays under `heavyq.sh <secs>`)")
    return (f"{name}: refused: a heavy job must hold the heavy lock and this one doesn't ({lock}){bitc}; "
            f"run it as: heavyq.sh <secs> {how}")


class QueueError(Exception):
    """The queue slot cannot be found or taken; str() is the reason (the CLI exits 75 with it)."""


def check_lock():
    """The lock path proof() would check: CREWKIT_HEAVY_LOCK with the test switch, else the configured
    setting, else the default. Raises QueueError (never falls back to the default) when the lookup of
    the setting fails or there is no home."""
    if test_switch():
        return os.environ["CREWKIT_HEAVY_LOCK"]
    configured, err = configured_lock()
    if err:
        raise QueueError(err)
    lock = configured or default_lock()
    if not lock:
        raise QueueError("no home directory, so no place for the heavy slot")
    return lock


def queue_path(lock=None):
    """The queue slot's path: CREWKIT_HEAVY_QUEUE as given, only with CREWKIT_HEAVY_LOCK_TEST=1; else
    heavy.queue in the directory of the lock proof() would check (`lock`, or check_lock()). Creates
    nothing: raises QueueError when that directory is missing (making the crew state directory would
    turn proof() from "unguarded" to enforced for every heavy runner) or when the lookup of the
    setting fails (or there is no home)."""
    if os.environ.get(TEST_FLAG) == "1" and os.environ.get("CREWKIT_HEAVY_QUEUE"):
        return os.environ["CREWKIT_HEAVY_QUEUE"]
    lock = lock or check_lock()
    if not os.path.isdir(os.path.dirname(lock)):
        raise QueueError(f"the crew state directory {os.path.dirname(lock)} does not exist, and the queue creates nothing")
    return os.path.join(os.path.dirname(lock), "heavy.queue")


def open_slot(path, what="slot"):
    """The slot's (or the guard's) descriptor: the file opened append-only (made 0600; its directory
    must exist, none is made), never through a link, never blocking on a FIFO, and checked to be a
    regular file that is ours, with blocking mode restored. Raises QueueError."""
    try:
        fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, 0o600)
    except OSError as e:
        raise QueueError(f"cannot open the {what} {path} ({e.strerror})") from None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid():
            os.close(fd)
            raise QueueError(f"the {what} {path} is not a regular file of yours")
        fcntl.fcntl(fd, fcntl.F_SETFL, fcntl.fcntl(fd, fcntl.F_GETFL) & ~os.O_NONBLOCK)
    except OSError as e:
        os.close(fd)
        raise QueueError(f"cannot open the {what} {path} ({e.strerror})") from None
    return fd


def open_checked(path, lock, lid, what="slot"):
    """open_slot(path, what), refused (QueueError) when the file is the heavy lock: by path before
    anything is opened, by (st_dev, st_ino) `lid` after."""
    if lock and os.path.abspath(path) == os.path.abspath(lock):
        raise QueueError(f"the {what} {path} is the heavy lock itself")
    fd = open_slot(path, what)
    st = os.fstat(fd)
    if lid == (st.st_dev, st.st_ino):
        os.close(fd)
        raise QueueError(f"the {what} {path} is the heavy lock itself (the same file)")
    return fd


def queue_say(code, why):
    print(f"heavy_lock: {why}", file=sys.stderr)
    return code


def slot_paths(path, count):
    """The slot paths: `path`, then `path`.2 ... `path`.COUNT (a test seam; production has one)."""
    return [path] + [f"{path}.{i}" for i in range(2, count + 1)]


def queue_settings():
    """(poll seconds, slot count, None), or (None, None, why) for a bad test setting. The two test
    settings CREWKIT_HEAVY_QUEUE_POLL and CREWKIT_HEAVY_QUEUE_SLOTS are read only with
    CREWKIT_HEAVY_LOCK_TEST=1."""
    poll, count = QUEUE_POLL_SECS, 1
    if os.environ.get(TEST_FLAG) != "1":
        return poll, count, None
    raw = os.environ.get("CREWKIT_HEAVY_QUEUE_POLL")
    if raw is not None:
        if not re.fullmatch(r"[0-9]+(\.[0-9]+)?", raw) or not 0 < float(raw) <= QUEUE_POLL_MAX:
            return None, None, f"CREWKIT_HEAVY_QUEUE_POLL must be a number of seconds above 0 and at most {QUEUE_POLL_MAX}"
        poll = float(raw)
    raw = os.environ.get("CREWKIT_HEAVY_QUEUE_SLOTS")
    if raw is not None:
        if not re.fullmatch(r"[1-9]", raw):
            return None, None, "CREWKIT_HEAVY_QUEUE_SLOTS must be a whole number from 1 to 9"
        count = int(raw)
    return poll, count, None


def open_slots(paths, lock, lid):
    """The slots' descriptors, each checked (see open_checked); all closed again when one is refused."""
    fds = []
    try:
        for p in paths:
            fds.append(open_checked(p, lock, lid))
    except QueueError:
        for fd in fds:
            os.close(fd)
        raise
    return fds


def ticket_order(names, kind="t"):
    """The ticket names of lane `kind` ("t" heavy, "s" short) among `names` (the whole name must match),
    oldest first: by the 20-digit number, then by the pid as a number."""
    pattern = LANES[kind]

    def key(name):
        number, pid = pattern.fullmatch(name).groups()
        pid = pid.lstrip("0")
        return (number, len(pid), pid, name)   # same length, then text: numeric order without int()
    return sorted((n for n in names if pattern.fullmatch(n)), key=key)


def remove_leftover_temps(directory, lid):
    """Remove the temporary files a dead process left (only a process between making one and linking
    it owns one, and it holds the guard, which the caller holds). Never the heavy lock's own file."""
    for n in os.listdir(directory):
        if not TEMP_NAME.fullmatch(n):
            continue
        path = os.path.join(directory, n)
        try:
            st = os.lstat(path)
            if stat.S_ISREG(st.st_mode) and (st.st_dev, st.st_ino) != lid:
                os.unlink(path)
        except OSError:
            pass


def publish_ticket(directory, guard_fd, mine=None, lid=None, kind="t"):
    """Make this waiter's ticket in `directory`, with the guard (`guard_fd`) held exclusively by the
    caller, and release the guard. In order: a private temporary file, locked; the number, from
    time.monotonic_ns() but at least one above the highest ticket number there is; a hard link to
    the ticket name (lane `kind`; the number is above the highest of BOTH lanes); the temporary name
    removed; the guard released. Number and name
    are made inside one guard hold, so a later ticket sorts later.
    `mine` (a dict) is filled in as things are made, so the caller's cleanup can undo a part.
    Returns (ticket base name, its locked descriptor); raises OSError."""
    if mine is None:
        mine = {}
    remove_leftover_temps(directory, lid)
    temp = os.path.join(directory, f"heavy.queue.n.{os.getpid()}.{os.urandom(4).hex()}")
    mine["temp"] = temp
    fd = os.open(temp, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    mine["fd"] = fd
    fcntl.flock(fd, fcntl.LOCK_EX)   # held for as long as this waiter lives: the ticket's liveness
    highest = 0
    for n in os.listdir(directory):
        m = TICKET_NAME.fullmatch(n) or SHORT_TICKET_NAME.fullmatch(n)
        if m:
            highest = max(highest, int(m.group(1)))
    name = f"heavy.queue.{kind}.{max(time.monotonic_ns(), highest + 1):020d}.{os.getpid()}"
    mine["ticket"] = os.path.join(directory, name)
    os.link(temp, mine["ticket"])
    os.unlink(temp)
    mine["temp"] = None
    fcntl.flock(guard_fd, fcntl.LOCK_UN)
    return name, fd


def drop_place(mine):
    """Undo what `mine` records: the temporary name, the ticket (only if the name still points at this
    waiter's own file), and the ticket's descriptor. Never raises OSError; empties `mine`."""
    fd, ticket, temp = mine.get("fd"), mine.get("ticket"), mine.get("temp")
    mine.clear()
    if temp:
        try:
            os.unlink(temp)
        except OSError:
            pass
    if fd is not None:
        if ticket:
            try:
                named, own = os.stat(ticket), os.fstat(fd)
                if (named.st_dev, named.st_ino) == (own.st_dev, own.st_ino):
                    os.unlink(ticket)
            except OSError:
                pass
        try:
            os.close(fd)
        except OSError:
            pass


def enter_queue(directory, guard_path, mine=None, lock=None, lid=None, kind="t"):
    """Take a place in the line: open the guard (checked like a slot, and not the heavy lock `lock`),
    take it with a blocking exclusive flock, publish a ticket (publish_ticket), close the guard.
    Returns (ticket base name, its locked descriptor). With no `mine` of the caller's, a failure
    undoes what was made; with one, the caller's cleanup does."""
    own = mine is None
    if own:
        mine = {}
    guard = None
    try:
        guard = open_checked(guard_path, lock, lid, "guard")
        fcntl.flock(guard, fcntl.LOCK_EX)
        return publish_ticket(directory, guard, mine, lid, kind)
    except BaseException:
        if own:
            drop_place(mine)
        raise
    finally:
        if guard is not None:
            os.close(guard)


def own_place_kept(directory, name, fd):
    """True when the ticket name still points at the file this waiter holds (stat, never an open)."""
    try:
        named = os.stat(os.path.join(directory, name))
    except OSError:
        return False
    own = os.fstat(fd)
    return (named.st_dev, named.st_ino) == (own.st_dev, own.st_ino)


def ticket_state(path, lid):
    """What the ticket file at `path` is, without following a link: "gone", "lock" (the heavy lock's
    own file: never touched), "live" (its owner holds the flock), "dead" (nobody does: it is removed
    here), or "unprobeable" (anything else; not removed, and the caller treats it as live)."""
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return "gone"
    except OSError:
        return "unprobeable"
    if (st.st_dev, st.st_ino) == lid:
        return "lock"
    if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid():
        return "unprobeable"
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except FileNotFoundError:
        return "gone"
    except OSError:
        return "unprobeable"
    try:
        now = os.fstat(fd)
        if (now.st_dev, now.st_ino) != (st.st_dev, st.st_ino) or not stat.S_ISREG(now.st_mode):
            return "unprobeable"
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as e:
            return "live" if e.errno in (errno.EWOULDBLOCK, errno.EAGAIN) else "unprobeable"
        try:
            os.unlink(path)   # nobody holds it: its owner is gone
        except FileNotFoundError:
            pass
        except OSError:
            return "unprobeable"
        fcntl.flock(fd, fcntl.LOCK_UN)
        return "dead"
    finally:
        os.close(fd)


def line_ahead(directory, name, lid, kind="t"):
    """(is the head, the path of a ticket that cannot be checked and is ahead, or None). Probes every
    other ticket of this waiter's lane `kind`, before and after its own, and removes the dead ones; the
    head is the lowest live ticket. A ticket that cannot be probed counts as live."""
    ahead, blocker, passed = False, None, False
    for n in ticket_order(os.listdir(directory), kind):
        if n == name:
            passed = True
            continue
        path = os.path.join(directory, n)
        state = ticket_state(path, lid)
        if state in ("live", "unprobeable") and not passed:
            ahead = True
            if state == "unprobeable" and blocker is None:
                blocker = path
    return not ahead, blocker


def take_slot(slots):
    """Try each slot with a non-blocking exclusive flock; the first free one's descriptor, else None.
    Raises QueueError when a lock fails for any reason but being held."""
    for fd in slots:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fd
        except OSError as e:
            if e.errno not in (errno.EWOULDBLOCK, errno.EAGAIN):
                raise QueueError(f"cannot lock the slot ({e.strerror})") from None
    return None


def wait_turn(directory, name, fd, slots, lid, poll, shown, kind="t"):
    """Poll until this waiter is the head of its lane's line and a slot is free; the slot's descriptor.
    Prints the waiting line (naming the lane and `shown`) once, when the first try does not admit, and one line
    naming a ticket that cannot be checked, once. Raises QueueError when the place is lost."""
    told = told_blocker = False
    while True:
        if not own_place_kept(directory, name, fd):
            raise QueueError("lost my place in the heavy queue (my ticket was removed or replaced)")
        head, blocker = line_ahead(directory, name, lid, kind)
        if head:
            got = take_slot(slots)
            if got is not None:
                return got
        if not told:
            told = True
            lane = "short" if kind == "s" else "heavy"
            print(f"heavy_lock: waiting for the {lane} slot ({shown})", file=sys.stderr, flush=True)
        if blocker and not told_blocker:
            told_blocker = True
            print(f"heavy_lock: the heavy queue is held by {blocker}, which cannot be checked", file=sys.stderr, flush=True)
        time.sleep(poll)


def parse_secs(text):
    """(seconds, None) for a whole number of seconds from 1 to RUN_CAP_SECS in plain decimal (leading
    zeros allowed), else (None, "form") for anything that is not one or (None, "cap") for one over the cap."""
    if not re.fullmatch(r"0*[1-9][0-9]*", text):   # plain decimal digits, not all zero
        return None, "form"
    digits = text.lstrip("0")
    if len(digits) > 4 or int(digits) > RUN_CAP_SECS:
        return None, "cap"
    return int(digits), None


def queue_main(args):
    """`--queue --runner ABS_RUNNER [--expect SECS] SECS CMD [ARGS...]` (args: what follows --queue).
    Returns the exit code for a refusal; on success the process becomes the runner and never returns."""
    usage = "usage: heavy_lock.py --queue --runner ABS_RUNNER [--expect SECS] SECS CMD [ARGS...]"
    if len(args) < 2 or args[0] != "--runner" or not os.path.isabs(args[1]):
        return queue_say(64, f"--runner must be given, with an absolute path; {usage}")
    runner, rest = args[1], args[2:]
    expect = None
    if rest[:1] == ["--expect"]:
        expect = parse_secs(rest[1])[0] if len(rest) > 1 else None
        if expect is None:
            return queue_say(64, f"--expect must be a whole number of seconds from 1 to {RUN_CAP_SECS}; {usage}")
        rest = rest[2:]
    secs, why = parse_secs(rest[0] if rest else "")
    if why == "form":
        return queue_say(64, f"SECS must be a positive whole number; {usage}")
    if why == "cap":
        return queue_say(64, f"SECS is over the run cap of {RUN_CAP_SECS} seconds; {usage}")
    short = expect is not None and expect < SHORT_LANE_SECS   # no --expect: the heavy lane
    if len(rest) < 2:
        return queue_say(64, f"no command to run; {usage}")
    poll, count, bad = queue_settings()
    if bad:
        return queue_say(64, f"{bad}; {usage}")
    try:
        lock = check_lock()
        path = queue_path(lock)
        lid = stat_identity(lock)   # before the slots are opened: a lock that does not exist cannot match
        paths = [path + ".short"] if short else slot_paths(path, count)   # the short lane has exactly one slot
        slots = open_slots(paths, lock, lid)
    except QueueError as e:
        return queue_say(75, str(e))
    mine = {}
    kind = "s" if short else "t"
    try:   # from before the guard is taken to the exec: every way out removes the ticket and closes the descriptors
        directory = os.path.dirname(os.path.abspath(path))
        name, fd = enter_queue(directory, os.path.join(directory, GUARD_NAME), mine, lock, lid, kind)
        held = wait_turn(directory, name, fd, slots, lid, poll, paths[0], kind)
        for i, s in enumerate(slots):   # the runner inherits the one slot it took, and nothing else
            if s != held:
                os.close(s)
                slots[i] = None
        drop_place(mine)   # the ticket is gone before the exec, so the next ticket is the head
        os.set_inheritable(held, True)
        try:
            if short:   # the runner ends a short job at the lane's limit; it is never moved to the heavy lane
                os.execv(runner, [runner, "short", str(min(secs, SHORT_LANE_SECS)), *rest[1:]])
            os.execv(runner, [runner, "run", *rest])
        except OSError as e:
            print(f"heavy_lock: cannot run {runner} ({e.strerror})", file=sys.stderr)
            return 127
    except QueueError as e:
        return queue_say(75, str(e))
    except KeyboardInterrupt:
        return queue_say(130, "interrupted while waiting for the heavy slot")
    except OSError as e:
        return queue_say(75, f"cannot keep a place in the heavy queue ({e.filename or 'queue'}: {e.strerror})")
    finally:
        drop_place(mine)
        for s in slots:
            if s is not None:
                try:
                    os.close(s)
                except OSError:
                    pass


def peek_open(path, lid):
    """(descriptor, st) of the regular file at `path` for a read-only look (lstat, then open without
    following a link or blocking, then the same file again), else (None, why): "gone", "lock" (the heavy
    lock's own file: never probed) or "odd" (anything else, which cannot be probed)."""
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return None, "gone"
    except OSError:
        return None, "odd"
    if (st.st_dev, st.st_ino) == lid:
        return None, "lock"
    if not stat.S_ISREG(st.st_mode):
        return None, "odd"
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except FileNotFoundError:
        return None, "gone"
    except OSError:
        return None, "odd"
    now = os.fstat(fd)
    if (now.st_dev, now.st_ino) != (st.st_dev, st.st_ino) or not stat.S_ISREG(now.st_mode):
        os.close(fd)
        return None, "odd"
    return fd, st


def slot_held(path, lid):
    """1 when something holds the slot file `path` now (a shared non-blocking lock on a fresh descriptor
    fails), else 0; also 0 for a file that does not exist. Creates and changes nothing."""
    fd, _ = peek_open(path, lid)
    if fd is None:
        return 0
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except OSError as e:
        return 1 if e.errno in (errno.EWOULDBLOCK, errno.EAGAIN) else 0
    finally:
        os.close(fd)   # closing releases a lock taken here
    return 0


def ticket_counts(path, lid):
    """True when the ticket at `path` is live (its owner holds the flock) or cannot be probed; False for
    a dead one, one that is gone, and the heavy lock's own file. Read only: a dead ticket is left."""
    fd, st = peek_open(path, lid)
    if fd is None:
        return st == "odd"
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except OSError:   # held (live), or the lock could not be tried: it counts
        return True
    finally:
        os.close(fd)
    return False   # nobody holds it: a dead ticket, left in place


def status_main(args):
    """`--queue-status` (args: what follows it): two lines, `heavy: running=N waiting=N` and
    `short: running=N waiting=N`. Returns the exit code."""
    usage = "usage: heavy_lock.py --queue-status"
    if args:
        return queue_say(64, f"--queue-status takes no arguments; {usage}")
    poll, count, bad = queue_settings()
    if bad:
        return queue_say(64, f"{bad}; {usage}")
    try:
        lock = check_lock()
        path = queue_path(lock)
        directory = os.path.dirname(os.path.abspath(path))
        if not os.path.isdir(directory):
            raise QueueError(f"the crew state directory {directory} does not exist, and the queue creates nothing")
        lid = stat_identity(lock)
        names = os.listdir(directory)
    except QueueError as e:
        return queue_say(75, str(e))
    except OSError as e:
        return queue_say(75, f"cannot read the heavy queue directory ({e.strerror})")
    paths = {"t": slot_paths(path, count), "s": [path + ".short"]}
    for kind, label in (("t", "heavy"), ("s", "short")):
        running = sum(slot_held(p, lid) for p in paths[kind])
        waiting = sum(ticket_counts(os.path.join(directory, n), lid) for n in ticket_order(names, kind))
        print(f"{label}: running={running} waiting={waiting}")
    return 0


if __name__ == "__main__":
    signal.signal(signal.SIGCHLD, signal.SIG_DFL)   # first: with it ignored, subprocess reads every exit code as 0
    if sys.argv[1:2] == ["--queue"]:
        sys.exit(queue_main(sys.argv[2:]))
    if sys.argv[1:2] == ["--queue-status"]:
        sys.exit(status_main(sys.argv[2:]))
    name = sys.argv[1] if len(sys.argv) > 1 else "heavy_lock.py"
    if proof():
        sys.exit(0)
    print(refusal(name, name), file=sys.stderr)
    sys.exit(1)
