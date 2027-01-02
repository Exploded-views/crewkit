"""Tests for tools/lint-internal-text.py.

Every forbidden sample is built from parts, so this file passes the check it tests. The names and
prefixes are made up, and every test points the tool at a list in its own temp folder (HOME too), so
no real list is ever read.
"""
import contextlib
import importlib.util
import io
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
import unittest.mock

ROOT = pathlib.Path(__file__).resolve().parent.parent
TOOL = ROOT / "tools" / "lint-internal-text.py"


def j(*parts):
    return "".join(parts)


NAME = j("zor", "vex")
OTHER = j("quill", "moor")
PREFIX = j("q", "zk")
VAR = "CREWKIT_INTERNAL_NAMES"
ALLOW = ".internal-text-allow"

MESSAGE_ID = j("qz", "-", "417")
FOLLOWUP = j("fu", "-", "alpha", "-", "beta")
HOME_PATH = j("/ho", "me/", "pat", "/")
ADDRESS = j("10.", "20.30.40")
LINK = j("claude", ".ai/", "code/", "session_abc")
SAMPLES = {
    "message-id": MESSAGE_ID,
    "followup-id": FOLLOWUP,
    "home-path": HOME_PATH,
    "private-address": ADDRESS,
    "session-link": LINK,
}


def load_tool():
    spec = importlib.util.spec_from_file_location("lint_internal_text", TOOL)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Base(unittest.TestCase):
    def temp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        return pathlib.Path(d.name)

    def setUp(self):
        self.home = self.temp()

    def listfile(self, *lines, mode=0o600):
        f = self.temp() / "names.txt"
        f.write_text("".join(line + "\n" for line in lines), encoding="utf-8")
        f.chmod(mode)
        return f

    def env(self, names=None):
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_") and k != VAR}
        env["HOME"] = str(self.home)
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        if names is not None:
            env[VAR] = str(names)
        return env

    def repo(self, files, links=None):
        root = self.temp()
        for rel, content in files.items():
            p = root / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(content if isinstance(content, bytes) else content.encode("utf-8"))
        for rel, target in (links or {}).items():
            os.symlink(target, root / rel)
        for args in (["init", "-q"], ["add", "-A", "-f"]):
            subprocess.run(["git", "-C", str(root), *args], check=True, env=self.env())
        return root

    def run_tool(self, *args, names=None):
        return subprocess.run([sys.executable, "-I", str(TOOL), *map(str, args)],
                              capture_output=True, text=True, env=self.env(names))

    def check(self, files, *args, names=None, links=None):
        return self.run_tool("--root", self.repo(files, links), *args, names=names)

    def passes(self, r):
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out)
        self.assertIn("internal-text: clean (", r.stdout, out)
        return out

    def fails(self, r, *lines, forbidden=(), code=1):
        """Every failing case goes through here: the exit code, the wanted output, no `clean`, and
        no forbidden sample or name anywhere in the output."""
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, code, out)
        for line in lines:
            self.assertIn(line, out)
        self.assertNotIn("internal-text: clean", out)
        self.assertNotIn("Traceback", out)
        for bad in (NAME, OTHER, PREFIX + "-", *SAMPLES.values(), *forbidden):
            self.assertNotIn(bad.lower(), out.lower())
        return out

    def hits(self, rule, text, n=1):
        r = self.check({"a.md": "one\n" + text + "\n"})
        self.fails(r, f"a.md: {rule}: {n} hits (0 allowed)", forbidden=[text.strip()])

    def misses(self, *texts):
        self.passes(self.check({"a.md": "".join(t + "\n" for t in texts)}))


class Rules(Base):
    def test_each_rule_has_a_hit(self):
        for rule, sample in SAMPLES.items():
            with self.subTest(rule=rule):
                self.hits(rule, "see " + sample + " here")

    def test_message_id_boundaries(self):
        for text in (j("ab", "-123"), j("abcd", "-12345"), j("(ab", "-123)."), j("x=ab", "-123,")):
            with self.subTest(text=text):
                self.hits("message-id", text)
        self.misses(j("ab", "-12"), j("ab", "-123456"), j("a", "-123"), j("abcde", "-123"), j("AB", "-123"),
                    j("x/ab", "-123"), j("x.ab", "-123"), j("x-ab", "-123"), j("1ab", "-123"), j("x_ab", "-123"),
                    j("ab", "-123x"), j("ab", "-123_"), j("ab", "-123-x"))

    def test_message_id_leaves_ordinary_words_out(self):
        self.misses(j("non", "-1234"), j("mode", "-755"), j("home", "-123"), j("iso", "-8601"),
                    j("rfc", "-2119"), j("utf", "-1234"))

    def test_followup_id(self):
        self.hits("followup-id", j("(fu", "-a1", "-b2", "-c3)"))
        self.misses(j("fu", "-alpha"), j("x-fu", "-a", "-b"), j("xfu", "-a", "-b"), j("fu", "-a", "-b_"),
                    j("fun", "-a", "-b"))

    def test_home_path(self):
        for text in (j("/Us", "ers/", "pat", "/x"), j("/ho", "me/", "userx", "/x"), j("/ho", "me/", "pat.q-r_s", "/"),
                     j("~/", "code/x"), j("~/", "projects/x"), j("in .", "crew/x"), j("a/.", "crew/x"),
                     j(".", "wt-thing"), j("../.", "wt-thing/x")):
            with self.subTest(text=text):
                self.hits("home-path", text)
        self.misses(*(j("/ho", "me/", n, "/x") for n in ("user", "you", "me", "runner")),
                    j("/Us", "ers/", "you", "/x"), j("/ho", "me/"), j("/ho", "me/", "<name>/"),
                    j("/ho", "me/", "$USER/"), j("/ho", "me/", ".../"), j("x.", "crew/x"), j("x.", "wt-y"),
                    j("x~/", "code/"), j("~/", "codex/"), j("the .", "crew file"))

    def test_private_address(self):
        for text in (j("10.", "0.0.0"), j("10.", "255.255.255"), j("172.", "16.0.1"), j("172.", "31.255.1"),
                     j("192.", "168.1.1"), j("100.", "64.0.1"), j("100.", "127.255.1"), j("at 10.", "1.2.3."),
                     j("10.", "0.0.0", "/8")):
            with self.subTest(text=text):
                self.hits("private-address", text)
        self.misses(j("172.", "15.0.1"), j("172.", "32.0.1"), j("192.", "167.1.1"), j("100.", "63.0.1"),
                    j("100.", "128.0.1"), j("11.", "0.0.1"), j("110.", "0.0.1"), j("1.10.", "0.0.1"),
                    j("10.", "0.0.1.5"), j("10.", "0.0.256"), j("10.", "0.0.1234"), j("10.", "0.1"))

    def test_session_link(self):
        for part in ("code", "chat", "share", "artifact"):
            with self.subTest(part=part):
                self.hits("session-link", j("https://claude", ".ai/", part, "/x1"))
        self.hits("session-link", j("www.Claude", ".AI/", "code/x1"))
        self.hits("session-link", j("Claude", "-Session: see below"))
        self.hits("session-link", j("  > Claude", "-Session: x"))
        self.misses(j("claude", ".ai"), j("https://claude", ".ai/"), j("claude", ".ai/settings/x"),
                    j("notclaude", ".ai/", "code/x"), j("claude", ".ai/", "codex"),
                    j("the Claude", "-Session: trailer"))

    def test_two_hits_on_one_line_count_as_two(self):
        self.hits("message-id", MESSAGE_ID + " and " + j("qz", "-", "418"), n=2)

    def test_a_path_with_a_hit_is_checked_and_hidden(self):
        r = self.check({"a.md": "x\n", MESSAGE_ID + ".md": "x\n", "z.md": "x\n"})
        self.fails(r, "<path hidden> #2: message-id: 1 hits (0 allowed)")

    def test_a_hidden_path_hides_its_content_lines_too(self):
        r = self.check({"d/" + ADDRESS + ".md": MESSAGE_ID + "\n"})
        self.fails(r, "<path hidden> #1: private-address: 1 hits", "<path hidden> #1: message-id: 1 hits",
                   forbidden=["d/"])

    def test_an_id_naming_a_file_or_folder_is_found_at_any_depth(self):
        for rule, sample in (("message-id", MESSAGE_ID), ("followup-id", FOLLOWUP)):
            for path in ("d/e/" + sample + ".md", "d/" + sample + "/a.md", sample + "/a.md"):
                with self.subTest(rule=rule, path=path.replace(sample, rule)):
                    r = self.check({path: "x\n"})
                    self.fails(r, f"<path hidden> #1: {rule}: 1 hits (0 allowed)", forbidden=["d/"])

    def test_two_ids_in_one_path_count_as_two(self):
        r = self.check({MESSAGE_ID + "/" + MESSAGE_ID + ".md": "x\n"})
        self.fails(r, "<path hidden> #1: message-id: 2 hits (0 allowed)")

    def test_a_path_part_is_read_as_the_text_rule_reads_it(self):
        self.passes(self.check({"d/" + j("iso", "-8601") + ".md": "x\n", "d/x." + MESSAGE_ID: "x\n",
                                "d/" + j("ab", "-12") + "/a.md": "x\n"}))
        r = self.check({"a.md": "see d/" + MESSAGE_ID + "\n"})
        self.passes(r)

    def test_a_symlink_target_is_text(self):
        r = self.check({"a.md": "x\n"}, links={"l": HOME_PATH + "f"})
        self.fails(r, "l: home-path: 1 hits (0 allowed)")

    def test_a_clean_tree_says_so(self):
        out = self.passes(self.check({"a.md": "plain\n", "b.md": "text\n"}))
        self.assertIn("internal-text: clean (2 files, names NOT checked)", out)


class Names(Base):
    def named(self, files, *lines, links=None):
        return self.check(files, names=self.listfile(*(lines or (NAME,))), links=links)

    def test_a_name_is_a_whole_word_in_any_case(self):
        for text in (NAME, NAME.upper(), "(" + NAME.title() + ")", NAME + ".local-thing", "a/" + NAME + "#x"):
            with self.subTest(text=text):
                self.fails(self.named({"a.md": "see " + text + "\n"}), "a.md: internal-name: 1 hits (0 allowed)",
                           "internal-text: names loaded: 1")

    def test_a_longer_name_that_contains_it_passes(self):
        text = "\n".join([NAME + "s", "x" + NAME, NAME + "-two", "my-" + NAME, NAME + "_x", NAME + "9"])
        out = self.passes(self.named({"a.md": text + "\n"}))
        self.assertIn("internal-text: clean (1 files, names checked)", out)

    def test_a_name_in_a_path_is_found_and_hidden(self):
        r = self.named({"docs/" + NAME + "/a.md": "x\n"})
        self.fails(r, "<path hidden> #1: internal-name: 1 hits (0 allowed)", forbidden=["docs/"])

    def test_a_name_split_by_markup_or_percent_encoded(self):
        a, b = NAME[:3], NAME[3:]
        encoded = "".join("%%%02X" % ord(c) for c in NAME)
        for text in (a + "<b></b>" + b, a + "**" + b, a + "<!-- x -->" + b, encoded, a + "&#%d;" % ord(b[0]) + b[1:]):
            with self.subTest(text=text):
                self.fails(self.named({"a.md": "see " + text + "\n"}), "a.md: internal-name: 1 hits")

    def test_two_names_on_one_line_count_as_two(self):
        r = self.named({"a.md": NAME + " " + OTHER + "\n"}, NAME, OTHER)
        self.fails(r, "a.md: internal-name: 2 hits (0 allowed)", "internal-text: names loaded: 2")

    def test_a_public_repo_name_on_the_list_is_still_a_name(self):
        r = self.named({"a.md": "bitc\n"}, "bitc")
        self.fails(r, "a.md: internal-name: 1 hits")

    def test_a_name_with_a_dot_or_underscore(self):
        for name in (j("zor", ".", "vex"), j("zor", "_", "vex")):
            with self.subTest(name=name):
                r = self.check({"a.md": "see " + name + "\n"}, names=self.listfile(name))
                self.fails(r, "a.md: internal-name: 1 hits", forbidden=[name])
        self.passes(self.named({"a.md": j("zorxvex") + "\n"}, j("zor", ".", "vex")))

    def test_an_id_prefix_takes_any_number_of_digits(self):
        for digits in ("1", "123456"):
            with self.subTest(digits=digits):
                text = PREFIX.upper() + "-" + digits
                self.fails(self.named({"a.md": text + "\n"}, "id:" + PREFIX), "a.md: internal-id: 1 hits")
        self.passes(self.named({"a.md": "\n".join([PREFIX, PREFIX + "-", "x" + PREFIX + "-1",
                                                    PREFIX + "-1x"]) + "\n"}, "id:" + PREFIX))

    def test_the_default_list_is_read_from_home(self):
        d = self.home / ".config" / "crewkit"
        d.mkdir(parents=True)
        (d / "internal-names.txt").write_text(NAME + "\n")
        (d / "internal-names.txt").chmod(0o600)
        self.fails(self.check({"a.md": NAME + "\n"}), "a.md: internal-name: 1 hits", "names loaded: 1")


class TheList(Base):
    FILES = {"a.md": "plain\n"}

    def refused(self, names, *lines, args=()):
        return self.fails(self.check(self.FILES, *args, names=names), *lines)

    def test_a_missing_list_warns_and_the_other_rules_run(self):
        out = self.passes(self.check(self.FILES))
        self.assertEqual(out.count("WARNING"), 1, out)
        self.assertIn("internal-text: names NOT checked", out)
        r = self.check({"a.md": ADDRESS + "\n"})
        self.fails(r, "private-address: 1 hits", "internal-text: names NOT checked")

    def test_a_missing_list_with_require_names_is_refused(self):
        self.refused(None, "no internal-names list", args=("--require-names",))

    def test_a_variable_naming_a_missing_file_is_refused(self):
        self.refused(self.temp() / "absent", "no internal-names list")

    def test_a_list_with_no_entries_is_refused(self):
        for lines in ((), ("# only", "", "  # comments")):
            for args in ((), ("--require-names",)):
                with self.subTest(lines=lines, args=args):
                    self.refused(self.listfile(*lines), "holds no entry", args=args)

    def test_comments_blank_lines_and_indent_are_ignored(self):
        names = self.listfile("# " + OTHER, "", "   ", "  # " + OTHER, "  " + NAME + "  ")
        self.fails(self.check({"a.md": OTHER + " " + NAME + "\n"}, names=names),
                   "a.md: internal-name: 1 hits", "names loaded: 1")

    def test_a_byte_order_mark_is_not_part_of_the_first_name(self):
        r = self.check({"a.md": NAME + "\n"}, names=self.listfile("\ufeff" + NAME))
        self.fails(r, "a.md: internal-name: 1 hits")

    def test_a_bad_line_refuses_the_list_by_number_only(self):
        for bad in (NAME + " " + OTHER, NAME + "/x", "id:" + NAME, "id:a", "id:abcde", "id:AB", "id:ab-1", "x:" + NAME,
                    NAME + " # note"):
            with self.subTest(bad=bad):
                out = self.refused(self.listfile(OTHER, bad), "line 2 of the internal-names list")
                self.assertNotIn(bad, out)

    def test_a_link_is_refused(self):
        link = self.temp() / "link"
        os.symlink(self.listfile(NAME), link)
        self.refused(link, "a symlink is refused")

    def test_a_list_open_to_group_or_other_is_refused(self):
        for mode in (0o640, 0o604, 0o660, 0o606, 0o610, 0o601):
            with self.subTest(mode=oct(mode)):
                self.refused(self.listfile(NAME, mode=mode), "open to group or other")

    def test_a_folder_is_refused(self):
        self.refused(self.temp(), "is not a regular file")

    def test_a_fifo_is_refused_and_never_waited_on(self):
        fifo = self.temp() / "fifo"
        os.mkfifo(fifo, 0o600)
        self.refused(fifo, "is not a regular file")

    def test_a_list_owned_by_someone_else_is_refused(self):
        tool, root, names = load_tool(), self.repo(self.FILES), self.listfile(NAME)
        out, err = io.StringIO(), io.StringIO()
        with unittest.mock.patch.dict(os.environ, self.env(names), clear=True), \
                unittest.mock.patch.object(tool.export.os, "getuid", return_value=os.getuid() + 1), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = tool.main(["--root", str(root)])
        r = subprocess.CompletedProcess([], code, out.getvalue(), err.getvalue())
        self.fails(r, "is not owned by the user running the check")

    def test_the_trust_rule_is_the_one_export_uses(self):
        tool = load_tool()
        calls = []

        def spy(path, label, runner, error):
            calls.append(label)
            return None

        with unittest.mock.patch.object(tool.export, "read_trusted", spy):
            self.assertIsNone(tool.export.load_private_repos.__wrapped__("x"))
            self.assertIsNone(tool.load_names("x"))
        self.assertEqual(calls, ["the private-repos list", "the internal-names list"])


class Allowance(Base):
    TWO = {"d/a.md": MESSAGE_ID + " " + MESSAGE_ID + "\n"}

    def allowed(self, *lines, files=None):
        return self.check({**(files or self.TWO), ALLOW: "".join(line + "\n" for line in lines)})

    def line(self, path="d/a.md", rule="message-id", count="2", reason="test data"):
        return "  ".join([path, rule, count, reason])

    def test_the_exact_count_passes_and_is_shown(self):
        out = self.passes(self.allowed("# why", "", self.line()))
        self.assertIn("d/a.md: message-id: 2 hits (2 allowed)", out)

    def test_one_more_hit_than_the_count_fails(self):
        self.fails(self.allowed(self.line(count="1")), "d/a.md: message-id: 2 hits (1 allowed)")

    def test_one_fewer_hit_than_the_count_fails(self):
        self.fails(self.allowed(self.line(count="3")), "d/a.md: message-id: 2 hits (3 allowed): lower the count")

    def test_an_allowance_with_no_hit_left_fails(self):
        r = self.allowed(self.line(), files={"d/a.md": "plain\n"})
        self.fails(r, "d/a.md: message-id: 0 hits (2 allowed): lower the count")

    def test_an_allowance_covers_its_own_rule_and_file_only(self):
        files = {**self.TWO, "d/b.md": MESSAGE_ID + "\n", "d/c.md": ADDRESS + "\n"}
        r = self.allowed(self.line(), self.line(path="d/c.md", count="1"), files=files)
        self.fails(r, "d/b.md: message-id: 1 hits (0 allowed)", "d/c.md: private-address: 1 hits (0 allowed)",
                   "d/c.md: message-id: 0 hits (1 allowed)")

    def test_a_name_cannot_be_allowed(self):
        r = self.check({"a.md": NAME + "\n", ALLOW: self.line(path="a.md", rule="internal-name", count="1") + "\n"},
                       names=self.listfile(NAME))
        self.fails(r, ALLOW + " line 1: the names rule can't be allowed")

    def test_each_malformed_form_refuses_by_line_number(self):
        for bad, why in (("d/a.md message-id 2 x", "malformed"),
                         ("d/a.md  message-id  2", "no reason"),
                         ("d/a.md  message-id  2  ", "no reason"),
                         ("d/a.md  message-id  2    ", "no reason"),
                         (self.line(rule="messages"), "unknown rule"),
                         (self.line(count="0"), "count"),
                         (self.line(count="-1"), "count"),
                         (self.line(count="two"), "count"),
                         (self.line(count="2x"), "count"),
                         (self.line(path="d/none.md"), "not a tracked file"),
                         (self.line(path=""), "malformed")):
            with self.subTest(bad=bad):
                self.fails(self.allowed("# c", bad), f"{ALLOW} line 2: ", why)

    def test_a_duplicate_is_refused(self):
        self.fails(self.allowed(self.line(), self.line(count="1")), f"{ALLOW} line 2: a duplicate")

    def test_the_allow_file_is_checked_like_any_other(self):
        r = self.allowed(self.line(reason="from " + ADDRESS))
        self.fails(r, ALLOW + ": private-address: 1 hits (0 allowed)")

    def test_an_untracked_allow_file_allows_nothing(self):
        root = self.repo(self.TWO)
        (root / ALLOW).write_text(self.line() + "\n")
        self.fails(self.run_tool("--root", root), "d/a.md: message-id: 2 hits (0 allowed)")

    def test_a_linked_allow_file_is_refused(self):
        other = self.temp() / "allow"
        other.write_text(self.line() + "\n")
        r = self.check(self.TWO, links={ALLOW: str(other)})
        self.fails(r, ALLOW + " is not a regular file")


class Ids(Base):
    """An id: line of the list counts as internal-id, which may be allowed; a name never may."""
    ID = j(PREFIX, "-", "7")
    ENTRY = "id:" + PREFIX
    TWO = {"d/a.md": j(PREFIX, "-", "7") + " " + j(PREFIX, "-", "8") + "\n"}

    def line(self, count, rule="internal-id", path="d/a.md"):
        return "  ".join([path, rule, str(count), "test data"])

    def listed(self, files, *allow, entries=None, args=(), listed=True):
        tree = {**files, ALLOW: "".join(line + "\n" for line in allow)} if allow else files
        names = self.listfile(*(entries or (self.ENTRY,))) if listed else None
        return self.check(tree, *args, names=names)

    def refused(self, r, *lines):
        return self.fails(r, *lines, forbidden=[self.ENTRY])

    def test_an_id_counts_under_its_own_rule(self):
        self.refused(self.listed(self.TWO), "d/a.md: internal-id: 2 hits (0 allowed)")

    def test_the_exact_count_of_ids_passes(self):
        out = self.passes(self.listed(self.TWO, self.line(2)))
        self.assertIn("d/a.md: internal-id: 2 hits (2 allowed)", out)

    def test_one_id_more_or_fewer_than_the_count_fails(self):
        self.refused(self.listed(self.TWO, self.line(1)), "d/a.md: internal-id: 2 hits (1 allowed)")
        self.refused(self.listed(self.TWO, self.line(3)), "d/a.md: internal-id: 2 hits (3 allowed): lower the count")

    def test_an_id_allowance_never_covers_a_name(self):
        files = {"d/a.md": self.ID + " " + NAME + "\n"}
        r = self.listed(files, self.line(1), entries=(NAME, self.ENTRY))
        self.refused(r, "d/a.md: internal-name: 1 hits (0 allowed)", "d/a.md: internal-id: 1 hits (1 allowed)")
        r = self.listed(files, self.line(1, rule="internal-name"), entries=(NAME, self.ENTRY))
        self.refused(r, ALLOW + " line 1: the names rule can't be allowed")

    def test_a_name_wins_over_an_id(self):
        for name in (self.ID, j("ab.", self.ID)):
            with self.subTest(dotted="." in name):
                files = {"d/a.md": "see " + name + "\n"}
                out = self.refused(self.listed(files, entries=(name, self.ENTRY)),
                                   "d/a.md: internal-name: 1 hits (0 allowed)")
                self.assertNotIn("internal-id", out)
                self.refused(self.listed(files, self.line(1), entries=(name, self.ENTRY)),
                             "d/a.md: internal-name: 1 hits (0 allowed)",
                             "d/a.md: internal-id: 0 hits (1 allowed): lower the count")

    def test_ids_are_counted_in_every_view_and_once(self):
        for text in (self.ID, PREFIX + "-<b></b>7", PREFIX + "%2D7"):
            with self.subTest(n=len(text)):
                self.refused(self.listed({"d/a.md": text + "\n"}), "d/a.md: internal-id: 1 hits (0 allowed)")

    def test_a_message_id_of_a_listed_prefix_counts_under_both_rules(self):
        r = self.listed({"d/a.md": PREFIX + "-417\n"})
        self.refused(r, "d/a.md: message-id: 1 hits (0 allowed)", "d/a.md: internal-id: 1 hits (0 allowed)")

    def test_a_run_without_the_list_leaves_an_id_allowance_alone(self):
        out = self.passes(self.listed(self.TWO, self.line(2), listed=False))
        self.assertIn("internal-text: names NOT checked", out)
        self.assertNotIn("internal-id", out)
        r = self.listed({"d/a.md": ADDRESS + "\n"}, self.line(2), listed=False)
        self.refused(r, "d/a.md: private-address: 1 hits")
        r = self.listed(self.TWO, self.line(2), listed=False, args=("--require-names",))
        self.refused(r, "no internal-names list")

    def test_an_id_allowance_is_stale_under_a_list_with_no_id_line(self):
        r = self.listed(self.TWO, self.line(2), entries=(NAME,))
        self.refused(r, "d/a.md: internal-id: 0 hits (2 allowed): lower the count")

    def test_an_id_in_a_path_is_not_covered_by_an_allowance(self):
        path = "d/" + self.ID + "/a.md"
        own = self.line(1, path=ALLOW)
        for count, text in ((1, self.ID), (2, self.ID)):
            with self.subTest(count=count):
                r = self.listed({path: text + "\n"}, self.line(count, path=path), own)
                self.refused(r, f"<path hidden> #2: internal-id: 1 hits ({count} allowed)",
                             "and 1 in the path, which can't be allowed")
        r = self.listed({path: "plain\n"})
        self.refused(r, "<path hidden> #1: internal-id: 0 hits (0 allowed), and 1 in the path")

    def test_ids_are_checked_in_a_given_text(self):
        body = self.temp() / "body.md"
        body.write_text(self.ID + "\n")
        r = self.run_tool("--text", body, names=self.listfile(self.ENTRY))
        self.refused(r, "body.md: internal-id: 1 hits (0 allowed)")

    def test_a_given_path_is_judged_part_by_part(self):
        d = self.temp() / MESSAGE_ID
        d.mkdir()
        (d / "bad.md").write_text(ADDRESS + "\n")
        self.refused(self.run_tool("--text", d / "bad.md"), "<path hidden> #1: private-address: 1 hits (0 allowed)")


class Text(Base):
    def outside(self, *contents):
        d = self.temp()
        paths = []
        for i, c in enumerate(contents):
            paths.append(d / f"body{i}.md")
            paths[-1].write_text(c)
        return paths

    def test_a_hit_in_a_file_outside_the_tree(self):
        clean, dirty = self.outside("fine\n", "see " + LINK + "\n")
        self.fails(self.run_tool("--text", clean, dirty), "body1.md: session-link: 1 hits (0 allowed)")
        self.assertIn("internal-text: clean (1 files, names NOT checked)", self.passes(self.run_tool("--text", clean)))

    def test_names_are_checked_in_text(self):
        body, = self.outside(NAME + "\n")
        r = self.run_tool("--text", body, "--require-names", names=self.listfile(NAME))
        self.fails(r, "body0.md: internal-name: 1 hits")

    def test_no_allowance_applies(self):
        root = self.repo({"m.md": MESSAGE_ID + "\n", ALLOW: "m.md  message-id  1  x\n"})
        self.passes(self.run_tool("--root", root))
        self.fails(self.run_tool("--text", root / "m.md"), "m.md: message-id: 1 hits (0 allowed)")

    def test_a_given_path_that_holds_a_hit_is_hidden_and_not_counted(self):
        d = self.temp() / ADDRESS
        d.mkdir()
        (d / "ok.md").write_text("fine\n")
        self.passes(self.run_tool("--text", d / "ok.md"))
        (d / "bad.md").write_text(ADDRESS + "\n")
        out = self.fails(self.run_tool("--text", d / "bad.md"), "<path hidden> #1: private-address: 1 hits")
        self.assertNotIn("tracked files", out)

    def test_a_missing_file_fails(self):
        self.fails(self.run_tool("--text", self.temp() / "absent.md"), "absent.md: unreadable")


class Reading(Base):
    def test_a_tracked_file_that_cannot_be_read_fails(self):
        root = self.repo({"a.md": "x\n", "b.md": "x\n"})
        (root / "a.md").rename(self.temp() / "moved")
        self.fails(self.run_tool("--root", root), "a.md: unreadable")
        (root / "a.md").mkdir()
        self.fails(self.run_tool("--root", root), "a.md: unreadable")

    @unittest.skipIf(os.getuid() == 0, "root reads a mode 000 file")
    def test_a_mode_000_file_fails(self):
        root = self.repo({"a.md": "x\n"})
        (root / "a.md").chmod(0)
        self.addCleanup((root / "a.md").chmod, 0o600)
        self.fails(self.run_tool("--root", root), "a.md: unreadable")

    def test_a_fifo_in_the_tree_fails_and_is_not_waited_on(self):
        root = self.repo({"a.md": "x\n"})
        (root / "a.md").rename(self.temp() / "moved")
        os.mkfifo(root / "a.md")
        self.fails(self.run_tool("--root", root), "a.md: unreadable")

    def test_a_file_that_is_not_utf8_is_still_read(self):
        for raw in (b"caf\xe9 " + ADDRESS.encode() + b"\n", b"\x00\x01 " + ADDRESS.encode() + b" \x00",
                    ("see " + ADDRESS + "\n").encode("utf-16"), ("see " + ADDRESS + "\n").encode("utf-16-le")):
            with self.subTest(raw=raw[:4]):
                r = self.check({"blob.bin": raw})
                self.fails(r, "blob.bin: private-address: ")

    def test_a_name_in_a_file_that_is_not_utf8(self):
        r = self.check({"blob.bin": b"\xff\x00 " + NAME.encode() + b" "}, names=self.listfile(NAME))
        self.fails(r, "blob.bin: internal-name: ")

    def test_usage_errors_exit_2(self):
        root = self.repo({"a.md": "x\n", "d/b.md": "x\n"})
        for args in (("--bogus",), ("--root",), ("--text",), ("--root", root, "--text", root / "a.md"),
                     ("--root", self.temp()), ("--root", root / "d"), ("--root", root / "absent"), ("--require",)):
            with self.subTest(args=args):
                self.fails(self.run_tool(*args), code=2)

    def test_the_default_root_is_this_repository(self):
        tool = load_tool()
        self.assertEqual(tool.DEFAULT_ROOT, ROOT)


FORM = {
    "message-id": "internal-text: message-id: a short lower-case prefix, a hyphen and 3 to 5 digits, as in an "
                  "internal message id.",
    "followup-id": "internal-text: followup-id: the two letters fu and two or more further parts, joined by "
                   "hyphens, as in an internal follow-up id.",
    "home-path": "internal-text: home-path: a path that names a user's home folder, or a code, projects, crew state "
                 "or worktree folder.",
    "private-address": "internal-text: private-address: an IPv4 address from a private or carrier-grade range.",
    "session-link": "internal-text: session-link: a link to a Claude session, chat, share or artifact, or a session "
                    "trailer line.",
    "internal-name": "internal-text: internal-name: a name on the local list of internal names; a name can't be "
                     "allowed.",
    "internal-id": "internal-text: internal-id: a numbered id with a prefix from the local list.",
}
ALLOW_HOW = ("internal-text: test data is allowed by one line in .internal-text-allow: the path, the rule, the exact "
             "count and a reason, with two spaces between them.")
HIDDEN_HOW = ("internal-text: hidden path: the path holds a hit itself and is shown by its place in the sorted list "
              "of tracked files (git ls-files); a path can't be allowed, so rename the file.")


class Sentences(Base):
    def test_each_rule_says_which_form_it_saw(self):
        for rule, sample in SAMPLES.items():
            with self.subTest(rule=rule):
                out = self.fails(self.check({"a.md": "see " + sample + " here\n"}), FORM[rule], ALLOW_HOW)
                self.assertEqual([r for r in FORM if FORM[r] in out], [rule], out)

    def test_a_listed_name_and_a_listed_id_say_their_form(self):
        r = self.check({"a.md": NAME + "\n"}, names=self.listfile(NAME))
        out = self.fails(r, FORM["internal-name"])
        self.assertNotIn(ALLOW_HOW, out)
        r = self.check({"a.md": PREFIX + "-7\n"}, names=self.listfile("id:" + PREFIX))
        self.fails(r, FORM["internal-id"], ALLOW_HOW, forbidden=["id:" + PREFIX])

    def test_a_form_is_said_once_and_so_is_the_allowance(self):
        r = self.check({"a.md": MESSAGE_ID + "\n", "b.md": MESSAGE_ID + " " + ADDRESS + "\n"})
        out = self.fails(r, FORM["message-id"], FORM["private-address"])
        for sentence in (FORM["message-id"], FORM["private-address"], ALLOW_HOW):
            self.assertEqual(out.count(sentence), 1, out)
        self.assertNotIn(HIDDEN_HOW, out)

    def test_a_stale_allowance_says_the_form_too(self):
        r = self.check({"a.md": "x\n", ALLOW: "a.md  message-id  1  x\n"})
        self.fails(r, FORM["message-id"], ALLOW_HOW)

    def test_a_passing_tree_says_no_sentence(self):
        out = self.passes(self.check({"a.md": MESSAGE_ID + "\n", ALLOW: "a.md  message-id  1  x\n"}))
        for sentence in (*FORM.values(), ALLOW_HOW, HIDDEN_HOW):
            self.assertNotIn(sentence, out)

    def test_a_hidden_path_says_rename(self):
        out = self.fails(self.check({MESSAGE_ID + ".md": "x\n"}), HIDDEN_HOW, FORM["message-id"])
        self.assertEqual(out.count(HIDDEN_HOW), 1, out)
        root = self.repo({ADDRESS + ".md": "x\n"})
        (root / (ADDRESS + ".md")).rename(self.temp() / "moved")
        self.fails(self.run_tool("--root", root), "<path hidden> #1: unreadable", HIDDEN_HOW)

    def test_a_path_can_not_be_allowed_under_any_rule(self):
        for rule, sample in SAMPLES.items():
            if rule in ("session-link", "home-path"):
                continue  # they hold a slash, which the allow line's path would need folders for
            with self.subTest(rule=rule):
                path = sample + ".md"
                allow = "".join("  ".join([p, rule, "1", "test data"]) + "\n" for p in (path, ALLOW))
                r = self.check({path: "x\n", ALLOW: allow})
                self.fails(r, f"<path hidden> #2: {rule}: 1 hits (1 allowed)", HIDDEN_HOW)

    def test_a_given_text_says_the_form_and_no_allowance(self):
        body = self.temp() / "body.md"
        body.write_text(ADDRESS + "\n")
        out = self.fails(self.run_tool("--text", body), FORM["private-address"])
        self.assertNotIn(ALLOW_HOW, out)


class PrTexts(Base):
    """--pr-texts, as tools/lint-pr-text.py runs the check: the files are named by the text's kind."""
    NOTICE = "this does not fail the step, and nothing is needed unless it is an internal id; then "
    ACTIONS = {
        "title": "edit the title on the pull request, then push a commit so that it is checked again.",
        "body": "edit the body on the pull request, then push a commit so that it is checked again.",
        "branch": "push the work under another branch name and open a new pull request.",
        "commit abc": "reword that commit message and force-push the branch; a message already on main stays, so "
                      "tell a maintainer.",
    }

    def texts(self, content, *args, label="title", names=None):
        d = self.temp()
        (d / label).write_text(content + "\n")
        return subprocess.run([sys.executable, "-I", str(TOOL), *args, "--text", label], cwd=d,
                              capture_output=True, text=True, env=self.env(names))

    def test_a_message_id_is_only_a_notice(self):
        for label, action in self.ACTIONS.items():
            with self.subTest(label=label):
                out = self.passes(self.texts(MESSAGE_ID, "--pr-texts", label=label))
                self.assertIn(f"internal-text: {label}: message-id: 1 hits (notice, does not fail)\n", out)
                self.assertIn(f"internal-text: {label}: what to do: {self.NOTICE}{action}\n", out)
                self.assertIn(FORM["message-id"], out)
                self.assertNotIn(MESSAGE_ID, out)

    def test_every_other_rule_fails_and_says_what_to_do(self):
        for rule, sample in SAMPLES.items():
            if rule == "message-id":
                continue
            for label, action in self.ACTIONS.items():
                with self.subTest(rule=rule, label=label):
                    r = self.texts("see " + sample, "--pr-texts", label=label)
                    out = self.fails(r, f"internal-text: {label}: {rule}: 1 hits (0 allowed)",
                                     f"internal-text: {label}: what to do: {action}\n", FORM[rule])
                    self.assertNotIn(ALLOW_HOW, out)
                    self.assertNotIn(HIDDEN_HOW, out)

    def test_a_name_and_a_listed_id_still_fail(self):
        self.fails(self.texts(NAME, "--pr-texts", names=self.listfile(NAME)), "title: internal-name: 1 hits (0",
                   "what to do: edit the title", FORM["internal-name"])
        self.fails(self.texts(PREFIX + "-417", "--pr-texts", names=self.listfile("id:" + PREFIX)),
                   "title: internal-id: 1 hits (0", "title: message-id: 1 hits (notice", forbidden=["id:" + PREFIX])

    def test_without_the_flag_a_message_id_fails_and_no_advice_is_given(self):
        out = self.fails(self.texts(MESSAGE_ID), "title: message-id: 1 hits (0 allowed)")
        self.assertNotIn("what to do", out)


class LogSafety(Base):
    def lines_naming(self, out, part):
        found = [line for line in out.splitlines() if part in line]
        self.assertTrue(found, out)
        for line in found:
            self.assertTrue(line.startswith("internal-text: "), line)
        return found

    def test_a_file_named_like_a_workflow_command(self):
        name = "::error file=x::hello.md"
        out = self.fails(self.check({name: ADDRESS + "\n"}), "private-address: 1 hits")
        self.lines_naming(out, "hello.md")
        self.assertNotIn("::error", out)
        self.assertIn("internal-text: \\x3a:error file=x::hello.md: private-address: ", out)

    def test_a_file_named_with_the_older_command_syntax(self):
        for name in ("##[error]hello.md", "a###[group]hello.md"):
            with self.subTest(name=name):
                out = self.fails(self.check({name: ADDRESS + "\n"}), "private-address: 1 hits")
                self.lines_naming(out, "hello.md")
                self.assertNotIn("##[", out)
                self.assertIn(name.replace("##[", "#\\x23[") + ": private-address", out)

    def test_an_unreadable_file_named_like_a_command(self):
        root = self.repo({"::warning::hello.md": "x\n"})
        (root / "::warning::hello.md").rename(self.temp() / "moved")
        out = self.fails(self.run_tool("--root", root), "unreadable")
        self.lines_naming(out, "hello.md")
        self.assertNotIn("::warning", out)

    def test_control_characters_in_a_name_are_escaped(self):
        out = self.fails(self.check({"a\nb\x1b[31m.md": ADDRESS + "\n"}), "private-address: 1 hits")
        self.assertIn("internal-text: a\\nb\\x1b[31m.md: private-address", out)
        self.assertNotIn("\x1b", out)


class Widened(Base):
    def test_more_ordinary_words(self):
        for word in ("fix", "bug", "feat", "gh", "pr", "sha", "aes", "rsa", "pep", "http", "port", "line"):
            with self.subTest(word=word):
                self.misses(j(word, "-1234"), j(word, "-256"))

    def test_a_home_name_ends_where_a_name_can_not_go_on(self):
        unix = j("/ho", "me/", "pat")
        for text in (unix, "HOME=" + unix, "in " + unix + ".", unix + ":" + "x", '"' + unix + '"', unix + " x",
                     j("/Us", "ers/", "pat"), j("/ho", "me/", "user-x"), j("/ho", "me/", "me.x"),
                     j("/ho", "me/", "rooted")):
            with self.subTest(text=text):
                self.hits("home-path", text)

    def test_the_placeholders_stay_allowed_in_every_form(self):
        texts = []
        for n in ("user", "you", "me", "runner", "ubuntu", "root", "linuxbrew",
                  "crewkit", "crew", "t", "u"):
            unix = j("/ho", "me/", n)
            texts += [unix, unix + "/x", unix + ".", unix + "...", "HOME=" + unix + ":", j("/Us", "ers/", n),
                      j("C:", "\\Us", "ers\\", n), j("C:", "\\Us", "ers\\", n, "\\x"),
                      j("x/-Us", "ers-", n, "-code"), j("x/-ho", "me-", n, "-code")]
        self.misses(*texts)

    def test_the_windows_form(self):
        win = j("C:", "\\Us", "ers\\", "pat")
        for text in (win, win + "\\x", "in " + win + ".", j("d:", "\\us", "ers\\", "pat"),
                     j("C:", "\\\\Us", "ers\\\\", "pat")):
            with self.subTest(text=text):
                self.hits("home-path", text)
        self.misses(j("\\Us", "ers\\", "pat"), j("ABC:", "\\Us", "ers\\", "pat"),
                    j("C:", "\\Us", "ers\\", "<name>"), j("C:", "\\Us", "ers\\"))

    def test_the_session_folder_form(self):
        for text in (j("-Us", "ers-", "pat", "-code"), j("p/-ho", "me-", "pat", "-x"), j("-ho", "me-", "pat", "-"),
                     j("`-ho", "me-", "pat.q_r", "-x`")):
            with self.subTest(text=text):
                self.hits("home-path", text)
        self.misses(j("work-from-ho", "me-", "days", "-x"), j("--ho", "me-", "dir", "-x"), j("x.-ho", "me-", "a", "-"),
                    j("-ho", "me-", "pat"), j("-ho", "me-", "<name>", "-"), j("-ho", "me-", "..", "-"))

    def test_a_session_folder_in_a_tracked_path(self):
        r = self.check({j("-ho", "me-", "pat", "-x") + "/a.md": "x\n"})
        self.fails(r, "<path hidden> #1: home-path: 1 hits (0 allowed)", forbidden=[j("-ho", "me-", "pat")])


class Trees(Base):
    def test_an_empty_root_is_refused(self):
        self.fails(self.run_tool("--root", ""), "--root is empty", code=2)

    def test_a_tree_with_no_tracked_file_is_refused(self):
        self.fails(self.check({}), "no tracked file")

    def test_a_submodule_fails_as_unreadable(self):
        root = self.repo({"a.md": "x\n"})
        subprocess.run(["git", "-C", str(root), "update-index", "--add", "--cacheinfo", "160000," + "1" * 40 + ",sub"],
                       check=True, env=self.env())
        (root / "sub").mkdir()
        self.fails(self.run_tool("--root", root), "sub: unreadable (not a regular file)")

    def test_a_failing_ls_files_is_refused(self):
        root = self.repo({"a.md": "x\n"})
        (root / ".git" / "index").write_bytes(b"broken")
        self.fails(self.run_tool("--root", root), "not the top of a git work tree", code=2)

    def test_the_pull_request_form_needs_text(self):
        root = self.repo({"a.md": "x\n"})
        self.fails(self.run_tool("--pr-texts", "--root", root), "--pr-texts needs --text", code=2)


class ThisPiece(Base):
    def test_the_tool_and_its_tests_pass_the_check(self):
        specs = [ROOT / "tests" / "mutants" / n for n in ("lint-internal-text.json", "lint-internal-text-trust.json")]
        paths = [TOOL, pathlib.Path(__file__).resolve()] + [p for p in specs if p.exists()]
        self.passes(self.run_tool("--text", *paths))


if __name__ == "__main__":
    unittest.main()
