#!/usr/bin/env bats
# tools/install-hooks.sh in a scratch repo: the hook lands where git runs it, from the main
# checkout and from a linked worktree (where .git is a file, not a directory).

setup() {
  # A private HOME: the developer's own global git config (a global core.hooksPath) stays out.
  export HOME="$BATS_TEST_TMPDIR/home" GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$HOME"
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  T="$BATS_TEST_TMPDIR/main"
  mkdir -p "$T/tools"
  cp "$REPO/tools/install-hooks.sh" "$T/tools/"
  if [[ -e $REPO/tools/lint-markdown.sh ]]; then cp "$REPO/tools/lint-markdown.sh" "$T/tools/"; fi
  if [[ -e $REPO/tools/check-staged.sh ]]; then cp "$REPO/tools/check-staged.sh" "$T/tools/"; fi
  # npx stub: records its arguments, and the content of each file it was given (a leading : marks
  # a literal path); NPX_RC sets its exit (a markdownlint finding is 1).
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho "npx $*" >> "%s/npx-calls"\nfor a; do f=${a#:}; [ -f "$f" ] && cat "$f" >> "%s/npx-linted"; done\nexit "${NPX_RC:-0}"\n' \
    "$BATS_TEST_TMPDIR" "$BATS_TEST_TMPDIR" > "$BATS_TEST_TMPDIR/bin/npx"
  chmod +x "$BATS_TEST_TMPDIR/bin/npx"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  printf '#!/bin/sh\necho scrub-ran >> "%s/ran"\n' "$BATS_TEST_TMPDIR" > "$T/tools/scrub.sh"
  printf 'open("%s/ran", "a").write("lint-ran\\n")\n' "$BATS_TEST_TMPDIR" > "$T/tools/lint-skills.py"
  printf 'open("%s/ran", "a").write("internal-ran\\n")\n' "$BATS_TEST_TMPDIR" > "$T/tools/lint-internal-text.py"
  chmod +x "$T/tools/scrub.sh"   # as in the real tree
  git -C "$T" init -q
  git -C "$T" add -A
  git -C "$T" commit -qm init
}

commit_in() { # commit_in DIR: one commit there, so git runs the pre-commit hook
  echo x >> "$1/f"
  git -C "$1" add f
  git -C "$1" commit -qm x
}

@test "from the main checkout: installed, and a commit runs the scrub and the lint" {
  cd "$T"
  run tools/install-hooks.sh
  [ "$status" -eq 0 ]
  commit_in "$T"
  grep -qx scrub-ran "$BATS_TEST_TMPDIR/ran"
  grep -qx lint-ran "$BATS_TEST_TMPDIR/ran"
  grep -qx internal-ran "$BATS_TEST_TMPDIR/ran"
}

@test "from a linked worktree: installed, and a commit there runs the scrub" {
  git -C "$T" worktree add -q -b wt "$BATS_TEST_TMPDIR/wt"
  cd "$BATS_TEST_TMPDIR/wt"
  run tools/install-hooks.sh
  [ "$status" -eq 0 ]
  commit_in "$BATS_TEST_TMPDIR/wt"
  grep -qx scrub-ran "$BATS_TEST_TMPDIR/ran"
}

@test "installed from a worktree, the hook also runs in the main checkout" {
  git -C "$T" worktree add -q -b wt "$BATS_TEST_TMPDIR/wt"
  cd "$BATS_TEST_TMPDIR/wt"
  run tools/install-hooks.sh
  [ "$status" -eq 0 ]
  commit_in "$T"
  grep -qx scrub-ran "$BATS_TEST_TMPDIR/ran"
}

@test "a local core.hooksPath: refuses, rather than writing a hook git won't run" {
  git -C "$T" config core.hooksPath .githooks
  cd "$T"
  run tools/install-hooks.sh
  [ "$status" -ne 0 ]
  [[ $output == *core.hooksPath* ]]
}

@test "a core.hooksPath from an included file or config.worktree: refuses too" {
  printf '[core]\n\thooksPath = .githooks\n' > "$BATS_TEST_TMPDIR/hp.inc"
  git -C "$T" config include.path "$BATS_TEST_TMPDIR/hp.inc"
  cd "$T"
  run tools/install-hooks.sh
  [ "$status" -ne 0 ]
  [[ $output == *core.hooksPath* ]]
  git -C "$T" config --unset include.path
  git -C "$T" config extensions.worktreeConfig true
  git -C "$T" config --worktree core.hooksPath .githooks
  run tools/install-hooks.sh
  [ "$status" -ne 0 ]
  [[ $output == *core.hooksPath* ]]
}

@test "a core.hooksPath from an includeIf in the global config: refuses" {
  printf '[core]\n\thooksPath = %s\n' "$BATS_TEST_TMPDIR/client-hooks" > "$BATS_TEST_TMPDIR/hp.inc"
  git config --global "includeIf.gitdir:$T/.path" "$BATS_TEST_TMPDIR/hp.inc"
  cd "$T"
  run tools/install-hooks.sh
  [ "$status" -ne 0 ]
  [[ $output == *core.hooksPath* ]]
}

@test "a global core.hooksPath (the push-gate dispatcher) doesn't stop it: the dispatcher chains to the hook" {
  mkdir -p "$BATS_TEST_TMPDIR/global-hooks"
  printf '#!/bin/sh\nown="$(git rev-parse --git-common-dir)/hooks/pre-commit"\n[ -x "$own" ] && exec "$own" "$@"\nexit 0\n' \
    > "$BATS_TEST_TMPDIR/global-hooks/pre-commit"
  chmod +x "$BATS_TEST_TMPDIR/global-hooks/pre-commit"
  git config --global core.hooksPath "$BATS_TEST_TMPDIR/global-hooks"
  cd "$T"
  run tools/install-hooks.sh
  [ "$status" -eq 0 ]
  commit_in "$T"
  grep -qx scrub-ran "$BATS_TEST_TMPDIR/ran"
}

# --- markdownlint on staged Markdown (tools/lint-markdown.sh) ---------------------------------

md_commit() { # md_commit FILE...: stage the files (Markdown or not) and commit in $T
  local f
  for f; do echo "# x" > "$T/$f"; git -C "$T" add "$f"; done
  git -C "$T" commit -qm md
}

@test "a staged Markdown file runs the pinned markdownlint-cli2 on it" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  md_commit "a doc.md" b.txt
  grep -qx 'npx -y markdownlint-cli2@0.18.1 :a doc.md' "$BATS_TEST_TMPDIR/npx-calls"
}

@test "the staged copy is linted, not the working tree" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  echo "# staged" > "$T/a.md"; git -C "$T" add a.md
  echo "# working tree" > "$T/a.md"
  git -C "$T" commit -qm md
  grep -qx '# staged' "$BATS_TEST_TMPDIR/npx-linted"
  ! grep -q 'working tree' "$BATS_TEST_TMPDIR/npx-linted" || false
}

@test "a staged path that looks like a glob or a negation is passed literally" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  md_commit '!x.md' '[a].md'
  grep -qx 'npx -y markdownlint-cli2@0.18.1 :!x.md :\[a\].md' "$BATS_TEST_TMPDIR/npx-calls"
  [ "$(grep -c '^# x$' "$BATS_TEST_TMPDIR/npx-linted")" -eq 2 ]
}

@test "a markdownlint finding refuses the commit" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  head=$(git -C "$T" rev-parse HEAD)
  NPX_RC=1 run md_commit a.md
  [ "$status" -ne 0 ]
  [ "$(git -C "$T" rev-parse HEAD)" = "$head" ]
}

@test "staged Markdown and no npx: the commit is refused, saying what to install" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  rm "$BATS_TEST_TMPDIR/bin/npx"
  # For every PATH directory that has an npx, use one with links to all the rest of it: git and sh may lie beside npx.
  local d n=0 keep=()
  IFS=: read -ra dirs <<<"$PATH"
  for d in "${dirs[@]}"; do
    if [[ -x $d/npx ]]; then
      [[ -r $d ]] || continue   # can't be listed, so not linked: left out
      n=$((n + 1))
      mkdir "$BATS_TEST_TMPDIR/no-npx-$n"
      ln -s "$d"/* "$BATS_TEST_TMPDIR/no-npx-$n/"
      d="$BATS_TEST_TMPDIR/no-npx-$n"
      rm "$d/npx"
    fi
    keep+=("$d")
  done
  PATH=$(IFS=:; echo "${keep[*]}")
  [ -z "$(command -v npx)" ]
  head=$(git -C "$T" rev-parse HEAD)
  run md_commit a.md
  [ "$status" -ne 0 ]
  [[ $output == *npx*Node.js* ]]
  [ "$(git -C "$T" rev-parse HEAD)" = "$head" ]
}

@test "no staged Markdown: markdownlint doesn't run, and npx isn't needed" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  rm "$BATS_TEST_TMPDIR/bin/npx"
  md_commit b.txt
  [ ! -e "$BATS_TEST_TMPDIR/npx-calls" ]
}

# --- the hook checks the index, not the working tree -------------------------------------
# The real scrub, the real skills lint and the markdownlint wrapper run in a scratch repo. The
# scrub's denylist is a synthetic one outside the repo; the markdownlint npx is a stub that fails
# on a file holding the word BAD. A commit is judged on what is staged, so an unstaged edit can
# neither refuse a clean commit nor rescue a dirty one.

DENY_TERM="quux""plorf"   # in none of the files real_tree copies

skill_md() { # skill_md NAME ok|bad [LINE]: a skill; "bad" has no description (a lint error)
  local f="$T/plugins/p/skills/$1/SKILL.md"
  mkdir -p "${f%/*}"
  {
    echo ---
    echo "name: $1"
    if [[ $2 == ok ]]; then echo "description: Use this when testing the hook."; fi
    echo ---
    echo "# $1"
    if [[ -n ${3:-} ]]; then echo "$3"; fi
  } > "$f"
}

real_tree() { # the real checks over a minimal clean tree, committed, with the hook installed
  # the scrub checks the export's views too, so export.py goes beside it (the scrub refuses without it)
  cp "$REPO/tools/scrub.sh" "$REPO/tools/lint-skills.py" "$REPO/tools/export.py" "$REPO/tools/lint-internal-text.py" "$T/tools/"
  chmod +x "$T/tools/scrub.sh"
  printf '%s\n' "$DENY_TERM" > "$BATS_TEST_TMPDIR/deny.txt"
  export SCRUB_DENYLIST="$BATS_TEST_TMPDIR/deny.txt"
  mkdir -p "$T/.claude-plugin" "$T/evals" "$T/plugins/p/.claude-plugin"
  printf '{"name":"p"}\n' > "$T/plugins/p/.claude-plugin/plugin.json"
  printf '{"name":"mk","owner":{"name":"o"},"plugins":[{"name":"p","source":"./plugins/p"}]}\n' > "$T/.claude-plugin/marketplace.json"
  printf '{"cases":[]}\n' > "$T/evals/cases.json"
  skill_md s ok
  skill_md s2 ok
  printf 'fine\n' > "$T/notes.txt"
  printf 'fine\n' > "$T/keep.txt"
  printf 'fine\n' > "$T/gone.txt"
  printf '# ok\n' > "$T/a.md"
  printf '# ok\n' > "$T/b.md"
  # the skills lint wants the quickstart's two lines, the same in both files
  mkdir -p "$T/docs"
  printf 'crewkit_install() { :; }\nBOOTSTRAP_FLAGS=()\n' | tee "$T/README.md" > "$T/docs/install.md"
  # the skills lint wants the scrub's blob listed as a reviewed version
  git -C "$T" hash-object tools/scrub.sh > "$T/tools/scrub-known-versions.txt"
  printf '#!/bin/sh\nfor a; do f=${a#:}; if [ -f "$f" ] && grep -q BAD "$f"; then echo "md-finding: $f"; exit 1; fi; done\nexit 0\n' \
    > "$BATS_TEST_TMPDIR/bin/npx"
  git -C "$T" add -A
  git -C "$T" commit -qm base   # before the hook is installed
  cd "$T"
  run tools/install-hooks.sh
  [ "$status" -eq 0 ]
}

try_commit() { run git -C "$T" commit -qm t; }

# scrub

@test "scrub: staged clean, working copy dirty: the commit goes through" {
  real_tree
  echo "fine 2" > "$T/notes.txt"; git -C "$T" add notes.txt
  echo "$DENY_TERM" > "$T/notes.txt"
  try_commit
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "scrub: staged dirty, working copy fixed but unstaged: the commit is refused, with the scrub's finding" {
  real_tree
  head=$(git -C "$T" rev-parse HEAD)
  echo "$DENY_TERM" > "$T/notes.txt"; git -C "$T" add notes.txt
  echo "fine" > "$T/notes.txt"
  try_commit
  [ "$status" -ne 0 ]
  [[ $output == *"finding(s)"* ]] || { echo "$output"; false; }
  [[ $output == *notes.txt* ]] || { echo "$output"; false; }
  [ "$(git -C "$T" rev-parse HEAD)" = "$head" ]
}

# internal text

@test "internal text: staged dirty is refused; staged clean with a dirty working copy goes through" {
  real_tree
  hit="qz""-417"   # a kind the scrub passes; in parts, so this file passes the check
  echo "fine 2" > "$T/notes.txt"; git -C "$T" add notes.txt
  echo "$hit" > "$T/notes.txt"
  try_commit
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  head=$(git -C "$T" rev-parse HEAD)
  git -C "$T" add notes.txt
  echo "fine" > "$T/notes.txt"
  try_commit
  [ "$status" -ne 0 ]
  [[ $output == *"notes.txt: message-id: 1 hits"* ]] || { echo "$output"; false; }
  [ "$(git -C "$T" rev-parse HEAD)" = "$head" ]
}

# skills lint

@test "lint-skills: staged clean, working copy dirty: the commit goes through" {
  real_tree
  skill_md s ok "more text"; git -C "$T" add plugins/p/skills/s/SKILL.md
  skill_md s bad
  try_commit
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "lint-skills: staged dirty, working copy fixed but unstaged: the commit is refused, with the lint's error" {
  real_tree
  head=$(git -C "$T" rev-parse HEAD)
  skill_md s bad; git -C "$T" add plugins/p/skills/s/SKILL.md
  skill_md s ok
  try_commit
  [ "$status" -ne 0 ]
  [[ $output == *"missing description"* ]] || { echo "$output"; false; }
  [ "$(git -C "$T" rev-parse HEAD)" = "$head" ]
}

# markdownlint (lint-markdown.sh already reads the staged copies; these hold that in place)

@test "markdownlint: staged clean, working copy dirty: the commit goes through" {
  real_tree
  echo "# ok 2" > "$T/a.md"; git -C "$T" add a.md
  echo "# BAD" > "$T/a.md"
  try_commit
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "markdownlint: staged dirty, working copy fixed but unstaged: the commit is refused, with the finding" {
  real_tree
  head=$(git -C "$T" rev-parse HEAD)
  echo "# BAD" > "$T/a.md"; git -C "$T" add a.md
  echo "# ok" > "$T/a.md"
  try_commit
  [ "$status" -ne 0 ]
  [[ $output == *md-finding* ]] || { echo "$output"; false; }
  [ "$(git -C "$T" rev-parse HEAD)" = "$head" ]
}

# paths that are not in the commit

@test "scrub: a file staged as deleted but still on disk, and a never-staged new file, are not checked" {
  real_tree
  git -C "$T" rm --cached -q gone.txt
  echo "$DENY_TERM" > "$T/gone.txt"
  echo "$DENY_TERM" > "$T/new.txt"
  echo "fine 2" >> "$T/keep.txt"; git -C "$T" add keep.txt
  try_commit
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "lint-skills: a skill staged as deleted but still on disk, and a never-staged new skill, are not checked" {
  real_tree
  git -C "$T" rm --cached -q plugins/p/skills/s/SKILL.md
  skill_md s bad
  skill_md s3 bad
  skill_md s2 ok "more text"; git -C "$T" add plugins/p/skills/s2/SKILL.md
  try_commit
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "markdownlint: a doc staged as deleted but still on disk, and a never-staged new doc, are not checked" {
  real_tree
  git -C "$T" rm --cached -q b.md
  echo "# BAD" > "$T/b.md"
  echo "# BAD" > "$T/c.md"
  echo "# ok 2" > "$T/a.md"; git -C "$T" add a.md
  try_commit
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

# the hook leaves nothing behind

snapshot() { # everything the hook could change: files, index entries, refs, stashes, status, temp dir
  (
    cd "$T"
    git status --porcelain=v1 -uall
    git ls-files -s
    git for-each-ref
    git stash list
    find . -path ./.git -prune -o -type f -exec cksum {} + | sort
    find .git -type f ! -name index ! -name index.lock | sort
    echo "tmp:"; ls -A "$TMPDIR"
  )
}

mixed_state() { # a staged change, an unstaged edit and an untracked file, each on its own path
  echo "fine 2" > "$T/keep.txt"; git -C "$T" add keep.txt
  echo "# ok 2" > "$T/a.md"; git -C "$T" add a.md
  echo "fine 3" >> "$T/keep.txt"
  echo "unstaged" > "$T/notes.txt"
  echo "untracked" > "$T/new.txt"
}

@test "the hook leaves nothing behind when it passes: no new files, status and index unchanged" {
  real_tree
  export TMPDIR="$BATS_TEST_TMPDIR/hook-tmp"; mkdir -p "$TMPDIR"
  mixed_state
  before=$(snapshot)
  run "$T/.git/hooks/pre-commit"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  after=$(snapshot)
  [ "$before" = "$after" ] || { diff <(echo "$before") <(echo "$after"); false; }
}

@test "the hook leaves nothing behind when it refuses: no new files, status and index unchanged" {
  real_tree
  export TMPDIR="$BATS_TEST_TMPDIR/hook-tmp"; mkdir -p "$TMPDIR"
  mixed_state
  echo "$DENY_TERM" > "$T/notes.txt"; git -C "$T" add notes.txt
  echo "fine" > "$T/notes.txt"
  before=$(snapshot)
  run "$T/.git/hooks/pre-commit"
  [ "$status" -ne 0 ]
  after=$(snapshot)
  [ "$before" = "$after" ] || { diff <(echo "$before") <(echo "$after"); false; }
}

# commit -a and a partial commit: git hands the hook a temporary index

commit_args() { run git -C "$T" commit -q "$@"; } # commit_args ARG...: git commit with the given arguments

@test "commit -a: a tracked file made dirty in the working copy (not staged) is checked, and refused" {
  real_tree
  head=$(git -C "$T" rev-parse HEAD)
  echo "$DENY_TERM" > "$T/notes.txt"
  commit_args -a -m x
  [ "$status" -ne 0 ]
  [[ $output == *"finding(s)"* ]] || { echo "$output"; false; }
  [[ $output == *notes.txt* ]] || { echo "$output"; false; }
  [ "$(git -C "$T" rev-parse HEAD)" = "$head" ]
}

@test "partial commit of a path: the working copy of that path is what is checked (staged dirty, working clean: goes through)" {
  real_tree
  echo "$DENY_TERM" > "$T/notes.txt"; git -C "$T" add notes.txt
  echo "fine 2" > "$T/notes.txt"
  commit_args -m x -- notes.txt
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

# --- follow-ups: partial commits, symlinks, the scrub's mode, merges, the framework, signals ---

teardown() { # kill any background job a test left behind
  local p
  for p in $(jobs -p); do kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done
}

@test "partial commit of a path: its working copy is what is checked (staged clean, working dirty: refused)" {
  real_tree
  echo "fine 2" > "$T/notes.txt"; git -C "$T" add notes.txt
  echo "$DENY_TERM" > "$T/notes.txt"
  head=$(git -C "$T" rev-parse HEAD)
  commit_args -m x -- notes.txt
  [ "$status" -ne 0 ]
  [[ $output == *"finding(s)"* ]] || { echo "$output"; false; }
  [ "$(git -C "$T" rev-parse HEAD)" = "$head" ]
}

@test "partial commit of another path: a dirty file staged but not named is not checked" {
  real_tree
  echo "$DENY_TERM" > "$T/notes.txt"; git -C "$T" add notes.txt
  echo "fine 2" >> "$T/keep.txt"
  commit_args -m x -- keep.txt
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "a staged symlink is checked by its link text, not its target" {
  real_tree
  ln -s "$DENY_TERM/x" "$T/leak"
  git -C "$T" add leak
  head=$(git -C "$T" rev-parse HEAD)
  try_commit
  [ "$status" -ne 0 ]
  [[ $output == *"finding(s)"* ]] || { echo "$output"; false; }
  [[ $output == *leak* ]] || { echo "$output"; false; }
  [ "$(git -C "$T" rev-parse HEAD)" = "$head" ]
}

@test "the scrub staged without its exec bit: a clean commit still goes through" {
  real_tree
  git -C "$T" update-index --chmod=-x tools/scrub.sh
  echo "fine 2" > "$T/keep.txt"; git -C "$T" add keep.txt
  try_commit
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "a clean git merge that brings in a denied term is refused" {
  real_tree
  cd "$T"
  base=$(git rev-parse HEAD)
  blob=$(printf '%s\n' "$DENY_TERM" | git hash-object -w --stdin)
  tree=$( { git ls-tree "$base"; printf '100644 blob %s\tside.txt\n' "$blob"; } | git mktree )
  side=$(git commit-tree "$tree" -p "$base" -m side)
  git update-ref refs/heads/side "$side"
  echo "fine 2" > keep.txt; git add keep.txt
  run git commit -qm main-side
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  head=$(git rev-parse HEAD)
  run git merge --no-ff --no-edit side
  [ "$status" -ne 0 ]
  [[ $output == *"finding(s)"* ]] || { echo "$output"; false; }
  [ "$(git rev-parse HEAD)" = "$head" ]
  [ -x "$T/.git/hooks/pre-merge-commit" ]
}

@test "the pre-commit framework: a never-staged broken skill does not refuse a clean commit" {
  command -v pre-commit >/dev/null || skip "pre-commit (the framework) is not installed"
  cp "$REPO/.pre-commit-config.yaml" "$T/"
  real_tree
  export PRE_COMMIT_HOME="$BATS_TEST_TMPDIR/pre-commit-home"
  (cd "$T" && pre-commit install --overwrite)
  skill_md new bad
  echo "fine 2" > "$T/keep.txt"; git -C "$T" add keep.txt
  try_commit
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "the pre-commit framework: a staged denied term is refused" {
  command -v pre-commit >/dev/null || skip "pre-commit (the framework) is not installed"
  cp "$REPO/.pre-commit-config.yaml" "$T/"
  real_tree
  export PRE_COMMIT_HOME="$BATS_TEST_TMPDIR/pre-commit-home"
  (cd "$T" && pre-commit install --overwrite)
  echo "$DENY_TERM" > "$T/notes.txt"; git -C "$T" add notes.txt
  head=$(git -C "$T" rev-parse HEAD)
  try_commit
  [ "$status" -ne 0 ]
  [ "$(git -C "$T" rev-parse HEAD)" = "$head" ]
}

@test "the hook removes its temp dir when it is sent TERM mid-check" {
  printf '#!/bin/sh\necho started > "%s/started"\nsleep 3\n' "$BATS_TEST_TMPDIR" > "$T/tools/scrub.sh"
  chmod +x "$T/tools/scrub.sh"
  git -C "$T" add tools/scrub.sh
  git -C "$T" commit -qm slow
  cd "$T"
  run tools/install-hooks.sh
  [ "$status" -eq 0 ]
  export TMPDIR="$BATS_TEST_TMPDIR/hook-tmp"; mkdir -p "$TMPDIR"
  "$T/.git/hooks/pre-commit" &
  pid=$!
  local i
  for i in $(seq 50); do
    [ -e "$BATS_TEST_TMPDIR/started" ] && break
    sleep 0.1
  done
  [ -e "$BATS_TEST_TMPDIR/started" ] || { echo "the check never started"; false; }
  kill -TERM "$pid"
  wait "$pid" || true
  [ -z "$(ls -A "$TMPDIR")" ] || { ls -la "$TMPDIR"; false; }
}

# The merge-trailer check: with crewkit.mergeTrailer set, the commit-msg hook refuses a merge
# commit whose message has no trailer of that name. Ordinary commits, and clones without the key,
# are left alone.

merge_side() { # merge_side: a branch "side" one commit ahead, and HEAD back on the first branch
  git -C "$T" config crewkit.testBase "$(git -C "$T" symbolic-ref --short HEAD)"
  git -C "$T" checkout -q -b side
  echo s > "$T/s"; git -C "$T" add s; git -C "$T" commit -qm side
  git -C "$T" checkout -q "$(git -C "$T" config crewkit.testBase)"
  echo m > "$T/m"; git -C "$T" add m; git -C "$T" commit -qm main-side
}

msgfile() { # msgfile NAME TEXT: a message file under the test's temp dir; prints its path
  printf '%s\n' "$2" > "$BATS_TEST_TMPDIR/$1"
  printf '%s' "$BATS_TEST_TMPDIR/$1"
}

@test "merge trailer: a merge without the trailer is refused, naming it, and HEAD doesn't move" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  git -C "$T" config crewkit.mergeTrailer Co-Authored-By
  merge_side
  head=$(git -C "$T" rev-parse HEAD)
  run git -C "$T" merge --no-ff -F "$(msgfile m1 "Merge side")" side
  [ "$status" -ne 0 ]
  [[ $output == *Co-Authored-By* ]]
  [ "$(git -C "$T" rev-parse HEAD)" = "$head" ]
}

@test "merge trailer: a merge with git's default message is refused" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  git -C "$T" config crewkit.mergeTrailer Co-Authored-By
  merge_side
  head=$(git -C "$T" rev-parse HEAD)
  GIT_MERGE_AUTOEDIT=no run git -C "$T" merge --no-ff --no-edit side
  [ "$status" -ne 0 ]
  [ "$(git -C "$T" rev-parse HEAD)" = "$head" ]
}

@test "merge trailer: a merge whose message ends with the trailer goes through" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  git -C "$T" config crewkit.mergeTrailer Co-Authored-By
  merge_side
  run git -C "$T" merge --no-ff -F "$(msgfile m2 "Merge side

Co-Authored-By: A Writer <a@example.com>")" side
  [ "$status" -eq 0 ]
  [ "$(git -C "$T" rev-list --parents -n1 HEAD | wc -w)" -eq 3 ]
}

@test "merge trailer: the key matches in any case, as git's trailers do" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  git -C "$T" config crewkit.mergeTrailer Co-Authored-By
  merge_side
  run git -C "$T" merge --no-ff -F "$(msgfile m3 "Merge side

co-authored-by: A Writer <a@example.com>")" side
  [ "$status" -eq 0 ]
}

@test "merge trailer: the text in the body, not in the closing trailer block, is refused" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  git -C "$T" config crewkit.mergeTrailer Co-Authored-By
  merge_side
  head=$(git -C "$T" rev-parse HEAD)
  run git -C "$T" merge --no-ff -F "$(msgfile m4 "Merge side

Co-Authored-By: A Writer <a@example.com>

A closing paragraph that is not a trailer block.")" side
  [ "$status" -ne 0 ]
  [ "$(git -C "$T" rev-parse HEAD)" = "$head" ]
}

@test "merge trailer: another trailer key doesn't count" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  git -C "$T" config crewkit.mergeTrailer Co-Authored-By
  merge_side
  run git -C "$T" merge --no-ff -F "$(msgfile m5 "Merge side

Signed-off-by: A Writer <a@example.com>")" side
  [ "$status" -ne 0 ]
}

@test "merge trailer: a conflicted merge, finished with git commit, is checked too" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  git -C "$T" config crewkit.mergeTrailer Co-Authored-By
  base=$(git -C "$T" symbolic-ref --short HEAD)
  git -C "$T" checkout -q -b side
  echo side > "$T/c"; git -C "$T" add c; git -C "$T" commit -qm side
  git -C "$T" checkout -q "$base"
  echo main > "$T/c"; git -C "$T" add c; git -C "$T" commit -qm main
  run git -C "$T" merge --no-ff -F "$(msgfile m6 "Merge side

Co-Authored-By: A Writer <a@example.com>")" side
  [ "$status" -ne 0 ]   # the conflict
  echo both > "$T/c"; git -C "$T" add c
  head=$(git -C "$T" rev-parse HEAD)
  run git -C "$T" commit -q -F "$(msgfile m7 "Merge side, resolved")"
  [ "$status" -ne 0 ]
  [ "$(git -C "$T" rev-parse HEAD)" = "$head" ]
  run git -C "$T" commit -q -F "$(msgfile m8 "Merge side, resolved

Co-Authored-By: A Writer <a@example.com>")"
  [ "$status" -eq 0 ]
  [ "$(git -C "$T" rev-list --parents -n1 HEAD | wc -w)" -eq 3 ]
}

@test "merge trailer: an ordinary commit without the trailer goes through" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  git -C "$T" config crewkit.mergeTrailer Co-Authored-By
  commit_in "$T"
  [ "$(git -C "$T" log -1 --format=%s)" = x ]
}

@test "merge trailer: with crewkit.mergeTrailer unset, a merge without a trailer goes through" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  merge_side
  run git -C "$T" merge --no-ff -F "$(msgfile m9 "Merge side")" side
  [ "$status" -eq 0 ]
  [ "$(git -C "$T" rev-list --parents -n1 HEAD | wc -w)" -eq 3 ]
}

@test "merge trailer: installed from a linked worktree, it checks merges in the main checkout" {
  git -C "$T" worktree add -q -b wt "$BATS_TEST_TMPDIR/wt"
  cd "$BATS_TEST_TMPDIR/wt"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  git -C "$T" config crewkit.mergeTrailer Co-Authored-By
  merge_side
  run git -C "$T" merge --no-ff -F "$(msgfile m10 "Merge side")" side
  [ "$status" -ne 0 ]
}

# --only commit-msg: writes the commit-msg hook and nothing else, so a clone whose pre-commit hook
# comes from elsewhere (the pre-commit framework) keeps it, and merges run no new checks.

hook_sums() { # hook_sums: each file in the common hooks dir with its sha256, sorted ("none" if empty)
  local d
  d="$(git -C "$T" rev-parse --path-format=absolute --git-common-dir)/hooks"
  (cd "$d" && for f in *; do [[ -f $f && $f != *.sample ]] && printf '%s %s\n' "$f" "$(cksum < "$f")"; done) | sort
}

@test "--only commit-msg: writes the commit-msg hook only; an existing pre-commit hook is left byte for byte" {
  hooks="$(git -C "$T" rev-parse --path-format=absolute --git-common-dir)/hooks"
  mkdir -p "$hooks"
  printf '#!/bin/sh\n# from elsewhere\nexit 0\n' > "$hooks/pre-commit"; chmod +x "$hooks/pre-commit"
  before=$(cksum < "$hooks/pre-commit")
  cd "$T"; run tools/install-hooks.sh --only commit-msg
  [ "$status" -eq 0 ]
  [ -x "$hooks/commit-msg" ]
  [ "$(cksum < "$hooks/pre-commit")" = "$before" ]
  [ ! -e "$hooks/pre-merge-commit" ]
  [[ $output == *commit-msg* ]]
  [[ $output != *pre-commit* ]]
}

@test "--only commit-msg: its hook checks merges, and a merge runs none of check-staged's checks" {
  cd "$T"; run tools/install-hooks.sh --only commit-msg; [ "$status" -eq 0 ]
  git -C "$T" config crewkit.mergeTrailer Co-Authored-By
  merge_side
  rm -f "$BATS_TEST_TMPDIR/ran"
  run git -C "$T" merge --no-ff -F "$(msgfile o1 "Merge side")" side
  [ "$status" -ne 0 ]
  [[ $output == *Co-Authored-By* ]]
  git -C "$T" merge --abort   # a refused merge is left in progress
  run git -C "$T" merge --no-ff -F "$(msgfile o2 "$(printf 'Merge side\n\nCo-Authored-By: t <t@example.com>')")" side
  [ "$status" -eq 0 ]
  [ "$(git -C "$T" rev-list --parents -n1 HEAD | wc -w)" -eq 3 ]
  [ ! -e "$BATS_TEST_TMPDIR/ran" ]
}

@test "--only commit-msg from a linked worktree: the hook lands in the common hooks dir" {
  git -C "$T" worktree add -q -b wt2 "$BATS_TEST_TMPDIR/wt2"
  cd "$BATS_TEST_TMPDIR/wt2"; run tools/install-hooks.sh --only commit-msg; [ "$status" -eq 0 ]
  [ -x "$T/.git/hooks/commit-msg" ]
  [ ! -e "$T/.git/hooks/pre-commit" ]
}

@test "--only commit-msg: a clone's own core.hooksPath still refuses, and nothing is written" {
  git -C "$T" config core.hooksPath .husky
  before=$(hook_sums)
  cd "$T"; run tools/install-hooks.sh --only commit-msg
  [ "$status" -eq 1 ]
  [ "$(hook_sums)" = "$before" ]
}

@test "a bad argument is a usage error (64) that writes no hook" {
  local a
  before=$(hook_sums)
  for a in "--only" "--only pre-commit" "--only commit-msg extra" "--bogus" "commit-msg"; do
    cd "$T"
    # shellcheck disable=SC2086 # each case is split into its words on purpose
    run tools/install-hooks.sh $a
    [ "$status" -eq 64 ]
    [[ $output == *usage* ]]
    [ "$(hook_sums)" = "$before" ]
  done
}

@test "no argument: all three hooks, as before" {
  cd "$T"; run tools/install-hooks.sh; [ "$status" -eq 0 ]
  for h in pre-commit pre-merge-commit commit-msg; do [ -x "$T/.git/hooks/$h" ]; done
}
