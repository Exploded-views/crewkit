#!/usr/bin/env python3
"""mutant-budget.py: check that every mutation spec in the CI matrix fits the mutants job's time limit.

    tools/mutant-budget.py [--root DIR] [--strict]

One rule for every spec of the `mutants` job's matrix in .github/workflows/ci.yml: its largest slice
must fit the job. The largest slice takes the spec's baseline time plus ceil(M / N) mutants at the
measured seconds a mutant, where M is the spec's mutant count (tests/mutants/NAME.json) and N its
slice count (the K of NAME.json@KofN entries, 1 when the spec is listed whole). Multiplied by
`ci_headroom` (perf-budgets.json), that must not exceed the job's `timeout-minutes` x 60.

tests/mutant-times.json holds the measurements, keyed by spec file name:
  {"baseline_s": number > 0, "per_mutant_s": number > 0, "mutants_measured": whole number >= 1,
   "machine": "<class>", "measured": "YYYY-MM-DD", "source": "<short note>"}
Take the figures from the `timing:` line of `tools/mutate.py --first 5 [--slice K/N] SPEC` (docs/testing.md).
`machine` is a class of machine ("Apple-silicon laptop"), never a host, an address or a session name.
It is put through NFKC (a full-width @ becomes @) and lowercased; `_` and every Unicode dash become `-`
and the single curly quotes (U+2018, U+2019) and the backtick become an apostrophe; then it is split into words. A word is refused
when it has a hyphen and is made only of letters, or of letters and a last part that is digits
("crew-gate-2") or two or more letters then digits ("dev-vm2", "web-server01"): the shape of a
session, host or computer name ("ab-cd", "alices-macbook-pro"). It is let
through when it is a known hardware or runner word ("single-board", "raspberry-pi", "x86-64"), or has a
digit in a part before the last ("m2-pro", "i7-12700", "ubuntu-22.04"). A word that starts with a runner
or hardware prefix ("ubuntu-", "macos-", "windows-", "self-hosted-", "ryzen-", "raspberry-pi-") has the
prefix cut off and the rest checked again: "ubuntu-ab-cd" is refused, "ryzen-7" and "macos-14" pass, and
"self-hosted-runner" passes because "runner" has no hyphen (no special entry is needed). A session name
with a digit inside a part ("ab2-cd") passes. Also refused: a dot followed
by two or more letters (a domain), an IPv4 or IPv6 address (a time like 12:30:45 is not one), a MAC
address, a possessive ("Alice's", with or without a word after it), and an `@`. This is a guard against
slips, not proof: a bare single word that is a host name can't be told from a class word, so a
review has to catch it.
A malformed matrix token (not NAME.json or NAME.json@KofN) is reported by tools/lint-skills.py, which
owns the matrix rules; this check skips what it can't read.

Each spec with an entry is judged by its own figures: OK, or OVER with the smallest N that fits (or
the note that none fits even at N = M). A spec without an entry is judged by a bound:
the table's largest baseline and its slowest mutant, put through the same rule: "cleared by bound"
if that fits, "needs measuring" if it doesn't or the table is empty. The bound is a planning aid only:
it assumes the spec is no slower than the measured ones and is not proof of fit (a spec slower than
every measured one can clear it and still not fit). Unmeasured specs ("cleared by bound" and
"needs measuring") don't fail the check unless --strict is given; --strict fails both, since the bound
is a planning aid and not proof, and then, when any spec lacks a measurement, ends with one stderr
line naming how many. The table itself is checked too (unknown or missing keys, figures that
aren't positive numbers, a bad date, an entry for a spec that doesn't exist, a machine that names a
host); every problem is reported.

DIR defaults to the repository this script is in (a fixture tree in the tests).
The CI matrix is read here the way tools/lint-skills.py reads it (the `spec:` list of the `mutants`
job); that code is inside one lint function and not importable, so this is a second reader of the
same lines, and lint-skills.py still decides which entries are valid.

Exit 0 = ok, 1 = a spec over budget, a bad table or file, or (with --strict) a spec with no
table entry (cleared by bound or needs measuring), 2 = usage.
"""
import datetime
import json
import math
import re
import sys
import unicodedata
from pathlib import Path

KEYS = ("baseline_s", "per_mutant_s", "mutants_measured", "machine", "measured", "source")
ENTRY = re.compile(r"^\s+-\s+([A-Za-z0-9_.-]+\.json)(?:@([0-9]+)of([0-9]+))?\s*$")
# A hyphenated word of letters only, with a last part of letters, digits, or two or more letters and
# digits: crew-gate, crew-gate-2, dev-vm2 (but not apple-m2 or cortex-a72, one letter then digits).
HYPHEN_WORD = re.compile(r"^[a-z]+(?:-[a-z]+)*-(?:[a-z]+|[0-9]+|[a-z]{2,}[0-9]+)$")
HARDWARE_WORDS = {"single-board", "self-hosted", "multi-core", "low-power", "ubuntu-latest", "windows-latest",
                  "macos-latest", "github-hosted", "apple-silicon", "quad-core", "dual-core", "octa-core",
                  "hexa-core", "six-core", "eight-core", "bare-metal", "mac-mini", "raspberry-pi", "x86-64", "arm64-based", "arm-based", "intel-based", "x86-based"}
# Prefixes of runner and hardware names. A word that passes by one has the prefix cut off and the rest
# checked again: "ubuntu-ab-cd" is refused, "self-hosted-runner" (the rest "runner" has no hyphen) and
# "ubuntu-22.04" pass.
HARDWARE_PREFIXES = ("ubuntu-latest-", "macos-latest-", "windows-latest-", "ubuntu-", "macos-", "windows-",
                     "self-hosted-", "x86-64-", "github-hosted-", "apple-silicon-", "ryzen-", "raspberry-pi-")
MAC = re.compile(r"(?<![0-9a-f])[0-9a-f]{2}([:-])(?:[0-9a-f]{2}\1){4}[0-9a-f]{2}(?![0-9a-f])")
POSSESSIVE = re.compile(r"[a-z0-9]'s(?![a-z0-9])")
IPV4 = re.compile(r"(?<![0-9])[0-9]{1,3}(?:\.[0-9]{1,3}){3}(?![0-9])")
_G = r"[0-9a-f]{1,4}"
IPV6 = re.compile(rf"(?<![\w:])(?:(?:{_G}:){{7}}{_G}|(?:{_G}(?::{_G}){{0,6}})?::(?:{_G}(?::{_G}){{0,6}})?)(?![\w:])")
DATE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}\Z")


def usage():
    print("mutant-budget: usage: mutant-budget.py [--root DIR] [--strict]", file=sys.stderr)
    return 2


def read_ci(root):
    """(matrix {spec: N}, timeout-minutes) of the `mutants` job, or raise ValueError."""
    try:
        lines = (root / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8").splitlines()
    except OSError as e:
        raise ValueError(f"cannot read .github/workflows/ci.yml ({e.__class__.__name__})") from None
    job, in_spec, timeout, ns = None, False, None, {}
    for line in lines:
        m = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
        if m:
            job, in_spec = m.group(1), False
            continue
        if job != "mutants":
            continue
        t = re.match(r"^    timeout-minutes:\s*([0-9]+)\s*(?:#.*)?$", line)
        if t and timeout is None:
            timeout = int(t.group(1))
        if re.match(r"^\s+spec:\s*$", line):
            in_spec = True
            continue
        item = ENTRY.match(line)
        if in_spec and item:
            name, n = item.group(1), int(item.group(3) or 1)
            if item.group(2) and not 1 <= int(item.group(2)) <= n:
                continue  # K outside 1..N (and N below 1): lint-skills.py reports the token
            if ns.setdefault(name, n) != n:
                raise ValueError(f"{name} is listed with different slice counts")
        elif in_spec and line.strip():
            in_spec = False
    if timeout is None:
        raise ValueError("the `mutants` job in ci.yml has no timeout-minutes")
    if not ns:
        raise ValueError("the `mutants` job in ci.yml has no spec matrix")
    return ns, timeout


def read_json(path, what):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        raise ValueError(f"cannot read {what} ({e.__class__.__name__})") from None


def good_number(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v) and v > 0


def machine_problem(v):
    """Why V can't be a machine class, or None."""
    if not isinstance(v, str) or not v.strip():
        return "must be a non-empty text"
    low = "".join("-" if c == "_" or c == "\u2212" or unicodedata.category(c) == "Pd" else c
                  for c in unicodedata.normalize("NFKC", v).lower())
    low = low.replace("\u2019", "'").replace("\u2018", "'").replace("`", "'")
    if re.search(r"\.[a-z]{2,}", low):
        return "looks like a host name (a dot followed by letters)"
    if IPV4.search(low) or IPV6.search(low):
        return "looks like an IP address"
    if MAC.search(low):
        return "looks like a MAC address"
    if POSSESSIVE.search(low):
        return "has a possessive (a computer name)"
    if "@" in low:
        return "has an @"
    for word in (w.strip(".-") for w in re.split(r"[^a-z0-9.-]+", low)):
        prefix = next((p for p in HARDWARE_PREFIXES if word.startswith(p)), "")
        rest = word[len(prefix):]
        if HYPHEN_WORD.match(rest) and rest not in HARDWARE_WORDS:
            return f"has {word!r}, which looks like a host, session or agent name"
    return None


def check_table(table, specs):
    """(problems, the entries that are fine)."""
    problems, good = [], {}
    if not isinstance(table, dict):
        return ["mutant-times.json must be an object keyed by spec file name"], {}
    for name, e in table.items():
        before = len(problems)
        if name not in specs:
            problems.append(f"mutant-times.json: {name}: no such spec in tests/mutants/")
        if not isinstance(e, dict):
            problems.append(f"mutant-times.json: {name}: must be an object")
            continue
        for key in sorted(set(e) - set(KEYS)):
            problems.append(f"mutant-times.json: {name}: unknown key {key!r}")
        for key in KEYS:
            if key not in e:
                problems.append(f"mutant-times.json: {name}: missing key {key!r}")
        for key in ("baseline_s", "per_mutant_s"):
            if key in e and not good_number(e[key]):
                problems.append(f"mutant-times.json: {name}: {key} must be a positive number")
        v = e.get("mutants_measured")
        if "mutants_measured" in e and not (isinstance(v, int) and not isinstance(v, bool) and v >= 1):
            problems.append(f"mutant-times.json: {name}: mutants_measured must be a whole number of at least 1")
        if "machine" in e:
            why = machine_problem(e["machine"])
            if why:
                problems.append(f"mutant-times.json: {name}: machine {why}")
        if "measured" in e:
            d = e["measured"]
            try:
                ok = isinstance(d, str) and DATE.match(d) and datetime.date.fromisoformat(d)
            except ValueError:
                ok = False
            if not ok:
                problems.append(f"mutant-times.json: {name}: measured must be a date, YYYY-MM-DD")
        if "source" in e and not (isinstance(e["source"], str) and e["source"].strip()):
            problems.append(f"mutant-times.json: {name}: source must be a non-empty text")
        if len(problems) == before:
            good[name] = e
    return problems, good


def worst_secs(baseline, per, count, n):
    """The largest slice: the baseline plus ceil(count / n) mutants."""
    return baseline + math.ceil(count / n) * per


def smallest_n(baseline, per, count, headroom, limit):
    for n in range(1, max(count, 1) + 1):
        if worst_secs(baseline, per, count, n) * headroom <= limit:
            return n
    return None


def minutes(secs):
    return f"{secs / 60:.1f} min"


def main(argv):
    args = list(argv[1:])
    root, strict = Path(__file__).resolve().parent.parent, False
    while args:
        a = args.pop(0)
        if a in ("-h", "--help"):
            print(__doc__.strip())
            return 0
        if a == "--strict":
            strict = True
        elif a == "--root" and args:
            root = Path(args.pop(0))
        else:
            return usage()
    try:
        matrix, timeout = read_ci(root)
        perf = read_json(root / "perf-budgets.json", "perf-budgets.json")
        if not isinstance(perf, dict):
            raise ValueError("perf-budgets.json must be an object")
        headroom = perf.get("ci_headroom")
        if not good_number(headroom):
            raise ValueError("perf-budgets.json has no positive ci_headroom")
        table = read_json(root / "tests" / "mutant-times.json", "tests/mutant-times.json")
    except ValueError as e:
        print(f"mutant-budget: {e}")
        return 1
    limit = timeout * 60
    counts, errors = {}, []
    for name in sorted(p.name for p in (root / "tests" / "mutants").glob("*.json")):
        try:
            counts[name] = len(read_json(root / "tests" / "mutants" / name, name)["mutants"])
        except (ValueError, KeyError, TypeError) as e:
            if name in matrix:
                errors.append(f"{name}: not a readable mutation spec ({e})")
    table_problems, entries = check_table(table, set(counts))
    errors += table_problems
    bound = None
    if entries:
        bound = (max(e["baseline_s"] for e in entries.values()), max(e["per_mutant_s"] for e in entries.values()))
    tally = {"OK": 0, "cleared": 0, "needs": 0, "OVER": 0}
    for name in sorted(matrix):
        n = matrix[name]
        if name not in counts:
            errors.append(f"{name}: in the CI matrix but not a spec in tests/mutants/")
            continue
        m = counts[name]
        head = f"{name}: M={m} N={n}"
        if name in entries:
            e = entries[name]
            worst = worst_secs(e["baseline_s"], e["per_mutant_s"], m, n)
            text = f"worst {minutes(worst)} locally, {minutes(worst * headroom)} at headroom {headroom:g}, limit {timeout} min"
            if worst * headroom <= limit:
                tally["OK"] += 1
                print(f"OK    {head} {text}")
            else:
                fit = smallest_n(e["baseline_s"], e["per_mutant_s"], m, headroom, limit)
                tally["OVER"] += 1
                print(f"OVER  {head} {text}; "
                      + (f"smallest N that fits: {fit}" if fit else "none fits even at N = M"))
        elif bound:
            base, per = bound
            worst = worst_secs(base, per, m, n)
            sums = f"(baseline {base:g} + ceil({m}/{n}) x {per:g}) x {headroom:g} = {worst * headroom:g} s of {limit} s"
            if worst * headroom <= limit:
                tally["cleared"] += 1
                print(f"cleared by bound  {head} {sums}")
            else:
                tally["needs"] += 1
                print(f"needs measuring   {head} (the bound fails: {sums})")
        else:
            tally["needs"] += 1
            print(f"needs measuring   {head} (the table has no entry to bound it)")
    for line in errors:
        print(f"ERROR {line}")
    print(f"summary: {len(matrix)} specs, {tally['OK']} ok, {tally['cleared']} cleared by bound, "
          f"{tally['needs']} needs measuring, {tally['OVER']} over budget, {len(errors)} errors")
    unmeasured = tally["cleared"] + tally["needs"]
    if strict and unmeasured:
        have = " has" if unmeasured == 1 else "s have"
        print(f"mutant-budget: --strict: {unmeasured} spec{have} no measurement "
              f"({tally['needs']} needs measuring, {tally['cleared']} cleared by bound)", file=sys.stderr)
    return 1 if errors or tally["OVER"] or (strict and unmeasured) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
