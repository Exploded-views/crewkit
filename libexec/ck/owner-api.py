#!/usr/bin/env python3
"""owner-api.py: read the crewkit-app owner API for `crewkit status` and print one compact JSON summary.

    python3 -I libexec/ck/owner-api.py URL TOKEN_FILE WALLED

URL is the API's base: exactly http:// or https:// (lowercase), then a host with an optional :port (1-65535)
and an optional path; a host that is a name of letters, digits, . _ - or an IPv6
address in brackets; no user info, query, fragment or %, only printable ASCII, and
http:// only to 127.0.0.1, [::1] or localhost; TOKEN_FILE holds the bearer token (the token is
never an argument); WALLED is a comma-separated list of codenames (may be empty) whose blocked count is
unknown. It does GET /api/v1/meta, then GET /api/v1/home (docs/clients.md of crewkit-app):
the bearer token only (no cookie, no If-None-Match), redirects never followed, proxies ignored, one 5 s
deadline per request, at most 64 KiB of body, the whole schema string of each body compared, closed field
sets at every depth, every non-null timestamp YYYY-MM-DDTHH:MM:SSZ.

Output on success (exit 0): {"needs", "oldest_waiting_since", "clients": [{"codename", "open", "blocked"}],
"stale_sources"}. On any failure: exit 1 with nothing on stdout or stderr. No part of a response body, and
no error text, is ever printed. Stdlib only.

tools/status-brief.py loads this file by path and calls bodies(): the same fetch and the same validators, plus
the needs-owner pages (schema crewkit.owner.needs/v1, followed by cursor, at most PAGE_BOUND pages, read only when
/home.needs holds exactly PAGE_LIMIT rows). bodies() returns the validated bodies, not a summary, and refuses any
string with a control byte (C0 or DEL) anywhere in a body. The command line above is unchanged.
"""
import http.client
import ipaddress
import json
import re
import signal
import sys
import urllib.parse

DEADLINE = 5
CAP = 65536
CODENAME = re.compile(r"[a-z0-9][a-z0-9._-]{0,31}")
SOURCE = re.compile(r"[a-z0-9][a-z0-9._/-]{0,63}")
STAMP = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")
TOKEN = re.compile(r"[\x21-\x7e]{1,4096}")
URL_CHARS = re.compile(r"[\x21-\x7e]+")
# host plus an optional :port of 1 to 5 digits; the host is a bracketed form (read_base then needs an IPv6
# address inside the brackets) or a name of letters, digits, ".", "_" and "-"
AUTHORITY = re.compile(r"(\[[^\]/]+\]|[A-Za-z0-9._-]*)(?::([0-9]{1,5}))?")
# plain http is for these hosts only; https may go to any host
LOOPBACK_HOSTS = ("127.0.0.1", "[::1]", "localhost")
CONTROL = re.compile(r"[\x00-\x1f\x7f]")
PAGE_LIMIT = 50
PAGE_BOUND = 3
KINDS = ("owner_ask", "gate", "land_ask", "review", "decision", "blocked", "info")
CLASSES = ("D", "G", "G+", None)
CLOSED_BY = ("owner", "default", "revoke", "merged", "superseded", "done", None)
CLOSED_BY_SOURCE = ("outbox", "github", None)
LANDED_KINDS = ("pr_merged", "done_line")


class Refused(Exception):
    """A body or an answer this reader does not accept. It carries no text."""


def refuse(*_):
    raise Refused


def alarm(*_):
    raise TimeoutError


def closed(value, keys):
    if type(value) is not dict or set(value) != set(keys):
        refuse()
    return value


def array(value):
    if type(value) is not list:
        refuse()
    return value


def text(value, null=False):
    if type(value) is str or (null and value is None):
        return value
    return refuse()


def one_of(value, allowed):
    if type(value) is str or value is None:
        if value in allowed:
            return value
    return refuse()


def flag(value):
    if type(value) is not bool:
        refuse()
    return value


def count(value):
    if type(value) is not int or value < 0:
        refuse()
    return value


def stamp(value, null=False):
    if value is None and null:
        return None
    if type(value) is not str or not STAMP.fullmatch(value):
        refuse()
    return value


def parse(body):
    try:
        return json.loads(body.decode("utf-8"), parse_constant=refuse)
    except (UnicodeError, ValueError):
        return refuse()


def fetch(base, route, token):
    scheme, host, port, prefix = base
    conn_class = http.client.HTTPSConnection if scheme == "https" else http.client.HTTPConnection
    signal.alarm(DEADLINE)
    try:
        conn = conn_class(host, port or (443 if scheme == "https" else 80), timeout=DEADLINE)
        try:
            conn.request("GET", prefix + route, headers={
                "Authorization": "Bearer " + token,
                "Accept": "application/json",
                "Accept-Encoding": "identity",
                "Connection": "close",
            })
            resp = conn.getresponse()
            if resp.status != 200:
                refuse()
            body = resp.read(CAP + 1)
        finally:
            conn.close()
    finally:
        signal.alarm(0)
    if len(body) > CAP:
        refuse()
    return parse(body)


def clean(value):
    """VALUE, refused when any string in it, a key included, holds a control byte (C0 or DEL), at any depth."""
    stack = [value]
    while stack:
        v = stack.pop()
        if type(v) is str:
            if CONTROL.search(v):
                refuse()
        elif type(v) is list:
            stack.extend(v)
        elif type(v) is dict:
            stack.extend(v.keys())
            stack.extend(v.values())
    return value


def fetch_clean(base, route, token):
    return clean(fetch(base, route, token))


def check_meta(meta):
    closed(meta, ("schema", "generated_at", "version", "accepted_majors", "clients", "sources"))
    if meta["schema"] != "crewkit.owner.meta/v1":
        refuse()
    stamp(meta["generated_at"])
    text(meta["version"])
    if "v1" not in [text(m) for m in array(meta["accepted_majors"])]:
        refuse()
    for name in array(meta["clients"]):
        text(name)
    stale = []
    for src in array(meta["sources"]):
        closed(src, ("source", "collected_at", "stale"))
        text(src["source"])
        stamp(src["collected_at"], null=True)
        if flag(src["stale"]):
            stale.append(src["source"])
    for name in stale:
        if not SOURCE.fullmatch(name):
            refuse()
    return stale


def check_item(item):
    closed(item, ("id", "client", "project", "kind", "class", "title", "url", "sources", "needs_owner",
                  "opened_at", "waiting_since", "due", "state", "closed_at", "closed_by", "closed_by_source"))
    text(item["id"])
    text(item["client"])
    text(item["project"], null=True)
    one_of(item["kind"], KINDS)
    one_of(item["class"], CLASSES)
    text(item["title"], null=True)
    text(item["url"], null=True)
    for src in array(item["sources"]):
        text(src)
    flag(item["needs_owner"])
    stamp(item["opened_at"])
    stamp(item["due"], null=True)
    one_of(item["state"], ("open", "closed"))
    stamp(item["closed_at"], null=True)
    one_of(item["closed_by"], CLOSED_BY)
    one_of(item["closed_by_source"], CLOSED_BY_SOURCE)
    return stamp(item["waiting_since"])


def check_home(home):
    closed(home, ("schema", "generated_at", "needs", "counts", "blocked", "landed_today"))
    if home["schema"] != "crewkit.owner.home/v1":
        refuse()
    stamp(home["generated_at"])
    waiting = [check_item(item) for item in array(home["needs"])]
    counts = []
    for row in array(home["counts"]):
        closed(row, ("client", "open"))
        if type(row["client"]) is not str or not CODENAME.fullmatch(row["client"]):
            refuse()
        counts.append((row["client"], count(row["open"])))
    blocked = {}
    for row in array(home["blocked"]):
        closed(row, ("client", "items"))
        blocked[text(row["client"])] = count(row["items"])
    for row in array(home["landed_today"]):
        closed(row, ("id", "title", "url", "sha", "landed_at", "kind"))
        text(row["id"])
        text(row["title"], null=True)
        text(row["url"], null=True)
        text(row["sha"])
        stamp(row["landed_at"])
        one_of(row["kind"], LANDED_KINDS)
    return waiting, counts, blocked


def check_needs(page):
    """Validate one body of /api/v1/needs-owner; its next_cursor (None at the end)."""
    closed(page, ("schema", "generated_at", "items", "next_cursor"))
    if page["schema"] != "crewkit.owner.needs/v1":
        refuse()
    stamp(page["generated_at"])
    for item in array(page["items"]):
        check_item(item)
    return text(page["next_cursor"], null=True)


def needs_route(cursor):
    route = "/api/v1/needs-owner?limit=%d" % PAGE_LIMIT
    if cursor is not None:
        route += "&cursor=" + urllib.parse.quote(cursor, safe="")
    return route


def parse_token(raw):
    token = raw.decode("ascii").strip()
    if not TOKEN.fullmatch(token):
        refuse()
    return token


def read_token(path):
    with open(path, "rb") as f:
        raw = f.read(4097)
    return parse_token(raw)


def read_base(url):
    if not URL_CHARS.fullmatch(url):
        refuse()
    scheme, sep, rest = url.partition("://")
    if not sep or scheme not in ("http", "https"):
        refuse()
    if "?" in url:
        refuse()
    if "#" in url:
        refuse()
    auth, slash, path = rest.partition("/")
    if "@" in auth:
        refuse()
    m = AUTHORITY.fullmatch(auth)
    if not m:
        refuse()
    host = m.group(1).lower()
    if not host:
        refuse()
    if "%" in host:
        refuse()
    port = int(m.group(2)) if m.group(2) else None
    if port is not None and not 1 <= port <= 65535:
        refuse()
    if host.startswith("["):
        try:
            ipaddress.IPv6Address(host[1:-1])
        except ValueError:
            refuse()
    if scheme == "http" and host not in LOOPBACK_HOSTS:
        refuse()
    if host.startswith("["):
        host = host[1:-1]
    return scheme, host, port, (slash + path).rstrip("/")


def summary(base, token, walled):
    stale = check_meta(fetch(base, "/api/v1/meta", token))
    waiting, counts, blocked = check_home(fetch(base, "/api/v1/home", token))
    return {
        "needs": sum(n for _, n in counts),
        "oldest_waiting_since": min(waiting) if waiting else None,
        "clients": [{"codename": name, "open": n, "blocked": None if name in walled else blocked.get(name, 0)}
                    for name, n in counts],
        "stale_sources": stale,
    }


def bodies(base, token):
    """The validated bodies of one read: meta, stale (the stale source names, in /meta order), home, pages (the
    needs-owner bodies in the order read, none unless /home.needs holds exactly PAGE_LIMIT rows) and more (the API
    still had a next cursor when PAGE_BOUND pages were read). Any failure raises; nothing partial is returned."""
    signal.signal(signal.SIGALRM, alarm)
    meta = fetch_clean(base, "/api/v1/meta", token)
    stale = check_meta(meta)
    home = fetch_clean(base, "/api/v1/home", token)
    check_home(home)
    pages = []
    cursor = None
    if len(home["needs"]) == PAGE_LIMIT:
        while len(pages) < PAGE_BOUND:
            page = fetch_clean(base, needs_route(cursor), token)
            cursor = check_needs(page)
            pages.append(page)
            if cursor is None:
                break
    return {"meta": meta, "stale": stale, "home": home, "pages": pages, "more": cursor is not None}


def main(argv):
    if len(argv) != 4:
        return 1
    signal.signal(signal.SIGALRM, alarm)
    try:
        walled = [w for w in argv[3].split(",") if w]
        out = summary(read_base(argv[1]), read_token(argv[2]), walled)
    except Exception:
        return 1
    sys.stdout.write(json.dumps(out, separators=(",", ":")) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
