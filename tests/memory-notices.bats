#!/usr/bin/env bats
# The memory-notices hooks, run the way Claude Code runs them: each command through a shell
# with the hook's JSON on stdin.

bats_require_minimum_version 1.5.0
load memory-notices-helpers

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  export CLAUDE_PLUGIN_ROOT="$REPO/plugins/memory-notices"
  STUBS="$BATS_TEST_TMPDIR/stubs"
  mkdir -p "$STUBS"
  # Only the basics on PATH, so a real claude-memsync on this machine can't leak in.
  BASE_PATH="$STUBS:/usr/bin:/bin"
  # The wrapper keeps its state under XDG_STATE_HOME: never the real one.
  export XDG_STATE_HOME="$BATS_TEST_TMPDIR/state"
  STATE="$XDG_STATE_HOME/crewkit/memory-notices"
  HOOK="$CLAUDE_PLUGIN_ROOT/bin/changes-hook"
  # Where the stub claude-memsync leaves its pids and logs.
  export STUB_DIR="$BATS_TEST_TMPDIR/stubdir"
  # Nothing of ours goes to the system TMPDIR.
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"
  mkdir -p "$TMPDIR"
  mkdir -p "$STUB_DIR"
  # flock is not in the minimal PATH (and is not stock on macOS): link it in when the host has one.
  if command -v flock >/dev/null 2>&1; then ln -s "$(command -v flock)" "$STUBS/flock"; fi
  BG=''
  TS=$(scale_of "${CREWKIT_TEST_TIME_SCALE:-}")
}

# Never leave a stub behind, even when a test fails midway: exact pids only.
teardown() {
  local f p
  for f in "$STUB_DIR"/*.pid; do
    [ -f "$f" ] || continue
    p=$(cat "$f")
    case $p in '' | *[!0-9]*) continue ;; esac
    kill -KILL "$p" 2>/dev/null || true
  done
  if [ -n "$BG" ]; then kill -KILL "$BG" 2>/dev/null || true; fi
}

# nothing_left: the stub, its grandchild, their group and the wrapper's timer are all gone.
nothing_left() {
  local stub timer
  stub=$(cat "$STUB_DIR/stub.pid")
  timer=$(cat "$STATE/changes-hook.timer.pid")
  gone "$stub"
  gone "$(cat "$STUB_DIR/grandchild.pid")"
  gone "$timer"
  group_empty "$stub"
  group_empty "$timer"
}

# stub_hang: a claude-memsync that prints a partial line, spawns a grandchild, and then waits
# for it (15 s at most, so a failing test ends). Its own pid and the grandchild's are recorded.
stub_hang() {
  cat > "$STUBS/claude-memsync" <<'EOF'
#!/bin/sh
echo $$ > "$STUB_DIR/stub.pid"
echo start >> "$STUB_DIR/starts"
echo "partial notice"
sleep 15 &
echo $! > "$STUB_DIR/grandchild.pid"
wait $!
EOF
  chmod +x "$STUBS/claude-memsync"
}

# stub_deaf: like stub_hang, but ignoring TERM (so only KILL stops it); the grandchild inherits that.
stub_deaf() {
  cat > "$STUBS/claude-memsync" <<'EOF'
#!/bin/sh
trap '' TERM
echo $$ > "$STUB_DIR/stub.pid"
echo "partial notice"
sleep 15 &
echo $! > "$STUB_DIR/grandchild.pid"
wait $!
EOF
  chmod +x "$STUBS/claude-memsync"
}

# stub_gated: records a start, then waits for $STUB_DIR/go (15 s at most) before printing.
stub_gated() {
  cat > "$STUBS/claude-memsync" <<'EOF'
#!/bin/sh
echo start >> "$STUB_DIR/starts"
i=0
while [ ! -e "$STUB_DIR/go" ] && [ "$i" -lt 300 ]; do sleep 0.05; i=$((i + 1)); done
echo "notice from $*"
EOF
  chmod +x "$STUBS/claude-memsync"
}

# stub_leaky [deaf]: prints "notice" and exits 0, leaving a sleeping grandchild in its group.
stub_leaky() {
  local trapline=''
  if [ "${1:-}" = deaf ]; then trapline="trap '' TERM"; fi
  cat > "$STUBS/claude-memsync" <<EOF
#!/bin/sh
$trapline
echo \$\$ > "\$STUB_DIR/stub.pid"
sleep 15 &
echo \$! > "\$STUB_DIR/grandchild.pid"
echo notice
EOF
  chmod +x "$STUBS/claude-memsync"
}

# mv_barrier GLOB: a stand-in mv first on PATH. A call whose first argument matches GLOB waits
# (3 s at most) until two such calls have arrived, then does the real mv: two runs are held at
# exactly that step and released together.
mv_barrier() {
  mkdir -p "$BATS_TEST_TMPDIR/barrier"
  cat > "$STUBS/mv" <<EOF
#!/bin/sh
case "\$1" in
  $1)
    : > "$BATS_TEST_TMPDIR/barrier/arrived.\$\$"
    i=0
    while [ \$(( \$(ls "$BATS_TEST_TMPDIR/barrier" | wc -l) + 0 )) -lt 2 ] && [ "\$i" -lt 150 ]; do sleep 0.02; i=\$((i + 1)); done ;;
esac
exec /bin/mv "\$@"
EOF
  chmod +x "$STUBS/mv"
}

# find_barrier GLOB: like mv_barrier, for a stand-in find: a call whose first argument matches
# GLOB waits until two such calls have arrived, then does the real find.
find_barrier() {
  local polls_max=$(($(ms_bound 3000) / 20))
  mkdir -p "$BATS_TEST_TMPDIR/barrier"
  cat > "$STUBS/find" <<EOF
#!/bin/sh
case "\$1" in
  $1)
    : > "$BATS_TEST_TMPDIR/barrier/arrived.\$\$"
    i=0
    while [ \$(( \$(ls "$BATS_TEST_TMPDIR/barrier" | wc -l) + 0 )) -lt 2 ] && [ "\$i" -lt $polls_max ]; do sleep 0.02; i=\$((i + 1)); done ;;
esac
exec /usr/bin/find "\$@"
EOF
  chmod +x "$STUBS/find"
}

# stub_seq: instance 1 (the first to start) prints its notice last; instance 2 prints at once and
# leaves only after instance 1 has printed. Each prints "notice <its pid>" and keeps a pid file.
stub_seq() {
  cat > "$STUBS/claude-memsync" <<'EOF'
#!/bin/sh
if mkdir "$STUB_DIR/first" 2>/dev/null; then
  echo $$ > "$STUB_DIR/stub-first.pid"
  echo start >> "$STUB_DIR/starts"
  i=0
  while [ ! -e "$STUB_DIR/second.wrote" ] && [ "$i" -lt 300 ]; do sleep 0.05; i=$((i + 1)); done
  echo "notice $$"
  : > "$STUB_DIR/first.wrote"
else
  echo $$ > "$STUB_DIR/stub-second.pid"
  echo "notice $$"
  : > "$STUB_DIR/second.wrote"
  i=0
  while [ ! -e "$STUB_DIR/first.wrote" ] && [ "$i" -lt 300 ]; do sleep 0.05; i=$((i + 1)); done
fi
EOF
  chmod +x "$STUBS/claude-memsync"
}

# stub_pidgate: like stub_gated, but prints "notice <its pid>" and keeps a pid file of its own.
stub_pidgate() {
  cat > "$STUBS/claude-memsync" <<'EOF'
#!/bin/sh
echo $$ > "$STUB_DIR/stub-$$.pid"
echo start >> "$STUB_DIR/starts"
i=0
while [ ! -e "$STUB_DIR/go" ] && [ "$i" -lt 300 ]; do sleep 0.05; i=$((i + 1)); done
echo "notice $$"
EOF
  chmod +x "$STUBS/claude-memsync"
}

# stub_echo: a claude-memsync that prints "run" and returns at once.
stub_echo() {
  printf '#!/bin/sh\necho run\n' > "$STUBS/claude-memsync"
  chmod +x "$STUBS/claude-memsync"
}

# direct [VAR=value ...]: the wrapper, run without bats' `run`. `run` reads the command's output to
# EOF, so it waits for any leftover that still holds the pipe; by the time it returns the leftover
# has exited on its own and a check after it finds nothing. Sets status, output and stderr.
direct() {
  status=0
  env PATH="$BASE_PATH" "$@" "$HOOK" <<<'{}' > "$BATS_TEST_TMPDIR/direct.out" 2> "$BATS_TEST_TMPDIR/direct.err" || status=$?
  output=$(cat "$BATS_TEST_TMPDIR/direct.out")
  stderr=$(cat "$BATS_TEST_TMPDIR/direct.err")
}

# run_hook [VAR=value ...]: the wrapper, with the hook's JSON on stdin.
run_hook() { run env PATH="$BASE_PATH" "$@" "$HOOK" <<<'{"hook_event_name":"UserPromptSubmit"}'; }

# memsync_commands: every hook command that calls claude-memsync, one per line.
memsync_commands() {
  python3 -c 'import json,sys
for groups in json.load(open(sys.argv[1]))["hooks"].values():
    for g in groups:
        for h in g["hooks"]:
            if "claude-memsync" in h["command"]:
                print(h["command"])' "$CLAUDE_PLUGIN_ROOT/hooks/hooks.json"
}

@test "every claude-memsync hook is a silent no-op when claude-memsync isn't installed" {
  local cmd n=0
  while IFS= read -r cmd; do
    n=$((n + 1))
    run env PATH="$BASE_PATH" sh -c "$cmd" <<<'{"hook_event_name":"UserPromptSubmit"}'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done < <(memsync_commands)
  [ "$n" -ge 2 ]
}

@test "the hooks call claude-memsync changes --hook when it is installed" {
  printf '#!/bin/sh\necho "called $*"\n' > "$STUBS/claude-memsync"
  chmod +x "$STUBS/claude-memsync"
  local cmd
  while IFS= read -r cmd; do
    run env PATH="$BASE_PATH" sh -c "$cmd" <<<'{}'
    [ "$status" -eq 0 ]
    [ "$output" = "called changes --hook" ]
  done < <(memsync_commands)
}

@test "hooks.json: both memsync hooks go through changes-hook, still under the harness's 10 s" {
  local n=0 cmd
  while IFS= read -r cmd; do
    n=$((n + 1))
    [[ $cmd == *'"${CLAUDE_PLUGIN_ROOT}/bin/changes-hook"'* ]]
    [[ $cmd != *'claude-memsync changes'* ]]
  done < <(memsync_commands)
  [ "$n" -eq 2 ]
  python3 - "$CLAUDE_PLUGIN_ROOT/hooks/hooks.json" <<'EOF'
import json, sys
for groups in json.load(open(sys.argv[1]))["hooks"].values():
    for g in groups:
        for h in g["hooks"]:
            assert h["timeout"] == 10, h
EOF
}

@test "changes-hook: memsync absent is a silent exit 0, and leaves no state behind" {
  run_hook
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$XDG_STATE_HOME" ]
}

@test "changes-hook: a normal run passes stdout through exactly, and stdin reaches memsync" {
  cat > "$STUBS/claude-memsync" <<'EOF'
#!/bin/sh
printf 'line one\n\n  indented "quoted" $x\nno trailing newline'
cat >> "$STUB_DIR/stdin"
EOF
  chmod +x "$STUBS/claude-memsync"
  env PATH="$BASE_PATH" "$HOOK" <<<'{"hook_event_name":"UserPromptSubmit"}' > "$BATS_TEST_TMPDIR/out"
  printf 'line one\n\n  indented "quoted" $x\nno trailing newline' > "$BATS_TEST_TMPDIR/want"
  cmp "$BATS_TEST_TMPDIR/out" "$BATS_TEST_TMPDIR/want"
  [ "$(cat "$STUB_DIR/stdin")" = '{"hook_event_name":"UserPromptSubmit"}' ]
}

@test "changes-hook: runs claude-memsync changes --hook" {
  printf '#!/bin/sh\necho "called $*"\n' > "$STUBS/claude-memsync"
  chmod +x "$STUBS/claude-memsync"
  run_hook
  [ "$status" -eq 0 ]
  [ "$output" = "called changes --hook" ]
}

# A TERM that reaches the timer subshell just after it forks (the wrapper sends one the
# moment memsync has returned, and under kcov the fork is slow) runs the EXIT trap the subshell
# inherited, and cleanup then removes the wrapper's output file before the wrapper reads it: status 1.
# The race itself cannot be forced, so this holds the cause: the EXIT trap may not be set until the
# timer's PID is assigned (wpid=$!), which is after both background jobs are forked. It reads the script, not
# a trace (a trace depends on PS4, which kcov replaces, and on BASH_XTRACEFD, which bash 3.2 lacks).
@test "changes-hook: the EXIT trap is set after the timer and memsync are forked, not before" {
  forked=$(grep -n '^wpid=\$!$' "$HOOK" | head -n 1 | cut -d: -f1)
  [ -n "$forked" ]
  traps=$(grep -n '^[[:space:]]*trap .*EXIT' "$HOOK" | cut -d: -f1)
  # one such trap, and it comes after the fork of the timer
  [ "$(printf '%s\n' "$traps" | wc -l)" -eq 1 ]
  [ -n "$traps" ]
  [ "$traps" -gt "$forked" ]
  # the memsync job is forked before it too
  memsync=$(grep -n '^claude-memsync changes --hook ' "$HOOK" | head -n 1 | cut -d: -f1)
  [ -n "$memsync" ]
  [ "$traps" -gt "$memsync" ]
}

@test "changes-hook: a failing memsync exits 0, its stdout is not injected, and the failure is logged" {
  printf '#!/bin/sh\necho "error text on stdout"\necho "and stderr" >&2\nexit 3\n' > "$STUBS/claude-memsync"
  chmod +x "$STUBS/claude-memsync"
  run_hook
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  grep -q 'exited with status 3' "$STATE/changes-hook.log"
}

@test "changes-hook: a normal run is fast, and leaves neither a timer nor anything else behind" {
  stub_leaky
  local t0 t1
  t0=$(now_ms)
  direct CREWKIT_CHANGES_HOOK_TIMEOUT_MS=5000
  t1=$(now_ms)
  [ "$status" -eq 0 ]
  [ "$output" = "notice" ]
  [ $((t1 - t0)) -lt $(ms_bound 500) ]
  nothing_left
}

@test "changes-hook: a grandchild that outlives a normal exit is stopped with the rest of the group" {
  stub_leaky
  direct
  [ "$output" = "notice" ]
  gone "$(cat "$STUB_DIR/grandchild.pid")"
}

@test "changes-hook: a grandchild that ignores TERM is killed too after a normal exit" {
  stub_leaky deaf
  direct
  [ "$output" = "notice" ]
  gone "$(cat "$STUB_DIR/grandchild.pid")"
}

# ms_case VALUE EXPECTED_MS: a hanging stub with that timeout value is stopped, and at EXPECTED_MS.
ms_case() {
  rm -rf "$STATE"
  stub_hang
  local t0 t1
  t0=$(now_ms)
  run env PATH="$BASE_PATH" CREWKIT_CHANGES_HOOK_TIMEOUT_MS="$1" "$HOOK" <<<'{}'
  t1=$(now_ms)
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ $((t1 - t0)) -ge $(($2 - 50)) ]
  [ $((t1 - t0)) -lt $(ms_bound $(($2 + 1000))) ]
  grep -q "timed out after $2 ms" "$STATE/changes-hook.log"
}

@test "changes-hook: the timeout is read as decimal, clamped to 100..5000, and always fires" {
  ms_case 0800 800
  ms_case 09 100
  ms_case 00 100
  ms_case abc 2000
  ms_case 99999 5000
}

@test "changes-hook: state dir is 0700, the lock 0600, and nothing is logged on a clean run" {
  stub_echo
  run_hook
  [ "$status" -eq 0 ]
  [[ $(ls -ld "$STATE") == drwx------* ]]
  if [ -f "$STATE/changes-hook.lock" ]; then
    [[ $(ls -l "$STATE/changes-hook.lock") == -rw-------* ]]
  fi
  [ ! -s "$STATE/changes-hook.log" ]
}

@test "changes-hook: a child that never returns is stopped at the timeout, silently, and nothing is left behind" {
  stub_hang
  local t0 t1
  t0=$(now_ms)
  direct CREWKIT_CHANGES_HOOK_TIMEOUT_MS=500
  t1=$(now_ms)
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -z "$stderr" ]
  [ $((t1 - t0)) -ge 400 ]
  [ $((t1 - t0)) -lt $(ms_bound 1500) ]
  nothing_left
}

@test "changes-hook: a child that ignores TERM is killed 200 ms later, and nothing is left behind" {
  stub_deaf
  local t0 t1
  t0=$(now_ms)
  direct CREWKIT_CHANGES_HOOK_TIMEOUT_MS=300
  t1=$(now_ms)
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ $((t1 - t0)) -ge 450 ]
  [ $((t1 - t0)) -lt $(ms_bound 1500) ]
  nothing_left
}

@test "changes-hook: the timeout defaults to 2000 ms, and a bad value falls back to it" {
  stub_hang
  local t0 t1
  t0=$(now_ms)
  run env PATH="$BASE_PATH" CREWKIT_CHANGES_HOOK_TIMEOUT_MS=soon "$HOOK" <<<'{}'
  t1=$(now_ms)
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ $((t1 - t0)) -ge 1900 ]
  [ $((t1 - t0)) -lt $(ms_bound 3000) ]
}

# overlap [VAR=value ...]: a second run while the first still holds the lock does nothing, at once.
overlap() {
  stub_gated
  env PATH="$BASE_PATH" CREWKIT_CHANGES_HOOK_TIMEOUT_MS=10000 "$@" "$HOOK" <<<'{}' > "$BATS_TEST_TMPDIR/first" &
  BG=$!
  local i
  for i in $(seq 1 100); do [ -s "$STUB_DIR/starts" ] && break; sleep 0.05; done
  [ -s "$STUB_DIR/starts" ]
  local t0 t1
  t0=$(now_ms)
  run env PATH="$BASE_PATH" CREWKIT_CHANGES_HOOK_TIMEOUT_MS=10000 "$@" "$HOOK" <<<'{}'
  t1=$(now_ms)
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ $((t1 - t0)) -lt $(ms_bound 500) ]
  touch "$STUB_DIR/go"
  wait "$BG"
  BG=''
  [ "$(cat "$BATS_TEST_TMPDIR/first")" = "notice from changes --hook" ]
  [ "$(wc -l < "$STUB_DIR/starts" | tr -d ' ')" = 1 ]
}

@test "changes-hook: an overlapping run exits 0 at once and starts no second child (flock)" {
  command -v flock >/dev/null 2>&1 || skip "no flock on this host"
  overlap
}

@test "changes-hook: an overlapping run exits 0 at once and starts no second child (mkdir lock)" {
  overlap CREWKIT_CHANGES_HOOK_NO_FLOCK=1
}

@test "changes-hook: the lock is free again after a run (mkdir lock)" {
  stub_echo
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$output" = run ]
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$output" = run ]
}

@test "changes-hook: the lock is free again after a run (flock)" {
  command -v flock >/dev/null 2>&1 || skip "no flock on this host"
  stub_echo
  run_hook
  [ "$output" = run ]
  run_hook
  [ "$output" = run ]
}

@test "changes-hook: a mkdir lock left by a dead process is taken over" {
  stub_echo
  mkdir -p "$STATE/changes-hook.lock.d"
  sleep 0 &
  local dead=$!
  wait "$dead"
  echo "$dead" > "$STATE/changes-hook.lock.d/pid"
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$status" -eq 0 ]
  [ "$output" = run ]
}

@test "changes-hook: a mkdir lock held by a live process for too long is taken over" {
  stub_echo
  mkdir -p "$STATE/changes-hook.lock.d"
  sleep 20 &
  BG=$!
  disown "$BG"
  echo "$BG 1" > "$STATE/changes-hook.lock.d/pid"
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$output" = run ]
}

@test "changes-hook: a run removes only a mkdir lock it still owns" {
  stub_gated
  sleep 20 &
  BG=$!
  disown "$BG"
  env PATH="$BASE_PATH" CREWKIT_CHANGES_HOOK_NO_FLOCK=1 "$HOOK" <<<'{}' > "$BATS_TEST_TMPDIR/first" &
  local run1=$!
  local i
  for i in $(seq 1 100); do [ -s "$STUB_DIR/starts" ] && break; sleep 0.05; done
  # Someone else has taken the lock over (as a stale-lock break would).
  echo "$BG 4000000000" > "$STATE/changes-hook.lock.d/pid"
  touch "$STUB_DIR/go"
  wait "$run1"
  [ "$(cut -d' ' -f1 "$STATE/changes-hook.lock.d/pid")" = "$BG" ]
}

@test "changes-hook: a mkdir lock held by a live process is respected" {
  stub_echo
  mkdir -p "$STATE/changes-hook.lock.d"
  sleep 20 &
  BG=$!
  disown "$BG"
  echo "$BG" > "$STATE/changes-hook.lock.d/pid"
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "changes-hook: a timeout logs one line, and at most one per minute" {
  stub_hang
  local i
  for i in 1 2 3; do
    run env PATH="$BASE_PATH" CREWKIT_CHANGES_HOOK_TIMEOUT_MS=200 "$HOOK" <<<'{}'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
  [ "$(wc -l < "$STATE/changes-hook.log" | tr -d ' ')" = 1 ]
  grep -q 'timed out after 200 ms' "$STATE/changes-hook.log"
  # A minute later (the stamp says so), the next timeout is logged too.
  echo 0 > "$STATE/changes-hook.log.stamp"
  run env PATH="$BASE_PATH" CREWKIT_CHANGES_HOOK_TIMEOUT_MS=200 "$HOOK" <<<'{}'
  [ "$(wc -l < "$STATE/changes-hook.log" | tr -d ' ')" = 2 ]
}

@test "changes-hook: memsync's detached helper does not hold the caller's output pipe open" {
  cat > "$STUBS/claude-memsync" <<'EOF'
#!/bin/sh
# A helper that outlives the hook (its own process group, its own stdio) but inherits any other fd.
python3 -S -c 'import os, sys, time; os.setpgrp(); open(sys.argv[1], "w").close(); time.sleep(4)' "$STUB_DIR/helper.up" </dev/null >/dev/null 2>&1 &
echo $! > "$STUB_DIR/helper.pid"
i=0
while [ ! -e "$STUB_DIR/helper.up" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
echo notice
EOF
  chmod +x "$STUBS/claude-memsync"
  local t0 t1 got
  t0=$(now_ms)
  got=$(env PATH="$BASE_PATH" "$HOOK" <<<'{}' 2>&1)
  t1=$(now_ms)
  [ "$got" = notice ]
  [ $((t1 - t0)) -lt $(ms_bound 500) ]
}

@test "changes-hook: two runs renaming a lock into place at once leave exactly one holder" {
  stub_pidgate
  mv_barrier '*changes-hook.lock.d.new.*'
  env PATH="$BASE_PATH" CREWKIT_CHANGES_HOOK_NO_FLOCK=1 CREWKIT_CHANGES_HOOK_TIMEOUT_MS=5000 "$HOOK" <<<'{}' > "$BATS_TEST_TMPDIR/a" &
  local a=$!
  env PATH="$BASE_PATH" CREWKIT_CHANGES_HOOK_NO_FLOCK=1 CREWKIT_CHANGES_HOOK_TIMEOUT_MS=5000 "$HOOK" <<<'{}' > "$BATS_TEST_TMPDIR/b" &
  local b=$!
  sleep 1
  touch "$STUB_DIR/go"
  wait "$a" "$b"
  # Both really were at the rename together.
  [ "$(ls "$BATS_TEST_TMPDIR/barrier" | wc -l | tr -d ' ')" = 2 ]
  [ "$(wc -l < "$STUB_DIR/starts" | tr -d ' ')" = 1 ]
  [ "$(cat "$BATS_TEST_TMPDIR/a" "$BATS_TEST_TMPDIR/b" | grep -c '^notice ')" = 1 ]
  [ -z "$(ls "$STATE" | grep 'lock\.d')" ]
}

# This test holds both runs at the age check just before the break mutex (both reach it on the old
# hook too), so it is a coverage test of the fixed hook, not a reproduction of the old bug. Only
# the deterministic test "a slow second breaker cannot take a
# fresh lock ..." reproduces the old bug (RED on the old hook). The test of a breaker that gets the
# mutex after the winner released it, and the same-pid re-read test, are coverage tests: they pass
# on the fixed hook and guard the holder re-read through mutants.
@test "changes-hook: two runs breaking the same stale mkdir lock leave exactly one holder" {
  stub_pidgate
  mkdir -p "$STATE/changes-hook.lock.d"
  # No holder line and a minute old: stale by the age test, where the barrier holds both runs.
  touch -t 202001010000 "$STATE/changes-hook.lock.d"
  find_barrier '*changes-hook.lock.d'
  env PATH="$BASE_PATH" CREWKIT_CHANGES_HOOK_NO_FLOCK=1 CREWKIT_CHANGES_HOOK_TIMEOUT_MS=5000 "$HOOK" <<<'{}' > "$BATS_TEST_TMPDIR/a" &
  local a=$!
  env PATH="$BASE_PATH" CREWKIT_CHANGES_HOOK_NO_FLOCK=1 CREWKIT_CHANGES_HOOK_TIMEOUT_MS=5000 "$HOOK" <<<'{}' > "$BATS_TEST_TMPDIR/b" &
  local b=$!
  sleep 1
  touch "$STUB_DIR/go"
  wait "$a" "$b"
  [ "$(ls "$BATS_TEST_TMPDIR/barrier" | wc -l | tr -d ' ')" = 2 ]
  [ "$(wc -l < "$STUB_DIR/starts" | tr -d ' ')" = 1 ]
  [ "$(cat "$BATS_TEST_TMPDIR/a" "$BATS_TEST_TMPDIR/b" | grep -c '^notice ')" = 1 ]
  [ -z "$(ls "$STATE" | grep 'lock\.d')" ]
}

# mv_race: a stand-in mv that plays a slow second breaker of one stale mkdir lock. Both runs
# (RUN=a, RUN=b, in $MVR_DIR; the test writes done.<run> when a run has exited) are held at the
# break rename until the other run has arrived there too or has exited; the first through is the
# winner. The winner's rename into place returns only after the loser has moved the winner's fresh
# lock away, and the loser's put-back waits until the winner has exited. Every wait is a handshake
# on a file; none ends on a clock. On the fixed hook only one run reaches the break rename (the
# other is stopped by the break mutex and exits), so the first wait ends on done.<other>. MVR_N x
# 20 ms is only a hang guard: a wait that reaches it makes $MVR_DIR/expired, and the test fails.
# The test holds the winner's lock (memsync waits for go) until the run that backed off has
# finished, so a run that starts late finds a live lock and not a released one.
mv_race() {
  export MVR_DIR="$BATS_TEST_TMPDIR/mvrace" MVR_N=$(($(ms_bound 10000) / 20))
  mkdir -p "$MVR_DIR"
  cat > "$STUBS/mv" <<'EOF'
#!/bin/sh
d=$MVR_DIR
other=a
if [ "$RUN" = a ]; then other=b; fi
# hold COND...: polls COND until it is true. The bound is only a hang guard: at it, the file
# "expired" is made (the test fails on it) and the wait ends.
hold() {
  i=0
  until "$@"; do
    if [ "$i" -ge "$MVR_N" ]; then : > "$d/expired"; return; fi
    sleep 0.02; i=$((i + 1))
  done
}
both_arrived() { [ "$(ls "$d" | grep -c '^arrived\.')" -ge 2 ]; }
other_here_or_gone() { both_arrived || [ -e "$d/done.$other" ]; }
case "$1" in
  *changes-hook.lock.d)
    : > "$d/arrived.$RUN"
    # Held until the other run has reached this rename too (a hook with no break mutex) or has
    # exited (a hook whose break mutex stopped it): never on a clock.
    hold other_here_or_gone
    if /bin/mkdir "$d/winner" 2>/dev/null; then
      : > "$d/winner.$RUN"
    else
      hold test -e "$d/locked"
      /bin/mv "$@"; rc=$?
      : > "$d/moved"
      exit "$rc"
    fi ;;
  *changes-hook.lock.d.new.*)
    /bin/mv "$@"; rc=$?
    : > "$d/locked"
    if both_arrived; then hold test -e "$d/moved"; fi
    exit "$rc" ;;
  *changes-hook.lock.d.stale.*)
    hold test -e "$d/done.$other" ;;
esac
exec /bin/mv "$@"
EOF
  chmod +x "$STUBS/mv"
}

# slow_breaker_case DELAY_B: the slow-second-breaker scenario, with run B launched DELAY_B seconds
# after run A (0 = together). Memsync is held (no go) until one run has started it and the other
# has finished, so A's lock is still live when B decides, however late B is scheduled.
slow_breaker_case() {
  local delay_b=$1
  stub_pidgate
  mkdir -p "$STATE/changes-hook.lock.d"
  sleep 0 &
  local dead=$!
  wait "$dead"
  echo "$dead 1" > "$STATE/changes-hook.lock.d/pid"
  mv_race
  local r pids=() i
  for r in a b; do
    (
      if [ "$r" = b ] && [ "$delay_b" != 0 ]; then sleep "$delay_b"; fi
      env PATH="$BASE_PATH" RUN=$r CREWKIT_CHANGES_HOOK_NO_FLOCK=1 CREWKIT_CHANGES_HOOK_TIMEOUT_MS=5000 "$HOOK" <<<'{}' > "$BATS_TEST_TMPDIR/$r"
      : > "$MVR_DIR/done.$r"
    ) &
    pids+=($!)
  done
  # Hold the lock until the run that backed off has finished: wait for one run to be inside memsync
  # (a start line) and the other to be done, and only then let memsync return. If go were already
  # there, the holder could finish and release before a slow second run looked, and that run would
  # take the lock fairly and start memsync again. On a regressed hook where both runs start memsync
  # the wait times out, go is touched, and the start count below fails. The 4 s bound (scaled) is
  # under the 5 s memsync timeout at scale 1; at a larger scale the backed-off run finishes early
  # (its done file appears while the holder is still at the barrier), so the hold stays short.
  for ((i = 0; i < $(ms_bound 4000) / 50; i++)); do
    if [ -s "$STUB_DIR/starts" ] && { [ -e "$MVR_DIR/done.a" ] || [ -e "$MVR_DIR/done.b" ]; }; then break; fi
    sleep 0.05
  done
  touch "$STUB_DIR/go"
  wait "${pids[@]}"
  # A wait that hit its hang guard is a broken handshake, not a pass or a race lost.
  [ ! -e "$MVR_DIR/expired" ]
  [ "$(cat "$STUB_DIR/starts" 2>/dev/null | wc -l | tr -d ' ')" = 1 ]
  [ "$(cat "$BATS_TEST_TMPDIR/a" "$BATS_TEST_TMPDIR/b" | grep -c '^notice ')" = 1 ]
  [ -z "$(ls "$STATE" | grep 'lock\.d')" ]
}

@test "changes-hook: a slow second breaker cannot take a fresh lock from the run that broke the stale one" {
  slow_breaker_case 0
}

# B starts 2 s after A; the lock is held until B, the run that backs off, has finished, so
# it must still be A's when B decides.
@test "changes-hook: a second run that starts after the first has had time to finish finds the lock still the first run's" {
  slow_breaker_case 2
}

# A slow runner: run b starts after a is long past the point where they would overlap.
@test "changes-hook: a slow second breaker on a slow runner cannot take a fresh lock from the run that broke the stale one" {
  slow_breaker_case $((3 * TS))
}

@test "changes-hook: a live lock moved by mistake is put back without nesting into a new one" {
  stub_echo
  mkdir -p "$STATE/changes-hook.lock.d"
  sleep 0 &
  local dead=$!
  wait "$dead"
  echo "$dead 1" > "$STATE/changes-hook.lock.d/pid"
  sleep 20 &
  BG=$!
  disown "$BG"
  # The stand-in mv plays the other runs: when the break is about to move the stale lock it swaps
  # in a live one (so the wrong lock is moved), and when the move-back is about to run it makes a
  # new lock (as a third run would).
  cat > "$STUBS/mv" <<EOF
#!/bin/sh
case "\$1" in
  *changes-hook.lock.d)
    /bin/rm -rf "\$1"; /bin/mkdir "\$1"; echo "$BG 4000000000" > "\$1/pid" ;;
  *changes-hook.lock.d.stale.*)
    /bin/mkdir "\$2"; echo "$BG 4000000000" > "\$2/pid" ;;
esac
exec /bin/mv "\$@"
EOF
  chmod +x "$STUBS/mv"
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -z "$(ls "$STATE/changes-hook.lock.d" | grep stale)" ]
  [ -z "$(ls "$STATE" | grep 'lock\.d\.')" ]
  [ ! -e "$STATE/changes-hook.lock.d.break" ]
}

# stale_lock: a mkdir lock whose holder is a process that has exited.
stale_lock() {
  mkdir -p "$STATE/changes-hook.lock.d"
  sleep 0 &
  local dead=$!
  wait "$dead"
  echo "$dead 1" > "$STATE/changes-hook.lock.d/pid"
}

@test "changes-hook: the break mutex is gone after a break that takes the lock" {
  stub_echo
  stale_lock
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$status" -eq 0 ]
  [ "$output" = run ]
  [ -z "$(ls "$STATE" | grep 'lock\.d')" ]
}

# excl_hook BEFORE [AFTER]: HOOK becomes a copy of the hook whose ck_excl (the real one, from
# lib/lock.sh) runs BEFORE ahead of the create and AFTER once the create has succeeded. The create
# is a shell redirect, so no stand-in command can reach it. BEFORE and AFTER are expanded when the
# hook runs, with $1 the mutex. A call leaves $BATS_TEST_TMPDIR/excl.called: a test that asserts it
# shows the hook got as far as the mutex, and did not stop at its source line.
excl_hook() {
  local d=$BATS_TEST_TMPDIR/plug
  mkdir -p "$d/bin" "$d/lib"
  cp "$HOOK" "$d/bin/changes-hook"
  {
    sed 's/^ck_excl()/ck_excl_real()/' "$REPO/lib/lock.sh"
    printf '%s\n' 'ck_excl() {' ": > \"$BATS_TEST_TMPDIR/excl.called\"" "${1:-}" 'ck_excl_real "$1" || return 1' "${2:-}" 'return 0' '}'
  } > "$d/lib/lock.sh"
  HOOK=$d/bin/changes-hook
}

@test "changes-hook: the break mutex is gone after a break that finds the lock changed under it" {
  stub_echo
  stale_lock
  sleep 20 &
  BG=$!
  disown "$BG"
  # Another run, played inside ck_excl: right after the mutex is made, a live holder takes the lock.
  excl_hook '' "echo \"$BG $(date +%s)\" > \"$STATE/changes-hook.lock.d/pid\""
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$STUB_DIR/starts" ]
  [ ! -e "$STATE/changes-hook.lock.d.break" ]
  [ "$(cut -d' ' -f1 "$STATE/changes-hook.lock.d/pid")" = "$BG" ]
}

@test "changes-hook: the break mutex is gone after a break whose rename fails" {
  stub_echo
  stale_lock
  printf '#!/bin/sh\nexit 1\n' > "$STUBS/mv"
  chmod +x "$STUBS/mv"
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$STATE/changes-hook.lock.d.break" ]
  [ -d "$STATE/changes-hook.lock.d" ]
}

@test "changes-hook: the break mutex is gone after a break that cannot take the lock" {
  stub_echo
  stale_lock
  # A stand-in mkdir that refuses to make the lock's staging directory (the break itself works).
  cat > "$STUBS/mkdir" <<'EOF'
#!/bin/sh
case "$1" in
  *changes-hook.lock.d.new.*) exit 1 ;;
esac
exec /bin/mkdir "$@"
EOF
  chmod +x "$STUBS/mkdir"
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$STUB_DIR/starts" ]
  [ ! -e "$STATE/changes-hook.lock.d.break" ]
}

@test "changes-hook: a break mutex older than a minute is cleared, that run exits 0, and the next one breaks the lock" {
  stub_pidgate
  touch "$STUB_DIR/go"
  stale_lock
  mkdir "$STATE/changes-hook.lock.d.break"
  touch -t 200001010000 "$STATE/changes-hook.lock.d.break"
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$STUB_DIR/starts" ]
  [ ! -e "$STATE/changes-hook.lock.d.break" ]
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$status" -eq 0 ]
  [[ $output == "notice "* ]]
  [ "$(wc -l < "$STUB_DIR/starts" | tr -d ' ')" = 1 ]
  [ -z "$(ls "$STATE" | grep 'lock\.d')" ]
}

# A second breaker that gets the break mutex only after the first has released it, with the same
# stale judgment: the holder re-read under the mutex is then the only thing that stops it from
# renaming the first run's live lock. The wrapped ck_excl holds run b at the mutex until run a has
# taken the lock and released the mutex; the stand-in mv records which run renames the lock.
# Every wait is a handshake on a file; none ends on a clock. MVR_N x 20 ms is only a hang guard: a
# wait that reaches it makes $MVR_DIR/expired, and the test fails.
@test "changes-hook: a breaker that gets the mutex after the winner released it backs off without renaming the live lock" {
  stub_pidgate
  stale_lock
  export MVR_DIR="$BATS_TEST_TMPDIR/lateb" MVR_N=$(($(ms_bound 10000) / 20))
  mkdir -p "$MVR_DIR"
  # hold COND...: polls COND until it is true. The bound is only a hang guard: at it, the file
  # "expired" is made (the test fails on it) and the wait ends.
  excl_hook 'd=$MVR_DIR
hold() {
  local i=0
  until "$@"; do
    if [ "$i" -ge "$MVR_N" ]; then : > "$d/expired"; return; fi
    sleep 0.02; i=$((i + 1))
  done
}
both_arrived() { [ "$(ls "$d" | grep -c "^arrived\.")" -ge 2 ]; }
b_may_go() { [ -e "$d/locked" ] && [ ! -e "$1" ]; }
: > "$d/arrived.$RUN"
hold both_arrived
if [ "$RUN" = b ]; then
  hold b_may_go "$1"
fi'
  cat > "$STUBS/mv" <<'EOF'
#!/bin/sh
d=$MVR_DIR
case "$1" in
  *changes-hook.lock.d) : > "$d/mvcall.$RUN" ;;
  *changes-hook.lock.d.new.*)
    /bin/mv "$@"; rc=$?
    : > "$d/locked"
    exit "$rc" ;;
esac
exec /bin/mv "$@"
EOF
  chmod +x "$STUBS/mv"
  env PATH="$BASE_PATH" RUN=a CREWKIT_CHANGES_HOOK_NO_FLOCK=1 CREWKIT_CHANGES_HOOK_TIMEOUT_MS=5000 "$HOOK" <<<'{}' > "$BATS_TEST_TMPDIR/a" &
  local a=$!
  (
    # A slow runner: run b starts after run a would have given up waiting for it on a clock.
    sleep $((6 * TS))
    env PATH="$BASE_PATH" RUN=b CREWKIT_CHANGES_HOOK_NO_FLOCK=1 CREWKIT_CHANGES_HOOK_TIMEOUT_MS=5000 "$HOOK" <<<'{}' > "$BATS_TEST_TMPDIR/b"
  ) &
  local b=$!
  wait "$b"
  touch "$STUB_DIR/go"
  wait "$a"
  # A wait that hit its hang guard is a broken handshake, not a pass or a race lost.
  [ ! -e "$MVR_DIR/expired" ]
  # Both judged the lock stale and reached the mutex, and only run a renamed the lock.
  [ "$(ls "$MVR_DIR" | grep -c '^arrived\.')" = 2 ]
  [ -e "$MVR_DIR/mvcall.a" ]
  [ ! -e "$MVR_DIR/mvcall.b" ]
  [ "$(wc -l < "$STUB_DIR/starts" | tr -d ' ')" = 1 ]
  [ "$(cat "$BATS_TEST_TMPDIR/a" "$BATS_TEST_TMPDIR/b" | grep -c '^notice ')" = 1 ]
  [ -z "$(ls "$STATE" | grep 'lock\.d')" ]
}

@test "changes-hook: a breaker backs off when the lock it judged stale was remade by the same pid at another time" {
  stub_echo
  mkdir -p "$STATE/changes-hook.lock.d"
  sleep 20 &
  BG=$!
  disown "$BG"
  # A live holder older than 10 s is stale. Under the mutex the same pid has a newer start time
  # (as a lock made again by a reused pid would): the lock is not the one that was judged.
  echo "$BG 1" > "$STATE/changes-hook.lock.d/pid"
  excl_hook "echo \"$BG $(date +%s)\" > \"$STATE/changes-hook.lock.d/pid\""
  cat > "$STUBS/mv" <<'EOF'
#!/bin/sh
case "$1" in
  *changes-hook.lock.d) : > "$STUB_DIR/lock-renamed" ;;
esac
exec /bin/mv "$@"
EOF
  chmod +x "$STUBS/mv"
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -e "$BATS_TEST_TMPDIR/excl.called" ]
  [ ! -e "$STUB_DIR/lock-renamed" ]
  [ "$(cut -d' ' -f1 "$STATE/changes-hook.lock.d/pid")" = "$BG" ]
  [ -z "$(ls "$STATE" | grep 'lock\.d\.')" ]
}

@test "changes-hook: a fresh break mutex makes a breaker exit 0 at once, without starting memsync" {
  stub_pidgate
  touch "$STUB_DIR/go"
  stale_lock
  mkdir "$STATE/changes-hook.lock.d.break"
  local t0 t1
  t0=$(now_ms)
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  t1=$(now_ms)
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$STUB_DIR/starts" ]
  [ -d "$STATE/changes-hook.lock.d.break" ]
  [ -d "$STATE/changes-hook.lock.d" ]
  [ $((t1 - t0)) -lt $(ms_bound 500) ]
}

@test "changes-hook: a run keeps its output in files of its own, and removes them" {
  stub_pidgate
  env PATH="$BASE_PATH" CREWKIT_CHANGES_HOOK_TIMEOUT_MS=5000 "$HOOK" <<<'{}' > "$BATS_TEST_TMPDIR/a" &
  BG=$!
  local i
  for i in $(seq 1 100); do [ -s "$STUB_DIR/starts" ] && break; sleep 0.05; done
  ls "$STATE" | grep -q "changes-hook\.[0-9]*\.out"
  touch "$STUB_DIR/go"
  wait "$BG"
  BG=''
  [ -z "$(ls "$STATE" | grep -E 'changes-hook\.[0-9]+\.(out|err|timedout)')" ]
}

@test "changes-hook: after a wrapper is killed with -9, the next run's notice is its own" {
  stub_seq
  env PATH="$BASE_PATH" CREWKIT_CHANGES_HOOK_NO_FLOCK=1 CREWKIT_CHANGES_HOOK_TIMEOUT_MS=5000 "$HOOK" <<<'{}' > "$BATS_TEST_TMPDIR/a" &
  BG=$!
  local i
  for i in $(seq 1 100); do [ -s "$STUB_DIR/starts" ] && break; sleep 0.05; done
  kill -KILL "$BG"
  wait "$BG" 2>/dev/null || true
  BG=''
  direct CREWKIT_CHANGES_HOOK_NO_FLOCK=1 CREWKIT_CHANGES_HOOK_TIMEOUT_MS=5000
  # The orphaned first stub printed after the second one did, and into other files.
  [ -e "$STUB_DIR/first.wrote" ]
  [ "$output" = "notice $(cat "$STUB_DIR/stub-second.pid")" ]
}

@test "changes-hook: a killed wrapper's timer does not hold the caller's stderr pipe" {
  stub_pidgate
  python3 - "$HOOK" "$BASE_PATH" "$STUB_DIR" "$XDG_STATE_HOME" <<'EOF'
import os, subprocess, sys, time
hook, path, stub_dir, state = sys.argv[1:]
env = dict(os.environ, PATH=path, XDG_STATE_HOME=state, CREWKIT_CHANGES_HOOK_NO_FLOCK="1",
           CREWKIT_CHANGES_HOOK_TIMEOUT_MS="5000")
p = subprocess.Popen([hook], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env)
p.stdin.write(b"{}"); p.stdin.close()
for _ in range(100):
    if os.path.exists(os.path.join(stub_dir, "starts")):
        break
    time.sleep(0.05)
p.kill()
t = time.monotonic()
p.stderr.read()  # EOF once nothing the wrapper started still holds the pipe
took = time.monotonic() - t
open(os.path.join(stub_dir, "go"), "w").close()
sys.exit(0 if took < 1.0 else 1)
EOF
}

@test "changes-hook: a killed wrapper's files are removed by its timer, within the timeout plus a second" {
  stub_pidgate
  env PATH="$BASE_PATH" CREWKIT_CHANGES_HOOK_NO_FLOCK=1 CREWKIT_CHANGES_HOOK_TIMEOUT_MS=1000 "$HOOK" <<<'{}' > "$BATS_TEST_TMPDIR/a" &
  BG=$!
  local i
  for i in $(seq 1 100); do [ -s "$STUB_DIR/starts" ] && break; sleep 0.05; done
  ls "$STATE" | grep -qE 'changes-hook\.[0-9]+\.out'
  kill -KILL "$BG"
  wait "$BG" 2>/dev/null || true
  BG=''
  for i in $(seq 1 60); do
    [ -z "$(ls "$STATE" | grep -E 'changes-hook\.[0-9]+\.(out|err|timedout)')" ] && break
    sleep 0.05
  done
  [ -z "$(ls "$STATE" | grep -E 'changes-hook\.[0-9]+\.(out|err|timedout)')" ]
  gone "$(cat "$STUB_DIR/stub-"*.pid)"
}

@test "changes-hook: the lock is free the moment a timed-out run returns (flock)" {
  command -v flock >/dev/null 2>&1 || skip "no flock on this host"
  stub_hang
  local i
  for i in $(seq 1 15); do
    direct CREWKIT_CHANGES_HOOK_TIMEOUT_MS=200
    flock -n "$STATE/changes-hook.lock" true
  done
}

@test "changes-hook: a kill grace sleep left behind by a wrapper killed with -9 does not hold the lock (flock)" {
  command -v flock >/dev/null 2>&1 || skip "no flock on this host"
  local real_sleep barrier i stubpid rc=0
  real_sleep=$(command -v sleep)
  barrier="$BATS_TEST_TMPDIR/barrier"
  mkdir -p "$barrier"
  # A sleep that, for the 0.2 s grace sleep only, records its pid and waits (5 s at most) for a release file.
  cat > "$STUBS/sleep" <<STUBEOF
#!/bin/sh
if [ "\$1" = 0.2 ] && [ -n "\${SLEEP_BARRIER_DIR:-}" ]; then
  echo \$\$ > "\$SLEEP_BARRIER_DIR/marker"
  cp "\$SLEEP_BARRIER_DIR/marker" "\$STUB_DIR/gracesleep.pid"
  i=0
  while [ ! -e "\$SLEEP_BARRIER_DIR/release" ] && [ "\$i" -lt 250 ]; do $real_sleep 0.02; i=\$((i + 1)); done
  exit 0
fi
exec $real_sleep "\$@"
STUBEOF
  chmod +x "$STUBS/sleep"
  stub_deaf
  env PATH="$BASE_PATH" SLEEP_BARRIER_DIR="$barrier" CREWKIT_CHANGES_HOOK_TIMEOUT_MS=5000 "$HOOK" <<<'{}' > "$BATS_TEST_TMPDIR/a" &
  BG=$!
  for i in $(seq 1 100); do [ -s "$STUB_DIR/grandchild.pid" ] && break; sleep 0.05; done
  [ -s "$STUB_DIR/grandchild.pid" ]
  stubpid=$(cat "$STUB_DIR/stub.pid")
  # TERM: the wrapper's on_signal runs stop_group on the child, whose grace sleep blocks on the barrier.
  kill -TERM "$BG"
  for i in $(seq 1 100); do [ -s "$barrier/marker" ] && break; sleep 0.05; done
  [ -s "$barrier/marker" ]
  kill -KILL "$BG"
  wait "$BG" 2>/dev/null || true
  BG=''
  # The grace sleep is still blocked: it must not hold the lock.
  flock -n "$STATE/changes-hook.lock" true || rc=$?
  : > "$barrier/release"
  kill -KILL -- "-$stubpid" 2>/dev/null || true
  kill -KILL "$(cat "$barrier/marker")" 2>/dev/null || true
  [ "$rc" -eq 0 ]
}

# ---- the time scale ----

@test "time scale: scale 1 gives 15 polls and a 500 ms bound, scale 10 gives 150 and 5000" {
  TS=1
  [ "$(polls)" -eq 15 ]
  [ "$(ms_bound 500)" -eq 500 ]
  TS=10
  [ "$(polls)" -eq 150 ]
  [ "$(ms_bound 500)" -eq 5000 ]
}

@test "time scale: a bad value gives 1, and one warning line on stderr" {
  local v
  for v in abc 0 51 -3 1.5 01 '1 0'; do
    [ "$(scale_of "$v")" -eq 1 ]
    run --separate-stderr scale_warn "$v"
    [ -z "$output" ]
    [[ $stderr == *"CREWKIT_TEST_TIME_SCALE='$v' is not a whole number from 1 to 50; using 1" ]]
    [ "$(printf '%s\n' "$stderr" | wc -l)" -eq 1 ]
  done
  [ "$(scale_of '')" -eq 1 ]
  [ "$(scale_of 7)" -eq 7 ]
  [ "$(scale_of 50)" -eq 50 ]
  for v in '' 1 7 50; do
    run --separate-stderr scale_warn "$v"
    [ -z "$stderr" ]
  done
}

# slow_ps: a ps that lists group 4242 for its first 40 calls (about 0.8 s of 20 ms polls), then not.
slow_ps() {
  cat > "$STUBS/ps" <<'EOF'
#!/bin/sh
n=$(cat "$STUB_DIR/ps.count" 2>/dev/null || echo 0)
n=$((n + 1))
echo "$n" > "$STUB_DIR/ps.count"
[ "$n" -gt 40 ] || echo "4242 4242"
EOF
  chmod +x "$STUBS/ps"
}

@test "time scale: under a slow ps, group_empty fails at scale 1 and passes at scale 10" {
  slow_ps
  PATH="$STUBS:$PATH"
  TS=1
  run group_empty 4242
  [ "$status" -eq 1 ]
  [ "$(cat "$STUB_DIR/ps.count")" -eq 15 ]
  rm -f "$STUB_DIR/ps.count"
  TS=10
  run group_empty 4242
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB_DIR/ps.count")" -eq 41 ]
}

# --- the break mutex does not depend on mkdir being exclusive ---------------

# stale_lockd: a mkdir lock whose holder is dead.
stale_lockd() {
  mkdir -p "$STATE/changes-hook.lock.d"
  sleep 0 &
  DEAD=$!
  wait "$DEAD"
  echo "$DEAD 1" > "$STATE/changes-hook.lock.d/pid"
}

@test "changes-hook: a held break mutex directory stops a second breaker even when mkdir says it won" {
  stub_echo
  cp "$REPO/tests/stubs/lenient-mkdir" "$STUBS/mkdir"
  stale_lockd
  mkdir "$STATE/changes-hook.lock.d.break"
  excl_hook ''
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -e "$BATS_TEST_TMPDIR/excl.called" ]
  [ "$(cat "$STATE/changes-hook.lock.d/pid")" = "$DEAD 1" ]
  [ -d "$STATE/changes-hook.lock.d.break" ]
}

@test "changes-hook: a fresh break mutex file stops a second breaker" {
  stub_echo
  stale_lockd
  : > "$STATE/changes-hook.lock.d.break"
  excl_hook ''
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -e "$BATS_TEST_TMPDIR/excl.called" ]
  [ "$(cat "$STATE/changes-hook.lock.d/pid")" = "$DEAD 1" ]
  [ -f "$STATE/changes-hook.lock.d.break" ]
}

@test "changes-hook: a break mutex file over a minute old is removed, and the next run breaks the lock" {
  stub_echo
  stale_lockd
  : > "$STATE/changes-hook.lock.d.break"
  touch -t 202001010000 "$STATE/changes-hook.lock.d.break"
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$STATE/changes-hook.lock.d.break" ]
  run_hook CREWKIT_CHANGES_HOOK_NO_FLOCK=1
  [ "$output" = run ]
  [ ! -e "$STATE/changes-hook.lock.d" ]
}

@test "the memory-notices copy of lib/lock.sh is the same file as lib/lock.sh" {
  cmp "$REPO/lib/lock.sh" "$REPO/plugins/memory-notices/lib/lock.sh"
}
