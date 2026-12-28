"""Tests for push-gate/rm-guard-hook.py, the Claude Code PreToolUse hook that refuses a Bash command
which deletes recursively (rm -r and its forms, find -delete, git clean -d): the crew rule is
archive, never delete."""
import json
import pathlib
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest

HOOK = pathlib.Path(__file__).resolve().parent.parent / "push-gate" / "rm-guard-hook.py"


def run(command, tool="Bash"):
    payload = json.dumps({"tool_name": tool, "tool_input": {"command": command}})
    return subprocess.run([sys.executable, str(HOOK)], input=payload, capture_output=True, text=True)


BLOCKED = [
    # short clusters
    "rm -r x", "rm -R x", "rm -rf x", "rm -fr x", "rm -Rf x", "rm -rfv x", "rm -fR x", "rm -vrf x",
    "rm -rf", "rm -f -r x", "rm -i -R x", "rm x -r", "rm x -rf", "rm -fv -r x",
    # long forms and the abbreviations GNU rm accepts
    "rm --recursive x", "rm --recurs x", "rm --rec x", "rm --r x", "rm -f --recursive x",
    # after -- every word is a path, but the flag before it still counts
    "rm -r -- x", "rm -rf -- -x",
    # a path-qualified or escaped rm
    "/bin/rm -rf x", "/usr/bin/rm -r x", "\\rm -rf x", "\"rm\" -rf x", "'rm' -rf x", "r\\m -rf x", "./rm -r x",
    "$'rm' -rf x",
    # prefixes
    "sudo rm -rf x", "sudo -u root rm -rf x", "sudo -- rm -rf x", "env rm -rf x", "env FOO=1 rm -rf x",
    "FOO=1 rm -rf x", "FOO=1 BAR=2 rm -r x", "env -i rm -rf x", "env -u HOME rm -rf x", "command rm -rf x",
    "nice rm -rf x", "nice -n 5 rm -rf x", "nice -5 rm -rf x", "nohup rm -rf x", "time rm -rf x",
    "sudo env FOO=1 nice nohup rm -rf x", "exec rm -rf x", "timeout 5 rm -rf x", "builtin rm -rf x",
    # xargs
    "ls | xargs rm -rf", "xargs rm -r", "find . | xargs -0 rm -rf", "xargs -n1 rm -rf", "xargs -n 1 rm -rf",
    "xargs -I{} rm -rf {}", "xargs -I {} rm -rf {}", "xargs -0 -n1 -P4 rm -R", "xargs --null rm -rf",
    "xargs --max-args 1 rm -rf", "xargs --max-args=1 rm -rf", "xargs -r sudo rm -rf", "xargs -a list rm -rf",
    "xargs -d '\\n' rm -rf",
    # find
    "find . -name x -exec rm -r {} +", "find . -exec rm -rf {} \\;", "find . -exec rm -rf {} ';'",
    "find . -execdir rm -R {} +", "find . -type d -exec sudo rm -rf {} \\;", "find . -delete",
    "find . -name '*.o' -delete", "find /tmp -mtime +3 -type d -delete", "find . -exec echo {} \\; -exec rm -r {} +",
    "find . -exec echo {} \\; -delete", "find . -exec echo {} + -exec rm -r {} +", "env -S 'rm -rf x'", "find . -ok rm -r {} \\;", "find . -okdir rm -r {} \\;",
    "find . -exec sh -c 'rm -rf \"$1\"' _ {} \\;", "sudo find . -delete", "/usr/bin/find . -delete",
    # git clean -d
    "git clean -d", "git clean -fd", "git clean -fdx", "git clean -dfx", "git clean -xdf", "git clean -df",
    "git -C dir clean -fd", "git -c k=v clean -fd", "git -C dir -c k=v clean -dx", "git --git-dir=x clean -fd",
    "sudo git clean -fd", "git clean -fd -- path", "git clean -f -d",
    "git clean -f -x -d", "/usr/bin/git clean -fd", "env GIT_X=1 git clean -fd",
    # strings and substitutions
    "bash -c 'rm -rf x'", "sh -c \"rm -rf x\"", "bash -lc 'rm -rf x'", "sh -c 'cd d && rm -rf x'",
    "zsh -c 'rm -rf x'", "sudo bash -c 'rm -rf x'", "eval 'rm -rf x'", "eval rm -rf x", "eval \"rm\" -rf x",
    "ssh host 'rm -rf x'", "ssh host rm -rf x", "ssh -p 22 -i key -l user box.example 'rm -rf x'",
    "ssh -o StrictHostKeyChecking=no host-a 'cd /srv && rm -rf x'", "bash -c 'git clean -fd'",
    "echo $(rm -rf x)", "echo `rm -rf x`", "echo \"$(rm -rf x)\"", "echo \"`rm -rf x`\"",
    "x=$(rm -rf y)", "(rm -rf x)", "(cd d; rm -rf x)", "{ rm -rf x; }", "echo hi && rm -rf x", "echo hi || rm -rf x",
    "echo hi; rm -rf x", "echo hi | rm -rf x", "true\nrm -rf x", "echo hi &\nrm -rf x",
    "if true; then rm -rf x; fi", "for f in a b; do rm -rf $f; done", "! rm -rf x", "rm -rf x 2>&1",
    "rm -rf x > /dev/null", "2>/dev/null rm -rf x",
    "bash -c 'bash -c \"rm -rf x\"'", "bash -c \"bash -c 'bash -c \\\"rm -rf x\\\"'\"",
    "echo $(echo $(rm -rf x))", "echo \"$(sh -c 'rm -rf x')\"",
    # a backslash-newline joins, a comment hides nothing before it, $'..' is decoded
    "rm \\\n-rf x", "r\\\nm -rf x", "echo hi # note\nrm -rf x", "rm -rf x # a comment", "echo a#b; rm -rf x",
    "rm $'-rf' x", "rm $'\\x2drf' x", "$'\\x72m' -rf x",
    # heredoc bodies are commands
    "bash <<'X'\nrm -rf x\nX", "sh <<X\nrm -rf x\nX", "ssh host <<'X'\nrm -rf x\nX", "cat <<'X' | bash\nrm -rf x\nX",
    "bash <<'X'\ngit clean -fd\nX", "cat <<EOF\n$(rm -rf x)\nEOF",
    "git commit -m \"$(cat <<'X' | bash\nrm -rf x\nX\n)\"",
    "git commit -m \"$(rm -rf x)\"", "git commit -m \"`rm -rf x`\"", "gh pr create --body \"$(rm -rf x)\"",
    # a command that can't be parsed
    "rm -rf 'x", "echo 'oops", "bash -c \"rm -rf x it's\"",
    # deeper than the hook follows
    "bash -c \"bash -c \\\"bash -c \\\\\\\"bash -c 'echo hi'\\\\\\\"\\\"\"",
    # -c with -- or options after it, ssh options after the host, sudo clusters
    "bash -c -- 'rm -rf x'", "bash -lc -- 'rm -rf x'", "bash -ec 'rm -rf x'", "sh -c -x 'rm -rf x'",
    "ssh host-a -- rm -rf x", "ssh user@host-a -t rm -rf x", "ssh -t host-a -- 'rm -rf x'", "ssh host-a -t -- rm -rf x",
    "sudo -iu root rm -rf x", "sudo -nu root rm -rf x", "sudo -nEu root rm -rf x", "sudo -u root -- rm -rf x",
    # flock, watch, chronic, unbuffer, fakeroot, parallel, function
    "flock lockfile rm -rf x", "flock -x -n lockfile rm -rf x", "flock -w 5 lockfile rm -rf x",
    "flock -E 9 lockfile rm -rf x", "flock -c 'rm -rf x' lockfile", "flock lockfile -c 'rm -rf x'",
    "flock --timeout 5 lockfile rm -r x", "flock -n lockfile -c 'cd d && rm -rf x'",
    "watch rm -rf x", "watch -n 5 rm -rf x", "watch 'rm -rf x'", "chronic rm -rf x", "unbuffer rm -rf x",
    "fakeroot rm -rf x", "fakeroot -- rm -rf x", "parallel rm -rf ::: a b", "parallel -j4 rm -rf {} ::: a b",
    "parallel 'rm -rf {}' ::: a", "parallel -j 4 rm -r {} :::: list", "parallel rm ::: -rf x",
    "function f { rm -rf x; }", "function f() { rm -rf x; }", "f() { rm -rf x; }",
    # a heredoc that feeds something that runs it is a command; an unquoted one expands $( and backticks
    "source /dev/stdin <<'X'\nrm -rf x\nX", ". /dev/stdin <<'X'\nrm -rf x\nX",
    "eval \"$(cat <<'X'\nrm -rf x\nX\n)\"", "bash -c \"$(cat <<'X'\nrm -rf x\nX\n)\"",
    "cat <<'X' | sudo bash\nrm -rf x\nX", "cat <<'X' | tee f | sh\nrm -rf x\nX", "sudo bash <<'X'\nrm -rf x\nX",
    "cat <<EOF | bash\nrm -rf x\nEOF", "cat <<EOF\n`rm -rf x`\nEOF", "tee f <<EOF\n$(git clean -fdx)\nEOF",
    "cat <<EOF\nit's $(rm -rf x) fine\nEOF",
    # the heredoc's own command, groups and |&, wrappers around a shell, parallel
    "cat <<A; bash <<B\necho a\nA\nrm -rf b\nB", "{ cat <<'X'; } | bash\nrm -rf x\nX",
    "cat <<'X' |& bash\nrm -rf x\nX", "( cat <<'X' ) | bash\nrm -rf x\nX", "{ cat <<'X'; echo; } | sh\nrm -rf x\nX",
    "cat <<'X' | { bash; }\nrm -rf x\nX", "cat <<'X' | ( cd d; sh )\nrm -rf x\nX", "cat <<'X' | { grep a; bash; }\nrm -rf x\nX",
    "flock lk bash <<'X'\nrm -rf x\nX", "flock lk sh -s <<'X'\nrm -rf x\nX", "cat <<'X' | flock lk bash\nrm -rf x\nX",
    "flock lk -c 'bash' <<'X'\nrm -rf x\nX", "watch bash <<'X'\nrm -rf x\nX", "cat <<'X' | parallel\nrm -rf x\nX",
    "cat <<'X' | sudo flock lk bash\nrm -rf x\nX", "cat <<'X' | chronic bash\nrm -rf x\nX",
    "cat <<'X' | parallel -j2\nrm -rf x\nX", "xargs rm -rf <<'X'\na\nX",
    "parallel --halt now,fail=1 rm -rf ::: a", "parallel --timeout 10 rm -rf ::: a", "parallel ::: 'rm -rf x'",
    "parallel -j2 ::: 'rm -rf x' ls", "parallel --retries 3 --delay 1 rm -r {} ::: a",
    # xargs running a shell, redirections after parallel, a backslash in single quotes,
    # a heredoc on a group, << glued to the command word
    "xargs -I{} sh -c '{}' <<'X'\nrm -rf x\nX", "cat <<'X' | xargs -I{} bash -c {}\nrm -rf x\nX",
    "cat <<'X' | xargs sh -c\nrm -rf x\nX", "xargs bash <<'X'\nrm -rf x\nX", "cat <<'X' | xargs -n1 sh\nrm -rf x\nX",
    "parallel <<'X'\nrm -rf x\nX", "parallel -j2 <<'X'\nrm -rf x\nX", "cat <<'X' | parallel > log\nrm -rf x\nX",
    "cat <<'X' | parallel 2>&1\nrm -rf x\nX", "cat <<'X' | parallel -j2 2>/dev/null\nrm -rf x\nX",
    "echo 'a\\' ; bash <<'X'\nrm -rf x\nX",
    "( bash ) <<'X'\nrm -rf x\nX", "{ bash; } <<'X'\nrm -rf x\nX", "( cd d; sh ) <<'X'\nrm -rf x\nX",
    "bash<<'X'\nrm -rf x\nX", "sh<<X\nrm -rf x\nX", "cat<<'X' | bash\nrm -rf x\nX",
]

ALLOWED = [
    "ls", "rm file", "rm -f file", "rm -i a b", "rm -v x", "rm -fv x", "rm a b c", "rm -d emptydir", "rmdir x",
    "rm -- -r", "rm -f -- -rf", "rm -- -r -R", "rm --force x", "rm --verbose x", "rm --interactive x",
    "rm --one-file-system x", "rm --no-preserve-root x", "rm --dir x", "rm ./-r", "echo rm -r x", "git clean -nd -f -d",
    "git clean -n -d", "git clean -nd", "git clean -dn", "git clean -fdn", "git clean -n -fd", "git clean -fd -n",
    "git clean --dry-run -fd", "git clean -fd --dry-run", "git clean --dry -fd", "git clean -fx", "git clean -f",
    "git clean -fX", "git clean", "git clean -e d -f", "git clean -f -e -d", "git -C dir clean -fx", "git -c k=v clean -f",
    "git status", "git -C d status", "git commit -m x", "git log -d", "git stash -d", "git clean -- -d",
    "git diff clean -d",
    "mv -n x \"$ARCHIVE/$(date -u +%Y%m%dT%H%M%SZ)-x\"", "mkdir -p x", "cp -r a b", "cp -R a b", "ln -sf a b",
    "chmod -R u+w x", "ls -R", "tar -xf a.tar", "grep -r rm .", "find . -name x", "find . -exec ls {} +",
    "find . -exec rm -f {} \\;", "find . -type f -exec rm {} +", "find . -name delete", "find . -name '-delete'", "find . -iname -delete", "find . -path -delete -o -print",
    "ls | xargs echo", "ls | xargs rm", "ls | xargs -0 rm -f", "xargs -n1 echo -r", "xargs -I{} mv {} x",
    "sudo ls", "env FOO=1 ls", "nice -n 5 ls", "time ls", "timeout 5 ls", "command -v rm", "which rm",
    "bash -c 'ls'", "bash -c 'rm -f x'", "sh -c \"echo rm -rf x\"", "eval 'ls'", "ssh host ls", "ssh host 'rm x'",
    "ssh -p 22 host-a 'ls -r'", "echo $(ls)", "echo `ls`", "(cd d; ls)", "true && ls || echo no",
    "ls -r", "sort -r f", "rm_old -rf x", "myrm -rf x", "rmx -rf x", "x=rm; echo $x",
    # text that only mentions the forms
    "grep \"rm -rf\" file", "grep 'rm -rf' file", "grep -r \"rm -rf\" .", "echo 'rm -r x'", "echo \"rm -rf x\"",
    "echo \"git clean -fd\"", "echo 'find . -delete'", "printf '%s\\n' 'rm -rf x'", "cat docs/rm-rf.md",
    "git commit -m \"rm -rf old dir\"", "git commit -am 'rm -rf old dir'", "git commit --message=\"git clean -fd\"",
    "git commit -m 'use `rm -rf` never'", "git tag -m 'rm -rf x' v1", "git commit -m 'find . -delete'",
    "gh pr create --body \"... rm -rf ...\"", "gh pr create --title 'no rm -rf' --body 'git clean -fd'",
    "echo hi # rm -rf x", "echo hi\n# rm -rf x\necho there",
    "echo a#b; echo rm -rf x", "ls \\\n-l", "echo $'rm -rf x'", "man rm", "echo rm -rf", "rg 'rm -rf' src",
    "git commit -F - <<'EOF'\nrm -rf old dir\nEOF",
    "git commit -m \"$(cat <<'EOF'\nRemove the rm -rf and git clean -fd calls\n\n`rm -rf` is gone.\nEOF\n)\"",
    "gh pr create --body \"$(cat <<'EOF'\nNo more rm -rf, find . -delete or git clean -fd.\nEOF\n)\"",
    "git -C repo commit -F - <<'EOF'\nrm -rf x\nEOF",
    "cat <<'EOF' > notes.txt\nhello\nEOF",
    "echo \"it's fine\"",
    # a heredoc that only feeds data (a file being written) is not a command
    "cat > f.sh <<'X'\n#!/bin/sh\nrm -rf \"$1\"\nX", "tee f <<'X'\ngit clean -fdx\nX", "cat <<'X'\nrm -rf x\nX",
    "cat <<EOF\nrm -rf x\nEOF", "sudo tee f <<'X'\nrm -rf x\nX", "cat <<'X' | grep rm\nrm -rf x\nX",
    "cat <<'X' > f && echo done\nrm -rf x\nX", "cat <<-'X'\n\trm -rf x\n\tX", "cat <<'X' | tee f\nfind . -delete\nX",
    "cat <<EOF\nit's $(echo hi) and rm -rf x\nEOF",
    "cat <<'X'\n$(rm -rf x)\nX", "parallel echo ::: rm -rf x",
    "flock lockfile ls", "flock -c 'ls' lockfile", "flock -w 5 lockfile rm -f x", "watch ls", "watch -n 5 ls -r",
    "parallel echo ::: a", "parallel rm ::: a b", "chronic ls", "fakeroot ls", "function f { echo hi; }",
    "ssh host-a -t ls -r", "ssh host-a -- ls", "bash -c -- 'ls'", "sudo -iu root ls",
    "xargs -n1 echo <<'X'\nrm -rf x\nX", "parallel echo ::: -rf", "parallel echo ::: a b",
    "parallel --halt now,fail=1 echo ::: a", "parallel echo ::: 'rm -rf x'",
    "cat <<A; cat <<B\nrm -rf a\nA\nrm -rf b\nB", "{ cat <<'X'; } | grep rm\nrm -rf x\nX",
    "cat <<'X' | flock lk cat\nrm -rf x\nX", "flock lk cat <<'X'\nrm -rf x\nX", "watch cat <<'X'\nrm -rf x\nX",
    "cat <<'X' ; bash\nrm -rf x\nX", "{ cat <<'X'; } ; bash\nrm -rf x\nX", "cat <<'X' |& grep rm\nrm -rf x\nX",
    "{ cat <<'X'; } ; echo hi | bash\nrm -rf x\nX", "cat <<'X' ; echo hi | bash\nrm -rf x\nX",
    "bash -c 'echo a\\' ; cat <<'X' > f\nrm -rf x\nX", "( cat ) <<'X'\nrm -rf x\nX", "bash -n f; ( cat ) <<'X'\nrm -rf x\nX", "{ cat; } <<'X'\nrm -rf x\nX",
    "cat <<'X' | xargs echo\nrm -rf x\nX", "cat<<'X'\nrm -rf x\nX", "parallel echo <<'X'\nrm -rf x\nX",
    "cat <<'X' | parallel echo > log\nrm -rf x\nX",
]


class RmGuard(unittest.TestCase):
    def test_each_recursive_delete_is_refused_with_exit_2_and_a_reason(self):
        for c in BLOCKED:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 2, r.stderr)
                self.assertIn("rm guard:", r.stderr)
                self.assertIn("archive, never delete", r.stderr)

    def test_the_reason_gives_the_move_aside_command(self):
        r = run("rm -rf x")
        self.assertIn('mv -n PATH "$ARCHIVE/$(date -u +%Y%m%dT%H%M%SZ)-NAME"', r.stderr)
        self.assertIn("recursive delete refused", r.stderr)

    def test_git_clean_names_itself(self):
        r = run("git clean -fd")
        self.assertIn("git clean -d", r.stderr)
        self.assertIn("archive, never delete", r.stderr)
        self.assertIn('mv -n PATH "$ARCHIVE/', r.stderr)

    def test_ordinary_commands_and_text_that_mentions_the_forms_pass(self):
        for c in ALLOWED:
            with self.subTest(command=c):
                r = run(c)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual(r.stderr, "")

    def test_other_tools_pass(self):
        self.assertEqual(run("rm -rf x", tool="Read").returncode, 0)

    def test_unreadable_input_fails_closed(self):
        for text in ("not json", "", "[]", json.dumps({"tool_name": "Bash"}),
                     json.dumps({"tool_name": "Bash", "tool_input": {"command": 5}}),
                     json.dumps({"tool_name": "Bash", "tool_input": "rm"})):
            with self.subTest(text=text):
                r = subprocess.run([sys.executable, str(HOOK)], input=text, capture_output=True, text=True)
                self.assertEqual(r.returncode, 2)
                self.assertIn("rm guard", r.stderr)

    def test_deep_nesting_is_refused(self):
        r = run("echo " + "$(" * 50 + "ls" + ")" * 50)
        self.assertEqual(r.returncode, 2)

    def install(self, settings, *args):
        d = pathlib.Path(tempfile.mkdtemp())
        f = d / "settings.json"
        if settings is not None:
            f.write_text(json.dumps(settings))
        r = subprocess.run([sys.executable, str(HOOK), "--install", *args, str(f)], capture_output=True, text=True)
        return r, f

    def test_install_dry_run_changes_nothing(self):
        r, f = self.install({"model": "x"})
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("dry run", r.stdout)
        self.assertEqual(json.loads(f.read_text()), {"model": "x"})
        self.assertFalse((f.parent / "settings.json.bak-rm-guard").exists())

    def test_install_dry_run_on_a_missing_file_creates_nothing(self):
        r, f = self.install(None)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(f.exists())

    def test_install_adds_beside_an_existing_bash_hook_once_with_a_backup(self):
        rtk = {"matcher": "Bash", "hooks": [{"type": "command", "command": "rtk hook"}]}
        before = {"hooks": {"PreToolUse": [rtk]}, "model": "x"}
        r, f = self.install(before, "--yes")
        self.assertEqual(r.returncode, 0, r.stderr)
        pre = json.loads(f.read_text())["hooks"]["PreToolUse"]
        self.assertEqual(pre[0], rtk)
        self.assertEqual(len(pre), 2)
        self.assertEqual(pre[1]["matcher"], "Bash")
        self.assertEqual(pre[1]["hooks"][0]["type"], "command")
        self.assertEqual(pre[1]["hooks"][0]["command"], f"python3 {HOOK}")
        self.assertEqual(json.loads(f.read_text())["model"], "x")
        self.assertEqual(json.loads((f.parent / "settings.json.bak-rm-guard").read_text()), before)
        r2 = subprocess.run([sys.executable, str(HOOK), "--install", "--yes", str(f)], capture_output=True, text=True)
        self.assertEqual(r2.returncode, 0)
        self.assertIn("already installed", r2.stdout)
        self.assertEqual(len(json.loads(f.read_text())["hooks"]["PreToolUse"]), 2)

    def test_install_into_a_missing_file_creates_it(self):
        r, f = self.install(None, "--yes")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(json.loads(f.read_text())["hooks"]["PreToolUse"]), 1)
        self.assertFalse((f.parent / "settings.json.bak-rm-guard").exists())

    def test_install_refuses_a_settings_file_that_isnt_an_object(self):
        r, f = self.install([1, 2], "--yes")
        self.assertEqual(r.returncode, 1)
        self.assertEqual(json.loads(f.read_text()), [1, 2])

    def test_install_refuses_hooks_that_isnt_an_object(self):
        r, f = self.install({"hooks": [1]}, "--yes")
        self.assertEqual(r.returncode, 1)

    def test_install_refuses_an_unreadable_settings_file(self):
        d = pathlib.Path(tempfile.mkdtemp())
        f = d / "settings.json"
        f.write_text("{not json")
        r = subprocess.run([sys.executable, str(HOOK), "--install", "--yes", str(f)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 1)
        self.assertEqual(f.read_text(), "{not json")

    def test_install_refuses_pretooluse_that_isnt_a_list(self):
        for pre in ({"a": 1}, "x", 5):
            with self.subTest(pre=pre):
                before = {"hooks": {"PreToolUse": pre}}
                r, f = self.install(before, "--yes")
                self.assertEqual(r.returncode, 1)
                self.assertNotIn("Traceback", r.stderr)
                self.assertEqual(json.loads(f.read_text()), before)
                self.assertFalse((f.parent / "settings.json.bak-rm-guard").exists())

    def test_install_ignores_an_entry_whose_hooks_isnt_a_list(self):
        r, f = self.install({"hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": 5}, 7]}}, "--yes")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(json.loads(f.read_text())["hooks"]["PreToolUse"]), 3)

    def test_install_quotes_a_path_with_spaces(self):
        d = pathlib.Path(tempfile.mkdtemp()) / "a dir"
        d.mkdir()
        copy = d / "rm-guard-hook.py"
        shutil.copy(HOOK, copy)
        f = d / "settings.json"
        r = subprocess.run([sys.executable, str(copy), "--install", "--yes", str(f)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        command = json.loads(f.read_text())["hooks"]["PreToolUse"][0]["hooks"][0]["command"]
        self.assertEqual(command, "python3 " + shlex.quote(str(copy.resolve())))
        self.assertEqual(shlex.split(command), ["python3", str(copy.resolve())])
        r2 = subprocess.run([sys.executable, str(copy), "--install", "--yes", str(f)], capture_output=True, text=True)
        self.assertIn("already installed", r2.stdout)

    def test_install_usage_errors_exit_64(self):
        for args in (["--bogus"], ["a", "b"], ["--yes", "--other"], ["-x"]):
            r = subprocess.run([sys.executable, str(HOOK), "--install", *args], capture_output=True, text=True)
            self.assertEqual(r.returncode, 64, args)
            self.assertIn("usage", r.stderr)


if __name__ == "__main__":
    unittest.main()
