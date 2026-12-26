#!/usr/bin/env bats
# The test runners pin umask 022 themselves, so a caller's umask 0002 cannot change what the suite sees.

bats_require_minimum_version 1.5.0
load helpers

# pins tests/run.sh: bats under it sees umask 022 whatever the caller's umask is.
@test "tests/run.sh runs bats with umask 022 whatever the caller's umask" {
  local f="$BATS_TEST_TMPDIR/umask-fixture.bats"
  cat > "$f" <<'BATS'
@test "umask is 022" {
  [ "$(umask)" = 0022 ]
}
BATS
  cd "$BATS_TEST_DIRNAME/.."
  # a nested bats must not inherit this run's own bats state
  run bash -c 'umask 0002; unset $(compgen -v BATS_); tests/run.sh "$1"' _ "$f"
  [ "$status" -eq 0 ]
  [[ $output == *"ok 1"* ]]
}

# pins tools/coverage.sh: the container command sets umask 022 before kcov (and so bats) starts.
# Static, because kcov is not available in this lane.
@test "tools/coverage.sh runs kcov and bats under umask 022 inside the container" {
  local f="$BATS_TEST_DIRNAME/../tools/coverage.sh" um kc
  um=$(grep -nF 'umask 022; exec "$@"' "$f" | head -1 | cut -d: -f1)
  kc=$(grep -nF 'kcov --include-pattern' "$f" | head -1 | cut -d: -f1)
  [ -n "$um" ] || { echo "no umask 022; exec \"\$@\" in tools/coverage.sh"; return 1; }
  [ -n "$kc" ] || { echo "no kcov --include-pattern line in tools/coverage.sh"; return 1; }
  # the same line or an earlier one of the docker run command
  [ "$um" -le "$kc" ]
}
