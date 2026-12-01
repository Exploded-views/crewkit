# shellcheck shell=bash
# json.sh: the --json layer, for the crewkit app (docs/json.md, "The json.sh library"). Source it after
# lib/settings.sh and libexec/ck/common.sh. It sets no shell option.
#
# Every string in a document is either checked against its schema's pattern here or comes from
# libexec/ck/catalog.tsv, looked up by id: a node's text never reaches a document. JSON is built with
# jq, never by joining strings. A verb sets CK_JSON=1 itself, from its own --json (a CK_JSON in the
# environment is overwritten when this file is sourced); text mode prints the same steps from the same
# calls.
#
# Values from a node, checked when printed:
#   ck_json_name NAME          NAME if it is a codename, else "unnamed"
#   ck_json_role ROLE          ROLE if it is lead, bridge, watcher, worker or other; "null" if it is empty
#                              (no role); else "other"
#   ck_json_version V          V if it is a version, else the bare word null
#   ck_json_protocol P         P if it is a protocol number, else the bare word null
#                              (the word null is not JSON for the caller: a value that is not null is a
#                              string, so quote it first and pass both with --argjson)
# Values the owner types, checked when written (return 0, or 65: the caller refuses and writes nothing):
#   ck_valid_codename NAME     ^[a-z0-9][a-z0-9._-]{0,31}$
#   ck_valid_label KEY=VALUE   a label key (no dots) and a codename
#   ck_json_now                RFC 3339 UTC, from CK_NOW when it is a number
# A dry run (crewkit.plan/v1; nothing is printed until ck_plan_end, and the mode decides the format):
#   ck_plan_begin VERB
#   ck_plan_step ID CHANGE...  CHANGE is file, service or remote
#   ck_plan_owner ID ON [SLOT=VALUE...]
#   ck_plan_end
# An apply (crewkit.result/v1):
#   ck_result_begin VERB
#   ck_result_step ID          step ID starts (the first one arms the traps, below)
#   ck_result_done ID          step ID is finished
#   ck_result_owner ID ON [SLOT=VALUE...]
#   ck_result_end EXIT         print the result for exit status EXIT (once)
#   ck_result_run CMD...       run a long step: the command's stdin is the caller's, its status is returned,
#                              and a signal is handled while it runs (the one way to run a long step)
# ck_result_begin installs this library's EXIT trap and TERM, INT and HUP traps, in both modes, so a verb
# calls it before anything that needs cleanup (a lock, a temp dir). A verb's cleanup is a function whose
# name it puts in CK_RESULT_CLEANUP: the library calls it once, with the exit status, on every exit and
# on a signal (before the first step, in text mode and in --json), with its stdout sent to stderr. An
# EXIT trap that is already set when ck_result_begin runs is refused (exit 1), and one set later is found
# at the next library call and fails it (exit 1).
# With CK_JSON=1, from the first ck_result_step (or ck_result_done) on, every exit this process handles
# also prints one result; before then stdout stays empty. A signal exits 128+n after the cleanup (and, in
# --json after the first step, the result), stopping the child and every process under it (one snapshot
# of the process table; a process started during the stop, or one that has detached with setsid or been
# reparented to init, can escape, and a kill -9 of the verb stops nothing). A failure between two
# steps has no running step, so failed_step is null. TERM, INT and HUP are ignored while the cleanup and
# the result run, then restored to the default.
#
# A signal is only handled between commands, so a long step runs with ck_result_run: between
# ck_result_begin and ck_result_end, in either mode, it waits on a background child that has the caller's
# stdin; before begin and after end, it runs the command in the foreground. In the background the command
# runs in a subshell: a shell function given to it cannot change the verb's variables, directory or
# ck_result_* state, and its exit ends only the subshell.
#
# Exit codes: an id without a catalog row, a slot that isn't a codename or doesn't fit the command, and
# every other misuse is exit 1 with a message on stderr and nothing on stdout (a bug in the verb,
# never text printed). Exit codes are docs/exit-codes.md's.

CK_JSON=0
CK_RESULT_CLEANUP=''
case ${BASH_SOURCE[0]} in
  */*) CK_CATALOG=${BASH_SOURCE[0]%/*}/catalog.tsv ;;
  *) CK_CATALOG=./catalog.tsv ;;
esac

_ck_re_code='^[a-z0-9][a-z0-9._-]{0,31}$'
_ck_re_lkey='^[a-z][a-z0-9_-]{0,31}$'
_ck_re_ver='^[0-9]{1,4}(\.[0-9]{1,4}){2}(-[0-9A-Za-z.]{1,24})?$'
_ck_re_proto='^[0-9]{1,6}$'
_ck_re_id='^[a-z][a-z0-9-]{0,31}(\.[a-z0-9][a-z0-9-]{0,47}){0,2}$'
# 300 characters at most: checked by length, since a repetition count over 255 is no regex on macOS
_ck_re_text='^[ -~]+$'
_ck_re_slot='^[a-z][a-z0-9_]{0,15}$'

ck_valid_codename() {
  local LC_ALL=C
  [[ ${1-} =~ $_ck_re_code ]] || return 65
}

ck_valid_label() {
  local LC_ALL=C
  [[ ${1-} == *=* ]] || return 65
  [[ ${1%%=*} =~ $_ck_re_lkey ]] || return 65
  ck_valid_codename "${1#*=}"
}

ck_json_name() {
  if ck_valid_codename "${1-}"; then
    printf '%s\n' "$1"
  else
    echo unnamed
  fi
}

ck_json_role() {
  case ${1-} in
    lead | bridge | watcher | worker | other) printf '%s\n' "$1" ;;
    '') echo null ;;
    *) echo other ;;
  esac
}

ck_json_version() {
  local LC_ALL=C
  if [[ ${1-} =~ $_ck_re_ver ]]; then
    printf '%s\n' "$1"
  else
    echo null
  fi
}

ck_json_protocol() {
  local LC_ALL=C
  if [[ ${1-} =~ $_ck_re_proto ]]; then
    printf '%s\n' "$1"
  else
    echo null
  fi
}

ck_json_now() {
  local LC_ALL=C t=${CK_NOW-}
  local out
  [[ $t =~ ^[0-9]{1,12}$ ]] || t=$(date +%s)
  out=$(ck_iso "$t") || return 1
  [[ -n $out ]] || return 1
  printf '%s\n' "$out"
}

# --- the catalog -------------------------------------------------------------------------------

# _ck_cat_load ID: set _ck_does, _ck_why and _ck_cmd from ID's row, "" for a "-". Exit 1 for a bad id, no
# row, a row that isn't four fields, or text outside the schema's pattern.
_ck_cat_load() {
  local LC_ALL=C id=${1-} row f
  [[ $id =~ $_ck_re_id ]] || ck_die 1 "json: not a catalog id"
  [[ -r $CK_CATALOG ]] || ck_die 1 "json: the catalog is unreadable"
  row=$(awk -F'\t' -v id="$id" '/^#/ || NF == 0 { next } $1 == id { print; exit }' "$CK_CATALOG") || ck_die 1 "json: the catalog is unreadable"
  [[ -n $row ]] || ck_die 1 "json: no catalog row for $id"
  _ck_does='' _ck_why='' _ck_cmd=''
  IFS=$'\t' read -r f _ck_does _ck_why _ck_cmd f <<< "$row"
  [[ -n $_ck_cmd && -z $f ]] || ck_die 1 "json: catalog row $id is not four fields"
  [[ $_ck_does != - ]] || _ck_does=''
  [[ $_ck_why != - ]] || _ck_why=''
  [[ $_ck_cmd != - ]] || _ck_cmd=''
  for f in "$_ck_does" "$_ck_why" "$_ck_cmd"; do
    [[ -z $f || (${#f} -le 300 && $f =~ $_ck_re_text) ]] || ck_die 1 "json: catalog row $id has text outside the pattern"
  done
}

# _ck_cat_step ID: the row of a plan or apply step: it has a does and no command.
_ck_cat_step() {
  _ck_cat_load "${1-}"
  [[ -n $_ck_does && -z $_ck_cmd ]] || ck_die 1 "json: $1 is not a step row"
}

# _ck_cat_owner ID ON [SLOT=VALUE...]: the row of an owner step, its command filled; sets _ck_why and
# _ck_cmd. A slot is filled only with a codename, and every slot of the command needs exactly one value.
_ck_cat_owner() {
  local LC_ALL=C id=${1-} on=${2-} kv k v
  _ck_cat_load "$id"
  [[ -z $_ck_does && -n $_ck_why && -n $_ck_cmd ]] || ck_die 1 "json: $id is not an owner step row"
  ck_valid_codename "$on" || ck_die 1 "json: $id: the node is not a codename"
  shift 2
  for kv in "$@"; do
    [[ $kv == *=* ]] || ck_die 1 "json: $id: a slot is SLOT=VALUE"
    k=${kv%%=*} v=${kv#*=}
    [[ $k =~ $_ck_re_slot ]] || ck_die 1 "json: $id: not a slot name"
    [[ $_ck_cmd == *"{$k}"* ]] || ck_die 1 "json: $id: the command has no slot $k"
    ck_valid_codename "$v" || ck_die 1 "json: $id: slot $k is not a codename"
    _ck_cmd=${_ck_cmd//"{$k}"/$v}
  done
  [[ $_ck_cmd != *'{'* && $_ck_cmd != *'}'* ]] || ck_die 1 "json: $id: a slot has no value"
  [[ ${#_ck_cmd} -le 300 && $_ck_cmd =~ $_ck_re_text ]] || ck_die 1 "json: $id: the filled command is outside the pattern"
}

# --- the shared state ---------------------------------------------------------------------------

_ck_verb='' _ck_steps=() _ck_step_ids=() _ck_step_does=() _ck_changes=() _ck_owners=() _ck_owner_ids=() _ck_done=()
_ck_running='' _ck_armed=0 _ck_armed_pid='' _ck_ended=0 _ck_in_exit=0 _ck_exit_trap='' _ck_pid=''

_ck_begin() {
  local LC_ALL=C
  ck_valid_codename "${1-}" || ck_die 1 "json: the verb is not a codename"
  _ck_verb=$1 _ck_steps=() _ck_step_ids=() _ck_step_does=() _ck_changes=() _ck_owners=() _ck_owner_ids=() _ck_done=() _ck_running=''
  _ck_armed=0 _ck_ended=0 _ck_in_exit=0
}

# _ck_owner_add ID ON [SLOT=VALUE...]: add an owner step to the document and, in text mode, to the
# owner steps common.sh prints.
_ck_owner_add() {
  local obj
  _ck_cat_owner "$@"
  obj=$(jq -cn --arg id "$1" --arg on "$2" --arg command "$_ck_cmd" --arg why "$_ck_why" '{id: $id, on: $on, command: $command, why: $why}') || ck_die 1 "json: jq failed (an owner step)"
  _ck_owner_ids+=("$1")
  _ck_owners+=("$obj")
  if ((CK_JSON != 1)); then ck_owner_step "on $2 run: $_ck_cmd ($_ck_why)"; fi
}

# _ck_json_array [JSON...]: a JSON array of those documents.
_ck_json_array() { printf '%s\n' "$@" | jq -cs .; }

# --- a dry run ----------------------------------------------------------------------------------

ck_plan_begin() { _ck_begin "${1-}"; }

ck_plan_step() {
  local id=${1-} c obj
  _ck_cat_step "$id"
  shift
  for c in "$@"; do
    case $c in file | service | remote) ;; *) ck_die 1 "json: $id: not a kind of change" ;; esac
  done
  obj=$(jq -cn --arg id "$id" --arg does "$_ck_does" '{id: $id, does: $does, changes: $ARGS.positional}' --args "$@") || ck_die 1 "json: jq failed (a step)"
  _ck_steps+=("$obj")
  _ck_step_ids+=("$id")
  _ck_step_does+=("$_ck_does")
  _ck_changes+=("$*")
}

ck_plan_owner() { _ck_owner_add "$@"; }

ck_plan_end() {
  local i doc at steps owners
  if ((CK_JSON == 1)); then
    at=$(ck_json_now) || ck_die 1 "json: no time"
    steps=$(_ck_json_array "${_ck_steps[@]}") || ck_die 1 "json: jq failed (the steps)"
    owners=$(_ck_json_array "${_ck_owners[@]}") || ck_die 1 "json: jq failed (the owner steps)"
    doc=$(jq -cn --arg verb "$_ck_verb" --arg at "$at" --argjson steps "$steps" --argjson owners "$owners" \
      '{schema: "crewkit.plan/v1", verb: $verb, generated_at: $at, steps: $steps, owner_steps: $owners}') || ck_die 1 "json: jq failed (the plan)"
    printf '%s\n' "$doc"
    return 0
  fi
  printf 'Plan for %s (a dry run: nothing is changed):\n' "$_ck_verb"
  for i in "${!_ck_steps[@]}"; do
    printf '  %s: %s [%s]\n' "${_ck_step_ids[i]}" "${_ck_step_does[i]}" "${_ck_changes[i]// /, }"
  done
  ck_owner_steps_done || true
}

# --- an apply -----------------------------------------------------------------------------------

# ck_result_begin VERB: installs this library's EXIT, TERM, INT and HUP traps, in both modes, so a verb calls
# it before anything that needs cleanup. An EXIT trap that is already set is refused, never dropped.
ck_result_begin() {
  local cur
  _ck_begin "${1-}"
  cur=$(trap -p EXIT)
  [[ -z $cur || $cur == "$_ck_exit_trap" ]] || ck_die 1 "json: an EXIT trap is already set: put cleanup in CK_RESULT_CLEANUP, which is called on every exit"
  trap '_ck_result_exit $?' EXIT
  _ck_exit_trap=$(trap -p EXIT)
  _ck_pid=$BASHPID
  trap '_ck_result_signal 143' TERM
  trap '_ck_result_signal 130' INT
  trap '_ck_result_signal 129' HUP
}

# _ck_result_arm: the first step has started. With --json, from here every exit prints a result.
_ck_result_arm() {
  ((_ck_armed == 0)) || return 0
  [[ -n $_ck_exit_trap ]] || ck_die 1 "json: ck_result_begin comes first"
  _ck_armed=1
}

# _ck_trap_check: once begun, the EXIT trap must still be this library's. A replaced trap is found at
# the next library call only.
_ck_trap_check() {
  [[ -n $_ck_exit_trap ]] || return 0
  [[ $(trap -p EXIT) == "$_ck_exit_trap" ]] || ck_die 1 "json: the EXIT trap was replaced after ck_result_begin: put cleanup in CK_RESULT_CLEANUP"
}

_ck_result_exit() {
  _ck_in_exit=1
  ck_result_end "$1"
}

# _ck_tree PIDS: PIDS (one or more, blank-separated) and every process under them, one per line, from one
# snapshot of the process table: a command that forks keeps children of its own. If ps fails, PIDS alone.
# With a table, a root is kept only if its parent is the shell that ran ck_result_begin: a root that is gone, or whose PID
# now belongs to another process, is dropped.
_ck_tree() {
  local table
  table=$(ps -A -o pid= -o ppid= 2> /dev/null) || table=''
  awk -v roots="$1" -v self="$_ck_pid" '
    BEGIN { n = split(roots, r) }
    NF == 2 { pid[++np] = $1; parent[$1] = $2 }
    END {
      for (i = 1; i <= n; i++) if (np == 0 || parent[r[i]] == self) keep[r[i]] = 1
      # keep a process whose parent is kept, until a pass over the table keeps no new one
      do {
        grew = 0
        for (i = 1; i <= np; i++) {
          q = pid[i]
          if (!(q in keep) && (parent[q] in keep)) { keep[q] = 1; grew = 1 }
        }
      } while (grew)
      for (k in keep) print k
    }' <<< "$table"
}

# _ck_result_signal STATUS: stop the child and every process under it (this shell's background jobs and
# their descendants), then exit with the status the shell would have had; the EXIT trap runs the cleanup
# and, with --json after the first step, prints the result.
# Only the exact PIDs of the one snapshot are killed, never a name or a pattern, and never from a second
# snapshot. A process can end and its PID be reused between the snapshot and the kill, so the TERM could
# reach an unrelated process; the window is one ps and one awk wide, taken right before the TERM, which
# is acceptable. The roots are the running jobs only (jobs -pr), and with a process table a root counts
# only if its parent is this shell, so a job that ended long ago, whose PID may be reused, is not a root
# (no mutant for jobs -pr or the parent check: each would need a forced PID reuse). A process started
# during the stop, or one that has detached (setsid, or reparented to init), can escape, and a kill -9 of
# the verb stops nothing.
# No mutant either for the fixed-point loop in _ck_tree (one pass is enough when ps lists PIDs in
# ascending order), for the table='' fallback after a failed ps (an empty table gives the same result),
# or for the
# empty-roots guard (an empty list gives an empty result).
_ck_result_signal() {
  local p roots
  roots=$(jobs -pr)
  if [[ -n $roots ]]; then
    p=$(_ck_tree "$roots") && roots=$p
  fi
  for p in $roots; do kill "$p" 2> /dev/null || true; done
  exit "$1"
}

# _ck_cleanup STATUS: the verb's cleanup function, once, if CK_RESULT_CLEANUP names a declared function.
_ck_cleanup() {
  local fn=${CK_RESULT_CLEANUP-}
  [[ $fn =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 0
  declare -F "$fn" > /dev/null || return 0
  CK_RESULT_CLEANUP=''
  "$fn" "$1" >&2 || true
}

# _ck_signals_back: the signals ignored while the result was printed go back to the default.
_ck_signals_back() { trap - TERM INT HUP; }

ck_result_step() {
  _ck_cat_step "${1-}"
  _ck_running=$1
  _ck_result_arm
  _ck_trap_check
  ((CK_JSON == 1)) || printf '  %s: %s\n' "$1" "$_ck_does"
}

ck_result_done() {
  _ck_cat_step "${1-}"
  if [[ $_ck_running != "$1" ]]; then
    _ck_result_arm
    ((CK_JSON == 1)) || printf '  %s: %s\n' "$1" "$_ck_does"
  fi
  _ck_trap_check
  _ck_running=''
  _ck_done+=("$1")
}

ck_result_owner() { _ck_owner_add "$@"; }

# ck_result_run CMD...: run a long step; returns the command's status. Between ck_result_begin and
# ck_result_end, in either mode, it runs in the background (so a signal is handled at once, whichever pid
# gets it) with the caller's stdin, which a background job would otherwise lose. Before ck_result_begin
# and after ck_result_end there are no traps of this library's, and it runs the command in the foreground.
ck_result_run() {
  local pid rc=0
  [[ -n $_ck_exit_trap && $_ck_ended -eq 0 ]] || { "$@"; return; }
  "$@" <&0 &
  pid=$!
  wait "$pid" || rc=$?
  return "$rc"
}

# _ck_result_doc OUTCOME FAILED: print the result document, or print nothing and fail.
_ck_result_doc() {
  local at sdone owners doc
  at=$(ck_json_now) || return 1
  sdone=$(jq -cn '$ARGS.positional' --args "${_ck_done[@]}") || return 1
  owners=$(_ck_json_array "${_ck_owners[@]}") || return 1
  doc=$(jq -cn --arg verb "$_ck_verb" --arg at "$at" --arg outcome "$1" --arg failed "$2" \
    --argjson sdone "$sdone" --argjson owners "$owners" \
    '{schema: "crewkit.result/v1", verb: $verb, generated_at: $at, outcome: $outcome, steps_done: $sdone,
      failed_step: (if $failed == "" then null else $failed end), owner_steps: $owners}') || return 1
  printf '%s\n' "$doc"
}

ck_result_end() {
  local LC_ALL=C rc=${1-} outcome failed=''
  ((_ck_ended == 0)) || return 0
  # Only the process that began; never a subshell of the verb.
  [[ $_ck_pid == "$BASHPID" ]] || return 0
  [[ $rc =~ ^[0-9]{1,3}$ ]] || rc=1
  ((_ck_in_exit == 1)) || _ck_trap_check
  _ck_ended=1
  # A signal during the cleanup or the printing must not cost the document.
  trap '' TERM INT HUP
  if ((CK_JSON != 1)); then
    _ck_cleanup "$rc" # text mode: the hook, then the owner steps for an explicit call
    ((_ck_in_exit == 1)) || ck_owner_steps_done || true
    _ck_signals_back
    return 0
  fi
  if ((_ck_armed == 0)); then
    _ck_cleanup "$rc" # before the first step: the hook only, and stdout stays empty
    _ck_signals_back
    return 0
  fi
  _ck_cleanup "$rc" # after the first step: the hook, then the result
  case $rc in
    0) outcome='done' ;;
    3) outcome=paused ;;
    75) outcome=retry ;;
    *) outcome=failed ;;
  esac
  case $outcome in retry | failed) failed=$_ck_running ;; esac
  _ck_result_doc "$outcome" "$failed" || echo "crewkit: json: could not print the result (jq failed)" >&2
  _ck_signals_back
  return 0
}
