"""Tests for push-gate/gh-target-hook.py, the Claude Code PreToolUse hook that refuses a Bash command
which would write to a GitHub repo whose owner isn't Exploded-views (a fork's upstream, most of all).

Every gh write must name its target. The target is -R/--repo OWNER/NAME, a URL selector (the first
positional after the subcommand), --owner for gh project, or repos/OWNER/ in the gh api path. Nothing is
resolved by default: no gh repo set-default, remote URL, cd, GIT_DIR or GH_REPO. A write with no explicit
in-org target is refused with `gh write needs an explicit target: add -R Exploded-views/<repo>`.

The guard stops accidental slips (gh falling back to the upstream parent, a write that names a repo outside
the org). It does not stop deliberate obfuscation (g""h, {gh,}, ${IFS}, gh aliases, a quoted GH_REPO name),
so there are no tests that expect those to be refused or allowed.

The board id comes from a file in the config folder. Every run goes through a copy of the hook whose
T_CONFIG_DIR line points at a temp folder, so that no test reads the real folder."""
import atexit
import contextlib
import importlib.util
import io
import json
import os
import pathlib
import pwd
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

SOURCE = pathlib.Path(__file__).resolve().parent.parent / "push-gate" / "gh-target-hook.py"
SCRIPT = SOURCE.parent / "run-approved-packet.sh"
SEAM = "T_CONFIG_DIR = None"
BOARD_FILE = "gh-target-board"
# Made-up project ids: the first is the one in the tests' own board file.
BOARD = "PVT_madeUpBoard_0001"
OTHER_BOARD = "PVT_madeUpBoard_0002"

# The refusal text, verbatim.
NO_TARGET = "gh write needs an explicit target: add -R Exploded-views/<repo>"
# The text for a gh repo write that takes a positional repo (gh repo delete, edit, fork take no -R).
REPO_NO_TARGET = "gh write needs an explicit target: name the repo, as in gh repo <subcommand> Exploded-views/<repo>"

# One temp root for the whole run, removed at exit (no directory is leaked per event).
_ROOT = tempfile.mkdtemp(prefix="gh-target-hook-test-")
atexit.register(shutil.rmtree, _ROOT, ignore_errors=True)


def scratch():
    """A new empty directory under the run's temp root (outside any git repo)."""
    return tempfile.mkdtemp(dir=_ROOT)


def board_file(config_dir, content, mode=0o600):
    """Write CONTENT (str or bytes) as the board file of CONFIG_DIR, with MODE whatever the umask is."""
    os.makedirs(config_dir, exist_ok=True)
    path = pathlib.Path(config_dir) / BOARD_FILE
    path.write_bytes(content if isinstance(content, bytes) else content.encode("utf-8"))
    path.chmod(mode)
    return path


def hook_copy(config_dir):
    """A copy of the hook whose T_CONFIG_DIR line names CONFIG_DIR (None: the line stays as it is). A hook
    that reads the board file but has no such line is never run: it would read the real folder."""
    text = SOURCE.read_text(encoding="utf-8")
    lines = text.split("\n")
    found = lines.count(SEAM)
    if found != 1 and (found or BOARD_FILE in text):
        raise RuntimeError("want exactly one line %r in %s, found %d" % (SEAM, SOURCE.name, found))
    if found and config_dir is not None:
        lines[lines.index(SEAM)] = "T_CONFIG_DIR = %r" % str(config_dir)
    copy = pathlib.Path(scratch()) / SOURCE.name
    copy.write_text("\n".join(lines), encoding="utf-8")
    return copy


# Built once per run: the config folder with the tests' board, and the copy of the hook that reads it.
_CONFIG = scratch()
board_file(_CONFIG, BOARD + "\n")
HOOK = hook_copy(_CONFIG)


def fake_gh(version_line):
    """A new scratch dir holding an executable `gh` that prints version_line; returns the dir."""
    d = scratch()
    p = os.path.join(d, "gh")
    pathlib.Path(p).write_text(f"#!/bin/sh\nprintf '%s\\n' \"{version_line}\"\n")
    os.chmod(p, 0o755)
    return d


# Built once per run: the host's real gh never decides a test.
_DEFAULT_GH = fake_gh("gh version 2.103.0 (2026-10-21)")


def run(command, cwd=None, tool="Bash", env_extra=None, raw=None, hook=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("GH_")}
    env["PATH"] = _DEFAULT_GH + os.pathsep + env.get("PATH", "")
    # No host gh alias or extension leaks in: gh's config and data dirs default to one empty directory.
    empty = scratch()
    env["XDG_CONFIG_HOME"] = empty
    env["XDG_DATA_HOME"] = empty
    env.update(env_extra or {})
    payload = raw if raw is not None else json.dumps(
        {"tool_name": tool, "tool_input": {"command": command}, "cwd": cwd or scratch()})
    return subprocess.run([sys.executable, str(hook or HOOK)], input=payload, capture_output=True, text=True,
                          env=env, timeout=60)


def repo(origin=None, resolved=None, remotes=None):
    """A temp git repo; remotes is {name: (url, gh_resolved_or_None)}."""
    d = scratch()
    subprocess.run(["git", "init", "-q", d], check=True)
    remotes = dict(remotes or {})
    if origin is not None:
        remotes["origin"] = (origin, resolved)
    for name, (url, res) in remotes.items():
        subprocess.run(["git", "-C", d, "config", f"remote.{name}.url", url], check=True)
        if res is not None:
            subprocess.run(["git", "-C", d, "config", f"remote.{name}.gh-resolved", res], check=True)
    return d


FORK = "https://github.com/Exploded-views/herdr.git"
UPSTREAM = "https://github.com/owner/bitc.git"


def fork_dir():
    """A fork: origin in the org with a gh default (base), plus an upstream remote."""
    return repo(remotes={"origin": (FORK, "base"), "upstream": (UPSTREAM, None)})


def nodef_dir():
    """The same remotes with no gh default: the exact slip the hook is for."""
    return repo(remotes={"origin": (FORK, None), "upstream": (UPSTREAM, None)})


def fork2_dir():
    """origin and upstream both carry a gh default."""
    return repo(remotes={"origin": (FORK, "base"), "upstream": (UPSTREAM, "base")})


def upclone_dir():
    """A clone of the upstream itself, with a gh default."""
    return repo(origin=UPSTREAM, resolved="base")


def every_dir():
    return {"outside any repo": scratch(), "fork": fork_dir(), "fork with no default": nodef_dir(),
            "two defaults": fork2_dir(), "upstream clone": upclone_dir()}


class Base(unittest.TestCase):
    def allowed(self, command, **kw):
        r = run(command, **kw)
        self.assertEqual(r.returncode, 0, f"{command!r} was refused: {r.stderr}")

    def refused(self, command, **kw):
        r = run(command, **kw)
        self.assertEqual(r.returncode, 2, f"{command!r} was allowed (rc {r.returncode})")
        self.assertIn("gh-target-hook: refused", r.stderr)
        return r

    def refused_no_target(self, command, **kw):
        """Refused for want of an explicit target, with the exact text."""
        r = self.refused(command, **kw)
        self.assertIn(NO_TARGET, r.stderr, f"{command!r}: wrong refusal text")
        return r


class ExplicitRepo(Base):
    def test_repo_flag_to_exploded_views_is_allowed(self):
        for c in ("gh pr create --repo Exploded-views/herdr --base integ/next --head x --title t --body-file b",
                  "gh pr create -R Exploded-views/herdr --head x",
                  "gh pr create --repo=Exploded-views/herdr --head x",
                  "gh pr create -RExploded-views/herdr --head x",
                  "gh issue comment 3 -R Exploded-views/claude-utils --body-file b",
                  "gh pr comment 26 -R github.com/Exploded-views/herdr --body-file b"):
            self.allowed(c)

    def test_repo_flag_to_another_owner_is_refused(self):
        for c in ("gh pr create --repo upstream-org/herdr --base master --head x",
                  "gh pr create -R upstream-org/herdr --head x",
                  "gh pr create --repo=upstream-org/herdr --head x",
                  "gh pr create -Rupstream-org/herdr --head x",
                  "gh issue create -R upstream-org/herdr --title t --body-file b",
                  "gh issue comment 9 --repo someone/else --body-file b",
                  "gh pr comment 9 -R github.com/owner/bitc --body-file b"):
            r = self.refused(c)
            self.assertIn("Exploded-views", r.stderr)

    def test_the_refusal_names_the_target_owner(self):
        r = self.refused("gh pr create -R upstream-org/herdr --head x")
        self.assertIn("upstream-org", r.stderr)

    def test_owner_compare_ignores_case(self):
        self.allowed("gh pr comment 1 -R exploded-views/herdr --body-file b")
        self.allowed("gh pr comment 1 -R EXPLODED-VIEWS/herdr --body-file b")

    def test_an_owner_that_only_starts_with_the_allowed_one_is_refused(self):
        self.refused("gh pr comment 1 -R Exploded-views-evil/herdr --body-file b")
        self.refused("gh pr comment 1 -R xExploded-views/herdr --body-file b")

    def test_repo_verbs_refuse_a_positional_repo_outside_the_org(self):
        for c in ("gh repo edit upstream-org/herdr --description d", "gh repo delete upstream-org/herdr --yes",
                  "gh repo archive upstream-org/herdr -y", "gh repo unarchive upstream-org/herdr -y"):
            self.refused(c, cwd=fork_dir())
            self.refused(c, cwd=scratch())

    def test_every_write_verb_is_checked(self):
        for c in ("gh pr comment 1", "gh pr edit 1 --title t", "gh pr review 1 --comment -b x",
                  "gh pr merge 1", "gh pr close 1", "gh pr reopen 1", "gh pr ready 1",
                  "gh issue create --title t", "gh issue comment 1 -b x", "gh issue edit 1 --title t",
                  "gh issue close 1", "gh issue reopen 1", "gh issue transfer 1 Exploded-views/yo-human",
                  "gh release create v1", "gh release edit v1", "gh release upload v1 f",
                  "gh label create bug", "gh repo edit --description d"):
            self.refused(c + " -R upstream-org/herdr")
            self.allowed(c + " -R Exploded-views/herdr")
        self.refused("gh issue transfer 1 upstream-org/y -R Exploded-views/herdr")


class ExplicitTargetRequired(Base):
    """Nothing is resolved by default. A write with no explicit in-org target is refused."""

    WRITES = ("gh pr create --head x", "gh pr comment 1 -b x", "gh issue create --title t", "gh pr merge 1",
              "gh release create v1", "gh label create bug", "gh run rerun 1", "gh workflow run ci.yml")

    def test_a_write_with_no_target_is_refused_with_the_exact_text(self):
        for c in self.WRITES:
            self.refused_no_target(c, cwd=scratch())

    def test_every_write_verb_without_a_target_is_refused(self):
        for c in ("gh pr comment 1", "gh pr edit 1 --title t", "gh pr review 1 --comment -b x",
                  "gh pr merge 1", "gh pr close 1", "gh pr reopen 1", "gh pr ready 1",
                  "gh issue create --title t", "gh issue comment 1 -b x", "gh issue edit 1 --title t",
                  "gh issue close 1", "gh issue reopen 1", "gh release create v1", "gh release edit v1",
                  "gh release upload v1 f", "gh label create bug", "gh run rerun 1", "gh run cancel 1",
                  "gh workflow run ci.yml", "gh secret set X", "gh variable set X", "gh cache delete 1",
                  "gh pr update-branch 1", "gh pr lock 1"):
            self.refused_no_target(c, cwd=scratch())
        # An unknown word is a gh call only as a configured alias or installed extension.
        self.refused_no_target("gh frobnicate now", cwd=scratch(),
                               env_extra={"GH_CONFIG_DIR": gh_config("aliases:\n    frobnicate: pr merge\n")})

    def test_no_default_stands_in_for_the_target_in_any_directory(self):
        for where, d in every_dir().items():
            for c in self.WRITES:
                with self.subTest(where=where, command=c):
                    self.refused_no_target(c, cwd=d)

    def test_a_set_default_owner_name_value_is_not_a_target(self):
        for value in ("Exploded-views/herdr", "upstream-org/herdr"):
            d = repo(origin=FORK, resolved=value)
            self.refused_no_target("gh issue create --title t", cwd=d)
        d = repo(origin=UPSTREAM, resolved="Exploded-views/herdr")
        self.refused_no_target("gh issue create --title t", cwd=d)

    def test_a_remote_url_in_the_org_is_not_a_target(self):
        d = repo(origin=FORK)
        self.refused_no_target("gh issue comment 1 -b x", cwd=d)
        d = repo(remotes={"origin": (FORK, None), "upstream": (UPSTREAM, None)})
        self.refused_no_target("gh pr create --head x", cwd=d)

    def test_a_target_works_from_every_directory(self):
        for where, d in every_dir().items():
            for c in ("gh pr comment 1 -R Exploded-views/herdr -b x", "gh pr create -R Exploded-views/herdr --head x"):
                with self.subTest(where=where, command=c):
                    self.allowed(c, cwd=d)
            with self.subTest(where=where, command="out of the org"):
                self.refused("gh pr comment 1 -R upstream-org/herdr -b x", cwd=d)

    def test_cd_does_not_supply_a_target(self):
        fork, up = fork_dir(), upclone_dir()
        self.refused_no_target(f"cd {fork} && gh pr create --head x", cwd=up)
        self.refused_no_target(f"(cd {fork}) && gh pr comment 1 -b x", cwd=up)
        self.refused_no_target(f"pushd {fork} && gh pr comment 1 -b x", cwd=up)
        self.refused_no_target(f"builtin cd {fork} && gh pr comment 1 -b x", cwd=up)
        self.refused_no_target(f"env -C {fork} gh pr comment 1 -b x", cwd=up)
        self.refused_no_target("cd - && gh pr comment 1 -b x", cwd=fork)

    def test_an_explicit_target_needs_no_directory(self):
        fork, up = fork_dir(), upclone_dir()
        for c in (f"cd {up} && gh pr comment 1 -R Exploded-views/herdr -b x",
                  f"(cd {up}) && gh pr comment 1 -R Exploded-views/herdr -b x",
                  f"pushd {up} && gh pr comment 1 -R Exploded-views/herdr -b x",
                  f"env -C {up} gh pr comment 1 -R Exploded-views/herdr -b x",
                  "(cd /nonexistent) && gh pr comment 1 -R Exploded-views/herdr -b x",
                  "(cd $X) && gh pr comment 1 -R Exploded-views/herdr -b x",
                  "cd - && gh pr comment 1 -R Exploded-views/herdr -b x",
                  "popd && gh pr comment 1 -R Exploded-views/herdr -b x"):
            self.allowed(c, cwd=fork)

    def test_git_environment_does_not_supply_a_target(self):
        fork = fork_dir()
        for c in ("GIT_DIR=%s/.git gh pr comment 1 -b x" % fork, "export GIT_WORK_TREE=/x; gh pr comment 1 -b x",
                  "GIT_CONFIG_GLOBAL=/x gh pr comment 1 -b x", "GIT_CONFIG_COUNT=0 gh pr comment 1 -b x"):
            self.refused_no_target(c, cwd=fork)
        self.allowed("GIT_DIR=/x gh pr comment 1 -R Exploded-views/herdr -b x", cwd=fork)
        self.allowed("GIT_DIR=/x GH_REPO=Exploded-views/herdr gh pr comment 1 -R Exploded-views/herdr -b x", cwd=fork)
        self.allowed("GIT_DIR=/x gh pr view 1", cwd=fork)

    def test_a_default_changed_earlier_in_the_command_is_not_a_target(self):
        # set-default, git config and remote set-url earlier in the line name no target.
        fork = fork_dir()
        for c in ("gh repo set-default upstream-org/herdr && gh pr create --head x",
                  "gh repo set-default Exploded-views/herdr && gh pr create --head x",
                  "git config remote.origin.gh-resolved upstream-org/herdr && gh pr create --head x",
                  "git remote set-url origin https://github.com/owner/bitc.git && gh pr create --head x"):
            self.refused_no_target(c, cwd=fork)

    def test_a_target_supplied_at_run_time_is_not_a_target(self):
        # A trailing -R with no value, a placeholder or a variable stands for no target.
        fork = fork_dir()
        self.refused_no_target("echo upstream-org/herdr | xargs gh pr create --head x -R", cwd=fork)
        self.refused_no_target("echo https://github.com/owner/bitc/pull/1 | xargs -I{} gh pr comment {} -b x",
                               cwd=fork)
        self.refused_no_target("PR=https://github.com/owner/bitc/pull/1; gh pr comment $PR -b x", cwd=fork)

    def test_a_repo_flag_with_no_value_is_not_a_target(self):
        self.refused("gh pr create --head x -R", cwd=fork_dir())
        self.refused("gh pr create --head x --repo", cwd=fork_dir())


class EnvRepo(Base):
    """GH_REPO is never a target; one outside the org still refuses every gh write."""

    def test_gh_repo_on_the_command_line_outside_the_org_refuses_even_with_a_target(self):
        self.refused("GH_REPO=upstream-org/herdr gh pr create --head x -R Exploded-views/herdr")
        self.refused("env GH_REPO=upstream-org/herdr gh issue create --title t -R Exploded-views/herdr")
        self.allowed("GH_REPO=Exploded-views/herdr gh pr create --head x -R Exploded-views/herdr")

    def test_gh_repo_in_the_hooks_environment_is_not_a_target(self):
        for owner in ("upstream-org", "Exploded-views"):
            self.refused_no_target("gh pr create --head x", env_extra={"GH_REPO": owner + "/herdr"})
        self.allowed("gh pr create --head x -R Exploded-views/herdr", env_extra={"GH_REPO": "Exploded-views/herdr"})

    def test_repo_flag_wins_over_gh_repo(self):
        # A GH_REPO outside the org anywhere in the command refuses every gh write, -R or not.
        self.refused("GH_REPO=upstream-org/herdr gh pr create -R Exploded-views/herdr --head x")
        self.allowed("GH_REPO=Exploded-views/herdr gh pr create -R Exploded-views/herdr --head x")
        self.refused("GH_REPO=Exploded-views/herdr gh pr create -R upstream-org/herdr --head x")

    def test_gh_repo_never_satisfies_the_rule_on_its_own(self):
        outside, up = scratch(), upclone_dir()
        for c in ("GH_REPO=Exploded-views/herdr gh pr create --head x",
                  "GH_REPO=Exploded-views/herdr gh pr comment 1 -b x",
                  "env GH_REPO=Exploded-views/herdr gh pr create --head x",
                  "export GH_REPO=Exploded-views/herdr && gh pr create --head x",
                  "export GH_REPO=Exploded-views/herdr; gh pr create --head x",
                  "export GH_REPO=Exploded-views/herdr \ngh pr create --head x",
                  'export GH_REPO="Exploded-views/herdr"; gh pr create --head x',
                  "export GH_REPO='Exploded-views/herdr'; gh pr create --head x"):
            self.refused_no_target(c, cwd=outside)
            self.refused_no_target(c, cwd=up)


class Api(Base):
    def test_api_write_takes_the_owner_from_the_path(self):
        for c in ("gh api -X POST repos/upstream-org/herdr/issues/1/comments -f body=x",
                  "gh api --method PATCH repos/upstream-org/herdr/pulls/1 -f title=t",
                  "gh api --method=DELETE /repos/upstream-org/herdr/issues/comments/5",
                  "gh api repos/upstream-org/herdr/issues -f title=t",
                  "gh api repos/upstream-org/herdr/issues -F title=t",
                  "gh api repos/upstream-org/herdr/issues --raw-field title=t",
                  "gh api repos/upstream-org/herdr/issues --input body.json",
                  "gh api -XPUT repos/upstream-org/herdr/pulls/1/merge"):
            self.refused(c)
            self.allowed(c.replace("upstream-org/", "Exploded-views/"))

    def test_api_write_to_a_path_with_no_owner_is_refused(self):
        self.refused("gh api -X POST user/repos -f name=x")

    def test_api_placeholder_owner_is_not_an_explicit_target(self):
        # A {owner} placeholder names no owner.
        for where, d in every_dir().items():
            with self.subTest(where=where):
                self.refused("gh api -X POST repos/{owner}/{repo}/issues -f title=t", cwd=d)

    def test_graphql_mutation_is_refused(self):
        self.refused("gh api graphql -f query='mutation { addComment(input: {subjectId: \"X\", body: \"b\"}) { clientMutationId } }'")
        self.refused("gh api graphql -F query=@m.graphql -f q='mutation{x}'")

    def test_graphql_query_is_allowed(self):
        self.allowed("gh api graphql -f query='query { viewer { login } }'")
        self.allowed("gh api graphql -f query='{ repository(owner: \"upstream-org\", name: \"herdr\") { id } }'")


class Project(Base):
    """Project boards are written with gh project; the owner comes from --owner."""

    def test_project_writes_take_the_owner_from_the_owner_flag(self):
        for c in ("gh project item-add 3 --owner Exploded-views --url https://github.com/Exploded-views/herdr/issues/1",
                  "gh project item-create 3 --owner Exploded-views --title t",
                  "gh project item-archive 3 --owner Exploded-views --id PVTI_x",
                  "gh project item-delete 3 --owner=Exploded-views --id PVTI_x",
                  "gh project field-create 3 --owner exploded-views --name Lane --data-type TEXT",
                  "gh project edit 3 --owner Exploded-views --title t",
                  "gh project create --owner Exploded-views --title t"):
            self.allowed(c)
            self.refused(c.replace("Exploded-views", "upstream-org").replace("exploded-views", "upstream-org"))

    def test_a_project_write_with_no_owner_or_me_is_refused(self):
        self.refused("gh project item-add 3 --url https://github.com/Exploded-views/herdr/issues/1")
        self.refused("gh project item-add 3 --owner @me --url u")

    def test_a_project_write_is_not_satisfied_by_a_default(self):
        for where, d in every_dir().items():
            with self.subTest(where=where):
                self.refused("gh project item-create 3 --title t", cwd=d)
        self.refused("GH_REPO=Exploded-views/herdr gh project item-create 3 --title t")

    def test_item_edit_has_no_owner_flag_and_passes(self):
        # item-edit addresses a project item by node id (--id, --project-id); gh takes no owner for it.
        self.allowed("gh project item-edit --id PVTI_x --project-id PVT_y --field-id F --text t")

    def test_project_reads_pass(self):
        for c in ("gh project list --owner upstream-org", "gh project view 3 --owner Exploded-views",
                  "gh project item-list 3 --owner Exploded-views --format json",
                  "gh project field-list 3 --owner Exploded-views", "gh project list"):
            self.allowed(c)


class ReadsAreNeverRefused(Base):
    """A false positive here would block the read-only checks that verify a PR before it lands."""

    def test_read_only_gh_passes_against_any_owner_and_with_no_repo(self):
        cwd = scratch()
        for c in ("gh pr view 26 -R upstream-org/herdr", "gh pr list -R upstream-org/herdr", "gh pr checks 26",
                  "gh pr diff 1 -R upstream-org/herdr", "gh pr status", "gh issue view 1 -R upstream-org/herdr",
                  "gh issue list", "gh repo view upstream-org/herdr", "gh release view v1 -R upstream-org/herdr",
                  "gh release list", "gh run list -R upstream-org/herdr", "gh run view 1", "gh search prs x",
                  "gh auth status", "gh repo clone upstream-org/herdr /tmp/x", "gh workflow list",
                  "gh api repos/upstream-org/herdr/pulls",
                  "gh api -X GET repos/upstream-org/herdr/issues -f state=open",
                  "gh api --method GET repos/upstream-org/herdr/issues -F per_page=100",
                  "gh api --paginate 'repos/upstream-org/herdr/commits/abc/check-runs?filter=latest&per_page=100' -q '.check_runs[]|\"\\(.id) suite=\\(.check_suite.id) \\(.name) \\(.status)/\\(.conclusion)\"'",
                  "gh api 'repos/Exploded-views/herdr/actions/runs?head_sha=0123abcd&per_page=100' -q '.workflow_runs[]|\"\\(.id) \\(.name)\"'",
                  "gh api 'repos/Exploded-views/herdr/code-scanning/alerts?ref=refs/pull/26/merge&state=open' -q length",
                  "gh api repos/Exploded-views/herdr/compare/integ/next...0123abcd -q .ahead_by"):
            self.allowed(c, cwd=cwd)

    def test_set_default_is_a_local_write_and_passes(self):
        self.allowed("gh repo set-default Exploded-views/herdr", cwd=scratch())

    def test_text_that_mentions_gh_is_refused_but_a_heredoc_body_is_data(self):
        # The hook fails closed. A gh word anywhere (in echo, a commit message, grep) is read as an
        # invocation, so these are refused; only a heredoc body going to a non-shell is never checked.
        for c in ("echo 'gh pr create -R upstream-org/herdr'",
                  "git commit -m 'docs: never run gh pr create -R upstream-org/herdr'",
                  "grep -n 'gh issue create' notes.md"):
            self.refused(c)
        self.allowed("cat > notes.md <<'X'\ngh pr create -R upstream-org/herdr\nX")

    def test_commands_with_no_gh_pass(self):
        self.allowed("ls -la && git status")
        self.allowed("cargo test")


class DailyReads(Base):
    """The daily reads work with no -R, in a fork, in a clone of the upstream, with no gh
    default and outside any repo. One test per read."""

    def everywhere(self, *commands):
        for where, d in every_dir().items():
            for c in commands:
                with self.subTest(where=where, command=c):
                    self.allowed(c, cwd=d)

    def test_pr_view(self):
        self.everywhere("gh pr view 12", "gh pr view 12 --json state -q .state", "gh pr view 12 --comments",
                        "gh pr view https://github.com/owner/bitc/pull/1")

    def test_pr_list(self):
        self.everywhere("gh pr list", "gh pr list --search 'is:open'", "gh pr list -R upstream-org/herdr")

    def test_pr_checks(self):
        self.everywhere("gh pr checks 12", "gh pr checks 12 --watch --fail-fast", "gh pr checks --required")

    def test_pr_diff(self):
        self.everywhere("gh pr diff 12", "gh pr diff 12 --name-only")

    def test_pr_status(self):
        self.everywhere("gh pr status")

    def test_run_list(self):
        self.everywhere("gh run list", "gh run list --workflow ci.yml -L 5")

    def test_run_view(self):
        self.everywhere("gh run view 123", "gh run view 123 --log-failed", "gh run view 123 --job 456 --log | tail -50")

    def test_run_watch(self):
        self.everywhere("gh run watch 123", "gh run watch 123 --exit-status")

    def test_api_get(self):
        self.everywhere("gh api repos/Exploded-views/herdr/pulls", "gh api repos/{owner}/{repo}/pulls",
                        "gh api --paginate repos/Exploded-views/herdr/issues --jq '.[].number'",
                        "gh api -X GET repos/upstream-org/herdr/issues -f state=open",
                        "gh api 'repos/Exploded-views/herdr/commits?per_page=5' -H 'Accept: application/json'",
                        "gh api graphql -f query='query { viewer { login } }'")

    def test_issue_view(self):
        self.everywhere("gh issue view 3", "gh issue view 3 --comments", "gh issue view 3 -R upstream-org/herdr")

    def test_issue_list(self):
        self.everywhere("gh issue list", "gh issue list --state all -L 10")

    def test_repo_view(self):
        self.everywhere("gh repo view", "gh repo view upstream-org/herdr", "gh repo view --json name")

    def test_auth_status(self):
        self.everywhere("gh auth status")

    def test_version(self):
        self.everywhere("gh --version", "gh version")

    def test_a_read_piped_or_chained_stays_a_read(self):
        self.everywhere("gh pr view 12 --json state | head -1", "gh pr checks 12 && gh run list -L 1")


class Wrapped(Base):
    def test_chains_and_subshells(self):
        for c in ("true && gh pr create -R upstream-org/herdr --head x",
                  "true; gh pr create -R upstream-org/herdr --head x",
                  "false || gh issue create -R upstream-org/herdr --title t",
                  "bash -c 'gh pr create -R upstream-org/herdr --head x'",
                  "sh -c \"gh issue comment 1 -R upstream-org/herdr -b x\"",
                  "echo $(gh pr create -R upstream-org/herdr --head x)",
                  "echo `gh pr create -R upstream-org/herdr --head x`",
                  "x=`gh issue create -R upstream-org/herdr --title t`",
                  "(gh pr create -R upstream-org/herdr --head x)",
                  "/opt/homebrew/bin/gh pr create -R upstream-org/herdr --head x",
                  "command gh pr create -R upstream-org/herdr --head x",
                  "rtk gh pr create -R upstream-org/herdr --head x"):
            self.refused(c)

    def test_post_public_args_after_the_double_dash(self):
        pp = "/opt/gate/post-public.sh"
        self.refused(f"{pp} body.md -- pr create -R upstream-org/herdr --head x --title t")
        self.refused(f"{pp} --check body.md -- issue comment 1 -R upstream-org/herdr")
        self.refused_no_target(f"{pp} --check body.md -- pr create --head x --title t")
        self.allowed(f"{pp} --check body.md -- pr create -R Exploded-views/herdr --base integ/next --head x --title t")
        self.allowed(f"{pp} --check --no-body -- release edit v1 -R Exploded-views/herdr --draft=false")


class UrlSelector(Base):
    """A PR or issue URL is the target, whatever else the command says."""

    def test_a_url_outside_the_org_is_refused_in_a_fork(self):
        fork = fork_dir()
        for c in ("gh pr comment https://github.com/owner/bitc/pull/1 -b x",
                  "gh issue comment https://github.com/owner/bitc/issues/1 -b x",
                  "gh pr merge https://github.com/owner/bitc/pull/1 --squash",
                  "gh pr comment 1 -R Exploded-views/herdr https://github.com/owner/bitc/pull/1 -b x"):
            self.refused(c, cwd=fork)

    def test_a_url_inside_the_org_is_a_target_whatever_the_directory(self):
        for where, d in every_dir().items():
            with self.subTest(where=where):
                self.allowed("gh pr comment https://github.com/Exploded-views/herdr/pull/1 -b x", cwd=d)
                self.allowed("gh issue close https://github.com/Exploded-views/herdr/issues/1", cwd=d)
                self.allowed("gh release edit https://github.com/Exploded-views/herdr/releases/tag/v1 --draft", cwd=d)

    def test_a_url_in_a_body_is_data(self):
        fork = fork_dir()
        self.allowed("gh pr comment 1 -R Exploded-views/herdr -b 'see https://github.com/owner/bitc/pull/1'",
                     cwd=fork)
        self.refused_no_target("gh pr comment 1 -b 'see https://github.com/owner/bitc/pull/1'", cwd=fork)

    def test_an_extra_url_or_repo_word_must_be_in_the_org(self):
        self.refused("gh pr comment https://github.com/Exploded-views/herdr/pull/1 -b https://github.com/owner/claude-utils/pull/1")
        self.refused("gh pr comment 1 -R Exploded-views/herdr -b https://github.com/owner/claude-utils/pull/1")
        self.allowed("gh pr comment 1 -R Exploded-views/herdr -b https://github.com/Exploded-views/bitc/pull/1")
        self.allowed("gh pr comment https://github.com/Exploded-views/herdr/pull/1 -b https://github.com/Exploded-views/bitc/pull/1")


class FlagValueIsNotASelector(Base):
    """A URL selector counts only as the first positional after the subcommand, with no
    flag value standing in that position."""
    IN = "https://github.com/Exploded-views/herdr/pull/5"
    ISSUE = "https://github.com/Exploded-views/herdr/issues/5"

    def test_a_repo_word_in_another_flags_value_is_no_target(self):
        nodef, up, fork = nodef_dir(), upclone_dir(), fork_dir()
        self.refused_no_target("gh pr comment --body %s 12" % self.IN, cwd=nodef)
        self.refused_no_target("gh issue comment -b %s 3" % self.ISSUE, cwd=nodef)
        self.refused_no_target("gh pr comment -b https://github.com/Exploded-views/herdr/pull/1 1", cwd=up)
        self.refused_no_target("gh pr comment --body %s 12" % self.IN, cwd=fork)

    def test_the_control_with_the_value_after_the_number_is_refused_too(self):
        self.refused_no_target("gh pr comment 12 --body %s" % self.IN, cwd=nodef_dir())
        self.refused_no_target("gh pr comment 12 --body %s" % self.IN, cwd=fork_dir())

    def test_a_flag_value_never_counts_as_a_selector_for_any_subcommand(self):
        fork = fork_dir()
        for c in ("gh pr comment --body %s 12" % self.IN, "gh pr comment -b %s 12" % self.IN,
                  "gh pr edit --body %s 12" % self.IN, "gh pr review --body %s 12 --comment" % self.IN,
                  "gh pr close --comment %s 12" % self.IN, "gh issue comment --body-file %s 3" % self.ISSUE,
                  "gh issue edit --title %s 3" % self.ISSUE, "gh issue close -c %s 3" % self.ISSUE,
                  "gh release edit --notes %s v1" % self.IN):
            self.refused_no_target(c, cwd=fork)

    def test_a_url_that_is_not_first_is_not_the_selector(self):
        self.refused_no_target("gh pr comment 12 %s -b x" % self.IN, cwd=fork_dir())

    def test_a_url_that_is_first_is_the_selector(self):
        for where, d in every_dir().items():
            with self.subTest(where=where):
                self.allowed("gh pr comment %s -b x" % self.IN, cwd=d)
                self.allowed("gh pr close %s" % self.IN, cwd=d)
                self.allowed("gh issue comment %s -b x" % self.ISSUE, cwd=d)

    def test_a_flag_value_url_outside_the_org_still_refuses(self):
        self.refused("gh pr comment --body https://github.com/owner/bitc/pull/5 12 -R Exploded-views/herdr")


class UpperCaseUrls(Base):
    """Go lowercases the scheme, so gh accepts HTTPS:// and HTTP://."""

    def test_an_upper_case_url_outside_the_org_is_refused(self):
        fork = fork_dir()
        for c in ("gh pr comment HTTPS://github.com/owner/bitc/pull/1 -b x",
                  "gh pr comment Https://github.com/owner/bitc/pull/1 -b x",
                  "gh pr comment HTTP://github.com/owner/bitc/pull/1 -b x",
                  "gh issue close HTTPS://github.com/owner/bitc/issues/1"):
            self.refused(c, cwd=fork)

    def test_an_upper_case_url_in_the_org_is_a_target(self):
        for c in ("gh pr comment HTTPS://github.com/Exploded-views/herdr/pull/1 -b x",
                  "gh pr comment Https://github.com/Exploded-views/herdr/pull/1 -b x",
                  "gh pr comment HTTP://github.com/Exploded-views/herdr/pull/1 -b x"):
            self.allowed(c, cwd=scratch())

    def test_an_upper_case_extra_url_must_be_in_the_org(self):
        self.refused("gh pr comment 1 -R Exploded-views/herdr -b HTTPS://github.com/owner/claude-utils/pull/1")
        self.allowed("gh pr comment 1 -R Exploded-views/herdr -b HTTPS://github.com/Exploded-views/bitc/pull/1")


class ShortFlagClusters(Base):
    """Short flag clusters: -dR X is -d -R X, -iX DELETE is -i -X DELETE, -if body=x is -i -f body=x."""

    def test_a_bool_flag_before_r_hides_nothing(self):
        for c in ("gh pr create -dR upstream-org/herdr --head x -t t -b b",
                  "gh pr review 1 -aR upstream-org/herdr",
                  "gh release create v1 -pR upstream-org/herdr",
                  "gh pr create -dRupstream-org/herdr --head x"):
            self.refused(c, cwd=fork_dir())
            self.refused(c, cwd=scratch())
            # A cluster with R after its first letter refuses even for an in-org target.
            self.refused(c.replace("upstream-org", "Exploded-views"), cwd=scratch())

    def test_a_cluster_with_r_after_its_first_letter_refuses_a_write(self):
        # -f is the --fill switch for pr create, so -fR is -f -R and pflag takes the
        # last -R. No per-command flag table: any cluster with R after its first letter fails closed.
        for c in ("gh pr create -R Exploded-views/herdr -fR upstream-org/herdr",
                  "gh pr create -R Exploded-views/herdr -fRupstream-org/herdr --head x",
                  "gh pr create -dR upstream-org/x",
                  "gh pr create -dR Exploded-views/herdr --head x",
                  "gh pr create -R Exploded-views/herdr -tR",
                  "gh issue comment 1 -R Exploded-views/herdr -bR"):
            self.refused(c)
            self.refused(c, cwd=fork_dir())

    def test_r_on_its_own_or_first_in_a_cluster_still_works(self):
        for c in ("gh pr create -R Exploded-views/herdr --head x", "gh pr create -RExploded-views/herdr --head x",
                  "gh pr create -d -R Exploded-views/herdr --head x",
                  "gh pr create -RExploded-views/Repo --head x", "gh pr create -R=Exploded-views/herdr --head x"):
            self.allowed(c)

    def test_a_cluster_with_no_target_is_refused_for_want_of_one(self):
        self.refused_no_target("gh pr create -d --head x -t t -b b", cwd=fork_dir())
        self.refused_no_target("gh pr review 1 -a", cwd=fork_dir())

    def test_a_method_in_a_cluster_is_read(self):
        self.refused("gh api -iX DELETE repos/upstream-org/herdr/git/refs/heads/x")
        self.refused("gh api -iXDELETE repos/upstream-org/herdr/git/refs/heads/x")
        self.allowed("gh api -iX DELETE repos/Exploded-views/herdr/git/refs/heads/x")

    def test_a_field_in_a_cluster_is_read(self):
        self.refused("gh api repos/upstream-org/herdr/issues/1/comments -if body=x")
        self.refused("gh api repos/upstream-org/herdr/issues -iF title=t")
        self.allowed("gh api repos/Exploded-views/herdr/issues/1/comments -if body=x")

    def test_a_graphql_mutation_in_a_cluster_is_read(self):
        self.refused("gh api graphql -if query=mutation{x}")
        self.allowed("gh api graphql -if query='query { viewer { login } }'")

    def test_a_cluster_with_an_unknown_letter_refuses_a_write(self):
        self.refused("gh pr create -dZ -R Exploded-views/herdr --head x")
        self.refused("gh pr merge -dZ 1 -R Exploded-views/herdr")
        # the word after a lone value flag is that flag's value, never a cluster
        self.allowed("gh pr comment 1 -R Exploded-views/herdr -b -dZ")

    def test_a_cluster_read_stays_a_read(self):
        for where, d in every_dir().items():
            with self.subTest(where=where):
                self.allowed("gh pr view 12 --json state -q .state", cwd=d)
                self.allowed("gh api -i repos/Exploded-views/herdr/pulls", cwd=d)


class CommandWordSubstitution(Base):
    """A command word that is $(...), backticks or holds $ is refused as a possible gh
    write, unless it is plainly not gh."""

    def test_a_substitution_as_the_command_word_is_refused(self):
        fork = fork_dir()
        for c in ("$(which gh) pr create -R upstream-org/herdr --head x",
                  "`which gh` pr create -R upstream-org/herdr --head x",
                  '"$(command -v gh)" pr create -R upstream-org/herdr --head x',
                  "true && $(which gh) pr create -R upstream-org/herdr --head x",
                  "$(which gh) pr create --head x",
                  "`which gh` issue comment 1 -b x",
                  "`which gh` pr merge 1",
                  '"$(command -v gh)" issue create -R upstream-org/x',
                  "$(which gh)/../gh pr create --head x",
                  "$(which gh) api -X POST repos/Exploded-views/herdr/issues -f title=t",
                  "FOO=1 $(which gh) pr create --head x",
                  "bash -c '$(which gh) pr create -R Exploded-views/herdr'",
                  "$(gh pr create -R upstream-org/herdr --head x) foo",
                  "`gh pr create -R upstream-org/herdr --head x` foo",
                  "$(which gh) -R Exploded-views/herdr pr create --head x",
                  "$(which gh pr create -R Exploded-views/herdr"):
            self.refused(c, cwd=fork)
            self.refused(c, cwd=scratch())

    def test_a_variable_as_the_command_word_is_refused(self):
        fork = fork_dir()
        for c in ("$GH pr create -R upstream-org/herdr --head x", "${GH} pr create -R upstream-org/herdr --head x",
                  '"$GH" pr create -R upstream-org/herdr --head x', "$GH pr comment 1 -b x"):
            self.refused(c, cwd=fork)

    def test_an_in_org_target_does_not_clear_a_substitution_command_word(self):
        # The hook can't verify the command word is gh, so even an in-org -R does not clear a write.
        for c in ("$(which gh) pr create -R Exploded-views/herdr --head x",
                  "`which gh` pr create -R Exploded-views/herdr --head x",
                  '"$(command -v gh)" pr create -R Exploded-views/herdr --head x',
                  "$GH pr create -R Exploded-views/herdr --head x"):
            self.refused(c)

    def test_a_substitution_in_any_position_standing_in_for_gh_is_refused(self):
        # No wrapper list. Wherever the word sits, a substitution or variable followed by a gh
        # write is refused, in-org -R or not.
        for c in ("sudo -u x $(which gh) pr create -R upstream-org/x",
                  "timeout 5 $(which gh) pr create -R upstream-org/x",
                  'nice -n 5 "$(command -v gh)" issue create -R upstream-org/x',
                  "xargs $(which gh) pr create -R upstream-org/x",
                  "sudo -u x $(which gh) pr create -R Exploded-views/herdr --head x",
                  "timeout 5 `which gh` pr merge 1",
                  "xargs $GH issue comment 1 -b x",
                  "env FOO=1 $(which gh) pr create --head x",
                  "echo hi && nice -n 5 $(which gh) api -X POST repos/Exploded-views/herdr/issues -f title=t"):
            self.refused(c)

    def test_a_substitution_in_an_argument_that_is_not_followed_by_a_gh_write_passes(self):
        # Controls. (`echo $(date) pr create` is refused: the hook can't tell echo from a wrapper
        # without a wrapper list, so it fails closed. It is not pinned here.)
        for c in ("git -C $(git rev-parse --show-toplevel) status", "echo $(date) now", "ls $(pwd) -la",
                  "sudo -u x $(which python3) -V", "timeout 5 $(git rev-parse --show-toplevel)/tools/x.sh --flag",
                  'nice -n 5 "$(command -v python3)" -V', "xargs $(which gh) pr view 1",
                  "cp $SRC $DST", "gh pr comment $N -R Exploded-views/herdr -b x"):
            self.allowed(c)

    def test_a_backtick_substitution_inside_double_quotes_is_a_substitution_word(self):
        # "`which gh`" is the same word as "$(which gh)".
        for c in ('"`which gh`" pr create -R upstream-org/herdr',
                  'sudo "`which gh`" pr create -R upstream-org/herdr',
                  '"`which gh`" pr create -R Exploded-views/herdr --head x',
                  'timeout 5 "`which gh`" issue comment 1 -b x',
                  'nice -n 5 "`command -v gh`" api -X POST repos/Exploded-views/herdr/issues -f title=t'):
            self.refused(c)
            self.refused(c, cwd=fork_dir())

    def test_a_substitution_inside_a_quoted_nested_command_line_is_read(self):
        # A quoted word whose raw text holds a backtick or $( is read as a command line of its own,
        # even when it holds no gh (the substitution may be gh).
        for c in ('bash -c "`which gh` pr create -R upstream-org/herdr"',
                  "bash -c '`which gh` pr create -R upstream-org/herdr'",
                  'bash -c "`command -v tool` pr create -R upstream-org/herdr"',
                  "bash -c '`command -v tool` pr create -R upstream-org/herdr'",
                  "bash -c '$(command -v tool) pr create -R upstream-org/herdr'",
                  'sh -c "sudo `which gh` pr create -R Exploded-views/herdr --head x"',
                  'eval "`which gh` pr merge 1"'):
            self.refused(c)
            self.refused(c, cwd=fork_dir())

    def test_a_backtick_word_before_a_word_that_is_not_a_gh_subcommand_passes(self):
        # gh would reject `issue handling`, `pr notes`; nothing is written. Only a real gh
        # subcommand that isn't a read looks like a write.
        for c in ('git commit -m "fix `x` issue handling"', 'git commit -m "docs: `gh` pr notes"',
                  'git commit -m "route `foo` run list"', "git commit -m 'fix `x` issue handling'",
                  'echo "`x` repo stuff"', 'git commit -m "bump `x` release notes"',
                  '$(which gh) issue handling', "$(which gh) project item-list 3 --owner Exploded-views"):
            self.allowed(c)

    def test_a_real_gh_subcommand_after_a_substitution_is_still_refused(self):
        for c in ('bash -c "`which gh` pr create -R upstream-org/x"', "$(which gh) issue create",
                  "$GH pr comment 1 -b x", 'sh -c "`which gh` release delete v1"',
                  "$(which gh) label create bug", "$(which gh) project item-add 3",
                  "$(which gh) workflow run ci.yml", "$(which gh) secret set X"):
            self.refused(c)

    def test_a_nested_gh_group_from_the_installed_help_is_in_the_table(self):
        # gh 2.103.0 `gh issue --help` lists `artifact` (create/delete/edit are writes).
        for c in ("$(which gh) issue artifact create 1", "gh issue artifact delete 1 x"):
            self.refused(c)

    def test_repo_read_dir_and_read_file_are_reads(self):
        # gh 2.103.0 `gh repo --help`: read-dir and read-file only read.
        for c in ("gh repo read-dir upstream-org/herdr docs", "gh repo read-file upstream-org/herdr README.md"):
            self.allowed(c)

    def test_a_nested_command_line_with_a_substitution_and_no_gh_write_passes(self):
        for c in ("git commit -m 'fix `foo` thing'", 'bash -c "echo `date`"', "bash -c 'echo `date` now'",
                  'bash -c "`which gh` pr view 1"', "bash -c '$(which python3) -V'"):
            self.allowed(c)

    def test_a_backtick_inside_double_quotes_that_is_not_followed_by_a_gh_write_passes(self):
        for c in ('git commit -m "fix `foo` thing"', 'echo "`date`"', '"`which python3`" -V', 'echo "`date`" now',
                  '"`which gh`" pr view 1'):
            self.allowed(c)

    def test_a_read_through_a_substitution_passes(self):
        # The words after the command word are a known gh read, so nothing is written.
        for c in ("$(which gh) pr view 1", "$GH pr view 1", "`which gh` pr list", "$(which gh) pr checks 12",
                  "$(which gh) api repos/Exploded-views/herdr/pulls", "$(which gh) --version",
                  "$(which gh) run list -L 5"):
            self.allowed(c)

    def test_a_substitution_standing_in_for_something_that_is_not_gh_passes(self):
        # Refused only when the words after it look like a gh write.
        for c in ("$(which python3) -V", "$(which python3) script.py --flag", "`which python3` -V",
                  "$EDITOR notes.txt", "$PAGER", "$(brew --prefix) install x"):
            self.allowed(c)

    def test_a_command_word_ending_in_a_literal_name_that_is_not_gh_passes(self):
        # $(...)/x.sh stays one word, and a literal /NAME that isn't gh is plainly not gh.
        for c in ('"$(git rev-parse --show-toplevel)"/tools/x.sh',
                  "$(git rev-parse --show-toplevel)/tools/x.sh --flag",
                  "$(git rev-parse --show-toplevel)/tools/x.sh pr create --head x",
                  '"$(git rev-parse --show-toplevel)/tools/x.sh" run'):
            self.allowed(c)

    def test_a_variable_path_command_that_is_not_gh_passes(self):
        self.allowed("$HOME/bin/tool run")
        self.allowed('"$HOME/bin/tool" run --fast')

    def test_a_substitution_that_is_not_the_command_word_is_not_refused(self):
        self.allowed("echo $(date)")
        self.allowed("ls $(pwd)")
        self.allowed('echo "$(date)" | tee log')


class FlagsBeforeTheSubcommand(Base):
    """-R and --repo may come before the group and the subcommand."""

    def test_a_repo_flag_before_the_group_is_the_target(self):
        for c in ("gh -R Exploded-views/herdr pr create --head x", "gh --repo Exploded-views/herdr pr create --head x",
                  "gh --repo=Exploded-views/herdr pr create --head x", "gh -RExploded-views/herdr pr comment 1 -b x",
                  "gh -R Exploded-views/herdr issue create --title t"):
            self.allowed(c, cwd=scratch())
            self.allowed(c, cwd=upclone_dir())

    def test_a_repo_flag_before_the_group_outside_the_org_is_refused(self):
        for c in ("gh -R upstream-org/herdr pr create --head x", "gh --repo upstream-org/herdr pr create --head x",
                  "gh --repo=upstream-org/herdr pr create --head x", "gh -Rupstream-org/herdr pr comment 1 -b x"):
            self.refused(c, cwd=fork_dir())

    def test_a_repo_flag_before_the_group_does_not_make_a_write_a_read(self):
        self.refused("gh -R upstream-org/herdr pr merge 1", cwd=fork_dir())
        self.allowed("gh -R upstream-org/herdr pr view 1", cwd=fork_dir())

    def test_a_flag_before_the_subcommand_is_seen(self):
        self.refused("gh pr -R upstream-org/herdr create --head x")
        self.allowed("gh pr -R Exploded-views/herdr create --head x")


class FindGhEverywhere(Base):
    """Every gh word starts an invocation, however the shell reaches it."""
    OUT = "gh pr create -R upstream-org/herdr --head x"

    def test_substitution_inside_double_quotes(self):
        self.refused('url="$(%s)"' % self.OUT)
        self.refused('echo "`%s`"' % self.OUT)

    def test_shell_keywords_and_compounds(self):
        for c in ("for n in 1 2; do gh issue close $n -R upstream-org/herdr; done",
                  "if true; then %s; fi" % self.OUT, "{ %s; }" % self.OUT, "! %s" % self.OUT,
                  "while true; do %s; done" % self.OUT, "f() { %s; }; f" % self.OUT):
            self.refused(c)

    def test_wrappers(self):
        for c in ("timeout 60 %s" % self.OUT, "echo 1 | xargs -I{} gh issue comment {} -R upstream-org/herdr -b x",
                  "eval '%s'" % self.OUT, "nice -n 5 %s" % self.OUT, "sudo -u someone %s" % self.OUT,
                  "watch -n 5 %s" % self.OUT, "find . -exec %s ;" % self.OUT,
                  "bash /opt/gate/post-public.sh body.md -- pr create -R upstream-org/herdr --head x",
                  "sh -c 'bash -c \"%s\"'" % self.OUT):
            self.refused(c)

    def test_wrapped_writes_into_the_org_pass(self):
        for c in ("timeout 60 gh pr create -R Exploded-views/herdr --head x",
                  "for n in 1 2; do gh issue close $n -R Exploded-views/herdr; done",
                  "eval 'gh pr create -R Exploded-views/herdr --head x'",
                  'url="$(gh pr create -R Exploded-views/herdr --head x)"',
                  "bash /opt/gate/post-public.sh b.md -- pr create -R Exploded-views/herdr --head x"):
            self.allowed(c)

    def test_a_continued_line_keeps_its_flags(self):
        self.refused("gh pr create \\\n  --head x \\\n  -R upstream-org/herdr")
        self.allowed("gh pr create \\\n  --head x \\\n  -R Exploded-views/herdr")

    def test_a_flag_after_a_quoted_value_is_still_seen(self):
        self.refused("gh pr create --title 'a b' --body \"c d\" -R upstream-org/herdr")

    def test_nesting_deeper_than_the_hook_follows_is_refused(self):
        import shlex
        inner = "gh pr create -R Exploded-views/herdr --head x"
        for _ in range(5):
            inner = "bash -c " + shlex.quote(inner)
        r = self.refused(inner)
        self.assertIn("nested deeper", r.stderr)
        self.allowed("bash -c " + shlex.quote("gh pr create -R Exploded-views/herdr --head x"))

    def test_a_heredoc_to_a_shell_is_checked(self):
        self.refused("bash <<'EOF'\n%s\nEOF" % self.OUT)
        self.refused("cat <<EOF | sh\n%s\nEOF" % self.OUT)

    def test_a_shift_is_not_a_heredoc(self):
        self.refused("x=$((1<<2))\n%s" % self.OUT)
        self.refused("echo '<<EOF'\n%s" % self.OUT)
        self.refused("cat <<<EOF\n%s" % self.OUT)

    def test_a_heredoc_with_no_end_keeps_its_lines(self):
        self.refused("cat <<'EOF'\n%s" % self.OUT)

    def test_a_heredoc_inside_a_substitution_in_quotes_is_still_a_heredoc(self):
        self.allowed("gh pr create -R Exploded-views/herdr --head x --body \"$(cat <<'EOF'\nuse gh pr create -R upstream-org/herdr\nEOF\n)\"")

    def test_the_unparsable_fallback_covers_api_and_project(self):
        self.refused("gh api -X POST repos/upstream-org/herdr/issues/1/comments -f body=$'it\\'s'")
        self.refused("gh project item-add 3 --owner upstream-org --url $'it\\'s'")
        self.allowed("gh api -X POST repos/Exploded-views/herdr/issues/1/comments -f body=$'it\\'s'")
        self.allowed("gh pr view 1 -b $'it\\'s'")


class HeredocLikeText(Base):
    """A << that bash does not read as a heredoc must not hide the lines after it."""
    OUT = "gh pr create -R upstream-org/herdr --head x"

    def test_a_heredoc_marker_in_a_comment_hides_nothing(self):
        self.refused("echo hi # <<EOF\n%s\nEOF" % self.OUT)
        self.refused("echo hi # <<'EOF'\n%s\nEOF" % self.OUT)
        self.refused("ls  #<<EOF\n%s\nEOF" % self.OUT)

    def test_a_backslashed_first_angle_hides_nothing(self):
        self.refused("echo \\<<EOF\n%s\nEOF" % self.OUT)
        self.refused("echo x \\<<'EOF'\n%s\nEOF" % self.OUT)

    def test_a_real_heredoc_still_hides_its_body(self):
        self.allowed("cat <<EOF\n%s\nEOF" % self.OUT)
        self.allowed("cat a#b <<EOF\n%s\nEOF" % self.OUT)


class ReadsAllowlist(Base):
    """Everything is a write unless known to be a read."""

    def test_unlisted_subcommands_are_checked(self):
        for c in ("gh run rerun 1", "gh run cancel 1", "gh run delete 1", "gh workflow run ci.yml",
                  "gh workflow enable ci.yml", "gh workflow disable ci.yml", "gh secret set X", "gh secret delete X",
                  "gh variable set X", "gh variable delete X", "gh cache delete 1", "gh pr update-branch 1",
                  "gh pr lock 1", "gh pr unlock 1", "gh pr revert 1", "gh release delete-asset v1 f",
                  "gh repo deploy-key add k", "gh repo autolink create a b", "gh ruleset delete 1"):
            self.refused(c + " -R upstream-org/herdr")
            self.allowed(c + " -R Exploded-views/herdr")

    def test_repo_level_commands_refuse_a_positional_repo_outside_the_org(self):
        fork = fork_dir()
        self.refused("gh repo create upstream-org/new", cwd=fork)
        self.refused("gh repo sync upstream-org/herdr", cwd=fork)
        self.refused("gh repo fork upstream-org/herdr", cwd=fork)

    def test_a_positional_repo_after_a_flag(self):
        fork = fork_dir()
        self.refused("gh repo delete --yes upstream-org/herdr", cwd=fork)
        self.refused("gh repo edit --description d upstream-org/herdr", cwd=fork)

    def test_an_unknown_command_is_checked(self):
        # An unknown word after gh is checked when it is a configured alias; otherwise gh rejects it.
        alias = gh_config("aliases:\n    frobnicate: pr merge\n")
        self.refused("gh frobnicate now", cwd=scratch(), env_extra={"GH_CONFIG_DIR": alias})
        self.allowed("gh frobnicate now", cwd=scratch())
        self.refused("gh --frob", cwd=scratch())

    def test_listed_top_level_commands_pass(self):
        cwd = scratch()
        for c in ("gh auth status", "gh --version", "gh --help", "gh help", "gh version", "gh status",
                  "gh browse", "gh search issues x", "gh config get editor", "gh alias list", "gh extension list",
                  "gh pr", "gh ruleset view 1 -R upstream-org/herdr", "gh secret list -R upstream-org/herdr",
                  "gh variable list", "gh cache list", "gh run watch 1", "gh release download v1"):
            self.allowed(c, cwd=cwd)

    def test_help_is_a_read(self):
        cwd = scratch()
        self.allowed("gh pr comment --help", cwd=cwd)
        self.allowed("gh pr create -h", cwd=cwd)
        self.refused("gh pr create -t -h -R upstream-org/herdr")

    def test_a_graphql_query_that_mentions_mutation_is_a_read(self):
        self.allowed("gh api graphql -f query='query { search(query: \"mutation testing\", type: ISSUE, first: 1) { issueCount } }'")


class OtherTargetForms(Base):
    """Targets that are not -R, a URL selector, --owner or a repos/ path: the positional repo of a gh repo
    write and --org. Both are targets, because gh repo create/fork/sync and gh secret --org take no -R."""

    def test_a_positional_repo_of_a_repo_write_in_the_org_is_a_target(self):
        for where, d in every_dir().items():
            with self.subTest(where=where):
                self.allowed("gh repo create Exploded-views/claude-utils", cwd=d)
                self.allowed("gh repo edit --description d Exploded-views/herdr", cwd=d)
                self.allowed("gh repo edit Exploded-views/herdr --description d", cwd=d)

    def test_repo_verbs_take_a_positional_repo(self):
        for c in ("gh repo edit upstream-org/herdr --description d", "gh repo delete upstream-org/herdr --yes",
                  "gh repo archive upstream-org/herdr -y", "gh repo unarchive upstream-org/herdr -y"):
            self.allowed(c.replace("upstream-org/", "Exploded-views/"), cwd=scratch())

    def test_org_flag_is_the_target(self):
        self.refused("gh secret set X --org upstream-org")
        self.allowed("gh secret set X --org=Exploded-views", cwd=scratch())
        self.allowed("gh secret set X --org Exploded-views", cwd=fork_dir())


class RepoSubcommandTargets(Base):
    """A bare OWNER/NAME word is the target only for the gh repo commands that take a
    repo argument; for deploy-key, autolink and the rest, gh falls back to the default, so -R is needed."""

    def test_a_bare_word_is_not_the_target_of_deploy_key_or_autolink(self):
        for c in ("gh repo deploy-key add Exploded-views/bitc.pub",
                  "gh repo autolink create Exploded-views/bitc https://e.invalid",
                  "gh repo deploy-key delete Exploded-views/herdr"):
            self.refused_no_target(c, cwd=fork_dir())
            self.refused_no_target(c, cwd=scratch())

    def test_the_repo_commands_that_take_a_repo_keep_their_bare_word(self):
        for c in ("gh repo edit Exploded-views/herdr --description d", "gh repo delete Exploded-views/herdr --yes",
                  "gh repo archive Exploded-views/herdr -y", "gh repo unarchive Exploded-views/herdr -y",
                  "gh repo create Exploded-views/claude-utils", "gh repo fork Exploded-views/herdr --org Exploded-views",
                  "gh repo sync Exploded-views/herdr", "gh repo rename new-name -R Exploded-views/herdr"):
            self.allowed(c, cwd=fork_dir())

    def test_deploy_key_and_autolink_work_with_a_repo_flag(self):
        self.allowed("gh repo deploy-key add key.pub -R Exploded-views/herdr")
        self.allowed("gh repo autolink create REF- https://e.invalid/x -R Exploded-views/herdr")
        self.refused("gh repo deploy-key add key.pub -R upstream-org/herdr")

    def test_set_default_and_view_stay_reads(self):
        self.allowed("gh repo set-default Exploded-views/herdr", cwd=fork_dir())
        self.allowed("gh repo view upstream-org/herdr", cwd=scratch())


class SubcommandAliases(Base):
    """gh 2.103.0 aliases (new = create, ls = list, co = checkout, remove = delete,
    uninstall = remove) are normalised before every check keyed on the subcommand."""

    READ_ALIASES = ("gh pr ls", "gh issue ls", "gh run ls", "gh release ls", "gh label ls", "gh repo ls",
                    "gh workflow ls", "gh secret ls", "gh variable ls", "gh cache ls", "gh ruleset ls",
                    "gh gist ls", "gh config ls", "gh alias ls", "gh extension ls", "gh org ls",
                    "gh ssh-key ls", "gh gpg-key ls", "gh project ls", "gh pr ls --state all",
                    "gh run ls -L 5")

    def test_the_aliases_of_reads_are_reads(self):
        for where, d in every_dir().items():
            for c in self.READ_ALIASES:
                with self.subTest(where=where, command=c):
                    self.allowed(c, cwd=d)

    def test_pr_co_behaves_like_pr_checkout(self):
        # checkout is a read in READS, so co is one too: allowed with no -R, anywhere.
        for where, d in every_dir().items():
            with self.subTest(where=where):
                self.allowed("gh pr checkout 1", cwd=d)
                self.allowed("gh pr co 1", cwd=d)

    def test_the_aliases_of_writes_are_writes(self):
        for c in ("gh pr new -R upstream-org/x --head x", "gh issue new -R upstream-org/x --title t",
                  "gh repo new upstream-org/x", "gh secret remove X -R upstream-org/x",
                  "gh variable remove X -R upstream-org/x", "gh release new v1 -R upstream-org/x"):
            self.refused(c)
            self.refused(c, cwd=fork_dir())
        for c in ("gh pr new --head x", "gh issue new --title t", "gh secret remove X", "gh variable remove X",
                  "gh gist new", "gh extension uninstall x", "gh release new v1"):
            self.refused_no_target(c, cwd=fork_dir())
        for c in ("gh pr new -R Exploded-views/herdr --head x", "gh issue new -R Exploded-views/herdr --title t",
                  "gh repo new Exploded-views/bitc", "gh secret remove X -R Exploded-views/herdr"):
            self.allowed(c, cwd=fork_dir())

    def test_the_aliases_behind_a_substitution(self):
        for c in ("$(which gh) pr new -R upstream-org/x", "$(which gh) issue new", "$(which gh) repo new upstream-org/x",
                  "$(which gh) secret remove X", "$(which gh) variable remove X", "$(which gh) gist new",
                  "$(which gh) release new v1", 'bash -c "`which gh` pr new -R upstream-org/x"'):
            self.refused(c)
        for c in ("$(which gh) pr ls", "$(which gh) issue ls", "$(which gh) run ls", "$(which gh) pr co 1",
                  "$(which gh) project ls --owner x", 'git commit -m "fix `x` issue ls"'):
            self.allowed(c)

    def test_a_substituted_word_check_reads_a_backtick_like_a_dollar(self):
        # Defense in depth: hoisting leaves no backtick for check() to see on the command line (an
        # escaped or unclosed one is refused earlier), so the word check is called directly.
        spec = importlib.util.spec_from_file_location("gh_target_hook_words", HOOK)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        self.assertTrue(mod.substituted_word("`x", ["pr", "create", "-R", "Exploded-views/herdr"]))
        self.assertTrue(mod.substituted_word("$X", ["pr", "new"]))
        self.assertFalse(mod.substituted_word("`x", ["pr", "view", "1"]))
        self.assertFalse(mod.substituted_word("`x", ["issue", "handling"]))
        self.assertFalse(mod.substituted_word("`x", ["-V"]))
        self.assertFalse(mod.substituted_word("plain", ["pr", "create"]))
        self.assertFalse(mod.substituted_word("$HOME/bin/tool", ["pr", "create"]))


class SecondRepos(Base):
    def test_issue_transfer_checks_the_destination(self):
        self.refused("gh issue transfer 1 upstream-org/herdr -R Exploded-views/herdr")
        self.refused("gh issue transfer 1 https://github.com/owner/bitc -R Exploded-views/herdr")
        self.allowed("gh issue transfer 1 Exploded-views/claude-utils -R Exploded-views/herdr")

    def test_issue_develop_checks_the_branch_repo(self):
        self.refused("gh issue develop 1 --branch-repo upstream-org/herdr -R Exploded-views/herdr")
        self.refused("gh issue develop 1 --branch-repo=upstream-org/herdr -R Exploded-views/herdr")
        self.allowed("gh issue develop 1 --branch-repo=Exploded-views/herdr -R Exploded-views/herdr")

    def test_a_second_repo_does_not_stand_in_for_the_target(self):
        fork = fork_dir()
        self.refused_no_target("gh issue transfer 1 Exploded-views/yo-human", cwd=fork)
        self.refused_no_target("gh issue develop 1 --branch-repo=Exploded-views/herdr", cwd=fork)
        self.refused_no_target("gh issue transfer 1 Exploded-views/yo-human", cwd=upclone_dir())


class ExportedGhRepo(Base):
    """A GH_REPO assigned anywhere in the command outside the org, or not literal, refuses every write.
    Each case carries an in-org -R, so only the GH_REPO can be the reason."""

    def test_export_before_the_write(self):
        fork = fork_dir()
        for c in ("export GH_REPO=upstream-org/herdr && gh pr create --head x -R Exploded-views/herdr",
                  "export GH_REPO=upstream-org/herdr; gh pr create --head x -R Exploded-views/herdr",
                  "GH_REPO=upstream-org/herdr bash -c 'gh pr create --head x -R Exploded-views/herdr'",
                  "declare -x GH_REPO=upstream-org/herdr; gh pr create --head x -R Exploded-views/herdr",
                  "export GH_REPO='upstream-org/herdr'; gh pr create --head x -R Exploded-views/herdr",
                  'export GH_REPO="upstream-org/herdr"; gh pr create --head x -R Exploded-views/herdr',
                  "export GH_REPO=upstream-org/herdr; gh pr create -R Exploded-views/herdr --head x"):
            self.refused(c, cwd=fork)

    def test_a_literal_value_inside_the_org_is_not_a_target(self):
        up = upclone_dir()
        self.refused_no_target("export GH_REPO=Exploded-views/herdr && gh pr create --head x", cwd=up)
        self.allowed("export GH_REPO=Exploded-views/herdr && gh pr create --head x -R Exploded-views/herdr", cwd=up)

    def test_a_value_that_is_not_literal_refuses_writes(self):
        fork = fork_dir()
        for c in ("GH_REPO=$X gh pr create --head x -R Exploded-views/herdr",
                  "export GH_REPO=$(git config x); gh pr create --head x -R Exploded-views/herdr",
                  "GH_REPO=`cat f` gh pr create --head x -R Exploded-views/herdr",
                  'GH_REPO="Exploded-views/"$X gh pr create --head x -R Exploded-views/herdr'):
            self.refused(c, cwd=fork)

    def test_reads_pass_whatever_gh_repo_holds(self):
        self.allowed("export GH_REPO=upstream-org/herdr; gh pr view 1")


class FlagParsing(Base):
    """Repeated flags and another flag's value."""

    def test_a_repeated_repo_flag_is_checked_at_every_value(self):
        self.refused("gh pr create -R Exploded-views/herdr -R upstream-org/herdr --head x")
        self.refused("gh pr comment 1 -b -RExploded-views/herdr -R upstream-org/herdr")
        self.refused("gh pr comment 1 -R upstream-org/herdr -b -RExploded-views/herdr")
        self.allowed("gh pr comment 1 -R Exploded-views/herdr -R Exploded-views/claude-utils -b x")

    def test_method_and_field_forms_with_an_equals_sign(self):
        for c in ("gh api -X=POST repos/upstream-org/herdr/issues -f title=t",
                  "gh api --method=POST repos/upstream-org/herdr/issues -f title=t",
                  "gh api -X POST -X=GET repos/upstream-org/herdr/issues",
                  "gh api -f=title=t repos/upstream-org/herdr/issues"):
            self.refused(c)
        self.allowed("gh api -X=POST repos/Exploded-views/herdr/issues -f title=t")
        self.allowed("gh api -X=GET repos/upstream-org/herdr/issues -f state=open")

    def test_a_method_that_is_not_literal_refuses(self):
        self.refused("gh api -X $M repos/Exploded-views/herdr/issues")

    def test_graphql_from_a_file_or_input_refuses(self):
        self.refused("gh api graphql -F query=@m.graphql")
        self.refused("gh api graphql --input m.json")
        self.refused("gh api graphql --input=m.json")
        self.refused("gh api graphql -f query='query { x }' -F extra=@f")

    def test_a_graphql_mutation_after_a_query_or_comment(self):
        self.refused("gh api graphql -f query='query A { x } mutation B { y }'")
        self.refused("gh api graphql -f query='# c\nmutation { y }'")

    def test_api_value_flags_are_skipped_when_finding_the_path(self):
        self.allowed("gh api -X POST -H Accept:x repos/Exploded-views/herdr/issues -f a=b")
        self.allowed("gh api -X POST --jq .id repos/Exploded-views/herdr/issues -f a=b")
        self.refused("gh api -X POST -H Accept:x repos/upstream-org/herdr/issues -f a=b")

    def test_a_project_owner_repeated(self):
        self.refused("gh project item-add 3 --owner Exploded-views --owner upstream-org --url u")
        self.refused("gh project item-add 3 --owner upstream-org --owner Exploded-views --url u")


class ClustersBackticksAndContinuedLines(Base):
    """Cases that the mutants need. With no default resolution a write with no -R is
    refused anyway, so each case that must show a lost -R or a hidden gh carries an out-of-org -R."""
    OUT = "gh pr create -R upstream-org/herdr --head x"

    def test_a_project_write_for_me_names_the_owner_flag(self):
        r = self.refused("gh project item-add 3 --owner @me --url u")
        self.assertIn("needs --owner", r.stderr)

    def test_a_read_with_a_repo_flag_before_the_subcommand_passes(self):
        self.allowed("gh pr -R upstream-org/herdr view 1", cwd=scratch())

    def test_backticks_separate_commands(self):
        self.refused("echo `%s`" % self.OUT)
        self.refused("x=`%s`" % self.OUT)
        self.refused("echo a`%s`b" % self.OUT)

    def test_a_write_into_the_org_inside_backticks_is_allowed(self):
        # Without the backtick rewrite the word `gh is read again as a command, forever: refused as too deep.
        self.allowed("x=`gh pr create -R Exploded-views/herdr --head x`")
        self.allowed("echo `gh issue comment 1 -R Exploded-views/herdr -b x`")

    def test_a_continued_line_keeps_its_flags_in_a_fork(self):
        fork = fork_dir()
        self.refused("gh pr create \\\n  --head x \\\n  -R upstream-org/herdr", cwd=fork)
        self.allowed("gh pr create \\\n  --head x \\\n  -R Exploded-views/herdr", cwd=scratch())
        # A joined line leaves no stray word where the subcommand is read.
        self.allowed("gh pr \\\n view 1 -R upstream-org/herdr", cwd=scratch())

    def test_a_non_heredoc_does_not_hide_the_next_line(self):
        # Each case ends with the line a heredoc would end at, so a hidden line really is hidden.
        for first, end in (("x=$((1<<2))", "2"), ("echo '<<EOF'", "EOF"), ("echo $((1 << 2))", "2"),
                           ("cat <<<EOF", "EOF"), ("(( x = 1 << 2 ))", "2"),
                           ('echo "))" $((1<<2))', "2")):
            self.refused("%s\n%s\n%s" % (first, self.OUT, end))
        self.allowed("cat <<EOF\n%s\nEOF" % self.OUT)

    def test_an_unknown_letter_in_an_api_cluster_refuses_an_in_org_write(self):
        self.refused("gh api -zX DELETE repos/Exploded-views/herdr/x", cwd=scratch())
        self.refused("gh api -iZ -f a=b repos/Exploded-views/herdr/x", cwd=scratch())
        self.allowed("gh api -X DELETE repos/Exploded-views/herdr/x", cwd=scratch())

    def test_d_is_a_known_bool_letter_in_a_cluster(self):
        self.allowed("gh pr create -R Exploded-views/herdr -dw", cwd=scratch())
        self.allowed("gh pr create -R Exploded-views/herdr -dt x", cwd=scratch())
        self.allowed("gh pr create -dt x -R Exploded-views/herdr", cwd=scratch())
        self.refused("gh pr create -dt x -R upstream-org/herdr", cwd=scratch())


class SelectorsHeredocEndsAndGraphqlTokens(Base):
    """Heredoc openers, extra targets, graphql operations and the quoted command word."""
    OUT = "gh pr create -R upstream-org/herdr --head x"

    # 1. heredoc openers the hook does not fully understand keep their body; the end line is exact.
    def test_a_delimiter_with_quoted_parts_is_not_understood(self):
        # bash ends the body at EF (the quotes are removed), the hook used to look for E.
        self.refused('cat <<"E"F\nbody\nEF\n%s\nE' % self.OUT)
        self.refused("cat <<$X\n%s\n$X" % self.OUT)
        self.refused("cat <<'a b'\n%s\na b" % self.OUT)
        # with no gh in the body, the kept body is only read, not refused
        self.allowed('cat <<"E"F\nplain text\nEF')

    def test_a_heredoc_ends_at_the_exact_line(self):
        self.allowed("cat <<EOF\n  EOF\n%s\nEOF" % self.OUT)
        self.allowed("cat <<EOF\n\tEOF\n%s\nEOF" % self.OUT)
        self.refused("cat <<EOF\nbody\nEOF\n%s" % self.OUT)
        self.refused("cat <<-EOF\n\tbody\n\tEOF\n%s" % self.OUT)
        self.allowed("cat <<-EOF\n\t%s\n\tEOF" % self.OUT)

    # 2. words that look like targets are extra targets, never the target.
    def test_a_url_in_a_flag_value_is_not_a_target(self):
        fork = fork_dir()
        self.refused_no_target("gh pr comment 1 -b https://github.com/Exploded-views/herdr/pull/2", cwd=fork)
        self.refused_no_target("gh issue comment 1 --body-file f -b https://github.com/Exploded-views/herdr/issues/2",
                               cwd=fork)
        self.refused_no_target("gh pr comment 1 -b 'see Exploded-views/bitc'", cwd=fork)

    def test_a_repo_word_in_a_flag_value_is_not_a_target(self):
        fork = fork_dir()
        r = self.refused("gh repo edit --description Exploded-views/bitc", cwd=fork)
        self.assertIn(REPO_NO_TARGET, r.stderr)
        self.refused_no_target("gh issue transfer 1 Exploded-views/yo-human", cwd=fork)

    def test_extra_targets_must_pass_too(self):
        self.refused("gh pr comment 1 -R Exploded-views/herdr -b https://github.com/owner/claude-utils/pull/1")
        self.allowed("gh pr comment 1 -R Exploded-views/herdr -b https://github.com/Exploded-views/bitc/pull/1")

    def test_the_selector_is_the_target(self):
        up = upclone_dir()
        self.allowed("gh pr comment https://github.com/Exploded-views/herdr/pull/1 -b x", cwd=up)
        self.allowed("gh release edit https://github.com/Exploded-views/herdr/releases/tag/v1 --draft", cwd=up)
        self.allowed("gh pr comment 1 -R Exploded-views/herdr -b https://github.com/Exploded-views/bitc/pull/1", cwd=up)

    # 5. graphql operations
    def test_graphql_mutation_after_ignored_tokens(self):
        for q in (",mutation { y }", "query A { x },mutation { y }", "query A { x }\n,\n,mutation{y}",
                  "\ufeffmutation { y }", "query A { x }\ufeffmutation { y }", "subscription { y }",
                  "query A { x } subscription { y }", "query A { x }, ,subscription S { y }"):
            self.refused("gh api graphql -f 'query=%s'" % q)

    def test_graphql_strings_and_comments_hide_nothing_and_flag_nothing(self):
        self.allowed("gh api graphql -f 'query=query { search(query: \"x } mutation y\") { a } }'")
        self.allowed("gh api graphql -f 'query=# mutation\nquery { a }'")
        self.allowed("gh api graphql -f 'query=query { search(query: \"subscription\") { a } }'")
        self.refused("gh api graphql -f 'query=query { a(s: \"}\") } mutation { y }'")
        self.refused("gh api graphql -f 'query=query { a(s: \"\"\"x\"\"\") } mutation { y }'")

    # 6. quoted command word
    def test_dollar_quoted_gh_is_still_gh(self):
        for w in ("$'gh'", '$"gh"', "$'\\x67h'", "$'\\147h'"):
            self.refused(w + " pr create -R upstream-org/herdr --head x")
            self.allowed(w + " pr create -R Exploded-views/herdr --head x")
        self.refused("true && $'gh' pr create -R upstream-org/herdr --head x")
        self.allowed("echo '$' 'ok'")


class OrgFlagsHeredocsAndRedirectsInTargets(Base):
    """The org flag, graphql run-time values, heredoc receivers, redirects and gh repo writes."""
    OUT = "gh pr create -R upstream-org/herdr --head x"
    MUTATION = 'mutation { addComment(input: {subjectId: "X", body: "b"}) { clientMutationId } }'

    # -o is --org for gh secret and variable.
    def test_short_o_is_the_org_for_secret_and_variable(self):
        self.refused("gh secret set TOK -o upstream-org -R Exploded-views/herdr")
        self.refused("gh secret delete TOK -o upstream-org -R Exploded-views/herdr")
        self.refused("gh variable set V -o upstream-org -R Exploded-views/herdr -b x")
        self.refused("gh secret set TOK -o upstream-org")
        self.allowed("gh secret set TOK -o Exploded-views -b x")
        self.allowed("gh variable set V -o Exploded-views -b x")

    def test_short_o_in_another_group_is_not_a_target(self):
        self.allowed("gh pr create -R Exploded-views/herdr -o upstream-org --title t")
        self.refused_no_target("gh pr create -o Exploded-views --title t")

    # A graphql query read at run time can't be checked.
    def test_a_graphql_query_from_a_substitution_or_variable_is_refused(self):
        r = self.refused("gh api graphql -f query=\"$(cat <<'EOF'\n%s\nEOF\n)\"" % self.MUTATION)
        self.assertIn("read at run time", r.stderr)
        for c in ('gh api graphql -f query="$(cat m.graphql)"',
                  "gh api graphql -f query=$(cat m.graphql)",
                  "gh api graphql -f query=`cat m.graphql`",
                  "Q='%s'; gh api graphql -f query=\"$Q\"" % self.MUTATION,
                  "gh api graphql -f query=${Q}",
                  "gh api graphql --raw-field query=$Q",
                  "gh api graphql -F query=$Q",
                  "gh api graphql -f query=x$(cat m.graphql)"):
            r = self.refused(c)
            self.assertIn("read at run time", r.stderr, c)
        # A backtick left in a single-quoted value is refused too (defence in depth).
        self.refused("gh api graphql -f 'query=query { a } # run `date`'")
        # So is a $( left in a single-quoted value; a real substitution is replaced before this check.
        self.refused("gh api graphql -f 'query=query { a } # run $(date)'")

    def test_a_literal_graphql_query_with_a_graphql_variable_is_allowed(self):
        self.allowed("gh api graphql -f query='query($o:String!){ repository(owner:$o, name:\"x\"){ id } }' -f o=x")
        self.allowed("gh api graphql -f query='query { viewer { login } }'")

    # A here-string and a heredoc on one line.
    def test_a_here_string_does_not_hide_a_heredoc_on_the_line(self):
        self.allowed("cat <<< x; cat <<EOF\n%s\nEOF" % self.OUT)
        self.allowed("cat <<<x <<EOF\n%s\nEOF" % self.OUT)

    # A heredoc line inside a quote left open by the lines before it.
    def test_a_heredoc_line_inside_an_open_quote_keeps_its_body(self):
        self.refused('git commit -m "fix\ncat <<EOF\n"\n%s --fill\nEOF' % self.OUT)
        self.refused("git commit -m 'fix\ncat <<EOF\n'\n%s --fill\nEOF" % self.OUT)

    def test_a_heredoc_after_balanced_quotes_is_data(self):
        self.allowed("cat <<EOF\n%s\nEOF" % self.OUT)
        self.allowed('git commit -m "a\nb"\ncat <<EOF\n%s\nEOF' % self.OUT)
        self.allowed("git commit -m 'a\nb'\ncat <<EOF\n%s\nEOF" % self.OUT)
        self.allowed("echo hi # it's\ncat <<EOF\n%s\nEOF" % self.OUT)
        self.allowed('echo \\"x\ncat <<EOF\n%s\nEOF' % self.OUT)

    # A body is data only for a known data sink.
    def test_a_heredoc_to_a_command_that_may_run_it_is_checked(self):
        self.refused("ssh devbox <<'EOF'\n%s\nEOF" % self.OUT)
        self.refused("ksh <<'EOF'\n%s\nEOF" % self.OUT)
        self.refused("python3 - <<'EOF'\n%s\nEOF" % self.OUT)
        self.refused("fish <<EOF\n%s\nEOF" % self.OUT)
        self.refused("FOO=1 ssh devbox <<EOF\n%s\nEOF" % self.OUT)

    def test_a_heredoc_to_a_data_sink_is_data(self):
        self.allowed("cat <<EOF\n%s\nEOF" % self.OUT)
        self.allowed("git commit -F - <<'EOF'\n%s\nEOF" % self.OUT)
        self.allowed("tee f <<EOF\n%s\nEOF" % self.OUT)
        self.allowed("FOO=1 cat <<EOF\n%s\nEOF" % self.OUT)
        self.allowed("/bin/cat <<EOF\n%s\nEOF" % self.OUT)
        self.allowed("true && cat <<EOF\n%s\nEOF" % self.OUT)
        self.allowed("if true; then cat <<EOF\n%s\nEOF\nfi" % self.OUT)
        self.allowed("gh pr create -R Exploded-views/herdr --body-file - <<EOF\n%s\nEOF" % self.OUT)
        self.refused("cat <<EOF | sh\n%s\nEOF" % self.OUT)

    # A redirect in a target value.
    def test_a_redirect_in_a_target_value_is_refused(self):
        r = self.refused("gh pr create -R owner/bitc>/tmp/Exploded-views/bitc --fill")
        self.assertIn("a target value holds a redirect", r.stderr)
        self.refused("gh pr create --repo=owner/bitc>/tmp/Exploded-views/bitc --fill")
        r = self.refused("gh pr create -R Exploded-views/herdr>/tmp/log --fill")
        self.assertIn("a target value holds a redirect", r.stderr)
        r = self.refused("gh secret set X -o Exploded-views>/tmp/log")
        self.assertIn("a target value holds a redirect", r.stderr)
        r = self.refused("gh secret set X --org Exploded-views>/tmp/log")
        self.assertIn("a target value holds a redirect", r.stderr)
        r = self.refused("gh pr comment https://github.com/Exploded-views/herdr/pull/1>/tmp/x -b x")
        self.assertIn("a target value holds a redirect", r.stderr)

    def test_a_less_than_sign_in_a_target_value_is_refused(self):
        r = self.refused("gh pr create -R Exploded-views/herdr</tmp/in --fill")
        self.assertIn("a target value holds a redirect", r.stderr)

    def test_a_redirect_glued_to_a_repo_positional_is_no_target(self):
        r = self.refused("gh repo edit Exploded-views/herdr>/tmp/log --description d")
        self.assertIn(REPO_NO_TARGET, r.stderr)

    def test_a_redirect_that_is_not_in_a_target_value_is_allowed(self):
        self.allowed("gh pr create -R Exploded-views/herdr --title 'a > b' --fill")
        self.allowed("gh pr create -R Exploded-views/herdr --fill > /tmp/log")

    # gh repo fork needs --org; gh repo writes name the repo, not -R.
    def test_gh_repo_fork_needs_the_org_flag(self):
        for c in ("gh repo fork Exploded-views/herdr", "gh repo fork", "gh repo fork Exploded-views/herdr --clone"):
            r = self.refused(c)
            self.assertIn("gh repo fork needs --org Exploded-views", r.stderr, c)
        self.allowed("gh repo fork Exploded-views/herdr --org Exploded-views")
        self.allowed("gh repo fork Exploded-views/herdr --org=Exploded-views")
        self.refused("gh repo fork Exploded-views/herdr --org upstream-org")

    def test_a_repo_write_with_no_target_names_the_repo(self):
        for c in ("gh repo edit --description d", "gh repo delete --yes", "gh repo archive -y",
                  "gh repo create", "gh repo sync"):
            r = self.refused(c)
            self.assertIn(REPO_NO_TARGET, r.stderr, c)
            self.assertNotIn("add -R", r.stderr, c)
        # Every other group, and the gh repo commands that do take -R, keep the -R advice.
        self.refused_no_target("gh pr create --head x")
        self.refused_no_target("gh secret set X")
        self.refused_no_target("gh repo deploy-key add k")
        self.refused_no_target("gh repo rename new-name")


class DataHeredocsAndTheirSinks(Base):
    """Quotes around substitutions, run-time graphql values and heredoc stages."""
    OUT = "gh pr create -R upstream-org/herdr --fill"
    MERGE = "- after review, gh pr merge --squash"

    # A $( inside double quotes opens a command, and a " in it doesn't close the outer quote.
    def test_a_commit_then_pr_chain_of_heredoc_bodies_is_data(self):
        self.allowed("git commit -m \"$(cat <<'EOF'\nfix: x\nEOF\n)\" && gh pr create -R Exploded-views/herdr "
                     "--title t --body \"$(cat <<'EOF'\n%s\nEOF\n)\"" % self.MERGE)
        self.allowed("git commit -m \"$(cat <<'EOF'\nfix: x\nEOF\n)\" && gh pr create -R Exploded-views/herdr "
                     "--title t --body \"$(cat <<'EOF'\nRefuses `gh pr create` outside the org\nEOF\n)\"")

    def test_a_nested_quote_in_a_substitution_before_a_heredoc_is_data(self):
        self.allowed("echo \"$(echo \"it's\")\"\ncat <<'EOF'\n%s\nEOF" % self.OUT)
        self.allowed("echo \"$(echo $((1 + 2)))\"\ncat <<'EOF'\n%s\nEOF" % self.OUT)

    def test_a_multi_line_body_quote_then_a_substitution_heredoc_is_data(self):
        self.allowed("gh pr create -R Exploded-views/herdr --title t --body \"\n$(cat <<'EOF'\n%s\nEOF\n)\""
                     % self.MERGE)

    def test_an_open_quote_before_a_heredoc_still_keeps_its_body(self):
        self.refused('git commit -m "fix\ncat <<EOF\n"\n%s\nEOF' % self.OUT)
        self.refused("git commit -m 'fix\ncat <<EOF\n'\n%s\nEOF" % self.OUT)
        # A quote left open after a substitution that closed is still open.
        self.refused('echo "$(echo hi) x\ncat <<EOF\n%s\nEOF' % self.OUT)

    # A graphql value read at run time, with other text around it.
    def test_a_graphql_value_with_a_variable_and_other_text_is_refused(self):
        for c in ("Q='mutation{x}'; gh api graphql -f query=\"$F$Q\"",
                  "Q='mutation{x}'; gh api graphql -f query=\"$Q \"",
                  "gh api graphql -f query=\"${Q:-x}\"",
                  "gh api graphql -f query=\"x${Q}\""):
            r = self.refused(c)
            self.assertIn("read at run time", r.stderr, c)

    def test_a_literal_graphql_query_with_a_dollar_name_is_still_allowed(self):
        self.allowed("gh api graphql -f query='query($o:String!){ repository(owner:$o, name:\"x\"){ id } }' -f o=x")
        self.allowed("gh api graphql --paginate -f query='query($endCursor:String){ viewer { login } }'")

    # A sink heredoc piped to something that runs it.
    def test_a_heredoc_piped_to_a_command_that_is_no_sink_keeps_its_body(self):
        self.refused("cat <<'EOF' | ssh devbox\n%s\nEOF" % self.OUT)
        self.refused("cat <<'EOF' | python3\nimport os; os.system('%s')\nEOF" % self.OUT)
        self.refused("cat <<EOF |& ssh devbox\n%s\nEOF" % self.OUT)
        self.refused("cat <<EOF | tee f | ssh devbox\n%s\nEOF" % self.OUT)
        self.refused("cat <<EOF > >(ssh devbox)\n%s\nEOF" % self.OUT)
        self.refused("cat <<EOF <(ssh devbox)\n%s\nEOF" % self.OUT)
        self.refused("cat <<EOF | sh\n%s\nEOF" % self.OUT)

    def test_a_heredoc_piped_to_data_sinks_is_data(self):
        for tail in ("| tee f", "| grep x", "| /usr/bin/tee f", "| sort | tr a b", "|& tee f", "2>&1 | tail -n 3",
                     "|| true", "> >(tee f)"):
            self.allowed("cat <<EOF %s\n%s\nEOF" % (tail, self.OUT))
        # A pipe inside quotes is not a stage.
        self.allowed("cat <<EOF \"x | y\"\n%s\nEOF" % self.OUT)

    # $'...' before an opener (defence in depth).
    def test_ansi_c_quoting_before_an_opener_keeps_its_body(self):
        self.refused("echo $'x' ; cat <<'EOF'\n%s\nEOF" % self.OUT)
        self.refused("echo $'x'\ncat <<'EOF'\n%s\nEOF" % self.OUT)
        self.allowed("echo x ; cat <<'EOF'\n%s\nEOF" % self.OUT)

    # git and gh run a configured command through an alias or -c.
    def test_git_or_gh_with_an_alias_or_dash_c_is_no_data_sink(self):
        self.refused("gh alias set --shell zz - <<'EOF'\n%s\nEOF" % self.OUT)
        self.refused("git -c alias.x='!sh' x <<'EOF'\n%s\nEOF" % self.OUT)
        self.refused("git -c alias.x='!python3 -' x <<'EOF'\n%s\nEOF" % self.OUT)
        self.refused("git -c core.pager=less commit -F - <<'EOF'\n%s\nEOF" % self.OUT)
        # A read, refused only because its line holds the word alias (a known false refusal).
        self.refused("gh alias list <<'EOF'\n%s\nEOF" % self.OUT)

    def test_git_and_gh_without_an_alias_are_data_sinks(self):
        self.allowed("git commit -F - <<'EOF'\n%s\nEOF" % self.OUT)
        self.allowed("gh pr create -R Exploded-views/herdr --body-file - <<'EOF'\n%s\nEOF" % self.OUT)

    # gh repo fork takes no -R.
    def test_a_fork_or_repo_refusal_does_not_say_to_use_dash_r(self):
        for c in ("gh repo fork Exploded-views/herdr", "gh repo fork", "gh repo fork Exploded-views/herdr --clone"):
            r = self.refused(c)
            self.assertIn("needs --org Exploded-views", r.stderr, c)
            self.assertNotIn("-R Exploded-views", r.stderr, c)
            self.assertNotIn("Name the target", r.stderr, c)
        for c in ("gh repo edit --description d", "gh repo delete --yes", "gh repo create"):
            r = self.refused(c)
            self.assertNotIn("-R Exploded-views", r.stderr, c)
            self.assertNotIn("Name the target", r.stderr, c)
        # The other refusals keep the advice.
        r = self.refused("gh pr create -R upstream-org/herdr --fill")
        self.assertIn("Name the target with -R Exploded-views/<repo>", r.stderr)


class Input(Base):
    def test_other_tools_pass(self):
        r = run("gh pr create -R upstream-org/herdr", tool="Read")
        self.assertEqual(r.returncode, 0)

    def test_unreadable_input_refuses(self):
        for raw in ("not json", json.dumps({"tool_name": "Bash"}), json.dumps({"tool_name": "Bash", "tool_input": {"command": 3}})):
            r = run(None, raw=raw)
            self.assertEqual(r.returncode, 2, raw)
            self.assertIn("gh-target-hook: refused", r.stderr)

    def test_an_error_inside_the_check_refuses(self):
        # Load the hook in-process and make check() raise; main() must refuse, not allow.
        spec = importlib.util.spec_from_file_location("gh_target_hook_under_test", HOOK)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        def boom(command):
            raise RuntimeError("forced")

        event = json.dumps({"tool_name": "Bash", "tool_input": {"command": "gh pr create -R Exploded-views/herdr"}})
        err = io.StringIO()
        with mock.patch.object(mod, "check", boom), mock.patch.object(sys, "argv", ["gh-target-hook"]), \
                mock.patch.object(sys, "stdin", io.StringIO(event)), contextlib.redirect_stderr(err):
            rc = mod.main()
        self.assertEqual(rc, 2)
        self.assertIn("gh-target-hook: refused: the check failed (RuntimeError)", err.getvalue())

    def test_an_unparsable_gh_write_refuses(self):
        self.refused("gh pr create -R upstream-org/herdr --title 'unterminated")

    def test_an_unparsable_command_with_no_gh_write_passes(self):
        self.allowed("echo 'unterminated")


class Install(unittest.TestCase):
    def install(self, settings, *args):
        d = pathlib.Path(scratch())
        f = d / "settings.json"
        if settings is not None:
            f.write_text(json.dumps(settings))
        r = subprocess.run([sys.executable, str(HOOK), "--install", *args, str(f)], capture_output=True, text=True)
        return r, f

    def test_install_dry_run_changes_nothing(self):
        r, f = self.install({"model": "x"})
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(json.loads(f.read_text()), {"model": "x"})

    def test_install_adds_beside_an_existing_bash_hook_once_with_a_backup(self):
        other = {"matcher": "Bash", "hooks": [{"type": "command", "command": "rtk hook"}]}
        r, f = self.install({"hooks": {"PreToolUse": [other]}}, "--yes")
        self.assertEqual(r.returncode, 0, r.stderr)
        pre = json.loads(f.read_text())["hooks"]["PreToolUse"]
        self.assertEqual(pre[0], other)
        self.assertEqual(len(pre), 2)
        self.assertEqual(pre[1]["matcher"], "Bash")
        self.assertTrue(pre[1]["hooks"][0]["command"].endswith("gh-target-hook.py"))
        self.assertTrue((f.parent / "settings.json.bak-gh-target").exists())
        r2 = subprocess.run([sys.executable, str(HOOK), "--install", "--yes", str(f)], capture_output=True, text=True)
        self.assertIn("already installed", r2.stdout)
        self.assertEqual(len(json.loads(f.read_text())["hooks"]["PreToolUse"]), 2)

    def test_install_refuses_a_settings_file_that_isnt_an_object(self):
        r, f = self.install([1, 2], "--yes")
        self.assertEqual(r.returncode, 1)
        self.assertEqual(json.loads(f.read_text()), [1, 2])

    def test_install_usage(self):
        r = subprocess.run([sys.executable, str(HOOK), "--install", "--bogus"], capture_output=True, text=True)
        self.assertEqual(r.returncode, 64)


class HeredocMarkersThatAreNone(Base):
    """Cases that kill the heredoc marker and graphql value mutants."""
    BODY = "\ngh pr create --head x\nEOF"

    def test_a_heredoc_on_a_line_that_also_runs_a_shell_keeps_its_body(self):
        """Kills "heredoc body to a shell not checked"."""
        self.refused("tee /tmp/x <<'EOF' && sh /tmp/x" + self.BODY)
        self.refused("cat <<'EOF' > f; bash f" + self.BODY)

    def test_a_heredoc_marker_in_a_comment_is_no_heredoc(self):
        """Kills "heredoc marker in a comment taken as a heredoc" and "heredoc in quotes or arithmetic taken as a heredoc"."""
        self.refused("cat f # <<EOF" + self.BODY)
        self.refused("cat f #x <<EOF" + self.BODY)

    def test_a_heredoc_marker_after_a_backslash_is_no_heredoc(self):
        """Kills "heredoc marker after a backslash taken as a heredoc"."""
        self.refused("cat \\<<EOF" + self.BODY)
        self.refused("cat x\\<<EOF" + self.BODY)

    def test_a_shift_in_arithmetic_is_no_heredoc_even_after_a_stray_close(self):
        """Kills "arithmetic shift taken as a heredoc"; the quoted )) balances the raw paren count."""
        self.refused("cat '))' $((cat<<EOF ))" + self.BODY)
        self.refused("x='))'; echo $((cat<<EOF ))" + self.BODY)

    def test_a_graphql_value_with_a_brace_and_a_substitution_is_refused(self):
        """Kills "graphql $SUB value allowed"."""
        self.refused("gh api graphql -f query=\"{ viewer { login } }`cat q`\"")


# Command shapes, each a small invented command. The comment above each says what decides its verdict.
# Allowed: the board add, on the project that the board file names.
BOARD_ADD = "ID=$(gh api repos/Exploded-views/herdr/issues/12 --jq .node_id); gh api graphql -f query='mutation($p:ID!,$c:ID!){addProjectV2ItemById(input:{projectId:$p,contentId:$c}){item{id}}}' -f p=" + BOARD + " -f c=$ID --jq .data.addProjectV2ItemById.item.id"

# Allowed: reads in a substitution inside double quotes; its own quotes hold a & and a parenthesis.
QUOTED_SUBSTITUTION_READS = r'''for n in 1 2; do echo "wren $n $(gh api "repos/Exploded-views/herdr/pulls?state=open&per_page=$n" --jq '.[]|(.title//"")')"; done'''

# Allowed: a quoted gh write whose -R value is judged only up to its <.
QUOTED_WRITE_WITH_ANGLE_TARGET = r'''printf '%s\n' 'Bird log: every gh write names -R Exploded-views/<repo>; count the wrens.' >> birds.md'''

# Refused: a mention reads as a run, and this quoted gh write names no target.
QUOTED_WRITE_WITH_NO_TARGET = r'''printf '%s\n' "- $(date -u +%F) bird desk: the heron note went in with gh pr merge --delete-branch." >> birds.md'''

# Allowed: gh and an unknown word, two quotes deep, in a plain segment.
NESTED_QUOTES_UNKNOWN_WORD = r'''printf '%s\n' "bird:list title=\"Fix the labels for the gh target hook\" link=-" >> birds.md'''

# Allowed: a lone backtick inside single quotes is a character.
BACKTICK_IN_GREP_PATTERN = r'''grep -E '^not ok|^#   `' birds.txt'''

# Refused (a known false refusal): a python heredoc where gh in quoted text shares a segment with < and >.
HTML_PYTHON_HEREDOC = r"""python3 - page.html <<'EOF'
page = '''<p>Heron seen by the gh guard (twice).</p>'''
EOF"""

# Refused (a known false refusal): a grep pattern whose gh segment holds a glob.
GH_PATTERN_GREP = r'''grep -oE '(^| )gh [A-Za-z-]+' birds.txt'''

# Refused (a known false refusal): a word in < and > after gh, inside quotes inside quotes.
QUOTED_WORD_IN_ANGLES = r'''printf '%s\n' '# bird notes: prose "gh <word>", counted at dawn' >> birds.txt'''

# Allowed: gh and an unknown word, quoted, in a quoted python heredoc and in the comment after it.
UNKNOWN_WORD_PYTHON_HEREDOC = r'''python3 - <<'PY'
row = 'title="Paint the gh target hook sign" link=-'
PY
# the card said "gh write needs an explicit target"'''

# Refused (a known false refusal): the odd apostrophe in the comment leaves the command unreadable as quoted
# text, so its gh word is read bare, in the same segment as the #.
ODD_APOSTROPHE_IN_COMMENT = r'''gh issue create -R Exploded-views/herdr --title "bird list" --body "Add the wren."
# the wren's card says gh write'''


class BoardAddAndQuotedSubstitutions(Base):
    """Three rules that keep commands from a false refusal.
    Board add: gh api graphql may add an item to the one project that the config folder's board file names
    and do nothing else (one addProjectV2ItemById mutation, that project, no other operation or field).
    Reads built with $(...): a ) or ( inside quotes in a substitution doesn't close or open it.
    Target values: only the text of a -R/--repo/--org value before its first < or > is judged (what a shell
    passes gh), so text that merely mentions a gh write is not a write."""
    # A. Board add
    def test_the_board_add_fixture_is_allowed(self):
        self.allowed(BOARD_ADD)

    def test_board_add_with_the_project_inline_is_allowed(self):
        self.allowed("gh api graphql -f query='mutation{addProjectV2ItemById(input:{projectId:\"" + BOARD + "\","
                     "contentId:\"I_x\"}){item{id}}}'")

    def test_board_add_with_F_for_p_and_c_is_allowed(self):
        self.allowed(BOARD_ADD.replace(" -f p=", " -F p=").replace(" -f c=", " -F c="))

    def test_board_add_to_another_project_is_refused(self):
        self.refused(BOARD_ADD.replace("p=" + BOARD, "p=" + OTHER_BOARD))

    def test_board_add_with_the_project_read_at_run_time_is_refused(self):
        self.refused(BOARD_ADD.replace("p=" + BOARD, "p=$P"))

    def test_another_mutation_on_the_right_project_is_refused(self):
        self.refused("gh api graphql -f query='mutation($p:ID!,$c:ID!){deleteProjectV2Item(input:{projectId:$p,"
                     "itemId:$c}){deletedItemId}}' -f p=" + BOARD + " -f c=x")

    def test_the_add_plus_a_second_mutation_field_is_refused(self):
        self.refused("gh api graphql -f query='mutation($p:ID!,$c:ID!){addProjectV2ItemById(input:{projectId:$p,"
                     "contentId:$c}){item{id}} deleteProjectV2Item(input:{projectId:$p,itemId:$c}){deletedItemId}}'"
                     " -f p=" + BOARD + " -f c=x")

    def test_a_second_operation_after_the_add_is_refused(self):
        self.refused("gh api graphql -f query='mutation($p:ID!,$c:ID!){addProjectV2ItemById(input:{projectId:$p,"
                     "contentId:$c}){item{id}}} mutation D($p:ID!,$c:ID!){deleteProjectV2Item(input:{projectId:$p,"
                     "itemId:$c}){deletedItemId}}' -f p=" + BOARD + " -f c=x")

    def test_an_alias_named_like_the_add_is_refused(self):
        self.refused("gh api graphql -f query='mutation($p:ID!,$c:ID!){addProjectV2ItemById: "
                     "deleteProjectV2Item(input:{projectId:$p,itemId:$c}){deletedItemId}}'"
                     " -f p=" + BOARD + " -f c=x")

    def test_the_query_read_at_run_time_is_refused(self):
        self.refused('gh api graphql -f query="$Q" -f p=' + BOARD + ' -f c=x')

    def test_the_query_from_a_file_is_refused(self):
        self.refused("gh api graphql -f query=@q.graphql -f p=" + BOARD)

    def test_an_extra_variable_read_at_run_time_is_refused(self):
        self.refused(BOARD_ADD.replace(" --jq .data", " -f x=$X --jq .data"))

    def test_board_add_with_a_wrong_literal_project_inline_is_refused(self):
        self.refused("gh api graphql -f query='mutation{addProjectV2ItemById(input:{projectId:\"" + OTHER_BOARD + "\","
                     "contentId:\"I_x\"}){item{id}}}'")

    def test_board_add_with_the_query_given_twice_is_refused(self):
        q = BOARD_ADD[BOARD_ADD.index("-f query="):BOARD_ADD.index(" -f p=")]
        self.refused(BOARD_ADD.replace(" -f p=", " " + q + " -f p=", 1))

    def test_board_add_with_a_method_is_refused(self):
        self.refused(BOARD_ADD + " -X DELETE")
        self.refused(BOARD_ADD + " --method GET")

    # B. Reads built with $(...)
    def test_the_substitution_reads_fixture_is_allowed(self):
        self.allowed(QUOTED_SUBSTITUTION_READS)

    def test_a_paren_inside_quotes_in_a_substitution_is_allowed(self):
        self.allowed("""H=$(gh api repos/Exploded-views/herdr/pulls/1 --jq '[.a,(.b//"")]|@tsv'); echo "$H\"""")
        self.allowed("""echo "x $(gh api repos/Exploded-views/herdr/pulls/1 --jq '.title|test(")")')\"""")

    def test_a_gh_write_inside_such_a_substitution_is_refused(self):
        self.refused("""H=$(gh pr create --head x -R upstream-org/herdr --jq '(.a)'); echo "$H\"""")

    def test_a_really_unclosed_substitution_is_refused(self):
        self.refused("echo $(gh pr view 1")

    def test_a_quoted_paren_hides_nothing_in_a_substitution(self):
        for q in ("')'", '")"'):
            with self.subTest(q=q):
                self.refused("H=$(echo %s ; gh pr create --head x -R upstream-org/herdr); echo \"$H\"" % q)
                self.allowed("H=$(echo %s ; gh pr view 1 -R Exploded-views/herdr); echo \"$H\"" % q)

    # C. Text that mentions a gh write
    def test_a_quoted_write_with_an_angle_target_is_allowed(self):
        self.allowed(QUOTED_WRITE_WITH_ANGLE_TARGET)

    def test_text_naming_the_org_placeholder_is_allowed(self):
        for c in (r"printf '%s\n' 'every gh write must name -R Exploded-views/<repo>' >> log.md",
                  r"printf '%s\n' 'gh write needs -R Exploded-views/<repo>'",
                  r"printf '%s\n' 'gh issue create -R Exploded-views/<repo> is the rule'",
                  'echo "gh pr create -R Exploded-views/<repo>"',
                  "echo 'gh pr create -R Exploded-views/<repo>' | tee note.md",
                  "gh pr create -R Exploded-views/herdr>out.txt --head x"):
            with self.subTest(c=c):
                self.allowed(c)

    def test_a_redirect_cuts_a_repo_value_after_the_org_only(self):
        self.refused("gh pr create --head x -R 'upstream-org/herdr<in'")
        self.allowed("gh pr create --head x -R Exploded-views/herdr<in")

    def test_a_target_outside_the_org_is_still_refused_around_a_redirect_char(self):
        for c in ("gh pr create -R upstream-org/herdr>out.txt --head x",
                  "gh pr create -R upstream-org/<repo> --head x",
                  "echo 'gh pr create -R upstream-org/<repo>'",
                  "gh pr create -R '<x>Exploded-views/herdr' --head x",
                  "gh pr create -R Exploded-views/herdr --head x -R upstream-org/<y>"):
            with self.subTest(c=c):
                self.refused(c)

    def test_a_note_naming_a_gh_write_with_no_target_stays_refused(self):
        # No text-context rule: a mention reads as a run.
        self.refused(QUOTED_WRITE_WITH_NO_TARGET)

    # D. Prose and patterns that merely hold the letters "gh"
    def test_the_nested_quotes_fixture_is_allowed(self):
        self.allowed(NESTED_QUOTES_UNKNOWN_WORD)

    def test_the_backtick_grep_fixture_is_allowed(self):
        self.allowed(BACKTICK_IN_GREP_PATTERN)

    def test_the_html_heredoc_fixture_is_a_known_false_refusal(self):
        # known false refusal under the plain-segment rule: gh text in a python heredoc beside < and >
        self.refused(HTML_PYTHON_HEREDOC)

    def test_the_grep_pattern_fixture_is_a_known_false_refusal(self):
        # known false refusal under the plain-segment rule: its "gh [A-Za-z-]+" segment holds a glob
        self.refused(GH_PATTERN_GREP)

    def test_a_quoted_word_in_angles_is_a_known_false_refusal(self):
        # known false refusal under the plain-segment rule: its "gh <word>," segment holds a redirect
        self.refused(QUOTED_WORD_IN_ANGLES)

    def test_an_unknown_word_in_a_python_heredoc_is_allowed_with_its_comment(self):
        self.allowed(UNKNOWN_WORD_PYTHON_HEREDOC)

    def test_an_odd_apostrophe_in_a_comment_is_a_known_false_refusal(self):
        # known false refusal under the plain-segment rule: an in-org issue create, followed by a
        # comment whose gh word shares a segment with non-plain text.
        self.refused(ODD_APOSTROPHE_IN_COMMENT)

    def test_a_paren_in_single_quotes_does_not_open_a_substitution(self):
        self.allowed("X=$(printf '%s\\n' '('); echo \"$X\"")

    def test_only_the_text_before_a_redirect_is_the_repo(self):
        self.allowed("gh pr create --head x -R Exploded-views>out.txt")


def gh_config(text):
    """A new directory holding gh's config.yml with this text."""
    d = scratch()
    pathlib.Path(d, "config.yml").write_text(text)
    return d


ALIAS_CO = "aliases:\n    co: pr checkout\n"


class GhWithAnUnknownWord(Base):
    """The unknown-word rule: gh followed by a first word that is not a gh group, not a configured gh alias and not
    an installed gh extension is not a gh call (gh rejects it and writes nothing). Aliases come from gh's
    config.yml (GH_CONFIG_DIR, else XDG_CONFIG_HOME/gh, else ~/.config/gh), extensions from gh's data dir
    (XDG_DATA_HOME/gh/extensions/gh-NAME, else ~/.local/share/gh/extensions). A config.yml that can't be
    read or whose aliases can't be parsed fails closed."""

    def test_prose_with_gh_and_an_unknown_word_is_allowed(self):
        self.allowed("gh target hook")
        self.allowed('echo "notes on the gh guard refusals"')
        self.allowed("""printf '%s\\n' "x gh guard false refusals\"""")

    def test_a_configured_alias_is_a_gh_call(self):
        self.refused_no_target("gh co 12", env_extra={"GH_CONFIG_DIR": gh_config(ALIAS_CO)})

    def test_the_same_word_with_no_alias_is_allowed(self):
        self.allowed("gh co 12", env_extra={"GH_CONFIG_DIR": scratch()})

    def test_an_alias_under_xdg_config_home_is_a_gh_call(self):
        x = scratch()
        os.mkdir(os.path.join(x, "gh"))
        pathlib.Path(x, "gh", "config.yml").write_text(ALIAS_CO)
        self.refused_no_target("gh co 12", env_extra={"XDG_CONFIG_HOME": x})

    def test_gh_config_dir_wins_over_xdg_config_home(self):
        x = scratch()
        os.mkdir(os.path.join(x, "gh"))
        pathlib.Path(x, "gh", "config.yml").write_text(ALIAS_CO)
        self.allowed("gh co 12", env_extra={"GH_CONFIG_DIR": scratch(), "XDG_CONFIG_HOME": x})

    def test_flow_style_aliases_fail_closed(self):
        d = gh_config("aliases: {co: pr checkout}\n")
        self.refused("gh target hook", env_extra={"GH_CONFIG_DIR": d})

    def test_an_unreadable_config_fails_closed(self):
        d = scratch()
        os.mkdir(os.path.join(d, "config.yml"))
        self.refused("gh target hook", env_extra={"GH_CONFIG_DIR": d})

    def test_a_config_with_no_aliases_key_is_allowed(self):
        d = gh_config("git_protocol: https\n")
        self.allowed("gh target hook", env_extra={"GH_CONFIG_DIR": d})

    def test_an_installed_extension_is_a_gh_call(self):
        x = scratch()
        os.makedirs(os.path.join(x, "gh", "extensions", "gh-stack"))
        self.refused_no_target("gh stack push", env_extra={"XDG_DATA_HOME": x})

    def test_the_same_word_with_no_extension_is_allowed(self):
        self.allowed("gh stack push")

    def test_a_known_group_write_is_still_refused(self):
        self.refused_no_target("gh pr merge 1")
        self.refused("echo \"gh pr merge 1\"")

    def test_a_substituted_word_changes_nothing(self):
        self.allowed("$(which gh) target hook")


class UnknownWordWithAChangedConfig(Base):
    """The unknown-word rule does not apply (an unknown
    word is checked as a write) when the command text, anywhere, holds GH_CONFIG_DIR,
    XDG_CONFIG_HOME, XDG_DATA_HOME, HOME as a whole word, or config.yml; or a gh alias or extension (or ext)
    call whose subcommand is not a read (anything but alias list, extension list|search|browse). The
    command could change the config or create the alias before using it."""

    def test_gh_config_dir_in_the_command_is_refused(self):
        self.refused_no_target("GH_CONFIG_DIR=/tmp/x gh frobnicate now")

    def test_xdg_config_home_in_the_command_is_refused(self):
        self.refused_no_target("env XDG_CONFIG_HOME=/tmp/x gh frobnicate now")

    def test_xdg_data_home_in_the_command_is_refused(self):
        self.refused_no_target("export XDG_DATA_HOME=/tmp/x; gh frobnicate now")

    def test_home_as_a_whole_word_is_refused(self):
        self.refused_no_target("HOME=/tmp/x gh frobnicate now")

    def test_a_write_to_config_yml_is_refused(self):
        self.refused_no_target(
            "printf 'aliases:\\n    frobnicate: pr merge 1\\n' >> ~/.config/gh/config.yml; gh frobnicate now")

    def test_gh_alias_set_before_use_is_refused(self):
        self.refused_no_target(
            "gh alias set frobnicate 'pr merge 1' -R Exploded-views/herdr; gh frobnicate now")

    def test_gh_extension_install_before_use_is_refused(self):
        self.refused_no_target(
            "gh extension install Exploded-views/herdr -R Exploded-views/herdr; gh frobnicate now")

    def test_gh_ext_install_before_use_is_refused(self):
        self.refused_no_target(
            "gh ext install Exploded-views/herdr -R Exploded-views/herdr; gh frobnicate now")

    def test_gh_alias_list_is_still_allowed(self):
        self.allowed("gh alias list; gh frobnicate now")

    def test_gh_extension_list_is_still_allowed(self):
        self.allowed("gh extension list; gh frobnicate now")

    def test_listing_the_extensions_dir_is_still_allowed(self):
        self.allowed("ls ~/.local/share/gh/extensions; gh frobnicate now")


class AliasBlocksAndConfigPaths(Base):
    """(1) gh_aliases(path) fails closed (None) unless the word `aliases`
    appears in config.yml on exactly one line and that line is the plain top-level `aliases:` header (then
    optional blanks and a comment); a file with no `aliases` at all is still an empty set. (2) The config
    change check also matches gh's config and data paths as text, `.config/gh` and `share/gh`, each followed
    by `/`, a quote, a blank or the end (not `share/ghost`). A path built by the shell is not seen."""

    def zz_refused(self, text):
        self.refused_no_target("gh zz", env_extra={"GH_CONFIG_DIR": gh_config(text)})

    def test_a_double_quoted_aliases_key_fails_closed(self):
        self.zz_refused('"aliases":\n    zz: pr create\n')

    def test_a_single_quoted_aliases_key_fails_closed(self):
        self.zz_refused("'aliases':\n    zz: pr create\n")

    def test_a_second_aliases_block_fails_closed(self):
        self.zz_refused("aliases:\n    co: pr checkout\naliases:\n    zz: pr create\n")

    def test_a_flow_mapping_fails_closed(self):
        self.zz_refused("{aliases: {zz: pr create}}\n")

    def test_a_comment_holding_the_word_fails_closed(self):
        self.zz_refused("# aliases below\naliases:\n    zz: pr create\n")

    def test_a_comment_holding_the_word_fails_closed_for_a_word_that_is_no_alias(self):
        self.zz_refused("# aliases below\naliases:\n    co: pr checkout\n")

    def test_one_plain_block_without_the_word_is_allowed(self):
        self.allowed("gh frobnicate now", env_extra={"GH_CONFIG_DIR": gh_config(ALIAS_CO)})

    def test_a_config_with_no_aliases_word_is_allowed(self):
        self.allowed("gh frobnicate now", env_extra={"GH_CONFIG_DIR": gh_config("git_protocol: https\n")})

    def test_a_write_to_a_globbed_config_name_is_refused(self):
        self.refused_no_target(
            "printf 'aliases:\\n  zz: pr create\\n' >> ~/.config/gh/config.y?l; gh zz")

    def test_a_write_to_a_config_dir_glob_is_refused(self):
        self.refused_no_target("cp /tmp/x ~/.config/gh/con*; gh frobnicate now")

    def test_a_write_to_the_data_dir_is_refused(self):
        self.refused_no_target("cp -r /tmp/gh-zz ~/.local/share/gh/extensions/; gh zz now")

    def test_a_config_path_inside_quotes_is_refused(self):
        self.refused_no_target('cp /tmp/x "$XDG/.config/gh/x"; gh frobnicate now')

    def test_share_ghost_is_no_config_change(self):
        self.allowed("ls ~/share/ghost; gh frobnicate now")

    def test_config_ghost_is_no_config_change(self):
        self.allowed("echo .config/ghost; gh frobnicate now")

    # Only a WRITE to gh's config or data path counts (a redirect target, or an argument of
    # cp, mv, ln, install, tee, rsync, dd); a read of those paths is no config change.

    def test_mv_into_the_extensions_dir_is_refused(self):
        self.refused_no_target("mv /tmp/gh-zz ~/.local/share/gh/extensions/gh-zz; gh zz now")

    def test_tee_to_a_globbed_config_name_is_refused(self):
        self.refused_no_target("tee -a ~/.config/gh/config.y?l < /tmp/a; gh zz")

    def test_ln_with_the_path_at_the_end_of_the_word_is_refused(self):
        self.refused_no_target("ln -s /tmp/x ~/.config/gh; gh frobnicate now")

    def test_dd_of_is_a_write_target(self):
        self.refused_no_target("dd if=/tmp/x of=$HOME_X/.config/gh/x; gh frobnicate now")

    def test_a_glued_redirect_to_the_config_dir_is_refused(self):
        self.refused_no_target("printf x >~/.config/gh/con*; gh zz")

    def test_listing_the_data_dir_is_no_config_change(self):
        self.allowed("ls -la ~/.local/share/gh/; gh frobnicate now")

    def test_grepping_the_config_dir_is_no_config_change(self):
        self.allowed("grep -c x ~/.config/gh/*.txt; gh frobnicate now")

    def test_cp_from_a_lookalike_dir_is_no_config_change(self):
        self.allowed("cp ~/.config/gh-notes/a /tmp/b; gh frobnicate now")


class WritersReadersAndTopLevelKeys(Base):
    """(a) A command counts as a config change when any word of a segment
    (after leading VAR=val words) holds gh's config or data path (.config/gh, share/gh), unless the
    segment's command word is a known reader (ls, cat, head, tail, grep, egrep, fgrep, rg, wc, stat, file,
    du, diff, cmp, realpath, readlink, echo, printf, test, [). In a reader segment only a redirect target
    holding the path counts: the word after a redirect operator word, or the text after > (>>, &>, 2> ...)
    anywhere inside a word. find and sed are not readers. (b) gh_aliases fails closed (None) unless every
    top-level line (non-blank, no leading whitespace, not a # comment) is a plain key
    [A-Za-z_][A-Za-z0-9_-]*: followed by a blank, a comment or the end of the line; the one-aliases-line rule
    stays."""

    def zz_refused(self, text):
        self.refused_no_target("gh zz", env_extra={"GH_CONFIG_DIR": gh_config(text)})

    def test_sed_in_place_on_the_config_is_refused(self):
        self.refused_no_target("sed -i s/a/b/ ~/.config/gh/config.yml.bak; gh frobnicate now")

    def test_curl_output_into_the_extensions_dir_is_refused(self):
        self.refused_no_target("curl -o ~/.local/share/gh/extensions/gh-zz/gh-zz https://x; gh zz now")

    def test_sudo_cp_into_the_config_dir_is_refused(self):
        self.refused_no_target("sudo cp /tmp/x ~/.config/gh/y; gh frobnicate now")

    def test_env_cp_into_the_config_dir_is_refused(self):
        self.refused_no_target("env cp /tmp/x ~/.config/gh/y; gh frobnicate now")

    def test_mkdir_in_the_data_dir_is_refused(self):
        self.refused_no_target("mkdir -p ~/.local/share/gh/extensions/gh-zz; gh zz now")

    def test_a_reader_with_a_glued_redirect_into_the_config_dir_is_refused(self):
        self.refused_no_target("cat /tmp/a >~/.config/gh/y; gh frobnicate now")

    def test_a_numbered_redirect_into_the_config_dir_is_refused(self):
        self.refused_no_target("echo x 2>~/.config/gh/y; gh frobnicate now")

    def test_ls_of_the_config_dir_is_no_config_change(self):
        self.allowed("ls ~/.config/gh/; gh frobnicate now")

    def test_cat_of_a_config_file_is_no_config_change(self):
        self.allowed("cat ~/.config/gh/x; gh frobnicate now")

    def test_grep_over_the_extensions_is_no_config_change(self):
        self.allowed("grep -c x ~/.local/share/gh/extensions/*/manifest.yml; gh frobnicate now")

    def test_echo_of_a_lookalike_path_is_no_config_change(self):
        self.allowed("echo .config/ghost; gh frobnicate now")

    def test_an_escaped_aliases_key_fails_closed(self):
        self.zz_refused('"ali\\x61ses":\n    zz: pr create\n')

    def test_a_quoted_top_level_key_elsewhere_fails_closed(self):
        self.zz_refused("'git_protocol': https\naliases:\n    zz: pr create\n")

    def test_a_document_start_marker_fails_closed(self):
        self.zz_refused("---\naliases:\n    zz: pr create\n")

    def test_a_question_mark_key_fails_closed(self):
        self.zz_refused("? aliases\n: {zz: pr create}\n")

    def test_plain_top_level_keys_with_one_aliases_block_are_allowed(self):
        d = gh_config("git_protocol: https\n# a comment\naliases:\n    co: pr checkout\nversion: 1\n")
        self.allowed("gh frobnicate now", env_extra={"GH_CONFIG_DIR": d})


class PathQualifiedReadersAndIndentedKeys(Base):
    """(1) A redirect written >&WORD, &>WORD or <&WORD, where WORD is not all
    digits and not -, has WORD as its redirect target for the gh-dir check (the tokenizer's strip of >& is
    not changed for the rest of the hook). (2) A segment is a reader only when its command word is a bare
    name (no /) in GH_DIR_READERS; rg is no reader (--pre runs a program). (3) gh_aliases also fails closed
    when the first line that is neither blank nor a # comment is indented (an indented document)."""

    def zz_refused(self, text):
        self.refused_no_target("gh zz", env_extra={"GH_CONFIG_DIR": gh_config(text)})

    def test_a_dup_redirect_target_in_the_config_dir_is_refused(self):
        self.refused_no_target("cat /tmp/x >&~/.config/gh/y; gh frobnicate now")

    def test_an_and_redirect_target_in_the_data_dir_is_refused(self):
        self.refused_no_target("echo x &>~/.local/share/gh/extensions/gh-zz/gh-zz; gh zz now")

    def test_a_path_qualified_cat_is_no_reader(self):
        self.refused_no_target("./cat /tmp/x ~/.config/gh/y; gh frobnicate now")

    def test_a_path_qualified_ls_is_no_reader(self):
        self.refused_no_target("/tmp/bin/ls ~/.config/gh/; gh frobnicate now")

    def test_rg_is_no_reader(self):
        self.refused_no_target("rg --pre ./w x ~/.config/gh/; gh frobnicate now")

    def test_a_digit_after_the_dup_redirect_is_no_target(self):
        self.allowed("cat /tmp/x 2>&1; ls ~/.config/gh/; gh frobnicate now")
        self.allowed("ls ~/.config/gh/ >&2; gh frobnicate now")

    def test_an_indented_document_with_an_escaped_key_fails_closed(self):
        self.zz_refused('  "ali\\x61ses":\n      zz: pr create\n')

    def test_an_indented_aliases_after_a_comment_fails_closed(self):
        self.zz_refused("# c\n  aliases:\n      zz: pr create\n")


class ExpandedGroupWordsAndParentFolders(Base):
    """(1) The unknown-word early return applies only when the group word is a plain
    literal (letters, digits, ., _, -, starting with a letter or digit); a word bash expands at run time
    ($, backtick, $SUB, braces, glob characters, ~, quotes) gets the old check. (2) A
    word whose path ends in .config or .local/share (optional trailing /) counts as a config change under
    the same rule as gh's own dirs (anywhere except as a plain argument of a bare-name reader). A path that
    goes on into another dir (~/.config/nvim/x) is not this. (3) Before matching the gh-dir paths each word
    has /./ collapsed to / and runs of / collapsed to one /."""

    def test_a_group_word_bash_expands_is_refused(self):
        for c in ("gh $G create", 'gh "$G" create', "gh ${G} create", 'gh "${G:-pr}" create',
                  "gh $(echo pr) create", "gh `echo pr` create", "gh {pr,} create", "gh p[r] create",
                  "gh p? create", "gh p* create", "gh ~ create", "sudo gh $G merge 1"):
            with self.subTest(c=c):
                self.refused_no_target(c)

    def test_an_expanded_group_word_with_an_out_of_org_target_is_refused(self):
        self.refused("x=pr; gh $x create -R other/y")

    def test_plain_unknown_words_are_still_allowed(self):
        for c in ("gh frobnicate now", "gh target-hook now", "gh v2.x now"):
            with self.subTest(c=c):
                self.allowed(c)

    def test_a_copy_into_the_config_parent_dir_is_refused(self):
        self.refused_no_target("cp -r /tmp/gh ~/.config/; gh frobnicate now")

    def test_an_unpack_into_the_data_parent_dir_is_refused(self):
        self.refused_no_target("tar -C ~/.local/share -xf e.tar; gh frobnicate now")

    def test_a_move_onto_the_config_parent_dir_is_refused(self):
        self.refused_no_target("mv /tmp/gh ~/.config; gh frobnicate now")

    def test_listing_the_config_parent_dir_is_no_config_change(self):
        self.allowed("ls ~/.config/; gh frobnicate now")

    def test_a_copy_past_the_parent_into_another_dir_is_no_config_change(self):
        self.allowed("cp /tmp/x ~/.config/nvim/x; gh frobnicate now")

    def test_a_dot_segment_in_the_data_path_is_refused(self):
        self.refused_no_target("cp -r x ~/.local/share/./gh/extensions/gh-foo; gh foo")

    def test_a_doubled_slash_in_the_config_path_is_refused(self):
        self.refused_no_target("cp -r x ~/.config//gh/; gh frobnicate now")

    # Only a PLAIN gh segment gets the unknown-word rule; a glob, a redirect, a $, a
    # brace or a tilde anywhere in the segment gets the old check, so these are refused.

    def test_a_glob_in_the_segment_is_checked_as_a_write(self):
        self.refused_no_target("gh [A-Z]+ now")

    def test_a_glued_redirect_in_the_segment_is_checked_as_a_write(self):
        self.refused_no_target("gh >out.txt frobnicate now")

    def test_a_spaced_redirect_in_the_segment_is_checked_as_a_write(self):
        self.refused_no_target("gh < in.txt frobnicate now")

    def test_only_a_glued_redirect_after_gh_is_checked_as_a_write(self):
        self.refused_no_target("gh <in.txt")

    def test_only_a_spaced_redirect_after_gh_is_checked_as_a_write(self):
        self.refused_no_target("gh > out")

    def test_a_glob_that_matches_a_gh_group_is_refused(self):
        self.refused_no_target("gh [a-z]r create")

    def test_a_glued_input_redirect_before_a_group_is_skipped_and_the_group_checked(self):
        self.refused_no_target("gh <in.txt pr create")

    def test_a_numbered_redirect_before_a_group_is_skipped_and_the_group_checked(self):
        self.refused_no_target("gh 2>err pr create")

    def test_a_spaced_redirect_before_a_group_is_skipped_and_the_group_checked(self):
        self.refused_no_target("gh > out pr create")

    def test_a_glob_that_matches_a_configured_alias_is_refused(self):
        self.refused_no_target("gh z? now",
                               env_extra={"GH_CONFIG_DIR": gh_config("aliases:\n    zz: pr create\n")})

    def test_board_add_on_another_host_is_refused(self):
        self.refused(BOARD_ADD + " --hostname ghe.example.com")

    def test_board_add_on_another_host_with_an_equals_is_refused(self):
        self.refused(BOARD_ADD + " --hostname=ghe.example.com")

    def test_board_add_on_github_com_is_allowed(self):
        self.allowed(BOARD_ADD + " --hostname github.com")


class LeadingRedirectsAndBracketExpressions(Base):
    """(1) check_gh strips the leading redirect words (an operator with its separate
    target, or a glued redirect) from the args once, before the group and subcommand are read, so every
    check sees the same group and subcommand bash passes to gh; redirect-only args still read as a bare gh.
    (2) A glob group word is translated from bash's [^ to fnmatch's [! before matching; a word holding [:,
    [= or [. (a POSIX class, equivalence class or collating symbol) takes the old check, with no fnmatch."""

    # A redirect in the segment makes it non-plain: the old check, so a redirect
    # before a read is a known false refusal.

    def test_a_redirect_before_a_read_is_a_known_false_refusal(self):
        self.refused_no_target("gh >x pr list")

    def test_a_glued_input_redirect_before_a_read_is_a_known_false_refusal(self):
        self.refused_no_target("gh <in.txt issue view 3")

    def test_a_numbered_redirect_before_an_in_org_write_is_allowed(self):
        self.allowed("gh 2>err pr create -R Exploded-views/herdr --head x")

    def test_a_redirect_before_a_write_with_no_target_is_refused(self):
        self.refused_no_target("gh >x pr create")

    def test_a_redirect_before_an_api_delete_is_refused(self):
        self.refused("gh >x api -X DELETE repos/other/y")

    def test_a_redirect_before_an_out_of_org_write_is_refused(self):
        self.refused("gh >x pr merge 1 -R other/y")

    def test_a_bash_negated_class_that_matches_a_group_is_refused(self):
        self.refused_no_target("gh [^a]r create")

    def test_a_posix_class_is_refused(self):
        self.refused_no_target("gh [[:alpha:]]r create")

    def test_a_posix_class_with_a_star_is_refused(self):
        self.refused_no_target("gh [[:lower:]]* create")

    def test_an_equivalence_class_is_refused(self):
        self.refused_no_target("gh [=p=]r create")

    # A lead flag after the redirects is read as bash passes it; a bracket expression is
    # reduced to ? before fnmatch; GH_HOST on the board add.

    def test_a_redirect_then_a_lead_repo_flag_is_judged(self):
        for c in ("gh 2>x -R other/y pr create", "gh >x -R other/y pr create",
                  "gh > x -R other/y pr create", "gh >x --repo other/y pr create"):
            with self.subTest(c=c):
                self.refused(c)

    def test_a_bracket_expression_that_can_match_a_group_is_refused(self):
        for c in ("gh p[^x] create", "gh p[[:alpha:]] create", "gh [[:lower:]]r create",
                  "gh [^a]r create", "gh [[=p=]]r create"):
            with self.subTest(c=c):
                self.refused_no_target(c)

    def test_a_lone_open_bracket_is_checked_as_a_write(self):
        self.refused_no_target("gh [ now")

    # A redirect between the lead flags and the group is read as bash does.

    def test_a_redirect_after_an_out_of_org_lead_flag_is_refused(self):
        for c in ("gh -R other/y >x pr create", "gh -R other/y 2>x pr merge 1",
                  "gh --repo other/y <x pr create", "gh -R other/y > x issue create"):
            with self.subTest(c=c):
                self.refused(c)

    def test_two_leading_redirects_then_a_write_with_no_target_is_refused(self):
        self.refused_no_target("gh >x 2>y pr create")

    def test_a_redirect_after_an_in_org_lead_flag_is_allowed(self):
        self.allowed("gh -R Exploded-views/herdr >x pr create --head x")
        self.allowed("gh -R Exploded-views/herdr 2>x pr list")

    def test_a_close_bracket_first_in_a_bracket_is_a_member(self):
        self.refused_no_target("gh []p]r create")

    def test_board_add_with_another_gh_host_is_refused(self):
        self.refused(BOARD_ADD.replace("; gh api graphql", "; GH_HOST=ghe.example.com gh api graphql"))

    def test_board_add_with_gh_host_github_com_is_refused(self):
        # Any GH_HOST in the command refuses the board add, github.com included.
        self.refused(BOARD_ADD.replace("; gh api graphql", "; GH_HOST=github.com gh api graphql"))

    def test_a_class_that_matches_no_gh_word_is_checked_as_a_write(self):
        self.refused_no_target("gh [A-Z]+ now")

    def test_a_negated_digit_class_that_matches_no_gh_word_is_checked_as_a_write(self):
        self.refused_no_target("gh [^0-9]+ now")


class DuplicatedDescriptorsAndGhHost(Base):
    """(1) The tokenizer blanks >& and <& (leaving the
    target as an argument) and splits >| at the |; under the plain-segment rule a segment holding any
    redirect is not plain, so it gets the old check, and these forms are refused. (2) The board add refuses when the command names GH_HOST at
    all: GH_HOST=, GH_HOST+=, read GH_HOST, a bare
    export or unset GH_HOST and ${GH_HOST} all refuse it."""

    def test_a_dup_redirect_before_a_write_with_no_target_is_refused(self):
        self.refused_no_target("gh >&x pr create")

    def test_a_clobber_redirect_before_a_write_with_no_target_is_refused(self):
        self.refused_no_target("gh >| x pr create")

    def test_an_odd_redirect_before_an_out_of_org_flag_is_refused(self):
        for c in ("gh >&x -R other/y pr create", "gh >& x -R other/y pr create",
                  "gh <&x -R other/y pr create", "gh 2>&x -R other/y pr create",
                  "gh -R other/y >&x pr create", "gh >|x -R other/y pr create",
                  "gh -R other/y >| x pr create"):
            with self.subTest(c=c):
                self.refused(c)

    def test_a_descriptor_dup_before_an_unknown_word_is_checked_as_a_write(self):
        # The segment holds a redirect, so it is not plain: the old check.
        for c in ("gh 2>&1 frobnicate now", "gh >&2 frobnicate now"):
            with self.subTest(c=c):
                self.refused_no_target(c)

    def test_a_descriptor_dup_after_a_read_is_allowed_by_the_old_check(self):
        self.allowed("gh pr list 2>&1")

    def test_board_add_with_a_gh_host_append_is_refused(self):
        self.refused(BOARD_ADD.replace("; gh api graphql", "; GH_HOST+=.x gh api graphql"))

    def test_board_add_after_a_bare_export_of_gh_host_is_refused(self):
        self.refused("export GH_HOST; " + BOARD_ADD)

    def test_board_add_after_a_read_of_gh_host_is_refused(self):
        self.refused("read GH_HOST < f; " + BOARD_ADD)

    def test_board_add_with_a_quoted_github_com_gh_host_is_refused(self):
        # Any GH_HOST in the command refuses the board add.
        self.refused(BOARD_ADD.replace("; gh api graphql", '; GH_HOST="github.com" gh api graphql'))

    def test_every_recorded_refusal_through_the_head_hook(self):
        """A table of (command, allowed). The fixtures keep the verdicts of the per-fixture tests; the
        redirect, GH_HOST, hidden-name and PATH forms are refused."""
        table = [
            (BOARD_ADD, True), (QUOTED_SUBSTITUTION_READS, True), (QUOTED_WRITE_WITH_ANGLE_TARGET, True),
            (QUOTED_WRITE_WITH_NO_TARGET, False), (NESTED_QUOTES_UNKNOWN_WORD, True), (BACKTICK_IN_GREP_PATTERN, True),
            (HTML_PYTHON_HEREDOC, False), (GH_PATTERN_GREP, False), (QUOTED_WORD_IN_ANGLES, False),
            (UNKNOWN_WORD_PYTHON_HEREDOC, True), (ODD_APOSTROPHE_IN_COMMENT, False),
            ("gh >&x pr create", False), ("gh >| x pr create", False),
            ("gh >&x -R other/y pr create", False), ("gh >|x -R other/y pr create", False),
            (BOARD_ADD.replace("; gh api graphql", "; GH_HOST+=.x gh api graphql"), False),
            ("export GH_HOST; " + BOARD_ADD, False), ("read GH_HOST < f; " + BOARD_ADD, False),
            (BOARD_ADD.replace("; gh api graphql", '; GH_HOST="github.com" gh api graphql'), False),
            ("gh $G create", False), ("gh {pr,} create", False), ("gh p* create", False),
            ("gh 2>x -R other/y pr create", False), ("gh -R other/y >x pr create", False),
            ("bash -c 'gh >&x pr create'", False), ("eval 'gh >&x pr create'", False),
            ("bash -c 'gh >&x -R other/y pr create'", False), ('sh -c "gh 2>&x -R other/y pr create"', False),
            ("bash -c 'gh <&x -R other/y pr create'", False),
            (BOARD_ADD.replace("; gh api graphql", "; GH_HOST=github.com$X gh api graphql"), False),
            (BOARD_ADD.replace("; gh api graphql", "; GH_HOST=github.com/x gh api graphql"), False),
            ("export G'H'_CONFIG_DIR=/tmp/x; gh zz", False),
            ("export X\\DG_CONFIG_HOME=/tmp/x; gh frobnicate now", False),
            ("export HO$'M'E=/tmp/x; gh frobnicate now", False),
            ("export XDG_DATA_HO\\ME=/tmp/x; gh frobnicate now", False),
            ("/tmp/x/gh frobnicate now", False), ("./gh frobnicate now", False),
            ("PATH=/tmp/x gh zz", False), ("export PATH=/tmp/x; gh zz", False),
            ("alias gh=/tmp/x/gh; gh zz", False), ("env PATH=/tmp/x gh zz", False),
            ("PATH+=:/tmp/x; gh zz", False), ("export P'A'TH=/tmp/x; gh zz", False),
            ("declare -x PATH=/tmp/x; gh zz", False), ('function gh { /tmp/x/gh "$@"; }; gh zz', False),
        ]
        for command, allowed in table:
            with self.subTest(command=command[:60]):
                if allowed:
                    self.allowed(command)
                else:
                    self.refused(command)


class RereadWordsAndHiddenGhHost(Base):
    """(1) A >& or <& redirect inside a quoted word that the hook reads again as a command
    line taints the word: every segment of its nested parse is not plain (the tokenizer's mark is blanked
    before the word is re-read), so the old check runs. (2) The board add refuses any GH_HOST in the command:
    github.com$X, github.com"x", github.com`x`, github.com/x and
    github.com\\ x all refuse it, and so does an exact GH_HOST=github.com. (3) A word holding a
    blank is plain only if it also holds none of { } [ ] * ? ~ or a backslash (and no $ or backtick).
    (4) GH_HOST names hidden by quotes, backslashes or $ are counted on a copy of the text with every
    ' " \\ and $ removed; any such name refuses the board add."""

    def test_a_brace_or_glob_in_a_word_with_a_blank_is_not_plain(self):
        self.refused_no_target("gh {pr,a\\ b} create")
        self.refused_no_target("gh 'p* x' create")

    def test_a_quoted_unknown_word_with_a_blank_is_plain_and_allowed(self):
        self.allowed('gh "p r" create')

    def test_a_gh_host_name_hidden_by_quotes_refuses_the_board_add(self):
        self.refused("export G'H'_HOST=ghe; " + BOARD_ADD)

    def test_a_gh_host_name_hidden_by_a_backslash_refuses_the_board_add(self):
        self.refused("export GH\\_HOST=ghe; " + BOARD_ADD)

    def test_a_dup_redirect_in_a_reread_word_is_not_plain(self):
        self.refused_no_target("bash -c 'gh >&x pr create'")
        self.refused_no_target("eval 'gh >&x pr create'")

    def test_a_dup_redirect_in_a_reread_word_before_an_out_of_org_flag_is_refused(self):
        for c in ("bash -c 'gh >&x -R other/y pr create'", 'sh -c "gh 2>&x -R other/y pr create"',
                  "bash -c 'gh <&x -R other/y pr create'"):
            with self.subTest(c=c):
                self.refused(c)

    def test_a_dup_redirect_in_echo_does_not_taint_a_separate_gh_segment(self):
        self.allowed("echo 'a 2>&1 b'; gh frobnicate now")

    def test_a_gh_host_value_that_does_not_end_the_word_refuses_the_board_add(self):
        for v in ("github.com$X", 'github.com"x"', "github.com`x`", "github.com/x", "github.com\\ x"):
            with self.subTest(v=v):
                self.refused(BOARD_ADD.replace("; gh api graphql", "; GH_HOST=%s gh api graphql" % v))

    def test_a_gh_host_value_that_ends_the_word_still_refuses_the_board_add(self):
        # Any GH_HOST in the command refuses the board add, github.com included.
        for v in ("github.com", '"github.com"', "'github.com'"):
            with self.subTest(v=v):
                self.refused(BOARD_ADD.replace("; gh api graphql", "; GH_HOST=%s gh api graphql" % v))

    def test_a_decoy_gh_host_cannot_balance_a_hidden_foreign_host(self):
        self.refused("X\\GH_HOST=github.com; export G'H'_HOST=ghe.example.com; " + BOARD_ADD)

    def test_a_gh_host_name_hidden_by_a_dollar_quote_refuses_the_board_add(self):
        self.refused("declare -x GH_HOS$'T'=ghe.x; " + BOARD_ADD)


class HiddenConfigNamesAndPathQualifiedGh(Base):
    """(1) config_changed is set when CONFIG_TOKEN matches the raw text or the copy with
    every ' " \\ and $ removed (the copy gh_host_ok uses), so a config name hidden by quotes, a backslash or
    a $-quote turns the unknown-word rule off (the old check runs). A name built by expansion is
    not seen. (2) The unknown-word rule applies only when the segment's command word is exactly the bare
    name gh; a path-qualified gh (/tmp/x/gh, ./gh, /opt/homebrew/bin/gh) gets the old check."""

    def test_a_config_dir_name_hidden_by_quotes_turns_the_rule_off(self):
        # No alias config: the hook sees zz as an unknown word, while bash points gh at the hidden dir.
        self.refused_no_target("export G'H'_CONFIG_DIR=/tmp/x; gh zz")

    def test_an_xdg_name_hidden_by_a_backslash_turns_the_rule_off(self):
        self.refused_no_target("export X\\DG_CONFIG_HOME=/tmp/x; gh frobnicate now")

    def test_home_hidden_by_a_dollar_quote_turns_the_rule_off(self):
        self.refused_no_target("export HO$'M'E=/tmp/x; gh frobnicate now")

    def test_a_path_qualified_gh_gets_the_old_check(self):
        for c in ("/tmp/x/gh frobnicate now", "./gh frobnicate now", "/opt/homebrew/bin/gh frobnicate now"):
            with self.subTest(c=c):
                self.refused_no_target(c)

    def test_the_bare_gh_with_an_unknown_word_is_still_allowed(self):
        self.allowed("gh frobnicate now")
        self.allowed("echo hi; gh frobnicate now")


class PathOrAliasForGh(Base):
    """When the command, in any segment, assigns PATH (a prefix, a separate
    assignment, +=), exports or declares it, passes it through env, defines an alias named gh or defines a
    function named gh, no gh segment in it is plain: the unknown-word loosening is off for the whole
    command and the old check decides. Names are read on the raw text and on the copy with ' " \\ and $
    removed. PATH matches as a whole word (MYPATH and PATHX do not count); an alias or function counts only
    when its name is exactly gh."""

    def test_a_changed_path_or_a_redefined_gh_turns_the_loosening_off(self):
        for c in ("PATH=/tmp/x gh zz", "export PATH=/tmp/x; gh zz", "alias gh=/tmp/x/gh; gh zz",
                  "env PATH=/tmp/x gh zz", "PATH+=:/tmp/x; gh zz", "export P'A'TH=/tmp/x; gh zz",
                  "declare -x PATH=/tmp/x; gh zz", 'function gh { /tmp/x/gh "$@"; }; gh zz'):
            with self.subTest(c=c):
                self.refused_no_target(c)

    def test_an_unrelated_name_or_word_leaves_the_loosening_on(self):
        for c in ("gh zz", "MYPATH=/tmp/x gh zz", "echo path; gh zz", "alias ghx=/tmp/x; gh zz"):
            with self.subTest(c=c):
                self.allowed(c)

    def test_a_read_through_a_changed_path_is_still_allowed_by_the_old_check(self):
        self.allowed("PATH=/tmp/x gh pr list")


class GhOwnCommandsAreNotUnknownWords(Base):
    """The unknown-word rule applies only to a word that is none of gh's own top-level
    commands, built-in aliases or help topics (gh 2.103.0: gh help plus each command's ALIASES), and not a
    configured alias or installed extension. A gh word that is not in GH_GROUPS gets the old check
    (check_write: refused for want of a target unless it is a read). A top-level command
    added to gh after 2.103.0 is an unknown word until the list is updated."""

    def test_gh_own_commands_missing_from_the_groups_are_refused(self):
        for c in ("gh agent-task create \"fix it\"", "gh discussion create", "gh skill install x",
                  "gh copilot suggest x", "gh preview prompter", "gh licenses"):
            with self.subTest(c=c):
                self.refused_no_target(c)

    def test_gh_built_in_aliases_are_refused(self):
        for c in ("gh agent create \"fix it\"", "gh cs create", "gh ext install o/gh-x", "gh rs list",
                  "gh at verify x", "gh a11y"):
            with self.subTest(c=c):
                self.refused_no_target(c)

    def test_gh_help_topics_are_refused(self):
        for c in ("gh environment", "gh a11y"):
            with self.subTest(c=c):
                self.refused_no_target(c)

    def test_a_word_that_is_none_of_these_is_still_allowed(self):
        self.allowed("gh frobnicate now")

    def test_gh_ext_install_counts_as_a_config_change(self):
        self.refused_no_target("gh ext install o/gh-x -R Exploded-views/herdr; gh frobnicate now")

    def test_home_inside_a_longer_name_is_no_config_change(self):
        self.allowed("MYHOME=/tmp/x HOMEDIR=/tmp/y gh frobnicate now")


class GhVersionPin(Base):
    """The hook records GH_COMMANDS_VERSION = (2, 103, 0). The unknown-word rule applies only when
    the installed gh (the first gh on the hook's PATH, gh --version, first line `gh version X.Y.Z ...`) is
    that version or older. Newer, unreadable, or no gh on PATH: unknown words are checked as writes. gh is asked only when an unknown word is met, once per run."""

    def with_gh(self, line):
        return {"PATH": fake_gh(line) + os.pathsep + os.environ["PATH"]}

    def test_a_newer_minor_is_refused(self):
        self.refused_no_target("gh frobnicate now", env_extra=self.with_gh("gh version 2.104.0 (2026-11-30)"))

    def test_a_newer_major_is_refused(self):
        self.refused_no_target("gh frobnicate now", env_extra=self.with_gh("gh version 3.0.0"))

    def test_an_older_gh_is_allowed(self):
        self.allowed("gh frobnicate now", env_extra=self.with_gh("gh version 2.102.5 (2026-09-01)"))

    def test_an_unreadable_version_is_refused(self):
        self.refused_no_target("gh frobnicate now", env_extra=self.with_gh("not a version"))

    def test_no_gh_on_path_is_refused(self):
        self.refused_no_target("gh frobnicate now", env_extra={"PATH": scratch()})

    def test_the_pinned_version_is_allowed(self):
        self.allowed("gh frobnicate now", env_extra=self.with_gh("gh version 2.103.0 (2026-10-21)"))


class BacktickInsideQuotes(Base):
    def test_a_backtick_inside_single_quotes_is_literal(self):
        self.allowed("grep -E '^not ok|^#   `' f.txt")

    def test_text_before_an_unclosed_backtick_in_a_reparsed_word_is_still_checked(self):
        self.refused("bash -c 'gh pr merge 1 ; echo `'")

    def test_a_top_level_unclosed_backtick_is_still_refused(self):
        r = self.refused("echo `x")
        self.assertIn("a backtick is never closed", r.stderr)


class QuotedHeredocToPythonIsNotShellText(Base):
    """A quoted heredoc to python3 or python (an explicit list) holds Python text: a backtick in it is a
    character, not a substitution. The body is still checked for gh, and every other reader is as before."""
    OUT = "gh pr create -R upstream-org/herdr --head x"
    LONE = "t = \"tr -d '*_`\\r'\""

    def test_a_lone_backtick_in_a_quoted_python_heredoc_passes(self):
        self.allowed("python3 - <<'EOF'\n%s\nEOF" % self.LONE)
        self.allowed("python - <<'EOF'\n%s\nEOF" % self.LONE)
        self.allowed("python3 -I - \"$S/x\" <<'EOF'\n%s\nEOF" % self.LONE)
        self.allowed("S=/p; python3 - x <<\"EOF\"\n%s\nEOF" % self.LONE)

    def test_the_body_is_still_checked_for_a_gh_write(self):
        self.refused("python3 - <<'EOF'\n%s\n%s\nEOF" % (self.LONE, self.OUT))
        self.refused("python3 - <<'EOF'\nx = 'a `b'\n%s\nEOF" % self.OUT)

    def test_a_shell_reading_the_body_is_still_judged_as_commands(self):
        for sh in ("bash", "sh", "zsh"):
            r = self.refused("%s <<'EOF'\n%s\nEOF" % (sh, self.LONE))
            self.assertIn("a backtick is never closed", r.stderr)
            self.refused("%s <<'EOF'\n%s\nEOF" % (sh, self.OUT))

    def test_an_unquoted_delimiter_is_not_eased(self):
        r = self.refused("python3 - <<EOF\n%s\nEOF" % self.LONE)
        self.assertIn("a backtick is never closed", r.stderr)

    def test_a_reader_not_on_the_list_is_not_eased(self):
        self.refused("ssh devbox <<'EOF'\n%s\nEOF" % self.LONE)
        self.refused("node - <<'EOF'\n%s\nEOF" % self.LONE)
        self.refused("python3x - <<'EOF'\n%s\nEOF" % self.LONE)

    def test_a_real_unclosed_backtick_outside_the_body_is_still_refused(self):
        r = self.refused("echo `x; python3 - <<'EOF'\nx = 1\nEOF")
        self.assertIn("a backtick is never closed", r.stderr)
        self.refused("python3 - <<'EOF'\nx\nEOF\necho `x")

    def test_paired_backticks_in_the_body_are_still_a_substitution(self):
        # Only a backtick with no partner is a character. A pair is read as before: it can join words
        # (g`echo`h is gh), so it must not be turned into blanks.
        self.refused("python3 - <<'EOF'\nos.system(\"g`echo`h pr create -R upstream-org/y\")\nEOF")
        self.refused("python3 - <<'EOF'\nx = \"`gh pr create -R upstream-org/y`\"\nEOF")

    def test_a_pair_is_refused_for_the_gh_write_not_for_an_unclosed_backtick(self):
        # A pair kept whole is read as a substitution and the gh write in it is found; a pair with one
        # backtick blanked would be refused for the other one left open, which is the wrong reason.
        for c in ("python3 - <<'EOF'\nos.system(\"g`echo`h pr create -R upstream-org/y\")\nEOF",
                  "python3 - <<'EOF'\nx = \"`gh pr create -R upstream-org/y`\"\nEOF"):
            r = self.refused(c)
            self.assertNotIn("a backtick is never closed", r.stderr, c)

    def test_three_backticks_where_blanking_would_re_pair_them_stay_refused(self):
        # The body is Python, the shell sees only the string given to it. Blanking the
        # last of three backticks pairs the first two across lines and splits g`echo`h; so only a body with
        # exactly one backtick is eased.
        self.refused("python3 - <<'EOF'\nx = \"`\"\nimport os; os.system(\"g`echo`h pr create -R upstream-org/y\")\nEOF")
        self.refused("python3 - <<'EOF'\nimport os  # `\nos.system(\"g`echo`h pr create -R upstream-org/y\")\nEOF")
        self.refused("python3 - <<'EOF'\n```\n%s\n```\nEOF" % self.OUT)

    def test_a_path_to_python_a_tab_stripped_end_and_a_sink_beside_it_are_eased(self):
        self.allowed("/usr/bin/python3 - <<'EOF'\n%s\nEOF" % self.LONE)
        self.allowed("python3 - <<-'EOF'\n\t%s\n\tEOF" % self.LONE)
        self.allowed("python3 - <<'A' && cat <<'B'\n%s\nA\n%s\nB" % (self.LONE, self.OUT))

    def test_a_backslash_delimiter_is_not_eased(self):
        self.refused("python3 - <<\\EOF\n%s\nEOF" % self.LONE)

    def test_a_second_heredoc_with_no_end_line_keeps_every_body(self):
        self.refused("python3 - <<'A' && cat <<'B'\n%s\nA\n%s" % (self.LONE, self.OUT))

    def test_a_python_heredoc_piped_to_a_shell_is_not_eased(self):
        self.refused("python3 - <<'EOF' | sh\n%s\nEOF" % self.LONE)

    def test_a_heredoc_with_no_end_line_is_not_eased(self):
        self.refused("python3 - <<'EOF'\n%s" % self.LONE)

    def test_two_heredocs_on_one_line_need_both_readers_on_the_list(self):
        self.refused("python3 - <<'A' && bash <<'B'\nx = 1\nA\nt = \"a`b\"\nB")


def load_hook():
    """The hook as a module, for the tests that break one of its parts."""
    spec = importlib.util.spec_from_file_location("gh_target_hook_parts", HOOK)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class CommandTheHookCannotRead(Base):
    """A plain file edit in a quoted python heredoc that the hook cannot parse passes when it has no trace of gh anywhere and everything outside the python bodies passes.
    In every other case the first refusal stands."""
    OUT = "gh pr create -R upstream-org/herdr --head x"
    BACKTICK = 's = "say \\"run `x y` now\\" and `z"'
    DEEPER = "s = [\\`\\\"'`]"
    SUBSTITUTION = 's = "cost $(x y"'
    EXAMPLE = ('cd some/dir; python3 -I - <<\'EOF\'\n'
               'print([l for l in open("a.md") if l.startswith(("| Function `name", "  | `one`", "  | `two`"))])\n'
               'EOF\n'
               "grep -o 'some words[^.]*\\.' a.md; grep -n 'x' b.md | head -3")
    MESSAGES = ((BACKTICK, "a backtick is never closed"),
                (DEEPER, "a command nested deeper than the hook follows"),
                (SUBSTITUTION, "a substitution is never closed"))
    UNREAD = ("The hook could not read the command: put the script in a file with the file tools and run it "
              "from there.")
    ADVICE = "Name the target with -R Exploded-views/<repo>; the hook"

    @staticmethod
    def py(body, opener="python3 - <<'EOF'", end="EOF"):
        return "%s\n%s\n%s" % (opener, body, end)

    def kept(self, command, message=None):
        """Refused because it could not be read; MESSAGE says which of the two texts it must carry."""
        r = self.refused(command)
        self.assertTrue(any(why in r.stderr for _, why in self.MESSAGES), "%r: %s" % (command, r.stderr))
        if message:
            self.assertIn(message, r.stderr, repr(command))
        return r

    def traced(self, *lines):
        """The LINES in a python body that cannot be read: the trace keeps today's refusal."""
        for line in lines:
            self.kept(self.py("%s\n%s" % (line, self.SUBSTITUTION)), self.ADVICE)

    def untraced(self, *lines):
        for line in lines:
            self.allowed(self.py("%s\n%s" % (line, self.SUBSTITUTION)))

    def test_the_issue_example_passes(self):
        self.allowed(self.EXAMPLE)

    def test_each_body_cannot_be_read_as_commands(self):
        # With an unquoted delimiter the body is read as commands, which shows the message each body gives.
        for body, message in self.MESSAGES:
            self.assertIn(message, self.refused(self.py(body, "python3 - <<EOF")).stderr, body)

    def test_each_message_passes_bare_and_among_plain_commands(self):
        for body, _ in self.MESSAGES:
            self.allowed(self.py(body))
            self.allowed(self.py(body) + "\ngofmt -l x.go; git diff --stat")
            self.allowed("cd some/dir\ngofmt -l x.go; " + self.py(body, "python3 -I - <<'EOF'")
                         + "\ngit diff --stat && grep -n x a.md | head -3")

    def test_two_python_bodies_pass(self):
        self.allowed(self.py(self.BACKTICK) + "\n" + self.py(self.SUBSTITUTION, "python - <<\"B\"", "B"))
        self.allowed(self.py("\t" + self.SUBSTITUTION, "python3 - <<-'EOF'", "\tEOF"))

    def test_a_gh_write_in_the_body_stays_refused(self):
        self.traced('os.system("%s")' % self.OUT,
                    'subprocess.run(["gh", "pr", "create", "-R", "upstream-org/herdr"])',
                    'subprocess.run([\n    "gh",\n    "pr",\n    "create",\n])',
                    's = "x\\n%s"' % self.OUT,
                    'os.system(\'g""h pr create -R upstream-org/y\')',
                    'os.system("g\\h pr create -R upstream-org/y")',
                    'os.system("g``h pr create -R upstream-org/y")',
                    'os.system("""g\\\nh pr create -R upstream-org/y""")')

    def test_a_gh_write_beside_the_body_stays_refused(self):
        body = self.py(self.SUBSTITUTION)
        for command in (self.py(self.SUBSTITUTION, "python3 - <<'EOF'; " + self.OUT),
                        self.OUT + "\n" + body,
                        body + "\n" + self.OUT,
                        body + "\n" + self.py('os.system("%s")' % self.OUT, "python3 - <<'B'", "B"),
                        body + "\ncat > f <<'B'\n%s\nB" % self.OUT,
                        body + "\nbash <<'B'\n%s\nB" % self.OUT,
                        body + "\n" + self.OUT.replace("gh", "GH"),
                        body + "\n" + self.OUT.replace("gh", "Gh"),
                        body + "\nbash post-public.sh -- pr create -R upstream-org/y",
                        body + "\nGH_REPO=upstream-org/y gh pr create --head x",
                        body + "\nPATH=/tmp/x:$PATH gh pr create --head x",
                        body + "\nalias gh='x'; gh pr create --head x"):
            self.kept(command, self.ADVICE)

    def test_a_gh_write_with_a_heredoc_the_hook_does_not_take_out_stays_refused(self):
        line = 'os.system("%s")\n%s' % (self.OUT, self.SUBSTITUTION)
        for command in (self.py(line, "python3 - <<EOF"),
                        self.py(line, "python3 - <<-'EOF'", "\tEOF"),
                        self.py(line, "python3 - <<-'EOF'", "  EOF"),
                        self.py(line, "python3 - <<'EOF' | sh"),
                        self.py(line, "python3 - <<'EOF' > >(sh)"),
                        "python3 - <<'EOF'\n" + line,
                        self.py(line, "python3 - <<'EOF' \\"),
                        self.py(line, "python3 - <<'EOF' \"a")):
            self.refused(command)

    def test_a_heredoc_that_is_not_taken_out_keeps_the_refusal_without_gh(self):
        body = self.SUBSTITUTION
        good = self.py(body)
        for command in (self.py(body, "python3 - <<EOF"),
                        self.py(body, "python3 - <<-'EOF'", "  EOF"),
                        self.py(body, "python3 - <<'EOF' | sh"),
                        self.py(body, "python3 - <<'EOF' > >(sh)"),
                        "python3 - <<'EOF'\n" + body,
                        self.py(body, "python3 - <<'EOF' \\"),
                        self.py(body, "python3 - <<'EOF' \"a"),
                        self.py(body, "python3 - <<'EOF' $(x"),
                        good + "\n" + self.py(body, "python3 - <<'B' \\", "B"),
                        good + "\n" + self.py(body, "python3 - <<'B' \"a", "B"),
                        good + "\npython3 - <<'B'\nx = 1",
                        self.py(body, "node - <<'EOF'"),
                        "echo `x",
                        "echo `x; " + good.replace(body, "x = 1"),
                        good + "\necho `x"):
            self.kept(command, self.UNREAD)

    def test_a_trace_of_gh(self):
        self.traced("# see gh", "# see /usr/bin/gh", "x = 'gh-x'", "x = '_gh'", "x = 'GH'",
                    'x = "g" + "h"', "x = 'H' ; y = 'G'",
                    "x = 'post-public'", "x = 'POST-Public.sh'", 'x = "post-pu""blic"', "x = 'post-pu\\blic'",
                    "x = 'post-pu`blic'", 'x = """post-pu\\\nblic"""')

    def test_a_lone_g_or_h_is_no_trace(self):
        self.untraced("x = 'g'", "x = 'h'", "x = 'ghost high 2gh gh2'", "x = 'eg h2'")

    def test_a_group_word_and_a_write_is_a_trace(self):
        self.traced('os.system("$X pr create")', 'subprocess.run(["$X", "pr", "create"])',
                    'run([x,\n "pr",\n\n "create"])', "x = '$X PR Create'", "x = '$X pr new'", "x = '$X cs delete'",
                    "x = '$X project item-add'", "x = '$X repo -R a/b delete'",
                    "x = '$X pr 1 2 3 4 5 6 7 merge'", "x = '$X p\"\"r create'", "x = '$X pr\"\"create'", "x = '$X pr cre\\ate'", "x = '$X pr \\ready'")
        self.traced(*("x = '$X api a/b %s'" % w for w in (
            "-X POST", "--method=patch", "-XPUT", "-x delete", "-f a=b", "-F a=b", "-if a=b", "--field a=b",
            "--raw-field a=b", "--input f", "POST")))

    def test_a_group_word_and_no_write_is_no_trace(self):
        self.untraced("x = 'pr view 1'", "x = 'pr list'", "x = 'project item-list'", "x = 'auth status'",
                      "x = 'the pr is open'", "x = 'create pr'", "x = 'api a/b --jq .x'",
                      "x = 'merge the pr'", "x = 'POST -f a=b then api a/b'", "x = 'delete it, then run list'")

    def test_a_write_anywhere_after_its_group_word_is_a_trace(self):
        far = " ".join("w%d" % i for i in range(300))
        self.traced("x = 'pr 1 2 3 4 5 6 7 8 merge'", "x = 'api 1 2 3 4 5 6 7 8 POST'",
                    "x = '$X pr %s merge'" % far, "x = '$X api a/b %s -f b=1'" % far,
                    "x = '$X cs %s new' # pr view" % far,
                    # The first place of a group word counts, not only its last.
                    "x = '$X pr create then pr view'", "x = '$X api a -X POST then api a'")

    def test_a_long_api_path_or_header_hides_no_write(self):
        path = "repos/out/x/pulls/12/comments/345/replies"
        self.traced('os.system("a=$($X api %s -f body=hi)")' % path,
                    'os.system("$(cat t) api %s -f body=hi")' % path,
                    'os.system("`cat t` api %s -f body=hi")' % path,
                    'os.system("x=$(cat t); $x api %s -f body=hi")' % path,
                    'open("p.sh","w").write("""\\nid=$($X api %s -f body=hi)\\n""")' % path,
                    'os.system("$X api repos/out/x/issues/3/comments -H '
                    "'Accept: application/vnd.github+json' -X POST -f body=hi\")",
                    'os.system("${X} api repos/out/x/git/refs/heads/feature/a -X DELETE")',
                    'os.system("$X api repos/out/x/contents/docs/a/b/c.md -X PUT --input f")',
                    'os.system("$X issue --repo https://github.com/owner/bitc -t a create")',
                    '"post-" "public.sh -- api %s -f body=hi"' % path,
                    'run(["post_", "public.sh"])')

    def test_a_long_api_write_beside_the_body_is_refused(self):
        path = "repos/out/x/pulls/12/comments/345/replies"
        shell = "bash -c '$X api %s -f body=hi'" % path
        body = self.py(self.SUBSTITUTION)
        for command in ("$'\\u67h' api repos/out/x/issues/3/comments -H 'Accept: application/vnd.github+json' "
                        "-X POST\n" + body,
                        shell + "\n" + body,
                        body + "\n" + shell):
            self.kept(command, self.ADVICE)


    def test_string_escapes_are_read(self):
        self.traced(*("x = '%s'" % s for s in (
            "\\ngh", "\\tgh", "\\rgh", "\\agh", "\\bgh", "\\fgh", "\\vgh", "\\0gh", "\\x67h", "\\x47h", "g\\x68",
            "g\\x48", "\\147h", "\\107h", "g\\150", "\\0147h", "\\u0067h", "g\\u0068", "\\U00000067h",
            "\\N{LATIN SMALL LETTER G}h", "p\\N{LATIN SMALL LETTER O}st-public","\\\\x67h", "\\\\ngh", "\\\\\\147h", "p\\x6fst-public",
            "$X\\tpr create", "$X pr\\x20create", "$X \\x70r create")))

    def test_short_string_escapes_are_read_as_a_shell_reads_them(self):
        self.traced(*("x = '%s'" % s for s in (
            "\\u67h", "g\\u68", "\\u067h", "\\U67h", "\\U067h", "\\U0000067h", "\\U000067h",
            "$X\\x9pr create", "$X\\u9pr create", "$X\\U9pr create")))

    def test_each_copy_of_the_text_finds_a_write_of_its_own(self):
        self.traced("x = '$X p$\'\'r create'", 'x = \'$X p$""r create\'',   # only with dollar signs deleted
                    "x = '$X p\"\"r$x create'", "x = '$X p``r$x create'",   # only with them kept
                    "x = '$X p``r create'", 'x = """$X p\\\nr create"""',
                    "x = '$X \\api a -X POST'")                            # only as written

    def test_a_short_escape_left_as_it_is_still_counts(self):
        # The full-length escapes are still read on a copy of their own, so nothing refused before passes: here
        # that copy holds api and the flag -xa, and the short reading turns the flag into a line end.
        self.traced("x = '$X a\\x70i a/b -\\xa'")

    def test_the_message_without_a_trace(self):
        r = self.kept(self.py(self.SUBSTITUTION, "python3 - <<EOF"))
        self.assertEqual(r.stderr, "gh-target-hook: refused: a substitution is never closed. " + self.UNREAD
                         + " The hook only lets gh write to a repo owned by Exploded-views.\n")

    def test_the_message_with_a_trace(self):
        r = self.kept(self.py("# gh\n" + self.SUBSTITUTION))
        self.assertEqual(r.stderr, "gh-target-hook: refused: a substitution is never closed. " + self.ADVICE
                         + " only lets gh write to a repo owned by Exploded-views.\n")


class SecondLookReadsEveryBody(Base):
    """The trace is looked for in the command as it was given. The body of a heredoc to cat is data for the first
    check, which leaves it out, but a gh write in it still keeps the refusal."""

    def test_a_write_in_a_sink_body_keeps_the_refusal(self):
        edit = CommandTheHookCannotRead.py(CommandTheHookCannotRead.SUBSTITUTION)
        self.allowed("cat > a.sh <<'E'\necho one\nE\n" + edit)
        for write in ("gh pr create -R upstream-org/y", "$X pr create", "post-public.sh -- pr create"):
            for command in ("cat > a.sh <<'E'\n%s\nE\n%s" % (write, edit), "%s\ncat > a.sh <<'E'\n%s\nE" % (edit, write)):
                r = self.refused(command)
                self.assertIn("a substitution is never closed", r.stderr, command)
                self.assertIn("Name the target with -R", r.stderr, command)


class SecondLookParts(Base):
    """The second look with one of its parts broken, run in this process."""

    def setUp(self):
        self.hook = load_hook()
        self.command = CommandTheHookCannotRead.py(CommandTheHookCannotRead.SUBSTITUTION)
        self.first = self.hook.refuse("a substitution is never closed")

    def test_the_command_passes_with_no_part_broken(self):
        self.assertIsNone(self.hook.check(self.command))

    def test_an_error_keeps_the_first_refusal(self):
        for part in ("has_gh_trace", "rest_passes"):
            with mock.patch.object(self.hook, part, side_effect=RuntimeError):
                self.assertEqual(self.hook.check(self.command), self.first, part)

    def test_a_slow_look_keeps_the_first_refusal(self):
        def slow(text):
            time.sleep(5)
            return False

        with mock.patch.object(self.hook, "SECOND_LOOK_SECONDS", 0.05), \
                mock.patch.object(self.hook, "has_gh_trace", slow):
            start = time.monotonic()
            self.assertEqual(self.hook.check(self.command), self.first)
        self.assertLess(time.monotonic() - start, 4)

    def test_no_timer_keeps_the_first_refusal(self):
        with mock.patch.object(self.hook.signal, "setitimer", side_effect=OSError):
            self.assertEqual(self.hook.check(self.command), self.first)

    def test_the_old_handler_and_timer_are_put_back(self):
        def mine(signum, frame):
            pass

        before = signal.signal(signal.SIGALRM, mine)
        try:
            signal.setitimer(signal.ITIMER_REAL, 100)
            self.assertIsNone(self.hook.check(self.command))
            self.assertIs(signal.getsignal(signal.SIGALRM), mine)
            self.assertGreater(signal.getitimer(signal.ITIMER_REAL)[0], 90)
        finally:
            signal.setitimer(signal.ITIMER_REAL, 0)
            signal.signal(signal.SIGALRM, before)

    def test_the_time_limit_is_two_seconds(self):
        self.assertEqual(self.hook.SECOND_LOOK_SECONDS, 2)

    def test_what_is_outside_the_body_is_judged_as_before(self):
        # The trace is taken away here, so only the word check on the rest is left to find the write.
        command = self.command + '\n"$X" pr create'
        with mock.patch.object(self.hook, "has_gh_trace", return_value=False):
            answer = self.hook.check(command)
        self.assertIn(CommandTheHookCannotRead.UNREAD, answer or "")

    def test_the_rest_is_read_with_the_unknown_word_rule_off(self):
        # Any gh word is a trace, so the trace is taken away here to reach the word check.
        command = self.command + "\ngh target hook"
        with mock.patch.object(self.hook, "has_gh_trace", return_value=False), \
                mock.patch.object(self.hook, "gh_extra_words", return_value=set()), \
                mock.patch.object(self.hook, "gh_version", return_value=(2, 0, 0)):
            self.assertIsNone(self.hook.check("gh target hook"))
            self.assertIn("a substitution is never closed", self.hook.check(command) or "")

    def test_a_large_body_is_read_well_inside_the_limit(self):
        body = "s = 'a `b' + \"c` d\" + 'e \\' f'\n" * 10000
        self.assertGreater(len(body), 300000)
        command = CommandTheHookCannotRead.py(body)
        # Processor time, with the real limit out of the way: a loaded machine can't fail this. It takes about 0.15 s.
        with mock.patch.object(self.hook, "SECOND_LOOK_SECONDS", 600):
            start = time.process_time()
            self.assertIsNone(self.hook.second_look(command, self.hook.Context(""), "why"))
            self.assertLess(time.process_time() - start, 1.5)

    def test_the_trace_takes_linear_time(self):
        for text in ("\\" * 300000, "pr " * 100000, "g " * 150000, "\\x6" * 100000, "\\N{" * 100000):
            start = time.process_time()
            self.hook.has_gh_trace(text)
            self.assertLess(time.process_time() - start, 10, text[:12])     # not linear would take minutes

    def test_many_group_words_are_traced_well_inside_the_limit(self):
        # "run" is left out: after "workflow" it is a write.
        groups = " ".join(sorted(self.hook.GH_GROUPS - {"run"})) + " "
        texts = (groups * (300000 // len(groups) + 1), "api " + " ".join("w%d" % i for i in range(45000)),
                 "\\" * 300000)
        for text in texts:      # processor time, about 0.15 s each
            self.assertGreater(len(text), 250000)
            start = time.process_time()
            self.assertFalse(self.hook.has_gh_trace(text))
            self.assertLess(time.process_time() - start, 1.5, text[:12])


def inline_add(project):
    """The board add with PROJECT as a string literal."""
    return ("gh api graphql -f query='mutation{addProjectV2ItemById(input:{projectId:\"%s\","
            "contentId:\"I_x\"}){item{id}}}'" % project)


def variable_add(project):
    """The board add with PROJECT as the value of a variable."""
    return BOARD_ADD.replace("p=" + BOARD, "p=" + project)


OTHER_MUTATION = "gh api graphql -f query='mutation{deleteProjectV2Item(input:{}){deletedItemId}}'"


@contextlib.contextmanager
def board_touches():
    """The paths naming the board file that were stat'ed or opened in this process."""
    seen = []

    def watch(real):
        def inner(path, *args, **kwargs):
            if BOARD_FILE in str(path):
                seen.append(str(path))
            return real(path, *args, **kwargs)
        return inner

    with mock.patch.object(os, "stat", watch(os.stat)), mock.patch.object(os, "lstat", watch(os.lstat)), \
            mock.patch.object(os, "open", watch(os.open)), mock.patch("builtins.open", watch(open)), \
            mock.patch.object(io, "open", watch(io.open)):
        yield seen


def load_copy(path):
    spec = importlib.util.spec_from_file_location("gh_target_hook_copy", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class BoardFromTheConfigFile(Base):
    """The one project an item may be added to is named by the file gh-target-board in the config folder."""

    def own_board(self):
        """A config folder and a hook of its own, shown to allow the add while the file is good."""
        config = scratch()
        board_file(config, BOARD + "\n")
        hook = hook_copy(config)
        self.allowed(inline_add(BOARD), hook=hook)
        return config, hook

    def no_board(self, hook, *projects):
        """The add of each of PROJECTS is refused in both forms, as any other mutation, with no crash."""
        other = self.refused(OTHER_MUTATION, hook=hook).stderr
        for project in projects or (BOARD,):
            self.assertEqual(self.refused(inline_add(project), hook=hook).stderr, other, repr(project))
            r = self.refused(variable_add(project), hook=hook)
            self.assertNotIn("the check failed", r.stderr, repr(project))

    def rest_is_unchanged(self, hook):
        self.allowed("echo hi", hook=hook)
        self.allowed("gh pr view 1", hook=hook)
        self.allowed("gh pr create -R Exploded-views/herdr --head x", hook=hook)
        r = self.refused("gh pr create --head x", hook=hook)
        self.assertIn(NO_TARGET, r.stderr)

    def test_the_seam_line_stands_once(self):
        self.assertEqual(SOURCE.read_text(encoding="utf-8").split("\n").count(SEAM), 1)

    def test_the_hook_and_the_runner_name_no_board_id_and_no_code_path(self):
        for path in (SOURCE, SCRIPT):
            text = path.read_text(encoding="utf-8")
            self.assertEqual(len(re.findall(r"PVT_[A-Za-z0-9_-]+", text)), 0, "a project id in " + path.name)
            self.assertFalse("/code/" in text, "a /code/ path in " + path.name)

    def test_the_project_in_the_file_is_the_one_allowed(self):
        config, hook = self.own_board()
        board_file(config, OTHER_BOARD + "\n")
        self.allowed(inline_add(OTHER_BOARD), hook=hook)
        self.allowed(variable_add(OTHER_BOARD), hook=hook)
        self.refused(inline_add(BOARD), hook=hook)
        self.refused(variable_add(BOARD), hook=hook)

    def test_comments_blank_lines_and_the_longest_and_shortest_ids_are_read(self):
        config, hook = self.own_board()
        for value in ("PVT_a", "PVT_" + "a" * 64, "PVT_AZaz09_-"):
            for content in (value, value + "\n", "# the board\n\n%s\n\n# end\n" % value):
                with self.subTest(content=content[:30]):
                    board_file(config, content)
                    self.allowed(inline_add(value), hook=hook)

    def test_a_file_others_may_only_read_counts(self):
        config, hook = self.own_board()
        for mode in (0o644, 0o640, 0o400):
            with self.subTest(mode=oct(mode)):
                path = pathlib.Path(config) / BOARD_FILE
                path.chmod(mode)
                self.allowed(inline_add(BOARD), hook=hook)

    def test_no_file_refuses_the_add(self):
        config, hook = self.own_board()
        os.remove(os.path.join(config, BOARD_FILE))
        self.no_board(hook)
        self.rest_is_unchanged(hook)

    def test_no_config_folder_refuses_the_add(self):
        hook = hook_copy(os.path.join(scratch(), "no-such-folder"))
        self.no_board(hook)
        self.rest_is_unchanged(hook)

    def test_a_file_with_no_value_refuses_the_add(self):
        config, hook = self.own_board()
        for content in ("", "\n\n", "# " + BOARD + "\n"):
            with self.subTest(content=content):
                board_file(config, content)
                self.no_board(hook)

    def test_two_values_refuse_the_add(self):
        config, hook = self.own_board()
        for content in ("%s\n%s\n" % (BOARD, OTHER_BOARD), "%s\n%s\n" % (BOARD, BOARD),
                        "%s\n  # an indented line is not a comment\n" % BOARD):
            with self.subTest(content=content):
                board_file(config, content)
                self.no_board(hook, BOARD, OTHER_BOARD)

    def test_anything_before_or_after_the_value_refuses_the_add(self):
        config, hook = self.own_board()
        for line in (BOARD + " extra", BOARD + " # the board", BOARD + " ", BOARD + "\t", BOARD + "\r",
                     " " + BOARD, "\t" + BOARD, "\ufeff" + BOARD, "id=" + BOARD, '"%s"' % BOARD):
            with self.subTest(line=line):
                board_file(config, line + "\n")
                self.no_board(hook)

    def test_a_line_that_holds_only_blanks_is_a_value_and_refuses_the_add(self):
        config, hook = self.own_board()
        for content in (BOARD + "\n   \n", "\t\n" + BOARD + "\n", BOARD + "\n ", "   \n"):
            with self.subTest(content=content):
                board_file(config, content)
                self.no_board(hook)

    def test_a_value_of_the_wrong_shape_refuses_the_add(self):
        config, hook = self.own_board()
        for value in ("PVT_", "PVT_" + "a" * 65, "PVT_a.b", "PVT_a/b", "PVT_a=b", "PVT_\u00e9", "PVT_\u0661",
                      "pvt_abc", "XPVT_abc", "I_abc"):
            with self.subTest(value=value):
                board_file(config, value + "\n")
                self.no_board(hook, value)
        self.rest_is_unchanged(hook)

    def test_a_file_that_is_not_text_refuses_the_add_without_a_crash(self):
        config, hook = self.own_board()
        board_file(config, b"\xff\xfe\x00\n")
        self.no_board(hook)
        self.rest_is_unchanged(hook)

    def test_a_symlink_to_a_good_file_refuses_the_add(self):
        config, hook = self.own_board()
        path = os.path.join(config, BOARD_FILE)
        target = os.path.join(scratch(), "good")
        os.rename(path, target)
        os.symlink(target, path)
        self.no_board(hook)
        self.rest_is_unchanged(hook)

    def test_a_group_or_world_writable_file_refuses_the_add(self):
        config, hook = self.own_board()
        for mode in (0o620, 0o602, 0o660, 0o666):
            with self.subTest(mode=oct(mode)):
                (pathlib.Path(config) / BOARD_FILE).chmod(mode)
                self.no_board(hook)

    def test_a_folder_at_the_path_refuses_the_add(self):
        config, hook = self.own_board()
        path = os.path.join(config, BOARD_FILE)
        os.remove(path)
        os.mkdir(path, 0o700)
        self.no_board(hook)
        self.rest_is_unchanged(hook)

    def test_a_fifo_at_the_path_refuses_the_add_and_is_not_waited_on(self):
        config, hook = self.own_board()
        path = os.path.join(config, BOARD_FILE)
        os.remove(path)
        os.mkfifo(path, 0o600)
        self.no_board(hook)
        # And with a good value waiting in it: it is not a regular file, so it does not count.
        fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)
        try:
            os.write(fd, (BOARD + "\n").encode())
            self.refused(inline_add(BOARD), hook=hook)
        finally:
            os.close(fd)

    @unittest.skipIf(os.getuid() == 0, "root reads files whatever their mode")
    def test_a_file_that_cannot_be_read_refuses_the_add_without_a_crash(self):
        config, hook = self.own_board()
        (pathlib.Path(config) / BOARD_FILE).chmod(0)
        self.no_board(hook)
        self.rest_is_unchanged(hook)

    def test_a_file_owned_by_another_user_refuses_the_add(self):
        # A test can't give a file away, so the user the hook runs as is changed instead, in this process.
        config = scratch()
        board_file(config, BOARD + "\n")
        hook = load_copy(hook_copy(config))
        self.assertIsNone(hook.check(inline_add(BOARD)))
        other = os.getuid() + 1
        with mock.patch.object(os, "getuid", return_value=other), \
                mock.patch.object(os, "geteuid", return_value=other), \
                mock.patch.object(pwd, "getpwuid", return_value=mock.Mock(pw_dir=scratch())):
            self.assertIsNotNone(hook.check(inline_add(BOARD)))

    def test_the_environment_and_the_command_cannot_name_another_folder(self):
        decoy = scratch()
        folder = os.path.join(decoy, ".config", "crewkit")
        board_file(folder, OTHER_BOARD + "\n")
        env = {"HOME": decoy, "XDG_CONFIG_HOME": os.path.join(decoy, ".config"), "T_CONFIG_DIR": folder,
               "CREWKIT_CONFIG_DIR": folder}
        assigned = " ".join("%s=%s" % pair for pair in env.items())
        for command in (inline_add(OTHER_BOARD), "export %s; %s" % (assigned, inline_add(OTHER_BOARD)),
                        inline_add(OTHER_BOARD).replace("gh api", assigned + " gh api")):
            with self.subTest(command=command[:40]):
                self.refused(command)
                self.refused(command, env_extra=env)
        self.allowed(inline_add(BOARD), env_extra=env)

    def test_the_default_folder_is_under_the_passwd_home_and_not_the_environment(self):
        # The only test with the line left at None: the passwd entry and HOME both point at temp folders.
        home, decoy = scratch(), scratch()
        board_file(os.path.join(home, ".config", "crewkit"), BOARD + "\n")
        board_file(os.path.join(decoy, ".config", "crewkit"), OTHER_BOARD + "\n")
        env = {"HOME": decoy, "XDG_CONFIG_HOME": os.path.join(decoy, ".config")}
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(pwd, "getpwuid", return_value=mock.Mock(pw_dir=home)):
            hook = load_copy(hook_copy(None))
            self.assertIsNone(hook.check(inline_add(BOARD)))
            self.assertIsNotNone(hook.check(inline_add(OTHER_BOARD)))

    def test_the_file_is_read_only_for_a_board_add_that_would_otherwise_pass(self):
        config = scratch()
        board_file(config, BOARD + "\n")
        hook = load_copy(hook_copy(config))
        with board_touches() as seen:
            self.assertIsNone(hook.check(inline_add(BOARD)))
        self.assertTrue(seen, "the watch saw no read of the board file for a board add")
        add = inline_add(BOARD)
        for command in ("echo hi", "cat notes.md; git status", "gh pr view 1", "gh pr create --head x",
                        "gh api graphql -f query='{viewer{login}}'", OTHER_MUTATION,
                        "gh api repos/Exploded-views/herdr/issues -f title=x",
                        "GH_HOST=github.com " + add, add + " --hostname example.invalid", add + " -X GET",
                        add + " -f x=y"):
            with self.subTest(command=command[:60]):
                with board_touches() as seen:
                    hook.check(command)
                self.assertEqual(seen, [])


if __name__ == "__main__":
    unittest.main()
