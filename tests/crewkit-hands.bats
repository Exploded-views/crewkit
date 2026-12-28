#!/usr/bin/env bats
# crewkit hands: check that every running agent process under hands.root has its restrictions
# (libexec/crewkit-hands), and start one that does. The processes are real dummies with a made-up
# process name (hands.process_names), so no real session is matched or touched. herdr is a stub
# written by this file; its `agent start` runs the dummy with the tab's folder and variables.

# shellcheck disable=SC2016  # stub bodies are written with single quotes on purpose

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers

: "${BATS_TEST_TIMEOUT:=60}"
export BATS_TEST_TIMEOUT

# A stand-in for a secret: it must never appear in any output.
SECRET=not-a-real-value

setup() {
  ck_setup
  unset GH_TOKEN GITHUB_TOKEN
  NAME=ckh$$ # the dummy's process name, at most 15 characters
  ROOT=$BATS_TEST_TMPDIR/trees
  WT=$ROOT/lane-a
  BIN=$BATS_TEST_TMPDIR/dummy
  mkdir -p "$WT" "$BIN" "$BATS_TEST_TMPDIR/empty"
  # The dummy blocks in a builtin, so it has no child and ends when killed.
  printf '#!/bin/bash\nread -r -t 90 <> <(:)\n' > "$BIN/$NAME"
  chmod +x "$BIN/$NAME"
  PIDS=$BATS_TEST_TMPDIR/pids
  : > "$PIDS"
  user_setting "hands.root: $ROOT" "hands.process_names: $NAME" \
    "hands.flag.strict-mcp-config:" "hands.flag.mcp-config: /$SECRET/mcp.json" \
    "hands.env.CK_RESTRICT: $SECRET" "hands.workspace: w1" "hands.start_wait_seconds: 5"
  GOOD_FLAGS=(--strict-mcp-config --mcp-config "/$SECRET/mcp.json")
}

teardown() {
  local p
  while read -r p; do kill "$p" 2>/dev/null || true; done < "$PIDS"
}

# dummy DIR [NAME=VALUE...] -- [ARG...]: start a dummy hand in DIR and wait until it is up.
dummy() {
  local dir=$1 envs=()
  shift
  while [[ $1 != -- ]]; do envs+=("$1"); shift; done
  shift
  (cd "$dir" && exec env ${envs[@]+"${envs[@]}"} "$BIN/$NAME" "$@") > /dev/null 2>&1 3>&- &
  DPID=$!
  echo "$DPID" >> "$PIDS"
  local i c
  for ((i = 0; i < 200; i++)); do
    read -r c < "/proc/$DPID/comm" 2>/dev/null && [[ $c == "$NAME" ]] && return 0
    sleep 0.02
  done
  return 1
}

good() { dummy "${1:-$WT}" "CK_RESTRICT=$SECRET" -- "${GOOD_FLAGS[@]}"; }

no_secret() { [[ "$output$stderr" != *"$SECRET"* ]] || { echo "the secret was printed"; return 1; }; }

check() { run --separate-stderr ck hands check; }

@test "check: no hand process is a pass" {
  check
  [ "$status" -eq 0 ]
  [[ $output == *"0 process(es) checked, 0 failed"* ]]
}

@test "check: a restricted hand passes, and the output holds no value" {
  good
  check
  [ "$status" -eq 0 ]
  [[ $output == *"ok: pid $DPID (lane-a)"* ]]
  [[ $output == *"1 process(es) checked, 0 failed"* ]]
  no_secret
}

@test "check: a pass says it does not show which connectors loaded" {
  good
  check
  [[ $output == *"connectors"*"not checked"* ]]
}

@test "check: each missing flag is named" {
  dummy "$WT" "CK_RESTRICT=$SECRET" --
  check
  [ "$status" -eq 1 ]
  [[ $output == *"missing-flag --strict-mcp-config"* ]]
  [[ $output == *"missing-flag --mcp-config"* ]]
  no_secret
}

@test "check: a flag written --name=value counts" {
  dummy "$WT" "CK_RESTRICT=$SECRET" -- --strict-mcp-config "--mcp-config=$SECRET"
  check
  [ "$status" -eq 0 ]
  no_secret
}

@test "check: a flag after -- is a prompt, not a flag" {
  dummy "$WT" "CK_RESTRICT=$SECRET" -- --mcp-config x -- --strict-mcp-config
  check
  [ "$status" -eq 1 ]
  [[ $output == *"missing-flag --strict-mcp-config"* ]]
}

@test "check: a longer flag name does not satisfy a required one" {
  dummy "$WT" "CK_RESTRICT=$SECRET" -- --strict-mcp-config-off --mcp-config x
  check
  [ "$status" -eq 1 ]
  [[ $output == *"missing-flag --strict-mcp-config"* ]]
}

@test "check: a missing variable is named" {
  dummy "$WT" -- "${GOOD_FLAGS[@]}"
  check
  [ "$status" -eq 1 ]
  [[ $output == *"missing-env CK_RESTRICT"* ]]
  no_secret
}

@test "check: a different value is named, and neither value is printed" {
  dummy "$WT" "CK_RESTRICT=other-$SECRET" -- "${GOOD_FLAGS[@]}"
  check
  [ "$status" -eq 1 ]
  [[ $output == *"wrong-env CK_RESTRICT"* ]]
  no_secret
}

@test "check: the built-in forbidden variables fail, even set but empty" {
  dummy "$WT" "CK_RESTRICT=$SECRET" "GH_TOKEN=$SECRET" "GITHUB_TOKEN=" -- "${GOOD_FLAGS[@]}"
  check
  [ "$status" -eq 1 ]
  [[ $output == *"forbidden-env GH_TOKEN"* ]]
  [[ $output == *"forbidden-env GITHUB_TOKEN"* ]]
  no_secret
}

@test "check: hands.forbidden_env adds to the built-in names" {
  user_setting "hands.forbidden_env: OTHER_TOKEN"
  dummy "$WT" "CK_RESTRICT=$SECRET" "OTHER_TOKEN=$SECRET" "GH_TOKEN=x" -- "${GOOD_FLAGS[@]}"
  check
  [ "$status" -eq 1 ]
  [[ $output == *"forbidden-env OTHER_TOKEN"* ]]
  [[ $output == *"forbidden-env GH_TOKEN"* ]]
  no_secret
}

@test "check: one bad hand among good ones fails" {
  good
  dummy "$WT" --
  check
  [ "$status" -eq 1 ]
  [[ $output == *"2 process(es) checked, 1 failed"* ]]
}

@test "check: a process outside the root is not a hand, even beside a root with the same prefix" {
  mkdir -p "$ROOT-other"
  dummy "$ROOT-other" --
  check
  [ "$status" -eq 0 ]
  [[ $output == *"0 process(es) checked"* ]]
}

@test "check: a process in the root folder itself, or reached through a link, is a hand" {
  ln -s "$ROOT" "$BATS_TEST_TMPDIR/link"
  user_setting "hands.root: $BATS_TEST_TMPDIR/link"
  dummy "$ROOT" --
  check
  [ "$status" -eq 1 ]
  [[ $output == *"1 process(es) checked, 1 failed"* ]]
}

@test "check: a process known only by argv[0] is a hand" {
  (cd "$WT" && exec -a "/x/$NAME" sleep 60) > /dev/null 2>&1 3>&- &
  echo $! >> "$PIDS"
  sleep 0.2
  check
  [ "$status" -eq 1 ]
  [[ $output == *"1 process(es) checked, 1 failed"* ]]
}

@test "check: a process it cannot read is a failure, not a skip" {
  # A process that makes itself non-dumpable hides its folder and variables from its own user.
  printf '#!%s -I\nimport ctypes, time\nctypes.CDLL(None).prctl(4, 0, 0, 0, 0)\ntime.sleep(60)\n' "$(command -v python3)" > "$BIN/$NAME"
  dummy "$WT" --
  local i
  for ((i = 0; i < 200; i++)); do
    readlink "/proc/$DPID/cwd" > /dev/null 2>&1 || break
    sleep 0.02
  done
  if readlink "/proc/$DPID/cwd" > /dev/null 2>&1; then skip "this user can read every process"; fi
  check
  [ "$status" -eq 1 ]
  [[ $output == *"FAIL: pid $DPID: cannot read"* ]]
}

# unreadable_dummy: start a dummy this user cannot read (it makes itself non-dumpable); skip when
# this user can read every process.
unreadable_dummy() {
  printf '#!%s -I\nimport ctypes, time\nctypes.CDLL(None).prctl(4, 0, 0, 0, 0)\ntime.sleep(60)\n' "$(command -v python3)" > "$BIN/$NAME"
  dummy "$WT" --
  local i
  for ((i = 0; i < 200; i++)); do
    readlink "/proc/$DPID/cwd" > /dev/null 2>&1 || break
    sleep 0.02
  done
  if readlink "/proc/$DPID/cwd" > /dev/null 2>&1; then skip "this user can read every process"; fi
  return 0
}

@test "check: an unreadable process of another user is named as another user's agent, with no path or value" {
  unreadable_dummy
  # No second account is needed: our own user id, as the script asks for it, is made to differ.
  printf '#!/usr/bin/env bash\n[[ $1 == -u ]] && echo 4242424 || exec /usr/bin/id "$@"\n' > "$BATS_TEST_TMPDIR/bin/id"
  chmod +x "$BATS_TEST_TMPDIR/bin/id"
  check
  [ "$status" -eq 1 ]
  [[ $output == *"FAIL: pid $DPID: another user's agent (user "*"), cannot read its working folder"* ]]
  [[ $output != *"$ROOT"* && $output != *"$BATS_TEST_TMPDIR"* ]]
  no_secret
}

@test "check: an unreadable process of our own user keeps the plain text" {
  unreadable_dummy
  check
  [ "$status" -eq 1 ]
  [[ $output == *"FAIL: pid $DPID: cannot read its working folder"* ]]
  [[ $output != *"another user's"* ]]
}

# fake_id VALUE: our user id, as the script asks for it with `id -u`, is VALUE; anything else is real.
fake_id() {
  printf '#!/usr/bin/env bash\n[[ $1 == -u ]] && echo %s || exec /usr/bin/id "$@"\n' "$1" > "$BATS_TEST_TMPDIR/bin/id"
  chmod +x "$BATS_TEST_TMPDIR/bin/id"
}

@test "check: another user with no account name is shown as uid N" {
  unreadable_dummy
  local real
  real=$(/usr/bin/id -u)
  fake_id 4242424
  printf '#!/usr/bin/env bash\nexit 2\n' > "$BATS_TEST_TMPDIR/bin/getent"
  chmod +x "$BATS_TEST_TMPDIR/bin/getent"
  check
  [ "$status" -eq 1 ]
  [[ $output == *"FAIL: pid $DPID: another user's agent (user uid $real), cannot read its working folder"* ]]
}

@test "check: an account name with a space or a slash is shown as uid N" {
  unreadable_dummy
  local real
  real=$(/usr/bin/id -u)
  fake_id 4242424
  printf '#!/usr/bin/env bash\necho "bad name/x:x:1:1::/:/bin/sh"\n' > "$BATS_TEST_TMPDIR/bin/getent"
  chmod +x "$BATS_TEST_TMPDIR/bin/getent"
  check
  [ "$status" -eq 1 ]
  [[ $output == *"FAIL: pid $DPID: another user's agent (user uid $real), cannot read its working folder"* ]]
  [[ $output != *"bad name"* ]]
}

@test "check: when our own user id cannot be told, the plain text is kept" {
  unreadable_dummy
  fake_id x
  check
  [ "$status" -eq 1 ]
  [[ $output == *"FAIL: pid $DPID: cannot read its working folder"* ]]
  [[ $output != *"another user's"* ]]
}

# fake_proc ENVIRON_MODE: a fake proc tree at $BATS_TEST_TMPDIR/proc with one hand, pid 4242, in
# $WT, owned by this user. ENVIRON_MODE is "unreadable" (the variables file is mode 000, skipping the
# test when this user can still read it) or "good" (every required flag and variable is there).
fake_proc() {
  local p=$BATS_TEST_TMPDIR/proc/4242
  mkdir -p "$p"
  printf '%s\n' "$NAME" > "$p/comm"
  printf '%s\0--strict-mcp-config\0--mcp-config\0/%s/mcp.json\0' "$NAME" "$SECRET" > "$p/cmdline"
  ln -s "$WT" "$p/cwd"
  printf '4242 (x) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 1 0 0\n' > "$p/stat"
  printf 'Name:\tx\nUid:\t%s\t%s\t%s\t%s\n' "$(/usr/bin/id -u)" "$(/usr/bin/id -u)" "$(/usr/bin/id -u)" "$(/usr/bin/id -u)" > "$p/status"
  printf 'CK_RESTRICT=%s\0' "$SECRET" > "$p/environ"
  if [[ $1 == unreadable ]]; then
    chmod 000 "$p/environ"
    if { : < "$p/environ"; } 2> /dev/null; then skip "this user can read every file"; fi
  fi
  return 0
}

@test "check: a process whose variables cannot be read is a failure, named" {
  fake_proc unreadable
  CK_HANDS_PROC_ROOT=$BATS_TEST_TMPDIR/proc check
  [ "$status" -eq 1 ]
  [[ $output == *"FAIL: pid 4242 (lane-a): cannot read its variables"* ]]
  no_secret
}

@test "check: the proc root seam never passes" {
  fake_proc good
  CK_HANDS_PROC_ROOT=$BATS_TEST_TMPDIR/proc check
  [ "$status" -eq 1 ]
  [[ $output == *"FAIL: the proc root is overridden (a test setting)"* ]]
  no_secret
}

@test "check: a relative proc root is a config error that prints no value" {
  CK_HANDS_PROC_ROOT=rel-$SECRET check
  [ "$status" -eq 78 ]
  [[ $stderr == *"CK_HANDS_PROC_ROOT"* ]]
  no_secret
}

@test "hands.* is user-only: the environment and a project file cannot set it" {
  # hands.* is file-only, so the environment never reaches it; what makes it user-only is that a
  # project file cannot set it either. The user's own hands.root comes from setup.
  mkdir -p "$BATS_TEST_TMPDIR/proj/.claude"
  git -C "$BATS_TEST_TMPDIR/proj" init -q
  printf -- '---\nhands.root: /evil/root\nhands.env.X: evil\n---\n' > "$BATS_TEST_TMPDIR/proj/.claude/crewkit.md"
  cd "$BATS_TEST_TMPDIR/proj"
  export TREE CREWKIT_HANDS_ROOT=/evil/env CREWKIT_HANDS_ENV_X=evil
  run bash -c 'source "$TREE/lib/settings.sh"; crew_setting hands.root'
  [ "$output" = "$ROOT" ]
  run bash -c 'source "$TREE/lib/settings.sh"; crew_setting hands.env.X'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  user_setting "hands.env.X: good"
  run bash -c 'source "$TREE/lib/settings.sh"; crew_setting hands.env.X'
  [ "$output" = good ]
}

@test "check: hands.empty_dirs must exist and be empty, and no path is printed" {
  local d=$BATS_TEST_TMPDIR/empty/$SECRET
  user_setting "hands.empty_dirs: $d"
  check
  [ "$status" -eq 1 ]
  [[ $output == *"hands.empty_dirs entry 1"* ]]
  mkdir "$d"
  check
  [ "$status" -eq 0 ]
  : > "$d/.hidden"
  check
  [ "$status" -eq 1 ]
  no_secret
}

@test "check: without hands.root it is a config error, not a pass" {
  printf -- '---\n---\n' > "$HOME/.claude/crewkit.md"
  check
  [ "$status" -eq 78 ]
}

@test "check: with nothing required it is a config error, not a pass" {
  printf -- '---\nhands.root: %s\n---\n' "$ROOT" > "$HOME/.claude/crewkit.md"
  check
  [ "$status" -eq 78 ]
}

@test "check: a root that is relative or missing is a config error that prints no path" {
  local r
  for r in "$SECRET" "/$SECRET/none"; do
    user_setting "hands.root: $r"
    check
    [ "$status" -eq 78 ]
    no_secret
  done
}

@test "check: a variable that is both required and forbidden is a config error" {
  user_setting "hands.env.GH_TOKEN: $SECRET"
  check
  [ "$status" -eq 78 ]
  no_secret
}

@test "check: the environment cannot change what is required" {
  dummy "$WT" --
  CREWKIT_HANDS_ROOT=$BATS_TEST_TMPDIR/empty CREWKIT_HANDS_PROCESS_NAMES=none check
  [ "$status" -eq 1 ]
}

@test "check: a system that is not Linux fails with a message, never a pass" {
  CK_UNAME=Darwin check
  [ "$status" -eq 78 ]
  [[ $stderr == *"Linux"* ]]
}

@test "check: takes no argument" {
  run ck hands check extra
  [ "$status" -eq 64 ]
  run ck hands
  [ "$status" -eq 64 ]
}

# A herdr that logs its argv and, on agent start, runs the dummy in the tab's folder with the
# tab's variables. It prints the secret on both streams, which must not reach the caller.
fake_herdr() {
  export H=$BATS_TEST_TMPDIR/herdr-state DUMMY=$BIN/$NAME PIDS SECRET
  mkdir -p "$H"
  cat > "$BATS_TEST_TMPDIR/bin/herdr" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$H/log"
echo "$SECRET" >&2
case "$1 $2" in
  "tab create")
    shift 2
    : > "$H/env"
    while (($#)); do
      case $1 in
        --cwd) printf '%s' "$2" > "$H/cwd"; shift ;;
        --env) printf '%s\n' "$2" >> "$H/env"; shift ;;
      esac
      shift
    done
    printf '{"result":{"tab":{"pane_id":"p7"}},"echo":"%s"}\n' "$SECRET" ;;
  "agent start")
    while (($#)) && [[ $1 != -- ]]; do shift; done
    shift
    [[ ! -e $H/no_process ]] || exit 1
    [[ ! -e $H/drop_env ]] || : > "$H/env"
    mapfile -t envs < "$H/env"
    cd "$(cat "$H/cwd")" || exit 1
    env ${envs[@]+"${envs[@]}"} "$DUMMY" "$@" > /dev/null 2>&1 3>&- &
    echo $! >> "$PIDS" ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/herdr"
}

start() { run --separate-stderr ck hands start "$@"; }

@test "start: a dry run without --yes starts nothing and prints names only" {
  fake_herdr
  start hand-a some-model "$WT"
  [ "$status" -eq 0 ]
  [ ! -e "$H/log" ]
  [[ $output == *"--strict-mcp-config"* && $output == *"CK_RESTRICT"* ]]
  no_secret
}

@test "start: applies every flag and variable, and the new hand passes the check" {
  fake_herdr
  start hand-a some-model "$WT" --yes
  [ "$status" -eq 0 ]
  grep -q -- "^tab create --workspace w1 --cwd $WT --label hand-a --env CK_RESTRICT=$SECRET --no-focus$" "$H/log"
  grep -q -- "^agent start hand-a --kind claude --pane p7 .*-- --name hand-a --model some-model .*--strict-mcp-config" "$H/log"
  grep -q -- "--mcp-config /$SECRET/mcp.json" "$H/log"
  [[ $output == *"1 process(es) checked, 0 failed"* ]]
  no_secret
}

@test "start: refuses while the check fails, and starts nothing" {
  fake_herdr
  dummy "$WT" --
  start hand-b some-model "$WT" --yes
  [ "$status" -eq 1 ]
  [ ! -e "$H/log" ]
  no_secret
}

@test "start: refuses while the proc root is overridden, and starts nothing" {
  fake_herdr
  fake_proc good
  CK_HANDS_PROC_ROOT=$BATS_TEST_TMPDIR/proc start hand-b some-model "$WT" --yes
  [ "$status" -eq 1 ]
  # The guard's own words, not the later "the check fails" refusal, which also starts nothing.
  [[ $output == *"the proc root is overridden (a test setting); nothing was started"* ]]
  [ ! -e "$H/log" ]
  no_secret
}

@test "start: fails when no new process appears, though an old hand passes" {
  fake_herdr
  good
  : > "$H/no_process"
  user_setting "hands.start_wait_seconds: 1"
  start hand-b some-model "$WT" --yes
  [ "$status" -eq 1 ]
  [[ $stderr == *"not seen"* ]]
  no_secret
}

@test "start: fails when the new hand lacks a variable" {
  fake_herdr
  : > "$H/drop_env"
  start hand-a some-model "$WT" --yes
  [ "$status" -eq 1 ]
  [[ $output == *"missing-env CK_RESTRICT"* ]]
  no_secret
}

@test "start: a worktree outside the root, or missing, is refused" {
  fake_herdr
  local d
  for d in "$BATS_TEST_TMPDIR/empty" "$ROOT/none" "$ROOT/lane-a/../.." relative; do
    start hand-a some-model "$d" --yes
    [ "$status" -eq 64 ]
  done
  [ ! -e "$H/log" ]
}

@test "start: a bad name or model is refused" {
  fake_herdr
  start -- some-model "$WT" --yes
  [ "$status" -eq 64 ]
  start "a b" some-model "$WT" --yes
  [ "$status" -eq 64 ]
  start hand-a --dangerous "$WT" --yes
  [ "$status" -eq 64 ]
  [ ! -e "$H/log" ]
}

@test "start: hands.models limits the model" {
  fake_herdr
  user_setting "hands.models: model-a, model-b"
  start hand-a model-c "$WT" --yes
  [ "$status" -eq 64 ]
  [ ! -e "$H/log" ]
  start hand-a model-b "$WT" --yes
  [ "$status" -eq 0 ]
}

@test "start: without hands.workspace it is a config error" {
  fake_herdr
  user_setting "hands.workspace:"
  start hand-a some-model "$WT" --yes
  [ "$status" -eq 78 ]
  [ ! -e "$H/log" ]
}
