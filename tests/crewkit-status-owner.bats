#!/usr/bin/env bats
# crewkit status, owner section (libexec/crewkit-status, libexec/ck/owner-api.py): the counts of the crewkit-app owner
# API after the node rows, read over GET /api/v1/meta and /api/v1/home only (docs/clients.md of crewkit-app).
# The server is tests/stubs/owner-api on 127.0.0.1, serving the vendored golden bodies of tests/fixtures/owner-api/;
# nothing here reaches a real host. CK_NOW is the bodies' generated_at (2026-12-02T12:00:00Z), so the oldest
# waiting item (2026-12-02T08:00:00Z) is 4h old. ssh and herdr are the stubs of tests/crewkit-helpers.bash.

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers
load owner-api-helpers

setup() {
  ck_setup
  export CK_NOW=1796212800
  SD=$BATS_TEST_TMPDIR/state
  R=$BATS_TEST_TMPDIR/registry
  oa_start
}

teardown() { oa_stop; }

# client_spoke: a bridge-only row, "clientspoke" (no registry needed for the table).
client_spoke() {
  herdr_session client-profile default 1 1
  herdr_agent client-profile default w1:p1 bridge idle
  user_setting "nodes.clientspoke.machine: client-profile" "nodes.clientspoke.bridge: bridge"
}

# valid: stdin validates against the status schema.
valid() { python3 -I "$REPO/tools/json-schema-check.py" "$REPO/schemas/crewkit.status.v1.json"; }
# row NAME: the table line of NAME.
row() { grep "^$1 " <<< "$output"; }

# py_log: a python3 first on PATH that logs its arguments to $BATS_TEST_TMPDIR/py.log; prints the directory.
py_log() {
  mkdir -p "$BATS_TEST_TMPDIR/pybin"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' "$BATS_TEST_TMPDIR/py.log" "$(command -v python3)" > "$BATS_TEST_TMPDIR/pybin/python3"
  chmod +x "$BATS_TEST_TMPDIR/pybin/python3"
  : > "$BATS_TEST_TMPDIR/py.log"
  printf '%s' "$BATS_TEST_TMPDIR/pybin"
}

# py_hang: a python3 first on PATH that sleeps 30 s, as the very process it records in $BATS_TEST_TMPDIR/hang.pid, when its
# script is owner-api.py, and runs the real python3 otherwise; prints the directory.
py_hang() {
  mkdir -p "$BATS_TEST_TMPDIR/hangbin"
  printf '#!/bin/sh\ncase "$*" in\n  *owner-api.py*) printf "%%s" "$$" > "%s"; exec sleep 30 ;;\nesac\nexec "%s" "$@"\n' \
    "$BATS_TEST_TMPDIR/hang.pid" "$(command -v python3)" > "$BATS_TEST_TMPDIR/hangbin/python3"
  chmod +x "$BATS_TEST_TMPDIR/hangbin/python3"
  printf '%s' "$BATS_TEST_TMPDIR/hangbin"
}

# no_bodies: nothing of a response body, no token and no title, url or id of an item is in the output or stderr.
no_bodies() {
  local all=$output$'\n'${stderr-}
  none -q "$OA_LEAK" <<< "$all"
  none -qF "$OA_TOKEN" <<< "$all"
  none -qE 'ob:el|example\.invalid|ev/general|title ob|unattributed' <<< "$all"
}

# req_clean: every request the stub saw was a GET of /api/v1/meta or /api/v1/home (no query, never needs-owner),
# with exactly the bearer token, no cookie and no If-None-Match.
req_clean() {
  oa_requests | jq -s -e --arg t "$OA_TOKEN" '
    all(.[]; .method == "GET" and (.path | test("^/api/v1/(meta|home)$"))
      and .headers.authorization == "Bearer " + $t
      and (.headers | has("cookie") | not) and (.headers | has("if-none-match") | not))' > /dev/null
}

# unavailable LABEL: the last "ck status" (table, run with --separate-stderr) is the one failure state.
unavailable() {
  [ "$status" -eq 69 ] || { echo "$1: status $status: $output $stderr"; return 1; }
  [ "$(grep -c '^OWNER' <<< "$output")" -eq 1 ] || { echo "$1: $output"; return 1; }
  [ "$(grep '^OWNER' <<< "$output")" = "OWNER  status unavailable" ] || { echo "$1: $output"; return 1; }
  [[ $output == *clientspoke*bridge-only* ]] || { echo "$1: node rows missing: $output"; return 1; }
  none -q ' open' <<< "$output"
  no_bodies
}

# ---- unset: nothing changes --------------------------------------------------------------------

@test "with owner_api.url unset there is no owner section, no key in --json, no request and no owner-api.py call" {
  join_homebox
  client_spoke
  user_setting "owner_api.token_file: \"$(oa_token_file)\"" "owner_api.walled: client-a"
  local pb
  pb=$(py_log)
  PATH="$pb:$PATH" run ck status
  [ "$status" -eq 0 ]
  none -q 'OWNER' <<< "$output"
  PATH="$pb:$PATH" run ck status --json
  [ "$status" -eq 0 ]
  valid <<< "$output"
  jq -e 'has("owner") | not' <<< "$output"
  [ ! -s "$OA/requests.log" ]
  none -q 'owner-api' "$BATS_TEST_TMPDIR/py.log"
}

# ---- success -------------------------------------------------------------------------------------

@test "the owner block follows the node rows: needs total, oldest, stale sources, one line per client" {
  join_homebox
  client_spoke
  oa_settings
  run ck status
  [ "$status" -eq 0 ]
  [ "${lines[-4]}" = "OWNER  needs 6  oldest 4h  stale: client-a/outbox" ]
  [ "${lines[-3]}" = "  client-a  2 open  0 blocked" ]
  [ "${lines[-2]}" = "  client-b  1 open  0 blocked" ]
  [ "${lines[-1]}" = "  ev  3 open  1 blocked" ]
  local i last=-1
  for i in "${!lines[@]}"; do
    [[ ${lines[i]} =~ ^(laptop|homebox|clientspoke)\  ]] && last=$i
  done
  [ "$last" -ge 0 ]
  [ "$last" -lt $((${#lines[@]} - 4)) ]
  [[ $(row laptop) == *ready* && $(row homebox) == *ready* && $(row clientspoke) == *bridge-only* ]]
  [ "$(grep -c '^OWNER' <<< "$output")" -eq 1 ]
  no_bodies
}

@test "the requests: GET /api/v1/meta and /api/v1/home once each, the bearer token, no cookie, no If-None-Match, never needs-owner" {
  join_homebox
  oa_settings
  run ck status
  [ "$status" -eq 0 ]
  [ "$(oa_requests | wc -l | tr -d ' ')" -eq 2 ]
  [ "$(oa_requests | jq -sc '[.[].path] | sort')" = '["/api/v1/home","/api/v1/meta"]' ]
  req_clean
  none -q 'needs-owner' "$OA/requests.log"
  run ck status --json
  [ "$status" -eq 0 ]
  [ "$(oa_requests | wc -l | tr -d ' ')" -eq 4 ]
  req_clean
}

@test "the reader runs as python3 -I libexec/ck/owner-api.py, once, with the token in no argument" {
  join_homebox
  oa_settings
  local pb
  pb=$(py_log)
  PATH="$pb:$PATH" run ck status
  [ "$status" -eq 0 ]
  [ "$(grep -c 'owner-api\.py' "$BATS_TEST_TMPDIR/py.log")" -eq 1 ]
  [[ $(grep 'owner-api\.py' "$BATS_TEST_TMPDIR/py.log") == "-I "*"libexec/ck/owner-api.py"* ]]
  none -qF "$OA_TOKEN" "$BATS_TEST_TMPDIR/py.log"
}

@test "a client in owner_api.walled shows blocked unknown, even when the server lists blocked rows for it" {
  join_homebox
  oa_settings
  user_setting "owner_api.walled: client-a,ev"
  run ck status
  [ "$status" -eq 0 ]
  [ "${lines[-3]}" = "  client-a  2 open  unknown blocked" ]
  [ "${lines[-2]}" = "  client-b  1 open  0 blocked" ]
  [ "${lines[-1]}" = "  ev  3 open  unknown blocked" ]
  run ck status --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '.owner.clients' <<< "$output")" = '[{"codename":"client-a","open":2,"blocked":null},{"codename":"client-b","open":1,"blocked":0},{"codename":"ev","open":3,"blocked":null}]' ]
  # a walled name that no client has changes nothing
  user_setting "owner_api.walled: ghost"
  run ck status
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "  ev  3 open  1 blocked" ]
}

@test "blocked is blocked[].items of that client, 0 when absent; a blocked row of a client with no count adds no line" {
  join_homebox
  oa_settings
  oa_edit home '.blocked = [{"client":"client-b","items":4},{"client":"ghost","items":9}]'
  run ck status
  [ "$status" -eq 0 ]
  [ "${lines[-4]}" = "OWNER  needs 6  oldest 4h  stale: client-a/outbox" ]
  [ "${lines[-3]}" = "  client-a  2 open  0 blocked" ]
  [ "${lines[-2]}" = "  client-b  1 open  4 blocked" ]
  [ "${lines[-1]}" = "  ev  3 open  0 blocked" ]
  none -q ghost <<< "$output"
  # a client in /meta.clients with no count gets no line ("unattributed" is in the golden meta)
  none -q unattributed <<< "$output"
}

@test "needs is the sum of counts.open, not the number of rows; oldest is the minimum waiting_since, aged with ck_age" {
  join_homebox
  oa_settings
  oa_edit home '.counts = [{"client":"client-a","open":40},{"client":"ev","open":25}] | .needs |= reverse'
  run ck status
  [ "$status" -eq 0 ]
  [ "${lines[-3]}" = "OWNER  needs 65  oldest 4h  stale: client-a/outbox" ]
  [ "${lines[-2]}" = "  client-a  40 open  0 blocked" ]
  [ "${lines[-1]}" = "  ev  25 open  1 blocked" ]
  run ck status --json
  [ "$status" -eq 0 ]
  jq -e '.owner.needs == 65 and .owner.oldest_waiting_since == "2026-12-02T08:00:00Z"' <<< "$output"
  CK_NOW=$((CK_NOW + 200000)) run ck status
  [[ ${lines[-3]} == "OWNER  needs 65  oldest 2d  "* ]]
  CK_NOW=$((1796198400 - 100)) run ck status
  [[ ${lines[-3]} == "OWNER  needs 65  oldest 0s  "* ]]
}

@test "no rows in /home.needs is oldest - (null in --json), and the total still counts; no counts is needs 0 and no client line" {
  join_homebox
  oa_settings
  oa_edit home '.needs = []'
  run ck status
  [ "$status" -eq 0 ]
  [ "${lines[-4]}" = "OWNER  needs 6  oldest -  stale: client-a/outbox" ]
  run ck status --json
  [ "$status" -eq 0 ]
  jq -e '.owner.needs == 6 and .owner.oldest_waiting_since == null' <<< "$output"
  oa_edit home '.needs = [] | .counts = [] | .blocked = []'
  run ck status
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "OWNER  needs 0  oldest -  stale: client-a/outbox" ]
  run ck status --json
  [ "$status" -eq 0 ]
  valid <<< "$output"
  jq -e '.owner == {reachable: true, needs: 0, oldest_waiting_since: null, clients: [], stale_sources: ["client-a/outbox"]}' <<< "$output"
}

@test "stale sources are the /meta sources with stale true, by source name, in order; none when there are none" {
  join_homebox
  oa_settings
  oa_edit meta '.sources |= map(.stale = false)'
  run ck status
  [ "$status" -eq 0 ]
  [ "${lines[-4]}" = "OWNER  needs 6  oldest 4h  stale: none" ]
  run ck status --json
  jq -e '.owner.stale_sources == []' <<< "$output"
  oa_edit meta '.sources |= map(.stale = (.source != "ev/outbox"))'
  run ck status
  [ "$status" -eq 0 ]
  [ "${lines[-4]}" = "OWNER  needs 6  oldest 4h  stale: client-a/outbox,client-b/outbox" ]
  run ck status --json
  jq -e '.owner.stale_sources == ["client-a/outbox", "client-b/outbox"]' <<< "$output"
}

@test "--json: the owner object of the golden bodies, validated against crewkit.status/v1, and no title, url or id" {
  join_homebox
  client_spoke
  oa_settings
  run ck status --json
  [ "$status" -eq 0 ]
  [ "$(wc -l <<< "$output")" -eq 1 ]
  valid <<< "$output"
  jq -e '.owner == {reachable: true, needs: 6, oldest_waiting_since: "2026-12-02T08:00:00Z",
    clients: [{codename: "client-a", open: 2, blocked: 0}, {codename: "client-b", open: 1, blocked: 0}, {codename: "ev", open: 3, blocked: 1}],
    stale_sources: ["client-a/outbox"]}' <<< "$output"
  [ "$(jq -c '[.nodes[].name]' <<< "$output")" = '["homebox","laptop","clientspoke"]' ]
  [ "$(jq -c '.owner | keys' <<< "$output")" = '["clients","needs","oldest_waiting_since","reachable","stale_sources"]' ]
  no_bodies
}

@test "valid optional values are accepted: null collected_at, a null title, a landed_today row" {
  join_homebox
  oa_settings
  oa_edit meta '.sources[0].collected_at = null'
  oa_edit home '.needs[0].title = null | .needs[0].url = null | .landed_today = [{"id":"x","title":null,"url":null,"sha":"s","landed_at":"2026-12-02T10:00:00Z","kind":"pr_merged"}]'
  run ck status
  [ "$status" -eq 0 ]
  [ "${lines[-4]}" = "OWNER  needs 6  oldest 4h  stale: client-a/outbox" ]
}

@test "an unreachable node is not an owner failure: the run still exits 0 and the owner block is shown" {
  join_homebox
  oa_settings
  touch "$PSTUB/hosts/homebox/down"
  run ck status
  [ "$status" -eq 0 ]
  [[ $(grep homebox <<< "$output") == *unreachable* ]]
  [ "${lines[-4]}" = "OWNER  needs 6  oldest 4h  stale: client-a/outbox" ]
}

@test "the proxy environment is ignored: the token goes to the configured host only" {
  join_homebox
  oa_settings
  export http_proxy=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 https_proxy=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 all_proxy=http://127.0.0.1:9 ALL_PROXY=http://127.0.0.1:9
  unset no_proxy NO_PROXY
  run ck status
  [ "$status" -eq 0 ]
  [ "${lines[-4]}" = "OWNER  needs 6  oldest 4h  stale: client-a/outbox" ]
  [ "$(oa_requests | wc -l | tr -d ' ')" -eq 2 ]
}

# ---- failure is one state --------------------------------------------------------------------------

@test "a non-200 answer from either route, or an unrequested 304, is status unavailable and exit 69; an error body is printed nowhere" {
  client_spoke
  oa_settings
  local r c
  for r in meta home; do
    for c in 401 403 404 500 304 302 307 201; do
      oa_reset
      printf '%s' "$c" > "$OA/status/$r"
      run --separate-stderr ck status
      unavailable "$r $c"
    done
  done
  # a well-formed v1 body under any status but 200 is refused too
  for r in meta home; do
    for c in 201 203 206; do
      oa_reset
      cp "$REPO/tests/fixtures/owner-api/$r.json" "$OA/override/$r"
      printf '%s' "$c" > "$OA/status/$r"
      run --separate-stderr ck status
      unavailable "$r $c with a v1 body"
    done
  done
  # a redirect is never followed (the token would go with it)
  none -q redirected "$OA/requests.log"
  req_clean
}

@test "a body that is not a JSON object, or has anything after it, is status unavailable" {
  client_spoke
  oa_settings
  local r b
  for r in meta home; do
    for b in '' 'LEAK-CANARY not json' '[]' 'null' '"LEAK-CANARY"' '{}' '{"schema":' "$(cat "$OA_FIX/$r.json") LEAK-CANARY"; do
      oa_reset
      oa_raw "$r" "$b"
      run --separate-stderr ck status
      unavailable "$r: $b"
    done
  done
}

@test "the whole schema string is compared: another route's, another major, a variant or none is status unavailable" {
  client_spoke
  oa_settings
  local s
  for s in crewkit.owner.home/v1 crewkit.owner.needs/v1 crewkit.owner.meta/v2 'crewkit.owner.meta/v1 ' CREWKIT.OWNER.META/V1 crewkit.owner.meta/v1.1 LEAK-CANARY; do
    oa_reset
    oa_edit meta '.schema = $s' --arg s "$s"
    run --separate-stderr ck status
    unavailable "meta schema $s"
  done
  for s in crewkit.owner.meta/v1 crewkit.owner.needs/v1 crewkit.owner.home/v2 'crewkit.owner.home/v1 ' crewkit.owner.home/v1.1 LEAK-CANARY; do
    oa_reset
    oa_edit home '.schema = $s' --arg s "$s"
    run --separate-stderr ck status
    unavailable "home schema $s"
  done
  oa_reset
  oa_edit meta 'del(.schema)'
  run --separate-stderr ck status
  unavailable "meta without schema"
  oa_reset
  oa_edit meta '.schema = 1'
  run --separate-stderr ck status
  unavailable "meta schema number"
  # a meta body served on /home, and a home body on /meta
  oa_reset
  cp "$OA_FIX/meta.json" "$OA/override/home"
  run --separate-stderr ck status
  unavailable "meta on home"
  oa_reset
  cp "$OA_FIX/home.json" "$OA/override/meta"
  run --separate-stderr ck status
  unavailable "home on meta"
}

@test "accepted_majors must list v1" {
  client_spoke
  oa_settings
  local m
  for m in '["v2"]' '[]' '["v10","v1x"]' '"v1"'; do
    oa_reset
    oa_edit meta '.accepted_majors = $m' --argjson m "$m"
    run --separate-stderr ck status
    unavailable "accepted_majors $m"
  done
  oa_reset
  oa_edit meta '.accepted_majors = ["v2", "v1"]'
  run ck status
  [ "$status" -eq 0 ]
}

@test "an unknown field at any depth, a missing required field or a wrong type is status unavailable" {
  client_spoke
  oa_settings
  local c r f
  for c in \
    'meta|. + {extra: "LEAK-CANARY"}' \
    'meta|.sources[0].extra = 1' \
    'meta|del(.sources)' \
    'meta|del(.version)' \
    'meta|.sources[0].stale = "true"' \
    'home|. + {extra: "LEAK-CANARY"}' \
    'home|.counts[0].extra = 1' \
    'home|.blocked[0].extra = 1' \
    'home|.needs[0].extra = "LEAK-CANARY"' \
    'home|.landed_today = [{id:"x",title:null,url:null,sha:"s",landed_at:"2026-12-02T10:00:00Z",kind:"pr_merged",extra:1}]' \
    'home|del(.counts)' \
    'home|del(.blocked)' \
    'home|del(.needs[0].url)' \
    'home|.counts[0].open = "2"' \
    'home|.counts[0].open = 1.5' \
    'home|.blocked[0].items = "1"' \
    'home|.needs = {}'; do
    r=${c%%|*}
    f=${c#*|}
    oa_reset
    oa_edit "$r" "$f"
    run --separate-stderr ck status
    unavailable "$c"
  done
}

@test "a non-null timestamp that is not YYYY-MM-DDTHH:MM:SSZ is status unavailable, wherever it is" {
  client_spoke
  oa_settings
  local c r f t=2026-12-02T08:00:00+00:00
  for c in \
    'meta|.generated_at' 'meta|.sources[0].collected_at' \
    'home|.generated_at' 'home|.needs[0].opened_at' 'home|.needs[0].waiting_since' 'home|.needs[0].due' 'home|.needs[0].closed_at'; do
    r=${c%%|*}
    f=${c#*|}
    oa_reset
    oa_edit "$r" "$f = \$t" --arg t "$t"
    run --separate-stderr ck status
    unavailable "$c"
  done
  for t in '2026-12-02 08:00:00Z' '2026-12-02T08:00:00.000Z' '2026-12-02T08:00:00' '2026-12-02t08:00:00z' ' 2026-12-02T08:00:00Z' '2026-12-02T08:00:00Z ' '2026-12-02T08:00Z' '1796198400'; do
    oa_reset
    oa_edit home '.needs[0].waiting_since = $t' --arg t "$t"
    run --separate-stderr ck status
    unavailable "waiting_since $t"
  done
  oa_reset
  oa_edit home '.landed_today = [{id:"x",title:null,url:null,sha:"s",landed_at:"2026-12-02T10:00:00+01:00",kind:"pr_merged"}]'
  run --separate-stderr ck status
  unavailable "landed_at"
}

@test "the body cap is 64 KiB: 65536 bytes are read, 65537 are refused, and a stream without end is refused, for each route" {
  client_spoke
  oa_settings
  local r b n
  for r in meta home; do
    b=$(jq -c . "$OA_FIX/$r.json")
    n=${#b}
    oa_reset
    { printf '%s' "$b"; head -c $((65536 - n)) /dev/zero | tr '\0' ' '; } > "$OA/override/$r"
    [ "$(wc -c < "$OA/override/$r" | tr -d ' ')" -eq 65536 ]
    run ck status
    [ "$status" -eq 0 ] || { echo "$r at the cap: $output"; return 1; }
    [ "${lines[-4]}" = "OWNER  needs 6  oldest 4h  stale: client-a/outbox" ]
    { printf '%s' "$b"; head -c $((65537 - n)) /dev/zero | tr '\0' ' '; } > "$OA/override/$r"
    [ "$(wc -c < "$OA/override/$r" | tr -d ' ')" -eq 65537 ]
    run --separate-stderr ck status
    unavailable "$r over the cap"
    { printf '%s' "$b"; head -c 1100000 /dev/zero | tr '\0' ' '; } > "$OA/override/$r"
    run --separate-stderr ck status
    unavailable "$r 1 MiB"
  done
  oa_reset
  : > "$OA/endless/home"
  local t0=$SECONDS
  run --separate-stderr ck status
  unavailable "endless"
  [ $((SECONDS - t0)) -lt 12 ]
}

@test "the timeout is 5 s for the whole request: a stall and a slow drip are status unavailable within 12 s, a 2 s stall is fine" {
  client_spoke
  oa_settings
  local t0
  printf 2 > "$OA/stall/home"
  run ck status
  [ "$status" -eq 0 ]
  oa_reset
  printf 20 > "$OA/stall/meta"
  t0=$SECONDS
  run --separate-stderr ck status
  unavailable "stall"
  [ $((SECONDS - t0)) -lt 12 ]
  oa_reset
  : > "$OA/drip/home"
  t0=$SECONDS
  run --separate-stderr ck status
  unavailable "drip"
  [ $((SECONDS - t0)) -lt 12 ]
}

@test "a connection refused is status unavailable, and the document says so: owner reachable false, the document printed, exit 69" {
  join_homebox
  client_spoke
  oa_settings
  oa_stop
  run --separate-stderr ck status
  [ "$status" -eq 69 ]
  [ "$(grep '^OWNER' <<< "$output")" = "OWNER  status unavailable" ]
  [[ $(row laptop) == *ready* && $(row homebox) == *ready* && $(row clientspoke) == *bridge-only* ]]
  run --separate-stderr ck status --json
  [ "$status" -eq 69 ]
  [ "$(wc -l <<< "$output")" -eq 1 ]
  valid <<< "$output"
  jq -e '.owner == {reachable: false}' <<< "$output"
  [ "$(jq -c '[.nodes[].name]' <<< "$output")" = '["homebox","laptop","clientspoke"]' ]
}

@test "--json with a failing server: exit 69, the document printed with owner reachable false, nothing of the failure in it" {
  join_homebox
  client_spoke
  oa_settings
  local c
  for c in 'status/meta|500' 'status/home|304' 'override/home|LEAK-CANARY' 'override/meta|{"schema":"LEAK-CANARY"}'; do
    oa_reset
    printf '%s' "${c#*|}" > "$OA/${c%%|*}"
    run --separate-stderr ck status --json
    [ "$status" -eq 69 ] || { echo "$c: status $status: $output $stderr"; return 1; }
    [ "$(wc -l <<< "$output")" -eq 1 ]
    valid <<< "$output"
    jq -e '.owner == {reachable: false} and (.nodes | length) == 3' <<< "$output"
    no_bodies
  done
}

@test "a reader that hangs is stopped by its PID after 12 s: status unavailable, exit 69, the node rows printed, within 20 s, no reader left" {
  join_homebox
  client_spoke
  oa_settings
  local pb t0 pid
  pb=$(py_hang)
  t0=$SECONDS
  PATH="$pb:$PATH" run --separate-stderr ck status
  [ $((SECONDS - t0)) -lt 20 ] || { echo "took $((SECONDS - t0)) s"; return 1; }
  unavailable "hung reader"
  [ -s "$BATS_TEST_TMPDIR/hang.pid" ]
  pid=$(cat "$BATS_TEST_TMPDIR/hang.pid")
  run kill -0 "$pid"
  [ "$status" -ne 0 ] || { echo "the reader $pid is still running"; kill "$pid"; return 1; }
  # --json: the same bound, the document printed with owner reachable false
  rm -f "$BATS_TEST_TMPDIR/hang.pid"
  t0=$SECONDS
  PATH="$pb:$PATH" run --separate-stderr ck status --json
  [ $((SECONDS - t0)) -lt 20 ] || { echo "took $((SECONDS - t0)) s"; return 1; }
  [ "$status" -eq 69 ]
  jq -e '.owner == {reachable: false}' <<< "$output"
  [ -s "$BATS_TEST_TMPDIR/hang.pid" ]
  pid=$(cat "$BATS_TEST_TMPDIR/hang.pid")
  run kill -0 "$pid"
  [ "$status" -ne 0 ] || { echo "the reader $pid is still running"; kill "$pid"; return 1; }
}

# ---- settings (78) -----------------------------------------------------------------------------------

# bad_setting KEY: the last "ck status" (--separate-stderr) is exit 78, one line on stderr that names KEY, nothing on
# stdout, no request made and no ssh call.
bad_setting() {
  [ "$status" -eq 78 ] || { echo "$1: status $status: $output $stderr"; return 1; }
  [ -z "$output" ]
  [ "$(wc -l <<< "$stderr" | tr -d ' ')" -eq 1 ] || { echo "$1: $stderr"; return 1; }
  [[ $stderr == *"$1"* ]]
  none -qF "$OA_TOKEN" <<< "$stderr"
  [ ! -s "$OA/requests.log" ]
  [ ! -s "$PSTUB/ssh.log" ]
}

@test "owner_api.url must be an http:// or https:// URL: anything else is one line and exit 78, before any pull, with --json too" {
  join_homebox
  user_setting "owner_api.token_file: \"$(oa_token_file)\""
  : > "$PSTUB/ssh.log"
  local u
  for u in 'ftp://127.0.0.1:1' '127.0.0.1:1' 'file:///etc/hosts' 'http://' 'https://' 'javascript:1' 'http:// 127.0.0.1'; do
    user_setting "owner_api.url: \"$u\""
    run --separate-stderr ck status
    bad_setting owner_api.url
    run --separate-stderr ck status --json
    bad_setting owner_api.url
  done
  # https is a good scheme: the connection is refused, which is the failure state, not a setting error
  user_setting "owner_api.url: \"https://127.0.0.1:1\""
  run --separate-stderr ck status
  [ "$status" -eq 69 ]
  [ "$(grep '^OWNER' <<< "$output")" = "OWNER  status unavailable" ]
}

@test "owner_api.url with a query, a fragment or user info, or http:// to a host that is not loopback, is one line and exit 78; a refused connection and an unknown name are the failure state" {
  join_homebox
  client_spoke
  user_setting "owner_api.token_file: \"$(oa_token_file)\""
  : > "$PSTUB/ssh.log"
  local u a
  a=$(printf '\303\244')
  for u in 'http://127.0.0.1:1/?a=1' 'http://127.0.0.1:1?a=1' 'http://127.0.0.1:1/#f' 'http://127.0.0.1:1#f' 'http://user@127.0.0.1:1' \
    'http://user:@127.0.0.1:1' 'https://user:@example.invalid' 'https://user@localhost' 'http://example.invalid:8080' 'http://example.invalid' 'http://host.example.invalid:1' \
    'http://[::1' 'http://[::1]evil.example' 'http://[::1]:80:90' 'http://127.0.0.1:99999' 'http://127.0.0.1:0' 'http://localhost:abc' 'http://localhost.:1' 'HTTP://127.0.0.1:1' 'Http://localhost:1' 'https://h%41.example' 'https://:443' 'http://127.0.0.1:1?' 'http://127.0.0.1:1#' \
    'http://[localhost]' 'http://[LOCALHOST]:1' 'http://[127.0.0.1]:1' 'http://[127.0.0.1]' 'https://[localhost]' 'https://[127.0.0.1]:1' 'https://h;x' 'https://h,x.example' 'https://a$(id)b' 'https://a*b' 'https://[a:b]' 'https://[evil.example:80]' 'https://[1:2:3]' 'https://[::1%lo]' 'https://[::1%25lo]' 'https://[1::2::3]' "https://ex${a}mple.invalid" "https://example.invalid/p${a}"; do
    user_setting "owner_api.url: \"$u\""
    run --separate-stderr ck status
    bad_setting owner_api.url
    run --separate-stderr ck status --json
    bad_setting owner_api.url
  done
  for u in 'http://localhost:1' 'http://LOCALHOST:1' 'http://[::1]:1' 'http://[::1]' 'http://127.0.0.1:1' 'https://example.invalid'; do
    user_setting "owner_api.url: \"$u\""
    run --separate-stderr ck status
    unavailable "$u"
  done
}

@test "owner_api.token_file: missing, unset with a url, empty, a directory, or readable by group or world is one line and exit 78" {
  join_homebox
  : > "$PSTUB/ssh.log"
  user_setting "owner_api.url: \"$OA_URL\""
  run --separate-stderr ck status
  bad_setting owner_api.token_file
  user_setting "owner_api.token_file: \"$BATS_TEST_TMPDIR/no-such-token\""
  run --separate-stderr ck status
  bad_setting owner_api.token_file
  : > "$BATS_TEST_TMPDIR/empty.token"
  chmod 600 "$BATS_TEST_TMPDIR/empty.token"
  user_setting "owner_api.token_file: \"$BATS_TEST_TMPDIR/empty.token\""
  run --separate-stderr ck status
  bad_setting owner_api.token_file
  mkdir -p "$BATS_TEST_TMPDIR/tokendir"
  user_setting "owner_api.token_file: \"$BATS_TEST_TMPDIR/tokendir\""
  run --separate-stderr ck status
  bad_setting owner_api.token_file
  local m
  for m in 640 644 604 660 666 620; do
    user_setting "owner_api.token_file: \"$(oa_token_file "$m")\""
    run --separate-stderr ck status
    bad_setting owner_api.token_file
    run --separate-stderr ck status --json
    bad_setting owner_api.token_file
  done
  user_setting "owner_api.token_file: \"$(oa_token_file 600)\""
  run ck status
  [ "$status" -eq 0 ]
}

@test "owner_api.walled holds codenames: anything else is one line and exit 78" {
  join_homebox
  oa_settings
  : > "$PSTUB/ssh.log"
  local w
  for w in 'client-a,Bad Name!' 'client-a;ev' '../x' 'client-a,,ev'; do
    user_setting "owner_api.walled: \"$w\""
    run --separate-stderr ck status
    bad_setting owner_api.walled
  done
}

# ---- text the server chooses never reaches the output ---------------------------------------------------

# no_text TEXT: TEXT is in neither the output nor stderr of the last run, and no escape byte is.
no_text() {
  local all=$output$'\n'${stderr-}
  none -qF -- "$1" <<< "$all"
  none -qF $'\x1b' <<< "$all"
}

@test "a codename in /home.counts with a control byte, an uppercase letter, a newline or 33 characters is status unavailable, printed nowhere" {
  client_spoke
  oa_settings
  local c n33
  n33=$(printf 'a%.0s' {1..33})
  for c in 'A\u001b[31m' 'a\u001b[31m' 'Client-A' 'client a' 'client\n' '-client' "$n33"; do
    oa_reset
    oa_edit home ".counts[0].client = \"$c\""
    run --separate-stderr ck status
    unavailable "codename $c"
    no_text "Client-A"
    no_text "[31m"
    no_text "$n33"
  done
  # 32 characters is the longest codename that is accepted
  oa_reset
  oa_edit home ".counts[0].client = \"${n33:1}\""
  run ck status
  [ "$status" -eq 0 ]
}

@test "a stale source in /meta with a space, a control byte, an uppercase letter or a newline is status unavailable, printed nowhere" {
  client_spoke
  oa_settings
  local s
  for s in 'ev outbox' 'ev\u001b[31m/outbox' 'Ev/outbox' 'ev/outbox\n' '/ev/outbox' ''; do
    oa_reset
    oa_edit meta ".sources |= map(.stale = false) | .sources[0].stale = true | .sources[0].source = \"$s\""
    run --separate-stderr ck status
    unavailable "stale source $s"
    no_text "Ev/outbox"
    no_text "[31m"
    no_text "ev outbox"
  done
}

@test "a token that is not 1 to 4096 printable ASCII characters is never sent: status unavailable, no request" {
  client_spoke
  oa_settings
  local t f=$BATS_TEST_TMPDIR/owner.token
  for t in 'tok en' $'tok\ten' $'tok\x01en' $'tok\x7fen' $'tok\xc3\xa9en' "$(printf 'a%.0s' {1..4097})"; do
    oa_reset
    printf '%s\n' "$t" > "$f"
    chmod 600 "$f"
    run --separate-stderr ck status
    unavailable "token"
    [ ! -s "$OA/requests.log" ] || { echo "a bad token was sent"; return 1; }
  done
  # the good token still goes (a trailing newline is not part of it)
  oa_settings
  run ck status
  [ "$status" -eq 0 ]
  [ "$(oa_requests | wc -l | tr -d ' ')" -eq 2 ]
}

@test "owner_api.token_file: a symlink, even to a file of yours with mode 600, and a relative path are one line and exit 78" {
  join_homebox
  : > "$PSTUB/ssh.log"
  user_setting "owner_api.url: \"$OA_URL\""
  local real
  real=$(oa_token_file 600)
  ln -s "$real" "$BATS_TEST_TMPDIR/link.token"
  user_setting "owner_api.token_file: \"$BATS_TEST_TMPDIR/link.token\""
  run --separate-stderr ck status
  bad_setting owner_api.token_file
  [[ $stderr == *symlink* ]]
  run --separate-stderr ck status --json
  bad_setting owner_api.token_file
  [[ $stderr == *symlink* ]]
  # a relative path, though the file is there for the working directory
  cd "$HOME"
  cp "$real" "$HOME/rel.token"
  chmod 600 "$HOME/rel.token"
  local p
  for p in rel.token ./rel.token; do
    user_setting "owner_api.token_file: \"$p\""
    run --separate-stderr ck status
    bad_setting owner_api.token_file
    [[ $stderr == *absolute* ]]
  done
  # the file itself is fine
  user_setting "owner_api.token_file: \"$real\""
  run ck status
  [ "$status" -eq 0 ]
}

# ---- the documents ---------------------------------------------------------------------------------------

# owner_invalid DOC OWNER-JSON: DOC with owner set to the JSON text OWNER-JSON is invalid: the validator's exit 1
# (a document that does not validate), not 2 (a document or schema it cannot read).
owner_invalid() {
  local d
  d=$(jq -c --argjson o "$2" '. + {owner: $o}' <<< "$1") || { echo "not JSON: $2"; return 1; }
  run valid <<< "$d"
  [ "$status" -eq 1 ] || { echo "$2: validator status $status: $output"; return 1; }
}

@test "the status schema takes an optional, closed owner object" {
  join_homebox
  run ck status --json
  [ "$status" -eq 0 ]
  local doc=$output
  jq -e '.properties.owner != null and (.required | index("owner") == null) and .additionalProperties == false' "$REPO/schemas/crewkit.status.v1.json"
  valid <<< "$doc"
  jq -c '. + {owner: {reachable: false}}' <<< "$doc" | valid
  jq -c '. + {owner: {reachable: true, needs: 0, oldest_waiting_since: null, clients: [], stale_sources: []}}' <<< "$doc" | valid
  jq -c '. + {owner: {reachable: true, needs: 1, oldest_waiting_since: "2026-12-02T08:00:00Z", clients: [{codename: "ev", open: 1, blocked: null}], stale_sources: ["ev/outbox"]}}' <<< "$doc" | valid
  local bad
  for bad in '{"reachable":true,"needs":1,"oldest_waiting_since":null,"clients":[],"stale_sources":[],"extra":1}' \
    '{"reachable":false,"extra":1}' \
    '{"needs":1,"oldest_waiting_since":null,"clients":[],"stale_sources":[]}' \
    '{}' \
    '{"reachable":"true","needs":1,"oldest_waiting_since":null,"clients":[],"stale_sources":[]}' \
    '{"reachable":true,"needs":"1","oldest_waiting_since":null,"clients":[],"stale_sources":[]}' \
    '{"reachable":true,"needs":1,"oldest_waiting_since":5,"clients":[],"stale_sources":[]}' \
    '{"reachable":true,"needs":1,"oldest_waiting_since":"yesterday","clients":[],"stale_sources":[]}' \
    '{"reachable":true,"needs":1,"oldest_waiting_since":null,"clients":{},"stale_sources":[]}' \
    '{"reachable":true,"needs":1,"oldest_waiting_since":null,"clients":[],"stale_sources":"ev/outbox"}' \
    '{"reachable":true,"needs":1,"oldest_waiting_since":null,"clients":[],"stale_sources":[1]}' \
    '{"reachable":true,"needs":1,"oldest_waiting_since":null,"clients":[{"codename":"ev","open":1,"blocked":0,"title":"x"}],"stale_sources":[]}' \
    '{"reachable":true,"needs":1,"oldest_waiting_since":null,"clients":[{"codename":"ev","open":1}],"stale_sources":[]}' \
    '{"reachable":true,"needs":1,"oldest_waiting_since":null,"clients":[{"open":1,"blocked":0}],"stale_sources":[]}' \
    '{"reachable":true,"needs":1,"oldest_waiting_since":null,"clients":[{"codename":1,"open":1,"blocked":0}],"stale_sources":[]}' \
    '{"reachable":true,"needs":1,"oldest_waiting_since":null,"clients":[{"codename":"ev","open":"1","blocked":0}],"stale_sources":[]}' \
    '{"reachable":true,"needs":1,"oldest_waiting_since":null,"clients":[{"codename":"ev","open":1,"blocked":"0"}],"stale_sources":[]}'; do
    owner_invalid "$doc" "$bad"
  done
}

@test "docs/exit-codes.md has a 69 UNAVAILABLE row in the crewkit table that names the --json exception" {
  local row
  row=$(awk '/^## /{s=$0} s == "## crewkit" && /^\| 69 \|/' "$REPO/docs/exit-codes.md")
  [ -n "$row" ]
  [ "$(wc -l <<< "$row" | tr -d ' ')" -eq 1 ]
  [[ $row == *UNAVAILABLE* ]]
  [[ $row == *status* && $row == *owner* ]]
  # the rule "with --json stdout is empty on every exit but 0" has this one exception: the document is printed
  [[ $row == *--json* && $row == *stdout* && $row == *document* ]]
  [ "$(grep -c '^| 69 |' "$REPO/docs/exit-codes.md")" -eq 1 ]
}

@test "docs/settings.md documents owner_api.url, owner_api.token_file (0600) and owner_api.walled; docs/json.md the owner object" {
  local k bt=$'\x60'
  for k in owner_api.url owner_api.token_file owner_api.walled; do
    grep -qF "| $bt$k$bt |" "$REPO/docs/settings.md" || { echo "docs/settings.md: no row for $k"; return 1; }
  done
  [[ $(grep -F "| {
  "bats-shards.bats": 2,
  "checks.bats": 6,
  "coverage-py-sh.bats": 12,
  "coverage-sh.bats": 1,
  "crewkit-acceptance.bats": 1,
  "crewkit-claudesettings.bats": 10,
  "crewkit-doctor.bats": 29,
  "crewkit-herdr.bats": 5,
  "crewkit-holder.bats": 51,
  "crewkit-json.bats": 9,
  "crewkit-node-report.bats": 10,
  "crewkit-owner-send.bats": 15,
  "crewkit-pointer.bats": 8,
  "crewkit-reach.bats": 3,
  "crewkit-registry.bats": 15,
  "crewkit-spend.bats": 6,
  "crewkit-status.bats": 50,
  "crewkit-usersettings.bats": 6,
  "crewkit-watchline.bats": 5,
  "crewkit.bats": 28,
  "docs.bats": 1,
  "gh-write.bats": 6,
  "herdr-stub.bats": 1,
  "install-hooks.bats": 1,
  "install.bats": 18,
  "land-batch.bats": 78,
  "landing-lib.bats": 1,
  "lane-hygiene.bats": 2,
  "lane-land.bats": 49,
  "lane-new.bats": 2,
  "lane-refresh.bats": 2,
  "lane-state.bats": 4,
  "lane-verdict.bats": 6,
  "lint-waiters.bats": 3,
  "linux-gate-holds.bats": 16,
  "linux-gate.bats": 107,
  "memory-notices.bats": 23,
  "pane-ask.bats": 11,
  "push-gate.bats": 29,
  "roles.bats": 3,
  "scrub-allow.bats": 24,
  "scrub-count.bats": 3,
  "scrub-history.bats": 53,
  "scrub-private-infra.bats": 110,
  "secrets-scan.bats": 1,
  "settings.bats": 2,
  "ssh-stub.bats": 1,
  "stub-jq-loud.bats": 2,
  "stub-reaper.bats": 4,
  "verdict.bats": 2,
  "watcher-injection.bats": 2
}
owner_api.token_file$bt |" "$REPO/docs/settings.md") == *0600* ]]
  [[ $(grep -F "| {
  "bats-shards.bats": 2,
  "checks.bats": 6,
  "coverage-py-sh.bats": 12,
  "coverage-sh.bats": 1,
  "crewkit-acceptance.bats": 1,
  "crewkit-claudesettings.bats": 10,
  "crewkit-doctor.bats": 29,
  "crewkit-herdr.bats": 5,
  "crewkit-holder.bats": 51,
  "crewkit-json.bats": 9,
  "crewkit-node-report.bats": 10,
  "crewkit-owner-send.bats": 15,
  "crewkit-pointer.bats": 8,
  "crewkit-reach.bats": 3,
  "crewkit-registry.bats": 15,
  "crewkit-spend.bats": 6,
  "crewkit-status.bats": 50,
  "crewkit-usersettings.bats": 6,
  "crewkit-watchline.bats": 5,
  "crewkit.bats": 28,
  "docs.bats": 1,
  "gh-write.bats": 6,
  "herdr-stub.bats": 1,
  "install-hooks.bats": 1,
  "install.bats": 18,
  "land-batch.bats": 78,
  "landing-lib.bats": 1,
  "lane-hygiene.bats": 2,
  "lane-land.bats": 49,
  "lane-new.bats": 2,
  "lane-refresh.bats": 2,
  "lane-state.bats": 4,
  "lane-verdict.bats": 6,
  "lint-waiters.bats": 3,
  "linux-gate-holds.bats": 16,
  "linux-gate.bats": 107,
  "memory-notices.bats": 23,
  "pane-ask.bats": 11,
  "push-gate.bats": 29,
  "roles.bats": 3,
  "scrub-allow.bats": 24,
  "scrub-count.bats": 3,
  "scrub-history.bats": 53,
  "scrub-private-infra.bats": 110,
  "secrets-scan.bats": 1,
  "settings.bats": 2,
  "ssh-stub.bats": 1,
  "stub-jq-loud.bats": 2,
  "stub-reaper.bats": 4,
  "verdict.bats": 2,
  "watcher-injection.bats": 2
}
owner_api.walled$bt |" "$REPO/docs/settings.md") == *counts* ]]
  grep -q 'oldest_waiting_since' "$REPO/docs/json.md"
  grep -q 'stale_sources' "$REPO/docs/json.md"
}
