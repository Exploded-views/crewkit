#!/usr/bin/env bats
# tools/status-brief.py with the "api" config key: the needs and projects rows come from the crewkit-app owner
# API (docs/clients.md there, "Read clients" and "Mapping for the status brief"), not from items and projects
# files. The server is tests/stubs/owner-api on 127.0.0.1 serving the vendored golden bodies of
# tests/fixtures/owner-api/; nothing here reaches a real host. The golden bodies: /meta lists client-a, client-b,
# ev and unattributed, client-a/outbox is stale; /home has counts client-a 2, client-b 1, ev 3, one blocked row
# (ev 1) and three needs rows of ev. tests/status-brief.bats covers the tool without "api" and is not changed.
#
# Choices where clients.md is silent (a GREEN that differs must say so):
#   - failure: the needs section is exactly one line, <li>status unavailable</li>; the projects section is the
#     empty form (<li class=none>None.</li>); needs_you and projects in the JSON copy are empty.
#   - stale sources: one trailing line of the needs section, <li>stale sources: A, B</li>, in /meta order, only
#     when a source is stale and the fetch succeeded.
#   - "more not shown": one <li>more not shown</li> after the rows of the needs section.
#   - the page bound is 3 needs-owner pages (the first, without a cursor, included).
#   - the cursor is sent URL-encoded as &cursor=VALUE after limit=50.
#   - config: "api" is a closed object (url, token_file, optional walled list of codenames); a wrong shape is a
#     refusal (exit 2, one line naming api, nothing written, no request made).

bats_require_minimum_version 1.5.0
load helpers
load owner-api-helpers

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  TOOL="$REPO/tools/status-brief.py"
  FIX="$REPO/tests/fixtures/status-brief"
  T="$BATS_TEST_TMPDIR/w"
  mkdir -p "$T/out" "$BATS_TEST_TMPDIR/home"
  cp -R "$FIX/." "$T/"
  export HOME="$BATS_TEST_TMPDIR/home"
  NOW="2026-11-28T18:10:00Z"
  OUT="$T/out/brief.html"
  CFG="$T/config.json"
  oa_start
}

teardown() {
  oa_stop
  chmod -R u+rwX "$BATS_TEST_TMPDIR" 2> /dev/null || true
}

# build: run the tool on the test config with the fixed time, stdout in $output, stderr in $stderr.
build() { run --separate-stderr python3 "$TOOL" "$CFG" "$NOW"; }

# page: the rendered page, in $PAGE.
page() { PAGE=$(cat "$OUT"); }

# api_cfg [WALLED-JSON]: switch the test config to the API: no items and projects, the stub's url, a good token file.
api_cfg() {
  python3 -I -c '
import json, sys
p, url, tok, walled = sys.argv[1:5]
c = json.load(open(p))
c.pop("items", None)
c.pop("projects", None)
c["api"] = {"url": url, "token_file": tok}
if walled:
    c["api"]["walled"] = json.loads(walled)
json.dump(c, open(p, "w"))' "$CFG" "$OA_URL" "$(oa_token_file)" "${1-}"
}

# api_set KEY JSON / api_del KEY: set or remove one key of the api object.
api_set() {
  python3 -I -c 'import json,sys; p,k,v=sys.argv[1:4]; c=json.load(open(p)); c["api"][k]=json.loads(v); json.dump(c,open(p,"w"))' "$CFG" "$1" "$2"
}
api_del() {
  python3 -I -c 'import json,sys; p,k=sys.argv[1:3]; c=json.load(open(p)); del c["api"][k]; json.dump(c,open(p,"w"))' "$CFG" "$1"
}

# cfg_set KEY JSON: set one top-level config key.
cfg_set() {
  python3 -I -c 'import json,sys; p,k,v=sys.argv[1:4]; c=json.load(open(p)); c[k]=json.loads(v); json.dump(c,open(p,"w"))' "$CFG" "$1" "$2"
}

# out_empty: the output directory holds nothing at all (no output, no temp file).
out_empty() { [ -z "$(ls -A "$T/out")" ]; }

# refused KEY: the run just made was refused: exit 2, one stderr line from the tool that names KEY, nothing on
# stdout, no token in it, nothing written and no request made.
refused() {
  [ "$status" -eq 2 ] || { echo "status $status: $output $stderr"; return 1; }
  [ -z "$output" ]
  [[ $stderr == "status-brief: "*"$1"* ]] || { echo "stderr: $stderr"; return 1; }
  none -qF "$OA_TOKEN" <<< "$stderr"
  out_empty
  [ ! -s "$OA/requests.log" ]
}

# sec NAME: the inner markup of the section whose heading starts with NAME ($PAGE must be set).
sec() {
  local s=${PAGE#*"<h2>$1"}
  s=${s#*"</h2>"}
  printf '%s' "${s%%"</section>"*}"
}

# blob: the JSON copy inside the page, as one JSON line.
blob() {
  python3 -I -c '
import json, re, sys
p = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"<script type=\"application/json\" id=\"brief-data\">(.*?)</script>", p, re.S)
print(json.dumps(json.loads(m.group(1))))' "$OUT"
}

# no_bodies: nothing of any API body, no token and no canary is in the page, stdout or stderr.
no_bodies() {
  local all
  all=$(cat "$OUT" 2> /dev/null)$'\n'$output$'\n'${stderr-}
  none -q "$OA_LEAK" <<< "$all"
  none -qF "$OA_TOKEN" <<< "$all"
  none -qE 'ob:el|ob:p-|ob:n-|example\.invalid|ev/general|title ob|title p|title n|client-a|client-b|stale sources|unattributed' <<< "$all"
}

# unavailable LABEL: the last build is the one failure state: exit 0, the page written with its notes, queue and
# activity, the needs section the one line, the projects section empty, nothing from any body anywhere.
unavailable() {
  [ "$status" -eq 0 ] || { echo "$1: status $status: $output $stderr"; return 1; }
  [ -f "$OUT" ] || { echo "$1: no page"; return 1; }
  page
  [ "$(sec 'Needs you')" = '<ul><li>status unavailable</li></ul>' ] || { echo "$1: needs: $(sec 'Needs you')"; return 1; }
  [ "$(sec Projects)" = '<div class="scroll"><ul><li class=none>None.</li></ul></div>' ] || { echo "$1: projects: $(sec Projects)"; return 1; }
  [[ $PAGE == *"<li>alpha closed the [redacted] intake</li>"* ]] || { echo "$1: notes missing"; return 1; }
  [[ $PAGE == *"<li>approve the [redacted] release today</li>"* ]] || { echo "$1: queue missing"; return 1; }
  [[ $PAGE == *"<li>done alpha three [redacted] handoff</li>"* ]] || { echo "$1: activity missing"; return 1; }
  [ "$(blob | jq -c '[.needs_you, .projects]')" = '[[],[]]' ] || { echo "$1: json copy: $(blob)"; return 1; }
  no_bodies
}

# ok_page: the last build succeeded and the page is in $PAGE.
ok_page() {
  [ "$status" -eq 0 ] || { echo "status $status: $output $stderr"; return 1; }
  page
}

# gone LABEL: a build with the current config is the failure state.
gone() {
  build
  unavailable "$1"
}

# req_clean: every request the stub saw was a GET of a v1 read route (needs-owner only with limit=50), with exactly
# the bearer token, no cookie and no If-None-Match.
req_clean() {
  oa_requests | jq -s -e --arg t "$OA_TOKEN" '
    all(.[]; .method == "GET" and (.path | test("^/api/v1/(meta|home|needs-owner\\?limit=50(&cursor=[^&]*)?)$"))
      and .headers.authorization == "Bearer " + $t
      and (.headers | has("cookie") | not) and (.headers | has("if-none-match") | not))' > /dev/null
}

# paths: the request paths in order, as one JSON line.
paths() { oa_requests | jq -sc '[.[].path]'; }

# capped: /home.needs holds exactly 50 rows (ob:n-0 .. ob:n-49), so the needs-owner pages are read; the first page
# (no cursor) holds ob:p-0 .. ob:p-49 and no next page, unless oa_page changes it.
capped() {
  oa_edit home '.needs[0] as $t | .needs = [range(0; 50) as $i | $t | .id = "ob:n-\($i)" | .title = "title n\($i)"]'
  oa_page _first 0 50 null
}

# oa_page NAME START COUNT NEXT-JSON: the needs-owner page served for cursor NAME (_first: no cursor): COUNT items
# ob:p-START ..., and next_cursor NEXT.
oa_page() {
  mkdir -p "$OA/page"
  jq -c -n --slurpfile n "$OA_FIX/needs.json" --argjson s "$2" --argjson c "$3" --argjson nx "$4" \
    '$n[0].items[0] as $t | $n[0] | .items = [range($s; $s + $c) as $i | $t | .id = "ob:p-\($i)" | .title = "title p\($i)"] | .next_cursor = $nx' > "$OA/page/$1"
}

# oa_page_edit NAME FILTER: change a written page.
oa_page_edit() {
  jq -c "$2" "$OA/page/$1" > "$OA/page/$1.tmp"
  mv "$OA/page/$1.tmp" "$OA/page/$1"
}

# ids: the item ids of the JSON copy, as one JSON line.
ids() { blob | jq -c '[.needs_you[].id]'; }

GOLD_NEEDS='<li><b>ev/general</b> · title ob:el-2<code>https://example.invalid/ev/2</code></li><li><b>ev/general</b> · title ob:el-1<code>https://example.invalid/ev/1</code></li><li><b>ev/general</b> · title ob:el-3<code>https://example.invalid/ev/3</code></li>'
GOLD_STALE='<li>stale sources: client-a/outbox</li>'

# ---- without api ------------------------------------------------------------------------------------------------

@test "without api the tool reads its files and makes no request" {
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li><b>alpha-[redacted]</b> · approve the [redacted] plan<code>crewkit go [redacted]</code></li>"* ]]
  [[ $PAGE == *"<tr><td>beta-site</td>"* ]]
  none -q 'status unavailable' "$OUT"
  none -q 'stale sources' "$OUT"
  [ ! -s "$OA/requests.log" ]
}

# ---- the api key ------------------------------------------------------------------------------------------------

@test "api together with items or projects, or both, is a refusal that names api; nothing is written and no request is made" {
  local k
  for k in items projects; do
    cp "$FIX/config.json" "$CFG"
    api_cfg
    cfg_set "$k" "\"$k.json\""
    build
    refused api
  done
  cfg_set items '"items.json"'
  cfg_set projects '"projects.json"'
  build
  refused api
}

@test "api alone is accepted: the page is written and the file keys are not needed" {
  api_cfg
  build
  ok_page
  [ -f "$OUT" ]
}

@test "api.url must be an http:// or https:// URL: anything else is a refusal, with no request" {
  api_cfg
  local u
  for u in '"ftp://127.0.0.1:1"' '"127.0.0.1:1"' '"file:///etc/hosts"' '"http://"' '"https://"' '"javascript:1"' '"http:// 127.0.0.1"' '""' '1' 'null' '["http://127.0.0.1:1"]'; do
    api_set url "$u"
    build
    refused api
  done
}

@test "api.url with a query, a fragment or user info is a refusal that names api, with no request" {
  api_cfg
  local u a
  a=$(printf '\303\244')
  for u in '"http://127.0.0.1:1/?a=1"' '"http://127.0.0.1:1?a=1"' '"http://127.0.0.1:1/#f"' '"http://127.0.0.1:1#f"' '"http://user@127.0.0.1:1"' \
    '"http://user:@127.0.0.1:1"' '"https://user:@example.invalid"' '"https://user@localhost"' '"https://example.invalid/?"' \
    '"http://[::1"' '"http://[::1]evil.example"' '"http://[::1]:80:90"' '"http://127.0.0.1:99999"' '"http://127.0.0.1:0"' '"http://localhost:abc"' '"http://localhost.:1"' '"HTTP://127.0.0.1:1"' '"Http://localhost:1"' '"https://h%41.example"' '"https://:443"' '"http://127.0.0.1:1?"' '"http://127.0.0.1:1#"' \
    '"http://[localhost]"' '"http://[LOCALHOST]:1"' '"http://[127.0.0.1]:1"' '"http://[127.0.0.1]"' '"https://[localhost]"' '"https://[127.0.0.1]:1"' '"https://h;x"' '"https://h,x.example"' '"https://a$(id)b"' '"https://a*b"' '"https://[a:b]"' '"https://[evil.example:80]"' '"https://[1:2:3]"' '"https://[::1%lo]"' '"https://[::1%25lo]"' '"https://[1::2::3]"' "\"https://ex${a}mple.invalid\"" "\"https://example.invalid/p${a}\""; do
    api_set url "$u"
    build
    refused api
  done
}

@test "api.url over http:// to a host that is not loopback is a refusal that names api; http to 127.0.0.1 and https to any host are accepted (the failure state)" {
  api_cfg
  local u
  for u in '"http://example.invalid:8080"' '"http://example.invalid"' '"http://host.example.invalid:1"' '"http://lan.example.invalid"'; do
    api_set url "$u"
    build
    refused api
  done
  for u in '"http://localhost:1"' '"http://LOCALHOST:1"' '"http://[::1]:1"' '"http://[::1]"' '"http://127.0.0.1:1"' '"https://example.invalid"'; do
    api_set url "$u"
    build
    unavailable "$u"
  done
  api_set url "\"$OA_URL\""
  build
  ok_page
}

@test "a regular token file of mode 0600 that the running user owns is accepted" {
  api_cfg
  local tf
  tf=$(oa_token_file 600)
  [ -O "$tf" ]
  api_set token_file "\"$tf\""
  build
  ok_page
  none -q 'status unavailable' "$OUT"
}

@test "an https url is a good scheme: a refused connection is the failure state, not a refusal" {
  api_cfg
  api_set url '"https://127.0.0.1:1"'
  build
  unavailable https
}

@test "api.token_file: relative, missing, a directory, a symlink, or any mode but 0600 is a refusal, with no request and no token printed" {
  api_cfg
  local good bad m tf=$BATS_TEST_TMPDIR/owner.token
  good=$(oa_token_file)
  api_set token_file '"owner.token"'
  build
  refused api
  api_set token_file "\"$BATS_TEST_TMPDIR/no-such-token\""
  build
  refused api
  mkdir -p "$BATS_TEST_TMPDIR/tokendir"
  api_set token_file "\"$BATS_TEST_TMPDIR/tokendir\""
  build
  refused api
  ln -s "$good" "$BATS_TEST_TMPDIR/link.token"
  mkfifo -m 600 "$BATS_TEST_TMPDIR/fifo.token"
  api_set token_file "\"$BATS_TEST_TMPDIR/fifo.token\""
  # a named pipe must be refused, not opened and waited on: bounded, so a hang fails the test
  run --separate-stderr timeout 20 python3 "$TOOL" "$CFG" "$NOW"
  refused api
  api_set token_file "\"$BATS_TEST_TMPDIR/link.token\""
  build
  refused api
  for m in 400 640 644 604 660 666 620 700 755 000; do
    chmod 600 "$tf"
    bad=$(oa_token_file "$m")
    api_set token_file "\"$bad\""
    build
    refused api
  done
  api_set token_file '1'
  build
  refused api
  chmod 600 "$tf"
  api_set token_file "\"$(oa_token_file 600)\""
  build
  ok_page
}

@test "api.token_file that is a character device is a refusal that names api, bounded, with no request" {
  api_cfg
  api_set token_file '"/dev/null"'
  run --separate-stderr timeout 20 python3 "$TOOL" "$CFG" "$NOW"
  refused api
}

@test "an output that is the token file is a refusal that names outputs, and the token file is unchanged" {
  api_cfg
  local tf before
  tf=$(oa_token_file 600)
  before=$(cksum < "$tf")$(ls -l "$tf" | cut -d' ' -f1)
  # the config is in $T, the token file one directory up
  cfg_set outputs '["../owner.token"]'
  build
  refused outputs
  [ "$(cksum < "$tf")$(ls -l "$tf" | cut -d' ' -f1)" = "$before" ]
  [ "$(cat "$tf")" = "$OA_TOKEN" ]
  # a hard link to it, and a symlink to it, under another name
  mkdir -p "$T/links"
  ln "$tf" "$T/links/hard.html"
  cfg_set outputs '["links/hard.html"]'
  build
  [ "$status" -eq 2 ]
  [[ $stderr == "status-brief: "*outputs* ]]
  none -qF "$OA_TOKEN" <<< "$stderr"
  [ "$(cat "$tf")" = "$OA_TOKEN" ]
  ln -s "$tf" "$T/links/sym.html"
  cfg_set outputs '["links/sym.html"]'
  build
  [ "$status" -eq 2 ]
  [[ $stderr == "status-brief: "*outputs* ]]
  [ "$(cat "$tf")" = "$OA_TOKEN" ]
  [ "$(cksum < "$tf")$(ls -l "$tf" | cut -d' ' -f1)" = "$before" ]
  [ ! -s "$OA/requests.log" ]
}

@test "api is a closed object: url and token_file are required, an unknown key or a non-object is a refusal" {
  api_cfg
  api_set extra '1'
  build
  refused api
  api_cfg
  python3 -I -c 'import json,sys; p,k=sys.argv[1:3]; c=json.load(open(p)); del c["api"][k]; json.dump(c,open(p,"w"))' "$CFG" url
  build
  refused api
  api_cfg
  python3 -I -c 'import json,sys; p,k=sys.argv[1:3]; c=json.load(open(p)); del c["api"][k]; json.dump(c,open(p,"w"))' "$CFG" token_file
  build
  refused api
  cfg_set api '"http://127.0.0.1:1"'
  build
  refused api
  cfg_set api '[]'
  build
  refused api
  cfg_set api 'null'
  build
  refused api
}

@test "api.walled is a list of codenames: anything else is a refusal; absent or empty it is no one" {
  api_cfg
  local w
  for w in '"client-a"' '"client-a,ev"' '[1]' '["Bad Name!"]' '["client-a;ev"]' '["../x"]' '[""]' '["zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"]' '{"client-a": true}' 'null'; do
    api_set walled "$w"
    build
    refused api
  done
  api_set walled '[]'
  build
  ok_page
  [[ $(sec Projects) == *"<td>1 open, 0 blocked</td>"* ]]
  api_del walled
  build
  ok_page
  [[ $(sec Projects) == *"<td>1 open, 0 blocked</td>"* ]]
}

# ---- the requests -------------------------------------------------------------------------------------------------

@test "the requests: GET /api/v1/meta then /api/v1/home, once each, the bearer token, no cookie, no If-None-Match, never needs-owner when not capped" {
  api_cfg
  build
  ok_page
  [ "$(paths)" = '["/api/v1/meta","/api/v1/home"]' ]
  req_clean
  none -q 'needs-owner' "$OA/requests.log"
}

@test "the proxy environment is ignored: the token goes to the configured host only" {
  api_cfg
  export http_proxy=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 https_proxy=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 all_proxy=http://127.0.0.1:9 ALL_PROXY=http://127.0.0.1:9
  unset no_proxy NO_PROXY
  build
  ok_page
  [ "$(sec 'Needs you')" = "<ul>${GOLD_NEEDS}${GOLD_STALE}</ul>" ]
  [ "$(paths)" = '["/api/v1/meta","/api/v1/home"]' ]
}

@test "a redirect is never followed: the token would go with it" {
  api_cfg
  local r c
  for r in meta home; do
    for c in 301 302 307 308; do
      oa_reset
      printf '%s' "$c" > "$OA/status/$r"
      gone "$r $c"
    done
  done
  none -q redirected "$OA/requests.log"
  req_clean
}

# ---- the mapping --------------------------------------------------------------------------------------------------

@test "the golden bodies: one needs row per item in /home.needs order, one projects row per client in counts, stale sources after the rows" {
  api_cfg
  build
  ok_page
  [ "$(sec 'Needs you')" = "<ul>${GOLD_NEEDS}${GOLD_STALE}</ul>" ] || { echo "needs: $(sec 'Needs you')"; return 1; }
  [ "$(sec Projects)" = "<div class=\"scroll\"><table><tr><td>client-a</td><td class='st s-needs-you'>needs you</td><td>2 open, 0 blocked</td></tr><tr><td>client-b</td><td class='st s-needs-you'>needs you</td><td>1 open, 0 blocked</td></tr><tr><td>ev</td><td class='st s-needs-you'>needs you</td><td>3 open, 1 blocked</td></tr></table></div>" ] || { echo "projects: $(sec Projects)"; return 1; }
  # a client of /meta.clients that is not in counts (unattributed) has no row
  none -q '<td>unattributed</td>' "$OUT"
  # the id is the item id
  [ "$(blob | jq -c '.needs_you')" = '[{"id":"ob:el-2","project":"ev/general","ask":"title ob:el-2","how":"https://example.invalid/ev/2"},{"id":"ob:el-1","project":"ev/general","ask":"title ob:el-1","how":"https://example.invalid/ev/1"},{"id":"ob:el-3","project":"ev/general","ask":"title ob:el-3","how":"https://example.invalid/ev/3"}]' ]
  [ "$(blob | jq -c '.projects')" = '[{"p":"client-a","status":"needs you","now":"2 open, 0 blocked"},{"p":"client-b","status":"needs you","now":"1 open, 0 blocked"},{"p":"ev","status":"needs you","now":"3 open, 1 blocked"}]' ]
  [ -z "$stderr" ]
  none -qF "$OA_TOKEN" "$OUT"
}

@test "a null project is unattributed, a null title is untitled, a null url has no how" {
  api_cfg
  oa_edit home '.needs[0].project = null | .needs[0].title = null | .needs[0].url = null | .needs = [.needs[0]]'
  build
  ok_page
  [[ $(sec 'Needs you') == "<ul><li><b>unattributed</b> · untitled</li>"* ]]
  none -q '<li><b>unattributed</b> · untitled<code>' "$OUT"
  [ "$(blob | jq -c '.needs_you')" = '[{"id":"ob:el-2","project":"unattributed","ask":"untitled","how":""}]' ]
}

@test "status is needs you when open is above 0, else moving; blocked is blocked[].items of the client, 0 when absent; a blocked row of a client with no count adds no row" {
  api_cfg
  oa_edit home '.counts = [{"client":"client-a","open":0},{"client":"client-b","open":5},{"client":"ev","open":0}] | .blocked = [{"client":"client-b","items":4},{"client":"ghost","items":9}]'
  build
  ok_page
  [ "$(sec Projects)" = "<div class=\"scroll\"><table><tr><td>client-a</td><td class='st s-moving'>moving</td><td>0 open, 0 blocked</td></tr><tr><td>client-b</td><td class='st s-needs-you'>needs you</td><td>5 open, 4 blocked</td></tr><tr><td>ev</td><td class='st s-moving'>moving</td><td>0 open, 0 blocked</td></tr></table></div>" ] || { echo "$(sec Projects)"; return 1; }
  none -q ghost "$OUT"
}

@test "no counts is no projects row; the needs rows are still shown" {
  api_cfg
  oa_edit home '.counts = [] | .blocked = []'
  build
  ok_page
  [ "$(sec Projects)" = '<div class="scroll"><ul><li class=none>None.</li></ul></div>' ]
  [[ $(sec 'Needs you') == "<ul>${GOLD_NEEDS}"* ]]
  none -q 'status unavailable' "$OUT"
}

@test "no needs rows is the None. line, not the failure state" {
  api_cfg
  oa_edit home '.needs = []'
  oa_edit meta '.sources |= map(.stale = false)'
  build
  ok_page
  [ "$(sec 'Needs you')" = '<ul><li class=none>None.</li></ul>' ]
  [[ $(sec Projects) == *"<td>ev</td>"* ]]
  none -q 'status unavailable' "$OUT"
}

# ---- walled clients -----------------------------------------------------------------------------------------------

@test "a client in api.walled shows blocked unknown, never 0, even when the server lists blocked rows for it" {
  api_cfg '["client-a","ev"]'
  build
  ok_page
  [ "$(sec Projects)" = "<div class=\"scroll\"><table><tr><td>client-a</td><td class='st s-needs-you'>needs you</td><td>2 open, unknown blocked</td></tr><tr><td>client-b</td><td class='st s-needs-you'>needs you</td><td>1 open, 0 blocked</td></tr><tr><td>ev</td><td class='st s-needs-you'>needs you</td><td>3 open, unknown blocked</td></tr></table></div>" ] || { echo "$(sec Projects)"; return 1; }
  [ "$(blob | jq -c '[.projects[].now]')" = '["2 open, unknown blocked","1 open, 0 blocked","3 open, unknown blocked"]' ]
}

@test "a walled client with nothing open is moving with blocked unknown; a walled name no client has changes nothing" {
  api_cfg '["client-a","ghost"]'
  oa_edit home '.counts[0].open = 0'
  build
  ok_page
  [[ $(sec Projects) == *"<td>client-a</td><td class='st s-moving'>moving</td><td>0 open, unknown blocked</td></tr>"* ]]
  [[ $(sec Projects) == *"<td>ev</td><td class='st s-needs-you'>needs you</td><td>3 open, 1 blocked</td></tr>"* ]]
  none -q ghost "$OUT"
}

# ---- stale sources ------------------------------------------------------------------------------------------------

@test "stale sources of /meta are shown, in /meta order, after the needs rows; none when none is stale" {
  api_cfg
  oa_edit meta '.sources |= map(.stale = (.source != "ev/outbox"))'
  build
  ok_page
  [ "$(sec 'Needs you')" = "<ul>${GOLD_NEEDS}<li>stale sources: client-a/outbox, client-b/outbox</li></ul>" ]
  oa_edit meta '.sources |= map(.stale = false)'
  build
  ok_page
  [ "$(sec 'Needs you')" = "<ul>${GOLD_NEEDS}</ul>" ]
  none -q 'stale sources' "$OUT"
}

@test "stale sources are shown even when there are no needs rows" {
  api_cfg
  oa_edit home '.needs = []'
  build
  ok_page
  [[ $(sec 'Needs you') == *"${GOLD_STALE}"* ]]
}

@test "a stale source is shown, not hidden, and its rows are still listed" {
  api_cfg
  build
  ok_page
  [[ $(sec 'Needs you') == *"title ob:el-1"* ]]
  [[ $(sec 'Needs you') == *"client-a/outbox"* ]]
  [[ $(sec Projects) == *"<td>client-a</td>"* ]]
}

# ---- paging -------------------------------------------------------------------------------------------------------

@test "49 rows in /home.needs is not capped: no needs-owner request, the rows of /home" {
  api_cfg
  oa_edit home '.needs[0] as $t | .needs = [range(0; 49) as $i | $t | .id = "ob:n-\($i)" | .title = "title n\($i)"]'
  build
  ok_page
  [ "$(paths)" = '["/api/v1/meta","/api/v1/home"]' ]
  [ "$(ids)" = "$(jq -nc '[range(0; 49) | "ob:n-\(.)"]')" ]
}

@test "exactly 50 rows in /home.needs is capped: the rows come from the needs-owner pages only, followed by cursor, de-duplicated by id" {
  api_cfg
  capped
  oa_page _first 0 50 '"o+5="'
  oa_page 'o+5=' 48 10 null
  build
  ok_page
  [ "$(ids)" = "$(jq -nc '[range(0; 58) | "ob:p-\(.)"]')" ] || { echo "$(ids)"; return 1; }
  none -q 'ob:n-' "$OUT"
  none -q 'more not shown' "$OUT"
  [ "$(paths | jq -c 'length')" -eq 4 ]
  [ "$(paths | jq -c '.[0:3]')" = '["/api/v1/meta","/api/v1/home","/api/v1/needs-owner?limit=50"]' ]
  [ "$(paths | jq -r '.[3]')" = "/api/v1/needs-owner?limit=50&cursor=o%2B5%3D" ] || [ "$(paths | jq -r '.[3]')" = "/api/v1/needs-owner?limit=50&cursor=o%2b5%3d" ]
  req_clean
  # the rows are the needs-owner rows, in page order
  [[ $(sec 'Needs you') == "<ul><li><b>ev/general</b> · title p0<code>https://example.invalid/ev/2</code></li><li><b>ev/general</b> · title p1<"* ]]
}

@test "a repeated id inside a page, and across pages, is listed once, first seen first" {
  api_cfg
  capped
  oa_page _first 0 50 '"c2"'
  oa_page_edit _first '.items += [.items[0]]'
  oa_page c2 0 50 null
  build
  ok_page
  [ "$(ids)" = "$(jq -nc '[range(0; 50) | "ob:p-\(.)"]')" ]
  [ "$(grep -o '<li><b>ev/general</b>' "$OUT" | wc -l | tr -d ' ')" -eq 50 ]
}

@test "the page bound is 3 pages: more not shown once when the API still has more, and a 4th page is never requested" {
  api_cfg
  capped
  oa_page _first 0 50 '"c2"'
  oa_page c2 50 50 '"c3"'
  oa_page c3 100 50 '"c4"'
  oa_page c4 150 50 null
  build
  ok_page
  [ "$(ids)" = "$(jq -nc '[range(0; 150) | "ob:p-\(.)"]')" ]
  [ "$(grep -o '<li>more not shown</li>' "$OUT" | wc -l | tr -d ' ')" -eq 1 ]
  [[ $(sec 'Needs you') == *"title p149<code>https://example.invalid/ev/2</code></li><li>more not shown</li>"* ]]
  [ "$(oa_requests | jq -s '[.[] | select(.path | startswith("/api/v1/needs-owner"))] | length')" -eq 3 ]
  none -q 'cursor=c4' "$OA/requests.log"
  # exactly three pages and no more: no line
  oa_page c3 100 50 null
  : > "$OA/requests.log"
  build
  ok_page
  [ "$(ids)" = "$(jq -nc '[range(0; 150) | "ob:p-\(.)"]')" ]
  none -q 'more not shown' "$OUT"
  [ "$(oa_requests | jq -s '[.[] | select(.path | startswith("/api/v1/needs-owner"))] | length')" -eq 3 ]
}

@test "capped: a failure on the first needs-owner page, or on a later one, is the failure state with none of the rows of the pages read before" {
  api_cfg
  local c f
  for c in 'status/needs|500' 'status/needs|404' 'status/needs|401' 'status/needs|304' 'status/needs|302' 'override/needs|LEAK-CANARY not json' 'override/needs|{}' 'override/needs|{"schema":"crewkit.owner.home/v1"}'; do
    oa_reset
    capped
    printf '%s' "${c#*|}" > "$OA/${c%%|*}"
    gone "$c"
  done
  oa_reset
  capped
  oa_page _first 0 50 '"c2"'
  printf '%s' 'LEAK-CANARY' > "$OA/page/c2"
  gone "second page not json"
  for f in \
    '.schema = "crewkit.owner.needs/v2"' \
    '.schema = "crewkit.owner.home/v1"' \
    '. + {extra: "LEAK-CANARY"}' \
    '.items[0].extra = 1' \
    'del(.next_cursor)' \
    '.next_cursor = 7' \
    '.items = {}' \
    '.generated_at = "2026-12-02T08:00:00+00:00"' \
    '.items[0].waiting_since = "2026-12-02 08:00:00Z"' \
    'del(.items[0].url)'; do
    oa_reset
    capped
    oa_page _first 0 50 '"c2"'
    oa_page c2 50 5 null
    oa_page_edit c2 "$f"
    gone "second page $f"
    oa_reset
    capped
    oa_page_edit _first "$f"
    gone "first page $f"
  done
}

@test "the cursor value is URL-encoded, so a cursor with a plus or an equals sign reaches the same page" {
  api_cfg
  capped
  oa_page _first 0 50 '"a+b=c"'
  oa_page 'a+b=c' 50 3 null
  build
  ok_page
  [ "$(ids)" = "$(jq -nc '[range(0; 53) | "ob:p-\(.)"]')" ]
}

# ---- the existing pipeline over API strings ------------------------------------------------------------------------

@test "a denylisted term or a containment name in an API string is redacted as in a file-sourced one: title, project, url, id, codename, stale source" {
  api_cfg
  oa_edit home '.needs[0].title = "approve the zephyrcorp plan" | .needs[0].project = "alpha-zephyrcorp" | .needs[0].url = "https://example.invalid/zephyrcorp/1" | .needs[0].id = "ob:zephyrcorp-1" | .needs[1].title = "review the quasarlabs draft" | .counts[0].client = "zephyrcorp-a" | .counts[1].client = "quasarlabs-b"'
  oa_edit meta '.sources[0].source = "zephyrcorp/outbox"'
  build
  ok_page
  [[ $(sec 'Needs you') == "<ul><li><b>alpha-[redacted]</b> · approve the [redacted] plan<code>https://example.invalid/[redacted]/1</code></li><li><b>ev/general</b> · review the [redacted] draft<code>https://example.invalid/ev/1</code></li>"* ]] || { echo "$(sec 'Needs you')"; return 1; }
  [[ $(sec 'Needs you') == *"<li>stale sources: [redacted]/outbox</li>"* ]]
  [[ $(sec Projects) == *"<td>[redacted]-a</td>"*"<td>[redacted]-b</td>"* ]]
  [ "$(ids | jq -r '.[0]')" = 'ob:[redacted]-1' ]
  none -qi 'zephyrcorp' "$OUT"
  none -qi 'quasarlabs' "$OUT"
}

@test "an API string is HTML-escaped: markup in a title or a url is text" {
  api_cfg
  oa_edit home '.needs[2].title = "<script>alert(1)</script> & y" | .needs[2].url = "https://example.invalid/?a=1&b=<2>"'
  build
  ok_page
  [[ $(sec 'Needs you') == *"· &lt;script&gt;alert(1)&lt;/script&gt; &amp; y<code>https://example.invalid/?a=1&amp;b=&lt;2&gt;</code></li>"* ]]
  none -q '<script>alert' "$OUT"
  [ "$(blob | jq -r '.needs_you[2].ask')" = '<script>alert(1)</script> & y' ]
}

# ---- failure is one state -----------------------------------------------------------------------------------------

@test "a non-200 answer from any route, or an unrequested 304, is status unavailable with exit 0; an error body is printed nowhere" {
  api_cfg
  local r c
  for r in meta home; do
    for c in 401 403 404 500 304 201 204; do
      oa_reset
      printf '%s' "$c" > "$OA/status/$r"
      gone "$r $c"
    done
  done
  oa_reset
  capped
  for c in 401 404 500 304 201; do
    printf '%s' "$c" > "$OA/status/needs"
    gone "needs $c"
  done
  # a well-formed v1 body under a status other than 200 is refused too
  for r in meta home; do
    for c in 201 203 206; do
      oa_reset
      cp "$OA_FIX/$r.json" "$OA/override/$r"
      printf '%s' "$c" > "$OA/status/$r"
      gone "$r $c with a v1 body"
    done
  done
}

@test "a wrong token is a 401 and the failure state" {
  api_cfg
  printf '%s\n' 'another.token' > "$OA/token"
  gone "401"
}

@test "a body that is not a JSON object, or has anything after it, is status unavailable" {
  api_cfg
  local r b
  for r in meta home; do
    for b in '' 'LEAK-CANARY not json' '[]' 'null' '"LEAK-CANARY"' '{}' '{"schema":' "$(cat "$OA_FIX/$r.json") LEAK-CANARY"; do
      oa_reset
      oa_raw "$r" "$b"
      gone "$r: $b"
    done
  done
}

@test "a control byte in any API string (title, project, url, id, codename, stale source) is the failure state, never a refusal of the page" {
  api_cfg
  local e c
  for c in 0 1 27 127; do
    for e in '.needs[0].title' '.needs[0].project' '.needs[0].url' '.needs[0].id'; do
      oa_reset
      oa_edit home "$e = \"x\" + ([$c] | implode) + \"y\""
      build
      unavailable "home $e byte $c"
    done
    oa_reset
    oa_edit home ".counts[0].client = \"c\" + ([$c] | implode)"
    build
    unavailable "codename byte $c"
    oa_reset
    oa_edit meta ".sources[0].stale = true | .sources[0].source = \"s\" + ([$c] | implode)"
    build
    unavailable "source byte $c"
  done
}

@test "a lone surrogate escape in an API string is the failure state with exit 0, not an internal error" {
  api_cfg
  local esc='\ud800' c route pat body
  [ "${#esc}" -eq 6 ]
  for c in 'home|title ob:el-1' 'home|ev/general' 'home|https://example.invalid/ev/1' 'home|ob:el-2' 'home|client-a' 'meta|client-a/outbox'; do
    route=${c%%|*}
    pat=${c#*|}
    oa_reset
    body=$(cat "$OA_FIX/$route.json")
    [[ $body == *"$pat"* ]] || { echo "$route: no $pat in the golden body"; return 1; }
    body=${body//"$pat"/"x$esc"}
    oa_raw "$route" "$body"
    # the served text holds the six characters, not a decoded one
    grep -qF 'x\ud800' "$OA/override/$route"
    gone "surrogate in $c"
    none -qi 'internal error' <<< "$stderr"
  done
}

@test "the whole schema string is compared, and a body served on another route is refused" {
  api_cfg
  local s
  for s in crewkit.owner.home/v1 crewkit.owner.needs/v1 crewkit.owner.meta/v2 'crewkit.owner.meta/v1 ' CREWKIT.OWNER.META/V1 crewkit.owner.meta/v1.1 LEAK-CANARY; do
    oa_reset
    oa_edit meta '.schema = $s' --arg s "$s"
    gone "meta schema $s"
  done
  for s in crewkit.owner.meta/v1 crewkit.owner.needs/v1 crewkit.owner.home/v2 'crewkit.owner.home/v1 ' crewkit.owner.home/v1.1 LEAK-CANARY; do
    oa_reset
    oa_edit home '.schema = $s' --arg s "$s"
    gone "home schema $s"
  done
  oa_reset
  oa_edit meta 'del(.schema)'
  gone "meta without schema"
  oa_reset
  cp "$OA_FIX/meta.json" "$OA/override/home"
  gone "meta on home"
  oa_reset
  cp "$OA_FIX/home.json" "$OA/override/meta"
  gone "home on meta"
}

@test "accepted_majors must list v1" {
  api_cfg
  local m
  for m in '["v2"]' '[]' '["v10","v1x"]' '"v1"'; do
    oa_reset
    oa_edit meta '.accepted_majors = $m' --argjson m "$m"
    gone "accepted_majors $m"
  done
  oa_reset
  oa_edit meta '.accepted_majors = ["v2", "v1"]'
  build
  ok_page
  none -q 'status unavailable' "$OUT"
}

@test "an unknown field at any depth, a missing required field or a wrong type is status unavailable" {
  api_cfg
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
    gone "$c"
  done
}

@test "a non-null timestamp that is not YYYY-MM-DDTHH:MM:SSZ is status unavailable, wherever it is" {
  api_cfg
  local c r f t=2026-12-02T08:00:00+00:00
  for c in \
    'meta|.generated_at' 'meta|.sources[0].collected_at' \
    'home|.generated_at' 'home|.needs[0].opened_at' 'home|.needs[0].waiting_since' 'home|.needs[0].due' 'home|.needs[0].closed_at'; do
    r=${c%%|*}
    f=${c#*|}
    oa_reset
    oa_edit "$r" "$f = \$t" --arg t "$t"
    gone "$c"
  done
  for t in '2026-12-02 08:00:00Z' '2026-12-02T08:00:00.000Z' '2026-12-02T08:00:00' '2026-12-02t08:00:00z' ' 2026-12-02T08:00:00Z' '2026-12-02T08:00:00Z ' '2026-12-02T08:00Z' '1796198400'; do
    oa_reset
    oa_edit home '.needs[0].waiting_since = $t' --arg t "$t"
    gone "waiting_since $t"
  done
  oa_reset
  oa_edit home '.landed_today = [{id:"x",title:null,url:null,sha:"s",landed_at:"2026-12-02T10:00:00+01:00",kind:"pr_merged"}]'
  gone "landed_at"
}

@test "null where the schema allows it is accepted: collected_at, a null title, a landed_today row" {
  api_cfg
  oa_edit meta '.sources[0].collected_at = null'
  oa_edit home '.needs[0].title = null | .needs[0].url = null | .landed_today = [{"id":"x","title":null,"url":null,"sha":"s","landed_at":"2026-12-02T10:00:00Z","kind":"pr_merged"}]'
  build
  ok_page
  none -q 'status unavailable' "$OUT"
}

@test "the body cap is 64 KiB: 65536 bytes are read, 65537 are refused, for each route" {
  api_cfg
  local r b n
  for r in meta home; do
    b=$(jq -c . "$OA_FIX/$r.json")
    n=${#b}
    oa_reset
    { printf '%s' "$b"; head -c $((65536 - n)) /dev/zero | tr '\0' ' '; } > "$OA/override/$r"
    [ "$(wc -c < "$OA/override/$r" | tr -d ' ')" -eq 65536 ]
    build
    ok_page
    none -q 'status unavailable' "$OUT"
    { printf '%s' "$b"; head -c $((65537 - n)) /dev/zero | tr '\0' ' '; } > "$OA/override/$r"
    [ "$(wc -c < "$OA/override/$r" | tr -d ' ')" -eq 65537 ]
    gone "$r over the cap"
    { printf '%s' "$b"; head -c 1100000 /dev/zero | tr '\0' ' '; } > "$OA/override/$r"
    gone "$r 1 MiB"
  done
  oa_reset
  capped
  b=$(jq -c . "$OA/page/_first")
  n=${#b}
  { printf '%s' "$b"; head -c $((65537 - n)) /dev/zero | tr '\0' ' '; } > "$OA/page/_first"
  gone "needs page over the cap"
}

@test "a stream without end is refused within 12 s, and so is a slow drip" {
  api_cfg
  local t0
  : > "$OA/endless/home"
  t0=$SECONDS
  gone "endless"
  [ $((SECONDS - t0)) -lt 12 ]
  oa_reset
  : > "$OA/drip/meta"
  t0=$SECONDS
  gone "drip"
  [ $((SECONDS - t0)) -lt 12 ]
}

@test "the timeout is 5 s a request: a stall is status unavailable within 12 s, a 2 s stall is fine" {
  api_cfg
  local t0
  printf 2 > "$OA/stall/home"
  build
  ok_page
  none -q 'status unavailable' "$OUT"
  oa_reset
  printf 20 > "$OA/stall/meta"
  t0=$SECONDS
  gone "stall meta"
  [ $((SECONDS - t0)) -lt 12 ]
  oa_reset
  capped
  printf 20 > "$OA/stall/needs"
  t0=$SECONDS
  gone "stall needs"
  [ $((SECONDS - t0)) -lt 12 ]
}

@test "a refused connection is status unavailable and exit 0" {
  api_cfg
  oa_stop
  gone "refused"
}

# ---- no cache -----------------------------------------------------------------------------------------------------

@test "no cache: a success then a failure shows status unavailable, and nothing of the first run is reused" {
  api_cfg
  build
  ok_page
  [[ $(sec 'Needs you') == *"title ob:el-1"* ]]
  [[ $(sec Projects) == *"<td>ev</td>"* ]]
  printf 500 > "$OA/status/home"
  gone "after a success"
  oa_reset
  build
  ok_page
  [[ $(sec 'Needs you') == *"title ob:el-1"* ]]
  oa_stop
  gone "after a success, server gone"
}

@test "no file is written besides the configured outputs, on success and on failure" {
  api_cfg
  local before after pyc
  # a caller's Python cache settings (the mutation runner has some) would hide a file written beside the reader
  unset PYTHONPYCACHEPREFIX PYTHONDONTWRITEBYTECODE
  # the stub's own state (./oa) and bats' stderr captures are not the tool's
  before=$(cd "$BATS_TEST_TMPDIR" && find . -type f ! -path './oa/*' ! -name 'separate-stderr-*' | sort)
  pyc=$(find "$REPO/libexec" "$REPO/tools" -name '__pycache__' | sort)
  build
  ok_page
  printf 500 > "$OA/status/meta"
  gone "failure"
  after=$(cd "$BATS_TEST_TMPDIR" && find . -type f ! -path './oa/*' ! -name 'separate-stderr-*' | sort)
  [ "$after" = "$(printf '%s\n%s\n' "$before" "./w/out/brief.html" | sort)" ] || { echo "$after"; return 1; }
  [ "$(ls -A "$T/out")" = "brief.html" ]
  [ "$(find "$REPO/libexec" "$REPO/tools" -name '__pycache__' | sort)" = "$pyc" ]
  # and none for the reader, ever: an earlier test of the run would have made the directory already
  [ -z "$(find "$REPO/libexec" -name 'owner?api*.pyc')" ]
}

@test "the token never reaches the page, stdout or stderr on success" {
  api_cfg
  build
  ok_page
  none -qF "$OA_TOKEN" "$OUT"
  none -qF "$OA_TOKEN" <<< "$output"
  none -qF "$OA_TOKEN" <<< "$stderr"
  none -q "$OA_LEAK" "$OUT"
}

