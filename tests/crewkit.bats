#!/usr/bin/env bats
# crewkit's dispatcher (bin/crewkit) and shared library (libexec/ck/common.sh). The verbs
# themselves have their own suites. A tree of symlinks (tests/crewkit-helpers.bash) stands in
# for a checkout, and a test that needs verb scripts writes stubs into its own libexec.

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers

setup() { ck_setup; }
# A failed assertion between lock_holder and the kill must not leave its sleep behind.
teardown() { lock_release; }

# ---- dispatcher --------------------------------------------------------------------------------

@test "--version prints the VERSION file" {
  run ck --version
  [ "$status" -eq 0 ]
  [ "$output" = "crewkit $(cat "$TREE/libexec/VERSION")" ]
  [ "$output" = "crewkit 0.1.0" ]
}

@test "no verb or an unknown verb is usage (64), on stderr" {
  run ck
  [ "$status" -eq 64 ]
  run ck frobnicate
  [ "$status" -eq 64 ]
  run --separate-stderr ck frobnicate
  [ -z "$output" ]
  [[ $stderr == *usage* ]]
}

@test "a verb with a slash, dots, capitals or an option is usage, never a path" {
  local bad
  for bad in ../../tmp/x /bin/ls 'init/../x' .. Init in_it 'a b' -x -- 'init;ls' '' ; do
    run ck "$bad"
    [ "$status" -eq 64 ] || { echo "verb '$bad' gave $status"; return 1; }
  done
  run ck node ../report
  [ "$status" -eq 64 ]
  run ck node report/..
  [ "$status" -eq 64 ]
  run ck registry move/../../x
  [ "$status" -eq 64 ]
}

@test "traversal in a verb word reaches no file, even where the path would exist" {
  ck_own_libexec
  mkdir -p "$TREE/libexec/crewkit-x" "$TREE/libexec/crewkit-node-report"
  printf '#!/bin/sh\necho PWNED\n' > "$TREE/out"
  chmod +x "$TREE/out"
  run ck 'x/../../out'
  [ "$status" -eq 64 ]
  none -q PWNED <<<"$output"
  run ck node 'report/../../out'
  [ "$status" -eq 64 ]
  none -q PWNED <<<"$output"
}

@test "node-report is not a one-word verb; a group word alone, or an unknown sub, is usage" {
  ck_own_libexec
  printf '#!/bin/sh\necho ran\n' > "$TREE/libexec/crewkit-node-report"
  chmod +x "$TREE/libexec/crewkit-node-report"
  run ck node-report
  [ "$status" -eq 64 ]
  none -q ran <<<"$output"
  run ck node
  [ "$status" -eq 64 ]
  run ck registry
  [ "$status" -eq 64 ]
  run ck node nothing
  [ "$status" -eq 64 ]
  run ck node report
  [ "$output" = ran ]
}

@test "registry move and node report reach their scripts" {
  ck_own_libexec
  local v
  for v in init join status open ask doctor registry-move node-report node-join node-drill node-authorize node-take-registry; do
    printf '#!/bin/sh\necho "%s $*"\n' "$v" > "$TREE/libexec/crewkit-$v"
    chmod +x "$TREE/libexec/crewkit-$v"
  done
  run ck registry move --yes x
  [ "$status" -eq 0 ]
  [ "$output" = "registry-move --yes x" ]
  run ck node report
  [ "$output" = "node-report " ]
  run ck node take-registry a b
  [ "$output" = "node-take-registry a b" ]
  run ck status -v
  [ "$output" = "status -v" ]
}

@test "a verb whose script is missing from the tree is usage (64), saying so" {
  ck_own_libexec
  run --separate-stderr ck doctor
  [ "$status" -eq 64 ]
  [[ $stderr == *"unknown verb"*crewkit-doctor* ]]
}

@test "a verb's exit status is the script's" {
  ck_own_libexec
  printf '#!/bin/sh\nexit 42\n' > "$TREE/libexec/crewkit-node-drill"
  chmod +x "$TREE/libexec/crewkit-node-drill"
  run ck node drill
  [ "$status" -eq 42 ]
}

@test "CK_ROOT is the tree as reached, also through a link to the command" {
  ck_own_libexec
  printf '#!/bin/sh\necho "$CK_ROOT"\n' > "$TREE/libexec/crewkit-status"
  chmod +x "$TREE/libexec/crewkit-status"
  run ck status
  [ "$output" = "$TREE" ]
  ln -s "$TREE/bin/crewkit" "$BATS_TEST_TMPDIR/bin/crewkit"
  run crewkit status
  [ "$output" = "$TREE" ]
}

@test "verbs run from HOME: a project's settings file never applies" {
  ck_own_libexec
  cat > "$TREE/libexec/crewkit-node-report" <<'EOS'
#!/usr/bin/env bash
. "$CK_ROOT/lib/settings.sh"
pwd
crew_setting state_dir unset
EOS
  chmod +x "$TREE/libexec/crewkit-node-report"
  mkdir -p "$BATS_TEST_TMPDIR/p/.claude"
  printf -- '---\nstate_dir: /nope\n---\n' > "$BATS_TEST_TMPDIR/p/.claude/crewkit.md"
  cd "$BATS_TEST_TMPDIR/p"
  run ck node report
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$HOME" ] || { echo "got: $output"; return 1; }
  [ "${lines[1]}" = unset ]
  none -q /nope <<<"$output"
}

@test "bash below 4.4 exits 78 naming bash 4.4 before anything else runs" {
  ck_own_libexec
  printf '#!/bin/sh\necho ran\n' > "$TREE/libexec/crewkit-status"
  chmod +x "$TREE/libexec/crewkit-status"
  local v
  for v in 3.2 4.3 4.0; do
    CK_BASH_VERSION=$v run --separate-stderr ck --version
    [ "$status" -eq 78 ] || { echo "$v gave $status"; return 1; }
    [[ $stderr == *"bash 4.4"* ]]
    [[ $stderr == *"brew install bash"* ]]
    [ -z "$output" ]
    CK_BASH_VERSION=$v run ck status
    [ "$status" -eq 78 ]
  done
  CK_BASH_VERSION=4.4 run ck --version
  [ "$status" -eq 0 ]
  CK_BASH_VERSION=5.2 run ck --version
  [ "$status" -eq 0 ]
  # It can only make the check stricter: anything but MAJOR.MINOR, or a version at least as new
  # as the running bash, is ignored.
  for v in junk 4 4. .4 3.2.57 99.0 "3.2; true" ''; do
    CK_BASH_VERSION=$v run ck --version
    [ "$status" -eq 0 ] || { echo "'$v' gave $status"; return 1; }
  done
}

@test "CK_BASH_VERSION can't loosen the check under the real bash 3.2" {
  [ "$(/bin/bash -c 'echo "${BASH_VERSINFO[0]}"')" -lt 4 ] || skip "/bin/bash is not 3.2 here"
  CK_BASH_VERSION=5.0 run /bin/bash "$TREE/bin/crewkit" --version
  [ "$status" -eq 78 ]
  CK_BASH_VERSION=5.0 run /bin/bash -c 'source "$1/lib/settings.sh"; source "$1/libexec/ck/common.sh"; echo defined' _ "$TREE"
  [ "$status" -eq 78 ]
  none -q defined <<<"$output"
}

@test "CK_YES from the environment never turns a dry run into a real one" {
  CK_YES=1 run bash -c 'source "$1/lib/settings.sh"; source "$1/libexec/ck/common.sh"; ck_run touch x' _ "$TREE"
  [ "$status" -eq 0 ]
  [ ! -e x ]
  ck_own_libexec
  printf '#!/usr/bin/env bash\necho "CK_YES=${CK_YES-unset}"\n' > "$TREE/libexec/crewkit-status"
  chmod +x "$TREE/libexec/crewkit-status"
  CK_YES=1 run ck status
  [ "$output" = "CK_YES=unset" ]
}

@test "a verb runs under the bash that passed the check, not whichever bash is first on PATH" {
  ck_own_libexec
  printf '#!/usr/bin/env bash\necho "$BASH_VERSION"\n' > "$TREE/libexec/crewkit-status"
  chmod +x "$TREE/libexec/crewkit-status"
  mkdir "$BATS_TEST_TMPDIR/fakebin"
  printf '#!/bin/sh\necho FAKE\n' > "$BATS_TEST_TMPDIR/fakebin/bash"
  chmod +x "$BATS_TEST_TMPDIR/fakebin/bash"
  PATH="$BATS_TEST_TMPDIR/fakebin:$PATH" run "$BASH" "$TREE/bin/crewkit" status
  [ "$output" = "$BASH_VERSION" ]
}

@test "an empty or relative HOME is usage (64); nothing runs" {
  ck_own_libexec
  printf '#!/bin/sh\necho ran\n' > "$TREE/libexec/crewkit-status"
  chmod +x "$TREE/libexec/crewkit-status"
  HOME= run ck status
  [ "$status" -eq 64 ]
  HOME=rel run ck status
  [ "$status" -eq 64 ]
  none -q ran <<<"$output"
}

@test "ck_age refuses anything but an integer and never evaluates it (64)" {
  ck_lib
  local bad
  for bad in 'a[$(touch pwned)]' 1e3 '' ' 5' 1.5 --5 x; do
    run ck_age "$bad"
    [ "$status" -eq 64 ] || { echo "'$bad' gave $status"; return 1; }
  done
  [ ! -e pwned ]
  [ "$(ck_age 08)" = 8s ]
}

@test "ck_state_dir leaves an existing directory's mode alone, and expands only ~ and ~/" {
  ck_lib
  mkdir -m 755 "$BATS_TEST_TMPDIR/pub"
  user_setting "state_dir: $BATS_TEST_TMPDIR/pub"
  ck_state_dir >/dev/null
  [ "$(stat -c %a "$BATS_TEST_TMPDIR/pub" 2>/dev/null || stat -f %Lp "$BATS_TEST_TMPDIR/pub")" = 755 ]
  user_setting "state_dir: ~"
  [ "$(ck_state_dir)" = "$HOME" ]
  user_setting "state_dir: ~bob/x"
  run ck_state_dir
  [ "$status" -eq 78 ]
  [ ! -e "$HOME"bob ]
}

@test "ck_new_id gives up (1) instead of looping when random bytes can't be read" {
  ck_lib
  mkdir "$BATS_TEST_TMPDIR/nohead"
  printf '#!/bin/sh\nexit 1\n' > "$BATS_TEST_TMPDIR/nohead/head"
  chmod +x "$BATS_TEST_TMPDIR/nohead/head"
  PATH="$BATS_TEST_TMPDIR/nohead:$PATH" run timeout 20 bash -c 'source "$1/lib/settings.sh"; source "$1/libexec/ck/common.sh"; ck_new_id n' _ "$TREE"
  [ "$status" -eq 1 ]
}



@test "the real stock bash 3.2, when there is one, exits 78 with the message" {
  [ "$(/bin/bash -c 'echo "${BASH_VERSINFO[0]}"')" -lt 4 ] || skip "/bin/bash is not 3.2 here"
  run --separate-stderr /bin/bash "$TREE/bin/crewkit" --version
  [ "$status" -eq 78 ]
  [[ $stderr == *"bash 4.4"* ]]
}

# ---- ck_setup keeps the state folder private ----------------------------------------------------
# A suite that writes under ${XDG_STATE_HOME:-$HOME/.local/state} must not reach the user's real one
# on a host that exports XDG_STATE_HOME.

@test "ck_setup points XDG_STATE_HOME at a folder under the test's own temp folder" {
  local sentinel got inner=$BATS_TEST_TMPDIR/again
  sentinel=$(mktemp -d "$BATS_FILE_TMPDIR/sentinel.XXXXXX")
  mkdir -p "$inner"
  # a second ck_setup of its own: a fresh temp folder, so it does not meet the tree setup() made
  got=$(BATS_TEST_TMPDIR=$inner XDG_STATE_HOME=$sentinel; export XDG_STATE_HOME; ck_setup; printf '%s' "${XDG_STATE_HOME-}")
  [[ $got == /* ]]
  [[ $got == "$inner"/* ]]
  [ "$got" != "$sentinel" ]
}

# One stamp-writing test of each wake suite, run alone in a nested bats with XDG_STATE_HOME naming
# an empty folder: the folder must stay empty. Both tests write their check-in stamp through
# stamp5 / stamp_due_at, which build the folder from XDG_STATE_HOME.
# nested_wake_test NAME FILE STATE: run the one test NAME of tests/FILE with XDG_STATE_HOME=STATE; the
# nested run's output is in $output, its status in $status. The bats entry point is $BATS_ROOT/bin/bats
# (inside a test, PATH starts with bats' internal libexec folder, where `bats` is not the entry point),
# and the nested PATH is the outer one without any entry equal to $BATS_LIBEXEC.
nested_wake_test() {
  local bats_bin=${BATS_ROOT:-}/bin/bats p npath= rest=$PATH:
  [ -x "$bats_bin" ] || { echo "no bats entry point at '$bats_bin' (BATS_ROOT='${BATS_ROOT:-}')"; return 1; }
  while [[ -n $rest ]]; do
    p=${rest%%:*}
    rest=${rest#*:}
    [[ -n ${BATS_LIBEXEC:-} && $p == "$BATS_LIBEXEC" ]] && continue
    npath=${npath:+$npath:}$p
  done
  mkdir -p "$BATS_TEST_TMPDIR/nested-tmp"
  run env -i PATH="$npath" HOME="$BATS_TEST_TMPDIR/nested-home" TMPDIR="$BATS_TEST_TMPDIR/nested-tmp" \
    XDG_STATE_HOME="$3" "$bats_bin" --filter "^$(printf '%s' "$1" | sed 's/[][\.*^$+?(){}|]/\\&/g')\$" "$REPO/tests/$2"
  # a nested run that passed is not enough: the filter must have matched exactly one test and run it
  # (a renamed target matches none: bats prints 1..0 and exits 0)
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local plan='' ok=0 skipped=0 line
  while IFS= read -r line; do
    [[ $line == '1..1' ]] && plan=1
    [[ $line == 'ok 1 '* ]] && ok=1
    [[ $line == *'# skip'* ]] && skipped=1
  done <<< "$output"
  { [ -n "$plan" ] && [ "$ok" -eq 1 ] && [ "$skipped" -eq 0 ]; } || { echo "nested run did not run exactly the one test: $output"; return 1; }
}

# Depends on the test named "stall: next_by passed and the pane idle: one 'checkin due:' line is typed
# into that pane, with no bus text" in crewkit-wake.bats (it writes its stamp through stamp5). Renaming
# it makes nested_wake_test fail, not pass: update the name below too.
@test "the stall wake suite writes no check-in stamp into the XDG_STATE_HOME of its caller" {
  local sentinel
  sentinel=$(mktemp -d "$BATS_FILE_TMPDIR/sentinel.XXXXXX")
  nested_wake_test "stall: next_by passed and the pane idle: one 'checkin due:' line is typed into that pane, with no bus text" crewkit-wake.bats "$sentinel"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  run find "$sentinel" -type f
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# Depends on the test named "an open socket offer counts as the nudge: no check-in prompt is typed while
# a batch is offered or taken" in crewkit-wake-socket.bats (it writes its stamp through stamp_due_at).
# Renaming it makes nested_wake_test fail, not pass: update the name below too.
@test "the socket wake suite writes no check-in stamp into the XDG_STATE_HOME of its caller" {
  local sentinel
  sentinel=$(mktemp -d "$BATS_FILE_TMPDIR/sentinel.XXXXXX")
  nested_wake_test "an open socket offer counts as the nudge: no check-in prompt is typed while a batch is offered or taken" crewkit-wake-socket.bats "$sentinel"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  run find "$sentinel" -type f
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# ---- common.sh ---------------------------------------------------------------------------------

@test "ck_bash_ok 3 2 exits 78 naming bash 4.4; 4 4 and 5 0 pass" {
  ck_lib
  run ck_bash_ok 3 2
  [ "$status" -eq 78 ]
  [[ $output == *"bash 4.4"* ]]
  run ck_bash_ok 4 3
  [ "$status" -eq 78 ]
  run ck_bash_ok 4 4
  [ "$status" -eq 0 ]
  run ck_bash_ok 5 0
  [ "$status" -eq 0 ]
  run ck_bash_ok 4 10
  [ "$status" -eq 0 ]
}

@test "ck_die prints crewkit: MSG on stderr and exits with CODE" {
  ck_lib
  run --separate-stderr ck_die 65 "bad value x"
  [ "$status" -eq 65 ]
  [ -z "$output" ]
  [ "$stderr" = "crewkit: bad value x" ]
}

@test "ck_age: -5 -> 0s, 0 -> 0s, 59 -> 59s, 60 -> 1m, 3599 -> 59m, 3600 -> 1h, 7200 -> 2h, 172799 -> 47h, 172800 -> 2d" {
  ck_lib
  local pair
  for pair in -5:0s 0:0s 59:59s 60:1m 3599:59m 3600:1h 7200:2h 172799:47h 172800:2d 864000:10d; do
    [ "$(ck_age "${pair%%:*}")" = "${pair#*:}" ] || { echo "ck_age ${pair%%:*} gave $(ck_age "${pair%%:*}")"; return 1; }
  done
}

@test "ck_now is CK_NOW when set, else the clock; ck_iso formats epoch seconds in UTC" {
  ck_lib
  [ "$(ck_now)" = 1793000000 ]
  unset CK_NOW
  [ "$(ck_now)" -gt 1790000000 ]
  [ "$(ck_iso 0)" = 1970-01-01T00:00:00Z ]
  [ "$(ck_iso 1793000000)" = 2026-10-26T07:33:20Z ]
  run ck_iso notanumber
  [ "$status" -ne 0 ]
}

@test "ck_new_id n is n- plus 10 base32 characters, and two differ" {
  ck_lib
  local a b
  a=$(ck_new_id n)
  b=$(ck_new_id n)
  [[ $a =~ ^n-[a-z2-7]{10}$ ]]
  [[ $b =~ ^n-[a-z2-7]{10}$ ]]
  [ "$a" != "$b" ]
  [[ $(ck_new_id reg) =~ ^reg-[a-z2-7]{10}$ ]]
}

@test "ck_sq quotes for a POSIX shell, quotes and spaces and newlines included" {
  ck_lib
  [ "$(ck_sq "a b")" = "'a b'" ]
  [ "$(ck_sq "it's")" = "'it'\\''s'" ]
  [ "$(ck_sq '')" = "''" ]
  local evil
  evil=$'x; touch pwned\n$(touch pwned) `touch pwned`'
  [ "$(sh -c "printf %s $(ck_sq "$evil")")" = "$evil" ]
  [ ! -e pwned ]
}

@test "ck_run prints and does nothing without --yes" {
  ck_lib
  CK_YES=0
  run ck_run touch x
  [ "$status" -eq 0 ]
  [ ! -e x ]
  [[ $output == "  touch x" ]]
  unset CK_YES
  run ck_run touch x
  [ ! -e x ]
  CK_YES=true run ck_run touch x
  [ ! -e x ]
  CK_YES=11 run ck_run touch x
  [ ! -e x ]
}

@test "ck_run with CK_YES=1 prints the command and runs it, passing its status on" {
  ck_lib
  CK_YES=1
  run ck_run touch "a file"
  [ "$status" -eq 0 ]
  [ -e "a file" ]
  [[ $output == "  touch a file" ]]
  run ck_run false
  [ "$status" -eq 1 ]
}

@test "ck_state_dir expands ~, creates the directory with mode 700 and prints it" {
  ck_lib
  user_setting "state_dir: ~/st/deep"
  run ck_state_dir
  [ "$status" -eq 0 ]
  [ "$output" = "$HOME/st/deep" ]
  [ -d "$HOME/st/deep" ]
  [ "$(stat -c %a "$HOME/st/deep" 2>/dev/null || stat -f %Lp "$HOME/st/deep")" = 700 ]
}

@test "ck_state_dir defaults to ~/.local/state/crewkit, and refuses a relative path (78)" {
  ck_lib
  [ "$(ck_state_dir)" = "$HOME/.local/state/crewkit" ]
  user_setting "state_dir: rel/dir"
  run ck_state_dir
  [ "$status" -eq 78 ]
}

# lock_lib ARGS...: run a ck_lock or ck_unlock call in its own process (its own lock file
# descriptors), with the test HOME's settings.
lock_lib() {
  bash -c 'source "$1/lib/settings.sh"; source "$1/libexec/ck/common.sh"; shift; "$@"' _ "$TREE" "$@"
}

@test "ck_lock without flock on PATH exits 78 naming flock, and creates no lock" {
  user_setting "state_dir: $BATS_TEST_TMPDIR/state"
  mkdir "$BATS_TEST_TMPDIR/noflock"
  PATH="$BATS_TEST_TMPDIR/noflock" run "$BASH" -c 'source "$1/lib/settings.sh"; source "$1/libexec/ck/common.sh"; ck_lock x' _ "$TREE"
  [ "$status" -eq 78 ]
  [[ $output == *flock* ]]
  [ ! -e "$BATS_TEST_TMPDIR/state/locks" ]
}

@test "ck_lock leaves its descriptor open in the caller and in a child, and ck_unlock closes it" {
  # An `exec 10>>f` inside a redirected group is closed again by bash's own cleanup.
  ck_lib
  local s="$BATS_TEST_TMPDIR/state" fd
  user_setting "state_dir: $s"
  ck_lock reg
  fd=${CK_LOCK_FD[reg]}
  [[ $fd =~ ^[0-9]+$ ]] && [ "$fd" -ge 10 ]
  [ -e "/dev/fd/$fd" ]
  run bash -c '[ -e "/dev/fd/$1" ]' _ "$fd"
  [ "$status" -eq 0 ]
  ck_unlock reg
  [ ! -e "/dev/fd/$fd" ]
}

@test "ck_lock with lock_wait_seconds 0 does not wait: a held lock is 75 at once" {
  ck_lib
  local s="$BATS_TEST_TMPDIR/state" t0
  user_setting "state_dir: $s" "lock_wait_seconds: 0"
  lock_holder x "$BATS_TEST_TMPDIR/ready"
  t0=$SECONDS
  run --separate-stderr ck_lock x
  lock_release
  [ "$status" -eq 75 ]
  ((SECONDS - t0 <= 2))
  [[ $stderr == *"waited 0s"* ]]
}

@test "ck_unlock of another name leaves our lock held; a second lock never reuses the first's descriptor" {
  ck_lib
  local s="$BATS_TEST_TMPDIR/state"
  user_setting "state_dir: $s" "lock_wait_seconds: 1"
  ck_lock a
  ck_unlock b
  run lock_lib ck_lock a
  [ "$status" -eq 75 ]
  ck_lock b
  [ "${CK_LOCK_FD[a]}" != "${CK_LOCK_FD[b]}" ]
  run lock_lib ck_lock a
  [ "$status" -eq 75 ]
  run lock_lib ck_lock b
  [ "$status" -eq 75 ]
  ck_unlock b
  run lock_lib ck_lock a
  [ "$status" -eq 75 ]
  ck_unlock a
  run lock_lib ck_lock a
  [ "$status" -eq 0 ]
}

# The flock invocations ck_lock uses, run against the flock on PATH, so a runner whose flock is a
# different implementation (util-linux, or Homebrew's flock 0.4.0) fails here, loudly. Only the
# short forms both share: -x, -n, -u and -w with whole seconds, on an fd.
@test "the flock on PATH takes, times out and releases with the exact invocations ck_lock uses" {
  command -v flock >/dev/null || { echo "flock is not on PATH"; return 1; }
  local f="$BATS_TEST_TMPDIR/flockfile" t0
  exec 7>>"$f" 8>>"$f"
  # Failures are asserted nonzero, not 1: ck_lock treats any failure as "held" (75) and does not
  # depend on the exact code, which differs between flock implementations.
  flock -x -n 7
  run flock -x -n 8
  [ "$status" -ne 0 ]
  t0=$SECONDS
  run flock -x -w 1 8
  [ "$status" -ne 0 ]
  ((SECONDS - t0 >= 1 && SECONDS - t0 <= 4))
  flock -u 7
  flock -x -n 8
  run flock -x -w 1 7
  [ "$status" -ne 0 ]
  flock -u 8
  flock -x -w 1 7
  flock -u 7
  exec 7>&- 8>&-
}

@test "ck_lock takes a free lock for as long as we hold it; another process waits (75) until ck_unlock" {
  ck_lib
  local s="$BATS_TEST_TMPDIR/state"
  user_setting "state_dir: $s" "lock_wait_seconds: 1"
  ck_lock reg
  [ -e "$s/locks/reg.flock" ]
  run lock_lib ck_lock reg
  [ "$status" -eq 75 ]
  ck_unlock reg
  run lock_lib ck_lock reg
  [ "$status" -eq 0 ]
}

@test "ck_unlock releases only our own lock: a lock held by another process stays held" {
  ck_lib
  local s="$BATS_TEST_TMPDIR/state"
  user_setting "state_dir: $s" "lock_wait_seconds: 1"
  lock_holder x "$BATS_TEST_TMPDIR/ready"
  ck_unlock x
  run lock_lib ck_lock x
  lock_release
  [ "$status" -eq 75 ]
  # a name we never took, and one we took and released, are both quiet no-ops
  run ck_unlock never
  [ "$status" -eq 0 ]
  ck_lock y
  ck_unlock y
  run ck_unlock y
  [ "$status" -eq 0 ]
  run lock_lib ck_lock y
  [ "$status" -eq 0 ]
}

@test "ck_unlock releases the lock even when a child of the holder inherited the descriptor" {
  ck_lib
  local s="$BATS_TEST_TMPDIR/state" kid
  user_setting "state_dir: $s" "lock_wait_seconds: 2"
  # The holder takes the lock, starts a child that checks it inherited the descriptor (it says so in
  # a file) and sleeps, waits for that, then unlocks.
  cat > "$BATS_TEST_TMPDIR/inherit.sh" <<'EOS'
source "$1/lib/settings.sh"
source "$1/libexec/ck/common.sh"
ck_lock x || exit 1
fd=${CK_LOCK_FD[x]}
bash -c 'if [ -e "/dev/fd/$1" ]; then : > "$2"; fi; exec sleep 30' _ "$fd" "$2" >/dev/null 2>&1 3>&- &
echo $! > "$3"
for i in $(seq 100); do [ -e "$2" ] && break; sleep 0.1; done
[ -e "$2" ] || exit 2
ck_unlock x
EOS
  run bash "$BATS_TEST_TMPDIR/inherit.sh" "$TREE" "$BATS_TEST_TMPDIR/child-has-fd" "$BATS_TEST_TMPDIR/kid"
  kid=$(cat "$BATS_TEST_TMPDIR/kid")
  [ "$status" -eq 0 ] || { kill "$kid" 2>/dev/null; return 1; }
  [ -e "$BATS_TEST_TMPDIR/child-has-fd" ]
  run lock_lib ck_lock x
  kill "$kid" 2>/dev/null || true
  [ "$status" -eq 0 ]
}

@test "ck_lock waits for a live holder, then exits 75 naming the lock and the wait" {
  ck_lib
  local s="$BATS_TEST_TMPDIR/state" t0
  user_setting "state_dir: $s" "lock_wait_seconds: 1"
  lock_holder x "$BATS_TEST_TMPDIR/ready"
  t0=$SECONDS
  run --separate-stderr ck_lock x
  lock_release
  [ "$status" -eq 75 ]
  ((SECONDS - t0 >= 1))
  [[ $stderr == *"lock x is held"* && $stderr == *"waited 1s"* ]]
}

@test "ck_lock takes over the lock of a holder that died, within lock_wait_seconds" {
  ck_lib
  local s="$BATS_TEST_TMPDIR/state" t0
  user_setting "state_dir: $s" "lock_wait_seconds: 5"
  lock_holder x "$BATS_TEST_TMPDIR/ready"
  kill -9 "$HOLDER"
  wait "$HOLDER" 2>/dev/null || true
  HOLDER=
  t0=$SECONDS
  run ck_lock x
  [ "$status" -eq 0 ]
  ((SECONDS - t0 <= 5))
}

@test "ck_lock exclusivity does not depend on mkdir or ln: with ones that succeed on an existing target, never two holders" {
  user_setting "state_dir: $BATS_TEST_TMPDIR/state" "lock_wait_seconds: 60"
  local d="$BATS_TEST_TMPDIR/liars" t
  mkdir "$d"
  for t in mkdir ln; do
    # As uutils mkdir did under a race: success when the target is already there.
    printf '#!/bin/sh\nfor a in "$@"; do last=$a; done\nif [ -e "$last" ] || [ -L "$last" ]; then exit 0; fi\nexec "%s" "$@"\n' \
      "$(command -v "$t")" > "$d/$t"
    chmod +x "$d/$t"
  done
  # the stand-ins really are non-exclusive, and really are first on PATH
  PATH="$d:$PATH" mkdir "$d"
  PATH="$d:$PATH" ln -s x "$d/mkdir"
  PATH="$d:$PATH" race_rounds 8 3
}

@test "ck_lock leaves the NAME.lock symlinks, NAME.reap directories and NAME.lock directories of earlier versions alone, and is not stopped by them" {
  # Replaces the symlink/reap tests: "a junk link target counts as dead; a stale reap mutex is cleared;
  # a fresh one waits" and "never reaps a lock it could not read" (the stand-in readlink one).
  ck_lib
  local s="$BATS_TEST_TMPDIR/state" dead
  user_setting "state_dir: $s" "lock_wait_seconds: 1"
  mkdir -p "$s/locks"
  sleep 0 &
  dead=$!
  wait "$dead"
  ln -s "not a pid" "$s/locks/z.lock"
  ln -s "$dead" "$s/locks/y.lock"
  mkdir "$s/locks/y.reap"
  touch -t 202001010000 "$s/locks/y.reap"
  ln -s "$dead" "$s/locks/w.lock"
  mkdir "$s/locks/w.reap"
  mkdir "$s/locks/d.lock"
  local n
  for n in z y w d; do
    run ck_lock "$n"
    [ "$status" -eq 0 ] || { echo "$n gave $status"; return 1; }
    ck_unlock "$n"
  done
  [ "$(readlink "$s/locks/z.lock")" = "not a pid" ]
  [ "$(readlink "$s/locks/y.lock")" = "$dead" ]
  [ -d "$s/locks/y.reap" ] && [ -d "$s/locks/w.reap" ]
  [ "$(readlink "$s/locks/w.lock")" = "$dead" ]
  [ -d "$s/locks/d.lock" ] && [ ! -L "$s/locks/d.lock" ]
}

# race_evidence ROUND LABEL: what a failed round needs to be read afterwards: pid_max if the host has one, the kernel, the locks directory
# (link targets included), the race log and every worker's own trace.
race_evidence() {
  local f
  echo "== $2"
  echo "pid_max: $(cat /proc/sys/kernel/pid_max 2>/dev/null || echo none)"
  echo "uname: $(uname -sr)"
  echo "== ls -l locks/"
  ls -l "$BATS_TEST_TMPDIR/state/locks" 2>&1 || true
  echo "== race log, round $1"
  cat "$BATS_TEST_TMPDIR/race.log"
  for f in "$BATS_TEST_TMPDIR"/trace."$1".*; do
    [[ -e $f ]] || continue
    echo "== trace $f"
    cat "$f"
  done
}

# race_rounds N ROUNDS: N background workers take the lock x per round, log "in PID"/"out PID"
# around a critical section, and either unlock or crash holding it (so the next round starts on a
# dead holder's lock). Each worker writes its own xtrace to trace.ROUND.INDEX, with $BASHPID and the
# time in every line. Fails if a round shows two holders at once, or a worker never got the lock.
# Rounds 3 and 6 unlock and every other round crashes, so rounds 2, 3, 5 and 6 start on a dead
# holder's lock, left by the round before; rounds 1 and 4 start clean.
race_rounds() {
  local log="$BATS_TEST_TMPDIR/race.log" round n=$1 i mode rc
  cat > "$BATS_TEST_TMPDIR/worker.sh" <<'EOS'
# worker.sh TREE LOG MODE TRACE
source "$1/lib/settings.sh"
source "$1/libexec/ck/common.sh"
exec 8> "$4"
BASH_XTRACEFD=8
PS4='+ $BASHPID ${EPOCHREALTIME:-$SECONDS} '
set -x
ck_lock x || exit 1
echo "in $$" >> "$2"
sleep 0.05
echo "out $$" >> "$2"
# "crash" leaves the lock for the kernel to drop when the process ends
[[ $3 == crash ]] || ck_unlock x
exit 0
EOS
  for ((round = 1; round <= $2; round++)); do
    : > "$log"
    mode=clean
    ((round % 3 == 0)) || mode=crash
    pids=()
    for ((i = 0; i < n; i++)); do
      bash "$BATS_TEST_TMPDIR/worker.sh" "$TREE" "$log" "$mode" "$BATS_TEST_TMPDIR/trace.$round.$i" &
      pids+=($!)
    done
    for ((i = 0; i < n; i++)); do
      rc=0
      wait "${pids[i]}" || rc=$?
      [ "$rc" -eq 0 ] || { race_evidence "$round" "round $round ($mode): a worker ended in $rc"; return 1; }
    done
    [ "$(grep -c '^in ' "$log")" -eq "$n" ] \
      || { race_evidence "$round" "round $round ($mode): not every worker got the lock"; return 1; }
    awk '/^in /{ if (held) bad = 1; held = 1 } /^out /{ held = 0 } END { exit bad }' "$log" \
      || { race_evidence "$round" "round $round ($mode): two holders at once"; return 1; }
  done
}

@test "ck_lock under a race: never two holders at once, with dead holders to take over" {
  user_setting "state_dir: $BATS_TEST_TMPDIR/state" "lock_wait_seconds: 60"
  race_rounds 8 6
}

@test "ck_lock under a race with a slow flock (a delay before every lock and unlock call)" {
  user_setting "state_dir: $BATS_TEST_TMPDIR/state" "lock_wait_seconds: 60"
  mkdir "$BATS_TEST_TMPDIR/slowflock"
  printf '#!/bin/sh\nsleep 0.15\nexec "%s" "$@"\n' "$(command -v flock)" > "$BATS_TEST_TMPDIR/slowflock/flock"
  chmod +x "$BATS_TEST_TMPDIR/slowflock/flock"
  PATH="$BATS_TEST_TMPDIR/slowflock:$PATH" race_rounds 12 4
}

@test "ck_state_dir stops when the state_dir read fails, and creates nothing under the default state dir" {
  ck_lib
  user_setting "state_dir: $BATS_TEST_TMPDIR/state"
  fail_awk state_dir
  PATH="$BATS_TEST_TMPDIR/failawk:$PATH" run ck_state_dir
  [ "$status" -eq 1 ]
  [[ $output == *"cannot read the state_dir setting"* ]]
  [ ! -e "$HOME/.local/state/crewkit" ]
  [ ! -e "$BATS_TEST_TMPDIR/state" ]
}

@test "ck_lock stops when the state_dir read fails, and creates no lock under the default state dir" {
  ck_lib
  user_setting "state_dir: $BATS_TEST_TMPDIR/state" "lock_wait_seconds: 5"
  fail_awk state_dir
  PATH="$BATS_TEST_TMPDIR/failawk:$PATH" run ck_lock x
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.local/state/crewkit" ]
  [ ! -e "$BATS_TEST_TMPDIR/state/locks/x.flock" ]
}

@test "ck_lock stops when the lock_wait_seconds read fails, and takes no lock" {
  ck_lib
  user_setting "state_dir: $BATS_TEST_TMPDIR/state" "lock_wait_seconds: 5"
  fail_awk lock_wait_seconds
  PATH="$BATS_TEST_TMPDIR/failawk:$PATH" run ck_lock x
  [ "$status" -eq 1 ]
  [[ $output == *"cannot read the lock_wait_seconds setting"* ]]
  [ ! -e "$BATS_TEST_TMPDIR/state/locks/x.flock" ]
  [ ! -e "$HOME/.local/state/crewkit" ]
}

@test "ck_stat_start finds field 22 whatever the command name holds" {
  ck_lib
  local rest='S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 424242 20 21 22 23 24'
  run ck_stat_start "1234 (a) (b c) $rest"
  [ "$status" -eq 0 ]
  [ "$output" = 424242 ]
  run ck_stat_start $'1234 (a\nb) '"$rest"
  [ "$status" -eq 0 ]
  [ "$output" = 424242 ]
  run ck_stat_start $'1234 (cat) '"$rest"$'\n'
  [ "$status" -eq 0 ]
  [ "$output" = 424242 ]
  # Truncated: 19 fields after the last ")" instead of 20 or more.
  run ck_stat_start '1234 (a) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18'
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "ck_lock refuses a directory at the lock file path and creates nothing inside it" {
  ck_lib
  local s="$BATS_TEST_TMPDIR/state"
  user_setting "state_dir: $s"
  mkdir -p "$s/locks/x.flock"
  run ck_lock x
  [ "$status" -ne 0 ]
  [[ $output == *"$s/locks/x.flock"* ]]
  [ -z "$(ls -A "$s/locks/x.flock")" ]
}

@test "ck_lock refuses a symlink at the lock file path and never opens what it points to" {
  ck_lib
  local s="$BATS_TEST_TMPDIR/state"
  user_setting "state_dir: $s" "lock_wait_seconds: 2"
  mkdir -p "$s/locks/target"
  ln -s target "$s/locks/x.flock"
  run ck_lock x
  [ "$status" -ne 0 ]
  [ -z "$(ls -A "$s/locks/target")" ]
  ln -s "$BATS_TEST_TMPDIR/victim" "$s/locks/v.flock"
  run ck_lock v
  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/victim" ]
}

@test "ck_lock refuses anything at the lock file path that is not a regular file, and a FIFO does not hang it" {
  ck_lib
  local s="$BATS_TEST_TMPDIR/state"
  user_setting "state_dir: $s" "lock_wait_seconds: 1"
  mkdir -p "$s/locks"
  mkfifo "$s/locks/x.flock"
  # a time limit of its own: opening a FIFO for append blocks for ever
  run timeout 10 bash -c 'source "$1/lib/settings.sh"; source "$1/libexec/ck/common.sh"; ck_lock x' _ "$TREE"
  [ "$status" -eq 78 ] || { echo "status $status (124 = it hung)"; return 1; }
  [[ $output == *"$s/locks/x.flock"* ]]
}

@test "ck_lock makes the locks directory mode 700 when it creates it, and leaves an existing one alone" {
  umask 022   # under 077 mkdir -p already gives 700, and the chmod would not be tested
  ck_lib
  local s="$BATS_TEST_TMPDIR/state"
  user_setting "state_dir: $s"
  ck_lock a
  [ "$(stat -c %a "$s/locks" 2>/dev/null || stat -f %Lp "$s/locks")" = 700 ]
  ck_unlock a
  chmod 755 "$s/locks"
  ck_lock a
  [ "$(stat -c %a "$s/locks" 2>/dev/null || stat -f %Lp "$s/locks")" = 755 ]
  ck_unlock a
}

@test "ck_unlock checks its name like ck_lock (64), and a lock taken over from a dead holder is quiet" {
  ck_lib
  local s="$BATS_TEST_TMPDIR/state"
  user_setting "state_dir: $s" "lock_wait_seconds: 5"
  run ck_unlock ../../foo
  [ "$status" -eq 64 ]
  lock_holder q "$BATS_TEST_TMPDIR/ready"
  kill -9 "$HOLDER"
  wait "$HOLDER" 2>/dev/null || true
  HOLDER=
  run --separate-stderr ck_lock q
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

@test "ck_lock with an unusable state_dir stops, and creates nothing at /locks or in the cwd" {
  ck_lib
  cd "$BATS_TEST_TMPDIR"
  user_setting "state_dir: rel/dir"
  run ck_lock x
  [ "$status" -eq 78 ]
  run ck_unlock x
  [ "$status" -eq 78 ]
  [ ! -e locks ] && [ ! -e rel ] && [ ! -e /locks ]
  : > "$BATS_TEST_TMPDIR/afile"
  user_setting "state_dir: $BATS_TEST_TMPDIR/afile"
  run ck_lock x
  [ "$status" -ne 0 ]
  [ ! -e locks ] && [ ! -e /locks ] && [ -f "$BATS_TEST_TMPDIR/afile" ]
}

@test "ck_lock refuses a name that is not a plain word (64)" {
  ck_lib
  user_setting "state_dir: $BATS_TEST_TMPDIR/state"
  local n
  for n in ../x a/b '' .hidden 'a b'; do
    run ck_lock "$n"
    [ "$status" -eq 64 ] || { echo "lock '$n' gave $status"; return 1; }
  done
  # a refused name creates nothing: no state directory, no locks directory
  [ ! -e "$BATS_TEST_TMPDIR/state" ] && [ ! -e "$HOME/.local/state/crewkit" ]
}

@test "ck_name_ok takes codenames only" {
  ck_lib
  local n
  for n in a laptop homebox clientspoke a1 a-b x0123456789012345678901234567890; do
    ck_name_ok "$n" || { echo "refused $n"; return 1; }
  done
  for n in '' 1a -a A a_b 'a b' a.b a/b x01234567890123456789012345678901 'a
b'; do
    ! ck_name_ok "$n" || { echo "accepted '$n'"; return 1; }
  done
}

@test "ck_label_ok takes KEY=VALUE with a dot-free key (herdr rejects dotted keys)" {
  ck_lib
  local n
  for n in role=lead project=crewkit a_b=x.y:z-1 k=A; do
    ck_label_ok "$n" || { echo "refused $n"; return 1; }
  done
  for n in a.b=x role= =x role 'role=a b' 'role=a/b' Role=x 1a=x 'role=x;y' "role=$(printf 'x%.0s' {1..65})" 'ro
le=x'; do
    ! ck_label_ok "$n" || { echo "accepted '$n'"; return 1; }
  done
}

@test "ck_owner_steps_done returns 3 with steps, 0 without" {
  ck_lib
  run ck_owner_steps_done
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  ck_owner_step "run: tailscale up"
  ck_owner_step "trust the folder: claude"
  local rc=0 out
  out=$(ck_owner_steps_done) || rc=$?
  [ "$rc" -eq 3 ]
  [ "${out%%$'\n'*}" = "Owner-only steps (crewkit never runs these):" ]
  [[ $out == *$'\n'"  1. run: tailscale up"* ]]
  [[ $out == *$'\n'"  2. trust the folder: claude" ]]
}

@test "sourcing common.sh under an old bash exits 78 before it defines anything" {
  CK_BASH_VERSION=3.2 run bash -c 'source "$1/lib/settings.sh"; source "$1/libexec/ck/common.sh"; echo defined' _ "$TREE"
  [ "$status" -eq 78 ]
  none -q defined <<<"$output"
}

@test "ck_excl: the first caller wins, the second loses, and a directory or a file in the way is refused" {
  source "$BATS_TEST_DIRNAME/../lib/lock.sh"
  local p=$BATS_TEST_TMPDIR/e
  ck_excl "$p"
  [ -f "$p" ]
  run ck_excl "$p"
  [ "$status" -eq 1 ]
  rm -f "$p"
  mkdir "$p"
  run ck_excl "$p"
  [ "$status" -eq 1 ]
}

@test "ck_excl: a symlink at the path is refused, even one to a file that opens without O_EXCL" {
  source "$BATS_TEST_DIRNAME/../lib/lock.sh"
  ln -s /dev/null "$BATS_TEST_TMPDIR/l"
  run ck_excl "$BATS_TEST_TMPDIR/l"
  [ "$status" -eq 1 ]
}
