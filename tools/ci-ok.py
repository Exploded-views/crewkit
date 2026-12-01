#!/usr/bin/env python3
"""ci-ok.py: the decision behind ci.yml's ci-ok job, the one check
meant to be required (see docs/testing.md).

Reads RESULTS, `toJSON(needs)` ({job: {"result": ..., "outputs": {...}}}). A plain list of
results can't carry the scope job's output, so it fails. Every job needs a result.

The scope job (tools/ci-scope.py) must be in RESULTS with result "success" and a `scope` output
of draft, docs or full; anything else fails. What may be skipped then depends on the scope:

  - draft: fails always ("the full CI has not run"): a draft pull request is not checked.
  - docs: every other job must be "success", except that a job may be "skipped" if its own `if:`
    is one of the scope guards (tools/check-workflows.py, job_guards): `needs.scope.outputs.scope
    == 'full'`, `... != 'docs'`, `needs.scope.outputs.install == 'true'`, or
    `!github.event.repository.private && needs.scope.outputs.scope == 'full'`.
  - full: every other job must be "success", except that a job guarded by the install guard may
    be "skipped" when the scope job's `install` output is "false", and a job guarded by the
    private-repo guard (`${{ !github.event.repository.private }}`, alone or with the full scope)
    may be "skipped" when PRIVATE is "true" (`${{ github.event.repository.private }}`).

The guarded jobs are read from WORKFLOW (default .github/workflows/ci.yml), so the list can't drift
from the guards. A skip of an unguarded job, a skip on a public repo, with PRIVATE unset, or
under the wrong scope, and any failure, cancellation, empty list or unreadable input fails.
The pass line names the scope and the skipped jobs. Exit 0 = all green, 1 = not.
"""
import importlib.util
import json
import os
import pathlib
import sys

SCOPES = ("draft", "docs", "full")
# The guard forms a job may carry to be skipped under scope docs (tools/check-workflows.py).
DOCS_MAY_SKIP = ("full", "not-docs", "install", "private-full")


def job_guards(workflow):
    spec = importlib.util.spec_from_file_location(
        "check_workflows", pathlib.Path(__file__).resolve().parent / "check-workflows.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    lines = [mod.strip_comment(l) for l in pathlib.Path(workflow).read_text(encoding="utf-8").splitlines()]
    return mod.job_guards(lines)


def guarded_jobs(workflow):
    """The jobs that may be skipped while the repo is private."""
    return {job for job, kind in job_guards(workflow).items() if kind in ("private", "private-full")}


def main():
    try:
        results = json.loads(os.environ["RESULTS"])
    except (KeyError, ValueError):
        print("ci-ok: RESULTS is missing or not JSON")
        return 1
    if isinstance(results, dict):
        if not all(isinstance(v, dict) and "result" in v for v in results.values()):
            print("ci-ok: RESULTS is not toJSON(needs): every job needs a result")
            return 1
        named = {job: v["result"] for job, v in results.items()}
    elif isinstance(results, list):
        named = {f"job {n + 1}": r for n, r in enumerate(results)}
    else:
        named = {}
    if not named:
        print("ci-ok: no job results to judge")
        return 1
    if not isinstance(results, dict):
        print("ci-ok: RESULTS is a plain list, which can't carry the scope job's output; use toJSON(needs)")
        return 1
    if "scope" not in named:
        print("ci-ok: the scope job is not in RESULTS, so there is no telling what should have run")
        return 1
    if named["scope"] != "success":
        print(f"ci-ok: the scope job's result is {named['scope']!r}, so there is no telling what should have run")
        return 1
    outputs = results["scope"].get("outputs")
    outputs = outputs if isinstance(outputs, dict) else {}
    scope, install = outputs.get("scope"), outputs.get("install")
    if scope not in SCOPES:
        print(f"ci-ok: the scope job's scope output is {scope!r}, not draft, docs or full")
        return 1
    if scope == "draft":
        print("ci-ok: draft: the full CI has not run (mark the PR ready)")
        return 1
    others = {job: r for job, r in named.items() if job != "scope"}
    if not others:
        print("ci-ok: no job results to judge besides the scope job")
        return 1
    skipped = [job for job, r in others.items() if r == "skipped"]
    guards = {}
    if skipped:
        try:
            guards = job_guards(os.environ.get("WORKFLOW", ".github/workflows/ci.yml"))
        except OSError as e:
            print(f"ci-ok: cannot read the workflow to find the scope and private-repo guards ({e.__class__.__name__})")
            return 1
        except ValueError as e:
            print(f"ci-ok: {e}")
            return 1
    private = os.environ.get("PRIVATE") == "true"

    def may_skip(job):
        kind = guards.get(job)
        if scope == "docs":
            return kind in DOCS_MAY_SKIP
        if kind == "install":
            return install == "false"
        return kind in ("private", "private-full") and private

    bad = [f"{job}: {r!r}" for job, r in others.items() if r != "success" and not (r == "skipped" and may_skip(job))]
    if bad:
        print(f"ci-ok: scope {scope}: not every needed job succeeded: " + ", ".join(bad))
        return 1
    note = f" (skipped: {', '.join(skipped)})" if skipped else ""
    print(f"ci-ok: scope {scope}: all {len(others)} needed jobs succeeded or were skipped as allowed{note}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
