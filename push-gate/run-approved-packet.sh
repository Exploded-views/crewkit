#!/bin/bash -p
# run-approved-packet.sh: run a packet's INSTALL only when the packet proves that the bytes about to
# run are the bytes a final review named.
#
#   run-approved-packet.sh --check <packet-dir>               every check, then print and stop (rc 0)
#   run-approved-packet.sh --sums <sha256-of-SHA256SUMS> <packet-dir>   the real run
#
# PACKET LAYOUT (a flat folder: no subfolders, no symlinks, no other files)
#   PACKET.md    the human description; has one line `Packet author: <name>` and one line starting
#                `Global settings:` (see GLOBAL SETTINGS below)
#   INSTALL      the install lines, a bash script run once
#   <payload>    any files INSTALL installs
#   SHA256SUMS   `<64 hex>  <name>` per line, as `shasum -a 256` writes it. It lists PACKET.md, INSTALL
#                and every payload file; it does not list itself or REVIEW.md. A name may not hold a
#                slash, may not start with a dot or a dash, and may not be listed twice.
#   REVIEW.md    the final review, saved by the operator. It must:
#                  - name the sha256 of every listed file, each as a whole word (not inside a longer
#                    hex run);
#                  - have a line `Reviewer model: claude-opus-<id>`;
#                    (accepting only this model family is a choice of this script)
#                  - have a line `Reviewer: <name>` that differs from PACKET.md's `Packet author: <name>`;
#                  - end with the verdict: its LAST line that starts with `Verdict:` must be exactly
#                    `Verdict: MERGE` (no trailing space, no CR).
#
# GLOBAL SETTINGS (a lint, run by --check and by the real run before INSTALL could run)
#   PACKET.md must have a line starting `Global settings:`. Its section is that line's text after the
#   colon plus the lines under it that are blank or start with `- ` or `* ` (it ends at the first
#   other line):
#       Global settings: none
#   or
#       Global settings:
#       - git config --global core.hooksPath
#       - launchctl
#   The runner reads INSTALL's text one physical line at a time (lines are not joined; a line that
#   ends in a backslash is refused, naming its line number; a line with an unclosed quote, $( or
#   backtick is refused too, naming its line number: write each command on one line with its quotes
#   and substitutions closed, so a newline inside quotes cannot carry a command across lines; the
#   same refusal hits a lone apostrophe in a here-doc body). Each line is read three ways:
#     view 0  as written;
#     view 1  with the separators inside quotes removed (; & | ( ) and the backtick, dropped only
#             inside '...' and "..." spans, left to right);
#     view 2  nesting-aware: one walk over the line tracks quotes and $( ) and backtick depth, and
#             only a ; & && || | at the top level (outside any quote, $( ) or backtick) splits a
#             command, so a $(cd .. && pwd) between git and config does not hide the write;
#   full-line comments are read too; redirections like 2>&1 are kept whole; the line is split into
#   commands at ; & && || | (views 0 and 1 also at ( ) and backticks; view 2 has no other split);
#   a trailing comment is not cut off. What is looked for:
#   `git [options] config ... --global|--system` (or --g/--s and longer prefixes)
#   `<key>` (named by the key, with quotes, backslashes, parentheses and backticks stripped), `defaults write <domain>` (the domain),
#   `launchctl`, `crontab`, any word holding settings.json that ends there or goes on with a
#   character outside [A-Za-z0-9_.-] (named `settings.json`; a read counts as a use), `--global-hooks` (named
#   `core.hooksPath`) and a `*-hook.py --install` or --inst... (named `settings.json`). Each one found must appear
#   in the section's text, and none may be found when the section says `none`; otherwise the packet is
#   refused. Raw-text backstop: a line whose raw text holds git, a `config` word and a global scope
#   word (--global, --system or a prefix), where no view named anything for that line, is refused as
#   `git config --global` (declare that item, or write the command plainly): it catches
#   `g=git; $g config --global ...`. View 2 and the backstop can refuse a local config whose line also
#   has a --global word elsewhere (`git config core.x v ; npm i --global foo`, or a --global inside a
#   $( ) value): declare `git config --global` or split the line.
#   This is a lint, not proof: it reads INSTALL's text only, so a write that the text hides, or
#   that another file or program makes, can get past it. Reads, comments (whole or trailing text)
#   and here-doc bodies can count as uses (a false refusal). The reviewer still reads INSTALL.
#   Changes to the global git settings files are also looked for after INSTALL returns, by the
#   global git settings fingerprint (RUN ORDER 7); a write made after that is not seen (see LIMITS).
#
# RUN ORDER
#   1. usage (rc 2 for any other argument form);
#   2. the packet dir is a real directory, not a symlink. A real run then reads the ledger directory
#      from its config file (see LEDGER CONFIG), before anything is copied or run;
#   3. a private copy (mktemp -d, mode 700), entered once with cd -P and checked (ours, mode 700,
#      empty), then filled with every regular, non-symlink entry, made with cat; subfolders and
#      symlinks are refused; every later check, hash and the INSTALL run use that directory as `.`;
#   4. the after-copy seam (T_AFTER_COPY, a no-op by default; tests use it to change the original);
#   5. every check, on the COPY only (the original is never read again); every problem is printed as
#      `run-approved-packet: REFUSED: ...` and all checks finish first, so one run lists every problem;
#   6. --check: print `sums: <sha>`, `review: <sha>` and `would run INSTALL (<n> file(s))`, exit 0;
#   7. a real run, one sequence:
#      a. the tools git, sort, tr and shasum must exist (else REFUSED, rc 1, nothing run);
#      b. the --sums value must equal the copy's SHA256SUMS sha, so the go names the exact bytes
#         (checked in step 5); the ledger directory must exist and the ledger file be writable;
#      c. the "before" fingerprint of the global git settings is taken (see GLOBAL GIT FINGERPRINT);
#         if it cannot be read, refuse and run nothing, so a refusal leaves no ledger line;
#      d. append the BEFORE ledger line (if that fails, refuse and run nothing), then print the
#         `copy:`, `sums:` and `review:` lines;
#      e. run INSTALL from the copy with a clean environment and stdin from /dev/null, as the leader
#         of its own process group (job control, so its group id is its pid); keep its rc;
#      f. send KILL to that whole group, so a process INSTALL left running in the group cannot write
#         after the next step; wait up to about one second for the group to be gone, and if it still
#         exists with a member that is not a zombie (see LIMITS), record the undeclared name
#         `(install process group did not exit)`;
#      g. take the "after" fingerprint and compare it with the "before" one;
#      h. append the AFTER line with rc=<n> and git-settings=<ok|UNDECLARED:<n>>;
#      i. print one `run-approved-packet: REFUSED: undeclared global git setting changed: <name>`
#         line per changed name that PACKET.md's Global settings section does not declare as
#         `git config --global <name>` (see the name rules below);
#      j. print `run-approved-packet: ran INSTALL (sha <sha>) rc=<n>` (always last);
#      k. exit with INSTALL's rc, or 3 when an undeclared change was found.
#   GLOBAL GIT FINGERPRINT (steps c and g). It covers a set of files, each read on its own with
#      `git config --file <path> --no-includes --list -z` (git follows no include: the runner's own
#      walk is the only include logic; each included file is a member of its own), in INSTALL's
#      environment (env -i, HOME from the passwd database). The set
#      is built fresh for each snapshot: ~/.gitconfig and ~/.config/git/config, then breadth-first
#      every file named by an include.path or includeIf.<anything>.path value of a member, whatever
#      the condition (a leading ~/ is the home, a relative path is relative to the directory of the
#      file that names it; any other value starting with ~ (`~name/`) or with %( (`%(prefix)/`) is
#      a failure, because the runner does not expand it), at most 50 members; more than 50 is a
#      failure. (Some git versions, for example 2.54, also refuse an include path they cannot expand when
#      they parse a file; the runner does not rely on that: its own rules refuse ~name/ and
#      %(prefix)/ and cap the walk at 50 files.) A member that does not
#      exist is recorded as absent; a member that exists and cannot be read is a failure. Each
#      member gives one line for the member (its position in the walk and a hash of absent or
#      present) and one line per setting: the name and a sha256 of the member's path hash with the
#      value (or with "no value"), so a setting moved from one file to another counts as a change.
#      Paths and values are never printed or recorded: the snapshot lives only in shell variables,
#      as hash text. No file is written.
#      A name is changed when its sequence of hashes differs (added, removed, changed, moved or
#      reordered). When only a member's absent/present line changed (a file appeared or vanished
#      with no setting in it), the name `(global git config files)` is reported; it cannot be
#      declared. An unreadable "after" snapshot is reported as `(unreadable global git settings)`.
#      Name rules: a name is declared when a line of the section holds `git config --global <name>`
#      as a whole item, with the section and key compared without case and the subsection exactly
#      (user.name is not matched by user.namex). A name holding a tab is never declared and is
#      reported as `(name holding a tab)` (inside the snapshot such a name is replaced by a hash of
#      itself, so the tab never splits a snapshot line). A name is printed as is only when it holds
#      nothing outside A-Z a-z 0-9 . _ - ; otherwise it is printed as
#      <section>.<first 8 hex of sha256 of the subsection>.<key> (a name with no subsection that
#      still fails the test is printed as `(unprintable name <8 hex>)`), so a credential in a URL
#      subsection never reaches the output.
#   A refusal exits 1, usage exits 2, an undeclared global git change exits 3. The copy is left in place (no rm) so the bytes that ran can be
#   inspected afterwards; its path is printed and recorded in the ledger.
#   INSTALL runs with the checked copy as its cwd and must name payload files as ./name. PACKET_COPY
#   is information only: it is a path string that is looked up again, so do not read files through it.
#
# LEDGER: one TSV line before INSTALL and one after, appended to <ledger dir>/run-approved-packet.tsv.
#   Fields: UTC time, packet path, SHA256SUMS sha, REVIEW.md sha, INSTALL sha, copy path; the AFTER
#   line adds two more fields, rc=<n> and git-settings=ok or git-settings=UNDECLARED:<n>. The ledger dir is created by nobody here: it must exist. Its path comes from the
#   config file below.
#
# LEDGER CONFIG: <passwd home>/.config/crewkit/run-approved-packet-ledger (the passwd database, never
#   $HOME or an XDG variable). It holds the ledger directory's path on one line; empty lines and lines
#   that start with # are skipped, and exactly one other line must remain. It counts only as a regular
#   file, not a symlink, owned by the user who runs this script and not writable by group or others.
#   The path starts with /, has no .. part and no control character, and has no blank at its start or
#   end (blanks inside it are fine). With no such file, or a bad one, a real run is refused (rc 1) and
#   the line's value is never printed. --check does not look at the ledger, so it does not read it.
#
# LIMITS
#   - Model evidence: the `Reviewer model` line is declared by the packet's author, so this runner
#     proves consistency, not the model. The defense is that the author and the caller are different
#     sessions, and that the review is checked later.
#   - INSTALL runs under `env -i` with PATH=/usr/bin:/bin:/usr/sbin:/sbin: no Homebrew directories.
#     INSTALL commands must use absolute paths for anything outside those directories.
#   - Not enforced here: other processes of the same user are outside what the runner defends.
#   - Install path: a permission allow rule trusts THIS script's path. Install it where no session can
#     write (not in a repo checkout, not in a directory a session owns), or the rule trusts whatever
#     is put there.
#   - The runner reads and hashes; it uses no network and removes nothing. It writes only inside its
#     private copy and to the ledger file.
#   - The global git fingerprint detects; it does not undo. It covers the file set described under
#     GLOBAL GIT FINGERPRINT (both global files and every include and includeIf target whose path
#     is absolute, relative or starts with ~/, recursively, capped at 50), not files git does not
#     read. An include path that starts with ~name/ or %(prefix)/ fails closed (rc 1 before INSTALL,
#     rc 3 after it).
#   - Background writers: INSTALL's process group is KILLed before the "after" snapshot. The KILL
#     does not reach every process that INSTALL can start or ask to work, and the fingerprint cannot
#     see a write made after the "after" snapshot. If the group still exists after the bounded wait
#     and has a member that is not a zombie (or ps is missing, fails or does not list the group),
#     the run records `(install process group did not exit)` as undeclared. On a host whose PID 1
#     does not reap, zombies of INSTALL's group are not counted.
#   - No terminal: INSTALL runs in a background process group and has no terminal. A step that reads
#     /dev/tty (a sudo, passphrase or credential prompt) is stopped, and the run hangs until it is
#     killed. Write INSTALL with no prompts.
#   - argv: the paths of the files read (the home path and the include targets) appear in git's
#     argv, visible in ps. Values never do.
#   - The "after" snapshot has no timeout: if it hangs, it fails closed (no AFTER line, no refusal
#     line).
#   - System git settings are not covered. The caller's XDG_CONFIG_HOME and GIT_CONFIG_GLOBAL are
#     not used, because INSTALL runs under env -i with only HOME set.
#   - rc 3 can also be INSTALL's own rc: only the ledger's git-settings field tells them apart.

PATH=/usr/bin:/bin
export PATH
unset CDPATH BASH_ENV ENV
IFS=$' \t\n'
LC_ALL=C
export LC_ALL

# seams: a test rewrites ONLY these six lines in a private copy of this script
#   T_LEDGER_DIR  the ledger directory (empty: the one the config file names)
#   T_CONFIG_DIR  the folder of the config file (empty: .config/crewkit under the passwd home)
#   T_UID         the user id the config file's owner is compared with, and nothing else (empty:
#                 `/usr/bin/id -u`)
#   T_AFTER_COPY  a command run after the copy is made (a no-op by default)
#   T_PWID        the command used in place of /usr/bin/id for `-P` only (empty: /usr/bin/id)
#   T_OS          the OS name used in place of `uname -s` for the home lookup only (empty: uname -s)
T_LEDGER_DIR=
T_CONFIG_DIR=
T_UID=
T_AFTER_COPY=:
T_PWID=
T_OS=

case $- in
  *p*) ;;
  *) echo "run-approved-packet: must run under bash -p" >&2; exit 2 ;;
esac

# absolute tool paths: a planted PATH never matters
SHASUM=/usr/bin/shasum; [ -x "$SHASUM" ] || SHASUM=/usr/bin/sha256sum
CAT=/bin/cat
CHMOD=/bin/chmod
DATE=/bin/date
MKTEMP=/usr/bin/mktemp
ENVBIN=/usr/bin/env
BASHBIN=/bin/bash
IDBIN=/usr/bin/id
UNAMEBIN=/usr/bin/uname
LSBIN=/bin/ls
STATBIN=/usr/bin/stat
GETENT=/usr/bin/getent
GITBIN=/usr/bin/git
SORTBIN=/usr/bin/sort
TRBIN=/usr/bin/tr
SLEEPBIN=/bin/sleep
PSBIN=/bin/ps

usage() {
  echo "usage: run-approved-packet.sh --check <packet-dir> | --sums <sha256 of SHA256SUMS> <packet-dir>" >&2
  exit 2
}

re_hex64='^[0-9a-f]{64}$'
mode=
want_sums=
dir=
if [ $# -eq 2 ] && [ "$1" = --check ]; then
  mode=check
  dir=$2
elif [ $# -eq 3 ] && [ "$1" = --sums ]; then
  mode=real
  want_sums=$2
  dir=$3
  [[ $want_sums =~ $re_hex64 ]] || usage
else
  usage
fi

problems=0
bad() { printf 'run-approved-packet: REFUSED: %s\n' "$*"; problems=$((problems + 1)); }
die() { bad "$@"; echo "run-approved-packet: nothing was run"; exit 1; }

# sha_of FILE: the sha256 of FILE's bytes, 64 hex, or return 1
sha_of() {
  local o
  if [ "${SHASUM##*/}" = shasum ]; then
    o=$("$SHASUM" -a 256 < "$1") || return 1
  else
    o=$("$SHASUM" < "$1") || return 1
  fi
  o=${o%% *}
  [[ $o =~ $re_hex64 ]] || return 1
  printf '%s' "$o"
}

# hash_str TEXT: the sha256 of TEXT, 64 hex (TEXT goes through a builtin printf and a pipe, never argv)
hash_str() {
  local o
  if [ "${SHASUM##*/}" = shasum ]; then
    o=$(set -o pipefail; printf '%s' "$1" | "$SHASUM" -a 256) || return 1
  else
    o=$(set -o pipefail; printf '%s' "$1" | "$SHASUM") || return 1
  fi
  o=${o%% *}
  [[ $o =~ $re_hex64 ]] || return 1
  printf '%s' "$o"
}

# gsn_member FILE FILE-SHA: reads ONE config file on its own (--no-includes: no include is followed), with INSTALL's
# environment, and writes to stdout (which the caller captures into a variable; nothing is shown):
#   - one line `<name><TAB><sha256 of "F:<FILE-SHA>\nv:<value>" or "F:<FILE-SHA>\nn:">` per setting, in
#     file order (a valueless key is hashed as "n:", so it never collides with an empty value). A
#     name holding a tab is replaced by `@tab:<sha256 of the name>`, so a tab never splits a line;
#   - one line `@inc<TAB><resolved path>` per include.path / includeIf.<x>.path value (a leading ~/ is
#     the home, a relative path is relative to FILE's directory). A value with a newline fails, and so
#     does one starting with ~ (other than ~/) or with %( .
# Returns 1 when git cannot read FILE or the output is cut short.
gsn_member() {
  local gm_file=$1 gm_psha=$2 gm_rc
  "$ENVBIN" -i HOME="$home" PATH=/usr/bin:/bin:/usr/sbin:/sbin LANG=C \
    "$GITBIN" config --file "$gm_file" --no-includes --list -z 2>/dev/null | {
    gm_rec=
    while IFS= read -r -d '' gm_rec; do
      case $gm_rec in
        *$'\n'*)
          gm_nm=${gm_rec%%$'\n'*}
          gm_val=${gm_rec#*$'\n'}
          gm_hv=$(hash_str "F:$gm_psha"$'\n'"v:$gm_val") || exit 1
          ;;
        *)
          gm_nm=$gm_rec
          gm_val=
          gm_hv=$(hash_str "F:$gm_psha"$'\n'"n:") || exit 1
          ;;
      esac
      case $gm_nm in
        include.path|includeif.*.path)
          case $gm_val in
            '') ;;
            *$'\n'*) exit 1 ;;
            '~/'*) printf '@inc\t%s\n' "$home/${gm_val:2}" ;;
            '~'*) exit 1 ;;
            '%('*) exit 1 ;;
            /*) printf '@inc\t%s\n' "$gm_val" ;;
            *) printf '@inc\t%s\n' "${gm_file%/*}/$gm_val" ;;
          esac ;;
      esac
      case $gm_nm in
        *$'\t'*) gm_th=$(hash_str "$gm_nm") || exit 1; gm_nm="@tab:$gm_th" ;;
      esac
      printf '%s\t%s\n' "$gm_nm" "$gm_hv"
    done
    # a last record without its NUL would mean truncated output
    [ -z "$gm_rec" ] || exit 1
  }
  gm_rc=("${PIPESTATUS[@]}")
  [ "${gm_rc[0]}" = 0 ] && [ "${gm_rc[1]}" = 0 ]
}

# git_snapshot: sets gsn_out to the snapshot text of the global git settings, as INSTALL's git would
# read them, or returns 1 when they cannot be read. The text lives in a shell variable only (hash text,
# never a value, never a path). The file set is built fresh each time, breadth-first: ~/.gitconfig and
# ~/.config/git/config, then every include.path and includeIf.<x>.path target of each member that
# exists, at most 50 members (more is a failure). Lines: for each member `@file<TAB><position>
# <TAB><sha256 of "absent" or "present">`, and for a member that exists its settings (gsn_member).
# A member that does not exist gives only its absent line; one that exists and cannot be read fails.
git_snapshot() {
  local gsn_members gsn_i gsn_cur gsn_psha gsn_lines gsn_rest gsn_line gsn_p gsn_m gsn_dup gsn_abs gsn_pre
  gsn_abs=$(hash_str absent) || return 1
  gsn_pre=$(hash_str present) || return 1
  gsn_members=("$home/.gitconfig" "$home/.config/git/config")
  gsn_out=
  gsn_i=0
  while [ $gsn_i -lt ${#gsn_members[@]} ]; do
    gsn_cur=${gsn_members[$gsn_i]}
    if [ ! -e "$gsn_cur" ] && [ ! -L "$gsn_cur" ]; then
      gsn_out="$gsn_out@file"$'\t'"$gsn_i"$'\t'"$gsn_abs"$'\n'
    else
      gsn_psha=$(hash_str "$gsn_cur") || return 1
      gsn_out="$gsn_out@file"$'\t'"$gsn_i"$'\t'"$gsn_pre"$'\n'
      gsn_lines=$(gsn_member "$gsn_cur" "$gsn_psha") || return 1
      gsn_rest=$gsn_lines
      while [ -n "$gsn_rest" ]; do
        case $gsn_rest in
          *$'\n'*) gsn_line=${gsn_rest%%$'\n'*}; gsn_rest=${gsn_rest#*$'\n'} ;;
          *) gsn_line=$gsn_rest; gsn_rest= ;;
        esac
        case $gsn_line in
          '') ;;
          '@inc'$'\t'*)
            gsn_p=${gsn_line#'@inc'$'\t'}
            gsn_dup=0
            for gsn_m in "${gsn_members[@]}"; do
              [ "$gsn_m" != "$gsn_p" ] || gsn_dup=1
            done
            if [ $gsn_dup -eq 0 ]; then
              [ ${#gsn_members[@]} -lt 50 ] || return 1
              gsn_members+=("$gsn_p")
            fi
            ;;
          *) gsn_out="$gsn_out$gsn_line"$'\n' ;;
        esac
      done
    fi
    gsn_i=$((gsn_i + 1))
  done
  return 0
}

# git_group TEXT: stdout, one line per name `<name><TAB><hash>,<hash>...` (hashes in the snapshot's
# order); every stage of the pipeline must succeed
git_group() {
  local gg_rc
  printf '%s\n' "$1" | "$SORTBIN" -s -t $'\t' -k1,1 | {
    gg_n=
    gg_q=
    while IFS=$'\t' read -r gg_nm gg_h; do
      [ -n "$gg_nm" ] || continue
      if [ "$gg_nm" = "$gg_n" ]; then
        gg_q="$gg_q,$gg_h"
      else
        if [ -n "$gg_n" ]; then printf '%s\t%s\n' "$gg_n" "$gg_q"; fi
        gg_n=$gg_nm
        gg_q=$gg_h
      fi
    done
    if [ -n "$gg_n" ]; then printf '%s\t%s\n' "$gg_n" "$gg_q"; fi
  }
  gg_rc=("${PIPESTATUS[@]}")
  [ "${gg_rc[0]}" = 0 ] && [ "${gg_rc[1]}" = 0 ] && [ "${gg_rc[2]}" = 0 ]
}

# git_changed_names BEFORE AFTER: sets git_changed to a newline list of the names (each ended by a
# newline, the list also starting with one) whose sequence of hashes differs; returns 1 when a
# grouping fails (sort or the shell)
git_changed_names() {
  local gb ga gb_blob ga_blob n q gc_rest gc_line
  gb=$(git_group "$1") || return 1
  ga=$(git_group "$2") || return 1
  gb_blob=$'\n'"$gb"$'\n'
  ga_blob=$'\n'"$ga"$'\n'
  git_changed=$'\n'
  gc_rest=$ga
  while [ -n "$gc_rest" ]; do
    case $gc_rest in
      *$'\n'*) gc_line=${gc_rest%%$'\n'*}; gc_rest=${gc_rest#*$'\n'} ;;
      *) gc_line=$gc_rest; gc_rest= ;;
    esac
    [ -n "$gc_line" ] || continue
    n=${gc_line%%$'\t'*}
    q=${gc_line#*$'\t'}
    case $gb_blob in *$'\n'"$n"$'\t'"$q"$'\n'*) continue ;; esac
    case $git_changed in *$'\n'"$n"$'\n'*) ;; *) git_changed="$git_changed$n"$'\n' ;; esac
  done
  gc_rest=$gb
  while [ -n "$gc_rest" ]; do
    case $gc_rest in
      *$'\n'*) gc_line=${gc_rest%%$'\n'*}; gc_rest=${gc_rest#*$'\n'} ;;
      *) gc_line=$gc_rest; gc_rest= ;;
    esac
    [ -n "$gc_line" ] || continue
    n=${gc_line%%$'\t'*}
    q=${gc_line#*$'\t'}
    case $ga_blob in *$'\n'"$n"$'\t'"$q"$'\n'*) continue ;; esac
    case $git_changed in *$'\n'"$n"$'\n'*) ;; *) git_changed="$git_changed$n"$'\n' ;; esac
  done
  return 0
}

# git_lower TEXT: sets gl_out to TEXT in lower case (tr; a failing stage fails the call)
git_lower() {
  gl_out=$(set -o pipefail; printf '%s' "$1" | "$TRBIN" 'A-Z' 'a-z') || return 1
}

# git_canon NAME: sets gc_out to NAME with the section (up to the first dot) and the key (after the
# last dot) in lower case and the subsection (between them) exactly as it is
git_canon() {
  local gk_sec gk_rest gk_key gk_sub
  case $1 in
    *.*) ;;
    *) gc_out=$1; return 0 ;;
  esac
  gk_sec=${1%%.*}
  gk_rest=${1#*.}
  git_lower "$gk_sec" || return 1
  gk_sec=$gl_out
  case $gk_rest in
    *.*)
      gk_key=${gk_rest##*.}
      gk_sub=${gk_rest%.*}
      git_lower "$gk_key" || return 1
      gc_out="$gk_sec.$gk_sub.$gl_out"
      ;;
    *)
      git_lower "$gk_rest" || return 1
      gc_out="$gk_sec.$gl_out"
      ;;
  esac
}

# git_declared NAME: 0 when the Global settings section (gs_text) holds `git config --global NAME` as
# a whole item, 1 otherwise. The section and the key are compared without case, the subsection exactly
# (user.name is not matched by user.namex). A name holding a tab is never declared.
git_declared() {
  local gd_name=$1 gd_want gd_rest gd_tok gd_cand gd_c
  local gd_re='[Gg][Ii][Tt][[:space:]]+[Cc][Oo][Nn][Ff][Ii][Gg][[:space:]]+--[Gg][Ll][Oo][Bb][Aa][Ll][[:space:]]+([^[:space:]]+)'
  [ "${gs_none:-0}" -eq 0 ] || return 1
  case $gd_name in *$'\t'*) return 1 ;; esac
  git_canon "$gd_name" || return 1
  gd_want=$gc_out
  gd_rest=$gs_text
  while [[ $gd_rest =~ $gd_re ]]; do
    gd_tok=${BASH_REMATCH[1]}
    gd_rest=${gd_rest#*"${BASH_REMATCH[0]}"}
    gd_cand=${gd_tok:0:${#gd_name}}
    [ ${#gd_cand} -eq ${#gd_name} ] || continue
    git_canon "$gd_cand" || return 1
    [ "$gc_out" = "$gd_want" ] || continue
    gd_c=${gd_tok:${#gd_name}:1}
    case $gd_c in ''|*[!A-Za-z0-9_.-]*) return 0 ;; esac
  done
  return 1
}

# git_show NAME: sets gsh_out to the name as it may be printed: as is when it holds only A-Z a-z 0-9
# . _ -, else <section>.<first 8 hex of sha256 of the subsection>.<key>; a name with no subsection that
# still fails the test (or a hash that cannot be made) is `(unprintable name <8 hex>)` or, with no
# hash at all, `(unprintable name)`. A URL (and any credential in it) never reaches the output.
git_show() {
  local gw_n=$1 gw_sec gw_rest gw_key gw_sub gw_h
  case $gw_n in
    ''|*[!A-Za-z0-9._-]*) ;;
    *) gsh_out=$gw_n; return 0 ;;
  esac
  gsh_out=
  gw_sec=${gw_n%%.*}
  gw_rest=${gw_n#*.}
  case $gw_n in
    *.*.*)
      gw_key=${gw_rest##*.}
      gw_sub=${gw_rest%.*}
      case $gw_sec$gw_key in
        ''|*[!A-Za-z0-9._-]*) ;;
        *)
          if gw_h=$(hash_str "$gw_sub"); then
            gsh_out="$gw_sec.${gw_h:0:8}.$gw_key"
            return 0
          fi ;;
      esac ;;
  esac
  if gw_h=$(hash_str "$gw_n"); then
    gsh_out="(unprintable name ${gw_h:0:8})"
  else
    gsh_out="(unprintable name)"
  fi
  return 0
}

# ---- 2. the packet dir ----
while [ -n "${dir%/}" ] && [ "${dir%/}" != "$dir" ]; do dir=${dir%/}; done
case $dir in
  *$'\t'*|*$'\n'*) die "the packet path holds a tab or a newline" ;;
esac
if [ -L "$dir" ]; then die "$dir is a symlink, not a real directory"; fi
[ -d "$dir" ] || die "$dir is not a directory"
pdir=$(cd -P -- "$dir" 2>/dev/null && pwd -P) || die "cannot enter the directory $dir"
case $pdir in
  *$'\t'*|*$'\n'*) die "the packet path holds a tab or a newline" ;;
esac

is_darwin=0
if [ "$("$UNAMEBIN" -s)" = Darwin ]; then is_darwin=1; fi

# find_home: sets home from the passwd database; the caller's HOME is never read
find_home() {
  me=$("$IDBIN" -un) || die "cannot determine the user"
  home=
  os=$T_OS
  [ -n "$os" ] || os=$("$UNAMEBIN" -s)
  case $os in
    Darwin)
      # id -P prints the passwd entry: name:passwd:uid:gid:class:change:expire:gecos:home:shell
      out=$("${T_PWID:-$IDBIN}" -P "$me" 2>/dev/null) || out=
      out=${out%%$'\n'*}
      IFS=: read -r _f1 _f2 _f3 _f4 _f5 _f6 _f7 _f8 home _f10 <<< "$out"
      IFS=$' \t\n'
      ;;
    *)
      out=$("$GETENT" passwd "$me" 2>/dev/null) || out=
      out=${out%%$'\n'*}
      IFS=: read -r _f1 _f2 _f3 _f4 _f5 home _f7 <<< "$out"
      IFS=$' \t\n'
      ;;
  esac
  case $home in
    /?*) ;;
    *) die "cannot determine the home directory from the passwd database" ;;
  esac
}

# read_ledger_config: sets cfg_ledger_dir to the ledger directory the config file names, or refuses,
# naming the file. A line of the file is never printed.
read_ledger_config() {
  local cfg_dir cfg_file cfg_stat cfg_uid cfg_mode cfg_me cfg_text cfg_line cfg_count
  cfg_dir=$T_CONFIG_DIR
  [ -n "$cfg_dir" ] || cfg_dir=$home/.config/crewkit
  cfg_file=$cfg_dir/run-approved-packet-ledger
  if [ ! -e "$cfg_file" ] && [ ! -L "$cfg_file" ]; then
    die "the ledger directory is not set: put the ledger directory's path in $cfg_file"
  fi
  if [ -L "$cfg_file" ]; then die "$cfg_file is a symlink, so it does not count"; fi
  [ -f "$cfg_file" ] || die "$cfg_file is not a regular file, so it does not count"
  if [ "$is_darwin" = 1 ]; then
    cfg_stat=$("$STATBIN" -f '%u %p' "$cfg_file" 2>/dev/null) || cfg_stat=
  else
    cfg_stat=$("$STATBIN" -c '%u %a' "$cfg_file" 2>/dev/null) || cfg_stat=
  fi
  cfg_uid=${cfg_stat%% *}
  cfg_mode=000${cfg_stat#* }
  cfg_mode=${cfg_mode: -4}
  case $cfg_mode in
    [0-7][0-7][0-7][0-7]) ;;
    *) die "$cfg_file: cannot read its mode" ;;
  esac
  cfg_me=$T_UID
  [ -n "$cfg_me" ] || cfg_me=$("$IDBIN" -u) || die "$cfg_file: cannot determine the user id"
  [ "$cfg_uid" = "$cfg_me" ] || die "$cfg_file is not owned by the user who runs this, so it does not count"
  if [ $(( ${cfg_mode:2:1} & 2 )) -ne 0 ]; then die "$cfg_file is group-writable, so it does not count"; fi
  if [ $(( ${cfg_mode:3:1} & 2 )) -ne 0 ]; then die "$cfg_file is world-writable, so it does not count"; fi
  # one read of the whole file: it succeeds only when a NUL byte ends it early
  cfg_text=
  if IFS= read -r -d '' cfg_text < "$cfg_file"; then die "$cfg_file holds a NUL byte"; fi
  cfg_count=0
  cfg_ledger_dir=
  while [ -n "$cfg_text" ]; do
    case $cfg_text in
      *$'\n'*) cfg_line=${cfg_text%%$'\n'*}; cfg_text=${cfg_text#*$'\n'} ;;
      *) cfg_line=$cfg_text; cfg_text= ;;
    esac
    case $cfg_line in
      ''|'#'*) ;;
      *) cfg_count=$((cfg_count + 1)); cfg_ledger_dir=$cfg_line ;;
    esac
  done
  [ "$cfg_count" -eq 1 ] || die "$cfg_file must hold exactly one line besides empty lines and # lines"
  case $cfg_ledger_dir in
    /*) ;;
    *) die "$cfg_file does not hold an absolute path" ;;
  esac
  case $cfg_ledger_dir/ in
    */../*) die "$cfg_file holds a path with a .. part" ;;
  esac
  case $cfg_ledger_dir in
    *[[:cntrl:]]*) die "$cfg_file holds a path with a control character" ;;
  esac
  case $cfg_ledger_dir in
    *' ') die "$cfg_file holds a path that ends in a blank" ;;
  esac
}

# a real run needs the ledger: its directory is read before anything is copied or run
home=
cfg_ledger_dir=
if [ "$mode" = real ]; then
  find_home
  [ -n "$T_LEDGER_DIR" ] || read_ledger_config
fi

# ---- 3. the private copy ----
base=${TMPDIR:-}
if [ -z "$base" ]; then
  if [ "$is_darwin" = 1 ]; then base=/private/tmp; else base=/tmp; fi
fi
while [ -n "${base%/}" ] && [ "${base%/}" != "$base" ]; do base=${base%/}; done

# the copy base must be a real directory that only this user (or root) can change: owned by us or
# root, and not group- or other-writable unless the sticky bit is set. Nothing is made otherwise.
if [ -L "$base" ] || [ ! -d "$base" ]; then
  die "the copy base $base (TMPDIR) is unsafe: it is not a real directory (a symlink or missing)"
fi
me_uid=$("$IDBIN" -u) || die "the copy base $base (TMPDIR) is unsafe: cannot determine the user id"
if [ "$is_darwin" = 1 ]; then
  base_stat=$("$STATBIN" -f '%u %p' "$base" 2>/dev/null) || base_stat=
else
  base_stat=$("$STATBIN" -c '%u %a' "$base" 2>/dev/null) || base_stat=
fi
base_uid=${base_stat%% *}
base_mode=000${base_stat#* }
base_mode=${base_mode: -4}
case $base_uid in
  ''|*[!0-9]*) die "the copy base $base (TMPDIR) is unsafe: cannot read its owner" ;;
esac
case $base_mode in
  [0-7][0-7][0-7][0-7]) ;;
  *) die "the copy base $base (TMPDIR) is unsafe: cannot read its mode" ;;
esac
if [ "$base_uid" != "$me_uid" ] && [ "$base_uid" != 0 ]; then
  die "the copy base $base (TMPDIR) is unsafe: it is owned by uid $base_uid"
fi
if [ $(( ${base_mode:2:1} & 2 )) -ne 0 ] || [ $(( ${base_mode:3:1} & 2 )) -ne 0 ]; then
  if [ $(( ${base_mode:0:1} & 1 )) -eq 0 ]; then
    die "the copy base $base (TMPDIR) is unsafe: it is group- or other-writable without the sticky bit"
  fi
fi

copy=$("$MKTEMP" -d "$base/run-approved-packet.XXXXXXXX") || die "cannot make a private copy directory under $base"
[ -n "$copy" ] && [ -d "$copy" ] || die "cannot make a private copy directory under $base"
"$CHMOD" 700 "$copy" || die "cannot chmod the private copy $copy"
cd -P -- "$copy" || die "cannot enter the private copy $copy"
case $copy in
  *$'\t'*|*$'\n'*) die "the copy path holds a tab or a newline" ;;
esac

# Darwin: a copy made under a base with an inheritable ACL entry keeps it past chmod 700, and files
# made later inherit it. Strip every ACL from the copy, then refuse if one is still listed.
if [ "$is_darwin" = 1 ]; then
  "$CHMOD" -N . || die "the private copy $copy is unsafe: cannot clear its ACL"
  acl_list=$("$LSBIN" -led . 2>/dev/null) || die "the private copy $copy is unsafe: cannot list its ACL"
  case $acl_list in
    *$'\n'*) die "the private copy $copy is unsafe: it carries an ACL" ;;
  esac
fi

# from here on the copy is `.`: it must be ours, mode 700 and empty before anything is put in it
if [ "$is_darwin" = 1 ]; then
  dot_stat=$("$STATBIN" -f '%u %p' . 2>/dev/null) || dot_stat=
else
  dot_stat=$("$STATBIN" -c '%u %a' . 2>/dev/null) || dot_stat=
fi
dot_uid=${dot_stat%% *}
dot_mode=000${dot_stat#* }
dot_mode=${dot_mode: -4}
if [ "$dot_uid" != "$me_uid" ]; then
  die "the private copy $copy is unsafe: it is not owned by this user"
fi
if [ "$dot_mode" != 0700 ]; then
  die "the private copy $copy is unsafe: its mode is not 700"
fi
for e in ./.[!.]* ./..?* ./*; do
  [ -e "$e" ] || [ -L "$e" ] || continue
  die "the private copy $copy is unsafe: it is not empty"
done

for e in "$pdir"/* "$pdir"/.[!.]* "$pdir"/..?*; do
  [ -e "$e" ] || [ -L "$e" ] || continue
  name=${e##*/}
  if [ -L "$e" ]; then
    bad "$name is a symlink"
  elif [ -d "$e" ]; then
    bad "$name is a subfolder"
  elif [ ! -f "$e" ]; then
    bad "$name is not a regular file"
  else
    if "$CAT" -- "$e" > "./$name" 2>/dev/null; then
      if [ -L "$e" ] || [ ! -f "$e" ]; then
        bad "$name changed to a non-regular file while it was copied"
      fi
    else
      bad "cannot copy $name"
    fi
  fi
done

# ---- 4. the after-copy seam ----
"$T_AFTER_COPY" || true

# ---- 5. every check, on the copy only ----
sums_file=./SHA256SUMS
review_file=./REVIEW.md
packet_file=./PACKET.md
install_file=./INSTALL

sums_sha=
review_sha=
install_sha=
names=()
shas=()
nnames=0

# SHA256SUMS
if [ ! -f "$sums_file" ]; then
  bad "no regular SHA256SUMS in the folder"
else
  sums_sha=$(sha_of "$sums_file") || sums_sha=
  re_sum='^([0-9a-f]{64})  (.+)$'
  lineno=0
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    if ! [[ $line =~ $re_sum ]]; then
      bad "SHA256SUMS line $lineno is not '<64 hex>  <name>'"
      continue
    fi
    h=${BASH_REMATCH[1]}
    n=${BASH_REMATCH[2]}
    case $n in
      */*) bad "SHA256SUMS name '$n' holds a slash"; continue ;;
      .*) bad "SHA256SUMS name '$n' starts with a dot"; continue ;;
      -*) bad "SHA256SUMS name '$n' starts with a dash"; continue ;;
      SHA256SUMS|REVIEW.md) bad "SHA256SUMS may not list $n"; continue ;;
    esac
    dup=0
    for seen in ${names[@]+"${names[@]}"}; do
      [ "$seen" != "$n" ] || dup=1
    done
    if [ $dup -eq 1 ]; then
      bad "SHA256SUMS lists $n twice"
      continue
    fi
    names+=("$n")
    shas+=("$h")
  done < "$sums_file"
  nnames=${#names[@]}
  [ $nnames -ge 1 ] || bad "SHA256SUMS lists no file"
fi

# every listed file exists in the copy and hashes as listed
i=0
while [ $i -lt $nnames ]; do
  n=${names[$i]}
  h=${shas[$i]}
  if [ -L "./$n" ] || [ ! -f "./$n" ]; then
    bad "SHA256SUMS lists $n but the folder has no regular file of that name"
  else
    got=$(sha_of "./$n") || got=
    [ "$got" = "$h" ] || bad "$n does not hash as listed in SHA256SUMS"
  fi
  i=$((i + 1))
done

# PACKET.md and INSTALL must be listed (and so present)
for need in PACKET.md INSTALL; do
  found=0
  for seen in ${names[@]+"${names[@]}"}; do
    [ "$seen" != "$need" ] || found=1
  done
  [ $found -eq 1 ] || bad "SHA256SUMS does not list $need"
  [ -f "./$need" ] || bad "the folder has no regular $need"
done

# the folder holds exactly the listed names plus SHA256SUMS, REVIEW.md, PACKET.md and INSTALL
for e in ./* ./.[!.]* ./..?*; do
  [ -e "$e" ] || [ -L "$e" ] || continue
  n=${e##*/}
  case $n in
    SHA256SUMS|REVIEW.md|PACKET.md|INSTALL) continue ;;
  esac
  found=0
  for seen in ${names[@]+"${names[@]}"}; do
    [ "$seen" != "$n" ] || found=1
  done
  [ $found -eq 1 ] || bad "$n is an extra file: it is not listed in SHA256SUMS"
done

# --sums must name the SHA256SUMS bytes (real run only)
if [ "$mode" = real ] && [ "$sums_sha" != "$want_sums" ]; then
  bad "--sums $want_sums is not the sha256 of SHA256SUMS in the packet copy"
fi

# INSTALL sha
if [ -f "$install_file" ]; then
  install_sha=$(sha_of "$install_file") || install_sha=
fi

# REVIEW.md
if [ ! -f "$review_file" ]; then
  bad "no regular REVIEW.md in the folder"
else
  review_sha=$(sha_of "$review_file") || review_sha=
  review=$(< "$review_file")

  # every listed sha is in the review as a whole word
  i=0
  while [ $i -lt $nnames ]; do
    h=${shas[$i]}
    re="(^|[^0-9A-Fa-f])${h}([^0-9A-Fa-f]|\$)"
    [[ $review =~ $re ]] || bad "REVIEW.md does not name the sha256 of ${names[$i]} ($h)"
    i=$((i + 1))
  done

  # verdict, model and reviewer lines
  last_verdict=
  have_verdict=0
  model_ok=0
  reviewers=()
  re_model='^Reviewer model: claude-opus-[a-z0-9.-]+$'
  re_rev='^Reviewer: (.+)$'
  trim_ws=$' \t\r'
  while IFS= read -r line || [ -n "$line" ]; do
    case $line in
      Verdict:*) last_verdict=$line; have_verdict=1 ;;
    esac
    if [[ $line =~ $re_model ]]; then model_ok=1; fi
    if [[ $line =~ $re_rev ]]; then
      rt=${BASH_REMATCH[1]}
      while [[ $rt == [$trim_ws]* ]]; do rt=${rt#?}; done
      while [[ $rt == *[$trim_ws] ]]; do rt=${rt%?}; done
      if [ -n "$rt" ]; then reviewers+=("$rt"); fi
    fi
  done < "$review_file"
  if [ $have_verdict -eq 0 ]; then
    bad "REVIEW.md has no Verdict line (its last Verdict line must be exactly 'Verdict: MERGE')"
  elif [ "$last_verdict" != "Verdict: MERGE" ]; then
    bad "REVIEW.md: the last Verdict line is not exactly 'Verdict: MERGE'"
  fi
  [ $model_ok -eq 1 ] || bad "REVIEW.md has no 'Reviewer model: claude-opus-<id>' line (model evidence)"
  [ ${#reviewers[@]} -ge 1 ] || bad "REVIEW.md has no 'Reviewer: <name>' line"

  authors=()
  if [ -f "$packet_file" ]; then
    re_auth='^Packet author: (.+)$'
    while IFS= read -r line || [ -n "$line" ]; do
      if [[ $line =~ $re_auth ]]; then
        at=${BASH_REMATCH[1]}
        while [[ $at == [$trim_ws]* ]]; do at=${at#?}; done
        while [[ $at == *[$trim_ws] ]]; do at=${at%?}; done
        if [ -n "$at" ]; then authors+=("$at"); fi
      fi
    done < "$packet_file"
    [ ${#authors[@]} -ge 1 ] || bad "PACKET.md has no 'Packet author: <name>' line"
  fi
  for r in ${reviewers[@]+"${reviewers[@]}"}; do
    for a in ${authors[@]+"${authors[@]}"}; do
      [ "$r" != "$a" ] || bad "the Reviewer ($r) is the same as the Packet author: the review must come from a different session"
    done
  done
fi

# GLOBAL SETTINGS LINT (--check and the real run, before INSTALL could run). A lint, not proof: it
# reads INSTALL's text for the usual global writes and requires PACKET.md to name each one in its
# "Global settings:" section. It does not see a global write built at run time, in a payload file,
# or hidden behind a variable, a function or an eval.
if [ -f "$packet_file" ] && [ -f "$install_file" ]; then
  gs_ws=$'\t\r '
  gs_found=0
  gs_in=0
  gs_text=
  while IFS= read -r line || [ -n "$line" ]; do
    if [ $gs_found -eq 0 ]; then
      case $line in
        "Global settings:"*) gs_found=1; gs_in=1; gs_text=${line#*:} ;;
      esac
    elif [ $gs_in -eq 1 ]; then
      case $line in
        "- "*|"* "*) gs_text="$gs_text"$'\n'"$line" ;;
        *) if [ -z "${line//[$gs_ws]/}" ]; then gs_text="$gs_text"$'\n'"$line"; else gs_in=0; fi ;;
      esac
    fi
  done < "$packet_file"

  if [ $gs_found -eq 0 ]; then
    bad "no 'Global settings:' section in PACKET.md (say 'Global settings: none', or name each global change INSTALL makes)"
  else
    gs_first=${gs_text%%$'\n'*}
    while [[ $gs_first == [$gs_ws]* ]]; do gs_first=${gs_first#?}; done
    while [[ $gs_first == *[$gs_ws] ]]; do gs_first=${gs_first%?}; done
    gs_none=0
    case $gs_first in [Nn][Oo][Nn][Ee]) gs_none=1 ;; esac

    re_defaults='(^|[^[:alnum:]_.-])defaults[[:space:]]+write[[:space:]]+([^[:space:]]+)'
    re_launchctl='(^|[^[:alnum:]_.-])launchctl([^[:alnum:]_.-]|$)'
    re_crontab='(^|[^[:alnum:]_.-])crontab([^[:alnum:]_.-]|$)'
    re_settings='settings\.json([^[:alnum:]_.-]|$)'
    gs_bt='`'
    # INSTALL is read physical line by physical line; lines are never joined. A line that ends in a
    # backslash is refused, and so is a line whose quotes, $( or backticks do not close. Each line is
    # read three ways (over-approximation: an extra refusal is acceptable): view 0 as written; view 1
    # with the separators inside quotes removed (; & | ( ) and the backtick, dropped only inside
    # '...' and "..." spans, left to right; quote characters and quoted text are kept), so a quoted
    # separator cannot split a command apart; view 2 from gs_walk, a nesting-aware walk that tracks
    # quotes and $( ) / backtick depth and keeps a ; & | only at the top level, so a substitution
    # between git and config is not split. A raw-text backstop below covers a line no view could
    # place.
    gs_scope_word() {
      case $1 in
        --g|--s|--gl|--glo|--glob|--globa|--global|--sy|--sys|--syst|--syste|--system) return 0 ;;
      esac
      return 1
    }
    # gs_walk LINE: walk LINE once with a stack of open contexts (s single quote, d double quote,
    # c $( , b backtick). Sets gs_v2 (the text with every $( ( ) and backtick turned into a space,
    # and every ; & | below the top level turned into a space) and gs_unbal (1 when a context is
    # still open at the end of the line or where a trailing comment starts).
    gs_walk() {
      local w_s=$1 w_n=${#1} w_i=0 w_ch w_nx w_top w_emit w_lit
      local w_stk='' w_out='' w_cmt=0 w_prev=' '
      gs_unbal=0
      while [ $w_i -lt $w_n ]; do
        w_ch=${w_s:$w_i:1}
        w_nx=${w_s:$((w_i + 1)):1}
        w_top=${w_stk: -1}
        w_i=$((w_i + 1))
        w_emit=$w_ch
        w_lit=$w_cmt
        # a backslash (outside single quotes) keeps itself and the next character, unread
        if [ $w_lit -eq 0 ] && [ "$w_ch" = '\' ] && [ "$w_top" != s ]; then
          w_out="$w_out$w_ch"
          [ $w_i -lt $w_n ] || break
          w_ch=$w_nx
          w_emit=$w_ch
          w_i=$((w_i + 1))
          w_lit=1
        fi
        if [ $w_lit -eq 0 ]; then
          if [ "$w_top" != s ] && [ "$w_ch" = '$' ] && [ "$w_nx" = '(' ]; then
            # $( opens a new context, as bash does, also inside double quotes
            w_stk="${w_stk}c"
            w_out="$w_out\$ "
            w_i=$((w_i + 1))
            w_prev='('
            continue
          fi
          case $w_top in
            s) if [ "$w_ch" = "'" ]; then w_stk=${w_stk%?}; fi ;;
            d)
              case $w_ch in
                '"') w_stk=${w_stk%?} ;;
                "$gs_bt") w_stk="${w_stk}b" ;;
              esac ;;
            *)
              case $w_ch in
                "'") w_stk="${w_stk}s" ;;
                '"') w_stk="${w_stk}d" ;;
                "$gs_bt") if [ "$w_top" = b ]; then w_stk=${w_stk%?}; else w_stk="${w_stk}b"; fi ;;
                ')') if [ "$w_top" = c ]; then w_stk=${w_stk%?}; fi ;;
                '#')
                  # a # at the start of a word, outside every context, starts a trailing comment
                  if [ -z "$w_stk" ]; then
                    case $w_prev in ' '|$'\t') w_cmt=1 ;; esac
                  fi ;;
              esac ;;
          esac
        fi
        case $w_emit in
          ';'|'&'|'|') if [ -n "$w_stk" ]; then w_emit=' '; fi ;;
          '('|')'|"$gs_bt") w_emit=' ' ;;
        esac
        w_out="$w_out$w_emit"
        if [ $w_lit -eq 1 ]; then w_prev=x; else w_prev=$w_ch; fi
      done
      gs_v2=$w_out
      if [ -n "$w_stk" ]; then gs_unbal=1; fi
    }
    gs_lines=()
    gs_views=()
    gs_raws=()
    gs_ln=0
    while IFS= read -r line || [ -n "$line" ]; do
      gs_ln=$((gs_ln + 1))
      if [[ $line == *\\ ]]; then
        bad "INSTALL line $gs_ln ends in a backslash; write each command on one line (the Global settings lint does not join lines)"
      fi
      gs_walk "$line"
      if [ $gs_unbal -eq 1 ]; then
        bad "INSTALL line $gs_ln has an unclosed quote, \$( or backtick; write each command on one line with its quotes and substitutions closed"
      fi
      gs_strip=
      gs_q=
      gs_rest=$line
      while [ -n "$gs_rest" ]; do
        gs_ch=${gs_rest:0:1}
        gs_rest=${gs_rest:1}
        if [ -n "$gs_q" ]; then
          if [ "$gs_ch" = "$gs_q" ]; then
            gs_q=
            gs_strip="$gs_strip$gs_ch"
          else
            case $gs_ch in
              ';'|'&'|'|'|'('|')'|"$gs_bt") ;;
              *) gs_strip="$gs_strip$gs_ch" ;;
            esac
          fi
        else
          case $gs_ch in
            \'|\") gs_q=$gs_ch; gs_strip="$gs_strip$gs_ch" ;;
            *) gs_strip="$gs_strip$gs_ch" ;;
          esac
        fi
      done
      for gs_view in 0 1 2; do
        case $gs_view in
          1) gs_lines+=("$gs_strip") ;;
          2) gs_lines+=("$gs_v2") ;;
          *) gs_lines+=("$line") ;;
        esac
        gs_views+=("$gs_view")
        gs_raws+=("$line")
      done
    done < "$install_file"

    gs_items=()
    gs_n0=0
    for ((gs_i = 0; gs_i < ${#gs_lines[@]}; gs_i++)); do
      line=${gs_lines[$gs_i]}
      if [ "${gs_views[$gs_i]}" = 0 ]; then gs_n0=${#gs_items[@]}; fi
      lt=$line
      while [[ $lt == [$gs_ws]* ]]; do lt=${lt#?}; done
      case $lt in '') continue ;; esac
      # one command per line: split at ; & && || | and, except in view 2 (where gs_walk already
      # turned ( ) and backticks into spaces and kept only the top-level separators), at ( ) and
      # backticks (so $(git ...) is seen)
      gs_red=${line//">&"/">"}
      gs_red=${gs_red//"<&"/"<"}
      gs_red=${gs_red//"&>"/">"}
      gs_cmds=${gs_red//"&"/$'\n'}
      gs_cmds=${gs_cmds//"||"/$'\n'}
      gs_cmds=${gs_cmds//";"/$'\n'}
      gs_cmds=${gs_cmds//"|"/$'\n'}
      if [ "${gs_views[$gs_i]}" != 2 ]; then
        gs_cmds=${gs_cmds//"("/$'\n'}
        gs_cmds=${gs_cmds//")"/$'\n'}
        gs_cmds=${gs_cmds//"$gs_bt"/$'\n'}
      fi
      while IFS= read -r cmd || [ -n "$cmd" ]; do
        toks=()
        read -ra toks <<< "$cmd"
        [ ${#toks[@]} -gt 0 ] || continue
        # the words, quotes, backslashes, parentheses and backticks stripped (so \git, g\it and "git"
        # are all git, and $(pwd) is one word in view 2)
        ctoks=()
        for t in "${toks[@]}"; do
          t=${t//\"/}
          t=${t//\'/}
          t=${t//\\/}
          t=${t//"("/}
          t=${t//")"/}
          t=${t//"$gs_bt"/}
          ctoks+=("$t")
        done
        # git [options] config ...: --global or --system in this command; the key is the first
        # dotted word after config
        scope=0
        for t in "${ctoks[@]}"; do
          if gs_scope_word "$t"; then scope=1; fi
        done
        for ((gs_g = 0; gs_g < ${#ctoks[@]}; gs_g++)); do
          case ${ctoks[$gs_g]} in git|*/git) ;; *) continue ;; esac
          gs_cfg=-1
          for ((gs_j = gs_g + 1; gs_j < ${#ctoks[@]}; gs_j++)); do
            if [ "${ctoks[$gs_j]}" = config ]; then gs_cfg=$gs_j; break; fi
          done
          [ $gs_cfg -ge 0 ] || continue
          key=
          for ((gs_j = gs_cfg + 1; gs_j < ${#ctoks[@]}; gs_j++)); do
            case ${ctoks[$gs_j]} in -*) ;; *.*) key=${ctoks[$gs_j]}; break ;; esac
          done
          if [ $scope -eq 1 ]; then gs_items+=("${key:-git config --global}"); fi
          break
        done
        # a word holding settings.json that ends there or goes on with a character that is not part
        # of a file name word, or this repo's own installers
        has_install=0
        for t in "${ctoks[@]}"; do
          case $t in --inst|--insta|--instal|--install) has_install=1 ;; esac
        done
        for t in "${ctoks[@]}"; do
          if [[ $t =~ $re_settings ]]; then gs_items+=(settings.json); fi
          case $t in
            *-hook.py) [ $has_install -eq 0 ] || gs_items+=(settings.json) ;;
          esac
        done
        cmdc=${cmd//\"/}
        cmdc=${cmdc//\'/}
        cmdc=${cmdc//\\/}
        case $cmdc in *--global-hooks*) gs_items+=(core.hooksPath) ;; esac
        if [[ $cmdc =~ $re_defaults ]]; then gs_items+=("${BASH_REMATCH[2]}"); fi
        if [[ $cmdc =~ $re_launchctl ]]; then gs_items+=(launchctl); fi
        if [[ $cmdc =~ $re_crontab ]]; then gs_items+=(crontab); fi
      done <<< "$gs_cmds"
      # raw-text backstop, once per physical line after its three views: a non-comment line that holds
      # git, a config word and a global scope word, where no view named anything, is the item
      # "git config --global" (the command is hidden from the views, for example g=git; $g config ...)
      if [ "${gs_views[$gs_i]}" = 2 ] && [ ${#gs_items[@]} -eq $gs_n0 ]; then
        gs_braw=${gs_raws[$gs_i]}
        case $gs_braw in
          *git*)
            gs_bl=$gs_braw
            while [[ $gs_bl == [$gs_ws]* ]]; do gs_bl=${gs_bl#?}; done
            case $gs_bl in '#'*) continue ;; esac
            gs_bcfg=0
            gs_bscope=0
            gs_bw=()
            read -ra gs_bw <<< "$gs_braw"
            for gs_b in "${gs_bw[@]}"; do
              gs_b=${gs_b//\"/}
              gs_b=${gs_b//\'/}
              gs_b=${gs_b//\\/}
              gs_b=${gs_b//'$('/}
              gs_b=${gs_b//"("/}
              gs_b=${gs_b//")"/}
              gs_b=${gs_b//"$gs_bt"/}
              if [ "$gs_b" = config ]; then gs_bcfg=1; fi
              if gs_scope_word "$gs_b"; then gs_bscope=1; fi
            done
            if [ $gs_bcfg -eq 1 ] && [ $gs_bscope -eq 1 ]; then gs_items+=("git config --global"); fi
            ;;
        esac
      fi
    done

    gs_done=
    for item in ${gs_items[@]+"${gs_items[@]}"}; do
      case $gs_done in *$'\n'"$item"$'\n'*) continue ;; esac
      gs_done="$gs_done"$'\n'"$item"$'\n'
      if [ $gs_none -eq 1 ]; then
        bad "INSTALL changes $item globally, and PACKET.md's Global settings says none (add a line '- $item' under 'Global settings:' in PACKET.md)"
      elif [[ $gs_text != *"$item"* ]]; then
        bad "INSTALL changes $item globally, and PACKET.md's Global settings does not name it (add a line '- $item' under 'Global settings:' in PACKET.md)"
      fi
    done
  fi
fi

if [ $problems -ne 0 ]; then
  echo "run-approved-packet: $problems problem(s); nothing was run"
  exit 1
fi

# ---- 6. --check ----
if [ "$mode" = check ]; then
  echo "sums: $sums_sha"
  echo "review: $review_sha"
  echo "run-approved-packet: would run INSTALL ($nnames file(s))"
  exit 0
fi

# ---- 7. a real run ----
# the tools the global git fingerprint needs must exist before anything is read or run
for gs_tool in "$GITBIN" "$SORTBIN" "$TRBIN" "$SHASUM"; do
  [ -x "$gs_tool" ] || die "a tool the global git settings check needs is missing: $gs_tool"
done

ledger_dir=$T_LEDGER_DIR
[ -n "$ledger_dir" ] || ledger_dir=$cfg_ledger_dir
ledger=$ledger_dir/run-approved-packet.tsv
case $ledger in
  *$'\t'*|*$'\n'*) die "the ledger path holds a tab or a newline" ;;
esac
[ -d "$ledger_dir" ] || die "the ledger directory $ledger_dir does not exist (it is never created here)"
if [ -L "$ledger" ]; then
  die "the ledger file $ledger is a symlink"
elif [ -e "$ledger" ]; then
  { [ -f "$ledger" ] && [ -w "$ledger" ]; } || die "the ledger file $ledger is not a writable regular file"
else
  [ -w "$ledger_dir" ] || die "the ledger directory $ledger_dir is not writable"
fi

# the "before" fingerprint of the global git settings: taken BEFORE the BEFORE ledger line, so a
# failure leaves no ledger line, as with every other refusal. It is kept in a shell variable only
# (hash text), never in a file INSTALL could rewrite.
git_snapshot || die "cannot read the global git settings before INSTALL"
gs_before=$gsn_out

stamp=$("$DATE" -u +%Y-%m-%dT%H:%M:%SZ) || die "cannot read the clock for the ledger"
if ! printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$stamp" "$pdir" "$sums_sha" "$review_sha" "$install_sha" "$copy" 2>/dev/null >> "$ledger"; then
  die "cannot append the BEFORE line to the ledger $ledger"
fi

echo "copy: $copy"
echo "sums: $sums_sha"
echo "review: $review_sha"

# INSTALL runs as the leader of its own process group (set -m: its group id is its pid). Job-control
# notices ("Killed", "Done") go to /dev/null while job control is on: fd 8 keeps the runner's own
# stderr, and INSTALL gets it back (2>&8) with fd 8 closed, so INSTALL's stdout and stderr still reach
# ours. The environment and stdin are exactly as before.
exec 8>&2 2>/dev/null
set -m
(
  exec "$ENVBIN" -i HOME="$home" PATH=/usr/bin:/bin:/usr/sbin:/sbin LANG=C PACKET_COPY="$copy" \
    "$BASHBIN" --noprofile --norc -p ./INSTALL < /dev/null 2>&8 8>&-
) &
gs_ipid=$!
wait "$gs_ipid"
rc=$?
set +m
# anything INSTALL left running in its group is killed before the "after" snapshot (the group is found
# by the exact pid of INSTALL, never by name); wait briefly for the group to be gone
kill -KILL -- "-$gs_ipid" 2>/dev/null
gs_w=0
while [ $gs_w -lt 10 ] && kill -0 -- "-$gs_ipid" 2>/dev/null; do
  # KILL again on each pass, so a process that raced the first KILL is also killed
  kill -KILL -- "-$gs_ipid" 2>/dev/null
  "$SLEEPBIN" 0.1 2>/dev/null || break
  gs_w=$((gs_w + 1))
done
# a group that still exists after the bounded wait is recorded as undeclared (fail closed), unless ps
# lists the group and every member it lists is a plain zombie (a zombie cannot write, and on a host
# whose PID 1 does not reap it stays in the group). ps missing or failing, or a ps that does not list
# the group at all, counts as a live member. A `Zl` row (a leader whose other threads still run) is
# live. The ps text is parsed in the shell, with no here-doc or temp file.
gs_pg_left=0
if kill -0 -- "-$gs_ipid" 2>/dev/null; then
  gs_pg_left=1
  if [ -x "$PSBIN" ] && gs_ps=$("$PSBIN" -A -o pgid= -o stat= 2>/dev/null); then
    gs_seen=0
    gs_live=0
    gs_rest=$gs_ps
    while [ -n "$gs_rest" ]; do
      case $gs_rest in
        *$'\n'*) gs_line=${gs_rest%%$'\n'*}; gs_rest=${gs_rest#*$'\n'} ;;
        *) gs_line=$gs_rest; gs_rest= ;;
      esac
      gs_line=${gs_line#"${gs_line%%[! ]*}"}
      gs_pgid=${gs_line%% *}
      gs_pstat=${gs_line#"$gs_pgid"}
      gs_pstat=${gs_pstat#"${gs_pstat%%[! ]*}"}
      if [ "$gs_pgid" = "$gs_ipid" ]; then
        gs_seen=1
        case $gs_pstat in
          Z*l*) gs_live=1 ;;
          Z*) ;;
          *) gs_live=1 ;;
        esac
      fi
    done
    if [ $gs_seen -eq 1 ] && [ $gs_live -eq 0 ]; then gs_pg_left=0; fi
  fi
fi
exec 2>&8 8>&-

# the "after" fingerprint; compare per name. An unreadable "after" is itself undeclared.
gs_undecl=()
gs_cmp=0
if git_snapshot; then
  gs_after=$gsn_out
  if git_changed_names "$gs_before" "$gs_after"; then gs_cmp=1; fi
fi
if [ $gs_cmp -eq 1 ]; then
  gs_saw_file=0
  gs_saw_other=0
  gs_rest=$git_changed
  while [ -n "$gs_rest" ]; do
    case $gs_rest in
      *$'\n'*) gs_name=${gs_rest%%$'\n'*}; gs_rest=${gs_rest#*$'\n'} ;;
      *) gs_name=$gs_rest; gs_rest= ;;
    esac
    [ -n "$gs_name" ] || continue
    case $gs_name in
      '@file') gs_saw_file=1 ;;
      '@tab:'*) gs_saw_other=1; gs_undecl+=("(name holding a tab)") ;;
      *)
        gs_saw_other=1
        if ! git_declared "$gs_name"; then
          git_show "$gs_name"
          gs_undecl+=("$gsh_out")
        fi
        ;;
    esac
  done
  # only a member's absent/present line changed: a file appeared or vanished with no setting in it
  if [ $gs_saw_file -eq 1 ] && [ $gs_saw_other -eq 0 ]; then
    gs_undecl+=("(global git config files)")
  fi
else
  gs_undecl+=("(unreadable global git settings)")
fi
if [ $gs_pg_left -eq 1 ]; then
  gs_undecl+=("(install process group did not exit)")
fi
if [ ${#gs_undecl[@]} -eq 0 ]; then
  gs_field=git-settings=ok
else
  gs_field=git-settings=UNDECLARED:${#gs_undecl[@]}
fi

stamp=$("$DATE" -u +%Y-%m-%dT%H:%M:%SZ) || stamp=unknown-time
if ! printf '%s\t%s\t%s\t%s\t%s\t%s\trc=%s\t%s\n' "$stamp" "$pdir" "$sums_sha" "$review_sha" "$install_sha" "$copy" "$rc" "$gs_field" 2>/dev/null >> "$ledger"; then
  echo "run-approved-packet: WARNING: cannot append the AFTER line to the ledger $ledger" >&2
fi
for gs_name in ${gs_undecl[@]+"${gs_undecl[@]}"}; do
  printf 'run-approved-packet: REFUSED: undeclared global git setting changed: %s\n' "$gs_name"
done
echo "run-approved-packet: ran INSTALL (sha $install_sha) rc=$rc"
if [ ${#gs_undecl[@]} -ne 0 ]; then exit 3; fi
exit "$rc"
