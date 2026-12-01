"""Tests for tools/check-brief.py (builder-brief checker)."""
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
TOOL = ROOT / "tools" / "check-brief.py"
TEMPLATE = ROOT / "templates" / "builder-brief.txt"

EDIT_WRITE = "Edit and Write only for repo files"
HARD_RULES = [
    EDIT_WRITE,
    "no rm",
    "no pkill",
    "no-verdict = stop, no re-send, report",
    "a refused commit ends the run",
    "at most one heavy job",
    "Read/Grep",
    "a classifier/permission refusal means STOP and report",
]
SECTIONS = ["HARD RULES", "STOP CONDITIONS", "TEST COMMANDS"]
LINE_RE = re.compile(r"^[0-9]+: \[[a-z-]+\]$|^[0-9]+ finding\(s\)$")


def run_tool(*args, cwd=None, timeout=30):
    return subprocess.run(
        [sys.executable, "-I", str(TOOL), *args],
        capture_output=True,
        text=True,
        cwd=cwd,
        timeout=timeout,
    )


class CheckBrief(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        # realpath: the platform temp dir may itself sit behind a symlink.
        self.base = os.path.realpath(self._tmp.name)
        self.work = os.path.join(self.base, "work")
        os.mkdir(self.work)

    # helpers
    def lines(self, cd_lines=None):
        if cd_lines is None:
            cd_lines = [f'cd "{self.work}" && python3 -I -m unittest tests.test_x']
        out = ["# synthetic brief", "== TASK ==", "Do a thing.", "", "== HARD RULES =="]
        out += HARD_RULES
        out += ["dispatch-type: crew-builder"]
        out += ["", "== STOP CONDITIONS ==", "Stop when done.", "", "== TEST COMMANDS =="]
        out += cd_lines
        return out

    def write(self, lines, newline="\n"):
        path = os.path.join(self.base, "brief.txt")
        with open(path, "w", encoding="utf-8", newline="") as fh:
            fh.write(newline.join(lines) + newline)
        return path

    def check(self, lines, *extra, newline="\n"):
        path = self.write(lines, newline)
        return run_tool(path, *extra)

    def findings(self, res):
        return [l for l in res.stdout.splitlines() if re.match(r"^[0-9]+: ", l)]

    # 1
    def test_good_brief_exits_zero_with_empty_stdout(self):
        res = self.check(self.lines())
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)

    # 2
    def test_each_required_hard_rule_removed_is_reported(self):
        for rule in HARD_RULES:
            with self.subTest(rule=rule):
                lines = [l for l in self.lines() if l != rule]
                header = lines.index("== HARD RULES ==") + 1
                res = self.check(lines)
                self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
                tag = "edit-write-line-missing" if rule == EDIT_WRITE else "hard-rule-missing"
                self.assertIn(f"{header}: [{tag}]", res.stdout.splitlines())
                self.assertIn("1 finding(s)", res.stdout.splitlines())

    # 3
    def test_required_line_only_in_a_comment_counts_as_missing(self):
        lines = self.lines()
        i = lines.index("no pkill")
        lines[i] = "# no pkill"
        header = lines.index("== HARD RULES ==") + 1
        res = self.check(lines)
        self.assertEqual(res.returncode, 1)
        self.assertIn(f"{header}: [hard-rule-missing]", res.stdout.splitlines())

    # 4
    def test_test_command_without_cd(self):
        lines = self.lines(["python3 -m unittest tests.test_x"])
        n = len(lines)
        res = self.check(lines)
        self.assertEqual(res.returncode, 1)
        self.assertIn(f"{n}: [test-command-no-cd]", res.stdout.splitlines())

    # 5
    def test_semicolon_instead_of_and(self):
        lines = self.lines([f'cd "{self.work}" ; python3 -m unittest'])
        res = self.check(lines)
        self.assertEqual(res.returncode, 1)
        self.assertIn(f"{len(lines)}: [test-command-no-cd]", res.stdout.splitlines())

    # 6
    def test_cd_with_empty_command(self):
        lines = self.lines([f'cd "{self.work}" && '])
        res = self.check(lines)
        self.assertEqual(res.returncode, 1)
        self.assertIn(f"{len(lines)}: [test-command-no-cd]", res.stdout.splitlines())

    # 7
    def test_relative_cd_path(self):
        lines = self.lines(["cd work && python3 -m unittest"])
        # "work" exists relative to the tool's cwd, so only the relative-path rule can fail it.
        res = run_tool(self.write(lines), cwd=self.base)
        self.assertEqual(res.returncode, 1)
        self.assertIn(f"{len(lines)}: [test-command-no-cd]", res.stdout.splitlines())

    # 8
    def test_cd_to_missing_path(self):
        missing = os.path.join(self.base, "nope")
        lines = self.lines([f'cd "{missing}" && python3 -m unittest'])
        res = self.check(lines)
        self.assertEqual(res.returncode, 1)
        self.assertIn(f"{len(lines)}: [cd-path-missing]", res.stdout.splitlines())

    # 9
    def test_cd_to_regular_file(self):
        f = os.path.join(self.base, "afile")
        pathlib.Path(f).write_text("x")
        lines = self.lines([f"cd {f} && python3 -m unittest"])
        res = self.check(lines)
        self.assertEqual(res.returncode, 1)
        self.assertIn(f"{len(lines)}: [cd-path-missing]", res.stdout.splitlines())

    # 10
    def test_dotdot_component_escapes(self):
        os.mkdir(os.path.join(self.base, "sub"))
        p = f"{self.base}/sub/../work"
        self.assertTrue(os.path.isdir(p))
        lines = self.lines([f'cd "{p}" && python3 -m unittest'])
        res = self.check(lines)
        self.assertEqual(res.returncode, 1)
        self.assertIn(f"{len(lines)}: [cd-path-escapes]", res.stdout.splitlines())

    # 11
    def test_symlinked_directory_escapes(self):
        link = os.path.join(self.base, "link")
        os.symlink(self.work, link)
        lines = self.lines([f'cd "{link}" && python3 -m unittest'])
        res = self.check(lines)
        self.assertEqual(res.returncode, 1)
        self.assertIn(f"{len(lines)}: [cd-path-escapes]", res.stdout.splitlines())

    # 11b: trailing slashes are normalised, not an escape
    def test_trailing_slash_is_not_an_escape(self):
        res = self.check(self.lines([f'cd "{self.work}/" && python3 -m unittest']))
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)

    # 12
    def test_only_the_bad_test_command_line_is_reported(self):
        good1 = f'cd "{self.work}" && python3 -m unittest a'
        bad = "python3 -m unittest b"
        good2 = f"cd {self.work} && python3 -m unittest c"
        lines = self.lines([good1, bad, good2])
        bad_n = lines.index(bad) + 1
        res = self.check(lines)
        self.assertEqual(res.returncode, 1)
        self.assertEqual(
            res.stdout.splitlines(), [f"{bad_n}: [test-command-no-cd]", "1 finding(s)"]
        )

    # 13
    def test_output_names_line_and_rule_only(self):
        canary = "CANARYZQXWV"
        missing = os.path.join(self.base, canary)
        lines = self.lines(
            [
                f"echo {canary} run",
                f'cd "{missing}" && echo {canary}',
            ]
        )
        res = self.check(lines)
        self.assertEqual(res.returncode, 1)
        self.assertNotIn(canary, res.stdout)
        self.assertNotIn(canary, res.stderr)
        self.assertNotIn(self.base, res.stdout + res.stderr)
        out = res.stdout.splitlines()
        self.assertTrue(out)
        for l in out:
            self.assertRegex(l, LINE_RE)
        self.assertEqual(out[-1], "2 finding(s)")

    # 14
    def test_empty_file_reports_every_section_missing(self):
        path = os.path.join(self.base, "empty.txt")
        pathlib.Path(path).write_text("")
        res = run_tool(path)
        self.assertEqual(res.returncode, 1)
        got = [l for l in res.stdout.splitlines() if l == "0: [section-missing]"]
        self.assertEqual(len(got), len(SECTIONS), res.stdout)

    # 15
    def test_crlf_line_endings_pass(self):
        res = self.check(self.lines(), newline="\r\n")
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)

    # 16
    def test_missing_file_and_missing_argument_exit_two(self):
        res = run_tool(os.path.join(self.base, "does-not-exist.txt"))
        self.assertEqual(res.returncode, 2)
        self.assertTrue(res.stderr.startswith("check-brief: "), res.stderr)
        res = run_tool()
        self.assertEqual(res.returncode, 2)
        self.assertTrue(res.stderr.startswith("check-brief: "), res.stderr)

    # 17
    def test_template_placeholder_handling(self):
        ph = ["cd <worktree> && python3 -m unittest tests.test_x"]
        res = self.check(self.lines(ph), "--template")
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)

        missing = os.path.join(self.base, "nope")
        lines = self.lines([f"cd {missing} && python3 -m unittest"])
        res = self.check(lines, "--template")
        self.assertEqual(res.returncode, 1)
        self.assertIn(f"{len(lines)}: [cd-path-missing]", res.stdout.splitlines())

        lines = self.lines(ph)
        res = self.check(lines)
        self.assertEqual(res.returncode, 1)
        self.assertIn(f"{len(lines)}: [cd-path-missing]", res.stdout.splitlines())

    # 18
    def test_shipped_template_is_clean(self):
        res = run_tool(str(TEMPLATE), "--template")
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)

    # helper: one TEST COMMANDS line whose command part must be refused
    def assert_not_plain(self, commands):
        for command in commands:
            with self.subTest(command=command):
                lines = self.lines([f'cd "{self.work}" && {command}'])
                res = self.check(lines)
                self.assertEqual(
                    res.stdout.splitlines(),
                    [f"{len(lines)}: [command-not-plain]", "1 finding(s)"],
                    res.stderr,
                )
                self.assertEqual(res.returncode, 1)

    # 19
    def test_shell_control_characters_in_command(self):
        self.assert_not_plain(
            [
                "ls; ls",
                "ls && ls",
                "ls || ls",
                "ls & ls",
                "ls | tee out",
                "(ls)",
                "ls )",
                "{ ls",
                "ls }",
                "ls < in",
                "ls > out",
                "echo `pwd`",
                "echo $(pwd)",
                "\\ls",
                "ls \\",
            ]
        )

    # 20
    def test_second_cd_and_directory_words_in_command(self):
        self.assert_not_plain(
            [
                "cd /usr",
                "pushd /usr",
                "popd",
                '"cd" /usr',
                "c''d /usr",
                "env cd /usr",
                "eval ls",
                "source setup.sh",
                "exec ls",
                "builtin pwd",
                "command ls",
                "python3 -c 'cd'",
            ]
        )

    # 21
    def test_directory_change_by_nested_shell_or_flag(self):
        self.assert_not_plain(
            [
                "sh -c ls",
                "bash -c 'ls'",
                "/bin/zsh -c ls",
                "env -C /usr ls",
                "make -C /usr",
                "git -C /usr status",
            ]
        )

    # 22
    def test_plain_commands_still_pass(self):
        good = [
            "python3 -m unittest discover -s tests -p test_check_brief.py",
            "make test",
            "git status --short",
            "bash tests/run.sh",
            "grep -rn abcd commands_list",
        ]
        res = self.check(self.lines([f'cd "{self.work}" && {c}' for c in good]))
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)

    # 39
    def test_shell_with_a_c_flag_cluster(self):
        self.assert_not_plain(
            [
                "bash -lc ls",
                "sh -xc ls",
                "bash -ec 'ls'",
                "bash -cx ls",
                "bash --norc -c ls",
                "bash -x -c ls",
                "zsh -ic ls",
                "dash -c ls",
                "ksh -c ls",
                "fish -c ls",
                "/bin/dash -ec ls",
                "'bash' -lc ls",
                "env sh -xc ls",
            ]
        )

    # 40
    def test_capital_c_flag_after_any_program(self):
        self.assert_not_plain(
            [
                "go -C /tmp test",
                "pnpm -C /tmp test",
                "tar -C /tmp -xf x.tar",
                "tar -C/tmp -xf x.tar",
                'go "-C" /tmp test',
            ]
        )

    # 41
    def test_long_directory_options(self):
        self.assert_not_plain(
            [
                "make --directory=/tmp test",
                "uv --directory /tmp run pytest",
                "env --chdir=/tmp ls",
                "env --chdir /tmp ls",
                "git --work-tree=/tmp status",
                "git --work-tree /tmp status",
                "git --git-dir=/tmp/.git status",
                "git --git-dir /tmp/.git status",
                "bun --cwd=/tmp test",
                "yarn --cwd /tmp test",
                "npm --prefix=/tmp test",
                "npm --prefix /tmp test",
            ]
        )

    # 42
    def test_ordinary_commands_still_pass(self):
        good = [
            "python3 tests/x.py",
            "python3 -m unittest discover -s tests -p test_x.py",
            "bats tests/a.bats",
            "make test",
            "bash tests/run.sh",
            "bash --norc tests/run.sh",
            "tools/run.sh -c fast",
            "cc -c a.c",
            "tool --prefixed=1 --directory-mode",
            "tool a-C b--cwd",
        ]
        res = self.check(self.lines([f'cd "{self.work}" && {c}' for c in good]))
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)

    # helper: every command, each a TEST COMMANDS line of one brief, must pass
    def assert_all_plain(self, commands):
        res = self.check(self.lines([f'cd "{self.work}" && {c}' for c in commands]))
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)

    # 44
    def test_capital_c_flag_inside_a_flag_cluster(self):
        self.assert_not_plain(
            [
                "tar -xC /tmp -f x.tar",
                "tar -xzC/tmp -f x.tar",
                "make -sC /tmp test",
                "make -kC/tmp test",
                "env -iC/tmp ls",
            ]
        )

    # 45
    def test_env_split_string(self):
        self.assert_not_plain(
            [
                "env -S'-C/tmp ls'",
                "env -S'--chdir=/tmp ls'",
                "env -S'sh -c ls'",
                'env -S"bash -xc ls"',
                "env -S ls",
                "env -iS ls",
                "env -0S ls",
                "env -i '-S' ls",
                "/usr/bin/env -S ls",
                "'env' -S ls",
                "env --split-string=ls",
                "env --split-string ls",
                "env --split=ls",
                "env --s ls",
            ]
        )
        self.assert_all_plain(
            [
                "env -i make test",
                "env python3 tests/x.py --strict",
                "sort -S 1M a.txt",
                "printenv -S",
                "env-tool -S a",
            ]
        )

    # 46
    def test_environment_assignments(self):
        self.assert_not_plain(
            [
                "GIT_DIR=/tmp/.git git status",
                "GIT_WORK_TREE=/tmp git status",
                "npm_config_prefix=/tmp npm test",
                "BASH_ENV=/tmp/x.sh bash tests/run.sh",
                'GIT_DIR="/tmp/.git" git status',
                "_x1+=/tmp make test",
                "env GIT_WORK_TREE=/tmp git status",
                "env -i npm_config_prefix=/tmp npm test",
                "/usr/bin/env BASH_ENV=/tmp/x.sh bash tests/run.sh",
                "env 'GIT_DIR=/tmp/.git' git status",
            ]
        )
        self.assert_all_plain(
            [
                "make test VERBOSE=1",
                "python3 tests/x.py --name=value",
                "printenv HOME=1",
            ]
        )

    # 47
    def test_shortened_long_directory_options(self):
        self.assert_not_plain(
            [
                "make --dir=/tmp test",
                "make --direc /tmp test",
                "make --director=/tmp test",
                "env --chd=/tmp ls",
                "env --chdi /tmp ls",
                "git --wor=/tmp status",
                "git --work-t /tmp status",
                "git --git=/tmp/.git status",
                "git --git-d /tmp/.git status",
                "npm --pre=/tmp test",
                "npm --prefi /tmp test",
                "tar --dir=/tmp -xf x.tar",
            ]
        )
        self.assert_all_plain(["tool --di=1 --ch 2 --wo --gi --cw --pr", "tool --directly"])

    # 48
    def test_git_core_worktree_setting(self):
        self.assert_not_plain(
            [
                "git -c core.worktree=/tmp status",
                "git -c core.workTree=/tmp status",
                "git -c 'core.worktree=/tmp' status",
                "git -c core.work''tree=/tmp status",
                "git --config-env=core.worktree=HOME status",
            ]
        )
        self.assert_all_plain(["git -c core.pager=cat log"])

    # 49
    def test_more_shells_with_a_c_flag(self):
        self.assert_not_plain(
            [
                "mksh -c ls",
                "ash -c ls",
                "busybox ash -c ls",
                "csh -c ls",
                "tcsh -c ls",
                "yash -c ls",
                "rbash -c ls",
                "bash5 -c ls",
                "bash5.2 -c ls",
                "ksh93 -c ls",
                "$SHELL -c ls",
                "$BASH -c ls",
                '"$SHELL" -lc ls',
                "env $BASH -xc ls",
            ]
        )
        self.assert_all_plain(["echo $SHELL", "mksh tests/run.sh"])

    # 50: a shell name counts only when it ends the word
    def test_longer_program_names_may_take_a_c_flag(self):
        self.assert_all_plain(["shellcheck -x -c a", "fishtank -c x"])

    # 51
    def test_cd_line_after_a_header_outside_test_commands(self):
        for after in ["== TASK ==", "== HARD RULES ==", "== STOP CONDITIONS =="]:
            for line in [
                "cd /tmp && make clean",
                "  cd relative && ls",
                "cd\t/tmp&&ls",
                "cd <worktree> && make test",
            ]:
                with self.subTest(after=after, line=line):
                    lines = self.lines()
                    at = lines.index(after) + 1
                    lines.insert(at, line)
                    res = self.check(lines)
                    self.assertEqual(
                        res.stdout.splitlines(),
                        [f"{at + 1}: [cd-line-outside-test-commands]", "1 finding(s)"],
                        res.stderr,
                    )
                    self.assertEqual(res.returncode, 1)

    # 52
    def test_cd_line_under_a_heading_the_tool_does_not_know(self):
        for heading in [
            "**Test commands:**",
            "TEST COMMANDS:",
            "[TEST COMMANDS]",
            "-- TEST_COMMANDS --",
            "-- TEST-COMMANDS --",
            "—— TEST COMMANDS ——",
            "## TEST COMMANDS",
            "TEST COMMANDS",
        ]:
            with self.subTest(heading=ascii(heading)):
                lines = self.lines()
                at = lines.index("Do a thing.") + 1
                lines[at:at] = [heading, "cd /tmp && make clean"]
                res = self.check(lines)
                self.assertEqual(
                    res.stdout.splitlines(),
                    [f"{at + 2}: [cd-line-outside-test-commands]", "1 finding(s)"],
                    res.stderr,
                )

    # 53
    def test_other_lines_that_mention_cd_pass(self):
        lines = self.lines()
        at = lines.index("Do a thing.")
        lines[at:at] = [
            "cd into the folder first",
            "cdk deploy && report",
            "Each line is: cd PATH && COMMAND",
            "# cd /tmp && make clean",
        ]
        res = self.check(lines)
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)

    # 23
    def test_command_placeholder_only_with_template(self):
        lines = self.lines(["cd <worktree> && <test command>"])
        res = self.check(lines, "--template")
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)
        lines = self.lines([f'cd "{self.work}" && <test command>'])
        res = self.check(lines)
        self.assertIn(f"{len(lines)}: [command-not-plain]", res.stdout.splitlines())

    # 24
    def test_malformed_and_near_miss_headers(self):
        headers = [
            "== Test Commands ==",
            "==TEST COMMANDS==",
            "== TEST  COMMANDS ==",
            "== TESTCOMMANDS ==",
            "== TEST COMMAND S ==",
            " == TEST COMMANDS ==",
            "== TEST COMMANDS == ",
            "== TEST COMMANDS",
            "== Notes ==",
            "== HARD-RULES ==",
            "===",
        ]
        for header in headers:
            with self.subTest(header=header):
                lines = self.lines()
                at = lines.index("Stop when done.") + 1
                lines.insert(at, header)
                res = self.check(lines)
                self.assertEqual(
                    res.stdout.splitlines(),
                    [f"{at + 1}: [section-header-malformed]", "1 finding(s)"],
                    res.stderr,
                )
                self.assertEqual(res.returncode, 1)

    # 25
    def test_known_headers_and_commented_headers_pass(self):
        lines = ["# == Test Commands ==", "  # -- TEST COMMANDS --", "== TASK ==", "x"]
        res = self.check(lines + self.lines())
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)

    # helper: each line, put under STOP CONDITIONS, must be the one malformed header
    def assert_malformed_headers(self, headers):
        for header in headers:
            with self.subTest(header=header):
                lines = self.lines()
                at = lines.index("Stop when done.") + 1
                lines.insert(at, header)
                res = self.check(lines)
                self.assertEqual(
                    res.stdout.splitlines(),
                    [f"{at + 1}: [section-header-malformed]", "1 finding(s)"],
                    res.stderr,
                )
                self.assertEqual(res.returncode, 1)

    # 36
    def test_unknown_section_names_are_malformed(self):
        self.assert_malformed_headers(
            [
                "== EXTRA NOTES ==",
                "== TEST COMMAND ==",
                "== HARD RULE ==",
                "== STOP CONDITION ==",
                "== TASKS ==",
                "== NOTES ==",
            ]
        )

    # 37
    def test_header_lookalikes_with_other_delimiters(self):
        self.assert_malformed_headers(
            [
                "= TEST COMMANDS =",
                "-- TEST COMMANDS --",
                "** HARD RULES **",
                "__STOP CONDITIONS__",
                "- TASK -",
                "-- Hard Rule --",
                "*test command*",
                "--TestCommands--",
                "-- TEST   COMMAND S --",
                "--TASKS--",
                "=-*_ TASK _*-=",
                "= = TASK = =",
                "  -- TEST COMMANDS --  ",
                "-- TEST COMMANDS ==",
            ]
        )

    # 38
    def test_delimiter_lines_that_are_not_headers_pass(self):
        good = [
            "- task",
            "- TEST COMMANDS",
            "TEST COMMANDS --",
            "TASK",
            "- the task is - done",
            "-- EXTRA NOTES --",
            "- run the test commands -",
            "---",
            "***",
            "-",
        ]
        lines = self.lines()
        at = lines.index("Stop when done.")
        lines[at:at] = good
        res = self.check(lines)
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)

    # 26
    def test_control_characters_are_reported_with_line_number(self):
        codes = [0x0D, 0x0B, 0x0C, 0x00, 0x1B, 0x1C, 0x7F, 0x85, 0x2028, 0x2029]
        for char in map(chr, codes):
            for prefix in ["text ", "# comment "]:
                with self.subTest(char=ascii(char), prefix=prefix):
                    lines = self.lines()
                    at = lines.index("Stop when done.") + 1
                    lines.insert(at, f"{prefix}{char}more")
                    res = self.check(lines)
                    self.assertEqual(
                        res.stdout.splitlines(),
                        [f"{at + 1}: [control-char]", "1 finding(s)"],
                        res.stderr,
                    )
                    self.assertEqual(res.returncode, 1)

    # 43
    def test_format_characters_are_reported_with_line_number(self):
        # Category Cf: bidi override and isolate, zero-width space and joiner, BOM, soft hyphen.
        for char in map(chr, [0x202E, 0x2066, 0x200B, 0x200D, 0xFEFF, 0xAD]):
            for prefix in ["text ", "# comment "]:
                with self.subTest(char=ascii(char), prefix=prefix):
                    lines = self.lines()
                    at = lines.index("Stop when done.") + 1
                    lines.insert(at, f"{prefix}{char}more")
                    res = self.check(lines)
                    self.assertEqual(
                        res.stdout.splitlines(),
                        [f"{at + 1}: [control-char]", "1 finding(s)"],
                        res.stderr,
                    )
                    self.assertEqual(res.returncode, 1)

    # 27
    def test_tab_is_allowed(self):
        lines = self.lines()
        lines.insert(lines.index("Stop when done."), "a\ttab")
        res = self.check(lines)
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)

    # 28
    def test_only_the_crlf_return_is_removed(self):
        lines = self.lines()
        at = lines.index("Stop when done.")
        lines[at] += "\r"
        res = self.check(lines, newline="\r\n")
        self.assertIn(f"{at + 1}: [control-char]", res.stdout.splitlines())

        lines = self.lines()
        path = os.path.join(self.base, "brief.txt")
        pathlib.Path(path).write_bytes(("\n".join(lines) + "\r").encode("utf-8"))
        res = run_tool(path)
        self.assertIn(f"{len(lines)}: [control-char]", res.stdout.splitlines())

    # 29
    def test_second_cd_after_the_first(self):
        other = os.path.join(self.base, "other")
        os.mkdir(other)
        self.assert_not_plain([f"cd {other}"])

    # 30
    def test_required_phrase_only_outside_hard_rules_is_missing(self):
        for after in ["== TASK ==", "== STOP CONDITIONS =="]:
            with self.subTest(after=after):
                lines = [l for l in self.lines() if l != "no pkill"]
                lines.insert(lines.index(after) + 1, "no pkill")
                header = lines.index("== HARD RULES ==") + 1
                res = self.check(lines)
                self.assertEqual(
                    res.stdout.splitlines(),
                    [f"{header}: [hard-rule-missing]", "1 finding(s)"],
                    res.stderr,
                )

    # 31
    def test_empty_test_commands_section(self):
        lines = self.lines([])
        res = self.check(lines)
        self.assertEqual(res.returncode, 1)
        self.assertEqual(
            res.stdout.splitlines(), [f"{len(lines)}: [test-command-no-cd]", "1 finding(s)"]
        )

    # 32
    def test_lines_before_the_first_header_are_ignored(self):
        res = self.check(["python3 -m unittest", "cd relative && ls"] + self.lines())
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)

        lines = ["no pkill"] + [l for l in self.lines() if l != "no pkill"]
        header = lines.index("== HARD RULES ==") + 1
        res = self.check(lines)
        self.assertEqual(
            res.stdout.splitlines(), [f"{header}: [hard-rule-missing]", "1 finding(s)"]
        )

    def assert_refused_file(self, path):
        res = run_tool(path, timeout=10)
        self.assertEqual((res.returncode, res.stdout), (2, ""), res.stderr)
        self.assertTrue(res.stderr.startswith("check-brief: "), res.stderr)
        self.assertNotIn(self.base, res.stderr)

    # 33
    def test_directory_as_brief_exits_two(self):
        self.assert_refused_file(self.work)

    # 34
    def test_fifo_as_brief_exits_two_without_blocking(self):
        fifo = os.path.join(self.base, "fifo")
        os.mkfifo(fifo)
        self.assert_refused_file(fifo)

    # 35
    def test_size_cap(self):
        body = ("\n".join(self.lines()) + "\n").encode("utf-8")
        path = os.path.join(self.base, "big.txt")
        # Padding goes before the first header, where it is ignored.
        at_cap = b"#" * (262144 - len(body) - 1) + b"\n" + body
        pathlib.Path(path).write_bytes(at_cap)
        res = run_tool(path)
        self.assertEqual((res.returncode, res.stdout), (0, ""), res.stderr)
        pathlib.Path(path).write_bytes(b"#" + at_cap)
        self.assert_refused_file(path)

    # dispatch type
    def with_types(self, *declarations, extra=()):
        """The good brief with its dispatch-type line replaced by DECLARATIONS, then EXTRA."""
        lines = self.lines()
        i = lines.index("dispatch-type: crew-builder")
        lines[i : i + 1] = [*declarations, *extra]
        return lines, i + 1, lines.index("== HARD RULES ==") + 1

    def assert_findings(self, lines, *expected):
        res = self.check(lines)
        want = list(expected)
        if want:
            want.append(f"{len(want)} finding(s)")
        self.assertEqual(
            (res.returncode, res.stdout.splitlines()),
            (1 if expected else 0, want),
            res.stderr,
        )

    # 55
    def test_each_crew_dispatch_type_is_accepted(self):
        for line in (
            "dispatch-type: crew-builder",
            "dispatch-type: crew-reviewer",
            "- dispatch-type: crew-reviewer",
            "dispatch-type: crew-orchestrator:crew-builder",
        ):
            with self.subTest(line=line):
                lines, _, _ = self.with_types(line)
                self.assert_findings(lines)

    # 56
    def test_a_brief_naming_no_dispatch_type_is_reported(self):
        for declaration in ((), ("# dispatch-type: crew-builder",), ("dispatch type crew-builder",)):
            with self.subTest(declaration=declaration):
                lines, _, header = self.with_types(*declaration)
                self.assert_findings(lines, f"{header}: [dispatch-type-missing]")

    # 57
    def test_a_dispatch_type_outside_hard_rules_does_not_count(self):
        lines, _, header = self.with_types()
        lines.insert(lines.index("Do a thing."), "dispatch-type: crew-builder")
        self.assert_findings(lines, f"{header + 1}: [dispatch-type-missing]")

    # 58
    def test_any_other_dispatch_type_is_refused(self):
        for name in (
            "general-purpose",
            "claude",
            "fork",
            "feature-dev:code-reviewer",
            "crew-builder-2",
            "my-crew-builder",
            "Crew-Builder",
            "other-plugin:crew-builder",
            "crew-builder general-purpose",
            "",
        ):
            with self.subTest(name=name):
                lines, number, _ = self.with_types(f"dispatch-type: {name}")
                self.assert_findings(lines, f"{number}: [dispatch-type-not-allowed]")

    # 59
    def test_a_second_dispatch_type_is_reported_wherever_it_stands(self):
        lines, number, _ = self.with_types(
            "dispatch-type: crew-builder", "dispatch-type: crew-reviewer"
        )
        self.assert_findings(lines, f"{number + 1}: [dispatch-type-repeated]")
        lines, _, _ = self.with_types("dispatch-type: crew-builder")
        lines.insert(lines.index("Stop when done."), "dispatch-type: general-purpose")
        at = lines.index("dispatch-type: general-purpose") + 1
        self.assert_findings(
            lines, f"{at}: [dispatch-type-not-allowed]", f"{at}: [dispatch-type-repeated]"
        )

    # 60
    def test_a_test_runner_exception_with_a_reason_allows_another_type(self):
        for reason in (
            "test-runner exception: the suite needs a shell the guard list does not allow",
            "- test-runner exception: runs a container test",
        ):
            with self.subTest(reason=reason):
                lines, _, _ = self.with_types("dispatch-type: general-purpose", extra=(reason,))
                self.assert_findings(lines)

    # 61
    def test_an_exception_without_a_real_reason_allows_nothing(self):
        for line in (
            "test-runner exception:",
            "test-runner exception:   ",
            "test-runner exception: <why>",
            "# test-runner exception: commented out",
            "there is no test-runner exception: here",
        ):
            with self.subTest(line=line):
                lines, number, _ = self.with_types(
                    "dispatch-type: general-purpose", extra=(line,)
                )
                self.assert_findings(lines, f"{number}: [dispatch-type-not-allowed]")

    # 62
    def test_an_exception_outside_hard_rules_allows_nothing(self):
        lines, _, _ = self.with_types("dispatch-type: general-purpose")
        lines.insert(lines.index("Do a thing."), "test-runner exception: a reason")
        number = lines.index("dispatch-type: general-purpose") + 1
        self.assert_findings(lines, f"{number}: [dispatch-type-not-allowed]")

    # 63
    def test_an_exception_does_not_replace_the_dispatch_type(self):
        lines, _, header = self.with_types(extra=("test-runner exception: a reason",))
        self.assert_findings(lines, f"{header}: [dispatch-type-missing]")

    # 64
    def test_an_exception_does_not_excuse_an_empty_name_or_two_names(self):
        for name in ("", "general-purpose crew-builder"):
            with self.subTest(name=name):
                lines, number, _ = self.with_types(
                    f"dispatch-type: {name}", extra=("test-runner exception: a reason",)
                )
                self.assert_findings(lines, f"{number}: [dispatch-type-not-allowed]")

    # 65
    def test_a_crew_role_line_declares_the_matching_crew_type(self):
        for line in ("crew-role: builder", "crew-role: reviewer", "- crew-role: builder"):
            with self.subTest(line=line):
                lines, _, _ = self.with_types(line)
                self.assert_findings(lines)

    # 66
    def test_a_crew_role_line_takes_only_builder_or_reviewer(self):
        for role in ("tester", "crew-builder", "general-purpose", "builder reviewer", ""):
            for extra in ((), ("test-runner exception: a reason",)):
                with self.subTest(role=role, extra=extra):
                    lines, number, _ = self.with_types(f"crew-role: {role}", extra=extra)
                    self.assert_findings(lines, f"{number}: [dispatch-type-not-allowed]")

    # 67
    def test_a_crew_role_line_and_a_dispatch_type_are_two_declarations(self):
        lines, number, _ = self.with_types(
            "crew-role: builder", "dispatch-type: crew-builder"
        )
        self.assert_findings(lines, f"{number + 1}: [dispatch-type-repeated]")


if __name__ == "__main__":
    unittest.main()
