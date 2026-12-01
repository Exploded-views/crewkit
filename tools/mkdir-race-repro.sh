#!/usr/bin/env bash
# Diagnostic (this branch never lands): does mkdir(2) exclusivity hold on this runner?
# Identifies every mkdir variant, then races N concurrent calls on one path, R rounds each.
# No crewkit code is involved. Always exits 0: it is a report.
# Usage: tools/mkdir-race-repro.sh --base DIR [--rounds R]
set -u

base=""
rounds=2000
n=12
while [ $# -gt 0 ]; do
  case "$1" in
    --base) base="${2:-}"; shift 2 ;;
    --rounds) rounds="${2:-}"; shift 2 ;;
    *) echo "usage: $0 --base DIR [--rounds R]"; exit 0 ;;
  esac
done
if [ -z "$base" ]; then
  echo "usage: $0 --base DIR [--rounds R]"
  exit 0
fi

echo "== identify ($(date -u +%H:%M:%S))"
echo "ImageOS=${ImageOS:-unset} ImageVersion=${ImageVersion:-unset}"
uname -a
grep '^PRETTY_NAME=' /etc/os-release 2>/dev/null || echo "no /etc/os-release"
pm=$(command -v mkdir || true)
echo "command -v mkdir: $pm"
target=""
if [ -n "$pm" ]; then
  target=$(readlink -f "$pm")
  echo "readlink -f: $target"
  mkdir --version 2>&1
  ls -l "$pm" "$target"
fi
for f in /usr/bin/gnumkdir /usr/lib/cargo/bin/coreutils/mkdir; do
  if [ -e "$f" ]; then echo "exists: $f"; else echo "absent: $f"; fi
done
if command -v dpkg >/dev/null 2>&1; then
  dpkg -S "$pm" 2>&1 | head -2
  dpkg -S "$target" 2>&1 | head -2
fi

# Candidates: label and what to run. PY is the direct mkdir(2) control.
labels=("syscall-python")
cmds=("PY")
if [ -n "$pm" ]; then labels+=("path-mkdir"); cmds+=("$pm"); fi
if [ -n "$target" ]; then labels+=("readlink-target"); cmds+=("$target"); fi
for f in /usr/bin/gnumkdir /usr/lib/cargo/bin/coreutils/mkdir; do
  if [ -x "$f" ]; then labels+=("$(basename "$(dirname "$f")")/$(basename "$f")"); cmds+=("$f"); fi
done

# One call: the candidate command (or the direct syscall) on one path.
call() {
  if [ "$1" = PY ]; then
    python3 -c 'import os,sys; os.mkdir(sys.argv[1])' "$2"
  else
    "$1" "$2"
  fi
}

echo "== race ($(date -u +%H:%M:%S)): base=$base rounds=$rounds callers=$n"
for idx in "${!labels[@]}"; do
  label=${labels[$idx]}
  cmd=${cmds[$idx]}
  safe=${label//\//_}
  multi=0
  i=0
  while [ "$i" -lt "$rounds" ]; do
    parent="$base/$safe/r$i"
    mkdir -p "$parent" || { echo "cannot create $parent"; break; }
    j=0
    while [ "$j" -lt "$n" ]; do
      (
        call "$cmd" "$parent/x.reap" >/dev/null 2>&1
        echo "$?" > "$parent/rc.$j"
      ) &
      j=$((j + 1))
    done
    wait
    zeros=$(cat "$parent"/rc.* | grep -cx 0)
    if [ "$zeros" -gt 1 ]; then
      multi=$((multi + 1))
      if [ "$multi" -le 3 ]; then echo "  round $i: $zeros callers returned 0 ($(stat -c %i "$parent/x.reap" 2>/dev/null))"; fi
    fi
    i=$((i + 1))
  done
  echo "$label: rounds=$rounds multi_success=$multi"
  rm -rf "${base:?}/$safe"
done
echo "== done ($(date -u +%H:%M:%S))"
exit 0
