"""Tests for push-gate/no-bypass-hook.py, the Claude Code PreToolUse hook that refuses a Bash
command which would skip git's hooks (and so the push gate and the pre-commit scrub)."""
import importlib.util
import json
import pathlib
import random
import re
import shlex
import subprocess
import sys
import time
import unittest

HOOK = pathlib.Path(__file__).resolve().parent.parent / "push-gate" / "no-bypass-hook.py"


def run(command, tool="Bash"):
    payload = json.dumps({"tool_name": tool, "tool_input": {"command": command}})
    return subprocess.run([sys.executable, str(HOOK)], input=payload, capture_output=True, text=True)


# The message-line pattern before the hook's fix, kept as an oracle for "the new pattern matches what the old one
# did". The old regex read its run of option words as (?:\s+VALUE-FLAG\s+VALUE|\s+-OPTION)*, two readings of a value
# flag whose value starts with -, so it backtracked exponentially. The same language is read here piece by piece: the
# prefix up to git, then every position reachable by one option word (each piece matches at most one way from a
# position, since the next piece must start with whitespace), then the old tail from any of those positions.
OLD_PREFIX = re.compile(r"\s*(?:[A-Za-z_]\w*=[^\s$`]*\s+)*(?:(?:sudo|env|command|nice|nohup|time)\s+)*(?:[^\s$`]*/)?git")
OLD_VALUE_FLAG = re.compile(r"\s+(?:-[Cc]|--git-dir|--work-tree|--namespace)\s+[^\s$`]+")
OLD_OPTION = re.compile(r"\s+-[^\s$`]+")
OLD_TAIL = re.compile(
    r"\s+(?:commit|tag|notes|merge)(?=\s)"
    r"(?:(?!\$\(|`).)*(?:\s(?:-[A-Za-z]*m|--message)[=\s]*\"?\$\(\s*cat|\s(?:-[A-Za-z]*F|--file)[=\s]*(?:-|\"?\$\(\s*cat))\s*$")


def old_git_message_line(text):
    """True when the old GIT_MESSAGE_LINE would match text (re.match, from its start)."""
    reached = {j for j in range(3, len(text) + 1) if text[j - 3:j] == "git" and OLD_PREFIX.fullmatch(text, 0, j)}
    todo = list(reached)
    while todo:
        at = todo.pop()
        for piece in (OLD_VALUE_FLAG, OLD_OPTION):
            found = piece.match(text, at)
            if found and found.end() not in reached:
                reached.add(found.end())
                todo.append(found.end())
    return any(OLD_TAIL.match(text, at) for at in reached)


def load_hook():
    spec = importlib.util.spec_from_file_location("no_bypass_hook", HOOK)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class RawAmScanIsLinear(unittest.TestCase):
    """raw_git_am_n reads plain text the hook can't split. Each git word once scanned forward over
    the option words after it, so a run of "git -c" took time quadratic in its length."""

    def timed(self, text):
        scan = load_hook().raw_git_am_n
        started = time.monotonic()
        found = scan(text)
        return found, time.monotonic() - started

    def test_a_run_of_git_and_options_is_read_in_linear_time(self):
        for text, want in (("it's " + "git -c " * 20000, False), ("it's " + "git -C x " * 20000 + "am -n p", True),
                           ("it's " + "git " * 40000 + "am -n p", True), ("it's " + "git -n " * 20000, False),
                           ("it's " + "git am p " * 20000 + "-n", True)):
            with self.subTest(text=text[:20], want=want):
                found, took = self.timed(text)
                self.assertEqual(found, want)
                self.assertLess(took, 1.0)


class MessageLineDoesNotBacktrack(unittest.TestCase):
    """GIT_MESSAGE_LINE had two ways to read a value flag (-C DIR): as one item with its value, or as
    two plain options, so a run of them backtracked exponentially. Each option word has one reading now.
    The old pattern is kept as old_git_message_line, which reads it without an ambiguous quantifier."""

    def timed(self, text):
        regex = load_hook().GIT_MESSAGE_LINE
        started = time.monotonic()
        found = regex.match(text)
        return found, time.monotonic() - started

    def test_a_run_of_value_flags_that_then_fails_is_matched_in_linear_time(self):
        for flag in ("-C", "-c", "--git-dir", "--work-tree", "--namespace"):
            for n in (40, 50000):
                found, took = self.timed("git" + (" " + flag) * n + " zzz")
                self.assertIsNone(found, (flag, n))
                self.assertLess(took, 1.0, (flag, n))

    def test_a_run_of_value_flags_with_values_that_then_fails_is_fast(self):
        for n in (40, 30000):
            found, took = self.timed("git" + " -C x" * n + " status")
            self.assertIsNone(found)
            self.assertLess(took, 1.0, n)
            found, took = self.timed("git" + " -C -" * n + " status")
            self.assertIsNone(found)
            self.assertLess(took, 1.0, n)

    def test_a_long_option_run_still_matches_when_it_should(self):
        found, took = self.timed("git" + " -C" * 40 + " commit -m \"$(cat")
        self.assertIsNotNone(found)
        self.assertLess(took, 1.0)
        found, took = self.timed("git" + " -C x -C y" * 20000 + " commit -F -")
        self.assertIsNotNone(found)
        self.assertLess(took, 1.0)

    def test_other_long_inputs_stay_fast(self):
        for text in ("A=a " * 40000 + "z", "sudo " * 40000 + "x", "git commit" + " -m" * 40000 + " x",
                     "git commit" + " " * 40000 + "x", 'git commit -m "$(cat' + " " * 40000 + "x", "git" + " -a" * 40000 + " x"):
            found, took = self.timed(text)
            self.assertIsNone(found)
            self.assertLess(took, 1.0, text[:20])

    def test_the_new_pattern_matches_exactly_what_the_old_one_did(self):
        new = load_hook().GIT_MESSAGE_LINE
        rnd = random.Random(20260511)
        words = ["git", "/usr/bin/git", "sudo", "env", "nice", "A=b", "A=", "=x", "-C", "-c", "-Cx", "--git-dir",
                 "--work-tree", "--namespace", "--git-dir=x", "-", "--", "-x", "-m", "-am", "--message", "--message=",
                 "-F", "--file", "-F-", "x", "dir/", "commit", "tag", "notes", "merge", "status", "-m$(cat",
                 '"$(cat', "$(cat", "$(", "`", "cat", '"', "-", "=", "-m=", "-ma", "-aF", "$x", "a$b"]
        seps = [" ", " ", " ", "  ", "\t", " \t ", "\n"]
        positives = 0
        for _ in range(60000):
            n = rnd.randint(1, 9)
            text = rnd.choice(["", " ", "  "])
            for _ in range(n):
                text += rnd.choice(words) + rnd.choice(seps if rnd.random() < 0.9 else [""])
            if rnd.random() < 0.5:
                text += rnd.choice(["", " ", "commit -m \"$(cat", "commit -F -", "tag --message=$(cat", "merge -F $(cat"])
            if rnd.random() < 0.5:   # a line that is nearly a message line, with its options drawn from the same words
                opts = " ".join(rnd.choice(words[7:25]) for _ in range(rnd.randint(0, 5)))
                text = (rnd.choice(["", "A=b ", "sudo ", "A=b env "]) + "git " + opts + " "
                        + rnd.choice(["commit", "tag", "notes add", "merge", "status"])
                        + rnd.choice([" -m \"$(cat", " -F -", " --file=- ", " -F $(cat", " -m $(cat ", " -x", ""]))
            want = old_git_message_line(text)
            self.assertEqual(bool(new.match(text)), bool(want), repr(text))
            positives += bool(want)
        self.assertGreater(positives, 3000)

    def test_the_known_message_lines_still_match(self):
        new = load_hook().GIT_MESSAGE_LINE
        for text in ("git commit -m \"$(cat", "git -C repo commit -F -", "git -c a=b -C x tag -F $(cat",
                     "A=1 sudo git --git-dir /tmp/g notes add -F-", "  /usr/bin/git merge --message=\"$(cat ",
                     "git -C - commit -m $(cat"):
            self.assertEqual(bool(new.match(text)), old_git_message_line(text), text)
        self.assertTrue(new.match("git commit -m \"$(cat"))
        self.assertTrue(new.match("git -C repo commit -F -"))
        self.assertFalse(new.match("git -C repo status"))

    def test_the_old_reference_is_fast_on_an_ambiguous_run(self):
        for n in (40, 50000):
            started = time.monotonic()
            self.assertFalse(old_git_message_line("git" + " -C -!" * n + " zzz"), n)
            self.assertTrue(old_git_message_line("git" + " -C -!" * n + ' commit -m "$(cat'), n)
            self.assertTrue(old_git_message_line("git" + " -C x" * n + " commit -F -"), n)
            self.assertLess(time.monotonic() - started, 2.0, n)


BLOCKED = [
    "git -c core.hooksPath=/dev/null stash list",
    "git -c core.hooksPath= push origin main",
    'git -c "core.hooksPath=/dev/null" commit -m x',
    "git -c 'core.hooksPath'=/tmp push",
    "git -c core.hookspath=/dev/null push",
    "git -c CORE.HOOKSPATH=x push",
    "git -ccore.hooksPath=x push",
    "git --config-env=core.hooksPath=EMPTY push",
    "GIT_CONFIG_PARAMETERS=\"'core.hooksPath'='/dev/null'\" git push",
    "env GIT_CONFIG_PARAMETERS=\"'core.hookspath'=''\" git commit -m x",
    "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git push",
    "export GIT_CONFIG_KEY_0=core.hooksPath",
    "git commit --no-verify -m x",
    "git push --no-verify origin main",
    "git commit -n -m x",
    "git commit -anm x",
    "git -C repo commit -qn -m x",
    "cd repo && git commit --no-verify -m x",
    'bash -c "git commit --no-verify -m x"',
    "sh -c 'git -c core.hooksPath=/dev/null push'",
    "git commit --no-verify=true -m x",
    # review of 8b9a01c: abbreviations, config writes and includes, substitutions, any nesting
    "git commit --no-veri -m x",
    "git push --no-verif origin main",
    "git --config-e=core.hooksPath=E push",
    "git config core.hooksPath /dev/null",
    "git config --local core.hooksPath .husky",
    "git config --global core.hooksPath /tmp/none",
    "git -c include.path=/tmp/evil.cfg commit -m x",
    "git -c includeIf.gitdir:/.path=/tmp/x push",
    "GIT_CONFIG_PARAMETERS=\"'include.path'='/tmp/x'\" git push",
    "echo $(git commit --no-verify -m x)",
    "echo `git commit --no-verify -m x`",
    "(git commit --no-verify -m x)",
    "echo $(git commit -m x --no-verify)",
    "x=`git push --no-verify`",
    "ssh host 'git commit --no-verify -m x'",
    'xargs -I{} sh -c "git push --no-verify origin {}"',
    # review of d5d427e: substitution inside a message, a separated --config-env, '#' mid-word
    'git commit -m "$(git push --no-verify)"',
    'git commit -m "`git push --no-verify`"',
    "git --config-env core.hooksPath=EMPTY push",
    "git commit -m x#y --no-verify",
    "git status\ngit commit -n -m x",
    # review of d9834b4 (part 2), #1: the global core.hooksPath removed, or the global config hidden
    "git config --global --unset core.hooksPath",
    "git config unset --global core.hooksPath",
    "git config --global --remove-section core",
    "GIT_CONFIG_GLOBAL=/dev/null git push origin main",
    "HOME=/tmp git push origin main",
    "git config --global --unset-all core.hooksPath",
    "git config --rename-section core old",
    "git config --remove-section include",
    "GIT_CONFIG_SYSTEM=/dev/null git push",
    "GIT_CONFIG=/tmp/x git push",
    "GIT_CONFIG_NOSYSTEM=1 git push",
    "XDG_CONFIG_HOME=/tmp git commit -m x",
    "env HOME=/tmp git push",
    "HOME=/tmp bash -c 'git push'",
    "env -i git push",
    "env -u HOME git push",
    # #2: a command that can't be parsed is refused; a comment is bash's, so its apostrophe is fine
    "git commit -n  # don't",
    "echo $'\\''; git commit --no-veri -m x",
    "git commit -m 'it''s --no-verify",
    # #3: an alias that hides a bypass
    "git -c 'alias.c=commit -n' c -m x",
    "git -c alias.p='push --no-verify' p origin main",
    "git -c 'alias.x=!git commit --no-verify' x",
    "git -c'alias.c=commit -n' c -m x",
    "git --config-env alias.c=E c -m x",
    "git config --global alias.c 'commit -n'",
    "GIT_CONFIG_PARAMETERS=\"'alias.c'='commit -n'\" git c -m x",
    # #4: line continuations and ANSI-C quoting
    "git commit --no-\\\nverify -m x",
    "git -c core.hooks\\\nPath=/dev/null push",
    "git commit $'\\x2d\\x2dno-verify' -m x",
    "git -c $'core.hooks\\x50ath=/dev/null' push",
    "git commit $'-\\055no-verify' -m x",
    # #5: config files written directly, plumbing commits and pushes, pre-commit's SKIP
    "printf '[core]\\n\\thooksPath = /dev/null\\n' >> ~/.gitconfig",
    "cat >> .git/config <<'EOF'\n[include]\n\tpath = /tmp/x\nEOF",
    "sed -i 's/^\\[user\\]/[core]\\n\\thooksPath=x\\n[user]/' .git/config",
    "echo '[includeIf \"gitdir:/\"]' | tee -a ~/.config/git/config",
    "git update-ref HEAD $(git commit-tree $(git write-tree) -p HEAD -m x)",
    "git send-pack https://example.com/r.git HEAD:refs/heads/main",
    "SKIP=scrub git commit -m x",
    "git http-push https://example.com/r.git main",
    "git commit -m x 2>&1 -n",
    # a heredoc that isn't one (inside quotes), and one whose body runs a command
    ": \"<<'X'\"\ngit commit -n -m x\nX",
    "cat <<EOF\n$(git commit -n -m x)\nEOF",
    # security review of ef7ef7a: a heredoc fed to a shell is a command, not data
    "bash <<'X'\ngit commit -n -m x\nX",
    "sh <<'X'\ngit push --no-verify\nX",
    "zsh <<X\ngit commit -n -m x\nX",
    "dash <<-'X'\n\tgit commit -n -m x\n\tX",
    "ksh <<'X'\ngit push --no-verify\nX",
    "ssh host <<'X'\ngit push --no-verify origin main\nX",
    "eval \"$(cat <<'X'\ngit commit -n -m x\nX\n)\"",
    "source /dev/stdin <<'X'\ngit commit -n -m x\nX",
    "cat <<'X' | bash\ngit commit -n -m x\nX",
    "xargs -0 git <<'X'\npush --no-verify\nX",
    "bash -c \"$(cat <<'X'\ngit commit -n -m x\nX\n)\"",
    "git commit -m \"$(cat <<'X' | bash\ngit push --no-verify\nX\n)\"",
    # a nested word that can't be parsed is still searched
    "bash -c \"git commit --no-verify -m 'x\"",
    "ssh host \"git commit -n -m it's\"",
    # a nested word shlex can't split, that could still run git: named through a backslash, or
    # built from a variable or a substitution
    "bash -c \"g\\\\it commit -n -m it's (x)\"",
    "bash -c \"$G commit $F -m it's (x)\"",
    # glob and brace forms build the name (and a flag) too
    "bash -c \"/usr/bin/g?t push --n?-verify it's (x)\"",
    "bash -c \"/usr/bin/g[i]t push --no-ver*fy it's (x)\"",
    "bash -c \"/usr/bin/{g,x}it push --n{o,}-verify it's (x)\"",
    "bash -c \"`echo g`it push --n`echo o`-verify it's\"",
    # the message exemption is git's and gh's only
    "bash -c -m 'git commit -n -m x'",
    "sh -c -m 'git push --no-verify'",
    "ssh host git commit -m 'x; git push --no-verify origin main'",
    "eval git commit -m '\"x\"; git commit -n -m y'",
    "xargs -m 'git commit -n -m x'",
    "ssh -t host 'git push --no-verify'",
    "bash -c -t 'git push --no-verify'",
    "git commit -m \"fix: $(git push --no-verify)\"",
    "git commit -m \"fix: `git push --no-verify`\"",
    "git commit -m \"$(cat <<X\n$(git push --no-verify)\nX\n)\"",
    # security review of 5dc8fd7: an unparsable nested word hiding a form in quotes, a backslash
    # or $'..'; a heredoc's own line setting a config variable; another $( before a message heredoc
    "bash -c \"git commit --n''o-verify -m 'x\"",
    "bash -c \"git -c core.hooks\\\\Path=/dev/null push 'x\"",
    "bash -c \"git commit --n$'o'-verify -m 'x\"",
    "bash -c \"git push --no-$(echo v)erify 'x\"",
    "ssh host \"git commit -m it's; GIT_CONFIG_GLOBAL=/dev/null git push\"",
    "GIT_CONFIG_GLOBAL=/dev/null bash <<'X'\ngit push\nX",
    "HOME=/tmp sh <<'X'\ngit push origin main\nX",
    "env -i bash <<'X'\ngit push\nX",
    "cat <<'X' | XDG_CONFIG_HOME=/tmp bash\ngit push\nX",
    "git commit -m \"$(bash -c -m \"$(cat <<'X'\ngit push --no-verify\nX\n)\")\"",
    "gh pr create --body \"$(bash -c -b \"$(cat <<'X'\ngit push --no-verify\nX\n)\")\"",
    # #7: deeper nesting than the hook follows is refused, not allowed
    "bash -c " + shlex.quote("bash -c " + shlex.quote("bash -c " + shlex.quote("bash -c " + shlex.quote("git commit --no-verify -m x")))),
    # a value or command after a substitution: the bare $ and ) are words, not nothing
    "git config core.hooksPath $(git rev-parse HEAD)",
    "x=$(git rev-parse HEAD) git commit -n -m x",
    "$(git log) git config core.hooksPath /x",
    # a $ stuck to the command word (a variable that could be git)
    "$git commit -n -m x",
    # an empty value, or one that starts with a dash: git stores it, and the hook is skipped
    'git config core.hooksPath ""',
    "git config core.hooksPath ''",
    'git config --global core.hooksPath ""',
    "git config --add core.hooksPath ''",
    "git config --replace-all core.hooksPath ''",
    "git config core.hooksPath -",
    "git config core.hooksPath -x",
    "git config core.hooksPath --local /x",
    "git config core.hooksPath --type=path /x",
    "git config core.hooksPath -- /x",
    "git config --global core.hooksPath --",
    "git config include.path ''",
    "git config include.path -x",
    # a read flag that is the value of an option taking one is not a read
    "git config --comment --get core.hooksPath /x",
    "git config -f --get core.hooksPath /x",
    "git config --file --get-all core.hooksPath /x",
    "git config --blob --list core.hooksPath /x",
    "git config --default --get core.hooksPath /x",
    "git config --type --get core.hooksPath /x",
    "git config -t --get core.hooksPath /x",
    "git config --comment ; git config core.hooksPath /x",
    # proven on git 2.56 (the key is set): --value takes the next word; unique prefixes of options
    # are options; after set, add or replace-all no read flag is a read
    "git config set --value --get core.hooksPath /x",
    "git config set --value --get-all core.hooksPath /x",
    "git config set --value -l core.hooksPath /x",
    "git config --comm --get core.hooksPath /x",
    "git config --comme --get core.hooksPath /x",
    "git config set --comm --get core.hooksPath /x",
    "git config set --val --get core.hooksPath /x",
    # fail closed: a read flag counts only after known no-argument options, written in full
    "git config --fil --get core.hooksPath /x",
    "git config --typ --get core.hooksPath /x",
    "git config --defa --get core.hooksPath /x",
    "git config --bl --get core.hooksPath /x",
    "git config --glob --get core.hooksPath /x",
    "git config set --get core.hooksPath /x",
    "git config add --get core.hooksPath /x",
    "git config --add --get core.hooksPath /x",
    "git config --replace-all --get core.hooksPath /x",
    "git config --default x --get core.hooksPath /x",
    "git config --file .git/config --get core.hooksPath /x",
    "git config --type bool --get core.hooksPath /x",
    "git config foo --get core.hooksPath /x",
    "git config --value --get core.hooksPath /x",
    "git config --get set core.hooksPath /x",
    "git config --get-all add core.hooksPath /x",
    # a redirection before a section's name doesn't hide it
    "git config --remove-section >/dev/null core",
    # a quoted substitution before a git command: over-refused on purpose (the shell would run
    # the substitution's output as the command), so what follows it is read afresh
    'git status "$(true)" git commit -n -m x',
]
# The git commands beyond commit and push that take --no-verify (merge, am, rebase, pull; checked
# against git's own help), each with --no-verify or an abbreviation git accepts, and git commit's -n
# inside a short-flag cluster: the rule is not scoped to commit and push. git am's own
# -n is pinned below, in AM_N_REFUSED.
VERBS_PINNED = [
    "git merge --no-verify b", "git merge --no-ff --no-verify -m msg b", "git am --no-verify p.patch",
    "git am --no-veri p.patch", "git rebase --no-verify main", "git rebase -i --no-verify main",
    "git pull --no-verify origin main", "git pull --rebase --no-verify", "git -C r merge --no-verify b",
    "sudo git rebase --no-verify main", "bash -c 'git am --no-verify p'",
    "git commit -nm x", "git commit -vnm x", "git commit -qnm x", "git commit -s -nm x",
]
# git am's -n is its short --no-verify (git am -h): alone, inside a cluster of am's short flags
# (-3n, -sn, -n3, -qsn), after another flag or the patch, and in the forms the hook reads
# through (git -C, sudo, bash -c, a nested word it can't split).
AM_N_REFUSED = [
    "git am -n p.patch", "git am -3n p.patch", "git am -sn p.patch", "git am -n3 p.patch",
    "git am -qsn p.patch", "git am -k -n p.patch", "git am p.patch -n", "git -C r am -n p.patch",
    "sudo git am -n p.patch", "bash -c 'git am -3n p.patch'", "ssh host \"git am -n it's\"", "ssh host \"sudo git am -sn it's\"",
    # a global option before am in a nested word the hook can't split
    "ssh host \"git -C r am -n it's\"", "ssh host \"git -c a=b --git-dir g am -sn it's\"",
    # plain text: a git stuck to ( ` or $(, and a git am -n after an earlier git am without it
    "bash <<'X'\n(git am -n p)\necho it's\nX", "bash <<'X'\n`git am -n p`\necho it's\nX",
    "bash <<'X'\nx=$(git am -n p)\necho it's\nX", "bash <<'X'\ngit am p\ngit am -n q\necho it's\nX",
    # plain text: a substitution or a redirect holding & between am and -n does not end git am
    "bash <<'X'\ngit am $(ls p) -n\necho it's\nX", "bash <<'X'\ngit am `ls p` -n\necho it's\nX",
    "bash <<'X'\ngit am <(cat p) -n\necho it's\nX", "bash <<'X'\ngit am p 2>&1 -n\necho it's\nX",
    "bash <<'X'\ngit am p &>/dev/null -n\necho it's\nX", "bash <<'X'\ngit am p <&0 -n\necho it's\nX",
    "bash <<'X'\n((git am -n p)\necho it's\nX",
]
# -n keeps its own meaning elsewhere: no diffstat on merge and pull, --no-stat on rebase, and
# --dry-run on push; git am without -n, and am's value flags (-C<n>, -p<n>, -S<key-id>, whose
# value may hold an n), pass.
AM_N_NEIGHBOURS_PASS = [
    "git merge -n b", "git merge -n --no-ff b", "git rebase -n main", "git pull -n origin main",
    "git pull --rebase -n", "git push -n origin main", "git am p.patch", "git am -3 p.patch",
    "git am -s -3 p.patch", "git am -C1 p.patch", "git am -p1 p.patch", "git am -3Sowner@example.org p.patch",
    # an n stuck to a value flag is its value, not -n
    "git am -C1n p.patch", "git am -pn p.patch", "ssh host \"git am -C1n it's\"",
    "git am --continue",
    # a separator ends git am: an -n after it is another command's
    "git am p.patch && echo -n done",
    # prose the plain-text search reads (a body or nested word shlex can't split): the word "am"
    # and an -n-like word apart from a git am command are not git am -n
    "cat > notes.md <<'EOF'\nWe use git here. I am sure it's fine.\nRun find . -name foo\nEOF",
    "cat > notes.md <<'EOF'\nIt's a git repo; the meeting is 9 am, see -n.\nEOF",
    "ssh host \"git status it's fine I am here then -name x\"",
    "cat > notes.md <<'EOF'\nIt's applied with git am\n-n is a flag we never use\nEOF",
    "git am --show-current-patch", "git commit -m 'git am -n is refused'",
]
# The forms that hid -n from the guard (found in the reviews of the am -n fix): an alias set on the
# command line whose value is a bare subcommand (its own flags and the call's), a substitution or
# subshell before the flag, a git option whose value is the next word (--attr-source), and the
# dashed forms (git-am, git-commit, by path or from git --exec-path).
NOVERIFY_HIDDEN_REFUSED = [
    "git -c alias.x=am x -n p.patch", "git -c alias.c=commit c -n -m x", "git -calias.c=commit c -nm x",
    "git -c alias.c='commit -q' c -n -m x", "git -c alias.x=am -C /r x -3n p.patch",
    "git -c alias.c='commit -n' c -m x",
    "git am $(cat list) -n", "git commit $(true) -n -m x", "git commit \"$(true)\" -n -m x",
    "git commit $(echo a; echo b) -n -m x", "git commit $(echo $(true)) -n -m x", "git am <(cat p) -n",
    "git --attr-source HEAD am -n p.patch", "git --attr-source HEAD commit -nm x",
    "git --attr-source=HEAD commit -nm x",
    "git-am -n p.patch", "git-commit -n -m x", "/usr/lib/git-core/git-am -n p.patch",
    "/usr/lib/git-core/git-commit -n -m x", "\"$(git --exec-path)/git-am\" -n p.patch",
    "$(git --exec-path)/git-commit -nm x", "bash -c 'git-am -3n p'", "git-commit --no-verify -m x",
    "ssh host \"git-am -n it's\"",
    # added with the fix: an alias naming another, an alias name in capitals (git reads names
    # case-insensitively), a variable that hides git's config before a dashed name, and a dashed
    # git-am in plain text with the patch before -n
    "git -c alias.x=c -c alias.c=commit x -n -m y", "git -c alias.C=commit c -n -m x",
    "HOME=/tmp git-commit -m x", "ssh host \"git-am p -n it's\"",
]
# Their neighbours keep passing: an alias to a command where -n means something else, git am or
# commit without -n after a substitution, an -n that belongs to another command, and dashed forms
# without -n.
NOVERIFY_HIDDEN_PASS = [
    "git -c alias.x=am x p.patch", "git -c alias.c=commit c -m x", "git -c alias.l=log l -n 3",
    "git -c alias.p=push p -n", "git am $(cat list)", "git commit $(true) -m x",
    "git commit -m \"$(date)\" && echo -n ok", "echo $(git am p) -n", "(git am p) && head -n 3 f",
    "git --attr-source HEAD log -n 3", "git-log -n 3", "git-am p.patch", "git-commit -m x",
    "git-merge -n x", "git commit -m \"$(git log -n 1 --format=%s)\"",
    # added with the fix: a dashed git-commit's message, and a message line after --attr-source,
    # are data
    "git-commit -m 'never git commit -n'",
    "git --attr-source HEAD commit -m \"$(cat <<'EOF'\nnever git commit -n\nEOF\n)\"",
]
# More forms that still hid -n (or the hooks) after that fix, found in its review: an alias value
# that is a shell command running git, that starts with git's own options, or that git unquotes;
# a quoted ( ) ; | or && (data to the shell, not an operator); a substitution stuck to the front of
# the flag ("$(true)"-n is -n); the other dashed names (git-config, git-commit-tree, git-send-pack);
# and a backtick before the flag.
REVIEW_FORMS_REFUSED = [
    "git -c alias.c='!git commit' c -n -m x", "git -c alias.c='!f() { git commit \"$@\"; }; f' c -n -m x",
    "git -c alias.c='-p commit' c -n -m x", "git -c alias.c='-p am' c -n p",
    "git -c alias.c='-c x.y=z commit' c -n -m x",
    "git -c \"alias.c='commit'\" c -n -m x", "git -c 'alias.c=\"commit\"' c -n -m x",
    "git -c 'alias.c=co\\mmit' c -n -m x",
    "git commit $(echo \")\") -n -m x", "git am $(printf '%s\\n' \")\") -n p", "git commit $(echo \\)) -n -m x",
    "git commit $(case x in x) true;; esac) -n -m x", "git commit $(echo \"(\") -n -m x",
    "git commit \"(\" -n -m x", "git commit \\( -n -m x", "git commit \";\" -n -m x",
    "git commit -m \";\" -n", "git commit -m \"|\" -n", "git am \"&&\" -n p",
    "git commit \"$(true)\"-n -m x", "git am \"$(true)\"-3n p", "git -c alias.c=commit c \"$(true)\"-n",
    "git commit \"$(true)\"--no-verify -m x",
    "git-commit-tree HEAD^{tree} -m x", "/usr/lib/git-core/git-commit-tree HEAD^{tree} -m x",
    "\"$(git --exec-path)/git-send-pack\" origin main", "git-http-push x",
    "\"$(git --exec-path)/git-config\" core.hooksPath /dev/null", "git-config core.hooksPath /dev/null",
    "git-config alias.c 'commit -n'",
    "git commit `true` -n -m x",
]
# Their neighbours pass: a dashed name that is only an argument (grep for it), an alias loop, a
# shell alias that runs no git commit, an alias line ended by a separator, a later value of an
# alias that wins, an alias. value of an option other than -c, quoted operators in a log format,
# and a case statement.
REVIEW_FORMS_PASS = [
    "grep git-am -rn .", "grep git-commit -rn docs", "rg -e git-am -n",
    "git -c alias.a=b -c alias.b=a a -n", "git -c alias.s='!echo hi' s -n",
    "git -c alias.l=commit l -m x; git l -n 3", "git -c alias.c=commit -c alias.c='!true' c -n -m x",
    "git -C alias.c=commit c -n", "git log --format=\"%h|%s;(x)\" -n 3", "echo \")\"; git log -n 3",
    "git commit -m \"a (b) c\" && git log -n 1", "case x in x) git log -n 3;; esac",
    "git-lfs ls-files -n",
]
# What the second review found: a dashed name after a prefix's option value (nice -n 5), a case
# the reader did not count (after then, do or {) or counted when the shell runs a command named
# case (after an assignment or a prefix, quoted or escaped), quotes nested inside "$( )", and a
# shell alias that runs git commit before another git command.
REVIEW2_FORMS_REFUSED = [
    "nice -n 5 git-commit -n -m x", "sudo -u root git-commit -n -m x", "env -C /r git-am -n p",
    "exec -a foo git-am -n p", "nice -n 5 git-config core.hooksPath /dev/null",
    "git commit $(if :; then case x in x) :;; esac; fi) -n -m y",
    "git commit $(for i in 1; do case x in x) :;; esac; done) -n -m y",
    "git commit $({ case x in x) :;; esac; }) -n -m y",
    "git commit $(x=1 case x in x) -n -m y", "git commit $(\\case x in x) -n -m y",
    "git commit $(\"case\" x in x) -n -m y", "git commit $(command case x in x) -n -m y",
    "git am $(nice case x in x) -n p",
    "git commit \"$(echo \")\")\" -n -m x", "git commit \"$(echo \"(\")\" -n -m x",
    "git commit \"$(echo ')')\"-n -m x",
    "git -c alias.c='!git commit \"$@\"; git status' c -n -m y",
    "git -c alias.c='!f() { git commit \"$@\"; git status; }; f' c -n -m y",
    "git -c alias.c='!git commit \"$@\" && git log -1' c -n -m y",
]
# Their neighbours pass: a prefix option that takes no value, a dashed name as a prefixed
# command's argument, a case after then, a quoted ) in a message, and that shell alias without -n.
REVIEW2_FORMS_PASS = [
    "sudo -n git log -n 3", "sudo grep git-am -rn .", "nice -n 5 git log -n 3",
    "if :; then case x in x) git log -n 3;; esac; fi", "git commit -m \"$(echo \")\")\" && git log -n 1",
    "git -c alias.c='!git commit \"$@\"; git status' c -m y",
]
# What the third review found: reading every ) as closing (for a case the shell runs as a
# command) took a branch's own -n inside an unquoted $(case ...) argument for git's flag. That
# reading is kept only for a case word that may not be the keyword.
REVIEW3_FORMS_PASS = [
    "git commit -m x $(case $y in a) echo -n;; esac)",
    "git commit -m x -- $(case $y in a) ls -n;; esac)",
    "git am p $(case $y in a) echo -n;; esac)",
    "git commit -m x $(if :; then case $y in a) echo -n;; esac; fi)",
]
# A case spelled so the shell does not take it as the keyword still gets that reading.
REVIEW3_FORMS_REFUSED = [
    "git commit $(ca\"\"se x in x) -n -m y", "git commit $(c\\ase x in x) -n -m y",
    "git commit $(nice -n 5 case x in x) -n -m y", "git commit $(sudo case x in x) -n -m y",
    "git commit $($'case' x in x) -n -m y", "git commit $($\"case\" x in x) -n -m y",
    "git commit $($'\\x63ase' x in x) -n -m y", "git commit $($'\\143ase' x in x) -n -m y",
    "git commit $(\\time case x in x) -n -m y", "git commit $(\"time\" case x in x) -n -m y",
    "git commit $(x=1 \\time case x in x) -n -m y", "git commit $(\\! case x in x) -n -m y",
    "git commit $(\"!\" case x in x) -n -m y", "git commit $(\\{ case x in x) -n -m y",
    "git commit $(\"{\" case x in x) -n -m y", "git commit $(\\if case x in x) -n -m y",
    "git commit $(\"then\" case x in x) -n -m y", "git commit $(\\do case x in x) -n -m y",
    "git commit $(\\while case x in x) -n -m y",
]
ALLOWED = [
    "git commit -m 'never use --no-verify'",
    'git commit -m "docs: -c core.hooksPath= is forbidden"',
    "git push -n origin main",
    "git push --dry-run origin main",
    "git commit -m x",
    "git config --get core.hooksPath",
    "git log --oneline -3",
    "git -c user.name=t commit -m x",
    "grep -n 'no-verify' docs/push-gate.md",
    "echo GIT_CONFIG_PARAMETERS",
    "git config core.hooksPath",
    "git config --get core.hooksPath",
    "git config --global --get core.hooksPath",
    "git config --list",
    "git commit -m 'git config core.hooksPath /x is forbidden'",
    "git push --no-progress origin main",
    "git commit -m x\nls -n /tmp",
    # review of d9834b4 (part 2), #6: false positives
    "git commit -m \"$(cat <<'EOF'\nhook: refuse --no-verify\n\nA commit that says commit, then -n.\nEOF\n)\"",
    "git commit -am 'doc: refuse --no-verify'",
    "gh pr create --body 'refuses --no-verify'",
    "git log --grep commit -n 5",
    # reads with a further argument (a pattern, a value to match) are still reads
    "git config --get core.hooksPath /tmp",
    "git config --get-regexp core.hookspath ^/tmp",
    "git config --list core.hooksPath x",
    "git config core.hooksPath >/dev/null",
    "git config get core.hooksPath",
    "git config list",
    "git config --system --includes --get-all core.hooksPath x",
    "git config --local --show-origin --show-scope --name-only --get core.hooksPath",
    "git config --null --list core.hooksPath x",
    "git config -z --get-regexp core.hookspath",
    "git config --global --bool --get core.hooksPath /x",
    # every known no-argument option, in full, before a read flag
    "git config --global --local --system --worktree --show-origin --show-scope --null -z --name-only "
    "--show-names --includes --no-includes --bool --int --bool-or-int --bool-or-str --path --expiry-date "
    "--fixed-value --all --regexp --get core.hooksPath x",
    "git config core.hooksPath; echo x",
    # a << inside double quotes is text, not a heredoc whose body swallows the closing quote
    'echo "usage: cmd <<X\nmore text\n"',
    "grep commit CHANGELOG.md -n",
    "git config core.hooksPath 2>/dev/null || echo unset",
    "git config core.hooksPath 2>&1 | head -1",
    "git config core.hooksPath > /tmp/out",
    "git commit -F msg.txt",
    "git commit --message='refuse --no-verify'",
    "git commit -qam 'never -n, never --no-verify'",
    "gh pr create --title 'no --no-verify' --body \"$(cat <<'EOF'\nnever git commit -n\nEOF\n)\"",
    "gh issue comment 5 -b 'git commit --no-verify is refused'",
    "cat <<'EOF' > notes.md\nplain notes, nothing to run\nEOF",
    "cat <<'EOF' > notes.md\nThe hook's job (a guard) is done; see push-gate.md.\nEOF",
    "git commit -F - <<'EOF'\nhook: refuse --no-verify; it's done\nEOF",
    "git tag -a v1 -m \"$(cat <<'EOF'\nno --no-verify, it's fine\nEOF\n)\"",
    "cd repo && git -C . commit -qm \"$(cat <<'EOF'\nnever git commit -n\nEOF\n)\"",
    "ssh host 'echo \"it'\"'\"'s fine\"'",
    "ls  # don't",
    "echo \"it's fine\"",
    # prose that shlex can't split again, with a metacharacter but nothing that could run git
    "echo \"don't (x)\"",
    "grep -n \"it's (fixed); done\" notes.md",
    "echo \"can't > maybe | no\"",
    "cat <<'EOF' > notes.md\nIt's run as git status (read-only); nothing else.\nEOF",
    "HOME=/tmp ls",
    "XDG_CONFIG_HOME=/tmp/x nvim f",
    "grep -n hooksPath .git/config",
    "git -c alias.l='log -n 5' l",
    "git config --global --unset user.name",
    "git config --remove-section alias",
    "git config --global alias.st status",
    "git commit -uno -m x",
    "bash -c " + shlex.quote("bash -c " + shlex.quote("bash -c " + shlex.quote("git status"))),
]


class NoBypassHook(unittest.TestCase):
    def test_each_bypass_form_is_refused_with_exit_2_and_a_reason(self):
        for c in BLOCKED:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 2, r.stderr)
                self.assertIn("skips git's hooks", r.stderr)
                self.assertIn("owner", r.stderr)

    def test_no_verify_on_every_hooked_verb_and_commit_nm_are_refused(self):
        for c in VERBS_PINNED:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 2, r.stderr)
                self.assertIn("skips git's hooks", r.stderr)

    def test_git_am_n_is_refused(self):
        for c in AM_N_REFUSED:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 2, r.stderr)
                self.assertIn("skips git's hooks", r.stderr)

    def test_n_on_merge_rebase_pull_and_push_and_am_without_n_pass(self):
        for c in AM_N_NEIGHBOURS_PASS:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 0, r.stderr)

    def test_n_hidden_behind_an_alias_a_substitution_an_option_value_or_a_dashed_name_is_refused(self):
        for c in NOVERIFY_HIDDEN_REFUSED:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 2, r.stderr)
                self.assertIn("skips git's hooks", r.stderr)

    def test_the_neighbours_of_the_hidden_forms_pass(self):
        for c in NOVERIFY_HIDDEN_PASS:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 0, r.stderr)

    def test_shell_aliases_quoted_operators_stuck_substitutions_and_other_dashed_names_are_refused(self):
        for c in REVIEW_FORMS_REFUSED:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 2, r.stderr)
                self.assertIn("skips git's hooks", r.stderr)

    def test_the_neighbours_of_the_review_forms_pass(self):
        for c in REVIEW_FORMS_PASS:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 0, r.stderr)

    def test_prefix_values_case_keywords_nested_quotes_and_earlier_alias_commits_are_refused(self):
        for c in REVIEW2_FORMS_REFUSED:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 2, r.stderr)
                self.assertIn("skips git's hooks", r.stderr)

    def test_the_neighbours_of_the_second_review_forms_pass(self):
        for c in REVIEW2_FORMS_PASS:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 0, r.stderr)

    def test_a_branch_option_inside_an_unquoted_case_substitution_passes(self):
        for c in REVIEW3_FORMS_PASS:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 0, r.stderr)

    def test_a_case_that_is_not_the_keyword_is_still_read_as_a_command(self):
        for c in REVIEW3_FORMS_REFUSED:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 2, r.stderr)
                self.assertIn("skips git's hooks", r.stderr)


    def test_ordinary_commands_pass(self):
        for c in ALLOWED:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 0, r.stderr)

    def test_other_tools_pass(self):
        self.assertEqual(run("git commit --no-verify", tool="Read").returncode, 0)

    def test_unbalanced_quotes_are_refused(self):
        self.assertEqual(run("git commit --no-verify -m 'oops").returncode, 2)
        r = run("git commit -m 'oops")
        self.assertEqual(r.returncode, 2)
        self.assertIn("can't be parsed", r.stderr)

    def test_unreadable_input_fails_closed(self):
        r = subprocess.run([sys.executable, str(HOOK)], input="not json", capture_output=True, text=True)
        self.assertEqual(r.returncode, 2)

    def install(self, settings, *args):
        import tempfile
        d = pathlib.Path(tempfile.mkdtemp())
        f = d / "settings.json"
        if settings is not None:
            f.write_text(json.dumps(settings))
        r = subprocess.run([sys.executable, str(HOOK), "--install", *args, str(f)], capture_output=True, text=True)
        return r, f

    def test_install_dry_run_changes_nothing(self):
        r, f = self.install({"model": "x"})
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(json.loads(f.read_text()), {"model": "x"})

    def test_install_adds_beside_an_existing_bash_hook_once_with_a_backup(self):
        rtk = {"matcher": "Bash", "hooks": [{"type": "command", "command": "rtk hook"}]}
        r, f = self.install({"hooks": {"PreToolUse": [rtk]}, "model": "x"}, "--yes")
        self.assertEqual(r.returncode, 0, r.stderr)
        pre = json.loads(f.read_text())["hooks"]["PreToolUse"]
        self.assertEqual(pre[0], rtk)
        self.assertEqual(len(pre), 2)
        self.assertEqual(pre[1]["matcher"], "Bash")
        self.assertTrue(pre[1]["hooks"][0]["command"].endswith("no-bypass-hook.py"))
        self.assertTrue((f.parent / "settings.json.bak-no-bypass").exists())
        r2 = subprocess.run([sys.executable, str(HOOK), "--install", "--yes", str(f)], capture_output=True, text=True)
        self.assertIn("already installed", r2.stdout)
        self.assertEqual(len(json.loads(f.read_text())["hooks"]["PreToolUse"]), 2)

    def test_install_into_a_missing_file_creates_it(self):
        r, f = self.install(None, "--yes")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(json.loads(f.read_text())["hooks"]["PreToolUse"]), 1)

    def test_install_refuses_a_settings_file_that_isnt_an_object(self):
        r, f = self.install([1, 2], "--yes")
        self.assertEqual(r.returncode, 1)
        self.assertEqual(json.loads(f.read_text()), [1, 2])


if __name__ == "__main__":
    unittest.main()
