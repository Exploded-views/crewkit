#!/usr/bin/env bash
# push-gate.sh: the host-wide pre-push gate. Refuses a push whose new commits or pushed tree
# hold a private denylist term or a secret.
#
#   push-gate.sh hook REMOTE URL     the gate itself; git's pre-push lines on stdin
#                                    ("<local-ref> <local-sha> <remote-ref> <remote-sha>")
#   push-gate.sh install [--global-hooks | --repo-hooks-only] [--yes]
#                                    copy the gate to ~/.local/share/crewkit/gate. --global-hooks
#                                    also points the global core.hooksPath at its dispatcher
#                                    (git then skips every repository's own hooks); without it
#                                    install refuses to set that. --repo-hooks-only copies the
#                                    gate and never reads or writes the global core.hooksPath
#                                    (then: push-gate.sh shim REPO --yes in each repository).
#                                    Dry run without --yes
#   push-gate.sh status --json       {"installed":bool,"denylist":bool}
#   push-gate.sh --doctor            every check, one line each: <check-id> <ok|FAIL> <detail>
#   push-gate.sh gate-check [REPO]   the checks that decide whether pushes from REPO are gated
#   push-gate.sh shim REPO [--yes]   for a repo with its own core.hooksPath (husky, lefthook),
#                                    which bypasses the global dispatcher: add the one-line shim
#                                    to its pre-push, chaining any pre-push already there
#   push-gate.sh doctor-watch        --doctor, for a schedule: when the set of FAIL checks changes,
#                                    one pointer line (check ids only) to push_gate.notify_command
#   push-gate.sh schedule [--yes]    run the installed gate's doctor-watch hourly: a launchd agent
#                                    (macOS) or a systemd user timer (Linux)
#   push-gate.sh record full [--part K/N] -- COMMAND [ARG...]
#                                    run COMMAND on a private clean clone of HEAD and, when it
#                                    passes, write a local record for HEAD's tree (record.sh)
#   push-gate.sh record-status       "full yes" or "full no" for HEAD's tree, and its parts
#   push-gate.sh record-check URL REF SHA
#                                    the record reader alone, for another push script
#
# Settings (docs/settings.md), user-only, so no repository or environment can redirect them:
# push_gate.denylist, push_gate.exempt, push_gate.gitleaks, push_gate.log, push_gate.root,
# push_gate.vendored (the owner's pins for vendored public test vectors: the one thing that
# leaves files out of the gitleaks scans, and only a file whose bytes match its SOURCE's sha256),
# push_gate.records and push_gate.record_rules (local run records: a push that starts CI should
# already be green here; the rules say which pushes need a record).
#
# The hook fails closed: no gitleaks, a gitleaks that isn't the verified install, a missing,
# empty or invalid denylist, and any git or grep error all refuse the push. An empty result
# counts as clean only when the command that made it succeeded (docs/push-gate.md lists each
# place). The exempt file's regex lines skip the denylist (not gitleaks) for matching push
# URLs; a "skip-all <regex>" line skips every check. Output names commits, paths and counts,
# never the matched text. Each hook run appends one line to the log; a log failure never blocks.
# A push to a local path publishes nothing and isn't gated, unless it is on a mount or in a
# synced folder (local_unpublished), or git config may deliver it elsewhere (push_redirected);
# PUSH_GATE_LOCAL=1 gates every one (tests).
#
# Exit (docs/exit-codes.md): hook 0 = pass, 1 = blocked; install 0 = done or dry run,
# 1 = refused, 78 = an owner step first; --doctor, gate-check and doctor-watch 0 = healthy,
# 1 = a FAIL, 2 = their own error; schedule 0 = done or dry run, 1 = failed, 78 = install the
# gate first; record 0 = written, 1 = no record, or a part that could not be joined; record-status 0 = the full record is there,
# 1 = not; record-check 0 = nothing asked or there, 1 = not; 64 = usage.
set -uo pipefail
# git reads these too: GIT_DIFF_OPTS adds context lines whatever -U0 says, and the others clash with
# --literal-pathspecs.
unset GIT_DIFF_OPTS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS
unset TMOUT   # bash's time limit for "read": a tiny one ends a loop early, as if its input were empty
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)   # not -P: a test tree of symlinks works
root=${here%/*}
# shellcheck source=SCRIPTDIR/../lib/settings.sh
source "$root/lib/settings.sh"
# shellcheck source=SCRIPTDIR/record.sh
source "$here/record.sh"
GATE_DIR=$HOME/.local/share/crewkit/gate
home_p=''   # tilde's cache: never taken from the environment
SHIM_MARK='# crewkit push-gate shim'
# One line: says why and refuses when the gate's installed copy is gone, else runs the gate.
SHIM_LINE="[ -r \"\$HOME/.local/share/crewkit/gate/push-gate/shim.sh\" ] || { echo \"push-gate shim: the gate isn't installed at ~/.local/share/crewkit/gate (push-gate.sh install --yes); refusing the push\" >&2; exit 1; }; . \"\$HOME/.local/share/crewkit/gate/push-gate/shim.sh\"  $SHIM_MARK"
SHELL_SHEBANG='^#!(/usr/bin/env )?(/bin/)?(sh|bash|dash|zsh)([[:space:]]|$)'

# setting KEY DEFAULT: a user-only setting, with a leading ~/ meaning $HOME.
setting() {
  local v
  v=$(crew_setting "$1" "$2") || return 1
  # shellcheck disable=SC2088  # a literal ~/ in the value
  [[ $v == '~/'* ]] && v=$HOME/${v#'~/'}
  printf '%s\n' "$v"
}
# tilde PATH: PATH with $HOME shown as ~ (also $HOME with its symlinks resolved, as git prints a
# worktree's path); outside $HOME, only its last part.
# shellcheck disable=SC2088  # printed for people, not expanded
tilde() {
  [[ -n ${home_p:-} ]] || home_p=$(cd "$HOME" 2>/dev/null && pwd -P) || home_p=$HOME
  case $1 in
    "$HOME"/*) printf '~/%s\n' "${1#"$HOME"/}" ;;
    "$home_p"/*) printf '~/%s\n' "${1#"$home_p"/}" ;;
    *) printf '(outside ~)/%s\n' "${1##*/}" ;;
  esac
}
sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

load_settings() {
  denylist=$(setting push_gate.denylist "$HOME/.config/crewkit/denylist.txt") &&
    exempt=$(setting push_gate.exempt "$HOME/.config/crewkit/push-gate-exempt") &&
    gitleaks=$(setting push_gate.gitleaks "$HOME/.local/share/crewkit/gitleaks/gitleaks") &&
    log=$(setting push_gate.log "$HOME/.local/state/crewkit/push-gate.log") &&
    scan_root=$(setting push_gate.root "") &&
    vendored=$(setting push_gate.vendored "$HOME/.config/crewkit/push-gate-vendored") &&
    notify=$(setting push_gate.notify_command "") &&
    records=$(setting push_gate.records "$HOME/.local/state/crewkit/gate-records") &&
    record_rules=$(setting push_gate.record_rules "$HOME/.config/crewkit/push-gate-records") &&
    # a relative one would be read from the repository the gate runs in
    [[ $records == /* && $record_rules == /* ]]
}

# vendored_load: reads the owner's vendored file into the parallel arrays vd_dir, vd_pin and vd_re
# (one entry per line: <dir> <sha256 of dir's SOURCE> <url-regex>). Returns 0 when the file is
# missing (vd_present 0: nothing is relaxed) or valid. Returns 1 with vd_problem set when it can't
# be read or a line is invalid: a reason naming the line number, never the line's text.
vendored_load() {
  vd_dir=() vd_pin=() vd_re=() vd_problem='' vd_present=0
  [[ -e $vendored || -L $vendored ]] || return 0
  vd_present=1
  local text line n=0 d p r tab=$'\t' blank rec
  { [[ -f $vendored ]] && text=$(cat "$vendored" 2>/dev/null); } || { vd_problem="it can't be read"; return 1; }
  blank="^[ $tab]*(#|\$)"
  rec="^[ $tab]*([^ $tab]+)[ $tab]+([^ $tab]+)[ $tab]+([^ $tab].*)\$"
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    [[ $line =~ $blank ]] && continue
    [[ $line != *$'\r'* && $line =~ $rec ]] || { vd_problem="line $n is not '<dir> <sha256> <url-regex>'"; return 1; }
    d=${BASH_REMATCH[1]} p=${BASH_REMATCH[2]} r=${BASH_REMATCH[3]}
    while [[ $r == *' ' || $r == *"$tab" ]]; do r=${r%?}; done
    # a relative directory: a trailing /, no leading /, no //, no . or .. component, no backslash
    [[ $d == */ && $d != /* && $d != *//* && $d != *$'\\'* && /$d != */./* && /$d != */../* ]] ||
      { vd_problem="line $n has a directory that isn't a clean relative path ending in /"; return 1; }
    [[ $p =~ ^[0-9a-f]{64}$ ]] || { vd_problem="line $n has a pin that isn't 64 lowercase hex"; return 1; }
    grep -Eq -e "$r" </dev/null 2>/dev/null
    (($? == 2)) && { vd_problem="line $n has an invalid URL pattern"; return 1; }
    vd_dir+=("$d") vd_pin+=("$p") vd_re+=("$r")
  done <<<"$text"
  return 0
}

# blob_sum ID: sets bsum to the sha256 of the blob's bytes, cached by blob id. 1 when git or the
# hash fails.
blob_sum() {
  local v=vbs_$1 s
  if [[ -n ${!v:-} ]]; then bsum=${!v}; return 0; fi
  s=$(g cat-file blob "$1" | sha256 /dev/stdin) || return 1
  [[ $s =~ ^[0-9a-f]{64}$ ]] || return 1
  printf -v "$v" '%s' "$s"
  bsum=$s
}

# source_check ID: the strict reading of a SOURCE blob: "OK" then one "F <sha256> <path>" per
# listed file, or "ERR <reason>" (a reason never holds the file's text). Exactly one each of url=,
# commit= and licence= (non-empty), one or more "<64 lowercase hex><2 spaces><path>" lines, empty
# lines allowed, nothing else. A path is relative to the directory, has no space, no empty, . or
# .. component, isn't SOURCE and appears once.
source_check() {
  # No early exit: awk reads to the end, or git dies of SIGPIPE on a large SOURCE. The first
  # reason is kept and the later lines skipped.
  g cat-file blob "$1" | LC_ALL=C awk '
    function bad(r) { if (why == "") why = r }
    why != "" { next }
    /\r/ { bad("a carriage return on line " NR); next }
    $0 == "" { next }
    /^url=./ { u++; next }
    /^commit=./ { c++; next }
    /^licence=./ { l++; next }
    {
      if (length($0) < 67 || substr($0, 1, 64) !~ /^[0-9a-f]+$/ || substr($0, 65, 2) != "  ") bad("an unrecognised line " NR)
      p = substr($0, 67)
      if (p ~ /[[:space:]]/ || p == "SOURCE") bad("a bad path on line " NR)
      n = split(p, a, "/")
      for (i = 1; i <= n; i++) if (a[i] == "" || a[i] == "." || a[i] == "..") bad("a bad path on line " NR)
      if (p in seen) bad("a path listed twice, line " NR)
      seen[p] = 1; f[++nf] = substr($0, 1, 64) " " p
    }
    END {
      if (why != "") { print "ERR " why; exit }
      if (u != 1 || c != 1 || l != 1) { print "ERR url=, commit= and licence= must each appear exactly once"; exit }
      if (nf == 0) { print "ERR no file is listed"; exit }
      print "OK"
      for (i = 1; i <= nf; i++) print "F " f[i]
    }'
}

# denylist_problem: why the denylist can't gate (empty output when it can). PATS gets its patterns.
denylist_problem() {
  [[ -r $denylist ]] || { echo "no denylist at $(tilde "$denylist")"; return; }
  grep -Ev '^[[:space:]]*(#|$)' "$denylist" > "$pats"; local rc=$?
  ((rc <= 1)) || { echo "the denylist at $(tilde "$denylist") can't be read"; return; }
  [[ -s $pats ]] || { echo "the denylist at $(tilde "$denylist") has no patterns"; return; }
  # grep exits 2 on an invalid pattern and prints nothing, which would read as "no hits"
  grep -Eq -f "$pats" </dev/null 2>/dev/null
  (($? == 2)) && echo "the denylist at $(tilde "$denylist") has an invalid pattern"
}

# gitleaks_problem [RECORD]: why gitleaks can't be trusted (empty when it can): it must be the
# binary install.sh verified against pins/gitleaks.env, whose sha256 sits beside it. A sidecar
# can be rewritten along with its binary, and push_gate.gitleaks can name any binary with any
# sidecar, so with RECORD (the gate's own copy of that sha256, written by push-gate.sh install)
# the binary must match that too.
gitleaks_problem() {
  [[ -x $gitleaks ]] || { echo "no gitleaks at $(tilde "$gitleaks") (install.sh --only gitleaks)"; return; }
  [[ -r $gitleaks.sha256 ]] || { echo "gitleaks at $(tilde "$gitleaks") has no recorded sha256 (install.sh --only gitleaks)"; return; }
  local want got
  want=$(head -c 64 "$gitleaks.sha256") got=$(sha256 "$gitleaks")
  [[ $want =~ ^[0-9a-f]{64}$ && $got == "$want" ]] ||
    { echo "gitleaks at $(tilde "$gitleaks") is not the verified install (sha256 differs; install.sh --only gitleaks)"; return; }
  [[ -z ${1:-} || $(head -c 64 "$1" 2>/dev/null) == "$got" ]] ||
    echo "gitleaks at $(tilde "$gitleaks") is not the one the gate recorded at install (push-gate.sh install again after install.sh --only gitleaks)"
}

# Diffs as git stores them: --text, so a binary or "-diff" attribute can't turn a diff into
# "Binary files differ" (a merge's --cc diff still does: merges reads what it adds); no textconv
# filter and no external diff, which a repository's config or attributes choose and could make
# print nothing.
NODIFF=(--text --no-textconv --no-ext-diff)

# g: git for the scans. A repository's own refs and config can change what git prints; here they
# can't: no replace refs (a clean commit swapped in for the pushed one) and no grafts, UTF-8
# output whatever i18n.logOutputEncoding says, paths unescaped (core.quotePath would hide a
# non-ASCII term), a root commit's diff shown, and the keys that reshape a diff, a log or git
# grep's output pinned to git's defaults.
PINS=(advice.graftFileDeprecated=false i18n.logOutputEncoding=UTF-8 core.quotePath=false
  core.precomposeUnicode=false log.showRoot=true log.showSignature=false diff.noprefix=false diff.mnemonicPrefix=false diff.srcPrefix=a/ diff.dstPrefix=b/
  diff.renames=false diff.relative=false diff.submodule=short color.ui=never grep.patternType=extended
  grep.fullName=false grep.column=false grep.lineNumber=false)
g() {
  local a=() p
  for p in "${PINS[@]}"; do a+=(-c "$p"); done
  GIT_GRAFT_FILE=/dev/null git --no-replace-objects "${a[@]}" "$@"
}

# config_set KEY: false only when git says KEY isn't set (status 1). Set, to an empty value or
# none at all included, is true, and so is any error: doubt. git config, unlike the push, reads
# only the file GIT_CONFIG names, so that is unset.
config_set() {
  (unset GIT_CONFIG; git config --get "$1" >/dev/null 2>&1)
  (($? != 1))
}
# push_redirected: true when git config may deliver the push for $remote (the hook's first
# argument) somewhere other than its URL: the receiving command, or a helper that does the push.
push_redirected() { config_set "remote.$remote.receivepack" || config_set "remote.$remote.vcs"; }
# repo_ssh_command: true when the repository's own config (local or worktree, includes too) sets
# the command an ssh URL is reached through. http, https, git, file and local paths don't use it.
repo_ssh_command() {
  local s rc
  case $url in http://* | https://* | git://* | file://*) return 1 ;; esac
  [[ $url != *:* || ${url%%:*} == */* ]] && return 1   # a local path, as git reads it
  s=$(unset GIT_CONFIG; git config --show-scope --get core.sshCommand 2>/dev/null); rc=$?
  ((rc == 129)) && { config_set core.sshCommand; return; }   # git before 2.26: no scopes
  ((rc == 1)) && return 1
  ((rc == 0)) || return 0
  [[ $s == local$'\t'* || $s == worktree$'\t'* ]]
}
# listing_redirected: true when git config may have `git ls-remote $url` answered by something
# other than the repository the push goes to: the URL names a transport helper (<helper>::, the
# command ext:: runs included), the repository sets the ssh command, url.<base>.insteadOf
# rewrites the URL again, or a remote section is named after it (url, uploadpack, vcs, proxy and
# others). A git error is doubt too.
listing_redirected() {
  local u names name
  shopt -u nocasematch   # BASHOPTS can set it; this runs in remote_has's own subshell
  [[ $url =~ ^([[:alnum:]][[:alnum:]+.-]*)?:: ]] && return 0   # as git tells a helper's URL
  repo_ssh_command && return 0
  u=$(git ls-remote --get-url "$url" 2>/dev/null) || return 0
  [[ $u == "$url" ]] || return 0
  # git config reads only the file GIT_CONFIG names; git ls-remote ignores that variable.
  names=$(unset GIT_CONFIG; git config --list --name-only 2>/dev/null) || return 0
  while IFS= read -r name; do   # remote.<subsection>.<key>: a key holds no dot
    [[ $name == remote.*.* ]] || continue
    name=${name#remote.}
    if [[ ${name%.*} == "$url" ]]; then return 0; fi
  done <<<"$names" || return 0   # a here-string bash can't write skips the loop: doubt
  return 1
}

# remote_has: "^<sha>" for each commit the push URL already has (git ls-remote) that this
# repository holds: what git push itself leaves out. Empty when the URL can't be listed, or
# git config may send the push or the listing elsewhere (push_redirected, listing_redirected,
# which is then said): a new ref's whole history is scanned. Proxy settings and ssh settings
# outside the repository's config aren't checked.
remote_has() {
  [[ $url == -* ]] && return 0   # never an option to ls-remote
  if push_redirected || listing_redirected; then
    say "git config may change who answers for the remote (or git failed), so the whole history is scanned; see docs/push-gate.md"
    return 0
  fi
  GIT_TERMINAL_PROMPT=0 git ls-remote "$url" 2>/dev/null | cut -f1 | LC_ALL=C sort -u |
    g cat-file --batch-check='%(objecttype) %(objectname)' 2>/dev/null | sed -n 's/^commit /^/p'
  return 0
}

# gl_scan: gitleaks on stdin with the gate's own config (gitleaks-rules.toml beside this script), from
# an empty directory of its own with that directory as the ignore path, and no GITLEAKS_*
# variables, so nothing a repository or the environment holds (.gitleaks.toml, .gitleaksignore,
# $GITLEAKS_CONFIG, an inline gitleaks:allow) switches a rule off. On stdin gitleaks knows no
# file path, so no path allowlist applies either. Exit: gitleaks's.
gl_scan() (
  cd "$glwd" || exit 2
  unset "${!GITLEAKS_@}"
  exec "$gitleaks" stdin --no-banner --redact --log-level error --config "$here/gitleaks-rules.toml" \
    --gitleaks-ignore-path "$glwd" --ignore-gitleaks-allow >/dev/null 2>&1
)

# gitleaks stdin reads 100,000 bytes, then on to the next empty line or 25,000 bytes more, and
# scans each chunk alone, so a secret a chunk end cuts in two is missed. Both scans below feed
# it text with an empty line at least every LINE_MAX + 2 bytes, so a chunk always ends on one,
# and a line longer than that refuses the push.
LINE_MAX=20000

# added: a git log -p (--cc) with each hunk's removed lines dropped and its added lines without
# their prefix columns (one per parent), as they are in the file. Headers and messages pass.
added() {
  LC_ALL=C awk '/^commit [0-9a-f]+$/ || /^diff / { h = 0 }
    /^@@/ { h = 1; n = 0; while (substr($0, n + 1, 1) == "@") n++; n--; next }
    h { if (substr($0, 1, n) !~ /-/) print substr($0, n + 1); next }
    { print }'
}
# gosum: a git log -p (--cc) in which each Go checksum line a go.sum adds is printed as two lines:
# "<path> <version>", then the 44 base64 characters, each with the line's prefix columns. This
# loosens the scans: gitleaks takes such a line for a key when the module's name holds a word
# like "credentials", because the "h1:" before the value reads as an assignment. Only those three
# characters are taken out. The path, the version and the value are all still scanned, so a key
# with a known form is found in any of them. The break affects every gitleaks rule that needs a
# word before the value, not only generic-api-key. The line's shape is trusted.
# The file is go.sum only when git's two headers agree: "diff --git a/P b/P" (or "diff --cc P")
# and "+++ b/P", where P is go.sum or ends in /go.sum. A name git quotes never qualifies, nor does
# a symlink (mode 120000). In a merge whose parents all have it as a symlink --cc prints no mode, but
# the section that merges adds for the same file does, so its line still reaches the scans whole.
# The line is "<path> <version> h1:<value>", at most LINE_MAX bytes;
# anything else passes unchanged, the "/go.mod" form too (gitleaks doesn't flag it).
# The last line printed is "commit N", N the number of lines before it: the scans read only this
# output, and an awk may exit 0 though a write failed (a full disk), so the caller checks that
# line. To the scans it is one more commit header.
gosum() {
  LC_ALL=C awk -v W="$LINE_MAX" '
    function checksum(s,   i, k, path, ver, rest, part) {
      i = index(s, " "); if (!i) return 0
      path = substr(s, 1, i - 1); rest = substr(s, i + 1)
      i = index(rest, " "); if (!i) return 0
      ver = substr(rest, 1, i - 1); rest = substr(rest, i + 1)
      if (substr(rest, 1, 3) != "h1:") return 0
      value = substr(rest, 4)
      # 32 bytes in base64: 43 characters and "=", the 43rd one of the 16 whose last 2 bits are 0.
      # Everything from the 44th character on is "=", so the length is right too.
      if (substr(value, 44) != "=") return 0
      if (substr(value, 1, 43) ~ /[^A-Za-z0-9+\/]/) return 0
      if (!index("AEIMQUYcgkosw048", substr(value, 43, 1))) return 0
      if (path ~ /[^A-Za-z0-9._~\/-]/) return 0
      k = split(path, part, "/")
      if (!index(part[1], ".")) return 0
      for (i = 1; i <= k; i++) if (part[i] == "") return 0
      if (ver !~ /^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$/) return 0
      head = path " " ver
      return 1
    }
    /^commit [0-9a-f]+$/ { diff = ""; h = 0; gs = 0; print; next }
    /^diff / { diff = $0; h = 0; gs = 0; link = 0; print; next }
    !h && (/^(new file mode|new mode|index .*) 120000$/ || /^mode .*\.\.120000$/) { link = 1 }
    /^@@/ { h = 1; n = 0; while (substr($0, n + 1, 1) == "@") n++; n--; print; next }
    !h && substr($0, 1, 6) == "+++ b/" {
      p = substr($0, 7)
      # git ends a name that holds a space with a tab
      if (index(p, " ") && substr(p, length(p)) == "\t") p = substr(p, 1, length(p) - 1)
      gs = !link && (p == "go.sum" || substr(p, length(p) - 6) == "/go.sum") &&
        (diff == "diff --git a/" p " b/" p || diff == "diff --cc " p)
    }
    h && gs {
      pre = substr($0, 1, n); body = substr($0, n + 1)
      if (pre ~ /\+/ && pre !~ /-/ && length(body) <= W && checksum(body)) { print pre head; print pre value; more++; next }
    }
    { print }
    END { print "commit " (NR + more) }'
}
# leadin: what each scan's text starts with, over 125,000 bytes of the gate's own lines. gitleaks
# skips stdin as binary when its first chunk (100,000 bytes, plus up to 25,000 to a safe
# boundary) holds a file type's magic, at the start (a PDF, a zip) or further in (a tar file's
# at byte 257). With this first, no pushed byte is in that chunk.
leadin() {
  LC_ALL=C awk 'BEGIN { l = "push-gate scan: the gate'"'"'s own lines come first, then the pushed text"
    while (t <= 125000) { print l; print ""; t += length(l) + 2 } }'
}
# lines: the first scan's text, each line followed by an empty line, so a chunk of gitleaks'
# reader ends only between lines.
lines() { LC_ALL=C awk '{ print; print "" }'; }
# blocks: the second scan's text: the tags' text, each commit's message, and each file's added
# lines, each as its own block in windows of at most LINE_MAX bytes that overlap by up to half,
# an empty line after each window. So a private key block up to half a window is whole in some
# window, and a chunk of gitleaks' reader ends only between windows: a line of only spaces, tabs
# or CRs, where gitleaks would also end a chunk, is kept as ".", and the window counts it so.
blocks() {
  LC_ALL=C awk -v W="$LINE_MAX" '
    function flush(   s, e, i, t) {
      s = 1
      while (s <= m) {
        t = 0; e = s
        while (e <= m && t + length(L[e]) + 1 <= W) { t += length(L[e]) + 1; e++ }
        if (e == s) e = s + 1
        for (i = s; i < e; i++) print L[i]
        print ""
        if (e > m) break
        t = 0; i = e
        while (i - 1 > s && t + length(L[i - 1]) + 1 <= W / 2) { t += length(L[i - 1]) + 1; i-- }
        s = i
      }
      m = 0
    }
    function keep(x) { L[++m] = (x ~ /^[ \t\r]*$/ ? "." : x) }
    BEGIN { st = "msg" }
    /^commit [0-9a-f]+$/ { flush(); h = 0; st = "hdr"; next }
    st == "hdr" { if ($0 == "") st = "msg"; next }
    /^diff / { flush(); h = 0; st = "diff"; next }
    st == "msg" { keep(substr($0, 1, 4) == "    " ? substr($0, 5) : $0); next }
    /^@@/ { h = 1; n = 0; while (substr($0, n + 1, 1) == "@") n++; n--; next }
    h { if (substr($0, 1, n) !~ /-/) keep(substr($0, n + 1)); next }
    END { flush() }'
}

# merges: what each new merge itself adds, appended to $logf as a log section: "commit <sha>", an
# empty line, git's header lines, and the added lines that are new to every parent. For a merge,
# git ignores --text when a file holds a NUL byte, and a -diff attribute does the same to plain
# text: the log's --cc diff then says "Binary files differ" and shows none of it. So the trees
# name the files that differ from every parent (log -c --raw: no content or attribute has a part
# in that), and diff-tree -m diffs each of them against each parent with --text. A line is kept
# when every parent's diff adds it, by its line number in the merge's file (--cc's rule). A NUL
# byte becomes a line break, so no awk sees one. git may change a path it is given (on macOS a
# decomposed name) and then match nothing, so each file must show up in the diff against every
# parent, by the id of its content. Refused too: a path with a part that is "." or "..", one
# name shown twice against a parent (both only in a hand-made tree), and a diff with a context line,
# which would shift the line numbers. Each output is checked against its own count of lines. Reads cmd_hook's $revs, $ref, $deny, $pats, $logf and $mwork; sets findings.
MERGE_GROUP=100   # paths given to one diff-tree, so the command line stays short
merges() {
  local rec='' path c='' paths=() ids=() f=() p j held raw
  raw='^::+[0-7]{6}( [0-7]{6})+( ([0-9a-f]{40}|[0-9a-f]{64}))+ [A-Z]+$'
  g --literal-pathspecs log -c --raw -z --no-abbrev --no-renames --min-parents=2 "${NODIFF[@]}" \
    --format='commit %H' --stdin -- <<<"$revs" >"$mwork/list" || fatal "git log failed on the merges for $ref"
  # Each record ends in a NUL: "commit <sha>", or a "::" line that the next record, a path,
  # belongs to. git puts empty records between them.
  while IFS= read -r -d '' rec; do
    rec=${rec#$'\n'}
    if [[ -z $rec ]]; then
      continue
    elif [[ $rec =~ ^commit\ ([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
      path=${BASH_REMATCH[1]}
      [[ -z $c ]] || merge_text
      c=$path paths=() ids=()
    elif [[ -n $c && $rec =~ $raw ]]; then
      path=''
      IFS= read -r -d '' path && [[ -n $path ]] || fatal "the list of merged files for $ref is cut short"
      # The record: a mode for each parent and the merge, an id for each, the status. A file with
      # the content one parent has (a new mode, say) holds no line that is new to all. A parent's
      # submodule (160000) held no content, whatever its id says.
      # shellcheck disable=SC2206  # modes, hex ids and letters only
      f=(${rec##*:}) p=$(((${#f[@]} - 3) / 2))
      # No text: a submodule (a commit's id), or a path the merge removes. git shows nothing for a
      # submodule whose ignore setting is "all".
      [[ ${f[p]} != 160000 && ${f[p]} != 000000 ]] || continue
      [[ /$path/ != */./* && /$path/ != */../* ]] ||
        fatal "merge ${c:0:12} holds a path git would rewrite ($(merge_names "$path"))"
      held=0
      for ((j = 0; j < p; j++)); do
        [[ ${f[j]} != 160000 && ${f[p + 1 + j]} == "${f[2 * p + 1]}" ]] && held=1
      done
      ((held)) || { paths+=("$path"); ids+=("${f[2 * p + 1]}"); }
    else
      fatal "the list of merged files for $ref has a record the gate can't read"
    fi
  done <"$mwork/list" || fatal "the list of merged files for $ref can't be read"
  [[ -z $rec ]] || fatal "the list of merged files for $ref is cut short"
  [[ -z $c ]] || merge_text
}
# merge_text: merges's step for the merge $c, its $paths and the $ids of their content.
merge_text() {
  ((${#paths[@]})) || return 0
  local short=${c:0:12} parents i n group last lines rc
  parents=$(g rev-list --parents --max-count=1 "$c") ||
    fatal "git rev-list failed on merge $short ($(merge_names "${paths[@]}"))"
  # shellcheck disable=SC2206  # hex ids and spaces only
  parents=($parents)
  : >"$mwork/merge" || fatal "the text of merge $short can't be written"
  for ((i = 0; i < ${#paths[@]}; i += MERGE_GROUP)); do
    group=("${paths[@]:i:MERGE_GROUP}")
    g --literal-pathspecs diff-tree -r -p -m -U0 --no-commit-id --no-color --full-index \
      --no-renames --src-prefix=a/ --dst-prefix=b/ --submodule=short "${NODIFF[@]}" "$c" -- "${group[@]}" 2>/dev/null |
      LC_ALL=C tr '\0' '\001' | LC_ALL=C awk -v P="$((${#parents[@]} - 1))" -v I="${ids[*]:i:MERGE_GROUP}" '
      # merge text: diff-tree -m gives one diff per parent. A section is printed only when it
      # has a kept line, and then with its header. The last line counts the lines before it.
      BEGIN { k = split(I, r, " "); for (i = 1; i <= k; i++) want[r[i]]++ }
      /^diff / { d = $0; h = 0; head = ""; k = 0; shown = 0 }
      !h && /^index / { split($2, r, /\.\./); got[r[2]]++; if (r[2] !~ /^0+$/ && ++shows[d] > P) bad = 1 }
      !h && !/^@@/ { head = head $0 "\n"; k++; next }
      /^@@/ { h = 1; split($3, r, /[+,]/); ln = r[2]; next }
      h && !/^[-+\\]/ { bad = 1; exit }
      /^\+/ {
        if (++seen[d, ln] == P) {
          if (!shown) { printf "%s", head; out += k; shown = 1 }
          if (last != d SUBSEP (ln - 1)) { print "@@ +" ln " @@"; out++ }
          last = d SUBSEP ln
          out += 1 + gsub(/\001/, "\n+")
          print
        }
        ln++
      }
      END {
        for (i in want) if (got[i] < want[i] * P) bad = 1
        if (bad) exit 1
        print "end " (out + 0)
      }' >"$mwork/part" ||
      fatal "git, tr or awk failed, or git didn't show every file, on merge $short ($(merge_names "${group[@]}"))"
    # The count, with its final newline, proves the output is whole: an awk can exit 0 after a
    # write that failed (a full disk).
    { last=$(tail -n 1 "$mwork/part") && [[ $last =~ ^end\ ([0-9]+)$ ]] && n=${BASH_REMATCH[1]} &&
      lines=$(wc -l <"$mwork/part") && ((lines == n + 1)); } ||
      fatal "the text of merge $short is incomplete ($(merge_names "${group[@]}"))"
    LC_ALL=C sed '$d' "$mwork/part" >>"$mwork/merge" ||
      fatal "the text of merge $short can't be written ($(merge_names "${group[@]}"))"
  done
  [[ -s $mwork/merge ]] || return 0
  if ((deny)); then
    n=$(grep -Eic -f "$pats" "$mwork/merge"); rc=$?
    ((rc <= 1)) || fatal "grep failed on merge $short"
    ((n > 0)) && { say "denylist: merge $short (text the merge adds): $n line(s)"; findings=1; }
  fi
  { printf 'commit %s\n\n' "$c" && cat "$mwork/merge"; } >>"$logf" ||
    fatal "the text of merge $short can't be written ($(merge_names "${paths[@]}"))"
}
# merge_names PATH...: the paths for a message: the first 5, none that holds a term (or that
# grep couldn't check), and control characters as "?".
merge_names() {
  local p out='' k=0 rc
  for p; do
    ((++k <= 5)) || { out+=", and $(($# - 5)) more"; break; }
    grep -Eiq -f "$pats" <<<"$p"; rc=$?
    ((rc == 1)) || p='(a path that holds a term)'
    out+="${out:+, }${p//[[:cntrl:]]/?}"
  done
  printf '%s\n' "$out"
}

# local_unpublished: the push URL is a local directory that stays on this machine. It fails
# closed: the directory (symlinks resolved; one that can't be resolved is gated) must be on the
# same device as $HOME, so any other mount is gated (/Volumes, NFS, SMB, //server, a USB disk),
# and not in a synced folder (iCloud Drive, Dropbox, Google Drive, OneDrive,
# ~/Library/CloudStorage), matched in any letter case: APFS is case-insensitive. Git config may
# deliver the push somewhere else than the directory (push_redirected): gated too.
local_unpublished() {
  local d lc dev
  push_redirected && return 1
  [[ $url == //* ]] && return 1
  d=$(cd "${url#file://}" 2>/dev/null && pwd -P) || return 1
  dev=$(device "$d") && [[ -n $dev && $dev == "$(device "$HOME")" ]] || return 1
  lc=$(tr '[:upper:]' '[:lower:]' <<<"$d/")
  case $lc in
    /volumes/* | /mnt/* | /media/* | /net/* | /run/media/* | */library/cloudstorage/* | */mobile\ documents/* | \
      */dropbox/* | */dropbox\ */* | */google\ drive/* | */onedrive/* | */onedrive\ */*) return 1 ;;
  esac
}
# device PATH: the device number of the file system PATH is on (GNU stat, then BSD stat).
device() { stat -c %d "$1" 2>/dev/null || stat -f %d "$1" 2>/dev/null; }

# vendored_drops: for the new commits ($revs), writes to $vdrop one "<commit> <path>" line for each
# file that is matched in that commit. A directory the owner pinned (vdl, vpins) counts in a commit
# only when its SOURCE is there, is the pinned one (sha256) and passes the strict reading; a file
# it lists is matched when its blob in that commit has the listed sha256. Any git or sha256 failure
# refuses the push. Says (once for each directory and SOURCE blob) why a SOURCE relaxed nothing.
vendored_drops() {
  local cs c d inp out tok f2 f3 hex sha ty path short why v
  : >"$vdrop" || fatal "the vendored list can't be written"
  cs=$(g rev-list --stdin <<<"$revs") || fatal "git rev-list failed (the vendored check)"
  [[ -n $cs ]] || return 0
  inp=''
  for c in $cs; do
    for d in "${vdl[@]}"; do inp+="$c:${d}SOURCE $c:${d}SOURCE"$'\n'; done
  done
  out=$(printf '%s' "$inp" | g cat-file --batch-check='%(rest) %(objectname) %(objecttype)') ||
    fatal "git cat-file failed (the vendored check)"
  inp=''
  while read -r tok f2 f3; do
    [[ $f2 == missing ]] && continue
    c=${tok%%:*} path=${tok#*:} d=${path%SOURCE} why=''
    if [[ $f3 != blob ]]; then why="is invalid (not a file)"
    else
      blob_sum "$f2" || fatal "git or sha256 failed on a SOURCE file"
      if [[ $vpins != *$'\n'"$d $bsum"$'\n'* ]]; then why="is not the pinned one"
      else
        v=vsc_$f2   # the strict reading of this blob, once: its first line
        if [[ -z ${!v:-} ]]; then
          source_check "$f2" >"$vwork/s.$f2" || fatal "git or awk failed on a SOURCE file"
          printf -v "$v" '%s' "$(sed -n 1p "$vwork/s.$f2")"
        fi
        [[ ${!v} == OK ]] || why="is invalid (${!v#ERR })"
      fi
    fi
    if [[ -n $why ]]; then
      if [[ $vseen != *$'\n'"$d $f2"$'\n'* ]]; then
        vseen+="$d $f2"$'\n'
        short=$(g rev-parse --short "$c") || fatal "git rev-parse failed (the vendored check)"
        say "vendored: ${d}SOURCE at commit $short $why; its files are scanned as usual"
      fi
      continue
    fi
    { read -r _; while read -r _ hex path; do inp+="$c:$d$path $hex $c:$d$path"$'\n'; done; } <"$vwork/s.$f2"
  done <<<"$out"
  [[ -n $inp ]] || return 0
  out=$(printf '%s' "$inp" | g cat-file --batch-check='%(rest) %(objectname) %(objecttype)') ||
    fatal "git cat-file failed (the vendored check)"
  while read -r hex tok sha ty; do
    [[ $tok == missing || $ty != blob ]] && continue
    blob_sum "$sha" || fatal "git or sha256 failed on a vendored file"
    [[ $bsum == "$hex" ]] && printf '%s %s %s\n' "${tok%%:*}" "${tok#*:}" "$sha" >>"$vdrop"
  done <<<"$out"
  return 0
}

# ---------------------------------------------------------------------------------------------
# hook
cmd_hook() {
  local remote=${1:-} url=${2:-} shown
  # The URL as logged: without its userinfo (the part before an @ in the host), where a token
  # often sits.
  shown=$(sed -E 's#^([A-Za-z][A-Za-z0-9+.-]*://)[^/]*@#\1#' <<<"$url")
  say() { echo "push-gate: $*" >&2; }
  lg() { { mkdir -p "${log%/*}" && printf '%s %s %s %s %s\n' "$(date -u +%FT%TZ)" "$1" \
    "$(basename "$(git rev-parse --show-toplevel 2>/dev/null)")" "$shown" "${2:-}" >> "$log"; } 2>/dev/null || true; }
  block() { lg BLOCKED "$*"; say "BLOCKED: $*"; say "fix the commits (amend or rebase), then push again. Only the owner may bypass."; exit 1; }
  fatal() { lg BLOCKED "gate error"; say "gate error: refusing push ($*)"; exit 1; }

  load_settings || { log=/dev/null; fatal "the settings can't be read"; }
  if [[ -z ${PUSH_GATE_LOCAL:-} && ( $url == /* || $url == file://* ) ]] && local_unpublished; then exit 0; fi

  local deny=1 skip rc
  if [[ -e $exempt ]]; then
    skip=$(sed -n 's/^skip-all[[:space:]]\{1,\}//p' "$exempt") || fatal "the exempt file can't be read"
    if [[ -n $skip ]]; then
      grep -Eq -f <(printf '%s\n' "$skip") <<<"$url"; rc=$?
      ((rc == 0)) && { lg SKIP; exit 0; }
      ((rc == 1)) || fatal "the exempt file has an invalid skip-all pattern"
    fi
    grep -Eq -f <(grep -Ev '^[[:space:]]*(#|$|skip-all[[:space:]]|gate-exempt[[:space:]])' "$exempt") <<<"$url"; rc=$?
    ((rc == 0)) && deny=0
    ((rc <= 1)) || fatal "the exempt file has an invalid pattern"
  fi

  # A relative TMPDIR makes relative temp names, and awk reads a file name such as "a=b/x" as an
  # assignment: it would read nothing. Make it absolute.
  [[ ${TMPDIR:-/} == /* ]] || export TMPDIR="$PWD/$TMPDIR"
  # blob_sum and the strict reading cache in shell variables, and every environment variable is
  # one: drop any the pusher set, so only this run's own reading is believed.
  unset "${!vbs_@}" "${!vsc_@}"

  # The owner's vendored pins: which entries apply to this push URL. A file that can't be read,
  # or holds an invalid line, refuses every push to a gated remote.
  local i vdl=() vpins=$'\n' vseen=$'\n'
  vendored_load || fatal "the vendored file at $(tilde "$vendored") is unusable: $vd_problem"
  for ((i = 0; i < ${#vd_dir[@]}; i++)); do
    grep -Eq -e "${vd_re[i]}" <<<"$url"; rc=$?
    ((rc <= 1)) || fatal "grep failed on a vendored URL pattern"
    ((rc == 0)) || continue
    [[ $vpins == *$'\n'"${vd_dir[i]} ${vd_pin[i]}"$'\n'* ]] && continue
    vdl+=("${vd_dir[i]}") vpins+="${vd_dir[i]} ${vd_pin[i]}"$'\n'
  done

  # The owner's record rules: like the vendored file, a bad one refuses every gated push.
  record_rules_load || fatal "the record rules file at $(tilde "$record_rules") is unusable: $rr_problem"

  local p
  p=$(gitleaks_problem "$root/gitleaks.sha256"); [[ -z $p ]] || block "$p"
  pats=$(mktemp) || fatal "mktemp failed"
  logf=$(mktemp) || fatal "mktemp failed"
  txt=$(mktemp) || fatal "mktemp failed"
  gsf=$(mktemp) || fatal "mktemp failed"
  glwd=$(mktemp -d) || fatal "mktemp failed"
  mwork=$(mktemp -d) || fatal "mktemp failed"
  vdrop='' vwork=''
  if ((${#vdl[@]})); then
    vdrop=$(mktemp) || fatal "mktemp failed"
    vwork=$(mktemp -d) || fatal "mktemp failed"
  fi
  trap 'rm -rf "$pats" "$logf" "$txt" "$gsf" "$glwd" "$vdrop" "$vwork" "$mwork"' EXIT
  if ((deny)); then p=$(denylist_problem); [[ -z $p ]] || block "$p"; fi

  local findings=0 lsha rref rsha ref commits c body n hits hit path f names revs t ty tags encs have='' listed=0
  # git's ref list, read whole first, so that a read error is seen; every line of it must then
  # reach the loop, or something (a command in the loop, a time limit) took the rest.
  local refs rest seen=0 line
  # A line is "<source> <sha> <remote ref> <remote sha>". The source is as it was typed, so a
  # revision expression keeps its spaces and line breaks: the line is read from the right, where
  # a ref name holds no space and a sha is 40 or 64 hex digits. Any other line refuses.
  local sha='([0-9a-f]{40}|[0-9a-f]{64})'
  local shape="^.* $sha ([^ ]+) $sha\$"
  refs=$(cat) || fatal "the list of refs can't be read"
  # Local run records, before any scan: a missing one is said at once.
  ((${#rr_kind[@]} == 0)) || record_require
  while IFS= read -r line; do
    seen=$((seen + 1))
    [[ -z $line ]] && continue
    [[ $line =~ $shape ]] || fatal "a pre-push line git didn't write"
    lsha=${BASH_REMATCH[1]} rref=${BASH_REMATCH[2]} rsha=${BASH_REMATCH[3]}
    [[ $lsha =~ ^0+$ ]] && continue   # a delete: all zeros at full length
    g cat-file -e "$lsha^{commit}" 2>/dev/null || fatal "the pushed commit isn't in this repository"
    # An annotated tag, and any tag it points to: the message, tagger and signature are scanned
    # too (indented, as the commit messages are).
    tags='' t=$lsha
    while :; do
      ty=$(g cat-file -t "$t") || fatal "git cat-file failed on the pushed object"
      [[ $ty == tag ]] || break
      body=$(g cat-file tag "$t") || fatal "git cat-file failed on a tag"
      tags+="    ${body//$'\n'/$'\n    '}"$'\n'
      t=$(sed -n '1s/^object //p' <<<"$body")
    done
    # The new commits: rsha..lsha for an update; for a new ref, lsha down to what the push URL
    # already has (remote_has), not to local tracking refs, which any process can move (git
    # update-ref) and which, with a pushurl, track another remote. git reads them on stdin.
    if [[ ! $rsha =~ ^0+$ ]] && g cat-file -e "$rsha^{commit}" 2>/dev/null; then
      revs=$lsha$'\n'"^$rsha"
    else
      ((listed)) || { have=$(remote_has); listed=1; }
      revs=$lsha$'\n'$have
    fi
    ref=$rref   # a branch name holding a term is itself a finding, and never printed
    if ((deny)); then
      grep -Eiq -f "$pats" <<<"$rref"; rc=$?
      ((rc <= 1)) || fatal "grep failed on the branch name"
      if ((rc == 0)); then
        ref="(a branch name that holds a term)"; say "denylist: the pushed branch name holds a term; rename it"; findings=1
      fi
      if [[ -n $tags ]]; then
        n=$(grep -Eic -f "$pats" <<<"$tags"); rc=$?
        ((rc <= 1)) || fatal "grep failed on a tag"
        ((n > 0)) && { say "denylist: the annotated tag $ref (message or tagger): $n line(s)"; findings=1; }
      fi
      commits=$(g rev-list --stdin <<<"$revs") || fatal "git rev-list failed"
      for c in $commits; do
        body=$(g show --no-color "${NODIFF[@]}" --format='%an <%ae>%n%cn <%ce>%n%B' "$c") || fatal "git show failed for a commit"
        n=$(grep -Eic -f "$pats" <<<"$body"); rc=$?
        ((rc <= 1)) || fatal "grep failed on a commit"
        ((n > 0)) && { say "denylist: commit $(git rev-parse --short "$c") (message, author or diff): $n line(s)"; findings=1; }
      done
      hits=$(g grep -a -Eic -f "$pats" "$lsha" -- 2>/dev/null); rc=$?
      ((rc <= 1)) || fatal "git grep failed on the pushed tree"
      while IFS= read -r hit; do
        [[ -n $hit ]] || continue
        path=${hit#"$lsha":}; f=${path%:*}
        grep -Eiq -f "$pats" <<<"$f"; rc=$?
        ((rc <= 1)) || fatal "grep failed on a path"   # never print a path it couldn't check
        ((rc == 0)) && f="(a path that itself holds a term)"
        say "denylist: file $f in $ref: ${path##*:} line(s)"; findings=1
      done <<<"$hits"
      names=$(g ls-tree -r --name-only "$lsha") || fatal "git ls-tree failed on the pushed tree"
      n=$(grep -Eic -f "$pats" <<<"$names"); rc=$?
      ((rc <= 1)) || fatal "grep failed on the pushed paths"
      ((n > 0)) && { say "denylist: $n file path(s) in $ref contain a term"; findings=1; }
    fi
    # A commit's encoding header makes git re-encode its message and names into what both scans
    # below and the denylist read, while the push sends the bytes as stored: a header naming
    # EBCDIC or UTF-16 turns a plain token into text no scan matches. So a new commit whose
    # header names anything but UTF-8 (utf-8 or utf8, in any case, as git spells it; an empty
    # one re-encodes nothing) refuses the push. %e is the header git itself uses, the first.
    encs=$(g log --format='%h %e' --stdin <<<"$revs") || fatal "git log failed on the encoding headers for $ref"
    n=$(LC_ALL=C awk '{ e = tolower(substr($0, index($0, " ") + 1)) }
      e != "" && e != "utf-8" && e != "utf8" { printf "%s%s", (k++ ? ", " : ""), $1 } END { print "" }' <<<"$encs") ||
      fatal "awk failed on the encoding headers for $ref"
    if [[ -n $n ]]; then
      say "a commit's encoding header names an encoding other than UTF-8 (commits $n in $ref): git re-encodes its text, so the scans can't read the bytes pushed; make it again with i18n.commitEncoding unset"; findings=1
    fi
    # gitleaks reads the tags and the new commits' log on stdin, in two scans that must both be
    # clean: every line (headers, messages, paths and added lines), then the tags, each message
    # and each file's added lines as blocks. The log is written whole first, so a git failure refuses the push. A merge's
    # diff is --cc: what it holds that is in neither parent as it stands. merges then adds what
    # a merge holds that --cc can't print.
    g log -p --cc -U0 --no-color --src-prefix=a/ --dst-prefix=b/ --full-index --submodule=short "${NODIFF[@]}" --stdin \
      --format='commit %H%nAuthor: %an <%ae>%nCommit: %cn <%ce>%n%n%w(0,4,4)%B' -- <<<"$revs" >"$logf" ||
      fatal "git log failed on the commits for $ref"
    merges
    # Vendored public test vectors the owner pinned: a file whose bytes match the sha256 its
    # directory's valid, pinned SOURCE lists, in that commit, has its diff left out of the text
    # both scans and the line check read. Nothing else changes: the denylist reads it all.
    if ((${#vdl[@]})); then
      vendored_drops
      if [[ -s $vdrop ]]; then
        # A section goes only when its header is exactly the matched file's (the prefixes are
        # pinned above) and its "index <old>..<new>" line names the matched blob as the new side
        # (--full-index, so whole ids; --cc: "index <a>,<b>..<new>"). The lines between the
        # header and the index line are held, and printed when the section stays. A section
        # with no index line is never dropped.
        LC_ALL=C awk 'function flush() { if (pend) printf "%s", held; pend = 0; held = "" }
          NR == FNR { d[$1 SUBSEP "diff --git a/" $2 " b/" $2] = $3; d[$1 SUBSEP "diff --cc " $2] = $3; next }
          /^commit [0-9a-f]+$/ { flush(); cur = $2; skip = 0; print; next }
          /^diff / { flush(); skip = 0
            if ((cur SUBSEP $0) in d) { want = d[cur SUBSEP $0]; pend = 1; held = $0 "\n" } else print
            next }
          pend { if ($0 ~ /^index /) {
              pend = 0
              if (substr($2, index($2, "..") + 2) == want) { skip = 1; held = "" } else { printf "%s", held; held = ""; print }
            } else held = held $0 "\n"
            next }
          !skip { print }
          END { flush() }' "$vdrop" "$logf" >"$vwork/log" || fatal "the vendored filter failed for $ref"
        cat "$vwork/log" >"$logf" || fatal "the vendored filter failed for $ref"
      fi
    fi
    # go.sum checksum lines are broken at "h1:" (gosum). Both scans read what that prints, so it must
    # be whole: its last line counts the lines before it.
    gosum <"$logf" >"$gsf" || fatal "the go.sum step failed for $ref"
    n=$(($(wc -l <"$gsf") - 1))
    # The "." keeps the last newline, which $( ) would drop: a line cut short has none.
    [[ $(tail -n 1 "$gsf"; echo .) == "commit $n"$'\n.' ]] || fatal "the go.sum step's output is cut short for $ref"
    { printf '%s' "$tags"; added <"$gsf"; } >"$txt" || fatal "the scan text for $ref can't be written"
    if LC_ALL=C awk -v W="$LINE_MAX" 'length($0) > W { exit 1 }' "$txt"; then
      { leadin; lines <"$txt"; } | gl_scan; rc=$?
      if ((rc == 0)); then { leadin; { printf '%s' "$tags"; cat "$gsf"; } | blocks; } | gl_scan; rc=$?; fi
      if ((rc != 0)); then
        say "gitleaks: a secret in the commits for $ref, or gitleaks failed (exit $rc; to see it: git log -p --cc -U0 <the new commits> | gitleaks stdin --config $(tilde "$here/gitleaks-rules.toml") --redact -v; for a line a merge itself adds: git show -m --text <merge>, the same way)"; findings=1
      fi
    else
      # Which merge, when the line is one merges added: after its "commit" line comes an empty
      # line, never "Author:".
      n=$(LC_ALL=C awk -v W="$LINE_MAX" '
        /^commit [0-9a-f]+$/ { c = substr($2, 1, 12); first = 1; mine = h = 0; next }
        first { mine = ($0 == ""); first = 0 }
        /^diff / { h = 0 }
        /^@@/ { h = 1; next }
        mine && h && length($0) > W + 1 { m = " (added by the merge " c ")" }
        END { print m }' "$logf") || fatal "awk failed on the long line for $ref"
      say "gitleaks: a line over 20,000 bytes in the commits for $ref$n: the scan can't take it whole"; findings=1
    fi
  done < <(printf '%s\n' "$refs")   # not <<<: bash that can't write its file skips the loop
  rest=${refs//$'\n'/}   # refs holds its newlines, and one more line
  ((seen == ${#refs} - ${#rest} + 1)) || fatal "the list of refs was cut short"
  ((findings)) && block "remove the findings above"
  lg PASS
  exit 0
}

# ---------------------------------------------------------------------------------------------
# checks shared by --doctor, gate-check, status and install. Each prints one
# "<check-id> <ok|FAIL> <detail>" line and returns 0 for ok, 1 for FAIL.
report() { printf '%s %s %s\n' "$1" "$2" "$3"; [[ $2 == ok ]]; }

GATE_FILES=(push-gate/push-gate.sh push-gate/record.sh push-gate/hooks/_dispatch push-gate/shim.sh push-gate/gitleaks-rules.toml)
tree_version() { (cd "$1" && cat "${GATE_FILES[@]}") | sha256 /dev/stdin | cut -c1-12; }
gate_version() { (cd "$GATE_DIR" 2>/dev/null && cat "${GATE_FILES[@]}" 2>/dev/null) | sha256 /dev/stdin | cut -c1-12; }

# gate_mode: how the gate was installed, "repo" (--repo-hooks-only) or "global"; empty when the
# copy has no record (an older install, or none).
gate_mode() { cat "$GATE_DIR/mode" 2>/dev/null; }
# repo_only_state: the gate is installed in repo mode and no global core.hooksPath is set at all
# (an empty value counts as set): each repository must then carry its own core.hooksPath and shim.
repo_only_state() {
  [[ -f $GATE_DIR/push-gate/push-gate.sh && $(gate_mode) == repo ]] || return 1
  git config --global --get core.hooksPath >/dev/null 2>&1; (($? == 1))
}
check_global() {
  local hp
  repo_only_state && { report global-gate ok "repo-hooks-only: each repository needs its own core.hooksPath with the shim"; return; }
  hp=$(git config --global core.hooksPath 2>/dev/null)
  # shellcheck disable=SC2088  # a literal ~/ in git's config
  [[ $hp == '~/'* ]] && hp=$HOME/${hp#'~/'}
  if [[ -z $hp ]]; then report global-gate FAIL "no global core.hooksPath (push-gate.sh install --global-hooks --yes)"
  elif [[ ${hp%/} != "$GATE_DIR/push-gate/hooks" ]]; then report global-gate FAIL "the global core.hooksPath is $(tilde "$hp"), not the gate"
  elif [[ ! -x $GATE_DIR/push-gate/hooks/pre-push ]]; then report global-gate FAIL "the global core.hooksPath has no pre-push dispatcher"
  else report global-gate ok "$(tilde "$hp")"
  fi
}
check_dispatcher() {
  local want got src=$root
  [[ -f $GATE_DIR/push-gate/push-gate.sh ]] || { report dispatcher FAIL "not installed (push-gate.sh install)"; return; }
  # Run from the installed copy (the scheduled doctor), "this crewkit" is the clone it was
  # installed from (install records it): comparing the copy with itself would always pass.
  if [[ $root -ef $GATE_DIR ]]; then
    if ! src=$(cat "$GATE_DIR/source" 2>/dev/null) || [[ ! -f $src/push-gate/push-gate.sh ]]; then
      report dispatcher FAIL "the crewkit it was installed from is gone (push-gate.sh install, from the crewkit clone)"; return
    fi
  fi
  want=$(tree_version "$src") got=$(gate_version)
  if [[ $got == "$want" ]]; then report dispatcher ok "$got"
  else report dispatcher FAIL "installed $got, this crewkit $want (push-gate.sh install)"
  fi
}
check_denylist() {
  local p; p=$(denylist_problem)
  if [[ -z $p ]]; then report denylist ok "$(tilde "$denylist")"; else report denylist FAIL "$p"; fi
}
check_gitleaks() {
  local p; p=$(gitleaks_problem)
  # Once the gate is installed, gitleaks must also match the gate's own record.
  [[ -f $GATE_DIR/push-gate/push-gate.sh ]] && p=$(gitleaks_problem "$GATE_DIR/gitleaks.sha256")
  if [[ -z $p ]]; then report gitleaks ok "$(tilde "$gitleaks") $(head -c 12 "$gitleaks.sha256")"; else report gitleaks FAIL "$p"; fi
}
# check_exempt: the exempt file is the owner's, so it isn't a FAIL, but a change to it (a
# skip-all line added) must be seen: pattern counts and a fingerprint, never the patterns.
# doctor-watch notifies when this line changes. An unreadable file or an invalid pattern
# refuses every push to a gated remote: a FAIL.
check_exempt() {
  [[ -e $exempt ]] || { report exempt ok "none (every remote gated)"; return; }
  local lines skip ex set
  lines=$(cat "$exempt") || { report exempt FAIL "the exempt file at $(tilde "$exempt") can't be read"; return; }
  skip=$(sed -n 's/^skip-all[[:space:]]\{1,\}//p' <<<"$lines")
  ex=$(grep -Ev '^[[:space:]]*(#|$|skip-all[[:space:]]|gate-exempt[[:space:]])' <<<"$lines")
  for set in "$skip" "$ex"; do
    [[ -z $set ]] && continue
    grep -Eq -f <(printf '%s\n' "$set") </dev/null
    (($? == 2)) && { report exempt FAIL "the exempt file at $(tilde "$exempt") has an invalid pattern"; return; }
  done
  report exempt ok "$(nlines "$ex") exempt, $(nlines "$skip") skip-all (sha256 $(sha256 "$exempt" | cut -c1-12))"
}
# check_vendored: the owner's vendored pins (push_gate.vendored). Missing relaxes nothing: ok. A file
# that can't be read, or an invalid line, refuses every push to a gated remote: a FAIL naming the
# line number. Otherwise a summary (counts and a fingerprint, which doctor-watch compares) and one
# line for each entry: its directory, rule number and the first 12 hex of its SOURCE pin.
check_vendored() {
  vendored_load || { report vendored FAIL "the vendored file at $(tilde "$vendored"): $vd_problem"; return; }
  ((vd_present)) || { report vendored ok "none (nothing relaxed)"; return 0; }
  local i nd=0 nr=0 sd=$'\n' sr=$'\n'
  for ((i = 0; i < ${#vd_dir[@]}; i++)); do
    [[ $sd == *$'\n'"${vd_dir[i]}"$'\n'* ]] || { sd+="${vd_dir[i]}"$'\n'; nd=$((nd + 1)); }
    [[ $sr == *$'\n'"${vd_re[i]}"$'\n'* ]] || { sr+="${vd_re[i]}"$'\n'; nr=$((nr + 1)); }
  done
  report vendored ok "$nd dir(s) for $nr URL pattern(s) (sha256 $(sha256 "$vendored" | cut -c1-12))"
  for ((i = 0; i < ${#vd_dir[@]}; i++)); do
    report "vendored:${vd_dir[i]}" ok "rule $((i + 1)) (SOURCE ${vd_pin[i]:0:12})"
  done
  return 0
}
nlines() { if [[ -z $1 ]]; then echo 0; else grep -c '' <<<"$1"; fi; }

# hooks_path DIR: the core.hooksPath git uses for DIR, as an absolute path without a trailing
# slash; empty when none is set. It's git's own reading, every scope and include applied:
# config.worktree, include.path, and an includeIf in ~/.gitconfig, which is how a client tree
# gets hooks of its own (--local or --global alone sees none of those). 1 when git can't read it.
hooks_path() {
  local hp rc top
  hp=$(git -C "$1" config --type=path --get core.hooksPath 2>/dev/null); rc=$?
  ((rc == 1)) && return 0
  ((rc == 0)) || return 1
  [[ -n $hp ]] || return 0   # set to empty: git then runs no hooks at all
  if [[ $hp != /* ]]; then top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) || return 1; hp=$top/$hp; fi
  printf '%s\n' "${hp%/}"
}
global_hooks_path() { local hp; hp=$(git config --global --type=path core.hooksPath 2>/dev/null); printf '%s\n' "${hp%/}"; }

# has_shim FILE: FILE is an executable shell script whose line 2 is the shim, so nothing runs
# before it (an "exit 0" above the shim would skip the gate).
has_shim() {
  [[ -x $1 ]] && head -1 "$1" | grep -Eq "$SHELL_SHEBANG" && [[ $(sed -n 2p "$1") == "$SHIM_LINE" ]]
}

# check_repo DIR: ok when pushes from DIR go through the gate: the core.hooksPath git uses there
# is the gate's dispatcher, or a directory whose pre-push has the shim.
check_repo() {
  local dir=$1 hp id
  id="repo:$(tilde "$dir")"
  if ! git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || ! hp=$(hooks_path "$dir"); then
    report "$id" FAIL "not a readable git repository"; return
  fi
  if [[ -z $hp ]]; then report "$id" FAIL "no core.hooksPath applies: git runs only the repository's own hooks (push-gate.sh install)"
  elif [[ $hp == "$GATE_DIR/push-gate/hooks" && -x $hp/pre-push ]]; then report "$id" ok "the gate's dispatcher"
  elif has_shim "$hp/pre-push"; then report "$id" ok "its own core.hooksPath, with the shim"
  else report "$id" FAIL "its own core.hooksPath bypasses the gate (push-gate.sh shim $(tilde "$dir") --yes)"
  fi
}
# repos_under DIR: every git repository at most 4 levels down (main checkouts, not worktrees).
repos_under() { find "$1" -maxdepth 4 -type d -name .git -prune -print | sed 's|/\.git$||' | LC_ALL=C sort; }

cmd_doctor() {
  load_settings || { echo "push-gate: the settings can't be read" >&2; exit 2; }
  pats=$(mktemp) || exit 2; trap 'rm -f "$pats"' EXIT
  local bad=0 r list
  check_global || bad=1
  check_dispatcher || bad=1
  check_denylist || bad=1
  check_gitleaks || bad=1
  check_exempt || bad=1
  check_vendored || bad=1
  check_records || bad=1
  if [[ -z $scan_root ]]; then report root FAIL "push_gate.root is not set (docs/settings.md)"; bad=1
  elif [[ ! -d $scan_root ]]; then report root FAIL "push_gate.root $(tilde "$scan_root") is not a directory"; bad=1
  else
    list=$(repos_under "$scan_root") || { echo "push-gate: can't list the repositories under $(tilde "$scan_root")" >&2; exit 2; }
    report root ok "$(tilde "$scan_root"): $(grep -c . <<<"$list") repositories"
    # Only a checkout whose core.hooksPath (git's own reading) isn't the global one gets a line:
    # the global-gate check covers the rest. Every worktree counts: config.worktree is per worktree.
    # In the repo-hooks-only state there is no global gate, so a checkout with no core.hooksPath
    # at all is not gated: a FAIL line, not a skip.
    local ghp wts w hp reponly_state=0
    repo_only_state && reponly_state=1
    ghp=$(global_hooks_path)
    while IFS= read -r r; do
      [[ -n $r ]] || continue
      wts=$(git -C "$r" worktree list --porcelain 2>/dev/null | sed -n '2,$s/^worktree //p') || wts=''
      while IFS= read -r w; do
        [[ -n $w ]] || continue
        if ((reponly_state)) && hp=$(hooks_path "$w") && [[ -z $hp ]]; then
          report "repo:$(tilde "$w")" FAIL "not gated (no global gate; give it a core.hooksPath, e.g. a hooks manager, then push-gate.sh shim $(tilde "$w") --yes; or push-gate.sh install --global-hooks --yes)"
          bad=1; continue
        fi
        hp=$(hooks_path "$w") && [[ $hp == "$ghp" ]] && continue
        check_repo "$w" || bad=1
      done <<<"$r"$'\n'"$wts"
    done <<<"$list"
  fi
  exit "$bad"
}

cmd_gate_check() {
  local dir=${1:-.} bad=0
  load_settings || { echo "push-gate: the settings can't be read" >&2; exit 2; }
  pats=$(mktemp) || exit 2; trap 'rm -f "$pats"' EXIT
  git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || { echo "push-gate: $(tilde "$(cd "$dir" 2>/dev/null && pwd || echo "$dir")") is not a git repository" >&2; exit 2; }
  if [[ $(hooks_path "$dir") == "$(global_hooks_path)" ]]; then check_global || bad=1; fi
  check_dispatcher || bad=1
  check_denylist || bad=1
  check_gitleaks || bad=1
  check_repo "$(cd "$dir" && pwd)" || bad=1
  exit "$bad"
}

cmd_status() {
  [[ ${1:-} == --json ]] || usage
  load_settings || exit 2
  pats=$(mktemp) || exit 2; trap 'rm -f "$pats"' EXIT
  local i=false d=false
  # Installed: the gate's copy is current and either the global core.hooksPath is the gate or the
  # install was --repo-hooks-only (the shims are then the repositories' business, in --doctor).
  if [[ $(gate_mode) == repo ]] || check_global >/dev/null; then check_dispatcher >/dev/null && i=true; fi
  check_denylist >/dev/null && d=true
  printf '{"installed":%s,"denylist":%s}\n' "$i" "$d"
}

cmd_install() {
  local yes=0 hp globalhooks=0 reponly=0 a
  for a in "$@"; do
    case $a in --yes) yes=1 ;; --global-hooks) globalhooks=1 ;; --repo-hooks-only) reponly=1 ;; *) usage ;; esac
  done
  ((globalhooks && reponly)) && usage
  load_settings || { echo "push-gate: the settings can't be read" >&2; exit 1; }
  pats=$(mktemp) || exit 1; trap 'rm -f "$pats"' EXIT
  local p owner=0
  p=$(denylist_problem)
  [[ -z $p ]] || { echo "owner step: $p. Put the push-gate denylist at $(tilde "$denylist") (one extended regex per line), then run this again."; owner=1; }
  p=$(gitleaks_problem)
  [[ -z $p ]] || { echo "owner step: $p."; owner=1; }
  ((owner)) && exit 78
  if ((!reponly)); then
    hp=$(git config --global core.hooksPath 2>/dev/null)
    if [[ -n $hp && ${hp%/} != "$GATE_DIR/push-gate/hooks" ]]; then
      echo "push-gate: the global core.hooksPath is already $(tilde "$hp"); not replacing it (the owner decides)" >&2
      exit 1
    fi
    if ((!globalhooks)) && [[ ${hp%/} != "$GATE_DIR/push-gate/hooks" ]]; then
      echo "push-gate: install would set the global core.hooksPath, which makes git skip every repository's own hooks: a clone whose pushes rely on its own reviewed pre-push hook is then refused. Nothing changed. To gate every repository: push-gate.sh install --global-hooks --yes. To keep per-repository hooks: push-gate.sh install --repo-hooks-only --yes, then push-gate.sh shim REPO --yes in each repository." >&2
      exit 1
    fi
  fi
  echo "copy the gate to $(tilde "$GATE_DIR")"
  ((reponly)) || echo "git config --global core.hooksPath $(tilde "$GATE_DIR/push-gate/hooks")"
  ((yes)) || { echo "(dry run: nothing changed; --yes to do it)"; exit 0; }
  local new=$GATE_DIR.new.$$
  if ! { rm -rf "$new" && mkdir -p "$new/push-gate" "$new/lib" &&
    cp -R "$root/push-gate/." "$new/push-gate/" && cp "$root/lib/settings.sh" "$new/lib/" &&
    head -c 64 "$gitleaks.sha256" > "$new/gitleaks.sha256" && printf '%s\n' "$root" > "$new/source" &&
    if ((reponly)); then printf 'repo\n' > "$new/mode"; else printf 'global\n' > "$new/mode"; fi; }; then
    echo "push-gate: install failed (the copy); the installed gate is unchanged" >&2; rm -rf "$new"; exit 1
  fi
  # The switch is two renames, and a failure between them puts the old copy back: git runs no
  # hooks at all from a core.hooksPath that doesn't exist, so a missing gate dir is no gate. An
  # install that stopped between them left only the .old copy: that is the gate, put it back.
  if [[ ! -e $GATE_DIR && -e $GATE_DIR.old ]]; then mv "$GATE_DIR.old" "$GATE_DIR" || exit 1; fi
  if ! { rm -rf "$GATE_DIR.old" && { [[ ! -e $GATE_DIR ]] || mv "$GATE_DIR" "$GATE_DIR.old"; }; }; then
    echo "push-gate: install failed (moving the old copy aside)" >&2; rm -rf "$new"; exit 1
  fi
  if ! mv "$new" "$GATE_DIR"; then
    [[ ! -e $GATE_DIR.old ]] || mv "$GATE_DIR.old" "$GATE_DIR"
    echo "push-gate: install failed; the installed gate is unchanged" >&2; rm -rf "$new"; exit 1
  fi
  rm -rf "$GATE_DIR.old"
  if ((!reponly)); then
    git config --global core.hooksPath "$GATE_DIR/push-gate/hooks" || { echo "push-gate: install failed (git config)" >&2; exit 1; }
  fi
  echo "installed: $(gate_version)"
}

cmd_shim() {
  local dir=${1:-} yes=0 hp top hook
  [[ -n $dir ]] || usage
  case ${2:-} in --yes) yes=1 ;; '') ;; *) usage ;; esac
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || { echo "push-gate: not a git repository" >&2; exit 1; }
  hp=$(hooks_path "$dir") || { echo "push-gate: can't read the repository's git config" >&2; exit 1; }
  if [[ $hp == "$GATE_DIR/push-gate/hooks" || ( -z $hp && $(global_hooks_path) == "$GATE_DIR/push-gate/hooks" ) ]]; then
    echo "no core.hooksPath of its own: the global gate covers this repository; nothing to do"; exit 0
  fi
  # A hooks dir is the repository's to edit when its own config sets it (local, with includes, or
  # worktree) or when it lies inside the repository. A hooks dir outside the repository that its
  # own config does not set is shared by every repository and belongs to another tool.
  # "Inside" is textual: a path with a ".." component is outside, and a symlinked path may not match $top.
  local lrc own=0
  git -C "$dir" config --local --includes --get core.hooksPath >/dev/null 2>&1; lrc=$?
  case $lrc in 0) own=1 ;; 1) ;; *) echo "push-gate: can't read the repository's git config" >&2; exit 1 ;; esac
  # a worktree-scoped value is the repository's own too; errors (extension off) mean not set
  ((own)) || { git -C "$dir" config --worktree --get core.hooksPath >/dev/null 2>&1 && own=1; }
  if ((!own)) && [[ -n $hp && ( $hp/ != "$top"/* || $hp/ == *"/../"* ) ]]; then
    echo "push-gate: $(tilde "$top") is not gated: its core.hooksPath ($(tilde "$hp")) is not set by the repository itself (it comes from the global or system git config, or an include), so it is shared by every repository. Nothing changed: the global core.hooksPath belongs to another tool; push-gate will not edit it. Set a repository core.hooksPath (e.g. a hooks manager), then push-gate.sh shim $(tilde "$top") --yes." >&2
    exit 1
  fi
  if [[ -z $hp ]]; then
    echo "push-gate: $(tilde "$top") is not gated: it has no core.hooksPath and there is no global gate, so pushes from it skip the gate. Nothing changed. Either push-gate.sh install --global-hooks --yes (gates every repository, but git then skips every repository's own hooks), or set a repository core.hooksPath (e.g. a hooks manager), then push-gate.sh shim $(tilde "$top") --yes." >&2
    exit 1
  fi
  hook=$hp/pre-push
  if has_shim "$hook"; then echo "the shim is already in $(tilde "$hook")"; exit 0; fi
  if [[ ! -e $hook ]]; then
    echo "write $(tilde "$hook"): the shim"
    ((yes)) || { echo "(dry run: nothing changed; --yes to do it)"; exit 0; }
    mkdir -p "$hp" && printf '#!/bin/sh\n%s\n' "$SHIM_LINE" > "$hook" && chmod +x "$hook" || exit 1
  elif head -1 "$hook" | grep -Eq "$SHELL_SHEBANG"; then
    echo "add the shim as line 2 of $(tilde "$hook") (a shell script: the shim runs first)"
    ((yes)) || { echo "(dry run: nothing changed; --yes to do it)"; exit 0; }
    { head -1 "$hook" && printf '%s\n' "$SHIM_LINE" && tail -n +2 "$hook"; } > "$hook.crewkit-new" &&
      chmod +x "$hook.crewkit-new" && mv "$hook.crewkit-new" "$hook" || exit 1
  else
    [[ ! -e $hook.chained ]] || { echo "push-gate: $(tilde "$hook.chained") already exists; not overwriting it" >&2; exit 1; }
    echo "move $(tilde "$hook") to pre-push.chained, and write a shim that runs the gate, then it"
    ((yes)) || { echo "(dry run: nothing changed; --yes to do it)"; exit 0; }
    # shellcheck disable=SC2016  # $0 and $@ are the shim's, at run time
    mv "$hook" "$hook.chained" &&
      printf '#!/bin/sh\n%s\nexec "$(dirname "$0")/pre-push.chained" "$@"\n' "$SHIM_LINE" > "$hook" && chmod +x "$hook" || exit 1
  fi
  echo "shimmed: pushes from $(tilde "$top") now go through the gate"
}

# doctor-watch: run --doctor and compare its FAIL set, and its exempt line, with the last run's.
# Only a change sends a pointer: "push-gate: N FAIL: <ids>", "push-gate: ok", "push-gate: doctor
# error (exit N)", "the exempt file changed: <counts>", "the vendored file changed: <counts>"
# and "the record rules file changed: <count>", joined with "; " when more than one changes.
# The message is the notify command's last argument; a notify that fails isn't recorded, so the
# next run sends it again. Exit: 0 healthy, 1 a FAIL, 2 the doctor's own error.
cmd_doctor_watch() {
  local out rc state prev=ok prev_ex='' prev_vd='' prev_rr='' ex vd rr line n ids=() parts=() pointer f
  load_settings || { echo "push-gate: the settings can't be read" >&2; exit 2; }
  out=$("$0" --doctor 2>/dev/null); rc=$?
  while IFS= read -r line; do
    [[ $line == *" FAIL "* ]] && ids+=("${line%% *}")
  done <<<"$out"
  # 0 is healthy, 1 with FAIL lines a FAIL; anything else (2, 127 for a missing command, 137 or
  # 143 for a signal, 1 with no FAIL line) is the doctor's own error, never ok.
  if ((rc == 0)); then state="ok"; pointer="ok"
  elif ((rc == 1 && ${#ids[@]})); then
    state=$(printf '%s\n' "${ids[@]}" | LC_ALL=C sort | paste -sd' ' -)
    n=${#ids[@]}; pointer="$n FAIL: $state"
  else state="error $rc"; pointer="doctor error (exit $rc)"; rc=2
  fi
  f=$HOME/.local/state/crewkit/push-gate-doctor.state
  if [[ -r $f ]]; then { IFS= read -r prev; IFS= read -r prev_ex; IFS= read -r prev_vd; IFS= read -r prev_rr; } < "$f" || true; fi
  ex=$(sed -n 's/^exempt ok //p' <<<"$out")
  [[ -n $ex ]] || ex=$prev_ex   # no exempt line this run (an error): nothing to compare
  vd=$(sed -n 's/^vendored ok //p' <<<"$out")
  [[ -n $vd ]] || vd=$prev_vd   # no vendored line this run (a FAIL or an error): nothing to compare
  rr=$(sed -n 's/^records ok //p' <<<"$out")
  [[ -n $rr ]] || rr=$prev_rr   # the same for the records line
  [[ $state != "$prev" ]] && parts+=("$pointer")
  [[ -n $prev_ex && $ex != "$prev_ex" ]] && parts+=("the exempt file changed: ${ex% (sha256 *}")
  [[ -n $prev_vd && $vd != "$prev_vd" ]] && parts+=("the vendored file changed: ${vd% (sha256 *}")
  [[ -n $prev_rr && $rr != "$prev_rr" ]] && parts+=("the record rules file changed: ${rr%, *}")
  if ((${#parts[@]})); then
    pointer="push-gate: ${parts[0]}"
    for ((n = 1; n < ${#parts[@]}; n++)); do pointer+="; ${parts[n]}"; done
    if [[ -n $notify ]]; then
      sh -c "$notify \"\$1\"" sh "$pointer" >/dev/null 2>&1 ||
        { echo "push-gate: notify failed; not recorded, the next run tries again" >&2; exit "$rc"; }
    else
      echo "$pointer"
    fi
  fi
  if [[ $state != "$prev" || $ex != "$prev_ex" || $vd != "$prev_vd" || $rr != "$prev_rr" ]]; then
    mkdir -p "${f%/*}" && printf '%s\n%s\n%s\n%s\n' "$state" "$ex" "$vd" "$rr" > "$f.new" && mv "$f.new" "$f"
  fi
  exit "$rc"
}

# xml VALUE: VALUE for a plist <string>. sd VALUE [exec]: VALUE inside a systemd unit's double
# quotes: \ and " escaped, % doubled (a specifier), and for ExecStart (exec) $ doubled too.
xml() { local v=$1 a='&amp;' l='&lt;' g='&gt;' q='&quot;'; v=${v//&/"$a"}; v=${v//</"$l"}; v=${v//>/"$g"}; v=${v//\"/"$q"}; printf '%s' "$v"; }
sd() { local v=$1 b="\\\\" q='\"' pc='%%' dl='$$'; v=${v//\\/"$b"}; v=${v//\"/"$q"}; v=${v//%/"$pc"}; [[ ${2:-} == exec ]] && v=${v//\$/"$dl"}; printf '%s' "$v"; }

# schedule: write the hourly unit for this OS from push-gate/templates, pointing at the installed
# gate, and load it. Dry run without --yes.
cmd_schedule() {
  local yes=0 gate=$GATE_DIR/push-gate/push-gate.sh t=$root/push-gate/templates os dir f
  case ${1:-} in --yes) yes=1 ;; '') ;; *) usage ;; esac
  [[ -x $gate ]] || { echo "owner step: install the gate first (push-gate.sh install --global-hooks --yes, or --repo-hooks-only)"; exit 78; }
  # fill TEMPLATE ESCAPE: the template with each @…@ value made safe by ESCAPE (xml for the plist,
  # sd for a systemd unit), in bash, not sed: a value's & | \ can't corrupt it. PATH keeps only
  # absolute entries: the job runs with no working directory of its own.
  local d sp=''
  IFS=: read -ra d <<<"$PATH"
  for f in "${d[@]}"; do [[ $f == /* ]] && sp+=${sp:+:}$f; done
  fill() {
    local t; t=$(<"$1") || return 1
    t=${t//@GATE@/"$("$2" "$gate" exec)"}; t=${t//@PATH@/"$("$2" "$sp")"}
    t=${t//@LOG@/"$("$2" "$HOME/.local/state/crewkit/push-gate-doctor.log")"}
    printf '%s\n' "$t"
  }
  os=$(uname -s)
  case $os in
    Darwin)
      dir=$HOME/Library/LaunchAgents f=$dir/com.crewkit.push-gate-doctor.plist
      echo "write $(tilde "$f"), then: launchctl bootstrap gui/$(id -u) $(tilde "$f")"
      ((yes)) || { echo "(dry run: nothing changed; --yes to do it)"; exit 0; }
      mkdir -p "$dir" "$HOME/.local/state/crewkit" && fill "$t/com.crewkit.push-gate-doctor.plist" xml > "$f" || exit 1
      launchctl bootout "gui/$(id -u)/com.crewkit.push-gate-doctor" 2>/dev/null || true
      launchctl bootstrap "gui/$(id -u)" "$f" || exit 1 ;;
    Linux)
      dir=$HOME/.config/systemd/user
      echo "write $(tilde "$dir")/crewkit-push-gate-doctor.{service,timer}, then: systemctl --user enable --now crewkit-push-gate-doctor.timer"
      ((yes)) || { echo "(dry run: nothing changed; --yes to do it)"; exit 0; }
      mkdir -p "$dir" && fill "$t/crewkit-push-gate-doctor.service" sd > "$dir/crewkit-push-gate-doctor.service" &&
        fill "$t/crewkit-push-gate-doctor.timer" sd > "$dir/crewkit-push-gate-doctor.timer" || exit 1
      systemctl --user daemon-reload || exit 1
      systemctl --user enable --now crewkit-push-gate-doctor.timer || exit 1 ;;
    *) echo "push-gate: no scheduler for $os (macOS and Linux)" >&2; exit 1 ;;
  esac
  echo "scheduled: the push gate's doctor runs hourly"
}

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0" >&2; exit 64; }

case ${1:-} in
  hook) shift; cmd_hook "$@" ;;
  install) shift; cmd_install "$@" ;;
  status) shift; cmd_status "$@" ;;
  --doctor) shift; cmd_doctor "$@" ;;
  gate-check) shift; cmd_gate_check "$@" ;;
  shim) shift; cmd_shim "$@" ;;
  doctor-watch) shift; cmd_doctor_watch "$@" ;;
  schedule) shift; cmd_schedule "$@" ;;
  record) shift; cmd_record "$@" ;;
  record-status) shift; cmd_record_status "$@" ;;
  record-check) shift; cmd_record_check "$@" ;;
  *) usage ;;
esac
