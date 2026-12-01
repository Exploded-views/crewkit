#!/usr/bin/env bats
# tools/lint-waiters.py: a wait written as a loop over the full-command-line process search can
# match its own shell and never end; the lint refuses it in scripts and in the fenced blocks of
# briefs.

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  LINT="$REPO/tools/lint-waiters.py"
  FIX="$REPO/tests/fixtures/lint-waiters"
  # The loop words are spelled out in pieces, so this file doesn't trip the scan of its own text.
  P=pg; P+=rep
  W=whi; W+=le
  U=unt; U+=il
  MSG='pgrep -f waiter loop (wait on a recorded pid with a timeout instead)'
  D="$BATS_TEST_TMPDIR/d"
  mkdir -p "$D"
}

# lint_line LINE: a script of one line, written to $D/one.sh, linted (the result is in $status and $output).
lint_line() {
  printf '#!/usr/bin/env bash\n%s\n' "$1" > "$D/one.sh"
  run python3 "$LINT" "$D/one.sh"
}

@test "the fenced waiter in a brief fixture fails with exit 1 and names file:line" {
  run python3 "$LINT" "$FIX/brief-fenced.md"
  [ "$status" -eq 1 ]
  [ "$output" = "$FIX/brief-fenced.md:6: $MSG" ]
}

@test "the waiter in a script fixture fails with exit 1 and names file:line" {
  run python3 "$LINT" "$FIX/waiter.sh"
  [ "$status" -eq 1 ]
  [ "$output" = "$FIX/waiter.sh:5: $MSG" ]
}

@test "a script that waits on a recorded pid with a timeout passes" {
  run python3 "$LINT" "$FIX/clean-pid.sh"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a brief that names the search in prose only passes" {
  run python3 "$LINT" "$FIX/clean-prose.md"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "the host-safety skill, which names the search in prose, passes" {
  run python3 "$LINT" "$REPO/plugins/agent-practice/skills/host-safety/SKILL.md"
  [ "$status" -eq 0 ]
}

@test "every option cluster that includes f is caught, in both loop words" {
  local opt kw
  for kw in "$W" "$U"; do
    for opt in -f -af -fl -fx -lf -fa --full "-u root -f" "-x -f"; do
      lint_line "$kw $P $opt name; do sleep 1; done"
      [ "$status" -eq 1 ] || { echo "not caught: $kw $opt"; return 1; }
      [ "$output" = "$D/one.sh:2: $MSG" ]
    done
  done
}

@test "the negated form and the forms inside brackets and a substitution are caught" {
  local form
  for form in \
    "$W ! $P -f name; do sleep 1; done" \
    "$U ! $P -f name; do sleep 1; done" \
    "$W [ -n \"\$($P -f name)\" ]; do sleep 1; done" \
    "$W [[ -n \$($P -f name) ]]; do sleep 1; done" \
    "$W \$($P -f name) >/dev/null; do sleep 1; done" \
    "$W $P -f name && true; do sleep 1; done" \
    "  $W $P -f name" \
    "echo go; $W $P -f name; do sleep 1; done" \
    "if x; then $W $P -f name; do sleep 1; done; fi" \
    "$W /usr/bin/$P -f name; do sleep 1; done" \
    "$W sleep 1; $P -f name; do sleep 1; done" \
    "$U sleep 1; ! $P -af name; do sleep 1; done" \
    "bash -c '$W $P -f name >/dev/null; do sleep 5; done'" \
    "sh -c \"$W $P -f name >/dev/null; do sleep 5; done\"" \
    "timeout 300 bash -c '$U ! $P -f name; do sleep 5; done'"; do
    lint_line "$form"
    [ "$status" -eq 1 ] || { echo "not caught: $form"; return 1; }
  done
}

@test "the exact-name search, the plain search and a search outside a loop condition pass" {
  local form
  for form in \
    "$W $P -x name; do sleep 1; done" \
    "$W $P name; do sleep 1; done" \
    "$W $P -u root name; do sleep 1; done" \
    "$W $P -F file; do sleep 1; done" \
    "$W true; do $P -f name; done" \
    "$P -f name" \
    "x=\$($P -f name)" \
    "if $P -f name; then echo up; fi" \
    "echo \"$P -f name and $W\"" \
    "echo \"never $W $P -f name; do sleep 1; done\"" \
    "bash -c '$W true; do $P -f name; done'" \
    "bash -c '$W $P -x name; do sleep 5; done'" \
    "timeout 300 bash -c 'echo $W $P -f name'" \
    "$W kill -0 \"\$pid\"; do sleep 1; done"; do
    lint_line "$form"
    [ "$status" -eq 0 ] || { echo "caught: $form"; return 1; }
  done
}

@test "a trailing comment is dropped before the match" {
  # the loop sits in command position inside the comment, so it is a finding unless the comment goes
  lint_line "true # ; $W $P -f name; do sleep 1; done"
  [ "$status" -eq 0 ]
  lint_line "sleep 1  # do $W $P -f name; done"
  [ "$status" -eq 0 ]
  lint_line "# ; $W $P -f name; do sleep 1; done"
  [ "$status" -eq 0 ]
  lint_line "$W $P -f name; do sleep 1; done  # keep"
  [ "$status" -eq 1 ]
}

@test "a condition split over lines is out of scope" {
  printf '#!/usr/bin/env bash\n%s \\\n  %s -f name; do sleep 1; done\n' "$W" "$P" > "$D/split.sh"
  run python3 "$LINT" "$D/split.sh"
  [ "$status" -eq 0 ]
}

@test "in a brief only fenced blocks are scanned, with any info string, either fence char" {
  local body="$W $P -f name; do sleep 1; done"
  printf '# t\n\n```\n%s\n```\n' "$body" > "$D/a.md"
  printf '# t\n\n```sh\n%s\n```\n' "$body" > "$D/b.md"
  printf '# t\n\n~~~bash\n%s\n~~~\n' "$body" > "$D/c.md"
  printf '# t\n\n````text\n```\n%s\n```\n````\n' "$body" > "$D/d.md"
  printf '# t\n\n- item\n\n  ```bash\n  %s\n  ```\n' "$body" > "$D/e.md"
  local f
  for f in a b c d e; do
    run python3 "$LINT" "$D/$f.md"
    [ "$status" -eq 1 ] || { echo "not caught in $f.md"; return 1; }
  done
}

@test "in a brief the same line outside a fence passes: prose, before and after a block" {
  local body="$W $P -f name; do sleep 1; done"
  printf '# t\n\n%s\n\n```bash\necho ok\n```\n\n%s\n\n    %s\n' "$body" "$body" "$body" > "$D/p.md"
  run python3 "$LINT" "$D/p.md"
  [ "$status" -eq 0 ]
  # a fence closes on a line of the same character, so the line after the closing tildes is prose
  printf '# t\n\n~~~\n```\n~~~\n%s\n' "$body" > "$D/q.md"
  run python3 "$LINT" "$D/q.md"
  [ "$status" -eq 0 ]
}

@test "a file with a shell extension is scanned: .sh, .bash and .bats" {
  local ext
  for ext in sh bash bats; do
    printf '%s\n' "$W $P -f name; do sleep 1; done" > "$D/x.$ext"
    run python3 "$LINT" "$D/x.$ext"
    [ "$status" -eq 1 ] || { echo "not scanned: .$ext"; return 1; }
  done
}

@test "an extensionless file is scanned when its first line is a sh or bash shebang" {
  local sb n=0
  for sb in '#!/bin/sh' '#!/bin/bash' '#!/usr/bin/env bash' '#!/usr/bin/env sh' '#! /bin/bash -eu'; do
    n=$((n + 1))
    printf '%s\n%s\n' "$sb" "$W $P -f name; do sleep 1; done" > "$D/tool$n"
    run python3 "$LINT" "$D/tool$n"
    [ "$status" -eq 1 ] || { echo "not scanned: $sb"; return 1; }
  done
}

@test "an extensionless file with another shebang or none, and other extensions, are not scanned" {
  local line="$W $P -f name; do sleep 1; done"
  printf '#!/usr/bin/env python3\n%s\n' "$line" > "$D/py"
  printf '%s\n' "$line" > "$D/plain"
  printf '#!/bin/zsh\n%s\n' "$line" > "$D/zshtool"
  printf '#!/bin/sh\n%s\n' "$line" > "$D/notes.txt"
  : > "$D/blank"
  run python3 "$LINT" "$D/py" "$D/plain" "$D/zshtool" "$D/notes.txt" "$D/blank"
  [ "$status" -eq 0 ]
}

@test "a directory is walked, findings are named file:line, and every finding is printed" {
  mkdir -p "$D/sub/deep"
  printf '#!/bin/sh\n\n%s\n' "$W $P -f a; do sleep 1; done" > "$D/sub/a.sh"
  printf '# t\n\n```\n%s\n```\n' "$U $P -fl b; do sleep 1; done" > "$D/sub/deep/b.md"
  run python3 "$LINT" "$D/sub"
  [ "$status" -eq 1 ]
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" = "$D/sub/a.sh:3: $MSG" ]
  [ "${lines[1]}" = "$D/sub/deep/b.md:4: $MSG" ]
}

@test "a clean directory passes with no output" {
  mkdir -p "$D/clean"
  cp "$FIX/clean-pid.sh" "$FIX/clean-prose.md" "$D/clean/"
  run python3 "$LINT" "$D/clean"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "the repo's default scan is clean" {
  run python3 "$LINT"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "the default scan leaves out tests/fixtures/lint-waiters, which holds deliberate findings" {
  # the fixtures are in the tree the default scan walks, and it still passes ...
  [ -f "$FIX/waiter.sh" ]
  run python3 "$LINT"
  [ "$status" -eq 0 ]
  # ... while scanning that directory by name finds them
  run python3 "$LINT" "$FIX"
  [ "$status" -eq 1 ]
  [[ $output == *"waiter.sh:5: $MSG"* ]]
  [[ $output == *"brief-fenced.md:6: $MSG"* ]]
}

# mini_repo: a git repo in $D/repo with its own copy of the tool (the tool finds its repo from its
# own path), tracking only README.md and tests/clean.sh; tests/untracked.sh holds a waiter and is
# not tracked. $1 = "tracked" tracks tests/clean.sh too, anything else leaves it untracked as well.
mini_repo() {
  R="$D/repo"
  mkdir -p "$R/tools" "$R/tests"
  cp "$LINT" "$R/tools/lint-waiters.py"
  git -C "$R" init -q
  echo hello > "$R/README.md"
  printf '#!/usr/bin/env bash\necho clean\n' > "$R/tests/clean.sh"
  printf '#!/usr/bin/env bash\n%s %s -f X; do sleep 1; done\n' "$W" "$P" > "$R/tests/untracked.sh"
  git -C "$R" add README.md
  if [ "${1-}" = tracked ]; then git -C "$R" add tests/clean.sh; fi
}

@test "in a git checkout that tracks no default root, the scan falls back to the walk and says so on stderr" {
  bats_require_minimum_version 1.5.0
  mini_repo none
  cd "$D/repo"
  run --separate-stderr python3 tools/lint-waiters.py
  [ "$status" -eq 1 ]
  [ "$output" = "tests/untracked.sh:2: $MSG" ]
  [ "$stderr" = "lint-waiters: git lists no file under the default roots; scanning the filesystem instead" ]
}

@test "in a checkout the default scan reads git ls-files: an untracked waiter is not reported, from any cwd" {
  bats_require_minimum_version 1.5.0
  mini_repo tracked
  cd "$D/repo"
  run --separate-stderr python3 tools/lint-waiters.py
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -z "$stderr" ]
  cd /
  run --separate-stderr python3 "$D/repo/tools/lint-waiters.py"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -z "$stderr" ]
}

@test "usage errors exit 2: a missing path, an unknown option" {
  run python3 "$LINT" "$D/does-not-exist"
  [ "$status" -eq 2 ]
  run python3 "$LINT" --bogus
  [ "$status" -eq 2 ]
  run python3 "$LINT" "$FIX/clean-pid.sh" "$D/does-not-exist"
  [ "$status" -eq 2 ]
}
