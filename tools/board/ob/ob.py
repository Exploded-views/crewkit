"""Append one full-envelope line to the owner's outbox:
<owner>-N@1 <kind> to= scope= needs= due= by=<owner> | text. The outbox owner is the config's `owner`, so by=<owner> (an explicit other by= is ignored by machines).
Config (JSON, mandatory, no built-in outbox): {"owner": "pm", "outbox": "../outbox/pm.md"}; outbox is resolved against the config file's folder.
Usage: python3 ob.py <config.json> <kind> <to> <scope> <needs> "<text>" [due]    (kinds: info for a quiet check-in, status for stuck/limit, blocked)"""
import json, os, re, sys, unicodedata, datetime as dt

KINDS = ("task", "ask", "answer", "ruling", "info", "ack", "intent", "done", "blocked", "nack", "revoke", "status", "followup")
OUTBOX = None   # no built-in outbox: the CLI sets it from the config, tests set it to a temp file
PLATFORM = sys.platform
OWNER = re.compile(r"^[a-z][a-z0-9]*(?:-[a-z][a-z0-9]*)*$")   # no digits-only tail, no regex metacharacters: it is built into a pattern
TOKEN = re.compile(r"^[A-Za-z0-9:_.#@/+-]+$")
DUE = re.compile(r"^\d{4}-\d\d-\d\dT\d\d:\d\dZ$")
MONTH = r"(?:January|February|March|April|May|June|July|August|September|October|November|December|Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sept?|Oct|Nov|Dec)\.?"
MD = r"(?:0?[1-9]|1[0-2])%s(?:0?[1-9]|[12]\d|3[01])(?:T\d\d:\d\d|[:)\]]|$)"   # month-day, then T hh:mm, ":" , a closing bracket or end of text
# A hand-typed LEADING date/time (a local clock can name another day than UTC). Refused (case-insensitive): 2026-12-08, 2026-12-8, 12-08: and 12-07T23:55Z, 12/08: and (12/08), 23:55Z, 9:05Z, 23:55:10Z, "Dec 8", each also in ( ) or [ ].
# Documented limits (not refused, by design, so "10-15 rows", "3/5 PRs merged" and "12/41 killed" stay legal): a bare "12-08 sweep" or "12/08 sweep" with no ":"/"T"/bracket after it;
# "May 5 rows" IS refused (indistinguishable from "May 5" as a date; pinned by a test); and unusual forms such as "9:05z", "Dec-8", "**12-08**". The writer stamps the time itself, so a missed form costs a wrong word in the text, not a wrong stamp.
LEAD_STAMP = re.compile(r"^\s*(?:[\[(]\s*)?(?:\d{4}-\d{1,2}-\d{1,2}|" + MD % "-" + "|" + MD % "/" + r"|\d\d:\d\d|\d:\d\dZ|" + MONTH + r" \d{1,2}\b)", re.I)


def check_owner(owner):
    if not isinstance(owner, str) or not OWNER.fullmatch(owner):
        raise ValueError("owner must be lowercase letters, digits and single hyphens, e.g. pm")
    return owner


def load_config(path):
    """Read {"owner", "outbox"}; no defaults, so a missing or malformed config can never fall back to a real outbox."""
    try:
        with open(path) as f:
            c = json.load(f)
    except (OSError, ValueError) as e:
        raise ValueError("cannot read config %s: %s" % (path, e))
    if not isinstance(c, dict):
        raise ValueError("config must be a JSON object")
    check_owner(c.get("owner"))
    ob = c.get("outbox")
    if not isinstance(ob, str) or not ob:
        raise ValueError("config needs a non-empty outbox path")
    return {"owner": c["owner"], "outbox": os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(path)), ob))}


def line(n, kind, to, scope, needs, text, now, due=None, owner="pm"):
    check_owner(owner)
    if kind not in KINDS or needs not in ("owner", "none"):
        raise ValueError("bad kind or needs")
    if not TOKEN.fullmatch(to or "") or not TOKEN.fullmatch(scope or ""):
        raise ValueError("bad to or scope")
    if not text or len(text.splitlines()) != 1 or any(unicodedata.category(c) in ("Cc", "Zl", "Zp") for c in text):
        raise ValueError("text must be one non-empty line without control or line-separator characters")
    if now.tzinfo is None or now.utcoffset() != dt.timedelta(0):
        raise ValueError("now must be timezone-aware UTC")
    if LEAD_STAMP.match(text):
        raise ValueError("do not type a leading date/time: the writer stamps UTC itself")
    text = "[%s] %s" % (now.strftime("%Y-%m-%dT%H:%MZ"), text)
    if due is None:
        due = (now + dt.timedelta(minutes=15 if needs == "owner" else 60)).strftime("%Y-%m-%dT%H:%MZ")
    if not DUE.fullmatch(due):
        raise ValueError("due must be YYYY-MM-DDTHH:MMZ")
    try:
        dt.datetime.strptime(due, "%Y-%m-%dT%H:%MZ")
    except ValueError:
        raise ValueError("due is not a real time")
    return "%s-%d@1 %s to=%s scope=%s needs=%s due=%s by=%s | %s" % (owner, n, kind, to, scope, needs, due, owner, text)


def next_id(content, owner="pm"):
    check_owner(owner)
    return max([int(m) for m in re.findall(r"^%s-(\d+)@\d+ " % re.escape(owner), content, re.M)] or [0]) + 1


def under_test(env=None, modules=None):
    """PM_UNDER_TEST (set by whatever runs the tests) is the primary signal; a loaded unittest module is the fallback for a test run started by hand.
    Known limit: importing unittest (or unittest.mock, doctest) in a real CLI run would also trip the fallback; ob.py's CLI never does."""
    env = os.environ if env is None else env
    modules = sys.modules if modules is None else modules
    return bool(env.get("PM_UNDER_TEST")) or "unittest" in modules


def same_outbox(path):
    """samefile when both exist (catches hard links and case variants); else normcase(realpath) equality (a missing outbox after a move or rotation is still guarded)."""
    if OUTBOX is None:
        return False
    if os.path.exists(path) and os.path.exists(OUTBOX):
        return os.path.samefile(path, OUTBOX)
    a, b = os.path.normcase(os.path.realpath(path)), os.path.normcase(os.path.realpath(OUTBOX))
    if PLATFORM in ("darwin", "win32"):   # case-insensitive disks: a case-variant spelling of a missing outbox is the same file
        a, b = a.casefold(), b.casefold()
    return a == b


def append(path, kind, to, scope, needs, text, now, due=None, owner="pm"):
    if under_test() and same_outbox(path):
        raise PermissionError("refusing to write the real outbox under test")
    content = open(path).read() if os.path.exists(path) else ""
    l = line(next_id(content, owner), kind, to, scope, needs, text, now, due, owner)
    with open(path, "a") as f:
        f.write(("" if not content or content.endswith("\n") else "\n") + l + "\n")
    return l


if __name__ == "__main__":
    a = sys.argv[1:]
    if len(a) not in (6, 7):
        sys.exit(__doc__)
    try:
        cfg = load_config(a[0])
    except ValueError as e:
        sys.exit("ob: %s" % e)
    OUTBOX = cfg["outbox"]
    print(append(OUTBOX, a[1], a[2], a[3], a[4], a[5], dt.datetime.now(dt.timezone.utc), a[6] if len(a) == 7 else None, cfg["owner"]))
