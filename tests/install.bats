#!/usr/bin/env bats
# Behaviour of install.sh. Run with: tests/run.sh

load helpers

setup() {
  setup_tree
  # Hermetic on the host's bash: every test sees a good bash first on PATH and no Homebrew bash.
  stub_bash 5.2
  stub_brew "$BATS_TEST_TMPDIR/no-homebrew"
}

run_install() { run "$TREE/install.sh" "$@"; }

@test "dry run exits 0 and changes nothing" {
  memsync_release v0.1.0
  run_install
  [ "$status" -eq 0 ]
  [[ $output == *"Dry run"* ]]
  [ -z "$(ls -A "$HOME")" ]
}

@test "dry run downloads nothing" {
  memsync_release v0.1.0
  bitc_release v0.2.0
  run_install
  [ "$status" -eq 0 ]
  none -q '^curl' "$CALLS"
}

@test "an unknown flag is a usage error" {
  run_install --bogus
  [ "$status" -eq 64 ]
}

@test "an unpinned tool is skipped, not installed" {
  run_install --yes --only memsync
  [ "$status" -eq 0 ]
  [[ $output == *"skipped"* ]]
  [[ $output != *"paused"* ]]
  none -q '^curl' "$CALLS"
}

@test "memsync: a matching sha hands the unpacked release to its bootstrap as --prebuilt-dir" {
  memsync_release v0.1.0
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 0 ]
  grep -qx 'prebuilt ok' "$CALLS"
}

@test "memsync: downloads the pinned asset and SHA256SUMS from the pinned URL" {
  memsync_release v0.1.0
  run_install --yes --only memsync -- --host h1
  grep -qx 'curl https://example.test/OWNER/claude-utils/releases/download/v0.1.0/claude-utils-v0.1.0-linux-amd64.tar.gz' "$CALLS"
  grep -qx 'curl https://example.test/OWNER/claude-utils/releases/download/v0.1.0/SHA256SUMS' "$CALLS"
}

@test "memsync: an archive the release's SHA256SUMS disagrees with is refused" {
  memsync_release v0.1.0
  printf '%s  claude-utils-v0.1.0-linux-amd64.tar.gz\n' "$(hex64 2)" > "$FIXTURES/SHA256SUMS"
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  [[ $output == *"SHA256SUMS"* ]]
  none -q '^bootstrap' "$CALLS"
}

@test "memsync: an archive missing from SHA256SUMS is refused" {
  memsync_release v0.1.0
  : > "$FIXTURES/SHA256SUMS"
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  none -q '^bootstrap' "$CALLS"
}

@test "memsync: runs the release's bootstrap with the flags after --" {
  memsync_release v0.1.0
  run_install --yes --only memsync -- --host h1 --role personal-dev
  [ "$status" -eq 0 ]
  grep -Eqx 'bootstrap --prebuilt-dir [^ ]+/claude-utils-v0.1.0-linux-amd64 --host h1 --role personal-dev' "$CALLS"
}

@test "memsync: a sha mismatch is refused before anything is unpacked or run" {
  memsync_release v0.1.0
  sed -i.bak "s/^MEMSYNC_SHA256_linux_amd64=.*/MEMSYNC_SHA256_linux_amd64=$(hex64 0)/" "$TREE/pins/memsync.env"
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  [[ $output == *"sha256 mismatch"* ]]
  none -q '^bootstrap' "$CALLS"
}

@test "memsync: bootstrap exit 3 (paused, needs a human) passes through and stops" {
  memsync_release v0.1.0 3
  run_install --yes --only memsync --only plugins -- --host h1
  [ "$status" -eq 3 ]
  none -q '^claude' "$CALLS"
}

@test "memsync: a bootstrap failure fails the install" {
  memsync_release v0.1.0 1
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
}

@test "a pinned tag with no hash for this target is refused" {
  memsync_release v0.1.0
  export FAKE_ARCH=aarch64
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  [[ $output == *"no sha256 pinned for linux/arm64"* ]]
  none -q '^curl' "$CALLS"
}

@test "a malformed hash is refused" {
  memsync_release v0.1.0
  sed -i.bak 's/^MEMSYNC_SHA256_linux_amd64=.*/MEMSYNC_SHA256_linux_amd64=abc123/' "$TREE/pins/memsync.env"
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  none -q '^curl' "$CALLS"
}

@test "pin files are parsed, never executed" {
  memsync_release v0.1.0
  printf 'MEMSYNC_EXTRA=$(touch %s/pwned)\n' "$BATS_TEST_TMPDIR" >> "$TREE/pins/memsync.env"
  printf 'touch %s/pwned2\n' "$BATS_TEST_TMPDIR" >> "$TREE/pins/memsync.env"
  run_install --only memsync
  [ ! -e "$BATS_TEST_TMPDIR/pwned" ]
  [ ! -e "$BATS_TEST_TMPDIR/pwned2" ]
}

@test "a pinned URL must be https" {
  memsync_release v0.1.0
  sed -i.bak 's|^MEMSYNC_URL=.*|MEMSYNC_URL=http://example.test/x|' "$TREE/pins/memsync.env"
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  none -q '^curl' "$CALLS"
}

@test "an archive with a path outside its root is refused" {
  memsync_release v0.1.0
  # GNU tar strips ../ when creating, so build the hostile archive with Python.
  python3 -c 'import io,sys,tarfile
t=tarfile.open(sys.argv[1],"w:gz"); i=tarfile.TarInfo("../escape"); d=b"x"; i.size=len(d); t.addfile(i,io.BytesIO(d)); t.close()' \
    "$FIXTURES/claude-utils-v0.1.0-linux-amd64.tar.gz"
  republish claude-utils-v0.1.0-linux-amd64.tar.gz
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  [[ $output == *"unsafe path"* ]]
}

@test "an archive containing a link is refused" {
  memsync_release v0.1.0
  local stage="$BATS_TEST_TMPDIR/stage-memsync"
  ln -s /etc/passwd "$stage/claude-utils-v0.1.0-linux-amd64/claude-memmerge.link"
  tar -czf "$FIXTURES/claude-utils-v0.1.0-linux-amd64.tar.gz" -C "$stage" .
  republish claude-utils-v0.1.0-linux-amd64.tar.gz
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  [[ $output == *"only files and directories"* ]]
  none -q '^bootstrap' "$CALLS"
}

@test "memsync: an archive without its claude-utils-<tag>-<os>-<arch>/ dir is refused" {
  memsync_release v0.1.0
  local flat="$BATS_TEST_TMPDIR/flat"
  mkdir -p "$flat/scripts"
  cp -a "$BATS_TEST_TMPDIR/stage-memsync/claude-utils-v0.1.0-linux-amd64/." "$flat/"
  tar -czf "$FIXTURES/claude-utils-v0.1.0-linux-amd64.tar.gz" -C "$flat" .
  republish claude-utils-v0.1.0-linux-amd64.tar.gz
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  none -q '^bootstrap' "$CALLS"
}

@test "memsync: a release missing a binary is refused before its bootstrap runs" {
  memsync_release v0.1.0
  local stage="$BATS_TEST_TMPDIR/stage-memsync"
  rm "$stage/claude-utils-v0.1.0-linux-amd64/claude-memmerge"
  tar -czf "$FIXTURES/claude-utils-v0.1.0-linux-amd64.tar.gz" -C "$stage" claude-utils-v0.1.0-linux-amd64
  republish claude-utils-v0.1.0-linux-amd64.tar.gz
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  [[ $output == *"has no claude-utils-v0.1.0-linux-amd64/claude-memmerge"* ]]
  none -q '^bootstrap' "$CALLS"
}

@test "bitc: a matching sha installs bitc into ~/.local/bin" {
  bitc_release v0.2.0
  run_install --yes --only bitc
  [ "$status" -eq 0 ]
  [ -x "$HOME/.local/bin/bitc" ]
  grep -qx 'curl https://example.test/OWNER/bitc/releases/download/v0.2.0/bitc_0.2.0_linux_amd64.tar.gz' "$CALLS"
}

@test "bitc: the installed binary's sha256 is recorded for the heavy-lock check" {
  bitc_release v0.2.0
  run_install --yes --only bitc
  [ "$status" -eq 0 ]
  r="$HOME/.local/share/crewkit/bitc.sha256"
  [ -f "$r" ]
  [ "$(cat "$r")" = "$(sha_of "$HOME/.local/bin/bitc")" ]
  [ "$(wc -l < "$r" | tr -d ' ')" = 1 ]
}

@test "bitc: a re-install records the new binary's sha256, replacing the old record" {
  bitc_release v0.2.0
  mkdir -p "$HOME/.local/share/crewkit"
  echo stale > "$HOME/.local/share/crewkit/bitc.sha256"
  run_install --yes --only bitc
  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/.local/share/crewkit/bitc.sha256")" = "$(sha_of "$HOME/.local/bin/bitc")" ]
}

@test "bitc: a sha mismatch and a dry run record nothing" {
  bitc_release v0.2.0
  run_install --only bitc
  [ "$status" -eq 0 ]
  [ ! -e "$HOME/.local/share/crewkit/bitc.sha256" ]
  sed "s/^BITC_SHA256_linux_amd64=.*/BITC_SHA256_linux_amd64=$(hex64 1)/" "$TREE/pins/bitc.env" > "$TREE/pins/bitc.env.new"
  mv "$TREE/pins/bitc.env.new" "$TREE/pins/bitc.env"
  run_install --yes --only bitc
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.local/share/crewkit/bitc.sha256" ]
}

@test "bitc: a sha mismatch installs nothing" {
  bitc_release v0.2.0
  sed -i.bak "s/^BITC_SHA256_linux_amd64=.*/BITC_SHA256_linux_amd64=$(hex64 1)/" "$TREE/pins/bitc.env"
  run_install --yes --only bitc
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.local/bin/bitc" ]
}

@test "bitc: on macOS the darwin build is installed" {
  bitc_release v0.2.0 darwin arm64
  export FAKE_OS=Darwin FAKE_ARCH=arm64
  run_install --yes --only bitc
  [ "$status" -eq 0 ]
  [ -x "$HOME/.local/bin/bitc" ]
  grep -qx 'curl https://example.test/OWNER/bitc/releases/download/v0.2.0/bitc_0.2.0_darwin_arm64.tar.gz' "$CALLS"
}

@test "gitleaks: a matching sha installs it for the push gate, with its own sha256 beside it" {
  gitleaks_release v8.30.1
  run_install --yes --only gitleaks
  [ "$status" -eq 0 ]
  g="$HOME/.local/share/crewkit/gitleaks/gitleaks"
  [ -x "$g" ]
  [ "$(cat "$g.sha256")" = "$(sha_of "$g")" ]
  grep -qx 'curl https://example.test/gitleaks/gitleaks/releases/download/v8.30.1/gitleaks_8.30.1_linux_x64.tar.gz' "$CALLS"
  grep -qx 'curl https://example.test/gitleaks/gitleaks/releases/download/v8.30.1/gitleaks_8.30.1_checksums.txt' "$CALLS"
}

@test "gitleaks: on macOS arm64 the darwin_arm64 build is installed" {
  gitleaks_release v8.30.1 darwin arm64
  export FAKE_OS=Darwin FAKE_ARCH=arm64
  run_install --yes --only gitleaks
  [ "$status" -eq 0 ]
  grep -qx 'curl https://example.test/gitleaks/gitleaks/releases/download/v8.30.1/gitleaks_8.30.1_darwin_arm64.tar.gz' "$CALLS"
}

@test "gitleaks: on arm64 Linux (uname aarch64) the linux_arm64 build is installed" {
  gitleaks_release v8.30.1 linux arm64
  export FAKE_OS=Linux FAKE_ARCH=aarch64
  run_install --yes --only gitleaks
  [ "$status" -eq 0 ]
  [ -x "$HOME/.local/share/crewkit/gitleaks/gitleaks" ]
  grep -qx 'curl https://example.test/gitleaks/gitleaks/releases/download/v8.30.1/gitleaks_8.30.1_linux_arm64.tar.gz' "$CALLS"
}

@test "gitleaks: a sha mismatch, or a checksums file that disagrees, installs nothing" {
  gitleaks_release v8.30.1
  sed -i.bak "s/^GITLEAKS_SHA256_linux_amd64=.*/GITLEAKS_SHA256_linux_amd64=$(hex64 1)/" "$TREE/pins/gitleaks.env"
  run_install --yes --only gitleaks
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.local/share/crewkit/gitleaks" ]
  gitleaks_release v8.30.1
  echo "$(hex64 2)  gitleaks_8.30.1_linux_x64.tar.gz" > "$FIXTURES/gitleaks_8.30.1_checksums.txt"
  run_install --yes --only gitleaks
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.local/share/crewkit/gitleaks/gitleaks" ]
}

@test "gitleaks: a binary that reports another version is refused, and nothing is recorded" {
  gitleaks_release v8.30.1 linux amd64 8.29.0
  run_install --yes --only gitleaks
  [ "$status" -eq 1 ]
  [[ $output == *"8.29.0"* ]]
  [ ! -e "$HOME/.local/share/crewkit/gitleaks/gitleaks" ]
  [ ! -e "$HOME/.local/share/crewkit/gitleaks/gitleaks.sha256" ]
}

@test "gitleaks: unpinned is skipped, and the dry run names it" {
  run_install
  [ "$status" -eq 0 ]
  [[ $output == *"gitleaks:"*"skipped"* ]]
}

@test "an unsupported OS is refused" {
  export FAKE_OS=FreeBSD
  run_install
  [ "$status" -eq 1 ]
}

@test "plugins: --yes adds the marketplace, installs the plugins and the rules fragment" {
  run_install --yes --only plugins
  [ "$status" -eq 0 ]
  grep -qx "claude plugin marketplace add $TREE" "$CALLS"
  grep -qx 'claude plugin install crew-nodes@crewkit' "$CALLS"
  grep -qx 'claude plugin install agent-practice@crewkit' "$CALLS"
  grep -qx 'claude plugin install memory-notices@crewkit' "$CALLS"
  cmp "$TREE/plugins/agent-practice/rules/CLAUDE-fragment.md" "$HOME/.claude/rules/agent-practice.md"
}

@test "plugins: an edited rules file is backed up, not lost" {
  mkdir -p "$HOME/.claude/rules"
  echo "my edits" > "$HOME/.claude/rules/agent-practice.md"
  run_install --yes --only plugins
  [ "$status" -eq 0 ]
  grep -qx 'my edits' "$HOME/.claude/rules/agent-practice.md.bak"
}

@test "--help prints usage and exits 0" {
  run_install --help
  [ "$status" -eq 0 ]
  [[ $output == *"Usage:"* ]]
}

@test "an unsupported architecture is refused" {
  export FAKE_ARCH=riscv64
  run_install
  [ "$status" -eq 1 ]
  [[ $output == *"unsupported architecture"* ]]
}

@test "a missing pin file is an error" {
  rm "$TREE/pins/memsync.env"
  run_install --only memsync
  [ "$status" -eq 1 ]
  [[ $output == *"missing pin file"* ]]
}

@test "plugins: without claude on PATH the step is skipped with a note, dry run or --yes" {
  rm "$BATS_TEST_TMPDIR/stubs/claude"
  PATH="$BATS_TEST_TMPDIR/stubs:/usr/bin:/bin"
  if command -v claude >/dev/null; then skip "claude is installed system-wide"; fi
  run_install --only plugins
  [ "$status" -eq 0 ]
  [[ $output == *"not on PATH"* ]]
  run_install --yes --only plugins
  [ "$status" -eq 0 ]
  [[ $output == *"skipped"* && $output == *"not on PATH"* ]]
  none -q '^claude' "$CALLS"
  [ ! -e "$HOME/.claude/rules/agent-practice.md" ]
}

@test "a tag that isn't vMAJOR.MINOR.PATCH is refused before any download" {
  local bad
  for bad in v1.2 .. v1.2.3/ 'v1.2.3;x' v1.2.3- 'v1.2.3-/x' 'v1.2.3-a b' 'v1.2.3-$x' 'v1.2.3+meta'; do
    memsync_release v0.1.0
    sed -i.bak "s|^MEMSYNC_TAG=.*|MEMSYNC_TAG=$bad|" "$TREE/pins/memsync.env"
    : > "$CALLS"
    run_install --yes --only memsync -- --host h1
    [ "$status" -eq 1 ]
    [[ $output == *"vMAJOR.MINOR.PATCH"* ]]
    none -q '^curl' "$CALLS"
  done
}

@test "an archive with an absolute path is refused" {
  memsync_release v0.1.0
  python3 -c 'import io,sys,tarfile
t=tarfile.open(sys.argv[1],"w:gz"); i=tarfile.TarInfo("/tmp/abs-escape"); d=b"x"; i.size=len(d); t.addfile(i,io.BytesIO(d)); t.close()' \
    "$FIXTURES/claude-utils-v0.1.0-linux-amd64.tar.gz"
  republish claude-utils-v0.1.0-linux-amd64.tar.gz
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  [[ $output == *"unsafe path"* ]]
}

@test "an archive with a FIFO or other special file is refused" {
  memsync_release v0.1.0
  python3 -c 'import sys,tarfile
t=tarfile.open(sys.argv[1],"w:gz"); i=tarfile.TarInfo("claude-utils-v0.1.0-linux-amd64/pipe"); i.type=tarfile.FIFOTYPE; t.addfile(i); t.close()' \
    "$FIXTURES/claude-utils-v0.1.0-linux-amd64.tar.gz"
  republish claude-utils-v0.1.0-linux-amd64.tar.gz
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  [[ $output == *"only files and directories"* ]]
}

@test "bitc: an archive without a bitc binary is refused" {
  bitc_release v0.2.0
  local empty="$BATS_TEST_TMPDIR/empty"
  mkdir -p "$empty"; echo x > "$empty/README.md"
  tar -czf "$FIXTURES/bitc_0.2.0_linux_amd64.tar.gz" -C "$empty" README.md
  republish bitc_0.2.0_linux_amd64.tar.gz
  run_install --yes --only bitc
  [ "$status" -eq 1 ]
  [[ $output == *"no bitc binary"* ]]
  [ ! -e "$HOME/.local/bin/bitc" ]
}

@test "an inherited tmp variable doesn't redirect the work dir" {
  memsync_release v0.1.0
  local mine="$BATS_TEST_TMPDIR/mine"
  mkdir -p "$mine/memsync"; echo keep > "$mine/memsync/notes.txt"
  tmp="$mine" run_install --yes --only memsync -- --host h1
  [ "$status" -eq 0 ]
  [ "$(ls -A "$mine/memsync")" = notes.txt ]
}

@test "a failing step exits 1 whatever the failing command's own code" {
  printf '#!/usr/bin/env bash\necho "claude $*" >> "$CALLS"\nexit 3\n' > "$BATS_TEST_TMPDIR/stubs/claude"
  run_install --yes --only plugins
  [ "$status" -eq 1 ]
}

@test "plugins: a second edit keeps the first backup too" {
  mkdir -p "$HOME/.claude/rules"
  echo "edit one" > "$HOME/.claude/rules/agent-practice.md"
  run_install --yes --only plugins
  echo "edit two" > "$HOME/.claude/rules/agent-practice.md"
  run_install --yes --only plugins
  [ "$status" -eq 0 ]
  grep -qx 'edit one' "$HOME"/.claude/rules/agent-practice.md.bak*
  grep -qx 'edit two' "$HOME"/.claude/rules/agent-practice.md.bak*
}

@test "bootstrap flags are not echoed in the plan" {
  memsync_release v0.1.0
  run_install --only memsync -- --org-app-key-cmd 'secret-thing'
  [ "$status" -eq 0 ]
  [[ $output != *"secret-thing"* ]]
}

@test "flags after -- are reported when the memsync step isn't run" {
  run_install --only plugins -- --host h1
  [ "$status" -eq 0 ]
  [[ $output == *"ignored"* ]]
}

@test "plugins: a re-run with everything installed adds and installs nothing" {
  export CLAUDE_MARKETS_JSON='[{"name": "crewkit", "source": "directory"}]'
  export CLAUDE_PLUGINS_JSON='[{"id": "crew-nodes@crewkit"}, {"id": "agent-practice@crewkit"}, {"id": "memory-notices@crewkit"}]'
  run_install --yes --only plugins
  [ "$status" -eq 0 ]
  none -q '^claude plugin install' "$CALLS"
  none -q '^claude plugin marketplace add' "$CALLS"
  [[ $output == *"already installed"* ]]
}

@test "plugins: only the missing plugin is installed" {
  export CLAUDE_MARKETS_JSON='[{"name":"crewkit"}]'
  export CLAUDE_PLUGINS_JSON='[{"id":"agent-practice@crewkit"}]'
  run_install --yes --only plugins
  [ "$status" -eq 0 ]
  none -qx 'claude plugin install agent-practice@crewkit' "$CALLS"
  grep -qx 'claude plugin install memory-notices@crewkit' "$CALLS"
}

@test "plugins: a plugin from another marketplace with the same name doesn't count" {
  export CLAUDE_MARKETS_JSON='[{"name":"crewkit"}]'
  export CLAUDE_PLUGINS_JSON='[{"id":"agent-practice@elsewhere"}]'
  run_install --yes --only plugins
  grep -qx 'claude plugin install agent-practice@crewkit' "$CALLS"
}

@test "plugins: a current rules fragment is left alone on a re-run" {
  run_install --yes --only plugins
  touch -t 200101010000 "$HOME/.claude/rules/agent-practice.md"
  run_install --yes --only plugins
  [ "$status" -eq 0 ]
  [[ $output == *"rules fragment already current"* ]]
  [ "$(date -r "$HOME/.claude/rules/agent-practice.md" +%Y)" = 2001 ]
  none -q 'agent-practice.md.bak' <(ls "$HOME/.claude/rules")
}

@test "plugins: a dry run makes no claude calls (it stays fast)" {
  run_install --only plugins
  [ "$status" -eq 0 ]
  none -q '^claude' "$CALLS"
  [[ $output == *"skipped if already"* ]]
}

@test "an unknown --only step is a usage error (64)" {
  run_install --only nonsense
  [ "$status" -eq 64 ]
}

@test "bitc: the release's checksums.txt must list the pinned hash" {
  bitc_release v0.2.0
  printf '%s  bitc_0.2.0_linux_amd64.tar.gz\n' "$(hex64 2)" > "$FIXTURES/checksums.txt"
  run_install --yes --only bitc
  [ "$status" -eq 1 ]
  [[ $output == *checksums.txt* ]]
  [ ! -e "$HOME/.local/bin/bitc" ]
}

@test "bitc: the installed binary must report the pinned version as a release" {
  bitc_release v0.2.0 linux amd64 '{"commit":"1111111","release":true,"version":"0.1.9"}'
  run_install --yes --only bitc
  [ "$status" -eq 1 ]
  [[ $output == *"bitc version"* ]]
  [ ! -e "$HOME/.local/bin/bitc" ]
}

@test "bitc: a version that only starts with the pinned one is refused" {
  bitc_release v0.2.0 linux amd64 '{"commit":"1111111","release":true,"version":"0.2.0-rc1"}'
  run_install --yes --only bitc
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.local/bin/bitc" ]
}

@test "bitc: a development build (release=false) is refused" {
  bitc_release v0.2.0 linux amd64 '{"commit":"1111111","release":false,"version":"0.2.0"}'
  run_install --yes --only bitc
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.local/bin/bitc" ]
}

@test "bitc: a failed version check leaves an existing bitc in place" {
  # A readable older one, so the refusal is the download's check and not the downgrade guard's.
  put_bin "$HOME/.local/bin/bitc" "echo '{\"release\":true,\"version\":\"0.1.0\"}'"
  cp "$HOME/.local/bin/bitc" "$BATS_TEST_TMPDIR/bitc.before"
  bitc_release v0.2.0 linux amd64 '{"commit":"1111111","release":true,"version":"0.1.9"}'
  run_install --yes --only bitc
  [ "$status" -eq 1 ]
  [[ $output == *"the downloaded bitc reports"* ]]
  cmp "$HOME/.local/bin/bitc" "$BATS_TEST_TMPDIR/bitc.before"
  [ ! -e "$HOME/.local/share/crewkit/bitc.sha256" ]
}

@test "bitc: a failed version check leaves an existing record unchanged" {
  mkdir -p "$HOME/.local/share/crewkit"
  echo previous > "$HOME/.local/share/crewkit/bitc.sha256"
  bitc_release v0.2.0 linux amd64 '{"commit":"1111111","release":true,"version":"0.1.9"}'
  run_install --yes --only bitc
  [ "$status" -eq 1 ]
  [ "$(cat "$HOME/.local/share/crewkit/bitc.sha256")" = previous ]
}

@test "bitc: the record and a new ~/.local/bin get fixed modes under umask 002" {
  bitc_release v0.2.0
  umask 002
  run_install --yes --only bitc
  [ "$status" -eq 0 ]
  [ "$(ls -ld "$HOME/.local/share/crewkit/bitc.sha256" | cut -c1-10)" = "-rw-r--r--" ]
  [ "$(ls -ld "$HOME/.local/bin" | cut -c1-10)" = "drwxr-xr-x" ]
  [ "$(ls -ld "$HOME/.local" | cut -c1-10)" = "drwxr-xr-x" ]
  [ "$(ls -ld "$HOME/.local/bin/bitc" | cut -c1-10)" = "-rwxr-xr-x" ]
}

@test "memsync: a pre-release tag (vX.Y.Z-suffix) is installed" {
  memsync_release v0.3.0-ev.1
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 0 ]
  grep -qx 'prebuilt ok' "$CALLS"
}

@test "memsync: the unpacked claude-memsync must report the pinned tag, or its bootstrap never runs" {
  memsync_release v0.3.0-ev.1 0 "claude-memsync v0.3.0-ev.2"
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  [[ $output == *"claude-memsync version"* ]]
  none -q '^bootstrap' "$CALLS"
  memsync_release v0.3.0-ev.1 0 "claude-memsync v0.3.0-ev.1-dirty"
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  none -q '^bootstrap' "$CALLS"
}

@test "pin checks are ASCII whatever the locale: a non-ASCII tag or URL is refused" {
  locale -a 2>/dev/null | grep -qix 'en_US.utf-\{0,1\}8' || skip "needs the en_US.UTF-8 locale"
  local bad
  for bad in 'v1.2.3-é' 'v١.2.3' 'v1.2.3-ｅv'; do
    memsync_release v0.1.0
    sed -i.bak "s|^MEMSYNC_TAG=.*|MEMSYNC_TAG=$bad|" "$TREE/pins/memsync.env"
    : > "$CALLS"
    LC_ALL=en_US.UTF-8 run_install --yes --only memsync -- --host h1
    [ "$status" -eq 1 ] || { echo "accepted tag $bad"; return 1; }
    none -q '^curl' "$CALLS"
  done
  memsync_release v0.1.0
  sed -i.bak "s|^MEMSYNC_URL=.*|MEMSYNC_URL=https://exämple.test/o/r/releases/download|" "$TREE/pins/memsync.env"
  LC_ALL=en_US.UTF-8 run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
}

@test "memsync: only the version's first line counts, so extra lines after it don't fail the check" {
  memsync_release v0.3.0-ev.1 0 "claude-memsync v0.3.0-ev.1
built by the release workflow"
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 0 ]
}

@test "plugins: crew-nodes is installed first, then agent-practice, then memory-notices" {
  run_install --yes --only plugins
  [ "$status" -eq 0 ]
  local a b c
  a=$(grep -n 'install crew-nodes@crewkit' "$CALLS" | cut -d: -f1)
  b=$(grep -n 'install agent-practice@crewkit' "$CALLS" | cut -d: -f1)
  c=$(grep -n 'install memory-notices@crewkit' "$CALLS" | cut -d: -f1)
  [ "$a" -lt "$b" ]; [ "$b" -lt "$c" ]
}

@test "herdr: a matching sha installs the fork tarball's binary and runs the integration of the one agent on PATH" {
  herdr_release v0.9.5
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  [ -x "$HOME/.local/bin/herdr" ]
  grep -qx 'curl https://example.test/OWNER/herdr/releases/download/v0.9.5/herdr-v0.9.5-x86_64-unknown-linux-musl.tar.gz' "$CALLS"
  grep -qx 'curl https://example.test/OWNER/herdr/releases/download/v0.9.5/herdr-v0.9.5-x86_64-unknown-linux-musl.tar.gz.sha256' "$CALLS"
  grep -qx 'herdr integration install claude' "$CALLS"
  [ "$(grep -c '^herdr integration' "$CALLS")" -eq 1 ]
}

@test "herdr: every agent CLI on PATH gets its integration" {
  herdr_release v0.9.5
  agent_cli codex
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  grep -qx 'herdr integration install claude' "$CALLS"
  grep -qx 'herdr integration install codex' "$CALLS"
  [ "$(grep -c '^herdr integration' "$CALLS")" -eq 2 ]
}

@test "herdr: cursor's agent CLI is cursor-agent, and its integration is cursor" {
  herdr_release v0.9.5
  agent_cli cursor-agent
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  grep -qx 'herdr integration install cursor' "$CALLS"
}

@test "herdr: with no agent CLI on PATH herdr is installed, no integration runs, and that is success" {
  herdr_release v0.9.5
  rm "$BATS_TEST_TMPDIR/stubs/claude"
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  [ -x "$HOME/.local/bin/herdr" ]
  none -q '^herdr integration' "$CALLS"
  [[ $output == *"no agent CLI"* ]]
}

@test "herdr: an integration refused because the agent was never run is a note, not a failed step" {
  herdr_release v0.9.5
  HERDR_STUB_FAIL=missing run_install --yes --only herdr
  [ "$status" -eq 0 ]
  [ -x "$HOME/.local/bin/herdr" ]
  [[ $output == *"integration install claude"*"failed"* ]]
}

@test "herdr: any other integration failure fails the step, naming the agent and herdr's exit code" {
  herdr_release v0.9.5
  HERDR_STUB_FAIL=other run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"herdr integration install claude failed (exit 7)"* ]]
}

@test "herdr: an integration that drops a hook from settings.json is undone and fails the step" {
  herdr_release v0.9.5
  mkdir -p "$HOME/.claude"
  printf '%s' '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"keep-me"}]}]}}' > "$HOME/.claude/settings.json"
  cp "$HOME/.claude/settings.json" "$BATS_TEST_TMPDIR/before.json"
  HERDR_STUB_CLOBBER=1 run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"keep-me"* ]]
  cmp "$HOME/.claude/settings.json" "$BATS_TEST_TMPDIR/before.json"
  [ ! -e "$HOME/.claude/settings.json.crewkit-before" ]
}

@test "guard: a restore that fails keeps the backup, names it, and does not claim a restore" {
  herdr_release v0.9.5
  mkdir -p "$HOME/.claude"
  printf '%s' '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"keep-me"}]}]}}' > "$HOME/.claude/settings.json"
  cp "$HOME/.claude/settings.json" "$BATS_TEST_TMPDIR/before.json"
  cp_fails_on /settings.json
  HERDR_STUB_CLOBBER=1 run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"$HOME/.claude/settings.json.crewkit-before"* ]]
  [[ $output != *"is restored"* ]]
  cmp "$HOME/.claude/settings.json.crewkit-before" "$BATS_TEST_TMPDIR/before.json"
}

@test "guard: a backup that can't be made stops the step before the command runs" {
  herdr_release v0.9.5
  mkdir -p "$HOME/.claude"
  printf '%s' '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"keep-me"}]}]}}' > "$HOME/.claude/settings.json"
  cp "$HOME/.claude/settings.json" "$BATS_TEST_TMPDIR/before.json"
  cp_fails_on .crewkit-before
  HERDR_STUB_CLOBBER=1 run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"could not back up"* ]]
  none -q 'integration' "$CALLS"
  cmp "$HOME/.claude/settings.json" "$BATS_TEST_TMPDIR/before.json"
}

@test "guard: a backup left by an earlier run is never overwritten or deleted (herdr)" {
  herdr_release v0.9.5
  mkdir -p "$HOME/.claude"
  printf '%s' '{"hooks":{}}' > "$HOME/.claude/settings.json"
  printf '%s' 'precious old copy' > "$HOME/.claude/settings.json.crewkit-before"
  run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"$HOME/.claude/settings.json.crewkit-before"* ]]
  none -q 'integration' "$CALLS"
  [ "$(cat "$HOME/.claude/settings.json.crewkit-before")" = 'precious old copy' ]
}

@test "guard: a backup left by an earlier run is never deleted when settings.json is missing (rtk)" {
  rtk_release v1.1.0
  mkdir -p "$HOME/.claude"
  printf '%s' 'precious old copy' > "$HOME/.claude/settings.json.crewkit-before"
  run_install --yes --only rtk
  [ "$status" -eq 1 ]
  none -qx 'rtk init -g --auto-patch' "$CALLS"
  [ "$(cat "$HOME/.claude/settings.json.crewkit-before")" = 'precious old copy' ]
}

@test "herdr: a 'directory not found' without the 'at <path>' is not the benign case" {
  herdr_release v0.9.5
  HERDR_STUB_FAIL=vague run_install --yes --only herdr
  [ "$status" -eq 1 ]
}

@test "guard: the dropped-hook message names the command, not a shell function" {
  herdr_release v0.9.5
  mkdir -p "$HOME/.claude"
  printf '%s' '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"keep-me"}]}]}}' > "$HOME/.claude/settings.json"
  HERDR_STUB_CLOBBER=1 run_install --yes --only herdr
  [[ $output == *"herdr integration install claude dropped"* ]]
}

@test "herdr: a failed version check names herdr, not the asset file" {
  herdr_release v0.9.5 linux amd64 "herdr 0.9.4"
  run_install --yes --only herdr
  [[ $output == *"downloaded herdr reports 'herdr 0.9.4' to herdr --version"* ]]
}

@test "herdr: an integration that keeps the hooks leaves no backup behind" {
  herdr_release v0.9.5
  mkdir -p "$HOME/.claude"
  printf '%s' '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"keep-me"}]}]}}' > "$HOME/.claude/settings.json"
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  [ ! -e "$HOME/.claude/settings.json.crewkit-before" ]
}

@test "herdr: without jq on PATH and claude present, the step fails naming jq before anything is installed" {
  herdr_release v0.9.5
  local d="$BATS_TEST_TMPDIR/nojq" t
  mkdir -p "$d"
  for t in bash env tar gzip sed grep awk cut mktemp install mv cp rm cmp mkdir chmod cat dirname sha256sum shasum uname curl tr head claude; do
    ln -s "$(command -v "$t")" "$d/$t" 2>/dev/null || true
  done
  PATH="$d" run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"jq"* ]]
  [ ! -e "$HOME/.local/bin/herdr" ]
}

@test "herdr: a sha mismatch installs nothing and runs nothing" {
  herdr_release v0.9.5
  sed -i.bak "s/^HERDR_SHA256_linux_amd64=.*/HERDR_SHA256_linux_amd64=$(hex64 1)/" "$TREE/pins/herdr.env"
  run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"sha256 mismatch"* ]]
  [ ! -e "$HOME/.local/bin/herdr" ]
  none -q 'integration' "$CALLS"
}

@test "herdr: a binary that reports another version is refused before it replaces anything" {
  herdr_release v0.9.5 linux amd64 "herdr 0.9.4"
  # A readable older one, so the refusal is the download's check and not the downgrade guard's.
  put_bin "$HOME/.local/bin/herdr" "echo 'herdr 0.9.3'"
  cp "$HOME/.local/bin/herdr" "$BATS_TEST_TMPDIR/herdr.before"
  run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"the downloaded herdr reports"*"herdr 0.9.5"* ]]
  cmp "$HOME/.local/bin/herdr" "$BATS_TEST_TMPDIR/herdr.before"
  none -q 'integration' "$CALLS"
}

@test "herdr: a version that only starts like the pin (0.9.50) is refused" {
  herdr_release v0.9.5 linux amd64 "herdr 0.9.50"
  run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.local/bin/herdr" ]
}

@test "herdr: only the first line of --version counts" {
  herdr_release v0.9.5 linux amd64 "herdr 0.9.5
more text"
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
}

@test "herdr: on linux arm64 the aarch64-unknown-linux-musl tarball is fetched" {
  export FAKE_ARCH=aarch64
  herdr_release v0.9.5 linux arm64
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  grep -q 'herdr-v0.9.5-aarch64-unknown-linux-musl.tar.gz$' "$CALLS"
}

@test "herdr: on macOS the apple-darwin tarballs are fetched" {
  export FAKE_OS=Darwin FAKE_ARCH=arm64
  herdr_release v0.9.5 darwin arm64
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  grep -q 'herdr-v0.9.5-aarch64-apple-darwin.tar.gz$' "$CALLS"
  export FAKE_ARCH=x86_64
  herdr_release v0.9.5 darwin amd64
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  grep -q 'herdr-v0.9.5-x86_64-apple-darwin.tar.gz$' "$CALLS"
}

# --- herdr: the fork's release (tarball + per-asset .sha256) ---

herdr_asset() { echo "herdr-$1-x86_64-unknown-linux-musl.tar.gz"; }

@test "herdr: a .sha256 file that lists another hash is refused before anything is unpacked or run" {
  herdr_release v0.9.5-ev.2 linux amd64 "herdr 0.9.5-ev.2"
  local a; a=$(herdr_asset v0.9.5-ev.2)
  printf '%s  %s\n' "$(hex64 1)" "$a" > "$FIXTURES/$a.sha256"
  spy_tar
  run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"$a.sha256 for v0.9.5-ev.2 does not list $a with the pinned sha256"* ]]
  [ ! -e "$HOME/.local/bin/herdr" ]
  none -q '^tar' "$CALLS"
  none -q '^herdr' "$CALLS"
}

@test "herdr: a .sha256 file that does not name the asset is refused" {
  herdr_release v0.9.5-ev.2 linux amd64 "herdr 0.9.5-ev.2"
  local a; a=$(herdr_asset v0.9.5-ev.2)
  printf '%s  %s\n' "$(sha_of "$FIXTURES/$a")" "herdr-other.tar.gz" > "$FIXTURES/$a.sha256"
  spy_tar
  run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"$a.sha256 for v0.9.5-ev.2 does not list $a with the pinned sha256"* ]]
  [ ! -e "$HOME/.local/bin/herdr" ]
  none -q '^tar' "$CALLS"
  none -q '^herdr' "$CALLS"
}

@test "herdr: a missing .sha256 file is refused" {
  herdr_release v0.9.5-ev.2 linux amd64 "herdr 0.9.5-ev.2"
  rm "$FIXTURES/$(herdr_asset v0.9.5-ev.2).sha256"
  spy_tar
  run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"download failed"*".sha256"* ]]
  none -q '^tar' "$CALLS"
  none -q '^herdr' "$CALLS"
  [ ! -e "$HOME/.local/bin/herdr" ]
}

@test "herdr: a tarball without a herdr file is refused" {
  herdr_release v0.9.5-ev.2 linux amd64 "herdr 0.9.5-ev.2"
  local a stage="$BATS_TEST_TMPDIR/stage-other"; a=$(herdr_asset v0.9.5-ev.2)
  mkdir -p "$stage"; echo x > "$stage/README"
  tar -czf "$FIXTURES/$a" -C "$stage" README
  herdr_repin v0.9.5-ev.2 linux amd64
  run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"no herdr"* ]]
  [ ! -e "$HOME/.local/bin/herdr" ]
}

@test "herdr: a tarball whose herdr is not a plain file, or that holds a .. member, is refused" {
  herdr_release v0.9.5-ev.2 linux amd64 "herdr 0.9.5-ev.2"
  local a stage="$BATS_TEST_TMPDIR/stage-bad"; a=$(herdr_asset v0.9.5-ev.2)
  mkdir -p "$stage"; ln -s /bin/sh "$stage/herdr"
  tar -czf "$FIXTURES/$a" -C "$stage" herdr
  herdr_repin v0.9.5-ev.2 linux amd64
  run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"unsafe entry"* ]]
  [ ! -e "$HOME/.local/bin/herdr" ]
  # Under the "herdr archive unpacked without safe_extract" mutant the symlink half fails first
  # (plain tar unpacks the link, so there is no "unsafe entry"), so it is the half that kills it.
  rm "$stage/herdr"; echo x > "$stage/herdr"
  python3 -c 'import sys, tarfile
t = tarfile.open(sys.argv[1], "w:gz"); t.add(sys.argv[2], arcname="../herdr"); t.close()' "$FIXTURES/$a" "$stage/herdr"
  herdr_repin v0.9.5-ev.2 linux amd64
  run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"unsafe path"* ]]
  [ ! -e "$HOME/.local/bin/herdr" ]
}

@test "herdr: a tarball whose herdr is a directory is refused" {
  herdr_release v0.9.5-ev.2 linux amd64 "herdr 0.9.5-ev.2"
  local a stage="$BATS_TEST_TMPDIR/stage-dir"; a=$(herdr_asset v0.9.5-ev.2)
  mkdir -p "$stage/herdr"; echo x > "$stage/herdr/inner"
  tar -czf "$FIXTURES/$a" -C "$stage" herdr
  herdr_repin v0.9.5-ev.2 linux amd64
  run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $output == *"no herdr binary"* ]]
  [ ! -e "$HOME/.local/bin/herdr" ]
}

@test "herdr: with HERDR_VERSION=0.9.5 and tag v0.9.5-ev.2, 'herdr 0.9.5' installs" {
  herdr_release v0.9.5-ev.2 linux amd64 "herdr 0.9.5" 0.9.5
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  [ -x "$HOME/.local/bin/herdr" ]
}

@test "herdr: with HERDR_VERSION=0.9.5, 'herdr 0.9.5-ev.2' and 'herdr 0.9.50' are refused" {
  local bad
  for bad in "herdr 0.9.5-ev.2" "herdr 0.9.50"; do
    herdr_release v0.9.5-ev.2 linux amd64 "$bad" 0.9.5
    run_install --yes --only herdr
    [ "$status" -eq 1 ] || { echo "accepted $bad"; return 1; }
    [ ! -e "$HOME/.local/bin/herdr" ]
  done
}

@test "herdr: without HERDR_VERSION, tag v0.9.5-ev.2 needs exactly 'herdr 0.9.5-ev.2'" {
  herdr_release v0.9.5-ev.2 linux amd64 "herdr 0.9.5"
  run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.local/bin/herdr" ]
  herdr_release v0.9.5-ev.2
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
}

@test "herdr: a malformed HERDR_VERSION is refused, naming pins/herdr.env" {
  local bad
  for bad in "0.9" "v0.9.5" "0.9.5-" "0.9.5 x" "0.9.5+meta"; do
    herdr_release v0.9.5-ev.2 linux amd64 "herdr 0.9.5" 0.9.5
    sed -i.bak "s|^HERDR_VERSION=.*|HERDR_VERSION=$bad|" "$TREE/pins/herdr.env"
    run_install --yes --only herdr
    [ "$status" -eq 1 ] || { echo "accepted $bad"; return 1; }
    [[ $output == *"pins/herdr.env"* ]]
    none -q '^curl' "$CALLS"
  done
}

# --- herdr installed elsewhere: named, never run, never changed -------------------------------

# only_path DIR...: PATH is the stubs, then DIR..., then the system's. The developer's own herdr
# is left off it.
only_path() {
  [[ ! -e /usr/bin/herdr && ! -e /bin/herdr ]] || skip "herdr is installed system-wide"
  local d p="$BATS_TEST_TMPDIR/stubs"
  for d in "$@"; do p="$p:$d"; done
  PATH="$p:/usr/bin:/bin"
}

# other_herdr FILE: a herdr that is not the installer's; running it leaves a mark in $CALLS.
other_herdr() {
  mkdir -p "${1%/*}"
  # shellcheck disable=SC2016  # the format is the stub's text
  printf '#!/bin/sh\necho "other-herdr-ran $*" >> %q\n' "$CALLS" > "$1"
  chmod +x "$1"
}

# brew_herdr ROOT: a Homebrew layout under ROOT: ROOT/bin/herdr links into the Cellar.
brew_herdr() {
  other_herdr "$1/Cellar/herdr/0.9.1/bin/herdr"
  cp "$1/Cellar/herdr/0.9.1/bin/herdr" "$BATS_TEST_TMPDIR/other.before"
  mkdir -p "$1/bin"
  ln -s ../Cellar/herdr/0.9.1/bin/herdr "$1/bin/herdr"
}

# brew_untouched ROOT: the link and the file brew_herdr made are as they were, and never ran.
brew_untouched() {
  [ -L "$1/bin/herdr" ]
  [ "$(readlink "$1/bin/herdr")" = ../Cellar/herdr/0.9.1/bin/herdr ]
  cmp "$1/Cellar/herdr/0.9.1/bin/herdr" "$BATS_TEST_TMPDIR/other.before"
  none -q '^other-herdr-ran' "$CALLS"
}

# said LINE: LINE is one whole line of the output.
said() { grep -qxF -- "$1" <<<"$output" || { echo "missing line: $1"; echo "$output"; return 1; }; }

brew_line() { printf '  another herdr found: %s (version 0.9.1, read from its Homebrew link)' "$1"; }

# shellcheck disable=SC2016  # the backticks are printed as they are
plain_line() { printf '  another herdr found: %s (version not read; `%s --version` prints it)' "$1" "$1"; }

runs_line() { printf '  note: with this PATH the command herdr runs %s' "$1"; }

will_line() { printf '  note: with this PATH, once installed, the command herdr will run %s' "$1"; }

# shellcheck disable=SC2016  # the backticks are printed as they are
server_line() { printf '%s' '  note: a herdr server already running keeps its build until it is restarted. If yours was started before this build was installed: stopping it ends every session in its panes, so when you can lose them, after this step, run `herdr server stop`, then start herdr again'; }

# path_line DIR: the remedy when another herdr, in DIR, wins.
path_line() { printf '  note: to have the command herdr run %s, put ~/.local/bin before %s on your PATH. A herdr server already running keeps its build until it is restarted, which ends every session in its panes' "$HOME/.local/bin/herdr" "$1"; }

# shellcheck disable=SC2016  # the backticks are printed as they are
keep_one_line() { printf '%s' '  note: to remove the Homebrew copy, if nothing else needs it: `brew uninstall herdr` (`brew unlink herdr` only takes it off the PATH); the installer removes nothing'; }

@test "herdr elsewhere: a dry run names a Homebrew copy with the version from its link, and changes nothing" {
  herdr_release v0.9.5
  local root="$BATS_TEST_TMPDIR/homebrew"
  brew_herdr "$root"
  only_path "$root/bin" "$HOME/.local/bin"
  run_install --only herdr
  [ "$status" -eq 0 ]
  said "$(brew_line "$root/bin/herdr")"
  said "$(runs_line "$root/bin/herdr")"
  said "$(path_line "$root/bin")"
  [[ $output != *"server stop"* ]]
  [[ $output != *"brew uninstall"* ]]
  brew_untouched "$root"
  [ ! -e "$HOME/.local/bin/herdr" ]
  [ ! -L "$HOME/.local/bin/herdr" ]
}

@test "herdr elsewhere: --yes installs beside a Homebrew copy, names it and leaves it alone" {
  herdr_release v0.9.5
  local root="$BATS_TEST_TMPDIR/homebrew"
  brew_herdr "$root"
  only_path "$root/bin" "$HOME/.local/bin"
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  said "$(brew_line "$root/bin/herdr")"
  said "$(runs_line "$root/bin/herdr")"
  said "$(path_line "$root/bin")"
  # Ours is not there yet when the lines are printed, so nothing is offered for removal.
  [[ $output != *"brew uninstall"* ]]
  brew_untouched "$root"
  [ -x "$HOME/.local/bin/herdr" ]
  cmp "$BATS_TEST_TMPDIR/stage-herdr/herdr" "$HOME/.local/bin/herdr"
}

@test "herdr elsewhere: a plain file later on PATH is named without a version, and the command herdr runs ours" {
  herdr_release v0.9.5
  local other="$BATS_TEST_TMPDIR/other/herdr"
  other_herdr "$other"
  cp "$other" "$BATS_TEST_TMPDIR/other.before"
  only_path "$HOME/.local/bin" "${other%/*}"
  run_install --only herdr
  [ "$status" -eq 0 ]
  said "$(plain_line "$other")"
  said "$(will_line "$HOME/.local/bin/herdr")"
  [[ $output != *"the command herdr runs"* ]]
  [[ $output != *"before "*" on your PATH"* ]]
  said "$(server_line)"
  [[ $output != *"brew uninstall"* ]]
  [[ $output != *"brew unlink"* ]]
  cmp "$other" "$BATS_TEST_TMPDIR/other.before"
  none -q '^other-herdr-ran' "$CALLS"
  # With ours installed too, a copy that is not Homebrew's gets no brew advice.
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  said "$(runs_line "$HOME/.local/bin/herdr")"
  [[ $output != *"brew uninstall"* ]]
  none -q '^other-herdr-ran' "$CALLS"
}

@test "herdr elsewhere: ours on PATH, and a link to it from another directory, are not another copy" {
  herdr_release v0.9.5
  local links="$BATS_TEST_TMPDIR/links" mode
  mkdir -p "$links"
  only_path "$links" "$HOME/.local/bin"
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  said "herdr:"
  [[ $output != *"another herdr"* ]]
  [[ $output != *"the command herdr runs"* ]]
  [[ $output != *"server stop"* ]]
  ln -s "$HOME/.local/bin/herdr" "$links/herdr"
  for mode in '' --yes; do
    # shellcheck disable=SC2086  # no argument for the dry run
    run_install $mode --only herdr
    [ "$status" -eq 0 ]
    said "herdr:"
    [[ $output != *"another herdr"* ]]
    [[ $output != *"the command herdr runs"* ]]
    [[ $output != *"server stop"* ]]
  done
}

@test "herdr elsewhere: a Homebrew copy that ~/.local/bin/herdr only links to is still named" {
  herdr_release v0.9.5
  local root="$BATS_TEST_TMPDIR/homebrew"
  brew_herdr "$root"
  mkdir -p "$HOME/.local/bin"
  ln -s "$root/bin/herdr" "$HOME/.local/bin/herdr"
  only_path "$root/bin" "$HOME/.local/bin"
  run_install --only herdr
  # The step's downgrade check, as before, runs what is at ~/.local/bin/herdr and refuses this
  # silent stand-in; the copy is named before that.
  said "$(brew_line "$root/bin/herdr")"
  # Removing the Homebrew copy would leave ours a link to nothing.
  [[ $output != *"brew uninstall"* ]]
  [ "$(readlink "$HOME/.local/bin/herdr")" = "$root/bin/herdr" ]
  cmp "$root/Cellar/herdr/0.9.1/bin/herdr" "$BATS_TEST_TMPDIR/other.before"
}

@test "herdr elsewhere: a second --yes run, with the pinned release installed already, still names the other copy" {
  herdr_release v0.9.5
  local root="$BATS_TEST_TMPDIR/homebrew"
  brew_herdr "$root"
  only_path "$HOME/.local/bin" "$root/bin"
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  said "  herdr v0.9.5 is installed already: nothing to download"
  said "$(brew_line "$root/bin/herdr")"
  said "$(runs_line "$HOME/.local/bin/herdr")"
  said "$(server_line)"
  said "$(keep_one_line)"
  [[ $output != *"once installed"* ]]
  brew_untouched "$root"
}

@test "herdr elsewhere: with the Homebrew copy first and ours installed, the PATH remedy and the removal are both named" {
  herdr_release v0.9.5
  local root="$BATS_TEST_TMPDIR/homebrew"
  brew_herdr "$root"
  only_path "$root/bin" "$HOME/.local/bin"
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  said "$(runs_line "$root/bin/herdr")"
  said "$(path_line "$root/bin")"
  said "$(keep_one_line)"
  [[ $output != *"server stop"* ]]
  brew_untouched "$root"
}

@test "herdr elsewhere: with ~/.local/bin not on PATH, no removal of the Homebrew copy is offered" {
  herdr_release v0.9.5
  local root="$BATS_TEST_TMPDIR/homebrew"
  brew_herdr "$root"
  only_path "$root/bin"
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  said "$(path_line "$root/bin")"
  [[ $output != *"brew uninstall"* ]]
}

@test "herdr elsewhere: no removal is offered unless ~/.local/bin/herdr is the installed pinned build" {
  herdr_release v0.9.5
  local root="$BATS_TEST_TMPDIR/homebrew" bin="$HOME/.local/bin" kind
  brew_herdr "$root"
  only_path "$bin" "$root/bin"
  for kind in broken wrapper directory; do
    mkdir -p "$bin"
    mv "$bin/herdr" "$BATS_TEST_TMPDIR/was-$kind" 2>/dev/null || true
    case $kind in
      broken) printf '#!/bin/sh\nexit 1\n' > "$bin/herdr" ;;
      # A wrapper that answers as the pinned release does: only its hash tells it apart.
      wrapper) printf '#!/bin/sh\necho "herdr 0.9.5"\n' > "$bin/herdr" ;;
      directory) mkdir "$bin/herdr" ;;
    esac
    [[ $kind == directory ]] || chmod +x "$bin/herdr"
    run_install --only herdr
    said "$(brew_line "$root/bin/herdr")"
    [[ $output != *"brew uninstall"* ]] || { echo "offered with ours $kind"; return 1; }
    [[ $kind != directory || $output != *"the command herdr runs $bin/herdr"* ]]
  done
}

@test "herdr elsewhere: a dry run with the pinned release installed offers the removal" {
  herdr_release v0.9.5
  local root="$BATS_TEST_TMPDIR/homebrew"
  brew_herdr "$root"
  only_path "$HOME/.local/bin" "$root/bin"
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  run_install --only herdr
  [ "$status" -eq 0 ]
  said "$(keep_one_line)"
  brew_untouched "$root"
}

@test "herdr elsewhere: one copy reached through two folder names is named once" {
  herdr_release v0.9.5
  local root="$BATS_TEST_TMPDIR/homebrew"
  brew_herdr "$root"
  ln -s "$root/bin" "$BATS_TEST_TMPDIR/alias"
  only_path "$root/bin" "$BATS_TEST_TMPDIR/alias"
  run_install --only herdr
  [ "$status" -eq 0 ]
  [ "$(grep -c 'another herdr found' <<<"$output")" -eq 1 ]
}

@test "herdr elsewhere: a path with spaces, shell characters or a control character is printed quoted" {
  herdr_release v0.9.5
  local spaced="$BATS_TEST_TMPDIR/My Tools" evil="$BATS_TEST_TMPDIR/a;touch INJECTED;b" esc="$BATS_TEST_TMPDIR/x"$'\e'"y" d q
  for d in "$spaced" "$evil" "$esc"; do
    other_herdr "$d/herdr"
    only_path "$d"
    run_install --only herdr
    [ "$status" -eq 0 ]
    printf -v q %q "$d/herdr"
    said "$(plain_line "$q")"
    said "$(runs_line "$q")"
    [[ $output != *$'\e'* ]]
  done
}

@test "herdr elsewhere: a directory listed twice on PATH names its copy once" {
  herdr_release v0.9.5
  local root="$BATS_TEST_TMPDIR/homebrew"
  brew_herdr "$root"
  only_path "$root/bin" "$HOME/.local/bin" "$root/bin"
  run_install --only herdr
  [ "$status" -eq 0 ]
  said "$(brew_line "$root/bin/herdr")"
  [ "$(grep -cxF -- "$(brew_line "$root/bin/herdr")" <<<"$output")" -eq 1 ]
  brew_untouched "$root"
}

@test "rtk: installs the pinned archive and runs rtk init -g" {
  rtk_release v1.1.0
  run_install --yes --only rtk
  [ "$status" -eq 0 ]
  [ -x "$HOME/.local/bin/rtk" ]
  grep -qx 'curl https://example.test/OWNER/rtk/releases/download/v1.1.0/rtk-x86_64-unknown-linux-musl.tar.gz' "$CALLS"
  grep -qx 'rtk init -g --auto-patch' "$CALLS"
  grep -qx '@RTK.md' "$HOME/.claude/CLAUDE.md"
  jq -e '[..|.command? // empty] | index("rtk hook claude")' "$HOME/.claude/settings.json"
}

@test "rtk: a sha mismatch installs nothing" {
  rtk_release v1.1.0
  sed -i.bak "s/^RTK_SHA256_linux_amd64=.*/RTK_SHA256_linux_amd64=$(hex64 1)/" "$TREE/pins/rtk.env"
  run_install --yes --only rtk
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.local/bin/rtk" ]
  none -q '^rtk' "$CALLS"
}

@test "rtk: an archive the release's checksums.txt disagrees with is refused" {
  rtk_release v1.1.0
  printf '%s  rtk-x86_64-unknown-linux-musl.tar.gz\n' "$(hex64 2)" > "$FIXTURES/checksums.txt"
  run_install --yes --only rtk
  [ "$status" -eq 1 ]
  [[ $output == *"checksums.txt"* ]]
  [ ! -e "$HOME/.local/bin/rtk" ]
}

@test "rtk: an archive missing from checksums.txt is refused" {
  rtk_release v1.1.0
  : > "$FIXTURES/checksums.txt"
  run_install --yes --only rtk
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.local/bin/rtk" ]
}

@test "rtk: a binary that reports another version is refused before it replaces anything" {
  rtk_release v1.1.0 linux amd64 "rtk 1.0.9"
  run_install --yes --only rtk
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.local/bin/rtk" ]
  none -q '^rtk' "$CALLS"
}

@test "rtk: an archive without an rtk binary is refused" {
  rtk_release v1.1.0
  local empty="$BATS_TEST_TMPDIR/empty-rtk"
  mkdir -p "$empty"; echo x > "$empty/LICENSE"
  tar -czf "$FIXTURES/rtk-x86_64-unknown-linux-musl.tar.gz" -C "$empty" LICENSE
  sed -i.bak "s/^RTK_SHA256_linux_amd64=.*/RTK_SHA256_linux_amd64=$(sha_of "$FIXTURES/rtk-x86_64-unknown-linux-musl.tar.gz")/" "$TREE/pins/rtk.env"
  sums rtk
  run_install --yes --only rtk
  [ "$status" -eq 1 ]
  [[ $output == *"no rtk binary"* ]]
}

@test "rtk: on each other target the matching triple is fetched" {
  export FAKE_ARCH=aarch64
  rtk_release v1.1.0 linux arm64
  run_install --yes --only rtk
  [ "$status" -eq 0 ]
  grep -q 'rtk-aarch64-unknown-linux-gnu.tar.gz$' "$CALLS"
  export FAKE_OS=Darwin FAKE_ARCH=arm64
  rtk_release v1.1.0 darwin arm64
  run_install --yes --only rtk
  grep -q 'rtk-aarch64-apple-darwin.tar.gz$' "$CALLS"
  export FAKE_ARCH=x86_64
  rtk_release v1.1.0 darwin amd64
  run_install --yes --only rtk
  grep -q 'rtk-x86_64-apple-darwin.tar.gz$' "$CALLS"
}

@test "rtk: existing settings.json hooks survive rtk init -g" {
  rtk_release v1.1.0
  mkdir -p "$HOME/.claude"
  printf '%s' '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"keep-me"}]}]}}' > "$HOME/.claude/settings.json"
  run_install --yes --only rtk
  [ "$status" -eq 0 ]
  jq -e '[..|.command? // empty] | index("keep-me") and index("rtk hook claude")' "$HOME/.claude/settings.json"
}

@test "rtk: an init that drops a hook is undone and fails the step" {
  rtk_release v1.1.0
  mkdir -p "$HOME/.claude"
  printf '%s' '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"keep-me"}]}]}}' > "$HOME/.claude/settings.json"
  RTK_STUB_CLOBBER=1 run_install --yes --only rtk
  [ "$status" -eq 1 ]
  [[ $output == *"keep-me"* ]]
  jq -e '[..|.command? // empty] == ["keep-me"]' "$HOME/.claude/settings.json"
}

@test "rtk: an init that fails after editing settings.json is undone and fails the step" {
  rtk_release v1.1.0
  mkdir -p "$HOME/.claude"
  printf '%s' '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"keep-me"}]}]}}' > "$HOME/.claude/settings.json"
  cp "$HOME/.claude/settings.json" "$BATS_TEST_TMPDIR/before.json"
  RTK_STUB_FAIL=1 run_install --yes --only rtk
  [ "$status" -eq 1 ]
  [[ $output == *"rtk init -g failed"* ]]
  cmp "$HOME/.claude/settings.json" "$BATS_TEST_TMPDIR/before.json"
  [ ! -e "$HOME/.claude/settings.json.crewkit-before" ]
}

@test "rtk: only the first line of --version counts" {
  rtk_release v1.1.0 linux amd64 "rtk 1.1.0
more text"
  run_install --yes --only rtk
  [ "$status" -eq 0 ]
}

@test "rtk: a version that only starts like the pin (1.1.00) is refused" {
  rtk_release v1.1.0 linux amd64 "rtk 1.1.00"
  run_install --yes --only rtk
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.local/bin/rtk" ]
}

@test "rtk: a re-run with the hook and @RTK.md present doesn't call rtk init" {
  rtk_release v1.1.0
  run_install --yes --only rtk
  [ "$status" -eq 0 ]
  : > "$CALLS"
  run_install --yes --only rtk
  [ "$status" -eq 0 ]
  none -qx 'rtk init -g --auto-patch' "$CALLS"
}

@test "rtk: the hook present but no @RTK.md line still runs rtk init" {
  rtk_release v1.1.0
  mkdir -p "$HOME/.claude"
  printf '%s' '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"rtk hook claude"}]}]}}' > "$HOME/.claude/settings.json"
  run_install --yes --only rtk
  [ "$status" -eq 0 ]
  grep -qx 'rtk init -g --auto-patch' "$CALLS"
}

@test "rtk: settings.json that isn't JSON is refused before rtk init touches it" {
  rtk_release v1.1.0
  mkdir -p "$HOME/.claude"
  echo 'not json' > "$HOME/.claude/settings.json"
  run_install --yes --only rtk
  [ "$status" -eq 1 ]
  none -qx 'rtk init -g --auto-patch' "$CALLS"
  [ "$(cat "$HOME/.claude/settings.json")" = 'not json' ]
}

@test "rtk: without jq the step fails naming it" {
  rtk_release v1.1.0
  local d="$BATS_TEST_TMPDIR/nojq" t
  mkdir -p "$d"
  for t in bash env tar gzip sed grep awk cut mktemp install mv cp rm cmp mkdir chmod cat dirname sha256sum shasum uname curl tr head; do
    ln -s "$(command -v "$t")" "$d/$t" 2>/dev/null || true
  done
  PATH="$d" run_install --yes --only rtk
  [ "$status" -eq 1 ]
  [[ $output == *"jq"* ]]
  [ ! -e "$HOME/.local/bin/rtk" ]
}

@test "--only herdr, rtk and cli are accepted; --only nope is a usage error" {
  run_install --only herdr
  [ "$status" -eq 0 ]
  run_install --only rtk
  [ "$status" -eq 0 ]
  run_install --only cli
  [ "$status" -eq 0 ]
  run_install --only nope
  [ "$status" -eq 64 ]
}

@test "the default steps run in order: bitc memsync herdr rtk plugins cli" {
  run_install
  [ "$status" -eq 0 ]
  local order
  order=$(grep -E '^(bitc|memsync|herdr|rtk|plugins|cli):' <<<"$output" | tr -d '\n')
  [ "$order" = 'bitc:memsync:herdr:rtk:plugins:cli:' ]
}

@test "dry run names the herdr and rtk assets and downloads nothing" {
  herdr_release v0.9.5
  rtk_release v1.1.0
  run_install
  [ "$status" -eq 0 ]
  [[ $output == *herdr-v0.9.5-x86_64-unknown-linux-musl.tar.gz* && $output == *herdr-v0.9.5-x86_64-unknown-linux-musl.tar.gz.sha256* && $output == *rtk-x86_64-unknown-linux-musl.tar.gz* ]]
  none -q '^curl' "$CALLS"
  none -q '^herdr' "$CALLS"
  [ ! -e "$HOME/.local/bin/herdr" ]
}

@test "herdr and rtk: an unpinned tool is skipped" {
  run_install --yes --only herdr --only rtk
  [ "$status" -eq 0 ]
  [[ $output == *"pins/herdr.env has no release pinned"* && $output == *"pins/rtk.env has no release pinned"* ]]
  none -q '^curl' "$CALLS"
}

# ---- cli -----------------------------------------------------------------------------------------

@test "cli: --yes links ~/.local/bin/crewkit to the tree's bin/crewkit" {
  run_install --yes --only cli
  [ "$status" -eq 0 ]
  [ -L "$HOME/.local/bin/crewkit" ]
  [ "$(readlink "$HOME/.local/bin/crewkit")" = "$TREE/bin/crewkit" ]
}

@test "cli: a second run says the link is already current and changes nothing" {
  run_install --yes --only cli
  run_install --yes --only cli
  [ "$status" -eq 0 ]
  [[ $output == *"already"* ]]
  [ "$(readlink "$HOME/.local/bin/crewkit")" = "$TREE/bin/crewkit" ]
}

@test "cli: a dry run prints the link and makes none" {
  run_install --only cli
  [ "$status" -eq 0 ]
  [[ $output == *"ln -s $TREE/bin/crewkit $HOME/.local/bin/crewkit"* ]]
  [ -z "$(ls -A "$HOME")" ]
}

@test "cli: an existing crewkit that isn't our link is refused" {
  mkdir -p "$HOME/.local/bin"
  echo "my own script" > "$HOME/.local/bin/crewkit"
  run_install --yes --only cli
  [ "$status" -eq 1 ]
  [ ! -L "$HOME/.local/bin/crewkit" ]
  [ "$(cat "$HOME/.local/bin/crewkit")" = "my own script" ]
  [[ $output == *"crewkit"*"not"* ]]
}

@test "cli: a link to some other file, or a dangling one, is refused and left alone" {
  mkdir -p "$HOME/.local/bin"
  ln -s /somewhere/else "$HOME/.local/bin/crewkit"
  run_install --yes --only cli
  [ "$status" -eq 1 ]
  [ "$(readlink "$HOME/.local/bin/crewkit")" = /somewhere/else ]
  run_install --only cli
  [ "$status" -eq 1 ]
}

@test "cli: a directory named crewkit is refused" {
  mkdir -p "$HOME/.local/bin/crewkit"
  run_install --yes --only cli
  [ "$status" -eq 1 ]
  [ -d "$HOME/.local/bin/crewkit" ]
  [ ! -L "$HOME/.local/bin/crewkit" ]
}

# stub_bash_at FILE VERSION: write a bash at FILE that answers the installer's version probe
# (`bash -c '...BASH_VERSINFO...'`) with VERSION (MAJOR.MINOR), as the stock macOS bash 3.2
# would; VERSION "fail" makes the probe exit 1 with no output. Anything else it is asked to run
# (the installer's own `#!/usr/bin/env bash` start) goes to the real bash.
stub_bash_at() {
  local real answer
  real=$(PATH=${PATH#"$BATS_TEST_TMPDIR/stubs:"} command -v bash)
  if [[ $2 == fail ]]; then answer='exit 1'; else answer=$(printf 'echo %q' "$2"); fi
  mkdir -p "$(dirname "$1")"
  # shellcheck disable=SC2016  # expands in the stub
  printf '#!/bin/sh\ncase "$1:$2" in -c:*BASH_VERSINFO*) %s ;; *) exec %q "$@" ;; esac\n' "$answer" "$real" > "$1"
  chmod +x "$1"
}

# stub_bash VERSION: the first bash on PATH reports VERSION. setup gives every test 5.2, so a
# host with an old bash first on PATH cannot change a result.
stub_bash() { stub_bash_at "$BATS_TEST_TMPDIR/stubs/bash" "$1"; }

# stub_brew PREFIX: a brew on PATH whose `--prefix` is PREFIX.
stub_brew() {
  printf '#!/bin/sh\necho %q\n' "$1" > "$BATS_TEST_TMPDIR/stubs/brew"
  chmod +x "$BATS_TEST_TMPDIR/stubs/brew"
}

old_bash() { stub_bash "$1"; }

@test "cli: a bash older than 4.4 on PATH fails the step, names brew install bash and links nothing" {
  old_bash 3.2
  run_install --yes --only cli
  [ "$status" -eq 1 ]
  [[ $output == *"bash 4.4"* ]]
  [[ $output == *"brew install bash"* ]]
  [ ! -e "$HOME/.local/bin/crewkit" ]
  [ ! -L "$HOME/.local/bin/crewkit" ]
}

@test "cli: 4.3 is refused, 4.4 and 5.2 are accepted" {
  old_bash 4.3
  run_install --yes --only cli
  [ "$status" -eq 1 ]
  [ ! -L "$HOME/.local/bin/crewkit" ]
  old_bash 4.4
  run_install --yes --only cli
  [ "$status" -eq 0 ]
  [ -L "$HOME/.local/bin/crewkit" ]
  old_bash 5.2
  run_install --yes --only cli
  [ "$status" -eq 0 ]
}

@test "cli: a bash that reports nothing usable is refused" {
  old_bash 'not a version'
  run_install --yes --only cli
  [ "$status" -eq 1 ]
  [[ $output == *"brew install bash"* ]]
  [ ! -L "$HOME/.local/bin/crewkit" ]
}

@test "cli: a probe that fails is refused, not taken for a good bash" {
  old_bash fail
  run_install --yes --only cli
  [ "$status" -eq 1 ]
  [[ $output == *"brew install bash"* ]]
  [ ! -L "$HOME/.local/bin/crewkit" ]
}

@test "cli: an old bash first on PATH and a good Homebrew bash: names its directory, links nothing" {
  old_bash 3.2
  stub_bash_at "$BATS_TEST_TMPDIR/brewprefix/bin/bash" 5.2
  stub_brew "$BATS_TEST_TMPDIR/brewprefix"
  run_install --yes --only cli
  [ "$status" -eq 1 ]
  [[ $output == *"$BATS_TEST_TMPDIR/brewprefix/bin first on PATH"* ]]
  [[ $output != *"brew install bash"* ]]
  [ ! -L "$HOME/.local/bin/crewkit" ]
}

@test "cli: a Homebrew bash that is itself too old still gets the brew install bash advice" {
  old_bash 3.2
  stub_bash_at "$BATS_TEST_TMPDIR/brewprefix/bin/bash" 4.3
  stub_brew "$BATS_TEST_TMPDIR/brewprefix"
  run_install --yes --only cli
  [ "$status" -eq 1 ]
  [[ $output == *"brew install bash"* ]]
}

@test "cli: a dry run also reports an old bash and exits 1" {
  old_bash 3.2
  run_install --only cli
  [ "$status" -eq 1 ]
  [[ $output == *"brew install bash"* ]]
}

@test "cli: an old bash does not stop the steps before it" {
  old_bash 3.2
  run_install --yes --only plugins --only cli
  [ "$status" -eq 1 ]
  [[ $output == *"plugins:"* ]]
  [[ $output == *"brew install bash"* ]]
}

@test "cli: is the last default step" {
  run_install
  [ "$status" -eq 0 ]
  [[ $output == *$'\ncli:'* ]]
  [[ ${output##*$'\n'plugins:} == *$'\ncli:'* ]]
}

# --- No bootstrap flags: the memsync step pauses (exit 3) and the other steps still run ---

all_releases() {
  bitc_release v0.2.0
  memsync_release v0.1.0
  herdr_release v0.9.5
  rtk_release v1.1.0
}

@test "no bootstrap flags: --yes installs the other steps, never runs bootstrap, and exits 3 with the note" {
  all_releases
  run_install --yes
  [ "$status" -eq 3 ]
  [ -x "$HOME/.local/bin/bitc" ]
  [ -x "$HOME/.local/bin/herdr" ]
  [ -x "$HOME/.local/bin/rtk" ]
  grep -qx 'claude plugin install crew-nodes@crewkit' "$CALLS"
  grep -qx 'rtk init -g --auto-patch' "$CALLS"
  grep -qx 'curl https://example.test/OWNER/claude-utils/releases/download/v0.1.0/SHA256SUMS' "$CALLS"
  none -q '^bootstrap' "$CALLS"
  [[ $output == *"paused: claude-memsync's bootstrap needs flags"* ]]
  [[ $output == *"finish with: $TREE/install.sh --yes --only memsync -- <bootstrap flags>"* ]]
  [[ $output == *"install.sh: paused at the memsync step"* ]]
}

@test "no bootstrap flags: the memsync release is still checked before the pause" {
  memsync_release v0.1.0 0 "claude-memsync v9.9.9"
  run_install --yes --only memsync
  [ "$status" -eq 1 ]
  [[ $output != *"paused"* ]]
}

@test "no bootstrap flags: the dry run shows the pause in the memsync plan and exits 0" {
  all_releases
  run_install
  [ "$status" -eq 0 ]
  [[ $output == *"would pause: claude-memsync's bootstrap needs flags"* ]]
  [[ $output == *"finish with: $TREE/install.sh --yes --only memsync -- <bootstrap flags>"* ]]
  none -q '^bootstrap' "$CALLS"
}

@test "bootstrap flags given: the dry run shows no pause and --yes passes them to bootstrap" {
  all_releases
  run_install -- --host h1
  [ "$status" -eq 0 ]
  [[ $output != *"paused"* ]]
  run_install --yes -- --host h1
  [ "$status" -eq 0 ]
  [[ $output != *"paused"* ]]
  grep -Eqx 'bootstrap --prebuilt-dir [^ ]+/claude-utils-v0.1.0-linux-amd64 --host h1' "$CALLS"
  [ -x "$HOME/.local/bin/rtk" ]
}

@test "no bootstrap flags: --only memsync downloads, verifies, pauses and exits 3" {
  memsync_release v0.1.0
  run_install --yes --only memsync
  [ "$status" -eq 3 ]
  grep -qx 'curl https://example.test/OWNER/claude-utils/releases/download/v0.1.0/claude-utils-v0.1.0-linux-amd64.tar.gz' "$CALLS"
  none -q '^bootstrap' "$CALLS"
  [[ $output == *"paused at the memsync step"* ]]
}

@test "no bootstrap flags: a real failure in a later step still exits 1, not 3" {
  all_releases
  sed -i.bak "s/^HERDR_SHA256_linux_amd64=.*/HERDR_SHA256_linux_amd64=$(hex64 0)/" "$TREE/pins/herdr.env"
  run_install --yes
  [ "$status" -eq 1 ]
  [[ $output == *"sha256 mismatch"* ]]
}

@test "no bootstrap flags: a paused run, then the finishing command, completes, and a re-run leaves the other steps as they were" {
  all_releases
  run_install --yes
  [ "$status" -eq 3 ]
  local before
  before=$(cd "$HOME" && find . -type f -not -name '*.bak*' -exec sha256sum {} + | sort)
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 0 ]
  [ "$(grep -c '^bootstrap' "$CALLS")" -eq 1 ]
  grep -Eqx 'bootstrap --prebuilt-dir [^ ]+/claude-utils-v0.1.0-linux-amd64 --host h1' "$CALLS"
  # the plain command the note prints also works after a pause, and changes nothing else
  run_install --yes -- --host h1
  [ "$status" -eq 0 ]
  [ "$(grep -c '^bootstrap' "$CALLS")" -eq 2 ]
  [ "$(grep -c '^rtk init' "$CALLS")" -eq 1 ]
  [ "$before" = "$(cd "$HOME" && find . -type f -not -name '*.bak*' -exec sha256sum {} + | sort)" ]
  [ -z "$(ls "$HOME"/.claude/rules/*.bak* 2>/dev/null)" ]
}

@test "no bootstrap flags: the finishing command names the path the installer was run by, from any directory" {
  memsync_release v0.1.0
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
  cd "$BATS_TEST_TMPDIR/elsewhere"
  run "$TREE/install.sh" --yes --only memsync
  [ "$status" -eq 3 ]
  [[ $output == *"finish with: $TREE/install.sh --yes --only memsync -- <bootstrap flags>"* ]]
  [[ $output != *"finish with: ./install.sh"* ]]
}

@test "no bootstrap flags: the finishing command quotes a path with spaces" {
  memsync_release v0.1.0
  mkdir -p "$BATS_TEST_TMPDIR/my clone"
  cp -a "$TREE/." "$BATS_TEST_TMPDIR/my clone/"
  run "$BATS_TEST_TMPDIR/my clone/install.sh" --yes --only memsync
  [ "$status" -eq 3 ]
  [[ $output == *"finish with: $BATS_TEST_TMPDIR/my\\ clone/install.sh --yes --only memsync -- <bootstrap flags>"* ]]
}

@test "no bootstrap flags: run as 'bash install.sh', the finishing command is runnable as printed" {
  memsync_release v0.1.0
  cd "$TREE"
  run bash install.sh --yes --only memsync
  [ "$status" -eq 3 ]
  [[ $output == *"finish with: ./install.sh --yes --only memsync -- <bootstrap flags>"* ]]
}

# The closing line (issue 36)

@test "closing line: a dry run of every step ends with 'dry run: N steps planned (...), nothing changed, exit 0'" {
  memsync_release v0.1.0
  run_install
  [ "$status" -eq 0 ]
  local re='^dry run: [0-9]+ steps planned \(.*\), nothing changed, exit 0$'
  [[ ${lines[${#lines[@]}-1]} =~ $re ]]
  [ "${lines[${#lines[@]}-1]}" = "dry run: 7 steps planned (3 to install: memsync, plugins, cli; 4 skipped: bitc, gitleaks, herdr, rtk), nothing changed, exit 0" ]
}

@test "closing line: a dry run of one step names it" {
  run_install --only cli
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "dry run: 1 steps planned (1 to install: cli), nothing changed, exit 0" ]
}

@test "closing line: a real run that finishes ends with done and its steps, on stdout" {
  bats_require_minimum_version 1.5.0
  memsync_release v0.1.0
  run --separate-stderr "$TREE/install.sh" --yes --only memsync -- --host h1
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "done: 1 steps run (1 installed: memsync), exit 0" ]
}

# install.sh accepts --only more than once, and runs the steps in the order given.
@test "closing line: two steps run are named in run order" {
  run_install --yes --only plugins --only cli
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "done: 2 steps run (2 installed: plugins, cli), exit 0" ]
}

@test "closing line: a pause for want of bootstrap flags ends with 'paused: the memsync step, exit 3' on stderr" {
  bats_require_minimum_version 1.5.0
  memsync_release v0.1.0
  run --separate-stderr "$TREE/install.sh" --yes --only memsync
  [ "$status" -eq 3 ]
  [[ ${stderr_lines[${#stderr_lines[@]}-2]} == "install.sh: paused at the memsync step"* ]]
  [ "${stderr_lines[${#stderr_lines[@]}-1]}" = "paused: the memsync step, exit 3" ]
}

@test "closing line: bootstrap's own pause ends with 'paused: the memsync step (its bootstrap), exit 3'" {
  memsync_release v0.1.0 3
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 3 ]
  [ "${lines[${#lines[@]}-1]}" = "paused: the memsync step (its bootstrap), exit 3" ]
}

@test "closing line: a failed step ends with 'failed: the <step> step, exit 1' on stderr, after die's message" {
  bats_require_minimum_version 1.5.0
  memsync_release v0.1.0
  printf '%s  claude-utils-v0.1.0-linux-amd64.tar.gz\n' "$(hex64 2)" > "$FIXTURES/SHA256SUMS"
  run --separate-stderr "$TREE/install.sh" --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  [ "${stderr_lines[${#stderr_lines[@]}-1]}" = "failed: the memsync step, exit 1" ]
  [[ ${stderr_lines[${#stderr_lines[@]}-2]} == "install.sh: "* ]]
}

@test "closing line: a step whose own command fails (not a die) ends with failed and exit 1" {
  printf '#!/usr/bin/env bash\necho "claude $*" >> "$CALLS"\nexit 3\n' > "$BATS_TEST_TMPDIR/stubs/claude"
  run_install --yes --only plugins
  [ "$status" -eq 1 ]
  [ "${lines[${#lines[@]}-1]}" = "failed: the plugins step, exit 1" ]
}

@test "closing line: a dry run that fails ends with failed" {
  old_bash 3.2
  run_install --only cli
  [ "$status" -eq 1 ]
  [ "${lines[${#lines[@]}-1]}" = "failed: the cli step, exit 1" ]
}

# work_tmp: a mktemp on PATH whose "mktemp -d" (no other arguments) makes its directory under
# $BATS_TEST_TMPDIR/work and records "mktemp-d DIR" in $CALLS; any other call goes to the real mktemp.
# (macOS's mktemp -d ignores TMPDIR, so TMPDIR cannot watch install.sh's work directory.)
work_tmp() {
  mkdir -p "$BATS_TEST_TMPDIR/work"
  local real; real=$(command -v mktemp)
  printf '#!/bin/sh\nif [ "$#" -eq 1 ] && [ "$1" = -d ]; then\n  d=%q/d.$$\n  mkdir "$d" || exit 1\n  echo "mktemp-d $d" >> "$CALLS"\n  printf '"'"'%%s\\n'"'"' "$d"\n  exit 0\nfi\nexec %q "$@"\n' \
    "$BATS_TEST_TMPDIR/work" "$real" > "$BATS_TEST_TMPDIR/stubs/mktemp"
  chmod +x "$BATS_TEST_TMPDIR/stubs/mktemp"
}

@test "closing line: a failure still removes the work directory" {
  memsync_release v0.1.0
  printf '%s  claude-utils-v0.1.0-linux-amd64.tar.gz\n' "$(hex64 2)" > "$FIXTURES/SHA256SUMS"
  work_tmp
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 1 ]
  [ "${lines[${#lines[@]}-1]}" = "failed: the memsync step, exit 1" ]
  grep -q '^mktemp-d ' "$CALLS"
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/work")" ]
}

@test "closing line: the work directory is removed after a run that finishes, a dry run and a pause" {
  local dir
  memsync_release v0.1.0
  work_tmp

  : > "$CALLS"
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 0 ]
  grep -q '^mktemp-d ' "$CALLS"
  dir=$(sed -n 's/^mktemp-d //p' "$CALLS" | head -n 1)
  grep -q "^bootstrap --prebuilt-dir $dir/" "$CALLS"
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/work")" ]

  : > "$CALLS"
  run_install
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/work")" ]

  : > "$CALLS"
  run_install --yes --only memsync
  [ "$status" -eq 3 ]
  grep -q '^mktemp-d ' "$CALLS"
  grep -q '^curl' "$CALLS"
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/work")" ]
}

# signal_bootstrap SIG: rewrite the packed fixture bootstrap so it sends SIG to its parent
# (install.sh itself, since step_memsync runs it directly), waits, and exits 0; then repack.
signal_bootstrap() {
  local top=claude-utils-v0.1.0-linux-amd64 stage="$BATS_TEST_TMPDIR/stage-memsync"
  printf '#!/bin/sh\nkill -%s "$PPID"\nsleep 1\nexit 0\n' "$1" > "$stage/$top/scripts/bootstrap.sh"
  chmod +x "$stage/$top/scripts/bootstrap.sh"
  tar -czf "$FIXTURES/$top.tar.gz" -C "$stage" "$top"
  republish "$top.tar.gz"
}

@test "closing line: an interrupt (INT) ends with exit 130 and says so" {
  memsync_release v0.1.0
  signal_bootstrap INT
  work_tmp
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 130 ]
  [ "${lines[${#lines[@]}-1]}" = "interrupted: the memsync step (SIGINT), exit 130" ]
  grep -q '^mktemp-d ' "$CALLS"
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/work")" ]
}

@test "closing line: a TERM ends with exit 143 and says so" {
  memsync_release v0.1.0
  signal_bootstrap TERM
  work_tmp
  run_install --yes --only memsync -- --host h1
  [ "$status" -eq 143 ]
  [ "${lines[${#lines[@]}-1]}" = "interrupted: the memsync step (SIGTERM), exit 143" ]
  grep -q '^mktemp-d ' "$CALLS"
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/work")" ]
}

@test "closing line: usage and --help print none" {
  local l
  run_install --bogus
  [ "$status" -eq 64 ]
  for l in "${lines[@]}"; do
    case $l in done:*|"dry run:"*|paused:*|failed:*|interrupted:*) return 1 ;; esac
  done
  run_install --help
  [ "$status" -eq 0 ]
  for l in "${lines[@]}"; do
    case $l in done:*|"dry run:"*|paused:*|failed:*|interrupted:*) return 1 ;; esac
  done
}

# The closing line's outcome groups (issue 67)

# link_cli: put our own link in place, so the cli step finds it already current.
link_cli() {
  mkdir -p "$HOME/.local/bin"
  ln -s "$TREE/bin/crewkit" "$HOME/.local/bin/crewkit"
}

# everything_present: claude reports the marketplace and all three plugins, and the rules
# fragment is in place, so the plugins step finds nothing to do.
everything_present() {
  export CLAUDE_MARKETS_JSON='[{"name": "crewkit", "source": "directory"}]'
  export CLAUDE_PLUGINS_JSON='[{"id": "crew-nodes@crewkit"}, {"id": "agent-practice@crewkit"}, {"id": "memory-notices@crewkit"}]'
  mkdir -p "$HOME/.claude/rules"
  cp "$TREE/plugins/agent-practice/rules/CLAUDE-fragment.md" "$HOME/.claude/rules/agent-practice.md"
}

@test "closing groups: one step installs and one is already current" {
  link_cli
  run_install --yes --only plugins --only cli
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "done: 2 steps run (1 installed: plugins; 1 already current: cli), exit 0" ]
}

@test "closing groups: an unpinned step counts as skipped" {
  run_install --yes --only memsync
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "done: 1 steps run (1 skipped: memsync), exit 0" ]
}

@test "closing groups: every step already current leaves no installed group" {
  link_cli
  everything_present
  run_install --yes --only plugins --only cli
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "done: 2 steps run (2 already current: plugins, cli), exit 0" ]
}

@test "closing groups: plugins without claude on PATH counts as skipped" {
  rm "$BATS_TEST_TMPDIR/stubs/claude"
  PATH="$BATS_TEST_TMPDIR/stubs:/usr/bin:/bin"
  if command -v claude >/dev/null; then skip "claude is installed system-wide"; fi
  run_install --yes --only plugins
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "done: 1 steps run (1 skipped: plugins), exit 0" ]
}

@test "closing groups: plugins with everything already present counts as already current" {
  everything_present
  run_install --yes --only plugins
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "done: 1 steps run (1 already current: plugins), exit 0" ]
}

@test "closing groups: plugins that adds only the missing rules fragment counts as installed" {
  everything_present
  rm "$HOME/.claude/rules/agent-practice.md"
  run_install --yes --only plugins
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "done: 1 steps run (1 installed: plugins), exit 0" ]
}

@test "closing groups: cli with its link already in place counts as already current" {
  link_cli
  run_install --yes --only cli
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "done: 1 steps run (1 already current: cli), exit 0" ]
}

@test "closing groups: a dry run shows to install and already current groups" {
  link_cli
  run_install --only plugins --only cli
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "dry run: 2 steps planned (1 to install: plugins; 1 already current: cli), nothing changed, exit 0" ]
}

@test "closing groups: the group order is fixed and names keep run order within a group" {
  bitc_release v0.2.0
  link_cli
  run_install --yes --only cli --only plugins --only memsync --only bitc
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "done: 4 steps run (2 installed: plugins, bitc; 1 already current: cli; 1 skipped: memsync), exit 0" ]
}

@test "closing groups: a step that reports no outcome dies and the closing line says failed" {
  bats_require_minimum_version 1.5.0
  link_cli
  # Make the tree's install.sh a real copy, then delete the cli step's outcome line on its
  # already-linked path (inside step_cli only: other steps have the same line).
  local src
  src=$(readlink "$TREE/install.sh")
  rm "$TREE/install.sh"
  cp "$src" "$TREE/install.sh"
  cp "$TREE/install.sh" "$BATS_TEST_TMPDIR/install.before"
  sed -e '/^step_cli() {/,/^}/{' -e '/^    outcome=current$/d' -e '}' "$BATS_TEST_TMPDIR/install.before" > "$TREE/install.sh"
  chmod +x "$TREE/install.sh"
  if cmp -s "$BATS_TEST_TMPDIR/install.before" "$TREE/install.sh"; then
    echo "the sed matched no line: install.sh has no '    outcome=current' line in step_cli" >&2
    return 1
  fi
  [ "$(( $(wc -l < "$BATS_TEST_TMPDIR/install.before") - $(wc -l < "$TREE/install.sh") ))" -eq 1 ]
  run --separate-stderr "$TREE/install.sh" --yes --only cli
  [ "$status" -eq 1 ]
  [[ ${stderr_lines[*]} == *"install.sh: the cli step reported no outcome"* ]]
  [ "${stderr_lines[${#stderr_lines[@]}-1]}" = "failed: the cli step, exit 1" ]
}

@test "closing groups: plugins that adds only a missing marketplace counts as installed" {
  everything_present
  export CLAUDE_MARKETS_JSON='[]'
  run_install --yes --only plugins
  [ "$status" -eq 0 ]
  grep -q '^claude plugin marketplace add' "$CALLS"
  [ "${lines[${#lines[@]}-1]}" = "done: 1 steps run (1 installed: plugins), exit 0" ]
}

@test "closing groups: plugins that adds only a missing plugin counts as installed" {
  everything_present
  export CLAUDE_PLUGINS_JSON='[{"id": "crew-nodes@crewkit"}, {"id": "agent-practice@crewkit"}]'
  run_install --yes --only plugins
  [ "$status" -eq 0 ]
  grep -qx 'claude plugin install memory-notices@crewkit' "$CALLS"
  [ "${lines[${#lines[@]}-1]}" = "done: 1 steps run (1 installed: plugins), exit 0" ]
}

# --- No silent downgrade -------------------------------------------------------------

# put_bin PATH BODY: an executable /bin/sh script at PATH.
put_bin() {
  mkdir -p "${1%/*}"
  printf '#!/bin/sh\n%s\n' "$2" > "$1"
  chmod +x "$1"
}

# dg TOOL: publish and pin TOOL's release, and set what the downgrade tests need to know about it.
dg() {
  DG_TOOL=$1 DG_BIN="$HOME/.local/bin/$1" DG_REC='' DG_TAIL=()
  case $1 in
    bitc)
      bitc_release v0.2.0
      DG_CMD='version --json' DG_PIN=0.2.0 DG_NEW=0.3.0 DG_OLD=0.1.9
      DG_REC="$HOME/.local/share/crewkit/bitc.sha256" DG_ASSET=bitc_0.2.0_linux_amd64.tar.gz ;;
    gitleaks)
      gitleaks_release v8.30.1
      DG_BIN="$HOME/.local/share/crewkit/gitleaks/gitleaks"
      DG_CMD=version DG_PIN=8.30.1 DG_NEW=8.31.0 DG_OLD=8.30.0
      DG_REC="$DG_BIN.sha256" DG_ASSET=gitleaks_8.30.1_linux_x64.tar.gz ;;
    memsync)
      memsync_release v0.1.0
      DG_BIN="$HOME/.local/bin/claude-memsync" DG_TAIL=(-- --host h1)
      DG_CMD=version DG_PIN=0.1.0 DG_NEW=0.2.0 DG_OLD=0.0.9
      DG_ASSET=claude-utils-v0.1.0-linux-amd64.tar.gz ;;
    herdr)
      herdr_release v0.9.5
      DG_CMD=--version DG_PIN=0.9.5 DG_NEW=0.9.6 DG_OLD=0.9.4
      DG_ASSET=herdr-v0.9.5-x86_64-unknown-linux-musl.tar.gz ;;
    rtk)
      rtk_release v1.1.0
      DG_CMD=--version DG_PIN=1.1.0 DG_NEW=1.2.0 DG_OLD=1.0.9
      DG_ASSET=rtk-x86_64-unknown-linux-musl.tar.gz ;;
  esac
}

# dg_line VERSION: what an installed DG_TOOL at VERSION prints.
dg_line() {
  case $DG_TOOL in
    bitc) printf '{"commit":"abc","release":true,"version":"%s"}' "$1" ;;
    gitleaks) printf '%s' "$1" ;;
    memsync) printf 'claude-memsync v%s' "$1" ;;
    herdr) printf 'herdr %s' "$1" ;;
    rtk) printf 'rtk %s' "$1" ;;
  esac
}

# dg_has LINE: install a fake DG_TOOL that prints LINE to its version command and to nothing else.
dg_has() {
  rm -f "$DG_BIN"
  put_bin "$DG_BIN" "[ \"\$*\" = '$DG_CMD' ] || exit 9
cat <<'LINE'
$1
LINE"
}

dg_run() { run_install "$@" --only "$DG_TOOL" ${DG_TAIL[@]+"${DG_TAIL[@]}"}; }

# dg_keep: remember the installed binary (and give it a record) to show later that neither moved.
dg_keep() {
  cp -p "$DG_BIN" "$BATS_TEST_TMPDIR/bin.before"
  if [[ -n $DG_REC ]]; then
    mkdir -p "${DG_REC%/*}"
    echo "previous record" > "$DG_REC"
    cp "$DG_REC" "$BATS_TEST_TMPDIR/rec.before"
  fi
}

dg_unchanged() {
  cmp "$DG_BIN" "$BATS_TEST_TMPDIR/bin.before"
  [[ -z $DG_REC ]] || cmp "$DG_REC" "$BATS_TEST_TMPDIR/rec.before"
  none -q '^curl' "$CALLS"
  none -q '^bootstrap' "$CALLS"
}

# dg_installed: the release went in. memsync's install is its bootstrap.
dg_installed() {
  if [[ $DG_TOOL == memsync ]]; then
    grep -q '^bootstrap' "$CALLS"
    return
  fi
  cmp "$BATS_TEST_TMPDIR/stage-$DG_TOOL/$DG_TOOL" "$DG_BIN"
  [[ -z $DG_REC ]] || [ "$(cat "$DG_REC")" = "$(sha_of "$DG_BIN")" ]
}

# why: the installer's own refusal line, so a version in the plan line can't satisfy a check.
why() { grep '^install.sh: ' <<<"$output"; }

says_newer() {
  local w
  w=$(why)
  [[ $w == *"$DG_TOOL"* ]]
  [[ $w == *"$DG_NEW"* ]]
  [[ $w == *"$DG_PIN"* ]]
  [[ $w == *"--allow-downgrade"* ]]
}

says_unreadable() {
  local w
  w=$(why)
  [[ $w == *"can't be read"* ]]
  [[ $w == *"$DG_BIN"* ]]
  [[ $w == *"$DG_PIN"* ]]
  [[ $w == *"--allow-downgrade"* ]]
}

newer_refused() {
  dg "$1"
  dg_has "$(dg_line "$DG_NEW")"
  dg_keep
  dg_run --yes
  [ "$status" -eq 1 ]
  says_newer
  dg_unchanged
}

newer_allowed() {
  dg "$1"
  dg_has "$(dg_line "$DG_NEW")"
  dg_run --yes --allow-downgrade
  [ "$status" -eq 0 ]
  [ "$(grep -cF "$DG_NEW" <<<"$output")" -eq 1 ]
  dg_installed
}

unreadable_refused_then_allowed() {
  dg "$1"
  dg_has "no version here"
  dg_keep
  dg_run --yes
  [ "$status" -eq 1 ]
  says_unreadable
  dg_unchanged
  dg_run --yes --allow-downgrade
  [ "$status" -eq 0 ]
  dg_installed
}

dry_run_refuses() {
  dg "$1"
  dg_has "$(dg_line "$DG_NEW")"
  dg_keep
  dg_run
  [ "$status" -eq 1 ]
  says_newer
  [[ $output == *"$DG_ASSET"*"install.sh: "* ]]
  dg_unchanged
  dg_has "no version here"
  dg_run
  [ "$status" -eq 1 ]
  says_unreadable
  none -q '^curl' "$CALLS"
}

# rec_of: the record of what install.sh put at DG_BIN.
rec_of() {
  case $DG_TOOL in
    gitleaks) printf '%s' "$DG_BIN.sha256" ;;
    *) printf '%s' "$HOME/.local/share/crewkit/$DG_TOOL.sha256" ;;
  esac
}

# put_in TOOL: publish TOOL's release, install it with --yes, and forget the calls that took.
put_in() {
  dg "$1"
  dg_run --yes
  [ "$status" -eq 0 ] || { echo "$1 first install: $output"; return 1; }
  : > "$CALLS"
}

last_line() { printf '%s' "${lines[${#lines[@]}-1]}"; }

# stays_current: a --yes run and a dry run both download nothing, say so, and group the step as
# already current.
stays_current() {
  : > "$CALLS"
  dg_run --yes
  [ "$status" -eq 0 ] || { echo "$DG_TOOL: $output"; return 1; }
  [[ $output == *"installed already"* ]] || { echo "$DG_TOOL: $output"; return 1; }
  [ "$(last_line)" = "done: 1 steps run (1 already current: $DG_TOOL), exit 0" ]
  none -q '^curl' "$CALLS"
  dg_run
  [ "$status" -eq 0 ] || { echo "$DG_TOOL dry: $output"; return 1; }
  [[ $output == *"installed already"* ]] || { echo "$DG_TOOL dry: $output"; return 1; }
  [ "$(last_line)" = "dry run: 1 steps planned (1 already current: $DG_TOOL), nothing changed, exit 0" ]
  none -q '^curl' "$CALLS"
}

# goes_in_again: a dry run plans the install, and --yes downloads and installs the release.
goes_in_again() {
  : > "$CALLS"
  dg_run
  [ "$status" -eq 0 ] || { echo "$DG_TOOL dry: $output"; return 1; }
  [ "$(last_line)" = "dry run: 1 steps planned (1 to install: $DG_TOOL), nothing changed, exit 0" ] \
    || { echo "$DG_TOOL dry: $output"; return 1; }
  dg_run --yes
  [ "$status" -eq 0 ] || { echo "$DG_TOOL: $output"; return 1; }
  [ "$(last_line)" = "done: 1 steps run (1 installed: $DG_TOOL), exit 0" ] || { echo "$DG_TOOL: $output"; return 1; }
  grep -q "^curl .*/$DG_ASSET\$" "$CALLS"
  dg_installed
}

@test "already current: bitc, the pinned release installed already is not downloaded again" {
  put_in bitc
  stays_current
}

@test "already current: gitleaks, the pinned release installed already is not downloaded again" {
  put_in gitleaks
  stays_current
}

@test "already current: herdr, the pinned release installed already is not downloaded again" {
  put_in herdr
  stays_current
}

@test "already current: rtk, the pinned release installed already is not downloaded again" {
  put_in rtk
  stays_current
}

@test "already current: a binary replaced by another that reports the pinned version is installed again" {
  local t
  for t in bitc gitleaks herdr rtk; do
    put_in "$t"
    dg_has "$(dg_line "$DG_PIN")"
    goes_in_again
  done
}

@test "already current: without a record, or with another one, the release is installed again" {
  local t r
  for t in bitc gitleaks herdr rtk; do
    put_in "$t"
    r=$(rec_of)
    mv "$r" "$BATS_TEST_TMPDIR/rec.$t.gone"
    goes_in_again
    echo stale > "$r"
    goes_in_again
    echo extra >> "$r"
    goes_in_again
    stays_current
  done
}

@test "already current: a record or a binary that is a link is not current" {
  local t r
  for t in bitc gitleaks herdr rtk; do
    put_in "$t"
    r=$(rec_of)
    mv "$r" "$BATS_TEST_TMPDIR/rec.$t"
    ln -s "$BATS_TEST_TMPDIR/rec.$t" "$r"
    goes_in_again
    [ ! -L "$r" ]
    mv "$DG_BIN" "$BATS_TEST_TMPDIR/bin.$t"
    ln -s "$BATS_TEST_TMPDIR/bin.$t" "$DG_BIN"
    goes_in_again
    [ ! -L "$DG_BIN" ]
  done
}

@test "already current: a corrupt or non-executable binary is refused, not current" {
  local t
  for t in bitc gitleaks herdr rtk; do
    put_in "$t"
    chmod 0644 "$DG_BIN"
    dg_run --yes
    [ "$status" -eq 1 ] || { echo "$t not executable: $output"; return 1; }
    says_unreadable
    printf 'garbage' > "$DG_BIN"
    chmod 0755 "$DG_BIN"
    dg_run
    [ "$status" -eq 1 ] || { echo "$t corrupt: $output"; return 1; }
    says_unreadable
    none -q '^curl' "$CALLS"
  done
}

@test "already current: an older installed release, record and all, is replaced by the pinned one" {
  bitc_release v0.1.9
  run_install --yes --only bitc
  [ "$status" -eq 0 ]
  dg bitc
  goes_in_again
  gitleaks_release v8.30.0
  run_install --yes --only gitleaks
  [ "$status" -eq 0 ]
  dg gitleaks
  goes_in_again
  herdr_release v0.9.4
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  dg herdr
  goes_in_again
  rtk_release v1.0.9
  run_install --yes --only rtk
  [ "$status" -eq 0 ]
  dg rtk
  goes_in_again
}

# Two builds can report one version: the fork's herdr prints only its base version.
@test "already current: a newly pinned build of the same version is installed (herdr, rtk)" {
  put_in herdr
  touch -t 200101010000 "$BATS_TEST_TMPDIR/stage-herdr/herdr"
  tar -czf "$FIXTURES/$DG_ASSET" -C "$BATS_TEST_TMPDIR/stage-herdr" herdr
  herdr_repin v0.9.5 linux amd64
  goes_in_again
  stays_current
  put_in rtk
  touch -t 200101010000 "$BATS_TEST_TMPDIR/stage-rtk/rtk"
  tar -czf "$FIXTURES/$DG_ASSET" -C "$BATS_TEST_TMPDIR/stage-rtk" rtk
  sed -i.bak "s/^RTK_SHA256_linux_amd64=.*/RTK_SHA256_linux_amd64=$(sha_of "$FIXTURES/$DG_ASSET")/" "$TREE/pins/rtk.env"
  sums rtk
  goes_in_again
  stays_current
}

mode_of() { ls -ld "$1" | cut -c1-10; }

# new_build TOOL: pin another archive (bitc or gitleaks) under the same version; its binary prints
# what the last one printed.
new_build() {
  touch -t 200101010000 "$BATS_TEST_TMPDIR/stage-$1/$1"
  tar -czf "$FIXTURES/$DG_ASSET" -C "$BATS_TEST_TMPDIR/stage-$1" "$1"
  sed -i.bak "s/_SHA256_linux_amd64=.*/_SHA256_linux_amd64=$(sha_of "$FIXTURES/$DG_ASSET")/" "$TREE/pins/$1.env"
  case $1 in
    bitc) sums bitc ;;
    gitleaks) sums "gitleaks-$DG_PIN" ;;
  esac
}

# pin_rec_of: where bitc's and gitleaks's record of the pinned archive's sha256 is.
pin_rec_of() {
  case $DG_TOOL in
    gitleaks) printf '%s' "$DG_BIN.pin.sha256" ;;
    *) printf '%s' "$HOME/.local/share/crewkit/$DG_TOOL.pin.sha256" ;;
  esac
}

@test "already current: a changed pinned archive under the same version is installed (bitc, gitleaks)" {
  local t
  for t in bitc gitleaks; do
    put_in "$t"
    new_build "$t"
    goes_in_again
    stays_current
  done
}

# An installer that keeps no pin record can put in another build and leave the pin record behind:
# the pin record must name the binary it was written for.
@test "already current: a binary swapped together with its one-hash record is installed again (bitc, gitleaks)" {
  local t
  for t in bitc gitleaks; do
    put_in "$t"
    echo '# another build' >> "$DG_BIN"
    sha_of "$DG_BIN" > "$(rec_of)"
    goes_in_again
    stays_current
  done
}

@test "already current: without the pin's record, or with a wrong or linked one, the release is installed again" {
  local t p
  for t in bitc gitleaks; do
    put_in "$t"
    p=$(pin_rec_of)
    mv "$p" "$BATS_TEST_TMPDIR/pin.$t.gone"
    goes_in_again
    hex64 1 > "$p"
    goes_in_again
    mv "$p" "$BATS_TEST_TMPDIR/pin.$t"
    ln -s "$BATS_TEST_TMPDIR/pin.$t" "$p"
    goes_in_again
    [ ! -L "$p" ]
    stays_current
  done
}

# An install that stops after the binary is replaced leaves no pin record behind. One left there
# would name the old binary and could not vouch for the new one: this is a second safeguard.
@test "already current: an install that stops half way leaves no pin record (bitc, gitleaks)" {
  local t p real
  real=$(command -v mv)
  for t in bitc gitleaks; do
    put_in "$t"
    p=$(pin_rec_of)
    new_build "$t"
    # shellcheck disable=SC2016  # ${!#} expands in the stub
    printf '#!/usr/bin/env bash\ncase ${!#} in *.pin.sha256) exit 1 ;; esac\nexec %s "$@"\n' "$real" > "$BATS_TEST_TMPDIR/stubs/mv"
    chmod +x "$BATS_TEST_TMPDIR/stubs/mv"
    dg_run --yes
    "$real" "$BATS_TEST_TMPDIR/stubs/mv" "$BATS_TEST_TMPDIR/mv.$t"
    [ "$status" -eq 1 ] || { echo "$t: $output"; return 1; }
    [ ! -e "$p" ]
  done
}

@test "already current: a --yes run still puts the file modes right, and a dry run leaves them" {
  local t
  for t in bitc gitleaks herdr rtk; do
    put_in "$t"
    chmod 0775 "$DG_BIN"
    [[ $t != bitc ]] || chmod 0664 "$(rec_of)" "$(pin_rec_of)"
    dg_run
    [ "$(mode_of "$DG_BIN")" = "-rwxrwxr-x" ]
    stays_current
    [ "$(mode_of "$DG_BIN")" = "-rwxr-xr-x" ] || { echo "$t: $(mode_of "$DG_BIN")"; return 1; }
    if [[ $t == bitc ]]; then
      [ "$(mode_of "$(rec_of)")" = "-rw-r--r--" ]
      [ "$(mode_of "$(pin_rec_of)")" = "-rw-r--r--" ]
    fi
  done
}

@test "already current: rtk with its hook set-up gone runs rtk init again, without a download" {
  put_in rtk
  mv "$HOME/.claude/settings.json" "$BATS_TEST_TMPDIR/settings.gone"
  dg_run
  [ "$status" -eq 0 ]
  [ "$(last_line)" = "dry run: 1 steps planned (1 to install: rtk), nothing changed, exit 0" ]
  dg_run --yes
  [ "$status" -eq 0 ]
  grep -qx 'rtk init -g --auto-patch' "$CALLS"
  [ "$(last_line)" = "done: 1 steps run (1 installed: rtk), exit 0" ]
  none -q '^curl' "$CALLS"
  stays_current
}

@test "already current: herdr still runs the integration of each agent CLI, one added since included" {
  put_in herdr
  agent_cli codex
  dg_run --yes
  [ "$status" -eq 0 ]
  grep -qx 'herdr integration install claude' "$CALLS"
  grep -qx 'herdr integration install codex' "$CALLS"
  none -q '^curl' "$CALLS"
  [ "$(last_line)" = "done: 1 steps run (1 already current: herdr), exit 0" ]
}

@test "already current: a binary that gives no version is not current, whatever its record says" {
  local t
  for t in bitc gitleaks herdr rtk; do
    put_in "$t"
    chmod 0644 "$DG_BIN"
    dg_run --yes --allow-downgrade
    [ "$status" -eq 0 ] || { echo "$t: $output"; return 1; }
    [ "$(last_line)" = "done: 1 steps run (1 installed: $t), exit 0" ] || { echo "$t: $output"; return 1; }
    grep -q "^curl .*/$DG_ASSET\$" "$CALLS"
    dg_installed
  done
}

# The record names the build that is there, so its build number is not in doubt.
@test "already current: herdr gives no build-number line for the build its record names" {
  fork_pin
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  run_install --only herdr
  [ "$status" -eq 0 ]
  [[ $output == *"installed already"* ]]
  [ "$(build_notes)" -eq 0 ]
}

@test "already current: memsync is not skipped, so a re-run downloads and bootstraps again" {
  put_in memsync
  dg_run --yes
  [ "$status" -eq 0 ]
  grep -q '^curl' "$CALLS"
  grep -q '^bootstrap' "$CALLS"
  [ "$(last_line)" = "done: 1 steps run (1 installed: memsync), exit 0" ]
}

@test "downgrade, bitc: a newer installed one is refused even with --yes; nothing downloaded or changed" {
  newer_refused bitc
}

@test "downgrade, gitleaks: a newer installed one is refused even with --yes; nothing downloaded or changed" {
  newer_refused gitleaks
}

@test "downgrade, memsync: a newer installed one is refused before its bootstrap; nothing downloaded" {
  newer_refused memsync
}

@test "downgrade, herdr: a newer installed one is refused even with --yes; nothing downloaded or changed" {
  newer_refused herdr
}

@test "downgrade, rtk: a newer installed one is refused even with --yes; nothing downloaded or changed" {
  newer_refused rtk
}

@test "downgrade, bitc: --allow-downgrade replaces a newer one and says so in one line" {
  newer_allowed bitc
}

@test "downgrade, gitleaks: --allow-downgrade replaces a newer one and says so in one line" {
  newer_allowed gitleaks
}

@test "downgrade, memsync: --allow-downgrade runs the bootstrap over a newer one and says so in one line" {
  newer_allowed memsync
}

@test "downgrade, herdr: --allow-downgrade replaces a newer one and says so in one line" {
  newer_allowed herdr
}

@test "downgrade, rtk: --allow-downgrade replaces a newer one and says so in one line" {
  newer_allowed rtk
}

@test "downgrade, bitc: an unreadable version is refused; --allow-downgrade replaces it" {
  unreadable_refused_then_allowed bitc
}

@test "downgrade, gitleaks: an unreadable version is refused; --allow-downgrade replaces it" {
  unreadable_refused_then_allowed gitleaks
}

@test "downgrade, memsync: an unreadable version is refused; --allow-downgrade replaces it" {
  unreadable_refused_then_allowed memsync
}

@test "downgrade, herdr: an unreadable version is refused; --allow-downgrade replaces it" {
  unreadable_refused_then_allowed herdr
}

@test "downgrade, rtk: an unreadable version is refused; --allow-downgrade replaces it" {
  unreadable_refused_then_allowed rtk
}

@test "downgrade, bitc: the dry run prints the plan line and the refusal, and exits 1" {
  dry_run_refuses bitc
}

@test "downgrade, gitleaks: the dry run prints the plan line and the refusal, and exits 1" {
  dry_run_refuses gitleaks
}

@test "downgrade, memsync: the dry run prints the plan line and the refusal, and exits 1" {
  dry_run_refuses memsync
}

@test "downgrade, herdr: the dry run prints the plan line and the refusal, and exits 1" {
  dry_run_refuses herdr
}

@test "downgrade, rtk: the dry run prints the plan line and the refusal, and exits 1" {
  dry_run_refuses rtk
}

@test "downgrade: an older installed tool is replaced, for each of the five" {
  local t
  for t in bitc gitleaks memsync herdr rtk; do
    dg "$t"
    dg_has "$(dg_line "$DG_OLD")"
    dg_run --yes
    [ "$status" -eq 0 ] || { echo "$t: $output"; return 1; }
    dg_installed
  done
}

@test "downgrade: an equal bitc or gitleaks with a stale record is installed again and the record put right" {
  local t
  for t in bitc gitleaks; do
    dg "$t"
    dg_has "$(dg_line "$DG_PIN")"
    mkdir -p "${DG_REC%/*}"
    echo stale > "$DG_REC"
    dg_run --yes
    [ "$status" -eq 0 ] || { echo "$t: $output"; return 1; }
    dg_installed
  done
}

@test "downgrade: --allow-downgrade does not imply --yes" {
  dg rtk
  dg_has "$(dg_line "$DG_NEW")"
  dg_keep
  dg_run --allow-downgrade
  [ "$status" -eq 0 ]
  [[ $output == *"Dry run"* ]]
  dg_unchanged
}

@test "downgrade: --help covers --allow-downgrade" {
  run_install --help
  [ "$status" -eq 0 ]
  [[ $output == *"--allow-downgrade"* ]]
}

@test "downgrade: the binary at the path the step replaces is asked, not the one on PATH" {
  dg rtk
  put_bin "$BATS_TEST_TMPDIR/stubs/rtk" "echo 'rtk $DG_NEW'"
  dg_has "$(dg_line "$DG_OLD")"
  dg_run
  [ "$status" -eq 0 ]
  put_bin "$BATS_TEST_TMPDIR/stubs/rtk" "echo 'rtk $DG_OLD'"
  dg_has "$(dg_line "$DG_NEW")"
  dg_run
  [ "$status" -eq 1 ]
  says_newer
}

@test "downgrade: a bitc with release false is unreadable, whatever its version" {
  dg bitc
  dg_has '{"commit":"abc","release":false,"version":"0.1.0"}'
  dg_keep
  dg_run --yes
  [ "$status" -eq 1 ]
  says_unreadable
  dg_unchanged
}

@test "downgrade: a dangling link or a non-executable file is unreadable, for each of the five" {
  local t
  for t in bitc gitleaks memsync herdr rtk; do
    dg "$t"
    mkdir -p "${DG_BIN%/*}"
    ln -s "$BATS_TEST_TMPDIR/nowhere" "$DG_BIN"
    dg_run
    [ "$status" -eq 1 ] || { echo "$t dangling: $output"; return 1; }
    says_unreadable
    dg_has "$(dg_line "$DG_OLD")"
    chmod 0644 "$DG_BIN"
    dg_run
    [ "$status" -eq 1 ] || { echo "$t not executable: $output"; return 1; }
    says_unreadable
  done
}

@test "downgrade: a failing version command or odd output is unreadable" {
  dg rtk
  local body
  for body in "echo 'rtk 1.0.0'; exit 1" "exit 0" "echo 'rtk 1.0'" "echo 'rtk v1.0.0'" \
    "echo 'rtk 1.0.0 extra'" "echo 'rtk 1.0.0+meta'" "echo 'other 1.0.0'" "echo; echo 'rtk 1.0.0'"; do
    put_bin "$DG_BIN" "$body"
    dg_run
    [ "$status" -eq 1 ] || { echo "accepted: $body"; return 1; }
    says_unreadable
  done
}

@test "downgrade: a non-ASCII version is unreadable whatever the locale" {
  locale -a 2>/dev/null | grep -qix 'en_US.utf-\{0,1\}8' || skip "needs the en_US.UTF-8 locale"
  dg rtk
  dg_has 'rtk 1.0.0-é'
  LC_ALL=en_US.UTF-8 dg_run
  [ "$status" -eq 1 ]
  says_unreadable
}

@test "downgrade: only the first line counts, and gitleaks may print a leading v" {
  dg rtk
  dg_has "rtk $DG_NEW
more text"
  dg_run
  [ "$status" -eq 1 ]
  says_newer
  dg gitleaks
  dg_has "v$DG_NEW"
  dg_run
  [ "$status" -eq 1 ]
  says_newer
}

# The order, through install.sh itself: each row is "installed pin newer|not".
@test "downgrade: versions are ordered by semver precedence, without overflow" {
  local have pinned want got bad=''
  while read -r have pinned want; do
    pin rtk RTK "v$pinned" "$(hex64 a)" https://example.test/OWNER/rtk/releases/download
    put_bin "$HOME/.local/bin/rtk" "echo 'rtk $have'"
    run_install --only rtk </dev/null   # not the table this loop is reading
    got=other
    if [ "$status" -eq 0 ]; then got=not; fi
    if [ "$status" -eq 1 ] && [[ $output == *"--allow-downgrade"* && $output != *"can't be read"* ]]; then got=newer; fi
    [[ $got == "$want" ]] || bad="$bad [$have over pin $pinned: want $want, got $got]"
  done <<'TABLE'
0.1.10 0.1.9 newer
0.1.9 0.1.10 not
0.10.0 0.9.0 newer
10.0.0 9.9.9 newer
9.9.9 10.0.0 not
0.010.0 0.9.0 newer
0.09.0 0.9.0 not
0.3.0 0.3.0 not
0.3.0 0.3.0-ev.1 newer
0.3.0-ev.1 0.3.0 not
0.3.0-ev.1 0.3.0-ev.1 not
0.3.0-ev.10 0.3.0-ev.2 newer
0.3.0-ev.2 0.3.0-ev.10 not
0.3.0-ev.1.1 0.3.0-ev.1 newer
0.3.0-ev.1 0.3.0-ev.1.1 not
1.0.0-alpha 1.0.0-1 newer
1.0.0-1 1.0.0-alpha not
1.0.0-beta 1.0.0-alpha newer
1.0.0-alpha 1.0.0-beta not
1.0.18446744073709551616 1.0.9 newer
1.0.9 1.0.18446744073709551616 not
1.0.18446744073709551617 1.0.18446744073709551616 newer
1.0.0-18446744073709551616 1.0.0-9 newer
TABLE
  [[ -z $bad ]] || { echo "$bad"; return 1; }
}

# hang_case BODY: an rtk whose version command is BODY is unreadable, the run ends well before the
# fixture would, and the process the installer started is gone.
hang_case() {
  dg rtk
  put_bin "$DG_BIN" "echo \$\$ > '$BATS_TEST_TMPDIR/hang.pid'
$1"
  dg_keep
  local start=$SECONDS
  dg_run --yes
  ((SECONDS - start < 15))
  [ "$status" -eq 1 ]
  says_unreadable
  dg_unchanged
  if kill -0 "$(cat "$BATS_TEST_TMPDIR/hang.pid")" 2>/dev/null; then
    echo "the hung version command is still running"
    return 1
  fi
}

@test "downgrade: a version command that hangs is unreadable and is killed" {
  hang_case 'exec sleep 30 3>&-'
}

@test "downgrade: a hanging version command that ignores TERM is killed too" {
  hang_case "trap '' TERM
exec sleep 30 3>&-"
}

@test "downgrade: a child left behind by the version command does not hold the installer open" {
  dg rtk
  put_bin "$DG_BIN" "sleep 20 3>&- &
echo 'rtk $DG_NEW'"
  local start=$SECONDS
  dg_run
  ((SECONDS - start < 15))
  [ "$status" -eq 1 ]
  says_newer
}

@test "downgrade: the version command's stdin is /dev/null" {
  dg rtk
  put_bin "$DG_BIN" "if read -r _; then exit 1; fi
echo 'rtk $DG_NEW'"
  dg_run <<<"typed by the user"
  [ "$status" -eq 1 ]
  says_newer
}

@test "downgrade: a dry run with nothing installed makes no work dir" {
  local t
  for t in bitc gitleaks memsync herdr rtk; do dg "$t"; done
  put_bin "$BATS_TEST_TMPDIR/stubs/mktemp" "echo mktemp >> \"\$CALLS\"
exec $(command -v mktemp) \"\$@\""
  run_install -- --host h1
  [ "$status" -eq 0 ]
  none -q '^mktemp' "$CALLS"
}

@test "downgrade: memsync without bootstrap flags replaces nothing, so a newer one still pauses (exit 3)" {
  dg memsync
  dg_has "$(dg_line "$DG_NEW")"
  run_install --yes --only memsync
  [ "$status" -eq 3 ]
  [[ $output == *"paused at the memsync step"* ]]
  run_install --only memsync
  [ "$status" -eq 0 ]
}

# The fork prints only its base version, so two builds of one base look equal.
fork_pin() { herdr_release v0.9.5-ev.2 linux amd64 "herdr 0.9.5" 0.9.5; }

build_notes() { grep -c 'build number cannot be compared' <<<"$output" || true; }

@test "downgrade, herdr: an equal base version with a different file installs, saying the build can't be compared" {
  fork_pin
  put_bin "$HOME/.local/bin/herdr" "echo 'herdr 0.9.5'"
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  [ "$(build_notes)" -eq 1 ]
  cmp "$BATS_TEST_TMPDIR/stage-herdr/herdr" "$HOME/.local/bin/herdr"
}

@test "downgrade, herdr: an identical file gets no build-number line" {
  fork_pin
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  # Without the record the step installs again, and compares the download with the file there.
  mv "$HOME/.local/share/crewkit/herdr.sha256" "$BATS_TEST_TMPDIR/herdr.record.gone"
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  [[ $output == *"installed herdr"* ]]
  [ "$(build_notes)" -eq 0 ]
}

@test "downgrade, herdr: a dry run can't compare files, so an equal base version gets the line" {
  fork_pin
  put_bin "$HOME/.local/bin/herdr" "echo 'herdr 0.9.5'"
  run_install --only herdr
  [ "$status" -eq 0 ]
  [ "$(build_notes)" -eq 1 ]
  cp "$BATS_TEST_TMPDIR/stage-herdr/herdr" "$HOME/.local/bin/herdr"
  run_install --only herdr
  [ "$status" -eq 0 ]
  [ "$(build_notes)" -eq 1 ]
}

@test "downgrade, herdr: no build-number line for an older base, or without HERDR_VERSION" {
  fork_pin
  put_bin "$HOME/.local/bin/herdr" "echo 'herdr 0.9.4'"
  run_install --only herdr
  [ "$status" -eq 0 ]
  [ "$(build_notes)" -eq 0 ]
  herdr_release v0.9.5
  put_bin "$HOME/.local/bin/herdr" "echo 'herdr 0.9.5'"
  run_install --yes --only herdr
  [ "$status" -eq 0 ]
  [ "$(build_notes)" -eq 0 ]
}

@test "downgrade, herdr: with HERDR_VERSION set, a newer base version is refused against it" {
  fork_pin
  put_bin "$HOME/.local/bin/herdr" "echo 'herdr 0.9.6'"
  run_install --yes --only herdr
  [ "$status" -eq 1 ]
  [[ $(why) == *"0.9.6"*"--allow-downgrade"* || $(why) == *"--allow-downgrade"*"0.9.6"* ]]
  none -q '^curl' "$CALLS"
}

# Each row: installed, tag, HERDR_VERSION (- for none), refused|replaced|noted, and for a refusal the
# version the installed one was really compared with. A dry run first, then --yes.
@test "downgrade, herdr: a pre-release is compared with the tag, a bare version with the base" {
  local have tag hv want ref bad='' notes why_line bin="$HOME/.local/bin/herdr"
  while read -r have tag hv want ref; do
    [[ $hv != - ]] || hv=''
    herdr_release "$tag" linux amd64 "" "$hv"
    put_bin "$bin" "echo 'herdr $have'"
    cp "$bin" "$BATS_TEST_TMPDIR/bin.before"
    : > "$CALLS"
    notes=0
    [[ $want != noted ]] || notes=1
    local mode
    for mode in '' --yes; do
      # shellcheck disable=SC2086  # no argument for the dry run
      run_install $mode --only herdr </dev/null   # not the table this loop is reading
      why_line=$(why || true)
      if [[ $want == refused ]]; then
        [[ $status -eq 1 && $why_line == *"herdr is $have, newer than the pinned $ref ("* ]] \
          && cmp -s "$bin" "$BATS_TEST_TMPDIR/bin.before" && ! grep -q '^curl' "$CALLS" \
          || bad="$bad [$have, tag $tag, HERDR_VERSION '$hv' ${mode:-dry}: want refused against $ref, got $status $why_line]"
      else
        [[ $status -eq 0 && $(build_notes) -eq $notes ]] \
          || bad="$bad [$have, tag $tag, HERDR_VERSION '$hv' ${mode:-dry}: want $want, got $status, $(build_notes) note(s) $why_line]"
      fi
    done
    [[ $want == refused ]] || cmp -s "$BATS_TEST_TMPDIR/stage-herdr/herdr" "$bin" \
      || bad="$bad [$have, tag $tag, HERDR_VERSION '$hv': not replaced]"
  done <<'TABLE'
0.9.5-ev.4 v0.9.5-ev.3 0.9.5 refused 0.9.5-ev.3
0.9.5-ev.4 v0.9.5-ev.3 - refused 0.9.5-ev.3
0.9.5-ev.2 v0.9.5-ev.3 0.9.5 replaced
0.9.5-ev.2 v0.9.5-ev.3 - replaced
0.9.5-ev.3 v0.9.5-ev.3 0.9.5 replaced
0.9.5-ev.3 v0.9.5-ev.3 - replaced
0.9.5 v0.9.5-ev.3 0.9.5 noted
0.9.5 v0.9.5-ev.3 - noted
0.9.4 v0.9.5-ev.3 0.9.5 replaced
0.9.4 v0.9.5-ev.3 - replaced
0.9.6 v0.9.5-ev.3 0.9.5 refused 0.9.5
0.9.6 v0.9.5-ev.3 - refused 0.9.5
0.9.6 v0.9.5-ev.3 0.9.6 noted
0.9.5 v0.9.5 - replaced
0.9.5 v0.9.5 0.9.5 replaced
0.9.5 v0.9.6 0.9.5 replaced
0.9.5-ev.1 v0.9.5 - replaced
0.9.6-ev.1 v0.9.5 - refused 0.9.5
TABLE
  [[ -z $bad ]] || { echo "$bad"; return 1; }
}

@test "downgrade: a directory, or a link to one, is refused for each of the five, with --allow-downgrade too" {
  local t flags kind w
  for t in bitc gitleaks memsync herdr rtk; do
    for kind in directory link; do
      dg "$t"
      mkdir -p "${DG_BIN%/*}"
      rm -rf "$DG_BIN"
      if [[ $kind == directory ]]; then
        mkdir "$DG_BIN"
      else
        mkdir -p "$BATS_TEST_TMPDIR/dir-$t"
        ln -s "$BATS_TEST_TMPDIR/dir-$t" "$DG_BIN"
      fi
      for flags in '' --yes --allow-downgrade '--yes --allow-downgrade'; do
        : > "$CALLS"
        # shellcheck disable=SC2086  # the flags are words
        dg_run $flags
        [ "$status" -eq 1 ] || { echo "$t $kind $flags: $output"; return 1; }
        w=$(why)
        [[ $w == *"$DG_BIN is a directory"*"move it away"* ]] || { echo "$t $kind $flags: $w"; return 1; }
        [[ $w != *"--allow-downgrade"* ]]
        none -q '^curl' "$CALLS"
        none -q '^bootstrap' "$CALLS"
        [ -z "$(ls -A "$DG_BIN/")" ]
      done
    done
  done
}

# gone PID: PID ends within about 2 s.
gone() {
  local n=0
  while kill -0 "$1" 2>/dev/null; do
    ((n < 20)) || return 1
    sleep 0.1
    n=$((n + 1))
  done
}

@test "downgrade: a TERM to the installer while it asks a version kills that command too" {
  dg rtk
  put_bin "$DG_BIN" "echo \$\$ > '$BATS_TEST_TMPDIR/cmd.pid'
exec sleep 20 3>&-"
  "$TREE/install.sh" --only rtk >"$BATS_TEST_TMPDIR/out" 2>&1 3>&- &
  local installer=$! n=0 cmd rc=0
  while [[ ! -s $BATS_TEST_TMPDIR/cmd.pid ]] && ((n < 100)); do
    sleep 0.1
    n=$((n + 1))
  done
  [ -s "$BATS_TEST_TMPDIR/cmd.pid" ]
  cmd=$(cat "$BATS_TEST_TMPDIR/cmd.pid")
  kill -TERM "$installer"
  wait "$installer" || rc=$?
  [ "$rc" -ne 0 ]
  gone "$cmd" || { echo "the version command outlived the installer"; return 1; }
}

# The signal is sent by the installer's own bash, from a DEBUG trap that BASH_ENV sets, when the
# version command has started and the next line, which reads its pid, has not run: no timing.
@test "downgrade: a TERM between the start of a version command and the line that reads its pid kills it too" {
  dg rtk
  put_bin "$DG_BIN" "exec sleep 20 3>&-"
  cat > "$BATS_TEST_TMPDIR/gap.env" <<'ENV'
set -T
trap 'if [[ $BASH_COMMAND == "pid=\$!" && ! -e $GAP_PID ]]; then echo "$!" > "$GAP_PID"; kill -TERM "$$"; fi' DEBUG
ENV
  BASH_ENV="$BATS_TEST_TMPDIR/gap.env" GAP_PID="$BATS_TEST_TMPDIR/gap.pid" \
    run "$TREE/install.sh" --only rtk 3>&-
  [ -s "$BATS_TEST_TMPDIR/gap.pid" ] || { echo "the signal was never sent: no line pid=\$!"; return 1; }
  gone "$(cat "$BATS_TEST_TMPDIR/gap.pid")" || { echo "the version command outlived the installer"; return 1; }
  [ "$status" -eq 143 ]
  [ "${lines[${#lines[@]}-1]}" = "interrupted: the rtk step (SIGTERM), exit 143" ]
}

# no_fraction_sleep: a sleep on PATH that takes whole seconds only.
no_fraction_sleep() {
  put_bin "$BATS_TEST_TMPDIR/stubs/sleep" "case \$1 in *.*) echo 'sleep: whole seconds only' >&2; exit 1 ;; esac
exec '$(command -v sleep)' \"\$@\""
}

@test "downgrade: where sleep takes no fractions, a tool that needs a while is still read" {
  dg rtk
  no_fraction_sleep
  put_bin "$DG_BIN" "sleep 2
echo 'rtk $DG_OLD'"
  dg_run
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "downgrade: where sleep takes no fractions, a hanging version command is still limited and killed" {
  no_fraction_sleep
  hang_case 'exec sleep 30 3>&-'
}

@test "downgrade: with no working sleep at all, a hanging version command is killed at once" {
  local real
  real=$(command -v sleep)
  put_bin "$BATS_TEST_TMPDIR/stubs/sleep" "exit 1"
  hang_case "exec '$real' 30 3>&-"
}

# The closing line and the downgrade guard together.

@test "closing line: a refused downgrade ends with failed and exit 1, in a dry run too" {
  bats_require_minimum_version 1.5.0
  dg rtk
  dg_has "$(dg_line "$DG_NEW")"
  local mode
  for mode in '' --yes; do
    # shellcheck disable=SC2086  # no argument for the dry run
    run --separate-stderr "$TREE/install.sh" $mode --only rtk
    [ "$status" -eq 1 ]
    [[ ${stderr_lines[${#stderr_lines[@]}-2]} == "install.sh: the installed rtk is $DG_NEW"* ]]
    [ "${stderr_lines[${#stderr_lines[@]}-1]}" = "failed: the rtk step, exit 1" ]
  done
}

@test "closing line: a TERM while a version is asked still says interrupted, exit 143" {
  dg rtk
  put_bin "$DG_BIN" "echo \$\$ > '$BATS_TEST_TMPDIR/cmd.pid'
exec sleep 20 3>&-"
  "$TREE/install.sh" --only rtk >"$BATS_TEST_TMPDIR/out" 2>&1 3>&- &
  local installer=$! n=0 rc=0
  while [[ ! -s $BATS_TEST_TMPDIR/cmd.pid ]] && ((n < 100)); do
    sleep 0.1
    n=$((n + 1))
  done
  [ -s "$BATS_TEST_TMPDIR/cmd.pid" ]
  kill -TERM "$installer"
  wait "$installer" || rc=$?
  [ "$rc" -eq 143 ]
  [ "$(tail -n 1 "$BATS_TEST_TMPDIR/out")" = "interrupted: the rtk step (SIGTERM), exit 143" ]
}
