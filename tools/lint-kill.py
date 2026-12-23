#!/usr/bin/env python3
"""lint-kill.py: refuse a direct os.kill / os.killpg, and a mocked launcher that has no mocked kill.

    tools/lint-kill.py [PATH...]   # PATH is a file or a directory; none = the repo's tracked .py files

A mutant can remove a guard in front of a mocked `subprocess.Popen`: a mock used as an int is 1,
`os.killpg(1, SIGKILL)` is `kill(-1)`, and that ends every process of the user. tools/safe_kill.py
refuses such a target; this lint keeps the rest of the code on it. Two findings, one per use, in line
order, as `PATH:LINE: message`:

  direct kill: any use of `os.kill` or `os.killpg`, a call or a plain reference (`f = os.kill`,
  `run(os.kill)`), also through `import os as x` and through `something.os.kill`, and `from os import
  kill` / `killpg` (also with `as`) or `from os import *`. The posix module counts like os (`import
  posix`, `import posix as x`, `from posix import kill`). Send signals through safe_kill.kill_process
  / kill_group instead. Allowed only in the files of ALLOWED, each with its reason below. A patch by
  name (`mock.patch("os.kill")`, `mock.patch.object(os, "kill")`) passes a string, so it is no use and
  no finding.

  mocked launcher without a mocked kill: a function (or class) that mocks `Popen`, or the whole
  `subprocess` module, and does not also patch a kill in the same scope. A mock is `mock.patch("...Popen")`,
  `mock.patch("mod.subprocess")`, `mock.patch.object(x, "Popen", ...)`, `mock.patch.object(x,
  "subprocess")`, `x.Popen = ...` or `setattr(x, "Popen", ...)`; as a decorator, a `with` item or a
  statement. `patch` may be a simple alias (`from unittest.mock import patch as p`). An assignment
  whose value is itself `<x>.Popen` (`self.Popen = subprocess.Popen`) is no mock.
  A kill patch is a patch of `kill`, `killpg`, `kill_process` or `kill_group` whose target is on os,
  posix or safe_kill: for a string the part before the last dot ends in `os`, `posix` or `safe_kill`
  (`"os.kill"`, `"mod.os.killpg"`, `"tools.safe_kill.kill_group"`), for `patch.object` the first argument
  is a name or attribute that is os (with its aliases) or safe_kill. `"subprocess.Popen.kill"` and
  `patch.object(proc, "kill")` do not count. One kill patch in the scope is enough, and a `wraps=` spy
  counts. A scope is a function or a class: a decorator belongs to what it decorates, so a class
  decorator's kill patch counts only inside that class. A kill patched in an enclosing scope or at
  module level counts; one in another function or class does not.

A .py file that does not parse (or cannot be read) is a finding, not a skip.

Known limits (not seen by this lint):
  - code inside strings (a program a test hands to a child process), and a string that is `exec`ed;
  - `getattr(os, "kill")`, `__import__("os")`, `vars(os)["kill"]` and any other indirect name;
  - a Popen patch and its kill patch split over setUp and a test: the test is flagged;
  - `patch.multiple`, a patch with the target given by keyword, a `patch` bound any other way than
    `from unittest.mock import patch [as p]` (`p = mock.patch`), and `safe_kill` imported under
    another name;
  - a restore in another function (`subprocess.Popen = real` in a tearDown) is flagged like the mock:
    patch a kill there too, or restore through the patcher;
  - `Popen.kill` / `send_signal` on a handle: Python guards those by the handle's own pid.

Why each allowed file is allowed (the list is matched by the path inside this repository, so the same
file name anywhere else is a finding):
  - tools/safe_kill.py is the guard: the one file that calls os.kill and os.killpg for everyone else.
  - tools/signal_scope.py is frozen; its two calls send signal 0 to a checked parent pid, which
    delivers nothing.

With no PATH it scans the repo's tracked .py files (`git ls-files`), or walks the checkout when git
lists none. Exit 0 = clean, 1 = findings, 2 = usage (an unknown option or a path that does not exist).
"""
import ast
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SKIP_DIRS = {".git", "node_modules", ".cache", "__pycache__"}
ALLOWED = {
    "tools/safe_kill.py": "the guard itself",
    "tools/signal_scope.py": "frozen; only signal 0 to a checked parent pid",
}
MODULES = {"os", "posix"}
SIGNALS = {"kill", "killpg"}
KILL_PATCHES = {"kill", "killpg", "kill_process", "kill_group"}
OWNERS = {"os", "posix", "safe_kill"}
POPEN_NAMES = {"Popen", "subprocess"}
USE_MESSAGE = "{} (send signals through safe_kill.kill_process or safe_kill.kill_group)"
POPEN_MESSAGE = ("Popen is mocked here and no kill is patched in the same function (also patch os.kill and "
                 "os.killpg, or safe_kill.kill_process and safe_kill.kill_group): a mock pid counts as 1")


def os_names(tree):
    """The names os and posix go by in the file: themselves and every `import os as x`."""
    names = set(MODULES)
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            names.update(a.asname for a in node.names if a.name in MODULES and a.asname)
    return names


def patch_names(tree):
    """`patch` and every `from unittest.mock import patch as p` alias of it."""
    names = {"patch"}
    for node in ast.walk(tree):
        if isinstance(node, ast.ImportFrom) and node.module in ("unittest.mock", "mock"):
            names.update(a.asname for a in node.names if a.name == "patch" and a.asname)
    return names


def is_patch(node, patches):
    """`patch`, an alias of it, or `anything.patch`."""
    if isinstance(node, ast.Name):
        return node.id in patches
    return isinstance(node, ast.Attribute) and node.attr == "patch"


def string(node):
    return node.value if isinstance(node, ast.Constant) and isinstance(node.value, str) else None


def last_name(node):
    """`c` for the name `c` and for `a.b.c`; None for anything else."""
    if isinstance(node, ast.Name):
        return node.id
    if isinstance(node, ast.Attribute):
        return node.attr
    return None


def patch_target(call, patches):
    """(owner, name, dotted) for a `patch("a.b.NAME")` or `patch.object(x, "NAME")` call, or None. The
    owner is the last name before NAME ("b", or x's last name); dotted is True for the string form."""
    func = call.func
    if is_patch(func, patches) and call.args:
        target = string(call.args[0])
        if not target:
            return None
        prefix, _, name = target.rpartition(".")
        return (prefix.split(".")[-1] or None), name, True
    if (isinstance(func, ast.Attribute) and func.attr == "object" and is_patch(func.value, patches)
            and len(call.args) > 1):
        name = string(call.args[1])
        return (last_name(call.args[0]), name, False) if name else None
    return None


def is_popen_attr(node):
    """True for `something.Popen` itself (a value that restores, not a mock)."""
    return isinstance(node, ast.Attribute) and node.attr == "Popen"


def assigned_popen(node):
    """True for an assignment whose target is `something.Popen`."""
    stack = list(node.targets) if isinstance(node, ast.Assign) else [node.target]
    while stack:
        target = stack.pop()
        if isinstance(target, (ast.Tuple, ast.List)):
            stack.extend(target.elts)
        elif isinstance(target, ast.Attribute) and target.attr == "Popen":
            return True
    return False


def setattr_popen(call):
    """True for `setattr(x, "Popen", value)` where the value is not itself `something.Popen`."""
    func = call.func
    if not (isinstance(func, ast.Name) and func.id == "setattr" and len(call.args) >= 2):
        return False
    if string(call.args[1]) not in POPEN_NAMES:
        return False
    return not (len(call.args) > 2 and is_popen_attr(call.args[2]))


class Scanner(ast.NodeVisitor):
    def __init__(self, names, patches, allowed):
        self.names = names
        self.patches = patches
        self.allowed = allowed
        self.scope = [None]  # the module, then each enclosing function or class
        self.uses = []       # (line, column, message)
        self.popens = []     # (line, column, scope chain)
        self.kills = set()   # the scopes that patch a kill (None = the module)

    def visit_scope(self, node):
        self.scope.append(node)  # its decorators, defaults and body all belong to it
        self.generic_visit(node)
        self.scope.pop()

    visit_FunctionDef = visit_AsyncFunctionDef = visit_Lambda = visit_ClassDef = visit_scope

    def visit_Attribute(self, node):
        value = node.value
        through_os = ((isinstance(value, ast.Name) and value.id in self.names)
                      or (isinstance(value, ast.Attribute) and value.attr == "os"))
        if node.attr in SIGNALS and through_os and not self.allowed:
            self.uses.append((node.lineno, node.col_offset, USE_MESSAGE.format(f"direct os.{node.attr}")))
        self.generic_visit(node)

    def visit_ImportFrom(self, node):
        if node.module in MODULES and node.level == 0 and not self.allowed:
            for alias in node.names:
                if alias.name in SIGNALS or alias.name == "*":
                    line = getattr(alias, "lineno", node.lineno)
                    col = getattr(alias, "col_offset", node.col_offset)
                    what = f"direct import of {node.module}.{alias.name}"
                    self.uses.append((line, col, USE_MESSAGE.format(what)))

    def classify(self, call):
        """'popen' for a patch of Popen or of the whole subprocess module; 'kill' for a patch of a kill
        on os, posix or safe_kill; else None."""
        found = patch_target(call, self.patches)
        if found is None:
            return None
        owner, name, dotted = found
        if name in POPEN_NAMES:
            return "popen"
        owners = OWNERS if dotted else self.names | {"safe_kill"}
        if name in KILL_PATCHES and owner in owners:
            return "kill"
        return None

    def visit_Call(self, node):
        kind = self.classify(node)
        if kind == "popen" or setattr_popen(node):
            self.popens.append((node.lineno, node.col_offset, tuple(self.scope)))
        elif kind == "kill":
            self.kills.add(self.scope[-1])
        self.generic_visit(node)

    def visit_assignment(self, node):
        if assigned_popen(node) and not is_popen_attr(node.value):
            self.popens.append((node.lineno, node.col_offset, tuple(self.scope)))
        self.generic_visit(node)

    visit_Assign = visit_AnnAssign = visit_AugAssign = visit_assignment

    def findings(self):
        out = list(self.uses)
        for line, col, chain in self.popens:
            if not any(scope in self.kills for scope in chain):
                out.append((line, col, POPEN_MESSAGE))
        return sorted(out, key=lambda f: (f[0], f[1]))


def is_allowed(path):
    try:
        rel = path.resolve().relative_to(REPO)
    except (OSError, ValueError):
        return False
    return rel.as_posix() in ALLOWED


def scan_file(path, label):
    """The findings of one file, as `LABEL:LINE: MESSAGE`."""
    try:
        tree = ast.parse(path.read_bytes(), filename=label)
    except OSError as e:
        return [f"{label}:1: cannot be read, so not checked ({e.strerror or e})"]
    except SyntaxError as e:
        return [f"{label}:{e.lineno or 1}: does not parse, so not checked (SyntaxError: {e.msg})"]
    except ValueError as e:
        return [f"{label}:1: does not parse, so not checked ({e})"]
    scanner = Scanner(os_names(tree), patch_names(tree), is_allowed(path))
    scanner.visit(tree)
    return [f"{label}:{line}: {message}" for line, _, message in scanner.findings()]


def walk(root):
    """Yield (file, label) for every .py file under a directory."""
    for path in sorted(root.rglob("*.py")):
        if any(part in SKIP_DIRS for part in path.relative_to(root).parts) or not path.is_file():
            continue
        yield path, str(path)


def expand(arg):
    """A file argument is scanned as it is; a directory is walked."""
    path = Path(arg)
    if path.is_file():
        yield path, arg
    else:
        yield from walk(path)


def tracked():
    """The tracked .py files as repo-relative paths, or None outside a git checkout."""
    try:
        out = subprocess.run(["git", "-C", str(REPO), "ls-files", "-z", "--", "*.py"],
                             capture_output=True, check=True).stdout
    except (OSError, subprocess.CalledProcessError):
        return None
    return sorted(p for p in out.decode("utf-8", errors="replace").split("\0") if p)


def default_files():
    names = tracked()
    if not names:
        for path, _ in walk(REPO):
            yield path, path.relative_to(REPO).as_posix()
        return
    for name in names:
        if (REPO / name).is_file():
            yield REPO / name, name


def main(argv):
    args = argv[1:]
    if any(a.startswith("-") for a in args):
        print(__doc__.split("\n\n")[0], file=sys.stderr)
        print("lint-kill: usage: lint-kill.py [PATH...]", file=sys.stderr)
        return 2
    for a in args:
        if not Path(a).exists():
            print(f"lint-kill: {a}: no such file or directory", file=sys.stderr)
            return 2
    files = (f for a in args for f in expand(a)) if args else default_files()
    findings = []
    for path, label in files:
        findings.extend(scan_file(path, label))
    for f in findings:
        print(f)
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
