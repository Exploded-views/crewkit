#!/usr/bin/env python3
"""Count the tokens this host's sessions used in a window. Counts only: no text is printed.

Run by `crewkit tokens` (libexec/crewkit-tokens), which reads the settings. Counting rules:
assistant entries with a usage object and a timestamp; a token is input, cache write or output,
and cache reads are kept apart; one count per API message (message id plus request id), at its
largest; an entry without a message id counts by itself.
"""
import argparse
import datetime as dt
import json
import pathlib
import sys

FIELDS = (("input", "input_tokens"), ("cache_write", "cache_creation_input_tokens"),
          ("output", "output_tokens"), ("cache_read", "cache_read_input_tokens"))


def parse_time(text):
    """An aware UTC time, or None: a time without a zone cannot be placed in a window, and one
    at the edge of the date range can have no UTC form."""
    try:
        when = dt.datetime.fromisoformat(text.replace("Z", "+00:00"))
        return when.astimezone(dt.timezone.utc) if when.tzinfo else None
    except (AttributeError, TypeError, ValueError, OverflowError):
        return None


def entries(path, unreadable):
    """The JSON objects of a transcript's lines that may matter; a broken line is skipped."""
    try:
        with open(path, errors="replace") as handle:
            for line in handle:
                if not ('"usage"' in line or '"custom-title"' in line or '"agent-name"' in line):
                    continue
                try:
                    entry = json.loads(line)
                except (ValueError, RecursionError):
                    continue
                if isinstance(entry, dict):
                    yield entry
    except OSError:
        unreadable.add(path)


def usage_of(entry):
    """(key or None, time, counts) for an assistant entry with usage and a time, else None."""
    message = entry.get("message")
    if entry.get("type") != "assistant" or not isinstance(message, dict):
        return None
    usage, when = message.get("usage"), parse_time(entry.get("timestamp"))
    if not isinstance(usage, dict) or not usage or when is None:
        return None
    counts = {}
    for name, field in FIELDS:
        value = usage.get(field)
        counts[name] = value if type(value) is int and value > 0 else 0
    mid = message.get("id")
    key = (str(mid), str(entry.get("requestId"))) if mid else None
    return key, when, counts


def total_of(counts):
    return counts["input"] + counts["cache_write"] + counts["output"]


def sessions(root, unreadable):
    """{(project, session): [(path, is_subagent, mtime)]} for every transcript under root."""
    found = {}
    for pattern, is_sub in (("*/*.jsonl", False), ("*/*/subagents/**/*.jsonl", True)):
        for path in sorted(root.glob(pattern)):
            parts = path.relative_to(root).parts
            sid = parts[1] if is_sub else path.stem
            try:
                mtime = path.stat().st_mtime
            except OSError:
                unreadable.add(path)
                continue
            found.setdefault((parts[0], sid), []).append((path, is_sub, mtime))
    return found


def matches(name, patterns):
    """A pattern is a whole title, or a prefix when it ends in `*`; case does not matter."""
    name = name.lower()
    return any(name.startswith(p[:-1]) if p.endswith("*") else name == p for p in patterns)


def listed(text):
    return [item.strip() for item in text.split(",") if item.strip()]


def count(root, since, until, titles, prefixes, projects):
    unreadable, records, keyed, names = set(), [], {}, {}
    found = sessions(root, unreadable)
    fresh = {who for who, files in found.items() if any(m >= since.timestamp() for _, _, m in files)}
    for main_files in (True, False):
        for who, files in found.items():
            for path, is_sub, mtime in files:
                if is_sub == main_files or who not in fresh:
                    continue
                old = mtime < since.timestamp()
                # An old main file holds no entry of the window, only perhaps the title.
                if old and (is_sub or not titles):
                    continue
                for entry in entries(path, unreadable):
                    kind = entry.get("type")
                    if not is_sub and kind in ("custom-title", "agent-name"):
                        value = entry.get("customTitle" if kind == "custom-title" else "agentName")
                        if isinstance(value, str) and value:
                            names.setdefault(who, {})[kind] = value
                        continue
                    got = None if old else usage_of(entry)
                    if got is None or not since <= got[1] < until:
                        continue
                    key, _, counts = got
                    if key is None or key not in keyed:
                        records.append([who, counts])
                        if key is not None:
                            keyed[key] = len(records) - 1
                    elif total_of(counts) > total_of(records[keyed[key]][1]):
                        records[keyed[key]][1] = counts

    def counted(who):
        project, sid = who
        known = names.get(who, {})
        title = known.get("custom-title") or known.get("agent-name") or sid[:8]
        return not (project in projects or sid.startswith(tuple(prefixes))
                    or matches(title, titles))

    kept = [counts for who, counts in records if counted(who)]
    result = {name: sum(c[name] for c in kept) for name, _ in FIELDS}
    result.update(total=total_of(result), turns=len(kept), unreadable=len(unreadable))
    return result, len(found)


def thousands(n):
    return f"{(n + 500) // 1000}k"


def main(argv=None):
    ap = argparse.ArgumentParser(prog="tokens.py")
    ap.add_argument("--root", required=True)
    ap.add_argument("--hours", type=int, required=True)
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--exclude-titles", default="")
    ap.add_argument("--exclude-sessions", default="")
    ap.add_argument("--exclude-projects", default="")
    a = ap.parse_args(argv)
    until = dt.datetime.now(dt.timezone.utc)
    since = until - dt.timedelta(hours=a.hours)
    got, transcripts = count(pathlib.Path(a.root), since, until,
                               [t.lower() for t in listed(a.exclude_titles)],
                               listed(a.exclude_sessions), set(listed(a.exclude_projects)))
    if not transcripts:
        print("crewkit tokens: no transcript files under tokens.projects_dir", file=sys.stderr)
    if got["unreadable"]:
        print(f"crewkit tokens: {got['unreadable']} transcript file(s) could not be read; "
              "the counts are too low", file=sys.stderr)
    if a.json:
        stamp = "%Y-%m-%dT%H:%M:%SZ"
        print(json.dumps({"schema": "crewkit.tokens/v1", "generated_at": until.strftime(stamp),
                          "since": since.strftime(stamp), "hours": a.hours, **got}))
    else:
        print(f"tokens {a.hours}h: {thousands(got['total'])} (in {thousands(got['input'])}, "
              f"cache-write {thousands(got['cache_write'])}, out {thousands(got['output'])}), "
              f"cache-read {thousands(got['cache_read'])}, turns {got['turns']}")


if __name__ == "__main__":
    main()
