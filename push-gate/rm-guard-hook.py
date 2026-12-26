#!/usr/bin/env python3
"""rm-guard-hook.py: a Claude Code PreToolUse hook (matcher Bash) that refuses a recursive delete.
The crew rule is "archive, never delete": move it aside instead.

Refused, in any case, through quoting, prefixes, $(...), backticks, subshells, pipelines, lists
(&&, ||, ;) and any word that is itself a command (bash -c "...", ssh host '...', eval ...):
  rm with -r, -R or --recursive among its options: any short cluster (-rf, -fr, -Rf, -rfv), the
      long form and the abbreviations GNU rm accepts (--rec, --r); GNU rm takes options after
      the paths too (rm x -r). After -- every word is a path, so `rm -- -r` passes.
  the same through sudo, env (and VAR=x prefixes), command, nice, nohup, time, timeout, exec,
      xargs (-0, -I{}, -n1, ...), and find -exec / -execdir / -ok / -okdir rm -r ... {} + or \\;
  find ... -delete
  a path-qualified or escaped rm: /bin/rm -rf, \\rm -rf, "rm" -rf
  git clean with -d among its short options, in any cluster (-d, -fd, -fdx, -xdf), also behind
      git -C dir and git -c k=v; not when -n or --dry-run is present (git clean -n -d passes)
Only command words count. Text that mentions these forms is data and passes: grep "rm -rf" f,
echo 'rm -r x', git commit -m "rm -rf old dir", gh pr create --body "... rm -rf ...", and a
heredoc message (git commit -F - <<'X', -m "$(cat <<'X', gh --body "$(cat <<'X"). A $(...) or
backtick outside single quotes is a command, even inside a message.

It reads the command the way bash would, as no-bypass-hook.py does (the reading code below is
copied from it, which is left untouched): a backslash-newline joins lines, a # that starts a word
starts a comment, and $'...' is decoded. A heredoc's body is checked as a command only when the
heredoc feeds something that runs it: its command is a shell (sh, bash, zsh, ...), ssh, eval,
source or . (also behind sudo, flock, watch and the like), or its pipeline (also after a { } or
( ) group holding it, and through |&) ends in one (cat <<'X' | bash), or it is the command string
of such a one (bash -c "$(cat <<'X'"); with several heredocs on a line each is matched to its own
command. xargs is not one: its command words are read. Any other heredoc body is data
(cat > f.sh <<'X', tee f <<'X'), and so is a message's; but an unquoted heredoc's $(...) and
backticks are expanded by the shell, so those are read as commands. The command is split into
words (shlex) and each simple command read: its prefixes skipped, then rm, git, find, xargs, a
shell's -c string,
eval's arguments and ssh's remote command checked (the last three read again as commands).
Nesting deeper than three levels is refused. A command that can't be parsed is refused; a
nested string that can't be parsed (prose: "it's") is searched as plain text for the forms.
Input that can't be read is refused.

Threat model: a guard against habit, not against a determined actor. Out of scope:
  a variable that hides the flag or the name ($F, $RM), a script file that deletes, python
  shutil.rmtree or os.removedirs, perl, ruby or other programs that delete, an alias or a shell
  function defined elsewhere, text piped into a shell (echo 'rm -rf x' | bash), a heredoc into a
  loop body (while read l; do bash; done <<'X'), a heredoc fed to python, perl or another
  interpreter, git rm -r (it removes tracked files, which git can
  restore), git clean without -d, rmdir, and unlink.

Exit 0 = allowed, 2 = refused (the reason on stderr, which Claude Code shows the session); any
error in the hook itself also refuses.

  rm-guard-hook.py --install [--yes] [SETTINGS]   add this hook to SETTINGS (default
      ~/.claude/settings.json) as a PreToolUse Bash hook beside any already there, once;
      dry run without --yes; with --yes a backup goes to SETTINGS.bak-rm-guard first.
      Exit 0 = done or dry run, 1 = SETTINGS isn't a JSON object or its hooks.PreToolUse isn't a
      list, 64 = usage. The path in the installed command is shell-quoted.
"""
import json
import os
import re
import shlex
import shutil
import sys

MOVE_ASIDE = 'Move it aside instead: mv -n PATH "$ARCHIVE/$(date -u +%Y%m%dT%H%M%SZ)-NAME"'
REASON = "rm guard: {what} refused (archive, never delete). " + MOVE_ASIDE
RECURSIVE = "recursive delete"
GIT_CLEAN = "git clean -d"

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


def normalize(command, drop_heredocs=True, bodies=None):
    """COMMAND as bash reads it: line continuations joined, comments dropped, $'...' decoded and
    quoted again. With DROP_HEREDOCS every heredoc body is taken out: a message's (git commit -m
    "$(cat <<'X' ...", -F -, gh --body) is data and dropped, unless it is unquoted and runs a
    command; any other is a command (bash <<X, ssh host <<X) and goes to BODIES, to be checked."""
    out, stack, depth, heredocs = [], ["sh"], [0], []
    i, n = 0, len(command)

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
        elif command.startswith("<<", i) and not command.startswith("<<<", i):
            m = HEREDOC.match(command, i)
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
                depth[-1] += 1
            elif c == ")":
                depth[-1] -= 1
                if depth[-1] < 0 and len(stack) > 1:
                    stack.pop()
                    depth.pop()
            out.append(c)
            i += 1
    return "".join(out)


SEPARATOR = re.compile(r"[;&|()]+")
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
SSH_ARG_OPTS = set("BbcDEeFIiJLlmOopQRSWw")
FIND_EXEC = {"-exec", "-execdir", "-ok", "-okdir"}
# find tests whose next word is a pattern or name, never an action.
FIND_PATTERN_TESTS = {"-name", "-iname", "-path", "-ipath", "-wholename", "-iwholename", "-regex", "-iregex",
                      "-lname", "-ilname"}
# A nested string that can't be parsed (prose, a heredoc body) is still searched for these.
RAW_RISK = re.compile(r"\brm\s+(?:-\S+\s+)*-(?:[a-z]*r|-rec)|\bgit\s+(?:-\S+\s+)*clean\s+(?:-\S+\s+)*-[a-z]*d"
                      r"|\bfind\b.*\s-delete\b", re.S | re.I)


def base(word):
    """The command name of WORD: its last path component (quotes and backslashes are gone already)."""
    return word.rsplit("/", 1)[-1]


def rm_recursive(args):
    """True if rm's ARGS hold -r, -R or --recursive (or an abbreviation) before any --."""
    for a in args:
        if a == "--":
            return False
        if a.startswith("--"):
            opt = a.split("=", 1)[0]
            if len(opt) >= 3 and "--recursive".startswith(opt):
                return True
        elif a.startswith("-") and len(a) > 1 and re.search("[rR]", a[1:]):
            return True
    return False


def git_clean_dirs(args):
    """True if git clean's ARGS (after `clean`) include -d in a short cluster and no -n or
    --dry-run (nor an abbreviation git accepts, --dry)."""
    dirs = dry = False
    i = 0
    while i < len(args):
        a = args[i]
        i += 1
        if a == "--":
            break
        if a.startswith("--"):
            opt = a.split("=", 1)[0]
            if len(opt) >= 4 and "--dry-run".startswith(opt):
                dry = True
        elif a.startswith("-") and len(a) > 1:
            for k, ch in enumerate(a[1:], 1):
                if ch == "e":       # -e PATTERN: the rest of the cluster, or the next word, is the pattern
                    i += 1 if k == len(a) - 1 else 0
                    break
                dirs = dirs or ch == "d"
                dry = dry or ch == "n"
    return dirs and not dry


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


def nested(text, depth):
    """A finding in TEXT read again as a command, one level deeper."""
    if depth >= MAX_DEPTH:
        return "a command nested deeper than the hook follows"
    return finding_in(text, depth + 1)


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


def simple_command(words, depth):
    """What in one simple command (WORDS, no separators) is refused, or None."""
    i, found = skip_prefixes(words, depth)
    if found:
        return found
    if i >= len(words):
        return None
    name, args = base(words[i]), words[i + 1:]
    if name == "rm":
        return RECURSIVE if rm_recursive(args) else None
    if name == "git":
        j = 0
        while j < len(args) and args[j].startswith("-"):
            j += 2 if args[j] in GIT_ARG_OPTS else 1
        if j < len(args) and args[j] == "clean" and git_clean_dirs(args[j + 1:]):
            return GIT_CLEAN
        return None
    if name == "find" or name in FIND_EXEC or name == "-delete":
        return find_finding(words[i:], depth)
    if name == "xargs":
        cmd = xargs_command(args)
        if cmd and (" " in cmd[0] or "\t" in cmd[0]):
            found = nested(cmd[0], depth)
            if found:
                return found
        return simple_command(cmd, depth) if cmd else None
    if name in SHELLS:
        for j, a in enumerate(args):
            if re.fullmatch(r"-[A-Za-z]*c[A-Za-z]*", a) and j + 1 < len(args):
                k = j + 1
                while k < len(args) - 1 and args[k].startswith("-"):   # -c -- 'cmd', -c -x 'cmd'
                    k += 1
                return nested(args[k], depth)
        return None
    if name == "eval":
        return nested(" ".join(args), depth) if args else None
    if name == "ssh":
        j, host = 0, False
        while j < len(args):           # options, the host, then options and -- again
            if args[j].startswith("-") and args[j] != "-":
                j += 2 if len(args[j]) == 2 and args[j][1] in SSH_ARG_OPTS else 1
            elif not host:
                host, j = True, j + 1
            else:
                break
        rest = args[j:]
        return nested(" ".join(rest), depth) if rest else None
    if name == "flock":
        string, rest = flock_parts(args)
        if string is not None:
            return nested(string, depth)
        return simple_command(rest, depth) if rest else None
    if name == "watch":
        rest = watch_parts(args)
        return nested(" ".join(rest), depth) if rest else None
    if name == "parallel":
        rest = parallel_parts(args)
        if rest and rest[0] == ":::":      # no command: each argument is one
            for a in rest[1:]:
                found = nested(a, depth)
                if found:
                    return found
            return None
        # what follows ::: is appended to the command, so it is read as part of it
        return nested(" ".join(rest), depth) if rest else None
    return None


def find_finding(words, depth):
    """What in a find command (WORDS from find, or from a -exec or -delete that a quoted ';' cut
    off the find) is refused."""
    i = 1 if base(words[0]) == "find" else 0
    while i < len(words):
        w = words[i]
        i += 1
        if w in FIND_PATTERN_TESTS:
            i += 1                  # the next word is a pattern, whatever it looks like
        elif w == "-delete":
            return RECURSIVE
        elif w in FIND_EXEC:
            end = i
            while end < len(words) and words[end] != "+":
                end += 1
            found = simple_command(words[i:end], depth)
            if found:
                return found
            i = end + 1
    return None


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


def finding_in_words(words, depth):
    """What in WORDS is refused, or None: each simple command (a separator ends one) is read."""
    segment = []
    for w in words + [";"]:
        if SEPARATOR.fullmatch(w):
            if segment:
                found = simple_command(segment, depth)
                if found:
                    return found
            segment = []
        else:
            segment.append(w)
    return None


def finding_in(command, depth=0):
    bodies = []
    text = normalize(command, bodies=bodies)
    try:
        # A newline ends a command, as ; does; a comment is gone already, so # is a plain
        # character here (shlex would take it anywhere).
        lexer = shlex.shlex(text.replace("\n", " ; "), posix=True, punctuation_chars=";&|()")
        lexer.whitespace_split = True
        lexer.commenters = ""
        words = list(lexer)
    except ValueError:
        # The command itself is refused rather than guessed at. A nested string (or a heredoc
        # body) that can't be parsed may be prose ("it's"), so it is searched as plain text.
        if depth == 0:
            return "a command that can't be parsed"
        m = RAW_RISK.search(re.sub(r"[\\'\"]", "", text))
        return f"a nested command that can't be parsed, holding {m.group(0)!r}" if m else None
    found = finding_in_words(words, depth)
    for sub in substitutions(text):
        found = found or nested(sub, depth)
    for body, opener, quoted, pos in bodies:
        if runs_body(opener, pos):
            found = found or nested(body, depth)
        elif not quoted:
            for sub in substitutions(body, quotes=False):
                found = found or nested(sub, depth)
    return found


def install(argv):
    yes = "--yes" in argv
    rest = [a for a in argv if a != "--yes"]
    if len(rest) > 1 or any(a.startswith("-") for a in rest):
        print("usage: rm-guard-hook.py --install [--yes] [SETTINGS]", file=sys.stderr)
        return 64
    path = rest[0] if rest else os.path.expanduser("~/.claude/settings.json")
    me = os.path.realpath(__file__)
    command = f"python3 {shlex.quote(me)}"
    try:
        with open(path) as f:
            settings = json.load(f)
    except FileNotFoundError:
        settings = {}
    except (OSError, ValueError) as e:
        print(f"rm-guard-hook: can't read {path} ({e.__class__.__name__})", file=sys.stderr)
        return 1
    if not isinstance(settings, dict) or not isinstance(settings.get("hooks", {}), dict):
        print(f"rm-guard-hook: {path} isn't a settings object", file=sys.stderr)
        return 1
    pre = settings.setdefault("hooks", {}).setdefault("PreToolUse", [])
    if not isinstance(pre, list):
        print(f"rm-guard-hook: hooks.PreToolUse in {path} isn't a list", file=sys.stderr)
        return 1
    if any(h.get("command") == command for e in pre if isinstance(e, dict) and isinstance(e.get("hooks"), list)
           for h in e["hooks"] if isinstance(h, dict)):
        print(f"already installed in {path}")
        return 0
    pre.append({"matcher": "Bash", "hooks": [{"type": "command", "command": command}]})
    print(f"add a PreToolUse Bash hook to {path}: {command}")
    if not yes:
        print("(dry run: nothing changed; --yes to do it)")
        return 0
    if os.path.exists(path):
        shutil.copy2(path, path + ".bak-rm-guard")
    tmp = path + ".new"
    with open(tmp, "w") as f:
        json.dump(settings, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)
    print("installed")
    return 0


def main():
    if sys.argv[1:2] == ["--install"]:
        return install(sys.argv[2:])
    try:
        event = json.load(sys.stdin)
        if event.get("tool_name") != "Bash":
            return 0
        command = event["tool_input"]["command"]
        if not isinstance(command, str):
            raise TypeError
    except (ValueError, KeyError, TypeError, AttributeError):
        print("rm guard: refused: the hook input can't be read", file=sys.stderr)
        return 2
    try:
        what = finding_in(command)
    except Exception as e:  # noqa: BLE001 - any failure in the check refuses rather than allows
        print(f"rm guard: refused: the check failed ({e.__class__.__name__})", file=sys.stderr)
        return 2
    if what:
        print(REASON.format(what=what), file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
