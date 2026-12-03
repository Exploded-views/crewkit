#!/usr/bin/env bats
# plugins/statusline-bridge/bin/statusline-bridge: chains the existing statusline unchanged and appends
# one JSON line to a local event log whenever the rate-limit windows Claude Code passes on stdin change.

: "${BATS_TEST_TIMEOUT:=60}"
export BATS_TEST_TIMEOUT

bats_require_minimum_version 1.5.0

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)
  BRIDGE=$REPO/plugins/statusline-bridge/bin/statusline-bridge
  export HOME=$BATS_TEST_TMPDIR/home
  mkdir -p "$HOME"
  STATE=$BATS_TEST_TMPDIR/state
  export CREWKIT_STATE_DIR=$STATE
  LOG=$STATE/rate-limits.jsonl
  unset CREWKIT_STATUSLINE_LOG CREWKIT_STATUSLINE_CHAIN CREWKIT_HAND_ID CREWKIT_ACCOUNT
  export CREWKIT_STATUSLINE_NOW=2026-11-04T10:00:00Z
  # network tools that fail the test if anything calls them
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  for t in curl ssh nc wget; do
    printf '#!/bin/sh\necho called >> "%s/net-called"\nexit 1\n' "$BATS_TEST_TMPDIR" > "$BATS_TEST_TMPDIR/bin/$t"
    chmod +x "$BATS_TEST_TMPDIR/bin/$t"
  done
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

# payload FIVE_PCT FIVE_RESET SEVEN_PCT SEVEN_RESET: the JSON Claude Code sends, with fields that must not leak.
payload() {
  printf '{"session_id":"s-123","transcript_path":"/work/secret-project/t.jsonl","cwd":"/work/secret-project","model":{"id":"m","display_name":"M"},"workspace":{"current_dir":"/work/secret-project"},"cost":{"total_cost_usd":1.5},"rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":%s},"seven_day":{"used_percentage":%s,"resets_at":%s}}}' "$1" "$2" "$3" "$4"
}

@test "the bridge exists and is executable" {
  [ -x "$BRIDGE" ]
}

@test "the chained statusline's output is printed unchanged, byte for byte, with no trailing newline added" {
  export CREWKIT_STATUSLINE_CHAIN="printf 'line one\\nline two  '"
  printf 'line one\nline two  ' > "$BATS_TEST_TMPDIR/expected"
  payload 10 1000 20 2000 | "$BRIDGE" > "$BATS_TEST_TMPDIR/out"
  cmp "$BATS_TEST_TMPDIR/expected" "$BATS_TEST_TMPDIR/out"
}

@test "the chained statusline gets the same stdin, byte for byte" {
  export CREWKIT_STATUSLINE_CHAIN="cat > '$BATS_TEST_TMPDIR/seen'"
  payload 10 1000 20 2000 > "$BATS_TEST_TMPDIR/in"
  "$BRIDGE" < "$BATS_TEST_TMPDIR/in"
  cmp "$BATS_TEST_TMPDIR/in" "$BATS_TEST_TMPDIR/seen"
}

@test "the chained statusline runs through sh -c, so it may have arguments and quotes" {
  export CREWKIT_STATUSLINE_CHAIN="echo 'a b' \"c d\" | tr a-z A-Z"
  run "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  [ "$status" -eq 0 ]
  [ "$output" = "A B C D" ]
}

@test "with no chain set, nothing is printed and the exit is 0" {
  run "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a failing chained statusline does not fail the bridge, and its output is still shown" {
  export CREWKIT_STATUSLINE_CHAIN="echo partial; exit 7"
  run "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  [ "$status" -eq 0 ]
  [ "$output" = "partial" ]
  [ -f "$LOG" ]
}

@test "a chained statusline that hangs is stopped at its timeout; the bridge still logs and exits 0" {
  export CREWKIT_STATUSLINE_CHAIN="exec sleep 30" CREWKIT_STATUSLINE_CHAIN_TIMEOUT=1
  start=$SECONDS
  run "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ $((SECONDS - start)) -lt 10 ]
  [ -f "$LOG" ]
}

@test "a timeout that is zero, negative or not a number is the default: the chain still runs" {
  export CREWKIT_STATUSLINE_CHAIN="echo shown"
  local t
  for t in 0 -1 x ""; do
    CREWKIT_STATUSLINE_CHAIN_TIMEOUT=$t run "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
    [ "$status" -eq 0 ]
    [ "$output" = "shown" ]
  done
}

@test "the first sighting appends one line with exactly the hand, account, two windows and a timestamp" {
  export CREWKIT_HAND_ID=hand-1 CREWKIT_ACCOUNT=acct-1
  run "$BRIDGE" <<<"$(payload 12.5 1793800000 40 1794200000)"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$LOG" | tr -d ' ')" -eq 1 ]
  run python3 -c '
import json, sys
d = json.loads(open(sys.argv[1]).read())
assert sorted(d) == ["account", "five_hour", "hand", "seven_day", "ts"], sorted(d)
assert d["hand"] == "hand-1" and d["account"] == "acct-1"
assert d["ts"] == "2026-11-04T10:00:00Z", d["ts"]
assert d["five_hour"] == {"used_percentage": 12.5, "resets_at": 1793800000}, d["five_hour"]
assert d["seven_day"] == {"used_percentage": 40, "resets_at": 1794200000}, d["seven_day"]
' "$LOG"
  [ "$status" -eq 0 ]
}

@test "hand and account default to unknown, and a hand with odd characters is made safe" {
  run "$BRIDGE" <<<"$(payload 1 1 2 2)"
  [ "$status" -eq 0 ]
  grep -q '"hand": "unknown"' "$LOG"
  grep -q '"account": "unknown"' "$LOG"
  export CREWKIT_HAND_ID='a b/../c"d' CREWKIT_ACCOUNT=$'x\ny'
  run "$BRIDGE" <<<"$(payload 3 3 4 4)"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$LOG" | tr -d ' ')" -eq 2 ]
  python3 -c '
import json, re, sys
for line in open(sys.argv[1]):
    d = json.loads(line)
    assert re.fullmatch(r"[A-Za-z0-9._-]+", d["hand"]) and re.fullmatch(r"[A-Za-z0-9._-]+", d["account"]), d
' "$LOG"
}

@test "an unchanged reading appends nothing; a change in any one value appends a line" {
  export CREWKIT_HAND_ID=h1 CREWKIT_ACCOUNT=a1
  "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  [ "$(wc -l < "$LOG" | tr -d ' ')" -eq 1 ]
  "$BRIDGE" <<<"$(payload 11 1000 20 2000)"
  [ "$(wc -l < "$LOG" | tr -d ' ')" -eq 2 ]
  "$BRIDGE" <<<"$(payload 11 1001 20 2000)"
  [ "$(wc -l < "$LOG" | tr -d ' ')" -eq 3 ]
  "$BRIDGE" <<<"$(payload 11 1001 21 2000)"
  [ "$(wc -l < "$LOG" | tr -d ' ')" -eq 4 ]
  "$BRIDGE" <<<"$(payload 11 1001 21 2001)"
  [ "$(wc -l < "$LOG" | tr -d ' ')" -eq 5 ]
}

@test "the last reading is kept per hand: two hands with the same numbers both log once" {
  export CREWKIT_ACCOUNT=a1
  CREWKIT_HAND_ID=h1 "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  CREWKIT_HAND_ID=h2 "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  CREWKIT_HAND_ID=h1 "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  [ "$(wc -l < "$LOG" | tr -d ' ')" -eq 2 ]
}

@test "a reading that changes and then returns to an earlier value is logged again" {
  export CREWKIT_HAND_ID=h1 CREWKIT_ACCOUNT=a1
  "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  "$BRIDGE" <<<"$(payload 50 1000 20 2000)"
  "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  [ "$(wc -l < "$LOG" | tr -d ' ')" -eq 3 ]
}

@test "no rate_limits, or null ones, log nothing but still chain" {
  export CREWKIT_STATUSLINE_CHAIN="echo shown"
  run "$BRIDGE" <<<'{"session_id":"s","cwd":"/x"}'
  [ "$status" -eq 0 ]
  [ "$output" = "shown" ]
  run "$BRIDGE" <<<'{"rate_limits":null}'
  [ "$output" = "shown" ]
  run "$BRIDGE" <<<'{"rate_limits":{}}'
  [ "$output" = "shown" ]
  [ ! -e "$LOG" ]
}

@test "one window alone is logged, the other as null" {
  run "$BRIDGE" <<<'{"rate_limits":{"five_hour":{"used_percentage":5,"resets_at":99}}}'
  [ "$status" -eq 0 ]
  python3 -c '
import json, sys
d = json.loads(open(sys.argv[1]).read())
assert d["five_hour"] == {"used_percentage": 5, "resets_at": 99} and d["seven_day"] is None, d
' "$LOG"
}

@test "a window with a value that is not a number is logged as null, and booleans are not numbers" {
  run "$BRIDGE" <<<'{"rate_limits":{"five_hour":{"used_percentage":"lots","resets_at":1},"seven_day":{"used_percentage":true,"resets_at":2}}}'
  [ "$status" -eq 0 ]
  [ ! -e "$LOG" ] || python3 -c '
import json, sys
for line in open(sys.argv[1]):
    d = json.loads(line)
    assert d["five_hour"] is None and d["seven_day"] is None, d
' "$LOG"
}

@test "malformed stdin: the chained statusline still gets it, nothing is logged, the exit is 0" {
  export CREWKIT_STATUSLINE_CHAIN="cat"
  run "$BRIDGE" <<<'{not json'
  [ "$status" -eq 0 ]
  [ "$output" = "{not json" ]
  [ ! -e "$LOG" ]
  run "$BRIDGE" < /dev/null
  [ "$status" -eq 0 ]
}

@test "the log line carries nothing else from the input: no paths, session, model or cost" {
  export CREWKIT_HAND_ID=h1 CREWKIT_ACCOUNT=a1
  "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  [ -f "$LOG" ]
  ! grep -q -e secret-project -e s-123 -e total_cost -e display_name -e transcript "$LOG" || return 1
  [ -z "$(grep -e secret-project -e s-123 -e total_cost -e display_name -e transcript "$LOG" || true)" ]
  # nor the state kept beside it
  [ -z "$(grep -rl -e secret-project -e s-123 -e total_cost "$STATE" || true)" ]
}

@test "the state directory is private (0700) and the log file is 0600" {
  "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  [ "$(stat -c %a "$STATE" 2>/dev/null || stat -f %Lp "$STATE")" = 700 ]
  [ "$(stat -c %a "$LOG" 2>/dev/null || stat -f %Lp "$LOG")" = 600 ]
}

@test "CREWKIT_STATUSLINE_LOG names another log file" {
  export CREWKIT_STATUSLINE_LOG=$BATS_TEST_TMPDIR/elsewhere/events.jsonl
  "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  [ -f "$CREWKIT_STATUSLINE_LOG" ]
  [ ! -e "$LOG" ]
}

@test "a log path that is a symbolic link is not written through; the chain still runs and the exit is 0" {
  mkdir -p "$STATE"
  : > "$BATS_TEST_TMPDIR/victim"
  ln -s "$BATS_TEST_TMPDIR/victim" "$LOG"
  export CREWKIT_STATUSLINE_CHAIN="echo shown"
  run "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  [ "$status" -eq 0 ]
  [ "$output" = "shown" ]
  [ ! -s "$BATS_TEST_TMPDIR/victim" ]
}

@test "an unwritable log directory does not break the statusline" {
  export CREWKIT_STATUSLINE_LOG=/proc/nope/dir/events.jsonl
  export CREWKIT_STATUSLINE_CHAIN="echo shown"
  run "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  [ "$status" -eq 0 ]
  [ "$output" = "shown" ]
}

@test "twenty bridges at once leave twenty whole JSON lines" {
  export CREWKIT_ACCOUNT=a1
  local i pids=()
  for i in $(seq 1 20); do
    CREWKIT_HAND_ID="h$i" "$BRIDGE" <<<"$(payload "$i" 1000 20 2000)" 3>&- &
    pids+=($!)
  done
  # not a bare wait: bats' own timeout watchdog is a background job of the test, and wait would wait for it
  wait "${pids[@]}"
  [ "$(wc -l < "$LOG" | tr -d ' ')" -eq 20 ]
  python3 -c '
import json, sys
hands = set()
for line in open(sys.argv[1]):
    hands.add(json.loads(line)["hand"])
assert len(hands) == 20, hands
' "$LOG"
}

mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

@test "NaN and Infinity are not readings: they are logged as null, and a line is never invalid JSON" {
  run "$BRIDGE" <<<'{"rate_limits":{"five_hour":{"used_percentage":NaN,"resets_at":1},"seven_day":{"used_percentage":Infinity,"resets_at":-Infinity}}}'
  [ "$status" -eq 0 ]
  [ ! -e "$LOG" ]
  run "$BRIDGE" <<<'{"rate_limits":{"five_hour":{"used_percentage":5,"resets_at":NaN},"seven_day":{"used_percentage":NaN,"resets_at":1}}}'
  [ "$status" -eq 0 ]
  python3 -c '
import json, sys
for line in open(sys.argv[1]):
    d = json.loads(line, parse_constant=lambda c: (_ for _ in ()).throw(ValueError(c)))
    assert d["five_hour"] == {"used_percentage": 5, "resets_at": None} and d["seven_day"] is None, d
' "$LOG"
}

@test "a closed stdin, a huge payload and deeply nested JSON all exit 0, and the chain still runs" {
  export CREWKIT_STATUSLINE_CHAIN="echo shown"
  # closed inside a fresh shell: bats's own file descriptors would fill a descriptor 0 closed here
  run bash -c 'exec "$0" <&-' "$BRIDGE"
  [ "$status" -eq 0 ]
  [ "$output" = "shown" ]
  # not every system leaves the interpreter without a stdin for a closed descriptor, so say it directly
  run python3 -c 'import runpy, sys; sys.stdin = None; sys.argv = sys.argv[1:]; runpy.run_path(sys.argv[0], run_name="__main__")' "$BRIDGE"
  [ "$status" -eq 0 ]
  [ "$output" = "shown" ]
  python3 -c 'print("[" * 200000)' > "$BATS_TEST_TMPDIR/deep"
  run "$BRIDGE" < "$BATS_TEST_TMPDIR/deep"
  [ "$status" -eq 0 ]
  [ "$output" = "shown" ]
  python3 -c 'print("{\"x\": \"" + "a" * 5000000 + "\"}")' > "$BATS_TEST_TMPDIR/huge"
  run "$BRIDGE" < "$BATS_TEST_TMPDIR/huge"
  [ "$status" -eq 0 ]
  [ "$output" = "shown" ]
  [ ! -e "$LOG" ]
}

@test "a reader that has already closed the pipe does not make the bridge fail" {
  # the chain is slow, so the reader (true) is long gone when the output is written
  export CREWKIT_STATUSLINE_CHAIN="sleep 1; echo shown"
  payload 10 1000 20 2000 | "$BRIDGE" | true
  [ "${PIPESTATUS[1]}" -eq 0 ]
}

@test "a log directory that already exists keeps its mode; the last-reading files are private" {
  mkdir -p "$STATE"
  chmod 755 "$STATE"
  "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  [ "$(mode_of "$STATE")" = 755 ]
  [ -f "$LOG" ]
  local f
  for f in "$STATE"/statusline-bridge-last/*; do
    [ "$(mode_of "$f")" = 600 ]
  done
  [ "$(mode_of "$STATE/statusline-bridge-last")" = 700 ]
}

@test "nothing reaches the network" {
  export CREWKIT_STATUSLINE_CHAIN="echo shown"
  "$BRIDGE" <<<"$(payload 10 1000 20 2000)"
  [ ! -e "$BATS_TEST_TMPDIR/net-called" ]
}

@test "--print-install prints the settings snippet with the bridge's own path and writes nothing" {
  run "$BRIDGE" --print-install
  [ "$status" -eq 0 ]
  [[ $output == *'"statusLine"'* ]]
  [[ $output == *"$BRIDGE"* ]]
  [[ $output == *CREWKIT_STATUSLINE_CHAIN* ]]
  [ -z "$(find "$HOME" -type f)" ]
  [ ! -e "$STATE" ]
}

@test "--print-install quotes a path with spaces, so the settings entry runs as one command" {
  mkdir -p "$BATS_TEST_TMPDIR/dir with space/bin"
  cp "$BRIDGE" "$BATS_TEST_TMPDIR/dir with space/bin/statusline-bridge"
  run "$BATS_TEST_TMPDIR/dir with space/bin/statusline-bridge" --print-install
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -v '^#' > "$BATS_TEST_TMPDIR/entry.json"
  python3 -c '
import json, shlex, sys
command = json.load(open(sys.argv[1]))["statusLine"]["command"]
assert shlex.split(command) == [sys.argv[2]], (command, shlex.split(command))
' "$BATS_TEST_TMPDIR/entry.json" "$BATS_TEST_TMPDIR/dir with space/bin/statusline-bridge"
}

@test "an unknown option is a usage error (64) and prints nothing on stdout" {
  run --separate-stderr "$BRIDGE" --frobnicate
  [ "$status" -eq 64 ]
  [ -z "$output" ]
}

@test "the plugin has a manifest and a README, and is listed in the marketplace" {
  python3 -c '
import json, sys
m = json.load(open(sys.argv[1] + "/plugins/statusline-bridge/.claude-plugin/plugin.json"))
assert m["name"] == "statusline-bridge", m
k = json.load(open(sys.argv[1] + "/.claude-plugin/marketplace.json"))
assert any(p["name"] == "statusline-bridge" and p["source"] == "./plugins/statusline-bridge" for p in k["plugins"])
' "$REPO"
  [ -f "$REPO/plugins/statusline-bridge/README.md" ]
}
