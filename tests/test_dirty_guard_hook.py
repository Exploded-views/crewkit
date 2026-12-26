"""Tests for push-gate/dirty-guard-hook.py, the Claude Code PreToolUse hook that refuses a git command
(checkout, restore, reset, switch) that would overwrite uncommitted edits. Every case runs on a real
scratch repository under a made-up HOME."""
import ast
import importlib.util
import json
import os
import pathlib
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parent.parent
HOOK = ROOT / "push-gate" / "dirty-guard-hook.py"
RM_GUARD = ROOT / "push-gate" / "rm-guard-hook.py"

# The names whose source text must be the same in this hook and in rm-guard-hook.py.
COPIED = [
    "ASSIGNMENT", "ESCAPES", "FIND_EXEC", "FIND_PATTERN_TESTS", "GH_MESSAGE_LINE", "GIT_ARG_OPTS",
    "GIT_MESSAGE_LINE", "HEREDOC", "KEYWORDS", "MAX_DEPTH", "PARALLEL_ARG", "PREFIX_ARGS", "REDIRECT", "RUNNERS",
    "SHELLS", "XARGS_LONG_ARG", "XARGS_SHORT_ARG", "ansi_c", "base", "command_word", "effective_command",
    "flock_parts", "line_tokens", "message_line", "parallel_parts", "runs_body", "shlex_words",
    "skip_prefixes", "strip_redirects", "substitutions", "watch_parts", "xargs_command",
]
# Copied, then changed: left out of the comparison until the source has the same fix.
SKIPPED = {"normalize": "differs until the same fix is made in rm-guard-hook.py"}
# Same name, different on purpose: `nested` is what the copied skip_prefixes calls for env -S.
DIFFERENT = {"nested", "main", *SKIPPED}

TOP = None
HOME = None
PATCH = None
_HOOK = None


def hook():
    global _HOOK
    if _HOOK is None:
        spec = importlib.util.spec_from_file_location("dirty_guard_hook", HOOK)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _HOOK = module
    return _HOOK


def git(repo, *args, check=True):
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, check=check)


def write(repo, name, text):
    (repo / name).parent.mkdir(parents=True, exist_ok=True)
    (repo / name).write_text(text)


def base_repo(path):
    """main and other branches; f.txt, g.txt and a file under a folder with a space, all committed."""
    path.mkdir(parents=True)
    git(path, "init", "-q", "-b", "main")
    for name in ("f.txt", "g.txt", "dir with space/h.txt"):
        write(path, name, "one\n")
    git(path, "add", "-A")
    git(path, "commit", "-q", "-m", "one")
    git(path, "branch", "other")
    return path


def setUpModule():
    global TOP, HOME, PATCH
    TOP = pathlib.Path(tempfile.mkdtemp(prefix="dirty-guard-")).resolve()
    HOME = TOP / "home"
    HOME.mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(HOME=str(HOME), XDG_CONFIG_HOME=str(HOME / ".config"), GIT_CONFIG_NOSYSTEM="1")
    PATCH = mock.patch.dict(os.environ, env, clear=True)
    PATCH.start()
    (HOME / ".gitconfig").write_text("[user]\n\tname = t\n\temail = t@example.com\n")

    base_repo(TOP / "clean")
    unstaged = base_repo(TOP / "unstaged")
    write(unstaged, "f.txt", "two\n")
    write(unstaged, "dir with space/h.txt", "two\n")
    staged = base_repo(TOP / "staged")
    write(staged, "f.txt", "two\n")
    git(staged, "add", "f.txt")
    gone = base_repo(TOP / "gone")
    (gone / "g.txt").unlink()
    removed = base_repo(TOP / "removed")
    git(removed, "rm", "-q", "g.txt")
    conflict = base_repo(TOP / "conflict")
    write(conflict, "f.txt", "main side\n")
    git(conflict, "commit", "-qam", "main side")
    git(conflict, "switch", "-q", "other")
    write(conflict, "f.txt", "other side\n")
    git(conflict, "commit", "-qam", "other side")
    git(conflict, "merge", "main", check=False)
    folders = TOP / "folders"
    folders.mkdir()
    git(folders, "init", "-q", "-b", "main")
    for name in ("top.txt", "packages/x/src/m.py", "packages/y/src/m.py", "srv/s.txt"):
        write(folders, name, "one\n")
    git(folders, "add", "-A")
    git(folders, "commit", "-q", "-m", "one")
    write(folders, "packages/x/src/m.py", "two\n")
    write(folders, "top.txt", "two\n")
    shutil.copytree(folders, TOP / "[id]", symlinks=True)
    for name in ("clean", "unstaged"):
        shutil.copytree(TOP / name, HOME / name, symlinks=True)
    shutil.copytree(TOP / "unstaged", TOP / "with space" / "repo", symlinks=True)
    (TOP / "plain").mkdir()


def tearDownModule():
    PATCH.stop()
    shutil.rmtree(TOP, ignore_errors=True)


def fill(command):
    """COMMAND with @NAME@ replaced by the quoted path of the fixture NAME."""
    for name in ("clean", "unstaged", "staged", "plain", "with space/repo"):
        command = command.replace(f"@{name}@", shlex.quote(str(TOP / name)))
    return command.replace("@top@", str(TOP))


class Case(unittest.TestCase):
    def judge(self, command, repo="unstaged"):
        cwd = None if repo is None else str(TOP / repo)
        return hook().judge(fill(command), cwd)

    def refused(self, commands, repo="unstaged", holding=None):
        for c in commands:
            with self.subTest(command=c, repo=repo):
                reason = self.judge(c, repo)
                self.assertIsNotNone(reason)
                self.assertIn("dirty guard:", reason)
                if holding:
                    self.assertIn(holding, reason)

    def passes(self, commands, repo="unstaged"):
        for c in commands:
            with self.subTest(command=c, repo=repo):
                self.assertIsNone(self.judge(c, repo))


# Each overwrites f.txt's unstaged edit.
OVER_UNSTAGED = [
    "git checkout -- f.txt", "git checkout f.txt", "git checkout .", "git checkout -- .", "git checkout -p",
    "git checkout HEAD -- f.txt", "git checkout other -- f.txt", "git checkout HEAD f.txt", "git checkout -p HEAD",
    "git checkout --patch", "git checkout -f", "git checkout -f main", "git checkout -fq main", "git checkout -qf",
    "git checkout --force other", "git checkout --forc other", "git checkout -m -- f.txt", "git checkout -q -- f.txt",
    "git checkout --conflict=diff3 -- f.txt", "git checkout --conflict diff3 f.txt",
    "git restore f.txt", "git restore .", "git restore -- f.txt", "git restore -p", "git restore --patch f.txt",
    "git restore --source=HEAD f.txt", "git restore --source HEAD f.txt", "git restore --sou=HEAD f.txt",
    "git restore -s HEAD f.txt", "git restore -sHEAD f.txt", "git restore -W f.txt", "git restore --worktree f.txt",
    "git restore -SW f.txt", "git restore -S -W f.txt", "git restore --staged --worktree .",
    "git reset --hard", "git reset --hard HEAD", "git reset --har", "git reset -q --hard origin/main",
    "git switch -f other", "git switch --force other", "git switch --discard-changes other",
    "git switch --discard other", "git switch -qf other",
    "git checkout -- ':/f.txt'", "git checkout -- '*.txt'", "git restore -sSTABLE f.txt",
    # where the command sits
    "git status && git reset --hard", "true; git checkout -- f.txt", "false || git restore f.txt",
    "echo hi | git checkout -- f.txt", "git reset --hard 2>&1 | tail -1", "git reset --hard>/dev/null",
    "git checkout -- f.txt>log", "> log git reset --hard", "if true; then git reset --hard; fi",
    "{ git reset --hard; }", "(git reset --hard)", "! git checkout -- f.txt", "x=1 git reset --hard",
    "sudo git reset --hard", "env FOO=1 git reset --hard", "command git reset --hard", "timeout 5 git restore .",
    "/usr/bin/git reset --hard", "\\git reset --hard", "git -c color.ui=never reset --hard", "git --no-pager reset --hard",
    "bash -c 'git reset --hard'", "bash -lc 'git checkout -- f.txt'", "eval 'git reset --hard'",
    "env -S 'git reset --hard'", "flock lk git reset --hard", "flock -c 'git reset --hard' lk",
    "watch git reset --hard", "echo $(git reset --hard)", "echo `git reset --hard`",
    "bash <<'X'\ngit reset --hard\nX", "cat <<'X' | sh\ngit checkout -- f.txt\nX", "cat <<EOF\n$(git reset --hard)\nEOF",
    "git reset \\\n--hard", "git reset --hard # why",
    "parallel ::: 'git reset --hard'", "git commit -m x && git reset --hard HEAD~1",
]

# Each leaves every edit alone, with f.txt edited and not staged.
KEEPS_UNSTAGED = [
    "git status", "git diff", "git log -p", "git stash list", "ls", "git checkout", "git checkout -q", "git commit -m 'git reset --hard'",
    "echo git reset --hard", "echo 'git checkout -- f.txt'", "grep 'git restore' f.txt", "git help reset",
    "cat > s.sh <<'X'\ngit reset --hard\nX", "git commit -F - <<'X'\ngit reset --hard\nX",
    "git checkout main", "git checkout other", "git checkout -", "git checkout HEAD", "git checkout -b new",
    "git checkout -B new other", "git checkout -bnew", "git checkout --orphan new", "git checkout --detach other",
    "git checkout -b new -q", "git checkout -t origin/x", "git checkout --", "git checkout other --",
    "git checkout -- g.txt", "git checkout g.txt", "git checkout nothing-here", "git checkout HEAD -- g.txt",
    "git restore g.txt", "git restore --source=other g.txt", "git restore --staged f.txt", "git restore -S .",
    "git restore --staged -p", "git restore --source HEAD --staged f.txt",
    "git reset", "git reset --soft HEAD", "git reset --mixed", "git reset HEAD -- f.txt", "git reset -p",
    "git reset --merge", "git reset --keep HEAD", "git reset \"$SHA\"",
    "git switch main", "git switch other", "git switch -c new", "git switch -C new", "git switch --force-create new",
    "git switch --detach other", "git switch -", "git switch \"$BRANCH\"", "git -C \"$D\" switch main",
    "ssh host 'git reset --hard'", "ssh host <<'X'\ngit reset --hard\nX",
    "git restore --source f.txt g.txt", "git checkout -bfix", "git checkout -- -f",
]


class Forms(Case):
    def test_each_form_over_an_unstaged_edit_is_refused(self):
        self.refused(OVER_UNSTAGED, holding="f.txt")

    def test_the_same_forms_pass_on_a_clean_tree(self):
        self.passes(OVER_UNSTAGED, repo="clean")

    def test_forms_that_keep_the_edit_pass(self):
        self.passes(KEEPS_UNSTAGED)

    def test_a_staged_only_edit_is_lost_by_the_forms_that_reset_the_index(self):
        self.refused([
            "git checkout HEAD -- f.txt", "git checkout other -- f.txt", "git checkout HEAD f.txt",
            "git checkout HEAD -- .", "git restore -S -W f.txt", "git restore -SW .",
            "git restore --source=HEAD --staged --worktree f.txt", "git reset --hard", "git checkout -f",
            "git checkout -f main", "git switch -f other", "git switch --discard-changes other",
            "git checkout -p HEAD -- f.txt", "git checkout \"$X\"", "git reset --hard \"$X\"",
        ], repo="staged", holding="f.txt")

    def test_a_staged_only_edit_survives_the_forms_that_read_the_index(self):
        self.passes([
            "git checkout -- f.txt", "git checkout f.txt", "git checkout .", "git checkout -p", "git restore f.txt",
            "git restore -p", "git restore -W .", "git restore --source=HEAD f.txt", "git restore --staged f.txt",
            "git reset", "git switch other", "git checkout other",
        ], repo="staged")

    def test_a_forced_checkout_of_a_name_git_does_not_know_yet_is_a_switch(self):
        # a branch that only the remote has, or one that is fetched or made earlier in the command
        forms = ["git checkout -f topic", "git checkout topic --force", "git fetch -q && git checkout -f origin/topic",
                 "git branch topic && git checkout -qf topic"]
        self.refused(forms, holding="f.txt")
        self.refused(forms, repo="staged", holding="f.txt")
        self.passes(forms, repo="clean")
        self.passes(["git checkout topic", "git checkout -f -- g.txt", "git checkout -f g.txt nosuch.txt"])
        self.refused(["git checkout -f f.txt g.txt"], holding="f.txt")

    def test_unstaging_first_does_not_hide_a_staged_edit(self):
        self.refused(["git reset HEAD f.txt && git checkout -- f.txt", "git reset -q && git checkout -- .",
                      "git reset f.txt && git restore f.txt", "git restore --staged f.txt && git restore f.txt",
                      "git restore --staged .\ngit restore .", "(git reset -q); git checkout f.txt",
                      "bash -c 'git restore -S f.txt'; git restore f.txt"], repo="staged", holding="f.txt")
        self.passes(["git reset f.txt && git checkout -- g.txt", "git checkout -- f.txt && git reset f.txt",
                     "git restore --staged f.txt && git diff"], repo="staged")

    def test_a_shell_wildcard_that_names_a_folder_takes_what_is_in_it(self):
        self.refused(["git checkout -- packages/*/src", "git restore packages/*/src", "git restore ./packages/*/src/",
                      "git checkout HEAD -- packages/*/src", "git checkout packages/*/", "git checkout -- */",
                      "git checkout -- packages/[xy]", "git checkout -- packages/[^y]",
                      "git checkout -- packages/?", "git restore 'packages/*/src/*.py'",
                      "git restore @top@/folders/packages/*/src", "cd packages && git restore */src",
                      "git restore '*r*'"],     # the shell's reading finds srv only, git's finds src/m.py too
                     repo="folders", holding="m.py")
        self.passes(["git checkout -- packages/y*/src", "git restore s*", "git restore packages/[y]/src",
                     "git restore none*"], repo="folders")
        self.refused(["git restore packages/*/src"], repo="[id]", holding="m.py")

    def test_a_file_that_is_only_deleted_is_not_an_edit(self):
        self.passes(["git checkout -- g.txt", "git restore g.txt", "git restore -SW g.txt",
                     "git checkout HEAD -- g.txt", "git reset --hard", "git checkout -f"], repo="gone")
        self.passes(["git checkout HEAD -- g.txt", "git reset --hard", "git restore -SW ."], repo="removed")

    def test_ours_and_theirs_settle_a_conflict(self):
        self.passes(["git checkout --ours f.txt", "git checkout --theirs -- f.txt", "git checkout -2 f.txt",
                     "git checkout --ours .", "git checkout --their f.txt"], repo="conflict")
        self.refused(["git reset --hard", "git checkout -f", "git restore -SW f.txt"], repo="conflict",
                     holding="f.txt")
        self.refused(["git checkout --ours f.txt", "git checkout --theirs ."], holding="f.txt")

    def test_a_path_with_spaces_and_git_dash_c(self):
        self.refused(["git checkout -- 'dir with space/h.txt'", "git -C 'dir with space' checkout -- h.txt",
                      "cd 'dir with space' && git restore h.txt", "cd dir\\ with\\ space; git restore ."])
        self.refused(["git -C @unstaged@ reset --hard", "git -C @with space/repo@ checkout -- f.txt",
                      "git -C @top@ -C unstaged reset --hard", "git -C .. -C unstaged restore f.txt"], repo="clean")
        self.passes(["git -C @clean@ reset --hard", "git -C ../clean checkout -- f.txt", "git -C '' status"])

    def test_the_files_are_named_and_counted(self):
        reason = self.judge("git reset --hard")
        self.assertIn("f.txt", reason)
        self.assertIn("dir with space/h.txt", reason)
        many = base_repo(TOP / "many")
        for i in range(8):
            write(many, f"n{i}", "x\n")
        git(many, "add", "-A")
        reason = self.judge("git reset --hard", repo="many")
        self.assertIn("n4", reason)
        self.assertNotIn("n5", reason)
        self.assertIn("and 3 more", reason)

    def test_the_refusal_says_what_to_do(self):
        reason = self.judge("git checkout -- f.txt")
        for text in ("commit first", "separate command", "overlay or a copy", "git stash push -m WHY -- PATH",
                     "shared by all worktrees"):
            self.assertIn(text, reason)
        self.assertEqual(reason.count("git stash"), 1)


class UnreadablePaths(Case):
    COMMANDS = [
        "git checkout -- \"$F\"", "git checkout \"$X\"", "git restore $F", "git checkout -- `cat list`",
        "git checkout -- $(cat list)", "git restore {f,g}.txt", "git checkout -- f{1..3}",
        "git checkout HEAD -- \"$F\"", "git checkout --pathspec-from-file=list", "git restore --pathspec-from-file list",
        "git checkout main \"$F\"", "ls | xargs git checkout --", "xargs -a list git restore",
        "git ls-files | xargs -n1 git checkout", "find . -name '*.txt' -exec git checkout -- {} +",
        "find . -exec git restore {} \\;", "ls | xargs -I{} sh -c 'git checkout -- {}'",
        "parallel git restore ::: g.txt", "bash -c 'git checkout -- \"$1\"' _ g.txt",
    ]

    def test_a_dirty_tree_refuses_and_says_so(self):
        self.refused(self.COMMANDS, holding="paths can't be read")
        self.refused(["git checkout -- \"$F\"", "git restore \"$F\""], repo="staged")

    def test_a_clean_tree_passes(self):
        self.passes(self.COMMANDS, repo="clean")

    def test_index_only_forms_pass_whatever_the_paths(self):
        self.passes(["git restore --staged \"$F\"", "git reset -- \"$F\"", "ls | xargs git reset --",
                     "ls | xargs git restore --staged", "git checkout -b \"$B\"",
                     "ls | xargs git checkout -b new"])

    def test_find_with_a_fixed_path_reads_it(self):
        self.passes(["find . -exec git checkout -- g.txt \\;"])
        self.refused(["find . -exec git checkout -- f.txt \\;"], holding="f.txt")
        self.refused(["find . -execdir git checkout -- f.txt \\;"], holding="folder can't be read")


class Folders(Case):
    def test_cd_is_followed(self):
        self.refused(["cd @unstaged@ && git reset --hard", "cd -P @unstaged@; git restore f.txt",
                      "cd -- ../unstaged && git checkout -- f.txt", "command cd @unstaged@ && git reset --hard",
                      "cd ../clean && cd ../unstaged && git reset --hard", "if cd @unstaged@; then git reset --hard; fi",
                      "{ cd @unstaged@; }; git reset --hard", "eval 'cd @unstaged@' && git reset --hard",
                      "cd @unstaged@\ngit reset --hard"], repo="clean", holding="f.txt")
        self.passes(["cd @clean@ && git reset --hard", "(cd @clean@ && git reset --hard)",
                     "bash -c 'cd @clean@ && git reset --hard'"])

    def test_a_cd_that_does_not_last(self):
        self.refused(["(cd @clean@); git reset --hard", "bash -c 'cd @clean@'; git reset --hard",
                      "cd @clean@ | cat; git reset --hard", "echo | cd @clean@; git reset --hard",
                      "cd @clean@ & git reset --hard", "(cd @clean@; (true)); git reset --hard"],
                     holding="f.txt")
        self.refused(["(cd @unstaged@ && git reset --hard)", "( (cd @unstaged@) ; cd @unstaged@; git reset --hard)"],
                     repo="clean", holding="f.txt")

    def test_a_list_in_the_background_moves_nothing(self):
        self.refused(["cd srv && sleep 0 &\ngit checkout -- top.txt", "cd srv && (sleep 0; true) &\nsleep 1\ngit restore top.txt",
                      "true || cd srv && sleep 0 & git restore top.txt", "cd srv && a ||\nb & git restore top.txt",
                      "cd srv && { a; b; } & git restore top.txt", "{ cd srv; a; } & git restore top.txt",
                      "cd srv && a | b & git restore top.txt", "cd typo && a & git restore top.txt",
                      "(cd srv && a &\n git restore ../top.txt; git restore top.txt)"],
                     repo="folders", holding="top.txt")
        self.refused(["(cd srv; echo { a); git restore top.txt", "(cd srv; echo }); git restore top.txt",
                      "(cd srv; echo } ); git restore top.txt"], repo="folders", holding="top.txt")
        # what came before the list still counts, and inside it the folder has moved
        self.refused(["cd @unstaged@; true & git restore f.txt", "cd @unstaged@ && git restore f.txt &",
                      "cd @unstaged@ && { true & git restore f.txt; }", "cd @unstaged@ && (true & git restore f.txt)",
                      "cd @unstaged@\ncd @clean@ && true &\ngit restore f.txt"], repo="clean", holding="f.txt")
        self.passes(["cd srv; a & git restore top.txt"], repo="folders")

    def test_home(self):
        self.refused(["cd ~/unstaged && git reset --hard", "cd && cd unstaged && git restore f.txt",
                      "git -C ~/unstaged checkout -- f.txt", "git checkout -- ~/unstaged/f.txt && true"],
                     repo="home/unstaged", holding="f.txt")
        self.refused(["cd ~/unstaged && git checkout -- f.txt", "cd ~ && cd unstaged && git reset --hard"],
                     repo="clean", holding="f.txt")
        self.passes(["cd ~/clean && git reset --hard", "git -C ~/clean reset --hard"])
        self.refused(["cd ~someone/x && git reset --hard"], holding="folder can't be read")

    def test_an_unknown_folder_refuses(self):
        unknown = ["cd \"$D\" && git reset --hard", "cd - && git reset --hard", "pushd @clean@ && git reset --hard",
                   "popd; git reset --hard", "cd `pwd` && git restore f.txt", "cd $(pwd) && git checkout -- f.txt",
                   "git -C \"$D\" reset --hard", "git -C `pwd` checkout -- f.txt", "cd a* && git reset --hard",
                   "cd \"$D\" && cd sub && git reset --hard", "cd \"$D\" && git checkout main",
                   "git ls-files | xargs -I{} git -C {} reset --hard"]
        self.refused(unknown, repo="clean", holding="folder can't be read")

    def test_an_absolute_cd_makes_the_folder_known_again(self):
        self.passes(["cd \"$D\"; cd @clean@ && git reset --hard", "pushd x; cd @clean@; git reset --hard",
                     "git -C \"$D\" log && git -C @clean@ reset --hard"])

    def test_a_missing_cwd_is_an_unknown_folder(self):
        self.refused(["git reset --hard", "git -C sub checkout -- f.txt"], repo=None, holding="folder can't be read")
        self.passes(["cd @clean@ && git reset --hard", "git -C @clean@ reset --hard", "git status"], repo=None)

    def test_env_dash_c_counts(self):
        self.refused(["env -C @unstaged@ git reset --hard", "env -C@unstaged@ git reset --hard",
                      "env --chdir=@unstaged@ git reset --hard", "env --chdir @unstaged@ git checkout -- f.txt",
                      "env -C @unstaged@ bash -c 'git reset --hard'"], repo="clean", holding="f.txt")
        self.passes(["env -C @clean@ git reset --hard", "env -C @clean@ true; git -C @clean@ reset --hard"])
        self.refused(["env -C @clean@ true; git reset --hard"], holding="f.txt")

    def test_substitutions_are_judged_in_every_folder_the_command_visits(self):
        self.refused(["cd @clean@ && echo $(git reset --hard)"], holding="f.txt")
        self.refused(["echo `git reset --hard` && cd @unstaged@", "cd @unstaged@ && echo \"$(git restore .)\"",
                      "cd @unstaged@ && echo $(echo $(git reset --hard))"], repo="clean", holding="f.txt")
        self.passes(["cd @clean@ && echo $(git reset --hard)", "x=$(cd @clean@ && pwd); git log"], repo="clean")
        self.refused(["echo " + "$(" * 6 + "git reset --hard" + ")" * 6], repo="clean")
        self.passes(["echo " + "$(" * 6 + "ls" + ")" * 6])

    def test_a_folder_that_does_not_exist_passes(self):
        self.passes(["git clone u d && cd d && git checkout -- f.txt", "cd @top@/none && git reset --hard",
                     "git -C none reset --hard"])

    def test_a_failed_cd_counts_only_as_far_as_and_carries_it(self):
        self.refused([
            "cd typo; git reset --hard", "cd typo\ngit reset --hard", "cd typo || git reset --hard",
            "cd typo & git reset --hard", "cd typo && make; git reset --hard", "cd typo && make || git reset --hard",
            
            "git clone u d && cd d; git reset --hard", "(cd typo; git reset --hard)",
            "(cd typo && true); cd typo2; git reset --hard", "cd typo && (cd x); git reset --hard",
            "eval 'cd typo'; git reset --hard", "cd f.txt; git reset --hard", "bash -c 'cd typo; git reset --hard'",
            "cd typo; cd 'dir with space'; git restore h.txt",
        ], holding="uncommitted edits")
        self.refused(["cd typo; git reset --hard"], repo="staged", holding="f.txt")
        self.refused(["cd @unstaged@ || exit 1; git reset --hard", "cd @unstaged@; cd typo; git reset --hard"],
                     repo="clean", holding="f.txt")
        self.refused(["cd \"$D\"; cd typo; git reset --hard"], repo="clean", holding="folder can't be read")

    def test_a_second_cd_after_one_that_may_fail_leaves_the_folder_unknown(self):
        self.refused([
            "mkdir n && cd n && cd @unstaged@; git reset --hard", "mkdir n && cd n && cd \"$X\"; git reset --hard",
            "cd typo && cd @clean@; git reset --hard", "cd typo && cd ..; git reset --hard",
            "cd typo && cd typo2; git reset --hard", "cd typo && pushd . || git reset --hard",
            "cd typo && popd\ngit reset --hard", "cd typo && eval 'cd @unstaged@'; git reset --hard",
        ], repo="clean", holding="folder can't be read")
        self.passes(["mkdir n && cd n && cd @unstaged@ && git -C @clean@ reset --hard",
                     "cd typo && cd @clean@ && git reset --hard"])

    def test_a_failed_cd_still_carries_along_and(self):
        self.passes([
            "git clone u d && cd d && git reset --hard", "cd typo &&\ngit reset --hard",
            "cd typo &&\n\ngit reset --hard", "cd typo && (true; git reset --hard)",
            "cd typo && bash -c 'true; git reset --hard'", "cd typo | cat; git -C @clean@ reset --hard",
            "cd @clean@ || exit 1; git reset --hard", "cd @clean@; cd typo; git reset --hard",
            "git -C typo reset --hard; true", "cd typo; git -C @clean@ reset --hard",
        ])

    def test_no_repository_or_a_failing_git_refuses(self):
        self.refused(["git reset --hard", "git checkout -- f.txt", "git checkout main"], repo="plain",
                     holding="not a git repository")
        self.refused(["git -C f.txt reset --hard"], holding="can't read the state")
        self.refused(["git checkout -- ../../outside"], holding="can't read the state")

    def test_settings_that_hide_the_state_refuse(self):
        self.refused([
            "GIT_DIR=x git reset --hard", "GIT_WORK_TREE=. git checkout -- g.txt", "env GIT_INDEX_FILE=i git reset --hard",
            "export GIT_DIR=x; git reset --hard", "export GIT_DIR; git reset --hard", "GIT_DIR=x; git reset --hard",
            "declare -x GIT_DIR=x && git restore g.txt", "typeset -x GIT_DIR=x; git reset --hard",
            "GIT_DIR=x bash -c 'git reset --hard'",
            "git --git-dir=x reset --hard", "git --git-dir x reset --hard", "git --work-tree=. restore g.txt",
            "git -c core.worktree=. reset --hard", "git -c Core.WorkTree=/x checkout -- g.txt",
            "git --config-env=core.worktree=V reset --hard", "git --config-env core.worktree=V reset --hard",
            "export GIT_DIR=x && echo $(git reset --hard)",
        ], repo="clean", holding="can't read the state")
        harmless = ("GIT_PAGER=cat", "GIT_EDITOR=true", "GIT_SEQUENCE_EDITOR=true", "GIT_TERMINAL_PROMPT=0", "GIT_TRACE=1",
                    "GIT_AUTHOR_NAME=a", "GIT_COMMITTER_DATE=now", "GIT_SSH_COMMAND=ssh", "GIT_MERGE_AUTOEDIT=no",
                    "GIT_OPTIONAL_LOCKS=0")
        self.passes([f"{v} git checkout other" for v in harmless] + ["export GIT_PAGER=cat; git checkout other"])
        self.refused(["GIT_PAGERS=x git reset --hard", "GIT_CONFIG_COUNT=1 git reset --hard"], repo="clean",
                     holding="can't read the state")
        self.passes(["GIT_DIR=x git status", "GIT_PAGER=cat git log; git reset --hard", "export FOO=1; git reset --hard",
                     "git --git-dir=x log", "git -c core.pager=cat reset --hard"], repo="clean")

    def test_a_nested_string_that_cannot_be_parsed_is_searched_as_text(self):
        self.refused(["bash -c \"git reset --hard it's\""], repo="clean", holding="can't be parsed")
        self.passes(["bash -c \"echo it's\""])
        self.refused(["bash -c \"git checkout -- it's\"", "bash -c \"git restore it's\"",
                      "bash -c \"git switch -f it's\""], repo="clean", holding="can't be parsed")

    def test_a_command_that_cannot_be_parsed_refuses(self):
        self.refused(["git checkout -- 'f", "g'i't checkout -- 'f", "g'i't log 'f", "echo 'oops\ngit log"], repo="clean",
                     holding="can't be parsed")
        self.refused(["x=\"$(grep -c '\"' f)\"\nbash <<'X'\ngit reset --hard\nX"], repo="clean", holding="can't be parsed")
        self.passes(["echo 'oops", "x=\"$(grep -c '\"' f)\""])


G = "git reset --hard"


class Reading(Case):
    def test_a_here_string_does_not_open_a_heredoc(self):
        self.refused([f"cat <<< foo\n{G}", f'read x <<< "$y"\n{G}', f"cat <<<foo\n{G}",
                      f"cat <<< foo\nbash <<'X'\n{G}\nX"], holding="f.txt")
        self.passes([f"cat <<< foo\ncat > f <<'X'\n{G}\nX", f"cat > f <<'X'\n{G}\nX"])

    def test_a_shift_does_not_open_a_heredoc(self):
        self.refused([f"x=$((1 << 3))\n{G}", f"(( x = 1 << 3 ))\n{G}", f'echo "$((1 << 3))"\n{G}',
                      f"(( x = (1) << 3 ))\n{G}", f'(( x = ")" << 3 ))\n{G}', f"echo $(( (2) << n ))\n{G}",
                      f"x=$((1<<3))\nbash <<'X'\n{G}\nX"], holding="f.txt")
        self.passes([f"x=$((1<<3))\ncat > f <<'X'\n{G}\nX", f"( (cat > f <<'X'\n{G}\nX\n) )",
                     f"((cat > f <<'X'\n{G}\nX\n); true)", f"x=$( (cat <<'X'\n{G}\nX\n) )"])

    def test_a_here_string_fed_to_a_shell_is_read(self):
        self.refused([f"bash <<< '{G}'", f'sh <<<"{G}"', f"sudo bash <<< '{G}'", f"bash<<<'{G}'",
                      f"echo x | bash <<< '{G}'", f"flock lk bash <<< '{G}'", f"bash 0<<< '{G}'",
                      f"bash <<< $'true\\n{G}'", f"bash <<< 'true\n{G}'", f"bash <<<'true\n{G}'"], holding="f.txt")
        self.refused([f"env -C @unstaged@ bash <<< '{G}'"], repo="clean", holding="f.txt")
        self.refused([f"GIT_DIR=x bash <<< '{G}'"], repo="clean", holding="can't read the state")
        self.refused([f"bash -c \"bash -c 'bash <<< \\\"bash <<< git\\\\ reset\\\\ --hard\\\"'\""],
                     repo="clean", holding="nested deeper")
        self.passes([f"cat <<< '{G}'", f"grep x <<< '{G}'", f"ssh host <<< '{G}'", f"bash <<< 'ls' && echo '{G}'"])

    def test_a_new_line_inside_quotes_stays_in_the_string(self):
        self.refused([f"bash -c '# note\n{G}'", f"bash -c 'true # note\n{G}'", f"eval '# note\n{G}'",
                      f'bash -c "# note\n{G}"', f'echo "$(true)\n" && bash -c \'# a\n{G}\'',
                      f'x="$(echo ")")"\n{G}', f"echo \\'\n{G}", f"echo \"a\\\"b\"\n{G}",
                      f"echo 'a'\n{G}"], holding="f.txt")
        self.passes([f"bash -c 'true # {G}'", f"echo '# note\n{G}'", f'git commit -m "a\n{G}"'])
        # a $( inside quotes has quotes of its own, and its ) gives the outer ones back
        self.assertEqual(hook().separated('"$(a "\n")"\nb'), '"$(a "\n")" ; b')


class Session(Case):
    def hidden(self, env, command=G):
        with mock.patch.dict(os.environ, env):
            return self.judge(command, repo="clean")

    def test_a_session_variable_that_moves_git_refuses(self):
        cases = [{name: "x"} for name in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")]
        cases += [{"GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "Core.WorkTree", "GIT_CONFIG_VALUE_0": "/x"},
                  {"GIT_CONFIG_PARAMETERS": "'core.worktree'='/x'"}, {"GIT_CONFIG_PARAMETERS": "'core.WorkTree=/x'"}]
        for env in cases:
            with self.subTest(env=env):
                for command in (G, "git checkout -- f.txt", "git restore f.txt", "git switch -f other",
                                "git checkout other"):
                    self.assertIn("can't read the state", self.hidden(env, command) or "")
                for command in ("git status", "git restore --staged f.txt", "git switch other", "git reset"):
                    self.assertIsNone(self.hidden(env, command))

    def test_other_git_variables_are_dropped(self):
        for env in ({"GIT_PAGER": "cat"}, {"GIT_OBJECT_DIRECTORY": str(TOP / "none")},
                    {"GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "core.pager", "GIT_CONFIG_VALUE_0": "cat"},
                    {"GIT_CONFIG_PARAMETERS": "'core.pager'='cat'"},
                    {"GIT_CONFIG_KEY_0": "core.worktree", "GIT_CONFIG_VALUE_0": "/x"}):
            with self.subTest(env=env):
                self.assertIsNone(self.hidden(env))


def stub_git(body):
    d = pathlib.Path(tempfile.mkdtemp(dir=TOP))
    (d / "git").write_text("#!/bin/sh\n" + body + "\n")
    (d / "git").chmod(0o755)
    return {"PATH": f"{d}{os.pathsep}{os.environ['PATH']}"}, d


class GitCalls(Case):
    def test_a_command_without_the_four_subcommands_makes_no_git_call(self):
        env, d = stub_git(f"touch {shlex.quote(str(TOP))}/called; exit 1")
        with mock.patch.dict(os.environ, env):
            self.passes(["git status", "git commit -m 'git reset --hard'", "git log --oneline", "git add -A",
                         "git push", "git branch -D x", "git stash", "echo git checkout x", "ls", "git",
                         "git -C d diff", "git checkout -b new", "git switch other", "git restore --staged f.txt",
                         "git reset --soft HEAD~1"])
            self.assertFalse((TOP / "called").exists())
            self.refused(["git reset --hard"])
            self.assertTrue((TOP / "called").exists())      # the control: the stub is what gets run

    def test_a_git_that_hangs_refuses_within_the_call_limit(self):
        env, d = stub_git("exec sleep 20")
        with mock.patch.dict(os.environ, env), mock.patch.object(hook(), "CALL_SECONDS", 0.3):
            started = time.monotonic()
            self.refused(["git reset --hard"], holding="took too long")
            self.assertLess(time.monotonic() - started, 5)

    def test_all_calls_together_have_a_limit(self):
        with mock.patch.object(hook(), "ALL_SECONDS", 0):
            self.refused(["git reset --hard"], repo="clean", holding="took too long")

    def test_the_limits(self):
        self.assertEqual((hook().CALL_SECONDS, hook().ALL_SECONDS), (3, 10))

    def test_how_git_is_asked(self):
        seen = pathlib.Path(tempfile.mkdtemp(dir=TOP))
        q = shlex.quote(str(seen))
        env, _ = stub_git(f"case $1 in\nconfig) printf 'filter.x.clean\\0filter.a=b.process\\0' ;;\n"
                          f"status) env > {q}/env; printf '%s\\n' \"$@\" > {q}/args ;;\nesac")
        with mock.patch.dict(os.environ, dict(env, LC_ALL="C.UTF-8", GIT_PAGER="cat")):
            self.passes(["git checkout -- -x"], repo="clean")
        self.assertEqual((seen / "args").read_text().split(), [
            "status", "--porcelain=v1", "-z", "--untracked-files=no", "--no-renames", "--ignore-submodules=all",
            "--", "-x"])
        got = dict(line.split("=", 1) for line in (seen / "env").read_text().splitlines() if "=" in line)
        pairs = [(got[f"GIT_CONFIG_KEY_{i}"], got[f"GIT_CONFIG_VALUE_{i}"])
                 for i in range(int(got["GIT_CONFIG_COUNT"]))]
        wanted = [("core.fsmonitor", "false")]
        for name in ("a=b", "x"):
            wanted += [(f"filter.{name}.{what}", "") for what in ("clean", "smudge", "process")]
            wanted.append((f"filter.{name}.required", "false"))
        self.assertEqual(pairs, wanted)
        for name, value in (("GIT_OPTIONAL_LOCKS", "0"), ("GIT_NO_LAZY_FETCH", "1"), ("GIT_TERMINAL_PROMPT", "0"),
                            ("LC_ALL", "C")):
            self.assertEqual(got.get(name), value, name)
        self.assertNotIn("GIT_PAGER", got)

    def test_the_index_file_is_not_written(self):
        repo = base_repo(TOP / "index")
        os.utime(repo / "f.txt", (10 ** 9, 10 ** 9))
        before = (repo / ".git" / "index").read_bytes()
        self.passes(["git reset --hard", "git checkout -- f.txt"], repo="index")      # touched, not edited
        self.assertEqual((repo / ".git" / "index").read_bytes(), before)

    def test_filters_and_fsmonitor_do_not_run(self):
        repo = base_repo(TOP / "marks")
        marks = TOP / "marked"
        marks.mkdir()
        q = shlex.quote(str(marks))
        fsmonitor = TOP / "fsmonitor.sh"
        fsmonitor.write_text(f"#!/bin/sh\ntouch {q}/fsmonitor\nexit 1\n")
        fsmonitor.chmod(0o755)
        (repo / ".git" / "info" / "attributes").write_text(
            "f.txt filter=mark\ng.txt filter=proc\ndir*/h.txt filter=a=b\n")
        with open(repo / ".git" / "config", "a") as f:
            f.write(f'[core]\n\tfsmonitor = {fsmonitor}\n'
                    f'[filter "mark"]\n\tclean = "touch {q}/clean; cat"\n\tsmudge = "touch {q}/smudge; cat"\n'
                    '\trequired = true\n'
                    f'[filter "proc"]\n\tprocess = "touch {q}/process; false"\n'
                    f'[filter "a=b"]\n\tclean = "touch {q}/equals; cat"\n')

        def stale():
            for name in ("f.txt", "g.txt", "dir with space/h.txt"):
                stale.stamp += 1
                os.utime(repo / name, (stale.stamp, stale.stamp))
        stale.stamp = 10 ** 9
        stale()
        self.passes(["git reset --hard", "git checkout -- .", "git checkout main -- f.txt"], repo="marks")
        self.assertEqual(os.listdir(marks), [])
        stale()
        git(repo, "status", check=False)      # the control: a plain status does leave the marks
        self.assertEqual(sorted(os.listdir(marks)), ["clean", "equals", "fsmonitor", "process"])


def process(command, cwd, env=None, tool="Bash", raw=None):
    payload = {"tool_name": tool, "tool_input": {"command": command}, "cwd": str(cwd)}
    return subprocess.run([sys.executable, str(HOOK)], input=raw if raw is not None else json.dumps(payload),
                          capture_output=True, text=True, env=dict(os.environ, **(env or {})))


class Process(Case):
    def test_exit_2_with_the_reason_or_exit_0_in_silence(self):
        r = process("git checkout -- f.txt", TOP / "unstaged")
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertIn("dirty guard:", r.stderr)
        self.assertIn("f.txt", r.stderr)
        r = process("git checkout -- f.txt", TOP / "clean")
        self.assertEqual((r.returncode, r.stderr, r.stdout), (0, "", ""))
        self.assertEqual(process("git reset --hard", TOP / "unstaged", tool="Read").returncode, 0)

    def test_an_inherited_git_variable_that_moves_git_refuses(self):
        r = process("git reset --hard", TOP / "clean", env={"GIT_DIR": str(TOP / "clean" / ".git")})
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertIn("can't read the state", r.stderr)
        r = process("git reset --hard", TOP / "unstaged", env={"GIT_PAGER": "cat"})
        self.assertIn("f.txt", r.stderr)

    def test_input_that_cannot_be_read_refuses(self):
        for raw in ("not json", "", "[]", json.dumps({"tool_name": "Bash"}),
                    json.dumps({"tool_name": "Bash", "tool_input": {"command": 5}}),
                    json.dumps({"tool_name": "Bash", "tool_input": "git"})):
            with self.subTest(raw=raw):
                r = process("", TOP, raw=raw)
                self.assertEqual(r.returncode, 2)
                self.assertIn("dirty guard:", r.stderr)

    def test_a_cwd_that_is_missing_or_not_a_path_is_unknown(self):
        for event in ({}, {"cwd": 5}, {"cwd": "relative"}):
            raw = json.dumps(dict({"tool_name": "Bash", "tool_input": {"command": "git reset --hard"}}, **event))
            r = process("", TOP, raw=raw)
            self.assertEqual(r.returncode, 2, event)
            self.assertIn("folder can't be read", r.stderr)

    def test_an_error_in_the_hook_refuses(self):
        with mock.patch.object(hook(), "judge", side_effect=RuntimeError), mock.patch("sys.stderr"), \
                mock.patch("sys.argv", ["hook"]), mock.patch("sys.stdin") as stdin:
            stdin.read.return_value = json.dumps({"tool_name": "Bash", "tool_input": {"command": "ls"}})
            self.assertEqual(hook().main(), 2)


def definitions(path):
    """{name: source text} of the top-level functions and assignments of PATH."""
    text = path.read_text()
    out = {}
    for node in ast.parse(text).body:
        if isinstance(node, ast.FunctionDef):
            out[node.name] = ast.get_source_segment(text, node)
        elif isinstance(node, ast.Assign):
            for target in node.targets:
                if isinstance(target, ast.Name):
                    out[target.id] = ast.get_source_segment(text, node)
    return out


class Copies(unittest.TestCase):
    def test_copied_code_is_the_same_as_in_rm_guard(self):
        mine, theirs = definitions(HOOK), definitions(RM_GUARD)
        for name in COPIED:
            with self.subTest(name=name):
                self.assertEqual(mine[name], theirs[name])

    def test_a_shared_name_is_listed(self):
        shared = set(definitions(HOOK)) & set(definitions(RM_GUARD))
        self.assertEqual(shared - DIFFERENT, set(COPIED))


class Install(Case):
    def install(self, settings, *args, hook_path=HOOK):
        d = pathlib.Path(tempfile.mkdtemp(dir=TOP))
        f = d / "settings.json"
        if settings is not None:
            f.write_text(settings if isinstance(settings, str) else json.dumps(settings))
        r = subprocess.run([sys.executable, str(hook_path), "--install", *args, str(f)], capture_output=True, text=True)
        return r, f

    def test_dry_run_changes_nothing(self):
        r, f = self.install({"model": "x"})
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("dry run", r.stdout)
        self.assertEqual(json.loads(f.read_text()), {"model": "x"})
        self.assertFalse((f.parent / "settings.json.bak-dirty-guard").exists())

    def test_adds_beside_another_hook_once_with_a_backup(self):
        other = {"matcher": "Bash", "hooks": [{"type": "command", "command": "rtk hook"}]}
        before = {"hooks": {"PreToolUse": [other]}, "model": "x"}
        r, f = self.install(before, "--yes")
        self.assertEqual(r.returncode, 0, r.stderr)
        pre = json.loads(f.read_text())["hooks"]["PreToolUse"]
        self.assertEqual(pre, [other, {"matcher": "Bash", "hooks": [{"type": "command", "command": f"python3 {HOOK}"}]}])
        self.assertEqual(json.loads((f.parent / "settings.json.bak-dirty-guard").read_text()), before)
        r = subprocess.run([sys.executable, str(HOOK), "--install", "--yes", str(f)], capture_output=True, text=True)
        self.assertIn("already installed", r.stdout)
        self.assertEqual(len(json.loads(f.read_text())["hooks"]["PreToolUse"]), 2)

    def test_creates_a_missing_file_and_quotes_the_path(self):
        d = pathlib.Path(tempfile.mkdtemp(dir=TOP)) / "a dir"
        d.mkdir()
        copy = d / "dirty-guard-hook.py"
        shutil.copy(HOOK, copy)
        r, f = self.install(None, "--yes", hook_path=copy)
        self.assertEqual(r.returncode, 0, r.stderr)
        command = json.loads(f.read_text())["hooks"]["PreToolUse"][0]["hooks"][0]["command"]
        self.assertEqual(shlex.split(command), ["python3", str(copy)])
        self.assertFalse((f.parent / "settings.json.bak-dirty-guard").exists())

    def test_the_settings_file_keeps_its_mode(self):
        for mode in (0o600, 0o640):
            with self.subTest(mode=oct(mode)):
                r, f = self.install({"model": "x"})
                f.chmod(mode)
                r = subprocess.run([sys.executable, str(HOOK), "--install", "--yes", str(f)], capture_output=True)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual(f.stat().st_mode & 0o777, mode)
                self.assertEqual(sorted(os.listdir(f.parent)), ["settings.json", "settings.json.bak-dirty-guard"])
        r, f = self.install(None, "--yes")
        self.assertEqual(f.stat().st_mode & 0o777, 0o600)

    def test_the_new_file_is_never_more_open(self):
        d = pathlib.Path(tempfile.mkdtemp(dir=TOP))
        f = d / "settings.json"
        f.write_text("{}")
        f.chmod(0o600)
        seen, real = [], os.replace

        def replace(src, dst):
            seen.append(os.stat(src).st_mode & 0o777)
            real(src, dst)
        with mock.patch("os.replace", replace), mock.patch("sys.stdout"), mock.patch("os.fchmod") as fchmod:
            self.assertEqual(hook().install_hook(["--yes", str(f)]), 0)
        self.assertEqual(seen, [0o600])
        fchmod.assert_called_once()
        self.assertEqual(fchmod.call_args[0][1], 0o600)

    def test_the_default_settings_file_is_under_home(self):
        r = subprocess.run([sys.executable, str(HOOK), "--install"], capture_output=True, text=True)
        self.assertIn(str(HOME / ".claude" / "settings.json"), r.stdout)

    def test_refuses_settings_it_cannot_change_safely(self):
        for settings in ("{not json", [1, 2], {"hooks": [1]}, {"hooks": {"PreToolUse": "x"}}):
            with self.subTest(settings=settings):
                r, f = self.install(settings, "--yes")
                self.assertEqual(r.returncode, 1)
                self.assertNotIn("Traceback", r.stderr)
                self.assertFalse((f.parent / "settings.json.bak-dirty-guard").exists())

    def test_a_linked_settings_file_stays_a_link(self):
        d = pathlib.Path(tempfile.mkdtemp(dir=TOP))
        (d / "real").mkdir()
        (d / "real" / "s.json").write_text("{}")
        (d / "settings.json").symlink_to("real/s.json")
        r = subprocess.run([sys.executable, str(HOOK), "--install", "--yes", str(d / "settings.json")],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue((d / "settings.json").is_symlink())
        self.assertIn("dirty-guard-hook.py", (d / "real" / "s.json").read_text())

    def test_a_missing_folder_is_said_plainly(self):
        r = subprocess.run([sys.executable, str(HOOK), "--install", "--yes", str(TOP / "none" / "settings.json")],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 1)
        self.assertNotIn("Traceback", r.stderr)
        self.assertIn("no folder", r.stderr)

    def test_usage_errors_exit_64(self):
        for args in (["--bogus"], ["a", "b"]):
            r = subprocess.run([sys.executable, str(HOOK), "--install", *args], capture_output=True, text=True)
            self.assertEqual(r.returncode, 64, args)
            self.assertIn("usage", r.stderr)


if __name__ == "__main__":
    unittest.main()
