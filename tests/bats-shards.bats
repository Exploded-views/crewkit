#!/usr/bin/env bats
# tools/bats-shards.py: split tests/*.bats into N groups by measured file time (tests/bats-times.json),
# for the hosted bats job, the hosted coverage.py shards and tests/run.sh --shard K/N.

bats_require_minimum_version 1.5.0

: "${BATS_TEST_TIMEOUT:=120}"
export BATS_TEST_TIMEOUT

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)
  TOOL=$REPO/tools/bats-shards.py
  R=$BATS_TEST_TMPDIR/root
  mkdir -p "$R/tests"
}

# mk_root NAME=SECONDS...: a scratch root with those bats files and that times table.
mk_root() {
  local pair json="{" sep=""
  for pair in "$@"; do
    : > "$R/tests/${pair%%=*}"
    json+="$sep\"${pair%%=*}\": ${pair##*=}"
    sep=", "
  done
  printf '%s}\n' "$json" > "$R/tests/bats-times.json"
}

# shard_files K N [ROOT]: the files of shard K/N, one per line.
shard_files() { python3 -I "$TOOL" --root "${3:-$R}" files "$1/$2"; }

@test "the tool exists and is executable" {
  [ -x "$TOOL" ]
}

@test "files: every bats file is in exactly one shard, for each N from 1 to 8" {
  mk_root a.bats=50 b.bats=40 c.bats=30 d.bats=20 e.bats=10 f.bats=9 g.bats=8 h.bats=7 i.bats=1
  local n k all
  for n in 1 2 3 4 5 6 7 8; do
    all=""
    for k in $(seq 1 "$n"); do
      all+="$(shard_files "$k" "$n")"$'\n'
    done
    [ "$(printf '%s' "$all" | grep . | sort)" = "$(cd "$R/tests" && ls *.bats | sort)" ]
  done
}

@test "files: the heaviest files go to different shards" {
  mk_root big1.bats=600 big2.bats=590 big3.bats=580 s1.bats=5 s2.bats=4 s3.bats=3 s4.bats=2 s5.bats=1
  run shard_files 1 3
  [ "$status" -eq 0 ]
  local f
  for k in 1 2 3; do
    f=$(shard_files "$k" 3 | grep -c '^big')
    [ "$f" -eq 1 ]
  done
}

@test "files: with N=4 the largest shard is the heaviest file alone (300), the best possible" {
  mk_root a.bats=300 b.bats=200 c.bats=190 d.bats=100 e.bats=90 f.bats=40 g.bats=30 h.bats=20 i.bats=10
  # total 980, N=4: no shard can be below 300 (the heaviest file)
  local k f sum worst=0 files=0
  for k in 1 2 3 4; do
    sum=0
    for f in $(shard_files "$k" 4); do
      files=$((files + 1))
      sum=$((sum + $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$R/tests/bats-times.json" "$f")))
    done
    ((sum > worst)) && worst=$sum
  done
  [ "$files" -eq 9 ]
  [ "$worst" -le 300 ]
}

@test "files: the same input gives the same shards every time, and a shard's files are sorted" {
  # unequal weights, so the order they are placed in is not the order of their names
  mk_root a.bats=1 b.bats=50 c.bats=3 d.bats=40 e.bats=2 f.bats=30 g.bats=4
  run shard_files 3 3
  [ "$status" -eq 0 ]
  first=$output
  [ -n "$first" ]
  run shard_files 3 3
  [ "$output" = "$first" ]
  [ "$(printf '%s\n' "$output" | wc -l)" -ge 3 ]
  [ "$output" = "$(printf '%s\n' "$output" | LC_ALL=C sort)" ]
}

@test "files: a file missing from the table is still run, once, with the median weight" {
  mk_root a.bats=100 b.bats=100 c.bats=100
  : > "$R/tests/new.bats"
  local all
  all="$(shard_files 1 2)"$'\n'"$(shard_files 2 2)"
  [ "$(printf '%s\n' "$all" | grep -c '^new.bats$')" -eq 1 ]
  [ "$(printf '%s\n' "$all" | grep -c .)" -eq 4 ]
}

@test "files: a table entry for a file that is gone is ignored" {
  mk_root a.bats=100 b.bats=100
  printf '{"a.bats": 100, "b.bats": 100, "gone.bats": 999}\n' > "$R/tests/bats-times.json"
  run shard_files 1 1
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'a.bats\nb.bats')" ]
}

@test "files: a bad K/N is a usage error (64): 0/3, 4/3, 1/0, 1/17, x, 1/2/3, no argument" {
  mk_root a.bats=1
  local bad
  for bad in 0/3 4/3 1/0 1/17 x 1/2/3 3/-1 ""; do
    run python3 -I "$TOOL" --root "$R" files "$bad"
    [ "$status" -eq 64 ]
  done
  run python3 -I "$TOOL" --root "$R" files
  [ "$status" -eq 64 ]
  run python3 -I "$TOOL" --root "$R"
  [ "$status" -eq 64 ]
  run python3 -I "$TOOL" --root "$R" nonsense
  [ "$status" -eq 64 ]
}

@test "files: a table that is not JSON, is empty, or has a bad weight stops with exit 1 and says which" {
  mk_root a.bats=1
  local bad
  for bad in 'not json' '{}' '[1]' '{"a.bats": 0}' '{"a.bats": -3}' '{"a.bats": "x"}' '{"a.bats": true}'; do
    printf '%s\n' "$bad" > "$R/tests/bats-times.json"
    run python3 -I "$TOOL" --root "$R" files 1/1
    [ "$status" -eq 1 ]
    [[ $output == *bats-times.json* ]]
  done
  rm "$R/tests/bats-times.json"
  run python3 -I "$TOOL" --root "$R" files 1/1
  [ "$status" -eq 1 ]
  [[ $output == *bats-times.json* ]]
}

@test "check: passes when the table names exactly the bats files" {
  mk_root a.bats=1 b.bats=2
  run python3 -I "$TOOL" --root "$R" check
  [ "$status" -eq 0 ]
}

@test "check: a bats file with no entry fails and is named" {
  mk_root a.bats=1 b.bats=2
  : > "$R/tests/new.bats"
  run python3 -I "$TOOL" --root "$R" check
  [ "$status" -eq 1 ]
  [[ $output == *"new.bats: no entry"* ]]
}

@test "check: an entry for a file that is gone fails and is named" {
  mk_root a.bats=1
  printf '{"a.bats": 1, "gone.bats": 5}\n' > "$R/tests/bats-times.json"
  run python3 -I "$TOOL" --root "$R" check
  [ "$status" -eq 1 ]
  [[ $output == *"gone.bats: no such file"* ]]
}

@test "totals N: prints each shard's seconds and the largest, and the largest" {
  mk_root a.bats=300 b.bats=200 c.bats=100
  run python3 -I "$TOOL" --root "$R" totals 2
  [ "$status" -eq 0 ]
  [[ ${lines[0]} == "shard 1/2: 300s (1 files)" ]]
  [[ ${lines[1]} == "shard 2/2: 300s (2 files)" ]]
  [[ ${lines[2]} == "largest: 300s" ]]
}

@test "files: shard K is the Kth: the heaviest file is in shard 1, the lightest in shard 3" {
  mk_root a.bats=300 b.bats=200 c.bats=100
  [ "$(shard_files 1 3)" = "a.bats" ]
  [ "$(shard_files 2 3)" = "b.bats" ]
  [ "$(shard_files 3 3)" = "c.bats" ]
}

@test "totals: a file with no entry weighs the median of the others" {
  mk_root a.bats=10 b.bats=20 c.bats=30
  : > "$R/tests/new.bats"
  run python3 -I "$TOOL" --root "$R" totals 1
  [ "$status" -eq 0 ]
  [[ ${lines[0]} == "shard 1/1: 80s (4 files)" ]]
}

@test "totals: the largest line is the largest shard, not the smallest" {
  mk_root a.bats=300 b.bats=200
  run python3 -I "$TOOL" --root "$R" totals 2
  [ "${lines[-1]}" = "largest: 300s" ]
}

@test "without --root the tool reads the repository it is in, whatever the working directory" {
  cd "$BATS_TEST_TMPDIR"
  run python3 -I "$TOOL" check
  [ "$status" -eq 0 ]
}

@test "the repository's own table names exactly tests/*.bats" {
  run python3 -I "$TOOL" --root "$REPO" check
  [ "$status" -eq 0 ]
}

# tests/run.sh --shard K/N: the same split for the hosted bats job.
@test "run.sh --shard K/N runs only that shard's files" {
  git init -q "$R"
  mkdir -p "$R/tools"
  mk_root a.bats=50 b.bats=40 c.bats=30
  cp "$REPO/tests/run.sh" "$R/tests/"
  cp "$TOOL" "$R/tools/"
  # a stand-in for the pinned bats that records what it was asked to run
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/ran"\n' "$BATS_TEST_TMPDIR" > "$R/fake-bats"
  chmod +x "$R/fake-bats"
  printf '#!/bin/sh\necho "%s/fake-bats"\n' "$R" > "$R/tools/get-bats.sh"
  chmod +x "$R/tools/get-bats.sh"
  cd "$R"
  run tests/run.sh --shard 2/2 --abort
  [ "$status" -eq 0 ]
  expected=$(python3 -I "$TOOL" --root "$R" files 2/2 | sed "s|^|$(cd "$R" && pwd -P)/tests/|")
  got=$(grep '\.bats$' "$BATS_TEST_TMPDIR/ran" | sort)
  [ "$got" = "$(printf '%s\n' "$expected" | sort)" ]
  grep -qx -- '--abort' "$BATS_TEST_TMPDIR/ran"
  [ -z "$(grep -e '--shard' "$BATS_TEST_TMPDIR/ran" || true)" ]
}

@test "run.sh --shard with a bad value stops with exit 64 before running anything" {
  git init -q "$R"
  mkdir -p "$R/tools"
  mk_root a.bats=1
  cp "$REPO/tests/run.sh" "$R/tests/"
  cp "$TOOL" "$R/tools/"
  printf '#!/bin/sh\necho ran > "%s/ran"\n' "$BATS_TEST_TMPDIR" > "$R/fake-bats"
  chmod +x "$R/fake-bats"
  printf '#!/bin/sh\necho "%s/fake-bats"\n' "$R" > "$R/tools/get-bats.sh"
  chmod +x "$R/tools/get-bats.sh"
  cd "$R"
  run tests/run.sh --shard 3/2
  [ "$status" -eq 64 ]
  [ ! -e "$BATS_TEST_TMPDIR/ran" ]
}

@test "run.sh --shard K/N with a shard that has no files stops with exit 64 and runs nothing" {
  git init -q "$R"
  mkdir -p "$R/tools"
  mk_root a.bats=1 b.bats=1
  cp "$REPO/tests/run.sh" "$R/tests/"
  cp "$TOOL" "$R/tools/"
  printf '#!/bin/sh\necho ran > "%s/ran"\n' "$BATS_TEST_TMPDIR" > "$R/fake-bats"
  chmod +x "$R/fake-bats"
  printf '#!/bin/sh\necho "%s/fake-bats"\n' "$R" > "$R/tools/get-bats.sh"
  chmod +x "$R/tools/get-bats.sh"
  cd "$R"
  run tests/run.sh --shard 3/3
  [ "$status" -eq 64 ]
  [[ $output == *"no bats files"* ]]
  [ ! -e "$BATS_TEST_TMPDIR/ran" ]
}

@test "run.sh --shard with a broken times table stops with the planner's exit 1 and runs nothing" {
  git init -q "$R"
  mkdir -p "$R/tools"
  mk_root a.bats=1
  printf 'not json\n' > "$R/tests/bats-times.json"
  cp "$REPO/tests/run.sh" "$R/tests/"
  cp "$TOOL" "$R/tools/"
  printf '#!/bin/sh\necho ran > "%s/ran"\n' "$BATS_TEST_TMPDIR" > "$R/fake-bats"
  chmod +x "$R/fake-bats"
  printf '#!/bin/sh\necho "%s/fake-bats"\n' "$R" > "$R/tools/get-bats.sh"
  chmod +x "$R/tools/get-bats.sh"
  cd "$R"
  run tests/run.sh --shard 1/1
  [ "$status" -eq 1 ]
  [[ $output == *bats-times.json* ]]
  [ ! -e "$BATS_TEST_TMPDIR/ran" ]
}

# --- the fixed extra seconds of a shard (issue 7): work that runs on shard K besides its bats files ---

# five files of 200 seconds in all; without an extra, 2 shards are a,d,e (110s) and b,c (90s)
mk_five() { mk_root a.bats=60 b.bats=50 c.bats=40 d.bats=30 e.bats=20; }

@test "--extra 1=60 moves files off shard 1 and evens the totals (files and totals)" {
  mk_five
  run python3 -I "$TOOL" --root "$R" files 1/2 --extra 1=60
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'b.bats\ne.bats')" ]
  run python3 -I "$TOOL" --root "$R" files 2/2 --extra 1=60
  [ "$output" = "$(printf 'a.bats\nc.bats\nd.bats')" ]
  run python3 -I "$TOOL" --root "$R" totals 2 --extra 1=60
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "shard 1/2: 130s (2 files)" ]
  [ "${lines[1]}" = "shard 2/2: 130s (3 files)" ]
  [ "${lines[2]}" = "largest: 130s" ]
}

@test "--extra can sit before the shard argument, and may name a later shard" {
  mk_five
  run python3 -I "$TOOL" --root "$R" files --extra 2=60 2/2
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'c.bats\nd.bats')" ]
  run python3 -I "$TOOL" --root "$R" totals --extra 1=30 --extra 2=30 2
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "shard 1/2: 140s (3 files)" ]
  [ "${lines[1]}" = "shard 2/2: 120s (2 files)" ]
  [ "${lines[2]}" = "largest: 140s" ]
}

@test "without --extra the output is exactly what it was" {
  mk_five
  run python3 -I "$TOOL" --root "$R" files 1/2
  [ "$output" = "$(printf 'a.bats\nd.bats\ne.bats')" ]
  run python3 -I "$TOOL" --root "$R" files 2/2
  [ "$output" = "$(printf 'b.bats\nc.bats')" ]
  run python3 -I "$TOOL" --root "$R" totals 2
  [ "$output" = "$(printf 'shard 1/2: 110s (3 files)\nshard 2/2: 90s (2 files)\nlargest: 110s')" ]
}

@test "a bad --extra is a usage error (64): no value, bad shard, bad seconds, a shard beyond N, a repeated shard" {
  mk_five
  # the good forms first, so the refusals below are not just an unknown flag
  run python3 -I "$TOOL" --root "$R" files 1/2 --extra 1=5 --extra 2=0.5
  [ "$status" -eq 0 ]
  local bad
  for bad in 1 =5 x=5 0=5 17=5 3=5 1=0 1=-5 1=abc 1= 1=nan 1=inf 1=1e400 01x=5 "1=5 --extra 1=6"; do
    # shellcheck disable=SC2086
    run python3 -I "$TOOL" --root "$R" files 1/2 --extra $bad
    [ "$status" -eq 64 ] || { echo "--extra '$bad' gave $status"; return 1; }
  done
  run python3 -I "$TOOL" --root "$R" files 1/2 --extra "1=$(printf '9%.0s' $(seq 1 400))"
  [ "$status" -eq 64 ]
  run python3 -I "$TOOL" --root "$R" files 1/2 --extra
  [ "$status" -eq 64 ]
  run python3 -I "$TOOL" --root "$R" totals 2 --extra 3=5
  [ "$status" -eq 64 ]
  run python3 -I "$TOOL" --root "$R" check --extra 1=5
  [ "$status" -eq 64 ]
}

@test "extra MODE prints the table's entries for that mode as K=SECONDS, and nothing for a mode without any" {
  mk_five
  printf '{"tests": {"1": 330, "2": 1.5}, "coverage-py": {"1": 650}}\n' > "$R/tests/shard-extra.json"
  run python3 -I "$TOOL" --root "$R" extra tests
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '1=330\n2=1.5')" ]
  run python3 -I "$TOOL" --root "$R" extra coverage-py
  [ "$output" = "1=650" ]
  printf '{"tests": {"1": 5}}\n' > "$R/tests/shard-extra.json"
  run python3 -I "$TOOL" --root "$R" extra coverage-py
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  rm "$R/tests/shard-extra.json"
  run python3 -I "$TOOL" --root "$R" extra tests
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run python3 -I "$TOOL" --root "$R" extra nonsense
  [ "$status" -eq 64 ]
  run python3 -I "$TOOL" --root "$R" extra
  [ "$status" -eq 64 ]
}

@test "check: a good extra table passes; a bad one fails with exit 1 and names tests/shard-extra.json" {
  mk_five
  printf '{"tests": {"1": 330}, "coverage-py": {"1": 650, "4": 2.5}}\n' > "$R/tests/shard-extra.json"
  run python3 -I "$TOOL" --root "$R" check
  [ "$status" -eq 0 ]
  local bad
  for bad in 'not json' '[1]' '{"tests": []}' '{"tests": {"0": 5}}' '{"tests": {"17": 5}}' '{"tests": {"x": 5}}' \
    '{"tests": {"1": 0}}' '{"tests": {"1": -3}}' '{"tests": {"1": "x"}}' '{"tests": {"1": true}}' '{"bogus": {"1": 5}}'; do
    printf '%s\n' "$bad" > "$R/tests/shard-extra.json"
    run python3 -I "$TOOL" --root "$R" check
    [ "$status" -eq 1 ] || { echo "table '$bad' gave $status"; return 1; }
    [[ $output == *tests/shard-extra.json* ]]
    run python3 -I "$TOOL" --root "$R" extra tests
    [ "$status" -eq 1 ]
  done
}

@test "extra MODE prints plain decimals, never an exponent, so every line is accepted by --extra" {
  mk_five
  printf '{"tests": {"1": 1e-05, "2": 1e20, "3": 2.50}}\n' > "$R/tests/shard-extra.json"
  run python3 -I "$TOOL" --root "$R" check
  [ "$status" -eq 0 ]
  run python3 -I "$TOOL" --root "$R" extra tests
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '1=0.00001\n2=100000000000000000000\n3=2.5')" ]
  run python3 -I "$TOOL" --root "$R" files 1/3 --extra "${lines[0]}" --extra "${lines[1]}" --extra "${lines[2]}"
  [ "$status" -eq 0 ]
}

@test "check: an absurdly large integer in the extra table is refused by name, without a crash" {
  mk_five
  printf '{"tests": {"1": 1%s}}\n' "$(printf '0%.0s' $(seq 1 400))" > "$R/tests/shard-extra.json"
  run python3 -I "$TOOL" --root "$R" check
  [ "$status" -eq 1 ]
  [[ $output == *tests/shard-extra.json* ]]
  [[ $output != *Traceback* ]]
  run python3 -I "$TOOL" --root "$R" extra tests
  [ "$status" -eq 1 ]
  [[ $output != *Traceback* ]]
}

@test "the repository's own extra table has a shard 1 entry for the tests job and for coverage.py" {
  run python3 -I "$TOOL" --root "$REPO" extra tests
  [ "$status" -eq 0 ]
  [[ $output =~ ^1=[0-9.]+$ ]]
  run python3 -I "$TOOL" --root "$REPO" extra coverage-py
  [ "$status" -eq 0 ]
  [[ $output =~ ^1=[0-9.]+$ ]]
}

# mk_run_root: a scratch git root with tests/run.sh, the planner, a stub bats and five files (mk_five)
mk_run_root() {
  git init -q "$R"
  mkdir -p "$R/tools"
  mk_five
  cp "$REPO/tests/run.sh" "$R/tests/"
  cp "$TOOL" "$R/tools/"
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/ran"\n' "$BATS_TEST_TMPDIR" > "$R/fake-bats"
  chmod +x "$R/fake-bats"
  printf '#!/bin/sh\necho "%s/fake-bats"\n' "$R" > "$R/tools/get-bats.sh"
  chmod +x "$R/tools/get-bats.sh"
}

@test "run.sh --shard passes the table's extra for the tests job, and not the coverage.py one" {
  mk_run_root
  printf '{"tests": {"1": 60}, "coverage-py": {"2": 500}}\n' > "$R/tests/shard-extra.json"
  cd "$R"
  run tests/run.sh --shard 1/2
  [ "$status" -eq 0 ]
  [ "$(grep '\.bats$' "$BATS_TEST_TMPDIR/ran" | sed 's|.*/||' | sort | tr '\n' ' ')" = "b.bats e.bats " ]
  run tests/run.sh --shard 2/2
  [ "$status" -eq 0 ]
  [ "$(grep '\.bats$' "$BATS_TEST_TMPDIR/ran" | sed 's|.*/||' | sort | tr '\n' ' ')" = "a.bats c.bats d.bats " ]
}

@test "run.sh --shard: a shard whose extra work fills it gets no bats files, passes and runs nothing" {
  mk_run_root
  # 500s of extra work on shard 1 against 200s of bats files: the files all go to shard 2
  printf '{"tests": {"1": 500}}\n' > "$R/tests/shard-extra.json"
  cd "$R"
  run tests/run.sh --shard 1/2
  [ "$status" -eq 0 ]
  [[ $output == *"no bats files"* ]]
  [[ $output == *"skipped"* ]]
  [ ! -e "$BATS_TEST_TMPDIR/ran" ]
  run tests/run.sh --shard 2/2
  [ "$status" -eq 0 ]
  [ "$(grep -c '\.bats$' "$BATS_TEST_TMPDIR/ran")" -eq 5 ]
  # a shard with no files and no extra of its own is still refused
  run tests/run.sh --shard 7/7
  [ "$status" -eq 64 ]
}

@test "run.sh --shard with no extra table splits as before" {
  mk_run_root
  cd "$R"
  run tests/run.sh --shard 1/2
  [ "$status" -eq 0 ]
  [ "$(grep '\.bats$' "$BATS_TEST_TMPDIR/ran" | sed 's|.*/||' | sort | tr '\n' ' ')" = "a.bats d.bats e.bats " ]
}

@test "run.sh --shard with a bad extra table stops with exit 1 and runs nothing" {
  mk_run_root
  printf '{"tests": {"1": -5}}\n' > "$R/tests/shard-extra.json"
  cd "$R"
  run tests/run.sh --shard 1/2
  [ "$status" -eq 1 ]
  [[ $output == *shard-extra.json* ]]
  [ ! -e "$BATS_TEST_TMPDIR/ran" ]
}

# --- tests/coverage-times.json: the same files, timed under coverage ---

cov_table() { printf '%s\n' "$1" > "$R/tests/coverage-times.json"; }

cov_plan() { python3 -I "$TOOL" --root "$R" --coverage-times "$@"; }

@test "--coverage-times weighs the files by tests/coverage-times.json (files and totals)" {
  mk_root a.bats=1 b.bats=1 c.bats=1 d.bats=1
  cov_table '{"a.bats": 1, "b.bats": 100, "c.bats": 30, "d.bats": 20}'
  [ "$(cov_plan files 1/2)" = "b.bats" ]
  [ "$(cov_plan files 2/2 | tr '\n' ' ')" = "a.bats c.bats d.bats " ]
  [ "$(cov_plan totals 2 | tr '\n' ' ')" = "shard 1/2: 100s (1 files) shard 2/2: 51s (3 files) largest: 100s " ]
}

@test "without --coverage-times the coverage table changes nothing" {
  mk_root a.bats=60 b.bats=50 c.bats=40 d.bats=30 e.bats=20
  local before
  before=$(python3 -I "$TOOL" --root "$R" totals 2; shard_files 1 2)
  cov_table '{"e.bats": 500}'
  [ "$(python3 -I "$TOOL" --root "$R" totals 2; shard_files 1 2)" = "$before" ]
}

@test "--coverage-times with no coverage table splits by the plain bats times" {
  mk_root a.bats=60 b.bats=50 c.bats=40 d.bats=30 e.bats=20
  [ "$(cov_plan totals 2)" = "$(python3 -I "$TOOL" --root "$R" totals 2)" ]
  [ "$(cov_plan files 1/2)" = "$(shard_files 1 2)" ]
}

@test "--coverage-times: a file missing from the coverage table still runs, with that table's median" {
  mk_root a.bats=500 b.bats=500 c.bats=500 d.bats=500
  cov_table '{"a.bats": 90, "b.bats": 10, "c.bats": 20}'
  [ "$(cov_plan totals 1 | head -1)" = "shard 1/1: 140s (4 files)" ]
  [ "$(cov_plan files 1/1 | tr '\n' ' ')" = "a.bats b.bats c.bats d.bats " ]
}

@test "--coverage-times and --extra add up in the same seconds" {
  mk_root a.bats=1 b.bats=1 c.bats=1
  cov_table '{"a.bats": 50, "b.bats": 40, "c.bats": 30}'
  [ "$(cov_plan totals 2 --extra 1=100 | tr '\n' ' ')" = "shard 1/2: 100s (0 files) shard 2/2: 120s (3 files) largest: 120s " ]
}

@test "--coverage-times: a bad coverage table stops with exit 1, names it, and prints no files" {
  mk_root a.bats=1 b.bats=1
  local bad huge
  huge=$(printf '9%.0s' $(seq 1 400))
  for bad in 'not json' '[1]' '{}' '{"a.bats": 0}' '{"a.bats": -1}' '{"a.bats": true}' '{"a.bats": "5"}' \
    '{"a.bats": Infinity}' "{\"a.bats\": $huge}"; do
    cov_table "$bad"
    run --separate-stderr cov_plan files 1/2
    [ "$status" -eq 1 ] || { echo "table '${bad:0:40}' gave $status"; return 1; }
    [ -z "$output" ]
    [[ $stderr == *tests/coverage-times.json* && $stderr != *Traceback* ]]
  done
}

@test "--coverage-times is only for files and totals: anything else is a usage error (64)" {
  mk_root a.bats=1
  local args
  for args in "check" "extra tests" "" "--coverage-times files 1/1"; do
    run cov_plan $args
    [ "$status" -eq 64 ] || { echo "'$args' gave $status"; return 1; }
  done
}

@test "check: a coverage table may miss a file, but not name a gone one or hold a bad value" {
  mk_root a.bats=1 b.bats=1
  cov_table '{"a.bats": 5}'
  run python3 -I "$TOOL" --root "$R" check
  [ "$status" -eq 0 ]
  cov_table '{"a.bats": 5, "gone.bats": 5}'
  run python3 -I "$TOOL" --root "$R" check
  [ "$status" -eq 1 ]
  [[ $output == *gone.bats*tests/coverage-times.json* ]]
  cov_table '{"a.bats": 0}'
  run python3 -I "$TOOL" --root "$R" check
  [ "$status" -eq 1 ]
  [[ $output == *tests/coverage-times.json* ]]
}

@test "the repository's own coverage table passes check and plans 4 coverage.py shards" {
  [ -f "$REPO/tests/coverage-times.json" ]
  run python3 -I "$TOOL" --root "$REPO" check
  [ "$status" -eq 0 ]
  local extra
  extra=$(python3 -I "$TOOL" --root "$REPO" extra coverage-py)
  run python3 -I "$TOOL" --root "$REPO" --coverage-times totals 4 --extra "$extra"
  [ "$status" -eq 0 ]
  [[ $output == *"largest: "* ]]
}
