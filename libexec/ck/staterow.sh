# shellcheck shell=bash
# shellcheck disable=SC2034  # the SR_* results are read by libexec/crewkit-staterow
# staterow.sh: the rules of `crewkit staterow`. Sourced after lib/settings.sh and common.sh, by a verb
# that has already set LC_ALL=C (every function here also sets it for itself).
#
# A crew state row is `<key> <owner> <eta> <status...> [title="..."] [link=..] [private=..] next=<text>`.
# This file parses one, judges it (the ETA-slot rules, first flag wins) and builds the owner-waits
# report. Nothing in it ever prints text taken from a row, a state file or a setting value: it prints a
# key only when the key fits CK_SR_KEY_RE, and otherwise fixed words, counts and ages. No row text is
# ever run, evaluated, used as an array subscript or put in arithmetic before it has matched a strict
# digit or word pattern.
#
#   ck_sr_human_get REQUIRE     staterow.human into SR_HUMAN and SR_HL (lower case); unset or empty is
#                               exit 78 when REQUIRE is 1, else both stay empty; a bad value is 78
#   ck_sr_wait_get              staterow.wait_hours into SR_WAIT (default 48), 78 when bad
#   ck_sr_now_get               SR_NOW, the clock as a checked whole number of epoch seconds
#   ck_sr_skip LINE             0 when LINE is blank, whitespace only or a # line (not a row)
#   ck_sr_parse LINE            0 when LINE is a row: SR_KEY SR_OWNER SR_ETARAW SR_ST (status, lower
#                               case) SR_NEXT, and SR_ETA (normalised ETA, or empty) with SR_ETA_T
#   ck_sr_judge                 0 when the parsed row passes, else 1 with SR_WHY and SR_RULE
#   ck_sr_keyout KEY            SR_KO = KEY when it is a safe key, else -
#   ck_sr_check_line LINE       the answer of `check LINE`; returns the exit code
#   ck_sr_check_file PATH       the answer of `check --file PATH`; returns the exit code. It also refuses
#                               a file with no final newline, and a line holding a second row id
#                               (<scope>:<item>@<rev> then an owner token); each counts in the refused total
#   ck_sr_waits PATH RECORD     the owner-waits line; with RECORD=1 first rewrites first-seen.tsv
#
# first-seen.tsv is <state_dir>/staterow/first-seen.tsv, `key<TAB>stamp` lines; the directory is 700,
# the file 600, and a rewrite goes through a temp file in the same directory, then mv. A first-seen path
# that exists and is a symlink or not a regular file is exit 1 and nothing is moved into it. A state file
# holding a NUL byte is exit 65 ("cannot read"), checked before any read loop. `waits --record` takes no
# lock: the last writer wins.

CK_SR_USAGE='usage: crewkit staterow check LINE | check --file PATH | waits PATH [--record]'
CK_SR_UNP="row not parseable: want '<key> <owner> <eta> <status> next=<text>'"
CK_SR_KEY_RE='^[A-Za-z0-9][A-Za-z0-9._#:@-]{0,79}$'
CK_SR_GLUE_RE='([A-Za-z0-9][A-Za-z0-9._#-]*:[A-Za-z0-9._#-]+@[A-Za-z0-9-]+) [^ ]+ '
CK_SR_HUMAN_RE='^[A-Za-z][A-Za-z0-9-]{0,39}$'
CK_SR_CAD_RE='^(daily|every-[A-Za-z0-9_]+)$'
CK_SR_BLK_RE='^(blocked-on|parked)-[A-Za-z0-9._-]+$'
CK_SR_DATE_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
CK_SR_STAMP_RE='^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2})Z$'
SR_HUMAN='' SR_HL='' SR_WAIT=48 SR_NOW='' SR_S='' SR_EP=0 SR_KO='' SR_STAMP=''
SR_KEY='' SR_OWNER='' SR_ETARAW='' SR_ST='' SR_NEXT='' SR_ETA='' SR_ETA_T='' SR_WHY='' SR_RULE=''
SR_DATA='' SR_FSD='' SR_FSF='' SR_FS_OLD=''

# ck_sr_die CODE MSG: "crewkit staterow: MSG" on stderr, exit CODE.
ck_sr_die() {
  printf 'crewkit staterow: %s\n' "$2" >&2
  exit "$1"
}

# ---- settings ------------------------------------------------------------------------------------

ck_sr_human_get() {
  local LC_ALL=C v
  SR_HUMAN='' SR_HL=''
  v=$(crew_setting staterow.human '') || v=''
  if [[ -z $v ]]; then
    if (($1)); then ck_sr_die 78 "waits needs the owner's name: set staterow.human in ~/.claude/crewkit.md"; fi
    return 0
  fi
  [[ $v =~ $CK_SR_HUMAN_RE ]] || ck_sr_die 78 'setting staterow.human must match ^[A-Za-z][A-Za-z0-9-]{0,39}$'
  SR_HUMAN=$v
  SR_HL=${v,,}
}

ck_sr_wait_get() {
  local LC_ALL=C v re='^[0-9]{1,3}$'
  v=$(crew_setting staterow.wait_hours '') || v=''
  if [[ -z $v ]]; then SR_WAIT=48; return 0; fi
  if [[ $v =~ $re ]] && ((10#$v >= 1 && 10#$v <= 720)); then
    SR_WAIT=$((10#$v))
  else
    ck_sr_die 78 'setting staterow.wait_hours must be an integer from 1 to 720'
  fi
}

# ck_sr_now_get: CK_NOW (tests) or the real clock, as digits only.
ck_sr_now_get() {
  local LC_ALL=C n re='^[0-9]{1,12}$'
  n=$(ck_now)
  [[ $n =~ $re ]] || ck_die 64 "CK_NOW is not a number of epoch seconds"
  SR_NOW=$((10#$n))
}

# ---- time ----------------------------------------------------------------------------------------

# ck_sr_stamp_parse STAMP: 0 when STAMP is YYYY-MM-DDTHH:MMZ and a real date and time (year 1 or
# later); SR_EP is then its epoch seconds. Every number is taken from the pattern's digit groups.
ck_sr_stamp_parse() {
  local LC_ALL=C s=${1-} y m d h mi dim era yoe doy doe mp
  [[ $s =~ $CK_SR_STAMP_RE ]] || return 1
  y=$((10#${BASH_REMATCH[1]})) m=$((10#${BASH_REMATCH[2]})) d=$((10#${BASH_REMATCH[3]}))
  h=$((10#${BASH_REMATCH[4]})) mi=$((10#${BASH_REMATCH[5]}))
  if ((y < 1 || m < 1 || m > 12 || d < 1 || h > 23 || mi > 59)); then return 1; fi
  case $m in
    4 | 6 | 9 | 11) dim=30 ;;
    2) if ((y % 4 == 0 && (y % 100 != 0 || y % 400 == 0))); then dim=29; else dim=28; fi ;;
    *) dim=31 ;;
  esac
  if ((d > dim)); then return 1; fi
  if ((m <= 2)); then
    y=$((y - 1))
    mp=$((m + 9))
  else
    mp=$((m - 3))
  fi
  era=$((y / 400))
  yoe=$((y - era * 400))
  doy=$(((153 * mp + 2) / 5 + d - 1))
  doe=$((yoe * 365 + yoe / 4 - yoe / 100 + doy))
  SR_EP=$(((era * 146097 + doe - 719468) * 86400 + h * 3600 + mi * 60))
}

# ck_sr_fmt EPOCH: SR_S = YYYY-MM-DDTHH:MMZ (EPOCH is a checked, non-negative whole number).
ck_sr_fmt() {
  local e=$1 days secs z era doe yoe y doy mp d m
  days=$((e / 86400))
  secs=$((e % 86400))
  z=$((days + 719468))
  era=$((z / 146097))
  doe=$((z - era * 146097))
  yoe=$(((doe - doe / 1460 + doe / 36524 - doe / 146096) / 365))
  y=$((yoe + era * 400))
  doy=$((doe - (365 * yoe + yoe / 4 - yoe / 100)))
  mp=$(((5 * doy + 2) / 153))
  d=$((doy - (153 * mp + 2) / 5 + 1))
  if ((mp < 10)); then m=$((mp + 3)); else m=$((mp - 9)); fi
  if ((m <= 2)); then y=$((y + 1)); fi
  printf -v SR_S '%04d-%02d-%02dT%02d:%02dZ' "$y" "$m" "$d" $((secs / 3600)) $((secs % 3600 / 60))
}

# ---- the row -------------------------------------------------------------------------------------

# ck_sr_trim TEXT: SR_S = TEXT without leading and trailing whitespace.
ck_sr_trim() {
  local LC_ALL=C s=${1-}
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  SR_S=$s
}

# ck_sr_cut TEXT WORD: SR_S = TEXT without every `WORD=<non-space>` that does not sit inside a longer
# word (the port of \bWORD=\S+).
ck_sr_cut() {
  local LC_ALL=C s=${1-} re m p
  re="(^|[^A-Za-z0-9_])$2=[^[:space:]]+"
  while [[ $s =~ $re ]]; do
    m=${BASH_REMATCH[0]}
    p=${BASH_REMATCH[1]}
    s=${s/"$m"/"$p"}
  done
  SR_S=$s
}

# ck_sr_skip LINE: blank, whitespace only, or a first character of #.
ck_sr_skip() {
  local LC_ALL=C blank='^[[:space:]]*$'
  if [[ ${1-} == '#'* ]]; then return 0; fi
  [[ ${1-} =~ $blank ]]
}

ck_sr_parse() {
  local LC_ALL=C line=${1-} head nx='' toks=() i s='' eta tre='title="[^"]*"'
  SR_KEY='' SR_OWNER='' SR_ETARAW='' SR_ST='' SR_NEXT='' SR_ETA='' SR_ETA_T=''
  if ck_sr_skip "$line"; then return 1; fi
  if [[ $line == *' next='* ]]; then
    head=${line%%' next='*}
    nx=${line#*' next='}
  else
    head=$line
  fi
  ck_sr_trim "$nx"
  SR_NEXT=$SR_S
  IFS=$' \t\n' read -rd '' -a toks <<<"$head" || true
  if ((${#toks[@]} < 4)); then return 1; fi
  SR_KEY=${toks[0]}
  SR_OWNER=${toks[1]}
  SR_ETARAW=${toks[2]}
  for ((i = 3; i < ${#toks[@]}; i++)); do s+=${toks[i]}' '; done
  while [[ $s =~ $tre ]]; do
    s=${s/"${BASH_REMATCH[0]}"/}
  done
  ck_sr_cut "$s" link
  ck_sr_cut "$SR_S" private
  ck_sr_trim "$SR_S"
  SR_ST=${SR_S,,}
  eta=$SR_ETARAW
  if [[ $eta =~ $CK_SR_DATE_RE ]]; then eta=${eta}T23:59Z; fi
  if ck_sr_stamp_parse "$eta"; then
    SR_ETA=$eta
    SR_ETA_T=$SR_EP
  fi
  return 0
}

# ck_sr_signal: the owner is the human, or the status names the human as a whole word.
ck_sr_signal() {
  local LC_ALL=C re
  [[ -n $SR_HL ]] || return 1
  re='(^|[^A-Za-z0-9_])'"$SR_HL"'($|[^A-Za-z0-9_])'
  if [[ ${SR_OWNER,,} == "$SR_HL" || $SR_ST =~ $re ]]; then return 0; fi
  return 1
}

# ck_sr_exempt: the owner exemption of the row: a signal, or the next text says the human runs it.
ck_sr_exempt() {
  local LC_ALL=C re
  [[ -n $SR_HL ]] || return 1
  if ck_sr_signal; then return 0; fi
  re='(^|[^A-Za-z0-9_])'"$SR_HUMAN"' (re-?runs?|runs?|types|says|decides|stores)($|[^A-Za-z0-9_])'
  [[ $SR_NEXT =~ $re ]]
}

# ck_sr_waiting: the row waits on the human: a signal, or the ETA slot names the human.
ck_sr_waiting() {
  local LC_ALL=C re eta=${SR_ETARAW,,}
  [[ -n $SR_HL ]] || return 1
  if ck_sr_signal; then return 0; fi
  re='^(blocked|parked)(-on)?-'"$SR_HL"'(-.*)?$'
  [[ $eta =~ $re ]]
}

ck_sr_flag() {
  SR_WHY=$1
  SR_RULE=$2
}

# ck_sr_judge: the rules, in order; the first flag wins. SR_NOW must be set.
ck_sr_judge() {
  local LC_ALL=C st=$SR_ST eta=$SR_ETARAW
  SR_WHY='' SR_RULE=''
  if ck_sr_exempt; then return 0; fi
  # No owner is refused before the cadence and parked exits.
  case $SR_OWNER in
    - | [Nn][Oo][Nn][Ee] | '')
      ck_sr_flag 'no owner' owner-required
      return 1
      ;;
  esac
  if [[ $eta =~ $CK_SR_CAD_RE && ($st == running || $st == watching) ]]; then return 0; fi
  case $st in
    parked | paused | watching)
      if [[ -n $SR_ETA ]]; then return 0; fi
      ck_sr_flag 'parked with no ETA' parked-needs-eta
      return 1
      ;;
  esac
  if [[ $st == blocked ]]; then
    if [[ $eta =~ $CK_SR_BLK_RE ]]; then return 0; fi
    if [[ -z $SR_ETA ]]; then
      ck_sr_flag 'blocked with no stated blocker' blocked-needs-blocker
      return 1
    fi
  fi
  case $st in
    landed | done | published | released) return 0 ;;
    approved | green)
      if [[ -z $SR_ETA ]]; then
        ck_sr_flag "$st with no ETA" done-needs-eta
        return 1
      fi
      if ((SR_ETA_T < SR_NOW)); then
        ck_sr_flag "$st with a past ETA $SR_ETA" done-needs-eta
        return 1
      fi
      return 0
      ;;
  esac
  if [[ -z $SR_ETA ]]; then
    ck_sr_flag 'no ETA' eta-required
    return 1
  fi
  if ((SR_ETA_T < SR_NOW)); then
    ck_sr_flag "ETA $SR_ETA is past" eta-not-past
    return 1
  fi
  return 0
}

# ck_sr_keyout KEY: SR_KO is KEY when it is a safe key, else -.
ck_sr_keyout() {
  local LC_ALL=C
  if [[ ${1-} =~ $CK_SR_KEY_RE ]]; then SR_KO=$1; else SR_KO=-; fi
}

# ---- the files -----------------------------------------------------------------------------------

# ck_sr_read PATH: SR_DATA = the whole file, or exit 65 when it is not a readable regular file.
ck_sr_read() {
  local p=${1-} d n1 n2
  [[ -f $p ]] || ck_sr_die 65 "cannot read the state file"
  n1=$(wc -c 2>/dev/null <"$p") || ck_sr_die 65 "cannot read the state file"
  n2=$(tr -d '\000' 2>/dev/null <"$p" | wc -c) || ck_sr_die 65 "cannot read the state file"
  if ((n1 != n2)); then ck_sr_die 65 "cannot read the state file"; fi
  d=$(cat -- "$p" 2>/dev/null && printf x) || ck_sr_die 65 "cannot read the state file"
  SR_DATA=${d%x}
}

ck_sr_check_line() {
  ck_sr_now_get
  if ! ck_sr_parse "$1"; then
    printf 'refused -: %s (row-grammar)\n' "$CK_SR_UNP"
    return 65
  fi
  if ck_sr_judge; then
    printf 'ok\n'
    return 0
  fi
  ck_sr_keyout "$SR_KEY"
  printf 'refused %s: %s (%s)\n' "$SR_KO" "$SR_WHY" "$SR_RULE"
  return 65
}

ck_sr_check_file() {
  local LC_ALL=C line lno=0 checked=0 refused=0 seen=$'\n' k1 k2 rest
  ck_sr_read "$1"
  ck_sr_now_get
  if [[ -n $SR_DATA && $SR_DATA != *$'\n' ]]; then
    printf 'refused file: no final newline (final-newline)\n'
    refused=$((refused + 1))
  fi
  while IFS= read -r line || [[ -n $line ]]; do
    lno=$((lno + 1))
    if ck_sr_skip "$line"; then continue; fi
    if ! ck_sr_parse "$line"; then
      checked=$((checked + 1))
      refused=$((refused + 1))
      printf 'refused line-%d: %s (row-grammar)\n' "$lno" "$CK_SR_UNP"
      continue
    fi
    rest=${line#*"$SR_KEY"}
    if [[ $rest =~ $CK_SR_GLUE_RE ]]; then
      k2=${BASH_REMATCH[1]}
      ck_sr_keyout "$SR_KEY"
      k1=$SR_KO
      ck_sr_keyout "$k2"
      printf 'refused line-%d: two row ids on one line, %s and %s (glued-row)\n' "$lno" "$k1" "$SR_KO"
      refused=$((refused + 1))
    fi
    if [[ $seen == *$'\n'"$SR_KEY"$'\n'* ]]; then continue; fi
    seen+=$SR_KEY$'\n'
    checked=$((checked + 1))
    if ! ck_sr_judge; then
      refused=$((refused + 1))
      ck_sr_keyout "$SR_KEY"
      printf 'refused %s: %s (%s)\n' "$SR_KO" "$SR_WHY" "$SR_RULE"
    fi
  done <<<"$SR_DATA"
  printf 'checked %d rows, %d refused\n' "$checked" "$refused"
  if ((refused > 0)); then return 65; fi
  return 0
}

# ck_sr_dir_get: SR_FSD and SR_FSF from state_dir. Creates nothing.
ck_sr_dir_get() {
  local d
  d=$(crew_setting state_dir "$HOME/.local/state/crewkit") || d=''
  # shellcheck disable=SC2088  # the literal text ~/ is what is matched
  case $d in
    '~') d=$HOME ;;
    '~/'*) d=$HOME/${d#'~/'} ;;
    '~'*) ck_sr_die 78 "state_dir: ~user is not supported" ;;
  esac
  [[ $d == /* ]] || ck_sr_die 78 "state_dir must be an absolute path (or start with ~/)"
  SR_FSD=$d/staterow
  SR_FSF=$d/staterow/first-seen.tsv
}

# ck_sr_fs_load: SR_FS_OLD = the valid lines of first-seen.tsv as "\nkey<TAB>stamp\n..." (the first valid
# line of a key). A missing, unreadable or odd file is empty; a line that is not key TAB stamp is ignored.
ck_sr_fs_load() {
  local LC_ALL=C line k s d map=$'\n' ns='^[^[:space:]]+$' tab=$'\t'
  SR_FS_OLD=$map
  [[ -f $SR_FSF ]] || return 0
  d=$(cat -- "$SR_FSF" 2>/dev/null && printf x) || return 0
  d=${d%x}
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == *"$tab"* ]] || continue
    k=${line%%"$tab"*}
    s=${line#*"$tab"}
    [[ $k =~ $ns ]] || continue
    ck_sr_stamp_parse "$s" || continue
    if [[ $map == *$'\n'"$k$tab"* ]]; then continue; fi
    map+=$k$tab$s$'\n'
  done <<<"$d"
  SR_FS_OLD=$map
}

# ck_sr_fs_get MAP KEY: SR_STAMP = the stamp of KEY in MAP, or return 1.
ck_sr_fs_get() {
  local tab=$'\t' rest
  [[ $1 == *$'\n'"$2$tab"* ]] || return 1
  rest=${1#*$'\n'"$2$tab"}
  SR_STAMP=${rest%%$'\n'*}
}

# ck_sr_fs_write CONTENT: replace first-seen.tsv through a temp file in its directory, mode 600, in a
# directory of mode 700.
ck_sr_fs_write() {
  local tmp
  ck_state_dir >/dev/null
  { (umask 077 && mkdir -p "$SR_FSD") && chmod 700 "$SR_FSD"; } 2>/dev/null || ck_sr_die 1 "cannot create the staterow state directory"
  if [[ -L $SR_FSF || (-e $SR_FSF && ! -f $SR_FSF) ]]; then ck_sr_die 1 "cannot write the first-seen file"; fi
  tmp=$(umask 077 && mktemp "$SR_FSD/.tsv.XXXXXX") || ck_sr_die 1 "cannot write the first-seen file"
  if printf '%s' "$1" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$SR_FSF"; then return 0; fi
  rm -f "$tmp"
  ck_sr_die 1 "cannot write the first-seen file"
}

# ck_sr_waits PATH RECORD: the owner-waits line (or nothing). Settings are already read.
ck_sr_waits() {
  local LC_ALL=C line i j n h t diff map tab=$'\t' seen=$'\n' out='' body='' sorted
  local WK=() WE=() LH=() LK=()
  ck_sr_read "$1"
  ck_sr_now_get
  ck_sr_fs_load
  while IFS= read -r line || [[ -n $line ]]; do
    if ck_sr_skip "$line"; then continue; fi
    ck_sr_parse "$line" || continue
    if [[ $seen == *$'\n'"$SR_KEY"$'\n'* ]]; then continue; fi
    seen+=$SR_KEY$'\n'
    ck_sr_waiting || continue
    WK+=("$SR_KEY")
    WE+=("$SR_ETA_T")
  done <<<"$SR_DATA"
  n=${#WK[@]}
  map=$SR_FS_OLD
  if (($2)); then
    ck_sr_fmt "$SR_NOW"
    map=$'\n'
    for ((i = 0; i < n; i++)); do
      if ck_sr_fs_get "$SR_FS_OLD" "${WK[i]}"; then
        map+=${WK[i]}$tab$SR_STAMP$'\n'
        body+=${WK[i]}$tab$SR_STAMP$'\n'
      else
        map+=${WK[i]}$tab$SR_S$'\n'
        body+=${WK[i]}$tab$SR_S$'\n'
      fi
    done
    sorted=''
    if [[ -n $body ]]; then
      sorted=$(printf '%s' "$body" | LC_ALL=C sort -t "$tab" -k1,1) || ck_sr_die 1 "cannot sort the first-seen rows"
      sorted+=$'\n'
    fi
    ck_sr_fs_write "$sorted"
  fi
  for ((i = 0; i < n; i++)); do
    if [[ -n ${WE[i]} ]]; then
      t=${WE[i]}
    elif ck_sr_fs_get "$map" "${WK[i]}" && ck_sr_stamp_parse "$SR_STAMP"; then
      t=$SR_EP
    else
      continue
    fi
    diff=$((SR_NOW - t))
    if ((diff >= 0)); then h=$((diff / 3600)); else h=$((-((3599 - diff) / 3600))); fi
    if ((h > SR_WAIT)); then
      j=${#LH[@]}
      while ((j > 0 && LH[j - 1] < h)); do
        LH[j]=${LH[j - 1]}
        LK[j]=${LK[j - 1]}
        j=$((j - 1))
      done
      LH[j]=$h
      LK[j]=${WK[i]}
    fi
  done
  if ((${#LH[@]} == 0)); then return 0; fi
  for ((i = 0; i < ${#LH[@]}; i++)); do
    ck_sr_keyout "${LK[i]}"
    out+=${out:+, }$SR_KO' '$((LH[i] / 24))d
  done
  printf 'owner-waits: %d older than %dh: %s\n' "${#LH[@]}" "$SR_WAIT" "$out"
}
