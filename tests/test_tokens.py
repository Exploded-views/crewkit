"""Tests for `crewkit tokens`: token counts from a host's transcripts, over made-up fixtures."""
import datetime as dt
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parent.parent
CREWKIT = REPO / "bin" / "crewkit"
SCHEMA = REPO / "schemas" / "crewkit.tokens.v1.json"
TEXT = "text that must never be printed"


def stamp(minutes_ago):
    when = dt.datetime.now(dt.timezone.utc) - dt.timedelta(minutes=minutes_ago)
    return when.strftime("%Y-%m-%dT%H:%M:%S.000Z")


def turn(mid, rid="r1", inp=0, cw=0, out=0, cr=0, ago=5):
    usage = {"input_tokens": inp, "cache_creation_input_tokens": cw,
             "output_tokens": out, "cache_read_input_tokens": cr}
    message = {"usage": usage, "content": [{"type": "text", "text": TEXT}]}
    if mid is not None:
        message["id"] = mid
    return {"type": "assistant", "requestId": rid, "timestamp": stamp(ago), "message": message}


class Tokens(unittest.TestCase):
    def setUp(self):
        self.home = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.home)
        self.projects = self.home / ".claude" / "projects"
        self.projects.mkdir(parents=True)

    def write(self, rel, records, root=None, age_minutes=None):
        path = (root or self.projects) / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        lines = [r if isinstance(r, str) else json.dumps(r) for r in records]
        path.write_text("\n".join(lines) + "\n")
        if age_minutes is not None:
            then = dt.datetime.now().timestamp() - age_minutes * 60
            os.utime(path, (then, then))
        return path

    def settings(self, *lines):
        (self.home / ".claude" / "crewkit.md").write_text("---\n" + "\n".join(lines) + "\n---\n")

    def run_tokens(self, *args):
        env = {"HOME": str(self.home), "PATH": os.environ["PATH"], "TZ": "UTC"}
        return subprocess.run(["bash", str(CREWKIT), "tokens", *args], env=env, cwd=self.home,
                              capture_output=True, text=True, timeout=60)

    def counts(self, *args):
        result = self.run_tokens("--json", *args)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def test_sums_the_three_kinds_and_keeps_cache_read_apart(self):
        self.write("proj/s1.jsonl", [turn("m1", inp=400, cw=200000, out=100600, cr=30000000)])
        result = self.run_tokens()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout,
                         "tokens 1h: 301k (in 0k, cache-write 200k, out 101k), "
                         "cache-read 30000k, turns 1\n")
        self.assertNotIn(TEXT, result.stdout + result.stderr)

    def test_a_message_logged_several_times_counts_once_at_its_largest(self):
        self.write("proj/s1.jsonl", [turn("m1", out=10, cr=7), turn("m1", out=900, cr=7),
                                     turn("m1", out=30, cr=7), turn("m1", rid="r2", out=5)])
        self.write("proj/s2.jsonl", [turn("m1", out=900, cr=7)])
        got = self.counts()
        self.assertEqual((got["output"], got["cache_read"], got["turns"]), (905, 7, 2))

    def test_records_without_a_message_id_each_count(self):
        self.write("proj/s1.jsonl", [turn(None, out=3), turn(None, out=3)])
        got = self.counts()
        self.assertEqual((got["total"], got["turns"]), (6, 2))

    def test_subagent_files_count_however_deep(self):
        self.write("proj/s1.jsonl", [turn("m1", out=1)])
        self.write("proj/s1/subagents/a.jsonl", [turn("m2", out=2)])
        self.write("proj/s1/subagents/workflows/w/b.jsonl", [turn("m3", out=4)])
        self.assertEqual(self.counts()["output"], 7)

    def test_only_entries_inside_the_window_count(self):
        self.write("proj/s1.jsonl", [turn("m1", out=1, ago=5), turn("m2", out=2, ago=90),
                                     turn("m3", out=4, ago=200), turn("m4", out=8, ago=-30)])
        self.assertEqual(self.counts()["output"], 1)
        self.assertEqual(self.counts("--hours", "2")["output"], 3)
        self.settings("tokens.window_hours: 4")
        got = self.counts()
        self.assertEqual((got["output"], got["hours"]), (7, 4))
        self.assertEqual(self.counts("--hours", "1")["output"], 1)

    def test_a_file_older_than_the_window_is_not_read(self):
        self.write("proj/old.jsonl", [turn("m1", out=100)], age_minutes=180)
        self.write("proj/new.jsonl", [turn("m2", out=1)])
        self.assertEqual(self.counts()["output"], 1)

    def test_malformed_lines_are_skipped(self):
        naive = turn("m6", out=64)
        naive["timestamp"] = naive["timestamp"][:-1]
        bad_time = turn("m7", out=128)
        bad_time["timestamp"] = "yesterday"
        strings = turn("m8")
        strings["message"]["usage"] = {"input_tokens": "9", "output_tokens": True,
                                       "cache_creation_input_tokens": -4}
        self.write("proj/s1.jsonl", [
            '{"usage": broken', '["usage"]', '"usage"', {"type": "assistant", "message": "usage"},
            {"type": "assistant", "timestamp": stamp(1), "message": {"usage": [1]}},
            naive, bad_time, strings, turn("m9", out=5)])
        got = self.counts()
        self.assertEqual((got["total"], got["turns"]), (5, 2))

    def test_a_time_beyond_the_date_range_is_skipped(self):
        low, high = turn("m1", out=64), turn("m2", out=128)
        low["timestamp"] = "0001-01-01T00:00:00+23:00"
        high["timestamp"] = "9999-12-31T23:59:59-23:00"
        self.write("proj/s1.jsonl", [low, high, turn("m3", out=5)])
        got = self.counts()
        self.assertEqual((got["total"], got["turns"]), (5, 1))

    def test_excluded_sessions_leave_with_their_subagents(self):
        self.write("proj/s-title.jsonl", [{"type": "custom-title", "customTitle": "Side Job"},
                                          turn("m1", out=1)])
        self.write("proj/s-title/subagents/a.jsonl", [turn("m2", out=2)])
        self.write("proj/s-prefix.jsonl", [{"type": "agent-name", "agentName": "helper-2"},
                                           turn("m3", out=4)])
        self.write("proj/abc12345-x.jsonl", [turn("m4", out=8)])
        self.write("elsewhere/s5.jsonl", [turn("m5", out=16)])
        self.write("proj/kept.jsonl", [turn("m6", out=32)])
        self.assertEqual(self.counts()["output"], 63)
        self.settings("tokens.exclude_titles: side job, helper*",
                      "tokens.exclude_sessions: abc12345", "tokens.exclude_projects: elsewhere")
        self.assertEqual(self.counts()["output"], 32)

    def test_a_title_in_an_old_main_file_still_excludes_fresh_subagents(self):
        self.write("proj/s1.jsonl", [{"type": "custom-title", "customTitle": "side job"}],
                   age_minutes=600)
        self.write("proj/s1/subagents/a.jsonl", [turn("m1", out=2)])
        self.settings("tokens.exclude_titles: side job")
        self.assertEqual(self.counts()["output"], 0)

    def test_an_old_main_file_gives_its_title_and_no_entries(self):
        self.write("proj/s1.jsonl", [turn("m1", out=100)], age_minutes=600)
        self.write("proj/s1/subagents/a.jsonl", [turn("m2", out=2)])
        self.settings("tokens.exclude_titles: side job")
        self.assertEqual(self.counts()["output"], 2)

    def test_a_custom_title_wins_over_the_agent_name(self):
        self.write("proj/s1.jsonl", [{"type": "custom-title", "customTitle": "kept"},
                                     {"type": "agent-name", "agentName": "side job"},
                                     turn("m1", out=1)])
        self.write("proj/s2.jsonl", [{"type": "custom-title", "customTitle": "side job"},
                                     {"type": "agent-name", "agentName": "kept"},
                                     turn("m2", out=2)])
        self.settings("tokens.exclude_titles: side job")
        self.assertEqual(self.counts()["output"], 1)

    def test_an_entry_with_an_empty_usage_is_not_a_turn(self):
        empty = turn("m1")
        empty["message"]["usage"] = {}
        self.write("proj/s1.jsonl", [empty, turn("m2", out=1)])
        self.assertEqual(self.counts()["turns"], 1)

    def test_a_folder_with_no_transcript_says_so(self):
        result = self.run_tokens()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("no transcript files", result.stderr)

    def test_the_projects_folder_is_a_setting(self):
        other = self.home / "kept" / "transcripts"
        self.write("proj/s1.jsonl", [turn("m1", out=11)], root=other)
        self.settings("tokens.projects_dir: ~/kept/transcripts")
        self.assertEqual(self.counts()["output"], 11)
        self.settings(f"tokens.projects_dir: {other}")
        self.assertEqual(self.counts()["output"], 11)

    def test_json_matches_the_checked_in_schema(self):
        self.write("proj/s1.jsonl", [turn("m1", inp=1, cw=2, out=3, cr=4)])
        result = self.run_tokens("--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        check = subprocess.run([sys.executable, "-I", str(REPO / "tools" / "json-schema-check.py"),
                                str(SCHEMA)], input=result.stdout, capture_output=True, text=True)
        self.assertEqual(check.returncode, 0, check.stderr)
        got = json.loads(result.stdout)
        self.assertEqual({k: got[k] for k in ("schema", "total", "input", "cache_write", "output",
                                              "cache_read", "turns", "unreadable")},
                         {"schema": "crewkit.tokens/v1", "total": 6, "input": 1, "cache_write": 2,
                          "output": 3, "cache_read": 4, "turns": 1, "unreadable": 0})

    def test_a_file_that_cannot_be_read_is_named_as_an_undercount(self):
        if os.geteuid() == 0:
            self.skipTest("root reads any file")
        self.write("proj/s1.jsonl", [turn("m1", out=1)]).chmod(0)
        result = self.run_tokens()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1 transcript file(s) could not be read", result.stderr)

    def test_a_missing_projects_folder_is_78_not_a_zero(self):
        self.settings("tokens.projects_dir: ~/nowhere")
        result = self.run_tokens()
        self.assertEqual((result.returncode, result.stdout), (78, ""))
        self.assertIn("tokens.projects_dir", result.stderr)

    def test_usage_errors_are_64_and_bad_settings_78(self):
        for args in (["--hours"], ["--hours", "0"], ["--hours", "x"], ["--hours", "-1"],
                     ["--hours", "100000"], ["--hours", "8761"], ["--hours", "9999"], ["extra"], ["--nope"]):
            with self.subTest(args=args):
                self.assertEqual(self.run_tokens(*args).returncode, 64)
        self.settings("tokens.window_hours: soon")
        self.assertEqual(self.run_tokens().returncode, 78)
        (self.home / "relative" / "path").mkdir(parents=True)
        self.settings("tokens.projects_dir: relative/path")
        self.assertEqual(self.run_tokens().returncode, 78)


if __name__ == "__main__":
    unittest.main()
