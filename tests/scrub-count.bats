#!/usr/bin/env bats
# tools/scrub.sh prints how many denylist patterns it loaded, as evidence that a clean run really
# checked something: "scrub: denylist loaded: N patterns" on stderr, and a clean run ends
# "scrub: clean (N denylist patterns, M files)". The count is a number only, never a pattern.
# Every denylist here is synthetic, made in the test's temp directory; the canary is a made-up string.

bats_require_minimum_version 1.5.0

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  T="$BATS_TEST_TMPDIR/t"
  git init -q -b main "$T"
  cd "$T" || return 1
  export GIT_AUTHOR_NAME=dev GIT_AUTHOR_EMAIL=dev@example.com GIT_COMMITTER_NAME=dev GIT_COMMITTER_EMAIL=dev@example.com
  CANARY="zq-canary""-7731"
  export SCRUB_DENYLIST="$BATS_TEST_TMPDIR/denylist.txt"
  echo hello > readme.txt
  git add readme.txt && git commit -qm first
}

scrub() { run --separate-stderr "$REPO/tools/scrub.sh" "$@"; }
# last_line: the last line of the captured stdout.
last_line() { last=${lines[${#lines[@]}-1]}; }
no_canary() { # neither stdout nor stderr holds the canary text
  [[ $output != *"$CANARY"* && $stderr != *"$CANARY"* ]] || { echo "the canary was printed"; return 1; }
}

@test "--require-denylist with a missing list is non-zero" {
  export SCRUB_DENYLIST="$BATS_TEST_TMPDIR/no-such-list.txt"
  scrub --require-denylist
  [ "$status" -eq 1 ]
}

@test "--require-denylist with a comment-only list is non-zero" {
  printf '# only a comment\n\n   \n' > "$SCRUB_DENYLIST"
  scrub --require-denylist
  [ "$status" -eq 1 ]
}

@test "a clean run with a 3-pattern list prints the loaded count and ends with the clean line" {
  printf 'alpha-one\nbeta-two\ngamma-three\n' > "$SCRUB_DENYLIST"
  scrub
  [ "$status" -eq 0 ]
  [[ $stderr == *"scrub: denylist loaded: 3 patterns"* ]]
  last_line
  [[ $last == "scrub: clean (3 denylist patterns, "* ]]
  re='^scrub: clean \(3 denylist patterns, [0-9]+ files\)$'
  [[ $last =~ $re ]]
}

@test "the clean line starts with exactly the 12 characters 'scrub: clean'" {
  printf 'alpha-one\n' > "$SCRUB_DENYLIST"
  scrub
  [ "$status" -eq 0 ]
  last_line
  [ "${last:0:12}" = "scrub: clean" ]
  [[ $last == "scrub: clean ("* ]]
}

@test "the count skips comments, blank lines and class tags" {
  printf '# comment\n\nterm-one #class=firm\n  # indented comment\nterm-two\n' > "$SCRUB_DENYLIST"
  scrub
  [ "$status" -eq 0 ]
  [[ $stderr == *"scrub: denylist loaded: 2 patterns"* ]]
  last_line
  [[ $last == "scrub: clean (2 denylist patterns, "* ]]
}

@test "under --private-infra the loaded count and the clean line leave out the crew-host lines" {
  printf 'host-one #class=crew-host\nhost-two #class=crew-host\nplain-one\nfirm-one #class=firm\n' > "$SCRUB_DENYLIST"
  export SCRUB_PRIVATE_REMOTES="$BATS_TEST_TMPDIR/private-remotes.txt"
  printf '%s\n' "git@example.com:org/private-thing.git" > "$SCRUB_PRIVATE_REMOTES"
  git remote add origin "git@example.com:org/private-thing.git"
  # without the flag all 4 patterns count
  scrub
  [ "$status" -eq 0 ]
  [[ $stderr == *"scrub: denylist loaded: 4 patterns"* ]]
  last_line
  [[ $last == "scrub: clean (4 denylist patterns, 1 files)" ]]
  # with it only the 2 that are not crew-host count
  scrub --private-infra
  [ "$status" -eq 0 ]
  [[ $stderr == *"scrub: denylist loaded: 2 patterns"* ]]
  last_line
  [[ $last == "scrub: clean (2 denylist patterns, 1 files)" ]]
}

@test "--all counts an untracked, not-ignored file that the plain run does not" {
  printf 'alpha-one\n' > "$SCRUB_DENYLIST"
  echo untracked > extra.txt
  scrub
  [ "$status" -eq 0 ]
  last_line
  [[ $last == "scrub: clean (1 denylist patterns, 1 files)" ]]
  scrub --all
  [ "$status" -eq 0 ]
  last_line
  [[ $last == "scrub: clean (1 denylist patterns, 2 files)" ]]
}

@test "--history: M counts the distinct blobs in the history, not files or commits; N is the loaded count" {
  printf 'alpha-one\nbeta-two\n' > "$SCRUB_DENYLIST"
  # commit 2 adds a new blob (other.txt) and a second path with the same content as readme.txt,
  # which is the same blob. The work tree now has 3 files; the history holds 2 blobs.
  echo other > other.txt
  cp readme.txt copy.txt
  git add other.txt copy.txt && git commit -qm second
  # commit 3 adds no blob, so the history has 3 commits against 2 blobs: a count of commits would show 3
  git commit -q --allow-empty -m third
  scrub --history
  [ "$status" -eq 0 ]
  [[ $stderr == *"scrub: denylist loaded: 2 patterns"* ]]
  last_line
  [[ $last == "scrub: clean (2 denylist patterns, 2 files)" ]]
}

@test "the count is of the files scanned" {
  printf 'alpha-one\n' > "$SCRUB_DENYLIST"
  echo more > second.txt; echo third > third.txt
  git add second.txt third.txt && git commit -qm more
  scrub
  [ "$status" -eq 0 ]
  last_line
  [[ $last == "scrub: clean (1 denylist patterns, 3 files)" ]]
}

@test "the canary pattern is never printed, on a clean run or a run with a finding" {
  printf 'alpha-one\n%s\n' "$CANARY" > "$SCRUB_DENYLIST"
  scrub
  [ "$status" -eq 0 ]
  [[ $stderr == *"scrub: denylist loaded: 2 patterns"* ]]
  no_canary
  printf 'text with %s inside\n' "$CANARY" > hit.txt
  git add hit.txt && git commit -qm hit
  scrub
  [ "$status" -eq 1 ]
  no_canary
}

@test "a file that matches the canary is still found: one finding" {
  printf 'alpha-one\n%s\n' "$CANARY" > "$SCRUB_DENYLIST"
  printf 'text with %s inside\n' "$CANARY" > hit.txt
  git add hit.txt && git commit -qm hit
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *denylist*hit.txt*" 1"* ]]
  [[ $output == *"scrub: 1 finding(s)"* ]]
  [[ $output != *"scrub: clean"* ]]
}

@test "--secrets-only loads no denylist: no loaded line, and a clean line that says so" {
  printf 'alpha-one\nbeta-two\n' > "$SCRUB_DENYLIST"
  scrub --secrets-only
  [ "$status" -eq 0 ]
  [[ $output != *"denylist loaded"* && $stderr != *"denylist loaded"* ]]
  last_line
  [[ $last == "scrub: clean (secrets only, "* ]]
  re='^scrub: clean \(secrets only, [0-9]+ files\)$'
  [[ $last =~ $re ]]
}

@test "without --require-denylist a missing list warns, loads nothing, and the clean line says 0 patterns" {
  export SCRUB_DENYLIST="$BATS_TEST_TMPDIR/no-such-list.txt"
  scrub
  [ "$status" -eq 0 ]
  [[ $output != *"denylist loaded"* && $stderr != *"denylist loaded"* ]]
  [[ $output == *"scrub: WARNING no private denylist found"* ]]
  last_line
  [[ $last == "scrub: clean (0 denylist patterns, "* ]]
}
