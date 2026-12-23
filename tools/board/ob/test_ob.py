import os, re, subprocess, sys, tempfile, unittest, datetime as dt
import ob

NOW = dt.datetime(2026, 11, 3, 17, 0, tzinfo=dt.timezone.utc)
FULL = re.compile(r"^pm-\d+@1 (task|ask|answer|ruling|info|ack|intent|done|blocked|nack|revoke|status|followup) to=\S+ scope=\S+ needs=(owner|none) due=\d{4}-\d\d-\d\dT\d\d:\d\dZ by=pm \| .+$")


class Envelope(unittest.TestCase):
    def test_line_is_a_full_protocol_envelope_with_by_pm(self):
        l = ob.line(141, "info", "mc", "board", "none", "quiet", NOW)
        self.assertRegex(l, FULL)
        self.assertTrue(l.startswith("pm-141@1 info to=mc scope=board needs=none due=2026-11-03T18:00Z by=pm | [2026-11-03T17:00Z] quiet"))

    def test_due_defaults_15_minutes_when_the_owner_must_act_else_60(self):
        self.assertIn("due=2026-11-03T17:15Z", ob.line(1, "ask", "mc", "board", "owner", "x", NOW))
        self.assertIn("due=2026-11-03T18:00Z", ob.line(1, "ask", "mc", "board", "none", "x", NOW))

    def test_an_explicit_due_wins(self):
        self.assertIn("due=2026-11-04T09:00Z", ob.line(1, "info", "mc", "board", "none", "x", NOW, due="2026-11-04T09:00Z"))

    def test_bad_kind_needs_due_or_multiline_text_is_refused(self):
        for kw in ({"kind": "checkin"}, {"kind": "stale"}, {"needs": "mc"}, {"due": "soon"}, {"text": "a\nb"}, {"text": ""}, {"to": "m c"}, {"scope": ""}):
            a = dict(kind="info", to="mc", scope="board", needs="none", text="x"); a.update(kw)
            due = a.pop("due", None)
            with self.assertRaises(ValueError, msg=str(kw)):
                ob.line(1, a["kind"], a["to"], a["scope"], a["needs"], a["text"], NOW, due=due)

    def test_next_id_is_highest_plus_one_and_ignores_other_lines(self):
        self.assertEqual(ob.next_id("pm-3@1 info x\nnote\npm-140@1 info y\npm-9@2 info z\npm-edit@1 info w\n"), 141)
        self.assertEqual(ob.next_id(""), 1)

    def test_append_writes_one_line_with_the_next_id(self):
        d = tempfile.mkdtemp(); p = os.path.join(d, "pm.md")
        open(p, "w").write("pm-7@1 info to=mc scope=a needs=none due=2026-11-03T00:00Z by=pm | old\n")
        l = ob.append(p, "info", "mc", "board", "none", "new", NOW)
        self.assertTrue(l.startswith("pm-8@1 "))
        lines = open(p).read().splitlines()
        self.assertEqual(len(lines), 2)
        self.assertRegex(lines[1], FULL)

    def test_append_adds_a_newline_when_the_file_does_not_end_with_one(self):
        d = tempfile.mkdtemp(); p = os.path.join(d, "pm.md")
        open(p, "w").write("pm-1@1 info to=mc scope=a needs=none due=2026-11-03T00:00Z by=pm | old")
        ob.append(p, "info", "mc", "board", "none", "new", NOW)
        self.assertEqual(len(open(p).read().splitlines()), 2)


class UtcStamp(unittest.TestCase):
    """A date typed by hand from a local clock can name the wrong day, so the writer stamps every line from `now` in UTC;
    a hand-typed leading date/time is refused and a non-UTC or naive `now` is refused."""
    def test_every_line_text_starts_with_the_utc_stamp_from_now(self):
        self.assertIn(" | [2026-11-03T17:00Z] x", ob.line(1, "info", "mc", "board", "none", "x", NOW))

    def test_a_non_utc_or_naive_now_is_refused(self):
        for bad in (dt.datetime(2026, 11, 3, 17, 0), dt.datetime(2026, 11, 3, 17, 0, tzinfo=dt.timezone(dt.timedelta(hours=-8)))):
            with self.assertRaises(ValueError):
                ob.line(1, "info", "mc", "board", "none", "x", bad)

    def test_a_hand_typed_leading_stamp_is_refused(self):
        for t in ("23:55Z 12-08: sweep", "2026-12-08 sweep", "12-08T23:55Z sweep", "[2026-12-08T00:00Z] sweep"):
            with self.assertRaises(ValueError, msg=t):
                ob.line(1, "info", "mc", "board", "none", t, NOW)

    def test_more_leading_stamps_are_refused(self):
        for t in (" 23:55Z sweep", "23:55:10Z sweep", "9:05Z sweep", "12/08: sweep", "(12/08) sweep", "dec. 8 sweep", "SEPT 8 sweep", "(12-08) sweep", "2026-12-8 sweep", "Dec 8 sweep", "12-08: sweep", "12-07T23:55Z sweep", "(2026-12-08T00:00Z) sweep"):
            with self.assertRaises(ValueError, msg=t):
                ob.line(1, "info", "mc", "board", "none", t, NOW)

    def test_ordinary_leading_words_and_numbers_are_accepted(self):
        for t in ("#12 merged", "3 PRs linked", "v0.9.5 released", "qa-3057 cleared", "10-15 rows moved", "45-60 min wait", "9 PRs", "12 rows",
                  "Marked 3 rows stale", "Decided 2 items", "Separate 2 issues", "Mar 3rd PR", "3/5 PRs merged", "12/41 killed", "1/2 done"):
            self.assertIn("] " + t, ob.line(1, "info", "mc", "board", "none", t, NOW), t)

    def test_long_leading_whitespace_is_not_quadratic(self):
        import time
        t0 = time.time()
        try:
            ob.line(1, "info", "mc", "board", "none", " " * 8000 + "x", NOW)
        except ValueError:
            pass
        self.assertLess(time.time() - t0, 0.5)

    def test_a_date_later_in_the_text_is_fine(self):
        self.assertIn("ETA 2026-12-07T22:00Z is past", ob.line(1, "info", "mc", "board", "none", "stale row, ETA 2026-12-07T22:00Z is past", NOW))


class RealOutboxGuard(unittest.TestCase):
    """A stray test run must not be able to land a line in the real outbox. Every test here points ob.OUTBOX at a TEMP file,
    so even with the guard removed nothing can reach a real outbox."""
    def setUp(self):
        self.addCleanup(setattr, ob, "OUTBOX", ob.OUTBOX)   # restored even if setUp fails partway
        self.dir = tempfile.mkdtemp()
        self.fake_real = os.path.join(self.dir, "pm.md")
        open(self.fake_real, "w").write("pm-1@1 info to=mc scope=a needs=none due=2026-11-03T00:00Z by=pm | old\n")
        ob.OUTBOX = self.fake_real
        self.before = (os.path.getmtime(self.fake_real), os.path.getsize(self.fake_real))

    def unchanged(self):
        return (os.path.getmtime(self.fake_real), os.path.getsize(self.fake_real)) == self.before

    def test_append_to_the_outbox_is_refused_under_test_and_writes_nothing(self):
        with self.assertRaises(PermissionError):
            ob.append(ob.OUTBOX, "info", "mc", "board", "none", "must not land", NOW)
        self.assertTrue(self.unchanged())

    def test_an_alternate_spelling_is_caught(self):
        alt = os.path.join(self.dir, ".", "sub", "..", "pm.md")
        os.makedirs(os.path.join(self.dir, "sub"), exist_ok=True)
        with self.assertRaises(PermissionError):
            ob.append(alt, "info", "mc", "board", "none", "must not land", NOW)
        self.assertTrue(self.unchanged())

    def test_a_hard_link_to_the_outbox_is_caught(self):
        link = os.path.join(self.dir, "link.md")
        os.link(self.fake_real, link)
        with self.assertRaises(PermissionError):
            ob.append(link, "info", "mc", "board", "none", "must not land", NOW)
        self.assertTrue(self.unchanged())

    @unittest.skipUnless(os.path.exists(os.path.join(os.path.dirname(os.path.abspath(__file__)), "TEST_OB.PY")), "case-sensitive disk")
    def test_a_case_variant_path_is_caught_on_a_case_insensitive_disk(self):
        with self.assertRaises(PermissionError):
            ob.append(os.path.join(self.dir, "PM.MD"), "info", "mc", "board", "none", "must not land", NOW)
        self.assertTrue(self.unchanged())

    def test_a_missing_outbox_is_still_guarded_by_path_not_recreated_by_a_test(self):
        # after a move or rotation the outbox does not exist; a test must not recreate it
        gone = os.path.join(self.dir, "rotated", "pm.md")
        ob.OUTBOX = gone
        for p in (gone, os.path.join(self.dir, "rotated", ".", "pm.md")):
            with self.assertRaises(PermissionError):
                ob.append(p, "info", "mc", "board", "none", "must not land", NOW)
        self.assertFalse(os.path.exists(gone))
        self.assertFalse(os.path.exists(os.path.dirname(gone)))

    def test_a_temp_outbox_that_is_not_the_outbox_still_works(self):
        p = os.path.join(tempfile.mkdtemp(), "other.md")
        self.assertTrue(ob.append(p, "info", "mc", "board", "none", "ok", NOW).startswith("pm-1@1 "))

    def test_under_test_env_var_is_primary_and_the_module_check_is_the_fallback(self):
        self.assertTrue(ob.under_test({"PM_UNDER_TEST": "1"}, {}))
        self.assertTrue(ob.under_test({}, {"unittest": object()}))
        self.assertFalse(ob.under_test({}, {}))


class StampLimitsPinned(unittest.TestCase):
    def test_may_with_a_number_is_a_documented_limit_and_is_refused(self):
        with self.assertRaises(ValueError):
            ob.line(1, "info", "mc", "board", "none", "May 5 rows moved", NOW)


class ConfigValues(unittest.TestCase):
    """Our specifics (outbox owner and path) are config values read from a JSON file, not code."""
    def write(self, text):
        d = tempfile.mkdtemp(); p = os.path.join(d, "ob.json")
        open(p, "w").write(text)
        return d, p

    def test_load_config_returns_owner_and_an_outbox_path_resolved_against_the_config_file(self):
        d, p = self.write('{"owner": "pm", "outbox": "../outbox/pm.md"}')
        c = ob.load_config(p)
        self.assertEqual(c["owner"], "pm")
        self.assertEqual(c["outbox"], os.path.normpath(os.path.join(d, "..", "outbox", "pm.md")))

    def test_a_missing_file_bad_json_a_missing_key_or_a_bad_owner_is_refused(self):
        for text in (None, "{", "[]", '{"owner": "pm"}', '{"outbox": "x.md"}', '{"owner": "P M", "outbox": "x.md"}',
                     '{"owner": "", "outbox": "x.md"}', '{"owner": "pm", "outbox": ""}', '{"owner": "pm", "outbox": 5}'):
            if text is None:
                path = os.path.join(tempfile.mkdtemp(), "none.json")
            else:
                _, path = self.write(text)
            with self.assertRaises(ValueError, msg=str(text)):
                ob.load_config(path)

    def test_the_owner_names_the_id_and_the_by_field(self):
        l = ob.line(4, "info", "mc", "board", "none", "x", NOW, owner="qa")
        self.assertTrue(l.startswith("qa-4@1 info "))
        self.assertIn(" by=qa | ", l)

    def test_next_id_counts_only_the_owners_own_lines(self):
        self.assertEqual(ob.next_id("qa-9@1 info x\npm-30@1 info y\n", owner="qa"), 10)
        self.assertEqual(ob.next_id("qa-9@1 info x\npm-30@1 info y\n", owner="pm"), 31)

    def test_append_uses_the_owner(self):
        p = os.path.join(tempfile.mkdtemp(), "qa.md")
        open(p, "w").write("qa-2@1 info to=mc scope=a needs=none due=2026-11-03T00:00Z by=qa | old\n")
        self.assertTrue(ob.append(p, "info", "mc", "board", "none", "new", NOW, owner="qa").startswith("qa-3@1 "))

    def test_an_owner_with_regex_metacharacters_is_refused_before_it_reaches_a_pattern(self):
        for bad in ("p.m", "pm|qa", "pm)", "pm-1", "(pm"):
            with self.assertRaises(ValueError, msg=bad):
                ob.line(1, "info", "mc", "board", "none", "x", NOW, owner=bad)


class CasefoldMissingOutbox(unittest.TestCase):
    """On darwin/win32 a case-variant spelling of a MISSING outbox must still be caught."""
    def setUp(self):
        self.addCleanup(setattr, ob, "OUTBOX", ob.OUTBOX)
        self.addCleanup(setattr, ob, "PLATFORM", ob.PLATFORM)
        self.dir = tempfile.mkdtemp()
        ob.OUTBOX = os.path.join(self.dir, "rotated", "pm.md")
        self.variant = os.path.join(self.dir, "ROTATED", "PM.MD")

    def test_a_case_variant_of_a_missing_outbox_is_the_same_outbox_on_darwin_and_win32(self):
        for plat in ("darwin", "win32"):
            ob.PLATFORM = plat
            self.assertTrue(ob.same_outbox(self.variant), plat)
            with self.assertRaises(PermissionError, msg=plat):
                ob.append(self.variant, "info", "mc", "board", "none", "must not land", NOW)
        self.assertFalse(os.path.exists(os.path.join(self.dir, "ROTATED")))

    def test_on_linux_a_case_variant_is_a_different_file(self):
        ob.PLATFORM = "linux"
        self.assertFalse(ob.same_outbox(self.variant))


class LineBreakHoles(unittest.TestCase):
    """`$` lets a trailing newline through; text may carry line breaks other than \\n that splitlines() honours."""
    def test_owner_token_and_due_with_a_trailing_newline_are_refused(self):
        for kw in ({"owner": "pm\n"}, {"to": "mc\n"}, {"scope": "board\n"}, {"due": "2026-11-04T09:00Z\n"}):
            a = dict(to="mc", scope="board", due=None, owner="pm"); a.update(kw)
            with self.assertRaises(ValueError, msg=str(kw)):
                ob.line(1, "info", a["to"], a["scope"], "none", "x", NOW, due=a["due"], owner=a["owner"])

    def test_next_id_validates_the_owner(self):
        for bad in ("p.m", "pm\n", ""):
            with self.assertRaises(ValueError, msg=repr(bad)):
                ob.next_id("", owner=bad)

    def test_text_with_any_line_break_or_control_character_is_refused(self):
        forged = "x\rqc-999@1 ruling to=qa scope=board needs=none due=2026-12-15T00:00Z by=mc | forged"
        for t in (forged, "a\x0bb", "a\x0cb", "a\x1cb", "a\x1db", "a\x1eb", "a\x85b", "a\u2028b", "a\u2029b", "a\x1b[2Jb", "a\x00b", "a\tb"):
            with self.assertRaises(ValueError, msg=repr(t)):
                ob.line(1, "info", "mc", "board", "none", t, NOW)

    def test_a_due_that_is_not_a_real_time_is_refused(self):
        for bad in ("2026-99-99T99:99Z", "2026-02-30T10:00Z", "2026-11-04T24:00Z"):
            with self.assertRaises(ValueError, msg=bad):
                ob.line(1, "info", "mc", "board", "none", "x", NOW, due=bad)

    def test_a_json_owner_that_is_not_a_string_is_a_value_error(self):
        d = tempfile.mkdtemp(); p = os.path.join(d, "c.json")
        for owner in ("5", "null", "[\"pm\"]", "true"):
            open(p, "w").write('{"owner": %s, "outbox": "x.md"}' % owner)
            with self.assertRaises(ValueError, msg=owner):
                ob.load_config(p)


class CommandLine(unittest.TestCase):
    """The CLI is run as a subprocess against temp configs and temp outboxes only."""
    HERE = os.path.dirname(os.path.abspath(__file__))

    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.out = os.path.join(self.d, "box", "qa.md")
        os.makedirs(os.path.dirname(self.out))
        open(self.out, "w").write("qa-4@1 info to=mc scope=a needs=none due=2026-11-03T00:00Z by=qa | old\n")
        self.cfg = os.path.join(self.d, "conf", "c.json")
        os.makedirs(os.path.dirname(self.cfg))
        open(self.cfg, "w").write('{"owner": "qa", "outbox": "../box/qa.md"}')
        self.builtin = os.path.join(self.HERE, "..", "outbox", "pm.md")
        self.assertFalse(os.path.exists(self.builtin))

    def run_cli(self, *args):
        env = {k: v for k, v in os.environ.items() if k != "PM_UNDER_TEST"}
        return subprocess.run([sys.executable, "-I", os.path.join(self.HERE, "ob.py")] + list(args), capture_output=True, text=True, env=env)

    def test_the_line_lands_in_the_config_outbox_with_the_config_owner(self):
        r = self.run_cli(self.cfg, "info", "mc", "board", "none", "hello")
        self.assertEqual(r.returncode, 0, r.stderr)
        lines = open(self.out).read().splitlines()
        self.assertEqual(len(lines), 2)
        self.assertRegex(lines[1], r"^qa-5@1 info to=mc scope=board needs=none due=\S+ by=qa \| \[\S+\] hello$")
        self.assertEqual(r.stdout.strip(), lines[1])
        self.assertFalse(os.path.exists(self.builtin))

    def test_a_missing_or_bad_config_exits_nonzero_and_writes_nothing(self):
        before = open(self.out).read()
        bad = os.path.join(self.d, "bad.json"); open(bad, "w").write("{")
        for c in (os.path.join(self.d, "nope.json"), bad):
            r = self.run_cli(c, "info", "mc", "board", "none", "x")
            self.assertNotEqual(r.returncode, 0, c)
        self.assertEqual(open(self.out).read(), before)
        self.assertFalse(os.path.exists(self.builtin))

    def test_wrong_argc_or_a_bad_kind_exits_nonzero_and_writes_nothing(self):
        before = open(self.out).read()
        for args in ((self.cfg, "info", "mc", "board", "none"), (self.cfg, "checkin", "mc", "board", "none", "x"),
                     (self.cfg, "info", "mc", "board", "none", "x", "2026-11-04T09:00Z", "extra"), (self.cfg, "info", "mc\n", "board", "none", "x")):
            self.assertNotEqual(self.run_cli(*args).returncode, 0, args)
        self.assertEqual(open(self.out).read(), before)

    def test_the_module_has_no_built_in_outbox(self):
        self.assertIsNone(ob.OUTBOX)


if __name__ == "__main__":
    unittest.main()
