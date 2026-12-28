#!/usr/bin/env bash
# downgrade-cases.sh: dry-run install.sh's rtk step with a fake installed rtk, four ways.
#
# It proves that the downgrade check accepts an older version, refuses a newer one, waits for a
# slow one, and gives up on one that hangs and stops it. CI runs it under bash 3.2, the
# /bin/bash of every Mac: the check reads `jobs -rp` in a command substitution, and a dry run
# with nothing installed never gets there. Dry runs only: no download, no network.
#
# Usage: bash tools/downgrade-cases.sh MAJOR.MINOR   (the version of the bash that runs it)
# Exit: 0 all four passed; 1 a case failed, another bash, or no pinned version; 2 usage.
set -euo pipefail

if [[ $# -ne 1 || ! $1 =~ ^[0-9]+\.[0-9]+$ ]]; then
  echo "usage: bash tools/downgrade-cases.sh MAJOR.MINOR" >&2
  exit 2
fi
running="${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}"
if [[ $running != "$1" ]]; then
  echo "downgrade-cases: this is bash $running, not the bash $1 asked for" >&2
  exit 1
fi
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# Read as text, never sourced.
pin=$(sed -n 's/^RTK_TAG=v//p' "$root/pins/rtk.env")
if [[ ! $pin =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
  echo "downgrade-cases: no RTK_TAG=vMAJOR.MINOR.PATCH line in pins/rtk.env" >&2
  exit 1
fi
newer="$((${pin%%.*} + 1)).0.0"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0

note() { why="${why:+$why; }$1"; }
# The number check keeps a bad pid file from ever reaching kill.
asked() { [[ $pid =~ ^[0-9]+$ ]] && ((pid > 1)); }
want_exit() { [[ $rc -eq $1 ]] || note "exit $rc, want $1"; }
want_text() { [[ $out == *"$1"* ]] || note "no '$1' in the output"; }

# ask CASE BODY: dry-run the installer with a fake rtk that records its pid, then runs BODY.
ask() {
  local home="$work/$1"
  mkdir -p "$home/.local/bin"
  # shellcheck disable=SC2016  # $$ is for the fake to expand.
  printf '#!/bin/sh\necho $$ >"%s"\n%s\n' "$home.pid" "$2" >"$home/.local/bin/rtk"
  chmod +x "$home/.local/bin/rtk"
  rc=0 why=''
  SECONDS=0
  HOME="$home" "$BASH" "$root/install.sh" --only rtk </dev/null >"$home.out" 2>&1 || rc=$?
  took=$SECONDS
  out=$(cat "$home.out")
  pid=$(cat "$home.pid" 2>/dev/null) || pid=''
  asked || note "the fake rtk was never asked"
}

verdict() {
  if [[ -z $why ]]; then
    echo "ok: $1"
    return 0
  fi
  echo "FAIL: $1: $why"
  sed 's/^/    /' "$work/$1.out"
  failed=1
}

ask older "echo 'rtk 0.0.0'"
want_exit 0
verdict older

ask newer "echo 'rtk $newer'"
want_exit 1
want_text "the installed rtk is $newer, newer than the pinned $pin"
want_text --allow-downgrade
verdict newer

ask slow "sleep 1; echo 'rtk 0.0.0'"
want_exit 0
verdict slow

ask hangs "exec sleep 20"
want_exit 1
((took < 15)) || note "took ${took} s, want under 15"
want_text "can't be read"
# Signal 0 only asks whether the fake is there; nothing is ever sent to it.
if asked && kill -0 "$pid" 2>/dev/null; then note "the fake rtk is still running"; fi
verdict hangs

((failed == 0)) || exit 1
echo "downgrade cases: all 4 passed under bash $running"
