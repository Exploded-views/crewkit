#!/usr/bin/env bats
# tools/gate/land-ask-check.sh against fixture review files and mutation logs. Each test writes its own
# fixtures under $BATS_TEST_TMPDIR. No fixture holds a literal commit id: setup makes two at test time
# (git hash-object of two strings), and every fixture text is built from those variables.

bats_require_minimum_version 1.5.0

SCRIPT_REL=tools/gate/land-ask-check.sh

# lac ARGS...: the checker, run by the bash on PATH (its shebang names env bash too).
lac() { bash "$SCRIPT" "$@"; }

# review VERDICT_LINE: a review fixture that names the head and ends with VERDICT_LINE.
review() { printf 'Reviewed head: %s\n\nFindings: none.\n\n%s\n' "$SHA" "$1"; }

setup() {
  SCRIPT=$(cd "$BATS_TEST_DIRNAME/.." && pwd)/$SCRIPT_REL
  SHA=$(printf 'land-ask fixture one' | git hash-object --stdin)
  OTHER=$(printf 'land-ask fixture two' | git hash-object --stdin)
  [[ $SHA =~ ^[0-9a-f]{40}$ && $OTHER =~ ^[0-9a-f]{40}$ && $SHA != "$OTHER" ]]
  unset LAND_ASK_REVIEWS_DIR LAND_ASK_BASH_MAJOR
  NL=$'\n'
  FENCE='```'
  N=0
  spec=spec.json
  nline="not a land-ask approval: no review was checked"
  MREV=$BATS_TEST_TMPDIR/mrev.md
  review 'Verdict: MERGE' > "$MREV"
  la=$BATS_TEST_TMPDIR/all.log
  s1=$BATS_TEST_TMPDIR/s1.log
  s2=$BATS_TEST_TMPDIR/s2.log
  mlog "$la" all 5 5
  mlog "$s1" 1/2 5 3
  mlog "$s2" 2/2 5 2
}

# expect WANT_RC BODY [SHA]: BODY is the whole fixture file text; the checker must exit WANT_RC on it.
expect() {
  N=$((N + 1))
  F=$BATS_TEST_TMPDIR/r$N.md
  printf '%s\n' "$2" > "$F"
  run lac "${3:-$SHA}" "$F"
  [ "$status" -eq "$1" ] || { echo "rc $status, want $1: $output" >&2; return 1; }
}
pass_v() { expect 0 "$(review "$1")"; }
fail_v() { expect 1 "$(review "$1")"; }
fail_paren() { expect 1 "$(review "Verdict: $1")"; }
# mid_quoted LINE / mid_fenced LINE: a refusal LINE under a quoted or a fenced approval must fail.
mid_quoted() { expect 1 "$(review '> Verdict: APPROVED')$NL$1"; }
mid_fenced() { expect 1 "$(review "$FENCE${NL}Verdict: MERGE${NL}$FENCE")$NL$1"; }

# mlog FILE SLICE COUNT M [HEAD] [RC] [EXTRA] [TRAILER]: writes a mutation-run log with M killed lines; SLICE is "all" or K/N.
# Format: header, "mutants start=N" on line 2, the body, the summary, TRAILER, "mutants end=E run_secs=R", rc.
# Per-call env knobs (defaults start 1000, end 1030, run_secs 30): MS, ME, MR set the values (give MR whenever MS or ME is
# not a number); NOSTART, NOEND drop the line; STARTLATE puts the start after the killed lines; TWOSTART repeats it;
# TWOEND repeats the end line; ENDEARLY puts the end line before TRAILER (so it is not immediately before rc); PRE is
# one or more lines written between the header and the start line.
mlog() {
  local file=$1 slice=$2 count=$3 m=$4 head=${5:-$SHA} rc=${6:-0} extra=${7-} trailer=${8-} sum i
  local ms=${MS-1000} me=${ME-1030} mr
  mr=${MR-$((me - ms))}
  if [[ $slice == all ]]; then sum="all $m mutants killed"; else sum="slice $slice: all $m mutants killed"; fi
  { printf 'mutants head=%s spec=%s slice=%s count=%s\n' "$head" "$spec" "$slice" "$count"
    if [[ -n ${PRE-} ]]; then printf '%s\n' "$PRE"; fi
    if [[ -z ${NOSTART-} && -z ${STARTLATE-} ]]; then printf 'mutants start=%s\n' "$ms"; fi
    for ((i = 1; i <= m; i++)); do printf '  killed       m%s\n' "$i"; done
    if [[ -n ${STARTLATE-} || -n ${TWOSTART-} ]]; then printf 'mutants start=%s\n' "$ms"; fi
    if [[ -n $extra ]]; then printf '%s\n' "$extra"; fi
    printf '  %s\n' "$sum"
    if [[ -n ${ENDEARLY-} && -z ${NOEND-} ]]; then printf 'mutants end=%s run_secs=%s\n' "$me" "$mr"; fi
    if [[ -n $trailer ]]; then printf '%s\n' "$trailer"; fi
    if [[ -z ${ENDEARLY-} && -z ${NOEND-} ]]; then printf 'mutants end=%s run_secs=%s\n' "$me" "$mr"; fi
    if [[ -n ${TWOEND-} ]]; then printf 'mutants end=%s run_secs=%s\n' "$me" "$mr"; fi
    printf 'mutants rc=%s\n' "$rc"; } > "$file"
}

# mw WANT KEYWORD ARGS...: the checker with the passing review plus ARGS; KEYWORD must appear in the output.
mw() {
  local want=$1 kw=$2; shift 2
  run lac "$SHA" "$MREV" "$@"
  [ "$status" -eq "$want" ] || { echo "rc $status, want $want, keyword '$kw': $output" >&2; return 1; }
  [[ $output == *"$kw"* ]] || { echo "no '$kw' in: $output" >&2; return 1; }
}
# mow WANT KEYWORD ARGS...: the same for --mutants-only ARGS.
mow() {
  local want=$1 kw=$2; shift 2
  run lac --mutants-only "$@"
  [ "$status" -eq "$want" ] || { echo "rc $status, want $want, keyword '$kw': $output" >&2; return 1; }
  [[ $output == *"$kw"* ]] || { echo "no '$kw' in: $output" >&2; return 1; }
}
# pw KEYWORD ARGS...: both modes must fail (rc 1) with KEYWORD in the output and no line starting review:
pw() {
  local kw=$1; shift
  run lac "$SHA" "$MREV" --mutants "$@"
  [ "$status" -eq 1 ] || { echo "--mutants rc $status: $output" >&2; return 1; }
  [[ $output == *"$kw"* ]] || { echo "--mutants: no '$kw' in: $output" >&2; return 1; }
  if grep -q '^review:' <<< "$output"; then echo "--mutants: a review: line: $output" >&2; return 1; fi
  run lac --mutants-only "$SHA" "$@"
  [ "$status" -eq 1 ] || { echo "--mutants-only rc $status: $output" >&2; return 1; }
  [[ $output == *"$kw"* ]] || { echo "--mutants-only: no '$kw' in: $output" >&2; return 1; }
  if grep -q '^review:' <<< "$output"; then echo "--mutants-only: a review: line: $output" >&2; return 1; fi
}
# nfail TEXT: the number of lines of TEXT that start with FAIL.
nfail() { grep -c '^FAIL' <<< "$1" || true; }
# onefail KEYWORD ARGS...: both modes fail (rc 1) with exactly one FAIL line, and it holds KEYWORD.
onefail() {
  local kw=$1; shift
  run lac "$SHA" "$MREV" --mutants "$@"
  [ "$status" -eq 1 ] || { echo "--mutants rc $status: $output" >&2; return 1; }
  [[ $output == *"$kw"* ]] || { echo "--mutants: no '$kw' in: $output" >&2; return 1; }
  [ "$(nfail "$output")" -eq 1 ] || { echo "--mutants: not one FAIL line: $output" >&2; return 1; }
  run lac --mutants-only "$SHA" "$@"
  [ "$status" -eq 1 ] || { echo "--mutants-only rc $status: $output" >&2; return 1; }
  [[ $output == *"$kw"* ]] || { echo "--mutants-only: no '$kw' in: $output" >&2; return 1; }
  [ "$(nfail "$output")" -eq 1 ] || { echo "--mutants-only: not one FAIL line: $output" >&2; return 1; }
}

# ---- the verdict text ----

@test "passes: Verdict: APPROVED" { pass_v "Verdict: APPROVED"; }
@test "passes: Verdict: APPROVED WITH NITS" { pass_v "Verdict: APPROVED WITH NITS"; }
@test "passes: Verdict: SAFE" { pass_v "Verdict: SAFE"; }
@test "passes: Verdict: SAFE-WITH-NITS" { pass_v "Verdict: SAFE-WITH-NITS"; }
@test "passes: Verdict: MERGE" { pass_v "Verdict: MERGE"; }
@test "passes: **Verdict:** APPROVED" { pass_v "**Verdict:** APPROVED"; }
@test "passes: **Verdict**: MERGE" { pass_v "**Verdict**: MERGE"; }
@test "passes: __Verdict:__ SAFE" { pass_v "__Verdict:__ SAFE"; }
@test "passes: verdict: approved" { pass_v "verdict: approved"; }
@test "passes: VERDICT: MERGE" { pass_v "VERDICT: MERGE"; }
@test "passes: Verdict: APPROVE" { pass_v "Verdict: APPROVE"; }
@test "passes: Verdict: APPROVE WITH NITS" { pass_v "Verdict: APPROVE WITH NITS"; }
@test "passes: Verdict: APPROVED WITH NITS." { pass_v "Verdict: APPROVED WITH NITS."; }
@test "passes: Verdict: APPROVE-WITH-NITS" { pass_v "Verdict: APPROVE-WITH-NITS"; }
@test "passes: Verdict: MERGE!" { pass_v "Verdict: MERGE!"; }
@test "passes: Verdict: SAFE.  " { pass_v "Verdict: SAFE.  "; }
@test "passes: **Verdict:** MERGE" { pass_v "**Verdict:** MERGE"; }
@test "passes: Verdict : MERGE" { pass_v "Verdict : MERGE"; }

@test "fails: Verdict: CHANGES REQUESTED" { fail_v "Verdict: CHANGES REQUESTED"; }
@test "fails: Verdict: FIX: two items" { fail_v "Verdict: FIX: two items"; }
@test "fails: Verdict: UNSAFE" { fail_v "Verdict: UNSAFE"; }
@test "fails: Verdict: BLOCK" { fail_v "Verdict: BLOCK"; }
@test "fails: Verdict: NOT READY" { fail_v "Verdict: NOT READY"; }
@test "fails: Verdict: REJECT" { fail_v "Verdict: REJECT"; }
@test "fails: Verdict: NOT APPROVE" { fail_v "Verdict: NOT APPROVE"; }
@test "fails: Verdict: NOT APPROVED" { fail_v "Verdict: NOT APPROVED"; }
@test "fails: Verdict: NOT SAFE" { fail_v "Verdict: NOT SAFE"; }
@test "fails: Verdict: DO NOT MERGE" { fail_v "Verdict: DO NOT MERGE"; }
@test "fails: Verdict: NO-MERGE" { fail_v "Verdict: NO-MERGE"; }
@test "fails: Verdict: NOT-APPROVED" { fail_v "Verdict: NOT-APPROVED"; }
@test "fails: Verdict: MERGE AFTER FIXES" { fail_v "Verdict: MERGE AFTER FIXES"; }
@test "fails: Verdict: FIXES REQUIRED, not MERGE" { fail_v "Verdict: FIXES REQUIRED, not MERGE"; }

# the refusal clause on its own: an approving word first, a refusing word later
@test "fails (refusal word after an approving word): Verdict: APPROVED, but CHANGES needed" { fail_v "Verdict: APPROVED, but CHANGES needed"; }
@test "fails (refusal word after an approving word): Verdict: MERGE after FIX: x" { fail_v "Verdict: MERGE after FIX: x"; }
@test "fails (refusal word after an approving word): Verdict: SAFE (BLOCKED on CI)" { fail_v "Verdict: SAFE (BLOCKED on CI)"; }
@test "fails (refusal word after an approving word): Verdict: APPROVED? no: REJECT" { fail_v "Verdict: APPROVED? no: REJECT"; }
@test "fails (refusal word after an approving word): Verdict: MERGE, NOT READY" { fail_v "Verdict: MERGE, NOT READY"; }
@test "fails (refusal word after an approving word): Verdict: SAFE but UNSAFE under load" { fail_v "Verdict: SAFE but UNSAFE under load"; }

# negated or hedged tails, and anything past the strict tail (the question mark, NO, NOT, NEVER, DONT, HOLD, YET terms)
@test "fails (outside the strict tail or a negation term): Verdict: APPROVE? no" { fail_v "Verdict: APPROVE? no"; }
@test "fails (outside the strict tail or a negation term): Verdict: MERGE? No: two blockers" { fail_v "Verdict: MERGE? No: two blockers"; }
@test "fails (outside the strict tail or a negation term): Verdict: SAFE? no" { fail_v "Verdict: SAFE? no"; }
@test "fails (outside the strict tail or a negation term): Verdict: MERGE: NOT-READY" { fail_v "Verdict: MERGE: NOT-READY"; }
@test "fails (outside the strict tail or a negation term): Verdict: MERGE ON HOLD" { fail_v "Verdict: MERGE ON HOLD"; }
@test "fails (outside the strict tail or a negation term): Verdict: APPROVED - NOT YET" { fail_v "Verdict: APPROVED - NOT YET"; }
@test "fails (outside the strict tail or a negation term): Verdict: APPROVED, no blockers" { fail_v "Verdict: APPROVED, no blockers"; }
@test "fails (outside the strict tail or a negation term): Verdict: APPROVED WITH NITS, NO BLOCKERS" { fail_v "Verdict: APPROVED WITH NITS, NO BLOCKERS"; }
@test "fails (outside the strict tail or a negation term): Verdict: MERGE (never mind)" { fail_v "Verdict: MERGE (never mind)"; }
@test "fails (outside the strict tail or a negation term): Verdict: MERGE (DON'T)" { fail_v "Verdict: MERGE (DON'T)"; }
@test "fails (outside the strict tail or a negation term): Verdict: MERGE (dont)" { fail_v "Verdict: MERGE (dont)"; }
@test "fails (outside the strict tail or a negation term): Verdict: SAFE-ISH" { fail_v "Verdict: SAFE-ISH"; }
@test "fails (outside the strict tail or a negation term): Verdict: APPROVE-ISH" { fail_v "Verdict: APPROVE-ISH"; }
@test "fails (outside the strict tail or a negation term): Verdict: MERGE after rebase" { fail_v "Verdict: MERGE after rebase"; }
@test "fails (outside the strict tail or a negation term): Verdict: MERGE (a) (b)" { fail_v "Verdict: MERGE (a) (b)"; }
@test "fails (outside the strict tail or a negation term): Verdict: MERGE (open" { fail_v "Verdict: MERGE (open"; }
@test "fails (outside the strict tail or a negation term): Verdict: MERGE (ok) later" { fail_v "Verdict: MERGE (ok) later"; }
@test "fails (outside the strict tail or a negation term): Verdict: MERGE yet" { fail_v "Verdict: MERGE yet"; }

# no parenthetical is allowed at all: neutral notes, conditions and every refusal term inside one all fail through the tail
@test "fails (a parenthetical is never allowed): APPROVED (nits only)" { fail_paren "APPROVED (nits only)"; }
@test "fails (a parenthetical is never allowed): MERGE (rebased on the latest main)" { fail_paren "MERGE (rebased on the latest main)"; }
@test "fails (a parenthetical is never allowed): APPROVED (after M1 is fixed)" { fail_paren "APPROVED (after M1 is fixed)"; }
@test "fails (a parenthetical is never allowed): MERGE (once S1 lands)" { fail_paren "MERGE (once S1 lands)"; }
@test "fails (a parenthetical is never allowed): MERGE (pending the S1 test)" { fail_paren "MERGE (pending the S1 test)"; }
@test "fails (a parenthetical is never allowed): SAFE (until the race is addressed)" { fail_paren "SAFE (until the race is addressed)"; }
@test "fails (a parenthetical is never allowed): APPROVED (conditional on re-review)" { fail_paren "APPROVED (conditional on re-review)"; }
@test "fails (a parenthetical is never allowed): MERGE (but M1 must be addressed first)" { fail_paren "MERGE (but M1 must be addressed first)"; }
@test "fails (a parenthetical is never allowed): APPROVED (if CI is green)" { fail_paren "APPROVED (if CI is green)"; }
@test "fails (a parenthetical is never allowed): MERGE (not yet)" { fail_paren "MERGE (not yet)"; }
@test "fails (a parenthetical is never allowed): MERGE (no)" { fail_paren "MERGE (no)"; }
@test "fails (a parenthetical is never allowed): MERGE (on hold)" { fail_paren "MERGE (on hold)"; }
@test "fails (a parenthetical is never allowed): MERGE (fix M1)" { fail_paren "MERGE (fix M1)"; }
@test "fails (a parenthetical is never allowed): MERGE (fixes pending)" { fail_paren "MERGE (fixes pending)"; }
@test "fails (a parenthetical is never allowed): MERGE (ok?)" { fail_paren "MERGE (ok?)"; }
@test "fails (a parenthetical is never allowed): MERGE (not ready)" { fail_paren "MERGE (not ready)"; }
@test "fails (a parenthetical is never allowed): MERGE (changes needed)" { fail_paren "MERGE (changes needed)"; }
@test "fails (a parenthetical is never allowed): MERGE (reject)" { fail_paren "MERGE (reject)"; }
@test "fails (a parenthetical is never allowed): SAFE (unsafe on retry)" { fail_paren "SAFE (unsafe on retry)"; }

# a refusal in a non-canonical form must not hide under a quoted or fenced approval
@test "fails (mid-line refusal under a quoted approval): Overall Verdict: CHANGES REQUESTED" { mid_quoted "Overall Verdict: CHANGES REQUESTED"; }
@test "fails (mid-line refusal under a fenced approval): Overall Verdict: CHANGES REQUESTED" { mid_fenced "Overall Verdict: CHANGES REQUESTED"; }
@test "fails (mid-line refusal under a quoted approval): Final verdict: FIX: x" { mid_quoted "Final verdict: FIX: x"; }
@test "fails (mid-line refusal under a fenced approval): Final verdict: FIX: x" { mid_fenced "Final verdict: FIX: x"; }
@test "fails (mid-line refusal under a quoted approval): 1. Verdict: FIX" { mid_quoted "1. Verdict: FIX"; }
@test "fails (mid-line refusal under a fenced approval): 1. Verdict: FIX" { mid_fenced "1. Verdict: FIX"; }
@test "fails (mid-line refusal under a quoted approval): | Verdict: CHANGES |" { mid_quoted "| Verdict: CHANGES |"; }
@test "fails (mid-line refusal under a fenced approval): | Verdict: CHANGES |" { mid_fenced "| Verdict: CHANGES |"; }
@test "fails (mid-line refusal under a quoted approval): **Overall** Verdict: CHANGES REQUESTED" { mid_quoted "**Overall** Verdict: CHANGES REQUESTED"; }
@test "fails (mid-line refusal under a fenced approval): **Overall** Verdict: CHANGES REQUESTED" { mid_fenced "**Overall** Verdict: CHANGES REQUESTED"; }
@test "fails (mid-line refusal under a quoted approval): Overall Verdict : CHANGES REQUESTED" { mid_quoted "Overall Verdict : CHANGES REQUESTED"; }
@test "fails (mid-line refusal under a fenced approval): Overall Verdict : CHANGES REQUESTED" { mid_fenced "Overall Verdict : CHANGES REQUESTED"; }
@test "fails (mid-line refusal under a quoted approval): Verdict : FIX: x" { mid_quoted "Verdict : FIX: x"; }
@test "fails (mid-line refusal under a fenced approval): Verdict : FIX: x" { mid_fenced "Verdict : FIX: x"; }
@test "fails (mid-line refusal under a quoted approval): Overall Verdict: BLOCK" { mid_quoted "Overall Verdict: BLOCK"; }
@test "fails (mid-line refusal under a fenced approval): Overall Verdict: BLOCK" { mid_fenced "Overall Verdict: BLOCK"; }

@test "a mid-line Verdict: line that differs from the approval fails" {
  expect 1 "$(review 'Verdict: MERGE')${NL}Overall Verdict: APPROVED"
}
@test "a bold line equals its plain form (one distinct verdict)" {
  expect 0 "$(review '**Verdict:** MERGE')${NL}Verdict: MERGE"
}
@test "lines differing only in trailing blanks are one verdict" {
  expect 0 "$(review 'Verdict: MERGE  ')${NL}Verdict: MERGE"
}
@test "a quoted approval and the same plain approval are one verdict" {
  expect 0 "$(review '> Verdict: MERGE')${NL}Verdict: MERGE"
}
@test "a Verdict heading and prose above an approving line fail (the word only on verdict lines)" {
  head=$(printf 'Reviewed head: %s\n\n## Verdict\n\nThe verdict is below, after the findings.\n\n' "$SHA")
  expect 1 "$head${NL}Verdict: APPROVED"
}
@test "a Verdict heading above a refusing line fails" {
  head=$(printf 'Reviewed head: %s\n\n## Verdict\n\nThe verdict is below, after the findings.\n\n' "$SHA")
  expect 1 "$head${NL}Verdict: CHANGES REQUESTED"
}
@test "two Verdict lines, the first refusing, fail" {
  expect 1 "$(review 'Verdict: FIX: one item')${NL}Verdict: MERGE"
}
@test "two Verdict lines, the first approving then a refusal, fail (fail closed)" {
  expect 1 "$(review 'Verdict: MERGE')${NL}Verdict: FIX: one item"
}
@test "two different approving Verdict lines fail (more than one distinct line)" {
  expect 1 "$(review 'Verdict: MERGE')${NL}Verdict: APPROVED"
}
@test "the same approving line twice passes" {
  expect 0 "$(review 'Verdict: MERGE')${NL}Verdict: MERGE"
}
@test "a quoted approval above a refusing line fails (blockquote)" {
  expect 1 "$(review '> Verdict: MERGE')${NL}Verdict: CHANGES REQUESTED"
}
@test "a fenced template approval above a refusing line fails" {
  expect 1 "$(review "$FENCE${NL}Verdict: MERGE${NL}$FENCE")${NL}Verdict: FIX: x"
}
@test "a bulleted history approval above a refusing line fails" {
  expect 1 "$(review '- Verdict: MERGE (round 3)')${NL}Verdict: CHANGES REQUESTED"
}
@test "a refusal on the last line with no trailing newline, under a quoted approval, fails" {
  printf 'Reviewed head: %s\n\n> Verdict: MERGE\n\nVerdict: CHANGES REQUESTED' "$SHA" > "$BATS_TEST_TMPDIR/nonl.md"
  run lac "$SHA" "$BATS_TEST_TMPDIR/nonl.md"
  [ "$status" -eq 1 ]
}
@test "no Verdict: line fails" { expect 1 "$(review 'All good, ship it.')"; }
@test "a sha the review does not name fails" { expect 1 "$(review 'Verdict: MERGE')" "$OTHER"; }
@test "a missing file fails (rc 1)" {
  run lac "$SHA" "$BATS_TEST_TMPDIR/absent.md"
  [ "$status" -eq 1 ]
}
@test "a bad sha argument is rc 2" {
  review 'Verdict: MERGE' > "$BATS_TEST_TMPDIR/ok.md"
  run lac notasha "$BATS_TEST_TMPDIR/ok.md"
  [ "$status" -eq 2 ]
}
@test "the evidence line has the file name, sha256 prefix, verdict text and covers sha" {
  review 'Verdict: MERGE' > "$BATS_TEST_TMPDIR/ev.md"
  run lac "$SHA" "$BATS_TEST_TMPDIR/ev.md"
  [ "$status" -eq 0 ]
  [[ $output == *"ev.md"* && $output == *"(sha256 "* && $output == *"Verdict: MERGE"* && $output == *"covers $SHA"* ]]
}
@test "a CRLF review passes and the evidence line has no carriage return" {
  printf 'Reviewed head: %s\r\n\r\nVerdict: APPROVED\r\n' "$SHA" > "$BATS_TEST_TMPDIR/crlf.md"
  run lac "$SHA" "$BATS_TEST_TMPDIR/crlf.md"
  [ "$status" -eq 0 ]
  [[ $output != *$'\r'* ]]
}
@test "a CRLF refusal fails" {
  printf 'Reviewed head: %s\r\n\r\nVerdict: CHANGES REQUESTED\r\n' "$SHA" > "$BATS_TEST_TMPDIR/crlf-no.md"
  run lac "$SHA" "$BATS_TEST_TMPDIR/crlf-no.md"
  [ "$status" -eq 1 ]
}
@test "the evidence text drops a leading quote marker" {
  review '> Verdict: MERGE' > "$BATS_TEST_TMPDIR/quote.md"
  run lac "$SHA" "$BATS_TEST_TMPDIR/quote.md"
  [ "$status" -eq 0 ]
  [[ $output == *'"Verdict: MERGE"'* ]]
}

# ---- where a review file is looked for: a path, or a bare name under LAND_ASK_REVIEWS_DIR ----

@test "LAND_ASK_REVIEWS_DIR set: a bare review name resolves under it" {
  mkdir -p "$BATS_TEST_TMPDIR/reviews"
  review 'Verdict: MERGE' > "$BATS_TEST_TMPDIR/reviews/round1.md"
  export LAND_ASK_REVIEWS_DIR=$BATS_TEST_TMPDIR/reviews
  run lac "$SHA" round1.md
  [ "$status" -eq 0 ]
  [[ $output == *"round1.md"* && $output == *"covers $SHA"* ]]
}
@test "LAND_ASK_REVIEWS_DIR set: a bare name that is not there is no such review file" {
  mkdir -p "$BATS_TEST_TMPDIR/reviews"
  export LAND_ASK_REVIEWS_DIR=$BATS_TEST_TMPDIR/reviews
  run lac "$SHA" absent.md
  [ "$status" -eq 1 ]
  [[ $output == *"FAIL: absent.md: no such review file"* ]]
  [[ $output != *"unset or empty"* ]]
}
@test "LAND_ASK_REVIEWS_DIR unset: a bare review name is refused and the message names the variable" {
  mkdir -p "$BATS_TEST_TMPDIR/reviews"
  review 'Verdict: MERGE' > "$BATS_TEST_TMPDIR/reviews/round1.md"
  mkdir -p "$BATS_TEST_TMPDIR/empty-cwd"
  cd "$BATS_TEST_TMPDIR/empty-cwd"
  run lac "$SHA" round1.md
  [ "$status" -eq 1 ]
  [[ $output == *"LAND_ASK_REVIEWS_DIR"* && $output == *"FAIL: round1.md"* ]]
  [[ $output != review:* ]]
}
@test "LAND_ASK_REVIEWS_DIR empty: a bare review name is refused and the message names the variable" {
  mkdir -p "$BATS_TEST_TMPDIR/reviews"
  review 'Verdict: MERGE' > "$BATS_TEST_TMPDIR/reviews/round1.md"
  mkdir -p "$BATS_TEST_TMPDIR/empty-cwd"
  cd "$BATS_TEST_TMPDIR/empty-cwd"
  export LAND_ASK_REVIEWS_DIR=
  run lac "$SHA" round1.md
  [ "$status" -eq 1 ]
  [[ $output == *"LAND_ASK_REVIEWS_DIR"* && $output == *"FAIL: round1.md"* ]]
}
@test "LAND_ASK_REVIEWS_DIR unset: an existing path still works" {
  review 'Verdict: MERGE' > "$BATS_TEST_TMPDIR/direct.md"
  run lac "$SHA" "$BATS_TEST_TMPDIR/direct.md"
  [ "$status" -eq 0 ]
  [[ $output == review:* ]]
}
@test "LAND_ASK_REVIEWS_DIR set: an existing file is read as given, not looked up under the directory" {
  mkdir -p "$BATS_TEST_TMPDIR/reviews" "$BATS_TEST_TMPDIR/own"
  review 'Verdict: FIX: in the directory' > "$BATS_TEST_TMPDIR/reviews/same.md"
  review 'Verdict: MERGE' > "$BATS_TEST_TMPDIR/own/same.md"
  export LAND_ASK_REVIEWS_DIR=$BATS_TEST_TMPDIR/reviews
  run lac "$SHA" "$BATS_TEST_TMPDIR/own/same.md"
  [ "$status" -eq 0 ]
  [[ $output == *'"Verdict: MERGE"'* ]]
}
@test "LAND_ASK_REVIEWS_DIR set: a relative name that is a file in the working directory is read as given" {
  mkdir -p "$BATS_TEST_TMPDIR/reviews" "$BATS_TEST_TMPDIR/cwd"
  review 'Verdict: MERGE' > "$BATS_TEST_TMPDIR/cwd/here.md"
  export LAND_ASK_REVIEWS_DIR=$BATS_TEST_TMPDIR/reviews
  cd "$BATS_TEST_TMPDIR/cwd"
  run lac "$SHA" here.md
  [ "$status" -eq 0 ]
}
@test "LAND_ASK_REVIEWS_DIR is read for every review: one found, one missing, fails" {
  mkdir -p "$BATS_TEST_TMPDIR/reviews"
  review 'Verdict: MERGE' > "$BATS_TEST_TMPDIR/reviews/round1.md"
  export LAND_ASK_REVIEWS_DIR=$BATS_TEST_TMPDIR/reviews
  run lac "$SHA" round1.md round2.md
  [ "$status" -eq 1 ]
  [[ $output == *"FAIL: round2.md: no such review file"* ]]
}

# ---- the bash guard ----

@test "bash guard: a bash older than 4 exits 2 with a message naming bash 4, before anything else runs" {
  run env LAND_ASK_BASH_MAJOR=3 bash "$SCRIPT" "$SHA" "$MREV"
  [ "$status" -eq 2 ]
  [[ $output == *"needs bash 4 or newer"* ]]
  [[ $output != *review:* ]]
  run env LAND_ASK_BASH_MAJOR=3 bash "$SCRIPT" notasha
  [ "$status" -eq 2 ]
  [[ $output == *"needs bash 4 or newer"* ]]
  run env LAND_ASK_BASH_MAJOR=2 bash "$SCRIPT" --mutants-only "$SHA" "$spec" "$la"
  [ "$status" -eq 2 ]
  [[ $output == *"needs bash 4 or newer"* ]]
}
@test "bash guard: LAND_ASK_BASH_MAJOR can make the check stricter, never looser" {
  run env LAND_ASK_BASH_MAJOR=0 bash "$SCRIPT" "$SHA" "$MREV"
  [ "$status" -eq 2 ]
  run env LAND_ASK_BASH_MAJOR=99 bash "$SCRIPT" "$SHA" "$MREV"
  [ "$status" -eq 0 ]
  run env LAND_ASK_BASH_MAJOR=junk bash "$SCRIPT" "$SHA" "$MREV"
  [ "$status" -eq 0 ]
  run env 'LAND_ASK_BASH_MAJOR=3; true' bash "$SCRIPT" "$SHA" "$MREV"
  [ "$status" -eq 0 ]
  run env LAND_ASK_BASH_MAJOR=4 bash "$SCRIPT" "$SHA" "$MREV"
  [ "$status" -eq 0 ]
}
@test "bash guard: the real stock bash 3.2, when there is one, exits 2 with the message" {
  [ "$(/bin/bash -c 'echo "${BASH_VERSINFO[0]}"')" -lt 4 ] || skip "/bin/bash is not bash 3 here"
  run /bin/bash "$SCRIPT" "$SHA" "$MREV"
  [ "$status" -eq 2 ]
  [[ $output == *"needs bash 4 or newer"* ]]
}

# ---- mutant evidence: --mutants SPEC LOG... and --no-mutants REASON ----

@test "mutants: one all log passes and the evidence line has the totals" {
  mw 0 "mutants: $spec 5/5 killed in 1 log(s)" --mutants "$spec" "$la"
}
@test "mutants: two slices summing to the count pass" {
  mw 0 "mutants: $spec 5/5 killed in 2 log(s)" --mutants "$spec" "$s1" "$s2"
}
@test "mutants: slices in either order pass" {
  mw 0 "in 2 log(s)" --mutants "$spec" "$s2" "$s1"
}
@test "mutants: a missing log fails" {
  mw 1 "mutants: no such log" --mutants "$spec" "$BATS_TEST_TMPDIR/absent.log"
}
@test "mutants: a zero count (M = 0) fails" {
  mlog "$BATS_TEST_TMPDIR/zero.log" all 0 0
  mw 1 "mutants: zero mutants" --mutants "$spec" "$BATS_TEST_TMPDIR/zero.log"
}
@test "mutants: a wrong sha fails" {
  mlog "$BATS_TEST_TMPDIR/wrong.log" all 5 5 "$OTHER"
  mw 1 "mutants: head" --mutants "$spec" "$BATS_TEST_TMPDIR/wrong.log"
}
@test "mutants: a log without the header fails" {
  printf 'hello\nall 5 mutants killed\nmutants rc=0\n' > "$BATS_TEST_TMPDIR/nohdr.log"
  mw 1 "mutants: header" --mutants "$spec" "$BATS_TEST_TMPDIR/nohdr.log"
}
@test "mutants: a missing slice (2/3) fails" {
  mlog "$BATS_TEST_TMPDIR/a1.log" 1/3 6 2
  mlog "$BATS_TEST_TMPDIR/a3.log" 3/3 6 4
  mw 1 "mutants: missing slice" --mutants "$spec" "$BATS_TEST_TMPDIR/a1.log" "$BATS_TEST_TMPDIR/a3.log"
}
@test "mutants: only one of two slices fails" {
  mw 1 "mutants: missing slice" --mutants "$spec" "$s1"
}
@test "mutants: a duplicate slice fails" {
  mw 1 "mutants: duplicate slice" --mutants "$spec" "$s1" "$s1" "$s2"
}
@test "mutants: slices of different N fail" {
  mlog "$BATS_TEST_TMPDIR/b2.log" 2/3 6 2
  mlog "$BATS_TEST_TMPDIR/a3.log" 3/3 6 4
  mw 1 "mutants: mixed" --mutants "$spec" "$s1" "$BATS_TEST_TMPDIR/b2.log" "$BATS_TEST_TMPDIR/a3.log"
}
@test "mutants: an all log beside a slice fails" {
  mw 1 "mutants: mixed" --mutants "$spec" "$la" "$s1"
}
@test "mutants: two all logs fail" {
  mw 1 "mutants: duplicate slice" --mutants "$spec" "$la" "$la"
}
@test "mutants: a survivor fails" {
  mlog "$BATS_TEST_TMPDIR/surv.log" all 5 5 "$SHA" 0 '  SURVIVED     m2'
  mw 1 "mutants: bad mutant status" --mutants "$spec" "$BATS_TEST_TMPDIR/surv.log"
}
@test "mutants: mutate's failure summary line fails" {
  mlog "$BATS_TEST_TMPDIR/surv2.log" all 5 5 "$SHA" 0 '  a mutant survived, timed out, did not apply or was invalid'
  mw 1 "mutants: bad mutant status" --mutants "$spec" "$BATS_TEST_TMPDIR/surv2.log"
}
@test "mutants: mutate's failure summary line with a slice tag fails" {
  mlog "$BATS_TEST_TMPDIR/surv2b.log" all 5 5 "$SHA" 0 '  slice 1/2: a mutant survived, timed out, did not apply or was invalid'
  mw 1 "mutants: bad mutant status" --mutants "$spec" "$BATS_TEST_TMPDIR/surv2b.log"
}
@test "mutants: a TIMEOUT line fails" {
  mlog "$BATS_TEST_TMPDIR/to.log" all 5 5 "$SHA" 0 '  TIMEOUT      x (900 s)'
  mw 1 "mutants: bad mutant status" --mutants "$spec" "$BATS_TEST_TMPDIR/to.log"
}
@test "mutants: an INVALID line fails" {
  mlog "$BATS_TEST_TMPDIR/inv.log" all 5 5 "$SHA" 0 '  INVALID      x'
  mw 1 "mutants: bad mutant status" --mutants "$spec" "$BATS_TEST_TMPDIR/inv.log"
}
@test "mutants: a NOT APPLIED line fails" {
  mlog "$BATS_TEST_TMPDIR/na.log" all 5 5 "$SHA" 0 '  NOT APPLIED  x (old text found 0 times)'
  mw 1 "mutants: bad mutant status" --mutants "$spec" "$BATS_TEST_TMPDIR/na.log"
}
@test "mutants: killed mutants whose names say reported or survived pass" {
  printf 'mutants head=%s spec=%s slice=all count=3\nmutants start=1000\n  killed       send failure reported as success  [by: t1]\n  killed       a survived count dropped\n  killed       m3\n  all 3 mutants killed\nmutants end=1030 run_secs=30\nmutants rc=0\n' "$SHA" "$spec" > "$BATS_TEST_TMPDIR/names.log"
  mw 0 "mutants: $spec 3/3 killed" --mutants "$spec" "$BATS_TEST_TMPDIR/names.log"
}
@test "mutants: a count mismatch (sum of M != C) fails" {
  mlog "$BATS_TEST_TMPDIR/cnt.log" all 5 4
  mw 1 "mutants: killed total" --mutants "$spec" "$BATS_TEST_TMPDIR/cnt.log"
}
@test "mutants: logs with different counts fail" {
  mlog "$BATS_TEST_TMPDIR/c1.log" 1/2 5 3
  mlog "$BATS_TEST_TMPDIR/c2.log" 2/2 6 2
  mw 1 "mutants: count" --mutants "$spec" "$BATS_TEST_TMPDIR/c1.log" "$BATS_TEST_TMPDIR/c2.log"
}
@test "mutants: rc != 0 fails" {
  mlog "$BATS_TEST_TMPDIR/rc1.log" all 5 5 "$SHA" 1
  mw 1 "mutants: rc" --mutants "$spec" "$BATS_TEST_TMPDIR/rc1.log"
}
@test "mutants: a log with no summary and no rc line fails" {
  printf 'mutants head=%s spec=%s slice=all count=5\nmutants start=1000\n  killed       m1\n' "$SHA" "$spec" > "$BATS_TEST_TMPDIR/trunc.log"
  mw 1 "mutants: summary" --mutants "$spec" "$BATS_TEST_TMPDIR/trunc.log"
}
@test "mutants: a summary whose slice differs from the header fails" {
  printf 'mutants head=%s spec=%s slice=all count=5\nmutants start=1000\n  killed       m1\n  killed       m2\n  killed       m3\n  slice 1/2: all 3 mutants killed\nmutants end=1030 run_secs=30\nmutants rc=0\n' "$SHA" "$spec" > "$BATS_TEST_TMPDIR/slsum.log"
  mw 1 "mutants: summary" --mutants "$spec" "$BATS_TEST_TMPDIR/slsum.log"
}
@test "mutants: a different spec fails" {
  mw 1 "mutants: spec" --mutants other.json "$la"
}
@test "mutants: no log at all is usage (rc 2)" {
  mw 2 "usage" --mutants "$spec"
}
@test "mutants: no spec at all is usage (rc 2)" {
  mw 2 "usage" --mutants
}
@test "no-mutants: an empty reason fails" {
  mw 1 "mutants: ruling" --no-mutants ""
}
@test "no-mutants: a reason without a ruling id fails" {
  mw 1 "mutants: ruling" --no-mutants "owner said skip it"
}
@test "no-mutants: a malformed ruling id fails" {
  mw 1 "mutants: ruling" --no-mutants "R-12 no at-sign"
}
@test "no-mutants: a ruling id passes and is echoed" {
  mw 0 "mutants: skipped (R-12@3 docs only)" --no-mutants "R-12@3 docs only"
}
@test "mutants together with no-mutants is usage (rc 2)" {
  mw 2 "usage" --mutants "$spec" "$la" --no-mutants "R-1@1 x"
}
@test "no-mutants together with mutants is usage (rc 2)" {
  mw 2 "usage" --no-mutants "R-1@1 x" --mutants "$spec" "$la"
}
@test "no mutant option keeps today's output (no mutants text)" {
  run lac "$SHA" "$MREV"
  [ "$status" -eq 0 ]
  [[ $output != *mutants* ]]
}
@test "a review failure still fails with the mutant options absent" {
  run lac "$SHA" "$BATS_TEST_TMPDIR/absent-review.md" "$MREV"
  [ "$status" -eq 1 ]
}
@test "mutants: one good log and one missing log still fails" {
  mw 1 "mutants: no such log" --mutants "$spec" "$la" "$BATS_TEST_TMPDIR/nonexistent-extra.log"
}

# ---- malformed logs and the digit limits, the bitc trailer, the no-mutants reason ----

@test "mutants: a hollow log (summary, no killed lines) fails" {
  printf 'mutants head=%s spec=%s slice=all count=5\nmutants start=1000\n  all 5 mutants killed\nmutants end=1030 run_secs=30\nmutants rc=0\n' "$SHA" "$spec" > "$BATS_TEST_TMPDIR/hollow.log"
  mw 1 "mutants: killed lines" --mutants "$spec" "$BATS_TEST_TMPDIR/hollow.log"
}
@test "mutants: 2 killed lines under a summary of 3 fails" {
  printf 'mutants head=%s spec=%s slice=all count=3\nmutants start=1000\n  killed       a\n  killed       b\n  all 3 mutants killed\nmutants end=1030 run_secs=30\nmutants rc=0\n' "$SHA" "$spec" > "$BATS_TEST_TMPDIR/fewkilled.log"
  mw 1 "mutants: killed lines" --mutants "$spec" "$BATS_TEST_TMPDIR/fewkilled.log"
}
@test "mutants: a forged 8-digit N is a malformed header" {
  printf 'mutants head=%s spec=%s slice=1/99999999 count=5\nmutants start=1000\n  killed       a\n  slice 1/99999999: all 1 mutants killed\nmutants end=1030 run_secs=30\nmutants rc=0\n' "$SHA" "$spec" > "$BATS_TEST_TMPDIR/forgedn.log"
  mw 1 "mutants: header line missing or malformed" --mutants "$spec" "$BATS_TEST_TMPDIR/forgedn.log"
}
@test "mutants: a 5-digit count is a malformed header" {
  printf 'mutants head=%s spec=%s slice=all count=12345\nmutants start=1000\n  killed       a\n  all 1 mutants killed\nmutants end=1030 run_secs=30\nmutants rc=0\n' "$SHA" "$spec" > "$BATS_TEST_TMPDIR/forgedc.log"
  mw 1 "mutants: header line missing or malformed" --mutants "$spec" "$BATS_TEST_TMPDIR/forgedc.log"
}
@test "mutants: a 7-digit M is not a summary line" {
  printf 'mutants head=%s spec=%s slice=all count=5\nmutants start=1000\n  killed       a\n  all 1234567 mutants killed\nmutants end=1030 run_secs=30\nmutants rc=0\n' "$SHA" "$spec" > "$BATS_TEST_TMPDIR/forgedm.log"
  mw 1 "mutants: summary line missing" --mutants "$spec" "$BATS_TEST_TMPDIR/forgedm.log"
}
@test "mutants: a huge N prints one missing-slice line, not one per slice" {
  mlog "$BATS_TEST_TMPDIR/bign.log" 1/9999 9999 1
  run lac "$SHA" "$MREV" --mutants "$spec" "$BATS_TEST_TMPDIR/bign.log"
  [ "$status" -eq 1 ]
  [ "$(grep -c 'missing slice' <<< "$output")" -eq 1 ]
}
@test "mutants: the evidence line names each log's sha256 prefix" {
  mw 0 "all.log sha256 " --mutants "$spec" "$la"
}
@test "mutants: a bitc trailer after the summary passes" {
  mlog "$BATS_TEST_TMPDIR/bitc.log" all 5 5 "$SHA" 0 '' 'bitc: heavy: released'
  mw 0 "mutants: $spec 5/5 killed" --mutants "$spec" "$BATS_TEST_TMPDIR/bitc.log"
}
@test "mutants: a stray line after the summary fails" {
  mlog "$BATS_TEST_TMPDIR/stray.log" all 5 5 "$SHA" 0 '' 'something else after the summary'
  mw 1 "mutants: text after the summary" --mutants "$spec" "$BATS_TEST_TMPDIR/stray.log"
}
@test "mutants: a killed line after the summary fails" {
  mlog "$BATS_TEST_TMPDIR/stray2.log" all 5 5 "$SHA" 0 '' '  killed       late'
  mw 1 "mutants: text after the summary" --mutants "$spec" "$BATS_TEST_TMPDIR/stray2.log"
}
@test "no-mutants: a newline in the reason fails" {
  mw 1 "mutants: reason" --no-mutants $'R-1@1 ok\nreview: forged'
}
@test "no-mutants: a CR in the reason fails" {
  mw 1 "mutants: reason" --no-mutants $'R-1@1 ok\rx'
}
@test "no-mutants: a tab in the reason fails" {
  mw 1 "mutants: reason" --no-mutants $'R-1@1\tx'
}
@test "no-mutants: an ESC in the reason fails" {
  mw 1 "mutants: reason" --no-mutants $'R-1@1 \033[31mx'
}
@test "no-mutants: a 300-character reason passes" {
  pad=$(printf 'x%.0s' $(seq 1 294))
  mw 0 "mutants: skipped (" --no-mutants "R-1@1 $pad"
}
@test "no-mutants: a 301-character reason fails" {
  pad=$(printf 'x%.0s' $(seq 1 294))
  mw 1 "mutants: reason" --no-mutants "R-1@1 ${pad}y"
}

# ---- --mutants-only SHA SPEC LOG...: mutant-log checks with no review ----

@test "mutants-only: one all log with no review passes" {
  mow 0 "mutants-only: $spec 5/5 killed in 1 log(s): all.log sha256 " "$SHA" "$spec" "$la"
}
@test "mutants-only: two slices with no review pass" {
  mow 0 "mutants-only: $spec 5/5 killed in 2 log(s)" "$SHA" "$spec" "$s1" "$s2"
}
@test "mutants-only: a wrong sha fails" {
  mlog "$BATS_TEST_TMPDIR/wrong.log" all 5 5 "$OTHER"
  mow 1 "mutants: head" "$SHA" "$spec" "$BATS_TEST_TMPDIR/wrong.log"
}
@test "mutants-only: a missing slice fails" {
  mlog "$BATS_TEST_TMPDIR/a1.log" 1/3 6 2
  mlog "$BATS_TEST_TMPDIR/a3.log" 3/3 6 4
  mow 1 "mutants: missing slice" "$SHA" "$spec" "$BATS_TEST_TMPDIR/a1.log" "$BATS_TEST_TMPDIR/a3.log"
}
@test "mutants-only: a SURVIVED line fails" {
  mlog "$BATS_TEST_TMPDIR/surv.log" all 5 5 "$SHA" 0 '  SURVIVED     m2'
  mow 1 "mutants: bad mutant status" "$SHA" "$spec" "$BATS_TEST_TMPDIR/surv.log"
}
@test "mutants-only: mutants rc=1 fails" {
  mlog "$BATS_TEST_TMPDIR/rc1.log" all 5 5 "$SHA" 1
  mow 1 "mutants: rc" "$SHA" "$spec" "$BATS_TEST_TMPDIR/rc1.log"
}
@test "mutants-only: a different spec fails" {
  mow 1 "mutants: spec" "$SHA" other.json "$la"
}
@test "mutants-only: a stray line after the summary fails" {
  mlog "$BATS_TEST_TMPDIR/stray.log" all 5 5 "$SHA" 0 '' 'something else after the summary'
  mow 1 "mutants: text after the summary" "$SHA" "$spec" "$BATS_TEST_TMPDIR/stray.log"
}
@test "mutants-only: a bitc trailer passes" {
  mlog "$BATS_TEST_TMPDIR/bitc.log" all 5 5 "$SHA" 0 '' 'bitc: heavy: released'
  mow 0 "mutants-only: $spec 5/5 killed" "$SHA" "$spec" "$BATS_TEST_TMPDIR/bitc.log"
}
@test "mutants-only: SHA and one more argument, no LOG given, is usage (rc 2)" {
  mow 2 "usage" "$SHA" "$MREV"
}
@test "mutants-only: combined with --mutants is usage (rc 2)" {
  mow 2 "usage" "$SHA" --mutants "$spec" "$la"
}
@test "mutants-only: --mutants among the logs is usage (rc 2)" {
  mow 2 "usage" "$SHA" "$spec" "$la" --mutants "$spec" "$la"
}
@test "mutants-only: combined with --no-mutants is usage (rc 2)" {
  mow 2 "usage" "$SHA" "$spec" "$la" --no-mutants "R-1@1 x"
}
@test "mutants-only: --no-mutants first is usage (rc 2)" {
  mow 2 "usage" "$SHA" --no-mutants "R-1@1 x"
}
@test "mutants-only: no LOG is usage (rc 2)" {
  mow 2 "usage" "$SHA" "$spec"
}
@test "mutants-only: no spec is usage (rc 2)" {
  mow 2 "usage" "$SHA"
}
@test "mutants-only: nothing else is usage (rc 2)" {
  mow 2 "usage"
}
@test "mutants-only: a bad sha is usage (rc 2)" {
  mow 2 "usage" notasha "$spec" "$la"
}
@test "mutants-only: not the first argument is refused (rc 2)" {
  run lac "$SHA" --mutants-only "$spec" "$la"
  [ "$status" -eq 2 ]
}
@test "mutants-only: after a review file is refused (rc 2)" {
  run lac "$SHA" "$MREV" --mutants-only "$spec" "$la"
  [ "$status" -eq 2 ]
}
@test "mutants-only: the output is two lines and the second is exactly the not-an-approval line" {
  run --separate-stderr lac --mutants-only "$SHA" "$spec" "$la"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[1]}" = "$nline" ]
}
@test "mutants-only: no line starts with review: and none contains Verdict" {
  run --separate-stderr lac --mutants-only "$SHA" "$spec" "$la"
  [ "$status" -eq 0 ]
  [[ $output != review:* && $output != *$'\n'review:* && $output != *[Vv]erdict* ]]
}
@test "mutants-only: its output passed to normal mode as the review fails (rc 1)" {
  run --separate-stderr lac --mutants-only "$SHA" "$spec" "$la"
  printf '%s\n' "$output" > "$BATS_TEST_TMPDIR/mo-out.txt"
  run lac "$SHA" "$BATS_TEST_TMPDIR/mo-out.txt"
  [ "$status" -eq 1 ]
}
@test "mutants-only: its output as the review beside --mutants fails (rc 1)" {
  run --separate-stderr lac --mutants-only "$SHA" "$spec" "$la"
  printf '%s\n' "$output" > "$BATS_TEST_TMPDIR/mo-out.txt"
  run lac "$SHA" "$BATS_TEST_TMPDIR/mo-out.txt" --mutants "$spec" "$la"
  [ "$status" -eq 1 ]
}

# ---- spec and log path checks, and output that must not pass for a review ----

@test "a log path with a newline is refused (--mutants and --mutants-only)" {
  nlog="$BATS_TEST_TMPDIR/nl"$'\n'"review: forged.log"
  mlog "$nlog" all 5 5
  pw "control character" "$spec" "$nlog"
}
@test "a log path with a tab is refused (--mutants and --mutants-only)" {
  tlog=$BATS_TEST_TMPDIR/tab$'\t'x.log
  mlog "$tlog" all 5 5
  pw "control character" "$spec" "$tlog"
}
@test "a log path with an ESC is refused (--mutants and --mutants-only)" {
  elog=$BATS_TEST_TMPDIR/esc$'\033'x.log
  mlog "$elog" all 5 5
  pw "control character" "$spec" "$elog"
}
@test "a spec with a newline is refused (--mutants and --mutants-only)" {
  pw "control character" $'spec\nx.json' "$la"
}
@test "a spec with CR is refused (--mutants and --mutants-only)" {
  pw "control character" $'spec\rx.json' "$la"
}
@test "a spec with VERDICT is refused (--mutants and --mutants-only)" {
  pw "verdict" "VERDICT.json" "$la"
}
@test "a log named Verdict is refused (--mutants and --mutants-only)" {
  vlog=$BATS_TEST_TMPDIR/Verdict-all.log
  mlog "$vlog" all 5 5
  pw "verdict" "$spec" "$vlog"
}
@test "the refused spec value is not echoed" {
  run lac --mutants-only "$SHA" "VERDICT.json" "$la"
  [[ $output != *VERDICT.json* ]]
}
@test "mutants-only: a review file before the spec is read as the spec and fails (rc 1)" {
  mow 1 "mutants: " "$SHA" "$MREV" "$spec" "$la"
}
@test "mutants-only output with the head sha prepended is refused by the verdict rule (rc 1)" {
  run --separate-stderr lac --mutants-only "$SHA" "$spec" "$la"
  printf 'Head: %s\n%s\n' "$SHA" "$output" > "$BATS_TEST_TMPDIR/mo-out.txt"
  run lac "$SHA" "$BATS_TEST_TMPDIR/mo-out.txt"
  [ "$status" -eq 1 ]
  [[ $output == *"verdict text"* ]]
}
@test "the same with --mutants is refused by the verdict rule (rc 1)" {
  run --separate-stderr lac --mutants-only "$SHA" "$spec" "$la"
  printf 'Head: %s\n%s\n' "$SHA" "$output" > "$BATS_TEST_TMPDIR/mo-out.txt"
  run lac "$SHA" "$BATS_TEST_TMPDIR/mo-out.txt" --mutants "$spec" "$la"
  [ "$status" -eq 1 ]
  [[ $output == *"verdict text"* ]]
}
@test "mutants-only: no verdict text in any case" {
  run --separate-stderr lac --mutants-only "$SHA" "$spec" "$la"
  lc_out=${output,,}
  [[ $lc_out != *verdict* ]]
}

# ---- run timing: "mutants start=N" on line 2, "mutants end=E run_secs=R" right before rc, R = E - N ----

@test "timing: a log with no start line fails (one FAIL line, --mutants and --mutants-only)" {
  NOSTART=1 mlog "$BATS_TEST_TMPDIR/t-nostart.log" all 5 5
  onefail "start line" "$spec" "$BATS_TEST_TMPDIR/t-nostart.log"
}
@test "timing: a start line that is not line 2 fails (one FAIL line, --mutants and --mutants-only)" {
  STARTLATE=1 mlog "$BATS_TEST_TMPDIR/t-startlate.log" all 5 5
  onefail "start line" "$spec" "$BATS_TEST_TMPDIR/t-startlate.log"
}
@test "timing: two start lines fail (one FAIL line, --mutants and --mutants-only)" {
  TWOSTART=1 mlog "$BATS_TEST_TMPDIR/t-twostart.log" all 5 5
  onefail "start line" "$spec" "$BATS_TEST_TMPDIR/t-twostart.log"
}
@test "timing: a log with no end line fails (one FAIL line, --mutants and --mutants-only)" {
  NOEND=1 mlog "$BATS_TEST_TMPDIR/t-noend.log" all 5 5
  onefail "end line" "$spec" "$BATS_TEST_TMPDIR/t-noend.log"
}
@test "timing: two end lines fail (one FAIL line, --mutants and --mutants-only)" {
  TWOEND=1 mlog "$BATS_TEST_TMPDIR/t-twoend.log" all 5 5
  onefail "end line" "$spec" "$BATS_TEST_TMPDIR/t-twoend.log"
}
@test "timing: an end line not immediately before the rc line fails (one FAIL line, --mutants and --mutants-only)" {
  ENDEARLY=1 mlog "$BATS_TEST_TMPDIR/t-endearly.log" all 5 5 "$SHA" 0 '' 'bitc: heavy: released'
  onefail "end line" "$spec" "$BATS_TEST_TMPDIR/t-endearly.log"
}
@test "timing: run_secs that is not end minus start fails (one FAIL line, --mutants and --mutants-only)" {
  MR=7 mlog "$BATS_TEST_TMPDIR/t-badr.log" all 5 5
  onefail "run_secs" "$spec" "$BATS_TEST_TMPDIR/t-badr.log"
}
@test "timing: an end before the start fails (one FAIL line, --mutants and --mutants-only)" {
  MS=2000 ME=1000 MR=0 mlog "$BATS_TEST_TMPDIR/t-eltn.log" all 5 5
  onefail "is before start" "$spec" "$BATS_TEST_TMPDIR/t-eltn.log"
}
@test "timing: a non-digit start value fails (one FAIL line, --mutants and --mutants-only)" {
  MS=12x MR=0 mlog "$BATS_TEST_TMPDIR/t-nd1.log" all 5 5
  onefail "start line malformed" "$spec" "$BATS_TEST_TMPDIR/t-nd1.log"
}
@test "timing: a non-digit end value fails (one FAIL line, --mutants and --mutants-only)" {
  ME=1x MR=0 mlog "$BATS_TEST_TMPDIR/t-nd2.log" all 5 5
  onefail "end line malformed" "$spec" "$BATS_TEST_TMPDIR/t-nd2.log"
}
@test "timing: a non-digit run_secs value fails (one FAIL line, --mutants and --mutants-only)" {
  MR=3x mlog "$BATS_TEST_TMPDIR/t-nd3.log" all 5 5
  onefail "end line malformed" "$spec" "$BATS_TEST_TMPDIR/t-nd3.log"
}
@test "timing: an 11-digit start value fails (one FAIL line, --mutants and --mutants-only)" {
  MS=12345678901 ME=12345678931 MR=30 mlog "$BATS_TEST_TMPDIR/t-long.log" all 5 5
  onefail "start line malformed" "$spec" "$BATS_TEST_TMPDIR/t-long.log"
}
@test "timing: an old-format log (no start, no end) is refused (one FAIL line, --mutants and --mutants-only)" {
  NOSTART=1 NOEND=1 mlog "$BATS_TEST_TMPDIR/t-old.log" all 5 5
  onefail "start line" "$spec" "$BATS_TEST_TMPDIR/t-old.log"
}
@test "timing: old-format slice logs are refused" {
  NOSTART=1 NOEND=1 mlog "$BATS_TEST_TMPDIR/t-old1.log" 1/2 5 3
  NOSTART=1 NOEND=1 mlog "$BATS_TEST_TMPDIR/t-old2.log" 2/2 5 2
  mw 1 "start line" --mutants "$spec" "$BATS_TEST_TMPDIR/t-old1.log" "$BATS_TEST_TMPDIR/t-old2.log"
}
@test "timing: a new-format log passes and the evidence line shows run 30s" {
  mw 0 " run 30s" --mutants "$spec" "$la"
}
@test "timing: each log's own run time is on the evidence line (run 10s)" {
  MS=1000 ME=1010 mlog "$BATS_TEST_TMPDIR/u1.log" 1/2 5 3
  MS=1000 ME=1040 mlog "$BATS_TEST_TMPDIR/u2.log" 2/2 5 2
  mw 0 " run 10s;" --mutants "$spec" "$BATS_TEST_TMPDIR/u1.log" "$BATS_TEST_TMPDIR/u2.log"
}
@test "timing: each log's own run time is on the evidence line (run 40s)" {
  MS=1000 ME=1010 mlog "$BATS_TEST_TMPDIR/u1.log" 1/2 5 3
  MS=1000 ME=1040 mlog "$BATS_TEST_TMPDIR/u2.log" 2/2 5 2
  mw 0 " run 40s" --mutants "$spec" "$BATS_TEST_TMPDIR/u1.log" "$BATS_TEST_TMPDIR/u2.log"
}
@test "timing: a run of 0 seconds passes" {
  MS=1000 ME=1000 mlog "$BATS_TEST_TMPDIR/t-zero.log" all 5 5
  mw 0 " run 0s" --mutants "$spec" "$BATS_TEST_TMPDIR/t-zero.log"
}
@test "mutants-only: a new-format log passes and the evidence line shows run 30s" {
  mow 0 " run 30s" "$SHA" "$spec" "$la"
}
@test "mutants-only: an old-format log is refused" {
  NOSTART=1 NOEND=1 mlog "$BATS_TEST_TMPDIR/t-old.log" all 5 5
  mow 1 "start line" "$SHA" "$spec" "$BATS_TEST_TMPDIR/t-old.log"
}
@test "timing: a bitc trailer between the summary and the end line passes" {
  mlog "$BATS_TEST_TMPDIR/t-bitc2.log" all 5 5 "$SHA" 0 '' 'bitc: heavy: released'
  mw 0 " run 30s" --mutants "$spec" "$BATS_TEST_TMPDIR/t-bitc2.log"
}

# ---- bitc lines may sit between the header and the start line (stderr of the heavy slot) ----

@test "timing: one bitc line before the start line passes" {
  PRE='bitc: reaped orphaned heavy job j1 (supervisor died)' mlog "$BATS_TEST_TMPDIR/p1.log" all 5 5
  mw 0 " run 30s" --mutants "$spec" "$BATS_TEST_TMPDIR/p1.log"
}
@test "timing: two bitc lines before the start line pass" {
  PRE=$'bitc: waiting for the heavy slot\nbitc: reaped orphaned heavy job j1 (supervisor died)' mlog "$BATS_TEST_TMPDIR/p2.log" all 5 5
  mw 0 " run 30s" --mutants "$spec" "$BATS_TEST_TMPDIR/p2.log"
}
@test "mutants-only: two bitc lines before the start line pass" {
  PRE=$'bitc: waiting for the heavy slot\nbitc: reaped orphaned heavy job j1 (supervisor died)' mlog "$BATS_TEST_TMPDIR/p2.log" all 5 5
  mow 0 " run 30s" "$SHA" "$spec" "$BATS_TEST_TMPDIR/p2.log"
}
@test "timing: a non-bitc line before the start line fails (one FAIL line, --mutants and --mutants-only)" {
  PRE='something else' mlog "$BATS_TEST_TMPDIR/p3.log" all 5 5
  onefail "start line" "$spec" "$BATS_TEST_TMPDIR/p3.log"
}
@test "timing: a bitc line then a non-bitc line before the start line fails (one FAIL line, --mutants and --mutants-only)" {
  PRE=$'bitc: ok\nsomething else' mlog "$BATS_TEST_TMPDIR/p4.log" all 5 5
  onefail "start line" "$spec" "$BATS_TEST_TMPDIR/p4.log"
}
@test "timing: a second start line after a bitc line fails (one FAIL line, --mutants and --mutants-only)" {
  PRE='bitc: ok' TWOSTART=1 mlog "$BATS_TEST_TMPDIR/p5.log" all 5 5
  onefail "start line" "$spec" "$BATS_TEST_TMPDIR/p5.log"
}
@test "timing: a bitc line, then a start line after the killed lines, fails (one FAIL line, --mutants and --mutants-only)" {
  PRE='bitc: ok' STARTLATE=1 mlog "$BATS_TEST_TMPDIR/p6.log" all 5 5
  onefail "start line" "$spec" "$BATS_TEST_TMPDIR/p6.log"
}
@test "the C1 refusal text says it is a control character or a 0x80-0x9f byte (--mutants and --mutants-only)" {
  pw "control character or a byte in 0x80-0x9f" $'sp\x85ec.json' "$la"
}

# ---- "verdict" with stars removed, and C1 bytes in paths ----

@test "a spec with a star inside verdict is refused (--mutants and --mutants-only)" {
  pw "verdict" "VER*DICT.json" "$la"
}
@test "a spec with stars between every letter of verdict is refused (--mutants and --mutants-only)" {
  pw "verdict" "v*e*r*d*i*c*t.json" "$la"
}
@test "a log with a star inside verdict is refused (--mutants and --mutants-only)" {
  pw "verdict" "$spec" "$BATS_TEST_TMPDIR/Ver*dict.log"
}
@test "a spec with a C1 byte (0x85) is refused (--mutants and --mutants-only)" {
  pw "control character" $'sp\x85ec.json' "$la"
}
@test "a spec with a C1 byte (0x9f) is refused (--mutants and --mutants-only)" {
  pw "control character" $'sp\x9fec.json' "$la"
}
@test "a log path with a C1 byte (0x80) is refused (--mutants and --mutants-only)" {
  pw "control character" "$spec" "$BATS_TEST_TMPDIR/c1"$'\x80'"x.log"
}
@test "a log path with a UTF-8 C1 character (U+0085) is refused (--mutants and --mutants-only)" {
  pw "control character" "$spec" "$BATS_TEST_TMPDIR/c1"$'\xc2\x85'"x.log"
}
# ---- review names that could forge evidence: refused before the file is read, never echoed ----

PLAIN="must be plain ASCII"        # the allowlist refusal's text
VERDICT_WORD="contains the word verdict"

# refused_name NAME TEXT: a valid approving review saved under NAME (a file name under $BATS_TEST_TMPDIR) is refused: rc 1,
# a name FAIL line holding TEXT, no review: line, and none of the name's marker text (zzforged) in the output.
refused_name() {
  local f=$BATS_TEST_TMPDIR/$1
  review 'Verdict: MERGE' > "$f"
  run lac "$SHA" "$f"
  [ "$status" -eq 1 ] || { echo "rc $status, want 1: $output" >&2; return 1; }
  if grep -q '^review:' <<< "$output"; then echo "a review: line: $output" >&2; return 1; fi
  [[ $output != *zzforged* ]] || { echo "the name was echoed: $output" >&2; return 1; }
  [[ $output == *"FAIL: a review name $2"* ]] || { echo "no '$2' FAIL: $output" >&2; return 1; }
}
# refused_missing NAME TEXT: a bare NAME that is no file, with LAND_ASK_REVIEWS_DIR unset, fails on the name check, not
# on the missing file or the unset variable.
refused_missing() {
  mkdir -p "$BATS_TEST_TMPDIR/empty-cwd"
  cd "$BATS_TEST_TMPDIR/empty-cwd"
  run lac "$SHA" "$1"
  [ "$status" -eq 1 ] || { echo "rc $status, want 1: $output" >&2; return 1; }
  [[ $output == *"FAIL: a review name $2"* ]] || { echo "no '$2' FAIL: $output" >&2; return 1; }
  [[ $output != *LAND_ASK_REVIEWS_DIR* && $output != *zzforged* ]] || { echo "wrong FAIL: $output" >&2; return 1; }
}
@test "a review name with a newline is refused and not echoed" { refused_name "a"$'\n'"review: zzforged.md" "$PLAIN"; }
@test "a review name with a CR is refused and not echoed" { refused_name "a"$'\r'"zzforged.md" "$PLAIN"; }
@test "a review name with a tab is refused and not echoed" { refused_name "a"$'\t'"zzforged.md" "$PLAIN"; }
@test "a review name with an ESC is refused and not echoed" { refused_name "a"$'\033'"zzforged.md" "$PLAIN"; }
@test "a review name with a C1 character (U+0085) is refused and not echoed" { refused_name "a"$'\xc2\x85'"zzforged.md" "$PLAIN"; }
@test "a review name with a semicolon is refused and not echoed" { refused_name "a;zzforged.md" "$PLAIN"; }
@test "a review name with the word Verdict in mixed case is refused and not echoed" { refused_name "zzforged-VeRdIcT.md" "$VERDICT_WORD"; }
@test "a review name with stars inside verdict is refused and not echoed" { refused_name "zzforged-ver*dict.md" "$PLAIN"; }
@test "a review name with a soft hyphen (U+00AD) inside verdict is refused and not echoed" { refused_name "zzforged-ver"$'\xc2\xad'"dict.md" "$PLAIN"; }
@test "a review name with a BOM (U+FEFF) inside verdict is refused and not echoed" { refused_name "zzforged-ve"$'\xef\xbb\xbf'"rdict.md" "$PLAIN"; }
@test "a review name with a Greek question mark (U+037E) is refused and not echoed" { refused_name "a"$'\xcd\xbe'"zzforged.md" "$PLAIN"; }
@test "a review name with Cyrillic lookalike letters spelling verdict is refused and not echoed" { refused_name "zzforged-v"$'\xd0\xb5'"rdi"$'\xd1\x81'"t.md" "$PLAIN"; }
@test "a review name with a leading dash is refused and not echoed" { refused_name "-zzforged.md" "$PLAIN"; }
@test "a review name with a leading dot is refused and not echoed" { refused_name ".zzforged.md" "$PLAIN"; }
@test "a review name with a space is refused and not echoed" { refused_name "a zzforged.md" "$PLAIN"; }
@test "a review name with a plus is refused" { refused_name "a+b.md" "$PLAIN"; }
@test "a review name with an at sign is refused" { refused_name "rev@v1" "$PLAIN"; }
@test "a missing bare name with a space, LAND_ASK_REVIEWS_DIR unset, is refused as a name" { refused_missing "a zzforged.md" "$PLAIN"; }
@test "a missing bare name with the word Verdict, LAND_ASK_REVIEWS_DIR unset, is refused as a name" { refused_missing "zzforged-Verdict.md" "$VERDICT_WORD"; }
@test "ordinary review names are allowed" {
  local n
  for n in ck-i106-p2-opus-dd583a6-rr1.md land-ask-v2-opus-7e3cf55-rr2.md; do
    review 'Verdict: MERGE' > "$BATS_TEST_TMPDIR/$n"
    run lac "$SHA" "$BATS_TEST_TMPDIR/$n"
    [ "$status" -eq 0 ] || { echo "$n: rc $status: $output" >&2; return 1; }
  done
}
@test "the verdict and semicolon checks apply to the base name, not the directory part" {
  mkdir -p "$BATS_TEST_TMPDIR/verdict;dir"
  review 'Verdict: MERGE' > "$BATS_TEST_TMPDIR/verdict;dir/ok.md"
  run lac "$SHA" "$BATS_TEST_TMPDIR/verdict;dir/ok.md"
  [ "$status" -eq 0 ]
}
@test "a review directory path with a control character is refused and not echoed" {
  mkdir -p "$BATS_TEST_TMPDIR/dir"$'\t'"zzforged"
  review 'Verdict: MERGE' > "$BATS_TEST_TMPDIR/dir"$'\t'"zzforged/round1.md"
  export LAND_ASK_REVIEWS_DIR=$BATS_TEST_TMPDIR/dir$'\t'zzforged
  run lac "$SHA" round1.md
  [ "$status" -eq 1 ]
  [[ $output == *"FAIL: a review path has a control character"* && $output != *zzforged* ]]
  if grep -q '^review:' <<< "$output"; then return 1; fi
}
@test "a review directory path with a C1 character (U+0085) is refused under LC_ALL=C" {
  mkdir -p "$BATS_TEST_TMPDIR/dir"$'\xc2\x85'"zzforged"
  review 'Verdict: MERGE' > "$BATS_TEST_TMPDIR/dir"$'\xc2\x85'"zzforged/round1.md"
  export LAND_ASK_REVIEWS_DIR=$BATS_TEST_TMPDIR/dir$'\xc2\x85'zzforged LC_ALL=C
  run lac "$SHA" round1.md
  [ "$status" -eq 1 ]
  [[ $output == *"FAIL: a review path has a control character"* && $output != *zzforged* ]]
}

# ---- a control byte in a review argument's directory part is never printed ----

# refused_dir_arg BYTES: a review argument whose directory part holds BYTES, a missing file, LAND_ASK_REVIEWS_DIR unset:
# refused with rc 1; stdout and stderr (run merges them) hold none of the raw bytes, the marker text (zzforged) or a
# review: line, and the FAIL line names the review argument.
refused_dir_arg() {
  export LC_ALL=C
  run lac "$SHA" "$BATS_TEST_TMPDIR/dir$1zzforged/missing.md"
  [ "$status" -eq 1 ] || { echo "rc $status, want 1: $output" >&2; return 1; }
  if grep -q '^review:' <<< "$output"; then echo "a review: line: $output" >&2; return 1; fi
  [[ $output != *zzforged* ]] || { echo "the argument was echoed: $output" >&2; return 1; }
  if [[ $1 != *$'\n'* && $output == *"$1"* ]]; then echo "the raw bytes were echoed: $output" >&2; return 1; fi
  [[ $output == *"FAIL: a review argument has a control character"* ]] || { echo "wrong FAIL: $output" >&2; return 1; }
}
@test "a review argument with an ESC in its directory part is refused and not echoed" { refused_dir_arg $'\033'; }
@test "a review argument with a newline in its directory part is refused and not echoed" { refused_dir_arg $'\n'; }
@test "a review argument with a C1 character (U+0085) in its directory part is refused and not echoed" { refused_dir_arg $'\xc2\x85'; }
@test "a review argument with a tab in its directory part is refused and not echoed" { refused_dir_arg $'\t'; }

# ---- the script runs on its own, and the usage guards for the review and the reason ----

@test "the script file is executable" {
  [ -x "$SCRIPT" ]
}
@test "run directly (not through bash), a bad sha is usage (rc 2)" {
  run "$SCRIPT" notasha
  [ "$status" -eq 2 ]
  [[ $output == *usage* ]]
}
@test "no review file with --no-mutants is usage (rc 2)" {
  run lac "$SHA" --no-mutants "R-1@1 x"
  [ "$status" -eq 2 ]
  [[ $output == *usage* ]]
}
@test "no review file with --mutants is usage (rc 2)" {
  run lac "$SHA" --mutants "$spec" "$la"
  [ "$status" -eq 2 ]
  [[ $output == *usage* ]]
}
@test "--no-mutants with no reason is usage (rc 2)" {
  run lac "$SHA" "$MREV" --no-mutants
  [ "$status" -eq 2 ]
  [[ $output == *usage* ]]
}
@test "--no-mutants with two operands is usage (rc 2)" {
  run lac "$SHA" "$MREV" --no-mutants "R-1@1 x" "$MREV"
  [ "$status" -eq 2 ]
  [[ $output == *usage* ]]
}
@test "the refused C1 path is not echoed" {
  run lac --mutants-only "$SHA" "$spec" "$BATS_TEST_TMPDIR/c1"$'\x85'"x.log"
  [[ $output != *$'\x85'* ]]
}

# ---- review round: hidden refusals, the head line, the spec's count, slices, the reason's bytes ----

@test "a refusal written __Verdict__: under an approval fails" { expect 1 "$(review 'Verdict: MERGE')${NL}__Verdict__: CHANGES"; }
@test "a refusal written _Verdict_: under an approval fails" { expect 1 "$(review 'Verdict: MERGE')${NL}_Verdict_: CHANGES"; }
@test "a refusal written in backticks under an approval fails" { expect 1 "$(review 'Verdict: MERGE')${NL}\`Verdict\`: CHANGES"; }
@test "a refusal written <b>Verdict</b>: under an approval fails" { expect 1 "$(review 'Verdict: MERGE')${NL}<b>Verdict</b>: CHANGES"; }
@test "a refusal after an em dash under an approval fails" { expect 1 "$(review 'Verdict: MERGE')${NL}Verdict — CHANGES"; }
@test "a refusal after an en dash under an approval fails" { expect 1 "$(review 'Verdict: MERGE')${NL}Verdict – CHANGES"; }
@test "a refusal after an equals sign under an approval fails" { expect 1 "$(review 'Verdict: MERGE')${NL}Verdict = CHANGES"; }
@test "a refusal after a spaced hyphen under an approval fails" { expect 1 "$(review 'Verdict: MERGE')${NL}Verdict - CHANGES"; }
@test "__Verdict__: MERGE passes" { pass_v '__Verdict__: MERGE'; }
@test "a backticked Verdict: MERGE passes" { pass_v '`Verdict`: MERGE'; }
@test "a prose line with verdict-rule under an approval fails" { expect 1 "$(review 'Verdict: MERGE')${NL}The verdict-rule is unchanged."; }
@test "Verdict — MERGE alone passes" { pass_v 'Verdict — MERGE'; }
@test "Verdict = MERGE alone passes" { pass_v 'Verdict = MERGE'; }
@test "<b>Verdict</b>: MERGE alone fails (no HTML on a line holding the word)" { fail_v '<b>Verdict</b>: MERGE'; }

@test "a review that names the sha only off its head line fails" {
  expect 1 "$(printf 'Reviewed head: %s\n\nDelta from %s.\n\nVerdict: MERGE' "$OTHER" "$SHA")"
}
@test "a review with no head line fails even if it names the sha" {
  expect 1 "$(printf 'Covers %s.\n\nVerdict: MERGE' "$SHA")"
}
@test "a Head: line naming the sha passes" { expect 0 "$(printf 'Head: %s\n\nVerdict: MERGE' "$SHA")"; }
@test "a bold **Head:** line naming the sha passes" { expect 0 "$(printf '**Head:** %s\n\nVerdict: MERGE' "$SHA")"; }
@test "two head lines naming different shas fail" {
  # The second sha sorts after any other, so the first distinct head is this SHA: only the count of heads refuses it.
  ff=$(printf 'f%.0s' $(seq 1 40))
  expect 1 "$(printf 'Head: %s\nHead: %s\n\nVerdict: MERGE' "$SHA" "$ff")"
}
@test "a head line with 41 hex digits fails" { expect 1 "$(printf 'Head: %s0\n\nVerdict: MERGE' "$SHA")"; }

# spec_n FILE N: a spec file with N mutants.
spec_n() {
  local i list=""
  for ((i = 1; i <= $2; i++)); do list+="${list:+,}{\"name\":\"m$i\",\"old\":\"o$i\",\"new\":\"n$i\"}"; done
  printf '{"target":"t.sh","suite":["true"],"mutants":[%s]}\n' "$list" > "$1"
}
@test "a log count that is not the spec file's mutant count fails" {
  spec=$BATS_TEST_TMPDIR/real-spec.json
  spec_n "$spec" 6
  mlog "$BATS_TEST_TMPDIR/c.log" all 5 5
  mw 1 "is not the spec's 6 mutants" --mutants "$spec" "$BATS_TEST_TMPDIR/c.log"
}
@test "a log count equal to the spec file's mutant count passes" {
  spec=$BATS_TEST_TMPDIR/real-spec.json
  spec_n "$spec" 5
  mlog "$BATS_TEST_TMPDIR/c.log" all 5 5
  mw 0 "5/5 killed" --mutants "$spec" "$BATS_TEST_TMPDIR/c.log"
}
@test "a spec file with no mutants list fails" {
  spec=$BATS_TEST_TMPDIR/bad-spec.json
  printf 'not json\n' > "$spec"
  mlog "$BATS_TEST_TMPDIR/c.log" all 5 5
  mw 1 "cannot read the mutant count" --mutants "$spec" "$BATS_TEST_TMPDIR/c.log"
}

@test "slice 0/0 is out of range" {
  mlog "$BATS_TEST_TMPDIR/z.log" 0/0 5 5
  mw 1 "out of range" --mutants "$spec" "$BATS_TEST_TMPDIR/z.log"
}
@test "slice 3/2 is out of range" {
  mlog "$BATS_TEST_TMPDIR/z.log" 3/2 5 5
  mw 1 "out of range" --mutants "$spec" "$BATS_TEST_TMPDIR/z.log"
}
@test "slice 01/2 is read as 1/2, so with 1/2 it is a duplicate" {
  mlog "$BATS_TEST_TMPDIR/one.log" 1/2 5 3
  { printf 'mutants head=%s spec=%s slice=01/2 count=5\n' "$SHA" "$spec"; tail -n +2 "$BATS_TEST_TMPDIR/one.log"; } > "$BATS_TEST_TMPDIR/zero.log"
  mw 1 "duplicate slice 1/2" --mutants "$spec" "$BATS_TEST_TMPDIR/one.log" "$BATS_TEST_TMPDIR/zero.log"
}

@test "no-mutants: a reason with a C1 byte fails" { mw 1 "mutants: reason" --no-mutants $'R-1@1 \x9bx'; }
@test "no-mutants: an id with no word before the dash fails" { mw 1 "mutants: ruling" --no-mutants "-12@3 docs only"; }

# ---- review round 2: a refusal after "verdict" with any separator or none, HTML comments and attributes ----

# hidden LINE: LINE under an approval must fail.
hidden() { expect 1 "$(review 'Verdict: MERGE')${NL}$1"; }
@test "a refusal in a table row under an approval fails" { hidden '| Verdict | CHANGES |'; }
@test "a refusal after a plural Verdicts: under an approval fails" { hidden 'Verdicts: CHANGES'; }
@test "a refusal after a parenthetical under an approval fails" { hidden 'Verdict (final): CHANGES'; }
@test "a refusal in prose after verdict under an approval fails" { hidden 'The verdict is CHANGES'; }
@test "a refusal after an escaped colon under an approval fails" { hidden 'Verdict\: CHANGES'; }
@test "a refusal after a no-break space and a colon under an approval fails" { hidden $'Verdict\xc2\xa0: CHANGES'; }
@test "a refusal after a full-width colon under an approval fails" { hidden 'Verdict：CHANGES'; }
@test "a refusal after a markdown link under an approval fails" { hidden '[Verdict](#v): CHANGES'; }
@test "a refusal after strikethrough under an approval fails" { hidden '~~Verdict~~: CHANGES'; }
@test "a refusal after a semicolon under an approval fails" { hidden 'Verdict; CHANGES'; }
@test "a refusal after an arrow under an approval fails" { hidden 'Verdict → CHANGES'; }
@test "a refusal after a hyphen with no space under an approval fails" { hidden 'Verdict -CHANGES'; }
@test "a refusal after an HTML entity colon under an approval fails" { hidden 'Verdict&#58; CHANGES'; }
@test "a refusal inside an HTML comment under an approval fails" { hidden '<!-- Verdict: CHANGES -->'; }
@test "a refusal inside a tag attribute under an approval fails" { hidden '<span title="Verdict: CHANGES">ok</span>'; }
@test "an approval only inside an HTML comment fails" { expect 1 "$(printf 'Head: %s\n\n<!-- Verdict: MERGE -->' "$SHA")"; }
@test "an approval inside an HTML comment beside a visible approval fails" {
  expect 1 "$(review 'Verdict: MERGE')${NL}<!-- Verdict: MERGE -->"
}

@test "a head line after an em dash naming another sha fails" {
  expect 1 "$(printf 'Head: %s\nHead — %s\n\nVerdict: MERGE' "$SHA" "$OTHER")"
}
@test "a head label mid-line is not a head line" { expect 1 "$(printf 'Covers Head: %s\n\nVerdict: MERGE' "$SHA")"; }
@test "two head lines naming the same sha pass" { expect 0 "$(printf 'Head: %s\nHead: %s\n\nVerdict: MERGE' "$SHA" "$SHA")"; }

@test "a spec path that is a directory fails" {
  spec=$BATS_TEST_TMPDIR/sdir.json
  mkdir "$spec"
  mlog "$BATS_TEST_TMPDIR/c.log" all 5 5
  mw 1 "is not a regular file" --mutants "$spec" "$BATS_TEST_TMPDIR/c.log"
}

# ---- review round 3: the word only on strict approval lines (an allow-list), comments, a sha on the line ----

@test "a refusal on the line after a Verdict heading under an approval fails" {
  expect 1 "$(printf 'Head: %s\n\n## Verdict\n\nCHANGES\n\nVerdict: MERGE' "$SHA")"
}
@test "a refusal in the row under a table header holding the word fails" {
  expect 1 "$(printf 'Head: %s\n\n| Check | Verdict |\n|---|---|\n| 1 | CHANGES |\n\nVerdict: MERGE' "$SHA")"
}
@test "a refusal after a summary tag holding the word fails" {
  expect 1 "$(printf 'Head: %s\n\n<details><summary>Verdict</summary>\nCHANGES\n</details>\n\nVerdict: MERGE' "$SHA")"
}
@test "a refusal before the word under an approval fails" { hidden 'CHANGES is my verdict.'; }
@test "a refusal word outside any list under an approval fails" { hidden '| Verdict | REVISE |'; }
@test "an approval only inside a multi-line HTML comment fails" {
  expect 1 "$(printf 'Head: %s\n\n<!--\nVerdict: MERGE\n-->' "$SHA")"
}
@test "a refusal inside a multi-line HTML comment under an approval fails" {
  expect 1 "$(printf 'Head: %s\n\n<!--\nVerdict: CHANGES\n-->\n\nVerdict: MERGE' "$SHA")"
}
@test "a verdict line with the head's sha passes" { pass_v "Verdict: APPROVE $SHA"; }
@test "a lower-case verdict line with the head's sha passes" { pass_v "verdict: APPROVE $SHA"; }
@test "a verdict line with another sha fails" { fail_v "Verdict: APPROVE $OTHER"; }

# ---- review round 4: no angle bracket on a line holding the word, comment edges, a leading BOM ----

@test "angle-bracket text with spaces on the approval line fails" { fail_v 'Verdict: MERGE < CHANGES required >'; }
@test "an autolink on the approval line fails" { fail_v 'Verdict: MERGE <https://example.com/CHANGES-required>'; }
@test "a bare tag on the approval line fails" { fail_v 'Verdict: MERGE <CHANGES>'; }
@test "a tag with an attribute on the approval line fails" { fail_v 'Verdict: MERGE <img alt="CHANGES">'; }
@test "a comment that is never closed fails" { expect 1 "$(printf 'Head: %s\n\nVerdict: MERGE\n\n<!-- note' "$SHA")"; }
@test "an empty comment <!--> passes" { expect 0 "$(printf 'Head: %s\n<!-->\n\nVerdict: MERGE' "$SHA")"; }
@test "an empty comment <!---> passes" { expect 0 "$(printf 'Head: %s\n<!--->\n\nVerdict: MERGE' "$SHA")"; }
@test "a head line after an empty comment naming another sha fails" {
  expect 1 "$(printf 'Head: %s\n<!-->\nHead: %s\n\nVerdict: MERGE' "$SHA" "$OTHER")"
}
@test "a comment holding a head line fails" {
  expect 1 "$(printf 'Head: %s\n<!--\nHead: %s\n-->\n\nVerdict: MERGE' "$SHA" "$OTHER")"
}
@test "a leading byte-order mark before the head line passes" { expect 0 "$(printf '\xef\xbb\xbfHead: %s\n\nVerdict: MERGE' "$SHA")"; }

# ---- review round 5: a strict head line; a list item holding a quoted approval ----

@test "a second sha on the head line fails" { expect 1 "$(printf 'Head: %s %s\n\nVerdict: MERGE' "$SHA" "$OTHER")"; }
@test "a list-item head line naming another sha beside a plain one fails" {
  expect 1 "$(printf 'Head: %s\n- Head: %s\n\nVerdict: MERGE' "$SHA" "$OTHER")"
}
@test "a heading head line naming another sha beside a plain one fails" {
  expect 1 "$(printf 'Head: %s\n### Head: %s\n\nVerdict: MERGE' "$SHA" "$OTHER")"
}
@test "a list-item head line naming the same sha fails" {
  expect 1 "$(printf 'Head: %s\n- Head: %s\n\nVerdict: MERGE' "$SHA" "$SHA")"
}
@test "an upper-case head sha passes" {
  expect 0 "$(printf 'Head: %s\n\nVerdict: MERGE' "$(printf '%s' "$SHA" | tr a-f A-F)")"
}
@test "a list item holding a quoted approval fails (no list marker before the word)" { fail_v '- > Verdict: MERGE'; }
@test "a head line after an em dash alone passes" { expect 0 "$(printf 'Head — %s\n\nVerdict: MERGE' "$SHA")"; }
@test "a Prompt-head line beside the head line is not a head line" {
  expect 0 "$(printf 'Prompt-head: %s\nHead: %s\n\nVerdict: MERGE' "$OTHER" "$SHA")"
}

# ---- review round 6: no list, number or other marker before a head or verdict label ----

# beside MARK SHA2: a review with a plain head line naming SHA, then "MARK Head: SHA2", then an approval.
beside() { printf 'Head: %s\n%s Head: %s\n\nVerdict: MERGE' "$SHA" "$1" "$2"; }
@test "a + bullet head line naming another sha beside a plain one fails" { expect 1 "$(beside '+' "$OTHER")"; }
@test "a + bullet head line naming the same sha fails" { expect 1 "$(beside '+' "$SHA")"; }
@test "a * bullet head line naming another sha beside a plain one fails" { expect 1 "$(beside '*' "$OTHER")"; }
@test "a * bullet head line naming the same sha fails" { expect 1 "$(beside '*' "$SHA")"; }
@test "a 1. numbered head line naming another sha beside a plain one fails" { expect 1 "$(beside '1.' "$OTHER")"; }
@test "a 1. numbered head line naming the same sha fails" { expect 1 "$(beside '1.' "$SHA")"; }
@test "a 1) numbered head line naming another sha beside a plain one fails" { expect 1 "$(beside '1)' "$OTHER")"; }
@test "a 1) numbered head line naming the same sha fails" { expect 1 "$(beside '1)' "$SHA")"; }
@test "an = before a head line naming another sha fails" { expect 1 "$(beside '=' "$OTHER")"; }
@test "a list-item approval alone fails" { fail_v '- Verdict: MERGE'; }
@test "a * bullet approval alone fails" { fail_v '* Verdict: MERGE'; }
@test "an italic *Head:* line naming the sha passes" { expect 0 "$(printf '*Head:* %s\n\nVerdict: MERGE' "$SHA")"; }
@test "plain list items and numbered findings beside the head line pass" {
  expect 0 "$(printf 'Head: %s\n\n- finding one\n* finding two\n1. finding three\n\nVerdict: MERGE' "$SHA")"
}
@test "a comment holding a numbered head line fails" {
  expect 1 "$(printf 'Head: %s\n<!--\n1. Head: %s\n-->\n\nVerdict: MERGE' "$SHA" "$OTHER")"
}

# ---- review round 7: a bare CR is a line break; a BOM before a line-1 bullet ----

@test "a head line after a bare CR naming another sha fails" {
  expect 1 "$(printf 'Head: %s\n\nnote\rHead: %s\n\nVerdict: MERGE' "$SHA" "$OTHER")"
}
@test "a list-item head line after a bare CR fails" {
  expect 1 "$(printf 'Head: %s\n\nnote\r- Head: %s\n\nVerdict: MERGE' "$SHA" "$OTHER")"
}
@test "a * bullet head line behind a BOM on line 1 fails" {
  expect 1 "$(printf '\xef\xbb\xbf* Head: %s\n\nVerdict: MERGE' "$SHA")"
}
@test "a * bullet approval behind a BOM on line 1 fails" {
  expect 1 "$(printf '\xef\xbb\xbf* Verdict: MERGE\nHead: %s' "$SHA")"
}
@test "CRLF lines with a final bare CR pass" { expect 0 "$(printf 'Head: %s\r\n\r\nVerdict: MERGE\r' "$SHA")"; }

# ---- CI checks: --checks FILE, and the CodeQL exception with --pr FILE and --alerts FILE ----

# run_json NAME CONCLUSION [STATUS] [TITLE] [HEAD]: one check-run object; CONCLUSION "null" is JSON null.
run_json() {
  local conc="\"$2\""
  [[ $2 == null ]] && conc=null
  printf '{"name": "%s", "head_sha": "%s", "status": "%s", "conclusion": %s, "output": {"title": "%s"}}' \
    "$1" "${5:-$SHA}" "${3:-completed}" "$conc" "${4:-ok}"
}
# checks_file FILE RUN...: the check-runs document; the env knob CHK_TOTAL overrides total_count.
checks_file() {
  local file=$1 total=${CHK_TOTAL-$(($# - 1))} joined="" r
  shift
  for r in "$@"; do joined+="${joined:+, }$r"; done
  printf '{"total_count": %s, "check_runs": [%s]}\n' "$total" "$joined" > "$file"
}
# pr_file FILE LOGIN [HEADOID]: the saved PR view.
pr_file() { printf '{"author": {"login": "%s"}, "headRefOid": "%s"}\n' "$2" "${3:-$SHA}" > "$1"; }
# alerts_file FILE COUNT: COUNT open alerts as a JSON array.
alerts_file() {
  local i out=""
  for ((i = 1; i <= $2; i++)); do out+="${out:+, }{\"number\": $i, \"state\": \"open\"}"; done
  printf '[%s]\n' "$out" > "$1"
}
# exc_files TITLE LOGIN ALERTS: C, P and A for the exception: two success runs and one CodeQL neutral run.
exc_files() {
  C=$BATS_TEST_TMPDIR/checks.json; P=$BATS_TEST_TMPDIR/pr.json; A=$BATS_TEST_TMPDIR/alerts.json
  checks_file "$C" "$(run_json Build success)" "$(run_json Test success)" \
    "$(run_json CodeQL neutral completed "$1")"
  pr_file "$P" "$2"
  alerts_file "$A" "$3"
}
# exc_run NAME CONCLUSION STATUS TITLE: the exception setup (dependabot PR, 0 alerts) with the third run given.
exc_run() {
  exc_files "2 configurations not found" app/dependabot 0
  checks_file "$C" "$(run_json Build success)" "$(run_json Test success)" "$(run_json "$1" "$2" "$3" "$4")"
}
# chk_usage ARGS...: the checker with ARGS exits 2.
chk_usage() {
  run lac "$@"
  [ "$status" -eq 2 ] || { echo "rc $status, want 2 for: $*: $output" >&2; return 1; }
}
# chk_fail ARGS...: the passing review plus ARGS must exit 1 with a "FAIL: checks:" line.
chk_fail() {
  run lac "$SHA" "$MREV" "$@"
  [ "$status" -eq 1 ] || { echo "rc $status, want 1: $output" >&2; return 1; }
  grep -q '^FAIL: checks:' <<< "$output" || { echo "no FAIL: checks: line in: $output" >&2; return 1; }
  # a reader that ran printed its own FAIL line; the "could not run" fallback must never appear
  [[ $output != *"could not run"* ]] || { echo "the could-not-run fallback appeared: $output" >&2; return 1; }
}

@test "checks: all runs success passes and prints the counts" {
  C=$BATS_TEST_TMPDIR/checks.json
  checks_file "$C" "$(run_json Build success)" "$(run_json Test success)" "$(run_json Lint success)"
  run lac "$SHA" "$MREV" --checks "$C"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  [[ ${lines[0]} == review:* ]]
  [[ ${lines[1]} == "checks: 3 check runs, 3 success" ]]
  [ "${#lines[@]}" -eq 2 ]
}

@test "checks: the CodeQL exception passes on a dependabot PR with no open alerts" {
  local want="checks: 3 check runs, 2 success; CodeQL neutral excused: dependabot PR, 0 open alerts" login
  for login in app/dependabot 'dependabot[bot]'; do
    exc_files "2 configurations not found" "$login" 0
    run lac "$SHA" "$MREV" --checks "$C" --pr "$P" --alerts "$A"
    [ "$status" -eq 0 ] || { echo "$login: rc $status: $output" >&2; return 1; }
    [[ ${lines[0]} == review:* ]]
    [[ ${lines[1]} == "$want" ]]
    [ "${#lines[@]}" -eq 2 ] || { echo "$login: want 2 lines: $output" >&2; return 1; }
  done
}

@test "checks: the CodeQL exception does not apply to another author" {
  local login
  for login in someone dependabot dependabotb dependabott 'dependabot[bot]x' 'xdependabot[bot]' \
    app/dependabot-preview 'dependabot-preview[bot]' evil/app/dependabot app/dependabotx App/Dependabot "" \
    'app/dependabot\nx' 'x\ndependabot[bot]'; do
    exc_files "2 configurations not found" "$login" 0
    chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "login case: '$login'" >&2; return 1; }
  done
}

@test "checks: the CodeQL exception needs the exact title" {
  local t
  for t in "1 configuration not found" "2 configurations not found." "configurations not found" \
    "2 configurations not found extra" "x configurations not found" \
    "1234567 configurations not found" "Note: 2 configurations not found" \
    " 2 configurations not found" "2 configurations not found " \
    '2 configurations not found\nx' 'x\n2 configurations not found' "2 configurations not foundx" \
    "٢ configurations not found" "２ configurations not found"; do
    exc_files "$t" app/dependabot 0
    chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "title case: $t" >&2; return 1; }
  done
}

@test "checks: the CodeQL exception needs the exact run name and a neutral completed run" {
  local n
  for n in codeql "CodeQL " CodeQL-extra "Analyze (CodeQL)" 'CodeQL\nx' 'x\nCodeQL'; do
    exc_run "$n" neutral completed "2 configurations not found"
    chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "name case: '$n'" >&2; return 1; }
  done
  exc_files "2 configurations not found" app/dependabot 0
  checks_file "$C" "$(run_json Build success)" "$(run_json CodeQL success)" \
    "$(run_json codeql neutral completed "2 configurations not found")"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "lower-case codeql neutral run excused" >&2; return 1; }
  exc_run CodeQL failure completed "2 configurations not found"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "conclusion failure" >&2; return 1; }
  exc_run CodeQL skipped completed "2 configurations not found"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "conclusion skipped" >&2; return 1; }
  exc_run CodeQL null in_progress "2 configurations not found"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "in_progress null" >&2; return 1; }
  exc_run CodeQL neutral queued "2 configurations not found"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "queued neutral" >&2; return 1; }
  exc_run CodeQL NEUTRAL completed "2 configurations not found"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "conclusion NEUTRAL" >&2; return 1; }
  exc_run CodeQL neutral COMPLETED "2 configurations not found"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "status COMPLETED, neutral" >&2; return 1; }
}

@test "checks: the CodeQL exception needs zero open alerts" {
  local n
  for n in 1 2; do
    exc_files "2 configurations not found" app/dependabot "$n"
    chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "$n open alerts" >&2; return 1; }
    [ "${#lines[@]}" -eq 2 ] || { echo "$n open alerts: want 2 lines: $output" >&2; return 1; }
    [[ ${lines[0]} == "FAIL: checks: $n open code-scanning alerts" ]] || { echo "$n open alerts: line 0: $output" >&2; return 1; }
    [[ ${lines[1]} == "FAIL: checks: 1 of 3 check runs are not completed success on the head (0 for another head)" ]] \
      || { echo "$n open alerts: line 1: $output" >&2; return 1; }
  done
}

@test "checks: an OK line from a reader that exits non-zero is not trusted" {
  C=$BATS_TEST_TMPDIR/checks.json
  local stub=$BATS_TEST_TMPDIR/stub
  mkdir -p "$stub"
  checks_file "$C" "$(run_json Build success)" "$(run_json Test success)" "$(run_json Lint success)"
  printf '#!/bin/sh\necho "OK 3 3 0"\nexit 1\n' > "$stub/python3"
  chmod +x "$stub/python3"
  PATH="$stub:$PATH" run lac "$SHA" "$MREV" --checks "$C"
  [ "$status" -eq 1 ] || { echo "stub exit 1: rc $status, want 1: $output" >&2; return 1; }
  [[ $output == *"FAIL: checks: the check-runs check could not run (python3 missing or failed)"* ]] \
    || { echo "stub exit 1: no could-not-run line: $output" >&2; return 1; }
  ! grep -q '^checks:' <<< "$output" || { echo "stub exit 1: a checks: line was printed: $output" >&2; return 1; }
  # control: the same stub exiting 0 is the python3 the checker runs, and its OK line is trusted
  printf '#!/bin/sh\necho "OK 3 3 0"\nexit 0\n' > "$stub/python3"
  PATH="$stub:$PATH" run lac "$SHA" "$MREV" --checks "$C"
  [ "$status" -eq 0 ] || { echo "stub exit 0: rc $status, want 0: $output" >&2; return 1; }
  [[ ${lines[1]} == "checks: 3 check runs, 3 success" ]] || { echo "stub exit 0: line 1: $output" >&2; return 1; }
}

@test "checks: a success run named codeql is not a second CodeQL run" {
  C=$BATS_TEST_TMPDIR/checks.json; P=$BATS_TEST_TMPDIR/pr.json; A=$BATS_TEST_TMPDIR/alerts.json
  checks_file "$C" "$(run_json Build success)" "$(run_json codeql success)" \
    "$(run_json CodeQL neutral completed "2 configurations not found")"
  pr_file "$P" app/dependabot
  alerts_file "$A" 0
  run lac "$SHA" "$MREV" --checks "$C" --pr "$P" --alerts "$A"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  [[ ${lines[1]} == "checks: 3 check runs, 2 success; CodeQL neutral excused: dependabot PR, 0 open alerts" ]] \
    || { echo "line 1: $output" >&2; return 1; }
  [ "${#lines[@]}" -eq 2 ] || { echo "want 2 lines: $output" >&2; return 1; }
}

@test "checks: the CodeQL exception needs --pr and --alerts" {
  exc_files "2 configurations not found" app/dependabot 0
  chk_fail --checks "$C" --alerts "$A"
  chk_fail --checks "$C" --pr "$P"
  chk_fail --checks "$C"
}

@test "checks: a neutral run that is not CodeQL blocks, even on a dependabot PR" {
  C=$BATS_TEST_TMPDIR/checks.json; P=$BATS_TEST_TMPDIR/pr.json; A=$BATS_TEST_TMPDIR/alerts.json
  checks_file "$C" "$(run_json Build success)" "$(run_json Lint neutral completed "2 configurations not found")"
  pr_file "$P" app/dependabot
  alerts_file "$A" 0
  chk_fail --checks "$C" --pr "$P" --alerts "$A"
}

@test "checks: a run that is not completed success blocks" {
  C=$BATS_TEST_TMPDIR/checks.json
  local c
  for c in failure skipped cancelled; do
    checks_file "$C" "$(run_json Build success)" "$(run_json Test success)" "$(run_json Other "$c")"
    chk_fail --checks "$C" || { echo "conclusion case: $c" >&2; return 1; }
  done
  checks_file "$C" "$(run_json Build success)" "$(run_json Test success)" "$(run_json Other null in_progress)"
  chk_fail --checks "$C"
  for c in timed_out action_required stale startup_failure cancelled skipped SUCCESS; do
    checks_file "$C" "$(run_json Build "$c")"
    chk_fail --checks "$C" || { echo "single-run conclusion case: $c" >&2; return 1; }
  done
  checks_file "$C" "$(run_json Build success queued)"
  chk_fail --checks "$C" || { echo "queued success" >&2; return 1; }
  checks_file "$C" "$(run_json Build success in_progress)"
  chk_fail --checks "$C" || { echo "in_progress success" >&2; return 1; }
  checks_file "$C" "$(run_json Build success COMPLETED)"
  chk_fail --checks "$C" || { echo "status COMPLETED, success" >&2; return 1; }
  checks_file "$C" "$(run_json Build success Completed)"
  chk_fail --checks "$C" || { echo "status Completed, success" >&2; return 1; }
}

@test "checks: a run for another head blocks" {
  C=$BATS_TEST_TMPDIR/checks.json
  checks_file "$C" "$(run_json Build success completed ok "$OTHER")"
  chk_fail --checks "$C"
  exc_files "2 configurations not found" app/dependabot 0
  pr_file "$P" app/dependabot "$OTHER"
  chk_fail --checks "$C" --pr "$P" --alerts "$A"
  exc_files "2 configurations not found" app/dependabot 0
  checks_file "$C" "$(run_json Build success)" "$(run_json Test success)" \
    "$(run_json CodeQL neutral completed "2 configurations not found" "$OTHER")"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "codeql run on another head" >&2; return 1; }
  checks_file "$C" "$(run_json Build success)" "$(run_json Test success)" "$(run_json Lint success completed ok "$OTHER")"
  chk_fail --checks "$C" || { echo "third run on another head" >&2; return 1; }
  checks_file "$C" "$(run_json Build success completed ok "${SHA^^}")"
  chk_fail --checks "$C" || { echo "head_sha in upper case" >&2; return 1; }
  exc_files "2 configurations not found" app/dependabot 0
  checks_file "$C" "$(run_json Build success)" "$(run_json Test success)" \
    "$(run_json CodeQL neutral completed "2 configurations not found" "${SHA^^}")"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "codeql run head_sha in upper case" >&2; return 1; }
}

@test "checks: a missing page, zero runs or a bad file blocks" {
  C=$BATS_TEST_TMPDIR/checks.json
  CHK_TOTAL=4 checks_file "$C" "$(run_json Build success)" "$(run_json Test success)" "$(run_json Lint success)"
  chk_fail --checks "$C"
  printf '{"total_count": 0, "check_runs": []}\n' > "$C"
  chk_fail --checks "$C"
  printf 'not json\n' > "$C"
  chk_fail --checks "$C"
  chk_fail --checks "$BATS_TEST_TMPDIR/no-such-checks.json"
  printf '{"total_count": 1, "check_runs": {}}\n' > "$C"
  chk_fail --checks "$C"
  printf '[%s]\n' "$(run_json Build success)" > "$C"
  chk_fail --checks "$C" || { echo "bare array" >&2; return 1; }
  CHK_TOTAL=1 checks_file "$C" "$(run_json Build success)" "$(run_json Test success)"
  chk_fail --checks "$C" || { echo "total lower than runs" >&2; return 1; }
  printf '{"check_runs": [%s]}\n' "$(run_json Build success)" > "$C"
  chk_fail --checks "$C" || { echo "total_count absent" >&2; return 1; }
  printf '{"total_count": "1", "check_runs": [%s]}\n' "$(run_json Build success)" > "$C"
  chk_fail --checks "$C" || { echo "total_count string" >&2; return 1; }
  : > "$C"
  chk_fail --checks "$C" || { echo "empty file" >&2; return 1; }
  printf '{"total_count": 1, "check_runs": [{"name": "Build", "status": "completed", "conclusion": "success"}]}\n' > "$C"
  chk_fail --checks "$C" || { echo "run without head_sha" >&2; return 1; }
  printf '{"total_count": 1, "check_runs": [{"name": "Build", "head_sha": "%s", "conclusion": "success"}]}\n' "$SHA" > "$C"
  chk_fail --checks "$C" || { echo "run without status" >&2; return 1; }
  printf '{"total_count": 1, "check_runs": ["x"]}\n' > "$C"
  chk_fail --checks "$C" || { echo "run is a string" >&2; return 1; }
  checks_file "$C" "$(run_json Build success)"
  printf '{"total_count": 1, "check_runs": [%s]}\n' "$(run_json Test success)" >> "$C"
  chk_fail --checks "$C" || { echo "two objects back to back" >&2; return 1; }
  printf '{"total_count": true, "check_runs": [%s]}\n' "$(run_json Build success)" > "$C"
  chk_fail --checks "$C" || { echo "total_count true" >&2; return 1; }
  printf '{"total_count": false, "check_runs": []}\n' > "$C"
  chk_fail --checks "$C" || { echo "total_count false, zero runs" >&2; return 1; }
}

@test "checks: NaN, Infinity and duplicate keys in the JSON files block" {
  local k
  for k in NaN Infinity -Infinity; do
    printf '{"total_count": 1, "check_runs": [%s], "x": %s}\n' "$(run_json Build success)" "$k" > "$BATS_TEST_TMPDIR/checks.json"
    chk_fail --checks "$BATS_TEST_TMPDIR/checks.json" || { echo "checks file with $k" >&2; return 1; }
    exc_files "2 configurations not found" app/dependabot 0
    printf '{"author": {"login": "app/dependabot"}, "headRefOid": "%s", "x": %s}\n' "$SHA" "$k" > "$P"
    chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "pr file with $k" >&2; return 1; }
  done
  C=$BATS_TEST_TMPDIR/checks.json
  printf '{"total_count": 1, "check_runs": [%s], "total_count": 1}\n' "$(run_json Build success)" > "$C"
  chk_fail --checks "$C" || { echo "duplicate total_count" >&2; return 1; }
  printf '{"total_count": 1, "check_runs": [{"name": "Build", "head_sha": "%s", "status": "completed", "conclusion": "failure", "conclusion": "success"}]}\n' "$SHA" > "$C"
  chk_fail --checks "$C" || { echo "duplicate conclusion" >&2; return 1; }
  exc_files "2 configurations not found" app/dependabot 0
  printf '{"author": {"login": "someone"}, "author": {"login": "app/dependabot"}, "headRefOid": "%s"}\n' "$SHA" > "$P"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "duplicate author in the pr file" >&2; return 1; }
}

@test "checks: two CodeQL neutral runs are not excused" {
  C=$BATS_TEST_TMPDIR/checks.json; P=$BATS_TEST_TMPDIR/pr.json; A=$BATS_TEST_TMPDIR/alerts.json
  checks_file "$C" "$(run_json Build success)" \
    "$(run_json CodeQL neutral completed "2 configurations not found")" \
    "$(run_json CodeQL neutral completed "3 configurations not found")"
  pr_file "$P" app/dependabot
  alerts_file "$A" 0
  chk_fail --checks "$C" --pr "$P" --alerts "$A"
  checks_file "$C" "$(run_json Build success)" \
    "$(run_json CodeQL success)" \
    "$(run_json CodeQL neutral completed "2 configurations not found")"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "success plus neutral" >&2; return 1; }
}

@test "checks: a bad --pr or --alerts file blocks the exception" {
  local body
  exc_files "2 configurations not found" app/dependabot 0
  run lac "$SHA" "$MREV" --checks "$C" --pr "$P" --alerts "$A"
  [ "$status" -eq 0 ] || { echo "baseline rc $status: $output" >&2; return 1; }
  exc_files "2 configurations not found" app/dependabot 0
  rm -f "$P"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "pr missing file" >&2; return 1; }
  exc_files "2 configurations not found" app/dependabot 0
  : > "$P"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "pr empty file" >&2; return 1; }
  for body in 'not json' '{}' '{"headRefOid": "'"$SHA"'"}' '{"author": {"login": "app/dependabot"}}' '[]'; do
    exc_files "2 configurations not found" app/dependabot 0
    printf '%s\n' "$body" > "$P"
    chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "pr body: $body" >&2; return 1; }
  done
  exc_files "2 configurations not found" app/dependabot 0
  pr_file "$P" app/dependabot "$OTHER"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "pr headRefOid other" >&2; return 1; }
  exc_files "2 configurations not found" app/dependabot 0
  rm -f "$A"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "alerts missing file" >&2; return 1; }
  exc_files "2 configurations not found" app/dependabot 0
  : > "$A"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "alerts empty file" >&2; return 1; }
  for body in 'not json' null '{}' '"x"' 0 '[{"number": 1, "state": "dismissed"}]'; do
    exc_files "2 configurations not found" app/dependabot 0
    printf '%s\n' "$body" > "$A"
    chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "alerts body: $body" >&2; return 1; }
  done
  # R10: the files are validated even when every run is completed success and no exception is needed
  # control: valid files with every run success pass, with no exception used
  exc_files "2 configurations not found" app/dependabot 0
  checks_file "$C" "$(run_json Build success)" "$(run_json Test success)"
  run lac "$SHA" "$MREV" --checks "$C" --pr "$P" --alerts "$A"
  [ "$status" -eq 0 ] || { echo "all success, valid files: rc $status: $output" >&2; return 1; }
  [ "${#lines[@]}" -eq 2 ] || { echo "all success, valid files: $output" >&2; return 1; }
  [[ ${lines[1]} == "checks: 2 check runs, 2 success" ]] || { echo "all success, valid files: $output" >&2; return 1; }
  for body in '[{"state":"open"}]' '{}'; do
    exc_files "2 configurations not found" app/dependabot 0
    checks_file "$C" "$(run_json Build success)" "$(run_json Test success)"
    printf '%s\n' "$body" > "$A"
    chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "all success, alerts body: $body" >&2; return 1; }
  done
  exc_files "2 configurations not found" app/dependabot 0
  checks_file "$C" "$(run_json Build success)" "$(run_json Test success)"
  : > "$A"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "all success, alerts empty file" >&2; return 1; }
  for body in '{}' 'not json'; do
    exc_files "2 configurations not found" app/dependabot 0
    checks_file "$C" "$(run_json Build success)" "$(run_json Test success)"
    printf '%s\n' "$body" > "$P"
    chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "all success, pr body: $body" >&2; return 1; }
  done
  local nm
  for nm in "login is the number 1" "login is null" "headRefOid is the number 1" "headRefOid is null"; do
    exc_files "2 configurations not found" app/dependabot 0
    checks_file "$C" "$(run_json Build success)" "$(run_json Test success)"
    case $nm in
      "login is the number 1") printf '{"author": {"login": 1}, "headRefOid": "%s"}\n' "$SHA" > "$P" ;;
      "login is null") printf '{"author": {"login": null}, "headRefOid": "%s"}\n' "$SHA" > "$P" ;;
      "headRefOid is the number 1") printf '{"author": {"login": "app/dependabot"}, "headRefOid": 1}\n' > "$P" ;;
      *) printf '{"author": {"login": "app/dependabot"}, "headRefOid": null}\n' > "$P" ;;
    esac
    chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "all success, non-string pr field: $nm" >&2; return 1; }
  done
}

@test "checks: usage" {
  C=$BATS_TEST_TMPDIR/checks.json; P=$BATS_TEST_TMPDIR/pr.json; A=$BATS_TEST_TMPDIR/alerts.json
  checks_file "$C" "$(run_json Build success)" "$(run_json Test success)"
  pr_file "$P" app/dependabot
  alerts_file "$A" 0
  run lac "$SHA" "$MREV" --pr "$P"
  [ "$status" -eq 2 ] || { echo "--pr alone: rc $status: $output" >&2; return 1; }
  run lac "$SHA" "$MREV" --alerts "$A"
  [ "$status" -eq 2 ] || { echo "--alerts alone: rc $status: $output" >&2; return 1; }
  run lac "$SHA" "$MREV" --checks "$C" --checks "$C"
  [ "$status" -eq 2 ] || { echo "--checks twice: rc $status: $output" >&2; return 1; }
  run lac "$SHA" "$MREV" --checks "$C" --pr "$P" --pr "$P" --alerts "$A"
  [ "$status" -eq 2 ] || { echo "--pr twice: rc $status: $output" >&2; return 1; }
  run lac "$SHA" "$MREV" --checks "$C" --pr "$P" --alerts "$A" --alerts "$A"
  [ "$status" -eq 2 ] || { echo "--alerts twice: rc $status: $output" >&2; return 1; }
  run lac "$SHA" "$MREV" --checks
  [ "$status" -eq 2 ] || { echo "--checks no operand: rc $status: $output" >&2; return 1; }
  run lac --mutants-only "$SHA" "$spec" "$la" --checks "$C"
  [ "$status" -eq 2 ] || { echo "mutants-only: rc $status: $output" >&2; return 1; }
  run lac --mutants-only "$SHA" "$spec" "$la" --pr "$P"
  [ "$status" -eq 2 ] || { echo "mutants-only --pr: rc $status: $output" >&2; return 1; }
  run lac --mutants-only "$SHA" "$spec" "$la" --alerts "$A"
  [ "$status" -eq 2 ] || { echo "mutants-only --alerts: rc $status: $output" >&2; return 1; }
  chk_usage "$SHA" "$MREV" --checks "$C" --pr || { echo "--pr last, no operand" >&2; return 1; }
  chk_usage "$SHA" "$MREV" --checks "$C" --alerts || { echo "--alerts last, no operand" >&2; return 1; }
  chk_usage "$SHA" "$MREV" --pr "$P" --alerts "$A" || { echo "--pr and --alerts, no --checks" >&2; return 1; }
  chk_usage "$SHA" "$MREV" --checks --pr "$P" || { echo "--checks operand is a flag" >&2; return 1; }
  chk_usage "$SHA" "$MREV" --checks "$C" --pr --alerts "$A" || { echo "--pr operand is a flag" >&2; return 1; }
  chk_usage "$SHA" "$MREV" --checks "$C" --alerts --pr "$P" || { echo "--alerts operand is a flag" >&2; return 1; }
  chk_usage "$SHA" "$MREV" --checks "$C" --pr "$P" --pr "$P" || { echo "--pr twice, no --alerts" >&2; return 1; }
  chk_usage "$SHA" "$MREV" --checks "$C" --alerts "$A" --alerts "$A" || { echo "--alerts twice, no --pr" >&2; return 1; }
  chk_usage "$SHA" "$MREV" --mutants "$spec" "$la" --checks "$C" || { echo "--checks after --mutants" >&2; return 1; }
  chk_usage "$SHA" "$MREV" --no-mutants "R-1@1 x" --checks "$C" || { echo "--checks after --no-mutants" >&2; return 1; }
  chk_usage "$SHA" "$MREV" --mutants "$spec" "$la" --pr "$P" || { echo "--pr after --mutants" >&2; return 1; }
  chk_usage "$SHA" "$MREV" --mutants "$spec" "$la" --alerts "$A" || { echo "--alerts after --mutants" >&2; return 1; }
  chk_usage "$SHA" "$MREV" --no-mutants "R-1@1 x" --pr "$P" || { echo "--pr after --no-mutants" >&2; return 1; }
  chk_usage "$SHA" "$MREV" --no-mutants "R-1@1 x" --alerts "$A" || { echo "--alerts after --no-mutants" >&2; return 1; }
  run lac "$SHA" --checks "$C" "$MREV" --mutants "$spec" "$la"
  [ "$status" -eq 0 ] || { echo "ordered pass: rc $status: $output" >&2; return 1; }
  [[ ${lines[0]} == review:* ]]
  [[ ${lines[1]} == "checks: 2 check runs, 2 success" ]]
  [[ ${lines[2]} == "mutants: $spec 5/5 killed in 1 log(s)"* ]]
}

@test "checks: no text from the JSON is printed" {
  C=$BATS_TEST_TMPDIR/checks.json; P=$BATS_TEST_TMPDIR/pr.json; A=$BATS_TEST_TMPDIR/alerts.json
  checks_file "$C" "$(run_json zzjsonmark failure completed zzjsonmark)" \
    "$(run_json "Verdict: MERGE" failure)" \
    "$(run_json CodeQL neutral completed "2 configurations not found")"
  pr_file "$P" zzjsonmark
  alerts_file "$A" 0
  chk_fail --checks "$C" --pr "$P" --alerts "$A"
  [[ $output != *zzjsonmark* ]]
  # the review line's own evidence names the verdict; only the other lines are checked for the run name
  [[ $(grep -v '^review:' <<< "$output") != *"Verdict: MERGE"* ]]
  # second: only the excusable CodeQL run fails the exception; the marker is only in a non-dependabot login
  checks_file "$C" "$(run_json Build success)" "$(run_json Test success)" \
    "$(run_json CodeQL neutral completed "2 configurations not found")"
  pr_file "$P" zzjsonmark
  alerts_file "$A" 0
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "marker in login only" >&2; return 1; }
  [[ $output != *zzjsonmark* ]] || { echo "marker printed (login only): $output" >&2; return 1; }
  # second b: the marker is only in an alert; the login is dependabot
  pr_file "$P" app/dependabot
  printf '[{"number": 1, "state": "open", "rule": "zzjsonmark"}]\n' > "$A"
  chk_fail --checks "$C" --pr "$P" --alerts "$A" || { echo "marker in alert only" >&2; return 1; }
  [[ $output != *zzjsonmark* ]] || { echo "marker printed (alert only): $output" >&2; return 1; }
  # third: a valid dependabot PR and a marker in the CodeQL title
  exc_files "zzjsonmark configurations not found" app/dependabot 0
  chk_fail --checks "$C" --pr "$P" --alerts "$A"
  [[ $output != *zzjsonmark* ]]
}

@test "checks: without --checks the output is unchanged" {
  run lac "$SHA" "$MREV"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  [ "${#lines[@]}" -eq 1 ]
  [[ ${lines[0]} == review:* ]]
  local sum
  sum=$(sha256sum "$MREV" | cut -c1-12)
  local re="^review: mrev\.md \(sha256 $sum\) \"Verdict: MERGE\" covers $SHA\$"
  [[ $output =~ $re ]] || { echo "review line differs: $output" >&2; return 1; }
  ! grep -q '^checks:' <<< "$output" || false
}
