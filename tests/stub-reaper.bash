# Stub daemons that outlive an aborted bats run (tests/crewkit-holder.bats).
#
# A suite that starts a stub daemon stops it in teardown, which a bats run that is killed never
# reaches. So each stub registers itself in a file that outlives the run: one line per stub,
#
#     PID OWNER START
#
# PID is the stub's, OWNER the pid of the bats run that owns it (BATS_ROOT_PID), START its start
# time as `ps` prints it with spaces made underscores. The next run's setup_file calls
# reap_stale_stubs, which stops a stub only if its owner is no longer running and the process now
# at PID still started when the stub did (so neither a live run's stub nor a reused pid is hit),
# and keeps the lines of runs that are alive.
#
#   stub_register FILE OWNER    from inside the stub: add this process (source this file first)
#   stub_exec FILE OWNER CMD..  register this process, then become CMD (same pid, same start time):
#                               for a program under test that is not a stub, such as the holder
#   reap_stale_stubs FILE       from setup_file
#   stub_registry_path          the registry to use: see below
#
# The registry must outlive the run's temp directory, because a killed run is often one whose TMPDIR
# is a per-run folder its caller then removes. So it is a stable per-user file:
# $XDG_STATE_HOME/crewkit/bats-stubs.UID (XDG_STATE_HOME defaulting to ~/.local/state), its folder
# made private; STUB_REGISTRY, when it is an absolute path, overrides it (its folder is used as it
# is: neither made nor checked, though the file itself must still be ours and not a link). The path
# is empty, and an empty path registers and reaps nothing, when there is neither an absolute override
# nor an absolute XDG_STATE_HOME or HOME, or when the state folder cannot be made; there is no
# fallback from an unusable XDG_STATE_HOME to HOME, and no warning: the reaper is a safety net, and
# a run without it still runs.
#
# Every run by the user shares the one file. Two runs that reap, or one that reaps while another
# registers, can lose a line (the reaper reads the file, then replaces it). A lost line only leaks
# that stub; it never stops another run's live stub, which the owner and start-time checks prevent.

stub_registry_path() {
  local base
  if [[ ${STUB_REGISTRY:-} == /* ]]; then
    printf '%s\n' "$STUB_REGISTRY"
    return 0
  fi
  if [[ ${XDG_STATE_HOME:-} == /* ]]; then
    base=$XDG_STATE_HOME
  elif [[ ${HOME:-} == /* ]]; then
    base=$HOME/.local/state
  else
    return 0
  fi
  (umask 077 && mkdir -p "$base/crewkit") 2> /dev/null || return 0
  printf '%s\n' "$base/crewkit/bats-stubs.$(id -u)"
}

# _stub_start PID: the start time of PID, one word; empty when there is no such process.
_stub_start() {
  local s
  s=$(LC_ALL=C ps -o lstart= -p "$1" 2> /dev/null) || return 0
  s=${s//[[:space:]]/_}
  printf '%s\n' "$s"
}

stub_register() {
  # never through a link, and never into a file that is not ours (an overriding STUB_REGISTRY may
  # be in a directory other users can write to)
  [[ -n $1 && ! -L $1 ]] && { [[ ! -e $1 ]] || [[ -O $1 ]]; } || return 0
  printf '%s %s %s\n' "$$" "$2" "$(_stub_start "$$")" >> "$1"
}

stub_exec() {
  local file=$1 owner=$2
  shift 2
  stub_register "$file" "$owner"
  exec "$@"
}

reap_stale_stubs() {
  local file=$1 pid owner start now keep
  # only a plain file of ours: in a directory others can write to (an override may name one) anyone
  # could have made it, and a line in it decides which process is killed
  [[ -f $file && ! -L $file && -O $file ]] || return 0
  keep=$(mktemp "${file}.XXXXXX") || return 0
  while read -r pid owner start; do
    [[ $pid =~ ^[0-9]{1,9}$ && $owner =~ ^[0-9]{1,9}$ && -n $start ]] || continue
    # 0 and 1 are never a stub or its run; kill -0 1 fails for a user who is not root, which would
    # make a run "dead"
    ((pid > 1 && owner > 1)) || continue
    if kill -0 "$owner" 2> /dev/null; then
      printf '%s %s %s\n' "$pid" "$owner" "$start" >> "$keep"
      continue
    fi
    now=$(_stub_start "$pid")
    [[ -n $now && $now == "$start" ]] && kill -9 "$pid" 2> /dev/null
  done < "$file"
  mv "$keep" "$file"
  return 0
}
