#!/usr/bin/env bats
# `crewkit crewline`: the strict-envelope switch for crew outbox files. The verb is
# libexec/crewkit-crewline, the rules are libexec/ck/crewline.sh.
# Subverbs: check LINE, append NAME LINE, switch NAME [--offset N --at UTC] [--yes],
# scan NAME [--from OFFSET], share [NAME...] [--record].
#
# Fixed clock: D0 = 2026-11-01T00:00:00Z (epoch 1793491200). NOW is day 40 of that count, which is
# 2026-12-11T12:00:00Z. Every date below is worked out from fixed epochs in UTC (jq), never from the
# machine's timezone. Every file lives under $BATS_TEST_TMPDIR and every name and id is made up.

# shellcheck disable=SC2016  # dollar signs and backticks in the hostile text are literal

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers

H=3600
DAY=86400
D0=1793491200
NOW=$((D0 + 40 * DAY + 12 * H))

setup() {
  ck_setup
  export CK_NOW=$NOW
  OB=$BATS_TEST_TMPDIR/ob
  CLD=$HOME/.local/state/crewkit/crewline
  LOCKD=$HOME/.local/state/crewkit/locks
  AL=$OB/alpha.log
  BE=$OB/beta.log
  mkdir -p "$OB"
  : > "$AL"
  : > "$BE"
  user_setting "crewline.outboxes:alpha=$AL beta=$BE" "crewline.id_prefix: zz"
  NOW_UTC=$(utc "$NOW")
  DUE=2026-11-05T10:00Z
  T_TO=to=beta
  T_SC=scope=demo
  T_NE=needs=none
  T_DU=due=$DUE
  T_BY=by=alpha
  FULL=$(fl "$T_TO" "$T_SC" "$T_NE" "$T_DU" "$T_BY")
  S2=$(sl ack to=beta by=alpha)
  N1='free text here'
  HOSTILE='free $(touch x) `touch x` it'"'"'s ; done'
}

# A test that restricts a file or directory restores it, even when a line before the restore fails.
teardown() {
  lock_release
  chmod u+rwx "$(dirname "$CLD")" 2>/dev/null || true
  chmod u+rwx "$CLD" 2>/dev/null || true
  chmod -R u+rwX "$BATS_TEST_TMPDIR" 2>/dev/null || true
}

# ---- helpers (none of these write under $BATS_TEST_TMPDIR/bin) ------------------------------------

# cl CODE ARGS...: run `crewkit crewline ARGS...`, expect exit CODE; stdout in $output, stderr in $stderr.
cl() {
  local want=$1
  shift
  run "-$want" --separate-stderr ck crewline "$@"
}

# utc EPOCH: YYYY-MM-DDTHH:MMZ.  dstr N: the date (YYYY-MM-DD) of day N counted from D0.
utc() { jq -rn --argjson t "$1" '$t | strftime("%Y-%m-%dT%H:%MZ")'; }
dstr() { jq -rn --argjson t "$((D0 + $1 * DAY))" '$t | strftime("%Y-%m-%d")'; }

mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
fsize() { wc -c < "$1" | tr -d ' '; }

# rep CHAR N: CHAR repeated N times.
rep() {
  local s
  printf -v s '%*s' "$2" ''
  printf '%s' "${s// /$1}"
}

# fl TOKENS...: a head of the task kind, then the tokens, a bar and a body.
fl() { printf 'xx-1@1 task %s | body' "$*"; }
# sl KIND TOKENS...: a short-form candidate.
sl() { printf 'xx-2@1 %s | note' "$*"; }

# flv KEY=VALUE: the good full line with that key set (replaced in place, or added at the end).
flv() {
  local k=${1%%=*} x out=() found=0
  for x in "$T_TO" "$T_SC" "$T_NE" "$T_DU" "$T_BY"; do
    if [[ ${x%%=*} == "$k" ]]; then
      out+=("$1")
      found=1
    else
      out+=("$x")
    fi
  done
  ((found)) || out+=("$1")
  fl "${out[@]}"
}

# flo KEY: the good full line without that key.
flo() {
  local x out=()
  for x in "$T_TO" "$T_SC" "$T_NE" "$T_DU" "$T_BY"; do
    [[ ${x%%=*} == "$1" ]] || out+=("$x")
  done
  fl "${out[@]}"
}

# strict_is full|short LINE / not_strict REASON LINE: run check and compare the one stdout line.
strict_is() {
  cl 0 check "$2"
  if [ "$output" != "strict $1" ]; then
    printf 'line [%s] got [%s] want [strict %s]\n' "$2" "$output" "$1" >&2
    return 1
  fi
  [ -z "$stderr" ]
}
not_strict() {
  cl 65 check "$2"
  if [ "$output" != "not strict: $1" ]; then
    printf 'line [%s] got [%s] want [not strict: %s]\n' "$2" "$output" "$1" >&2
    return 1
  fi
  [ -z "$stderr" ]
}

# put FILE LINE...: append the lines, each with an LF.
put() {
  local f=$1
  shift
  printf '%s\n' "$@" >> "$f"
}

# rows NAME DAY STRICT OF [DAY STRICT OF]...: rows straight into share.tsv, in the order given.
rows() {
  local name=$1
  shift
  mkdir -p "$CLD"
  chmod 700 "$CLD"
  while (($#)); do
    printf '%s\t%s\t%s\t%s\n' "$name" "$(dstr "$1")" "$2" "$3" >> "$CLD/share.tsv"
    shift 3
  done
  chmod 600 "$CLD/share.tsv"
}

# rows_run NAME FROM TO: a fully strict row (100/100) for each day FROM..TO.
rows_run() {
  local d
  for ((d = $2; d <= $3; d++)); do rows "$1" "$d" 100 100; done
}

# rep_line NAME STATE K DAYS LASTDAY STRICT OF: the one report line expected.
rep_line() { printf '%s %s run=%s/%s last=%s:%s/%s' "$1" "$2" "$3" "$4" "$(dstr "$5")" "$6" "$7"; }

# ---- usage ---------------------------------------------------------------------------------------

@test "crewline with no subverb is 64" {
  cl 64
  [ -z "$output" ]
}

@test "an unknown subverb is 64" {
  cl 64 nope
  [ -z "$output" ]
}

@test "check with no argument is 64" {
  cl 64 check
  [ -z "$output" ]
}

@test "check with two arguments is 64" {
  cl 64 check "$FULL" extra
  [ -z "$output" ]
}

# ---- check: lines that pass ---------------------------------------------------------------------

@test "check prints strict full for a full line" {
  strict_is full "$FULL"
}

@test "check prints strict short for a short line with by" {
  strict_is short "$S2"
}

@test "check passes a full line that has no bar and no body" {
  strict_is full "xx-1@1 task $T_TO $T_SC $T_NE $T_DU $T_BY"
}

@test "check passes each short kind with by" {
  local k
  for k in ack intent done blocked nack; do
    strict_is short "$(sl "$k" to=beta by=alpha)"
  done
}

@test "check passes a short intent with a step of 1 to 3 digits" {
  strict_is short "$(sl intent to=beta step=3 by=alpha)"
  strict_is short "$(sl intent step=999 by=alpha)"
}

@test "check passes a short line with only by" {
  strict_is short "$(sl done by=alpha)"
}

@test "check passes every kind in the full form" {
  local k
  for k in task ask answer ruling info ack intent done blocked nack revoke status followup; do
    strict_is full "$(printf 'xx-1@1 %s to=beta scope=demo needs=none due=%s by=alpha' "$k" "$DUE")"
  done
}

@test "check passes a full line with every optional key" {
  strict_is full "$(fl "$T_TO" "$T_SC" "$T_NE" "$T_DU" "$T_BY" class=D eta=2026-11-06T10:00Z decide_by=2026-11-07T10:00Z default=demo.v2 re=ab-3@4 sup=zz:ob-12@3 dep=xx-1@1,ruling-20261104-12@2 model=opus via=gamma)"
}

@test "check passes the other value choices of the keys" {
  strict_is full "$(flv class=G)"
  strict_is full "$(flv needs=owner)"
  strict_is full "$(flv to=all:crew.A_1#2@x:y-z)"
  strict_is full "$(flv by=owner)"
  strict_is full "$(flv by=owner-script)"
  strict_is full "$(flv by=all:crew)"
  strict_is full "$(flv scope=A.b_c#d@e:f-g)"
}

@test "check judges a time by its shape only" {
  strict_is full "$(flv due=2026-99-99T99:99Z)"
}

@test "check accepts every id form and the revision range" {
  local id
  for id in ab-12 abcdefgh-123456 ruling-20261104-1 ruling-20261104-1234 ob-1 ob-12345 th-12345 zz:ob-12 zz:th-5; do
    strict_is short "$(printf '%s@7 ack by=alpha' "$id")"
  done
  strict_is short 'xx-1@0 ack by=alpha'
  strict_is short 'xx-1@9999 ack by=alpha'
}

@test "check accepts values at their length limits" {
  strict_is full "$(flv "to=$(rep a 40)")"
  strict_is full "$(flv "scope=$(rep s 80)")"
  strict_is full "$(flv "to=all:$(rep s 80)")"
}

@test "check accepts a dep list of 20 entries" {
  local d i
  d=xx-1@1
  for i in {2..20}; do d+=,xx-$i@1; done
  strict_is full "$(flv "dep=$d")"
}

@test "check accepts a line of exactly 2000 bytes" {
  local line
  line=$FULL$(rep x $((2000 - ${#FULL})))
  [ "${#line}" -eq 2000 ]
  strict_is full "$line"
}

@test "check accepts valid UTF-8 after the bar" {
  strict_is full "$FULL caf"$'\xc3\xa9'
  strict_is full "$FULL "$'\xf0\x9f\x98\x80'
}

@test "check ignores check= and a second bar in the body" {
  strict_is full "$FULL check=whatever | more"
}

@test "check ends the head of a short line at check= and drops the rest" {
  strict_is short "xx-2@1 done to=beta by=alpha check=whatever | note"
  strict_is short "xx-2@1 done by=alpha check=a=b=c"
}

# ---- check: not an envelope line ----------------------------------------------------------------

@test "check says not an envelope line for free text, an empty line and one token" {
  not_strict "not an envelope line" "hello there, this is text"
  not_strict "not an envelope line" ""
  not_strict "not an envelope line" "xx-1@1"
  not_strict "not an envelope line" "xx-1@1 | body"
}

@test "check says not an envelope line for a second token that is not a kind" {
  not_strict "not an envelope line" "xx-1@1 hello to=beta by=alpha"
  not_strict "not an envelope line" "xx-1@1 Task $T_TO $T_SC $T_NE $T_DU $T_BY"
}

@test "check says not an envelope line for an id that is not one of the forms" {
  local id
  for id in xx-1 xx@1 @1 XX-1@1 abcdefghi-1@1 xx-1234567@1 xx-@1 ruling-2026110-1@1 ruling-20261104-12345@1 ob-123456@1 th-123456@1 zz:xx-1@1 zz:ob-@1 xx-1@12345 xx-1@ xx-1@a 'xx-1@-1'; do
    not_strict "not an envelope line" "$id ack by=alpha"
  done
}

@test "check says not an envelope line for an empty token from a double space" {
  not_strict "not an envelope line" "xx-2@1 ack  to=beta by=alpha | note"
  not_strict "not an envelope line" "xx-2@1  ack to=beta by=alpha"
}

@test "check says not an envelope line for a leading space or a trailing space in the head" {
  not_strict "not an envelope line" " $S2"
  not_strict "not an envelope line" "xx-2@1 ack to=beta by=alpha  | note"
}

@test "check says not an envelope line for a line of 2001 bytes" {
  local line
  line=$FULL$(rep x $((2001 - ${#FULL})))
  [ "${#line}" -eq 2001 ]
  not_strict "not an envelope line" "$line"
}

@test "check says not an envelope line for a CR" {
  not_strict "not an envelope line" "$FULL"$'\r'
  not_strict "not an envelope line" "$FULL x"$'\r'"y"
}

@test "check says not an envelope line for a tab" {
  not_strict "not an envelope line" "$FULL"$'\t'x
  not_strict "not an envelope line" "xx-2@1 ack to=beta"$'\t'"by=alpha"
}

@test "check says not an envelope line for other control characters" {
  not_strict "not an envelope line" "$FULL"$'\x01'
  not_strict "not an envelope line" "$FULL"$'\x1b[0m'
}

@test "check says not an envelope line for a line feed inside the argument" {
  not_strict "not an envelope line" "$FULL"$'\n'"second"
}

@test "check says not an envelope line for invalid UTF-8" {
  not_strict "not an envelope line" "$FULL"$'\xff'
  not_strict "not an envelope line" "$FULL"$'\xc0\xaf'
  not_strict "not an envelope line" "$FULL"$'\x80'
  not_strict "not an envelope line" "$FULL"$'\xe2\x82'
}

@test "check says not an envelope line for a control byte inside valid multi-byte UTF-8" {
  not_strict "not an envelope line" "$FULL caf"$'\xc3\xa9\x01'
  not_strict "not an envelope line" "$FULL caf"$'\xc3\xa9\x7f'
  not_strict "not an envelope line" "$FULL "$'\xf0\x9f\x98\x80\x1b'
}

# ---- check: inverted form, bad check, bad key ---------------------------------------------------

@test "check says inverted form when the first token is a kind word" {
  local k
  for k in task ask answer ruling info ack intent done blocked nack revoke status followup; do
    not_strict "inverted form" "$k xx-1@1 to=beta by=alpha | note"
  done
}

@test "check says inverted form even with a full set of fields" {
  not_strict "inverted form" "ack xx-1@1 $T_TO $T_SC $T_NE $T_DU $T_BY"
}

@test "check says bad check for check= before the bar in a full line" {
  not_strict "bad check" "$(fl "$T_TO" "$T_SC" "$T_NE" "$T_DU" "$T_BY" check=x)"
  not_strict "bad check" "$(fl "$T_TO" "$T_SC" "$T_NE" "$T_DU" check=x "$T_BY")"
  not_strict "bad check" "xx-1@1 task $T_TO $T_SC $T_NE $T_DU $T_BY check=x"
}

@test "check says bad check for check= in a short kind that is in the full form" {
  not_strict "bad check" "xx-1@1 ack $T_TO $T_SC $T_NE $T_DU $T_BY check=1"
}

@test "check says bad check ahead of a bad key" {
  not_strict "bad check" "$(fl "$T_TO" "$T_SC" "$T_NE" "$T_DU" "$T_BY" foo=1 check=x)"
}

@test "check says bad key for a token that is not key=value" {
  not_strict "bad key" "$(fl "$T_TO" "$T_SC" "$T_NE" "$T_DU" "$T_BY" bare)"
  not_strict "bad key" "$(sl nack to=beta bare by=alpha)"
}

@test "check says bad key for an unknown key" {
  not_strict "bad key" "$(fl "$T_TO" "$T_SC" "$T_NE" "$T_DU" "$T_BY" foo=1)"
  not_strict "bad key" "$(sl ack to=beta by=alpha foo=1)"
}

@test "check says bad key for a repeated key" {
  not_strict "bad key" "$(fl "$T_TO" "$T_TO" "$T_SC" "$T_NE" "$T_DU" "$T_BY")"
  not_strict "bad key" "$(fl "$T_TO" "$T_SC" "$T_NE" "$T_DU" "$T_BY" by=beta)"
  not_strict "bad key" "$(fl "$T_TO" "$T_SC" "$T_NE" "$T_DU" "$T_BY" class=D class=G)"
  not_strict "bad key" "$(sl ack to=beta to=beta by=alpha)"
  not_strict "bad key" "$(sl ack by=alpha by=alpha)"
}

@test "check says bad key for a key a short line does not allow" {
  not_strict "bad key" "$(sl ack step=1 by=alpha)"
  not_strict "bad key" "$(sl done to=beta by=alpha re=xx-1@1)"
  not_strict "bad key" "$(sl ack to=beta by=alpha via=gamma)"
  not_strict "bad key" "$(sl ack to=beta by=alpha class=D)"
}

@test "check says bad key ahead of a bad value" {
  not_strict "bad key" "xx-1@1 task to=Alpha $T_SC $T_NE $T_DU $T_BY foo=1"
}

@test "check says bad key for a known key written without an = and a value" {
  not_strict "bad key" "$(fl to "$T_SC" "$T_NE" "$T_DU" "$T_BY")"
  not_strict "bad key" "$(sl ack to by=alpha)"
}

# ---- check: bad <key> ---------------------------------------------------------------------------

@test "check says bad to, scope, needs, due and by for a bad value of that key" {
  not_strict "bad to" "$(flv to=Alpha)"
  not_strict "bad scope" "$(flv scope=a/b)"
  not_strict "bad needs" "$(flv needs=beta)"
  not_strict "bad due" "$(flv due=2026-11-05)"
  not_strict "bad by" "$(flv by=Owner)"
}

@test "check says bad class, eta, decide_by, default and via for a bad value of that key" {
  not_strict "bad class" "$(flv class=X)"
  not_strict "bad class" "$(flv class=d)"
  not_strict "bad eta" "$(flv eta=tomorrow)"
  not_strict "bad decide_by" "$(flv decide_by=2026-11-05T10:00)"
  not_strict "bad default" "$(flv default=a/b)"
  not_strict "bad via" "$(flv via=Alpha)"
}

@test "check says bad re, sup, dep and model for a bad value of that key" {
  not_strict "bad re" "$(flv re=xx-1)"
  not_strict "bad sup" "$(flv sup=xx-1@)"
  not_strict "bad dep" "$(flv dep=xx-1@1,)"
  not_strict "bad dep" "$(flv dep=xx-1@1,,yy-2@2)"
  not_strict "bad model" "$(flv model=sonnet)"
  not_strict "bad model" "$(flv model=Opus)"
}

@test "check says bad re for a zz: prefix on an id that does not take one" {
  strict_is full "$(flv re=zz:th-7@2)"
  not_strict "bad re" "$(flv re=zz:xx-1@1)"
}

@test "without crewline.id_prefix no prefix is taken; another prefix than the set one is refused" {
  strict_is short "zz:ob-12@7 ack by=alpha"
  not_strict "not an envelope line" "yy:ob-12@7 ack by=alpha"
  user_setting "crewline.id_prefix:"
  not_strict "not an envelope line" "zz:ob-12@7 ack by=alpha"
  not_strict "not an envelope line" ":ob-12@7 ack by=alpha"
  not_strict "bad re" "$(flv re=zz:th-7@2)"
  strict_is short "ob-12@7 ack by=alpha"
}

@test "a bad crewline.id_prefix is 78 and is not printed" {
  local v
  for v in Zz z9 abcdefghi 'z*' z:; do
    user_setting "crewline.outboxes:alpha=$AL beta=$BE" "crewline.id_prefix: $v"
    cl 78 check "ob-12@7 ack by=alpha"
    [ -z "$output" ]
    [[ $stderr == *crewline.id_prefix* ]]
    [[ $stderr != *"$v"* ]]
  done
}

@test "check says bad to for an empty value" {
  not_strict "bad to" "$(flv to=)"
}

@test "check says bad to for values over the limit and forms that are not allowed" {
  not_strict "bad to" "$(flv "to=$(rep a 41)")"
  not_strict "bad to" "$(flv to=all:)"
  not_strict "bad to" "$(flv "to=all:$(rep s 81)")"
  not_strict "bad to" "$(flv to=a_b)"
  not_strict "bad to" "$(flv to=1abc)"
  not_strict "bad scope" "$(flv "scope=$(rep s 81)")"
}

@test "check says bad dep for a list of 21 entries" {
  local d i
  d=xx-1@1
  for i in {2..21}; do d+=,xx-$i@1; done
  not_strict "bad dep" "$(flv "dep=$d")"
}

@test "check says bad to, step and by on a short line" {
  not_strict "bad to" "$(sl ack to=BAD by=alpha)"
  not_strict "bad step" "$(sl intent step=1000 by=alpha)"
  not_strict "bad step" "$(sl intent step=a by=alpha)"
  not_strict "bad step" "$(sl intent step= by=alpha)"
  not_strict "bad by" "$(sl ack to=beta by=BAD)"
}

@test "check says bad value ahead of missing fields" {
  not_strict "bad to" "xx-1@1 task to=Alpha $T_SC $T_NE $T_BY | body"
}

@test "check says bad dep for an entry that is not a ref or takes a zz: prefix" {
  not_strict "bad dep" "$(flv dep=notaref)"
  not_strict "bad dep" "$(flv dep=xx-1)"
  not_strict "bad dep" "$(flv dep=xx-1@1,zz)"
  not_strict "bad dep" "$(flv dep=zz:ob-1@1)"
  not_strict "bad dep" "$(flv dep=xx-1@1,zz:th-2@1)"
}

# ---- check: missing fields ----------------------------------------------------------------------

@test "check says missing to when only to is absent" {
  not_strict "missing to" "$(flo to)"
}

@test "check says missing scope when only scope is absent" {
  not_strict "missing scope" "$(flo scope)"
}

@test "check says missing needs when only needs is absent" {
  not_strict "missing needs" "$(flo needs)"
}

@test "check says missing due when only due is absent" {
  not_strict "missing due" "$(flo due)"
}

@test "check says missing by when only by is absent from a full line" {
  not_strict "missing by" "$(flo by)"
}

@test "check lists the missing fields in the fixed order" {
  not_strict "missing to scope needs due by" "xx-1@1 task | body"
  not_strict "missing to scope needs due" "xx-1@1 task $T_BY"
  not_strict "missing to due" "xx-1@1 task $T_SC $T_NE $T_BY"
  not_strict "missing scope by" "xx-1@1 task $T_TO $T_NE $T_DU"
  not_strict "missing scope needs due" "xx-1@1 task $T_TO $T_BY"
}

@test "check says missing by for a short line without by" {
  not_strict "missing by" "$(sl ack to=beta)"
  not_strict "missing by" "$(sl done)"
  not_strict "missing by" "$(sl blocked to=beta)"
  not_strict "missing by" "$(sl intent step=2)"
  not_strict "missing by" "$(sl nack to=beta)"
}

@test "check says missing by when check= ends a short head before by" {
  not_strict "missing by" "xx-2@1 done to=beta check=zzz by=alpha"
}

@test "check judges a short kind with scope=, needs= or due= as the full form" {
  not_strict "missing needs due" "xx-2@1 done scope=demo to=beta by=alpha"
  not_strict "missing scope due" "xx-2@1 ack needs=none to=beta by=alpha"
  not_strict "missing scope needs" "xx-2@1 ack due=$DUE to=beta by=alpha"
}

@test "check judges a kind outside the short list as the full form even with only to and by" {
  not_strict "missing scope needs due" "xx-1@1 task to=beta by=alpha"
  not_strict "missing scope needs due" "xx-1@1 info to=beta by=alpha"
}

# ---- append -------------------------------------------------------------------------------------

@test "append of a strict line to an unswitched outbox prints appended and writes the line" {
  cl 0 append alpha "$FULL"
  [ "$output" = "appended alpha xx-1@1" ]
  [ -z "$stderr" ]
  cmp "$AL" <(printf '%s\n' "$FULL")
  # released: the lock file stays, and nobody holds it
  flock -n "$LOCKD/crewline.flock" true
}

@test "append writes each line after the one before it" {
  cl 0 append alpha "$FULL"
  cl 0 append alpha "$S2"
  cmp "$AL" <(printf '%s\n%s\n' "$FULL" "$S2")
}

@test "append leaves the other outbox alone" {
  cl 0 append alpha "$FULL"
  [ ! -s "$BE" ]
}

@test "append of a non-strict line to an unswitched outbox warns on stderr and writes it" {
  cl 0 append alpha "$N1"
  [ "$output" = "appended alpha -" ]
  [ "$stderr" = "crewline: warning: not strict: not an envelope line" ]
  cmp "$AL" <(printf '%s\n' "$N1")
}

@test "append warns with the reason of the line" {
  cl 0 append alpha "$(sl ack to=beta)"
  [ "$output" = "appended alpha xx-2@1" ]
  [ "$stderr" = "crewline: warning: not strict: missing by" ]
  cl 0 append alpha "ack xx-1@1 by=alpha"
  [ "$output" = "appended alpha -" ]
  [ "$stderr" = "crewline: warning: not strict: inverted form" ]
}

@test "append writes an LF first when the file does not end in one" {
  printf 'first line' > "$AL"
  cl 0 append alpha "$FULL"
  cmp "$AL" <(printf 'first line\n%s\n' "$FULL")
}

@test "append writes no extra LF when the file ends in one" {
  put "$AL" "$N1"
  cl 0 append alpha "$FULL"
  cmp "$AL" <(printf '%s\n%s\n' "$N1" "$FULL")
}

@test "append refuses an empty line or a line with LF or CR, before and after the switch" {
  local state bad
  put "$AL" "$N1"
  for state in before after; do
    if [ "$state" = after ]; then ck crewline switch alpha --yes > /dev/null; fi
    cp "$AL" "$BATS_TEST_TMPDIR/saved"
    for bad in '' $'\n' "$FULL"$'\n' "$FULL"$'\nsecond' "$FULL"$'\r' $'\r'; do
      cl 65 append alpha "$bad"
      [ -z "$output" ]
      [ -n "$stderr" ]
      cmp "$AL" "$BATS_TEST_TMPDIR/saved"
    done
  done
}

@test "append needs exactly a name and a line" {
  cl 64 append
  cl 64 append alpha
  cl 64 append alpha "$FULL" extra
  [ ! -s "$AL" ]
}

@test "append to a switched outbox takes a strict line" {
  put "$AL" "$N1"
  ck crewline switch alpha --yes > /dev/null
  cl 0 append alpha "$FULL"
  [ "$output" = "appended alpha xx-1@1" ]
  [ -z "$stderr" ]
  cmp "$AL" <(printf '%s\n%s\n' "$N1" "$FULL")
}

@test "append to a switched outbox refuses a non-strict line with 65 and leaves the file byte for byte" {
  put "$AL" "$FULL"
  ck crewline switch alpha --yes > /dev/null
  cp "$AL" "$BATS_TEST_TMPDIR/saved"
  cl 65 append alpha "$N1"
  [ -z "$output" ]
  [ "$stderr" = "crewline: refused: not strict: not an envelope line" ]
  cmp "$AL" "$BATS_TEST_TMPDIR/saved"
}

@test "append to a switched outbox names the reason it refused" {
  ck crewline switch alpha --yes > /dev/null
  cl 65 append alpha "$(sl ack to=beta)"
  [ "$stderr" = "crewline: refused: not strict: missing by" ]
  cl 65 append alpha "$(flv foo=1)"
  [ "$stderr" = "crewline: refused: not strict: bad key" ]
  [ ! -s "$AL" ]
}

@test "append to a switched outbox with no trailing LF still repairs it for a strict line" {
  put "$AL" "$N1"
  ck crewline switch alpha --yes > /dev/null
  printf 'partial' >> "$AL"
  cl 0 append alpha "$FULL"
  cmp "$AL" <(printf '%s\npartial\n%s\n' "$N1" "$FULL")
}

@test "a switch on one outbox does not hold the other to strict" {
  ck crewline switch alpha --yes > /dev/null
  cl 0 append beta "$N1"
  [ "$output" = "appended beta -" ]
  [ "$stderr" = "crewline: warning: not strict: not an envelope line" ]
}

@test "append waits for the crewline lock and gives up with 75 without writing" {
  lock_holder crewline "$BATS_TEST_TMPDIR/held"
  export CREWKIT_LOCK_WAIT_SECONDS=1
  cl 75 append alpha "$FULL"
  lock_release
  [ ! -s "$AL" ]
}

@test "append refuses a name that is not in name form with 64" {
  local n
  for n in Alpha 1alpha -alpha 'a b' '../x' 'a/b' 'a;b' '$(touch x)' "$(rep a 41)" ''; do
    cl 64 append "$n" "$FULL"
    [ -z "$output" ]
  done
  [ ! -e "$HOME/x" ]
}

@test "append refuses a name that is not configured with 65 and says so" {
  cl 65 append gamma "$FULL"
  [ -z "$output" ]
  [[ $stderr == *"no outbox named gamma in crewline.outboxes"* ]]
}

@test "append of a strict full line prints its id" {
  cl 0 append alpha "$FULL"
  [ "$output" = "appended alpha xx-1@1" ]
}

@test "append of a strict short line prints its id" {
  cl 0 append alpha "$S2"
  [ "$output" = "appended alpha xx-2@1" ]
  [ -z "$stderr" ]
}

@test "append of a zz: short line prints the id as written" {
  cl 0 append alpha "zz:ob-12@1 ack to=beta by=alpha | note"
  [ "$output" = "appended alpha zz:ob-12@1" ]
  [ -z "$stderr" ]
}

@test "append of a warned non-envelope line before the switch prints a dash for the id" {
  cl 0 append alpha "$N1"
  [ "$output" = "appended alpha -" ]
  [ -n "$stderr" ]
}

@test "append of a warned inverted-form line prints a dash for the id" {
  cl 0 append alpha "ack xx-1@1 by=alpha"
  [ "$output" = "appended alpha -" ]
  [ "$stderr" = "crewline: warning: not strict: inverted form" ]
}

@test "append of a warned line with a valid id but not strict prints that id" {
  cl 0 append alpha "$(flo by)"
  [ "$output" = "appended alpha xx-1@1" ]
  [ "$stderr" = "crewline: warning: not strict: missing by" ]
}

@test "append of a line with a hostile first token prints a dash and never its text" {
  cl 0 append alpha '$(touch x)@1 task to=beta | body'
  [ "$output" = "appended alpha -" ]
  [[ $output != *touch* ]]
  cl 0 append alpha '`touch x`@1 ack to=beta by=alpha'
  [ "$output" = "appended alpha -" ]
  [ ! -e "$HOME/x" ]
  [ ! -e x ]
}

@test "append leaves stdout empty and exits non-zero on every refusal path" {
  # a switched non-strict line
  ck crewline switch alpha --yes > /dev/null
  cl 65 append alpha "$N1"
  [ -z "$output" ]
  # an empty line, a line holding LF, a line holding CR
  cl 65 append alpha ''
  [ -z "$output" ]
  cl 65 append alpha "$FULL"$'\n'
  [ -z "$output" ]
  cl 65 append alpha "$FULL"$'\r'
  [ -z "$output" ]
  # a bad name and an unknown name
  cl 64 append 'Bad Name' "$FULL"
  [ -z "$output" ]
  cl 65 append gamma "$FULL"
  [ -z "$output" ]
  # a symlinked outbox
  ln -s "$AL" "$OB/link.log"
  user_setting "crewline.outboxes:alpha=$AL beta=$BE gamma=$OB/link.log"
  cl 65 append gamma "$FULL"
  [ -z "$output" ]
  [ ! -s "$AL" ]
}

# ---- NAME rules for every verb ------------------------------------------------------------------

@test "a symlink or a directory as the outbox is 65 for every subverb and nothing is written" {
  ln -s "$AL" "$OB/link.log"
  mkdir -p "$OB/dir.log"
  local n
  for n in link dir; do
    user_setting "crewline.outboxes:alpha=$AL beta=$BE gamma=$OB/$n.log"
    cl 65 append gamma "$FULL"
    cl 65 scan gamma
    cl 65 switch gamma --yes
    cl 65 share gamma
    cl 65 share gamma --record
  done
  [ ! -s "$AL" ]
  [ ! -e "$CLD/strict-from.tsv" ]
  [ ! -e "$CLD/share.tsv" ]
  [ ! -e "$CLD/cursor.tsv" ]
}

@test "a dangling symlink as the outbox is 65" {
  ln -s "$OB/nowhere" "$OB/dangling.log"
  user_setting "crewline.outboxes:alpha=$AL gamma=$OB/dangling.log"
  cl 65 append gamma "$FULL"
  cl 65 scan gamma
  [ ! -e "$OB/nowhere" ]
}

@test "scan, switch and share refuse a name that is not in name form with 64 and one that is not configured with 65" {
  cl 64 scan Alpha
  cl 64 switch 'a b' --yes
  cl 64 share '../x'
  cl 65 scan gamma
  [[ $stderr == *"no outbox named gamma in crewline.outboxes"* ]]
  cl 65 switch gamma --yes
  cl 65 share gamma
}

# ---- switch -------------------------------------------------------------------------------------

@test "switch without --yes says what it would do and records nothing" {
  put "$AL" "$FULL" "$N1"
  cl 0 switch alpha
  [ "$output" = "would switch alpha at offset $(fsize "$AL"); run again with --yes" ]
  [ -z "$stderr" ]
  [ ! -e "$CLD/strict-from.tsv" ]
}

@test "switch on an empty file is at offset 0" {
  cl 0 switch alpha
  [ "$output" = "would switch alpha at offset 0; run again with --yes" ]
  cl 0 switch alpha --yes
  [ "$output" = "switched alpha at $NOW_UTC offset 0" ]
  cmp "$CLD/strict-from.tsv" <(printf 'alpha\t0\t%s\t%s\n' "$NOW_UTC" "$AL")
}

@test "switch --yes records the file size and the current time and prints them" {
  put "$AL" "$FULL" "$N1"
  local n
  n=$(fsize "$AL")
  cl 0 switch alpha --yes
  [ "$output" = "switched alpha at $NOW_UTC offset $n" ]
  [ -z "$stderr" ]
  cmp "$CLD/strict-from.tsv" <(printf 'alpha\t%s\t%s\t%s\n' "$n" "$NOW_UTC" "$AL")
}

@test "the strict-from record is mode 600 in a directory of mode 700" {
  put "$AL" "$FULL"
  cl 0 switch alpha --yes
  [ "$(mode "$CLD/strict-from.tsv")" = 600 ]
  [ "$(mode "$CLD")" = 700 ]
}

@test "switch takes the flags in either order" {
  put "$AL" "$FULL"
  cl 0 switch --yes alpha
  [ "$output" = "switched alpha at $NOW_UTC offset $(fsize "$AL")" ]
}

@test "switch of a non-empty file that does not end in LF is 65 and records nothing" {
  printf '%s\npartial' "$FULL" > "$AL"
  cl 65 switch alpha
  [ -z "$output" ]
  cl 65 switch alpha --yes
  [ -z "$output" ]
  [ -n "$stderr" ]
  [ ! -e "$CLD/strict-from.tsv" ]
}

@test "switch --offset and --at record that offset and time" {
  local o2
  put "$AL" "$FULL" "$N1" "$S2"
  o2=$((${#FULL} + 1))
  cl 0 switch alpha --offset "$o2" --at 2026-10-01T00:00Z --yes
  [ "$output" = "switched alpha at 2026-10-01T00:00Z offset $o2" ]
  cmp "$CLD/strict-from.tsv" <(printf 'alpha\t%s\t2026-10-01T00:00Z\t%s\n' "$o2" "$AL")
}

@test "switch --offset without --yes names that offset and records nothing" {
  local o2
  put "$AL" "$FULL" "$N1"
  o2=$((${#FULL} + 1))
  cl 0 switch alpha --offset "$o2" --at 2026-10-01T00:00Z
  [ "$output" = "would switch alpha at offset $o2; run again with --yes" ]
  [ ! -e "$CLD/strict-from.tsv" ]
}

@test "switch --offset takes 0, and the file size when the file ends in LF" {
  put "$AL" "$FULL" "$N1"
  cl 0 switch alpha --offset 0 --at 2026-10-01T00:00Z
  [ "$output" = "would switch alpha at offset 0; run again with --yes" ]
  cl 0 switch alpha --offset "$(fsize "$AL")" --at 2026-10-01T00:00Z
  [ "$output" = "would switch alpha at offset $(fsize "$AL"); run again with --yes" ]
}

@test "switch --offset 0 is allowed when the file does not end in LF" {
  printf 'partial' > "$AL"
  cl 0 switch alpha --offset 0 --at 2026-10-01T00:00Z --yes
  [ "$output" = "switched alpha at 2026-10-01T00:00Z offset 0" ]
}

@test "switch --offset at the file size is 65 when the file does not end in LF" {
  printf '%s\npartial' "$FULL" > "$AL"
  cl 65 switch alpha --offset "$(fsize "$AL")" --at 2026-10-01T00:00Z --yes
  [ ! -e "$CLD/strict-from.tsv" ]
}

@test "switch --offset that is not a plain number is 65 and records nothing" {
  local v
  put "$AL" "$FULL" "$N1"
  for v in abc -1 1.5 007 00 +3 '1 2' 0x10 ''; do
    cl 65 switch alpha --offset "$v" --at 2026-10-01T00:00Z --yes
    [ -z "$output" ]
    [ -n "$stderr" ]
  done
  [ ! -e "$CLD/strict-from.tsv" ]
}

@test "switch --offset past the file size is 65 and records nothing" {
  put "$AL" "$FULL" "$N1"
  cl 65 switch alpha --offset "$(($(fsize "$AL") + 1))" --at 2026-10-01T00:00Z --yes
  [ -z "$output" ]
  cl 65 switch alpha --offset 99999999999 --at 2026-10-01T00:00Z --yes
  [ ! -e "$CLD/strict-from.tsv" ]
}

@test "switch --offset that is not at a line start is 65 and records nothing" {
  put "$AL" "$FULL" "$N1"
  cl 65 switch alpha --offset 1 --at 2026-10-01T00:00Z --yes
  [ -z "$output" ]
  cl 65 switch alpha --offset "${#FULL}" --at 2026-10-01T00:00Z --yes
  cl 65 switch alpha --offset "$((${#FULL} + 2))" --at 2026-10-01T00:00Z --yes
  [ ! -e "$CLD/strict-from.tsv" ]
}

@test "switch --at that is not a protocol time is 65 and records nothing" {
  local v
  put "$AL" "$FULL"
  for v in 2026-10-01 2026-10-01T00:00:00Z 2026-10-01T00:00 '2026-10-01 00:00Z' yesterday 26-10-01T00:00Z ''; do
    cl 65 switch alpha --offset 0 --at "$v" --yes
    [ -z "$output" ]
  done
  [ ! -e "$CLD/strict-from.tsv" ]
}

@test "switch --offset without --at is 64" {
  put "$AL" "$FULL"
  cl 64 switch alpha --offset 0
  cl 64 switch alpha --offset 0 --yes
  [ ! -e "$CLD/strict-from.tsv" ]
}

@test "switch --at without --offset is 64" {
  put "$AL" "$FULL"
  cl 64 switch alpha --at 2026-10-01T00:00Z
  cl 64 switch alpha --at 2026-10-01T00:00Z --yes
  [ ! -e "$CLD/strict-from.tsv" ]
}

@test "switch with no name, an extra argument, an unknown flag or a flag with no value is 64" {
  cl 64 switch
  cl 64 switch --yes
  cl 64 switch alpha beta
  cl 64 switch alpha --nope
  cl 64 switch alpha --offset
  cl 64 switch alpha --offset 0 --at
  [ ! -e "$CLD/strict-from.tsv" ]
}

@test "an already switched outbox prints the recorded values without --yes and changes nothing" {
  put "$AL" "$FULL"
  local n
  n=$(fsize "$AL")
  cl 0 switch alpha --yes
  cp "$CLD/strict-from.tsv" "$BATS_TEST_TMPDIR/saved"
  put "$AL" "$N1"
  export CK_NOW=$((NOW + 5 * DAY))
  cl 0 switch alpha
  [ "$output" = "already switched alpha at $NOW_UTC offset $n" ]
  [ -z "$stderr" ]
  cmp "$CLD/strict-from.tsv" "$BATS_TEST_TMPDIR/saved"
}

@test "an already switched outbox prints the recorded values with --yes and changes nothing" {
  put "$AL" "$FULL"
  local n
  n=$(fsize "$AL")
  cl 0 switch alpha --yes
  cp "$CLD/strict-from.tsv" "$BATS_TEST_TMPDIR/saved"
  put "$AL" "$N1"
  export CK_NOW=$((NOW + 5 * DAY))
  cl 0 switch alpha --yes
  [ "$output" = "already switched alpha at $NOW_UTC offset $n" ]
  cmp "$CLD/strict-from.tsv" "$BATS_TEST_TMPDIR/saved"
}

@test "a second switch never moves the offset back or forward, whatever --offset it is given" {
  local n
  put "$AL" "$FULL" "$N1" "$S2"
  n=$(fsize "$AL")
  cl 0 switch alpha --yes
  cp "$CLD/strict-from.tsv" "$BATS_TEST_TMPDIR/saved"
  cl 0 switch alpha --offset 0 --at 2026-01-01T00:00Z --yes
  [ "$output" = "already switched alpha at $NOW_UTC offset $n" ]
  cl 0 switch alpha --offset 0 --at 2026-01-01T00:00Z
  [ "$output" = "already switched alpha at $NOW_UTC offset $n" ]
  cl 0 switch alpha --offset "$((${#FULL} + 1))" --at 2026-01-01T00:00Z --yes
  [ "$output" = "already switched alpha at $NOW_UTC offset $n" ]
  cl 0 switch alpha --offset 99999 --at 2026-01-01T00:00Z --yes
  [ "$output" = "already switched alpha at $NOW_UTC offset $n" ]
  cmp "$CLD/strict-from.tsv" "$BATS_TEST_TMPDIR/saved"
}

@test "a switch recorded with --offset and --at is the one reported later" {
  put "$AL" "$FULL" "$N1"
  cl 0 switch alpha --offset 0 --at 2026-10-01T00:00Z --yes
  cl 0 switch alpha --yes
  [ "$output" = "already switched alpha at 2026-10-01T00:00Z offset 0" ]
}

@test "each outbox has its own switch record" {
  put "$AL" "$FULL"
  put "$BE" "$FULL" "$N1"
  cl 0 switch alpha --yes
  cl 0 switch beta --yes
  [ "$output" = "switched beta at $NOW_UTC offset $(fsize "$BE")" ]
  cmp "$CLD/strict-from.tsv" <(printf 'alpha\t%s\t%s\t%s\nbeta\t%s\t%s\t%s\n' "$(fsize "$AL")" "$NOW_UTC" "$AL" "$(fsize "$BE")" "$NOW_UTC" "$BE")
  cl 0 switch alpha --yes
  [ "$output" = "already switched alpha at $NOW_UTC offset $(fsize "$AL")" ]
}

# ---- scan ---------------------------------------------------------------------------------------

@test "scan of an outbox that was never switched calls every non-strict line tolerated" {
  local o2 o3 o4
  put "$AL" "$FULL" "$N1" "$S2" "$(sl ack to=beta)"
  o2=$((${#FULL} + 1))
  o3=$((o2 + ${#N1} + 1))
  o4=$((o3 + ${#S2} + 1))
  cl 0 scan alpha
  [ "$output" = "$(printf '0 strict\n%s tolerated\n%s strict\n%s tolerated' "$o2" "$o3" "$o4")" ]
  [ -z "$stderr" ]
}

@test "scan of an empty file prints nothing" {
  cl 0 scan alpha
  [ -z "$output" ]
  [ -z "$stderr" ]
}

@test "scan and share --record of an empty file never ask head for 0 bytes, which BSD's head refuses" {
  local real
  real=$(command -v head)
  printf '#!/bin/sh\nif [ "$1" = -c ] && [ "$2" = 0 ]; then echo "head: illegal byte count -- 0" >&2; exit 1; fi\nexec "%s" "$@"\n' \
    "$real" > "$BATS_TEST_TMPDIR/bin/head"
  chmod +x "$BATS_TEST_TMPDIR/bin/head"
  run -1 head -c 0 "$AL"
  cl 0 scan alpha
  [ -z "$output" ]
  [ -z "$stderr" ]
  cl 0 share alpha --record
  [ -z "$stderr" ]
}

@test "scan calls a non-strict line that starts before strict_from tolerated and one at strict_from malformed" {
  local o2 o3 o4 o5 o6
  put "$AL" "$FULL" "$N1" x y "$S2" zz
  o2=$((${#FULL} + 1))
  o3=$((o2 + ${#N1} + 1))
  o4=$((o3 + 2))
  o5=$((o4 + 2))
  o6=$((o5 + ${#S2} + 1))
  cl 0 switch alpha --offset "$o4" --at 2026-10-01T00:00Z --yes
  cl 0 scan alpha
  [ "$output" = "$(printf '0 strict\n%s tolerated\n%s tolerated\n%s malformed\n%s strict\n%s malformed' "$o2" "$o3" "$o4" "$o5" "$o6")" ]
}

@test "scan after a switch at offset 0 calls every non-strict line malformed" {
  local o2
  put "$AL" "$N1" "$FULL"
  o2=$((${#N1} + 1))
  cl 0 switch alpha --offset 0 --at 2026-10-01T00:00Z --yes
  cl 0 scan alpha
  [ "$output" = "$(printf '0 malformed\n%s strict' "$o2")" ]
}

@test "scan reports a strict line before strict_from as strict" {
  put "$AL" "$FULL" "$S2"
  ck crewline switch alpha --yes > /dev/null
  put "$AL" "$N1"
  cl 0 scan alpha
  [ "$output" = "$(printf '0 strict\n%s strict\n%s malformed' "$((${#FULL} + 1))" "$((${#FULL} + ${#S2} + 2))")" ]
}

@test "scan reports a line over 2000 bytes before strict_from as tolerated" {
  local long
  long=$FULL$(rep x $((2001 - ${#FULL})))
  put "$AL" "$long"
  cl 0 scan alpha
  [ "$output" = "0 tolerated" ]
}

@test "scan skips blank lines but counts their bytes" {
  printf '%s\n\n%s\n' "$FULL" "$N1" > "$AL"
  cl 0 scan alpha
  [ "$output" = "$(printf '0 strict\n%s tolerated' "$((${#FULL} + 2))")" ]
}

@test "scan does not report a last line that has no LF" {
  printf '%s\n%s' "$FULL" "$N1" > "$AL"
  cl 0 scan alpha
  [ "$output" = "0 strict" ]
}

@test "scan --from starts at that offset" {
  local o2 o3
  put "$AL" "$FULL" "$N1" "$S2"
  o2=$((${#FULL} + 1))
  o3=$((o2 + ${#N1} + 1))
  cl 0 scan alpha --from "$o2"
  [ "$output" = "$(printf '%s tolerated\n%s strict' "$o2" "$o3")" ]
  cl 0 scan alpha --from "$o3"
  [ "$output" = "$o3 strict" ]
}

@test "scan --from 0 is the same as the default" {
  put "$AL" "$FULL" "$N1"
  cl 0 scan alpha --from 0
  [ "$output" = "$(printf '0 strict\n%s tolerated' "$((${#FULL} + 1))")" ]
}

@test "scan --from the file size prints nothing" {
  put "$AL" "$FULL"
  cl 0 scan alpha --from "$(fsize "$AL")"
  [ -z "$output" ]
}

@test "scan --from judges lines by the switch even when it starts after it" {
  local o2
  put "$AL" "$FULL" "$N1"
  o2=$((${#FULL} + 1))
  cl 0 switch alpha --offset 0 --at 2026-10-01T00:00Z --yes
  cl 0 scan alpha --from "$o2"
  [ "$output" = "$o2 malformed" ]
}

@test "scan --from that is not a plain number is 65" {
  local v
  put "$AL" "$FULL" "$N1"
  for v in abc -1 1.5 007 00 +3 ''; do
    cl 65 scan alpha --from "$v"
    [ -z "$output" ]
    [ -n "$stderr" ]
  done
}

@test "scan --from past the file size or inside a line is 65" {
  put "$AL" "$FULL" "$N1"
  cl 65 scan alpha --from "$(($(fsize "$AL") + 1))"
  cl 65 scan alpha --from 1
  cl 65 scan alpha --from "${#FULL}"
  cl 65 scan alpha --from "$((${#FULL} + 2))"
  [ -z "$output" ]
}

@test "scan with no name, an extra argument, an unknown flag or a flag with no value is 64" {
  cl 64 scan
  cl 64 scan alpha beta
  cl 64 scan alpha --nope
  cl 64 scan alpha --from
}

@test "scan prints only offsets and status words, even for a hostile file" {
  local l n=0 count
  put "$AL" "$FULL" "$HOSTILE" "$(flv 'to=$(touch x)')" "$(rep x 2500)"
  printf '%s\n' "$FULL"$'\xff' "$FULL"$'\r' >> "$AL"
  printf 'partial `touch x`' >> "$AL"
  cl 0 scan alpha
  [ -z "$stderr" ]
  count=$(grep -c '' "$AL")
  while IFS= read -r l; do
    [[ $l =~ ^[0-9]+\ (strict|tolerated|malformed)$ ]] || { printf 'bad scan line [%s]\n' "$l" >&2; return 1; }
    n=$((n + 1))
  done <<<"$output"
  [ "$n" -eq 6 ]
  [ "$count" -eq 7 ]
  [ ! -e "$HOME/x" ]
}

@test "scan and share --record refuse an outbox that holds a NUL byte with 65 and write nothing" {
  printf '%s\n\000%s\n' "$FULL" "$N1" > "$AL"
  cl 65 scan alpha
  [ -z "$output" ]
  [ -n "$stderr" ]
  cl 65 share alpha --record
  [ -z "$output" ]
  [ ! -e "$CLD/share.tsv" ]
  [ ! -e "$CLD/cursor.tsv" ]
}

# ---- share: report ------------------------------------------------------------------------------

@test "share reports an outbox with no rows as not ready with last=-" {
  cl 0 share alpha
  [ "$output" = "alpha not-ready run=0/7 last=-" ]
  [ -z "$stderr" ]
}

@test "share with no name reports every configured outbox in config order" {
  cl 0 share
  [ "$output" = "$(printf 'alpha not-ready run=0/7 last=-\nbeta not-ready run=0/7 last=-')" ]
  user_setting "crewline.outboxes:beta=$BE alpha=$AL"
  cl 0 share
  [ "$output" = "$(printf 'beta not-ready run=0/7 last=-\nalpha not-ready run=0/7 last=-')" ]
}

@test "share with a name reports only that outbox" {
  cl 0 share beta
  [ "$output" = "beta not-ready run=0/7 last=-" ]
}

@test "share reports each outbox from its own rows" {
  rows beta 40 100 100
  cl 0 share
  [ "$output" = "$(printf 'alpha not-ready run=0/7 last=-\n%s' "$(rep_line beta not-ready 1 7 40 100 100)")" ]
}

@test "share counts a day at exactly 95.0 percent as qualifying" {
  rows alpha 40 95 100
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 1 7 40 95 100)" ]
}

@test "share counts 19 of 20 and 950 of 1000 as qualifying" {
  rows alpha 40 19 20
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 1 7 40 19 20)" ]
  rm_state_rows
  rows alpha 40 950 1000
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 1 7 40 950 1000)" ]
}

@test "share does not count 949 of 1000 as qualifying" {
  rows alpha 40 949 1000
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 0 7 40 949 1000)" ]
}

@test "share does not count 94 of 100 or 0 of 5 as qualifying" {
  rows alpha 40 94 100
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 0 7 40 94 100)" ]
  rm_state_rows
  rows alpha 40 0 5
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 0 7 40 0 5)" ]
}

@test "share counts one strict line of one as qualifying" {
  rows alpha 40 1 1
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 1 7 40 1 1)" ]
}

@test "share is ready after 7 qualifying days in a row" {
  rows_run alpha 34 40
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha ready 7 7 40 100 100)" ]
}

@test "share is not ready after 6 qualifying days in a row" {
  rows_run alpha 35 40
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 6 7 40 100 100)" ]
}

@test "share is ready when the newest row is yesterday" {
  rows_run alpha 33 39
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha ready 7 7 39 100 100)" ]
}

@test "share treats a day with no row in the middle as neutral" {
  rows_run alpha 33 35
  rows_run alpha 37 40
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha ready 7 7 40 100 100)" ]
}

@test "share stops the count at a row that does not qualify" {
  rows_run alpha 34 36
  rows alpha 37 90 100
  rows_run alpha 38 40
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 3 7 40 100 100)" ]
}

@test "share counts nothing when the newest row does not qualify" {
  rows_run alpha 34 39
  rows alpha 40 94 100
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 0 7 40 94 100)" ]
}

@test "share resets at a gap of 8 days between rows" {
  rows_run alpha 28 32
  rows_run alpha 40 40
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 1 7 40 100 100)" ]
}

@test "share does not reset at a gap of 7 days between rows" {
  rows_run alpha 28 32
  rows_run alpha 39 40
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha ready 7 7 40 100 100)" ]
}

@test "share does not count the older side of an 8-day gap even when it would make 7" {
  rows_run alpha 20 26
  rows_run alpha 34 36
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 3 7 36 100 100)" ]
}

@test "share gives k=0 when the newest row is 8 days old" {
  rows alpha 32 100 100
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 0 7 32 100 100)" ]
}

@test "share counts a newest row that is 7 days old" {
  rows alpha 33 100 100
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 1 7 33 100 100)" ]
}

@test "share counts the leap day in a gap" {
  mkdir -p "$CLD"
  chmod 700 "$CLD"
  printf 'alpha\t2028-02-24\t100\t100\nalpha\t2028-03-03\t100\t100\n' > "$CLD/share.tsv"
  chmod 600 "$CLD/share.tsv"
  export CK_NOW=$(jq -rn '"2028-03-03T12:00:00Z" | fromdateiso8601')
  cl 0 share alpha
  [ "$output" = "alpha not-ready run=1/7 last=2028-03-03:100/100" ]
}

@test "share reports the newest row as the last day" {
  rows alpha 37 100 100 38 3 4 39 7 8
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 0 7 39 7 8)" ]
}

@test "share does not read the cursor or write anything when --record is not given" {
  put "$AL" "$FULL"
  cl 0 share alpha
  [ ! -e "$CLD/cursor.tsv" ]
  [ ! -e "$CLD/share.tsv" ]
}

@test "share with an unknown flag is 64" {
  cl 64 share --nope
  cl 64 share alpha --record --nope
}

# ---- share: --record ----------------------------------------------------------------------------

@test "share --record counts the non-blank complete lines into today's row and moves the cursor past them" {
  printf '%s\n%s\n\n%s\n' "$FULL" "$N1" "$S2" > "$AL"
  cl 0 share alpha --record
  [ "$output" = "$(rep_line alpha not-ready 0 7 40 2 3)" ]
  [ -z "$stderr" ]
  cmp "$CLD/share.tsv" <(printf 'alpha\t%s\t2\t3\n' "$(dstr 40)")
  cmp "$CLD/cursor.tsv" <(printf 'alpha\t%s\t%s\n' "$(fsize "$AL")" "$AL")
  [ "$(mode "$CLD/share.tsv")" = 600 ]
  [ "$(mode "$CLD/cursor.tsv")" = 600 ]
  [ "$(mode "$CLD")" = 700 ]
}

@test "share --record never counts a line twice" {
  put "$AL" "$FULL" "$N1"
  cl 0 share alpha --record
  cp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.saved"
  cp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.saved"
  cl 0 share alpha --record
  [ -z "$stderr" ]
  cmp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.saved"
  cmp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.saved"
}

@test "share --record adds new lines to the same day's row" {
  put "$AL" "$FULL" "$N1"
  cl 0 share alpha --record
  put "$AL" "$S2" "$(sl ack to=beta)" "$S2"
  cl 0 share alpha --record
  [ "$output" = "$(rep_line alpha not-ready 0 7 40 3 5)" ]
  cmp "$CLD/share.tsv" <(printf 'alpha\t%s\t3\t5\n' "$(dstr 40)")
  cmp "$CLD/cursor.tsv" <(printf 'alpha\t%s\t%s\n' "$(fsize "$AL")" "$AL")
}

@test "share --record adds to a row that is already there for today" {
  rows alpha 40 10 10
  put "$AL" "$FULL" "$N1"
  cl 0 share alpha --record
  [ "$output" = "$(rep_line alpha not-ready 0 7 40 11 12)" ]
  cmp "$CLD/share.tsv" <(printf 'alpha\t%s\t11\t12\n' "$(dstr 40)")
}

@test "share --record leaves a last line with no LF for the next time" {
  printf '%s\n%s' "$FULL" "$N1" > "$AL"
  cl 0 share alpha --record
  cmp "$CLD/share.tsv" <(printf 'alpha\t%s\t1\t1\n' "$(dstr 40)")
  cmp "$CLD/cursor.tsv" <(printf 'alpha\t%s\t%s\n' "$((${#FULL} + 1))" "$AL")
  printf '\n' >> "$AL"
  cl 0 share alpha --record
  cmp "$CLD/share.tsv" <(printf 'alpha\t%s\t1\t2\n' "$(dstr 40)")
  cmp "$CLD/cursor.tsv" <(printf 'alpha\t%s\t%s\n' "$(fsize "$AL")" "$AL")
}

@test "share --record starts at the cursor" {
  put "$AL" "$FULL" "$FULL" "$N1"
  mkdir -p "$CLD"
  chmod 700 "$CLD"
  printf 'alpha\t%s\t%s\n' "$(((${#FULL} + 1) * 2))" "$AL" > "$CLD/cursor.tsv"
  cl 0 share alpha --record
  cmp "$CLD/share.tsv" <(printf 'alpha\t%s\t0\t1\n' "$(dstr 40)")
}

@test "share --record on a new day starts a new row and keeps the old one" {
  put "$AL" "$FULL" "$N1"
  cl 0 share alpha --record
  put "$AL" "$S2"
  export CK_NOW=$((NOW + DAY))
  cl 0 share alpha --record
  [ "$output" = "$(rep_line alpha not-ready 1 7 41 1 1)" ]
  [ "$(grep '^alpha	' "$CLD/share.tsv" | sort)" = "$(printf 'alpha\t%s\t1\t2\nalpha\t%s\t1\t1' "$(dstr 40)" "$(dstr 41)")" ]
}

@test "share --record counts the day by the UTC date of the clock" {
  put "$AL" "$FULL"
  export CK_NOW=$((D0 + 40 * DAY + 23 * H + 59 * 60 + 59))
  cl 0 share alpha --record
  cmp "$CLD/share.tsv" <(printf 'alpha\t%s\t1\t1\n' "$(dstr 40)")
  put "$AL" "$FULL"
  export CK_NOW=$((D0 + 41 * DAY))
  cl 0 share alpha --record
  [ "$(grep '^alpha	' "$CLD/share.tsv" | sort)" = "$(printf 'alpha\t%s\t1\t1\nalpha\t%s\t1\t1' "$(dstr 40)" "$(dstr 41)")" ]
}

@test "share --record on a shrunk file warns, counts nothing and keeps the cursor" {
  put "$AL" "$FULL"
  rows alpha 40 5 5
  printf 'alpha\t9999\t%s\n' "$AL" > "$CLD/cursor.tsv"
  chmod 600 "$CLD/cursor.tsv"
  cp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.saved"
  cp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.saved"
  cl 0 share alpha --record
  [ "$stderr" = "crewline: alpha shrank; cursor kept" ]
  [ "$output" = "$(rep_line alpha not-ready 1 7 40 5 5)" ]
  cmp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.saved"
  cmp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.saved"
}

@test "share --record with no name records every outbox and reports them in config order" {
  put "$AL" "$FULL" "$N1"
  put "$BE" "$S2"
  cl 0 share --record
  [ "$output" = "$(printf '%s\n%s' "$(rep_line alpha not-ready 0 7 40 1 2)" "$(rep_line beta not-ready 1 7 40 1 1)")" ]
  [ "$(grep '^alpha	' "$CLD/share.tsv")" = "$(printf 'alpha\t%s\t1\t2' "$(dstr 40)")" ]
  [ "$(grep '^beta	' "$CLD/share.tsv")" = "$(printf 'beta\t%s\t1\t1' "$(dstr 40)")" ]
  [ "$(grep '^alpha	' "$CLD/cursor.tsv")" = "$(printf 'alpha\t%s\t%s' "$(fsize "$AL")" "$AL")" ]
  [ "$(grep '^beta	' "$CLD/cursor.tsv")" = "$(printf 'beta\t%s\t%s' "$(fsize "$BE")" "$BE")" ]
}

@test "share --record with a name leaves the other outbox alone" {
  put "$AL" "$FULL"
  put "$BE" "$FULL"
  cl 0 share alpha --record
  [ -z "$(grep '^beta	' "$CLD/share.tsv" || true)" ]
  [ -z "$(grep '^beta	' "$CLD/cursor.tsv" || true)" ]
}

@test "share --record counts strict by the strict rule whatever the switch says" {
  put "$AL" "$FULL" "$N1"
  ck crewline switch alpha --offset 0 --at 2026-10-01T00:00Z --yes > /dev/null
  cl 0 share alpha --record
  cmp "$CLD/share.tsv" <(printf 'alpha\t%s\t1\t2\n' "$(dstr 40)")
}

@test "share --record with no new lines adds no row and keeps the run" {
  rows alpha 39 100 100
  put "$AL" "$FULL" "$N1"
  mkdir -p "$CLD"
  chmod 700 "$CLD"
  printf 'alpha\t%s\t%s\n' "$(fsize "$AL")" "$AL" > "$CLD/cursor.tsv"
  chmod 600 "$CLD/cursor.tsv"
  cl 0 share alpha --record
  [ "$output" = "$(rep_line alpha not-ready 1 7 39 100 100)" ]
  cmp "$CLD/share.tsv" <(printf 'alpha\t%s\t100\t100\n' "$(dstr 39)")
  [ -z "$(grep "$(dstr 40)" "$CLD/share.tsv" || true)" ]
}

@test "share --record does not echo a hostile line" {
  put "$AL" "$HOSTILE" "$(flv 'to=$(touch x)')"
  cl 0 share alpha --record
  [ "$output" = "$(rep_line alpha not-ready 0 7 40 0 2)" ]
  [ -z "$stderr" ]
  [ ! -e "$HOME/x" ]
}

# ---- hostile text -------------------------------------------------------------------------------

@test "check never prints a hostile line and does not run it" {
  not_strict "not an envelope line" "$HOSTILE"
  [[ $output$stderr != *touch* ]]
  [[ $output$stderr != *'`'* ]]
  [[ $output$stderr != *"it's"* ]]
  [ ! -e "$HOME/x" ]
  [ ! -e x ]
}

@test "check never prints a hostile value of a key" {
  not_strict "bad to" "xx-1@1 task to=\$(touch\${IFS}x) $T_SC $T_NE $T_DU $T_BY | \`touch x\`"
  [[ $output$stderr != *touch* ]]
  not_strict "bad scope" "xx-1@1 task $T_TO scope=it's $T_NE $T_DU $T_BY"
  [[ $output$stderr != *"it's"* ]]
  not_strict "bad key" "xx-1@1 task $T_TO $T_SC $T_NE $T_DU $T_BY foo;touch=1"
  [[ $output$stderr != *foo* ]]
  [ ! -e "$HOME/x" ]
}

@test "append never prints a hostile line on either stream, and the file holds it as plain text" {
  cl 0 append alpha "$HOSTILE"
  [ "$output" = "appended alpha -" ]
  [ "$stderr" = "crewline: warning: not strict: not an envelope line" ]
  cmp "$AL" <(printf '%s\n' "$HOSTILE")
  ck crewline switch alpha --yes > /dev/null
  cl 65 append alpha "$HOSTILE"
  [ "$stderr" = "crewline: refused: not strict: not an envelope line" ]
  [[ $output$stderr != *touch* ]]
  [ ! -e "$HOME/x" ]
}

@test "a hostile name is 64 and creates nothing" {
  cl 64 scan '$(touch x)'
  cl 64 switch 'a;touch x' --yes
  cl 64 share '`touch x`'
  [ ! -e "$HOME/x" ]
}

# ---- settings -----------------------------------------------------------------------------------

@test "crewline.outboxes takes a space-separated list" {
  user_setting "crewline.outboxes:alpha=$AL beta=$BE"
  cl 0 append beta "$FULL"
  [ "$output" = "appended beta xx-1@1" ]
  cmp "$BE" <(printf '%s\n' "$FULL")
}

@test "crewline.outboxes takes a comma-separated list" {
  user_setting "crewline.outboxes:alpha=$AL,beta=$BE"
  cl 0 append alpha "$FULL"
  cl 0 append beta "$S2"
  cmp "$AL" <(printf '%s\n' "$FULL")
  cmp "$BE" <(printf '%s\n' "$S2")
}

@test "crewline.outboxes expands a path that starts with ~/ to HOME" {
  mkdir -p "$HOME/ob2"
  : > "$HOME/ob2/e.log"
  user_setting "crewline.outboxes:alpha=~/ob2/e.log"
  cl 0 append alpha "$FULL"
  cmp "$HOME/ob2/e.log" <(printf '%s\n' "$FULL")
}

@test "crewline.outboxes takes a name of 1 and of 40 characters" {
  local n40 n1=a
  n40=$(rep a 40)
  : > "$OB/one.log"
  : > "$OB/forty.log"
  user_setting "crewline.outboxes:$n1=$OB/one.log $n40=$OB/forty.log a-b-9=$AL"
  cl 0 scan "$n1"
  cl 0 scan "$n40"
  cl 0 scan a-b-9
}

@test "crewline.outboxes with a bad name or path is 78, names the key and never prints the value" {
  local v
  for v in \
    "Zzmark=$OB/a.log" \
    "1zzmark=$OB/a.log" \
    "zzmark$(rep a 35)=$OB/a.log" \
    "zzmark_x=$OB/a.log" \
    "zzmark" \
    "zzmark=" \
    "=zzmark" \
    "zzmark=rel/zzmark" \
    "zzmark=~other/zzmark" \
    "alpha=$OB/a.log zzmark" \
    "alpha=$OB/a.log,Zzmark=$OB/b.log"; do
    user_setting "crewline.outboxes:$v"
    cl 78 scan alpha
    [ -z "$output" ]
    [[ $stderr == *crewline.outboxes* ]]
    [[ $output$stderr != *zzmark* ]]
  done
}

@test "a bad crewline.outboxes is 78 for append, switch and share too" {
  user_setting "crewline.outboxes:alpha=relative/path"
  cl 78 append alpha "$FULL"
  cl 78 switch alpha --yes
  cl 78 share alpha
  cl 78 share
  [ ! -e "$CLD/strict-from.tsv" ]
}

@test "crewline.share_target takes 1, 95 and 100" {
  local v
  for v in 1 95 100; do
    user_setting "crewline.share_target:$v"
    cl 0 share alpha
  done
}

@test "crewline.share_target that is not an integer from 1 to 100 is 78, names the key and never prints the value" {
  local v
  for v in 0 101 -1 abc 95.5 '9 5' 1e2 +5 zzmark; do
    user_setting "crewline.share_target:$v"
    cl 78 share alpha
    [ -z "$output" ]
    [[ $stderr == *crewline.share_target* ]]
    [[ $output$stderr != *zzmark* ]]
  done
}

@test "crewline.share_days takes 1, 7 and 30" {
  local v
  for v in 1 7 30; do
    user_setting "crewline.share_days:$v"
    cl 0 share alpha
  done
}

@test "crewline.share_days that is not an integer from 1 to 30 is 78, names the key and never prints the value" {
  local v
  for v in 0 31 -1 abc 7.5 '7 7' 1e1 +7 zzmark; do
    user_setting "crewline.share_days:$v"
    cl 78 share alpha
    [ -z "$output" ]
    [[ $stderr == *crewline.share_days* ]]
    [[ $output$stderr != *zzmark* ]]
  done
}

@test "crewline.share_target moves the qualifying line" {
  user_setting "crewline.share_target:50"
  rows alpha 40 50 100
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 1 7 40 50 100)" ]
  rm_state_rows
  rows alpha 40 49 100
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 0 7 40 49 100)" ]
  user_setting "crewline.share_target:100"
  rm_state_rows
  rows alpha 40 99 100
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 0 7 40 99 100)" ]
  rm_state_rows
  rows alpha 40 100 100
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 1 7 40 100 100)" ]
}

@test "crewline.share_days moves the days a run needs and shows in the report" {
  user_setting "crewline.share_days:3"
  rows_run alpha 38 40
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha ready 3 3 40 100 100)" ]
  user_setting "crewline.share_days:4"
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha not-ready 3 4 40 100 100)" ]
}

@test "crewline.share_days of 1 is ready on one qualifying day" {
  user_setting "crewline.share_days:1"
  rows alpha 40 95 100
  cl 0 share alpha
  [ "$output" = "$(rep_line alpha ready 1 1 40 95 100)" ]
}

@test "the crewline settings are read from the user file only" {
  local proj=$BATS_TEST_TMPDIR/proj
  mkdir -p "$proj/.git" "$proj/.claude" "$OB"
  : > "$OB/gamma.log"
  printf -- '---\ncrewline.outboxes: gamma=%s/gamma.log\ncrewline.share_target: abc\ncrewline.share_days: abc\n---\n' "$OB" > "$proj/.claude/crewkit.md"
  cd "$proj"
  cl 65 scan gamma
  [[ $stderr == *"no outbox named gamma in crewline.outboxes"* ]]
  cl 0 scan alpha
  cl 0 share alpha
  [ "$output" = "alpha not-ready run=0/7 last=-" ]
}

@test "the crewline settings are not read from the environment" {
  : > "$OB/gamma.log"
  export CREWKIT_CREWLINE_OUTBOXES="gamma=$OB/gamma.log"
  export CREWKIT_CREWLINE_SHARE_TARGET=abc
  export CREWKIT_CREWLINE_SHARE_DAYS=abc
  cl 65 scan gamma
  cl 0 share alpha
  [ "$output" = "alpha not-ready run=0/7 last=-" ]
}

@test "crewline.outboxes with a name written twice is 78, names the key and never prints the value" {
  local v
  for v in "alpha=$AL alpha=$BE" "alpha=$AL,beta=$BE,alpha=$AL" "zzmark=$AL zzmark=$AL"; do
    user_setting "crewline.outboxes:$v"
    cl 78 scan alpha
    [ -z "$output" ]
    [[ $stderr == *crewline.outboxes* ]]
    [[ $output$stderr != *zzmark* ]]
  done
}

# The user-only list: crew_setting reads crewline.* from ~/.claude/crewkit.md only. The verbs run
# from $HOME, where no project file applies, so this goes through the library from inside a project.
@test "library: crew_setting reads crewline.* only from the user file, never a project file or the environment" {
  ck_lib
  mkdir -p "$BATS_TEST_TMPDIR/proj/.git" "$BATS_TEST_TMPDIR/proj/.claude"
  printf -- '---\ncrewline.share_target: 50\n---\n' > "$BATS_TEST_TMPDIR/proj/.claude/crewkit.local.md"
  cd "$BATS_TEST_TMPDIR/proj"
  _CREW_FILES_FOR=''
  [ -z "$(crew_setting crewline.share_target)" ]
  [ -z "$(CREWKIT_CREWLINE_SHARE_TARGET=50 crew_setting crewline.share_target)" ]
  user_setting crewline.share_target:70
  [ "$(crew_setting crewline.share_target)" = 70 ]
}

# rm_state_rows: start a share test over with no rows. The file is not removed: it is emptied.
rm_state_rows() {
  : > "$CLD/share.tsv"
}

# ---- damaged state files ----------------------------------------------------
# A damaged field never reaches shell arithmetic: the verb exits 1 first, writes nothing, and nothing
# in the field runs. PWN is a file the payloads would make if they ran.

# bad_nums: sets PWN and BADN, the values a number field must refuse.
bad_nums() {
  PWN=$BATS_TEST_TMPDIR/pwned
  BADN=('abc' '-1' '007' '1.5' '1234567890123456' "\$(touch $PWN)" "a[\$(touch $PWN)]" "a[\$(touch $PWN)]+1")
}

# sf_write NAME OFFSET UTC PATH: one record by hand in the 4-field form. sf_write3 leaves the path out.
sf_write() {
  mkdir -p "$CLD"
  chmod 700 "$CLD"
  printf '%s\t%s\t%s\t%s\n' "$@" > "$CLD/strict-from.tsv"
  chmod 600 "$CLD/strict-from.tsv"
}
sf_write3() {
  mkdir -p "$CLD"
  chmod 700 "$CLD"
  printf '%s\t%s\t%s\n' "$@" > "$CLD/strict-from.tsv"
  chmod 600 "$CLD/strict-from.tsv"
}

# sf_refuses: with a damaged switch record for alpha, every subverb that reads it exits 1 with the one
# message, prints nothing on stdout, and leaves the outbox, the record and the other state files alone.
sf_refuses() {
  local msg="crewkit: the crewline switch record is damaged" v
  cp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  cp "$CLD/strict-from.tsv" "$BATS_TEST_TMPDIR/sf.before"
  cl 1 append alpha "$FULL"
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  cl 1 append alpha "$N1"
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  cl 1 scan alpha
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  cl 1 scan alpha --from 0
  [ -z "$output" ]
  cl 1 switch alpha
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  cl 1 switch alpha --yes
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  cl 1 share alpha
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  cl 1 share
  cl 1 share alpha --record
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  cmp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  cmp "$CLD/strict-from.tsv" "$BATS_TEST_TMPDIR/sf.before"
  [ ! -e "$CLD/share.tsv" ]
  [ ! -e "$CLD/cursor.tsv" ]
  [ ! -e "$PWN" ]
  [ ! -e "$HOME/pwned" ]
  for v in "$output" "$stderr"; do [[ $v != *touch* ]]; done
}

@test "a switch record with a bad offset is 1 for append, scan, switch and share, and nothing in it runs" {
  local v
  bad_nums
  put "$AL" "$FULL" "$N1"
  for v in "${BADN[@]}"; do
    sf_write alpha "$v" "$NOW_UTC" "$AL"
    sf_refuses
  done
}

@test "a switch record with a bad time is 1 for append, scan, switch and share, and nothing in it runs" {
  local v
  bad_nums
  put "$AL" "$FULL" "$N1"
  for v in "\$(touch $PWN)" "a[\$(touch $PWN)]" 2026-10-01 2026-10-01T00:00:00Z abc; do
    sf_write alpha 0 "$v" "$AL"
    sf_refuses
  done
}

@test "a 3-field switch record (no path) is damaged: 1 for append, scan, switch and share" {
  bad_nums
  put "$AL" "$FULL" "$N1"
  sf_write3 alpha 0 "$NOW_UTC"
  sf_refuses
}

@test "a cursor row with a bad offset is 1 for share --record, which writes nothing and runs nothing" {
  local v
  bad_nums
  put "$AL" "$FULL" "$N1"
  mkdir -p "$CLD"
  chmod 700 "$CLD"
  for v in "${BADN[@]}" ''; do
    printf 'alpha\t%s\t%s\n' "$v" "$AL" > "$CLD/cursor.tsv"
    chmod 600 "$CLD/cursor.tsv"
    cp "$AL" "$BATS_TEST_TMPDIR/ob.before"
    cp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
    cl 1 share alpha --record
    [ -z "$output" ]
    [ "$stderr" = "crewkit: the crewline cursor record is damaged" ]
    cl 1 share --record
    [ -z "$output" ]
    cmp "$AL" "$BATS_TEST_TMPDIR/ob.before"
    cmp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
    [ ! -e "$CLD/share.tsv" ]
    [ ! -e "$PWN" ]
    [ ! -e "$HOME/pwned" ]
  done
}

# share --record checks every name's cursor before it counts any. A damaged cursor for beta
# therefore stops the run before alpha's lines are counted, and no row or cursor is written for either.
@test "a damaged cursor for a later outbox stops share --record before any outbox is counted" {
  put "$AL" "$FULL" "$N1"
  put "$BE" "$FULL"
  mkdir -p "$CLD"
  chmod 700 "$CLD"
  printf 'beta\tx1\t%s\n' "$BE" > "$CLD/cursor.tsv"
  chmod 600 "$CLD/cursor.tsv"
  cp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
  cl 1 share alpha beta --record
  [ -z "$output" ]
  [ "$stderr" = "crewkit: the crewline cursor record is damaged" ]
  [ ! -e "$CLD/share.tsv" ]
  cmp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
}

# sr_write NAME DAY STRICT OF: one share row by hand.
sr_write() {
  mkdir -p "$CLD"
  chmod 700 "$CLD"
  printf '%s\t%s\t%s\t%s\n' "$@" > "$CLD/share.tsv"
  chmod 600 "$CLD/share.tsv"
}

# sr_refuses: with a damaged share row for alpha, share and share --record exit 1 with the one message
# and print nothing on stdout; the outbox is not touched and nothing in the row runs.
sr_refuses() {
  local msg="crewkit: the crewline share rows are damaged"
  cp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  cl 1 share alpha
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  cl 1 share
  [ -z "$output" ]
  cl 1 share alpha --record
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  cmp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  [ ! -e "$PWN" ]
  [ ! -e "$HOME/pwned" ]
}

@test "a share row with a bad count is 1 for share and share --record, and nothing in it runs" {
  local v
  bad_nums
  put "$AL" "$FULL" "$N1"
  for v in abc -1 1.5 1234567890123 "\$(touch $PWN)" "a[\$(touch $PWN)]" "a[\$(touch $PWN)]+1"; do
    sr_write alpha "$(dstr 39)" "$v" 5
    sr_refuses
    sr_write alpha "$(dstr 39)" 5 "$v"
    sr_refuses
  done
}

@test "a share row with a bad date is 1 for share and share --record, and nothing in it runs" {
  local v
  bad_nums
  put "$AL" "$FULL" "$N1"
  for v in abc 2026-13 2026-12-1 "\$(touch $PWN)" "a[\$(touch $PWN)]"; do
    sr_write alpha "$v" 5 5
    sr_refuses
  done
}

@test "share --record over a damaged share row writes no row and moves no cursor" {
  bad_nums
  put "$AL" "$FULL" "$N1"
  sr_write alpha "$(dstr 39)" abc 5
  cp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.before"
  cl 1 share alpha --record
  [ "$stderr" = "crewkit: the crewline share rows are damaged" ]
  cmp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.before"
  [ ! -e "$CLD/cursor.tsv" ]
}

# ---- the switch record holds the path --------------------------------------

@test "switch records name, offset, UTC time and the configured path, a path with ~/ expanded" {
  mkdir -p "$HOME/ob2"
  : > "$HOME/ob2/e.log"
  user_setting "crewline.outboxes:alpha=~/ob2/e.log beta=$BE"
  cl 0 switch alpha --yes
  cmp "$CLD/strict-from.tsv" <(printf 'alpha\t0\t%s\t%s\n' "$NOW_UTC" "$HOME/ob2/e.log")
  user_setting "crewline.outboxes:alpha=$HOME/ob2/e.log beta=$BE"
  cl 0 append alpha "$FULL"
  [ "$output" = "appended alpha xx-1@1" ]
}

@test "a path that no longer matches the record is 65 for append, scan and share, and writes nothing" {
  local msg="crewkit: alpha now points at another file than its switch record" n v
  put "$AL" "$FULL"
  n=$(fsize "$AL")
  cl 0 switch alpha --yes
  : > "$OB/zzmoved.log"
  user_setting "crewline.outboxes:alpha=$OB/zzmoved.log beta=$BE"
  cp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  cp "$CLD/strict-from.tsv" "$BATS_TEST_TMPDIR/sf.before"
  cl 65 append alpha "$FULL"
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  cl 65 append alpha "$N1"
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  cl 65 scan alpha
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  cl 65 scan alpha --from 0
  [ -z "$output" ]
  cl 65 share alpha
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  cl 65 share alpha --record
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  cl 65 share --record
  [ -z "$output" ]
  [ ! -s "$OB/zzmoved.log" ]
  cmp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  cmp "$CLD/strict-from.tsv" "$BATS_TEST_TMPDIR/sf.before"
  [ ! -e "$CLD/share.tsv" ]
  [ ! -e "$CLD/cursor.tsv" ]
  for v in "$output" "$stderr"; do
    [[ $v != *zzmoved* ]]
    [[ $v != *"$OB"* ]]
    [[ $v != *"$AL"* ]]
  done
  [ "$n" -gt 0 ]
}

@test "switch on a repointed outbox still prints already switched with the recorded values and changes nothing" {
  local n
  put "$AL" "$FULL"
  n=$(fsize "$AL")
  cl 0 switch alpha --yes
  : > "$OB/zzmoved.log"
  user_setting "crewline.outboxes:alpha=$OB/zzmoved.log beta=$BE"
  cp "$CLD/strict-from.tsv" "$BATS_TEST_TMPDIR/sf.before"
  cl 0 switch alpha
  [ "$output" = "already switched alpha at $NOW_UTC offset $n" ]
  [ -z "$stderr" ]
  cl 0 switch alpha --yes
  [ "$output" = "already switched alpha at $NOW_UTC offset $n" ]
  cmp "$CLD/strict-from.tsv" "$BATS_TEST_TMPDIR/sf.before"
}

@test "a repointed outbox does not stop an outbox that was never switched" {
  put "$AL" "$FULL"
  cl 0 switch alpha --yes
  : > "$OB/zzmoved.log"
  user_setting "crewline.outboxes:alpha=$OB/zzmoved.log beta=$BE"
  cl 0 append beta "$S2"
  [ "$output" = "appended beta xx-2@1" ]
  cl 0 scan beta
  cl 0 share beta
}

@test "two names on one path in crewline.outboxes is 78 for every subverb that reads the setting" {
  local v msg="crewkit: crewline.outboxes must be name=path pairs separated by spaces or commas: a name is a lowercase letter then lowercase letters, digits and -, a path is absolute or starts with ~/"
  mkdir -p "$HOME/ob2"
  : > "$HOME/ob2/zzmark.log"
  : > "$OB/zzmark.log"
  for v in \
    "alpha=$AL beta=$AL" \
    "alpha=$OB/zzmark.log,beta=$OB/zzmark.log" \
    "alpha=$HOME/ob2/zzmark.log beta=~/ob2/zzmark.log" \
    "alpha=$AL beta=$BE gamma=$AL"; do
    user_setting "crewline.outboxes:$v"
    cl 78 scan alpha
    [ -z "$output" ]
    [ "$stderr" = "$msg" ]
    cl 78 append alpha "$FULL"
    [ "$stderr" = "$msg" ]
    cl 78 switch alpha --yes
    [ "$stderr" = "$msg" ]
    cl 78 share
    [ "$stderr" = "$msg" ]
    [[ $output$stderr != *zzmark* ]]
  done
  [ ! -s "$AL" ]
  [ ! -e "$CLD/strict-from.tsv" ]
}

# ---- a record file with no final LF ----------------------------------------

@test "switch adds a missing final LF first, so a hand-edited record file never merges two records" {
  local nb
  put "$BE" "$FULL" "$N1"
  nb=$(fsize "$BE")
  mkdir -p "$CLD"
  chmod 700 "$CLD"
  printf 'alpha\t0\t%s\t%s' "$NOW_UTC" "$AL" > "$CLD/strict-from.tsv"
  chmod 600 "$CLD/strict-from.tsv"
  cl 0 switch beta --yes
  [ "$output" = "switched beta at $NOW_UTC offset $nb" ]
  cmp "$CLD/strict-from.tsv" <(printf 'alpha\t0\t%s\t%s\nbeta\t%s\t%s\t%s\n' "$NOW_UTC" "$AL" "$nb" "$NOW_UTC" "$BE")
  cl 0 switch alpha
  [ "$output" = "already switched alpha at $NOW_UTC offset 0" ]
  cl 0 switch beta
  [ "$output" = "already switched beta at $NOW_UTC offset $nb" ]
  [ "$(mode "$CLD/strict-from.tsv")" = 600 ]
}

# ---- the share cursor holds the path and the pre-check is whole ----

@test "share --record writes the cursor as name, offset and the configured path, a path with ~/ expanded" {
  mkdir -p "$HOME/ob2"
  printf '%s\n%s\n' "$FULL" "$N1" > "$HOME/ob2/e.log"
  user_setting "crewline.outboxes:alpha=~/ob2/e.log beta=$BE"
  cl 0 share alpha --record
  cmp "$CLD/cursor.tsv" <(printf 'alpha\t%s\t%s\n' "$(fsize "$HOME/ob2/e.log")" "$HOME/ob2/e.log")
  [ "$(mode "$CLD/cursor.tsv")" = 600 ]
}

@test "a repointed outbox that was never switched is 65 for share --record, and nothing is counted or written for any name" {
  local msg="crewkit: alpha now points at another file than its share cursor" v i
  put "$AL" "$FULL" "$N1"
  cl 0 share alpha --record
  put "$BE" "$FULL" "$S2"
  for v in short long; do
    : > "$OB/zzmoved.log"
    if [ "$v" = short ]; then
      put "$OB/zzmoved.log" "$N1"
    else
      for i in 1 2 3 4 5 6 7; do put "$OB/zzmoved.log" "$FULL"; done
    fi
    user_setting "crewline.outboxes:alpha=$OB/zzmoved.log beta=$BE"
    cp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.before"
    cp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
    cp "$OB/zzmoved.log" "$BATS_TEST_TMPDIR/moved.before"
    cl 65 share alpha --record
    [ -z "$output" ]
    [ "$stderr" = "$msg" ]
    cl 65 share alpha beta --record
    [ -z "$output" ]
    [ "$stderr" = "$msg" ]
    cl 65 share --record
    [ -z "$output" ]
    [ "$stderr" = "$msg" ]
    cmp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.before"
    cmp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
    cmp "$OB/zzmoved.log" "$BATS_TEST_TMPDIR/moved.before"
    [ -z "$(grep '^beta	' "$CLD/share.tsv" || true)" ]
    [ -z "$(grep '^beta	' "$CLD/cursor.tsv" || true)" ]
    [[ $output$stderr != *zzmoved* ]]
    [[ $output$stderr != *"$OB"* ]]
  done
}

@test "a later outbox that was repointed stops share --record before any outbox is counted" {
  put "$AL" "$FULL"
  put "$BE" "$FULL"
  cl 0 share --record
  put "$OB/zzmoved.log" "$FULL"
  user_setting "crewline.outboxes:alpha=$AL beta=$OB/zzmoved.log"
  put "$AL" "$S2"
  cp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.before"
  cp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
  cl 65 share alpha beta --record
  [ -z "$output" ]
  [ "$stderr" = "crewkit: beta now points at another file than its share cursor" ]
  cmp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.before"
  cmp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
}

@test "a repointed outbox does not stop a name whose cursor still matches, when only that name is shared" {
  put "$AL" "$FULL"
  put "$BE" "$FULL"
  cl 0 share --record
  : > "$OB/zzmoved.log"
  user_setting "crewline.outboxes:alpha=$OB/zzmoved.log beta=$BE"
  put "$BE" "$S2"
  cl 0 share beta --record
  [ -z "$stderr" ]
  [ "$(grep '^beta	' "$CLD/share.tsv")" = "$(printf 'beta\t%s\t2\t2' "$(dstr 40)")" ]
  [ "$(grep '^beta	' "$CLD/cursor.tsv")" = "$(printf 'beta\t%s\t%s' "$(fsize "$BE")" "$BE")" ]
}

@test "a 2-field cursor row, or one with an empty path, is damaged: 1 for share --record, which writes nothing" {
  local v msg="crewkit: the crewline cursor record is damaged"
  put "$AL" "$FULL" "$N1"
  put "$BE" "$FULL"
  mkdir -p "$CLD"
  chmod 700 "$CLD"
  for v in 'alpha\t5\n' 'alpha\t5\t\n' 'alpha\t0\n'; do
    printf '%b' "$v" > "$CLD/cursor.tsv"
    chmod 600 "$CLD/cursor.tsv"
    cp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
    cl 1 share alpha --record
    [ -z "$output" ]
    [ "$stderr" = "$msg" ]
    cl 1 share --record
    [ -z "$output" ]
    [ "$stderr" = "$msg" ]
    cmp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
    [ ! -e "$CLD/share.tsv" ]
  done
}

@test "a 2-field cursor row for a later outbox stops share --record before any outbox is counted" {
  local msg="crewkit: the crewline cursor record is damaged"
  put "$AL" "$FULL"
  put "$BE" "$FULL"
  mkdir -p "$CLD"
  chmod 700 "$CLD"
  printf 'beta\t0\n' > "$CLD/cursor.tsv"
  chmod 600 "$CLD/cursor.tsv"
  cp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
  cl 1 share alpha beta --record
  [ -z "$output" ]
  [ "$stderr" = "$msg" ]
  [ ! -e "$CLD/share.tsv" ]
  cmp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
}

@test "Nit 1: share --record checks the size and NUL bytes of every name before it writes anything" {
  put "$AL" "$FULL" "$N1"
  put "$BE" "$FULL"
  printf 'a\000b\n' >> "$BE"
  mkdir -p "$CLD"
  chmod 700 "$CLD"
  printf 'alpha\t0\t%s\n' "$AL" > "$CLD/cursor.tsv"
  chmod 600 "$CLD/cursor.tsv"
  cp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
  cp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  cl 65 share alpha beta --record
  [ -z "$output" ]
  [ "$stderr" = "crewkit: the outbox holds a NUL byte" ]
  [ ! -e "$CLD/share.tsv" ]
  cmp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
  cmp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  cl 65 share --record
  [ -z "$output" ]
  [ ! -e "$CLD/share.tsv" ]
  cmp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
}

# ---- an unreadable record file stops the verb ------------------------------
# A state file or directory that exists but cannot be read is damage, not "never switched": exit 1,
# nothing written, and no state path on either stream. Root ignores the mode, so these skip as root.

# r3_nopath: neither stream names the state directory or HOME.
r3_nopath() {
  [[ $output$stderr != *"$CLD"* ]]
  [[ $output$stderr != *"$HOME"* ]]
  [[ $output$stderr != *"Permission denied"* ]]
}

@test "an unreadable switch record stops append of a non-strict line, with the outbox unchanged and no path printed" {
  [ "$(id -u)" != 0 ] || skip "root ignores file modes"
  cl 0 switch alpha --yes
  cp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  chmod 000 "$CLD/strict-from.tsv"
  cl 1 append alpha "$N1"
  chmod 600 "$CLD/strict-from.tsv"
  cmp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  [ -z "$output" ]
  r3_nopath
}

@test "an unreadable switch record stops scan with exit 1 and no path printed" {
  [ "$(id -u)" != 0 ] || skip "root ignores file modes"
  put "$AL" "$FULL" "$N1"
  cl 0 switch alpha --yes
  chmod 000 "$CLD/strict-from.tsv"
  cl 1 scan alpha
  chmod 600 "$CLD/strict-from.tsv"
  r3_nopath
  [[ $output != *tolerated* ]]
}

@test "an unreadable cursor.tsv stops share --record, with share.tsv unchanged and no path printed" {
  [ "$(id -u)" != 0 ] || skip "root ignores file modes"
  put "$AL" "$FULL"
  cl 0 share alpha --record
  put "$AL" "$N1"
  cp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.before"
  chmod 000 "$CLD/cursor.tsv"
  cl 1 share alpha --record
  chmod 600 "$CLD/cursor.tsv"
  cmp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.before"
  r3_nopath
}

@test "a crewline state directory at mode 000 stops append of a non-strict line, with the outbox unchanged and no path printed" {
  [ "$(id -u)" != 0 ] || skip "root ignores file modes"
  cl 0 switch alpha --yes
  cp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  chmod 000 "$CLD"
  cl 1 append alpha "$N1"
  chmod 700 "$CLD"
  cmp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  [ -z "$output" ]
  r3_nopath
}

@test "an unreadable share.tsv stops share --record, with nothing written and no path printed" {
  [ "$(id -u)" != 0 ] || skip "root ignores file modes"
  put "$AL" "$FULL"
  cl 0 share alpha --record
  put "$AL" "$N1"
  cp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.before"
  cp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
  chmod 000 "$CLD/share.tsv"
  cl 1 share alpha --record
  chmod 600 "$CLD/share.tsv"
  cmp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.before"
  cmp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
  r3_nopath
}

# ---- an unreadable outbox stops the verb without printing its path -------------
# Root ignores the mode, so these skip as root.

# r4_nopath: r3_nopath, and neither stream names the outbox file or its directory.
r4_nopath() {
  r3_nopath
  [[ $output$stderr != *"$AL"* ]]
  [[ $output$stderr != *"$OB"* ]]
}

@test "scan of an unreadable outbox exits 65 with no path printed" {
  [ "$(id -u)" != 0 ] || skip "root ignores file modes"
  put "$AL" "$FULL" "$N1"
  cl 0 switch alpha --yes
  chmod 000 "$AL"
  cl 65 scan alpha
  chmod 600 "$AL"
  r4_nopath
}

@test "share --record of an unreadable outbox exits 65, with share.tsv and cursor.tsv unchanged and no path printed" {
  [ "$(id -u)" != 0 ] || skip "root ignores file modes"
  put "$AL" "$FULL"
  cl 0 share alpha --record
  put "$AL" "$N1"
  cp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.before"
  cp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
  chmod 000 "$AL"
  cl 65 share alpha --record
  chmod 600 "$AL"
  cmp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.before"
  cmp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
  r4_nopath
}

@test "append of a strict line to an unreadable outbox exits 65, with nothing written and no path printed" {
  [ "$(id -u)" != 0 ] || skip "root ignores file modes"
  put "$AL" "$FULL"
  cl 0 switch alpha --yes
  cp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  chmod 000 "$AL"
  cl 65 append alpha "$FULL"
  chmod 600 "$AL"
  cmp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  [ -z "$output" ]
  r4_nopath
}

@test "an unreadable crewkit state directory stops scan with exit 1 and no path printed" {
  [ "$(id -u)" != 0 ] || skip "root ignores file modes"
  put "$AL" "$FULL" "$N1"
  cl 0 switch alpha --yes
  chmod 000 "$(dirname "$CLD")"
  cl 1 scan alpha
  chmod 700 "$(dirname "$CLD")"
  r4_nopath
  [[ $output != *tolerated* ]]
}

@test "a dangling symlink at strict-from.tsv stops append of a non-strict line, with the outbox unchanged" {
  cl 0 switch alpha --yes
  mv "$CLD/strict-from.tsv" "$CLD/strict-from.moved"
  ln -s "$BATS_TEST_TMPDIR/no-such-target" "$CLD/strict-from.tsv"
  cp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  cl 1 append alpha "$N1"
  cmp "$AL" "$BATS_TEST_TMPDIR/ob.before"
  [ -z "$output" ]
}

@test "share --record with a cursor in the middle of a line counts nothing and keeps the cursor" {
  put "$AL" "$FULL"
  cl 0 share alpha --record
  : > "$AL"
  cl 0 share alpha --record
  [[ $stderr == *"shrank; cursor kept"* ]]
  put "$AL" "$(rep x 200)"
  cp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.before"
  cp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
  cl 0 share alpha --record
  [[ $output$stderr == *"cursor not at a line start; cursor kept"* ]]
  cmp "$CLD/share.tsv" "$BATS_TEST_TMPDIR/share.before"
  cmp "$CLD/cursor.tsv" "$BATS_TEST_TMPDIR/cursor.before"
}
