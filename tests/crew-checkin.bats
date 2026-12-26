#!/usr/bin/env bats
# The crew-checkin PostToolUse hook, run the way Claude Code runs it: the hook's JSON on stdin.

bats_require_minimum_version 1.5.0

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  export CLAUDE_PLUGIN_ROOT="$REPO/plugins/crew-checkin"
  HOOK="$CLAUDE_PLUGIN_ROOT/bin/checkin-hook"
  export HOME="$BATS_TEST_TMPDIR/home"
  export XDG_STATE_HOME="$BATS_TEST_TMPDIR/state"
  mkdir -p "$HOME/.claude"
  STATE="$XDG_STATE_HOME/crewkit/checkin"
  SID=test-session-1
  NOW=$(date +%s)
}

# hook JSON: run the hook with JSON on stdin; output is what it printed.
hook() { run --separate-stderr bash -c '"$1" <<<"$2"' _ "$HOOK" "$1"; }

# send_ok BODY [SID]: a bus send the server accepted.
send_ok() {
  jq -nc --arg s "${2:-$SID}" --arg b "$1" '{session_id: $s, hook_event_name: "PostToolUse",
    tool_name: "mcp__yo-human-bus__send", tool_input: {writer: "w1", kind: "info", body: $b},
    tool_response: [{type: "text", text: ({v: 1, message: {seq: 7, writer: "w1", kind: "info", body: $b}, outcome: "created"} | tojson)}]}'
}
# send_failed BODY: a bus send the server refused.
send_failed() {
  jq -nc --arg s "$SID" --arg b "$1" '{session_id: $s, hook_event_name: "PostToolUse",
    tool_name: "mcp__yo-human-bus__send", tool_input: {writer: "w1", kind: "info", body: $b},
    tool_response: [{type: "text", text: ({v: 1, error: {code: "invalid", what: "body"}} | tojson)}]}'
}
# send_superseded BODY: a bus send that revised a standing message (a new rev).
send_superseded() {
  jq -nc --arg s "$SID" --arg b "$1" '{session_id: $s, hook_event_name: "PostToolUse",
    tool_name: "mcp__yo-human-bus__send", tool_input: {writer: "w1", kind: "info", body: $b},
    tool_response: [{type: "text", text: ({v: 1, message: {seq: 8, rev: 2, writer: "w1", kind: "info", body: $b}, outcome: "superseded"} | tojson)}]}'
}
# yh_send COMMAND OUTCOME BODY: a Bash call of the yo-human CLI, its stdout one line of the bus's JSON.
yh_send() {
  local out
  out=$(jq -nc --arg o "$2" --arg b "$3" '{v: 1, message: {seq: 9, writer: "w1", kind: "info", body: $b}, outcome: $o}')
  bash_call "$1" "$out"
}
# bash_call COMMAND STDOUT: any other tool call.
bash_call() {
  jq -nc --arg s "${3:-$SID}" --arg c "$1" --arg o "$2" '{session_id: $s, hook_event_name: "PostToolUse",
    tool_name: "Bash", tool_input: {command: $c}, tool_response: {stdout: $o, stderr: "", interrupted: false}}'
}
# stamp FIRST LAST REMINDED: the session's state, as epoch seconds.
stamp() { mkdir -p "$STATE"; printf '%s %s %s\n' "$1" "$2" "$3" > "$STATE/$SID"; }
fields() { cat "$STATE/$SID"; }
reminded() { grep -q 'check-in' <<<"$output" && jq -e '.hookSpecificOutput.hookEventName == "PostToolUse"' <<<"$output" >/dev/null; }

@test "a session that never sent on the bus is never reminded and leaves no state" {
  hook "$(bash_call 'ls' '')"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$STATE/$SID" ]
}

@test "a successful send joins the crew: the clock starts then, with no check-in yet" {
  hook "$(send_ok 'pushed branch x')"
  [ "$status" -eq 0 ]
  read -r f l r < "$STATE/$SID"
  [ $((NOW - f)) -le 5 ]
  [ "$l" = 0 ]
  [ "$r" = 0 ]
}

@test "a successful send whose body starts the prefix stamps the check-in" {
  stamp $((NOW - 7200)) 0 0
  hook "$(send_ok 'checkin: working: x | blocked: none | next: y')"
  read -r f l r < "$STATE/$SID"
  [ "$f" = $((NOW - 7200)) ]
  [ $((NOW - l)) -le 5 ]
  [ -z "$output" ]
}

@test "a refused send stamps nothing, not even crew membership" {
  hook "$(send_failed 'checkin: working: x')"
  [ "$status" -eq 0 ]
  [ ! -e "$STATE/$SID" ]
  stamp $((NOW - 7200)) $((NOW - 7200)) 0
  hook "$(send_failed 'checkin: working: x')"
  read -r f l r < "$STATE/$SID"
  [ "$l" = $((NOW - 7200)) ]
}

@test "an echo of a check-in, with a created outcome in its output, stamps nothing" {
  stamp $((NOW - 7200)) $((NOW - 7200)) 0
  hook "$(bash_call "echo 'checkin: working: x'" '{"outcome":"created","message":{"body":"checkin: working: x"}}')"
  read -r f l r < "$STATE/$SID"
  [ "$l" = $((NOW - 7200)) ]
}

@test "another bus tool whose result reads like an accepted check-in stamps nothing" {
  stamp $((NOW - 7200)) $((NOW - 7200)) 0
  hook "$(send_ok 'checkin: working: x' | jq -c '.tool_name = "mcp__yo-human-bus__item"')"
  read -r f l r < "$STATE/$SID"
  [ "$l" = $((NOW - 7200)) ]
  rm "$STATE/$SID"
  hook "$(send_ok 'checkin: working: x' | jq -c '.tool_name = "Read"')"
  [ ! -e "$STATE/$SID" ]
}

@test "a revised check-in (outcome superseded) stamps too" {
  stamp $((NOW - 7200)) $((NOW - 7200)) 0
  hook "$(send_superseded 'checkin: working: x')"
  read -r f l r < "$STATE/$SID"
  [ $((NOW - l)) -le 5 ]
}

@test "the send tool's name comes from checkin.send_tools; by default yo-human-bus" {
  hook "$(send_ok 'checkin: x')"
  read -r f l r < "$STATE/$SID"
  [ $((NOW - l)) -le 5 ]
  rm "$STATE/$SID"
  printf -- '---\ncheckin.send_tools: "mcp__my-bus__send mcp__plugin_*_my-bus__send"\n---\n' > "$HOME/.claude/crewkit.md"
  hook "$(send_ok 'checkin: x' | jq -c '.tool_name = "mcp__plugin_z_my-bus__send"')"
  read -r f l r < "$STATE/$SID"
  [ $((NOW - l)) -le 5 ]
  rm "$STATE/$SID"
  hook "$(send_ok 'checkin: x')"
  [ ! -e "$STATE/$SID" ]
}

@test "a Bash yo-human send --hosted that the bus accepted stamps, read from its stdout" {
  hook "$(yh_send "yo-human send --hosted --kind info --as w1 --id w1-3 --rev 1 --to lead --needs none --body 'checkin: working: a | blocked: none | next: b'" created 'checkin: working: a | blocked: none | next: b')"
  read -r f l r < "$STATE/$SID"
  [ $((NOW - l)) -le 5 ]
  stamp $((NOW - 7200)) $((NOW - 7200)) 0
  hook "$(yh_send "$HOME/.local/bin/yo-human send --hosted --kind info --body-file /tmp/b.txt" superseded 'checkin: working: c')"
  read -r f l r < "$STATE/$SID"
  [ $((NOW - l)) -le 5 ]
}

@test "a Bash yo-human send the bus refused, or another yo-human command, or another program, stamps nothing" {
  stamp $((NOW - 7200)) $((NOW - 7200)) 0
  hook "$(bash_call "yo-human send --hosted --kind info --body 'checkin: x'" '{"v":1,"error":{"code":"invalid","what":"body"}}')"
  hook "$(yh_send "yo-human inbox --hosted --as w1" created 'checkin: x')"
  hook "$(yh_send "echo yo-human send --hosted" created 'checkin: x')"
  hook "$(yh_send "other-cli send --hosted --kind info --body 'checkin: x'" created 'checkin: x')"
  hook "$(yh_send "/opt/yo-human-x/bin/tool send --hosted" created 'checkin: x')"
  hook "$(yh_send "yo-human send --kind info" created 'checkin: x')"
  read -r f l r < "$STATE/$SID"
  [ "$l" = $((NOW - 7200)) ]
}

@test "a send whose body only contains the prefix later on is not a check-in" {
  stamp $((NOW - 7200)) $((NOW - 7200)) 0
  hook "$(send_ok 'not a checkin: really')"
  read -r f l r < "$STATE/$SID"
  [ "$l" = $((NOW - 7200)) ]
}

@test "overdue (55 minutes by default): any call reminds, as PostToolUse additionalContext" {
  stamp $((NOW - 7200)) $((NOW - 55 * 60 - 5)) 0
  hook "$(bash_call 'ls' '')"
  [ "$status" -eq 0 ]
  reminded
  read -r f l r < "$STATE/$SID"
  [ $((NOW - r)) -le 5 ]
}

@test "not yet due: no reminder" {
  stamp $((NOW - 7200)) $((NOW - 54 * 60)) 0
  hook "$(bash_call 'ls' '')"
  [ -z "$output" ]
}

@test "a crew session with no check-in yet is due 55 minutes after it joined" {
  stamp $((NOW - 50 * 60)) 0 0
  hook "$(bash_call 'ls' '')"
  [ -z "$output" ]
  stamp $((NOW - 56 * 60)) 0 0
  hook "$(bash_call 'ls' '')"
  reminded
}

@test "a reminder at most once per 5 minutes while overdue" {
  stamp $((NOW - 7200)) $((NOW - 7200)) $((NOW - 240))
  hook "$(bash_call 'ls' '')"
  [ -z "$output" ]
  stamp $((NOW - 7200)) $((NOW - 7200)) $((NOW - 301))
  hook "$(bash_call 'ls' '')"
  reminded
}

@test "a non-check-in send while overdue still reminds" {
  stamp $((NOW - 7200)) $((NOW - 7200)) 0
  hook "$(send_ok 'pushed branch x')"
  reminded
}

@test "checkin.minutes, checkin.prefix and checkin.to come from the user settings file" {
  printf -- '---\ncheckin.minutes: 10\ncheckin.prefix: "hourly:"\ncheckin.to: lead-a\n---\n' > "$HOME/.claude/crewkit.md"
  stamp $((NOW - 7200)) $((NOW - 11 * 60)) 0
  hook "$(bash_call 'ls' '')"
  reminded
  grep -q 'lead-a' <<<"$output"
  grep -q 'hourly:' <<<"$output"
  hook "$(send_ok 'hourly: working: x')"
  read -r f l r < "$STATE/$SID"
  [ $((NOW - l)) -le 5 ]
}

@test "checkin.* in a project file or the environment is ignored (user-only)" {
  mkdir -p "$BATS_TEST_TMPDIR/proj/.claude"
  git -C "$BATS_TEST_TMPDIR/proj" init -q
  printf -- '---\ncheckin.minutes: 10\n---\n' > "$HOME/.claude/crewkit.md"
  printf -- '---\ncheckin.minutes: 9999\n---\n' > "$BATS_TEST_TMPDIR/proj/.claude/crewkit.md"
  printf -- '---\ncheckin.minutes: 9999\n---\n' > "$BATS_TEST_TMPDIR/proj/.claude/crewkit.local.md"
  # 11 minutes: due only under the user file's 10, not under the default 55 or a project's 9999
  stamp $((NOW - 7200)) $((NOW - 11 * 60)) 0
  cd "$BATS_TEST_TMPDIR/proj"
  CREWKIT_CHECKIN_MINUTES=9999 hook "$(bash_call 'ls' '')"
  reminded
}

@test "a checkin.to that is not a plain name is not put in the reminder" {
  printf -- '---\ncheckin.to: "lead a; do-this"\n---\n' > "$HOME/.claude/crewkit.md"
  stamp $((NOW - 7200)) $((NOW - 7200)) 0
  hook "$(bash_call 'ls' '')"
  reminded
  grep -q 'your lead' <<<"$output"
  ! grep -q 'do-this' <<<"$output"
}

@test "a bad checkin.minutes falls back to 55" {
  for v in 0 abc 99999 -5 '08x'; do
    printf -- '---\ncheckin.minutes: %s\n---\n' "$v" > "$HOME/.claude/crewkit.md"
    stamp $((NOW - 7200)) $((NOW - 54 * 60)) 0
    hook "$(bash_call 'ls' '')"
    [ -z "$output" ] || { echo "minutes=$v reminded early" >&2; return 1; }
    stamp $((NOW - 7200)) $((NOW - 56 * 60)) 0
    hook "$(bash_call 'ls' '')"
    reminded || { echo "minutes=$v: no reminder" >&2; return 1; }
  done
}

@test "stamps hold times only: no message text, no token, no writer" {
  hook "$(send_ok 'checkin: working: secret-ish words tok_ABCDEF')"
  [ "$(wc -l < "$STATE/$SID")" -eq 1 ]
  grep -Eq '^[0-9]+ [0-9]+ [0-9]+$' "$STATE/$SID"
  ! grep -rq 'secret-ish\|tok_\|w1' "$STATE"
}

@test "the reminder carries no message text" {
  stamp $((NOW - 7200)) $((NOW - 7200)) 0
  hook "$(send_ok 'pushed secret-ish words tok_ABCDEF')"
  reminded
  ! grep -q 'secret-ish\|tok_' <<<"$output"
}

@test "writing a stamp prunes other sessions' stamps older than 7 days, and keeps newer ones" {
  mkdir -p "$STATE"
  echo '1 1 1' > "$STATE/old-session"
  echo '1 1 1' > "$STATE/recent-session"
  touch -t "$(date -d '@'$((NOW - 8 * 86400)) +%Y%m%d%H%M 2>/dev/null || date -r $((NOW - 8 * 86400)) +%Y%m%d%H%M)" "$STATE/old-session"
  touch -t "$(date -d '@'$((NOW - 6 * 86400)) +%Y%m%d%H%M 2>/dev/null || date -r $((NOW - 6 * 86400)) +%Y%m%d%H%M)" "$STATE/recent-session"
  hook "$(send_ok 'pushed x')"
  [ ! -e "$STATE/old-session" ]
  [ -e "$STATE/recent-session" ]
  [ -e "$STATE/$SID" ]
}

@test "a session id that is not a plain name is ignored: nothing written outside the state dir" {
  for id in '../escape' '../../escape' 'a/b' 'x y'; do
    hook "$(send_ok 'checkin: x' "$id")"
    [ "$status" -eq 0 ]
  done
  [ -z "$(find "$XDG_STATE_HOME" -type f 2>/dev/null)" ]
}

@test "a namespaced bus send (a plugin's MCP server) counts too" {
  hook "$(send_ok 'checkin: x' | jq -c '.tool_name = "mcp__plugin_crew_yo-human-bus__send"')"
  read -r f l r < "$STATE/$SID"
  [ $((NOW - l)) -le 5 ]
}

@test "a corrupt state file prints nothing on stderr and is started over" {
  mkdir -p "$STATE"
  for c in 'junk here' '1 2' '' '12 x 3' '1 2 3 4 5' "$(printf '\001\002')" '-1 -2 -3' \
    '99999999999999999999 1 1' '1 99999999999999999999 0' '08 09 1'; do
    printf '%s\n' "$c" > "$STATE/$SID"
    hook "$(bash_call 'ls' '')"
    [ "$status" -eq 0 ]
    [ -z "$stderr" ] || { echo "state '$c': $stderr" >&2; return 1; }
  done
}

@test "garbage on stdin, or an unreadable state file, exits 0 and prints nothing" {
  hook 'not json'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  mkdir -p "$STATE"
  echo 'junk here' > "$STATE/$SID"
  hook "$(bash_call 'ls' '')"
  [ "$status" -eq 0 ]
}

@test "hooks.json registers the hook for PostToolUse on every tool" {
  run jq -r '.hooks.PostToolUse[0].hooks[0].command' "$CLAUDE_PLUGIN_ROOT/hooks/hooks.json"
  [[ $output == *'${CLAUDE_PLUGIN_ROOT}/bin/checkin-hook'* ]]
}

# ---- heartbeats: Stop writes last_turn and next_by ----------------------------------
# The stamp is now "joined last_checkin last_reminder last_turn next_by" (epoch seconds). The hook
# reads time from `date +%s` (no seam), so these tests allow a few seconds of drift. A send with
# no heartbeat news still writes the three-field stamp (the "stamps hold times only" test above).

# stop_ev [SID]: the Stop event Claude Code sends when a session's turn ends.
stop_ev() {
  jq -nc --arg s "${1:-$SID}" '{session_id: $s, hook_event_name: "Stop", stop_hook_active: false, transcript_path: "/tmp/t.jsonl"}'
}
# stamp5 JOINED LAST_CHECKIN REMINDED LAST_TURN NEXT_BY: a five-field stamp.
stamp5() { mkdir -p "$STATE"; printf '%s %s %s %s %s\n' "$1" "$2" "$3" "$4" "$5" > "$STATE/$SID"; }
# iso_min EPOCH: EPOCH cut to the minute, as ISO 8601 UTC without seconds (2026-12-11T02:00Z).
iso_min() {
  local t=$(($1 / 60 * 60))
  date -u -d "@$t" +%Y-%m-%dT%H:%MZ 2> /dev/null || date -u -r "$t" +%Y-%m-%dT%H:%MZ
}
# near A B [TOL]: |A - B| <= TOL (default 5 seconds).
near() { local d=$(($1 - $2)); [ "${d#-}" -le "${3:-5}" ]; }

@test "heartbeat: a Stop for a joined session writes last_turn = now and next_by = now + checkin.minutes*60" {
  stamp $((NOW - 7200)) $((NOW - 600)) 0
  hook "$(stop_ev)"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(awk '{print NF}' "$STATE/$SID")" -eq 5 ]
  read -r j lc r lt nb < "$STATE/$SID"
  [ "$j" = $((NOW - 7200)) ]
  [ "$lc" = $((NOW - 600)) ]
  [ "$r" = 0 ]
  near "$lt" "$NOW"
  [ $((nb - lt)) -eq 3300 ]
  printf -- '---\ncheckin.minutes: 10\n---\n' > "$HOME/.claude/crewkit.md"
  stamp $((NOW - 7200)) $((NOW - 60)) 0
  hook "$(stop_ev)"
  read -r j lc r lt nb < "$STATE/$SID"
  [ $((nb - lt)) -eq 600 ]
}

@test "heartbeat: a check-in whose body holds next_by=<ISO 8601 UTC> sets next_by; a later Stop keeps it while it is in the future" {
  local want=$(((NOW + 7200) / 60 * 60))
  stamp $((NOW - 7200)) $((NOW - 600)) 0
  hook "$(send_ok "checkin: running the fullrun, next_by=$(iso_min "$want")")"
  [ "$status" -eq 0 ]
  read -r j lc r lt nb < "$STATE/$SID"
  [ "$j" = $((NOW - 7200)) ]
  near "$lc" "$NOW"
  [ "$nb" = "$want" ]
  hook "$(stop_ev)"
  [ "$status" -eq 0 ]
  [ "$(awk '{print NF}' "$STATE/$SID")" -eq 5 ]
  read -r j lc r lt nb < "$STATE/$SID"
  near "$lt" "$NOW"
  [ "$nb" = "$want" ]
}

@test "heartbeat: a next_by that is malformed, in the past, or more than 24 h ahead is ignored (the default stands)" {
  local bad
  for bad in 'tomorrow' '2026-13-45T99:00Z' "$(iso_min $((NOW - 3600)))" "$(iso_min $((NOW + 25 * 3600)))" \
    "$(iso_min $((NOW + 7200)))x" '20261211T0200Z' ''; do
    stamp $((NOW - 7200)) $((NOW - 600)) 0
    hook "$(send_ok "checkin: working: x, next_by=$bad")"
    [ "$status" -eq 0 ]
    # whatever the send stored, the next Stop leaves the default horizon, never the bad time
    hook "$(stop_ev)"
    read -r j lc r lt nb < "$STATE/$SID"
    near "$nb" $((NOW + 55 * 60)) 10 || { echo "next_by=$bad: got $nb, want about $((NOW + 55 * 60))" >&2; return 1; }
  done
}

@test "heartbeat: a check-in holding the word idle sets next_by = now + checkin.idle_minutes*60 (default 240)" {
  stamp $((NOW - 7200)) $((NOW - 600)) 0
  hook "$(send_ok 'checkin: idle, nothing to do')"
  read -r j lc r lt nb < "$STATE/$SID"
  near "${nb:-0}" $((NOW + 240 * 60))
  # a setting changes the horizon
  printf -- '---\ncheckin.idle_minutes: 30\n---\n' > "$HOME/.claude/crewkit.md"
  stamp $((NOW - 7200)) $((NOW - 600)) 0
  hook "$(send_ok 'checkin: working: x | blocked: none | next: idle until ten')"
  read -r j lc r lt nb < "$STATE/$SID"
  near "${nb:-0}" $((NOW + 30 * 60))
  # idle only as a word: "idleness" is not it
  stamp $((NOW - 7200)) $((NOW - 600)) 0
  hook "$(send_ok 'checkin: working: tuning the idleness probe')"
  read -r j lc r lt nb < "$STATE/$SID"
  if near "${nb:-0}" $((NOW + 30 * 60)); then return 1; fi
  # a body without the prefix does not set it either
  stamp $((NOW - 7200)) $((NOW - 600)) 0
  hook "$(send_ok 'pushed branch x, idle after this')"
  read -r j lc r lt nb < "$STATE/$SID"
  if near "${nb:-0}" $((NOW + 30 * 60)); then return 1; fi
}

@test "heartbeat: a Stop for a session that never joined writes no stamp" {
  hook "$(stop_ev)"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$STATE/$SID" ]
  [ -z "$(find "$XDG_STATE_HOME" -type f 2> /dev/null)" ]
  # once it joins (a send the bus accepted), its Stop writes the heartbeat
  hook "$(send_ok 'pushed branch x')"
  hook "$(stop_ev)"
  [ "$(awk '{print NF}' "$STATE/$SID")" -eq 5 ]
}

@test "heartbeat: an old three-field stamp is read (joined, last_checkin kept) and written back with five fields" {
  stamp $((NOW - 7200)) $((NOW - 600)) 0
  [ "$(awk '{print NF}' "$STATE/$SID")" -eq 3 ]
  hook "$(stop_ev)"
  [ "$status" -eq 0 ]
  [ "$(awk '{print NF}' "$STATE/$SID")" -eq 5 ]
  read -r j lc r lt nb < "$STATE/$SID"
  [ "$j" = $((NOW - 7200)) ]
  [ "$lc" = $((NOW - 600)) ]
  [ "$r" = 0 ]
  near "$lt" "$NOW"
  [ $((nb - lt)) -eq 3300 ]
  # a three-field stamp with no check-in yet keeps its joining time too
  stamp $((NOW - 1200)) 0 0
  hook "$(stop_ev)"
  read -r j lc r lt nb < "$STATE/$SID"
  [ "$j" = $((NOW - 1200)) ]
  [ "$lc" = 0 ]
  [ "$(awk '{print NF}' "$STATE/$SID")" -eq 5 ]
}

@test "heartbeat: Stop exits 0 with no output on bad JSON, a bad session id, and a missing jq" {
  # a good Stop does write (so the bad ones below are compared with a stamp that can change)
  stamp $((NOW - 7200)) $((NOW - 600)) 0
  hook "$(stop_ev)"
  [ "$(awk '{print NF}' "$STATE/$SID")" -eq 5 ]
  local before
  before=$(cat "$STATE/$SID")
  hook 'not json'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  hook '{"hook_event_name":"Stop"}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  local id
  for id in '../escape' '../../escape' 'a/b' 'x y'; do
    hook "$(stop_ev "$id")"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ -z "$stderr" ]
  done
  # an empty session id, built directly: stop_ev '' would fall back to $SID and be a valid Stop,
  # which rewrites last_turn whenever the clock has ticked a second since the Stop above.
  hook "$(jq -nc '{session_id: "", hook_event_name: "Stop", stop_hook_active: false, transcript_path: "/tmp/t.jsonl"}')"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -z "$stderr" ]
  [ "$(cat "$STATE/$SID")" = "$before" ]
  [ "$(find "$XDG_STATE_HOME" -type f ! -path "$STATE/$SID" 2> /dev/null | wc -l)" -eq 0 ]
  # no jq on PATH: nothing happens
  mkdir -p "$BATS_TEST_TMPDIR/nojq"
  local bb
  bb=$(command -v bash)
  run --separate-stderr "$bb" -c 'PATH=$4; "$3" "$1" <<<"$2"' _ "$HOOK" "$(stop_ev)" "$bb" "$BATS_TEST_TMPDIR/nojq"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat "$STATE/$SID")" = "$before" ]
}

@test "heartbeat: the stamp holds only digits and spaces after any heartbeat (no text from the body)" {
  local want=$(((NOW + 7200) / 60 * 60))
  hook "$(send_ok "checkin: idle secret-ish words tok_ABCDEF next_by=$(iso_min "$want") w1")"
  grep -Eq '^[0-9 ]+$' "$STATE/$SID"
  [ "$(wc -l < "$STATE/$SID")" -eq 1 ]
  hook "$(stop_ev)"
  grep -Eq '^[0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+$' "$STATE/$SID"
  [ "$(wc -l < "$STATE/$SID")" -eq 1 ]
  ! grep -rq 'secret-ish\|tok_\|w1\|idle\|next_by\|Z' "$STATE"
}

@test "heartbeat: hooks.json registers the hook for Stop as well as PostToolUse" {
  run jq -r '.hooks.Stop[0].hooks[0].command' "$CLAUDE_PLUGIN_ROOT/hooks/hooks.json"
  [ "$status" -eq 0 ]
  [[ $output == *'${CLAUDE_PLUGIN_ROOT}/bin/checkin-hook'* ]]
  run jq -r '.hooks.PostToolUse[0].hooks[0].command' "$CLAUDE_PLUGIN_ROOT/hooks/hooks.json"
  [[ $output == *'${CLAUDE_PLUGIN_ROOT}/bin/checkin-hook'* ]]
}

# ---- the Stop horizon, the reminder, and a jq without strptime ----------------------------------

# (guard; kills the mutant that deletes the -eq clause in the Stop rule) A Stop on a five-field
# stamp whose next_by is the previous turn's default moves it to about now + checkin.minutes*60.
@test "heartbeat: a Stop moves a next_by that is the previous turn's default; a self-set one that differs stays" {
  stamp5 $((NOW - 7200)) $((NOW - 600)) 0 $((NOW - 600)) $((NOW - 600 + 3300))
  hook "$(stop_ev)"
  [ "$status" -eq 0 ]
  read -r j lc r lt nb < "$STATE/$SID"
  near "$nb" $((NOW + 3300)) || { echo "got $nb, want about $((NOW + 3300))" >&2; return 1; }
  # (guard) a next_by that is ahead and is not that default stays
  stamp5 $((NOW - 7200)) $((NOW - 600)) 0 $((NOW - 600)) $((NOW + 7200))
  hook "$(stop_ev)"
  read -r j lc r lt nb < "$STATE/$SID"
  [ "$nb" = $((NOW + 7200)) ]
}

@test "reminder: the hook's own reminder is skipped while next_by is ahead" {
  local want=$(((NOW + 7200) / 60 * 60))
  stamp $((NOW - 7200)) $((NOW - 600)) 0
  hook "$(send_ok "checkin: running the fullrun, next_by=$(iso_min "$want")")"
  read -r j lc r lt nb < "$STATE/$SID"
  [ "$nb" = "$want" ]
  # the last check-in is 56 minutes back; next_by is still ahead: nothing is printed
  stamp5 "$j" $((NOW - 3360)) 0 0 "$nb"
  hook "$(bash_call 'ls' '')"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  # once next_by has passed, the reminder fires as before
  stamp5 "$j" $((NOW - 3360)) 0 0 $((NOW - 10))
  hook "$(bash_call 'ls' '')"
  reminded
}

@test "reminder: the Stop default does not hold back the reminder: a session that ends turns often is still reminded" {
  # a check-in 56 minutes back; the last turn ended 10 minutes ago and left the default next_by (lturn + 55 min)
  stamp5 $((NOW - 7200)) $((NOW - 3360)) 0 $((NOW - 600)) $((NOW - 600 + 3300))
  hook "$(bash_call 'ls' '')"
  [ "$status" -eq 0 ]
  reminded
}

@test "reminder: (guard) with no next_by (a three-field stamp) the reminder still fires" {
  stamp $((NOW - 7200)) $((NOW - 3360)) 0
  hook "$(bash_call 'ls' '')"
  [ "$status" -eq 0 ]
  reminded
}

@test "heartbeat: a jq that lacks strptime loses only next_by; the check-in still stamps" {
  local real
  real=$(command -v jq)
  mkdir -p "$BATS_TEST_TMPDIR/fakebin"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'for a in "$@"; do case $a in *strptime*) exit 3 ;; esac; done\n'
    printf 'exec %q "$@"\n' "$real"
  } > "$BATS_TEST_TMPDIR/fakebin/jq"
  chmod +x "$BATS_TEST_TMPDIR/fakebin/jq"
  local want=$(((NOW + 7200) / 60 * 60))
  stamp $((NOW - 7200)) $((NOW - 600)) 0
  PATH="$BATS_TEST_TMPDIR/fakebin:$PATH" hook "$(send_ok "checkin: running the fullrun, next_by=$(iso_min "$want")")"
  [ "$status" -eq 0 ]
  [ "$(awk '{print NF}' "$STATE/$SID")" -eq 3 ]
  read -r j lc r < "$STATE/$SID"
  [ "$j" = $((NOW - 7200)) ]
  near "$lc" "$NOW"
}

@test "heartbeat: (guard) next_by is read as UTC whatever the TZ" {
  local want=$(((NOW + 7200) / 60 * 60))
  stamp $((NOW - 7200)) $((NOW - 600)) 0
  TZ=America/New_York hook "$(send_ok "checkin: running the fullrun, next_by=$(iso_min "$want")")"
  read -r j lc r lt nb < "$STATE/$SID"
  [ "$nb" = "$want" ]
}

@test "heartbeat: (guard) a bad checkin.idle_minutes falls back to 240" {
  local v
  for v in abc 0 5000 99999; do
    printf -- '---\ncheckin.idle_minutes: %s\n---\n' "$v" > "$HOME/.claude/crewkit.md"
    stamp $((NOW - 7200)) $((NOW - 600)) 0
    hook "$(send_ok 'checkin: idle, nothing to do')"
    read -r j lc r lt nb < "$STATE/$SID"
    near "${nb:-0}" $((NOW + 240 * 60)) || { echo "idle_minutes=$v: got ${nb:-0}" >&2; return 1; }
  done
}
