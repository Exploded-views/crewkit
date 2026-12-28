#!/usr/bin/env bash
# install.sh: one-prompt setup for crewkit on this machine.
#
# Steps, in order:
#   1. bitc        fetch the pinned release for this OS/arch, verify its sha256, install it.
#   2. gitleaks    the same for the push gate's pinned gitleaks, into
#                  ~/.local/share/crewkit/gitleaks/, with its binary's sha256 recorded beside
#                  it (the gate refuses a gitleaks that no longer matches).
#   3. memsync     fetch the pinned claude-utils release, verify its sha256 (and that its
#                  SHA256SUMS agrees), then run its scripts/bootstrap.sh --prebuilt-dir, which
#                  installs the binaries and writes host config and memsync routes.
#   4. herdr       fetch the pinned fork release (a tarball holding `herdr`), verify its sha256
#                  (and that its .sha256 file agrees) and that the binary reports the pinned
#                  version, install it, then run `herdr integration install <agent>` for each
#                  agent CLI on PATH (none is fine).
#   5. rtk         fetch the pinned release, verify its sha256 (and that its checksums.txt
#                  agrees), install it, then run `rtk init -g --auto-patch` unless its hook and
#                  the @RTK.md line are already there. Your other settings.json hooks must
#                  survive it, or the step restores them and fails. Needs jq.
#   6. plugins     add this repo as the `crewkit` marketplace and install its plugins
#                  (crew-nodes, agent-practice, memory-notices), and copy the agent-practice
#                  rules fragment into ~/.claude/rules/. Skipped, with a note, when claude
#                  isn't on PATH.
#   7. cli         link ~/.local/bin/crewkit to this tree's bin/crewkit, but only when the first
#                  bash on PATH is 4.4 or newer (crewkit needs it; on macOS: brew install bash),
#                  else the step fails (exit 1) and links nothing. A crewkit there that
#                  isn't that link is refused (exit 1) and left alone.
#
# Usage:
#   ./install.sh                 # dry run: print what would happen, change nothing
#   ./install.sh --yes           # do it
#   ./install.sh --only plugins  # one step: bitc, gitleaks, memsync, herdr, rtk, plugins or cli (repeatable)
#   ./install.sh --yes -- <bootstrap flags>   # flags after -- go to memsync's bootstrap.sh
#   ./install.sh --allow-downgrade            # replace a newer or unreadable tool (not a --yes)
#
# No silent downgrade: before a step (bitc, gitleaks, memsync, herdr, rtk) replaces a tool, the
# installed one is asked its version, with a 5 second limit. A newer one, or one that gives no
# version, fails the step (in a dry run too) unless --allow-downgrade is given. A directory where
# the program goes fails it even with the flag.
#
# Pins live in pins/<tool>.env: a URL, a tag and one sha256 per OS/arch. A download whose hash
# doesn't match its pin is refused before it is unpacked or run. There is no "latest".
#
# With nothing after --, the memsync step still downloads and checks the pinned release but does
# not run bootstrap (it needs flags: a host name, the org, a recovery recipient, a token source).
# It prints a note with the command to finish, the other steps still run, and the exit is 3. The
# dry run shows the same note.
#
# Exit (docs/exit-codes.md) 0 = done (or dry run printed), 1 = a step failed, 3 = paused, needs a
# human (bootstrap.sh's own pause, or the memsync step paused for want of bootstrap flags),
# 64 = usage, 130 = interrupted (SIGINT), 143 = stopped (SIGTERM).
# Every run that gets past its options ends with one closing line: "done: N steps run (...),
# exit 0", "dry run: N steps planned (...), nothing changed, exit 0" (both on stdout; the
# parentheses group the steps by outcome, keeping their names: "2 installed: a, b; 1 already
# current: c; 1 skipped: d", with "to install" for "installed" in a dry run, empty groups left out),
# "paused: the S step, exit 3", "paused: the S step (its bootstrap), exit 3" (bootstrap.sh's own
# pause), "failed: the S step, exit 1", "failed: before any step, exit 1" or "interrupted: the S
# step (SIGINT|SIGTERM), exit 130|143" (on stderr). Usage errors and --help print none. The work
# directory is removed on every exit.
set -Eeuo pipefail
# add_group LABEL NAME...: append "K LABEL: NAME, NAME" to list (the caller's), after "; " when list
# already has a group; nothing when there are no names.
add_group() {
  local label=$1 names='' s
  shift
  (($#)) || return 0
  for s in "$@"; do names+="${names:+, }$s"; done
  list+="${list:+; }$# $label: $names"
}

# closing_groups: set list (the caller's) to the closing line's groups, in the fixed order
# installed (to install in a dry run), already current, skipped. ${a[@]+...}: bash 3.2 (stock
# macOS) treats an empty array as unbound under set -u.
closing_groups() {
  local label=installed
  if ! ((yes)); then label='to install'; fi
  list=''
  add_group "$label" ${installed_steps[@]+"${installed_steps[@]}"}
  add_group 'already current' ${current_steps[@]+"${current_steps[@]}"}
  add_group skipped ${skipped_steps[@]+"${skipped_steps[@]}"}
}

# on_exit: runs on every exit (the EXIT trap). It removes the work directory, then, for a run
# that got past its options (started=1), prints the one closing line: "done" and "dry run" on
# stdout, the rest on stderr. It never changes the exit code, so errexit and the ERR trap are off.
on_exit() {
  local rc=$? list='' where job
  set +e
  trap - ERR
  # A version command still running (our only background job, which a signal to this script alone
  # would not reach) is killed. bash's own job list names it from the moment it starts; a variable
  # would have its pid only a line later. A signal then finds stderr sent to /dev/null
  # (guard_downgrade), so it is taken back from descriptor 9 for the closing line.
  if ((${asked:-0})); then
    for job in $(jobs -rp); do
      disown "$job" # no job notice after the closing line
      kill -KILL "$job" || true
    done
    exec 2>&9
  fi
  [[ -z ${tmp:-} ]] || rm -rf "$tmp" || true
  ((${started:-0})) || return "$rc"
  if [[ -n ${current:-} ]]; then where="the $current step"; else where="before any step"; fi
  case $rc in
    0)
      closing_groups
      if ((yes)); then
        echo "done: ${#steps[@]} steps run ($list), exit 0"
      else
        echo "dry run: ${#steps[@]} steps planned ($list), nothing changed, exit 0"
      fi ;;
    3)
      if ((${bootstrap_paused:-0})); then
        echo "paused: the ${current:-memsync} step (its bootstrap), exit 3" >&2
      else
        echo "paused: the ${paused[0]:-${current:-memsync}} step, exit 3" >&2
      fi ;;
    *)
      if [[ -n ${sig:-} ]]; then
        echo "interrupted: $where ($sig), exit $rc" >&2
      else
        echo "failed: $where, exit $rc" >&2
      fi ;;
  esac
  return "$rc"
}

# Any command that fails outside a die is a failed step: exit 1, never its own code (which
# could read as 2 "usage" or 3 "paused"). INT and TERM exit 130 and 143 (128 plus the signal);
# the EXIT trap then cleans up and prints the closing line.
trap 'exit 1' ERR
trap 'sig=SIGINT; exit 130' INT
trap 'sig=SIGTERM; exit 143' TERM
trap on_exit EXIT

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
yes=0
allow_downgrade=0
tmp=''
current=''
started=0
sig=''
bootstrap_paused=0
asked=0
steps=()
bootstrap_args=()
paused=()
# Each step sets outcome (installed, current, skipped or paused) on every path that returns
# normally; the step loop files the step under the matching array for the closing line.
outcome=''
installed_steps=()
current_steps=()
skipped_steps=()
# The finishing command names this script the way it was run, so it works from any directory
# (`bash install.sh` gives a bare name, which a shell wouldn't find: run it as ./install.sh).
self=$0
[[ $self == */* ]] || self=./$self
printf -v self '%q' "$self"
# pause_note VERB: the note for the memsync step ("paused" in a real run, "would pause" in a dry run).
pause_note() {
  echo "$1: claude-memsync's bootstrap needs flags (a host name, the org, a recovery recipient and a token source); finish with: $self --yes --only memsync -- <bootstrap flags> (see claude-memsync's docs/bootstrap.md)"
}

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }
die() { echo "install.sh: $*" >&2; exit 1; }

while (($#)); do
  case $1 in
    --yes) yes=1 ;;
    --allow-downgrade) allow_downgrade=1 ;;
    --only)
      [[ ${2:-} =~ ^(bitc|gitleaks|memsync|herdr|rtk|plugins|cli)$ ]] || { usage >&2; exit 64; }
      steps+=("$2"); shift ;;
    --) shift; bootstrap_args=("$@"); break ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
  esac
  shift
done
((${#steps[@]})) || steps=(bitc gitleaks memsync herdr rtk plugins cli)

# run CMD...: print it, and run it only with --yes.
run() {
  printf '  %s\n' "$*"
  if ((yes)); then "$@"; fi
}

detect_target() {
  case $(uname -s) in
    Linux) os=linux ;;
    Darwin) os=darwin ;;
    *) die "unsupported OS $(uname -s) (linux and darwin are supported)" ;;
  esac
  case $(uname -m) in
    x86_64|amd64) arch=amd64 ;;
    arm64|aarch64) arch=arm64 ;;
    *) die "unsupported architecture $(uname -m) (amd64 and arm64 are supported)" ;;
  esac
}

# load_pin TOOL PREFIX: read pins/TOOL.env and set pin_url, pin_tag and pin_sha for this
# target, and pin_version from an optional PREFIX_VERSION line (empty when absent; only the herdr
# step uses it). Returns 1 when the tool is not pinned yet (no tag, or TODO). A pinned tool with a
# bad URL or no valid hash for this target is an error. The file is parsed as KEY=value
# lines, never sourced, so nothing in it runs.
load_pin() {
  # In a UTF-8 locale, bash's [0-9A-Za-z] ranges match thousands of non-ASCII lookalikes; the
  # pin checks below must mean ASCII. Local, so the bootstrap still gets the user's locale.
  local LC_ALL=C
  local file="$here/pins/$1.env" key value line
  [[ -r $file ]] || die "missing pin file pins/$1.env"
  pin_url='' pin_tag='' pin_sha='' pin_version=''
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^([A-Za-z0-9_]+)=(.*)$ ]] || continue
    key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
    case $key in
      "$2_URL") pin_url=$value ;;
      "$2_TAG") pin_tag=$value ;;
      "$2_VERSION") pin_version=$value ;;
      "$2_SHA256_${os}_${arch}") pin_sha=$value ;;
    esac
  done < "$file"
  [[ -n $pin_tag && $pin_tag != TODO* ]] || return 1
  # An optional pre-release suffix (v0.3.0-ev.1): letters, digits, dots and hyphens only, since
  # the tag goes into download URLs and file names.
  [[ $pin_tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z][0-9A-Za-z.-]*)?$ ]] \
    || die "pins/$1.env: tag must be vMAJOR.MINOR.PATCH or vMAJOR.MINOR.PATCH-PRERELEASE"
  [[ $pin_url =~ ^https://[A-Za-z0-9.-]+/[A-Za-z0-9./_-]+$ ]] || die "pins/$1.env: $2_URL must be an https URL"
  [[ -z $pin_version || $pin_version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z][0-9A-Za-z.-]*)?$ ]] \
    || die "pins/$1.env: $2_VERSION must be MAJOR.MINOR.PATCH or MAJOR.MINOR.PATCH-PRERELEASE"
  [[ -n $pin_sha ]] || die "pins/$1.env: no sha256 pinned for $os/$arch"
  [[ $pin_sha =~ ^[0-9a-f]{64}$ ]] || die "pins/$1.env: the $os/$arch sha256 is not 64 hex characters"
}

# The jq filter for every hook command in a settings.json.
hook_commands='[..|.command? // empty | strings]'

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# fetch_verified URL SHA DEST: download over https only, then refuse it unless its sha256
# is exactly SHA. Nothing is unpacked or run before this returns.
# fetch URL DEST: download over https only (redirects included).
fetch() {
  curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 600 --retry 3 \
    -o "$2" "$1" || die "download failed: $1"
}

fetch_verified() {
  fetch "$1" "$3"
  local got
  got=$(sha256 "$3")
  [[ $got == "$2" ]] || die "sha256 mismatch for ${1##*/}: refusing it (pinned $2, got $got)"
}

# safe_extract ARCHIVE DIR: unpack a verified tarball, refusing absolute paths, .. parts and
# anything but plain files and directories (links, devices, FIFOs), so it can't write outside
# DIR.
safe_extract() {
  local member listing
  listing=$(tar -tvzf "$1") || die "cannot read ${1##*/}"
  if grep -qv '^[-d]' <<<"$listing"; then
    die "unsafe entry in ${1##*/}: only files and directories are allowed (no links, devices or FIFOs)"
  fi
  while IFS= read -r member; do
    if [[ $member == /* || $member =~ (^|/)\.\.(/|$) ]]; then
      die "unsafe path in ${1##*/}: $member"
    fi
  done < <(tar -tzf "$1")
  mkdir -p "$2"
  tar -xzf "$1" -C "$2" --no-same-owner
}

workdir() {
  if [[ -z ${tmp:-} ]]; then
    tmp=$(mktemp -d)   # on_exit removes it, whatever the exit
  fi
}

# check_version WANT CMD...: run CMD (a downloaded binary's version command); the first line of
# its output must be exactly WANT, or the step dies. Every binary runs this before it replaces
# anything.
check_version() {
  local want=$1 reported
  shift
  reported=$("$@" 2>&1) || reported=""
  reported=${reported%%$'\n'*}
  [[ $reported == "$want" ]] || die "the downloaded ${want%% *} reports '$reported' to ${want%% *} ${*:2}, not '$want'"
}

# A version as the downgrade guard reads it: MAJOR.MINOR.PATCH, optionally -PRERELEASE.
version_re='([0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z][0-9A-Za-z.-]*)?)'

# num_order A B: set order to 1, 0 or -1 as the digit string A is above, equal to or below B.
# By length, then text: shell arithmetic would overflow on a long field.
num_order() {
  local a=$1 b=$2 LC_ALL=C
  a=${a#"${a%%[!0]*}"}
  b=${b#"${b%%[!0]*}"}
  if ((${#a} > ${#b})); then order=1
  elif ((${#a} < ${#b})); then order=-1
  elif [[ $a > $b ]]; then order=1
  elif [[ $a < $b ]]; then order=-1
  else order=0
  fi
}

# version_newer A B: succeed when A is above B by semver precedence.
version_newer() {
  local a=$1 b=$2 LC_ALL=C ac bc ap='' bp='' x y
  ac=${a%%-*} bc=${b%%-*}
  if [[ $a == *-* ]]; then ap=${a#*-}; fi
  if [[ $b == *-* ]]; then bp=${b#*-}; fi
  for _ in 1 2 3; do
    num_order "${ac%%.*}" "${bc%%.*}"
    if ((order != 0)); then ((order > 0)); return; fi
    ac=${ac#*.} bc=${bc#*.}
  done
  # The same numbers: a release is above its pre-releases.
  [[ $ap != "$bp" ]] || return 1
  [[ -n $ap ]] || return 0
  [[ -n $bp ]] || return 1
  # Both are pre-releases: identifier by identifier, fewer of them being lower.
  while [[ -n $ap ]]; do
    [[ -n $bp ]] || return 0
    x=${ap%%.*} y=${bp%%.*}
    if [[ $ap == *.* ]]; then ap=${ap#*.}; else ap=''; fi
    if [[ $bp == *.* ]]; then bp=${bp#*.}; else bp=''; fi
    if [[ $x =~ ^[0-9]+$ && $y =~ ^[0-9]+$ ]]; then num_order "$x" "$y"
    elif [[ $x =~ ^[0-9]+$ ]]; then order=-1
    elif [[ $y =~ ^[0-9]+$ ]]; then order=1
    elif [[ $x > $y ]]; then order=1
    elif [[ $x < $y ]]; then order=-1
    else order=0
    fi
    if ((order != 0)); then ((order > 0)); return; fi
  done
  return 1
}

# still_running PID: PID is a child of ours that is still running.
still_running() {
  local list
  list=$(jobs -rp)
  [[ $'\n'$list$'\n' == *$'\n'"$1"$'\n'* ]]
}

# installed_output CMD...: run an installed tool's version command, its stdout into the work dir
# (not a pipe, which a child it leaves behind would hold open), with nothing on stdin. Fails when
# the command fails or is still running after about 5 s (50 polls of 0.1 s, or 5 of 1 s where
# sleep takes no fractions); then it is killed with KILL, since TERM can be ignored. Only the
# command itself is killed, not what it started. (Called in an `if`, so set -e is off in here.)
installed_output() {
  local pid polls=0 limit=50 nap=0.1 rc=0
  # Before the start, for on_exit: a signal can come right after it. It stays set: descriptor 9 does.
  asked=1
  "$@" </dev/null >"$tmp/installed-version" 2>/dev/null 9>&- &
  pid=$!
  while still_running "$pid" && ((polls < limit)); do
    if sleep "$nap"; then polls=$((polls + 1))
    elif [[ $nap == 1 ]]; then break   # no sleep works at all: give up rather than spin
    else nap=1 limit=5
    fi
  done
  if still_running "$pid"; then kill -KILL "$pid" || true; fi
  wait "$pid" || rc=$?
  return "$rc"
}

# version_in LINE NEEDS PATTERN: set installed to the version PATTERN captures, when LINE matches
# it and holds NEEDS. ASCII only, as the pin checks are.
version_in() {
  local re=$3 LC_ALL=C
  [[ $1 == *"$2"* && $1 =~ $re ]] || return 0
  installed=${BASH_REMATCH[1]}
}

# guard_downgrade TOOL BIN PIN BASE NEEDS PATTERN ARGS...: die rather than let a step replace BIN,
# a TOOL newer than the pin, or one whose version can't be read, unless --allow-downgrade was
# given; a directory there is refused with or without it. `BIN ARGS...` asks the version; PATTERN
# and NEEDS read its first line (version_in). A version with a pre-release part is compared with
# PIN, one without with BASE: PIN itself for every tool but herdr, whose fork prints only its base
# version. Sets installed to what it read (empty when nothing is there or it can't be read), and
# unknown_build when that is a bare BASE under a pre-release PIN, so the builds can't be told
# apart. A dry run too.
installed=''
unknown_build=0
guard_downgrade() {
  local tool=$1 bin=$2 pin=$3 base=$4 needs=$5 pattern=$6 line='' against
  shift 6
  installed='' unknown_build=0
  [[ -e $bin || -L $bin ]] || return 0
  # mv -f would put the new file inside a directory (or a link to one), so no flag lets it through.
  [[ ! -d $bin ]] || die "$bin is a directory, where the $tool program goes: move it away, then re-run"
  # Only a runnable file is asked; anything else there is unreadable.
  if [[ -f $bin && -x $bin ]]; then
    workdir
    # 2>/dev/null: bash's own notice about a killed job. 9: stderr, kept for on_exit.
    exec 9>&2
    if installed_output "$bin" "$@" 2>/dev/null; then
      IFS= read -r line < "$tmp/installed-version" || true
      version_in "$line" "$needs" "$pattern"
    fi
  fi
  if [[ -z $installed ]]; then
    ((allow_downgrade)) || die "the installed $tool version can't be read ($bin), so it may be newer than the pinned $pin: not replacing it (--allow-downgrade replaces it)"
    echo "  --allow-downgrade: $bin, whose version can't be read, gives way to $tool $pin"
    return 0
  fi
  if [[ $installed == *-* ]]; then against=$pin; else against=$base; fi
  if version_newer "$installed" "$against"; then
    ((allow_downgrade)) || die "the installed $tool is $installed, newer than the pinned $against ($bin): not replacing it (--allow-downgrade replaces it)"
    echo "  --allow-downgrade: $tool $installed at $bin gives way to the older $against"
  elif [[ $installed != *-* && $installed == "$base" && $pin == *-* ]]; then
    unknown_build=1
  fi
}

# installed_is_pinned BIN WANT RECORD PIN_SHA [PIN_RECORD]: succeed when the step need not
# download. The version guard_downgrade just read from BIN is WANT, RECORD holds BIN's sha256, and
# the recorded download is PIN_SHA's: written after the binary's in RECORD, or, with PIN_RECORD
# (for a RECORD that holds one hash only), in that file, after the binary's sha256 again, so it
# vouches for that binary only. So BIN is what this installer put there, from this pin. A link, or
# a file that is not ours, is not current.
installed_is_pinned() {
  local bin=$1 want=$2 record=$3 sha=$4 pinned=${5:-} f got
  [[ $installed == "$want" ]] || return 1
  for f in "$bin" "$record" ${pinned:+"$pinned"}; do
    [[ -f $f && ! -L $f && -O $f ]] || return 1
  done
  got=$(sha256 "$bin" 2>/dev/null) || return 1
  # Whole files, not their first lines: tools/heavy_lock.py refuses a record with anything more.
  if [[ -n $pinned ]]; then
    cmp -s <(printf '%s %s\n' "$got" "$sha") "$pinned" || return 1
  else
    got="$got $sha"
  fi
  cmp -s <(printf '%s\n' "$got") "$record"
}

# need_jq WHY: die naming jq unless it is on PATH.
need_jq() {
  command -v jq >/dev/null || die "jq is not on PATH; $1"
}

# guard_hooks SETTINGS LABEL CMD...: run CMD (LABEL names it in messages), which edits SETTINGS (a
# Claude Code settings.json), and return its exit status. Every hook command SETTINGS had
# before must still be there after, or the file is put back and this dies; a failed CMD puts it
# back too. The backup sits next to the file and is gone on return, unless a restore failed or
# an earlier run left one: then this dies naming it and never touches it. A user's hook is
# never lost. (Called in a `||` list, so set -e is off in here: every step is checked.)
guard_hooks() {
  local settings=$1 label=$2 before='' after='' c lost='' rc=0 backup="$1.crewkit-before"
  shift 2
  if [[ -e $backup ]]; then
    die "$backup exists: a run that was interrupted left it. Compare it with $settings, keep the one you want, delete the backup, then re-run"
  fi
  if [[ -f $settings ]]; then
    before=$(jq -r "$hook_commands | .[]" "$settings") || die "$settings is not valid JSON; fix it, then re-run"
    cp -p "$settings" "$backup" || die "could not back up $settings to $backup; $label was not run"
  fi
  "$@" || rc=$?
  if [[ -f $backup ]]; then
    after=$(jq -r "$hook_commands | .[]" "$settings" 2>/dev/null) || after=''
    while IFS= read -r c; do
      [[ -n $c ]] || continue
      grep -qxF -- "$c" <<<"$after" || lost="$lost [$c]"
    done <<<"$before"
    if ((rc != 0)) || [[ -n $lost ]]; then
      cp -p "$backup" "$settings" || die "$label changed $settings and it could not be put back; your original is at $backup"
      echo "  $settings restored from its backup"
    fi
    rm -f "$backup" || die "could not remove $backup"
  fi
  [[ -z $lost ]] || die "$label dropped hook command(s) from $settings:$lost"
  return "$rc"
}

step_bitc() {
  echo "bitc:"
  if ! load_pin bitc BITC; then
    echo "  skipped: pins/bitc.env has no release pinned yet"
    outcome=skipped
    return 0
  fi
  local asset="bitc_${pin_tag#v}_${os}_${arch}.tar.gz" bin="$HOME/.local/bin"
  echo "  $pin_url/$pin_tag/$asset (sha256 $pin_sha) -> $bin/bitc"
  outcome=installed
  guard_downgrade bitc "$bin/bitc" "${pin_tag#v}" "${pin_tag#v}" '"release":true' "\"version\":\"$version_re\"" version --json
  local record="$HOME/.local/share/crewkit/bitc.sha256" pin_record="$HOME/.local/share/crewkit/bitc.pin.sha256"
  if installed_is_pinned "$bin/bitc" "${pin_tag#v}" "$record" "$pin_sha" "$pin_record"; then
    echo "  bitc $pin_tag is installed already: nothing to download"
    outcome=current
    # The modes tools/heavy_lock.py asks for, as an install would leave them.
    if ((yes)); then chmod 0755 "$bin/bitc"; chmod 0644 "$record" "$pin_record"; fi
    return 0
  fi
  ((yes)) || return 0
  workdir
  fetch_verified "$pin_url/$pin_tag/$asset" "$pin_sha" "$tmp/$asset"
  # The release's own checksums.txt must agree with the pin: it catches a pin copied wrong.
  fetch "$pin_url/$pin_tag/checksums.txt" "$tmp/checksums.txt"
  grep -qxF "$pin_sha  $asset" "$tmp/checksums.txt" \
    || die "checksums.txt for $pin_tag does not list $asset with the pinned sha256"
  safe_extract "$tmp/$asset" "$tmp/bitc"
  [[ -f $tmp/bitc/bitc ]] || die "$asset has no bitc binary"
  # Fixed modes whatever the umask: tools/heavy_lock.py refuses a group-writable binary, directory or record.
  (umask 022; mkdir -p "$bin")
  install -m 0755 "$tmp/bitc/bitc" "$bin/.bitc.new"
  # The binary itself must say it is the pinned release before it replaces anything.
  # `bitc version --json` is the stable form (the plain line is for humans). Its output is
  # compact, so plain matching needs no JSON parser; the closing quote rules out 0.1.0-rc1.
  local reported
  reported=$("$bin/.bitc.new" version --json 2>&1) || reported=""
  if [[ $reported != *"\"version\":\"${pin_tag#v}\""* || $reported != *'"release":true'* ]]; then
    rm -f "$bin/.bitc.new"
    die "the downloaded bitc reports '$reported' to bitc version --json, not version ${pin_tag#v} with release true"
  fi
  # The binary's sha256 goes beside gitleaks'; tools/heavy_lock.py refuses a bitc hold unless
  # ~/.local/bin/bitc still hashes to it.
  local share="$HOME/.local/share/crewkit"
  (umask 022; mkdir -p "$share")
  sha256 "$bin/.bitc.new" > "$share/.bitc.sha256.new"
  chmod 0644 "$share/.bitc.sha256.new"
  # The record above holds one hash only, so which archive it came from goes in a file of its own,
  # after the binary's sha256: a binary put in by other means leaves it naming the old one.
  printf '%s %s\n' "$(cat "$share/.bitc.sha256.new")" "$pin_sha" > "$share/.bitc.pin.sha256.new"
  chmod 0644 "$share/.bitc.pin.sha256.new"
  # Gone first, so an install that stops half way leaves no pin record behind. One left there
  # would name the old binary and could not vouch for another: this is a second safeguard.
  rm -f "$share/bitc.pin.sha256"
  mv -f "$bin/.bitc.new" "$bin/bitc"
  mv -f "$share/.bitc.sha256.new" "$share/bitc.sha256"
  mv -f "$share/.bitc.pin.sha256.new" "$share/bitc.pin.sha256"
  echo "  installed bitc $pin_tag ($reported)"
}

step_gitleaks() {
  echo "gitleaks:"
  if ! load_pin gitleaks GITLEAKS; then
    echo "  skipped: pins/gitleaks.env has no release pinned yet (the push gate refuses every push without it)"
    outcome=skipped
    return 0
  fi
  # gitleaks names its amd64 builds x64.
  local ver=${pin_tag#v} garch=$arch dir="$HOME/.local/share/crewkit/gitleaks"
  [[ $arch == amd64 ]] && garch=x64
  local asset="gitleaks_${ver}_${os}_${garch}.tar.gz" sums="gitleaks_${ver}_checksums.txt"
  echo "  $pin_url/$pin_tag/$asset (sha256 $pin_sha) -> $dir/gitleaks"
  outcome=installed
  guard_downgrade gitleaks "$dir/gitleaks" "$ver" "$ver" '' "^v?$version_re\$" version
  if installed_is_pinned "$dir/gitleaks" "$ver" "$dir/gitleaks.sha256" "$pin_sha" "$dir/gitleaks.pin.sha256"; then
    echo "  gitleaks $pin_tag is installed already: nothing to download"
    outcome=current
    if ((yes)); then chmod 0755 "$dir/gitleaks"; fi
    return 0
  fi
  ((yes)) || return 0
  workdir
  fetch_verified "$pin_url/$pin_tag/$asset" "$pin_sha" "$tmp/$asset"
  # The release's own checksums file must agree with the pin: it catches a pin copied wrong.
  fetch "$pin_url/$pin_tag/$sums" "$tmp/$sums"
  grep -qxF "$pin_sha  $asset" "$tmp/$sums" \
    || die "$sums does not list $asset with the pinned sha256"
  safe_extract "$tmp/$asset" "$tmp/gitleaks"
  [[ -f $tmp/gitleaks/gitleaks ]] || die "$asset has no gitleaks binary"
  mkdir -p "$dir"
  install -m 0755 "$tmp/gitleaks/gitleaks" "$dir/.gitleaks.new"
  # The binary itself must say it is the pinned release before it replaces anything.
  local reported
  reported=$("$dir/.gitleaks.new" version 2>&1) || reported=""
  if [[ $reported != "$ver" && $reported != "v$ver" ]]; then
    rm -f "$dir/.gitleaks.new"
    die "the downloaded gitleaks reports '$reported' to gitleaks version, not $ver"
  fi
  sha256 "$dir/.gitleaks.new" > "$dir/.gitleaks.sha256.new"
  # As for bitc: both sha256s in a file of its own, gone while the binary is replaced.
  printf '%s %s\n' "$(cat "$dir/.gitleaks.sha256.new")" "$pin_sha" > "$dir/.gitleaks.pin.sha256.new"
  rm -f "$dir/gitleaks.pin.sha256"
  mv -f "$dir/.gitleaks.new" "$dir/gitleaks"
  mv -f "$dir/.gitleaks.sha256.new" "$dir/gitleaks.sha256"
  mv -f "$dir/.gitleaks.pin.sha256.new" "$dir/gitleaks.pin.sha256"
  echo "  installed gitleaks $pin_tag (sha256 $(cat "$dir/gitleaks.sha256"))"
}

step_memsync() {
  echo "memsync:"
  if ! load_pin memsync MEMSYNC; then
    echo "  skipped: pins/memsync.env has no release pinned yet"
    ((${#bootstrap_args[@]} == 0)) || echo "  note: ${#bootstrap_args[@]} bootstrap flag(s) after -- ignored"
    outcome=skipped
    return 0
  fi
  local top="claude-utils-$pin_tag-$os-$arch"
  local asset="$top.tar.gz"
  echo "  $pin_url/$pin_tag/$asset (sha256 $pin_sha)"
  # Flags may carry key commands or paths, so the plan shows how many, not what.
  if ((${#bootstrap_args[@]} == 0)); then
    echo "  then: no bootstrap (nothing after --)"
    # With --yes the note comes after the release has been checked, so a bad release dies first.
    ((yes)) || echo "  $(pause_note "would pause")"
  else
    echo "  then: scripts/bootstrap.sh --prebuilt-dir <unpacked $top> (+${#bootstrap_args[@]} flag(s) after --)"
    # Only the bootstrap replaces the installed one, so only then is it checked.
    guard_downgrade memsync "$HOME/.local/bin/claude-memsync" "${pin_tag#v}" "${pin_tag#v}" '' "^claude-memsync v$version_re\$" version
  fi
  outcome=installed
  ((yes)) || return 0
  workdir
  fetch_verified "$pin_url/$pin_tag/$asset" "$pin_sha" "$tmp/$asset"
  # The release's own SHA256SUMS must agree with the pin: it catches a pin copied wrong.
  fetch "$pin_url/$pin_tag/SHA256SUMS" "$tmp/SHA256SUMS"
  grep -qxF "$pin_sha  $asset" "$tmp/SHA256SUMS" \
    || die "SHA256SUMS for $pin_tag does not list $asset with the pinned sha256"
  safe_extract "$tmp/$asset" "$tmp/memsync"
  local dir="$tmp/memsync/$top" f
  for f in claude-memsync claude-memmerge scripts/bootstrap.sh; do
    [[ -f $dir/$f ]] || die "$asset has no $top/$f"
  done
  # The binary must be the pinned release: bootstrap's own check only wants a version-shaped
  # string, so a mispacked or wrong-tag archive would otherwise install.
  check_version "claude-memsync $pin_tag" "$dir/claude-memsync" version
  # Bootstrap needs flags (a host, the org, a recovery recipient, a token source); with none, it
  # would only fail. Pause instead, so the other steps still run. The pinned release was
  # downloaded and checked above exactly as for a real run.
  if ((${#bootstrap_args[@]} == 0)); then
    echo "  $(pause_note paused)"
    paused+=(memsync)
    outcome=paused
    return 0
  fi
  local rc=0
  # ${a[@]+...}: bash 3.2 (stock macOS) treats an empty array as unbound under set -u.
  bash "$dir/scripts/bootstrap.sh" --prebuilt-dir "$dir" ${bootstrap_args[@]+"${bootstrap_args[@]}"} || rc=$?
  if ((rc == 3)); then
    echo "install.sh: bootstrap paused: it needs a human. Do what it says, then re-run." >&2
    bootstrap_paused=1
    exit 3
  fi
  ((rc == 0)) || die "bootstrap failed (exit $rc)"
  echo "  installed claude-memsync $pin_tag"
}

# Agent CLIs herdr has an integration for: the command to look for on PATH. The integration's
# name is the command without a "-agent" suffix (cursor's CLI is cursor-agent).
agent_clis="claude codex opencode copilot cursor-agent droid qwen kimi pi"

# agent_kinds: print the herdr integration names of the agent CLIs found on PATH, one per line.
agent_kinds() {
  local a
  for a in $agent_clis; do
    if command -v "$a" >/dev/null; then echo "${a%-agent}"; fi
  done
}

# herdr_elsewhere: name every herdr on PATH that is not the installer's, and say which one the
# command `herdr` runs. It reads PATH and link targets only: a found program is never run, and
# nothing is changed. A version is read from a Homebrew Cellar link target and nowhere else.
herdr_removable=0
herdr_elsewhere() {
  local ours="$HOME/.local/bin" rest="$PATH:" seen='' LC_ALL=C
  local dir found target version other again shown mine first='' on_path=0 brewed=0
  # Cut at each colon by hand: word splitting would glob the entries.
  while [[ $rest == *:* ]]; do
    dir=${rest%%:*}
    rest=${rest#*:}
    dir=${dir:-.}
    # Ours holds herdr in PATH order even before the file is there.
    if [[ ${dir%/} == "$ours" || $dir -ef $ours ]]; then
      on_path=1
      first=${first:-$ours/herdr}
      continue
    fi
    found=${dir%/}/herdr
    [[ -f $found && -x $found ]] || continue
    # A link to ours is not another copy; a copy that ours only links to is one.
    if [[ ! -L $ours/herdr && $found -ef $ours/herdr ]]; then
      first=${first:-$ours/herdr}
      continue
    fi
    # One file under two folder names is one copy.
    again=0
    while IFS= read -r other; do
      if [[ -n $other && $found -ef $other ]]; then again=1; fi
    done <<<"$seen"
    ((!again)) || continue
    seen+=$found$'\n'
    first=${first:-$found}
    version=''
    if [[ -L $found ]]; then
      target=$(readlink "$found") || target=''
      if [[ $target == *Cellar/herdr/*/* ]]; then
        brewed=1
        version=${target##*Cellar/herdr/}
        version=${version%%/*}
        [[ $version =~ ^[0-9][A-Za-z0-9._+-]*$ ]] || version=''
      fi
    fi
    # %q: a path is shown, and can be pasted, with its odd characters escaped.
    printf -v shown %q "$found"
    if [[ -n $version ]]; then
      echo "  another herdr found: $shown (version $version, read from its Homebrew link)"
    else
      echo "  another herdr found: $shown (version not read; \`$shown --version\` prints it)"
    fi
  done
  [[ -n $seen ]] || return 0
  printf -v mine %q "$ours/herdr"
  printf -v shown %q "$first"
  if [[ $first == "$ours/herdr" && ! (-f $ours/herdr && -x $ours/herdr) ]]; then
    echo "  note: with this PATH, once installed, the command herdr will run $shown"
  else
    echo "  note: with this PATH the command herdr runs $shown"
  fi
  if [[ $first == "$ours/herdr" ]]; then
    echo "  note: a herdr server already running keeps its build until it is restarted. If yours was started before this build was installed: stopping it ends every session in its panes, so when you can lose them, after this step, run \`herdr server stop\`, then start herdr again"
  else
    printf -v shown %q "${first%/*}"
    echo "  note: to have the command herdr run $mine, put ~/.local/bin before $shown on your PATH. A herdr server already running keeps its build until it is restarted, which ends every session in its panes"
  fi
  # Whether the Homebrew copy could be spared; step_herdr offers that only once it has seen
  # that ours is the pinned build.
  if ((brewed && on_path)); then herdr_removable=1; fi
}

# herdr_integration KIND: run herdr's integration install for KIND, show its output, and keep
# the output in integration_out for the caller.
integration_out=''
herdr_integration() {
  local rc=0
  integration_out=$("$HOME/.local/bin/herdr" integration install "$1" </dev/null 2>&1) || rc=$?
  if [[ -n $integration_out ]]; then printf '  %s\n' "${integration_out//$'\n'/$'\n'  }"; fi
  return "$rc"
}

step_herdr() {
  echo "herdr:"
  if ! load_pin herdr HERDR; then
    echo "  skipped: pins/herdr.env has no release pinned yet"
    outcome=skipped
    return 0
  fi
  local triple
  case $os-$arch in
    linux-amd64) triple=x86_64-unknown-linux-musl ;;
    linux-arm64) triple=aarch64-unknown-linux-musl ;;
    darwin-amd64) triple=x86_64-apple-darwin ;;
    darwin-arm64) triple=aarch64-apple-darwin ;;
  esac
  local asset="herdr-$pin_tag-$triple.tar.gz" bin="$HOME/.local/bin" kinds
  kinds=$(agent_kinds | tr '\n' ' ')
  echo "  $pin_url/$pin_tag/$asset (sha256 $pin_sha, checked against $asset.sha256) -> $bin/herdr"
  echo "  then: herdr integration install <agent> for each agent CLI on PATH (now: ${kinds:-none})"
  herdr_elsewhere
  outcome=installed
  # The base version a fork build prints: HERDR_VERSION, else the tag without its pre-release part.
  local base=${pin_tag#v}
  base=${pin_version:-${base%%-*}}
  guard_downgrade herdr "$bin/herdr" "${pin_tag#v}" "$base" '' "^herdr $version_re\$" --version
  # herdr's version line can be the same for two builds, so the record holds the pin's sha256 too.
  local share="$HOME/.local/share/crewkit" have=0 got
  if installed_is_pinned "$bin/herdr" "${pin_version:-${pin_tag#v}}" "$share/herdr.sha256" "$pin_sha"; then
    echo "  herdr $pin_tag is installed already: nothing to download"
    # Only here is ~/.local/bin/herdr known to be a plain file that works and is the pinned one.
    if ((herdr_removable)); then
      echo "  note: to remove the Homebrew copy, if nothing else needs it: \`brew uninstall herdr\` (\`brew unlink herdr\` only takes it off the PATH); the installer removes nothing"
    fi
    # The record names the build, so it is not unknown.
    have=1 outcome=current unknown_build=0
  fi
  local build_note="  note: the installed herdr is $installed, the pin's base version; it prints no build number, so the build number cannot be compared and this step might go back a build"
  # A dry run has no download to compare the files with.
  if ((!yes && unknown_build)); then echo "$build_note"; fi
  ((yes)) || return 0
  # Before anything is downloaded: the claude integration is guarded with jq.
  if [[ $kinds == *claude* ]]; then need_jq "the herdr step needs it to check that the claude integration keeps your settings.json hooks"; fi
  if ((have)); then
    chmod 0755 "$bin/herdr"
  else
    workdir
    fetch_verified "$pin_url/$pin_tag/$asset" "$pin_sha" "$tmp/$asset"
    # The release's own .sha256 file must agree with the pin: it catches a pin copied wrong.
    fetch "$pin_url/$pin_tag/$asset.sha256" "$tmp/$asset.sha256"
    grep -qxF "$pin_sha  $asset" "$tmp/$asset.sha256" \
      || die "$asset.sha256 for $pin_tag does not list $asset with the pinned sha256"
    safe_extract "$tmp/$asset" "$tmp/herdr"
    [[ -f $tmp/herdr/herdr && ! -L $tmp/herdr/herdr ]] || die "$asset has no herdr binary"
    # The binary itself must say it is the pinned release before it replaces anything. The fork's
    # binary prints its base version (HERDR_VERSION), not the tag, and upstream prints the same
    # line: until fork issue 20 is fixed the pinned tarball sha256 is the real identity check,
    # not this line. Drop HERDR_VERSION from the pin with the first pin after the fix.
    check_version "herdr ${pin_version:-${pin_tag#v}}" "$tmp/herdr/herdr" --version
    mkdir -p "$bin"
    install -m 0755 "$tmp/herdr/herdr" "$bin/.herdr.new"
    if ((unknown_build)) && ! cmp -s "$tmp/herdr/herdr" "$bin/herdr"; then echo "$build_note"; fi
    got=$(sha256 "$bin/.herdr.new")
    (umask 022; mkdir -p "$share")
    printf '%s %s\n' "$got" "$pin_sha" > "$share/.herdr.sha256.new"
    mv -f "$bin/.herdr.new" "$bin/herdr"
    mv -f "$share/.herdr.sha256.new" "$share/herdr.sha256"
    echo "  installed herdr $pin_tag"
  fi
  # The integrations run either way: an agent CLI may have been added since herdr was installed.
  local kind found=0 rc
  for kind in $kinds; do
    found=1
    rc=0
    # herdr edits the agent's own settings; for claude that is settings.json, whose other
    # hooks must survive.
    if [[ $kind == claude ]]; then
      guard_hooks "$HOME/.claude/settings.json" "herdr integration install claude" herdr_integration claude || rc=$?
    else
      herdr_integration "$kind" || rc=$?
    fi
    if ((rc == 0)); then
      echo "  herdr integration for $kind installed"
    elif [[ $integration_out == *"directory not found at "* ]]; then
      # An agent that is installed but has never run has no config directory yet, and herdr
      # says so: a note, since the step's job (herdr itself) is done.
      echo "  note: herdr integration install $kind failed (run $kind once, then re-run this step)"
    else
      die "herdr integration install $kind failed (exit $rc)"
    fi
  done
  ((found)) || echo "  no agent CLI on PATH: no herdr integration installed (herdr integration install <agent> adds one later)"
}

step_rtk() {
  echo "rtk:"
  if ! load_pin rtk RTK; then
    echo "  skipped: pins/rtk.env has no release pinned yet"
    outcome=skipped
    return 0
  fi
  local triple
  case $os-$arch in
    linux-amd64) triple=x86_64-unknown-linux-musl ;;
    linux-arm64) triple=aarch64-unknown-linux-gnu ;;
    darwin-amd64) triple=x86_64-apple-darwin ;;
    darwin-arm64) triple=aarch64-apple-darwin ;;
  esac
  local asset="rtk-$triple.tar.gz" bin="$HOME/.local/bin"
  local settings="$HOME/.claude/settings.json"
  echo "  $pin_url/$pin_tag/$asset (sha256 $pin_sha) -> $bin/rtk"
  echo "  then: rtk init -g --auto-patch (skipped when its hook and @RTK.md are already set up)"
  outcome=installed
  guard_downgrade rtk "$bin/rtk" "${pin_tag#v}" "${pin_tag#v}" '' "^rtk $version_re\$" --version
  # Read before anything changes: a dry run needs it too, to say whether rtk init would run.
  local set_up=0
  if [[ -f $settings ]] && jq -e "$hook_commands | index(\"rtk hook claude\") != null" "$settings" >/dev/null 2>&1 \
    && grep -qxF '@RTK.md' "$HOME/.claude/CLAUDE.md" 2>/dev/null; then
    set_up=1
  fi
  # A replaced rtk can report the pinned version, so the record says which file was installed.
  local share="$HOME/.local/share/crewkit" have=0 got
  if installed_is_pinned "$bin/rtk" "${pin_tag#v}" "$share/rtk.sha256" "$pin_sha"; then
    echo "  rtk $pin_tag is installed already: nothing to download"
    have=1
    if ((set_up)); then outcome=current; fi
  fi
  ((yes)) || return 0
  need_jq "the rtk step needs it to check that rtk init keeps your settings.json hooks"
  if ((have)); then
    chmod 0755 "$bin/rtk"
  else
    workdir
    fetch_verified "$pin_url/$pin_tag/$asset" "$pin_sha" "$tmp/$asset"
    # The release's own checksums.txt must agree with the pin: it catches a pin copied wrong.
    fetch "$pin_url/$pin_tag/checksums.txt" "$tmp/rtk-checksums.txt"
    grep -qxF "$pin_sha  $asset" "$tmp/rtk-checksums.txt" \
      || die "checksums.txt for $pin_tag does not list $asset with the pinned sha256"
    safe_extract "$tmp/$asset" "$tmp/rtk"
    [[ -f $tmp/rtk/rtk ]] || die "$asset has no rtk binary"
    check_version "rtk ${pin_tag#v}" "$tmp/rtk/rtk" --version
    mkdir -p "$bin"
    install -m 0755 "$tmp/rtk/rtk" "$bin/.rtk.new"
    got=$(sha256 "$bin/.rtk.new")
    (umask 022; mkdir -p "$share")
    printf '%s %s\n' "$got" "$pin_sha" > "$share/.rtk.sha256.new"
    mv -f "$bin/.rtk.new" "$bin/rtk"
    mv -f "$share/.rtk.sha256.new" "$share/rtk.sha256"
    echo "  installed rtk $pin_tag"
  fi
  if ((set_up)); then
    echo "  rtk's hook and @RTK.md are already set up"
    return 0
  fi
  # rtk init edits settings.json in place: every other hook there must survive it.
  local rc=0
  guard_hooks "$settings" "rtk init -g" "$bin/rtk" init -g --auto-patch </dev/null || rc=$?
  ((rc == 0)) || die "rtk init -g failed (exit $rc)"
  echo "  rtk init -g done: your other hooks are intact"
}

step_plugins() {
  echo "plugins:"
  if ! command -v claude >/dev/null; then
    echo "  skipped: claude (Claude Code) is not on PATH; install it, then re-run with --only plugins"
    outcome=skipped
    return 0
  fi
  # Each claude call costs about half a second, so with --yes ask once what is already there
  # (two read-only calls) and skip it: a no-op re-run adds and installs nothing. A dry run
  # makes no claude calls at all, so it stays fast.
  local markets='' plugins='' p changed=0
  if ((yes)); then
    markets=$(claude plugin marketplace list --json 2>/dev/null || true)
    plugins=$(claude plugin list --json 2>/dev/null || true)
  else
    echo "  (each of these is skipped if already added or installed)"
  fi
  if grep -Eq '"name": *"crewkit"' <<<"$markets"; then
    echo "  marketplace crewkit already added"
  else
    run claude plugin marketplace add "$here"
    changed=1
  fi
  for p in crew-nodes agent-practice memory-notices; do
    if grep -Eq "\"id\": *\"$p@crewkit\"" <<<"$plugins"; then
      echo "  $p@crewkit already installed"
    else
      run claude plugin install "$p@crewkit"
      changed=1
    fi
  done
  local rules="$HOME/.claude/rules/agent-practice.md"
  local fragment="$here/plugins/agent-practice/rules/CLAUDE-fragment.md"
  if cmp -s "$fragment" "$rules" 2>/dev/null; then
    echo "  rules fragment already current"
    # A dry run plans every step it does not skip, so only a real run that added nothing is current.
    if ((yes && !changed)); then outcome=current; else outcome=installed; fi
    return 0
  fi
  run mkdir -p "$(dirname "$rules")"
  if [[ -f $rules ]]; then
    # Never overwrite an earlier backup: .bak, then .bak.1, .bak.2, ...
    local bak="$rules.bak" n=0
    while [[ -e $bak ]]; do n=$((n + 1)); bak="$rules.bak.$n"; done
    run cp "$rules" "$bak"
  fi
  run cp "$fragment" "$rules"
  outcome=installed
}

# need_bash44: die unless the bash that bin/crewkit will run under (its `#!/usr/bin/env bash`
# takes the first bash on PATH) is 4.4 or newer. The probe asks that bash itself, so it does not
# matter which bash is running this script (stock macOS has 3.2).
need_bash44() {
  local v='' bash_path found='no usable bash' prefix c hv
  local homebrew=()
  bash_path=$(command -v bash) || bash_path=''
  if [[ -n $bash_path ]]; then
    v=$(bash_version "$bash_path") || v=''
  fi
  if bash44_ok "$v"; then return 0; fi
  [[ -z $v ]] || found="bash $v at $bash_path"
  # Homebrew's bash: where `brew --prefix` says when brew is on PATH, else its two usual homes.
  if command -v brew >/dev/null; then
    prefix=$(brew --prefix 2>/dev/null) || prefix=''
    [[ -z $prefix ]] || homebrew=("$prefix/bin/bash")
  else
    homebrew=(/opt/homebrew/bin/bash /usr/local/bin/bash)
  fi
  for c in ${homebrew[@]+"${homebrew[@]}"}; do
    [[ -x $c ]] || continue
    hv=$(bash_version "$c") || hv=''
    if bash44_ok "$hv"; then
      die "the cli step needs bash 4.4 or newer first on PATH (found $found); nothing was linked. Homebrew's bash $hv is at $c: put ${c%/*} first on PATH, then re-run with --only cli"
    fi
  done
  die "the cli step needs bash 4.4 or newer first on PATH (found $found); nothing was linked. On macOS: brew install bash, and put it first on PATH, then re-run with --only cli"
}

# bash_version BASH: print the MAJOR.MINOR the bash at BASH reports, asked of that bash itself
# (BASH_ENV is cleared: a startup file's output would corrupt the answer).
bash_version() {
  env -u BASH_ENV "$1" -c "echo \"\${BASH_VERSINFO[0]}.\${BASH_VERSINFO[1]}\"" 2>/dev/null
}

# bash44_ok VERSION: succeed when VERSION is MAJOR.MINOR and at least 4.4.
bash44_ok() {
  [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  ((10#${BASH_REMATCH[1]} > 4)) || { ((10#${BASH_REMATCH[1]} == 4)) && ((10#${BASH_REMATCH[2]} >= 4)); }
}

step_cli() {
  echo "cli:"
  local src="$here/bin/crewkit" dest="$HOME/.local/bin/crewkit"
  [[ -f $src && -x $src ]] || die "$src is missing or not executable"
  need_bash44
  if [[ -L $dest && $(readlink "$dest") == "$src" ]]; then
    echo "  $dest already links to $src"
    outcome=current
    return 0
  fi
  # Only our own link is ever accepted, and nothing is ever replaced: anything else at $dest stays.
  if [[ -e $dest || -L $dest ]]; then
    die "$dest exists and is not a link to $src: not replacing it (move it away, then re-run with --only cli)"
  fi
  run mkdir -p "$HOME/.local/bin"
  run ln -s "$src" "$dest"
  case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) echo "  note: $HOME/.local/bin is not on your PATH; add it to run crewkit by name" ;;
  esac
  outcome=installed
}

started=1
detect_target
((yes)) || echo "Dry run for $os/$arch: nothing is changed. Re-run with --yes to apply."
for s in "${steps[@]}"; do
  current=$s
  outcome=''
  "step_$s"
  # One line on purpose: kcov then counts it on every step, and the coverage
  # ratchet relies on that, so don't split it into separate arms.
  case $outcome in installed | current | skipped | paused) ;; *) die "the $s step reported no outcome" ;; esac
  case $outcome in
    installed) installed_steps+=("$s") ;;
    current) current_steps+=("$s") ;;
    skipped) skipped_steps+=("$s") ;;
  esac
done
current=''
if ((${#bootstrap_args[@]})) && [[ " ${steps[*]} " != *" memsync "* ]]; then
  echo "note: ${#bootstrap_args[@]} flag(s) after -- ignored: the memsync step wasn't run"
fi
if ((${#paused[@]})); then
  echo "install.sh: paused at the ${paused[*]} step: it needs bootstrap flags. Any other steps ran; finish with: $self --yes --only ${paused[0]} -- <bootstrap flags>" >&2
  exit 3
fi
