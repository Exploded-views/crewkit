# shellcheck shell=bash
# shellcheck disable=SC2154  # records, record_rules and shape are set by push-gate.sh, which sources this
# record.sh: local run records, sourced by push-gate.sh (docs/push-gate.md, "Local run records").
# A record says that a command passed on a clean copy of one tree. "record" writes it, the
# pre-push hook and "record-check" read it. The rule: a push that starts CI should already be
# green here. It uses push-gate.sh's setting, sha256, tilde, report, say, fatal, block and g.
# Bash 3.2 and macOS tools: no mapfile, no associative arrays, no GNU-only flags.

RECORD_MAX=65536          # bytes: a larger record is no record
RECORD_REPORT_MAX=103000  # more than 500 lines of 204 bytes: no good report is larger

# ---------------------------------------------------------------------------------------------
# the record

# record_line_ok LINE: a "ran" or "left" line a record can hold. No word of it starts with "/".
record_line_ok() {
  local LC_ALL=C re='^(ran|left) [A-Za-z0-9 ._/@:+,-]{1,200}$'
  [[ $1 =~ $re ]] || return 1
  [[ ${1#* } != /* && ${1#* } != *' /'* ]]
}

# record_no_nul FILE: FILE holds no NUL byte. bash drops them from what it reads.
record_no_nul() {
  local all kept
  all=$(wc -c <"$1") && kept=$(LC_ALL=C tr -d '\0' <"$1" | wc -c) && ((all == kept))
}

# record_read FILE TREE SLOT: FILE is a whole, exact record of TREE that this user owns. SLOT is
# "full" or a part's "K/N". Sets rec_command, rec_os, rec_plan (empty: it names none) and the array
# rec_body. Anything else: 1.
record_read() {
  local LC_ALL=C f=$1 tree=$2 slot=$3 size line n i joined=0 left=0 L
  L=() rec_command='' rec_os='' rec_plan='' rec_body=()
  [[ -f $f && ! -L $f && -O $f ]] || return 1
  size=$(wc -c <"$f") || return 1
  ((size <= RECORD_MAX)) || return 1
  record_no_nul "$f" || return 1
  while IFS= read -r line; do L+=("$line"); done <"$f"
  [[ -z $line ]] || return 1   # text after the last newline
  n=${#L[@]}
  ((n >= 8)) || return 1
  [[ ${L[n-1]} == "end $n" ]] || return 1
  [[ ${L[0]} == 'crewkit-record 1' ]] || return 1
  [[ ${L[1]} == "tree $tree" ]] || return 1
  [[ ${L[2]} == 'kind full' ]] || return 1
  [[ ${L[3]} =~ ^os\ [A-Za-z0-9._-]+$ ]] || return 1
  [[ ${L[4]} =~ ^command\ [0-9a-f]{64}$ ]] || return 1
  [[ ${L[5]} =~ ^commit\ ([0-9a-f]{40}|[0-9a-f]{64})$ ]] || return 1   # for the reader; the tree is what counts
  rec_os=${L[3]#os } rec_command=${L[4]#command }
  i=6
  if [[ $slot != full ]]; then
    [[ ${L[6]} == "part $slot" ]] || return 1
    i=7
  elif [[ ${L[6]} =~ ^parts\ ([1-9]|1[0-6])$ ]]; then
    joined=1 i=7
  fi
  if [[ ${L[i]} =~ ^plan\ ([0-9a-f]{64})$ ]]; then rec_plan=${BASH_REMATCH[1]} i=$((i + 1)); fi
  [[ ${L[i]} == 'ran '* ]] || return 1
  for ((; i < n - 1; i++)); do
    record_line_ok "${L[i]}" || return 1
    # within one run every "ran" line comes before every "left" line; a joined record holds one
    # such run of lines for each part
    if [[ ${L[i]} == 'left '* ]]; then left=1; elif ((left && !joined)); then return 1; fi
    rec_body+=("${L[i]}")
  done
}

# record_write FILE LINE...: the lines and the "end" line, under a temporary name, then renamed, but
# not after a signal has stopped the run.
record_write() {
  local target=$1 tmp size
  shift
  [[ ! -d $target ]] || return 1   # mv would put the file inside it
  tmp=$(mktemp "$records/.tmp.XXXXXX") || return 1
  { printf '%s\n' "$@" "end $(($# + 1))" >"$tmp" && chmod 600 "$tmp" && size=$(wc -c <"$tmp") &&
    ((size <= RECORD_MAX)) && [[ -z ${rec_stopped:-} ]] && mv -f "$tmp" "$target"; } || { rm -f "$tmp"; return 1; }
}

# record_missing TREE: the one message for a record that is not there.
record_missing() {
  printf "no passing local record for tree %s: a full local run has to pass first (push-gate.sh record full -- <this repository's check command>)\n" "${1:0:12}"
}

# record_is_sum WORD: 64 lowercase hex, as a command line holds it.
record_is_sum() {
  local LC_ALL=C
  [[ $1 =~ ^[0-9a-f]{64}$ ]]
}

# record_answers TREE ASKED: the full record of TREE is there and, when the rule asks for
# "full:<sum>", its command is that sum. Else 1, with the message in rec_why.
record_answers() {
  rec_why=$(record_missing "$1")
  record_read "$records/$1.full" "$1" full || return 1
  [[ $2 == full || $2 == "full:$rec_command" ]] ||
    { rec_why="the local record for tree ${1:0:12} is from another command than the rule names"; return 1; }
}

# record_parts TREE N COMMAND OS PLAN: reads the N part records. Sets rec_have and rec_lack (part
# numbers, each with a space before it), rec_other (those of rec_lack that are there, but made by
# another plan) and the array rec_all (their lines, in part order). PLAN is what each part has to
# name, empty for none; "any" takes each, and sets rec_mixed when they differ.
record_parts() {
  local tree=$1 n=$2 cmd=$3 os=$4 plan=$5 k first=any
  rec_have='' rec_lack='' rec_other='' rec_mixed='' rec_all=()
  for ((k = 1; k <= n; k++)); do
    if record_read "$records/$tree.full.part-$k-of-$n.${cmd:0:16}" "$tree" "$k/$n" &&
      [[ $rec_command == "$cmd"* && $rec_os == "$os" ]]; then
      if [[ $plan != any && $rec_plan != "$plan" ]]; then
        rec_lack+=" $k" rec_other+=" $k"
        continue
      fi
      [[ $first == any || $first == "$rec_plan" ]] || rec_mixed=1
      first=$rec_plan
      rec_have+=" $k" rec_all+=("${rec_body[@]}")
    else
      rec_lack+=" $k"
    fi
  done
}

# record_system: uname -s, only the characters a record can hold.
record_system() { uname -s | LC_ALL=C tr -cd 'A-Za-z0-9._-'; }

# ---------------------------------------------------------------------------------------------
# the rules

# record_rules_load: the owner's rules (push_gate.record_rules) into the arrays rr_url, rr_ref
# and rr_kind. A missing file asks for nothing (rr_present 0). Returns 1 with rr_problem set when
# it can't be read or a line is invalid: the line's number, never its text.
record_rules_load() {
  rr_url=() rr_ref=() rr_kind=() rr_problem='' rr_present=0
  [[ -e $record_rules || -L $record_rules ]] || return 0
  rr_present=1
  local text line n=0 u r k tab=$'\t' blank rule
  { [[ -f $record_rules ]] && text=$(cat "$record_rules" 2>/dev/null && echo .); } || { rr_problem="it can't be read"; return 1; }
  text=${text%.}
  record_no_nul "$record_rules" || { rr_problem="it holds a NUL byte"; return 1; }
  blank="^[ $tab]*(#|\$)"
  rule="^[ $tab]*([^ $tab]+)[ $tab]+([^ $tab]+)[ $tab]+([^ $tab]+)[ $tab]*\$"
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    [[ $line != *$'\r'* ]] || { rr_problem="line $n holds a carriage return"; return 1; }
    [[ $line =~ $blank ]] && continue
    [[ $line =~ $rule ]] || { rr_problem="line $n is not '<url-regex> <ref-regex> none|full|full:<sum>'"; return 1; }
    u=${BASH_REMATCH[1]} r=${BASH_REMATCH[2]} k=${BASH_REMATCH[3]}
    [[ $k == none || $k == full ]] || { [[ $k == full:* ]] && record_is_sum "${k#full:}"; } ||
      { rr_problem="line $n has an unknown kind (none, full or full:<64 lowercase hex>)"; return 1; }
    LC_ALL=C grep -Eq -e "$u" </dev/null 2>/dev/null
    (($? == 2)) && { rr_problem="line $n has an invalid URL pattern"; return 1; }
    LC_ALL=C grep -Eq -e "$r" </dev/null 2>/dev/null
    (($? == 2)) && { rr_problem="line $n has an invalid ref pattern"; return 1; }
    rr_url+=("$u") rr_ref+=("$r") rr_kind+=("$k")
  done < <(printf '%s' "$text")   # not <<<: bash that can't write its file skips the loop
}

# record_asked URL REF: sets asked to what the first matching rule asks, or "none". 1 when grep
# fails. Bytes, not characters: in a UTF-8 locale "." and "[^/]" skip a byte that is no character,
# and git takes such a ref name.
record_asked() {
  local i rc
  asked=none
  for ((i = 0; i < ${#rr_kind[@]}; i++)); do
    printf '%s\n' "$1" | LC_ALL=C grep -Eq -e "${rr_url[i]}"; rc=$?
    ((rc <= 1)) || return 1
    ((rc == 0)) || continue
    printf '%s\n' "$2" | LC_ALL=C grep -Eq -e "${rr_ref[i]}"; rc=$?
    ((rc <= 1)) || return 1
    ((rc == 0)) || continue
    asked=${rr_kind[i]}
    return 0
  done
}

# record_require: the hook's step, before any scan. Every ref that is pushed and that a rule asks
# about needs a record of its commit's tree. Reads cmd_hook's $refs, $shape and $url.
record_require() {
  local line lsha rref tree seen=0 rest said=' ' missing=0
  while IFS= read -r line; do
    seen=$((seen + 1))
    [[ -z $line ]] && continue
    [[ $line =~ $shape ]] || fatal "a pre-push line git didn't write"
    lsha=${BASH_REMATCH[1]} rref=${BASH_REMATCH[2]}
    [[ $lsha =~ ^0+$ ]] && continue   # a delete
    record_asked "$url" "$rref" || fatal "grep failed on a record rule"
    [[ $asked != none ]] || continue
    tree=$(g rev-parse --verify -q "$lsha^{commit}^{tree}") || fatal "the pushed commit isn't in this repository, or is no commit"
    record_answers "$tree" "$asked" && continue
    [[ $said == *" $tree "* ]] || { say "$rec_why"; said+="$tree "; }
    missing=1
  done < <(printf '%s\n' "$refs")
  rest=${refs//$'\n'/}
  ((seen == ${#refs} - ${#rest} + 1)) || fatal "the list of refs was cut short"
  ((missing)) && block "a local record is missing"
  return 0
}

# check_records: the doctor's line: how many rules and a fingerprint, never a pattern.
check_records() {
  record_rules_load || { report records FAIL "the record rules file at $(tilde "$record_rules"): $rr_problem"; return; }
  ((rr_present)) || { report records ok "none (no repository asks for a record)"; return 0; }
  report records ok "${#rr_kind[@]} rule(s), $(sha256 "$record_rules" | cut -c1-12)"
}

# ---------------------------------------------------------------------------------------------
# record-check

cmd_record_check() {
  (($# == 3)) || usage
  local url=$1 ref=$2 sha=$3 tree
  [[ $sha =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || usage
  load_settings || { echo "push-gate: the settings can't be read" >&2; exit 1; }
  record_rules_load || { echo "push-gate: the record rules file at $(tilde "$record_rules") is unusable: $rr_problem" >&2; exit 1; }
  [[ $sha =~ ^0+$ ]] && exit 0   # a delete
  record_asked "$url" "$ref" || { echo "push-gate: grep failed on a record rule" >&2; exit 1; }
  [[ $asked != none ]] || exit 0
  tree=$(g rev-parse --verify -q "$sha^{commit}^{tree}") || { echo "push-gate: the commit isn't in this repository, or is no commit" >&2; exit 1; }
  record_answers "$tree" "$asked" || { echo "push-gate: $rec_why" >&2; exit 1; }
  exit 0
}

# ---------------------------------------------------------------------------------------------
# record-status

cmd_record_status() {
  (($# == 0)) || usage
  load_settings || { echo "push-gate: the settings can't be read" >&2; exit 1; }
  local tree os f name n d seen=' '
  tree=$(git --no-replace-objects rev-parse --verify -q 'HEAD^{tree}') || { echo "record-status: no commit here" >&2; exit 1; }
  if record_read "$records/$tree.full" "$tree" full; then echo "full yes (command $rec_command)"; exit 0; fi
  echo "full no"
  os=$(record_system)
  for f in "$records/$tree".full.part-*; do
    name=${f##*/}
    name=${name#"$tree".full.part-}
    [[ $name =~ ^([1-9][0-9]?)-of-([1-9][0-9]?)\.([0-9a-f]{16})$ ]] || continue
    n=${BASH_REMATCH[2]} d=${BASH_REMATCH[3]}
    ((n <= 16)) || continue
    [[ $seen == *" $n.$d "* ]] && continue
    record_parts "$tree" "$n" "$d" "$os" any
    [[ -n $rec_have ]] || continue
    seen+="$n.$d "
    echo "part records of $n: have$rec_have, missing${rec_lack:- none}${rec_mixed:+, of different plans} (command ${d:0:12})"
  done
  exit 1
}

# ---------------------------------------------------------------------------------------------
# record

record_no() { echo "record: $*; no record written" >&2; exit 1; }
# record_unwritten: why record_write wrote nothing.
record_unwritten() {
  [[ -z $rec_stopped ]] || record_no "stopped by a signal"
  record_no "the record can't be written"
}
# record_stop: the INT, TERM and HUP trap.
record_stop() {
  rec_stopped=1
  [[ -z $rec_cpid ]] || kill -TERM -- "-$rec_cpid" 2>/dev/null
}
# record_end_group: stop what is left of the command's process group: TERM, then KILL after 5 s.
record_end_group() {
  local i
  kill -TERM -- "-$rec_cpid" 2>/dev/null || return 0
  for ((i = 0; i < 5; i++)); do
    kill -0 -- "-$rec_cpid" 2>/dev/null || return 0
    sleep 1
  done
  kill -KILL -- "-$rec_cpid" 2>/dev/null
}
# record_clean: the EXIT trap: the private folder this run made, and only that.
record_clean() {
  [[ -n $rec_priv ]] || return 0
  chmod -R u+rwX "$rec_priv" 2>/dev/null
  rm -rf "$rec_priv"
}
# c: git in the private clone, never in a repository found from where it stands.
c() { git --git-dir="$clone/.git" --work-tree="$clone" --no-replace-objects "$@"; }

# record_unchanged SHA INDEX: the clone still has SHA checked out, detached, its index is the one
# INDEX is the sum of, and its files are SHA's. The last is asked with a new index, which knows
# no file's size or time and so reads every file.
record_unchanged() {
  local now dirty
  [[ -z $(c symbolic-ref -q HEAD) ]] || return 1
  [[ $(c rev-parse -q --verify HEAD) == "$1" ]] || return 1
  now=$(c ls-files -s -v | sha256 /dev/stdin) || return 1
  [[ $now == "$2" ]] || return 1
  dirty=$(export GIT_INDEX_FILE="$rec_priv/index"; c read-tree "$1" && c status --porcelain --untracked-files=normal --ignore-submodules=none) || return 1
  [[ -z $dirty ]]
}

# record_report FILE: the run's "ran" and "left" lines into the arrays ran and left, and of a "plan"
# line, which may only be the first, the sum into plan and the part it says it ran into did (all are
# cmd_record's).
record_report() {
  local LC_ALL=C f=$1 size line count=0
  if [[ -e $f || -L $f ]]; then
    [[ -f $f && ! -L $f ]] || record_no "the report is not a plain file"
    size=$(wc -c <"$f") || record_no "the report can't be read"
    ((size <= RECORD_REPORT_MAX)) || record_no "the report has more than 500 lines, or longer ones than a record holds"
    record_no_nul "$f" || record_no "the report holds a NUL byte"
    while IFS= read -r line || [[ -n $line ]]; do
      count=$((count + 1))
      ((count <= 500)) || record_no "the report has more than 500 lines"
      if ((count == 1)) && [[ $line =~ ^plan\ ([0-9a-f]{64})\ ([1-9][0-9]?/[1-9][0-9]?)$ ]]; then
        plan=${BASH_REMATCH[1]} did=${BASH_REMATCH[2]}
        continue
      fi
      record_line_ok "$line" || record_no "line $count of the report is not a 'ran' or 'left' line a record can hold"
      if [[ $line == 'ran '* ]]; then ran+=("$line"); else left+=("$line"); fi
    done <"$f"
  fi
  ((count)) || ran=('ran command ok')
  ((${#ran[@]})) || record_no "the report has no ran line"
}

cmd_record() {
  local part='' k=0 n=0
  [[ ${1:-} == full ]] || usage
  shift
  if [[ ${1:-} == --part ]]; then
    [[ ${2:-} =~ ^([1-9][0-9]?)/([1-9][0-9]?)$ ]] || usage
    k=${BASH_REMATCH[1]} n=${BASH_REMATCH[2]}
    ((k <= n && n <= 16)) || usage
    part=$k/$n
    shift 2
  fi
  [[ ${1:-} == -- ]] || usage
  shift
  (($#)) || usage
  load_settings || record_no "the settings can't be read"

  local src sha tree dirty vars base clone index refs r name oid target os command rc ran left head plan='' did='' said
  [[ $(git rev-parse --is-inside-work-tree 2>/dev/null) == true ]] || record_no "not inside a work tree"
  src=$(git rev-parse --absolute-git-dir) || record_no "not inside a work tree"
  sha=$(git --no-replace-objects rev-parse --verify -q 'HEAD^{commit}') || record_no "this repository has no commit"
  dirty=$(git status --porcelain --untracked-files=normal --ignore-submodules=none) || record_no "git status failed"
  [[ -z $dirty ]] || record_no "there are staged, unstaged or untracked files (commit them or put them away)"
  vars=$(git rev-parse --local-env-vars) || record_no "git rev-parse failed"
  # shellcheck disable=SC2086  # names, one a word
  unset $vars
  tree=$(git --git-dir="$src" --no-replace-objects rev-parse --verify -q "$sha^{tree}") || record_no "git rev-parse failed"

  rec_stopped='' rec_cpid='' rec_priv=''
  trap record_stop INT TERM HUP
  base=${TMPDIR:-/tmp}
  [[ $base == /* ]] || base=$PWD/$base
  export TMPDIR=$base   # the command starts in another folder
  rec_priv=$(mktemp -d "$base/crewkit-record.XXXXXX") || record_no "mktemp failed"
  trap record_clean EXIT
  clone=$rec_priv/repo
  # Without --no-hardlinks the clone's object files are the source's own: the command, and the chmod in
  # record_clean, would change those.
  git clone -q --no-hardlinks --no-checkout --origin origin -- "$src" "$clone" >&2 || record_no "the private clone failed"
  # The clone's origin refs are the source's branches: put the source's own origin refs there.
  refs=$(c for-each-ref --format='%(refname)' refs/remotes/origin) || record_no "git for-each-ref failed"
  for r in $refs; do
    c update-ref --no-deref -d "$r" || record_no "the clone's refs can't be set"
  done
  if [[ $(c rev-parse --is-shallow-repository) == true ]]; then
    # a shallow source hands over only its branches: fetch what its origin refs point to as well
    c fetch -q --no-tags --update-shallow "$src" '+refs/remotes/origin/*:refs/remotes/origin/*' >&2 ||
      record_no "the private clone failed"
  fi
  refs=$(git --git-dir="$src" for-each-ref --format='%(refname) %(objectname) %(symref)' refs/remotes/origin) ||
    record_no "git for-each-ref failed"
  while read -r name oid target; do
    [[ -n $name ]] || continue
    if [[ -n $target ]]; then c symbolic-ref "$name" "$target"; else c update-ref "$name" "$oid"; fi ||
      record_no "the clone's refs can't be set"
  done < <(printf '%s\n' "$refs")
  c config remote.origin.pushurl no-push://record-run || record_no "the clone's push address can't be switched off"
  c checkout -q --detach "$sha" >&2 || record_no "the private clone can't check HEAD out"
  { dirty=$(c status --porcelain --untracked-files=normal --ignore-submodules=none) && [[ -z $dirty ]] &&
    [[ $(c rev-parse -q --verify 'HEAD^{tree}') == "$tree" ]]; } || record_no "the private clone is not a clean copy of HEAD"
  index=$(c ls-files -s -v | sha256 /dev/stdin) || record_no "git ls-files failed"
  [[ -z $rec_stopped ]] || record_no "stopped by a signal"

  set -m   # the command gets a process group of its own, so that all of it can be stopped
  (
    cd "$clone" || exit 126
    unset BASH_ENV ENV   # git's local variables are unset above
    export CREWKIT_RECORD_OUT="$rec_priv/report"
    if [[ -n $part ]]; then export CREWKIT_RECORD_PART="$part"; else unset CREWKIT_RECORD_PART; fi
    exec -- "$@"
  ) </dev/null &
  rec_cpid=$!
  set +m
  [[ -z $rec_stopped ]] || record_stop
  while :; do
    wait "$rec_cpid"; rc=$?
    [[ -z $rec_stopped ]] || break
    kill -0 "$rec_cpid" 2>/dev/null || break
  done
  record_end_group
  wait "$rec_cpid" 2>/dev/null
  rec_cpid=''

  [[ -z $rec_stopped ]] || record_no "stopped by a signal"
  ((rc == 0)) || record_no "the command failed (exit $rc)"
  record_unchanged "$sha" "$index" || record_no "the run changed the clone (HEAD, the index or a file)"
  ran=() left=()
  record_report "$rec_priv/report"
  if [[ -n $did && $did != "${part:-1/1}" ]]; then
    if [[ -n $part ]]; then record_no "the command ran part $did, not part $part"; fi
    record_no "the command ran part $did, not the whole"
  fi
  os=$(record_system)
  [[ -n $os ]] || record_no "uname -s gave no name"
  command=$(printf '%s\0' "$@" | sha256 /dev/stdin) || record_no "sha256 failed"
  head=('crewkit-record 1' "tree $tree" 'kind full' "os $os" "command $command" "commit $sha")
  [[ -d $records ]] || (umask 077 && mkdir -p "$records") || record_no "the records folder can't be made"
  if [[ -z $part ]]; then
    record_write "$records/$tree.full" "${head[@]}" ${plan:+"plan $plan"} "${ran[@]}" ${left[@]+"${left[@]}"} ||
      record_unwritten
  else
    record_write "$records/$tree.full.part-$k-of-$n.${command:0:16}" "${head[@]}" "part $part" \
      ${plan:+"plan $plan"} "${ran[@]}" ${left[@]+"${left[@]}"} || record_unwritten
    record_parts "$tree" "$n" "$command" "$os" "$plan"
    if [[ -n $rec_lack ]]; then
      echo "record: part $part for tree ${tree:0:12}; still missing:$rec_lack${rec_other:+; made by another plan:$rec_other}"
      exit 0
    fi
    record_write "$records/$tree.full" "${head[@]}" "parts $n" ${plan:+"plan $plan"} "${rec_all[@]}" || {
      said="the record can't be written"
      [[ -z $rec_stopped ]] || said="stopped by a signal"
      echo "record: $said; part $part is recorded, the parts are not joined" >&2
      exit 1
    }
    said=": all $n parts${plan:+, one plan ${plan:0:12}}"
  fi
  echo "record: full record for tree ${tree:0:12}${said:-}"
  exit 0
}
