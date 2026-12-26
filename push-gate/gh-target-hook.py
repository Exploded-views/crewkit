#!/usr/bin/env python3
"""gh-target-hook.py: a Claude Code PreToolUse hook (matcher Bash) that refuses a command which
would write to a GitHub repo whose owner isn't Exploded-views (a fork's upstream, most of all).

Threat model. The guard stops accidental slips: gh falling back to the upstream parent of a fork, or a
write that names a repo outside the org. It does not stop deliberate obfuscation: g""h, {gh,}, ${IFS},
gh aliases, a quoted GH_REPO name. The backstop against a determined actor is token scope.

Every gh write must carry an explicit in-org target. Nothing is resolved by default: no gh repo
set-default, remote URL, cd, GIT_DIR, GIT_WORK_TREE, GIT_CONFIG* or GH_REPO. The target is one of:
  -R / --repo / --repo=OWNER/NAME / -ROWNER/NAME (HOST/OWNER/NAME uses OWNER), also before the group
  a URL selector: the first word after the subcommand, when it is a https://HOST/OWNER/ URL (any case of
      the scheme; pr, issue, release, repo). A URL that is a flag value, or any later word, never counts
  --org (secret, variable; -o is --org there), the positional repo of a gh repo write, --owner
  (gh project), repos/OWNER/ in the path of gh api (a {owner} placeholder names none)
A write with no explicit target is refused with `gh write needs an explicit target: add -R
Exploded-views/<repo>` (for a gh repo write that takes a positional repo: `... name the repo, as in gh
repo <subcommand> Exploded-views/<repo>`, as gh repo delete, edit and fork take no -R). gh repo fork also
needs --org Exploded-views (without it the fork lands in a personal account). A target value (-R/--repo,
--org, -o, a URL selector) is read up to its first < or > (a shell passes gh only that text); one that
starts with < or >, or holds a / after it (`-R owner/x>/tmp/Exploded-views/herdr`), is refused. -R does not
override a PR or issue URL held in a variable (gh takes the URL's repo), so such a value is a run-time value.
Every explicit target, every other URL word, and for gh repo and issue transfer
every other OWNER/NAME word must be in the org (compared without regard to case), and so must the
second repos: the destination of `gh issue transfer`, `--branch-repo` of `gh issue develop`. A repeated
flag is checked at every value, and so is every word that looks like -R (a flag value that mimics -R can
refuse a command gh would allow; it never lets one through).

GH_REPO is never a target. A GH_REPO assignment anywhere in the command (every GH_REPO= is read) with a
value outside the org, or one that isn't a literal (it holds $ or a backtick, or isn't one word), refuses
every gh write in the command, -R or not.

Short flag clusters are expanded before parsing: -dR X is -d -R X, -iX DELETE is -i -X DELETE, -if
body=x is -i -f body=x. A cluster with a letter the hook doesn't know refuses a write, and so does any
cluster with R after its first letter (-fR may be a switch and then -R, and the last -R wins): there
is no per-command flag table, it fails closed. -R alone and -RX/Y keep working.

A bare OWNER/NAME word is the target of a gh repo command only for create, edit, delete, archive,
unarchive, fork, sync, rename, view and clone; for deploy-key, autolink and the rest a write needs -R.
A backtick substitution inside double quotes is a substitution word like an unquoted one. A quoted
word whose text holds a backtick or $( is read as a command line of its own, like one holding gh.

gh followed by a first word (after the lead -R flags) that is no gh group, no configured gh alias and no
installed gh extension is not a gh call, but only when the WHOLE gh segment is plain: every word
a literal of letters, digits and . _ - / = : , or a quoted string with no $ or backtick, and no redirect
(>|, >&WORD and <&WORD included), glob, brace, tilde or $ anywhere in it. Any other segment gets the old
check, unchanged from before this rule. gh rejects an unknown word and writes nothing, so `gh target hook`
in prose passes. Aliases are read from config.yml in $GH_CONFIG_DIR, else $XDG_CONFIG_HOME/gh, else ~/.config/gh;
extensions from $XDG_DATA_HOME/gh/extensions, else ~/.local/share/gh/extensions. A config or directory
that can't be read, or an aliases block that can't be parsed (flow style), fails closed: every such word
is then treated as a possible gh call. An alias defined anywhere else passes unchecked.
A command that changes PATH (an assignment, +=, env PATH=, export or declare) or defines an alias or
function named gh turns the rule off for the whole command. The rule applies only to the bare command
word gh (a path-qualified gh gets the old check), and a config
name hidden by quotes, a backslash or a $-quote counts as held (a name built by expansion is not seen).
This rule does not apply (every unknown word is checked as a write) when the command holds GH_CONFIG_DIR,
XDG_CONFIG_HOME, XDG_DATA_HOME, HOME (a whole word) or config.yml, or a gh alias or extension (ext) call
that is not a read; a program copied into gh's extensions dir and then run is not seen.
A config.yml that names `aliases` anywhere but one plain top-level `aliases:` line, or holds any
top-level key that is not a plain name, or is an indented document, fails closed; a command that mentions
.config/gh or share/gh (then /, a glob character or the end of the word), or a path ending in .config or
.local/share, anywhere except as a plain argument of a bare-name reader (no path: ls, cat, grep ...) gets
the same check (/./ and runs of / are collapsed first); in a reader only a redirect target counts. A write
through a glob in the directory part, a variable path, >| or a cd then a relative write is not seen (obfuscation).
Known false refusals under the plain-segment rule: prose where gh is followed by a word in a segment with a
glob, redirect or $ (the fixtures GH_PATTERN_GREP, QUOTED_WORD_IN_ANGLES, HTML_PYTHON_HEREDOC and
ODD_APOSTROPHE_IN_COMMENT).

A word, in any position, that is a $(...) or backtick substitution or holds $ may be gh (`sudo -u x
$(which gh) pr create`, `xargs $GH ...`) and the hook keeps no list of wrappers to tell. It is refused
when the words after it look like a gh write (the first is a gh group and (group, subcommand) isn't a
known read, or gh api with a method or a field), even with an in-org -R. A read through it, or anything
that isn't a gh group (`$(which python3) -V`), passes, and so does a word that ends in a literal /NAME
that isn't gh (`$(git rev-parse --show-toplevel)/tools/x.sh`, `$HOME/bin/tool`). Every unquoted
substitution is replaced by one word and its body read as a statement of its own, so the words around
it keep their places and nothing after it is lost. So `echo $(date) pr create` is refused too (fail closed: echo is not known apart
from a wrapper).

The hook doesn't try to follow shell syntax to find the gh that runs; every `gh` word anywhere in the
command (also inside quotes, $(...), backticks, bash -c, eval, xargs, timeout, after do, then, {, !, ...)
starts an invocation whose arguments are the words after it up to the next separator (; & | ( ) or a
newline). So `echo gh pr create -R x/y` is refused too: a mention reads as a run. Likewise every word
ending in post-public.sh starts one, and the words after its first -- are the gh arguments. A heredoc body
is data only when the command that receives it is a known data sink (HEREDOC_DATA_SINKS: cat, tee, git, gh,
...), no shell is on the line (`cat <<EOF | sh`) and every other stage on the line is a data sink too (the
word after each |, |& and process substitution >( or <(: `cat <<EOF | ssh host` is read); a body that goes
to anything else (a shell, ssh, python3 -, an unknown command) is read as commands, except that a quoted
heredoc to python3 or python (PYTHON_READERS) is still read for gh, with a backtick that is the only one in the
body taken as a space (a body with two or more backticks is read as shell text, as for any other reader,
which can leave a command the hook cannot read: see the second look below).
git and gh are sinks only when the line holds no `alias` word and no `-c` word (they run a configured
command then). A body is read too when its opener comes after an open quote (a multi-line "..." that holds a << line; a $( inside
double quotes opens a command, so a " in it doesn't close the outer quote) or after a $'...' (not
understood), and a << in a comment or after a backslash is not a heredoc.

Everything is a write unless it is a known read. The reads are the READS allowlist, keyed on
(group, subcommand): view, list, status, diff, checks, search, browse and the like, the top-level
commands with no repo (auth status, --version, help, ...), `gh repo set-default` (local) and
--help/-h. Reads need no target, in any directory. Everything else, run rerun, workflow run, secret set,
pr update-branch, release delete-asset, repo create, repo sync, an unknown command, gets the target
check. For gh api a GET (or no method and no field) is a read; -X/--method POST|PATCH|PUT|DELETE (also
-X=POST) or a field (-f/-F/--field/--raw-field/--input) with no method is a write, whose owner is the
one in the path repos/OWNER/.... `gh api graphql` is refused if a field holds a mutation or
subscription (the word at the start or after a }), if a field value is read from a file (@file), or
with --input, or if a field value is read at run time (it holds $SUB, $( or a backtick, or ${, or is wholly
a variable such as $Q, or holds $NAME and no brace, as "$F$Q": a literal query always has a brace): the
query can't be checked. A literal query that holds a GraphQL $var passes. `gh project` writes (everything but list, view, item-list, field-list, item-edit) need
--owner Exploded-views (every --owner value; none or @me is refused).

$'...' and $"..." are read as bash reads them ($'gh' is gh). A command that shlex can't parse is read
with the quotes dropped (the same scan). Input that can't be read, or any error in the check, refuses.
Out of scope (besides the obfuscation above): a repo in a variable, a script that runs gh, a target
supplied on stdin or by xargs (a write with no -R is refused anyway); this is a guard against habit, and
the owner check in post-public.sh and the push gate enforce.

The second look. A command the check above refuses because it could not read it (a backtick or a
substitution never closed, nesting too deep) is looked at once more; a refusal for a gh write is never looked at
again. It passes only if all of these hold:
  - it has at least one quoted python3 or python heredoc with its end line, on an opener line that ends in no
    backslash and leaves no quote open (and no heredoc with a missing end line);
  - the whole command, every heredoc body included, has no trace of gh: `gh` with no letter or digit beside it;
    a lone g and a lone h anywhere; post-public, with every character but letters and digits deleted; a gh group
    word with one of its writes ANYWHERE later in the text, however far (for api a write method or flag), also with
    quotes, backslashes and backticks deleted, and again with dollar signs deleted too. Case is ignored, and each
    test also runs on copies with string escapes read (\\n is a blank; \\x67, \\147, \\u0067 and \\u67 are g);
  - without those python bodies the command is read and passes the check above, with the unknown-word rule off.
An error in the second look, or one that takes over 2 seconds, keeps the first refusal. When the second look says no
and there is no trace of gh, the refusal says to put the script in a file and run it from there.
What is given up, in plain words. In a python body that the hook cannot read, a gh call whose name or write word
does not stand in the text as such is no longer refused. Most of these pass already when the hook can read the body, so
they were refused by luck. This guard stops slips; it does not stop hiding on purpose.

The board add. One gh api graphql mutation may pass: adding an item to the one GitHub project whose node
id the file ~/.config/crewkit/gh-target-board holds (the home from the passwd database, never HOME or an XDG
variable). The file counts only as a regular file, not a symlink, owned by the user and not writable by
group or others, with exactly one line that is neither empty nor starts with #, that line being the id
alone. With no such file no board add passes. The file is read only for a command that would otherwise pass.

Exit 0 = allowed, 2 = refused (the reason on stderr, which Claude Code shows the session).

  gh-target-hook.py --install [--yes] [SETTINGS]   add this hook to SETTINGS (default
      ~/.claude/settings.json) as a PreToolUse Bash hook beside any already there, once;
      dry run without --yes; with --yes a backup goes to SETTINGS.bak-gh-target first.
      Exit 0 = done or dry run, 1 = SETTINGS isn't a JSON object, 64 = usage.
"""
import codecs
import json
import os
import pwd
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import unicodedata
import warnings

ALLOWED_OWNER = "Exploded-views"
NO_TARGET = "gh write needs an explicit target: add -R %s/<repo>" % ALLOWED_OWNER
# For a gh repo write whose repo is a positional (gh repo delete, edit and fork take no -R).
REPO_NO_TARGET = ("gh write needs an explicit target: name the repo, as in gh repo <subcommand> %s/<repo>"
                  % ALLOWED_OWNER)
# (group -> subcommands that are reads); None = every subcommand of the group is a read.
READS = {
    "pr": {"view", "list", "status", "diff", "checks", "checkout"},
    "issue": {"view", "list", "status"},
    "release": {"view", "list", "download"},
    "label": {"list"},
    "repo": {"view", "list", "clone", "set-default", "gitignore", "license", "read-dir", "read-file"},
    "run": {"list", "view", "watch", "download"},
    "workflow": {"list", "view"},
    "secret": {"list"},
    "variable": {"list", "get"},
    "cache": {"list"},
    "ruleset": {"list", "view", "check"},
    "gist": {"list", "view", "clone"},
    "auth": {"status", "token", "login", "logout", "refresh", "setup-git", "switch"},
    "config": {"get", "list"},
    "alias": {"list"},
    "extension": {"list", "search", "browse"},
    "ssh-key": {"list"},
    "gpg-key": {"list"},
    "org": {"list"},
    "attestation": {"verify", "download", "inspect", "trusted-root"},
    "search": None, "browse": None, "status": None, "completion": None, "help": None, "version": None,
}
TOP_FLAG_READS = {"--version", "--help", "-h", "-v"}
# gh project: the subcommands that aren't writes (item-edit names its item by node id and has no owner).
PROJECT_READS = {"list", "view", "item-list", "field-list", "item-edit"}
WRITE_METHODS = {"POST", "PATCH", "PUT", "DELETE"}
# gh api flags that take a value, which then isn't the path.
API_VALUE_FLAGS = {"-q", "--jq", "-t", "--template", "-H", "--header", "--hostname", "--cache", "-p",
                   "--preview"}
# The short flags the hook knows, for expanding a cluster such as -dR. A letter in neither set is unknown.
# Where gh gives one letter two meanings (-a, -c, -m, -p, -r), the set holds the bool reading; an attached
# value on those (-ame) is an unknown letter and refuses a write.
SHORT_BOOL = set("adpwysmrce")
SHORT_VALUE = set("RtbBHFfnlT")
API_SHORT_BOOL = set("i")
API_SHORT_VALUE = set("XfFHqtp")
SHELLS = {"bash", "sh", "zsh", "dash", "eval", "source", "."}
# The commands whose heredoc body is data: any other receiver (a shell, ssh, python3 -, ...) may run it.
HEREDOC_DATA_SINKS = {"cat", "tee", "git", "gh", "grep", "wc", "jq", "head", "tail", "sort", "tr", "diff",
                      "base64"}
# The readers whose QUOTED heredoc body is Python text (an explicit list, not a data sink): the body is still
# scanned for gh, only a backtick in it is not a substitution.
PYTHON_READERS = {"python3", "python"}
# git and gh run a configured command through an alias or -c: they are data sinks only without one.
ALIAS_WORD = re.compile(r"(?<![\w.-])(?:alias|-c)(?![\w-])")
# A pipeline stage after a | (not ||) or |&, or a process substitution: the command there gets the output.
PIPE_STAGE = re.compile(r"(?<!\|)\|&?(?!\|)|[<>]\(")
QUOTED = re.compile(r"'[^']*'|\"(?:[^\"\\]|\\.)*\"")
# Words that come before the command word of a simple command and aren't it.
COMMAND_PREFIX = {"!", "{", "if", "then", "elif", "else", "do", "while", "until", "time"}
ASSIGNMENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=\S*")
SEPARATOR = re.compile(r"[;&|()]+")
HEREDOC_ANY = re.compile(r"(?<!<)<<(?!<)")
# The openers the hook fully understands: <<[-] then an optional backslash or matching quotes around a
# plain word, then a blank or an operator. Any other << that is live keeps its body.
HEREDOC = re.compile(r"(?<!<)<<(?!<)(-?)\s*\\?(['\"]?)([A-Za-z0-9_.-]+)\2(?=$|[\s;&|()<>])")
# A command that names gh's config or data dir, HOME as a whole word, or config.yml may change what gh reads.
CONFIG_TOKEN = re.compile(r"(?<![A-Za-z0-9_])(?:GH_CONFIG_DIR|XDG_CONFIG_HOME|XDG_DATA_HOME|HOME)(?![A-Za-z0-9_])"
                          r"|config\.yml")
# gh's config or data dir as text in a word: followed by /, a glob character or the end of the word.
GH_DIR_PATH = re.compile(r"(?:\.config/gh|share/gh)(?:[/*?\[]|$)")
# gh's parent dirs: a copy or unpack into them can create gh's dirs. A path that goes on into another dir
# (~/.config/nvim/x) is not this.
PARENT_DIR = re.compile(r"(?:^|/)(?:\.config|\.local/share)/?$")
# The tokenizer blanks >& and <& (a descriptor dup such as 2>&1 or >&2), which would leave no trace in the
# words; it leaves this mark in its place and parse() reads it, so the segment is not plain (no
# redirect at all in a plain segment, whatever its target). A >| shows as a > word.
DUP_MARK = "\x00dup"


# A plain word: letters, digits and . _ - / = : , only; a quoted string (it holds a blank) is plain
# when it holds no $ or backtick. A redirect, glob, $, brace or tilde anywhere makes the word not plain.
PLAIN_CHARS = re.compile(r"[A-Za-z0-9._/=:,-]+")


def plain_word(w):
    if any(c.isspace() for c in w):
        return not re.search(r"[${}\[\]*?~\\`]", w)   # a quoted string, with no glob, brace, ~, \ or $
    return bool(PLAIN_CHARS.fullmatch(w))


# What may change which program a bare gh runs: a PATH assignment (also +=, env PATH=...), a
# PATH export or declaration, an alias named gh, a function named gh. PATH matches as a whole word only.
PATH_ASSIGN = re.compile(r"(?<![A-Za-z0-9_])PATH\+?=")
PATH_EXPORT = re.compile(r"(?<![A-Za-z0-9_])(?:export|declare|typeset|readonly)\s[^;&|\n]*(?<![A-Za-z0-9_])PATH(?![A-Za-z0-9_])")
GH_REDEFINED = re.compile(r"(?<![A-Za-z0-9_.-])(?:alias\s+gh=|function\s+gh(?![A-Za-z0-9_.-])|gh\s*\(\s*\))")
# The board add is refused when the command names GH_HOST at all (a copy of the text with every quote,
# backslash and $ removed is searched, so G'H'_HOST, GH\_HOST and GH_HOS$'T' are seen), github.com included.
GH_HOST_NAME = re.compile(r"(?<![A-Za-z0-9_])GH_HOST(?![A-Za-z0-9_])")


class Segment(list):
    """The words of one simple command; plain: every word is plain and the text has no hidden redirect."""
    plain = False


def gh_dir_hit(w):
    """Whether the word W names gh's config or data dir, or a parent of them, once /./ and runs of / are
    collapsed."""
    path = re.sub(r"/+", "/", w)
    while "/./" in path:
        path = path.replace("/./", "/")
    return bool(GH_DIR_PATH.search(path) or PARENT_DIR.search(path))


# A reader never writes (find and sed can, so they are not here); a command word that is anything else
# counts as a config change when any of its words holds gh's config or data path.
GH_DIR_READERS = {"ls", "cat", "head", "tail", "grep", "egrep", "fgrep", "wc", "stat", "file", "du",
                  "diff", "cmp", "realpath", "readlink", "echo", "printf", "test", "["}
# A plain top-level key of config.yml: a name, a colon, then a blank, a comment or the end of the line.
TOP_KEY = re.compile(r"[A-Za-z_][A-Za-z0-9_-]*:(?:[ \t].*)?")
REPO_WORD = re.compile(r"(?:[\w.-]+/)?[\w.-]+/[\w.-]+")
URL_OWNER = re.compile(r"https?://[^/\s]+/([^/\s]+)/", re.I)
# A word that ends in a literal /NAME: $HOME/bin/tool, $(git rev-parse --show-toplevel)/x.sh.
LITERAL_TAIL = re.compile(r".*/[\w.+-]+")
# The groups of gh: a word after a substituted command word that isn't one of these is plainly not gh.
GH_GROUPS = set(READS) | {"api", "project", "codespace"}
# gh's own top-level words as of gh 2.103.0 (source: `gh help` plus each command's ALIASES): its commands,
# built-in aliases and help topics. The unknown-word rule never applies to one of these; one that is not in
# GH_GROUPS gets the old check (check_write). Trusted only for a gh no newer than
# GH_COMMANDS_VERSION.
GH_COMMANDS_VERSION = (2, 103, 0)
GH_COMMANDS = {
    "auth", "browse", "codespace", "discussion", "gist", "issue", "org", "pr", "project", "release", "repo",
    "skill", "cache", "run", "workflow", "agent-task", "alias", "api", "attestation", "completion", "config",
    "copilot", "extension", "gpg-key", "label", "licenses", "preview", "ruleset", "search", "secret",
    "ssh-key", "status", "variable", "help", "version",
    "cs", "skills", "agent-tasks", "agent", "agents", "at", "extensions", "ext", "rs", "a11y",
    "accessibility", "actions", "environment", "exit-codes", "formatting", "mintty", "reference", "telemetry",
}
GH_COMMAND_ALIASES = {
    "cs": "codespace", "skills": "skill", "agent-tasks": "agent-task", "agent": "agent-task",
    "agents": "agent-task", "at": "attestation", "extensions": "extension", "ext": "extension",
    "rs": "ruleset", "a11y": "accessibility",
}
API_WRITE_FLAGS = {"-X", "--method", "-f", "-F", "--field", "--raw-field", "--input"}
# gh's real subcommands per group. After a substituted word, only a word in this table can be a write;
# gh rejects any other and writes nothing (so prose after a backtick in a commit message isn't refused).
GH_SUBS = {
    "pr": {"checkout", "checks", "close", "comment", "create", "diff", "edit", "list", "lock", "merge", "ready",
           "reopen", "revert", "review", "status", "unlock", "update-branch", "view"},
    "issue": {"artifact", "close", "comment", "create", "delete", "develop", "edit", "list", "lock", "pin", "reopen", "status",
              "transfer", "unlock", "unpin", "view"},
    "release": {"create", "delete", "delete-asset", "download", "edit", "list", "upload", "verify",
                "verify-asset", "view"},
    "label": {"clone", "create", "delete", "edit", "list"},
    "repo": {"archive", "autolink", "clone", "create", "credits", "delete", "deploy-key", "edit", "fork",
             "gitignore", "license", "list", "read-dir", "read-file", "rename", "set-default", "sync", "unarchive", "view"},
    "run": {"cancel", "delete", "download", "list", "rerun", "view", "watch"},
    "workflow": {"disable", "enable", "list", "run", "view"},
    "secret": {"delete", "list", "set"},
    "variable": {"delete", "get", "list", "set"},
    "cache": {"delete", "list"},
    "ruleset": {"check", "list", "view"},
    "gist": {"clone", "create", "delete", "edit", "list", "rename", "view"},
    "auth": {"login", "logout", "refresh", "setup-git", "status", "switch", "token"},
    "config": {"clear-cache", "get", "list", "set"},
    "alias": {"delete", "import", "list", "set"},
    "extension": {"browse", "create", "exec", "install", "list", "remove", "search", "upgrade"},
    "ssh-key": {"add", "delete", "list"},
    "gpg-key": {"add", "delete", "list"},
    "org": {"list"},
    "attestation": {"download", "inspect", "trusted-root", "verify"},
    "codespace": {"code", "cp", "create", "delete", "edit", "jupyter", "list", "logs", "ports", "rebuild", "ssh",
                  "stop", "view"},
    "project": {"close", "copy", "create", "delete", "edit", "field-create", "field-delete", "field-list",
                "item-add", "item-archive", "item-create", "item-delete", "item-edit", "item-list", "link",
                "list", "mark-template", "unlink", "view"},
}
# gh 2.103.0 subcommand aliases, from each subcommand's own --help: (group, alias) -> the real subcommand.
# The subcommand is normalised through this before every check keyed on it.
ALIASES = {
    ("pr", "new"): "create", ("pr", "ls"): "list", ("pr", "co"): "checkout",
    ("issue", "new"): "create", ("issue", "ls"): "list",
    ("release", "new"): "create", ("release", "ls"): "list",
    ("label", "ls"): "list",
    ("repo", "new"): "create", ("repo", "ls"): "list",
    ("run", "ls"): "list",
    ("workflow", "ls"): "list",
    ("secret", "remove"): "delete", ("secret", "ls"): "list",
    ("variable", "remove"): "delete", ("variable", "ls"): "list",
    ("cache", "ls"): "list",
    ("ruleset", "ls"): "list",
    ("gist", "new"): "create", ("gist", "ls"): "list",
    ("config", "ls"): "list",
    ("alias", "ls"): "list",
    ("extension", "ls"): "list", ("extension", "uninstall"): "remove",
    ("ssh-key", "ls"): "list",
    ("gpg-key", "ls"): "list",
    ("org", "ls"): "list",
    ("codespace", "ls"): "list",
    ("project", "ls"): "list",
}
# A mutation or subscription operation: at the start of the document or after a }, past blanks, commas and
# a byte order mark (all ignored by GraphQL). Strings and comments are taken out first.
OPERATION = re.compile(r"(?:\A|\})[\s,\ufeff]*(?:mutation|subscription)\b")
# A field value that is wholly a shell variable ($Q, ${Q}): read at run time.
RUNTIME_VALUE = re.compile(r"\$\{?[A-Za-z_][A-Za-z0-9_]*\}?")
# $NAME inside a value: with no brace in the value it is a shell variable ("$F$Q"), not a GraphQL $var.
SHELL_NAME = re.compile(r"\$[A-Za-z_]")
# The one org project items may be added to is named by a file in the config folder: no other mutation and
# no other project. A test rewrites ONLY this line, in a copy (None: <passwd home>/.config/crewkit).
T_CONFIG_DIR = None
BOARD_FILE = "gh-target-board"
BOARD_ID = re.compile(r"PVT_[A-Za-z0-9_-]{1,64}")
# The one allowed query, with each run of blanks, newlines and commas collapsed to one space and trimmed:
# mutation, an optional operation name, optional variables of type ID! only, then exactly one
# addProjectV2ItemById (no alias) with a projectId and a contentId (a string literal or a $variable) and
# the selection item { id }. Nothing else may stand before, between or after (no comment, no second field).
BOARD_ADD_QUERY = re.compile(
    r"mutation(?:\s+\w+)?\s*"
    r"(?:\(\s*\$\w+\s*:\s*ID!(?:\s*\$\w+\s*:\s*ID!)*\s*\)\s*)?"
    r"\{\s*addProjectV2ItemById\s*\(\s*input\s*:\s*\{\s*"
    r"projectId\s*:\s*(?:\"(?P<plit>[^\"\\]*)\"|\$(?P<pvar>\w+)\b)\s*"
    r"contentId\s*:\s*(?:\"(?P<clit>[^\"\\]*)\"|\$(?P<cvar>\w+)\b)\s*"
    r"\}\s*\)\s*\{\s*item\s*\{\s*id\s*\}\s*\}\s*\}")
GRAPHQL_NOISE = re.compile(r'"""(?:[^"\\]|\\.|"(?!""))*"""|"(?:[^"\\\n]|\\.)*"|#[^\n\r]*')


def graphql_writes(query):
    """Whether the GraphQL text QUERY holds a mutation or subscription operation."""
    return bool(OPERATION.search(GRAPHQL_NOISE.sub(lambda m: "" if m.group()[0] == "#" else '""', query)))
# A word worth reading as a command line of its own: not a plain token, and it may hold gh.
NESTED = re.compile(r"[\s;&|()`]|\$\(")
MAX_DEPTH = 3
# The second look: its time limit, and the tests for a trace of gh. Every one takes time linear in
# the text's length: no nested quantifiers, and a run of backslashes is matched once. STRING_ESCAPE reads the
# full-length escapes, SHORT_ESCAPE also the shorter ones a shell takes; each makes a copy of its own.
SECOND_LOOK_SECONDS = 2
ESCAPE_FORMS = (r"(?<!\\)\\+(x[0-9a-fA-F]{%s}|u[0-9a-fA-F]{%s}|U[0-9a-fA-F]{%s}|N\{[^{}\n]{1,100}\}"
                r"|0[0-7]{1,3}|[1-7][0-7]{0,2}|[ntrabfv0])")
STRING_ESCAPE = re.compile(ESCAPE_FORMS % ("2", "4", "8"))
SHORT_ESCAPE = re.compile(ESCAPE_FORMS % ("1,2", "1,4", "1,8"))
GH_TRACE = re.compile(r"(?<![a-z0-9])gh(?![a-z0-9])")
LONE_G = re.compile(r"(?<![a-z0-9])g(?![a-z0-9])")
LONE_H = re.compile(r"(?<![a-z0-9])h(?![a-z0-9])")
TRACE_WORD = re.compile(r"[a-z0-9_-]+")
# Every word that can be a write subcommand of some group: a subcommand or an alias of one.
SUB_WORDS = set().union(*GH_SUBS.values()) | {alias for _, alias in ALIASES}


class Refuse(Exception):
    pass


def refuse(why, name_target=True):
    """The refusal text. NAME_TARGET False leaves out the -R advice (gh repo fork takes no -R)."""
    advice = "Name the target with -R %s/<repo>; the hook" % ALLOWED_OWNER if name_target else "The hook"
    return "gh-target-hook: refused: %s. %s only lets gh write to a repo owned by %s." % (
        why, advice, ALLOWED_OWNER)


def no_target(what, text=NO_TARGET):
    return ("gh-target-hook: refused: %s (%s). The hook only lets gh write to a repo owned by %s."
            % (text, what, ALLOWED_OWNER))


def heredoc_is_live(prefix):
    """Whether a << after PREFIX (the text of its line before it) opens a heredoc: not in quotes (a
    $( inside double quotes opens a command again), not in $(( )) or (( )), not in a comment, and not
    after a backslash that makes the first < a literal."""
    single = double = False
    stack, i = [], 0
    while i < len(prefix):
        c = prefix[i]
        if c == "\\":
            if i + 1 >= len(prefix):
                return False
            i += 2
            continue
        if single:
            single = c != "'"
        elif c == "'" and not double:
            single = True
        elif c == '"':
            double = not double
        elif c == "#" and not double and (i == 0 or prefix[i - 1] in " \t;&|("):
            return False
        elif c == "$" and prefix[i + 1:i + 2] == "(":
            if prefix[i + 2:i + 3] == "(":
                stack.append("arith")
                i += 3
                continue
            stack.append(double)
            double = False
            i += 2
            continue
        elif c == ")" and stack and not double:
            top = stack.pop()
            if top != "arith":
                double = top
        i += 1
    if single or double or "arith" in stack:
        return False
    return prefix.count("((") <= prefix.count("))")


def quote_left_open(text):
    """Whether TEXT (the lines before a heredoc opener, and the opener's line up to it) ends inside a single
    or double quote. A comment and a backslash-escaped character don't count. A $( inside double quotes
    opens a command: a quote in it opens a level of its own and doesn't close the outer one, which comes
    back at the matching ) (a stack, as in heredoc_is_live)."""
    single = double = False
    stack = []
    i = 0
    while i < len(text):
        c = text[i]
        if c == "\\" and not single:
            i += 2
            continue
        if single:
            single = c != "'"
        elif c == "'" and not double:
            single = True
        elif c == '"':
            double = not double
        elif c == "$" and text[i + 1:i + 2] == "(":
            arith = text[i + 2:i + 3] == "("
            stack.append((arith, double))
            double = False
            i += 3 if arith else 2
            continue
        elif c == ")" and stack and not double:
            arith, double = stack.pop()
            if arith and text[i + 1:i + 2] == ")":
                i += 1
        elif c == "#" and not double and (i == 0 or text[i - 1] in " \t;&|(\n"):
            j = text.find("\n", i)
            if j < 0:
                break
            i = j
            continue
        i += 1
    return single or double


def heredoc_receiver(prefix):
    """The command word that receives a heredoc opened after PREFIX (the text of its line before it): the
    first word of the simple command, past assignments and keywords. "" if there is none."""
    for w in re.split(r"[;&|(`]", prefix)[-1].split():
        if w in COMMAND_PREFIX or ASSIGNMENT.fullmatch(w):
            continue
        return os.path.basename(w)
    return ""


def data_sink(word, line):
    """Whether WORD, the command on LINE that gets a heredoc or a pipe, is a data sink. git and gh are only
    when LINE holds no alias word and no -c word (they run a configured command then)."""
    return word in HEREDOC_DATA_SINKS and not (word in ("git", "gh") and ALIAS_WORD.search(line))


def stages_are_sinks(line):
    """Whether the command after each | (not ||), |&, >( and <( on LINE is a data sink, so that no later
    stage can run what a sink heredoc feeds it. A quoted word is not read (a | in a string is no stage)."""
    flat = QUOTED.sub("Q", line)
    return all(data_sink(heredoc_receiver(re.split(r"[;&|()`]", flat[m.end():])[0]), line)
               for m in PIPE_STAGE.finditer(flat))


def line_heredocs(line, before=""):
    """The (delimiter, tabs stripped, whether the reader is on PYTHON_READERS) triples of the heredocs
    opened on LINE (BEFORE is the text of the lines
    before it), or [] if there are none or it is unclear (the body is then kept and read as commands): a
    << in quotes (also one left open by the lines before) or arithmetic, a $'...' before it, a shell on
    the line that would run the body, a receiver or another stage that isn't a known data sink, or an
    opener that isn't a plain word."""
    found = list(HEREDOC_ANY.finditer(line))
    if not found:
        return []
    heads = [before + "\n" + line[:m.start()] for m in found]
    if any(quote_left_open(h) for h in heads):
        return []
    if any("$'" in h for h in heads):
        return []
    if any(os.path.basename(w) in SHELLS for w in re.split(r"[^\w./-]+", line)):
        return []
    if not stages_are_sinks(line):
        return []
    receivers = [heredoc_receiver(line[:m.start()]) for m in found]
    if not all(data_sink(r, line) or r in PYTHON_READERS for r in receivers):
        return []
    if not all(heredoc_is_live(line[:m.start()]) for m in found):
        return []
    understood = [HEREDOC.match(line, m.start()) for m in found]
    if not all(understood):
        return []
    if any(r in PYTHON_READERS and not m.group(2) for r, m in zip(receivers, understood)):
        return []   # an unquoted delimiter: bash expands a backtick in the body
    return [(m.group(3), m.group(1) == "-", r in PYTHON_READERS) for r, m in zip(receivers, understood)]


def strip_heredocs(text, taken=None):
    """TEXT without its heredoc bodies (the opener lines stay). A body with no end line stays. The body of
    a quoted heredoc to a PYTHON_READERS reader stays; a backtick that is the only one in the body is read as
    a space. A body with two or more backticks is left as it is (the hook cannot know which one the shell
    sees as unpaired, and a pair is a substitution when the text reaches a shell).

    With TAKEN, a list (the second look), the python bodies are left out too. TAKEN gets one bool for each line
    whose python bodies were left out (whether its opener ends in no backslash and leaves no quote open), and
    False for a line with a heredoc whose end line is missing."""
    lines, out, i = text.split("\n"), [], 0
    while i < len(lines):
        out.append(lines[i])
        i += 1
        j, kept, has_python = i, [], False
        for delim, dash, python in line_heredocs(out[-1], "\n".join(out[:-1])):
            has_python = has_python or python
            start = j
            while j < len(lines) and (lines[j].lstrip("\t") if dash else lines[j]) != delim:
                j += 1
            if j >= len(lines):
                break
            if python and j > start:
                body = "\n".join(lines[start:j])
                if body.count("`") == 1:
                    body = body.replace("`", " ")
                kept += body.split("\n")
            j += 1
        else:
            if taken is not None and has_python:
                taken.append(not out[-1].endswith("\\") and not quote_left_open("\n".join(out)))
                kept = []
            out += kept
            i = j
            continue
        if taken is not None:
            taken.append(False)     # only after the break: an end line is missing
    return "\n".join(out)


def owner_of(value):
    """The owner in OWNER/NAME or HOST/OWNER/NAME; any other value is returned whole."""
    parts = value.split("/")
    if len(parts) >= 3:
        return parts[-2]
    return parts[0]


def strip_eq(value):
    """pflag takes -X=VALUE for a shorthand flag."""
    return value[1:] if value.startswith("=") else value


def expand_clusters(args, bools, values):
    """(ARGS with each short flag cluster split into its flags, whether a cluster has an unknown letter).
    -dR X becomes -d -R X, -RX becomes -R X, -X=POST becomes -X POST. The word after a lone value flag is
    that flag's value and is left alone."""
    out, unknown, i = [], False, 0
    while i < len(args):
        a = args[i]
        if len(a) == 2 and a[0] == "-" and a[1] in values:
            out += args[i:i + 2]
            i += 2
            continue
        i += 1
        if len(a) < 3 or a[0] != "-" or not a[1].isalpha():
            out.append(a)
            continue
        if a[1] != "R" and "R" in a[2:]:
            # -fR may be a switch and then -R (pflag takes the last one): no flag table, fail closed.
            unknown = True
            out.append(a)
            continue
        items, j = [], 1
        while j < len(a):
            ch = a[j]
            if ch in values:
                items.append("-" + ch)
                if a[j + 1:]:
                    items.append(strip_eq(a[j + 1:]))
                break
            if ch not in bools:
                unknown, items = True, [a]
                break
            items.append("-" + ch)
            j += 1
        out += items
    return out, unknown


def flag_values(args, long, short=None):
    """Every value given to the flag --LONG / -SHORT in ARGS, in any form (-R X, -RX, -R=X, --repo X,
    --repo=X). Any word that looks like the flag counts, whatever it really is (a value of another
    flag too), so a repeated flag is read at every value."""
    values = []
    for i, a in enumerate(args):
        if a == "--" + long or (short and a == "-" + short):
            if i + 1 < len(args):
                values.append(args[i + 1])
        elif a.startswith("--" + long + "="):
            values.append(a[len(long) + 3:])
        elif short and a.startswith("-" + short) and not a.startswith("--"):
            values.append(strip_eq(a[2:]))
    return values


def judge(what, owner):
    if owner.lower() != ALLOWED_OWNER.lower():
        return refuse("%s would write to the owner %s, not %s" % (what, owner, ALLOWED_OWNER))
    return None


class Context:
    """What the whole command says: GH_REPO assignments. GH_REPO is never a target, but one outside the
    org, or not a literal, refuses every write. config_changed: the command may change gh's config or
    extensions (a config token in the text, or a gh alias/extension write in the segments)."""

    def __init__(self, text):
        self.bad = None       # why every write is refused, or None
        # One copy of the text with every ' " \ and $ removed, so a name hidden by quotes, a backslash or a
        # $-quote (G'H'_CONFIG_DIR, XDG_DATA_HO\ME, HO$'M'E, GH_HOS$'T') is seen. A name built by expansion
        # is not.
        stripped = re.sub(r"['\"\\$]", "", text)
        self.config_changed = bool(CONFIG_TOKEN.search(text) or CONFIG_TOKEN.search(stripped))
        # A changed PATH, or an alias or function named gh, may point gh at another program: the unknown-word
        # loosening is off for the whole command, as for a config change.
        if any(r.search(t) for r in (PATH_ASSIGN, PATH_EXPORT, GH_REDEFINED) for t in (text, stripped)):
            self.config_changed = True
        # The board add needs a command that names GH_HOST nowhere (GH_HOST=github.com included).
        self.gh_host_ok = not GH_HOST_NAME.search(stripped)
        # The tokenizer blanks >& and <& (a duplicated descriptor), so a target written >&WORD is read here.
        for m in re.finditer(r"[<>]&\s*([^\s;&|()<>]*)", text):
            word = m.group(1)
            if not re.fullmatch(r"\d*-?", word) and gh_dir_hit(word):
                self.config_changed = True
        for m in re.finditer(r"(?<![A-Za-z0-9_])GH_REPO=", text):
            rest = text[m.end():]
            if rest[:1] in ("'", '"'):
                end = rest.find(rest[0], 1)
                value, after = (rest[1:end], rest[end + 1:end + 2]) if end > 0 else (rest, "x")
            else:
                n = re.match(r"[^\s;&|()]*", rest).end()
                value, after = rest[:n], rest[n:n + 1]
            if value == "" and after == "":
                continue
            if "$" in value or "`" in value or (after and not re.match(r"[\s;&|()]", after)) or not value:
                self.bad = self.bad or "GH_REPO is set to a value that isn't a literal"
            elif owner_of(value).lower() != ALLOWED_OWNER.lower():
                self.bad = "GH_REPO is set to a repo of the owner %s" % owner_of(value)

    def note_segments(self, segments):
        """Set config_changed when a segment is a gh alias or extension (ext) call that isn't a read, or
        mentions gh's config or data dir: a redirect target (the text after a > inside a word, or the word
        after a word that ends in >), or any word of a segment whose command word is not a known reader."""
        for words in segments:
            for i, w in enumerate(words):
                if ">" in w:
                    parts = w.split(">")
                    targets = parts[1:]
                    if parts[-1] == "" and i + 1 < len(words):
                        targets.append(words[i + 1])
                    if any(gh_dir_hit(t) for t in targets):
                        self.config_changed = True
            start = 0
            while start < len(words) and re.fullmatch(r"[A-Za-z_]\w*=.*", words[start]):
                start += 1
            reader = start < len(words) and "/" not in words[start] and words[start] in GH_DIR_READERS
            if not reader and any(gh_dir_hit(a) for a in words[start:]):
                self.config_changed = True
            for i, w in enumerate(words):
                if os.path.basename(w) != "gh":
                    continue
                args = words[i + 1:]
                while args and args[0].startswith("-"):
                    args = args[2:] if args[0] in ("-R", "--repo") else args[1:]
                if not args or GH_COMMAND_ALIASES.get(args[0], args[0]) not in ("alias", "extension"):
                    continue
                word, sub = split_args(args)
                group = GH_COMMAND_ALIASES.get(word, word)
                verb = ALIASES.get((group, sub), sub)
                if verb is not None and verb not in READS[group]:
                    self.config_changed = True


def repo_words(args):
    """The words of ARGS that look like OWNER/NAME (or HOST/OWNER/NAME) and aren't the value of -R."""
    words = []
    for i, a in enumerate(args):
        if REPO_WORD.fullmatch(a) and not (i > 0 and args[i - 1] in ("-R", "--repo")):
            words.append(a)
    return words


def board_project():
    """The id of the one project an item may be added to, from BOARD_FILE in the config folder, or None (no
    file, a file that does not count, a bad value): then no board add passes."""
    try:
        folder = T_CONFIG_DIR
        if folder is None:
            folder = os.path.join(pwd.getpwuid(os.getuid()).pw_dir, ".config", "crewkit")
        # O_NONBLOCK: a FIFO at the path opens at once and is then refused as no regular file.
        fd = os.open(os.path.join(folder, BOARD_FILE), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o022:
                return None
            with os.fdopen(fd, "rb", closefd=False) as f:
                text = f.read().decode("utf-8")
        finally:
            os.close(fd)
    except (OSError, KeyError, UnicodeError):
        return None
    values = [line for line in text.split("\n") if line and not line.startswith("#")]
    if len(values) != 1 or not BOARD_ID.fullmatch(values[0]):
        return None
    return values[0]


def board_add(fields, methods):
    """The project id named by a gh api graphql call with these -f/-F FIELDS (name=value) and METHODS when
    the call has the shape of the one allowed mutation, add an item to a project and nothing
    else; otherwise None. It holds one query field that is exactly that mutation (BOARD_ADD_QUERY), the
    project as a literal or a variable with a field of its own, the content as a string or a variable, and
    no other field. The caller also requires that the id is board_project()'s, that there is no
    --hostname, or --hostname github.com, and that the command names GH_HOST nowhere (a GH_HOST exported
    earlier in the shell is not seen)."""
    if not all(m.upper() == "POST" for m in methods):
        return None
    pairs = [f.partition("=") for f in fields]
    names = [p[0] for p in pairs]
    if names.count("query") != 1 or len(set(names)) != len(names):
        return None
    values = {p[0]: p[2] for p in pairs}
    query = values["query"]
    if "$(" in query or "`" in query or "$SUB" in query or "${" in query or RUNTIME_VALUE.fullmatch(query):
        return None
    m = BOARD_ADD_QUERY.fullmatch(re.sub(r"[\s,]+", " ", query).strip())
    if not m:
        return None
    used = {"query"}
    project = m.group("plit")
    if project is None:
        pvar = m.group("pvar")
        if pvar == "query":
            return None
        project = values.get(pvar)
        used.add(pvar)
    if m.group("cvar") is not None:
        cvar = m.group("cvar")
        if cvar == "query" or cvar not in values:
            return None
        used.add(cvar)
    return project if set(names) <= used else None


def check_api(args, ctx):
    args, unknown = expand_clusters(args, API_SHORT_BOOL, API_SHORT_VALUE)
    if unknown:
        return refuse("gh api has a short-flag cluster with a letter the hook doesn't know")
    methods, fields, has_input, path, i = [], [], False, None, 0
    hosts = []
    while i < len(args):
        a = args[i]
        if a == "--hostname":
            hosts.append(args[i + 1] if i + 1 < len(args) else "")
            i += 2
            continue
        if a.startswith("--hostname="):
            hosts.append(a.partition("=")[2])
            i += 1
            continue
        if a in ("-X", "--method"):
            methods.append(args[i + 1] if i + 1 < len(args) else "")
            i += 2
            continue
        if a in ("-f", "-F", "--field", "--raw-field"):
            fields.append(args[i + 1] if i + 1 < len(args) else "")
            i += 2
            continue
        if a == "--input":
            has_input = True
            i += 2
            continue
        if a in API_VALUE_FLAGS:
            i += 2
            continue
        if a.startswith("--method="):
            methods.append(a[len("--method="):])
        elif a.startswith(("--field=", "--raw-field=")):
            fields.append(a.partition("=")[2])
        elif a.startswith("--input="):
            has_input = True
        elif not a.startswith("-") and path is None:
            path = a
        i += 1
    if path == "graphql":
        if has_input or any(f.partition("=")[2].startswith("@") for f in fields):
            return refuse("gh api graphql reads its query from a file, which can't be checked")
        project = board_add(fields, methods)
        # The board file is read last: only for a board add that passes everything else.
        if project is not None and ctx.gh_host_ok and all(h.lower() == "github.com" for h in hosts) \
                and project == board_project():
            return None
        for f in fields:
            v = f.partition("=")[2]
            if ("$SUB" in v or "$(" in v or "`" in v or RUNTIME_VALUE.fullmatch(v) or "${" in v
                    or ("{" not in v and SHELL_NAME.search(v))):
                return refuse("gh api graphql's query is read at run time and can't be checked")
        for f in fields:
            if graphql_writes(f.partition("=")[2]):
                return refuse("gh api graphql with a mutation can't be resolved to a repo")
        return None
    methods = [m.upper() for m in methods]
    if any("$" in m or "`" in m for m in methods):
        return refuse("gh api with a method that isn't a literal")
    if not (any(m in WRITE_METHODS for m in methods) or (not methods and (fields or has_input))):
        return None
    if ctx.bad:
        return refuse(ctx.bad)
    m = re.match(r"repos/([^/]+)(?:/|$)", (path or "").split("?", 1)[0].lstrip("/"))
    what = "gh api write to %s" % (path or "")
    if not m or m.group(1) == "{owner}":
        return no_target(what)
    return judge(what, m.group(1))


def before_redirect(v):
    """V up to its first < or >: a shell passes gh only that text, the rest is a redirect."""
    return re.split(r"[<>]", v, maxsplit=1)[0]


def check_project(args, sub, ctx):
    if sub is None or sub in PROJECT_READS:
        return None
    if ctx.bad:
        return refuse(ctx.bad)
    owners = flag_values(args, "owner")
    if not owners or any(o.lower() == "@me" for o in owners):
        return refuse("gh project %s needs --owner %s, not %s" % (sub, ALLOWED_OWNER, "@me" if owners else "none"))
    for o in owners:
        found = judge("gh project %s" % sub, o)
        if found:
            return found
    return None


SELECTOR_GROUPS = {"pr", "issue", "release", "repo"}
# The gh repo subcommands whose bare OWNER/NAME word or URL is the repo they act on. For the others
# (deploy-key, autolink, ...) gh falls back to the default, so a write needs -R.
REPO_TARGET_SUBS = {"create", "edit", "delete", "archive", "unarchive", "fork", "sync", "rename", "view", "clone"}


def check_write(group, sub, lead, args, ctx, word):
    """The refusal for a gh write: GROUP SUB (the real subcommand) with ARGS (the words from the group on,
    where the subcommand is written as WORD, which may be an alias) and LEAD (the -R flags that came
    before the group), or None."""
    if ctx.bad:
        return refuse(ctx.bad)
    what = "gh %s" % " ".join([group] + ([sub] if sub else []))
    args, unknown = expand_clusters(args, SHORT_BOOL, SHORT_VALUE)
    if unknown:
        return refuse("%s has a short-flag cluster with a letter the hook doesn't know" % what)
    # real: a -R/--repo/--org value. selector: the positional that names the target (the next word after
    # the subcommand when it is a URL; the repo of a gh repo command). extra: any other URL or OWNER/NAME
    # word, which must pass too and is never a target.
    everything = lead + args
    # -o is --org for gh secret and variable (gh writes the org's secret and ignores -R then).
    repo_raw = flag_values(everything, "repo", "R")
    org_raw = flag_values(everything, "org", "o" if group in ("secret", "variable") else None)
    # A shell passes gh only the text before the first < or > of a word (the rest is a redirect), so that
    # text is what gh reads and what is judged.
    repo_values = [before_redirect(v) for v in repo_raw]
    org_values = [before_redirect(v) for v in org_raw]
    real = [owner_of(v) for v in repo_values] + org_values
    # The target values as written, for the redirect checks. A gh repo positional is not here: REPO_WORD
    # can't hold < or >, so a word with one is no target at all and the write is refused for want of one.
    target_words = repo_raw + org_raw
    extra = [m.group(1) for m in map(URL_OWNER.match, everything) if m]
    selector = []
    rest = args[args.index(word) + 1:] if word in args else []
    takes_repo = group != "repo" or sub in REPO_TARGET_SUBS
    url = before_redirect(rest[0]) if rest else ""
    if URL_OWNER.match(url) and group in SELECTOR_GROUPS and takes_repo:
        selector.append(URL_OWNER.match(url).group(1))
        target_words.append(rest[0])
    if group == "repo":
        words = repo_words(rest)
        chosen = [w for i, w in enumerate(rest) if w in words and not (i > 0 and rest[i - 1].startswith("-"))]
        chosen = chosen[:1] if takes_repo else []
        selector += [owner_of(w) for w in chosen]
        extra += [owner_of(w) for w in words if w not in chosen]
    if any(v.startswith(("<", ">")) for v in target_words):
        return refuse("a target value starts with a redirect")
    if any("/" in v[len(before_redirect(v)):] for v in target_words):
        return refuse("a target value holds a redirect")
    second = [owner_of(v) for v in flag_values(args, "branch-repo")] if sub == "develop" else []
    if group == "issue" and sub == "transfer":
        second += [owner_of(w) for w in repo_words(rest)]
    for owner in real + selector + extra + second:
        found = judge(what, owner)
        if found:
            return found
    if group == "repo" and sub == "fork" and not org_values:
        return refuse("gh repo fork needs --org %s" % ALLOWED_OWNER, name_target=False)
    if real or selector:
        return None
    if group == "repo" and takes_repo and sub != "rename":
        return no_target(what, REPO_NO_TARGET)
    return no_target(what)


def split_args(args):
    """(group, subcommand or None): the subcommand is the first word that isn't a flag or the value of -R
    (cobra takes flags before it)."""
    i = 1
    while i < len(args):
        if args[i] in ("-R", "--repo"):
            i += 2
        elif args[i].startswith("-"):
            i += 1
        else:
            return args[0], args[i]
    return args[0], None


def wants_help(args):
    """--help or -h, unless it directly follows another flag (that could be the flag's value)."""
    return any(a in ("--help", "-h") and (i == 0 or not args[i - 1].startswith("-")) for i, a in enumerate(args))


_EXTRA = []


def env_dir(name, default):
    """The value of the environment variable NAME when it is set and not empty, else DEFAULT."""
    return os.environ.get(name) or default


def gh_aliases(path):
    """The alias names in the gh config file at PATH (a set), or None when it can't be read or parsed."""
    try:
        with open(path, encoding="utf-8") as f:
            lines = f.read().splitlines()
    except FileNotFoundError:
        return set()
    except (OSError, UnicodeError):
        return None
    names = set()
    first = next((l for l in lines if l.strip() and not l.lstrip().startswith("#")), None)
    if first is not None and first[0].isspace():
        return None
    for line in lines:
        if line.strip() and not line[0].isspace() and not line.startswith("#") and not TOP_KEY.fullmatch(line):
            return None
    holding = [n for n, line in enumerate(lines) if "aliases" in line]
    if not holding:
        return names
    if len(holding) > 1:
        return None
    i = holding[0]
    if not re.fullmatch(r"aliases:[ \t]*(#.*)?", lines[i]):
        return None
    indent = None
    for line in lines[i + 1:]:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        width = len(line) - len(line.lstrip())
        if width == 0:
            break
        if indent is None:
            indent = width
        if width > indent:
            continue
        m = re.fullmatch(r"\s*(?:'([\w.-]+)'|\"([\w.-]+)\"|([\w.-]+))\s*:(?:\s.*)?", line)
        if width < indent or not m:
            return None
        names.add(m.group(1) or m.group(2) or m.group(3))
    return names


def gh_extensions(path):
    """The names of the gh extensions installed under PATH (a set), or None when it can't be listed."""
    try:
        entries = os.listdir(path)
    except FileNotFoundError:
        return set()
    except OSError:
        return None
    return {e[3:] for e in entries if e.startswith("gh-") and len(e) > 3}


def gh_extra_words():
    """The gh alias names and installed extension names (a set), or None when they can't be known."""
    if not _EXTRA:
        home = os.path.expanduser("~")
        config = env_dir("GH_CONFIG_DIR", None) or os.path.join(env_dir("XDG_CONFIG_HOME", home + "/.config"), "gh")
        data = os.path.join(env_dir("XDG_DATA_HOME", home + "/.local/share"), "gh", "extensions")
        aliases, extensions = gh_aliases(os.path.join(config, "config.yml")), gh_extensions(data)
        _EXTRA.append(None if aliases is None or extensions is None else aliases | extensions)
    return _EXTRA[0]


_VERSION = []


def gh_version():
    """The version of the first gh on PATH as a tuple (X, Y, Z), or None when it can't be read. Asked once."""
    if not _VERSION:
        version = None
        try:
            path = shutil.which("gh")
            if path:
                r = subprocess.run([path, "--version"], capture_output=True, text=True, timeout=5)
                m = re.match(r"gh version (\d+)\.(\d+)\.(\d+)", (r.stdout.splitlines() or [""])[0])
                if r.returncode == 0 and m:
                    version = tuple(int(g) for g in m.groups())
        except (OSError, subprocess.SubprocessError, UnicodeError, ValueError):
            version = None
        _VERSION.append(version)
    return _VERSION[0]


def check_gh(args, ctx, plain=False):
    """What is refused in the arguments of gh (the words after it), or None. PLAIN: the whole segment is
    plain; only then does the unknown-word rule apply."""
    if not args or wants_help(args):
        return None
    lead = []   # -R flags before the group: gh -R x/y pr create
    while args and args[0].startswith("-") and args[0] not in TOP_FLAG_READS:
        a = args[0]
        if a in ("-R", "--repo"):
            lead += args[:2]
            args = args[2:]
        elif a.startswith("--repo=") or (a.startswith("-R") and not a.startswith("--")):
            lead.append(a)
            args = args[1:]
        else:
            return refuse("gh %s isn't a known read" % a)
    if not args or args[0].startswith("-"):
        return None
    group, word = split_args(args)
    if plain and group not in GH_GROUPS and group not in GH_COMMANDS:
        extra = gh_extra_words()
        if extra is not None and group not in extra and not ctx.config_changed:
            version = gh_version()
            if version is not None and version <= GH_COMMANDS_VERSION:
                return None
    sub = ALIASES.get((group, word), word)
    if group == "api":
        return check_api(args[1:], ctx)
    if group == "project":
        return check_project(args, sub, ctx)
    if group in READS and (sub is None or READS[group] is None or sub in READS[group]):
        return None
    return check_write(group, sub, lead, args, ctx, word)


def unquoted_newlines(text):
    """TEXT with each newline outside quotes read as ;. One inside quotes stays (it is data)."""
    out, quote, i = [], None, 0
    while i < len(text):
        c = text[i]
        if c == "\\" and quote != "'":
            out.append(text[i:i + 2])
            i += 2
            continue
        if quote:
            quote = None if c == quote else quote
        elif c in "'\"":
            quote = c
        elif c == "\n":
            c = " ; "
        out.append(c)
        i += 1
    return "".join(out)


def ansi_c(m):
    """The word for the ANSI-C quoting $'...' in M, decoded and quoted again."""
    try:
        if not m.group(1).isascii():
            raise ValueError
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            return shlex.quote(codecs.decode(m.group(1), "unicode_escape"))
    except (ValueError, UnicodeError):
        return "'" + m.group(1) + "'"


def dollar_quotes(text):
    """TEXT with $'...' decoded and $"..." read as "...": bash does that before the word is read."""
    text = re.sub(r"(?<![\w'\"\\$])\$'((?:[^'\\]|\\.)*)'", ansi_c, text)
    return re.sub(r"(?<![\w'\"\\$])\$\"", '"', text)


def tokenize(text):
    """The words and separators of TEXT; where shlex can't read it (an unclosed quote, $'..\\'..'), the
    quotes are dropped and the rest is split on whitespace and separators."""
    text = dollar_quotes(text.replace("\\\n", " "))
    text = re.sub(r"\d*[<>]+&\d*-?", " " + DUP_MARK + " ", text)   # parse() takes the mark out of the words
    text = re.sub(r"&>>?", " >", text)
    text = unquoted_newlines(text)
    try:
        lexer = shlex.shlex(text, posix=True, punctuation_chars=";&|()")
        lexer.whitespace_split = True
        lexer.commenters = ""
        return list(lexer)
    except ValueError:
        return re.findall(r"[;&|()]+|[^\s;&|()'\"]+", text)


def find_substitution(text):
    """The index of the first $(...) substitution outside single quotes, or backtick substitution outside
    single quotes, in TEXT, or -1. A $(...) inside double quotes counts too: its body starts a fresh quoting
    context, as in bash, so it is hoisted as a statement of its own and the double-quoted word keeps a $SUB
    word in its place. $(( )) is arithmetic."""
    single = double = False
    i = 0
    while i < len(text):
        c = text[i]
        if c == "\\" and not single:
            i += 2
            continue
        if single:
            single = c != "'"
        elif double:
            if c == "`" or (c == "$" and text[i + 1:i + 2] == "(" and text[i + 2:i + 3] != "("):
                return i
            double = c != '"'
        elif c == "'":
            single = True
        elif c == '"':
            double = True
        elif c == "`" or (c == "$" and text[i + 1:i + 2] == "(" and text[i + 2:i + 3] != "("):
            return i
        i += 1
    return -1


def hoist_substitutions(text, nested=False):
    """TEXT with each unquoted $(...) or backtick substitution, wherever it sits, replaced in place by one
    word: $SUB, or $SUB/NAME when a literal /NAME follows it with no blank (NAME is gh for
    `$(which gh)/../gh`). Its body is added at the end as a statement of its own. `sudo -u x $(which gh)
    pr view 1` becomes `sudo -u x $SUB pr view 1 ; which gh`, so the words around the substitution keep
    their places and the words after it stay its arguments, whatever stood before it. A ( or ) inside quotes
    in the body, or after a backslash, is text and neither opens nor closes the substitution. A backtick
    that is never closed is refused, unless NESTED (TEXT is a quoted word read again as a command line):
    there bash would reject the line, so the lone backtick is read as a blank and the rest is still checked."""
    for _ in range(200):
        p = find_substitution(text)
        if p < 0:
            return text
        i = p + (1 if text[p] == "`" else 2)
        if text[p] == "`":
            j = text.find("`", i)
            if j < 0:
                if not nested:
                    raise Refuse("a backtick is never closed")
                text = text[:p] + " " + text[i:]
                continue
            inner, after = text[i:j], j + 1
        else:
            depth, j = 1, i
            single = double = False
            while j < len(text) and depth:
                c = text[j]
                if c == "\\" and not single:
                    j += 2
                    continue
                if single:
                    single = c != "'"
                elif double:
                    double = c != '"'
                elif c == "'":
                    single = True
                elif c == '"':
                    double = True
                else:
                    depth += (c == "(") - (c == ")")
                j += 1
            if depth:
                raise Refuse("a substitution is never closed")
            inner, after = text[i:j - 1], j
        raw = re.match(r"[^\s;&|()]*", text[after:]).group()
        name = raw.rpartition("/")[2] if "/" in raw else ""
        word = "$SUB/" + name if re.fullmatch(r"[\w.+-]+", name) else "$SUB" + raw
        text = text[:p] + word + text[after + len(raw):] + " ; " + inner
    raise Refuse("substitutions nested deeper than the hook follows")


def looks_like_gh_write(args):
    """Whether ARGS (the words after a command word the hook can't read) look like a gh write: the first
    word is a gh group and (group, subcommand) isn't a known read, or gh api with a method or a field."""
    while args and args[0].startswith("-"):
        if args[0] in ("-R", "--repo"):
            args = args[2:]
        elif args[0].startswith("--repo=") or (args[0].startswith("-R") and not args[0].startswith("--")):
            args = args[1:]
        else:
            return False
    if not args or args[0] not in GH_GROUPS:
        return False
    group, sub = split_args(args)
    sub = ALIASES.get((group, sub), sub)
    if group == "api":
        return any(a.upper() in WRITE_METHODS or a.partition("=")[0] in API_WRITE_FLAGS
                   or (a[:1] == "-" and a[1:2] != "-" and any(c in a[1:] for c in "XfF")) for a in args[1:])
    if sub not in GH_SUBS.get(group, ()):
        return False
    if group == "project":
        return sub not in PROJECT_READS
    return not (group in READS and (READS[group] is None or sub in READS[group]))


def substituted_word(w, rest):
    """Whether W, a word that holds $ or a backtick (a substitution or a variable, and not a path ending in
    a literal /NAME), is followed by REST that looks like a gh write. A backtick can't reach here from a
    command line (hoisting takes each one out first), so a leftover one is read like a $ as defence."""
    return ("$" in w or "`" in w) and not LITERAL_TAIL.fullmatch(w) and looks_like_gh_write(rest)


def parse(text, depth, tainted=False):
    """The simple commands of TEXT as lists of words, those of any word that may hold gh after the
    command that holds it."""
    if depth > MAX_DEPTH:
        raise Refuse("a command nested deeper than the hook follows")
    text = hoist_substitutions(text, depth > 0)
    segments, words, marks, hidden = [], [], [], False
    for tok in tokenize(text) + [";"]:
        marked = DUP_MARK in tok
        if marked:
            hidden = True      # a >& or <& redirect (the tokenizer blanked it): this segment is not plain
            tok = tok.replace(DUP_MARK, " ")
            if not tok.strip():
                continue
        if not SEPARATOR.fullmatch(tok):
            words.append(tok)
            marks.append(marked)
            continue
        if words:
            words = Segment(words)
            words.plain = not tainted and not hidden and all(plain_word(w) for w in words)
            segments.append(words)
            for w, m in zip(words, marks):
                if NESTED.search(w) and ("gh" in w or "post-public.sh" in w or "$SUB" in w
                                         or "`" in w or "$(" in w):
                    # a word that held a >& or <& is re-read with its mark gone: taint its segments
                    segments += parse(w, depth + 1, tainted or m)
        words, marks, hidden = [], [], False
    return segments


def read_escape(m):
    """The character of the string escape matched by STRING_ESCAPE; a blank for \\n, \\t and the like."""
    e = m.group(1)
    if e[0] in "ntrabfv":
        return " "
    if e[0] == "N":
        return unicodedata.lookup(e[2:-1])
    return chr(int(e[1:], 16) if e[0] in "xuU" else int(e, 8))


def writes_after(group, words):
    """Whether one of WORDS, those that follow GROUP, makes it a write: a write subcommand of the group, or for
    api a write method or flag (case already dropped)."""
    if group == "api":
        return any(w.upper() in WRITE_METHODS or w in {f.lower() for f in API_WRITE_FLAGS}
                   or (w[:1] == "-" and w[1:2] != "-" and ("x" in w or "f" in w)) for w in words)
    return any(looks_like_gh_write([group, w]) for w in words)


def trace_in(text):
    """Whether TEXT, already lower case, has a trace of gh (see the second look at the top)."""
    if GH_TRACE.search(text) or (LONE_G.search(text) and LONE_H.search(text)):
        return True
    if "postpublic" in re.sub(r"[^a-z0-9]", "", text):
        return True
    joined = text.replace("\\\n", "")
    bare = re.sub(r"['\"\\`]", "", joined)          # a word split by quotes (p""r) reads whole, as a shell reads it
    undollared = re.sub(r"['\"\\`$]", "", joined)   # and one split by an empty dollar-quote (p$''r)
    for copy in (text, bare, undollared):
        words = TRACE_WORD.findall(copy)
        first, last = {}, {}                        # a group's first place, every word's last: one pass
        for i, word in enumerate(words):
            last[word] = i
            group = GH_COMMAND_ALIASES.get(word, word)
            if group in GH_GROUPS:
                first.setdefault(group, i)
        for group, i in first.items():
            if group == "api":                      # any word after it may be a method or a flag
                later = set(words[i + 1:])
            else:
                later = [w for w in SUB_WORDS if last.get(w, -1) > i]
            if writes_after(group, later):
                return True
    return False


def has_gh_trace(command):
    """Whether COMMAND, heredoc bodies included, has a trace of gh, as written or with string escapes read."""
    readings = (command, STRING_ESCAPE.sub(read_escape, command), SHORT_ESCAPE.sub(read_escape, command))
    return any(trace_in(text) for text in {r.lower() for r in readings})


class TooSlow(BaseException):
    """The time limit of the second look. Not an Exception, so no handler on the way takes it for an error."""


def within(seconds, work):
    """WORK(), or TooSlow after SECONDS. Raises where no timer can be set; the old handler and timer go back."""
    def stop(signum, frame):
        raise TooSlow

    old_handler = signal.signal(signal.SIGALRM, stop)
    try:
        old_timer = signal.setitimer(signal.ITIMER_REAL, seconds)
        try:
            return work()
        finally:
            signal.setitimer(signal.ITIMER_REAL, *old_timer)
    finally:
        signal.signal(signal.SIGALRM, signal.SIG_DFL if old_handler is None else old_handler)


def rest_passes(rest, ctx):
    """Whether REST, a command without its python bodies, is read and passes, with the unknown-word rule off."""
    try:
        segments = parse(rest, 0)
    except Refuse:
        return False
    ctx.config_changed = True
    return segments_refusal(segments, ctx) is None


def second_look(command, ctx, why):
    """For COMMAND, which parse could not read (WHY): None if it may pass, else the refusal. CTX is the Context
    of the text parse was given. Any error, and the time limit, keep the first refusal."""
    first = refuse(why)

    def look():
        if has_gh_trace(command):
            return first
        taken = []
        rest = strip_heredocs(command, taken)
        if taken and all(taken) and rest_passes(rest, ctx):
            return None
        return ("gh-target-hook: refused: %s. The hook could not read the command: put the script in a file with "
                "the file tools and run it from there. The hook only lets gh write to a repo owned by %s."
                % (why, ALLOWED_OWNER))

    try:
        return within(SECOND_LOOK_SECONDS, look)
    except (Exception, TooSlow):  # noqa: BLE001 - any failure here keeps the refusal
        return first


def check(command):
    """The refusal for COMMAND, or None."""
    text = strip_heredocs(command)
    ctx = Context(text)
    try:
        segments = parse(text, 0)
    except Refuse as e:
        return second_look(command, ctx, str(e))
    return segments_refusal(segments, ctx)


def segments_refusal(segments, ctx):
    """The refusal for the SEGMENTS parse read from a command, or None."""
    ctx.note_segments(segments)
    for words in segments:
        for i, w in enumerate(words):
            rest = words[i + 1:]
            if substituted_word(w, rest):
                return refuse("the word %r is a substitution or a variable that may be gh, and the words "
                              "after it are a gh write" % w)
            if os.path.basename(w) == "gh":
                found = check_gh(rest, ctx, words.plain and w == "gh")   # only the bare name gets the loosening
            elif w.endswith("post-public.sh") and "--" in rest:
                found = check_gh(rest[rest.index("--") + 1:], ctx, False)
            else:
                continue
            if found:
                return found
    return None


def install(argv):
    yes = "--yes" in argv
    rest = [a for a in argv if a != "--yes"]
    if len(rest) > 1 or any(a.startswith("-") for a in rest):
        print("usage: gh-target-hook.py --install [--yes] [SETTINGS]", file=sys.stderr)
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
        print(f"gh-target-hook: can't read {path} ({e.__class__.__name__})", file=sys.stderr)
        return 1
    if not isinstance(settings, dict) or not isinstance(settings.get("hooks", {}), dict):
        print(f"gh-target-hook: {path} isn't a settings object", file=sys.stderr)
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
        shutil.copy2(path, path + ".bak-gh-target")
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
        print("gh-target-hook: refused: the hook input can't be read", file=sys.stderr)
        return 2
    try:
        found = check(command)
    except Exception as e:  # noqa: BLE001 - any failure in the check refuses rather than allows
        print(f"gh-target-hook: refused: the check failed ({e.__class__.__name__})", file=sys.stderr)
        return 2
    if found:
        print(found, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
