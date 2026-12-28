#!/usr/bin/env bats
# tools/scrub.sh checks the denylist against the same extra views of each file's text that the export
# check reads (tools/export.py name_views): raw, folded, percent-decoded, markup-stripped after HTML
# unescape, and the kept view. So a line only those views catch cannot pass the scrub. The scrub never
# prints a matched text or a pattern. Every denylist here is synthetic, made in the test's temp
# directory; the stand-in term is assembled at runtime so this file holds no literal the scrub flags.

bats_require_minimum_version 1.5.0

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  T="$BATS_TEST_TMPDIR/t"
  git init -q -b main "$T"
  cd "$T" || return 1
  export GIT_AUTHOR_NAME=dev GIT_AUTHOR_EMAIL=dev@example.com GIT_COMMITTER_NAME=dev GIT_COMMITTER_EMAIL=dev@example.com
  TERM_A="zebra""-corp"            # the stand-in pattern, plain
  ENC_PCT="zebra%2D""corp"         # percent-encoded hyphen: only the percent-decoded view joins it
  ENC_ENT="zebra&#45;""corp"       # HTML entity for the hyphen: only the unescaped views join it
  ENC_MARK="zebra-co*""rp"         # an asterisk inside the word: only the markup-stripped view removes it
  export SCRUB_DENYLIST="$BATS_TEST_TMPDIR/denylist.txt"
  export SCRUB_PRIVATE_REMOTES="$BATS_TEST_TMPDIR/private-remotes.txt"
  printf '%s\n' "$TERM_A" > "$SCRUB_DENYLIST"
  echo hello > readme.txt
  git add readme.txt && git commit -qm first
}

scrub() { run "$REPO/tools/scrub.sh" "$@"; }

# no_text: the output holds neither the stand-in term, its stem, nor any encoded form of it.
no_text() {
  local t
  for t in "$TERM_A" "$ENC_PCT" "$ENC_ENT" "$ENC_MARK" "zebra"; do
    [[ $output != *"$t"* ]] || { echo "a matched text was printed"; return 1; }
  done
}

# refused FILE: the scrub refused (exit 1), named FILE as a denylist finding, printed no matched text.
refused() {
  [ "$status" -eq 1 ]
  [[ $output == *denylist*"$1"* ]]
  no_text
}

@test "v1: a percent-encoded term in a tracked file is refused, naming the file and printing no text" {
  printf 'see %s here\n' "$ENC_PCT" > enc.txt
  git add enc.txt && git commit -qm enc
  scrub
  refused enc.txt
}

@test "v2: an HTML-entity term in a tracked file is refused, naming the file and printing no text" {
  printf 'see %s here\n' "$ENC_ENT" > ent.txt
  git add ent.txt && git commit -qm ent
  scrub
  refused ent.txt
}

@test "v3: a term broken by a markup character (asterisk) is refused, naming the file and printing no text" {
  printf 'see %s here\n' "$ENC_MARK" > mark.txt
  git add mark.txt && git commit -qm mark
  scrub
  refused mark.txt
}

@test "v4: the plain term is refused, as before" {
  printf 'see %s here\n' "$TERM_A" > plain.txt
  git add plain.txt && git commit -qm plain
  scrub
  refused plain.txt
}

@test "v5: near-miss text that no view turns into the term passes clean" {
  # A space inside the word: no view (fold, percent-decode, entity unescape, markup removal) removes or
  # replaces a space, so none of them joins "zebra-co rp" into the term.
  printf 'see %s here\n' "zebra-co"" rp" > near.txt
  git add near.txt && git commit -qm near
  scrub
  [ "$status" -eq 0 ]
  [[ $output == *"scrub: clean"* ]]
  no_text
}

@test "v6: --secrets-only runs no denylist, so the encoded file passes" {
  printf 'see %s here\n' "$ENC_PCT" > enc.txt
  git add enc.txt && git commit -qm enc
  scrub --secrets-only
  [ "$status" -eq 0 ]
  [[ $output == *"scrub: clean"* ]]
  no_text
}

@test "v7: a crew-host-tagged term is refused in its encoded form without --private-infra and passes with it" {
  printf '%s #class=crew-host\n' "$TERM_A" > "$SCRUB_DENYLIST"
  RURL="git@example.com:org/private-thing.git"
  printf '# private remotes\n%s\n' "$RURL" > "$SCRUB_PRIVATE_REMOTES"
  git remote add origin "$RURL"
  printf 'see %s here\n' "$ENC_PCT" > enc.txt
  git add enc.txt && git commit -qm enc
  scrub
  refused enc.txt
  scrub --private-infra
  [ "$status" -eq 0 ]
  [[ $output == *"scrub: clean"* ]]
  no_text
}

@test "v9: a scrub copy with no export.py beside it fails closed when a denylist is loaded, printing no text" {
  mkdir "$BATS_TEST_TMPDIR/noexp"
  cp "$REPO/tools/scrub.sh" "$BATS_TEST_TMPDIR/noexp/scrub.sh"
  run "$BATS_TEST_TMPDIR/noexp/scrub.sh"
  [ "$status" -eq 1 ]
  [[ $output == *"export views can't be checked"* ]]
  no_text
}

@test "v10: the same copy with --secrets-only needs no export.py and passes" {
  mkdir "$BATS_TEST_TMPDIR/noexp"
  cp "$REPO/tools/scrub.sh" "$BATS_TEST_TMPDIR/noexp/scrub.sh"
  run "$BATS_TEST_TMPDIR/noexp/scrub.sh" --secrets-only
  [ "$status" -eq 0 ]
}

@test "v8: a staged but uncommitted file holding the encoded form is refused" {
  printf 'see %s here\n' "$ENC_PCT" > staged.txt
  git add staged.txt
  scrub
  refused staged.txt
}

@test "v11: a binary-attributed UTF-16LE file holding the plain term is refused, naming the file" {
  # grep -a on the raw bytes sees z NUL e NUL ...; only the export's NUL-stripped/UTF-16 view finds it.
  printf '*.dat binary\n' > .gitattributes
  local s i
  s="see ${TERM_A} here"$'\n'
  for ((i = 0; i < ${#s}; i++)); do printf '%s\x00' "${s:i:1}"; done > x.dat
  git add .gitattributes x.dat && git commit -qm u16
  scrub
  refused x.dat
}

@test "v12: a NUL inside the term in a tracked file is refused, naming the file" {
  printf 'see %s\x00%s here\n' "${TERM_A:0:8}" "${TERM_A:8}" > nul.txt
  git add nul.txt && git commit -qm nul
  scrub
  refused nul.txt
}

@test "v13: a file named with a tab, a digit and a newline cannot hide a view-only match" {
  local name=$'x\t1\ny'
  printf 'see %s here\n' "$ENC_PCT" > "$name"
  git add -- "$name" && git commit -qm tricky
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *denylist*"$name"* || $output == *"denylist search failed"* ]]
  no_text
}

@test "v14: a views helper that forges an out-of-range line, or exits 2, fails the scrub closed" {
  local d="$BATS_TEST_TMPDIR/forged"
  mkdir "$d"
  cp "$REPO/tools/scrub.sh" "$d/scrub.sh"
  cat > "$d/export.py" <<'PY'
import sys
sys.stdout.write("99\t1\n")
PY
  run "$d/scrub.sh"
  [ "$status" -eq 1 ]
  [[ $output == *"the denylist search failed"* ]]
  no_text
  cat > "$d/export.py" <<'PY'
import sys
sys.exit(2)
PY
  run "$d/scrub.sh"
  [ "$status" -eq 1 ]
  [[ $output == *"the denylist search failed"* ]]
  no_text
}

@test "v17: a lesson link between the halves of a term in a tracked notes.md is refused, naming the file" {
  # Only the export's transform closes a lesson link between the halves of the term up into it.
  local link="[less""on 1](PLAYBOOK_""LESSONS_URL#1)"
  printf 'see zebra %s-corp here\n' "$link" > notes.md
  git add notes.md && git commit -qm link
  scrub
  refused notes.md
}

@test "v18: a views helper that prints a line of the wrong shape fails the scrub closed" {
  local d="$BATS_TEST_TMPDIR/wrongshape"
  mkdir "$d"
  cp "$REPO/tools/scrub.sh" "$d/scrub.sh"
  cat > "$d/export.py" <<'PY'
import sys
sys.stdout.write("x\ty\n")
PY
  run "$d/scrub.sh"
  [ "$status" -eq 1 ]
  [[ $output == *"the denylist search failed"* ]]
  no_text
}

@test "v19: a views helper that prints the same valid index twice fails the scrub closed" {
  local d="$BATS_TEST_TMPDIR/repeated"
  mkdir "$d"
  cp "$REPO/tools/scrub.sh" "$d/scrub.sh"
  cat > "$d/export.py" <<'PY'
import sys
sys.stdout.write("0\t1\n0\t1\n")
PY
  run "$d/scrub.sh"
  [ "$status" -eq 1 ]
  [[ $output == *"the denylist search failed"* ]]
  no_text
}

@test "v15: under --private-infra an untagged term is still refused in its encoded form" {
  local other="quokka""-inc" other_enc="quokka%2D""inc"
  printf '%s #class=crew-host\n%s\n' "$TERM_A" "$other" > "$SCRUB_DENYLIST"
  RURL="git@example.com:org/private-thing.git"
  printf '# private remotes\n%s\n' "$RURL" > "$SCRUB_PRIVATE_REMOTES"
  git remote add origin "$RURL"
  printf 'see %s here\n' "$other_enc" > untagged.txt
  git add untagged.txt && git commit -qm untagged
  scrub --private-infra
  [ "$status" -eq 1 ]
  [[ $output == *denylist*untagged.txt* ]]
  no_text
  [[ $output != *quokka* ]]
}

@test "v16: a path that matches only in a view is never printed, even with another finding" {
  local name="${ENC_PCT}.txt"
  printf 'x /home/%s/x\n' "alice" > "$name"
  git add -- "$name" && git commit -qm named
  scrub
  [ "$status" -eq 1 ]
  [[ $output == *home-path* ]]
  no_text
}
