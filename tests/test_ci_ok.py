"""Tests for tools/ci-ok.py and check_ci_ok in tools/lint-skills.py.

main's ruleset requires a check named ci-ok. ci.yml's ci-ok job needs every other job, runs
always, and passes only if every needed job's result is "success", or "skipped" for a job
guarded off while the repo is private and only while it is, or off by the scope job's output
(draft fails; full allows its own guarded skips; there is no docs scope, so `docs` is an unknown
scope and fails) (tools/ci-ok.py). The lint
fails a workflow whose ci-ok job is missing, isn't run always, or leaves a job out of its needs,
so a new job can't skip the required check.
"""
import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
CI_OK = ROOT / "tools" / "ci-ok.py"


def ci_ok(results, private=None, workflow=None):
    env = {k: v for k, v in os.environ.items() if k not in ("PRIVATE", "WORKFLOW")}
    env["RESULTS"] = json.dumps(results) if not isinstance(results, str) else results
    if private is not None:
        env["PRIVATE"] = private
    if workflow is not None:
        d = pathlib.Path(tempfile.mkdtemp())
        (d / "ci.yml").write_text(workflow)
        env["WORKFLOW"] = str(d / "ci.yml")
    return subprocess.run([sys.executable, str(CI_OK)], env=env, capture_output=True, text=True)


def scope_job(scope="full", install="false", result="success"):
    """The scope job's entry in toJSON(needs)."""
    return {"result": result, "outputs": {"scope": scope, "install": install}}


# toJSON(needs): each needed job by name, with its result, and the scope job (a successful full
# scope unless the test passes scope=<an entry from scope_job()>, or scope=None to leave it out).
def needs(**results):
    out = {job: {"result": r, "outputs": {}} for job, r in results.items() if job != "scope"}
    entry = results["scope"] if "scope" in results else scope_job()
    if entry is not None:
        out["scope"] = entry
    return out


GUARDED = """jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - run: true
  macos:
    if: ${{ !github.event.repository.private }}
    runs-on: macos-latest
    steps:
      - run: true
"""


class CiOkScript(unittest.TestCase):
    def test_all_success_passes(self):
        self.assertEqual(ci_ok(needs(lint="success", tests="success")).returncode, 0)

    def test_any_failure_skip_or_cancel_fails_and_is_named(self):
        for bad in ("failure", "skipped", "cancelled", ""):
            out = ci_ok(needs(lint="success", tests=bad))
            self.assertEqual(out.returncode, 1, bad)
            self.assertIn(bad or "''", out.stdout + out.stderr)

    def test_no_results_fails(self):
        self.assertEqual(ci_ok([]).returncode, 1)

    def test_unreadable_results_fail(self):
        self.assertEqual(ci_ok("{not json").returncode, 1)
        # A dict whose keys read as results must not pass for a list of them.
        self.assertEqual(ci_ok('{"success": "success"}').returncode, 1)

    def test_needs_object_all_success_passes(self):
        self.assertEqual(ci_ok(needs(lint="success", macos="success"), "false", GUARDED).returncode, 0)

    def test_needs_object_failure_fails_and_names_the_job(self):
        out = ci_ok(needs(lint="failure", macos="success"), "false", GUARDED)
        self.assertEqual(out.returncode, 1)
        self.assertIn("lint", out.stdout)

    def test_a_guarded_job_skipped_on_a_private_repo_passes(self):
        out = ci_ok(needs(lint="success", macos="skipped"), "true", GUARDED)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("macos", out.stdout)

    def test_a_guarded_job_skipped_on_a_public_repo_fails(self):
        out = ci_ok(needs(lint="success", macos="skipped"), "false", GUARDED)
        self.assertEqual(out.returncode, 1, out.stdout)
        self.assertIn("macos", out.stdout)

    def test_a_skip_when_privacy_is_unknown_fails(self):
        self.assertEqual(ci_ok(needs(lint="success", macos="skipped"), None, GUARDED).returncode, 1)
        self.assertEqual(ci_ok(needs(lint="success", macos="skipped"), "", GUARDED).returncode, 1)

    def test_an_unguarded_job_skipped_on_a_private_repo_fails(self):
        out = ci_ok(needs(lint="skipped", macos="success"), "true", GUARDED)
        self.assertEqual(out.returncode, 1)
        self.assertIn("lint", out.stdout)

    def test_a_guarded_job_that_failed_or_was_cancelled_fails_even_when_private(self):
        for bad in ("failure", "cancelled"):
            self.assertEqual(ci_ok(needs(lint="success", macos=bad), "true", GUARDED).returncode, 1, bad)

    def test_a_skip_with_an_unreadable_workflow_fails(self):
        env = dict(os.environ, RESULTS=json.dumps(needs(lint="success", macos="skipped")), PRIVATE="true",
                   WORKFLOW="/nonexistent/ci.yml")
        out = subprocess.run([sys.executable, str(CI_OK)], env=env, capture_output=True, text=True)
        self.assertEqual(out.returncode, 1)

    def test_a_guarded_job_that_failed_fails_while_another_is_skipped(self):
        two = GUARDED + "  mutants:\n    if: ${{ !github.event.repository.private }}\n    runs-on: ubuntu-latest\n    steps:\n      - run: true\n"
        out = ci_ok(needs(lint="success", macos="skipped", mutants="failure"), "true", two)
        self.assertEqual(out.returncode, 1, out.stdout)
        self.assertIn("mutants", out.stdout)

    def test_results_that_are_neither_a_list_nor_an_object_fail(self):
        for bad in ('"success"', "1", "null"):
            self.assertEqual(ci_ok(bad).returncode, 1, bad)

    def test_a_list_of_results_never_allows_a_skip(self):
        self.assertEqual(ci_ok(["success", "skipped"], "true", GUARDED).returncode, 1)

    def test_a_needs_entry_without_a_result_fails(self):
        self.assertEqual(ci_ok(dict(needs(lint="success"), lint={"outputs": {}}), "false", GUARDED).returncode, 1)

    def test_the_real_ci_yml_lets_only_macos_mutants_and_lock_race_macos_skip_while_private(self):
        real = (ROOT / ".github" / "workflows" / "ci.yml").read_text()
        jobs = dict.fromkeys(["scrub", "lint", "install-mutants", "shell", "tests", "lock-race", "coverage", "bash32"], "success")
        private = {"mutants": "skipped", "macos": "skipped", "lock-race-macos": "skipped"}
        self.assertEqual(ci_ok(needs(**jobs, **private), "true", real).returncode, 0)
        self.assertEqual(ci_ok(needs(**jobs, **private), "false", real).returncode, 1)
        out = ci_ok(needs(**dict(jobs, bash32="skipped"), mutants="success", macos="success"), "true", real)
        self.assertEqual(out.returncode, 1)
        self.assertIn("bash32", out.stdout)

    def test_a_workflow_with_a_job_key_ci_ok_cannot_follow_fails_a_skip(self):
        out = ci_ok(needs(lint="success", macos="skipped"), "true", GUARDED + '  "odd":\n    runs-on: ubuntu-latest\n')
        self.assertEqual(out.returncode, 1, out.stdout + out.stderr)
        self.assertIn("can't follow", out.stdout)

    def test_the_guarded_jobs_in_the_real_ci_yml_are_exactly_macos_mutants_and_lock_race_macos(self):
        # Guarding another job means editing this test, so a reviewer sees it.
        import importlib.util
        spec = importlib.util.spec_from_file_location("ci_ok", CI_OK)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        self.assertEqual(mod.guarded_jobs(ROOT / ".github" / "workflows" / "ci.yml"), {"macos", "mutants", "lock-race-macos"})

    def test_missing_variable_fails(self):
        env = {k: v for k, v in os.environ.items() if k != "RESULTS"}
        self.assertEqual(subprocess.run([sys.executable, str(CI_OK)], env=env, capture_output=True).returncode, 1)


FULL_GUARD = "    if: ${{ needs.scope.outputs.scope == 'full' }}\n"
INSTALL_GUARD = "    if: ${{ needs.scope.outputs.install == 'true' }}\n"
PRIVATE_FULL_GUARD = "    if: ${{ !github.event.repository.private && needs.scope.outputs.scope == 'full' }}\n"


def job(name, guard=""):
    return f"  {name}:\n{guard}    runs-on: ubuntu-latest\n    steps:\n      - run: true\n"


# The shape of the real ci.yml: scrub, lint and shell always run, the rest follow the scope.
SCOPED = "jobs:\n" + "".join([
    job("scope"), job("scrub"), job("lint"), job("shell"), job("tests", FULL_GUARD),
    job("install-mutants", INSTALL_GUARD), job("mutants", PRIVATE_FULL_GUARD),
])
# What a docs-only run used to skip; with no docs scope these skips are allowed under no scope.
FORMER_DOCS_SKIPS = dict(tests="skipped", **{"install-mutants": "skipped"}, mutants="skipped")
ALWAYS = dict(scrub="success", lint="success")


class CiOkScope(unittest.TestCase):
    """The scope job's output, read from RESULTS: draft fails, docs is unknown and fails, full allows
    its own guarded skips."""

    def test_a_draft_fails_even_when_everything_ran(self):
        out = ci_ok(needs(**ALWAYS, tests="success", scope=scope_job("draft")), "false", SCOPED)
        self.assertEqual(out.returncode, 1, out.stdout)
        self.assertIn("ci-ok: draft: the full CI has not run (mark the PR ready)", out.stdout)

    def test_a_draft_fails_with_the_usual_skips(self):
        out = ci_ok(needs(**ALWAYS, shell="success", **FORMER_DOCS_SKIPS, scope=scope_job("draft", "false")), "true", SCOPED)
        self.assertEqual(out.returncode, 1, out.stdout)
        self.assertIn("draft", out.stdout)

    def test_docs_is_an_unknown_scope_and_fails(self):
        everything = dict(ALWAYS, shell="success", tests="success", mutants="success", **{"install-mutants": "success"})
        for jobs in (everything, dict(ALWAYS, shell="success", **FORMER_DOCS_SKIPS), dict(ALWAYS, shell="skipped", **FORMER_DOCS_SKIPS)):
            for private in ("true", "false"):
                for install in ("false", "true"):
                    out = ci_ok(needs(**jobs, scope=scope_job("docs", install)), private, SCOPED)
                    self.assertEqual(out.returncode, 1, (jobs, private, install))
                    self.assertIn("'docs'", out.stdout)

    def test_docs_is_refused_by_the_real_ci_yml_too(self):
        real = (ROOT / ".github" / "workflows" / "ci.yml").read_text()
        skipped = ["tests", "kcov-image", "kcov", "coverage-py", "coverage", "bash32", "install-mutants", "mutants", "macos"]
        base = dict.fromkeys(["scrub", "secrets", "lint", "shell"], "success")
        for private in ("true", "false"):
            out = ci_ok(needs(**base, **dict.fromkeys(skipped, "skipped"), scope=scope_job("docs")), private, real)
            self.assertEqual(out.returncode, 1, out.stdout)
            self.assertIn("'docs'", out.stdout)

    def test_the_shell_job_has_no_scope_guard_in_the_real_ci_yml_and_runs_on_a_full_scope(self):
        spec = importlib.util.spec_from_file_location("ci_ok", CI_OK)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        guards = mod.job_guards(ROOT / ".github" / "workflows" / "ci.yml")
        self.assertNotIn("shell", guards)
        self.assertNotIn("not-docs", guards.values())

    def test_a_skipped_unguarded_shell_fails_a_full_scope(self):
        jobs = dict(ALWAYS, shell="skipped", tests="success", mutants="success", **{"install-mutants": "success"})
        out = ci_ok(needs(**jobs, scope=scope_job("full", "true")), "false", SCOPED)
        self.assertEqual(out.returncode, 1, out.stdout)
        self.assertIn("shell", out.stdout)

    def test_a_not_docs_guard_is_no_longer_a_guard_that_allows_a_skip(self):
        old = SCOPED.replace(job("shell"), job("shell", "    if: ${{ needs.scope.outputs.scope != 'docs' }}\n"))
        jobs = dict(ALWAYS, shell="skipped", tests="success", mutants="success", **{"install-mutants": "success"})
        out = ci_ok(needs(**jobs, scope=scope_job("full", "true")), "false", old)
        self.assertEqual(out.returncode, 1, out.stdout)
        self.assertIn("shell", out.stdout)

    def test_full_passes_when_everything_succeeded(self):
        out = ci_ok(needs(**ALWAYS, tests="success", shell="success", mutants="success",
                          **{"install-mutants": "success"}, scope=scope_job("full", "true")), "false", SCOPED)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("full", out.stdout)

    def test_full_fails_when_tests_was_skipped(self):
        jobs = dict(ALWAYS, shell="success", mutants="success", tests="skipped", **{"install-mutants": "success"})
        out = ci_ok(needs(**jobs, scope=scope_job("full", "true")), "true", SCOPED)
        self.assertEqual(out.returncode, 1, out.stdout)
        self.assertIn("tests", out.stdout)

    def test_full_fails_when_shell_was_skipped(self):
        jobs = dict(ALWAYS, shell="skipped", tests="success", mutants="success", **{"install-mutants": "success"})
        self.assertEqual(ci_ok(needs(**jobs, scope=scope_job("full", "true")), "true", SCOPED).returncode, 1)

    def test_full_passes_with_install_mutants_skipped_when_install_is_false(self):
        jobs = dict(ALWAYS, shell="success", tests="success", mutants="skipped", **{"install-mutants": "skipped"})
        out = ci_ok(needs(**jobs, scope=scope_job("full", "false")), "true", SCOPED)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("install-mutants", out.stdout)

    def test_full_fails_with_install_mutants_skipped_when_install_is_true(self):
        jobs = dict(ALWAYS, shell="success", tests="success", mutants="skipped", **{"install-mutants": "skipped"})
        out = ci_ok(needs(**jobs, scope=scope_job("full", "true")), "true", SCOPED)
        self.assertEqual(out.returncode, 1, out.stdout)
        self.assertIn("install-mutants", out.stdout)

    def test_full_fails_with_install_mutants_skipped_when_install_is_not_false(self):
        jobs = dict(ALWAYS, shell="success", tests="success", mutants="skipped", **{"install-mutants": "skipped"})
        for install in ("", "yes", "False", None):
            entry = {"result": "success", "outputs": {"scope": "full"} if install is None
                     else {"scope": "full", "install": install}}
            self.assertEqual(ci_ok(needs(**jobs, scope=entry), "true", SCOPED).returncode, 1, install)

    def test_full_lets_the_private_and_full_job_skip_only_while_private(self):
        jobs = dict(ALWAYS, shell="success", tests="success", mutants="skipped", **{"install-mutants": "success"})
        self.assertEqual(ci_ok(needs(**jobs, scope=scope_job("full", "true")), "true", SCOPED).returncode, 0)
        for private in ("false", "", None):
            out = ci_ok(needs(**jobs, scope=scope_job("full", "true")), private, SCOPED)
            self.assertEqual(out.returncode, 1, private)
            self.assertIn("mutants", out.stdout)

    def test_a_missing_scope_fails(self):
        out = ci_ok(needs(**ALWAYS, tests="success", scope=None), "false", SCOPED)
        self.assertEqual(out.returncode, 1, out.stdout)
        self.assertIn("scope", out.stdout)

    def test_a_scope_that_did_not_succeed_fails(self):
        for result in ("failure", "skipped", "cancelled", ""):
            out = ci_ok(needs(**ALWAYS, tests="success", scope=scope_job("full", "false", result)), "false", SCOPED)
            self.assertEqual(out.returncode, 1, result)
            self.assertIn("scope", out.stdout)

    def test_a_failed_scope_fails_whatever_it_claims(self):
        out = ci_ok(needs(**ALWAYS, shell="success", **FORMER_DOCS_SKIPS, scope=scope_job("full", "false", "failure")),
                    "true", SCOPED)
        self.assertEqual(out.returncode, 1, out.stdout)

    def test_an_unknown_or_empty_scope_output_fails(self):
        for value in ("everything", "", "Full", "docs", "DOCS", "docs ", None, True, 1):
            entry = {"result": "success", "outputs": {"scope": value, "install": "false"}}
            out = ci_ok(needs(**ALWAYS, tests="success", scope=entry), "false", SCOPED)
            self.assertEqual(out.returncode, 1, repr(value))

    def test_a_scope_without_the_scope_output_fails(self):
        for entry in ({"result": "success"}, {"result": "success", "outputs": {}},
                      {"result": "success", "outputs": {"install": "false"}}, {"result": "success", "outputs": None},
                      {"result": "success", "outputs": ["full"]}):
            out = ci_ok(needs(**ALWAYS, tests="success", scope=entry), "false", SCOPED)
            self.assertEqual(out.returncode, 1, entry)

    def test_a_results_object_with_only_the_scope_job_fails(self):
        self.assertEqual(ci_ok(needs(), "false", SCOPED).returncode, 1)

    def test_a_plain_list_cannot_carry_the_scope_and_fails(self):
        out = ci_ok(["success", "success", "success"], "false", SCOPED)
        self.assertEqual(out.returncode, 1, out.stdout)
        self.assertIn("scope", out.stdout)

    def test_the_pass_line_names_the_scope_and_the_skipped_jobs(self):
        jobs = dict(ALWAYS, shell="success", tests="success", mutants="skipped", **{"install-mutants": "skipped"})
        out = ci_ok(needs(**jobs, scope=scope_job("full", "false")), "true", SCOPED)
        self.assertEqual(out.returncode, 0, out.stdout)
        self.assertRegex(out.stdout, r"scope:? full")
        self.assertIn("skipped", out.stdout)

    def test_the_real_ci_yml_full_scope_skips_only_install_and_private_jobs(self):
        real = (ROOT / ".github" / "workflows" / "ci.yml").read_text()
        ran = ["scrub", "secrets", "lint", "tests", "kcov-image", "kcov", "coverage-py", "coverage", "bash32", "shell"]
        jobs = dict.fromkeys(ran, "success")
        skips = {"install-mutants": "skipped", "mutants": "skipped", "macos": "skipped"}
        self.assertEqual(ci_ok(needs(**jobs, **skips, scope=scope_job("full", "false")), "true", real).returncode, 0)
        self.assertEqual(ci_ok(needs(**jobs, **skips, scope=scope_job("full", "true")), "true", real).returncode, 1)
        self.assertEqual(ci_ok(needs(**jobs, **skips, scope=scope_job("full", "false")), "false", real).returncode, 1)
        for name in ran:
            out = ci_ok(needs(**dict(jobs, **{name: "skipped"}), **skips, scope=scope_job("full", "false")), "true", real)
            self.assertEqual(out.returncode, 1, name)


class TextCheckStep(unittest.TestCase):
    """The lint job reads the pull request texts and commit messages (tools/lint-pr-text.py) and
    checks the tree (tools/lint-internal-text.py)."""

    def test_the_tree_step_runs_in_the_lint_job(self):
        self.assertIn("        run: python3 -I tools/lint-internal-text.py", self.lint)

    def test_the_tree_step_has_no_condition_of_its_own(self):
        at = self.lint.index("        run: python3 -I tools/lint-internal-text.py")
        self.assertTrue(self.lint[at - 1].startswith("      - name: "), self.lint[at - 1])
        self.assertFalse(self.lint[at + 1].startswith("        "), self.lint[at + 1])

    def setUp(self):
        self.text = (ROOT / ".github" / "workflows" / "ci.yml").read_text()
        lines = self.text.split("\n")
        first = lines.index("  lint:")
        end = next(i for i in range(first + 1, len(lines)) if lines[i][:2] == "  " and lines[i][2:3].strip())
        self.lint = lines[first:end]

    def test_the_step_runs_in_the_lint_job(self):
        self.assertIn("        run: python3 -I tools/lint-pr-text.py", self.lint)

    def test_the_step_has_no_condition_of_its_own(self):
        at = self.lint.index("        run: python3 -I tools/lint-pr-text.py")
        self.assertTrue(self.lint[at - 1].startswith("      - name: "), self.lint[at - 1])
        self.assertFalse(self.lint[at + 1].startswith("        "), self.lint[at + 1])
        self.assertEqual([l for l in self.lint if l.lstrip().startswith(("if:", "continue-on-error:"))], [])

    def test_the_job_fetches_the_whole_history_without_keeping_credentials(self):
        self.assertIn("          fetch-depth: 0", self.lint)
        self.assertIn("          persist-credentials: false", self.lint)

    def test_no_pull_request_text_is_written_into_the_workflow(self):
        text = self.text
        for field in ("draft", "base.sha", "head.sha"):   # a flag and two commit ids: nobody writes them
            text = text.replace("${{ github.event.pull_request." + field + " }}", "")
        for word in ("github.event.pull_request", "github.event.head_commit", "github.event.commits",
                     "github.head_ref", "  pull_request_target:", "secrets."):
            self.assertNotIn(word, text)

    def test_the_token_stays_read_only(self):
        self.assertIn("\npermissions:\n  contents: read\n\n", self.text)
        self.assertEqual(self.text.count("permissions:"), 1)


def load_lint():
    spec = importlib.util.spec_from_file_location("lint_skills", ROOT / "tools" / "lint-skills.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


GOOD = """jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - run: true
  tests:
    runs-on: ubuntu-latest
    steps:
      - run: true
  ci-ok:
    name: ci-ok
    if: always()
    needs: [lint, tests]
    runs-on: ubuntu-latest
    steps:
      - run: true
"""


class CheckCiOk(unittest.TestCase):
    def check(self, ci):
        lint = load_lint()
        root = pathlib.Path(tempfile.mkdtemp())
        (root / ".github" / "workflows").mkdir(parents=True)
        (root / ".github" / "workflows" / "ci.yml").write_text(ci)
        lint.ROOT = root
        lint.errors.clear()
        lint.check_ci_ok()
        return lint.errors

    def test_every_job_needed_passes(self):
        self.assertEqual(self.check(GOOD), [])

    def test_trigger_keys_under_on_are_not_jobs(self):
        self.assertEqual(self.check("on:\n  push:\n    branches: [main]\n  pull_request:\n\n" + GOOD), [])

    def test_a_block_list_of_needs_passes(self):
        self.assertEqual(self.check(GOOD.replace("needs: [lint, tests]", "needs:\n      - lint\n      - tests")), [])

    def test_a_job_left_out_of_needs_fails_and_is_named(self):
        errs = self.check(GOOD.replace("needs: [lint, tests]", "needs: [lint]"))
        self.assertTrue(any("tests" in e for e in errs), errs)

    def test_needs_naming_a_missing_job_fails(self):
        errs = self.check(GOOD.replace("needs: [lint, tests]", "needs: [lint, tests, gone]"))
        self.assertTrue(any("gone" in e for e in errs), errs)

    def test_without_if_always_fails(self):
        errs = self.check(GOOD.replace("    if: always()\n", ""))
        self.assertTrue(any("always()" in e for e in errs), errs)

    def test_a_check_name_other_than_ci_ok_fails(self):
        errs = self.check(GOOD.replace("    name: ci-ok\n", "    name: all green\n"))
        self.assertTrue(any("name" in e for e in errs), errs)

    def test_a_job_key_with_a_comment_or_quotes_still_counts(self):
        extra = "  sneaky:  # added later\n    runs-on: ubuntu-latest\n    steps:\n      - run: exit 1\n" \
                "  \"quoted\":\n    runs-on: ubuntu-latest\n    steps:\n      - run: exit 1\n"
        errs = self.check(GOOD.replace("  ci-ok:", extra + "  ci-ok:"))
        self.assertTrue(any("sneaky" in e for e in errs), errs)
        self.assertTrue(any("quoted" in e for e in errs), errs)

    def test_a_job_line_the_lint_cannot_read_fails(self):
        errs = self.check(GOOD.replace("  ci-ok:", "  {weird: job}\n  ci-ok:"))
        self.assertTrue(any("can't follow" in e for e in errs), errs)

    def test_a_job_key_the_lint_cannot_follow_fails(self):
        # A quoted key is a job (test above); an anchor or a flow mapping isn't followed.
        for key in ("odd: &anchor", "odd: {runs-on: ubuntu-latest}"):
            errs = self.check(GOOD.replace("  ci-ok:\n", f"  {key}\n    runs-on: ubuntu-latest\n  ci-ok:\n"))
            self.assertTrue(any("can't follow" in e for e in errs), (key, errs))

    def test_a_comment_at_the_job_key_indent_is_fine(self):
        self.assertEqual(self.check(GOOD.replace("  ci-ok:\n", "  # the required check\n  ci-ok:\n")), [])

    def test_no_ci_ok_job_fails(self):
        self.assertTrue(self.check(GOOD.split("  ci-ok:")[0]))


if __name__ == "__main__":
    unittest.main()
