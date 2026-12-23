# lock.sh: one lock step that is exclusive whichever mkdir the host has. Source it.
#
# mkdir is not that step: two callers of uutils coreutils' mkdir can both succeed on the same new
# path. tools/lint-locks.py refuses a new mkdir used as a lock.

# ck_excl PATH: make PATH as an empty file. 0: this caller made it and nobody else did (noclobber
# opens with O_EXCL); 1: something is already there, or it cannot be made. Release with rm -f PATH.
# A symlink is refused first: noclobber opens one to a device or a pipe without O_EXCL, so every
# caller would win.
ck_excl() { [ ! -L "$1" ] && (set -C; : > "$1") 2>/dev/null; }
