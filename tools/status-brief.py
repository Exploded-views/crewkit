#!/usr/bin/env python3
r"""status-brief.py: render one status page from crew files, redacted, or refuse and write nothing.

Usage: status-brief.py CONFIG.json [NOW_ISO_UTC]

CONFIG is a JSON object; relative paths in it resolve against the config file's directory.
Keys (all required; items and projects only without api, see below): title, tz_offset_hours (finite number strictly between -24 and 24, fractions
allowed; a fixed offset, no daylight saving, so edit it when the zone changes), tz_label,
next_update_minute (0 to 59, a UTC minute: the next update is that minute of the next UTC hour),
notes (file of `- ` bullets), queue (file of `- ` bullets, a
`[urgent] ` prefix marks the urgent ones), items (JSON {"rows": [...]}, rows with status
"needs you" are listed), projects (JSON {"rows": [...]}), activity (list of log files),
activity_lines (lines taken from the end of each file that match the line pattern), denylist
(each line is matched with `grep -aEio -- PATTERN` in the C locale, and also in the first UTF-8 locale
of C.UTF-8, en_US.UTF-8, en_GB.UTF-8 under which grep folds case beyond ASCII, if there is one, the
matches of the two unioned; what grep calls a match is what is found; blank lines and `#`
comment lines and a `#class=...` suffix are ignored, and a leading UTF-8 byte-order mark is ignored),
containment_dir (every .md or .markdown file, any case, under it, symlinked directories followed,
adds its `deny TERM` lines: exactly `deny`, one space, a term, with white space around the line
allowed. Any other line is refused as a near miss when it holds the word deny (any letter case, no
letter right after it) and only markup comes before the word: white space, punctuation, symbols,
digits, marks, invisible characters other than a byte-order mark, and task boxes `[ ]` or `[x]`.
So `- deny x`, `- [ ] deny x`, `# deny x`, `<!-- deny x -->`, `| deny | x |`, `[deny] x`, `_deny_ x`,
`~~deny~~ x`, `deny: x`, `1. deny x`, `**deny** x`, `deny x #class=C`, a first word of another letter
case and a tab are all refused. LIMIT: a line with any other letter before the word is read as prose
and skipped without a word (`not a deny line`, `<li>deny x`, `| client | deny | x |`), and so is a
line with a byte-order mark before it anywhere but the start of the file. The files must be UTF-8, as
the denylist, and a leading byte-order mark is ignored. The near-miss refusal names the file by its
path under containment_dir and the line number; the path is withheld, and the file's number given,
when a denylist line matches it (as it is, or with each run of characters that are not letters or
digits read as one space), when it holds a containment term, or when it holds the text that follows
deny on any near-miss line (those last two compare letters and digits only, ignoring case; a term
without any is compared as it is). Files are numbered from 1 in reading order: a directory's files by
name, then its subdirectories by name), outputs (list of files; none may be
an input, lie inside containment_dir, or repeat another output, compared by file identity: hard
links, symlinks and case variants count).
A source file that does not exist renders as "None."; one that exists but cannot be read, or an
items or projects file that is not the expected JSON, is refused.

The key "api" replaces items and projects: the needs and projects rows come from the crewkit-app owner
API (docs/clients.md of crewkit-app, "Read clients" and "Mapping for the status brief"). It is a closed
object: "url" (an http:// or https:// base: the scheme exactly lowercase; no user info, query or fragment; a host that is a name of letters, digits, . _ - or an IPv6 address in brackets, with an optional :port of 1 to 65535; plain http:// only when the lowercased host is exactly 127.0.0.1, [::1] or localhost, https:// to any other host), "token_file" (an absolute path to the plaintext
bearer token: your own regular file, not a symlink, mode exactly 0600; the token never reaches the page, stdout
or stderr) and optionally "walled" (a list of client codenames the server holds at the counts level: their
blocked count is shown as "unknown", never 0). "api" together with "items" or "projects" is refused, and
so is any wrong shape of it, with exit 2, one line naming api, nothing written and no request made; items
and projects are required only when "api" is absent. The reads are libexec/ck/owner-api.py, loaded by
path (it holds the one validator): GET /api/v1/meta, then /api/v1/home, then, only when /home.needs holds
exactly 50 rows, /api/v1/needs-owner?limit=50 pages followed by cursor (at most 3 pages, the first
included), the bearer token only, no cookie, no If-None-Match, redirects never followed, proxies ignored,
5 s a request, 64 KiB a body, the exact v1 schemas. The needs rows are the needs items of /home (or, when
capped, of the needs-owner pages only), one per id, first seen first, in the API's order; the projects
rows are one per client of /home.counts. Every API string runs through the same redaction, HTML escaping
and final pass as a file-sourced one. Where clients.md is silent: stale sources of /meta are one trailing
line of the needs section, <li>stale sources: A, B</li>, in /meta order; "more not shown" is one line
after the rows when the API still has more than the 3 pages read; any failure of any request or body
(a control byte in any string included) is one state, the needs section the single line "status
unavailable" and the projects section empty, with the page still written and the exit 0 (no body text
anywhere). There is no cache: nothing of an earlier run is kept or reused, and no file is written
besides the outputs.

Every rendered string is redacted against the denylist and the containment terms first and
HTML-escaped second. The strings that will be rendered are joined one per line (a string that holds
a newline is split into its lines) and every denylist line is run through grep over them; the strings
are exactly the ones rendered (a stripped `[urgent] ` item is fed stripped and unstripped, the zone
label is fed alone and inside the header). A string that holds a NUL or a \x01 is refused, naming its
key. grep -o skips matches that overlap an earlier one, so grep runs in rounds, one call per round
over everything: the first character of every match found is masked with \x01 in a scratch copy, and
for every position t strictly inside a known match (start s, end e, s < t < e, at every occurrence of
every known match string, in any letter case) the suffix of the line from t is fed as a line of its
own, so a match that starts at t is reported at position 0 of that suffix; this repeats until a round
adds no new match or position (at most 40 rounds; more is refused naming `denylist`). So every match
that starts inside an earlier one is found too, even one that crosses the start of a third, and
a pattern that can match from every position (`.*term.*`) needs a few rounds, not one per character.
LIMIT: a fed suffix loses the text before it. A match that starts inside another match and begins
with a left-context assertion (\b, \B, \>) can be missed, because the assertion fails at the start of
the suffix (the masked copy has the same gap), and what it would have matched can stay on the page.
Conversely a start anchor, \<, \b or \B at the start of a fed suffix can match there when it did not
in the line, which can over-redact (accepted). Every substring that grep matched, and every containment
term, is then redacted at every occurrence, case-insensitively, in every rendered string: so a term
that grep matched in one field is also hidden where it stands alone in another (over-redaction is
possible and accepted; hiding too little is the failure). Redaction is one pass: the spans of every
term are collected on the original string, overlapping or adjacent spans are merged, and each merged
span becomes one `[redacted]`. Final pass: once the page is fully rendered, both lists are checked
over what came from input data: (1) each input-derived string after redaction, as plain text and as
written (HTML-escaped, or JSON-escaped in the script copy): the HTML title, the heading and header,
every list item and cell, the status class attribute value (built after redaction), every string
value of the JSON copy and the time in the stale script; and (2) the visible text of the elements
that hold input data, joined in page order, once with nothing and once with one space at every tag
and between elements, white space runs read as one space. Every denylist pattern is run over these
with grep -aEiq (C and the UTF-8 locale). Every containment term is searched for in the same strings
and readings as literal text, not through grep, with both sides case-folded (Python casefold, so the
locale does not matter). Any match refuses, naming the denylist line number, or the containment
file's number and the line number, never a file name or a term, and nothing is written. A match in a
string that holds the `[redacted]` marker counts too.
LIMIT, for both lists: the tool's fixed markup, which holds no input data, is not checked: tags, attribute names and
fixed attribute values, style, script code, JSON keys, section headings, `None.` and the stale
warning text after the header. A pattern that matches only there does not refuse, and neither does a
match that needs fixed text together with input data, except where the fixed text is in a checked
string or element (the header's wording, the `st s-` class prefix, the dot between a needs-you
project and its ask). The joined text leaves out the fixed text between elements, so data on both
sides of a section heading reads as adjacent (over-refusal is possible and accepted). It follows
page order only, in those two readings and no mix of them: no other pairing or order of strings is
tried, and the HTML title, attribute values and script copy are checked one string at a time.
Everything is loaded and rendered before anything is written; each
output is then written through a temp file in its own directory and renamed. On any refusal the tool
prints `status-brief: <message naming the key>` to stderr (never file or pattern contents; a bad
denylist pattern is named by its line number, and a containment file's path is printed only by the
near-miss refusal, under the rule above), writes nothing, leaves existing outputs alone, and
exits 2; so does an unexpected error (`status-brief: internal error`). A clean run exits 0.
grep is found on PATH at the start; grep missing or not executable, a call that runs longer than 20
seconds, an exit 2 (a pattern grep cannot compile) and any exit other than 0 or 1 are all refusals.
With two or more outputs the renames run one after another, so if a later rename fails an earlier
output may already be replaced (best effort; outputs are written last, after the full render).
"""
import datetime as dt
import html
import importlib.util
import json
import math
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unicodedata

DAYS = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
ACTIVITY_LINE = re.compile(r"^(info|done|blocked|[a-z]+-\d+@)")
GREP_TIMEOUT = 20
UTF8_LOCALES = ("C.UTF-8", "en_US.UTF-8", "en_GB.UTF-8")
FILLER = "\x01"
MAX_ROUNDS = 40
BOM = "﻿"


class Refusal(Exception):
    pass


OWNER_API = os.path.join(os.path.dirname(os.path.dirname(os.path.realpath(__file__))), "libexec", "ck", "owner-api.py")
API_KEYS = ("url", "token_file", "walled")


def owner_api():
    """The shared owner API reader (libexec/ck/owner-api.py, which holds the one validator), loaded by path;
    no bytecode file is written."""
    sys.dont_write_bytecode = True
    try:
        spec = importlib.util.spec_from_file_location("owner_api", OWNER_API)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
    except Exception:
        raise Refusal("config key api needs libexec/ck/owner-api.py, which cannot be loaded")
    return mod


def read_api_token(path, oa):
    """The token in PATH, which must be a regular file (not a symlink) of mode exactly 0600, owned by the user
    who runs the tool (as `crewkit status` asks of owner_api.token_file)."""
    if not os.path.isabs(path):
        raise Refusal("config key api.token_file must be an absolute path")
    try:
        # non-blocking, so a named pipe opens at once and is refused below instead of waiting for a writer
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | getattr(os, "O_NOCTTY", 0))
    except (OSError, ValueError):
        raise Refusal("config key api.token_file is missing, a symlink or not readable")
    try:
        st = os.fstat(fd)
        # checked on the open descriptor before it is read as a file: a directory opens, then fails to read
        if not stat.S_ISREG(st.st_mode) or stat.S_IMODE(st.st_mode) != 0o600:
            raise Refusal("config key api.token_file must be a regular file of mode 0600")
        if st.st_uid != os.geteuid():
            raise Refusal("config key api.token_file belongs to another user: make it yours")
        raw = os.read(fd, 4097)
    finally:
        os.close(fd)
    try:
        return oa.parse_token(raw)
    except Exception:
        raise Refusal("config key api.token_file does not hold a token")


def load_api(api):
    """The api config object checked (a Refusal naming api otherwise): the reader module, the base, the token,
    the token file and the walled codenames."""
    if not isinstance(api, dict):
        raise Refusal("config key api must be an object")
    if not {"url", "token_file"} <= set(api) or set(api) - set(API_KEYS):
        raise Refusal("config key api must hold url and token_file, and walled only besides")
    check_text(api, "config key api")
    oa = owner_api()
    try:
        if not isinstance(api["url"], str):
            raise ValueError
        base = oa.read_base(api["url"])
    except Exception:
        raise Refusal("config key api.url must be an http:// or https:// URL (lowercase scheme, a host name or bracketed IPv6 address with an optional port 1-65535, no user info, query, fragment or %, and http:// only to 127.0.0.1, [::1] or localhost)")
    walled = api.get("walled", [])
    if not isinstance(walled, list) or not all(isinstance(w, str) and oa.CODENAME.fullmatch(w) for w in walled):
        raise Refusal("config key api.walled must be a list of codenames")
    path = api["token_file"]
    if not isinstance(path, str) or not os.path.isabs(path):
        raise Refusal("config key api.token_file must be an absolute path")
    return {"oa": oa, "base": base, "token": read_api_token(path, oa), "token_file": path, "walled": walled}


def map_api(got, walled):
    """(needs, projects) rows from the validated bodies GOT of oa.bodies, as clients.md maps them."""
    home = got["home"]
    source = [i for page in got["pages"] for i in page["items"]] if got["pages"] else home["needs"]
    needs, seen = [], set()
    for i in source:
        if i["id"] in seen:
            continue
        seen.add(i["id"])
        needs.append({"item": i["id"], "project": "unattributed" if i["project"] is None else i["project"],
                      "ask": "untitled" if i["title"] is None else i["title"], "how": i["url"] or ""})
    blocked = {row["client"]: row["items"] for row in home["blocked"]}
    projects = []
    for row in home["counts"]:
        name, n = row["client"], row["open"]
        shown = "unknown" if name in walled else str(blocked.get(name, 0))
        projects.append({"project": name, "status": "needs you" if n > 0 else "moving",
                         "now": "%d open, %s blocked" % (n, shown)})
    return needs, projects


def from_api(api):
    """(needs, projects, extra) read from the API now, no cache. extra holds more (the API has more than the
    pages read) and stale (the stale sources line, or ""); any failure at all is {"unavailable": True} and no rows."""
    try:
        got = api["oa"].bodies(api["base"], api["token"])
        needs, projects = map_api(got, api["walled"])
        stale = "stale sources: " + ", ".join(got["stale"]) if got["stale"] else ""
        check_text([needs, projects, stale], "api")
    except Exception:
        return [], [], {"unavailable": True}
    return needs, projects, {"more": got["more"], "stale": stale}


def is_num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def is_int(v):
    return isinstance(v, int) and not isinstance(v, bool)


def check_text(obj, what):
    """Refuse any string inside OBJ that cannot be encoded as UTF-8 (a lone surrogate)."""
    stack = [obj]
    while stack:
        v = stack.pop()
        if isinstance(v, str):
            try:
                v.encode("utf-8")
            except UnicodeEncodeError:
                raise Refusal("%s holds text that is not valid UTF-8" % what)
        elif isinstance(v, list):
            stack.extend(v)
        elif isinstance(v, dict):
            stack.extend(v.keys())
            stack.extend(v.values())


def strict_float(s):
    v = float(s)
    if not math.isfinite(v):
        raise ValueError("number out of range")
    return v


def reject_constant(name):
    raise ValueError("NaN and Infinity are not allowed")


def load_config(path):
    try:
        with open(path, encoding="utf-8") as f:
            cfg = json.load(f)
    except (OSError, ValueError):
        raise Refusal("config is missing, unreadable or not JSON")
    if not isinstance(cfg, dict):
        raise Refusal("config is not a JSON object")
    if "api" in cfg:
        cfg["api"] = load_api(cfg["api"])
        for key in ("items", "projects"):
            if key in cfg:
                raise Refusal("config key api cannot be combined with %s" % key)
    kinds = [
        ("title", lambda v: isinstance(v, str), "a string"),
        ("tz_offset_hours", is_num, "a number"),
        ("tz_label", lambda v: isinstance(v, str), "a string"),
        ("next_update_minute", is_int, "an integer"),
        ("notes", lambda v: isinstance(v, str), "a string"),
        ("queue", lambda v: isinstance(v, str), "a string"),
        ("items", lambda v: isinstance(v, str), "a string"),
        ("projects", lambda v: isinstance(v, str), "a string"),
        ("activity", lambda v: isinstance(v, list) and all(isinstance(x, str) for x in v), "a list of strings"),
        ("activity_lines", lambda v: is_int(v) and v >= 0, "a non-negative integer"),
        ("denylist", lambda v: isinstance(v, str), "a string"),
        ("containment_dir", lambda v: isinstance(v, str), "a string"),
        ("outputs", lambda v: isinstance(v, list) and v and all(isinstance(x, str) for x in v),
         "a non-empty list of strings"),
    ]
    for key, ok, what in kinds:
        if key in ("items", "projects") and "api" in cfg:
            continue
        if key not in cfg:
            raise Refusal("config key %s is missing" % key)
        if not ok(cfg[key]):
            raise Refusal("config key %s must be %s" % (key, what))
        check_text(cfg[key], "config key %s" % key)
    if not -24 < cfg["tz_offset_hours"] < 24:  # false for NaN and the infinities too
        raise Refusal("config key tz_offset_hours must be a finite number between -24 and 24")
    try:
        dt.timezone(dt.timedelta(hours=cfg["tz_offset_hours"]))
    except (ValueError, OverflowError):
        raise Refusal("config key tz_offset_hours is not a usable UTC offset")
    if not 0 <= cfg["next_update_minute"] <= 59:
        raise Refusal("config key next_update_minute must be 0 to 59")
    return cfg


def read_text(path, key, optional, strict=False):
    """Text of PATH; None when it does not exist and is optional; STRICT refuses non-UTF-8 bytes."""
    try:
        with open(path, encoding="utf-8", errors="strict" if strict else "replace") as f:
            return f.read()
    except FileNotFoundError:
        if optional:
            return None
        raise Refusal("%s is missing" % key)
    except UnicodeDecodeError:
        raise Refusal("%s is not valid UTF-8" % key)
    except OSError:
        raise Refusal("%s cannot be read" % key)


def find_grep():
    """The grep on PATH, or a Refusal."""
    path = shutil.which("grep")
    if path is None:
        raise Refusal("grep was not found on PATH or is not executable")
    return path


def near_miss(line):
    """What follows the word deny (no letter right after it) when only markup comes before it on LINE:
    white space, punctuation, symbols, digits, marks, invisible characters other than a byte-order
    mark, and Markdown task boxes. None for any other line."""
    m = re.search(r"deny(?![^\W\d_])", line, re.I)
    if m is None:
        return None
    before = re.sub(r"\[[ xX]\]", " ", line[:m.start()])
    if all(c != BOM and (c.isspace() or unicodedata.category(c)[0] in "PSNMC") for c in before):
        return line[m.end():]
    return None


def squash(s):
    """The letters and digits of S, case-folded."""
    return re.sub(r"[\W_]+", "", s.casefold())


def name_is_safe(name, denies, terms, attempts):
    """Whether the containment file name NAME can be printed: no denylist line matches it (as it is, or
    with each run of other characters read as one space), it holds no containment term, and it does not
    hold what a near-miss line (ATTEMPTS, the text after its deny) tried to deny. The last two compare
    letters and digits only; a term without any is compared as it is."""
    flat = squash(name)
    for term in terms:
        want = squash(term)
        if (want in flat) if want else (term.casefold() in name.casefold()):
            return False
    if any(want and want in flat for want in map(squash, attempts)):
        return False
    name_data = (name + "\n" + re.sub(r"[\W_]+", " ", name) + "\n").encode("utf-8", "surrogateescape")
    grep = find_grep()
    return not any(run_grep(grep, n, pat, "-aEiq", name_data, loc).returncode == 0
                   for loc in find_locales(grep) for n, pat in denies)


def load_patterns(base, cfg):
    """(denies, terms, inputs): denylist (line number, pattern) pairs, containment literal terms, each
    mapped to the (file number, line number) it was first read at, and the real paths read under
    containment_dir. Files are numbered from 1 in reading order."""
    denies = []
    text = read_text(os.path.join(base, cfg["denylist"]), "denylist", False, True)
    if text.startswith(BOM):
        text = text[1:]
    # split on \n only, as scrub.sh reads the file, so a line number means the same in both tools
    for n, line in enumerate(text.split("\n"), 1):
        line = re.sub(r"\s#class=\S+$", "", line.rstrip()).strip()
        if not line or line.startswith("#"):
            continue
        denies.append((n, line))
    if not denies:
        raise Refusal("denylist holds no patterns")

    def walk_error(exc):
        raise exc

    root = os.path.join(base, cfg["containment_dir"])
    if not os.path.isdir(root):
        raise Refusal("containment_dir is missing or not a directory")
    terms = {}
    near = []  # (file number, line number, file name, text after deny) of each near-miss line
    number = 0
    inputs = set()
    seen = {os.path.realpath(root)}
    try:
        for d, dirs, files in os.walk(root, onerror=walk_error, followlinks=True):
            keep = []
            for sub in sorted(dirs):
                real = os.path.realpath(os.path.join(d, sub))
                if real not in seen:
                    seen.add(real)
                    keep.append(sub)
            dirs[:] = keep
            for name in sorted(files):
                if not name.lower().endswith((".md", ".markdown")):
                    continue
                inputs.add(os.path.realpath(os.path.join(d, name)))
                number += 1
                with open(os.path.join(d, name), encoding="utf-8") as f:
                    content = f.read()
                if content.startswith(BOM):
                    content = content[1:]
                for at, line in enumerate(content.splitlines(), 1):
                    line = line.strip()
                    m = re.fullmatch(r"deny (\S.*)", line)
                    if m and not re.search(r"\s#class=\S*$", line):
                        terms.setdefault(m.group(1), (number, at))
                        continue
                    attempt = near_miss(line)
                    if attempt is not None:
                        near.append((number, at, os.path.relpath(os.path.join(d, name), root), attempt))
    except UnicodeDecodeError:
        raise Refusal("containment_dir holds a file that is not valid UTF-8")
    except OSError:
        raise Refusal("containment_dir cannot be read")
    if near:  # refused only now: a term read after the line may be in the name of its file
        number, at, name, _attempt = near[0]
        if name_is_safe(name, denies, terms, [a for _number, _at, _name, a in near]):
            shown = "file %s" % name
        else:
            shown = "file number %d (name withheld)" % number
        raise Refusal("containment_dir %s line %d looks like a deny line but is not one" % (shown, at))
    return denies, terms, inputs | seen


def grep_env(loc):
    """The environment for grep: the caller's, in locale LOC, without the variables that change what
    grep matches or prints (GREP_OPTIONS, GREP_COLOR, GREP_COLORS)."""
    env = {k: v for k, v in os.environ.items() if k not in ("GREP_OPTIONS", "GREP_COLOR", "GREP_COLORS")}
    env["LC_ALL"] = loc
    return env


def run_grep(grep, n, pat, flags, data, loc):
    """Run grep with FLAGS and PATTERN (denylist line N) over DATA in locale LOC; the finished process."""
    env = grep_env(loc)
    try:
        r = subprocess.run([grep, flags, "--", pat], input=data, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, env=env, timeout=GREP_TIMEOUT)
    except subprocess.TimeoutExpired:
        raise Refusal("denylist line %d ran too long in grep" % n)
    except (OSError, ValueError):
        raise Refusal("grep cannot be run on denylist line %d" % n)
    if r.returncode == 2:
        raise Refusal("denylist line %d is not a valid regular expression" % n)
    if r.returncode not in (0, 1):
        raise Refusal("grep failed with an unexpected exit status")
    return r


def find_locales(grep):
    """The locales grep runs in: C, and the first UTF-8 locale that really folds case (when one loads)."""
    found = ["C"]
    probe = "É".encode("utf-8")
    for loc in UTF8_LOCALES:
        try:
            r = subprocess.run([grep, "-aEiq", "--", probe], input="é\n".encode("utf-8"),
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               env=grep_env(loc), timeout=GREP_TIMEOUT)
        except (subprocess.TimeoutExpired, OSError, ValueError):
            continue
        if r.returncode == 0:
            found.append(loc)
            break
    return found


def mask_firsts(line, matches):
    """LINE with the first character of every occurrence of every string in MATCHES replaced by FILLER."""
    chars = list(line)
    for m in matches:
        i = line.find(m)
        while i != -1:
            chars[i] = FILLER
            i = line.find(m, i + 1)
    return "".join(chars)


def inside_of(line, matches):
    """Every position t in LINE that lies strictly inside an occurrence (start s, end e, s < t < e) of
    one of MATCHES, in any letter case (overlapping occurrences included)."""
    at = set()
    for m in matches:
        p = re.compile(re.escape(m), re.I)
        i = 0
        while True:
            hit = p.search(line, i)
            if hit is None:
                break
            at.update(range(hit.start() + 1, hit.end()))
            i = hit.start() + 1
    return at


def grep_matches(grep, denies, lines, locales):
    """Every substring grep -aEio finds for a denylist line in LINES (in each of LOCALES, unioned).
    grep -o does not report overlapping matches, so each round (one grep call over everything):
    the first character of each match found so far is masked in a scratch copy of every line, and
    for every position t strictly inside a known match (start s, end e, s < t < e) the suffix of the
    line from t is fed as a line of its own, so a match that starts inside an earlier one is found
    at position 0 of its suffix. Rounds repeat until one adds nothing new."""
    found = set()
    for n, pat in denies:
        for loc in locales:
            scratch = list(lines)
            seen = set()  # (line index, position) pairs whose suffix has been fed
            pending = set()
            known = set()
            for _round in range(MAX_ROUNDS):
                rest = [lines[i][t:] for i, t in sorted(pending)]
                data = ("\n".join(scratch + rest) + "\n").encode("utf-8")
                r = run_grep(grep, n, pat, "-aEio", data, loc)
                # a match may end inside a multibyte character in the C locale; the bytes that do not
                # decode are dropped, so the rest of the match is still hidden everywhere it occurs
                got = {raw.decode("utf-8", errors="ignore") for raw in r.stdout.split(b"\n")}
                got = {m for m in got if m and FILLER not in m}
                known |= got
                masked = [mask_firsts(s, got) for s in scratch]
                pending = {(i, t) for i, line in enumerate(lines) for t in inside_of(line, known)} - seen
                seen |= pending
                if masked == scratch and not pending:
                    break
                scratch = masked
            else:
                raise Refusal("denylist: too many overlapping matches")
            found |= known
    return found


def visible_text(elements):
    """The visible text of ELEMENTS (the markup of each element that holds input data) joined in page
    order, read twice: with nothing, and with one space, at every tag and between elements. White space
    runs, line breaks included, read as one space, as a browser shows them."""
    readings = []
    for gap in ("", " "):
        text = gap.join(html.unescape(re.sub(r"(?:<[^>]*>)+", gap, e)) for e in elements)
        readings.append(re.sub(r"[ \t\r\n\f]+", " ", text).strip())
    return readings


def final_pass(grep, denies, strings, elements, locales, terms):
    """Refuse when any denylist pattern or containment term matches one of STRINGS (what render took
    from input data) or the joined visible text of ELEMENTS, naming line (and file) numbers only."""
    readings = visible_text(elements)
    each = "".join(s + "\n" for s in strings).encode("utf-8")
    joined = "".join(t + "\n" for t in readings).encode("utf-8")
    folded = [t.casefold() for t in strings + readings]
    for term, where in terms.items():
        want = term.casefold()
        if any(want in text for text in folded):
            raise Refusal("containment_dir file %d line %d matches the rendered input data" % where)
    for n, pat in denies:
        for loc in locales:
            for data in (each, joined):
                if run_grep(grep, n, pat, "-aEiq", data, loc).returncode == 0:
                    raise Refusal("denylist line %d matches the rendered input data" % n)


def encode_json(value):
    """VALUE as JSON for a script element: entities are not decoded there, so <, > and & are written
    as JSON \\u escapes."""
    text = json.dumps(value)
    for ch in "<>&":
        text = text.replace(ch, "\\u%04x" % ord(ch))
    return text


def string_values(value):
    """Every string value inside VALUE (dicts and lists, any depth), in order; keys are not values."""
    if isinstance(value, str):
        return [value]
    items = value.values() if isinstance(value, dict) else value
    return [s for item in items for s in string_values(item)]


def bullets(base, key, cfg):
    text = read_text(os.path.join(base, cfg[key]), key, True)
    if text is None:
        return []
    return [l[2:].strip() for l in text.splitlines() if l.startswith("- ")]


def rows(base, key, cfg):
    text = read_text(os.path.join(base, cfg[key]), key, True)
    if text is None:
        return []
    try:
        data = json.loads(text, parse_constant=reject_constant, parse_float=strict_float)
    except (ValueError, RecursionError):
        raise Refusal("%s is not valid JSON" % key)
    got = data.get("rows") if isinstance(data, dict) else None
    if not isinstance(got, list) or not all(isinstance(r, dict) for r in got):
        raise Refusal("%s must hold a rows list of objects" % key)
    check_text(got, key)
    return got


def activity(base, cfg):
    out = []
    for name in cfg["activity"]:
        text = read_text(os.path.join(base, name), "activity", True)
        if text is None:
            continue
        lines = [l for l in text.splitlines() if ACTIVITY_LINE.match(l)]
        n = cfg["activity_lines"]
        out.extend(lines[-n:] if n else [])
    return out


def parse_now(arg):
    if arg is None:
        return dt.datetime.now(dt.timezone.utc)
    try:
        now = dt.datetime.fromisoformat(arg.replace("Z", "+00:00"))
    except ValueError:
        raise Refusal("NOW_ISO_UTC is not an ISO time")
    try:
        if now.tzinfo is None:
            now = now.replace(tzinfo=dt.timezone.utc)
        return now.astimezone(dt.timezone.utc)
    except (OverflowError, ValueError):
        raise Refusal("NOW_ISO_UTC is outside the supported date range")


def clock(t):
    h = t.hour % 12 or 12
    return "%d:%02d %s" % (h, t.minute, "AM" if t.hour < 12 else "PM")


def render(cfg, base, now, denies, terms, grep, locales):
    try:
        zone = dt.timezone(dt.timedelta(hours=cfg["tz_offset_hours"]))
        nxt = (now.replace(minute=0, second=0, microsecond=0) + dt.timedelta(hours=1)).replace(
            minute=cfg["next_update_minute"])
        loc, nloc = now.astimezone(zone), nxt.astimezone(zone)
    except (OverflowError, ValueError):
        raise Refusal("NOW_ISO_UTC is outside the supported date range")
    label = cfg["tz_label"]
    header = "Updated %s %s %d %s %s (%s) · next update by %s %s (%s)" % (
        DAYS[loc.weekday()], MONTHS[loc.month - 1], loc.day, clock(loc), label, now.strftime("%H:%MZ"),
        clock(nloc), label, nxt.strftime("%H:%MZ"))

    notes = bullets(base, "notes", cfg)
    queue = bullets(base, "queue", cfg)
    if "api" in cfg:
        needs, projects, extra = from_api(cfg["api"])
    else:
        items = rows(base, "items", cfg)
        projects = rows(base, "projects", cfg)
        needs = [i for i in items if i.get("status") == "needs you"]
        extra = {}
    acts = activity(base, cfg)

    tag = "[urgent] "
    urgent = [q[len(tag):] for q in queue if q.startswith(tag)]
    rest = [q for q in queue if not q.startswith(tag)]

    # every string that is rendered (and the unstripped form of any that is rendered stripped), with the
    # key it came from, for grep and the NUL check
    strings = [("title", cfg["title"]), ("tz_label", header), ("tz_label", label)]
    strings += [("notes", x) for x in notes]
    strings += [("queue", x) for x in queue]  # the unstripped form, as read; urgent ones also stripped:
    strings += [("queue", x) for x in urgent]
    for i in needs:
        strings += [("item", str(i.get("item", ""))), ("project", str(i.get("project", ""))),
                    ("ask" if i.get("ask") else "next", str(i.get("ask") or i.get("next") or "")),
                    ("how", str(i.get("how") or ""))]
    for p in projects:
        strings += [("project", str(p.get("project", ""))), ("status", str(p.get("status", ""))),
                    ("now", str(p.get("now", "")))]
    if extra.get("stale"):
        strings.append(("stale", extra["stale"]))
    strings += [("activity", x) for x in acts]
    # the text after the log prefix (`info `, `done `, `id@ `) too, so a start anchor can match it
    strings += [("activity", x.split(None, 1)[1]) for x in acts if len(x.split(None, 1)) == 2]
    lines = []
    for key, s in strings:
        if "\0" in s:
            raise Refusal("%s holds a NUL character" % key)
        if FILLER in s:
            raise Refusal("%s holds a control character" % key)
        lines.extend(s.split("\n"))
    # longest first; the spans below are merged, so the order only keeps the pass predictable
    hide = sorted(grep_matches(grep, denies, lines, locales) | set(terms), key=lambda t: (-len(t), t))
    regexes = [re.compile(re.escape(t), re.I) for t in hide if t]

    def rd(s):
        s = str(s)
        spans = []
        for p in regexes:
            i = 0
            while True:
                m = p.search(s, i)
                if m is None:
                    break
                spans.append((m.start(), m.end()))
                i = m.start() + 1
        spans.sort()
        merged = []
        for a, b in spans:
            if merged and a <= merged[-1][1]:
                merged[-1][1] = max(merged[-1][1], b)
            else:
                merged.append([a, b])
        out, at = [], 0
        for a, b in merged:
            out.append(s[at:a])
            out.append("[redacted]")
            at = b
        out.append(s[at:])
        return "".join(out)

    # what the final pass reads, filled by the helpers that put input data into the page: input data
    # enters the template only through keep() (esc() calls it), and visible data only inside element()
    checked = []  # each input-derived string, as plain text and as written
    elements = []  # the markup of each element whose visible text holds input data, in page order

    def keep(plain, written):
        checked.extend((plain, written))
        return written

    def esc(s):
        plain = rd(s)
        return keep(plain, html.escape(plain, quote=True))

    def element(markup):
        elements.append(markup)
        return markup

    def li(xs):
        return "".join(element("<li>%s</li>" % esc(x)) for x in xs) or "<li class=none>None.</li>"

    def need_li(i):
        ask = i.get("ask") or i.get("next") or ""
        how = i.get("how") or ""
        return element("<li><b>%s</b> · %s%s</li>" % (
            esc(i.get("project", "")), esc(ask), "<code>%s</code>" % esc(how) if how else ""))

    def proj_tr(p):
        cls = "st s-" + re.sub(r"[^a-z0-9]+", "-", rd(p.get("status", "")).lower())
        return element("<tr><td>%s</td><td class='%s'>%s</td><td>%s</td></tr>" % (
            esc(p.get("project", "")), keep(cls, html.escape(cls, quote=True)),
            esc(p.get("status", "")), esc(p.get("now", ""))))

    data = {
        "updated_utc": now.strftime("%Y-%m-%dT%H:%MZ"),
        "next_update_by_utc": nxt.strftime("%Y-%m-%dT%H:%MZ"),
        "since_last": [rd(x) for x in notes],
        "urgent": [rd(x) for x in urgent],
        "waiting_on_owner": [rd(x) for x in rest],
        "needs_you": [{"id": rd(i.get("item", "")), "project": rd(i.get("project", "")),
                       "ask": rd(i.get("ask") or i.get("next") or ""), "how": rd(i.get("how") or "")}
                      for i in needs],
        "projects": [{"p": rd(p.get("project", "")), "status": rd(p.get("status", "")),
                      "now": rd(p.get("now", ""))} for p in projects],
    }
    for value in string_values(data):
        keep(value, encode_json(value)[1:-1])
    stale_after = nxt.strftime("%Y-%m-%dT%H:%M:00Z")

    title = esc(cfg["title"])
    # filled in page order, which is the order element() records the visible text in
    parts = {"title": title}
    element(title)  # the heading; the same string in the HTML title is in `checked`
    parts["header"] = element(esc(header))
    parts["notes"] = li(notes)
    parts["urgent"] = li(urgent)
    parts["rest"] = li(rest)
    if extra.get("unavailable"):
        parts["needs"] = "<li>status unavailable</li>"
    else:
        parts["needs"] = "".join(need_li(i) for i in needs) or "<li class=none>None.</li>"
        if extra.get("more"):
            parts["needs"] += "<li>more not shown</li>"
        if extra.get("stale"):
            parts["needs"] += li([extra["stale"]])
    parts["proj"] = ("<table>%s</table>" % "".join(proj_tr(p) for p in projects)
                     if projects else "<ul><li class=none>None.</li></ul>")
    parts["acts"] = li(acts)
    parts["blob"] = encode_json(data)
    parts["nxt"] = keep(stale_after, stale_after)
    page = """<!doctype html>
<meta charset="utf-8">
<title>%(title)s</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
:root { --bg:#f6f7f8; --fg:#15191d; --muted:#5d6670; --line:#d8dde2; --warn:#9a4f00; --ok:#1f6b3a; --panel:#ffffff;
  --mono: ui-monospace, "SF Mono", Menlo, monospace; --sans: -apple-system, "Segoe UI", system-ui, sans-serif; }
@media (prefers-color-scheme: dark) { :root { --bg:#111417; --fg:#e7eaed; --muted:#9aa4ae; --line:#2a3137; --warn:#f0a050; --ok:#6fd08f; --panel:#181c20; color-scheme: dark; } }
body { background:var(--bg); color:var(--fg); font:14px/1.45 var(--sans); }
.w { max-width: 860px; margin: 0 auto; padding: 18px 16px 40px; display: grid; gap: 14px; }
h1 { font-size: 20px; margin: 0; }
.meta { font-family: var(--mono); font-size: 12px; color: var(--muted); }
h2 { font-size: 13px; text-transform: uppercase; letter-spacing: .06em; color: var(--muted); margin: 0 0 4px; }
section { background: var(--panel); border: 1px solid var(--line); border-radius: 8px; padding: 10px 14px; min-width: 0; }
section.urgent { border-color: var(--warn); }
ul { margin: 0; padding-left: 18px; display: grid; gap: 3px; }
li.none { list-style: none; margin-left: -18px; color: var(--muted); }
code { display: block; font: 12px var(--mono); background: var(--bg); border: 1px solid var(--line); border-radius: 4px; padding: 3px 6px; margin-top: 2px; overflow-x: auto; white-space: pre; }
table { width: 100%%; border-collapse: collapse; font-size: 13px; }
td { padding: 3px 6px; border-top: 1px solid var(--line); vertical-align: top; }
td.st { white-space: nowrap; }
.s-needs-you { color: var(--warn); } .s-moving { color: var(--ok); }
.scroll { overflow-x: auto; }
#stale { color: var(--warn); font-weight: 600; }
</style>
<div class="w">
<header><h1>%(title)s</h1>
<div class="meta">%(header)s · if it is past that, this page is stale <span id="stale"></span></div></header>
<section><h2>Since the last update (FYI, no action)</h2><ul>%(notes)s</ul></section>
<section class="urgent"><h2>Urgent: interrupt at the next good moment</h2><ul>%(urgent)s</ul></section>
<section><h2>Waiting on owner: no interruption needed</h2><ul>%(rest)s</ul></section>
<section><h2>Needs you, with the exact step</h2><ul>%(needs)s</ul></section>
<section><h2>Projects</h2><div class="scroll">%(proj)s</div></section>
<section><h2>Recent activity</h2><ul>%(acts)s</ul></section>
<script type="application/json" id="brief-data">%(blob)s</script>
<script>
try { if (Date.now() > Date.parse("%(nxt)s") + 5*60000) document.getElementById("stale").textContent = "· STALE"; } catch (e) {}
</script>
</div>
""" % parts
    return page, checked, elements


def write_all(paths, page):
    """Write PAGE to every path through same-directory temp files, renaming only when all exist."""
    temps = []
    try:
        for p in paths:
            fd, tmp = tempfile.mkstemp(prefix=".status-brief.", dir=os.path.dirname(p))
            temps.append((tmp, p))
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(page)
            os.chmod(tmp, 0o644)
        while temps:
            tmp, p = temps[0]
            os.replace(tmp, p)
            temps.pop(0)
    except OSError:
        raise Refusal("outputs cannot be written")
    finally:
        for tmp, _p in temps:
            try:
                os.unlink(tmp)
            except OSError:
                pass


def ident(path):
    """(device, inode) of PATH, symlinks followed; None when it cannot be statted."""
    try:
        st = os.stat(path)
    except OSError:
        return None
    return (st.st_dev, st.st_ino)


def fold(name):
    return unicodedata.normalize("NFC", name).casefold()


def output_ids(path):
    """Identities PATH may stand for: itself and every entry of its directory with a case-folded equal name."""
    parent = os.path.realpath(os.path.dirname(path))
    want = fold(os.path.basename(path))
    ids = {ident(path)}
    try:
        entries = os.listdir(parent)
    except OSError:
        entries = []
    for e in entries:
        if fold(e) == want:
            ids.add(ident(os.path.join(parent, e)))
    ids.discard(None)
    return ids, (ident(parent) or parent, want)


def check_outputs(base, cfg_path, cfg, tree, paths):
    """Refuse an output that is, or lies inside, an input (by file identity), or that repeats another output."""
    inputs = {os.path.realpath(cfg_path)}
    for key in ("denylist", "notes", "queue", "items", "projects"):
        if key in cfg:
            inputs.add(os.path.realpath(os.path.join(base, cfg[key])))
    if "api" in cfg:
        inputs.add(os.path.realpath(cfg["api"]["token_file"]))
    for name in cfg["activity"]:
        inputs.add(os.path.realpath(os.path.join(base, name)))
    input_ids = {ident(x) for x in inputs | set(tree)}
    input_ids.discard(None)
    seen, seen_ids, seen_keys = set(), set(), set()
    for p in paths:
        real = os.path.realpath(p)
        ids, key = output_ids(p)
        if real in seen or ids & seen_ids or key in seen_keys:
            raise Refusal("outputs names the same file twice")
        seen.add(real)
        seen_ids |= ids
        seen_keys.add(key)
        if real in inputs or any(real == t or real.startswith(t + os.sep) for t in tree) or ids & input_ids:
            raise Refusal("outputs entry is an input file or lies inside containment_dir")
        d = os.path.realpath(os.path.dirname(p))
        while True:
            if ident(d) in input_ids:
                raise Refusal("outputs entry is an input file or lies inside containment_dir")
            up = os.path.dirname(d)
            if up == d:
                break
            d = up


def main(argv):
    if len(argv) not in (2, 3):
        print("usage: status-brief.py CONFIG.json [NOW_ISO_UTC]", file=sys.stderr)
        return 2
    try:
        grep = find_grep()
        cfg_path = os.path.abspath(argv[1])
        base = os.path.dirname(cfg_path)
        cfg = load_config(cfg_path)
        now = parse_now(argv[2] if len(argv) == 3 else None)
        denies, terms, tree = load_patterns(base, cfg)
        paths = [os.path.join(base, o) for o in cfg["outputs"]]
        check_outputs(base, cfg_path, cfg, tree, paths)
        locales = find_locales(grep)
        page, checked, elements = render(cfg, base, now, denies, terms, grep, locales)
        final_pass(grep, denies, checked, elements, locales, terms)
        for p in paths:
            d = os.path.dirname(p)
            if not os.path.isdir(d) or not os.access(d, os.W_OK):
                raise Refusal("outputs directory is missing or not writable")
            if os.path.isdir(p):
                raise Refusal("outputs entry is a directory")
        write_all(paths, page)
    except Refusal as e:
        print("status-brief: %s" % e, file=sys.stderr)
        return 2
    except Exception:
        print("status-brief: internal error", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
