"""Tests for tools/mutant-budget.py: every spec in the CI matrix must fit the mutants job's time limit."""
import json
import re
import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "tools" / "mutant-budget.py"
REPO = SCRIPT.parent.parent

# The fixture job has a 10 minute limit (600 s); at headroom 2.0 a slice may take 300 s.


def entry(baseline=10, per=1, **over):
    e = {"baseline_s": baseline, "per_mutant_s": per, "mutants_measured": 5, "machine": "Apple-silicon laptop",
         "measured": "2026-12-07", "source": "a first-5 run"}
    e.update(over)
    return e


class MutantBudget(unittest.TestCase):
    def tree(self, specs, table=None, headroom=2.0, timeout=10, ci_extra=""):
        """A fixture repo. SPECS is {name: (mutant count, slice count)}; a slice count above 1 lists
        the spec as NAME@KofN for each K."""
        d = pathlib.Path(tempfile.mkdtemp())
        (d / ".github" / "workflows").mkdir(parents=True)
        (d / "tests" / "mutants").mkdir(parents=True)
        items = []
        for name, (count, n) in specs.items():
            mutants = [{"name": f"m{i}", "old": "a", "new": "b"} for i in range(count)]
            (d / "tests" / "mutants" / name).write_text(json.dumps({"target": "t", "suite": ["true"],
                                                                    "mutants": mutants}))
            items += [name] if n == 1 else [f"{name}@{k}of{n}" for k in range(1, n + 1)]
        spec_lines = "".join(f"          - {i}\n" for i in items)
        (d / ".github" / "workflows" / "ci.yml").write_text(
            "name: CI\njobs:\n  lint:\n    runs-on: ubuntu-latest\n    timeout-minutes: 5\n"
            "  mutants:\n    name: mutation check ${{ matrix.spec }}\n    runs-on: ubuntu-latest\n"
            f"    timeout-minutes: {timeout}\n    strategy:\n      matrix:\n        spec:\n{spec_lines}"
            "    steps:\n      - run: true\n  other:\n    runs-on: ubuntu-latest\n    timeout-minutes: 999\n" + ci_extra)
        (d / "perf-budgets.json").write_text(json.dumps({"runs": 20, "ci_headroom": headroom, "budgets": {}}))
        self.table(d, {} if table is None else table)
        return d

    def table(self, d, table):
        (d / "tests" / "mutant-times.json").write_text(
            table if isinstance(table, str) else json.dumps(table))

    def run_tool(self, d, *args):
        return subprocess.run([sys.executable, str(SCRIPT), "--root", str(d), *args], capture_output=True, text=True)

    # Specs with an entry.
    def test_a_spec_that_fits_is_ok(self):
        d = self.tree({"a.json": (10, 1)}, {"a.json": entry(20, 10)})  # (20 + 10 x 10) x 2 = 240 <= 600
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("OK", r.stdout)
        self.assertIn("a.json", r.stdout)
        self.assertNotIn("OVER", r.stdout)
        self.assertIn("2.0 min", r.stdout)   # 120 s locally
        self.assertIn("4.0 min", r.stdout)   # 240 s at headroom

    def test_a_spec_over_the_budget_fails_with_the_smallest_n(self):
        # 100 mutants in 2 slices: (10 + 50 x 8) x 2 = 820 > 600. N=3: (10 + 34 x 8) x 2 = 564 fits.
        d = self.tree({"a.json": (100, 2)}, {"a.json": entry(10, 8)})
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("OVER", r.stdout)
        self.assertIn("a.json", r.stdout)
        self.assertIn("M=100", r.stdout)
        self.assertIn("N=2", r.stdout)
        self.assertIn("smallest N that fits: 3", r.stdout)
        self.assertIn("6.8 min", r.stdout)    # 410 s locally
        self.assertIn("13.7 min", r.stdout)   # 820 s at headroom

    def test_an_unsliced_spec_counts_as_one_slice(self):
        # 40 mutants x 8 s + 10 = 330 s, x 2 = 660 > 600: over unsliced; N=2 would fit.
        d = self.tree({"a.json": (40, 1)}, {"a.json": entry(10, 8)})
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("N=1", r.stdout)
        self.assertIn("smallest N that fits: 2", r.stdout)

    def test_a_spec_that_fits_in_slices_but_not_whole_is_ok_when_sliced(self):
        d = self.tree({"a.json": (40, 2)}, {"a.json": entry(10, 8)})  # (10 + 20 x 8) x 2 = 340
        self.assertEqual(self.run_tool(d).returncode, 0)

    def test_the_budget_is_inclusive(self):
        d = self.tree({"a.json": (1, 1)}, {"a.json": entry(100, 200)})  # exactly 300 s x 2 = 600
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 0, r.stdout)
        d = self.tree({"a.json": (1, 1)}, {"a.json": entry(100, 200.5)})
        self.assertEqual(self.run_tool(d).returncode, 1)

    def test_the_largest_slice_rounds_up(self):
        # 7 mutants in 3 slices: the largest has ceil(7/3) = 3: (10 + 3 x 100) x 2 = 620 > 600 (a floor gives 420).
        d = self.tree({"a.json": (7, 3)}, {"a.json": entry(10, 100)})
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("OVER", r.stdout)
        self.assertIn("smallest N that fits: 4", r.stdout)  # ceil(7/4) = 2: (10 + 200) x 2 = 420

    def test_ci_headroom_comes_from_perf_budgets(self):
        table = {"a.json": entry(10, 10)}
        d = self.tree({"a.json": (50, 1)}, table, headroom=1.0)  # 510 s
        self.assertEqual(self.run_tool(d).returncode, 0)
        d = self.tree({"a.json": (50, 1)}, table, headroom=2.0)  # 1020 s
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 1)
        d = self.tree({"a.json": (50, 1)}, table, headroom=1.0, timeout=5)  # 510 s > 300 s
        self.assertEqual(self.run_tool(d).returncode, 1)

    def test_when_none_fits_it_says_so(self):
        d = self.tree({"a.json": (5, 1)}, {"a.json": entry(400, 1)})  # (400 + 1) x 2 = 802 > 600 even at N=5
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("none fits even at N = M", r.stdout)

    def test_a_missing_headroom_or_timeout_or_matrix_is_an_error(self):
        d = self.tree({"a.json": (1, 1)})
        (d / "perf-budgets.json").write_text("{}")
        self.assertEqual(self.run_tool(d).returncode, 1)
        d = self.tree({"a.json": (1, 1)})
        ci = d / ".github" / "workflows" / "ci.yml"
        ci.write_text(ci.read_text().replace("    timeout-minutes: 10\n", ""))
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("timeout-minutes", r.stdout + r.stderr)
        d = self.tree({"a.json": (1, 1)})
        ci = d / ".github" / "workflows" / "ci.yml"
        ci.write_text(ci.read_text().replace("- a.json", "- missing.json"))
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("missing.json", r.stdout + r.stderr)

    def test_the_timeout_is_the_mutants_jobs_not_another(self):
        # The job has 7 minutes (420 s); the lint job has 5 and another job 999.
        table = {"a.json": entry(10, 10)}
        d = self.tree({"a.json": (30, 1)}, table, headroom=1.0, timeout=7)  # 310 s fits 420, not the lint job's 300
        self.assertEqual(self.run_tool(d).returncode, 0)
        d = self.tree({"a.json": (50, 1)}, table, headroom=1.0, timeout=7)  # 510 s > 420, fits the other job's
        self.assertEqual(self.run_tool(d).returncode, 1)

    def test_the_suggested_n_may_land_exactly_on_the_limit(self):
        # 8 mutants: N=1 is (100 + 8 x 50) x 2 = 1000; N=2 is (100 + 4 x 50) x 2 = 600, exactly the limit.
        d = self.tree({"a.json": (8, 1)}, {"a.json": entry(100, 50)})
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("smallest N that fits: 2", r.stdout)

    def test_the_only_n_that_fits_may_be_m_itself(self):
        # 3 mutants: N=3 is (200 + 80) x 2 = 560; N=2 is (200 + 2 x 80) x 2 = 720.
        d = self.tree({"a.json": (3, 1)}, {"a.json": entry(200, 80)})
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("smallest N that fits: 3", r.stdout)

    def test_a_spec_listed_with_two_slice_counts_is_an_error(self):
        d = self.tree({"a.json": (10, 2)})
        ci = d / ".github" / "workflows" / "ci.yml"
        ci.write_text(ci.read_text().replace("a.json@2of2", "a.json@2of3"))
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("different slice counts", r.stdout)

    def test_a_matrix_spec_that_is_not_json_is_reported_as_unreadable(self):
        d = self.tree({"a.json": (10, 1)})
        (d / "tests" / "mutants" / "a.json").write_text("{not json")
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("not a readable mutation spec", r.stdout)

    def test_a_matrix_token_with_a_bad_slice_count_is_skipped_not_a_crash(self):
        for token in ("c.json@1of0", "c.json@0of2", "c.json@3of2"):
            with self.subTest(token=token):
                d = self.tree({"a.json": (10, 1), "c.json": (5, 1)}, {"c.json": entry(10, 1)})
                ci = d / ".github" / "workflows" / "ci.yml"
                ci.write_text(ci.read_text().replace("- c.json", "- " + token))
                r = self.run_tool(d)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertNotIn("Traceback", r.stderr)
                self.assertNotIn("c.json", r.stdout)

    def test_perf_budgets_that_is_not_an_object_is_an_error_without_a_traceback(self):
        d = self.tree({"a.json": (1, 1)})
        (d / "perf-budgets.json").write_text("[1, 2]")
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("perf-budgets.json", r.stdout)
        self.assertNotIn("Traceback", r.stderr)

    def test_the_bound_is_not_called_conservative(self):
        r = subprocess.run([sys.executable, str(SCRIPT), "--help"], capture_output=True, text=True)
        self.assertNotIn("conservative", r.stdout)
        self.assertIn("planning aid only", r.stdout)
        self.assertIn("no slower", r.stdout)  # the bound only holds for a spec no slower than the measured ones
        doc = (REPO / "docs" / "testing.md").read_text()
        self.assertNotIn("conservative", doc)
        self.assertIn("planning aid only", doc)
        ci = (REPO / ".github" / "workflows" / "ci.yml").read_text()
        self.assertNotIn("conservative", ci)
        self.assertIn("planning aid only", ci)

    def test_a_ci_with_no_spec_matrix_is_an_error(self):
        d = self.tree({})
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("no spec matrix", r.stdout)

    # Specs without an entry.
    def test_an_empty_table_lists_every_spec_as_needs_measuring_and_exits_0(self):
        d = self.tree({"a.json": (10, 1), "b.json": (100, 4)})
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(r.stdout.count("needs measuring"), 3)  # two specs and the summary count
        self.assertIn("a.json", r.stdout)
        self.assertIn("b.json", r.stdout)
        self.assertNotIn("OVER", r.stdout)

    def test_a_spec_without_an_entry_is_cleared_by_the_bound_from_the_table(self):
        # The bound: the table's largest baseline (20) and slowest mutant (10 s): (20 + 10 x 10) x 2 = 240.
        d = self.tree({"a.json": (10, 1), "b.json": (10, 1)}, {"a.json": entry(20, 10)})
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 0, r.stdout)
        line = [x for x in r.stdout.splitlines() if "b.json" in x][0]
        self.assertIn("cleared by bound", line)
        self.assertIn("(baseline 20 + ceil(10/1) x 10) x 2 = 240 s of 600 s", line)
        self.assertNotIn("needs measuring", line)

    def test_the_bound_takes_the_largest_baseline_and_the_slowest_mutant(self):
        # x: baseline 100, 1 s a mutant; y: baseline 5, 30 s a mutant. Bound: 100 and 30:
        # for 20 mutants (100 + 600) x 2 = 1400 > 600: needs measuring (the smallest of each, 5 and 1, would clear).
        table = {"x.json": entry(100, 1), "y.json": entry(5, 30)}
        d = self.tree({"x.json": (1, 1), "y.json": (1, 1), "c.json": (20, 1)}, table)
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 0, r.stdout)
        line = [x for x in r.stdout.splitlines() if "c.json" in x][0]
        self.assertIn("needs measuring", line)
        self.assertNotIn("cleared", line)

    def test_a_bound_exactly_at_the_limit_clears(self):
        # The bound (100 s, 50 s a mutant) for 4 mutants: (100 + 200) x 2 = 600, exactly the limit.
        d = self.tree({"x.json": (1, 1), "c.json": (4, 1)}, {"x.json": entry(100, 50)})
        r = self.run_tool(d)
        self.assertIn("cleared by bound", [x for x in r.stdout.splitlines() if "c.json" in x][0])
        d = self.tree({"x.json": (1, 1), "c.json": (5, 1)}, {"x.json": entry(100, 50)})
        self.assertIn("needs measuring", [x for x in self.run_tool(d).stdout.splitlines() if "c.json" in x][0])

    def test_the_bound_applies_the_slice_count_and_headroom(self):
        table = {"x.json": entry(100, 1), "y.json": entry(5, 30)}
        # 20 mutants in 4 slices: ceil = 5: (100 + 150) x 2 = 500 <= 600: cleared.
        d = self.tree({"x.json": (1, 1), "y.json": (1, 1), "c.json": (20, 4)}, table)
        r = self.run_tool(d)
        self.assertIn("cleared by bound", [x for x in r.stdout.splitlines() if "c.json" in x][0])
        d = self.tree({"x.json": (1, 1), "y.json": (1, 1), "c.json": (20, 4)}, table, headroom=2.5)  # 625 > 600
        r = self.run_tool(d)
        self.assertIn("needs measuring", [x for x in r.stdout.splitlines() if "c.json" in x][0])

    def test_a_spec_with_an_entry_is_not_judged_by_the_bound(self):
        table = {"x.json": entry(100, 1), "y.json": entry(5, 30)}
        d = self.tree({"x.json": (20, 1), "y.json": (1, 1)}, table)  # x alone: (100 + 20) x 2 = 240
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertNotIn("bound", [x for x in r.stdout.splitlines() if "x.json" in x][0])

    def test_strict_fails_on_needs_measuring_only(self):
        d = self.tree({"a.json": (10, 1)})
        self.assertEqual(self.run_tool(d).returncode, 0)
        r = self.run_tool(d, "--strict")
        self.assertEqual(r.returncode, 1)
        self.assertIn("needs measuring", r.stdout)
        self.assertNotIn("cleared by bound  ", r.stdout)  # no spec line; the summary names the count

    def test_strict_fails_on_cleared_by_bound_only(self):
        d = self.tree({"a.json": (10, 1), "b.json": (10, 1)}, {"a.json": entry(20, 10)})  # b is cleared by the bound
        r = self.run_tool(d, "--strict")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("cleared by bound  ", r.stdout)
        self.assertNotIn("needs measuring   ", r.stdout)

    def test_strict_passes_when_every_spec_has_an_entry_and_fits(self):
        d = self.tree({"a.json": (10, 1)}, {"a.json": entry(20, 10)})
        r = self.run_tool(d, "--strict")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("no measurement", r.stderr)

    def test_without_strict_cleared_by_bound_exits_0(self):
        d = self.tree({"a.json": (10, 1), "b.json": (10, 1)}, {"a.json": entry(20, 10)})
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("cleared by bound", r.stdout)
        self.assertNotIn("--strict", r.stderr)

    def test_strict_ends_on_a_stderr_line_with_the_count(self):
        table = {"a.json": entry(20, 10)}
        specs = {"a.json": (10, 1), "b.json": (10, 1), "c.json": (10, 1), "d.json": (1000, 1)}
        d = self.tree(specs, table)  # b and c cleared by bound, d needs measuring
        r = self.run_tool(d, "--strict")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(r.stderr.splitlines()[-1],
                         "mutant-budget: --strict: 3 specs have no measurement (1 needs measuring, 2 cleared by bound)")
        self.assertIn("summary: 4 specs, 1 ok, 2 cleared by bound, 1 needs measuring", r.stdout)
        d = self.tree({"a.json": (10, 1), "b.json": (10, 1)})  # no table: both need measuring
        self.assertEqual(self.run_tool(d, "--strict").stderr.splitlines()[-1],
                         "mutant-budget: --strict: 2 specs have no measurement (2 needs measuring, 0 cleared by bound)")

    def test_strict_count_line_is_singular_for_one_spec(self):
        d = self.tree({"a.json": (10, 1)})  # no table: one spec needs measuring
        self.assertEqual(self.run_tool(d, "--strict").stderr.splitlines()[-1],
                         "mutant-budget: --strict: 1 spec has no measurement (1 needs measuring, 0 cleared by bound)")

    # The table.
    def bad(self, table, *words):
        d = self.tree({"a.json": (10, 1)}, table)
        r = self.run_tool(d)
        self.assertEqual(r.returncode, 1, (table, r.stdout))
        for w in words:
            self.assertIn(w, r.stdout, table)
        self.assertNotIn("Traceback", r.stderr)

    def test_a_table_that_is_not_json_or_not_an_object_is_an_error(self):
        self.bad("{not json", "mutant-times.json")
        self.bad("[]", "mutant-times.json")
        d = self.tree({"a.json": (1, 1)})
        (d / "tests" / "mutant-times.json").unlink()
        self.assertEqual(self.run_tool(d).returncode, 1)

    def test_an_unknown_key_is_an_error(self):
        self.bad({"a.json": entry(extra=1)}, "a.json", "extra")

    def test_a_missing_key_is_an_error(self):
        for key in ("baseline_s", "per_mutant_s", "mutants_measured", "machine", "measured", "source"):
            e = entry()
            del e[key]
            self.bad({"a.json": e}, "a.json", key)

    def test_a_non_positive_or_non_number_figure_is_an_error(self):
        for key in ("baseline_s", "per_mutant_s"):
            for v in (0, -1, "3", None, True, 1e999):
                self.bad({"a.json": entry(**{key: v})}, "a.json", key)
        for v in (0, -1, 1.5, "3", True):
            self.bad({"a.json": entry(mutants_measured=v)}, "a.json", "mutants_measured")

    def test_a_bad_date_is_an_error(self):
        for v in ("2026-13-01", "2026-02-30", "12/07/2026", "2026-1-1", "", 20261207, "yesterday", "20261207"):
            self.bad({"a.json": entry(measured=v)}, "a.json", "measured")

    def test_an_entry_for_a_spec_that_does_not_exist_is_an_error(self):
        self.bad({"a.json": entry(), "gone.json": entry()}, "gone.json")

    def test_an_empty_source_is_an_error(self):
        self.bad({"a.json": entry(source="")}, "a.json", "source")

    def test_a_machine_that_names_a_host_ip_or_session_is_refused(self):
        for v in ("build.example.com", "box.example", "box.example laptop", "host.io", "192.0.2.5", "runner 198.51.100.20",
                  "fe80::1", "2001:db8::1", "2001:db8:0:0:0:0:0:1", "qq@zz", "ab-cd", "foo-bar laptop",
                  "laptop ef-gh", "qux-quux", "crew-gate-2", "ab-cd-2", "AB-CD", "Ab-cd laptop",
                  "alices-macbook-pro", "Alices-MacBook-Pro", "laptop/ab-cd", "ab-cd's laptop", "foo-bar:",
                  "laptop ab-cd.", "crew_gate_2", "crew\u2013gate", "crew\u2010gate", "crew\u2011gate", "crew\u2212gate",
                  "aa:bb:cc:dd:ee:ff", "AA-BB-CC-DD-EE-FF", "Alice's MacBook Pro", "alice\u2019s laptop",
                  "ubuntu-ab-cd", "ryzen-ab-cd", "macos-crew-gate", "self-hosted-ab-cd", "raspberry-pi-ab-cd",
                  "x86-64-ab-cd", "qq\uff20zz", "alice\u2018s laptop", "alice`s laptop", "the lab's", "Lab's", "dev-vm2", "build-host1", "web-server01", "a1-b2-c3-d4-e5-f6",
                  "", 5, None):
            with self.subTest(machine=v):
                self.bad({"a.json": entry(machine=v)}, "a.json", "machine")

    def test_a_plain_machine_class_is_accepted(self):
        for v in ("Apple-silicon laptop", "apple-silicon laptop", "x86-64 GitHub-hosted runner",
                  "ARM64 single-board computer", "x86-64 server, 8 cores, 3.5 GHz", "Linux VM v1.5",
                  "ubuntu-latest runner", "github-hosted runner", "quad-core", "dual-core", "macOS 14.x laptop",
                  "laptop (e.g. a 2020 model)", "container at 12:30:45 UTC", "ubuntu-22.04 runner",
                  "ubuntu-24.04-arm", "raspberry-pi", "apple-m2", "cortex-a72", "core-i7", "x86-64-v3", "ubuntu-latest-arm64", "six-core",
                  "eight-core", "bare-metal", "mac-mini", "aa:bb:cc:dd:ee:fff", "0aa:bb:cc:dd:ee:ff", "macos-14 runner", "windows-2022", "ubuntu-latest-arm", "self-hosted-runner",
                  "x86-64-v3", "m2-pro laptop", "i7-12700", "ryzen-7", "raspberry-pi-5"):
            with self.subTest(machine=v):
                d = self.tree({"a.json": (10, 1)}, {"a.json": entry(machine=v)})
                r = self.run_tool(d)
                self.assertEqual(r.returncode, 0, (v, r.stdout))

    def test_every_problem_is_reported_not_only_the_first(self):
        d = self.tree({"a.json": (10, 1)}, {"a.json": entry(baseline_s=0, measured="nope"), "gone.json": entry()})
        r = self.run_tool(d)
        for w in ("baseline_s", "measured", "gone.json"):
            self.assertIn(w, r.stdout)

    # Usage.
    def test_usage_errors_exit_2(self):
        d = self.tree({"a.json": (1, 1)})
        for args in (("--nope",), ("spec",), ("--strict", "--strict-ish")):
            self.assertEqual(self.run_tool(d, *args).returncode, 2, args)
        r = subprocess.run([sys.executable, str(SCRIPT), "--root"], capture_output=True, text=True)
        self.assertEqual(r.returncode, 2)

    def test_the_docstring_names_the_usage(self):
        r = subprocess.run([sys.executable, str(SCRIPT), "--help"], capture_output=True, text=True)
        self.assertIn("--strict", r.stdout)
        self.assertIn("lint-skills.py", r.stdout)
        self.assertIn("single word", r.stdout)  # a bare host name can't be told from a class word

    # The real repository.
    def test_the_real_repo_passes_and_every_matrix_spec_is_listed(self):
        r = subprocess.run([sys.executable, str(SCRIPT)], capture_output=True, text=True, cwd=REPO)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        listed = {}
        for line in r.stdout.splitlines():
            m = re.match(r"^(?:OK|OVER|needs measuring|cleared by bound)\s+([A-Za-z0-9_.-]+\.json): M=\d+ N=(\d+)", line)
            if m:
                listed[m.group(1)] = int(m.group(2))
        sliced = 0
        for line in (REPO / ".github" / "workflows" / "ci.yml").read_text().splitlines():
            m = re.match(r"^\s+- ([A-Za-z0-9_.-]+\.json)(@([0-9]+)of([0-9]+))?$", line)
            if m:
                self.assertIn(m.group(1), listed)  # a whole token, not a substring of the output
                if m.group(2):
                    sliced += 1
                    self.assertEqual(listed[m.group(1)], int(m.group(4)))
        self.assertGreater(sliced, 0)

if __name__ == "__main__":
    unittest.main()
