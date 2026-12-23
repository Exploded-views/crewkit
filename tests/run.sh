#!/usr/bin/env bash
# run.sh: run the bats suite with the pinned bats-core. Extra arguments go to bats; given any
# existing *.bats file, bats runs those files only, otherwise the whole tests directory.
#
#   tests/run.sh --shard K/N [bats args]   run only shard K of N of tests/*.bats, split by measured
#                                          file time (tools/bats-shards.py) plus the extra seconds of
#                                          the hosted tests job (tests/shard-extra.json: the unit tests
#                                          and performance budgets that its shard 1 also runs); exit 64
#                                          on a bad K/N. This script itself runs no unit tests, and
#                                          only the hosted job shards it. A shard whose extra is
#                                          longer than an even share gets no bats files; run.sh
#                                          then runs nothing and exits 0, but only for a shard that
#                                          has a row in the extra table (any other empty shard is
#                                          exit 64).
set -euo pipefail
root=$(git rev-parse --show-toplevel)
args=() shard=""
while (($#)); do
  if [[ $1 == --shard ]]; then
    [[ $# -ge 2 ]] || { echo "run.sh: --shard needs K/N" >&2; exit 64; }
    shard=$2
    shift 2
  else
    args+=("$1")
    shift
  fi
done
shard_files=()
if [[ -n $shard ]]; then
  # The hosted tests job also runs the Python unit tests and the performance budgets in shard 1:
  # that time is the tests row of tests/shard-extra.json, and the split counts it.
  extra=$(python3 -I "$root/tools/bats-shards.py" --root "$root" extra tests) || exit $?
  extra_args=()
  while IFS= read -r e; do [[ -z $e ]] || extra_args+=(--extra "$e"); done <<<"$extra"
  planned=$(python3 -I "$root/tools/bats-shards.py" --root "$root" files "$shard" ${extra_args[@]+"${extra_args[@]}"}) || exit $?
  while IFS= read -r f; do [[ -z $f ]] || shard_files+=("$root/tests/$f"); done <<<"$planned"
  if ((${#shard_files[@]} == 0)); then
    # A shard whose extra work is longer than an even share of the bats files gets none of them: that
    # is the split working, and the shard's job is the extra work. Without an extra it is a mistake.
    [[ $'\n'$extra == *$'\n'"$((10#${shard%%/*}))="* ]] || { echo "run.sh: shard $shard has no bats files" >&2; exit 64; }
    echo "run.sh: shard $shard has no bats files, so nothing is run (skipped): its time is the extra work counted for it (tests/shard-extra.json)"
    exit 0
  fi
fi
umask 022 # a caller's 0002 makes permission-sensitive tests fail
bats=$("$root/tools/get-bats.sh")
target=("$root/tests")
for a in ${args[@]+"${args[@]}"}; do
  [[ $a == *.bats && -f $a ]] && target=()
done
if ((${#shard_files[@]})); then
  exec "$bats" ${args[@]+"${args[@]}"} "${shard_files[@]}"
fi
exec "$bats" ${args[@]+"${args[@]}"} ${target[@]+"${target[@]}"}
