# shellcheck shell=bash
# fileroute.sh: a single-use approval record for owner-approved scripts. Source it after
# lib/settings.sh, libexec/ck/common.sh and libexec/ck/herdr.sh.
#
# The record is <state_dir>/fileroute/record.jsonl (dir 700, file 600, whatever the umask), one JSON
# row per approval: sha256 of the exact script bytes, the owner's words verbatim, the item id, at
# (UTC), the one session that may run it, who relayed the approval (a name the user-only setting
# fileroute.relays lists), added_by (the session that ran add) and used_at (null until used). The
# file is appended to under ck_lock fileroute; a use rewrites only that row's used_at, through a temp
# file and a rename under the same lock.
#
#   ck_fileroute_session_name   print herdr's agent name for the pane in HERDR_PANE_ID, looked up in
#                               the herdr session HERDR_SESSION names (else the default session),
#                               and return 0; print nothing and return 1 unless HERDR_PANE_ID is set
#                               and non-empty, HERDR_SESSION (when set) is a session herdr has, herdr
#                               lists that pane there, and the pane has a name. There is no fallback
#                               of any kind: no host name, user name, name taken from a row, or
#                               default session when HERDR_SESSION is set.
#   ck_fileroute_add SHA ITEM SESSION RELAY WORDS_FILE CALLER
#                               write one row, added_by CALLER. Refused (65, nothing written) when
#                               the sha is not 64 lowercase hex or is already recorded, the relay is
#                               not one fileroute.relays lists (78 for a malformed entry),
#                               the words are empty or do not name the item, or CALLER is SESSION
#                               (the hand that was refused never records its own approval).
#   ck_fileroute_run SCRIPT CALLER ARGS...
#                               take SCRIPT's bytes once into a temp copy under the lock, hash that
#                               copy, and run `bash COPY ARGS` only when a row has that sha, is
#                               unused and names CALLER. The row is marked used before the run, so a
#                               crash never leaves it usable twice. The script's exit code is the
#                               function's. Anything else is 65 and nothing runs.
#   ck_fileroute_list           print sha prefix, item, session, at and used for each row, never the
#                               words.
#
# Every refusal is exit 65 with one stderr line that starts `crewkit: fileroute: `. This is a guard
# against a mistake, not against a hostile session (see crewkit-fileroute --help). Exit codes are
# docs/exit-codes.md's.

_CK_FR_RE_SHA='^[0-9a-f]{64}$'
_CK_FR_RE_ITEM='^[A-Za-z0-9][A-Za-z0-9-]{0,63}$'
_CK_FR_RE_NAME='^[A-Za-z0-9_.:-]{1,80}$'
# A fileroute.relays entry: a session name that starts with a letter or digit (never an option).
_CK_FR_RE_RELAY='^[A-Za-z0-9][A-Za-z0-9_.:-]{0,79}$'

# _ck_fr_refuse MSG: one stderr line, exit 65.
_ck_fr_refuse() {
  ck_die 65 "fileroute: $*"
}

# _ck_fr_dir: <state_dir>/fileroute, made 700 whatever the umask, printed.
_ck_fr_dir() {
  local d
  d=$(ck_state_dir) || exit $?
  d=$d/fileroute
  if [[ ! -d $d ]]; then
    (umask 077 && mkdir -p "$d") || ck_die 1 "fileroute: cannot create $d"
  fi
  chmod 700 "$d" || ck_die 1 "fileroute: cannot set the mode of $d"
  printf '%s\n' "$d"
}

# _ck_fr_sha FILE: the sha256 of FILE's bytes, as 64 lowercase hex.
_ck_fr_sha() {
  local LC_ALL=C out h
  if command -v sha256sum > /dev/null 2>&1; then
    out=$(sha256sum "$1" 2> /dev/null) || return 1
  elif command -v shasum > /dev/null 2>&1; then
    out=$(shasum -a 256 "$1" 2> /dev/null) || return 1
  elif command -v openssl > /dev/null 2>&1; then
    out=$(openssl dgst -sha256 "$1" 2> /dev/null) || return 1
    h=${out##* }
    [[ $h =~ $_CK_FR_RE_SHA ]] || return 1
    printf '%s\n' "$h"
    return 0
  else
    return 1
  fi
  h=${out%% *}
  [[ $h =~ $_CK_FR_RE_SHA ]] || return 1
  printf '%s\n' "$h"
}

# _ck_fr_row REC SHA: the first row with that sha, or nothing when there is none (or no record yet);
# 1 when the record cannot be read as JSON.
_ck_fr_row() {
  local out
  [[ -f $1 ]] || return 0
  out=$(jq -c --arg s "$2" 'select(.sha256 == $s)' "$1" 2> /dev/null) || return 1
  printf '%s\n' "${out%%$'\n'*}"
}

# _ck_fr_mark REC SHA: set used_at on the row of SHA only, through a temp file and a rename.
_ck_fr_mark() {
  local rec=$1 tmp at
  at=$(ck_iso "$(ck_now)") || return 1
  tmp=$(mktemp "$rec.XXXXXX") || return 1
  if jq -c --arg s "$2" --arg at "$at" 'if .sha256 == $s then .used_at = $at else . end' "$rec" > "$tmp" 2> /dev/null \
    && chmod 600 "$tmp" && mv -f "$tmp" "$rec"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# The pane is looked up in the herdr session it is in: herdr numbers panes per session and sets
# HERDR_SESSION in a named session (absent means the default session). A HERDR_SESSION that is not a
# plain session name, or that herdr does not have, refuses; it never falls back to the default session.
ck_fileroute_session_name() {
  local pane=${HERDR_PANE_ID-} sess agents name
  [[ -n $pane ]] || return 1
  if [[ -n ${HERDR_SESSION+x} ]]; then
    sess=$HERDR_SESSION
    ck_herdr_session_ok "$sess" || return 1
  else
    sess=$(ck_herdr_default_session 2> /dev/null) || return 1
  fi
  agents=$(ck_herdr_agents "$sess" 2> /dev/null) || return 1
  name=$(jq -r --arg p "$pane" 'first(.[] | select(.pane_id == $p)) | .name // empty' <<< "$agents" 2> /dev/null) || return 1
  [[ -n $name && $name != - ]] || return 1
  printf '%s\n' "$name"
}

ck_fileroute_add() {
  local LC_ALL=C sha=${1-} item=${2-} sess=${3-} relay=${4-} wf=${5-} caller=${6-}
  local words dir rec at row out re msg='' relays r listed='' list=()
  [[ $sha =~ $_CK_FR_RE_SHA ]] || _ck_fr_refuse "the sha must be 64 lowercase hex digits"
  [[ $item =~ $_CK_FR_RE_ITEM ]] || _ck_fr_refuse "the item is not a plain item id"
  [[ $sess =~ $_CK_FR_RE_NAME ]] || _ck_fr_refuse "the session is not a plain session name"
  # The relays are configuration, never code: fileroute.relays (user-only, so no repository, worktree
  # or environment can add one), separated by spaces or commas, empty by default.
  relays=$(crew_setting fileroute.relays) || relays=''
  read -ra list <<< "${relays//,/ }"  # words only: read does no pathname expansion
  for r in ${list[@]+"${list[@]}"}; do
    [[ $r =~ $_CK_FR_RE_RELAY ]] ||
      ck_die 78 "fileroute: fileroute.relays has an entry that is not a plain session name (in ~/.claude/crewkit.md)"
    [[ $r == "$relay" ]] && listed=1
  done
  ((${#list[@]} > 0)) || _ck_fr_refuse "no relay is configured: set fileroute.relays in ~/.claude/crewkit.md"
  [[ -n $listed ]] || _ck_fr_refuse "the relay is not one that fileroute.relays lists"
  [[ $caller =~ $_CK_FR_RE_NAME ]] || _ck_fr_refuse "the caller is not a plain session name"
  [[ $caller != "$sess" ]] || _ck_fr_refuse "a session cannot record the approval of its own script"
  [[ -n $wf && -f $wf && -r $wf ]] || _ck_fr_refuse "the words file cannot be read"
  words=$(cat -- "$wf" 2> /dev/null; echo x) || _ck_fr_refuse "the words file cannot be read"
  words=${words%x}
  ((${#words} <= 8192)) || _ck_fr_refuse "the words are too long"
  [[ $words =~ [^[:space:]] ]] || _ck_fr_refuse "the owner's words are empty"
  # The item is letters, digits and hyphens only, so it is safe inside a pattern; it must stand alone
  # (qa-10 is not named by words that say qa-100).
  re="(^|[^A-Za-z0-9_-])${item}([^A-Za-z0-9_-]|\$)"
  [[ $words =~ $re ]] || _ck_fr_refuse "the owner's words do not name the item"
  at=$(ck_iso "$(ck_now)") || exit $?
  # added_by is the caller: the running session's own name (the verb's herdr lookup), never an option.
  row=$(jq -cn --arg sha "$sha" --arg w "$words" --arg item "$item" --arg at "$at" --arg s "$sess" --arg r "$relay" \
    --arg by "$caller" \
    '{sha256: $sha, words: $w, item: $item, at: $at, session: $s, relay: $r, added_by: $by, used_at: null}') ||
    ck_die 1 "fileroute: jq failed"
  dir=$(_ck_fr_dir) || exit $?
  rec=$dir/record.jsonl
  ck_lock fileroute
  if ! out=$(_ck_fr_row "$rec" "$sha"); then
    msg="the record cannot be read"
  elif [[ -n $out ]]; then
    msg="that sha is already recorded"
  elif ! { (umask 077 && printf '%s\n' "$row" >> "$rec") && chmod 600 "$rec"; } 2> /dev/null; then
    msg="cannot write the record"
  fi
  ck_unlock fileroute
  [[ -z $msg ]] || _ck_fr_refuse "$msg"
  return 0
}

ck_fileroute_run() {
  local LC_ALL=C script=${1-} caller=${2-} dir rec copy sha row msg='' rc=0 used sess
  (($# >= 2)) || _ck_fr_refuse "run needs a script and a session"
  shift 2
  [[ $caller =~ $_CK_FR_RE_NAME ]] || _ck_fr_refuse "the caller is not a plain session name"
  [[ -n $script && -f $script && -r $script ]] || _ck_fr_refuse "the script cannot be read"
  dir=$(_ck_fr_dir) || exit $?
  rec=$dir/record.jsonl
  ck_lock fileroute
  if ! copy=$(mktemp "$dir/run.XXXXXX"); then
    ck_unlock fileroute
    ck_die 1 "fileroute: cannot make a temporary copy"
  fi
  if ! cat -- "$script" > "$copy" 2> /dev/null; then
    msg="the script cannot be read"
  elif ! sha=$(_ck_fr_sha "$copy"); then
    msg="cannot hash the script"
  elif ! row=$(_ck_fr_row "$rec" "$sha"); then
    msg="the record cannot be read"
  elif [[ -z $row ]]; then
    msg="no approval is recorded for this script"
  elif ! used=$(jq -r '.used_at' <<< "$row" 2> /dev/null) || ! sess=$(jq -r '.session' <<< "$row" 2> /dev/null); then
    msg="the record cannot be read"
  elif [[ $used != null ]]; then
    msg="this approval was already used"
  elif [[ $sess != "$caller" ]]; then
    msg="this approval names another session"
  elif ! _ck_fr_mark "$rec" "$sha"; then
    msg="cannot mark the approval used"
  fi
  ck_unlock fileroute
  if [[ -n $msg ]]; then
    rm -f "$copy"
    _ck_fr_refuse "$msg"
  fi
  "$BASH" "$copy" "$@" || rc=$?
  rm -f "$copy"
  return "$rc"
}

ck_fileroute_list() {
  local rec out
  rec=$(ck_state_dir) || exit $?
  rec=$rec/fileroute/record.jsonl
  [[ -f $rec ]] || return 0
  out=$(jq -r '[.sha256[0:12], .item, .session, .at, (.used_at // "unused")] | @tsv' "$rec" 2> /dev/null) \
    || _ck_fr_refuse "the record cannot be read"
  [[ -z $out ]] || printf '%s\n' "$out" | LC_ALL=C tr -cd '\11\12\40-\176'
}
