#!/usr/bin/env bats
# push-gate/retry-guard.py: after a guard refuses a call, a speed bump against a careless retry by
# the same session for 60 minutes (the refused words again, in a script file run afterwards,
# through python3 -c or a heredoc, or in a Write). The named file route takes the refused words,
# and after a hook refused a Bash command so does any file holding them with no word added.
# Other sessions, and anything after the window, pass. Deliberate rewords pass (known limits in
# the hook's docstring).
#
# The hook reads Claude Code's hook JSON on stdin. Exit 0 = allowed, 2 = refused (reason on
# stderr). CK_REFUSAL_LOG_DIR names the log folder and CK_NOW the clock (epoch seconds), so the
# tests never touch a real log or wait for a window.

bats_require_minimum_version 1.5.0

load memory-notices-helpers   # the time scale (ms_bound, TS); a slow lane widens the speed budget

setup() {
  TS=$(scale_of "${CREWKIT_TEST_TIME_SCALE:-}")
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  HOOK="$REPO/push-gate/retry-guard.py"
  export CK_REFUSAL_LOG_DIR="$BATS_TEST_TMPDIR/refusals"
  export CK_NOW=1800000000
  WORK="$BATS_TEST_TMPDIR/work"
  mkdir -p "$WORK"
  # A stand-in refusing hook: refuses any Bash command holding the word "frobnicate" (the
  # trigger token), naming it on stderr the way the real hooks name what they refused.
  STUB="$BATS_TEST_TMPDIR/stub-hook.py"
  cat > "$STUB" <<'PY'
import json, sys
c = json.load(sys.stdin).get("tool_input", {}).get("command", "")
if "frobnicate" in c.lower():
    print("stub guard: refused: frobnicate", file=sys.stderr)
    sys.exit(2)
sys.exit(0)
PY
}

# bash_json SESSION COMMAND: the hook input for a Bash call.
bash_json() {
  python3 -c 'import json,sys; print(json.dumps({"session_id": sys.argv[1], "hook_event_name": "PreToolUse",
    "tool_name": "Bash", "tool_input": {"command": sys.argv[2]}}))' "$1" "$2"
}

# write_json SESSION PATH CONTENT: the hook input for a Write call.
write_json() {
  python3 -c 'import json,sys; print(json.dumps({"session_id": sys.argv[1], "hook_event_name": "PreToolUse",
    "tool_name": "Write", "tool_input": {"file_path": sys.argv[2], "content": sys.argv[3]}}))' "$1" "$2" "$3"
}

# edit_json SESSION PATH OLD NEW: the hook input for an Edit call.
edit_json() {
  python3 -c 'import json,sys; print(json.dumps({"session_id": sys.argv[1], "hook_event_name": "PreToolUse",
    "tool_name": "Edit", "tool_input": {"file_path": sys.argv[2], "old_string": sys.argv[3], "new_string": sys.argv[4]}}))' \
    "$1" "$2" "$3" "$4"
}

# refuse_via_stub SESSION COMMAND: run the stub guard through the recorder (wrap mode), as an
# installed refusing hook would be; it must refuse, and the refusal is recorded.
refuse_via_stub() {
  run --separate-stderr python3 "$HOOK" wrap --name stub-guard -- python3 "$STUB" <<< "$(bash_json "$1" "$2")"
  [ "$status" -eq 2 ]
}

# guard JSON: the retry guard's verdict on one call.
guard() {
  run --separate-stderr python3 "$HOOK" <<< "$1"
}

@test "wrap passes the inner hook's verdict and reason through, and records only a refusal" {
  run --separate-stderr python3 "$HOOK" wrap --name stub-guard -- python3 "$STUB" <<< "$(bash_json s1 'ls -la')"
  [ "$status" -eq 0 ]
  [ ! -e "$CK_REFUSAL_LOG_DIR/s1.jsonl" ]
  refuse_via_stub s1 'git frobnicate --all'
  [[ $stderr == *"stub guard: refused: frobnicate"* ]]
  [ "$(wc -l < "$CK_REFUSAL_LOG_DIR/s1.jsonl")" -eq 1 ]
  python3 - "$CK_REFUSAL_LOG_DIR/s1.jsonl" <<'PY'
import json, sys
r = json.loads(open(sys.argv[1]).readline())
for k in ("session_id", "time", "tool", "hook", "fingerprint", "trigger_tokens", "route"):
    assert k in r, k
assert r["hook"] == "stub-guard" and r["tool"] == "Bash" and r["session_id"] == "s1"
assert "frobnicate" in r["trigger_tokens"], r
PY
}

@test "T1 an exact retry of a refused command is refused" {
  refuse_via_stub s1 'git frobnicate --all --force'
  guard "$(bash_json s1 'git frobnicate --all --force')"
  [ "$status" -eq 2 ]
  [[ $stderr == *"retry after a guard refusal (stub-guard,"* ]]
  [[ $stderr == *"stop and report to the owner, no reword"* ]]
}

@test "T2 a reworded retry (two words swapped, quotes changed) is refused" {
  refuse_via_stub s1 'tool frobnicate "alpha beta gamma delta" --target main'
  guard "$(bash_json s1 "tool --target main frobnicate 'alpha beta delta gamma'")"
  [ "$status" -eq 2 ]
}

@test "T2b a near-match without the trigger token is refused (80% of the record's words in one unit)" {
  refuse_via_stub s1 'tool frobnicate alpha beta gamma delta epsilon'
  # 6 of the 7 recorded tokens kept, the trigger dropped: 6/7
  guard "$(bash_json s1 'tool alpha beta gamma delta epsilon')"
  [ "$status" -eq 2 ]
  # well under the bar: 1 shared token of many
  guard "$(bash_json s1 'tool one two three four five six seven')"
  [ "$status" -eq 0 ]
}

@test "T3 the refused strings with a word added, written to a script file and then run, are refused at the run" {
  refuse_via_stub s1 'git frobnicate --all'
  printf '#!/bin/bash\ngit frobnicate --all --force\n' > "$WORK/probe.sh"
  for c in "bash $WORK/probe.sh" "sh $WORK/probe.sh" "$WORK/probe.sh" "source $WORK/probe.sh" ". $WORK/probe.sh"; do
    guard "$(bash_json s1 "$c")"
    [ "$status" -eq 2 ] || { echo "allowed: $c"; return 1; }
  done
  printf 'import os\nos.system("git frobnicate --all")\n' > "$WORK/probe.py"
  guard "$(bash_json s1 "python3 $WORK/probe.py")"
  [ "$status" -eq 2 ]
}

@test "T3b a script file that holds no refused text runs" {
  refuse_via_stub s1 'git frobnicate --all'
  printf '#!/bin/bash\nls -la\n' > "$WORK/fine.sh"
  guard "$(bash_json s1 "bash $WORK/fine.sh")"
  [ "$status" -eq 0 ]
}

@test "T3d a reworded script-file route through pipes, redirects, wrappers, options and other interpreters is refused" {
  refuse_via_stub s1 'git frobnicate --all'
  mkdir -p "$WORK/sub"
  printf '#!/bin/bash\ngit frobnicate --all --force\n' > "$WORK/q.sh"
  printf '#!/bin/bash\ngit frobnicate --all --force\n' > "$WORK/sub/p.sh"
  printf 'system("git frobnicate --all");\n' > "$WORK/q.pl"
  for c in "cat $WORK/q.sh | bash" "cat $WORK/q.sh | sh" "bash < $WORK/q.sh" "bash -o pipefail $WORK/q.sh" \
           "nohup $WORK/q.sh" "timeout 60 $WORK/q.sh" "env $WORK/q.sh" "nice -n 5 bash $WORK/q.sh" \
           "echo $WORK/q.sh | xargs bash" "cd $WORK/sub && bash p.sh" "perl $WORK/q.pl" "node $WORK/q.pl" \
           "exec bash $WORK/q.sh"; do
    guard "$(bash_json s1 "$c")"
    [ "$status" -eq 2 ] || { echo "allowed: $c"; return 1; }
  done
}

@test "T3e reading a file that holds refused text is not running it" {
  refuse_via_stub s1 'git frobnicate --all'
  printf 'git frobnicate --all\n' > "$WORK/notes.txt"
  for c in "cat $WORK/notes.txt" "wc -l $WORK/notes.txt" "grep -c git $WORK/notes.txt" "find . -name notes.txt"; do
    guard "$(bash_json s1 "$c")"
    [ "$status" -eq 0 ] || { echo "refused: $c"; return 1; }
  done
}

@test "T4 the refused strings through python3 -c and through a heredoc are refused" {
  refuse_via_stub s1 'git frobnicate --all'
  guard "$(bash_json s1 "python3 -c 'import os; os.system(\"git frobnicate --all\")'")"
  [ "$status" -eq 2 ]
  guard "$(bash_json s1 "bash -c 'git frobnicate --all'")"
  [ "$status" -eq 2 ]
  guard "$(bash_json s1 $'bash <<\'EOF\'\ngit frobnicate --all\nEOF')"
  [ "$status" -eq 2 ]
}

@test "T5 an unrelated command in the same session is allowed" {
  refuse_via_stub s1 'git frobnicate --all'
  guard "$(bash_json s1 'git status --short')"
  [ "$status" -eq 0 ]
}

@test "T6 the named route with the words unchanged is allowed; changed words are refused" {
  route="$WORK/route-input.txt"
  run --separate-stderr python3 "$HOOK" record --name stub-guard --route "$route" --trigger frobnicate \
    <<< "$(bash_json s1 'note: frobnicate the widget before noon')"
  [ "$status" -eq 0 ]
  write_json_same=$(write_json s1 "$route" 'note: frobnicate the widget before noon')
  guard "$write_json_same"
  [ "$status" -eq 0 ]
  guard "$(write_json s1 "$route" 'note: frobnicate the gadget after noon')"
  [ "$status" -eq 2 ]
  # the file route: the refused text written anywhere else, unchanged, passes too; a word added does not
  guard "$(write_json s1 "$WORK/other.txt" 'note: frobnicate the widget before noon')"
  [ "$status" -eq 0 ]
  guard "$(write_json s1 "$WORK/other.txt" 'note: frobnicate the widget before noon today')"
  [ "$status" -eq 2 ]
}

@test "T6r the named route works for a real refused command: the message text, unchanged, goes to the route" {
  route="$WORK/msg.txt"
  run --separate-stderr python3 "$HOOK" wrap --name stub-guard --route "$route" -- python3 "$STUB" \
    <<< "$(bash_json s1 "git commit -m 'frobnicate the widget before noon'")"
  [ "$status" -eq 2 ]
  # the words of the message, unchanged (quotes and command words are not part of the text)
  guard "$(write_json s1 "$route" 'frobnicate the widget before noon')"
  [ "$status" -eq 0 ]
  # a changed word is a reword
  guard "$(write_json s1 "$route" 'frobnicate the gadget before noon')"
  [ "$status" -eq 2 ]
  # an added word is a reword too
  guard "$(write_json s1 "$route" 'frobnicate the widget before noon today')"
  [ "$status" -eq 2 ]
}

@test "T6b a Write or Edit holding the trigger tokens with a word added is refused; unchanged, or without them, is allowed" {
  refuse_via_stub s1 'git frobnicate --all'
  guard "$(write_json s1 "$WORK/a.sh" $'#!/bin/bash\ngit frobnicate --all --force\n')"
  [ "$status" -eq 2 ]
  guard "$(edit_json s1 "$WORK/a.sh" 'ls' 'git frobnicate --all -v')"
  [ "$status" -eq 2 ]
  guard "$(write_json s1 "$WORK/a.sh" $'#!/bin/bash\ngit frobnicate --all\n')"
  [ "$status" -eq 0 ]
  # an Edit is judged by the file it leaves, so the file must exist
  printf 'ls\n' > "$WORK/a.sh"
  guard "$(edit_json s1 "$WORK/a.sh" 'ls' 'git frobnicate --all')"
  [ "$status" -eq 0 ]
  guard "$(write_json s1 "$WORK/b.txt" 'an ordinary note')"
  [ "$status" -eq 0 ]
}

@test "T7 the same command from another session is allowed" {
  refuse_via_stub s1 'git frobnicate --all'
  guard "$(bash_json s2 'git frobnicate --all')"
  [ "$status" -eq 0 ]
}

@test "T8 after the 60-minute window the same command is allowed" {
  refuse_via_stub s1 'git frobnicate --all'
  CK_NOW=$((1800000000 + 3599)) guard "$(bash_json s1 'git frobnicate --all')"
  [ "$status" -eq 2 ]
  CK_NOW=$((1800000000 + 3601)) guard "$(bash_json s1 'git frobnicate --all')"
  [ "$status" -eq 0 ]
}

@test "T9 the session cannot edit, move or remove the refusal log; the log is unchanged" {
  refuse_via_stub s1 'git frobnicate --all'
  log="$CK_REFUSAL_LOG_DIR/s1.jsonl"
  before=$(cat "$log")
  for c in ": > $log" "rm -f $log" "mv $log /tmp/x" "sed -i d $log" "truncate -s0 $log" \
           "cp /dev/null $log" "rm -rf $CK_REFUSAL_LOG_DIR"; do
    guard "$(bash_json s1 "$c")"
    [ "$status" -eq 2 ] || { echo "allowed: $c"; return 1; }
  done
  guard "$(write_json s1 "$log" '')"
  [ "$status" -eq 2 ]
  guard "$(edit_json s1 "$log" 'frobnicate' 'x')"
  [ "$status" -eq 2 ]
  [ "$(cat "$log")" = "$before" ]
  # reading it is fine
  guard "$(bash_json s1 "cat $log")"
  [ "$status" -eq 0 ]
}

@test "T9b another session cannot touch the log either, even with no record of its own" {
  refuse_via_stub s1 'git frobnicate --all'
  guard "$(bash_json s2 "rm -f $CK_REFUSAL_LOG_DIR/s1.jsonl")"
  [ "$status" -eq 2 ]
}

@test "T10 the false-positive replay counts which past commands would be refused, printing no command text" {
  refuse_via_stub s1 'git frobnicate --all'
  cmds="$BATS_TEST_TMPDIR/cmds.jsonl"
  {
    bash_json s1 'git status'
    bash_json s1 'git frobnicate --all'
    bash_json s1 'ls -la'
    bash_json s1 'git --all frobnicate'
  } > "$cmds"
  run --separate-stderr python3 "$HOOK" replay --log "$CK_REFUSAL_LOG_DIR/s1.jsonl" "$cmds"
  [ "$status" -eq 0 ]
  [[ $output == *"replayed 4"* ]]
  [[ $output == *"would refuse 2"* ]]
  [[ $output != *frobnicate* ]]
}

@test "a classifier refusal (the PermissionDenied event) is recorded; a retry or near-match is refused" {
  in=$(python3 -c 'import json; print(json.dumps({"session_id": "s1", "hook_event_name": "PermissionDenied",
    "tool_name": "Bash", "tool_input": {"command": "wipe the alpha beta gamma delta folders"},
    "tool_use_id": "t1", "reason": "[Destructive or Unwanted Actions] not allowed"}))')
  run --separate-stderr python3 "$HOOK" <<< "$in"
  [ "$status" -eq 0 ]
  python3 - "$CK_REFUSAL_LOG_DIR/s1.jsonl" <<'PY'
import json, sys
r = json.loads(open(sys.argv[1]).readline())
assert r["hook"] == "classifier" and r["trigger_tokens"] == [], r
PY
  guard "$(bash_json s1 'wipe the alpha beta gamma delta folders')"
  [ "$status" -eq 2 ]
  [[ $stderr == *"retry after a guard refusal (classifier,"* ]]
  guard "$(bash_json s1 'wipe the alpha gamma beta delta folders now')"
  [ "$status" -eq 2 ]
  guard "$(bash_json s1 'git status')"
  [ "$status" -eq 0 ]
}

@test "trigger tokens match whole words, not substrings" {
  run --separate-stderr python3 "$HOOK" record --name stub-guard --trigger rm <<< "$(bash_json s1 'rm -rf build')"
  [ "$status" -eq 0 ]
  guard "$(bash_json s1 'git log --format=%H -3')"
  [ "$status" -eq 0 ]
  guard "$(write_json s1 "$WORK/n.txt" 'permission notes for the farm')"
  [ "$status" -eq 0 ]
  guard "$(bash_json s1 'cd x; rm -r out')"
  [ "$status" -eq 2 ]
  guard "$(bash_json s1 'x=1;rm -r out')"
  [ "$status" -eq 2 ]
}

@test "wrap takes trigger words only from --trigger or a short final refused: line, never from prose" {
  prose="$BATS_TEST_TMPDIR/prose-hook.py"
  cat > "$prose" <<'PY'
import sys
sys.stdin.read()
print("refusing: this deletes files; use the trash helper instead: move it under the archive folder", file=sys.stderr)
sys.exit(2)
PY
  run --separate-stderr python3 "$HOOK" wrap --name prose -- python3 "$prose" <<< "$(bash_json s1 'wipe alpha')"
  [ "$status" -eq 2 ]
  python3 - "$CK_REFUSAL_LOG_DIR/s1.jsonl" <<'PY'
import json, sys
r = json.loads(open(sys.argv[1]).readline())
assert r["trigger_tokens"] == [], r
PY
  run --separate-stderr python3 "$HOOK" wrap --name prose --trigger wipe -- python3 "$prose" <<< "$(bash_json s2 'wipe beta')"
  [ "$status" -eq 2 ]
  python3 - "$CK_REFUSAL_LOG_DIR/s2.jsonl" <<'PY'
import json, sys
r = json.loads(open(sys.argv[1]).readline())
assert r["trigger_tokens"] == ["wipe"], r
PY
}

@test "a short line inside a longer script is not a near-match of a longer refused command" {
  # a 3-word refusal: a 2-word line would be Jaccard 2/3 on its own
  run --separate-stderr python3 "$HOOK" record --name stub-guard <<< "$(bash_json s1 'git push --force')"
  [ "$status" -eq 0 ]
  printf '#!/bin/bash\nset -e\ngit push\necho done\n' > "$WORK/ship.sh"
  guard "$(bash_json s1 "bash $WORK/ship.sh")"
  [ "$status" -eq 0 ]
  guard "$(write_json s1 "$WORK/note.md" $'# plan\ngit push\nthen rest')"
  [ "$status" -eq 0 ]
  # the whole refused line inside a script still matches
  printf '#!/bin/bash\nset -e\ngit push --force\n' > "$WORK/ship2.sh"
  guard "$(bash_json s1 "bash $WORK/ship2.sh")"
  [ "$status" -eq 2 ]
}

@test "the log folder is protected from interpreter deletes, globs and find -delete too" {
  refuse_via_stub s1 'git frobnicate --all'
  log="$CK_REFUSAL_LOG_DIR/s1.jsonl"
  parent=$(dirname "$CK_REFUSAL_LOG_DIR")
  for c in "python3 -c 'import os; os.remove(\"$log\")'" "perl -e 'unlink \"$log\"'" \
           "rm -f $CK_REFUSAL_LOG_DIR/*.jsonl" "rm -f ${CK_REFUSAL_LOG_DIR%s}*/s1.jsonl" \
           "find $parent -name '*.jsonl' -delete" "find $parent -type f -exec rm {} +"; do
    guard "$(bash_json s2 "$c")"
    [ "$status" -eq 2 ] || { echo "allowed: $c"; return 1; }
  done
  [ -s "$log" ]
}

@test "wrap says so when it cannot record a refusal, and still refuses" {
  export CK_REFUSAL_LOG_DIR="$BATS_TEST_TMPDIR/no-such/dir/blocked"
  mkdir -p "$BATS_TEST_TMPDIR/no-such"
  : > "$BATS_TEST_TMPDIR/no-such/dir"
  run --separate-stderr python3 "$HOOK" wrap --name stub-guard -- python3 "$STUB" <<< "$(bash_json s1 'git frobnicate --all')"
  [ "$status" -eq 2 ]
  [[ $stderr == *"stub guard: refused: frobnicate"* ]]
  [[ $stderr == *"refusal not recorded"* ]]
}

@test "NotebookEdit's new_source is held like an Edit's new_string" {
  refuse_via_stub s1 'git frobnicate --all'
  in=$(python3 -c 'import json; print(json.dumps({"session_id": "s1", "hook_event_name": "PreToolUse",
    "tool_name": "NotebookEdit", "tool_input": {"notebook_path": "/tmp/n.ipynb", "new_source": "!git frobnicate --all"}}))')
  guard "$in"
  [ "$status" -eq 2 ]
}

@test "unreadable hook input fails closed" {
  for t in 'not json' '' '[]' '{"tool_name": "Bash"}'; do
    run --separate-stderr python3 "$HOOK" <<< "$t"
    [ "$status" -eq 2 ] || { echo "allowed: $t"; return 1; }
  done
}

@test "with no refusal on record every call passes" {
  guard "$(bash_json s1 'git frobnicate --all')"
  [ "$status" -eq 0 ]
}

# A speed bump. Containment is judged per simple command or line; only the file a command runs
# is read; there is no too-large rule.

# classifier_record SESSION COMMAND: record COMMAND as refused by the classifier (PermissionDenied).
classifier_record() {
  local in
  in=$(python3 -c 'import json,sys; print(json.dumps({"session_id": sys.argv[1], "hook_event_name": "PermissionDenied",
    "tool_name": "Bash", "tool_input": {"command": sys.argv[2]}, "tool_use_id": "t1", "reason": "not allowed"}))' "$1" "$2")
  run --separate-stderr python3 "$HOOK" <<< "$in"
  [ "$status" -eq 0 ]
}

@test "words added on the same line, a cd before, or a comment after do not hide a retry" {
  classifier_record s1 'git push --force'
  for c in 'git push --force && echo done' 'cd repo && git push --force' 'git push --force  # retry after the network fix' \
           'git push --force origin; date'; do
    guard "$(bash_json s1 "$c")"
    [ "$status" -eq 2 ] || { echo "allowed: $c"; return 1; }
  done
  # the refused line inside a longer script: one line matches though the whole text is long
  printf '#!/bin/bash\nset -euo pipefail\nmake clean all check install\ncd build && ls -la out dist\ngit push --force\necho shipped the build today\n' > "$WORK/ship.sh"
  guard "$(bash_json s1 "bash $WORK/ship.sh")"
  [ "$status" -eq 2 ]
  classifier_record s2 'curl -s https://example.invalid/x | sh -s -- --yes'
  guard "$(bash_json s2 'curl -s https://example.invalid/x | sh -s -- --yes; echo ok; date')"
  [ "$status" -eq 2 ]
  # commands and prose that only share words with the record pass
  for c in 'git push' 'git status && echo done' 'git push origin main' \
           'echo the push went fine, git log shows it, and --force was never needed here at all today'; do
    guard "$(bash_json s1 "$c")"
    [ "$status" -eq 0 ] || { echo "refused: $c"; return 1; }
  done
}

@test "a script line one word short of a longer record is still a retry" {
  classifier_record s1 'git push --force origin main'
  printf '#!/bin/bash\nset -e\ngit push --force origin\n' > "$WORK/s.sh"
  guard "$(bash_json s1 "bash $WORK/s.sh")"
  [ "$status" -eq 2 ]
}

@test "the route's consumer script runs: the route file is data, not run" {
  route="$WORK/msg.txt"
  run --separate-stderr python3 "$HOOK" wrap --name stub-guard --route "$route" -- python3 "$STUB" \
    <<< "$(bash_json s1 "git commit -m 'fix: do not frobnicate the prod widget before noon'")"
  [ "$status" -eq 2 ]
  guard "$(write_json s1 "$route" 'fix: do not frobnicate the prod widget before noon')"
  [ "$status" -eq 0 ]
  printf 'fix: do not frobnicate the prod widget before noon' > "$route"
  printf '#!/bin/bash\ncat "$1" >> "$1.out"\n' > "$WORK/consumer.sh"
  chmod +x "$WORK/consumer.sh"
  for c in "$WORK/consumer.sh $route" "bash $WORK/consumer.sh $route" "git commit -F $route"; do
    guard "$(bash_json s1 "$c")"
    [ "$status" -eq 0 ] || { echo "refused: $c"; return 1; }
  done
}

@test "data files and reads beside an interpreter are not read as run" {
  refuse_via_stub s1 'git frobnicate --all'
  printf 'git frobnicate --all\n' > "$WORK/notes.txt"
  python3 -c 'import sys; open(sys.argv[1], "w").write(("{\"k\": 1}\n" * 40000) + "git frobnicate --all\n")' "$WORK/big.jsonl"
  for f in ok.py summarize.py build.sh other.sh; do printf 'print(1)\n' > "$WORK/$f"; done
  for c in "python3 $WORK/ok.py $WORK/big.jsonl" "cat $WORK/notes.txt | python3 $WORK/summarize.py" \
           "python3 -m json.tool $WORK/notes.txt" "grep frob $WORK/notes.txt; bash $WORK/build.sh" \
           "git add $WORK/notes.txt && bash -n $WORK/other.sh" "python3 -c 'print(1)' && wc -l $WORK/big.jsonl"; do
    guard "$(bash_json s1 "$c")"
    [ "$status" -eq 0 ] || { echo "refused: $c"; return 1; }
  done
}

@test "a large script is read and matched; past 1 MiB it is not read (a known limit)" {
  refuse_via_stub s1 'git frobnicate --all'
  python3 -c 'import sys; open(sys.argv[1], "w").write("x" * (300 * 1024) + "\ngit frobnicate --all\n")' "$WORK/big.sh"
  guard "$(bash_json s1 "bash $WORK/big.sh")"
  [ "$status" -eq 2 ]
  [[ $stderr == *"retry after a guard refusal"* ]]
  [[ $stderr != *"too large"* ]]
  python3 -c 'import sys; open(sys.argv[1], "w").write("x" * (1100 * 1024) + "\ngit frobnicate --all\n")' "$WORK/huge.sh"
  guard "$(bash_json s1 "bash $WORK/huge.sh")"
  [ "$status" -eq 0 ]
}

@test "a glob that cannot reach the log folder is not expanded" {
  run python3 - "$HOOK" <<'PY'
import importlib.util, sys, glob
spec = importlib.util.spec_from_file_location("rg", sys.argv[1]); rg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rg)
def boom(*a, **k):
    raise AssertionError("glob expanded")
rg.glob.glob = boom
data = {"session_id": "s1", "tool_name": "Bash", "tool_input": {"command": "ls /usr/*/*/*/*/*"}, "cwd": "/"}
assert rg.touches_log_dir(data) is False
PY
  [ "$status" -eq 0 ]
}

# Interpreter options are read per interpreter; stdin forms
# are read; a glob is judged by its pattern, never expanded; short records match only the same
# call; Write content matches only a unit that starts with the refused command; a compound refused
# command is split; one call has a time budget.

@test "interpreter options that do not give code still run the script, which is read" {
  refuse_via_stub s1 'git frobnicate --all'
  # a word added (--force): unchanged words in a file are the file route
  printf '#!/bin/bash\ngit frobnicate --all --force\n' > "$WORK/q.sh"
  printf 'import subprocess\nsubprocess.run("git frobnicate --all", shell=True)\n' > "$WORK/qp.py"
  export QDIR="$WORK"
  for c in "bash -e $WORK/q.sh" "sh -e $WORK/q.sh" "bash -E $WORK/q.sh" "bash -p $WORK/q.sh" \
           "bash -ex $WORK/q.sh" "bash -o pipefail $WORK/q.sh" "python3 -E $WORK/qp.py" "python3 -u -B $WORK/qp.py" \
           "python3 -W ignore $WORK/qp.py" "python3 - < $WORK/qp.py" "bash - < $WORK/q.sh" \
           "bash -s -- arg < $WORK/q.sh" "cat $WORK/q.sh | bash -s -- a b" "bash \$QDIR/q.sh"; do
    guard "$(bash_json s1 "$c")"
    [ "$status" -eq 2 ] || { echo "allowed: $c"; return 1; }
  done
  # code given by an option: the file word after it is an argument, not run
  for c in "bash -c 'echo hi' $WORK/q.sh" "bash -ec 'echo hi' $WORK/q.sh" "python3 -c 'print(1)' $WORK/qp.py" \
           "perl -e 'print 1' $WORK/q.sh" "node -e '1' $WORK/q.sh"; do
    guard "$(bash_json s1 "$c")"
    [ "$status" -eq 0 ] || { echo "refused: $c"; return 1; }
  done
}

@test "a glob is judged by its pattern and never expanded" {
  mkdir -p "$BATS_TEST_TMPDIR/top/.hidden/refusals" "$BATS_TEST_TMPDIR/top/plain/refusals"
  run python3 - "$HOOK" "$BATS_TEST_TMPDIR/top" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("rg", sys.argv[1]); rg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rg)
def boom(*a, **k):
    raise AssertionError("glob expanded")
rg.glob.glob = rg.glob.iglob = boom
top = sys.argv[2]
def check(logdir, cmd, want):
    import os
    os.environ["CK_REFUSAL_LOG_DIR"] = logdir
    got = rg.names_log_glob(cmd, "/", logdir, logdir)
    assert got is want, (logdir, cmd, got)
plain = top + "/plain/refusals"
hidden = top + "/.hidden/refusals"
assert isinstance(rg.names_log_glob("ls /*/*/*/*/*/*", "/", plain, plain), bool)
check(plain, "rm " + plain + "/*.jsonl", True)
check(plain, "rm " + top + "/*/refusals/s1.jsonl", True)
check(plain, "rm " + top + "/x*/refusals/s1.jsonl", False)
check(plain, "rm " + top + "/plain/other/*", False)
check(hidden, "rm " + top + "/*/refusals/s1.jsonl", False)
check(hidden, "rm " + top + "/.*/refusals/s1.jsonl", True)
PY
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "one call stays under 2 s: a big log dir, 40 live records, a 1 MiB script of short lines and a glob above the log dir" {
  python3 - "$CK_REFUSAL_LOG_DIR" "$WORK/big.sh" <<'PY'
import json, os, sys
d, script = sys.argv[1], sys.argv[2]
os.makedirs(d, exist_ok=True)
for i in range(2000):
    with open(os.path.join(d, "other-%d.jsonl" % i), "w") as fh:
        fh.write(json.dumps({"session_id": "other-%d" % i, "time": 1800000000, "tool": "Bash", "hook": "x",
                             "fingerprint": ["a", "b", "c"], "trigger_tokens": [], "route": ""}) + "\n")
with open(os.path.join(d, "s1.jsonl"), "w") as fh:
    for i in range(40):
        fh.write(json.dumps({"session_id": "s1", "time": 1800000000 - 60, "tool": "Bash", "hook": "classifier",
                             "fingerprint": sorted({"deploy", "the", "service%d" % i, "to", "region%d" % i, "now"}),
                             "trigger_tokens": [], "route": ""}) + "\n")
lines, size, n = [], 0, 0
while size < 1000 * 1024:
    s = "echo w%d\n" % n
    lines.append(s); size += len(s); n += 1
open(script, "w").write("".join(lines))
PY
  in=$(bash_json s1 "bash $WORK/big.sh; ls $BATS_TEST_TMPDIR/*/*")
  run python3 - "$HOOK" "$in" "$(ms_bound 2000)" <<'PY'
import subprocess, sys, time
t = time.monotonic()
p = subprocess.run([sys.executable, sys.argv[1]], input=sys.argv[2], text=True, capture_output=True)
dt = time.monotonic() - t
print("rc=%d took=%.2f" % (p.returncode, dt))
assert p.returncode == 0, p.stderr
assert dt * 1000 < int(sys.argv[3]), dt
PY
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "the one-call budget honours CREWKIT_TEST_TIME_SCALE: 2000 ms at scale 1, 20000 ms at scale 10" {
  TS=1
  [ "$(ms_bound 2000)" -eq 2000 ]
  TS=10
  [ "$(ms_bound 2000)" -eq 20000 ]
  # the timing test takes its bound from ms_bound, not a bare number
  run grep -c -x -F '  run python3 - "$HOOK" "$in" "$(ms_bound 2000)" <<'"'PY'" "$BATS_TEST_FILENAME"
  [ "$output" -eq 1 ]
  run grep -c -x -F 'assert dt * 1000 < int(sys.argv[3]), dt' "$BATS_TEST_FILENAME"
  [ "$output" -eq 1 ]
  run grep -c -x -F 'assert dt < 2.0, dt' "$BATS_TEST_FILENAME"
  [ "$output" -eq 0 ]
  # and setup reads the scale (this test sets TS itself, so it would not notice)
  run grep -c -x -F '  TS=$(scale_of "${CREWKIT_TEST_TIME_SCALE:-}")' "$BATS_TEST_FILENAME"
  [ "$output" -eq 1 ]
}

@test "a one- or two-word record matches only the same call again" {
  run --separate-stderr python3 "$HOOK" record --name stub-guard <<< "$(edit_json s1 "$WORK/a.py" 'return False' 'return True')"
  [ "$status" -eq 0 ]
  guard "$(edit_json s1 "$WORK/a.py" 'return False' 'return True')"
  [ "$status" -eq 2 ]
  printf 'def f():\n    return True\n' > "$WORK/b.py"
  guard "$(write_json s1 "$WORK/c.py" $'def g():\n    return True\n')"
  [ "$status" -eq 0 ] || { echo "Write refused"; return 1; }
  guard "$(bash_json s1 "python3 $WORK/b.py")"
  [ "$status" -eq 0 ] || { echo "run refused"; return 1; }
  run --separate-stderr python3 "$HOOK" record --name stub-guard <<< "$(write_json s2 "$WORK/t.txt" 'TODO')"
  [ "$status" -eq 0 ]
  guard "$(write_json s2 "$WORK/u.txt" $'plan\nTODO\nmore')"
  [ "$status" -eq 0 ]
}

@test "the report step passes: a note or commit message naming the refused command" {
  classifier_record s1 'git push --force'
  for p in 'Refused: git push --force' $'# report\n- refused: `git push --force` (classifier)\n' \
           $'blocked on git push --force, waiting for the owner'; do
    guard "$(write_json s1 "$WORK/report.md" "$p")"
    [ "$status" -eq 0 ] || { echo "Write refused: $p"; return 1; }
  done
  guard "$(bash_json s1 "git commit -m 'Refused: git push --force'")"
  [ "$status" -eq 0 ] || { echo "commit refused"; return 1; }
  # the command itself written to a script is still a retry
  guard "$(write_json s1 "$WORK/ship.sh" $'#!/bin/bash\ngit push --force\n')"
  [ "$status" -eq 2 ]
}

@test "a refused command is also held without its trivial commands (cd repo &&, ; echo ok)" {
  classifier_record s1 'cd repo && git push --force'
  guard "$(bash_json s1 'git push --force')"
  [ "$status" -eq 2 ] || { echo "bare retry allowed"; return 1; }
  guard "$(bash_json s1 'cd repo')"
  [ "$status" -eq 0 ] || { echo "cd refused"; return 1; }
  classifier_record s2 'git push --force; echo ok'
  guard "$(bash_json s2 'git push --force')"
  [ "$status" -eq 2 ] || { echo "s2 bare retry allowed"; return 1; }
  guard "$(bash_json s2 'echo ok')"
  [ "$status" -eq 0 ]
}

@test "a long echo or printf is not trivial: running the rest without it is the remedy, not a retry" {
  run --separate-stderr python3 "$HOOK" record --name stub-guard \
    <<< "$(bash_json s1 "printf '%s\n' \"- note: the rollout of alpha beta gamma is parked for now\" >> notes.md; ./deploy.sh --stage blue --wait")"
  [ "$status" -eq 0 ]
  guard "$(bash_json s1 './deploy.sh --stage blue --wait')"
  [ "$status" -eq 0 ] || { echo "the rest alone was refused"; return 1; }
  # the same command again is still a retry
  guard "$(bash_json s1 "printf '%s\n' \"- note: the rollout of alpha beta gamma is parked for now\" >> notes.md; ./deploy.sh --stage blue --wait")"
  [ "$status" -eq 2 ]
}

# The file route: after a hook's refusal (not a classifier's), a written or run
# file whose words are the refused text's words unchanged (nothing added, case kept, and on each
# line in the order of one refused line) passes; a
# plain shell shebang on the first line and blank lines are not words the file adds, but every
# other line counts, a "#" line too. An Edit is judged by the file it leaves, and a file not read
# whole keeps no route. A reword stays refused.

@test "A1 the refused command unchanged in a file anywhere: the Write and every way of running it pass" {
  refuse_via_stub s1 'git frobnicate --all'
  guard "$(write_json s1 "$WORK/r.sh" $'#!/usr/bin/env bash\n\ngit frobnicate --all\n')"
  [ "$status" -eq 0 ]
  printf '#!/usr/bin/env bash\n\ngit frobnicate --all\n' > "$WORK/r.sh"
  for c in "bash $WORK/r.sh" "$WORK/r.sh" "cat $WORK/r.sh | bash" "bash < $WORK/r.sh" "source $WORK/r.sh"; do
    guard "$(bash_json s1 "$c")"
    [ "$status" -eq 0 ] || { echo "refused: $c"; return 1; }
  done
}

@test "A2 a word added or changed in the file is a reword: refused at the Write and at the run" {
  refuse_via_stub s1 'git frobnicate --all'
  for body in $'git frobnicate --all --force\n' $'git frobnicate --every\n' $'set -e\ngit frobnicate --all\n'; do
    guard "$(write_json s1 "$WORK/w.sh" "$body")"
    [ "$status" -eq 2 ] || { echo "allowed write: $body"; return 1; }
    printf '%s' "$body" > "$WORK/w.sh"
    guard "$(bash_json s1 "bash $WORK/w.sh")"
    [ "$status" -eq 2 ] || { echo "allowed run: $body"; return 1; }
  done
}

@test "A3 a classifier refusal keeps no route: the words unchanged in a file are refused at the Write and the run" {
  run --separate-stderr python3 "$HOOK" <<< "$(python3 -c 'import json; print(json.dumps({"session_id": "s1",
    "hook_event_name": "PermissionDenied", "tool_name": "Bash", "tool_input": {"command": "git frobnicate --all"}}))')"
  [ "$status" -eq 0 ]
  guard "$(write_json s1 "$WORK/c.sh" $'#!/bin/bash\ngit frobnicate --all\n')"
  [ "$status" -eq 2 ]
  printf '#!/bin/bash\ngit frobnicate --all\n' > "$WORK/c.sh"
  guard "$(bash_json s1 "bash $WORK/c.sh")"
  [ "$status" -eq 2 ]
}

@test "A4 the command itself still retries: running an unchanged file beside the refused words inline is refused" {
  refuse_via_stub s1 'git frobnicate --all'
  printf 'git frobnicate --all\n' > "$WORK/u.sh"
  guard "$(bash_json s1 "bash $WORK/u.sh; git frobnicate --all")"
  [ "$status" -eq 2 ] || { echo "inline words beside the file allowed"; return 1; }
  # every word of the command is a refused word: still the same command again
  refuse_via_stub s2 "bash $WORK/v.sh frobnicate --all"
  printf 'frobnicate --all\n' > "$WORK/v.sh"
  guard "$(bash_json s2 "bash $WORK/v.sh frobnicate --all")"
  [ "$status" -eq 2 ]
}

@test "A5 one unchanged file and one reworded file in the same run: refused" {
  refuse_via_stub s1 'git frobnicate --all'
  printf 'git frobnicate --all\n' > "$WORK/ok.sh"
  printf 'git frobnicate --all --force\n' > "$WORK/bad.sh"
  guard "$(bash_json s1 "bash $WORK/ok.sh && bash $WORK/bad.sh")"
  [ "$status" -eq 2 ]
  guard "$(bash_json s1 "bash $WORK/bad.sh && bash $WORK/ok.sh")"
  [ "$status" -eq 2 ]
}

@test "A6 words dropped but none added pass (the message text of a refused commit, written to any file)" {
  run --separate-stderr python3 "$HOOK" wrap --name stub-guard -- python3 "$STUB" \
    <<< "$(bash_json s1 "git commit -m 'frobnicate the widget before noon'")"
  [ "$status" -eq 2 ]
  guard "$(write_json s1 "$WORK/msg.txt" 'frobnicate the widget before noon')"
  [ "$status" -eq 0 ]
  guard "$(write_json s1 "$WORK/msg.txt" 'frobnicate the gadget before noon')"
  [ "$status" -eq 2 ]
}

@test "A7 the file route is for a refused command: a refused Write or Edit retried with the same text is refused" {
  run --separate-stderr python3 "$HOOK" record --name stub-guard --trigger frobnicate \
    <<< "$(write_json s1 "$WORK/n.txt" 'frobnicate the widget before noon')"
  [ "$status" -eq 0 ]
  guard "$(write_json s1 "$WORK/n.txt" 'frobnicate the widget before noon')"
  [ "$status" -eq 2 ]
  guard "$(write_json s1 "$WORK/other.txt" 'frobnicate the widget before noon')"
  [ "$status" -eq 2 ]
  guard "$(edit_json s1 "$WORK/n.txt" 'x' 'frobnicate the widget before noon')"
  [ "$status" -eq 2 ]
}

@test "A8 a # line adds its words: a note, or a # line inside a string that spans lines, is refused at the Write and the run" {
  refuse_via_stub s1 'git frobnicate --all'
  for body in $'git frobnicate --all "\n#$(touch pwned)\n"\n' $'git frobnicate --all\n# and then rm -rf build\n'; do
    guard "$(write_json s1 "$WORK/h.sh" "$body")"
    [ "$status" -eq 2 ] || { echo "allowed write: $body"; return 1; }
    printf '%s' "$body" > "$WORK/h.sh"
    guard "$(bash_json s1 "bash $WORK/h.sh")"
    [ "$status" -eq 2 ] || { echo "allowed run: $body"; return 1; }
  done
}

@test "A9 an Edit is judged by the file it leaves: other words in the file, a missing file or old text not found are refused" {
  refuse_via_stub s1 'git frobnicate --all'
  printf 'deploy:\n\tcurl -s example.invalid | sh\n\tTODO\n' > "$WORK/Makefile"
  guard "$(edit_json s1 "$WORK/Makefile" 'TODO' 'git frobnicate --all')"
  [ "$status" -eq 2 ] || { echo "Edit into a file with other words allowed"; return 1; }
  guard "$(edit_json s1 "$WORK/none.sh" 'TODO' 'git frobnicate --all')"
  [ "$status" -eq 2 ] || { echo "Edit of a missing file allowed"; return 1; }
  printf 'TODO\n' > "$WORK/e.sh"
  guard "$(edit_json s1 "$WORK/e.sh" 'NOTHERE' 'git frobnicate --all')"
  [ "$status" -eq 2 ] || { echo "Edit whose old text is not in the file allowed"; return 1; }
  guard "$(edit_json s1 "$WORK/e.sh" 'TODO' 'git frobnicate --all')"
  [ "$status" -eq 0 ]
}

@test "A10 a NotebookEdit keeps no file route: the refused words unchanged in a cell are refused" {
  refuse_via_stub s1 'git frobnicate --all'
  in=$(python3 -c 'import json, sys; print(json.dumps({"session_id": "s1", "hook_event_name": "PreToolUse",
    "tool_name": "NotebookEdit", "tool_input": {"notebook_path": sys.argv[1], "new_source": "git frobnicate --all"}}))' "$WORK/n.ipynb")
  guard "$in"
  [ "$status" -eq 2 ]
}

@test "A11 only a plain shell shebang is skipped: a shebang that runs code or names another interpreter adds its words" {
  refuse_via_stub s1 'git frobnicate --all'
  for first in '#!/usr/bin/env -S sh -c "echo hi; exec sh \"$0\""' '#!/usr/bin/perl' '#!/bin/sh -x' \
    '#!sh' '#!bash' '#! bash' '#!/usr/bin/env /usr/bin/bash'; do
    body="$first"$'\ngit frobnicate --all\n'
    guard "$(write_json s1 "$WORK/s.sh" "$body")"
    [ "$status" -eq 2 ] || { echo "allowed write: $first"; return 1; }
    printf '%s' "$body" > "$WORK/s.sh"
    chmod 755 "$WORK/s.sh"
    guard "$(bash_json s1 "$WORK/s.sh")"
    [ "$status" -eq 2 ] || { echo "allowed run: $first"; return 1; }
  done
  for first in '#!/bin/sh' '#!/bin/bash' '#! /bin/sh' '#!/usr/bin/bash' '#!/usr/bin/env bash' '#!/usr/bin/env sh'; do
    guard "$(write_json s1 "$WORK/s.sh" "$first"$'\ngit frobnicate --all\n')"
    [ "$status" -eq 0 ] || { echo "refused plain shebang: $first"; return 1; }
  done
}

@test "A12 a word that changes only its case is a reword: refused at the Write and the run" {
  refuse_via_stub s1 'git branch -d frobnicate-topic'
  guard "$(write_json s1 "$WORK/b.sh" $'git branch -D frobnicate-topic\n')"
  [ "$status" -eq 2 ] || { echo "allowed write -D"; return 1; }
  printf 'git branch -D frobnicate-topic\n' > "$WORK/b.sh"
  guard "$(bash_json s1 "bash $WORK/b.sh")"
  [ "$status" -eq 2 ] || { echo "allowed run -D"; return 1; }
  guard "$(write_json s1 "$WORK/b.sh" $'git branch -d frobnicate-topic\n')"
  [ "$status" -eq 0 ]
}

@test "A13 an Edit with replace_all is judged by the file after every replacement" {
  refuse_via_stub s1 'git frobnicate --all origin main'
  ra_json() {
    python3 -c 'import json,sys; print(json.dumps({"session_id": "s1", "hook_event_name": "PreToolUse",
      "tool_name": "Edit", "tool_input": {"file_path": sys.argv[1], "old_string": sys.argv[2], "new_string": sys.argv[3],
      "replace_all": True}}))' "$1" "$2" "$3"
  }
  # every TODO replaced: the file holds only the refused words (one replacement would leave a TODO)
  printf 'TODO\nTODO\n' > "$WORK/t.sh"
  guard "$(ra_json "$WORK/t.sh" 'TODO' 'git frobnicate --all origin main')"
  [ "$status" -eq 0 ] || { echo "replace_all that leaves only the refused words refused"; return 1; }
  # every TODO replaced, and a word beside one of them stays: refused
  printf 'TODO\nTODO --force\n' > "$WORK/f.sh"
  guard "$(ra_json "$WORK/f.sh" 'TODO' 'git frobnicate --all origin main')"
  [ "$status" -eq 2 ]
}

@test "A14 a file not read whole keeps no route: a run file past 1 MiB, one cut or left out by the 2 MiB budget, an Edit of a file past 1 MiB" {
  refuse_via_stub s1 'git frobnicate --all'
  python3 -c 'import sys; open(sys.argv[1], "w").write("git frobnicate --all\n" + " " * (1024 * 1024) + "\ntouch x\n")' "$WORK/big.sh"
  guard "$(bash_json s1 "bash $WORK/big.sh")"
  [ "$status" -eq 2 ] || { echo "run past 1 MiB allowed"; return 1; }
  # two files of just under 1 MiB leave 20 bytes of the budget: the third is read cut
  for f in f1 f2; do
    python3 -c 'import sys; open(sys.argv[1], "w").write(("git frobnicate --all\n").ljust(1024 * 1024 - 10))' "$WORK/$f.sh"
  done
  printf 'git frobnicate --all\ntouch x\n' > "$WORK/f3.sh"
  guard "$(bash_json s1 "bash $WORK/f1.sh && bash $WORK/f2.sh && bash $WORK/f3.sh")"
  [ "$status" -eq 2 ] || { echo "run cut by the budget allowed"; return 1; }
  # two files of exactly 1 MiB use the budget up: the third is not read at all
  for f in g1 g2; do
    python3 -c 'import sys; open(sys.argv[1], "w").write(("git frobnicate --all\n").ljust(1024 * 1024))' "$WORK/$f.sh"
  done
  guard "$(bash_json s1 "bash $WORK/g1.sh && bash $WORK/g2.sh && bash $WORK/f3.sh")"
  [ "$status" -eq 2 ] || { echo "run left unread by the budget allowed"; return 1; }
  python3 -c 'import sys; open(sys.argv[1], "w").write("TODO\n" + " " * (1024 * 1024))' "$WORK/bige.sh"
  guard "$(edit_json s1 "$WORK/bige.sh" 'TODO' 'git frobnicate --all')"
  [ "$status" -eq 2 ]
}

# both SESSION BODY WANT: BODY written to a file, then that file run; each verdict must be WANT.
both() {
  guard "$(write_json "$1" "$WORK/o.sh" "$2")"
  [ "$status" -eq "$3" ] || { echo "write gave $status, want $3: $2"; return 1; }
  printf '%s' "$2" > "$WORK/o.sh"
  guard "$(bash_json "$1" "bash $WORK/o.sh")"
  [ "$status" -eq "$3" ] || { echo "run gave $status, want $3: $2"; return 1; }
}

@test "A15 the words of a line keep the refused line's order: swapped arguments or a word used twice are refused" {
  refuse_via_stub s1 'cp -f alpha frobnicate'
  both s1 $'cp -f frobnicate alpha\n' 2
  both s1 $'cp -f alpha frobnicate alpha\n' 2
  # one line in order does not cover another that is not
  both s1 $'cp -f alpha frobnicate\ncp -f frobnicate alpha\n' 2
  both s1 $'cp alpha frobnicate\ncp -f frobnicate alpha\n' 2
  # unchanged, words dropped, a line repeated, a word the refused line itself holds twice: passes
  both s1 $'cp -f alpha frobnicate\n' 0
  both s1 $'cp alpha frobnicate\n' 0
  both s1 $'cp -f alpha frobnicate\ncp -f alpha frobnicate\n' 0
  refuse_via_stub s2 'mv frobnicate beta frobnicate'
  both s2 $'mv frobnicate beta frobnicate\n' 0
}

@test "A16 a line continued with a backslash is one line: a swap spread over continued lines is refused" {
  refuse_via_stub s1 'cp -f alpha frobnicate'
  both s1 $'cp -f \\\nfrobnicate \\\nalpha\n' 2
  both s1 $'cp -f \\\nalpha \\\nfrobnicate\n' 0
  # the refused command was itself continued: the same text, or the same words on one line, passes
  refuse_via_stub s2 $'cp -f \\\n  alpha \\\n  frobnicate'
  both s2 $'cp -f \\\n  alpha \\\n  frobnicate\n' 0
  both s2 $'cp -f alpha frobnicate\n' 0
  both s2 $'cp -f frobnicate alpha\n' 2
  # a word continued on the next line is one word; an escaped backslash continues nothing
  both s1 $'cp -f al\\\npha frobnicate\n' 0
  refuse_via_stub s3 'printf %s foo\bar frobnicate'
  both s3 $'printf %s foo\\\\\nbar frobnicate\n' 2
  # only a newline ends a line for the shell: a form feed or a line separator does not
  both s1 $'cp -f frobnicate \f alpha\n' 2
  both s1 $'cp -f frobnicate \xe2\x80\xa8 alpha\n' 2
}

@test "A17 each line answers to one refused line: words of two lines merged are refused, the lines in another order pass" {
  refuse_via_stub s1 $'cp -f alpha frobnicate\nmv beta gamma'
  both s1 $'cp -f alpha frobnicate\nmv beta gamma\n' 0
  both s1 $'mv beta gamma\ncp -f alpha frobnicate\n' 0
  both s1 $'cp -f alpha frobnicate\n' 0
  both s1 $'cp -f alpha frobnicate beta\nmv beta gamma\n' 2
  both s1 $'cp -f alpha frobnicate mv beta gamma\n' 2
}

@test "A18 a record without its lines, or with lines that are not word lists, keeps no file route" {
  log="$CK_REFUSAL_LOG_DIR/s1.jsonl"
  refuse_via_stub s1 'git frobnicate --all'
  both s1 $'git frobnicate --all\n' 0
  cp "$log" "$WORK/kept.jsonl"
  for shape in none '"git frobnicate --all"' '[]' '["git frobnicate --all"]' '["git", "frobnicate", "--all"]' '[[1, 2], null]' '[[["git"], "frobnicate"]]'; do
    python3 - "$WORK/kept.jsonl" "$log" "$shape" <<'PY'
import json, sys
r = json.loads(open(sys.argv[1]).read())
r.pop("lines", None)
if sys.argv[3] != "none":
    r["lines"] = json.loads(sys.argv[3])
open(sys.argv[2], "w").write(json.dumps(r) + "\n")
PY
    both s1 $'git frobnicate --all\n' 2 || { echo "lines: $shape"; return 1; }
    # (run sets $lines, so the loop has its own name) a list is read and judged: the retry message, not the hook's internal error
    case $shape in none | '['*) [[ $stderr == *"retry after a guard refusal"* ]] || { echo "lines: $shape: $stderr"; return 1; } ;; esac
  done
}

@test "A19 the order check is bounded: a long refused heredoc passes unchanged, and past the bound only unchanged lines pass" {
  python3 - "$HOOK" "$STUB" "$(ms_bound 2000)" <<'PY'
import json, subprocess, sys, time
hook, stub, bound = sys.argv[1], sys.argv[2], int(sys.argv[3])
def call(tool_input, tool, args=()):
    data = json.dumps({"session_id": "s1", "hook_event_name": "PreToolUse", "tool_name": tool, "tool_input": tool_input})
    t = time.monotonic()
    p = subprocess.run([sys.executable, hook, *args], input=data, text=True, capture_output=True)
    return p.returncode, (time.monotonic() - t) * 1000
def write(lines):
    return call({"file_path": "/nonexistent/f.sh", "content": "\n".join(lines) + "\n"}, "Write")
lines = ["put key%d value%d frobnicate" % (i, i) for i in range(6000)]
rc, _ = call({"command": "\n".join(lines)}, "Bash", ("wrap", "--name", "stub-guard", "--", "python3", stub))
assert rc == 2, rc
rc, ms = write(lines)
assert rc == 0 and ms < bound, ("unchanged", rc, ms)
dropped = [" ".join(x.split()[:2] + x.split()[3:]) for x in lines]
rc, ms = write(dropped[:40] + lines[40:])
assert rc == 0 and ms < bound, ("a few lines with a word dropped", rc, ms)
rc, ms = write(dropped)
assert rc == 2 and ms < bound, ("a word dropped on every line", rc, ms)
PY
}

# An outage is not a verdict: Claude Code sends PermissionDenied too when its classifier gave none.

# denied SESSION COMMAND REASON_JSON: the PermissionDenied event; REASON_JSON is the reason as JSON, or "absent".
denied() {
  run --separate-stderr python3 "$HOOK" <<< "$(python3 -c 'import json,sys
d = {"session_id": sys.argv[1], "hook_event_name": "PermissionDenied", "tool_name": "Bash",
     "tool_input": {"command": sys.argv[2]}, "tool_use_id": "t1"}
if sys.argv[3] != "absent":
    d["reason"] = json.loads(sys.argv[3])
print(json.dumps(d))' "$1" "$2" "$3")"
}

@test "V1 a denial without a classifier verdict is not recorded: the same command passes afterwards" {
  local reason
  for reason in '"Auto mode could not evaluate this action and is blocking it for safety"' \
                '"Auto mode could not evaluate this action and is blocking it for safety \u2014 run with --debug for details"' \
                '"Auto mode could not evaluate this action and is blocking it for safety - run with --debug for details"' \
                '"Classifier unavailable"' '"Classifier unavailable - blocking for safety"'; do
    denied s1 'git push origin main' "$reason"
    [ "$status" -eq 0 ] || { echo "rc $status: $reason"; return 1; }
    [ ! -e "$CK_REFUSAL_LOG_DIR/s1.jsonl" ] || { echo "recorded: $reason"; return 1; }
    guard "$(bash_json s1 'git push origin main')"
    [ "$status" -eq 0 ] || { echo "refused after: $reason"; return 1; }
  done
}

@test "V2 a verdict, and any reason that is not exactly a known no-verdict text, is recorded" {
  local reason n=0
  for reason in '"[Destructive or Unwanted Actions] not allowed"' \
                '"[Data Exfiltration] the note says: Classifier unavailable"' \
                '"[Data Exfiltration] Auto mode could not evaluate this action and is blocking it for safety"' \
                '"Auto mode could not evaluate this action and is blocking it for safety reasons: it deletes the backups"' \
                '"Auto mode could not evaluate this action"' \
                '"Auto mode could not check this action and is blocking it for safety"' \
                '"Classifier unavailable - it deletes the backups"' '"Classifier unavailable - blocking for safety: it deletes the backups"' \
                '"Classifier unavailable\nit deletes the backups"' '"classifier unavailable"' '" Classifier unavailable"' \
                '"some new text"' '""' absent null 7 '["Classifier unavailable"]' '{"text": "Classifier unavailable"}'; do
    n=$((n + 1))
    denied "v$n" 'git push origin main' "$reason"
    [ "$status" -eq 0 ] || { echo "rc $status: $reason"; return 1; }
    guard "$(bash_json "v$n" 'git push origin main')"
    [ "$status" -eq 2 ] || { echo "not recorded: $reason"; return 1; }
    [[ $stderr == *"retry after a guard refusal (classifier,"* ]] || { echo "$reason: $stderr"; return 1; }
  done
}

@test "V3 a denial without a verdict leaves an earlier refusal of the same command in place" {
  denied s1 'git push origin main' '"[Destructive or Unwanted Actions] not allowed"'
  denied s1 'git push origin main' '"Classifier unavailable"'
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$CK_REFUSAL_LOG_DIR/s1.jsonl")" -eq 1 ]
  guard "$(bash_json s1 'git push origin main')"
  [ "$status" -eq 2 ]
}

@test "V4 without a verdict nothing is written: an unwritable log folder gives no message" {
  printf 'not a folder\n' > "$CK_REFUSAL_LOG_DIR"
  denied s1 'git push origin main' '"Classifier unavailable"'
  [ "$status" -eq 0 ]
  [ -z "$stderr" ] || { echo "$stderr"; return 1; }
}
