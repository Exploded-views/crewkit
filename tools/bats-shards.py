#!/usr/bin/env python3
"""bats-shards.py: split tests/*.bats into N groups by measured file time.

    tools/bats-shards.py [--root DIR] files K/N [--extra K=SECONDS]...  # the bats files of shard K of N, one per line
    tools/bats-shards.py [--root DIR] totals N [--extra K=SECONDS]...   # each shard's seconds, then the largest
    tools/bats-shards.py [--root DIR] check       # the tables name exactly tests/*.bats and are well formed
    tools/bats-shards.py [--root DIR] extra MODE  # MODE's rows of tests/shard-extra.json, as K=SECONDS lines

DIR defaults to the repository this script is in. tests/bats-times.json maps each bats file name
to its measured seconds (a positive number). Files are placed heaviest first, each into the shard
with the least time so far (ties go to the lower shard), so the largest shard is within the
heaviest file of the mean. A bats file with no entry still runs, with the median weight; an entry
for a file that is gone is ignored by `files` and `totals` and reported by `check`. The result
depends only on the file names and the table, so every machine computes the same shards.

--coverage-times, before `files` or `totals`, weighs the files by tests/coverage-times.json instead:
each file's seconds under coverage.py, which slows some files far more than others (the numbers
tools/coverage-py.sh prints). That table may miss files: one with no entry gets the median of the
entries it has. With no such table the plain bats times are used. `check` reports an entry for a
file that is gone and a bad value. tools/coverage-py.sh plans its shards this way.

--extra K=SECONDS is time that shard K spends on other work (the Python unit tests, say) before
any bats file: the shard starts with it, so each shard's total, extra included, comes out as even
as the method allows. `totals` prints that total. tests/shard-extra.json holds the rows for each
job, {"tests": {"1": 150}, "coverage-py": {"1": 265}} (MODE is one of those names; no file or no
row means no extra); the scripts that run a shard read their job's row with `extra MODE`. A job's
extra is in the same seconds as the table that job is planned by.

Exit 0 = ok, 1 = a table is missing or bad, or `check` found a difference, 64 = usage.
"""
import json
import math
import re
import statistics
import sys
from pathlib import Path

MAX_SHARDS = 16
MODES = ("tests", "coverage-py")
EXTRA_FILE = "tests/shard-extra.json"
COVERAGE_FILE = "tests/coverage-times.json"


def usage():
    print("bats-shards: usage: bats-shards.py [--root DIR] files K/N | totals N [--extra K=SECONDS]... | check | extra MODE"
          "  (1 <= K <= N <= 16)", file=sys.stderr)
    return 64


def load_table(root):
    path = root / "tests" / "bats-times.json"
    try:
        table = json.loads(path.read_text())
    except (OSError, ValueError) as e:
        raise SystemExit(f"bats-shards: cannot read tests/bats-times.json ({e.__class__.__name__})") from None
    if not isinstance(table, dict) or not table:
        raise SystemExit("bats-shards: tests/bats-times.json must be a non-empty object of file: seconds")
    for name, secs in table.items():
        if isinstance(secs, bool) or not isinstance(secs, (int, float)) or not secs > 0:
            raise SystemExit(f"bats-shards: tests/bats-times.json: {name}: seconds must be a positive number")
    return table


def bats_files(root):
    return sorted(p.name for p in (root / "tests").glob("*.bats"))


def weights(root, table):
    files = bats_files(root)
    known = [table[f] for f in files if f in table]
    median = statistics.median(known) if known else 1
    return {f: table.get(f, median) for f in files}


def extra_seconds(text):
    """The seconds of one --extra K=SECONDS value as (K, seconds), or None if it is not one."""
    m = re.fullmatch(r"(\d{1,2})=(\d+(?:\.\d+)?)", text, re.ASCII)
    if not m or shard_count(m.group(1)) is None:
        return None
    secs = float(m.group(2))
    if not math.isfinite(secs) or not secs > 0:
        return None
    return int(m.group(1)), int(secs) if secs.is_integer() else secs


def take_extras(args):
    """(the arguments without any --extra K=SECONDS, {K: seconds}), or None for a bad or repeated --extra."""
    rest, extra, i = [], {}, 0
    while i < len(args):
        if args[i] != "--extra":
            rest.append(args[i])
            i += 1
            continue
        parsed = extra_seconds(args[i + 1]) if i + 1 < len(args) else None
        if parsed is None or parsed[0] in extra:
            return None
        extra[parsed[0]] = parsed[1]
        i += 2
    return rest, extra


def good_seconds(secs):
    """A row of the extra table: a finite positive number (not a bool, not an integer too big for a float)."""
    if isinstance(secs, bool) or not isinstance(secs, (int, float)):
        return False
    try:
        return math.isfinite(secs) and secs > 0
    except OverflowError:
        return False


def plain_seconds(secs):
    """Seconds as a plain decimal, never an exponent, so that --extra K=<it> accepts what `extra` prints."""
    return str(secs) if isinstance(secs, int) else format(secs, "f").rstrip("0").rstrip(".")


def load_extra(root):
    """({mode: {K: seconds}}, [problems]) from tests/shard-extra.json; a missing file is no extra."""
    try:
        data = json.loads((root / EXTRA_FILE).read_text())
    except FileNotFoundError:
        return {}, []
    except (OSError, ValueError) as e:
        return {}, [f"{EXTRA_FILE}: cannot read it ({e.__class__.__name__})"]
    if not isinstance(data, dict):
        return {}, [f"{EXTRA_FILE}: must be an object of mode: {{shard: seconds}}"]
    table, problems = {}, []
    for mode, rows in data.items():
        if mode not in MODES:
            problems.append(f"{EXTRA_FILE}: {mode}: not a mode (one of {', '.join(MODES)})")
        elif not isinstance(rows, dict):
            problems.append(f"{EXTRA_FILE}: {mode}: must be an object of shard: seconds")
        else:
            table[mode] = {}
            for k, secs in rows.items():
                if not k.isascii() or shard_count(k) is None:
                    problems.append(f"{EXTRA_FILE}: {mode}: {k}: the shard must be a number from 1 to {MAX_SHARDS}")
                elif not good_seconds(secs):
                    problems.append(f"{EXTRA_FILE}: {mode}: {k}: seconds must be a positive number")
                else:
                    table[mode][int(k)] = secs
    return table, problems


def load_coverage(root):
    """(tests/coverage-times.json or None when there is no such file, [problems])."""
    try:
        table = json.loads((root / COVERAGE_FILE).read_text())
    except FileNotFoundError:
        return None, []
    except (OSError, ValueError) as e:
        return None, [f"{COVERAGE_FILE}: cannot read it ({e.__class__.__name__})"]
    if not (isinstance(table, dict) and table):
        return None, [f"{COVERAGE_FILE}: must be a non-empty object of file: seconds"]
    problems = [f"{COVERAGE_FILE}: {name}: seconds must be a positive number"
                for name, secs in table.items() if not good_seconds(secs)]
    return (None, problems) if problems else (table, [])


def planning_table(root, coverage):
    """The times to split by: the coverage table when asked for and there, else the plain bats times."""
    if coverage:
        table, problems = load_coverage(root)
        if problems:
            raise SystemExit("bats-shards: " + "\nbats-shards: ".join(problems))
        if table is not None:
            return table
    return load_table(root)


def split(weight, n, extra=None):
    """[(files, seconds)] for n shards: heaviest first, each into the lightest shard so far.
    A shard starts with its extra seconds (the work it does besides bats files)."""
    extra = extra or {}
    shards = [([], extra.get(j + 1, 0)) for j in range(n)]
    for name in sorted(weight, key=lambda f: (-weight[f], f)):
        i = min(range(n), key=lambda j: (shards[j][1], j))
        shards[i] = (shards[i][0] + [name], shards[i][1] + weight[name])
    return [(sorted(files), secs) for files, secs in shards]


def shard_count(text):
    if not text.isdigit() or not 1 <= int(text) <= MAX_SHARDS:
        return None
    return int(text)


def main(argv):
    args = argv[1:]
    root = Path(__file__).resolve().parent.parent
    if args[:1] == ["--root"]:
        if len(args) < 2:
            return usage()
        root, args = Path(args[1]), args[2:]
    coverage = args[:1] == ["--coverage-times"]
    if coverage:
        args = args[1:]
    if not args:
        return usage()
    verb, rest = args[0], args[1:]
    if coverage and verb not in ("files", "totals"):
        return usage()
    if verb == "check":
        if rest:
            return usage()
        table = load_table(root)
        files = set(bats_files(root))
        problems = [f"{f}: no entry in tests/bats-times.json" for f in sorted(files - set(table))]
        problems += [f"{f}: no such file in tests/ (stale entry in tests/bats-times.json)" for f in sorted(set(table) - files)]
        problems += load_extra(root)[1]
        covered, bad = load_coverage(root)
        problems += bad
        problems += [f"{f}: no such file in tests/ (stale entry in {COVERAGE_FILE})" for f in sorted(set(covered or ()) - files)]
        if problems:
            print("\n".join(problems))
        return 1 if problems else 0
    if verb == "extra":
        if len(rest) != 1 or rest[0] not in MODES:
            return usage()
        table, problems = load_extra(root)
        if problems:
            print("bats-shards: " + "\nbats-shards: ".join(problems), file=sys.stderr)
            return 1
        for k, secs in sorted(table.get(rest[0], {}).items()):
            print(f"{k}={plain_seconds(secs)}")
        return 0
    if verb in ("files", "totals"):
        taken = take_extras(rest)
        if taken is None:
            return usage()
        rest, extra = taken
    if verb == "files":
        if len(rest) != 1 or rest[0].count("/") != 1:
            return usage()
        k_text, n_text = rest[0].split("/")
        k, n = shard_count(k_text), shard_count(n_text)
        if k is None or n is None or k > n or max(extra, default=0) > n:
            return usage()
        shards = split(weights(root, planning_table(root, coverage)), n, extra)
        print("\n".join(shards[k - 1][0]))
        return 0
    if verb == "totals":
        n = shard_count(rest[0]) if len(rest) == 1 else None
        if n is None or max(extra, default=0) > n:
            return usage()
        shards = split(weights(root, planning_table(root, coverage)), n, extra)
        for i, (files, secs) in enumerate(shards, 1):
            print(f"shard {i}/{n}: {secs:g}s ({len(files)} files)")
        print(f"largest: {max(s for _, s in shards):g}s")
        return 0
    return usage()


if __name__ == "__main__":
    sys.exit(main(sys.argv))
