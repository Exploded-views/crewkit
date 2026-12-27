#!/usr/bin/env bash
# install-live.sh: replace a script that may be running with a reviewed copy, safely.
#
# Usage: tools/install-live.sh REVIEWED LIVE SHA256      (also --help)
#   REVIEWED  the reviewed copy, a regular file
#   LIVE      the script to replace, a regular file that is already there
#   SHA256    the sha256 of the reviewed bytes, 64 lowercase hex characters
#
# Why not cp: it writes into the live file, so a shell that is running it reads new bytes halfway
# through. A rename over the name leaves the old file to whoever has it open.
#
# What it does, in this order:
#   1. takes a lock on LIVE's folder (flock on the folder itself, so no lock file is left behind);
#   2. copies LIVE to the archive folder as NAME.pre-<UTC stamp>-<first 12 of its sha256> and checks
#      the copy's hash;
#   3. copies REVIEWED to a temp file in LIVE's folder, gives it LIVE's mode and checks its hash;
#   4. checks that LIVE is still the file it archived, renames the temp file over LIVE and checks the
#      hash once more.
# It refuses on any mismatch. It never makes a folder. A refusal leaves LIVE as it was and leaves no
# temp file; one after step 2 leaves the archived copy, which is complete and harmless.
#
# Settings, from the environment:
#   INSTALL_LIVE_ARCHIVE    the existing folder for old copies, an absolute path. There is no default:
#                           without one the tool refuses.
#   INSTALL_LIVE_LOCK_WAIT  whole seconds to wait for the lock, default 30
#
# Limits: it stops mistakes, not somebody who changes the folders while it runs. Only the name LIVE
# gets the new file: a hard link keeps the old one, and a symlink is refused. Somebody who writes to
# LIVE between the last check and the rename loses that write. The new file belongs to whoever runs
# the tool, with LIVE's permission bits only: no ACL or extended attribute is carried over, and a system
# may drop setuid, setgid or sticky. Nothing is synced to the disk, so after a power loss some file
# systems could show an empty LIVE. A KILL can leave a temp file, .NAME.install-live.XXXXXX beside LIVE
# or .NAME.pre.XXXXXX in the archive; a file under its full archive name is always complete. The archive
# folder has to allow hard links. It does not replace a stricter tool of your own, such as one that
# refuses protected folders or undoes a bad install.
#
# Needs flock (docs/install.md) and sha256sum or shasum.
#
# Exit codes (docs/exit-codes.md): 0 installed; 1 a step failed; 64 usage; 65 refused: a hash, a file
# or a folder is not what it should be; 74 the rename was done, or may have been, and something failed
# after it: look at LIVE; 75 another install holds the lock, or made an archive file of the same name in this
# second; 78 the setting is missing or wrong, or a needed command is missing; 128+N stopped by signal N.
# After 1, 64, 65, 75 and 78 LIVE was not replaced, nor after HUP, INT and TERM (129, 130, 143). The code
# says so by itself, also when no message could be written. After another signal, such as KILL (137),
# LIVE is either the whole old file or the whole new one: compare its sha256.
set -euo pipefail
trap '' PIPE   # a closed pipe is an error of printf, not the end without a code of ours

die() { local rc=$1; shift; printf 'install-live: %s\n' "$*" >&2 || true; exit "$rc"; }

usage='usage: install-live.sh REVIEWED LIVE SHA256'
if [ "${1:-}" = --help ]; then printf '%s\n' "$usage"; exit 0; fi
[ $# -eq 3 ] || die 64 "$usage"
rev=$1 live=$2 want=$3
[[ $want =~ ^[0-9a-f]{64}$ ]] || die 64 "SHA256 must be 64 lowercase hex characters"

# sha FILE: its sha256. Read from stdin, so that a strange file name can't change the output.
if command -v sha256sum > /dev/null 2>&1; then sha() { local o; o=$(sha256sum < "$1") && printf '%s\n' "${o%% *}"; }
elif command -v shasum > /dev/null 2>&1; then sha() { local o; o=$(shasum -a 256 < "$1") && printf '%s\n' "${o%% *}"; }
else die 78 "sha256sum or shasum is required"; fi
mode_of() { stat -c %a "$1" 2> /dev/null || stat -f %Lp "$1"; }
command -v flock > /dev/null 2>&1 || die 78 "flock is required (util-linux flock, or brew install flock)"

arch=${INSTALL_LIVE_ARCHIVE:-}
[ -n "$arch" ] || die 78 "INSTALL_LIVE_ARCHIVE is not set: name the folder for old copies"
case $arch in /*) ;; *) die 78 "INSTALL_LIVE_ARCHIVE must be an absolute path: $arch" ;; esac
[ -d "$arch" ] || die 78 "the archive folder does not exist: $arch"
wait=${INSTALL_LIVE_LOCK_WAIT:-30}
[[ $wait =~ ^[0-9]{1,6}$ ]] || die 78 "INSTALL_LIVE_LOCK_WAIT must be a whole number of seconds"

# plain_file WHAT PATH: PATH is a regular file and no symlink
plain_file() {
  [ ! -L "$2" ] || die 65 "$1 is a symlink: $2"
  [ -e "$2" ] || die 65 "$1 does not exist: $2"
  [ -f "$2" ] || die 65 "$1 is not a regular file: $2"
}
# a relative path gets ./ in front, so that one with a leading - is no option and - is no stdin
case $rev in /*) ;; *) rev=./$rev ;; esac
case $live in /*) ;; *) live=./$live ;; esac
plain_file "the reviewed copy" "$rev"
plain_file "the live path" "$live"
dir=${live%/*}/ name=${live##*/}
[ ! "$rev" -ef "$live" ] || die 65 "the reviewed copy and the live path are the same file"
[ "$(sha "$rev")" = "$want" ] || die 65 "the reviewed copy does not have the expected sha256"

exec 9< "$dir" || die 1 "cannot open the folder of $live"
rc=0
flock -x -w "$wait" 9 || rc=$?
# flock ends with 1 when the time is up
[ "$rc" != 1 ] || die 75 "another install holds the lock on the folder of $live (waited ${wait}s)"
[ "$rc" = 0 ] || die 1 "cannot lock the folder of $live (flock exit $rc)"

# what an early end removes: the two temp files
tmp='' part=''
trap '[ -z "$tmp" ] || rm -f -- "$tmp"; [ -z "$part" ] || rm -f -- "$part"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

old=$(sha "$live") || die 1 "cannot read $live"
mode=$(mode_of "$live") || die 1 "cannot read the mode of $live"
kept=$arch/$name.pre-$(date -u +%Y%m%dT%H%M%SZ)-${old:0:12}
part=$(mktemp "$arch/.$name.pre.XXXXXX") || die 1 "cannot make a temp file in the archive folder: $arch"
cp -p -- "$live" "$part" || die 1 "cannot copy the old file to the archive: $arch"
[ "$(sha "$part")" = "$old" ] || die 65 "the archived copy differs from the live file, or cannot be read"
# The full name comes last, as a second name (ln) of the checked copy: it is never on a cut-off file, and
# ln writes over nothing. The first name goes at the end.
if [ -d "$kept" ] || ! ln -- "$part" "$kept" 2> /dev/null; then
  if [ -e "$kept" ] || [ -L "$kept" ]; then die 75 "an archive file of this second is there already, try again: $kept"; fi
  die 1 "cannot make the archive file: $kept"
fi

tmp=$(mktemp "$dir.$name.install-live.XXXXXX") || die 1 "cannot make a temp file beside $live"
cat -- "$rev" > "$tmp" || die 1 "cannot write the temp file beside $live"
chmod "$mode" "$tmp" || die 1 "cannot set the mode of the temp file beside $live"
[ "$(sha "$tmp")" = "$want" ] || die 65 "the temp file does not have the expected sha256"

plain_file "the live path" "$live"
[ "$(sha "$live")" = "$old" ] || die 65 "the live file changed during the install: $live"
# from here on these signals change nothing: the exit code must say what stands at LIVE. What stands
# there is looked at, whatever mv says.
trap '' HUP INT TERM
rc=0
mv -f -- "$tmp" "$live" || rc=$?
now=''
if [ ! -L "$live" ] && [ -f "$live" ]; then
  now=$(sha "$live") || die 74 "cannot read $live after the rename: compare its sha256; the old file is in $kept"
fi
[ "$rc" = 0 ] || [ "$now" != "$old" ] || die 1 "the rename over $live failed; the old file is still there"
[ "$now" = "$want" ] || die 74 "$live does not hold the reviewed bytes now; the old file is in $kept"
[ "$rc" = 0 ] || die 74 "$live was replaced, though the rename reported a failure; the old file is in $kept"
printf 'install-live: installed %s (%s, mode %s); the old file is in %s\n' "$live" "${want:0:12}" "$mode" "$kept" ||
  die 74 "$live was replaced, but the line that says so could not be written; the old file is in $kept"
