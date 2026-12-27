#!/usr/bin/env bats
# push-gate/record.sh: local run records, and the push gate that asks for them. Sandbox
# repositories and a local bare remote, a made-up HOME, no network. The gitleaks stub is the
# one of tests/push-gate.bats, read out of that file.

TERM_FAKE=zorblaxcorp   # stands in for a private denylist term
Z=$(printf '0%.0s' {1..40})   # git's all-zero sha, built here: no long hex in the file

sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# digest WORD...: the sha256 of the words, each followed by a NUL.
digest() { printf '%s\0' "$@" > "$BATS_TEST_TMPDIR/words"; sha "$BATS_TEST_TMPDIR/words"; }

# none GREP-ARGS...: fail if grep matches (bats ignores a negated command mid-test).
none() {
  if grep "$@" >/dev/null; then
    echo "unexpected match: grep $*" >&2
    return 1
  fi
}

# user_setting KEY: VALUE...: set keys in ~/.claude/crewkit.md, keeping the others.
user_setting() {
  local f="$HOME/.claude/crewkit.md" kv keys=()
  for kv in "$@"; do keys+=("${kv%%:*}"); done
  {
    echo ---
    [[ -f $f ]] && awk -v drop=" ${keys[*]} " 'NR > 1 && $0 != "---" { k = $0; sub(/:.*/, "", k); if (index(drop, " " k " ") == 0) print }' "$f"
    printf '%s\n' "$@"
    echo ---
  } > "$f.new" && mv "$f.new" "$f"
}

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  umask 022
  export HOME="$BATS_TEST_TMPDIR/home" GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
  export GIT_ALLOW_PROTOCOL=file
  unset PUSH_GATE_LOCAL CREWKIT_RECORD_OUT CREWKIT_RECORD_PART
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"
  mkdir -p "$HOME/.claude" "$HOME/.config/crewkit" "$HOME/code" "$TMPDIR"
  TREE="$BATS_TEST_TMPDIR/tree"
  mkdir -p "$TREE"
  ln -s "$REPO/push-gate" "$TREE/push-gate"
  ln -s "$REPO/lib" "$TREE/lib"
  GATE="$TREE/push-gate/push-gate.sh"
  GD="$HOME/.local/share/crewkit/gate"
  RD="$HOME/.local/state/crewkit/gate-records"
  RULES="$HOME/.config/crewkit/push-gate-records"

  REAL_GREP=$(command -v grep) REAL_PYTHON=$(command -v python3) REAL_GIT=$(command -v git)
  export REAL_GREP REAL_PYTHON REAL_GIT
  GL="$BATS_TEST_TMPDIR/gl/gitleaks"
  mkdir -p "${GL%/*}"
  sed -n "/^  cat > \"\$GL\" <<'EOF'\$/,/^EOF\$/p" "$REPO/tests/push-gate.bats" | sed '1d;$d' > "$GL"
  sed -n "/^  cat > \"\$GL.py\" <<'EOF'\$/,/^EOF\$/p" "$REPO/tests/push-gate.bats" | sed '1d;$d' > "$GL.py"
  [ -s "$GL" ] && [ -s "$GL.py" ]
  chmod +x "$GL"
  sha "$GL" > "$GL.sha256"
  sha "$GL" > "$TREE/gitleaks.sha256"

  printf '%s\n' "$TERM_FAKE" > "$HOME/.config/crewkit/denylist.txt"
  user_setting "push_gate.gitleaks: $GL" "push_gate.root: ~/code"
  TOKEN_FAKE="ghp_$(printf 'q7Rk2Lm9Xw4Tz8Bn3Vc6Hj1Pd5Fs0Ga7Ye2U')"   # built at runtime
}

# sandbox: a fresh repo W cloned from bare R, with one commit; the test is left in W.
sandbox() {
  SB=$(mktemp -d "$BATS_TEST_TMPDIR/sbXXXXXX")
  R="$SB/origin.git" W="$SB/work"
  git init -q --bare -b main "$R"
  git clone -q "$R" "$W" 2>/dev/null
  cd "$W"
  URL=$R
  echo base > a.txt
  git add . && git commit -qm init
}
commit() { printf '%s\n' "$2" > "$1"; git add "$1"; git commit -qm "${3:-change}"; }
tree() { git rev-parse 'HEAD^{tree}'; }
rec() { run "$GATE" record full "$@"; }
rules() { printf '%s\n' "$@" > "$RULES"; }
line() { echo "refs/heads/main $(git rev-parse "${1:-HEAD}") refs/heads/main $Z"; }
gate() { run env PUSH_GATE_LOCAL=1 bash -c 'printf "%s\n" "$1" | "$2" hook origin "$3"' _ "$1" "$GATE" "$URL"; }
check() { run "$GATE" record-check "$URL" "${1:-refs/heads/main}" "${2:-$(git rev-parse HEAD)}"; }
no_record() { [ -z "$(ls -A "$RD" 2>/dev/null)" ]; }
no_private() { [ -z "$(ls -A "$TMPDIR")" ]; }
perms() { local p; p=$(ls -ld "$1"); echo "${p:0:10}"; }
# wait_for FILE: until it exists, at most 60 s.
wait_for() { local i; for ((i = 0; i < 600; i++)); do [ -e "$1" ] && return 0; sleep 0.1; done; echo "no $1" >&2; return 1; }
gone() { local i; for ((i = 0; i < 100; i++)); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.1; done; echo "still running: $1" >&2; return 1; }
# put FILE LINE...: a record as it would be written by hand, the end line counted.
put() { local f=$1; shift; mkdir -p "${f%/*}"; printf '%s\n' "$@" "end $(($# + 1))" > "$f"; }
# good: the lines, but for the end line, of a valid record of HEAD's tree, in the array G.
good() { G=('crewkit-record 1' "tree $(tree)" 'kind full' "os $(uname -s)" "command $(digest true)" "commit $(git rev-parse HEAD)" 'ran command ok'); }

# --- this file's own sandbox -------------------------------------------------------------------

@test "sandbox: two in one test get folders of their own, even when RANDOM repeats" {
  local first
  RANDOM=1; sandbox; first=$W
  RANDOM=1; sandbox
  [ "$W" != "$first" ]
  [ -d "$first/.git" ]; [ -d "$W/.git" ]
}

# --- record: what it refuses -------------------------------------------------------------------

@test "record: a staged, an unstaged and an untracked file each refuse" {
  sandbox; echo new > b.txt; git add b.txt
  rec -- true
  [ "$status" -eq 1 ]; [[ $output == *"record: there are staged, unstaged or untracked files"* ]]
  git commit -qm b; echo more >> a.txt
  rec -- true
  [ "$status" -eq 1 ]; [[ $output == *"untracked files"* ]]
  git checkout -q a.txt; echo new > c.txt
  rec -- true
  [ "$status" -eq 1 ]; [[ $output == *"untracked files"* ]]
  no_record
}

@test "record: a setting that hides untracked files changes nothing" {
  sandbox; git config status.showUntrackedFiles no; echo new > c.txt
  rec -- true
  [ "$status" -eq 1 ]; [[ $output == *"untracked files"* ]]
  no_record
}

@test "record: outside a work tree and with no commit it refuses" {
  cd "$BATS_TEST_TMPDIR"; rec -- true
  [ "$status" -eq 1 ]; [[ $output == *"record: not inside a work tree"* ]]
  sandbox; cd "$R"; rec -- true   # a bare repository
  [ "$status" -eq 1 ]; [[ $output == *"record: not inside a work tree"* ]]
  cd "$BATS_TEST_TMPDIR"
  git init -q e; cd e; rec -- true
  [ "$status" -eq 1 ]; [[ $output == *"record: this repository has no commit"* ]]
  no_record
}

@test "record: anything else on the line is usage (64)" {
  sandbox
  local a
  for a in '' 'touched -- true' 'full' 'full --' 'full true' 'full extra -- true' \
    'full --part -- true' 'full --part 1/2' 'full --part 0/2 -- true' 'full --part 3/2 -- true' \
    'full --part 1/17 -- true' 'full --part 01/2 -- true' 'full --part 1/02 -- true' 'full --part 1 -- true'; do
    # shellcheck disable=SC2086
    run "$GATE" record $a
    [ "$status" -eq 64 ] || { echo "$a: $status $output"; return 1; }
  done
  run "$GATE" record-status extra; [ "$status" -eq 64 ]
  run "$GATE" record-check "$URL" refs/heads/main; [ "$status" -eq 64 ]
  run "$GATE" record-check "$URL" refs/heads/main HEAD; [ "$status" -eq 64 ]
  no_record
  rec --part 16/16 -- true; [ "$status" -eq 0 ]
}

# --- record: the clone and the run -------------------------------------------------------------

@test "record: a pass writes exactly the format, 0600 in a 0700 folder, and says one line" {
  sandbox
  rec -- true
  [ "$status" -eq 0 ]
  [ "$output" = "record: full record for tree $(tree | cut -c1-12)" ]
  good; put "$BATS_TEST_TMPDIR/want" "${G[@]}"
  cmp "$BATS_TEST_TMPDIR/want" "$RD/$(tree).full"
  [ "$(perms "$RD")" = "drwx------" ]
  [ "$(perms "$RD/$(tree).full")" = "-rw-------" ]
  [ "$(ls -A "$RD")" = "$(tree).full" ]
  no_private
}

@test "record: the report's ran and left lines are kept, ran lines first" {
  sandbox
  rec -- sh -c 'printf "left docs not built\nran unit ok 12\nran a/b@1:+,-._ ok\n" > "$CREWKIT_RECORD_OUT"'
  [ "$status" -eq 0 ]
  local f="$RD/$(tree).full"
  [ "$(sed -n 7p "$f")" = "ran unit ok 12" ]
  [ "$(sed -n 8p "$f")" = "ran a/b@1:+,-._ ok" ]
  [ "$(sed -n 9p "$f")" = "left docs not built" ]
  [ "$(sed -n 10p "$f")" = "end 10" ]
}

@test "record: an empty report is 'ran command ok'; 200 characters and 500 lines are accepted" {
  sandbox
  rec -- sh -c ': > "$CREWKIT_RECORD_OUT"'
  [ "$status" -eq 0 ]; [ "$(sed -n 7p "$RD/$(tree).full")" = "ran command ok" ]
  rec -- sh -c 'printf "ran %0200d\n" 0 > "$CREWKIT_RECORD_OUT"'
  [ "$status" -eq 0 ]
  rec -- sh -c 'i=0; while [ $i -lt 500 ]; do echo "ran x"; i=$((i+1)); done > "$CREWKIT_RECORD_OUT"'
  [ "$status" -eq 0 ]; [ "$(grep -c '^ran x$' "$RD/$(tree).full")" -eq 500 ]
}

@test "record: each bad report writes nothing and says which" {
  sandbox
  local body want
  while IFS='|' read -r body want; do
    rec -- sh -c 'printf "%b" "$1" > "$CREWKIT_RECORD_OUT"' _ "$body"
    [ "$status" -eq 1 ] && [[ $output == *"record: "*"$want"* ]] || { echo "$body: $status $output"; return 1; }
    no_record
  done <<'EOF'
bogus x\n|line 1 of the report
ran ok\nran \n|line 2 of the report
ran ok\n\n|line 2 of the report
ran a;b\n|line 1 of the report
ran a\tb\n|line 1 of the report
ran /etc/x\n|line 1 of the report
ran ok\nleft see /tmp\n|line 2 of the report
ran a\0000b\n|NUL byte
left only\n|no ran line
EOF
  rec -- sh -c 'printf "ran %0201d\n" 0 > "$CREWKIT_RECORD_OUT"'
  [ "$status" -eq 1 ]; [[ $output == *"line 1 of the report"* ]]
  rec -- sh -c 'i=0; while [ $i -lt 501 ]; do echo "ran x"; i=$((i+1)); done > "$CREWKIT_RECORD_OUT"'
  [ "$status" -eq 1 ]; [[ $output == *"more than 500 lines"* ]]
  rec -- sh -c 'mkdir "$CREWKIT_RECORD_OUT"'
  [ "$status" -eq 1 ]; [[ $output == *"not a plain file"* ]]
  rec -- sh -c 'echo "ran x" > r; mv r ../r; ln -s r "$CREWKIT_RECORD_OUT"'
  [ "$status" -eq 1 ]; [[ $output == *"not a plain file"* ]]
  no_record; no_private
}

@test "record: an ignored file of the checkout is not in the clone" {
  sandbox; commit .gitignore built
  echo stale > built
  rec -- test -e built
  [ "$status" -eq 1 ]; [[ $output == *"the command failed (exit 1)"* ]]
  no_record
  rec -- test ! -e built
  [ "$status" -eq 0 ]
}

@test "record: a clone that is not a clean copy of HEAD is refused" {
  sandbox
  printf 'a.txt filter=grow\n' > .gitattributes; git add .gitattributes; git commit -qm attr
  git config --global filter.grow.smudge 'cat; echo more'
  git config --global filter.grow.clean cat
  rec -- true
  [ "$status" -eq 1 ]; [[ $output == *"record: the private clone is not a clean copy of HEAD"* ]]
  no_record; no_private
}

@test "record: a command that edits, adds, commits, or changes the index or HEAD writes nothing" {
  sandbox
  local c
  for c in 'echo x >> a.txt' 'echo x > new.txt' 'git commit -q --allow-empty -m x' 'git checkout -q -b other' \
    'git update-index --assume-unchanged a.txt' 'git rm -q --cached a.txt' \
    'git update-index --assume-unchanged a.txt; echo x >> a.txt' 'mv .git ../gone'; do
    rec -- sh -c "$c"
    [ "$status" -eq 1 ] && [[ $output == *"record: the run changed the clone"* ]] || { echo "$c: $status $output"; return 1; }
    no_record
  done
  rec -- sh -c 'echo x >> a.txt; git checkout -q a.txt'
  [ "$status" -eq 0 ]
}

@test "record: a change the clone's index does not show is still seen" {
  sandbox
  # same size, the old mtime put back, the index made newer than the file: the run's own index
  # calls the file unchanged
  rec -- sh -c 'git config core.checkStat minimal; git config core.trustctime false; sleep 1.1; touch .git/index; touch -r a.txt ../stamp; echo bass > a.txt; touch -r ../stamp a.txt; [ -z "$(git status --porcelain)" ]'
  [ "$status" -eq 1 ]; [[ $output == *"the run changed the clone"* ]]
  no_record
}

@test "record: the environment the command sees" {
  sandbox
  git push -q origin main
  git branch -q local-only
  git update-ref refs/remotes/origin/elsewhere HEAD
  git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  local o="$BATS_TEST_TMPDIR/seen"; mkdir "$o"
  : > "$BATS_TEST_TMPDIR/envfile"
  export BASH_ENV="$BATS_TEST_TMPDIR/envfile" ENV="$BATS_TEST_TMPDIR/envfile" CREWKIT_RECORD_PART=9/9
  export GIT_DIR="$W/.git" GIT_WORK_TREE="$W"
  run bash -c 'echo fed | "$1" record full -- sh -c "
      env > \$1/env; pwd -P > \$1/pwd; cat > \$1/stdin
      git symbolic-ref -q HEAD > \$1/head
      git for-each-ref --format=\"%(refname) %(objectname) %(symref)\" refs/remotes/origin > \$1/refs
      git config remote.origin.pushurl > \$1/pushurl
      git push -q origin HEAD:refs/heads/from-run 2> \$1/push && echo pushed > \$1/pushed
      true" _ "$2"' _ "$GATE" "$o"
  unset GIT_DIR GIT_WORK_TREE
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  none -E '^(GIT_DIR|GIT_WORK_TREE|BASH_ENV|ENV|CREWKIT_RECORD_PART)=' "$o/env"
  grep -q '^CREWKIT_RECORD_OUT=' "$o/env"
  local out clone
  out=$(sed -n 's/^CREWKIT_RECORD_OUT=//p' "$o/env"); clone=$(cat "$o/pwd")
  [[ $out != "$clone"/* && $clone != "$W"* && $clone == "$(cd "$TMPDIR" && pwd -P)"/* ]]
  [ ! -s "$o/stdin" ]
  [ ! -s "$o/head" ]
  git for-each-ref --format='%(refname) %(objectname) %(symref)' refs/remotes/origin > "$o/want"
  cmp "$o/want" "$o/refs"
  [ -s "$o/pushurl" ]
  [ ! -e "$o/pushed" ]
  [ -z "$(git ls-remote "$R" from-run)" ]
  rec --part 2/3 -- sh -c 'echo "$CREWKIT_RECORD_PART" > "$1/part"' _ "$o"
  [ "$status" -eq 0 ]; [ "$(cat "$o/part")" = "2/3" ]
}

@test "record: works from a linked worktree and a subfolder" {
  sandbox
  git worktree add -q -b side "$SB/side"; cd "$SB/side"
  commit s.txt side
  mkdir sub; cd sub
  rec -- test -e s.txt
  [ "$status" -eq 0 ]; [ -f "$RD/$(tree).full" ]
}

@test "record: a failing command writes nothing and leaves an older record" {
  sandbox; rec -- true; [ "$status" -eq 0 ]
  cp "$RD/$(tree).full" "$SB/old"
  rec -- false
  [ "$status" -eq 1 ]; [[ $output == *"record: the command failed (exit 1); no record written"* ]]
  cmp "$SB/old" "$RD/$(tree).full"
  no_private
}

@test "record: push_gate.records moves the folder; a relative one is refused" {
  sandbox
  user_setting "push_gate.records: ~/elsewhere"
  rec -- true
  [ "$status" -eq 0 ]; [ -f "$HOME/elsewhere/$(tree).full" ]; [ ! -e "$RD" ]
  user_setting "push_gate.records: inside"
  rec -- true
  [ "$status" -eq 1 ]; [ ! -e inside ]
}

# stopped SIGNAL SCRIPT: run SCRIPT (sh; $1 is the folder P, it writes P/ready) under record,
# send SIGNAL to record once ready, and expect no record, no private folder.
stopped() {
  P="$BATS_TEST_TMPDIR/pids$RANDOM"; mkdir "$P"
  "$GATE" record full -- sh -c "$2" _ "$P" > "$P/out" 2>&1 3>&- &
  local rp=$! rc=0
  wait_for "$P/ready"
  kill -"$1" "$rp"
  wait "$rp" || rc=$?
  [ "$rc" -eq 1 ] || { echo "exit $rc: $(cat "$P/out")"; return 1; }
  grep -q 'record: stopped by a signal; no record written' "$P/out"
  no_record; no_private
}

@test "record: TERM midway stops the command and its children, and writes nothing" {
  sandbox
  stopped TERM 'sleep 30 & echo $! > "$1/sleep"; echo $$ > "$1/sh"; : > "$1/ready"; wait'
  gone "$(cat "$P/sh")"; gone "$(cat "$P/sleep")"
}

@test "record: HUP writes nothing even when the command then exits 0" {
  sandbox
  stopped HUP 'trap "exit 0" TERM; sleep 30 & echo $! > "$1/sleep"; : > "$1/ready"; wait'
  gone "$(cat "$P/sleep")"
}

@test "record: a command that ignores TERM is killed" {
  sandbox
  stopped TERM 'trap "" TERM; echo $$ > "$1/sh"; : > "$1/ready"; i=0; while [ $i -lt 20 ]; do sleep 1; i=$((i+1)); done; : > "$1/finished"'
  [ ! -e "$P/finished" ]
  gone "$(cat "$P/sh")"
}

@test "record: what the command left running is stopped before the clone is checked" {
  sandbox
  local P="$BATS_TEST_TMPDIR/pids"; mkdir "$P"
  rec -- sh -c 'sleep 30 > /dev/null 2>&1 & echo $! > "$1/sleep"' _ "$P"
  [ "$status" -eq 0 ]
  gone "$(cat "$P/sleep")"
}

# --- parts ---------------------------------------------------------------------------------------

# The same words for every part; what it reports names the part.
PART_CMD=(sh -c 'printf "left not %s\nran part %s\n" "$CREWKIT_RECORD_PART" "$CREWKIT_RECORD_PART" > "$CREWKIT_RECORD_OUT"')
part() { run "$GATE" record full --part "$1" -- "${PART_CMD[@]}"; }
part_file() { echo "$RD/$(tree).full.part-$1-of-$2.$(digest "${PART_CMD[@]}" | cut -c1-16)"; }
joined() { echo "$RD/$(tree).full"; }

@test "parts: any order gives the same joined record, the lines in the order of the parts" {
  sandbox
  local t; t=$(tree | cut -c1-12)
  part 3/3; [ "$status" -eq 0 ]; [ "$output" = "record: part 3/3 for tree $t; still missing: 1 2" ]
  part 1/3; [ "$output" = "record: part 1/3 for tree $t; still missing: 2" ]
  [ ! -e "$(joined)" ]
  part 2/3; [ "$output" = "record: full record for tree $t: all 3 parts" ]
  put "$BATS_TEST_TMPDIR/want" 'crewkit-record 1' "tree $(tree)" 'kind full' "os $(uname -s)" \
    "command $(digest "${PART_CMD[@]}")" "commit $(git rev-parse HEAD)" 'parts 3' 'ran part 1/3' 'left not 1/3' 'ran part 2/3' 'left not 2/3' 'ran part 3/3' 'left not 3/3'
  cmp "$BATS_TEST_TMPDIR/want" "$(joined)"
  put "$BATS_TEST_TMPDIR/want" 'crewkit-record 1' "tree $(tree)" 'kind full' "os $(uname -s)" \
    "command $(digest "${PART_CMD[@]}")" "commit $(git rev-parse HEAD)" 'part 1/3' 'ran part 1/3' 'left not 1/3'
  cmp "$BATS_TEST_TMPDIR/want" "$(part_file 1 3)"
  [ "$(perms "$(part_file 1 3)")" = "-rw-------" ]
  cp "$(joined)" "$BATS_TEST_TMPDIR/first"
  mv "$RD" "$RD.first"
  part 1/3; part 2/3; part 3/3
  cmp "$BATS_TEST_TMPDIR/first" "$(joined)"
  check; rules '. . full'; check; [ "$status" -eq 0 ]
}

@test "parts: record-status names what is there and what is missing" {
  sandbox
  run "$GATE" record-status
  [ "$status" -eq 1 ]; [ "$output" = "full no" ]
  part 1/4; part 3/4
  run "$GATE" record-status
  [ "$status" -eq 1 ]
  [ "$output" = "full no
part records of 4: have 1 3, missing 2 4 (command $(digest "${PART_CMD[@]}" | cut -c1-12))" ]
  rec --part 1/2 -- true
  run "$GATE" record-status
  [ "$(grep -c '^part records of' <<<"$output")" -eq 2 ]
  part 2/4; part 4/4
  run "$GATE" record-status
  [ "$status" -eq 0 ]; [ "$output" = "full yes (command $(digest "${PART_CMD[@]}"))" ]
}

@test "parts: the same part twice joins nothing; a failed part keeps the older part record" {
  sandbox
  part 1/2; part 1/2
  [ "$status" -eq 0 ]; [[ $output == *"still missing: 2" ]]
  [ ! -e "$(joined)" ]
  rec --part 1/2 -- false
  run "$GATE" record full --part 2/2 -- "${PART_CMD[@]}"
  [[ $output == "record: full record"* ]]
}

@test "parts: another tree, N or command never joins" {
  sandbox
  part 1/2
  local f; f=$(part_file 1 2)
  commit b.txt b
  part 2/2; [[ $output == *"still missing: 1" ]]
  # the first tree's part under this tree's name: the tree line inside decides
  cp "$f" "$(part_file 1 2)"
  part 2/2; [[ $output == *"still missing: 1" ]]
  part 1/3
  cp "$(part_file 1 3)" "$(part_file 1 2)"
  part 2/2; [[ $output == *"still missing: 1" ]]
  rec --part 1/2 -- true
  part 2/2; [[ $output == *"still missing: 1" ]]
  # the file name holds 16 digits of the command; the line inside holds all of it
  part 1/2; [ -e "$(joined)" ]
  mv "$(joined)" "$SB/j"
  local c d; c=$(digest "${PART_CMD[@]}"); d=${c%?}0; [[ $d != "$c" ]] || d=${c%?}1
  sed "s/^command .*/command $d/" "$(part_file 1 2)" > "$SB/p" && cp "$SB/p" "$(part_file 1 2)"
  part 2/2; [[ $output == *"still missing: 1" ]]
  [ ! -e "$(joined)" ]
}

@test "parts: a part of another system does not join" {
  sandbox
  mkdir "$SB/other"; printf '#!/bin/sh\necho Other\n' > "$SB/other/uname"; chmod +x "$SB/other/uname"
  PATH="$SB/other:$PATH" part 1/2
  [ "$status" -eq 0 ]; grep -qx 'os Other' "$(part_file 1 2)"
  part 2/2; [[ $output == *"still missing: 1" ]]
  [ ! -e "$(joined)" ]
}

@test "parts: a damaged part does not join" {
  sandbox
  part 1/2
  sed '$d' "$(part_file 1 2)" > "$SB/p" && cp "$SB/p" "$(part_file 1 2)"
  part 2/2; [[ $output == *"still missing: 1" ]]
  [ ! -e "$(joined)" ]
  part 1/2; [[ $output == "record: full record"* ]]
}

# planned K/N: a part whose report names the plan that $SB/plan holds; the command is the same for each.
PLAN_CMD=(sh -c '{ [ ! -s "$0" ] || echo "plan $(cat "$0") $CREWKIT_RECORD_PART"; echo "ran part $CREWKIT_RECORD_PART"; } > "$CREWKIT_RECORD_OUT"')
planned() { run "$GATE" record full --part "$1" -- "${PLAN_CMD[@]}" "$SB/plan"; }

@test "parts: only parts of one plan join, and the last line says so" {
  sandbox
  local t a b; t=$(tree | cut -c1-12) a=$(digest a) b=$(digest b)
  echo "$a" > "$SB/plan"
  planned 1/3; planned 2/3; [ "$output" = "record: part 2/3 for tree $t; still missing: 3" ]
  echo "$b" > "$SB/plan"
  planned 3/3; [ "$status" -eq 0 ]
  [ "$output" = "record: part 3/3 for tree $t; still missing: 1 2; made by another plan: 1 2" ]
  [ ! -e "$(joined)" ]
  run "$GATE" record-status
  [ "$status" -eq 1 ]
  [ "${lines[1]}" = "part records of 3: have 1 2 3, missing none, of different plans (command $(digest "${PLAN_CMD[@]}" "$SB/plan" | cut -c1-12))" ]
  : > "$SB/plan"   # a part that names no plan is not of plan a either
  planned 3/3; [[ $output == *"; made by another plan: 1 2" ]]
  [ ! -e "$(joined)" ]
  echo "$a" > "$SB/plan"
  planned 3/3; [ "$output" = "record: full record for tree $t: all 3 parts, one plan ${a:0:12}" ]
  put "$BATS_TEST_TMPDIR/want" 'crewkit-record 1' "tree $(tree)" 'kind full' "os $(uname -s)" \
    "command $(digest "${PLAN_CMD[@]}" "$SB/plan")" "commit $(git rev-parse HEAD)" 'parts 3' "plan $a" 'ran part 1/3' 'ran part 2/3' 'ran part 3/3'
  cmp "$BATS_TEST_TMPDIR/want" "$(joined)"
  rules '. . full'; check; [ "$status" -eq 0 ]
}

@test "record: a report's plan line comes first, once, and is exact" {
  sandbox
  local a body; a=$(digest a)
  rec -- sh -c 'printf "plan %s 1/1\nran x\n" "$1" > "$CREWKIT_RECORD_OUT"' _ "$a"
  [ "$status" -eq 0 ]
  [ "$(sed -n 7,9p "$(joined)")" = "plan $a"$'\n'"ran x"$'\n'"end 9" ]
  mv "$RD" "$RD.first"
  for body in "ran x\nplan $a 1/1\n" "plan $a 1/1\nplan $a 1/1\nran x\n" "plan ${a%?} 1/1\nran x\n" "plan ${a}0 1/1\nran x\n" \
    "plan $(tr a-f A-F <<<"$a") 1/1\nran x\n" "plan \nran x\n" "plan $a 1/1\n" "plan $a\nran x\n" "plan $a 0/1\nran x\n" \
    "plan $a 1/1 x\nran x\n"; do
    rec -- sh -c 'printf "%b" "$1" > "$CREWKIT_RECORD_OUT"' _ "$body"
    [ "$status" -eq 1 ] || { echo "$body: $output"; return 1; }
    no_record
  done
}

@test "reader: a plan line is taken only whole and in its place" {
  sandbox; rules '. . full'
  local f p bad; f=$(joined) p="plan $(digest p)"
  good; put "$f" "${G[@]:0:6}" "$p" "${G[6]}"; check; [ "$status" -eq 0 ]
  good; put "$f" "${G[@]:0:6}" 'parts 2' "$p" "${G[6]}"; check; [ "$status" -eq 0 ]
  good; put "$f" "${G[@]:0:6}" "$p" 'parts 2' "${G[6]}"; check; [ "$status" -eq 1 ]
  for bad in "${p%?}" "${p}0" "$p x" "plan"; do
    good; put "$f" "${G[@]:0:6}" "$bad" "${G[6]}"; check
    [ "$status" -eq 1 ] || { echo "taken: $bad"; return 1; }
  done
  good; put "$f" "${G[@]:0:6}" "$p" "$p" "${G[6]}"; check; [ "$status" -eq 1 ]
  good; put "$f" "${G[@]}" "$p"; check; [ "$status" -eq 1 ]
}

@test "record: it names the commit it ran on; parts of two commits with one tree join under the last" {
  sandbox
  local first; first=$(git rev-parse HEAD)
  rec -- true
  [ "$(sed -n 6p "$(joined)")" = "commit $first" ]
  part 1/2
  git commit -q --amend -m "the same files, another message"
  [ "$(git rev-parse HEAD)" != "$first" ]
  mv "$(joined)" "$SB/j"
  part 2/2; [[ $output == "record: full record"* ]]
  [ "$(sed -n 6p "$(joined)")" = "commit $(git rev-parse HEAD)" ]
}

@test "reader: a commit line is there and has the shape of one" {
  sandbox; rules '. . full'
  local f bad; f=$(joined)
  good; put "$f" "${G[@]}"; check; [ "$status" -eq 0 ]
  good; put "$f" "${G[@]:0:5}" "${G[6]}"; check; [ "$status" -eq 1 ]
  for bad in "commit" "commit abc" "commit $(tr a-f A-F <<<"${G[5]#commit }")x" "${G[5]}0" "${G[5]} x"; do
    good; put "$f" "${G[@]:0:5}" "$bad" "${G[6]}"; check
    [ "$status" -eq 1 ] || { echo "taken: $bad"; return 1; }
  done
}

@test "record: nothing the command does to its clone reaches the source's files" {
  sandbox
  local before; before=$(find .git/objects -type f -exec ls -l {} + | sort)
  [ -n "$before" ]
  # the private folder is on the same file system, where git would link the files instead of copying them
  rec -- sh -c 'find .git/objects -type f -exec chmod u+w {} + && for f in $(find .git/objects -type f); do echo x >> "$f"; done; true'
  [ "$(find .git/objects -type f -exec ls -l {} + | sort)" = "$before" ]
  git fsck --full
  rec -- true
  [ "$status" -eq 0 ]
  [ "$(find .git/objects -type f -exec ls -l {} + | sort)" = "$before" ]
}

@test "record: a report of another part than the one asked for is refused" {
  sandbox
  local a; a=$(digest a)
  rec -- sh -c 'printf "plan %s 2/3\nran x\n" "$1" > "$CREWKIT_RECORD_OUT"' _ "$a"
  [ "$status" -eq 1 ]
  [ "$output" = "record: the command ran part 2/3, not the whole; no record written" ]
  rec --part 1/3 -- sh -c 'printf "plan %s 2/3\nran x\n" "$1" > "$CREWKIT_RECORD_OUT"' _ "$a"
  [ "$status" -eq 1 ]
  [ "$output" = "record: the command ran part 2/3, not part 1/3; no record written" ]
  rec --part 1/3 -- sh -c 'printf "plan %s 1/1\nran x\n" "$1" > "$CREWKIT_RECORD_OUT"' _ "$a"
  [ "$status" -eq 1 ]
  no_record
}

# late_stop ARG...: record with ARGs, where the first uname after the command sends the recorder a TERM.
late_stop() {
  mkdir -p "$SB/bin"
  printf '#!/bin/sh\nkill -TERM "$(cat "%s")"\nexec "%s" "$@"\n' "$SB/pid" "$(command -v uname)" > "$SB/bin/uname"
  chmod +x "$SB/bin/uname"
  run env PATH="$SB/bin:$PATH" bash -c 'echo $$ > "$1"; shift; exec "$@"' _ "$SB/pid" "$GATE" record full "$@"
}

@test "record: a stop after the command has ended writes nothing" {
  sandbox
  late_stop -- true
  [ "$status" -eq 1 ]; [ "$output" = "record: stopped by a signal; no record written" ]
  no_record; no_private
  late_stop --part 1/2 -- true
  [ "$status" -eq 1 ]
  no_record; no_private
}

@test "parts: what keeps the last part from joining leaves that part, and says so" {
  sandbox
  local real; real=$(command -v chmod)
  part 1/2
  # the second chmod of a record is the joined one's: the stop comes there
  mkdir -p "$SB/bin"
  printf '#!/bin/sh\nif [ "$1" = 600 ]; then echo x >> "%s"; [ "$(wc -l < "%s")" -ne 2 ] || kill -TERM "$(cat "%s")"; fi\nexec "%s" "$@"\n' \
    "$SB/n" "$SB/n" "$SB/pid" "$real" > "$SB/bin/chmod"
  "$real" +x "$SB/bin/chmod"
  run env PATH="$SB/bin:$PATH" bash -c 'echo $$ > "$1"; shift; exec "$@"' _ "$SB/pid" "$GATE" record full --part 2/2 -- "${PART_CMD[@]}"
  [ "$status" -eq 1 ]
  [ "$output" = "record: stopped by a signal; part 2/2 is recorded, the parts are not joined" ]
  [ ! -e "$(joined)" ]; [ -f "$(part_file 2 2)" ]
  mkdir "$(joined)"   # no record can be put there
  part 2/2
  [ "$status" -eq 1 ]
  [ "$output" = "record: the record can't be written; part 2/2 is recorded, the parts are not joined" ]
  [ -f "$(part_file 2 2)" ]
  rmdir "$(joined)"
  part 2/2; [ "$status" -eq 0 ]; [ -f "$(joined)" ]
}

@test "record: a relative TMPDIR reaches the command as a whole path" {
  sandbox
  mkdir -p "$SB/t"
  run env TMPDIR=../t "$GATE" record full -- sh -c 'case $TMPDIR in /*) mktemp ;; *) echo "relative: $TMPDIR"; exit 1 ;; esac'
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$SB/t" | grep crewkit-record)" ]
}

@test "record: a shallow checkout whose origin moved on after a fetch can record" {
  sandbox
  git push -q origin main
  git clone -q --depth 1 "file://$R" "$SB/shallow"
  commit b.txt b; git push -q origin main
  cd "$SB/shallow"
  git fetch -q --depth 1 origin
  [ "$(git rev-parse origin/main)" != "$(git rev-parse HEAD)" ]
  rec -- sh -c 'git rev-parse origin/main > "$1"' _ "$SB/seen"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$SB/seen")" = "$(git rev-parse origin/main)" ]
  # a branch here whose name is a folder there
  git -C "$R" branch fix/x main
  git fetch -q --depth 1 origin '+refs/heads/*:refs/remotes/origin/*'
  git branch fix
  rec -- sh -c 'git rev-parse origin/fix/x > "$1"' _ "$SB/seen"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$SB/seen")" = "$(git rev-parse origin/fix/x)" ]
}

@test "rules: a byte that is no character does not take a ref or a URL out of a rule" {
  local utf; utf=$(locale -a | grep -iE '^(C|en_US)\.utf-?8$' | head -1)
  [ -n "$utf" ] || skip "no UTF-8 locale here"
  sandbox
  rules '. ^refs/heads/[^/]+$ full'
  run env LC_ALL="$utf" "$GATE" record-check "$URL" $'refs/heads/caf\xe9' "$(git rev-parse HEAD)"
  [ "$status" -eq 1 ]
  rules '^/.*$ . full'
  run env LC_ALL="$utf" "$GATE" record-check $'/srv/caf\xe9.git' refs/heads/main "$(git rev-parse HEAD)"
  [ "$status" -eq 1 ]
}

@test "rules: a pattern is checked byte by byte, as it is matched" {
  local utf p rc=0; utf=$(locale -a | grep -iE '^(C|en_US)\.utf-?8$' | head -1)
  [ -n "$utf" ] || skip "no UTF-8 locale here"
  p=$'x[\xc3\xa9-\xc3\xa8]'   # as characters a range that ends before it starts, as bytes a good one
  LC_ALL="$utf" "$REAL_GREP" -Eq -e "$p" </dev/null 2>/dev/null || rc=$?
  [ "$rc" -eq 2 ] || skip "this grep takes the range in $utf"
  sandbox
  rules "$p . full" ". $p full"
  run env LC_ALL="$utf" "$GATE" record-check "$URL" refs/heads/main "$(git rev-parse HEAD)"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "parts: two parts ending at once give the joined record" {
  sandbox
  local P="$BATS_TEST_TMPDIR/two" i a b
  for i in 1 2 3; do
    mkdir "$P"
    local cmd=(sh -c ': > "$1/ready-${CREWKIT_RECORD_PART%/*}"; n=0; while [ ! -e "$1/go" ] && [ $n -lt 600 ]; do sleep 0.1; n=$((n+1)); done' _ "$P")
    "$GATE" record full --part 1/2 -- "${cmd[@]}" > "$P/o1" 2>&1 3>&- & a=$!
    "$GATE" record full --part 2/2 -- "${cmd[@]}" > "$P/o2" 2>&1 3>&- & b=$!
    wait_for "$P/ready-1"; wait_for "$P/ready-2"; : > "$P/go"
    wait "$a"; wait "$b"
    check; rules '. . full'; check
    [ "$status" -eq 0 ] || { cat "$P"/o?; return 1; }
    mv "$RD" "$SB/rd$i"; mv "$P" "$SB/p$i"
  done
}

# --- the reader ----------------------------------------------------------------------------------

@test "reader: no record refuses, saying the one message; a record passes" {
  sandbox; rules '. . full'
  check
  [ "$status" -eq 1 ]
  [ "$output" = "push-gate: no passing local record for tree $(tree | cut -c1-12): a full local run has to pass first (push-gate.sh record full -- <this repository's check command>)" ]
  good; put "$RD/$(tree).full" "${G[@]}"
  check
  [ "$status" -eq 0 ]; [ -z "$output" ]
}

# refused: the record now at HEAD's name is no record.
refused() { check; [ "$status" -eq 1 ] || { echo "taken as a record: ${1:-}"; cat "$RD/$(tree).full"; return 1; }; }

@test "reader: cut off at each line, or without the last newline, or one line too many" {
  sandbox; rules '. . full'
  good; put "$SB/whole" "${G[@]}"; mkdir -p "$RD"
  local f="$RD/$(tree).full" i n
  cp "$SB/whole" "$f"; check; [ "$status" -eq 0 ]
  n=$(wc -l < "$SB/whole")
  for ((i = 0; i < n; i++)); do head -n "$i" "$SB/whole" > "$f"; refused "cut to $i"; done
  head -c "$(($(wc -c < "$SB/whole") - 1))" "$SB/whole" > "$f"; refused "no newline"
  { cat "$SB/whole"; echo 'ran more'; } > "$f"; refused "a line after end"
  { cat "$SB/whole"; printf 'x'; } > "$f"; refused "text after the last newline"
  { sed '$d' "$SB/whole"; echo 'ran more'; echo "end $n"; } > "$f"; refused "a wrong count"
}

@test "reader: wrong order, unknown version or kind, a wrong line, another tree's" {
  sandbox; rules '. . full'
  good
  local f="$RD/$(tree).full" i bad
  local H=("${G[@]:0:6}")
  put "$f" "${H[@]}" 'ran a' 'left b'; check; [ "$status" -eq 0 ]
  put "$f" "${H[@]}" 'left b' 'ran a'; refused "left first"
  put "$f" "${H[@]}" 'ran a' 'left b' 'ran c'; refused "ran after left"
  put "$f" "${H[@]}" 'parts 2' 'ran a' 'left b' 'ran c'; check; [ "$status" -eq 0 ]
  put "$f" "${H[@]}" 'parts 17' 'ran a'; refused "17 parts"
  put "$f" "${H[@]}" 'parts 2'; refused "no ran line"
  put "$f" "${H[@]}" 'part 1/2' 'ran a'; refused "a part record as the full one"
  put "$f" "${H[@]}"; refused "no body"
  put "$f" "${H[@]}" 'ran /x'; refused "a path"
  put "$f" "${H[@]}" 'ran a' 'note b'; refused "another word"
  put "$f" "${H[@]}" 'ran a;b'; refused "another character"
  for i in 0 1 2 3 4; do
    case $i in
      0) bad='crewkit-record 2' ;;
      1) bad="tree $Z" ;;
      2) bad='kind touched' ;;
      3) bad='os a b' ;;
      4) bad='command abc' ;;
    esac
    local B=("${G[@]}"); B[i]=$bad; put "$f" "${B[@]}"; refused "line $i: $bad"
  done
  put "$f" "${G[0]}" "${G[2]}" "${G[1]}" "${G[@]:3}"; refused "two lines swapped"
}

@test "reader: a link, a folder, a NUL byte, too big" {
  sandbox; rules '. . full'
  good; mkdir -p "$RD"
  local f="$RD/$(tree).full"
  put "$SB/whole" "${G[@]}"
  ln -s "$SB/whole" "$f"; refused "a link"
  mv "$f" "$SB/link"; mkdir "$f"; check; [ "$status" -eq 1 ]
  rmdir "$f"
  sed 's/^ran command ok$/ran commandXok/' "$SB/whole" | tr X '\000' > "$f"; refused "a NUL"
  local big=("${G[@]}") i pad; pad=$(printf '%0199d' 0)
  for ((i = 0; i < 330; i++)); do big+=("ran $pad"); done
  put "$f" "${big[@]}"; [ "$(wc -c < "$f")" -gt 65536 ]; refused "too big"
}

@test "reader: a record someone else owns is none" {
  [ "$(id -u)" -eq 0 ] || skip "needs root to make another user's file"
  sandbox; rules '. . full'
  good; put "$RD/$(tree).full" "${G[@]}"
  chown 65534 "$RD/$(tree).full"
  refused "another owner"
}

@test "writer: a record too big for the reader is not written; a folder in the record's place fails" {
  sandbox
  rec -- sh -c 'p=$(printf "%0199d" 0); i=0; while [ $i -lt 330 ]; do echo "ran $p"; i=$((i+1)); done > "$CREWKIT_RECORD_OUT"'
  [ "$status" -eq 1 ]; [[ $output == *"the record can't be written"* ]]
  no_record
  mkdir -p "$RD/$(tree).full"
  rec -- true
  [ "$status" -eq 1 ]; [[ $output == *"the record can't be written"* ]]
  [ -z "$(ls -A "$RD/$(tree).full")" ]
}

@test "record-check: a delete needs none; a commit that is not there refuses" {
  sandbox; rules '. . full'
  check refs/heads/main "$Z"; [ "$status" -eq 0 ]
  check refs/heads/main "${Z%0}1"; [ "$status" -eq 1 ]; [[ $output == *"isn't in this repository"* ]]
}

# --- the rules file ------------------------------------------------------------------------------

@test "rules: no file and no match ask for nothing" {
  sandbox
  check; [ "$status" -eq 0 ]
  rules '# comment' '' 'nowhere\.example . full' '. ^refs/heads/other$ full'
  check; [ "$status" -eq 0 ]
  gate "$(line)"; [ "$status" -eq 0 ]
}

@test "rules: the first rule whose two parts match decides, both ways" {
  sandbox
  rules '. ^refs/heads/archive/ none' '. . full'
  check refs/heads/archive/x; [ "$status" -eq 0 ]
  check refs/heads/main; [ "$status" -eq 1 ]
  rules '. . full' '. ^refs/heads/archive/ none'
  check refs/heads/archive/x; [ "$status" -eq 1 ]
  printf ' \t origin\\.git$\t^refs/heads/(main|x)$   full \t\n' > "$RULES"
  check refs/heads/main; [ "$status" -eq 1 ]
  check refs/heads/y; [ "$status" -eq 0 ]
}

@test "rules: each bad line refuses every push, naming the line number and never its text" {
  sandbox
  local bad want
  for bad in 'secretword .' 'secretword . full extra' 'secretword . touched' 'secretword( . full' '. secretword( full' \
    $'secretword . full\r' $'# secretword\r'; do
    printf '# first\n%s\n' "$bad" > "$RULES"
    check
    [ "$status" -eq 1 ] && [[ $output == *"line 2"* ]] || { echo "$bad: $status $output"; return 1; }
    none secretword <<<"$output"
    gate "$(line)"
    [ "$status" -eq 1 ] && [[ $output == *"gate error: refusing push"*"line 2"* ]] || { echo "hook $bad: $status $output"; return 1; }
    none secretword <<<"$output"
  done
  printf '. . full\n. . none' > "$RULES"; check; [ "$status" -eq 1 ]; [[ $output == *"no passing local record"* ]]
}

@test "rules: a file that cannot be read, a dangling link or a NUL byte refuses, a delete too" {
  sandbox
  mkdir "$RULES"
  gate "$(line)"; [ "$status" -eq 1 ]; [[ $output == *"it can't be read"* ]]
  gate "(delete) $Z refs/heads/main $(git rev-parse HEAD)"; [ "$status" -eq 1 ]
  rmdir "$RULES"; ln -s "$SB/nowhere" "$RULES"
  gate "$(line)"; [ "$status" -eq 1 ]; [[ $output == *"it can't be read"* ]]
  mv "$RULES" "$SB/link"
  printf '. . no\000ne\n' > "$RULES"
  gate "$(line)"; [ "$status" -eq 1 ]; [[ $output == *"NUL byte"* ]]
}

@test "rules: push_gate.record_rules names the file; a repository's own settings cannot" {
  sandbox
  rules '. . full'
  mkdir .claude
  printf -- '---\npush_gate.record_rules: /dev/null\npush_gate.records: %s\n---\n' "$SB/forged" > .claude/crewkit.md
  cp .claude/crewkit.md .claude/crewkit.local.md
  good; put "$SB/forged/$(tree).full" "${G[@]}"
  gate "$(line)"; [ "$status" -eq 1 ]; [[ $output == *"no passing local record"* ]]
  printf '. . none\n' > "$SB/mine"
  user_setting "push_gate.record_rules: $SB/mine"
  gate "$(line)"; [ "$status" -eq 0 ]
  user_setting "push_gate.record_rules: mine"
  gate "$(line)"; [ "$status" -eq 1 ]
}

@test "rules: a rule can name the command, and then only that command's record counts" {
  sandbox
  rec -- true
  run "$GATE" record-status
  [ "$status" -eq 0 ]; [ "$output" = "full yes (command $(digest true))" ]
  rules ". . full:$(digest true)"
  check; [ "$status" -eq 0 ]
  gate "$(line)"; [ "$status" -eq 0 ]
  rules ". . full:$(digest sh check.sh)"
  local say; say="push-gate: the local record for tree $(tree | cut -c1-12) is from another command than the rule names"
  check; [ "$status" -eq 1 ]; [ "$output" = "$say" ]
  gate "$(line)"; [ "$status" -eq 1 ]
  grep -qxF "$say" <<<"$output"
  grep -q '^push-gate: BLOCKED: ' <<<"$output"
  none 'no passing local record' <<<"$output"
  rules '. . full'
  check; [ "$status" -eq 0 ]
  mv "$RD" "$SB/rd"
  rules ". . full:$(digest true)"
  check; [ "$status" -eq 1 ]; [[ $output == *"no passing local record"* ]]
}

@test "rules: a joined record answers for the command of its parts" {
  sandbox
  part 1/2; part 2/2
  rules ". . full:$(digest "${PART_CMD[@]}")"
  check; [ "$status" -eq 0 ]
  rules ". . full:$(digest true)"
  check; [ "$status" -eq 1 ]; [[ $output == *"from another command than the rule names" ]]
}

@test "rules: a sum that is not 64 lowercase hex makes the line invalid" {
  sandbox
  local d bad; d=$(digest true)
  for bad in full: full:abc "full:${d%?}" "full:${d}0" "full:$(tr a-f A-F <<<"$d")" "none:$d" "$d" "full:$d:x"; do
    rules ". . $bad"
    check
    [ "$status" -eq 1 ] && [[ $output == *"line 1 has an unknown kind"* ]] || { echo "$bad: $status $output"; return 1; }
  done
}

@test "rules: the documented example pattern takes each form of one repository's push URL" {
  sandbox
  # the pattern as docs/push-gate.md has it, with only the host changed to a made-up one
  local u pattern
  pattern=$(sed -n 's/ .*//; /^github.*repo/{s/^github/example/p;q;}' "$REPO/docs/push-gate.md")
  [ "$pattern" = 'example\.com[:/]([0-9]+/)?owner/repo(\.git)?/?$' ]
  rules "$pattern . full"
  for u in git@example.com:owner/repo.git ssh://git@example.com/owner/repo.git \
    https://example.com/owner/repo.git https://example.com/owner/repo \
    https://user@example.com/owner/repo.git https://example.com/owner/repo/ https://example.com/owner/repo.git/ \
    ssh://git@example.com:22/owner/repo.git; do
    URL=$u; check
    [ "$status" -eq 1 ] || { echo "not asked: $u"; return 1; }
  done
  URL=https://example.com/owner/repo-two.git; check
  [ "$status" -eq 0 ]
}

# --- the hook ------------------------------------------------------------------------------------

@test "hook: a push without a record is blocked before the scans, naming no ref and no URL" {
  sandbox; rules '. . full'
  commit c.txt "token=$TOKEN_FAKE"
  gate "refs/heads/$TERM_FAKE $(git rev-parse HEAD) refs/heads/$TERM_FAKE $Z"
  [ "$status" -eq 1 ]
  grep -qx "push-gate: no passing local record for tree $(tree | cut -c1-12): a full local run has to pass first (push-gate.sh record full -- <this repository's check command>)" <<<"$output"
  grep -q '^push-gate: BLOCKED: ' <<<"$output"
  none -F "$TERM_FAKE" <<<"$output"
  none -F "$R" <<<"$output"
  none -F refs/heads <<<"$output"
  none gitleaks <<<"$output"
  grep -q ' BLOCKED ' "$HOME/.local/state/crewkit/push-gate.log"
}

@test "hook: the same tree under another commit passes, a later commit is refused, the scans still run" {
  sandbox; rules '. . full'
  rec -- true
  git commit -q --allow-empty -m again
  gate "$(line)"; [ "$status" -eq 0 ]
  commit c.txt "token=$TOKEN_FAKE"
  gate "$(line)"; [ "$status" -eq 1 ]; [[ $output == *"no passing local record"* ]]
  rec -- true
  gate "$(line)"; [ "$status" -eq 1 ]; [[ $output == *"gitleaks: a secret"* ]]
}

@test "hook: a delete needs none; a tag goes by its commit's tree; a rule for tags" {
  sandbox; rules '. ^refs/tags/ full'
  gate "$(line)"; [ "$status" -eq 0 ]
  gate "(delete) $Z refs/tags/v1 $(git rev-parse HEAD)"; [ "$status" -eq 0 ]
  git tag -a -m v1 v1
  local l; l="refs/tags/v1 $(git rev-parse refs/tags/v1) refs/tags/v1 $Z"
  gate "$l"; [ "$status" -eq 1 ]; [[ $output == *"no passing local record for tree $(tree | cut -c1-12)"* ]]
  rec -- true
  gate "$l"; [ "$status" -eq 0 ]
}

@test "hook and record-check: a tag of a tree is refused, and the message says it is no commit" {
  sandbox; rules '. . full'
  rec -- true
  git tag -a -m t t 'HEAD^{tree}'
  local sha; sha=$(git rev-parse refs/tags/t)
  gate "refs/tags/t $sha refs/tags/t $Z"
  [ "$status" -eq 1 ]; [[ $output == *"or is no commit"* ]]
  check refs/tags/t "$sha"
  [ "$status" -eq 1 ]; [[ $output == *"or is no commit"* ]]
}

@test "hook: a list of refs that a command inside the records step eats refuses the push" {
  sandbox; rules '. . full'
  rec -- true
  local first second
  first=$(line)
  git checkout -q -b two; commit b.txt b
  second="refs/heads/two $(git rev-parse HEAD) refs/heads/two $Z"
  # a git whose "rev-parse ...^{tree}", which only this step runs on the list, reads the rest of it
  mkdir "$SB/eater"
  printf '%s\n' '#!/usr/bin/env bash' 'case " $* " in *"^{tree} "*) cat >/dev/null ;; esac' 'exec "$REAL_GIT" "$@"' > "$SB/eater/git"
  chmod +x "$SB/eater/git"
  PATH="$SB/eater:$PATH" gate "$first"$'\n'"$second"
  [ "$status" -eq 1 ]
  [[ $output == *"gate error: refusing push (the list of refs was cut short)"* ]]
}

@test "hook: of two refs one without a record blocks; each missing tree is said once" {
  sandbox; rules '. . full'
  rec -- true
  local first second third
  first=$(line)
  git checkout -q -b two; commit b.txt b
  second="refs/heads/two $(git rev-parse HEAD) refs/heads/two $Z"
  third="refs/heads/three $(git rev-parse HEAD) refs/heads/three $Z"
  gate "$first"$'\n'"$second"$'\n'"$third"
  [ "$status" -eq 1 ]
  [ "$(grep -c 'no passing local record' <<<"$output")" -eq 1 ]
  git checkout -q -b four; commit d.txt d
  gate "$second"$'\n'"refs/heads/four $(git rev-parse HEAD) refs/heads/four $Z"
  [ "$(grep -c 'no passing local record' <<<"$output")" -eq 2 ]
}

@test "hook: a replace ref can't lend a commit another tree's record" {
  sandbox; rules '. . full'
  rec -- true
  local old; old=$(git rev-parse HEAD)
  commit b.txt b
  git replace "$(git rev-parse HEAD)" "$old"
  gate "$(line)"; [ "$status" -eq 1 ]; [[ $output == *"no passing local record"* ]]
}

@test "hook: a skip-all remote and a local path ask for nothing, as before" {
  sandbox; rules '. . full'
  run bash -c 'printf "%s\n" "$1" | "$2" hook origin "$3"' _ "$(line)" "$GATE" "$URL"
  [ "$status" -eq 0 ]
  printf 'skip-all origin\\.git$\n' > "$HOME/.config/crewkit/push-gate-exempt"
  gate "$(line)"; [ "$status" -eq 0 ]
}

@test "hook: the gate runs nothing from the repository" {
  sandbox; rules '. . full'
  local m="$SB/ran"
  printf '#!/bin/sh\ntouch "%s"\n' "$m" > check.sh; chmod +x check.sh; git add check.sh; git commit -qm check
  local h
  for h in pre-push post-checkout reference-transaction; do cp check.sh ".git/hooks/$h"; done
  gate "$(line)"; [ "$status" -eq 1 ]
  [ ! -e "$m" ]
}

@test "hook: the installed gate refuses a real push without a record and passes it with one" {
  "$GATE" install --global-hooks --yes >/dev/null
  [ -f "$GD/push-gate/record.sh" ]
  export PUSH_GATE_LOCAL=1
  sandbox; rules '. . full'
  run git push -q origin main
  [ "$status" -ne 0 ]; [[ $output == *"no passing local record"* ]]
  [ -z "$(git ls-remote "$R" main)" ]
  "$GD/push-gate/push-gate.sh" record full -- true >/dev/null
  run git push -q origin main
  [ "$status" -eq 0 ]
}

# --- doctor --------------------------------------------------------------------------------------

@test "--doctor: the records line after the vendored lines, with no pattern in it" {
  "$GATE" install --global-hooks --yes >/dev/null
  run "$GATE" --doctor
  [ "$status" -eq 0 ]
  grep -qx 'records ok none (no repository asks for a record)' <<<"$output"
  [ "$(grep -n -A1 '^vendored ' <<<"$output" | tail -n 1 | cut -d- -f2 | cut -d' ' -f1)" = records ]
  rules 'secretword . full' '. . none'
  run "$GATE" --doctor
  [ "$status" -eq 0 ]
  grep -qx "records ok 2 rule(s), $(sha "$RULES" | cut -c1-12)" <<<"$output"
  none secretword <<<"$output"
  rules 'secretword . full' 'secretword'
  run "$GATE" --doctor
  [ "$status" -eq 1 ]
  grep -q '^records FAIL .*line 2' <<<"$output"
  none secretword <<<"$output"
}

@test "--doctor: a changed record.sh makes the installed gate out of date" {
  local t="$BATS_TEST_TMPDIR/clone"; mkdir -p "$t"; cp -R "$REPO/push-gate" "$REPO/lib" "$t/"
  "$t/push-gate/push-gate.sh" install --global-hooks --yes >/dev/null
  echo '# newer' >> "$t/push-gate/record.sh"
  run "$t/push-gate/push-gate.sh" --doctor
  grep -q '^dispatcher FAIL ' <<<"$output"
}

@test "doctor-watch: a changed rules file is said; a state file older than this says nothing" {
  "$GATE" install --global-hooks --yes >/dev/null
  run "$GATE" doctor-watch
  [ "$status" -eq 0 ]; [ -z "$output" ]
  local s="$HOME/.local/state/crewkit/push-gate-doctor.state"
  rules '. . full'
  run "$GATE" doctor-watch
  [ "$output" = "push-gate: the record rules file changed: 1 rule(s)" ]
  run "$GATE" doctor-watch
  [ -z "$output" ]
  rules '. . full' '. . none'
  run "$GATE" doctor-watch
  [ "$output" = "push-gate: the record rules file changed: 2 rule(s)" ]
  sed -n '1,3p' "$s" > "$s.old" && mv "$s.old" "$s"
  run "$GATE" doctor-watch
  [ "$status" -eq 0 ]; [ -z "$output" ]
  rules '. . none'
  run "$GATE" doctor-watch
  [ "$output" = "push-gate: the record rules file changed: 1 rule(s)" ]
}

@test "doctor-watch: a rules file that broke and came back with other rules is said, with the same rules it is not" {
  "$GATE" install --global-hooks --yes >/dev/null
  rules '. . full'
  run "$GATE" doctor-watch
  [ "$status" -eq 0 ]
  rules 'no rule at all'
  run "$GATE" doctor-watch
  [ "$status" -eq 1 ]; [ "$output" = "push-gate: 1 FAIL: records" ]
  rules '. . full'
  run "$GATE" doctor-watch
  [ "$status" -eq 0 ]; [ "$output" = "push-gate: ok" ]
  rules 'no rule at all'
  run "$GATE" doctor-watch
  [ "$status" -eq 1 ]
  rules '. . full' '. . none'
  run "$GATE" doctor-watch
  [ "$status" -eq 0 ]; [ "$output" = "push-gate: ok; the record rules file changed: 2 rule(s)" ]
}
