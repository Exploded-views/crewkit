#!/usr/bin/env bats
# `crewkit staterow`: the write-time check of a crew state row and the
# owner-waits report. The verb is libexec/crewkit-staterow, the rules are libexec/ck/staterow.sh.
# Every exact string, exit code and file format below is pinned here.
# Subverbs: check LINE, check --file PATH, waits PATH [--record].
#
# Fixed clock: D0 = 2026-11-01T00:00:00Z (epoch 1793491200). NOW is day 33 of that count at 07:00,
# which is 2026-12-04T07:00:00Z. Every date below is worked out from fixed epochs in UTC (jq), never
# from the machine's timezone. Every file lives under $BATS_TEST_TMPDIR; the human is the made-up
# name Robin and every key and crew name is made up.

# shellcheck disable=SC2016  # dollar signs and backticks in the hostile text are literal

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers

H=3600
DAY=86400
D0=1793491200
NOW=$((D0 + 33 * DAY + 7 * H))

setup() {
  ck_setup
  export CK_NOW=$NOW
  SD=$HOME/.local/state/crewkit/staterow
  FS=$SD/first-seen.tsv
  ST=$BATS_TEST_TMPDIR/state.md
  PWN=$BATS_TEST_TMPDIR/pwned
  user_setting "staterow.human:Robin"
  FUT=2026-12-05T12:00Z
  PST=2026-12-04T04:00Z
  ETAS=("$FUT" "$PST" 2026-12-05 2026-12-03 - later on-robin daily every-90m blocked-on-x parked-y waiting-on-peer 'blocked-on-x!')
}

# A test that restricts a file or directory restores it, even when a line before the restore fails.
teardown() {
  chmod -R u+w "$BATS_TEST_TMPDIR" 2>/dev/null || true
}

# ---- helpers ---------------------------------------------------------------------------------------

# sr CODE ARGS...: run `crewkit staterow ARGS...`, expect exit CODE; stdout in $output, stderr in $stderr.
sr() {
  local want=$1
  shift
  run "-$want" --separate-stderr ck staterow "$@"
}

# utc EPOCH: YYYY-MM-DDTHH:MMZ.  agom MINUTES / ago HOURS: that long before NOW.
utc() { jq -rn --argjson t "$1" '$t | strftime("%Y-%m-%dT%H:%MZ")'; }
agom() { utc $((NOW - $1 * 60)); }
ago() { agom $(($1 * 60)); }

mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# rep CHAR N: CHAR repeated N times.
rep() {
  local s
  printf -v s '%*s' "$2" ''
  printf '%s' "${s// /$1}"
}

# row ETA STATUS [OWNER [KEY [NEXT]]]: a state row with a title and a link between status and next=.
row() { printf '%s %s %s %s title="t" link=r#1 next=%s' "${4:-alpha-1}" "${3:-crew-a}" "$1" "$2" "${5:-x}"; }

# state LINE...: the state file, one row per argument.
state() { printf '%s\n' "$@" > "$ST"; }

# seed KEY STAMP...: the first-seen file as an earlier run left it.
seed() {
  mkdir -p "$SD"
  chmod 700 "$SD"
  : > "$FS"
  while (($#)); do
    printf '%s\t%s\n' "$1" "$2" >> "$FS"
    shift 2
  done
  chmod 600 "$FS"
}

# seen_is KEY STAMP...: the first-seen file holds exactly these lines, in this order.
seen_is() {
  local f=$BATS_TEST_TMPDIR/want.tsv
  : > "$f"
  while (($#)); do
    printf '%s\t%s\n' "$1" "$2" >> "$f"
    shift 2
  done
  if ! cmp -s "$f" "$FS"; then
    printf 'first-seen file differs\nwant:\n%s\ngot:\n%s\n' "$(cat "$f")" "$(cat "$FS" 2>&1)" >&2
    return 1
  fi
}

# ok_is LINE: check says ok, exit 0, nothing on stderr.
ok_is() {
  sr 0 check "$1"
  if [ "$output" != ok ]; then
    printf 'line [%s] got [%s] want [ok]\n' "$1" "$output" >&2
    return 1
  fi
  [ -z "$stderr" ]
}

# no_is KEY WHY RULE LINE: check refuses with exactly `refused KEY: WHY (RULE)`, exit 65, stdout only.
no_is() {
  sr 65 check "$4"
  if [ "$output" != "refused $1: $2 ($3)" ]; then
    printf 'line [%s] got [%s] want [refused %s: %s (%s)]\n' "$4" "$output" "$1" "$2" "$3" >&2
    return 1
  fi
  [ -z "$stderr" ]
}

# table STATUS OKLIST: for every ETA slot in $ETAS, a row with that status is ok when the slot is in
# OKLIST ("|"-delimited, with a "|" at each end), and refused otherwise. The owner is a made-up crew.
table() {
  local st=$1 oks=$2 eta ln want
  for eta in "${ETAS[@]}"; do
    ln=$(row "$eta" "$st")
    run --separate-stderr ck staterow check "$ln"
    if [[ $oks == *"|$eta|"* ]]; then want=0; else want=65; fi
    if [ "$status" -ne "$want" ]; then
      printf 'status [%s] slot [%s]: exit %s want %s (%s)\n' "$st" "$eta" "$status" "$want" "$output" >&2
      return 1
    fi
    if [ "$want" -eq 0 ] && [ "$output" != ok ]; then
      printf 'status [%s] slot [%s]: got [%s] want [ok]\n' "$st" "$eta" "$output" >&2
      return 1
    fi
    if [ "$want" -eq 65 ] && [[ $output != "refused alpha-1: "* ]]; then
      printf 'status [%s] slot [%s]: got [%s]\n' "$st" "$eta" "$output" >&2
      return 1
    fi
  done
}

# ==== check LINE: the answer ======================================================================

@test "check: an ok row prints ok, exit 0, nothing on stderr" {
  ok_is "$(row "$FUT" working)"
}

@test "check: a refused row prints one line, refused KEY: WHY (RULE), exit 65, nothing on stderr" {
  no_is alpha-1 "ETA 2026-12-04T04:00Z is past" eta-not-past "$(row "$PST" working)"
}

@test "check: the why names the ETA slot" {
  sr 65 check "$(row on-robin working)"
  [[ $output == *ETA* ]]
}

# ==== check LINE: accepted forms ==================================================================

@test "check: a future ISO time is accepted" {
  ok_is "$(row "$FUT" working)"
}

@test "check: a future date-only ETA is accepted" {
  ok_is "$(row 2026-12-05 working)"
}

@test "check: a blocked row with a blocker word in the slot is accepted" {
  local eta
  for eta in blocked-on-gate-packet blocked-on-peer parked-cut-over blocked-on-1.2_a-B; do
    ok_is "$(row "$eta" blocked)"
  done
}

@test "check: daily and every-<word> are accepted for running and watching" {
  local eta st
  for eta in daily every-90m every-a_1; do
    for st in running watching; do
      ok_is "$(row "$eta" "$st")"
    done
  done
}

@test "check: rows owned by the human, or whose status names the human, are exempt" {
  ok_is "$(row - waiting-on-robin)"
  ok_is "$(row - working robin)"
  ok_is "$(row - working Robin)"
  ok_is "$(row - working ROBIN)"
}

@test "check: a row of four tokens with no next= is a row" {
  ok_is "alpha-1 crew-a $FUT working"
  no_is alpha-1 "no ETA" eta-required "alpha-1 crew-a - working"
}

# ==== check LINE: refused forms ===================================================================

@test "check: free words in the ETA slot are refused as no ETA" {
  local eta
  for eta in on-robin on-coordinator after-v0.1.0 later - waiting-on-peer; do
    no_is alpha-1 "no ETA" eta-required "$(row "$eta" working)"
  done
}

@test "check: a past ETA is refused and says which" {
  no_is alpha-1 "ETA 2026-12-04T04:00Z is past" eta-not-past "$(row "$PST" working)"
  no_is alpha-1 "ETA 2026-12-03T23:59Z is past" eta-not-past "$(row 2026-12-03 working)"
}

@test "check: a parked status needs a real ETA, not a parked word" {
  local st
  for st in parked paused watching; do
    no_is alpha-1 "parked with no ETA" parked-needs-eta "$(row parked-cut-over "$st")"
    ok_is "$(row "$FUT" "$st")"
  done
}

@test "check: a blocker word needs the status blocked" {
  no_is alpha-1 "no ETA" eta-required "$(row blocked-on-gate working)"
}

@test "check: a blocked row without a whole blocker word in the slot is refused" {
  local eta
  for eta in - waiting-on-gate 'blocked-on-gate!x'; do
    no_is alpha-1 "blocked with no stated blocker" blocked-needs-blocker "$(row "$eta" blocked)"
  done
}

@test "check: a cadence word needs the status running or watching" {
  no_is alpha-1 "no ETA" eta-required "$(row daily working)"
}

@test "check: approved and green need an ETA that is not past" {
  no_is alpha-1 "approved with no ETA" done-needs-eta "$(row - approved)"
  no_is alpha-1 "green with no ETA" done-needs-eta "$(row later green)"
  no_is alpha-1 "green with a past ETA 2026-12-04T04:00Z" done-needs-eta "$(row "$PST" green)"
  no_is alpha-1 "approved with a past ETA 2026-12-03T23:59Z" done-needs-eta "$(row 2026-12-03 approved)"
  ok_is "$(row "$FUT" green)"
}

@test "check: an unparseable row is refused with the parse reason and no key" {
  local want="refused -: row not parseable: want '<key> <owner> <eta> <status> next=<text>' (row-grammar)"
  sr 65 check "only-two tokens"
  [ "$output" = "$want" ]
  [ -z "$stderr" ]
  sr 65 check "a b c"
  [ "$output" = "$want" ]
  sr 65 check ""
  [ "$output" = "$want" ]
  sr 65 check "   "
  [ "$output" = "$want" ]
  sr 65 check "# alpha-1 crew-a $FUT working next=x"
  [ "$output" = "$want" ]
}

@test "check: a row with no owner is refused first" {
  no_is alpha-1 "no owner" owner-required "$(row "$FUT" working -)"
  no_is alpha-1 "no owner" owner-required "$(row "$FUT" working none)"
  no_is alpha-1 "no owner" owner-required "$(row - working -)"
}

# ==== check LINE: the whole table =================================================================
# Slots: FUT PST 2026-12-05 2026-12-03 - later on-robin daily every-90m blocked-on-x parked-y
# waiting-on-peer blocked-on-x!   (the model is written out below, one status per test)

@test "table: status working" {
  table working "|$FUT|2026-12-05|"
}

@test "table: status blocked" {
  table blocked "|$FUT|2026-12-05|blocked-on-x|parked-y|"
}

@test "table: statuses parked and paused" {
  local st
  for st in parked paused; do
    table "$st" "|$FUT|$PST|2026-12-05|2026-12-03|"
  done
}

@test "table: status watching" {
  table watching "|$FUT|$PST|2026-12-05|2026-12-03|daily|every-90m|"
}

@test "table: status running" {
  table running "|$FUT|2026-12-05|daily|every-90m|"
}

@test "table: statuses approved and green" {
  table approved "|$FUT|2026-12-05|"
  table green "|$FUT|2026-12-05|"
}

@test "table: status landed (done words pass whatever the slot)" {
  local st
  for st in landed done published released; do
    table "$st" "|$FUT|$PST|2026-12-05|2026-12-03|-|later|on-robin|daily|every-90m|blocked-on-x|parked-y|waiting-on-peer|blocked-on-x!|"
  done
}

@test "table: status waiting-on-robin (the human is named, whatever the slot)" {
  table waiting-on-robin "|$FUT|$PST|2026-12-05|2026-12-03|-|later|on-robin|daily|every-90m|blocked-on-x|parked-y|waiting-on-peer|blocked-on-x!|"
}

# ==== check LINE: each rule, edges ================================================================

@test "check: a parked status with a past ETA is accepted (it needs an ETA, not a future one)" {
  local st
  for st in parked paused watching; do
    ok_is "$(row "$PST" "$st")"
    ok_is "$(row 2026-12-03 "$st")"
  done
}

# No owner is refused right after the owner exemptions, before the cadence and parked exits.
# The marker is -, or none in any case.
@test "check: a parked word with an ETA and no owner is refused as no owner" {
  local st
  for st in parked paused watching; do
    no_is alpha-1 "no owner" owner-required "$(row "$FUT" "$st" -)"
  done
}

@test "check: a cadence row with no owner is refused as no owner" {
  no_is alpha-1 "no owner" owner-required "$(row daily running -)"
  no_is alpha-1 "no owner" owner-required "$(row every-3h watching none)"
}

@test "check: the no-owner marker is - or none in any case" {
  local own
  for own in - none None NONE nOnE; do
    no_is alpha-1 "no owner" owner-required "$(row "$FUT" parked "$own")"
  done
  ok_is "$(row "$FUT" parked nonesuch)"
  ok_is "$(row "$FUT" parked --)"
}

@test "check: a parked row with an owner still passes" {
  ok_is "$(row "$FUT" parked crew-a)"
}

@test "check: a parked row with no owner and no ETA names no owner first" {
  no_is alpha-1 "no owner" owner-required "$(row - parked -)"
  printf '%s\n' "$(row - parked -)" >"$ST"
  sr 65 check --file "$ST"
  [ "$output" = "$(printf 'refused alpha-1: no owner (owner-required)\nchecked 1 rows, 1 refused')" ]
}

@test "check: a working row with no owner is refused once, as no owner" {
  no_is alpha-1 "no owner" owner-required "$(row "$FUT" working -)"
}

@test "check: a row the human owns is still exempt, parked or not" {
  ok_is "$(row "$FUT" parked Robin)"
  ok_is "$(row - parked robin)"
}

@test "check: the owner exemptions run before the no-owner rule" {
  ok_is "$(row "$FUT" waiting-on-robin -)"
  ok_is "$(row - waiting-on-robin -)"
  ok_is "$(row "$FUT" "waiting-on-robin parked" none)"
  ok_is "$(row - working - alpha-1 "Robin decides the order")"
}

@test "check: a cadence needs no ETA, and the status is read in any case" {
  ok_is "$(row daily RUNNING)"
  ok_is "$(row every-3h Watching)"
}

@test "check: the cadence shape is daily or every- and one word, in lower case" {
  local eta
  for eta in every- every-a-b Daily EVERY-1h every-90m-x xevery-1h; do
    no_is alpha-1 "no ETA" eta-required "$(row "$eta" running)"
  done
}

@test "check: the blocker word is blocked-on-X or parked-X as a whole, in lower case" {
  local eta
  for eta in Blocked-On-X blocked-on- parked- xblocked-on-y blocked-on-y/z blocked-y parked blocked-on-y!; do
    no_is alpha-1 "blocked with no stated blocker" blocked-needs-blocker "$(row "$eta" blocked)"
  done
  ok_is "$(row parked-y blocked)"
  ok_is "$(row blocked-on-y blocked)"
}

@test "check: a blocked row with an ETA instead of a blocker word is held to the ETA" {
  ok_is "$(row "$FUT" blocked)"
  no_is alpha-1 "ETA 2026-12-04T04:00Z is past" eta-not-past "$(row "$PST" blocked)"
}

@test "check: a date-only ETA means 23:59 UTC of that day, and the clock is CK_NOW" {
  local eta=2026-12-04 t0=$((D0 + 33 * DAY + 23 * H + 59 * 60))
  export CK_NOW=$((t0 - 1))
  ok_is "$(row "$eta" working)"
  export CK_NOW=$t0
  ok_is "$(row "$eta" working)"
  export CK_NOW=$((t0 + 1))
  no_is alpha-1 "ETA 2026-12-04T23:59Z is past" eta-not-past "$(row "$eta" working)"
}

@test "check: an ETA equal to now is not past, one second later it is" {
  local eta=2026-12-04T07:00Z
  export CK_NOW=$((NOW - 1))
  ok_is "$(row "$eta" working)"
  export CK_NOW=$NOW
  ok_is "$(row "$eta" working)"
  export CK_NOW=$((NOW + 1))
  no_is alpha-1 "ETA 2026-12-04T07:00Z is past" eta-not-past "$(row "$eta" working)"
}

@test "check: approved and green with an ETA equal to now are accepted, one second later refused" {
  export CK_NOW=$NOW
  ok_is "$(row 2026-12-04T07:00Z approved)"
  ok_is "$(row 2026-12-04T07:00Z green)"
  export CK_NOW=$((NOW + 1))
  no_is alpha-1 "approved with a past ETA 2026-12-04T07:00Z" done-needs-eta "$(row 2026-12-04T07:00Z approved)"
}

@test "check: a slot that looks like a time but is not one is no ETA" {
  local eta
  for eta in 2026-13-45T25:61Z 2026-02-30 2026-12-05T24:00Z 2026-12-05T12:00:00Z 2026-12-05T12:00 2026-12-05t12:00Z 26-12-05; do
    no_is alpha-1 "no ETA" eta-required "$(row "$eta" working)"
  done
}

@test "check: month 13 and February 29 of a common year are no ETA, February 29 of a leap year is one" {
  local eta
  for eta in 2026-13-01 2026-13-01T12:00Z 2027-02-29 2027-02-29T12:00Z 2100-02-29; do
    no_is alpha-1 "no ETA" eta-required "$(row "$eta" working)"
  done
  ok_is "$(row 2027-12-31 working)"
  ok_is "$(row 2028-02-29 working)"
  ok_is "$(row 2028-02-29T12:00Z working)"
}

@test "check: status words are read in any case" {
  no_is alpha-1 "no ETA" eta-required "$(row later Working)"
  ok_is "$(row later LANDED)"
  no_is alpha-1 "parked with no ETA" parked-needs-eta "$(row later PARKED)"
  no_is alpha-1 "blocked with no stated blocker" blocked-needs-blocker "$(row later Blocked)"
}

@test "check: title, link and private between status and next= are not part of the status" {
  local ln
  for ln in \
    'alpha:p@1 alpha blocked-on-upstream-reply blocked private=1 next=x' \
    'alpha:p@1 alpha blocked-on-upstream-reply blocked title="t" link=r#1 private=1 next=x' \
    'alpha:p@1 alpha blocked-on-upstream-reply blocked title="two words, more" link=r#1 private=1 next=x'; do
    ok_is "$ln"
  done
  no_is alpha:p@1 "blocked with no stated blocker" blocked-needs-blocker 'alpha:p@1 alpha - blocked private=1 next=x'
  no_is alpha:p@1 "blocked with no stated blocker" blocked-needs-blocker 'alpha:p@1 alpha - blocked title="a b" link=r#1 private=1 next=x'
}

@test "check: the first flag wins, and a row that breaks two rules is refused once" {
  no_is alpha-1 "no owner" owner-required "$(row - working -)"
  no_is alpha-1 "no owner" owner-required "$(row "$PST" working none)"
}

# ==== check LINE: the owner exemption =============================================================

@test "check: the owner is the human in any case, and a status that names the human is exempt" {
  local o
  for o in robin Robin ROBIN rObIn; do
    ok_is "$(row - working "$o")"
  done
  for o in waiting-on-robin Waiting-On-ROBIN robin-decides; do
    ok_is "$(row - "$o")"
  done
  ok_is "$(row - waiting-on-robin -)"
}

@test "check: a row whose next text says the human runs, reruns, types, says, decides or stores is exempt" {
  local v
  for v in re-runs reruns re-run rerun runs run types says decides stores; do
    ok_is "$(row - ready crew-a alpha-1 "Robin $v the thing")"
  done
  ok_is "$(row - ready crew-a alpha-1 "then Robin runs go.sh and Robin stores it")"
}

@test "check: a next text that only looks like the human's step is not exempt" {
  local n
  for n in "Robin walks home" "Robin runsx" "Robinson runs it" "ARobin runs it" "robin runs it" "Robin" "Robin  runs it"; do
    no_is alpha-1 "no ETA" eta-required "$(row - ready crew-a alpha-1 "$n")"
  done
}

@test "check: only the next text counts for the fallback, not the title" {
  no_is alpha-1 "no ETA" eta-required 'alpha-1 crew-a - ready title="Robin runs it" link=r#1 next=go'
  ok_is 'alpha-1 crew-a - ready title="t" link=r#1 next=go. Robin decides'
}

@test "check: with staterow.human unset the owner exemption is off" {
  rm -f "$HOME/.claude/crewkit.md"
  no_is alpha-1 "no ETA" eta-required "$(row - working robin)"
  no_is alpha-1 "no ETA" eta-required "$(row - waiting-on-robin)"
  no_is alpha-1 "no ETA" eta-required "$(row - ready crew-a alpha-1 "Robin re-runs it")"
  ok_is "$(row "$FUT" working robin)"
}

@test "check: an empty staterow.human counts as unset" {
  user_setting "staterow.human:"
  no_is alpha-1 "no ETA" eta-required "$(row - working robin)"
}

@test "check: the exemption uses the configured name, hyphens and all" {
  user_setting "staterow.human:Ana-Maria"
  ok_is "$(row - working ana-maria)"
  ok_is "$(row - waiting-on-ana-maria)"
  ok_is "$(row - ready crew-a alpha-1 "Ana-Maria says go")"
  no_is alpha-1 "no ETA" eta-required "$(row - working robin)"
  no_is alpha-1 "no ETA" eta-required "$(row - working ana)"
}

@test "check: the name inside a longer status word is not a signal" {
  user_setting "staterow.human:Al"
  local s
  for s in stalled talking royal halo parked-alto al2 2al x_al; do
    no_is alpha-1 "no ETA" eta-required "$(row - "$s")"
  done
  no_is alpha-1 "no ETA" eta-required "$(row - 'asked al_x')"
}

@test "check: the name as a whole word in the status is a signal, in any case" {
  user_setting "staterow.human:Al"
  local s
  for s in al waiting-on-al al-decides AL Waiting-On-Al; do
    ok_is "$(row - "$s")"
  done
  ok_is "$(row - 'blocked by al.')"
}

@test "check: a hyphenated name is a whole word only with its hyphens" {
  user_setting "staterow.human:Ana-Maria"
  no_is alpha-1 "no ETA" eta-required "$(row - waiting-on-ana-mariah)"
  ok_is "$(row - waiting-on-ana-maria)"
  ok_is "$(row - ana-maria-says)"
}

# ==== check LINE: no key text but a safe key is printed ===========================================

@test "check: a key that is not a safe token prints as - and its text is never echoed" {
  local k
  for k in 'k$(id)' 'k`id`' "k'q" 'k"q' 'k;x' 'k|x' 'k&x' 'k<x>' 'k*' 'k/x' 'k\x' 'k!' 'k=v' $'k\e[31m' $'k\303\251' -lead .lead _lead "$(rep a 81)"; do
    sr 65 check "$k crew-a - working title=\"t\" next=x"
    if [ "$output" != 'refused -: no ETA (eta-required)' ]; then
      printf 'key [%s] got [%s]\n' "$k" "$output" >&2
      return 1
    fi
    [ -z "$stderr" ]
  done
}

@test "check: a safe key is printed whole, up to 80 characters" {
  local k
  for k in alpha:t1@1 a#2 A.b_c-d 0x "$(rep a 80)"; do
    no_is "$k" "no ETA" eta-required "$k crew-a - working next=x"
  done
}

@test "check: nothing but the key is echoed and nothing in the row is run" {
  local ev='$(touch '"$PWN"')'
  sr 65 check 'k1 crew-a - working title="'"$ev"' `touch '"$PWN"'`" link='"$ev"' private=1 next='"$ev"'; echo ZZMARK'
  [ "$output" = 'refused k1: no ETA (eta-required)' ]
  [[ $output$stderr != *ZZMARK* ]]
  [ ! -e "$PWN" ]
  sr 65 check 'k2 '"$ev"' - working next=x'
  [ "$output" = 'refused k2: no ETA (eta-required)' ]
  [ ! -e "$PWN" ]
}

@test "check: the unparseable-row answer never echoes the row" {
  sr 65 check 'ZZMARK $(touch '"$PWN"')'
  [[ $output$stderr != *ZZMARK* ]]
  [ ! -e "$PWN" ]
}

# ==== check --file ================================================================================

@test "check --file: one refused line per refused row in file order, then the count, exit 65" {
  state "$(row "$FUT" working crew-a alpha-1)" \
    "$(row - working crew-a beta-2)" \
    "$(row "$PST" working crew-a gamma-3)" \
    "$(row - waiting-on-robin crew-a delta-4)"
  sr 65 check --file "$ST"
  [ "$output" = $'refused beta-2: no ETA (eta-required)\nrefused gamma-3: ETA 2026-12-04T04:00Z is past (eta-not-past)\nchecked 4 rows, 2 refused' ]
  [ -z "$stderr" ]
}

@test "check --file: all rows ok prints only the count, exit 0" {
  state "$(row "$FUT" working crew-a alpha-1)" "$(row - waiting-on-robin crew-a beta-2)"
  sr 0 check --file "$ST"
  [ "$output" = 'checked 2 rows, 0 refused' ]
  [ -z "$stderr" ]
}

@test "check --file: an empty file is zero rows, exit 0" {
  : > "$ST"
  sr 0 check --file "$ST"
  [ "$output" = 'checked 0 rows, 0 refused' ]
}

@test "check --file: blank lines and # lines are not rows, and a last line with no newline is" {
  {
    printf '# a comment\n\n   \n'
    printf '%s\n' "$(row "$FUT" working crew-a alpha-1)"
    printf '%s' "$(row - working crew-a beta-2)"
  } > "$ST"
  sr 65 check --file "$ST"
  [ "$output" = $'refused file: no final newline (final-newline)\nrefused beta-2: no ETA (eta-required)\nchecked 2 rows, 2 refused' ]
}

@test "check --file: only the first row of a key counts" {
  state "$(row - working crew-a alpha-1)" \
    "$(row - working crew-a alpha-1)" \
    "$(row "$FUT" working crew-a beta-2)" \
    "$(row - working crew-a beta-2)"
  sr 65 check --file "$ST"
  [ "$output" = $'refused alpha-1: no ETA (eta-required)\nchecked 2 rows, 1 refused' ]
}

@test "check --file: a later bad row of a key is never looked at when the first is good" {
  state "$(row "$FUT" working crew-a alpha-1)" "$(row - working crew-a alpha-1)"
  sr 0 check --file "$ST"
  [ "$output" = 'checked 1 rows, 0 refused' ]
}

@test "check --file: a line that is not a row is refused by its line number and counted" {
  state "$(row "$FUT" working crew-a alpha-1)" 'only-two tokens' '# note' "$(row "$FUT" working crew-a beta-2)" 'x y z'
  sr 65 check --file "$ST"
  local w="row not parseable: want '<key> <owner> <eta> <status> next=<text>' (row-grammar)"
  [ "$output" = "refused line-2: $w"$'\n'"refused line-5: $w"$'\n''checked 4 rows, 2 refused' ]
}

@test "check --file: the same exemptions and clock as check LINE" {
  state "$(row - working robin crew-b)" "$(row daily running crew-a crew-c)" "$(row blocked-on-peer blocked crew-a crew-d)" \
    "$(row - ready crew-a crew-e "Robin decides")" "$(row 2026-12-04T07:00Z working crew-a crew-f)"
  sr 0 check --file "$ST"
  [ "$output" = 'checked 5 rows, 0 refused' ]
}

@test "check --file: an unsafe key prints as - and no row text is echoed" {
  state 'k$(id) crew-a - working title="ZZMARK" next=x' "$(row "$FUT" working crew-a alpha-1)"
  sr 65 check --file "$ST"
  [ "$output" = $'refused -: no ETA (eta-required)\nchecked 2 rows, 1 refused' ]
  [[ $output != *ZZMARK* ]]
}

@test "check --file: a file that is missing, a directory or unreadable is 65 with a message on stderr" {
  sr 65 check --file "$BATS_TEST_TMPDIR/none.md"
  [ -z "$output" ]
  [[ $stderr == *"cannot read"* ]]
  mkdir "$BATS_TEST_TMPDIR/adir"
  sr 65 check --file "$BATS_TEST_TMPDIR/adir"
  [ -z "$output" ]
  [[ $stderr == *"cannot read"* ]]
  [ "$(id -u)" -ne 0 ] || skip "root reads any file"
  state "$(row "$FUT" working)"
  chmod 000 "$ST"
  sr 65 check --file "$ST"
  [ -z "$output" ]
  [[ $stderr == *"cannot read"* ]]
}

# ==== check --file: glued rows and the final newline =============================================

@test "check --file: two rows glued with a space are refused by line number and both ids" {
  state "$(row "$FUT" working crew-a gamma:c@3 x)" \
    "$(row "$FUT" working crew-a alpha:a@1 x) $(row "$FUT" working crew-a beta:b@2 y)"
  sr 65 check --file "$ST"
  [ "$output" = $'refused line-2: two row ids on one line, alpha:a@1 and beta:b@2 (glued-row)\nchecked 2 rows, 1 refused' ]
  [ -z "$stderr" ]
}

@test "check --file: two rows glued with no space are refused, the second id carries the word before it" {
  state "$(row "$FUT" working crew-a alpha:a@1 x)$(row "$FUT" working crew-a beta:b@2 y)"
  sr 65 check --file "$ST"
  [ "$output" = $'refused line-1: two row ids on one line, alpha:a@1 and xbeta:b@2 (glued-row)\nchecked 1 rows, 1 refused' ]
  [ -z "$stderr" ]
}

@test "check --file: a glued line is refused even when its key repeats an earlier row" {
  state "$(row "$FUT" working crew-a alpha:a@1 x)" \
    "$(row "$FUT" working crew-a alpha:a@1 x) $(row "$FUT" working crew-a beta:b@2 y)"
  sr 65 check --file "$ST"
  [ "$output" = $'refused line-2: two row ids on one line, alpha:a@1 and beta:b@2 (glued-row)\nchecked 1 rows, 1 refused' ]
  [ -z "$stderr" ]
}

@test "check --file: a glued line whose first row is refused shows the glue first, then the row" {
  state "$(row - working crew-a alpha:a@1 x) $(row "$FUT" working crew-a beta:b@2 y)"
  sr 65 check --file "$ST"
  [ "$output" = $'refused line-1: two row ids on one line, alpha:a@1 and beta:b@2 (glued-row)\nrefused alpha:a@1: no ETA (eta-required)\nchecked 1 rows, 2 refused' ]
  [ -z "$stderr" ]
}

@test "check --file: a key with # in the item is a row id" {
  state "$(row "$FUT" working crew-a alpha:a@1 x) $(row "$FUT" working crew-a beta:#12-fix@0123abcd y)"
  sr 65 check --file "$ST"
  [ "$output" = $'refused line-1: two row ids on one line, alpha:a@1 and beta:#12-fix@0123abcd (glued-row)\nchecked 1 rows, 1 refused' ]
  [ -z "$stderr" ]
}

@test "check --file: a glued id longer than 80 characters prints as -" {
  state "$(row "$FUT" working crew-a alpha:a@1 x) $(row "$FUT" working crew-a "beta:$(rep b 80)@2" y)"
  sr 65 check --file "$ST"
  [ "$output" = $'refused line-1: two row ids on one line, alpha:a@1 and - (glued-row)\nchecked 1 rows, 1 refused' ]
  [[ $output != *bbbbbbbbbb* ]]
  [ -z "$stderr" ]
}

@test "check --file: no final newline after a row is refused first, and the row is still checked" {
  printf '%s' "$(row "$FUT" working crew-a alpha:a@1 x)" > "$ST"
  sr 65 check --file "$ST"
  [ "$output" = $'refused file: no final newline (final-newline)\nchecked 1 rows, 1 refused' ]
  [[ $output != *"$ST"* ]]
  [ -z "$stderr" ]
}

@test "check --file: no final newline after a # line is refused too" {
  {
    printf '%s\n' "$(row "$FUT" working crew-a alpha:a@1 x)"
    printf '%s' '# end'
  } > "$ST"
  sr 65 check --file "$ST"
  [ "$output" = $'refused file: no final newline (final-newline)\nchecked 1 rows, 1 refused' ]
  [ -z "$stderr" ]
}

@test "check --file: an id in the next text with no owner token and space after it is not a glue" {
  state "$(row "$FUT" working crew-a alpha:a@1 'see delta:d@4')" \
    "$(row "$FUT" working crew-a beta:b@2 'ask delta:d@4 now')" \
    "$(row "$FUT" working crew-a gamma:c@3 'delta:d@4')"
  sr 0 check --file "$ST"
  [ "$output" = 'checked 3 rows, 0 refused' ]
  [ -z "$stderr" ]
}

@test "check --file: two ids on a # line are not a glue" {
  state '# alpha:a@1 crew-a x beta:b@2 crew-a y' "$(row "$FUT" working crew-a gamma:c@3 x)"
  sr 0 check --file "$ST"
  [ "$output" = 'checked 1 rows, 0 refused' ]
  [ -z "$stderr" ]
}

@test "check --file: a file that ends in a newline gets no final-newline line" {
  state "$(row "$FUT" working crew-a alpha:a@1 x)" "$(row "$FUT" working crew-a beta:b@2 y)"
  sr 0 check --file "$ST"
  [ "$output" = 'checked 2 rows, 0 refused' ]
  [ -z "$stderr" ]
}

@test "check --file: known limit: an id in the next text followed by two more words reads as a glue" {
  state "$(row "$FUT" working crew-a alpha:a@1 'see delta:d@4 for review')"
  sr 65 check --file "$ST"
  [ "$output" = $'refused line-1: two row ids on one line, alpha:a@1 and delta:d@4 (glued-row)\nchecked 1 rows, 1 refused' ]
  [ -z "$stderr" ]
}

@test "check --file: known limit: an id in the title followed by two more words reads as a glue" {
  printf 'alpha:a@1 crew-a %s working title="see x:y@2 for it" link=r#1 next=z\n' "$FUT" > "$ST"
  sr 65 check --file "$ST"
  [ "$output" = $'refused line-1: two row ids on one line, alpha:a@1 and x:y@2 (glued-row)\nchecked 1 rows, 1 refused' ]
  [ -z "$stderr" ]
}

@test "check --file: an unsafe first key in a glued line prints as - and its text is never echoed" {
  state 'k$(id) crew-a 2026-12-05T12:00Z working title="ZZMARK" link=r#1 next=x beta:b@2 crew-a 2026-12-05T12:00Z working next=y'
  sr 65 check --file "$ST"
  [ "$output" = $'refused line-1: two row ids on one line, - and beta:b@2 (glued-row)\nchecked 1 rows, 1 refused' ]
  [[ $output != *ZZMARK* ]]
  [ -z "$stderr" ]
}

# ==== waits: the listing ==========================================================================

@test "waits: an old ETA on a row waiting on the human is listed with its age in days" {
  state "$(row "$(ago 72)" waiting-on-robin crew-a alpha-1)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 48h: alpha-1 3d' ]
  [ -z "$stderr" ]
}

@test "waits: the 48 hour line: 47, 48 and 48h59m are not listed, 49h is" {
  local m
  for m in 47h 48h 48h59m; do
    case $m in 47h) state "$(row "$(ago 47)" waiting-on-robin)" ;; 48h) state "$(row "$(ago 48)" waiting-on-robin)" ;; *) state "$(row "$(agom 2939)" waiting-on-robin)" ;; esac
    sr 0 waits "$ST"
    if [ -n "$output" ]; then
      printf '%s listed: [%s]\n' "$m" "$output" >&2
      return 1
    fi
  done
  state "$(row "$(ago 49)" waiting-on-robin)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 48h: alpha-1 2d' ]
}

@test "waits: a future ETA is not old" {
  state "$(row 2026-12-20T00:00Z waiting-on-robin)"
  sr 0 waits "$ST"
  [ -z "$output" ]
  [ -z "$stderr" ]
}

@test "waits: rows owned by the human count too" {
  state "$(row "$(ago 100)" todo robin)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 48h: alpha-1 4d' ]
}

@test "waits: another owner's past ETA is the check's job, not this list's" {
  state "$(row "$(ago 500)" building crew-b)"
  sr 0 waits "$ST"
  [ -z "$output" ]
}

@test "waits: next-text-only fallback rows are not listed" {
  state "$(row "$(ago 500)" ready crew-a alpha-1 "Robin re-runs go.sh")"
  sr 0 waits "$ST"
  [ -z "$output" ]
}

@test "waits: the owner and status match in any case" {
  state "$(row "$(ago 100)" todo ROBIN alpha-1)" "$(row "$(ago 100)" Waiting-On-ROBIN crew-a beta-2)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 2 older than 48h: alpha-1 4d, beta-2 4d' ]
}

@test "waits: a row with no ISO ETA ages from its first-seen stamp" {
  state "$(row on-robin waiting-on-robin crew-a alpha-1)"
  seed alpha-1 "$(ago 96)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 48h: alpha-1 4d' ]
  seed alpha-1 "$(ago 10)"
  sr 0 waits "$ST"
  [ -z "$output" ]
  seed beta-2 "$(ago 96)"
  sr 0 waits "$ST"
  [ -z "$output" ]
}

@test "waits: a row with no ISO ETA and no first-seen file has nothing to age" {
  state "$(row on-robin waiting-on-robin crew-a alpha-1)"
  sr 0 waits "$ST"
  [ -z "$output" ]
}

@test "waits: the ISO ETA wins over the first-seen stamp, both ways" {
  state "$(row 2026-12-20T00:00Z waiting-on-robin crew-a alpha-1)" "$(row "$(ago 96)" waiting-on-robin crew-a beta-2)"
  seed alpha-1 "$(ago 900)" beta-2 "$(ago 1)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 48h: beta-2 4d' ]
}

@test "waits: a date-only ETA ages from 23:59 UTC of that day" {
  state "$(row 2026-12-01 waiting-on-robin crew-a alpha-1)" "$(row 2026-12-02 waiting-on-robin crew-a beta-2)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 48h: alpha-1 2d' ]
}

@test "waits: oldest first" {
  state "$(row "$(ago 60)" waiting-on-robin crew-a alpha-1)" "$(row "$(ago 900)" waiting-on-robin crew-a beta-2)" "$(row "$(ago 100)" waiting-on-robin crew-a gamma-3)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 3 older than 48h: beta-2 37d, gamma-3 4d, alpha-1 2d' ]
}

@test "waits: rows of the same whole hours keep the file order" {
  state "$(row "$(agom 6030)" waiting-on-robin crew-a alpha-1)" "$(row "$(ago 100)" waiting-on-robin crew-a beta-2)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 2 older than 48h: alpha-1 4d, beta-2 4d' ]
  state "$(row "$(ago 100)" waiting-on-robin crew-a beta-2)" "$(row "$(agom 6030)" waiting-on-robin crew-a alpha-1)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 2 older than 48h: beta-2 4d, alpha-1 4d' ]
}

@test "waits: the exemption in check is not changed by the listing" {
  ok_is "$(row "$(ago 900)" waiting-on-robin)"
  ok_is "$(row "$(ago 900)" todo robin)"
}

# ==== waits: the owner-question slot ==============================================================

@test "waits: a slot blocked-on-<human>-N with status blocked ages from first-seen" {
  state "$(row blocked-on-robin-213 blocked crew-a alpha-1)"
  seed alpha-1 "$(ago 60)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 48h: alpha-1 2d' ]
}

@test "waits: a status blocked-on-<human> with a slot word is listed" {
  state "$(row blocked-on-robin-213 blocked-on-robin crew-a alpha-1)"
  seed alpha-1 "$(ago 60)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 48h: alpha-1 2d' ]
}

@test "waits: a parked-on-<human> slot is listed" {
  state "$(row parked-on-robin blocked crew-a alpha-1)"
  seed alpha-1 "$(ago 60)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 48h: alpha-1 2d' ]
}

@test "waits: other blockers are not listed" {
  local slot
  for slot in blocked-on-162 blocked-on-gate-packet parked-cut-over; do
    state "$(row "$slot" blocked crew-a alpha-1)"
    seed alpha-1 "$(ago 900)"
    sr 0 waits "$ST"
    if [ -n "$output" ]; then
      printf 'slot %s listed: [%s]\n' "$slot" "$output" >&2
      return 1
    fi
  done
}

@test "waits: the slot pattern is pinned, negative cases" {
  local slot
  for slot in blocked-on-robinna xblocked-on-robin blocked-on-162-robin parked-on-robinna blocked-robinna blocked-on--robin blocked-onrobin; do
    state "$(row "$slot" blocked crew-a alpha-1)"
    seed alpha-1 "$(ago 60)"
    sr 0 waits "$ST"
    if [ -n "$output" ]; then
      printf 'slot %s listed: [%s]\n' "$slot" "$output" >&2
      return 1
    fi
  done
}

@test "waits: the slot pattern is pinned, positive cases, in any case" {
  local slot
  for slot in Blocked-On-Robin-213 blocked-on-robin parked-on-robin-x parked-robin parked-robin-x blocked-robin BLOCKED-ON-ROBIN; do
    state "$(row "$slot" blocked crew-a alpha-1)"
    seed alpha-1 "$(ago 60)"
    sr 0 waits "$ST"
    if [ "$output" != 'owner-waits: 1 older than 48h: alpha-1 2d' ]; then
      printf 'slot %s got [%s]\n' "$slot" "$output" >&2
      return 1
    fi
  done
}

@test "waits: the slot pattern holds for a hyphenated name" {
  user_setting "staterow.human:Ana-Maria"
  local slot
  for slot in blocked-on-ana-maria blocked-on-ana-maria-7 parked-ana-maria; do
    state "$(row "$slot" blocked crew-a alpha-1)"
    seed alpha-1 "$(ago 60)"
    sr 0 waits "$ST"
    [ "$output" = 'owner-waits: 1 older than 48h: alpha-1 2d' ]
  done
  for slot in blocked-on-ana blocked-on-ana-mariana blocked-on-maria blocked-on-7-ana-maria; do
    state "$(row "$slot" blocked crew-a alpha-1)"
    sr 0 waits "$ST"
    [ -z "$output" ]
  done
}

@test "waits: an owner-question row is not stale to check" {
  ok_is "$(row blocked-on-robin-213 blocked)"
}

@test "check: a slot blocked-<human> with no -on is refused at write time" {
  no_is alpha-1 "blocked with no stated blocker" blocked-needs-blocker "$(row blocked-robin blocked)"
}

@test "waits: a status with the name inside a longer word is not listed" {
  user_setting "staterow.human:Al"
  state "$(row "$(ago 100)" stalled crew-a alpha-1)" "$(row "$(ago 100)" waiting-on-al crew-a beta-2)" \
    "$(row "$(ago 100)" parked-alto crew-a gamma-3)" "$(row "$(ago 100)" al_x crew-a delta-4)" \
    "$(row "$(ago 100)" x_al2 crew-a eps-5)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 48h: beta-2 4d' ]
  [ -z "$stderr" ]
}

# ==== waits --record ==============================================================================

@test "waits --record: stamps the slot rows with now" {
  state "$(row blocked-on-robin-213 blocked crew-a alpha-1)"
  sr 0 waits "$ST" --record
  [ -z "$output" ]
  seen_is alpha-1 2026-12-04T07:00Z
}

@test "waits --record: new waiting keys are stamped and existing stamps are kept" {
  state "$(row on-robin waiting-on-robin crew-a alpha-1)" "$(row on-robin waiting-on-robin crew-a beta-2)"
  seed alpha-1 2026-12-01T00:00Z
  sr 0 waits "$ST" --record
  seen_is alpha-1 2026-12-01T00:00Z beta-2 2026-12-04T07:00Z
  [ "$output" = 'owner-waits: 1 older than 48h: alpha-1 3d' ]
}

@test "waits --record: a row with an ISO ETA is stamped too" {
  state "$(row "$FUT" waiting-on-robin crew-a alpha-1)"
  sr 0 waits "$ST" --record
  seen_is alpha-1 2026-12-04T07:00Z
}

@test "waits --record: keys no longer waiting are dropped and other rows are never stamped" {
  state "$(row "$FUT" building crew-a alpha-1)" "$(row - ready crew-a beta-2 "Robin runs it")"
  seed alpha-1 2026-12-01T00:00Z gone-9 2026-11-01T00:00Z
  sr 0 waits "$ST" --record
  [ -z "$output" ]
  seen_is
}

@test "waits --record: the report is made after the record, from the new stamps" {
  state "$(row on-robin waiting-on-robin crew-a alpha-1)" "$(row on-robin waiting-on-robin crew-a beta-2)"
  seed beta-2 "$(ago 96)"
  sr 0 waits "$ST" --record
  [ "$output" = 'owner-waits: 1 older than 48h: beta-2 4d' ]
  seen_is alpha-1 2026-12-04T07:00Z beta-2 "$(ago 96)"
}

@test "waits --record: the file lists keys in byte order and the option may come first" {
  state "$(row on-robin waiting-on-robin crew-a beta-2)" "$(row on-robin waiting-on-robin crew-a Alpha-1)" "$(row on-robin waiting-on-robin crew-a alpha-3)"
  sr 0 waits --record "$ST"
  seen_is Alpha-1 2026-12-04T07:00Z alpha-3 2026-12-04T07:00Z beta-2 2026-12-04T07:00Z
}

@test "waits --record: creates the directory 700 and the file 600, empty when nothing waits" {
  state "$(row "$FUT" building crew-a alpha-1)"
  [ ! -e "$SD" ]
  sr 0 waits "$ST" --record
  [ "$(mode "$SD")" = 700 ]
  [ "$(mode "$FS")" = 600 ]
  [ -f "$FS" ]
  [ ! -s "$FS" ]
}

@test "waits --record: a first-seen file with loose modes is rewritten 600" {
  state "$(row on-robin waiting-on-robin crew-a alpha-1)"
  seed alpha-1 2026-12-01T00:00Z
  chmod 644 "$FS"
  sr 0 waits "$ST" --record
  [ "$(mode "$FS")" = 600 ]
}

@test "waits --record: a line of the first-seen file that is not key TAB stamp is ignored and dropped" {
  state "$(row on-robin waiting-on-robin crew-a alpha-1)" "$(row on-robin waiting-on-robin crew-a beta-2)"
  mkdir -p "$SD"
  chmod 700 "$SD"
  printf '%s\t%s\n' alpha-1 2026-12-01T00:00Z beta-2 yesterday > "$FS"
  printf 'garbage line\nalpha-1 2026-12-02T00:00Z\n\t2026-12-01T00:00Z\n' >> "$FS"
  chmod 600 "$FS"
  sr 0 waits "$ST" --record
  seen_is alpha-1 2026-12-01T00:00Z beta-2 2026-12-04T07:00Z
}

@test "waits --record: an unsafe key is recorded like any other and never printed" {
  state 'k$(id) crew-a on-robin waiting-on-robin next=x'
  seed 'k$(id)' "$(ago 96)"
  sr 0 waits "$ST" --record
  [ "$output" = 'owner-waits: 1 older than 48h: - 4d' ]
  seen_is 'k$(id)' "$(ago 96)"
}

@test "waits: without --record the first-seen file is only read, never created or changed" {
  state "$(row on-robin waiting-on-robin crew-a alpha-1)"
  sr 0 waits "$ST"
  [ ! -e "$SD" ]
  [ ! -e "$HOME/.local/state/crewkit/staterow" ]
  seed gone-9 2026-11-01T00:00Z
  cp "$FS" "$BATS_TEST_TMPDIR/before.tsv"
  sr 0 waits "$ST"
  cmp -s "$FS" "$BATS_TEST_TMPDIR/before.tsv"
}

# ==== waits: the line and the file ================================================================

@test "waits: the line names key and age in days only, once past 48h" {
  state "$(row "$(ago 900)" waiting-on-robin crew-a beta-2)" "$(row "$(ago 49)" waiting-on-robin crew-a alpha-1)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 2 older than 48h: beta-2 37d, alpha-1 2d' ]
}

@test "waits: nothing to list prints nothing, exit 0" {
  state "$(row "$FUT" working crew-a alpha-1)"
  sr 0 waits "$ST"
  [ -z "$output" ]
  [ -z "$stderr" ]
}

@test "waits: blank lines, comments, lines that are not rows and repeated keys are skipped, the first row of a key counts" {
  state '# note' '' 'only-two tokens' \
    "$(row "$(ago 100)" waiting-on-robin crew-a alpha-1)" \
    "$(row "$(ago 1)" waiting-on-robin crew-a alpha-1)" \
    "$(row "$(ago 1)" waiting-on-robin crew-a beta-2)" \
    "$(row "$(ago 900)" waiting-on-robin crew-a beta-2)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 48h: alpha-1 4d' ]
}

@test "waits: an unsafe key prints as - and no row text is echoed" {
  state 'k$(id) crew-a '"$(ago 100)"' waiting-on-robin title="ZZMARK" next=x'
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 48h: - 4d' ]
  [[ $output != *ZZMARK* ]]
  [ ! -e "$PWN" ]
}

@test "waits: a safe key with colon and at-sign is printed whole" {
  state "$(row "$(ago 100)" waiting-on-robin crew-a alpha:t1@1)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 48h: alpha:t1@1 4d' ]
}

@test "waits: a state file that is missing, a directory or unreadable is 65" {
  sr 65 waits "$BATS_TEST_TMPDIR/none.md"
  [ -z "$output" ]
  [[ $stderr == *"cannot read"* ]]
  mkdir "$BATS_TEST_TMPDIR/adir"
  sr 65 waits "$BATS_TEST_TMPDIR/adir"
  [[ $stderr == *"cannot read"* ]]
  [ "$(id -u)" -ne 0 ] || skip "root reads any file"
  state "$(row "$FUT" working)"
  chmod 000 "$ST"
  sr 65 waits "$ST"
  [[ $stderr == *"cannot read"* ]]
}

@test "waits --record: a state file that is missing writes nothing" {
  sr 65 waits "$BATS_TEST_TMPDIR/none.md" --record
  [ ! -e "$SD" ]
}

# ==== settings ====================================================================================

@test "staterow.wait_hours: the limit and the header follow it" {
  user_setting "staterow.wait_hours:72"
  state "$(row "$(ago 72)" waiting-on-robin)"
  sr 0 waits "$ST"
  [ -z "$output" ]
  state "$(row "$(ago 73)" waiting-on-robin)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 72h: alpha-1 3d' ]
}

@test "staterow.wait_hours: 1 and 720 are the ends" {
  user_setting "staterow.wait_hours:1"
  state "$(row "$(ago 1)" waiting-on-robin)"
  sr 0 waits "$ST"
  [ -z "$output" ]
  state "$(row "$(ago 2)" waiting-on-robin)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 1h: alpha-1 0d' ]
  user_setting "staterow.wait_hours:720"
  state "$(row "$(ago 720)" waiting-on-robin)"
  sr 0 waits "$ST"
  [ -z "$output" ]
  state "$(row "$(ago 721)" waiting-on-robin)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 720h: alpha-1 30d' ]
}

@test "staterow.wait_hours: an empty value is the default 48" {
  user_setting "staterow.wait_hours:"
  state "$(row "$(ago 49)" waiting-on-robin)"
  sr 0 waits "$ST"
  [ "$output" = 'owner-waits: 1 older than 48h: alpha-1 2d' ]
}

@test "staterow.wait_hours: a bad value is 78, names the key, never prints the value and writes nothing" {
  local v
  state "$(row "$(ago 100)" waiting-on-robin)"
  for v in 0 721 abc 1.5 -3 "4 8" 99999999999999999999; do
    user_setting "staterow.wait_hours:$v"
    sr 78 waits "$ST" --record
    [ -z "$output" ]
    [[ $stderr == *staterow.wait_hours* ]]
    [[ $v == 0 || $stderr != *"$v"* ]]   # the message itself holds a 0 (in 720)
    [ ! -e "$SD" ]
  done
}

@test "staterow.human: unset is 78 for waits, with the message set staterow.human" {
  rm -f "$HOME/.claude/crewkit.md"
  state "$(row "$(ago 100)" waiting-on-robin)"
  sr 78 waits "$ST"
  [ -z "$output" ]
  [[ $stderr == *"set staterow.human"* ]]
  user_setting "staterow.human:"
  sr 78 waits "$ST" --record
  [[ $stderr == *"set staterow.human"* ]]
  [ ! -e "$SD" ]
}

@test "staterow.human: a bad value is 78 for waits and check, names the key and never prints the value" {
  local v
  state "$(row "$FUT" working)"
  for v in 1robin -robin "ro bin" robin_x ro.bin 'ro$(id)' "$(rep a 41)" é; do
    user_setting "staterow.human:$v"
    sr 78 waits "$ST"
    [ -z "$output" ]
    [[ $stderr == *staterow.human* ]]
    [[ $stderr != *"$v"* ]]
    sr 78 check "$(row "$FUT" working)"
    [ -z "$output" ]
    [[ $stderr == *staterow.human* ]]
    sr 78 check --file "$ST"
    [ -z "$output" ]
  done
}

@test "staterow.human: a letter, then letters, digits and hyphens, up to 40 characters, is good" {
  local v
  state "$(row "$FUT" working)"
  for v in R Robin robin-2 A1 "$(rep a 40)"; do
    user_setting "staterow.human:$v"
    ok_is "$(row "$FUT" working)"
    sr 0 waits "$ST"
  done
}

@test "staterow.wait_hours is not read by check" {
  user_setting "staterow.wait_hours:abc"
  ok_is "$(row "$FUT" working)"
  state "$(row "$FUT" working)"
  sr 0 check --file "$ST"
}

@test "the staterow settings are read from the user file only, never a project file" {
  local proj=$BATS_TEST_TMPDIR/proj
  mkdir -p "$proj/.git" "$proj/.claude"
  printf -- '---\nstaterow.human: Zed\nstaterow.wait_hours: 1\n---\n' > "$proj/.claude/crewkit.md"
  printf -- '---\nstaterow.human: Zed\nstaterow.wait_hours: 1\n---\n' > "$proj/.claude/crewkit.local.md"
  cd "$proj"
  ok_is "$(row - working robin)"
  no_is alpha-1 "no ETA" eta-required "$(row - working zed)"
  state "$(row "$(ago 5)" waiting-on-robin)"
  sr 0 waits "$ST"
  [ -z "$output" ]
  rm -f "$HOME/.claude/crewkit.md"
  sr 78 waits "$ST"
  [[ $stderr == *"set staterow.human"* ]]
  no_is alpha-1 "no ETA" eta-required "$(row - working zed)"
}

@test "the staterow settings are not read from the environment" {
  export CREWKIT_STATEROW_HUMAN=Zed
  export CREWKIT_STATEROW_WAIT_HOURS=1
  ok_is "$(row - working robin)"
  no_is alpha-1 "no ETA" eta-required "$(row - working zed)"
  state "$(row "$(ago 5)" waiting-on-robin)"
  sr 0 waits "$ST"
  [ -z "$output" ]
  rm -f "$HOME/.claude/crewkit.md"
  sr 78 waits "$ST"
  [[ $stderr == *"set staterow.human"* ]]
}

@test "library: crew_setting reads staterow.* only from the user file, never a project file or the environment" {
  ck_lib
  mkdir -p "$BATS_TEST_TMPDIR/proj/.git" "$BATS_TEST_TMPDIR/proj/.claude"
  printf -- '---\nstaterow.human: Zed\nstaterow.wait_hours: 5\n---\n' > "$BATS_TEST_TMPDIR/proj/.claude/crewkit.local.md"
  cd "$BATS_TEST_TMPDIR/proj"
  _CREW_FILES_FOR=''
  [ "$(crew_setting staterow.human)" = Robin ]
  [ -z "$(crew_setting staterow.wait_hours)" ]
  [ -z "$(CREWKIT_STATEROW_WAIT_HOURS=5 crew_setting staterow.wait_hours)" ]
  [ "$(CREWKIT_STATEROW_HUMAN=Zed crew_setting staterow.human)" = Robin ]
  user_setting staterow.wait_hours:70
  [ "$(crew_setting staterow.wait_hours)" = 70 ]
}

# ==== usage and order of errors ===================================================================

@test "usage: no subverb, an unknown one, and extra or missing arguments are 64 with the usage on stderr" {
  sr 64
  [ -z "$output" ]
  [[ $stderr == *"usage: crewkit staterow"* ]]
  sr 64 frobnicate
  [[ $stderr == *"usage: crewkit staterow"* ]]
  sr 64 check
  [[ $stderr == *"usage: crewkit staterow"* ]]
  sr 64 check one two
  [[ $stderr == *"usage: crewkit staterow"* ]]
  sr 64 check --file
  [[ $stderr == *"usage: crewkit staterow"* ]]
  sr 64 check --file "$ST" extra
  [[ $stderr == *"usage: crewkit staterow"* ]]
  sr 64 waits
  [[ $stderr == *"usage: crewkit staterow"* ]]
  sr 64 waits "$ST" extra
  [[ $stderr == *"usage: crewkit staterow"* ]]
  sr 64 waits "$ST" --bogus
  [[ $stderr == *"usage: crewkit staterow"* ]]
  sr 64 waits "$ST" --record --record
  [[ $stderr == *"usage: crewkit staterow"* ]]
  sr 64 waits --record
  [[ $stderr == *"usage: crewkit staterow"* ]]
}

@test "usage: errors come in the order usage, then setting, then file" {
  rm -f "$HOME/.claude/crewkit.md"
  sr 64 waits
  [[ $stderr == *"usage: crewkit staterow"* ]]
  sr 78 waits "$BATS_TEST_TMPDIR/none.md"
  [[ $stderr == *"set staterow.human"* ]]
  user_setting "staterow.human:Robin"
  sr 65 waits "$BATS_TEST_TMPDIR/none.md"
  [[ $stderr == *"cannot read"* ]]
}

@test "usage: --file is the one option of check, any other first argument is a row" {
  sr 65 check --bogus
  [ "$output" = "refused -: row not parseable: want '<key> <owner> <eta> <status> next=<text>' (row-grammar)" ]
}

# ==== paths and files that are not plain ==========================================================

@test "a relative PATH is refused 64 and is never read from the home directory" {
  local proj=$BATS_TEST_TMPDIR/projdir
  mkdir -p "$proj"
  # bin/crewkit runs the verb from $HOME, so a relative PATH would resolve there, not here.
  printf '%s\n' "$(row "$FUT" working crew-a projkey-1)" > "$proj/st.md"
  cd "$proj"
  sr 64 check --file st.md
  [ -z "$output" ]
  [[ $stderr != *st.md* ]]
  sr 64 waits st.md
  [ -z "$output" ]
  [[ $stderr != *st.md* ]]
  # The same relative name under $HOME holds rows that would be refused and listed: never read.
  printf '%s\n' "$(row - working crew-a homekey-1)" "$(row "$(ago 100)" waiting-on-robin crew-a homekey-2)" > "$HOME/st.md"
  sr 64 check --file st.md
  [ -z "$output" ]
  [[ $output$stderr != *homekey* ]]
  [[ $stderr != *st.md* ]]
  sr 64 waits st.md
  [ -z "$output" ]
  [[ $output$stderr != *homekey* ]]
  [[ $stderr != *st.md* ]]
  sr 64 waits st.md --record
  [ -z "$output" ]
  [[ $output$stderr != *homekey* ]]
  [[ $stderr != *st.md* ]]
  sr 64 waits --record st.md
  [[ $stderr != *st.md* ]]
  [ ! -e "$FS" ]
  [ ! -e "$SD" ]
}

@test "a first-seen path that is a directory is exit 1 and nothing is moved into it" {
  mkdir -p "$SD"
  chmod 700 "$SD"
  mkdir "$FS"
  state "$(row "$(ago 100)" waiting-on-robin)"
  sr 1 waits "$ST" --record
  [ -d "$FS" ]
  [ -z "$(ls -A "$FS")" ]
}

@test "a state file with a NUL byte is exit 65 with one stderr line and no shell warning" {
  printf 'alpha-1 crew-a %s working title="t\000x" link=r#1 next=x\n' "$FUT" > "$ST"
  sr 65 check --file "$ST"
  [ -n "$stderr" ]
  [ "$(printf '%s\n' "$stderr" | wc -l)" -eq 1 ]
  [[ $stderr != *"null byte"* ]]
  [[ $stderr != *warning* ]]
  sr 65 waits "$ST"
  [ -z "$output" ]
  [ -n "$stderr" ]
  [ "$(printf '%s\n' "$stderr" | wc -l)" -eq 1 ]
  [[ $stderr != *"null byte"* ]]
  [[ $stderr != *warning* ]]
}

# unreadable_is FORM...: the subverb exits 65, stdout empty, stderr one "cannot read" line without the path.
unreadable_is() {
  sr 65 "$@"
  [ -z "$output" ]
  [[ $stderr == *"cannot read"* ]]
  [[ $stderr != *zzpathmark* ]]
  [ "$(printf '%s\n' "$stderr" | wc -l)" -eq 1 ]
}

@test "a state file that cannot be read is named on stderr without its path" {
  local p=$BATS_TEST_TMPDIR/zzpathmark-state.md
  unreadable_is check --file "$p"
  unreadable_is waits "$p"
  mkdir "$p"
  unreadable_is check --file "$p"
  unreadable_is waits "$p"
  rmdir "$p"
  printf 'alpha-1 crew-a %s working title="t\000x" link=r#1 next=x\n' "$FUT" > "$p"
  unreadable_is check --file "$p"
  unreadable_is waits "$p"
  rm -f "$p"
  [ "$(id -u)" -ne 0 ] || skip "root reads any file"
  printf '%s\n' "$(row "$FUT" working)" > "$p"
  chmod 000 "$p"
  unreadable_is check --file "$p"
  unreadable_is waits "$p"
}
