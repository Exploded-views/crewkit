#!/usr/bin/env python3
"""no-bypass-hook.py: a Claude Code PreToolUse hook (matcher Bash) that refuses a command which
would skip git's hooks, and with them the push gate and the pre-commit scrub.

Refused, in any case, through quoting, env, $(...), backticks, subshells and any word that is
itself a command (bash -c "...", ssh host '...'):
  -c core.hooksPath=... and -c include.path= / includeIf.* (git -c, -c<key>, --config-env and
      its abbreviations), the same keys in GIT_CONFIG_PARAMETERS or GIT_CONFIG_KEY_<n>
  git config <those keys> <value>, --unset / --unset-all / unset of them, and --remove-section /
      --rename-section of core, include or includeIf (reading them, --get or --list, passes)
  an alias (-c alias.*, --config-env alias.*, git config alias.*) whose command is refused here
  --no-verify and any abbreviation git accepts for it (--no-veri), and -n in git commit's and
      git am's short flags (git push -n is --dry-run, and -n on merge, rebase and pull is no
      diffstat; those pass), also by their dashed names (git-am, git-commit, by path or from git
      --exec-path, where the name is a command, also after a prefix and its option's value, nice
      -n 5 git-commit, and not only an argument: grep git-am -rn . passes),
      through an alias set with -c on the same command line (-c alias.c=commit, then c -n; the
      value unquoted as git does, git's own options at its front skipped, and for a shell alias,
      !git commit "$@"; git status, git am or commit if it runs either anywhere, else the last
      git subcommand it runs, as it gets the call's arguments), after a git
      option's value (--attr-source <tree>), after a substitution or subshell (git am $(cat list)
      -n: its ) goes back to the command around it, but not a quoted ")" or a case pattern's) and
      after a substitution stuck to the flag's front ("$(true)"-n is -n)
  GIT_CONFIG_GLOBAL, GIT_CONFIG_SYSTEM, GIT_CONFIG, GIT_CONFIG_NOSYSTEM, HOME, XDG_CONFIG_HOME or
      pre-commit's SKIP set (or env -i / env -u) for a command that runs git
  git commit-tree, send-pack and http-push (a commit or a push with no hooks), and any dashed
      name (git-config, git-commit-tree) read as git's subcommand
  a write (>, >>, tee, sed -i, perl -i) to .gitconfig, .git/config, git/config or
      config.worktree when the command mentions hooksPath or [include
The command is read the way bash would: a backslash-newline joins lines, a # that starts a word
starts a comment, and $'...' is decoded. A heredoc's body is checked as a command of its own
(bash <<'X', ssh host <<'X'), except a message's: git commit/tag/notes/merge -m "$(cat <<'X'",
-F - <<'X', or gh --body "$(cat <<'X'", with no other $( before it and nothing after the
delimiter on its line; a variable set on the heredoc's line counts for its body. It is
then split into words (shlex; a ; & | ( ) inside quotes or after a backslash is a word, not
an operator), and every word holding whitespace is split again, except a
message of git commit/tag/notes/merge (-m, -am, -F, --message) or gh (--body, --title, -b, -t)
as the command itself, so a message that mentions these forms isn't refused; an argument of
bash -c, ssh, eval or xargs is split whatever flag comes before it. A command that can't be
parsed is refused. A word inside it that can't be parsed is refused if it holds a shell
metacharacter (\\ $ ` ; & | < > ( )) and could run git: it names git (quotes and backslashes
taken out) or holds $, `, a glob or a brace (which could build the name). Otherwise, like a heredoc body that
can't be parsed (prose: "it's (x)"), it is searched as plain text, without quotes and
backslashes, for these forms.
Nesting deeper than three levels is refused.
Input that can't be read is refused. A variable that hides a flag ($X), and an alias defined in a
config file (git config alias.c commit, then git c -n), can't be seen here: this is a guard against
habit, and the push gate is what enforces.

Exit 0 = allowed, 2 = refused (the reason on stderr, which Claude Code shows the session); any
error in the hook itself also refuses.

  no-bypass-hook.py --install [--yes] [SETTINGS]   add this hook to SETTINGS (default
      ~/.claude/settings.json) as a PreToolUse Bash hook beside any already there (rtk's), once;
      dry run without --yes; with --yes a backup goes to SETTINGS.bak-no-bypass first.
      Exit 0 = done or dry run, 1 = SETTINGS isn't a JSON object, 64 = usage.
"""
import json
import os
import re
import shlex
import shutil
import sys

REASON = ("no-bypass-hook: refused: this command skips git's hooks (the push gate and the "
          "pre-commit scrub) via {what}. Run git without it. Only the owner may bypass a gate, "
          "by running the command themselves.")
HOOKSPATH = "core.hookspath"


# Config keys that set where git finds its hooks, directly or by including another config file,
# and the sections that hold them.
HOOK_KEYS = (HOOKSPATH, "include.path", "includeif.")
HOOK_SECTIONS = ("core", "include", "includeif")
# A message is data only as an argument of git's commands that take one, or of gh.
MESSAGE_SUBS = {"commit", "tag", "notes", "merge"}
GIT_MESSAGE_FLAGS = {"-m", "--message", "-F", "--file"}
GH_MESSAGE_FLAGS = {"-b", "-t", "-F", "--body", "--title", "--body-file"}
# The line before a heredoc's << that makes its body a message: git commit/tag/notes/merge (or
# gh) as the command, and -m "$(cat or -F - (gh: --body "$(cat ...) just before it, with no other
# $( or ` between (so the -m is git's own, not that of a command inside a substitution).
# In the options before the subcommand every word has one reading, so a long run of them can't backtrack:
# a word starting with - is a plain option, and a value flag (-C, --git-dir, ...) takes the next word as
# its value only when that word does not start with - (or is a lone -), as a value starting with - is a
# plain option on its own anyway.
GIT_MESSAGE_LINE = re.compile(
    r"\s*(?:[A-Za-z_]\w*=[^\s$`]*\s+)*(?:(?:sudo|env|command|nice|nohup|time)\s+)*(?:[^\s$`]*/)?git"
    r"(?:\s+-[^\s$`]+|\s+(?:-[Cc]|--git-dir|--work-tree|--namespace|--attr-source)\s+(?:[^\s$`-][^\s$`]*|-))*"
    r"\s+(?:commit|tag|notes|merge)(?=\s)"
    r"(?:(?!\$\(|`).)*(?:\s(?:-[A-Za-z]*m|--message)[=\s]*\"?\$\(\s*cat|\s(?:-[A-Za-z]*F|--file)[=\s]*(?:-|\"?\$\(\s*cat))\s*$")
GH_MESSAGE_LINE = re.compile(
    r"\s*(?:[^\s$`]*/)?gh\s(?:(?!\$\(|`).)*\s(?:-[bt]|--body|--title)[=\s]*\"?\$\(\s*cat\s*$")
# What a nested word that can't be parsed is still searched for, as plain text.
RAW_RISK = re.compile(r"--no-v|hookspath|include\.path|includeif|alias\.|git_config|commit-tree|send-pack"
                      r"|http-push|\bcommit\b.*\s-[a-z]*n|\b(?:home|xdg_config_home|skip)=|\benv\s+-"
                      r"|\.gitconfig|\.git/config", re.S)
# What a nested word that can't be parsed is refused for outright: any of these could hide a form
# from the plain-text search, or run something...
METACHARS = re.compile(r"[\\$`;&|<>()]")
# ...when it could run git at all: it names git, or $, `, a glob (? * [ ]) or a brace ({ }) could
# build the name.
RUNS_GIT = re.compile(r"\bgit\b|[$`?*\[\]{}]")
READ_FLAGS = {"--get", "--get-all", "--get-regexp", "--list", "-l"}
# A read flag counts only when every word before it after `config` is one of these, written in
# full: options that take no argument. git accepts any unique prefix of an option and some options
# take the next word (--value, --comment, ...), so anything else could swallow the flag as its value.
CONFIG_NOARG_OPTS = {"--global", "--local", "--system", "--worktree", "--show-origin", "--show-scope",
                     "--null", "-z", "--name-only", "--show-names", "--includes", "--no-includes", "--bool",
                     "--int", "--bool-or-int", "--bool-or-str", "--path", "--expiry-date", "--fixed-value",
                     "--all", "--regexp"}
# These write: after one of them no read flag is honoured, and an earlier one no longer stands.
CONFIG_WRITE_WORDS = {"set", "add", "replace-all", "--add", "--replace-all"}
UNSET_FLAGS = {"--unset", "--unset-all", "unset"}
SECTION_FLAGS = {"--remove-section", "--rename-section", "remove-section", "rename-section"}
# git commands that commit or push without running any hook.
PLUMBING = {"commit-tree", "send-pack", "http-push"}
# Variables that point git at another config (or none), or skip pre-commit hooks by id.
CONFIG_ENV = {"GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG", "GIT_CONFIG_NOSYSTEM", "HOME",
              "XDG_CONFIG_HOME", "SKIP"}
# Words before a command that leave the next word still a command (env HOME=x git ...).
PREFIXES = {"env", "sudo", "command", "exec", "nice", "nohup", "time"}
# Their options that take the next word as a value (nice -n 5 git-commit: 5 is not the command).
PREFIX_ARG_OPTS = {"sudo": {"-u", "-g", "-C", "-D", "-h", "-p", "-r", "-t", "-T", "-U", "--user", "--group",
                            "--chdir", "--host", "--prompt", "--role", "--type", "--other-user"},
                   "env": {"-C", "-S", "-u", "--chdir", "--split-string", "--unset"},
                   "nice": {"-n", "--adjustment"}, "exec": {"-a"}}
# Shell keywords after which the next word is still in command position (then case ...).
KEYWORDS = {"if", "then", "else", "elif", "do", "while", "until", "{", "!"}
# A quote or a backslash: a word holding one may not be what its unquoted text says (\then).
QUOTING = re.compile(r"[\\'\"]")
# git's global options that take the next word as their value (git -C dir commit).
GIT_ARG_OPTS = {"-c", "-C", "--git-dir", "--work-tree", "--namespace", "--config-env", "--super-prefix",
                "--attr-source"}
# Commands whose argument is a command (xargs git-commit -n): a dashed name there is run, as one
# is in command position; anywhere else it is only a word (grep git-am -rn .).
RUNNERS = {"xargs", "timeout", "watch", "parallel", "flock", "stdbuf", "ionice"}
REDIRECT = re.compile(r"[0-9]*(?:&>>?|>>?\|?|<<?<?|>&|<&|<>)(.*)")
CONFIG_FILE = re.compile(r"\.gitconfig|\.git/config|/git/config|config\.worktree")
# A ; & | ( or ) inside quotes or after a backslash is data to the shell, not an operator: it is
# swapped for a private-use character before the words are split, and back after.
PROTECT = {c: chr(0xE000 + k) for k, c in enumerate(";&|()")}
UNPROTECT = {ord(v): k for k, v in PROTECT.items()}
# <<WORD or <<-WORD, the word quoted in whole or in part or not at all.
HEREDOC = re.compile(r"<<(-?)[ \t]*((?:[^\s;&|()<>'\"\\]|\\.|'[^']*'|\"[^\"]*\")+)")
ESCAPES = {"a": "\a", "b": "\b", "e": "\x1b", "E": "\x1b", "f": "\f", "n": "\n", "r": "\r",
           "t": "\t", "v": "\v", "\\": "\\", "'": "'", '"': '"', "?": "?"}
MAX_DEPTH = 3
# A variable set (or env -i / env -u) on a heredoc's own line: its body runs with it.
LINE_ENV = re.compile(r"(?:^|[\s;&|(])(" + "|".join(sorted(CONFIG_ENV)) + r")=|\benv\s+(?:\S+\s+)*?(-i|-|--ignore-environment|-u|--unset)(?=[\s=])")


class Op(str):
    """A ; & | ( or ) (or a run of them) that the shell reads as an operator."""


def protect(text):
    """TEXT with every ; & | ( ) that is quoted or escaped swapped for its PROTECT character, so
    that only a real operator splits into a word of its own. Quotes nest as bash nests them: a
    $( inside "..." opens a command of its own, with quotes of its own, up to its ); all of it
    is part of the quoted word."""
    out, i, n = [], 0, len(text)
    # Each open context: [kind, paren depth]; "sh" (a command), "dq" ("..."). The bottom "sh" is
    # the command line itself: only what is at it, unquoted and unescaped, stays an operator.
    stack = [["sh", 0]]
    while i < n:
        c, ctx = text[i], stack[-1]
        inside = len(stack) > 1
        if c == "\\" and i + 1 < n:
            out.append(c + PROTECT.get(text[i + 1], text[i + 1]))
            i += 2
        elif ctx[0] == "dq":
            if c == '"':
                stack.pop()
                out.append(c)
            elif text.startswith("$(", i):
                stack.append(["sh", 0])
                out.append("$" + PROTECT["("])
                i += 1
            else:
                out.append(PROTECT.get(c, c))
            i += 1
        elif c == "'":
            j = text.find("'", i + 1)
            j = n - 1 if j < 0 else j
            out.append("".join(PROTECT.get(x, x) for x in text[i:j + 1]))
            i = j + 1
        elif c == '"':
            stack.append(["dq", 0])
            out.append(c)
            i += 1
        else:
            if inside and c == "(":
                ctx[1] += 1
            elif inside and c == ")":
                if ctx[1] == 0:
                    stack.pop()
                else:
                    ctx[1] -= 1
            out.append(PROTECT.get(c, c) if inside else c)
            i += 1
    return "".join(out)


def split_words(text):
    """TEXT split into words the way the shell would, a real operator as an Op word."""
    lexer = shlex.shlex(protect(text), posix=True, punctuation_chars=";&|()")
    lexer.whitespace_split = True
    lexer.commenters = ""
    return [Op(w) if w and not w.strip(";&|()") else w.translate(UNPROTECT) for w in lexer]


def dashed_sub(name):
    """The git subcommand a dashed name runs (git-am: am, git-config: config), or None."""
    return name[4:] if name.startswith("git-") and len(name) > 4 else None


def subst_tail(w):
    """What follows the substitutions W starts with, when that is not empty: the shell makes
    "$(true)"-n the word -n. None if W starts with none, or one is not closed."""
    s, cut = w, False
    while s.startswith(("$(", "`")):
        if s[0] == "`":
            j = s.find("`", 1)
        else:
            # Count parens outside quotes and escapes ("$(echo ')')"-n: the quoted ) is text).
            d, j, q, k = 0, -1, None, 1
            while k < len(s):
                ch = s[k]
                if ch == "\\" and q != "'":
                    k += 2
                    continue
                if q:
                    q = None if ch == q else q
                elif ch in "'\"":
                    q = ch
                else:
                    d += (ch == "(") - (ch == ")")
                    if d == 0:
                        j = k
                        break
                k += 1
        if j < 0:
            return None
        s, cut = s[j + 1:], True
    return s if cut and s else None


def strip_subst(w):
    """A word without the $( ` ( ) of a substitution or subshell stuck to it; a bare $ or ) stays,
    or it would read as no word at all (git config core.hooksPath $(...) has a value)."""
    return w.lstrip("$(`").rstrip(")`") or w


def abbrev_of(word, option, shortest):
    """True if WORD (before any =) is OPTION or an abbreviation git would accept for it."""
    base = word.split("=", 1)[0]
    return len(base) >= shortest and option.startswith(base)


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
                             message_line(before) and not after.strip(), before + m.group(0) + after))
            out.append(m.group(0))
            i = m.end()
        elif c == "\n" and heredocs:
            out.append("\n")
            i += 1
            for delim, tabs, quoted, message, opener in heredocs:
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
                        bodies.append((text, opener))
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


def config_write(text):
    """A write to a git config file that mentions hooksPath or [include, or None."""
    lt = text.lower()
    if HOOKSPATH.split(".")[1] not in lt and "[include" not in lt:
        return None
    for seg in re.split(r"[\n;&|]", lt):
        if not CONFIG_FILE.search(seg):
            continue
        if re.search(r">\s*['\"]?[^\s'\"]*(?:\.gitconfig|\.git/config|/git/config|config\.worktree)", seg) \
                or re.search(r"\btee\b", seg) \
                or (re.search(r"\b(?:sed|perl)\b", seg) and re.search(r"\s-[a-z]*i", seg)):
            return "a write to a git config file"
    return None


def join_redirects(words):
    """WORDS with a redirection shlex split apart (2>&1, &>file, >|file) as one word again."""
    out = []
    for w in words:
        if out and w == "&" and out[-1][-1:] in "<>" and REDIRECT.fullmatch(out[-1]):
            out[-1] += w
        elif out and out[-1] == "&" and w.startswith(">"):
            out[-1] += w
        elif out and w == "|" and out[-1].endswith(">") and REDIRECT.fullmatch(out[-1]):
            out[-1] += w
        elif out and out[-1].endswith(("&", ">|")) and REDIRECT.fullmatch(out[-1]) and out[-1] != "&":
            out[-1] += w
        else:
            out.append(w)
    return out


def next_word(words, i):
    """The word after WORDS[i] that isn't a redirection (or its target), lowered; '' at the end."""
    j = i + 1
    while j < len(words):
        w = strip_subst(words[j]).lower()
        m = REDIRECT.fullmatch(w)
        if not m:
            return w
        j += 1 if m.group(1) else 2
    return ""


def has_value(words, i):
    """True if a word follows WORDS[i] that is a value: anything, an empty word and a dash-led
    one included, but not a redirection (or its target) or a separator."""
    j = i + 1
    while j < len(words):
        m = REDIRECT.fullmatch(strip_subst(words[j]))
        if not m:
            return not isinstance(words[j], Op)
        j += 1 if m.group(1) else 2
    return False


def alias_finding(kv, depth):
    """What the alias in KV (alias.<name>=<command>) skips, or None."""
    value = kv.split("=", 1)[1] if "=" in kv else ""
    value = value[1:] if value.startswith("!") else "git " + value
    return finding_in(value, depth + 1)


def shell_git_sub(text):
    """The git subcommand shell TEXT is read as running (git commit, git -C d am, git-commit), or
    None: a shell alias passes the call's arguments on (!git commit, then c -n runs git commit
    -n), and "$@" or a function can hand them to any of its commands, so am or commit anywhere
    in it wins (am first, its -n is read more widely); otherwise the last subcommand."""
    words = re.split(r"[\s;&|(){}]+", re.sub(r"[\\'\"]", "", text))
    found, subs = None, set()
    for i, w in enumerate(words):
        name = w.rsplit("/", 1)[-1].lower()
        if dashed_sub(name):
            found = dashed_sub(name)
        elif name == "git":
            j = i + 1
            while j < len(words) and words[j].startswith("-"):
                j += 2 if words[j] in GIT_ARG_OPTS else 1
            if j < len(words) and words[j]:
                found = words[j].lower()
        subs.add(found)
    return next((s for s in ("am", "commit") if s in subs), found)


def alias_set(aliases, kv):
    """Record in ALIASES the alias in KV (alias.<name>=<value>): the name, lowered as git reads
    it, maps to the subcommand the value runs: its first word once git has unquoted it and its
    own options (-p, -c x=y) are skipped, or for a shell alias (!...) the last git subcommand in
    it ("!" if none). A later value of the same name replaces an earlier one, as in git."""
    name, _, value = kv.partition("=")
    name = name[len("alias."):].lower()
    if value.startswith("!"):
        aliases[name] = shell_git_sub(value[1:]) or "!"
        return
    try:
        words = shlex.split(value)
    except ValueError:
        words = value.split()
    i = 0
    while i < len(words) and words[i].startswith("-"):
        i += 2 if words[i] in GIT_ARG_OPTS else 1
    aliases[name] = words[i].lower() if i < len(words) else ""


def alias_target(aliases, word):
    """The subcommand WORD runs: itself, or what the aliases set on its line lead to (an alias
    may name another; a loop stops where it started)."""
    seen = set()
    while word in aliases and word not in seen:
        seen.add(word)
        word = aliases[word]
    return word


def commit_short_n(w):
    """True if W is a cluster of git commit's short flags that holds -n (-qn, -anm); a flag that
    takes a value (-m, -F, -C, -c, -t, -S, -u) ends the cluster."""
    if not re.fullmatch(r"-[A-Za-z][^\s]*", w):
        return False
    for ch in w[1:]:
        if ch == "n":
            return True
        if ch in "mFCctSu" or not ch.isalpha():
            return False
    return False


def am_short_n(w):
    """True if W is a cluster of git am's short flags that holds -n, its --no-verify (-n, -3n,
    -sn, -qsn); a flag that takes a value (-C, -p, -S) ends the cluster. On merge, rebase, pull
    and push -n means something else, so only git am is read this way."""
    if not re.fullmatch(r"-[A-Za-z0-9][^\s]*", w):
        return False
    for ch in w[1:]:
        if ch in "CpS" or not ch.isalnum():
            return False
        if ch == "n":
            return True  # am's --no-verify
    return False


def raw_git_am_n(text):
    """True if TEXT, plain text the hook can't split, holds git am with -n in one of am's short-flag
    clusters, within one command: a newline, ;, | or an & outside a redirect (2>&1, &>) ends it. A
    git word is read after its last ( or backtick, so (git, `git and x=$(git start one, while a
    substitution between am and -n does not end git am. Linear: after[i] is the first word from i
    on that is not one of git's global options or an option's value, built once right to left; in
    each part only the first git am is read, since any later one's words are a tail of its words.
    A dashed git-am (by name or path) reads the words after it the same way."""
    for part in re.split(r"\n|;|\||(?<![<>])&(?!>)", text):
        words = part.split()
        n = len(words)
        after = [n] * (n + 2)
        n_from = [False] * (n + 1)
        for i in range(n - 1, -1, -1):
            if words[i].startswith("-"):
                after[i] = after[min(i + (2 if words[i] in GIT_ARG_OPTS else 1), n)]
            else:
                after[i] = i
            n_from[i] = n_from[i + 1] or am_short_n(words[i])
        for i, w in enumerate(words):
            name = re.split(r"[(`]", w)[-1].rsplit("/", 1)[-1]
            if dashed_sub(name) == "am" and n_from[i + 1]:
                return True
            if name != "git":
                continue
            j = after[i + 1]
            if j < n and words[j] == "am":
                if any(am_short_n(x) for x in words[j + 1:]):
                    return True
                break
    return False


def finding_in_words(words, depth=0, env=None, fresh=False, count_case=True):
    """What in WORDS skips the hooks, or None. ENV names a variable set for the command around
    them that hides git's config (HOME=/tmp bash -c '...'). With FRESH, a word that is a quoted
    substitution ("$(...)") starts a command of its own, as the shell runs its output as one;
    without, the words after it are still the command's (git commit "$(true)" -n). With
    COUNT_CASE, a case in command position opens a case statement, whose pattern's ) closes
    nothing; without, every ) closes, as when the shell runs a command named case ("case",
    x=1 case). Each reading is made (the one without COUNT_CASE only when case_may_be_a_command
    says so), and any finding refuses."""
    words = join_redirects(words)
    git = in_commit = in_am = in_config = config_read = config_unset = git_arg = cfg_clean = False
    sub = cmd = None
    cmd_pos, risky, prefix = True, env, None
    # Aliases set on this git command line (-c alias.c=commit): name -> the subcommand they run.
    aliases = {}
    # The state of each command around an open ( or $( : its ) goes back to it, so a flag after a
    # substitution or a process substitution (git am $(cat list) -n, git am <(cat p) -n) is still
    # the outer command's.
    outer = []
    # Open case statements at this level: a ) in one ends a pattern, not a substitution.
    cases = 0
    for i, raw in enumerate(words):
        w = strip_subst(raw)
        lw = w.lower()
        nxt = next_word(words, i)
        raw_next = strip_subst(words[i + 1]) if i + 1 < len(words) else ""
        tail = None if isinstance(raw, Op) else subst_tail(raw)
        if tail:
            # A substitution stuck to the front of a word: the shell reads what follows it
            # ("$(true)"-n is -n) as a word of this command.
            if abbrev_of(tail.lower(), "--no-verify", len("--no-v")):
                return "--no-verify"
            if in_commit and commit_short_n(tail):
                return "git commit -n"
            if in_am and am_short_n(tail):
                return "git am -n"
        if lw == "-c" and nxt.startswith(HOOK_KEYS):
            return "-c " + nxt.split("=", 1)[0]
        if lw.startswith(tuple("-c" + k for k in HOOK_KEYS)):
            return "-c " + lw[2:].split("=", 1)[0]
        if lw == "-c" and nxt.startswith("alias."):
            found = alias_finding(raw_next, depth)
            if found:
                return "an alias: " + found
        if lw.startswith("-calias."):
            found = alias_finding(w[2:], depth)
            if found:
                return "an alias: " + found
        if abbrev_of(lw, "--config-env", len("--config-e")) and (
                lw.split("=", 1)[-1].startswith(HOOK_KEYS) or ("=" not in lw and nxt.startswith(HOOK_KEYS))):
            return "--config-env"
        if abbrev_of(lw, "--config-env", len("--config-e")) and (
                lw.split("=", 1)[-1].startswith("alias.") or ("=" not in lw and nxt.startswith("alias."))):
            return "--config-env alias.*"
        if lw.startswith("git_config_parameters=") and any(k in lw for k in HOOK_KEYS):
            return "GIT_CONFIG_PARAMETERS"
        if lw.startswith("git_config_parameters=") and "alias." in lw:
            return "an alias in GIT_CONFIG_PARAMETERS"
        if re.match(r"git_config_key_[0-9]+=", lw) and lw.split("=", 1)[1].startswith(HOOK_KEYS + ("alias.",)):
            return "GIT_CONFIG_KEY_<n>"
        if abbrev_of(lw, "--no-verify", len("--no-v")):
            return "--no-verify"
        # A separator ends a command; ( starts a subshell or a substitution, a command of its own,
        # and its ) goes back to the command around it. A ) with nothing open, or one that ends a
        # case pattern, ends a command. Only a real operator counts: a quoted one is a word.
        if isinstance(raw, Op):
            for ch in raw:
                if ch == ")" and outer and not cases:
                    (git, in_commit, in_am, in_config, config_read, config_unset, git_arg, cfg_clean,
                     sub, cmd, cmd_pos, risky, prefix, aliases, cases) = outer.pop()
                    continue
                if ch == "(":
                    outer.append((git, in_commit, in_am, in_config, config_read, config_unset, git_arg,
                                  cfg_clean, sub, cmd, cmd_pos, risky, prefix, aliases, cases))
                    cases = 0
                git = in_commit = in_am = in_config = config_read = config_unset = git_arg = cfg_clean = False
                sub = cmd = None
                cmd_pos, risky, prefix, aliases = True, env, None, {}
            continue
        if raw.startswith("`") or (fresh and raw.startswith("$(")):
            # A backtick substitution, and in the FRESH reading a quoted $( one, starts a command
            # of its own (its words are split here).
            git = in_commit = in_am = in_config = config_read = config_unset = git_arg = cfg_clean = False
            sub = cmd = None
            cmd_pos, risky, prefix, aliases = True, env, None, {}
        became_cmd = False
        if cmd_pos and raw == "$" and i + 1 < len(words) and isinstance(words[i + 1], Op) \
                and words[i + 1].startswith("("):
            pass    # the $ of $( : the command is the word after its )
        elif cmd_pos:
            m = re.match(r"([A-Za-z_][A-Za-z0-9_]*)=", w)
            if m:
                if m.group(1).upper() in CONFIG_ENV:
                    risky = risky or m.group(1)
            elif lw in PREFIXES:
                prefix = lw
            elif prefix == "env" and lw in ("-i", "--ignore-environment", "-"):
                risky = risky or "env " + lw
            elif prefix == "env" and lw in ("-u", "--unset") and raw_next.upper() in CONFIG_ENV:
                risky = risky or "env -u " + raw_next
            elif prefix == "env" and lw.startswith("--unset=") and w.split("=", 1)[1].upper() in CONFIG_ENV:
                risky = risky or "env " + w
            elif prefix and lw.startswith("-"):
                pass
            elif prefix and i > 0 and strip_subst(words[i - 1]) in PREFIX_ARG_OPTS.get(prefix, ()):
                pass    # the value of a prefix's option (nice -n 5, sudo -u root): not the command
            elif lw in KEYWORDS:
                pass    # then, do, { ...: the next word is still a command (then case ...)
            else:
                cmd_pos, cmd, became_cmd = False, lw.rsplit("/", 1)[-1], True
                if cmd == "case" and count_case:
                    cases += 1
                elif cmd == "esac" and cases:
                    cases -= 1
        name = lw.rsplit("/", 1)[-1]
        if name == "git" and not git:
            if risky:
                return risky + " set for git"
            git, sub, git_arg = True, None, False
        elif dashed_sub(name) and not git and (became_cmd or cmd in RUNNERS):
            # A dashed name runs git's subcommand (git-config, git-commit-tree) where it is a
            # command; anywhere else it is only a word (grep git-am -rn .).
            if risky:
                return risky + " set for git"
            git, git_arg, sub = True, False, dashed_sub(name)
            if sub in PLUMBING:
                return "git " + sub
            in_commit, in_am, in_config = sub == "commit", sub == "am", sub == "config"
            cfg_clean = True
        elif git and sub is None:
            if git_arg:
                opt, git_arg = git_arg, False
                if opt == "-c" and lw.startswith("alias."):
                    alias_set(aliases, w)
            elif lw.startswith("-calias."):
                alias_set(aliases, w[2:])
            elif lw in GIT_ARG_OPTS:
                git_arg = w     # as written: -C (a directory) is not -c (a config value)
            elif not lw.startswith("-"):
                sub = alias_target(aliases, lw)
                if sub in PLUMBING:
                    return "git " + sub
                in_commit, in_am, in_config = sub == "commit", sub == "am", sub == "config"
                cfg_clean = True
        elif in_config and lw in CONFIG_NOARG_OPTS:
            pass
        elif in_config and lw in READ_FLAGS and cfg_clean:
            config_read = True
        elif in_config and lw in CONFIG_WRITE_WORDS:
            cfg_clean, config_read = False, False
        elif in_config and lw in UNSET_FLAGS:
            config_unset = True
        elif in_config and lw in SECTION_FLAGS and (nxt in HOOK_SECTIONS or nxt.startswith("includeif.")):
            return "git config " + lw + " " + nxt
        elif in_config and config_unset and lw.startswith(HOOK_KEYS):
            return "git config --unset " + lw
        elif in_config and not config_read and lw.startswith(HOOK_KEYS) and has_value(words, i):
            return "git config " + lw
        elif in_config and not config_read and lw.startswith("alias.") and raw_next:
            found = alias_finding(lw + "=" + raw_next, depth)
            if found:
                return "an alias: " + found
        elif in_config:
            cfg_clean = False   # any other word: an option it doesn't know, or a positional
        elif in_commit and commit_short_n(w):
            return "git commit -n"
        elif in_am and am_short_n(w):
            return "git am -n"
        # A word holding a command of its own (bash -c "...", ssh host '...', xargs sh -c ...) is
        # split again; a message isn't, so its text can mention the forms.
        # A message holding $( or ` runs a command, so it is split too.
        prev = words[i - 1] if i > 0 else ""
        # Only git (commit, tag, notes, merge) or gh as the command itself: an argument of
        # bash -c, ssh, eval or xargs is a command whatever flag comes before it.
        git_message = (cmd == "git" or (cmd or "").startswith("git-")) and sub in MESSAGE_SUBS and (
            prev in GIT_MESSAGE_FLAGS or re.fullmatch(r"-[A-Za-z]*[mF]", prev)
            or re.match(r"--message=|-[A-Za-z]*m.", raw))
        gh_message = cmd == "gh" and (prev in GH_MESSAGE_FLAGS or re.match(r"--(?:body|title)=", raw))
        message = (git_message or gh_message) and "$(" not in raw and "`" not in raw
        if (" " in raw or "\t" in raw or "$(" in raw or "`" in raw) and not message:
            if depth >= MAX_DEPTH:
                return "a command nested deeper than the hook follows"
            found = finding_in(raw, depth + 1, risky)
            if found:
                return found
    return None


def case_may_be_a_command(command, words):
    """Whether a case in COMMAND (split as WORDS) may be a command the shell runs, not the
    keyword: any word holding case when COMMAND holds a quote or a backslash (a quoted or
    escaped case, ca""se, $"case" or $'\\x63ase', or a quoted or escaped keyword or time before
    it, "then" case or \\time case, none of which the unquoted words show), or a case word after
    a word that is not an operator, a keyword or time (x=1 case, nice -n 5 case). Only then is
    every ) read as
    closing; a case the shell takes as the keyword keeps its pattern's )
    (git commit -m x $(case $y in a) echo -n;; esac))."""
    if QUOTING.search(command) and any("case" in w for w in words if not isinstance(w, Op)):
        return True
    return any(w == "case" and i > 0 and not isinstance(words[i - 1], Op)
               and words[i - 1] not in KEYWORDS | {"time"} for i, w in enumerate(words))


def finding_in(command, depth=0, env=None, body=False):
    found = config_write(normalize(command, drop_heredocs=False))
    if found:
        return found
    bodies = []
    text = normalize(command, bodies=bodies)
    try:
        # A newline ends a command, as ; does; a comment is gone already, so # is a plain
        # character here (shlex would take it anywhere).
        words = split_words(text.replace("\n", " ; "))
    except ValueError:
        # The command itself is refused rather than guessed at. A word inside it (or a heredoc
        # body) that can't be parsed may be prose ("it's"), so it is searched as plain text.
        # A nested word holding a metacharacter is refused; a heredoc body (a file being written
        # may hold "print('it's')") is searched with its quotes and backslashes taken out.
        if depth == 0:
            return "a command that can't be parsed"
        plain = re.sub(r"[\\'\"]", "", text).lower()
        if not body and METACHARS.search(text) and RUNS_GIT.search(plain):
            return "a nested command that can't be parsed, with a shell metacharacter"
        m = RAW_RISK.search(plain)
        if m:
            return f"a nested command that can't be parsed, holding {m.group(0)!r}"
        if raw_git_am_n(re.sub(r"[\\'\"]", "", text)):
            return "a nested command that can't be parsed, holding git am -n"
        return None
    found = (finding_in_words(words, depth, env) or finding_in_words(words, depth, env, fresh=True)
             or (case_may_be_a_command(command, words)
                 and finding_in_words(words, depth, env, count_case=False)))
    for text_, opener in bodies:
        line_env = LINE_ENV.search(opener)
        found = found or finding_in(text_, depth + 1, env or (line_env and line_env.group(0).strip()), body=True)
    return found


def install(argv):
    yes = "--yes" in argv
    rest = [a for a in argv if a != "--yes"]
    if len(rest) > 1 or any(a.startswith("-") for a in rest):
        print("usage: no-bypass-hook.py --install [--yes] [SETTINGS]", file=sys.stderr)
        return 64
    path = rest[0] if rest else os.path.expanduser("~/.claude/settings.json")
    me = os.path.realpath(__file__)
    command = f"python3 {me}"
    try:
        with open(path) as f:
            settings = json.load(f)
    except FileNotFoundError:
        settings = {}
    except (OSError, ValueError) as e:
        print(f"no-bypass-hook: can't read {path} ({e.__class__.__name__})", file=sys.stderr)
        return 1
    if not isinstance(settings, dict) or not isinstance(settings.get("hooks", {}), dict):
        print(f"no-bypass-hook: {path} isn't a settings object", file=sys.stderr)
        return 1
    pre = settings.setdefault("hooks", {}).setdefault("PreToolUse", [])
    if any(h.get("command") == command for e in pre if isinstance(e, dict) for h in e.get("hooks", []) if isinstance(h, dict)):
        print(f"already installed in {path}")
        return 0
    pre.append({"matcher": "Bash", "hooks": [{"type": "command", "command": command}]})
    print(f"add a PreToolUse Bash hook to {path}: {command}")
    if not yes:
        print("(dry run: nothing changed; --yes to do it)")
        return 0
    if os.path.exists(path):
        shutil.copy2(path, path + ".bak-no-bypass")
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
        print("no-bypass-hook: refused: the hook input can't be read", file=sys.stderr)
        return 2
    try:
        what = finding_in(command)
    except Exception as e:  # noqa: BLE001 - any failure in the check refuses rather than allows
        print(f"no-bypass-hook: refused: the check failed ({e.__class__.__name__})", file=sys.stderr)
        return 2
    if what:
        print(REASON.format(what=what), file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
