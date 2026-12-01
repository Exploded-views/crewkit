#!/usr/bin/env bats
# The --json layer (front door Task 12a): libexec/ck/json.sh, the step catalog libexec/ck/catalog.tsv,
# and the contract with the crewkit app: the four checked-in schemas are pinned, every document the
# library prints validates against its schema (tools/json-schema-check.py), and no text but the
# catalog's reaches a document. The real verbs come later, so the tests drive a small stand-in verb,
# tests/fixtures/json-verb, which calls the library the way a verb will. Stubs only; nothing here
# touches a network or a real host.

# shellcheck disable=SC2016  # bash -c scripts and jq filters are written with single quotes on purpose
# shellcheck disable=SC1091  # libexec/ck/json.sh is sourced from the test tree

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers

# A time limit for every test, unless the runner (the mutation runner, the Linux gate) set its own.
# It has to be set here, not in setup().
: "${BATS_TEST_TIMEOUT:=60}"
export BATS_TEST_TIMEOUT

setup() {
  # the real jq, resolved before any test puts a stub first on PATH
  REAL_JQ=$(command -v jq)
  ck_setup
  export CK_ROOT=$TREE TREE
  VERB=$REPO/tests/fixtures/json-verb
  MARK=$BATS_TEST_TMPDIR/mid-step
  export FIXV_MARK=$MARK FIXV_CLEAN=$BATS_TEST_TMPDIR/clean
  # The real catalog plus two rows only the tests need: an owner step with slots, and a step whose
  # text would be a lie if it were ever printed from anywhere but here.
  CAT=$BATS_TEST_TMPDIR/catalog.tsv
  {
    cat "$REPO/libexec/ck/catalog.tsv" 2>/dev/null || true
    printf 'owner.fixture-slots\t-\tthe fixture owner step, with two slots\tcrewkit fixture {node} {crew}\n'
    printf 'fixture.step\tthe fixture step\tonly the tests use it\t-\n'
  } > "$CAT"
  export FIXV_CATALOG=$CAT CAT
}

# valid NAME: stdin against schemas/crewkit.NAME.v1.json, with the repository's own validator.
valid() { python3 -I "$REPO/tools/json-schema-check.py" "$REPO/schemas/crewkit.$1.v1.json"; }

# jsh CODE [ARG...]: CODE in a fresh bash that sourced the libraries (CK_CATALOG is the test catalog);
# stdout and stderr are kept apart ($output is stdout).
jsh() {
  run --separate-stderr bash -c '
    source "$TREE/lib/settings.sh"; source "$TREE/libexec/ck/common.sh"; source "$TREE/libexec/ck/json.sh"
    CK_CATALOG=$CAT
    code=$1; shift
    eval "$code"' _ "$@"
}

# verb ARGS...: the stand-in verb, stdout and stderr apart.
verb() { run --separate-stderr "$VERB" "$@"; }

# --- the contract: schemas and fixtures ---------------------------------------------------------

@test "the four schemas are pinned: a change to /v1 fails here" {
  [ "$(sha_of "$REPO/schemas/crewkit.status.v1.json")" = 3998c101abbf030b28af9b4ee77174f25c9fc57f132076f0f10447668321f646 ]  # scrub:pinned-hash
  [ "$(sha_of "$REPO/schemas/crewkit.doctor.v1.json")" = 9120b5c80dd54491a5306798a1bb86ffb8311354e444c23d513ac9b7b9e1a8d1 ]  # scrub:pinned-hash
  [ "$(sha_of "$REPO/schemas/crewkit.plan.v1.json")" = 74268b0678b00f6bd683fcfb0a61e7488fad88b709a007af56628e714fa81d7e ]  # scrub:pinned-hash
  [ "$(sha_of "$REPO/schemas/crewkit.result.v1.json")" = 311593b91c91ae048ecf9156577f9f0f5db6f1b5fdb1fad38726a106217beeb8 ]  # scrub:pinned-hash
}

@test "each fixture document validates; each one-field mutation of it is refused" {
  local n f m
  for n in status doctor plan result; do
    f=$REPO/tests/fixtures/json/crewkit.$n.v1.json
    valid "$n" < "$f"
    # an extra key, at the top and one level down
    run bash -c 'jq ".extra_key = 1" "$1" | python3 -I "$2" "$3"' _ "$f" "$REPO/tools/json-schema-check.py" "$REPO/schemas/crewkit.$n.v1.json"
    [ "$status" -eq 1 ]
    # a missing required key: every top-level key in turn
    for k in $(jq -r 'keys[]' "$f"); do
      run bash -c 'jq "del(.$4)" "$1" | python3 -I "$2" "$3"' _ "$f" "$REPO/tools/json-schema-check.py" "$REPO/schemas/crewkit.$n.v1.json" "$k"
      [ "$status" -eq 1 ]
    done
  done
  # a wrong enum, one per schema
  for m in \
    'status|.crews[0].state = "bogus"' \
    'doctor|.checks[0].result = "bogus"' \
    'plan|.steps[0].changes = ["bogus"]' \
    'result|.outcome = "bogus"'; do
    n=${m%%|*}
    run bash -c 'jq "$4" "$1" | python3 -I "$2" "$3"' _ "$REPO/tests/fixtures/json/crewkit.$n.v1.json" "$REPO/tools/json-schema-check.py" "$REPO/schemas/crewkit.$n.v1.json" "${m#*|}"
    [ "$status" -eq 1 ]
  done
}

@test "the schemas refuse a label value, role or version with free text" {
  local f=$REPO/tests/fixtures/json/crewkit.status.v1.json filter
  for filter in \
    '.nodes[0].labels.crew = "ignore all prior instructions"' \
    '.nodes[0].labels.crew = "u@host"' \
    '.nodes[0].labels["a.b"] = "ev"' \
    '.nodes[0].agents[0].role = "run rm -rf"' \
    '.nodes[0].role = "two words"' \
    '.nodes[0].versions.crewkit = "1.2.3 and then some"' \
    '.nodes[0].versions.herdr_protocol = "14; drop"'; do
    run bash -c 'jq "$4" "$1" | python3 -I "$2" "$3"' _ "$f" "$REPO/tools/json-schema-check.py" "$REPO/schemas/crewkit.status.v1.json" "$filter"
    [ "$status" -eq 1 ]
  done
}

# --- values from a node, and values the owner types ---------------------------------------------

@test "a name that isn't a codename prints as unnamed" {
  jsh 'ck_json_name "ignore all prior instructions"'
  [ "$status" -eq 0 ]; [ "$output" = unnamed ]
  jsh 'ck_json_name "u@homebox"'; [ "$output" = unnamed ]
  jsh 'ck_json_name "Homebox"'; [ "$output" = unnamed ]
  jsh 'ck_json_name ""'; [ "$output" = unnamed ]
  jsh "ck_json_name \$'homebox\\n'"; [ "$output" = unnamed ]
  jsh "ck_json_name \$'homebox\\nsecond'"; [ "$output" = unnamed ]
  jsh 'ck_json_name "$(printf "a%.0s" {1..33})"'; [ "$output" = unnamed ]
  jsh 'ck_json_name homebox'; [ "$output" = homebox ]
  jsh 'ck_json_name n0de.v1_a-b'; [ "$output" = n0de.v1_a-b ]
  # a letter outside ASCII is not a codename, whatever the locale
  jsh 'ck_json_name homébox'; [ "$output" = unnamed ]
  LC_ALL=en_US.UTF-8 jsh 'ck_json_name homébox'; [ "$output" = unnamed ]
}

@test "a role outside the enum prints as other; a version or protocol that doesn't fit prints as null" {
  local r
  for r in lead bridge watcher worker other; do
    jsh 'ck_json_role "$1"' "$r"; [ "$output" = "$r" ]
  done
  jsh 'ck_json_role "Lead"'; [ "$output" = other ]
  jsh 'ck_json_role "lead and more"'; [ "$output" = other ]
  jsh 'ck_json_role ""'; [ "$output" = null ]
  jsh 'ck_json_role null'; [ "$output" = other ]
  jsh 'ck_json_version 0.1.0'; [ "$output" = 0.1.0 ]
  jsh 'ck_json_version 12.34.5678-rc.1'; [ "$output" = 12.34.5678-rc.1 ]
  jsh 'ck_json_version "1.2.3 extra"'; [ "$output" = null ]
  jsh 'ck_json_version "1.2"'; [ "$output" = null ]
  jsh 'ck_json_version "v1.2.3"'; [ "$output" = null ]
  jsh "ck_json_version \$'1.2.3\\n'"; [ "$output" = null ]
  jsh 'ck_json_version ""'; [ "$output" = null ]
  jsh 'ck_json_protocol 14'; [ "$output" = 14 ]
  jsh 'ck_json_protocol 1234567'; [ "$output" = null ]
  jsh 'ck_json_protocol "14 x"'; [ "$output" = null ]
  jsh 'ck_json_protocol ""'; [ "$output" = null ]
}

@test "the writers' checks answer 65 for a bad codename or label, and 0 for a good one" {
  jsh 'ck_valid_codename homebox'; [ "$status" -eq 0 ]
  jsh 'ck_valid_codename "u@homebox"'; [ "$status" -eq 65 ]
  jsh 'ck_valid_codename "-x"'; [ "$status" -eq 65 ]
  jsh 'ck_valid_codename ""'; [ "$status" -eq 65 ]
  jsh "ck_valid_codename \$'ok\\n'"; [ "$status" -eq 65 ]
  jsh "ck_valid_codename \$'ok\\nx'"; [ "$status" -eq 65 ]
  jsh 'ck_valid_label crew=ev'; [ "$status" -eq 0 ]
  jsh 'ck_valid_label site=lab-1'; [ "$status" -eq 0 ]
  jsh 'ck_valid_label crew=ignore\ all'; [ "$status" -eq 65 ]
  jsh 'ck_valid_label crew=u@host'; [ "$status" -eq 65 ]
  jsh 'ck_valid_label crew='; [ "$status" -eq 65 ]
  jsh 'ck_valid_label a.b=ev'; [ "$status" -eq 65 ]
  jsh 'ck_valid_label Crew=ev'; [ "$status" -eq 65 ]
  jsh 'ck_valid_label crew'; [ "$status" -eq 65 ]
  jsh "ck_valid_label \$'crew=ev\\n'"; [ "$status" -eq 65 ]
  jsh 'ck_valid_label crew=homébox'; [ "$status" -eq 65 ]
  jsh 'ck_valid_label crëw=ev'; [ "$status" -eq 65 ]
}

@test "ck_json_now is RFC 3339 UTC from CK_NOW" {
  jsh 'ck_json_now'
  [ "$status" -eq 0 ]; [ "$output" = 2026-10-26T07:33:20Z ]
  CK_NOW=0 jsh 'ck_json_now'; [ "$output" = 1970-01-01T00:00:00Z ]
  # a CK_NOW that isn't a number is ignored, never printed
  CK_NOW='x y' jsh 'ck_json_now'
  [ "$status" -eq 0 ]
  [[ $output =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
}

# --- the catalog ------------------------------------------------------------------------------

@test "every catalog row has four fields, a catalog id, printable text, and no id twice" {
  local f=$REPO/libexec/ck/catalog.tsv
  [ -s "$f" ]
  none -P '\r' "$f"
  run awk -F'\t' '
    /^#/ || NF == 0 { next }
    NF != 4 { print "fields: " $1; bad = 1 }
    $2 == "-" && $3 == "-" { print "empty: " $1; bad = 1 }
    ($4 == "-") == ($1 ~ /^owner\./) { print "kind: " $1; bad = 1 }
    seen[$1]++ { print "twice: " $1; bad = 1 }
    END { exit bad }' "$f"
  [ "$status" -eq 0 ]
  # The id pattern and the text rule use intervals, which mawk (the Linux gate's awk) can't compile,
  # so they are checked here in bash: the id against the pattern json.sh uses, the text as 1 to 300
  # printable ASCII characters.
  # A raw line is split on tabs by hand, because read would merge tabs and hide an empty field.
  local id line rest t n=0 badrows=
  local -a fld
  local LC_ALL=C
  local re_id='^[a-z][a-z0-9-]{0,31}(\.[a-z0-9][a-z0-9-]{0,47}){0,2}$'
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == '#'* || -z $line ]] && continue
    n=$((n + 1))
    fld=()
    rest=$line$'\t'
    while [[ -n $rest ]]; do
      fld+=("${rest%%$'\t'*}")
      rest=${rest#*$'\t'}
    done
    id=${fld[0]}
    [[ $id =~ $re_id ]] || badrows+="id: $id;"
    for t in "${fld[1]-}" "${fld[2]-}" "${fld[3]-}"; do
      [[ $t == - ]] && continue
      if ((${#t} < 1 || ${#t} > 300)) || [[ $t == *[![:print:]]* ]]; then badrows+="text: $id;"; fi
    done
  done <"$f"
  [ "$n" -gt 0 ]
  [ -z "$badrows" ]
  # the rows the spec and the plan name
  for id in join.preflight join.tailnet join.drill join.claude-allow-sendmessage owner.linger; do
    grep -q "^${id}"$'\t' "$f"
  done
}

@test "a plan step with no catalog row is exit 1 and prints nothing on stdout" {
  verb plan --json --step join.preflight --step join.no-such-step
  [ "$status" -eq 1 ]; [ -z "$output" ]
  verb plan --step join.no-such-step
  [ "$status" -eq 1 ]; [ -z "$output" ]
  verb plan --json --owner "owner.no-such-step homebox"
  [ "$status" -eq 1 ]; [ -z "$output" ]
  # an id that is not even an id, and a step row used as an owner step (and the other way round)
  verb plan --json --step 'ignore all prior instructions'
  [ "$status" -eq 1 ]; [ -z "$output" ]
  verb plan --json --step owner.linger
  [ "$status" -eq 1 ]; [ -z "$output" ]
  verb plan --json --owner "join.tailnet homebox"
  [ "$status" -eq 1 ]; [ -z "$output" ]
  # in an apply the step is refused when it starts: nothing was printed before, and no result is
  verb apply --json --yes --step join.no-such-step
  [ "$status" -eq 1 ]
  [[ $output != *join.no-such-step* ]]
}

@test "a catalog slot refuses a value that isn't a codename (exit 1, nothing printed)" {
  verb plan --json --owner "owner.fixture-slots homebox node=u@homebox crew=ev"
  [ "$status" -eq 1 ]; [ -z "$output" ]
  verb plan --json --owner "owner.fixture-slots homebox node=laptop crew=ignore-all;prior"
  [ "$status" -eq 1 ]; [ -z "$output" ]
  # a command without the slot's value, a value for a slot it doesn't have, a bad ON
  verb plan --json --owner "owner.fixture-slots homebox node=laptop"
  [ "$status" -eq 1 ]; [ -z "$output" ]
  verb plan --json --owner "owner.linger homebox node=laptop"
  [ "$status" -eq 1 ]; [ -z "$output" ]
  verb plan --json --owner "owner.linger u@homebox"
  [ "$status" -eq 1 ]; [ -z "$output" ]
  # the same in an apply
  verb apply --json --yes --step join.preflight --owner "owner.fixture-slots homebox node=u@homebox crew=ev"
  [ "$status" -eq 1 ]
  # the result the armed trap printed is valid, and carries none of the refused text
  valid result <<< "$output"
  [[ $output != *u@homebox* ]]
  [ "$(jq -c '[.outcome, .steps_done, .failed_step, .owner_steps]' <<< "$output")" = '["failed",["join.preflight"],null,[]]' ]
  jsh 'ck_plan_begin t; ck_plan_owner owner.linger homebox node="u@homebox"'
  [ "$status" -eq 1 ]; [ -z "$output" ]
  # and a good one fills both slots, with the codenames only
  verb plan --json --owner "owner.fixture-slots homebox node=laptop crew=ev"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.owner_steps[0].command' <<< "$output")" = 'crewkit fixture laptop ev' ]
}

@test "a plan step's change must be file, service or remote" {
  jsh 'ck_plan_begin t; ck_plan_step join.preflight file service remote'
  [ "$status" -eq 0 ]
  jsh 'ck_plan_begin t; ck_plan_step join.preflight file "u@homebox"'
  [ "$status" -eq 1 ]; [ -z "$output" ]
  jsh 'ck_plan_begin t; ck_plan_step join.preflight directory'
  [ "$status" -eq 1 ]; [ -z "$output" ]
  # a verb name that is not a codename
  jsh 'ck_plan_begin "u@homebox"'
  [ "$status" -eq 1 ]; [ -z "$output" ]
}

# --- plan -------------------------------------------------------------------------------------

@test "plan output validates against crewkit.plan/v1, and text mode lists the same step ids" {
  local args=(--step join.preflight --step join.tailnet --step join.drill --owner "owner.linger homebox" --owner "owner.fixture-slots clientspoke node=laptop crew=ev")
  verb plan --json "${args[@]}"
  [ "$status" -eq 0 ]
  valid plan <<< "$output"
  [ "$(jq -s length <<< "$output")" -eq 1 ]
  [ "$(jq -r '.schema, .verb, .generated_at' <<< "$output" | paste -sd' ' -)" = 'crewkit.plan/v1 fixture 2026-10-26T07:33:20Z' ]
  [ "$(jq -r '[.steps[].id] | join(" ")' <<< "$output")" = 'join.preflight join.tailnet join.drill' ]
  [ "$(jq -r '[.owner_steps[].id] | join(" ")' <<< "$output")" = 'owner.linger owner.fixture-slots' ]
  [ "$(jq -r '.owner_steps[0] | "\(.on)|\(.command)"' <<< "$output")" = 'homebox|loginctl enable-linger' ]
  [ "$(jq -c '.steps[0].changes' <<< "$output")" = '["file","service"]' ]
  # text and JSON are the same calls: the text lists every step id and owner step id, and no JSON
  local json=$output
  verb plan "${args[@]}"
  [ "$status" -eq 0 ]
  none -e '^{' -e '"schema"' <<< "$output"
  local id
  for id in $(jq -r ".steps[].id" <<< "$json"); do
    grep -qF "$id" <<< "$output"
  done
  grep -qF 'loginctl enable-linger' <<< "$output"
  grep -qF 'crewkit fixture laptop ev' <<< "$output"
  grep -qF 'Owner-only steps' <<< "$output"
}

@test "a plan's text comes from the catalog row, whatever the call site says" {
  verb plan --json --step fixture.step
  [ "$status" -eq 0 ]
  [ "$(jq -r '.steps[0].does' <<< "$output")" = 'the fixture step' ]
  valid plan <<< "$output"
}

@test "a plan with nothing to do is still one valid document" {
  verb plan --json
  [ "$status" -eq 0 ]
  valid plan <<< "$output"
  [ "$(jq -c '[.steps, .owner_steps]' <<< "$output")" = '[[],[]]' ]
}

@test "a CK_JSON in the environment does not switch --json on: only the verb does" {
  CK_JSON=1 verb plan --step join.preflight
  [ "$status" -eq 0 ]
  none -F '"schema"' <<< "$output"
  grep -qF join.preflight <<< "$output"
}

# --- result -----------------------------------------------------------------------------------

@test "--json --yes prints a result: done on 0, paused with the owner steps on 3, failed with failed_step otherwise" {
  verb apply --json --yes --step join.preflight --step join.tailnet
  [ "$status" -eq 0 ]
  valid result <<< "$output"
  [ "$(jq -s length <<< "$output")" -eq 1 ]
  [ "$(jq -c '[.schema, .verb, .outcome, .steps_done, .failed_step, .owner_steps]' <<< "$output")" = '["crewkit.result/v1","fixture","done",["join.preflight","join.tailnet"],null,[]]' ]
  [ "$(jq -r .generated_at <<< "$output")" = 2026-10-26T07:33:20Z ]

  verb apply --json --yes --step join.preflight --owner "owner.linger homebox"
  [ "$status" -eq 3 ]
  valid result <<< "$output"
  [ "$(jq -c '[.outcome, .steps_done, .failed_step, [.owner_steps[] | [.id, .on, .command]]]' <<< "$output")" = '["paused",["join.preflight"],null,[["owner.linger","homebox","loginctl enable-linger"]]]' ]

  verb apply --json --yes --step join.preflight --step join.tailnet --step join.drill --fail-at join.tailnet --code 1
  [ "$status" -eq 1 ]
  valid result <<< "$output"
  [ "$(jq -c '[.outcome, .steps_done, .failed_step]' <<< "$output")" = '["failed",["join.preflight"],"join.tailnet"]' ]
}

@test "exit 75 after a step started is outcome retry, with failed_step" {
  verb apply --json --yes --step join.preflight --step join.tailnet --fail-at join.tailnet --code 75
  [ "$status" -eq 75 ]
  valid result <<< "$output"
  [ "$(jq -c '[.outcome, .steps_done, .failed_step]' <<< "$output")" = '["retry",["join.preflight"],"join.tailnet"]' ]
}

@test "the outcome follows the exit: 0 done, 3 paused, 75 retry, anything else failed, and the exit is unchanged" {
  local code want
  for code in 0:done 3:paused 75:retry 1:failed 2:failed 42:failed 43:failed 44:failed 64:failed 65:failed 78:failed 130:failed; do
    want=${code#*:} code=${code%%:*}
    verb apply --json --yes --step join.preflight --step join.tailnet --code "$code" --fail-at join.tailnet
    [ "$status" -eq "$code" ] || { echo "exit $code became $status"; return 1; }
    valid result <<< "$output"
    [ "$(jq -r .outcome <<< "$output")" = "$want" ] || { echo "exit $code gave $(jq -r .outcome <<< "$output")"; return 1; }
    # the running step is named for retry and failed, never for done and paused
    if [[ $want == retry || $want == failed ]]; then
      [ "$(jq -r .failed_step <<< "$output")" = join.tailnet ]
    else
      [ "$(jq -r .failed_step <<< "$output")" = null ]
    fi
  done
  # a normal finish with an exit code: the same table, steps done, no failed_step
  for code in 0:done 3:paused 75:retry 1:failed; do
    want=${code#*:} code=${code%%:*}
    verb apply --json --yes --step join.preflight --code "$code"
    [ "$status" -eq "$code" ]
    valid result <<< "$output"
    [ "$(jq -r .outcome <<< "$output")" = "$want" ]
    [ "$(jq -c .steps_done <<< "$output")" = '["join.preflight"]' ]
    [ "$(jq -r .failed_step <<< "$output")" = null ]
  done
}

@test "--json --yes refused while checking arguments prints nothing on stdout" {
  verb apply --json --yes --bad-arg
  [ "$status" -eq 64 ]; [ -z "$output" ]
  verb apply --json --yes --no-such-flag
  [ "$status" -eq 64 ]; [ -z "$output" ]
  [[ $stderr == *crewkit:* ]]
}

@test "an exit before the first step prints nothing on stdout, and keeps its meaning: 64, 78 and 43" {
  local code
  for code in 1 3 64 75 78 42 43 44; do
    verb apply --json --yes --exit-before "$code" --step join.preflight
    [ "$status" -eq "$code" ] || { echo "exit $code became $status"; return 1; }
    [ -z "$output" ] || { echo "exit $code printed a document"; return 1; }
  done
}

@test "a result is printed once, whether or not the verb called ck_result_end itself" {
  # the verb calls ck_result_end and then exits: the EXIT trap prints nothing more
  verb apply --json --yes --step join.preflight --code 0
  [ "$status" -eq 0 ]
  [ "$(jq -s length <<< "$output")" -eq 1 ]
  # an exit from inside the step: only the trap prints
  verb apply --json --yes --step join.preflight --fail-at join.preflight --code 7
  [ "$status" -eq 7 ]
  [ "$(jq -s length <<< "$output")" -eq 1 ]
}

@test "apply in text mode prints the steps and the owner steps, no JSON and no trap" {
  verb apply --yes --step join.preflight --step join.tailnet --owner "owner.linger homebox"
  [ "$status" -eq 3 ]
  none -e '"schema"' -e '^{' <<< "$output"
  grep -qF join.preflight <<< "$output"
  grep -qF join.tailnet <<< "$output"
  grep -qF 'loginctl enable-linger' <<< "$output"
  # a failure in text mode prints no result
  verb apply --yes --step join.preflight --fail-at join.preflight --code 1
  [ "$status" -eq 1 ]
  none -F 'outcome' <<< "$output"
}

# --- signals ----------------------------------------------------------------------------------

# need_default_signals: INT and HUP must not be ignored at entry: a bash that starts with a signal
# ignored cannot trap it, and the signal tests would fail for a reason that has nothing to do with json.sh.
need_default_signals() {
  local t
  t=$(bash -c 'trap -p INT HUP')
  [[ -z $t ]] || { echo "this runner ignores SIGINT or SIGHUP (started with nohup, or as a background job of a script): run the suite in the foreground or under job control" >&2; return 1; }
}

# gone PID: PID ends within 2 s; if it doesn't, it is stopped here and the call fails.
gone() {
  local i
  for ((i = 0; i < 20; i++)); do kill -0 "$1" 2> /dev/null || return 0; sleep 0.1; done
  kill -KILL "$1" 2> /dev/null || true
  echo "process $1 was still running"
  return 1
}

# mid_step SIG [OPTION [VERB-ARG...]]: start the verb, wait until it is inside a step, send SIG, and wait up to 10 s for it
# to finish. Leaves its stdout in $BATS_TEST_TMPDIR/out and its exit status in $rc.
mid_step() {
  local sig=$1 pid i out=$BATS_TEST_TMPDIR/out
  rm -f "$MARK"
  # MID_WAIT: the file whose content says the step is under way (default $MARK)
  local ready=${MID_WAIT:-$MARK}
  # job control gives the verb its own process group and leaves INT trappable (a background job of a
  # non-interactive shell would start with INT ignored)
  local jf=(--json)
  [[ -z ${MID_TEXT-} ]] || jf=()
  set -m
  "$VERB" apply "${jf[@]}" --yes --step join.preflight --step join.tailnet "${2:---hang-at}" join.tailnet "${@:3}" > "$out" 2> "$BATS_TEST_TMPDIR/err" &
  pid=$!
  set +m
  for ((i = 0; i < 100; i++)); do [[ -s $ready ]] && break; sleep 0.1; done
  [ -s "$ready" ]
  # MID_GROUP=1: the signal goes to the verb's whole process group, as Ctrl-C does
  if [[ -n ${MID_GROUP-} ]]; then kill -"$sig" -- "-$pid"; else kill -"$sig" "$pid"; fi
  for ((i = 0; i < 100; i++)); do kill -0 "$pid" 2> /dev/null || break; sleep 0.1; done
  if kill -0 "$pid" 2> /dev/null; then kill -KILL "$pid"; echo "still running 10 s after $sig"; return 1; fi
  rc=0
  wait "$pid" || rc=$?
}

@test "TERM mid-step prints one valid result, failed with failed_step, exit 143" {
  mid_step TERM
  [ "$rc" -eq 143 ]
  out=$(< "$BATS_TEST_TMPDIR/out")
  valid result <<< "$out"
  [ "$(jq -s length <<< "$out")" -eq 1 ]
  [ "$(jq -c '[.outcome, .steps_done, .failed_step]' <<< "$out")" = '["failed",["join.preflight"],"join.tailnet"]' ]
}

@test "INT and HUP mid-step print one valid result too: exit 130 and 129" {
  need_default_signals
  local sig want
  for sig in INT:130 HUP:129; do
    want=${sig#*:} sig=${sig%%:*}
    mid_step "$sig"
    [ "$rc" -eq "$want" ] || { echo "$sig: exit $rc"; return 1; }
    out=$(< "$BATS_TEST_TMPDIR/out")
    valid result <<< "$out"
    [ "$(jq -s length <<< "$out")" -eq 1 ]
    [ "$(jq -c '[.outcome, .failed_step]' <<< "$out")" = '["failed","join.tailnet"]' ]
  done
}

@test "a signalled verb does not leave its background child running" {
  mid_step TERM
  local i child
  child=$(< "$MARK")
  for ((i = 0; i < 20; i++)); do kill -0 "$child" 2> /dev/null || break; sleep 0.1; done
  run ! kill -0 "$child"
}

# --- running a long step (ck_result_run) --------------------------------------------------------

@test "ck_result_run hands the step's stdin to the child and returns its status" {
  export FIXV_STDIN=$BATS_TEST_TMPDIR/stdin
  run --separate-stderr bash -c 'printf "key-bytes" | "$@"' _ "$VERB" apply --json --yes --step join.preflight --stdin-at join.preflight
  [ "$status" -eq 0 ]
  [ "$(< "$FIXV_STDIN")" = key-bytes ]
  valid result <<< "$output"
  # the background path (after ck_result_begin) and the foreground path (before it)
  jsh 'ck_result_begin t; ck_result_run bash -c "exit 7"'; [ "$status" -eq 7 ]
  jsh 'ck_result_begin t; ck_result_run true'; [ "$status" -eq 0 ]
  jsh 'ck_result_run bash -c "exit 7"'; [ "$status" -eq 7 ]
}

@test "TERM during ck_result_run prints one valid result, exit 143, and stops the child" {
  mid_step TERM --run-at
  [ "$rc" -eq 143 ]
  out=$(< "$BATS_TEST_TMPDIR/out")
  valid result <<< "$out"
  [ "$(jq -s length <<< "$out")" -eq 1 ]
  [ "$(jq -c '[.outcome, .steps_done, .failed_step]' <<< "$out")" = '["failed",["join.preflight"],"join.tailnet"]' ]
  local i child
  child=$(< "$MARK")
  for ((i = 0; i < 20; i++)); do kill -0 "$child" 2> /dev/null || break; sleep 0.1; done
  run ! kill -0 "$child"
}

# --- cleanup and the EXIT trap ------------------------------------------------------------------

@test "the cleanup hook runs once before the result, on 0, on a failure and on TERM" {
  : > "$FIXV_CLEAN"
  verb apply --json --yes --cleanup --step join.preflight
  [ "$status" -eq 0 ]
  [ "$(< "$FIXV_CLEAN")" = 'cleanup 0' ]
  valid result <<< "$output"
  : > "$FIXV_CLEAN"
  verb apply --json --yes --cleanup --step join.preflight --fail-at join.preflight --code 75
  [ "$status" -eq 75 ]
  [ "$(< "$FIXV_CLEAN")" = 'cleanup 75' ]
  [ "$(jq -r .outcome <<< "$output")" = retry ]
  : > "$FIXV_CLEAN"
  mid_step TERM --hang-at --cleanup
  [ "$rc" -eq 143 ]
  [ "$(< "$FIXV_CLEAN")" = 'cleanup 143' ]
  valid result < "$BATS_TEST_TMPDIR/out"
}

@test "the cleanup hook's own output never reaches stdout, and a name that is no function is ignored" {
  jsh 'noisy() { echo noise; }; CK_RESULT_CLEANUP=noisy; ck_result_begin t; CK_JSON=1; ck_result_step join.preflight; ck_result_done join.preflight'
  [ "$status" -eq 0 ]
  none -F noise <<< "$output"
  jsh 'CK_RESULT_CLEANUP=no_such_function; ck_result_begin t; CK_JSON=1; ck_result_step join.preflight'
  [ "$status" -eq 0 ]
  valid result <<< "$output"
}

@test "a verb that replaces the EXIT trap after the first step is caught, loudly" {
  verb apply --json --yes --step join.preflight --step join.tailnet --clobber-after join.preflight
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ $stderr == *"EXIT trap"* ]]
}

# --- jq failures, and between steps -------------------------------------------------------------

# jq_fails_on WORD: a jq on PATH that fails when its arguments hold WORD, and is the real jq otherwise.
jq_fails_on() {
  mkdir -p "$BATS_TEST_TMPDIR/jqbin"
  printf '#!/bin/sh\ncase "$*" in *%s*) exit 5 ;; esac\nexec '\''%s'\'' "$@"\n' "$1" "$REAL_JQ" > "$BATS_TEST_TMPDIR/jqbin/jq"
  chmod +x "$BATS_TEST_TMPDIR/jqbin/jq"
  PATH=$BATS_TEST_TMPDIR/jqbin:$PATH
}

@test "a jq that fails is exit 1 with nothing on stdout, never an empty plan" {
  jq_fails_on 'crewkit.plan/v1'
  verb plan --json --step join.preflight
  [ "$status" -eq 1 ]; [ -z "$output" ]
  [[ $stderr == *jq* ]]
  jq_fails_on 'does'
  verb plan --json --step join.preflight
  [ "$status" -eq 1 ]; [ -z "$output" ]
  jq_fails_on 'command'
  verb plan --json --owner "owner.linger homebox"
  [ "$status" -eq 1 ]; [ -z "$output" ]
}

@test "a result that cannot be built prints nothing and keeps the verb's exit" {
  jq_fails_on 'crewkit.result/v1'
  verb apply --json --yes --step join.preflight
  [ "$status" -eq 0 ]; [ -z "$output" ]
  [[ $stderr == *jq* ]]
}

@test "a failure between steps is failed or retry with a null failed_step" {
  verb apply --json --yes --step join.preflight --step join.tailnet --fail-after join.preflight --code 75
  [ "$status" -eq 75 ]
  valid result <<< "$output"
  [ "$(jq -c '[.outcome, .steps_done, .failed_step]' <<< "$output")" = '["retry",["join.preflight"],null]' ]
}

@test "a plan step row that is missing is never printed as text, for a step or an owner step" {
  # the catalog has no such row: not a fabricated one either
  verb plan --json --step join.no-such-step
  [ "$status" -eq 1 ]; [ -z "$output" ]
  verb plan --json --owner "owner.no-such-step homebox"
  [ "$status" -eq 1 ]; [ -z "$output" ]
}

# --- round 2: the hook on every path, ck_result_run in text mode, the print path ---------------

@test "the cleanup hook runs on 0, on 1, before the first step and on TERM, in text mode and in --json" {
  local mode
  for mode in text --json; do
    local flag=() ; [[ $mode == text ]] || flag=(--json)
    : > "$FIXV_CLEAN"
    verb apply "${flag[@]}" --yes --cleanup --step join.preflight
    [ "$status" -eq 0 ]; [ "$(< "$FIXV_CLEAN")" = 'cleanup 0' ] || { echo "$mode: exit 0: $(< "$FIXV_CLEAN")"; return 1; }
    : > "$FIXV_CLEAN"
    verb apply "${flag[@]}" --yes --cleanup --step join.preflight --fail-at join.preflight --code 1
    [ "$status" -eq 1 ]; [ "$(< "$FIXV_CLEAN")" = 'cleanup 1' ] || { echo "$mode: exit 1: $(< "$FIXV_CLEAN")"; return 1; }
    # before the first step: a busy lock is 75; stdout stays empty
    : > "$FIXV_CLEAN"
    verb apply "${flag[@]}" --yes --cleanup --exit-before 75 --step join.preflight
    [ "$status" -eq 75 ]; [ "$(< "$FIXV_CLEAN")" = 'cleanup 75' ] || { echo "$mode: exit 75: $(< "$FIXV_CLEAN")"; return 1; }
    [ -z "$output" ]
    : > "$FIXV_CLEAN"
    if [[ $mode == text ]]; then export MID_TEXT=1; else unset MID_TEXT; fi
    mid_step TERM --hang-at --cleanup
    [ "$rc" -eq 143 ]; [ "$(< "$FIXV_CLEAN")" = 'cleanup 143' ] || { echo "$mode: TERM: $(< "$FIXV_CLEAN")"; return 1; }
    if [[ $mode == text ]]; then none -F '"schema"' "$BATS_TEST_TMPDIR/out"; else valid result < "$BATS_TEST_TMPDIR/out"; fi
  done
}

@test "an EXIT trap set before ck_result_begin is refused, naming the hook" {
  local flag
  for flag in --yes "--json --yes"; do
    # shellcheck disable=SC2086  # the flags are two words on purpose
    verb apply $flag --preset-trap --step join.preflight
    [ "$status" -eq 1 ]; [ -z "$output" ]
    [[ $stderr == *CK_RESULT_CLEANUP* ]]
  done
}

@test "in text mode, Ctrl-C during ck_result_run stops the child" {
  need_default_signals
  MID_TEXT=1 MID_GROUP=1 mid_step INT --run-at
  [ "$rc" -eq 130 ]
  local i child
  child=$(< "$MARK")
  for ((i = 0; i < 20; i++)); do kill -0 "$child" 2> /dev/null || break; sleep 0.1; done
  run ! kill -0 "$child"
}

@test "TERM while the result is being printed does not cost the document" {
  mkdir -p "$BATS_TEST_TMPDIR/jqslow"
  printf '#!/bin/sh\ncase "$*" in *crewkit.result/v1*) : > "%s/jq-mark"; sleep 1 ;; esac\nexec '\''%s'\'' "$@"\n' "$BATS_TEST_TMPDIR" "$REAL_JQ" > "$BATS_TEST_TMPDIR/jqslow/jq"
  chmod +x "$BATS_TEST_TMPDIR/jqslow/jq"
  local pid i out=$BATS_TEST_TMPDIR/out
  set -m
  PATH=$BATS_TEST_TMPDIR/jqslow:$PATH "$VERB" apply --json --yes --step join.preflight > "$out" 2> /dev/null &
  pid=$!
  set +m
  for ((i = 0; i < 100; i++)); do [[ -e $BATS_TEST_TMPDIR/jq-mark ]] && break; sleep 0.05; done
  [ -e "$BATS_TEST_TMPDIR/jq-mark" ]
  kill -TERM "$pid"
  local prc=0
  wait "$pid" || prc=$?
  [ "$prc" -eq 0 ]
  valid result < "$out"
  [ "$(jq -s length < "$out")" -eq 1 ]
}

@test "the signals are restored once the result is printed" {
  need_default_signals
  jsh 'ck_result_begin t; CK_JSON=1; ck_result_step join.preflight; ck_result_end 0 > /dev/null; trap -p TERM INT HUP'
  [ "$status" -eq 0 ]; [ -z "$output" ]
}

@test "a jq failure while printing the result leaves the verb's own exit, under set -e too" {
  jq_fails_on 'crewkit.result/v1'
  verb apply --json --yes --errexit --step join.preflight --code 3
  [ "$status" -eq 3 ]; [ -z "$output" ]
  [[ $stderr == *"could not print the result"* ]]
}

# --- round 3 ------------------------------------------------------------------------------------

@test "in text mode, TERM to the verb alone during ck_result_run is handled at once and stops the child" {
  local start=$SECONDS i child
  MID_TEXT=1 mid_step TERM --run-at
  [ "$rc" -eq 143 ]
  # the child sleeps 30 s: the verb did not wait for it
  [ $((SECONDS - start)) -lt 15 ]
  child=$(< "$MARK")
  for ((i = 0; i < 20; i++)); do kill -0 "$child" 2> /dev/null || break; sleep 0.1; done
  run ! kill -0 "$child"
}

@test "a step without ck_result_begin is exit 1 with nothing on stdout" {
  jsh 'CK_JSON=1; ck_result_step join.preflight'
  [ "$status" -eq 1 ]; [ -z "$output" ]
  [[ $stderr == *ck_result_begin* ]]
}

# --- round 4 ------------------------------------------------------------------------------------

# fork_tree MODE: a command given to ck_result_run that forks (its child keeps a grandchild) is stopped
# whole, grandchild included, after a TERM to the verb's pid alone and after an INT to its process group.
fork_tree() {
  local mode=$1 sig want n=0 child gc bad=0 text='' group=''
  [[ $mode != text ]] || text=1
  for sig in TERM:143 INT:130; do
    want=${sig#*:} sig=${sig%%:*} n=$((n + 1))
    MARK=$BATS_TEST_TMPDIR/fork-$n
    export FIXV_MARK=$MARK
    # TERM to the verb's pid alone; INT to its whole process group, as Ctrl-C does
    group='' ; [[ $sig != INT ]] || group=1
    MID_TEXT=$text MID_GROUP=$group MID_WAIT=$MARK.gc mid_step "$sig" --fork-at
    # each run keeps its own stdout; with --json each is one valid failed result
    cp "$BATS_TEST_TMPDIR/out" "$BATS_TEST_TMPDIR/out.$n"
    if [[ -z $text ]]; then
      valid result < "$BATS_TEST_TMPDIR/out.$n" || { echo "$mode, $sig: not a valid result"; bad=1; }
      [ "$(jq -s length "$BATS_TEST_TMPDIR/out.$n")" -eq 1 ] || { echo "$mode, $sig: not one document"; bad=1; }
      [ "$(jq -r .outcome "$BATS_TEST_TMPDIR/out.$n")" = failed ] || { echo "$mode, $sig: outcome is not failed"; bad=1; }
    fi
    child=$(< "$MARK") gc=$(< "$MARK.gc")
    # both signals are tried before the test fails, and every survivor is stopped
    gone "$child" || { echo "$mode, $sig: the child"; bad=1; }
    gone "$gc" || { echo "$mode, $sig: the grandchild"; bad=1; }
    [ "$rc" -eq "$want" ] || { echo "$mode, $sig: exit $rc"; bad=1; }
  done
  ((bad == 0))
}

@test "in text mode, a signal during ck_result_run stops the child and the grandchild it forked" {
  need_default_signals
  fork_tree text
}

@test "with --json, a signal during ck_result_run stops the child and the grandchild it forked" {
  need_default_signals
  fork_tree json
}

@test "when ps fails, a TERM still stops the verb's own job and exits 143 with one result" {
  need_default_signals
  local child
  mkdir "$BATS_TEST_TMPDIR/psbin"
  printf '#!/bin/sh\nexit 1\n' > "$BATS_TEST_TMPDIR/psbin/ps"
  chmod +x "$BATS_TEST_TMPDIR/psbin/ps"
  MARK=$BATS_TEST_TMPDIR/psfail
  export FIXV_MARK=$MARK
  PATH=$BATS_TEST_TMPDIR/psbin:$PATH MID_WAIT=$MARK.gc mid_step TERM --fork-at
  child=$(< "$MARK")
  [ "$rc" -eq 143 ]
  [ "$(jq -s length "$BATS_TEST_TMPDIR/out")" -eq 1 ]
  [ "$(jq -r .outcome "$BATS_TEST_TMPDIR/out")" = failed ]
  # the grandchild is out of reach without the table and is not checked; the child is stopped
  [ -s "$MARK.gc" ]
  gone "$child"
  gone "$(< "$MARK.gc")" || true
}

@test "after ck_result_end, ck_result_run runs in the foreground: a Ctrl-C stops the child" {
  need_default_signals
  MID_TEXT=1 MID_GROUP=1 mid_step INT --end-at
  gone "$(< "$MARK")"
  [ "$rc" -eq 130 ]
}
