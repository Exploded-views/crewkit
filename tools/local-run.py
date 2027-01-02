#!/usr/bin/env python3
"""local-run.py: the whole local run of this repository, in parts.

    tools/local-run.py [--part K/N]     run part K of N (1 <= K <= N <= 16); without it, everything
    tools/local-run.py --plan [N]       print what each part of N would run and its estimated seconds; run nothing
    tools/local-run.py --list           print every step and every thing it leaves out, with the reason

The part comes from --part or from CREWKIT_RECORD_PART. It takes no slot or lock itself: whoever
calls it puts it through their own queue (docs/testing.md, "One local run, in parts").

Part 1 runs the quick checks first; if one fails, the rest of them still run and nothing else does.
Then each unit of the part runs: every tests/test_*.py module by itself, every tools/board/*/ folder
with tests, and the part's bats files in one tests/run.sh call. A failing unit does not stop the
others. Units are dealt out by measured seconds with the rule of tools/bats-shards.py
(tests/bats-times.json, tests/local-run-times.json).

With CREWKIT_RECORD_OUT set, a part that passed writes a report there: `plan <sha256> K/N`, whose sum is
the same for all parts of one split and no other, then `ran ...` lines, one naming the part and the
commit, and `left ...` lines. A report that lies there from before is removed first, and a new one
appears whole or not at all. Then the part is the recorder's to say: --part K/N counts only when
CREWKIT_RECORD_PART says the same, and --plan and --list are refused.

Exit 0 = passed, 1 = a step failed, nothing ran, the repository changed meanwhile or a table is bad,
64 = usage, 129 = HUP, 130 = INT, 143 = TERM.
"""
import collections
import hashlib
import importlib.util
import json
import os
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parent.parent
TIMES = "tests/local-run-times.json"
MARKDOWNLINT = "markdownlint-cli2@0.18.1"
TAIL = 30
# a failed test in what a runner writes: bats' line with up to 3 lines that say where, or unittest's heading
RED = re.compile(r"^(?:not ok\b.*(?:\n#.*){0,3}|(?:FAIL|ERROR|UNEXPECTED SUCCESS): .*)", re.M)
GRACE = 2  # seconds from TERM to KILL; well under the 5 that `push-gate.sh record` gives this script itself


def sibling(name):
    """The tool NAME.py beside this script, as a module."""
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), Path(__file__).resolve().parent / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


shards = sibling("bats-shards")
safe_kill = sibling("safe_kill")

Check = collections.namedtuple("Check", "name ci_step argv tools")
Left = collections.namedtuple("Left", "report reason jobs steps")


def lint(name, ci_step, *args):
    return Check(name, ci_step, ("python3", f"tools/{name}.py", *args), ())


def module_argv(folder, pattern):
    return ("python3", "-m", "unittest", "discover", "-s", folder, "-p", pattern)


# the shellcheck commands of ci.yml's shell job, as they stand there
SHELLCHECK = """mapfile -t plugin_sh < <(grep -l '^#!/usr/bin/env bash' plugins/crew-*/bin/* 2>/dev/null || true)
mapfile -t libexec_sh < <(grep -l '^#!/usr/bin/env bash' libexec/crewkit-* 2>/dev/null || true)
shellcheck -x install.sh bin/crewkit tools/*.sh tests/run.sh tests/stub-gh evals/*.sh "${plugin_sh[@]}" "${libexec_sh[@]}" push-gate/push-gate.sh push-gate/record.sh push-gate/hooks/_dispatch
shellcheck -s sh push-gate/shim.sh
shellcheck -s bash tests/*.bash lib/settings.sh libexec/ck/*.sh"""

# the quick checks, in the order they run
CHECKS = (
    Check("repo-names", None, module_argv("tests", "test_repo_names.py"), ("git",)),
    Check("export-self-test", None,
          (*module_argv("tests", "test_export.py"), "-k", "test_exporting_this_repo_changes_markdown_only"), ("git",)),
    lint("lint-skills", "Frontmatter, manifests, hooks, eval cases, relative links"),
    lint("mutant-budget", "Every mutation spec's largest slice fits the mutants job (tests/mutant-times.json)"),
    lint("check-workflows", "Workflows use GitHub-hosted runners, no pull_request_target, actions pinned by SHA"),
    lint("lint-waiters", "No waiter loop that can match its own shell in a script or a brief"),
    lint("lint-locks", "No mkdir used as a lock"),
    lint("lint-slips", "The slip-log lint passes on its sample log", "tests/fixtures/lint-slips/slips.md",
         "--ratchet", "tests/fixtures/lint-slips/ratchet.json", "--today", "2026-02-01"),
    lint("lint-kill", "No direct os.kill or os.killpg, and no mocked Popen without a mocked kill"),
    Check("lint-internal-text", "No internal text in the tree (names are checked only where the local list is)",
          ("python3", "-I", "tools/lint-internal-text.py"), ("git",)),
    Check("markdown-lint", "Markdown lint", None, ("git", "node", "npx")),
    Check("shellcheck", "shellcheck (preinstalled on the runner)", ("bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", SHELLCHECK),
          ("bash", "grep", "shellcheck")),
    Check("scrub-self-test", "Self-test the scrub rules", ("tools/scrub.sh", "--self-test"), ("bash", "git", "grep")),
    Check("scrub-secrets", "Scrub tracked files (secret rules only; the private denylist never leaves its owner's machine)",
          ("tools/scrub.sh", "--secrets-only"), ("bash", "git", "grep")),
)
BATS_TOOLS = ("bash", "git", "jq")

# ci.yml's jobs whose checks run here (what a job has beyond that is in LEFT)
RUN_JOBS = ("lint", "shell", "scrub", "tests", "lock-race")
# their steps that the units cover: tests/bats-shards.bats holds the times table, tests/crewkit.bats the lock
RUN_STEPS = ("the times table names exactly tests/*.bats", "bats suite, this shard (pinned bats-core)",
             "coverage-floors unit tests", "board tools' unit tests (tools/board/*/, one discover per folder)",
             "ck_lock exclusivity and the flock invocations")

LEFT = (
    Left("mutation specs: {specs} specs, {mutants} mutants", "each spec is a heavy run of its own",
         ("mutants",), ("Mutation check on the workflow lint", "Mutation check on ci-ok and its lint")),
    Left("install.sh mutants", "tools/mutate.sh takes more than an hour", ("install-mutants",), ()),
    Left("coverage and its floors", "it needs Docker and the pinned coverage wheel",
         ("kcov-image", "kcov", "coverage-py", "coverage"), ()),
    Left("pull request texts and the pushed commit messages", "they exist only in a pull request's or a push's event", (),
         ("No internal text in the pull request's texts or the pushed commit messages",)),
    Left("performance budgets", "a busy machine makes them fail", (),
         ("performance budgets (perf-budgets.json; CI headroom applies)",)),
    Left("the looped lock race", "a long loop; its two tests run once with the bats files", (),
         ("ck_lock race tests, looped on Linux (25 iterations or 9 minutes)",)),
    Left("bash 3.2 and macOS jobs", "they need a bash 3.2 image or a macOS machine",
         ("bash32", "macos", "lock-race-macos"), ()),
    Left("the container gate", "tools/linux-gate.sh needs Docker and is a run of its own", (), ()),
    Left("the private denylist", "the push gate reads that list itself, at the push", (), ()),
    Left("tools/holder-image-test.sh", "it builds and runs an image with Docker, a heavy run of its own", (), ()),
    Left("gitleaks over every commit", "the push gate scans what is pushed", ("secrets",), ()),
    Left("install.sh dry run and bad usage steps of the shell job", "tests/install.bats covers both, and hosted CI runs them", (),
         ("install.sh dry run changes nothing and exits 0", "install.sh rejects bad usage with exit 64")),
    Left("the CI scope and ci-ok jobs", "they choose and gather CI jobs and check nothing here",
         ("scope", "ci-ok"), ()),
)


def usage():
    print("local-run: usage: local-run.py [--part K/N] | --plan [N] | --list  (1 <= K <= N <= 16)", file=sys.stderr)
    return 64


def times(root):
    """tests/local-run-times.json: {unit: seconds}; a missing file is an empty table."""
    try:
        table = json.loads((root / TIMES).read_text())
    except FileNotFoundError:
        return {}
    except (OSError, ValueError) as e:
        raise SystemExit(f"local-run: cannot read {TIMES} ({e.__class__.__name__})") from None
    if not isinstance(table, dict) or not all(shards.good_seconds(s) for s in table.values()):
        raise SystemExit(f"local-run: {TIMES} must be an object of unit: positive seconds")
    return table


def python_units(root):
    """The unittest units: each tests/test_*.py module, each tools/board/*/ folder holding tests."""
    found = [f"tests/{p.name}" for p in (root / "tests").glob("test_*.py")]
    found += [f"tools/board/{d.name}" for d in (root / "tools" / "board").glob("*") if list(d.glob("test_*.py"))]
    return sorted(found)


def timed(root, names):
    """{name: seconds} from the times table; a name with no entry counts as the median of the entries."""
    table = times(root)
    every = python_units(root) + [f"check {c.name}" for c in CHECKS]
    known = [table[n] for n in every if n in table]
    median = statistics.median(known) if known else 1
    return {n: table.get(n, median) for n in names}


def check_weights(root):
    return timed(root, [f"check {c.name}" for c in CHECKS])


def unit_weights(root):
    return {**shards.weights(root, shards.load_table(root)), **timed(root, python_units(root))}


def split_units(root, n):
    """[(units, seconds)] for n parts. Part 1 starts with the quick checks' seconds."""
    return shards.split(unit_weights(root), n, {1: sum(check_weights(root).values())})


def plan_id(root, n):
    """A sha256 of what the split into N parts depends on: N, the quick checks' seconds, each unit's."""
    plan = [n, sum(check_weights(root).values()), sorted(unit_weights(root).items())]
    return hashlib.sha256(json.dumps(plan).encode()).hexdigest()


def judge_unittest(rc, text):
    """(why this is no pass, or None; tests run; tests skipped) of one unittest run's stderr."""
    ran = re.findall(r"^Ran (\d+) tests? in ", text, re.M)
    lines = [line for line in text.splitlines() if line.strip()]
    ok = re.fullmatch(r"OK(?: \((.*)\))?", lines[-1]) if lines else None
    count = int(ran[-1]) if ran else 0
    skipped = re.search(r"skipped=(\d+)", (ok and ok.group(1)) or "")
    skipped = int(skipped.group(1)) if skipped else 0
    why = None
    if rc != 0:
        why = f"exit {rc}"
    elif count < 1:
        why = "ran no test"
    elif not ok:
        why = "the last line is not OK"
    return why, count, skipped


def judge_bats(rc, text):
    """(why this is no pass, or None; tests planned; tests skipped) of one bats run's TAP."""
    plans = re.findall(r"^1\.\.(\d+)$", text, re.M)
    oks = re.findall(r"^ok \d+.*$", text, re.M)
    count = int(plans[0]) if plans else len(oks)
    skipped = sum(1 for line in oks if re.search(r" # skip\b", line))
    why = None
    if rc != 0:
        why = f"exit {rc}"
    elif len(plans) != 1:
        why = f"{len(plans)} plan lines"
    elif re.search(r"^not ok\b", text, re.M):
        why = "a test is not ok"
    elif count < 1:
        why = "no test"
    elif len(oks) != count:
        why = f"{len(oks)} ok lines for {count} tests"
    return why, count, skipped


def descendants(pid):
    """Every process below PID now, its own group or not."""
    listed = subprocess.run(["ps", "-A", "-o", "pid=,ppid="], capture_output=True, text=True, check=False).stdout
    children = collections.defaultdict(list)
    for line in listed.split("\n"):
        fields = line.split()
        if len(fields) == 2:
            children[int(fields[1])].append(int(fields[0]))
    found, queue = [], [pid]
    while queue:
        below = children.get(queue.pop(), [])
        found += below
        queue += below
    return found


def reaches(send, target, sig):
    """Send SIG; False when there is nothing left to get it."""
    try:
        send(target, sig)
    except (ProcessLookupError, PermissionError):
        return False
    return True


def stop_tree(proc):
    """TERM the step's group and everything below it, then KILL what is left after GRACE seconds."""
    below = descendants(proc.pid)
    reaches(safe_kill.kill_group, proc.pid, signal.SIGTERM)
    for pid in below:
        reaches(safe_kill.kill_process, pid, signal.SIGTERM)
    deadline = time.monotonic() + GRACE
    while time.monotonic() < deadline:
        ended = proc.poll() is not None
        alive = [pid for pid in below if reaches(safe_kill.kill_process, pid, 0)]
        if ended and not alive and not reaches(safe_kill.kill_group, proc.pid, 0):
            break
        time.sleep(0.05)
    reaches(safe_kill.kill_group, proc.pid, signal.SIGKILL)
    for pid in below:
        reaches(safe_kill.kill_process, pid, signal.SIGKILL)
    proc.wait()


class Run:
    """One run of one part: what failed, what passed, and the signal that stopped it."""

    def __init__(self):
        self.stopped = None
        self.failed = []
        self.logs = Path(tempfile.mkdtemp(prefix="local-run-"))
        self.env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
        self.env.pop("CREWKIT_RECORD_OUT", None)
        self.env.pop("CREWKIT_RECORD_PART", None)
        # no colour: Python 3.14 colours unittest's last line when told to, and then it is no plain OK
        self.env["NO_COLOR"] = "1"
        self.env.pop("FORCE_COLOR", None)
        self.env.pop("PYTHON_COLORS", None)

    def stop(self, signum, _frame):
        self.stopped = self.stopped or signum

    def execute(self, name, argv, judged):
        """Run ARGV with its output in NAME's log: (exit code, the text of the stream named JUDGED)."""
        base = self.logs / re.sub(r"[^A-Za-z0-9._-]+", "-", name)
        paths = {"out": base.with_name(base.name + ".out"), "err": base.with_name(base.name + ".err")}
        with open(paths["out"], "wb") as out, open(paths["err"], "wb") as err:
            proc = subprocess.Popen(argv, cwd=ROOT, env=self.env, stdin=subprocess.DEVNULL, stdout=out, stderr=err,
                                    start_new_session=True)
            while proc.poll() is None:
                if self.stopped:
                    stop_tree(proc)
                else:
                    try:
                        proc.wait(timeout=0.1)
                    except subprocess.TimeoutExpired:
                        pass
        texts = {k: p.read_text(errors="replace") for k, p in paths.items()}
        other = "out" if judged == "err" else "err"
        base.with_name(base.name + ".log").write_text(texts[other] + texts[judged])
        for p in paths.values():
            p.unlink()
        return proc.returncode, texts[judged]

    def step(self, name, argv, tools, judge=None, judged="out"):
        """Run one step and say how it went. Returns (tests run, tests skipped), or None if it failed."""
        start = time.monotonic()
        missing = [t for t in tools if not shutil.which(t)]
        count = skipped = 0
        text = ""
        log = self.logs / (re.sub(r"[^A-Za-z0-9._-]+", "-", name) + ".log")
        if missing:
            why = f"missing tool: {', '.join(missing)}"
        else:
            try:
                if callable(argv):
                    argv = argv()
                if argv[0] == "python3":
                    argv = (sys.executable, *argv[1:])
                rc, text = self.execute(name, argv, judged)
                if judge:
                    why, count, skipped = judge(rc, text)
                else:
                    why = f"exit {rc}" if rc != 0 else None
            except (OSError, ValueError) as e:
                why = str(e)
        if self.stopped:
            why = "stopped"
        secs = round(time.monotonic() - start)
        if why is None:
            note = f", skipped {skipped}" if skipped else ""
            print(f"{name}: ok {secs} s{note}", flush=True)
            return count, skipped
        self.failed.append(name)
        print(f"{name}: FAILED {secs} s: {why}", flush=True)
        for line in "\n".join(RED.findall(text) if judge else []).splitlines():
            print(f"  {line}", flush=True)
        if log.is_file():
            for line in log.read_text(errors="replace").splitlines()[-TAIL:]:
                print(f"    {line}", flush=True)
        return None


def markdown_argv():
    """markdownlint over every tracked page, as CI's action does on a fresh checkout."""
    listed = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--", "*.md"], capture_output=True, text=True,
                            check=False)
    pages = [p for p in listed.stdout.split("\0") if p]
    if listed.returncode != 0 or not pages:
        raise ValueError("git lists no Markdown page")
    return ("npx", "-y", MARKDOWNLINT, *[f":{p}" for p in pages])


def bats_argv(files):
    """One tests/run.sh call for FILES. bats says nothing about a file that holds no test, so look first."""
    empty = [f for f in files if not re.search(r"^[ \t]*@test[ \t]", (ROOT / f).read_text(errors="replace"), re.M)]
    if empty:
        raise ValueError(f"no test in {', '.join(empty)}")
    return (str(ROOT / "tests" / "run.sh"), "--formatter", "tap", *files)


def repository_state():
    """(HEAD's commit, whether there are uncommitted changes, a hash of them), or None when git can't say."""
    def git(*args):
        return subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, check=True).stdout
    try:
        commit = git("rev-parse", "--verify", "HEAD^{commit}").decode().strip()
        changes = git("status", "--porcelain", "-z", "--untracked-files=all")
        return commit, bool(changes), hashlib.sha256(changes + git("diff", "HEAD", "--binary")).hexdigest()
    except (OSError, subprocess.CalledProcessError):
        return None


def write_report(out, lines):
    """LINES at OUT, whole or not at all."""
    handle, temp = tempfile.mkstemp(dir=Path(out).parent, prefix=".report-")
    try:
        with os.fdopen(handle, "w") as f:
            f.write("".join(f"{line}\n" for line in lines))
        os.replace(temp, out)
    except OSError:
        os.unlink(temp)
        raise


def left_reports():
    specs = sorted((ROOT / "tests" / "mutants").glob("*.json"))
    mutants = sum(len(json.loads(p.read_text(encoding="utf-8")).get("mutants", [])) for p in specs)
    return [(left.report.format(specs=len(specs), mutants=mutants), left) for left in LEFT]


def run_part(k, n):
    def failed(why):
        print(f"local-run: part {k}/{n} FAILED: {why}", flush=True)
        return 1

    out = os.environ.get("CREWKIT_RECORD_OUT")
    units = split_units(ROOT, n)[k - 1][0]
    plan = plan_id(ROOT, n)
    left = left_reports()
    state = repository_state()
    if state is None:
        return failed("git can't name the commit")
    os.umask(0o022)
    run = Run()
    signal.signal(signal.SIGINT, run.stop)
    signal.signal(signal.SIGTERM, run.stop)
    signal.signal(signal.SIGHUP, run.stop)
    print(f"local-run: part {k}/{n}", flush=True)
    print(f"local-run: logs in {run.logs}", flush=True)
    ran, passed = [], 0
    if k == 1:
        for check in CHECKS:
            if run.stopped:
                break
            unit = bool(check.argv) and "unittest" in check.argv
            result = run.step(check.name, check.argv or markdown_argv, check.tools,
                              judge_unittest if unit else None, "err" if unit else "out")
            if result is not None:
                ran.append(f"ran check {check.name}" + (f" skipped {result[1]}" if result[1] else ""))
    if not run.failed:
        tally = {"ok": 0, "skipped": 0, "modules": 0}
        for name in [u for u in units if not u.endswith(".bats")]:
            if run.stopped:
                break
            if name.startswith("tools/board/"):
                argv = ("python3", "-I", "-B", *module_argv(name, "test_*.py")[1:])
            else:
                argv = module_argv("tests", name.split("/")[-1])
            result = run.step(name, argv, (), judge_unittest, "err")
            if result is not None:
                tally["ok"] += max(result[0] - result[1], 0)
                tally["skipped"] += result[1]
                tally["modules"] += 1
        if tally["modules"]:
            passed += tally["ok"]
            ran.append(f"ran unittest {k}/{n} ok {tally['ok']} skipped {tally['skipped']} modules {tally['modules']}")
        files = [f"tests/{u}" for u in units if u.endswith(".bats")]
        if files and not run.stopped:
            result = run.step("bats", lambda: bats_argv(files), BATS_TOOLS, judge_bats)
            if result is not None:
                passed += result[0] - result[1]
                ran.append(f"ran bats {k}/{n} ok {result[0] - result[1]} skipped {result[1]} files {len(files)}")
    if run.stopped:
        print(f"local-run: part {k}/{n} FAILED: {', '.join(run.failed) or 'stopped'}", flush=True)
        return 128 + run.stopped
    if run.failed:
        return failed(", ".join(run.failed))
    if not ran:
        return failed("nothing to run")
    if units and not passed:
        return failed("every test was skipped")
    if repository_state() != state or plan_id(ROOT, n) != plan:
        return failed("the repository changed during the run")
    if run.stopped:
        failed("stopped")
        return 128 + run.stopped
    commit, changed = state[0], " with uncommitted changes" if state[1] else ""
    if out:
        lines = [f"plan {plan} {k}/{n}", f"ran part {k}/{n} of commit {commit}{changed}", *ran]
        if k == 1:
            lines += [f"left {report}" for report, _ in left]
        try:
            write_report(out, lines)
        except OSError as e:
            return failed(f"the report can't be written ({e.strerror or e})")
    print(f"local-run: part {k}/{n} passed, plan {plan[:12]}, commit {commit[:12]}{changed}", flush=True)
    return 0


def show_plan(n):
    weights = {**unit_weights(ROOT), **check_weights(ROOT)}
    for k, (units, secs) in enumerate(split_units(ROOT, n), 1):
        print(f"part {k}/{n}: about {secs:.0f} s")
        names = [f"check {c.name}" for c in CHECKS] if k == 1 else []
        for name in names + units:
            print(f"  {name}  {weights[name]:g} s")
    return 0


def show_list():
    for check in CHECKS:
        if check.argv is None:
            command = f"npx -y {MARKDOWNLINT} (the tracked pages)"
        elif check.name == "shellcheck":
            command = "the shellcheck commands of ci.yml's shell job"
        else:
            command = " ".join(check.argv)
        print(f"step {check.name} (part 1): {command}")
    for name in python_units(ROOT):
        print(f"step {name}: its unittest run")
    for name in shards.bats_files(ROOT):
        print(f"step {name}: in the part's one tests/run.sh call")
    for report, left in left_reports():
        jobs = f" (CI: {', '.join(left.jobs)})" if left.jobs else ""
        print(f"left out: {report}: {left.reason}{jobs}")
    return 0


def part_of(text):
    """(K, N) of `K/N`, or None."""
    found = re.fullmatch(r"(\d{1,2})/(\d{1,2})", text, re.ASCII)
    if not found:
        return None
    k, n = int(found.group(1)), int(found.group(2))
    return (k, n) if 1 <= k <= n <= shards.MAX_SHARDS else None


def main(argv):
    args = argv[1:]
    out = os.environ.get("CREWKIT_RECORD_OUT")
    variable = os.environ.get("CREWKIT_RECORD_PART")
    if out:
        Path(out).unlink(missing_ok=True)   # before anything can fail: an older pass is not this run's
        whole = len(args) == 2 and args[0] == "--part" and part_of(args[1]) == (1, 1)
        if args and variable is None and not whole or args[:1] in (["--plan"], ["--list"]):
            print("local-run: CREWKIT_RECORD_OUT asks for a report of a run: give no option and let "
                  "CREWKIT_RECORD_PART name the part (push-gate.sh record full --part K/N)", file=sys.stderr)
            return 64
    if args == ["--list"]:
        return show_list()
    if args[:1] == ["--plan"] and len(args) <= 2:
        n = shards.shard_count(args[1]) if len(args) == 2 else 1
        return usage() if n is None else show_plan(n)
    if args and not (len(args) == 2 and args[0] == "--part"):
        return usage()
    option = args[1] if args else None
    given = [text for text in (option, variable) if text is not None]
    parsed = {part_of(text) for text in given}
    if None in parsed or len(parsed) > 1:
        return usage()
    return run_part(*(parsed.pop() if parsed else (1, 1)))


if __name__ == "__main__":
    sys.exit(main(sys.argv))
