#!/usr/bin/env python3
"""ci-cost-ratchet.py: CI job cost may only go down or stay equal.

Usage: tools/ci-cost-ratchet.py BUDGET.json MEASURED.json [--tighten]

Both files are one flat JSON object, job name -> seconds (a finite number above 0). Each must
be a regular file of at most 1 MiB, and they must be two different files, with or without
--tighten: the same path, or a symlink or hard link to the other file, is refused. A job over
its budget, or present in only one file, is a finding. --tighten, and only when there are no
findings, lowers each budget that was beaten; it never raises one and never writes MEASURED.
It won't write through a symlinked BUDGET. The ratchet only lets cost go down or stay equal.

Exit 0 = clean, 1 = findings, 2 = bad usage or input, or the budget could not be rewritten.
"""
import json
import math
import os
import stat
import sys
import tempfile

MAX_BYTES = 1 << 20


class Refused(Exception):
    pass


def shown(text):
    """TEXT on one printable line: control characters, line separators and lone surrogates escaped."""
    return "".join(
        f"\\u{ord(c):04x}"
        if ord(c) < 0x20 or 0x7F <= ord(c) <= 0x9F or 0xD800 <= ord(c) <= 0xDFFF or c in "  "
        else c
        for c in text)


def number(value):
    if isinstance(value, int) or value.is_integer():
        return str(int(value))
    return repr(value)


def unique_keys(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise Refused("duplicate key")
    return result


def good_value(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return False
    if value <= 0:
        return False
    # An int is always finite, and a huge one can't be converted to the float isfinite() wants.
    return isinstance(value, int) or math.isfinite(value)


def read_input(path):
    """PATH's bytes: a regular file of at most MAX_BYTES, and never blocking to find that out."""
    # Without O_NONBLOCK, opening a FIFO that has no writer waits for one.
    with open(path, "rb", opener=lambda name, flags: os.open(name, flags | os.O_NONBLOCK)) as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            raise Refused("not a regular file")
        data = handle.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise Refused("larger than 1 MiB")
    return data


def load(path):
    try:
        data = read_input(path)
        doc = json.loads(data.decode("utf-8"), object_pairs_hook=unique_keys)
    except (Refused, OSError, ValueError, RecursionError) as error:
        raise Refused(f"{path}: {error}") from None
    if not isinstance(doc, dict) or not doc:
        raise Refused(f"{path}: the top level must be a non-empty object")
    for job, value in doc.items():
        if not job:
            raise Refused(f"{path}: empty job name")
        if not good_value(value):
            raise Refused(f"{path}: {job}: the value must be a finite number above 0")
    return doc


def compare(budget, measured):
    findings = []
    for job in sorted(budget.keys() | measured.keys()):
        if job not in budget:
            findings.append(f"no-budget: {shown(job)}")
        elif job not in measured:
            findings.append(f"not-measured: {shown(job)}")
        elif measured[job] > budget[job]:
            findings.append(f"over: {shown(job)}: measured {number(measured[job])} > budget {number(budget[job])}")
    return findings


def replace_file(path, text):
    """Write TEXT over PATH atomically, keeping its permission bits."""
    temp = None
    try:
        mode = stat.S_IMODE(os.stat(path).st_mode)
        fd, temp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)), prefix=".ci-cost-ratchet-")
        with open(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(temp, mode)
        os.replace(temp, path)
    except BaseException as error:
        if temp is not None:
            try:
                os.unlink(temp)
            except OSError:
                pass
        if isinstance(error, Exception):
            raise Refused(f"{path}: can't rewrite: {error}") from None
        raise


def tighten(path, budget, measured):
    lowered = sorted(job for job in budget if measured[job] < budget[job])
    if not lowered:
        return
    lines = [f"tightened: {shown(job)}: {number(budget[job])} -> {number(measured[job])}" for job in lowered]
    new = dict(budget)
    for job in lowered:
        new[job] = measured[job]
    replace_file(path, json.dumps(new, indent=2) + "\n")
    for line in lines:
        print(line)


def run(argv):
    flags = [a for a in argv if a.startswith("-")]
    paths = [a for a in argv if not a.startswith("-")]
    if len(paths) != 2 or any(a != "--tighten" for a in flags):
        raise Refused("usage: ci-cost-ratchet.py BUDGET.json MEASURED.json [--tighten]")
    budget_path, measured_path = paths
    budget, measured = load(budget_path), load(measured_path)
    if flags:
        if os.path.islink(budget_path):
            raise Refused(f"{budget_path}: --tighten won't write through a symlink")
    try:
        same = os.path.samefile(budget_path, measured_path)
    except OSError as error:
        raise Refused(str(error)) from None
    # A file compared with itself is never over budget, so a miswired call would always pass.
    if same:
        raise Refused("BUDGET and MEASURED must be different files")
    findings = compare(budget, measured)
    if findings:
        for line in findings:
            print(line)
        print(f"{len(findings)} finding(s)")
        return 1
    if flags:
        tighten(budget_path, budget, measured)
    return 0


def main(argv):
    # A locale that can't encode a job name must not turn printing it into a traceback.
    sys.stdout.reconfigure(errors="backslashreplace")
    try:
        return run(argv)
    except Refused as error:
        print(f"ci-cost-ratchet: {shown(str(error))}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
