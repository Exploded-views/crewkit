"""Tests for tools/get-bats.sh: the bats download is tried up to 3 times, a wrong checksum never again."""
import hashlib
import io
import os
import pathlib
import re
import shutil
import subprocess
import tarfile
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "tools" / "get-bats.sh"
URL = "https://github.com/bats-core/bats-core/archive/refs/tags/v1.14.0.tar.gz"

FAKE_CURL = """#!/bin/sh
echo "$*" >> "$CURL_LOG"
n=$(wc -l < "$CURL_LOG" | tr -d ' ')
total=$(wc -l < "$CURL_PLAN" | tr -d ' ')
if [ "$n" -gt "$total" ]; then n=$total; fi
mode=$(sed -n "${n}p" "$CURL_PLAN")
out=
prev=
for a in "$@"; do
  if [ "$prev" = "-o" ]; then out=$a; fi
  prev=$a
done
case "$mode" in
  ok) cp "$CURL_ARCHIVE" "$out"; exit 0 ;;
  timeout) printf 'partial' > "$out"; exit 28 ;;
  good-but-28) cp "$CURL_ARCHIVE" "$out"; exit 28 ;;
  bad) printf 'not the archive' > "$out"; exit 0 ;;
esac
echo "fake curl: unknown mode $mode" >&2
exit 99
"""

FAKE_SLEEP = """#!/bin/sh
echo "$1" >> "$SLEEP_LOG"
exit 0
"""

# macOS's mktemp -d ignores TMPDIR, so the directory is made by this fake, inside $TMPDIR.
FAKE_MKTEMP = """#!/bin/sh
mkdir "$TMPDIR/work" || exit 1
echo "$*" >> "$MKTEMP_LOG"
echo "$TMPDIR/work"
"""


class GetBats(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = pathlib.Path(tmp.name)
        self.repo = self.dir / "repo"
        self.bin = self.dir / "bin"
        self.tmp = self.dir / "tmp"
        for d in (self.repo, self.bin, self.tmp):
            d.mkdir()

        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz") as tar:
            body = b"#!/bin/sh\n"
            info = tarfile.TarInfo("bats-core-x/bin/bats")
            info.mode = 0o755
            info.size = len(body)
            tar.addfile(info, io.BytesIO(body))
        self.archive = self.dir / "archive.tgz"
        self.archive.write_bytes(buf.getvalue())
        digest = hashlib.sha256(buf.getvalue()).hexdigest()

        subprocess.run(["git", "init", "-q"], cwd=self.repo, check=True)
        text = SCRIPT.read_text(encoding="utf-8")
        text, count = re.subn(r"(?m)^sha=[0-9a-f]{64}", "sha=" + digest, text)
        self.assertEqual(count, 1)
        (self.repo / "tools").mkdir()
        self.script = self.repo / "tools" / "get-bats.sh"
        self.script.write_text(text, encoding="utf-8")
        self.script.chmod(0o755)

        self.plan = self.dir / "plan"
        self.curl_log = self.dir / "curl.log"
        self.sleep_log = self.dir / "sleep.log"
        self.mktemp_log = self.dir / "mktemp.log"
        for name, body in (("curl", FAKE_CURL), ("sleep", FAKE_SLEEP), ("mktemp", FAKE_MKTEMP)):
            path = self.bin / name
            path.write_text(body, encoding="utf-8")
            path.chmod(0o755)

        self.installed = self.repo / ".cache" / "bats-v1.14.0" / "bin" / "bats"

    def run_script(self, *plan):
        self.plan.write_text("".join(f"{p}\n" for p in plan), encoding="utf-8")
        env = dict(
            os.environ,
            PATH=f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            TMPDIR=str(self.tmp),
            CURL_PLAN=str(self.plan),
            CURL_LOG=str(self.curl_log),
            CURL_ARCHIVE=str(self.archive),
            SLEEP_LOG=str(self.sleep_log),
            MKTEMP_LOG=str(self.mktemp_log),
        )
        return subprocess.run(
            ["bash", str(self.script)],
            capture_output=True, text=True, encoding="utf-8", cwd=self.repo, env=env, timeout=60,
        )

    def curl_calls(self):
        if not self.curl_log.exists():
            return []
        return self.curl_log.read_text(encoding="utf-8").splitlines()

    def sleeps(self):
        if not self.sleep_log.exists():
            return []
        return self.sleep_log.read_text(encoding="utf-8").splitlines()

    def mktemp_calls(self):
        if not self.mktemp_log.exists():
            return []
        return self.mktemp_log.read_text(encoding="utf-8").splitlines()

    def cache_files(self):
        return list(self.repo.glob(".cache/**/*"))

    def assert_printed_install(self, result):
        printed = pathlib.Path(result.stdout.strip())
        self.assertEqual(printed.resolve(), self.installed.resolve())

    def test_a_download_that_times_out_once_is_tried_again(self):
        result = self.run_script("timeout", "ok")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_printed_install(result)
        self.assertTrue(os.access(self.installed, os.X_OK))
        self.assertEqual(len(self.curl_calls()), 2)
        self.assertEqual(self.sleeps(), ["5"])
        self.assertIn("get-bats: download try 1 of 3 failed (curl exit 28)", result.stderr)

    def test_it_stops_after_three_tries_with_curls_own_exit_code(self):
        result = self.run_script("timeout")
        self.assertEqual(result.returncode, 28, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertEqual(len(self.curl_calls()), 3)
        self.assertEqual(self.sleeps(), ["5", "10"])
        self.assertIn("try 3 of 3 failed (curl exit 28)", result.stderr)
        self.assertEqual(self.cache_files(), [])

    def test_a_wrong_checksum_is_refused_and_not_tried_again(self):
        result = self.run_script("bad", "ok")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertEqual(len(self.curl_calls()), 1)
        self.assertEqual(self.sleeps(), [])
        self.assertEqual(self.cache_files(), [])

    def test_a_whole_archive_from_a_failed_try_is_not_used(self):
        result = self.run_script("good-but-28")
        self.assertEqual(result.returncode, 28, result.stderr)
        self.assertEqual(len(self.curl_calls()), 3)
        self.assertEqual(self.cache_files(), [])

    def test_every_try_has_time_limits_and_stays_on_https(self):
        result = self.run_script("timeout", "ok")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.curl_calls()
        self.assertEqual(len(calls), 2)
        for call in calls:
            for part in ("--connect-timeout 20", "--max-time 120", "--proto =https", "--tlsv1.2", "-fsSL"):
                self.assertIn(part, call)
            self.assertTrue(call.endswith(URL), call)

    def test_an_installed_copy_is_used_without_a_download(self):
        self.installed.parent.mkdir(parents=True)
        self.installed.write_text("#!/bin/sh\n", encoding="utf-8")
        self.installed.chmod(0o755)
        result = self.run_script("ok")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_printed_install(result)
        self.assertEqual(len(self.curl_calls()), 0)

    def test_the_temporary_directory_is_removed(self):
        for plan, code in (("ok", 0), ("timeout", 28)):
            with self.subTest(plan=plan):
                shutil.rmtree(self.repo / ".cache", ignore_errors=True)
                before = len(self.mktemp_calls())
                result = self.run_script(plan)
                self.assertEqual(result.returncode, code, result.stderr)
                calls = self.mktemp_calls()
                self.assertEqual(len(calls) - before, 1)
                self.assertEqual(calls[-1], "-d")
                self.assertEqual(list(self.tmp.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
