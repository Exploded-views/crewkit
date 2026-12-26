#!/usr/bin/env bats
# `crewkit bus listen` (libexec/crewkit-bus-listen): the per-claude-process delivery agent of the
# socket-first bus wake. It has no bus
# access. The waker drops <offer-id>.req into the listener's spool (the offer id is in the NAME; the
# content is only the notice text); the listener renames it to <offer-id>.taking, writes it to its
# own claude process's socket through libexec/crewkit-sockwrite, writes <offer-id>.rcpt and removes
# .taking.
#
# The process tree, the claude binary and the socket are all fakes:
#   - CK_PROC_ROOT      a directory consulted INSTEAD of /proc for every pid lookup (ancestor walk,
#                       exe, argv, start time, liveness): <root>/<pid>/{stat,exe,cmdline}. It is
#                       exclusive when set: a pid with no entry is gone, whatever the host's pid
#                       space holds. Removing a pid's directory is "that process is gone"; a
#                       different stat field 22 is pid reuse. (Linux /proc form only: on Darwin
#                       `start` does nothing at all, see CK_UNAME.)
#   - CK_LISTEN_FROM_PID  the pid where the ancestor walk starts (default: the caller's parent),
#                       so the fake tree is self-contained
#   - CK_LISTEN_POLL    the spool and liveness poll, in seconds (default 1)
#   - CK_SOCKWRITE_T / CK_SOCKWRITE_LIMIT   passed through to the writer (see crewkit-sockwrite.bats);
#                       `launch` passes CK_SOCKWRITE_T=0.5 by default, so a listener never waits the
#                       writer's default 3 s for a frame (a test overrides it through LENV)
#   - CLAUDE_PROJECT_DIR  the project directory whose .claude/settings*.json the listener reads
#                       (the dispatcher runs every verb from $HOME, so the project cannot be a cwd)
#   - CK_MANAGED_SETTINGS  the managed settings file the listener reads (default on Linux:
#                       /etc/claude-code/managed-settings.json). Every test sets it, to a path
#                       that does not exist unless the test writes it, so a host's file never matters
#   - CK_UNAME          overrides `uname -s` (tests only). `launch` passes CK_UNAME=Linux by default, so
#                       a run does not depend on the host's uname; a test overrides it through LENV.
#                       `start` checks it FIRST, before any /proc walk (not observable by a
#                       test, since both orders write nothing): on Darwin it exits 0 and writes
#                       nothing (no home, no registration, no process)
#   - CK_NOW            the stamp of a `start` (an older stamp never overwrites a newer sid; with
#                       equal stamps the later write wins: the tie rule)
# The environment of the real messaging session (CLAUDE_CODE_MESSAGING_SOCKET and _TOKEN,
# CLAUDE_PROJECT_DIR) is unset in setup, and a launch without a socket or token removes them
# explicitly, so a run from inside a claude session behaves as a run on a bare host.
# The server is tests/stubs/sock-server. No single sleep here is longer than 2 s; waits are polls
# (up to 5 s) that return as soon as the condition holds. nlisten pins the listener's argv: it
# counts session leaders whose command line holds libexec/crewkit-bus-listen of the test tree.
#
# Interface this suite assumes:
#   crewkit bus listen start --session-id ID     the SessionStart hook (`bus` is a two-word family
#                                                in the dispatcher, like `node report`; the hyphen
#                                                rule for the first word stays)
#   crewkit bus listen mode < hook-json          the hooks that carry permission_mode: finds the
#                                                listener home by the claude ancestor and writes
#                                                <home>/mode (nothing when the input has none)
# Home: <state_dir>/listen/<claude pid>-<claude start>/ (reg.json, sid, lock, mode, spool/,
# spool/late/). Settings read: user ~/.claude/settings.json, project and project-local
# $CLAUDE_PROJECT_DIR/.claude/settings.json and settings.local.json, and the managed file. Keys:
# permissions.defaultMode, and a top-level crossSessionInbound. Anything other than `on` for
# wake.listen is off for `start`, which exits 0 (a SessionStart hook never fails).

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers
# scale_of (the repository's time scale; CREWKIT_TEST_TIME_SCALE widens the timing bounds in the slow
# kcov lane). Sourcing it also defines its other helpers and a setup_file that warns about a bad
# scale; this file's own alive() is defined below and wins.
load memory-notices-helpers

SID=0b6f1c2e-6f9e-4b7a-9d55-3c1f00aa1234
SID2=9c1d2e3f-0000-4000-8000-00000000beef
T0=1793000000
CPID=5000001 CSTART=424242 CVER=2.1.346
HPID=5000003
TOK='tok_msg_SECRET_0123456789'
NOTICE='bus: 1 new (hq-air #qb-3 task), read your inbox (crewkit wake; no reply needed, read your inbox)'
OFFER1=hq-node-1793000000-aaaa1111
OFFER2=hq-node-1793000001-bbbb2222
OFFER3=hq-node-1793000002-cccc3333
SHAPES=('{"type":"auth","token":"' '{"type":"user","message":{"role":"user","content":"' CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_MESSAGING_TOKEN)

setup() {
  ck_setup
  TS=$(scale_of "${CREWKIT_TEST_TIME_SCALE:-}")
  PROC=$BATS_TEST_TMPDIR/proc
  mkdir -p "$PROC"
  ZEROS=$(printf ' 0%.0s' $(seq 17))
  LISTEN=$HOME/.local/state/crewkit/listen
  CH=$LISTEN/$CPID-$CSTART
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
  SHIM=$BATS_TEST_TMPDIR/shim
  PROJ=$BATS_TEST_TMPDIR/project
  MANAGED=$BATS_TEST_TMPDIR/managed-settings.json
  EXE=$HOME/.local/share/claude/versions/$CVER
  CEXE=$EXE
  mkdir -p "$SRV" "$SHIM" "$PROJ/.claude" "$HOME/.claude"
  MSG_SOCKET=$SOCK MSG_TOKEN=$TOK
  LENV=()
  # nothing of the host's claude session leaks in
  unset CLAUDE_ENV_FILE CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_MESSAGING_TOKEN CLAUDE_PROJECT_DIR CK_UNAME CLAUDE_CONFIG_DIR
  export CK_MANAGED_SETTINGS=$MANAGED
  user_setting "wake.listen: on" "wake.listen_versions: $CVER"
  make_exe "$EXE"
  fake_claude
}

teardown() {
  local r p
  for r in "$LISTEN"/*/reg.json; do
    [ -f "$r" ] || continue
    p=$(jq -r '.pid // empty' "$r" 2> /dev/null) || p=''
    if [ -n "$p" ]; then kill "$p" 2> /dev/null || true; fi
  done
  if [ -s "$SRV/pid" ]; then kill "$(cat "$SRV/pid")" 2> /dev/null || true; fi
  # any other listener (one that never registered) sees its claude gone on its next poll
  rm -rf "${PROC:?}"
  if [ -n "${SDIR:-}" ]; then rm -rf "$SDIR"; fi
  return 0
}

# ---- helpers ------------------------------------------------------------------------------------

# wait_for CMD...: poll (5 s at most, each sleep 0.1 s) until CMD succeeds.
wait_for() { local i; for i in $(seq 50); do "$@" && return 0; sleep 0.1; done; return 1; }

# fake_proc PID PPID START EXE ARGV0 [ARGV...]: a fake /proc entry.
fake_proc() {
  local p=$1 pp=$2 st=$3 exe=$4 a
  shift 4
  mkdir -p "$PROC/$p"
  printf '%s (x) S %s%s %s 0 0\n' "$p" "$pp" "$ZEROS" "$st" > "$PROC/$p/stat"
  ln -sfn "$exe" "$PROC/$p/exe"
  : > "$PROC/$p/cmdline"
  for a in "$@"; do printf '%s\0' "$a" >> "$PROC/$p/cmdline"; done
}

# chain BASE START EXE [ARGV...]: claude (BASE) <- a shell (BASE+1) <- the hook process (BASE+2).
# CCPPID is claude's own parent (default 1).
chain() {
  local base=$1 st=$2 exe=$3
  shift 3
  fake_proc "$base" "${CCPPID:-1}" "$st" "$exe" claude "$@"
  fake_proc $((base + 1)) "$base" $((st + 100)) /usr/bin/bash bash
  fake_proc $((base + 2)) $((base + 1)) $((st + 200)) /usr/bin/bash bash
}
# fake_claude [ARGV...]: the default chain ($CPID, hook $HPID) over $CEXE.
fake_claude() { chain "$CPID" "$CSTART" "$CEXE" "$@"; }

# make_exe PATH [LINE...]: a stub claude binary holding these lines (default: every frame shape).
make_exe() {
  local f=$1
  shift
  mkdir -p "$(dirname "$f")"
  if (($#)); then printf '%s\n' "$@" > "$f"; else printf '%s\n' "${SHAPES[@]}" > "$f"; fi
  chmod 755 "$f"
}

# launch SID FROM_PID: the SessionStart hook's call, from the hook process FROM_PID. Output to a file
# (a listener that kept its stdio open would hang a `run`); fd 3 closed so bats does not wait.
launch() {
  # `env -u` options come first (env stops reading options at the first NAME=value)
  # CK_UNAME=Linux and CK_SOCKWRITE_T=0.5 are defaults a test overrides through LENV (it comes last)
  local -a u=() e=(CK_PROC_ROOT="$PROC" CK_LISTEN_FROM_PID="$2" CK_LISTEN_POLL=0.1 CLAUDE_PROJECT_DIR="$PROJ" CK_MANAGED_SETTINGS="$MANAGED" CK_UNAME=Linux CK_SOCKWRITE_T=0.5)
  if [ -z "$MSG_SOCKET" ]; then u+=(-u CLAUDE_CODE_MESSAGING_SOCKET); else e+=(CLAUDE_CODE_MESSAGING_SOCKET="$MSG_SOCKET"); fi
  if [ -z "$MSG_TOKEN" ]; then u+=(-u CLAUDE_CODE_MESSAGING_TOKEN); else e+=(CLAUDE_CODE_MESSAGING_TOKEN="$MSG_TOKEN"); fi
  e+=("${LENV[@]}")
  ( env ${u[@]+"${u[@]}"} "${e[@]}" timeout 10 "$TREE/bin/crewkit" bus listen start --session-id "$1" ) >> "$BATS_TEST_TMPDIR/start.out" 2>&1 3>&- < /dev/null
}
# start_l [SID]: launch for the default chain; the status in START_RC.
start_l() { START_RC=0; launch "${1:-$SID}" "$HPID" || START_RC=$?; }

# hook_mode JSON: the mode-carrying hooks' call, from the hook process.
hook_mode() {
  printf '%s' "$1" | env CK_PROC_ROOT="$PROC" CK_LISTEN_FROM_PID="${2:-$HPID}" CK_MANAGED_SETTINGS="$MANAGED" "$TREE/bin/crewkit" bus listen mode
}

serve() {
  python3 -I "$REPO/tests/stubs/sock-server" "$SOCK" "$SRV" "$@" > "$SRV/out" 2>&1 3>&- &
  echo $! > "$SRV/pid"
  wait_for test -e "$SRV/ready"
}

reg() { jq -r "$1" "$CH/reg.json"; }
reg_is() { [ -f "$CH/reg.json" ] && [ "$(jq -r "$1" "$CH/reg.json" 2> /dev/null)" = "$2" ]; }
# started: the default listener has registered with a contract.
started() { [ -f "$CH/reg.json" ] && [ -n "$(jq -r '.contract // empty' "$CH/reg.json" 2> /dev/null)" ]; }
# dead PID: gone or a zombie.
dead() {
  local p=$1
  kill -0 "$p" 2> /dev/null || return 0
  [ -r "/proc/$p/stat" ] && [ "$(sed 's/^.*) //; s/ .*//' "/proc/$p/stat")" = Z ]
}
alive() { ! dead "$1"; }
pid_changed_from() { [ "$(jq -r .pid "$CH/reg.json" 2> /dev/null)" != "$1" ]; }
# nlisten: how many listeners run this test tree's listener script. Session leaders only (the
# listener does setsid): its command substitutions are forked children with the same argv and must
# not count. Pins the listener's argv: it holds <tree>/libexec/crewkit-bus-listen.
nlisten() {
  ps -eo pid=,sid=,args= | awk -v s="$TREE/libexec/crewkit-bus-listen" '$1 == $2 && index($0, s) { n++ } END { print n + 0 }'
}
none_running() { [ "$(nlisten)" -eq 0 ]; }
nl_is() { [ "$(nlisten)" -eq "$1" ]; }
nl_ge() { [ "$(nlisten)" -ge "$1" ]; }

# drop OFFER TEXT [MTIME]: a spool request, written as the waker does (tmp file, then rename).
drop() {
  printf '%s' "$2" > "$CH/spool/$1.req.tmp"
  if [ -n "${3:-}" ]; then touch -t "$3" "$CH/spool/$1.req.tmp"; fi
  mv "$CH/spool/$1.req.tmp" "$CH/spool/$1.req"
}
rcpt_ready() { [ -s "$CH/spool/$1.rcpt" ]; }
taking_gone() { [ ! -e "$CH/spool/$1.taking" ]; }
rcpt() { jq -r "$2" "$CH/spool/$1.rcpt"; }
# sent K: the text of the user line of the K-th connection.
sent() { sed -n 2p "$SRV/conn.$1" | jq -r .message.content; }

# up: server, listener started, registered with its contract.
up() { serve "$@"; start_l; wait_for started; }

shim_log() { # NAME LOG: a PATH shim that logs its argv and runs the real command
  local real
  real=$(command -v "$1")
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' "$2" "$real" > "$SHIM/$1"
  chmod 755 "$SHIM/$1"
}
shim_stub() { # NAME LOG: a PATH shim that logs its argv and does nothing else (never runs the real command)
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nexit 0\n' "$2" > "$SHIM/$1"
  chmod 755 "$SHIM/$1"
}

# ---- off, and unchanged --------------------------------------------------------------------------

@test "wake.listen off: start does nothing (no home, no spool, no registration, no process)" {
  user_setting "wake.listen: off"
  start_l
  [ "$START_RC" -eq 0 ]
  [ ! -d "$LISTEN" ] || [ -z "$(ls -A "$LISTEN")" ]
  [ "$(nlisten)" -eq 0 ]
}

@test "wake.listen unset behaves as off" {
  rm -f "$HOME/.claude/crewkit.md"
  user_setting "wake.listen_versions: $CVER"
  start_l
  [ "$START_RC" -eq 0 ]
  [ ! -d "$LISTEN" ] || [ -z "$(ls -A "$LISTEN")" ]
  [ "$(nlisten)" -eq 0 ]
}

@test "a bad wake.listen value is off for start: exit 0 (a SessionStart hook never fails), nothing started" {
  user_setting "wake.listen: sometimes" "wake.listen_versions: $CVER"
  start_l
  [ "$START_RC" -eq 0 ]
  [ ! -d "$LISTEN" ] || [ -z "$(ls -A "$LISTEN")" ]
  [ "$(nlisten)" -eq 0 ]
}

@test "CK_UNAME Darwin: start exits 0 and writes nothing (no home, no registration, no process)" {
  serve
  LENV=(CK_UNAME=Darwin)
  start_l
  [ "$START_RC" -eq 0 ]
  # nothing is written: the waker types because no listener qualifies
  [ ! -d "$LISTEN" ] || [ -z "$(ls -A "$LISTEN")" ]
  [ ! -e "$CH" ]
  sleep 0.5
  [ ! -d "$LISTEN" ] || [ -z "$(ls -A "$LISTEN")" ]
  [ "$(nlisten)" -eq 0 ]
  [ ! -e "$SRV/conn.1" ]
}

@test "CK_UNAME Linux: the listener starts as usual (contract ok)" {
  LENV=(CK_UNAME=Linux)
  up
  [ "$(reg .contract)" = ok ]
  nl_ge 1
}

# ---- ancestry and identity -----------------------------------------------------------------------

@test "start walks its ancestors to the claude process, registers, and returns at once" {
  serve
  local t=$SECONDS
  start_l
  [ "$START_RC" -eq 0 ]
  [ $((SECONDS - t)) -le $((3 * TS)) ]
  wait_for started
  [ "$(reg .claude_pid)" = "$CPID" ]
  [ "$(reg .claude_start)" = "$CSTART" ]
  [ "$(reg .claude_version)" = "$CVER" ]
  [ "$(reg .session_id)" = "$SID" ]
  [ "$(reg .socket)" = "$SOCK" ]
  [ "$(reg .contract)" = ok ]
  [ -n "$(reg .start)" ]
  [ "$(reg .pid)" != "$CPID" ]
  alive "$(reg .pid)"
  [ -d "$CH/spool/late" ]
  grep -q "$SID" "$CH/sid"
}

@test "the version comes from the exe path, never from running claude --version" {
  shim_stub claude "$BATS_TEST_TMPDIR/claude.log"
  LENV=(PATH="$SHIM:$PATH")
  up
  [ "$(reg .claude_version)" = "$CVER" ]
  [ ! -s "$BATS_TEST_TMPDIR/claude.log" ]
}

@test "the nearest claude ancestor is the listener's process (the first exe under claude/versions)" {
  make_exe "$HOME/.local/share/claude/versions/2.1.340"
  fake_proc 5000099 1 111111 "$HOME/.local/share/claude/versions/2.1.340" claude
  CCPPID=5000099 fake_claude
  up
  [ "$(reg .claude_pid)" = "$CPID" ]
  [ "$(reg .claude_version)" = "$CVER" ]
}

@test "no claude ancestor: nothing is started" {
  chain "$CPID" "$CSTART" /usr/bin/bash
  start_l
  [ "$START_RC" -eq 0 ]
  [ ! -d "$LISTEN" ] || [ -z "$(ls -A "$LISTEN")" ]
  [ "$(nlisten)" -eq 0 ]
}

@test "start closes its stdio and detaches (the listener holds none of the caller's descriptors)" {
  [ -d /proc/self/fd ] || skip "no /proc"
  serve
  start_l
  wait_for started
  local lp fd
  lp=$(reg .pid)
  for fd in 0 1 2; do
    [ ! -e "/proc/$lp/fd/$fd" ] || [ "$(readlink "/proc/$lp/fd/$fd")" = /dev/null ]
  done
}

@test "a second start for the same claude process writes sid and forks nothing" {
  up
  local lp n
  lp=$(reg .pid)
  wait_for nl_ge 1
  n=$(nlisten)
  # both starts carry the same CK_NOW stamp: on a tie the later write wins (the tie rule)
  start_l "$SID2"
  [ "$START_RC" -eq 0 ]
  wait_for reg_is .session_id "$SID2"
  grep -q "$SID2" "$CH/sid"
  [ "$(reg .pid)" = "$lp" ]
  wait_for nl_is "$n"
  [ "$(ls "$LISTEN" | wc -l | tr -d ' ')" -eq 1 ]
}

@test "a start race leaves one listener, reading the newest sid" {
  serve
  # one listener's process count, from a single start of another claude process
  chain 5000011 555555 "$EXE"
  launch "$SID" 5000013
  wait_for test -s "$LISTEN/5000011-555555/reg.json"
  local one i pids=()
  wait_for nl_ge 1
  one=$(nlisten)
  [ "$one" -ge 1 ]
  # five racing starts for the default claude process; the newest stamp is the fifth, which uses SID2
  local sid
  for i in 1 2 3 4 5; do
    sid="0b6f1c2e-0000-4000-8000-00000000000$i"; [ "$i" = 5 ] && sid=$SID2
    CK_NOW=$((T0 + i)) launch "$sid" "$HPID" &
    pids+=($!)
  done
  wait "${pids[@]}"
  wait_for reg_is .session_id "$SID2"
  wait_for nl_is $((2 * one))
  # a passing moment of the right count is not enough: re-check after one poll interval
  sleep 0.2
  nl_is $((2 * one))
  [ "$(ls "$LISTEN" | wc -l | tr -d ' ')" -eq 2 ]
}

@test "an older start stamp never overwrites a newer sid" {
  serve
  CK_NOW=$((T0 + 10)) launch "$SID2" "$HPID"
  wait_for reg_is .session_id "$SID2"
  CK_NOW=$T0 launch "$SID" "$HPID"
  sleep 0.5
  [ "$(reg .session_id)" = "$SID2" ]
  grep -q "$SID2" "$CH/sid"
}

@test "a listener killed outright frees its lock: the next start forks a new one" {
  up
  local lp
  lp=$(reg .pid)
  kill -KILL "$lp"
  wait_for dead "$lp"
  start_l
  wait_for pid_changed_from "$lp"
  [ "$(reg .pid)" != "$lp" ]
  alive "$(reg .pid)"
}

@test "the listener exits when its claude process is gone, and removes reg.json" {
  up
  local lp
  lp=$(reg .pid)
  rm -rf "${PROC:?}/$CPID"
  wait_for dead "$lp"
  [ ! -e "$CH/reg.json" ]
}

@test "pid reuse counts as gone: the claude pid with another start time ends the listener" {
  up
  local lp
  lp=$(reg .pid)
  fake_proc "$CPID" 1 999999 "$EXE" claude
  wait_for dead "$lp"
  [ ! -e "$CH/reg.json" ]
}

@test "the listener exits when its socket path is gone" {
  up
  local lp
  lp=$(reg .pid)
  rm -f "$SOCK"
  wait_for dead "$lp"
  [ ! -e "$CH/reg.json" ]
}

@test "a claude with no socket in its environment: no-socket, and the listener does not stay" {
  MSG_SOCKET=''
  start_l
  [ "$START_RC" -eq 0 ]
  wait_for started
  [ "$(reg .contract)" = no-socket ]
  wait_for none_running
  [ "$(nlisten)" -eq 0 ]
}

@test "there is no CLAUDE_ENV_FILE export: the file is never written, by start or by the mode hook" {
  local envfile=$BATS_TEST_TMPDIR/envfile
  : > "$envfile"
  export CLAUDE_ENV_FILE=$envfile
  up
  hook_mode '{"hook_event_name":"UserPromptSubmit","permission_mode":"plan"}'
  [ ! -s "$envfile" ]
}

# ---- registration, housekeeping ------------------------------------------------------------------

@test "reg.json carries no secret, and no token is on disk anywhere under the state" {
  up
  drop "$OFFER1" "$NOTICE"
  wait_for rcpt_ready "$OFFER1"
  none -q "$TOK" "$CH/reg.json"
  none -rq "$TOK" "$HOME/.local/state"
  none -rq "$TOK" "$HOME/.config"
}

@test "start creates spool/ and spool/late/, drops late/ files older than a day and stale *.req.tmp files" {
  mkdir -p "$CH/spool/late"
  : > "$CH/spool/late/old.req"
  : > "$CH/spool/late/fresh.req"
  : > "$CH/spool/stale.req.tmp"
  touch -t 202301010000 "$CH/spool/late/old.req" "$CH/spool/stale.req.tmp"
  serve
  start_l
  wait_for started
  [ -d "$CH/spool/late" ]
  [ ! -e "$CH/spool/late/old.req" ]
  [ -e "$CH/spool/late/fresh.req" ]
  [ ! -e "$CH/spool/stale.req.tmp" ]
}

# ---- the spool: delivery -------------------------------------------------------------------------

@test "a request is taken, written to the socket as two lines, and answered with an ok receipt; .taking is gone" {
  up
  drop "$OFFER1" "$NOTICE"
  wait_for rcpt_ready "$OFFER1"
  [ "$(rcpt "$OFFER1" .offer_id)" = "$OFFER1" ]
  [ "$(rcpt "$OFFER1" .result)" = ok ]
  jq -e 'has("at") and has("frame") and (.at | type == "number")' "$CH/spool/$OFFER1.rcpt"
  [ ! -e "$CH/spool/$OFFER1.req" ]
  wait_for taking_gone "$OFFER1"
  [ "$(find "$CH/spool" -maxdepth 1 -name '*.tmp' | wc -l | tr -d ' ')" -eq 0 ]
  wait_for test -e "$SRV/eof.1"
  [ "$(wc -l < "$SRV/conn.1" | tr -d ' ')" -eq 2 ]
  [ "$(sed -n 1p "$SRV/conn.1" | jq -c .)" = "{\"type\":\"auth\",\"token\":\"$TOK\"}" ]
  [ "$(sent 1)" = "$NOTICE" ]
}

@test "the notice reaches the session exactly as the waker wrote it, suffix included" {
  up
  drop "$OFFER1" "$NOTICE"
  wait_for rcpt_ready "$OFFER1"
  [ "$(sent 1)" = "$NOTICE" ]
  [[ $(sent 1) == *' (crewkit wake; no reply needed, read your inbox)' ]]
}

@test "the listener's order: at every moment one of .req, .taking or .rcpt exists for the offer" {
  up
  drop "$OFFER1" "$NOTICE"
  # Checked with builtins in a tight loop (no fork, no sleep): each check takes microseconds, so a
  # gap of a few milliseconds between two steps (one jq run) is seen every time, not by chance.
  local i=0 p=$CH/spool/$OFFER1 end=$((SECONDS + 15))
  while ((SECONDS < end)); do
    i=$((i + 1))
    [[ -e $p.req || -e $p.taking || -e $p.rcpt ]] || { echo "none of the three exists, check $i" >&2; false; }
    if [[ -e $p.rcpt && ! -e $p.taking ]]; then break; fi
  done
  [ -e "$p.rcpt" ]
}

@test "while the writer waits, the request is .taking: no .req, no .rcpt yet" {
  LENV=(CK_SOCKWRITE_T=1.0)
  up --hold
  drop "$OFFER1" "$NOTICE"
  wait_for test -e "$SRV/conn.1"
  [ -e "$CH/spool/$OFFER1.taking" ]
  [ ! -e "$CH/spool/$OFFER1.req" ]
  [ ! -e "$CH/spool/$OFFER1.rcpt" ]
  wait_for rcpt_ready "$OFFER1"
  [ "$(rcpt "$OFFER1" .result)" = ok ]
  wait_for taking_gone "$OFFER1"
}

@test "requests are handled one at a time, oldest first (by age, not by name)" {
  serve
  mkdir -p "$CH/spool"
  drop zz-oldest "first text" 202301010000
  drop mm-middle "second text" 202301020000
  drop aa-newest "third text" 202301030000
  start_l
  wait_for rcpt_ready aa-newest
  wait_for rcpt_ready zz-oldest
  [ "$(sent 1)" = "first text" ]
  [ "$(sent 2)" = "second text" ]
  [ "$(sent 3)" = "third text" ]
  [ "$(rcpt mm-middle .result)" = ok ]
}

@test "files named *.req.tmp and anything in spool/late/ are never handled" {
  up
  printf '%s' "half written" > "$CH/spool/x.req.tmp"
  printf '%s' "moved aside" > "$CH/spool/late/y.req"
  drop "$OFFER1" "$NOTICE"
  wait_for rcpt_ready "$OFFER1"
  [ ! -e "$SRV/conn.2" ]
  [ -e "$CH/spool/x.req.tmp" ]
  [ -e "$CH/spool/late/y.req" ]
  [ ! -e "$CH/spool/x.rcpt" ]
  [ ! -e "$CH/spool/y.rcpt" ]
}

@test "a refused request: receipt refused, the frame recorded by type and class only, never its text" {
  up --reply '{"type":"error","code":"rate_limited","message":"PLANTED-REFUSAL-TEXT"}'
  drop "$OFFER1" "$NOTICE"
  wait_for rcpt_ready "$OFFER1"
  [ "$(rcpt "$OFFER1" .result)" = refused ]
  jq -e '.frame.type == "error"' "$CH/spool/$OFFER1.rcpt"
  none -q PLANTED-REFUSAL-TEXT "$CH/spool/$OFFER1.rcpt"
  wait_for taking_gone "$OFFER1"
}

@test "a writer that stalls is killed by the outer timeout (8 s): the receipt is an error" {
  command -v timeout > /dev/null || skip "no timeout(1) on this host"
  cat > "$SHIM/python3" << EOF
#!/bin/sh
case "\$*" in
  *crewkit-sockwrite*) exec sleep 60 ;;
esac
exec "$(command -v python3)" "\$@"
EOF
  chmod 755 "$SHIM/python3"
  LENV=(PATH="$SHIM:$PATH")
  up
  drop "$OFFER1" "$NOTICE"
  local i
  for i in $(seq 200); do rcpt_ready "$OFFER1" && break; sleep 0.1; done
  rcpt_ready "$OFFER1"
  [ "$(rcpt "$OFFER1" .result)" = error ]
  wait_for taking_gone "$OFFER1"
}

@test "after the receipt, .taking can still be there for a moment: a slow removal still ends with .taking gone" {
  cat > "$SHIM/rm" << EOF
#!/bin/sh
case "\$*" in
  *.taking*) sleep 1 ;;
esac
exec "$(command -v rm)" "\$@"
EOF
  chmod 755 "$SHIM/rm"
  LENV=(PATH="$SHIM:$PATH")
  up
  drop "$OFFER1" "$NOTICE"
  wait_for rcpt_ready "$OFFER1"
  [ "$(rcpt "$OFFER1" .result)" = ok ]
  wait_for taking_gone "$OFFER1"
}

# ---- the mode file -------------------------------------------------------------------------------

@test "a mode file reading bypassPermissions: receipt held-mode, nothing is written to the socket" {
  mkdir -p "$CH"
  printf 'bypassPermissions\n' > "$CH/mode"
  up
  drop "$OFFER1" "$NOTICE"
  wait_for rcpt_ready "$OFFER1"
  [ "$(rcpt "$OFFER1" .result)" = held-mode ]
  [ ! -s "$SRV/conn.1" ]
  [ ! -e "$CH/spool/$OFFER1.req" ]
  wait_for taking_gone "$OFFER1"
}

@test "auto, default, acceptEdits, plan, an unknown mode and a missing mode file are advisory: each still delivers" {
  up
  local m k=0 id
  for m in auto default acceptEdits plan some-unknown-mode MISSING; do
    k=$((k + 1))
    id=hq-node-179300000$k-dddd000$k
    if [ "$m" = MISSING ]; then rm -f "$CH/mode"; else printf '%s\n' "$m" > "$CH/mode"; fi
    drop "$id" "notice for mode $m"
    wait_for rcpt_ready "$id"
    [ "$(rcpt "$id" .result)" = ok ] || { echo "mode $m: not delivered" >&2; false; }
    [ "$(sent "$k")" = "notice for mode $m" ]
  done
}

@test "the hook that carries permission_mode writes it to the home found by the claude ancestor" {
  up
  hook_mode '{"hook_event_name":"UserPromptSubmit","permission_mode":"acceptEdits","session_id":"x"}'
  [ "$(tr -d '\n' < "$CH/mode")" = acceptEdits ]
  hook_mode '{"hook_event_name":"Stop","permission_mode":"plan"}'
  [ "$(tr -d '\n' < "$CH/mode")" = plan ]
}

@test "SessionStart carries no permission_mode: the mode file is left as it was" {
  up
  printf 'plan\n' > "$CH/mode"
  hook_mode '{"hook_event_name":"SessionStart","session_id":"x"}'
  [ "$(tr -d '\n' < "$CH/mode")" = plan ]
}

# ---- the bypass guard and the setting guard ------------------------------------------------------

held_by_argv() { # ARGV...: a claude started with these arguments
  fake_claude "$@"
  up
  [ "$(reg .contract)" = held-setting ]
}
ok_by_argv() {
  fake_claude "$@"
  up
  [ "$(reg .contract)" = ok ]
}

@test "a claude started with --dangerously-skip-permissions: held-setting" {
  held_by_argv --dangerously-skip-permissions
}

@test "a claude started with --allow-dangerously-skip-permissions: held-setting" {
  held_by_argv --allow-dangerously-skip-permissions
}

@test "a claude started with --permission-mode bypassPermissions: held-setting" {
  held_by_argv --permission-mode bypassPermissions
}

@test "a claude started with --permission-mode=bypassPermissions: held-setting" {
  held_by_argv --permission-mode=bypassPermissions
}

@test "other launch arguments, and a non-bypass --permission-mode, leave the contract ok" {
  ok_by_argv --resume 0b6f1c2e-6f9e-4b7a-9d55-3c1f00aa1234 --permission-mode plan
}

settings() { printf '%s\n' "$2" > "$1"; }

@test "defaultMode bypassPermissions in the user settings file: held-setting" {
  settings "$HOME/.claude/settings.json" '{"permissions":{"defaultMode":"bypassPermissions"}}'
  up
  [ "$(reg .contract)" = held-setting ]
}

@test "defaultMode bypassPermissions in the project settings file: held-setting" {
  settings "$PROJ/.claude/settings.json" '{"permissions":{"defaultMode":"bypassPermissions"}}'
  up
  [ "$(reg .contract)" = held-setting ]
}

@test "defaultMode bypassPermissions in the project-local settings file: held-setting" {
  settings "$PROJ/.claude/settings.local.json" '{"permissions":{"defaultMode":"bypassPermissions"}}'
  up
  [ "$(reg .contract)" = held-setting ]
}

@test "a defaultMode that is not bypass leaves the contract ok" {
  settings "$HOME/.claude/settings.json" '{"permissions":{"defaultMode":"acceptEdits"}}'
  up
  [ "$(reg .contract)" = ok ]
}

@test "crossSessionInbound hold in the user settings file: held-setting" {
  settings "$HOME/.claude/settings.json" '{"crossSessionInbound":"hold"}'
  up
  [ "$(reg .contract)" = held-setting ]
}

@test "crossSessionInbound refuse in the project file: held-setting" {
  settings "$PROJ/.claude/settings.json" '{"crossSessionInbound":"refuse"}'
  up
  [ "$(reg .contract)" = held-setting ]
}

@test "crossSessionInbound in the project-local file (.claude/settings.local.json): held-setting" {
  settings "$PROJ/.claude/settings.local.json" '{"crossSessionInbound":"hold"}'
  up
  [ "$(reg .contract)" = held-setting ]
}

@test "an unrecognised crossSessionInbound value is held-setting too" {
  settings "$HOME/.claude/settings.json" '{"crossSessionInbound":"sometimes"}'
  up
  [ "$(reg .contract)" = held-setting ]
}

@test "crossSessionInbound off in the managed settings file (CK_MANAGED_SETTINGS): held-setting" {
  settings "$MANAGED" '{"crossSessionInbound":"off"}'
  up
  [ "$(reg .contract)" = held-setting ]
}

@test "a managed settings file that does not exist (the default of every test) leaves the contract ok" {
  [ ! -e "$MANAGED" ]
  up
  [ "$(reg .contract)" = ok ]
}

@test "crossSessionInbound accept, or unset, leaves the contract ok" {
  settings "$HOME/.claude/settings.json" '{"crossSessionInbound":"accept"}'
  up
  [ "$(reg .contract)" = ok ]
}

@test "crossSessionInbound false (a boolean is any other value): held-setting" {
  settings "$HOME/.claude/settings.json" '{"crossSessionInbound":false}'
  up
  [ "$(reg .contract)" = held-setting ]
}

@test "(guard) crossSessionInbound null is unset: the contract stays ok" {
  settings "$HOME/.claude/settings.json" '{"crossSessionInbound":null}'
  up
  [ "$(reg .contract)" = ok ]
}

@test "(guard) a settings file whose top level is not an object is ignored" {
  settings "$HOME/.claude/settings.json" '["crossSessionInbound","hold"]'
  up
  [ "$(reg .contract)" = ok ]
}

@test "a newline inside crossSessionInbound cannot make it read as accept: held-setting" {
  settings "$HOME/.claude/settings.json" '{"crossSessionInbound":"accept\nhold"}'
  up
  [ "$(reg .contract)" = held-setting ]
}

@test "a relative CLAUDE_CONFIG_DIR (which claude resolves from its own directory) is held-setting" {
  [ ! -e "$HOME/.claude/settings.json" ]
  LENV=(CLAUDE_CONFIG_DIR=cfg)
  up
  [ "$(reg .contract)" = held-setting ]
}

@test "CLAUDE_CONFIG_DIR moves the user settings file: defaultMode bypassPermissions there is held-setting" {
  mkdir -p "$BATS_TEST_TMPDIR/cfg"
  settings "$BATS_TEST_TMPDIR/cfg/settings.json" '{"permissions":{"defaultMode":"bypassPermissions"}}'
  [ ! -e "$HOME/.claude/settings.json" ]
  LENV=(CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/cfg")
  up
  [ "$(reg .contract)" = held-setting ]
}

@test "crossSessionInbound is read once at start: a later change is not seen (T12 covers the silent hold)" {
  up
  settings "$HOME/.claude/settings.json" '{"crossSessionInbound":"hold"}'
  drop "$OFFER1" "$NOTICE"
  wait_for rcpt_ready "$OFFER1"
  [ "$(rcpt "$OFFER1" .result)" = ok ]
  [ "$(reg .contract)" = ok ]
}

# ---- the contract check --------------------------------------------------------------------------

@test "an exe that is gone from disk ((deleted)) is unpinned" {
  CEXE="$EXE (deleted)"
  fake_claude
  up
  [ "$(reg .contract)" = unpinned ]
}

@test "a stub binary with every frame shape and both env names passes the contract check" {
  up
  [ "$(reg .contract)" = ok ]
}

@test "a stub binary without the auth frame shape fails the contract check" {
  make_exe "$EXE" '{"type":"user","message":{"role":"user","content":"' CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_MESSAGING_TOKEN
  up
  [ "$(reg .contract)" = failed ]
}

@test "a stub binary without the user frame shape fails the contract check" {
  make_exe "$EXE" '{"type":"auth","token":"' CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_MESSAGING_TOKEN
  up
  [ "$(reg .contract)" = failed ]
}

@test "a stub binary without the socket env name fails the contract check" {
  make_exe "$EXE" '{"type":"auth","token":"' '{"type":"user","message":{"role":"user","content":"' CLAUDE_CODE_MESSAGING_TOKEN
  up
  [ "$(reg .contract)" = failed ]
}

@test "a stub binary without the token env name fails the contract check" {
  make_exe "$EXE" '{"type":"auth","token":"' '{"type":"user","message":{"role":"user","content":"' CLAUDE_CODE_MESSAGING_SOCKET
  up
  [ "$(reg .contract)" = failed ]
}

@test "frame shapes split across constants are not found: the contract check fails" {
  make_exe "$EXE" '{"type":"' 'auth","token":"' '{"type":"' 'user","message":{"role":"user","content":"' CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_MESSAGING_TOKEN
  up
  [ "$(reg .contract)" = failed ]
}

@test "the shapes are found in UTF-16 strings too (strings -e l)" {
  command -v iconv > /dev/null || skip "no iconv"
  command -v strings > /dev/null || skip "no strings (binutils): the contract check needs it"
  printf '%s\n' "${SHAPES[@]}" | iconv -f UTF-8 -t UTF-16LE > "$EXE"
  up
  [ "$(reg .contract)" = ok ]
}

@test "the check result is cached by the exe's sha256: a second claude on the same exe does not run it again" {
  command -v strings > /dev/null || skip "no strings (binutils): the contract check needs it"
  shim_log grep "$BATS_TEST_TMPDIR/tools.log"
  shim_log strings "$BATS_TEST_TMPDIR/tools.log"
  LENV=(PATH="$SHIM:$PATH")
  up
  local first
  first=$(grep -c -F "$EXE" "$BATS_TEST_TMPDIR/tools.log")
  [ "$first" -ge 1 ]
  chain 5000011 555555 "$EXE"
  launch "$SID2" 5000013
  wait_for test -s "$LISTEN/5000011-555555/reg.json"
  [ "$(jq -r .contract "$LISTEN/5000011-555555/reg.json")" = ok ]
  [ "$(grep -c -F "$EXE" "$BATS_TEST_TMPDIR/tools.log")" -eq "$first" ]
}

# ---- secrets -------------------------------------------------------------------------------------

@test "no token in any argv: the listener's own, nor any python3 it runs; only the writer has the messaging env; no YH_* ever" {
  cat > "$SHIM/python3" << EOF
#!/bin/sh
names=\$(env | cut -d= -f1 | grep -E '^(YH_|CLAUDE_CODE_MESSAGING)' | tr '\n' ' ')
printf 'call: %s | env: %s\n' "\$*" "\$names" >> "$BATS_TEST_TMPDIR/py.log"
exec "$(command -v python3)" "\$@"
EOF
  cat > "$SHIM/yo-human" << EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$BATS_TEST_TMPDIR/yh.log"
exit 0
EOF
  chmod 755 "$SHIM/python3" "$SHIM/yo-human"
  # every other child the listener may run logs its argv too (jq, mv, a hash tool, grep, strings)
  local t
  for t in jq mv sha256sum shasum grep strings; do
    if command -v "$t" > /dev/null; then shim_log "$t" "$BATS_TEST_TMPDIR/argv.log"; fi
  done
  LENV=(PATH="$SHIM:$PATH" YH_BUS_TOKEN=yhn_secret_value_123 YH_BUS_URL=https://bus.example.com)
  up
  drop "$OFFER1" "$NOTICE"
  wait_for rcpt_ready "$OFFER1"
  [ -s "$BATS_TEST_TMPDIR/argv.log" ]
  none -q "$TOK" "$BATS_TEST_TMPDIR/argv.log"
  none -q "$TOK" "$BATS_TEST_TMPDIR/start.out"
  grep -q 'crewkit-sockwrite' "$BATS_TEST_TMPDIR/py.log"
  none -q "$TOK" "$BATS_TEST_TMPDIR/py.log"
  none -q 'YH_' "$BATS_TEST_TMPDIR/py.log"
  grep 'crewkit-sockwrite' "$BATS_TEST_TMPDIR/py.log" | grep -q 'CLAUDE_CODE_MESSAGING_SOCKET'
  grep 'crewkit-sockwrite' "$BATS_TEST_TMPDIR/py.log" | grep -q 'CLAUDE_CODE_MESSAGING_TOKEN'
  { grep -v 'crewkit-sockwrite' "$BATS_TEST_TMPDIR/py.log" || true; } | none -q 'CLAUDE_CODE_MESSAGING'
  [ ! -s "$BATS_TEST_TMPDIR/yh.log" ]
  none -rq yhn_secret_value_123 "$HOME/.local/state"
  if [ -r "/proc/$(reg .pid)/cmdline" ]; then
    tr '\0' ' ' < "/proc/$(reg .pid)/cmdline" | none -q "$TOK"
  fi
}
