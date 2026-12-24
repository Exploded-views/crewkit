#!/usr/bin/env bash
# Install this clone's git pre-commit and pre-merge-commit hooks, both running tools/check-staged.sh (the
# scrub, the skills lint and markdownlint on the content being committed), for clones that don't use
# the pre-commit framework. Works from the main checkout or any linked worktree: the hooks go in
# the clone's common hooks directory, shared by all of them. It also writes a commit-msg hook that
# checks a merge's trailer when the clone asks for it (see below). With --only commit-msg it
# writes that hook alone and leaves every other hook as it is (a clone whose pre-commit hook
# comes from elsewhere, such as the pre-commit framework, keeps it). Any other argument is a
# usage error (64) that writes nothing.
set -euo pipefail
only=0
if (($# == 2)) && [[ $1 == --only && $2 == commit-msg ]]; then
  only=1
elif (($# != 0)); then
  echo "install-hooks: usage: tools/install-hooks.sh [--only commit-msg]" >&2
  exit 64
fi
root=$(git rev-parse --show-toplevel)
# With a core.hooksPath of the clone's own (husky, lefthook), git runs hooks from there, not the
# common hooks directory. That's git's own reading: local, config.worktree, include.path, or an
# includeIf in the global config. The plain global one is the push-gate dispatcher, which chains
# to the clone's own hooks.
hp=$(git config core.hooksPath || true)
if [[ -n $hp && $hp != "$(git config --global core.hooksPath || true)" ]]; then
  echo "install-hooks: core.hooksPath is set for this clone ($hp); not installing over it" >&2
  exit 1
fi
hooks="$(git rev-parse --path-format=absolute --git-common-dir)/hooks"
mkdir -p "$hooks"
for name in pre-commit pre-merge-commit; do
  if ((only)); then break; fi
  hook="$hooks/$name"
  cat > "$hook" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
exec bash "$(git rev-parse --show-toplevel)/tools/check-staged.sh"
HOOK
  chmod +x "$hook"
done
# commit-msg: when the clone sets crewkit.mergeTrailer to a trailer key (such as Co-Authored-By),
# a merge commit's closing trailer block must hold a trailer with that key, matched in any case
# as git matches trailer keys. git sets MERGE_HEAD for both a git merge and a git commit that
# finishes a conflicted one. Ordinary commits, and clones without the key, are left alone.
cat > "$hooks/commit-msg" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
key=$(git config crewkit.mergeTrailer || true)
[[ -n $key ]] || exit 0
git rev-parse -q --verify MERGE_HEAD >/dev/null || exit 0
if git interpret-trailers --parse <"$1" |
  awk -F: -v k="$key" 'tolower($1) == tolower(k) { f = 1 } END { exit !f }'; then
  exit 0
fi
echo "commit-msg: a merge's message must end with a '$key:' trailer (crewkit.mergeTrailer is set); write the message to a file and use git merge -F" >&2
exit 1
HOOK
chmod +x "$hooks/commit-msg"
if ((only)); then
  echo "installed the commit-msg hook only (a merge's trailer, when crewkit.mergeTrailer is set); every other hook left as it was"
  exit 0
fi
chmod +x "$root/tools/scrub.sh" "$root/tools/check-staged.sh"
echo "installed the pre-commit and pre-merge-commit hooks (tools/check-staged.sh: scrub + lint-skills + markdownlint on what is committed) and the commit-msg hook (a merge's trailer, when crewkit.mergeTrailer is set)"
