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
