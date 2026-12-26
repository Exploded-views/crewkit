# shellcheck shell=bash
# nodestack.sh: the node stack's two files, read by `crewkit node stack` and by `crewkit doctor`, so
# the doctor's node-stack line is the verb's line by construction. Source it after
# libexec/ck/common.sh. It sets no shell option, runs no command but cat, and starts no tool.
#
# The files (docs/net.md):
#
#   docker/node-stack.env            NODE_STACK_TAILNET_IMAGE=VALUE and NODE_STACK_CREW_IMAGE=VALUE, plus
#                                    blank and # comment lines. VALUE is NAME@sha256:<64 lowercase hex>
#                                    (NAME: [a-z0-9._/-] starting with a letter or digit, optionally
#                                    host:port/ first, no tag) or UNPINNED.
#   docker/node-stack.compose.yml    the compose template: an allowlist, one grammar of line shapes
#                                    (below). Every other line is refused. tools/lint-skills.py holds
#                                    the same grammar.
#
# The template grammar. Every byte is printable ASCII or a line feed, except the trailing tabs an
# image line may keep. Blank lines and # comments go anywhere. Every other line has an even indent and
# no trailing blank (an image line may keep trailing spaces or tabs). NAME is [a-z][a-z0-9_-]*.
#
#   indent 0   services:  |  volumes:                       each at most once
#   indent 2   NAME:                                        a service, or a declared volume; each
#                                                           name given once in its block
#   indent 4   under a service, each key at most once:
#                image: ${NODE_STACK_TAILNET_IMAGE}  in the tailnet service
#                image: ${NODE_STACK_CREW_IMAGE}     in the crew service       (each required)
#                network_mode: "service:tailnet"     in the crew service only  (required there)
#                environment:
#                volumes:
#   indent 6   under environment:   - TS_USERSPACE=true
#              under volumes:       - NAME:/PATH            NAME declared under the top-level volumes:;
#                                                           PATH of [A-Za-z0-9._/-], no .. or empty
#                                                           segment, no trailing slash
#
# The stack's own shape, on top of the line shapes:
#   1. The only services are tailnet and crew, and both must be present.
#   2. Each service has its own image variable, and must have that line.
#   3. network_mode appears only in the crew service, only as "service:tailnet", and is required there.
#   4. The tailnet service must have the environment item TS_USERSPACE=true (one under the crew
#      service does not count).
#   5. The tailnet service mounts only the volume tailnet-state; the crew service may not mount it.
#   6. A top-level volumes: block must exist.
# A refusal about something missing carries no line number, except a missing image line, which names
# its service's line.
#
# Every function returns 65 on bad data and leaves one line, with no newline, in CK_NS_ERR
# (ck_ns_template_load returns 1 when the template cannot be read after all). No status or error line
# prints a value from the pins file; an error about the template may quote a short stripped piece of
# the offending template text (an image name up to the @ sign, a host path, a variable name). The
# functions set globals, so call them in the current shell, not in $(...).
#
#   ck_ns_pins_load FILE        read and check the pins file. On 0: CK_NS_TAILNET and CK_NS_CREW hold
#                               the two values (UNPINNED or a digest reference); CK_NS_UNPINNED names
#                               the UNPINNED ones as "tailnet, crew" (empty when both are pinned) and
#                               CK_NS_UNPINNED_KEYS as their keys.
#   ck_ns_check_line FILE       print the one line `crewkit node stack check` prints: ok, warn or FAIL
#                               node-stack: ...; return 0, or 65 for FAIL.
#   ck_ns_template_load FILE    read the template into CK_NS_TPL and check it against the grammar.
#   ck_ns_render                print CK_NS_TPL with the two variables replaced by the pinned values
#                               (after both loads, and only when nothing is UNPINNED).

# shellcheck disable=SC2034  # the globals below are read by the verb and the doctor
CK_NS_ERR='' CK_NS_TAILNET='' CK_NS_CREW='' CK_NS_UNPINNED='' CK_NS_UNPINNED_KEYS='' CK_NS_TPL=''

_CK_NS_RE_LINE='^([A-Z][A-Z0-9_]*)=(.*)$'
_CK_NS_RE_IMAGE='^([a-z0-9.-]+:[0-9]{1,5}/)?[a-z0-9][a-z0-9._/-]*@sha256:[0-9a-f]{64}$'
# shellcheck disable=SC2016  # the text ${...} is what is matched
_CK_NS_VT='${NODE_STACK_TAILNET_IMAGE}'
# shellcheck disable=SC2016
_CK_NS_VC='${NODE_STACK_CREW_IMAGE}'
# Named refusals, one regex each, run before the grammar so the common mistakes get their own text.
# Matched against the line with a space on each side.
_CK_NS_RE_OPTION='[^A-Za-z0-9_](privileged|devices|cap_add|env_file|ports)[^A-Za-z0-9_]'
_CK_NS_RE_HOST=$'[^A-Za-z0-9_](network_mode|pid|ipc)["\']?[[:space:]]*:[[:space:]]*["\']?host[^A-Za-z0-9_-]'
_CK_NS_RE_MOUNT=$'^[[:space:]]*-[[:space:]]+["\']?(([.][.]?/|/|~)[^:"\' ]*):'
_CK_NS_RE_SOURCE=$'[^A-Za-z0-9_]source["\']?[[:space:]]*:[[:space:]]*["\']?([.][.]?/|/|~)'
_CK_NS_RE_BIND=$'[^A-Za-z0-9_]type["\']?[[:space:]]*:[[:space:]]*["\']?bind[^A-Za-z0-9_]'
_CK_NS_RE_IMAGELINE=$'^[[:space:]]*(-[[:space:]]+)?["\']?image["\']?[[:space:]]*:(.*)$'
_CK_NS_RE_VAR='[$][{]?([A-Za-z_][A-Za-z0-9_]*)'
# The grammar. All are matched under LC_ALL=C, so the ranges are byte ranges.
_CK_NS_RE_BYTE='[^ -~]'
_CK_NS_RE_IMAGEBLANK=$'^(    image: [^ \t]+)[ \t]+$'
_CK_NS_RE_NAME='^([a-z][a-z0-9_-]*):$'
_CK_NS_RE_ITEM='^- ([a-z][a-z0-9_-]*):(/[A-Za-z0-9._/-]+)$'

ck_ns_pins_load() {
  local LC_ALL=C f=${1-} line n=0 key val seen=' ' missing='' pre
  CK_NS_ERR='' CK_NS_TAILNET='' CK_NS_CREW='' CK_NS_UNPINNED='' CK_NS_UNPINNED_KEYS=''
  if [[ ! -f $f || ! -r $f ]]; then
    CK_NS_ERR='the pins file cannot be read (missing, unreadable or not a regular file)'
    return 65
  fi
  # read -d '' succeeds only when it meets a NUL byte (the loop below would drop it)
  if IFS= read -r -d '' pre <"$f"; then
    pre=${pre//[!$'\n']/}
    CK_NS_ERR="line $((${#pre} + 1)): a NUL byte"
    return 65
  fi
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    if [[ $line == *$'\r'* ]]; then
      CK_NS_ERR="line $n: CR line ending (use LF)"
      return 65
    fi
    if [[ -z $line || $line == '#'* ]]; then continue; fi
    if [[ ! $line =~ $_CK_NS_RE_LINE ]]; then
      CK_NS_ERR="line $n: not KEY=VALUE, a comment or a blank line"
      return 65
    fi
    key=${BASH_REMATCH[1]} val=${BASH_REMATCH[2]}
    case $key in
      NODE_STACK_TAILNET_IMAGE | NODE_STACK_CREW_IMAGE) ;;
      *)
        CK_NS_ERR="line $n: unknown key ${key:0:40}"
        return 65
        ;;
    esac
    if [[ $seen == *" $key "* ]]; then
      CK_NS_ERR="line $n: duplicate key $key"
      return 65
    fi
    seen+="$key "
    if [[ $val != UNPINNED && ! $val =~ $_CK_NS_RE_IMAGE ]]; then
      CK_NS_ERR="line $n: $key must be NAME@sha256:<64 lowercase hex> (no tag, no spaces) or UNPINNED"
      return 65
    fi
    if [[ $key == NODE_STACK_TAILNET_IMAGE ]]; then CK_NS_TAILNET=$val; else CK_NS_CREW=$val; fi
  done <"$f"
  [[ $seen == *" NODE_STACK_TAILNET_IMAGE "* ]] || missing+=" NODE_STACK_TAILNET_IMAGE"
  [[ $seen == *" NODE_STACK_CREW_IMAGE "* ]] || missing+=" NODE_STACK_CREW_IMAGE"
  if [[ -n $missing ]]; then
    CK_NS_ERR="missing key:$missing"
    return 65
  fi
  if [[ $CK_NS_TAILNET == UNPINNED ]]; then
    CK_NS_UNPINNED=tailnet CK_NS_UNPINNED_KEYS=NODE_STACK_TAILNET_IMAGE
  fi
  if [[ $CK_NS_CREW == UNPINNED ]]; then
    CK_NS_UNPINNED+="${CK_NS_UNPINNED:+, }crew"
    CK_NS_UNPINNED_KEYS+="${CK_NS_UNPINNED_KEYS:+, }NODE_STACK_CREW_IMAGE"
  fi
  return 0
}

ck_ns_check_line() {
  if ! ck_ns_pins_load "${1-}"; then
    printf 'FAIL node-stack: %s\n' "$CK_NS_ERR"
    return 65
  fi
  if [[ -n $CK_NS_UNPINNED ]]; then
    printf 'warn node-stack: not pinned yet (%s)\n' "$CK_NS_UNPINNED"
  else
    printf 'ok node-stack: pinned (2 images)\n'
  fi
  return 0
}

# _ck_ns_refuse LINE WHAT: the template refuses WHAT at LINE (LINE empty for something missing, which
# has no line). Always returns 65.
_ck_ns_refuse() {
  if [[ -n $1 ]]; then
    CK_NS_ERR="the template refuses $2 (line $1)"
  else
    CK_NS_ERR="the template refuses $2"
  fi
  return 65
}

# _ck_ns_grammar: check CK_NS_TPL against the allowlist (the grammar at the top of this file). Called
# by ck_ns_template_load, under its LC_ALL=C. No refusal text carries anything from the template.
_ck_ns_grammar() {
  local line body text indent n=0 top='' tops=' ' block='' svc=0 keys=' ' key services=' ' declared=' ' path i
  local cur='' img='' vol tflag=0 netok=0
  local -a names=() lines=()
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    body=$line
    if [[ $line =~ $_CK_NS_RE_IMAGEBLANK ]]; then body=${BASH_REMATCH[1]}; fi
    if [[ $body =~ $_CK_NS_RE_BYTE ]]; then
      _ck_ns_refuse "$n" "a byte that is not printable ASCII" || return
    fi
    indent=${body%%[! ]*}
    text=${body:${#indent}}
    indent=${#indent}
    if [[ -z $body || $text == '#'* ]]; then continue; fi
    if ((indent % 2)); then
      _ck_ns_refuse "$n" "an odd indent" || return
    fi
    if [[ $body == *' ' ]]; then
      _ck_ns_refuse "$n" "a trailing blank" || return
    fi
    # a service ends at the next line that is not indented under it
    if ((indent <= 2 && svc)); then
      if [[ $keys != *" image "* ]]; then
        _ck_ns_refuse "$svc" "the $cur service must have image: $img" || return
      fi
      svc=0
    fi
    if ((indent <= 4)); then block=''; fi
    if ((indent == 0)); then
      if [[ $text != services: && $text != volumes: ]]; then
        _ck_ns_refuse "$n" "a top-level line other than services: and volumes:" || return
      fi
      if [[ $tops == *" $text "* ]]; then
        _ck_ns_refuse "$n" "a second top-level block of the same name" || return
      fi
      tops+="$text "
      top=$text
    elif ((indent == 2)) && [[ -n $top ]]; then
      if [[ ! $text =~ $_CK_NS_RE_NAME ]]; then
        _ck_ns_refuse "$n" "a line that is not a bare name" || return
      fi
      if [[ $top == services: ]]; then
        cur=${BASH_REMATCH[1]}
        if [[ $cur != tailnet && $cur != crew ]]; then
          _ck_ns_refuse "$n" "a service other than tailnet and crew" || return
        fi
        if [[ $services == *" $cur "* ]]; then
          _ck_ns_refuse "$n" "a name given twice in one block" || return
        fi
        services+="$cur "
        if [[ $cur == tailnet ]]; then img=$_CK_NS_VT; else img=$_CK_NS_VC; fi
        svc=$n keys=' '
      else
        if [[ $declared == *" ${BASH_REMATCH[1]} "* ]]; then
          _ck_ns_refuse "$n" "a name given twice in one block" || return
        fi
        declared+="${BASH_REMATCH[1]} "
      fi
    elif ((indent == 4 && svc)); then
      if [[ $text == "image: $_CK_NS_VT" || $text == "image: $_CK_NS_VC" ]]; then
        if [[ $text != "image: $img" ]]; then
          _ck_ns_refuse "$n" "the $cur service must have image: $img" || return
        fi
        key=image
      elif [[ $cur == crew && $text == 'network_mode: "service:tailnet"' ]]; then
        key=network netok=1
      elif [[ $cur == crew && $text == network_mode:* ]]; then
        _ck_ns_refuse "$n" 'the crew service must have network_mode: "service:tailnet"' || return
      elif [[ $text == environment: || $text == volumes: ]]; then
        key=${text%:} block=${text%:}
      else
        _ck_ns_refuse "$n" "a service line outside the allowed shapes" || return
      fi
      if [[ $keys == *" $key "* ]]; then
        _ck_ns_refuse "$n" "a key given twice in one service" || return
      fi
      keys+="$key "
    elif ((indent == 6)) && [[ $block == environment ]]; then
      if [[ $text != '- TS_USERSPACE=true' ]]; then
        _ck_ns_refuse "$n" "an environment item other than TS_USERSPACE=true" || return
      fi
      if [[ $cur == tailnet ]]; then tflag=1; fi
    elif ((indent == 6)) && [[ $block == volumes ]]; then
      if [[ ! $text =~ $_CK_NS_RE_ITEM ]]; then
        _ck_ns_refuse "$n" "a volume item that is not NAME:/PATH" || return
      fi
      vol=${BASH_REMATCH[1]}
      path=${BASH_REMATCH[2]}
      if [[ $cur == tailnet && $vol != tailnet-state ]]; then
        _ck_ns_refuse "$n" "the tailnet service mounts only tailnet-state" || return
      fi
      if [[ $cur == crew && $vol == tailnet-state ]]; then
        _ck_ns_refuse "$n" "tailnet-state is the tailnet service's volume only" || return
      fi
      names+=("$vol")
      lines+=("$n")
      if [[ $path == *//* || $path == */ || $path/ == */../* ]]; then
        _ck_ns_refuse "$n" "a volume path with a .. segment, an empty segment or a trailing slash" || return
      fi
    else
      _ck_ns_refuse "$n" "a line at an indent where nothing is allowed" || return
    fi
  done <<<"$CK_NS_TPL"
  if ((svc)) && [[ $keys != *" image "* ]]; then
    _ck_ns_refuse "$svc" "the $cur service must have image: $img" || return
  fi
  if [[ $services != *" tailnet "* ]]; then
    _ck_ns_refuse "" "no tailnet service" || return
  fi
  if [[ $services != *" crew "* ]]; then
    _ck_ns_refuse "" "no crew service" || return
  fi
  if ((!tflag)); then
    _ck_ns_refuse "" "the tailnet service must set TS_USERSPACE=true" || return
  fi
  if ((!netok)); then
    _ck_ns_refuse "" 'the crew service must have network_mode: "service:tailnet"' || return
  fi
  if [[ $tops != *" volumes: "* ]]; then
    _ck_ns_refuse "" "no top-level volumes: block" || return
  fi
  for ((i = 0; i < ${#names[@]}; i++)); do
    if [[ $declared != *" ${names[i]} "* ]]; then
      _ck_ns_refuse "${lines[i]}" "a volume name that is not declared under the top-level volumes:" || return
    fi
  done
  return 0
}

# ck_ns_template_load FILE: read FILE whole into CK_NS_TPL (every byte, a missing final newline too)
# and check it. A NUL byte is refused first (the shell would drop it). Then the named refusals:
# docker.sock, :latest, a host-path mount (an item `- SRC:DEST` whose SRC starts with /, ./, ../ or ~,
# a `source:` of that kind, or `type: bind`), an image value that is not exactly one of the two
# variables, the keys privileged, devices, cap_add, env_file and ports, network_mode, pid or ipc set
# to host, and any other ${...} or $NAME variable. They apply on comment lines too, except two: the
# literal-image refusal and the short-form host mount (- SRC:DEST) are anchored at the line start, so
# a comment line (which starts with #) never matches them. Then the grammar, which refuses everything
# else.
ck_ns_template_load() {
  local LC_ALL=C f=${1-} line n=0 p val rest name src head
  CK_NS_ERR='' CK_NS_TPL=''
  if [[ ! -f $f || ! -r $f ]]; then
    CK_NS_ERR='the template cannot be read (missing, unreadable or not a regular file)'
    return 65
  fi
  # read -d '' succeeds only when it meets a NUL byte
  if IFS= read -r -d '' head <"$f"; then
    head=${head//[!$'\n']/}
    _ck_ns_refuse "$((${#head} + 1))" "a NUL byte" || return
  fi
  CK_NS_TPL=$(cat -- "$f" 2>/dev/null && printf x) || {
    CK_NS_TPL='' CK_NS_ERR='the template could not be read'
    return 1
  }
  CK_NS_TPL=${CK_NS_TPL%x}
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    p=" $line "
    if [[ $p == *docker.sock* ]]; then
      _ck_ns_refuse "$n" "docker.sock (the container runtime's socket)" || return
    fi
    if [[ $p == *:latest* ]]; then
      _ck_ns_refuse "$n" ":latest (an image is pinned by digest, never by a tag)" || return
    fi
    if [[ $line =~ $_CK_NS_RE_MOUNT ]]; then
      src=${BASH_REMATCH[1]}
      src=${src//[^[:print:]]/}
      _ck_ns_refuse "$n" "a host path mount (${src:0:40}): named volumes only" || return
    fi
    if [[ $p =~ $_CK_NS_RE_SOURCE ]]; then
      _ck_ns_refuse "$n" "a host path mount (source): named volumes only" || return
    fi
    if [[ $p =~ $_CK_NS_RE_BIND ]]; then
      _ck_ns_refuse "$n" "a bind mount: named volumes only" || return
    fi
    if [[ $line =~ $_CK_NS_RE_IMAGELINE ]]; then
      val=${BASH_REMATCH[2]}
      val=${val#"${val%%[![:space:]]*}"}
      val=${val%"${val##*[![:space:]]}"}
      if [[ $val != "$_CK_NS_VT" && $val != "$_CK_NS_VC" ]]; then
        val=${val%%@*}
        val=${val//[^[:print:]]/}
        _ck_ns_refuse "$n" "the literal image ${val:0:60} (an image is one of the two variables)" || return
      fi
    fi
    if [[ $p =~ $_CK_NS_RE_OPTION ]]; then
      _ck_ns_refuse "$n" "${BASH_REMATCH[1]}" || return
    fi
    if [[ $p =~ $_CK_NS_RE_HOST ]]; then
      _ck_ns_refuse "$n" "${BASH_REMATCH[1]}: host" || return
    fi
    rest=${line//"$_CK_NS_VT"/}
    rest=${rest//"$_CK_NS_VC"/}
    if [[ $rest == *'$'* ]]; then
      name='$'
      if [[ $rest =~ $_CK_NS_RE_VAR ]]; then name=${BASH_REMATCH[1]}; fi
      name=${name//[^[:print:]]/}
      _ck_ns_refuse "$n" "the variable ${name:0:40} (only the two image variables are filled in)" || return
    fi
  done <<<"$CK_NS_TPL"
  _ck_ns_grammar
}

ck_ns_render() {
  local out=$CK_NS_TPL
  out=${out//"$_CK_NS_VT"/"$CK_NS_TAILNET"}
  out=${out//"$_CK_NS_VC"/"$CK_NS_CREW"}
  printf '%s' "$out"
}
