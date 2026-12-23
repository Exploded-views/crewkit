#!/usr/bin/env bats
# tools/scrub.sh and its exact-value allowlist, .scrub-allow at the repo root. A finding is exempt
# only if the sha256 of the exact matched value is listed for that rule; everything else still
# counts. Every value here is a made-up fixture, assembled from pieces so this file holds no
# literal that the scrub itself would flag.

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  T="$BATS_TEST_TMPDIR/t"
  git init -q -b main "$T"
  cd "$T" || return 1
  export GIT_AUTHOR_NAME=dev GIT_AUTHOR_EMAIL=dev@example.com GIT_COMMITTER_NAME=dev GIT_COMMITTER_EMAIL=dev@example.com
  CANARY="zorb""laxian"
  export SCRUB_DENYLIST="$BATS_TEST_TMPDIR/denylist.txt"
  printf '%s\n' "$CANARY" > "$SCRUB_DENYLIST"
  ACCT="a1b2c3d4""e5f60718""293a4b5c""6d7e8f90"     # 32 hex
  OTHER="f0e1d2c3""b4a59687""78695a4b""3c2d1e0f"    # 32 hex
  UU="11111111-2222-3333-4444-""555555""555555"
  # Made-up email fixtures on a .test domain the scrub does not exempt, assembled so this file
  # holds no literal address.
  LOCAL="jo""e.fix"
  DOM="mail-fixt""ure.test"
  ADDR="$LOCAL""@""$DOM"
  ADDR2="sa""m.fix""@""$DOM"
  echo hello > readme.txt
  git add readme.txt && git commit -qm first
}

# Restore the mode of a file a test made unreadable, so the temp dir can be removed.
teardown() { chmod 644 "$T/unreadable.txt" 2>/dev/null || true; }

# hash_of VALUE: the sha256 of the exact value, nothing else on stdout.
hash_of() { printf %s "$1" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1; }
# allow VALUE RULE [REASON]: append one reviewed line to .scrub-allow.
allow() { printf 'sha256:%s  %s  %s\n' "$(hash_of "$1")" "$2" "${3:-made-up fixture}" >> .scrub-allow; }
commit_all() { git add -A && git commit -qm c; }
scrub() { run "$REPO/tools/scrub.sh" "$@"; }
no_value() { # no fixture value, hash line or denylist term in the output
  [[ $output != *"$ACCT"* && $output != *"$OTHER"* && $output != *"$CANARY"* && $output != *"$UU"* ]] \
    || { echo "a value was printed"; return 1; }
  [[ $output != *"$ADDR"* && $output != *"$ADDR2"* && $output != *"$LOCAL"* && $output != *"$DOM"* ]] \
    || { echo "an email fixture was printed"; return 1; }
}
# allow_lit VALUE [RULE] [REASON]: append one literal line to .scrub-allow (rule defaults to email).
allow_lit() { printf 'literal:%s  %s  %s\n' "$1" "${2:-email}" "${3:-made-up fixture}" >> .scrub-allow; }
# counted RULE FILE N: the last scrub output has a finding line for RULE in FILE with count N.
counted() { printf '%s\n' "$output" | grep -Eq "^ +$1 +$2 +$3\$"; }

# need_utf8: set UTF8_LOC to the first UTF-8 locale this host lists (en_US.UTF-8, C.UTF-8,
# en_US.utf8, C.utf8; compared case-insensitively, "UTF-8" and "utf8" spellings both accepted), or
# skip the test. When none is listed and CI is non-empty it prints a line naming the problem to
# stderr and returns 1 (the test fails) instead of skipping. Called in the test body, not in a
# subshell, so the skip takes effect.
need_utf8() {
  local want have cand listed
  have=$(locale -a 2>/dev/null | tr 'A-Z' 'a-z' | tr -d '-')
  UTF8_LOC=
  for want in en_US.UTF-8 C.UTF-8 en_US.utf8 C.utf8; do
    cand=$(printf '%s' "$want" | tr 'A-Z' 'a-z' | tr -d '-')
    listed=$(printf '%s\n' "$have" | grep -Fx -- "$cand" || true)
    if [[ -n $listed ]]; then UTF8_LOC=$want; break; fi
  done
  if [[ -z $UTF8_LOC && -n ${CI:-} ]]; then
    echo "need_utf8: CI needs a UTF-8 locale (en_US.UTF-8, C.UTF-8, en_US.utf8, C.utf8) and locale -a lists none" >&2
    return 1
  fi
  [[ -n $UTF8_LOC ]] || skip "no UTF-8 locale (en_US.UTF-8, C.UTF-8, en_US.utf8, C.utf8) is listed by locale -a on this host"
  # Use the host's own spelling of the name.
  local real
  while IFS= read -r real; do
    if [[ $(printf '%s' "$real" | tr 'A-Z' 'a-z' | tr -d '-') == "$(printf '%s' "$UTF8_LOC" | tr 'A-Z' 'a-z' | tr -d '-')" ]]; then UTF8_LOC=$real; break; fi
  done < <(locale -a 2>/dev/null)
}

@test "baseline: an unlisted 32-hex id and a uuid are flagged" {
  printf 'account = %s\nzone %s\n' "$ACCT" "$UU" > cfg.txt; commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *long-hex*cfg.txt*" 1"* ]]
  [[ $output == *uuid*cfg.txt*" 1"* ]]
}

@test "a listed value passes, for each rule it is listed under" {
  printf 'account = %s\nzone %s\n"id": "%s"\n' "$ACCT" "$UU" "$ACCT" > cfg.txt
  allow "$ACCT" long-hex "an account id"; allow "$UU" uuid "a zone id"
  commit_all
  scrub
  [ "$status" -eq 0 ]
  [[ $output == *clean* ]]
}

@test "the same value listed under a different rule still fails" {
  printf 'account = %s\nzone %s\n' "$ACCT" "$UU" > cfg.txt
  allow "$ACCT" uuid; allow "$UU" long-hex
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *long-hex*cfg.txt*" 1"* ]]
  [[ $output == *uuid*cfg.txt*" 1"* ]]
}

@test "a one-character change to the value fails" {
  printf 'account = %s1\nlonger %s0\nzone %s\n' "${ACCT%?}" "$ACCT" "${UU%?}6" > cfg.txt
  allow "$ACCT" long-hex; allow "$UU" uuid
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *long-hex*cfg.txt*" 2"* ]]
  [[ $output == *uuid*cfg.txt*" 1"* ]]
}

@test "a one-character change to the listed hash fails" {
  printf 'account = %s\n' "$ACCT" > cfg.txt
  h=$(hash_of "$ACCT"); last=${h: -1}; if [[ $last == 0 ]]; then alt=1; else alt=0; fi
  printf 'sha256:%s%s  long-hex  a near miss\n' "${h%?}" "$alt" > .scrub-allow
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *long-hex*cfg.txt*" 1"* ]]
}

@test "a malformed .scrub-allow line fails closed, names its line, and prints nothing from it" {
  h=$(hash_of "$ACCT"); up=$(printf %s "$h" | tr a-f A-F)
  printf 'account = %s\n' "$ACCT" > cfg.txt
  local i=0 bad
  local -a shapes=(
    "sha1:${h}  long-hex  leakword"
    "sha256:${up}  long-hex  leakword"
    "sha256:${h:1}  long-hex  leakword"
    "sha256:${h}0  long-hex  leakword"
    "sha256:${h}  bogusleakrule  leakword"
    "sha256:${h}  long-hex"
    "sha256:${h}  long-hex  "
    "sha256:${h} long-hex leakword"
    "sha256:${h}   long-hex  leakword"
    "sha256:${h}  long-hex   leakword"
    $'sha256:'"${h}"$'\tlong-hex\tleakword'
    " sha256:${h}  long-hex  leakword"
    "sha256:${h}  Long-Hex  leakword"
    "${h}  long-hex  leakword"
    "sha256:${h}  long-hex  leakword"$'\r'
  )
  for bad in "${shapes[@]}"; do
    i=$((i + 1))
    printf '# reviewed ids\n\n%s\n' "$bad" > .scrub-allow
    commit_all || true
    scrub
    [ "$status" -ne 0 ] || { echo "shape $i passed"; return 1; }
    [[ $output == *".scrub-allow line 3"* ]] || { echo "shape $i: no line number: $output"; return 1; }
    if (( i == 5 )); then want="rule-not-allowed"; else want=malformed; fi
    [[ $output == *"$want"* ]] || { echo "shape $i: wrong refusal: $output"; return 1; }
    [[ $output != *leakword* && $output != *bogusleakrule* && $output != *"$h"* ]] || { echo "shape $i printed its line"; return 1; }
  done
}

@test "a .scrub-allow with a NUL byte fails closed" {
  printf 'account = %s\n' "$ACCT" > cfg.txt
  printf 'sha256:%s  long-hex  ok\0\n' "$(hash_of "$ACCT")" > .scrub-allow
  commit_all
  scrub
  [ "$status" -ne 0 ]
  [[ $output == *".scrub-allow"* ]]
}

@test "a denylist rule line is refused, whatever its hash" {
  printf '# one\nsha256:%s  denylist  not allowed\n' "$(hash_of "$CANARY")" > .scrub-allow
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *".scrub-allow line 2"*denylist* ]]
  no_value
}

@test "a denylist hit is never exempt, even if its hash is listed under another rule" {
  printf 'notes about %s\n' "$CANARY" > notes.txt
  allow "$CANARY" long-hex; allow "$CANARY" uuid
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *denylist*notes.txt*" 1"* ]]
  no_value
}

@test "--require-denylist still fails with no denylist, allowlist or not" {
  printf 'account = %s\n' "$ACCT" > cfg.txt; allow "$ACCT" long-hex; commit_all
  SCRUB_DENYLIST="$BATS_TEST_TMPDIR/absent.txt" scrub --require-denylist
  [ "$status" -eq 1 ]
  [[ $output == *"--require-denylist"* ]]
}

@test "a line with one allowed and one other match of the same rule still counts the other" {
  printf 'a %s b %s\nc %s d %s\n' "$ACCT" "$OTHER" "$OTHER" "$ACCT" > cfg.txt
  allow "$ACCT" long-hex
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *long-hex*cfg.txt*" 2"* ]]
  no_value
}

@test "counting is per match: two other matches count two, two allowed matches count none" {
  printf 'a %s %s\n' "$OTHER" "${OTHER%?}1" > cfg.txt
  printf 'b %s %s\n' "$ACCT" "$ACCT" > ok.txt
  allow "$ACCT" long-hex
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *long-hex*cfg.txt*" 2"* ]]
  [[ $output != *ok.txt* ]]
}

@test ".scrub-allow itself: valid lines pass" {
  allow "$ACCT" long-hex "an account id"; allow "$UU" uuid
  printf '# a comment\n\n' >> .scrub-allow
  printf 'account = %s\nzone %s\n' "$ACCT" "$UU" > cfg.txt
  commit_all
  scrub
  [ "$status" -eq 0 ]
}

@test ".scrub-allow itself: other hex in it trips, wherever it sits" {
  allow "$ACCT" long-hex "an account id"
  printf 'account = %s\n' "$ACCT" > cfg.txt
  local extra i=0
  for extra in "# $OTHER" "# $(hash_of x)" \
               "sha256:$(hash_of y)  long-hex  see $OTHER" \
               "sha256:$(hash_of y)  long-hex  and $(hash_of x)"; do
    i=$((i + 1))
    cp .scrub-allow "$BATS_TEST_TMPDIR/keep"
    printf '%s\n' "$extra" >> .scrub-allow
    commit_all
    scrub
    [ "$status" -eq 1 ] || { echo "case $i: status $status: $output"; return 1; }
    [[ $output == *long-hex*.scrub-allow*" 1"* ]] || { echo "case $i not counted: $output"; return 1; }
    cp "$BATS_TEST_TMPDIR/keep" .scrub-allow
  done
}

@test ".scrub-allow itself: a bare hash line is malformed" {
  allow "$ACCT" long-hex
  hash_of x >> .scrub-allow
  commit_all
  scrub
  [ "$status" -ne 0 ]
  [[ $output == *".scrub-allow line 2"* ]]
}

@test "other rules still apply inside .scrub-allow" {
  allow "$ACCT" long-hex "contact bob@""corp-mail.test"
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *email*.scrub-allow*" 1"* ]]
}

@test "a .scrub-allow in a subdirectory gives no exemption, and its hash lines trip" {
  printf 'account = %s\n' "$ACCT" > cfg.txt
  mkdir sub; printf 'sha256:%s  long-hex  a subdirectory copy\n' "$(hash_of "$ACCT")" > sub/.scrub-allow
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *long-hex*cfg.txt*" 1"* ]]
  [[ $output == *long-hex*sub/.scrub-allow*" 1"* ]]
}

@test "a file with another name gives no exemption" {
  printf 'account = %s\n' "$ACCT" > cfg.txt
  for n in scrub-allow .scrub-allow.txt .scrub-allow.bak .SCRUB-ALLOW .scrub_allow; do
    printf 'sha256:%s  long-hex  wrong name\n' "$(hash_of "$ACCT")" > "$n"
  done
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *long-hex*cfg.txt*" 1"* ]]
}

@test "an untracked .scrub-allow gives no exemption (it is read from the index)" {
  printf 'account = %s\n' "$ACCT" > cfg.txt; git add cfg.txt; git commit -qm cfg
  allow "$ACCT" long-hex
  scrub --all
  [ "$status" -eq 1 ]
  [[ $output == *long-hex*cfg.txt*" 1"* ]]
}

@test "--secrets-only honours the allowlist too, and still validates it" {
  printf 'account = %s\n' "$ACCT" > cfg.txt; allow "$ACCT" long-hex; commit_all
  scrub --secrets-only
  [ "$status" -eq 0 ]
  printf 'bad line\n' >> .scrub-allow; commit_all
  scrub --secrets-only
  [ "$status" -ne 0 ]
  [[ $output == *".scrub-allow line 2"* ]]
}

@test "--history honours the current .scrub-allow for old content, per rule and exact value" {
  printf 'account = %s\nother %s\n' "$ACCT" "$OTHER" > old.txt; git add old.txt; git commit -qm old
  git rm -q old.txt; git commit -qm rm
  scrub --history
  [ "$status" -eq 1 ]
  [[ $output == *long-hex*"history:blob "*" 2"* ]]
  allow "$ACCT" long-hex; commit_all
  scrub --history
  [ "$status" -eq 1 ]
  [[ $output == *long-hex*"history:blob "*" 1"* ]]
  allow "$OTHER" uuid; commit_all
  scrub --history
  [ "$status" -eq 1 ]
  [[ $output == *long-hex*"history:blob "*" 1"* ]]
  allow "$OTHER" long-hex; commit_all
  scrub --history
  [ "$status" -eq 0 ]
}

@test "--history fails closed on a malformed .scrub-allow" {
  printf 'junk\n' > .scrub-allow; commit_all
  scrub --history
  [ "$status" -ne 0 ]
  [[ $output == *".scrub-allow line 1"* ]]
}

@test "--self-test passes and reports the allowlist cases" {
  scrub --self-test
  [ "$status" -eq 0 ]
  [[ $output == *"ok    allow: listed value"* ]]
  [[ $output == *"ok    allow: denylist refused"* ]]
}

@test "only long-hex and uuid can be allowlisted: other rules are refused with a reason code" {
  local tok="gh""p_""ABCDEFGHIJKLMNOP""ABCDEFGHIJKLMNOP""abcd"
  local -a pairs=("github-token|$tok" "phone|(555) 234-""5678" "private-ip|192.168.""1.20" "email|someone@""corp-mail.test"
                  "llm-api-key|s""k-ant-ABCDEFGHIJKLMNOPQRSTUV" "home-path|/home/""alice/x")
  local pair rule val
  for pair in "${pairs[@]}"; do
    rule=${pair%%|*}; val=${pair#*|}
    printf 'value: %s\n' "$val" > cfg.txt
    rm -f .scrub-allow; allow "$val" "$rule"
    commit_all || true
    scrub
    [ "$status" -ne 0 ] || { echo "$rule: passed"; return 1; }
    [[ $output == *".scrub-allow line 1"*"rule-not-allowed"* ]] || { echo "$rule: wrong refusal: $output"; return 1; }
    [[ $output != *"$val"* && $output != *"$rule "* ]] || { echo "$rule: printed"; return 1; }
    # and with the line removed the value is flagged
    rm .scrub-allow; commit_all || true
    scrub
    [ "$status" -eq 1 ]
    [[ $output == *"cfg.txt"* ]]
  done
}

@test "--history: one old blob per bad shape each count their hex" {
  local old
  for old in "phone  refused rule" "anyword  x" "long-hex"; do
    printf 'sha256:%s  %s\n' "$(hash_of "$old")" "$old" > .scrub-allow; commit_all
  done
  rm .scrub-allow; commit_all
  scrub --history
  [ "$status" -eq 1 ]
  [[ $output == *long-hex*"history:blob "*" 1"*"history:blob "*" 1"*"history:blob "*" 1"* ]]
}

@test "--history reads HEAD's .scrub-allow, not the index; the tree scan reads the index" {
  printf 'account = %s\n' "$ACCT" > cfg.txt; commit_all
  allow "$ACCT" long-hex; git add .scrub-allow          # staged only
  scrub --history
  [ "$status" -eq 1 ]                                    # history: HEAD has no allowlist
  scrub
  [ "$status" -eq 0 ]                                    # tree / pre-commit: the index counts
  git commit -qm allow
  git rm -q --cached .scrub-allow                        # now removed from the index only
  scrub --history
  [ "$status" -eq 0 ]
  scrub
  [ "$status" -eq 1 ]
  git reset -q; git add .scrub-allow
  printf 'junk\n' > .scrub-allow; git add .scrub-allow  # a bad staged edit
  scrub --history
  [ "$status" -eq 0 ]                                    # HEAD's valid file is used
  scrub
  [ "$status" -ne 0 ]
}

@test "a symlinked .scrub-allow is refused, and an uppercased listed value is still flagged" {
  printf 'account = %s\n' "$ACCT" > cfg.txt
  printf 'target\n' > elsewhere; ln -s elsewhere .scrub-allow; commit_all
  scrub
  [ "$status" -ne 0 ]
  [[ $output == *".scrub-allow line 1"* ]]
  rm .scrub-allow; allow "$ACCT" long-hex
  printf 'account = %s\n' "$(printf %s "$ACCT" | tr a-f A-F)" > cfg.txt; commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *long-hex*cfg.txt*" 1"* ]]
}

@test "a tools/scrub.sh in the scanned tree that isn't this script gets no self-exemption" {
  # The path alone must not exempt a file: the gate runs its own scrub against a clone, and the
  # clone decides what is at tools/scrub.sh. Home path, private IP and credentialed URL are all found.
  mkdir tools
  scheme="https:/""/"; colon=":"
  printf 'p=%s\nip=%s\nu=%s\n' "/hom""e/al""ice/x" "10.1.""2.3" "${scheme}user${colon}pass@example.com/x" > tools/scrub.sh
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *home-path*tools/scrub.sh* ]]
  [[ $output == *private-ip*tools/scrub.sh* ]]
  [[ $output == *url-credentials*tools/scrub.sh* ]]
}

@test "a tools/scrub.sh that is byte-identical to the running script is still exempt" {
  mkdir tools
  cp "$REPO/tools/scrub.sh" tools/scrub.sh
  commit_all
  scrub
  [ "$status" -eq 0 ]
}

@test "the known-versions list is read from the running script's directory, never the scanned tree" {
  mkdir tools
  printf 'p=%s\n' "/hom""e/al""ice/x" > tools/scrub.sh
  git add -A; git commit -qm c
  sha=$(git hash-object tools/scrub.sh)
  printf '%s  a version the tree vouches for itself\n' "$sha" > tools/scrub-known-versions.txt
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *home-path*tools/scrub.sh* ]]
}

@test "run by a relative path from a subdirectory, an identical tools/scrub.sh is still exempt" {
  mkdir tools sub
  cp "$REPO/tools/scrub.sh" tools/scrub.sh
  cp "$REPO/tools/scrub-known-versions.txt" tools/ 2>/dev/null || true
  cp "$REPO/tools/export.py" tools/export.py
  commit_all
  cd sub
  run ../tools/scrub.sh
  [ "$status" -eq 0 ]
}

@test "the known-version check hashes the file as it is, with no gitattributes conversion" {
  # A copy of the scrub with a known-versions list of its own, naming a fixture's blob. The scanned
  # tree's tools/scrub.sh holds a home path, and a clean filter maps it to the fixture on hashing:
  # the scrub must hash the bytes on disk, not what the tree's attributes turn them into.
  mkdir "$BATS_TEST_TMPDIR/s"
  cp "$REPO/tools/scrub.sh" "$BATS_TEST_TMPDIR/s/scrub.sh"
  cp "$REPO/tools/export.py" "$BATS_TEST_TMPDIR/s/export.py"
  echo "a reviewed version" > "$BATS_TEST_TMPDIR/s/fixture"
  git hash-object "$BATS_TEST_TMPDIR/s/fixture" > "$BATS_TEST_TMPDIR/s/scrub-known-versions.txt"
  mkdir tools
  printf 'p=%s\n' "/hom""e/al""ice/x" > tools/scrub.sh
  git config filter.fake.clean "cat '$BATS_TEST_TMPDIR/s/fixture'"
  printf 'tools/scrub.sh filter=fake\n' > .gitattributes
  commit_all
  run "$BATS_TEST_TMPDIR/s/scrub.sh"
  [ "$status" -eq 1 ]
  [[ $output == *home-path*tools/scrub.sh* ]]
}

# ---- exact email literals: "literal:<address>  email  <reason>" ----

@test "email literal: a listed address passes, used twice" {
  printf 'write to %s\nor again %s\n' "$ADDR" "$ADDR" > cfg.txt
  allow_lit "$ADDR" email "a fixture mailbox"
  commit_all
  scrub
  [ "$status" -eq 0 ]
  [[ $output == *clean* ]]
  no_value
}

@test "email literal: only that exact string is exempt, near misses each count one" {
  printf 'a %s\n' "x$ADDR" > prefix.txt
  printf 'a %s\n' "$LOCAL@other-fixt""ure.test" > domain.txt
  printf 'a %s\n' "$LOCAL@mail-fixt""ure.zzz" > tld.txt
  printf 'a %s\n' "$(printf %s "$ADDR" | tr a-z A-Z)" > upper.txt
  allow_lit "$ADDR" email
  commit_all
  scrub
  [ "$status" -eq 1 ]
  counted email prefix.txt 1 || { echo "prefix: $output"; return 1; }
  counted email domain.txt 1 || { echo "domain: $output"; return 1; }
  counted email tld.txt 1 || { echo "tld: $output"; return 1; }
  counted email upper.txt 1 || { echo "upper: $output"; return 1; }
  no_value
}

@test "email literal: counting is per match, a listed and an unlisted address on one line count one" {
  printf 'a %s b %s\n' "$ADDR" "$ADDR2" > cfg.txt
  allow_lit "$ADDR" email
  commit_all
  scrub
  [ "$status" -eq 1 ]
  counted email cfg.txt 1 || { echo "$output"; return 1; }
  no_value
}

@test "email literal: without the literal line the address is flagged" {
  printf 'write to %s\nor again %s\n' "$ADDR" "$ADDR" > cfg.txt
  commit_all
  scrub
  [ "$status" -eq 1 ]
  counted email cfg.txt 2 || { echo "$output"; return 1; }
  no_value
}

@test "email literal: a listed address after an address character it can't hold still counts" {
  printf 'a %s\n' "o'$ADDR" > quote.txt
  printf 'a %s\n' "ops=$ADDR" > equals.txt
  printf 'a %s\n' "ops/$ADDR" > slash.txt
  printf 'a %s\n' "a!$ADDR" > bang.txt
  allow_lit "$ADDR" email
  commit_all
  scrub
  [ "$status" -eq 1 ]
  counted email quote.txt 1 || { echo "quote: $output"; return 1; }
  counted email equals.txt 1 || { echo "equals: $output"; return 1; }
  counted email slash.txt 1 || { echo "slash: $output"; return 1; }
  counted email bang.txt 1 || { echo "bang: $output"; return 1; }
  no_value
}

@test "email literal: a listed address whose domain runs on still counts" {
  printf 'a %s\n' "${ADDR}_x" > under.txt
  printf 'a %s\n' "${ADDR}-x" > dash.txt
  printf 'a %s\n' "${ADDR}9" > digit.txt
  printf 'a %s\n' "${ADDR}.x9" > dotlabel.txt
  allow_lit "$ADDR" email
  commit_all
  scrub
  [ "$status" -eq 1 ]
  counted email under.txt 1 || { echo "under: $output"; return 1; }
  counted email dash.txt 1 || { echo "dash: $output"; return 1; }
  counted email digit.txt 1 || { echo "digit: $output"; return 1; }
  counted email dotlabel.txt 1 || { echo "dotlabel: $output"; return 1; }
  no_value
}

@test "email literal: a literal holding a non-ASCII letter is refused as malformed" {
  printf 'write to %s\n' "$ADDR" > cfg.txt
  printf 'literal:j\xc3\xa9%s  email  leakword\n' "@$DOM" > .scrub-allow
  commit_all
  run env LC_ALL=en_US.UTF-8 "$REPO/tools/scrub.sh"
  [ "$status" -ne 0 ]
  [[ $output == *".scrub-allow line 1"* ]] || { echo "no line number: $output"; return 1; }
  [[ $output == *malformed* ]] || { echo "wrong refusal: $output"; return 1; }
  [[ $output != *leakword* && $output != *"$DOM"* ]] || { echo "printed its line"; return 1; }
}

@test "email literal: a listed address after a delimiter is still exempt" {
  printf 'a %s\n' "<$ADDR>" > angle.txt
  printf 'a %s\n' "($ADDR)" > paren.txt
  printf 'a %s\n' "\"$ADDR\"" > dquote.txt
  printf 'mail: %s\n' "$ADDR" > colon.txt
  printf 'x = %s\n' "$ADDR" > assign.txt
  printf '%s is the box\n' "$ADDR" > start.txt
  printf 'write to %s.\n' "$ADDR" > period.txt
  printf 'a %s, %s\n' "$ADDR" "$ADDR2" > both.txt
  allow_lit "$ADDR" email
  allow_lit "$ADDR2" email
  commit_all
  scrub
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ $output == *clean* ]]
  no_value
}

@test "email literal: a listed address next to a non-ASCII byte still counts" {
  local UE AE
  UE=$(printf '\xc3\xbc'); AE=$(printf '\xc3\xa9')
  printf 'a %s\n' "m${UE}${ADDR}" > before-u.txt
  printf 'a %s\n' "a${AE}${ADDR}" > before-e.txt
  printf 'a %s\n' "${ADDR}${AE}" > after-e.txt
  printf 'a %s\n' "${ADDR}.${UE}ber" > after-dot-u.txt
  allow_lit "$ADDR" email
  commit_all
  need_utf8
  run env LC_ALL="$UTF8_LOC" "$REPO/tools/scrub.sh"
  [ "$status" -eq 1 ]
  counted email before-u.txt 1 || { echo "before-u: $output"; return 1; }
  counted email before-e.txt 1 || { echo "before-e: $output"; return 1; }
  counted email after-e.txt 1 || { echo "after-e: $output"; return 1; }
  counted email after-dot-u.txt 1 || { echo "after-dot-u: $output"; return 1; }
  no_value
}

@test "email literal: --history counts a listed address next to a non-ASCII byte in a removed blob" {
  local UE
  UE=$(printf '\xc3\xbc')
  printf 'a %s\n' "m${UE}${ADDR}" > old.txt; git add old.txt; git commit -qm old
  git rm -q old.txt; git commit -qm rm
  allow_lit "$ADDR" email "a fixture mailbox"; commit_all
  need_utf8
  run env LC_ALL="$UTF8_LOC" "$REPO/tools/scrub.sh" --history
  [ "$status" -eq 1 ]
  [[ $output == *email*"history:blob "*" 1"* ]] || { echo "$output"; return 1; }
  no_value
}

@test "email literal: a listed address after a default-exempt address and a non-UTF-8 byte still counts" {
  printf 'a noreply@github.com\xfc%s\n' "$ADDR" > noreply-byte.txt
  printf 'a x@example.com\xfc%s\n' "$ADDR" > example-byte.txt
  allow_lit "$ADDR" email
  commit_all
  scrub
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
  counted email noreply-byte.txt 1 || { echo "noreply-byte: $output"; return 1; }
  counted email example-byte.txt 1 || { echo "example-byte: $output"; return 1; }
  no_value
}

@test "email literal: a listed address after a default-exempt address and a space is still exempt" {
  printf 'a noreply@github.com %s\n' "$ADDR" > noreply-space.txt
  allow_lit "$ADDR" email
  commit_all
  scrub
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ $output == *clean* ]]
  no_value
}

@test "email literal: a listed address with a non-ASCII word nearby but a real delimiter between is still exempt" {
  local UE AE
  UE=$(printf '\xc3\xbc'); AE=$(printf '\xc3\xa9')
  printf 'a %s\n' "${UE} ${ADDR}" > space-before.txt
  printf 'a %s\n' "${ADDR} ${AE}" > space-after.txt
  printf 'a %s\n' "<${ADDR}>${UE}" > angle-then-u.txt
  allow_lit "$ADDR" email
  commit_all
  scrub
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ $output == *clean* ]]
  no_value
}

@test "email literal: a malformed literal line fails closed, names line 2, prints nothing of it" {
  printf 'write to %s\n' "$ADDR" > cfg.txt
  local i=0 bad
  local -a shapes=(
    "literal:*@${DOM}  email  leakword"
    "literal:@${DOM}  email  leakword"
    "literal:${DOM}  email  leakword"
    "literal:*.${DOM}  email  leakword"
    "literal:*.${ADDR}  email  leakword"
    "literal:  email  leakword"
    "literal:${LOCAL} x@${DOM}  email  leakword"
    "literal:${LOCAL}@mail-fixture.  email  leakword"
    "literal:${ADDR} email leakword"
    "literal:${ADDR}  email"
  )
  for bad in "${shapes[@]}"; do
    i=$((i + 1))
    printf '# reviewed mailboxes\n%s\n' "$bad" > .scrub-allow
    commit_all || true
    scrub
    [ "$status" -ne 0 ] || { echo "shape $i passed"; return 1; }
    [[ $output == *".scrub-allow line 2"* ]] || { echo "shape $i: no line number: $output"; return 1; }
    [[ $output == *malformed* ]] || { echo "shape $i: wrong refusal: $output"; return 1; }
    [[ $output != *leakword* && $output != *"$DOM"* && $output != *"$LOCAL"* ]] || { echo "shape $i printed its line"; return 1; }
  done
}

@test "email literal: a literal under long-hex or uuid is refused as rule-not-allowed, naming the line" {
  local r
  for r in long-hex uuid; do
    printf '# one\n' > .scrub-allow
    allow_lit "$ADDR" "$r" r
    commit_all || true
    scrub
    [ "$status" -ne 0 ] || { echo "$r passed"; return 1; }
    [[ $output == *".scrub-allow line 2"*"rule-not-allowed"* ]] || { echo "$r: wrong refusal: $output"; return 1; }
    no_value
  done
}

@test "email literal: the sha256 form for email is still rule-not-allowed" {
  printf 'write to %s\n' "$ADDR" > cfg.txt
  printf '# one\n' > .scrub-allow
  allow "$ADDR" email r
  commit_all
  scrub
  [ "$status" -ne 0 ]
  [[ $output == *".scrub-allow line 2"*"rule-not-allowed"* ]]
  no_value
}

@test "email literal: a literal under the denylist rule is refused, naming the denylist" {
  printf '# one\n' > .scrub-allow
  allow_lit "$ADDR" denylist r
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *".scrub-allow line 2"*denylist* ]]
  no_value
}

@test "email literal: an accepted literal line in .scrub-allow does not count under email" {
  allow_lit "$ADDR" email "a fixture mailbox"
  commit_all
  scrub
  [ "$status" -eq 0 ]
  no_value
}

@test "email literal: an address in the reason column of .scrub-allow still counts" {
  allow_lit "$ADDR" email "owner is $ADDR2"
  commit_all
  scrub
  [ "$status" -eq 1 ]
  counted email .scrub-allow 1 || { echo "$output"; return 1; }
  no_value
}

@test "email literal: an address in a comment line of .scrub-allow still counts" {
  printf '# contact %s\n' "$ADDR2" > .scrub-allow
  allow_lit "$ADDR" email "a fixture mailbox"
  commit_all
  scrub
  [ "$status" -eq 1 ]
  counted email .scrub-allow 1 || { echo "$output"; return 1; }
  no_value
}

@test "email literal: a listed address is exempt everywhere, a comment of .scrub-allow included" {
  printf '# contact %s\n' "$ADDR" > .scrub-allow
  allow_lit "$ADDR" email "a fixture mailbox"
  printf 'write to %s\n' "$ADDR" > cfg.txt
  commit_all
  scrub
  [ "$status" -eq 0 ]
  [[ $output == *clean* ]]
  no_value
}

@test "email literal: a literal in a subdirectory or a renamed file exempts nothing and counts there" {
  printf 'write to %s\n' "$ADDR" > cfg.txt
  mkdir sub
  printf 'literal:%s  email  a subdirectory copy\n' "$ADDR" > sub/.scrub-allow
  printf 'literal:%s  email  a backup copy\n' "$ADDR" > .scrub-allow.bak
  commit_all
  scrub
  [ "$status" -eq 1 ]
  counted email cfg.txt 1 || { echo "cfg: $output"; return 1; }
  counted email sub/.scrub-allow 1 || { echo "sub: $output"; return 1; }
  counted email .scrub-allow.bak 1 || { echo "bak: $output"; return 1; }
  no_value
}

@test "email literal: the denylist still wins over a listed literal holding a denylisted term" {
  local bad="$LOCAL.$CANARY@$DOM"
  printf 'write to %s\n' "$bad" > cfg.txt
  allow_lit "$bad" email "a fixture mailbox"
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *denylist*cfg.txt*" 1"* ]]
  [[ $output != *malformed* && $output != *"rule-not-allowed"* ]]
  no_value
}

@test "email literal: --history passes an old use once the current .scrub-allow lists it" {
  printf 'write to %s\n' "$ADDR" > old.txt; git add old.txt; git commit -qm old
  git rm -q old.txt; git commit -qm rm
  scrub --history
  [ "$status" -eq 1 ]
  [[ $output == *email*"history:blob "*" 1"* ]]
  allow_lit "$ADDR" email "a fixture mailbox"; commit_all
  scrub --history
  [ "$status" -eq 0 ]
  no_value
}

@test "email literal: --history fails closed on a malformed literal line" {
  printf 'literal:*@%s  email  leakword\n' "$DOM" > .scrub-allow; commit_all
  scrub --history
  [ "$status" -ne 0 ]
  [[ $output == *".scrub-allow line 1"* ]]
  [[ $output != *leakword* ]]
  no_value
}

@test "email literal: --self-test passes and reports a literal case" {
  scrub --self-test
  [ "$status" -eq 0 ]
  [[ $output == *"allow: literal"* ]]
}

@test "email literal: literal, long-hex and uuid lines mix in one file and each works" {
  printf 'account = %s\nzone %s\nwrite to %s\n' "$ACCT" "$UU" "$ADDR" > cfg.txt
  allow "$ACCT" long-hex "an account id"
  allow_lit "$ADDR" email "a fixture mailbox"
  allow "$UU" uuid "a zone id"
  commit_all
  scrub
  [ "$status" -eq 0 ]
  [[ $output == *clean* ]]
  no_value
}

@test "email literal: a failing left boundary check fails the scan closed" {
  printf '%s\n' "$ADDR" > cfg.txt
  allow_lit "$ADDR" email "a fixture mailbox"
  commit_all
  # A stub grep first on PATH: it exits 2 only when the argument right after -e ends in {2,}
  # (the left-context grep in email_edge_hits) and otherwise runs the real grep unchanged.
  local real bin oldpath
  real=$(command -v grep)
  bin="$BATS_TEST_TMPDIR/stubbin-left"
  mkdir -p "$bin"
  printf '#!/bin/sh\nprev=\nfor a in "$@"; do\n  if [ "$prev" = "-e" ]; then\n    case $a in %s) exit 2;; esac\n  fi\n  prev=$a\ndone\nexec %s "$@"\n' "*{2,}" "$real" > "$bin/grep"
  chmod +x "$bin/grep"
  oldpath=$PATH
  PATH="$bin:$PATH"
  scrub
  PATH=$oldpath
  [ "$status" -eq 1 ]
  [[ $output == *"boundary check failed"* ]] || { echo "$output"; return 1; }
  [[ $output != *clean* ]] || { echo "$output"; return 1; }
}

@test "email literal: a failing right boundary check fails the scan closed" {
  printf '%s\n' "$ADDR" > cfg.txt
  allow_lit "$ADDR" email "a fixture mailbox"
  commit_all
  # Same shape, but the stub exits 2 only when the argument right after -e ends in ) (the
  # right-context grep in email_edge_hits); every other grep call runs the real grep unchanged.
  local real bin oldpath
  real=$(command -v grep)
  bin="$BATS_TEST_TMPDIR/stubbin-right"
  mkdir -p "$bin"
  printf '#!/bin/sh\nprev=\nfor a in "$@"; do\n  if [ "$prev" = "-e" ]; then\n    case $a in %s) exit 2;; esac\n  fi\n  prev=$a\ndone\nexec %s "$@"\n' "*')'" "$real" > "$bin/grep"
  chmod +x "$bin/grep"
  oldpath=$PATH
  PATH="$bin:$PATH"
  scrub
  PATH=$oldpath
  [ "$status" -eq 1 ]
  [[ $output == *"boundary check failed"* ]] || { echo "$output"; return 1; }
  [[ $output != *clean* ]] || { echo "$output"; return 1; }
}

# tr_fail_stub N: put a stub tr first on PATH (PATH is restored by the caller). It exits 1 on the
# Nth call whose arguments are exactly \000 and \200 (backslash and digits, as the boundary check in
# email_edge_hits passes them) and otherwise runs the real tr unchanged. Call 1 is the left-context
# capture of the first stream checked (the tree's path list, not cfg.txt), call 2 its right-context
# capture.
tr_fail_stub() {
  local real bin
  real=$(command -v tr)
  bin="$BATS_TEST_TMPDIR/stubbin-tr-$1"
  mkdir -p "$bin"
  printf '#!/bin/sh\nif [ "$#" -eq 2 ] && [ "$1" = %s ] && [ "$2" = %s ]; then\n  c=$(cat %s 2>/dev/null || echo 0)\n  c=$((c + 1))\n  echo "$c" > %s\n  if [ "$c" -eq %s ]; then exit 1; fi\nfi\nexec %s "$@"\n' \
    "'\\000'" "'\\200'" "$bin/count" "$bin/count" "$1" "$real" > "$bin/tr"
  chmod +x "$bin/tr"
  STUB_TR_BIN=$bin
}

@test "email literal: a tr failure in the boundary check fails closed" {
  printf '%s\n' "$ADDR" > cfg.txt
  allow_lit "$ADDR" email "a fixture mailbox"
  commit_all
  # The stub fails the first \000 \200 call: the left-context capture of the first stream checked
  # (the tree's path list, not cfg.txt).
  local oldpath=$PATH
  tr_fail_stub 1
  PATH="$STUB_TR_BIN:$PATH"
  scrub
  PATH=$oldpath
  [ "$status" -eq 1 ]
  [[ $output == *"boundary check failed"* ]] || { echo "$output"; return 1; }
  [[ $output != *clean* ]] || { echo "$output"; return 1; }
}

@test "email literal: a tr failure in the right boundary check fails closed" {
  printf '%s\n' "$ADDR" > cfg.txt
  allow_lit "$ADDR" email "a fixture mailbox"
  commit_all
  # The stub lets the left capture through and fails the second call: the right-context capture of
  # the first stream checked (the tree's path list, not cfg.txt).
  local oldpath=$PATH
  tr_fail_stub 2
  PATH="$STUB_TR_BIN:$PATH"
  scrub
  PATH=$oldpath
  [ "$status" -eq 1 ]
  [[ $output == *"boundary check failed"* ]] || { echo "$output"; return 1; }
  [[ $output != *clean* ]] || { echo "$output"; return 1; }
}

@test "email literal: an unreadable file in the boundary check prints no script path" {
  [ "$(id -u)" -ne 0 ] || skip "root reads any file"
  printf '%s\n' "$ADDR" > unreadable.txt
  allow_lit "$ADDR" email "a fixture mailbox"
  commit_all
  chmod 000 unreadable.txt
  SCRUB_DENYLIST="$BATS_TEST_TMPDIR/none" scrub
  chmod 644 unreadable.txt
  [ "$status" -eq 1 ]
  [[ $output == *"boundary check failed"* ]] || { echo "$output"; return 1; }
  [[ $output != *"$REPO"* ]] || { echo "$output"; return 1; }
}

@test "email literal: --history counts an address from an old literal line the current list no longer holds" {
  allow_lit "$ADDR" email "a fixture mailbox"
  commit_all
  printf '# no mailboxes listed\n' > .scrub-allow
  commit_all
  scrub --history
  [ "$status" -eq 1 ]
  [[ $output == *email*history:blob*" 1"* ]] || { echo "$output"; return 1; }
  no_value
}

@test "email literal: a NUL byte right before a listed address counts" {
  printf 'a \000%s\n' "$ADDR" > nul-before.txt
  allow_lit "$ADDR" email
  commit_all
  scrub
  [ "$status" -eq 1 ]
  counted email nul-before.txt 1 || { echo "$output"; return 1; }
  no_value
}

@test "email literal: a NUL byte right after a listed address counts" {
  printf 'a %s\000x\n' "$ADDR" > nul-after.txt
  allow_lit "$ADDR" email
  commit_all
  scrub
  [ "$status" -eq 1 ]
  counted email nul-after.txt 1 || { echo "$output"; return 1; }
  no_value
}

@test "email literal: a NUL next to a listed address prints no shell warning and no script path" {
  printf 'a \000%s\n' "$ADDR" > nul-before.txt
  printf 'a %s\000x\n' "$ADDR" > nul-after.txt
  allow_lit "$ADDR" email
  commit_all
  scrub
  [ "$status" -eq 1 ]
  [[ $output != *"null byte"* ]] || { echo "$output"; return 1; }
  [[ $output != *warning* ]] || { echo "$output"; return 1; }
  [[ $output != *"$REPO"* ]] || { echo "$output"; return 1; }
  no_value
}

# An existing test already pins "a listed address directly followed by -" (the
# dash.txt case of "a listed address whose domain runs on still counts"), so no hyphen test is added.
# Nothing pins a dot directly before a listed address, or two listed addresses sharing a dot-ended prefix.

@test "email literal: a dot attached before a listed address counts" {
  printf 'see.%s\n' "$ADDR" > dot-before.txt
  allow_lit "$ADDR" email
  commit_all
  scrub
  [ "$status" -eq 1 ]
  counted email dot-before.txt 1 || { echo "$output"; return 1; }
  no_value
}

@test "email literal: the longer of two listed addresses that share a dot-ended prefix always counts" {
  local LONGER="$ADDR"".zz"
  allow_lit "$ADDR" email
  allow_lit "$LONGER" email
  printf 'a %s\n' "$LONGER" > longer.txt
  printf 'a %s\n' "$ADDR" > shorter.txt
  commit_all
  scrub
  [ "$status" -eq 1 ]
  counted email longer.txt 1 || { echo "$output"; return 1; }
  [[ $output != *shorter.txt* ]] || { echo "$output"; return 1; }
}

@test "need_utf8 fails, not skips, in CI when no UTF-8 locale is listed" {
  mkdir -p "$BATS_TEST_TMPDIR/nolocale"
  printf '#!/bin/sh\nprintf "C\\nPOSIX\\n"\n' > "$BATS_TEST_TMPDIR/nolocale/locale"
  chmod +x "$BATS_TEST_TMPDIR/nolocale/locale"
  PATH="$BATS_TEST_TMPDIR/nolocale:$PATH" CI=true run need_utf8
  [ "$status" -ne 0 ]
  [[ $output == *UTF-8* ]]
}

@test "email literal: --history counts a listed address followed by a non-ASCII byte in a removed blob" {
  local AE
  AE=$(printf '\xc3\xa9')
  printf 'a %s\n' "${ADDR}${AE}" > old.txt; git add old.txt; git commit -qm old
  git rm -q old.txt; git commit -qm rm
  allow_lit "$ADDR" email "a fixture mailbox"; commit_all
  need_utf8
  run env LC_ALL="$UTF8_LOC" "$REPO/tools/scrub.sh" --history
  [ "$status" -eq 1 ]
  [[ $output == *email*"history:blob "*" 1"* ]] || { echo "$output"; return 1; }
  no_value
}
