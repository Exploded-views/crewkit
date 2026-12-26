#!/usr/bin/env bats
# Run the setup docs' own shell blocks, with placeholders filled, against stubs.

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOME/crewkit"
  # A stub installer that records exactly the arguments it gets, one per line.
  printf '#!/bin/sh\nfor a in "$@"; do printf "%%s\\n" "$a"; done > "$HOME/args"\n' > "$HOME/crewkit/install.sh"
  chmod +x "$HOME/crewkit/install.sh"
}

# blocks FILE: the page's bash blocks, placeholders filled with test values.
blocks() {
  python3 - "$1" <<'PY'
import re, sys
t = open(sys.argv[1]).read()
fill = {"<path to your crewkit clone>": "crewkit", "<name for this machine>": "test host"}
for b in re.findall(r"```bash\n(.*?)```", t, re.S):
    for k, v in fill.items():
        b = b.replace(k, v)
    print(b)
PY
}

@test "install.md: the dry run passes exactly one -- to the installer" {
  run bash -euc "$(blocks "$REPO/docs/install.md" | sed -n '1,/^crewkit_install /p'; echo 'crewkit_install')"
  [ "$status" -eq 0 ]
  [ "$(grep -cx -- '--' "$HOME/args")" -eq 1 ]
  [ "$(tr '\n' ' ' < "$HOME/args")" = "-- --host test host " ]
}

@test "install.md: an extra bootstrap flag added the documented way still gives one --" {
  local script
  script="$(blocks "$REPO/docs/install.md" | grep -v '^crewkit_install ')"
  run bash -euc "$script"$'\nBOOTSTRAP_FLAGS+=(--org acme)\ncrewkit_install --yes'
  [ "$status" -eq 0 ]
  [ "$(grep -cx -- '--' "$HOME/args")" -eq 1 ]
  [ "$(tr '\n' ' ' < "$HOME/args")" = "--yes -- --host test host --org acme " ]
}

# A bare `wait` also waits on bats's own timeout watchdog, so under BATS_TEST_TIMEOUT it
# hangs until the limit kills the test; so does `wait -n`. Wait on specific pids. bare_waits DIR:
# every *.bats and *.bash under DIR (subdirectories too), a `wait` command with no pid after it
# (the end of the line, ; & |, a redirection or an option, or just (wait)), after dropping a test's name and
# a trailing comment, so prose doesn't count.
bare_waits() {
  local f
  while IFS= read -r f; do
    sed -E 's/^@test "([^"\\]|\\.)*"//; s/(^|[[:space:]])#.*$//' "$f" |
      grep -nE '(^|[;&|({[:space:]])wait([[:space:]]*($|[;&|]|[0-9]*[<>])|[[:space:]]+-[A-Za-z])|\(wait[[:space:]]*\)' | sed "s|^|$f:|"
  done < <(find "$1" -type f \( -name '*.bats' -o -name '*.bash' \) | sort)
  return 0
}

@test "no suite or helper has a bare wait (wait on specific pids)" {
  run bare_waits "$REPO/tests"
  [ -z "$output" ]
}

@test "the bare-wait scan catches every form of a bare wait, and not a wait on pids or prose" {
  local w=wai; w+=t  # spelled out, so this file doesn't trip its own scan
  mkdir -p "$BATS_TEST_TMPDIR/s/sub"
  { printf '%s\n' "  $w" "  $w # c" "  $w 2>/dev/null" "  $w |& cat" "  $w | cat" "  ($w)" "  x=\$($w)" \
      "  $w -n" "  $w -fn" "  true; $w" "  true & $w && true" "  true && $w || true" "  $w>/dev/null"
    printf '@test "one line" { %s; }\n' "$w"; } > "$BATS_TEST_TMPDIR/s/a.bats"
  printf '  %s\n' "$w" > "$BATS_TEST_TMPDIR/s/h.bash"
  printf '  %s\n' "$w" > "$BATS_TEST_TMPDIR/s/sub/b.bats"
  run bare_waits "$BATS_TEST_TMPDIR/s"
  [ "$(printf '%s\n' "$output" | wc -l)" -eq 16 ]
  [[ $output == *"/s/h.bash:1:"* && $output == *"/s/sub/b.bats:1:"* && $output == *"/s/a.bats:14:"* ]]
  printf '%s\n' "  $w \"\$pid\"" "  $w \$p1 \$p2" "  $w \$!" "  $w -- \"\$p\"" "  $w-for-ready" "  ${w}_x" "  $w-n" "  wait_$w" "@test \"a PR that must $w; and $w\" {" \
    "  # we $w; for the lock" "  echo done  # $w" "  await" "  rewait=1" "  sleep 1 &" > "$BATS_TEST_TMPDIR/s/a.bats"
  rm -f "$BATS_TEST_TMPDIR/s/h.bash" "$BATS_TEST_TMPDIR/s/sub/b.bats"
  run bare_waits "$BATS_TEST_TMPDIR/s"
  [ -z "$output" ]
}

# In a bash ANSI-C quoted string, a u or U escape is the character in a UTF-8 locale, but can
# stay the backslash text without one (the Linux container), so a test of bad text then sends
# plain ASCII. u_escapes FILE...: "file:line: why" for each line with such an escape. Every
# dollar-quote opening outside a comment is read on its own up to its closing quote (over later
# lines too), so a stray one, as at the end of a quoted regex, can't hide the next. Escapes are
# read in pairs, so two backslashes before a u are a literal backslash. A trailing comment counts
# as one only when the quoting before it on its line reads cleanly; otherwise it is reported. The
# format argument of printf (single- or double-quoted, after -v NAME and --) is read the same way,
# since printf expands a u or U escape by the locale too. So are the arguments of a printf whose
# format has a %b, and of an echo whose leading options turn on escapes (-e; the last of -e/-E
# wins), since those expand a u or U escape by the locale too. Those arguments may run on over a
# backslash-newline. The tree test reads the files u_escape_files names.
u_escapes() {
  python3 - "$@" <<'PY'
import re, sys
ansi = r"\$\x27(?:\\.|[^\x27\\])*"
# From the start of a line to a comment's "#": whole quoted strings and other code, then "#".
comment = re.compile(
    r"(?:" + ansi + r"\x27|\$\$|\x27[^\x27]*\x27|\x22(?:\\.|\$(?!\()|[^\x22\\$`])*\x22"
    r"|\\.|\$(?!\x27)|[^\x27\x22\\$#]|(?<=[^ \t;&|()])#)*(?<![^ \t;&|()])#")
string = re.compile(ansi, re.S)
for path in sys.argv[1:]:
    with open(path, encoding="utf-8", errors="surrogateescape") as f:
        text = f.read()
    found = set()
    for opening in re.finditer(r"(?=\$\x27)", text):
        at = opening.start()
        start = text.rfind("\n", 0, at) + 1
        c = comment.match(text[start:].split("\n", 1)[0])
        if c and c.end() <= at - start:
            continue
        for e in re.finditer(r"\\(.)", string.match(text, at).group()[2:], re.S):
            if e.group(1) in ("u", "U"):
                found.add(text.count("\n", 0, at + 2 + e.start()) + 1)
    pf = re.compile(r"[ \t]+(?:-v[ \t]+[^ \t;&|)]+[ \t]+)?(?:--[ \t]+)?")
    dq = re.compile(r'(?:\\.|[^"\\])*', re.S)
    ws = re.compile(r"(?:[ \t]|\\\n)*")
    run = re.compile(r"[^ \t;&|)\n'\"]+")
    opt = re.compile(r"[ \t]+(-[neE]+)(?=[ \t;&|)\n]|$)")
    def in_comment(at):
        start = text.rfind("\n", 0, at) + 1
        c = comment.match(text[start:].split("\n", 1)[0])
        return bool(c and c.end() <= at - start)
    def quoted_word(p):
        quote = text[p:p + 1]
        if quote == "'":
            end = text.find("'", p + 1)
            if end < 0:
                return None
            seen = text[p + 1:end]
            return seen, [p + 1 + i for i in range(len(seen))], end + 1
        if quote == '"':
            end = dq.match(text, p + 1).end()
            if text[end:end + 1] != '"':
                return None
            chars, offs = [], []
            for t in re.finditer(r'\\([\\"$\x60])|.', text[p + 1:end], re.S):
                chars.append(t.group(1) or t.group())
                offs.append(p + 1 + t.start())
            return "".join(chars), offs, end + 1
        return None
    def args(p):
        while True:
            p = ws.match(text, p).end()
            if p >= len(text) or text[p] in ";&|)\n#":
                return
            if text[p] in "'\"":
                w = quoted_word(p)
                if w is None:
                    return
                yield w
                p = w[2]
            else:
                m = run.match(text, p)
                if m.end() == p:
                    return
                p = m.end()
    def hits(seen, offs):
        for e in re.finditer(r"\\(.)", seen, re.S):
            if e.group(1) in ("u", "U"):
                found.add(text.count("\n", 0, offs[e.start()]) + 1)
    for word in re.finditer(r"(?:^|(?<=[\s;&|(\x60]))printf(?=[ \t])", text, re.M):
        if in_comment(word.start()):
            continue
        p = pf.match(text, word.end()).end()
        w = quoted_word(p)
        if w is None:
            continue
        seen, offs, end = w
        hits(seen, offs)
        if re.search(r"%[-+ #0]*(?:[1-9][0-9]*)?(?:\.[0-9]*)?b", seen.replace("%%", "")):
            for seen2, offs2, _ in args(end):
                hits(seen2, offs2)
    for word in re.finditer(r"(?:^|(?<=[\s;&|(\x60]))echo(?=[ \t])", text, re.M):
        if in_comment(word.start()):
            continue
        p, escapes = word.end(), False
        while True:
            m = opt.match(text, p)
            if not m:
                break
            letters = re.findall(r"[eE]", m.group(1))
            if letters:
                escapes = letters[-1] == "e"
            p = m.end(1)
        if escapes:
            for seen2, offs2, _ in args(p):
                hits(seen2, offs2)
    for line in sorted(found):
        print(f"{path}:{line}: a u or U escape in a dollar-quoted string, a printf format, or a printf %b or echo -e argument; use hex bytes (docs/testing.md)")
PY
}

# u_escape_files ROOT: the files the u-escape lint reads, the bats files, the bash helpers and the tools' shell scripts.
u_escape_files() {
  local f
  for f in "$1"/tests/*.bats "$1"/tests/*.bash "$1"/tools/*.sh; do
    if [[ -e $f ]]; then printf '%s\n' "$f"; fi
  done
}

@test "no bats file, bash helper or tools script has a u or U escape in a dollar-quoted string or a printf format (spell the bytes in hex)" {
  local files
  files=$(u_escape_files "$REPO")
  # the list is the real one, so an empty or short list can't pass this test by linting nothing
  [[ $'\n'$files$'\n' == *$'\n'"$REPO/tests/docs.bats"$'\n'* ]]
  [[ $'\n'$files$'\n' == *$'\n'"$REPO/tests/helpers.bash"$'\n'* ]]
  [[ $'\n'$files$'\n' == *$'\n'"$REPO/tools/coverage-py.sh"$'\n'* ]]
  run u_escapes $files
  printf '%s\n' "$output"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# The sample lines are put together from d, q and b, so this file passes its own lint.
@test "the u-escape lint reports the file and line of every form of the escape" {
  local d='$' q="'" b='\' f="$BATS_TEST_TMPDIR/bad.bats" s n want=""
  s=$d$q
  { printf '%s\n' \
      "x=${s}${b}u202e$q" \
      "  x=${s}abc${b}U0001F600def$q" \
      "printf %s ${s}a$q ${s}b${b}u200b$q" \
      "for bad in ${s}${b}xe2$q ${s}${b}u2028$q ${s}z$q; do" \
      "x=${s}it${b}${q}s ${b}u00e9$q" \
      "x=${s}${b}${b}${b}u00e9$q" \
      "grep ${q}a$d$q f; y=${s}${b}u00e9$q" \
      "x=${s}a # ${b}u00e9$q" \
      "echo \"# not a comment\" ${s}${b}u00e9$q" \
      "echo ${d}{#x} $d# a#b ${s}${b}u00e9$q" \
      "x=\"$d(echo \"a # b\")\"; y=${s}${b}u00e9$q" \
      "x=${s}${b}u00e9$q # a trailing comment"
    # a string over two lines: the line named is the escape's
    printf '%s\n' "x=${s}first" "  ${b}u00e9 second$q"
  } > "$f"
  run u_escapes "$f"
  [ "$status" -eq 0 ]
  for n in 1 2 3 4 5 6 7 8 9 10 11 12 14; do want+="$f:$n"$'\n'; done
  [ "$(printf '%s\n' "$output" | cut -d: -f1,2)" = "${want%$'\n'}" ]
}

@test "the u-escape lint passes comments, a literal backslash before u, hex bytes and other quotes" {
  local d='$' q="'" b='\' f="$BATS_TEST_TMPDIR/good.bats" s
  s=$d$q
  printf '%s\n' \
    "# Bytes, not ${s}${b}uHHHH$q: that means the character only in a UTF-8 locale" \
    "  # ${s}${b}U0001F600$q" \
    "true  # never ${s}${b}u202e$q" \
    "true;# never ${s}${b}u202e$q" \
    "x=${q}a$q \"b\" ${s}c$q # never ${s}${b}u202e$q" \
    "x=${s}${b}${b}u202e$q" \
    "x=${s}${b}${b}${b}${b}U0001F600$q" \
    "x=${s}a${b}xe2${b}x80${b}xaeb$q" \
    "x=${q}${b}u202e$q y=\"${b}u202e\"" \
    "x=${s}a${b}n$q; printf %s ${q}${b}u202e$q" \
    "grep ${q}^$d$q f" > "$f"
  run u_escapes "$f"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "u_escape_files lists the bats files, the bash helpers and the tools' shell scripts, and nothing else" {
  local root="$BATS_TEST_TMPDIR/r"
  mkdir -p "$root/tests" "$root/tools" "$root/docs"
  : > "$root/tests/a.bats"; : > "$root/tests/h.bash"; : > "$root/tests/x.py"; : > "$root/tests/notes.md"
  : > "$root/tools/t.sh"; : > "$root/tools/y.py"; : > "$root/docs/z.sh"
  run u_escape_files "$root"
  [ "$status" -eq 0 ]
  [ "$output" = "$root/tests/a.bats"$'\n'"$root/tests/h.bash"$'\n'"$root/tools/t.sh" ]
}

@test "the u-escape lint catches the escape in a bash helper and a tools script" {
  local d='$' q="'" b='\' root="$BATS_TEST_TMPDIR/r2" s
  s=$d$q
  mkdir -p "$root/tests" "$root/tools"
  printf '%s\n' "x=${s}${b}u202e$q" > "$root/tests/h.bash"
  printf '%s\n' "y=${s}a${b}U0001F600$q" > "$root/tools/t.sh"
  run u_escapes $(u_escape_files "$root")
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | cut -d: -f1,2)" = "$root/tests/h.bash:1"$'\n'"$root/tools/t.sh:1" ]
}

@test "the u-escape lint reports a u or U escape in a printf format" {
  local d='$' q="'" dq='"' b='\' f="$BATS_TEST_TMPDIR/bad.sh" n want=""
  printf '%s\n' \
    "printf ${q}${b}u202e$q" \
    "printf ${dq}a${b}U0001F600b$dq" \
    "printf -v x ${q}%s${b}u00e9$q y" \
    "printf -- ${q}${b}u00e9${b}n$q" \
    "printf -v x -- ${dq}${b}u00e9$dq" \
    "out=$d(printf ${q}${b}u200b$q)" \
    "true && printf ${q}%s${b}u00e9$q a" \
    "if x; then printf ${q}${b}${b}${b}u00e9$q; fi" > "$f"
  run u_escapes "$f"
  [ "$status" -eq 0 ]
  for n in 1 2 3 4 5 6 7 8; do want+="$f:$n"$'\n'; done
  [ "$(printf '%s\n' "$output" | cut -d: -f1,2)" = "${want%$'\n'}" ]
}

@test "the u-escape lint passes jq, JSON, Python and plain single-quoted text, and printf arguments" {
  local q="'" dq='"' b='\' f="$BATS_TEST_TMPDIR/good.sh"
  printf '%s\n' \
    "jq -n ${q}${dq}${b}u00e9$dq$q" \
    "jq -c ${q}.a=${dq}x${b}u0001y$dq$q f" \
    "printf ${q}%s${b}n$q ${q}{${dq}a${dq}: ${dq}${b}u00e9$dq}$q" \
    "python3 -c ${q}print(${dq}${b}u00e9$dq)$q" \
    "x=${q}${b}u00e9$q" \
    "echo ${q}${b}u202e$q ${dq}${b}u202e$dq" \
    "printf ${q}%s$q ${q}${b}u00e9$q" \
    "printf ${q}${b}${b}u00e9$q" \
    "# printf ${q}${b}u202e$q" \
    "true # printf ${q}${b}u202e$q" > "$f"
  run u_escapes "$f"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "the u-escape lint reports a u or U escape in a printf %b argument or an echo -e argument" {
  local d='$' q="'" dq='"' b='\' f="$BATS_TEST_TMPDIR/bad.sh" n want=""
  printf '%s\n' \
    "printf ${q}%b$q ${q}${b}u00e9$q" \
    "printf ${q}%s%b${b}n$q x ${dq}${b}u00e9$dq" \
    "printf -v v ${q}%-3b$q ${q}${b}U0001F600$q" \
    "echo -e ${q}${b}u00e9$q" \
    "echo -ne ${dq}a${b}u202e$dq" \
    "echo -n -e ${q}x$q ${q}${b}u00e9$q" \
    "out=$d(echo -e ${q}${b}u200b$q)" \
    "true && echo -E -e ${q}${b}u00e9$q" \
    "printf ${q}%b${b}n$q ${b}" \
    "  ${q}${b}u00e9$q" \
    "echo -e ${b}" \
    "  ${dq}a${b}U0001F600$dq" > "$f"
  run u_escapes "$f"
  [ "$status" -eq 0 ]
  for n in 1 2 3 4 5 6 7 8 10 12; do want+="$f:$n"$'\n'; done
  [ "$(printf '%s\n' "$output" | cut -d: -f1,2)" = "${want%$'\n'}" ]
}

@test "the u-escape lint passes hex bytes in %b and echo -e, %%b, echo without -e, a later -E and a literal backslash" {
  local q="'" b='\' f="$BATS_TEST_TMPDIR/good.sh"
  printf '%s\n' \
    "printf ${q}%b$q ${q}${b}xe2${b}x80${b}xae$q" \
    "printf ${q}%s${b}n$q ${q}${b}u00e9$q" \
    "printf ${q}%%b$q ${q}${b}u00e9$q" \
    "printf ${q}%b$q ${q}${b}${b}u00e9$q" \
    "echo ${q}${b}u00e9$q" \
    "echo -n ${q}${b}u00e9$q" \
    "echo -e -E ${q}${b}u00e9$q" \
    "echo -ex ${q}${b}u00e9$q" \
    "echo -e ${q}${b}${b}u00e9$q" \
    "echo -e ${q}a$q; echo ${q}${b}u00e9$q" \
    "# echo -e ${q}${b}u00e9$q" \
    "true # printf ${q}%b$q ${q}${b}u00e9$q" > "$f"
  run u_escapes "$f"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "README: a crew is not bound to one host" {
  run grep -F -e "bound to one host" -e "A crew is bound to a host" "$REPO/README.md"
  [ "$status" -eq 1 ]
}

@test "README and banners: crewkit is not described as running on one host" {
  run grep -F "on one host" "$REPO/docs/assets/crewkit-light.svg" "$REPO/docs/assets/crewkit-dark.svg"
  [ "$status" -eq 1 ]
  run bash -c "sed -n '1,16p' \"$REPO/README.md\" | grep -F 'on one host'"
  [ "$status" -eq 1 ]
}

@test "README: today's cross-host transport is stated, and direct crew messaging is planned after v0.1.0" {
  grep -F "after v0.1.0" "$REPO/README.md" | grep -qi "bridge"
}

@test "README: the cross-host bus route for hands is marked planned" {
  grep -qF "Planned: a crew lead will reach its hands on other hosts over the bus" "$REPO/README.md"
}

@test "README: a tailnet is named as the planned cross-host transport" {
  grep -i "tailnet" "$REPO/README.md" | grep -qi "planned"
}

@test "docs: Remote Control is not named as a cross-host route" {
  run bash -c 'for f in "$1"/README.md "$1"/roles/*/kind.md "$1"/docs/*.md; do grep -F "Remote Control" "$f" | grep -F "host" && exit 1; done; exit 0' _ "$REPO"
  [ "$status" -eq 0 ]
}

@test "docs: no plugin README describes crewkit as running on one host" {
  run grep -F "on one host, with one" "$REPO"/plugins/*/README.md
  [ "$status" -eq 1 ]
}

@test "README: crew leads also work with the owner directly, besides mission control" {
  grep -i "crew leads" "$REPO/README.md" | grep -qi "owner directly"
  grep -qE '^[[:space:]]*owner[[:space:]].*-->[[:space:]]*devlead' "$REPO/README.md"
}

@test "README: the today/after-v0.1.0 transport framing appears once" {
  [ "$(grep -iF "today" "$REPO/README.md" | grep -ci "bridge")" -eq 1 ]
}

@test "docs: no shared bus is named" {
  run grep -F -i "shared bus" "$REPO/README.md" "$REPO"/docs/*.md
  [ "$status" -eq 1 ]
}

@test "README: client isolation is per host" {
  grep -qF "runs no other client's work" "$REPO/README.md"
}

@test "README: the resource pool is per host and the lead, gates and approvals are per crew" {
  grep -i "per host" "$REPO/README.md" | grep -qi "pool"
  grep -i "per crew" "$REPO/README.md" | grep -qi "gates"
}

@test "docs: no public file says hire orchestrators" {
  run git -C "$REPO" grep -i -F -e "hire orchestrators" -- . ':!docs/tdd' ':!tests'
  [ "$status" -eq 1 ]
}

@test "README: the glossary says orchestrator is the older name for the crew lead" {
  grep -F "| **Crew lead** |" "$REPO/README.md" | grep -qi "older name"
}

@test "README: mission control hires crews and a crew lead hires hands" {
  grep -i "mission control" "$REPO/README.md" | grep -qi "hires crews"
  grep -i "crew lead" "$REPO/README.md" | grep -qi "hires hands"
}

@test "roles/hub: the hub hires crew leads" {
  grep -qF "hire crew leads" "$REPO/roles/hub/kind.md"
}

@test "README: crewkit is framed as a meta harness, and the glossary defines it" {
  grep -qF "| **Meta harness** |" "$REPO/README.md"
  sed -n '1,20p' "$REPO/README.md" | grep -qi "meta harness"
}
