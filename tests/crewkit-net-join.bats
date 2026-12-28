#!/usr/bin/env bats
# libexec/crewkit-net-join: `crewkit net join --mode userspace|system|container --node NAME
# --model FILE (--key-file FILE | --key-env NAME) [--dry-run]` puts one node on the tailnet with the
# owner's key.
#
# Every test runs in the temp HOME of ck_setup with a stub `tailscale` first on PATH. The stub
# answers `version` and `status --json` the way the doctor tests' stub does (plus .Self.Tags), and
# for `up` records, to $BATS_TEST_TMPDIR/up.calls: the full argv, the environment, and, for the
# `--auth-key=file:PATH` argument, the path, the mode of the file and of its directory, and whether
# the file had content at call time (never the content). Every call (socket argument stripped) is
# logged to ts.all and every call's environment to ts.env. The key is a clearly fake sentinel; the
# tests count it, never print it. Nothing here touches a real host, key or coordinator.
#
# Controls (files in $BATS_TEST_TMPDIR, set by the tests): ts.version (tool and daemon version),
# ts.tun, ts.tags (JSON array, .Self.Tags), ts.state_before (BackendState before `up` has run;
# Running when absent), ts.state_after (BackendState once `up` has run), ts.nostate (present: the
# status JSON has no BackendState string), ts.upfail (exit code of `up`), ts.statusrc (exit code of
# `status --json`, which then prints nothing). Every call also logs "NAME COUNT" to ts.tmpcount: how
# many entries the directories directly under $TMPDIR hold at that moment (the --key-env temp key).
#
# The temp key file of --key-env, and the private copy of a --key-file (amendment 3), are made with
# mktemp, so TMPDIR is pointed at a directory the tests own and compare before and after. The stub
# also logs "keyfile-sum: <cksum of the file up was given>" (a checksum, never the content), and when
# ts.swap holds a path, overwrites that file with a different sentinel before reading its file: argument.
#
# `up` ARGV ORDER (amendment 3), which the implementation must follow:
#   [--socket=S] up --timeout=60s --login-server=URL --auth-key=file:PATH --hostname=NODE
#   --accept-dns=false --accept-routes=false [--ssh | --shields-up]
# that is, --timeout=60s comes right after `up`, before --login-server.
#
# CONTAINER MODE runs nothing on the host but `docker`: every client call is
# `docker compose -p crewkit-node exec -T tailnet ...`. `up` is one such call,
# `sh -c SCRIPT crewkit-join <up args without --auth-key>`, with the key as one line on stdin; SCRIPT
# appends --auth-key=file:PATH as the LAST argument. The stub `docker` (dk_stub) records each call
# (dk.all, the script shown as SCRIPT), its environment (dk.env), its cwd and COMPOSE_* count
# (dk.cwd), the number of entries in the host's $TMPDIR (dk.tmp), the script (dk.script), the sh
# call's stdin (dk.stdin), any other call's stdin (dk.stdin.other) and the script's exit status
# (dk.shrc). It REALLY runs SCRIPT with /bin/sh, under umask 022, with a clean environment, TMPDIR
# $D/sidetmp and the tailscale stub above (in $D/side) first on PATH. The sidecar's /dev/shm is played
# by $D/shm (SCRIPT's "/dev/shm/" is rewritten to it; dk.script keeps the original). The host's `tailscale` is then
# a guard that only records to host.ts. Controls: dk.versionrc (exit code of `compose version`),
# dk.statusraw (printed instead of the status JSON), ts.upkill (`up` sends TERM to its parent sh).

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers

SENT='JOINKEY-SENTINEL-0123456789abcdef'
LS='https://hs.example.test'
EXEC='compose -p crewkit-node exec -T tailnet'

# stub NAME BODY: an executable NAME on the test PATH.
stub() { rm -f "$BATS_TEST_TMPDIR/bin/$1"; printf '#!/bin/sh\n%s\n' "$2" > "$BATS_TEST_TMPDIR/bin/$1"; chmod +x "$BATS_TEST_TMPDIR/bin/$1"; }

setup() {
  ck_setup
  FLEET="$BATS_TEST_DIRNAME/fixtures/net/fleet.json"
  ONE="$BATS_TEST_DIRNAME/fixtures/net/one-crew.json"
  D=$BATS_TEST_TMPDIR
  mkdir -p "$D/tmp" "$D/keys"
  export TMPDIR="$D/tmp"
  # shellcheck disable=SC2016  # $1 is for the stub's own shell
  stub uname 'case "${1:-}" in -s) echo Linux ;; -m) echo x86_64 ;; -n) echo stubhost ;; *) echo Linux ;; esac'
  # The doctor (the join's preflight) also runs the other tools' checks: none of them may reach a real tool.
  local t
  # docker is never the real one either; container mode's prep replaces this with dk_stub.
  for t in claude herdr rtk bitc claude-memsync pgrep docker; do stub "$t" 'exit 2'; done
}

# ts_stub VERSION TUN [PATH]: the tailscale stub described in the header, at PATH (default: on the
# host's PATH).
ts_stub() {
  local d=$D body out=${3:-$D/bin/tailscale}
  printf '%s\n' "$1" > "$d/ts.version"
  printf '%s\n' "$2" > "$d/ts.tun"
  [[ -f $d/ts.tags ]] || echo '[]' > "$d/ts.tags"
  body=$(cat <<'EOS'
d=@D@
orig="$*"
s=none
case "$1" in
  --socket=*) s=${1#--socket=}; echo "$s" >> "$d/ts.sock"; shift ;;
esac
echo "$*" >> "$d/ts.all"
{ echo "== $*"; env | sort; } >> "$d/ts.env"
echo "$1 $(ls -A "$TMPDIR"/*/ 2>/dev/null | wc -l | tr -d ' ')" >> "$d/ts.tmpcount"
case "$1" in
  version) cat "$d/ts.version"; echo "  tailscale commit: abc" ;;
  status)
    if [ -f "$d/ts.statusrc" ]; then exit "$(cat "$d/ts.statusrc")"; fi
    st=Running
    if [ -f "$d/ts.upped" ]; then
      if [ -f "$d/ts.state_after" ]; then st=$(cat "$d/ts.state_after"); fi
    elif [ -f "$d/ts.state_before" ]; then
      st=$(cat "$d/ts.state_before")
    fi
    bs="\"BackendState\":\"$st\","
    if [ -f "$d/ts.nostate" ]; then bs=''; fi
    printf '{%s"TUN":%s,"Health":[],"Version":"%s","Self":{"Tags":%s}}\n' \
      "$bs" "$(cat "$d/ts.tun")" "$(cat "$d/ts.version")" "$(cat "$d/ts.tags")"
    ;;
  up)
    : > "$d/ts.upped"
    {
      echo "argv: $orig"
      echo "env-begin"
      env | sort
      echo "env-end"
      for a in "$@"; do
        case "$a" in
          --auth-key=file:*)
            f=${a#--auth-key=file:}
            # ts.swap holds a path: replace that file's content BEFORE reading the file up was given
            if [ -f "$d/ts.swap" ]; then printf 'JOINKEY-SWAPPED-000\n' > "$(cat "$d/ts.swap")"; fi
            echo "keyfile: $f"
            echo "keyfile-sum: $(cksum < "$f" 2>/dev/null)"
            echo "keyfile-perm: $(ls -ld "$f" | cut -c1-10)"
            echo "keydir-perm: $(ls -ld "$(dirname "$f")" | cut -c1-10)"
            if [ -s "$f" ]; then echo "keyfile-content: present"; else echo "keyfile-content: absent"; fi
            ;;
        esac
      done
    } >> "$d/up.calls"
    if [ -f "$d/ts.upkill" ]; then kill -TERM "$PPID"; fi
    exit "$(cat "$d/ts.upfail" 2>/dev/null || echo 0)"
    ;;
  logout) echo "logout" >> "$d/ts.logout"; exit 0 ;;
  *) echo "$*" >> "$d/ts.calls"; exit 3 ;;
esac
EOS
)
  rm -f "$out"
  printf '#!/bin/sh\n%s\n' "${body//@D@/$d}" > "$out"
  chmod +x "$out"
}

# dk_stub: the stub docker of the header, and the directories of the sidecar it plays.
dk_stub() {
  local d=$D body
  mkdir -p "$d/side" "$d/sidetmp" "$d/shm"
  body=$(cat <<'EOS'
d=@D@
pre='compose -p crewkit-node exec -T tailnet'
{ echo "== $1"; env | sort; } >> "$d/dk.env"
printf '%s %s\n' "$PWD" "$(env | grep -c '^COMPOSE_')" >> "$d/dk.cwd"
ls -A "$d/tmp" | wc -l | tr -d ' ' >> "$d/dk.tmp"
if [ "$*" = "compose version" ]; then
  printf '%s\n' "$*" >> "$d/dk.all"
  cat >> "$d/dk.stdin.other"
  exit "$(cat "$d/dk.versionrc" 2>/dev/null || echo 0)"
fi
if [ "${1-} ${2-} ${3-} ${4-} ${5-} ${6-}" != "$pre" ]; then
  printf '%s\n' "$*" >> "$d/dk.all"
  exit 3
fi
shift 6
case "${1-}" in
  tailscale)
    printf '%s %s\n' "$pre" "$*" >> "$d/dk.all"
    cat >> "$d/dk.stdin.other"
    if [ "$*" = "tailscale status --json" ] && [ -f "$d/dk.statusraw" ]; then cat "$d/dk.statusraw"; exit 0; fi
    shift
    exec env -i PATH="$d/side:/usr/bin:/bin" TMPDIR="$d/sidetmp" "$d/side/tailscale" "$@"
    ;;
  sh)
    [ "${2-}" = -c ] || exit 3
    script=$3
    name=$4
    shift 4
    printf '%s sh -c SCRIPT %s %s\n' "$pre" "$name" "$*" >> "$d/dk.all"
    printf '%s\n' "$script" > "$d/dk.script"
    script=$(printf '%s\n' "$script" | sed "s|/dev/shm/|$d/shm/|g")
    cat > "$d/dk.stdin"
    # the umask of a container, not of the caller: SCRIPT has to set its own
    umask 022
    env -i PATH="$d/side:/usr/bin:/bin" TMPDIR="$d/sidetmp" /bin/sh -c "$script" "$name" "$@" < "$d/dk.stdin"
    rc=$?
    echo "$rc" > "$d/dk.shrc"
    exit "$rc"
    ;;
  *) printf '%s %s\n' "$pre" "$*" >> "$d/dk.all"; exit 3 ;;
esac
EOS
)
  stub docker "${body//@D@/$d}"
}

# hide_headscale: no headscale of this machine's is reachable (as in crewkit-doctor.bats).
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

# without NAME: a directory of links to every executable on PATH except those called NAME, printed
# (as in crewkit-doctor.bats), so PATH=$(without tailscale) reaches no real tailscale of this machine.
without() {
  local d="$BATS_TEST_TMPDIR/nopath-$1" p f
  mkdir -p "$d"
  local IFS=:
  for p in $PATH; do
    for f in "$p"/*; do
      [[ -x $f && ! -d $f && ${f##*/} != "$1" && ! -e "$d/${f##*/}" ]] && ln -s "$f" "$d/${f##*/}"
    done
  done
  printf '%s\n' "$d"
}

# defsock: the userspace client's socket when net.socket is unset.
defsock() { printf '%s\n' "$HOME/.local/state/crewkit/tailnet/tailscaled.sock"; }

# prep MODE [LOGIN_SERVER]: the settings, the stubs and the PATH of a node in MODE that is joined
# to nothing yet but whose client is up. The login server defaults to $LS; an empty second argument
# leaves net.login_server unset. In container mode the client is in the sidecar (dk_stub), net.socket
# is not set, and the host's tailscale is a guard.
prep() {
  local mode=$1 ls=${2-$LS} tun=false
  [[ $mode == system ]] && tun=true
  user_setting 'net.coordinator: headscale' "net.mode: $mode"
  [[ -z $ls ]] || user_setting "net.login_server: $ls"
  hide_headscale
  if [[ $mode == container ]]; then
    dk_stub
    ts_stub 9.9.9 false "$D/side/tailscale"
    stub tailscale "echo \"\$*\" >> \"$D/host.ts\"; exit 99"
  else
    ts_stub 9.9.9 "$tun"
  fi
}

# tags_json NODE: the JSON array the node's key carries (in a deliberately unsorted order).
tags_json() {
  case "$1" in
    mid-one) echo '["tag:node-mid-one","tag:crew-el"]' ;;
    pod-a) echo '["tag:node-pod-a","tag:crew-el"]' ;;
    hq-node) echo '["tag:mc"]' ;;
    run-1) echo '["tag:rented-bitc-build"]' ;;
  esac
}
# want_tags NODE: the expected tags, sorted, comma separated.
want_tags() { tags_json "$1" | jq -r 'sort | join(",")'; }
settags() { tags_json "$1" > "$D/ts.tags"; }

# tagset LINE: the tags after " tags " of a join line, sorted, comma separated.
tagset() { sed 's/.* tags //' <<<"$1" | tr ', ' '\n\n' | grep -v '^$' | sort | paste -sd, -; }

# mkkey: $KEY, a mode-0600 key file holding the sentinel on one line.
mkkey() {
  KEY="$D/keys/joinkey"
  printf '%s\n' "$SENT" > "$KEY"
  chmod 600 "$KEY"
}

# jn RC MODE NODE ARGS...: run the verb against the fleet model, expecting exit RC.
jn() { run -"$1" --separate-stderr ck net join --mode "$2" --node "$3" --model "$FLEET" "${@:4}" </dev/null; }

# joined MODE NODE: prep, tags, a good key file, a successful join.
joined() { prep "$1"; settags "$2"; mkkey; jn 0 "$1" "$2" --key-file "$KEY"; }

# sockarg MODE: the --socket argument the client is addressed with ("" in system and container mode).
sockarg() {
  case "$1" in
    userspace) echo "--socket=$(defsock)" ;;
  esac
}

# up_args NODE EXTRA...: container mode's up arguments, without --auth-key.
up_args() {
  local node=$1 x
  shift
  printf 'up --timeout=60s --login-server=%s --hostname=%s --accept-dns=false --accept-routes=false' "$LS" "$node"
  for x in "$@"; do printf ' %s' "$x"; done
}

# want_up MODE NODE KEYPATH EXTRA...: the argv line the stub records for `up`.
want_up() {
  local mode=$1 node=$2 key=$3 sock x
  shift 3
  if [[ $mode == container ]]; then
    printf 'argv: %s --auth-key=file:%s\n' "$(up_args "$node" "$@")" "$key"
    return
  fi
  sock=$(sockarg "$mode")
  printf 'argv: %s' "${sock:+$sock }up --timeout=60s --login-server=$LS --auth-key=file:$key --hostname=$node --accept-dns=false --accept-routes=false"
  for x in "$@"; do printf ' %s' "$x"; done
  printf '\n'
}

# dk_calls NODE EXTRA...: the four docker calls of a container join, in order, as dk.all has them.
dk_calls() {
  printf '%s\n' 'compose version' "$EXEC tailscale status --json" \
    "$EXEC sh -c SCRIPT crewkit-join $(up_args "$@")" "$EXEC tailscale status --json"
}

# dk_pre: the two docker calls of a preflight that got as far as the sidecar's status.
dk_pre() { printf '%s\n' 'compose version' "$EXEC tailscale status --json"; }

# side_private: inside the sidecar, up got a file of mode 0600 in a 0700 directory with content, and
# the file, its directory and everything else SCRIPT made are gone.
side_private() {
  local kf
  kf=$(upkf)
  [ -n "$kf" ]
  [ "$(grep -cx 'keyfile-perm: -rw-------' "$D/up.calls")" -eq 1 ]
  [ "$(grep -cx 'keydir-perm: drwx------' "$D/up.calls")" -eq 1 ]
  [ "$(grep -cx 'keyfile-content: present' "$D/up.calls")" -eq 1 ]
  [ ! -e "$kf" ]
  [ ! -e "$(dirname "$kf")" ]
  [ -z "$(ls -A "$D/sidetmp")" ]
  # in the sidecar's memory, which goes with the container even if SCRIPT is killed
  [[ $kf == "$D/shm/"* ]]
  [ -z "$(ls -A "$D/shm")" ]
}

# key_on_stdin: the sh call's stdin was the key as one line, up's file held exactly that, and no
# other docker call got anything on stdin.
key_on_stdin() {
  local sum
  sum=$(printf '%s\n' "$SENT" | cksum)
  [ "$(cksum < "$D/dk.stdin")" = "$sum" ]
  [ "$(grep -cFx -- "keyfile-sum: $sum" "$D/up.calls")" -eq 1 ]
  [ ! -s "$D/dk.stdin.other" ]
}

# pre_refused: after a container preflight refusal: no sh call, no up, no host tailscale, no leak.
pre_refused() {
  [ ! -e "$D/dk.script" ]
  no_up
  [ ! -e "$D/host.ts" ]
  [ "$(grep -c '^join: preflight passed' <<<"$output")" -eq 0 ]
  no_leak
}

# floor_tree VERSION: $TREE/libexec becomes links to the repo's, with TAILSCALE_MIN=VERSION.
floor_tree() {
  local f
  [[ -L $TREE/libexec ]] || return 1
  rm "$TREE/libexec"
  mkdir -p "$TREE/libexec/ck"
  for f in "$REPO/libexec"/*; do
    [[ ${f##*/} == ck ]] || ln -s "$f" "$TREE/libexec/${f##*/}"
  done
  for f in "$REPO/libexec/ck"/*; do
    [[ ${f##*/} == tailnet-floors.env ]] || ln -s "$f" "$TREE/libexec/ck/${f##*/}"
  done
  printf 'TAILSCALE_MIN=%s\nHEADSCALE_MIN=0.29.8\n' "$1" > "$TREE/libexec/ck/tailnet-floors.env"
}

# upkf: the file: path the stub's `up` call was given (with --key-file, a private copy, not the key).
upkf() { sed -n 's/^keyfile: //p' "$D/up.calls"; }

# kf_private KEY: with --key-file, up got a copy under $TMPDIR, not KEY: mode 0600 in a 0700 directory,
# with content at call time.
kf_private() {
  local kf
  kf=$(upkf)
  [ -n "$kf" ]
  [[ $kf == "$TMPDIR"/* ]]
  [ "$kf" != "$1" ]
  [ "$(grep -cx 'keyfile-perm: -rw-------' "$D/up.calls")" -eq 1 ]
  [ "$(grep -cx 'keydir-perm: drwx------' "$D/up.calls")" -eq 1 ]
  [ "$(grep -cx 'keyfile-content: present' "$D/up.calls")" -eq 1 ]
}

# child_stubs: find and dirname record their environment to $D/child.env, then run the real tool.
# The verb is then called directly (not through the dispatcher, which runs dirname itself).
child_stubs() {
  [ -x /usr/bin/find ] && [ -x /usr/bin/dirname ] || skip "no /usr/bin/find or /usr/bin/dirname to wrap"
  stub find "{ echo '== find'; env | sort; } >> \"$D/child.env\"; exec /usr/bin/find \"\$@\""
  stub dirname "{ echo '== dirname'; env | sort; } >> \"$D/child.env\"; exec /usr/bin/dirname \"\$@\""
}

# doctor_tree BODY: $TREE/libexec becomes a real directory of links to the repo's, except
# crewkit-doctor, a script that prints exactly the lines of BODY (one per line, may be empty).
doctor_tree() {
  local f n
  [[ -L $TREE/libexec ]] || return 1
  rm "$TREE/libexec"
  mkdir -p "$TREE/libexec"
  for f in "$REPO/libexec"/*; do
    n=${f##*/}
    [[ $n == crewkit-doctor ]] && continue
    ln -s "$f" "$TREE/libexec/$n"
  done
  { printf '#!/usr/bin/env bash\n'; printf 'cat <<'"'"'EOT'"'"'\n%s\nEOT\n' "$1"; } > "$TREE/libexec/crewkit-doctor"
  chmod +x "$TREE/libexec/crewkit-doctor"
}

# ok_line MODE NODE: the success line is there, with exactly the node's expected tags.
ok_line() {
  local l
  l=$(grep '^join: ok ' <<<"$output")
  [[ $l == "join: ok $2 ($1) tags "* ]]
  [ "$(tagset "$l")" = "$(want_tags "$2")" ]
}

# up_count: how many `up` calls the stub saw.
up_count() { [ -f "$D/up.calls" ] && grep -c '^argv: ' "$D/up.calls" || echo 0; }
no_up() { [ ! -e "$D/up.calls" ]; }

# no_leak: the sentinel is nowhere: output, stderr, any file under HOME or the temp dir (except the
# key file itself and the docker stub's own record of the sh call's stdin), the argv and environment
# logs. Counts only.
no_leak() {
  local n f
  [ "$(grep -cF -- "$SENT" <<<"$output")" -eq 0 ]
  [ "$(grep -cF -- "$SENT" <<<"$stderr")" -eq 0 ]
  n=$(grep -rlF --exclude=joinkey --exclude=dk.stdin -- "$SENT" "$HOME" "$D" 2>/dev/null | wc -l)
  [ "$n" -eq 0 ]
  for f in up.calls ts.all ts.env; do
    [ ! -e "$D/$f" ] || [ "$(grep -cF -- "$SENT" "$D/$f")" -eq 0 ]
  done
}

# home_list: every path under HOME, sorted.
home_list() { find "$HOME" | sort; }

# ---------------------------------------------------------------------------------------------
# 1. Happy paths, one per mode and role.

@test "join: a member in system mode joins with --ssh, no --socket, and reports its tags" {
  joined system mid-one
  ok_line system mid-one
  [ "$(up_count)" -eq 1 ]
  [ "$(grep -cFx -- "$(want_up system mid-one "$(upkf)" --ssh)" "$D/up.calls")" -eq 1 ]
  [ "$(grep '^argv: ' "$D/up.calls" | grep -c -- '--socket')" -eq 0 ]
  kf_private "$KEY"
}

@test "join: the lead in userspace mode joins with --shields-up and the default socket" {
  joined userspace hq-node
  ok_line userspace hq-node
  [ "$(up_count)" -eq 1 ]
  [ "$(grep -cFx -- "$(want_up userspace hq-node "$(upkf)" --shields-up)" "$D/up.calls")" -eq 1 ]
}

@test "join: a container member runs preflight, up (with --ssh) and the post-check inside the sidecar" {
  joined container pod-a
  ok_line container pod-a
  [ "$(grep -cx 'join: preflight passed' <<<"$output")" -eq 1 ]
  [ "$(cat "$D/dk.all")" = "$(dk_calls pod-a --ssh)" ]
  [ "$(up_count)" -eq 1 ]
  [ "$(grep -cFx -- "$(want_up container pod-a "$(upkf)" --ssh)" "$D/up.calls")" -eq 1 ]
  side_private
  [ ! -e "$D/host.ts" ]
  [ ! -e "$D/ts.sock" ]
}

@test "join: a rented node in container mode joins with --shields-up inside the sidecar" {
  joined container run-1
  ok_line container run-1
  [ "$(cat "$D/dk.all")" = "$(dk_calls run-1 --shields-up)" ]
  [ "$(grep -cFx -- "$(want_up container run-1 "$(upkf)" --shields-up)" "$D/up.calls")" -eq 1 ]
  side_private
  [ ! -e "$D/host.ts" ]
}

@test "join: a lead in container mode joins with --shields-up and no --ssh" {
  jq '.nodes["hq-node"].mode = "container"' "$FLEET" > "$D/lead.json"
  FLEET=$D/lead.json
  joined container hq-node
  ok_line container hq-node
  [ "$(cat "$D/dk.all")" = "$(dk_calls hq-node --shields-up)" ]
  [ "$(grep -cFx -- "$(want_up container hq-node "$(upkf)" --shields-up)" "$D/up.calls")" -eq 1 ]
}

@test "join: a key file of mode 0400 is accepted" {
  prep system; settags mid-one; mkkey; chmod 400 "$KEY"
  jn 0 system mid-one --key-file "$KEY"
  ok_line system mid-one
}

# ---------------------------------------------------------------------------------------------
# 2. Forbidden flags.

@test "join: no role's up call has --advertise-tags, --advertise-routes, --advertise-exit-node, --exit-node, --reset or --force-reauth" {
  local row mode node flag
  # container rows last: their prep leaves the host's tailscale as a guard.
  for row in "system mid-one" "userspace hq-node" "container pod-a" "container run-1"; do
    read -r mode node <<<"$row"
    rm -f "$D/up.calls" "$D/ts.upped"
    prep "$mode"; settags "$node"; mkkey
    jn 0 "$mode" "$node" --key-file "$KEY"
    [ "$(up_count)" -eq 1 ]
    for flag in --advertise-tags --advertise-routes --advertise-exit-node --exit-node --reset --force-reauth; do
      [ "$(grep '^argv: ' "$D/up.calls" | grep -c -- "$flag")" -eq 0 ]
    done
    [ "$(grep '^argv: ' "$D/up.calls" | grep -c -- ' up --timeout=60s --login-server=')" -eq 1 ]
    [ "$(grep '^argv: ' "$D/up.calls" | grep -c -- '--timeout=')" -eq 1 ]
    [ "$(grep '^argv: ' "$D/up.calls" | grep -c -- '--accept-dns=false')" -eq 1 ]
    [ "$(grep '^argv: ' "$D/up.calls" | grep -c -- '--accept-routes=false')" -eq 1 ]
  done
}

@test "join: the lead and a rented node are not Tailscale SSH servers, and a member has no --shields-up" {
  joined userspace hq-node
  [ "$(grep '^argv: ' "$D/up.calls" | grep -c -- '--ssh')" -eq 0 ]
  rm -f "$D/up.calls" "$D/ts.upped"
  joined container run-1
  [ "$(grep '^argv: ' "$D/up.calls" | grep -c -- '--ssh')" -eq 0 ]
  rm -f "$D/up.calls" "$D/ts.upped"
  joined container pod-a
  [ "$(grep '^argv: ' "$D/up.calls" | grep -c -- '--shields-up')" -eq 0 ]
}

# ---------------------------------------------------------------------------------------------
# 3. Secrets: the key never leaves the file: provider.

@test "secret: with --key-file the sentinel is in no output, file, argv or environment, and up got it as file: with content" {
  joined system mid-one
  no_leak
  # up got a private copy under $TMPDIR, never the original path
  [ "$(grep '^argv: ' "$D/up.calls" | grep -c -- "--auth-key=file:$KEY")" -eq 0 ]
  [ "$(grep '^argv: ' "$D/up.calls" | grep -c -- "--auth-key=file:$TMPDIR/")" -eq 1 ]
  kf_private "$KEY"
  [ "$(grep -c -- '--auth-key=' "$D/ts.all")" -eq "$(grep -c -- '--auth-key=file:' "$D/ts.all")" ]
  [ "$(grep -c -- 'JOINKEY-' "$D/ts.all")" -eq 0 ]
  # the key file is untouched
  [ "$(cat "$KEY")" = "$SENT" ]
}

@test "secret: with --key-env the sentinel is in no output, file, argv or environment, and up got it as file: with content" {
  prep system; settags mid-one
  export JOINKEY="$SENT"
  jn 0 system mid-one --key-env JOINKEY
  ok_line system mid-one
  no_leak
  [ "$(grep '^argv: ' "$D/up.calls" | grep -c -- '--auth-key=file:')" -eq 1 ]
  [ "$(grep -cx 'keyfile-content: present' "$D/up.calls")" -eq 1 ]
  [ "$(grep -c -- 'JOINKEY-' "$D/ts.all")" -eq 0 ]
  [ "$(grep '^argv: ' "$D/up.calls" | grep -c -- 'JOINKEY')" -eq 0 ]
}

# ---------------------------------------------------------------------------------------------
# 4. --key-env: unset before any child, a private temp file for the up call only.

@test "key-env: the variable is unset before any child starts, so neither the doctor's nor tailscale's environment has it" {
  prep system; settags mid-one
  export JOINKEY="$SENT"
  jn 0 system mid-one --key-env JOINKEY
  # the doctor child ran (version and status calls) and so did up: the check is not vacuous
  [ "$(grep -c '^== ' "$D/ts.env")" -ge 3 ]
  [ "$(grep -c '^== up ' "$D/ts.env")" -eq 1 ]
  [ "$(grep -c '^JOINKEY=' "$D/ts.env")" -eq 0 ]
  [ "$(grep -c '^JOINKEY=' "$D/up.calls")" -eq 0 ]
}

@test "key-env: the temp key file is mode 0600 in a 0700 directory during up, and both are gone after" {
  local before kf
  prep system; settags mid-one
  export JOINKEY="$SENT"
  before=$(ls -A "$TMPDIR" | wc -l)
  jn 0 system mid-one --key-env JOINKEY
  [ "$(grep -cx 'keyfile-perm: -rw-------' "$D/up.calls")" -eq 1 ]
  [ "$(grep -cx 'keydir-perm: drwx------' "$D/up.calls")" -eq 1 ]
  kf=$(sed -n 's/^keyfile: //p' "$D/up.calls")
  [ -n "$kf" ]
  [ ! -e "$kf" ]
  [ ! -e "$(dirname "$kf")" ]
  [ "$(ls -A "$TMPDIR" | wc -l)" -eq "$before" ]
}

@test "key-env: after a failing up (exit 1) the temp key file and its directory are gone too" {
  local before kf
  prep system; settags mid-one
  echo 1 > "$D/ts.upfail"
  export JOINKEY="$SENT"
  before=$(ls -A "$TMPDIR" | wc -l)
  jn 1 system mid-one --key-env JOINKEY
  [ "$(grep -cx 'keyfile-perm: -rw-------' "$D/up.calls")" -eq 1 ]
  [ "$(grep -cx 'keydir-perm: drwx------' "$D/up.calls")" -eq 1 ]
  kf=$(sed -n 's/^keyfile: //p' "$D/up.calls")
  [ -n "$kf" ]
  [ ! -e "$kf" ]
  [ ! -e "$(dirname "$kf")" ]
  [ "$(ls -A "$TMPDIR" | wc -l)" -eq "$before" ]
  no_leak
}

@test "key-env: no child of the verb (find, dirname) has the variable in its environment" {
  local n
  [ -x /usr/bin/find ] && [ -x /usr/bin/dirname ] || skip "no /usr/bin/find or /usr/bin/dirname to wrap"
  prep system; settags mid-one
  # The stubs record their environment, then run the real tool. The verb is called directly, so the
  # dispatcher (which runs dirname itself, before the verb starts) is not involved.
  child_stubs
  run -0 --separate-stderr env JOINKEY="$SENT" CK_ROOT="$TREE" "$BASH" "$TREE/libexec/crewkit-net-join" \
    --mode system --node mid-one --model "$FLEET" --key-env JOINKEY
  [ "$(grep -c '^join: ok ' <<<"$output")" -eq 1 ]
  # the stubs really ran (settings.sh runs find), so the check below is not vacuous
  n=$(grep -c '^== ' "$D/child.env")
  [ "$n" -gt 0 ]
  [ "$(grep -c '^JOINKEY=' "$D/child.env")" -eq 0 ]
  [ "$(grep -cF -- "$SENT" "$D/child.env")" -eq 0 ]
  no_leak
}

@test "key-env: the temp key file does not exist for the preflight (version, status), only for up" {
  local pre
  prep system; settags mid-one
  export JOINKEY="$SENT"
  jn 0 system mid-one --key-env JOINKEY
  [ "$(grep -c '^up ' "$D/ts.tmpcount")" -eq 1 ]
  [ "$(grep '^up ' "$D/ts.tmpcount")" = "up 1" ]
  # every call before up: the doctor's status call (it reads the daemon's version from it, so no version call)
  pre=$(sed '/^up /,$d' "$D/ts.tmpcount")
  [ "$(grep -c '^\(version\|status\) ' <<<"$pre")" -ge 1 ]
  [ "$(grep -vc ' 0$' <<<"$pre")" -eq 0 ]
}

# 4b. --key-file: the checked content is copied into a private temp directory for the up call only.

@test "key-file: up gets a copy under TMPDIR (mode 0600 in a 0700 directory, with content), not the original path" {
  joined system mid-one
  kf_private "$KEY"
  [ "$(grep -cF -- "file:$KEY" "$D/up.calls")" -eq 0 ]
  [ "$(cat "$KEY")" = "$SENT" ]
}

@test "key-file: the copy does not exist for the preflight (version, status), only for up; and both are gone after" {
  local before kf pre
  prep system; settags mid-one; mkkey
  before=$(ls -A "$TMPDIR" | wc -l)
  jn 0 system mid-one --key-file "$KEY"
  [ "$(grep '^up ' "$D/ts.tmpcount")" = "up 1" ]
  pre=$(sed '/^up /,$d' "$D/ts.tmpcount")
  [ "$(grep -c '^\(version\|status\) ' <<<"$pre")" -ge 1 ]
  [ "$(grep -vc ' 0$' <<<"$pre")" -eq 0 ]
  kf=$(upkf)
  [ -n "$kf" ]
  [ ! -e "$kf" ]
  [ ! -e "$(dirname "$kf")" ]
  [ "$(ls -A "$TMPDIR" | wc -l)" -eq "$before" ]
}

@test "key-file: after a failing up (exit 1) the copy and its directory are gone too, and the original is untouched" {
  local before kf
  prep system; settags mid-one; mkkey
  echo 1 > "$D/ts.upfail"
  before=$(ls -A "$TMPDIR" | wc -l)
  jn 1 system mid-one --key-file "$KEY"
  kf_private "$KEY"
  kf=$(upkf)
  [ ! -e "$kf" ]
  [ ! -e "$(dirname "$kf")" ]
  [ "$(ls -A "$TMPDIR" | wc -l)" -eq "$before" ]
  [ "$(cat "$KEY")" = "$SENT" ]
  no_leak
}

@test "key-file: a swap of the original after the check changes nothing: up reads the checked content" {
  prep system; settags mid-one; mkkey
  cksum < "$KEY" > "$D/sum.expected"
  printf '%s\n' "$KEY" > "$D/ts.swap"
  jn 0 system mid-one --key-file "$KEY"
  # the stub really swapped the original (its checksum differs now), before reading its file: argument
  [ "$(cksum < "$KEY")" != "$(cat "$D/sum.expected")" ]
  kf_private "$KEY"
  [ "$(grep -cFx -- "keyfile-sum: $(cat "$D/sum.expected")" "$D/up.calls")" -eq 1 ]
}

@test "key-env: an inherited SHELLOPTS=allexport does not export the key to any child (find, dirname, doctor, tailscale)" {
  local f
  prep system; settags mid-one
  child_stubs
  run -0 --separate-stderr env SHELLOPTS=allexport JOINKEY="$SENT" CK_ROOT="$TREE" "$BASH" "$TREE/libexec/crewkit-net-join" \
    --mode system --node mid-one --model "$FLEET" --key-env JOINKEY
  [ "$(grep -c '^join: ok ' <<<"$output")" -eq 1 ]
  # the stubs and up really ran, so the checks below are not vacuous
  [ "$(grep -c '^== ' "$D/child.env")" -gt 0 ]
  [ "$(grep -c '^== up ' "$D/ts.env")" -eq 1 ]
  for f in child.env ts.env up.calls; do
    [ "$(grep -cF -- "$SENT" "$D/$f")" -eq 0 ]
    [ "$(grep -c '^val=' "$D/$f")" -eq 0 ]
    [ "$(grep -c '^JOINKEY=' "$D/$f")" -eq 0 ]
  done
  [ "$(grep -cF -- "$SENT" <<<"$output")" -eq 0 ]
  [ "$(grep -cF -- "$SENT" <<<"$stderr")" -eq 0 ]
  no_leak
}

# ---------------------------------------------------------------------------------------------
# 5. Key-file refusals (65), key-source usage (64).

# key_refused: exit 65 was expected by jn; no up call, nothing leaked.
key_refused() {
  no_up
  [ -n "$stderr" ]
  no_leak
}

@test "key-file: a mode 0644 file is refused with 65 and no up call" {
  prep system; settags mid-one; mkkey; chmod 644 "$KEY"
  jn 65 system mid-one --key-file "$KEY"
  key_refused
}

@test "key-file: a mode 0660 file is refused with 65 and no up call" {
  prep system; settags mid-one; mkkey; chmod 660 "$KEY"
  jn 65 system mid-one --key-file "$KEY"
  key_refused
}

@test "key-file: a mode 0640 file is refused with 65 and no up call" {
  prep system; settags mid-one; mkkey; chmod 640 "$KEY"
  jn 65 system mid-one --key-file "$KEY"
  key_refused
}

@test "key-file: a mode 0440 file is refused with 65 and no up call" {
  prep system; settags mid-one; mkkey; chmod 440 "$KEY"
  jn 65 system mid-one --key-file "$KEY"
  key_refused
}

@test "key-file: a mode 0604 file is refused with 65 and no up call" {
  prep system; settags mid-one; mkkey; chmod 604 "$KEY"
  jn 65 system mid-one --key-file "$KEY"
  key_refused
}

@test "key-file: a mode 0666 file is refused with 65 and no up call" {
  prep system; settags mid-one; mkkey; chmod 666 "$KEY"
  jn 65 system mid-one --key-file "$KEY"
  key_refused
}

@test "key-file: a symlink to a good file is refused with 65 and no up call" {
  prep system; settags mid-one; mkkey
  ln -s "$KEY" "$D/keys/link"
  jn 65 system mid-one --key-file "$D/keys/link"
  key_refused
}

@test "key-file: an empty file is refused with 65 and no up call" {
  prep system; settags mid-one; mkkey
  : > "$KEY"; chmod 600 "$KEY"
  jn 65 system mid-one --key-file "$KEY"
  key_refused
}

@test "key-file: a file of two lines is refused with 65 and no up call" {
  prep system; settags mid-one; mkkey
  printf '%s\n%s\n' "$SENT" "$SENT" > "$KEY"; chmod 600 "$KEY"
  jn 65 system mid-one --key-file "$KEY"
  key_refused
}

@test "key-file: a line over 512 bytes is refused with 65 and no up call" {
  prep system; settags mid-one; mkkey
  { head -c 513 /dev/zero | tr '\0' a; echo; } > "$KEY"; chmod 600 "$KEY"
  jn 65 system mid-one --key-file "$KEY"
  key_refused
}

@test "key-file: a directory is refused with 65 and no up call" {
  prep system; settags mid-one
  mkdir -m 700 "$D/keys/dir"
  jn 65 system mid-one --key-file "$D/keys/dir"
  key_refused
}

@test "key-file: a missing file is refused with 65 and no up call" {
  prep system; settags mid-one
  jn 65 system mid-one --key-file "$D/keys/absent"
  key_refused
}

@test "key-file: a file with an ACL (a + after the mode in ls -l) is refused with 65 and no up call" {
  prep system; settags mid-one; mkkey
  if [ "$(/usr/bin/uname -s 2>/dev/null)" = Darwin ]; then
    chmod +a "everyone allow read" "$KEY" || skip "chmod +a is not available here"
  elif command -v setfacl >/dev/null 2>&1; then
    setfacl -m u:nobody:r "$KEY" || skip "no ACL support here"
    [ "$(ls -ld "$KEY" | cut -c11)" = + ] || skip "no ACL support here"
  else
    skip "no ACL support here"
  fi
  # setfacl's mask shows as the group bits: set the mode back to 0600 so ONLY the ACL marker can refuse the file
  chmod 600 "$KEY"
  [ "$(ls -ld "$KEY" | cut -c1-11)" = '-rw-------+' ]
  jn 65 system mid-one --key-file "$KEY"
  key_refused
}

@test "key-file: a relative path is refused with 64 and no up call, even when the file exists there" {
  prep system; settags mid-one; mkkey
  cd "$D"
  [ -f keys/joinkey ]
  jn 64 system mid-one --key-file keys/joinkey
  no_up
  no_leak
}

@test "key source: both --key-file and --key-env is usage, 64, with no up call" {
  prep system; settags mid-one; mkkey
  export JOINKEY="$SENT"
  jn 64 system mid-one --key-file "$KEY" --key-env JOINKEY
  no_up
  no_leak
}

@test "key source: neither --key-file nor --key-env without --dry-run is usage, 64, with no up call" {
  prep system; settags mid-one
  jn 64 system mid-one
  no_up
}

# ---------------------------------------------------------------------------------------------
# 6. Mode against the model.

@test "mode: --mode system for the userspace lead is 65 naming both modes, with no up call" {
  prep userspace; settags hq-node; mkkey
  jn 65 system hq-node --key-file "$KEY"
  no_up
  [[ $output$stderr == *system* ]]
  [[ $output$stderr == *userspace* ]]
}

# ---------------------------------------------------------------------------------------------
# 7. Preflight: the doctor's net lines and the settings block the join (78) before any up.

@test "preflight: a daemon below the floor (FAIL net-client) is 78 with no up call" {
  prep system; settags mid-one; mkkey
  ts_stub 0.0.1 true
  jn 78 system mid-one --key-file "$KEY"
  no_up
  [[ $output$stderr == *net-client* ]]
  no_leak
}

@test "preflight: a TUN device that does not match the mode (FAIL net-mode) is 78 with no up call" {
  prep system; settags mid-one; mkkey
  ts_stub 9.9.9 false
  jn 78 system mid-one --key-file "$KEY"
  no_up
  [[ $output$stderr == *net-mode* ]]
}

@test "preflight: a userspace client that runs a TUN device (FAIL net-mode) is 78 with no up call" {
  prep userspace; settags hq-node; mkkey
  ts_stub 9.9.9 true
  jn 78 userspace hq-node --key-file "$KEY"
  no_up
}

@test "preflight: net.login_server unset is 78 with no up call" {
  prep system ''; settags mid-one; mkkey
  jn 78 system mid-one --key-file "$KEY"
  no_up
  [[ $output$stderr == *login_server* ]]
}

@test "preflight: an http:// login server is 78 with no up call" {
  prep system 'http://hs.example.test'; settags mid-one; mkkey
  jn 78 system mid-one --key-file "$KEY"
  no_up
}

@test "preflight: a login server with userinfo is 78 with no up call" {
  prep system 'https://someone@example.net'; settags mid-one; mkkey
  jn 78 system mid-one --key-file "$KEY"
  no_up
  # the fixture's userinfo is never echoed
  [ "$(grep -cF -- 'someone@' <<<"$output")" -eq 0 ]
  [ "$(grep -cF -- 'someone@' <<<"$stderr")" -eq 0 ]
  [ -n "$stderr" ]
}

@test "preflight: a doctor that stops after the net coordinator line (no net-client, no net-mode) is 78 with no up call" {
  prep system; settags mid-one; mkkey
  doctor_tree 'ok net: coordinator headscale, mode system (net.mode)'
  jn 78 system mid-one --key-file "$KEY"
  no_up
}

@test "preflight: a doctor with the net line and net-client but no net-mode line is 78 with no up call" {
  prep system; settags mid-one; mkkey
  doctor_tree 'ok net: coordinator headscale, mode system (net.mode)
ok net-client: tailscale 9.9.9'
  jn 78 system mid-one --key-file "$KEY"
  no_up
}

@test "preflight: a doctor with the net line and net-mode but no net-client line is 78 with no up call" {
  prep system; settags mid-one; mkkey
  doctor_tree 'ok net: coordinator headscale, mode system (net.mode)
ok net-mode: system (TUN device)'
  jn 78 system mid-one --key-file "$KEY"
  no_up
}

@test "preflight: a doctor with net-client and net-mode but no net coordinator line is 78 with no up call" {
  prep system; settags mid-one; mkkey
  doctor_tree 'ok net-client: tailscale 9.9.9
ok net-coordinator: joined
ok net-mode: system (TUN device)'
  jn 78 system mid-one --key-file "$KEY"
  no_up
}

@test "preflight: a doctor that prints the net line, net-client, net-coordinator and net-mode as ok lets the join through" {
  prep system; settags mid-one; mkkey
  doctor_tree 'ok net: coordinator headscale, mode system (net.mode)
ok net-client: tailscale 9.9.9
ok net-coordinator: joined
ok net-mode: system (TUN device)'
  jn 0 system mid-one --key-file "$KEY"
  ok_line system mid-one
  [ "$(up_count)" -eq 1 ]
}

@test "preflight: a login server with whitespace is 78 with no up call" {
  prep system 'https://hs example.test'; settags mid-one; mkkey
  jn 78 system mid-one --key-file "$KEY"
  no_up
}

@test "preflight: a client whose status call fails (no socket, nothing listening) is 78 with no up call" {
  prep userspace; settags hq-node; mkkey
  echo 1 > "$D/ts.statusrc"
  jn 78 userspace hq-node --key-file "$KEY"
  no_up
  [[ $stderr == *"start the client first"* ]]
}

@test "preflight: tailscale not on PATH (a PATH that holds no tailscale at all) is 78 with no up call" {
  prep system; settags mid-one; mkkey
  PATH=$(without tailscale) run -78 --separate-stderr ck net join --mode system --node mid-one --model "$FLEET" --key-file "$KEY"
  no_up
  [ ! -e "$D/ts.all" ]
}

@test "preflight: net.coordinator unset (no coordinator line from the doctor) is 78 with no up call" {
  prep system; settags mid-one; mkkey
  grep -v '^net.coordinator:' "$HOME/.claude/crewkit.md" > "$HOME/.claude/crewkit.md.new"
  mv "$HOME/.claude/crewkit.md.new" "$HOME/.claude/crewkit.md"
  [ "$(grep -c '^net.coordinator:' "$HOME/.claude/crewkit.md")" -eq 0 ]
  jn 78 system mid-one --key-file "$KEY"
  no_up
}

# ---------------------------------------------------------------------------------------------
# 7b. A node that has not joined yet is the one FAIL the preflight tolerates.

@test "preflight: a client in state NeedsLogin, Stopped or NoState before up joins (exit 0, one up call)" {
  local s
  for s in NeedsLogin Stopped NoState; do
    rm -f "$D/up.calls" "$D/ts.upped" "$D/ts.all"
    prep system; settags mid-one; mkkey
    echo "$s" > "$D/ts.state_before"
    jn 0 system mid-one --key-file "$KEY"
    ok_line system mid-one
    [ "$(up_count)" -eq 1 ]
    # the state the doctor saw really was the pre-up one
    [ "$(grep -c '^status ' "$D/ts.all")" -ge 2 ]
  done
}

@test "preflight: a client in state NeedsMachineAuth before up is 78 with no up call" {
  prep system; settags mid-one; mkkey
  echo NeedsMachineAuth > "$D/ts.state_before"
  jn 78 system mid-one --key-file "$KEY"
  no_up
  [[ $output$stderr == *net-coordinator* ]]
}

@test "preflight: a client in state Starting before up is 78 with no up call" {
  prep system; settags mid-one; mkkey
  echo Starting > "$D/ts.state_before"
  jn 78 system mid-one --key-file "$KEY"
  no_up
  [[ $output$stderr == *net-coordinator* ]]
}

@test "preflight: a status with no BackendState string (the doctor's 'not joined (state missing)') is 78 with no up call" {
  prep system; settags mid-one; mkkey
  : > "$D/ts.nostate"
  jn 78 system mid-one --key-file "$KEY"
  no_up
  [[ $output$stderr == *"state missing"* ]]
}

# ---------------------------------------------------------------------------------------------
# 8. Post-check and up failure (exit 1); the verb never logs the node out.

@test "post-check: an extra tag in .Self.Tags is exit 1 naming both sets, and no logout is called" {
  prep system; mkkey
  echo '["tag:crew-el","tag:node-mid-one","tag:extra-x"]' > "$D/ts.tags"
  jn 1 system mid-one --key-file "$KEY"
  [[ $output$stderr == *tag:extra-x* ]]
  [[ $output$stderr == *tag:crew-el* ]]
  [[ $output$stderr == *tag:node-mid-one* ]]
  [ ! -e "$D/ts.logout" ]
  [ "$(grep -c '^logout' "$D/ts.all")" -eq 0 ]
  no_leak
}

@test "post-check: a missing tag in .Self.Tags is exit 1 naming both sets, and no logout is called" {
  prep system; mkkey
  echo '["tag:crew-el"]' > "$D/ts.tags"
  jn 1 system mid-one --key-file "$KEY"
  [[ $output$stderr == *tag:crew-el* ]]
  [[ $output$stderr == *tag:node-mid-one* ]]
  [ "$(grep -c 'join: ok' <<<"$output")" -eq 0 ]
  [ ! -e "$D/ts.logout" ]
}

@test "post-check: no tags at all in .Self.Tags is exit 1 naming the expected set, and no logout is called" {
  prep system; mkkey
  echo '[]' > "$D/ts.tags"
  jn 1 system mid-one --key-file "$KEY"
  [[ $output$stderr == *tag:crew-el* ]]
  [[ $output$stderr == *tag:node-mid-one* ]]
  [ "$(grep -c 'join: ok' <<<"$output")" -eq 0 ]
  [ ! -e "$D/ts.logout" ]
}

@test "post-check: a BackendState that is not Running after up is exit 1, and no logout is called" {
  prep system; settags mid-one; mkkey
  echo NeedsLogin > "$D/ts.state_after"
  jn 1 system mid-one --key-file "$KEY"
  [ "$(up_count)" -eq 1 ]
  [ "$(grep -c 'join: ok' <<<"$output")" -eq 0 ]
  [ ! -e "$D/ts.logout" ]
}

@test "post-check: a failing tailscale up is exit 1 with no success line" {
  prep system; settags mid-one; mkkey
  echo 1 > "$D/ts.upfail"
  jn 1 system mid-one --key-file "$KEY"
  [ "$(up_count)" -eq 1 ]
  [ "$(grep -c 'join: ok' <<<"$output")" -eq 0 ]
  no_leak
}

# ---------------------------------------------------------------------------------------------
# 9. Expected tags come from the model, as a set.

@test "tags: a member's tag:crew-<crew> and tag:node-<node> match in either order" {
  prep system; mkkey
  echo '["tag:crew-el","tag:node-mid-one"]' > "$D/ts.tags"
  jn 0 system mid-one --key-file "$KEY"
  ok_line system mid-one
  rm -f "$D/up.calls" "$D/ts.upped" "$D/ts.all"
  echo '["tag:node-mid-one","tag:crew-el"]' > "$D/ts.tags"
  jn 0 system mid-one --key-file "$KEY"
  ok_line system mid-one
}

@test "tags: the lead expects tag:mc alone, so a member's tags on it are a mismatch" {
  prep userspace; mkkey
  echo '["tag:crew-el","tag:node-hq-node"]' > "$D/ts.tags"
  jn 1 userspace hq-node --key-file "$KEY"
  [[ $output$stderr == *tag:mc* ]]
}

@test "tags: a rented node expects tag:rented-<job> alone, so the target's tags on it are a mismatch" {
  prep container; mkkey
  echo '["tag:crew-el","tag:node-mid-one"]' > "$D/ts.tags"
  jn 1 container run-1 --key-file "$KEY"
  [[ $output$stderr == *tag:rented-bitc-build* ]]
}

# ---------------------------------------------------------------------------------------------
# 10. --dry-run: a plan, no tailscale, nothing created, key sources unread.

@test "dry-run: prints the plan with <key-file> and runs no tailscale at all" {
  local before
  prep system; settags mid-one
  before=$(ls -A "$TMPDIR" | wc -l)
  jn 0 system mid-one --dry-run
  [ ! -e "$D/ts.all" ]
  no_up
  [[ $output == *"--auth-key=file:<key-file>"* ]]
  [[ $output == *"--hostname=mid-one"* ]]
  [[ $output == *"--login-server=$LS"* ]]
  [[ $output == *"--ssh"* ]]
  [ "$(ls -A "$TMPDIR" | wc -l)" -eq "$before" ]
}

@test "dry-run: the lead's plan has --shields-up and the socket, and still runs no tailscale" {
  prep userspace; settags hq-node
  jn 0 userspace hq-node --dry-run
  [ ! -e "$D/ts.all" ]
  [[ $output == *"--shields-up"* ]]
  [[ $output == *"--auth-key=file:<key-file>"* ]]
  # the socket's path is never printed: the plan says --socket=<socket>
  [[ $output == *"--socket=<socket>"* ]]
  [ "$(grep -cF -- "$(defsock)" <<<"$output")" -eq 0 ]
  [ "$(grep -cF -- "tailscaled.sock" <<<"$output")" -eq 0 ]
}

@test "dry-run: the key sources are not read, so a bad key file and an unset variable are fine" {
  prep system; settags mid-one; mkkey; chmod 644 "$KEY"
  jn 0 system mid-one --dry-run --key-file "$KEY"
  no_leak
  [ ! -e "$D/ts.all" ]
  jn 0 system mid-one --dry-run --key-file "$D/keys/absent"
  jn 0 system mid-one --dry-run --key-env JOINKEY_UNSET
  [ ! -e "$D/ts.all" ]
}

@test "dry-run: with --key-env the named variable is unset too, so no child the dry run starts has it" {
  prep system; settags mid-one
  child_stubs
  run -0 --separate-stderr env JOINKEY="$SENT" CK_ROOT="$TREE" "$BASH" "$TREE/libexec/crewkit-net-join" \
    --mode system --node mid-one --model "$FLEET" --dry-run --key-env JOINKEY
  [[ $output == *"dry run"* ]]
  # the stubs really ran (settings.sh runs find), so the check below is not vacuous
  [ "$(grep -c '^== ' "$D/child.env")" -gt 0 ]
  [ "$(grep -c '^JOINKEY=' "$D/child.env")" -eq 0 ]
  [ "$(grep -cF -- "$SENT" "$D/child.env")" -eq 0 ]
  [ ! -e "$D/ts.all" ]
  [ "$(grep -cF -- "$SENT" <<<"$output")" -eq 0 ]
}

@test "dry-run: creates nothing under HOME" {
  local before after
  prep system; settags mid-one
  before=$(home_list)
  jn 0 system mid-one --dry-run
  after=$(home_list)
  [ "$before" = "$after" ]
}

# ---------------------------------------------------------------------------------------------
# 11. Usage and model.

@test "usage: a relative --model is 64" {
  prep system; mkkey
  run -64 --separate-stderr ck net join --mode system --node mid-one --model tests/fixtures/net/fleet.json --key-file "$KEY"
  no_up
}

@test "usage: an unknown node is 65" {
  prep system; mkkey
  jn 65 system no-such-node --key-file "$KEY"
  no_up
}

@test "usage: a mode word other than userspace, system or container is 64" {
  prep system; mkkey
  jn 64 sideways mid-one --key-file "$KEY"
  no_up
}

@test "usage: an unknown option is 64" {
  prep system; mkkey
  jn 64 system mid-one --key-file "$KEY" --frobnicate
  no_up
}

@test "usage: a missing --node or --model is 64" {
  prep system; mkkey
  run -64 --separate-stderr ck net join --mode system --model "$FLEET" --key-file "$KEY"
  run -64 --separate-stderr ck net join --mode system --node mid-one --key-file "$KEY"
  no_up
}

@test "usage: a model that is not a model is 65 with no up call" {
  prep system; mkkey
  echo '{}' > "$D/m.json"
  run -65 --separate-stderr ck net join --mode system --node mid-one --model "$D/m.json" --key-file "$KEY"
  no_up
}

# ---------------------------------------------------------------------------------------------
# 12. Nothing else.

@test "nothing else: no network tool runs, only version, status --json and up reach tailscale, and HOME is unchanged" {
  local t before after
  for t in curl wget nc scp rsync ssh; do
    stub "$t" "echo \"$t \$*\" >> \"$D/net.calls\"; exit 0"
  done
  : > "$PSTUB/ssh.log"
  prep system; settags mid-one; mkkey
  before=$(home_list)
  jn 0 system mid-one --key-file "$KEY"
  after=$(home_list)
  [ "$before" = "$after" ]
  [ ! -e "$D/net.calls" ]
  [ ! -s "$PSTUB/ssh.log" ]
  [ ! -e "$D/ts.calls" ]
  [ "$(grep -cvE '^(version|status --json|up )' "$D/ts.all")" -eq 0 ]
  [ "$(grep -c '^up ' "$D/ts.all")" -eq 1 ]
}

# ---------------------------------------------------------------------------------------------
# 13. Container mode: the key.

@test "container: with --key-file the key goes only on the sh call's stdin, into a 0600 file in a 0700 directory that is gone after" {
  joined container pod-a
  key_on_stdin
  side_private
  [ "$(cat "$KEY")" = "$SENT" ]
  no_leak
}

@test "container: with --key-env the key goes only on the sh call's stdin, and no docker call has the variable" {
  prep container; settags pod-a
  export JOINKEY="$SENT"
  jn 0 container pod-a --key-env JOINKEY
  ok_line container pod-a
  key_on_stdin
  side_private
  [ "$(grep -c '^== ' "$D/dk.env")" -eq 4 ]
  [ "$(grep -c '^JOINKEY=' "$D/dk.env")" -eq 0 ]
  no_leak
}

@test "container: an inherited SHELLOPTS=allexport does not export the key to docker" {
  prep container; settags pod-a
  run -0 --separate-stderr env SHELLOPTS=allexport JOINKEY="$SENT" CK_ROOT="$TREE" "$BASH" "$TREE/libexec/crewkit-net-join" \
    --mode container --node pod-a --model "$FLEET" --key-env JOINKEY </dev/null
  ok_line container pod-a
  key_on_stdin
  [ "$(grep -c '^== ' "$D/dk.env")" -eq 4 ]
  [ "$(grep -c '^val=' "$D/dk.env")" -eq 0 ]
  [ "$(grep -c '^JOINKEY=' "$D/dk.env")" -eq 0 ]
  no_leak
}

@test "container: no temp key file is made on the host, for --key-file or --key-env" {
  local src
  [ -x /usr/bin/mktemp ] || skip "no /usr/bin/mktemp to wrap"
  # records the host's mktemp calls (the sidecar's PATH does not hold this; bats's own is left out)
  stub mktemp "case \"\$*\" in *separate-stderr*) ;; *) echo \"\$*\" >> \"$D/host.mktemp\" ;; esac; exec /usr/bin/mktemp \"\$@\""
  for src in file env; do
    rm -f "$D/up.calls" "$D/ts.upped" "$D/dk.all" "$D/dk.tmp"
    prep container; settags pod-a
    if [[ $src == file ]]; then
      mkkey
      jn 0 container pod-a --key-file "$KEY"
    else
      export JOINKEY="$SENT"
      jn 0 container pod-a --key-env JOINKEY
    fi
    [ "$(grep -c . "$D/dk.tmp")" -eq 4 ]
    [ "$(grep -cvx 0 "$D/dk.tmp")" -eq 0 ]
    [ -z "$(ls -A "$TMPDIR")" ]
    [ ! -e "$D/host.mktemp" ]
  done
}

@test "container: SCRIPT holds neither the key nor any value from the host, and is the same for every node, key and server" {
  local v
  joined container pod-a
  cp "$D/dk.script" "$D/script.first"
  [ "$(grep -c 'mktemp -d' "$D/dk.script")" -ge 1 ]
  for v in "$SENT" "$LS" hs.example pod-a "$HOME" "$D" "$KEY"; do
    [ "$(grep -cF -- "$v" "$D/dk.script")" -eq 0 ]
  done
  rm -f "$D/up.calls" "$D/ts.upped"
  prep container 'https://other.example.test'; settags run-1; mkkey
  printf 'JOINKEY-OTHER-000\n' > "$KEY"
  jn 0 container run-1 --key-file "$KEY"
  cmp "$D/script.first" "$D/dk.script"
}

# 14. Container mode: what runs on the host.

@test "container: tailscale need not be on the host's PATH" {
  local p
  prep container; settags pod-a; mkkey
  rm "$D/bin/tailscale"
  p=$(without tailscale)
  [ -z "$(PATH=$p command -v tailscale)" ]
  PATH=$p run -0 --separate-stderr ck net join --mode container --node pod-a --model "$FLEET" --key-file "$KEY" </dev/null
  ok_line container pod-a
}

@test "container: the host's doctor is not run" {
  prep container; settags pod-a; mkkey
  doctor_tree ''
  printf '#!/usr/bin/env bash\n: > "%s"\nexit 1\n' "$D/doctor.ran" > "$TREE/libexec/crewkit-doctor"
  jn 0 container pod-a --key-file "$KEY"
  ok_line container pod-a
  [ ! -e "$D/doctor.ran" ]
}

@test "container: net.socket is ignored, relative or absolute, and no call has --socket" {
  local s
  for s in relative/unused.sock "$D/unused.sock"; do
    rm -f "$D/up.calls" "$D/ts.upped" "$D/dk.all"
    prep container; settags pod-a; mkkey
    user_setting "net.socket: $s"
    jn 0 container pod-a --key-file "$KEY"
    [ "$(cat "$D/dk.all")" = "$(dk_calls pod-a --ssh)" ]
    [ "$(grep -c -- '--socket' "$D/dk.all")" -eq 0 ]
    [ ! -e "$D/ts.sock" ]
    [ "$(grep -cF -- unused.sock <<<"$output$stderr")" -eq 0 ]
  done
}

@test "container: every docker call runs from / with every COMPOSE_* variable unset" {
  prep container; settags pod-a; mkkey
  mkdir -p "$D/proj"
  echo 'services: {}' > "$D/proj/compose.yml"
  cd "$D/proj"
  export COMPOSE_FILE="$D/proj/compose.yml" COMPOSE_PROJECT_NAME=other COMPOSE_PROFILES=x
  jn 0 container pod-a --key-file "$KEY"
  [ "$(grep -c . "$D/dk.cwd")" -eq 4 ]
  [ "$(grep -cvx '/ 0' "$D/dk.cwd")" -eq 0 ]
}

# 15. Container mode: the settings still required.

@test "container: net.coordinator unset or unknown is 78 naming it, with no docker call" {
  prep container; settags pod-a; mkkey
  grep -v '^net.coordinator:' "$HOME/.claude/crewkit.md" > "$HOME/.claude/crewkit.md.new"
  mv "$HOME/.claude/crewkit.md.new" "$HOME/.claude/crewkit.md"
  jn 78 container pod-a --key-file "$KEY"
  [[ $stderr == *net.coordinator* ]]
  [ ! -e "$D/dk.all" ]
  pre_refused
  user_setting 'net.coordinator: zerotier'
  jn 78 container pod-a --key-file "$KEY"
  [[ $stderr == *net.coordinator* ]]
  [ ! -e "$D/dk.all" ]
  pre_refused
}

@test "container: net.coordinator tailscale is accepted" {
  prep container; settags pod-a; mkkey
  user_setting 'net.coordinator: tailscale'
  jn 0 container pod-a --key-file "$KEY"
  ok_line container pod-a
}

@test "container: net.login_server unset or http is 78 naming it, with no docker call" {
  local ls
  for ls in '' 'http://hs.example.test'; do
    rm -f "$HOME/.claude/crewkit.md"
    prep container "$ls"; settags pod-a; mkkey
    jn 78 container pod-a --key-file "$KEY"
    [[ $stderr == *login_server* ]]
    [ ! -e "$D/dk.all" ]
    pre_refused
  done
}

@test "container: a net.mode that is not container is 78 naming it, with no docker call" {
  prep container; settags pod-a; mkkey
  user_setting 'net.mode: userspace'
  jn 78 container pod-a --key-file "$KEY"
  [[ $stderr == *"net.mode is userspace"* ]]
  [ ! -e "$D/dk.all" ]
  pre_refused
}

# 16. Container mode: the preflight.

@test "container preflight: no docker on PATH is 78 naming docker" {
  local p
  prep container; settags pod-a; mkkey
  p=$(without docker)
  [ -z "$(PATH=$p command -v docker)" ]
  PATH=$p run -78 --separate-stderr ck net join --mode container --node pod-a --model "$FLEET" --key-file "$KEY" </dev/null
  [[ $stderr == *docker* ]]
  [ ! -e "$D/dk.all" ]
  pre_refused
}

@test "container preflight: a failing docker compose version is 78 naming docker compose, and nothing else is asked" {
  prep container; settags pod-a; mkkey
  echo 1 > "$D/dk.versionrc"
  jn 78 container pod-a --key-file "$KEY"
  [[ $stderr == *"docker compose"* ]]
  [ "$(cat "$D/dk.all")" = "compose version" ]
  pre_refused
}

@test "container preflight: a sidecar that does not answer is 78 naming crewkit node up" {
  prep container; settags pod-a; mkkey
  echo 1 > "$D/ts.statusrc"
  jn 78 container pod-a --key-file "$KEY"
  [[ $stderr == *"crewkit node up"* ]]
  [ "$(cat "$D/dk.all")" = "$(dk_pre)" ]
  pre_refused
}

@test "container preflight: a status that is not a JSON object is 78 naming crewkit node up" {
  local s
  for s in 'not json' '[1]' '"Running"' ''; do
    rm -f "$D/dk.all"
    prep container; settags pod-a; mkkey
    printf '%s\n' "$s" > "$D/dk.statusraw"
    jn 78 container pod-a --key-file "$KEY"
    [[ $stderr == *"crewkit node up"* ]]
    [ "$(cat "$D/dk.all")" = "$(dk_pre)" ]
    pre_refused
  done
}

@test "container preflight: a daemon below TAILSCALE_MIN is 78 naming both versions, compared as numbers" {
  local v
  # 1.98.0 sorts after 1.106.3 as text
  for v in 1.106.2 1.98.0 0.999.999; do
    rm -f "$D/dk.all"
    prep container; settags pod-a; mkkey
    echo "$v" > "$D/ts.version"
    jn 78 container pod-a --key-file "$KEY"
    [[ $stderr == *"$v is older than 1.106.3"* ]]
    [ "$(cat "$D/dk.all")" = "$(dk_pre)" ]
    pre_refused
  done
}

@test "container preflight: a daemon version that cannot be read is 78 saying so, and no tool version is asked" {
  local s
  for s in '{"BackendState":"Running"}' '{"BackendState":"Running","Version":"unknown"}' \
    '{"BackendState":"Running","Version":5}' '{"BackendState":"Running","Version":"1.106"}'; do
    rm -f "$D/dk.all"
    prep container; settags pod-a; mkkey
    printf '%s\n' "$s" > "$D/dk.statusraw"
    jn 78 container pod-a --key-file "$KEY"
    [[ $stderr == *version* ]]
    [ "$(cat "$D/dk.all")" = "$(dk_pre)" ]
    pre_refused
  done
}

@test "container preflight: a daemon at the floor, with a leading v and a -suffix, passes" {
  prep container; settags pod-a; mkkey
  echo 'v1.106.3-t0123abc' > "$D/ts.version"
  jn 0 container pod-a --key-file "$KEY"
  ok_line container pod-a
}

@test "container preflight: the floor is the one in libexec/ck/tailnet-floors.env" {
  prep container; settags pod-a; mkkey
  floor_tree 10.0.0
  jn 78 container pod-a --key-file "$KEY"
  [[ $stderr == *"9.9.9 is older than 10.0.0"* ]]
  pre_refused
}

@test "container preflight: a sidecar not joined yet (NeedsLogin, Stopped, NoState) passes" {
  local s
  for s in NeedsLogin Stopped NoState; do
    rm -f "$D/up.calls" "$D/ts.upped" "$D/dk.all"
    prep container; settags pod-a; mkkey
    echo "$s" > "$D/ts.state_before"
    jn 0 container pod-a --key-file "$KEY"
    [ "$(grep -cx 'join: preflight passed' <<<"$output")" -eq 1 ]
    ok_line container pod-a
    [ "$(cat "$D/dk.all")" = "$(dk_calls pod-a --ssh)" ]
  done
}

# 17. Container mode: after up.

@test "container post-check: other tags than expected are exit 1 naming both sets, read through the sidecar" {
  prep container; mkkey
  echo '["tag:crew-el","tag:node-pod-a","tag:extra-x"]' > "$D/ts.tags"
  jn 1 container pod-a --key-file "$KEY"
  [[ $stderr == *"tag mismatch"* ]]
  [[ $stderr == *"docker compose -p crewkit-node exec tailnet tailscale logout"* ]]
  [[ $stderr == *tag:extra-x* ]]
  [[ $stderr == *tag:node-pod-a* ]]
  [ "$(cat "$D/dk.all")" = "$(dk_calls pod-a --ssh)" ]
  [ "$(grep -c 'join: ok' <<<"$output")" -eq 0 ]
  [ ! -e "$D/ts.logout" ]
  [ ! -e "$D/host.ts" ]
  no_leak
}

@test "container post-check: a sidecar not Running after up is exit 1" {
  prep container; settags pod-a; mkkey
  echo NeedsLogin > "$D/ts.state_after"
  jn 1 container pod-a --key-file "$KEY"
  [[ $stderr == *"NeedsLogin, not Running"* ]]
  [[ $stderr == *"docker compose -p crewkit-node exec tailnet tailscale logout"* ]]
  [ "$(up_count)" -eq 1 ]
  [ "$(grep -c 'join: ok' <<<"$output")" -eq 0 ]
  [ ! -e "$D/ts.logout" ]
}

@test "container: a failing up is exit 1, SCRIPT returns its status, and the key file in the sidecar is gone" {
  prep container; settags pod-a; mkkey
  echo 3 > "$D/ts.upfail"
  jn 1 container pod-a --key-file "$KEY"
  [[ $stderr == *"tailscale up failed"* ]]
  [ "$(cat "$D/dk.shrc")" = 3 ]
  side_private
  [ "$(grep -c 'join: ok' <<<"$output")" -eq 0 ]
  [ ! -e "$D/host.ts" ]
  no_leak
}

@test "container: a TERM to SCRIPT's shell during up still removes the key file and its directory" {
  prep container; settags pod-a; mkkey
  : > "$D/ts.upkill"
  run --separate-stderr ck net join --mode container --node pod-a --model "$FLEET" --key-file "$KEY" </dev/null
  side_private
  no_leak
}

# 18. Container mode: dry run.

@test "container: a sidecar with no /dev/shm is exit 1, with no up call and the key written nowhere" {
  prep container; settags pod-a; mkkey
  rm -rf "$D/shm"
  jn 1 container pod-a --key-file "$KEY"
  [[ $stderr == *"tailscale up failed"* ]]
  [ "$(up_count)" -eq 0 ]
  [ -z "$(ls -A "$D/sidetmp")" ]
  no_leak
}

@test "container dry-run: prints the plan in the docker compose exec form and runs no docker" {
  prep container; settags pod-a
  jn 0 container pod-a --dry-run
  [[ $output == *"docker $EXEC tailscale up --timeout=60s --login-server=$LS "* ]]
  [[ $output == *"--auth-key=file:<key-file>"* ]]
  [[ $output == *"--hostname=pod-a"* ]]
  [[ $output == *"--ssh"* ]]
  [[ $output == *"dry run"* ]]
  [ "$(grep -c -- '--socket' <<<"$output")" -eq 0 ]
  [ ! -e "$D/dk.all" ]
  [ ! -e "$D/host.ts" ]
  [ -z "$(ls -A "$TMPDIR")" ]
}
