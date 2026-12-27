#!/usr/bin/env bats
# push-gate/run-approved-packet.sh: runs a packet's INSTALL only when the packet proves that the
# bytes about to run are the bytes a final review named. Every test builds its packets in its own
# $BATS_TEST_TMPDIR, runs a COPY of the script whose only change is its T_ seam lines (the ledger
# directory, the config folder, the after-copy hook, the `id -P` command and the OS name for the
# home lookup), and never touches the real ledger or reads the real config folder. No network.
#
# Reasons are matched loosely (a case-insensitive ERE against the REFUSED lines), so the wording
# is the script's own. What is pinned: the exit codes, the REFUSED prefix, the effects (INSTALL
# ran or not, ledger written or not), the ledger field order, and the INSTALL environment.

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  ORIG="$REPO/push-gate/run-approved-packet.sh"
  T="$BATS_TEST_TMPDIR"
  export HOME="$T/home" TMPDIR="$T/tmp"
  unset BASH_ENV ENV
  mkdir -p "$HOME" "$TMPDIR" "$T/ledger"
  chmod 700 "$TMPDIR"
  LD="$T/ledger"
  LEDGER="$LD/run-approved-packet.tsv"
  MARKER="$T/marker"
  SCRIPT="$T/rap.sh"
  INSTALL_RC=0
}

# ---- the script under test, with only its T_ lines rewritten ----

# mkscript [LEDGER_DIR [AFTER_COPY_CMD]]: copy the script to $SCRIPT, rewrite the T_ lines, and
# prove that the copy differs from the original on T_ lines only. Four more seams are read from
# variables the calling test may set:
#   MK_UID   the user id the config file's owner is compared with (T_UID=; unset leaves the line)
#   MK_PWID  the command the script uses for `id -P` (T_PWID=; unset or empty leaves the line as is)
#   MK_OS    the OS name used for the home lookup in place of `uname -s` (T_OS=; likewise)
#   MK_CFG   the config folder (T_CONFIG_DIR=; unset: $T/config; empty: the default under the home)
# An empty LEDGER_DIR or MK_CFG makes the script go by the home, so both are refused here unless
# the home comes from the stub.
mkscript() {
  local ld=${1-$LD} hook=${2-} pwid=${MK_PWID-} os=${MK_OS-} cfg=${MK_CFG-$T/config} uid=${MK_UID-}
  [ -f "$ORIG" ] || { echo "the script under test does not exist: $ORIG" >&2; return 1; }
  [ "$(grep -c '^T_LEDGER_DIR=' "$ORIG")" -eq 1 ] || { echo "want exactly one T_LEDGER_DIR= line in $ORIG" >&2; return 1; }
  [ "$(grep -c '^T_AFTER_COPY=' "$ORIG")" -eq 1 ] || { echo "want exactly one T_AFTER_COPY= line in $ORIG" >&2; return 1; }
  [ "$(grep -c '^T_PWID=' "$ORIG")" -eq 1 ] || { echo "want exactly one T_PWID= line in $ORIG" >&2; return 1; }
  [ "$(grep -c '^T_OS=' "$ORIG")" -eq 1 ] || { echo "want exactly one T_OS= line in $ORIG" >&2; return 1; }
  if [ -z "$ld" ] || [ -z "$cfg" ]; then
    { [ -n "$pwid" ] && [ "$os" = Darwin ]; } || { echo "refusing to run the copy against the real home" >&2; return 1; }
  fi
  local exprs=(-e "s|^T_LEDGER_DIR=.*|T_LEDGER_DIR='$ld'|")
  # a script that reads the config folder but has no seam line for it is never run
  local seams
  seams=$(grep -c '^T_CONFIG_DIR=' "$ORIG" || true)
  if [ "$seams" -eq 1 ]; then
    exprs+=(-e "s|^T_CONFIG_DIR=.*|T_CONFIG_DIR='$cfg'|")
  elif [ "$seams" -ne 0 ] || grep -q 'run-approved-packet-ledger' "$ORIG"; then
    echo "want exactly one T_CONFIG_DIR= line in $ORIG" >&2
    return 1
  fi
  [ -z "$hook" ] || exprs+=(-e "s|^T_AFTER_COPY=.*|T_AFTER_COPY='$hook'|")
  [ -z "$pwid" ] || exprs+=(-e "s|^T_PWID=.*|T_PWID='$pwid'|")
  [ -z "$os" ] || exprs+=(-e "s|^T_OS=.*|T_OS='$os'|")
  if [ -n "$uid" ]; then
    [ "$(grep -c '^T_UID=' "$ORIG")" -eq 1 ] || { echo "want exactly one T_UID= line in $ORIG" >&2; return 1; }
    exprs+=(-e "s|^T_UID=.*|T_UID='$uid'|")
  fi
  sed "${exprs[@]}" "$ORIG" > "$SCRIPT" || return 1
  chmod +x "$SCRIPT"
  local other
  other=$(diff "$ORIG" "$SCRIPT" | grep -E '^[<>]' | grep -v -E '^[<>] T_[A-Z_]+=' || true)
  [ -z "$other" ] || { echo "the test copy differs from the script outside T_ lines: $other" >&2; return 1; }
}

ensure_script() { [ -x "$SCRIPT" ] || mkscript; }

# ---- packets ----

file_sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

# sums_sha DIR: the sha256 of DIR/SHA256SUMS (64 zeros-ish stand-in if it can't be read)
sums_sha() {
  local s
  s=$(shasum -a 256 "$1/SHA256SUMS" 2>/dev/null | cut -d' ' -f1)
  [ "${#s}" -eq 64 ] || s=$(printf '%064d' 9)
  printf '%s' "$s"
}

# mkpacket DIR: PACKET.md, INSTALL (records what it sees in $MARKER, exits $INSTALL_RC) and
# payload.txt; nothing sealed yet.
mkpacket() {
  local d=$1
  mkdir -p "$d"
  printf '# Packet\n\nPacket author: builder-a\nGlobal settings: none\n' > "$d/PACKET.md"
  printf 'payload-v1\n' > "$d/payload.txt"
  cat > "$d/INSTALL" <<EOF
#!/bin/bash
m='$MARKER'
{
  echo install-original
  echo "cwd=\$(pwd -P)"
  echo "PATH=\$PATH"
  echo "HOME=\$HOME"
  echo "LANG=\$LANG"
  echo "flags=\$-"
  echo "PACKET_COPY=\$PACKET_COPY"
  echo "BASH_ENV=\${BASH_ENV-unset}"
  echo "ENV=\${ENV-unset}"
  for v in \$(compgen -e); do echo "exported:\$v"; done
  n=0
  if [ -r '$LEDGER' ]; then while read -r _l; do n=\$((n + 1)); done < '$LEDGER'; fi
  echo "ledger-lines-at-start=\$n"
  if read -r -t 1 _in; then echo "stdin=line"; else echo "stdin=empty"; fi
} >> "\$m"
exit $INSTALL_RC
EOF
}

# reseal DIR [NAMES...]: SHA256SUMS over NAMES (default PACKET.md INSTALL payload.txt), and a
# good REVIEW.md that names every sha in it.
reseal() {
  local d=$1
  shift
  [ $# -gt 0 ] || set -- PACKET.md INSTALL payload.txt
  (cd "$d" && shasum -a 256 -- "$@" > SHA256SUMS) || return 1
  {
    printf '# Review\n\nReviewer: reviewer-b\nReviewer model: claude-opus-5-5\n\nFiles reviewed:\n'
    while read -r h n; do printf '  %s  %s\n' "$h" "$n"; done < "$d/SHA256SUMS"
    printf 'Verdict: MERGE\n'
  } > "$d/REVIEW.md"
}

# newpkt NAME: a good, sealed packet in $T/NAME, left in $P
newpkt() {
  P="$T/$1"
  mkpacket "$P"
  reseal "$P"
}

# rv_sub DIR SED-EXPR: edit REVIEW.md with sed
rv_sub() {
  sed "$2" "$1/REVIEW.md" > "$1/REVIEW.new" && mv "$1/REVIEW.new" "$1/REVIEW.md"
}

# rv_last DIR PRINTF-ARGS...: drop REVIEW.md's last line, then append printf output
rv_last() {
  local d=$1
  shift
  { sed '$d' "$d/REVIEW.md"; printf "$@"; } > "$d/REVIEW.new" && mv "$d/REVIEW.new" "$d/REVIEW.md"
}

# ---- running ----

run_check() { ensure_script || return 1; run "$SCRIPT" --check "$1"; }

# run_real DIR [SUMS]: the real run; SUMS defaults to the sha of DIR/SHA256SUMS
run_real() {
  local s=${2-}
  ensure_script || return 1
  [ -n "$s" ] || s=$(sums_sha "$1")
  run "$SCRIPT" --sums "$s" "$1"
}

# ---- assertions ----

no_effects() {
  [ ! -e "$MARKER" ] || { echo "INSTALL ran (marker exists)" >&2; return 1; }
  [ ! -e "$LEDGER" ] || { echo "a ledger line was written" >&2; return 1; }
  if printf '%s\n' "$output" | grep -q 'run-approved-packet: ran INSTALL'; then
    echo "output claims INSTALL ran: $output" >&2
    return 1
  fi
}

# refusal_lines ERE: rc 1, at least one REFUSED line, and one of them matches ERE (any case)
refusal_lines() {
  local reasons
  [ "$status" -eq 1 ] || { echo "want rc 1, got $status: $output" >&2; return 1; }
  reasons=$(printf '%s\n' "$output" | grep '^run-approved-packet: REFUSED: ' || true)
  [ -n "$reasons" ] || { echo "no 'run-approved-packet: REFUSED: ' line in: $output" >&2; return 1; }
  printf '%s\n' "$reasons" | grep -i -E -- "$1" > /dev/null || { echo "no REFUSED line matches /$1/ in: $reasons" >&2; return 1; }
}

expect_refused() { refusal_lines "$1" && no_effects; }

expect_usage() {
  ensure_script || return 1
  run "$SCRIPT" "$@"
  [ "$status" -eq 2 ] || { echo "args [$*]: want rc 2, got $status: $output" >&2; return 1; }
  no_effects
}

last_line() { printf '%s\n' "${lines[$((${#lines[@]} - 1))]}"; }

# ledger access: ledger_line N prints line N; ledger_field N F prints tab-separated field F of line N
ledger_field() { sed -n "${1}p" "$LEDGER" | cut -f "$2"; }
ledger_nf() {
  local t
  t=$(sed -n "${1}p" "$LEDGER" | tr -cd '\t')
  echo $((${#t} + 1))
}
ledger_lines() { grep -c '' "$LEDGER"; }

# ---- 1. a good packet ----

@test "a good packet: --check passes with three lines and runs nothing; the real run runs INSTALL and writes two ledger lines in order" {
  pwid_stub "packet-user:*:501:20::0:0:Packet User:$T/pwhome:/bin/bash"
  mkdir -p "$T/pwhome"
  MK_PWID="$T/id-stub" MK_OS=Darwin mkscript
  newpkt p
  S=$(sums_sha "$P")
  R=$(file_sha "$P/REVIEW.md")
  I=$(file_sha "$P/INSTALL")

  run_check "$P"
  [ "$status" -eq 0 ] || { echo "check rc $status: $output" >&2; return 1; }
  printf '%s\n' "$output" | grep -Fx "sums: $S" > /dev/null
  printf '%s\n' "$output" | grep -Fx "review: $R" > /dev/null
  last_line | grep -E '^run-approved-packet: would run INSTALL \([0-9]+ file\(s\)\)$' > /dev/null
  [ ! -e "$MARKER" ]
  [ ! -e "$LEDGER" ]

  run_real "$P" "$S"
  [ "$status" -eq 0 ] || { echo "real run rc $status: $output" >&2; return 1; }
  [ -f "$MARKER" ]
  grep -Fx 'install-original' "$MARKER" > /dev/null
  grep -Fx 'ledger-lines-at-start=1' "$MARKER" > /dev/null   # the first line was written BEFORE INSTALL ran
  [ "$(ledger_lines)" -eq 2 ]
  [ "$(ledger_nf 1)" -eq 6 ]
  [ "$(ledger_nf 2)" -eq 8 ]
  [ -n "$(ledger_field 1 1)" ]
  case "$(ledger_field 1 2)" in */p) ;; *) echo "packet path field: $(ledger_field 1 2)" >&2; return 1 ;; esac
  [ "$(ledger_field 1 3)" = "$S" ]
  [ "$(ledger_field 1 4)" = "$R" ]
  [ "$(ledger_field 1 5)" = "$I" ]
  COPY=$(ledger_field 1 6)
  [ -n "$COPY" ]
  [ "$COPY" != "$P" ]
  for f in 2 3 4 5 6; do [ "$(ledger_field 2 $f)" = "$(ledger_field 1 $f)" ]; done
  [ "$(ledger_field 2 7)" = "rc=0" ]
  [ "$(ledger_field 2 8)" = git-settings=ok ]
  cmp "$COPY/INSTALL" "$P/INSTALL"
  printf '%s\n' "$output" | grep -F -- "$COPY" > /dev/null   # the copy's path is printed
  [ "$(last_line)" = "run-approved-packet: ran INSTALL (sha $I) rc=0" ]
}

# ---- 2. usage ----

@test "usage: a missing or malformed --sums, or any other argument form, is rc 2 and runs nothing" {
  newpkt p
  S=$(sums_sha "$P")
  expect_usage
  expect_usage "$P"
  expect_usage --check
  expect_usage --check "$P" extra
  expect_usage --sums
  expect_usage --sums "$P"
  expect_usage --sums '' "$P"
  expect_usage --sums abc "$P"
  expect_usage --sums "${S%?}" "$P"                 # 63 hex
  expect_usage --sums "${S}0" "$P"                  # 65 hex
  expect_usage --sums "$(printf 'A%.0s' $(seq 1 64))" "$P"   # upper case
  expect_usage --sums "$(printf 'g%.0s' $(seq 1 64))" "$P"   # not hex
  expect_usage --sums "$S" "$P" extra
  expect_usage --sums "$S"
  expect_usage --bogus "$S" "$P"
  expect_usage --check --sums "$S" "$P"
}

# ---- 3. --sums must name the SHA256SUMS bytes ----

@test "--sums: a valid sha that is not the sha of SHA256SUMS is refused" {
  newpkt p
  run_real "$P" "$(printf '%064d' 1)"
  expect_refused 'sums'
  run_real "$P" "$(file_sha "$P/REVIEW.md")"   # a real sha, of the wrong file
  expect_refused 'sums'
}

# ---- 4. content ----

@test "a file whose content differs from its listed sha is refused" {
  newpkt p
  S=$(sums_sha "$P")
  printf 'changed\n' > "$P/payload.txt"
  run_real "$P" "$S"
  expect_refused 'payload\.txt'
}

# ---- 5. layout ----

@test "layout: an extra file, a hidden extra file, a subfolder and symlinks are each refused" {
  newpkt a
  printf 'x\n' > "$P/extra.txt"
  run_real "$P"
  expect_refused 'extra\.txt'

  newpkt b
  printf 'x\n' > "$P/.extra"
  run_real "$P"
  expect_refused '\.extra'

  newpkt c
  mkdir "$P/sub"
  run_real "$P"
  expect_refused 'sub'

  newpkt d   # a symlink as a payload, to a file with the same bytes (so the sha still matches)
  mv "$P/payload.txt" "$T/real-payload.txt"
  ln -s "$T/real-payload.txt" "$P/payload.txt"
  run_real "$P"
  expect_refused 'payload\.txt'

  newpkt e   # SHA256SUMS as a symlink
  mv "$P/SHA256SUMS" "$T/real-sums"
  ln -s "$T/real-sums" "$P/SHA256SUMS"
  run_real "$P"
  expect_refused 'SHA256SUMS'

  newpkt f   # REVIEW.md as a symlink
  mv "$P/REVIEW.md" "$T/real-review"
  ln -s "$T/real-review" "$P/REVIEW.md"
  run_real "$P"
  expect_refused 'REVIEW\.md'
}

# ---- 6. SHA256SUMS shape and names ----

@test "SHA256SUMS: a missing name, a name twice, a bad line, and names with / or a leading . or - are each refused" {
  newpkt a   # listed but missing
  rm "$P/payload.txt"
  run_real "$P"
  expect_refused 'payload\.txt'

  newpkt b   # listed twice
  line=$(grep ' payload\.txt$' "$P/SHA256SUMS")
  printf '%s\n' "$line" >> "$P/SHA256SUMS"
  run_real "$P"
  expect_refused 'payload\.txt'

  newpkt c   # garbage line
  printf 'this is not a sum line\n' >> "$P/SHA256SUMS"
  run_real "$P"
  expect_refused 'SHA256SUMS|line'

  newpkt d   # short hex
  printf '%s  extra.txt\n' "$(printf 'a%.0s' $(seq 1 40))" >> "$P/SHA256SUMS"
  run_real "$P"
  expect_refused 'SHA256SUMS|line|extra'

  newpkt e   # one space between hash and name
  sed 's/^\([0-9a-f]*\)  payload\.txt$/\1 payload.txt/' "$P/SHA256SUMS" > "$P/SUMS.new"
  mv "$P/SUMS.new" "$P/SHA256SUMS"
  run_real "$P"
  expect_refused 'SHA256SUMS|line|payload'

  newpkt f   # a name with a slash (the file exists and is reviewed; only the name is wrong)
  printf 'outside-v1\n' > "$T/outside.txt"
  reseal "$P" PACKET.md INSTALL payload.txt ../outside.txt
  run_real "$P"
  expect_refused 'outside\.txt'

  newpkt g   # a leading dot
  printf 'h\n' > "$P/.hidden"
  reseal "$P" PACKET.md INSTALL payload.txt .hidden
  run_real "$P"
  expect_refused '\.hidden'

  newpkt h   # a leading dash
  printf 'd\n' > "$P/-dash"
  reseal "$P" PACKET.md INSTALL payload.txt -dash
  run_real "$P"
  expect_refused 'dash'
}

# ---- 7. INSTALL and PACKET.md are required ----

@test "INSTALL or PACKET.md missing from the folder, or from SHA256SUMS, is refused" {
  newpkt a   # INSTALL gone from the folder and the list
  rm "$P/INSTALL"
  reseal "$P" PACKET.md payload.txt
  run_real "$P"
  expect_refused 'INSTALL'

  newpkt b   # INSTALL in the folder but not in the list
  reseal "$P" PACKET.md payload.txt
  run_real "$P"
  expect_refused 'INSTALL'

  newpkt c   # PACKET.md gone from the folder and the list
  rm "$P/PACKET.md"
  reseal "$P" INSTALL payload.txt
  run_real "$P"
  expect_refused 'PACKET\.md'

  newpkt d   # PACKET.md in the folder but not in the list
  reseal "$P" INSTALL payload.txt
  run_real "$P"
  expect_refused 'PACKET\.md'
}

# ---- 8. REVIEW.md ----

@test "a missing REVIEW.md is refused" {
  newpkt p
  rm "$P/REVIEW.md"
  run_real "$P"
  expect_refused 'REVIEW\.md'
}

# ---- 9. the verdict ----

@test "verdict: FIX, none, MERGE then a later FIX, a trailing space and CRLF are each refused" {
  newpkt a
  rv_last "$P" 'Verdict: FIX\n'
  run_real "$P"
  expect_refused 'verdict'

  newpkt b
  rv_last "$P" ''
  run_real "$P"
  expect_refused 'verdict'

  newpkt c
  printf 'Verdict: FIX\n' >> "$P/REVIEW.md"
  run_real "$P"
  expect_refused 'verdict'

  newpkt d
  rv_last "$P" 'Verdict: MERGE \n'
  run_real "$P"
  expect_refused 'verdict'

  newpkt e
  rv_last "$P" 'Verdict: MERGE\r\n'
  run_real "$P"
  expect_refused 'verdict'
}

@test "verdict: FIX followed by a later MERGE passes (the last verdict line decides)" {
  newpkt p
  rv_last "$P" 'Verdict: FIX\nVerdict: MERGE\n'
  run_real "$P"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  [ -f "$MARKER" ]
}

# ---- 10. every sha in the sums must be in the review ----

@test "REVIEW.md lacking a listed sha is refused, and a sha inside a longer hex word does not count" {
  for f in PACKET.md INSTALL payload.txt; do
    newpkt "miss-$f"
    grep -v -F -- "  $f" "$P/REVIEW.md" > "$P/REVIEW.new"
    mv "$P/REVIEW.new" "$P/REVIEW.md"
    run_real "$P"
    expect_refused "$f|REVIEW"
    rm -f "$MARKER"
  done

  newpkt long1
  PS=$(file_sha "$P/payload.txt")
  rv_sub "$P" "s/$PS/a$PS/"
  run_real "$P"
  expect_refused "payload|REVIEW|$PS"

  newpkt long2
  PS=$(file_sha "$P/payload.txt")
  rv_sub "$P" "s/$PS/${PS}a/"
  run_real "$P"
  expect_refused "payload|REVIEW|$PS"
}

# ---- 11. the model line ----

@test "model: no line, a sonnet model, and claude-opus with nothing after are each refused" {
  newpkt a
  rv_sub "$P" '/^Reviewer model:/d'
  run_real "$P"
  expect_refused 'model'

  newpkt b
  rv_sub "$P" 's/^Reviewer model:.*/Reviewer model: claude-sonnet-5-5/'
  run_real "$P"
  expect_refused 'model'

  newpkt c
  rv_sub "$P" 's/^Reviewer model:.*/Reviewer model: claude-opus/'
  run_real "$P"
  expect_refused 'model'
}

# ---- 12. reviewer and author ----

@test "no Reviewer line, no Packet author line, and Reviewer equal to Packet author are each refused" {
  newpkt a
  rv_sub "$P" '/^Reviewer: /d'
  run_real "$P"
  expect_refused 'reviewer'

  newpkt b   # PACKET.md loses its author line; the packet is resealed so only that is wrong
  printf '# Packet\n' > "$P/PACKET.md"
  reseal "$P"
  run_real "$P"
  expect_refused 'author'

  newpkt c
  rv_sub "$P" 's/^Reviewer: .*/Reviewer: builder-a/'
  run_real "$P"
  expect_refused 'reviewer|author'
}

# ---- 13. every problem is listed ----

@test "two problems give two REFUSED lines" {
  newpkt p
  S=$(sums_sha "$P")
  printf 'changed\n' > "$P/payload.txt"
  rv_last "$P" 'Verdict: FIX\n'
  run_real "$P" "$S"
  expect_refused 'payload\.txt'
  [ "$(printf '%s\n' "$output" | grep -c '^run-approved-packet: REFUSED: ')" -eq 2 ] || { echo "want 2 REFUSED lines: $output" >&2; return 1; }
  printf '%s\n' "$output" | grep -i 'REFUSED: .*verdict' > /dev/null
}

# ---- 14. the ledger ----

@test "a missing ledger directory is refused, nothing runs and no directory is created" {
  newpkt p
  mkscript "$T/no-such-ledger-dir"
  run_real "$P"
  refusal_lines 'ledger'
  [ ! -e "$MARKER" ]
  [ ! -e "$T/no-such-ledger-dir" ]
  [ ! -e "$LEDGER" ]
}

@test "a ledger file that cannot be written is refused and nothing runs" {
  [ "$(id -u)" -ne 0 ] || skip "root ignores file modes"
  newpkt p
  : > "$LEDGER"
  chmod 0444 "$LEDGER"
  run_real "$P"
  refusal_lines 'ledger'
  [ ! -e "$MARKER" ]
  [ ! -s "$LEDGER" ]
}

# ---- 15. TOCTOU ----

@test "the copy is what is checked and run: a change to the original after the copy changes nothing" {
  newpkt p
  S=$(sums_sha "$P")
  cat > "$T/hook.sh" <<EOF
#!/bin/bash
printf 'tampered\n' > '$P/payload.txt'
printf '#!/bin/bash\necho install-tampered >> "%s"\n' '$MARKER' > '$P/INSTALL'
printf 'Verdict: FIX\n' >> '$P/REVIEW.md'
printf 'junk\n' > '$P/SHA256SUMS'
: > '$T/hook.ran'
EOF
  chmod +x "$T/hook.sh"
  mkscript "$LD" "$T/hook.sh"
  run_real "$P" "$S"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  [ -f "$T/hook.ran" ]                                   # the seam ran after the copy
  [ "$(< "$P/payload.txt")" = tampered ]                 # and the original really changed
  grep -Fx 'install-original' "$MARKER" > /dev/null
  if grep -q 'install-tampered' "$MARKER"; then echo "the changed INSTALL ran" >&2; return 1; fi
  COPY=$(ledger_field 1 6)
  [ -n "$COPY" ]
  printf '%s\n' "$output" | grep -F -- "$COPY" > /dev/null
  [ "$(< "$COPY/payload.txt")" = payload-v1 ]
  grep -q 'install-original' "$COPY/INSTALL"
}

# ---- 16. the environment ----

@test "the script and INSTALL ignore BASH_ENV, ENV and a planted PATH; INSTALL sees the clean environment" {
  newpkt p
  S=$(sums_sha "$P")
  printf ': > "%s/pwned"\n' "$T" > "$T/evil-env.sh"
  mkdir "$T/fakebin"
  for c in shasum cat date mktemp cp sed grep awk wc cut tr head tail sort env bash; do
    printf '#!/bin/sh\necho "$0" >> "%s/fake.used"\nexit 99\n' "$T" > "$T/fakebin/$c"
    chmod +x "$T/fakebin/$c"
  done
  printf 'leak\n' > "$T/stdin.txt"
  PWHOME=$(eval "printf '%s' ~$(id -un)")
  [ -d "$PWHOME" ]
  [ "$PWHOME" != "$HOME" ]
  ensure_script
  run env BASH_ENV="$T/evil-env.sh" ENV="$T/evil-env.sh" PATH="$T/fakebin:/usr/bin:/bin" LEAK_ME=1 \
    "$SCRIPT" --sums "$S" "$P" < "$T/stdin.txt"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  [ ! -e "$T/fake.used" ] || { echo "a planted command ran: $(cat "$T/fake.used")" >&2; return 1; }
  [ ! -e "$T/pwned" ]
  COPY=$(ledger_field 1 6)
  [ -n "$COPY" ]
  EXPECT_CWD=$(cd "$COPY" && pwd -P)
  grep -Fx "cwd=$EXPECT_CWD" "$MARKER" > /dev/null
  grep -Fx 'PATH=/usr/bin:/bin:/usr/sbin:/sbin' "$MARKER" > /dev/null
  grep -Fx 'LANG=C' "$MARKER" > /dev/null
  grep -Fx "HOME=$PWHOME" "$MARKER" > /dev/null
  grep -Fx "PACKET_COPY=$COPY" "$MARKER" > /dev/null
  grep -Fx 'BASH_ENV=unset' "$MARKER" > /dev/null
  grep -Fx 'ENV=unset' "$MARKER" > /dev/null
  grep -Fx 'stdin=empty' "$MARKER" > /dev/null
  NAMES=$(grep '^exported:' "$MARKER" | sed 's/^exported://' | grep -v -x -E 'PWD|OLDPWD|SHLVL|_' | LC_ALL=C sort | tr '\n' ' ')
  [ "$NAMES" = 'HOME LANG PACKET_COPY PATH ' ] || { echo "exported names: $NAMES" >&2; return 1; }
}

# ---- 17. INSTALL's exit code ----

@test "INSTALL exiting 7: the runner exits 7 and the ledger's after-line says rc=7" {
  INSTALL_RC=7
  pwid_stub "packet-user:*:501:20::0:0:Packet User:$T/pwhome:/bin/bash"
  mkdir -p "$T/pwhome"
  MK_PWID="$T/id-stub" MK_OS=Darwin mkscript
  newpkt p
  run_real "$P"
  [ "$status" -eq 7 ] || { echo "want rc 7, got $status: $output" >&2; return 1; }
  [ -f "$MARKER" ]
  [ "$(ledger_lines)" -eq 2 ]
  [ "$(ledger_nf 1)" -eq 6 ]
  [ "$(ledger_nf 2)" -eq 8 ]
  [ "$(ledger_field 2 7)" = "rc=7" ]
  I=$(file_sha "$P/INSTALL")
  [ "$(last_line)" = "run-approved-packet: ran INSTALL (sha $I) rc=7" ]
}

# ---- 18. --check never runs ----

@test "--check never runs INSTALL and writes no ledger line, even for a good packet" {
  newpkt p
  run_check "$P"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  [ ! -e "$MARKER" ]
  [ ! -e "$LEDGER" ]
  run_check "$P"
  [ "$status" -eq 0 ]
  [ ! -e "$MARKER" ]
  [ ! -e "$LEDGER" ]
  # a refusal under --check is still rc 1 with the same line, and still runs nothing
  printf 'changed\n' > "$P/payload.txt"
  run_check "$P"
  expect_refused 'payload\.txt'
}

# ---- 19. the packet directory itself ----

@test "a packet directory that is a symlink, or not a directory, is refused" {
  newpkt p
  S=$(sums_sha "$P")
  ln -s "$P" "$T/linkpkt"
  run_real "$T/linkpkt" "$S"
  expect_refused 'symlink|director'

  printf 'x\n' > "$T/afile"
  run_real "$T/afile" "$S"
  expect_refused 'director'

  run_real "$T/does-not-exist" "$S"
  expect_refused 'director'
}

# ---- 20. edge cases: each test below fails under its mutant ----

# skip_unless_acl: a macOS ACL "deny append" keeps a file writable by mode (so `test -w` is true)
# while an append fails. Skip where that does not hold.
skip_unless_acl() {
  [ "$(uname -s)" = Darwin ] || skip "needs macOS ACLs"
  local probe="$T/acl-probe"
  : > "$probe"
  /bin/chmod +a "user:$(/usr/bin/id -un) deny append" "$probe" 2>/dev/null || skip "chmod +a is not available"
  if ( printf x >> "$probe" ) 2>/dev/null; then /bin/chmod -N "$probe"; skip "the deny-append ACL is not enforced"; fi
  /bin/chmod -N "$probe"
}

@test "bash -p guard: started as '/bin/bash script' (no -p) the script refuses with rc 2 and runs nothing" {
  newpkt p
  ensure_script
  run /bin/bash "$SCRIPT" --sums "$(sums_sha "$P")" "$P"
  [ "$status" -eq 2 ] || { echo "want rc 2, got $status: $output" >&2; return 1; }
  printf '%s\n' "$output" | grep -F 'bash -p' > /dev/null
  no_effects
}

@test "env scrub: the script drops a planted PATH, BASH_ENV, ENV and CDPATH before any child runs (seen by the after-copy hook)" {
  newpkt p
  S=$(sums_sha "$P")
  printf ': > "%s/pwned"\n' "$T" > "$T/evil-env.sh"
  cat > "$T/envhook.sh" <<EOF
#!/bin/bash
{
  echo "PATH=\$PATH"
  echo "BASH_ENV=\${BASH_ENV-unset}"
  echo "ENV=\${ENV-unset}"
  echo "CDPATH=\${CDPATH-unset}"
} > '$T/hook.env'
EOF
  chmod +x "$T/envhook.sh"
  mkscript "$LD" "$T/envhook.sh"
  run env BASH_ENV="$T/evil-env.sh" ENV="$T/evil-env.sh" CDPATH="$T" PATH="$T/planted:/usr/bin:/bin" \
    "$SCRIPT" --sums "$S" "$P"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  [ -f "$T/hook.env" ]
  [ ! -e "$T/pwned" ]
  grep -Fx 'PATH=/usr/bin:/bin' "$T/hook.env" > /dev/null
  grep -Fx 'BASH_ENV=unset' "$T/hook.env" > /dev/null
  grep -Fx 'ENV=unset' "$T/hook.env" > /dev/null
  grep -Fx 'CDPATH=unset' "$T/hook.env" > /dev/null
}

@test "INSTALL runs in privileged mode (bash -p)" {
  newpkt p
  run_real "$P"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  grep -E '^flags=.*p' "$MARKER" > /dev/null
}

@test "packet path: a tab or newline in the given path, or only in the resolved path, is refused" {
  local TAB=$'\t' NL=$'\n'
  newpkt p
  ln -s "$T" "$T/a${TAB}link"
  run_real "$T/a${TAB}link/p"
  expect_refused 'tab or a newline'
  ln -s "$T" "$T/b${NL}link"
  run_real "$T/b${NL}link/p"
  expect_refused 'tab or a newline'

  newpkt q   # given path is clean, the real directory behind a symlinked component is not
  mkdir "$T/real${TAB}dir"
  mv "$P" "$T/real${TAB}dir/q"
  ln -s "$T/real${TAB}dir" "$T/plain1"
  run_real "$T/plain1/q"
  expect_refused 'tab or a newline'

  newpkt r
  mkdir "$T/real${NL}dir"
  mv "$P" "$T/real${NL}dir/r"
  ln -s "$T/real${NL}dir" "$T/plain2"
  run_real "$T/plain2/r"
  expect_refused 'tab or a newline'
}

@test "packet path: a file or a missing path is refused as 'not a directory'" {
  printf 'x\n' > "$T/afile"
  run_real "$T/afile"
  expect_refused 'not a directory'
  run_real "$T/does-not-exist"
  expect_refused 'not a directory'
}

@test "the private copy has mode 700" {
  newpkt p
  run_real "$P"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  COPY=$(ledger_field 1 6)
  [ "$(ls -ld "$COPY" | cut -c1-10)" = 'drwx------' ]
}

@test "the copy path: a tab or newline in TMPDIR is refused" {
  local TAB=$'\t' NL=$'\n'
  newpkt p
  mkdir "$T/tmp${TAB}x"
  TMPDIR="$T/tmp${TAB}x"
  export TMPDIR
  run_real "$P"
  expect_refused 'tab or a newline'
  mkdir "$T/tmp${NL}y"
  TMPDIR="$T/tmp${NL}y"
  export TMPDIR
  run_real "$P"
  expect_refused 'tab or a newline'
}

@test "layout: an unlisted symlink and an unlisted FIFO are refused by name" {
  newpkt a
  ln -s payload.txt "$P/linkx"
  run_real "$P"
  expect_refused 'linkx'

  newpkt b
  mkfifo "$P/pipe1"
  run_real "$P"
  expect_refused 'pipe1'
}

@test "a packet file that cannot be read is refused as 'cannot copy'" {
  [ "$(id -u)" -ne 0 ] || skip "root ignores file modes"
  newpkt p
  S=$(sums_sha "$P")
  chmod 000 "$P/payload.txt"
  run_real "$P" "$S"
  chmod 644 "$P/payload.txt"
  expect_refused 'cannot copy'
}

@test "PACKET.md and INSTALL are read from the copy: changing the original after the copy changes neither the author check nor the INSTALL sha" {
  newpkt p
  S=$(sums_sha "$P")
  I=$(file_sha "$P/INSTALL")
  cat > "$T/hook2.sh" <<EOF
#!/bin/bash
printf '# Packet\n\nPacket author: reviewer-b\n' > '$P/PACKET.md'
printf '#!/bin/bash\necho install-tampered >> "%s"\n' '$MARKER' > '$P/INSTALL'
EOF
  chmod +x "$T/hook2.sh"
  mkscript "$LD" "$T/hook2.sh"
  run_real "$P" "$S"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  grep -Fx 'install-original' "$MARKER" > /dev/null
  [ "$(ledger_field 1 5)" = "$I" ]
  [ "$(last_line)" = "run-approved-packet: ran INSTALL (sha $I) rc=0" ]
}

@test "SHA256SUMS: a name with a slash is refused even when the file exists under that name" {
  newpkt p
  printf 'outside-v1\n' > "$T/outside.txt"          # ../outside.txt relative to the packet dir
  printf 'outside-v1\n' > "$TMPDIR/outside.txt"     # ../outside.txt relative to the copy dir
  reseal "$P" PACKET.md INSTALL payload.txt ../outside.txt
  run_real "$P"
  expect_refused 'slash'
}

@test "SHA256SUMS: missing, empty, listing REVIEW.md and listing itself are each refused for their own reason" {
  newpkt a
  rm "$P/SHA256SUMS"
  run_real "$P" "$(printf '%064d' 9)"
  expect_refused 'no regular SHA256SUMS'

  newpkt b
  : > "$P/SHA256SUMS"
  run_real "$P"
  expect_refused 'lists no file'

  newpkt c
  (cd "$P" && shasum -a 256 -- PACKET.md INSTALL payload.txt REVIEW.md > SHA256SUMS)
  run_real "$P"
  expect_refused 'may not list REVIEW\.md'

  newpkt d
  printf '%064d  SHA256SUMS\n' 0 >> "$P/SHA256SUMS"
  run_real "$P"
  expect_refused 'may not list SHA256SUMS'
}

@test "INSTALL or PACKET.md absent from the folder is refused with 'no regular' for that file" {
  newpkt a
  rm "$P/INSTALL"
  reseal "$P" PACKET.md payload.txt
  run_real "$P"
  expect_refused 'no regular INSTALL'

  newpkt b
  rm "$P/PACKET.md"
  reseal "$P" INSTALL payload.txt
  run_real "$P"
  expect_refused 'no regular PACKET\.md'
}

@test "verdict: only a line that starts with Verdict: counts; later prose that mentions one does not" {
  newpkt p
  printf '  Verdict: FIX\nNote: the earlier Verdict: FIX was withdrawn\n' >> "$P/REVIEW.md"
  run_real "$P"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  [ -f "$MARKER" ]
}

@test "model and reviewer lines must start the line, and the model needs an id" {
  newpkt a
  rv_sub "$P" 's/^Reviewer model:.*/Reviewer model: claude-opus-/'
  run_real "$P"
  expect_refused 'model'

  newpkt b
  rv_sub "$P" 's/^Reviewer model:.*/see Reviewer model: claude-opus-5-5/'
  run_real "$P"
  expect_refused 'model'

  newpkt c
  rv_sub "$P" 's/^Reviewer: .*/see the Reviewer: reviewer-b/'
  run_real "$P"
  expect_refused 'reviewer'
}

@test "ledger: the script has one T_CONFIG_DIR= line and names no code path of its own" {
  [ "$(grep -c '^T_CONFIG_DIR=' "$ORIG")" -eq 1 ]
  [ "$(grep -c -F '/code/' "$ORIG" || true)" -eq 0 ]
}

# ---- the config folder: the one file that names the ledger directory ----

# cfg_write LINE...: the config file in $T/config holds these lines, mode 600 whatever the umask
cfg_write() {
  mkdir -p "$T/config"
  printf '%s\n' "$@" > "$T/config/run-approved-packet-ledger"
  chmod 600 "$T/config/run-approved-packet-ledger"
}

# cfg_script: the copy takes the ledger directory from $T/config, and the home from the stub
cfg_script() {
  pwid_stub "packet-user:*:501:20::0:0:Packet User:$T/pwhome:/bin/bash"
  mkdir -p "$T/pwhome"
  MK_PWID="$T/id-stub" MK_OS=Darwin mkscript ""
}

# cfg_run: a good packet, run for real with the ledger directory taken from $T/config
cfg_run() {
  cfg_script
  newpkt p
  run_real "$P"
}

# cfg_refused FILE: rc 1, a REFUSED line names FILE, and nothing was copied, run or recorded anywhere
cfg_refused() {
  local found
  [ "$status" -eq 1 ] || { echo "want rc 1, got $status: $output" >&2; return 1; }
  printf '%s\n' "$output" | grep '^run-approved-packet: REFUSED: ' | grep -F -- "$1" > /dev/null \
    || { echo "no REFUSED line names $1 in: $output" >&2; return 1; }
  no_effects || return 1
  no_copy_dirs "$TMPDIR" || return 1
  found=$(find "$T" -name run-approved-packet.tsv)
  [ -z "$found" ] || { echo "a ledger was written: $found" >&2; return 1; }
}

# cfg_bad: run with the file as the test left it, and expect the refusal that names it
cfg_bad() {
  cfg_run
  cfg_refused "$T/config/run-approved-packet-ledger"
}

@test "config: the ledger is written in the directory the file names, past comments and blank lines" {
  cfg_write '# where the ledger goes' '' "$LD" '' '# end'
  cfg_run
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  [ -f "$MARKER" ]
  [ "$(ledger_lines)" -eq 2 ]
}

@test "config: a file others may only read counts, and a directory name may hold two dots inside it" {
  LD="$T/..led ger.."
  mkdir "$LD"
  LEDGER="$LD/run-approved-packet.tsv"
  cfg_write "$LD"
  chmod 644 "$T/config/run-approved-packet-ledger"
  cfg_run
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  [ "$(ledger_lines)" -eq 2 ]
}

@test "config: no file is refused as not set, naming the file" {
  mkdir -p "$T/config"
  cfg_bad
  printf '%s\n' "$output" | grep -F 'is not set' > /dev/null
}

@test "config: an empty file, or one with only comments and blank lines, is refused" {
  mkdir -p "$T/config"
  : > "$T/config/run-approved-packet-ledger"
  chmod 600 "$T/config/run-approved-packet-ledger"
  cfg_bad
  cfg_write '' "# $LD" ''
  cfg_bad
}

@test "config: two values are refused, the same one twice included" {
  mkdir "$T/other"
  cfg_write "$LD" "$T/other"
  cfg_bad
  cfg_write "$LD" "$LD"
  cfg_bad
  cfg_write "$LD" '  # an indented line is not a comment'
  cfg_bad
}

@test "config: a blank or a control character after or before the value is refused, the directory existing or not" {
  local TAB=$'\t' CR=$'\r' v
  for v in "$LD " "$LD$TAB" "$LD$CR" " $LD" "$TAB$LD"; do
    mkdir -p "$LD " "$LD$TAB" "$LD$CR"
    cfg_write "$v"
    cfg_bad
  done
}

@test "config: a value that is not an absolute path is refused and not printed" {
  local v
  mkdir "$T/secretmarker"
  # "." would be the private copy and exists: a lax check would write the ledger there
  for v in . secretmarker './secretmarker' '~/secretmarker' "\"$T/secretmarker\""; do
    cfg_write "$v"
    cfg_bad
    if [ "$v" != . ] && printf '%s\n' "$output" | grep -F secretmarker > /dev/null; then
      echo "the value was printed: $output" >&2
      return 1
    fi
  done
}

@test "config: a value with a .. part is refused and not printed, though the directory exists" {
  local v
  mkdir "$T/secretmarker"
  for v in "$T/secretmarker/../ledger" "$T/secretmarker/.." "/..$T/secretmarker"; do
    cfg_write "$v"
    cfg_bad
    if printf '%s\n' "$output" | grep -F secretmarker > /dev/null; then
      echo "the value was printed: $output" >&2
      return 1
    fi
  done
}

@test "config: a value holding a control character is refused and not printed, though the directory exists" {
  local c
  for c in $'\t' $'\001' $'\033' $'\177'; do
    mkdir "$T/secretmarker${c}x"
    cfg_write "$T/secretmarker${c}x"
    cfg_bad
    if printf '%s\n' "$output" | grep -F secretmarker > /dev/null; then
      echo "the value was printed: $output" >&2
      return 1
    fi
  done
}

@test "config: a line that holds only blanks counts as a value and is refused" {
  local v
  for v in '   ' $'\t' ' '; do
    cfg_write "$LD" "$v"
    cfg_bad
    cfg_write "$v" "$LD"
    cfg_bad
    cfg_write "$v"
    cfg_bad
  done
}

@test "config: a file holding a NUL byte is refused" {
  mkdir -p "$T/config"
  printf '%s\0\n' "$LD" > "$T/config/run-approved-packet-ledger"
  chmod 600 "$T/config/run-approved-packet-ledger"
  cfg_bad
}

@test "config: a file owned by another user is refused" {
  local MK_UID
  MK_UID=$(($(/usr/bin/id -u) + 1))
  cfg_write "$LD"
  cfg_bad
}

@test "config: --check does not look at the ledger, so it passes with no config file or a bad one" {
  cfg_script
  newpkt p
  run_check "$P"
  [ "$status" -eq 0 ] || { echo "check rc $status: $output" >&2; return 1; }
  cfg_write 'not-a-path'
  run_check "$P"
  [ "$status" -eq 0 ] || { echo "check rc $status: $output" >&2; return 1; }
  [ ! -e "$MARKER" ]
  [ ! -e "$LEDGER" ]
}

@test "config: a symlink to a good file is refused" {
  cfg_write "$LD"
  mv "$T/config/run-approved-packet-ledger" "$T/good"
  ln -s "$T/good" "$T/config/run-approved-packet-ledger"
  cfg_bad
  # its own reason: on Linux a link's mode (777) would get it refused as writable too
  [[ $output == *"is a symlink, so it does not count"* ]]
}

@test "config: a group-writable file is refused" {
  cfg_write "$LD"
  chmod 620 "$T/config/run-approved-packet-ledger"
  cfg_bad
}

@test "config: a world-writable file is refused" {
  cfg_write "$LD"
  chmod 602 "$T/config/run-approved-packet-ledger"
  cfg_bad
}

@test "config: a folder at the file's path is refused" {
  mkdir -p "$T/config/run-approved-packet-ledger"
  chmod 700 "$T/config/run-approved-packet-ledger"
  cfg_bad
}

@test "config: a FIFO at the file's path is refused and not read" {
  local wpid
  mkdir -p "$T/config"
  mkfifo -m 600 "$T/config/run-approved-packet-ledger"
  cfg_script
  newpkt p
  # a writer with a good value waits, so a script that did open the FIFO would go on, not hang
  printf '%s\n' "$LD" 3>&- > "$T/config/run-approved-packet-ledger" &
  wpid=$!
  run_real "$P"
  kill -KILL "$wpid" 2>/dev/null || true
  wait "$wpid" 2>/dev/null || true
  cfg_refused "$T/config/run-approved-packet-ledger"
}

@test "config: the directory the file names must exist, and it is not created" {
  cfg_write "$T/no-such-ledger-dir"
  cfg_run
  refusal_lines 'ledger directory'
  [ ! -e "$MARKER" ]
  [ ! -e "$T/no-such-ledger-dir" ]
}

# stub_home_honoured: a probe run, with the ledger directory set so that no config file is read,
# that shows INSTALL getting the stub's home. A test that leaves the config folder to the home runs
# this first: a script that goes to the real home instead fails here and never reads the real folder.
stub_home_honoured() {
  local MARKER="$T/probe-marker"
  local -x TMPDIR="$T/probe-tmp"
  mkdir -p "$TMPDIR" "$T/pwhome" "$T/probe-ledger"
  chmod 700 "$TMPDIR"
  pwid_stub "packet-user:*:501:20::0:0:Packet User:$T/pwhome:/bin/bash"
  MK_PWID="$T/id-stub" MK_OS=Darwin mkscript "$T/probe-ledger"
  newpkt probe
  run_real "$P"
  grep -Fx "HOME=$T/pwhome" "$MARKER" > /dev/null || { echo "the stub home was not used: $output" >&2; return 1; }
}

@test "config: by default the file is under the passwd home, never HOME, XDG_CONFIG_HOME or the environment" {
  local f
  stub_home_honoured
  mkdir -p "$T/pwhome/.config/crewkit" "$HOME/.config/crewkit" "$T/xdg/crewkit" "$T/decoy"
  printf '%s\n' "$LD" > "$T/pwhome/.config/crewkit/run-approved-packet-ledger"
  for f in "$HOME/.config/crewkit" "$T/xdg/crewkit"; do
    printf '%s\n' "$T/decoy" > "$f/run-approved-packet-ledger"
    chmod 600 "$f/run-approved-packet-ledger"
  done
  chmod 600 "$T/pwhome/.config/crewkit/run-approved-packet-ledger"
  MK_PWID="$T/id-stub" MK_OS=Darwin MK_CFG= mkscript ""
  newpkt p
  S=$(sums_sha "$P")
  run env XDG_CONFIG_HOME="$T/xdg" T_CONFIG_DIR="$T/xdg/crewkit" T_LEDGER_DIR="$T/decoy" "$SCRIPT" --sums "$S" "$P"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  [ "$(ledger_lines)" -eq 2 ]
  [ ! -e "$T/decoy/run-approved-packet.tsv" ]
}

# pwid_stub LINE: a stub for `id -P <user>` at $T/id-stub that prints LINE, or, with no LINE,
# exits 1 with no output. Anything other than `-P <user>` exits 1.
pwid_stub() {
  local s="$T/id-stub"
  {
    printf '#!/bin/bash\n'
    printf '[ "$1" = -P ] && [ -n "$2" ] || exit 1\n'
    if [ $# -gt 0 ]; then
      printf "printf '%%s\\\\n' '%s'\n" "$1"
    else
      printf 'exit 1\n'
    fi
  } > "$s"
  chmod +x "$s"
}

@test "home: on macOS the passwd home is field 9 of id -P" {
  stub_home_honoured
  want="$T/pwhome/.config/crewkit/run-approved-packet-ledger"
  MK_PWID="$T/id-stub" MK_OS=Darwin MK_CFG= mkscript ""
  newpkt p
  run_real "$P"
  refusal_lines 'is not set'
  printf '%s\n' "$output" | grep -F -- "$want" > /dev/null || { echo "no mention of $want in: $output" >&2; return 1; }
  [ ! -e "$MARKER" ]
  [ ! -e "$LEDGER" ]
  [ ! -e "$T/pwhome/.config" ]
}

@test "home: on macOS a missing user (id -P fails) is refused" {
  pwid_stub
  newpkt p
  MK_PWID="$T/id-stub" MK_OS=Darwin mkscript
  run_real "$P"
  expect_refused 'cannot determine the home directory'
}

@test "home: on macOS a non-absolute field 9 is refused" {
  pwid_stub "packet-user:*:501:20::0:0:Packet User:relative/home:/bin/bash"
  newpkt p
  MK_PWID="$T/id-stub" MK_OS=Darwin mkscript
  run_real "$P"
  expect_refused 'cannot determine the home directory'
}

@test "home: on macOS an empty field 9 is refused" {
  pwid_stub "packet-user:*:501:20::0:0:Packet User::/bin/bash"
  newpkt p
  MK_PWID="$T/id-stub" MK_OS=Darwin mkscript
  run_real "$P"
  expect_refused 'cannot determine the home directory'
}

@test "home: on a non-macOS OS, id -P is not used" {
  # the ledger directory and the config folder are both set, so the real home is only INSTALL's HOME
  pwid_stub "packet-user:*:501:20::0:0:Packet User:$T/pwhome:/bin/bash"
  newpkt p
  MK_PWID="$T/id-stub" MK_OS=Linux mkscript
  run_real "$P"
  if printf '%s\n' "$output" | grep -F -- "$T/pwhome" > /dev/null; then
    echo "the id -P stub home was used: $output" >&2
    return 1
  fi
  if [ -e "$MARKER" ] && grep -Fx "HOME=$T/pwhome" "$MARKER" > /dev/null; then
    echo "INSTALL got the id -P stub home" >&2
    return 1
  fi
  [ ! -e "$T/pwhome" ]
}

@test "home: the script no longer calls dscl" {
  [ "$(grep -c 'dscl' "$ORIG" || true)" -eq 0 ]
}

@test "ledger: a path holding a tab is refused" {
  local TAB=$'\t'
  newpkt p
  mkdir "$T/led${TAB}ger"
  mkscript "$T/led${TAB}ger"
  run_real "$P"
  expect_refused 'tab or a newline'
  [ ! -e "$T/led${TAB}ger/run-approved-packet.tsv" ]
}

@test "ledger: a symlinked file, a directory in its place, an unwritable file and an unwritable directory are each refused for their own reason" {
  [ "$(id -u)" -ne 0 ] || skip "root ignores file modes"
  newpkt a
  : > "$T/real-ledger"
  ln -s "$T/real-ledger" "$LEDGER"
  run_real "$P"
  refusal_lines 'symlink'
  [ ! -e "$MARKER" ]
  [ ! -s "$T/real-ledger" ]
  rm -f "$LEDGER"

  newpkt b
  mkdir "$LEDGER"
  run_real "$P"
  refusal_lines 'not a writable regular file'
  [ ! -e "$MARKER" ]
  rmdir "$LEDGER"

  newpkt c
  : > "$LEDGER"
  chmod 0444 "$LEDGER"
  run_real "$P"
  chmod 0644 "$LEDGER"
  refusal_lines 'not a writable regular file'
  [ ! -e "$MARKER" ]
  rm -f "$LEDGER"

  newpkt d
  chmod 0555 "$LD"
  run_real "$P"
  chmod 0755 "$LD"
  refusal_lines 'ledger directory .* is not writable'
  [ ! -e "$MARKER" ]
}

@test "ledger: when the BEFORE line cannot be appended, nothing runs" {
  skip_unless_acl
  newpkt p
  : > "$LEDGER"
  /bin/chmod +a "user:$(/usr/bin/id -un) deny append" "$LEDGER"   # writable by mode, but no append
  run_real "$P"
  /bin/chmod -N "$LEDGER"
  refusal_lines 'BEFORE'
  [ ! -e "$MARKER" ]
  [ ! -s "$LEDGER" ]
}

@test "ledger: when the AFTER line cannot be appended there is a warning and INSTALL's rc stands" {
  skip_unless_acl
  newpkt p
  cat > "$P/INSTALL" <<EOF
#!/bin/bash
echo install-ran >> '$MARKER'
/bin/chmod +a "user:$(/usr/bin/id -un) deny append" '$LEDGER'
exit 0
EOF
  reseal "$P"
  run_real "$P"
  [ -e "$LEDGER" ] && /bin/chmod -N "$LEDGER"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  grep -Fx 'install-ran' "$MARKER" > /dev/null
  printf '%s\n' "$output" | grep -i 'WARNING' | grep -i 'AFTER' > /dev/null
  printf '%s\n' "$output" | grep -F 'run-approved-packet: ran INSTALL' > /dev/null
}

# ---- 21. the copy base, and trailing blanks in names ----

# no_copy_dirs BASE: no run-approved-packet.* entry exists directly under BASE
no_copy_dirs() {
  local left
  left=$(ls -A "$1" | grep '^run-approved-packet\.' || true)
  [ -z "$left" ] || { echo "a copy directory was made under $1: $left" >&2; return 1; }
}

# expect_unsafe_base BASE: --check and the real run are both refused for the copy base, and no
# copy directory is made under it
expect_unsafe_base() {
  local b=$1
  TMPDIR=$b
  export TMPDIR
  newpkt p
  run_check "$P"
  expect_refused 'TMPDIR|copy base|unsafe'
  no_copy_dirs "$b"
  run_real "$P"
  expect_refused 'TMPDIR|copy base|unsafe'
  no_copy_dirs "$b"
}

@test "copy base: a TMPDIR that is world-writable without the sticky bit is refused by --check and by the real run, and no copy directory is made" {
  mkdir "$T/unsafe-777"
  chmod 0777 "$T/unsafe-777"
  expect_unsafe_base "$T/unsafe-777"
}

@test "copy base: a TMPDIR that is world-writable with the sticky bit (1777) is allowed" {
  mkdir "$T/sticky-1777"
  chmod 1777 "$T/sticky-1777"
  TMPDIR="$T/sticky-1777"
  export TMPDIR
  newpkt p
  run_check "$P"
  [ "$status" -eq 0 ] || { echo "check rc $status: $output" >&2; return 1; }
  last_line | grep -E '^run-approved-packet: would run INSTALL \([0-9]+ file\(s\)\)$' > /dev/null
  [ ! -e "$MARKER" ]
  [ ! -e "$LEDGER" ]
}

@test "copy base: a TMPDIR that is group-writable without the sticky bit (0770) is refused by --check and by the real run, and no copy directory is made" {
  mkdir "$T/unsafe-770"
  chmod 0770 "$T/unsafe-770"
  expect_unsafe_base "$T/unsafe-770"
}

@test "copy base: a TMPDIR that is a symlink to a private directory we own is refused as 'not a real directory', and no copy directory is made under the target" {
  mkdir "$T/link-target"
  chmod 0700 "$T/link-target"
  ln -s "$T/link-target" "$T/link-base"
  TMPDIR="$T/link-base"
  export TMPDIR
  newpkt p
  run_check "$P"
  expect_refused 'not a real directory'
  no_copy_dirs "$T/link-target"
}

@test "copy base: a TMPDIR owned by neither us nor root is refused as 'owned by uid'" {
  local me cand u found=
  me=$(/usr/bin/id -u)
  for cand in /var/db/* /var/spool/* /var/lib/* /var/empty; do
    [ -d "$cand" ] || continue
    [ ! -L "$cand" ] || continue
    if [ "$(/usr/bin/uname -s)" = Darwin ]; then
      u=$(/usr/bin/stat -f %u "$cand" 2>/dev/null) || continue
    else
      u=$(/usr/bin/stat -c %u "$cand" 2>/dev/null) || continue
    fi
    case $u in ''|*[!0-9]*) continue ;; esac
    if [ "$u" != "$me" ] && [ "$u" != 0 ]; then
      found=$cand
      break
    fi
  done
  [ -n "$found" ] || skip "no directory under /var/db, /var/spool, /var/lib or /var/empty is owned by a uid other than ours and root"
  TMPDIR=$found
  export TMPDIR
  newpkt p
  run_check "$P"
  expect_refused 'owned by uid'
}

@test "reviewer equals the packet author apart from a trailing space on the Reviewer line: refused" {
  newpkt p
  rv_sub "$P" 's/^Reviewer: .*/Reviewer: builder-a /'
  run_real "$P"
  expect_refused 'Reviewer .* is the same as the Packet author'
}

@test "reviewer equals the packet author apart from a trailing CR on the Reviewer line (CRLF): refused" {
  local CR=$'\r'
  newpkt p
  rv_sub "$P" "s/^Reviewer: .*/Reviewer: builder-a${CR}/"
  run_real "$P"
  expect_refused 'Reviewer .* is the same as the Packet author'
}

@test "reviewer equals the packet author apart from a trailing space on the Packet author line: refused" {
  newpkt p
  printf '# Packet\n\nPacket author: builder-a \nGlobal settings: none\n' > "$P/PACKET.md"
  reseal "$P"
  rv_sub "$P" 's/^Reviewer: .*/Reviewer: builder-a/'
  run_real "$P"
  expect_refused 'Reviewer .* is the same as the Packet author'
}

# ---- 22. the copy is entered once, the default base, leading blanks ----

@test "swap: the copy directory renamed away and a look-alike put at its path after the copy is not what runs" {
  newpkt p
  # INSTALL tells where it runs: in a directory whose name ends in .moved (the checked directory,
  # renamed) or at the old path (the look-alike). The look-alike has the same bytes, so every
  # check passes on it; only where INSTALL runs differs.
  cat > "$P/INSTALL" <<EOF
#!/bin/bash
case "\$(pwd -P)" in
  *.moved) : > '$T/ran-in-moved' ;;
  *) : > '$T/lookalike-marker' ;;
esac
exit 0
EOF
  reseal "$P"
  I=$(file_sha "$P/INSTALL")
  cat > "$T/swaphook.sh" <<EOF
#!/bin/bash
for c in '$TMPDIR'/run-approved-packet.*; do
  [ -d "\$c" ] || continue
  mv "\$c" "\$c.moved" || exit 1
  mkdir "\$c" || exit 1
  chmod 700 "\$c"
  for f in "\$c.moved"/*; do cat "\$f" > "\$c/\${f##*/}"; done
  chmod 755 "\$c/INSTALL"
done
: > '$T/swap.ran'
EOF
  chmod +x "$T/swaphook.sh"
  mkscript "$LD" "$T/swaphook.sh"
  run_real "$P"
  [ -f "$T/swap.ran" ]
  [ "$status" -eq 0 ] || { echo "want rc 0, got $status: $output" >&2; return 1; }
  [ -f "$T/ran-in-moved" ] || { echo "INSTALL did not run in the renamed (checked) directory: $output" >&2; return 1; }
  if [ -e "$T/lookalike-marker" ]; then echo "the look-alike's INSTALL ran: $output" >&2; return 1; fi
  if [ -e "$LEDGER" ]; then [ "$(ledger_field 1 5)" = "$I" ]; fi
}

@test "copy base: with TMPDIR unset, --check passes on a good packet" {
  newpkt p
  ensure_script
  # Note: each run of this test leaves one run-approved-packet.* directory in the host's default
  # temp dir (/private/tmp on macOS, /tmp elsewhere), because the script never removes copies.
  run env -u TMPDIR "$SCRIPT" --check "$P"
  [ "$status" -eq 0 ] || { echo "check rc $status: $output" >&2; return 1; }
  last_line | grep -E '^run-approved-packet: would run INSTALL \([0-9]+ file\(s\)\)$' > /dev/null
  [ ! -e "$MARKER" ]
  [ ! -e "$LEDGER" ]
}

@test "reviewer equals the packet author apart from leading spaces after 'Reviewer:': refused" {
  newpkt p
  rv_sub "$P" 's/^Reviewer: .*/Reviewer:  builder-a/'
  run_real "$P"
  expect_refused 'Reviewer .* is the same as the Packet author'
}

@test "a Reviewer line with only spaces after the colon counts as no Reviewer line: refused" {
  newpkt p
  rv_sub "$P" 's/^Reviewer: .*/Reviewer:    /'
  run_real "$P"
  expect_refused "has no .Reviewer"
}

@test "reviewer equals the packet author apart from leading spaces after 'Packet author:': refused" {
  newpkt p
  printf '# Packet\n\nPacket author:  builder-a\nGlobal settings: none\n' > "$P/PACKET.md"
  reseal "$P"
  rv_sub "$P" 's/^Reviewer: .*/Reviewer: builder-a/'
  run_real "$P"
  expect_refused 'Reviewer .* is the same as the Packet author'
}

# ---- 23. no inherited ACL on the copy, a blank Packet author ----

@test "copy ACL: an inheritable ACE on the copy base is not inherited by the copy directory or by INSTALL (Darwin)" {
  skip_unless_acl
  newpkt p
  /bin/chmod +a "everyone allow add_file,delete_child,write,file_inherit,directory_inherit" "$TMPDIR"
  cat > "$T/aclhook.sh" <<EOF
#!/bin/bash
/bin/ls -led . > '$T/acl-dir.txt'
/bin/ls -le ./INSTALL > '$T/acl-install.txt'
EOF
  chmod +x "$T/aclhook.sh"
  mkscript "$LD" "$T/aclhook.sh"
  run_real "$P"
  [ "$status" -eq 0 ] || { echo "rc $status: $output" >&2; return 1; }
  [ -s "$T/acl-dir.txt" ] || { echo "the hook did not record the copy directory listing" >&2; return 1; }
  [ -s "$T/acl-install.txt" ] || { echo "the hook did not record the INSTALL listing" >&2; return 1; }
  local f mode
  for f in acl-dir acl-install; do
    if grep -E '^ *[0-9]+: ' "$T/$f.txt" > /dev/null; then
      echo "$f has an ACL entry: $(cat "$T/$f.txt")" >&2
      return 1
    fi
    mode=$(head -n 1 "$T/$f.txt" | cut -d' ' -f1)
    case $mode in
      *+) echo "$f mode string ends in +: $mode" >&2; return 1 ;;
    esac
  done
}

@test "a Packet author line with only spaces counts as no Packet author line: refused" {
  newpkt p
  printf '# Packet\n\nPacket author:    \nGlobal settings: none\n' > "$P/PACKET.md"
  reseal "$P"
  run_real "$P"
  expect_refused "has no 'Packet author: <name>' line"
}

# ---- 24. global settings: a lint that INSTALL's global changes are named in PACKET.md ----

# gpacket NAME INSTALL-LINE GLOBAL-TEXT: a sealed packet in $P whose INSTALL is a shebang plus
# INSTALL-LINE (never run: every use is refused, or only checked) and whose PACKET.md ends with
# GLOBAL-TEXT (printf format, may hold several lines; empty means no Global settings line at all).
gpacket() {
  newpkt "$1"
  printf '#!/bin/bash\n%s\n' "$2" > "$P/INSTALL"
  printf '# Packet\n\nPacket author: builder-a\n' > "$P/PACKET.md"
  [ -z "$3" ] || printf "$3" >> "$P/PACKET.md"
  reseal "$P"
}

# refused_both NAME INSTALL-LINE GLOBAL-TEXT ERE: refused under --check and in the real run
refused_both() {
  gpacket "$1" "$2" "$3"
  run_check "$P"
  expect_refused "$4"
  run_real "$P"
  expect_refused "$4"
}

@test "global settings: a packet with no 'Global settings:' line is refused and INSTALL does not run" {
  refused_both g1 'echo hi' '' 'Global settings'
}

@test "global settings: git config --global core.hooksPath with 'Global settings: none' is refused, naming core.hooksPath" {
  refused_both g2 'git config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: the same INSTALL with the key listed under 'Global settings:' passes --check and runs nothing" {
  gpacket g3 'git config --global core.hooksPath /x' 'Global settings:\n- git config --global core.hooksPath\n'
  run_check "$P"
  [ "$status" -eq 0 ] || { echo "check rc $status: $output" >&2; return 1; }
  last_line | grep -E '^run-approved-packet: would run INSTALL \([0-9]+ file\(s\)\)$' > /dev/null
  [ ! -e "$MARKER" ]
  [ ! -e "$LEDGER" ]
}

@test "global settings: a packet that names a different setting is refused, naming the unnamed one" {
  refused_both g3b 'git config --global core.hooksPath /x' 'Global settings:\n- git config --global user.name\n' 'core\.hooksPath'
}

@test "global settings: defaults write com.example.app with 'Global settings: none' is refused, naming the domain" {
  refused_both g4 'defaults write com.example.app Key -bool true' 'Global settings: none\n' 'com\.example\.app'
}

@test "global settings: launchctl load with 'Global settings: none' is refused, naming launchctl" {
  refused_both g5 'launchctl load /x.plist' 'Global settings: none\n' 'launchctl'
}

@test "global settings: crontab - with 'Global settings: none' is refused, naming crontab" {
  refused_both g6 'echo "0 * * * * x" | crontab -' 'Global settings: none\n' 'crontab'
}

@test "global settings: a write to a settings.json with 'Global settings: none' is refused, naming settings.json" {
  refused_both g7 'cat x > "$HOME/.claude/settings.json"' 'Global settings: none\n' 'settings\.json'
}

@test "global settings: git config --system with 'Global settings: none' is refused" {
  refused_both g8 'git config --system user.name x' 'Global settings: none\n' 'user\.name|--system|git config'
}

# accepted_check NAME INSTALL-LINE GLOBAL-TEXT: passes --check, and INSTALL does not run.
accepted_check() {
  gpacket "$1" "$2" "$3"
  run_check "$P"
  [ "$status" -eq 0 ] || { echo "check rc $status: $output" >&2; return 1; }
  last_line | grep -E '^run-approved-packet: would run INSTALL \([0-9]+ file\(s\)\)$' > /dev/null
  [ ! -e "$MARKER" ]
  [ ! -e "$LEDGER" ]
}

# options between git and config
@test "global settings: git -C DIR config --global core.hooksPath is refused, naming core.hooksPath" {
  refused_both g9 'git -C /tmp config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: git -c a=b config --global core.hooksPath is refused, naming core.hooksPath" {
  refused_both g9b 'git -c a=b config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

# a line ending in a backslash is refused (lines are not joined)
@test "global settings: a git config split over a backslash-newline is refused because the line ends in a backslash" {
  refused_both g10 $'git config \\\n  --global core.hooksPath /x' 'Global settings: none\n' 'ends in a backslash'
}

# cp and mv onto a settings.json
@test "global settings: cp onto ~/.claude/settings.json is refused, naming settings.json" {
  refused_both g11 'cp x "$HOME/.claude/settings.json"' 'Global settings: none\n' 'settings\.json'
}

@test "global settings: mv onto ~/.claude/settings.json is refused, naming settings.json" {
  refused_both g11b 'mv x.tmp ~/.claude/settings.json' 'Global settings: none\n' 'settings\.json'
}

# this repo's own installers
@test "global settings: gh-target-hook.py --install is refused, naming settings.json" {
  refused_both g12 'python3 ./gh-target-hook.py --install --yes' 'Global settings: none\n' 'settings\.json'
}

@test "global settings: push-gate.sh install --global-hooks is refused, naming core.hooksPath" {
  refused_both g12b './push-gate.sh install --global-hooks --yes' 'Global settings: none\n' 'core\.hooksPath'
}

# split at ; && || | before reading the key and the scope
@test "global settings: a local git config then a global one on one line is refused, naming core.hooksPath" {
  refused_both g13 'git config user.email x; git config --global core.hooksPath /y' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: a local git config and an npm --global install is refused by the raw-text backstop naming git config --global, not core.x" {
  refused_both_absent g13b 'git config core.x y && npm i --global z' 'Global settings: none\n' 'git config --global' 'core\.x'
}

# list layout and quotes
@test "global settings: a blank line between the heading and a '- launchctl' item is accepted" {
  accepted_check g14 'launchctl load x' 'Global settings:\n\n- launchctl\n'
}

@test "global settings: a '* launchctl' bullet is accepted" {
  accepted_check g14b 'launchctl load x' 'Global settings:\n* launchctl\n'
}

@test "global settings: a quoted key in INSTALL matches the listed unquoted key" {
  accepted_check g15 'git config --global "core.hooksPath" /x' 'Global settings:\n- core.hooksPath\n'
}

@test "global settings: the refusal for an unnamed item says how to add it under 'Global settings:'" {
  gpacket g16 'git config --global core.hooksPath /x' 'Global settings:\n- launchctl\n'
  run_check "$P"
  expect_refused 'core\.hooksPath'
  expect_refused 'add'
  expect_refused 'Global settings:'
  expect_refused '- '
  run_real "$P"
  expect_refused 'add'
  expect_refused 'Global settings:'
}

# CR and trailing spaces after 'none'
@test "global settings: 'Global settings: none' with a trailing CR and spaces is accepted for a clean INSTALL" {
  accepted_check g17 'echo hi' 'Global settings: none  \r\n'
}

# comment lines, escaped command words and attached operators
@test "global settings: a comment line ending in a backslash is refused" {
  refused_both g18 $'# point hooks at the gate \\\ngit config --global core.hooksPath /x' 'Global settings: none\n' 'ends in a backslash'
}

@test "global settings: a backslash-escaped command word (\\git config --global) is refused, naming core.hooksPath" {
  refused_both g19 '\git config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: a settings.json word with a trailing & is refused, naming settings.json" {
  refused_both g20 'cp a ~/.claude/settings.json&' 'Global settings: none\n' 'settings\.json'
}

@test "global settings: a settings.json word with an attached redirect is refused, naming settings.json" {
  refused_both g21 'cp a ~/.claude/settings.json>/dev/null' 'Global settings: none\n' 'settings\.json'
}

@test "global settings: a git config after a single & on one line is refused, naming core.hooksPath" {
  refused_both g23 'sleep 1 & git config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: a local git config and an npm --global install after a single & is refused by the raw-text backstop naming git config --global, not core.x" {
  refused_both_absent g24 'git config core.x a & npm install --global foo' 'Global settings: none\n' 'git config --global' 'core\.x'
}

@test "global settings: a line ending in a backslash is refused, even in a comment before a harmless line" {
  refused_both g22 $'# a note \\\necho hi' 'Global settings: none\n' 'ends in a backslash'
}

# split words, redirections and abbreviated options
@test "global settings: a ':' line ending in a backslash before '#;git config --global' is refused" {
  refused_both g25 $':\\\n#;git config --global core.hooksPath /x' 'Global settings: none\n' 'ends in a backslash'
}

@test "global settings: a line ending in a backslash is refused (a word split across lines: gi\\ then t)" {
  refused_both g26 $'gi\\\nt config --global core.hooksPath /x' 'Global settings: none\n' 'ends in a backslash'
}

@test "global settings: a line ending in a backslash is refused (a word split across lines: --glo\\ then bal)" {
  refused_both g27 $'git config --glo\\\nbal core.hooksPath /x' 'Global settings: none\n' 'ends in a backslash'
}

@test "global settings: a line ending in two backslashes is itself refused as ending in a backslash (line 2), and the next line is still refused, naming core.hooksPath" {
  refused_both g28 $'echo x\\\\\ngit config --global core.hooksPath /x' 'Global settings: none\n' 'line 2 ends in a backslash'
  refused_both g28b $'echo x\\\\\ngit config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: git 2>&1 config --global is refused, naming core.hooksPath" {
  refused_both g29 'git 2>&1 config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: git >&2 config --global is refused, naming core.hooksPath" {
  refused_both g30 'git >&2 config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: git &>/dev/null config --global is refused, naming core.hooksPath" {
  refused_both g31 'git &>/dev/null config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: git config --glob (an abbreviated --global) is refused, naming core.hooksPath" {
  refused_both g32 'git config --glob core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: git config --sys (an abbreviated --system) is refused, naming core.hooksPath" {
  refused_both g33 'git config --sys core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: an abbreviated installer flag (x-hook.py --inst) is refused, naming settings.json" {
  refused_both g34 './tools/x-hook.py --inst' 'Global settings: none\n' 'settings\.json'
}

@test "global settings: a local git config --get with redirections is accepted" {
  accepted_check g35 'git config --get core.x 2>&1 >/dev/null' 'Global settings: none\n'
}

# comments in mid-line, multi-line strings, set/unset prefixes
@test "global settings: a mid-line comment ending in a backslash is refused" {
  refused_both g36 $': # note\\\ngit config --global core.hooksPath /x' 'Global settings: none\n' 'ends in a backslash'
}

@test "global settings: 'echo hi #' ending in a backslash is refused" {
  refused_both g37 $'echo hi #\\\ngit config --global core.hooksPath /x' 'Global settings: none\n' 'ends in a backslash'
}

@test "global settings: git config set --g (an abbreviated --global) is refused, naming core.hooksPath" {
  refused_both g38 'git config set --g core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: git config unset --s (an abbreviated --system) is refused, naming core.hooksPath" {
  refused_both g39 'git config unset --s core.hooksPath' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: a line starting with # inside a multi-line quoted string does not hide the git config, naming core.hooksPath" {
  refused_both g40 $'x=\'\n#\'; git config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: git 0<&- config --global is refused, naming core.hooksPath" {
  refused_both g41 'git 0<&- config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: a full-line comment that mentions nothing global before a harmless line is accepted" {
  accepted_check g42 $'# install the files\ncp a b' 'Global settings: none\n'
}

@test "global settings: a line ending in a backslash before a # line is refused (no joining)" {
  refused_both g43 $'echo a\\\n#b\ngit config --global core.hooksPath /x' 'Global settings: none\n' 'ends in a backslash'
}

@test "global settings: a comment line ending in a backslash is refused, even before a harmless continuation (git then config)" {
  refused_both g44 $'# next: git \\\nconfig --global core.x y' 'Global settings: none\n' 'ends in a backslash'
}

# lines ending in a backslash are refused; quoted separators
@test "global settings: a line ending in a backslash is refused (a word split across lines: gi\\ then t) after a multi-line quote" {
  refused_both g45 $'x=\'\n#\'; gi\\\nt config --global core.hooksPath /x' 'Global settings: none\n' 'ends in a backslash'
}

@test "global settings: a line ending in a backslash is refused after a comment line and a quoted # in a -c value" {
  refused_both g46 $': # c\\\ngit -c "x.y= #" config -\\\n-global core.hooksPath /x' 'Global settings: none\n' 'ends in a backslash'
}

@test "global settings: the refusal for a backslash at the end of a line names the line number" {
  refused_both g47 $'echo hi\ngit config \\\n --global core.x y' 'Global settings: none\n' 'line 3 ends in a backslash'
}

@test "global settings: a quoted semicolon inside a git -c value does not hide git config --global, naming core.hooksPath" {
  refused_both g48 'git -c "a;b" config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: a quoted pipe inside a git -c value does not hide git config --global, naming core.hooksPath" {
  refused_both g49 "git -c 'a|b' config --global core.hooksPath /x" 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: a quoted ampersand inside a git -c value does not hide git config --system, naming core.hooksPath" {
  refused_both g50 'git -c "a&b" config --system core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: a backslash that is not at the end of a line is accepted" {
  accepted_check g51 'printf "a\\tb\\n"' 'Global settings: none\n'
}

@test "global settings: a declared key in quotes stays named by its key (accepted when listed)" {
  accepted_check g52 'git config --global "core.hooksPath" /x' 'Global settings:\n- core.hooksPath\n'
}

# a command substitution or backtick between git and config; view 1 quote set
@test "global settings: git -C \$(pwd) config --global is refused, naming core.hooksPath" {
  refused_both g53 'git -C $(pwd) config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: git -C with a backtick substitution config --global is refused, naming core.hooksPath" {
  refused_both g54 'git -C `pwd` config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: git -c with a \$(...) value config --global is refused, naming core.x" {
  refused_both g55 'git -c a.b=$(echo 1) config --global core.x y' 'Global settings: none\n' 'core\.x'
}

@test "global settings: a git config --global inside x=\$(...) is refused, naming core.hooksPath" {
  refused_both g56 'x=$(git config --global core.hooksPath /x)' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: an open parenthesis inside a quoted git -c value does not hide git config --global, naming core.hooksPath" {
  refused_both g57 'git -c "a(b" config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: a close parenthesis inside a quoted git -c value does not hide git config --global, naming core.hooksPath" {
  refused_both g58 'git -c "a)b" config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: a backtick inside a quoted git -c value does not hide git config --global, naming core.hooksPath" {
  refused_both g59 'git -c "a`b" config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

# refused_both_absent NAME INSTALL-LINE GLOBAL-TEXT ERE ABSENT-ERE: as refused_both, and ABSENT-ERE
# does not appear in the output of either run
refused_both_absent() {
  gpacket "$1" "$2" "$3"
  run_check "$P"
  expect_refused "$4"
  ! printf '%s\n' "$output" | grep -E "$5" > /dev/null || { echo "check output names $5: $output" >&2; return 1; }
  run_real "$P"
  expect_refused "$4"
  ! printf '%s\n' "$output" | grep -E "$5" > /dev/null || { echo "real output names $5: $output" >&2; return 1; }
}

@test "global settings: a local git config with a quoted value, then npm i --global, is refused by the raw-text backstop naming git config --global, not core.x" {
  refused_both_absent g60 'git config core.x "a" ; npm i --global foo' 'Global settings: none\n' 'git config --global' 'core\.x'
}

@test "global settings: nested quote kinds in echo, then a local git config and npm i --global, are refused by the raw-text backstop naming git config --global, not core.y" {
  refused_both_absent g61 'echo "it'"'"'s" ; git config core.y z ; npm i --global foo' 'Global settings: none\n' 'git config --global' 'core\.y'
}

@test "global settings: a ; and ( together inside a quoted git -c value do not hide git config --global, naming core.hooksPath" {
  refused_both g62 'git -c "a;(b" config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: a ; and a backtick together inside a quoted git -c value do not hide git config --global, naming core.hooksPath" {
  refused_both g63 'git -c "a;`b" config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

# a separator inside a substitution between git and config
@test "global settings: a && inside \$(...) between git and config --global is refused, naming core.hooksPath" {
  refused_both g64 'git -C $(cd .. && pwd) config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: a quoted \$(...) holding a nested \$(...) and && between git and config --global is refused, naming core.hooksPath" {
  refused_both g65 'git -C "$(cd "$(dirname "$0")" && pwd)" config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: a pipe inside \$(...) between git and config --global is refused, naming core.x" {
  refused_both g66 'git -C $(ls -d /tmp/* | head -1) config --global core.x y' 'Global settings: none\n' 'core\.x'
}

@test "global settings: a && inside backticks between git and config --global is refused, naming core.x" {
  refused_both g67 'git -C `cd .. && pwd` config --global core.x y' 'Global settings: none\n' 'core\.x'
}

@test "global settings: a git config --global with a \$(...) after -C inside x=\$(...) is refused, naming core.x" {
  refused_both g68 'x=$(git -C $(pwd) config --global core.x y)' 'Global settings: none\n' 'core\.x'
}

@test "global settings: a ; and a close parenthesis inside a quoted git -c value do not hide git config --global, naming core.hooksPath" {
  refused_both g69 'git -c "a;)b" config --global core.hooksPath /x' 'Global settings: none\n' 'core\.hooksPath'
}

@test "global settings: a local git config whose value has a && inside \$(...) is accepted" {
  accepted_check g70 'git config core.x "$(cd .. && pwd)"' 'Global settings: none\n'
}

@test "global settings: x=\$(git rev-parse ...) then npm i --global is accepted" {
  accepted_check g71 'x=$(git rev-parse --show-toplevel) ; npm i --global foo' 'Global settings: none\n'
}

# the raw-text backstop and the balance check
@test "global settings: g=git; \$g config --global is refused by the raw-text backstop, naming git config --global" {
  refused_both g72 'g=git; $g config --global core.x y' 'Global settings: none\n' 'git config --global'
}

@test "global settings: G=git ; \"\$G\" config --system is refused by the raw-text backstop, naming git config --global" {
  refused_both g73 'G=git ; "$G" config --system core.x y' 'Global settings: none\n' 'git config --global'
}

@test "global settings: the raw-text backstop item is satisfied when the section holds git config --global" {
  accepted_check g74 'g=git; $g config --global core.x y' 'Global settings:\n- git config --global\n'
}

@test "global settings: an unclosed double quote is refused, naming the line" {
  refused_both g75 'echo "abc' 'Global settings: none\n' 'line 2 has an unclosed quote'
}

@test "global settings: an unclosed \$( is refused, naming the line" {
  refused_both g76 'echo $(pwd' 'Global settings: none\n' 'line 2 has an unclosed'
}

@test "global settings: an unclosed backtick is refused, naming the line" {
  refused_both g77 'echo `pwd' 'Global settings: none\n' 'line 2 has an unclosed'
}

@test "global settings: a double quote left open across lines around git config --global is refused, naming line 2" {
  refused_both g78 $'git -c "a.b=x\n" config --global core.hooksPath /x' 'Global settings: none\n' 'line 2 has an unclosed quote'
}

@test "global settings: an apostrophe in a comment line and a backslash-escaped apostrophe are balanced and accepted" {
  accepted_check g79 $'# don\'t touch this\necho it\\\'s' 'Global settings: none\n'
}

@test "global settings: balanced quotes, \$( ) and backticks on one line are accepted" {
  accepted_check g80 'echo "it'"'"'s (fine)" ; echo $(pwd) ; echo `date`' 'Global settings: none\n'
}

@test "global settings: an apostrophe only in a trailing comment is accepted" {
  accepted_check g81 'echo hi # don'"'"'t' 'Global settings: none\n'
}

@test "global settings: a \$(...) inside double quotes opens a new quote context, so its quoted ; does not hide git config --global, naming core.x" {
  refused_both g82 'git -C "$(echo "a;b")" config --global core.x y' 'Global settings: none\n' 'core\.x'
}

@test "global settings: a full-line comment with ; and ( inside a quoted -c value still names core.x (view 1 drops quoted parentheses)" {
  refused_both g83 '# git -c "a;(" config --global core.x y' 'Global settings: none\n' 'core\.x'
}

@test "global settings: a full-line comment with ; and a backtick inside a quoted -c value still names core.x (view 1 drops quoted backticks)" {
  refused_both g84 '# git -c "a;`" config --global core.x y' 'Global settings: none\n' 'core\.x'
}

@test "global settings: a full-line comment with ; and ) inside a quoted -c value still names core.x (view 1 drops a quoted closing parenthesis)" {
  refused_both g85 '# git -c "a;)" config --global core.x y' 'Global settings: none\n' 'core\.x'
}

# ---- 25. global git settings fingerprint ----

# The real run reads the global git settings (names and value hashes) before and after INSTALL and
# refuses (rc 3) when a name changed that PACKET.md's Global settings section does not declare.
# Every test uses a scratch passwd home $T/pwhome (the id -P stub with MK_OS=Darwin), so the real
# home is never touched. The git commands live in the payload script w.sh, so INSTALL's own text
# names no global git write and the text lint stays quiet.

# gfp_build NAME W-BODY GLOBAL-TEXT: a sealed packet in $P whose INSTALL runs ./w.sh (holding W-BODY)
# and exits $INSTALL_RC; PACKET.md ends with GLOBAL-TEXT (printf format); the script copy uses the
# passwd stub whose home is $T/pwhome (made empty here). The test seeds $T/pwhome files afterwards.
GFP_NONE='Global settings: none\n'
gfp_build() {
  pwid_stub "packet-user:*:501:20::0:0:Packet User:$T/pwhome:/bin/bash"
  mkdir -p "$T/pwhome"
  newpkt "$1"
  printf '%s\n' "$2" > "$P/w.sh"
  {
    printf '#!/bin/bash\n'
    printf "echo ran >> '%s'\n" "$MARKER"
    printf '/bin/bash ./w.sh\n'
    printf 'exit %s\n' "$INSTALL_RC"
  } > "$P/INSTALL"
  printf '# Packet\n\nPacket author: builder-a\n' > "$P/PACKET.md"
  printf "$3" >> "$P/PACKET.md"
  reseal "$P" PACKET.md INSTALL payload.txt w.sh
  MK_PWID="$T/id-stub" MK_OS=Darwin mkscript
}

# gfp_after_line: the AFTER ledger line (line 2)
gfp_after_line() { sed -n 2p "$LEDGER"; }

# gfp_undeclared NAME COUNT: rc 3, INSTALL ran, a REFUSED line names NAME, and the AFTER ledger line
# ends in rc=<n><tab>git-settings=UNDECLARED:COUNT
gfp_undeclared() {
  [ "$status" -eq 3 ] || { echo "want rc 3, got $status: $output" >&2; return 1; }
  [ -f "$MARKER" ] || { echo "INSTALL did not run" >&2; return 1; }
  printf '%s\n' "$output" | grep -Fx "run-approved-packet: REFUSED: undeclared global git setting changed: $1" > /dev/null \
    || { echo "no REFUSED line for $1 in: $output" >&2; return 1; }
  [ "$(ledger_lines)" -eq 2 ] || { echo "want 2 ledger lines" >&2; return 1; }
  gfp_after_line | grep -E $'\trc=[0-9]+\tgit-settings=UNDECLARED:'"$2"'$' > /dev/null \
    || { echo "AFTER line does not end in git-settings=UNDECLARED:$2: $(gfp_after_line)" >&2; return 1; }
}

# gfp_ok: rc 0, INSTALL ran, no REFUSED line, and the AFTER ledger line ends in rc=0<tab>git-settings=ok
gfp_ok() {
  [ "$status" -eq 0 ] || { echo "want rc 0, got $status: $output" >&2; return 1; }
  [ -f "$MARKER" ] || { echo "INSTALL did not run" >&2; return 1; }
  if printf '%s\n' "$output" | grep -q 'REFUSED'; then echo "unexpected REFUSED in: $output" >&2; return 1; fi
  gfp_after_line | grep -E $'\trc=0\tgit-settings=ok$' > /dev/null \
    || { echo "AFTER line does not end in git-settings=ok: $(gfp_after_line)" >&2; return 1; }
}

@test "git settings: an undeclared add by a payload script is refused with rc 3 and stays in place" {
  gfp_build s1 'git config --global user.name X' "$GFP_NONE"
  run_real "$P"
  gfp_undeclared user.name 1
  [ "$(HOME="$T/pwhome" git config --global --get user.name)" = X ]
}

@test "git settings: an undeclared value change through git config --file on the global file is refused, naming core.editor" {
  gfp_build s2 'git config --file "$HOME/.gitconfig" core.editor vi' "$GFP_NONE"
  printf '[core]\n\teditor = nano\n' > "$T/pwhome/.gitconfig"
  run_real "$P"
  gfp_undeclared core.editor 1
  [ "$(HOME="$T/pwhome" git config --global --get core.editor)" = vi ]
}

@test "git settings: an undeclared unset is refused, naming core.editor" {
  gfp_build s3 'git config --global --unset core.editor' "$GFP_NONE"
  printf '[core]\n\teditor = nano\n' > "$T/pwhome/.gitconfig"
  run_real "$P"
  gfp_undeclared core.editor 1
  if HOME="$T/pwhome" git config --global --get core.editor > /dev/null; then
    echo "core.editor is still set" >&2
    return 1
  fi
}

@test "git settings: a direct append to the global file is refused, naming alias.co" {
  gfp_build s4 $'printf \'[alias]\\n\\tco = checkout\\n\' >> "$HOME/.gitconfig"' "$GFP_NONE"
  run_real "$P"
  gfp_undeclared alias.co 1
  [ "$(HOME="$T/pwhome" git config --global --get alias.co)" = checkout ]
}

@test "git settings: a write into an included file is refused, naming the changed name" {
  gfp_build s5 $'printf \'[core]\\n\\teditor = vi\\n\' > "$HOME/extra.gitconfig"' "$GFP_NONE"
  printf '[include]\n\tpath = extra.gitconfig\n' > "$T/pwhome/.gitconfig"
  printf '[core]\n\teditor = nano\n' > "$T/pwhome/extra.gitconfig"
  run_real "$P"
  gfp_undeclared core.editor 1
  [ "$(HOME="$T/pwhome" git config --global --includes --get core.editor)" = vi ]
}

@test "git settings: a declared change passes with git-settings=ok and no REFUSED line" {
  gfp_build s6 'git config --global user.name X' $'Global settings:\n- git config --global user.name\n'
  run_real "$P"
  gfp_ok
  [ "$(HOME="$T/pwhome" git config --global --get user.name)" = X ]
}

@test "git settings: 'Global settings: none' with no change passes with git-settings=ok" {
  gfp_build s7 'echo nothing-to-change' "$GFP_NONE"
  printf '[core]\n\teditor = nano\n' > "$T/pwhome/.gitconfig"
  run_real "$P"
  gfp_ok
}

@test "git settings: a value is never shown, neither the new one nor the old one, in the output or the ledger" {
  gfp_build s8 'git config --global user.email secret-marker-new-value' "$GFP_NONE"
  printf '[user]\n\tname = seeded-marker-old-value\n' > "$T/pwhome/.gitconfig"
  run_real "$P"
  gfp_undeclared user.email 1
  if printf '%s\n' "$output" | grep -F -e secret-marker-new -e seeded-marker-old > /dev/null; then
    echo "a value appears in the output: $output" >&2
    return 1
  fi
  if grep -F -e secret-marker-new -e seeded-marker-old "$LEDGER" > /dev/null; then
    echo "a value appears in the ledger" >&2
    return 1
  fi
}

@test "git settings: a third value added among several is refused, naming remote.o.fetch" {
  gfp_build s9 'git config --global --add remote.o.fetch c' "$GFP_NONE"
  printf '[remote "o"]\n\tfetch = a\n\tfetch = b\n' > "$T/pwhome/.gitconfig"
  run_real "$P"
  gfp_undeclared remote.o.fetch 1
}

@test "git settings: a value holding a newline is refused, naming user.note, with no stray line for its second half" {
  gfp_build s10 'git config --global user.note "$(printf '"'"'l1\nl2'"'"')"' "$GFP_NONE"
  run_real "$P"
  gfp_undeclared user.note 1
  if printf '%s\n' "$output" | grep -E '^(run-approved-packet: REFUSED: .*)?l2' > /dev/null; then
    echo "a stray line names the second half of the value: $output" >&2
    return 1
  fi
}

@test "git settings: INSTALL exiting 7 with an undeclared change is still rc 3, and the ran line keeps rc=7" {
  INSTALL_RC=7
  gfp_build s11 'git config --global user.name X' "$GFP_NONE"
  run_real "$P"
  gfp_undeclared user.name 1
  gfp_after_line | grep -E $'\trc=7\tgit-settings=UNDECLARED:1$' > /dev/null
  last_line | grep -E '^run-approved-packet: ran INSTALL \(sha [0-9a-f]{64}\) rc=7$' > /dev/null
}

@test "git settings: no global file before or after is not a failure, and none is created" {
  gfp_build s12 'echo nothing-to-change' "$GFP_NONE"
  [ ! -e "$T/pwhome/.gitconfig" ]
  run_real "$P"
  gfp_ok
  [ ! -e "$T/pwhome/.gitconfig" ]
}

@test "git settings: --check takes no snapshot, runs nothing and leaves the global file alone" {
  gfp_build s13 'git config --global user.name X' "$GFP_NONE"
  printf '[core]\n\teditor = nano\n' > "$T/pwhome/.gitconfig"
  cp "$T/pwhome/.gitconfig" "$T/gitconfig.before"
  run_check "$P"
  [ "$status" -eq 0 ] || { echo "check rc $status: $output" >&2; return 1; }
  last_line | grep -E '^run-approved-packet: would run INSTALL \([0-9]+ file\(s\)\)$' > /dev/null
  if printf '%s\n' "$output" | grep -q -e REFUSED -e git-settings; then echo "unexpected: $output" >&2; return 1; fi
  [ ! -e "$MARKER" ]
  [ ! -e "$LEDGER" ]
  cmp "$T/gitconfig.before" "$T/pwhome/.gitconfig"
}

@test "git settings: a change declared only for a different key is still refused, naming the undeclared one" {
  gfp_build s14 'git config --global user.email x-marker-value' $'Global settings:\n- git config --global user.name\n'
  run_real "$P"
  gfp_undeclared user.email 1
  if printf '%s\n' "$output" | grep -F 'changed: user.name' > /dev/null; then
    echo "the declared name was reported: $output" >&2
    return 1
  fi
}

# restore a mode the test removed, so bats can clean up
teardown() { chmod 600 "$T/pwhome/.gitconfig" 2>/dev/null || true; }

@test "git settings: a new XDG global file written by INSTALL is refused, naming core.hookspath" {
  gfp_build s15 $'mkdir -p "$HOME/.config/git"\nprintf \'[core]\\n\\thooksPath = /tmp/h\\n\' >> "$HOME/.config/git/config"' "$GFP_NONE"
  printf '[user]\n\tname = a\n' > "$T/pwhome/.gitconfig"
  run_real "$P"
  gfp_undeclared core.hookspath 1
}

@test "git settings: a changed value in the XDG file is refused when both global files exist" {
  gfp_build s16 'git config --file "$HOME/.config/git/config" user.email b' "$GFP_NONE"
  mkdir -p "$T/pwhome/.config/git"
  printf '[user]\n\tname = a\n' > "$T/pwhome/.gitconfig"
  printf '[user]\n\temail = a\n' > "$T/pwhome/.config/git/config"
  run_real "$P"
  gfp_undeclared user.email 1
}

@test "git settings: a write into a file named by includeIf is refused, naming core.hookspath" {
  gfp_build s17 $'printf \'[core]\\n\\thooksPath = /tmp/h\\n\' >> "$HOME/.gitconfig-work"' "$GFP_NONE"
  printf '[includeIf "gitdir:~/work/"]\n\tpath = ~/.gitconfig-work\n' > "$T/pwhome/.gitconfig"
  printf '[user]\n\tname = a\n' > "$T/pwhome/.gitconfig-work"
  run_real "$P"
  gfp_undeclared core.hookspath 1
}

@test "git settings: an included file that did not exist and is created by INSTALL is refused" {
  gfp_build s18 $'printf \'[user]\\n\\tname = z\\n\' > "$HOME/extra2.gitconfig"' "$GFP_NONE"
  printf '[include]\n\tpath = extra2.gitconfig\n' > "$T/pwhome/.gitconfig"
  [ ! -e "$T/pwhome/extra2.gitconfig" ]
  run_real "$P"
  gfp_undeclared user.name 1
}

@test "git settings: overwriting the runner's snapshot files in the copy's parent directory does not hide a change" {
  local body
  body=$(cat <<'EOF'
git config --global user.name X
h=$(printf '%s' 'v:X' | shasum -a 256 | cut -d' ' -f1)
d=$(dirname "$PACKET_COPY")
: > "$d/run-approved-packet-gitsnap.extra1"
for f in "$d"/run-approved-packet-gitsnap.*; do printf 'user.name\t%s\n' "$h" > "$f"; done
EOF
)
  gfp_build s19 "$body" "$GFP_NONE"
  run_real "$P"
  gfp_undeclared user.name 1
}

@test "git settings: a background child of INSTALL cannot write after the after-snapshot" {
  gfp_build s20 '( /bin/sleep 1; /usr/bin/git config --global user.name late ) </dev/null >/dev/null 2>&1 &' "$GFP_NONE"
  run_real "$P"
  gfp_ok
  sleep 2
  if HOME="$T/pwhome" git config --global --get user.name > /dev/null; then
    echo "the background child wrote user.name after INSTALL returned" >&2
    return 1
  fi
}

@test "git settings: a name holding a URL is shown as a short hash, never raw" {
  gfp_build s21 'git config --global "url.https://host.invalid/tok-marker-value/.insteadOf" "https://host.invalid/"' "$GFP_NONE"
  run_real "$P"
  [ "$status" -eq 3 ] || { echo "want rc 3, got $status: $output" >&2; return 1; }
  printf '%s\n' "$output" | grep -E '^run-approved-packet: REFUSED: undeclared global git setting changed: url\.[0-9a-f]{8}\.insteadof$' > /dev/null \
    || { echo "no hashed REFUSED line in: $output" >&2; return 1; }
  if printf '%s\n' "$output" | grep -F tok-marker-value > /dev/null; then
    echo "the credential appears in the output: $output" >&2
    return 1
  fi
  if grep -F tok-marker-value "$LEDGER" > /dev/null; then
    echo "the credential appears in the ledger" >&2
    return 1
  fi
}

@test "git settings: a declaration matches the subsection case-sensitively, so remote.Origin.url does not cover remote.origin.url" {
  gfp_build s22 'git config --global remote.origin.url x' $'Global settings:\n- git config --global remote.Origin.url\n'
  run_real "$P"
  gfp_undeclared remote.origin.url 1
}

@test "git settings: a declaration of user.name does not cover user.namex" {
  gfp_build s23 'git config --global user.namex v' $'Global settings:\n- git config --global user.name\n'
  run_real "$P"
  gfp_undeclared user.namex 1
}

@test "git settings: a declaration of user.namex does not cover user.name" {
  # the reverse of the test above: the declared word is longer than the changed name, so only the
  # check on the character after the name (x here) can tell them apart
  gfp_build s23b 'git config --global user.name v' $'Global settings:\n- git config --global user.namex\n'
  run_real "$P"
  gfp_undeclared user.name 1
}

@test "git settings: swapping the order of two values of one name is refused, naming remote.o.fetch" {
  gfp_build s24 $'printf \'[remote "o"]\\n\\tfetch = b\\n\\tfetch = a\\n\' > "$HOME/.gitconfig"' "$GFP_NONE"
  printf '[remote "o"]\n\tfetch = a\n\tfetch = b\n' > "$T/pwhome/.gitconfig"
  run_real "$P"
  gfp_undeclared remote.o.fetch 1
}

@test "git settings: a malformed global file before INSTALL is rc 1 with a REFUSED line, no ledger line and no marker" {
  gfp_build s25 'echo nothing-to-change' "$GFP_NONE"
  printf '[broken\n' > "$T/pwhome/.gitconfig"
  run_real "$P"
  refusal_lines 'global git settings'
  no_effects
}

@test "git settings: a global file made unreadable by INSTALL is rc 3, naming (unreadable global git settings)" {
  [ "$(id -u)" -ne 0 ] || skip "root reads files whatever their mode"
  gfp_build s26 'chmod 000 "$HOME/.gitconfig"' "$GFP_NONE"
  printf '[user]\n\tname = a\n' > "$T/pwhome/.gitconfig"
  run_real "$P"
  gfp_undeclared '(unreadable global git settings)' 1
}

@test "git settings: a tab in a subsection name is never matched by a declaration" {
  gfp_build s27 $'printf \'[url "a\\tb"]\\n\\tinsteadOf = x\\n\' >> "$HOME/.gitconfig"' $'Global settings:\n- git config --global url.a\n'
  run_real "$P"
  [ "$status" -eq 3 ] || { echo "want rc 3, got $status: $output" >&2; return 1; }
  [ "$(ledger_lines)" -eq 2 ] || { echo "want 2 ledger lines" >&2; return 1; }
  gfp_after_line | grep -E $'\trc=[0-9]+\tgit-settings=UNDECLARED:1$' > /dev/null \
    || { echo "AFTER line does not end in git-settings=UNDECLARED:1: $(gfp_after_line)" >&2; return 1; }
}

# ---- 25b. include values the snapshot cannot resolve, and further guards ----

# gfp_fan N: ~/.gitconfig names N include targets c1..cN at depth 1 (git itself refuses chains
# deeper than 10), each an empty file; with the two global files that is N + 2 members.
gfp_fan() {
  local i
  printf '[include]\n' > "$T/pwhome/.gitconfig"
  for ((i = 1; i <= $1; i++)); do
    printf '\tpath = c%s.gitconfig\n' "$i" >> "$T/pwhome/.gitconfig"
    : > "$T/pwhome/c$i.gitconfig"
  done
}

@test "git settings: an include.path of ~name/... before INSTALL fails closed with rc 1, no ledger line and no marker" {
  gfp_build t1 'echo nothing-to-change' "$GFP_NONE"
  # a real user name, so git itself expands it; only the runner's rule can refuse it
  printf '[include]\n\tpath = ~%s/extra\n' "$(id -un)" > "$T/pwhome/.gitconfig"
  run_real "$P"
  refusal_lines 'global git settings'
  no_effects
}

@test "git settings: an include.path of ~name/... written by INSTALL is rc 3, naming (unreadable global git settings)" {
  gfp_build t2 $'printf \'[include]\\n\\tpath = ~%s/extra\\n\' "$(/usr/bin/id -un)" > "$HOME/.gitconfig"' $'Global settings:\n- git config --global include.path\n'
  run_real "$P"
  gfp_undeclared '(unreadable global git settings)' 1
}

@test "git settings: an include.path starting with %(prefix) before INSTALL fails closed with rc 1" {
  gfp_build t3 'echo nothing-to-change' "$GFP_NONE"
  printf '[include]\n\tpath = %%(prefix)/etc/x\n' > "$T/pwhome/.gitconfig"
  run_real "$P"
  refusal_lines 'global git settings'
  no_effects
}

@test "git settings: a setting moved from one member to another with the same name and value is a change" {
  gfp_build t4 $'printf \'[include]\\n\\tpath = extra.gitconfig\\n\' > "$HOME/.gitconfig"\nprintf \'[user]\\n\\tname = a\\n\' > "$HOME/extra.gitconfig"' "$GFP_NONE"
  printf '[include]\n\tpath = extra.gitconfig\n[user]\n\tname = a\n' > "$T/pwhome/.gitconfig"
  : > "$T/pwhome/extra.gitconfig"
  run_real "$P"
  gfp_undeclared user.name 1
}

@test "git settings: a change in a file included two levels deep is refused, naming core.editor" {
  gfp_build t5 'git config --file "$HOME/b.gitconfig" core.editor vi' "$GFP_NONE"
  printf '[include]\n\tpath = a.gitconfig\n' > "$T/pwhome/.gitconfig"
  printf '[include]\n\tpath = b.gitconfig\n' > "$T/pwhome/a.gitconfig"
  printf '[core]\n\teditor = nano\n' > "$T/pwhome/b.gitconfig"
  run_real "$P"
  gfp_undeclared core.editor 1
}

@test "git settings: an absolute include path is followed, naming core.editor" {
  gfp_build t5b 'printf '"'"'[core]\n\teditor = vi\n'"'"' > "$HOME/abs.gitconfig"' "$GFP_NONE"
  printf '[core]\n\teditor = nano\n' > "$T/pwhome/abs.gitconfig"
  printf '[include]\n\tpath = %s\n' "$T/pwhome/abs.gitconfig" > "$T/pwhome/.gitconfig"
  run_real "$P"
  gfp_undeclared core.editor 1
}

@test "git settings: a relative include named in the XDG file resolves against the XDG file's directory, not the home" {
  gfp_build t6 'git config --file "$HOME/.config/git/side.gitconfig" core.editor vi' "$GFP_NONE"
  mkdir -p "$T/pwhome/.config/git"
  printf '[include]\n\tpath = side.gitconfig\n' > "$T/pwhome/.config/git/config"
  printf '[core]\n\teditor = nano\n' > "$T/pwhome/.config/git/side.gitconfig"
  printf '[core]\n\teditor = nano\n' > "$T/pwhome/side.gitconfig"
  run_real "$P"
  gfp_undeclared core.editor 1
}

@test "git settings: a new empty member (an include target created empty) is reported as (global git config files)" {
  gfp_build t7 ': > "$HOME/empty.gitconfig"' "$GFP_NONE"
  printf '[include]\n\tpath = empty.gitconfig\n' > "$T/pwhome/.gitconfig"
  [ ! -e "$T/pwhome/empty.gitconfig" ]
  run_real "$P"
  gfp_undeclared '(global git config files)' 1
}

@test "git settings: 51 config files (the two globals and 49 include targets) fail closed before INSTALL" {
  gfp_build t8 'echo nothing-to-change' "$GFP_NONE"
  gfp_fan 49
  run_real "$P"
  refusal_lines 'global git settings'
  no_effects
}

@test "git settings: 50 config files (the two globals and 48 include targets) are fine" {
  gfp_build t8b 'echo nothing-to-change' "$GFP_NONE"
  gfp_fan 48
  run_real "$P"
  gfp_ok
}

@test "git settings: INSTALL rewriting every writable file in its copy and in the copy's parent does not hide a change" {
  local body
  body=$(cat <<'EOF'
case $(basename "$PWD") in run-approved-packet.*) ;; *) exit 9 ;; esac
case $(basename "$(dirname "$PWD")") in tmp) ;; *) exit 9 ;; esac
git config --global user.name X
for f in "$PWD"/* "$(dirname "$PWD")"/*; do
  case $f in */INSTALL|*/w.sh) continue ;; esac
  if [ -f "$f" ] && [ -w "$f" ]; then printf 'x' > "$f"; fi
done
EOF
)
  gfp_build t9 "$body" "$GFP_NONE"
  run_real "$P"
  gfp_undeclared user.name 1
}

@test "git settings: a valueless key moved from one member to another is a change, naming x.k" {
  gfp_build u1 $'printf \'[include]\\n\\tpath = extra.gitconfig\\n\' > "$HOME/.gitconfig"\nprintf \'[x]\\n\\tk\\n\' > "$HOME/extra.gitconfig"' "$GFP_NONE"
  printf '[include]\n\tpath = extra.gitconfig\n[x]\n\tk\n' > "$T/pwhome/.gitconfig"
  : > "$T/pwhome/extra.gitconfig"
  run_real "$P"
  gfp_undeclared x.k 1
}

@test "git settings: a valueless key changed to an empty value is a change, naming x.k" {
  gfp_build u2 $'printf \'[x]\\n\\tk =\\n\' > "$HOME/.gitconfig"' "$GFP_NONE"
  printf '[x]\n\tk\n' > "$T/pwhome/.gitconfig"
  run_real "$P"
  gfp_undeclared x.k 1
}

@test "git settings: a change in the first line of a value holding a newline is refused, naming user.note" {
  # the first line changes (l1 to l0) and the last stays l2, so a hash of only the last line would not see it
  gfp_build u3 $'git config --global user.note "$(printf \'l0\\nl2\')"' "$GFP_NONE"
  printf '[user]\n\tnote = "l1\\nl2"\n' > "$T/pwhome/.gitconfig"
  run_real "$P"
  gfp_undeclared user.note 1
}

@test "git settings: an include of ~/x.gitconfig from the XDG file resolves against the home, not the XDG directory" {
  gfp_build u4 'git config --file "$HOME/x.gitconfig" core.editor vi' "$GFP_NONE"
  mkdir -p "$T/pwhome/.config/git"
  printf '[include]\n\tpath = ~/x.gitconfig\n' > "$T/pwhome/.config/git/config"
  printf '[core]\n\teditor = nano\n' > "$T/pwhome/x.gitconfig"
  printf '[core]\n\teditor = nano\n' > "$T/pwhome/.config/git/x.gitconfig"
  run_real "$P"
  gfp_undeclared core.editor 1
}

@test "git settings: a file included from many members is walked once, so the walk stays under the cap" {
  # ~/.gitconfig names d1..d25, and each of them names common.gitconfig: 2 + 25 + 1 = 28 members once
  # the walk drops repeats; listed again for every member that names it, it would be 52, over the
  # cap. (A cycle cannot test this: git itself refuses an include cycle while it parses a file.)
  local i
  gfp_build u5 ':' "$GFP_NONE"
  printf '[include]\n' > "$T/pwhome/.gitconfig"
  for ((i = 1; i <= 25; i++)); do
    printf '\tpath = d%s.gitconfig\n' "$i" >> "$T/pwhome/.gitconfig"
    printf '[include]\n\tpath = common.gitconfig\n' > "$T/pwhome/d$i.gitconfig"
  done
  : > "$T/pwhome/common.gitconfig"
  run_real "$P"
  gfp_ok
}

@test "git settings: a name holding a tab is reported by its fixed label, never raw" {
  gfp_build u6 $'printf \'[url "a\\tb"]\\n\\tinsteadOf = x\\n\' >> "$HOME/.gitconfig"' "$GFP_NONE"
  run_real "$P"
  gfp_undeclared '(name holding a tab)' 1
}
