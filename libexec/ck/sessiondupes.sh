# shellcheck shell=bash
# sessiondupes.sh: the doctor's session-dupes check. Source it after lib/settings.sh, libexec/ck/common.sh
# and libexec/ck/herdr.sh. It only reads; it writes no file.
#
#   ck_sessiondupes     print one line, `<ok|warn|FAIL><TAB><detail>`: whether two live sessions on this host
#                       share an identity, by three views, any finding making it FAIL (findings joined by "; "):
#     herdr      every running herdr session is listed; a live agent is one whose status is not done. Two
#                live agents with one name (case matters), or with one role in CK_SINGLE_HOLDER_ROLES
#     wake.map   one bus session on two lines, or one claude session id on two lines (shown as 8 characters)
#     processes  Linux only: two or more live (not zombie) `claude` processes under CK_PROC_ROOT (default
#                /proc) with one `--resume <id>` or `--resume=<id>` (shown as 8 characters, pids listed)
#   Without herdr, or when herdr cannot be read, the herdr view is skipped with a warn (never a FAIL on its
#   own); the other views still run. Where the process view cannot run (macOS) the line says so: a warn, or
#   the note at the end of a FAIL.

# The roles that one node may hold once. One list, here.
CK_SINGLE_HOLDER_ROLES='lead bridge'

# _sd_join WORDS...: "a", "a and b", "a, b and c".
_sd_join() {
  local n=$# i=0 out='' w
  for w in "$@"; do
    i=$((i + 1))
    if ((i == 1)); then out=$w
    elif ((i == n)); then out+=" and $w"
    else out+=", $w"; fi
  done
  printf '%s' "$out"
}

# _sd_herdr: findings on stdout, one per line; return 3 (and a reason on stdout) when the view cannot run.
_sd_herdr() {
  local rows sname ag all='[]'
  if ! ck_herdr_bin > /dev/null 2>&1; then
    echo 'herdr not available, so the herdr view was not checked'
    return 3
  fi
  rows=$(ck_herdr_sessions 2> /dev/null) || { echo 'herdr cannot be read, so the herdr view was not checked'; return 3; }
  while IFS=$'\t' read -r sname _; do
    [[ -n $sname ]] || continue
    ag=$(ck_herdr_agents "$sname" 2> /dev/null) || { echo 'herdr cannot be read, so the herdr view was not checked'; return 3; }
    all=$(jq -c --arg s "$sname" --argjson a "$ag" '. + [$a[] | .session = $s]' <<< "$all" 2> /dev/null) \
      || { echo 'herdr cannot be read, so the herdr view was not checked'; return 3; }
  done <<< "$rows"
  # shellcheck disable=SC2016  # jq program
  jq -r --arg roles "$CK_SINGLE_HOLDER_ROLES" '
    def who: map("pane \(.pane_id // "?") in herdr session \(.session)") | join(", ");
    [.[] | select(.status != "done")] as $live
    | ( [$live[] | select(.name != null)] | group_by(.name)[] | select(length > 1)
        | "agent name \(.[0].name) is held by \(length) live agents (\(who))" ),
      ( ($roles | split(" ")) as $single | [$live[] | select(.role != null and (.role as $r | $single | index($r)))] | group_by(.role)[] | select(length > 1)
        | "role \(.[0].role) is held by \(length) live agents (\(who))" )' <<< "$all" 2> /dev/null
}

# _sd_wakemap: findings on stdout.
_sd_wakemap() {
  local f line bus sid
  local -a w=()
  local -A bus_n=() sid_buses=()
  local -a order=() sorder=()
  f=$(crew_setting wake.map "$HOME/.config/crewkit/wake.map" 2> /dev/null) || return 0   # settings-keys: wake.map
  # shellcheck disable=SC2088  # the literal ~/ is what is matched
  case $f in
    '~/'*) f=$HOME/${f#'~/'} ;;
  esac
  [[ -f $f && -r $f ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    read -ra w <<< "$line"
    ((${#w[@]} >= 2)) || continue
    [[ ${w[0]} == '#'* ]] && continue
    bus=$(printf '%s' "${w[0]}" | LC_ALL=C tr -cd '[:alnum:]._-' | cut -c1-64)
    sid=${w[1]}
    [[ -n $bus ]] || continue
    [[ -n ${bus_n[$bus]-} ]] || order+=("$bus")
    bus_n[$bus]=$((${bus_n[$bus]:-0} + 1))
    if [[ $sid =~ ^[A-Za-z0-9][A-Za-z0-9._-]{7,127}$ ]]; then
      [[ -n ${sid_buses[$sid]-} ]] || sorder+=("$sid")
      sid_buses[$sid]+="$bus "
    fi
  done < "$f"
  for bus in "${order[@]}"; do
    ((${bus_n[$bus]} > 1)) && echo "wake.map names bus session $bus on ${bus_n[$bus]} lines"
  done
  for sid in "${sorder[@]}"; do
    # shellcheck disable=SC2086
    set -- ${sid_buses[$sid]}
    (($# > 1)) && echo "wake.map gives claude session id ${sid:0:8} to bus sessions $(_sd_join "$@")"
  done
  return 0
}

# _sd_procs: findings on stdout (Linux).
_sd_procs() {
  local root=${CK_PROC_ROOT:-/proc} d pid st id a
  local -a args=() pids=()
  local -A seen=()
  local lines=''
  for d in "$root"/[0-9]*; do
    [[ -d $d ]] || continue
    pid=${d##*/}
    [[ $pid =~ ^[0-9]+$ ]] || continue
    { st=$(< "$d/stat"); } 2> /dev/null || st=''
    st=${st##*) }
    [[ ${st%% *} != Z ]] || continue
    args=()
    { mapfile -d '' -t args < "$d/cmdline"; } 2> /dev/null || continue
    ((${#args[@]} > 0)) || continue
    [[ ${args[0]##*/} == claude ]] || continue
    id=''
    for ((a = 1; a < ${#args[@]}; a++)); do
      case ${args[a]} in
        --resume) id=${args[a + 1]-}; break ;;
        --resume=*) id=${args[a]#--resume=}; break ;;
      esac
    done
    [[ $id =~ ^[A-Za-z0-9][A-Za-z0-9._-]{7,127}$ ]] || continue
    lines+="$id $pid"$'\n'
  done
  [[ -n $lines ]] || return 0
  while read -r id pid; do
    [[ -n ${seen[$id]-} ]] || pids+=("$id")
    seen[$id]+="$pid "
  done < <(printf '%s' "$lines" | sort -k1,1 -k2,2n)
  for id in "${pids[@]}"; do
    # shellcheck disable=SC2086
    set -- ${seen[$id]}
    (($# > 1)) && echo "claude session ${id:0:8} is run by $# processes (pids $(_sd_join "$@"))"
  done
  return 0
}

ck_sessiondupes() {
  local -a real=()
  local line hout hrc herdr_warn='' proc_note='' os
  hout=$(_sd_herdr) && hrc=0 || hrc=$?
  if ((hrc == 3)); then
    herdr_warn=$hout
  else
    while IFS= read -r line; do [[ -n $line ]] && real+=("$line"); done <<< "$hout"
  fi
  while IFS= read -r line; do [[ -n $line ]] && real+=("$line"); done < <(_sd_wakemap)
  os=$(uname -s 2> /dev/null) || os=''
  if [[ $os == Linux ]]; then
    while IFS= read -r line; do [[ -n $line ]] && real+=("$line"); done < <(_sd_procs)
  elif [[ $os == Darwin ]]; then
    proc_note='process view not checked on macOS'
  else
    proc_note='process view not checked on this platform'
  fi
  if ((${#real[@]} > 0)); then
    local d='' i
    for i in "${real[@]}"; do d+="${d:+; }$i"; done
    [[ -z $proc_note ]] || d+="; $proc_note"
    printf 'FAIL\t%s\n' "$d"
  elif [[ -n $herdr_warn ]]; then
    printf 'warn\t%s\n' "$herdr_warn"
  elif [[ -n $proc_note ]]; then
    printf 'warn\t%s\n' "$proc_note"
  else
    printf 'ok\tno two live sessions share a name, single-holder role or session id\n'
  fi
}
