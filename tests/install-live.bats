#!/usr/bin/env bats
# install-live: tools/install-live.sh REVIEWED LIVE SHA256 replaces a script that may be running. Every
# file is made in the test's own temp dir.
# Stand-ins for mv, cp, date, chmod and the like are first on PATH in $T/bin and look the real tool up
# before PATH changes. All input is short and ends; every test has a time limit.

: "${BATS_TEST_TIMEOUT:=30}"
export BATS_TEST_TIMEOUT

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  TOOL="$REPO/tools/install-live.sh"
  T="$BATS_TEST_TMPDIR"
  mkdir "$T/bin" "$T/live" "$T/rev" "$T/arch"
  unset INSTALL_LIVE_LOCK_WAIT
  export INSTALL_LIVE_ARCHIVE="$T/arch"
  LIVE=$T/live/tool.sh REV=$T/rev/new.sh
  printf 'old1\nold2\n' > "$LIVE"
  chmod 755 "$LIVE"
  cp "$LIVE" "$T/old"
  printf 'new1\nnew2\nnew3\n' > "$REV"
  chmod 644 "$REV"
  SHA=$(sha "$REV") OLD=$(sha "$LIVE")
  cd "$T"
}

# ---- helpers ---------------------------------------------------------------------------------

sha() {
  local o
  if command -v sha256sum > /dev/null; then o=$(sha256sum < "$1"); else o=$(shasum -a 256 < "$1"); fi
  printf '%s\n' "${o%% *}"
}
mode() { stat -c %a "$1" 2> /dev/null || stat -f %Lp "$1"; }
names() { ls -A "$1"; }

# stub NAME LINE...: a stand-in for NAME; $REAL in its text is the real tool's path.
stub() {
  local name=$1 real
  shift
  real=$(command -v "$name")
  { echo '#!/usr/bin/env bash'; printf 'REAL=%q T=%q\n' "$real" "$T"; printf '%s\n' "$@"; } > "$T/bin/$name"
  chmod +x "$T/bin/$name"
}
go() { run env PATH="$T/bin:$PATH" "$TOOL" "$@"; }
# only NAME...: $T/only holds links to these tools and nothing else
only() {
  local c p
  mkdir "$T/only"
  for c in "$@"; do
    p=$(command -v "$c") || continue
    ln -s "$p" "$T/only/$c"
  done
}

# untouched: LIVE is as it was, and nothing lies beside it
untouched() {
  cmp "$T/old" "$LIVE"
  [ "$(mode "$LIVE")" = 755 ]
  [ "$(names "$T/live")" = tool.sh ]
}
no_archive() { [ -z "$(names "$T/arch")" ]; }

# ---- it installs -----------------------------------------------------------------------------

@test "LIVE gets the reviewed bytes and keeps its own mode, and one line says so" {
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 0 ]
  cmp "$REV" "$LIVE"
  [ "$(mode "$LIVE")" = 755 ]
  [ "$(names "$T/live")" = tool.sh ]
  [ "${#lines[@]}" -eq 1 ]
  [[ $output == "install-live: installed $LIVE (${SHA:0:12}, mode 755); the old file is in $T/arch/tool.sh.pre-"* ]]
}

@test "the old file is archived with its hash and the UTC time in its name, whatever TZ says" {
  stub date '[ "$*" = "-u +%Y%m%dT%H%M%SZ" ] || exit 9' 'echo 20260101T000000Z'
  TZ=Etc/GMT-14 go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 0 ]
  [ "$(names "$T/arch")" = "tool.sh.pre-20260101T000000Z-${OLD:0:12}" ]
  cmp "$T/old" "$T/arch/tool.sh.pre-20260101T000000Z-${OLD:0:12}"
}

@test "whoever has the old file open keeps the old bytes: it is a rename, not a write into the file" {
  ln "$LIVE" "$T/link"
  exec 7< "$LIVE"
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 0 ]
  cat <&7 > "$T/seen"
  exec 7<&-
  cmp "$T/old" "$T/seen"
  cmp "$T/old" "$T/link"
}

@test "a script that is running goes on with its old lines" {
  # The script waits for a file, so the install falls in the middle of the run; it gives up by itself.
  {
    echo ": > '$T/started'"
    echo "i=0; while [ ! -e '$T/go' ] && [ \$i -lt 100 ]; do sleep 0.1; i=\$((i + 1)); done"
    for ((i = 0; i < 400; i++)); do echo "# this line only makes the script a little longer"; done
    echo 'echo OLD-END'
  } > "$LIVE"
  for ((i = 0; i < 1500; i++)); do echo "x'unterminated"; done > "$REV"
  SHA=$(sha "$REV")
  bash "$LIVE" > "$T/out" 2>&1 3>&- &
  pid=$!
  for ((i = 0; i < 100; i++)); do [ ! -e "$T/started" ] || break; sleep 0.1; done
  [ -e "$T/started" ]
  go "$REV" "$LIVE" "$SHA"
  : > "$T/go"
  wait "$pid"
  [ "$status" -eq 0 ]
  cmp "$REV" "$LIVE"
  [ "$(cat "$T/out")" = OLD-END ]
}

@test "the temp file lies in LIVE's own folder and has the final mode before the rename" {
  stub mv 'for a; do prev=${last-}; last=$a; done' \
    'printf "%s\n" "${prev%/*}" "$last" "$(stat -c %a "$prev" 2> /dev/null || stat -f %Lp "$prev")" > "$T/mv.log"' \
    'exec "$REAL" "$@"'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/mv.log")" = "$T/live
$LIVE
755" ]
}

@test "a bare name with a leading dash in the current folder works" {
  cd "$T/live"
  mv tool.sh ./-n
  go "$REV" -n "$SHA"
  [ "$status" -eq 0 ]
  cmp "$REV" ./-n
  [ "$(names "$T/live")" = -n ]
  [[ $(names "$T/arch") == -n.pre-* ]]
}

@test "a relative folder with a leading dash works, and a reviewed copy named - is that file" {
  mkdir "$T/-d"
  cp -p "$LIVE" "$T/-d/tool.sh"
  cp "$REV" "$T/-"
  go - -d/tool.sh "$SHA"
  [ "$status" -eq 0 ]
  cmp "$REV" "$T/-d/tool.sh"
  [ "$(names "$T/-d")" = tool.sh ]
}

@test "a read-only LIVE is replaced and stays read-only" {
  chmod 555 "$LIVE"
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 0 ]
  [ "$(mode "$LIVE")" = 555 ]
  cmp "$REV" "$LIVE"
}

@test "without sha256sum it uses shasum" {
  command -v shasum > /dev/null || skip "no shasum here"
  only bash env cat cp ln mv rm chmod stat mktemp date flock shasum perl
  run env PATH="$T/only" "$TOOL" "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 0 ]
  cmp "$REV" "$LIVE"
}

@test "without flock, or without any sha256 command, it is exit 78 and names what is missing" {
  only bash env cat cp mv rm chmod stat mktemp date sha256sum shasum perl
  run env PATH="$T/only" "$TOOL" "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 78 ]
  [[ $output == *"flock is required"* ]]
  mv "$T/only" "$T/only-1"
  only bash env cat cp mv rm chmod stat mktemp date flock
  run env PATH="$T/only" "$TOOL" "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 78 ]
  [[ $output == *"sha256sum or shasum is required"* ]]
  untouched
  no_archive
}

# ---- usage and settings ----------------------------------------------------------------------

@test "--help prints the usage; a wrong number of arguments is exit 64" {
  go --help
  [ "$status" -eq 0 ]
  [ "$output" = "usage: install-live.sh REVIEWED LIVE SHA256" ]
  go "$REV" "$LIVE"
  [ "$status" -eq 64 ]
  go "$REV" "$LIVE" "$SHA" more
  [ "$status" -eq 64 ]
  untouched
  no_archive
}

@test "a SHA256 that is not 64 lowercase hex characters is exit 64" {
  for bad in "" "${SHA:0:63}" "${SHA}0" "$(printf '%s' "$SHA" | tr 'a-f' 'A-F')x" "g${SHA:1}"; do
    go "$REV" "$LIVE" "$bad"
    [ "$status" -eq 64 ]
    [[ $output == *"SHA256 must be 64 lowercase hex characters"* ]]
  done
  untouched
  no_archive
}

@test "without the archive setting, unset or empty, it refuses with exit 78 and names it" {
  INSTALL_LIVE_ARCHIVE='' go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 78 ]
  [[ $output == *"INSTALL_LIVE_ARCHIVE is not set"* ]]
  unset INSTALL_LIVE_ARCHIVE
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 78 ]
  [[ $output == *"INSTALL_LIVE_ARCHIVE is not set"* ]]
  untouched
  no_archive
}

@test "the archive folder is never made, and a relative one is refused" {
  INSTALL_LIVE_ARCHIVE=$T/kept go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 78 ]
  [[ $output == *"the archive folder does not exist: $T/kept"* ]]
  [ ! -e "$T/kept" ]
  INSTALL_LIVE_ARCHIVE=arch go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 78 ]
  [[ $output == *"must be an absolute path"* ]]
  untouched
  no_archive
}

@test "a lock wait that is no number is exit 78" {
  INSTALL_LIVE_LOCK_WAIT=soon go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 78 ]
  [[ $output == *INSTALL_LIVE_LOCK_WAIT* ]]
  untouched
  no_archive
}

# ---- refusals before anything is written -----------------------------------------------------

@test "a reviewed copy with another hash is refused" {
  echo more >> "$REV"
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 65 ]
  [[ $output == *"the reviewed copy does not have the expected sha256"* ]]
  untouched
  no_archive
}

@test "a missing file, a folder and a symlink are refused on either side" {
  ln -s "$REV" "$T/rev/link"
  ln -s "$LIVE" "$T/live-link"
  for r in "$T/rev/none" "$T/rev" "$T/rev/link"; do
    go "$r" "$LIVE" "$SHA"
    [ "$status" -eq 65 ]
    [[ $output == "install-live: the reviewed copy "* ]]
  done
  for l in "$T/live/none" "$T/live" "$T/live-link" "$T/nofolder/tool.sh"; do
    go "$REV" "$l" "$SHA"
    [ "$status" -eq 65 ]
    [[ $output == "install-live: the live path "* ]]
  done
  [ -L "$T/live-link" ]
  [ ! -e "$T/nofolder" ]
  untouched
  no_archive
}

@test "the same file on both sides, by a hard link too, is refused" {
  ln "$LIVE" "$T/rev/same"
  go "$T/rev/same" "$LIVE" "$OLD"
  [ "$status" -eq 65 ]
  [[ $output == *"are the same file"* ]]
  untouched
  no_archive
}

@test "while another install holds the folder's lock it waits, then exits 75" {
  exec 8< "$T/live"
  flock -x -n 8
  INSTALL_LIVE_LOCK_WAIT=1 go "$REV" "$LIVE" "$SHA"
  exec 8<&-
  [ "$status" -eq 75 ]
  [[ $output == *"(waited 1s)"* ]]
  untouched
  no_archive
  INSTALL_LIVE_LOCK_WAIT=1 go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 0 ]
}

@test "a lock that is let go in time is taken: it waits" {
  # The holder lets go half a second after the tool has asked for the lock, and by itself after 20 seconds.
  stub flock ': > "$T/asked"' 'exec "$REAL" "$@"'
  exec 8< "$T/live"
  flock -x -n 8
  { for ((i = 0; i < 200; i++)); do [ ! -e "$T/asked" ] || break; sleep 0.1; done; sleep 0.5; } 3>&- &
  pid=$!
  exec 8<&-
  INSTALL_LIVE_LOCK_WAIT=20 go "$REV" "$LIVE" "$SHA"
  wait "$pid"
  [ "$status" -eq 0 ]
  cmp "$REV" "$LIVE"
}

@test "a flock that fails in another way is a failed step, not a busy lock" {
  stub flock 'exit 66'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 1 ]
  [[ $output == *"cannot lock the folder"*"exit 66"* ]]
  untouched
  no_archive
}

# ---- refusals later on: LIVE stands, no temp file is left ---------------------------------------

@test "an archive file of that name, from the same second, is never written over: try again, 75" {
  stub date 'echo 20260101T000000Z'
  kept=$T/arch/tool.sh.pre-20260101T000000Z-${OLD:0:12}
  echo mine > "$kept"
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 75 ]
  [[ $output == *"is there already"*"$kept"* ]]
  [ "$(cat "$kept")" = mine ]
  untouched
}

@test "an archive file that can't be made is a failed step" {
  stub date "printf '%0250d\\n' 0"
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 1 ]
  [[ $output == *"cannot make the archive file"* ]]
  untouched
  no_archive
}

@test "a copy to the archive that breaks off is a failed step and leaves no cut-off file" {
  stub cp 'for a; do last=$a; done' 'echo cut > "$last"' 'exit 1'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 1 ]
  [[ $output == *"cannot copy the old file to the archive"* ]]
  untouched
  no_archive
}

@test "even a KILL in the middle of the copy leaves nothing under the name of a complete old file" {
  stub cp 'for a; do last=$a; done' 'echo cut > "$last"' 'kill -KILL "$PPID"'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 137 ]
  untouched
  [ -n "$(names "$T/arch")" ]
  for f in "$T/arch/"tool.sh.pre-*; do [ ! -e "$f" ]; done
}

@test "a folder with the archive file's name is not written into" {
  stub date 'echo 20260101T000000Z'
  kept=$T/arch/tool.sh.pre-20260101T000000Z-${OLD:0:12}
  mkdir "$kept"
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 75 ]
  [ "$(names "$T/arch")" = "${kept##*/}" ]
  [ -z "$(names "$kept")" ]
  untouched
}

@test "nobody else can read the archived copy before it has LIVE's mode" {
  stub cp 'for a; do last=$a; done' \
    '{ stat -c %a "$last" 2> /dev/null || stat -f %Lp "$last"; } > "$T/first-mode"' 'exec "$REAL" "$@"'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/first-mode")" = 600 ]
  [ "$(mode "$T/arch/"tool.sh.pre-*)" = 755 ]
}

@test "an archived copy that differs from LIVE is refused and removed" {
  stub cp '"$REAL" "$@" || exit' 'for a; do last=$a; done' 'echo bad >> "$last"'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 65 ]
  [[ $output == *"the archived copy differs"* ]]
  untouched
  no_archive
}

@test "a temp file with other bytes is refused and removed" {
  stub chmod '"$REAL" "$@" || exit' 'for a; do last=$a; done' 'echo bad >> "$last"'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 65 ]
  [[ $output == *"the temp file does not have the expected sha256"* ]]
  untouched
}

@test "a mode that can't be set is a failed step, and the temp file is removed" {
  stub chmod 'exit 1'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 1 ]
  [[ $output == *"cannot set the mode"* ]]
  untouched
}

@test "a LIVE that somebody changes during the install is left as they made it" {
  stub chmod "echo theirs >> '$LIVE'" 'exec "$REAL" "$@"'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 65 ]
  [[ $output == *"the live file changed during the install"* ]]
  [ "$(tail -n 1 "$LIVE")" = theirs ]
  [ "$(names "$T/live")" = tool.sh ]
}

@test "a LIVE that becomes a symlink during the install is refused" {
  stub chmod "mv '$LIVE' '$T/moved'; ln -s '$T/moved' '$LIVE'" 'exec "$REAL" "$@"'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 65 ]
  [[ $output == *"the live path is a symlink"* ]]
  [ -L "$LIVE" ]
  cmp "$T/old" "$T/moved"
  [ "$(names "$T/live")" = tool.sh ]
}

@test "a rename that fails leaves LIVE and no temp file" {
  stub mv 'exit 1'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 1 ]
  [[ $output == *"the old file is still there"* ]]
  untouched
}

@test "a rename that happened and still reports a failure is not called the old file" {
  stub mv '"$REAL" "$@"' 'exit 1'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 74 ]
  [[ $output == *"was replaced"*"the old file is in $T/arch/tool.sh.pre-"* ]]
  cmp "$REV" "$LIVE"
}

@test "a LIVE that can't be read after the rename is exit 74, and it says to compare the hash" {
  h=sha256sum
  command -v "$h" > /dev/null || h=shasum
  stub "$h" '[ ! -e "$T/renamed" ] || exit 1' 'exec "$REAL" "$@"'
  stub mv ': > "$T/renamed"' 'exec "$REAL" "$@"'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 74 ]
  [[ $output == *"cannot read $LIVE after the rename"*"compare its sha256"*"the old file is in $T/arch/tool.sh.pre-"* ]]
}

@test "a LIVE that is a symlink after the rename is reported, right bytes or not" {
  stub mv '"$REAL" "$@" || exit' 'for a; do last=$a; done' '"$REAL" "$last" "$T/aside"; ln -s "$T/aside" "$last"'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 74 ]
  [[ $output == *"does not hold the reviewed bytes now"* ]]
}

@test "a last line that can't be written still says that LIVE was replaced" {
  # called through bash: some env commands open a closed stdout again
  rc=0
  bash "$TOOL" "$REV" "$LIVE" "$SHA" >&- 2> "$T/err" || rc=$?
  [ "$rc" -eq 74 ]
  cmp "$REV" "$LIVE"
  [[ $(cat "$T/err") == *"install-live: $LIVE was replaced"*"the old file is in $T/arch/tool.sh.pre-"* ]]
}

@test "a last line into a pipe that nobody reads still says that LIVE was replaced" {
  mkfifo "$T/pipe"
  exec 5<> "$T/pipe"
  exec 6> "$T/pipe"
  exec 5>&-
  rc=0
  env PATH="$T/bin:$PATH" "$TOOL" "$REV" "$LIVE" "$SHA" >&6 2> "$T/err" || rc=$?
  exec 6>&-
  [ "$rc" -eq 74 ]
  cmp "$REV" "$LIVE"
  [[ $(cat "$T/err") == *"install-live: $LIVE was replaced"* ]]
}

@test "when nothing at all can be written, the exit code alone tells: 74 replaced, 65 refused" {
  mkfifo "$T/pipe"
  exec 5<> "$T/pipe"
  exec 6> "$T/pipe"
  exec 5>&-
  rc=0
  bash "$TOOL" "$REV" "$LIVE" "$OLD" >&6 2>&6 || rc=$?
  [ "$rc" -eq 65 ]
  untouched
  rc=0
  bash "$TOOL" "$REV" "$LIVE" "$SHA" >&6 2>&6 || rc=$?
  exec 6>&-
  [ "$rc" -eq 74 ]
  cmp "$REV" "$LIVE"
  cp -p "$T/old" "$LIVE"
  mv "$T/arch" "$T/arch-1"   # the same old bytes in the same second would be a 75
  mkdir "$T/arch"
  rc=0
  bash "$TOOL" "$REV" "$LIVE" "$OLD" >&- 2>&- || rc=$?
  [ "$rc" -eq 65 ]
  rc=0
  bash "$TOOL" "$REV" "$LIVE" "$SHA" >&- 2>&- || rc=$?
  [ "$rc" -eq 74 ]
  cmp "$REV" "$LIVE"
}

@test "wrong bytes after the rename are reported, with the place of the old file" {
  stub mv '"$REAL" "$@" || exit' 'for a; do last=$a; done' 'echo bad >> "$last"'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 74 ]
  [[ $output == *"does not hold the reviewed bytes now; the old file is in $T/arch/tool.sh.pre-"* ]]
  cmp "$T/old" "$T/arch/"tool.sh.pre-*
}

@test "a signal before the rename ends it with 128+N, LIVE as it was and no temp file" {
  for s in HUP:129 INT:130 TERM:143; do
    stub chmod '"$REAL" "$@"' "kill -${s%:*} \"\$PPID\""
    go "$REV" "$LIVE" "$SHA"
    [ "$status" -eq "${s#*:}" ]
    untouched
    mv "$T/arch" "$T/arch-${s%:*}"
    mkdir "$T/arch"
  done
}

@test "a signal during the rename waits: the install is finished and said" {
  stub mv 'for s in HUP INT TERM; do kill -"$s" "$PPID"; done' 'exec "$REAL" "$@"'
  go "$REV" "$LIVE" "$SHA"
  [ "$status" -eq 0 ]
  [[ $output == "install-live: installed $LIVE "* ]]
  cmp "$REV" "$LIVE"
}
