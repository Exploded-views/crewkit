#!/usr/bin/env bats
# The mutant spec for tools/gate/land-ask-check.sh (tests/mutants/land-ask-check.json). These tests run OUTSIDE the
# spec's own suite: a spec check inside the mutated suite fails under every mutant and so masks which test kills it.

bats_require_minimum_version 1.5.0

SCRIPT_REL=tools/gate/land-ask-check.sh

setup() {
  ROOT=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  SCRIPT=$ROOT/$SCRIPT_REL
  MSPEC=$ROOT/tests/mutants/land-ask-check.json
}

@test "the spec's suite reads no mutant spec" {
  run python3 -I -c '
import json, os, sys
root, spec_path = sys.argv[1:3]
with open(spec_path, encoding="utf-8") as fh:
    spec = json.load(fh)
files = [a for a in spec["suite"] if a.endswith(".bats")]
if not files:
    print("the spec names no bats file in its suite")
    sys.exit(1)
bad = []
for rel in files:
    with open(os.path.join(root, rel), encoding="utf-8") as fh:
        for n, line in enumerate(fh, 1):
            if "mutants/" in line:
                bad.append("%s:%d reads a mutant spec" % (rel, n))
for b in bad:
    print(b)
sys.exit(1 if bad else 0)
' "$ROOT" "$MSPEC"
  [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
}

@test "every named mutant applies once and the mutated script parses" {
  mspec=$MSPEC
  run python3 -I -c '
import json, subprocess, sys
spec_path, script_path, tmp = sys.argv[1:4]
with open(spec_path, encoding="utf-8") as fh:
    spec = json.load(fh)
with open(script_path, encoding="utf-8") as fh:
    text = fh.read()
out = tmp + "/mutated.sh"
bad = []
for m in spec["mutants"]:
    n = text.count(m["old"])
    if n != 1:
        bad.append("old occurs %d times (want 1): %s" % (n, m["name"]))
        continue
    with open(out, "w", encoding="utf-8") as fh:
        fh.write(text.replace(m["old"], m["new"], 1))
    r = subprocess.run(["bash", "-n", out], capture_output=True, text=True)
    if r.returncode != 0:
        bad.append("does not parse: %s" % m["name"])
for b in bad:
    print(b)
sys.exit(1 if bad else 0)
' "$mspec" "$SCRIPT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
}
