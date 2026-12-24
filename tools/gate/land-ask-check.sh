#!/usr/bin/env bash
# land-ask-check.sh SHA REVIEW...: before a land ask, each named review file must exist (a path, or a bare name that
# resolves under $LAND_ASK_REVIEWS_DIR), name the full 40-hex SHA it covers on its head line ("Head: <sha>" or
# "Reviewed head: <sha>"; every head line must name that SHA, and every line that starts with the head label after any
# run of non-letters (spaces, ">", "#", "-", "+", "*", digits, dots, parens) must be a plain head line: only spaces or
# ">" before the label, then a separator, one 40-hex SHA and nothing more), and approve. The file is read with its line
# endings normalised (a CR before an LF dropped, any other CR read as a line break), one leading byte-order mark
# dropped, a leading "* " list bullet turned into "- ", then "*", "_" and backticks removed. An HTML comment that holds
# the word "verdict" (any case) or a
# head line, or that is never closed, fails the review ("<!-->" and "<!--->" are empty comments, as in HTML); then every
# comment is removed, across lines. After that the word may appear ONLY on strict approval lines (an allow-list, fail
# closed): every line holding the word (any suffix) must read (so it holds no "<", and ">" only as a leading marker)
# exactly: optional leading spaces or ">" (no list marker); an optional "Overall " or "Final "; the word; a separator (":", "=", an
# em or en dash, or a hyphen and a space; spaces before it are fine); then APPROVE, APPROVED, SAFE or MERGE, optionally
# WITH NITS (a space or a hyphen before each word), optionally "." or "!", and optionally the head's own 40-hex SHA;
# nothing else. Any other line holding the word fails the review: prose, a "## Verdict" heading, a table cell, any HTML
# tag or other angle bracket, a refusal such as "Verdict: FIX: (blocking items)". There must be at least one strict
# line, and all of them must carry the same approval. Prints the evidence line; exit 1 if any fails.
#
# Review files: a REVIEW that is an existing file is read as given. Any other REVIEW is a bare name and resolves under
# the directory in the environment variable LAND_ASK_REVIEWS_DIR. When that variable is unset or empty, a bare name is
# refused (exit 1) with a message that names the variable. There is no default directory.
#
# Needs bash 4 or newer (mapfile, associative arrays, case-changing expansions). Under an older bash it prints one line
# naming the problem and exits 2 before reading anything. (Stock macOS ships bash 3.2: install a newer bash and put it
# first on PATH.) With --mutants and a SPEC that is a regular file it also needs python3 (to count the spec's mutants);
# with --checks it needs python3 too (to read the JSON).
#
# Mutant evidence (after the review files; give at most one of the two options, both together is usage, exit 2; neither
# keeps the behaviour above unchanged):
#   --mutants SPEC LOG...   every LOG is the output of a mutation run (python3 tools/mutate.py [--slice K/N] SPEC) with a
#       frame around it (the header, start, end and rc lines below), written by the caller's own wrapper: neither
#       tools/mutate.py nor tools/mutate.sh prints the frame. The log is for this land ask's SHA and SPEC, and must:
#       exist; start with "mutants head=<SHA> spec=<SPEC> slice=<all|K/N> count=C" (the same C in every log, and equal
#       to the number of mutants SPEC lists when SPEC is a regular file; a SPEC that exists but is not a regular file
#       fails, and one that does not exist is compared by name only; K, N and C
#       at most 4 digits, else the header is malformed); end with the last line "mutants rc=0"; before it, hold mutate.py's summary
#       ("  all M mutants killed", or "  slice K/N: all M mutants killed" naming the header's slice; leading spaces
#       allowed, as mutate.py prints two; M at most 6 digits) with M > 0, as the LAST line matching that form, followed
#       only by lines starting "bitc: " (the heavy slot's trailer) up to the end line; have exactly M lines starting
#       "  killed " above the summary; carry the run timing the caller's wrapper writes: exactly one "mutants start=N"
#       line, and it is the first line after the header that does not start "bitc: " (the heavy slot may print "bitc: " lines on stderr
#       before it admits the job; zero or more may sit between the header and the start line), and exactly one
#       "mutants end=E run_secs=R" line, and it is the line immediately before the final "mutants rc=" line; N, E and R
#       are digits, at most 10 each, with E >= N and R = E - N (a log in the old format, with no start or end line, is
#       refused; each timing failure is one FAIL line); and hold no bad status
#       line after the header: one matching (case-sensitive, status position only)
#         ^  (SURVIVED|TIMEOUT|INVALID|NOT)<space>      or      ^  (slice [0-9]+/[0-9]+: )?a mutant survived
#       A mutant NAME containing "survived" or "reported" on a "  killed" line never fails. Together the logs cover
#       the spec exactly once: one "all" log, or slices 1/N..N/N for one N, none missing, none twice. The M values must
#       sum to C. (A slice with N larger than C prints M = 0 and so always fails.) A failure prints one line:
#         FAIL: <log>: mutants: <reason>     about one log
#         FAIL: mutants: <reason>            about the set of logs (mixed, missing slice, killed total)
#       The evidence line is "mutants: SPEC <sum M>/<C> killed in <n> log(s): <log> sha256 <12 hex> run <R>s; ..." (the same
#       12-hex prefix the review files get; R is the log's run_secs, the run time from slot entry).
#   --no-mutants REASON     skips mutant evidence; REASON must carry a ruling id of the form WORD-N@M (WORD 1 to 16
#       letters, N and M digits; for example R-12@3),
#       have at most 300 characters and no control character (newline, CR, tab, ESC...). The check is on the id's form
#       only: it does not look the ruling up. The evidence line is "mutants: skipped (REASON)".
#
# CI check runs (normal mode only; each option takes exactly one operand that may not start with "--", at most once, and
# goes among the review files, before --mutants or --no-mutants; --pr or --alerts without --checks, any option twice or
# without an operand, one after --mutants or --no-mutants, or one in --mutants-only mode is usage, exit 2):
#   --checks FILE   the head's check runs as saved from the check-runs API: one strict JSON object (no second document,
#       NaN or Infinity) {"total_count": N, "check_runs": [...]} with N an integer equal to the runs listed, and at least
#       one run. Every run is an object with string name, head_sha and status and a conclusion that is a string or null.
#       Every run must have head_sha equal to SHA, status "completed" and conclusion "success" (exact, case-sensitive).
#       A missing or unparsable file, a missing page, zero runs or any other run fails: exit 1, "FAIL: checks: ..." lines.
#   --pr FILE       the PR as saved by the PR view command: an object with a string author.login and a string headRefOid.
#   --alerts FILE   the open code-scanning alerts as saved from the API: a JSON array.
#   If --pr or --alerts is given its file is checked even when no run needs the exception: a bad --pr file, or an --alerts
#   file that is not an array or holds any element, fails.
#   The one exception: a run named exactly "CodeQL", status "completed", conclusion "neutral", whose output.title matches
#   the whole of [0-9]{1,6} configurations not found, on the head, does not block, ONLY when --pr and --alerts are both
#   given and valid, the PR author login is exactly "app/dependabot" or "dependabot[bot]", headRefOid is SHA, the alerts
#   array is empty, exactly one run is named "CodeQL", and every other run passes the rule above.
#   The FAIL and evidence lines hold fixed words and counts only, never a name, title, login or other JSON text. On a pass
#   one line follows the "review:" line and comes before any "mutants:" line:
#     checks: R check runs, S success[; CodeQL neutral excused: dependabot PR, 0 open alerts]
#   The JSON is read with python3 -I; a file with a repeated object key is refused.
#
# Mutants-only mode: land-ask-check.sh --mutants-only SHA SPEC LOG...
#   --mutants-only must be the FIRST argument. Usage (exit 2): it is not first at top level (any position after the SHA
#   outside a --mutants or --no-mutants operand); SHA is not 40 hex; SHA, SPEC and at least one LOG are not all given;
#   --mutants, --no-mutants or --mutants-only appears as SPEC or a LOG. It takes no review file: one given with no LOG is
#   usage, and one placed before SPEC is read as the SPEC and fails (exit 1). Under normal mode's --mutants (as SPEC or
#   LOG) or --no-mutants (as REASON) the word --mutants-only is plain data and fails closed (exit 1), not usage. A SPEC or
#   LOG path with a control character (any byte below 0x20, 0x7f, or a C1 byte 0x80 to 0x9f) or the word "verdict" in any
#   case, also when "*" characters sit inside it (the check runs on the lower-cased path with every "*" removed), fails
#   (exit 1), in both --mutants and --mutants-only, with a FAIL line that does not echo the value. A spec whose name
#   contains "verdict" must therefore be renamed. It runs exactly the --mutants checks above (the same code), and prints
#   the same FAIL lines (exit 1) on failure.
#   On a pass it prints exactly two lines and exits 0:
#     mutants-only: SPEC S/C killed in n log(s): <log> sha256 <12 hex> run <R>s; ...
#     not a land-ask approval: no review was checked
#   Neither line starts with "review:" or contains "Verdict", so the output cannot pass for a reviewed land ask. Normal
#   mode is unchanged.
#
# Exit codes: 0 = every check passed; 1 = a review, a mutant log or the CI check runs failed a check (one or more FAIL
# lines say which);
# 2 = usage, or a bash older than 4.
# Trust note: the spec and tools/mutate.py come from the PR's own head, so a land-ask review must check any diff to them.

# The bash guard comes first. LAND_ASK_BASH_MAJOR (digits only) counts only when it is lower than the running bash's major
# version, so it can make this check stricter and never looser (the tests use it to stand in for a bash 3).
lac_major=${BASH_VERSINFO[0]:-0}
lac_re='^[0-9]{1,3}$'
if [[ ${LAND_ASK_BASH_MAJOR-} =~ $lac_re ]] && ((10#${LAND_ASK_BASH_MAJOR} < lac_major)); then lac_major=$((10#${LAND_ASK_BASH_MAJOR})); fi
if ((lac_major < 4)); then
  echo "land-ask-check.sh: needs bash 4 or newer (this is bash $lac_major); put a newer bash first on PATH (macOS: brew install bash)" >&2
  exit 2
fi
unset lac_major lac_re
set -uo pipefail
usage() {
  echo "usage: land-ask-check.sh <40-hex sha> <review file>... [--checks <file> [--pr <file>] [--alerts <file>]] [--mutants <spec> <log>... | --no-mutants <reason>]" >&2
  echo "       land-ask-check.sh --mutants-only <40-hex sha> <spec> <log>..." >&2
  exit 2
}
# sha12 FILE: the first 12 hex digits of the file's sha256, with whichever tool the host has.
sha12() { if command -v sha256sum >/dev/null 2>&1; then sha256sum -- "$1"; else shasum -a 256 -- "$1"; fi | cut -c1-12; }
# hasc1 VALUE: true if VALUE holds a C1 byte (0x80 to 0x9f, tested bytewise in the C locale). Used on paths.
hasc1() { local LC_ALL=C lo=$'\x80' hi=$'\x9f'; [[ $1 == *[$lo-$hi]* ]]; }
# name_ok BASE: true if BASE is a plain ASCII review name. Tested in the C locale, so a range never matches a
# non-ASCII letter.
name_ok() { local LC_ALL=C; [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
# arg_bad VALUE: true if VALUE holds a control character (tested in the C locale) or a C1 byte.
arg_bad() { local LC_ALL=C; [[ $1 == *[[:cntrl:]]* ]] || hasc1 "$1"; }
monly=0
if [[ ${1-} == --mutants-only ]]; then monly=1; shift; fi
sha=${1-}; shift || true
[[ $sha =~ ^[0-9a-f]{40}$ ]] || usage
(($#)) || usage
reviews=() mspec="" mlogs=() nomut=0 nomut_reason="" havemut=0
havechk=0 havepr=0 haveal=0 chkfile="" prfile="" alfile=""
if ((monly)); then
  # --mutants-only SHA SPEC LOG...: no review, no other option; the mutant checks below are the --mutants ones.
  (($# >= 2)) || usage
  havemut=1
  for a in "$@"; do [[ $a == --no-mutants || $a == --mutants || $a == --mutants-only || $a == --checks || $a == --pr || $a == --alerts ]] && usage; done
  mspec=$1; shift; mlogs=("$@"); set --
fi
while (($#)); do
  case $1 in
    --mutants-only) usage ;;
    --mutants)
      ((nomut || havemut)) && usage
      havemut=1; shift
      (($# >= 2)) || usage
      mspec=$1; shift
      while (($#)); do [[ $1 == --no-mutants || $1 == --mutants || $1 == --checks || $1 == --pr || $1 == --alerts ]] && usage; mlogs+=("$1"); shift; done ;;
    --checks | --pr | --alerts)
      # one operand each, at most once, and the operand may not start with "--"
      (($# >= 2)) || usage
      [[ $2 == --* ]] && usage
      case $1 in
        --checks) ((havechk)) && usage; havechk=1; chkfile=$2 ;;
        --pr) ((havepr)) && usage; havepr=1; prfile=$2 ;;
        --alerts) ((haveal)) && usage; haveal=1; alfile=$2 ;;
      esac
      shift 2 ;;
    --no-mutants)
      ((nomut || havemut)) && usage
      nomut=1; shift
      (($# == 1)) || usage
      nomut_reason=$1; shift ;;
    *) reviews+=("$1"); shift ;;
  esac
done
((monly || ${#reviews[@]})) || usage
if ((!havechk)) && ((havepr || haveal)); then usage; fi
fail=0 ev=() mev="" cev=""
if ((nomut)); then
  if [[ $nomut_reason == *[[:cntrl:]]* ]] || hasc1 "$nomut_reason"; then echo "FAIL: mutants: reason has a control character or a byte in 0x80-0x9f" >&2; fail=1
  elif ((${#nomut_reason} > 300)); then echo "FAIL: mutants: reason is longer than 300 characters" >&2; fail=1
  elif [[ $nomut_reason =~ (^|[^A-Za-z0-9])[A-Za-z]{1,16}-[0-9]+@[0-9]+ ]]; then mev="mutants: skipped ($nomut_reason)"
  else echo "FAIL: mutants: ruling id (WORD-N@M, for example R-12@3) required in the --no-mutants reason" >&2; fail=1; fi
fi
pathbad=0
if ((havemut)); then
  # A SPEC or LOG path is echoed on the evidence line, so it may carry no control character (newline, CR, tab, ESC, any
  # byte below 0x20, 0x7f) and no "verdict" in any case. The offending value is never echoed in the FAIL line.
  # The verdict test also runs on the lower-cased path with every "*" removed (so "ver*dict" is caught); a C1 byte (0x80 to
  # 0x9f, tested bytewise in the C locale) counts as a control character.
  for p in "$mspec" "${mlogs[@]}"; do
    if [[ $p == *[[:cntrl:]]* ]] || hasc1 "$p"; then
      echo "FAIL: mutants: a spec or log path has a control character or a byte in 0x80-0x9f (paths must be ASCII-safe)" >&2; pathbad=1; break
    fi
    pl=${p,,}; pl=${pl//\*/}
    if [[ $pl == *verdict* ]]; then echo "FAIL: mutants: a spec or log path contains the word verdict" >&2; pathbad=1; break; fi
  done
  ((pathbad)) && fail=1
fi
if ((havemut && !pathbad)); then
  # mutate.py's per-mutant lines are "  <status padded> <name>": a bad status is SURVIVED, TIMEOUT, INVALID or NOT (APPLIED)
  # in that position (case-sensitive), or its failure summary "  [slice K/N: ]a mutant survived, ...". A mutant NAME that
  # contains "survived" or "reported" (on a "  killed" line) never fails.
  bad_re='^  (SURVIVED|TIMEOUT|INVALID|NOT) |^  (slice [0-9]+/[0-9]+: )?a mutant survived'
  declare -A seen=()
  mfail=0 allok=1 nall=0 nslice=0 first_count="" sum=0 mns="" lshas=()
  for lg in "${mlogs[@]}"; do
    mbad() { echo "FAIL: $lg: mutants: $1" >&2; mfail=1; allok=0; }
    [[ -f $lg ]] || { mbad "no such log"; continue; }
    mapfile -t ml < <(tr -d '\r' < "$lg")
    nl=${#ml[@]}
    hdr=${ml[0]-}
    if ! [[ $hdr =~ ^mutants\ head=([0-9a-f]{40})\ spec=(.*)\ slice=(all|[0-9]{1,4}/[0-9]{1,4})\ count=([0-9]{1,4})$ ]]; then
      mbad "header line missing or malformed"; continue
    fi
    hhead=${BASH_REMATCH[1]} hspec=${BASH_REMATCH[2]} hslice=${BASH_REMATCH[3]} hcount=$((10#${BASH_REMATCH[4]}))
    if [[ $hslice == all ]]; then nall=$((nall + 1))
    else
      hk=${hslice%/*} hn=${hslice#*/}
      if ((10#$hn < 1 || 10#$hk < 1 || 10#$hk > 10#$hn)); then mbad "slice $hslice out of range"; continue; fi
      hslice=$((10#$hk))/$((10#$hn)); nslice=$((nslice + 1)); mns+="${hn#"${hn%%[!0]*}"} "
    fi
    if [[ -n ${seen[$hslice]-} ]]; then mbad "duplicate slice $hslice"; continue; fi
    seen[$hslice]=1
    [[ $hhead == "$sha" ]] || mbad "head $hhead is not $sha"
    [[ $hspec == "$mspec" ]] || mbad "spec $hspec is not $mspec"
    if [[ -z $first_count ]]; then first_count=$hcount
    elif ((hcount != first_count)); then mbad "count $hcount differs from $first_count in another log"; fi
    if ((nl < 3)) || ! [[ ${ml[nl - 1]} =~ ^mutants\ rc=([0-9]+)$ ]]; then mbad "summary: no 'mutants rc=' last line (run cut short)"; continue; fi
    lrc=$((10#${BASH_REMATCH[1]}))
    ((lrc == 0)) || mbad "rc $lrc is not 0"
    # run timing: exactly one "mutants start=N" line, and it is the first line after the header and any "bitc: " lines bitc
    # writes before admitting the job; exactly one "mutants end=E run_secs=R" line, and it is the line right before the rc
    # line; N, E, R are 1 to 10 digits and R = E - N (E >= N). One FAIL line per log.
    nst=0 nen=0
    for ((i = 1; i < nl; i++)); do
      [[ ${ml[i]} == "mutants start="* ]] && nst=$((nst + 1))
      [[ ${ml[i]} == "mutants end="* ]] && nen=$((nen + 1))
    done
    # the start line is the first line after the header that does not start "bitc: " (the heavy slot may print such lines
    # on stderr before it admits the job)
    si=1
    while ((si < nl)) && [[ ${ml[si]} == "bitc: "* ]]; do si=$((si + 1)); done
    if ((nst != 1)) || ((si >= nl)) || [[ ${ml[si]} != "mutants start="* ]]; then mbad "start line: exactly one 'mutants start=N' line, right after the header (only 'bitc: ' lines may come between), is required"; continue; fi
    if ! [[ ${ml[si]} =~ ^mutants\ start=([0-9]{1,10})$ ]]; then mbad "start line malformed (N must be 1 to 10 digits)"; continue; fi
    tn=$((10#${BASH_REMATCH[1]}))
    if ((nen != 1)) || [[ ${ml[nl - 2]} != "mutants end="* ]]; then mbad "end line: exactly one 'mutants end=E run_secs=R' line, right before the rc line, is required"; continue; fi
    if ! [[ ${ml[nl - 2]} =~ ^mutants\ end=([0-9]{1,10})\ run_secs=([0-9]{1,10})$ ]]; then mbad "end line malformed (E and R must be 1 to 10 digits)"; continue; fi
    te=$((10#${BASH_REMATCH[1]})) trs=$((10#${BASH_REMATCH[2]}))
    if ((te < tn)); then mbad "end $te is before start $tn"; continue; fi
    if ((trs != te - tn)); then mbad "run_secs $trs is not end $te minus start $tn"; continue; fi
    if [[ $hslice == all ]]; then want_re='^ *all ([0-9]{1,6}) mutants killed$'; else want_re="^ *slice $hslice: all ([0-9]{1,6}) mutants killed\$"; fi
    # the summary is the LAST line matching the form; only bitc trailer lines may sit between it and the rc line
    sj=0
    for ((i = nl - 3; i >= 1; i--)); do
      if [[ ${ml[i]} =~ $want_re ]]; then sj=$i; mm=$((10#${BASH_REMATCH[1]})); break; fi
    done
    if ((sj == 0)); then mbad "summary line missing or not for slice $hslice"; continue; fi
    for ((i = sj + 1; i < nl - 2; i++)); do
      [[ ${ml[i]} == "bitc: "* ]] || { mbad "text after the summary: ${ml[i]}"; break; }
    done
    kc=0
    for ((i = 1; i < sj; i++)); do [[ ${ml[i]} == "  killed "* ]] && kc=$((kc + 1)); done
    ((kc == mm)) || mbad "killed lines ($kc) do not match the summary's $mm"
    ((mm > 0)) || mbad "zero mutants killed (M = 0)"
    sum=$((sum + mm))
    lshas+=("$(basename -- "$lg") sha256 $(sha12 "$lg") run ${trs}s")
    for ((i = 1; i < nl; i++)); do
      if [[ ${ml[i]} =~ $bad_re ]]; then mbad "bad mutant status line: ${ml[i]}"; break; fi
    done
  done
  # The header's count must be the spec's own mutant count when SPEC is a readable file, so a log for part of a spec
  # cannot pass as the whole. A SPEC that exists but is not a regular file fails. A SPEC that does not exist is compared
  # by name only, as before, and its count is not checked (a declared limit).
  if [[ -n $first_count && -e $mspec && ! -f $mspec ]]; then
    echo "FAIL: mutants: the spec is not a regular file" >&2; mfail=1
  elif [[ -n $first_count && -f $mspec ]]; then
    if ! scount=$(python3 -I -c 'import json, sys; m = json.load(open(sys.argv[1], encoding="utf-8"))["mutants"]; assert isinstance(m, list); print(len(m))' "$mspec" 2>/dev/null); then
      echo "FAIL: mutants: cannot read the mutant count from the spec" >&2; mfail=1
    elif ((scount != first_count)); then
      echo "FAIL: mutants: count $first_count is not the spec's $scount mutants" >&2; mfail=1
    fi
  fi
  if ((nall > 0 && nslice > 0)); then echo "FAIL: mutants: mixed all and slice logs" >&2; mfail=1; fi
  if ((nall == 0 && nslice > 0)); then
    # every slice log must share one N, and K = 1..N must each appear
    read -r -a nsarr <<< "$mns"
    for x in "${nsarr[@]}"; do [[ $x == "${nsarr[0]}" ]] || { echo "FAIL: mutants: mixed slice totals ($mns)" >&2; mfail=1; break; }; done
    if ((mfail == 0)); then
      for ((k = 1; k <= nsarr[0]; k++)); do
        [[ -n ${seen[$k/${nsarr[0]}]-} ]] || { echo "FAIL: mutants: missing slice $k/${nsarr[0]}" >&2; mfail=1; break; }
      done
    fi
  fi
  if ((mfail == 0 && allok)); then
    if ((sum != first_count)); then echo "FAIL: mutants: killed total $sum is not the count $first_count" >&2; mfail=1
    else mev="mutants: $mspec $sum/$first_count killed in ${#mlogs[@]} log(s): $(IFS=';'; echo "${lshas[*]}")"; fi
  fi
  ((mfail)) && fail=1
fi
# strict: the only form a line holding the word "verdict" may take (matched with nocasematch; the line may hold no "<"
# or ">" after its leading quote markers). Group 4 is the approval (an approving word, optional WITH NITS, optional . or
# !); group 8 is an optional 40-hex SHA, which must be the head's. hlab: the head label, matched against a line with its
# leading run of non-letters removed; every such line must match hstrict, whose group 3 is its SHA and which admits only
# spaces and ">" before the label. chead: a head label inside a comment, after any run of non-letters (matched against
# the lower-cased comment text). hlab and hstrict are matched with nocasematch.
strict='^[[:space:]>]*((overall|final)[[:space:]]+)?verdict[[:space:]]*(:|=|—|–|-[[:space:]])[[:space:]]*((approved|approve|safe|merge)([ -]with[ -]nits)?[.!]?)([[:space:]]+([0-9a-f]{40}))?[[:space:]]*$'
hlab='^(reviewed[[:space:]]+)?head[[:space:]]*(:|=|—|–|-[[:space:]])'
hstrict='^[[:space:]>]*(reviewed[[:space:]]+)?head[[:space:]]*(:|=|—|–|-[[:space:]])[[:space:]]*([0-9a-f]{40})[[:space:]]*$'
chead=$'(^|\n)[^[:alpha:]\n]*(reviewed[[:space:]]+)?head[[:space:]]*(:|=|—|–|-[[:space:]])'
for r in "${reviews[@]}"; do
  # A review's base name is printed on the evidence line, so it must be plain ASCII (name_ok: a letter or digit first, then
  # letters, digits, ".", "_" and "-": no ";", space, quote, control or non-ASCII character) and must not hold "verdict" in
  # any case. This runs before the file is read or anything about it is printed, and the FAIL lines never echo the name.
  # The directory part is not printed on the evidence line; it gets the control-byte refusals below.
  b=${r##*/}
  if ! name_ok "$b"; then
    echo "FAIL: a review name must be plain ASCII: letters, digits, \".\", \"_\" and \"-\", starting with a letter or digit" >&2; fail=1; continue
  fi
  bl=${b,,}
  if [[ $bl == *verdict* ]]; then echo "FAIL: a review name contains the word verdict" >&2; fail=1; continue; fi
  # The whole argument, directory part included, is refused for a control character or a C1 byte before any line below
  # prints $r. After this, $r is safe to print: its base name is plain ASCII and the rest has no control byte.
  if arg_bad "$r"; then
    echo "FAIL: a review argument has a control character or a byte in 0x80-0x9f" >&2; fail=1; continue
  fi
  f=$r
  if [[ ! -f $f ]]; then
    # Not a file as given: a bare name resolves under LAND_ASK_REVIEWS_DIR. Unset or empty, there is nowhere to look.
    if [[ -z ${LAND_ASK_REVIEWS_DIR-} ]]; then
      echo "FAIL: $r: no such review file, and LAND_ASK_REVIEWS_DIR is unset or empty (a bare review name resolves under it)" >&2; fail=1; continue
    fi
    f=$LAND_ASK_REVIEWS_DIR/$r
  fi
  # The resolved path (its directory part is the caller's) gets the control-character refusal and is not echoed either.
  if [[ $f == *[[:cntrl:]]* ]] || hasc1 "$f"; then
    echo "FAIL: a review path has a control character or a byte in 0x80-0x9f (check LAND_ASK_REVIEWS_DIR)" >&2; fail=1; continue
  fi
  if [[ ! -f $f ]]; then echo "FAIL: $r: no such review file" >&2; fail=1; continue; fi
  # Read the review once: line endings normalised (a CR before an LF dropped; any other CR becomes an LF, as a renderer
  # breaks the line there), one leading byte-order mark dropped, a leading "* " list bullet turned into "- " (so the
  # star removal cannot hide it), then "*", "_" and backticks removed. An HTML
  # comment fails the review when it holds the word "verdict" or a head line (nothing a reader cannot see may approve,
  # refuse or name a head), or when it is never closed (it would hide the rest of the file). "<!-->" and "<!--->" are
  # empty comments, as in HTML. An opener quoted in code still counts. Then every comment is removed, across lines.
  body=$(LC_ALL=C sed -e $'s/\r$//' < "$f" | tr '\r' '\n' | LC_ALL=C sed -E -e $'1s/^\xef\xbb\xbf//' -e 's/^([[:space:]>]*)[*]([[:space:]]|$)/\1-\2/' | tr -d '*_`')
  cbad=0
  while [[ $body == *'<!--'* ]]; do
    pre=${body%%'<!--'*} post=${body#*'<!--'}
    if [[ $post == '>'* ]]; then com="" post=${post#'>'}
    elif [[ $post == '->'* ]]; then com="" post=${post#'->'}
    elif [[ $post == *'-->'* ]]; then com=${post%%'-->'*} post=${post#*'-->'}
    else cbad=1; break; fi
    [[ ${com,,} == *verdict* ]] && cbad=1
    [[ ${com,,} =~ $chead ]] && cbad=1
    body=$pre$post
  done
  if ((cbad)); then echo "FAIL: $r: an HTML comment holds the word verdict or a head line, or is never closed" >&2; fail=1; continue; fi
  # The SHA must be on a head line: "Head: <sha>" or "Reviewed head: <sha>", with any separator a verdict line takes
  # (":", "=", an em or en dash, or a hyphen and a space) (any case; leading spaces or ">" are allowed). A line is
  # head-labelled when, after its leading run of non-letters (spaces, ">", "#", "-", "+", "*", digits, dots, parens) is
  # removed, it starts with the head label ($hlab). Every head-labelled line must be a strict head line ($hstrict: only
  # spaces or ">" before the label, then a separator, one 40-hex SHA and only spaces), or the review fails: a list-item,
  # numbered or heading head line, a second SHA or any other text after the SHA. Every head line must name the same
  # SHA, and it must be SHA exactly, so a review of another head that names SHA in a "delta from" or "Base:" line does
  # not cover it.
  hs=() hbad=0
  while IFS= read -r line; do
    lead=${line%%[[:alpha:]]*}
    shopt -s nocasematch
    if [[ ${line#"$lead"} =~ $hlab ]]; then
      if [[ $line =~ $hstrict ]]; then hs+=("${BASH_REMATCH[3],,}"); else hbad=1; fi
    fi
    shopt -u nocasematch
  done < <(printf '%s\n' "$body" | LC_ALL=C grep -i 'head')
  if ((hbad)); then echo "FAIL: $r: a head line is not exactly the label, a separator and one 40-hex sha" >&2; fail=1; continue; fi
  ((${#hs[@]})) && mapfile -t hs < <(printf '%s\n' "${hs[@]}" | sort -u)
  if ((${#hs[@]} == 0)); then echo "FAIL: $r: no head line (Head: <40-hex sha>) names $sha" >&2; fail=1; continue; fi
  if ((${#hs[@]} > 1)) || [[ ${hs[0]} != "$sha" ]]; then echo "FAIL: $r: its head line does not name $sha alone" >&2; fail=1; continue; fi
  # Allow-list, fail closed: every line that holds the word "verdict" (any case, any suffix) must match $strict, which
  # admits no "<" anywhere and ">" only among the leading markers, so no tag, autolink or other angle-bracket text can
  # sit on it. Any other line holding the word fails the review, so a refusal cannot hide on, before or after it. Each
  # strict line adds its approval to vt; a line that is not strict adds its own text and fails. A SHA on a strict line
  # must be the head's.
  vt=() bad=0
  while IFS= read -r line; do
    shopt -s nocasematch
    if [[ $line =~ $strict ]]; then
      vt+=("${BASH_REMATCH[4]}")
      [[ -z ${BASH_REMATCH[8]} || ${BASH_REMATCH[8],,} == "$sha" ]] || bad=1
    else
      vt+=("$line"); bad=1
    fi
    shopt -u nocasematch
  done < <(printf '%s\n' "$body" | LC_ALL=C grep -i 'verdict')
  if ((${#vt[@]} == 0)) || ((bad)) || (($(printf '%s\n' "${vt[@]^^}" | sort -u | wc -l) > 1)); then
    echo "FAIL: $r: verdict text '$(IFS='|'; echo "${vt[*]-none}")' is not a single strict approval" >&2; fail=1; continue
  fi
  ev+=("$(basename -- "$f") (sha256 $(sha12 "$f")) \"Verdict: ${vt[0]}\" covers $sha")
done
if ((monly)); then
  ((fail)) && exit 1
  # Line 1 is the --mutants evidence line ("mutants: SPEC S/C killed ...") with its prefix swapped to "mutants-only:". It
  # is coupled to the wording of mev above: change that wording and this line changes with it (the exact-prefix tests pin it).
  printf '%s\n' "mutants-only:${mev#mutants:}" "not a land-ask approval: no review was checked"
  exit 0
fi
if ((havechk)); then
  # CI check runs. One python3 -I call reads the three files with strict JSON and prints only fixed words and integers:
  # "FAIL: checks: ..." lines, or one "OK R S X" line (R runs, S success, X 1 when the CodeQL exception was used).
  chk_py=$(cat <<'PY'
import json, re, sys

sha, cf, haspr, pf, hasal, af = sys.argv[1:7]


def bad_const(c):
    raise ValueError("constant")


def no_dups(pairs):
    d = {}
    for k, v in pairs:
        if k in d:
            raise ValueError("duplicate key")
        d[k] = v
    return d


def load(path):
    with open(path, "rb") as f:
        raw = f.read()
    return json.loads(raw.decode("utf-8"), parse_constant=bad_const, object_pairs_hook=no_dups)


def fail(msg):
    print("FAIL: checks: " + msg)


try:
    doc = load(cf)
except Exception:
    fail("the check-runs file is missing or is not one strict JSON document")
    sys.exit(1)

runs = None
if isinstance(doc, dict):
    tc = doc.get("total_count")
    cr = doc.get("check_runs")
    if isinstance(tc, int) and not isinstance(tc, bool) and isinstance(cr, list) and tc == len(cr) and len(cr) > 0:
        good = True
        for r in cr:
            if not isinstance(r, dict):
                good = False
                break
            for k in ("name", "head_sha", "status"):
                if not isinstance(r.get(k), str):
                    good = False
            if "conclusion" not in r or not (r["conclusion"] is None or isinstance(r["conclusion"], str)):
                good = False
        if good:
            runs = cr
if runs is None:
    fail("the check-runs file is not a complete check-runs object (total_count equal to the runs listed, at least one run, every run with its fields)")
    sys.exit(1)

title_re = re.compile(r"[0-9]{1,6} configurations not found")
total = len(runs)
success = 0
cand = 0
codeql = 0
other_head = 0
blocked = 0
for r in runs:
    if r["name"] == "CodeQL":
        codeql += 1
    if r["head_sha"] != sha:
        other_head += 1
        blocked += 1
        continue
    if r["status"] == "completed" and r["conclusion"] == "success":
        success += 1
        continue
    out = r.get("output")
    title = out.get("title") if isinstance(out, dict) else None
    if (r["name"] == "CodeQL" and r["status"] == "completed" and r["conclusion"] == "neutral"
            and isinstance(title, str) and title_re.fullmatch(title)):
        cand += 1
    else:
        blocked += 1

pr_ok = False
login = oid = None
if haspr == "1":
    try:
        p = load(pf)
        a = p["author"]
        login, oid = a["login"], p["headRefOid"]
        pr_ok = isinstance(login, str) and isinstance(oid, str)
    except Exception:
        pr_ok = False
    if not pr_ok:
        fail("the --pr file is missing or is not a PR object with author login and headRefOid")
al_ok = False
al_n = 0
if hasal == "1":
    try:
        al = load(af)
        al_ok = isinstance(al, list)
        al_n = len(al) if al_ok else 0
    except Exception:
        al_ok = False
    if not al_ok:
        fail("the --alerts file is missing or is not a JSON array")
    elif al_n > 0:
        fail("%d open code-scanning alerts" % al_n)

use = (cand == 1 and codeql == 1 and haspr == "1" and hasal == "1" and pr_ok and al_ok and al_n == 0
       and login in ("app/dependabot", "dependabot[bot]") and oid == sha)
if cand and not use:
    blocked += cand
if blocked:
    fail("%d of %d check runs are not completed success on the head (%d for another head)" % (blocked, total, other_head))
bad = blocked or (haspr == "1" and not pr_ok) or (hasal == "1" and (not al_ok or al_n > 0))
if bad:
    sys.exit(1)
print("OK %d %d %d" % (total, success, 1 if use else 0))
PY
)
  chk_rc=0
  chk_out=$(python3 -I -c "$chk_py" "$sha" "$chkfile" "$havepr" "$prfile" "$haveal" "$alfile" 2>/dev/null) || chk_rc=$?
  chk_ok=0
  while IFS= read -r cl; do
    if ((chk_rc == 0)) && [[ $cl =~ ^OK\ ([0-9]+)\ ([0-9]+)\ ([01])$ ]]; then
      chk_ok=1
      cev="checks: ${BASH_REMATCH[1]} check runs, ${BASH_REMATCH[2]} success"
      [[ ${BASH_REMATCH[3]} == 1 ]] && cev+="; CodeQL neutral excused: dependabot PR, 0 open alerts"
    elif [[ $cl == "FAIL: checks: "* ]]; then
      echo "$cl" >&2; chk_ok=0; fail=1
    fi
  done <<< "$chk_out"
  if ((!chk_ok && !fail)); then echo "FAIL: checks: the check-runs check could not run (python3 missing or failed)" >&2; fail=1; fi
fi
((fail)) && exit 1
printf 'review: %s\n' "$(IFS=';'; echo "${ev[*]}")"
[[ -n $cev ]] && printf '%s\n' "$cev"
[[ -n $mev ]] && printf '%s\n' "$mev"
exit 0
