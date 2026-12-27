#!/usr/bin/env python3
"""Mutation check for tools/check-workflows.py: break each safety line once and require the
unit tests to fail. Exit 0 = all killed, 1 = a mutant survived or didn't apply, the heavy lock isn't
held, or the suites cannot be confined. Every suite run is confined by tools/signal_scope.py (Linux
Landlock's signal scope): the suite can signal only itself and what it starts. Where that cannot be
set (macOS, an older kernel) the run is refused before anything is copied, and there is no way to
run unconfined. Every suite run gets a new empty TMPDIR of its own, removed right after it; a folder
that can't be removed is named, and the result stays."""
import os
import pathlib
import shutil
import signal
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import mutate  # noqa: E402  (its removal of a suite run's temp folder)
import signal_scope  # noqa: E402
SRC = (ROOT / "tools" / "check-workflows.py").read_text()
MUTANTS = [
    ("hosted-label check removed", "    elif not HOSTED.match(label):", "    elif False:"),
    ("expression refusal removed", '    if "${{" in label:', "    if False:"),
    ("matrix resolution skipped", "        for v in values:\n            check_label(v, {}, report, guarded)", "        pass"),
    ("pull_request_target check removed", "            if any(re.search(", "            if False and any(re.search("),
    ("unpinned uses allowed", "            elif not PINNED.match(ref):", "            elif False:"),
    ("docker tag allowed", "                if not DIGEST.match(ref):", "                if False:"),
    ("runner group allowed", '            if v.startswith("{"):\n                report(',
     '            if v.startswith("{"):\n                (lambda *a: None)('),
    ("floating -latest label allowed", "    elif FLOATING.search(label):", "    elif False:"),
    ("floating label matched with case", 'r"-latest(-|$)", re.IGNORECASE)', 'r"-latest(-|$)")'),
    ("floating larger-runner label allowed", 'r"-latest(-|$)"', 'r"-latest$"'),
    ("macOS guard check removed", '    elif label.startswith("macos-") and not guarded:', "    elif False:"),
    ("every job counts as guarded", "            ok = job_at.get(i) in guarded", "            ok = True"),
    ("a guard anywhere in the file counts", "            ok = job_at.get(i) in guarded", "            ok = bool(guarded)"),
    ("a step-level guard counts", "indent(l) == indent(body[0]) and PRIVATE_GUARD", "PRIVATE_GUARD"),
    ("matrix values skip the guard", "            check_label(v, {}, report, guarded)", "            check_label(v, {}, report)"),
    ("block-list labels skip the guard", 'findings.append(f"{path}:{n + 1}: {msg}"), ok)', 'findings.append(f"{path}:{n + 1}: {msg}"))'),
    ("an unfollowable job key is ignored", "        elif bad is not None:\n            bad.append(i)", "        elif False:\n            pass"),
    ("guarded_jobs ignores an unfollowable job key", "    if bad:\n        raise ValueError(", "    if False:\n        raise ValueError("),
    ("a matrix flow mapping is skipped silently", "                if bad is not None:\n                    bad.append(j)\n", ""),
    ("any private condition counts", r"\$\{\{\s*!\s*github", r"\$\{\{\s*!?\s*github"),
    ("the pull_request trigger is not checked", "            for n, msg in pull_request_findings(lines, i, m.group(1)):",
     "            for n, msg in []:"),
    ("a paths filter on pull_request is allowed", 'FILTER_KEYS = ("paths", "paths-ignore", "branches-ignore")',
     'FILTER_KEYS = ("paths-ignore", "branches-ignore")'),
    ("a paths-ignore filter on pull_request is allowed", 'FILTER_KEYS = ("paths", "paths-ignore", "branches-ignore")',
     'FILTER_KEYS = ("paths", "branches-ignore")'),
    ("a branches-ignore filter on pull_request is allowed", 'FILTER_KEYS = ("paths", "paths-ignore", "branches-ignore")',
     'FILTER_KEYS = ("paths", "paths-ignore")'),
    ("types without ready_for_review are allowed", 'if types is None or "ready_for_review" not in types:',
     "if types is None:"),
    ("a pull_request with no types is allowed", 'if types is None or "ready_for_review" not in types:',
     'if types is not None and "ready_for_review" not in types:'),
    ("an inline pull_request trigger is allowed", '        if re.search(r"(^|[\\s\\[{,\'\\"-])pull_request([\\s\\]}:,\'\\"]|$)", inline):',
     "        if False:"),
    ("a block list of types is not read", "                    types = [unquote(im.group(1)) for _, item in block(lines, k)",
     "                    types = [] if True else [unquote(im.group(1)) for _, item in block(lines, k)"),
    ("the private-and-full guard does not count", 'kind == "private-full"}', 'kind == "none"}'),
    ("the full guard counts as the macOS guard", 'kind == "private-full"}', 'kind in ("private-full", "full")}'),
    ("a step-level scope guard counts", "indent(l) == indent(body[0]) and l.lstrip()", "l.lstrip()"),
    ("the scope tool checks are not run",
     '    for n, msg in scope_tool_findings(lines, found):\n        findings.append(f"{path}:{n + 1}: {msg}")\n', ""),
    ("a run of the checkout's scope tool is allowed", "        if not NAME_KEY.match(line) and CHECKOUT_TOOL.search(line):",
     "        if False:"),
    ("a step name naming the scope tool counts as a run", "        if not NAME_KEY.match(line) and CHECKOUT_TOOL.search(line):",
     "        if CHECKOUT_TOOL.search(line):"),
    ("every job needs the base copy, not only scope", '        if name != "scope":\n            continue',
     '        if False:\n            continue'),
    ("the scope job needs no git show of the base copy", "        if not any(BASE_SHOW.search(l) for l in body):",
     "        if False:"),
    ("the scope job may run the base copy without -I", "        elif not any(BASE_RUN.search(l) for l in body):",
     "        elif False:"),
]


class LaunchError(Exception):
    """The suite could not be started: its confinement was refused in the child (SubprocessError) or the
    launch failed (OSError). The original is __cause__."""


def suite(tree):
    # Own bytecode cache per run: a cached .pyc is keyed by mtime (whole seconds) and size, so two
    # same-size mutants written in one second could otherwise share one. It may be written, so that a
    # suite that starts Python many times compiles each module once, not at every start.
    cache = tempfile.mkdtemp(prefix="mutate-pyc-")
    own = tempfile.mkdtemp(prefix="mut-")  # this run's TMPDIR: what the suite leaves there goes with it
    env = dict(os.environ, PYTHONPYCACHEPREFIX=cache, TMPDIR=own)
    env.pop("PYTHONDONTWRITEBYTECODE", None)
    try:
        try:
            return subprocess.run([sys.executable, "-m", "unittest", "tests.test_check_workflows"],
                                  cwd=tree, preexec_fn=signal_scope.preexec(),
                                  capture_output=True, text=True, env=env).returncode
        except (subprocess.SubprocessError, OSError) as e:  # the launch itself, nothing else
            raise LaunchError(str(e)) from e
    finally:
        shutil.rmtree(cache, ignore_errors=True)
        if not mutate.remove_tree(own):
            print(mutate.stays_line([own]))


def build_tree(tree=None):
    """A temp tree the suite runs in: tests/, the lint, and the real workflows (the suite lints
    them, so a tree without them fails before any mutant is tried). Fills TREE, or a new temp
    directory when none is given. Returns (tree, lint path)."""
    tree = tree or pathlib.Path(tempfile.mkdtemp())
    shutil.copytree(ROOT / "tests", tree / "tests")
    shutil.copytree(ROOT / ".github" / "workflows", tree / ".github" / "workflows")
    (tree / "tools").mkdir()
    target = tree / "tools" / "check-workflows.py"
    target.write_text(SRC)
    return tree, target


def main():
    signal.signal(signal.SIGCHLD, signal.SIG_DFL)  # an ignored SIGCHLD makes subprocess read every result as 0
    sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
    import heavy_lock
    if not heavy_lock.proof():
        print(heavy_lock.refusal("mutate-check-workflows.py", "python3 tools/mutate-check-workflows.py"), file=sys.stderr)
        return 1
    reason = signal_scope.refusal_reason()
    if reason is not None:
        print(f"mutate-check-workflows.py: refusing to run: {reason}", file=sys.stderr)
        return 1
    tree = pathlib.Path(tempfile.mkdtemp())
    try:
        return run_mutants(tree)
    except LaunchError as e:  # a launch that failed or was refused in the child: not a kill, not a survivor
        again = signal_scope.refusal_reason()  # the likely reason: Popen reports only "preexec_fn"
        why = "no reason found on a second check" if again is None else again
        print(f"mutate-check-workflows.py: the suite could not be started, the run is stopped: {e} ({why})",
              file=sys.stderr)
        return 1
    finally:
        shutil.rmtree(tree, ignore_errors=True)


def run_mutants(tree):
    _, target = build_tree(tree)
    if suite(tree) != 0:
        print("mutate-check-workflows: the unmutated tests fail; fix them first")
        return 1
    bad = 0
    for name, old, new in MUTANTS:
        if SRC.count(old) != 1:
            print(f"  NOT APPLIED  {name}")
            bad = 1
            continue
        mutated = SRC.replace(old, new)
        try:
            compile(mutated, "check-workflows.py", "exec")
        except SyntaxError:
            # A mutant that doesn't parse "fails" every test for the wrong reason.
            print(f"  INVALID      {name} (not valid Python; fix the mutant)")
            bad = 1
            continue
        target.write_text(mutated)
        if suite(tree) == 0:
            print(f"  SURVIVED     {name}")
            bad = 1
        else:
            print(f"  killed       {name}")
    target.write_text(SRC)
    print("mutate-check-workflows: " + ("a mutant survived or didn't apply" if bad else f"all {len(MUTANTS)} mutants killed"))
    return bad


if __name__ == "__main__":
    sys.exit(main())
