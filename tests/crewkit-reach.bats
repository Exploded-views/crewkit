#!/usr/bin/env bats
# libexec/ck/reach.sh: ck_reach_report, the hub's pull of a node's report over the node's own
# report key. ssh is the stub of tests/crewkit-helpers.bash: it logs each call's argv in
# $PSTUB/ssh.log and answers from a fake host. Nothing here connects anywhere.

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers

NID=n-aaaaaaaaaa

setup() {
  ck_setup
  SD="$BATS_TEST_TMPDIR/state"
  KEY="$SD/registry/keys/$NID"
  fake_host homebox Linux arm64
  user_setting "state_dir: \"$SD\"" 'nodes.homebox.host: "homebox"' "nodes.homebox.node_id: $NID"
}

# rr ARGS...: run a reach function in a new bash.
rr() {
  bash -c 'source "$1/lib/settings.sh"; source "$1/libexec/ck/common.sh"; source "$1/libexec/ck/reach.sh"; shift; "$@"' _ "$TREE" "$@"
}

# mkkey: the node's report key on the hub (private and public half).
mkkey() {
  mkdir -p "${KEY%/*}"
  ssh-keygen -q -t ed25519 -N '' -C test -f "$KEY"
}

# authorize REPLY: the fake node accepts that key and answers with REPLY whatever is asked.
authorize() {
  printf '%s\n' "$1" > "$PSTUB/hosts/homebox/reply"
  printf 'command="cat reply" %s\n' "$(cut -d' ' -f1,2 "$KEY.pub")" > "$PSTUB/hosts/homebox/.ssh/authorized_keys"
}

@test "ssh gets exactly the documented argv, in order" {
  mkkey
  authorize "{\"node_id\":\"$NID\"}"
  run rr ck_reach_report homebox
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$PSTUB/ssh.log" | tr -d ' ')" -eq 1 ]
  [ "$(cat "$PSTUB/ssh.log")" = "-i $KEY -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 -T -- homebox report" ]
}

@test "the timeout comes from registry.report_timeout_seconds" {
  mkkey
  authorize '{}'
  user_setting 'registry.report_timeout_seconds: 25'
  run rr ck_reach_report homebox
  [ "$status" -eq 0 ]
  [[ $(cat "$PSTUB/ssh.log") == *" -o ConnectTimeout=25 -T -- "* ]]
}

@test "the timeout bounds 1 and 3600 are accepted" {
  mkkey
  authorize '{}'
  local v
  for v in 1 3600; do
    user_setting "registry.report_timeout_seconds: $v"
    run rr ck_reach_report homebox
    [ "$status" -eq 0 ]
    [[ $(tail -n 1 "$PSTUB/ssh.log") == *" -o ConnectTimeout=$v -T -- "* ]]
  done
}

@test "the default timeout is 10" {
  mkkey
  authorize '{}'
  run rr ck_reach_report homebox
  [ "$status" -eq 0 ]
  [[ $(cat "$PSTUB/ssh.log") == *" -o ConnectTimeout=10 -T -- "* ]]
}

@test "a timeout that is not a whole number from 1 to 3600 is 78, and ssh is not called" {
  mkkey
  authorize '{}'
  local v
  for v in abc 1.5 -3 '' 0 3601 99999999999999999999; do
    user_setting "registry.report_timeout_seconds: \"$v\""
    run rr ck_reach_report homebox
    [ "$status" -eq 78 ]
    [[ $output == *"registry.report_timeout_seconds must be a whole number"* ]]
  done
  [ ! -s "$PSTUB/ssh.log" ]
}

@test "a missing key file is 1 with one stderr line naming it, and ssh is not called" {
  run --separate-stderr rr ck_reach_report homebox
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [ "$(printf '%s\n' "$stderr" | wc -l | tr -d ' ')" -eq 1 ]
  [[ $stderr == *"report key"*"$KEY"* ]]
  [ ! -s "$PSTUB/ssh.log" ]
}

@test "no host setting is 1 with one stderr line naming it, and ssh is not called" {
  mkkey
  user_setting 'nodes.homebox.host: ""'
  run --separate-stderr rr ck_reach_report homebox
  [ "$status" -eq 1 ]
  [ "$(printf '%s\n' "$stderr" | wc -l | tr -d ' ')" -eq 1 ]
  [[ $stderr == *"nodes.homebox.host"* ]]
  [ ! -s "$PSTUB/ssh.log" ]
}

@test "a bad node name is 1 with one stderr line naming it, and ssh is not called, though it has a host and a node_id" {
  mkkey
  authorize '{}'
  user_setting 'nodes.Bad_Name.host: "homebox"' "nodes.Bad_Name.node_id: $NID"
  run --separate-stderr rr ck_reach_report Bad_Name
  [ "$status" -eq 1 ]
  [ "$(printf '%s\n' "$stderr" | wc -l | tr -d ' ')" -eq 1 ]
  [[ $stderr == *Bad_Name* ]]
  [ ! -s "$PSTUB/ssh.log" ]
}

@test "a bad node_id is 1 and ssh is not called" {
  mkkey
  authorize '{}'
  user_setting 'nodes.homebox.node_id: "../../x"'
  run --separate-stderr rr ck_reach_report homebox
  [ "$status" -eq 1 ]
  [[ $stderr == *"nodes.homebox.node_id"* ]]
  [ ! -s "$PSTUB/ssh.log" ]
}

@test "ssh failing is 1" {
  mkkey
  authorize '{}'
  : > "$PSTUB/ssh_fail"
  run --separate-stderr rr ck_reach_report homebox
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ $stderr != *refused* ]]
  [ "$(wc -l < "$PSTUB/ssh.log" | tr -d ' ')" -eq 1 ]
}

@test "output that is not JSON is 1, said to be invalid, and never echoed" {
  mkkey
  authorize "SECRETWORDS not json"
  run --separate-stderr rr ck_reach_report homebox
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ $stderr == *"invalid"* ]]
  [[ $stderr != *SECRETWORDS* ]]
}

@test "JSON that is not exactly one object is 1 with nothing printed" {
  mkkey
  local v
  for v in '[]' '"x"' '1' 'null' '{} {}' '{"a":1} {"a":2}'; do
    authorize "$v"
    run --separate-stderr rr ck_reach_report homebox
    [ "$status" -eq 1 ]
    [ -z "$output" ]
    [[ $stderr == *invalid* ]]
  done
}

@test "valid JSON is printed unchanged" {
  mkkey
  authorize "{\"node_id\":\"$NID\",\"agents\":[],\"n\":1}"
  run rr ck_reach_report homebox
  [ "$status" -eq 0 ]
  [ "$output" = "{\"node_id\":\"$NID\",\"agents\":[],\"n\":1}" ]
}
