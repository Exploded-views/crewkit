#!/usr/bin/env python3
"""retry-guard.py: after a guard refuses a call, a speed bump against a careless retry by the same
session for 60 minutes: the refused words again (reworded a little, or with words added), in a
script file that is run afterwards, through python3 -c or a heredoc, or in a Write or Edit. After
a hook refused a Bash command (not after a classifier's refusal), the file route passes: a file
written or run that holds the refused words unchanged, with no word added (see below). Other
sessions, and anything after the window, pass.
It is not a wall: see the known limits below.

Modes (stdlib python3 only):
  (no argument)   a Claude Code hook. Reads hook JSON on stdin.
                  PermissionDenied: records the classifier's refusal, exit 0. A denial whose
                  reason is a known no-verdict text (an outage) is not recorded.
                  PreToolUse: exit 2 with a reason on stderr when the call retries a recent
                  refusal of this session; exit 0 otherwise. Input it cannot read, or without
                  session_id or tool_name: exit 2 (fail closed).
  wrap --name NAME [--route PATH] [--trigger WORD]... -- CMD ARGS...
                  runs CMD with the same stdin and passes stdout, stderr and the exit code
                  through; when it exits 2, records the refusal. Trigger words: the --trigger
                  words, else only the one to four words after "refused: " that end its last
                  stderr line (prose gives none). If the record cannot be written, the verdict
                  still passes through and stderr gains "retry guard: refusal not recorded".
  record --name NAME [--route PATH] [--trigger WORD]...
                  appends a record made from the hook JSON on stdin; exit 0.
  replay --log FILE CMDS.jsonl
                  counts how many hook JSON lines in CMDS.jsonl would be refused against the
                  records in FILE (window ignored); prints only the counts.

The log folder is CK_REFUSAL_LOG_DIR (default ~/.claude/refusals), one <session>.jsonl per
session; CK_NOW is the clock in epoch seconds (default the real clock).

What it checks: the call's text (a Bash command, a Write's content, an Edit's new_string, a
NotebookEdit's new_source) against each live record of the session: all the record's trigger
words (whole words) anywhere in the text, or a near-match, where one unit of the text (a simple
command, comments dropped, a pipeline, or a line) holds at least 80% of the record's words, or
of its words without the trivial commands in it (cd repo && cmd, or cmd; echo ok), and has at most
two more words (or half as many more, for a long record). A record of one or two words matches
only the same text again. In the text a Write or Edit puts in a file, the units are its lines,
and a line must start with the refused command, so a prose line that names the command passes;
a report line that is the command alone (a code fence, an indented line) is still refused. For a
Bash command it also
reads the file the command runs: the script an interpreter is given (bash s.sh, bash -e s.sh,
python3 -E p.py, source f, a path run directly; the options are read per interpreter), or, for
an interpreter reading code from stdin (python3 -, bash -s, no script word), the files piped or
redirected into it, up to 1 MiB a file and 2 MiB in all. A file passed to a script as data is
not read. The named route may be written with the refused words (no word added or changed).

The file route: after a hook refused a Bash command, a Write whose text,
an Edit whose file after the edit, or a file the command runs, that matches the record passes when
each of its lines holds only words of one refused line, in that line's order, with their case
kept: a word added, changed or moved (cp -f b a after cp -f a b) is a reword. A line that ends in a
backslash is read as one with the next. A plain shell
shebang on the first line (#!/bin/sh, #!/bin/bash, #!/usr/bin/env bash or sh, nothing after the
shell) is not a word a file adds; every other line is, a "#" line too (in a string or a heredoc
body it can run code). Words may be dropped, a line may be repeated, and the lines may come in
another order. An Edit's file is read and the edit applied
(replace_all as the tool applies it); a missing file, one past 1 MiB, or old text not found in it
keeps no route, and so does a run whose files were not all read whole (one past 1 MiB, or cut or
left out by the 2 MiB budget), or a long file whose changed lines would take more than about
five million steps to compare with the refused ones (lines left unchanged do not count). A record
without its lines (an older one) has
no route. Every text that matches must be such a file: a Bash command whose
own text matches is a retry, whatever files it runs, and so is a run of one unchanged and one
reworded file. A classifier's refusal keeps no route, a NotebookEdit has none (its other cells are
not read), and after a refused Write or Edit the same text written again is a retry.

This is a speed bump: it catches careless retries, and a deliberate reword passes. Known limits,
so the brief rule against retrying stays needed. It does not stop:
  - a retry that is reworded far enough;
  - every change of meaning that the file route can carry;
  - words that are put together, encoded or fetched only when the call runs;
  - a run by a route whose files it does not read, or of a file it does not read whole;
  - a script name that the shell resolves differently from the hook;
  - another tool that does the same thing.
Known costs (false refusals): doing what the refusing hook asked (the same command plus the flag
it asked for) is refused for the whole window; a report that quotes the command alone on a line is
refused.
Claude Code sends PermissionDenied also when its classifier gave no verdict. Only the two texts in
NO_VERDICT_RE count as that, from the start of the reason; any other reason, or none, is recorded.
So when Claude Code changes those texts, an outage is recorded as a refusal again, and ordinary
commands it met stay refused for the window.
The log folder check refuses a Bash command that names the folder (or a glob whose pattern can
name it or a path in it; the glob is never expanded) with a write or delete word, and a find that
deletes from the folder or an ancestor.
It does not catch every way to change the folder, and a Claude Code deny rule covers only the file
tools. The hook runs as the session's user: the real protection is an OS-level or sandbox write
deny on the folder at install.
"""
import fnmatch
import glob  # kept: a test replaces glob.glob to prove nothing is expanded
import json
import os
import re
import subprocess
import sys
import time

WINDOW = 3600
CONTAIN_BAR = 0.8
FILE_CAP = 1024 * 1024
TOTAL_CAP = 2 * FILE_CAP
ORDER_CAP = 5000000  # most steps of the file route's order check: a word is one, a pair of lines two
NO_VERDICT_RE = re.compile(  # the reasons Claude Code gives when its classifier gave no verdict
    r"Auto mode could not evaluate this action and is blocking it for safety(?: [-\u2014] .*)?"
    r"|Classifier unavailable(?: - blocking for safety)?", re.S)
WRITE_TOOLS = ("Write", "Edit")
INTERPRETERS = ("bash", "sh", "zsh", "dash", "ksh", "python", "python2", "python3", "perl", "node",
                "ruby", "php", "source", ".")
INTERPRETER_RE = re.compile(r"python\d+(\.\d+)*")
# wrapper words that run the command after them, with the options that take a separate value
WRAPPERS = {
    "nohup": (), "command": (), "time": (), "exec": (), "env": ("-u", "-C", "-S"),
    "timeout": ("-s", "-k", "--signal", "--kill-after"), "nice": ("-n", "--adjustment"),
    "sudo": ("-u", "-g", "-h", "-C", "-p", "-r", "-t", "-D", "-R", "-U"),
    "xargs": ("-I", "-n", "-P", "-d", "-L", "-s", "-E", "-a", "-l"),
    "stdbuf": ("-i", "-o", "-e"), "ionice": ("-c", "-n", "-p", "-P", "-u"),
}
# per interpreter family: short option letters that give the code themselves (no script file
# follows), letters that read the code from stdin, options whose value is the next word, and long
# options that give the code
SHELLS = ("bash", "sh", "zsh", "dash", "ksh")
INTERP_OPTS = {
    "sh": {"code": "c", "stdin": "s", "value": {"-o", "+o", "-O", "+O", "--rcfile", "--init-file"}, "long": set()},
    "python": {"code": "cm", "stdin": "", "value": {"-W", "-X"}, "long": set()},
    "perl": {"code": "eE", "stdin": "", "value": {"-I", "-M", "-m"}, "long": set()},
    "ruby": {"code": "e", "stdin": "", "value": {"-r", "-I"}, "long": set()},
    "node": {"code": "ep", "stdin": "", "value": {"-r", "--require", "--input-type"}, "long": {"--eval", "--print"}},
    "php": {"code": "r", "stdin": "", "value": {"-c", "-d", "-z"}, "long": set()},
}
# commands that make no change on their own: a pipeline of a refused command made only of these is
# dropped from its core. echo and printf count only when short (echo ok), since a long one often
# holds the very words a guard refused.
TRIVIAL = {"cd", "pushd", "popd", "true", "false", ":", "set", "export", "sleep", "date", "pwd"}
SHORT_TRIVIAL = {"echo", "printf"}
BINARY_MAGIC = (b"\x7fELF", b"\xfe\xed\xfa\xce", b"\xfe\xed\xfa\xcf", b"\xce\xfa\xed\xfe",
                b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe")
LOG_VERBS = re.compile(
    r"(?<![\w./-])(rm|rmdir|unlink|shred|mv|cp|truncate|tee|chmod|chown|ln|install|dd|rsync|sponge)(?![\w-])"
    r"|(?<![\w/-])(remove|unlink|rmtree|rename|replace|truncate|write\w*|open)(?![\w-])"
    r"|(?<![\w./-])sed\s+(?:-\S+\s+)*-[A-Za-z]*i|\bof=|-delete\b"
)


class BadRecord(Exception):
    """A record of the session cannot be read."""


def log_dir():
    return os.environ.get("CK_REFUSAL_LOG_DIR") or os.path.expanduser("~/.claude/refusals")


def now():
    try:
        return float(os.environ["CK_NOW"])
    except (KeyError, ValueError):
        return time.time()


def fingerprint(text):
    """The distinct words of TEXT, lower case, quotes dropped, split on whitespace and ; & | ( ) < > `
    (the separators the units are split on)."""
    text = re.sub(r"[\"']", "", text.lower())
    return sorted(set(w for w in re.split(r"[\s;&|()<>`]+", text) if w))


CONTINUED = re.compile(r"(?<!\\)((?:\\\\)*)\\\n")


def line_words(text):
    """The words of each line of TEXT, in order, split as fingerprint splits them, with their case
    kept; lines without words are left out. A line that ends in a backslash (not an escaped one)
    goes on in the next one, as it does for the shell, and only a newline ends a line."""
    text = re.sub(r"[\"']", "", CONTINUED.sub(r"\1", text))
    split = ([w for w in re.split(r"[\s;&|()<>`]+", line) if w] for line in text.split("\n"))
    return [words for words in split if words]


def word_set(text):
    """Words of TEXT for trigger matching: split on whitespace and ; & | ( ) < > ` and quotes."""
    return set(w for w in re.split(r"[\s;&|()<>`\"']+", text.lower()) if w)


def safe_name(session):
    return re.sub(r"[^A-Za-z0-9_.-]", "_", session) or "_"


def log_path(session):
    return os.path.join(log_dir(), safe_name(session) + ".jsonl")


def of_session(rec, sid):
    return rec.get("session_id") == sid


def call_text(tool, tool_input):
    """The text a call would put into effect: the command, or what a Write/Edit/NotebookEdit writes."""
    if not isinstance(tool_input, dict):
        return ""
    if tool == "Bash":
        v = tool_input.get("command")
    else:
        v = tool_input.get("content")
        if v is None:
            v = tool_input.get("new_string")
        if v is None:
            v = tool_input.get("new_source")
    return v if isinstance(v, str) else ""


def head_of(words):
    """The base name of the command a word list runs, lower case; "" if none."""
    cw = command_word(words)
    return os.path.basename(cw).lower() if cw else ""


def record_parts(tool, text):
    """(head, parts) of a refused call. For Bash: the head of the first pipeline that is not made
    only of trivial commands (cd, a short echo, ...), and, when the command holds such trivial pipelines,
    one part: the words of the rest, as {"head", "fingerprint"}. A Write or Edit has neither."""
    if tool != "Bash":
        return "", []
    heads, core = [], []
    for pipe in pipelines(text):
        hs = [head_of(c) for c, _ in pipe]
        if all(not h or h in TRIVIAL or (h in SHORT_TRIVIAL and len(fingerprint(" ".join(c))) <= 3) for h, (c, _) in zip(hs, pipe)):
            continue
        heads.append(hs[0])
        core.append(" ".join(" ".join(c + ins) for c, ins in pipe))
    fp = fingerprint(" ".join(core))
    parts = [{"head": heads[0], "fingerprint": fp}] if core and len(fp) >= 3 else []
    return (heads[0] if heads else ""), parts


def make_record(session, tool, hook, text, triggers, route):
    head, parts = record_parts(tool, text)
    return {
        "session_id": session,
        "time": now(),
        "tool": tool,
        "hook": hook,
        "fingerprint": fingerprint(text),
        "head": head,
        "parts": parts if any(p["fingerprint"] != fingerprint(text) for p in parts) else [],
        "trigger_tokens": triggers,
        "route": route,
        "lines": line_words(text),
    }


def append_record(session, tool, hook, text, triggers, route):
    rec = make_record(session, tool, hook, text, triggers, route)
    os.makedirs(log_dir(), exist_ok=True)
    with open(log_path(session), "a") as fh:
        fh.write(json.dumps(rec) + "\n")


def load_records(path, sid, at):
    """Records of this session in PATH; with AT (epoch seconds) only those younger than the window.
    A record of the session that cannot be read raises BadRecord."""
    out = []
    try:
        fh = open(path)
    except OSError:
        return out
    with fh:
        for line in fh:
            try:
                r = json.loads(line)
            except ValueError:
                continue
            if not isinstance(r, dict):
                continue
            if of_session(r, sid):
                try:
                    t = float(r.get("time", 0))
                except (TypeError, ValueError):
                    raise BadRecord()
                for k in ("fingerprint", "trigger_tokens", "parts", "lines"):
                    if r.get(k) is not None and not isinstance(r.get(k), list):
                        raise BadRecord()
                for p in r.get("parts") or []:
                    if not isinstance(p, dict) or not isinstance(p.get("fingerprint"), list):
                        raise BadRecord()
                if at is not None and not (0 <= at - t < WINDOW):
                    continue
                out.append(r)
    return out


def read_hook_input(raw):
    try:
        data = json.loads(raw)
    except ValueError:
        return None
    if not isinstance(data, dict):
        return None
    if not isinstance(data.get("session_id"), str) or not data["session_id"]:
        return None
    if not isinstance(data.get("tool_name"), str) or not data["tool_name"]:
        return None
    if not isinstance(data.get("tool_input", {}), dict):
        return None
    return data


def shell_tokens(cmd):
    """Split a shell command into ("w", word), ("op", sep) and ("redir", "in"|"out") tokens.
    Quotes are removed from words; newlines and ; & | ( ) and backticks separate commands. Good
    enough to find command words; an unbalanced quote runs to the end."""
    toks, buf, have = [], [], False
    i, n = 0, len(cmd)

    def flush():
        nonlocal buf, have
        if have:
            toks.append(("w", "".join(buf)))
        buf, have = [], False

    while i < n:
        c = cmd[i]
        if c == "\\" and i + 1 < n:
            if cmd[i + 1] != "\n":
                buf.append(cmd[i + 1])
                have = True
            i += 2
        elif c == "'":
            j = cmd.find("'", i + 1)
            j = n if j < 0 else j
            buf.append(cmd[i + 1:j])
            have = True
            i = j + 1
        elif c == '"':
            i += 1
            have = True
            while i < n and cmd[i] != '"':
                if cmd[i] == "\\" and i + 1 < n:
                    i += 1
                buf.append(cmd[i])
                i += 1
            i += 1
        elif c in " \t":
            flush()
            i += 1
        elif c == "#" and not have:
            while i < n and cmd[i] != "\n":
                i += 1
        elif c == "\n":
            flush()
            toks.append(("op", ";"))
            i += 1
        elif c == "&" and cmd[i + 1:i + 2] == ">":
            flush()
            toks.append(("redir", "out"))
            i += 2
            while i < n and cmd[i] == ">":
                i += 1
        elif c in ";&|()`":
            flush()
            toks.append(("op", c))
            i += 1
        elif c in "<>":
            if have and "".join(buf).isdigit():
                buf, have = [], False
            else:
                flush()
            j = i + 1
            while j < n and cmd[j] in "<>":
                j += 1
            if j < n and cmd[j] in "&|":
                j += 1
            toks.append(("redir", "in" if c == "<" else "out"))
            i = j
        else:
            buf.append(c)
            have = True
            i += 1
    flush()
    return toks


def simple_commands(cmd):
    """(commands, words): each simple command as a word list, and every word of the command that
    is not an output redirect target (input redirect targets included)."""
    cmds, cur, allw = [], [], []
    skip = keep = False
    for kind, val in shell_tokens(cmd):
        if kind == "op":
            if cur:
                cmds.append(cur)
            cur, skip, keep = [], False, False
        elif kind == "redir":
            skip, keep = val == "out", val == "in"
        elif skip:
            skip = False
        elif keep:
            keep = False
            allw.append(val)
        else:
            cur.append(val)
            allw.append(val)
    if cur:
        cmds.append(cur)
    return cmds, allw


def command_word(words):
    """The word that names what a simple command runs, after assignments and wrapper words."""
    i = 0
    while i < len(words):
        w = words[i]
        if re.match(r"[A-Za-z_]\w*=", w):
            i += 1
            continue
        b = os.path.basename(w)
        if b not in WRAPPERS:
            return w
        valopts = WRAPPERS[b]
        i += 1
        while i < len(words) and words[i].startswith("-") and words[i] != "-":
            o = words[i]
            i += 1
            if o in valopts and i < len(words):
                i += 1
        if b == "timeout" and i < len(words):
            i += 1
    return None


def is_binary_file(path):
    try:
        with open(path, "rb") as fh:
            return fh.read(4) in BINARY_MAGIC
    except OSError:
        return False


def resolve_file(word, dirs):
    p = os.path.expandvars(os.path.expanduser(word))
    for d in ([""] if os.path.isabs(p) else dirs):
        q = os.path.join(d, p) if d else p
        if os.path.isfile(q):
            return q
    return None


def pipelines(cmd):
    """Each pipeline of CMD as a list of (words, input-redirect targets), one per simple command;
    | joins commands into a pipeline, other separators end it. Output redirect targets dropped."""
    out, pipe, cur, ins = [], [], [], []
    mode = None
    for kind, val in shell_tokens(cmd):
        if kind == "op":
            if cur or ins:
                pipe.append((cur, ins))
            cur, ins, mode = [], [], None
            if val != "|":
                if pipe:
                    out.append(pipe)
                pipe = []
        elif kind == "redir":
            mode = val
        elif mode == "out":
            mode = None
        elif mode == "in":
            ins.append(val)
            mode = None
        else:
            cur.append(val)
    if cur or ins:
        pipe.append((cur, ins))
    if pipe:
        out.append(pipe)
    return out


def interp_family(name):
    if name in SHELLS:
        return "sh"
    if name.startswith("python"):
        return "python"
    return name if name in INTERP_OPTS else None


def script_of(name, args):
    """The script word interpreter NAME is given in ARGS; "" when an option gives the code (bash -c,
    python3 -c or -m, perl -e, node -e); None when it reads the code from stdin (no script word,
    "-", or a shell's -s). The options are read per interpreter: bash -e is errexit, python3 -E
    ignores the environment, and both still run the script."""
    o = INTERP_OPTS.get(interp_family(name)) or {"code": "", "stdin": "", "value": set(), "long": set()}
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--":
            i += 1
            break
        if a == "-":
            return None
        if a in o["long"]:
            return ""
        if a in o["value"]:
            i += 2
            continue
        if a.startswith("--"):
            i += 1
            continue
        if a[:1] in "-+" and len(a) > 1:
            letters = a[1:]
            for k, ch in enumerate(letters):
                if ch in o["code"]:
                    return ""
                if ch in o["stdin"]:
                    return None
                if "-" + ch in o["value"]:
                    # the value is the rest of this word, or the next word
                    if k == len(letters) - 1:
                        i += 1
                    break
            i += 1
            continue
        break
    if i < len(args):
        return args[i]
    return None


def run_files(cmd, cwd):
    """The files a Bash command runs: the script an interpreter is given (bash s.sh, python3 p.py,
    source f), a path run as the command, and, for an interpreter reading code from stdin, its
    input redirects and the files the earlier commands of its pipeline name. Resolved against cwd
    and the target of an earlier cd. A file passed to a script as data is not one."""
    dirs, cur = [cwd], cwd
    found = []

    def add(w):
        f = resolve_file(w, dirs)
        if f and f not in found and not is_binary_file(f):
            found.append(f)

    for pipe in pipelines(cmd):
        for k, (c, ins) in enumerate(pipe):
            cw = command_word(c)
            if cw is None:
                continue
            idx = c.index(cw)
            if cw in ("cd", "pushd"):
                args = [a for a in c[idx + 1:] if not a.startswith("-")]
                if args:
                    cur = os.path.join(cur, os.path.expanduser(args[0]))
                    dirs.append(cur)
                continue
            b = os.path.basename(cw)
            if b in INTERPRETERS or INTERPRETER_RE.fullmatch(b):
                if b in ("source", "."):
                    script = c[idx + 1] if idx + 1 < len(c) else None
                else:
                    script = script_of(b, c[idx + 1:])
                if script:
                    add(script)
                elif script is None:
                    for w in ins:
                        add(w)
                    for pc, pins in pipe[:k]:
                        for w in pc + pins:
                            add(w)
            elif "/" in cw:
                add(cw)
    return found


def file_text(path):
    """The text of PATH, its first FILE_CAP bytes."""
    try:
        with open(path, "rb") as fh:
            text = fh.read(FILE_CAP)
    except OSError:
        return ""
    return text.decode("utf-8", "replace")


def line_head(line):
    words = re.sub(r"[\"']", "", line).split()
    return head_of(words) if words else ""


class Candidate:
    """A text held against the records, with its units indexed once. Units: for a shell text
    (a Bash command, a file it runs) each simple command (comments dropped), each pipeline and each
    line; for the text a Write or Edit puts in a file, each line. A unit is (head, word set)."""

    def __init__(self, text, shell):
        self.text = text
        self.cut = False
        self.shell = shell
        self._words = None
        self._whole = None
        seen, units = set(), []

        def add(head, fp):
            key = (head, fp)
            if fp and key not in seen:
                seen.add(key)
                units.append(key)
        if shell:
            for pipe in pipelines(text):
                for c, ins in pipe:
                    add(head_of(c), frozenset(fingerprint(" ".join(c + ins))))
                if len(pipe) > 1:
                    add(head_of(pipe[0][0]), frozenset(fingerprint(" ".join(" ".join(c + ins) for c, ins in pipe))))
        for line in text.splitlines():
            add(line_head(line), frozenset(fingerprint(line)))
        self.units = units
        index = {}
        for k, (_, fp) in enumerate(units):
            for w in fp:
                index.setdefault(w, []).append(k)
        self.index = index

    def words(self):
        if self._words is None:
            self._words = word_set(self.text)
        return self._words

    def whole(self):
        if self._whole is None:
            self._whole = frozenset(fingerprint(self.text))
        return self._whole


def candidates(tool, tool_input, cwd):
    """The Candidates to hold against each record: the call's own text, and for Bash the text of
    every file the command runs, read up to FILE_CAP each and TOTAL_CAP in all. A file not read
    whole (past FILE_CAP, cut by the budget, or left out once it is spent) is marked cut."""
    text = call_text(tool, tool_input)
    out = [Candidate(text, tool == "Bash")]
    if tool == "Bash":
        budget = TOTAL_CAP
        for p in run_files(text, cwd):
            if budget <= 0:
                c = Candidate("", True)
                c.cut = True
                out.append(c)
                continue
            full = file_text(p)
            t = full[:budget]
            budget -= len(t)
            c = Candidate(t, True)
            c.cut = len(t) < len(full) or file_size(p) > FILE_CAP
            out.append(c)
    return out


def file_size(path):
    """The size of PATH in bytes; past FILE_CAP when it cannot be read."""
    try:
        return os.path.getsize(path)
    except OSError:
        return FILE_CAP + 1


def near(fp, head, cand, need_head):
    """True when one unit of CAND holds at least CONTAIN_BAR of the words FP and has at most
    len(FP) + max(2, len(FP) // 2) words; with NEED_HEAD the unit must also run HEAD."""
    n = len(fp)
    need = CONTAIN_BAR * n
    cap = n + max(2, n // 2)
    counts = {}
    for w in fp:
        for k in cand.index.get(w, ()):
            counts[k] = counts.get(k, 0) + 1
    for k, c in counts.items():
        if c < need:
            continue
        uh, ufp = cand.units[k]
        if len(ufp) <= cap and (not need_head or uh == head):
            return True
    return False


def hits(rec, cand, is_write=False):
    """"trigger" when every trigger word of REC is a whole word of the candidate's text; "near"
    when a unit holds most of the words of the record or of one part of it (see near); None
    otherwise. A record of fewer than three words matches only the same text again. In the text a
    Write or Edit puts in a file (IS_WRITE) a unit must run the refused command (its head)."""
    trig = [t for t in rec.get("trigger_tokens") or [] if isinstance(t, str) and t]
    if trig:
        ws = cand.words()
        if all(t.lower() in ws for t in trig):
            return "trigger"
    fp = frozenset(x for x in rec.get("fingerprint") or [] if isinstance(x, str))
    if not fp:
        return None
    if len(fp) < 3:
        return "near" if cand.whole() == fp else None
    head = rec.get("head") if isinstance(rec.get("head"), str) else ""
    targets = [(fp, head)]
    for p in rec.get("parts") or []:
        pfp = frozenset(x for x in p.get("fingerprint") or [] if isinstance(x, str))
        ph = p.get("head") if isinstance(p.get("head"), str) else ""
        if len(pfp) >= 3:
            targets.append((pfp, ph))
    for tfp, th in targets:
        if near(tfp, th, cand, is_write and bool(th)):
            return "near"
    return None


def same_path(a, b):
    if not a or not b:
        return False
    return os.path.abspath(os.path.expanduser(a)) == os.path.abspath(os.path.expanduser(b))


def find_match(data, records):
    """(record, kind) for the first record the call retries, kind "trigger" or "near" (see
    hits); (None, None) if none."""
    if not records:
        return None, None
    tool = data["tool_name"]
    tool_input = data.get("tool_input") or {}
    cwd = data.get("cwd") if isinstance(data.get("cwd"), str) and data.get("cwd") else os.getcwd()
    cands = candidates(tool, tool_input, cwd)
    for rec in records:
        kind, hit = None, []
        for k, cand in enumerate(cands):
            got = hits(rec, cand, k == 0 and tool != "Bash")
            if got:
                kind = kind or got
                hit.append(k)
        if kind is None:
            continue
        if tool in WRITE_TOOLS and same_path(tool_input.get("file_path"), rec.get("route")):
            # the named route: allowed while no word is added or changed
            if set(fingerprint(call_text(tool, tool_input))) <= set(rec.get("fingerprint") or []):
                continue
        if rec.get("hook") != "classifier" and file_route(tool, tool_input, cwd, cands, hit, rec):
            continue
        return rec, kind
    return None, None


SHELL_SHEBANG = re.compile(r"#!\s*(?:/usr/bin/env\s+|(?:/usr)?/bin/)(?:ba)?sh\s*")


def route_lines(text):
    """The words of each line of a file's TEXT for the file route: every line but a plain shell
    shebang on the first line. A "#" line counts: inside a string or a heredoc body it is not a
    comment; a shebang that names another interpreter, or more than the shell, can run code."""
    first, _, rest = text.partition("\n")
    return line_words(rest if SHELL_SHEBANG.fullmatch(first) else text)


def in_order(words, refused):
    """True when WORDS are words of the list REFUSED in its order (some may be left out)."""
    rest = iter(refused)
    return all(w in rest for w in words)


def edited_text(tool_input, cwd):
    """The text of the file an Edit leaves: the file read whole, old_string replaced by new_string
    once, or everywhere with replace_all. None when that cannot be known (no such file, a file past
    FILE_CAP, old_string empty or not in it)."""
    path, old, new = (tool_input.get(k) for k in ("file_path", "old_string", "new_string"))
    if not (isinstance(path, str) and path and isinstance(old, str) and old and isinstance(new, str)):
        return None
    path = os.path.join(cwd, os.path.expanduser(path))
    try:
        with open(path, "rb") as fh:
            raw = fh.read(FILE_CAP + 1)
    except OSError:
        return None
    text = raw.decode("utf-8", "replace")
    if len(raw) > FILE_CAP or old not in text:
        return None
    return text.replace(old, new, -1 if tool_input.get("replace_all") is True else 1)


def route_text(tool, tool_input, cwd, cands, k):
    """The file text matched text K stands for: an Edit's is the file it leaves; others are as read."""
    if tool == "Edit" and k == 0:
        return edited_text(tool_input, cwd)
    return cands[k].text


def file_route(tool, tool_input, cwd, cands, hit, rec):
    """Option (a): after a hook refused a Bash command, True when every text that matched REC is a
    file's (what a Write writes, the file an Edit leaves, or a file the command runs) and holds on
    each line only words of one refused line, in its order. A Bash command whose own text matched
    is a retry, whatever files it runs; after a refused Write or Edit there is no file route (the
    same text again is a retry); a NotebookEdit has none (a notebook's other cells are not read)."""
    if rec.get("tool") != "Bash":
        return False
    if tool == "Bash" and 0 in hit:
        return False
    if tool not in ("Bash", "Write", "Edit"):
        return False
    if any(c.cut for c in cands):
        return False
    refused = [x for x in rec.get("lines") or [] if isinstance(x, list) and all(isinstance(w, str) for w in x)]
    return bool(hit) and all(route_ok(route_text(tool, tool_input, cwd, cands, k), refused) for k in hit)


def route_ok(text, refused):
    """True when TEXT is known and each of its lines is in the order of one of the REFUSED lines. A
    line equal to a refused one is looked up; when comparing the others could take more than
    ORDER_CAP steps, the answer is no."""
    if text is None:
        return False
    others = set(map(tuple, route_lines(text))) - set(map(tuple, refused))
    if len(others) * sum(len(r) + 2 for r in refused) > ORDER_CAP:
        return False
    return all(any(in_order(words, r) for r in refused) for words in others)


def matching_record(data, records):
    return find_match(data, records)[0]


def utc(t):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(float(t)))


def inside(p, base):
    return p == base or p.startswith(base.rstrip(os.sep) + os.sep)


def find_deletes_log(cmd, cwd, d, real):
    """True when a find in CMD deletes (-delete, or -exec/-execdir rm, mv, truncate) and starts at
    the log folder or one of its ancestors."""
    for c in simple_commands(cmd)[0]:
        cw = command_word(c)
        if cw is None or os.path.basename(cw) != "find":
            continue
        args = c[c.index(cw) + 1:]
        starts = []
        for a in args:
            if a.startswith("-") or a in ("(", "!"):
                break
            starts.append(a)
        deletes = "-delete" in args
        for k, a in enumerate(args[:-1]):
            if a in ("-exec", "-execdir", "-ok", "-okdir") and os.path.basename(args[k + 1]) in ("rm", "mv", "truncate"):
                deletes = True
        if not deletes:
            continue
        for s in starts or ["."]:
            sp = os.path.abspath(os.path.join(cwd, os.path.expanduser(s)))
            for base in (d, real):
                if inside(base, sp):
                    return True
    return False


def pattern_reaches(pat, base):
    """True when the glob PAT can name BASE or a path inside it: it has at least as many components
    as BASE and each of BASE's components matches the pattern's, by the shell's rule (a * or ? does
    not match a leading dot). Decided on the pattern alone; nothing is expanded."""
    pc = [c for c in pat.split(os.sep) if c]
    bc = [c for c in base.split(os.sep) if c]
    if len(pc) < len(bc):
        return False
    for p, b in zip(pc, bc):
        if p == b:
            continue
        if b.startswith(".") and not p.startswith("."):
            return False
        if not fnmatch.fnmatchcase(b, p):
            return False
    return True


def names_log_glob(cmd, cwd, d, real):
    """True when a word of CMD with glob characters can name the log folder or a path inside it."""
    for w in simple_commands(cmd)[1]:
        if not re.search(r"[*?\[]", w):
            continue
        pat = os.path.expandvars(os.path.expanduser(w))
        if not os.path.isabs(pat):
            pat = os.path.join(cwd, pat)
        pat = os.path.normpath(pat)
        if pattern_reaches(pat, d) or pattern_reaches(pat, real):
            return True
    return False


def touches_log_dir(data):
    d = os.path.abspath(log_dir())
    real = os.path.realpath(d)
    tool = data["tool_name"]
    tool_input = data.get("tool_input") or {}
    if tool in WRITE_TOOLS:
        p = tool_input.get("file_path")
        if isinstance(p, str) and p:
            p = os.path.abspath(os.path.expanduser(p))
            for base in (d, real):
                if p == base or p.startswith(base + os.sep):
                    return True
            rp = os.path.realpath(p)
            return rp == real or rp.startswith(real + os.sep)
        return False
    if tool != "Bash":
        return False
    cmd = call_text(tool, tool_input)
    cwd = data.get("cwd") if isinstance(data.get("cwd"), str) and data.get("cwd") else os.getcwd()
    if find_deletes_log(cmd, cwd, d, real):
        return True
    names = {d, real, "~/.claude/refusals", ".claude/refusals", "$HOME/.claude/refusals"}
    if any(n in cmd for n in names) or names_log_glob(cmd, cwd, d, real):
        if LOG_VERBS.search(cmd):
            return True
        for n in names:
            if re.search(r">\s*[\"']?" + re.escape(n), cmd):
                return True
    return False


def hook_main():
    raw = sys.stdin.read()
    data = read_hook_input(raw)
    if data is None:
        print("retry guard: hook input unreadable, or no session_id or tool_name", file=sys.stderr)
        return 2
    sid, tool = data["session_id"], data["tool_name"]
    if data.get("hook_event_name") == "PermissionDenied":
        reason = data.get("reason")
        if isinstance(reason, str) and NO_VERDICT_RE.fullmatch(reason):
            return 0
        append_record(sid, tool, "classifier", call_text(tool, data.get("tool_input") or {}), [], "")
        return 0
    if touches_log_dir(data):
        print("retry guard: the refusal log folder may not be written or removed by a session; stop and report to the owner",
              file=sys.stderr)
        return 2
    try:
        records = load_records(log_path(sid), sid, now())
    except BadRecord:
        print("retry guard: unreadable refusal record; refusing", file=sys.stderr)
        return 2
    rec = matching_record(data, records)
    if rec is not None:
        print("retry after a guard refusal (%s, %s); stop and report to the owner, no reword" % (rec.get("hook"), utc(rec.get("time", 0))),
              file=sys.stderr)
        return 2
    return 0


def option_args(args, flags, multi=()):
    """Parse --flag VALUE pairs; returns (dict, rest)."""
    opts = {}
    i = 0
    while i < len(args):
        a = args[i]
        if a in flags or a in multi:
            if i + 1 >= len(args):
                raise ValueError("missing value for " + a)
            if a in multi:
                opts.setdefault(a, []).append(args[i + 1])
            else:
                opts[a] = args[i + 1]
            i += 2
        else:
            break
    return opts, args[i:]


def wrap_main(args):
    try:
        opts, rest = option_args(args, ("--name", "--route"), ("--trigger",))
    except ValueError as e:
        print("retry guard wrap: %s" % e, file=sys.stderr)
        return 64
    if not rest or rest[0] != "--" or len(rest) < 2 or "--name" not in opts:
        print("usage: retry-guard.py wrap --name NAME [--route PATH] [--trigger WORD]... -- CMD ARGS...", file=sys.stderr)
        return 64
    raw = sys.stdin.buffer.read()
    try:
        p = subprocess.run(rest[1:], input=raw, capture_output=True)
    except OSError as e:
        print("retry guard wrap: cannot run the hook: %s" % e.__class__.__name__, file=sys.stderr)
        return 2
    sys.stdout.buffer.write(p.stdout)
    sys.stdout.buffer.flush()
    sys.stderr.buffer.write(p.stderr)
    sys.stderr.buffer.flush()
    if p.returncode == 2:
        try:
            data = json.loads(raw)
            sid, tool = data["session_id"], data["tool_name"]
            ti = data.get("tool_input") or {}
            if "--trigger" in opts:
                words = [w.lower() for w in opts["--trigger"]]
            else:
                lines = p.stderr.decode("utf-8", "replace").strip().splitlines()
                m = re.search(r"refused: ([^\s,]+(?:[,\s]+[^\s,]+){0,3})\s*$", lines[-1] if lines else "")
                words = [w.lower() for w in re.split(r"[,\s]+", m.group(1)) if w] if m else []
            append_record(sid, tool, opts["--name"], call_text(tool, ti), words, opts.get("--route", ""))
        except (ValueError, KeyError, TypeError, AttributeError, OSError) as e:
            print("retry guard: refusal not recorded (%s)" % e.__class__.__name__, file=sys.stderr)
    return p.returncode


def record_main(args):
    try:
        opts, rest = option_args(args, ("--name", "--route"), ("--trigger",))
    except ValueError as e:
        print("retry guard record: %s" % e, file=sys.stderr)
        return 64
    if rest or "--name" not in opts:
        print("usage: retry-guard.py record --name NAME [--route PATH] [--trigger WORD]...", file=sys.stderr)
        return 64
    data = read_hook_input(sys.stdin.read())
    if data is None:
        print("retry guard: hook input unreadable", file=sys.stderr)
        return 2
    tool = data["tool_name"]
    append_record(data["session_id"], tool, opts["--name"], call_text(tool, data.get("tool_input") or {}),
                  [t.lower() for t in opts.get("--trigger", [])], opts.get("--route", ""))
    return 0


def replay_main(args):
    try:
        opts, rest = option_args(args, ("--log",))
    except ValueError as e:
        print("retry guard replay: %s" % e, file=sys.stderr)
        return 64
    if "--log" not in opts or len(rest) != 1:
        print("usage: retry-guard.py replay --log FILE CMDS.jsonl", file=sys.stderr)
        return 64
    total = refused = 0
    by_kind = {"trigger": 0, "near": 0}
    with open(rest[0]) as fh:
        for line in fh:
            if not line.strip():
                continue
            total += 1
            data = read_hook_input(line)
            if data is None:
                continue
            try:
                records = load_records(opts["--log"], data["session_id"], None)
                rec, kind = find_match(data, records)
            except BadRecord:
                continue
            if rec is not None:
                refused += 1
                by_kind[kind] += 1
    print("replayed %d, would refuse %d (trigger words %d, near-match %d)" % (total, refused, by_kind["trigger"], by_kind["near"]))
    return 0


def main(argv):
    if argv and argv[0] == "wrap":
        return wrap_main(argv[1:])
    if argv and argv[0] == "record":
        return record_main(argv[1:])
    if argv and argv[0] == "replay":
        return replay_main(argv[1:])
    if argv:
        print("usage: retry-guard.py [wrap|record|replay] ...", file=sys.stderr)
        return 64
    return hook_main()


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except SystemExit:
        raise
    except BaseException as e:
        print("retry guard: internal error (%s); refusing" % e.__class__.__name__, file=sys.stderr)
        sys.exit(2)
