# shellcheck shell=bash
# shellcheck disable=SC2034  # the CK_CL_* results are read by libexec/crewkit-crewline
# crewline.sh: the rules of `crewkit crewline`. Sourced after lib/settings.sh and common.sh, by a verb
# that has already set LC_ALL=C (every function here also sets it for itself).
#
# A crew outbox is a file of lines. A line is "strict" when it is a full envelope line (a head of
# <id>@<rev> <kind> then key=value tokens, then optionally " | " and a body) or a short one (the kinds
# ack, intent, done, blocked, nack with only to, step and by, and by required). The rule is a port of
# the logic of the crew's strict-share check. Nothing in this file ever prints text taken from a line,
# a setting value or a path: it prints names, offsets, counts and fixed words.
#
#   ck_cl_judge LINE            0 when LINE is strict (CK_CL_FORM is full or short), else 1 and CK_CL_WHY
#                               holds the one reason: "not an envelope line", "inverted form",
#                               "bad check", "bad key", "bad <key>" or "missing <f> ...". Exact reason
#                               order: that one.
#   ck_cl_line_id LINE          CK_CL_LID = the first token of LINE when it is a valid <id>@<rev> (the
#                               crewline.id_prefix kept), else "-"
#   ck_cl_outboxes              read crewline.outboxes into CK_CL_NAMES and CK_CL_PATHS (config order); 78
#   ck_cl_pick NAME             NAME must be in name form (64), configured (65) and a regular file that
#                               is not a symlink and can be read (65); sets CK_CL_PATH
#   ck_cl_dir_set / _make       CK_CL_DIR = <state_dir>/crewline (made mode 700 by _make); _set exits 1 when the
#                               state directory or the crewline one exists and cannot be read and searched
#                               (ck_cl_state_ok)
#   ck_cl_sf_get NAME           the switch record of NAME: CK_CL_SF_OFF, CK_CL_SF_AT and CK_CL_SF_PATH, or
#                               return 1; a damaged record, a record file that cannot be read, or a dangling
#                               symlink in its place, is exit 1
#   ck_cl_sf_bind NAME          exit 65 when the configured path (CK_CL_PATH) is not the recorded one
#   ck_cl_cursor_get NAME       the share cursor row of NAME: CK_CL_CUR and CK_CL_CUR_PATH; a damaged row is
#                               exit 1, and so is a cursor file that cannot be read
#   ck_cl_cur_bind NAME         exit 65 when the configured path (CK_CL_PATH) is not the cursor's
#   ck_cl_rows_check NAME       exit 1 when a share row of NAME is damaged or share.tsv cannot be read
#   ck_cl_scan_run START        print "<offset> <status>" for each non-blank complete line from START
#   ck_cl_record NAME           count the new lines of the picked outbox into today's share row (the
#                               caller holds the crewline lock; the cursor path is compared again here).
#                               A cursor past the end, or inside a line, counts nothing: it says so on
#                               stderr, keeps the cursor and returns 0
#   ck_cl_report NAME TARGET DAYS   print the one share line
#
# The state files are crewline/strict-from.tsv (name, offset, UTC, path), cursor.tsv (name, offset, path) and
# share.tsv (name, date, strict, of). Each is replaced through a temp file in the same directory, then
# mv, mode 600; the directory is 700. All of them are written under the crewline lock. Every field read
# from one is checked against its pattern before any arithmetic; a damaged file is exit 1. A file or the
# directory that exists but cannot be read is exit 1 too, with no path printed. A dangling symlink in
# place of a file is unreadable, not absent.

CK_CL_KINDS=' task ask answer ruling info ack intent done blocked nack revoke status followup '
CK_CL_SHORT=' ack intent done blocked nack '
CK_CL_TIME_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}Z$'
CK_CL_NUM_RE='^(0|[1-9][0-9]{0,14})$'
CK_CL_IDP='' CK_CL_FORM='' CK_CL_WHY='' CK_CL_LID='' CK_CL_PATH='' CK_CL_DIR='' CK_CL_SIZE=0 CK_CL_CUR=0 CK_CL_DAY=0
CK_CL_SF_OFF='' CK_CL_SF_AT='' CK_CL_SF_PATH='' CK_CL_CUR_PATH='' CK_CL_TARGET=95 CK_CL_DAYS=7
CK_CL_NAMES=() CK_CL_PATHS=()

# ck_cl_name_ok NAME: an outbox name.
ck_cl_name_ok() {
  local LC_ALL=C
  [[ ${1-} =~ ^[a-z][a-z0-9-]{0,39}$ ]]
}

# ck_cl_text_ok LINE: 1 to 2000 bytes, no control character (CR, LF and tab included), valid UTF-8.
ck_cl_text_ok() {
  local LC_ALL=C s=${1-} cntrl='[[:cntrl:]]' ascii='^[ -~]*$' c re rc
  if ((${#s} < 1 || ${#s} > 2000)); then return 1; fi
  if [[ $s =~ $cntrl ]]; then return 1; fi
  if [[ $s =~ $ascii ]]; then return 0; fi
  # Well-formed UTF-8 (RFC 3629): no overlong form, no surrogate, nothing above U+10FFFF.
  c=$'[\x80-\xbf]'
  re='^([ -~]'
  re+=$'|[\xc2-\xdf]'$c
  re+=$'|\xe0[\xa0-\xbf]'$c
  re+=$'|[\xe1-\xec\xee\xef]'$c$c
  re+=$'|\xed[\x80-\x9f]'$c
  re+=$'|\xf0[\x90-\xbf]'$c$c
  re+=$'|[\xf1-\xf3]'$c$c$c
  re+=$'|\xf4[\x80-\x8f]'$c$c
  re+=')*$'
  rc=0
  # shellcheck disable=SC2319  # the [[ ]] status is wanted here: 1 is no match, 2 is a bad pattern
  [[ $s =~ $re ]] || rc=$?
  if ((rc == 0)); then return 0; fi
  # 2 means this system's regex library refused the pattern: ask iconv instead.
  if ((rc == 2)); then printf '%s' "$s" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; return; fi
  return 1
}

# ck_cl_id_prefix: the setting crewline.id_prefix into CK_CL_IDP: empty (the default, no prefix is taken) or 1 to 8
# lowercase letters; anything else is 78, naming the key and never the value.
ck_cl_id_prefix() {
  local LC_ALL=C v re='^[a-z]{1,8}$'
  v=$(crew_setting crewline.id_prefix '') || v=''
  if [[ -n $v && ! $v =~ $re ]]; then ck_die 78 "crewline.id_prefix must be 1 to 8 lowercase letters"; fi
  CK_CL_IDP=$v
}

# ck_cl_id_ok ID: a bare id (no prefix). An ob- or th- id has at most 5 digits.
ck_cl_id_ok() {
  local LC_ALL=C re='^([a-z]{1,8}-[0-9]{1,6}|ruling-[0-9]{8}-[0-9]{1,4}|(ob|th)-[0-9]{1,5})$' six='^(ob|th)-[0-9]{6}$'
  [[ ${1-} =~ $re ]] || return 1
  [[ ! ${1-} =~ $six ]]
}

# ck_cl_ref_ok REF PFX: <id>@<rev>. PFX=1 lets an ob- or th- id be written <CK_CL_IDP>:ob-N, when that is set
# (the prefix is dropped).
ck_cl_ref_ok() {
  local LC_ALL=C ref=${1-} id rev spoke='^(ob|th)-[0-9]{1,5}$' revre='^[0-9]{1,4}$'
  [[ $ref == *@* ]] || return 1
  id=${ref%%@*}
  rev=${ref#*@}
  [[ $rev =~ $revre ]] || return 1
  if [[ ${2-0} == 1 && -n $CK_CL_IDP && $id == "$CK_CL_IDP":* && ${id#*:} =~ $spoke ]]; then id=${id#*:}; fi
  ck_cl_id_ok "$id"
}

# ck_cl_line_id LINE: sets CK_CL_LID to the first token of LINE (the text before the first space, any
# prefix kept as written) when it passes ck_cl_ref_ok with PFX=1, else to "-".
ck_cl_line_id() {
  local LC_ALL=C tok=${1-}
  tok=${tok%% *}
  if ck_cl_ref_ok "$tok" 1; then CK_CL_LID=$tok; else CK_CL_LID=-; fi
}

# ck_cl_dep_ok VALUE: 1 to 20 refs (no prefix) separated by commas.
ck_cl_dep_ok() {
  local LC_ALL=C v=${1-} shape='^[^,]+(,[^,]+){0,19}$' parts=() p
  [[ $v =~ $shape ]] || return 1
  IFS=, read -ra parts <<<"$v" || true
  for p in "${parts[@]}"; do
    ck_cl_ref_ok "$p" 0 || return 1
  done
  return 0
}

# ck_cl_val KEY VALUE: does VALUE fit the pattern of the allowed key KEY?
# Where a key takes fixed words (needs, class, model, and by's owner words), they are this line
# format's allowed values.
ck_cl_val() {
  local LC_ALL=C k=${1-} v=${2-}
  local to='^([a-z][a-z0-9-]{0,39}|all:[A-Za-z0-9._#@:-]{1,80})$'
  local scope='^[A-Za-z0-9._#@:-]{1,80}$'
  local step='^[0-9]{1,3}$'
  case $k in
    to|via) [[ $v =~ $to ]] ;;
    scope|default) [[ $v =~ $scope ]] ;;
    needs) [[ $v == owner || $v == none ]] ;;
    class) [[ $v == D || $v == G ]] ;;
    due|eta|decide_by) [[ $v =~ $CK_CL_TIME_RE ]] ;;
    re|sup) ck_cl_ref_ok "$v" 1 ;;
    dep) ck_cl_dep_ok "$v" ;;
    model) [[ $v == opus ]] ;;
    by) [[ $v =~ $to || $v == owner || $v == owner-script ]] ;;
    step) [[ $v =~ $step ]] ;;
    *) return 1 ;;
  esac
}

# ck_cl_key_ok FULL KIND KEY: may KEY appear in this form (FULL=1 full, 0 short) for this kind?
ck_cl_key_ok() {
  case $1:$3 in
    1:to|1:scope|1:needs|1:class|1:due|1:eta|1:decide_by|1:default|1:re|1:sup|1:dep|1:model|1:by|1:via) return 0 ;;
    0:to|0:by) return 0 ;;
    0:step)
      if [[ $2 == intent ]]; then return 0; fi
      ;;
  esac
  return 1
}

ck_cl_judge() {
  local LC_ALL=C line=${1-} h1 h2 head has_check=0 toks=() kind full=1 rest=() t key val f miss=''
  local req=()
  local -A seen=()
  CK_CL_FORM='' CK_CL_WHY=''
  if ! ck_cl_text_ok "$line"; then CK_CL_WHY='not an envelope line'; return 1; fi
  # The head is the text before the first " | ", or before a " check=" that comes first.
  h1=${line%%" | "*}
  h2=${line%%" check="*}
  if ((${#h2} < ${#h1})); then
    has_check=1
    head=$h2
  else
    head=$h1
  fi
  if [[ $head == " "* || $head == *" " || $head == *"  "* ]]; then CK_CL_WHY='not an envelope line'; return 1; fi
  IFS=' ' read -ra toks <<<"$head" || true
  if ((${#toks[@]} < 2)); then CK_CL_WHY='not an envelope line'; return 1; fi
  if [[ $CK_CL_KINDS == *" ${toks[0]} "* ]]; then CK_CL_WHY='inverted form'; return 1; fi
  if ! ck_cl_ref_ok "${toks[0]}" 1; then CK_CL_WHY='not an envelope line'; return 1; fi
  kind=${toks[1]}
  if [[ $CK_CL_KINDS != *" $kind "* ]]; then CK_CL_WHY='not an envelope line'; return 1; fi
  rest=("${toks[@]:2}")
  if [[ $CK_CL_SHORT == *" $kind "* ]]; then
    full=0
    for t in ${rest[@]+"${rest[@]}"}; do
      case $t in
        scope=*|needs=*|due=*) full=1 ;;
      esac
    done
  fi
  if ((full && has_check)); then CK_CL_WHY='bad check'; return 1; fi
  # Every token must be an allowed key, once.
  for t in ${rest[@]+"${rest[@]}"}; do
    if [[ $t != *=* ]]; then CK_CL_WHY='bad key'; return 1; fi
    key=${t%%=*}
    if ! ck_cl_key_ok "$full" "$kind" "$key"; then CK_CL_WHY='bad key'; return 1; fi
    if [[ -n ${seen[$key]+x} ]]; then CK_CL_WHY='bad key'; return 1; fi
    seen[$key]=1
  done
  # Then every value must fit its key.
  for t in ${rest[@]+"${rest[@]}"}; do
    key=${t%%=*}
    val=${t#*=}
    if ! ck_cl_val "$key" "$val"; then CK_CL_WHY="bad $key"; return 1; fi
  done
  if ((full)); then req=(to scope needs due by); else req=(by); fi
  for f in "${req[@]}"; do
    if [[ -z ${seen[$f]+x} ]]; then miss+=" $f"; fi
  done
  if [[ -n $miss ]]; then CK_CL_WHY="missing$miss"; return 1; fi
  if ((full)); then CK_CL_FORM=full; else CK_CL_FORM=short; fi
  return 0
}

# ---- settings ------------------------------------------------------------------------------------

ck_cl_bad_outboxes() {
  ck_die 78 "crewline.outboxes must be name=path pairs separated by spaces or commas: a name is a lowercase letter then lowercase letters, digits and -, a path is absolute or starts with ~/"
}

# ck_cl_outboxes: crewline.outboxes into CK_CL_NAMES and CK_CL_PATHS. A bad value is exit 78 and is
# never printed.
ck_cl_outboxes() {
  local LC_ALL=C v tok name path i dup nre='^([a-z][a-z0-9-]{0,39})=(.+)$' toks=()
  CK_CL_NAMES=() CK_CL_PATHS=()
  v=$(crew_setting crewline.outboxes '') || v=''
  v=${v//,/ }
  read -ra toks <<<"$v" || true
  for tok in ${toks[@]+"${toks[@]}"}; do
    [[ $tok =~ $nre ]] || ck_cl_bad_outboxes
    name=${BASH_REMATCH[1]}
    path=${BASH_REMATCH[2]}
    # shellcheck disable=SC2088  # the literal text ~/ is what is matched
    case $path in
      /*) ;;
      '~/'*) path=$HOME/${path#'~/'} ;;
      *) ck_cl_bad_outboxes ;;
    esac
    dup=0
    for ((i = 0; i < ${#CK_CL_NAMES[@]}; i++)); do
      if [[ ${CK_CL_NAMES[i]} == "$name" || ${CK_CL_PATHS[i]} == "$path" ]]; then dup=1; fi
    done
    if ((dup)); then ck_cl_bad_outboxes; fi
    CK_CL_NAMES+=("$name")
    CK_CL_PATHS+=("$path")
  done
}

# ck_cl_share_settings: the share settings into CK_CL_TARGET and CK_CL_DAYS; a bad one is 78 naming the
# key, never the value.
ck_cl_share_settings() {
  local LC_ALL=C v re='^[1-9][0-9]{0,2}$'
  v=$(crew_setting crewline.share_target 95) || v=''
  if [[ $v =~ $re ]] && ((10#$v <= 100)); then CK_CL_TARGET=$((10#$v)); else ck_die 78 "crewline.share_target must be a whole number from 1 to 100"; fi
  v=$(crew_setting crewline.share_days 7) || v=''
  if [[ $v =~ $re ]] && ((10#$v <= 30)); then CK_CL_DAYS=$((10#$v)); else ck_die 78 "crewline.share_days must be a whole number from 1 to 30"; fi
}

# ck_cl_pick NAME: sets CK_CL_PATH, or exits 64 (not a name), 65 (not configured, not a regular file or a
# symlink, or a file that cannot be read; no path is printed). Needs ck_cl_outboxes first.
ck_cl_pick() {
  local n=${1-} i
  ck_cl_name_ok "$n" || ck_die 64 "bad outbox name (a lowercase letter, then lowercase letters, digits and -, 40 at most)"
  for ((i = 0; i < ${#CK_CL_NAMES[@]}; i++)); do
    if [[ ${CK_CL_NAMES[i]} == "$n" ]]; then
      CK_CL_PATH=${CK_CL_PATHS[i]}
      if [[ -f $CK_CL_PATH && ! -L $CK_CL_PATH ]]; then
        [[ -r $CK_CL_PATH ]] || ck_die 65 "the outbox $n cannot be read"
        return 0
      fi
      ck_die 65 "the outbox $n is not a regular file, or is a symlink"
    fi
  done
  ck_die 65 "no outbox named $n in crewline.outboxes"
}

# ---- the files -----------------------------------------------------------------------------------

ck_cl_dir_set() {
  local s
  s=$(ck_state_dir) || exit $?
  CK_CL_DIR=$s/crewline
  ck_cl_state_ok
}

# ck_cl_state_ok: when the crewkit state directory (the parent of CK_CL_DIR) or the crewline state directory
# exists it must be readable and searchable, else exit 1. A missing one is fine (a fresh install).
# Without this a directory at mode 000 reads as "no files", that is, as never switched. No path is printed.
ck_cl_state_ok() {
  local up=${CK_CL_DIR%/*}
  if [[ -e $up ]]; then
    [[ -r $up && -x $up ]] || ck_die 1 "cannot read the crewline state"
  fi
  if [[ -e $CK_CL_DIR ]]; then
    [[ -r $CK_CL_DIR && -x $CK_CL_DIR ]] || ck_die 1 "cannot read the crewline state"
  fi
}

ck_cl_dir_make() {
  { mkdir -p "$CK_CL_DIR" && chmod 700 "$CK_CL_DIR"; } 2>/dev/null || ck_die 1 "cannot create the crewline state directory"
}

# ck_cl_size FILE: CK_CL_SIZE, in bytes.
ck_cl_size() {
  local s
  s=$(wc -c 2>/dev/null <"$1") || ck_die 1 "cannot read the outbox"
  s=${s//[[:space:]]/}
  CK_CL_SIZE=$((10#$s))
}

# ck_cl_nulfree FILE: exit 65 when the file holds a NUL byte (the shell cannot read one, so offsets
# would be wrong). Needs CK_CL_SIZE.
ck_cl_nulfree() {
  local n
  ((CK_CL_SIZE > 0)) || return 0
  n=$(head -c "$CK_CL_SIZE" 2>/dev/null <"$1" | tr -d '\000' | wc -c) || ck_die 1 "cannot read the outbox"
  n=${n//[[:space:]]/}
  ((10#$n == CK_CL_SIZE)) || ck_die 65 "the outbox holds a NUL byte"
}

# ck_cl_span START: the bytes of CK_CL_PATH from START up to CK_CL_SIZE, the size that was checked.
# Prints nothing when there are none (BSD head refuses a count of 0).
ck_cl_span() {
  local n=$((CK_CL_SIZE - $1))
  ((n > 0)) || return 0
  tail -c +"$(($1 + 1))" -- "$CK_CL_PATH" | head -c "$n"
}

# ck_cl_lf_at FILE INDEX: is the byte at INDEX (from 0) a line feed?
ck_cl_lf_at() {
  local h
  h=$(dd if="$1" bs=1 skip="$2" count=1 2>/dev/null | od -An -tx1) || return 1
  h=${h//[[:space:]]/}
  [[ $h == 0a ]]
}

# ck_cl_offset_ok OFF: a plain number, no more than CK_CL_SIZE, at the start of a line.
ck_cl_offset_ok() {
  local LC_ALL=C off=${1-}
  [[ $off =~ $CK_CL_NUM_RE ]] || return 1
  off=$((10#$off))
  if ((off > CK_CL_SIZE)); then return 1; fi
  if ((off == 0)); then return 0; fi
  ck_cl_lf_at "$CK_CL_PATH" $((off - 1))
}

# ck_cl_tsv_write FILE CONTENT: replace FILE with CONTENT, through a temp file in its directory, mode 600.
# The caller has built CONTENT already, so a failed read never gets as far as the file.
ck_cl_tsv_write() {
  local f=$1 tmp
  tmp=$(umask 077 && mktemp "${f%/*}/.tsv.XXXXXX") || return 1
  if printf '%s' "$2" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$f"; then return 0; fi
  rm -f "$tmp"
  return 1
}

# ck_cl_sf_get NAME: the switch record (name, offset, UTC, path). A record file that exists but cannot be
# read is exit 1, never "no record".
ck_cl_sf_get() {
  local f=$CK_CL_DIR/strict-from.tsv n o a p
  [[ -e $f || -L $f ]] || return 1
  [[ -r $f ]] || ck_die 1 "cannot read the crewline switch record"
  while IFS=$'\t' read -r n o a p || [[ -n $n ]]; do
    if [[ $n == "$1" ]]; then
      [[ $o =~ $CK_CL_NUM_RE && $a =~ $CK_CL_TIME_RE && -n $p && $p != *$'\t'* ]] || ck_die 1 "the crewline switch record is damaged"
      CK_CL_SF_OFF=$o
      CK_CL_SF_AT=$a
      CK_CL_SF_PATH=$p
      return 0
    fi
  done <"$f" || ck_die 1 "cannot read the crewline switch record"
  return 1
}

# ck_cl_sf_bind NAME: the record found by ck_cl_sf_get belongs to the file NAME is configured to now
# (CK_CL_PATH). The path is never printed.
ck_cl_sf_bind() {
  [[ $CK_CL_SF_PATH == "$CK_CL_PATH" ]] || ck_die 65 "$1 now points at another file than its switch record"
}

# ck_cl_sf_put NAME OFFSET UTC PATH: add a record (the caller found there was none). A missing final
# line feed on the file is added first.
ck_cl_sf_put() {
  local f=$CK_CL_DIR/strict-from.tsv old=''
  if [[ -e $f || -L $f ]]; then
    [[ -r $f ]] || ck_die 1 "cannot read the crewline switch record"
    old=$(cat -- "$f" 2>/dev/null && printf x) || ck_die 1 "cannot read the crewline switch record"
    old=${old%x}
  fi
  if [[ -n $old && $old != *$'\n' ]]; then old+=$'\n'; fi
  ck_cl_tsv_write "$f" "$old$1"$'\t'"$2"$'\t'"$3"$'\t'"$4"$'\n' || ck_die 1 "cannot write the crewline switch record"
}

# ck_cl_cursor_get NAME: the share cursor row of NAME (name, offset, path): CK_CL_CUR (0 when there is
# none) and CK_CL_CUR_PATH (empty when there is none). A row with a bad offset, a missing or empty path,
# or a tab in the path is damaged: exit 1, and so is a file that exists but cannot be read.
ck_cl_cursor_get() {
  local f=$CK_CL_DIR/cursor.tsv ln n o p
  CK_CL_CUR=0 CK_CL_CUR_PATH=''
  [[ -e $f || -L $f ]] || return 0
  [[ -r $f ]] || ck_die 1 "cannot read the crewline cursor"
  while IFS= read -r ln || [[ -n $ln ]]; do
    IFS=$'\t' read -r n o p <<<"$ln" || true
    if [[ $n == "$1" ]]; then
      [[ $o =~ $CK_CL_NUM_RE && -n $p && $p != *$'\t'* ]] || ck_die 1 "the crewline cursor record is damaged"
      CK_CL_CUR=$((10#$o))
      CK_CL_CUR_PATH=$p
      return 0
    fi
  done <"$f" || ck_die 1 "cannot read the crewline cursor"
  return 0
}

# ck_cl_cur_bind NAME: the row found by ck_cl_cursor_get, when there is one, belongs to the file NAME is
# configured to now (CK_CL_PATH). The path is never printed.
ck_cl_cur_bind() {
  [[ -z $CK_CL_CUR_PATH || $CK_CL_CUR_PATH == "$CK_CL_PATH" ]] || ck_die 65 "$1 now points at another file than its share cursor"
}

# ck_cl_cursor_set NAME OFFSET PATH: replace the NAME row or add it.
ck_cl_cursor_set() {
  local f=$CK_CL_DIR/cursor.tsv ln n o out='' done=0
  if [[ -e $f || -L $f ]]; then
    [[ -r $f ]] || ck_die 1 "cannot read the crewline cursor"
    while IFS= read -r ln || [[ -n $ln ]]; do
      IFS=$'\t' read -r n o <<<"$ln" || true
      if [[ $n == "$1" ]]; then
        if ((! done)); then out+=$1$'\t'$2$'\t'$3$'\n'; fi
        done=1
      else
        out+=$ln$'\n'
      fi
    done <"$f" || ck_die 1 "cannot read the crewline cursor"
  fi
  if ((! done)); then out+=$1$'\t'$2$'\t'$3$'\n'; fi
  ck_cl_tsv_write "$f" "$out" || ck_die 1 "cannot write the crewline cursor"
}

# ck_cl_row_add NAME DAY STRICT OF: add to the (NAME, DAY) row, or make it.
ck_cl_row_add() {
  local f=$CK_CL_DIR/share.tsv ln n d s o out='' done=0 re='^[0-9]{1,12}$' add_s=$3 add_o=$4
  if [[ -e $f || -L $f ]]; then
    [[ -r $f ]] || ck_die 1 "cannot read the crewline share rows"
    while IFS= read -r ln || [[ -n $ln ]]; do
      IFS=$'\t' read -r n d s o <<<"$ln" || true
      if ((! done)) && [[ $n == "$1" && $d == "$2" && $s =~ $re && $o =~ $re ]]; then
        out+=$n$'\t'$d$'\t'$((10#$s + add_s))$'\t'$((10#$o + add_o))$'\n'
        done=1
      else
        out+=$ln$'\n'
      fi
    done <"$f" || ck_die 1 "cannot read the crewline share rows"
  fi
  if ((! done)); then out+=$1$'\t'$2$'\t'$3$'\t'$4$'\n'; fi
  ck_cl_tsv_write "$f" "$out" || ck_die 1 "cannot write the crewline share rows"
}

# ck_cl_rows_check NAME: every share row of NAME has a date and two counts of the right shape, or exit 1.
ck_cl_rows_check() {
  local LC_ALL=C f=$CK_CL_DIR/share.tsv ln n d s o dre='^[0-9]{4}-[0-9]{2}-[0-9]{2}$' nre='^[0-9]{1,12}$'
  [[ -e $f || -L $f ]] || return 0
  [[ -r $f ]] || ck_die 1 "cannot read the crewline share rows"
  while IFS= read -r ln || [[ -n $ln ]]; do
    IFS=$'\t' read -r n d s o <<<"$ln" || true
    if [[ $n == "$1" ]]; then
      [[ $d =~ $dre && $s =~ $nre && $o =~ $nre ]] || ck_die 1 "the crewline share rows are damaged"
    fi
  done <"$f" || ck_die 1 "cannot read the crewline share rows"
  return 0
}

# ---- scan, record and report ---------------------------------------------------------------------

# ck_cl_scan_run NAME START: one "<offset> <status>" line per non-blank complete line from START
# (a line start). A last line with no line feed is not reported. Needs CK_CL_PATH, CK_CL_DIR and
# CK_CL_SIZE; reads no further than CK_CL_SIZE.
ck_cl_scan_run() {
  local LC_ALL=C name=$1 start=$2 line off st sf=0 blank='^[[:space:]]*$'
  if ck_cl_sf_get "$name"; then
    ck_cl_sf_bind "$name"
    sf=1
  fi
  off=$start
  while IFS= read -r line; do
    if [[ ! $line =~ $blank ]]; then
      if ck_cl_judge "$line"; then
        st=strict
      elif ((sf && off >= CK_CL_SF_OFF)); then
        st=malformed
      else
        st=tolerated
      fi
      printf '%s %s\n' "$off" "$st"
    fi
    off=$((off + ${#line} + 1))
  done < <(ck_cl_span "$start")
}

# ck_cl_record NAME: count the complete lines from the cursor into today's row and move the cursor.
# The crewline lock is held and CK_CL_DIR exists. A file shorter than the cursor, or a cursor that is not
# at a line start, counts nothing (a message on stderr, the cursor kept, return 0). The
# cursor's path is compared with the configured one again here, under the lock (65 when it differs).
ck_cl_record() {
  local LC_ALL=C name=$1 start end line n_of=0 n_strict=0 blank='^[[:space:]]*$' iso
  ck_cl_size "$CK_CL_PATH"
  ck_cl_nulfree "$CK_CL_PATH"
  ck_cl_cursor_get "$name"
  ck_cl_cur_bind "$name"
  if ((CK_CL_CUR > CK_CL_SIZE)); then
    printf 'crewline: %s shrank; cursor kept\n' "$name" >&2
    return 0
  fi
  if ! ck_cl_offset_ok "$CK_CL_CUR"; then
    printf 'crewline: %s: cursor not at a line start; cursor kept\n' "$name" >&2
    return 0
  fi
  start=$CK_CL_CUR
  end=$start
  while IFS= read -r line; do
    end=$((end + ${#line} + 1))
    if [[ ! $line =~ $blank ]]; then
      n_of=$((n_of + 1))
      if ck_cl_judge "$line"; then n_strict=$((n_strict + 1)); fi
    fi
  done < <(ck_cl_span "$start")
  iso=$(ck_iso "$(ck_now)")
  if ((n_of > 0)); then ck_cl_row_add "$name" "${iso:0:10}" "$n_strict" "$n_of"; fi
  if ((end != start)); then ck_cl_cursor_set "$name" "$end" "$CK_CL_PATH"; fi
}

# ck_cl_daynum YYYY-MM-DD: CK_CL_DAY, the day number (1970-01-01 is 0).
ck_cl_daynum() {
  local y=$((10#${1:0:4})) m=$((10#${1:5:2})) d=$((10#${1:8:2})) era yoe doy doe mp
  if ((m <= 2)); then y=$((y - 1)); fi
  era=$(((y >= 0 ? y : y - 399) / 400))
  yoe=$((y - era * 400))
  mp=$(((m + 9) % 12))
  doy=$(((153 * mp + 2) / 5 + d - 1))
  doe=$((yoe * 365 + yoe / 4 - yoe / 100 + doy))
  CK_CL_DAY=$((era * 146097 + doe - 719468))
}

# ck_cl_report NAME TARGET DAYS: "<name> <ready|not-ready> run=<k>/<days> last=<date>:<strict>/<of>".
# k counts qualifying day-rows back from the newest. A row that does not qualify stops it, and so does
# a gap of more than 7 days between two rows, or between the newest row and today. Days with no row
# are neutral. A day qualifies when strict*100 >= target*of and of >= 1.
ck_cl_report() {
  local LC_ALL=C name=$1 target=$2 days=$3 f=$CK_CL_DIR/share.tsv ln n d s o iso today k=0 prev dn sv ov state last
  local dates=()
  local -A S=() O=()
  ck_cl_rows_check "$name"
  if [[ -f $f ]]; then
    while IFS= read -r ln || [[ -n $ln ]]; do
      IFS=$'\t' read -r n d s o <<<"$ln" || true
      if [[ $n == "$name" ]]; then
        S[$d]=$(((${S[$d]-0}) + 10#$s))
        O[$d]=$(((${O[$d]-0}) + 10#$o))
      fi
    done <"$f" || ck_die 1 "cannot read the crewline share rows"
  fi
  if ((${#S[@]})); then
    while IFS= read -r d; do dates+=("$d"); done < <(printf '%s\n' "${!S[@]}" | sort -r)
  fi
  iso=$(ck_iso "$(ck_now)")
  today=${iso:0:10}
  last=-
  if ((${#dates[@]})); then
    d=${dates[0]}
    last=$d:${S[$d]}/${O[$d]}
    ck_cl_daynum "$d"
    prev=$CK_CL_DAY
    ck_cl_daynum "$today"
    if ((CK_CL_DAY - prev <= 7)); then
      for d in "${dates[@]}"; do
        ck_cl_daynum "$d"
        dn=$CK_CL_DAY
        if ((prev - dn > 7)); then break; fi
        sv=${S[$d]}
        ov=${O[$d]}
        if ((ov < 1 || sv * 100 < target * ov)); then break; fi
        k=$((k + 1))
        prev=$dn
      done
    fi
  fi
  if ((k >= days)); then state=ready; else state=not-ready; fi
  printf '%s %s run=%s/%s last=%s\n' "$name" "$state" "$k" "$days" "$last"
}

# ck_cl_append_line FILE LINE: an LF first when the file is not empty and does not end in one, then
# the line and its LF, in one write.
ck_cl_append_line() {
  local f=$1 line=$2 pre=''
  ck_cl_size "$f"
  if ((CK_CL_SIZE > 0)) && ! ck_cl_lf_at "$f" $((CK_CL_SIZE - 1)); then pre=$'\n'; fi
  printf '%s%s\n' "$pre" "$line" 2>/dev/null >>"$f"
}
