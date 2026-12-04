#!/usr/bin/env bats
# The owner API stub (tests/stubs/owner-api) and the vendored golden bodies it serves (tests/fixtures/owner-api/),
# so neither can drift from what the crewkit-app server answers. The stub listens on 127.0.0.1 only.

bats_require_minimum_version 1.5.0
load helpers
load owner-api-helpers

COMMIT=38a534212c55c0693c46c4b75f38c6250fe2c673

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
}

teardown() { oa_stop; }

# sha FILE: the sha256 hex digest of FILE.
sha() {
  if command -v sha256sum > /dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# get ROUTE [CURL-ARGS...]: GET the route with the right bearer; body in $BATS_TEST_TMPDIR/body, status in $code.
get() {
  local route=$1
  shift
  rm -f "$BATS_TEST_TMPDIR/body"
  fetch "$OA_URL$route" -H "Authorization: Bearer $OA_TOKEN" "$@"
}

# fetch URL [-H 'Name: value']...: one GET through tests/owner-api-get; body in $BATS_TEST_TMPDIR/body,
# headers in $BATS_TEST_TMPDIR/hdr, status in $code.
fetch() {
  code=$(python3 -I "$REPO/tests/owner-api-get" "$1" "$BATS_TEST_TMPDIR/body" "$BATS_TEST_TMPDIR/hdr" "${@:2}")
}

@test "the stub suite runs without curl: the coverage image has none, so requests go through tests/owner-api-get" {
  # an invocation is the word followed by an option; this test's own name and comment are not
  none -qE '(^|[^[:alnum:]_-])cu''rl -' "$BATS_TEST_FILENAME"
}

@test "a page cursor that is a dot name or holds a slash never reaches a state file: the fixture is served" {
  oa_start
  printf '{"leak":"LEAK-CANARY hidden page"}' > "$OA/page/.hidden"
  printf '{"leak":"LEAK-CANARY state file"}' > "$OA/state-file"
  local c
  for c in . .. ./x a/b .hidden ../state-file %2e%2e%2fstate-file; do
    get "/api/v1/needs-owner?limit=50&cursor=$c"
    [ "$code" = 200 ] || { echo "$c: $code"; return 1; }
    cmp "$BATS_TEST_TMPDIR/body" "$REPO/tests/fixtures/owner-api/needs.json" || { echo "$c: not the fixture"; return 1; }
  done
}

@test "the vendored bodies match the MANIFEST: one line per file, the file's sha256 and the crewkit-app commit" {
  local m=$REPO/tests/fixtures/owner-api/MANIFEST n=0 name sum commit
  while read -r name sum commit _; do
    [[ -n $name && $name != '#'* ]] || continue
    n=$((n + 1))
    [[ $commit == "$COMMIT" ]] || { echo "$name: commit $commit"; return 1; }
    [[ $sum =~ ^[0-9a-f]{64}$ ]] || { echo "$name: digest $sum"; return 1; }
    [ "$(sha "$REPO/tests/fixtures/owner-api/$name")" = "$sum" ] || { echo "$name: sha256 differs from its pin"; return 1; }
  done < "$m"
  [ "$n" -eq 3 ]
  [ "$(grep -v '^#' "$m" | awk '{print $1}' | sort | tr '\n' ' ')" = "home.json meta.json needs.json " ]
  # nothing else in the directory is served
  [ "$(ls "$REPO/tests/fixtures/owner-api" | LC_ALL=C sort | tr '\n' ' ')" = "MANIFEST home.json meta.json needs.json " ]
}

@test "the vendored bodies are the three v1 schemas, with codenames and placeholders only" {
  local d=$REPO/tests/fixtures/owner-api
  [ "$(jq -r .schema "$d/meta.json")" = crewkit.owner.meta/v1 ]
  [ "$(jq -r .schema "$d/home.json")" = crewkit.owner.home/v1 ]
  [ "$(jq -r .schema "$d/needs.json")" = crewkit.owner.needs/v1 ]
  [ "$(grep -ho 'https\?://[^"]*' "$d"/*.json | grep -vc '^https://example\.invalid/')" -eq 0 ]
}

@test "the stub serves the bodies byte for byte on 127.0.0.1, with an ETag, for the right bearer only" {
  oa_start
  [[ $OA_URL == http://127.0.0.1:* ]]
  local r
  for r in meta home; do
    get "/api/v1/$r"
    [ "$code" = 200 ]
    cmp "$BATS_TEST_TMPDIR/body" "$REPO/tests/fixtures/owner-api/$r.json"
  done
  get /api/v1/needs-owner
  [ "$code" = 200 ]
  cmp "$BATS_TEST_TMPDIR/body" "$REPO/tests/fixtures/owner-api/needs.json"
  get /api/v1/meta
  grep -qi '^etag: ' "$BATS_TEST_TMPDIR/hdr"
  fetch "$OA_URL/api/v1/meta"
  [ "$code" = 401 ]
  grep -q "$OA_LEAK" "$BATS_TEST_TMPDIR/body"
  fetch "$OA_URL/api/v1/meta" -H "Authorization: Bearer wrong"
  [ "$code" = 401 ]
  get /api/v1/nothing
  [ "$code" = 404 ]
}

@test "the stub logs method, path and lower-cased headers of every request" {
  oa_start
  get /api/v1/home -H 'Cookie: s=1' -H 'If-None-Match: "x"'
  [ "$(oa_requests | wc -l | tr -d ' ')" -eq 1 ]
  oa_requests | jq -e --arg t "Bearer $OA_TOKEN" '
    .method == "GET" and .path == "/api/v1/home" and .headers.authorization == $t
    and .headers.cookie == "s=1" and .headers["if-none-match"] == "\"x\""'
}

@test "the stub's toggles: a status with a canary body, 304 with none, a redirect, an override and a stall" {
  oa_start
  printf 500 > "$OA/status/meta"
  get /api/v1/meta
  [ "$code" = 500 ]
  grep -q "$OA_LEAK" "$BATS_TEST_TMPDIR/body"
  printf 304 > "$OA/status/meta"
  get /api/v1/meta
  [ "$code" = 304 ]
  [ ! -s "$BATS_TEST_TMPDIR/body" ]
  printf 302 > "$OA/status/meta"
  get /api/v1/meta
  [ "$code" = 302 ]
  rm "$OA/status/meta"
  printf '{"x":1}' > "$OA/override/home"
  get /api/v1/home
  [ "$(cat "$BATS_TEST_TMPDIR/body")" = '{"x":1}' ]
  printf 2 > "$OA/stall/meta"
  local t0=$SECONDS
  get /api/v1/meta
  [ "$code" = 200 ]
  [ $((SECONDS - t0)) -ge 2 ]
}
