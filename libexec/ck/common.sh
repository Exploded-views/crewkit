# common.sh: what every crewkit verb shares. Source it after lib/settings.sh:
#
#   source "$CK_ROOT/lib/settings.sh"
#   source "$CK_ROOT/libexec/ck/common.sh"
#
# It sets no shell options and changes no directory. Sourcing it under bash older than 4.4 exits
# 78 first, before anything below is parsed (bash reads a sourced file one command at a time).
#
#   ck_bash_ok MAJOR MINOR      exit 78 below bash 4.4
#   ck_die CODE MSG...          "crewkit: MSG" on stderr, exit CODE
#   CK_YES                      1 when the verb got --yes (each verb sets it); anything else is a dry run
#   ck_run CMD...               print CMD, indented, and run it only when CK_YES=1
#   ck_new_id PREFIX            PREFIX- plus 10 random characters of [a-z2-7]
#   ck_now / ck_iso EPOCH       epoch seconds ($CK_NOW overrides, for tests) / YYYY-MM-DDTHH:MM:SSZ
#   ck_age SECONDS              0s, 59s, 1m, 2h, 2d
#   ck_sq STRING                POSIX single-quoted
#   ck_state_dir                the state_dir setting, ~ expanded, created mode 700, printed
#   ck_lock NAME / ck_unlock NAME   an flock lock under <state_dir>/locks (NAME.flock, held on a
#                               descriptor, released by the kernel when its holder dies); waits
#                               lock_wait_seconds (30), then exit 75; needs flock (78 without)
#   ck_name_ok NAME             a codename: ^[a-z][a-z0-9-]{0,31}$
#   ck_label_ok KEY=VALUE       a herdr token: dot-free key, plain value
#   CK_PUSH_GATE_REL            the push gate's script, relative to the tree (CK_ROOT)
#   ck_owner_step TEXT / ck_owner_steps_done   collect owner-only steps; the second prints them
#                               and returns 3 if there were any (a caller under set -e writes
#                               `|| rc=$?`), else 0
#
# Exit codes are docs/exit-codes.md's.

ck_bash_ok() {
  local major=${1:-0} minor=${2:-0}
  minor=${minor%%.*}
  case $major$minor in
    ''|*[!0123456789]*) major=0 minor=0 ;;
  esac
  if ((major < 4 || (major == 4 && minor < 4))); then
    echo "crewkit: needs bash 4.4 or newer (this is bash $1.$2). On macOS: brew install bash, and put it first on PATH." >&2
    exit 78
  fi
}
# CK_BASH_VERSION (MAJOR.MINOR, tests only) can only make the check stricter: it counts only when
# it names a version older than the running bash.
ck_vmaj=${BASH_VERSINFO[0]:-0} ck_vmin=${BASH_VERSINFO[1]:-0}
ck_re='^([0-9]{1,3})\.([0-9]{1,3})$'
if [[ ${CK_BASH_VERSION-} =~ $ck_re ]]; then
  if ((10#${BASH_REMATCH[1]} < ck_vmaj || (10#${BASH_REMATCH[1]} == ck_vmaj && 10#${BASH_REMATCH[2]} < ck_vmin))); then
    ck_vmaj=$((10#${BASH_REMATCH[1]})) ck_vmin=$((10#${BASH_REMATCH[2]}))
  fi
fi
ck_bash_ok "$ck_vmaj" "$ck_vmin"
unset ck_vmaj ck_vmin ck_re

ck_die() {
  local code=$1
  shift
  printf 'crewkit: %s\n' "$*" >&2
  exit "$code"
}

# The push gate's script inside the tree. A constant, never taken from the environment.
# shellcheck disable=SC2034  # read by the verbs that source this file
CK_PUSH_GATE_REL=push-gate/push-gate.sh

# Never taken from the environment: a verb sets it to 1 itself, from its own --yes.
CK_YES=0
# ck_run CMD...: print it, and run it only when CK_YES is exactly 1.
ck_run() {
  printf '  %s\n' "$*"
  if [[ ${CK_YES:-0} == 1 ]]; then "$@"; fi
}

# ck_new_id PREFIX: PREFIX- plus 10 characters of [a-z2-7] (base32) from /dev/urandom.
ck_new_id() {
  local s='' tries=0
  while ((${#s} < 10)); do
    ((++tries <= 8)) || ck_die 1 "cannot read random bytes from /dev/urandom"
    s+=$(head -c 64 /dev/urandom | LC_ALL=C tr -dc 'a-z2-7')
  done
  printf '%s-%s\n' "$1" "${s:0:10}"
}

ck_now() { printf '%s\n' "${CK_NOW:-$(date +%s)}"; }

ck_iso() {
  local LC_ALL=C
  [[ ${1-} =~ ^[0-9]+$ ]] || ck_die 64 "not an epoch: ${1-}"
  jq -rn --argjson t "$1" '$t | todate'
}

ck_age() {
  local LC_ALL=C s
  [[ ${1-} =~ ^-?[0-9]+$ ]] || ck_die 64 "not a number of seconds: ${1-}"
  if [[ $1 == -* ]]; then echo 0s; return 0; fi
  s=$((10#$1))
  if ((s <= 0)); then echo 0s
  elif ((s < 60)); then echo "${s}s"
  elif ((s < 3600)); then echo "$((s / 60))m"
  elif ((s < 172800)); then echo "$((s / 3600))h"
  else echo "$((s / 86400))d"
  fi
}

ck_sq() { local q="'\\''"; printf "'%s'" "${1//\'/$q}"; }

ck_state_dir() {
  local d
  d=$(crew_setting state_dir "$HOME/.local/state/crewkit") || ck_die 1 "cannot read the state_dir setting"
  # shellcheck disable=SC2088  # the literal text ~/ is what is matched
  case $d in
    '~') d=$HOME ;;
    '~/'*) d=$HOME/${d#'~/'} ;;
    '~'*) ck_die 78 "state_dir: ~user is not supported: $d" ;;
  esac
  [[ $d == /* ]] || ck_die 78 "state_dir must be an absolute path (or start with ~/): $d"
  # Private only when we create it; an existing directory's mode is the owner's business.
  if [[ ! -d $d ]]; then
    { mkdir -p "$d" && chmod 700 "$d"; } || ck_die 1 "cannot create $d"
  fi
  printf '%s\n' "$d"
}

# What field 22 of /proc/PID/stat looks like, tagged p (see ck_stat_start).
_CK_RE_PSTART='^p[0-9]+$'

# ck_stat_start LINE: field 22 of a /proc/PID/stat line, bare (no method tag). The command name
# (field 2) may hold spaces, parentheses and newlines, so field 22 is counted from the last ")": it
# is the 20th word after it. Fails on a line that is too short or whose field is not a number.
ck_stat_start() {
  local LC_ALL=C s=${1-} rest v
  local -a f
  [[ $s == *')'* ]] || return 1
  rest=${s##*)}
  IFS=$' \t\n' read -r -a f <<<"$rest" || true
  v=${f[19]-}
  [[ p$v =~ $_CK_RE_PSTART ]] || return 1
  printf '%s\n' "$v"
}

# ck_lock NAME: take <state_dir>/locks/NAME.flock, an flock(1) lock on a file we hold open on a
# descriptor bash picks (`exec {fd}>>file`; CK_LOCK_FD[NAME] remembers it).
# The kernel decides who holds it, so exclusivity does not depend on mkdir or ln: on one CI image
# /usr/bin/mkdir was uutils coreutils, whose `mkdir DIR` exited 0 for several racing callers, and
# the old mkdir reap mutex and `ln -s` lock let two holders in. The kernel also drops the lock when
# its holder dies, so there is nothing to reap. The wait is `flock -x -w lock_wait_seconds` (30),
# or `-n` when that is 0; any failure to get it is exit 75, "held by another process". Only the
# short forms both util-linux's and Homebrew's flock take are used: -x, -n, -u and -w with whole
# seconds, on an fd. flock is a declared dependency (docs/install.md); without it: exit 78.
# A child that inherits the descriptor shares the open file description, so closing it in the
# holder would not release the lock: ck_unlock runs `flock -u` first, which releases it for every
# sharer. If a holder crashes while a long-lived child still has the descriptor, the lock stays
# held until that child exits (bash cannot open a descriptor close-on-exec). Call ck_lock and
# ck_unlock in the same shell, not in a subshell: the descriptor belongs to the process that opened it.
# The NAME.lock symlinks, NAME.reap and NAME.lock directories of earlier versions are ignored and
# never touched: an old and a new crewkit do not exclude each other during an upgrade. Anything at
# NAME.flock that exists and is not a regular file (a directory, a symlink, a FIFO that would block the
# open for ever) is refused (78) and never opened. The locks directory is made mode 700 when ck_lock
# creates it. Limit: the check and the open are two steps, so a symlink planted between them by someone
# who can write the locks directory (only you, with mode 700) would be followed.
declare -gA CK_LOCK_FD
# The open and the close are `exec {fd}>>file` and `exec {fd}>&-` with NO redirection around them
# and no fixed fd number: bash saves a descriptor it redirects (a `2>/dev/null` on a group, say) onto
# the first free one from 10 up and closes that copy afterwards, which closed an `exec 10>>file` made
# inside it. A redirection on `exec` itself would also stay in force. So bash picks the descriptor.
ck_lock() {
  local LC_ALL=C name=${1-} dir wait lock fd
  [[ $name =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || ck_die 64 "bad lock name: $name"
  command -v flock >/dev/null 2>&1 || ck_die 78 "flock is required (util-linux flock, or brew install flock)"
  dir=$(ck_state_dir) || exit $?
  dir=$dir/locks
  if [[ ! -d $dir ]]; then
    { mkdir -p "$dir" && chmod 700 "$dir"; } || ck_die 1 "cannot create $dir"
  fi
  wait=$(crew_setting lock_wait_seconds 30) || ck_die 1 "cannot read the lock_wait_seconds setting"
  [[ $wait =~ ^[0-9]+$ ]] || ck_die 78 "lock_wait_seconds must be a whole number: $wait"
  lock=$dir/$name.flock
  if [[ -L $lock || ( -e $lock && ! -f $lock ) ]]; then
    ck_die 78 "$lock is not a regular file, so not a crewkit lock file: remove it once nothing holds it"
  fi
  exec {fd}>>"$lock" || ck_die 1 "cannot open the lock file $lock"
  if ((wait == 0)); then
    flock -x -n "$fd" 2>/dev/null || { exec {fd}>&-; ck_die 75 "lock $name is held by another process ($lock); waited 0s"; }
  else
    flock -x -w "$wait" "$fd" 2>/dev/null || { exec {fd}>&-; ck_die 75 "lock $name is held by another process ($lock); waited ${wait}s"; }
  fi
  CK_LOCK_FD[$name]=$fd
  return 0
}

# ck_unlock NAME: release a lock, only if this process took it (and has not released it).
ck_unlock() {
  local LC_ALL=C fd
  [[ ${1-} =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || ck_die 64 "bad lock name: ${1-}"
  ck_state_dir >/dev/null || exit $?
  fd=${CK_LOCK_FD[$1]-}
  [[ $fd =~ ^[0-9]+$ ]] || return 0
  # -u first: a child that inherited the descriptor shares the lock, and closing ours would not free it.
  flock -u "$fd" 2>/dev/null || true
  exec {fd}>&-
  unset "CK_LOCK_FD[$1]"
  return 0
}

ck_name_ok() {
  local LC_ALL=C
  [[ ${1-} =~ ^[a-z][a-z0-9-]{0,31}$ ]]
}

# A herdr token key has no dot (herdr rejects dotted keys).
ck_label_ok() {
  local LC_ALL=C
  [[ ${1-} == *=* ]] || return 1
  [[ ${1%%=*} =~ ^[a-z][a-z0-9_-]{0,31}$ && ${1#*=} =~ ^[A-Za-z0-9_.:-]{1,64}$ ]]
}

CK_OWNER_STEPS=()
ck_owner_step() { CK_OWNER_STEPS+=("$1"); }
ck_owner_steps_done() {
  local i
  ((${#CK_OWNER_STEPS[@]})) || return 0
  echo "Owner-only steps (crewkit never runs these):"
  for i in "${!CK_OWNER_STEPS[@]}"; do
    printf '  %d. %s\n' "$((i + 1))" "${CK_OWNER_STEPS[i]}"
  done
  return 3
}
