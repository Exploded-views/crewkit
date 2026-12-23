"""Tests for tools/lint-slips.py: every slip-log entry names its mechanism and its test.

Every entry here is made up, about made-up things."""
import contextlib
import importlib.util
import io
import json
import os
import pathlib
import random
import re
import shlex
import stat
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "tools" / "lint-slips.py"

TODAY = "2026-03-15"
SINCE = "2026-02-01"
NAMED = "Mechanism: `zz-gate`. Test: tests/test_zz.py."
NONE_YET = "none yet (follow-up: fu-12, look again: {})"


def load():
    spec = importlib.util.spec_from_file_location("lint_slips", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def call(args):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        rc = load().main(args)
    return rc, out.getvalue(), err.getvalue()


def one(day="2026-03-01", rest=NAMED):
    """A one-line entry."""
    return f"- {day}: the kettle boiled dry. {rest}\n"


def head(day="2026-03-01", mechanism="`zz-gate`", test="tests/test_zz.py"):
    """A heading entry."""
    return (f"## {day}: the kettle boiled dry\n\n- **What happened:** it did.\n"
            f"- **Mechanism:** {mechanism}\n- **Test:** {test}\n"
            "- **Was there an earlier mechanism?** No.\n\n")


class Base(unittest.TestCase):
    def files(self, log, ratchet=None, since=SINCE, n=0):
        d = pathlib.Path(tempfile.mkdtemp())
        path, rat = d / "slips.md", d / "ratchet.json"
        path.write_bytes(log if isinstance(log, bytes) else log.encode())
        if ratchet is None:
            ratchet = json.dumps({"since": since, "incomplete": n}) + "\n"
        rat.write_bytes(ratchet if isinstance(ratchet, bytes) else ratchet.encode())
        return path, rat

    def run_on(self, log, *extra, today=TODAY, **kw):
        path, rat = self.files(log, **kw)
        return call([str(path), "--ratchet", str(rat), "--today", today, *extra])

    def clean(self, log, **kw):
        rc, out, err = self.run_on(log, **kw)
        self.assertEqual((rc, err), (0, ""), out)
        self.assertEqual(out.count("\n"), 1, out)
        return out

    def finds(self, log, *needles, **kw):
        rc, out, err = self.run_on(log, **kw)
        self.assertEqual((rc, err), (1, ""), out)
        for needle in needles:
            self.assertIn(needle, out)
        return out

    def cannot_judge(self, log, **kw):
        rc, out, err = self.run_on(log, **kw)
        self.assertEqual((rc, out), (2, ""))
        self.assertTrue(err.startswith("lint-slips: "), err)


class Entries(Base):
    def test_both_shapes_pass(self):
        out = self.clean("# Slip log\n\nIntroduction, Mechanism: none.\n\n" + head() + one())
        self.assertIn("2 entries", out)

    def test_a_finding_has_its_line_and_date(self):
        out = self.finds("# Log\n\n" + one(rest="Test: a.py"), "line 3: 2026-03-01: no Mechanism field")
        self.assertEqual(out.count("\n"), 1, out)

    def test_bold_bullet_dates_and_star_bullets_start_entries(self):
        for line in ("- **2026-03-01**: x. " + NAMED, "* 2026-03-01: x. " + NAMED,
                     "- **2026-03-01: x.** " + NAMED):
            with self.subTest(line=line):
                self.assertIn("1 entr", self.clean(line + "\n"))

    def test_a_dated_bullet_after_a_heading_entry_is_a_new_entry(self):
        self.finds(head() + "- 2026-03-02: no fields here.\n", "2026-03-02: no Mechanism field")

    def test_an_undated_bullet_under_a_heading_entry_belongs_to_it(self):
        self.assertIn("1 entr", self.clean(head() + "- a later remark.\n"))

    def test_an_undated_bullet_after_a_one_line_entry_is_its_own_entry(self):
        out = self.finds(one() + "- the lid fell off. " + NAMED + "\n", "line 2: undated: undated entry",
                         "ratchet:")
        self.assertIn("1 incomplete", out)

    def test_an_undated_bullet_before_any_entry_is_an_entry(self):
        self.finds("- the lid fell off. " + NAMED + "\n" + one(), "ratchet:", "lines 1")

    def test_an_indented_bullet_is_not_an_entry(self):
        self.assertIn("1 entr", self.clean(one() + "  - on 2026-03-02: a detail\n  - another\n"))

    def test_an_undated_heading_is_an_entry_and_is_not_folded_up(self):
        for title in ("## The lid fell off", "## 2026-02-30: no such day", "## on 2026-03-01"):
            with self.subTest(title=title):
                out = self.finds(head() + title + "\n\n" + NAMED + "\n", "ratchet:")
                self.assertIn("1 incomplete", out)

    def test_a_bullet_with_a_date_that_does_not_exist_is_undated(self):
        out = self.finds(head() + "- 2026-02-30: no such day. " + NAMED + "\n", "ratchet:")
        self.assertIn("1 incomplete", out)

    def test_undated_entries_within_the_ratchet_pass(self):
        out = self.clean("## The lid fell off\n\n" + NAMED + "\n\n" + head(), n=1)
        self.assertIn("1 grandfathered", out)

    def test_the_clean_line_counts(self):
        out = self.clean(one("2026-03-01") + one("2026-02-01") + one("2026-01-31", "nothing"), n=1)
        self.assertIn("3 entries", out)
        self.assertIn(f"2 dated on or after {SINCE}", out)
        self.assertIn("1 grandfathered", out)

    def test_crlf_and_a_byte_order_mark_are_read(self):
        self.assertIn("2 entries", self.clean(b"\xef\xbb\xbf" + (one() + one()).replace("\n", "\r\n").encode()))


class HiddenText(Base):
    def test_a_commented_entry_is_not_read(self):
        log = one() + "<!-- newest first:\n\n## YYYY-MM-DD: title\n- 2026-03-02: x\n-->\n"
        out = self.finds(log, "line 5: 2026-03-02: a dated line inside a comment or code fence")
        self.assertEqual(out.count("\n"), 1, out)

    def test_a_commented_field_does_not_count(self):
        self.finds(one(rest="<!-- Mechanism: a.py --> Test: b.py"), "no Mechanism field")

    def test_text_around_a_comment_on_one_line_is_read(self):
        self.clean(one(rest="<!-- a --> Mechanism: a.py <!-- b --> Test: b.py"))

    def test_a_fenced_entry_is_not_read_and_a_fenced_field_does_not_count(self):
        for fence in ("```", "~~~~", "  ```markdown"):
            with self.subTest(fence=fence):
                close = fence.strip().rstrip("markdown")
                log = one(rest="Test: b.py") + f"{fence}\n- 2026-03-02: x\nMechanism: a.py\n{close}\n"
                out = self.finds(log, "no Mechanism field", "2026-03-02: a dated line inside a comment or code fence")
                self.assertEqual(out.count("\n"), 2, out)

    def test_a_shorter_or_other_marker_does_not_close_a_fence(self):
        log = one() + "````\n```\n~~~~\n- 2026-03-02: x\n````\n"
        out = self.finds(log, "line 5: 2026-03-02: a dated line inside a comment or code fence")
        self.assertEqual(out.count("\n"), 1, out)

    def test_a_comment_opener_in_a_code_span_or_a_fence_hides_nothing(self):
        log = one(rest="Mechanism: refuses `<!--`. Test: a.py") + "```\n<!--\n```\n" + one("2026-03-02", "x")
        self.finds(log, "2026-03-02: no Mechanism field")

    def test_an_open_comment_or_fence_cannot_be_judged(self):
        for tail in ("<!-- open\n", "```\n" + one()):
            with self.subTest(tail=tail):
                self.cannot_judge(one() + tail)

    def test_an_open_comment_before_a_dated_entry_never_hides_it(self):
        self.cannot_judge(one() + "<!-- open\n" + one("2026-03-02", "x"))


class Fields(Base):
    def test_labels(self):
        for rest in ("Mechanisms: a.py Tests: b.py", "**Mechanism:** a.py **Test:** b.py",
                     "**Mechanism**: a.py **Tests**: b.py"):
            with self.subTest(rest=rest):
                self.clean(one(rest=rest))

    def test_what_is_not_a_label(self):
        for rest in ("mechanism: a.py Test: b.py", "SubMechanism: a.py Test: b.py",
                     "Was there an earlier mechanism? a.py Test: b.py", "the `Mechanism:` of a.py Test: b.py"):
            with self.subTest(rest=rest):
                self.finds(one(rest=rest), "no Mechanism field")

    def test_a_missing_test_field(self):
        self.finds(one(rest="Mechanism: a.py. Testing: b.py"), "no Test field")

    def test_a_value_stops_at_the_next_label(self):
        self.finds(one(rest="Mechanism: Test: b.py"), "Mechanism names nothing")
        self.finds(one(rest="Test: Mechanism: a.py"), "Test names nothing")

    def test_a_value_stops_at_the_next_labelled_bullet(self):
        for bullet in ("- **Root cause:** x.py", "- **Was there an earlier mechanism?** x.py",
                       "- **Note**: x.py", "- Root cause: x.py"):
            with self.subTest(bullet=bullet):
                log = f"## 2026-03-01: x\n\n- **Test:** b.py\n- **Mechanism:**\n{bullet}\n"
                self.finds(log, "Mechanism names nothing")

    def test_a_labelled_bullet_alone_ends_a_field(self):
        # A label in a paragraph, or a bullet deeper than the label's item: no list item's end cuts the field.
        self.finds("## 2026-03-01: x\n\nTest: b.py\n\nMechanism:\n- **hook.py:** it was skipped\n",
                   "Mechanism names nothing")
        self.clean("## 2026-03-01: x\n\n- **Mechanism:** a.py\n- **Test:** b.py\n  - **Next step:** none yet\n")

    def test_a_value_runs_over_lines_and_plain_bullets(self):
        for more in ("  a.py,\n  in the hook\n","  - a.py\n", "\n  - **`a.py`** does it\n"):
            with self.subTest(more=more):
                self.clean("## 2026-03-01: x\n\n- **Test:** b.py\n- **Mechanism:**\n" + more)

    def test_names_that_count(self):
        for value in ("tools/x.py", "x.sh:12", "gate.bats,", "ci.yml.", "pyproject.toml", "f.json", "#12, see",
                      "widget#7", "`pre-push`", "`abc`", "`x1y`"):
            with self.subTest(value=value):
                self.clean(one(rest=f"Mechanism: {value} Test: b.py"))
                self.clean(one(rest=f"Mechanism: a.py Test: {value}"))

    def test_values_that_name_nothing(self):
        for value in ("", "a careful reader", "n/a", "and/or", "e.g. a hook", "v0.1.8", "the .sh files",
                      "`ab`", "`123`", "`none`", "`N/A`", "`TBD`", "`todo`", "`Unknown`", "# 12", "&#39;",
                      "x.python"):
            with self.subTest(value=value):
                self.finds(one(rest=f"Mechanism: {value} Test: b.py"), "Mechanism names nothing")
                self.finds(one(rest=f"Mechanism: a.py Test: {value}"), "Test names nothing")

    def test_documents_do_not_count(self):
        for value in ("docs/slips.md", "`README.md`", "notes.TXT", "a.rst", "`b.adoc`", "docs/a.md#12",
                      "`grep x notes.md`", "`.md`", "a.py.md"):
            with self.subTest(value=value):
                out = self.finds(one(rest=f"Mechanism: {value} Test: b.py"),
                                 "Mechanism names only a document (a note is not a mechanism)")
                self.assertIn("none yet (follow-up:", out)
                self.finds(one(rest=f"Mechanism: a.py Test: {value}"), "Test names only a document", "none yet")

    def test_a_document_beside_a_real_name_passes(self):
        self.clean(one(rest="Mechanism: a.py and notes.md Test: `zz-check`, `notes.md`"))

    def test_mechanism_to_build(self):
        for label in ("Mechanism to build:", "**Mechanism to build:**"):
            with self.subTest(label=label):
                out = self.finds(one(rest=f"{label} a.py Test: b.py"), "'Mechanism to build:' is not a mechanism",
                                 "none yet (follow-up:")
                self.assertNotIn("no Mechanism field", out)

    def test_mechanism_to_build_beside_a_mechanism_passes(self):
        self.clean(one(rest="Mechanism: a.py Mechanism to build: more. Test: b.py"))


class NoneYet(Base):
    def entry(self, value, day="2026-03-01"):
        return one(day, f"Mechanism: {value}")

    def test_the_form_passes_without_a_test(self):
        for value in (NONE_YET.format("2026-03-20"), "None Yet (follow-up: #12, look again: 2026-03-20).",
                      "none yet (follow-up: widget#7, look again: 2026-03-20) a.md",
                      "none yet (follow-up: ab-longer-name,\n  look again: 2026-03-20)"):
            with self.subTest(value=value):
                self.clean(self.entry(value))

    def test_look_again_today_passes_and_yesterday_does_not(self):
        self.clean(self.entry(NONE_YET.format("2026-03-15")))
        self.finds(self.entry(NONE_YET.format("2026-03-14")), "look-again date is past")

    def test_look_again_is_at_most_30_days_after_the_entry(self):
        self.clean(self.entry(NONE_YET.format("2026-03-31")))
        self.finds(self.entry(NONE_YET.format("2026-04-01")), "more than 30 days after")

    def test_malformed_forms(self):
        for value in ("none yet", "none yet, soon", "none yet (look again: 2026-03-20)",
                      "none yet (follow-up: fu-12)"):
            with self.subTest(value=value):
                self.finds(self.entry(value), "'none yet' must read")

    def test_a_malformed_id(self):
        for ident in ("", "soon", "12", "#", "2026-03-20", "fu-"):
            with self.subTest(ident=ident):
                self.finds(self.entry(f"none yet (follow-up: {ident}, look again: 2026-03-20)"),
                           "follow-up id is missing or malformed")

    def test_a_malformed_date(self):
        for day in ("", "soon", "2026-02-30", "20260320", "2026-3-20"):
            with self.subTest(day=day):
                self.finds(self.entry(NONE_YET.format(day)), "look-again date is missing or malformed")

    def test_it_wins_over_other_names(self):
        log = one(rest="Mechanism: none yet, but see a.py Test: b.py")
        self.finds(log, "'none yet' must read")
        self.finds(one(rest="Mechanism: a.py Mechanisms: none yet Test: b.py"), "'none yet' must read")

    def test_an_undated_entry_is_incomplete_all_the_same(self):
        self.finds("## x\n\nMechanism: " + NONE_YET.format("2026-03-20") + "\n", "undated entry", "ratchet:")


class Dates(Base):
    def test_since_is_the_first_day_never_grandfathered(self):
        self.finds(one(SINCE, "x"), f"{SINCE}: no Mechanism field", n=5)
        self.clean(one("2026-01-31", "x"), n=1)

    def test_an_incomplete_entry_from_since_is_not_counted_too(self):
        out = self.finds(one(SINCE, "x"))
        self.assertNotIn("ratchet:", out)

    def test_tomorrow_passes_and_the_day_after_does_not(self):
        self.clean(one("2026-03-16"))
        self.finds(one("2026-03-17"), "2026-03-17: dated in the future")

    def test_today_defaults_to_the_clock(self):
        path, rat = self.files(one("2000-01-02"), since="2000-01-01")
        self.assertEqual(call([str(path), "--ratchet", str(rat)])[0], 0)
        path, rat = self.files(one("9999-01-01"), since="2000-01-01")
        rc, out, _ = call([str(path), "--ratchet", str(rat)])
        self.assertEqual(rc, 1)
        self.assertIn("dated in the future", out)


class Ratchet(Base):
    OLD = one("2026-01-05", "x")

    def lowered(self, log, n, *extra):
        path, rat = self.files(log, n=n)
        before = rat.read_bytes()
        rc, out, err = call([str(path), "--ratchet", str(rat), "--today", TODAY, *extra])
        self.assertEqual(err, "")
        return rc, out, before, rat.read_bytes()

    def test_at_n(self):
        self.clean(self.OLD * 2, n=2)
        rc, _, before, after = self.lowered(self.OLD * 2, 2, "--lower")
        self.assertEqual((rc, after), (0, before))

    def test_above_n(self):
        for extra in ((), ("--lower",)):
            with self.subTest(extra=extra):
                rc, out, before, after = self.lowered(self.OLD * 3, 2, *extra)
                self.assertEqual((rc, after), (1, before))
                self.assertIn("ratchet: 3 incomplete", out)
                self.assertIn("allows 2", out)
                self.assertIn("lines 1, 2, 3", out)

    def test_above_n_names_the_last_10(self):
        out = self.finds(self.OLD * 12, "ratchet: 12 incomplete", "lines 3, 4, 5, 6, 7, 8, 9, 10, 11, 12")
        self.assertNotIn("lines 1,", out)
        self.assertNotIn("2, 3,", out)

    def test_above_n_says_why_for_the_last_10_counted_entries(self):
        out = self.finds(self.OLD * 12, "ratchet: 12 incomplete", n=2)
        listed = [line for line in out.splitlines() if line.startswith("line ")]
        self.assertEqual([line.split(":")[0] for line in listed], [f"line {i}" for i in range(3, 13)])
        for line in listed:
            self.assertIn(": 2026-01-05: no Mechanism field; no Test field", line)

    def test_at_n_no_counted_entry_is_listed(self):
        self.assertNotIn("line ", self.clean(self.OLD * 12, n=12))

    def test_below_n_the_only_finding_is_the_lower_one(self):
        out = self.finds(self.OLD * 2, "--lower", n=3)
        self.assertEqual(out.count("\n"), 1, out)
        self.assertTrue(out.startswith("ratchet: 2 incomplete"), out)

    def test_below_n_is_a_finding_and_writes_nothing(self):
        rc, out, before, after = self.lowered(self.OLD, 3)
        self.assertEqual((rc, after), (1, before))
        self.assertIn("ratchet: 1 incomplete", out)
        self.assertIn("--lower", out)

    def test_below_n_gives_a_command_to_paste(self):
        d = pathlib.Path(tempfile.mkdtemp()) / "a dir's $HOME"
        d.mkdir()
        log, rat = d / "my log.md", d / "the ratchet.json"
        log.write_text(self.OLD)
        rat.write_text(json.dumps({"since": SINCE, "incomplete": 3}))
        _, out, _ = call([str(log), "--ratchet", str(rat), "--today", TODAY])
        words = shlex.split(out[out.index("python3 "):].strip())
        self.assertEqual(words, ["python3", str(SCRIPT), str(log), "--ratchet", str(rat), "--lower"])
        self.assertEqual(call(words[2:] + ["--today", TODAY])[0], 0)
        self.assertEqual(json.loads(rat.read_text()), {"since": SINCE, "incomplete": 1})

    def test_lower_writes_the_count(self):
        path, rat = self.files(self.OLD + one(), n=4)
        os.chmod(rat, 0o640)
        rc, out, err = call([str(path), "--ratchet", str(rat), "--today", TODAY, "--lower"])
        self.assertEqual((rc, err, out.count("\n")), (0, "", 1), out)
        self.assertEqual(rat.read_bytes(), b'{"since": "2026-02-01", "incomplete": 1}\n')
        self.assertEqual(stat.S_IMODE(rat.stat().st_mode), 0o640)
        self.assertEqual(sorted(p.name for p in path.parent.iterdir()), ["ratchet.json", "slips.md"])

    def test_lower_to_zero(self):
        rc, _, _, after = self.lowered(one(), 2, "--lower")
        self.assertEqual((rc, after), (0, b'{"since": "2026-02-01", "incomplete": 0}\n'))

    def test_lower_writes_nothing_beside_another_finding(self):
        for log in (self.OLD + one(SINCE, "x"), self.OLD + one("2026-03-17")):
            with self.subTest(log=log):
                rc, out, before, after = self.lowered(log, 3, "--lower")
                self.assertEqual((rc, after), (1, before))
                self.assertIn("ratchet: ", out)

    def test_lower_at_n_beside_another_finding(self):
        rc, _, before, after = self.lowered(self.OLD + one(SINCE, "x"), 1, "--lower")
        self.assertEqual((rc, after), (1, before))


class CannotJudge(Base):
    def test_usage(self):
        path, rat = self.files(one())
        log, r = str(path), str(rat)
        for args in ([], [log], ["--ratchet", r], [log, "--ratchet"], [log, log, "--ratchet", r],
                     [log, "--ratchet", r, "--raise"], [log, "--ratchet", r, "--today"],
                     [log, "--ratchet", r, "--ratchet", r]):
            with self.subTest(args=args):
                rc, out, err = call(args)
                self.assertEqual((rc, out), (2, ""))
                self.assertIn("usage:", err)

    def test_a_bad_today(self):
        for day in ("soon", "2026-02-30", "20260301", "2026-3-1", ""):
            with self.subTest(day=day):
                self.cannot_judge(one(), today=day)

    def test_a_log_that_cannot_be_read(self):
        path, rat = self.files(one())
        for log in (path.parent / "gone.md", path.parent):
            with self.subTest(log=log.name):
                rc, out, err = call([str(log), "--ratchet", str(rat), "--today", TODAY])
                self.assertEqual((rc, out), (2, ""))
                self.assertIn("lint-slips: ", err)

    def test_a_log_that_is_not_utf_8(self):
        self.cannot_judge(one().encode() + b"\xff\n")

    def test_no_entries(self):
        for log in ("", "# Slip log\n\nNothing yet.\n", "<!--\nnothing yet\n-->\n"):
            with self.subTest(log=log):
                self.cannot_judge(log)

    def test_a_missing_ratchet(self):
        path, _ = self.files(one())
        rc, out, err = call([str(path), "--ratchet", str(path.parent / "gone.json"), "--today", TODAY])
        self.assertEqual((rc, out), (2, ""))
        self.assertIn("lint-slips: ", err)

    def test_a_malformed_ratchet(self):
        s = '"since": "2026-02-01"'
        for text in ("", "{", "[1]", "null", "{" + s + "}", '{"incomplete": 0}',
                     "{" + s + ', "incomplete": 0, "x": 1}', "{" + s + ', "incomplete": -1}',
                     "{" + s + ', "incomplete": true}', "{" + s + ', "incomplete": false}',
                     "{" + s + ', "incomplete": 1.0}', "{" + s + ', "incomplete": "1"}',
                     "{" + s + ', "incomplete": 9, "incomplete": 0}',
                     '{"since": "20260201", "incomplete": 0}', '{"since": "2026-02-30", "incomplete": 0}',
                     '{"since": 2026, "incomplete": 0}', '{"since": "2026-03-16", "incomplete": 0}',
                     b'\xff{}'):
            with self.subTest(text=text):
                self.cannot_judge(one(), ratchet=text)

    def test_since_today_is_accepted(self):
        self.clean(one(TODAY), since=TODAY)


class NearMisses(Base):
    def test_a_fence_marker_inside_a_comment_opens_no_fence(self):
        self.finds(one() + "<!--\n```\n-->\n" + one("2026-03-02", "x"), "2026-03-02: no Mechanism field")

    def test_after_a_dated_bullet_a_heading_no_longer_takes_undated_bullets(self):
        out = self.finds(head() + one("2026-03-02") + "- the lid fell off.\n", "ratchet:")
        self.assertIn("1 incomplete", out)

    def test_none_yet_in_bold_is_the_form(self):
        self.clean(one(rest="Mechanism: **none yet (follow-up: fu-12, look again: 2026-03-20)**"))


class Misshaped(Base):
    """A line that starts with a date and is no entry start is an entry of its own, never text."""
    WHY = "a line that starts with a date must be an entry"
    SHAPES = ("### 2026-03-02: x", "# 2026-03-02", "##2026-03-02", "+ 2026-03-02: x", "2026-03-02: x",
              "  - 2026-03-02: x", "\t* 2026-03-02", "   2026-03-02", "-2026-03-02", "> 2026-03-02", "1. 2026-03-02",
              "12) 2026-03-02", "(1) 2026-03-02", "**2026-03-02**: x", "__2026-03-02__", "[2026-03-02] x",
              "  - [x] 2026-03-02", "`2026-03-02` x", "| 2026-03-02 |")

    def one_finding(self, log, start, **kw):
        out = self.finds(log, start + self.WHY, **kw)
        self.assertEqual(out.count("\n"), 1, out)
        return out

    def test_each_shape_is_one_finding_on_its_own_line(self):
        for shape in self.SHAPES:
            with self.subTest(shape=shape):
                self.one_finding(one() + shape + "\n", "line 2: 2026-03-02: ")

    def test_the_reason_says_what_to_do(self):
        self.finds(one() + "+ 2026-03-02\n", "'- <date>' or '## <date>' at the left margin",
                   "move the date off the start of the line")

    def test_a_date_anywhere_else_in_a_line_is_text(self):
        for line in ("on 2026-03-02", "  see 2026-03-02", "- a note from 2026-03-02", "v2026-03-02",
                     "x 2026-03-02", "+ then 2026-03-02", "### On 2026-03-02", "1. on 2026-03-02",
                     "- **Test:** b.py 2026-03-02", "2026-03 report", "20260302", "2026-03-021", "12 2026-03-02"):
            with self.subTest(line=line):
                self.assertIn("1 entr", self.clean(head() + line + "\n"))

    def test_a_star_bullet_at_the_margin_is_still_a_good_entry(self):
        self.assertIn("2 entries", self.clean(one() + "* 2026-03-02: x. " + NAMED + "\n"))

    def test_the_entry_above_keeps_the_line(self):
        log = "## 2026-03-01: x\n\n- **Test:** b.py\n+ 2026-03-02 Mechanism: a.py\n"
        self.one_finding(log, "line 4: 2026-03-02: ")

    def test_a_heading_entry_goes_on_after_the_line(self):
        self.one_finding(head() + "+ 2026-03-02\n- a later remark.\n", "line 8: 2026-03-02: ")

    def test_a_wrapped_look_again_date_is_one_finding(self):
        for second in ("2026-03-20)", "  2026-03-20)", "2026-03-15)"):
            with self.subTest(second=second):
                log = one(rest="Mechanism: none yet (follow-up: fu-12, look again:\n" + second)
                out = self.one_finding(log, f"line 2: {second.strip()[:10]}: ")
                self.assertNotIn("none yet", out)
                self.assertNotIn("future", out)

    def test_since_is_the_first_day_and_older_lines_are_counted(self):
        self.finds(one() + "+ 2026-02-01\n", "line 2: 2026-02-01: " + self.WHY, n=5)
        self.assertIn("1 grandfathered", self.clean(one() + "+ 2026-01-31\n", n=1))
        self.finds(one() + "+ 2026-01-31\n", "ratchet: 1 incomplete", "(lines 2)",
                   "line 2: 2026-01-31: " + self.WHY)

    def test_a_date_that_does_not_exist_is_undated_and_counted(self):
        self.assertIn("1 grandfathered", self.clean(one() + "### 2026-02-30\n", n=1))
        self.finds(one() + "### 2026-02-30\n", "ratchet: 1 incomplete", "line 2: undated: " + self.WHY)

    def test_far_in_the_future_it_is_still_one_finding(self):
        self.one_finding(one("2026-03-01", "x") + "+ 9999-01-01 x\n", "line 2: 9999-01-01: ", since=TODAY, n=1)

    def test_before_the_first_entry(self):
        for line in ("2026-03-02: x", "# 2026-03-02"):
            with self.subTest(line=line):
                self.one_finding(line + "\n\n" + one(), "line 1: 2026-03-02: ")

    def test_a_log_of_such_lines_only_is_a_finding_not_an_empty_log(self):
        self.one_finding("# Slip log\n\n### 2026-03-02: x\n", "line 3: 2026-03-02: ")

    def test_in_a_fence_or_a_comment_it_is_reported(self):
        out = self.finds(one() + "```\n2026-03-02\n```\n<!--\n+ 2026-03-02\n-->\n",
                         "line 3: 2026-03-02: a dated line inside", "line 6: 2026-03-02: a dated line inside")
        self.assertEqual(out.count("\n"), 2, out)
        self.assertNotIn(self.WHY, out)

    def test_a_bracketed_bullet_after_a_one_line_entry_is_an_undated_entry(self):
        out = self.finds(one() + "- [2026-03-02] x\n", "line 2: undated: undated entry")
        self.assertNotIn(self.WHY, out)

    def test_a_bracketed_bullet_under_a_heading_entry_is_misshaped(self):
        self.one_finding(head() + "- [2026-03-02] x\n", "line 8: 2026-03-02: ")

    def test_counted_lines_are_listed_in_file_order(self):
        old = one("2026-01-05", "x")
        out = self.finds(old + "+ 2026-01-06\n" + old, "(lines 1, 2, 3)")
        self.assertEqual([line.split(":")[0] for line in out.splitlines()[1:]], ["line 1", "line 2", "line 3"])

    def test_its_words_are_not_printed(self):
        rc, out, err = self.run_on(one() + "+ 2026-03-02 qzmarkqz\n### 2026-02-30 qzmarkqz\n")
        self.assertEqual(rc, 1)
        self.assertNotIn("qzmarkqz", out + err)


class HiddenDates(Base):
    """A dated line in a comment or a fence is never silent: it is an incomplete entry of its own."""
    WHY = "a dated line inside a comment or code fence is not read as an entry"

    def one_finding(self, log, start, **kw):
        out = self.finds(log, start + self.WHY, **kw)
        self.assertEqual(out.count("\n"), 1, out)
        return out

    def test_each_way_of_hiding_a_line(self):
        for hidden, line in (("<!--\n- 2026-03-02: x\n-->", 3), ("```\n## 2026-03-02\n```", 3),
                             ("~~~\n  2026-03-02\n~~~", 3), ("<!-->\n- 2026-03-02: x\n-->", 3),
                             ("\\<!--\n- 2026-03-02\n-->", 3), ("a `<!--\n- 2026-03-02\n` -->", 3),
                             ("an inline <!--\n\n- 2026-03-02\n-->", 4), ("<!-- 2026-03-02 -->", 2),
                             ("```2026-03-02\n```", 2), ("<!--\n2026-03-02 -->", 3),
                             ("    ```\n- 2026-03-02: x\n    ```", 3), ("- ```\n- 2026-03-02: x\n  ```", 3)):
            with self.subTest(hidden=hidden):
                self.one_finding(one() + hidden + "\n", f"line {line}: 2026-03-02: ")

    def test_hidden_text_without_a_leading_date_stays_unread(self):
        for hidden in ("<!-- on 2026-03-02 -->", "```\nran 2026-03-02\n```", "<!--\n- YYYY-MM-DD: x\n-->",
                       "- ```\n  code\n  ```", "text <!-- 2026-03-02 -->"):
            with self.subTest(hidden=hidden):
                self.assertIn("1 entr", self.clean(head() + hidden + "\n"))

    def test_a_fence_opens_after_a_list_marker(self):
        for marker in ("-", "*", "+", "1."):
            with self.subTest(marker=marker):
                block = f"{marker} ```\n  code\n  ```\n"
                self.finds(head() + block + one("2026-03-02", "x") + block, "2026-03-02: no Mechanism field")

    def test_it_follows_the_ratchet(self):
        log = one() + "<!--\n- 2026-01-05\n-->\n"
        self.assertIn("1 grandfathered", self.clean(log, n=1))
        self.finds(log, "ratchet: 1 incomplete", "line 3: 2026-01-05: " + self.WHY)
        self.finds(one() + "<!--\n- 2026-02-30\n-->\n", "line 3: undated: " + self.WHY)

    def test_far_in_the_future_it_is_one_finding(self):
        self.one_finding(one("2026-03-01", "x") + "<!-- 9999-01-01 -->\n", "line 2: 9999-01-01: ",
                         since=TODAY, n=1)

    def test_a_log_of_hidden_dates_only_is_a_finding_not_an_empty_log(self):
        self.one_finding("<!--\n" + one() + "-->\n", "line 2: 2026-03-01: ")

    def test_its_words_are_not_printed(self):
        rc, out, err = self.run_on(one() + "<!--\n- 2026-03-02 qzmarkqz\n-->\n")
        self.assertEqual(rc, 1)
        self.assertNotIn("qzmarkqz", out + err)


class LineEnds(Base):
    def test_every_kind_of_line_break_ends_a_line(self):
        for brk in ("\r", "\x85", "\u2028", "\u2029", "\x0c", "\x0b"):
            with self.subTest(brk=repr(brk)):
                self.finds(one().rstrip("\n") + brk + one("2026-03-02", "x"), "2026-03-02: no Mechanism field")

    def test_a_no_break_space_ends_no_line(self):
        self.assertIn("1 entr", self.clean(one(rest=NAMED + "\u00a0- 2026-03-02")))

    def test_invisible_characters_are_deleted(self):
        for line in ("\u200b- 2026-03-02: x", "- 2026\u00ad-03-02: x", "-\u2060 2026-03-02: x"):
            with self.subTest(line=repr(line)):
                self.finds(one() + line + "\n", "2026-03-02: no Mechanism field")
        self.clean(one(rest="Mech\u200banism: a.py Te\u00adst: b.py"))

    def test_crlf_closes_a_fence(self):
        self.assertIn("1 entr", self.clean((one() + "```\ncode\n```\n").replace("\n", "\r\n").encode()))


class NoneYetAnywhere(Base):
    VALID = "none yet (follow-up: fu-12, look again: 2026-03-20)"

    def test_a_test_cannot_be_none_yet(self):
        for value in (self.VALID, "none yet, #12", "tests/t.py, None  Yet for the rest", "`none yet` #12"):
            with self.subTest(value=value):
                self.finds(one(rest=f"Mechanism: a.py Test: {value}"), "Test says 'none yet'", "none yet (follow-up:")

    def test_beside_a_none_yet_mechanism_a_test_is_not_judged(self):
        self.clean(one(rest=f"Mechanism: {self.VALID} Test: none yet"))

    def test_words_that_only_look_like_it(self):
        self.clean(one(rest="Mechanism: a.py, nonetheless yet Test: b.py, canon yet"))

    def test_in_a_mechanism_it_must_be_the_form(self):
        for value in ("\n  - none yet, #12", "`none yet, #12`", '"none yet" #12', "\u00a0none yet #12",
                      "\u200bnone yet #12", "none\u00a0yet #12", "a.py, none yet", "#12 (none yet)",
                      "a.py, " + self.VALID, "__none yet__ #12"):
            with self.subTest(value=repr(value)):
                self.finds(f"## 2026-03-01: x\n\n- **Test:** b.py\n- **Mechanism:** {value}\n",
                           "'none yet' must read")

    def test_the_form_behind_bullets_quotes_and_emphasis(self):
        for value in ("`{}`", '"{}"', "\n  - {}", "\n  * **{}**", "\n  1. _{}_", "\u201c{}\u201d"):
            with self.subTest(value=repr(value)):
                self.clean(f"## 2026-03-01: x\n\n- **Mechanism:** {value.format(self.VALID)}\n")

    def test_a_nested_form_is_judged(self):
        self.finds(one(rest="Mechanism:\n  - none yet (follow-up: fu-1, look again: 2026-03-01)"),
                   "look-again date is past")

    def test_every_mechanism_value_is_judged(self):
        past = "none yet (follow-up: fu-1, look again: 2026-03-01)"
        self.finds(one(rest=f"Mechanism: {self.VALID} Mechanism: {past}"), "look-again date is past")


class Fillers(Base):
    def test_a_value_that_starts_with_a_filler_names_nothing(self):
        for value in ("none, see #12", "n/a (see a.py)", "TBD: `pre-push`", "todo a.py", "Unknown; #3",
                      "not applicable, a.py", "**none** a.py", "`none` #12", "\n  - none, a.py",
                      "`not applicable`", "see `not  applicable`"):
            with self.subTest(value=value):
                self.finds(one(rest=f"Mechanism: {value} Test: b.py"), "Mechanism names nothing")
                self.finds(one(rest=f"Mechanism: a.py Test: {value}"), "Test names nothing")

    def test_a_name_that_only_starts_like_one_counts(self):
        for value in ("todo.py", "none.sh", "unknown-gate.sh", "`nonesuch`", "a.py, none", "todo/x.py"):
            with self.subTest(value=value):
                self.clean(one(rest=f"Mechanism: {value} Test: b.py"))

    def test_one_filler_value_beside_a_real_one_passes(self):
        self.clean(one(rest="Mechanism: none. Mechanisms: a.py Test: b.py"))


class Unprintable(Base):
    def paths(self, name):
        d = pathlib.Path(tempfile.mkdtemp()) / name
        try:
            d.mkdir()
        except OSError:
            self.skipTest("this file system refuses the name")
        log, rat = d / "slips.md", d / "ratchet.json"
        log.write_text(one())
        rat.write_text(json.dumps({"since": SINCE, "incomplete": 3}))
        return log, rat

    def strict(self, args):
        out, err = (io.TextIOWrapper(io.BytesIO(), encoding="utf-8", errors="strict") for _ in range(2))
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = load().main(args)
        out.flush()
        err.flush()
        return rc, out.buffer.getvalue(), err.buffer.getvalue()

    def test_a_path_that_cannot_be_encoded_is_escaped(self):
        log, rat = self.paths(os.fsdecode(b"d\xff"))
        rc, out, err = self.strict([str(log), "--ratchet", str(rat), "--today", TODAY])
        self.assertEqual((rc, err), (1, b""))
        self.assertIn(b"d\\udcff", out)
        rc, out, err = self.strict([str(log) + ".gone", "--ratchet", str(rat), "--today", TODAY])
        self.assertEqual((rc, out), (2, b""))
        self.assertIn(b"d\\udcff", err)

    def test_a_path_that_can_be_encoded_is_printed_as_it_is(self):
        log, rat = self.paths("d\u00e9")
        _, out, _ = self.strict([str(log), "--ratchet", str(rat), "--today", TODAY])
        self.assertIn("d\u00e9".encode(), out)


class LabelsAndHeadings(Base):
    def test_a_label_inside_a_code_span_is_no_label(self):
        for rest, missing in (("`see Mechanism: a.py` Test: b.py", "no Mechanism field"),
                              ("``x ` **Mechanism:** a.py`` Test: b.py", "no Mechanism field"),
                              ("Mechanism: a.py `the Test: b.py`", "no Test field")):
            with self.subTest(rest=rest):
                self.finds(one(rest=rest), missing)

    def test_labels_between_spans_or_in_quotes_are_read(self):
        for rest in ("`zz` Mechanism: a.py `qq` Test: b.py", '"Mechanism: a.py" Test: b.py',
                     "a ` stray Mechanism: a.py Test: b.py"):
            with self.subTest(rest=rest):
                self.clean(one(rest=rest))

    def test_a_top_heading_ends_the_entry(self):
        log = "## 2026-03-01: x\n\n- **Test:** b.py\n\n# Notes\n\nMechanism: a.py\n"
        self.finds(log, "2026-03-01: no Mechanism field")

    def test_after_a_top_heading_an_undated_bullet_is_its_own_entry(self):
        self.finds(head() + "# Notes\n\n- a remark\n", "ratchet: 1 incomplete", "(lines 10)")

    def test_other_hash_lines_end_nothing(self):
        for line in ("### Fix", "#hashtag"):
            with self.subTest(line=line):
                self.clean(f"## 2026-03-01: x\n\n- **Test:** b.py\n\n{line}\n\n- **Mechanism:** a.py\n")


class FakeNames(Base):
    def test_documents_in_their_other_forms(self):
        for value in ("a.markdown", "`a.MARKDOWN`", "docs/a.md?plain=1#12", "docs/a.md/#12", "docs/a.md#L12"):
            with self.subTest(value=value):
                self.finds(one(rest=f"Mechanism: {value} Test: b.py"), "Mechanism names only a document")

    def test_a_short_stem_before_c_or_h_is_no_file(self):
        for value in ("section 4.c", "12.h", "x.c"):
            with self.subTest(value=value):
                self.finds(one(rest=f"Mechanism: {value} Test: b.py"), "Mechanism names nothing")

    def test_a_c_file_with_a_real_stem_counts(self):
        for value in ("ab.c", "a1.h", "src/io.c", "io.cc"):
            with self.subTest(value=value):
                self.clean(one(rest=f"Mechanism: {value} Test: b.py"))


def parts(mechanism="`zz-gate`", test="b.py"):
    """A heading entry whose two fields are written as given."""
    return f"## 2026-03-01: x\n\n- **Mechanism:** {mechanism}\n- **Test:** {test}\n"


class NameFirst(Base):
    """A value starts with a name; prose may follow it, never come before it."""

    def test_anything_else_first_names_nothing_whatever_follows(self):
        for value in ("none, see #12", "(none, see #12)", "[TBD] #12", "pending. Follow-up: #12",
                      "the hook in tools/a.py", "see `zz-gate`", "PR #12", "\u2013 none, see #12", "~~none~~ #12",
                      "\n  - [ ] TBD: `pre-push` hook", "\n  - (tbd) a.py", "<none> a.py", "none/unknown #12",
                      "none.See #12", "`none`, then a.py", "`TBD` #12", "`N/A`, a.py", "\n\nsee #12",
                      "https://example.org/t.py", "... then a.py"):
            with self.subTest(value=value):
                self.finds(parts(mechanism=value), "Mechanism names nothing", "does not start with a name")
                self.finds(parts(test=value), "Test names nothing", "does not start with a name")

    def test_the_reason_says_what_to_do(self):
        self.finds(parts(test="the gate, a.py"), "(a code file, #N or a name in backticks); put the name first")

    def test_a_name_first_counts_whatever_surrounds_it(self):
        for value in ("a.py is the gate", "(tools/a.py)", "**tools/a.py**", "_a.py_", '"a.py"', "\u2014 a.py",
                      "... a.py", "\n  - [x] `zz-gate`", "\n  - tools/a.py and more", "\n  1. tools/a.py",
                      "./tools/a.py", "../tools/a.py", "~/bin/a.sh", "/etc/a.conf", ".github/workflows/ci.yml",
                      "acme/widget#7", "`#12`", "``zz-gate``", "todo.py", "~~a.py~~"):
            with self.subTest(value=value):
                self.clean(parts(mechanism=value))
                self.clean(parts(test=value))

    def test_a_document_first_gets_the_document_reason(self):
        for value in ("notes.md, then a.py", "`README.md` and `zz-gate`", "\n  - (docs/a.md) a.py"):
            with self.subTest(value=value):
                self.finds(parts(mechanism=value), "Mechanism names only a document")
                self.finds(parts(test=value), "Test names only a document")


class NoneYetBehindPunctuation(Base):
    VALID = "none yet (follow-up: fu-12, look again: 2026-03-20)"

    def test_the_form_behind_punctuation_is_judged_as_the_plain_one(self):
        past = "none yet (follow-up: fu-12, look again: 2026-03-01)"
        for wrap in ("({})", "[{}]", "\u2013 {}", "~~{}~~", "\u2022 {}", "\n  - [ ] {}"):
            with self.subTest(wrap=wrap):
                self.clean(f"## 2026-03-01: x\n\n- **Mechanism:** {wrap.format(self.VALID)}\n")
                self.finds(f"## 2026-03-01: x\n\n- **Mechanism:** {wrap.format(past)}\n", "look-again date is past")


class FieldEndsAtAHeading(Base):
    def test_a_field_ends_at_any_heading(self):
        for heading in ("### tools/a.py", "###### `zz-gate`", "  ## a.py", "  # a.py", "###\n\n#" + "12"):
            with self.subTest(heading=heading):
                self.finds(f"## 2026-03-01: x\n\n- Mechanism: `gate`\n- Test:\n\n{heading}\n", "Test names nothing")

    def test_a_heading_alone_ends_a_field(self):
        # In a paragraph, or with no blank line before the heading, no list item's end cuts the field.
        for heading in ("### tools/a.py", "###### `zz-gate`"):
            for body in (f"Mechanism: `gate`\n\nTest:\n\n{heading}\n", f"- Mechanism: `gate`\n- Test:\n{heading}\n"):
                with self.subTest(body=body):
                    self.finds("## 2026-03-01: x\n\n" + body, "Test names nothing")

    def test_an_issue_at_the_start_of_a_line_is_no_heading(self):
        for value in ("\n  #12 holds it", "\n#12"):
            with self.subTest(value=value):
                self.clean(parts(test=value))


class HiddenBesideShown(Base):
    def test_another_date_hidden_on_a_dated_line_is_reported(self):
        log = "## <!-- 2026-03-02 --> 2026-03-03: x\n\n- **Mechanism:** a.py\n- **Test:** b.py\n"
        out = self.finds(log, "line 1: 2026-03-02: a dated line inside a comment or code fence")
        self.assertEqual(out.count("\n"), 1, out)

    def test_the_same_date_hidden_on_it_is_not(self):
        log = "## <!-- 2026-03-03 --> 2026-03-03: x\n\n- **Mechanism:** a.py\n- **Test:** b.py\n"
        self.assertIn("1 entr", self.clean(log))


class FollowUpIds(Base):
    def entry(self, ident):
        return one(rest=f"Mechanism: none yet (follow-up: {ident}, look again: 2026-03-20)")

    def test_an_owner_and_backticks_are_allowed(self):
        for ident in ("acme/widget#7", "`acme/widget#7`", "`fu-12`", "`#12`"):
            with self.subTest(ident=ident):
                self.clean(self.entry(ident))

    def test_their_near_misses_are_not(self):
        for ident in ("acme/#7", "acme/widget", "a/b/widget#7", "`fu-12", "fu-12`", "`soon`", "``", "`"):
            with self.subTest(ident=ident):
                self.finds(self.entry(ident), "follow-up id is missing or malformed")


class SiblingItems(Base):
    """A label on a list item's own line: the next item at its indent or less ends the field."""
    HEAD = "## 2026-03-01: x\n\n"

    def test_an_empty_field_takes_no_name_from_a_sibling_item(self):
        for body in ("- Mechanism: `gate`\n- Test:\n- #12 was the pull request\n",
                     "- Mechanism: `gate`\n- Test:\n* #12\n", "- Mechanism: `gate`\n- Test:\n+ #12\n",
                     "1. Mechanism: `gate`\n2. Test:\n3. #12\n", "- Mechanism: `gate`\n- **Test:**\n1) #12\n",
                     "- notes\n  - Mechanism: `gate`\n  - Test:\n  - #12\n",
                     "  - Mechanism: `gate`\n  - Test:\n- #12\n", "- Mechanism: `gate`\n\t- Test:\n    - #12\n",
                     "- Mechanism: `gate`\n- Test:\n\n  - [ ] deeper\n- #12\n"):
            with self.subTest(body=body):
                out = self.finds(self.HEAD + body, "Test names nothing")
                self.assertEqual(out.count("\n"), 1, out)

    def test_an_empty_mechanism_takes_none_either(self):
        self.finds(self.HEAD + "- Mechanism:\n- #12 was the pull request\n- Test: b.py\n", "Mechanism names nothing")

    def test_what_stays_part_of_the_value(self):
        for body in ("- Mechanism: `gate`\n- Test:\n  - #12\n", "- Mechanism: `gate`\n  - Test:\n\t- #12\n",
                     "- Mechanism: `gate`\n- Test: b.py\n- the pull request was slow\n",
                     "- Mechanism: `gate`\n- Test:\n  b.py holds it\n  and more\n",
                     "Mechanism: `gate`\n\n**Test:**\n- #12\n", "- Mechanism: `gate`\n- notes\n  Test:\n- #12\n"):
            with self.subTest(body=body):
                self.clean(self.HEAD + body)

    def test_a_one_line_entry_is_as_it_was(self):
        self.clean("- 2026-03-01: x. Mechanism: a.py. Test:\n+ t.py\n")


class Placeholders(Base):
    """The template's and the docs' placeholders, with only their dates filled in, name nothing."""

    def lines(self, start):
        text = (ROOT / "templates" / "slips.md").read_text(encoding="utf-8")
        found = [line for line in text.splitlines() if line.startswith(start)]
        self.assertEqual(len(found), 1, found)
        return found[0]

    def one_line(self):
        return self.lines("- YYYY-MM-DD:").replace("YYYY-MM-DD", "2026-03-01")

    def test_the_template_one_line_example(self):
        self.finds(self.one_line() + "\n", "Mechanism names nothing", "Test names nothing")

    def test_the_template_one_line_example_with_only_the_test_left(self):
        line = self.one_line()
        start, end = line.index("Mechanism:"), line.index("Test:")
        out = self.finds(line[:start] + "Mechanism: `lid-gate`. " + line[end:] + "\n", "Test names nothing")
        self.assertEqual(out.count("\n"), 1, out)

    def test_the_template_none_yet_example(self):
        line = self.lines("- **Mechanism:** none yet").replace("YYYY-MM-DD", "2026-03-20")
        self.finds("## 2026-03-01: x\n\n" + line + "\n", "follow-up id is missing or malformed")

    def test_the_entry_block_in_the_docs(self):
        text = (ROOT / "docs" / "slips.md").read_text(encoding="utf-8")
        block = text[text.index("## <date>"):]
        block = block[:block.index("```")].replace("<date>", "2026-03-01")
        self.finds(block, "Mechanism names nothing", "Test names nothing")


class AfterABlankLine(Base):
    """A list item's field ends at a blank line followed by text indented no deeper than its marker."""
    HEAD = "## 2026-03-01: x\n\n"
    PARAGRAPHS = ("#12 has the whole story.", "`old-gate` should have caught it.", "tools/old.py was the old one.",
                  "[#12](https://example.org/12) tracks it.")

    def shapes(self, gap):
        return (("Test", self.HEAD + "- **Mechanism:** `gate`\n- **Test:**" + gap),
                ("Mechanism", self.HEAD + "- **Test:** b.py\n- **Mechanism:**" + gap),
                ("Test", "- 2026-03-01: x. Mechanism: `gate`. Test:" + gap),
                ("Mechanism", "- 2026-03-01: x. Test: b.py. Mechanism:" + gap))

    def test_an_empty_field_takes_no_name_from_the_paragraph_after_the_list(self):
        for paragraph in self.PARAGRAPHS:
            for kind, log in self.shapes("\n\n"):
                with self.subTest(paragraph=paragraph, log=log):
                    out = self.finds(log + paragraph + "\n", f"{kind} names nothing")
                    self.assertEqual(out.count("\n"), 1, out)

    def test_a_line_of_blanks_is_blank_and_a_tab_counts_as_4(self):
        for log in (self.HEAD + "- Mechanism: `gate`\n- Test:\n \t \n#12\n",
                    self.HEAD + "- Mechanism: `gate`\n- Test:\n\n\n\n#12\n",
                    self.HEAD + "- Mechanism: `gate`\n\t- Test:\n\n    #12\n",
                    self.HEAD + "- Mechanism: `gate`\n  - Test:\n\n#12\n"):
            with self.subTest(log=log):
                self.finds(log, "Test names nothing")

    def test_what_stays_part_of_the_value(self):
        for log in (self.HEAD + "- **Mechanism:** `gate`\n- **Test:**\n\n  b.py holds it\n",
                    self.HEAD + "- **Mechanism:** `gate`\n  - **Test:**\n\n\tb.py\n",
                    "- 2026-03-01: x. Mechanism: `gate`. Test:\n\n  b.py\n",
                    self.HEAD + "- **Mechanism:** `gate`\n- **Test:**\n#12 holds it\n",
                    self.HEAD + "- **Mechanism:** `gate`\n- **Test:** b.py\n\n#12 was the pull request.\n",
                    "- 2026-03-01: x. " + NAMED + "\n\nA closing remark.\n",
                    self.HEAD + "Mechanism: `gate`\n\n**Test:**\n\nb.py\n"):
            with self.subTest(log=log):
                self.clean(log)


class WrappedLabel(Base):
    """A label on a later line of a list item: a blank line and text no deeper than the marker end it too."""
    HEAD = "## 2026-03-01: x\n\n"
    START = "- 2026-03-01: the lid was left off and nobody saw it until the evening.\n"
    CLOSING = "\n\n#" + "12 has the whole story.\n"

    def one_finding(self, log, needle="Test names nothing"):
        out = self.finds(log, needle)
        self.assertEqual(out.count("\n"), 1, out)

    def test_an_empty_field_takes_no_name_from_the_text_after_the_item(self):
        for log in (self.START + "  Mechanism: `lid-gate`. Test:",
                    self.START + "  Mechanism: `lid-gate`.\n  Test:",
                    self.START + "Mechanism: `lid-gate`. Test:",
                    self.HEAD + "- **Mechanism:** `gate`\n  **Test:**",
                    self.HEAD + "- notes\n  - **Mechanism:** `gate`\n    **Test:**",
                    self.HEAD + "- notes\n  **Mechanism:** `gate`. **Test:**\n-"):
            with self.subTest(log=log):
                self.one_finding(log + self.CLOSING)

    def test_an_empty_mechanism_on_a_wrapped_line_takes_none_either(self):
        self.one_finding(self.START + "  Test: b.py.\n  Mechanism:" + self.CLOSING, "Mechanism names nothing")

    def test_the_innermost_item_that_holds_the_label_decides(self):
        self.one_finding(self.HEAD + "- notes\n  - **Mechanism:** `gate`\n    **Test:**\n\n  #12 is in the outer item.\n")

    def test_what_stays_part_of_the_value(self):
        full = self.START + "  Mechanism: `lid-gate`. Test: b.py.\n"
        for log in (full, full + self.CLOSING,
                    self.START + "  Mechanism: `lid-gate`. Test:\n  b.py\n",
                    self.START + "  Mechanism: `lid-gate`. Test:\n\n  b.py\n",
                    self.HEAD + "Mechanism: `gate`\n\n**Test:**\n\nb.py\n",
                    self.HEAD + "- a note\n\nMechanism: `gate`. Test:\n\nb.py\n"):
            with self.subTest(log=log):
                self.clean(log)


class NoCodeExtension(Base):
    def test_such_a_file_is_refused_with_a_word_about_backticks(self):
        for name in ("hooks/pre-push", "Makefile"):
            with self.subTest(name=name):
                out = self.finds(one(rest=f"Mechanism: {name} Test: b.py"), "Mechanism names nothing",
                                 "such as hooks/pre-push, Makefile or tests/page.html, goes in backticks")
                self.assertEqual(out.count("\n"), 1, out)
                self.clean(one(rest=f"Mechanism: `{name}` Test: b.py"))


class Sample(unittest.TestCase):
    def test_the_sample_log_the_ci_step_runs_is_clean(self):
        sample = ROOT / "tests" / "fixtures" / "lint-slips"
        rc, out, err = call([str(sample / "slips.md"), "--ratchet", str(sample / "ratchet.json"),
                             "--today", "2026-02-01"])
        self.assertEqual((rc, err), (0, ""), out)
        self.assertIn("1 grandfathered", out)


class NoEntryText(Base):
    MARK = "qzmarkqz"

    def test_no_word_of_an_entry_is_printed(self):
        m = self.MARK
        log = (f"- {m} undated. Mechanism: `{m}`\n"
               f"## {m}\n\n{m}\n"
               f"## 2026-03-01: {m}\n\n- **Mechanism:** {m}.md\n- **Test:** {m}\n"
               f"- 2026-03-02: {m} Mechanism to build: {m}.py Test: {m}.md\n"
               f"- 2026-03-03: {m} Mechanism: none yet (follow-up: {m}, look again: {m})\n"
               f"- 2026-03-04: {m} Mechanism: none yet ({m})\n"
               f"- 2026-03-05: {m} Mechanism: none yet (follow-up: {m}-1, look again: 2026-01-01)\n"
               f"- 2030-01-01: {m}\n"
               f"- 2026-01-01: {m}\n")
        for kw in ({"n": 0}, {"n": 99}):
            rc, out, err = self.run_on(log, **kw)
            self.assertEqual(rc, 1)
            self.assertNotIn(m, out + err)
        for bad in (f"- 2026-03-01: {m}\n<!-- {m}\n", f"- 2026-03-01: {m}\n```{m}\n{m}\n",
                    f"{m}\n", f"- {m}\n".encode() + b"\xff"):
            rc, out, err = self.run_on(bad)
            self.assertEqual(rc, 2)
            self.assertNotIn(m, out + err)
        rc, out, err = self.run_on(one(), ratchet=f'{{"{m}": "{m}"}}')
        self.assertEqual(rc, 2)
        self.assertNotIn(m, out + err)


class NearDates(Base):
    """A near form of a date at the start of a line is reported as a misshaped date line is."""
    WHY = Misshaped.WHY
    NEAR = ("2026-3-3", "2026-03-3", "2026-3-03", "2026/03/03", "2026/3/3", "2026/3/03")

    def one_finding(self, log, needle, **kw):
        out = self.finds(log, needle, **kw)
        self.assertEqual(out.count("\n"), 1, out)
        return out

    def test_a_near_date_is_reported_as_a_misshaped_line(self):
        for near in self.NEAR:
            for shape in ("{}", "### {}: x", "  - {}: x", "+ {}", "1. {}", "**{}**: x", "{}."):
                with self.subTest(line=shape.format(near)):
                    self.one_finding(one() + shape.format(near) + "\n", "line 2: 2026-03-03: " + self.WHY)

    def test_the_slash_guard_is_for_the_slash_form_only(self):
        for line in ("2026-3-3/x", "2026-03-03/x"):
            with self.subTest(line=line):
                self.one_finding(one() + line + "\n", "line 2: 2026-03-03: " + self.WHY)

    def test_the_reason_says_how_a_date_is_written(self):
        self.finds(one() + "2026/3/3\n", "'- <date>' or '## <date>' at the left margin",
                   "move the date off the start of the line", "a date is written YYYY-MM-DD")

    def test_in_a_comment_or_a_fence(self):
        for near in self.NEAR:
            for hidden in ("<!--\n{}\n-->", "```\n- {}: x\n```"):
                with self.subTest(hidden=hidden.format(near)):
                    self.one_finding(one() + hidden.format(near) + "\n",
                                     "line 3: 2026-03-03: a dated line inside a comment or code fence")

    def test_another_near_date_hidden_beside_a_shown_one(self):
        log = "## <!-- 2026/3/2 --> 2026-03-03: x\n\n- **Mechanism:** a.py\n- **Test:** b.py\n"
        self.one_finding(log, "line 1: 2026-03-02: a dated line inside a comment or code fence")

    def test_it_is_dated_by_the_date_it_spells(self):
        for near in ("2026-1-5", "2026/1/5"):
            with self.subTest(near=near):
                self.assertIn("1 grandfathered", self.clean(one() + near + "\n", n=1))
                self.finds(one() + near + "\n", "ratchet: 1 incomplete", "line 2: 2026-01-05: " + self.WHY)
        self.one_finding(one() + "2026-2-1\n", "line 2: 2026-02-01: " + self.WHY)

    def test_no_real_date_is_undated(self):
        for near in ("2026-2-30", "2026/13/1", "2026/0/5"):
            with self.subTest(near=near):
                self.finds(one() + near + "\n", "ratchet: 1 incomplete", "line 2: undated: " + self.WHY)

    def test_what_stays_text(self):
        for line in ("2026-03-021", "2026-3-021", "2026/03/031", "2026-003-03", "2026-03-003", "2026-03 report",
                     "2026/03 report", "20260302", "2026-3/3", "2026/3-3", "2026.03.03", "2026/03/03/notes.md",
                     "2026/3/3/x", "- 2026/03/03/", "on 2026/3/3", "03/02/2026", "2 March",
                     "26-3-3", "226/3/3"):
            with self.subTest(line=line):
                self.assertIn("1 entr", self.clean(head() + line + "\n"))

    def test_after_a_one_line_entry_a_near_dated_bullet_stays_one_undated_entry(self):
        out = self.finds(one() + "- 2026-3-3: x. " + NAMED + "\n", "line 2: undated: undated entry", "ratchet:")
        self.assertIn("1 incomplete", out)
        self.assertNotIn(self.WHY, out)

    def test_under_a_heading_entry_a_near_dated_bullet_is_misshaped(self):
        self.one_finding(head() + "- 2026-3-3: x\n", "line 8: 2026-03-03: " + self.WHY)


class QuestionMark(Base):
    """A leading question mark is no name, and hides no name behind it."""

    def test_it_names_nothing(self):
        for value in ("?", "? #12", "(?) #12", "**?** #12", "? a.py", "? `zz-gate`", "\n  - ? a.py", ".? a.py"):
            with self.subTest(value=value):
                self.finds(parts(mechanism=value), "Mechanism names nothing")
                self.finds(parts(test=value), "Test names nothing")

    def test_a_question_mark_after_the_name_is_prose(self):
        for value in ("a.py?", "`zz-gate`?", "#12 (?)"):
            with self.subTest(value=value):
                self.clean(parts(mechanism=value))
                self.clean(parts(test=value))

    def test_none_yet_behind_it_is_judged_as_before(self):
        valid = "none yet (follow-up: fu-12, look again: 2026-03-20)"
        self.clean(parts(mechanism="? " + valid))
        self.finds(parts(mechanism="(?) none yet"), "'none yet' must read")
        self.finds(parts(test="? none yet"), "Test says 'none yet'")


class MoreFillers(Base):
    def test_a_filler_in_backticks_names_nothing(self):
        for word in ("pending", "later", "not yet", "to do", "tba", "to be done", "to be written", "Pending",
                     "TBA", "not  yet", "To Be Done"):
            with self.subTest(word=word):
                self.finds(parts(mechanism=f"`{word}`"), "Mechanism names nothing")
                self.finds(parts(test=f"`{word}`, then a.py"), "Test names nothing")

    def test_a_name_that_holds_one_counts(self):
        for value in ("pending.py", "`pending.py`", "`pending-gate`", "`later-check`", "`not-yet`", "`todo-list`"):
            with self.subTest(value=value):
                self.clean(parts(mechanism=value))
                self.clean(parts(test=value))


class Reasons(Base):
    PUT = "put the name on the label's line, or indent it under the label"

    def test_an_empty_field_says_where_the_name_goes(self):
        for value in ("", "-", "**", "\u2014", "()", "\n  - [ ]", "\n\n#" + "12"):
            with self.subTest(value=value):
                self.finds(parts(mechanism=value), "Mechanism names nothing", self.PUT)
                self.finds(parts(test=value), "Test names nothing", self.PUT)

    def test_a_field_with_words_does_not_say_it(self):
        for value in ("a careful reader", "?", "`ab`", "`todo`", "# 12", "x",
                      "\n  - see the hook"):
            with self.subTest(value=value):
                out = self.finds(parts(mechanism=value), "Mechanism names nothing")
                self.assertNotIn(self.PUT, out)

    def test_an_empty_value_beside_one_with_words_does_not_say_it(self):
        for rest in ("Mechanism: Mechanisms: a careful reader Test: a.py",
                     "Mechanism: a careful reader Mechanisms: Test: a.py"):
            with self.subTest(rest=rest):
                self.assertNotIn(self.PUT, self.finds(one(rest=rest), "Mechanism names nothing"))

    def test_a_test_that_says_none_yet_says_where_a_remark_goes(self):
        out = self.finds(one(rest="Mechanism: a.py Test: b.py, qzmarkqz none yet"), "Test says 'none yet'",
                         "a field runs on to the next label",
                         "before both the Mechanism and the Test label, or in a bullet with a label of its own")
        self.assertNotIn("qzmarkqz", out)

    def test_a_remark_in_the_places_that_reason_names_passes(self):
        self.clean(one(rest="Reviews: none yet. Mechanism: a.py. Test: b.py."))
        self.clean("## 2026-03-01: x\n\n- Reviews, none yet.\n- **Mechanism:** a.py\n- **Test:** b.py\n")
        self.clean(parts() + "- **Reviews:** none yet\n")
        # Between the two labels it is part of the Mechanism's value.
        self.finds(one(rest="Mechanism: a.py. Reviews, none yet. Test: b.py."), "'none yet' must read")


class SkippedBounds(Base):
    """What may stand before a name stops short of these."""

    def test_a_list_number_needs_a_blank_after_it(self):
        for value in ("1.`zz-gate`", "12)`zz-gate`"):
            with self.subTest(value=value):
                self.finds(parts(mechanism=value), "Mechanism names nothing")
                self.finds(parts(test=value), "Test names nothing")

    def test_a_slash_directly_before_a_name_is_not_skipped(self):
        for value in ("/widget#" + "12", "/.hidden"):
            with self.subTest(value=value):
                self.finds(parts(mechanism=value), "Mechanism names nothing")
                self.finds(parts(test=value), "Test names nothing")


class FilledIn(Base):
    """The template's and the docs' examples pass once every placeholder is filled in."""
    NAMES = (("<name of the check>", "`lid-gate`"), ("<name of its test>", "tests/test_lid.py"),
             ("<name of the hook, gate, lint or test>", "`lid-gate`"), ("<date>", "2026-03-01"),
             ("YYYY-MM-DD", "2026-03-01"), ("<one-line title>", "the lid was left off"),
             ("one-line title", "the lid was left off"), ("what happened.", "the lid was left off."))

    def filled(self, block):
        for placeholder, value in self.NAMES:
            block = block.replace(placeholder, value)
        for left in ("<", "YYYY", "name of", "one-line title"):
            self.assertNotIn(left, block)
        return block + "\n"

    def template(self):
        return (ROOT / "templates" / "slips.md").read_text(encoding="utf-8")

    def test_the_template_one_line_example(self):
        found = [line for line in self.template().splitlines() if line.startswith("- YYYY-MM-DD:")]
        self.assertEqual(len(found), 1, found)
        self.assertIn("1 entr", self.clean(self.filled(found[0])))

    def test_the_template_heading_block(self):
        text = self.template()
        block = text[text.index("## YYYY-MM-DD"):text.index("Or on one line:")].rstrip()
        for label, value in (("- **Mechanism:**", "`lid-gate`"), ("- **Test:**", "tests/test_lid.py")):
            self.assertEqual(block.count(label + "\n"), 1, block)
            block = block.replace(label + "\n", f"{label} {value}\n")
        self.assertIn("1 entr", self.clean(self.filled(block)))

    def test_the_entry_block_in_the_docs(self):
        text = (ROOT / "docs" / "slips.md").read_text(encoding="utf-8")
        block = text[text.index("## <date>"):]
        self.assertIn("1 entr", self.clean(self.filled(block[:block.index("```")].rstrip())))


OLD_SPAN_OR_COMMENT = re.compile(r"(?P<span>(?<!`)(`+)(?!`).*?(?<!`)\2(?!`))|<!--")
OLD_CODE_SPAN = re.compile(r"(?<!`)(`+)(?!`).*?(?<!`)\1(?!`)")


def old_uncommented(line, inside):
    """uncommented() as it was with the two patterns above, kept as the reference."""
    out, at = [], 0
    while at < len(line):
        if inside:
            end = line.find("-->", at)
            if end < 0:
                break
            out.append(" ")
            at, inside = end + 3, False
            continue
        found = OLD_SPAN_OR_COMMENT.search(line, at)
        if not found:
            out.append(line[at:])
            break
        if found.group("span"):
            out.append(line[at:found.end()])
            at = found.end()
        else:
            out.append(line[at:found.start()])
            at, inside = found.end(), True
    return "".join(out), inside


class CodeSpans(Base):
    """Code spans are found in one pass, and as the two patterns found them."""

    def strings(self):
        rng = random.Random(1)
        pieces = ("`", "`", "``", "```", "a", "b", " ", "\n", "<!--", "-->")
        return ["".join(rng.choices(pieces, k=rng.randint(0, 14))) for _ in range(4000)]

    def test_the_spans_are_those_of_the_pattern(self):
        mod = load()
        for text in self.strings():
            self.assertEqual(mod.code_spans(text), [m.span() for m in OLD_CODE_SPAN.finditer(text)], repr(text))

    def test_comments_are_cut_as_with_the_pattern(self):
        mod = load()
        for text in ["<!--->", "a <!---> b --> c"] + self.strings():
            for inside in (False, True):
                self.assertEqual(mod.uncommented(text, inside), old_uncommented(text, inside), repr((text, inside)))

    def test_a_line_with_many_backtick_runs_takes_no_time_to_speak_of(self):
        runs = "".join("`" * n + "a" for n in range(1, 2001))
        start = time.monotonic()
        self.clean(one(rest=NAMED + " " + runs))
        self.assertLess(time.monotonic() - start, 10)


if __name__ == "__main__":
    unittest.main()
