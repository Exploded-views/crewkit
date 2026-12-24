# Shared setup for the crewkit CLI suites (tests/crewkit*.bats). Load it after `load helpers`.
#
# ck_setup builds a private tree the way a checkout looks to bin/crewkit: symlinks to the real
# bin, libexec, lib, plugins, templates, install.sh and .claude-plugin (so coverage and the
# mutation runs see the real files), a real copy of pins/, and the push-gate fixture. $HOME is
# an empty hub home. ssh and herdr are stubs first on PATH, $PSTUB holds their state, and the
# sync "remote" is a local bare repo. Nothing here touches a real host.

ck_setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  TREE="$BATS_TEST_TMPDIR/tree"
  export HOME="$BATS_TEST_TMPDIR/hub"
  # tests must never write the caller's state folder; not created here, whoever writes there makes it
  export XDG_STATE_HOME="$BATS_TEST_TMPDIR/state"
  export PSTUB="$BATS_TEST_TMPDIR/pstub"
  export SYNC="$BATS_TEST_TMPDIR/sync.git"
  export CK_NOW=1793000000
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com
  export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
  local v
  # CREWKIT_TEST_TIME_SCALE is the test harness's own time scale, not a crewkit setting: keep it.
  while IFS= read -r v; do unset "$v"; done < <(compgen -v | grep '^CREWKIT_' | grep -vx 'CREWKIT_TEST_TIME_SCALE' || true)
  unset CK_YES CK_BASH_VERSION
  mkdir -p "$TREE/push-gate" "$HOME/.claude" "$PSTUB/remote/.local/bin" "$BATS_TEST_TMPDIR/bin"
  for v in bin libexec lib plugins templates install.sh .claude-plugin; do
    ln -s "$REPO/$v" "$TREE/$v"
  done
  cp -R "$REPO/pins" "$TREE/pins"
  cp "$REPO/tests/fixtures/push-gate/push-gate.sh" "$TREE/push-gate/push-gate.sh"
  ln -s "$REPO/tests/stubs/ssh" "$BATS_TEST_TMPDIR/bin/ssh"
  ln -s "$REPO/tests/stubs/herdr" "$PSTUB/remote/.local/bin/herdr"
  : > "$PSTUB/ssh.log"
  : > "$PSTUB/herdr.log"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  git init -q --bare "$SYNC"
  cd "$HOME" || return 1
}

# fail_awk KEY: an awk in $BATS_TEST_TMPDIR/failawk that fails only for a settings lookup of KEY
# (crew_setting calls awk -v k=KEY ...); a test puts that directory first on PATH for one command.
fail_awk() {
  mkdir -p "$BATS_TEST_TMPDIR/failawk"
  printf '#!/bin/sh\ncase "$*" in *k=%s\\ *) exit 1 ;; esac\nexec "%s" "$@"\n' "$1" "$(command -v awk)" > "$BATS_TEST_TMPDIR/failawk/awk"
  chmod +x "$BATS_TEST_TMPDIR/failawk/awk"
}

# ck ARGS...: the crewkit command of the test tree.
ck() { "$TREE/bin/crewkit" "$@"; }

# ck_lib: source the libraries the way a verb does (settings first, then common.sh).
ck_lib() {
  # shellcheck source=/dev/null
  source "$TREE/lib/settings.sh"
  # shellcheck source=/dev/null
  source "$TREE/libexec/ck/common.sh"
}

# ck_own_libexec: replace the libexec symlink with a real directory holding VERSION and common.sh
# only, so a test can write stub verb scripts without touching the repository.
ck_own_libexec() {
  rm "$TREE/libexec"
  mkdir -p "$TREE/libexec/ck"
  cp "$REPO/libexec/VERSION" "$TREE/libexec/VERSION"
  cp "$REPO/libexec/ck/common.sh" "$TREE/libexec/ck/common.sh"
}

# user_setting KEY: VALUE...: set keys in the test HOME's ~/.claude/crewkit.md, replacing any
# earlier value of the same key.
user_setting() {
  local f="$HOME/.claude/crewkit.md" kv keys=()
  for kv in "$@"; do keys+=("${kv%%:*}"); done
  {
    echo ---
    [[ -f $f ]] && awk -v drop=" ${keys[*]} " 'NR > 1 && $0 != "---" { k = $0; sub(/:.*/, "", k); if (index(drop, " " k " ") == 0) print }' "$f"
    printf '%s\n' "$@"
    echo ---
  } > "$f.new" && mv "$f.new" "$f"
  # lib/settings.sh caches the file list per directory when it is sourced: forget it, so a
  # setting written after ck_lib is seen.
  _CREW_FILES_FOR=''
}

# fake_host NAME OS ARCH [MEM_MB]: a fake remote host for tests/stubs/ssh: a home in
# $PSTUB/hosts/NAME with bin/ (a uname for that OS and architecture, jq, and stubs of curl, claude,
# systemctl, loginctl, launchctl and tailscale that log their argv to <home>/calls.log and succeed),
# .local/bin/herdr (the stub herdr, as CK_HOST=NAME), and a .stubenv with CK_PROC_MEMINFO set to a
# meminfo file of MEM_MB (default 8192) megabytes.
fake_host() {
  local name=$1 os=$2 arch=$3 mem=${4:-8192} home t
  home=$PSTUB/hosts/$name
  mkdir -p "$home/bin" "$home/.local/bin" "$home/.ssh"
  ln -sf "$REPO/tests/stubs/herdr" "$home/.local/bin/herdr"
  ln -sf "$(command -v jq)" "$home/bin/jq"
  cat > "$home/bin/uname" <<UNAME
#!/bin/sh
case "\${1:-}" in
  -s) echo $os ;;
  -m) echo $arch ;;
  -n) echo $name ;;
  *) echo "$os $name 1.0 stub $arch" ;;
esac
UNAME
  chmod +x "$home/bin/uname"
  for t in curl claude systemctl loginctl launchctl tailscale; do
    printf '#!/bin/sh\necho "%s $*" >> "%s/calls.log"\n' "$t" "$home" > "$home/bin/$t"
    chmod +x "$home/bin/$t"
  done
  printf 'MemTotal:       %d kB\n' "$((mem * 1024))" > "$home/meminfo"
  printf 'CK_PROC_MEMINFO=%s\n' "$home/meminfo" > "$home/.stubenv"
}

# herdr_session HOST NAME DEFAULT RUNNING: a herdr session on a host for tests/stubs/herdr. HOST is
# "local" or a fake_host name; DEFAULT and RUNNING are 1 or 0.
herdr_session() {
  local d=$PSTUB/herdr/$1/$2
  mkdir -p "$d"
  rm -f "$d/default" "$d/stopped"
  [[ $3 == 1 ]] && : > "$d/default"
  [[ $4 == 1 ]] || : > "$d/stopped"
  [[ -f $d/panes.json ]] || echo '[]' > "$d/panes.json"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  [[ -e $BATS_TEST_TMPDIR/bin/herdr ]] || ln -s "$REPO/tests/stubs/herdr" "$BATS_TEST_TMPDIR/bin/herdr"
  return 0
}

# herdr_agent HOST SESSION PANE NAME STATUS [KEY=VALUE...]: a pane running an agent (claude), named
# NAME (- for none), with those tokens. The workspace is the pane's, "w1" of w1:p1.
herdr_agent() {
  local f=$PSTUB/herdr/$1/$2/panes.json p=$3 n=$4 st=$5 kv toks='{}'
  shift 5
  for kv in "$@"; do toks=$(jq -cn --argjson t "$toks" --arg k "${kv%%=*}" --arg v "${kv#*=}" '$t + {($k): $v}'); done
  [[ $n == - ]] && n=''
  jq -c --arg p "$p" --arg n "$n" --arg st "$st" --argjson t "$toks" \
    '. + [{pane_id: $p, workspace_id: ($p | split(":")[0]), tab_id: (($p | split(":")[0]) + ":t1"), agent: "claude", name: (if $n == "" then null else $n end), agent_status: $st, tokens: $t, cwd: "/work/project"}]' "$f" > "$f.new"
  mv "$f.new" "$f"
}

# ---- joined state for `crewkit status`, built directly (no join verb is called) ----
# join_homebox and as_spoke are the names the join task will give real bodies to; until then they
# build the state a join leaves behind:
#   - the registry (registry.dir, with the sync repo $SYNC as its remote), one node file each for
#     the hub node "laptop" (this machine, role hub) and the spoke "homebox", through ck_reg_node_put;
#   - the hub's user settings: state_dir, registry.dir, registry.remote and nodes.homebox.host and
#     nodes.homebox.node_id;
#   - the hub's node state (<state_dir>/node/default.json) and a local herdr session with a lead and
#     a bridge, so `crewkit node report` works on the hub;
#   - a report key at <state_dir>/registry/keys/<node_id>, made with the local ssh-keygen;
#   - the fake host's authorized_keys: that key, with a forced command that prints
#     $PSTUB/hosts/<name>/report.json (fd_reply changes what it prints).
# The directories are $BATS_TEST_TMPDIR/state (state_dir) and $BATS_TEST_TMPDIR/registry.
FD_RID='r-aaaaaaaaaa'
FD_LAPTOP='n-laptopaaaa'
FD_HOMEBOX='n-homeboxaaa'

# fd_lib ARGS...: run a function of the registry library in a new bash, with the test HOME's settings.
fd_lib() {
  bash -c 'source "$1/lib/settings.sh"; source "$1/libexec/ck/common.sh"; source "$1/libexec/ck/registry.sh"; shift; "$@"' _ "$TREE" "$@"
}

# fd_put NAME ID ROLE REPORT: write NAME's node file, the way a pull leaves it: the report without its
# own time and token hash, and report_at the current $CK_NOW.
fd_put() {
  local rec at
  at=$(jq -rn --argjson t "$CK_NOW" '$t | todate')
  rec=$(jq -cn --arg id "$2" --arg name "$1" --arg role "$3" --arg at "$at" --argjson rep "$4" '
    {schema: 1, node_id: $id, name: $name, role: $role, labels: {crew: "ev"}, boundary: "owner", state: "ready",
     expires: null, cap: null, joined_at: "2026-10-27T00:00:00Z",
     versions: {crewkit: $rep.crewkit, herdr: $rep.herdr.version},
     report: ($rep | del(.at, .join_token_sha256)), report_at: $at}') || return 1
  fd_lib ck_reg_node_put "$rec"
}

# fd_commit: commit what changed in the registry and push it to $SYNC.
fd_commit() {
  fd_lib ck_reg_commit "fixture" || return 1
  fd_lib ck_reg_push
}

# fd_hub_init: the registry and the hub node "laptop".
fd_hub_init() {
  local sd=$BATS_TEST_TMPDIR/state r=$BATS_TEST_TMPDIR/registry rep
  user_setting "state_dir: \"$sd\"" "registry.dir: \"$r\"" "registry.remote: \"$SYNC\""
  mkdir -p "$sd/node"
  herdr_session local default 1 1
  herdr_agent local default w1:p1 lead working role=lead
  herdr_agent local default w1:p2 bridge idle role=bridge
  jq -cn --arg id "$FD_LAPTOP" --arg rid "$FD_RID" --arg t "$(printf 'a%.0s' {1..64})" \
    '{schema: 1, node_id: $id, registry_id: $rid, name: "laptop", session: "default", join_token_sha256: $t,
      lead: "w1:p1", bridge: "w1:p2", joined_at: "2026-10-27T00:00:00Z"}' > "$sd/node/default.json"
  fd_lib ck_reg_create "$r" "$FD_RID" "$FD_LAPTOP" || return 1
  rep=$("$TREE/bin/crewkit" node report --session default) || return 1
  fd_put laptop "$FD_LAPTOP" hub "$rep"
}

# fd_remote NAME ID: a joined spoke: report key, fake host, node file, nodes.NAME.* settings. Not committed.
fd_remote() {
  local sd=$BATS_TEST_TMPDIR/state key home rep
  key=$sd/registry/keys/$2
  mkdir -p "${key%/*}"
  ssh-keygen -q -t ed25519 -N '' -C test -f "$key" || return 1
  fake_host "$1" Linux arm64
  home=$PSTUB/hosts/$1
  rep=$(jq -cn --arg id "$2" --arg name "$1" --arg at "$(jq -rn --argjson t "$CK_NOW" '$t | todate')" --arg t "$(printf 'b%.0s' {1..64})" '
    {schema: 1, node_id: $id, name: $name, session: "default", at: $at, crewkit: "0.1.0",
     herdr: {version: "0.9.5", protocol: 22, server_running: true}, platform: {os: "linux", arch: "arm64"},
     boot_start: "enabled", push_gate: "installed", bridge: {name: "bridge", status: "idle"},
     agents: [{pane_id: "w1:p1", name: "lead", status: "working", role: "lead", project: null, access: "writer"},
              {pane_id: "w1:p2", name: "bridge", status: "idle", role: "bridge", project: null, access: "reader"}],
     other_sessions: [{name: "scratch", running: true}], join_token_sha256: $t}') || return 1
  printf '%s\n' "$rep" > "$home/report.json"
  printf 'command="cat report.json" %s\n' "$(cut -d' ' -f1,2 "$key.pub")" > "$home/.ssh/authorized_keys"
  user_setting "nodes.$1.host: \"$1\"" "nodes.$1.node_id: $2"
  fd_put "$1" "$2" spoke "$rep"
}

# fd_reply NAME JSON: what NAME's forced command prints from now on.
fd_reply() { printf '%s\n' "$2" > "$PSTUB/hosts/$1/report.json"; }

join_homebox() {
  [[ -f $BATS_TEST_TMPDIR/registry/registry.json ]] || fd_hub_init || return 1
  fd_remote homebox "$FD_HOMEBOX" || return 1
  fd_commit
}

# lock_holder NAME READY: a background process that takes the ck_lock NAME (with the test HOME's
# settings), creates READY, then becomes a sleep (so the process holding the lock is the one we
# kill). Sets HOLDER; fails if it never got the lock. End it with lock_release.
lock_holder() {
  bash -c 'source "$1/lib/settings.sh"; source "$1/libexec/ck/common.sh"; ck_lock "$2" || exit 1; : > "$3"; exec /bin/sleep 60' \
    _ "$TREE" "$1" "$2" 3>&- &
  HOLDER=$!
  local i
  # /bin/sleep and command -p: a suite may put a stub sleep first on PATH.
  for ((i = 0; i < 100; i++)); do
    [[ -e $2 ]] && return 0
    command -p sleep 0.1
  done
  return 1
}

# lock_release: end the holder lock_holder started, which releases its lock.
lock_release() {
  [[ -n ${HOLDER-} ]] || return 0
  kill "$HOLDER" 2>/dev/null || true
  wait "$HOLDER" 2>/dev/null || true
  HOLDER=
}

# as_spoke: this machine becomes homebox. It has its own state_dir (the node state of homebox, no report
# keys), a clone of the sync repo as its registry, and no nodes.* settings at all.
as_spoke() {
  local sp=$BATS_TEST_TMPDIR/spoke
  mkdir -p "$sp/state/node"
  jq -cn --arg id "$FD_HOMEBOX" --arg rid "$FD_RID" --arg t "$(printf 'b%.0s' {1..64})" \
    '{schema: 1, node_id: $id, registry_id: $rid, name: "homebox", session: "default", join_token_sha256: $t,
      lead: null, bridge: "bridge", joined_at: "2026-10-27T00:00:00Z"}' > "$sp/state/node/default.json"
  git clone -q -b main "$SYNC" "$sp/registry" || return 1
  printf -- '---\nstate_dir: "%s"\nregistry.dir: "%s"\nregistry.remote: "%s"\n---\n' "$sp/state" "$sp/registry" "$SYNC" > "$HOME/.claude/crewkit.md"
  _CREW_FILES_FOR=''
}
