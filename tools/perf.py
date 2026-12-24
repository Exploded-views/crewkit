#!/usr/bin/env python3
"""Performance budgets for crewkit's hot paths, from perf-budgets.json.

Each scenario runs `trials` trials of `runs` runs, and the best trial's p95 wall time must stay
under its budget (load from other sessions disturbs single trials; a real slowdown shows in
all of them). In CI
(the CI environment variable is set) every budget is multiplied by `ci_headroom`, because
shared runners are noisier than a workstation. Scenarios:

  shared-index-150-notes       memory-notices' SessionStart index over 150 fake notes
  changes-hook-absent-overhead the guarded changes hook with claude-memsync absent, minus a
                               bare `sh -c true` (what the guard adds per prompt)
  install-dry-run              ./install.sh in an empty HOME (no tool installed to ask)
  install-plugins-rerun        ./install.sh --yes --only plugins when everything is already
                               installed, with a stub claude (install.sh's own cost; each real
                               claude CLI call adds about half a second on top)
  settings-lookup-10           ten lookups in one process (the file list is found once)
  lane-hygiene-clean           lane-hygiene on a clean lane worktree with 200 tracked files
  settings-lookup              one lib/settings.sh lookup that reads all three settings files
                               and falls to the default, minus a bare bash start
  land-batch-checks-one-pr     land-batch's dry run over one PR with the stub gh: settings, the
                               clone, and every eligibility check (labels, gates, high-risk
                               paths, the PR's own CI) that runs again before each merge
  pane-ask-read                crew-nodes' pane-ask --read with the stub ssh and herdr:
                               settings, one ssh call, the remote sh and herdr (each of its
                               herdr calls costs about the same, plus the network)
  changes-hook-present-fast    memory-notices' bin/changes-hook around a stub claude-memsync that
                               returns at once (what the wrapper adds to every prompt)
  changes-hook-timeout         the same around a stub that never returns: the wall time is the
                               wrapper's timeout (500 ms here) plus the kill, under timeout + 300 ms
  crewkit-node-report          crewkit node report with the stub herdr, three agents and a node
                               state: settings, sourcing the libraries, the herdr calls, one jq
  crewkit-status-3-nodes       crewkit status on a hub with three nodes (its own, read directly,
                               and two spokes, pulled over the stub ssh), the registry synced
                               from a local bare repo

Usage: tools/perf.py [--runs N] [--only SCENARIO]
  --only crewkit-status-3-nodes measures and checks that one scenario (its budget alone; the others
  are not run).
Exit 0 = every p95 within budget, 1 = over budget or budgets out of sync, 2 = usage.
"""
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCENARIOS = ["shared-index-150-notes", "changes-hook-absent-overhead", "install-dry-run",
             "install-plugins-rerun", "settings-lookup", "settings-lookup-10", "lane-hygiene-clean",
             "land-batch-checks-one-pr", "pane-ask-read",
             "changes-hook-present-fast", "changes-hook-timeout",
             "crewkit-node-report", "crewkit-status-3-nodes"]


def p95(samples):
    s = sorted(samples)
    return s[int(0.95 * (len(s) - 1))] if s else 0.0


def best_p95(trial_samples):
    """The lowest p95 across trials: a trial disturbed by other load on the host doesn't fail
    the budget, while a real slowdown shows in every trial."""
    return min(p95(s) for s in trial_samples)


def trials(cfg):
    return int(cfg.get("trials", 3))


def headroom(cfg, env):
    return float(cfg.get("ci_headroom", 1.0)) if env.get("CI") else 1.0


def over_budget(measured, budgets, factor):
    """Failure lines: a p95 over budget x factor, or measured/budgeted scenarios out of sync. A budget
    with its own "ci_headroom" uses that instead of the factor (1.0: a hard limit, CI or not)."""
    fails = []
    for name, ms in sorted(measured.items()):
        if name not in budgets:
            fails.append(f"{name}: measured but has no budget in perf-budgets.json")
        elif ms > budgets[name]["p95_ms"] * (f := budgets[name].get("ci_headroom", factor) if factor != 1.0 else factor):
            fails.append(f"{name}: p95 {ms:.1f} ms is over its {budgets[name]['p95_ms']} ms budget"
                         + (f" (x{f} in CI)" if f != 1.0 else ""))
    for name in sorted(set(budgets) - set(measured)):
        fails.append(f"{name}: has a budget but no scenario measures it")
    return fails


def timed(cmd, runs, **kw):
    samples = []
    for _ in range(runs):
        t = time.perf_counter()
        subprocess.run(cmd, capture_output=True, check=False, **kw)
        samples.append((time.perf_counter() - t) * 1000)
    return samples


def measure(runs, n_trials=3, only=None):
    def bp(cmd, **kw):
        return best_p95([timed(cmd, runs, **kw) for _ in range(n_trials)])

    tmp = pathlib.Path(tempfile.mkdtemp(prefix="crewkit-perf-"))
    out = {}
    if only == "crewkit-status-3-nodes":
        cmd, kw = crewkit_status(tmp)
        return {only: bp(cmd, **kw)}

    sync = tmp / "sync" / "distilled"
    sync.mkdir(parents=True)
    for i in range(150):
        (sync / f"note-{i:03d}.md").write_text(
            f"---\nname: note-{i:03d}\ndescription: example note {i}\n---\n" + "body line\n" * 40)
    env = dict(os.environ, CLAUDE_MEMSYNC_DIR=str(tmp / "sync"))
    out["shared-index-150-notes"] = bp([sys.executable, str(ROOT / "plugins/memory-notices/bin/shared-index")], input=b"{}", env=env)

    hooks = json.loads((ROOT / "plugins/memory-notices/hooks/hooks.json").read_text())
    guard = hooks["hooks"]["UserPromptSubmit"][0]["hooks"][0]["command"]
    bare_env = dict(os.environ, PATH="/usr/bin:/bin")
    hook = bp(["sh", "-c", guard], input=b"{}", env=bare_env)
    bare = bp(["sh", "-c", "true"], input=b"{}", env=bare_env)
    out["changes-hook-absent-overhead"] = max(0.0, hook - bare)

    # An empty HOME: a dry run asks an installed tool its version, and this must not run the host's.
    empty = tmp / "dry-home"
    empty.mkdir()
    out["install-dry-run"] = bp([str(ROOT / "install.sh")], cwd=ROOT, env=dict(os.environ, HOME=str(empty)))

    home, stubs = tmp / "home", tmp / "stubs"
    home.mkdir()
    stubs.mkdir()
    (stubs / "claude").write_text(
        "#!/bin/sh\ncase \"$*\" in\n"
        "  'plugin marketplace list --json') echo '[{\"name\": \"crewkit\"}]' ;;\n"
        "  'plugin list --json') echo '[{\"id\": \"agent-practice@crewkit\"}, {\"id\": \"memory-notices@crewkit\"}]' ;;\n"
        "esac\n")
    (stubs / "claude").chmod(0o755)
    ienv = dict(os.environ, HOME=str(home), PATH=f"{stubs}:{os.environ['PATH']}")
    subprocess.run([str(ROOT / "install.sh"), "--yes", "--only", "plugins"], env=ienv, capture_output=True)
    out["install-plugins-rerun"] = bp([str(ROOT / "install.sh"), "--yes", "--only", "plugins"], env=ienv)

    # One crew_setting lookup that misses every file and falls to the default (the slowest
    # path: all three files read), minus a bare bash start.
    proj = tmp / "proj" / ".claude"
    proj.mkdir(parents=True)
    for f in ("crewkit.md", "crewkit.local.md"):
        (proj / f).write_text("---\n" + "".join(f"key{i}: v{i}\n" for i in range(40)) + "---\n")
    (home / ".claude").mkdir(exist_ok=True)
    (home / ".claude" / "crewkit.md").write_text("---\nrepo: o/r\n---\n")
    senv = dict(os.environ, HOME=str(home))
    lookup = f"source '{ROOT / 'lib/settings.sh'}'; crew_setting not_set dflt >/dev/null"
    with_lookup = bp(["bash", "-c", lookup], cwd=proj.parent, env=senv)
    bare = bp(["bash", "-c", "true"], cwd=proj.parent, env=senv)
    out["settings-lookup"] = max(0.0, with_lookup - bare)
    ten = f"source '{ROOT / 'lib/settings.sh'}'; for i in 1 2 3 4 5 6 7 8 9 10; do crew_setting key$i dflt >/dev/null; done"
    out["settings-lookup-10"] = max(0.0, bp(["bash", "-c", ten], cwd=proj.parent, env=senv) - bare)

    # lane-hygiene on a clean lane worktree with 200 tracked files (it runs after every step).
    g = dict(os.environ, GIT_AUTHOR_NAME="p", GIT_AUTHOR_EMAIL="p@example.com",
             GIT_COMMITTER_NAME="p", GIT_COMMITTER_EMAIL="p@example.com", HOME=str(home))
    wt = tmp / "wt"
    subprocess.run(["git", "init", "-q", "-b", "lane/p", str(wt)], check=True, env=g)
    for i in range(200):
        (wt / f"f{i}.txt").write_text(f"{i}\n")
    subprocess.run(["git", "-C", str(wt), "add", "."], check=True, env=g)
    subprocess.run(["git", "-C", str(wt), "commit", "-qm", "base"], check=True, env=g)
    out["lane-hygiene-clean"] = bp([str(ROOT / "plugins/crew-lanes/bin/lane-hygiene"), str(wt), "lane/p"], env=g)

    cmd, kw = land_batch_dry_run(tmp)
    out["land-batch-checks-one-pr"] = bp(cmd, **kw)

    cmd, kw = pane_ask_read(tmp)
    out["pane-ask-read"] = bp(cmd, **kw)

    cmd, kw = changes_hook(tmp, hangs=False)
    out["changes-hook-present-fast"] = bp(cmd, **kw)
    cmd, kw = changes_hook(tmp, hangs=True)
    # The cost is a fixed sleep, so 5 runs of one trial say all there is to say (more would only add
    # 0.5 s each). Its limit, timeout + 300 ms, is a hard one (ci_headroom 1.0 in perf-budgets.json).
    out["changes-hook-timeout"] = best_p95([timed(cmd, 5, **kw)])
    cmd, kw = node_report(tmp)
    out["crewkit-node-report"] = bp(cmd, **kw)
    cmd, kw = crewkit_status(tmp)
    out["crewkit-status-3-nodes"] = bp(cmd, **kw)
    return out


def crewkit_status(tmp):
    """crewkit status on a hub with three nodes: its own (read directly, with the stub herdr) and two
    spokes (pulled over the stub ssh, with a report key each and a forced command that prints a canned
    report). The registry is a local clone with a local bare repo as its remote."""
    root = tmp / "st"
    home, pstub, bindir = root / "home", root / "pstub", root / "bin"
    state, reg, sync = home / ".local" / "state" / "crewkit", root / "registry", root / "sync.git"
    sess = pstub / "herdr" / "local" / "default"
    for d in (sess, bindir, state / "node", state / "registry" / "keys", home / ".claude", pstub / "hosts"):
        d.mkdir(parents=True)
    (bindir / "ssh").symlink_to(ROOT / "tests" / "stubs" / "ssh")
    (bindir / "herdr").symlink_to(ROOT / "tests" / "stubs" / "herdr")
    (sess / "default").touch()
    panes = [{"pane_id": f"w1:p{i}", "workspace_id": "w1", "tab_id": "w1:t1", "agent": "claude", "name": n,
              "agent_status": "idle", "tokens": {"role": r}, "cwd": "/work/project"}
             for i, (n, r) in enumerate((("lead", "lead"), ("bridge", "bridge")), 1)]
    (sess / "panes.json").write_text(json.dumps(panes))
    (pstub / "herdr.log").touch()
    (pstub / "ssh.log").touch()
    rid = "r-aaaaaaaaaa"
    ids = {"laptop": "n-laptopaaaa", "boxa": "n-boxaaaaaaa", "boxb": "n-boxbbbbbbb"}
    (state / "node" / "default.json").write_text(json.dumps({
        "schema": 1, "node_id": ids["laptop"], "registry_id": rid, "name": "laptop", "session": "default",
        "join_token_sha256": "a" * 64, "lead": "w1:p1", "bridge": "w1:p2", "joined_at": "2026-10-27T00:00:00Z"}))
    settings = ["---", f"state_dir: \"{state}\"", f"registry.dir: \"{reg}\"", f"registry.remote: \"{sync}\""]
    settings_file = home / ".claude" / "crewkit.md"
    settings_file.write_text("\n".join(settings + ["---", ""]))
    env = dict(os.environ, HOME=str(home), PSTUB=str(pstub), PATH=f"{bindir}:{os.environ['PATH']}", CK_ROOT=str(ROOT),
               GIT_AUTHOR_NAME="p", GIT_AUTHOR_EMAIL="p@example.com", GIT_COMMITTER_NAME="p", GIT_COMMITTER_EMAIL="p@example.com")
    subprocess.run(["git", "init", "-q", "--bare", str(sync)], check=True, env=env)
    records = {}

    def record(name, report):
        keep = {k: v for k, v in report.items() if k not in ("at", "join_token_sha256")}
        records[name] = {"schema": 1, "node_id": ids[name], "name": name, "role": "hub" if name == "laptop" else "spoke",
                         "labels": {"crew": "ev"}, "boundary": "owner", "state": "ready", "expires": None, "cap": None,
                         "joined_at": "2026-10-27T00:00:00Z",
                         "versions": {"crewkit": report["crewkit"], "herdr": report["herdr"]["version"]},
                         "report": keep, "report_at": "2026-10-27T00:00:00Z"}

    out = subprocess.run([str(ROOT / "bin" / "crewkit"), "node", "report", "--session", "default"], cwd=root,
                         env=env, capture_output=True, text=True)
    if out.returncode != 0:
        raise SystemExit(f"crewkit-status-3-nodes scenario: the hub's own report fails: {out.stderr.strip()}")
    record("laptop", json.loads(out.stdout))
    for name in ("boxa", "boxb"):
        host = pstub / "hosts" / name
        (host / ".ssh").mkdir(parents=True)
        key = state / "registry" / "keys" / ids[name]
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key)], check=True)
        pub = " ".join(key.with_name(key.name + ".pub").read_text().split()[:2])
        (host / ".ssh" / "authorized_keys").write_text(f'command="cat report.json" {pub}\n')
        report = {"schema": 1, "node_id": ids[name], "name": name, "session": "default", "at": "2026-10-27T00:00:00Z",
                  "crewkit": "0.1.0", "herdr": {"version": "0.9.5", "protocol": 22, "server_running": True},
                  "platform": {"os": "linux", "arch": "arm64"}, "boot_start": "enabled", "push_gate": "installed",
                  "bridge": {"name": "bridge", "status": "idle"},
                  "agents": [{"pane_id": "w1:p1", "name": "lead", "status": "working", "role": "lead", "project": None, "access": "writer"},
                             {"pane_id": "w1:p2", "name": "bridge", "status": "idle", "role": "bridge", "project": None, "access": "reader"}],
                  "other_sessions": [], "join_token_sha256": "b" * 64}
        (host / "report.json").write_text(json.dumps(report) + "\n")
        record(name, report)
        settings += [f"nodes.{name}.host: \"{name}\"", f"nodes.{name}.node_id: {ids[name]}"]
    settings_file.write_text("\n".join(settings + ["---", ""]))
    setup = ('source "$CK_ROOT/lib/settings.sh"; source "$CK_ROOT/libexec/ck/common.sh"; source "$CK_ROOT/libexec/ck/registry.sh"; '
             'ck_reg_create "$1" "$2" "$3" || exit 1; shift 3; for r in "$@"; do ck_reg_node_put "$r" || exit 1; done; '
             'ck_reg_commit fixture || exit 1; ck_reg_push || exit 1')
    subprocess.run(["bash", "-c", setup, "_", str(reg), rid, ids["laptop"]] + [json.dumps(r) for r in records.values()],
                   check=True, env=env, capture_output=True)
    cmd = [str(ROOT / "bin" / "crewkit"), "status"]
    # Once before timing: a fast failure must not be measured as a fast status.
    r = subprocess.run(cmd, cwd=root, env=env, capture_output=True, text=True)
    if r.returncode != 0 or "unreachable" in r.stdout or r.stdout.count(" ready ") != 3:
        raise SystemExit(f"crewkit-status-3-nodes scenario: the command does not show three ready nodes: {r.stdout.strip()} {r.stderr.strip()}")
    return cmd, {"cwd": root, "env": env}


def changes_hook(tmp, hangs):
    """memory-notices' changes-hook with a stub claude-memsync (never the real one) first on PATH,
    in a state dir of its own. hangs: the stub never returns, and the wrapper's timeout is 500 ms."""
    root = tmp / ("ch-hang" if hangs else "ch-fast")
    bindir = root / "bin"
    bindir.mkdir(parents=True)
    body = "sleep 5 &\nwait\n" if hangs else "echo notice\n"
    (bindir / "claude-memsync").write_text("#!/bin/sh\n" + body)
    (bindir / "claude-memsync").chmod(0o755)
    env = dict(os.environ, PATH=f"{bindir}:{os.environ['PATH']}", XDG_STATE_HOME=str(root / "state"),
               CREWKIT_CHANGES_HOOK_TIMEOUT_MS="500")
    return [str(ROOT / "plugins/memory-notices/bin/changes-hook")], {"input": b"{}", "env": env}


def node_report(tmp):
    """crewkit node report on a node with the stub herdr (three agents) and a node state."""
    root = tmp / "nr"
    pstub, bindir, home = root / "pstub", root / "bin", root / "home"
    sess = pstub / "herdr" / "local" / "default"
    for d in (sess, bindir, home / ".local" / "state" / "crewkit" / "node"):
        d.mkdir(parents=True)
    (sess / "default").touch()
    (bindir / "herdr").symlink_to(ROOT / "tests" / "stubs" / "herdr")
    panes = [{"pane_id": f"w1:p{i}", "workspace_id": "w1", "tab_id": "w1:t1", "agent": "claude", "name": n,
              "agent_status": "idle", "tokens": {"role": r}, "cwd": "/work/project"}
             for i, (n, r) in enumerate((("lead", "lead"), ("bridge", "bridge"), ("worker", "worker")), 1)]
    (sess / "panes.json").write_text(json.dumps(panes))
    (pstub / "herdr.log").touch()
    state = {"schema": 1, "node_id": "n-abcdefg234", "name": "lab", "session": "default", "registry_id": "r-abcdefg234",
             "join_token_sha256": "a" * 64, "lead": "lead", "bridge": "bridge", "joined_at": "2026-10-27T00:00:00Z"}
    (home / ".local" / "state" / "crewkit" / "node" / "default.json").write_text(json.dumps(state))
    env = dict(os.environ, HOME=str(home), PSTUB=str(pstub), PATH=f"{bindir}:{os.environ['PATH']}")
    cmd = [str(ROOT / "bin" / "crewkit"), "node", "report", "--session", "default"]
    # Once before timing: a fast failure must not be measured as a fast report.
    r = subprocess.run(cmd, cwd=root, env=env, capture_output=True, text=True)
    if r.returncode != 0 or json.loads(r.stdout)["schema"] != 1:
        raise SystemExit(f"crewkit-node-report scenario: the command fails: {r.stderr.strip()}")
    return cmd, {"cwd": root, "env": env}


def pane_ask_read(tmp):
    """The stub ssh and herdr from tests/stubs (herdr in a fake remote home), and pane-ask --read."""
    root = tmp / "pa"
    pstub, bindir = root / "pstub", root / "bin"
    for d in (pstub / "remote" / ".local" / "bin", bindir, root / "home"):
        d.mkdir(parents=True)
    (bindir / "ssh").symlink_to(ROOT / "tests" / "stubs" / "ssh")
    (pstub / "remote" / ".local" / "bin" / "herdr").symlink_to(ROOT / "tests" / "stubs" / "herdr")
    (pstub / "screen").write_text("".join(f"line {i}\n" for i in range(200)))
    (pstub / "ssh.log").touch()
    (pstub / "herdr.log").touch()
    (root / "home" / ".claude").mkdir()
    (root / "home" / ".claude" / "crewkit.md").write_text("---\nnodes.default: lab\nnodes.lab.host: agent-host\n---\n")
    env = dict(os.environ, HOME=str(root / "home"), PSTUB=str(pstub), PATH=f"{bindir}:{os.environ['PATH']}")
    return [str(ROOT / "plugins/crew-nodes/bin/pane-ask"), "--read", "wX:pY"], {"cwd": root, "env": env}


def land_batch_dry_run(tmp):
    """A bare origin with one green PR, the stub gh from tests/stubs, and land-batch's command."""
    root = tmp / "lb"
    stub, bare, work, bindir = root / "stub", root / "origin.git", root / "work", root / "bin"
    for d in (stub / "pr" / "11", stub / "ci", bindir, root / "home"):
        d.mkdir(parents=True)
    (bindir / "gh").symlink_to(ROOT / "tests" / "stubs" / "gh")
    genv = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.com",
                GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.com")
    sh = (f"git init -q --bare -b main '{bare}' && git clone -q '{bare}' '{work}' 2>/dev/null && cd '{work}' && "
          "echo a > a.txt && git add a.txt && git commit -qm init && git push -q origin HEAD:main && "
          "git checkout -qb pr11 && echo b > b.txt && git add b.txt && git commit -qm pr && "
          "git push -q origin HEAD:refs/pull/11/head && git rev-parse HEAD")
    head = subprocess.run(["bash", "-c", sh], env=genv, capture_output=True, text=True, check=True).stdout.strip()
    for name, value in (("state", "OPEN"), ("base", "main"), ("ref", "feature-11"), ("labels", ""),
                        ("draft", "false"), ("head", head)):
        (stub / "pr" / "11" / name).write_text(value + "\n")
    (stub / "ci" / head).write_text("success\n")
    env = dict(genv, HOME=str(root / "home"), STUB=str(stub), STUB_BARE=str(bare),
               PATH=f"{bindir}:{os.environ['PATH']}", CREWKIT_REPO="OWNER/REPO",
               CREWKIT_STATE_DIR=str(root / "state"), CREWKIT_HIGH_RISK_AREAS_CONFIRMED_BY="owner",
               CREWKIT_CI_WORKFLOW=".github/workflows/ci.yml")
    return [str(ROOT / "plugins/crew-orchestrator/bin/land-batch"), "11"], {"cwd": work, "env": env}


def main(argv):
    cfg = json.loads((ROOT / "perf-budgets.json").read_text())
    runs = int(cfg.get("runs", 20))
    only = None
    rest = list(argv)
    while rest:
        if rest[0] == "--runs" and len(rest) >= 2 and rest[1].isdigit():
            runs = int(rest[1])
        elif rest[0] == "--only" and len(rest) >= 2 and rest[1] == "crewkit-status-3-nodes":
            only = rest[1]
        else:
            print(__doc__.strip(), file=sys.stderr)
            return 2
        rest = rest[2:]
    factor = headroom(cfg, os.environ)
    measured = measure(runs, trials(cfg), only)
    for name in (SCENARIOS if only is None else [only]):
        budget = cfg["budgets"].get(name, {}).get("p95_ms", "?")
        print(f"  {name:30} p95 {measured[name]:7.1f} ms   budget {budget} ms")
    budgets = cfg["budgets"] if only is None else {k: v for k, v in cfg["budgets"].items() if k == only}
    fails = over_budget(measured, budgets, factor)
    for f in fails:
        print(f"FAIL {f}")
    print(f"perf: best of {trials(cfg)} trials of {runs} runs, headroom x{factor}: " + ("over budget" if fails else "within budget"))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
