"""Tests for tools/check-workflows.py: GitHub-hosted runners only, no pull_request_target,
every action pinned to a full commit SHA, and every macOS job guarded off on a private repo."""
import pathlib
import subprocess
import sys
import tempfile
import textwrap
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "tools" / "check-workflows.py"
SHA = ("0123456789abcdef" * 3)[:40]  # a well-formed commit SHA, built so no hex literal sits here

GOOD = f"""
name: ci
on:
  push:
    branches: [main]
  pull_request:
    types: [opened, synchronize, reopened, ready_for_review]
permissions:
  contents: read
jobs:
  a:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@{SHA} # v7.0.1
      - uses: ./.github/actions/local
      - uses: docker://alpine@sha256:{"a" * 64}
      - run: echo hi
  b:
    if: ${{{{ !github.event.repository.private }}}}
    runs-on: ${{{{ matrix.os }}}}
    strategy:
      matrix:
        os: [ubuntu-24.04, macos-14, windows-2022]
    steps:
      - uses: "actions/setup-python@{SHA}"
  c:
    runs-on:
      - ubuntu-24.04-arm
    steps:
      - run: true
"""


PR_TYPES = "    types: [opened, synchronize, reopened, ready_for_review]\n"
TRIGGERS = f"on:\n  push:\n    branches: [main]\n  pull_request:\n{PR_TYPES}"
assert TRIGGERS in GOOD


class CheckWorkflows(unittest.TestCase):
    def run_on(self, text, name="ci.yml"):
        d = pathlib.Path(tempfile.mkdtemp())
        f = d / name
        f.write_text(textwrap.dedent(text))
        return subprocess.run([sys.executable, str(SCRIPT), str(f)], capture_output=True, text=True)

    def assertFails(self, text, needle):
        r = self.run_on(text)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn(needle, r.stdout)

    def test_good_workflow_passes(self):
        r = self.run_on(GOOD)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_self_hosted_label_fails(self):
        self.assertFails(GOOD.replace("runs-on: ubuntu-24.04", "runs-on: self-hosted"), "runs-on")

    def test_self_hosted_in_a_flow_list_fails(self):
        self.assertFails(GOOD.replace("runs-on: ubuntu-24.04", "runs-on: [self-hosted, linux]"), "self-hosted")

    def test_self_hosted_in_a_block_list_fails(self):
        self.assertFails(GOOD.replace("- ubuntu-24.04-arm", "- self-hosted"), "self-hosted")

    def test_custom_label_fails(self):
        self.assertFails(GOOD.replace("runs-on: ubuntu-24.04", "runs-on: my-big-box"), "my-big-box")

    def test_runner_group_fails(self):
        self.assertFails(GOOD.replace("runs-on: ubuntu-24.04", "runs-on:\n      group: private"), "group")

    def test_inline_runner_group_fails(self):
        self.assertFails(GOOD.replace("runs-on: ubuntu-24.04", "runs-on: { group: private, labels: big }"), "group")

    def test_matrix_value_that_is_self_hosted_fails(self):
        self.assertFails(GOOD.replace("windows-2022", "self-hosted"), "self-hosted")

    def test_matrix_include_value_is_checked(self):
        text = GOOD.replace("        os: [ubuntu-24.04, macos-14, windows-2022]",
                            "        include:\n          - os: ubuntu-24.04\n          - os: build-farm")
        self.assertFails(text, "build-farm")

    def test_unresolvable_expression_is_refused(self):
        self.assertFails(GOOD.replace("runs-on: ubuntu-24.04", "runs-on: ${{ inputs.runner }}"), "resolve")

    def test_pull_request_target_fails_in_every_form(self):
        self.assertFails(GOOD.replace("  pull_request:", "  pull_request_target:"), "pull_request_target")
        self.assertFails(GOOD.replace(TRIGGERS, "on: [push, pull_request_target]\n"), "pull_request_target")
        self.assertFails(GOOD.replace(TRIGGERS, "on: pull_request_target\n"), "pull_request_target")

    def test_pull_request_target_in_a_comment_or_run_is_fine(self):
        text = GOOD.replace("      - run: echo hi", "      - run: echo pull_request_target  # not a trigger")
        self.assertEqual(self.run_on(text).returncode, 0)

    def test_tag_ref_fails(self):
        self.assertFails(GOOD.replace(f"actions/checkout@{SHA}", "actions/checkout@v4"), "SHA")

    def test_branch_ref_fails(self):
        self.assertFails(GOOD.replace(f"actions/checkout@{SHA}", "actions/checkout@main"), "SHA")

    def test_short_sha_fails(self):
        self.assertFails(GOOD.replace(f"actions/checkout@{SHA}", f"actions/checkout@{SHA[:12]}"), "SHA")

    def test_reusable_workflow_must_be_pinned(self):
        text = GOOD + "  d:\n    uses: org/repo/.github/workflows/x.yml@main\n"
        self.assertFails(text, "SHA")

    def test_docker_tag_fails(self):
        self.assertFails(GOOD.replace(f"docker://alpine@sha256:{'a' * 64}", "docker://alpine:3"), "digest")

    def test_reports_file_and_line(self):
        r = self.run_on(GOOD.replace(f"actions/checkout@{SHA}", "actions/checkout@v4"))
        self.assertRegex(r.stdout, r"ci\.yml:\d+:")

    MAC = """
        on:
          pull_request:
            types: [opened, synchronize, reopened, ready_for_review]
        jobs:
          linux:
            runs-on: ubuntu-24.04
            steps:
              - run: true
          mac:
            runs-on: macos-15
            steps:
              - run: true
    """
    GUARD = "    if: ${{ !github.event.repository.private }}\n"

    def guard(self, text, job="mac", line=GUARD):
        return textwrap.dedent(text).replace(f"\n  {job}:\n", f"\n  {job}:\n{line}", 1)

    def test_macos_job_without_the_private_guard_fails(self):
        self.assertFails(self.MAC, "github.event.repository.private")

    def test_macos_job_with_the_private_guard_passes(self):
        r = self.run_on(self.guard(self.MAC))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_quoted_guard_passes(self):
        r = self.run_on(self.guard(self.MAC, line="    if: \"${{ !github.event.repository.private }}\"\n"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_guard_on_another_job_does_not_count(self):
        self.assertFails(self.guard(self.MAC, job="linux"), "github.event.repository.private")

    def test_guard_on_a_step_does_not_count(self):
        text = self.MAC.replace("        runs-on: macos-15\n            steps:\n              - run: true",
                                "        runs-on: macos-15\n            steps:\n              - run: true\n                if: ${{ !github.event.repository.private }}")
        self.assertIn("    if:", text)
        self.assertFails(text, "github.event.repository.private")

    def test_a_different_condition_does_not_count(self):
        self.assertFails(self.guard(self.MAC, line="    if: ${{ github.event.repository.private }}\n"),
                         "github.event.repository.private")

    def test_macos_from_a_matrix_without_the_guard_fails(self):
        self.assertFails(GOOD.replace("    if: ${{ !github.event.repository.private }}\n", ""), "macos-14")

    def test_macos_in_a_block_list_without_the_guard_fails(self):
        self.assertFails(self.MAC.replace("runs-on: macos-15", "runs-on:\n              - macos-14"), "macos-14")

    def test_linux_job_needs_no_guard(self):
        r = self.run_on(self.guard(self.MAC))
        self.assertNotIn("linux", r.stdout)

    def test_guarded_jobs_lists_jobs_by_name(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("check_workflows", SCRIPT)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        lines = textwrap.dedent(self.guard(self.MAC)).splitlines()
        self.assertEqual(mod.guarded_jobs(lines), {"mac"})

    def test_a_job_key_the_lint_cannot_follow_is_reported(self):
        for key in ('"mac-arm":', "mac-arm: &linux", "mac-arm: {runs-on: macos-14}"):
            text = self.guard(self.MAC) + f"  {key}\n" + ("" if "{" in key else "    runs-on: macos-14\n    steps:\n      - run: true\n")
            self.assertFails(text, "can't follow")

    def test_guarded_jobs_refuses_a_job_key_it_cannot_follow(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("check_workflows", SCRIPT)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        lines = (textwrap.dedent(self.guard(self.MAC)) + '  "x":\n    runs-on: ubuntu-24.04\n').splitlines()
        with self.assertRaises(ValueError):
            mod.guarded_jobs(lines)

    def test_a_flow_mapping_in_a_matrix_is_reported(self):
        for item in ("          - {os: macos-14}", "        include: [{os: macos-14}]"):
            text = GOOD.replace("        os: [ubuntu-24.04, macos-14, windows-2022]",
                                "        os: [ubuntu-24.04]\n" + ("        include:\n" + item if item.startswith("          -") else item))
            self.assertFails(text, "can't follow")

    def test_floating_ubuntu_label_fails_naming_file_and_line(self):
        r = self.run_on(GOOD.replace("runs-on: ubuntu-24.04\n", "runs-on: ubuntu-latest\n", 1))
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertRegex(r.stdout, r"ci\.yml:\d+: .*ubuntu-latest.*pin")

    def test_floating_macos_label_fails_even_when_guarded(self):
        self.assertFails(self.guard(self.MAC).replace("macos-15", "macos-latest"), "macos-latest")

    def test_floating_windows_label_fails(self):
        self.assertFails(GOOD.replace("runs-on: ubuntu-24.04", "runs-on: windows-latest", 1), "windows-latest")

    def test_floating_larger_runner_labels_fail(self):
        for label in ("macos-latest-large", "macos-latest-xlarge", "ubuntu-latest-8-cores"):
            text = self.guard(self.MAC).replace("macos-15", label)
            self.assertFails(text, label)

    def test_floating_label_is_matched_without_regard_to_case(self):
        for label in ("ubuntu-LATEST", "ubuntu-Latest"):
            self.assertFails(GOOD.replace("runs-on: ubuntu-24.04", f"runs-on: {label}", 1), label)

    def test_the_suggestion_names_the_repos_pins_not_an_older_image(self):
        r = self.run_on(GOOD.replace("runs-on: ubuntu-24.04", "runs-on: ubuntu-latest", 1))
        self.assertIn("macos-26", r.stdout)
        self.assertIn("ubuntu-26.04", r.stdout)
        self.assertNotIn("macos-15", r.stdout)
        self.assertNotIn("ubuntu-24.04", r.stdout)

    def test_the_real_workflows_run_on_the_pinned_images(self):
        import re
        root = SCRIPT.parent.parent / ".github" / "workflows"
        labels = {m.group(1) for f in root.glob("*.yml")
                  for m in re.finditer(r"^\s*runs-on:\s*(\S+)\s*$", f.read_text(), re.M)}
        self.assertEqual(labels, {"ubuntu-26.04", "macos-26"})

    def test_a_label_that_only_contains_latest_is_not_floating(self):
        r = self.run_on(GOOD.replace("runs-on: ubuntu-24.04", "runs-on: ubuntu-24.04-latestish", 1))
        self.assertNotIn("floating", r.stdout)

    def test_floating_label_in_a_flow_list_fails(self):
        self.assertFails(GOOD.replace("runs-on: ubuntu-24.04", "runs-on: [ubuntu-latest]", 1), "ubuntu-latest")

    def test_floating_label_in_a_block_list_fails(self):
        self.assertFails(GOOD.replace("- ubuntu-24.04-arm", "- ubuntu-latest"), "ubuntu-latest")

    def test_floating_label_in_a_matrix_fails(self):
        self.assertFails(GOOD.replace("windows-2022", "ubuntu-latest"), "ubuntu-latest")

    def test_a_pinned_label_passes(self):
        r = self.run_on(GOOD.replace("runs-on: ubuntu-24.04", "runs-on: ubuntu-22.04", 1))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_the_real_workflows_pass(self):
        root = SCRIPT.parent.parent
        r = subprocess.run([sys.executable, str(SCRIPT)], cwd=root, capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_default_scans_github_workflows(self):
        d = pathlib.Path(tempfile.mkdtemp())
        (d / ".github" / "workflows").mkdir(parents=True)
        (d / ".github" / "workflows" / "x.yaml").write_text(textwrap.dedent(GOOD).replace("ubuntu-24.04", "self-hosted", 1))
        r = subprocess.run([sys.executable, str(SCRIPT)], cwd=d, capture_output=True, text=True)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)

    # ci-ok is a required check, so it must report on every pull request: a workflow-level filter
    # on pull_request would stop it, and without ready_for_review a draft's ci-ok would stay red.
    def pr(self, body):
        return GOOD.replace(PR_TYPES, body)

    def test_a_filter_on_the_pull_request_trigger_fails(self):
        for key in ("paths", "paths-ignore", "branches-ignore"):
            self.assertFails(self.pr(PR_TYPES + f"    {key}: ['docs/**']\n"), key)
            self.assertFails(self.pr(PR_TYPES + f"    {key}:\n      - 'docs/**'\n"), key)
            self.assertFails(self.pr(f"    {key}: ['docs/**']\n" + PR_TYPES), key)

    def test_a_filter_on_the_push_trigger_is_fine(self):
        text = GOOD.replace("    branches: [main]\n", "    branches: [main]\n    paths: ['x/**']\n    paths-ignore: ['y/**']\n", 1)
        self.assertEqual(self.run_on(text).returncode, 0)

    def test_a_branches_list_on_pull_request_is_fine(self):
        self.assertEqual(self.run_on(self.pr(PR_TYPES + "    branches: [main]\n")).returncode, 0)

    def test_types_that_omit_ready_for_review_fail(self):
        self.assertFails(self.pr("    types: [opened, synchronize, reopened]\n"), "ready_for_review")
        self.assertFails(self.pr("    types:\n      - opened\n      - synchronize\n"), "ready_for_review")

    def test_no_types_on_pull_request_fails(self):
        self.assertFails(self.pr(""), "ready_for_review")

    def test_types_as_a_block_list_with_ready_for_review_pass(self):
        r = self.run_on(self.pr("    types:\n      - opened\n      - ready_for_review\n"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_a_pull_request_trigger_written_inline_fails(self):
        for on in ("on: [push, pull_request]\n", "on: pull_request\n", "on: [pull_request]\n",
                   "on:\n  push:\n  pull_request: {types: [ready_for_review]}\n"):
            self.assertFails(GOOD.replace(TRIGGERS, on), "ready_for_review")

    def test_a_workflow_without_pull_request_needs_no_types(self):
        text = GOOD.replace(TRIGGERS, "on:\n  push:\n    branches: [main]\n")
        self.assertEqual(self.run_on(text).returncode, 0)

    def test_the_real_ci_yml_passes_and_has_the_trigger_types(self):
        real = pathlib.Path(__file__).resolve().parent.parent / ".github" / "workflows" / "ci.yml"
        r = subprocess.run([sys.executable, str(SCRIPT), str(real)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("ready_for_review", real.read_text())

    SCOPE_GUARDS = {
        "full": "if: ${{ needs.scope.outputs.scope == 'full' }}",
        "install": "if: ${{ needs.scope.outputs.install == 'true' }}",
        "private-full": "if: ${{ !github.event.repository.private && needs.scope.outputs.scope == 'full' }}",
        "private": "if: ${{ !github.event.repository.private }}",
    }

    def load(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("check_workflows", SCRIPT)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def test_job_guards_names_each_job_with_its_guard_form(self):
        text = "jobs:\n"
        for kind, line in self.SCOPE_GUARDS.items():
            text += f"  job-{kind}:\n    {line}\n    runs-on: ubuntu-latest\n    steps:\n      - run: true\n"
        text += "  plain:\n    runs-on: ubuntu-latest\n    steps:\n      - run: true\n"
        text += "  stepif:\n    runs-on: ubuntu-latest\n    steps:\n      - run: true\n        " + \
                self.SCOPE_GUARDS["full"] + "\n"
        text += "  other:\n    if: ${{ needs.scope.outputs.scope == 'docs' }}\n    runs-on: ubuntu-latest\n"
        text += "  quoted:\n    if: \"${{ needs.scope.outputs.scope == 'full' }}\"\n    runs-on: ubuntu-latest\n"
        # The docs scope is gone: the not-docs form is no guard at all.
        text += "  notdocs:\n    if: ${{ needs.scope.outputs.scope != 'docs' }}\n    runs-on: ubuntu-latest\n"
        got = self.load().job_guards(text.splitlines())
        self.assertEqual(got, {f"job-{k}": k for k in self.SCOPE_GUARDS} | {"quoted": "full"})

    def test_job_guards_refuses_a_job_key_it_cannot_follow(self):
        with self.assertRaises(ValueError):
            self.load().job_guards(["jobs:", '  "x":', "    runs-on: ubuntu-latest"])

    def test_guarded_jobs_still_means_the_private_guard_and_the_private_and_full_guard(self):
        text = "jobs:\n"
        for kind, line in self.SCOPE_GUARDS.items():
            text += f"  job-{kind}:\n    {line}\n    runs-on: ubuntu-latest\n"
        self.assertEqual(self.load().guarded_jobs(text.splitlines()), {"job-private"})

    def test_macos_with_the_private_and_full_guard_passes(self):
        line = "    " + self.SCOPE_GUARDS["private-full"] + "\n"
        r = self.run_on(self.guard(self.MAC, line=line))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_macos_with_only_a_scope_guard_fails(self):
        for kind in ("full", "install"):
            self.assertFails(self.guard(self.MAC, line="    " + self.SCOPE_GUARDS[kind] + "\n"),
                             "github.event.repository.private")

    # The scope job decides what a pull request runs, so a pull request must not decide it for itself:
    # the job runs the BASE commit's tools/ci-scope.py (git show into $RUNNER_TEMP, then python3 -I).
    BASE_RUN = ('git show "$BASE:tools/ci-scope.py" > "$RUNNER_TEMP/ci-scope.py"\n'
                '          python3 -I "$RUNNER_TEMP/ci-scope.py"\n')
    BASE_COPY = "base commit's copy"

    def scoped(self, run=BASE_RUN, extra_step=""):
        job = ("  scope:\n    runs-on: ubuntu-26.04\n    steps:\n"
               f"      - uses: actions/checkout@{SHA}\n"
               "      - name: scope and install (tools/ci-scope.py)\n"
               "        id: scope\n"
               "        # tools/ci-scope.py: the base's copy runs, never this checkout's\n"
               f"        run: |\n          {run}{extra_step}")
        return GOOD + job

    def test_a_scope_job_that_runs_the_base_commits_copy_passes(self):
        r = self.run_on(self.scoped())
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_a_scope_job_that_runs_the_checkouts_copy_fails(self):
        for cmd in ("python3 tools/ci-scope.py", "python3 -I tools/ci-scope.py", "python3 ./tools/ci-scope.py",
                    "./tools/ci-scope.py", 'python3 "tools/ci-scope.py"', "bash -c 'python3 tools/ci-scope.py'"):
            self.assertFails(self.scoped(cmd + "\n"), self.BASE_COPY)

    def test_a_scope_job_that_runs_the_checkouts_copy_after_the_base_copy_fails(self):
        self.assertFails(self.scoped(extra_step="          python3 tools/ci-scope.py\n"), self.BASE_COPY)

    def test_the_checkouts_copy_run_in_any_other_job_fails_too(self):
        text = self.scoped().replace("      - run: echo hi\n", "      - run: python3 tools/ci-scope.py\n", 1)
        self.assertIn("python3 tools/ci-scope.py", text)
        self.assertFails(text, self.BASE_COPY)

    def test_a_scope_job_without_git_show_of_the_base_copy_fails(self):
        for cmd in ('python3 -I "$RUNNER_TEMP/ci-scope.py"\n',
                    'git show "HEAD:tools/ci-scope.py" > "$RUNNER_TEMP/ci-scope.py"\n'
                    '          python3 -I "$RUNNER_TEMP/ci-scope.py"\n',
                    'git show "$BASE:tools/other.py" > "$RUNNER_TEMP/ci-scope.py"\n'
                    '          python3 -I "$RUNNER_TEMP/ci-scope.py"\n',
                    'git show "$BASE:tools/ci-scope.py" > "$RUNNER_TEMP/ci-scope.py"\n'):
            self.assertFails(self.scoped(cmd), self.BASE_COPY)

    def test_a_scope_job_that_runs_the_copy_without_dash_i_fails(self):
        run = 'git show "$BASE:tools/ci-scope.py" > "$RUNNER_TEMP/ci-scope.py"\n          python3 "$RUNNER_TEMP/ci-scope.py"\n'
        self.assertFails(self.scoped(run), "-I")

    def test_the_scope_job_findings_name_the_file_and_a_line(self):
        r = self.run_on(self.scoped("python3 tools/ci-scope.py\n"))
        self.assertRegex(r.stdout, r"ci\.yml:\d+:")

    def test_a_comment_or_step_name_naming_the_script_is_fine(self):
        self.assertIn("# tools/ci-scope.py", self.scoped())
        self.assertIn("name: scope and install (tools/ci-scope.py)", self.scoped())
        self.assertEqual(self.run_on(self.scoped()).returncode, 0)

    def test_a_workflow_with_no_scope_job_and_no_script_needs_nothing(self):
        self.assertEqual(self.run_on(GOOD).returncode, 0)

    def test_the_real_ci_yml_scope_job_runs_the_base_commits_copy(self):
        real = (pathlib.Path(__file__).resolve().parent.parent / ".github" / "workflows" / "ci.yml").read_text()
        self.assertIn('git show "$BASE:tools/ci-scope.py"', real)
        self.assertIn("python3 -I", real)
        self.assertNotIn("run: python3 tools/ci-scope.py", real)

    def test_no_workflows_is_a_usage_error(self):
        d = pathlib.Path(tempfile.mkdtemp())
        r = subprocess.run([sys.executable, str(SCRIPT)], cwd=d, capture_output=True, text=True)
        self.assertEqual(r.returncode, 2)


if __name__ == "__main__":
    unittest.main()
