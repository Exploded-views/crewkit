#!/usr/bin/env bats
# A test stub's own jq filter that fails (a compile or runtime error) must stop the stub loudly:
# exit non-zero with a message naming the stub on stderr. A fallback that answered "[]" or "no
# such pane" for a bad filter once let a changed jq pass green (#11). A missing DATA file still
# gets its fallback; those cases are checked here too, so the fix does not swallow them.
#
# The broken filter is made by a jq shim first on PATH: it fails with a compile error (exit 3)
# whenever an argument contains $JQ_BREAK, and runs the real jq otherwise.

load crewkit-helpers

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  REAL_JQ=$(command -v jq)
  SHIM=$BATS_TEST_TMPDIR/shim
  mkdir -p "$SHIM"
  cat > "$SHIM/jq" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
  case $a in
    *"$JQ_BREAK"*)
      echo "jq: error: syntax error, unexpected INVALID_CHARACTER at <top-level>, line 1:" >&2
      echo "jq: 1 compile error" >&2
      exit 3 ;;
  esac
done
exec "$REAL_JQ" "$@"
EOF
  chmod +x "$SHIM/jq"
  export STUB=$BATS_TEST_TMPDIR/ghstub PSTUB=$BATS_TEST_TMPDIR/pstub
  mkdir -p "$STUB" "$PSTUB"
  : > "$PSTUB/herdr.log"
}

# broken MARKER CMD...: run CMD with a jq that fails on any filter containing MARKER.
broken() {
  local marker=$1
  shift
  PATH="$SHIM:$PATH" JQ_BREAK=$marker REAL_JQ=$REAL_JQ "$@"
}

# ---- tests/stubs/gh ----

GH="tests/stubs/gh"

gh_pr() { # gh_pr N: a PR with one comment and no labels file
  local d=$STUB/pr/$1
  mkdir -p "$d"
  echo abc123 > "$d/head"; echo OPEN > "$d/state"; echo false > "$d/draft"; echo main > "$d/base"; echo lane/x > "$d/ref"
  echo '[{"author":{"login":"a"},"createdAt":"2026-01-01T00:00:00Z","body":"hi"}]' > "$d/comments.json"
}

@test "stub gh: a broken comments filter exits non-zero and names the stub" {
  gh_pr 5
  run broken 'range(0; length' "$REPO/$GH" api repos/o/r/issues/5/comments
  [ "$status" -ne 0 ]
  [[ $output == *"stub gh"* ]]
  [[ $output != *'[]'* ]]
}

@test "stub gh: a PR with no comments file still answers an empty list" {
  gh_pr 5
  rm "$STUB/pr/5/comments.json"
  run "$REPO/$GH" api repos/o/r/issues/5/comments
  [ "$status" -eq 0 ]
  [ "$output" = '[]' ]
}

@test "stub gh: a broken labels filter in pr view exits non-zero and names the stub" {
  gh_pr 5
  echo bug > "$STUB/pr/5/labels"
  run broken '{name: .}' "$REPO/$GH" pr view 5
  [ "$status" -ne 0 ]
  [[ $output == *"stub gh"* ]]
}

@test "stub gh: a PR with no labels file still views, with no labels" {
  gh_pr 5
  run "$REPO/$GH" pr view 5
  [ "$status" -eq 0 ]
  [ "$(jq -c .labels <<<"$output")" = '[]' ]
}

@test "stub gh: a broken runs filter exits non-zero and names the stub" {
  mkdir -p "$STUB/runs"
  echo '{"workflow_runs":[{"id":1}]}' > "$STUB/runs/abc.json"
  run broken 'head_sha: $s' "$REPO/$GH" "api" "repos/o/r/actions/runs?head_sha=abc"
  [ "$status" -ne 0 ]
  [[ $output == *"stub gh"* ]]
}

# ---- tests/stub-gh ----

@test "stub-gh: a broken pr list filter exits non-zero and names the stub" {
  mkdir -p "$STUB/pr"
  echo '{"number":1,"headRefName":"b"}' > "$STUB/pr/1.json"
  run broken 'select($h' "$REPO/tests/stub-gh" pr list --head b </dev/null
  [ "$status" -ne 0 ]
  [[ $output == *"stub-gh"* ]]
  [[ $output != *'[]'* ]]
}

@test "stub-gh: no PRs at all still lists an empty array" {
  run "$REPO/tests/stub-gh" pr list --head b </dev/null
  [ "$status" -eq 0 ]
  [ "$output" = '[]' ]
}

# ---- tests/stubs/herdr ----

herdr_pane() {
  herdr_session local default 1 1
  herdr_agent local default w1:p1 x idle
}

@test "herdr stub: a broken pane-exists filter in agent start exits non-zero and names the stub" {
  herdr_pane
  run broken 'any(.[]' "$REPO/tests/stubs/herdr" agent start nm --kind claude --pane w1:p1
  [ "$status" -ne 0 ]
  [[ $output == *"herdr stub"* ]]
  [[ $output != *pane_not_found* ]]
}

@test "herdr stub: a broken pane-exists filter in report-metadata exits non-zero and names the stub" {
  herdr_pane
  run broken 'any(.[]' "$REPO/tests/stubs/herdr" pane report-metadata --source s --token a=b w1:p1
  [ "$status" -ne 0 ]
  [[ $output == *"herdr stub"* ]]
  [[ $output != *pane_not_found* ]]
}

@test "herdr stub: a broken token-count filter exits non-zero and names the stub" {
  herdr_pane
  run broken 'all(.[]' "$REPO/tests/stubs/herdr" pane report-metadata --source s --token a=b w1:p1
  [ "$status" -ne 0 ]
  [[ $output == *"herdr stub"* ]]
  [[ $output != *invalid_metadata* ]]
}

@test "herdr stub: a pane that does not exist is still pane_not_found" {
  herdr_pane
  run "$REPO/tests/stubs/herdr" agent start nm --kind claude --pane w9:p9
  [ "$status" -eq 1 ]
  [[ $output == *pane_not_found* ]]
}

# herdr_loud MARKER CMD...: CMD under a jq that fails on MARKER must stop the stub and say so;
# it must not answer with a domain error (agent_not_found and the like) or succeed.
herdr_loud() {
  local marker=$1
  shift
  run broken "$marker" "$REPO/tests/stubs/herdr" "$@"
  [ "$status" -ne 0 ]
  # The message must name the filter (jq_out's), and no later stage may have been the one to
  # stop it: jq_test's "jq failed (exit N)" is what a skipped jq_out would leave behind on jq 1.7.
  [[ $output == *"herdr stub: jq failed in the "* ]]
  [[ $output != *"herdr stub: jq failed (exit"* ]]
  [[ $output != *agent_not_found* ]]
}

@test "herdr stub: a broken agent get filter is loud, not agent_not_found" {
  herdr_pane
  herdr_loud 'first(.[]' agent get w1:p1
}

@test "herdr stub: a broken agent focus filter is loud" {
  herdr_pane
  herdr_loud 'first(.[]' agent focus w1:p1
}

@test "herdr stub: a broken filter that saves the started agent is loud, and saves nothing" {
  herdr_pane
  cp "$PSTUB/herdr/local/default/panes.json" "$BATS_TEST_TMPDIR/before.json"
  herdr_loud '.agent = $k' agent start nm --kind claude --pane w1:p1
  cmp "$PSTUB/herdr/local/default/panes.json" "$BATS_TEST_TMPDIR/before.json"
}

@test "herdr stub: a broken filter in the agent start reply is loud" {
  herdr_pane
  herdr_loud 'first(.[]' agent start nm --kind claude --pane w1:p1
}

@test "herdr stub: a broken agent list filter is loud" {
  herdr_pane
  herdr_loud 'select(.agent != null)' agent list
}

@test "herdr stub: a broken pane list filter is loud" {
  herdr_pane
  herdr_loud '[.[] | {terminal_id' pane list
}

@test "herdr stub: a broken token-merge filter in report-metadata is loud, and saves nothing" {
  herdr_pane
  cp "$PSTUB/herdr/local/default/panes.json" "$BATS_TEST_TMPDIR/before.json"
  herdr_loud 'delpaths' pane report-metadata --source s --token a=b w1:p1
  cmp "$PSTUB/herdr/local/default/panes.json" "$BATS_TEST_TMPDIR/before.json"
}

@test "herdr stub: a broken token-object filter in report-metadata is loud" {
  herdr_pane
  herdr_loud '$u + {($k): $v}' pane report-metadata --source s --token a=b w1:p1
}

@test "herdr stub: a broken clear-token list filter in report-metadata is loud" {
  herdr_pane
  herdr_loud '$ARGS.positional' pane report-metadata --source s --token a=b w1:p1
}

@test "herdr stub: a broken workspace number filter is loud, and saves nothing" {
  herdr_pane
  cp "$PSTUB/herdr/local/default/panes.json" "$BATS_TEST_TMPDIR/before.json"
  herdr_loud 'ltrimstr' workspace create --label L --cwd /w --no-focus
  cmp "$PSTUB/herdr/local/default/panes.json" "$BATS_TEST_TMPDIR/before.json"
}

@test "herdr stub: a broken workspace save filter is loud, and saves nothing" {
  herdr_pane
  cp "$PSTUB/herdr/local/default/panes.json" "$BATS_TEST_TMPDIR/before.json"
  herdr_loud 'agent: null' workspace create --label L --cwd /w --no-focus
  cmp "$PSTUB/herdr/local/default/panes.json" "$BATS_TEST_TMPDIR/before.json"
}

@test "herdr stub: a broken workspace label filter is loud" {
  herdr_pane
  herdr_loud '$l' workspace create --label L --cwd /w --no-focus
}

@test "herdr stub: a broken session list filter is loud" {
  herdr_pane
  herdr_loud 'socket_path' session list --json
}

@test "herdr stub: an agent that is not there is still agent_not_found, and a first workspace is w1" {
  herdr_session local default 1 1
  run "$REPO/tests/stubs/herdr" agent get nobody
  [ "$status" -eq 1 ]
  [[ $output == *agent_not_found* ]]
  run "$REPO/tests/stubs/herdr" workspace create --label L --cwd /w --no-focus
  [ "$status" -eq 0 ]
  [[ $output == *'"workspace_id":"w1"'* ]]
}

# ---- the rest of tests/stubs/gh and tests/stub-gh ----

@test "stub gh: a broken jobs-fill filter is loud, not a run served without its conclusion" {
  mkdir -p "$STUB/runs" "$STUB/jobs"
  echo '{"workflow_runs":[{"id":1}]}' > "$STUB/runs/abc.json"
  echo '{"jobs":[{"conclusion":"success"}]}' > "$STUB/jobs/1.json"
  run broken 'all($j[0].jobs' "$REPO/$GH" api "repos/o/r/actions/runs?head_sha=abc"
  [ "$status" -ne 0 ]
  [[ $output == *"stub gh"* ]]
}

@test "stub gh: a broken run-id filter is loud, not a loop that runs zero times" {
  mkdir -p "$STUB/runs" "$STUB/jobs"
  echo '{"workflow_runs":[{"id":1}]}' > "$STUB/runs/abc.json"
  echo '{"jobs":[{"conclusion":"success"}]}' > "$STUB/jobs/1.json"
  run broken '.workflow_runs[].id' "$REPO/$GH" api "repos/o/r/actions/runs?head_sha=abc"
  [ "$status" -ne 0 ]
  [[ $output == *"stub gh"* ]]
}

@test "stub gh: a run with its jobs file is served with its conclusion" {
  mkdir -p "$STUB/runs" "$STUB/jobs"
  echo '{"workflow_runs":[{"id":1}]}' > "$STUB/runs/abc.json"
  echo '{"jobs":[{"conclusion":"success"}]}' > "$STUB/jobs/1.json"
  run "$REPO/$GH" api "repos/o/r/actions/runs?head_sha=abc"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.workflow_runs[0].conclusion' <<<"$output")" = success ]
}

@test "stub-gh: a broken runs filter is loud" {
  mkdir -p "$STUB/ci"
  echo '[{"id":1}]' > "$STUB/ci/runs.json"
  run broken '{workflow_runs: .}' "$REPO/tests/stub-gh" api repos/o/r/actions/runs
  [ "$status" -ne 0 ]
  [[ $output == *"stub-gh: jq failed"* ]]
}

@test "stub-gh: a broken jobs filter is loud" {
  mkdir -p "$STUB/ci"
  echo '[{"run_id":7}]' > "$STUB/ci/jobs.json"
  run broken 'select(.run_id' "$REPO/tests/stub-gh" api repos/o/r/actions/runs/7/jobs
  [ "$status" -ne 0 ]
  [[ $output == *"stub-gh: jq failed"* ]]
}

@test "stub-gh: the runs and jobs reads still answer" {
  mkdir -p "$STUB/ci"
  echo '[{"id":1}]' > "$STUB/ci/runs.json"
  echo '[{"run_id":7,"id":2}]' > "$STUB/ci/jobs.json"
  run "$REPO/tests/stub-gh" api repos/o/r/actions/runs
  [ "$status" -eq 0 ]
  [ "$(jq -c . <<<"$output")" = '{"workflow_runs":[{"id":1}]}' ]
  run "$REPO/tests/stub-gh" api repos/o/r/actions/runs/7/jobs
  [ "$status" -eq 0 ]
  [ "$(jq -c . <<<"$output")" = '{"jobs":[{"id":2}]}' ]
}

# ---- the comments branch and pr merge of tests/stub-gh, get_pane_id of tests/stubs/herdr ----

stubgh_comments() { # a PR 5 with one comment of its own and one posted through the stub
  mkdir -p "$STUB/pr" "$STUB/comments/5"
  echo '{"number":5,"comments":[{"author":{"login":"a"},"createdAt":"2026-01-01T00:00:00Z","body":"own"}]}' > "$STUB/pr/5.json"
  echo posted > "$STUB/comments/5/1.md"
}

@test "stub-gh: a broken posted-comments filter is loud, not a blank answer" {
  stubgh_comments
  run broken 'stub-writer' "$REPO/tests/stub-gh" api repos/o/r/issues/5/comments
  [ "$status" -ne 0 ]
  [[ $output == *"stub-gh: jq failed in the posted comments filter"* ]]
}

@test "stub-gh: a broken own-comments filter is loud, not a blank answer" {
  stubgh_comments
  run broken '(.comments // [])' "$REPO/tests/stub-gh" api repos/o/r/issues/5/comments
  [ "$status" -ne 0 ]
  [[ $output == *"stub-gh: jq failed in the own comments filter"* ]]
}

@test "stub-gh: a broken comments-join filter is loud, not a blank answer" {
  stubgh_comments
  run broken '$a + $b' "$REPO/tests/stub-gh" api repos/o/r/issues/5/comments
  [ "$status" -ne 0 ]
  [[ $output == *"stub-gh: jq failed in the comments join filter"* ]]
}

@test "stub-gh: the comments of a PR still answer, posted and own" {
  stubgh_comments
  run "$REPO/tests/stub-gh" api repos/o/r/issues/5/comments
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.[].body]' <<<"$output")" = '["posted\n","own"]' ]
}

stubgh_pr() { # a PR 7 at head abc
  mkdir -p "$STUB/pr"
  echo '{"number":7,"headRefOid":"abc","state":"OPEN"}' > "$STUB/pr/7.json"
}

@test "stub-gh: a broken head filter in pr merge is loud, not 'Head branch was modified'" {
  stubgh_pr
  run broken '.headRefOid' "$REPO/tests/stub-gh" pr merge 7 --match-head-commit abc
  [ "$status" -ne 0 ]
  [[ $output == *"stub-gh: jq failed in the pr merge head filter"* ]]
  [[ $output != *"Head branch was modified"* ]]
}

@test "stub-gh: a broken merged-state filter in pr merge is loud, and merges nothing" {
  stubgh_pr
  run broken '.state = "MERGED"' "$REPO/tests/stub-gh" pr merge 7 --match-head-commit abc
  [ "$status" -ne 0 ]
  [[ $output == *"stub-gh: jq failed in the pr merge state filter"* ]]
  [ "$(jq -r .state "$STUB/pr/7.json")" = OPEN ]
}

@test "stub-gh: pr merge still merges at the pinned head, and still refuses another one" {
  stubgh_pr
  run "$REPO/tests/stub-gh" pr merge 7 --match-head-commit other
  [ "$status" -ne 0 ]
  [[ $output == *"Head branch was modified"* ]]
  run "$REPO/tests/stub-gh" pr merge 7 --match-head-commit abc
  [ "$status" -eq 0 ]
  [ "$(jq -r .state "$STUB/pr/7.json")" = MERGED ]
}

@test "herdr stub: a broken get_pane_id filter (none) is loud, not an answer with no pane_id" {
  echo idle > "$PSTUB/status"
  echo none > "$PSTUB/get_pane_id"
  run broken 'del(.result.agent.pane_id)' "$REPO/tests/stubs/herdr" agent get w1:p1
  [ "$status" -ne 0 ]
  [[ $output == *"herdr stub: jq failed in the get_pane_id none filter"* ]]
}

@test "herdr stub: a broken get_pane_id filter (replacement) is loud" {
  echo idle > "$PSTUB/status"
  echo w9:p9 > "$PSTUB/get_pane_id"
  run broken '.result.agent.pane_id = $p' "$REPO/tests/stubs/herdr" agent get w1:p1
  [ "$status" -ne 0 ]
  [[ $output == *"herdr stub: jq failed in the get_pane_id replacement filter"* ]]
}

@test "herdr stub: get_pane_id none drops the pane_id, and a value replaces it" {
  echo idle > "$PSTUB/status"
  echo none > "$PSTUB/get_pane_id"
  run "$REPO/tests/stubs/herdr" agent get w1:p1
  [ "$status" -eq 0 ]
  [ "$(jq -c '.result.agent | has("pane_id")' <<<"$output")" = false ]
  echo w9:p9 > "$PSTUB/get_pane_id"
  run "$REPO/tests/stubs/herdr" agent get w1:p1
  [ "$status" -eq 0 ]
  [ "$(jq -r '.result.agent.pane_id' <<<"$output")" = w9:p9 ]
}
