#!/usr/bin/env bats
# libexec/crewkit-net-policy and libexec/crewkit-net-client: pure generation from a net model
# (JSON, schema 1). `crewkit net policy --model FILE` prints the coordinator policy JSON;
# `crewkit net client --model FILE --node NAME` prints the node's client text (a systemd user unit
# and ssh Host blocks for the userspace lead, nothing for the other roles). Nothing is installed,
# joined, pushed or written; output goes to stdout. FILE must be absolute or start with `~/`
# (the dispatcher runs every verb from $HOME), else usage (64). A refused model is 65 with nothing
# on stdout.
#
# Every test runs in the temp HOME of ck_setup with a stub uname (Linux unless a test says
# otherwise). The models are tests/fixtures/net/*.json or built from fleet.json with jq.

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers

# stub NAME BODY: an executable NAME on the test PATH.
stub() { printf '#!/bin/sh\n%s\n' "$2" > "$BATS_TEST_TMPDIR/bin/$1"; chmod +x "$BATS_TEST_TMPDIR/bin/$1"; }

setup() {
  ck_setup
  FIX="$BATS_TEST_DIRNAME/fixtures/net"
  FLEET="$FIX/fleet.json"
  ONE="$FIX/one-crew.json"
  STATE="$HOME/.local/state/crewkit/tailnet"
  SOCK="$STATE/tailscaled.sock"
  mkdir -p "$BATS_TEST_TMPDIR/m"
  # shellcheck disable=SC2016  # $1 is for the stub's own shell
  stub uname 'case "${1:-}" in -s) echo Linux ;; -m) echo x86_64 ;; -n) echo stubhost ;; *) echo Linux ;; esac'
}

# model NAME FILTER: a model built from fleet.json by a jq filter; prints its path.
model() { jq "$2" "$FLEET" > "$BATS_TEST_TMPDIR/m/$1.json" && echo "$BATS_TEST_TMPDIR/m/$1.json"; }

pol() { run -"$1" --separate-stderr ck net policy --model "$2"; }
cli() { run -"$1" --separate-stderr ck net client --model "$2" --node "$3"; }

# refused FILE: both verbs refuse the model with 65 and print nothing on stdout.
refused() {
  pol 65 "$1"
  [ -z "$output" ]
  [ -n "$stderr" ]
  cli 65 "$1" hq-node
  [ -z "$output" ]
}

# host_block NAME: the lines of the ssh `Host NAME` block in $output (up to the next Host line or
# a unit section header).
host_block() {
  awk -v n="$1" '$1 == "Host" { inb = ($2 == n); if (inb) print; next } /^\[/ { inb = 0 } inb' <<<"$output"
}

# lacks GREP_ARGS...: $output has no match (a plain `! grep` would not fail a bats test, and
# `run ! grep` would overwrite $output).
lacks() { ! grep -q "$@" <<<"$output"; }

# has_line TEXT BLOCK: BLOCK has a line that is TEXT once trimmed.
has_line() { sed 's/^[[:space:]]*//; s/[[:space:]]*$//' <<<"$2" | grep -Fxq -- "$1"; }

# ---------------------------------------------------------------------------------------------
# Walls, on the fleet model.

@test "wall: no crew's tags reach another crew's tags, for every ordered pair of crews" {
  pol 0 "$FLEET"
  local a b crews
  crews=$(jq -r '.crews | keys[]' "$FLEET")
  for a in $crews; do
    # the crew does reach itself, so the wall is not vacuous
    jq -e --arg a "$a" 'any(.acls[]; .src == ["tag:crew-" + $a] and .dst == ["tag:crew-" + $a + ":*"])' <<<"$output"
    for b in $crews; do
      if [[ $a == "$b" ]]; then continue; fi
      jq -e --arg a "$a" --arg b "$b" --slurpfile mm "$FLEET" '
        $mm[0] as $m
        | (["tag:crew-" + $a] + [$m.crews[$a].nodes[] | "tag:node-" + .]) as $at
        | (["tag:crew-" + $b] + [$m.crews[$b].nodes[] | "tag:node-" + .]) as $bt
        | ([.acls[] | select(any(.src[]; IN($at[]))) | .dst[] | sub(":[^:]*$"; "") | select(IN($bt[]))] | length == 0)
          and ([.ssh[]? | select(any(.src[]; IN($at[])))] | length == 0)' <<<"$output"
    done
  done
}

@test "wall: every acl from a crew or node tag is exactly that crew's self rule, and none reaches a rented tag" {
  pol 0 "$FLEET"
  jq -e --slurpfile mm "$FLEET" '
    ($mm[0].crews | keys) as $crews
    | [.acls[] | select(any(.src[]; test("^tag:(crew|node)-")))] as $r
    | ($crews | length) > 1
      and ($r | length) == ($crews | length)
      and all($r[]; . as $a | any($crews[]; . as $c
            | $a.src == ["tag:crew-" + $c] and $a.dst == ["tag:crew-" + $c + ":*"]))
      and ([.acls[].dst[] | select(startswith("tag:rented-"))] | length == 0)' <<<"$output"
}

@test "wall: no acl or ssh rule has tag:mc as a destination" {
  pol 0 "$FLEET"
  jq -e 'any(.acls[]; .src == ["tag:mc"])' <<<"$output"
  jq -e '[.acls[].dst[] | select(. == "tag:mc" or startswith("tag:mc:"))] | length == 0' <<<"$output"
  jq -e '[.ssh[]?.dst[] | select(. == "tag:mc" or startswith("tag:mc:"))] | length == 0' <<<"$output"
}

@test "wall: tag:mc reaches only port 22 of crew tags, and ssh only as relay-link with accept" {
  pol 0 "$FLEET"
  jq -e --slurpfile mm "$FLEET" '
    ($mm[0].crews | keys) as $crews
    | [$crews[] | "tag:crew-" + . + ":22"] as $ok
    | [.acls[] | select(any(.src[]; . == "tag:mc"))] as $r
    | ($r | length) > 0
      and all($r[]; .src == ["tag:mc"] and all(.dst[]; IN($ok[])))
      and ([$r[].dst[]] | unique) == ($ok | unique)' <<<"$output"
  jq -e --slurpfile mm "$FLEET" '
    ($mm[0].crews | keys) as $crews
    | [$crews[] | "tag:crew-" + .] as $ok
    | (.ssh | length) == ($crews | length)
      and all(.ssh[]; .src == ["tag:mc"] and .action == "accept" and .users == ["relay-link"]
                      and (.dst | length) == 1 and all(.dst[]; IN($ok[])))
      and ([.ssh[].dst[]] | sort) == ($ok | sort)' <<<"$output"
}

@test "wall: the rented job bitc-build reaches exactly tag:node-mid-one:*" {
  pol 0 "$FLEET"
  jq -e '
    [.acls[] | select(any(.src[]; startswith("tag:rented-")))] as $r
    | ($r | length) > 0
      and all($r[]; .src == ["tag:rented-bitc-build"])
      and ([$r[].dst[]] | unique) == ["tag:node-mid-one:*"]
      and ([.ssh[]? | select(any(.src[]; startswith("tag:rented-")))] | length == 0)' <<<"$output"
}

@test "wall: every tag is owned by owner@ alone and every tag used has a tagOwners entry" {
  pol 0 "$FLEET"
  jq -e '(.tagOwners | length) > 0 and all(.tagOwners[]; . == ["owner@"])' <<<"$output"
  jq -e '.tagOwners as $o
    | [.acls[].src[], (.acls[].dst[] | sub(":[^:]*$"; "")), .ssh[]?.src[], .ssh[]?.dst[]] | unique
    | all(.[]; startswith("tag:") and (. as $t | $o | has($t)))' <<<"$output"
  jq -e '.tagOwners as $o
    | all("tag:mc", "tag:crew-el", "tag:crew-hub", "tag:node-mid-one", "tag:node-lap-one",
          "tag:node-pod-a", "tag:node-hub-one", "tag:rented-bitc-build"; . as $t | $o | has($t))' <<<"$output"
}

@test "wall: no * host, no autogroup: and no check anywhere in the policy" {
  pol 0 "$FLEET"
  jq -e '[.acls[].src[], (.acls[].dst[] | sub(":[^:]*$"; "")), .ssh[]?.src[], .ssh[]?.dst[]]
    | all(.[]; . != "*" and startswith("tag:"))' <<<"$output"
  jq -e '[.. | strings | select(test("autogroup|^\\*"))] | length == 0' <<<"$output"
  jq -e '[.. | objects | keys[] | select(test("autogroup"))] | length == 0' <<<"$output"
  jq -e 'all(.ssh[]?; .action == "accept")' <<<"$output"
  lacks 'autogroup'
  lacks -w 'check'
  lacks '"\*'
}

# ---------------------------------------------------------------------------------------------
# Refusals.

@test "homelab refused: a crew named homelab-x is 65, nothing on stdout, stderr names it" {
  local m
  m=$(model homelab-crew '.crews["homelab-x"] = .crews.hub | del(.crews.hub)')
  pol 65 "$m"
  [ -z "$output" ]
  [[ $stderr == *homelab-x* ]]
}

@test "homelab refused: a node named homelab-x is 65, nothing on stdout, stderr names it" {
  local m
  m=$(model homelab-node '.nodes["homelab-x"] = .nodes["hub-one"] | del(.nodes["hub-one"]) | .crews.hub.nodes = ["homelab-x"]')
  pol 65 "$m"
  [ -z "$output" ]
  [[ $stderr == *homelab-x* ]]
}

@test "safe default: one crew and nothing else gives only that crew's self rule" {
  pol 0 "$ONE"
  jq -e '(.acls | length) == 1
    and .acls[0].src == ["tag:crew-alpha"]
    and .acls[0].dst == ["tag:crew-alpha:*"]
    and .acls[0].action == "accept"' <<<"$output"
  jq -e '(.ssh // []) == []' <<<"$output"
  jq -e '(.tagOwners | keys) == ["tag:crew-alpha", "tag:node-alpha-one", "tag:node-alpha-two"]' <<<"$output"
}

@test "model refused: an unknown top-level key" {
  refused "$(model top-key '.extra = 1')"
}

@test "model refused: an unknown node key" {
  refused "$(model node-key '.nodes["mid-one"].port = 22')"
}

@test "model refused: a name outside ^[a-z][a-z0-9-]{0,30}\$ (Bad_Name)" {
  refused "$(model bad-name '.nodes["Bad_Name"] = .nodes["lap-one"] | del(.nodes["lap-one"])
    | .crews.el.nodes |= map(if . == "lap-one" then "Bad_Name" else . end)')"
}

@test "model refused: a node in two crews" {
  refused "$(model two-crews '.crews.hub.nodes += ["lap-one"]')"
}

@test "model refused: the lead inside a crew" {
  refused "$(model lead-in-crew '.crews.hub.nodes += ["hq-node"]')"
}

@test "model refused: a rented node with no job" {
  refused "$(model rented-no-job 'del(.nodes["run-1"].job)')"
}

@test "model refused: a job target that is not a member node" {
  refused "$(model target-not-member '.jobs["bitc-build"].targets = ["hq-node"]')"
}

@test "model refused: a member node in no crew" {
  refused "$(model crewless '.nodes["stray"] = {"mode": "system", "role": "member"}')"
}

@test "model refused: schema 2" {
  refused "$(model schema-two '.schema = 2')"
}

@test "model refused: a trailing newline in a crew, node, job or link_user name" {
  refused "$(model nl-crew '.crews["el\n"] = .crews.el | del(.crews.el)')"
  refused "$(model nl-node '.nodes["mid-one\n"] = .nodes["mid-one"] | del(.nodes["mid-one"])
    | .crews.el.nodes |= map(if . == "mid-one" then "mid-one\n" else . end)
    | .jobs["bitc-build"].targets = ["mid-one\n"]')"
  refused "$(model nl-job '.jobs["bitc-build\n"] = .jobs["bitc-build"] | del(.jobs["bitc-build"])
    | .nodes["run-1"].job = "bitc-build\n"')"
  refused "$(model nl-link '.link_user = "relay-link\n"')"
}

@test "model refused: an owner that is empty, spaced, a wildcard, an autogroup, a tag, a group or ends in a newline" {
  local lit i=0
  for lit in '""' '"a b"' '"*"' '"autogroup:member"' '"tag:mc"' '"group:x"' '"owner@\n"'; do
    i=$((i + 1))
    refused "$(model "owner-$i" ".owner = $lit")"
  done
}

@test "owner accepted: owner@ and owner@example.com own every tag" {
  local o m
  for o in 'owner@' 'owner@example.com'; do
    m=$(model "owner-ok-$o" ".owner = \"$o\"")
    pol 0 "$m"
    jq -e --arg o "$o" '(.tagOwners | length) > 0 and all(.tagOwners[]; . == [$o])' <<<"$output"
  done
}

@test "model refused: link_user root, and a link_user with a bad name" {
  refused "$(model link-root '.link_user = "root"')"
  refused "$(model link-bad '.link_user = "Bad_User"')"
}

@test "model refused: structural faults" {
  refused "$(model s-crews-type '.crews = []')"
  refused "$(model s-nodes-type '.nodes = []')"
  refused "$(model s-crew-type '.crews.el = 5')"
  refused "$(model s-node-type '.nodes["pod-a"] = 5')"
  refused "$(model s-absent-node '.crews.hub.nodes += ["ghost"]')"
  refused "$(model s-mode '.nodes["mid-one"].mode = "kernel"')"
  refused "$(model s-role '.nodes["mid-one"].role = "boss"')"
  refused "$(model s-job-nonrented '.nodes["mid-one"].job = "bitc-build"')"
  refused "$(model s-two-leads '.nodes["qc-2"] = {"mode": "userspace", "role": "lead"}')"
  refused "$(model s-no-targets '.jobs["bitc-build"].targets = []')"
  refused "$(model s-rented-in-crew '.crews.hub.nodes += ["run-1"]')"
  refused "$(model s-bad-crew '.crews["Bad_Crew"] = .crews.hub | del(.crews.hub)')"
  refused "$(model s-bad-job '.jobs["Bad_Job"] = .jobs["bitc-build"] | del(.jobs["bitc-build"])
    | .nodes["run-1"].job = "Bad_Job"')"
  refused "$(model s-array '[.]')"
  cat "$FLEET" "$FLEET" > "$BATS_TEST_TMPDIR/m/s-two-values.json"
  refused "$BATS_TEST_TMPDIR/m/s-two-values.json"
  : > "$BATS_TEST_TMPDIR/m/s-empty.json"
  refused "$BATS_TEST_TMPDIR/m/s-empty.json"
}

# ---------------------------------------------------------------------------------------------
# Edge model: crews qa and qa-2 (a name prefix of the other), no lead, two rented jobs.

@test "edge: crews qa and qa-2 do not reach each other" {
  pol 0 "$FIX/edge.json"
  jq -e 'any(.acls[]; .src == ["tag:crew-qa"] and .dst == ["tag:crew-qa:*"])
    and any(.acls[]; .src == ["tag:crew-qa-2"] and .dst == ["tag:crew-qa-2:*"])' <<<"$output"
  jq -e '[.acls[] | select(any(.src[]; . == "tag:crew-qa" or . == "tag:node-qa-a" or . == "tag:node-qa-b"))
      | .dst[] | sub(":[^:]*$"; "") | select(. == "tag:crew-qa-2" or . == "tag:node-qa2-a")] | length == 0' <<<"$output"
  jq -e '[.acls[] | select(any(.src[]; . == "tag:crew-qa-2" or . == "tag:node-qa2-a"))
      | .dst[] | sub(":[^:]*$"; "") | select(. == "tag:crew-qa" or . == "tag:node-qa-a" or . == "tag:node-qa-b")] | length == 0' <<<"$output"
}

@test "edge: with no lead there is no tag:mc in the policy and ssh is empty" {
  pol 0 "$FIX/edge.json"
  jq -e '(.ssh // []) == []' <<<"$output"
  jq -e '[.. | strings | select(. == "tag:mc" or startswith("tag:mc:"))] | length == 0' <<<"$output"
  jq -e '[.. | objects | keys[] | select(. == "tag:mc")] | length == 0' <<<"$output"
  lacks 'tag:mc'
}

@test "edge: job j1 reaches exactly tag:node-qa-a:* and tag:node-qa2-a:*, j2 exactly tag:node-qa-a:*" {
  pol 0 "$FIX/edge.json"
  jq -e '[.acls[] | select(any(.src[]; . == "tag:rented-j1"))] as $r
    | ($r | length) > 0 and all($r[]; .src == ["tag:rented-j1"])
      and ([$r[].dst[]] | unique) == ["tag:node-qa-a:*", "tag:node-qa2-a:*"]' <<<"$output"
  jq -e '[.acls[] | select(any(.src[]; . == "tag:rented-j2"))] as $r
    | ($r | length) > 0 and all($r[]; .src == ["tag:rented-j2"])
      and ([$r[].dst[]] | unique) == ["tag:node-qa-a:*"]' <<<"$output"
}

@test "edge: every tag used has a tagOwners entry" {
  pol 0 "$FIX/edge.json"
  jq -e '.tagOwners as $o
    | [.acls[].src[], (.acls[].dst[] | sub(":[^:]*$"; "")), .ssh[]?.src[], .ssh[]?.dst[]] | unique
    | length > 0 and all(.[]; startswith("tag:") and (. as $t | $o | has($t)))' <<<"$output"
}

@test "edge: net client for a system member of a lead-less model prints nothing" {
  cli 0 "$FIX/edge.json" qa-a
  [ -z "$output" ]
}

@test "usage: a relative --model path is 64 with nothing on stdout" {
  cp "$FLEET" "$HOME/relative.json"
  run -64 --separate-stderr ck net policy --model relative.json
  [ -z "$output" ]
  run -64 --separate-stderr ck net client --model relative.json --node hq-node
  [ -z "$output" ]
}

@test "usage: a --model path starting with ~/ is read from HOME" {
  cp "$FLEET" "$HOME/fleet.json"
  # shellcheck disable=SC2088  # the literal ~/ is the point: the verb expands it, not the shell
  run -0 --separate-stderr ck net policy --model '~/fleet.json'
  jq -e '.tagOwners | has("tag:crew-el")' <<<"$output"
}

@test "usage: an unknown second word after net is 64, and net alone is 64" {
  run -64 --separate-stderr ck net frob --model "$FLEET"
  [ -z "$output" ]
  run -64 --separate-stderr ck net
  [ -z "$output" ]
}

# ---------------------------------------------------------------------------------------------
# Client text per mode.

@test "client: the userspace lead gets a user unit with userspace tailscaled under HOME, no root, TUN, routes or DNS" {
  cli 0 "$FLEET" hq-node
  grep -qx '\[Unit\]' <<<"$output"
  grep -qx '\[Service\]' <<<"$output"
  local exec
  exec=$(grep '^ExecStart=' <<<"$output")
  [ "$(grep -c . <<<"$exec")" -eq 1 ]
  [[ $exec == *tailscaled* ]]
  [[ $exec == *--tun=userspace-networking* ]]
  [[ $exec == *"--statedir=$STATE"* ]]
  [[ $exec == *"--socket=$SOCK"* ]]
  lacks '^User='
  lacks -w 'sudo'
  lacks -e '--advertise'
  lacks '/dev/net/tun'
  lacks -e '--accept-routes'
  lacks -e '--accept-dns=true'
}

@test "client: the lead gets one Host block per crew member node, as relay-link, strict keys, ProxyCommand via its socket" {
  cli 0 "$FLEET" hq-node
  [ "$(grep -cE '^[[:space:]]*Host[[:space:]]' <<<"$output")" -eq 4 ]
  local n b
  for n in mid-one lap-one pod-a hub-one; do
    b=$(host_block "$n")
    [ -n "$b" ]
    has_line 'User relay-link' "$b"
    has_line 'StrictHostKeyChecking yes' "$b"
    has_line "ProxyCommand tailscale --socket=$SOCK nc %h %p" "$b"
  done
  [ -z "$(host_block hq-node)" ]
  [ -z "$(host_block run-1)" ]
}

@test "client: on macOS the lead's unit is omitted but its ssh blocks remain" {
  # shellcheck disable=SC2016  # $1 is for the stub's own shell
  stub uname 'case "${1:-}" in -s) echo Darwin ;; -m) echo arm64 ;; -n) echo stubhost ;; *) echo Darwin ;; esac'
  cli 0 "$FLEET" hq-node
  lacks '\[Unit\]'
  lacks '\[Service\]'
  lacks 'ExecStart'
  [ "$(grep -cE '^[[:space:]]*Host[[:space:]]' <<<"$output")" -eq 4 ]
  local n b
  for n in mid-one lap-one pod-a hub-one; do
    b=$(host_block "$n")
    has_line 'User relay-link' "$b"
    has_line 'StrictHostKeyChecking yes' "$b"
    has_line "ProxyCommand tailscale --socket=$SOCK nc %h %p" "$b"
  done
}

@test "client: a system lead gets the four Host blocks and no unit and no ProxyCommand" {
  local m n b
  m=$(model sys-lead '.nodes["hq-node"].mode = "system"')
  cli 0 "$m" hq-node
  lacks -E '\[Unit\]|\[Service\]|ExecStart'
  lacks 'ProxyCommand'
  [ "$(grep -cE '^[[:space:]]*Host[[:space:]]' <<<"$output")" -eq 4 ]
  for n in mid-one lap-one pod-a hub-one; do
    b=$(host_block "$n")
    [ -n "$b" ]
    has_line 'User relay-link' "$b"
    has_line 'StrictHostKeyChecking yes' "$b"
  done
}

@test "client: a container lead gets the four Host blocks with ProxyCommand via the sidecar socket and no unit" {
  local m n b
  m=$(model ctr-lead '.nodes["hq-node"].mode = "container"')
  cli 0 "$m" hq-node
  lacks -E '\[Unit\]|\[Service\]|ExecStart'
  [ "$(grep -cE '^[[:space:]]*Host[[:space:]]' <<<"$output")" -eq 4 ]
  for n in mid-one lap-one pod-a hub-one; do
    b=$(host_block "$n")
    [ -n "$b" ]
    has_line 'User relay-link' "$b"
    has_line 'StrictHostKeyChecking yes' "$b"
    has_line "ProxyCommand tailscale --socket=$SOCK nc %h %p" "$b"
  done
}

@test "client: a HOME outside plain path characters is 78 with nothing on stdout; a plain HOME still prints the unit" {
  local h
  for h in "$BATS_TEST_TMPDIR/a b" "$BATS_TEST_TMPDIR/x%h" "$BATS_TEST_TMPDIR/x;y" \
    "$BATS_TEST_TMPDIR/x\$y" "$BATS_TEST_TMPDIR/x"$'\n'"y"; do
    mkdir -p "$h"
    run -78 --separate-stderr env HOME="$h" CK_ROOT="$TREE" "$BASH" "$TREE/libexec/crewkit-net-client" \
      --model "$FLEET" --node hq-node
    [ -z "$output" ]
    [ -n "$stderr" ]
  done
  h="$BATS_TEST_TMPDIR/plain-home"
  mkdir -p "$h"
  run -0 --separate-stderr env HOME="$h" CK_ROOT="$TREE" "$BASH" "$TREE/libexec/crewkit-net-client" \
    --model "$FLEET" --node hq-node
  grep -qx '\[Unit\]' <<<"$output"
  grep -q "^ExecStart=.*--statedir=$h/.local/state/crewkit/tailnet" <<<"$output"
}

@test "client: a system member gets no unit and no Host blocks" {
  cli 0 "$FLEET" mid-one
  lacks -E '\[Unit\]|\[Service\]|ExecStart'
  lacks -E '^[[:space:]]*Host[[:space:]]'
}

@test "client: a container member gets no unit and no Host blocks" {
  cli 0 "$FLEET" pod-a
  lacks -E '\[Unit\]|\[Service\]|ExecStart'
  lacks -E '^[[:space:]]*Host[[:space:]]'
}

@test "client: a rented node gets no unit and no Host blocks" {
  cli 0 "$FLEET" run-1
  lacks -E '\[Unit\]|\[Service\]|ExecStart'
  lacks -E '^[[:space:]]*Host[[:space:]]'
}

@test "client: an unknown node is 65 with nothing on stdout" {
  cli 65 "$FLEET" no-such-node
  [ -z "$output" ]
}

@test "client: the lead's tailscaled line never tags the host (no --advertise-tags)" {
  cli 0 "$FLEET" hq-node
  grep -q '^ExecStart=.*tailscaled' <<<"$output"
  lacks -e '--advertise-tags'
}

# ---------------------------------------------------------------------------------------------
# Determinism and purity.

@test "policy is deterministic and valid JSON" {
  pol 0 "$FLEET"
  local first=$output
  jq -e . <<<"$first" > /dev/null
  pol 0 "$FLEET"
  [ "$output" = "$first" ]
  cli 0 "$FLEET" hq-node
  first=$output
  cli 0 "$FLEET" hq-node
  [ "$output" = "$first" ]
}

@test "nothing is written under HOME and no network tool is called" {
  local calls="$BATS_TEST_TMPDIR/calls" t
  rm -f "$BATS_TEST_TMPDIR/bin/ssh"
  for t in curl ssh tailscale tailscaled headscale; do
    stub "$t" "echo \"$t \$*\" >> '$calls'"
  done
  snap() { (cd "$HOME" && find . -print | LC_ALL=C sort && find . -type f -exec cksum {} + | LC_ALL=C sort); }
  snap > "$BATS_TEST_TMPDIR/before"
  pol 0 "$FLEET"
  pol 0 "$ONE"
  cli 0 "$FLEET" hq-node
  cli 0 "$FLEET" mid-one
  cli 0 "$FLEET" pod-a
  cli 0 "$FLEET" run-1
  snap > "$BATS_TEST_TMPDIR/after"
  cmp "$BATS_TEST_TMPDIR/before" "$BATS_TEST_TMPDIR/after"
  [ ! -e "$calls" ]
}
