#!/usr/bin/env bats
# tests/stub-reaper.bash: stub daemons that outlive an aborted bats run are found by the next run
# and stopped. A stub registers itself (its pid, the pid of the bats run that owns it, its start
# time); reap_stale_stubs stops the entries whose run is dead and whose process is still the one
# that registered, and keeps the entries of runs that are alive.
#
# Every process these tests start is stopped again by teardown, whatever the test did.

bats_require_minimum_version 1.5.0
load helpers

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  HELPER="$REPO/tests/stub-reaper.bash"
  REG="$BATS_TEST_TMPDIR/registry"
  STARTED="$BATS_TEST_TMPDIR/started"
  : > "$STARTED"
  unset REAP_AT_TEARDOWN
  # shellcheck source=tests/stub-reaper.bash
  source "$HELPER"
}

teardown() {
  local pid
  [[ -f $STARTED ]] || return 0
  # a line is a pid, or -PGID for a whole process group
  while read -r pid; do
    kill -9 -- "$pid" 2>/dev/null || true
  done < "$STARTED"
  # a test that runs bats itself also reaps that run's registry, so a stub that started after the
  # test failed is stopped too (its run has just been killed above)
  [[ -z ${REAP_AT_TEARDOWN:-} ]] || reap_stale_stubs "$REAP_AT_TEARDOWN"
}

# daemon OWNER: a background process that ignores TERM, registered with the run OWNER; its pid is
# in $DPID. It holds none of the test's pipes.
daemon() {
  bash -c 'source "$1"; stub_register "$2" "$3"; trap "" TERM; exec >/dev/null 2>&1 </dev/null; while :; do sleep 1; done' _ \
    "$HELPER" "$REG" "$1" > /dev/null 2>&1 < /dev/null &
  DPID=$!
  echo "$DPID" >> "$STARTED"
  local n
  for n in $(seq 50); do
    [[ -s $REG ]] && grep -q "^$DPID " "$REG" && return 0
    /bin/sleep 0.1
  done
  return 1
}
alive() { kill -0 "$1" 2>/dev/null; }
gone() { local n; for n in $(seq 50); do alive "$1" || return 0; /bin/sleep 0.1; done; return 1; }

# a pid that is not running: that of a short-lived process that has been waited for.
dead_pid() { /bin/sleep 0.1 & local p=$!; wait "$p"; echo "$p"; }

@test "a stub registers its pid, its run's pid and its start time" {
  daemon "$$"
  [ "$(wc -l < "$REG" | tr -d ' ')" -eq 1 ]
  read -r pid owner start < "$REG"
  [ "$pid" = "$DPID" ]
  [ "$owner" = "$$" ]
  [[ $start =~ ^[A-Za-z0-9_:]+$ ]]
}

@test "a stub of a run that is dead is stopped, and its entry goes" {
  daemon "$(dead_pid)"
  alive "$DPID"
  reap_stale_stubs "$REG"
  gone "$DPID"
  [ ! -s "$REG" ]
}

@test "a stub of a run that is still alive is left running, and its entry stays" {
  daemon "$$"
  reap_stale_stubs "$REG"
  alive "$DPID"
  grep -q "^$DPID " "$REG"
}

@test "a process that merely has the pid of an old stub is not stopped: the start time must match" {
  /bin/sleep 120 > /dev/null 2>&1 < /dev/null &
  local other=$!
  echo "$other" >> "$STARTED"
  printf '%s %s %s\n' "$other" "$(dead_pid)" "Mon_Jan_1_00:00:00_2001" > "$REG"
  reap_stale_stubs "$REG"
  alive "$other"
  [ ! -s "$REG" ]
}

@test "an entry whose process is already gone is dropped without an error" {
  printf '%s %s %s\n' "$(dead_pid)" "$(dead_pid)" "Mon_Jan_1_00:00:00_2001" > "$REG"
  run reap_stale_stubs "$REG"
  [ "$status" -eq 0 ]
  [ ! -s "$REG" ]
}

@test "live and dead entries together: only the dead run's stub is stopped" {
  daemon "$$"
  local live=$DPID
  daemon "$(dead_pid)"
  local stale=$DPID
  reap_stale_stubs "$REG"
  gone "$stale"
  alive "$live"
  [ "$(wc -l < "$REG" | tr -d ' ')" -eq 1 ]
  grep -q "^$live " "$REG"
}

@test "no registry file is fine" {
  run reap_stale_stubs "$BATS_TEST_TMPDIR/none"
  [ "$status" -eq 0 ]
  # and it makes no file, neither the registry nor a temporary one
  [ -z "$(ls -A "$BATS_TEST_TMPDIR" | grep '^none')" ]
}

@test "a line that is not an entry is dropped and stops nothing" {
  printf 'garbage\n\n1 x\n' > "$REG"
  run reap_stale_stubs "$REG"
  [ "$status" -eq 0 ]
  [ ! -s "$REG" ]
}

@test "an entry whose owner is 0 or 1 is not a dead run: nothing is stopped, the entry goes" {
  # kill -0 1 fails for a user who is not root, so an owner of 1 would look dead; a file with such
  # a line must not be able to get a process of this user stopped.
  local o
  for o in 0 1; do
    : > "$REG"
    daemon "$o"
    reap_stale_stubs "$REG"
    alive "$DPID"
    [ ! -s "$REG" ]
  done
}

@test "an entry for pid 0 or 1 is dropped without a signal and without an error" {
  printf '%s %s %s\n' 1 "$(dead_pid)" "$(_stub_start 1)" > "$REG"
  printf '%s %s %s\n' 0 "$(dead_pid)" "Mon_Jan_1_00:00:00_2001" >> "$REG"
  run reap_stale_stubs "$REG"
  [ "$status" -eq 0 ]
  [ ! -s "$REG" ]
}

@test "a registry that is a symbolic link is ignored: its stubs are not stopped and its target is not rewritten" {
  daemon "$(dead_pid)"
  local victim=$DPID
  mv "$REG" "$BATS_TEST_TMPDIR/real"
  ln -s "$BATS_TEST_TMPDIR/real" "$REG"
  local before
  before=$(cat "$BATS_TEST_TMPDIR/real")
  reap_stale_stubs "$REG"
  alive "$victim"
  [ "$(cat "$BATS_TEST_TMPDIR/real")" = "$before" ]
  [ -L "$REG" ]
}

@test "a stub does not register through a symbolic link" {
  : > "$BATS_TEST_TMPDIR/target"
  ln -s "$BATS_TEST_TMPDIR/target" "$REG"
  bash -c 'source "$1"; stub_register "$2" 4242' _ "$HELPER" "$REG"
  [ ! -s "$BATS_TEST_TMPDIR/target" ]
}

@test "after a bats run is killed mid-run, the next run's reaper stops the stub it left behind" {
  local bats nested
  # the bats that is running this test (tools/get-bats.sh needs a git checkout, which a copy of the tree lacks)
  bats="$BATS_LIBEXEC/bats"
  nested="$BATS_TEST_TMPDIR/nested.bats"
  cat > "$nested" <<EOF
#!/usr/bin/env bats
@test "start a stub, then be killed" {
  bash -c 'source "$HELPER"; stub_register "$REG" "\$BATS_ROOT_PID"; trap "" TERM; exec >/dev/null 2>&1 </dev/null; while :; do sleep 1; done' &
  /bin/sleep 60
}
EOF
  # the nested run in a session of its own, so that killing its root leaves the rest of it behind
  local root
  root=$(python3 -I -c '
import subprocess, sys
p = subprocess.Popen([sys.argv[1], sys.argv[2]], start_new_session=True,
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
print(p.pid)' "$bats" "$nested")
  echo "$root" >> "$STARTED"
  local n
  for n in $(seq 100); do [[ -s $REG ]] && break; /bin/sleep 0.1; done
  [ -s "$REG" ]
  read -r dpid owner _ < "$REG"
  echo "$dpid" >> "$STARTED"
  [ "$owner" = "$root" ]
  kill -9 "$root"
  gone "$root"
  # the stub is still there: that is the leak
  alive "$dpid"
  reap_stale_stubs "$REG"
  gone "$dpid"
  [ ! -s "$REG" ]
  # the rest of the aborted run (its own session) goes with the test
  kill -9 -- "-$root" 2>/dev/null || true
}

@test "stub_exec registers the process and becomes the command, which the reaper then stops" {
  local owner
  owner=$(dead_pid)
  bash -c 'source "$1"; stub_exec "$2" "$3" /bin/sleep 120' _ "$HELPER" "$REG" "$owner" > /dev/null 2>&1 < /dev/null &
  local p=$!
  echo "$p" >> "$STARTED"
  local n
  for n in $(seq 50); do grep -q "^$p " "$REG" 2> /dev/null && break; /bin/sleep 0.1; done
  grep -q "^$p $owner " "$REG"
  # the shell has become the command: same pid, now sleep
  [[ $(ps -o comm= -p "$p") == *sleep ]]
  reap_stale_stubs "$REG"
  gone "$p"
}

@test "crewkit-holder.bats registers its stubs and the holder itself, and reaps in setup_file" {
  grep -q '^setup_file()' "$REPO/tests/crewkit-holder.bats"
  grep -q 'reap_stale_stubs' "$REPO/tests/crewkit-holder.bats"
  grep -q 'stub_register' "$REPO/tests/crewkit-holder.bats"
  # the holder is started in one place only, and that place goes through stub_exec
  local lines
  lines=$(grep -v '^[[:space:]]*#' "$REPO/tests/crewkit-holder.bats" | grep 'libexec/crewkit-holder-run')
  [ "$(wc -l <<< "$lines" | tr -d ' ')" -eq 1 ]
  [[ $lines == *stub_exec* ]]
}

# The registry must outlive the run's temp directory: a run that is killed is often a run whose
# TMPDIR is a per-run folder that its caller then removes (a full run, a heavy-slot job). So the
# default registry is a stable per-user file under the state directory, never under TMPDIR.

@test "the registry path does not depend on TMPDIR" {
  local h="$BATS_TEST_TMPDIR/h" a b
  mkdir -p "$h"
  a=$(unset XDG_STATE_HOME STUB_REGISTRY; HOME=$h TMPDIR=/one stub_registry_path)
  b=$(unset XDG_STATE_HOME STUB_REGISTRY; HOME=$h TMPDIR=/two stub_registry_path)
  [ "$a" = "$b" ]
  [ "$a" = "$h/.local/state/crewkit/bats-stubs.$(id -u)" ]
}

@test "the registry follows XDG_STATE_HOME when it is an absolute path" {
  local s="$BATS_TEST_TMPDIR/state" p
  p=$(unset STUB_REGISTRY; HOME=$BATS_TEST_TMPDIR/h XDG_STATE_HOME=$s stub_registry_path)
  [ "$p" = "$s/crewkit/bats-stubs.$(id -u)" ]
  p=$(unset STUB_REGISTRY; HOME=$BATS_TEST_TMPDIR/h XDG_STATE_HOME=rel stub_registry_path)
  [ "$p" = "$BATS_TEST_TMPDIR/h/.local/state/crewkit/bats-stubs.$(id -u)" ]
}

@test "an absolute STUB_REGISTRY overrides the default; a relative one is ignored" {
  local p
  p=$(unset XDG_STATE_HOME; HOME=$BATS_TEST_TMPDIR/h STUB_REGISTRY=$BATS_TEST_TMPDIR/reg stub_registry_path)
  [ "$p" = "$BATS_TEST_TMPDIR/reg" ]
  p=$(unset XDG_STATE_HOME; HOME=$BATS_TEST_TMPDIR/h STUB_REGISTRY=rel/reg stub_registry_path)
  [ "$p" = "$BATS_TEST_TMPDIR/h/.local/state/crewkit/bats-stubs.$(id -u)" ]
}

@test "the default registry folder is made, private to the user" {
  local h="$BATS_TEST_TMPDIR/h" p mode
  mkdir -p "$h"
  p=$(unset XDG_STATE_HOME STUB_REGISTRY; HOME=$h stub_registry_path)
  [ -d "${p%/*}" ]
  mode=$(stat -c %a "${p%/*}" 2> /dev/null || stat -f %Lp "${p%/*}")
  [ "$mode" = 700 ]
}

@test "with no usable HOME or override, the path is empty and nothing is registered or reaped" {
  local p
  p=$(unset XDG_STATE_HOME STUB_REGISTRY; HOME=rel stub_registry_path)
  [ -z "$p" ]
  run stub_register "" 1
  [ "$status" -eq 0 ]
  run reap_stale_stubs ""
  [ "$status" -eq 0 ]
}

@test "a state folder that cannot be made gives an empty path, and nothing is made elsewhere" {
  [ "$(id -u)" -ne 0 ] || skip "root can write anywhere"
  local s="$BATS_TEST_TMPDIR/ro" p
  mkdir -p "$s"
  chmod 500 "$s"
  p=$(unset STUB_REGISTRY; HOME=$BATS_TEST_TMPDIR/h XDG_STATE_HOME=$s stub_registry_path)
  chmod 700 "$s"
  [ -z "$p" ]
  [ ! -e "$s/crewkit" ]
  [ ! -e "$BATS_TEST_TMPDIR/h/.local/state/crewkit" ]
}

@test "crewkit-holder.bats takes its registry from stub_registry_path, not from TMPDIR" {
  grep -q '^STUB_REGISTRY=\$(stub_registry_path)$' "$REPO/tests/crewkit-holder.bats"
  ! grep -v '^[[:space:]]*#' "$REPO/tests/crewkit-holder.bats" | grep -q 'crewkit-bats-stubs'
}

# setsid_run CMD..: run CMD in a new session (its own process group), in the background; pid in $SPID.
setsid_run() {
  python3 -I -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$@" > /dev/null 2>&1 < /dev/null &
  SPID=$!
}

@test "a run that is killed, then has its TMPDIR removed: the next run, with another TMPDIR, stops its stub" {
  local bats=${BATS_ROOT:+$BATS_ROOT/bin/bats} h="$BATS_TEST_TMPDIR/h" out="$BATS_TEST_TMPDIR/out" n
  [ -x "$bats" ]
  mkdir -p "$h" "$out" "$BATS_TEST_TMPDIR/run1" "$BATS_TEST_TMPDIR/run2"
  cat > "$out/fixture.bats" <<EOF
setup_file() {
  source "$HELPER"
  reap_stale_stubs "\$(stub_registry_path)"
}
@test "start a stub that ignores TERM, then wait to be killed" {
  [ -n "\${FIXTURE_HANG:-}" ] || skip
  python3 -I -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' bash -c '
    source "\$1"; stub_register "\$(stub_registry_path)" "\$2"; echo \$\$ > "\$3/daemon.pid"
    trap "" TERM; exec >/dev/null 2>&1 </dev/null; while :; do sleep 1; done' _ "$HELPER" "\$BATS_ROOT_PID" "$out" &
  sleep 300
}
EOF
  # run 1: starts the stub and is killed (the whole group, as a timeout kills a job)
  setsid_run env -i PATH="$PATH" HOME="$h" TMPDIR="$BATS_TEST_TMPDIR/run1" FIXTURE_HANG=1 "$bats" "$out/fixture.bats"
  local run1=$SPID
  echo "-$run1" >> "$STARTED"
  REAP_AT_TEARDOWN="$h/.local/state/crewkit/bats-stubs.$(id -u)"
  for n in $(seq 100); do [[ -s $out/daemon.pid ]] && break; /bin/sleep 0.1; done
  local d
  d=$(cat "$out/daemon.pid")
  echo "$d" >> "$STARTED"
  for n in $(seq 50); do grep -q "^$d " "$h/.local/state/crewkit/bats-stubs.$(id -u)" 2> /dev/null && break; /bin/sleep 0.1; done
  kill -9 -- "-$run1" 2> /dev/null
  wait "$run1" 2> /dev/null || true
  # its group is gone: a later kill of that pid could hit a group that reused it
  { grep -vxF -- "-$run1" "$STARTED" || true; } > "$STARTED.new"
  mv "$STARTED.new" "$STARTED"
  rm -rf -- "$BATS_TEST_TMPDIR/run1"
  alive "$d"
  # run 2: another TMPDIR, the same user; its setup_file reaps
  env -i PATH="$PATH" HOME="$h" TMPDIR="$BATS_TEST_TMPDIR/run2" "$bats" "$out/fixture.bats" > "$out/run2.log" 2>&1 < /dev/null
  gone "$d"
}
