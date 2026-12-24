#!/usr/bin/env bash
# idle-hand-watch.sh: flag a named herdr hand that has sat idle (or done) for IDLE_MIN minutes while
# its queue file still holds open items.
#
# Usage: tools/idle-hand-watch.sh --config FILE      (also --help)
#
# It reads `herdr agent list` and nothing else. It never pages, never types into a pane and never
# sends herdr anything but `agent list`. It removes nothing but its own empty lock file.
#
# Config FILE: KEY=VALUE lines, parsed line by line (the value is taken literally, with no
# expansion; the file is never sourced or evaluated). Blank lines and lines starting with # are
# ignored. A key starts in column 0. Keys:
#   QUEUE_DIR   required, an absolute path of an existing directory: the queue files NAME.txt
#   STATE_DIR   required, an absolute path: one state file per agent (created mode 700 if missing;
#               an existing one is set to mode 700)
#   FLAG_LOG    required, an absolute path: the file flag lines and error lines are appended to
#   IDLE_MIN    optional, a positive integer, default 20: minutes of idleness before a flag
#   NOTIFY      optional, an absolute path of an executable, run as `NOTIFY FILE`, where FILE is
#               STATE_DIR/.notify, holding the one flag line (written with mktemp in STATE_DIR and
#               moved over the same fixed path each time, so no other .notify file is left behind)
# An unknown key, a missing required key, a relative path or a bad IDLE_MIN is exit 2 with a
# message on stderr naming the key.
#
# Needs jq on PATH (rc 2 "jq not found" otherwise).
#
# Run lock: STATE_DIR/.lock is a file made by ck_excl (lib/lock.sh) and removed with rm (an EXIT trap,
# set only once this run made it) when the run ends. If it already exists the run says so, exits 2
# and touches nothing else; a lock this run did not take is never removed. The lock is taken before
# any state is read or written. If no run is live, `rm STATE_DIR/.lock` clears a stale lock (`rmdir` for
# the directory an older version left).
#
# Clock: now is `date +%s`. CK_IDLE_NOW, when set, must be an integer and replaces it; it is for
# tests only, not for production use.
#
# Agents: `.result.agents[]` of the herdr output. Only named agents (name not null) are looked at.
# A name that is not [A-Za-z0-9._-]+, or starts with a dot, is skipped with a warning on stderr
# (so is an agent whose pane id, status or sequence is unusable, or whose value holds a tab or a
# newline); the rest are still processed. Two agents with the same name share one state file.
#
# Queue: QUEUE_DIR/NAME.txt. Open items are the lines that are not blank, do not start with #
# and do not start with `done`. A missing file means 0 open items. A path that exists but is not a
# regular readable file is a warning naming the hand and rc 2 at the end; other hands go on.
#
# State: STATE_DIR/NAME holds one line: `<state_change_seq> <first_seen_epoch> <status> <flagged>`,
# flagged being 0 or 1. It is written to a temp file in STATE_DIR and moved into place, so a crash
# never leaves half a line. When the status is idle or done and the saved line has the same
# sequence and a saved status of idle or done, first_seen and flagged are kept (the same idle
# spell). Otherwise the line is written fresh with now and flagged 0.
#
# Flag: status idle or done, now - first_seen >= IDLE_MIN*60, open items >= 1 and flagged 0. Then
# one line is appended to FLAG_LOG:
#   <UTC YYYY-mm-ddTHH:MM:SSZ of now> idle-hand name=NAME pane=PANE idle_min=MINUTES open=N
# the state line is saved with flagged=1, and only then NOTIFY runs (if set): at most one flag per
# idle spell, even when NOTIFY hangs or is killed. If NOTIFY exits non-zero the flag stays recorded
# and FLAG_LOG gets
#   <UTC> idle-hand notify-failed name=NAME rc=N
# NOTIFY must read FILE before it exits; the next flag replaces it.
# If saving flagged=1 fails, NOTIFY is skipped, the run ends rc 2 and the next tick appends a new
# flag line.
#
# Errors: once the config is parsed, every error and warning is also appended, best effort, to
# FLAG_LOG as one line (newlines and tabs become spaces):
#   <UTC> idle-hand error MESSAGE
# A failed append changes nothing about the exit code.
#
# Exit codes: 0 nothing flagged; 1 at least one hand flagged in this run; 2 a config error, herdr
# not found, herdr failing, output that is not JSON with a .result.agents array (nothing flagged
# and no state written in those cases), a held run lock, or a NOTIFY failure, a queue error or a
# write failure during the run.

set -u

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 2
# shellcheck source=libexec/ck/herdr.sh
. "$script_dir/../libexec/ck/herdr.sh"
# shellcheck source=lib/lock.sh
. "$script_dir/../lib/lock.sh"

tab=$(printf '\t')
nl='
'
now=''
errlog=''

# Probe once: GNU date takes -d @N; BSD date takes -r N (GNU treats -r as a reference file).
if date -u -d @0 > /dev/null 2>&1; then gnu_date=1; else gnu_date=0; fi

utc() {
  if [ "$gnu_date" = 1 ]; then
    date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
  else
    date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ
  fi
}

# logerr MSG: best-effort one-line error record in FLAG_LOG, once FLAG_LOG is known.
logerr() {
  [ -n "$errlog" ] || return 0
  local m=$* t
  m=${m//"$nl"/ }
  m=${m//"$tab"/ }
  t=${now:-$(date +%s 2> /dev/null)} || return 0
  [ -n "$t" ] || return 0
  { printf '%s idle-hand error %s\n' "$(utc "$t")" "$m" >> "$errlog"; } 2> /dev/null || true
}

die() {
  printf 'idle-hand-watch: %s\n' "$*" >&2
  logerr "$*"
  exit 2
}

warn() {
  printf 'idle-hand-watch: %s\n' "$*" >&2
  logerr "$*"
}

# ---- arguments -------------------------------------------------------------------------------

cfg=''
while [ $# -gt 0 ]; do
  case $1 in
    --config)
      [ $# -ge 2 ] || die "--config needs a file"
      cfg=$2
      shift 2
      ;;
    -h | --help)
      printf 'usage: idle-hand-watch.sh --config FILE\n'
      exit 0
      ;;
    *) die "unknown argument: $1 (usage: idle-hand-watch.sh --config FILE)" ;;
  esac
done
[ -n "$cfg" ] || die "usage: idle-hand-watch.sh --config FILE"
[ -f "$cfg" ] && [ -r "$cfg" ] || die "config file not found or not readable: $cfg"

# ---- config: parsed, never sourced -----------------------------------------------------------

QUEUE_DIR=''
STATE_DIR=''
FLAG_LOG=''
IDLE_MIN=20
NOTIFY=''

while IFS= read -r line || [ -n "$line" ]; do
  trimmed=${line#"${line%%[![:space:]]*}"}
  case $trimmed in
    '' | '#'*) continue ;;
  esac
  key=${line%%=*}
  if [ "$key" = "$line" ] || ! [[ $key =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    die "$cfg: not a KEY=VALUE line"
  fi
  val=${line#*=}
  case $key in
    QUEUE_DIR) QUEUE_DIR=$val ;;
    STATE_DIR) STATE_DIR=$val ;;
    FLAG_LOG) FLAG_LOG=$val ;;
    IDLE_MIN) IDLE_MIN=$val ;;
    NOTIFY) NOTIFY=$val ;;
    *) die "$cfg: unknown key $key" ;;
  esac
done < "$cfg"

[ -n "$QUEUE_DIR" ] || die "$cfg: missing required key QUEUE_DIR"
[ -n "$STATE_DIR" ] || die "$cfg: missing required key STATE_DIR"
[ -n "$FLAG_LOG" ] || die "$cfg: missing required key FLAG_LOG"
case $QUEUE_DIR in /*) ;; *) die "$cfg: QUEUE_DIR must be an absolute path" ;; esac
case $STATE_DIR in /*) ;; *) die "$cfg: STATE_DIR must be an absolute path" ;; esac
case $FLAG_LOG in /*) ;; *) die "$cfg: FLAG_LOG must be an absolute path" ;; esac
errlog=$FLAG_LOG
[[ $IDLE_MIN =~ ^[1-9][0-9]{0,6}$ ]] || die "$cfg: IDLE_MIN must be a positive integer"
if [ -n "$NOTIFY" ]; then
  case $NOTIFY in /*) ;; *) die "$cfg: NOTIFY must be an absolute path" ;; esac
  if [ ! -x "$NOTIFY" ] || [ -d "$NOTIFY" ]; then
    die "$cfg: NOTIFY is not an executable file: $NOTIFY"
  fi
fi
[ -d "$QUEUE_DIR" ] || die "$cfg: QUEUE_DIR is not an existing directory: $QUEUE_DIR"

# ---- tools and the clock ---------------------------------------------------------------------

command -v jq > /dev/null 2>&1 || die "jq not found"

if [ -n "${CK_IDLE_NOW-}" ]; then
  [[ ${CK_IDLE_NOW-} =~ ^[0-9]{1,15}$ ]] || die "CK_IDLE_NOW must be an integer"
  now=$((10#$CK_IDLE_NOW))
else
  now=$(date +%s) || die "cannot read the clock"
fi
threshold=$((IDLE_MIN * 60))

# ---- herdr: agent list only ------------------------------------------------------------------

herdr_bin=$(ck_herdr_bin) || die "herdr not found"
[ -n "$herdr_bin" ] || die "herdr not found"
herdr_out=$("$herdr_bin" agent list) || die "herdr agent list failed (rc $?)"
printf '%s\n' "$herdr_out" | jq -e '(.result.agents | type) == "array"' > /dev/null 2>&1 \
  || die "herdr agent list: output is not JSON with a .result.agents array"

# One jq call; name, pane, status and seq as TSV. An unusable value becomes ~ (never valid below).
# @tsv writes a tab or newline inside a value as a backslash escape, which no check below accepts.
agent_tsv=$(printf '%s\n' "$herdr_out" | jq -r '
  def f: if type == "string" and . != "" then . else "~" end;
  .result.agents[]
  | select(type == "object" and (.name | type) == "string")
  | [ (.name | f), (.pane_id | f), (.agent_status | f),
      (.state_change_seq | if type == "number" and . == floor and . >= 0 and . < 1e15 then tostring else "~" end) ]
  | @tsv') || die "herdr agent list: cannot read the agents"

# ---- state dir and the run lock --------------------------------------------------------------

(
  umask 077
  mkdir -p "$STATE_DIR"
) || die "cannot create STATE_DIR $STATE_DIR"
chmod 700 "$STATE_DIR" || die "cannot set mode 700 on STATE_DIR $STATE_DIR"

lockfile=$STATE_DIR/.lock
if ! ck_excl "$lockfile"; then
  die "run lock held (or cannot be made): $lockfile"
fi
# Set only now: a lock this run did not take is never removed.
trap 'rm -f "$lockfile"' EXIT

# write_state NAME SEQ FIRST STATUS FLAGGED: temp file in STATE_DIR, then mv into place.
write_state() {
  local tmp
  tmp=$(mktemp "$STATE_DIR/.state.XXXXXX") || return 1
  printf '%s %s %s %s\n' "$2" "$3" "$4" "$5" > "$tmp" || return 1
  mv -f "$tmp" "$STATE_DIR/$1" || return 1
}

# ---- the pass --------------------------------------------------------------------------------

flagged_any=0
had_error=0
state_done=0

while IFS=$tab read -r name pane st seq; do
  [ -n "$name" ] || continue
  if ! { LC_ALL=C; [[ $name =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]*$ ]]; }; then
    warn "skipping agent with a bad name: $(printf '%q' "$name")"
    continue
  fi
  if ! { LC_ALL=C; [[ $pane =~ ^[A-Za-z0-9:_-]+$ ]]; }; then
    warn "skipping agent $name: bad pane id"
    continue
  fi
  if ! { LC_ALL=C; [[ $st =~ ^[A-Za-z0-9_-]+$ ]]; }; then
    warn "skipping agent $name: bad status"
    continue
  fi
  if ! { LC_ALL=C; [[ $seq =~ ^[0-9]{1,15}$ ]]; }; then
    warn "skipping agent $name: bad state_change_seq"
    continue
  fi

  is_idle=0
  case $st in idle | done) is_idle=1 ;; esac

  sf=$STATE_DIR/$name
  first=$now
  flagged=0
  state_done=0
  if [ "$is_idle" = 1 ] && [ -f "$sf" ]; then
    pseq=''
    pfirst=''
    pst=''
    pflag=''
    read -r pseq pfirst pst pflag _ < "$sf" || true
    if [[ $pseq =~ ^[0-9]{1,15}$ && $pfirst =~ ^[0-9]{1,15}$ && $pflag =~ ^[01]$ ]] \
      && [ "$pseq" = "$seq" ] && { [ "$pst" = idle ] || [ "$pst" = "done" ]; }; then
      first=$((10#$pfirst))
      flagged=$pflag
    fi
  fi

  if [ "$is_idle" = 1 ] && [ "$flagged" = 0 ] && [ $((now - first)) -ge "$threshold" ]; then
    open=0
    qf=$QUEUE_DIR/$name.txt
    if { [ -e "$qf" ] || [ -L "$qf" ]; } && { [ ! -f "$qf" ] || [ ! -r "$qf" ]; }; then
      warn "queue path for $name is not a readable regular file: $qf"
      had_error=1
    elif [ -f "$qf" ]; then
      while IFS= read -r qline || [ -n "$qline" ]; do
        qt=${qline#"${qline%%[![:space:]]*}"}
        case $qt in
          '' | '#'* | done*) continue ;;
        esac
        open=$((open + 1))
      done < "$qf"
    fi
    if [ "$open" -ge 1 ]; then
      flag_line="$(utc "$now") idle-hand name=$name pane=$pane idle_min=$(((now - first) / 60)) open=$open"
      if printf '%s\n' "$flag_line" >> "$FLAG_LOG"; then
        flagged_any=1
        # Save flagged=1 before NOTIFY so a hang or a kill there cannot cause a second flag.
        state_done=1
        if write_state "$name" "$seq" "$first" "$st" 1; then
          if [ -n "$NOTIFY" ]; then
            nfile=$STATE_DIR/.notify
            ntmp=$(mktemp "$STATE_DIR/.notify.XXXXXX") || ntmp=''
            if [ -n "$ntmp" ] && printf '%s\n' "$flag_line" > "$ntmp" && mv -f "$ntmp" "$nfile"; then
              nrc=0
              "$NOTIFY" "$nfile" < /dev/null || nrc=$?
            else
              nrc=1
            fi
            if [ "$nrc" -ne 0 ]; then
              had_error=1
              printf '%s idle-hand notify-failed name=%s rc=%s\n' "$(utc "$now")" "$name" "$nrc" >> "$FLAG_LOG" \
                || warn "cannot write FLAG_LOG $FLAG_LOG"
            fi
          fi
        else
          warn "cannot write state for $name"
          had_error=1
        fi
      else
        warn "cannot write FLAG_LOG $FLAG_LOG"
        had_error=1
      fi
    fi
  fi

  if [ "$state_done" = 0 ] && ! write_state "$name" "$seq" "$first" "$st" "$flagged"; then
    warn "cannot write state for $name"
    had_error=1
  fi
done <<< "$agent_tsv"

if [ "$had_error" = 1 ]; then
  exit 2
fi
if [ "$flagged_any" = 1 ]; then
  exit 1
fi
exit 0
