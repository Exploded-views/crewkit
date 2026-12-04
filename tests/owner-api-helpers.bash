# Shared setup for the owner API tests (tests/crewkit-status-owner.bats, tests/owner-api-stub.bats). Load it
# after `load helpers`.
#
# oa_start runs tests/stubs/owner-api on 127.0.0.1 (a random free port) with the vendored golden bodies of
# tests/fixtures/owner-api/. $OA is its state directory; the toggles are files in it (see the stub's header).
# oa_stop ends it by its exact PID. Nothing here reaches a real host.

OA_TOKEN=rt.placeholder.read-only.v1
# shellcheck disable=SC2034  # used by the suites that load this file
OA_LEAK='LEAK-CANARY'

# oa_start: start the stub; sets OA, OA_PID, OA_PORT and OA_URL (http://127.0.0.1:PORT).
oa_start() {
  OA=$BATS_TEST_TMPDIR/oa
  OA_FIX=$REPO/tests/fixtures/owner-api
  mkdir -p "$OA/override" "$OA/status" "$OA/stall" "$OA/drip" "$OA/endless" "$OA/page"
  printf '%s\n' "$OA_TOKEN" > "$OA/token"
  : > "$OA/requests.log"
  # 3>&-: the server must not hold bats' own descriptor open.
  python3 -I "$REPO/tests/stubs/owner-api" "$OA" "$OA_FIX" 3>&- > "$OA/stub.out" 2>&1 &
  OA_PID=$!
  local i
  for ((i = 0; i < 100; i++)); do
    [[ -s $OA/port ]] && break
    command -p sleep 0.1
  done
  [[ -s $OA/port ]] || { cat "$OA/stub.out" >&2; return 1; }
  OA_PORT=$(cat "$OA/port")
  OA_URL=http://127.0.0.1:$OA_PORT
}

# oa_stop: end the stub (a no-op when it is not running).
oa_stop() {
  [[ -n ${OA_PID-} ]] || return 0
  kill "$OA_PID" 2> /dev/null || true
  wait "$OA_PID" 2> /dev/null || true
  OA_PID=
}

# oa_reset: clear every toggle and override, and the request log.
oa_reset() {
  rm -f "$OA"/override/* "$OA"/status/* "$OA"/stall/* "$OA"/drip/* "$OA"/endless/* "$OA"/page/*
  : > "$OA/requests.log"
}

# oa_edit ROUTE JQ-FILTER [JQ-ARGS...]: serve the vendored body of ROUTE (meta, home) changed by the filter.
oa_edit() {
  local route=$1 filter=$2
  shift 2
  jq -c "$@" "$filter" "$OA_FIX/$route.json" > "$OA/override/$route"
}

# oa_raw ROUTE TEXT: serve exactly TEXT for ROUTE.
oa_raw() { printf '%s' "$2" > "$OA/override/$1"; }

# oa_token_file [MODE]: a token file in the test home (default mode 600) holding the stub's token; prints its path.
oa_token_file() {
  local f=$BATS_TEST_TMPDIR/owner.token
  printf '%s\n' "$OA_TOKEN" > "$f"
  chmod "${1:-600}" "$f"
  printf '%s' "$f"
}

# oa_settings: owner_api.url and owner_api.token_file for the running stub, in the test home's user settings.
oa_settings() {
  user_setting "owner_api.url: \"$OA_URL\"" "owner_api.token_file: \"$(oa_token_file)\""
}

# oa_requests: the stub's request log, one JSON object per line.
oa_requests() { cat "$OA/requests.log"; }

