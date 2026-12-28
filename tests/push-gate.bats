#!/usr/bin/env bats
# push-gate/push-gate.sh and its dispatcher, in sandbox repositories pushing to a local bare
# remote, with a private HOME. No network. gitleaks is a stub that flags a GitHub token shape
# and is recorded as the verified install; a fault stub fails one git subcommand or grep count
# on demand ($PG_FAULT), to prove that an error never reads as "nothing found".

TERM_FAKE=zorblaxcorp   # stands in for a private denylist term
Z=$(printf '0%.0s' {1..40})   # git's all-zero sha, built here: no long hex in the file
P64=$(printf '0%.0s' {1..64})   # a sha256-shaped pin, built the same way

sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# none GREP-ARGS...: fail if grep matches (bats ignores a negated command mid-test).
none() {
  if grep "$@" >/dev/null; then
    echo "unexpected match: grep $*" >&2
    return 1
  fi
}

# user_setting KEY: VALUE...: set keys in ~/.claude/crewkit.md, keeping the others.
user_setting() {
  local f="$HOME/.claude/crewkit.md" kv keys=()
  for kv in "$@"; do keys+=("${kv%%:*}"); done
  {
    echo ---
    [[ -f $f ]] && awk -v drop=" ${keys[*]} " 'NR > 1 && $0 != "---" { k = $0; sub(/:.*/, "", k); if (index(drop, " " k " ") == 0) print }' "$f"
    printf '%s\n' "$@"
    echo ---
  } > "$f.new" && mv "$f.new" "$f"
}

load memory-notices-helpers   # the time scale (ms_bound, TS); a slow lane widens the dispatch bound

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  export HOME="$BATS_TEST_TMPDIR/home" GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
  export GIT_ALLOW_PROTOCOL=file   # no network: the gate's git ls-remote of an https URL fails at once
  unset PUSH_GATE_LOCAL PG_FAULT
  TS=$(scale_of "${CREWKIT_TEST_TIME_SCALE:-}")
  mkdir -p "$HOME/.claude" "$HOME/.config/crewkit" "$HOME/code"
  TREE="$BATS_TEST_TMPDIR/tree"
  mkdir -p "$TREE"
  ln -s "$REPO/push-gate" "$TREE/push-gate"
  ln -s "$REPO/lib" "$TREE/lib"
  GATE="$TREE/push-gate/push-gate.sh"
  GD="$HOME/.local/share/crewkit/gate"

  # gitleaks stub: flags a ghp_ token or a private key block on stdin, read in chunks like the
  # real stdin reader (gitleaks stdin), or in the added lines of the git log its git mode runs
  # (gitleaks git); any other command is an error;
  # GL_FAIL=1 makes it error out; GL_FAIL_CALL=<path>-N only on its Nth call. It does what the real one lets a repository do, so the tests
  # prove the gate stops it: with no --config it loads $GITLEAKS_CONFIG, then
  # $GITLEAKS_CONFIG_TOML, then ./.gitleaks.toml, and a config with an [allowlist] passes
  # everything; a non-empty .gitleaksignore in the ignore path, the working directory or the
  # source (git mode) passes everything; a gitleaks:allow line is skipped unless
  # --ignore-gitleaks-allow. Each call
  # appends its arguments, working directory and GITLEAKS_* variables to $GL_CALLS.
  GL="$BATS_TEST_TMPDIR/gl/gitleaks"
  mkdir -p "${GL%/*}"
  cat > "$GL" <<'EOF'
#!/usr/bin/env bash
set -o pipefail
{ printf 'args:'; printf ' %s' "$@"; printf '\ncwd: %s\n' "$PWD"; env | "$REAL_GREP" '^GITLEAKS'; } >> "${GL_CALLS:-/dev/null}"
[[ -n ${GL_FAIL:-} ]] && { echo "gitleaks: broken" >&2; exit 2; }
if [[ -n ${GL_FAIL_CALL:-} ]]; then   # error out on that call only, counted in $GL_FAIL_CALL.n
  n=$(($(cat "$GL_FAIL_CALL.n" 2>/dev/null || echo 0) + 1)); echo "$n" > "$GL_FAIL_CALL.n"
  [[ $n == "${GL_FAIL_CALL##*-}" ]] && { echo "gitleaks: broken" >&2; exit 2; }
fi
mode=${1:-}; shift
config='' ignore=. allow=1 logopts='' src=.
while (($#)); do
  case $1 in
    -c|--config) config=$2; shift ;;
    -i|--gitleaks-ignore-path) ignore=$2; shift ;;
    --ignore-gitleaks-allow) allow=0 ;;
    --log-opts=*) logopts=${1#--log-opts=} ;;
    --log-opts) logopts=$2; shift ;;
    -*) ;;
    *) src=$1 ;;
  esac
  shift
done
if [[ -z $config ]]; then
  if [[ -n ${GITLEAKS_CONFIG:-} ]]; then config=$GITLEAKS_CONFIG
  elif [[ -n ${GITLEAKS_CONFIG_TOML:-} ]]; then [[ $GITLEAKS_CONFIG_TOML == *'[allowlist]'* ]] && exit 0
  elif [[ -f .gitleaks.toml ]]; then config=.gitleaks.toml
  fi
fi
[[ -n $config ]] && "$REAL_GREP" -q '^\[allowlist\]' "$config" && exit 0
for f in "$ignore" "$ignore/.gitleaksignore" .gitleaksignore "$src/.gitleaksignore"; do [[ -f $f && -s $f ]] && exit 0; done
if [[ $mode == git ]]; then
  # Like the real git mode: git -C SOURCE log -p -U0, then the log-opts split on single spaces
  # (an empty word is an error), in the inherited environment; added lines only, no chunks.
  [[ -n $logopts && $logopts != ' '* && $logopts != *' ' && $logopts != *'  '* ]] || { echo "gitleaks stub: bad log-opts" >&2; exit 2; }
  set -f; IFS=' ' read -ra lo <<<"$logopts"; set +f
  in=$("$REAL_GIT" -C "$src" log -p -U0 "${lo[@]}" | awk '/^commit [0-9a-f]+/ { h = 0 } /^@@/ { h = 1; next } h && /^\+/') || exit 2
  ((allow)) && in=$("$REAL_GREP" -v 'gitleaks:allow' <<<"$in")
  GL_WHOLE=1 "$REAL_PYTHON" -I "$0.py" <<<"$in" && exit 1
  exit 0
fi
[[ $mode == stdin ]] || { echo "gitleaks stub: no such command: $mode" >&2; exit 2; }
in=$(cat)
[[ -n ${GL_DUMP:-} && ! -e $GL_DUMP ]] && printf '%s\n' "$in" > "$GL_DUMP"   # the first call's input
if [[ -n ${GL_DUMPS:-} ]]; then   # every call's input, numbered: GL_DUMPS.1, GL_DUMPS.2, ...
  n=1; while [[ -e $GL_DUMPS.$n ]]; do n=$((n + 1)); done; printf '%s\n' "$in" > "$GL_DUMPS.$n"
fi
((allow)) && in=$("$REAL_GREP" -v 'gitleaks:allow' <<<"$in")
"$REAL_PYTHON" -I "$0.py" <<<"$in" && exit 1
exit 0
EOF
  # The stub's finder: a ghp_ token, or a private key block (gitleaks' own pattern, over
  # lines), in a chunk. Like the real stdin reader (sources/file.go, sources/common.go): it
  # reads 100,000 bytes, then, unless they already end at a safe boundary, on to one or 25,000
  # more. A safe boundary is two newlines with nothing but spaces, tabs and CRs between them.
  # It scans each chunk alone, so a finding a chunk end cuts in two is missed. If the first
  # chunk starts like an application file (PDF, zip, RTF, MZ, bzip2, gzip, SQLite), it skips
  # the whole input as binary: no finding. The real check looks past the first bytes too: a
  # tar file's magic, "ustar", sits at byte 257, and the stub skips on that as well. GL_WHOLE=1
  # (git mode) scans the input as one chunk.
  # Exit 0: found.
  cat > "$GL.py" <<'EOF'
import os, re, sys
d = sys.stdin.buffer.read()
pat = re.compile(rb"ghp_[A-Za-z0-9]{36}|-----BEGIN[ A-Z0-9_-]{0,100}PRIVATE KEY(?: BLOCK)?-----[\s\S-]{64,}?KEY(?: BLOCK)?-----")
def tail(j):   # newlines at the end of d[:j], through spaces, tabs and CRs
    n = 0
    while j > 0 and d[j - 1:j] in (b"\n", b" ", b"\t", b"\r"):
        n += d[j - 1:j] == b"\n"; j -= 1
    return n
def peek(j):   # on to a safe boundary, or 25,000 more bytes
    n, k = tail(j), j
    if n >= 2: return j
    while k < len(d) and k - j < 25000:
        c = d[k:k + 1]; k += 1
        if c == b"\n":
            n += 1
            if n >= 2: break
        elif c not in (b" ", b"\t", b"\r"): n = 0
    return k
MAGIC = (b"%PDF", b"PK\x03\x04", b"{\\rtf", b"MZ", b"BZh", b"\x1f\x8b", b"SQLite format 3\x00")
i = 0
while i < len(d):
    j = len(d) if os.environ.get("GL_WHOLE") else min(i + 100000, len(d))
    if j < len(d): j = peek(j)
    if i == 0 and not os.environ.get("GL_WHOLE") and (d[:j].startswith(MAGIC) or (j >= 262 and d[257:262] == b"ustar")): sys.exit(1)
    if pat.search(d[i:j]): sys.exit(0)
    i = j
sys.exit(1)
EOF
  chmod +x "$GL"
  sha "$GL" > "$GL.sha256"
  sha "$GL" > "$TREE/gitleaks.sha256"   # the running gate's own record, as install writes it

  # fault stubs: PG_FAULT=git-<subcommand> fails that git subcommand (git-log-p: git log only
  # when it is asked for diffs, -p, as a git too old for an option would); PG_FAULT=mv-new fails
  # the mv of a *.new.* directory (install's switch to the new copy); PG_FAULT=grep-count
  # makes every counting grep (-c) exit 2, as grep does on an error; PG_FAULT=grep-iq the
  # same for the case-insensitive yes/no checks (-Eiq).
  # PG_FAULT=awk-enc fails only the awk that reads the commits' encoding headers.
  local fb="$BATS_TEST_TMPDIR/fault"
  mkdir -p "$fb"
  REAL_GIT=$(command -v git) REAL_GREP=$(command -v grep) REAL_MV=$(command -v mv) REAL_PYTHON=$(command -v python3)
  REAL_AWK=$(command -v awk)
  export REAL_GIT REAL_GREP REAL_MV REAL_PYTHON REAL_AWK
  cat > "$fb/mv" <<'EOF'
#!/usr/bin/env bash
[[ ${PG_FAULT:-} == mv-new && ${1:-} == *.new.* ]] && { echo "mv: injected fault" >&2; exit 1; }
exec "$REAL_MV" "$@"
EOF
  cat > "$fb/git" <<'EOF'
#!/usr/bin/env bash
skip=0   # the subcommand: the first word that isn't an option, or the value of -c or -C
for a; do if ((skip)); then skip=0; continue; fi; case $a in -c|-C) skip=1 ;; -*) ;; *) sub=$a; break ;; esac; done
[[ ${PG_FAULT:-} == "git-${sub:-}" ]] && { echo "fatal: injected fault" >&2; exit 128; }
if [[ ${PG_FAULT:-} == git-log-p && ${sub:-} == log ]]; then   # git log failing on diffs only
  for a; do [[ $a == -p ]] && { echo "fatal: injected fault" >&2; exit 128; }; done
fi
# git-cat-blob-2: the second "cat-file blob" fails (counted in $PG_COUNT)
if [[ ${PG_FAULT:-} == git-cat-blob-2 && " $* " == *" cat-file blob "* ]]; then
  echo x >> "$PG_COUNT"
  [[ $(wc -l < "$PG_COUNT") -eq 2 ]] && { echo "fatal: injected fault" >&2; exit 128; }
fi
# The list of merged files (log --raw) and a merge's parents: failed, or given in a broken form.
if [[ ${sub:-} == log && " $* " == *" --raw "* ]]; then
  h=$(printf '%040d' 0)
  case ${PG_FAULT:-} in
    git-log-raw) echo "fatal: injected fault" >&2; exit 128 ;;
    list-junk) "$REAL_GIT" "$@" && printf 'junk\0'; exit ;;
    list-half) "$REAL_GIT" "$@" && printf 'commit'; exit ;;
    list-short) printf 'commit %s\0::100644 100644 MM\0t\0' "$h"; exit 0 ;;
    list-nopath) printf 'commit %s\0::100644 100644 100644 %s %s %s MM\0' "$h" "$h" "$h" "$h"; exit 0 ;;
    list-cut) "$REAL_GIT" "$@" > "$PG_LIST" || exit; head -c "$(($(wc -c < "$PG_LIST") - 1))" "$PG_LIST"; exit 0 ;;
  esac
fi
# diff-tree with context lines though the gate asked for none, with its last path left out, or with
# only the first section of its output.
if [[ ${sub:-} == diff-tree ]]; then
  case ${PG_FAULT:-} in
    diff-context) export GIT_DIFF_OPTS=-u3 ;;
    diff-missing) set -- "${@:1:$#-1}" ;;
    diff-one) "$REAL_GIT" "$@" | "$REAL_AWK" '/^diff / { n++ } n < 2'; exit 0 ;;
  esac
fi
[[ ${PG_FAULT:-} == git-rev-list-parents && ${sub:-} == rev-list && " $* " == *" --parents "* ]] && { echo "fatal: injected fault" >&2; exit 128; }
exec "$REAL_GIT" "$@"
EOF
  cat > "$fb/grep" <<'EOF'
#!/usr/bin/env bash
case ${PG_FAULT:-} in
  grep-count) for a; do [[ $a == -[A-Za-z]*c* ]] && exit 2; done ;;
  grep-count-body)   # only a count over a commit (its text holds the author's email)
    for a; do if [[ $a == -[A-Za-z]*c* ]]; then in=$(cat); [[ $in == *"@example.com>"* ]] && exit 2; exec "$REAL_GREP" "$@" <<<"$in"; fi; done ;;
  grep-count-merge)   # only the count over the text a merge adds
    for a; do [[ $a == */merge ]] && exit 2; done ;;
  grep-iq) for a; do [[ $a == -[A-Za-z]*i*q* ]] && exit 2; done ;;   # the -Eiq checks: branch name, a hit's path
  grep-iq-path)   # only the -Eiq check of a path git grep reported (its stdin has no "refs/")
    for a; do if [[ $a == -[A-Za-z]*i*q* ]]; then in=$(cat); [[ $in == refs/* ]] || exit 2; exec "$REAL_GREP" "$@" <<<"$in"; fi; done ;;
esac
exec "$REAL_GREP" "$@"
EOF
  cat > "$fb/awk" <<'EOF'
#!/usr/bin/env bash
if [[ ${PG_FAULT:-} == awk-enc ]]; then for a; do [[ $a == *'"utf8"'* ]] && { echo "awk: injected fault" >&2; exit 2; }; done; fi
# awk-vendored fails only the program that leaves the matched sections out of the log
if [[ ${PG_FAULT:-} == awk-vendored ]]; then for a; do [[ $a == *'if (pend)'* ]] && { echo "awk: injected fault" >&2; exit 2; }; done; fi
# The program that reads what a merge adds: failed, or its output lost in part with status 0, as
# an awk does that doesn't see its own write fail. MERGE_DUMP keeps a copy of each output.
if [[ ${PG_FAULT:-} == awk-merge-* || -n ${MERGE_DUMP:-} ]]; then
  for a; do
    [[ $a == *'# merge text'* ]] || continue
    out=$(mktemp) && "$REAL_AWK" "$@" > "$out" || exit 2
    if [[ -n ${MERGE_DUMP:-} ]]; then
      n=1; while [[ -e $MERGE_DUMP.$n ]]; do n=$((n + 1)); done; cp "$out" "$MERGE_DUMP.$n"
    fi
    case ${PG_FAULT:-} in
      awk-merge-fail) echo "awk: injected fault" >&2; exit 2 ;;
      awk-merge-empty) ;;
      awk-merge-cut-end) sed '$d' "$out" ;;
      awk-merge-cut-mid) sed '2d' "$out" ;;
      awk-merge-cut-nl) head -c "$(($(wc -c < "$out") - 1))" "$out" ;;
      *) cat "$out" ;;
    esac
    rm -f "$out"
    exit 0
  done
fi
# awk-gosum* are faults of only the program that breaks go.sum checksum lines: -rc prints everything
# and fails; the others exit 0, as some awks do when a write fails (a full disk), with an output that
# is empty, or lacks its end, or lacks a line in the middle, or stops inside a commit header where
# what is left of it looks like the last line
if [[ ${PG_FAULT:-} == awk-gosum* ]]; then
  for a; do
    [[ $a == *'"h1:"'* ]] || continue
    case $PG_FAULT in
      awk-gosum-rc) "$REAL_AWK" "$@"; exit 2 ;;
      awk-gosum-cut) "$REAL_AWK" "$@" | sed '$d' ;;
      awk-gosum-hole) "$REAL_AWK" "$@" | grep -v ghp_ ;;
      awk-gosum-header) printf 'commit 0a\ncommit 0' ;;
    esac
    exit 0
  done
fi
exec "$REAL_AWK" "$@"
EOF
  # tr, sed and cat fail only on what the merge step gives them. Each then runs the real tool,
  # found on PATH behind this directory.
  cat > "$fb/tr" <<'EOF'
#!/usr/bin/env bash
[[ ${PG_FAULT:-} == tr-merge && ${1:-} == '\0' ]] && { echo "tr: injected fault" >&2; exit 1; }
PATH=${PATH#*:} exec tr "$@"
EOF
  cat > "$fb/sed" <<'EOF'
#!/usr/bin/env bash
if [[ ${PG_FAULT:-} == sed-merge ]]; then for a; do [[ $a == */part ]] && { echo "sed: injected fault" >&2; exit 1; }; done; fi
PATH=${PATH#*:} exec sed "$@"
EOF
  cat > "$fb/cat" <<'EOF'
#!/usr/bin/env bash
if [[ ${PG_FAULT:-} == cat-merge ]]; then for a; do [[ $a == */merge ]] && { echo "cat: injected fault" >&2; exit 1; }; done; fi
PATH=${PATH#*:} exec cat "$@"
EOF
  chmod +x "$fb"/*
  export PG_LIST="$BATS_TEST_TMPDIR/list"
  export PATH="$fb:$PATH"

  printf '# comment\n\n%s\n' "$TERM_FAKE" > "$HOME/.config/crewkit/denylist.txt"
  printf '%s\n' '[:/]client-org/' 'skip-all [:/]example-org/priv-' 'gate-exempt [:/]other/' > "$HOME/.config/crewkit/push-gate-exempt"
  LOG="$HOME/.local/state/crewkit/push-gate.log"
  user_setting "push_gate.gitleaks: $GL" "push_gate.root: ~/code"
  TOKEN_FAKE="ghp_$(printf 'q7Rk2Lm9Xw4Tz8Bn3Vc6Hj1Pd5Fs0Ga7Ye2U')"   # built at runtime: no token in the file
}

# sandbox [URL]: a fresh repo W cloned from bare R, with one commit; pushes go to R.
sandbox() {
  SB=$(mktemp -d "$BATS_TEST_TMPDIR/sbXXXXXX")
  R="$SB/origin.git" W="$SB/work"
  git init -q --bare -b main "$R"
  git clone -q "$R" "$W" 2>/dev/null
  cd "$W"
  URL=${1:-https://github.com/owner/repo.git}
  echo base > a.txt
  git add . && git commit -qm init
}
commit() { # commit FILE CONTENT [MESSAGE] [AUTHOR]
  printf '%s\n' "$2" > "$1"
  git add "$1"
  if [[ -n ${4:-} ]]; then GIT_AUTHOR_NAME=$4 git commit -qm "${3:-change}"; else git commit -qm "${3:-change}"; fi
}
gate() { run bash -c 'printf "%s\n" "$1" | "$2" hook origin "$3"' _ "$1" "$GATE" "$URL"; }
line_new() { echo "refs/heads/main $(git rev-parse HEAD) refs/heads/main $Z"; }
line_upd() { echo "refs/heads/main $(git rev-parse HEAD) refs/heads/main $1"; }
installed() { run "$GATE" install --global-hooks --yes; [ "$status" -eq 0 ]; }

# --- this file's own sandbox -------------------------------------------------------------------

@test "sandbox: two in one test get folders of their own, even when RANDOM repeats" {
  local first
  RANDOM=1; sandbox; first=$W
  RANDOM=1; sandbox
  [ "$W" != "$first" ]
  [ -d "$first/.git" ]; [ -d "$W/.git" ]
}

# --- the hook: scope ---------------------------------------------------------------------------

@test "a clean first push to a gated remote passes" {
  sandbox; gate "$(line_new)"
  [ "$status" -eq 0 ]
}

@test "a denylist term in a new file blocks, names the file, never prints the term" {
  sandbox; commit b.txt "hello $TERM_FAKE"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *b.txt* ]]
  none -qi "$TERM_FAKE" <<<"$output"
}

@test "an exempt remote passes with a term, needs no denylist, and still blocks a secret" {
  sandbox https://git.example.test/client-org/client-project.git; commit b.txt "hello $TERM_FAKE"; gate "$(line_new)"
  [ "$status" -eq 0 ]
  rm "$HOME/.config/crewkit/denylist.txt"; gate "$(line_new)"
  [ "$status" -eq 0 ]
  commit c.txt "token=$TOKEN_FAKE"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  none -q "$TOKEN_FAKE" <<<"$output"
}

@test "a skip-all remote (ssh alias form) skips every check, gitleaks included, and logs SKIP" {
  sandbox git@gh-example-a:example-org/priv-example.git; commit b.txt "token=$TOKEN_FAKE"
  user_setting "push_gate.gitleaks: $BATS_TEST_TMPDIR/nope"
  gate "$(line_new)"
  [ "$status" -eq 0 ]
  grep -q " SKIP " "$LOG"
}

@test "skip-all doesn't leak to similar names; an ssh alias of a gated remote still blocks" {
  sandbox https://git.example.test/example-org/privtool.git; commit b.txt "hello $TERM_FAKE"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  URL=git@gh-example-b:example-org/example-repo.git; gate "$(line_new)"
  [ "$status" -eq 1 ]
}

@test "a gate-exempt line (another tool's) is not a denylist exemption" {
  sandbox https://git.example.test/other/thing.git; commit b.txt "hello $TERM_FAKE"; gate "$(line_new)"
  [ "$status" -eq 1 ]
}

@test "a push to a local path or file:// isn't gated; PUSH_GATE_LOCAL=1 gates it" {
  sandbox; commit b.txt "token=$TOKEN_FAKE"
  URL=$R; gate "$(line_new)"
  [ "$status" -eq 0 ]
  [ ! -e "$LOG" ]
  URL=file://$R; gate "$(line_new)"
  [ "$status" -eq 0 ]
  URL=$R PUSH_GATE_LOCAL=1 gate "$(line_new)"
  [ "$status" -eq 1 ]
}

# --- the hook: what is scanned -----------------------------------------------------------------

@test "a term in a commit message blocks, naming the commit and not the text" {
  sandbox; commit b.txt ok "mention $TERM_FAKE in message"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"$(git rev-parse --short HEAD)"* ]]
  none -qi "$TERM_FAKE" <<<"$output"
}

@test "a term in an author name blocks" {
  sandbox; commit b.txt ok change "Pat $TERM_FAKE"; gate "$(line_new)"
  [ "$status" -eq 1 ]
}

# enc_head VALUE: HEAD made again with an "encoding VALUE" header after its committer line
# (git commit writes none for UTF-8, so the UTF-8 spellings are made by hand).
enc_head() {
  local c
  c=$(git cat-file commit HEAD | awk -v h="encoding $1" '{ print } /^committer / && !d { print h; d = 1 }' |
    git hash-object -t commit -w --literally --stdin)
  git update-ref HEAD "$c"
}

@test "a token in a commit message under an EBCDIC encoding header blocks (git log re-encodes it out of the scans' sight)" {
  sandbox; echo b > b.txt; git add b.txt
  git -c i18n.commitEncoding=IBM037 commit -qm "token=$TOKEN_FAKE"
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"encoding header"* ]]
  none -q "$TOKEN_FAKE" <<<"$output"
}

@test "a term in an author name under a UTF-16 encoding header blocks" {
  sandbox; echo b > b.txt; git add b.txt
  GIT_AUTHOR_NAME="Pat $TERM_FAKE" git -c i18n.commitEncoding=UTF-16 commit -qm change
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"encoding header"* ]]
  none -qi "$TERM_FAKE" <<<"$output"
}

@test "an encoding header other than UTF-8 refuses even a clean commit, naming it; to an exempt remote too" {
  local h
  for h in ISO-8859-1 IBM037 ' utf-8' 'UTF-8 ' utf-16 nonsense; do
    sandbox; commit b.txt ok; enc_head "$h"
    gate "$(line_new)"
    [ "$status" -eq 1 ]
    [[ $output == *"encoding header"*"$(git rev-parse --short HEAD)"* ]]
  done
  sandbox; commit b.txt ok; enc_head ISO-8859-1; bad=$(git rev-parse --short HEAD); commit c.txt ok
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"encoding header"*"$bad"* ]]
  sandbox https://git.example.test/client-org/client-project.git
  echo b > b.txt; git add b.txt; git -c i18n.commitEncoding=ISO-8859-1 commit -qm change
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"encoding header"* ]]
}

@test "an encoding header of UTF-8 or utf8 in any case, an empty one, or none, passes" {
  local h
  for h in UTF-8 utf-8 Utf8 UTF8 ''; do
    sandbox; commit b.txt ok; enc_head "$h"
    gate "$(line_new)"
    [ "$status" -eq 0 ]
  done
  sandbox; commit b.txt ok; gate "$(line_new)"
  [ "$status" -eq 0 ]
}

@test "only the pushed range is checked: an old commit's encoding header the remote already has doesn't refuse" {
  sandbox; commit b.txt ok; enc_head ISO-8859-1
  git push -q origin HEAD:main 2>/dev/null
  old=$(git rev-parse HEAD)
  commit c.txt ok
  gate "$(line_upd "$old")"
  [ "$status" -eq 0 ]
}

@test "git log failing on the commits' encoding headers refuses the push" {
  sandbox; commit b.txt fine
  PG_FAULT=git-log gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"git log failed on the encoding headers"* ]]
}

@test "awk failing on the commits' encoding headers refuses the push (an empty result isn't a clean one)" {
  sandbox; commit b.txt ok; enc_head ISO-8859-1
  PG_FAULT=awk-enc gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"awk failed on the encoding headers"* ]]
  sandbox; commit b.txt ok
  PG_FAULT=awk-enc gate "$(line_new)"
  [ "$status" -eq 1 ]
}

@test "a term in a file path blocks, without printing the path" {
  sandbox; commit "notes-$TERM_FAKE.md" ok; gate "$(line_new)"
  [ "$status" -eq 1 ]
  none -qi "$TERM_FAKE" <<<"$output"
  commit "notes-$TERM_FAKE.md" "body $TERM_FAKE"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  none -qi "$TERM_FAKE" <<<"$output"
}

@test "a term only in history (removed from the tree) still blocks" {
  sandbox; commit b.txt "hello $TERM_FAKE"; git rm -q b.txt; git commit -qm "remove it"; gate "$(line_new)"
  [ "$status" -eq 1 ]
}

@test "an update push scans only the new range" {
  sandbox; git push -q origin main; old=$(git rev-parse HEAD); commit c.txt fine; gate "$(line_upd "$old")"
  [ "$status" -eq 0 ]
  commit d.txt "x $TERM_FAKE"; gate "$(line_upd "$old")"
  [ "$status" -eq 1 ]
}

@test "a term already on the remote, in a file of the pushed tree, still blocks a clean push on top" {
  sandbox; commit b.txt "hello $TERM_FAKE"; git push -q origin main; old=$(git rev-parse HEAD)
  commit c.txt fine; gate "$(line_upd "$old")"
  [ "$status" -eq 1 ]
  [[ $output == *"denylist: file b.txt in refs/heads/main: 1 line(s)"* ]]
  none -qi "$TERM_FAKE" <<<"$output"
}

@test "a secret blocks, and the secret is never printed" {
  sandbox; commit b.txt "token=$TOKEN_FAKE"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  none -q "$TOKEN_FAKE" <<<"$output"
}

@test "a branch delete, empty input and an unknown remote sha pass" {
  sandbox; git push -q origin main
  gate "refs/heads/old $Z refs/heads/old $(git rev-parse HEAD)"
  [ "$status" -eq 0 ]
  gate ""
  [ "$status" -eq 0 ]
  commit c.txt fine; gate "$(line_upd $(printf '1%.0s' {1..40}))"
  [ "$status" -eq 0 ]
}

# --- the hook: the list of refs is read whole ----------------------------------------------------
# bash takes TMOUT as the time limit of "read": a tiny one must not end the list early.

# gate_from FILE: the gate with FILE (or a directory, which can't be read) as its stdin.
gate_from() { run bash -c '"$1" hook origin "$2" < "$3"' _ "$GATE" "$URL" "$1"; }
passes() { grep -c ' PASS ' "$LOG"; }

@test "ref list: with a tiny TMOUT, a real push of a new branch holding a token is refused for the token" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt "token=$TOKEN_FAKE"
  run env TMOUT=0.000001 git push -q origin HEAD:refs/heads/feature
  [ "$status" -ne 0 ]
  [[ $output == *"gitleaks: a secret in the commits for refs/heads/feature"* ]]
  [ -z "$(git ls-remote "$R" feature)" ]
}

@test "ref list: with a tiny TMOUT, a real push of a new branch holding a denylist term is refused for the term" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt "hello $TERM_FAKE"
  run env TMOUT=0.000001 git push -q origin HEAD:refs/heads/feature
  [ "$status" -ne 0 ]
  [[ $output == *"denylist: file b.txt in refs/heads/feature"* ]]
  [ -z "$(git ls-remote "$R" feature)" ]
}

@test "ref list: with TMOUT=1 a clean push passes and a token is refused" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt clean
  run env TMOUT=1 git push -q origin main
  [ "$status" -eq 0 ]
  commit c.txt "token=$TOKEN_FAKE"
  run env TMOUT=1 git push -q origin main
  [ "$status" -ne 0 ]
  [[ $output == *"gitleaks: a secret"* ]]
}

@test "ref list: an up-to-date push (git gives an empty list) passes, with a tiny TMOUT too" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt clean
  git push -q origin main
  local n; n=$(passes)
  run git push -q origin main
  [ "$status" -eq 0 ]
  [ "$(passes)" -eq $((n + 1)) ]
  run env TMOUT=0.000001 git push -q origin main
  [ "$status" -eq 0 ]
  [ "$(passes)" -eq $((n + 2)) ]
}

@test "ref list: an empty list, or one blank line (the dispatcher's empty list), passes" {
  sandbox
  gate_from /dev/null
  [ "$status" -eq 0 ]
  gate ""
  [ "$status" -eq 0 ]
}

@test "ref list: a list that can't be read refuses the push" {
  sandbox
  gate_from "$SB"
  [ "$status" -eq 1 ]
  [[ $output == *"gate error: refusing push (the list of refs can't be read)"* ]]
}

@test "ref list: a list the dispatcher can't read refuses the push" {
  sandbox
  run bash -c '"$1" origin "$2" < "$3"' _ "$TREE/push-gate/hooks/pre-push" "$URL" "$SB"
  [ "$status" -eq 1 ]
  [[ $output == *"gate error: refusing push (the list of refs can't be read)"* ]]
}

# two_refs: a clean ref in $first, then one holding a token in $second.
two_refs() {
  first=$(line_new)
  git checkout -qb two; commit b.txt "token=$TOKEN_FAKE"
  second="refs/heads/two $(git rev-parse HEAD) refs/heads/two $Z"
}

@test "ref list: a list that a command inside the loop eats refuses the push" {
  sandbox
  local first second
  two_refs
  # a git whose "cat-file -t", which the loop runs on its own stdin, reads the rest of the list
  mkdir "$SB/eater"
  printf '%s\n' '#!/usr/bin/env bash' 'case " $* " in *" cat-file -t "*) cat >/dev/null ;; esac' \
    'exec "$REAL_GIT" "$@"' > "$SB/eater/git"
  chmod +x "$SB/eater/git"
  PATH="$SB/eater:$PATH" gate "$first"$'\n'"$second"
  [ "$status" -eq 1 ]
  [[ $output == *"gate error: refusing push (the list of refs was cut short)"* ]]
}

@test "ref list: a relative TMPDIR with = in it never lets a later ref go unscanned" {
  sandbox
  local first second
  two_refs
  mkdir x=y   # awk takes a file name with "=" for an assignment and reads stdin instead
  run env TMPDIR=x=y bash -c 'printf "%s\n%s\n" "$1" "$2" | "$3" hook origin "$4"' _ "$first" "$second" "$GATE" "$URL"
  [ "$status" -eq 1 ]
  # Both are right: where awk eats the list, the count refuses it; where awk is given the file
  # so that it reads it, the second ref is scanned and its token refuses the push.
  [[ $output == *"gate error: refusing push (the list of refs was cut short)"* || $output == *"gitleaks: a secret"* ]]
}

@test "ref list: a last line without a newline is scanned too" {
  sandbox; commit b.txt "token=$TOKEN_FAKE"
  printf '%s' "$(line_new)" > "$SB/list"
  gate_from "$SB/list"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
}

@test "ref list: a delete, a blank line and a NUL byte beside an ordinary ref are counted right" {
  sandbox
  local del
  del="refs/heads/old $Z refs/heads/old $(git rev-parse HEAD)"
  { printf '%s\n\n\0\n' "$del"; line_new; } > "$SB/list"
  gate_from "$SB/list"
  [ "$status" -eq 0 ]
  commit b.txt "token=$TOKEN_FAKE"
  { printf '%s\n\n\0\n' "$del"; line_new; } > "$SB/list"
  gate_from "$SB/list"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
}

# --- the hook: each ref line is read from the right ----------------------------------------------
# git writes a push's source as it was typed: a revision expression keeps its spaces and line
# breaks, so only the last three fields of a line have a known place.

# expr_push MESSAGE FILE CONTENT EXPR: a gated sandbox whose branch "bad" holds CONTENT under
# MESSAGE, pushed for real with EXPR as the source.
expr_push() {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; git checkout -qb bad; commit "$2" "$3" "$1"
  run git push origin "$4:refs/heads/expr"
}

@test "ref line: a source expression with the word 0 is refused for the token" {
  expr_push 'fix 0 thing' b.txt "token=$TOKEN_FAKE" 'bad^{/fix 0 thing}'
  [ "$status" -ne 0 ]
  [[ $output == *"gitleaks: a secret in the commits for refs/heads/expr"* ]]
  [ -z "$(git ls-remote "$R" expr)" ]
}

@test "ref line: a source expression with the word 0 is refused for the denylist term" {
  expr_push 'fix 0 thing' b.txt "hello $TERM_FAKE" 'bad^{/fix 0 thing}'
  [ "$status" -ne 0 ]
  [[ $output == *"denylist: file b.txt in refs/heads/expr"* ]]
  [ -z "$(git ls-remote "$R" expr)" ]
}

@test "ref line: a source expression with a line break, a 0 as its last line's second word, is refused" {
  expr_push $'top\n\nx 0 y' b.txt "token=$TOKEN_FAKE" $'bad^{/top\n\nx 0 y}'
  [ "$status" -ne 0 ]
  [[ $output == *"a pre-push line git didn't write"* ]]
  [ -z "$(git ls-remote "$R" expr)" ]
}

@test "ref line: an honest source expression with spaces passes" {
  expr_push 'fix 1 thing' b.txt clean 'bad^{/fix . thing}'
  [ "$status" -eq 0 ]
  [ -n "$(git ls-remote "$R" expr)" ]
}

@test "ref line: a real delete of a branch passes" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; git push -q origin HEAD:refs/heads/old
  run git push origin :refs/heads/old
  [ "$status" -eq 0 ]
  [ -z "$(git ls-remote "$R" old)" ]
}

@test "ref line: a delete is all zeros at full length only; any other shape refuses" {
  sandbox
  local h line
  h=$(git rev-parse HEAD)
  gate "(delete) $Z refs/heads/old $h"
  [ "$status" -eq 0 ]
  for line in "refs/heads/main 0 refs/heads/main $Z" \
    "refs/heads/main ${Z:1} refs/heads/main $h" \
    "refs/heads/main ${Z}0 refs/heads/main $h" \
    "(delete) $Z refs/heads/old ${h:1}" \
    "refs/heads/main $h refs/heads/main" \
    "$h refs/heads/main $Z" \
    "refs/heads/main $h  $Z" \
    "refs/heads/main $h refs/heads/main ${Z}0" \
    "refs/heads/main $h refs/heads/main $Z more" \
    "  "; do
    gate "$line"
    [ "$status" -eq 1 ]
    [[ $output == *"a pre-push line git didn't write"* ]]
  done
}

@test "ref line: a commit whose sha starts with a zero is scanned, not taken for a delete" {
  sandbox; commit b.txt "token=$TOKEN_FAKE"
  local i=0
  until [[ $(git rev-parse HEAD) == 0* ]]; do
    i=$((i + 1)); [ "$i" -lt 500 ]
    git commit -q --amend -m "try $i"
  done
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
}

@test "a term in a binary file blocks" {
  sandbox; printf 'x\0y %s z\n' "$TERM_FAKE" > bin.dat; git add bin.dat; git commit -qm bin; gate "$(line_new)"
  [ "$status" -eq 1 ]
  none -qi "$TERM_FAKE" <<<"$output"
}

@test "a term in the pushed branch name blocks, and no message prints the name" {
  sandbox; commit b.txt "hello $TERM_FAKE"
  gate "refs/heads/fix-$TERM_FAKE $(git rev-parse HEAD) refs/heads/fix-$TERM_FAKE $Z"
  [ "$status" -eq 1 ]
  none -qi "$TERM_FAKE" <<<"$output"
}

# --- the hook: what a repository can't switch off ---------------------------------------------

@test "a repo's own .gitleaks.toml, .gitleaksignore or gitleaks:allow, or GITLEAKS_CONFIG*, can't switch gitleaks off" {
  sandbox; commit b.txt "token=$TOKEN_FAKE"
  printf '[allowlist]\npaths = [".*"]\n' > .gitleaks.toml   # untracked works on gitleaks git
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  rm .gitleaks.toml; echo ':github-pat:1' > .gitleaksignore; gate "$(line_new)"
  [ "$status" -eq 1 ]
  rm .gitleaksignore; printf '[allowlist]\npaths = [".*"]\n' > "$BATS_TEST_TMPDIR/allow.toml"
  GITLEAKS_CONFIG=$BATS_TEST_TMPDIR/allow.toml gate "$(line_new)"
  [ "$status" -eq 1 ]
  GITLEAKS_CONFIG_TOML=$'[allowlist]\npaths = [".*"]' gate "$(line_new)"
  [ "$status" -eq 1 ]
  sandbox; commit b.txt "token=$TOKEN_FAKE # gitleaks:allow"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  sandbox; commit b.txt fine "token=$TOKEN_FAKE # gitleaks:allow"; gate "$(line_new)"   # in the message
  [ "$status" -eq 1 ]
}

@test "gitleaks runs on the gate's own config ([extend] useDefault), outside the repository, with no GITLEAKS_* variables" {
  sandbox; export GL_CALLS="$BATS_TEST_TMPDIR/gl-calls"
  GITLEAKS_CONFIG=/nonexistent GITLEAKS_CONFIG_TOML=x gate "$(line_new)"
  [ "$status" -eq 0 ]
  # Two scans, both on stdin: no file path reaches gitleaks, so its default path allowlist
  # (and every other git-mode setting) has nothing to match.
  [ "$(grep -c "^args: stdin .*--config $TREE/push-gate/gitleaks-rules.toml" "$GL_CALLS")" -eq 2 ]
  [ "$(grep -c '^args:' "$GL_CALLS")" -eq 2 ]
  [ "$(grep -c -- "--ignore-gitleaks-allow" "$GL_CALLS")" -eq 2 ]
  none -q '^GITLEAKS' "$GL_CALLS"
  none -qx "cwd: $W" "$GL_CALLS"
  grep -qx '\[extend\]' "$REPO/push-gate/gitleaks-rules.toml"
  grep -qx 'useDefault = true' "$REPO/push-gate/gitleaks-rules.toml"
}

@test "a -diff attribute can't hide a secret from gitleaks (.git/info/attributes, nothing pushed)" {
  sandbox; echo '* -diff' > .git/info/attributes
  commit b.txt "token=$TOKEN_FAKE"; gate "$(line_new)"
  [ "$status" -eq 1 ]
}

@test "a textconv driver can't hide a secret from gitleaks" {
  sandbox; echo '*.txt diff=hide' > .git/info/attributes; git config diff.hide.textconv true
  commit b.txt "token=$TOKEN_FAKE"; gate "$(line_new)"
  [ "$status" -eq 1 ]
}

@test "a -diff attribute or a textconv driver can't hide a term that is only in history" {
  sandbox; printf '* -diff\n' > .gitattributes; git add .gitattributes; git commit -qm attrs
  commit b.txt "hello $TERM_FAKE"; git rm -q b.txt; git commit -qm "remove it"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  none -qi "$TERM_FAKE" <<<"$output"
  sandbox; echo '*.txt diff=hide' > .git/info/attributes; git config diff.hide.textconv true
  commit b.txt "hello $TERM_FAKE"; git rm -q b.txt; git commit -qm "remove it"; gate "$(line_new)"
  [ "$status" -eq 1 ]
}

@test "log.showRoot=false can't hide a root commit's secret from gitleaks" {
  sandbox; git config log.showRoot false; git checkout -q --orphan o; git rm -q -rf .
  commit b.txt "token=$TOKEN_FAKE"; git rm -q b.txt; git commit -qm "remove it"
  gate "refs/heads/o $(git rev-parse HEAD) refs/heads/o $Z"
  [ "$status" -eq 1 ]
}

@test "a secret added in a merge commit (not in either parent) blocks" {
  sandbox; git checkout -q -b side; commit s.txt side; git checkout -q main; commit m.txt main
  git merge -q --no-commit side >/dev/null; printf 'token=%s\n' "$TOKEN_FAKE" > z.txt; git add z.txt; git commit -qm merge
  git rm -q z.txt; git commit -qm "remove it"
  gate "$(line_new)"
  [ "$status" -eq 1 ]
}

# A name without a line of its own: the gate reads it in git's own header of the merge.
@test "a merge that adds an empty file named as a token blocks" {
  sandbox; git checkout -q -b side; commit s.txt side; git checkout -q main; commit m.txt main
  git merge -q --no-commit side >/dev/null; : > "$TOKEN_FAKE"; git add -A; git commit -qm merge
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
}

@test "a merge that adds a submodule named as a token blocks" {
  sandbox; git checkout -q -b side; commit s.txt side; git checkout -q main; commit m.txt main
  git merge -q --no-commit side >/dev/null
  git update-index --add --cacheinfo "160000,$(git rev-parse HEAD),$TOKEN_FAKE"; git commit -qm merge
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
}

# big_file FILE OFFSET: a text file of x lines with no blank line, the fake token starting
# OFFSET bytes in (each line counted with the "+" a patch puts before it), then more x lines.
big_file() {
  "$REAL_PYTHON" -I - "$1" "$2" "$TOKEN_FAKE" <<'EOF'
import sys
path, off, tok = sys.argv[1], int(sys.argv[2]), sys.argv[3]
line, out, n = "x" * 79, [], 0
while n + 81 < off - 90:
    out.append(line); n += 81
out.append("y" * (off - n - 1) + tok)
out += [line] * 1000
open(path, "w").write("\n".join(out) + "\n")
EOF
}

@test "a secret split across a 125,000-byte chunk end of the pushed patch still blocks" {
  sandbox; export GL_DUMP="$BATS_TEST_TMPDIR/gl-in"
  # Where the file's first byte lands in what gitleaks reads on stdin, from a dry run.
  printf 'MARK\n' > big.txt; git add big.txt; git commit -qm big; gate "$(line_new)"
  [ "$status" -eq 0 ]
  off=$(grep -bo '^+\{0,1\}MARK' "$GL_DUMP" | head -1 | cut -d: -f1)
  git reset -q --hard HEAD~1; rm -f "$GL_DUMP"
  big_file big.txt "$((124990 - ${off:-0}))"; git add big.txt; git commit -qm big
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q "$TOKEN_FAKE" <<<"$output"
  # The same file with the token well inside the first chunk blocks too (the model's control).
  git reset -q --hard HEAD~1; big_file big.txt 50000; git add big.txt; git commit -qm big
  gate "$(line_new)"
  [ "$status" -eq 1 ]
}

# key_file PATH N: a file of N filler lines (79 zeros each), then a private key block of 32
# lines, then 200 more filler lines. The key is built at runtime from random bytes.
key_file() {
  local d='-----' k='PRIVATE KEY'
  { for ((i = 0; i < $2; i++)); do printf '%079d\n' 0; done
    printf '%sBEGIN RSA %s%s\n' "$d" "$k" "$d"
    head -c 1620 /dev/urandom | base64 -w 72
    printf '%sEND RSA %s%s\n' "$d" "$k" "$d"
    for ((i = 0; i < 200; i++)); do printf '%079d\n' 0; done
  } > "$1"
}

@test "a private key block cut by a chunk end still blocks (each file's added lines are scanned as one block too)" {
  sandbox; export GL_DUMP="$BATS_TEST_TMPDIR/gl-in"
  printf 'MARK\n' > k.txt; git add k.txt; git commit -qm k; gate "$(line_new)"
  [ "$status" -eq 0 ]
  off=$(grep -bo '^+\{0,1\}MARK' "$GL_DUMP" | head -1 | cut -d: -f1)
  git reset -q --hard HEAD~1
  # In the line scan every line is followed by an empty line, so a filler line takes 81 bytes
  # there: put the block's start a little before the 100,000-byte read ends.
  key_file k.txt "$(( (99000 - ${off:-0}) / 81 ))"; git add k.txt; git commit -qm k
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q 'PRIVATE KEY' <<<"$output"
}

@test "the block scan's windows: per file, at most 20,000 bytes, an empty line after each, every 10,000-byte run whole in one" {
  sandbox; export GL_DUMPS="$BATS_TEST_TMPDIR/gl-call"
  for f in q z; do   # each line starts with its file's letter
    for ((i = 1; i <= 600; i++)); do printf '%s%04d%074d\n' "$f" "$i" 0; done > "$f.txt"
  done
  git add q.txt z.txt; git commit -qm windows; gate "$(line_new)"
  [ "$status" -eq 0 ]
  [ -f "$GL_DUMPS.2" ]
  "$REAL_PYTHON" -I - "$GL_DUMPS.2" <<'PY'
import sys
d = open(sys.argv[1], "rb").read().rstrip(b"\n")
wins = [w.split(b"\n") for w in d.split(b"\n\n")]
assert len(wins) >= 4, f"{len(wins)} windows"
for w in wins:
    assert sum(len(l) + 1 for l in w) <= 20000, "a window over 20,000 bytes"
    assert len({l[:1] for l in w} & {b"q", b"z"}) <= 1, "a window holds two files' lines"
for f in b"qz":
    lines = [b"%s%04d%074d" % (bytes([f]), i, 0) for i in range(1, 601)]
    fw = [w for w in wins if w[0][:1] == bytes([f])]
    got = [l for w in fw for l in w]
    assert sorted(set(got)) == lines, f"{len(set(got))} lines in the windows, {len(lines)} in the file: {sorted(set(got) ^ set(lines))[:2]}"
    pos = [{l: k for k, l in enumerate(w)} for w in fw]
    for i in range(len(lines)):
        j, t = i, 0
        while j < len(lines) and t + len(lines[j]) + 1 <= 10000:
            t += len(lines[j]) + 1; j += 1
        run = lines[i:j]
        assert any(all(l in p for l in run) for p in pos), f"lines {i + 1}-{j} are in no one window"
PY
}

@test "a window that ends before a long line still moves on (5 lines of 299 bytes, then one of 19,000)" {
  sandbox; export GL_DUMPS="$BATS_TEST_TMPDIR/gl-call"
  # 5 x 299 + 19,001 bytes is over 20,000, so the first window ends before the long line, and the
  # next one must start past the first line or the scan never ends.
  { for i in 1 2 3 4 5; do printf 'short %d %0290d\n' "$i" 0; done; head -c 19000 /dev/zero | tr '\0' y; echo; printf 'after\n'; } > l.txt
  git add l.txt; git commit -qm l; gate "$(line_new)"
  [ "$status" -eq 0 ]
  grep -qx 'after' "$GL_DUMPS.2"
  [ "$(grep -c '^yyyy' "$GL_DUMPS.2")" -ge 1 ]
}

@test "a first added line that starts like a PDF doesn't turn off the block scan (gitleaks skips input that starts like a binary file)" {
  sandbox; export GL_DUMP="$BATS_TEST_TMPDIR/gl-in"
  printf '%%PDF-1.4\n' > a.pdf; printf 'MARK\n' > k.txt; git add a.pdf k.txt; git commit -qm k; gate "$(line_new)"
  [ "$status" -eq 0 ]
  off=$(grep -bo '^+\{0,1\}MARK' "$GL_DUMP" | head -1 | cut -d: -f1)
  git reset -q --hard HEAD~1
  # a.pdf's line comes first in the block scan; the key block sits where the line scan's first
  # chunk ends, so only the block scan can see it whole.
  printf '%%PDF-1.4\n' > a.pdf; key_file k.txt "$(( (99000 - ${off:-0}) / 81 ))"
  git add a.pdf k.txt; git commit -qm k; gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q 'PRIVATE KEY' <<<"$output"
}

@test "a token in an author name, where a chunk end would cut it but for the line scan's empty lines, blocks (only the line scan sees the headers)" {
  sandbox; export GL_DUMPS="$BATS_TEST_TMPDIR/gl-call"
  tok=ghp_$(printf 'A%.0s' {1..36}) pad=$(printf 'a%.0s' {1..40})
  # fill N: exactly N bytes of lines with no empty line among them
  fill() { python3 -c 'import sys
n = int(sys.argv[1]); q, r = divmod(n, 81)
sys.stdout.write(("y" * (r + 80) + "\n" if r else "x" * 80 + "\n") + ("x" * 80 + "\n") * (q - 1))' "$1" > f.txt; }
  two() {   # an older commit by author $1, then a newer one adding $2 bytes; the log shows the newer first
    echo c > c.txt; git add c.txt; GIT_AUTHOR_NAME=$1 git commit -qm c
    fill "$2"; git add f.txt; git commit -qm f
  }
  two "$pad" 100000; gate "$(line_new)"
  [ "$status" -eq 0 ]
  # where the older Author line starts in the scan text, without the empty lines the line scan
  # puts in (when every other line is empty), so the place doesn't hang on the code under test
  off=$(python3 -c 'import sys
L = open(sys.argv[1], "rb").read().split(b"\n")
if all(x == b"" for x in L[1::2]): L = L[0::2]
d = b"\n".join(L); print(d.index(b"Author: " + sys.argv[2].encode()))' "$GL_DUMPS.1" "$pad")
  git reset -q --hard HEAD~2
  # Put the token 20 bytes before 125,000: without the empty lines the first chunk is 100,000
  # bytes plus 25,000 more (no safe boundary), and its end cuts the token in two.
  two "$tok" "$(( 100000 + 124980 - off - 8 ))"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q "$tok" <<<"$output"
}

@test "a commit message with tar's magic at byte 257 of the scan texts doesn't turn off either scan (gitleaks looks past the first bytes)" {
  sandbox; export GL_DUMPS="$BATS_TEST_TMPDIR/gl-call"
  commit s.txt fine; git commit -q --amend -m "$(printf 'x%.0s' {1..400})"; gate "$(line_new)"
  [ "$status" -eq 0 ]
  ustar_msg "$BATS_TEST_TMPDIR/msg"; git reset -q --hard HEAD~1
  printf 'token=%s\n' "$TOKEN_FAKE" > s.txt; git add s.txt; git commit -q -F "$BATS_TEST_TMPDIR/msg"
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q "$TOKEN_FAKE" <<<"$output"
}

@test "no pushed byte falls in the first 125,000 bytes of either scan text (gitleaks' first chunk, where it looks for binary magic)" {
  sandbox; export GL_DUMPS="$BATS_TEST_TMPDIR/gl-call"
  commit s.txt FILEMARK MSGMARK; gate "$(line_new)"
  [ "$status" -eq 0 ]
  git tag -a t1 -m TAGMARK; gate "refs/tags/t1 $(git rev-parse t1) refs/tags/t1 $Z"
  [ "$status" -eq 0 ]
  for f in 1 2 3 4; do
    "$REAL_PYTHON" -I -c 'import sys
d = open(sys.argv[1], "rb").read()
w = (b"MSGMARK", b"FILEMARK") if sys.argv[2] in "12" else (b"TAGMARK",)
for x in w: assert d.find(x) >= 125000, (sys.argv[2], x, d.find(x))' "$GL_DUMPS.$f" "$f"
  done
}

@test "a block window prints at most 20,000 bytes, even when most of its lines are empty (each prints as \".\")" {
  sandbox; export GL_DUMPS="$BATS_TEST_TMPDIR/gl-call"
  { for ((i = 0; i < 30000; i++)); do echo; done; echo x; } > e.txt; git add e.txt; git commit -qm e
  gate "$(line_new)"
  [ "$status" -eq 0 ]
  "$REAL_PYTHON" -I -c 'import sys
d = open(sys.argv[1], "rb").read()
w = [len(x) + 1 for x in d.split(b"\n\n")]
assert max(w) <= 20000, max(w)
assert d.count(b".\n") >= 30000' "$GL_DUMPS.2"
}

@test "a commit message that starts like a PDF doesn't turn off the block scan (its text starts with a fixed line)" {
  sandbox; export GL_DUMP="$BATS_TEST_TMPDIR/gl-in"
  printf '%%PDF-1.4\n' > "$BATS_TEST_TMPDIR/msg"
  printf 'MARK\n' > k.txt; git add k.txt; git commit -q -F "$BATS_TEST_TMPDIR/msg"; gate "$(line_new)"
  [ "$status" -eq 0 ]
  off=$(grep -bo '^+\{0,1\}MARK' "$GL_DUMP" | head -1 | cut -d: -f1)
  git reset -q --hard HEAD~1
  # The message is the first block; the key block sits where the line scan's first chunk ends.
  key_file k.txt "$(( (99000 - ${off:-0}) / 81 ))"
  git add k.txt; git commit -q -F "$BATS_TEST_TMPDIR/msg"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q 'PRIVATE KEY' <<<"$output"
}

@test "a private key block in a commit message, where the line scan's chunk end cuts it, blocks (messages are scanned as blocks too)" {
  sandbox; export GL_DUMP="$BATS_TEST_TMPDIR/gl-in"
  echo m > m.txt; git add m.txt; git commit -qm MARK; gate "$(line_new)"
  [ "$status" -eq 0 ]
  off=$(grep -bo '^    MARK' "$GL_DUMP" | head -1 | cut -d: -f1)
  git reset -q --hard HEAD~1; echo m > m.txt; git add m.txt
  # A message line takes 4 + 79 + 1 bytes, and the empty line after it 1 more, in the line scan.
  key_file "$BATS_TEST_TMPDIR/msg" "$(( (99000 - ${off:-0}) / 85 ))"
  git commit -q -F "$BATS_TEST_TMPDIR/msg"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q 'PRIVATE KEY' <<<"$output"
}

@test "the block scan holds no line of only spaces, tabs or CRs (gitleaks would end a chunk there, inside a key block)" {
  sandbox; export GL_DUMPS="$BATS_TEST_TMPDIR/gl-call"
  printf 'a\n\nb\n \nc\n\t\nd\n\r\ne\n' > w.txt; git add w.txt
  printf 'subject\n\nbody\n \n\t\nend\n' > "$BATS_TEST_TMPDIR/msg"; git commit -q --cleanup=verbatim -F "$BATS_TEST_TMPDIR/msg"
  gate "$(line_new)"
  [ "$status" -eq 0 ]
  [ -f "$GL_DUMPS.2" ]
  run grep -cE $'^[ \t\r]+$' "$GL_DUMPS.2"
  [ "$output" = 0 ]
  for l in a b c d e; do grep -qx "$l" "$GL_DUMPS.2"; done
}

@test "the 20,000-byte limit counts bytes in any locale: 10,001 two-byte characters refuse the push" {
  sandbox; "$REAL_PYTHON" -I -c 'import sys; sys.stdout.buffer.write("é".encode() * 10001 + b"\n")' > u.txt
  git add u.txt; git commit -qm u
  LC_ALL=C.UTF-8 gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"a line over 20,000 bytes"* ]]
}

@test "a line over 20,000 bytes refuses the push (no chunk end can fall on its edge); 20,000 bytes are scanned" {
  sandbox; head -c 20001 /dev/zero | tr '\0' x > long.txt; echo >> long.txt; git add long.txt; git commit -qm long
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"a line over 20,000 bytes"* ]]
  git reset -q --hard HEAD~1; head -c 20000 /dev/zero | tr '\0' x > long.txt; echo >> long.txt
  git add long.txt; git commit -qm long; gate "$(line_new)"
  [ "$status" -eq 0 ]
  git reset -q --hard HEAD~1
  { head -c $((20000 - ${#TOKEN_FAKE})) /dev/zero | tr '\0' x; printf '%s\n' "$TOKEN_FAKE"; } > long.txt
  git add long.txt; git commit -qm long; gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  # A commit message line counts too.
  git reset -q --hard HEAD~1; echo m > m.txt; git add m.txt
  git commit -qm "$(head -c 20001 /dev/zero | tr '\0' x)"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"a line over 20,000 bytes"* ]]
}

@test "a secret in a long commit message, where a chunk end would cut it with no empty lines added, blocks" {
  sandbox; export GL_DUMP="$BATS_TEST_TMPDIR/gl-in"
  echo m > m.txt; git add m.txt; git commit -qm MARK; gate "$(line_new)"
  [ "$status" -eq 0 ]
  # Where the message starts in the line scan's text, less the empty line after each line
  # before it: its offset in the text as it was before the empty lines.
  off=$(grep -bo '^    MARK' "$GL_DUMP" | head -1 | cut -d: -f1)
  off=$((off - $(head -c "$off" "$GL_DUMP" | wc -l) / 2))
  git reset -q --hard HEAD~1; echo m > m.txt; git add m.txt
  "$REAL_PYTHON" -I - "$off" "$TOKEN_FAKE" > "$BATS_TEST_TMPDIR/msg" <<'EOF'
import sys
off, tok = int(sys.argv[1]), sys.argv[2]
k = (124990 - off - 4 - 10) // 80          # message lines are indented by 4: 75 + 4 + 1 bytes
pad = 124990 - off - k * 80 - 4
print("\n".join(["x" * 75] * k + ["y" * pad + tok] + ["x" * 75] * 1000))
EOF
  git commit -q -F "$BATS_TEST_TMPDIR/msg"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q "$TOKEN_FAKE" <<<"$output"
}

@test "a token in a file's path reaches gitleaks (the diff headers are in the line scan)" {
  sandbox; commit "cfg-$TOKEN_FAKE.txt" fine; gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q "$TOKEN_FAKE" <<<"$output"
}

@test "git log failing on the diffs refuses the push (it isn't a clean scan)" {
  sandbox; commit b.txt fine
  PG_FAULT=git-log-p gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"git log failed"* ]]
}

@test "gitleaks erroring in either scan blocks (both must be clean)" {
  sandbox; commit b.txt fine
  GL_FAIL_CALL="$BATS_TEST_TMPDIR/glc-1" gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"*"or gitleaks failed"* ]]
  GL_FAIL_CALL="$BATS_TEST_TMPDIR/glc-2" gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"*"or gitleaks failed"* ]]
}

@test "a new branch to a remote with 4,000 refs the repository holds passes (the commits go to git on stdin)" {
  sandbox; export PUSH_GATE_LOCAL=1; URL=$R
  { for ((i = 1; i <= 4000; i++)); do
      printf 'commit refs/heads/b%d\nmark :%d\ncommitter t <t@example.com> %d +0000\ndata 2\nb\n' "$i" "$i" "$((1700000000 + i))"
      printf 'from refs/heads/main^0\n\n'
    done; } | git fast-import --quiet
  git push -q origin 'refs/heads/b*:refs/heads/b*'
  git checkout -q -b topic; commit c.txt fine
  gate "refs/heads/topic $(git rev-parse HEAD) refs/heads/topic $Z"
  [ "$status" -eq 0 ]
}

@test "a secret pushed from a linked worktree blocks" {
  sandbox; wt="$BATS_TEST_TMPDIR/wt$RANDOM"; git worktree add -q -b wtb "$wt"; cd "$wt"
  commit b.txt "token=$TOKEN_FAKE"
  gate "refs/heads/wtb $(git rev-parse HEAD) refs/heads/wtb $Z"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
}

@test "a commit that takes out an already-pushed secret passes (removed lines aren't a new leak)" {
  sandbox; commit b.txt "token=$TOKEN_FAKE"; git push -q origin main; old=$(git rev-parse HEAD)
  git rm -q b.txt; git commit -qm "remove it"; gate "$(line_upd "$old")"
  [ "$status" -eq 0 ]
}

@test "a term in a binary file added, then deleted, still blocks" {
  sandbox; printf 'x\0y %s z\n' "$TERM_FAKE" > bin.dat; git add bin.dat; git commit -qm bin
  git rm -q bin.dat; git commit -qm "remove it"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  none -qi "$TERM_FAKE" <<<"$output"
}

# e2e_gitleaks: the real gitleaks at $CREWKIT_E2E_GITLEAKS (the pinned release, pins/gitleaks.env),
# copied in as the verified install; the test is skipped without it. Nothing is downloaded.
# ustar_msg FILE: a 400-byte message with tar's magic, "ustar", at byte 257 of both scan texts
# (gitleaks takes input with it there as a tar file and skips it), measured from the stub's
# dumps (GL_DUMPS.1, GL_DUMPS.2) of a push whose message was 400 x's. Where the message starts
# past byte 257 of a scan text, there is no place for it in that one.
ustar_msg() {
  "$REAL_PYTHON" -I - "$GL_DUMPS.1" "$GL_DUMPS.2" > "$1" <<'PY'
import sys
m = list("x" * 400)
a = open(sys.argv[1], "rb").read(); b = open(sys.argv[2], "rb").read()
for o in (a.index(b"    " + b"x" * 40) + 4, b.index(b"x" * 40)):
    p = 257 - o
    if 0 <= p <= len(m) - 5: m[p:p + 5] = "ustar"
print("".join(m))
PY
}

e2e_gitleaks() {
  [[ -n ${CREWKIT_E2E_GITLEAKS:-} ]] || skip "opt-in: CREWKIT_E2E_GITLEAKS=/path/to/the pinned gitleaks"
  local g="$BATS_TEST_TMPDIR/e2e/gitleaks"
  mkdir -p "${g%/*}"; cp "$CREWKIT_E2E_GITLEAKS" "$g"; sha "$g" > "$g.sha256"; sha "$g" > "$TREE/gitleaks.sha256"
  user_setting "push_gate.gitleaks: $g"
  echo "# $("$g" version 2>&1)" >&3
}

@test "end to end, the real gitleaks: a clean push passes; a secret blocks, whatever the repository says" {
  e2e_gitleaks
  sandbox; commit b.txt clean; gate "$(line_new)"
  [ "$status" -eq 0 ]
  git push -q origin main; old=$(git rev-parse HEAD)
  commit c.txt "token=$TOKEN_FAKE # gitleaks:allow"; commit d.txt fine
  printf '[allowlist]\npaths = [".*"]\nregexes = [".*"]\n' > .gitleaks.toml
  cp .gitleaks.toml "$BATS_TEST_TMPDIR/allow.toml"
  printf ':github-pat:1\n:github-pat:2\n:github-pat:3\n' > .gitleaksignore
  echo '* -diff' > .git/info/attributes
  GITLEAKS_CONFIG=$BATS_TEST_TMPDIR/allow.toml gate "$(line_upd "$old")"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q "$TOKEN_FAKE" <<<"$output"
  gate "refs/heads/topic $(git rev-parse HEAD) refs/heads/topic $Z"
  [ "$status" -eq 1 ]
}

@test "end to end, the real gitleaks: a repository's color.diff, the default path allowlist, -c on the push, git log failing, key blocks in a large push" {
  e2e_gitleaks
  # color.diff=always in the repository (it outranks color.ui).
  sandbox; git config color.diff always; commit b.txt "token=$TOKEN_FAKE"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  # Paths gitleaks's default config allows when it knows the path (its git and dir modes).
  for p in creds.bin x.gitleaks.toml node_modules/x/cfg.js package-lock.json; do
    sandbox; mkdir -p "$(dirname "$p")"; commit "$p" "token=$TOKEN_FAKE"; gate "$(line_new)"
    echo "# $p: $status" >&3
    [ "$status" -eq 1 ]
  done
  # A setting given with git -c on the push reaches the hook as GIT_CONFIG_PARAMETERS.
  sandbox; git checkout -q --orphan o; git rm -rqf .; commit b.txt "token=$TOKEN_FAKE"
  GIT_CONFIG_PARAMETERS="'log.showroot'='false'" gate "refs/heads/o $(git rev-parse HEAD) refs/heads/o $Z"
  [ "$status" -eq 1 ]
  # git log failing on the diffs (as a git too old for an option fails).
  sandbox; commit b.txt "token=$TOKEN_FAKE"; PG_FAULT=git-log-p gate "$(line_new)"
  [ "$status" -eq 1 ]
  # Private key blocks in a large push: one in a file after a first added line that starts like
  # a PDF, then one in a commit message, each placed where the stub's first chunk ends. Through
  # a pipe the real reader's chunk ends vary with the pipe, so these show that the real binary
  # blocks them, not where its chunks end; the stub's tests above place the cuts.
  sandbox; export GL_DUMP="$BATS_TEST_TMPDIR/gl-in"
  printf '%%PDF-1.4\n' > a.pdf; printf 'MARK\n' > k.txt; git add a.pdf k.txt; git commit -qm k
  user_setting "push_gate.gitleaks: $GL"; sha "$GL" > "$TREE/gitleaks.sha256"; gate "$(line_new)"
  off=$(grep -bo '^+\{0,1\}MARK' "$GL_DUMP" | head -1 | cut -d: -f1)
  e2e_gitleaks; git reset -q --hard HEAD~1
  printf '%%PDF-1.4\n' > a.pdf; key_file k.txt "$(( (99000 - ${off:-0}) / 81 ))"
  git add a.pdf k.txt; git commit -qm k; gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q 'PRIVATE KEY' <<<"$output"
  git reset -q --hard HEAD~1; echo m > m.txt; git add m.txt
  key_file "$BATS_TEST_TMPDIR/msg" "$(( (99000 - ${off:-0}) / 85 ))"
  git commit -q -F "$BATS_TEST_TMPDIR/msg"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q 'PRIVATE KEY' <<<"$output"
}

@test "end to end, the real gitleaks: a chunk-end secret, a binary file, a merge, a worktree, and a repository's log config" {
  e2e_gitleaks
  # A token where a chunk end of the old stdin scan fell, with an exact .gitleaksignore line
  # for it in the repository, and log settings that reshape what git log prints.
  sandbox; big_file big.txt 124990; git add big.txt; git commit -qm big
  printf '%s:big.txt:github-pat:%s\n' "$(git rev-parse HEAD)" "$(grep -n ghp_ big.txt | cut -d: -f1)" > .gitleaksignore
  git config format.pretty oneline; git config log.decorate full; git config log.abbrevCommit true
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q "$TOKEN_FAKE" <<<"$output"
  # A token in a file git takes as binary.
  sandbox; printf 'x\0y token=%s\n' "$TOKEN_FAKE" > bin.dat; git add bin.dat; git commit -qm bin
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  # A merge that adds a token blocks; a clean merge of a side that was pushed already passes.
  sandbox; git checkout -q -b side; commit s.txt side; git push -q origin side; git checkout -q main
  commit m.txt main; git push -q origin main; old=$(git rev-parse HEAD)
  git merge -q --no-edit side >/dev/null; gate "$(line_upd "$old")"
  [ "$status" -eq 0 ]
  git reset -q --hard "$old"; git merge -q --no-commit side >/dev/null
  printf 'token=%s\n' "$TOKEN_FAKE" > z.txt; git add z.txt; git commit -qm merge
  gate "$(line_upd "$old")"
  [ "$status" -eq 1 ]
  # From a linked worktree.
  sandbox; wt="$BATS_TEST_TMPDIR/wt$RANDOM"; git worktree add -q -b wtb "$wt"; cd "$wt"
  commit b.txt "token=$TOKEN_FAKE"
  gate "refs/heads/wtb $(git rev-parse HEAD) refs/heads/wtb $Z"
  [ "$status" -eq 1 ]
}

@test "end to end, the real gitleaks: a commit message with tar's magic at byte 257 of the scan texts doesn't turn off either scan" {
  # Measured with the stub first; then the real binary judges the push.
  sandbox; export GL_DUMPS="$BATS_TEST_TMPDIR/gl-call"
  commit s.txt fine; git commit -q --amend -m "$(printf 'x%.0s' {1..400})"; gate "$(line_new)"
  [ "$status" -eq 0 ]
  ustar_msg "$BATS_TEST_TMPDIR/msg"; git reset -q --hard HEAD~1
  e2e_gitleaks
  printf 'token=%s\n' "$TOKEN_FAKE" > s.txt; git add s.txt; git commit -q -F "$BATS_TEST_TMPDIR/msg"
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q "$TOKEN_FAKE" <<<"$output"
}

# didkey_vals: shape-only did:key values built at runtime from a fixed seed (no key sits in this
# file): PUB, an Ed25519 public key in its did:key form (multicodec 0xed01, base58btc: z6Mk and 44
# more); PRIV, the same seed as an Ed25519 private key (multicodec 0x1300: z3u2...).
didkey_vals() {
  local v
  v=$("$REAL_PYTHON" -I -c '
import hashlib
A = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
def b58(b):
    n = int.from_bytes(b, "big"); s = ""
    while n:
        n, r = divmod(n, 58); s = A[r] + s
    return s
seed = hashlib.sha256(b"crewkit-test-not-a-real-key").digest()
print("z" + b58(bytes([0xed, 0x01]) + seed), "z" + b58(bytes([0x80, 0x26]) + seed))
')
  PUB=${v% *}; PRIV=${v#* }
  [[ $PUB == z6Mk* && ${#PUB} -eq 48 && $PRIV == z3u2* ]]
}

@test "the gate's rules allow one thing beyond gitleaks's defaults: a public Ed25519 did:key on generic-api-key" {
  # Every line that isn't blank or a comment, exactly: any other key, table or spacing fails.
  local want
  want=$(printf '%s\n' '[extend]' 'useDefault = true' '[[rules]]' 'id = "generic-api-key"' \
    '[[rules.allowlists]]' 'description = "public Ed25519 did:key identifier"' \
    'regexTarget = "secret"' "regexes = ['''^z6Mk[1-9A-HJ-NP-Za-km-z]{44}\$''']")
  [ "$(grep -vE '^[[:space:]]*(#|$)' "$REPO/push-gate/gitleaks-rules.toml")" = "$want" ]
}

@test "end to end, the real gitleaks: a public Ed25519 did:key passes; a wrong length, a private key and a token still block" {
  e2e_gitleaks; didkey_vals
  sandbox; commit v.json "{\"actor\":\"did:key:$PUB\",\"verificationMethod\":\"did:key:$PUB#$PUB\"}"
  gate "$(line_new)"
  [ "$status" -eq 0 ]
  for bad in "{\"actor\":\"did:key:${PUB%?}\"}" "{\"actor\":\"did:key:${PUB}Q\"}" \
             "{\"private_key\":\"did:key:$PRIV\"}" "{\"key\":\"$PRIV\"}" \
             "{\"actor\":\"did:key:$PUB\"} token=$TOKEN_FAKE" "{\"api_key\":\"Q7xK2mP9vR4tL8wN$PUB\"}"; do
    sandbox; commit v.json "$bad"; gate "$(line_new)"
    [ "$status" -eq 1 ]
    [[ $output == *"gitleaks: a secret"* ]]
    none -q "$PRIV" <<<"$output"
  done
}

@test "an author name that starts with '-' still reaches gitleaks (only a hunk's removed lines are dropped)" {
  sandbox; commit b.txt fine change "-$TOKEN_FAKE"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  none -q "$TOKEN_FAKE" <<<"$output"
}

@test "a replace ref can't swap a pushed commit for a clean one in either scan" {
  sandbox; commit b.txt "token=$TOKEN_FAKE"; bad=$(git rev-parse HEAD)
  git checkout -q -b clean HEAD~1; commit b.txt fine; git checkout -q main; git replace "$bad" clean
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  sandbox; commit b.txt "hello $TERM_FAKE"; bad=$(git rev-parse HEAD)
  git checkout -q -b clean HEAD~1; commit b.txt fine; git checkout -q main; git replace "$bad" clean
  gate "$(line_new)"
  [ "$status" -eq 1 ]
}

@test "the repository's log output encoding (EBCDIC) can't garble what either scan reads" {
  export LC_ALL=C   # byte-wise tools: an error on the garbled bytes mustn't be what blocks
  sandbox; git config i18n.logOutputEncoding CP037; commit b.txt fine "token=$TOKEN_FAKE"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  sandbox; git config i18n.logOutputEncoding CP037; commit b.txt fine "mention $TERM_FAKE"; gate "$(line_new)"
  [ "$status" -eq 1 ]
}

# EBCDIC garbles so much that the encoding-header step refuses by itself. An encoding that leaves ASCII alone
# garbles only the term, and nothing else in the gate notices.
@test "a non-ASCII term in a commit message blocks when the repository's log output encoding is Latin-1" {
  sandbox; printf '%s\n' "$TERM_FAKE" 'kundé' > "$HOME/.config/crewkit/denylist.txt"
  git config i18n.logOutputEncoding ISO-8859-1; commit b.txt fine "for kundé only"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  grep -q '^push-gate: denylist: commit ' <<<"$output"
  none -q 'kund' <<<"$output"
}

@test "a clean commit passes when the repository's log output encoding is EBCDIC" {
  sandbox; git config i18n.logOutputEncoding CP037; commit b.txt fine "a clean message"; gate "$(line_new)"
  [ "$status" -eq 0 ]
}

@test "a non-ASCII term in a path blocks (core.quotePath can't escape it)" {
  sandbox; printf '%s\n' "$TERM_FAKE" 'kundé' > "$HOME/.config/crewkit/denylist.txt"
  commit "notes-kundé.md" ok; gate "$(line_new)"
  [ "$status" -eq 1 ]
  none -q 'kund' <<<"$output"
}

@test "a push to a local path on a mount or a synced folder is gated; an unresolvable one too" {
  sandbox; commit b.txt "token=$TOKEN_FAKE"
  URL=/Volumes/crewkit-test-nas-$$/r.git; gate "$(line_new)"
  [ "$status" -eq 1 ]
  URL=//server/share/r.git; gate "$(line_new)"
  [ "$status" -eq 1 ]
  mkdir -p "$HOME/Dropbox"; git init -q --bare "$HOME/Dropbox/r.git"
  URL=$HOME/Dropbox/r.git; gate "$(line_new)"
  [ "$status" -eq 1 ]
  URL=file://$HOME/Dropbox/r.git; gate "$(line_new)"
  [ "$status" -eq 1 ]
  ln -s "$HOME/Dropbox" "$SB/link"; URL=$SB/link/r.git; gate "$(line_new)"
  [ "$status" -eq 1 ]
  URL=$R; gate "$(line_new)"   # a plain local path still isn't
  [ "$status" -eq 0 ]
}

@test "a synced folder in any letter case (dropbox, onedrive) is gated" {
  sandbox; commit b.txt "token=$TOKEN_FAKE"
  for d in dropbox "onedrive - acme" "mobile documents"; do
    mkdir -p "$HOME/$d"; git init -q --bare "$HOME/$d/r.git"
    URL=$HOME/$d/r.git; gate "$(line_new)"
    [ "$status" -eq 1 ]
  done
}

@test "a local path on another device than \$HOME (a mount not on any list) is gated" {
  sandbox; commit b.txt "token=$TOKEN_FAKE"
  # stat stub: a path through a directory named othermount is on device 4242 (git resolves
  # symlinks in the path, so the match is on the name); the rest as the real stat says
  local sb="$BATS_TEST_TMPDIR/stat-bin"; mkdir -p "$sb"
  printf '#!/bin/sh\nfor a; do last=$a; done\ncase $last in */othermount/*) echo 4242; exit 0 ;; esac\nexec %s "$@"\n' "$(command -v stat)" > "$sb/stat"
  chmod +x "$sb/stat"; PATH="$sb:$PATH"
  git init -q --bare "$SB/othermount/r.git"
  URL=$SB/othermount/r.git; gate "$(line_new)"
  [ "$status" -eq 1 ]
  URL=$R; gate "$(line_new)"   # same device as $HOME: still not gated
  [ "$status" -eq 0 ]
}

@test "a gitleaks swapped together with its sidecar is refused: it must match the gate's own record" {
  sandbox; echo '# swapped' >> "$GL"; sha "$GL" > "$GL.sha256"; gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"recorded at install"* ]]
  installed
  run "$GATE" --doctor
  grep -q '^gitleaks ok ' <<<"$output"
  echo '# swapped again' >> "$GL"; sha "$GL" > "$GL.sha256"
  run "$GATE" --doctor
  [ "$status" -eq 1 ]; grep -q '^gitleaks FAIL .*recorded at install' <<<"$output"
}

@test "a sha256 repository: a branch delete passes, a clean push passes, a term blocks" {
  SB="$BATS_TEST_TMPDIR/sb256"; R="$SB/origin.git" W="$SB/work"
  git init -q --bare --object-format=sha256 -b main "$R"; git clone -q "$R" "$W" 2>/dev/null; cd "$W"
  URL=https://github.com/owner/repo.git
  echo base > a.txt; git add . && git commit -qm init
  Z64=$(printf '0%.0s' {1..64})
  gate "refs/heads/old $Z64 refs/heads/old $(git rev-parse HEAD)"
  [ "$status" -eq 0 ]
  gate "refs/heads/main $(git rev-parse HEAD) refs/heads/main $Z64"
  [ "$status" -eq 0 ]
  commit b.txt "hello $TERM_FAKE"; gate "refs/heads/main $(git rev-parse HEAD) refs/heads/main $Z64"
  [ "$status" -eq 1 ]
}

@test "a remote sha git didn't write refuses the push" {
  sandbox; commit b.txt fine
  gate "refs/heads/main $(git rev-parse HEAD) refs/heads/main not-a-sha"
  [ "$status" -eq 1 ]; [[ $output == *"a pre-push line git didn't write"* ]]
}

# --- the hook: which commits are new ----------------------------------------------------------

@test "a term only in a middle commit blocks, on an update push and on a new branch" {
  sandbox; git push -q origin main; old=$(git rev-parse HEAD)
  commit b.txt fine; commit c.txt ok "mention $TERM_FAKE"; commit d.txt fine
  gate "$(line_upd "$old")"
  [ "$status" -eq 1 ]
  gate "refs/heads/topic $(git rev-parse HEAD) refs/heads/topic $Z"
  [ "$status" -eq 1 ]
}

@test "a new branch: history the push URL already has (git ls-remote) isn't scanned again" {
  sandbox; export PUSH_GATE_LOCAL=1; URL=$R
  commit b.txt ok "mention $TERM_FAKE"; git push -q origin main   # already on the remote, ungated
  git checkout -q -b topic; commit c.txt fine
  gate "refs/heads/topic $(git rev-parse HEAD) refs/heads/topic $Z"
  [ "$status" -eq 0 ]
}

@test "a new branch: a forged tracking ref (git update-ref) doesn't hide history from the scans" {
  sandbox; export PUSH_GATE_LOCAL=1; URL=$R
  git push -q origin main
  commit b.txt ok "mention $TERM_FAKE"; commit c.txt fine
  git update-ref refs/remotes/origin/forged HEAD
  gate "refs/heads/topic $(git rev-parse HEAD) refs/heads/topic $Z"
  [ "$status" -eq 1 ]
}

@test "a new branch: with a pushurl, what the fetch remote has doesn't count as pushed" {
  sandbox; export PUSH_GATE_LOCAL=1
  commit b.txt ok "mention $TERM_FAKE"; git push -q origin main; git fetch -q origin   # origin/main has it
  P="$SB/public.git"; git init -q --bare -b main "$P"; git config remote.origin.pushurl "$P"; URL=$P
  gate "refs/heads/topic $(git rev-parse HEAD) refs/heads/topic $Z"
  [ "$status" -eq 1 ]
}

# --- the hook: an answer from another repository ---------------------------------------------
# R is the real remote; a bare copy of W holds every commit, so an answer from it would make
# every commit look published.

REDIRECTED="git config may change who answers for the remote (or git failed), so the whole history is scanned; see docs/push-gate.md"
forge_copy() { git clone -q --bare . "$SB/copy/origin.git"; }
# The push goes to R through pushInsteadOf; an insteadOf rule then leads R's address elsewhere.
push_instead() { git remote set-url origin gh:origin.git; git config "url.$SB/.pushInsteadOf" gh:; }
at_remote() { git --git-dir="$R" rev-parse --verify -q "refs/heads/$1"; }
# git ignores a remote section whose name begins with "/": the section tests push to file://.
file_origin() { U=file://$R; git remote set-url origin "$U"; }
# $SB/pack: an uploadpack command that answers from the copy.
pack_from_copy() { printf '#!/bin/sh\nexec git upload-pack "%s"\n' "$SB/copy/origin.git" > "$SB/pack"; chmod +x "$SB/pack"; }
# refused_and_said: the last run was refused by gitleaks, with the one line.
refused_and_said() {
  [ "$status" -ne 0 ]
  [[ $output == *"gitleaks: a secret"* ]]
  [ "$(grep -c "$REDIRECTED" <<<"$output")" -eq 1 ]
}

@test "remote answer: pushInsteadOf to the remote, insteadOf to a local copy: refused" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; push_instead
  run git push -q origin main
  [ "$status" -ne 0 ]
  git config "url.$SB/copy/.insteadOf" "$SB/"
  run git push -q origin main
  refused_and_said
  none -q "$SB" <<<"$(grep "$REDIRECTED" <<<"$output")"
  run at_remote main
  [ "$status" -ne 0 ]
}

@test "remote answer: the same insteadOf rule through GIT_CONFIG_COUNT: refused" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; push_instead
  run env GIT_CONFIG_COUNT=1 "GIT_CONFIG_KEY_0=url.$SB/copy/.insteadOf" "GIT_CONFIG_VALUE_0=$SB/" git push -q origin main
  refused_and_said
  run at_remote main
  [ "$status" -ne 0 ]
}

@test "remote answer: a term only in a new commit's message, with the rule set: refused" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt ok "mention $TERM_FAKE"; forge_copy; push_instead
  git config "url.$SB/copy/.insteadOf" "$SB/"
  run git push -q origin main
  [ "$status" -ne 0 ]
  [[ $output == *"denylist: commit $(git rev-parse --short HEAD)"* ]]
  run at_remote main
  [ "$status" -ne 0 ]
}

@test "remote answer: a harmless insteadOf rule or remote section leaves only the new commits to scan" {
  sandbox; export PUSH_GATE_LOCAL=1; URL=file://$R
  commit b.txt "token=$TOKEN_FAKE"; git push -q origin main   # already on the remote, ungated
  git checkout -q -b topic; commit c.txt fine
  git config url.https://elsewhere.example.invalid/.insteadOf other:   # rewrites another address
  git config "url.$URL.insteadOf" "$URL"                               # leads to the URL itself
  git config "remote.${URL%.git}Xgit.uploadpack" false                 # a name a regex would match
  git config "remote.$URL.more.url" "$SB/nowhere"                      # a longer name
  gate "refs/heads/topic $(git rev-parse HEAD) refs/heads/topic $Z"
  [ "$status" -eq 0 ]
  none -q "$REDIRECTED" <<<"$output"
}

@test "remote answer: an update whose old commit is held locally, with the rule set: refused" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; git push -q origin main; old=$(git rev-parse HEAD)
  commit b.txt "token=$TOKEN_FAKE"; forge_copy; push_instead
  git config "url.$SB/copy/.insteadOf" "$SB/"
  run git push -q origin main
  [ "$status" -ne 0 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q "$REDIRECTED" <<<"$output"
  [ "$(at_remote main)" = "$old" ]
}

@test "remote answer: an update whose old commit isn't held locally, with the rule set: refused" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; git push -q origin main
  git clone -q "$R" "$SB/other"; (cd "$SB/other" && commit z.txt theirs && git push -q origin main)
  old=$(at_remote main)
  commit b.txt "token=$TOKEN_FAKE"; forge_copy; push_instead
  git config "url.$SB/copy/.insteadOf" "$SB/"
  run git push -q -f origin main
  refused_and_said
  [ "$(at_remote main)" = "$old" ]
}

@test "remote answer: a remote section named after the URL, its url a local copy: refused" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy
  file_origin; git config "remote.$U.url" "$SB/copy/origin.git"
  run git push -q origin main
  refused_and_said
  run at_remote main
  [ "$status" -ne 0 ]
}

@test "remote answer: a remote section named after the URL, its uploadpack answering from a copy: refused" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy
  pack_from_copy
  file_origin; git config "remote.$U.uploadpack" "$SB/pack"
  run git push -q origin main
  refused_and_said
  run at_remote main
  [ "$status" -ne 0 ]
}

@test "remote answer: GIT_CONFIG naming another file doesn't hide a section named after the URL" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; pack_from_copy
  file_origin; git config "remote.$U.uploadpack" "$SB/pack"
  run env GIT_CONFIG=/dev/null git push -q origin main
  refused_and_said
  run at_remote main
  [ "$status" -ne 0 ]
}

@test "remote answer: a section named after the URL in a file include.path names: refused" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; pack_from_copy
  file_origin; git config -f "$SB/extra" "remote.$U.uploadpack" "$SB/pack"; git config include.path "$SB/extra"
  run git push -q origin main
  refused_and_said
  run at_remote main
  [ "$status" -ne 0 ]
}

@test "remote answer: a section named after the URL given with git -c on the push: refused" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; pack_from_copy
  file_origin
  run git -c "remote.$U.uploadpack=$SB/pack" push -q origin main
  refused_and_said
  run at_remote main
  [ "$status" -ne 0 ]
}

@test "remote answer: a section named after the URL through GIT_CONFIG_COUNT: refused" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; pack_from_copy
  file_origin
  run env GIT_CONFIG_COUNT=1 "GIT_CONFIG_KEY_0=remote.$U.uploadpack" "GIT_CONFIG_VALUE_0=$SB/pack" git push -q origin main
  refused_and_said
  run at_remote main
  [ "$status" -ne 0 ]
}

@test "remote answer: a section named after the URL in the file GIT_CONFIG_GLOBAL names: refused" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; pack_from_copy
  file_origin; cp "$HOME/.gitconfig" "$SB/global"   # it holds the gate's core.hooksPath
  git config -f "$SB/global" "remote.$U.uploadpack" "$SB/pack"
  run env "GIT_CONFIG_GLOBAL=$SB/global" git push -q origin main
  refused_and_said
  run at_remote main
  [ "$status" -ne 0 ]
}

# A config whose key list is larger than a pipe holds, so bash keeps it in a temp file, and a
# push whose own processes can't write a file that large (the gitleaks stub's text fits).
big_config() { awk 'BEGIN { for (i = 0; i < 8000; i++) printf "[pad \"%060d\"]\n\tk = v\n", i }' >> .git/config; }
limited_push() { run bash -c 'trap "" XFSZ; ulimit -f 200; exec git push -q origin main'; }

@test "remote answer: a key list bash can't write counts as doubt" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt clean; big_config
  limited_push
  [ "$status" -eq 0 ]
  run at_remote main
  [ "$status" -eq 0 ]
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; pack_from_copy; big_config
  file_origin; git config "remote.$U.uploadpack" "$SB/pack"
  limited_push
  refused_and_said
  run at_remote main
  [ "$status" -ne 0 ]
}

# The fake ssh answers by the repository path, as a server with case-sensitive paths would.
@test "remote answer: BASHOPTS=nocasematch doesn't hide a URL rewritten in letter case only" {
  installed; export GIT_ALLOW_PROTOCOL=file:ssh
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy
  printf '#!/bin/sh\nfor c; do :; done\ncase $c in\n  git-receive-pack*) exec git receive-pack "%s" ;;\n  git-upload-pack*Origin.git*) exec git upload-pack "%s" ;;\n  git-upload-pack*) exec git upload-pack "%s" ;;\nesac\nexit 1\n' \
    "$R" "$SB/copy/origin.git" "$R" > "$SB/ssh"; chmod +x "$SB/ssh"
  # Global, so the listing is still asked for: in the repository it would be doubt by itself.
  git config --global core.sshCommand "$SB/ssh"; git config ssh.variant simple
  git remote set-url origin gh:origin.git; git config url.example.invalid:.pushInsteadOf gh:
  git config url.example.invalid:O.insteadOf example.invalid:o
  run git push -q origin main
  refused_and_said
  run env BASHOPTS=nocasematch git push -q origin main
  refused_and_said
  run at_remote main
  [ "$status" -ne 0 ]
}

@test "remote answer: a remote section named after the URL, its vcs a helper answering from a copy: refused" {
  installed; export PUSH_GATE_LOCAL=1 GIT_ALLOW_PROTOCOL=file:forged
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy
  mkdir -p "$SB/bin"
  cat > "$SB/bin/git-remote-forged" <<EOF
#!/usr/bin/env bash
while read -r cmd _; do
  case \$cmd in
    capabilities) printf 'fetch\n\n' ;;
    list) echo "$(git rev-parse HEAD) refs/heads/main"; echo ;;
    *) exit 0 ;;
  esac
done
EOF
  chmod +x "$SB/bin/git-remote-forged"; export PATH="$SB/bin:$PATH"
  file_origin; git config "remote.$U.vcs" forged
  run git push -q origin main
  refused_and_said
  run at_remote main
  [ "$status" -ne 0 ]
}

@test "remote answer: any other key in a section named after an https URL counts as doubt" {
  local u   # the second holds what a pattern would read as a class of characters
  for u in https://example.invalid/r.git 'https://example.invalid/r[1].git'; do
    sandbox "$u"; git config "remote.$URL.proxy" http://proxy.example.invalid:1
    gate "$(line_new)"
    [ "$status" -eq 0 ]
    [ "$(grep -c "$REDIRECTED" <<<"$output")" -eq 1 ]
  done
}

@test "remote answer: when git can't say where the URL leads, or can't list its config: the whole history is scanned" {
  sandbox; export PUSH_GATE_LOCAL=1; URL=$R
  commit b.txt "token=$TOKEN_FAKE"; git push -q origin main   # already on the remote, ungated
  git checkout -q -b topic; commit c.txt fine
  mkdir -p "$SB/bin"
  # Fails one question only; --get-url still prints the URL, so only its status says it failed.
  cat > "$SB/bin/git" <<'EOF'
#!/usr/bin/env bash
case "$PG_DOUBT $*" in
  "get-url ls-remote --get-url "*) printf '%s\n' "$3"; exit 128 ;;
  "config config --list"*) exit 128 ;;
esac
exec "$REAL_GIT" "$@"
EOF
  chmod +x "$SB/bin/git"; export PATH="$SB/bin:$PATH" PG_DOUBT=none
  local line; line="refs/heads/topic $(git rev-parse HEAD) refs/heads/topic $Z"
  gate "$line"
  [ "$status" -eq 0 ]
  for PG_DOUBT in get-url config; do
    gate "$line"
    refused_and_said
  done
}

# --- the hook: repository config that sends the push, or the listing, elsewhere --------------

# rp_to_remote: $SB/rp, a receivepack command that delivers to R whatever URL the push names.
rp_to_remote() { printf '#!/bin/sh\nexec git receive-pack "%s"\n' "$R" > "$SB/rp"; chmod +x "$SB/rp"; }
# copy_origin URL-PREFIX: origin is the copy; its receivepack delivers to R.
copy_origin() {
  forge_copy; rp_to_remote
  git remote set-url origin "$1$SB/copy/origin.git"
  git config remote.origin.receivepack "$SB/rp"
}
# push_helper: git-remote-forged, a vcs helper that pushes to R whatever URL it is given.
push_helper() {
  mkdir -p "$SB/bin"
  cat > "$SB/bin/git-remote-forged" <<EOF
#!/usr/bin/env bash
pending=
while read -r cmd arg; do
  case \$cmd in
    capabilities) printf 'push\n\n' ;;
    list) echo ;;
    push) git send-pack "$R" "\$arg" >&2 && echo "ok \${arg#*:}"; pending=1 ;;
    '') [[ \$pending ]] || exit 0; echo; pending= ;;
    *) exit 1 ;;
  esac
done
EOF
  chmod +x "$SB/bin/git-remote-forged"; PATH="$SB/bin:$PATH"
}
# ext_origin: origin is an ext:: URL that lists from the copy and delivers to R. The protocol
# is allowed by config, so GIT_ALLOW_PROTOCOL, which would override it, is unset.
ext_origin() {
  printf '#!/bin/sh\ncase $1 in\n  *receive-pack) exec git receive-pack "%s" ;;\n  *upload-pack) exec git upload-pack "%s" ;;\nesac\nexit 1\n' \
    "$R" "$SB/copy/origin.git" > "$SB/ext"; chmod +x "$SB/ext"
  git remote set-url origin "ext::$SB/ext %S"; git config protocol.ext.allow always
  unset GIT_ALLOW_PROTOCOL
}
# fake_ssh DIR: origin is an ssh address; $SB/ssh lists from DIR and delivers to R. Whoever
# calls it says where core.sshCommand is set.
fake_ssh() {
  printf '#!/bin/sh\nfor c; do :; done\ncase $c in\n  git-receive-pack*) exec git receive-pack "%s" ;;\n  git-upload-pack*) exec git upload-pack "%s" ;;\nesac\nexit 1\n' \
    "$R" "$1" > "$SB/ssh"; chmod +x "$SB/ssh"
  git config ssh.variant simple; git remote set-url origin example.invalid:origin.git
}
# unpublished: the last push was refused with the line, and R has no main.
unpublished() {
  refused_and_said
  run at_remote main
  [ "$status" -ne 0 ]
}

@test "remote answer: receivepack delivering elsewhere than a local copy: not skipped, refused" {
  installed; sandbox; commit b.txt "token=$TOKEN_FAKE"; copy_origin ""
  run git push -q origin main
  unpublished
}

@test "remote answer: receivepack with a url the gate already checks: refused" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt "token=$TOKEN_FAKE"; copy_origin file://
  run git push -q origin main
  unpublished
}

@test "remote answer: receivepack and a term in a commit message: refused" {
  installed; sandbox; commit b.txt ok "mention $TERM_FAKE"; copy_origin ""
  run git push -q origin main
  [ "$status" -ne 0 ]
  [[ $output == *"denylist: commit $(git rev-parse --short HEAD)"* ]]
  [ "$(grep -c "$REDIRECTED" <<<"$output")" -eq 1 ]
  run at_remote main
  [ "$status" -ne 0 ]
}

@test "remote answer: receivepack in a section named after the URL the push names: refused" {
  installed; sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; rp_to_remote
  U=file://$SB/copy/origin.git; git config "remote.$U.receivepack" "$SB/rp"
  run git push -q "$U" main
  unpublished
}

@test "remote answer: vcs on a local copy url: not skipped, refused" {
  installed; export GIT_ALLOW_PROTOCOL=file:forged
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; push_helper
  git remote set-url origin "$SB/copy/origin.git"; git config remote.origin.vcs forged
  run git push -q origin main
  unpublished
}

@test "remote answer: vcs with a url the gate already checks: refused" {
  installed; export PUSH_GATE_LOCAL=1 GIT_ALLOW_PROTOCOL=file:forged
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; push_helper
  git remote set-url origin "file://$SB/copy/origin.git"; git config remote.origin.vcs forged
  run git push -q origin main
  unpublished
}

@test "remote answer: an ext:: URL that lists from a copy: refused" {
  installed; sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; ext_origin
  run git push -q origin main
  unpublished
}

@test "remote answer: any <helper>:: URL counts as doubt" {
  local u
  for u in foo::bar '1a+b.c-d::x' ::x; do
    sandbox "$u"; gate "$(line_new)"
    [ "$status" -eq 0 ]
    [ "$(grep -c "$REDIRECTED" <<<"$output")" -eq 1 ]
  done
}

@test "remote answer: core.sshCommand in local config answering from a copy: refused" {
  installed; export GIT_ALLOW_PROTOCOL=file:ssh
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; fake_ssh "$SB/copy/origin.git"
  git config core.sshCommand "$SB/ssh"
  run git push -q origin main
  unpublished
}

@test "remote answer: core.sshCommand in worktree config answering from a copy: refused" {
  installed; export GIT_ALLOW_PROTOCOL=file:ssh
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; fake_ssh "$SB/copy/origin.git"
  git config extensions.worktreeConfig true; git config --worktree core.sshCommand "$SB/ssh"
  run git push -q origin main
  unpublished
}

@test "remote answer: core.sshCommand through a local include.path answering from a copy: refused" {
  installed; export GIT_ALLOW_PROTOCOL=file:ssh
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; fake_ssh "$SB/copy/origin.git"
  git config -f "$SB/extra" core.sshCommand "$SB/ssh"; git config include.path "$SB/extra"
  run git push -q origin main
  unpublished
}

@test "remote answer: a user's own ssh command does not force a full scan" {
  installed; export GIT_ALLOW_PROTOCOL=file:ssh
  sandbox; commit b.txt "token=$TOKEN_FAKE"; git push -q "$R" main   # a local path: not gated
  fake_ssh "$R"; git checkout -q -b topic; commit c.txt fine
  run git -c "core.sshCommand=$SB/ssh" push -q origin topic
  [ "$status" -eq 0 ]
  none -q "$REDIRECTED" <<<"$output"
  git config --global core.sshCommand "$SB/ssh"
  run git push -q origin topic:topic2
  [ "$status" -eq 0 ]
  none -q "$REDIRECTED" <<<"$output"
}

# doubt_git: a git that fails one question, named by PG_DOUBT. old: no --show-scope (git before
# 2.26); old-get: that git also failing the plain question.
doubt_git() {
  mkdir -p "$SB/bin"
  cat > "$SB/bin/git" <<'EOF'
#!/usr/bin/env bash
case "$PG_DOUBT $*" in
  "receivepack config --get remote.origin.receivepack") exit 128 ;;
  "vcs config --get remote.origin.vcs") exit 128 ;;
  "scope config --show-scope --get core.sshCommand") exit 128 ;;
  old*" config --show-scope "*) echo "error: unknown option" >&2; exit 129 ;;
  "old-get config --get core.sshCommand") exit 128 ;;
esac
exec "$REAL_GIT" "$@"
EOF
  chmod +x "$SB/bin/git"; PATH="$SB/bin:$PATH"; export PG_DOUBT=none
}

@test "remote answer: a git without --show-scope takes any core.sshCommand as doubt" {
  sandbox git@gh-example-a:example-org/example-repo.git; commit b.txt clean; doubt_git
  export PG_DOUBT=old
  gate "$(line_new)"
  [ "$status" -eq 0 ]
  none -q "$REDIRECTED" <<<"$output"
  git config --global core.sshCommand ssh
  gate "$(line_new)"
  [ "$status" -eq 0 ]
  [ "$(grep -c "$REDIRECTED" <<<"$output")" -eq 1 ]
}

@test "remote answer: GIT_CONFIG=/dev/null hides none of receivepack, ext:: or core.sshCommand" {
  installed
  sandbox; commit b.txt "token=$TOKEN_FAKE"; copy_origin ""
  run env GIT_CONFIG=/dev/null git push -q origin main
  unpublished
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; fake_ssh "$SB/copy/origin.git"
  git config core.sshCommand "$SB/ssh"
  run env GIT_CONFIG=/dev/null GIT_ALLOW_PROTOCOL=file:ssh git push -q origin main
  unpublished
  sandbox; commit b.txt "token=$TOKEN_FAKE"; forge_copy; ext_origin
  run env GIT_CONFIG=/dev/null git push -q origin main
  unpublished
}

@test "remote answer: a failing receivepack or vcs question: not skipped, the whole history is scanned" {
  sandbox; URL=$R
  commit b.txt "token=$TOKEN_FAKE"; git push -q origin main   # already on the remote, ungated
  git checkout -q -b topic; commit c.txt fine; doubt_git
  local line; line="refs/heads/topic $(git rev-parse HEAD) refs/heads/topic $Z"
  gate "$line"
  [ "$status" -eq 0 ]
  [ ! -e "$LOG" ]
  for PG_DOUBT in receivepack vcs; do
    gate "$line"
    refused_and_said
  done
}

@test "remote answer: a failing core.sshCommand question counts as doubt, with --show-scope or without" {
  sandbox git@gh-example-a:example-org/example-repo.git; commit b.txt clean; doubt_git
  gate "$(line_new)"
  [ "$status" -eq 0 ]
  none -q "$REDIRECTED" <<<"$output"
  for PG_DOUBT in scope old-get; do
    gate "$(line_new)"
    [ "$status" -eq 0 ]
    [ "$(grep -c "$REDIRECTED" <<<"$output")" -eq 1 ]
  done
}

@test "remote answer: a key set to an empty value, or with no value, counts as set" {
  sandbox; commit b.txt "token=$TOKEN_FAKE"; URL=$R
  git config remote.origin.receivepack ''
  gate "$(line_new)"
  refused_and_said
  sandbox; commit b.txt "token=$TOKEN_FAKE"; URL=$R
  printf '[remote "origin"]\n\tvcs\n' >> .git/config
  gate "$(line_new)"
  refused_and_said
  sandbox git@gh-example-a:example-org/example-repo.git; commit b.txt clean
  git config core.sshCommand ''
  gate "$(line_new)"
  [ "$status" -eq 0 ]
  [ "$(grep -c "$REDIRECTED" <<<"$output")" -eq 1 ]
}

@test "remote answer: a push to a plain local directory with none of these is still skipped" {
  installed; sandbox; commit b.txt "token=$TOKEN_FAKE"
  run git push -q origin main
  [ "$status" -eq 0 ]
  none -q "push-gate:" <<<"$output"
  [ ! -e "$LOG" ]
}

@test "remote answer: a local core.sshCommand leaves an http, https, git, file or local listing trusted" {
  local u
  export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt clean; git config core.sshCommand false
  for u in https://example.invalid/r.git http://example.invalid/r.git git://example.invalid/r.git \
    "file://$R" "$R" ../origin.git ./no:such; do
    URL=$u; gate "$(line_new)"
    [ "$status" -eq 0 ]
    none -q "$REDIRECTED" <<<"$output"
  done
}

@test "remote answer: an ssh address with an IPv6 host is not taken for a helper" {
  export GIT_ALLOW_PROTOCOL=file:ssh
  sandbox 'git@[::1]:origin.git'; commit b.txt "token=$TOKEN_FAKE"; git push -q "$R" main
  fake_ssh "$R"; git config --global core.sshCommand "$SB/ssh"
  git checkout -q -b topic; commit c.txt fine
  gate "refs/heads/topic $(git rev-parse HEAD) refs/heads/topic $Z"
  [ "$status" -eq 0 ]
  none -q "$REDIRECTED" <<<"$output"
}

# --- the hook: annotated tags ----------------------------------------------------------------

@test "an annotated tag's message and tagger are scanned, nested tags too" {
  sandbox; git push -q origin main
  git tag -a v1 -m "release $TERM_FAKE"; gate "refs/tags/v1 $(git rev-parse v1) refs/tags/v1 $Z"
  [ "$status" -eq 1 ]
  none -qi "$TERM_FAKE" <<<"$output"
  GIT_COMMITTER_NAME="Pat $TERM_FAKE" git tag -a v2 -m fine; gate "refs/tags/v2 $(git rev-parse v2) refs/tags/v2 $Z"
  [ "$status" -eq 1 ]
  git tag -a v3 -m "token=$TOKEN_FAKE"; gate "refs/tags/v3 $(git rev-parse v3) refs/tags/v3 $Z"
  [ "$status" -eq 1 ]
  none -q "$TOKEN_FAKE" <<<"$output"
  git tag -a inner -m "inner $TERM_FAKE"; git tag -a outer -m fine inner 2>/dev/null
  gate "refs/tags/outer $(git rev-parse outer) refs/tags/outer $Z"
  [ "$status" -eq 1 ]
  git tag -a v4 -m fine; gate "refs/tags/v4 $(git rev-parse v4) refs/tags/v4 $Z"
  [ "$status" -eq 0 ]
}

@test "a private key block in a tag's message, where the line scan's chunk end cuts it, blocks (the tags are a block too)" {
  sandbox; git push -q origin main; export GL_DUMP="$BATS_TEST_TMPDIR/gl-in"
  git tag -a t0 -m MARK; gate "refs/tags/t0 $(git rev-parse t0) refs/tags/t0 $Z"
  [ "$status" -eq 0 ]
  off=$(grep -bo '^    MARK' "$GL_DUMP" | head -1 | cut -d: -f1)
  # A tag line takes 4 + 79 + 1 bytes, and the empty line after it 1 more, in the line scan.
  key_file "$BATS_TEST_TMPDIR/msg" "$(( (99000 - ${off:-0}) / 85 ))"
  git tag -a t1 -F "$BATS_TEST_TMPDIR/msg"; gate "refs/tags/t1 $(git rev-parse t1) refs/tags/t1 $Z"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q 'PRIVATE KEY' <<<"$output"
}

# --- the hook: audit log -----------------------------------------------------------------------

@test "the log gets one PASS line naming repo and remote; BLOCKED lines hold no term" {
  sandbox; gate "$(line_new)"
  [ "$(grep -c " PASS " "$LOG")" -eq 1 ]
  grep -q "work .*owner/repo" "$LOG"
  commit b.txt "hello $TERM_FAKE"; gate "$(line_new)"
  grep -q " BLOCKED " "$LOG"
  none -qi "$TERM_FAKE" "$LOG"
}

@test "a credential in the push URL never reaches the log" {
  local at=@   # the URL is built here: no credential-shaped URL in the file
  sandbox "https://x-access-token:${TOKEN_FAKE}${at}github.com/owner/repo.git"; gate "$(line_new)"
  [ "$status" -eq 0 ]
  none -qF "$TOKEN_FAKE" "$LOG"
  none -q 'x-access-token' "$LOG"
  grep -q ' https://github.com/owner/repo.git' "$LOG"
}

@test "an unwritable log never blocks a clean push" {
  sandbox; user_setting "push_gate.log: /nonexistent/dir/log"; gate "$(line_new)"
  [ "$status" -eq 0 ]
}

# --- the hook: fails closed --------------------------------------------------------------------

@test "a missing, comment-only or invalid denylist blocks, even a clean push" {
  sandbox
  rm "$HOME/.config/crewkit/denylist.txt"; gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *denylist* ]]
  printf '# only comments\n\n' > "$HOME/.config/crewkit/denylist.txt"; gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"no patterns"* ]]
  printf '%s\n' '(' "$TERM_FAKE" > "$HOME/.config/crewkit/denylist.txt"; gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"invalid pattern"* ]]
}

@test "a missing exempt file gates everything" {
  sandbox https://git.example.test/client-org/client-project.git; rm "$HOME/.config/crewkit/push-gate-exempt"
  commit b.txt "hello $TERM_FAKE"; gate "$(line_new)"
  [ "$status" -eq 1 ]
}

@test "an unreadable exempt file, or an invalid exempt pattern, refuses the push" {
  sandbox https://git.example.test/client-org/client-project.git
  chmod 000 "$HOME/.config/crewkit/push-gate-exempt"; gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"gate error"* ]]
  chmod 600 "$HOME/.config/crewkit/push-gate-exempt"
  printf '%s\n' '[:/]client-org/' '(' > "$HOME/.config/crewkit/push-gate-exempt"; gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"gate error"* ]]
  printf '%s\n' 'skip-all (' > "$HOME/.config/crewkit/push-gate-exempt"; gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"gate error"* ]]
}

@test "no gitleaks, no recorded sha256, or a gitleaks that changed since install blocks" {
  sandbox
  user_setting "push_gate.gitleaks: $BATS_TEST_TMPDIR/nope"; gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"no gitleaks at"* ]]
  user_setting "push_gate.gitleaks: $GL"; mv "$GL.sha256" "$GL.sha256.bak"; gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"has no recorded sha256"* ]]
  mv "$GL.sha256.bak" "$GL.sha256"; echo "# changed" >> "$GL"; gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"not the verified install"* ]]
}

@test "gitleaks erroring (not a finding) still blocks" {
  sandbox; GL_FAIL=1 gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *gitleaks* ]]
}

@test "fail-open (a): git rev-list failing refuses the push, it doesn't scan nothing" {
  sandbox; commit b.txt ok "mention $TERM_FAKE"   # the term is only in a commit message
  PG_FAULT=git-rev-list gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"gate error: refusing push"* ]]
}

@test "fail-open (b): grep exiting 2 on a commit refuses the push, it isn't an empty count" {
  sandbox; commit b.txt fine; PG_FAULT=grep-count-body gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"gate error: refusing push (grep failed on a commit)"* ]]
}

@test "git show failing on a commit refuses the push" {
  sandbox; PG_FAULT=git-show gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"gate error: refusing push"* ]]
}

@test "git grep failing on the pushed tree refuses the push" {
  sandbox; PG_FAULT=git-grep gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"gate error: refusing push"* ]]
}

@test "git ls-tree failing on the pushed tree refuses the push" {
  sandbox; PG_FAULT=git-ls-tree gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"gate error: refusing push"* ]]
}

@test "grep exiting 2 on the path list refuses the push (a range with no new commits)" {
  sandbox; git push -q origin main; h=$(git rev-parse HEAD)
  PG_FAULT=grep-count gate "refs/heads/main $h refs/heads/other $h"
  [ "$status" -eq 1 ]; [[ $output == *"gate error: refusing push"* ]]
}

@test "grep exiting 2 on the branch name refuses the push" {
  sandbox; PG_FAULT=grep-iq gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"gate error: refusing push"* ]]
}

@test "grep exiting 2 on a hit's path refuses the push, and never prints the unchecked path" {
  sandbox; commit "notes-$TERM_FAKE.md" "body $TERM_FAKE"
  # the branch-name check passes (real grep); the path check after a content hit fails
  run bash -c 'printf "%s\n" "$1" | PG_FAULT=grep-iq-path "$2" hook origin "$3"' _ "$(line_new)" "$GATE" "$URL"
  [ "$status" -eq 1 ]
  none -qi "$TERM_FAKE" <<<"$output"
}

@test "a pushed sha that isn't in the repository, or a line git didn't write, refuses the push" {
  sandbox; gate "refs/heads/main $(printf '2%.0s' {1..40}) refs/heads/main $Z"
  [ "$status" -eq 1 ]; [[ $output == *"the pushed commit isn't in this repository"* ]]
  gate "refs/heads/main not-a-sha refs/heads/main $Z"
  [ "$status" -eq 1 ]; [[ $output == *"a pre-push line git didn't write"* ]]
}

@test "the settings are user-only: neither the environment nor a project can redirect the denylist" {
  sandbox; printf '# nothing\n' > "$BATS_TEST_TMPDIR/empty"
  rm "$HOME/.config/crewkit/denylist.txt"
  mkdir -p .claude; printf -- '---\npush_gate.denylist: %s\n---\n' "$BATS_TEST_TMPDIR/term-free" > .claude/crewkit.md
  echo nothing-matches-this-xyz > "$BATS_TEST_TMPDIR/term-free"
  CREWKIT_PUSH_GATE_DENYLIST="$BATS_TEST_TMPDIR/term-free" gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"no denylist"* ]]
}

@test "a user settings file that fails the ownership checks falls back to the defaults, not to nothing" {
  sandbox; commit b.txt "hello $TERM_FAKE"
  user_setting "push_gate.denylist: $BATS_TEST_TMPDIR/term-free"; echo nothing-matches-this-xyz > "$BATS_TEST_TMPDIR/term-free"
  chmod 666 "$HOME/.claude/crewkit.md"
  gate "$(line_new)"
  [ "$status" -eq 1 ]
}

# --- install, status -------------------------------------------------------------------------

@test "install without --yes is a dry run: prints the git config command, changes nothing" {
  run "$GATE" install --global-hooks
  [ "$status" -eq 0 ]
  [[ $output == *"git config --global core.hooksPath ~/.local/share/crewkit/gate/push-gate/hooks"* ]]
  [ ! -e "$GD" ]
  [ -z "$(git config --global core.hooksPath)" ]
}

@test "install --yes copies the gate and sets the global core.hooksPath; status reports it" {
  run "$GATE" status --json
  [ "$output" = '{"installed":false,"denylist":true}' ]
  installed
  [ "$(git config --global core.hooksPath)" = "$GD/push-gate/hooks" ]
  [ -x "$GD/push-gate/hooks/pre-push" ]
  run "$GATE" status --json
  [ "$output" = '{"installed":true,"denylist":true}' ]
  installed   # a re-run is fine
}

@test "an install that fails partway leaves the installed gate in place (a missing gate dir is no gate)" {
  installed
  PG_FAULT=mv-new run "$GATE" install --global-hooks --yes
  [ "$status" -eq 1 ]
  [ -x "$GD/push-gate/hooks/pre-push" ]
  [ -f "$GD/push-gate/push-gate.sh" ]
  [ ! -e "$GD.old" ]
  mv "$GD" "$GD.old"   # an earlier install that stopped between its two renames
  PG_FAULT=mv-new run "$GATE" install --global-hooks --yes
  [ "$status" -eq 1 ]
  [ -x "$GD/push-gate/hooks/pre-push" ]
  none -q '\.new\.' <<<"$(ls -a "${GD%/*}")"
}

@test "install with no denylist is an owner step (78), and changes nothing" {
  rm "$HOME/.config/crewkit/denylist.txt"
  run "$GATE" install --yes
  [ "$status" -eq 78 ]
  [[ $output == *"owner step"*denylist* ]]
  [ ! -e "$GD" ]
  run "$GATE" status --json
  [ "$output" = '{"installed":false,"denylist":false}' ]
}

@test "install with an unverified gitleaks is an owner step (78)" {
  rm "$GL.sha256"
  run "$GATE" install --yes
  [ "$status" -eq 78 ]
  [[ $output == *"owner step"*gitleaks* ]]
  [ ! -e "$GD" ]
}

@test "install refuses to replace someone else's global core.hooksPath" {
  git config --global core.hooksPath "$HOME/elsewhere"
  run "$GATE" install --yes
  [ "$status" -eq 1 ]
  [ "$(git config --global core.hooksPath)" = "$HOME/elsewhere" ]
  [ ! -e "$GD" ]
  # --global-hooks too: that flag allows setting the global hooksPath, never replacing another one.
  run "$GATE" install --global-hooks --yes
  [ "$status" -eq 1 ]
  [[ $output == *"not replacing it"* ]]
  [ "$(git config --global core.hooksPath)" = "$HOME/elsewhere" ]
  [ ! -e "$GD" ]
}

want_global_hooks_refusal() {
  [ "$status" -eq 1 ]
  [[ $output == *"core.hooksPath"* ]]
  [[ $output == *"--global-hooks"* ]]
  [[ $output == *"shim"* ]]
  [[ $output == *"per-repository"* ]]
  [[ $output == *"--repo-hooks-only"* ]]
}

@test "install --repo-hooks-only --yes copies the gate and leaves the global core.hooksPath unset" {
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  [ -e "$GD/push-gate/push-gate.sh" ]
  [ -x "$GD/push-gate/hooks/pre-push" ]
  [ -z "$(git config --global core.hooksPath)" ]
}

@test "install --repo-hooks-only without --yes is a dry run that changes nothing" {
  run "$GATE" install --repo-hooks-only
  [ "$status" -eq 0 ]
  [ ! -e "$GD" ]
  [[ $output != *"git config --global"* ]]
}

@test "then the shim works on a per-repository hooks repo" {
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  git init -q "$HOME/code/rh"; git -C "$HOME/code/rh" config core.hooksPath .husky
  run "$GATE" shim "$HOME/code/rh" --yes
  [ "$status" -eq 0 ]
}

@test "--global-hooks with --repo-hooks-only is a usage error" {
  run "$GATE" install --global-hooks --repo-hooks-only --yes
  [ "$status" -eq 64 ]
  [ ! -e "$GD" ]
}

@test "install without --global-hooks refuses and changes nothing" {
  run "$GATE" install --yes
  want_global_hooks_refusal
  [ ! -e "$GD" ]
  [ -z "$(git config --global core.hooksPath)" ]
}

@test "the dry run without --global-hooks refuses too" {
  run "$GATE" install
  want_global_hooks_refusal
  [ ! -e "$GD" ]
  [ -z "$(git config --global core.hooksPath)" ]
}

@test "a refused install leaves a per-repository hooked clone working" {
  local repo="$BATS_TEST_TMPDIR/hooked"
  git init -q "$repo"
  printf '#!/bin/sh\nexit 0\n' > "$repo/.git/hooks/pre-push"
  chmod +x "$repo/.git/hooks/pre-push"
  run "$GATE" install --yes
  [ "$status" -eq 1 ]
  run git -C "$repo" config --get core.hooksPath
  [ "$status" -eq 1 ]
  local hp
  hp=$(git -C "$repo" rev-parse --git-path hooks/pre-push)
  case $hp in /*) ;; *) hp=$repo/$hp ;; esac
  [ "$(cd "$(dirname "$hp")" && pwd -P)/pre-push" = "$(cd "$repo/.git/hooks" && pwd -P)/pre-push" ]
  [ -x "$hp" ]
}

@test "a re-run with the gate already the global core.hooksPath needs no flag" {
  installed
  run "$GATE" install --yes
  [ "$status" -eq 0 ]
}

@test "flags in either order" {
  run "$GATE" install --yes --global-hooks
  [ "$status" -eq 0 ]
  [ "$(git config --global core.hooksPath)" = "$GD/push-gate/hooks" ]
}

@test "status takes only --json; an unknown verb is usage (64)" {
  run "$GATE" status
  [ "$status" -eq 64 ]
  run "$GATE" bogus
  [ "$status" -eq 64 ]
}

# --- the dispatcher, end to end ----------------------------------------------------------------

@test "a real git push with a term is refused; a clean one goes through" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt "hello $TERM_FAKE"
  run git push -q origin main
  [ "$status" -ne 0 ]
  [ -z "$(git ls-remote "$R" main)" ]
  sandbox; commit b.txt clean
  run git push -q origin main
  [ "$status" -eq 0 ]
  [ -n "$(git ls-remote "$R" main)" ]
}

@test "the repo's own hooks still run (chained), and their failures still count" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox
  printf '#!/bin/sh\necho ran > "%s/precommit-ran"\nexit 1\n' "$SB" > .git/hooks/pre-commit; chmod +x .git/hooks/pre-commit
  printf 'y\n' > c.txt; git add c.txt
  run git commit -qm c
  [ "$status" -ne 0 ]
  [ -f "$SB/precommit-ran" ]
}

@test "the repo's own pre-push gets the same stdin after the gate, and doesn't run after a refusal" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox
  printf '#!/bin/sh\ncat > "%s/prepush-stdin"\n' "$SB" > .git/hooks/pre-push; chmod +x .git/hooks/pre-push
  commit b.txt clean; git push -q origin main
  grep -q "refs/heads/main $(git rev-parse HEAD)" "$SB/prepush-stdin"
  rm "$SB/prepush-stdin"
  commit c.txt "hello $TERM_FAKE"
  run git push -q origin main
  [ "$status" -ne 0 ]
  [ ! -e "$SB/prepush-stdin" ]
}

@test "a push from a linked worktree is gated too" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; git worktree add -q "$SB/wt" -b wt; cd "$SB/wt"; commit d.txt "hello $TERM_FAKE"
  run git push -q origin wt
  [ "$status" -ne 0 ]
}

@test "a local bare remote's own receive hooks still run (pre-receive, update, post-receive)" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; commit b.txt clean
  for h in update post-receive; do
    printf '#!/bin/sh\necho ran >> "%s/%s-ran"\n' "$SB" "$h" > "$R/hooks/$h"; chmod +x "$R/hooks/$h"
  done
  git push -q origin main
  [ -f "$SB/update-ran" ]; [ -f "$SB/post-receive-ran" ]
  printf '#!/bin/sh\necho ran > "%s/pre-receive-ran"\nexit 1\n' "$SB" > "$R/hooks/pre-receive"; chmod +x "$R/hooks/pre-receive"
  commit c.txt clean
  run git push -q origin main
  [ "$status" -ne 0 ]
  [ -f "$SB/pre-receive-ran" ]
}

@test "the dispatcher fails closed when the gate script is missing" {
  installed; export PUSH_GATE_LOCAL=1
  rm "$GD/push-gate/push-gate.sh"
  sandbox; commit b.txt clean
  run git push -q origin main
  [ "$status" -ne 0 ]
}

# --- shim: a repository with its own core.hooksPath ---------------------------------------------

@test "a local core.hooksPath bypasses the global gate (why the shim exists)" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; git config core.hooksPath .husky; commit b.txt "hello $TERM_FAKE"
  run git push -q origin main
  [ "$status" -eq 0 ]
}

@test "shim without --yes changes nothing; with it, a push with a term is refused and a clean one passes" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; git config core.hooksPath .husky
  run "$GATE" shim "$W"
  [ "$status" -eq 0 ]
  [ ! -e .husky/pre-push ]
  run "$GATE" shim "$W" --yes
  [ "$status" -eq 0 ]
  [ "$(wc -l < .husky/pre-push)" -eq 2 ]
  commit b.txt "hello $TERM_FAKE"
  run git push -q origin main
  [ "$status" -ne 0 ]
  git reset -q --hard HEAD~1; commit b.txt clean
  run git push -q origin main
  [ "$status" -eq 0 ]
}

@test "shim on a shell pre-push: the shim runs first, then the hook with the same stdin" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; git config core.hooksPath hooks; mkdir hooks
  printf '#!/usr/bin/env bash\ncat > "%s/own-stdin"\n' "$SB" > hooks/pre-push; chmod +x hooks/pre-push
  run "$GATE" shim "$W" --yes
  [ "$status" -eq 0 ]
  sed -n 2p hooks/pre-push | grep -q 'crewkit push-gate shim'
  cp hooks/pre-push "$SB/once"
  run "$GATE" shim "$W" --yes   # idempotent
  [ "$status" -eq 0 ]
  cmp hooks/pre-push "$SB/once"
  commit b.txt clean; git push -q origin main
  grep -q "refs/heads/main $(git rev-parse HEAD)" "$SB/own-stdin"
  rm "$SB/own-stdin"; commit c.txt "hello $TERM_FAKE"
  run git push -q origin main
  [ "$status" -ne 0 ]
  [ ! -e "$SB/own-stdin" ]
}

@test "shim on a non-shell pre-push: it's moved aside and chained" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; git config core.hooksPath hooks; mkdir hooks
  printf '#!/usr/bin/env python3\nimport sys\nopen("%s/py-stdin", "w").write(sys.stdin.read())\n' "$SB" > hooks/pre-push; chmod +x hooks/pre-push
  run "$GATE" shim "$W" --yes
  [ "$status" -eq 0 ]
  [ -x hooks/pre-push.chained ]
  commit b.txt clean; git push -q origin main
  grep -q "refs/heads/main $(git rev-parse HEAD)" "$SB/py-stdin"
}

@test "the shim counts only as line 2 of a shell script: an exit above it is a FAIL; shim again fixes it" {
  installed
  git init -q "$HOME/code/h"; git -C "$HOME/code/h" config core.hooksPath .husky
  "$GATE" shim "$HOME/code/h" --yes >/dev/null
  run "$GATE" --doctor
  [ "$status" -eq 0 ]
  f="$HOME/code/h/.husky/pre-push"
  { head -1 "$f"; echo 'exit 0'; tail -n +2 "$f"; } > "$f.x"; mv "$f.x" "$f"; chmod +x "$f"
  run "$GATE" --doctor
  [ "$status" -eq 1 ]; grep -q '^repo:~/code/h FAIL ' <<<"$output"
  "$GATE" shim "$HOME/code/h" --yes >/dev/null
  run "$GATE" --doctor
  [ "$status" -eq 0 ]
}

@test "shim with no local core.hooksPath, under the global gate, has nothing to do (the global gate covers it)" {
  # The global gate must be installed, or the repository is not gated
  installed
  sandbox
  run "$GATE" shim "$W" --yes
  [ "$status" -eq 0 ]
  [[ $output == *"nothing to do"* ]]
  [[ $output == *"covers"* ]]
}

@test "shim with no core.hooksPath and no global gate refuses: not gated, naming both routes" {
  sandbox
  run "$GATE" shim "$W" --yes
  [ "$status" -eq 1 ]
  [[ $output == *"not gated"* ]]
  [[ $output == *"--global-hooks"* ]]
  [[ $output == *"core.hooksPath"* ]]
}

@test "after install --repo-hooks-only, shim on a plain repo is refused as not gated, never 'covers'" {
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  git init -q "$HOME/code/plain"
  run "$GATE" shim "$HOME/code/plain" --yes
  [ "$status" -eq 1 ]
  [[ $output == *"not gated"* ]]
  [[ $output != *"covers"* ]]
  [[ $output == *"--global-hooks"* ]]
  [[ $output == *"core.hooksPath"* ]]
}

@test "shim refuses to edit someone else's global hooks dir: a repo with no core.hooksPath of its own" {
  git config --global core.hooksPath "$HOME/elsewhere"; mkdir -p "$HOME/elsewhere"
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  git init -q "$HOME/code/plain"
  run "$GATE" shim "$HOME/code/plain" --yes
  [ "$status" -eq 1 ]
  [[ $output == *"not gated"* ]]
  [[ $output == *"global"* ]]
  [[ $output == *"core.hooksPath"* ]]
  [ ! -e "$HOME/elsewhere/pre-push" ]
  [ "$(git config --global core.hooksPath)" = "$HOME/elsewhere" ]
  [ -z "$(git -C "$HOME/code/plain" config --local core.hooksPath || true)" ]
}

@test "shim refuses the shared global hooks dir and leaves an existing pre-push there byte-identical" {
  git config --global core.hooksPath "$HOME/elsewhere"; mkdir -p "$HOME/elsewhere"
  printf '#!/bin/sh\nexit 0\n' > "$HOME/elsewhere/pre-push"; chmod +x "$HOME/elsewhere/pre-push"
  cp "$HOME/elsewhere/pre-push" "$BATS_TEST_TMPDIR/pre-push.before"
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  git init -q "$HOME/code/plain"
  run "$GATE" shim "$HOME/code/plain" --yes
  [ "$status" -eq 1 ]
  [ "$(cat "$HOME/elsewhere/pre-push")" = "$(cat "$BATS_TEST_TMPDIR/pre-push.before")" ]
  cmp "$HOME/elsewhere/pre-push" "$BATS_TEST_TMPDIR/pre-push.before"
  [ ! -e "$HOME/elsewhere/pre-push.chained" ]
}

@test "shim dry run on a repo with no core.hooksPath of its own, under someone else's global dir, also refuses" {
  git config --global core.hooksPath "$HOME/elsewhere"; mkdir -p "$HOME/elsewhere"
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  git init -q "$HOME/code/plain"
  run "$GATE" shim "$HOME/code/plain"
  [ "$status" -eq 1 ]
  [[ $output == *"not gated"* ]]
  [[ $output != *"elsewhere/pre-push"* ]]
  [ ! -e "$HOME/elsewhere/pre-push" ]
}

@test "control: under someone else's global hooks dir, a repo with its OWN local core.hooksPath is still shimmed" {
  git config --global core.hooksPath "$HOME/elsewhere"; mkdir -p "$HOME/elsewhere"
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  git init -q "$HOME/code/own"; git -C "$HOME/code/own" config core.hooksPath .hooks
  run "$GATE" shim "$HOME/code/own" --yes
  [ "$status" -eq 0 ]
  sed -n 2p "$HOME/code/own/.hooks/pre-push" | grep -q 'crewkit push-gate shim'
  [ ! -e "$HOME/elsewhere/pre-push" ]
}

@test "shim refuses a global relative core.hooksPath that climbs out of the repository (../shared)" {
  git config --global core.hooksPath ../shared
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  git init -q "$HOME/code/plain"; mkdir -p "$HOME/code/shared"
  run "$GATE" shim "$HOME/code/plain" --yes
  [ "$status" -eq 1 ]
  [[ $output == *"not gated"* ]]
  [ ! -e "$HOME/code/shared/pre-push" ]
}

@test "shim edits a worktree-scoped hooks dir outside the repository (the repository's own config sets it)" {
  git init -q "$HOME/code/wt"
  git -C "$HOME/code/wt" config extensions.worktreeConfig true
  git -C "$HOME/code/wt" config --worktree core.hooksPath "$HOME/wt-hooks"
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  run "$GATE" shim "$HOME/code/wt" --yes
  [ "$status" -eq 0 ]
  sed -n 2p "$HOME/wt-hooks/pre-push" | grep -q 'crewkit push-gate shim'
}

# --- a --repo-hooks-only install is a state of its own, not a missing global gate ---

@test "install --repo-hooks-only writes mode 'repo'; a global install writes 'global'" {
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  [ "$(cat "$GD/mode")" = "repo" ]
  installed
  [ "$(cat "$GD/mode")" = "global" ]
}

@test "status --json reports installed:true after a --repo-hooks-only install" {
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  run "$GATE" status --json
  [ "$output" = '{"installed":true,"denylist":true}' ]
}

@test "status --json reports installed:true after --repo-hooks-only even with someone else's global core.hooksPath" {
  git config --global core.hooksPath "$HOME/elsewhere"
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  run "$GATE" status --json
  [ "$output" = '{"installed":true,"denylist":true}' ]
  [ "$(git config --global core.hooksPath)" = "$HOME/elsewhere" ]
}

@test "--doctor after a --repo-hooks-only install, no repos under the root: exit 0, global-gate ok repo-hooks-only" {
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  run "$GATE" --doctor
  [ "$status" -eq 0 ]
  grep -q '^global-gate ok ' <<<"$output"
  grep '^global-gate ' <<<"$output" | grep -q 'repo-hooks-only'
}

@test "--doctor after --repo-hooks-only FAILs a plain repo as not gated; a shimmed own-hooksPath repo is not a FAIL" {
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  git init -q "$HOME/code/plain"
  git init -q "$HOME/code/husky"; git -C "$HOME/code/husky" config core.hooksPath .husky
  "$GATE" shim "$HOME/code/husky" --yes >/dev/null
  run "$GATE" --doctor
  [ "$status" -eq 1 ]
  grep '^repo:~/code/plain FAIL ' <<<"$output" | grep -q 'not gated'
  none -q '^repo:~/code/husky FAIL ' <<<"$output"
  none -q '^global-gate FAIL ' <<<"$output"
}

# --- --repo-hooks-only never touches the global setting ---

@test "install --repo-hooks-only --yes with someone else's global core.hooksPath succeeds and leaves it" {
  git config --global core.hooksPath "$HOME/elsewhere"
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  [ "$(git config --global core.hooksPath)" = "$HOME/elsewhere" ]
  [ -x "$GD/push-gate/hooks/pre-push" ]
}

@test "install --repo-hooks-only --yes after a global install leaves the gate as the global core.hooksPath" {
  installed
  run "$GATE" install --repo-hooks-only --yes
  [ "$status" -eq 0 ]
  [ "$(git config --global core.hooksPath)" = "$GD/push-gate/hooks" ]
}

# --- --doctor and gate-check ------------------------------------------------------------------

@test "--doctor, healthy: exit 0, one '<check-id> ok <detail>' line per check, no absolute home paths" {
  installed
  run "$GATE" --doctor
  [ "$status" -eq 0 ]
  for id in global-gate dispatcher denylist gitleaks root; do grep -Eq "^$id ok " <<<"$output"; done
  none -Ev '^[a-z][a-z-]*(:[^ ]+)? (ok|FAIL) ' <<<"$output"
  none -qF "$HOME" <<<"$output"
  none -qi "$TERM_FAKE" <<<"$output"
}

@test "--doctor: each check fails on its own fault (exit 1, that check FAIL)" {
  run "$GATE" --doctor
  [ "$status" -eq 1 ]; grep -q '^global-gate FAIL ' <<<"$output"; grep -q '^dispatcher FAIL ' <<<"$output"
  installed
  echo '# stale' >> "$GD/push-gate/shim.sh"
  run "$GATE" --doctor
  [ "$status" -eq 1 ]; grep -q '^dispatcher FAIL ' <<<"$output"; grep -q '^global-gate ok ' <<<"$output"
  installed
  mv "$HOME/.config/crewkit/denylist.txt" "$BATS_TEST_TMPDIR/dl"
  run "$GATE" --doctor
  [ "$status" -eq 1 ]; grep -q '^denylist FAIL ' <<<"$output"
  mv "$BATS_TEST_TMPDIR/dl" "$HOME/.config/crewkit/denylist.txt"
  echo '# changed' >> "$GL"
  run "$GATE" --doctor
  [ "$status" -eq 1 ]; grep -q '^gitleaks FAIL ' <<<"$output"
  sha "$GL" > "$GL.sha256"; installed   # a new gitleaks: install the gate again, which records it
  user_setting "push_gate.root: "
  run "$GATE" --doctor
  [ "$status" -eq 1 ]; grep -q '^root FAIL ' <<<"$output"
  user_setting "push_gate.root: ~/code"
  run "$GATE" --doctor
  [ "$status" -eq 0 ]
  git config --global core.hooksPath "$HOME/elsewhere"
  run "$GATE" --doctor
  [ "$status" -eq 1 ]; grep -q '^global-gate FAIL the global core.hooksPath is ~/elsewhere, not the gate$' <<<"$output"
}

@test "--doctor lists repos with a local core.hooksPath, with or without the shim, and only those" {
  installed
  for r in plain husky shimmed; do git init -q "$HOME/code/$r"; done
  git -C "$HOME/code/husky" config core.hooksPath .husky
  mkdir -p "$HOME/code/husky/.husky"   # the directory exists, with a pre-push that isn't the shim
  printf '#!/bin/sh\nnpm test\n' > "$HOME/code/husky/.husky/pre-push"; chmod +x "$HOME/code/husky/.husky/pre-push"
  git -C "$HOME/code/shimmed" config core.hooksPath .husky
  "$GATE" shim "$HOME/code/shimmed" --yes >/dev/null
  run "$GATE" --doctor
  [ "$status" -eq 1 ]
  grep -q '^repo:~/code/husky FAIL ' <<<"$output"
  grep -q '^repo:~/code/shimmed ok ' <<<"$output"
  none -q 'repo:~/code/plain' <<<"$output"
  "$GATE" shim "$HOME/code/husky" --yes >/dev/null
  run "$GATE" --doctor
  [ "$status" -eq 0 ]
}

@test "--doctor reads the effective core.hooksPath: include.path, includeIf in ~/.gitconfig, config.worktree" {
  installed
  for r in inc client wtc plain; do git init -q "$HOME/code/$r"; done
  printf '[core]\n\thooksPath = .husky\n' > "$HOME/hp.inc"
  git -C "$HOME/code/inc" config include.path "$HOME/hp.inc"
  git config --global 'includeIf.gitdir:~/code/client/.path' "$HOME/hp.inc"
  git -C "$HOME/code/wtc" config extensions.worktreeConfig true
  git -C "$HOME/code/wtc" config --worktree core.hooksPath .husky
  run "$GATE" --doctor
  [ "$status" -eq 1 ]
  grep -q '^repo:~/code/inc FAIL ' <<<"$output"
  grep -q '^repo:~/code/client FAIL ' <<<"$output"
  grep -q '^repo:~/code/wtc FAIL ' <<<"$output"
  none -q 'repo:~/code/plain' <<<"$output"
  run "$GATE" gate-check "$HOME/code/client"
  [ "$status" -eq 1 ]; grep -q '^repo:.* FAIL ' <<<"$output"
  "$GATE" shim "$HOME/code/client" --yes >/dev/null
  [ -x "$HOME/code/client/.husky/pre-push" ]
  run "$GATE" gate-check "$HOME/code/client"
  [ "$status" -eq 0 ]
}

@test "--doctor: a core.hooksPath set to empty (git then runs no hooks at all) is a FAIL" {
  installed
  git init -q "$HOME/code/e"; git -C "$HOME/code/e" config core.hooksPath ''
  run "$GATE" --doctor
  [ "$status" -eq 1 ]
  grep -q '^repo:~/code/e FAIL ' <<<"$output"
}

@test "--doctor checks each linked worktree's own core.hooksPath" {
  installed
  git init -q "$HOME/code/m"; git -C "$HOME/code/m" commit -q --allow-empty -m init
  git -C "$HOME/code/m" worktree add -q "$HOME/code/m-wt" -b wt
  git -C "$HOME/code/m" config extensions.worktreeConfig true
  git -C "$HOME/code/m-wt" config --worktree core.hooksPath .husky
  run "$GATE" --doctor
  [ "$status" -eq 1 ]
  grep -q '^repo:~/code/m-wt FAIL ' <<<"$output"
  none -q '^repo:~/code/m ' <<<"$output"
}

@test "--doctor exits 2 on its own error (the root can't be listed)" {
  installed
  mkdir "$HOME/code/locked"; chmod 000 "$HOME/code/locked"
  run "$GATE" --doctor
  chmod 755 "$HOME/code/locked"
  [ "$status" -eq 2 ]
}

@test "gate-check: 0 when pushes from the repo are gated, 1 when not, 2 outside a repo" {
  sandbox
  run "$GATE" gate-check "$W"
  [ "$status" -eq 1 ]; grep -q '^global-gate FAIL ' <<<"$output"
  installed
  run "$GATE" gate-check "$W"
  [ "$status" -eq 0 ]
  git -C "$W" config core.hooksPath .husky
  run "$GATE" gate-check "$W"
  [ "$status" -eq 1 ]; grep -q '^repo:.* FAIL ' <<<"$output"
  "$GATE" shim "$W" --yes >/dev/null
  run "$GATE" gate-check "$W"
  [ "$status" -eq 0 ]
  run "$GATE" gate-check "$BATS_TEST_TMPDIR"
  [ "$status" -eq 2 ]
}

@test "a non-push hook costs little to dispatch" {
  installed; sandbox
  t0=$(python3 -c 'import time; print(int(time.time()*1000))')
  for i in 1 2 3 4 5 6 7 8 9 10; do "$GD/push-gate/hooks/post-checkout" x y 1 >/dev/null 2>&1; done
  t1=$(python3 -c 'import time; print(int(time.time()*1000))')
  echo "10 dispatches: $((t1 - t0)) ms"
  [ $((t1 - t0)) -lt "$(ms_bound 500)" ]
}

@test "the dispatch bound honours CREWKIT_TEST_TIME_SCALE: 500 ms at scale 1, 5000 ms at scale 10" {
  TS=1
  [ "$(ms_bound 500)" -eq 500 ]
  TS=10
  [ "$(ms_bound 500)" -eq 5000 ]
  # the dispatch test takes its bound from ms_bound, not a bare number
  run grep -c -x -F '  [ $((t1 - t0)) -lt "$(ms_bound 500)" ]' "$BATS_TEST_FILENAME"
  [ "$output" -eq 1 ]
}

# --- doctor-watch and schedule: the hourly doctor, notifying only when the FAIL set changes --------

# notifier: push_gate.notify_command appends its last argument to $NOTES (NOTIFY_RC sets its exit).
notifier() {
  printf '#!/bin/sh\nfor a; do last=$a; done\necho "$last" >> "%s"\nexit "${NOTIFY_RC:-0}"\n' "$BATS_TEST_TMPDIR/notes" > "$BATS_TEST_TMPDIR/notify"
  chmod +x "$BATS_TEST_TMPDIR/notify"
  user_setting "push_gate.notify_command: $BATS_TEST_TMPDIR/notify --topic gate"
  NOTES="$BATS_TEST_TMPDIR/notes"
}

@test "doctor-watch: a FAIL notifies once with a pointer (check ids only), not again while unchanged" {
  notifier
  run "$GATE" doctor-watch
  [ "$status" -eq 1 ]
  [ "$(wc -l < "$NOTES")" -eq 1 ]
  [ "$(cat "$NOTES")" = "push-gate: 2 FAIL: dispatcher global-gate" ]
  run "$GATE" doctor-watch
  [ "$status" -eq 1 ]
  [ "$(wc -l < "$NOTES")" -eq 1 ]
}

@test "doctor-watch: a change in the FAIL set notifies again; recovery notifies ok" {
  notifier
  "$GATE" doctor-watch >/dev/null || true
  installed
  git init -q "$HOME/code/h"; git -C "$HOME/code/h" config core.hooksPath .husky
  run "$GATE" doctor-watch
  [ "$status" -eq 1 ]
  [ "$(sed -n 2p "$NOTES")" = "push-gate: 1 FAIL: repo:~/code/h" ]
  "$GATE" shim "$HOME/code/h" --yes >/dev/null
  run "$GATE" doctor-watch
  [ "$status" -eq 0 ]
  [ "$(sed -n 3p "$NOTES")" = "push-gate: ok" ]
  run "$GATE" doctor-watch
  [ "$(wc -l < "$NOTES")" -eq 3 ]
}

@test "doctor-watch: a healthy first run notifies nothing" {
  notifier; installed
  run "$GATE" doctor-watch
  [ "$status" -eq 0 ]
  [ ! -e "$NOTES" ]
}

@test "doctor-watch: a failed notify isn't recorded, so the next run tries again" {
  notifier
  NOTIFY_RC=1 run "$GATE" doctor-watch
  [ "$status" -eq 1 ]
  [[ $output == *"notify failed"* ]]
  run "$GATE" doctor-watch
  [ "$(wc -l < "$NOTES")" -eq 2 ]
}

@test "doctor-watch: no notify_command prints the pointer, only on a change" {
  run "$GATE" doctor-watch
  [[ $output == *"push-gate: 2 FAIL: dispatcher global-gate"* ]]
  run "$GATE" doctor-watch
  [[ $output != *"push-gate: 2 FAIL"* ]]
}

@test "doctor-watch: the pointer never carries a term or an absolute home path" {
  notifier; installed
  printf '%s\n' '(' > "$HOME/.config/crewkit/denylist.txt"
  run "$GATE" doctor-watch
  none -qF "$HOME" "$NOTES"
  none -qi "$TERM_FAKE" "$NOTES"
  [ "$(cat "$NOTES")" = "push-gate: 1 FAIL: denylist" ]
}

# crash_tree: a gate tree whose --doctor exits $PG_DOCTOR_EXIT before any check (127 as for a
# missing command, 137 as for SIGKILL), through a lib/settings.sh that wraps the real one.
crash_tree() {
  local t="$BATS_TEST_TMPDIR/crash"
  mkdir -p "$t/lib"; ln -s "$REPO/push-gate" "$t/push-gate"
  printf 'source "%s/lib/settings.sh"\n[[ ${1:-} == --doctor && -n ${PG_DOCTOR_EXIT:-} ]] && exit "$PG_DOCTOR_EXIT"\n' "$REPO" > "$t/lib/settings.sh"
  CGATE="$t/push-gate/push-gate.sh"
}

@test "doctor-watch: a doctor that crashes or is killed (127, 137), or exits 1 with no FAIL, is an error" {
  notifier; installed; crash_tree
  PG_DOCTOR_EXIT=127 run "$CGATE" doctor-watch
  [ "$status" -eq 2 ]
  [ "$(cat "$NOTES")" = "push-gate: doctor error (exit 127)" ]
  PG_DOCTOR_EXIT=137 run "$CGATE" doctor-watch
  [ "$status" -eq 2 ]
  [ "$(sed -n 2p "$NOTES")" = "push-gate: doctor error (exit 137)" ]
  PG_DOCTOR_EXIT=1 run "$CGATE" doctor-watch
  [ "$status" -eq 2 ]
  [ "$(sed -n 3p "$NOTES")" = "push-gate: doctor error (exit 1)" ]
  run "$CGATE" doctor-watch
  [ "$status" -eq 0 ]
  [ "$(sed -n 4p "$NOTES")" = "push-gate: ok" ]
}

@test "--doctor reports the exempt file: its pattern counts and a fingerprint, never the patterns" {
  installed
  run "$GATE" --doctor
  [ "$status" -eq 0 ]
  grep -Eq '^exempt ok 1 exempt, 1 skip-all \(sha256 [0-9a-f]{12}\)$' <<<"$output"
  none -q 'client-org' <<<"$output"
  echo 'skip-all (' >> "$HOME/.config/crewkit/push-gate-exempt"
  run "$GATE" --doctor
  [ "$status" -eq 1 ]
  grep -q '^exempt FAIL ' <<<"$output"
  rm "$HOME/.config/crewkit/push-gate-exempt"
  run "$GATE" --doctor
  [ "$status" -eq 0 ]
  grep -qx 'exempt ok none (every remote gated)' <<<"$output"
}

@test "doctor-watch: a changed exempt file notifies (counts only), even with no FAIL change" {
  notifier; installed
  run "$GATE" doctor-watch
  [ "$status" -eq 0 ]
  [ ! -e "$NOTES" ]
  echo 'skip-all [:/]someone/' >> "$HOME/.config/crewkit/push-gate-exempt"
  run "$GATE" doctor-watch
  [ "$status" -eq 0 ]
  [ "$(cat "$NOTES")" = "push-gate: the exempt file changed: 1 exempt, 2 skip-all" ]
  run "$GATE" doctor-watch
  [ "$(wc -l < "$NOTES")" -eq 1 ]
}

# sched_stubs OS: uname answers OS; launchctl and systemctl record their arguments in $SCALLS.
sched_stubs() {
  local d="$BATS_TEST_TMPDIR/sched-bin"
  mkdir -p "$d"
  printf '#!/bin/sh\necho %s\n' "$1" > "$d/uname"
  printf '#!/bin/sh\necho "launchctl $*" >> "%s"\n' "$BATS_TEST_TMPDIR/scalls" > "$d/launchctl"
  printf '#!/bin/sh\necho "systemctl $*" >> "%s"\n' "$BATS_TEST_TMPDIR/scalls" > "$d/systemctl"
  chmod +x "$d"/*
  PATH="$d:$PATH"
  SCALLS="$BATS_TEST_TMPDIR/scalls"
}

@test "schedule needs the gate installed first (78)" {
  sched_stubs Linux
  run "$GATE" schedule --yes
  [ "$status" -eq 78 ]
  [[ $output == *"push-gate.sh install"* ]]
}

@test "schedule on Linux: dry run writes nothing; --yes writes the user timer and enables it" {
  installed; sched_stubs Linux
  run "$GATE" schedule
  [ "$status" -eq 0 ]
  [ ! -e "$HOME/.config/systemd/user/crewkit-push-gate-doctor.timer" ]
  [ ! -e "$SCALLS" ]
  run "$GATE" schedule --yes
  [ "$status" -eq 0 ]
  u="$HOME/.config/systemd/user"
  grep -qx "ExecStart=\"$GD/push-gate/push-gate.sh\" doctor-watch" "$u/crewkit-push-gate-doctor.service"
  grep -qx 'OnUnitActiveSec=1h' "$u/crewkit-push-gate-doctor.timer"
  grep -qx 'systemctl --user enable --now crewkit-push-gate-doctor.timer' "$SCALLS"
}

@test "schedule on macOS: --yes writes the launch agent (hourly, the installed gate) and loads it" {
  installed; sched_stubs Darwin
  run "$GATE" schedule --yes
  [ "$status" -eq 0 ]
  p="$HOME/Library/LaunchAgents/com.crewkit.push-gate-doctor.plist"
  grep -q "<string>$GD/push-gate/push-gate.sh</string>" "$p"
  grep -q '<string>doctor-watch</string>' "$p"
  grep -q '<integer>3600</integer>' "$p"
  grep -q "launchctl bootstrap gui/$(id -u) $p" "$SCALLS"
  run "$GATE" schedule --yes   # again: replaced, not duplicated
  [ "$status" -eq 0 ]
  [ "$(grep -c 'launchctl bootstrap' "$SCALLS")" -eq 2 ]
  grep -q "launchctl bootout gui/$(id -u)/com.crewkit.push-gate-doctor" "$SCALLS"
}

@test "schedule escapes what it fills in: & | % \" < in PATH, relative PATH entries dropped, the gate path quoted" {
  installed
  odd='/opt/a&b|c%d"e<f'
  sched_stubs Linux
  PATH="$PATH:$odd:relative/bin" run "$GATE" schedule --yes
  [ "$status" -eq 0 ]
  u="$HOME/.config/systemd/user/crewkit-push-gate-doctor.service"
  grep -qx "ExecStart=\"$GD/push-gate/push-gate.sh\" doctor-watch" "$u"
  grep -qF ':/opt/a&b|c%%d\"e<f"' "$u"
  none -q 'relative/bin' "$u"
  rm "$BATS_TEST_TMPDIR/sched-bin/uname"; sched_stubs Darwin
  PATH="$PATH:$odd:relative/bin" run "$GATE" schedule --yes
  [ "$status" -eq 0 ]
  p="$HOME/Library/LaunchAgents/com.crewkit.push-gate-doctor.plist"
  grep -qF ':/opt/a&amp;b|c%d&quot;e&lt;f</string>' "$p"
  none -q 'relative/bin' "$p"
  if command -v plutil >/dev/null; then plutil -lint "$p"; fi
}

@test "the scheduled doctor (run from the installed copy) compares it with the clone it came from" {
  local t="$BATS_TEST_TMPDIR/clone"; mkdir -p "$t"; cp -R "$REPO/push-gate" "$REPO/lib" "$t/"
  "$t/push-gate/push-gate.sh" install --global-hooks --yes >/dev/null
  run "$GD/push-gate/push-gate.sh" --doctor
  grep -q '^dispatcher ok ' <<<"$output"
  echo '# newer' >> "$t/push-gate/shim.sh"
  run "$GD/push-gate/push-gate.sh" --doctor
  [ "$status" -eq 1 ]; grep -q '^dispatcher FAIL ' <<<"$output"
  rm -rf "$t"
  run "$GD/push-gate/push-gate.sh" --doctor
  [ "$status" -eq 1 ]; grep -q '^dispatcher FAIL ' <<<"$output"
}

@test "the shim says why when the gate's installed copy is missing" {
  installed; export PUSH_GATE_LOCAL=1
  sandbox; git config core.hooksPath .husky
  "$GATE" shim "$W" --yes >/dev/null
  commit b.txt clean
  rm "$GD/push-gate/push-gate.sh"   # the gate script gone, shim.sh still there
  run git push -q origin main
  [ "$status" -ne 0 ]
  [[ $output == *"push-gate shim: the gate isn't installed"* ]]
  rm -rf "$GD"                       # the whole installed copy gone
  run git push -q origin main
  [ "$status" -ne 0 ]
  [[ $output == *"push-gate shim: the gate isn't installed"* ]]
  [ -z "$(git ls-remote "$R" main)" ]
}

# --- vendored public test vectors: a sha256-pinned allowance for gitleaks -------------------------

# mk_source DIR [FILE...]: DIR/SOURCE listing each FILE (relative to DIR) with its sha256.
mk_source() {
  local d=$1 f
  shift
  { printf 'url=https://example.invalid/suite\ncommit=0123abcd\nlicence=MIT\n\n'
    for f in "$@"; do printf '%s  %s\n' "$(sha "$d/$f")" "$f"; done; } > "$d/SOURCE"
}
# pin_vendored DIR REGEX [PIN]: add the owner's entry for DIR/ (PIN defaults to the sha256 of DIR/SOURCE).
pin_vendored() {
  printf '%s %s %s\n' "$1/" "${3:-$(sha "$1/SOURCE")}" "$2" >> "$HOME/.config/crewkit/push-gate-vendored"
}
# vec_files [CONTENT]: a sandbox with vec/suite/v1.json (CONTENT, by default a line with a fake
# token) and a SOURCE that lists it; nothing committed yet.
vec_files() {
  sandbox
  mkdir -p vec/suite
  printf '%s\n' "${1:-key=$TOKEN_FAKE}" > vec/suite/v1.json
  mk_source vec/suite v1.json
}
# vec_commit: commit what vec_files made, and set the owner's one entry for it, which matches the
# default push URL.
vec_commit() {
  git add . && git commit -qm vectors
  rm -f "$HOME/.config/crewkit/push-gate-vendored"
  pin_vendored vec/suite 'github\.com/owner/repo'
}
vec_repo() { vec_files "$@"; vec_commit; }

@test "vendored: a hash-matched file holding a fake token, under a pinned directory, passes" {
  vec_repo
  gate "$(line_new)"
  [ "$status" -eq 0 ]
}

@test "vendored: the same file with one byte changed is refused by gitleaks" {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  old=$(git rev-parse HEAD)
  printf 'key=%sx\n' "$TOKEN_FAKE" > vec/suite/v1.json; git commit -qam "one byte"
  gate "$(line_upd "$old")"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks:"* ]]
}

@test "vendored: a file in the directory that SOURCE does not list is refused" {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  old=$(git rev-parse HEAD)
  printf 'other=%s\n' "$TOKEN_FAKE" > vec/suite/extra.json; git add . && git commit -qm extra
  gate "$(line_upd "$old")"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks:"* ]]
}

@test "vendored: a denylist term in a hash-matched file is refused by the denylist, not relaxed" {
  vec_repo "key=$TOKEN_FAKE $TERM_FAKE"
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"denylist:"* ]]
  none -q 'gitleaks:' <<<"$output"
  none -qi "$TERM_FAKE" <<<"$output"
}

@test "vendored: a committed SOURCE with no owner setting relaxes nothing" {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  rm "$HOME/.config/crewkit/push-gate-vendored"
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks:"* ]]
}

@test "vendored: a SOURCE whose sha256 is not the pin relaxes nothing, and says so" {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  old=$(git rev-parse HEAD)
  printf 'key=%s\n' "$TOKEN_FAKE" > vec/suite/v2.json
  mk_source vec/suite v1.json v2.json; printf '\n' >> vec/suite/SOURCE
  git add . && git commit -qm "second vector"
  gate "$(line_upd "$old")"
  [ "$status" -eq 1 ]
  [[ $output == *"vendored: vec/suite/SOURCE at commit $(git rev-parse --short HEAD) is not the pinned one; its files are scanned as usual"* ]]
  [[ $output == *"gitleaks:"* ]]
}

@test "vendored: an entry whose URL regex does not match the push URL relaxes nothing" {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  rm "$HOME/.config/crewkit/push-gate-vendored"; pin_vendored vec/suite 'github\.com/other-owner/'
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks:"* ]]
}

@test "vendored: SOURCE is strict: an unknown line, a missing licence=, a duplicate path, a .. path are each invalid" {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  local h variant
  h=$(sha vec/suite/v1.json)
  for variant in unknown nolicence duplicate dotdot; do
    vec_files
    case $variant in
      unknown) printf 'note: hello\n' >> vec/suite/SOURCE ;;
      nolicence) grep -v '^licence=' vec/suite/SOURCE > vec/suite/S2; mv vec/suite/S2 vec/suite/SOURCE ;;
      duplicate) printf '%s  v1.json\n' "$h" >> vec/suite/SOURCE ;;
      dotdot) printf '%s  sub/../v1.json\n' "$h" >> vec/suite/SOURCE ;;
    esac
    vec_commit
    gate "$(line_new)"
    [ "$status" -eq 1 ]
    [[ $output == *"vendored: vec/suite/SOURCE at commit "*" is invalid ("*"); its files are scanned as usual"* ]]
    [[ $output == *"gitleaks:"* ]]
  done
}

@test "vendored: the allowance is per commit: an earlier commit with the token in another version is refused" {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  sandbox
  mkdir -p vec/suite
  printf 'old=%s\n' "$TOKEN_FAKE" > vec/suite/v1.json; git add . && git commit -qm early
  printf 'key=%s\n' "$TOKEN_FAKE" > vec/suite/v1.json
  mk_source vec/suite v1.json; git add . && git commit -qm "the matching version"
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks:"* ]]
}

@test "vendored: a token in the SOURCE file itself is refused" {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  vec_files
  sed -i.bak "s#^url=.*#url=https://example.invalid/s?k=$TOKEN_FAKE#" vec/suite/SOURCE; rm vec/suite/SOURCE.bak
  vec_commit
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks:"* ]]
}

@test "vendored: an invalid line in the setting refuses the push (line number, no text) and --doctor FAILs it" {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  printf '# a comment\n\nnot-a-valid-line-zzz\n' >> "$HOME/.config/crewkit/push-gate-vendored"
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gate error"* && $output == *"line 4"* ]]
  none -q 'not-a-valid-line-zzz' <<<"$output"
  run "$GATE" --doctor
  [ "$status" -eq 1 ]
  grep -Eq '^vendored FAIL .*line 4' <<<"$output"
  none -q 'not-a-valid-line-zzz' <<<"$output"
  local bad p=$P64
  for bad in "vec/suite $p re" "vec/../suite/ $p re" "/vec/ $p re" "vec//suite/ $p re" "vec/ ABC re" "vec/ $p (" "vec/ $p"; do
    printf '%s\n' "$bad" > "$HOME/.config/crewkit/push-gate-vendored"
    gate "$(line_new)"
    [ "$status" -eq 1 ]; [[ $output == *"gate error"* && $output == *"line 1"* ]]
  done
  chmod 000 "$HOME/.config/crewkit/push-gate-vendored"
  gate "$(line_new)"
  [ "$status" -eq 1 ]; [[ $output == *"gate error"* ]]
}

@test "vendored: --doctor says none when the file is missing, and lists each directory with its rule number" {
  installed
  run "$GATE" --doctor
  [ "$status" -eq 0 ]
  grep -qx 'vendored ok none (nothing relaxed)' <<<"$output"
  local p=$P64 u='github\.com/owner/'
  printf '# owner\nvec/a/ %s %s\nvec/b/c/ %s\t%s \n' "$p" "$u" "$p" "$u" > "$HOME/.config/crewkit/push-gate-vendored"
  run "$GATE" --doctor
  [ "$status" -eq 0 ]
  grep -Eq '^vendored ok 2 dir\(s\) for 1 URL pattern\(s\) \(sha256 [0-9a-f]{12}\)$' <<<"$output"
  grep -qxF 'vendored:vec/a/ ok rule 1 (SOURCE 000000000000)' <<<"$output"
  grep -qxF 'vendored:vec/b/c/ ok rule 2 (SOURCE 000000000000)' <<<"$output"
  none -qF "$HOME" <<<"$output"
}

@test "vendored: doctor-watch notices a change to the vendored file; an old two-line state gives no notice" {
  notifier; installed
  local p=$P64 u='github\.com/owner/' st="$HOME/.local/state/crewkit/push-gate-doctor.state"
  printf 'vec/a/ %s %s\n' "$p" "$u" > "$HOME/.config/crewkit/push-gate-vendored"
  run "$GATE" doctor-watch
  [ "$status" -eq 0 ]
  [ ! -e "$NOTES" ]
  [ "$(wc -l < "$st")" -eq 4 ]
  head -2 "$st" > "$st.new"; mv "$st.new" "$st"   # a state file from before the vendored line
  run "$GATE" doctor-watch
  [ "$status" -eq 0 ]
  [ ! -e "$NOTES" ]
  [ "$(wc -l < "$st")" -eq 4 ]
  printf 'vec/b/ %s %s\n' "$p" "$u" >> "$HOME/.config/crewkit/push-gate-vendored"
  run "$GATE" doctor-watch
  [ "$status" -eq 0 ]
  [ "$(cat "$NOTES")" = "push-gate: the vendored file changed: 2 dir(s) for 1 URL pattern(s)" ]
  run "$GATE" doctor-watch
  [ "$(wc -l < "$NOTES")" -eq 1 ]
}

@test "vendored: a hash-matched file with a line over 20,000 bytes passes; unpinned, the line check refuses it" {
  vec_repo "key=$TOKEN_FAKE$(head -c 25000 /dev/zero | tr '\0' a)"
  gate "$(line_new)"
  [ "$status" -eq 0 ]
  rm "$HOME/.config/crewkit/push-gate-vendored"
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"a line over 20,000 bytes"* ]]
}

# --- vendored: a diff header can't be relabelled, and the hash path fails closed -------------------

# vec_then_root: a pushed vendored vector, then (an update) a root file holding another token.
# Sets OLD to the pushed head; the new commit is HEAD.
vec_then_root() {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  OLD=$(git rev-parse HEAD)
  printf 'other=%s\n' "$TOKEN_FAKE" > v1.json; git add . && git commit -qm "root file"
}

@test "vendored: repository diff.srcPrefix and diff.dstPrefix can't make an unlisted file pass as a vector" {
  vec_then_root
  git config diff.srcPrefix a/vec/suite/; git config diff.dstPrefix b/vec/suite/
  gate "$(line_upd "$OLD")"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks:"* ]]
}

@test "vendored: GIT_CONFIG_COUNT prefixes in the pusher's environment can't make an unlisted file pass as a vector" {
  vec_then_root
  GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=diff.srcPrefix GIT_CONFIG_VALUE_0=a/vec/suite/ \
    GIT_CONFIG_KEY_1=diff.dstPrefix GIT_CONFIG_VALUE_1=b/vec/suite/ gate "$(line_upd "$OLD")"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks:"* ]]
  GIT_CONFIG_PARAMETERS="'diff.srcPrefix=a/vec/suite/' 'diff.dstPrefix=b/vec/suite/'" gate "$(line_upd "$OLD")"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks:"* ]]
}

# hash_stub MODE: sha256sum and shasum stubs first on PATH. MODE always: they fail on /dev/stdin.
# MODE source: they hash for real only data that starts with "url=" (a SOURCE file), else fail.
# Any other argument: the real tool.
hash_stub() {
  local d="$BATS_TEST_TMPDIR/hash-bin" t
  mkdir -p "$d"
  REAL_SHA256SUM=$(command -v sha256sum || true) REAL_SHASUM=$(command -v shasum || true)
  export REAL_SHA256SUM REAL_SHASUM HASH_STUB_MODE=$1
  for t in sha256sum shasum; do
    printf '%s\n' '#!/usr/bin/env bash' \
      'real=$REAL_SHA256SUM; [[ ${0##*/} == shasum ]] && real=$REAL_SHASUM' \
      '[[ -n $real ]] || exit 127' \
      'if [[ ${!#} != /dev/stdin ]]; then exec "$real" "$@"; fi' \
      '[[ $HASH_STUB_MODE == always ]] && { echo "hash: injected fault" >&2; exit 1; }' \
      'f=$(mktemp) || exit 1; cat > "$f"' \
      'if [[ $(head -c 4 "$f") == url= ]]; then "$real" "${@:1:$#-1}" "$f"; rc=$?; rm -f "$f"; exit $rc; fi' \
      'rm -f "$f"; echo "hash: injected fault" >&2; exit 1' > "$d/$t"
    chmod +x "$d/$t"
  done
  export PATH="$d:$PATH"
}

@test "vendored: a failing sha256 of a SOURCE file refuses the push" {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  hash_stub always
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gate error"*"failed on a SOURCE file"* ]]
}

@test "vendored: a failing sha256 of a vector file refuses the push" {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  hash_stub source
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gate error"*"failed on a vendored file"* ]]
}

@test "vendored: a URL regex never appears in --doctor or doctor-watch output" {
  notifier; installed
  local p=$P64 re='zq-distinct-host\.example\.invalid/zq-org/'
  printf 'vec/a/ %s %s\n' "$p" "$re" > "$HOME/.config/crewkit/push-gate-vendored"
  run "$GATE" doctor-watch
  printf 'vec/b/ %s %s\n' "$p" "$re" >> "$HOME/.config/crewkit/push-gate-vendored"
  run "$GATE" doctor-watch
  [ "$(wc -l < "$NOTES")" -eq 1 ]
  none -q 'zq-' "$NOTES"
  none -q 'zq-' <<<"$output"
  run "$GATE" --doctor
  [ "$status" -eq 0 ]
  grep -q '^vendored:vec/b/ ok rule 2 ' <<<"$output"
  none -q 'zq-' <<<"$output"
  printf 'vec/c/ %s (\n' "$p" >> "$HOME/.config/crewkit/push-gate-vendored"
  run "$GATE" --doctor
  [ "$status" -eq 1 ]
  none -q 'zq-' <<<"$output"
}

# --- vendored: the pusher's environment can't stand in for the owner's pins ------------------------

@test "vendored env: an exported vbs_<blob> can't pass a changed vector off as the listed bytes" {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  local old listed blob
  old=$(git rev-parse HEAD) listed=$(sha vec/suite/v1.json)
  printf 'real=%s\n' "$TOKEN_FAKE" > vec/suite/v1.json; git commit -qam "changed vector"
  blob=$(git rev-parse HEAD:vec/suite/v1.json)
  gate "$(line_upd "$old")"
  [ "$status" -eq 1 ]
  export "vbs_$blob=$listed"
  gate "$(line_upd "$old")"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks:"* ]]
}

@test "vendored env: an exported vbs_<blob> can't pass a rewritten SOURCE off as the pinned one" {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  local old pinned blob
  old=$(git rev-parse HEAD) pinned=$(sha vec/suite/SOURCE)
  printf 'real=%s\n' "$TOKEN_FAKE" > vec/suite/new.json; mk_source vec/suite v1.json new.json
  git add . && git commit -qm "own SOURCE"
  blob=$(git rev-parse HEAD:vec/suite/SOURCE)
  gate "$(line_upd "$old")"
  [ "$status" -eq 1 ]
  export "vbs_$blob=$pinned"
  gate "$(line_upd "$old")"
  [ "$status" -eq 1 ]
  [[ $output == *"is not the pinned one"* ]]
  [[ $output == *"gitleaks:"* ]]
}

@test "vendored env: an exported vsc_<blob> can't skip the strict reading of a pinned SOURCE" {
  vec_files
  printf 'note: hello\n' >> vec/suite/SOURCE
  vec_commit
  local blob
  blob=$(git rev-parse HEAD:vec/suite/SOURCE)
  export "vsc_$blob=OK"
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"vendored: vec/suite/SOURCE at commit "*" is invalid ("*"); its files are scanned as usual"* ]]
  [[ $output == *"gitleaks:"* ]]
}

@test "vendored env: a relative TMPDIR with an = in it can't empty the text the scans read" {
  vec_then_root
  mkdir x=y
  TMPDIR=x=y gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks:"* ]]
}

@test "vendored env: a relative TMPDIR with an = in it can't skip the line length check" {
  sandbox
  commit long.txt "$(head -c 25000 /dev/zero | tr '\0' a)"
  mkdir x=y
  TMPDIR=x=y gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"a line over 20,000 bytes"* ]]
}

@test "vendored env: an exported home_p can't change how a path outside HOME is shown" {
  sandbox
  mkdir -p "$BATS_TEST_TMPDIR/out"
  echo 'not-a-valid-line' > "$BATS_TEST_TMPDIR/out/vendored"
  user_setting "push_gate.vendored: $BATS_TEST_TMPDIR/out/vendored"
  home_p=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  export home_p
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"(outside ~)/vendored"* ]]
}

@test "vendored: diff.submodule=log can't hide a gitlink path that follows a dropped section" {
  vec_files
  git add .
  git update-index --add --cacheinfo "160000,$(git rev-parse HEAD),vec/suite/w-$TOKEN_FAKE"
  git commit -qm "vectors and a link"
  pin_vendored vec/suite 'github\.com/owner/repo'
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks:"* ]]
  git config diff.submodule log
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks:"* ]]
}

@test "vendored: a failing filter refuses the push with its own message" {
  vec_repo; gate "$(line_new)"
  [ "$status" -eq 0 ]
  PG_FAULT=awk-vendored gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gate error"*"the vendored filter failed"* ]]
}

# big_source: vec_files, with a SOURCE far over a pipe buffer whose first line is invalid.
big_source() {
  vec_files plain
  { echo 'bad line'; awk 'BEGIN { for (i = 1; i <= 4000; i++) printf "%064d  f%d\n", 0, i }'; } > vec/suite/SOURCE
  [ "$(wc -c < vec/suite/SOURCE)" -gt 200000 ]
  vec_commit
}

@test "vendored: a large invalid pinned SOURCE is called invalid, not a gate error" {
  big_source
  gate "$(line_new)"
  [ "$status" -eq 0 ]
  [[ $output == *"vendored: vec/suite/SOURCE at commit "*" is invalid (an unrecognised line 1); its files are scanned as usual"* ]]
  none -q 'gate error' <<<"$output"
}

@test "vendored: a git failure while reading a SOURCE is still a gate error" {
  big_source
  export PG_COUNT="$BATS_TEST_TMPDIR/cat-blob.n"
  PG_FAULT=git-cat-blob-2 gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gate error"*"failed on a SOURCE file"* ]]
}

@test "vendored: a matching header whose index line names another blob is not dropped" {
  sandbox
  mkdir -p vec/suite
  ln -s nowhere vec/suite/v1.json; git add . && git commit -qm link
  local old linkblob vblob
  old=$(git rev-parse HEAD) linkblob=$(git rev-parse HEAD:vec/suite/v1.json)
  rm vec/suite/v1.json; printf 'key=%s\n' "$TOKEN_FAKE" > vec/suite/v1.json
  mk_source vec/suite v1.json; git add . && git commit -qm file
  vblob=$(git rev-parse HEAD:vec/suite/v1.json)
  pin_vendored vec/suite 'github\.com/owner/repo'
  GL_DUMP="$BATS_TEST_TMPDIR/dump" gate "$(line_upd "$old")"
  # git prints two sections under one header: the link's removal stays, the matched file's goes
  grep -qx 'deleted file mode 120000' "$BATS_TEST_TMPDIR/dump"
  grep -q "^index $linkblob\.\.0" "$BATS_TEST_TMPDIR/dump"
  none -q "\.\.$vblob" "$BATS_TEST_TMPDIR/dump"
  none -qF "$TOKEN_FAKE" "$BATS_TEST_TMPDIR/dump"
}

# --- what a merge itself adds --------------------------------------------------------------------
# git log --cc ignores --text for a merge when a file holds a NUL byte or has a -diff attribute.

# merge_open [PARENTS]: a sandbox where main and its side branches (one, or PARENTS - 1) have
# diverged, and their merge is open with main's tree (-s ours). merge_commit commits it.
merge_open() {
  local i sides=()
  sandbox
  for ((i = 1; i < ${1:-2}; i++)); do
    git checkout -q -b "side$i" main; commit "s$i.txt" "side $i"; sides+=("side$i"); git checkout -q main
  done
  commit m.txt main
  git merge -q --no-commit -s ours "${sides[@]}" >/dev/null 2>&1
}
merge_commit() { git add -A && git commit -qm merge; }
# conflict_open [PARENTS]: like merge_open, but every branch changed the file c.bin, which holds a
# NUL byte.
conflict_open() {
  local i sides=()
  sandbox; printf 'x\0y\n' > c.bin; git add c.bin; git commit -qm c
  for ((i = 1; i < ${1:-2}; i++)); do
    git checkout -q -b "side$i" main; printf 'x\0y\nside %s\n' "$i" > c.bin; git commit -qam s; sides+=("side$i"); git checkout -q main
  done
  printf 'main\nx\0y\n' > c.bin; git commit -qam m
  git merge -q --no-commit -s ours "${sides[@]}" >/dev/null 2>&1
}
secret_refused() {
  gate "$(line_new)"
  echo "$output"
  [ "$status" -eq 1 ] && [[ $output == *"gitleaks: a secret"* ]] && none -qF "$TOKEN_FAKE" <<<"$output"
}
passed() { gate "$(line_new)"; echo "$output"; [ "$status" -eq 0 ]; }
# gate_error TEXT...: the push is refused as a gate error that holds each TEXT.
gate_error() {
  local t
  gate "$(line_new)"
  echo "$output"
  [ "$status" -eq 1 ] && [[ $output == *"gate error: refusing push"* ]] || return 1
  for t; do [[ $output == *"$t"* ]] || return 1; done
}

@test "merge text: a token in a NUL file that a merge adds is refused" {
  merge_open; printf 'x\0y\ntoken=%s\n' "$TOKEN_FAKE" > new.bin; merge_commit
  secret_refused
}

@test "merge text: a token in a conflict resolution of a NUL file is refused, with two parents and with three" {
  local n
  for n in 2 3; do
    conflict_open "$n"; printf 'main\nx\0y\ntoken=%s\n' "$TOKEN_FAKE" > c.bin; merge_commit
    [ "$(git rev-list --parents -1 HEAD | wc -w)" -eq $((n + 1)) ]
    secret_refused
  done
}

@test "merge text: a token is read before the NUL, after it, right against it, and with the diff attribute" {
  local f
  for f in 'token=%s \0\n' 'a\0 token=%s\n' '%s\0z\n' 'a\0%s\n'; do
    merge_open; printf "$f" "$TOKEN_FAKE" > n.bin; merge_commit
    secret_refused
  done
  merge_open; echo '*.dat diff' > .git/info/attributes; printf 'a\0 token=%s\n' "$TOKEN_FAKE" > d.dat; merge_commit
  secret_refused
}

@test "merge text: a -diff attribute can't hide plain text that a merge adds, committed or not" {
  merge_open; echo '*.lock -diff' > .git/info/attributes; echo "token=$TOKEN_FAKE" > p.lock; merge_commit
  secret_refused
  merge_open; echo '*.lock -diff' > .gitattributes; echo "token=$TOKEN_FAKE" > p.lock; merge_commit
  secret_refused
}

@test "merge text: a quoted name, a name with spaces and no final newline are read" {
  local f
  for f in $'odd\n"name' 'a b/c d' '-x' ':(top)y' '*'; do
    merge_open; mkdir -p "$(dirname -- "./$f")"; printf 'q\0 token=%s' "$TOKEN_FAKE" > "./$f"; merge_commit
    secret_refused
  done
}

@test "merge text: a symlink's target is read under a -diff attribute" {
  merge_open; echo '* -diff' > .git/info/attributes; ln -s "$TOKEN_FAKE" link; merge_commit
  secret_refused
}

@test "merge text: an older merge of two in one push is read, after one with nothing new" {
  merge_open; printf 'x\0 token=%s\n' "$TOKEN_FAKE" > n.bin; merge_commit
  git checkout -q -b later; commit l.txt later; git checkout -q main; commit k.txt k
  git merge -q --no-ff --no-edit later >/dev/null
  secret_refused
}

@test "merge text: more files than one group are all read" {
  local i
  merge_open; for i in $(seq 100 350); do printf 'f\0%s\n' "$i" > "f$i"; done
  printf 'f\0 token=%s\n' "$TOKEN_FAKE" > f349; merge_commit
  secret_refused
}

@test "merge text: bigFileThreshold and a diff driver's binary and textconv can't hide the text, in a merge or an ordinary commit" {
  merge_open; git config core.bigFileThreshold 1; git config diff.hide.binary true; git config diff.hide.textconv true
  echo '*.dat diff=hide' > .git/info/attributes; echo "token=$TOKEN_FAKE" > t.dat; merge_commit
  secret_refused
  sandbox; git config core.bigFileThreshold 1; git config diff.hide.binary true; git config diff.hide.textconv true
  echo '*.dat diff=hide' > .git/info/attributes; commit t.dat "x token=$TOKEN_FAKE"
  secret_refused
}

@test "merge text: a denied word that a merge adds and a later merge removes is refused, naming the merge, never the word" {
  merge_open; printf 'x\0 %s\n' "$TERM_FAKE" > n.bin; merge_commit
  local m; m=$(git rev-parse HEAD)
  # removed by a second merge: an ordinary commit's diff would show the removed line itself
  git checkout -q -b later; commit l.txt later; git checkout -q main; commit k.txt k
  git merge -q --no-ff --no-commit later >/dev/null; git rm -q n.bin; git commit -qm "remove it"
  gate "$(line_new)"
  echo "$output"
  [ "$status" -eq 1 ]
  [[ $output == *"denylist: merge ${m:0:12} (text the merge adds): 1 line(s)"* ]]
  none -qi "$TERM_FAKE" <<<"$output"
  # an exempt remote skips the denylist for this text too
  URL=https://git.example.test/client-org/client-project.git
  passed
}

@test "merge text: a merge that brings in pushed NUL files with nothing new passes" {
  sandbox; git checkout -q -b side; printf 'x\0 token=%s\n' "$TOKEN_FAKE" > pushed.bin; git add .; git commit -qm s
  git push -q origin side; git checkout -q main; commit m.txt main; git push -q origin main
  git merge -q --no-ff --no-edit side >/dev/null
  # a new branch, so the range is what the remote lacks: the merge and nothing of the side
  export PUSH_GATE_LOCAL=1; URL=$R
  gate "refs/heads/topic $(git rev-parse HEAD) refs/heads/topic $Z"
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "merge text: a resolved file may keep a line that one parent brings in from the remote" {
  sandbox; printf 'x\0y\n' > c.bin; git add c.bin; git commit -qm c
  git checkout -q -b side; printf 'x\0y\ntoken=%s\n' "$TOKEN_FAKE" > c.bin; git commit -qam s; git push -q origin side
  git checkout -q main; printf 'main\nx\0y\n' > c.bin; git commit -qam m; git push -q origin main
  git merge -q --no-commit -s ours side >/dev/null 2>&1
  printf 'main\nx\0y\ntoken=%s\nres\n' "$TOKEN_FAKE" > c.bin; merge_commit
  export PUSH_GATE_LOCAL=1; URL=$R
  gate "refs/heads/topic $(git rev-parse HEAD) refs/heads/topic $Z"
  echo "$output"
  [ "$status" -eq 0 ]
}

# context_open: a merge, not yet committed, whose token stands near a line that one parent added: with
# context lines in the diffs, that part of the file starts at another line against each parent.
context_open() {
  sandbox; { printf 'x\0y\n'; seq 1 30; } > c.bin; git add c.bin; git commit -qm c
  git checkout -q -b side; echo side >> c.bin; git commit -qam s
  git checkout -q main; { printf 'x\0y\n'; seq 1 15; echo main; seq 16 30; } > c.bin; git commit -qam m
  git merge -q --no-commit -s ours side >/dev/null 2>&1
  { printf 'x\0y\n'; seq 1 15; echo main; seq 16 18; echo "token=$TOKEN_FAKE"; seq 19 30; echo side; } > c.bin
}

@test "merge text: GIT_DIFF_OPTS in the pusher's environment can't add context lines that hide a token" {
  local o
  for o in -u3 --unified=3; do
    context_open; merge_commit
    export GIT_DIFF_OPTS=$o
    secret_refused
    unset GIT_DIFF_OPTS
  done
}

@test "merge text: a diff with context lines, or without one of the listed files, refuses the push" {
  context_open; merge_commit
  PG_FAULT=diff-context gate_error "merge $(git rev-parse HEAD | cut -c1-12)" c.bin
  merge_open; printf 'a\0\n' > a.bin; printf 'b\0\n' > b.bin; merge_commit
  passed
  PG_FAULT=diff-missing gate_error "merge $(git rev-parse HEAD | cut -c1-12)" b.bin
  # shown against one parent of two is not enough
  merge_open; printf 'a\0\n' > a.bin; merge_commit
  PG_FAULT=diff-one gate_error "didn't show every file" a.bin
}

@test "merge text: a hand-made tree whose path git would rewrite (./f, x/../f) is refused" {
  local shape blob t root
  for shape in dot dotdot; do
    merge_open; git merge --abort 2>/dev/null || true
    blob=$(printf 'x\0 token=%s\n' "$TOKEN_FAKE" | git hash-object -w --stdin)
    t=$(printf '100644 blob %s\tn.bin\n' "$blob" | git mktree)
    if [[ $shape == dot ]]; then
      root=$({ git ls-tree main; printf '040000 tree %s\t.\n' "$t"; } | git mktree)
    else
      t=$(printf '040000 tree %s\t..\n' "$t" | git mktree)
      root=$({ git ls-tree main; printf '040000 tree %s\tx\n' "$t"; } | git mktree)
    fi
    git update-ref refs/heads/main "$(git commit-tree -p main -p side1 -m merge "$root")"
    gate_error "a path git would rewrite" n.bin
    none -qF "$TOKEN_FAKE" <<<"$output"
  done
}

@test "merge text: a parent's submodule entry with the id of the merged file's content doesn't hide the file" {
  # a submodule's id is only a number to git: that parent never held the text
  sandbox; local blob; blob=$(printf 'x\0 token=%s\n' "$TOKEN_FAKE" | git hash-object -w --stdin)
  git checkout -q -b side; git update-index --add --cacheinfo "160000,$blob,n.bin"; git commit -qm side
  git checkout -q main; commit m.txt main
  git merge -q --no-commit -s ours side >/dev/null 2>&1
  git update-index --add --cacheinfo "100644,$blob,n.bin"; git commit -qm merge
  [ "$(git rev-list --parents -1 HEAD | wc -w)" -eq 3 ]
  secret_refused
}

@test "merge text: a merge that sets a submodule to a third commit passes, whatever its ignore setting" {
  local i sub=()
  for i in all none; do
    sandbox
    printf '[submodule "sub"]\n\tpath = sub\n\turl = https://example.com/s.git\n\tignore = %s\n' "$i" > .gitmodules; git add .gitmodules
    sub=(); for n in 1 2 3 4; do sub+=("$(git commit-tree 'HEAD^{tree}' -m "$n")"); done
    git update-index --add --cacheinfo "160000,${sub[0]},sub"; git commit -qm base
    git checkout -q -b side; git update-index --cacheinfo "160000,${sub[1]},sub"; git commit -qm side
    git checkout -q main; git update-index --cacheinfo "160000,${sub[2]},sub"; git commit -qm main
    git merge -q --no-commit -s ours side >/dev/null 2>&1
    git update-index --cacheinfo "160000,${sub[3]},sub"; git commit -qm merge
    [ "$(git rev-list --parents -1 HEAD | wc -w)" -eq 3 ]
    passed
  done
}

@test "merge text: a merge that removes a submodule, or puts a folder in its place, passes with ignore = all" {
  local how
  for how in gone folder token; do
    sandbox
    printf '[submodule "sub"]\n\tpath = sub\n\turl = https://example.com/s.git\n\tignore = all\n' > .gitmodules; git add .gitmodules
    git update-index --add --cacheinfo "160000,$(git rev-parse HEAD),sub"; git commit -qm base
    git checkout -q -b side; commit s.txt side; git checkout -q main; commit m.txt main
    git merge -q --no-commit side >/dev/null
    git rm -q --cached sub; rm -rf sub
    case $how in
      folder) mkdir sub; echo f > sub/f; git add sub/f ;;
      token) mkdir sub; printf 'x\0 token=%s\n' "$TOKEN_FAKE" > sub/f; git add sub/f ;;
    esac
    git commit -qm merge
    [ "$(git rev-list --parents -1 HEAD | wc -w)" -eq 3 ]
    [ -z "$(git ls-tree HEAD sub | grep commit)" ]
    if [[ $how == token ]]; then secret_refused; else passed; fi
  done
}

@test "merge text: a hand-made tree with one name twice is refused" {
  merge_open; git merge --abort 2>/dev/null || true
  local a b root
  a=$(printf 'x\0y\ntoken=%s\n' "$TOKEN_FAKE" | git hash-object -w --stdin); b=$(printf 'x\0z\nzz\n' | git hash-object -w --stdin)
  root=$({ git ls-tree main; printf '100644 blob %s\tn.bin\n100644 blob %s\tn.bin\n' "$a" "$b"; } | git mktree)
  git update-ref refs/heads/main "$(git commit-tree -p main -p side1 -m merge "$root")"
  gate_error "didn't show every file" n.bin
}

@test "merge text: submodule entries with the content's id can't stand in for a file git doesn't show" {
  sandbox
  local b d1 d2 d3 dots base p1 p2
  # git makes a submodule entry with this id only while the repository has no such blob
  b=$(printf 'x\0y\ntoken=%s\n' "$TOKEN_FAKE" | git hash-object --stdin)
  d1=$(printf '160000 commit %s\ts1\n' "$b" | git mktree --missing)
  d2=$(printf '160000 commit %s\ts2\n' "$b" | git mktree --missing)
  d3=$(printf '160000 commit %s\ts1\n160000 commit %s\ts2\n' "$b" "$b" | git mktree --missing)
  printf 'x\0y\ntoken=%s\n' "$TOKEN_FAKE" | git hash-object -w --stdin >/dev/null
  dots=$(printf '100644 blob %s\td\n' "$b" | git mktree); dots=$(printf '040000 tree %s\t..\n' "$dots" | git mktree)
  base=$(git ls-tree HEAD)
  p1=$(git commit-tree -p HEAD -m p1 "$(printf '%s\n040000 tree %s\td\n' "$base" "$d1" | git mktree)")
  p2=$(git commit-tree -p HEAD -m p2 "$(printf '%s\n040000 tree %s\td\n' "$base" "$d2" | git mktree)")
  git update-ref refs/heads/main "$(git commit-tree -p "$p1" -p "$p2" -m merge \
    "$(printf '%s\n040000 tree %s\td\n040000 tree %s\tq\n' "$base" "$d3" "$dots" | git mktree)")"
  gate_error "a path git would rewrite" q/../d
}

@test "merge text: git's own message about a path is not printed" {
  local t root
  merge_open; git merge --abort 2>/dev/null || true
  t=$(printf '100644 blob %s\t%s\n' "$(printf 'x\0y\n' | git hash-object -w --stdin)" "$TERM_FAKE" | git mktree)
  root=$({ git ls-tree main; printf '040000 tree %s\t..\n' "$t"; } | git mktree)
  git update-ref refs/heads/main "$(git commit-tree -p main -p side1 -m merge "$root")"
  gate "$(line_new)"
  echo "$output"
  [ "$status" -eq 1 ]
  none -qi "$TERM_FAKE" <<<"$output"
}

@test "merge text: a file that a merge only makes executable, and a decomposed non-ASCII name, pass" {
  conflict_open; chmod +x c.bin; printf 'x\0y\n' > $'e\xcc\x81.bin'; merge_commit
  passed
  # and that name is read
  merge_open; printf 'x\0 token=%s\n' "$TOKEN_FAKE" > $'e\xcc\x81.bin'; merge_commit
  secret_refused
}

@test "merge text: pathspec settings in the environment don't refuse an honest merge" {
  merge_open; printf 'x\0y\n' > n.bin; merge_commit
  local v
  for v in GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS; do
    export "$v=1"; passed; unset "$v"
  done
}

@test "merge text: the refusal says how to see the lines a merge adds" {
  merge_open; printf 'x\0 token=%s\n' "$TOKEN_FAKE" > n.bin; merge_commit
  secret_refused
  [[ $output == *"git show -m --text"* ]]
}

@test "merge text: a harmless binary file added in a merge, a resolved one, a deletion and a submodule pass" {
  conflict_open; printf 'res\0olved\n' > c.bin; printf 'n\0ew\n' > n.bin; printf '\0\0\0' > z.bin; rm a.txt
  mkdir sub; git add -A; git update-index --add --cacheinfo "160000,$(git rev-parse HEAD),sub"
  git commit -qm merge
  passed
}

@test "merge text: a merge that resolves a vendored file to its pinned bytes passes; one more line with a token is refused" {
  local extra
  for extra in '' "more=$TOKEN_FAKE"; do
    vec_files plain; git add .; git commit -qm vec
    git checkout -q -b side; echo side > vec/suite/v1.json; git commit -qam s
    git checkout -q main; echo main > vec/suite/v1.json; git commit -qam m
    git merge -q --no-commit -s ours side >/dev/null 2>&1
    printf 'key=%s\n' "$TOKEN_FAKE" > vec/suite/v1.json; mk_source vec/suite v1.json
    [[ -z $extra ]] || echo "$extra" >> vec/suite/v1.json
    git add .; git commit -qm merge
    rm -f "$HOME/.config/crewkit/push-gate-vendored"; pin_vendored vec/suite 'github\.com/owner/repo'
    gate "$(line_new)"
    echo "$output"
    if [[ -z $extra ]]; then [ "$status" -eq 0 ]; else [ "$status" -eq 1 ]; [[ $output == *"gitleaks: a secret"* ]]; fi
  done
}

@test "merge text: a line over 20,000 bytes that a merge adds refuses the push and names the merge; 20,000 pass" {
  local m long
  long=$(printf '%020000d' 0)
  merge_open; printf 'x\0%s\0%s\n' "$long" "$long" > n.bin; merge_commit
  passed
  merge_open; printf 'x\0%s0\n' "$long" > n.bin; merge_commit
  m=$(git rev-parse HEAD)
  gate "$(line_new)"
  echo "$output"
  [ "$status" -eq 1 ]
  [[ $output == *"a line over 20,000 bytes"*"(added by the merge ${m:0:12})"* ]]
}

@test "merge text: a long line in an ordinary commit names no merge" {
  merge_open; printf 'n\0ew\n' > n.bin; merge_commit
  printf '%020001d\n' 0 > long.txt; git add long.txt; git commit -qm long
  gate "$(line_new)"
  echo "$output"
  [ "$status" -eq 1 ]
  [[ $output == *"a line over 20,000 bytes"* ]]
  none -q 'added by the merge' <<<"$output"
}

@test "merge text: a file or a message that looks like the step's own output changes nothing" {
  local fake
  fake=$(printf 'end 0\ncommit %s\n\ndiff --git a/x b/x\n@@ +1 @@\nend 3' "$Z")
  merge_open; printf '%s\n\0\n%s\n' "$fake" "$fake" > n.bin; git add -A; git commit -qm "$fake"
  passed
  merge_open; printf '%s\n\0token=%s\n' "$fake" "$TOKEN_FAKE" > n.bin; git add -A; git commit -qm "$fake"
  secret_refused
}

@test "merge text: the block scan gets the merge's lines too" {
  export GL_DUMPS="$BATS_TEST_TMPDIR/gl-in"
  merge_open; printf 'x\0MARKNEW\n' > n.bin; merge_commit
  passed
  grep -qx MARKNEW "$GL_DUMPS.1"
  grep -qx MARKNEW "$GL_DUMPS.2"
}

@test "merge text: a failing git, tr, awk, sed or cat refuses the push and names the merge and its files" {
  merge_open; printf 'n\0ew\n' > n.bin; merge_commit
  local m f; m=$(git rev-parse HEAD)
  passed
  PG_FAULT=git-log-raw gate_error "git log failed on the merges"
  # each with its own message: a later check would refuse some of these too, but not say why
  PG_FAULT=git-rev-list-parents gate_error "git rev-list failed on merge ${m:0:12}" n.bin
  for f in git-diff-tree tr-merge awk-merge-fail; do
    PG_FAULT=$f gate_error "git, tr or awk failed" "merge ${m:0:12}" n.bin
    # git's own message can name a path, so it isn't printed
    [[ $f != git-diff-tree ]] || none -q 'injected fault' <<<"$output"
  done
  for f in sed-merge cat-merge; do
    PG_FAULT=$f gate_error "the text of merge ${m:0:12} can't be written" n.bin
  done
  PG_FAULT=grep-count-merge gate_error "grep failed" "merge ${m:0:12}"
}

@test "merge text: an output that is empty, cut at the end, in the middle or without its last newline refuses the push" {
  merge_open; printf 'n\0ew\n' > n.bin; merge_commit
  local f
  for f in awk-merge-empty awk-merge-cut-end awk-merge-cut-mid awk-merge-cut-nl; do
    PG_FAULT=$f gate_error "is incomplete" n.bin
  done
}

@test "merge text: a list of merged files that the gate can't read refuses the push" {
  merge_open; printf 'n\0ew\n' > n.bin; merge_commit
  local f
  for f in list-junk list-half list-short list-nopath list-cut; do
    PG_FAULT=$f gate_error "list of merged files"
  done
}

@test "merge text: a message never prints a path that holds a term, nor a control character, and names a few files only" {
  merge_open; printf 'n\0ew\n' > "$TERM_FAKE.bin"; printf 'n\0ew\n' > $'e\033[31m.bin'; merge_commit
  PG_FAULT=awk-merge-fail gate_error "(a path that holds a term)" 'e?[31m.bin'
  none -qi "$TERM_FAKE" <<<"$output"
  none -q $'\033' <<<"$output"
  local i
  merge_open; for i in 1 2 3 4 5 6 7 8; do printf 'n\0%s\n' "$i" > "part-$i"; done; merge_commit
  PG_FAULT=awk-merge-fail gate_error "part-5, and 3 more"
  none -q 'part-6' <<<"$output"
}

@test "merge text: on random merges, every line --cc shows as new to all parents is in the new text" {
  sandbox
  "$REAL_PYTHON" -I - <<'PY' | git fast-import --quiet
import random, sys
r = random.Random(1)
out, mark, clock = [], 0, 1000000000
def commit(parents, files):
    global mark, clock
    mark += 1; clock += 1
    out.append("commit refs/heads/rnd\nmark :%d\ncommitter t <t@example.com> %d +0000\ndata 2\nc\n" % (mark, clock))
    out.extend("%s :%d\n" % ("from" if i == 0 else "merge", p) for i, p in enumerate(parents))
    for name, lines in files.items():
        body = "".join(x + "\n" for x in lines)
        out.append("M 100644 inline %s\ndata %d\n%s\n" % (name, len(body), body))
    return mark
def edit(lines):
    lines = list(lines)
    for _ in range(r.randint(1, 4)):
        at = r.randrange(len(lines) + 1)
        lines[at:at + r.randint(0, 2)] = [r.choice("abcde") for _ in range(r.randint(0, 2))]
    return lines
names = ["f%d" % i for i in range(3)]
files = {n: [r.choice("abcde") for _ in range(12)] for n in names}
tip = commit([], files)
for round_ in range(20):
    sides = [{n: edit(files[n]) for n in names} for _ in range(r.choice([2, 2, 3]))]
    parents = [commit([tip], s) for s in sides]
    merged = {}
    for n in names:
        lines = edit(r.choice(sides)[n])
        for i in range(r.randint(1, 3)):
            lines.insert(r.randrange(len(lines) + 1), r.choice(["new %d %d" % (round_, i), "a", "b"]))
        merged[n] = lines
    merged["f0"].insert(0, "only %d" % round_)
    files, tip = merged, commit(parents, merged)
sys.stdout.write("".join(out))
PY
  export MERGE_DUMP="$BATS_TEST_TMPDIR/new"
  gate "refs/heads/rnd $(git rev-parse rnd) refs/heads/rnd $Z"
  echo "$output"
  [ "$status" -eq 0 ]
  git log -p --cc -U0 --text --min-parents=2 --format='commit %H %P' rnd > "$BATS_TEST_TMPDIR/cc"
  "$REAL_PYTHON" -I - "$BATS_TEST_TMPDIR/cc" "$MERGE_DUMP" <<'PY'
import collections, sys
merges, hunk = [], False
for line in open(sys.argv[1]).read().split("\n"):
    if line.startswith("commit "):
        merges.append((len(line.split()) - 2, collections.Counter())); hunk = False
    elif line.startswith("diff "):
        hunk = False
    elif line.startswith("@@"):
        hunk = True
    elif hunk and line.startswith("+" * merges[-1][0]):
        merges[-1][1][line[merges[-1][0]:]] += 1
assert len(merges) == 20 and sum(sum(c.values()) for _, c in merges) > 100
for i, (_, want) in enumerate(merges, 1):
    got = collections.Counter(x[1:] for x in open("%s.%d" % (sys.argv[2], i)).read().split("\n") if x.startswith("+"))
    assert not want - got, (i, want - got)
PY
}

@test "merge text: end to end, the real gitleaks: what only a merge holds is refused; a merge of binary files passes" {
  e2e_gitleaks
  conflict_open; printf 'res\0olved\n' > c.bin; printf 'n\0ew\n' > n.bin; merge_commit
  passed
  merge_open; printf 'x\0y token=%s\n' "$TOKEN_FAKE" > new.bin; merge_commit
  secret_refused
  conflict_open 3; printf 'main\nx\0y\ntoken=%s\0z\n' "$TOKEN_FAKE" > c.bin; merge_commit
  secret_refused
  merge_open; echo '*.lock -diff' > .git/info/attributes; echo "token=$TOKEN_FAKE" > p.lock; merge_commit
  secret_refused
}

# --- a go.sum checksum line is not a key ----------------------------------------------------------
# The repository scans itself, so no whole checksum line and nothing shaped like a key is written
# here: every one is put together from parts while the test runs.

# gs_parts: the published checksum lines of one module: MOD, VER, SUM (the module's files) and
# GMSUM (its go.mod).
gs_parts() {
  MOD='github.com''/aws/aws-sdk-go-v2/'"credentials"
  VER=v1.17.27
  SUM='2raNba6gr2IfA0eqqiP2Xi''Q0UVOpGPgDSi0I9iAP+UI='
  GMSUM='gniiwbGahQByxan6YjQUMc''W4Aov6bLC3m+evgcoN4r4='
}
# gs_line [PATH] [VERSION] [VALUE]: a checksum line, the published one by default.
gs_line() { printf '%s %s h1:%s' "${1:-$MOD}" "${2:-$VER}" "${3:-$SUM}"; }
# gs_made SEED: a made-up 32-byte value in base64. gs_id SEED: a made-up cloud access key id.
gs_made() { "$REAL_PYTHON" -I -c 'import base64, hashlib, sys; print(base64.b64encode(hashlib.sha256(sys.argv[1].encode()).digest()).decode())' "$1"; }
gs_id() { "$REAL_PYTHON" -I -c 'import base64, hashlib, sys; print("AK" + "IA" + base64.b32encode(hashlib.sha256(sys.argv[1].encode()).digest()).decode()[:16])' "$1"; }
# gs_in FILE LINE...: write the lines to FILE and stage it.
gs_in() {
  local f=$1
  shift
  mkdir -p -- "$(dirname -- "$f")"
  printf '%s\n' "$@" >> "$f"
  git add -- "$f"
}
# gs_dumps: push through the stub, which passes, and keep what each of the two scans was given.
gs_dumps() {
  export GL_DUMPS="$BATS_TEST_TMPDIR/dump$RANDOM"
  gate "$(line_new)"
  [ "$status" -eq 0 ]
  [ -f "$GL_DUMPS.1" ]
  [ -f "$GL_DUMPS.2" ]
}
# gs_whole TEXT: both scans were given TEXT unbroken.
gs_whole() {
  grep -qF -- "$1" "$GL_DUMPS.1"
  grep -qF -- "$1" "$GL_DUMPS.2"
}
# gs_broken PATH VERSION VALUE: in both scans only "h1:" is missing: "PATH VERSION", then VALUE (the
# first scan has an empty line between any two lines).
gs_broken() {
  none -qF -- "$1 $2 h1:" "$GL_DUMPS.1"
  none -qF -- "$1 $2 h1:" "$GL_DUMPS.2"
  [ "$(grep -xF -A2 -- "$1 $2" "$GL_DUMPS.1" | sed -n 3p)" = "$3" ]
  [ "$(grep -xF -A1 -- "$1 $2" "$GL_DUMPS.2" | sed -n 2p)" = "$3" ]
}
# gs_function: the gate's own gosum, to give it a hand-made log: some headers git never writes with
# the gate's options, and the dropped lines never reach a scan either way.
gs_function() {
  eval "$(sed -n '/^gosum() {/,/^}/p' "$REPO/push-gate/push-gate.sh")"
  LINE_MAX=20000
}

@test "go.sum: the step breaks a line only under matching headers, and only an added line" {
  gs_parts; gs_function
  local l b h='+++ b/go.sum' d='diff --git a/go.sum b/go.sum' in=() want=()
  l=$(gs_line); b="$MOD $VER"
  same() { local x; for x; do in+=("$x"); want+=("$x"); done; }
  broken() { in+=("$1$l"); want+=("$1$b" "$1$SUM"); }
  same 'commit 0a' "$d" '--- a/go.sum' "$h" '@@ -0,0 +1,3 @@'
  broken +
  same '+++ b/other'   # content, not a header: the file is still go.sum
  broken +
  same "-$l" " $l"
  same 'commit 0b' "+$l"                             # a new commit forgets the file
  same "$d" "$h" '@@ -0,0 +1 @@'
  same 'diff --git a/x b/x' '+++ b/x' '@@ -0,0 +1 @@' "+$l"
  same "$d" "$h" '@@ -0,0 +1 @@'
  same 'diff --git a/y b/y' "+$l"                    # so does a new diff
  same 'diff --git a/x b/x' "$h" '@@ -0,0 +1 @@' "+$l"   # the two headers disagree
  same 'diff --cc x' "$h" '@@@ -1 -1 +1 @@@' "++$l"
  same 'diff --cc go.sum' "$h" '@@@ -1 -1 +1 @@@'
  broken ' +'
  broken '+ '
  broken '++'
  same "- $l" " -$l" "-+$l" "+-$l" "  $l"
  same 'diff --git a/a b/go.sum b/a b/go.sum' $'+++ b/a b/go.sum\t' '@@ -0,0 +1 @@'
  broken +
  # the header lines between the two say what the file is: a symlink's target is no checksum line
  same "$d" 'new file mode 100644' 'index 0a..0b' "$h" '@@ -0,0 +1 @@'
  broken +
  same "$d" 'index 0a..0b 100644' "$h" '@@ -0,0 +1 @@'
  broken +
  same "$d" 'new file mode 120000' 'index 0a..0b' "$h" '@@ -0,0 +1 @@' "+$l"
  same "$d" 'index 0a..0b 120000' "$h" '@@ -0,0 +1 @@' "+$l"
  same 'diff --cc go.sum' 'index 0a,0b..0c' 'mode 100644,100644..120000' "$h" '@@@ -1 -1 +1 @@@' "++$l"
  same "$d" 'index 0a..0b 100644' "$h" '@@ -0,0 +1 @@'   # and only that file
  broken +
  # the last line counts the ones before it, so an output cut short shows
  [ "$(printf '%s\n' "${in[@]}" | gosum)" = "$(printf '%s\n' "${want[@]}" "commit ${#want[@]}")" ]
}

@test "go.sum: a line that is not exactly a checksum line is not broken" {
  gs_parts; gs_function
  local head=('commit 0a' 'diff --git a/go.sum b/go.sum' '+++ b/go.sum' '@@ -0,0 +1 @@') bad=() s43=${SUM%?}
  bad+=("$(gs_line) x" "$(gs_line)x" "$(gs_line)="            # something after it
    " $(gs_line)" "x $(gs_line)"                              # something before it
    "$MOD  $VER h1:$SUM" "$MOD $VER  h1:$SUM" "$MOD"$'\t'"$VER h1:$SUM"
    "$(gs_line)"$'\r' "$MOD h1:$SUM" "$MOD $VER $SUM" "$MOD $VER h2:$SUM" "$MOD $VER H1:$SUM"
    "$(gs_line '' '' "${s43}A")"                              # no final =
    "$(gs_line '' '' "${SUM:1}")" "$(gs_line '' '' "A$SUM")"  # a character short, one too many
    "$(gs_line '' '' "-${SUM:1}")" "$(gs_line '' '' "_${SUM:1}")"   # not base64
    "$(gs_line '' '' "${SUM:0:42}B=")" "$(gs_line '' '' "${SUM:0:42}/=")"   # 32 bytes can't end so
    "$(gs_line "${MOD}@x")" "$(gs_line "${MOD}:x")" "$(gs_line "github.com/a+b/x")"
    "$(gs_line "githubcom/aws/credentials")" "$(gs_line "example/a.b")"   # no dot in the first part
    "$(gs_line "github.com//x")" "$(gs_line "github.com/x/")" "$(gs_line "/github.com/x")"
    "$(gs_line '' 1.17.27)" "$(gs_line '' v1.17)" "$(gs_line '' v1.17.27.1)" "$(gs_line '' v1.x.0)"
    "$(gs_line '' "$VER-")" "$(gs_line '' "$VER+")" "$(gs_line '' "$VER-a_b")" "$(gs_line '' "$VER/go.mod")"
    "$(gs_line '' "$VER/go.mod" "$GMSUM")")
  local in
  in=$(printf '%s\n' "${head[@]}"; printf '+%s\n' "${bad[@]}")
  [ "$(printf '%s\n' "$in" | gosum)" = "$in"$'\n'"commit $((${#head[@]} + ${#bad[@]}))" ]
}

@test "go.sum: the published lines of a module pass, and only h1: is missing from what gitleaks is given" {
  gs_parts; sandbox
  gs_in go.sum "$(gs_line)" "$(gs_line '' "$VER/go.mod" "$GMSUM")"
  git commit -qm sum
  gs_dumps
  gs_broken "$MOD" "$VER" "$SUM"
  gs_whole "$(gs_line '' "$VER/go.mod" "$GMSUM")"
}

@test "go.sum: a good line is broken in any folder, with any module version, with or without a final newline" {
  gs_parts; sandbox
  local f n=0 vers=(v0.0.0-20191109021931-daa7c04131f5 v2.0.0+incompatible v1.2.3-rc.1+meta.2 v10.20.30)
  for f in sub/go.sum 'a b/go.sum' 'x b/go.sum' 'é/go.sum' 'deep/er/go.sum'; do
    n=$((n + 1)); gs_in "$f" "$(gs_line "example.com/m$n/A_b-c~d")"
  done
  for f in "${vers[@]}"; do gs_in go.sum "$(gs_line gopkg.in "$f")"; done
  printf '%s' "$(gs_line example.org/last)" > end.sum; mkdir last; mv end.sum last/go.sum; git add last
  git commit -qm sums
  gs_dumps
  for f in 1 2 3 4 5; do gs_broken "example.com/m$f/A_b-c~d" "$VER" "$SUM"; done
  for f in "${vers[@]}"; do gs_broken gopkg.in "$f" "$SUM"; done
  gs_broken example.org/last "$VER" "$SUM"
}

@test "go.sum: a line over 20,000 bytes in go.sum still refuses the push" {
  gs_parts; sandbox
  # the line is over the limit, neither of the two lines it would be broken into is
  gs_in go.sum "$(gs_line "example.com/$(printf 'a%.0s' {1..19948})")"
  git commit -qm long
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"a line over 20,000 bytes"* ]]
}

@test "go.sum: the same line in a file of any other name is given to gitleaks whole" {
  gs_parts; sandbox
  local f n=0 names=(not-go.sum xgo.sum go.summer GO.SUM Go.sum go.sum.bak 'go.sum ' 'd/go.sum/x' 'go.sum x'
    go.mod vendor.go.sum $'t\tb/go.sum' $'n\nl/go.sum' $'go.sum\t' $'go.sum\n' 'q"q/go.sum' 'b\s/go.sum' 'go_sum' 'x/go.sum2')
  for f in "${names[@]}"; do n=$((n + 1)); gs_in "$f" "$(gs_line "example.com/o$n")"; done
  git commit -qm others
  gs_dumps
  for ((f = 1; f <= n; f++)); do gs_whole "$(gs_line "example.com/o$f")"; done
}

@test "go.sum: text that looks like a diff header names no file (commit message, file content, tag)" {
  gs_parts; sandbox
  local fake
  fake=$'diff --git a/go.sum b/go.sum\n--- a/go.sum\n+++ b/go.sum\n@@ -0,0 +1 @@'
  gs_in notes.txt '++ b/go.sum' '@@ -0,0 +1 @@' "$(gs_line example.com/in-file)" 'diff --git a/go.sum b/go.sum' \
    '+++ b/go.sum' "+$(gs_line example.com/plus)"
  git commit -qm "notes
$fake
+$(gs_line example.com/in-message)
commit 0123
$(gs_line example.com/bare)"
  git tag -a v1 -m "$fake
+$(gs_line example.com/in-tag)"
  export GL_DUMPS="$BATS_TEST_TMPDIR/dump"
  gate "refs/tags/v1 $(git rev-parse v1) refs/tags/v1 $Z"
  [ "$status" -eq 0 ]
  local p
  for p in in-file plus in-message bare in-tag; do gs_whole "$(gs_line "example.com/$p")"; done
}

@test "go.sum: the file named after go.sum in the same commit is another file" {
  gs_parts; sandbox
  gs_in go.sum "$(gs_line example.com/real)"
  gs_in z.txt "$(gs_line example.com/after)"
  git commit -qm two
  gs_dumps
  gs_broken example.com/real "$VER" "$SUM"
  gs_whole "$(gs_line example.com/after)"
}

@test "go.sum: a line a merge adds is broken in go.sum and whole elsewhere" {
  gs_parts; sandbox
  git checkout -q -b side; commit s.txt side; git checkout -q main; commit m.txt main
  git merge -q --no-commit side >/dev/null
  gs_in go.sum "$(gs_line example.com/merged)"
  gs_in not-go.sum "$(gs_line example.com/other)"
  git commit -qm merge
  gs_dumps
  gs_broken example.com/merged "$VER" "$SUM"
  gs_whole "$(gs_line example.com/other)"
}

@test "go.sum: no git setting of the repository makes another file count as go.sum" {
  gs_parts; sandbox
  git config diff.noprefix true; git config diff.mnemonicPrefix true; git config diff.renames true
  git config diff.srcPrefix 'go.sum/'; git config diff.dstPrefix 'x/go.sum b/'
  gs_in go.sum "$(gs_line example.com/real)"
  gs_in z.txt "$(gs_line example.com/other)"
  gs_in b/go.summer "$(gs_line example.com/more)"
  git commit -qm one
  git mv go.sum moved.txt; gs_in moved.txt "$(gs_line example.com/renamed)"; git commit -qm two
  gs_dumps
  # broken as first added, to go.sum; whole where the second commit adds it again, as moved.txt
  grep -qxF -- "example.com/real $VER" "$GL_DUMPS.2"
  gs_whole "$(gs_line example.com/real)"
  gs_whole "$(gs_line example.com/other)"
  gs_whole "$(gs_line example.com/more)"
  gs_whole "$(gs_line example.com/renamed)"
}

@test "go.sum: a key with a known form in a good line reaches gitleaks" {
  gs_parts; sandbox
  local id a val
  id=$(gs_id one); a=$(gs_made a); val="${a:0:11}+$id+${a:0:9}A="
  gs_in go.sum "$(gs_line "example.com/$id/x")" "$(gs_line example.com/v "v1.0.0-$id")" "$(gs_line example.com/s '' "$val")"
  git commit -qm ids
  gs_dumps
  gs_broken "example.com/$id/x" "$VER" "$SUM"
  gs_broken example.com/v "v1.0.0-$id" "$SUM"
  gs_broken example.com/s "$VER" "$val"
  gs_in go.sum "$(gs_line "example.com/$TOKEN_FAKE")"; git commit -qm token
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
}

@test "go.sum: the lines round a good line are given to gitleaks as they are" {
  gs_parts; sandbox
  local v before after
  v=$(gs_made around); before="api_""key = ${v:0:32}"; after="secret_""token: ${v:3:32}"
  gs_in go.sum "$before" "$(gs_line)" "$after"
  git commit -qm around
  gs_dumps
  gs_whole "$before"
  gs_whole "$after"
  gs_broken "$MOD" "$VER" "$SUM"
}

@test "go.sum: a good line beside a secret in another file, or a token alone in go.sum, is refused" {
  gs_parts; sandbox
  gs_in go.sum "$(gs_line)"; gs_in z.txt "token=$TOKEN_FAKE"; git commit -qm one
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
  none -q "$TOKEN_FAKE" <<<"$output"
  sandbox; gs_in go.sum "$TOKEN_FAKE"; git commit -qm two
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gitleaks: a secret"* ]]
}

@test "go.sum: a denylist term in a good line is refused" {
  gs_parts; sandbox
  gs_in go.sum "$(gs_line "example.com/$TERM_FAKE/mod")"; git commit -qm term
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"denylist:"*"go.sum"* ]]
  none -qi "$TERM_FAKE" <<<"$output"
}

@test "go.sum: the step failing refuses the push" {
  gs_parts; sandbox
  gs_in go.sum "$(gs_line)"; git commit -qm sum
  PG_FAULT=awk-gosum-rc gate "$(line_new)"
  [ "$status" -eq 1 ]
  [[ $output == *"gate error"*"go.sum step"* ]]
}

@test "go.sum: the step's output cut short refuses the push, even when awk reports no error (a full disk)" {
  gs_parts; sandbox
  gs_in go.sum "$(gs_line)"; gs_in z.txt "token=$TOKEN_FAKE"; git commit -qm sum
  local f
  for f in empty cut hole header; do
    echo "# $f" >&2
    PG_FAULT=awk-gosum-$f gate "$(line_new)"
    [ "$status" -eq 1 ]
    [[ $output == *"gate error"*"go.sum step"* ]]
  done
}

@test "go.sum: a symlink named go.sum is given to gitleaks whole" {
  gs_parts; sandbox
  ln -s "$(gs_line example.com/link)" go.sum; mkdir d; ln -s x d/go.sum; git add go.sum d; git commit -qm link
  ln -sfn "$(gs_line example.com/again)" d/go.sum; git add d; git commit -qm changed
  gs_dumps
  gs_whole "$(gs_line example.com/link)"
  gs_whole "$(gs_line example.com/again)"
}

@test "go.sum: a merge of two symlinks named go.sum is given to gitleaks whole, though git log --cc prints no mode" {
  gs_parts; sandbox
  ln -s base go.sum; git add go.sum; git commit -qm base
  git checkout -q -b side; ln -sfn side go.sum; git add go.sum; git commit -qm side
  git checkout -q main; ln -sfn main go.sum; git add go.sum; git commit -qm main
  git merge -q side >/dev/null 2>&1 || true
  ln -sfn "$(gs_line example.com/both)" go.sum; git add go.sum; git commit -qm merge
  [ -L go.sum ]
  [ "$(git rev-list --parents -1 HEAD | wc -w)" -eq 3 ]
  # the --cc section can't tell the link from a file; the section with what the merge adds can
  gs_dumps
  gs_whole "$(gs_line example.com/both)"
}

# The same cases against the real gitleaks.

# gs_push STATUS: push what is staged in the sandbox through the gate; it must end with STATUS.
gs_push() {
  git commit -qm case
  gate "$(line_new)"
  echo "# status $status, wanted $1" >&2
  [ "$status" -eq "$1" ]
  ((!$1)) || [[ $output == *"gitleaks: a secret"* ]]
}
# gs_refused FILE LINE: a fresh repository with LINE in FILE is refused.
gs_refused() { sandbox; gs_in "$1" "$2"; gs_push 1; }

@test "go.sum: end to end, the real gitleaks: the published lines pass; anything added, or another file, is refused" {
  e2e_gitleaks; gs_parts
  local f
  sandbox; gs_in go.sum "$(gs_line)" "$(gs_line '' "$VER/go.mod" "$GMSUM")"; gs_in 'a b/go.sum' "$(gs_line)"; gs_push 0
  gs_refused go.sum "$(gs_line) x"
  gs_refused go.sum "x $(gs_line)"
  for f in creds.txt not-go.sum go.sum/x GO.SUM 'go.sum ' $'t\tb/go.sum' $'n\nl/go.sum' 'q"q/go.sum' 'b\s/go.sum'; do
    echo "# $f" >&2
    gs_refused "$f" "$(gs_line)"
  done
}

@test "go.sum: end to end, the real gitleaks: each shape that is not a checksum line is refused" {
  e2e_gitleaks; gs_parts
  local l
  for l in "$MOD  $VER h1:$SUM" "$(gs_line)"$'\r' "$MOD h1:$SUM" "$MOD $VER h2:$SUM" \
    "$(gs_line '' '' "${SUM:0:42}B=")" "$(gs_line '' '' "${SUM%?}A")" "$(gs_line '' '' "A$SUM")" \
    "$(gs_line "githubcom/x/${MOD##*/}")" "$(gs_line "github.com//${MOD##*/}")" "$(gs_line '' 1.17.27)"; do
    echo "# $l" >&2
    gs_refused go.sum "$l"
  done
}

@test "go.sum: end to end, the real gitleaks: header look-alikes, a merge and git settings" {
  e2e_gitleaks; gs_parts
  local fake
  fake=$'diff --git a/go.sum b/go.sum\n+++ b/go.sum\n@@ -0,0 +1 @@'
  gs_refused notes.txt "++ b/go.sum"$'\n'"@@ -0,0 +1 @@"$'\n'"$(gs_line)"
  sandbox; git commit -q --allow-empty -m "m
$fake
+$(gs_line)"
  gate "$(line_new)"
  [ "$status" -eq 1 ]
  sandbox; git config diff.dstPrefix 'x/go.sum b/'; git config diff.noprefix true; gs_in z.txt "$(gs_line)"; gs_push 1
  sandbox; ln -s "$(gs_line)" go.sum; git add go.sum; gs_push 1
  sandbox; ln -s base go.sum; git add go.sum; git commit -qm base
  git checkout -q -b side; ln -sfn side go.sum; git commit -qam side
  git checkout -q main; ln -sfn main go.sum; git commit -qam main
  git merge -q --no-commit side >/dev/null 2>&1 || true
  ln -sfn "$(gs_line)" go.sum; git add go.sum; gs_push 1
  sandbox; git checkout -q -b side; commit s.txt side; git checkout -q main; commit m.txt main
  git merge -q --no-commit side >/dev/null; gs_in go.sum "$(gs_line)"; gs_push 0
  sandbox; git checkout -q -b side; commit s.txt side; git checkout -q main; commit m.txt main
  git merge -q --no-commit side >/dev/null; gs_in not-go.sum "$(gs_line)"; gs_push 1
}

@test "go.sum: end to end, the real gitleaks: a known-form key, a generic key or a secret elsewhere is refused" {
  e2e_gitleaks; gs_parts
  local id a v
  id=$(gs_id two); a=$(gs_made b); v=$(gs_made around)
  gs_refused go.sum "$(gs_line "example.com/$id/x")"
  gs_refused go.sum "$(gs_line '' "v1.0.0-$id")"
  gs_refused go.sum "$(gs_line '' '' "${a:0:11}+$id+${a:0:9}A=")"
  gs_refused go.sum "api_""key = ${v:0:32}"$'\n'"$(gs_line)"
  gs_refused go.sum "$(gs_line)"$'\n'"api_""key = ${v:0:32}"
  sandbox; gs_in go.sum "$(gs_line)"; gs_in z.txt "token=$TOKEN_FAKE"; gs_push 1
}

@test "go.sum: end to end, the real gitleaks: 100 made-up good lines in a row pass" {
  e2e_gitleaks
  sandbox
  "$REAL_PYTHON" -I -c '
import base64, hashlib
names = ["credentials", "secretsmanager", "apikey", "token", "auth", "keyring", "api", "key"]
for i in range(100):
    v = base64.b64encode(hashlib.sha256(b"gosum %d" % i).digest()).decode()
    if i % 4 == 0: v = v[:39] + "keyA="
    if i % 4 == 1: v = v[:39] + "apiA="
    print("example.com/m%d/%s v1.%d.0 %s:%s" % (i, names[i % len(names)], i, "h" + "1", v))
' > go.sum
  [ "$(wc -l < go.sum)" -eq 100 ]
  git add go.sum
  gs_push 0
}
