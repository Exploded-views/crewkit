#!/usr/bin/env python3
"""dirty-guard-hook.py: a Claude Code PreToolUse hook (matcher Bash) that refuses a git command which
would overwrite uncommitted edits. The slip it exists for: a rule is removed to see its test fail,
then undone with `git checkout FILE`, which takes every other uncommitted edit in the file with it.

Judged, in command position (also behind sudo, env, xargs, find -exec, bash -c, eval, $(...),
backticks, a heredoc fed to a shell, and the like, read as rm-guard-hook.py reads a command):
  checkout [--] PATH, restore PATH, restore --source=X PATH, checkout -p, restore -p
      refused when a named path (or, with -p and no path, the tree) has an unstaged edit
  checkout X -- PATH, checkout COMMIT PATH, restore -S -W PATH
      refused when a named path has an unstaged or a staged edit
  reset --hard, checkout -f, switch -f, switch --discard-changes
      refused when any tracked file has an unstaged or a staged edit
Passes: restore --staged (the work tree is untouched), a switch that is not forced, a file that is
only deleted (git brings it back), and checkout --ours or --theirs on a file still in conflict. A
single word after checkout is asked of git first: a commit is a switch, anything else is a path. After
checkout -f a single word is always taken for a switch, as only the remote may know the branch; for a
file, write checkout -f -- FILE.

Only these four subcommands make a git call. The folder is the hook input's cwd, then each cd in the
command (undone at the end of a ( ) or a -c string), then git -C and env -C. When the folder is known
but the paths are not (a $, a backtick, a {a,b} list, --pathspec-from-file, xargs, find -exec), the
whole tree must be clean. A wildcard (*, ?, [ab]) is read as git's pattern and as the shell's. When the
state can't be read the command is refused: the folder is unknown; --git-dir, --work-tree,
core.worktree or a GIT_* variable is set in the command (harmless ones pass: GIT_PAGER, GIT_EDITOR,
GIT_AUTHOR_NAME and the like); the session itself has GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE,
GIT_COMMON_DIR or core.worktree set; there is no repository; git fails or takes more than 3 s a call
or 10 s in all.
A staged edit that git reset or git restore --staged unstages earlier in the command (git reset f &&
git checkout -- f) counts as unstaged. A cd in a list of plain commands sent to the background
(cd srv && server &) moves nothing after it. The limits of both are below. A cd to a folder that
does not exist counts only as far as && carries it: after a ;, a new line, || or &, the folder the
shell was in is judged (cd typo; git reset --hard); after a second cd, pushd or popd in such a chain
the folder is unknown. So git clone U d && cd d && git checkout -- f passes, and so does
git -C MISSING, where git itself fails.

git is asked with `git status`, with the optional index write, lazy fetch, fsmonitor and every
configured filter switched off, so asking runs no program from the repository and writes nothing.
A file that is touched but not edited can look edited with its filter off (git-lfs): that refuses
when it need not, and never lets an edit go.

The reading code is copied from rm-guard-hook.py, because each hook is installed as one file; a
test fails if a copy differs. normalize is the exception until the same fix is made there: here it
knows a here-string and arithmetic from a heredoc. A here-string fed to a shell is read as commands,
and a new line inside quotes stays in its string.

Threat model: a guard against habit, not against a determined actor. Out of scope:
  untracked files overwritten by `checkout X -- PATH` or `reset --hard X`; edits made earlier in the
  same command (the hook sees the state before it runs); git aliases; `ssh host '...'` (the state is
  on another machine); script files; `reset --merge`, `stash drop`, `clean`, `checkout-index`,
  `read-tree`; --recurse-submodules; a variable that hides the command; `checkout --ours/--theirs`
  dropping a conflict half solved by hand; files marked assume-unchanged or skip-worktree, whose
  edits git status hides; `trap '...'`; a cd inside a piped { } group;
  a cd to a folder that exists but is never reached (test -f x && cd d, or in an if that is not
  taken), which is followed as if it ran, and so is a cd in a function's body where it is defined;
  a cd in a background list that ends in a loop, an if or a case (cd srv && for ...; done &), and
  one after a case inside a ( ); a staged edit unstaged by other means (git stash pop, read-tree) or
  inside a $(...); a wildcard with a class ([[:alpha:]]); `! cd DIR && git ...`.

Exit 0 = allowed, 2 = refused (the reason on stderr, which Claude Code shows the session); any
error in the hook itself also refuses.

  dirty-guard-hook.py --install [--yes] [SETTINGS]   add this hook to SETTINGS (default
      ~/.claude/settings.json) as a PreToolUse Bash hook beside any already there, once;
      dry run without --yes; with --yes a backup goes to SETTINGS.bak-dirty-guard first.
      Exit 0 = done or dry run, 1 = SETTINGS isn't a JSON object or its hooks.PreToolUse isn't a
      list, 64 = usage. The path in the installed command is shell-quoted. SETTINGS keeps its mode and,
      if it is a link, stays one; a new one is made 0600.
"""
import glob
import json
import os
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import time

# The commands that set variables. Kept above REDIRECT: the publishing check takes part of that pattern
# for an opened comment, and the first of these names, if it came later, for a marker inside it.
SETS_VARIABLES = ("export", "declare", "typeset", "readonly", "local")

# The line before a heredoc's << that makes its body a message: git commit/tag/notes/merge (or
# gh) as the command, and -m "$(cat or -F - (gh: --body "$(cat ...) just before it, with no other
# $( or ` between (so the -m is git's own, not that of a command inside a substitution).
# In the options before the subcommand every word has one reading, so a long run of them can't backtrack:
# a word starting with - is a plain option, and a value flag (-C, --git-dir, ...) takes the next word as
# its value only when that word does not start with - (or is a lone -), as a value starting with - is a
# plain option on its own anyway.
GIT_MESSAGE_LINE = re.compile(
    r"\s*(?:[A-Za-z_]\w*=[^\s$`]*\s+)*(?:(?:sudo|env|command|nice|nohup|time)\s+)*(?:[^\s$`]*/)?git"
    r"(?:\s+-[^\s$`]+|\s+(?:-[Cc]|--git-dir|--work-tree|--namespace)\s+(?:[^\s$`-][^\s$`]*|-))*"
    r"\s+(?:commit|tag|notes|merge)(?=\s)"
    r"(?:(?!\$\(|`).)*(?:\s(?:-[A-Za-z]*m|--message)[=\s]*\"?\$\(\s*cat|\s(?:-[A-Za-z]*F|--file)[=\s]*(?:-|\"?\$\(\s*cat))\s*$")
GH_MESSAGE_LINE = re.compile(
    r"\s*(?:[^\s$`]*/)?gh\s(?:(?!\$\(|`).)*\s(?:-[bt]|--body|--title)[=\s]*\"?\$\(\s*cat\s*$")
REDIRECT = re.compile(r"[0-9]*(?:&>>?|>>?\|?|<<?<?|>&|<&|<>)(.*)")
# <<WORD or <<-WORD, the word quoted in whole or in part or not at all.
HEREDOC = re.compile(r"<<(-?)[ \t]*((?:[^\s;&|()<>'\"\\]|\\.|'[^']*'|\"[^\"]*\")+)")
ESCAPES = {"a": "\a", "b": "\b", "e": "\x1b", "E": "\x1b", "f": "\f", "n": "\n", "r": "\r",
           "t": "\t", "v": "\v", "\\": "\\", "'": "'", '"': '"', "?": "?"}


def ansi_c(body):
    """The text bash makes of $'BODY'."""
    def one(m):
        e = m.group(1)
        if e[0] in "xuU":
            return chr(min(int(e[1:], 16), 0x10FFFF))
        if e[0] in "01234567":
            return chr(int(e, 8) & 0xFF)
        if e[0] == "c":
            return chr(ord(e[1]) & 0x1F)
        return ESCAPES.get(e, "\\" + e)
    return re.sub(r"\\(x[0-9A-Fa-f]{1,2}|u[0-9A-Fa-f]{1,4}|U[0-9A-Fa-f]{1,8}|[0-7]{1,3}|c.|.)", one, body,
                  flags=re.S)


def message_line(line):
    """True if a heredoc opened at the end of LINE is a git or gh message."""
    seg = re.split(r"[;&|]", line)[-1]
    return bool(GIT_MESSAGE_LINE.match(seg) or GH_MESSAGE_LINE.match(seg))


def arithmetic_end(command, i):
    """Where the (( at I of COMMAND ends when it is arithmetic (its two ) are adjacent), else 0."""
    if not command.startswith("((", i):
        return 0
    depth, j = 0, i
    while j < len(command):
        c = command[j]
        if c == "\\":
            j += 1
        elif c in "'\"":
            k = command.find(c, j + 1)
            j = len(command) if k < 0 else k
        elif c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 1:
                return j + 2 if command.startswith("))", j) else 0
        j += 1
    return 0


def normalize(command, drop_heredocs=True, bodies=None):
    """COMMAND as bash reads it: line continuations joined, comments dropped, $'...' decoded and
    quoted again. With DROP_HEREDOCS every heredoc body is taken out: a message's (git commit -m
    "$(cat <<'X' ...", -F -, gh --body) is data and dropped, unless it is unquoted and runs a
    command; any other is a command (bash <<X, ssh host <<X) and goes to BODIES, to be checked."""
    out, stack, depth, heredocs = [], ["sh"], [0], []
    i, n, arithmetic = 0, len(command), 0      # up to ARITHMETIC a << is a shift

    def last():
        return out[-1][-1:] if out else ""
    while i < n:
        c, ctx = command[i], stack[-1]
        if c == "\\" and command[i + 1:i + 2] == "\n":
            i += 2
            continue
        if ctx == "dq":
            if c == "\\":
                out.append(command[i:i + 2])
                i += 2
            elif c == '"':
                stack.pop()
                out.append(c)
                i += 1
            elif command.startswith("$(", i):
                arithmetic = max(arithmetic, arithmetic_end(command, i + 1))
                stack.append("sh")
                depth.append(0)
                out.append("$(")
                i += 2
            else:
                out.append(c)
                i += 1
            continue
        if c == "\\":
            out.append(command[i:i + 2])
            i += 2
        elif c == "'":
            j = command.find("'", i + 1)
            j = n - 1 if j < 0 else j
            out.append(command[i:j + 1])
            i = j + 1
        elif c == '"':
            stack.append("dq")
            out.append(c)
            i += 1
        elif command.startswith("$'", i):
            j, buf = i + 2, []
            while j < n and command[j] != "'":
                buf.append(command[j:j + 2] if command[j] == "\\" else command[j])
                j += len(buf[-1])
            q = shlex.quote(ansi_c("".join(buf)))
            if "dq" in stack:
                q = q.replace("\\", "\\\\").replace('"', '\\"')
            out.append(q)
            i = j + 1
        elif c == "#" and last() in ("", " ", "\t", "\n", ";", "&", "|", "(", ")", "<", ">"):
            j = command.find("\n", i)
            i = n if j < 0 else j
        elif command.startswith("<<", i) and i >= arithmetic:
            m = HEREDOC.match(command, i)       # never at the start of a <<<
            if not m:
                out.append("<<")
                i += 2
                continue
            word = m.group(2)
            before, after = "".join(out).rsplit("\n", 1)[-1], command[m.end():].split("\n", 1)[0]
            heredocs.append((re.sub(r"[\\'\"]", "", word), m.group(1) == "-", word != re.sub(r"[\\'\"]", "", word),
                             message_line(before) and not after.strip(), before + m.group(0) + after, len(before)))
            out.append(m.group(0))
            i = m.end()
        elif c == "\n" and heredocs:
            out.append("\n")
            i += 1
            for delim, tabs, quoted, message, opener, pos in heredocs:
                body = []
                while i < n:
                    e = command.find("\n", i)
                    line = command[i:] if e < 0 else command[i:e]
                    i = n if e < 0 else e + 1
                    if (line.lstrip("\t") if tabs else line) == delim:
                        break
                    body.append(line)
                text = "\n".join(body)
                if not drop_heredocs:
                    out.append(text + "\n")
                elif not message or (not quoted and ("$(" in text or "`" in text)):
                    if bodies is not None:
                        bodies.append((text, opener, quoted, pos))
            heredocs = []
        else:
            if c == "(":
                arithmetic = max(arithmetic, arithmetic_end(command, i))
                depth[-1] += 1
            elif c == ")":
                depth[-1] -= 1
                if depth[-1] < 0 and len(stack) > 1:
                    stack.pop()
                    depth.pop()
            out.append(c)
            i += 1
    return "".join(out)



ASSIGNMENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")
MAX_DEPTH = 3
# Words that start a command without being one.
KEYWORDS = {"!", "{", "then", "else", "do", "if", "elif", "while", "until"}
# Words before a command that leave the next word the command, with the options that take the
# next word as their value (-u root). timeout also takes the duration as a first plain word.
PREFIX_ARGS = {
    "sudo": {"-u", "-g", "-h", "-p", "-C", "-D", "-R", "-T", "-U", "-r", "-t"},
    "doas": {"-u", "-C"},
    "env": {"-u", "-C", "-S", "-a", "--unset", "--chdir", "--split-string"},
    "command": set(),
    "builtin": set(),
    "exec": {"-a"},
    "nice": {"-n", "--adjustment"},
    "nohup": set(),
    "time": {"-f", "-o", "--format", "--output"},
    "timeout": {"-s", "-k", "--signal", "--kill-after"},
    "ionice": {"-c", "-n", "-p", "-P", "-u"},
    "setsid": set(),
    "stdbuf": {"-i", "-o", "-e"},
    "busybox": set(),
    "chronic": set(),
    "unbuffer": set(),
    "fakeroot": {"-l", "-i", "-s", "-u", "-b"},
}
PARALLEL_ARG = {"-j", "-n", "-N", "-a", "-S", "-L", "-l", "-P", "-I", "-d", "-C", "--jobs", "--arg-file",
                "--sshlogin", "--delimiter", "--colsep", "--max-args", "--max-replace-args", "--max-lines",
                "--results", "--joblog", "--halt", "--timeout", "--retries", "--delay", "--load", "--memfree",
                "--nice", "--workdir", "--wd", "--sshloginfile", "--slf", "--return", "--basefile", "--bf",
                "--block", "--recstart", "--recend", "--termseq", "--tmpdir", "--tmp", "--header", "--eof",
                "--env", "--limit", "--id", "-E"}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh", "ash", "fish", "csh", "tcsh"}
# What a heredoc can feed so that its body is run as commands.
RUNNERS = SHELLS | {"ssh", "eval", "source", "."}
# git's global options that take the next word as their value (git -C dir clean).
GIT_ARG_OPTS = {"-c", "-C", "--git-dir", "--work-tree", "--namespace", "--config-env", "--super-prefix"}
# xargs options that take a value: short ones as the first character of a cluster (the rest of
# the cluster, or else the next word, is the value), long ones when no = joins it.
XARGS_SHORT_ARG = set("aEILnPsd")
XARGS_LONG_ARG = ("--arg-file", "--delimiter", "--eof", "--max-lines", "--max-args", "--max-procs",
                  "--max-chars", "--process-slot-var")
FIND_EXEC = {"-exec", "-execdir", "-ok", "-okdir"}
# find tests whose next word is a pattern or name, never an action.
FIND_PATTERN_TESTS = {"-name", "-iname", "-path", "-ipath", "-wholename", "-iwholename", "-regex", "-iregex",
                      "-lname", "-ilname"}


def base(word):
    """The command name of WORD: its last path component (quotes and backslashes are gone already)."""
    return word.rsplit("/", 1)[-1]



def skip_prefixes(words, depth):
    """(index of the command word in WORDS, a finding or None): VAR=x, shell keywords,
    redirections and prefix commands (sudo, env, nice, ...) with their options are skipped."""
    i, n = 0, len(words)
    while i < n:
        w = words[i]
        name = base(w)
        if ASSIGNMENT.match(w) or w in KEYWORDS:
            i += 1
        elif w == "function":       # function NAME { ...; }: the name is not a command
            i += 2
        elif REDIRECT.fullmatch(w):
            i += 1 if REDIRECT.fullmatch(w).group(1) else 2
        elif name in PREFIX_ARGS:
            takes, i = PREFIX_ARGS[name], i + 1
            while i < n and words[i].startswith("-") and words[i] != "-":
                opt = words[i]
                i += 1
                if opt == "--":
                    break
                string = None
                if opt in takes and i < n:
                    if opt in ("-S", "--split-string"):   # env -S 'rm -rf x': a command string
                        string = words[i]
                    i += 1
                elif name == "env" and opt.startswith("--split-string="):
                    string = opt.split("=", 1)[1]
                elif name == "env" and opt.startswith("-S") and len(opt) > 2:
                    string = opt[2:]
                elif not opt.startswith("--") and len(opt) > 2:
                    # a cluster (sudo -iu root): the first letter that takes a value takes the rest
                    # of the cluster, or the next word if it is the last
                    for k, ch in enumerate(opt[1:], 1):
                        if "-" + ch in takes:
                            if k == len(opt) - 1 and i < n:
                                i += 1
                            break
                if string is not None:
                    found = nested(string, depth)
                    if found:
                        return n, found
            if name == "timeout" and i < n and not words[i].startswith("-") and not ASSIGNMENT.match(words[i]):
                i += 1
        else:
            break
    return i, None





def xargs_command(args):
    """ARGS of xargs without its own options: the command it runs."""
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--":
            return args[i + 1:]
        if not a.startswith("-") or a == "-":
            return args[i:]
        i += 1
        if a.startswith("--"):
            if "=" not in a and len(a) >= 5 and any(o.startswith(a) for o in XARGS_LONG_ARG):
                i += 1
        else:
            for k, ch in enumerate(a[1:], 1):
                if ch in XARGS_SHORT_ARG:
                    i += 1 if k == len(a) - 1 else 0
                    break
    return []



def substitutions(text, quotes=True):
    """The commands in $(...) and backticks of TEXT, outside single quotes (unless QUOTES is
    false: a heredoc body has no quotes, only backslashes)."""
    out, i, n = [], 0, len(text)
    single = double = False
    while i < n:
        c = text[i]
        if c == "\\":
            i += 2
        elif single:
            single = c != "'"
            i += 1
        elif quotes and c == "'" and not double:
            single = True
            i += 1
        elif quotes and c == '"':
            double = not double
            i += 1
        elif c == "$" and text.startswith("(", i + 1):
            depth, j, q = 1, i + 2, ""
            while j < n and depth:
                d = text[j]
                if d == "\\":
                    j += 1
                elif q:
                    q = "" if d == q else q
                elif d in "'\"":
                    q = d
                elif d == "(":
                    depth += 1
                elif d == ")":
                    depth -= 1
                j += 1
            out.append(text[i + 2:j - 1 if depth == 0 else j])
            i = j
        elif c == "`":
            j = i + 1
            while j < n and text[j] != "`":
                j += 2 if text[j] == "\\" else 1
            out.append(text[i + 1:j])
            i = j + 1
        else:
            i += 1
    return out


def shlex_words(text):
    text = re.sub(r"(?<=[^\s<])<<", " <<", text)       # bash<<'X': the command word ends at <<
    try:
        return shlex.split(text)
    except ValueError:
        return text.split()


def strip_redirects(words):
    """WORDS without redirections and their targets (> log, 2>&1, <<X)."""
    out, i = [], 0
    while i < len(words):
        m = REDIRECT.fullmatch(words[i])
        if m:
            i += 1 if m.group(1) else 2
        else:
            out.append(words[i])
            i += 1
    return out


def flock_parts(args):
    """(a -c string or None, the words of the command after the lock file) of flock's ARGS."""
    i, locked = 0, False
    while i < len(args):
        a = args[i]
        if a in ("-c", "--command") and i + 1 < len(args):
            return args[i + 1], []
        if a.startswith("--command="):
            return a.split("=", 1)[1], []
        if a in ("-w", "-E", "--timeout", "--conflict-exit-code"):
            i += 2
        elif a.startswith("-") and a != "-":
            i += 1
        elif not locked:
            locked, i = True, i + 1
        else:
            return None, args[i:]
    return None, []


def watch_parts(args):
    """The words of the command watch runs."""
    j = 0
    while j < len(args) and args[j].startswith("-") and args[j] != "-":
        j += 2 if args[j] in ("-n", "--interval") else 1
    return args[j:]


def parallel_parts(args):
    """The words after parallel's options: its command, then ::: and the arguments appended to it
    (with no command, the arguments after ::: are the commands)."""
    args, j = strip_redirects(args), 0
    while j < len(args) and args[j].startswith("-") and args[j] != "-":
        j += 1 if args[j] == "--" else 2 if args[j] in PARALLEL_ARG else 1
        if args[j - 1] == "--":
            break
    return args[j:]


def effective_command(words):
    """The name of the command WORDS end up running, through prefixes (sudo, env, ...) and
    wrappers (flock, watch, parallel); a parallel with no command runs its input as commands,
    so it counts as a shell."""
    for _ in range(2 * MAX_DEPTH):
        i, _found = skip_prefixes(words, MAX_DEPTH)
        if i >= len(words):
            return ""
        name, args = base(words[i]), words[i + 1:]
        if name == "flock":
            string, rest = flock_parts(args)
            words = shlex_words(string) if string is not None else rest
        elif name == "watch":
            words = watch_parts(args)
        elif name == "xargs":
            words = xargs_command(args)     # with no command it runs echo
        elif name == "parallel":
            words = parallel_parts(args)
            if not words or words[0] in (":::", "::::"):
                return "sh"
        else:
            return name
        if len(words) == 1:
            words = shlex_words(words[0])
    return ""


def command_word(text, inner):
    """The name of the command TEXT runs (INNER: the one inside its last $( or backtick)."""
    if inner:
        text = re.split(r"\$\(|`|\(", text)[-1]
    return effective_command(shlex_words(text))


def line_tokens(line):
    """LINE split into tokens (kind, text, start, end): "seg" (the words of a command), "pipe"
    (| and |&), "sep" (; && || &), "open" and "close" (a group: ( ) and a word { }). Quotes hide
    operators; $( opens a context of its own, with its own quotes, and makes no token."""
    toks, stack, seg0, i, n = [], [["", "top"]], 0, 0, len(line)

    def emit(kind, end, tend):
        nonlocal seg0
        if line[seg0:end].strip():
            toks.append(("seg", line[seg0:end], seg0, end))
        toks.append((kind, line[end:tend], end, tend))
        seg0 = tend
    while i < n:
        c, ctx = line[i], stack[-1]
        if ctx[0] == "'":           # no escapes inside single quotes
            ctx[0] = "" if c == "'" else "'"
            i += 1
        elif c == "\\":
            i += 2
        elif ctx[0] == '"' and line.startswith("$(", i):
            stack.append(["", "$("])
            i += 2
        elif ctx[0] == '"':
            ctx[0] = "" if c == '"' else '"'
            i += 1
        elif c in "'\"":
            ctx[0] = c
            i += 1
        elif line.startswith("$(", i):
            stack.append(["", "$("])
            i += 2
        elif c == "(":
            emit("open", i, i + 1)
            stack.append(["", "("])
            i += 1
        elif c == ")":
            kind = stack.pop()[1] if len(stack) > 1 else "("
            if kind == "(":
                emit("close", i, i + 1)
            i += 1
        elif c == ";":
            emit("sep", i, i + 1)
            i += 1
        elif c == "|":
            width = 2 if line.startswith(("||", "|&"), i) else 1
            emit("sep" if line.startswith("||", i) else "pipe", i, i + width)
            i += width
        elif c == "&":
            if line[i - 1:i] in ("<", ">") and i > 0 or line.startswith("&>", i):
                i += 1
            else:
                width = 2 if line.startswith("&&", i) else 1
                emit("sep", i, i + width)
                i += width
        elif c == "{" and (i == 0 or line[i - 1] in " \t;&|(") and (i + 1 >= n or line[i + 1] in " \t"):
            emit("open", i, i + 1)
            i += 1
        elif c == "}" and (i == 0 or line[i - 1] in " \t;&|") and (i + 1 >= n or line[i + 1] in " \t;&|)"):
            emit("close", i, i + 1)
            i += 1
        else:
            i += 1
    emit("end", n, n)
    return toks


def runs_body(opener, pos):
    """True if the heredoc whose << is at POS on line OPENER feeds something that runs it as
    commands: its own command is a shell, ssh, eval or source (through sudo, flock, ...), or the
    command around a substitution holding it is (bash -c "$(cat <<'X'"), or a later stage of
    its pipeline is, also after the group holding it closes ({ cat <<'X'; } | bash)."""
    toks = line_tokens(opener)
    own = next((j for j, t in enumerate(toks) if t[0] == "seg" and t[2] <= pos < t[3]), None)
    if own is None:     # not reachable from normalize's openers; fail closed if it ever is
        return True
    if any(command_word(toks[own][1], inner) in RUNNERS for inner in (False, True)):
        return True
    if own and toks[own - 1][0] == "close" and not effective_command(strip_redirects(shlex_words(toks[own][1]))):
        # a heredoc on a group's redirection ( bash ) <<'X': the group's commands read it
        depth = 0
        for kind, text, _, _ in reversed(toks[:own - 1]):
            depth += (kind == "close") - (kind == "open")
            if depth < 0:
                break
            if kind == "seg" and command_word(text, False) in RUNNERS:
                return True
    enclosing = sum(1 for t in toks[:own] if t[0] == "open") - sum(1 for t in toks[:own] if t[0] == "close")
    piped, depth, left = False, 0, 0
    for kind, text, _, _ in toks[own + 1:]:
        if kind == "seg":
            if piped and command_word(text, False) in RUNNERS:
                return True
        elif kind == "open":
            depth += 1
        elif kind == "close":
            if depth:
                depth -= 1
            else:
                left, piped = left + 1, False
        elif kind == "pipe":
            piped = piped or depth == 0
        elif kind == "sep" and depth == 0:
            if left or enclosing <= 0:
                return False
            piped = False
    return False



SUBCOMMANDS = ("checkout", "restore", "reset", "switch")
CALL_SECONDS = 3
ALL_SECONDS = 10
SHOWN = 5
CONFLICTS = {"DD", "AU", "UD", "UA", "DU", "AA", "UU"}
# A word the shell rewrites before git sees it: $X, `cmd`, {a,b}, {1..3}, and the {} of xargs and find.
UNREADABLE = re.compile(r"[$`]|\{[^{}]*(?:,|\.\.)[^{}]*\}|\{\}")
# A GIT_* setting in the command hides the state, but for those that can't change what git status says.
GIT_VARIABLE = re.compile(r"GIT_(?!(?:PAGER|EDITOR|SEQUENCE_EDITOR|TERMINAL_PROMPT|TRACE\w*|AUTHOR_\w+|COMMITTER_\w+"
                          r"|SSH_COMMAND|MERGE_AUTOEDIT|OPTIONAL_LOCKS)(?:=|$))\w*(?:=|$)")
# A nested string that can't be parsed, or is too deep, is still searched for these.
RAW_GIT = re.compile(r"\bgit\b[^;&|\n]*\b(?:checkout|restore|reset\b[^;&|\n]*\s--h"
                     r"|switch\b[^;&|\n]*\s(?:-[a-zA-Z]*f|--f|--dis))")
# Quoted or escaped text (kept), or the place before a redirection glued to a word.
GLUED_REDIRECT = re.compile(r"""(\\.|'[^']*'|"(?:\\.|[^"\\])*")|(?<![\s<>&])(?<!\s\d)(?<!^\d)(?=&>|[<>])""")
ADVICE = ("To keep them, commit first, then run this as a separate command. To test a removed rule, use an "
          "overlay or a copy, never an undo. To throw edits away on purpose: git stash push -m WHY -- PATH "
          "(they can be brought back; the stash list is shared by all worktrees of this repository).")


def long_options(flags, valued=""):
    """{name: takes the next word} of the long options FLAGS and VALUED, as words."""
    return dict({name: False for name in flags.split()}, **{name: True for name in valued.split()})


# For each subcommand: its long options, and the short ones that take a value.
OPTIONS = {
    "checkout": (long_options("force ours theirs patch quiet detach track no-track merge guess overlay progress "
                              "ignore-skip-worktree-bits ignore-other-worktrees recurse-submodules pathspec-file-nul",
                              "conflict orphan pathspec-from-file unified inter-hunk-context"), "bBU"),
    "restore": (long_options("staged worktree patch quiet merge ours theirs overlay ignore-unmerged progress "
                             "ignore-skip-worktree-bits recurse-submodules pathspec-file-nul",
                             "source conflict pathspec-from-file unified inter-hunk-context"), "sU"),
    "reset": (long_options("hard soft mixed merge keep quiet refresh no-refresh patch intent-to-add "
                           "recurse-submodules pathspec-file-nul", "pathspec-from-file unified"), "U"),
    "switch": (long_options("force discard-changes detach merge quiet track no-track guess progress "
                            "ignore-other-worktrees recurse-submodules", "create force-create orphan conflict"), "cC"),
}


# Session variables that move git away from the folder it runs in.
MOVES_GIT = ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")


class Refused(Exception):
    pass


class Gone(Exception):
    """git's folder does not exist: there is nothing to lose there."""


def unread(why):
    return Refused(f"can't read the state: {why}")


class Shell:
    """What the walk knows at one point: the folder (None: unknown), whether a setting hides the
    state, whether paths are added from elsewhere (xargs, parallel), every folder visited, what was
    done to the index so far, and, after a cd to a missing folder, a 1-tuple of the folder the shell
    stays in if && stops."""

    def __init__(self, folder, deadline):
        self.folder, self.deadline = folder, deadline
        self.hidden = self.extra = False
        self.back = None
        self.visited, self.index = {folder}, set()

    def copy(self):
        other = Shell(self.folder, self.deadline)
        other.__dict__.update(self.__dict__)        # visited and index stay the same sets
        other.back = None
        return other


def nested(text, depth):
    """What the copied skip_prefixes calls with the string of env -S: it is handed back to be read."""
    return text


def session_moves_git(env):
    """True if ENV, the hook's own, makes the real git look somewhere else."""
    if any(name in env for name in MOVES_GIT) or "core.worktree" in env.get("GIT_CONFIG_PARAMETERS", "").lower():
        return True
    return "GIT_CONFIG_COUNT" in env and any(
        k.startswith("GIT_CONFIG_KEY_") and v.lower() == "core.worktree" for k, v in env.items())


def moved(folder, word):
    """The folder WORD names, seen from FOLDER; None when it can't be known."""
    if UNREADABLE.search(word) or re.search(r"[*?\[]", word):
        return None
    if word.startswith("~"):
        home = os.environ.get("HOME")
        if not home or word[1:2] not in ("", "/"):
            return None
        word = home + word[1:]
    if os.path.isabs(word):
        return word
    return None if folder is None else os.path.join(folder, word) if word else folder


def cd_target(folder, args):
    while args and args[0] in ("-L", "-P", "-e", "-@", "--"):
        args = args[1:]
    if args[:1] == ["-"]:
        return None
    to = moved(folder, args[0] if args else "~")
    return None if to is None else os.path.normpath(to)


def git(folder, shell, args, config=()):
    """(exit status, stdout, stderr) of git ARGS in FOLDER, with no GIT_* variable inherited."""
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_OPTIONAL_LOCKS="0", GIT_NO_LAZY_FETCH="1", GIT_TERMINAL_PROMPT="0", LC_ALL="C",
               GIT_CONFIG_COUNT=str(len(config)))
    for i, (key, value) in enumerate(config):
        env[f"GIT_CONFIG_KEY_{i}"], env[f"GIT_CONFIG_VALUE_{i}"] = key, value
    seconds = min(CALL_SECONDS, shell.deadline - time.monotonic())
    if seconds <= 0:
        raise unread("git took too long")
    try:
        r = subprocess.run(["git", *args], cwd=folder, env=env, stdin=subprocess.DEVNULL, capture_output=True,
                           text=True, errors="surrogateescape", timeout=seconds)
    except subprocess.TimeoutExpired:
        raise unread("git took too long") from None
    except OSError as e:
        raise unread(f"git can't be run there ({e.__class__.__name__})") from None
    return r.returncode, r.stdout, r.stderr


def failure(err):
    lines = err.strip().splitlines()
    return unread("git failed: " + (printable(lines[0]) if lines else "no message"))


def printable(text):
    return "".join(c if c.isprintable() else "?" for c in text)


def switched_off(folder, shell):
    """Config that keeps git status from running the fsmonitor or any filter."""
    rc, out, err = git(folder, shell, ["config", "-z", "--name-only", "--get-regexp", r"^filter\."])
    if rc not in (0, 1):
        raise failure(err)
    config = [("core.fsmonitor", "false")]
    for name in sorted({key[len("filter."):].rsplit(".", 1)[0] for key in out.split("\0") if key.count(".") > 1}):
        config += [(f"filter.{name}.{what}", "") for what in ("clean", "smudge", "process")]
        config.append((f"filter.{name}.required", "false"))
    return config


def status(folder, shell, paths):
    """[(XY, name)] of the tracked files git status reports, for PATHS (none: the whole tree)."""
    args = ["status", "--porcelain=v1", "-z", "--untracked-files=no", "--no-renames", "--ignore-submodules=all"]
    if paths:
        # git's own patterns match whole file names; the shell's can name a folder, so both are asked
        named_by_shell = [n for p in paths if re.search(r"[*?\[]", p)
                          for n in glob.glob(os.path.join(glob.escape(folder), p.replace("[^", "[!")))]
        args += ["--", *paths, *named_by_shell]
    rc, out, err = git(folder, shell, args, switched_off(folder, shell))
    if rc != 0:
        raise failure(err)
    return [(entry[:2], entry[3:]) for entry in out.split("\0") if entry]


def lost(xy, both, settling):
    """True if a file in state XY holds an edit the command overwrites: in the work tree, or with
    BOTH in the index too. A deletion is no edit."""
    if xy in CONFLICTS:
        return not settling
    return any(c not in " D" for c in (xy if both else xy[1]))


def options(sub, args):
    """(the option names in ARGS, the words before --, the words after it or None)."""
    long, short_valued = OPTIONS[sub]
    flags, before, i = set(), [], 0
    while i < len(args):
        a = args[i]
        i += 1
        if a == "--":
            return flags, before, args[i:]
        if a.startswith("--"):
            name, eq, _ = a[2:].partition("=")
            names = [name] if name in long else [o for o in long if o.startswith(name)]
            flags.update(names)
            if not eq and names and all(long[o] for o in names):
                i += 1
        elif a.startswith("-") and len(a) > 1:
            for k, ch in enumerate(a[1:], 1):
                flags.add(ch)
                if ch in short_valued:
                    i += 1 if k == len(a) - 1 else 0
                    break
        else:
            before.append(a)
    return flags, before, None


def named(paths, both):
    """(both, paths) for git status; paths None when any of PATHS can't be read."""
    if any(UNREADABLE.search(p) for p in paths):
        return True, None
    home = os.environ.get("HOME", "~")
    return both, [home + p[1:] if p == "~" or p.startswith("~/") else p for p in paths]


def plan(sub, args, extra, is_tree):
    """What `git SUB ARGS` overwrites: None, or (staged edits too, paths, --ours/--theirs). Paths
    empty is the whole tree; None is a tree to look at whole because the paths can't be read."""
    flags, before, after = options(sub, args)
    patch = flags & {"p", "patch"}
    if sub == "reset":
        return (True, [], False) if "hard" in flags else None
    if sub == "switch":
        return (True, [], False) if flags & {"f", "force", "discard-changes"} else None
    unlisted = extra or "pathspec-from-file" in flags
    if sub == "restore":
        staged = flags & {"S", "staged"}
        if staged and not flags & {"W", "worktree"}:
            return None
        paths = before + (after or [])
        if unlisted:
            return True, None, False
        if paths:
            return (*named(paths, bool(staged)), False)
        return (bool(staged), [], False) if patch else None
    settling, forced = bool(flags & {"2", "3", "ours", "theirs"}), flags & {"f", "force"}
    branching = flags & {"b", "B", "d", "t", "orphan", "detach", "track"} and not patch
    if unlisted:
        return None if branching else (True, None, settling)
    tree, paths = None, []
    if after is not None:
        tree, paths = (before[0] if before else None), after
    elif not branching and before:
        if UNREADABLE.search(before[0]):
            return True, None, settling
        # with -f a name git doesn't know may be a branch of the remote's, or made earlier in the command
        if before[0] == "-" or forced and len(before) == 1 or is_tree(before[0]):
            tree, paths = before[0], before[1:]
        else:
            paths = before
    if paths:
        return (*named(paths, tree is not None), settling)
    if patch:
        return tree is not None or bool(before), [], settling
    return (True, [], settling) if forced else None


def git_command(shell, args, dirs):
    """Judge `git ARGS`; DIRS are the folders env -C named."""
    i, dirs = 0, list(dirs)
    hidden = shell.hidden
    while i < len(args) and args[i].startswith("-"):
        option, eq, value = args[i].partition("=")
        if not eq:
            value = args[i + 1] if i + 1 < len(args) else ""
        if args[i] == "-C":
            dirs.append(value)
        if option in ("--git-dir", "--work-tree"):
            hidden = True
        if option in ("-c", "--config-env"):
            if option == "-c" and eq:       # not a form git takes
                value = ""
            hidden = hidden or value.lower().startswith("core.worktree")
        i += 2 if args[i] in GIT_ARG_OPTS else 1
    if i >= len(args) or args[i] not in SUBCOMMANDS:
        return
    sub = args[i]

    def where():
        if hidden:
            raise unread("a GIT_* variable, --git-dir, --work-tree or core.worktree is set in the command")
        if session_moves_git(os.environ):
            raise unread("the session has GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE, GIT_COMMON_DIR or "
                         "core.worktree set")
        folder = shell.folder
        for d in dirs:
            folder = moved(folder, d)
        if folder is None:
            raise unread("the folder can't be read")
        if not os.path.exists(folder):
            raise Gone
        return folder

    def is_tree(name):
        ask = ["rev-parse", "--verify", "--quiet", "--end-of-options", name + "^{tree}"]
        return git(where(), shell, ask)[0] == 0

    try:
        found = plan(sub, args[i + 1:], shell.extra, is_tree)
        if not found:
            if sub in ("reset", "restore"):     # a staged edit is an unstaged one from here on
                shell.index.add("unstaged")
            return
        both, paths, settling = found
        both = both or "unstaged" in shell.index
        entries = status(where(), shell, paths)
    except Gone:
        return
    edited = [printable(name) for xy, name in entries if lost(xy, both, settling)]
    if not edited:
        return
    names = ", ".join(edited[:SHOWN]) + (f" and {len(edited) - SHOWN} more" if len(edited) > SHOWN else "")
    if paths is None:
        raise Refused(f"git {sub}: the paths can't be read and the tree has uncommitted edits in {names}. {ADVICE}")
    raise Refused(f"git {sub} would overwrite uncommitted edits in {names}. {ADVICE}")


def env_folders(prefix):
    """The folders env -C names among the words before a command."""
    out = []
    if any(base(w) == "env" for w in prefix):
        for k, w in enumerate(prefix):
            if w in ("-C", "--chdir") and k + 1 < len(prefix):
                out.append(prefix[k + 1])
            elif w.startswith("--chdir="):
                out.append(w.split("=", 1)[1])
            elif w.startswith("-C") and len(w) > 2:
                out.append(w[2:])
    return out


def here_strings(words):
    """The strings <<< feeds to the command WORDS."""
    out = []
    for k, w in enumerate(words):
        m = re.fullmatch(r"<<<(.*)", w, re.S)
        if m:
            out.append(m.group(1) or "".join(words[k + 1:k + 2]))
    return out


def command(shell, words, depth, fed=()):
    """Judge one simple command (WORDS, no separators or redirections), and follow its cd. FED are
    its here-strings."""
    i, string = skip_prefixes(words, 0)
    prefix = words[:i]
    dirs = env_folders(prefix)
    assigned = any(GIT_VARIABLE.match(w) for w in prefix)
    here = shell.copy()
    here.hidden = shell.hidden or assigned
    if string is None and i >= len(words):
        shell.hidden = here.hidden          # GIT_DIR=x on its own stays
        return
    name, args = (base(words[i]), words[i + 1:]) if string is None else ("", [])
    if name == "git":
        git_command(here, args, dirs)
        return
    for d in dirs:
        here.folder = moved(here.folder, d)
    if fed and effective_command(words) in SHELLS:
        for t in fed:
            read(t, here.copy(), depth + 1)
    if string is not None:
        read(string, here, depth + 1)
    elif name in SETS_VARIABLES:
        shell.hidden = shell.hidden or any(GIT_VARIABLE.match(a) for a in args)
    elif name in ("cd", "pushd", "popd"):
        to = cd_target(shell.folder, args) if name == "cd" else None
        if shell.back:      # it may or may not have run, so after the chain the shell may be in either place
            shell.back = (None,)
        elif to is not None and not os.path.isdir(to):
            shell.back = (shell.folder,)
        shell.folder = to
        shell.visited.add(shell.folder)
    elif name == "xargs":
        here.extra = True
        rest = xargs_command(args)
        if rest:
            command(here, rest, depth)
    elif name == "find":
        find_command(here, args, depth)
    elif name in SHELLS:
        for j, a in enumerate(args):
            if re.fullmatch(r"-[A-Za-z]*c[A-Za-z]*", a) and j + 1 < len(args):
                k = j + 1
                while k < len(args) - 1 and args[k].startswith("-"):
                    k += 1
                read(args[k], here, depth + 1)
                break
    elif name == "eval":
        read(" ".join(args), shell, depth + 1)        # in this shell: its cd stays
    elif name == "flock":
        string, rest = flock_parts(args)
        if string is not None:
            read(string, here, depth + 1)
        elif rest:
            command(here, rest, depth)
    elif name == "watch":
        read(" ".join(watch_parts(args)), here, depth + 1)
    elif name == "parallel":
        rest = parallel_parts(args)
        if rest[:1] in ([":::"], ["::::"]):
            for a in rest[1:]:
                read(a, here.copy(), depth + 1)
        else:
            end = next((k for k, w in enumerate(rest) if w in (":::", "::::")), len(rest))
            here.extra = True
            read(" ".join(rest[:end]), here, depth + 1)


def find_command(shell, args, depth):
    i = 0
    while i < len(args):
        w = args[i]
        i += 1
        if w in FIND_PATTERN_TESTS:
            i += 1
        elif w in FIND_EXEC:
            end = i
            while end < len(args) and args[end] not in (";", "+"):
                end += 1
            here = shell.copy()
            if w.endswith("dir"):
                here.folder = None
            if args[i:end]:
                command(here, args[i:end], depth)
            i = end + 1


def operator(tokens, k):
    """The separator at K: ;, &, && or ||; for a new line after one of the others, that one."""
    while k and tokens[k][:2] == ("sep", ";") and tokens[k - 1][0] == "sep":
        k -= 1
    return tokens[k][1]


def separated(text):
    """TEXT with each new line that is outside quotes made a ; separator."""
    quotes, i, out = [""], 0, list(text)        # one quote state for each ( or $( still open
    while i < len(text):
        c, quote = text[i], quotes[-1]
        if quote == "'":
            quotes[-1] = "" if c == "'" else "'"
        elif c == "\\":
            i += 1
        elif text.startswith("$(", i) or c == "(" and not quote:
            quotes.append("")
            i += c == "$"
        elif quote:
            quotes[-1] = "" if c == '"' else quote
        elif c in "'\"":
            quotes[-1] = c
        elif c == ")" and len(quotes) > 1:
            quotes.pop()
        elif c == "\n":
            out[i] = " ; "
        i += 1
    return "".join(out)


PAIRS = {")": "(", "}": "{"}


def walk(text, shell, depth):
    """Judge each command of TEXT in order, keeping the folder as the shell would."""
    tokens, stack = line_tokens(text), []
    start = (shell.folder, shell.hidden, shell.back)        # where the list being read began
    for k, (kind, piece, _, _) in enumerate(tokens):
        if kind == "open":
            stack.append((piece, start, (shell.folder, shell.hidden, shell.back)))
            if piece == "(":
                shell.back = None
            start = (shell.folder, shell.hidden, shell.back)
        elif kind == "close" and any(o[0] == PAIRS[piece] for o in stack):
            while stack[-1][0] != PAIRS[piece]:     # a { that was only a word
                stack.pop()
            opened, start, before = stack.pop()
            if opened == "(":
                shell.folder, shell.hidden, shell.back = before
        elif kind == "sep":
            joined = operator(tokens, k)
            if joined == "&":       # the whole list ran in a shell of its own
                shell.folder, shell.hidden, shell.back = start
            elif shell.back and joined != "&&":
                shell.folder, shell.back = shell.back[0], None
            if joined not in ("&&", "||"):
                start = (shell.folder, shell.hidden, shell.back)
        elif kind == "seg":
            raw = shlex_words(GLUED_REDIRECT.sub(lambda m: m.group(1) or " ", piece))
            words = strip_redirects(raw)
            # in a pipeline it runs in its own shell: its cd does not last
            apart = k and tokens[k - 1][0] == "pipe" or tokens[k + 1][0] == "pipe"
            if words:
                command(shell.copy() if apart else shell, words, depth, here_strings(raw))


def elsewhere(text, shell, depth):
    """Judge TEXT, a substitution or a heredoc body, in every folder the command visits."""
    for folder in list(shell.visited):
        here = shell.copy()
        here.folder = folder
        read(text, here, depth + 1)


def read(text, shell, depth):
    """Judge the command TEXT; raises Refused."""
    if depth > MAX_DEPTH:
        if RAW_GIT.search(text):
            raise unread("a command nested deeper than the hook follows")
        return
    bodies = []
    text = normalize(text, bodies=bodies)
    try:
        lexer = shlex.shlex(separated(text), posix=True, punctuation_chars=";&|()")
        lexer.whitespace_split = True
        lexer.commenters = ""
        list(lexer)
    except ValueError:
        bare = re.sub(r"[\\'\"]", "", "\n".join([text, *(body for body, *_ in bodies)]))
        if depth == 0 and re.search(r"\bgit\b", bare):
            raise unread("a command that can't be parsed") from None
        if RAW_GIT.search(bare):
            raise unread("a nested command that can't be parsed") from None
        return
    subs = substitutions(text)
    for sub in subs:        # judged apart; where one stood is a word that can't be read
        for form in (f"$({sub})", f"`{sub}`"):
            if form in text:
                text = text.replace(form, "$SUB", 1)
                break
    walk(separated(text), shell, depth)
    for sub in subs:
        elsewhere(sub, shell, depth)
    for body, opener, quoted, pos in bodies:
        if runs_body(opener, pos):
            if command_word(opener[:pos], False) != "ssh":      # another machine's state
                elsewhere(body, shell, depth)
        elif not quoted:
            for sub in substitutions(body, quotes=False):
                elsewhere(sub, shell, depth)


def judge(text, cwd):
    """Why the command TEXT, run from CWD, is refused; None when it passes."""
    folder = cwd if isinstance(cwd, str) and os.path.isabs(cwd) else None
    try:
        read(text, Shell(folder, time.monotonic() + ALL_SECONDS), 0)
    except Refused as e:
        return f"dirty guard: refused: {e}"
    return None


def install_hook(argv):
    yes = "--yes" in argv
    rest = [a for a in argv if a != "--yes"]
    if len(rest) > 1 or any(a.startswith("-") for a in rest):
        print("usage: dirty-guard-hook.py --install [--yes] [SETTINGS]", file=sys.stderr)
        return 64
    path = rest[0] if rest else os.path.expanduser("~/.claude/settings.json")
    me = os.path.realpath(__file__)
    line = f"python3 {shlex.quote(me)}"
    try:
        with open(path) as f:
            settings = json.load(f)
    except FileNotFoundError:
        settings = {}
    except (OSError, ValueError) as e:
        print(f"dirty-guard-hook: can't read {path} ({e.__class__.__name__})", file=sys.stderr)
        return 1
    if not isinstance(settings, dict) or not isinstance(settings.get("hooks", {}), dict):
        print(f"dirty-guard-hook: {path} isn't a settings object", file=sys.stderr)
        return 1
    pre = settings.setdefault("hooks", {}).setdefault("PreToolUse", [])
    if not isinstance(pre, list):
        print(f"dirty-guard-hook: hooks.PreToolUse in {path} isn't a list", file=sys.stderr)
        return 1
    if any(h.get("command") == line for e in pre if isinstance(e, dict) and isinstance(e.get("hooks"), list)
           for h in e["hooks"] if isinstance(h, dict)):
        print(f"already installed in {path}")
        return 0
    pre.append({"matcher": "Bash", "hooks": [{"type": "command", "command": line}]})
    print(f"add a PreToolUse Bash hook to {path}: {line}")
    if not yes:
        print("(dry run: nothing changed; --yes to do it)")
        return 0
    target = os.path.realpath(path)         # a linked settings file stays a link
    if not os.path.isdir(os.path.dirname(target)):
        print(f"dirty-guard-hook: there is no folder {os.path.dirname(target)}", file=sys.stderr)
        return 1
    if os.path.exists(path):
        shutil.copy2(path, path + ".bak-dirty-guard")
    mode = stat.S_IMODE(os.stat(path).st_mode) if os.path.exists(path) else 0o600
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(target), prefix=".settings-")     # made 0600
    os.fchmod(fd, mode)
    with os.fdopen(fd, "w") as f:
        json.dump(settings, f, indent=2)
        f.write("\n")
    os.replace(tmp, target)
    print("installed")
    return 0


def main():
    if sys.argv[1:2] == ["--install"]:
        return install_hook(sys.argv[2:])
    try:
        event = json.loads(sys.stdin.read())
        if event.get("tool_name") != "Bash":
            return 0
        text = event["tool_input"]["command"]
        if not isinstance(text, str):
            raise TypeError
    except (ValueError, KeyError, TypeError, AttributeError):
        print("dirty guard: refused: the hook input can't be read", file=sys.stderr)
        return 2
    try:
        reason = judge(text, event.get("cwd"))
    except Exception as e:  # noqa: BLE001 - any failure in the check refuses rather than allows
        print(f"dirty guard: refused: the check failed ({e.__class__.__name__})", file=sys.stderr)
        return 2
    if reason:
        print(reason, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
