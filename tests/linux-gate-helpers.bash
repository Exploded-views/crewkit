# Shared by tests/linux-gate.bats and tests/linux-gate-holds.bats: the scratch "source" checkout, the
# stubs for docker, shellcheck and gitleaks, the gate's trusted tools, and the helpers that run the gate.
# shellcheck shell=bash
# shellcheck disable=SC2154,SC2016,SC2034  # bats' $status, $output and $lines; stub scripts are quoted text

lg_setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  LG="$REPO/tools/linux-gate.sh"
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
  SRC="$BATS_TEST_TMPDIR/src"
  git init -q -b main "$SRC"
  mkdir -p "$SRC/tools"
  # The clone's own scrub.sh is branch code the gate must never run: it records itself and says clean.
  printf '#!/bin/sh\necho clone-scrub >> "$CALLS"\necho "scrub: clean (the clone says so)"\n' > "$SRC/tools/scrub.sh"
  chmod +x "$SRC/tools/scrub.sh"
  echo ".cache/" > "$SRC/.gitignore"   # as in the real repository
  git -C "$SRC" add -A && git -C "$SRC" commit -qm one && git -C "$SRC" branch topic
  mkdir -p "$SRC/.cache/bats-v1.14.0/bin" && printf '#!/bin/sh\n' > "$SRC/.cache/bats-v1.14.0/bin/bats"
  chmod +x "$SRC/.cache/bats-v1.14.0/bin/bats"
  export LINUX_GATE_SRC="$SRC" LINUX_GATE_WORK="$BATS_TEST_TMPDIR/work" LINUX_GATE_WHEELS="$BATS_TEST_TMPDIR/wheels"
  OUT="$BATS_TEST_TMPDIR/out" CALLS="$BATS_TEST_TMPDIR/calls"
  export CALLS
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$LINUX_GATE_WORK"
  # docker: records each call; for a run, writes into /out/steps.txt the lines DOCKER_SUMMARY
  # holds, or by default a passing line for every step run.sh runs (one per spec after /run.sh,
  # and install-mutants with FULL=1; only the specs' with MUTANTS_ONLY=1), and a log per step; DROP_STEPS leaves those out; exits
  # DOCKER_RC (default 0).
  # The coverage.py run (crewkit-ubuntu-amd64) prints a line and exits COVPY_RC. DOCKER_SLEEP
  # and COVPY_SLEEP make a run hang (an exec'd sleep, so a signal ends it); `docker kill` is
  # only recorded.
  cat > "$BATS_TEST_TMPDIR/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf 'docker' >> "$CALLS"; printf ' %q' "$@" >> "$CALLS"; echo >> "$CALLS"
# docker image inspect: IMAGE_INSPECT_RC=1, no such image (BASH32_INSPECT_RC for the bash 3.2 image)
if [[ $1 == image ]]; then
  [[ $3 == bash:* ]] && exit "${BASH32_INSPECT_RC:-0}"
  exit "${IMAGE_INSPECT_RC:-0}"
fi
# The bash 3.2 runs (the container is named ...-bash32): which of the five checks it is comes from its
# command (no --only: the full dry run; one --only: memsync pinned; bin/crewkit: the version; tools/downgrade-cases.sh: the fifth; else the
# --only list). BASH32_RC_N and BASH32_OUT_N (printf %b) set check N's status and output; BASH32_SLEEP
# hangs it. The memsync run's tree (its files and pins) is copied now, as the work dir is gone later.
if [[ $1 == run && " $* " == *"-bash32 "* ]]; then
  n=0 k='' tree=''
  for a; do
    [[ $a == --only ]] && n=$((n + 1))
    [[ $a == bin/crewkit ]] && k=3
    [[ $a == tools/downgrade-cases.sh ]] && k=5
    [[ $a == *:/w:ro ]] && tree=${a%:/w:ro}
  done
  [[ -n $k ]] || case $n in 0) k=1 ;; 1) k=4 ;; *) k=2 ;; esac
  echo "bash32 check $k" >> "$CALLS"
  if [[ $k == 4 ]]; then
    cp "$tree/pins/memsync.env" "$CALLS.pins" 2>/dev/null
    (cd "$tree" && find . -type f | sort) > "$CALLS.tree"
  fi
  [[ -n ${BASH32_SLEEP:-} ]] && { echo "bash32 hang" >> "$CALLS.host"; exec sleep "$BASH32_SLEEP" >/dev/null 2>&1; }
  o=BASH32_OUT_$k r=BASH32_RC_$k
  if [[ -n ${!o+x} ]]; then printf '%b' "${!o}"
  elif [[ $k == 1 ]]; then printf 'GNU bash, version 3.2\nthe cli step needs bash 4.4 or newer\nbitc: plan\ngitleaks: plan\nmemsync: plan\nherdr: plan\nrtk: plan\nplugins: plan\n'
  else echo "check $k ok"; fi
  d=0; case $k in 1) d=1 ;; 3) d=78 ;; esac
  exit "${!r:-$d}"
fi
out='' clone='' specs=() after=0 full=0 mo=0
for a; do
  # The passwd file the run mounts, copied now (the work dir is gone after the run): .passwd.ubuntu or .passwd.amd64.
  [[ $a == *:/etc/passwd:ro ]] && cp "${a%:/etc/passwd:ro}" "$CALLS.passwd.$([[ " $* " == *" crewkit-ubuntu-amd64 "* ]] && echo amd64 || echo ubuntu)"
  case $a in *:/out) out=${a%:/out} ;; *:/src) clone=${a%:/src} ;; FULL=1) full=1 ;; MUTANTS_ONLY=1) mo=1 ;; crewkit-ubuntu-amd64) [[ -n ${COVPY_SLEEP:-} ]] && exec sleep "$COVPY_SLEEP" >/dev/null 2>&1
                        echo "coverage-py: done"; exit "${COVPY_RC:-0}" ;; esac
  ((after)) && specs+=("$a")
  [[ $a == /run.sh ]] && after=1
done
if [[ -n $out ]]; then
  if [[ -n ${DOCKER_SUMMARY+x} ]]; then printf "%b" "$DOCKER_SUMMARY" >> "$out/steps.txt"
  else
    steps=(image-locale python board-tests lint-skills check-workflows bats perf-strict perf-ci-headroom)
    ((mo)) && steps=()
    for s in ${specs[@]+"${specs[@]}"}; do n=${s/.json@/@}; steps+=("mutants-${n%.json}"); done
    ((full)) && steps+=(install-mutants)
    for s in "${steps[@]}"; do
      [[ " ${DROP_STEPS:-} " == *" $s "* ]] || { printf '%-28s rc=0    1s  OK\n' "$s" >> "$out/steps.txt"; echo "$s log" > "$out/$s.log"; }
    done
  fi
fi
# ON_RUN: a command to run during the container step (a branch moving mid-gate, branch code
# rewriting the clone, mounted at /src: CLONE).
[[ -n $out && -n ${ON_RUN:-} ]] && CLONE=$clone bash -c "$ON_RUN"
[[ -n $out && -n ${DOCKER_SLEEP:-} ]] && exec sleep "$DOCKER_SLEEP" >/dev/null 2>&1
exit "${DOCKER_RC:-0}"
STUB
  # The shellcheck stub: SC_DELAY seconds of work first, per call (a loaded machine's slow native check)
  # The shellcheck stub (deterministic, no real shellcheck needed): records its full argv, SC_DELAY seconds of
  # work first per call, and for each file argument containing the line `# shellcheck-stub: fail` prints a
  # finding and exits 1. Exits SHELLCHECK_RC otherwise. SC_REAL=/path/to/shellcheck also lints each file
  # argument with the real one (the extra test that may skip when none is installed).
  cat > "$BATS_TEST_TMPDIR/bin/shellcheck" <<'STUB'
#!/bin/sh
echo "shellcheck $*" >> "$CALLS"
[ -n "$SC_DELAY" ] && sleep "$SC_DELAY"
rc=${SHELLCHECK_RC:-0}
for a in "$@"; do
  [ -f "$a" ] || continue
  if grep -qx '# shellcheck-stub: fail' "$a"; then echo "$a: shellcheck-stub: finding"; rc=1; fi
  if [ -n "$SC_REAL" ]; then "$SC_REAL" --norc -x "$a" >/dev/null 2>&1 || rc=1; fi
done
exit $rc
STUB
  # A gitleaks on PATH is not the pinned one: the gate must never call it.
  printf '#!/bin/sh\necho "UNPINNED gitleaks $*" >> "$CALLS"\nexit 0\n' > "$BATS_TEST_TMPDIR/bin/gitleaks"
  # The gate's trusted tools (LINUX_GATE_TOOLS): stubs for the scrub and kcov/floors, the real secrets-scan.sh.
  TT="$BATS_TEST_TMPDIR/trusted"
  mkdir -p "$TT"
  printf '#!/bin/sh\necho scrub >> "$CALLS"\necho "${SCRUB_OUT:-scrub: clean (1 files, 2 denylist patterns)}"\nexit ${SCRUB_RC:-0}\n' > "$TT/scrub.sh"
  cp "$REPO/tools/secrets-scan.sh" "$TT/secrets-scan.sh"
  chmod +x "$TT"/*.sh
  export LINUX_GATE_TOOLS="$TT"
  # The pinned gitleaks (what secrets-scan.sh runs): records its call and the GITLEAKS_* it sees,
  # hangs for GL_SLEEP, exits GL_RC, and flags a GitHub token shape in
  # `git log -p <its --log-opts>` (the clone is the current directory).
  export HOME="$BATS_TEST_TMPDIR/home"
  G="$HOME/.local/share/crewkit/gitleaks/gitleaks"
  mkdir -p "${G%/*}"
  cat > "$G" <<'GL'
#!/usr/bin/env bash
echo "gitleaks $*" >> "$CALLS"
env | grep '^GITLEAKS_' | sed 's/^/gitleaks-env /' >> "$CALLS"
opts=--all
while (($#)); do
  case $1 in
    --log-opts=*) opts=${1#--log-opts=} ;;
    --config) echo "gitleaks-config $2" >> "$CALLS"; shift ;;
  esac
  shift
done
[ -n "${GL_SLEEP:-}" ] && exec sleep "$GL_SLEEP" >/dev/null 2>&1
[ -n "${GL_RC:-}" ] && exit "$GL_RC"
# shellcheck disable=SC2086
git log -p $opts | grep -Eq 'ghp_[A-Za-z0-9]{36}' && { echo "Finding: REDACTED"; exit 1; }
exit 0
GL
  chmod +x "$G"
  if command -v sha256sum >/dev/null; then sha256sum "$G" | cut -d' ' -f1 > "$G.sha256"; else shasum -a 256 "$G" | cut -d' ' -f1 > "$G.sha256"; fi
  # git and tar record each call in $CALLS.host (the host-side work of the gate) and run the real tool.
  # Each record is built whole and written with one append, so concurrent stubs' records do not mix.
  # The stubs exec the real tool by absolute path, resolved here before the stub dir is on PATH: a stub
  # found by PATH-stripping recurses when a test puts another directory first on PATH.
  # They live in hostbin, after bin on PATH, so a test that writes its own git into bin shadows the logging stub.
  local real_git real_tar real_rm
  mkdir -p "$BATS_TEST_TMPDIR/hostbin"
  real_git=$(command -v git) || { echo "lg_setup: git not found" >&2; return 1; }
  real_tar=$(command -v tar) || { echo "lg_setup: tar not found" >&2; return 1; }
  real_rm=$(command -v rm) || { echo "lg_setup: rm not found" >&2; return 1; }
  printf '#!/usr/bin/env bash\nl=%s; l+=$(printf " %%q" "$@"); printf "%%s\\n" "$l" >> "$CALLS.host"\nexec %q "$@"\n' git "$real_git" > "$BATS_TEST_TMPDIR/hostbin/git"
  # tar: also keeps the name list it reads with -T - in $CALLS.tlist (NUL separated), for the tests.
  {
    printf '#!/usr/bin/env bash\nREAL=%q\n' "$real_tar"
    cat <<'STUB'
l=tar; l+=$(printf ' %q' "$@"); printf '%s\n' "$l" >> "$CALLS.host"
if [[ " $* " == *" -T - "* ]]; then tee "$CALLS.tlist" | "$REAL" "$@"; else exec "$REAL" "$@"; fi
STUB
  } > "$BATS_TEST_TMPDIR/hostbin/tar"
  # rm: with RACE_LINK set, a removed pins/memsync.env comes back at once as a link to RACE_LINK (a race).
  {
    printf '#!/usr/bin/env bash\nREAL=%q\n' "$real_rm"
    cat <<'STUB'
"$REAL" "$@"; rc=$?
[[ -n ${RACE_LINK:-} && ${*: -1} == */pins/memsync.env ]] && ln -s "$RACE_LINK" "${*: -1}"
exit "$rc"
STUB
  } > "$BATS_TEST_TMPDIR/hostbin/rm"
  chmod +x "$BATS_TEST_TMPDIR/bin"/* "$BATS_TEST_TMPDIR/hostbin"/*
  export PATH="$BATS_TEST_TMPDIR/bin:$BATS_TEST_TMPDIR/hostbin:$PATH"
  # Every test here runs under the test override; the default-dir and setting logic is in
  # tests/test_heavy_lock.py, and one test below runs without the override.
  export CREWKIT_HEAVY_LOCK="$BATS_TEST_TMPDIR/heavy.lock" CREWKIT_HEAVY_LOCK_TEST=1
  : > "$CREWKIT_HEAVY_LOCK"
  unset CI GITHUB_ACTIONS FULL
}

lg_teardown() {
  local p
  for p in ${SIB:-}; do kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; done
  return 0
}

gate() { run flock "$CREWKIT_HEAVY_LOCK" "$LG" "$@"; }
# FULL=1's host tools, the gate's trusted copies (LINUX_GATE_TOOLS), with origin/main at main: coverage.sh
# (records BATS_TEST_TIMEOUT and KCOV_NAME, hangs for KCOV_SLEEP, prints a kcov tally, exits
# KCOV_RC) and coverage-floors.py (records its --base-floors file, hangs for FLOORS_SLEEP,
# exits FLOORS_RC).
full_src() {
  printf '#!/bin/sh\necho "coverage.sh BATS_TEST_TIMEOUT=$BATS_TEST_TIMEOUT" >> "$CALLS"\necho "coverage.sh KCOV_NAME=$KCOV_NAME" >> "$CALLS"\n[ -n "$KCOV_SLEEP" ] && exec sleep "$KCOV_SLEEP" >/dev/null 2>&1\necho "3 tests passed under kcov"\nexit ${KCOV_RC:-0}\n' > "$TT/coverage.sh"
  cat > "$TT/coverage-floors.py" <<'PY'
import os, sys
base = sys.argv[sys.argv.index("--base-floors") + 1]
with open(os.environ["CALLS"], "a") as f:
    f.write("floors base " + open(base).read().strip() + "\n")
if os.environ.get("FLOORS_SLEEP"):
    os.execvp("sleep", ["sleep", os.environ["FLOORS_SLEEP"]])
print("coverage floors: " + ("ok" if os.environ.get("FLOORS_RC", "0") == "0" else "1 below its floor"))
sys.exit(int(os.environ.get("FLOORS_RC", "0")))
PY
  echo '{"v": "base"}' > "$SRC/coverage-floors.json"
  chmod +x "$TT/coverage.sh"
  git -C "$SRC" add -A && git -C "$SRC" commit -qm full && git -C "$SRC" branch -f topic main
  git -C "$SRC" update-ref refs/remotes/origin/main "$(git -C "$SRC" rev-parse main)"
}
# The gate's own container run (the bash 3.2 runs come before it, and are not what these tests mean).
first_run() { grep -m1 '^docker run .* crewkit-ubuntu bash /run.sh' "$CALLS"; }
# ci_image: the bash 3.2 image reference as the repository's own ci.yml pins it (the one place).
ci_image() { awk '$1 == "BASH32:" { print $2; exit }' "$REPO/.github/workflows/ci.yml"; }

# base_run [ARGS...]: a plain gate run of topic into $BASE (no specs, unless given), its summary the base claim.
base_run() { BASE="$BATS_TEST_TMPDIR/base"; run flock "$CREWKIT_HEAVY_LOCK" "$LG" topic "$BASE" "$@"; [ "$status" -eq 0 ]; : > "$CALLS"; }
mo_gate() { LINUX_GATE_MUTANTS_ONLY=1 gate "$@"; }
# host_quiet_after_hang LOG: true when nothing at all is recorded in LOG after its "bash32 hang" line (the
# hang is the last record), so any later git or tar write fails it however its pieces interleave.
host_quiet_after_hang() {
  local tail13
  tail13=$(tail -c 13 "$1"; printf x); tail13=${tail13%x}   # the x guard keeps the trailing newline
  if [[ $tail13 != $'\nbash32 hang\n' && $tail13 != $'bash32 hang\n' ]]; then echo "host work after the timeout: $(sed -n '/^bash32 hang$/,$p' "$1")" >&2; return 1; fi
}
