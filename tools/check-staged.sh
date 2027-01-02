#!/usr/bin/env bash
# Run the scrub, the skills lint, the internal-text check and markdownlint on the content being
# committed, not the working tree.
# Called by the pre-commit and pre-merge-commit hooks that tools/install-hooks.sh writes, and by
# .pre-commit-config.yaml.
#
# The staged copies of the scrub, the lint and the check are what run, so an unstaged edit to them changes
# nothing. The scrub runs through bash, so its staged file mode does not matter.
# Every run copies the whole index into the temp dir, so its cost grows with the tree.
set -euo pipefail
if [[ -n ${GIT_INDEX_FILE:-} && $GIT_INDEX_FILE != /* ]]; then export GIT_INDEX_FILE="$PWD/$GIT_INDEX_FILE"; fi
root=$(git rev-parse --show-toplevel)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/crewkit-hook.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
# bash runs this EXIT trap on HUP, INT and TERM too (bash 3.2 and 5.x), so a killed hook leaves no temp dir.
# core.symlinks=false writes each symlink as a plain file holding its link text, which is what the
# commit stores, so the scrub reads that, not the link's target.
git -c core.symlinks=false checkout-index -a --prefix="$tmp/"
gd=$(git rev-parse --absolute-git-dir)
(cd "$tmp" && GIT_DIR="$gd" GIT_WORK_TREE="$tmp" bash "$tmp/tools/scrub.sh")
(cd "$tmp" && GIT_DIR="$gd" GIT_WORK_TREE="$tmp" python3 "$tmp/tools/lint-skills.py")
(cd "$tmp" && GIT_DIR="$gd" GIT_WORK_TREE="$tmp" python3 -I "$tmp/tools/lint-internal-text.py")
# markdownlint runs from the working tree: lint-markdown.sh reads the index itself
# (git diff --cached, cat-file :path).
"$root/tools/lint-markdown.sh"
