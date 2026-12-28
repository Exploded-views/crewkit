#!/usr/bin/env bats
# libexec/crewkit-sockwrite: the writer of the socket-first bus wake. `python3 -I libexec/crewkit-sockwrite` takes the request text on stdin, builds the
# auth line from CLAUDE_CODE_MESSAGING_TOKEN and the user line with json.dumps, connects to
# CLAUDE_CODE_MESSAGING_SOCKET, writes both lines, shuts down its write side, reads any frames for
# up to T seconds, and prints ONE JSON line on stdout:
#
#   {"result": "ok" | "refused" | "no-socket" | "error", "frame": null | {"type": ..., "class": ...}}
#
# frame (only on refused) holds the frame's type and a reason class, never the frame's text.
# This suite pins that stdout shape: the result words, and the frame's type and reason class under
# the keys type and class. The exit status is not pinned.
#
# Env knobs (tests only; T = 3 s and a 5 s hard limit are the defaults):
#   CK_SOCKWRITE_T       seconds to read frames after the write (default 3)
#   CK_SOCKWRITE_LIMIT   seconds for the whole writer (default 5)
# The server is tests/stubs/sock-server. No single sleep here is longer than 2 s; waits are polls
# (up to 5 s) that return as soon as the condition holds. The messaging environment of a real
# claude session is unset in setup, and the suite's own values are exported after that.

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers

TOK='tok_msg_SECRET_0123456789'
NOTICE='bus: 1 new (hq-air #qb-3 task), read your inbox (crewkit wake; no reply needed, read your inbox)'

setup() {
  ck_setup
  # a short socket directory: a unix socket path is limited (104 bytes on macOS)
  # (a long TMPDIR falls back to /tmp before the test skips; teardown removes the directory)
  SDIR=$(mktemp -d "${TMPDIR:-/tmp}/cks.XXXXXX")
  if [ "${#SDIR}" -gt 90 ]; then
    rmdir "$SDIR"
    SDIR=$(mktemp -d /tmp/cks.XXXXXX)
  fi
  SOCK=$SDIR/c.sock
  [ "${#SOCK}" -le 100 ] || skip "socket path too long: ${#SOCK}"
  SRV=$BATS_TEST_TMPDIR/srv
  WRITER=$REPO/libexec/crewkit-sockwrite
  mkdir -p "$SRV"
  unset CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_MESSAGING_TOKEN CLAUDE_PROJECT_DIR
  export CLAUDE_CODE_MESSAGING_SOCKET=$SOCK CLAUDE_CODE_MESSAGING_TOKEN=$TOK
  export CK_SOCKWRITE_T=0.5 CK_SOCKWRITE_LIMIT=2
}

teardown() {
  if [ -s "$SRV/pid" ]; then kill "$(cat "$SRV/pid")" 2> /dev/null || true; fi
  if [ -n "${SDIR:-}" ]; then rm -rf "$SDIR"; fi
  return 0
}

# wait_for CMD...: poll (5 s at most, each sleep 0.1 s) until CMD succeeds.
wait_for() { local i; for i in $(seq 50); do "$@" && return 0; sleep 0.1; done; return 1; }

# serve [OPTS...]: the stub socket server on $SOCK, logging into $SRV (see tests/stubs/sock-server).
serve() {
  python3 -I "$REPO/tests/stubs/sock-server" "$SOCK" "$SRV" "$@" > "$SRV/out" 2>&1 3>&- &
  echo $! > "$SRV/pid"
  wait_for test -e "$SRV/ready"
}

# write_with TEXT [ENV-ARGS...]: the request text on stdin, the writer run isolated
# (python3 -I <path>), with extra `env` arguments (VAR=value, or -u NAME).
write_with() {
  local text=$1
  shift
  printf '%s' "$text" | env "$@" python3 -I "$WRITER"
}

result() { jq -r .result <<< "$output"; }

@test "it writes exactly two lines: the auth line from its environment, then the user line with the request text" {
  serve
  run --separate-stderr write_with "$NOTICE"
  wait_for test -e "$SRV/eof.1"
  [ "$(jq -sc length "$SRV/conn.1")" -eq 2 ]
  [ "$(wc -l < "$SRV/conn.1" | tr -d ' ')" -eq 2 ]
  [ "$(sed -n 1p "$SRV/conn.1" | jq -c .)" = "{\"type\":\"auth\",\"token\":\"$TOK\"}" ]
  [ "$(sed -n 2p "$SRV/conn.1" | jq -c '{type, role: .message.role}')" = '{"type":"user","role":"user"}' ]
  [ "$(sed -n 2p "$SRV/conn.1" | jq -r .message.content)" = "$NOTICE" ]
}

@test "it shuts down its write side: the server sees the end of the stream, and one connection only" {
  serve
  run --separate-stderr write_with "$NOTICE"
  wait_for test -e "$SRV/eof.1"
  [ -e "$SRV/eof.1" ]
  [ ! -e "$SRV/conn.2" ]
}

@test "quotes, backslashes, unicode and a newline in the request stay one JSON string on two wire lines" {
  local text
  text=$(printf 'say "hi" \\ back\\slash caf\xc3\xa9 \xe2\x9c\x93\nsecond line')
  serve
  run --separate-stderr write_with "$text"
  wait_for test -e "$SRV/eof.1"
  [ "$(wc -l < "$SRV/conn.1" | tr -d ' ')" -eq 2 ]
  sed -n 2p "$SRV/conn.1" | jq -j .message.content > "$BATS_TEST_TMPDIR/content"
  printf '%s' "$text" | cmp - "$BATS_TEST_TMPDIR/content"
}

@test "a token with a quote and a backslash is escaped in the auth line (json.dumps, not string pasting)" {
  serve
  run --separate-stderr write_with "$NOTICE" 'CLAUDE_CODE_MESSAGING_TOKEN=a"b\c d'
  wait_for test -e "$SRV/eof.1"
  [ "$(sed -n 1p "$SRV/conn.1" | jq -r .token)" = 'a"b\c d' ]
}

@test "ok: a server that closes at once with no frame" {
  serve
  run --separate-stderr write_with "$NOTICE"
  [ "$(result)" = ok ]
}

@test "ok: no frame within T is a delivery (a server that holds the line open and says nothing)" {
  serve --hold
  run --separate-stderr write_with "$NOTICE" CK_SOCKWRITE_T=0.4
  [ "$(result)" = ok ]
}

@test "ok: a frame that is not an error does not refuse" {
  serve --reply '{"type":"system","subtype":"ready"}'
  run --separate-stderr write_with "$NOTICE"
  [ "$(result)" = ok ]
}

@test "refused: an error frame is reported by type and reason class, never by its text" {
  serve --reply '{"type":"error","code":"rate_limited","message":"PLANTED-REFUSAL-TEXT"}'
  run --separate-stderr write_with "$NOTICE"
  [ "$(result)" = refused ]
  jq -e '.frame.type == "error" and (.frame.class | type == "string" and length > 0)' <<< "$output"
  none -q PLANTED-REFUSAL-TEXT <<< "$output$stderr"
}

@test "refused: an error frame with no trailing newline, then the close, is parsed like any other" {
  serve --reply-raw '{"type":"error","code":"rate_limited","message":"PLANTED-REFUSAL-TEXT"}'
  run --separate-stderr write_with "$NOTICE"
  [ "$(result)" = refused ]
  jq -e '.frame.type == "error" and .frame.class == "rate-limited"' <<< "$output"
  none -q PLANTED-REFUSAL-TEXT <<< "$output$stderr"
}

@test "refused: a frame that echoes the token never puts it in the output" {
  serve --reply "{\"type\":\"error\",\"message\":\"bad token $TOK\"}"
  run --separate-stderr write_with "$NOTICE"
  [ "$(result)" = refused ]
  none -q "$TOK" <<< "$output$stderr"
}

@test "it keeps reading after the write: an error frame that arrives inside T is seen" {
  serve --delay 0.3 --reply '{"type":"error","code":"denied"}'
  run --separate-stderr write_with "$NOTICE" CK_SOCKWRITE_T=1.5
  [ "$(result)" = refused ]
}

@test "a frame that arrives after T is not waited for: the result is ok" {
  serve --delay 1.2 --reply '{"type":"error","code":"denied"}'
  run --separate-stderr write_with "$NOTICE" CK_SOCKWRITE_T=0.3
  [ "$(result)" = ok ]
}

@test "no-socket: the socket path does not exist; nothing is sent anywhere" {
  run --separate-stderr write_with "$NOTICE"
  [ "$(result)" = no-socket ]
}

@test "no-socket: no CLAUDE_CODE_MESSAGING_SOCKET in the environment" {
  serve
  run --separate-stderr write_with "$NOTICE" -u CLAUDE_CODE_MESSAGING_SOCKET
  [ "$(result)" = no-socket ]
  [ ! -s "$SRV/conn.1" ]
}

@test "a dead socket file (nobody listening) is never ok or refused" {
  python3 -I -c 'import socket, sys; s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$SOCK"
  [ -S "$SOCK" ]
  run --separate-stderr write_with "$NOTICE"
  [ "$(result)" != ok ]
  [ "$(result)" != refused ]
  jq -e '.result == "error" or .result == "no-socket"' <<< "$output"
}

@test "no token in the environment: nothing is delivered (no user line goes out)" {
  serve
  run --separate-stderr write_with "$NOTICE" -u CLAUDE_CODE_MESSAGING_TOKEN
  jq -e '.result == "error" or .result == "no-socket"' <<< "$output"
  [ ! -e "$SRV/conn.1" ] || none -q '"type": *"user"' "$SRV/conn.1"
}

@test "the 5 s hard limit holds for the whole writer: a server that never reads ends in error, in time" {
  serve --no-read
  local big="$BATS_TEST_TMPDIR/big.txt" start=$SECONDS small
  head -c 8000000 /dev/zero | tr '\0' a > "$big"
  # The writer's socket gets a small send buffer: the default is the machine's, and one that takes the whole message
  # makes a server that never reads look like one that said nothing (ok).
  small='import runpy, socket, sys
class Small(socket.socket):
    def __init__(self, *args, **kw):
        super().__init__(*args, **kw)
        self.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65536)
socket.socket = Small
runpy.run_path(sys.argv[1], run_name="__main__")'
  run --separate-stderr timeout 8 env CK_SOCKWRITE_LIMIT=1 CK_SOCKWRITE_T=0.4 python3 -I -c "$small" "$WRITER" < "$big"
  [ "$(result)" = error ] || { echo "exit $status, output: $output"; false; }
  [ $((SECONDS - start)) -le 5 ]
}

@test "the token value is never printed, on any result" {
  serve
  run --separate-stderr write_with "$NOTICE"
  none -q "$TOK" <<< "$output$stderr"
  run --separate-stderr write_with "$NOTICE" "CLAUDE_CODE_MESSAGING_SOCKET=$BATS_TEST_TMPDIR/none.sock"
  [ "$(result)" = no-socket ]
  none -q "$TOK" <<< "$output$stderr"
}

@test "the request text is read from stdin, never from argv: extra arguments are not part of the message" {
  serve
  printf '%s' "$NOTICE" | python3 -I "$WRITER" EXTRA-ARGUMENT-TEXT > /dev/null 2>&1 || true
  wait_for test -e "$SRV/eof.1"
  none -q EXTRA-ARGUMENT-TEXT "$SRV/conn.1"
}
