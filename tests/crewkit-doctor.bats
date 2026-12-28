#!/usr/bin/env bats
# libexec/crewkit-doctor, the local cut (no NODE, no --json): one line per check,
# `ok|warn|FAIL <check>: <detail>`, in a fixed order; exit 1 if any FAIL, else 0.
#
# Every test runs in the temp HOME of ck_setup with stub tools first on PATH: herdr, rtk, bitc and
# claude-memsync report the version their pin names (read from the tree's pins/, so a pin bump does
# not break these), claude lists the three plugins, and the push gate is the fixture. Nothing here
# touches a real host, key or settings file.

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers

pin_tag() { grep -E "^$2_TAG=" "$TREE/pins/$1.env" | head -1 | cut -d= -f2; }
# pin_version TOOL VAR: the version line the real binary prints for the pin: VAR_VERSION when the
# pin sets one (the fork's herdr prints its base version, not its tag), else the tag without its v.
pin_version() {
  local v
  v=$(grep -E "^$2_VERSION=" "$TREE/pins/$1.env" | tail -1 | cut -d= -f2)
  echo "${v:-$(pin_tag "$1" "$2" | sed 's/^v//')}"
}

# fork_pin [VERSION]: pins/herdr.env in the fork's shape: tag v0.9.5-ev.2, HERDR_VERSION=VERSION
# when given.
fork_pin() {
  { grep -v '^HERDR_\(TAG\|VERSION\)=' "$TREE/pins/herdr.env"; echo "HERDR_TAG=v0.9.5-ev.2"
    [[ $# -eq 0 ]] || echo "HERDR_VERSION=$1"; } > "$BATS_TEST_TMPDIR/herdr.env"
  mv "$BATS_TEST_TMPDIR/herdr.env" "$TREE/pins/herdr.env"
}

# stub NAME BODY: an executable NAME on the test PATH.
# reset: forget what ck_setup built (links and temp dirs only; rm -rf does not follow links).
reset() { rm -rf "$TREE" "$HOME" "$PSTUB" "$SYNC" "${BATS_TEST_TMPDIR:?}/bin"; }

stub() { printf '#!/bin/sh\n%s\n' "$2" > "$BATS_TEST_TMPDIR/bin/$1"; chmod +x "$BATS_TEST_TMPDIR/bin/$1"; }

setup() {
  ck_setup
  local rtk bitc memsync
  rtk=$(pin_tag rtk RTK) bitc=$(pin_tag bitc BITC) memsync=$(pin_tag memsync MEMSYNC)
  # herdr: `--version` prints the pin's version; every other call goes to the per-host, per-session
  # stub (tests/stubs/herdr), whose state is under $PSTUB/herdr (a clean host: one empty default session).
  stub herdr "case \"\$1\" in --version) echo 'herdr $(pin_version herdr HERDR)' ;; *) exec '$REPO/tests/stubs/herdr' \"\$@\" ;; esac"
  stub rtk "echo 'rtk ${rtk#v}'"
  stub bitc "echo '{\"version\":\"${bitc#v}\",\"release\":true}'"
  stub pgrep 'exit 1'   # no sshd, whatever this machine runs
  stub claude-memsync "echo 'claude-memsync $memsync'"
  # install.sh's bitc and its record. The doctor puts ~/.local/bin first on PATH, so this is the bitc
  # pin-bitc asks: it hands on to the stub above, so a test that swaps the stub still bites.
  HOMEBITC="$HOME/.local/bin/bitc" REC="$HOME/.local/share/crewkit/bitc.sha256"
  mkdir -p "${HOMEBITC%/*}" "${REC%/*}"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$BATS_TEST_TMPDIR/bin/bitc" > "$HOMEBITC"
  chmod +x "$HOMEBITC"
  sha_of "$HOMEBITC" > "$REC"
  export PLUGINS='[{"id":"crew-nodes@crewkit"},{"id":"agent-practice@crewkit"},{"id":"memory-notices@crewkit"}]'
  # shellcheck disable=SC2016  # $1.. are for the stub's own shell
  stub claude 'if [ "$1 $2 $3" = "plugin list --json" ]; then printf "%s\n" "$PLUGINS"; else exit 2; fi'
  mkdir -p "$HOME/.local/bin"
  ln -s "$TREE/bin/crewkit" "$HOME/.local/bin/crewkit"
  F="$HOME/.claude/settings.json"
  cat > "$F" <<'JSON'
{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"rtk hook claude"}]}]},
 "permissions":{"allow":["SendMessage"]}}
JSON
  chmod 600 "$F"
  chmod 700 "$HOME/.claude"
  herdr_session local default 1 1
  # a fake /proc, exclusive: the real process table is never read
  export CK_PROC_ROOT="$BATS_TEST_TMPDIR/proc"
  mkdir -p "$CK_PROC_ROOT"
}

doc() { run -"${1:-0}" --separate-stderr ck doctor; }

# without TOOL: a PATH with everything the test PATH has except TOOL.
without() {
  local d="$BATS_TEST_TMPDIR/nopath-$1" p f
  local -a keep
  mkdir -p "$d"
  local IFS=:
  for p in $PATH; do
    keep=()
    for f in "$p"/*; do
      [[ -x $f && ! -d $f && ${f##*/} != "$1" && ! -e "$d/${f##*/}" ]] && keep+=("$f")
    done
    [ "${#keep[@]}" -gt 0 ] && ln -s "${keep[@]}" "$d"
  done
  printf '%s\n' "$d"
}

@test "without builds its PATH in a handful of forks, not one fork per binary on PATH" {
  local pad="$BATS_TEST_TMPDIR/pad" i d
  mkdir -p "$pad"
  for i in $(seq 1 300); do : > "$pad/padbin$i"; done
  chmod +x "$pad"/padbin*
  : > "$BATS_TEST_TMPDIR/ln.count"
  stub ln "echo x >> '$BATS_TEST_TMPDIR/ln.count'; exec /bin/ln \"\$@\""
  PATH="$PATH:$pad"
  d=$(without jq)
  # one ln per PATH directory at most, never one per binary (300 pad files + the rest of PATH)
  [ "$(wc -l < "$BATS_TEST_TMPDIR/ln.count")" -le 60 ]
  # same result as before: every other binary is there, the tool is not
  [ -x "$d/padbin1" ]
  [ -x "$d/padbin300" ]
  [ ! -e "$d/jq" ]
  [ -x "$d/git" ]
}

@test "a fully installed node is all ok (exit 0), in the fixed order" {
  umask 022   # doc runs doctor under this process's umask; a loose caller umask would add a warn
  doc 0
  [[ $output != *FAIL* ]]
  [ "$(grep -c '^warn ' <<<"$output")" -eq 1 ]
  [[ $output == *"warn node-stack: no node stack in this tree"* ]]
  local order
  order=$(sed -E 's/^(ok|warn|FAIL) ([a-z0-9-]+):.*/\2/' <<<"$output" | tr '\n' ' ')
  [[ $order == "bash umask tools cli pin-herdr pin-rtk pin-bitc pin-memsync bitc-record plugins hooks push-gate sendmessage-allow session-dupes hub-inbound net node-stack " ]]
}

# pins the umask check: (umask & 022) == 022 is ok with the 4-digit value; a missing group or other
# write bit is a warn naming the value, and never a FAIL (exit stays 0).
@test "umask: 0022 and stricter are ok; 0002, 0020 and 0000 are a warn that names the value, never FAIL" {
  local u
  for u in 0022 0027 0077; do
    umask "$u"
    doc 0
    umask 022
    [[ $output != *FAIL* ]] || { echo "umask $u: $output"; return 1; }
    grep -qx "ok umask: $u" <<<"$output" || { echo "umask $u: $output"; return 1; }
  done
  for u in 0002 0020 0000; do
    umask "$u"
    doc 0
    umask 022
    [[ $output != *FAIL* ]] || { echo "umask $u: $output"; return 1; }
    grep -qxF "warn umask: $u, files are made group- or other-writable; set umask 022 in your shell profile" <<<"$output" \
      || { echo "umask $u: $output"; return 1; }
  done
}

@test "each fault is FAIL on its own check and sets exit 1" {
  local fault check
  for fault in cli:cli pin-herdr:pin-herdr pin-rtk:pin-rtk pin-bitc:pin-bitc pin-memsync:pin-memsync \
    plugins:plugins hooks:hooks sendmessage:sendmessage-allow bitc-record:bitc-record; do
    reset
    setup
    check=${fault#*:}
    case ${fault%%:*} in
      cli) rm "$HOME/.local/bin/crewkit" ;;
      pin-herdr) stub herdr "echo 'herdr 0.0.1'" ;;
      pin-rtk) stub rtk "echo 'rtk 0.0.1'" ;;
      pin-bitc) stub bitc "echo '{\"version\":\"0.0.1\",\"release\":true}'" ;;
      pin-memsync) stub claude-memsync "echo 'claude-memsync v0.0.1'" ;;
      plugins) export PLUGINS='[{"id":"crew-nodes@crewkit"}]' ;;
      hooks) echo '{"permissions":{"allow":["SendMessage"]}}' > "$F" ;;
      sendmessage) echo '{"hooks":{"PreToolUse":[{"hooks":[{"command":"rtk hook claude"}]}]}}' > "$F" ;;
      bitc-record) echo '# changed since install' >> "$HOMEBITC" ;;
    esac
    run -1 --separate-stderr ck doctor
    [[ $output == *"FAIL $check:"* ]]
    # no other check fails with it
    [ "$(grep -c '^FAIL' <<<"$output")" -eq 1 ]
  done
}

@test "a missing tool is FAIL tools and names the tool" {
  local t
  for t in jq git ssh ssh-keygen; do
    PATH=$(without "$t") run -1 --separate-stderr "$BASH" "$TREE/bin/crewkit" doctor
    [[ $output == *"FAIL tools:"*"$t"* ]]
  done
}

@test "a missing claude is a warn on tools and on plugins, not a FAIL" {
  PATH=$(without claude) run -0 --separate-stderr "$BASH" "$TREE/bin/crewkit" doctor
  [[ $output == *"warn tools:"*claude* ]]
  [[ $output == *"warn plugins:"* ]]
}

@test "a cli link to another tree is FAIL cli" {
  rm "$HOME/.local/bin/crewkit"
  ln -s /nonexistent/bin/crewkit "$HOME/.local/bin/crewkit"
  doc 1
  [[ $output == *"FAIL cli:"* ]]
}

@test "a pin mismatch names the tool, the wanted and the found version, no path" {
  stub herdr "echo 'herdr 0.0.1'"
  doc 1
  local want
  want=$(pin_version herdr HERDR)
  [[ $output == *"FAIL pin-herdr:"*"$want"*"0.0.1"* ]]
  [[ $output != *"$BATS_TEST_TMPDIR"* ]]
}

@test "a pin mismatch's advice says install.sh refuses a downgrade, the same for all four tools" {
  stub herdr "echo 'herdr 0.0.1'"
  stub rtk "echo 'rtk 0.0.1'"
  stub bitc "echo '{\"version\":\"0.0.1\",\"release\":true}'"
  stub claude-memsync "echo 'claude-memsync v0.0.1'"
  doc 1
  local t
  for t in herdr rtk bitc memsync; do
    grep -E "^FAIL pin-$t: the pin wants [^ ]+, found v?0\.0\.1 " <<<"$output" \
      | grep -qF "(./install.sh --only $t, which refuses to go back to an older version unless --allow-downgrade is given)" \
      || { echo "$t: $output"; return 1; }
  done
}

# --- bitc-record ---------------------------------------------------------------------------------

# record_line: the bitc-record line of the doctor's output.
record_line() { grep -E '^(ok|warn|FAIL) bitc-record:' <<<"$output"; }

# record_fails WHAT: bitc-record is FAIL, saying WHAT, what it costs and how to put it right.
record_fails() {
  local l
  l=$(record_line)
  [[ $l == "FAIL bitc-record: "*"$1"* ]] || { echo "$output"; return 1; }
  # || return: a caller's `||` list turns set -e off in here
  [[ $l == *"heavy_lock.py refuses a bitc hold"* ]] || return 1
  [[ $l == *"./install.sh --only bitc --yes, which refuses a downgrade"* ]] || return 1
}

@test "bitc-record: a bitc that matches its record is ok, the record in either case" {
  doc 0
  # it says what it checked, and what it did not
  [ "$(record_line)" = "ok bitc-record: ~/.local/bin/bitc: sha256 matches install.sh's record (owner, mode and links not checked)" ]
  sha_of "$HOMEBITC" | tr 'a-f' 'A-F' > "$REC"
  doc 0
  [[ $(record_line) == "ok bitc-record: "* ]]
  # no newline at the end is one line too
  printf '%s' "$(sha_of "$HOMEBITC")" > "$REC"
  doc 0
  [[ $(record_line) == "ok bitc-record: "* ]]
}

@test "bitc-record: a missing record is FAIL" {
  rm "$REC"
  doc 1
  record_fails "~/.local/share/crewkit/bitc.sha256 is missing"
}

@test "bitc-record: a record that is not 64 hex digits is FAIL" {
  local good bad
  good=$(sha_of "$HOMEBITC")
  for bad in '' 'zz' "${good:0:63}" "${good}0" "$good  bitc" " $good" "0x${good:2}" "$good"$'\n'; do
    printf '%s\n' "$bad" > "$REC"
    doc 1
    record_fails "not one line of 64 hex digits" || { echo "accepted: '$bad'"; return 1; }
  done
}

@test "bitc-record: a record of two lines is FAIL, even when both match" {
  local good
  good=$(sha_of "$HOMEBITC")
  printf '%s\n%s\n' "$good" "$good" > "$REC"
  doc 1
  record_fails "not one line of 64 hex digits"
}

@test "bitc-record: a bitc that changed since install.sh recorded it is FAIL" {
  echo '# changed since install' >> "$HOMEBITC"
  doc 1
  record_fails "does not match"
}

@test "bitc-record: a bitc that cannot be read is FAIL" {
  rm "$HOMEBITC"
  ln -s "$BATS_TEST_TMPDIR/nowhere" "$HOMEBITC"
  doc 1
  record_fails "~/.local/bin/bitc cannot be read"
  [ "$(id -u)" -ne 0 ] || skip "root reads everything"
  rm "$HOMEBITC"
  echo x > "$HOMEBITC"
  chmod 000 "$HOMEBITC"
  doc 1
  chmod 600 "$HOMEBITC"
  record_fails "~/.local/bin/bitc cannot be read"
}

@test "bitc-record: no ~/.local/bin/bitc is a warn, not a FAIL" {
  rm "$HOMEBITC"
  doc 0
  [ "$(record_line)" = "warn bitc-record: no ~/.local/bin/bitc to compare" ]
}

@test "bitc-record: the file is hashed, never run: the only call is pin-bitc's version --json" {
  printf '#!/bin/sh\necho "$*" >> "%s"\nexec "%s" "$@"\n' "$BATS_TEST_TMPDIR/bitc.ran" "$BATS_TEST_TMPDIR/bin/bitc" > "$HOMEBITC"
  doc 1
  record_fails "does not match"
  [ "$(cat "$BATS_TEST_TMPDIR/bitc.ran")" = "version --json" ]
}

@test "bitc-record: no hash and no home path is printed" {
  local was now
  was=$(cat "$REC")
  echo '# changed since install' >> "$HOMEBITC"
  now=$(sha_of "$HOMEBITC")
  doc 1
  record_fails "does not match"
  [[ $output$stderr != *"$was"* ]]
  [[ $output$stderr != *"$now"* ]]
  [[ $output$stderr != *"$HOME"* ]]
}

@test "bitc-record: without sha256sum on PATH, shasum -a 256 is used" {
  command -v shasum >/dev/null || skip "needs shasum"
  local p
  p=$(without sha256sum)
  PATH="$p" run --separate-stderr "$BASH" "$TREE/bin/crewkit" doctor
  [[ $(record_line) == "ok bitc-record: "* ]] || { echo "$output"; return 1; }
}

@test "pin-herdr: the fork pin (tag v0.9.5-ev.2, HERDR_VERSION=0.9.5) is ok for the line the fork binary prints" {
  fork_pin 0.9.5
  stub herdr "echo 'herdr 0.9.5'"
  doc 0
  [[ $output == *"ok pin-herdr: 0.9.5"* ]]
}

@test "pin-herdr: under the fork pin the tag as a version line is a FAIL" {
  fork_pin 0.9.5
  stub herdr "echo 'herdr 0.9.5-ev.2'"
  doc 1
  [[ $output == *"FAIL pin-herdr: the pin wants 0.9.5, found 0.9.5-ev.2"* ]]
}

@test "pin-herdr: a pin without HERDR_VERSION wants the tag without its v" {
  fork_pin
  stub herdr "echo 'herdr 0.9.5-ev.2'"
  doc 0
  [[ $output == *"ok pin-herdr: 0.9.5-ev.2"* ]]
  stub herdr "echo 'herdr 0.9.5'"
  doc 1
  [[ $output == *"FAIL pin-herdr: the pin wants 0.9.5-ev.2, found 0.9.5"* ]]
}

@test "pin-herdr: a malformed HERDR_VERSION is a FAIL naming the pin file, not a crash" {
  local bad
  for bad in "0.9" "v0.9.5" "0.9.5-" "0.9.5 x" "0.9.5+meta" "'0.9.5'"; do
    fork_pin "$bad"
    doc 1
    [[ $output == *"FAIL pin-herdr:"*"pins/herdr.env"* ]] || { echo "$bad: $output"; return 1; }
    [ "$(grep -c '^FAIL' <<<"$output")" -eq 1 ]
    [[ $output == *"ok pin-rtk:"* ]]
  done
}

@test "a broken settings.json is FAIL hooks and FAIL sendmessage-allow, never a crash" {
  echo '{not json' > "$F"
  doc 1
  [[ $output == *"FAIL hooks:"* ]]
  [[ $output == *"FAIL sendmessage-allow:"* ]]
}

@test "doctor writes nothing: settings.json is byte for byte as it was" {
  cp -p "$F" "$BATS_TEST_TMPDIR/before"
  doc 0
  cmp "$F" "$BATS_TEST_TMPDIR/before"
  [ ! -e "$F.crewkit-bak" ]
}

@test "the push gate's lines are folded in, and its FAIL is ours" {
  PG_DOCTOR_FAIL=dispatcher doc 1
  [[ $output == *"FAIL push-gate:"*dispatcher* ]]
}

@test "a push gate that errors (exit 2) is FAIL push-gate" {
  # an ok line on stdout must not hide the error exit
  printf '#!/bin/sh\necho "global-gate ok fine"\necho oops >&2\nexit 2\n' > "$TREE/push-gate/push-gate.sh"
  chmod +x "$TREE/push-gate/push-gate.sh"
  doc 1
  [[ $output == *"FAIL push-gate:"*"exit 2"* ]]
}

@test "a gate that prints nothing and exits 0 is FAIL, not zero checks ok" {
  printf '#!/bin/sh\nexit 0\n' > "$TREE/push-gate/push-gate.sh"
  doc 1
  [[ $output == *"FAIL push-gate:"* ]]
}

@test "a path in a gate's detail is shown under ~, and no other absolute path survives" {
  printf '#!/bin/sh\necho "repo FAIL %s/code/x and /etc/other"\nexit 1\n' "$HOME" > "$TREE/push-gate/push-gate.sh"
  doc 1
  [[ $output == *"FAIL push-gate:"*"~/code/x"* ]]
  [[ $output != *"$HOME"* ]]
  [[ $output != *"/etc/other"* ]]
}

@test "no push gate in the tree is a warn, not a FAIL" {
  rm "$TREE/push-gate/push-gate.sh"
  doc 0
  [[ $output == *"warn push-gate:"* ]]
}

@test "arguments are refused: --json and NODE are not in this cut (64, nothing on stdout)" {
  run -64 --separate-stderr ck doctor --json
  [ -z "$output" ]
  run -64 --separate-stderr ck doctor homebox
  [ -z "$output" ]
}

# --- hub-inbound -------------------------------------------------------------------------------

mkkey() { ssh-keygen -q -t ed25519 -N '' -C "$1" -f "$BATS_TEST_TMPDIR/k-$1"; }
fp() { ssh-keygen -lf "$BATS_TEST_TMPDIR/k-$1.pub" | awk '{print $2}'; }
authorize() { mkdir -p "$HOME/.ssh"; cat >> "$HOME/.ssh/authorized_keys"; chmod 600 "$HOME/.ssh/authorized_keys"; }

hub() { user_setting 'nodes.me.this_host: true' 'nodes.me.role: hub' "$@"; }

@test "hub-inbound is ok (not a hub) with no this_host node, a spoke, or no role" {
  doc 0
  [[ $output == *"ok hub-inbound: not a hub"* ]]
  user_setting 'nodes.me.this_host: true' 'nodes.me.role: spoke'
  doc 0
  [[ $output == *"ok hub-inbound: not a hub"* ]]
  rm "$HOME/.claude/crewkit.md"
  user_setting 'nodes.me.this_host: true'
  doc 0
  [[ $output == *"ok hub-inbound: not a hub"* ]]
}

@test "any other role value is FAIL hub-inbound bad-role" {
  user_setting 'nodes.me.this_host: true' 'nodes.me.role: boss'
  doc 1
  [[ $output == *"FAIL hub-inbound:"*bad-role* ]]
}

@test "a hub with no authorized_keys file, or an empty one, is ok" {
  hub
  doc 0
  [[ $output == *"ok hub-inbound:"* ]]
  mkdir -p "$HOME/.ssh"; : > "$HOME/.ssh/authorized_keys"
  doc 0
}

@test "a hub whose only keys are the owner's pinned ones is ok" {
  mkkey owner
  authorize < "$BATS_TEST_TMPDIR/k-owner.pub"
  hub "nodes.me.owner_keys: $(fp owner)"
  doc 0
  [[ $output == *"ok hub-inbound:"* ]]
}

@test "keys present with no allowlist is FAIL hub-inbound no-allowlist" {
  mkkey owner
  authorize < "$BATS_TEST_TMPDIR/k-owner.pub"
  hub
  doc 1
  [[ $output == *"FAIL hub-inbound:"*no-allowlist* ]]
}

@test "a plain key that is not in the allowlist is FAIL, naming file, line and fingerprint, never the key" {
  mkkey owner; mkkey agent
  { cat "$BATS_TEST_TMPDIR/k-owner.pub"; cat "$BATS_TEST_TMPDIR/k-agent.pub"; } | authorize
  hub "nodes.me.owner_keys: $(fp owner)"
  doc 1
  [[ $output == *"FAIL hub-inbound:"*authorized_keys*":2"*"$(fp agent)"* ]]
  [[ $output != *"$(awk '{print $2}' "$BATS_TEST_TMPDIR/k-agent.pub")"* ]]
}

@test "the allowlist may hold several fingerprints, comma separated" {
  mkkey a; mkkey b
  { cat "$BATS_TEST_TMPDIR/k-a.pub"; cat "$BATS_TEST_TMPDIR/k-b.pub"; } | authorize
  hub "nodes.me.owner_keys: $(fp a),$(fp b)"
  doc 0
}

@test "a crewkit marker or a command naming crewkit fails whatever the fingerprint" {
  mkkey owner
  printf 'command="crewkit node gate --from n-1",restrict %s\n' "$(cut -d' ' -f1-2 "$BATS_TEST_TMPDIR/k-owner.pub") crewkit-n-1" | authorize
  hub "nodes.me.owner_keys: $(fp owner)"
  doc 1
  [[ $output == *"FAIL hub-inbound:"*crewkit* ]]
}

@test "option names are matched whatever their case, as sshd does" {
  mkkey owner
  local k opt
  k=$(cat "$BATS_TEST_TMPDIR/k-owner.pub")
  for opt in 'CERT-AUTHORITY' 'Cert-Authority,principals="x"' 'COMMAND="crewkit node gate"' 'Command="CrewKit node gate"'; do
    printf '%s %s\n' "$opt" "$k" > "$HOME/.ssh/authorized_keys" 2>/dev/null || { mkdir -p "$HOME/.ssh"; printf '%s %s\n' "$opt" "$k" > "$HOME/.ssh/authorized_keys"; }
    chmod 600 "$HOME/.ssh/authorized_keys"
    hub "nodes.me.owner_keys: $(fp owner)"
    doc 1
    [[ $output == *"FAIL hub-inbound:"* ]]
  done
}

@test "a ~/.ssh that is a link to a directory doctor cannot search is FAIL" {
  [ "$(id -u)" -ne 0 ] || skip "root reads everything"
  mkdir -p "$BATS_TEST_TMPDIR/locked/ssh"
  ln -s "$BATS_TEST_TMPDIR/locked/ssh" "$HOME/.ssh"
  chmod 000 "$BATS_TEST_TMPDIR/locked"
  hub "nodes.me.owner_keys: SHA256:none"
  doc 1
  chmod 700 "$BATS_TEST_TMPDIR/locked"
  [[ $output == *"FAIL hub-inbound:"*"cannot be searched"* ]]
}

@test "a line that cannot be read as a key fails closed" {
  mkkey owner
  { cat "$BATS_TEST_TMPDIR/k-owner.pub"; echo 'ssh-ed25519 not-a-key junk'; } | authorize
  hub "nodes.me.owner_keys: $(fp owner)"
  doc 1
  [[ $output == *"FAIL hub-inbound:"*":2 cannot be read as a key"* ]]
}

@test "comments and blank lines are skipped, even a comment holding a key" {
  mkkey owner; mkkey agent
  { echo '# the owner'; echo; echo "# $(cat "$BATS_TEST_TMPDIR/k-agent.pub")"; cat "$BATS_TEST_TMPDIR/k-owner.pub"; } | authorize
  hub "nodes.me.owner_keys: $(fp owner)"
  doc 0
  [[ $output == *"ok hub-inbound:"* ]]
}

@test "authorized_keys2 is read too" {
  mkkey owner; mkkey agent
  authorize < "$BATS_TEST_TMPDIR/k-owner.pub"
  cat "$BATS_TEST_TMPDIR/k-agent.pub" > "$HOME/.ssh/authorized_keys2"
  hub "nodes.me.owner_keys: $(fp owner)"
  doc 1
  [[ $output == *"authorized_keys2"* ]]
}

@test "a cert-authority line is FAIL: it admits any certificate its key signs" {
  mkkey owner
  printf 'cert-authority %s\n' "$(cat "$BATS_TEST_TMPDIR/k-owner.pub")" | authorize
  hub "nodes.me.owner_keys: $(fp owner)"
  doc 1
  [[ $output == *"FAIL hub-inbound:"*cert-authority* ]]
}

@test "an authorized_keys doctor cannot read is FAIL, not a clean hub" {
  [ "$(id -u)" -ne 0 ] || skip "root reads everything"
  mkkey agent
  authorize < "$BATS_TEST_TMPDIR/k-agent.pub"
  hub "nodes.me.owner_keys: SHA256:none"
  chmod 000 "$HOME/.ssh/authorized_keys"
  doc 1
  chmod 600 "$HOME/.ssh/authorized_keys"
  [[ $output == *"FAIL hub-inbound:"*"cannot be read"* ]]
}

@test "a ~/.ssh doctor cannot search is FAIL, not a clean hub" {
  [ "$(id -u)" -ne 0 ] || skip "root reads everything"
  mkkey agent
  authorize < "$BATS_TEST_TMPDIR/k-agent.pub"
  hub "nodes.me.owner_keys: SHA256:none"
  chmod 000 "$HOME/.ssh"
  doc 1
  chmod 700 "$HOME/.ssh"
  [[ $output == *"FAIL hub-inbound:"*"cannot be searched"* ]]
}

@test "with two hub nodes the allowlist is the union of both" {
  mkkey a; mkkey b
  { cat "$BATS_TEST_TMPDIR/k-a.pub"; cat "$BATS_TEST_TMPDIR/k-b.pub"; } | authorize
  user_setting 'nodes.one.this_host: true' 'nodes.one.role: hub' "nodes.one.owner_keys: $(fp a)" \
    'nodes.two.this_host: true' 'nodes.two.role: hub' "nodes.two.owner_keys: $(fp b)"
  doc 0
}

@test "a hub that is ok says sshd's state is unknown, never that it is off" {
  hub
  doc 0
  [[ $output == *"ok hub-inbound:"*unknown* ]]
}

@test "a running sshd on a hub is a warn, not a FAIL" {
  stub pgrep 'exit 0'
  hub
  doc 0
  [[ $output == *"warn hub-inbound:"*sshd* ]]
}

@test "owner_keys and role are read from the user file only" {
  mkkey owner; mkkey agent
  { cat "$BATS_TEST_TMPDIR/k-owner.pub"; cat "$BATS_TEST_TMPDIR/k-agent.pub"; } | authorize
  mkdir -p "$BATS_TEST_TMPDIR/proj/.claude"
  printf -- '---\nnodes.me.this_host: true\nnodes.me.role: hub\nnodes.me.owner_keys: %s,%s\n---\n' "$(fp owner)" "$(fp agent)" > "$BATS_TEST_TMPDIR/proj/.claude/crewkit.md"
  cd "$BATS_TEST_TMPDIR/proj"
  doc 0
  [[ $output == *"ok hub-inbound: not a hub"* ]]
}

# --- tailnet (net, net-client, net-coordinator, net-mode, net-headscale) -----------------------

# net_tree: make $TREE/libexec a real directory, so a test can change the floors without touching
# the repository: every entry of the repo's libexec but ck is a link to it, and ck is a real
# directory of links to the repo's ck files, except tailnet-floors.env, which is a copy. A second
# call is a no-op.
net_tree() {
  [[ -L $TREE/libexec ]] || return 0
  local f n
  rm "$TREE/libexec"
  mkdir -p "$TREE/libexec/ck"
  for f in "$REPO/libexec"/*; do
    n=${f##*/}
    [[ $n == ck ]] && continue
    ln -s "$f" "$TREE/libexec/$n"
  done
  for f in "$REPO/libexec/ck"/*; do
    n=${f##*/}
    if [[ $n == tailnet-floors.env ]]; then
      cp "$f" "$TREE/libexec/ck/$n"
    else
      ln -s "$f" "$TREE/libexec/ck/$n"
    fi
  done
}

# floors TS HS: the test tree's own copy of libexec/ck/tailnet-floors.env with those floors.
floors() {
  net_tree
  printf 'TAILSCALE_MIN=%s\nHEADSCALE_MIN=%s\n' "$1" "$2" > "$TREE/libexec/ck/tailnet-floors.env"
}

# hs VERSION: a headscale stub whose `headscale version` prints what the real one does: a
# "headscale version VERSION" line, then commit, build time and built-with lines.
hs() { stub headscale "printf 'headscale version $1\ncommit: abc\nbuild time: x\nbuilt with: go1 linux/amd64\n'"; }

# ts VERSION [STATUS_JSON] [STATUS_RC] [DAEMON]: a tailscale stub. A leading --socket=PATH is
# appended to ts.sock and shifted off first. Then `tailscale version` prints VERSION and a commit
# line, `tailscale status --json` prints STATUS_JSON and exits STATUS_RC (default 0); any other
# call is logged to ts.calls and exits 3. Every call (socket argument stripped) is logged to
# ts.all. An empty or missing STATUS_JSON is the default: Running, no TUN device, no health
# warnings, and the daemon's "Version" DAEMON (default VERSION, the tool's own). A test that wants
# no daemon version passes its own STATUS_JSON. Every call also prints
# "tailscale-stub: socket <PATH or none>" to stderr, so a test can prove stderr is discarded.
ts() {
  local d=$BATS_TEST_TMPDIR def tpl body
  def=$(printf '{"BackendState":"Running","TUN":false,"Health":[],"Version":"%s"}' "${4:-$1}")
  printf '%s\n' "$1" > "$d/ts.version"
  printf '%s\n' "${2:-$def}" > "$d/ts.status"
  # shellcheck disable=SC2016  # $1, $*, $s are for the stub's own shell
  tpl='s=none
case "$1" in
  --socket=*) s=${1#--socket=}; echo "$s" >> "@D@/ts.sock"; shift ;;
esac
echo "tailscale-stub: socket $s" >&2
echo "$*" >> "@D@/ts.all"
case "$*" in
  version) cat "@D@/ts.version"; echo "  tailscale commit: abc" ;;
  "status --json") cat "@D@/ts.status"; exit @RC@ ;;
  *) echo "$*" >> "@D@/ts.calls"; exit 3 ;;
esac'
  body=${tpl//@D@/$d}
  body=${body//@RC@/${3:-0}}
  stub tailscale "$body"
}

# defsock: the userspace client's socket when net.socket is unset.
defsock() { printf '%s\n' "$HOME/.local/state/crewkit/tailnet/tailscaled.sock"; }

# socks_all PATH: tailscale got --socket=PATH on every call (ts.sock has one line per ts.all line,
# and every line is PATH).
socks_all() {
  local d=$BATS_TEST_TMPDIR
  [ -s "$d/ts.sock" ] || { echo "no ts.sock"; return 1; }
  [ "$(wc -l < "$d/ts.sock")" -eq "$(wc -l < "$d/ts.all")" ] || { echo "a call without --socket"; return 1; }
  [ "$(grep -cvxF -- "$1" "$d/ts.sock")" -eq 0 ] || { echo "ts.sock:"; cat "$d/ts.sock"; return 1; }
}

# hide_headscale: no headscale of this machine's is reachable. PATH is rebuilt with
# $BATS_TEST_TMPDIR/bin first (so an hs stub still counts); every other PATH dir holding an
# executable headscale is swapped for a fresh dir under $BATS_TEST_TMPDIR with links to every
# other executable of that dir (one ln per such dir); the other dirs stay as they are, so with no
# headscale anywhere (CI) nothing is linked. bash 3.2-safe.
hide_headscale() {
  local IFS=: p d f n=0 out="$BATS_TEST_TMPDIR/bin" files
  for p in $PATH; do
    [[ $p == "$BATS_TEST_TMPDIR/bin" ]] && continue
    if [[ -n $p && -x $p/headscale && ! -d $p/headscale ]]; then
      n=$((n + 1))
      d="$BATS_TEST_TMPDIR/nohs-$n"
      while [[ -e $d ]]; do n=$((n + 1)); d="$BATS_TEST_TMPDIR/nohs-$n"; done
      mkdir -p "$d"
      files=()
      for f in "$p"/*; do
        [[ -x $f && ! -d $f && ${f##*/} != headscale ]] && files+=("$f")
      done
      [[ ${#files[@]} -eq 0 ]] || ln -s "${files[@]}" "$d"
      p=$d
    fi
    out="$out:$p"
  done
  export PATH="$out"
}

# doc_in DIR EXIT: the doctor run from DIR (bin/crewkit would cd to $HOME first, so a project
# file there would never be looked at), with the test PATH.
doc_in() { run -"${2:-0}" --separate-stderr _doc_in "$1"; }
_doc_in() ( cd "$1" && CK_ROOT="$TREE" "$BASH" "$TREE/libexec/crewkit-doctor" )

# net_proj LINE...: $BATS_TEST_TMPDIR/proj, a git repository whose .claude/crewkit.md has these
# frontmatter lines (mode 644, so settings.sh does not skip it), so a lookup from there reads it
# as the project file.
net_proj() {
  local d="$BATS_TEST_TMPDIR/proj"
  mkdir -p "$d/.claude"
  git init -q "$d"
  { echo ---; printf '%s\n' "$@"; echo ---; } > "$d/.claude/crewkit.md"
  chmod 644 "$d/.claude/crewkit.md"
}

# net_on [VALUE]: net.coordinator set (default headscale), the shipped floors, and no headscale
# of this machine's on PATH (hide_headscale).
net_on() {
  user_setting "net.coordinator: ${1:-headscale}"
  floors 1.106.3 0.29.8
  hide_headscale
}

# net_lines: how many lines are net checks.
net_lines() { grep -cE '^(ok|warn|FAIL) net' <<<"$output"; }
order_of() { sed -E 's/^(ok|warn|FAIL) ([a-z0-9-]+):.*/\2/' <<<"$output" | tr '\n' ' '; }

@test "net: unset is ok not configured, with no other net line, and tailscale is never run" {
  ts 1.106.3
  doc 0
  [[ $output == *"ok net: not configured (net.coordinator is unset)"* ]]
  [ "$(grep -cE '^(ok|warn|FAIL) net-' <<<"$output")" -eq 0 ]
  [ "$(net_lines)" -eq 1 ]
  [ ! -e "$BATS_TEST_TMPDIR/ts.all" ]
}

@test "net: a coordinator other than headscale or tailscale is FAIL net, and no net-client line" {
  ts 1.106.3
  net_on wireguard
  doc 1
  [[ $output == *"FAIL net: net.coordinator must be headscale or tailscale"* ]]
  [[ $output != *"net-client:"* ]]
  [ "$(net_lines)" -eq 1 ]
}

@test "net: headscale with a current, joined client is all ok, in order after hub-inbound" {
  net_on
  ts 1.106.3
  doc 0
  [[ $output == *"ok net: coordinator headscale"* ]]
  [[ $output == *"ok net-client: tailscale 1.106.3"* ]]
  [[ $output == *"ok net-coordinator: joined"* ]]
  [[ $output == *"ok net-mode: userspace (no TUN device)"* ]]
  [[ $(order_of) == *"hub-inbound net net-client net-coordinator net-mode node-stack " ]]
  [ "$(net_lines)" -eq 4 ]
}

@test "net: tailscale as the coordinator works the same and never checks headscale" {
  net_on tailscale
  ts 1.106.3
  hs v0.29.8
  doc 0
  [[ $output == *"ok net: coordinator tailscale"* ]]
  [[ $output == *"ok net-client: tailscale 1.106.3"* ]]
  [[ $output == *"ok net-coordinator: joined"* ]]
  [[ $output != *"net-headscale"* ]]
}

@test "net-client: versions are compared numerically per field, any -suffix dropped" {
  local pair v shown
  for pair in 1.106.3-t1a2b3c4:1.106.3 1.106.10:1.106.10 1.107.0:1.107.0 2.0.0:2.0.0; do
    reset
    setup
    v=${pair%%:*} shown=${pair#*:}
    net_on
    ts "$v"
    doc 0
    [[ $output == *"ok net-client: tailscale $shown"* ]] || { echo "$v: $output"; return 1; }
  done
  for v in 1.106.2 1.99.0 1.104.4 0.200.200; do
    reset
    setup
    net_on
    ts "$v"
    doc 1
    [[ $output == *"FAIL net-client: tailscale $v is older than 1.106.3 (no post-quantum peer handshake)"* ]] || { echo "$v: $output"; return 1; }
  done
}

@test "net-client: no tailscale on PATH is FAIL, and net-coordinator is skipped" {
  net_on
  PATH=$(without tailscale) run -1 --separate-stderr "$BASH" "$TREE/bin/crewkit" doctor
  [[ $output == *"FAIL net-client: tailscale is not on PATH"* ]]
  [[ $output != *"net-coordinator:"* ]]
}

@test "net-client: a version line that is not a version is FAIL" {
  net_on
  ts oops
  doc 1
  [[ $output == *"FAIL net-client: cannot read the tailscale version"* ]]
}

@test "net-coordinator: a state other than Running is FAIL not joined, naming the state" {
  net_on
  ts 1.106.3 '{"BackendState":"NeedsLogin","TUN":false,"Health":[]}'
  doc 1
  [[ $output == *"FAIL net-coordinator: not joined (state NeedsLogin)"* ]]
}

@test "net-coordinator: a failing status, or one that is not JSON, is FAIL status failed" {
  net_on
  ts 1.106.3 '{"BackendState":"Running","TUN":false,"Health":[]}' 1
  doc 1
  [[ $output == *"FAIL net-coordinator: tailscale status failed (is tailscaled running?)"* ]]
  ts 1.106.3 'not json' 0
  doc 1
  [[ $output == *"FAIL net-coordinator: tailscale status failed (is tailscaled running?)"* ]]
}

@test "net-coordinator: an unreachable coordination server is a warn; other health entries are not" {
  net_on
  ts 1.106.3 '{"BackendState":"Running","TUN":false,"Health":["Unable to connect to the Coordination Server; will retry"],"Version":"1.106.3"}'
  doc 0
  [[ $output == *"warn net-coordinator: the coordinator cannot be reached; existing links keep working, new joins, key renewals and policy changes wait"* ]]
  ts 1.106.3 '{"BackendState":"Running","TUN":false,"Health":["no home DERP"],"Version":"1.106.3"}'
  doc 0
  [[ $output == *"ok net-coordinator: joined"* ]]
  [[ $output != *"warn net-coordinator"* ]]
}

@test "net-headscale: checked after net-coordinator when headscale is the coordinator and on PATH" {
  net_on
  ts 1.106.3
  hs v0.29.8
  doc 0
  [[ $output == *"ok net-headscale: headscale 0.29.8"* ]]
  [[ $(order_of) == *"net-coordinator net-mode net-headscale "* ]]
  hs v0.28.0
  doc 1
  [[ $output == *"FAIL net-headscale: headscale 0.28.0 is older than 0.29.8"* ]]
  rm "$BATS_TEST_TMPDIR/bin/headscale"
  doc 0
  [[ $output != *"net-headscale"* ]]
}

@test "net-headscale: a -dirty build is read as its version, a bare vX.Y.Z too, and dev is FAIL" {
  net_on
  ts 1.106.3
  hs v0.29.8-dirty
  doc 0
  [[ $output == *"ok net-headscale: headscale 0.29.8"* ]]
  stub headscale "echo v0.29.8"
  doc 0
  [[ $output == *"ok net-headscale: headscale 0.29.8"* ]]
  hs dev
  doc 1
  [[ $output == *"FAIL net-headscale: cannot read the headscale version"* ]]
}

@test "net-client: a malformed or missing floor is FAIL naming libexec/ck/tailnet-floors.env" {
  net_on
  ts 1.106.3
  floors abc 0.29.8
  doc 1
  [[ $output == *"FAIL net-client: the floor in libexec/ck/tailnet-floors.env is missing or not MAJOR.MINOR.PATCH"* ]]
  # floors made $TREE/libexec a real directory, so this removes the tree's copy only.
  [ ! -L "$TREE/libexec" ]
  rm "$TREE/libexec/ck/tailnet-floors.env"
  doc 1
  [[ $output == *"FAIL net-client: the floor in libexec/ck/tailnet-floors.env is missing or not MAJOR.MINOR.PATCH"* ]]
}

@test "net.coordinator is read from the user file only" {
  ts 1.106.3
  floors 1.106.3 0.29.8
  hide_headscale
  net_proj 'net.coordinator: headscale'
  doc_in "$BATS_TEST_TMPDIR/proj" 0
  [[ $output == *"ok net: not configured"* ]]
  [ ! -e "$BATS_TEST_TMPDIR/ts.all" ]
  # Control: run from there, the doctor does find the project file (made world-writable, it is
  # named as skipped), so only the user-only rule kept net.coordinator out above.
  chmod o+w "$BATS_TEST_TMPDIR/proj/.claude/crewkit.md"
  doc_in "$BATS_TEST_TMPDIR/proj" 0
  [[ $stderr == *"/proj/.claude/crewkit.md: writable by others"* ]]
}

@test "hide_headscale: a PATH dir's headscale is hidden, its other tools stay, the hs stub wins" {
  local fake="$BATS_TEST_TMPDIR/fakepath"
  mkdir -p "$fake"
  printf '#!/bin/sh\necho real\n' > "$fake/headscale"
  printf '#!/bin/sh\necho zz\n' > "$fake/zz-tool"
  chmod +x "$fake/headscale" "$fake/zz-tool"
  PATH="$PATH:$fake"
  [ -n "$(command -v headscale)" ]
  net_on
  [ -z "$(command -v headscale)" ]
  [[ $(command -v zz-tool) == "$BATS_TEST_TMPDIR"/nohs-*/zz-tool ]]
  [ "$(zz-tool)" = zz ]
  [[ $PATH == "$BATS_TEST_TMPDIR/bin:"* ]]
  [[ :$PATH: != *":$fake:"* ]]
  hs v0.29.8
  [ "$(command -v headscale)" = "$BATS_TEST_TMPDIR/bin/headscale" ]
}

@test "net-headscale: a malformed floor is FAIL naming libexec/ck/tailnet-floors.env, no crash" {
  net_on
  ts 1.106.3
  hs v0.29.8
  floors 1.106.3 abc
  doc 1
  [[ $output == *"FAIL net-headscale: the floor in libexec/ck/tailnet-floors.env is missing or not MAJOR.MINOR.PATCH"* ]]
  [[ $output == *"ok net-client: tailscale 1.106.3"* ]]
  [[ $stderr != *"crewkit-doctor: line "* ]]
  [[ $stderr != *"syntax error"* ]]
  [[ $stderr != *"unbound variable"* ]]
}

@test "net-client: a field with leading zeros is read in base 10 (1.0106.3 is not older than 1.106.3)" {
  net_on
  ts 1.0106.3
  doc 0
  [[ $output == *"ok net-client: tailscale 1.0106.3"* ]]
  [[ $output != *"older than"* ]]
}

@test "net: doctor only reads: tailscale is called with version and status --json only" {
  net_on
  ts 1.106.3
  doc 0
  [ -e "$BATS_TEST_TMPDIR/ts.all" ]
  [ ! -e "$BATS_TEST_TMPDIR/ts.calls" ]
  # ts.all holds each call with --socket= stripped: only these two, ever.
  [ "$(grep -cvxE 'version|status --json' "$BATS_TEST_TMPDIR/ts.all")" -eq 0 ]
}

@test "the shipped floors: libexec/ck/tailnet-floors.env holds TAILSCALE_MIN=1.106.3 and HEADSCALE_MIN=0.29.8" {
  [ -f "$REPO/libexec/ck/tailnet-floors.env" ]
  [ "$(grep -cx 'TAILSCALE_MIN=1.106.3' "$REPO/libexec/ck/tailnet-floors.env")" -eq 1 ]
  [ "$(grep -cx 'HEADSCALE_MIN=0.29.8' "$REPO/libexec/ck/tailnet-floors.env")" -eq 1 ]
}

@test "net-coordinator: a state from the tool is cleaned: no control byte, no absolute path" {
  net_on
  ts 1.106.3 '{"BackendState":"Need\u001b[31mLogin /srv/state-x","Health":[]}'
  doc 1
  [[ $output == *"FAIL net-coordinator: not joined (state Need"* ]]
  [[ $output != *$'\e'* ]]
  [[ $output != *"/srv/state-x"* ]]
}

@test "floors changes the test tree's copy only: the repository's tailnet-floors.env is untouched" {
  local f="$REPO/libexec/ck/tailnet-floors.env"
  net_on
  ts 1.106.3
  floors 9.9.9 9.9.9
  doc 1
  [[ $output == *"FAIL net-client: tailscale 1.106.3 is older than 9.9.9"* ]]
  [ ! -L "$TREE/libexec" ]
  [ -d "$TREE/libexec" ]
  [ "$(grep -c '^TAILSCALE_MIN=' "$f")" -eq 1 ]
  [ "$(grep -cx 'TAILSCALE_MIN=1.106.3' "$f")" -eq 1 ]
  [ "$(grep -c '^HEADSCALE_MIN=' "$f")" -eq 1 ]
  [ "$(grep -cx 'HEADSCALE_MIN=0.29.8' "$f")" -eq 1 ]
}

# --- net.mode, net.socket, net-mode ------------------------------------------------------------

@test "net.mode: unset is userspace (default), on the crewkit socket for every tailscale call" {
  net_on
  ts 1.106.3
  doc 0
  [[ $output == *"ok net: coordinator headscale, mode userspace (default)"* ]]
  [[ $output == *"ok net-mode: userspace (no TUN device)"* ]]
  socks_all "$(defsock)"
  [[ $output != *"tailscaled.sock"* ]]
}

@test "net.mode: userspace set names where it came from" {
  net_on
  user_setting "net.mode: userspace"
  ts 1.106.3
  doc 0
  [[ $output == *"ok net: coordinator headscale, mode userspace (net.mode)"* ]]
  [[ $output == *"ok net-mode: userspace (no TUN device)"* ]]
  socks_all "$(defsock)"
}

@test "net.socket: userspace uses the set socket, and no line prints it" {
  net_on
  user_setting "net.socket: /some/where/ts.sock"
  ts 1.106.3
  doc 0
  [[ $output == *"ok net-mode: userspace (no TUN device)"* ]]
  socks_all /some/where/ts.sock
  [[ $output != *"/some/where"* ]]
  [[ $output != *"tailscaled.sock"* ]]
}

@test "net.mode: system with a TUN device is ok, on the client's default socket" {
  net_on
  user_setting "net.mode: system"
  ts 1.106.3 '{"BackendState":"Running","TUN":true,"Health":[],"Version":"1.106.3"}'
  doc 0
  [[ $output == *"ok net: coordinator headscale, mode system (net.mode)"* ]]
  [[ $output == *"ok net-mode: system (TUN device)"* ]]
  [ -e "$BATS_TEST_TMPDIR/ts.all" ]
  [ ! -e "$BATS_TEST_TMPDIR/ts.sock" ]
}

@test "net-mode: system without a TUN device is FAIL (userspace networking)" {
  net_on
  user_setting "net.mode: system"
  ts 1.106.3
  doc 1
  [[ $output == *"FAIL net-mode: net.mode is system but the client runs without a TUN device (userspace networking)"* ]]
}

@test "net-mode: userspace or container with a TUN device is FAIL" {
  net_on
  ts 1.106.3 '{"BackendState":"Running","TUN":true,"Health":[]}'
  doc 1
  [[ $output == *"FAIL net-mode: net.mode is userspace but the client runs a TUN device"* ]]
  # Container mode: the client is the sidecar's, reached through docker; no net.socket is set.
  user_setting "net.mode: container"
  rm -f "$BATS_TEST_TMPDIR/ts.all"
  ctr 1.106.3 '{"BackendState":"Running","TUN":true,"Health":[],"Version":"1.106.3"}'
  doc 1
  [[ $output == *"FAIL net-mode: net.mode is container but the client runs a TUN device"* ]]
  [ -s "$BATS_TEST_TMPDIR/dk.all" ]
  [ ! -e "$BATS_TEST_TMPDIR/ts.all" ]
}

# --- net.mode container: the client is in the node stack's sidecar, reached through docker -----

# ctr VERSION [STATUS_JSON] [STATUS_RC] [DAEMON]: ts's controls (the same files and defaults) for
# container mode, and a stub docker that answers `compose -p crewkit-node exec -T tailnet tailscale
# version` and `... status --json` from them, the status call exiting STATUS_RC (default 0). Every
# call is logged to dk.all (its arguments), dk.cwd ("<cwd> <number of COMPOSE_* variables>") and,
# when it is any other call, dk.other (and exits 3). It prints a line naming a socket to stderr
# on every call, so a test can prove stderr is discarded. The host tailscale stub of ts is still
# there, only to prove it is never run (it logs every call to ts.all).
ctr() {
  local d=$BATS_TEST_TMPDIR tpl body
  ts "$@"
  printf '%s\n' "${3:-0}" > "$d/dk.statusrc"
  # shellcheck disable=SC2016  # $*, $PWD are for the stub's own shell
  tpl='echo "$*" >> "@D@/dk.all"
echo "$PWD $(env | grep -c "^COMPOSE_")" >> "@D@/dk.cwd"
echo "docker-stub: socket /very/secret/sidecar.sock" >&2
case "$*" in
  "compose -p crewkit-node exec -T tailnet tailscale version") cat "@D@/ts.version"; echo "  tailscale commit: abc" ;;
  "compose -p crewkit-node exec -T tailnet tailscale status --json") cat "@D@/ts.status"; exit "$(cat "@D@/dk.statusrc")" ;;
  *) echo "$*" >> "@D@/dk.other"; exit 3 ;;
esac'
  body=${tpl//@D@/$d}
  stub docker "$body"
}

# ctr_on [SETTING...]: net_on, net.mode container and these more user settings.
ctr_on() { net_on; user_setting "net.mode: container" "$@"; }

CTR_STATUS='compose -p crewkit-node exec -T tailnet tailscale status --json'
CTR_VERSION='compose -p crewkit-node exec -T tailnet tailscale version'

# ctr_only: every docker call was the exec form from /, with no COMPOSE_* variable, and no other.
ctr_only() {
  local d=$BATS_TEST_TMPDIR
  [ -s "$d/dk.all" ] || { echo "no docker call"; return 1; }
  [ ! -e "$d/dk.other" ] || { echo "other docker calls:"; cat "$d/dk.other"; return 1; }
  [ "$(wc -l < "$d/dk.cwd")" -eq "$(wc -l < "$d/dk.all")" ] || { echo "dk.cwd and dk.all differ"; return 1; }
  [ "$(grep -cvxF -e "$CTR_STATUS" -e "$CTR_VERSION" "$d/dk.all")" -eq 0 ] || { echo "dk.all:"; cat "$d/dk.all"; return 1; }
  [ "$(grep -cvxF '/ 0' "$d/dk.cwd")" -eq 0 ] || { echo "dk.cwd:"; cat "$d/dk.cwd"; return 1; }
}

@test "net.mode: container with no net.socket is ok, the client reached through docker only" {
  ctr_on
  ctr 1.106.3
  doc 0
  [[ $output == *"ok net: coordinator headscale, mode container (net.mode)"* ]]
  [[ $output == *"ok net-client: tailscale 1.106.3"* ]]
  [[ $output == *"ok net-coordinator: joined"* ]]
  [[ $output == *"ok net-mode: container (no TUN device)"* ]]
  [[ $output != *"net.socket"* ]]
  [ "$(net_lines)" -eq 4 ]
  ctr_only
}

@test "net.mode: container ignores net.socket, a relative one too, and no docker call has it" {
  local s
  for s in /very/secret/ts.sock relative/ts.sock; do
    reset
    setup
    ctr_on "net.socket: $s"
    ctr 1.106.3
    doc 0
    [[ $output == *"ok net: coordinator headscale, mode container (net.mode)"* ]] || { echo "$s: $output"; return 1; }
    [[ $output == *"ok net-mode: container (no TUN device)"* ]] || { echo "$s: $output"; return 1; }
    [[ $output != *"FAIL"* ]] || { echo "$s: $output"; return 1; }
    [[ $output != *"$s"* ]] || { echo "$s: $output"; return 1; }
    ctr_only
    if grep -qF -e "$s" -e "--socket" "$BATS_TEST_TMPDIR/dk.all"; then echo "$s in dk.all"; return 1; fi
  done
}

@test "net.mode: container calls docker once for status, from /, with every COMPOSE_* unset" {
  ctr_on
  ctr 1.106.3
  export COMPOSE_FILE=/nowhere/compose.yml COMPOSE_PROJECT_NAME=elsewhere COMPOSE_PROFILES=x
  doc 0
  [ "$(cat "$BATS_TEST_TMPDIR/dk.all")" = "$CTR_STATUS" ]
  [ "$(cat "$BATS_TEST_TMPDIR/dk.cwd")" = "/ 0" ]
  ctr_only
}

@test "net.mode: container never runs the host tailscale, and works with none on PATH" {
  ctr_on
  ctr 1.106.3
  doc 0
  [ ! -e "$BATS_TEST_TMPDIR/ts.all" ]
  [ ! -e "$BATS_TEST_TMPDIR/ts.calls" ]
  PATH=$(without tailscale) run -0 --separate-stderr "$BASH" "$TREE/bin/crewkit" doctor
  [[ $output == *"ok net-client: tailscale 1.106.3"* ]]
  [[ $output == *"ok net-coordinator: joined"* ]]
  [[ $output != *"tailscale is not on PATH"* ]]
  [ ! -e "$BATS_TEST_TMPDIR/ts.all" ]
  ctr_only
}

@test "net.mode: container with docker not on PATH is FAIL net-client" {
  ctr_on
  ctr 1.106.3
  PATH=$(without docker) run -1 --separate-stderr "$BASH" "$TREE/bin/crewkit" doctor
  [[ $output == *"FAIL net-client: docker is not on PATH (container mode runs the client in the node stack's sidecar)"* ]]
  [ ! -e "$BATS_TEST_TMPDIR/dk.all" ]
  [ ! -e "$BATS_TEST_TMPDIR/ts.all" ]
}

@test "net.mode: container with a failing status is FAIL net-client and FAIL net-coordinator, the sidecar named" {
  ctr_on
  # The output holds a readable Version, but the call failed: it must not be used.
  ctr 1.106.3 '{"BackendState":"Running","TUN":false,"Health":[],"Version":"1.106.3"}' 1
  doc 1
  [[ $output == *"FAIL net-client: cannot confirm the daemon's version (the client tool reports 1.106.3)"* ]]
  [[ $output == *"FAIL net-coordinator: the sidecar does not answer (crewkit node up starts the node stack)"* ]]
  [[ $output != *"is tailscaled running"* ]]
  [ "$(grep -cx "$CTR_VERSION" "$BATS_TEST_TMPDIR/dk.all")" -eq 1 ]
  ctr_only
  # Nothing readable at all: the cannot-read line.
  ctr oops '{"BackendState":"Running","TUN":false,"Health":[]}' 1
  rm -f "$BATS_TEST_TMPDIR/dk.all" "$BATS_TEST_TMPDIR/dk.cwd"
  doc 1
  [[ $output == *"FAIL net-client: cannot read the tailscale version"* ]]
  [[ $output == *"FAIL net-coordinator: the sidecar does not answer (crewkit node up starts the node stack)"* ]]
}

@test "net.mode: container with a status that is not a JSON object is FAIL net-coordinator, the sidecar named" {
  local st
  for st in 'not json' '[1,2]' '"Running"'; do
    reset
    setup
    ctr_on
    ctr 1.106.3 "$st" 0
    doc 1
    [[ $output == *"FAIL net-client: cannot confirm the daemon's version (the client tool reports 1.106.3)"* ]] || { echo "$st: $output"; return 1; }
    [[ $output == *"FAIL net-coordinator: the sidecar does not answer (crewkit node up starts the node stack)"* ]] || { echo "$st: $output"; return 1; }
    ctr_only
  done
}

@test "net.mode: container with a daemon older than the floor is FAIL net-client, whatever the tool says" {
  ctr_on
  ctr 1.106.3 '' 0 1.104.4-tabc
  doc 1
  [[ $output == *"FAIL net-client: tailscale 1.104.4 is older than 1.106.3 (no post-quantum peer handshake)"* ]]
  [[ $output != *"the client tool"* ]]
  ctr_only
  # A current daemon is ok while the tool is old.
  ctr 1.104.4 '' 0 1.106.3-tdef
  doc 0
  [[ $output == *"ok net-client: tailscale 1.106.3"* ]]
}

@test "net.mode: container with an unreadable daemon version asks the sidecar's tool too, and fails closed" {
  ctr_on
  ctr 9.9.9 '{"BackendState":"Running","TUN":false,"Health":[],"Version":"dev"}'
  doc 1
  [[ $output == *"FAIL net-client: cannot confirm the daemon's version (the client tool reports 9.9.9)"* ]]
  [[ $output == *"ok net-coordinator: joined"* ]]
  [ "$(grep -cx "$CTR_STATUS" "$BATS_TEST_TMPDIR/dk.all")" -eq 1 ]
  [ "$(grep -cx "$CTR_VERSION" "$BATS_TEST_TMPDIR/dk.all")" -eq 1 ]
  ctr_only
  [ ! -e "$BATS_TEST_TMPDIR/ts.all" ]
}

@test "net.mode: container with a client not joined is FAIL net-coordinator, naming the state" {
  ctr_on
  ctr 1.106.3 '{"BackendState":"NeedsLogin","TUN":false,"Health":[],"Version":"1.106.3"}'
  doc 1
  [[ $output == *"FAIL net-coordinator: not joined (state NeedsLogin)"* ]]
  [[ $output == *"ok net-client: tailscale 1.106.3"* ]]
  ctr_only
}

@test "net.mode: container with an unreachable coordination server is a warn" {
  ctr_on
  ctr 1.106.3 '{"BackendState":"Running","TUN":false,"Health":["Unable to connect to the Coordination Server; will retry"],"Version":"1.106.3"}'
  doc 0
  [[ $output == *"warn net-coordinator: the coordinator cannot be reached; existing links keep working, new joins, key renewals and policy changes wait"* ]]
  ctr_only
}

@test "net.mode: container with a TUN device is FAIL net-mode, without one ok" {
  ctr_on
  ctr 1.106.3 '{"BackendState":"Running","TUN":true,"Health":[],"Version":"1.106.3"}'
  doc 1
  [[ $output == *"FAIL net-mode: net.mode is container but the client runs a TUN device"* ]]
  ctr_only
  ctr 1.106.3
  doc 0
  [[ $output == *"ok net-mode: container (no TUN device)"* ]]
}

@test "net.mode: container never prints the socket or a docker detail, stderr discarded" {
  ctr_on "net.socket: /very/secret/ts.sock"
  ctr 1.106.3
  doc 0
  [ -s "$BATS_TEST_TMPDIR/dk.all" ]
  [[ $output$stderr != *"/very/secret"* ]]
  [[ $output$stderr != *"docker-stub:"* ]]
  [[ $output$stderr != *"exec -T tailnet"* ]]
}

@test "net.mode: any other value is FAIL net, and no other net line" {
  net_on
  user_setting "net.mode: kernel"
  ts 1.106.3
  doc 1
  [[ $output == *"FAIL net: net.mode must be userspace, system or container"* ]]
  [ "$(net_lines)" -eq 1 ]
}

@test "net-mode: a status with no TUN key, or a TUN that is not a boolean, is FAIL cannot tell" {
  net_on
  ts 1.106.3 '{"BackendState":"Running","Health":[]}'
  doc 1
  [[ $output == *"FAIL net-mode: cannot tell the client's mode"* ]]
  ts 1.106.3 '{"BackendState":"Running","TUN":"no","Health":[]}'
  doc 1
  [[ $output == *"FAIL net-mode: cannot tell the client's mode"* ]]
}

@test "net-mode: no line when status fails or tailscale is missing" {
  net_on
  ts 1.106.3 '{"BackendState":"Running","TUN":false,"Health":[]}' 1
  doc 1
  [[ $output == *"FAIL net-coordinator: tailscale status failed"* ]]
  [[ $output != *"net-mode:"* ]]
  rm "$BATS_TEST_TMPDIR/bin/tailscale"
  PATH=$(without tailscale) run -1 --separate-stderr "$BASH" "$TREE/bin/crewkit" doctor
  [[ $output == *"FAIL net-client: tailscale is not on PATH"* ]]
  [[ $output != *"net-mode:"* ]]
}

@test "net.mode and net.socket are read from the user file only" {
  net_on
  ts 1.106.3
  net_proj 'net.mode: system' 'net.socket: /some/where/ts.sock'
  doc_in "$BATS_TEST_TMPDIR/proj" 0
  [[ $output == *"ok net: coordinator headscale, mode userspace (default)"* ]]
  [[ $output == *"ok net-mode: userspace (no TUN device)"* ]]
  socks_all "$(defsock)"
  # Control: run from there, the doctor does find the project file (made world-writable, it is
  # named as skipped), so only the user-only rule kept net.mode and net.socket out above.
  chmod o+w "$BATS_TEST_TMPDIR/proj/.claude/crewkit.md"
  doc_in "$BATS_TEST_TMPDIR/proj" 0
  [[ $stderr == *"/proj/.claude/crewkit.md: writable by others"* ]]
}

@test "settings: from inside a project, net.mode comes from the user file only; state_dir from the project" {
  net_proj 'net.mode: system' 'state_dir: /from/the/project'
  : > "$HOME/.claude/crewkit.md"
  cd "$BATS_TEST_TMPDIR/proj"
  ck_lib
  # Control: the project file is read from here (state_dir is file-only, not user-only).
  [ "$(crew_setting state_dir)" = /from/the/project ]
  [ -z "$(crew_setting net.mode)" ]
  user_setting 'net.mode: userspace'
  [ "$(crew_setting net.mode)" = userspace ]
}

# --- the daemon's version, one status call, stderr, ~/ in net.socket, the last floor line -------

# client_line: the one net-client line of $output (fails when there is not exactly one).
client_line() {
  [ "$(grep -cE '^(ok|warn|FAIL) net-client:' <<<"$output")" -eq 1 ] || { echo "net-client lines:"; grep -E 'net-client:' <<<"$output"; return 1; }
  grep -E '^(ok|warn|FAIL) net-client:' <<<"$output"
}

@test "net-client: the daemon's version wins: an old daemon is FAIL whatever the tool says" {
  net_on
  ts 1.106.3 '' 0 1.104.4-tabc
  doc 1
  [ "$(client_line)" = "FAIL net-client: tailscale 1.104.4 is older than 1.106.3 (no post-quantum peer handshake)" ]
  [[ $output != *"the client tool"* ]]
}

@test "net-client: a current daemon is ok while the tool is old" {
  net_on
  ts 1.104.4 '' 0 1.106.3-tdef
  doc 0
  [ "$(client_line)" = "ok net-client: tailscale 1.106.3" ]
  [[ $output != *"1.104.4"* ]]
}

@test "net-client: a failing status is FAIL cannot confirm the daemon's version, plus the net-coordinator FAIL" {
  net_on
  # The output holds a readable Version, but the call failed: it must not be used.
  ts 1.106.3 '{"BackendState":"Running","TUN":false,"Health":[],"Version":"1.106.3"}' 1
  doc 1
  [ "$(client_line)" = "FAIL net-client: cannot confirm the daemon's version (the client tool reports 1.106.3)" ]
  [[ $output == *"FAIL net-coordinator: tailscale status failed (is tailscaled running?)"* ]]
}

@test "net-client: a missing or unreadable daemon Version is FAIL cannot confirm the daemon's version" {
  local st
  for st in \
    '{"BackendState":"Running","TUN":false,"Health":[]}' \
    '{"BackendState":"Running","TUN":false,"Health":[],"Version":"dev"}' \
    '{"BackendState":"Running","TUN":false,"Health":[],"Version":5}' \
    '{"BackendState":"Running","TUN":false,"Health":[],"Version":null}'; do
    reset
    setup
    net_on
    ts 1.106.3 "$st"
    doc 1
    [ "$(client_line)" = "FAIL net-client: cannot confirm the daemon's version (the client tool reports 1.106.3)" ] || { echo "$st: $output"; return 1; }
    # The rest of the status is still read: only net-client fails.
    [[ $output == *"ok net-coordinator: joined"* ]] || { echo "$st: $output"; return 1; }
  done
}

@test "net-client: an unreadable daemon version fails closed even when the tool is above the floor" {
  net_on
  ts 9.9.9 '{"BackendState":"Running","TUN":false,"Health":[],"Version":"dev"}'
  doc 1
  [ "$(client_line)" = "FAIL net-client: cannot confirm the daemon's version (the client tool reports 9.9.9)" ]
  [ "$(grep -c '^ok net-client' <<<"$output")" -eq 0 ]
  # Neither version readable: the old cannot-read line.
  ts oops '{"BackendState":"Running","TUN":false,"Health":[]}'
  doc 1
  [ "$(client_line)" = "FAIL net-client: cannot read the tailscale version" ]
}

@test "net: tailscale status --json is called once per doctor run" {
  net_on
  ts 1.106.3
  hs v0.29.8
  doc 0
  [[ $output == *"ok net-headscale: headscale 0.29.8"* ]]
  [ "$(grep -cx 'status --json' "$BATS_TEST_TMPDIR/ts.all")" -eq 1 ]
}

@test "net: tailscale's stderr is discarded, so a socket it names is never shown" {
  net_on
  user_setting "net.socket: /very/secret/sock"
  ts 1.106.3
  doc 0
  # Control: the stub did run on that socket (and so wrote its stderr line naming it).
  socks_all /very/secret/sock
  [[ $output != *"/very/secret"* ]]
  [[ $output != *"tailscale-stub:"* ]]
  [[ $stderr != *"/very/secret"* ]]
  [[ $stderr != *"tailscale-stub:"* ]]
}

@test "net.socket: a leading ~/ is the home directory" {
  net_on
  user_setting "net.socket: ~/x/ts.sock"
  ts 1.106.3
  doc 0
  socks_all "$HOME/x/ts.sock"
  [[ $output == *"ok net-mode: userspace (no TUN device)"* ]]
}

@test "net.socket: any other relative path is FAIL net, no other net line, tailscale never run" {
  net_on
  user_setting "net.socket: relative/ts.sock"
  ts 1.106.3
  doc 1
  [[ $output == *"FAIL net: net.socket must be an absolute path (or start with ~/)"* ]]
  [ "$(net_lines)" -eq 1 ]
  [ ! -e "$BATS_TEST_TMPDIR/ts.all" ]
}

@test "floors: the last TAILSCALE_MIN line in tailnet-floors.env wins" {
  net_on
  printf 'TAILSCALE_MIN=1.0.0\nTAILSCALE_MIN=1.106.3\nHEADSCALE_MIN=0.29.8\n' > "$TREE/libexec/ck/tailnet-floors.env"
  ts 1.105.0
  doc 1
  [ "$(client_line)" = "FAIL net-client: tailscale 1.105.0 is older than 1.106.3 (no post-quantum peer handshake)" ]
}

# --- node-stack (the container stack's pins file) ------------------------------------------------

# ns_pins TAILNET_VALUE CREW_VALUE: docker/node-stack.env of the test tree, with those values.
ns_pins() {
  mkdir -p "$TREE/docker"
  printf 'NODE_STACK_TAILNET_IMAGE=%s\nNODE_STACK_CREW_IMAGE=%s\n' "$1" "$2" > "$TREE/docker/node-stack.env"
}

# ns_lines: how many lines are node-stack checks.
ns_lines() { grep -cE '^(ok|warn|FAIL) node-stack:' <<<"$output"; }

# ns_line: the node-stack line of the doctor's output.
ns_line() { grep -E '^(ok|warn|FAIL) node-stack:' <<<"$output"; }

@test "node-stack: both images pinned is ok, exit 0, one line, and no digest is printed" {
  local a b
  a=$(hex64 a) b=$(hex64 b)
  ns_pins "example/tailnet-image@sha256:$a" "example/crew-image@sha256:$b"
  doc 0
  [ "$(ns_lines)" -eq 1 ]
  [ "$(ns_line)" = "ok node-stack: pinned (2 images)" ]
  [[ $output != *"$a"* && $output != *"$b"* ]]
  [[ $stderr != *"$a"* && $stderr != *"$b"* ]]
}

@test "node-stack: UNPINNED is a warn naming the images, and it does not fail the doctor" {
  local b
  b=$(hex64 b)
  ns_pins UNPINNED UNPINNED
  doc 0
  [ "$(ns_line)" = "warn node-stack: not pinned yet (tailnet, crew)" ]
  ns_pins UNPINNED "example/crew-image@sha256:$b"
  doc 0
  [ "$(ns_line)" = "warn node-stack: not pinned yet (tailnet)" ]
  ns_pins "example/tailnet-image@sha256:$b" UNPINNED
  doc 0
  [ "$(ns_line)" = "warn node-stack: not pinned yet (crew)" ]
  [ "$(ns_lines)" -eq 1 ]
}

@test "node-stack: a bad pins file is FAIL node-stack, exit 1, and no other check fails with it" {
  ns_pins UNPINNED "example/crew-image:latest"
  doc 1
  [ "$(ns_lines)" -eq 1 ]
  [[ $(ns_line) == "FAIL node-stack: "* ]]
  [ "$(grep -c '^FAIL' <<<"$output")" -eq 1 ]
}

@test "node-stack: a bad pins file never has its digest printed" {
  local up
  up=$(hex64 A)
  ns_pins "example/tailnet-image@sha256:$up" UNPINNED
  doc 1
  [[ $(ns_line) == "FAIL node-stack: "* ]]
  [[ $output != *"$up"* ]]
  [[ $stderr != *"$up"* ]]
}

@test "node-stack: a tree with no docker/node-stack.env is a warn, not a FAIL" {
  [ ! -e "$TREE/docker" ]
  doc 0
  [ "$(ns_lines)" -eq 1 ]
  [ "$(ns_line)" = "warn node-stack: no node stack in this tree" ]
  mkdir -p "$TREE/docker"
  doc 0
  [ "$(ns_line)" = "warn node-stack: no node stack in this tree" ]
}

@test "node-stack: the doctor's line is the line crewkit node stack check prints" {
  local b state
  b=$(hex64 b)
  for state in "UNPINNED UNPINNED" "UNPINNED example/crew-image@sha256:$b" "example/tailnet-image@sha256:$b example/crew-image@sha256:$b" "UNPINNED example/crew-image:latest"; do
    # shellcheck disable=SC2086  # two words on purpose
    ns_pins $state
    run --separate-stderr ck node stack check
    local want=$output
    doc "$([[ $want == FAIL* ]] && echo 1 || echo 0)"
    [ "$(ns_line)" = "$want" ]
  done
}

@test "node-stack: the doctor reads the pins file only: it writes nothing under the tree's docker/" {
  ns_pins UNPINNED UNPINNED
  cp "$TREE/docker/node-stack.env" "$BATS_TEST_TMPDIR/before.env"
  doc 0
  cmp "$TREE/docker/node-stack.env" "$BATS_TEST_TMPDIR/before.env"
  [ "$(find "$TREE/docker" -type f | wc -l | tr -d ' ')" -eq 1 ]
}

@test "node-stack: a dangling symlink for the pins file is FAIL node-stack, exit 1, the pins file cannot be read" {
  mkdir -p "$TREE/docker"
  ln -s "$BATS_TEST_TMPDIR/nowhere" "$TREE/docker/node-stack.env"
  doc 1
  [ "$(ns_lines)" -eq 1 ]
  [ "$(ns_line)" = "FAIL node-stack: the pins file cannot be read (missing, unreadable or not a regular file)" ]
}

@test "node-stack: an unreadable pins file is FAIL node-stack, exit 1" {
  ns_pins UNPINNED UNPINNED
  chmod 000 "$TREE/docker/node-stack.env"
  doc 1
  chmod 600 "$TREE/docker/node-stack.env"
  [[ $(ns_line) == "FAIL node-stack: the pins file cannot be read"* ]]
}

# --- session-dupes (two live sessions sharing an identity on this host) --------------------------

SD_ID1=0123abcd-session-one-fixture
SD_ID2=89abcdef-session-two-fixture

# sd_line: the session-dupes line of the doctor's output.
sd_line() { grep -E '^(ok|warn|FAIL) session-dupes:' <<<"$output"; }

# sd_only_fail: session-dupes is the one FAIL line of the run.
sd_only_fail() {
  [ "$(grep -c '^FAIL' <<<"$output")" -eq 1 ] || { echo "$output"; return 1; }
  [ "$(grep -c '^FAIL session-dupes:' <<<"$output")" -eq 1 ] || { echo "$output"; return 1; }
}

# sd_map LINE...: the wake.map of the test HOME, named by the wake.map setting, with these lines.
sd_map() {
  user_setting "wake.map: $HOME/wake.map"
  printf '%s\n' "$@" > "$HOME/wake.map"
}

# sd_proc PID ARGV...: a fake process under CK_PROC_ROOT with a NUL separated cmdline and a stat file.
sd_proc() {
  local pid=$1 d
  d=$CK_PROC_ROOT/$1
  shift
  mkdir -p "$d"
  printf '%s\0' "$@" > "$d/cmdline"
  printf '%s (claude) S 1 %s 0 0 0\n' "$pid" "$pid" > "$d/stat"
}

# sd_snapshot: the files and their checksums under the temp HOME and the state dirs (herdr.log, the
# stub's own call log, is left out).
sd_snapshot() {
  find "$HOME" "$PSTUB" "$CK_PROC_ROOT" "$XDG_STATE_HOME" 2>/dev/null | grep -v '/herdr.log$' | sort
  find "$HOME" "$PSTUB" "$CK_PROC_ROOT" "$XDG_STATE_HOME" -type f ! -name herdr.log -exec cksum {} + 2>/dev/null | sort
}

@test "session-dupes: a clean host is ok, with the detail that nothing is shared" {
  doc 0
  [ "$(sd_line)" = "ok session-dupes: no two live sessions share a name, single-holder role or session id" ]
}

@test "session-dupes: the line sits right after sendmessage-allow" {
  doc 0
  [[ $(order_of) == *"sendmessage-allow session-dupes hub-inbound "* ]]
}

@test "session-dupes: the same agent name in two herdr sessions is FAIL naming both panes and sessions, exit 1" {
  herdr_session local s1 0 1
  herdr_session local s2 0 1
  herdr_agent local s1 p1 alpha idle
  herdr_agent local s2 p2 alpha working
  doc 1
  [[ $(sd_line) == "FAIL session-dupes: "*"agent name alpha is held by 2 live agents (pane p1 in herdr session s1, pane p2 in herdr session s2)"* ]]
  sd_only_fail
}

@test "session-dupes: the same agent name twice in one herdr session is FAIL naming both panes" {
  herdr_session local s1 0 1
  herdr_agent local s1 p1 alpha idle
  herdr_agent local s1 p2 alpha idle
  doc 1
  [[ $(sd_line) == "FAIL session-dupes: "*"agent name alpha is held by 2 live agents (pane p1 in herdr session s1, pane p2 in herdr session s1)"* ]]
}

@test "session-dupes: two lead agents are FAIL, naming the role and both panes" {
  herdr_session local s1 0 1
  herdr_agent local s1 p1 alpha idle role=lead
  herdr_agent local s1 p2 beta idle role=lead
  doc 1
  [[ $(sd_line) == "FAIL session-dupes: "*lead*p1*p2* ]]
  sd_only_fail
}

@test "session-dupes: two bridge agents are FAIL, naming the role and both panes" {
  herdr_session local s1 0 1
  herdr_session local s2 0 1
  herdr_agent local s1 p1 alpha idle role=bridge
  herdr_agent local s2 p2 beta idle role=bridge
  doc 1
  [[ $(sd_line) == "FAIL session-dupes: "*bridge*p1*p2* ]]
  sd_only_fail
}

@test "session-dupes: two hand agents with different names are ok (hand may repeat)" {
  herdr_session local s1 0 1
  herdr_agent local s1 p1 alpha idle role=hand
  herdr_agent local s1 p2 beta idle role=hand
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: two builder agents with different names are ok (builder may repeat)" {
  herdr_session local s1 0 1
  herdr_agent local s1 p1 alpha idle role=builder
  herdr_agent local s1 p2 beta working role=builder
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: names that differ only in case are different names, so ok" {
  herdr_session local s1 0 1
  herdr_agent local s1 p1 Alpha idle
  herdr_agent local s1 p2 alpha idle
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: a done agent with the same name is not counted" {
  herdr_session local s1 0 1
  herdr_agent local s1 p1 alpha idle
  herdr_agent local s1 p2 alpha done
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: a done agent holding a single-holder role is not counted" {
  herdr_session local s1 0 1
  herdr_agent local s1 p1 alpha idle role=lead
  herdr_agent local s1 p2 beta done role=lead
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: a stopped herdr session is not read" {
  herdr_session local s1 0 1
  herdr_session local s2 0 0
  herdr_agent local s1 p1 alpha idle role=lead
  herdr_agent local s2 p2 alpha idle role=lead
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: herdr absent from PATH is a warn naming herdr, never a FAIL on its own" {
  PATH=$(without herdr) run -1 --separate-stderr "$BASH" "$TREE/bin/crewkit" doctor
  [[ $(sd_line) == "warn session-dupes: "*herdr* ]]
  # the one FAIL is the missing herdr's pin, not this check
  [ "$(grep -c '^FAIL' <<<"$output")" -eq 1 ]
  [[ $output == *"FAIL pin-herdr:"* ]]
}

@test "session-dupes: a failing agent list is a warn naming herdr, exit 0, and herdr's stderr is not printed" {
  herdr_session local s1 0 1
  echo 'zz-herdr-private-words' > "$PSTUB/herdr/local/s1/list_fail"
  doc 0
  [[ $(sd_line) == "warn session-dupes: "*herdr* ]]
  [[ $output != *"zz-herdr-private-words"* ]]
}

@test "session-dupes: a failing session list is a warn naming herdr, exit 0, and herdr's stderr is not printed" {
  echo 'zz-herdr-private-words' > "$PSTUB/herdr/local/session_list_fail"
  doc 0
  [[ $(sd_line) == "warn session-dupes: "*herdr* ]]
  [[ $output != *"zz-herdr-private-words"* ]]
}

@test "session-dupes: a wake.map with one bus session on two lines is FAIL naming the bus name" {
  sd_map "hq-node $SD_ID1 -" "hq-node $SD_ID2 -"
  doc 1
  [[ $(sd_line) == "FAIL session-dupes: "*hq-node* ]]
  sd_only_fail
}

@test "session-dupes: a wake.map with one claude session id on two lines is FAIL naming both bus names, the id as 8 characters only" {
  sd_map "hq-a $SD_ID1 -" "hq-b $SD_ID1 -"
  doc 1
  [[ $(sd_line) == "FAIL session-dupes: "*hq-a*hq-b* ]]
  [[ $(sd_line) == *"0123abcd"* ]]
  [[ $output != *"$SD_ID1"* ]]
  [[ $stderr != *"$SD_ID1"* ]]
  [[ $output != *"0123abcd-"* ]]
}

@test "session-dupes: a wake.map with comments, blank lines and a commented-out duplicate is ok" {
  sd_map '# bus-session  claude-session  herdr-name' '' "hq-a $SD_ID1 -" '   ' "# hq-a $SD_ID1 -" "hq-b $SD_ID2 -"
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: a wake.map comment written with no space after the # is not read either" {
  sd_map "hq-a $SD_ID1 -" "#hq-a $SD_ID2 -" "#hq-b $SD_ID1 -"
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: a wake.map that repeats the - placeholder for the session id is ok" {
  sd_map 'hq-a - alpha' 'hq-b - beta'
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: a missing or an empty wake.map is ok, with no warn" {
  user_setting "wake.map: $HOME/wake.map"
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
  : > "$HOME/wake.map"
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: two claude processes with one --resume id are FAIL naming both pids and the id's first 8 characters" {
  sd_proc 4101 claude --resume "$SD_ID1"
  sd_proc 4102 claude --resume "$SD_ID1"
  doc 1
  [[ $(sd_line) == "FAIL session-dupes: "*"claude session 0123abcd is run by 2 processes (pids 4101 and 4102)"* ]]
  [[ $output != *"$SD_ID1"* ]]
  sd_only_fail
}

@test "session-dupes: the --resume=<id> form is read too, and the claude path's basename counts" {
  sd_proc 4101 /usr/local/bin/claude "--resume=$SD_ID1"
  sd_proc 4102 claude --resume "$SD_ID1"
  doc 1
  [[ $(sd_line) == "FAIL session-dupes: "*"claude session 0123abcd is run by 2 processes (pids 4101 and 4102)"* ]]
}

@test "session-dupes: claude processes with different --resume ids are ok" {
  sd_proc 4101 claude --resume "$SD_ID1"
  sd_proc 4102 claude --resume "$SD_ID2"
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: a non-claude process with the same --resume text is ignored" {
  sd_proc 4101 claude --resume "$SD_ID1"
  sd_proc 4102 othertool --resume "$SD_ID1"
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: a zombie claude process is not counted" {
  sd_proc 4101 claude --resume "$SD_ID1"
  sd_proc 4102 claude --resume "$SD_ID1"
  printf '4102 (claude) Z 1 4102 0 0 0\n' > "$CK_PROC_ROOT/4102/stat"
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: claude processes with no --resume are ignored" {
  sd_proc 4101 claude
  sd_proc 4102 claude
  sd_proc 4103 claude --model sonnet
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: on macOS the process view is skipped with a warn that says so" {
  stub uname 'echo Darwin'
  sd_proc 4101 claude --resume "$SD_ID1"
  sd_proc 4102 claude --resume "$SD_ID1"
  doc 0
  [ "$(sd_line)" = "warn session-dupes: process view not checked on macOS" ]
}

@test "session-dupes: on macOS a herdr or wake.map duplicate is still FAIL, and the detail ends with the note" {
  stub uname 'echo Darwin'
  sd_map "hq-node $SD_ID1 -" "hq-node $SD_ID2 -"
  doc 1
  [[ $(sd_line) == "FAIL session-dupes: "*hq-node*"process view not checked on macOS" ]]
}

@test "session-dupes: with herdr absent a process duplicate is still FAIL" {
  sd_proc 4101 claude --resume "$SD_ID1"
  sd_proc 4102 claude --resume "$SD_ID1"
  PATH=$(without herdr) run -1 --separate-stderr "$BASH" "$TREE/bin/crewkit" doctor
  [[ $(sd_line) == "FAIL session-dupes: "*"claude session 0123abcd is run by 2 processes (pids 4101 and 4102)"* ]]
}

@test "session-dupes: with herdr absent a wake.map duplicate is still FAIL" {
  sd_map "hq-node $SD_ID1 -" "hq-node $SD_ID2 -"
  PATH=$(without herdr) run -1 --separate-stderr "$BASH" "$TREE/bin/crewkit" doctor
  [[ $(sd_line) == "FAIL session-dupes: "*hq-node* ]]
}

@test "session-dupes: findings from the three views are joined in one detail with \"; \"" {
  herdr_session local s1 0 1
  herdr_agent local s1 p1 alpha idle
  herdr_agent local s1 p2 alpha idle
  sd_map "hq-node $SD_ID1 -" "hq-node $SD_ID2 -"
  sd_proc 4101 claude --resume "$SD_ID1"
  sd_proc 4102 claude --resume "$SD_ID1"
  doc 1
  [ "$(grep -c '^FAIL session-dupes:' <<<"$output")" -eq 1 ]
  [[ $(sd_line) == *"agent name alpha"*"; "*hq-node*"; "*"claude session 0123abcd"* ]]
}

@test "session-dupes: the check never writes: the temp HOME and the state dirs are the same after a FAIL run" {
  herdr_session local s1 0 1
  herdr_agent local s1 p1 alpha idle
  herdr_agent local s1 p2 alpha idle
  sd_map "hq-node $SD_ID1 -" "hq-node $SD_ID2 -"
  sd_proc 4101 claude --resume "$SD_ID1"
  sd_proc 4102 claude --resume "$SD_ID1"
  sd_snapshot > "$BATS_TEST_TMPDIR/snap.before"
  [ -s "$BATS_TEST_TMPDIR/snap.before" ]
  doc 1
  [[ $(sd_line) == "FAIL session-dupes: "* ]]
  sd_snapshot > "$BATS_TEST_TMPDIR/snap.after"
  cmp "$BATS_TEST_TMPDIR/snap.before" "$BATS_TEST_TMPDIR/snap.after"
}

@test "session-dupes: the other checks' lines are the same with and without a duplicate" {
  doc 0
  local clean
  clean=$(grep -v ' session-dupes:' <<<"$output")
  herdr_session local s1 0 1
  herdr_agent local s1 p1 alpha idle
  herdr_agent local s1 p2 alpha idle
  doc 1
  [[ $(sd_line) == "FAIL session-dupes: "* ]]
  [ "$(grep -v ' session-dupes:' <<<"$output")" = "$clean" ]
}

@test "session-dupes: a herdr that lists no sessions at all is ok, not unreadable" {
  rm -rf "$PSTUB/herdr/local"
  mkdir -p "$PSTUB/herdr/local"
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: two live agents with no name yet are not one name" {
  herdr_session local s1 0 1
  herdr_agent local s1 p1 - idle
  herdr_agent local s1 p2 - idle
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}

@test "session-dupes: a role that is only part of lead or bridge is not a single-holder role" {
  herdr_session local s1 0 1
  herdr_agent local s1 p1 alpha idle role=lea
  herdr_agent local s1 p2 beta idle role=lea
  herdr_agent local s1 p3 gamma idle role=ridge
  herdr_agent local s1 p4 delta idle role=ridge
  doc 0
  [[ $(sd_line) == "ok session-dupes: "* ]]
}
