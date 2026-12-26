#!/usr/bin/env bats
# idle-hand-watch: tools/idle-hand-watch.sh --config FILE flags a named hand that has sat idle (or
# done) for IDLE_MIN minutes while its queue file still holds open items. herdr is a stub written
# into each test's own temp dir (never tests/stubs/herdr): `agent list` prints $T/agents.json and
# exits with the number in $T/herdr_rc; every call is logged to $T/herdr.log. HOME points at the
# temp dir and the stub dir is first on PATH, so the host's herdr is never reached. The clock is
# CK_IDLE_NOW (test seam); no test sleeps.

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  TOOL="$REPO/tools/idle-hand-watch.sh"
  BASH_BIN=$(command -v bash)
  T="$BATS_TEST_TMPDIR"
  export HOME="$T/home"
  mkdir -p "$HOME" "$T/bin" "$T/queue"
  CFG="$T/watch.conf"
  STATE="$T/state"
  FLAGS="$T/flags.log"
  T0=1800000000
  unset CK_IDLE_NOW
  # Probe once: GNU date takes -d @N; BSD date takes -r N. Never try -r first on GNU.
  if date -u -d @0 > /dev/null 2>&1; then GNU_DATE=1; else GNU_DATE=0; fi
  : > "$T/herdr.log"
  printf '0\n' > "$T/herdr_rc"
  cat > "$T/bin/herdr" << 'STUB'
#!/bin/sh
# T is exported by the test; the stub only knows the test's own temp dir.
echo "$*" >> "$T/herdr.log"
if [ "${1:-}" = agent ] && [ "${2:-}" = list ]; then
  cat "$T/agents.json"
  exit "$(cat "$T/herdr_rc")"
fi
exit 9
STUB
  chmod +x "$T/bin/herdr"
  export T
  export PATH="$T/bin:$PATH"
  write_config
}

# ---- helpers ---------------------------------------------------------------------------------

# write_config [EXTRA LINE...]: the default config (with a comment and a blank line), plus extras.
write_config() {
  {
    echo '# idle-hand-watch test config'
    echo
    echo "QUEUE_DIR=$T/queue"
    echo "STATE_DIR=$STATE"
    echo "FLAG_LOG=$FLAGS"
    if [ $# -gt 0 ]; then printf '%s\n' "$@"; fi
  } > "$CFG"
}

# agents ENTRY...: write $T/agents.json; ENTRY is NAME:PANE:STATUS:SEQ, or :PANE:STATUS:SEQ for an
# unnamed agent (name null).
agents() {
  local e out='[]' name pane st seq
  for e in "$@"; do
    IFS=: read -r name pane st seq <<< "$e"
    out=$(jq -c --arg n "$name" --arg p "$pane" --arg s "$st" --argjson q "$seq" \
      '. + [{name: (if $n == "" then null else $n end), pane_id: $p, agent_status: $s, state_change_seq: $q,
             terminal_id: "t", workspace_id: "w", tab_id: "tb", focused: false, revision: 1}]' <<< "$out")
  done
  jq -c '{id: "x", result: {type: "agent_list", agents: .}}' <<< "$out" > "$T/agents.json"
}

# queue NAME LINE...: the queue file of NAME.
queue() {
  local n=$1
  shift
  printf '%s\n' "$@" > "$T/queue/$n.txt"
}

# at EPOCH: run the tool with the clock at EPOCH.
at() {
  export CK_IDLE_NOW=$1
  run "$BASH_BIN" "$TOOL" --config "$CFG"
}

utc() {
  if [ "$GNU_DATE" = 1 ]; then
    date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
  else
    date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ
  fi
}

flag_count() {
  if [[ -f $FLAGS ]]; then grep -c ' idle-hand name=' "$FLAGS" || true; else echo 0; fi
}

mode_of() {
  stat -c %a "$1" 2> /dev/null || stat -f %Lp "$1"
}

# expect_rc N: fail with the output if the exit status is not N.
expect_rc() {
  if [[ $status -ne $1 ]]; then
    echo "expected rc $1, got $status; output: $output" >&2
    return 1
  fi
}

# expect_flags N: the flag log holds exactly N idle-hand flag lines.
expect_flags() {
  local n
  n=$(flag_count)
  if [[ $n -ne $1 ]]; then
    echo "expected $1 flag lines, got $n; log: $(cat "$FLAGS" 2> /dev/null)" >&2
    return 1
  fi
}

# ---- the clock and the threshold -------------------------------------------------------------

@test "idle 19 minutes with 1 open item is not flagged" {
  agents hand1:p1:idle:5
  queue hand1 "task-1 do a thing"
  at "$T0"
  expect_rc 0
  at $((T0 + 19 * 60))
  expect_rc 0
  expect_flags 0
}

@test "idle 20 minutes with 1 open item is flagged once, with name pane idle_min and open" {
  agents hand1:p1:idle:5
  queue hand1 "task-1 do a thing"
  at "$T0"
  expect_rc 0
  at $((T0 + 20 * 60))
  expect_rc 1
  expect_flags 1
  [ "$(cat "$FLAGS")" = "$(utc $((T0 + 1200))) idle-hand name=hand1 pane=p1 idle_min=20 open=1" ]
}

@test "the same spell seen again at 30 minutes is not flagged again" {
  agents hand1:p1:idle:5
  queue hand1 "task-1 do a thing"
  at "$T0"
  at $((T0 + 20 * 60))
  expect_rc 1
  at $((T0 + 30 * 60))
  expect_rc 0
  expect_flags 1
}

@test "a new seq after a flag, then idle 20 more minutes, is flagged again" {
  agents hand1:p1:idle:5
  queue hand1 "task-1 do a thing"
  at "$T0"
  at $((T0 + 20 * 60))
  expect_rc 1
  agents hand1:p1:idle:6
  at $((T0 + 25 * 60))
  expect_rc 0
  at $((T0 + 45 * 60))
  expect_rc 1
  expect_flags 2
}

@test "a seq change resets the clock" {
  agents hand1:p1:idle:1
  queue hand1 "task-1 do a thing"
  at "$T0"
  agents hand1:p1:idle:2
  at $((T0 + 15 * 60))
  expect_rc 0
  at $((T0 + 25 * 60))
  expect_rc 0
  expect_flags 0
}

@test "working then idle with a new seq starts the clock at the idle sighting" {
  agents hand1:p1:working:1
  queue hand1 "task-1 do a thing"
  at "$T0"
  expect_rc 0
  agents hand1:p1:idle:2
  at $((T0 + 5 * 60))
  expect_rc 0
  [ "$(cat "$STATE/hand1")" = "2 $((T0 + 300)) idle 0" ]
  at $((T0 + 24 * 60))
  expect_rc 0
  expect_flags 0
  at $((T0 + 25 * 60))
  expect_rc 1
  expect_flags 1
  grep -q 'idle_min=20 ' "$FLAGS"
}

@test "blocked and unknown are never flagged, however long" {
  agents hand1:p1:blocked:1 hand2:p2:unknown:1
  queue hand1 "task-1 a"
  queue hand2 "task-2 b"
  at "$T0"
  at $((T0 + 600 * 60))
  expect_rc 0
  at $((T0 + 5000 * 60))
  expect_rc 0
  expect_flags 0
}

@test "done counts like idle" {
  agents hand1:p1:done:3
  queue hand1 "task-1 do a thing"
  at "$T0"
  at $((T0 + 20 * 60))
  expect_rc 1
  expect_flags 1
  grep -q 'name=hand1 pane=p1 idle_min=20 open=1' "$FLAGS"
}

# ---- the queue -------------------------------------------------------------------------------

@test "a missing queue file is 0 open items: not flagged" {
  agents hand1:p1:idle:5
  at "$T0"
  at $((T0 + 60 * 60))
  expect_rc 0
  expect_flags 0
}

@test "a queue file with only blank, comment and done lines is not flagged" {
  agents hand1:p1:idle:5
  printf '\n# nothing here\ndone task-1 finished\n\n   \ndone\n' > "$T/queue/hand1.txt"
  at "$T0"
  at $((T0 + 60 * 60))
  expect_rc 0
  expect_flags 0
}

@test "open count: 2 open lines, a done line and a comment give open=2" {
  agents hand1:p1:idle:5
  queue hand1 "task-1 first" "# a note" "done task-0 old" "task-2 second"
  at "$T0"
  at $((T0 + 20 * 60))
  expect_rc 1
  grep -q 'open=2$' "$FLAGS"
}

# ---- agent names -----------------------------------------------------------------------------

@test "an unnamed agent is ignored" {
  agents :p9:idle:1
  queue null "task-1 a"
  at "$T0"
  at $((T0 + 60 * 60))
  expect_rc 0
  expect_flags 0
  [ -z "$(ls "$STATE" 2> /dev/null)" ]
}

@test "a name with a slash is skipped with a warning and a valid agent is still flagged" {
  agents "bad/name:p1:idle:1" good:p2:idle:1
  queue good "task-1 a"
  at "$T0"
  expect_rc 0
  at $((T0 + 20 * 60))
  expect_rc 1
  expect_flags 1
  grep -q 'name=good pane=p2 ' "$FLAGS"
  [[ $output == *"bad/name"* ]]
  [ ! -e "$STATE/bad" ]
  [ ! -e "$STATE/name" ]
}

@test "dot-dot and dot-leading names are skipped, the rest still processed" {
  agents ..:p1:idle:1 .hidden:p2:idle:1 good:p3:idle:1
  queue good "task-1 a"
  at "$T0"
  at $((T0 + 20 * 60))
  expect_rc 1
  expect_flags 1
  grep -q 'name=good ' "$FLAGS"
  [ ! -e "$STATE/.hidden" ]
  [ "$(ls -A "$STATE")" = good ]
}

# ---- herdr failures --------------------------------------------------------------------------

@test "herdr rc 1 is rc 2 and writes no state file" {
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  printf '1\n' > "$T/herdr_rc"
  at "$T0"
  expect_rc 2
  [ -z "$(ls -A "$STATE" 2> /dev/null)" ]
  expect_flags 0
}

@test "herdr output that is not JSON is rc 2 and writes no state" {
  queue hand1 "task-1 a"
  printf 'this is not json\n' > "$T/agents.json"
  at "$T0"
  expect_rc 2
  [ -z "$(ls -A "$STATE" 2> /dev/null)" ]
  expect_flags 0
}

@test "JSON without .result.agents is rc 2 and writes no state" {
  queue hand1 "task-1 a"
  printf '{"id":"x","result":{"type":"pong"}}\n' > "$T/agents.json"
  at "$T0"
  expect_rc 2
  printf '{"id":"x","error":{"code":"e","message":"m"}}\n' > "$T/agents.json"
  at "$T0"
  expect_rc 2
  [ -z "$(ls -A "$STATE" 2> /dev/null)" ]
  expect_flags 0
}

@test "herdr not found is rc 2" {
  local c p nb="$T/nobin"
  mkdir -p "$nb"
  for c in bash env jq date mkdir cat tr sed awk grep head tail cut sort wc stat chmod mktemp mv cp printf dirname basename id uname touch tee ls; do
    if p=$(command -v "$c") && [[ $p == /* ]]; then ln -sf "$p" "$nb/$c"; fi
  done
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  export CK_IDLE_NOW=$T0
  PATH="$nb" run "$BASH_BIN" "$TOOL" --config "$CFG"
  expect_rc 2
  expect_flags 0
  [ ! -s "$T/herdr.log" ]
}

# ---- the config ------------------------------------------------------------------------------

@test "config: a missing file is rc 2" {
  export CK_IDLE_NOW=$T0
  run "$BASH_BIN" "$TOOL" --config "$T/no-such.conf"
  expect_rc 2
  [[ $output == *"no-such.conf"* ]]
}

@test "config: a missing required key is rc 2 naming the key" {
  local k
  for k in QUEUE_DIR STATE_DIR FLAG_LOG; do
    {
      [[ $k == QUEUE_DIR ]] || echo "QUEUE_DIR=$T/queue"
      [[ $k == STATE_DIR ]] || echo "STATE_DIR=$STATE"
      [[ $k == FLAG_LOG ]] || echo "FLAG_LOG=$FLAGS"
    } > "$CFG"
    at "$T0"
    expect_rc 2
    if [[ $output != *"$k"* ]]; then
      echo "message does not name $k: $output" >&2
      return 1
    fi
  done
}

@test "config: an unknown key is rc 2 naming the key" {
  write_config "BOGUS_KEY=1"
  at "$T0"
  expect_rc 2
  [[ $output == *BOGUS_KEY* ]]
}

@test "config: the file is parsed, never sourced" {
  write_config "touch $T/sourced"
  at "$T0"
  expect_rc 2
  [ ! -e "$T/sourced" ]
  write_config "NOTE=\$(touch $T/sourced2)"
  at "$T0"
  expect_rc 2
  [ ! -e "$T/sourced2" ]
}

@test "config: a relative QUEUE_DIR is rc 2 naming the key" {
  {
    echo "QUEUE_DIR=queue"
    echo "STATE_DIR=$STATE"
    echo "FLAG_LOG=$FLAGS"
  } > "$CFG"
  at "$T0"
  expect_rc 2
  [[ $output == *QUEUE_DIR* ]]
}

@test "config: a relative STATE_DIR or FLAG_LOG is rc 2 naming the key" {
  {
    echo "QUEUE_DIR=$T/queue"
    echo "STATE_DIR=state"
    echo "FLAG_LOG=$FLAGS"
  } > "$CFG"
  at "$T0"
  expect_rc 2
  [[ $output == *STATE_DIR* ]]
  {
    echo "QUEUE_DIR=$T/queue"
    echo "STATE_DIR=$STATE"
    echo "FLAG_LOG=flags.log"
  } > "$CFG"
  at "$T0"
  expect_rc 2
  [[ $output == *FLAG_LOG* ]]
}

@test "config: IDLE_MIN=0 is rc 2 naming the key" {
  write_config "IDLE_MIN=0"
  at "$T0"
  expect_rc 2
  [[ $output == *IDLE_MIN* ]]
}

@test "config: IDLE_MIN=abc is rc 2 naming the key" {
  write_config "IDLE_MIN=abc"
  at "$T0"
  expect_rc 2
  [[ $output == *IDLE_MIN* ]]
}

@test "config: a relative NOTIFY is rc 2 naming the key" {
  write_config "NOTIFY=notify.sh"
  at "$T0"
  expect_rc 2
  [[ $output == *NOTIFY* ]]
}

@test "IDLE_MIN=5 is honoured" {
  write_config "IDLE_MIN=5"
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  at "$T0"
  at $((T0 + 4 * 60))
  expect_rc 0
  at $((T0 + 5 * 60))
  expect_rc 1
  grep -q 'idle_min=5 open=1$' "$FLAGS"
}

# ---- state dir -------------------------------------------------------------------------------

@test "a missing STATE_DIR is created with mode 700" {
  agents hand1:p1:idle:5
  [ ! -e "$STATE" ]
  at "$T0"
  expect_rc 0
  [ -d "$STATE" ]
  [ "$(mode_of "$STATE")" = 700 ]
}

# ---- NOTIFY ----------------------------------------------------------------------------------

make_notify() {
  cat > "$T/notify.sh" << 'EOS'
#!/bin/sh
echo "called" >> "$T/notify.calls"
cp "$1" "$T/notify.arg"
exit "$(cat "$T/notify_rc" 2> /dev/null || echo 0)"
EOS
  chmod +x "$T/notify.sh"
}

@test "NOTIFY is called once with a file holding the flag line" {
  make_notify
  write_config "NOTIFY=$T/notify.sh"
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  at "$T0"
  expect_rc 0
  [ ! -e "$T/notify.calls" ]
  at $((T0 + 20 * 60))
  expect_rc 1
  [ "$(wc -l < "$T/notify.calls" | tr -d ' ')" = 1 ]
  [ "$(cat "$T/notify.arg")" = "$(cat "$FLAGS")" ]
  at $((T0 + 30 * 60))
  expect_rc 0
  [ "$(wc -l < "$T/notify.calls" | tr -d ' ')" = 1 ]
}

@test "NOTIFY exiting 3 is rc 2 with a notify-failed line and no second notify in the spell" {
  make_notify
  printf '3\n' > "$T/notify_rc"
  write_config "NOTIFY=$T/notify.sh"
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  at "$T0"
  at $((T0 + 20 * 60))
  expect_rc 2
  expect_flags 1
  grep -q ' idle-hand notify-failed name=hand1 rc=3$' "$FLAGS"
  [ "$(awk '{print $4}' "$STATE/hand1")" = 1 ]
  at $((T0 + 30 * 60))
  expect_rc 0
  [ "$(wc -l < "$T/notify.calls" | tr -d ' ')" = 1 ]
  expect_flags 1
}

# ---- herdr is only asked to list agents ------------------------------------------------------

@test "only agent list is ever sent to herdr" {
  make_notify
  write_config "NOTIFY=$T/notify.sh"
  agents hand1:p1:idle:5 hand2:p2:working:1 "bad/x:p3:idle:1"
  queue hand1 "task-1 a"
  at "$T0"
  at $((T0 + 20 * 60))
  expect_rc 1
  [ -s "$T/herdr.log" ]
  [ "$(grep -vc '^agent list$' "$T/herdr.log" || true)" = 0 ]
}

# ---- edge cases that kill mutants ------------------------------------------------------------

@test "a saved blocked status with the same seq does not carry first_seen into an idle spell" {
  agents hand1:p1:blocked:5
  queue hand1 "task-1 a"
  at "$T0"
  expect_rc 0
  agents hand1:p1:idle:5
  at $((T0 + 20 * 60))
  expect_rc 0
  expect_flags 0
  [ "$(cat "$STATE/hand1")" = "5 $((T0 + 1200)) idle 0" ]
}

@test "a non-idle status never keeps first_seen from a saved idle line with the same seq" {
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  at "$T0"
  expect_rc 0
  agents hand1:p1:working:5
  at $((T0 + 10 * 60))
  expect_rc 0
  [ "$(cat "$STATE/hand1")" = "5 $((T0 + 600)) working 0" ]
}

@test "idle then blocked or unknown with the same seq is never flagged" {
  agents hand1:p1:idle:5 hand2:p2:idle:5
  queue hand1 "task-1 a"
  queue hand2 "task-2 b"
  at "$T0"
  expect_rc 0
  agents hand1:p1:blocked:5 hand2:p2:unknown:5
  at $((T0 + 25 * 60))
  expect_rc 0
  expect_flags 0
}

@test "a FLAG_LOG that cannot be written is rc 2" {
  write_config "FLAG_LOG=$T/no-such-dir/flags.log"
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  at "$T0"
  expect_rc 0
  at $((T0 + 20 * 60))
  expect_rc 2
  [[ $output == *"cannot write FLAG_LOG"* ]]
}

@test "config: a missing required key gets the missing-key message" {
  local k
  for k in QUEUE_DIR STATE_DIR FLAG_LOG; do
    {
      [[ $k == QUEUE_DIR ]] || echo "QUEUE_DIR=$T/queue"
      [[ $k == STATE_DIR ]] || echo "STATE_DIR=$STATE"
      [[ $k == FLAG_LOG ]] || echo "FLAG_LOG=$FLAGS"
    } > "$CFG"
    at "$T0"
    expect_rc 2
    if [[ $output != *"missing required key $k"* ]]; then
      echo "no missing-key message for $k: $output" >&2
      return 1
    fi
  done
}

@test "config: a relative NOTIFY that exists from the working directory is still rc 2" {
  make_notify
  agents hand1:p1:idle:5
  write_config "NOTIFY=notify.sh"
  cd "$T"
  at "$T0"
  expect_rc 2
  [[ $output == *"NOTIFY must be an absolute path"* ]]
}

@test "config: a NOTIFY that is not an executable file is rc 2" {
  printf '#!/bin/sh\nexit 0\n' > "$T/plain.sh"
  chmod 644 "$T/plain.sh"
  agents hand1:p1:idle:5
  write_config "NOTIFY=$T/plain.sh"
  at "$T0"
  expect_rc 2
  [[ $output == *"NOTIFY is not an executable file"* ]]
  write_config "NOTIFY=$T/bin"
  at "$T0"
  expect_rc 2
  [[ $output == *"NOTIFY is not an executable file"* ]]
  [ -z "$(ls -A "$STATE" 2> /dev/null)" ]
}

@test "herdr output whose .result.agents is an object or a string is rc 2 with the array message" {
  queue hand1 "task-1 a"
  printf '%s\n' '{"id":"x","result":{"type":"agent_list","agents":{"a":{"name":"hand1","pane_id":"p1","agent_status":"idle","state_change_seq":5}}}}' > "$T/agents.json"
  at "$T0"
  expect_rc 2
  [[ $output == *".result.agents array"* ]]
  [ -z "$(ls -A "$STATE" 2> /dev/null)" ]
  printf '%s\n' '{"id":"x","result":{"type":"agent_list","agents":"abc"}}' > "$T/agents.json"
  at "$T0"
  expect_rc 2
  [[ $output == *".result.agents array"* ]]
  [ -z "$(ls -A "$STATE" 2> /dev/null)" ]
}

# ---- flag-once, the run lock, queue errors, error log ---------------------------

@test "a NOTIFY that fails after the flag line still leaves flagged=1, and the next run does not flag again" {
  make_notify
  printf '3\n' > "$T/notify_rc"
  write_config "NOTIFY=$T/notify.sh"
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  at "$T0"
  expect_rc 0
  at $((T0 + 20 * 60))
  expect_rc 2
  expect_flags 1
  [ "$(awk '{print $4}' "$STATE/hand1")" = 1 ]
  at $((T0 + 25 * 60))
  expect_flags 1
  [ "$(wc -l < "$T/notify.calls" | tr -d ' ')" = 1 ]
  [ "$(awk '{print $4}' "$STATE/hand1")" = 1 ]
}

@test "the state is saved with flagged=1 before NOTIFY runs" {
  cat > "$T/notify-seen.sh" << 'EOS'
#!/bin/sh
cp "$T/state/hand1" "$T/state-seen-by-notify"
exit 0
EOS
  chmod +x "$T/notify-seen.sh"
  write_config "NOTIFY=$T/notify-seen.sh"
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  at "$T0"
  expect_rc 0
  at $((T0 + 20 * 60))
  expect_rc 1
  [ -f "$T/state-seen-by-notify" ]
  [ "$(awk '{print $4}' "$T/state-seen-by-notify")" = 1 ]
}

@test "a held run lock: rc 2, nothing flagged, no state written" {
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  mkdir -p "$STATE"
  mkdir "$STATE/.lock"
  at "$T0"
  expect_rc 2
  [[ $output == *lock* ]]
  expect_flags 0
  [ ! -e "$STATE/hand1" ]
  [ -d "$STATE/.lock" ]
  # A hand that would flag: seen once without the lock, then the lock is held at the 20 minute mark.
  rmdir "$STATE/.lock"
  at "$T0"
  expect_rc 0
  [ "$(cat "$STATE/hand1")" = "5 $T0 idle 0" ]
  mkdir "$STATE/.lock"
  at $((T0 + 20 * 60))
  expect_rc 2
  [[ $output == *lock* ]]
  expect_flags 0
  [ "$(cat "$STATE/hand1")" = "5 $T0 idle 0" ]
  [ -d "$STATE/.lock" ]
}

@test "the run lock is released after a normal run and after a run that ends rc 2" {
  make_notify
  write_config "NOTIFY=$T/notify.sh"
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  at "$T0"
  expect_rc 0
  [ ! -e "$STATE/.lock" ]
  at $((T0 + 20 * 60))
  expect_rc 1
  [ ! -e "$STATE/.lock" ]
  agents hand1:p1:idle:6
  at $((T0 + 25 * 60))
  expect_rc 0
  printf '3\n' > "$T/notify_rc"
  at $((T0 + 45 * 60))
  expect_rc 2
  [ ! -e "$STATE/.lock" ]
  printf '1\n' > "$T/herdr_rc"
  at $((T0 + 50 * 60))
  expect_rc 2
  [ ! -e "$STATE/.lock" ]
}

@test "QUEUE_DIR that does not exist is rc 2 naming QUEUE_DIR" {
  write_config "QUEUE_DIR=$T/no-such-queue"
  agents hand1:p1:idle:5
  at "$T0"
  expect_rc 2
  [[ $output == *QUEUE_DIR* ]]
  at $((T0 + 20 * 60))
  expect_rc 2
  expect_flags 0
  [ -z "$(ls -A "$STATE" 2> /dev/null)" ]
}

@test "a queue path that is a directory, or unreadable, is an error and other hands are still flagged" {
  agents bad:p1:idle:1 good:p2:idle:1
  mkdir "$T/queue/bad.txt"
  queue good "task-1 a"
  at "$T0"
  at $((T0 + 20 * 60))
  expect_rc 2
  expect_flags 1
  grep -q 'name=good pane=p2 ' "$FLAGS"
  [[ $output == *bad* ]]
  if [ "$(id -u)" != 0 ]; then
    agents bad2:p3:idle:1 good2:p4:idle:1
    queue bad2 "task-2 b"
    chmod 000 "$T/queue/bad2.txt"
    queue good2 "task-3 c"
    at $((T0 + 30 * 60))
    at $((T0 + 50 * 60))
    chmod 644 "$T/queue/bad2.txt"
    expect_rc 2
    expect_flags 2
    grep -q 'name=good2 pane=p4 ' "$FLAGS"
    [[ $output == *bad2* ]]
  fi
}

@test "a queue file that is a dangling symlink is an error and other hands are still flagged" {
  agents dang:p1:idle:1 good:p2:idle:1
  ln -s "$T/no-such-target" "$T/queue/dang.txt"
  queue good "task-1 a"
  at "$T0"
  at $((T0 + 20 * 60))
  expect_rc 2
  [[ $output == *dang* ]]
  grep -Eq '^[0-9TZ:-]+ idle-hand error .*dang' "$FLAGS"
  expect_flags 1
  grep -q 'name=good pane=p2 ' "$FLAGS"
}

@test "errors reach FLAG_LOG" {
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  printf '1\n' > "$T/herdr_rc"
  at "$T0"
  expect_rc 2
  [ "$(wc -l < "$FLAGS" | tr -d ' ')" = 1 ]
  grep -Eq '^[0-9TZ:-]+ idle-hand error .*herdr' "$FLAGS"
  : > "$FLAGS"
  printf '0\n' > "$T/herdr_rc"
  agents stuck:p1:idle:1
  mkdir "$T/queue/stuck.txt"
  at "$T0"
  at $((T0 + 20 * 60))
  expect_rc 2
  grep -Eq '^[0-9TZ:-]+ idle-hand error .*stuck' "$FLAGS"
  expect_flags 0
}

@test "jq not found is rc 2 naming jq" {
  local c p nb="$T/nojq"
  mkdir -p "$nb"
  for c in bash env date mkdir cat tr sed awk grep head tail cut sort wc stat chmod mktemp mv cp printf dirname basename id uname touch tee ls rmdir; do
    if p=$(command -v "$c") && [[ $p == /* ]]; then ln -sf "$p" "$nb/$c"; fi
  done
  ln -sf "$T/bin/herdr" "$nb/herdr"
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  export CK_IDLE_NOW=$T0
  PATH="$nb" run "$BASH_BIN" "$TOOL" --config "$CFG"
  expect_rc 2
  [[ $output == *jq* ]]
  expect_flags 0
}

@test "a non-integer CK_IDLE_NOW is rc 2" {
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  at abc
  expect_rc 2
  at 12.5
  expect_rc 2
  expect_flags 0
}

@test "NOTIFY's file is STATE_DIR/.notify, reused" {
  cat > "$T/notify-arg.sh" << 'EOS'
#!/bin/sh
echo "$1" >> "$T/notify.args"
exit 0
EOS
  chmod +x "$T/notify-arg.sh"
  write_config "NOTIFY=$T/notify-arg.sh"
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  at "$T0"
  at $((T0 + 20 * 60))
  expect_rc 1
  agents hand1:p1:idle:6
  at $((T0 + 25 * 60))
  at $((T0 + 45 * 60))
  expect_rc 1
  expect_flags 2
  [ "$(wc -l < "$T/notify.args" | tr -d ' ')" = 2 ]
  [ "$(sed -n 1p "$T/notify.args")" = "$STATE/.notify" ]
  [ "$(sed -n 2p "$T/notify.args")" = "$STATE/.notify" ]
  [ -z "$(ls -A "$STATE" | grep '^\.notify\.' || true)" ]
}

@test "an existing STATE_DIR with loose permissions is set to 700" {
  mkdir -p "$STATE"
  chmod 755 "$STATE"
  [ "$(mode_of "$STATE")" = 755 ]
  agents hand1:p1:idle:5
  at "$T0"
  expect_rc 0
  [ "$(mode_of "$STATE")" = 700 ]
}

@test "config: a relative QUEUE_DIR that exists from the working directory is still rc 2" {
  cd "$T"
  mkdir -p queue
  {
    echo "QUEUE_DIR=queue"
    echo "STATE_DIR=$STATE"
    echo "FLAG_LOG=$FLAGS"
  } > "$CFG"
  agents hand1:p1:idle:5
  at "$T0"
  expect_rc 2
  [[ $output == *QUEUE_DIR* ]]
  [[ $output == *absolute* ]]
  [ -z "$(ls -A "$STATE" 2> /dev/null)" ]
}

# The run lock does not depend on mkdir being exclusive.
@test "a held run lock directory stops the run even when mkdir says it won" {
  cp "$REPO/tests/stubs/lenient-mkdir" "$T/bin/mkdir"
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  mkdir -p "$STATE/.lock"
  at "$T0"
  expect_rc 2
  [[ $output == *lock* ]]
  [ ! -e "$STATE/hand1" ]
  [ -d "$STATE/.lock" ]
}

@test "a held run lock file stops the run and is left alone" {
  agents hand1:p1:idle:5
  queue hand1 "task-1 a"
  mkdir -p "$STATE"
  : > "$STATE/.lock"
  at "$T0"
  expect_rc 2
  [[ $output == *lock* ]]
  [ ! -e "$STATE/hand1" ]
  [ -f "$STATE/.lock" ]
}
