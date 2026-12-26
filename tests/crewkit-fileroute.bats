#!/usr/bin/env bats
# crewkit fileroute: a single-use approval record for owner-approved scripts (libexec/ck/fileroute.sh
# and libexec/crewkit-fileroute). A script runs through `crewkit fileroute run` only when a row of
# <state_dir>/fileroute/record.jsonl names its exact bytes (sha256), is unused, and names the session
# that asks. The core functions take the session as an argument (ck_fileroute_add, ck_fileroute_run,
# ck_fileroute_list); only ck_fileroute_session_name says who is running, and its tests are their own
# group ("session_name: changes if the session pick changes"). Every refusal is exit 65, nothing
# written or run, and one stderr line that starts `crewkit: fileroute:`. herdr is the stub
# (tests/stubs/herdr); nothing here touches a real session.

# shellcheck disable=SC2016  # script and stub bodies are written with single quotes on purpose
# shellcheck disable=SC1091  # libexec/ck/*.sh is sourced from the test tree

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers

# A time limit for every test, unless the runner (the mutation runner, the Linux gate) set its own.
: "${BATS_TEST_TIMEOUT:=60}"
export BATS_TEST_TIMEOUT

SESSION=hand-a # the session a row allows
ADDER=hand-b   # the session that records the row (never the one it names)
OTHER=hand-c   # a session the row does not name
ITEM=qa-100
RELAY=relay-a  # the relays the tests configure (fileroute.relays, set in setup): no crew names here
RELAY2=relay-b
WORDS_TEXT='Approved for qa-100: run it once. zebra-quartz-marmalade'

setup() {
  ck_setup
  export TREE
  unset HERDR_PANE_ID HERDR_SESSION_NAME HERDR_SESSION
  REC=$HOME/.local/state/crewkit/fileroute/record.jsonl
  MARK=$BATS_TEST_TMPDIR/marker
  SCRIPTS=$BATS_TEST_TMPDIR/scripts
  WORDS=$BATS_TEST_TMPDIR/words
  mkdir -p "$SCRIPTS"
  printf '%s\n' "$WORDS_TEXT" > "$WORDS"
  user_setting "fileroute.relays: $RELAY, $RELAY2"
}

# fr FUNCTION ARGS...: a core function of the module in a fresh shell, the way a verb sources it.
# $status, $output (stdout) and $stderr are the function's.
fr() {
  run --separate-stderr bash -c '
    source "$TREE/lib/settings.sh"; source "$TREE/libexec/ck/common.sh"; source "$TREE/libexec/ck/herdr.sh"
    source "$TREE/libexec/ck/fileroute.sh" || exit 99
    "$@"' _ "$@"
}

# mkscript NAME BODY: a script under $SCRIPTS (a bash shebang, then BODY); its path is printed.
mkscript() {
  local f=$SCRIPTS/$1
  printf '#!/bin/bash\n%s\n' "$2" > "$f"
  printf '%s\n' "$f"
}

sha_of() {
  if command -v sha256sum > /dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# mode_of PATH: the permission bits, as octal digits (GNU stat, else BSD stat).
mode_of() { stat -c %a "$1" 2> /dev/null || stat -f %Lp "$1"; }

# add_row SCRIPT [SESSION [RELAY [ITEM [CALLER [WORDS_FILE]]]]]: ck_fileroute_add for SCRIPT's sha.
add_row() {
  # rel=${3-$RELAY}: only an unset relay defaults, so a test can pass an empty relay through
  local f=$1 sess=${2:-$SESSION} rel=${3-$RELAY} item=${4:-$ITEM} caller=${5:-$ADDER} words=${6:-$WORDS}
  fr ck_fileroute_add "$(sha_of "$f")" "$item" "$sess" "$rel" "$words" "$caller"
}
good_row() {
  add_row "$@"
  [ "$status" -eq 0 ] || { echo "add refused (status $status): $stderr"; return 1; }
}

# run_script SCRIPT CALLER ARGS...: ck_fileroute_run.
run_script() { fr ck_fileroute_run "$@"; }

# refused: the last fr call was a refusal: 65 and one stderr line `crewkit: fileroute: ...`.
refused() {
  [ "$status" -eq 65 ] || { echo "status $status, stderr: $stderr"; return 1; }
  [[ $stderr == "crewkit: fileroute: "* ]] || { echo "stderr: $stderr"; return 1; }
  [[ $stderr != *$'\n'* ]] || { echo "more than one stderr line: $stderr"; return 1; }
}

rows() { if [ -f "$REC" ]; then wc -l < "$REC" | tr -d ' '; else echo 0; fi; }
# field N ITEM: a field of the row of ITEM, as jq prints it.
field() { jq -r --arg i "$2" "select(.item == \$i) | $1" "$REC"; }

# ---- the five core refusals ----------------------------------------------------------------------

@test "an unrecorded script refuses and runs nothing" {
  local known unknown
  known=$(mkscript known "echo known > '$MARK.known'")
  unknown=$(mkscript unknown "echo ran > '$MARK'")
  good_row "$known"
  run_script "$unknown" "$SESSION"
  refused
  [ ! -e "$MARK" ]
}

@test "a script one byte different from the recorded one refuses and runs nothing" {
  local s t
  s=$(mkscript a "echo ran > '$MARK'")
  good_row "$s"
  t=$SCRIPTS/a-plus-one
  cp "$s" "$t"
  printf ' ' >> "$t"
  run_script "$t" "$SESSION"
  refused
  [ ! -e "$MARK" ]
  # the refusal did not use the row up
  [ "$(field '.used_at' "$ITEM")" = null ]
}

@test "a second run of a used row refuses and runs nothing" {
  local s
  s=$(mkscript a "echo ran >> '$MARK'")
  good_row "$s"
  run_script "$s" "$SESSION"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$MARK" | tr -d ' ')" -eq 1 ]
  run_script "$s" "$SESSION"
  refused
  [ "$(wc -l < "$MARK" | tr -d ' ')" -eq 1 ]
}

@test "another session than the row's refuses and runs nothing" {
  local s
  s=$(mkscript a "echo ran > '$MARK'")
  good_row "$s"
  run_script "$s" "$OTHER"
  refused
  [ ! -e "$MARK" ]
  # the refusal did not use the row up: the session it names can still run it
  [ "$(field '.used_at' "$ITEM")" = null ]
  run_script "$s" "$SESSION"
  [ "$status" -eq 0 ]
  [ -e "$MARK" ]
}

@test "add without owner words refuses and writes nothing: an empty words file, words that do not name the item, no words file" {
  local s
  s=$(mkscript a "echo ran > '$MARK'")
  : > "$BATS_TEST_TMPDIR/empty"
  add_row "$s" "$SESSION" "$RELAY" "$ITEM" "$ADDER" "$BATS_TEST_TMPDIR/empty"
  refused
  printf '%s\n' 'Approved for qa-999: run it once.' > "$BATS_TEST_TMPDIR/other-item"
  add_row "$s" "$SESSION" "$RELAY" "$ITEM" "$ADDER" "$BATS_TEST_TMPDIR/other-item"
  refused
  add_row "$s" "$SESSION" "$RELAY" "$ITEM" "$ADDER" "$BATS_TEST_TMPDIR/no-such-file"
  refused
  [ "$(rows)" -eq 0 ]
  # and the script it would have approved does not run
  run_script "$s" "$SESSION"
  refused
  [ ! -e "$MARK" ]
}

# ---- add ---------------------------------------------------------------------------------------------

@test "add by the session it names refuses and writes nothing" {
  local s
  s=$(mkscript a "echo ran > '$MARK'")
  add_row "$s" "$SESSION" "$RELAY" "$ITEM" "$SESSION"
  refused
  [ "$(rows)" -eq 0 ]
}

# ---- relays: only the names fileroute.relays lists (a user-only setting) -------------------------

@test "add with a relay fileroute.relays does not list refuses and writes nothing" {
  local s bad
  s=$(mkscript a "echo ran > '$MARK'")
  for bad in hand-a RELAY-A Relay-a 'relay-a ' relay-a2 relay relay-c ''; do
    add_row "$s" "$SESSION" "$bad"
    refused || { echo "relay [$bad] was not refused"; return 1; }
  done
  [ "$(rows)" -eq 0 ]
}

@test "add takes the relays fileroute.relays lists, separated by spaces or commas" {
  local a b
  a=$(mkscript a "echo a > '$MARK'")
  b=$(mkscript b "echo b > '$MARK'")
  good_row "$a" "$SESSION" "$RELAY" qa-100
  # its own words, naming its own item (the words must name the item, test 5's rule)
  printf '%s\n' 'Approved for qa-101: run it once.' > "$BATS_TEST_TMPDIR/words101"
  good_row "$b" "$SESSION" "$RELAY2" qa-101 "$ADDER" "$BATS_TEST_TMPDIR/words101"
  [ "$(rows)" -eq 2 ]
  [ "$(field '.relay' qa-100)" = "$RELAY" ]
  [ "$(field '.relay' qa-101)" = "$RELAY2" ]
}

@test "with fileroute.relays unset or empty every relay refuses, and nothing is written" {
  local s
  s=$(mkscript a "echo ran > '$MARK'")
  user_setting "fileroute.relays:"
  add_row "$s"
  refused
  [[ $stderr == *fileroute.relays* ]] || { echo "the refusal does not name fileroute.relays: $stderr"; return 1; }
  rm -f "$HOME/.claude/crewkit.md"
  add_row "$s"
  refused
  [ "$(rows)" -eq 0 ]
}

@test "fileroute.relays is read from the user file only, never a project file or the environment" {
  local proj=$BATS_TEST_TMPDIR/proj a b
  a=$(mkscript a "echo a > '$MARK'")
  b=$(mkscript b "echo b > '$MARK'")
  user_setting "fileroute.relays: $RELAY"
  mkdir -p "$proj/.git" "$proj/.claude"
  printf -- '---\nfileroute.relays: %s\n---\n' "$RELAY2" > "$proj/.claude/crewkit.md"
  printf -- '---\nfileroute.relays: %s\n---\n' "$RELAY2" > "$proj/.claude/crewkit.local.md"
  export CREWKIT_FILEROUTE_RELAYS=$RELAY2
  cd "$proj"
  add_row "$b" "$SESSION" "$RELAY2"
  refused
  good_row "$a" "$SESSION" "$RELAY"
  [ "$(rows)" -eq 1 ]
}

@test "a fileroute.relays entry that is not a plain session name is exit 78 naming the key, and writes nothing" {
  local s bad
  s=$(mkscript a "echo ran > '$MARK'")
  for bad in "$RELAY, bad/name" "$RELAY -x" "$RELAY *"; do
    user_setting "fileroute.relays: $bad"
    add_row "$s"
    [ "$status" -eq 78 ] || { echo "relays [$bad]: status $status, stderr: $stderr"; return 1; }
    [[ $stderr == *fileroute.relays* ]] || { echo "relays [$bad]: the error does not name the key: $stderr"; return 1; }
  done
  [ "$(rows)" -eq 0 ]
}

@test "add with a sha that is not 64 lowercase hex refuses and writes nothing" {
  local s good bad
  s=$(mkscript a "echo ran > '$MARK'")
  good=$(sha_of "$s")
  for bad in "${good:0:63}" "${good}0" "${good^^}" "${good:0:63}g" '' "../${good:3}" "${good:0:32} ${good:33}"; do
    fr ck_fileroute_add "$bad" "$ITEM" "$SESSION" "$RELAY" "$WORDS" "$ADDER"
    refused || { echo "sha [$bad] was not refused"; return 1; }
  done
  [ "$(rows)" -eq 0 ]
}

@test "add with a sha that is already recorded refuses and writes nothing more" {
  local s
  s=$(mkscript a "echo ran > '$MARK'")
  good_row "$s"
  [ "$(rows)" -eq 1 ]
  printf '%s\n' 'Approved for qa-101: run it once.' > "$BATS_TEST_TMPDIR/words2"
  add_row "$s" "$OTHER" "$RELAY2" qa-101 "$ADDER" "$BATS_TEST_TMPDIR/words2"
  refused
  [ "$(rows)" -eq 1 ]
}

@test "a good add writes one row: sha256, words, item, at, session, relay, added_by (the caller), used_at null" {
  local s
  s=$(mkscript a "echo ran > '$MARK'")
  good_row "$s"
  [ "$(rows)" -eq 1 ]
  jq -e --arg sha "$(sha_of "$s")" --arg w "$WORDS_TEXT" --arg i "$ITEM" --arg s "$SESSION" --arg r "$RELAY" \
    --arg by "$ADDER" '
    .sha256 == $sha and (.words | contains($w)) and .item == $i and .session == $s and .relay == $r
    and .added_by == $by
    and (.at | type == "string" and length > 0) and has("used_at") and .used_at == null' "$REC"
}

# ---- run ---------------------------------------------------------------------------------------------

@test "a good run: once, with its args, its exit code passed through, the row used before the script starts" {
  local s
  # The script reads the record itself: its row must already be used when it starts.
  s=$(mkscript a "if jq -e -s 'map(select(.item == \"$ITEM\"))[0].used_at != null' '$REC' > /dev/null; then echo \"used \$*\" >> '$MARK'; else echo \"not used \$*\" >> '$MARK'; fi
exit 7")
  good_row "$s"
  [ "$(field '.used_at' "$ITEM")" = null ]
  run_script "$s" "$SESSION" one 'two words'
  [ "$status" -eq 7 ]
  [ "$(cat "$MARK")" = "used one two words" ]
  [ "$(field '.used_at | type' "$ITEM")" = string ]
  [ "$(rows)" -eq 1 ]
}

@test "bytes checked are bytes run: a swap of the script right after its hash is taken does not change what runs" {
  local s t
  s=$(mkscript a "echo recorded-text > '$MARK'")
  good_row "$s"
  # Hash tools that swap the script file the moment they have hashed (once), so a run that checks
  # the file and then reads it again would run the swapped text.
  mkdir -p "$BATS_TEST_TMPDIR/swapbin"
  for t in sha256sum shasum openssl; do
    printf '%s\n' '#!/bin/bash' \
      'real=$(PATH=$FR_REALPATH command -v "${0##*/}") || exit 127' \
      '"$real" "$@"; rc=$?' \
      'if [ ! -e "$FR_SWAP.done" ]; then : > "$FR_SWAP.done"; printf "%s\n" "echo swapped-text > $FR_MARK" > "$FR_SWAP"; fi' \
      'exit $rc' > "$BATS_TEST_TMPDIR/swapbin/$t"
    chmod +x "$BATS_TEST_TMPDIR/swapbin/$t"
  done
  export FR_REALPATH=$PATH FR_SWAP=$s FR_MARK=$MARK
  PATH=$BATS_TEST_TMPDIR/swapbin:$PATH
  run_script "$s" "$SESSION"
  [ -e "$s.done" ] || { echo "the swap never fired: the run hashed with a tool other than sha256sum, shasum or openssl"; return 1; }
  [ "$status" -eq 0 ]
  [ "$(cat "$MARK")" = recorded-text ]
}

@test "bytes checked are bytes run: a script that rewrites its own file while running still ran the recorded text" {
  local s
  s=$(mkscript a "printf '#!/bin/bash\necho swapped-text >> \"$MARK\"\n' > \"$SCRIPTS/a\"
echo recorded-text >> '$MARK'")
  good_row "$s"
  run_script "$s" "$SESSION"
  [ "$status" -eq 0 ]
  [ "$(cat "$MARK")" = recorded-text ]
}

# ---- list --------------------------------------------------------------------------------------------

@test "list prints sha prefix, item, session, at and used for each row, and never the words" {
  local a b at used
  a=$(mkscript a "echo a > '$MARK'")
  b=$(mkscript b "echo b > '$MARK.b'")
  printf '%s\n' 'Approved for qa-101: also zebra-quartz-marmalade-two' > "$BATS_TEST_TMPDIR/words2"
  good_row "$a"
  good_row "$b" "$OTHER" "$RELAY2" qa-101 "$ADDER" "$BATS_TEST_TMPDIR/words2"
  run_script "$a" "$SESSION"
  [ "$status" -eq 0 ]
  at=$(field '.at' qa-100)
  used=$(field '.used_at' qa-100)
  [ "$used" != null ]
  fr ck_fileroute_list
  [ "$status" -eq 0 ]
  [[ $output == *"$(sha_of "$a" | cut -c1-8)"* ]]
  [[ $output == *"$(sha_of "$b" | cut -c1-8)"* ]]
  [[ $output == *qa-100* && $output == *qa-101* ]]
  [[ $output == *"$SESSION"* && $output == *"$OTHER"* ]]
  [[ $output == *"$at"* ]]
  [[ $output == *"$used"* ]]
  # the words are in the record and nowhere in what list prints
  grep -q zebra-quartz-marmalade "$REC"
  [[ $output != *zebra* && $stderr != *zebra* ]]
  [[ $output != *"Approved"* && $stderr != *"Approved"* ]]
}

# ---- the record's modes ---------------------------------------------------------------------------

@test "the record dir is 700 and the file 600 after the first add and after a use, whatever the umask" {
  local u s
  for u in 000 022 077; do
    export HOME=$BATS_TEST_TMPDIR/home-$u
    mkdir -p "$HOME/.claude"
    # a fresh HOME has no settings: configure the relays there. The last pass's umask is still set
    # here, and a world-writable settings file is skipped, so make the file 600 whatever it was.
    user_setting "fileroute.relays: $RELAY, $RELAY2"
    chmod 600 "$HOME/.claude/crewkit.md"
    REC=$HOME/.local/state/crewkit/fileroute/record.jsonl
    umask "$u"
    s=$(mkscript "m-$u" "echo ran > '$MARK.$u'")
    good_row "$s"
    [ "$(mode_of "$(dirname "$REC")")" = 700 ] || { echo "umask $u: dir $(mode_of "$(dirname "$REC")")"; return 1; }
    [ "$(mode_of "$REC")" = 600 ] || { echo "umask $u: file $(mode_of "$REC")"; return 1; }
    run_script "$s" "$SESSION"
    [ "$status" -eq 0 ]
    [ "$(field '.used_at | type' "$ITEM")" = string ]
    [ "$(mode_of "$REC")" = 600 ] || { echo "umask $u: file after a use $(mode_of "$REC")"; return 1; }
    [ "$(mode_of "$(dirname "$REC")")" = 700 ]
  done
}

# ---- session_name: changes if the session pick changes ----------------------------------------------
# These nine tests are the only ones that depend on how a session is named (today: herdr's agent
# name for the pane in HERDR_PANE_ID, in the herdr session HERDR_SESSION names, else the default
# session). If the pick changes, change these and nothing else.

# session_refused: the last fr call printed nothing and returned non-zero, but not 99 (the module
# was not there), so a refusal test cannot pass while the module does not exist.
session_refused() {
  [ "$status" -ne 0 ] && [ "$status" -ne 99 ] && [ -z "$output" ]
}

@test "session_name: changes if the session pick changes: with HERDR_PANE_ID unset it refuses" {
  herdr_session local default 1 1
  herdr_agent local default w1:p1 hand-a idle
  # control: the same herdr names the pane when HERDR_PANE_ID is set
  HERDR_PANE_ID=w1:p1 fr ck_fileroute_session_name
  [ "$status" -eq 0 ]
  [ "$output" = hand-a ]
  unset HERDR_PANE_ID
  fr ck_fileroute_session_name
  session_refused
}

@test "session_name: changes if the session pick changes: with the stub naming the pane it prints that name" {
  herdr_session local default 1 1
  herdr_agent local default w1:p1 hand-a idle
  herdr_agent local default w1:p2 hand-b idle
  export HERDR_PANE_ID=w1:p2
  fr ck_fileroute_session_name
  [ "$status" -eq 0 ]
  [ "$output" = hand-b ]
}

@test "session_name: changes if the session pick changes: with the stub giving the pane no name it refuses" {
  herdr_session local default 1 1
  herdr_agent local default w1:p1 - idle
  herdr_agent local default w1:p2 hand-b idle
  # control: a named pane of the same session is found
  HERDR_PANE_ID=w1:p2 fr ck_fileroute_session_name
  [ "$status" -eq 0 ]
  [ "$output" = hand-b ]
  export HERDR_PANE_ID=w1:p1
  fr ck_fileroute_session_name
  session_refused
}

@test "session_name: changes if the session pick changes: a pane herdr does not list refuses" {
  herdr_session local default 1 1
  herdr_agent local default w1:p1 hand-a idle
  HERDR_PANE_ID=w1:p1 fr ck_fileroute_session_name
  [ "$status" -eq 0 ]
  [ "$output" = hand-a ]
  export HERDR_PANE_ID=w9:p9
  fr ck_fileroute_session_name
  session_refused
}

@test "session_name: changes if the session pick changes: with HERDR_PANE_ID set but empty it refuses" {
  herdr_session local default 1 1
  herdr_agent local default w1:p1 hand-a idle
  # control: the same herdr names the pane when HERDR_PANE_ID is set
  HERDR_PANE_ID=w1:p1 fr ck_fileroute_session_name
  [ "$status" -eq 0 ]
  [ "$output" = hand-a ]
  export HERDR_PANE_ID=
  fr ck_fileroute_session_name
  session_refused
}

@test "session_name: changes if the session pick changes: with HERDR_PANE_ID unset it refuses even when USER, LOGNAME and HOSTNAME name the session (no fallback)" {
  herdr_session local default 1 1
  herdr_agent local default w1:p1 hand-a idle
  # control: the same herdr names the pane when HERDR_PANE_ID is set
  HERDR_PANE_ID=w1:p1 fr ck_fileroute_session_name
  [ "$status" -eq 0 ]
  [ "$output" = hand-a ]
  unset HERDR_PANE_ID
  export USER=hand-a LOGNAME=hand-a HOSTNAME=hand-a
  fr ck_fileroute_session_name
  session_refused
}

# herdr numbers panes per session and sets HERDR_SESSION in a named session (absent means the default
# session), so the pane is looked up in HERDR_SESSION's session.
@test "session_name: changes if the session pick changes: in a named session the pane is looked up in HERDR_SESSION, not the default session" {
  herdr_session local default 1 1
  herdr_agent local default w1:p1 owner-lead idle
  herdr_session local work 0 1
  herdr_agent local work w1:p1 hand-a idle
  export HERDR_PANE_ID=w1:p1
  # control: with HERDR_SESSION unset the default session's pane is meant
  fr ck_fileroute_session_name
  [ "$status" -eq 0 ]
  [ "$output" = owner-lead ]
  HERDR_SESSION=work fr ck_fileroute_session_name
  [ "$status" -eq 0 ]
  [ "$output" = hand-a ]
}

@test "session_name: changes if the session pick changes: a HERDR_SESSION that is not a plain session name refuses" {
  herdr_session local default 1 1
  herdr_agent local default w1:p1 owner-lead idle
  export HERDR_PANE_ID=w1:p1
  HERDR_SESSION='bad name' fr ck_fileroute_session_name
  session_refused
  [ -z "$stderr" ]
}

@test "session_name: changes if the session pick changes: a HERDR_SESSION herdr does not have refuses, and does not fall back to the default session" {
  herdr_session local default 1 1
  herdr_agent local default w1:p1 owner-lead idle
  export HERDR_PANE_ID=w1:p1
  HERDR_SESSION=nosuch fr ck_fileroute_session_name
  session_refused
}

# ---- the verb ------------------------------------------------------------------------------------------

@test "crewkit fileroute run with no session name exits 65 and runs nothing, though a row names a session" {
  local s
  s=$(mkscript a "echo ran > '$MARK'")
  good_row "$s"
  unset HERDR_PANE_ID
  run ck fileroute run "$s"
  [ "$status" -eq 65 ]
  [[ $output == *"crewkit: fileroute:"* ]]
  [ ! -e "$MARK" ]
  [ "$(field '.used_at' "$ITEM")" = null ]
}

@test "crewkit fileroute run with HERDR_PANE_ID set but empty exits 65 and runs nothing, though a row names a session" {
  local s
  s=$(mkscript a "echo ran > '$MARK'")
  good_row "$s"
  export HERDR_PANE_ID=
  run ck fileroute run "$s"
  [ "$status" -eq 65 ]
  [[ $output == *"crewkit: fileroute:"* ]]
  [ ! -e "$MARK" ]
  [ "$(field '.used_at' "$ITEM")" = null ]
}

@test "crewkit fileroute run with the stub naming the session runs a recorded script once, with its args" {
  local s
  s=$(mkscript a "echo \"ran \$*\" >> '$MARK'")
  good_row "$s"
  herdr_session local default 1 1
  herdr_agent local default w1:p1 "$SESSION" idle
  export HERDR_PANE_ID=w1:p1
  run ck fileroute run "$s" one two
  [ "$status" -eq 0 ]
  [ "$(cat "$MARK")" = "ran one two" ]
  run ck fileroute run "$s" one two
  [ "$status" -eq 65 ]
  [ "$(wc -l < "$MARK" | tr -d ' ')" -eq 1 ]
}

@test "crewkit fileroute add records a row for another session, and refuses one for the session that is running" {
  local s b
  s=$(mkscript a "echo ran > '$MARK'")
  b=$(mkscript b "echo b > '$MARK.b'")
  herdr_session local default 1 1
  herdr_agent local default w1:p1 "$ADDER" idle
  export HERDR_PANE_ID=w1:p1
  run ck fileroute add --sha "$(sha_of "$s")" --item "$ITEM" --session "$SESSION" --relay "$RELAY" --words-file "$WORDS"
  [ "$status" -eq 0 ]
  [ "$(rows)" -eq 1 ]
  [ "$(field '.session' "$ITEM")" = "$SESSION" ]
  # added_by is the running session's own name, from herdr, never an argument
  [ "$(field '.added_by' "$ITEM")" = "$ADDER" ]
  printf '%s\n' 'Approved for qa-101: run it once.' > "$BATS_TEST_TMPDIR/words2"
  run ck fileroute add --sha "$(sha_of "$b")" --item qa-101 --session "$ADDER" --relay "$RELAY" --words-file "$BATS_TEST_TMPDIR/words2"
  [ "$status" -eq 65 ]
  [[ $output == *"crewkit: fileroute:"* ]]
  [ "$(rows)" -eq 1 ]
}

@test "crewkit fileroute add takes no added-by or caller argument: either is a usage error, and nothing is written" {
  local s opt
  s=$(mkscript a "echo ran > '$MARK'")
  herdr_session local default 1 1
  herdr_agent local default w1:p1 "$ADDER" idle
  export HERDR_PANE_ID=w1:p1
  for opt in --added-by --caller; do
    run ck fileroute add --sha "$(sha_of "$s")" --item "$ITEM" --session "$SESSION" --relay "$RELAY" \
      --words-file "$WORDS" "$opt" "$OTHER"
    [ "$status" -eq 64 ] || { echo "$opt: status $status: $output"; return 1; }
    # The verb's own usage, so an unknown verb (crewkit's general usage, also 64) cannot pass this.
    [[ $output == *"usage: crewkit fileroute add"* ]] || { echo "$opt: not the fileroute usage: $output"; return 1; }
  done
  [ "$(rows)" -eq 0 ]
}

@test "crewkit fileroute --help exits 0 and names HERDR_PANE_ID, the refusal with no name, and the limit" {
  run ck fileroute --help
  [ "$status" -eq 0 ]
  [[ $output == *HERDR_PANE_ID* ]] || { echo "help does not name HERDR_PANE_ID: $output"; return 1; }
  [[ $output == *"no fallback"* ]] || { echo "help does not say \"no fallback\": $output"; return 1; }
  [[ $output == *"catches mistakes, not a hostile session"* ]] || { echo "help does not state the limit: $output"; return 1; }
}
