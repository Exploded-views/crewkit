#!/usr/bin/env bash
# mutate.sh: mutation check for install.sh's key lines.
#
# Each mutant below breaks one safety line. The bats suite must fail on every one ("killed").
# A mutant the suite still passes ("survived") means a key line has no test that guards it.
# A mutant named "downgrade: ..." meets the one test it names first, then the downgrade tests, since they come
# last in the suite and are the ones that catch it; only when they all pass does it meet the full suite.
# Exit 0 = all killed, 1 = a mutant survived or didn't apply, 2 = bad arguments.
# --slice K/N (or --slice=K/N), 1 <= K <= N, takes entries K, K+N, K+2N, ... of the list, as mutate.py does;
# the unmutated runs are the same as without it. CI runs the list as four such slices.
set -euo pipefail
# The arguments come first: a bad one ends the script before anything runs.
bad_args() { echo "mutate: $1" >&2; exit 2; }
want="--slice wants K/N with 1 <= K <= N (whole numbers)"
k=1 n=1 sliced=
while (($#)); do
  case $1 in
    --slice) (($# > 1)) || bad_args "$want"; value=$2; shift 2 ;;
    --slice=*) value=${1#--slice=}; shift ;;
    *) bad_args "the only argument is --slice K/N" ;;
  esac
  [[ -z $sliced ]] || bad_args "--slice given twice"
  [[ $value =~ ^([0123456789]{1,6})/([0123456789]{1,6})$ ]] || bad_args "$want"
  k=$((10#${BASH_REMATCH[1]})) n=$((10#${BASH_REMATCH[2]})) sliced=1
  ((k >= 1 && k <= n)) || bad_args "$want"
done
# A mutation run is a heavy job: refuse without the heavy lock (tools/heavy_lock.py).
python3 -I "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/heavy_lock.py" tools/mutate.sh || exit 1
# Every suite run is confined (tools/signal_scope.py: it can signal only itself and what it starts),
# and there is no way to run unconfined. Refuse now where that can't be set, before anything else.
scope="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/signal_scope.py"
python3 -I "$scope" --check || exit 1
root=$(git rev-parse --show-toplevel)
src="$root/install.sh"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# name@@exact text in install.sh@@replacement, and for a downgrade mutant @@the name of the test that kills it
# shellcheck disable=SC2016  # the mutants are literal code, not expansions
mutants=(
  'sha256 compare always passes@@[[ $got == "$2" ]] ||@@true ||'
  'curl without https-only@@--proto '"'"'=https'"'"' --tlsv1.2 @@--tlsv1.2 '
  'TODO tag counts as pinned@@[[ -n $pin_tag && $pin_tag != TODO* ]]@@[[ -n $pin_tag ]]'
  'blank hash allowed@@[[ -n $pin_sha ]] ||@@true ||'
  'hash format unchecked@@[[ $pin_sha =~ ^[0-9a-f]{64}$ ]] ||@@true ||'
  'URL scheme unchecked@@[[ $pin_url =~ ^https://[A-Za-z0-9.-]+/[A-Za-z0-9./_-]+$ ]] ||@@true ||'
  'special files allowed in archives@@if grep -qv '"'"'^[-d]'"'"' <<<"$listing"; then@@if false; then'
  '.. allowed in archive paths@@if [[ $member == /* || $member =~ (^|/)\.\.(/|$) ]]; then@@if [[ $member == /* ]]; then'
  'absolute archive paths allowed@@if [[ $member == /* || $member =~ (^|/)\.\.(/|$) ]]; then@@if [[ $member =~ (^|/)\.\.(/|$) ]]; then'
  'tag format unchecked@@  [[ $pin_tag =~ ^v[0-9]+@@  true || [[ $pin_tag =~ ^v[0-9]+'
  'bitc binary presence unchecked@@[[ -f $tmp/bitc/bitc ]] || die@@true || die'
  'inherited tmp honoured@@tmp='"''"'@@:'
  'ERR trap removed@@trap '"'"'exit 1'"'"' ERR@@:'
  'earlier backup overwritten@@while [[ -e $bak ]]; do@@while false; do'
  'bootstrap flags echoed@@(+${#bootstrap_args[@]} flag(s) after --)@@${bootstrap_args[*]}'
  'gitleaks checksums cross-check skipped@@grep -qxF "$pin_sha  $asset" "$tmp/$sums"@@true'
  'gitleaks version not checked@@if [[ $reported != "$ver" && $reported != "v$ver" ]]; then@@if false; then'
  'gitleaks sha256 not recorded@@  sha256 "$dir/.gitleaks.new" > "$dir/.gitleaks.sha256.new"@@  echo x > "$dir/.gitleaks.sha256.new"'
  'gitleaks x64 naming dropped@@[[ $arch == amd64 ]] && garch=x64@@:'
  'bitc checksums.txt cross-check skipped@@grep -qxF "$pin_sha  $asset" "$tmp/checksums.txt"@@true'
  'bitc version not checked@@if [[ $reported != *"\"version\":\"${pin_tag#v}\""* ||@@if [[ -z x ||'
  'bitc version prefix accepted@@*"\"version\":\"${pin_tag#v}\""*@@*"\"version\":\"${pin_tag#v}"*'
  'bitc release flag not checked@@ || $reported != *'"'"'"release":true'"'"'* ]]; then@@ ]]; then'
  'bitc replaced before the version check@@install -m 0755 "$tmp/bitc/bitc" "$bin/.bitc.new"@@install -m 0755 "$tmp/bitc/bitc" "$bin/.bitc.new"; cp "$bin/.bitc.new" "$bin/bitc"'
  'bootstrap pause becomes a failure@@    exit 3@@    exit 1'
  'edited rules not backed up@@    run cp "$rules" "$bak"@@    :'
  'pre-release suffix allows any character@@  [[ $pin_tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z][0-9A-Za-z.-]*)?$ ]]@@  [[ $pin_tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-.*)?$ ]]'
  'pin checks follow the locale@@  local LC_ALL=C@@  :'
  'version check reads every line@@  reported=${reported%%$'"'"'\n'"'"'*}@@  :'
  'SHA256SUMS cross-check skipped@@grep -qxF "$pin_sha  $asset" "$tmp/SHA256SUMS"@@true'
  'bootstrap not given --prebuilt-dir@@--prebuilt-dir "$dir" ${bootstrap_args[@]+@@${bootstrap_args[@]+'
  'release layout unchecked@@[[ -f $dir/$f ]] || die@@true || die'
  'already-added marketplace not detected@@if grep -Eq '"'"'"name": *"crewkit"'"'"' <<<"$markets"; then@@if false; then'
  'installed plugins not detected@@    if grep -Eq "\"id\": *\"$p@crewkit\"" <<<"$plugins"; then@@    if false; then'
  'current rules fragment rewritten@@  if cmp -s "$fragment" "$rules" 2>/dev/null; then@@  if false; then'
  'dry run queries claude@@  if ((yes)); then
    markets=@@  if true; then
    markets='
  'usage errors exit 0@@    *) usage >&2; exit 64 ;;@@    *) usage >&2; exit 0 ;;'
  'bootstrap failure ignored@@((rc == 0)) || die "bootstrap failed@@true || die "bootstrap failed'
  'memsync version not checked@@  check_version "claude-memsync $pin_tag" "$dir/claude-memsync" version@@  true'
  'version prefix accepted@@  [[ $reported == "$want" ]] ||@@  [[ $reported == "$want"* ]] ||'
  'herdr sha compare skipped@@    fetch_verified "$pin_url/$pin_tag/$asset" "$pin_sha" "$tmp/$asset"
    # The release'"'"'s own .sha256@@    fetch "$pin_url/$pin_tag/$asset" "$tmp/$asset"
    # The release'"'"'s own .sha256'
  'herdr .sha256 cross-check skipped@@  grep -qxF "$pin_sha  $asset" "$tmp/$asset.sha256"@@  true'
  'herdr archive unpacked without safe_extract@@  safe_extract "$tmp/$asset" "$tmp/herdr"@@  mkdir -p "$tmp/herdr"; tar -xzf "$tmp/$asset" -C "$tmp/herdr"'
  'herdr binary presence unchecked@@  [[ -f $tmp/herdr/herdr && ! -L $tmp/herdr/herdr ]] || die@@  true || die'
  'herdr version not checked@@  check_version "herdr ${pin_version:-${pin_tag#v}}" "$tmp/herdr/herdr" --version@@  true'
  'herdr HERDR_VERSION ignored@@  check_version "herdr ${pin_version:-${pin_tag#v}}" "$tmp/herdr/herdr" --version@@  check_version "herdr ${pin_tag#v}" "$tmp/herdr/herdr" --version'
  'herdr HERDR_VERSION not read@@      "$2_VERSION") pin_version=$value ;;@@      "$2_VERSION") : ;;'
  'herdr HERDR_VERSION format unchecked@@  [[ -z $pin_version ||@@  [[ true ||'
  'herdr replaced before the version check@@  check_version "herdr ${pin_version:-${pin_tag#v}}" "$tmp/herdr/herdr" --version@@  mkdir -p "$bin"; cp "$tmp/herdr/herdr" "$bin/herdr"
  check_version "herdr ${pin_version:-${pin_tag#v}}" "$tmp/herdr/herdr" --version'
  'herdr claude integration not installed@@      guard_hooks "$HOME/.claude/settings.json" "herdr integration install claude" herdr_integration claude || rc=$?@@      :'
  'herdr other integrations not installed@@      herdr_integration "$kind" || rc=$?@@      :'
  'herdr integration failure always a note@@    elif [[ $integration_out == *"directory not found at "* ]]; then@@    elif true; then'
  'herdr integration hooks unguarded@@      guard_hooks "$HOME/.claude/settings.json" "herdr integration install claude" herdr_integration claude || rc=$?@@      herdr_integration claude || rc=$?'
  'hook backup failure unchecked@@ || die "could not back up $settings to $backup; $label was not run"@@ || true'
  'hook restore failure unchecked@@ || die "$label changed $settings and it could not be put back; your original is at $backup"@@ || true'
  'stale hook backup overwritten@@  if [[ -e $backup ]]; then@@  if false; then'
  'hook backup left behind@@    rm -f "$backup"@@    :'
  'rtk version not checked@@  check_version "rtk ${pin_tag#v}" "$tmp/rtk/rtk" --version@@  true'
  'rtk init without --auto-patch@@  guard_hooks "$settings" "rtk init -g" "$bin/rtk" init -g --auto-patch </dev/null@@  guard_hooks "$settings" "rtk init -g" "$bin/rtk" init -g </dev/null'
  'cursor-agent integration named after the command@@    if command -v "$a" >/dev/null; then echo "${a%-agent}"; fi@@    if command -v "$a" >/dev/null; then echo "$a"; fi'
  'rtk checksums.txt cross-check skipped@@  grep -qxF "$pin_sha  $asset" "$tmp/rtk-checksums.txt"@@  true'
  'rtk binary presence unchecked@@  [[ -f $tmp/rtk/rtk ]] || die@@  true || die'
  'rtk hooks not compared after init@@      grep -qxF -- "$c" <<<"$after" || lost="$lost [$c]"@@      true'
  'rtk backup not restored@@    if ((rc != 0)) || [[ -n $lost ]]; then@@    if false; then'
  'rtk init failure ignored@@  ((rc == 0)) || die "rtk init -g failed@@  true || die "rtk init -g failed'
  'rtk init re-run guard removed@@  if [[ -f $settings ]] && jq -e@@  if false && jq -e'
  'rtk invalid settings.json not refused@@ || die "$settings is not valid JSON; fix it, then re-run"@@ || true'
  'rtk jq presence unchecked@@  command -v jq >/dev/null || die@@  true || die'
  'crew-nodes not installed@@  for p in crew-nodes agent-practice memory-notices; do@@  for p in agent-practice memory-notices; do'
  'plugins step fails without claude@@    echo "  skipped: claude (Claude Code) is not on PATH; install it, then re-run with --only plugins"
    outcome=skipped
    return 0@@    die "claude is not on PATH"'
  'memsync pause skipped (bootstrap runs anyway)@@  if ((${#bootstrap_args[@]} == 0)); then
    echo "  $(pause_note paused)"@@  if false; then
    echo "  $(pause_note paused)"'
  'paused exit 3 dropped (exits 0)@@  exit 3
fi@@  exit 0
fi'
  'dry-run pause note missing@@    ((yes)) || echo "  $(pause_note "would pause")"@@    :'
  'bare script name left unrunnable@@[[ $self == */* ]] || self=./$self@@:'
  'later steps not run after a pause@@    paused+=(memsync)
    outcome=paused
    return 0@@    paused+=(memsync)
    outcome=paused
    echo "install.sh: paused" >&2; exit 3'
  'pin file sourced@@  done < "$file"@@  done < "$file"; source "$file"'
  'existing crewkit overwritten@@  if [[ -e $dest || -L $dest ]]; then
    die "$dest exists and is not a link to $src: not replacing it (move it away, then re-run with --only cli)"
  fi
  run mkdir -p "$HOME/.local/bin"
  run ln -s "$src" "$dest"@@  run mkdir -p "$HOME/.local/bin"
  run ln -sf "$src" "$dest"'
  'cli: any link counts as current@@  if [[ -L $dest && $(readlink "$dest") == "$src" ]]; then@@  if [[ -L $dest ]]; then'
  'cli: bash version never checked@@  [[ -f $src && -x $src ]] || die "$src is missing or not executable"
  need_bash44@@  [[ -f $src && -x $src ]] || die "$src is missing or not executable"'
  'cli: any bash 4.x accepted@@((10#${BASH_REMATCH[1]} > 4))@@((10#${BASH_REMATCH[1]} > 3))'
  'cli: bash 4.3 accepted@@((10#${BASH_REMATCH[2]} >= 4))@@((10#${BASH_REMATCH[2]} >= 3))'
  'cli: a failed probe counts as a good bash@@v=$(bash_version "$bash_path") || v='"''"'@@v=$(bash_version "$bash_path") || v='"'5.0'"
  'cli: probe asks the running bash, not the one on PATH@@  env -u BASH_ENV "$1" -c "echo \"\${BASH_VERSINFO[0]}.\${BASH_VERSINFO[1]}\"" 2>/dev/null@@  echo "${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}"'
  'cli: Homebrew bash never offered@@    if bash44_ok "$hv"; then@@    if false; then'
  'cli: a too-old Homebrew bash is offered@@    if bash44_ok "$hv"; then@@    if [[ -n $hv ]]; then'
  'cli: old-bash message drops brew install bash@@On macOS: brew install bash, and put it first on PATH, then@@On macOS: get a newer bash, and put it first on PATH, then'
  'already current: bitc downloads again@@  if installed_is_pinned "$bin/bitc"@@  if false && installed_is_pinned "$bin/bitc"'
  'already current: gitleaks downloads again@@  if installed_is_pinned "$dir/gitleaks"@@  if false && installed_is_pinned "$dir/gitleaks"'
  'already current: herdr downloads again@@  if installed_is_pinned "$bin/herdr"@@  if false && installed_is_pinned "$bin/herdr"'
  'already current: rtk downloads again@@  if installed_is_pinned "$bin/rtk"@@  if false && installed_is_pinned "$bin/rtk"'
  'already current: the installed version not compared@@  [[ $installed == "$want" ]] || return 1@@  :'
  'already current: a link counts@@    [[ -f $f && ! -L $f && -O $f ]] || return 1@@    [[ -f $f ]] || return 1'
  'already current: the record not compared@@  cmp -s <(printf '"'"'%s\n'"'"' "$got") "$record"@@  true'
  'already current: only the record'"'"'s first line read@@  cmp -s <(printf '"'"'%s\n'"'"' "$got") "$record"@@  [[ $(head -n 1 "$record") == "$got" ]]'
  'already current: the pin not compared (herdr, rtk)@@  cmp -s <(printf '"'"'%s\n'"'"' "$got") "$record"@@  [[ $(cut -d'"'"' '"'"' -f1 "$record") == "${got%% *}" ]]'
  'already current: the pin record not compared (bitc, gitleaks)@@    cmp -s <(printf '"'"'%s %s\n'"'"' "$got" "$sha") "$pinned" || return 1@@    :'
  'already current: only the archive half of the pin record compared (bitc, gitleaks)@@    cmp -s <(printf '"'"'%s %s\n'"'"' "$got" "$sha") "$pinned" || return 1@@    [[ $(cut -d'"'"' '"'"' -f2 "$pinned") == "$sha" ]] || return 1'
  'already current: the pin record may be a link@@ ${pinned:+"$pinned"}; do@@; do'
  'already current: bitc pin record not written@@  printf '"'"'%s %s\n'"'"' "$(cat "$share/.bitc.sha256.new")" "$pin_sha" > "$share/.bitc.pin.sha256.new"@@  echo x > "$share/.bitc.pin.sha256.new"'
  'already current: gitleaks pin record not written@@  printf '"'"'%s %s\n'"'"' "$(cat "$dir/.gitleaks.sha256.new")" "$pin_sha" > "$dir/.gitleaks.pin.sha256.new"@@  echo x > "$dir/.gitleaks.pin.sha256.new"'
  'already current: bitc pin record kept while the binary is replaced@@  rm -f "$share/bitc.pin.sha256"@@  :'
  'already current: gitleaks pin record kept while the binary is replaced@@  rm -f "$dir/gitleaks.pin.sha256"@@  :'
  'already current: bitc modes left as they are@@chmod 0755 "$bin/bitc"; chmod 0644 "$record" "$pin_record"@@:'
  'already current: gitleaks mode left as it is@@then chmod 0755 "$dir/gitleaks"; fi@@then :; fi'
  'already current: herdr mode left as it is@@    chmod 0755 "$bin/herdr"@@    :'
  'already current: rtk mode left as it is@@    chmod 0755 "$bin/rtk"@@    :'
  'already current: a dry run changes a mode@@if ((yes)); then chmod 0755 "$dir/gitleaks"; fi@@chmod 0755 "$dir/gitleaks"'
  'already current: rtk skips its hook set-up@@    if ((set_up)); then outcome=current; fi@@    outcome=current; return 0'
  'already current: rtk current with its hook gone@@    if ((set_up)); then outcome=current; fi@@    outcome=current'
  'already current: herdr skips its integrations@@have=1 outcome=current unknown_build=0@@outcome=current; return 0'
  'already current: herdr still says the build is unknown@@have=1 outcome=current unknown_build=0@@have=1 outcome=current'
  'herdr elsewhere: the copies are not named@@    [[ -f $found && -x $found ]] || continue@@    continue'
  'herdr elsewhere: our own directory counted as another@@    if [[ ${dir%/} == "$ours" || $dir -ef $ours ]]; then@@    if false; then'
  'herdr elsewhere: a link to ours counted as another@@    if [[ ! -L $ours/herdr && $found -ef $ours/herdr ]]; then@@    if false; then'
  'herdr elsewhere: a copy ours only links to taken for ours@@    if [[ ! -L $ours/herdr && $found -ef $ours/herdr ]]; then@@    if [[ $found -ef $ours/herdr ]]; then'
  'herdr elsewhere: a duplicate named twice@@    ((!again)) || continue@@    :'
  'herdr elsewhere: a path printed raw@@    printf -v shown %q "$found"@@    shown=$found'
  'herdr elsewhere: said to run before it is there@@  if [[ $first == "$ours/herdr" && ! (-f $ours/herdr && -x $ours/herdr) ]]; then@@  if false; then'
  'herdr elsewhere: a directory taken to run@@! (-f $ours/herdr && -x $ours/herdr)@@! -x $ours/herdr'
  'herdr elsewhere: a restart advised when another copy wins@@  if [[ $first == "$ours/herdr" ]]; then@@  if true; then'
  'herdr elsewhere: removal offered before ours is checked@@  herdr_elsewhere@@  herdr_elsewhere; if ((herdr_removable)); then echo "  note: brew uninstall herdr"; fi'
  'herdr elsewhere: removal offered with ours off the PATH@@  if ((brewed && on_path)); then herdr_removable=1; fi@@  if ((brewed)); then herdr_removable=1; fi'
  'herdr elsewhere: removal never offered@@  if ((brewed && on_path)); then herdr_removable=1; fi@@  :'
  'herdr elsewhere: version not read from the link@@      target=$(readlink "$found") || target='"''"'@@      target='"''"''
  'herdr elsewhere: the winner ignores PATH order@@    first=${first:-$found}@@    first=$found'
  'herdr elsewhere: the brew line without a Homebrew copy@@  if ((brewed && on_path)); then herdr_removable=1; fi@@  if ((on_path)); then herdr_removable=1; fi'
  'herdr elsewhere: the notes printed with no other copy@@  [[ -n $seen ]] || return 0@@  :'
  'herdr elsewhere: the found program run for its version@@    seen+=$found$'"'"'\n'"'"'@@    seen+=$found$'"'"'\n'"'"'; "$found" --version >/dev/null 2>&1 || true'
  'herdr elsewhere: never looked for@@  herdr_elsewhere@@  :'
  'downgrade: a newer installed tool is replaced@@  if version_newer "$installed" "$against"; then@@  if false; then@@downgrade, bitc: a newer installed one is refused even with --yes; nothing downloaded or changed'
  'downgrade: an unreadable version is replaced@@((allow_downgrade)) || die "the installed $tool version@@true || die "the installed $tool version@@downgrade, bitc: an unreadable version is refused; --allow-downgrade replaces it'
  'downgrade: --allow-downgrade ignored@@--allow-downgrade) allow_downgrade=1 ;;@@--allow-downgrade) : ;;@@downgrade, bitc: --allow-downgrade replaces a newer one and says so in one line'
  'downgrade: allowed without the flag@@allow_downgrade=0@@allow_downgrade=1@@downgrade, bitc: a newer installed one is refused even with --yes; nothing downloaded or changed'
  'downgrade: --yes alone lets a newer one through@@((allow_downgrade)) || die "the installed $tool is@@((allow_downgrade || yes)) || die "the installed $tool is@@downgrade, bitc: a newer installed one is refused even with --yes; nothing downloaded or changed'
  'downgrade: bitc not checked@@  guard_downgrade bitc @@  : guard_downgrade bitc @@downgrade, bitc: a newer installed one is refused even with --yes; nothing downloaded or changed'
  'downgrade: gitleaks not checked@@  guard_downgrade gitleaks @@  : guard_downgrade gitleaks @@downgrade, gitleaks: a newer installed one is refused even with --yes; nothing downloaded or changed'
  'downgrade: memsync not checked@@  guard_downgrade memsync @@  : guard_downgrade memsync @@downgrade, memsync: a newer installed one is refused before its bootstrap; nothing downloaded'
  'downgrade: herdr not checked@@  guard_downgrade herdr @@  : guard_downgrade herdr @@downgrade, herdr: a newer installed one is refused even with --yes; nothing downloaded or changed'
  'downgrade: rtk not checked@@  guard_downgrade rtk @@  : guard_downgrade rtk @@downgrade, rtk: a newer installed one is refused even with --yes; nothing downloaded or changed'
  'downgrade: checked only after the download@@  guard_downgrade bitc "$bin/bitc" "${pin_tag#v}" "${pin_tag#v}" '"'"'"release":true'"'"' "\"version\":\"$version_re\"" version --json
  local record="$HOME/.local/share/crewkit/bitc.sha256" pin_record="$HOME/.local/share/crewkit/bitc.pin.sha256"
  if installed_is_pinned "$bin/bitc" "${pin_tag#v}" "$record" "$pin_sha" "$pin_record"; then
    echo "  bitc $pin_tag is installed already: nothing to download"
    outcome=current
    # The modes tools/heavy_lock.py asks for, as an install would leave them.
    if ((yes)); then chmod 0755 "$bin/bitc"; chmod 0644 "$record" "$pin_record"; fi
    return 0
  fi
  ((yes)) || return 0
  workdir
  fetch_verified "$pin_url/$pin_tag/$asset" "$pin_sha" "$tmp/$asset"@@  local record="$HOME/.local/share/crewkit/bitc.sha256" pin_record="$HOME/.local/share/crewkit/bitc.pin.sha256"
  if installed_is_pinned "$bin/bitc" "${pin_tag#v}" "$record" "$pin_sha" "$pin_record"; then
    echo "  bitc $pin_tag is installed already: nothing to download"
    outcome=current
    # The modes tools/heavy_lock.py asks for, as an install would leave them.
    if ((yes)); then chmod 0755 "$bin/bitc"; chmod 0644 "$record" "$pin_record"; fi
    return 0
  fi
  ((yes)) || return 0
  workdir
  fetch_verified "$pin_url/$pin_tag/$asset" "$pin_sha" "$tmp/$asset"
  guard_downgrade bitc "$bin/bitc" "${pin_tag#v}" "${pin_tag#v}" '"'"'"release":true'"'"' "\"version\":\"$version_re\"" version --json@@downgrade, bitc: a newer installed one is refused even with --yes; nothing downloaded or changed'
  'downgrade: not checked in a dry run@@  [[ -e $bin || -L $bin ]] || return 0@@  ((yes)) || return 0
  [[ -e $bin || -L $bin ]] || return 0@@downgrade, bitc: the dry run prints the plan line and the refusal, and exits 1'
  'downgrade: a dangling link counts as nothing installed@@  [[ -e $bin || -L $bin ]] || return 0@@  [[ -e $bin ]] || return 0@@downgrade: a dangling link or a non-executable file is unreadable, for each of the five'
  'downgrade: bitc release flag not required@@"${pin_tag#v}" '"'"'"release":true'"'"' @@"${pin_tag#v}" '"'"''"'"' @@downgrade: a bitc with release false is unreadable, whatever its version'
  'downgrade: a failed version command is believed@@  wait "$pid" || rc=$?@@  wait "$pid" || true@@downgrade: a failing version command or odd output is unreadable'
  'downgrade: no time limit@@limit=50 nap=0.1@@limit=100000 nap=0.1@@downgrade: a version command that hangs is unreadable and is killed'
  'downgrade: a hung command is not killed@@kill -KILL "$pid" || true@@:@@downgrade: a version command that hangs is unreadable and is killed'
  'downgrade: a hung command only gets TERM@@kill -KILL "$pid"@@kill -TERM "$pid"@@downgrade: a hanging version command that ignores TERM is killed too'
  'downgrade: versions compared as text@@  if ((${#a} > ${#b})); then order=1
  elif ((${#a} < ${#b})); then order=-1@@  if false; then order=1
  elif false; then order=-1@@downgrade: versions are ordered by semver precedence, without overflow'
  'downgrade: leading zeros not dropped@@  a=${a#"${a%%[!0]*}"}@@  :@@downgrade: an older installed tool is replaced, for each of the five'
  'downgrade: a release is not above its pre-release@@  [[ -n $ap ]] || return 0@@  [[ -n $ap ]] || return 1@@downgrade: versions are ordered by semver precedence, without overflow'
  'downgrade: more pre-release fields not higher@@    [[ -n $bp ]] || return 0@@    [[ -n $bp ]] || return 1@@downgrade: versions are ordered by semver precedence, without overflow'
  'downgrade: a numeric identifier above an alphanumeric one@@elif [[ $x =~ ^[0-9]+$ ]]; then order=-1@@elif [[ $x =~ ^[0-9]+$ ]]; then order=1@@downgrade: versions are ordered by semver precedence, without overflow'
  'downgrade: herdr build line missing after the download@@if ((unknown_build)) && ! cmp -s "$tmp/herdr/herdr" "$bin/herdr"; then@@if false; then@@downgrade, herdr: an equal base version with a different file installs, saying the build can'"'"'t be compared'
  'downgrade: herdr build line for an identical file@@if ((unknown_build)) && ! cmp -s "$tmp/herdr/herdr" "$bin/herdr"; then@@if ((unknown_build)); then@@downgrade, herdr: an identical file gets no build-number line'
  'downgrade: herdr build line missing in a dry run@@if ((!yes && unknown_build)); then@@if false; then@@downgrade, herdr: a dry run can'"'"'t compare files, so an equal base version gets the line'
  'downgrade: an installed pre-release compared with the base@@if [[ $installed == *-* ]]; then against=$pin; else against=$base; fi@@against=$base@@downgrade, herdr: a pre-release is compared with the tag, a bare version with the base'
  'downgrade: a bare version compared with the tag@@if [[ $installed == *-* ]]; then against=$pin; else against=$base; fi@@against=$pin@@downgrade, herdr: an equal base version with a different file installs, saying the build can'"'"'t be compared'
  'downgrade: the herdr base keeps the pre-release part@@base=${pin_version:-${base%%-*}}@@base=${pin_version:-$base}@@downgrade, herdr: a pre-release is compared with the tag, a bare version with the base'
  'downgrade: HERDR_VERSION not the herdr base@@base=${pin_version:-${base%%-*}}@@base=${base%%-*}@@downgrade, herdr: a pre-release is compared with the tag, a bare version with the base'
  'downgrade: a build is never unknown@@unknown_build=1@@:@@downgrade, herdr: an equal base version with a different file installs, saying the build can'"'"'t be compared'
  'downgrade: a build unknown under a tag with no pre-release@@$installed == "$base" && $pin == *-* ]]@@$installed == "$base" ]]@@downgrade, herdr: no build-number line for an older base, or without HERDR_VERSION'
  'downgrade: the directory check dropped@@[[ ! -d $bin ]] || die@@true || die@@downgrade: a directory, or a link to one, is refused for each of the five, with --allow-downgrade too'
  'downgrade: --allow-downgrade lets a directory through@@[[ ! -d $bin ]] || die@@[[ ! -d $bin ]] || ((allow_downgrade)) || die@@downgrade: a directory, or a link to one, is refused for each of the five, with --allow-downgrade too'
  'downgrade: the version command not killed on exit@@kill -KILL "$job" || true@@:@@downgrade: a TERM to the installer while it asks a version kills that command too'
  'downgrade: on_exit not told that a version was asked@@asked=1@@:@@downgrade: a TERM to the installer while it asks a version kills that command too'
  'downgrade: on_exit told only once the pid is read@@  asked=1
  "$@" </dev/null >"$tmp/installed-version" 2>/dev/null 9>&- &
  pid=$!@@  "$@" </dev/null >"$tmp/installed-version" 2>/dev/null 9>&- &
  pid=$!
  asked=1@@downgrade: a TERM between the start of a version command and the line that reads its pid kills it too'
  'downgrade: the sleep fallback dropped@@else nap=1 limit=5@@else polls=$((polls + 1))@@downgrade: where sleep takes no fractions, a tool that needs a while is still read'
  'downgrade: no limit where sleep takes no fractions@@nap=1 limit=5@@nap=1 limit=100000@@downgrade: where sleep takes no fractions, a hanging version command is still limited and killed'
)


# The suite is tests/install.bats, the one that runs install.sh (the whole bats run takes
# minutes per mutant). --abort stops a killed mutant at its first failing test.
bats=$("$root/tools/get-bats.sh")
# The launcher's exit 97 means "not contained, the suite did not run", and its 126 and 127 (or bash's
# own, python3 missing) mean the suite could not be started: each stops the script with an error. None
# is ever a kill (a baseline or a mutant that "failed" for that reason proves nothing).
# suite [BATS ARG...], suite_run [BATS ARG...]: the TAP output is in $tmp/suite.out.
suite() { python3 -I "$scope" -- "$bats" --abort --formatter tap "$@" "$root/tests/install.bats" >"$tmp/suite.out" 2>"$tmp/suite.err"; }
suite_run() {
  suite_rc=0
  suite "$@" || suite_rc=$?
  if ((suite_rc == 97)); then
    echo "mutate: the suite was not contained (exit 97 from signal_scope.py), so nothing ran: $(tail -n 1 "$tmp/suite.err")" >&2
    exit 1
  elif ((suite_rc == 126 || suite_rc == 127)); then
    echo "mutate: the suite could not be started (exit $suite_rc: not executable or not found), so nothing ran: $(tail -n 1 "$tmp/suite.err")" >&2
    exit 1
  fi
}

first=(--filter '^downgrade')   # the first set: the tests a downgrade mutant meets first

# first_set NAME BATS_ARG...: run only the tests the arguments pick on the mutant; succeed when one of them
# failed (a kill). When all passed, fail, and the caller goes on to more tests. No test run, or a failed run without a failing test (a
# filter that matches nothing, a crash), proves nothing: stop with an error.
first_set() {
  local mutant=$1; shift
  INSTALL_SH="$tmp/install.sh" suite_run "$@"
  if ((suite_rc != 0)) && grep -q '^not ok ' "$tmp/suite.out"; then return 0; fi
  if ((suite_rc == 0)) && grep -q '^ok ' "$tmp/suite.out"; then return 1; fi
  echo "mutate: the downgrade tests, run first for '$mutant', exited $suite_rc without a passing or a failing result: that proves nothing" >&2
  exit 1
}

# only TEST: a filter that matches the test of exactly this name.
# shellcheck disable=SC2001  # a class of characters, each kept behind a backslash
only() { printf '^%s$' "$(sed 's/[][\.*^$+?(){}|]/\\&/g' <<<"$1")"; }

# named_test NAME TEST: the test a mutant names must be there and pass alone on the unmutated install.sh, for the
# same reason as the first set below; else stop with an error. Once per test. A name that is wrong in any other way
# only costs time: the mutant passes that test and goes on to the first set.
checked=$'\n'
named_test() {
  [[ $checked != *$'\n'"$2"$'\n'* ]] || return 0
  suite_run --filter "$(only "$2")"
  { ((suite_rc == 0)) && grep -q '^ok ' "$tmp/suite.out"; } || {
    echo "mutate: the test '$2', named by '$1', fails alone on the unmutated install.sh, or is not there (exit $suite_rc)" >&2
    exit 1
  }
  checked+=$2$'\n'
}

# The first set must pass on its own, unmutated: a downgrade test that needs one outside the set would fail there
# for every downgrade mutant, and each would count as killed.
suite_run "${first[@]}"
if ((suite_rc != 0)) || ! grep -q '^ok ' "$tmp/suite.out"; then
  echo "mutate: the downgrade tests alone fail on the unmutated install.sh, or none ran (exit $suite_rc); fix them first" >&2
  exit 1
fi

# Baseline: a broken suite would "kill" every mutant, so it must pass unmutated first.
suite_run
((suite_rc == 0)) || { echo "mutate: the unmutated suite fails; fix it first"; exit 1; }

survived=0 taken=0
for ((i = k - 1; i < ${#mutants[@]}; i += n)); do
  m=${mutants[i]} taken=$((taken + 1))
  name=${m%%@@*}; rest=${m#*@@}; old=${rest%%@@*}; new=${rest#*@@}; by=
  if [[ $new == *@@* ]]; then by=${new#*@@}; new=${new%%@@*}; fi
  python3 - "$src" "$tmp/install.sh" "$old" "$new" <<'PY' || { echo "  NOT APPLIED  $name"; survived=1; continue; }
import sys
src, dst, old, new = sys.argv[1:]
text = open(src).read()
if text.count(old) != 1:
    sys.exit(1)
open(dst, "w").write(text.replace(old, new))
PY
  chmod +x "$tmp/install.sh"
  # A mutant that doesn't parse "fails" every test for the wrong reason.
  if ! bash -n "$tmp/install.sh" 2>/dev/null; then
    echo "  INVALID      $name (not valid bash; fix the mutant)"; survived=1; continue
  fi
  if [[ -n $by ]]; then
    named_test "$name" "$by"
    if first_set "$name" --filter "$(only "$by")"; then echo "  killed       $name"; continue; fi
  fi
  if [[ $name == "downgrade: "* ]] && first_set "$name" "${first[@]}"; then
    echo "  killed       $name"; continue
  fi
  INSTALL_SH="$tmp/install.sh" suite_run
  if ((suite_rc == 0)); then
    echo "  SURVIVED     $name"; survived=1
  else
    echo "  killed       $name"
  fi
done
((survived)) && { echo "mutate: a mutant survived or didn't apply"; exit 1; }
echo "mutate: ${sliced:+slice $k/$n: }all $taken mutants killed"
