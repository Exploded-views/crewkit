#!/usr/bin/env bats
# tools/status-brief.py: renders one status page from crew files, redacts every rendered string
# against the denylist and the containment list, and fails closed (exit 2, no output file at all)
# when it cannot be sure of the redaction. Each test builds its own copy of the fixtures.

setup() {
  REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  TOOL="$REPO/tools/status-brief.py"
  FIX="$REPO/tests/fixtures/status-brief"
  T="$BATS_TEST_TMPDIR/w"
  mkdir -p "$T/out"
  cp -R "$FIX/." "$T/"
  NOW="2026-11-28T18:10:00Z"
  OUT="$T/out/brief.html"
  CFG="$T/config.json"
}

teardown() {
  # a test may have chmod'd a file to 000; make the tree removable again
  chmod -R u+rwX "$BATS_TEST_TMPDIR" 2>/dev/null || true
}

# build: run the tool on the test config with the fixed time.
build() { run python3 "$TOOL" "$CFG" "$NOW"; }

# page: the rendered page, in $PAGE.
page() { PAGE=$(cat "$OUT"); }

# cfg_set KEY JSON: set one config key to a JSON value. cfg_del KEY: remove a key.
cfg_set() {
  python3 -I -c 'import json,sys; p,k,v=sys.argv[1:4]; c=json.load(open(p)); c[k]=json.loads(v); json.dump(c,open(p,"w"))' "$CFG" "$1" "$2"
}
cfg_del() {
  python3 -I -c 'import json,sys; p,k=sys.argv[1:3]; c=json.load(open(p)); del c[k]; json.dump(c,open(p,"w"))' "$CFG" "$1"
}

# out_empty: the output directory holds nothing at all (no output, no temp file).
out_empty() { [ -z "$(ls -A "$T/out")" ]; }

# refused KEY: the run just made was refused: exit 2, the message starts with the tool name and
# names KEY, it carries no deny term (no file contents), and nothing was written.
refused() {
  [ "$status" -eq 2 ]
  [[ $output == "status-brief: "* ]] || { echo "message: $output"; return 1; }
  [[ $output == *"$1"* ]] || { echo "message does not name $1: $output"; return 1; }
  [[ $output != *zephyrcorp* ]]
  [[ $output != *quasarlabs* ]]
  out_empty
}

# one_field FIELD VALUE: overwrite the fixture data so that FIELD holds VALUE and every other field
# holds a bland word; the config is left as is.
one_field() {
  python3 -I - "$T" "$1" "$2" <<'PY'
import json, sys
t, f, v = sys.argv[1:4]
d = dict(notes="bn", urgent="bu", rest="br", ip="bp", ia="ba", ih="bh",
         pp="bq", ps="bs", pn="bw", act="bact", title="Bt")
d[f] = v
open(t + "/notes.md", "w").write("- %s\n" % d["notes"])
open(t + "/queue.md", "w").write("- [urgent] %s\n- %s\n" % (d["urgent"], d["rest"]))
json.dump({"rows": [{"item": "i", "project": d["ip"], "status": "needs you",
                     "ask": d["ia"], "how": d["ih"]}]}, open(t + "/items.json", "w"))
json.dump({"rows": [{"project": d["pp"], "status": d["ps"], "now": d["pn"]}]},
          open(t + "/projects.json", "w"))
open(t + "/outbox-alpha.log", "w").write("info %s\n" % d["act"])
open(t + "/outbox-beta.log", "w").write("info beta\n")
c = json.load(open(t + "/config.json"))
c["title"] = d["title"]
json.dump(c, open(t + "/config.json", "w"))
PY
}

FIELDS="notes urgent rest ip ia ih pp ps pn act title"

# fragment FIELD TEXT: the rendered markup that must appear for FIELD holding TEXT.
fragment() {
  case $1 in
    notes | urgent | rest | act) printf '<li>%s</li>' "$2" ;;
    ip) printf '<li><b>%s</b>' "$2" ;;
    ia) printf '</b> · %s' "$2" ;;
    ih) printf '<code>%s</code></li>' "$2" ;;
    pp) printf '<td>%s</td>' "$2" ;;
    ps) printf '>%s</td>' "$2" ;;
    pn) printf '<td>%s</td>' "$2" ;;
    title) printf '<title>%s</title>' "$2" ;;
  esac
}

# act lines are "info TEXT", so the rendered line carries the prefix.
shown() { if [ "$1" = act ]; then printf 'info %s' "$2"; else printf '%s' "$2"; fi; }

@test "the page has every section, in order, and the configured title" {
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<title>[redacted] Status Brief</title>"* ]]
  [[ $PAGE == *"<h1>[redacted] Status Brief</h1>"* ]]
  local h pos last=-1
  for h in "Since the last update" "Urgent" "Waiting on owner" "Needs you" "Projects" "Recent activity"; do
    [[ $PAGE == *"<h2>$h"* ]] || { echo "no section: $h"; return 1; }
    pos=${PAGE%%"<h2>$h"*}
    [ "${#pos}" -gt "$last" ] || { echo "out of order: $h"; return 1; }
    last=${#pos}
  done
}

@test "notes are the dash bullets only" {
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>alpha closed the [redacted] intake</li>"* ]]
  [[ $PAGE == *"<li>beta reviewed the [redacted] draft</li>"* ]]
  [[ $PAGE != *"not a bullet line"* ]]
}

@test "the queue splits: the urgent line is stripped of its tag, the rest wait on the owner" {
  build
  [ "$status" -eq 0 ]
  page
  local urgent=${PAGE#*"<h2>Urgent"}
  urgent=${urgent%%"<h2>Waiting on owner"*}
  local waiting=${PAGE#*"<h2>Waiting on owner"}
  waiting=${waiting%%"</section>"*}
  [[ $urgent == *"<li>approve the [redacted] release today</li>"* ]]
  [[ $urgent != *"weekly summary"* ]]
  [[ $waiting == *"<li>sign off the [redacted] invoice when convenient</li>"* ]]
  [[ $waiting == *"<li>review the weekly summary</li>"* ]]
  [[ $waiting != *"release today"* ]]
  [[ $PAGE != *"[urgent]"* ]]
}

@test "only items with status needs you are listed, with ask or next and the how as code" {
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li><b>alpha-[redacted]</b> · approve the [redacted] plan<code>crewkit go [redacted]</code></li>"* ]]
  [[ $PAGE == *"<li><b>beta-site</b> · review the [redacted] draft</li>"* ]]
  [[ $PAGE != *"hidden-moving"* ]]
  [[ $PAGE != *"hidden-done"* ]]
  [[ $PAGE != *"should not appear"* ]]
}

@test "the projects table has one row per project" {
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<tr><td>alpha-[redacted]</td>"*"needs you</td><td>[redacted] migration</td></tr>"* ]]
  [[ $PAGE == *"<tr><td>beta-site</td>"*">moving</td><td>[redacted] review</td></tr>"* ]]
}

@test "activity is the last lines of each file that match the line pattern, file by file" {
  build
  [ "$status" -eq 0 ]
  page
  # alpha has five matching lines and a limit of 3: the first two and the chatter are dropped
  [[ $PAGE != *"alpha one"* ]]
  [[ $PAGE != *"alpha two"* ]]
  [[ $PAGE != *"chatter"* ]]
  [[ $PAGE == *"<li>done alpha three [redacted] handoff</li>"* ]]
  [[ $PAGE == *"<li>blocked alpha four</li>"* ]]
  [[ $PAGE == *"<li>alpha-7@ ring five</li>"* ]]
  [[ $PAGE == *"<li>info beta one</li>"* ]]
  [[ $PAGE == *"<li>info beta two [redacted] check</li>"* ]]
}

@test "activity_lines limits the lines taken from each file" {
  cfg_set activity_lines 1
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>alpha-7@ ring five</li>"* ]]
  [[ $PAGE != *"alpha four"* ]]
  [[ $PAGE == *"<li>info beta two [redacted] check</li>"* ]]
  [[ $PAGE != *"beta one"* ]]
}

@test "no deny term from either source survives anywhere in the page" {
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"[redacted]"* ]]
  shopt -s nocasematch
  [[ $PAGE != *zephyrcorp* ]]
  [[ $PAGE != *quasarlabs* ]]
}

@test "a denylist term and a containment term are redacted in each field, in any letter case" {
  local f term
  for f in $FIELDS; do
    for term in zephyrcorp ZephyrCorp quasarlabs QUASARLABS; do
      one_field "$f" "x $term y"
      build
      [ "$status" -eq 0 ] || { echo "$f $term: exit $status"; return 1; }
      page
      local want
      want=$(fragment "$f" "$(shown "$f" "x [redacted] y")")
      [[ $PAGE == *"$want"* ]] || { echo "$f $term: missing $want"; return 1; }
      shopt -s nocasematch
      [[ $PAGE != *"$term"* ]] || { echo "$f $term: term survived"; return 1; }
      shopt -u nocasematch
    done
  done
}

@test "the class suffix on a denylist line is not part of the pattern, and comments are not patterns" {
  printf '# a comment mentioning bystander\nzephyrcorp #class=G\n' > "$T/deny-terms.txt"
  one_field notes "x bystander y class=G z"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x bystander y class=G z</li>"* ]]
  # the whole comment line is in the text: taken as a pattern it would match and redact it
  one_field notes "x # a comment mentioning bystander y"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x # a comment mentioning bystander y</li>"* ]]
  [[ $PAGE != *"<li>x [redacted] y</li>"* ]]
  # and the class suffix is cut off the pattern: the term still redacts
  one_field notes "x zephyrcorp y"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x [redacted] y</li>"* ]]
}

@test "html metacharacters are escaped in each field" {
  local f raw esc want
  raw='x<u>&"y'
  esc='x&lt;u&gt;&amp;&quot;y'
  for f in $FIELDS; do
    one_field "$f" "$raw"
    build
    [ "$status" -eq 0 ] || { echo "$f: exit $status"; return 1; }
    page
    want=$(fragment "$f" "$(shown "$f" "$esc")")
    [[ $PAGE == *"$want"* ]] || { echo "$f: missing $want"; return 1; }
    [[ $PAGE != *"<u>"* ]] || { echo "$f: raw tag in page"; return 1; }
  done
}

@test "a term that is redacted and one that needs escaping in the same string both hold" {
  one_field notes 'zephyrcorp <u> & "q"'
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>[redacted] &lt;u&gt; &amp; &quot;q&quot;</li>"* ]]
}

@test "the header shows the update time in the config zone and the next update at the set minute" {
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"Updated Sat Nov 28 10:10 AM PST (18:10Z) · next update by 11:35 AM PST (19:35Z)"* ]]
}

@test "a different offset, label and minute change the header" {
  cfg_set tz_offset_hours 5.5
  cfg_set tz_label '"IST"'
  cfg_set next_update_minute 5
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"Updated Sat Nov 28 11:40 PM IST (18:10Z) · next update by 12:35 AM IST (19:05Z)"* ]]
}

@test "without a time argument the tool still builds, and the header has its shape" {
  run python3 "$TOOL" "$CFG"
  [ "$status" -eq 0 ]
  page
  local re='Updated [A-Z][a-z]{2} [A-Z][a-z]{2} [0-9]{1,2} [0-9]{1,2}:[0-9]{2} (AM|PM) PST \([0-9]{2}:[0-9]{2}Z\) · next update by [0-9]{1,2}:[0-9]{2} (AM|PM) PST \([0-9]{2}:35Z\)'
  [[ $PAGE =~ $re ]]
}

@test "two outputs are both written with identical content, and nothing else is left behind" {
  mkdir -p "$T/out2"
  cfg_set outputs '["out/brief.html", "out2/copy.html"]'
  build
  [ "$status" -eq 0 ]
  [ -f "$OUT" ]
  [ -f "$T/out2/copy.html" ]
  cmp "$OUT" "$T/out2/copy.html"
  [ "$(ls -A "$T/out")" = "brief.html" ]
  [ "$(ls -A "$T/out2")" = "copy.html" ]
}

@test "a success leaves no temp file beside the output" {
  build
  [ "$status" -eq 0 ]
  [ "$(ls -A "$T/out")" = "brief.html" ]
}

@test "relative paths resolve against the config directory, not the working directory" {
  cd /
  run python3 "$TOOL" "$CFG" "$NOW"
  [ "$status" -eq 0 ]
  [ -f "$OUT" ]
}

@test "an absent optional source renders a None. item" {
  local k
  for k in notes queue items projects; do
    cp -R "$FIX/." "$T/"
    cfg_set "$k" '"does-not-exist"'
    rm -f "$OUT"
    build
    [ "$status" -eq 0 ] || { echo "$k: exit $status"; return 1; }
    page
    [[ $PAGE == *"<li class=none>None.</li>"* ]] || { echo "$k: no None."; return 1; }
  done
}

@test "an absent activity file renders None. when no listed file exists" {
  cfg_set activity '["no-such-a.md", "no-such-b.md"]'
  build
  [ "$status" -eq 0 ]
  page
  local act=${PAGE#*"<h2>Recent activity"}
  [[ $act == *"<li class=none>None.</li>"* ]]
}

@test "a missing denylist is refused and nothing is written" {
  rm "$T/deny-terms.txt"
  build
  refused denylist
}

@test "an unreadable denylist is refused and nothing is written" {
  chmod 000 "$T/deny-terms.txt"
  [ ! -r "$T/deny-terms.txt" ] || skip "this user reads files regardless of mode"
  build
  refused denylist
}

@test "an empty denylist is refused and nothing is written" {
  : > "$T/deny-terms.txt"
  build
  refused denylist
}

@test "a denylist of only comments and blanks is refused and nothing is written" {
  printf '# only a comment\n\n   \n' > "$T/deny-terms.txt"
  build
  refused denylist
}

@test "a missing containment_dir is refused and nothing is written" {
  rm -r "$T/containment"
  build
  refused containment_dir
}

@test "an unreadable containment_dir is refused and nothing is written" {
  chmod 000 "$T/containment"
  [ ! -r "$T/containment" ] || skip "this user reads directories regardless of mode"
  build
  refused containment_dir
}

@test "a refusal leaves a pre-existing output untouched" {
  printf 'OLD PAGE\n' > "$OUT"
  rm "$T/deny-terms.txt"
  build
  [ "$status" -eq 2 ]
  [[ $output == "status-brief: "*denylist* ]]
  [ "$(cat "$OUT")" = "OLD PAGE" ]
  [ "$(ls -A "$T/out")" = "brief.html" ]
}

@test "a refusal with two outputs writes neither, and leaves a pre-existing one alone" {
  mkdir -p "$T/out2"
  cfg_set outputs '["out/brief.html", "out2/copy.html"]'
  printf 'OLD COPY\n' > "$T/out2/copy.html"
  : > "$T/deny-terms.txt"
  build
  [ "$status" -eq 2 ]
  [[ $output == "status-brief: "*denylist* ]]
  out_empty
  [ "$(cat "$T/out2/copy.html")" = "OLD COPY" ]
  [ "$(ls -A "$T/out2")" = "copy.html" ]
}

@test "a missing config key is refused, naming the key" {
  local k
  for k in title tz_offset_hours tz_label next_update_minute notes queue items projects activity activity_lines denylist containment_dir outputs; do
    cp "$FIX/config.json" "$CFG"
    cfg_del "$k"
    build
    refused "$k" || { echo "key: $k"; return 1; }
  done
}

@test "a key of the wrong type is refused, naming the key" {
  local pair k v
  for pair in 'title:5' 'tz_offset_hours:"x"' 'tz_label:7' 'next_update_minute:"35"' 'notes:3' \
    'activity:"outbox-alpha.log"' 'activity_lines:"3"' 'denylist:["a"]' 'containment_dir:1' 'outputs:"out/brief.html"' \
    'queue:3' 'items:["a"]' 'projects:{}'; do
    k=${pair%%:*}
    v=${pair#*:}
    cp "$FIX/config.json" "$CFG"
    cfg_set "$k" "$v"
    build
    refused "$k" || { echo "key: $k"; return 1; }
  done
}

@test "a next_update_minute outside 0 to 59 is refused" {
  cfg_set next_update_minute 60
  build
  refused next_update_minute
}

@test "an output list with a non-string entry is refused" {
  cfg_set outputs '["out/brief.html", 3]'
  build
  refused outputs
}

@test "an items file that is not valid JSON is refused, without its contents" {
  printf 'not json zephyrcorp\n' > "$T/items.json"
  build
  refused items
}

@test "an unreadable items file is refused and nothing is written" {
  chmod 000 "$T/items.json"
  [ ! -r "$T/items.json" ] || skip "this user reads files regardless of mode"
  build
  refused items
}

@test "a config that is not JSON is refused" {
  printf 'zephyrcorp not json\n' > "$CFG"
  build
  [ "$status" -eq 2 ]
  [[ $output == "status-brief: "* ]]
  [[ $output != *zephyrcorp* ]]
  out_empty
}

@test "a missing config file is refused" {
  rm "$CFG"
  build
  [ "$status" -eq 2 ]
  [[ $output == "status-brief: "* ]]
  out_empty
}

@test "an output path outside the config directory is fine when its directory exists" {
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
  cfg_set outputs "[\"$BATS_TEST_TMPDIR/elsewhere/page.html\"]"
  build
  [ "$status" -eq 0 ]
  [ -f "$BATS_TEST_TMPDIR/elsewhere/page.html" ]
  out_empty
}

@test "an unusable bad time argument is refused and nothing is written" {
  run python3 "$TOOL" "$CFG" "not-a-time"
  [ "$status" -eq 2 ]
  [[ $output == "status-brief: "* ]]
  out_empty
}

# ---- review-fix round (issue 130) ----

# refused_any: exit 2, the tool-name prefix, no deny term in the message, nothing written.
refused_any() {
  [ "$status" -eq 2 ] || { echo "exit $status: $output"; return 1; }
  [[ $output == "status-brief: "* ]] || { echo "message: $output"; return 1; }
  [[ $output != *zephyrcorp* ]]
  [[ $output != *Traceback* ]]
  out_empty
}

# snap: a checksum list of every file under the work tree except the output directory.
snap() { (cd "$T" && find . -type f ! -path './out/*' -exec cksum {} + | LC_ALL=C sort); }

# set_deny TEXT: the denylist holds exactly TEXT. set_contain TEXT: the containment list holds TEXT.
set_deny() { printf '%s\n' "$1" > "$T/deny-terms.txt"; }
set_contain() { printf '%s\n' "$1" > "$T/containment/list.md"; }

@test "the denylist fixture is tracked by git, not ignored" {
  git -C "$REPO" rev-parse --is-inside-work-tree > /dev/null 2>&1 || skip "not in a git work tree"
  git -C "$REPO" ls-files --error-unmatch tests/fixtures/status-brief/deny-terms.txt
}

@test "POSIX bracket classes and word anchors in a denylist line redact as in ERE" {
  local pair pat text
  for pair in 'zq[[:space:]]x|zq x' 'zq[[:alpha:]]x|zqbx' 'zq[[:digit:]]x|zq7x' 'zq[[:alnum:]]x|zq7x' \
    'zq[[:upper:]]x|zqBx' 'zq[[:lower:]]x|zqbx' 'zq[[:punct:]]x|zq-x' '\<zq\>|zq' 'a \<zq\> b|a zq b'; do
    pat=${pair%%|*}
    text=${pair#*|}
    set_deny "$pat"
    one_field notes "x $text y"
    build
    [ "$status" -eq 0 ] || { echo "$pat: exit $status: $output"; return 1; }
    page
    [[ $PAGE == *"<li>x [redacted] y</li>"* ]] || { echo "$pat on $text: not redacted"; return 1; }
  done
}

@test "POSIX classes and word anchors do not over-match" {
  local pair pat text
  for pair in 'zq[[:digit:]]x|zq-x' 'zq[[:space:]]x|zqbx' 'zq[[:alpha:]]x|zq7x' '\<zq\>|azqb' '\<zq|azq' 'zq\>|zqa'; do
    pat=${pair%%|*}
    text=${pair#*|}
    set_deny "$pat"
    one_field notes "x $text y"
    build
    [ "$status" -eq 0 ] || { echo "$pat: exit $status: $output"; return 1; }
    page
    [[ $PAGE == *"<li>x $text y</li>"* ]] || { echo "$pat on $text: wrongly redacted"; return 1; }
  done
}

@test "a denylist line that does not compile is refused, naming the denylist, with no output" {
  local pat
  # only forms that BSD and GNU grep -E both reject (`zq)x`, `*zq` and `zq{1,2}{3}` differ between them)
  for pat in 'zq[abc' 'zq(x' 'zq[[:nope:]]x'; do
    set_deny "$pat"
    build
    refused denylist || { echo "line: $pat"; return 1; }
  done
}

@test "a non-compiling denylist line is refused even when other lines are fine" {
  printf 'zephyrcorp\nzq[abc\n' > "$T/deny-terms.txt"
  printf 'OLD PAGE\n' > "$OUT"
  build
  [ "$status" -eq 2 ]
  [[ $output == "status-brief: "*denylist* ]]
  [ "$(cat "$OUT")" = "OLD PAGE" ]
}

@test "overlapping and nested terms redact in full, from either source" {
  local c deny contain text
  for c in \
    'acme\nacme-staging|deny zzunused|acme-staging' \
    'acme-staging\nacme|deny zzunused|acme-staging' \
    'acme|deny acme-staging|acme-staging' \
    'staging|deny acme-staging|acme-staging' \
    'zqazqb|deny zqbzqc|zqazqbzqc' \
    'zqazqb\nzqbzqc|deny zzunused|zqazqbzqc' \
    'zqa.zqc|deny zqc-zqd|zqaxzqc-zqd' \
    'zzunused|deny ACME-Staging\ndeny acme|Acme-STAGING'; do
    deny=${c%%|*}
    c=${c#*|}
    contain=${c%%|*}
    text=${c#*|}
    printf "$deny\n" > "$T/deny-terms.txt"
    printf "$contain\n" > "$T/containment/list.md"
    one_field notes "$text"
    build
    [ "$status" -eq 0 ] || { echo "$deny / $contain: exit $status: $output"; return 1; }
    page
    [[ $PAGE == *"<li>[redacted]</li>"* ]] || { echo "$deny / $contain on $text: $(printf '%s' "$PAGE" | grep -o '<li>[^<]*</li>' | head -1)"; return 1; }
  done
}

@test "a term inside a longer redacted span leaves nothing of either visible" {
  set_deny 'staging'
  set_contain 'deny acme-staging'
  one_field notes "see acme-staging and staging now"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>see [redacted] and [redacted] now</li>"* ]]
  [[ $PAGE != *acme* ]]
}

@test "deny terms in a symlinked subdirectory of containment_dir are applied" {
  mkdir -p "$T/shared/clients"
  printf 'deny ghostwire\n' > "$T/shared/clients/list.md"
  ln -s ../shared/clients "$T/containment/clients"
  one_field notes "x ghostwire y"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x [redacted] y</li>"* ]]
}

@test "deny terms in a nested real subdirectory of containment_dir are applied" {
  mkdir -p "$T/containment/deep/er"
  printf 'deny ghostwire\n' > "$T/containment/deep/er/list.md"
  one_field notes "x ghostwire y"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x [redacted] y</li>"* ]]
}

@test "an outputs entry that names an input or lies inside containment_dir is refused, inputs untouched" {
  local ent before after
  for ent in deny-terms.txt ./deny-terms.txt out/../deny-terms.txt items.json queue.md notes.md projects.json \
    outbox-alpha.log containment/list.md containment/page.html config.json; do
    cp -R "$FIX/." "$T/"
    rm -f "$T/containment/page.html"
    cfg_set outputs "[\"$ent\"]"
    before=$(snap)
    build
    refused outputs || { echo "entry: $ent"; return 1; }
    after=$(snap)
    [ "$before" = "$after" ] || { echo "entry $ent: an input changed"; return 1; }
  done
}

@test "an input named as the second of two outputs is refused and the first is not written" {
  cfg_set outputs '["out/brief.html", "deny-terms.txt"]'
  local before after
  before=$(snap)
  build
  refused outputs
  after=$(snap)
  [ "$before" = "$after" ]
}

@test "a tz_offset_hours outside a day, or not finite, is refused" {
  local v
  for v in 24 -24 25 100 NaN Infinity -Infinity 1e999; do
    cp "$FIX/config.json" "$CFG"
    cfg_set tz_offset_hours "$v"
    build
    refused tz_offset_hours || { echo "offset: $v"; return 1; }
  done
}

@test "an offset just inside a day still builds" {
  cfg_set tz_offset_hours 23.5
  build
  [ "$status" -eq 0 ]
  cfg_set tz_offset_hours -23.5
  build
  [ "$status" -eq 0 ]
}

@test "a lone surrogate in a JSON string is refused, not a traceback" {
  printf '%s\n' '{"rows": [{"item": "i", "project": "p\ud800q", "status": "needs you", "ask": "a"}]}' > "$T/items.json"
  build
  refused_any
}

@test "a lone surrogate in a projects string or the title is refused, not a traceback" {
  printf '%s\n' '{"rows": [{"project": "p\udc00", "status": "moving", "now": "n"}]}' > "$T/projects.json"
  build
  refused_any
  cp -R "$FIX/." "$T/"
  cfg_set title '"t\ud800"'
  build
  refused_any
}

@test "a NOW argument that overflows the calendar is refused, not a traceback" {
  local now
  for now in 9999-12-31T23:30:00Z 9999-12-31T23:59:59Z 0001-01-01T00:30:00Z; do
    run python3 "$TOOL" "$CFG" "$now"
    refused_any || { echo "now: $now"; return 1; }
  done
}

@test "a NOW argument near the end of year 9999 is refused with a positive offset too" {
  cfg_set tz_offset_hours 5
  run python3 "$TOOL" "$CFG" 9999-12-31T22:30:00Z
  refused_any
}

@test "an items, projects or queue source of the wrong shape is refused, naming the source" {
  local k
  for k in items projects; do
    cp -R "$FIX/." "$T/"
    rm -f "$T/$k.json"
    mkdir "$T/$k.json"
    build
    refused "$k" || { echo "$k as a directory"; return 1; }
    rmdir "$T/$k.json"
    local body
    for body in '[1, 2]' '[{"rows": []}]' '5' '"s"' 'null' '{"rows": 5}' '{"rows": {}}' '{"rows": [1]}' '{"rows": ["a"]}'; do
      printf '%s\n' "$body" > "$T/$k.json"
      build
      refused "$k" || { echo "$k holding $body"; return 1; }
    done
  done
  cp -R "$FIX/." "$T/"
  rm -f "$T/queue.md"
  mkdir "$T/queue.md"
  build
  refused queue
}

@test "a config key of the wrong type is refused for the queue, items and projects sources" {
  local pair k v
  for pair in 'queue:3' 'queue:["q"]' 'queue:null' 'items:3' 'items:{"a":1}' 'items:null' 'projects:3' 'projects:[1]' 'projects:null'; do
    k=${pair%%:*}
    v=${pair#*:}
    cp "$FIX/config.json" "$CFG"
    cfg_set "$k" "$v"
    build
    refused "$k" || { echo "key: $k"; return 1; }
  done
}

@test "the zone label in the header is redacted and escaped" {
  cfg_set tz_label '"zephyrcorp"'
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"Updated Sat Nov 28 10:10 AM [redacted] (18:10Z) · next update by 11:35 AM [redacted] (19:35Z)"* ]]
  shopt -s nocasematch
  [[ $PAGE != *zephyrcorp* ]]
  shopt -u nocasematch
  cfg_set tz_label '"<u>&"'
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"10:10 AM &lt;u&gt;&amp; (18:10Z)"* ]]
  [[ $PAGE != *"<u>"* ]]
}

@test "the needs-you item id is redacted and escaped in the JSON copy" {
  printf '%s\n' '{"rows": [{"item": "x ZephyrCorp y", "project": "p", "status": "needs you", "ask": "a"}]}' > "$T/items.json"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *'"id": "x [redacted] y"'* ]]
  shopt -s nocasematch
  [[ $PAGE != *zephyrcorp* ]]
  shopt -u nocasematch
  printf '%s\n' '{"rows": [{"item": "a<u>&b", "project": "p", "status": "needs you", "ask": "a"}]}' > "$T/items.json"
  build
  [ "$status" -eq 0 ]
  page
  # the copy escapes < > & as JSON unicode escapes: a backslash, u, and four hex digits
  local bs='\' want
  want="\"id\": \"a${bs}u003cu${bs}u003e${bs}u0026b\""
  [[ $PAGE == *"$want"* ]] || { echo "missing $want"; return 1; }
  [[ $PAGE != *"<u>"* ]]
}

@test "the header uses the local date across a UTC day boundary" {
  # 03:00Z on Sat Nov 28 is 7:00 PM on Fri Nov 27 at -8
  run python3 "$TOOL" "$CFG" 2026-11-28T03:00:00Z
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"Updated Fri Nov 27 7:00 PM PST (03:00Z) · next update by 8:35 PM PST (04:35Z)"* ]]
  # and across a month boundary: 03:00Z on Dec 1 is Mon Nov 30 locally
  run python3 "$TOOL" "$CFG" 2026-12-01T03:00:00Z
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"Updated Mon Nov 30 7:00 PM PST (03:00Z) · next update by 8:35 PM PST (04:35Z)"* ]]
}

@test "the header uses the local date when the zone is ahead of UTC across a day boundary" {
  cfg_set tz_offset_hours 9
  cfg_set tz_label '"JST"'
  # 20:10Z on Sat Nov 28 is 5:10 AM on Sun Nov 29 at +9
  run python3 "$TOOL" "$CFG" 2026-11-28T20:10:00Z
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"Updated Sun Nov 29 5:10 AM JST (20:10Z) · next update by 6:35 AM JST (21:35Z)"* ]]
}

@test "the header shows AM and PM correctly at 12 o'clock local" {
  # at -8: 20:10Z is 12:10 PM, 19:10Z is 11:10 AM, 08:10Z is 12:10 AM, 07:10Z is 11:10 PM the day before
  run python3 "$TOOL" "$CFG" 2026-11-28T20:10:00Z
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"Updated Sat Nov 28 12:10 PM PST (20:10Z) · next update by 1:35 PM PST (21:35Z)"* ]]
  run python3 "$TOOL" "$CFG" 2026-11-28T19:10:00Z
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"Updated Sat Nov 28 11:10 AM PST (19:10Z) · next update by 12:35 PM PST (20:35Z)"* ]]
  run python3 "$TOOL" "$CFG" 2026-11-28T08:10:00Z
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"Updated Sat Nov 28 12:10 AM PST (08:10Z) · next update by 1:35 AM PST (09:35Z)"* ]]
  run python3 "$TOOL" "$CFG" 2026-11-28T07:10:00Z
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"Updated Fri Nov 27 11:10 PM PST (07:10Z) · next update by 12:35 AM PST (08:35Z)"* ]]
}

# ---- review-fix round 2 (issue 130) ----

# refused_kept KEY: like refused, but the output directory may hold things the test put there
# (a link, a directory); the caller checks the output directory itself.
refused_kept() {
  [ "$status" -eq 2 ] || { echo "exit $status: $output"; return 1; }
  [[ $output == "status-brief: "* ]] || { echo "message: $output"; return 1; }
  [[ $output == *"$1"* ]] || { echo "message does not name $1: $output"; return 1; }
  [[ $output != *zephyrcorp* ]]
  [[ $output != *Traceback* ]]
}

# redacts_to PATTERN TEXT WANT: the denylist holds PATTERN, notes hold TEXT, and the rendered
# notes item is exactly WANT.
redacts_to() {
  set_deny "$1"
  one_field notes "$2"
  build
  [ "$status" -eq 0 ] || { echo "$1 on $2: exit $status: $output"; return 1; }
  page
  [[ $PAGE == *"<li>$3</li>"* ]] || { echo "$1 on $2: wanted <li>$3</li>, got $(printf '%s' "$PAGE" | grep -o '<li>[^<]*</li>' | head -1)"; return 1; }
}

# F1: outputs are compared by file identity, not by path text

@test "an outputs entry that is a hard link of an input is refused, the input and the link untouched" {
  local k before after
  for k in deny-terms.txt containment/list.md notes.md config.json; do
    cp -R "$FIX/." "$T/"
    rm -f "$T/out/alias"
    ln "$T/$k" "$T/out/alias"
    cfg_set outputs '["out/alias"]'
    before=$(snap)
    build
    refused_kept outputs || { echo "hard link of $k"; return 1; }
    after=$(snap)
    [ "$before" = "$after" ] || { echo "$k: an input changed"; return 1; }
    cmp "$T/$k" "$T/out/alias" || { echo "$k: the link changed"; return 1; }
    [ "$(ls -A "$T/out")" = "alias" ] || { echo "$k: stray file in out"; return 1; }
  done
}

@test "a hard link of an input named as the second of two outputs refuses and writes neither" {
  ln "$T/deny-terms.txt" "$T/out/alias"
  cfg_set outputs '["out/brief.html", "out/alias"]'
  build
  refused_kept outputs
  [ "$(ls -A "$T/out")" = "alias" ]
}

@test "an outputs entry whose case differs from an input is refused, on a filesystem that folds case or not" {
  local ent before after
  for ent in Deny-Terms.txt DENY-TERMS.TXT Containment/LIST.md containment/List.MD Config.JSON Notes.md; do
    cp -R "$FIX/." "$T/"
    cfg_set outputs "[\"$ent\"]"
    before=$(snap)
    build
    refused outputs || { echo "entry: $ent"; return 1; }
    after=$(snap)
    [ "$before" = "$after" ] || { echo "entry $ent: an input changed"; return 1; }
  done
  # a new file under a case variant of containment_dir lies inside it
  cfg_set outputs '["CONTAINMENT/new.html"]'
  build
  refused outputs
  # two outputs that differ only in case are one file
  cfg_set outputs '["out/a.html", "out/A.html"]'
  build
  refused outputs
}

@test "an outputs entry reached through a symlinked directory or file that leads to an input is refused" {
  local ent before after
  ln -s "$T" "$T/out/up"
  ln -s "$T/containment" "$T/out/cl"
  ln -s ../deny-terms.txt "$T/out/link.txt"
  for ent in out/up/deny-terms.txt out/up/containment/list.md out/up/containment/new.html out/cl/list.md out/cl/new.html out/link.txt; do
    cfg_set outputs "[\"$ent\"]"
    before=$(snap)
    build
    refused_kept outputs || { echo "entry: $ent"; return 1; }
    after=$(snap)
    [ "$before" = "$after" ] || { echo "entry $ent: an input changed"; return 1; }
    [ ! -e "$T/containment/new.html" ] || { echo "entry $ent: wrote into containment_dir"; return 1; }
  done
}

# F2: ERE semantics (leftmost-longest, empty branches, Python-only syntax)

@test "an alternation redacts the longest alternative at a match start" {
  redacts_to 'zqa|zqa-holdings' 'x zqa-holdings y' 'x [redacted] y'
  redacts_to 'zqazqb|zqazqbzqczqd' 'x zqazqbzqczqd y' 'x [redacted] y'
  redacts_to '(globex|globex-west)' 'x globex-west y' 'x [redacted] y'
  redacts_to '(globex-west|globex)' 'x globex-west y' 'x [redacted] y'
  redacts_to 'zqx(zqa|zqazqb|zqazqbzqc)zqz' 'q zqxzqazqbzqczqz r' 'q [redacted] r'
}

@test "the word, space and boundary escapes keep their meaning" {
  redacts_to 'zq\wx' 'x zqbx y' 'x [redacted] y'
  redacts_to 'zq\sx' 'x zq x y' 'x [redacted] y'
  redacts_to '\bzq\b' 'x zq y' 'x [redacted] y'
  local pair pat text
  for pair in 'zq\wx|zq-x' 'zq\sx|zqbx' '\bzq\b|azqb'; do
    pat=${pair%%|*}
    text=${pair#*|}
    set_deny "$pat"
    one_field notes "x $text y"
    build
    [ "$status" -eq 0 ] || { echo "$pat: exit $status"; return 1; }
    page
    [[ $PAGE == *"<li>x $text y</li>"* ]] || { echo "$pat on $text: wrongly redacted"; return 1; }
  done
}

# F3: containment lines that look like deny lines, and the file extensions read

@test "a containment line that looks like a deny line but is not one is refused, naming containment_dir" {
  local line
  for line in '- deny hooli' '* deny hooli' $'deny\thooli' 'Deny hooli' 'DENY hooli' '+ deny hooli' '  - deny hooli'; do
    set_contain "$line"
    build
    refused containment_dir || { echo "line: $line"; return 1; }
  done
}

@test "a near-miss deny line in a nested containment file is refused too" {
  mkdir -p "$T/containment/deep"
  printf 'deny ghostwire\n- deny hooli\n' > "$T/containment/deep/more.md"
  build
  refused containment_dir
}

@test "leading and trailing spaces around a deny line are allowed" {
  set_contain '    deny hooli  '
  one_field notes "x hooli y"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x [redacted] y</li>"* ]]
}

@test "containment files named .MD, .Md or .markdown are read as well as .md" {
  local ext
  for ext in MD Md markdown MARKDOWN Markdown; do
    cp -R "$FIX/." "$T/"
    rm -f "$T/containment/"extra.*
    printf 'deny ghostwire\n' > "$T/containment/extra.$ext"
    one_field notes "x ghostwire y"
    build
    [ "$status" -eq 0 ] || { echo "$ext: exit $status: $output"; return 1; }
    page
    [[ $PAGE == *"<li>x [redacted] y</li>"* ]] || { echo "extension $ext was not read"; return 1; }
  done
}

@test "a containment file with another extension is not read, even with a near-miss line" {
  printf -- '- deny ghostwire\n' > "$T/containment/notes.txt"
  one_field notes "x ghostwire y"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x ghostwire y</li>"* ]]
}

# F4: non-UTF-8 deny files are refused, never read with replacement characters

@test "a denylist that is not valid UTF-8 is refused, naming the denylist" {
  printf 'zephyrcorp\nm\xfcller\n' > "$T/deny-terms.txt"
  build
  refused denylist
}

@test "a containment file that is not valid UTF-8 is refused, naming containment_dir" {
  printf 'deny m\xfcller\n' > "$T/containment/latin.md"
  build
  refused containment_dir
}

# F5: guards that had no test

@test "adjacent spans from two terms merge into one redaction" {
  local c deny contain text
  for c in \
    'zqazqb|deny zqczqd|zqazqbzqczqd' \
    'zqazqb\nzqczqd|deny zzunused|zqazqbzqczqd' \
    'zqazqb|deny zqbzqc|zqazqbzqc' \
    'zqazqb\nzqbzqc|deny zzunused|zqazqbzqc' \
    'zqazqb\nzqbzqc\nzqczqd|deny zzunused|zqazqbzqczqd'; do
    deny=${c%%|*}
    c=${c#*|}
    contain=${c%%|*}
    text=${c#*|}
    printf "$deny\n" > "$T/deny-terms.txt"
    printf "$contain\n" > "$T/containment/list.md"
    one_field notes "$text"
    build
    [ "$status" -eq 0 ] || { echo "$deny / $contain: exit $status"; return 1; }
    page
    [[ $PAGE == *"<li>[redacted]</li>"* ]] || { echo "$deny / $contain on $text: not one redaction"; return 1; }
  done
}

@test "a span strictly inside an earlier longer span does not shorten it" {
  set_deny 'acme-staging-eu'
  set_contain 'deny staging'
  one_field notes "x acme-staging-eu y"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x [redacted] y</li>"* ]]
  [[ $PAGE != *"-eu"* ]]
  # and with the nested term listed first
  set_deny 'staging'
  set_contain 'deny acme-staging-eu'
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x [redacted] y</li>"* ]]
  [[ $PAGE != *"-eu"* ]]
}

@test "two matches starting at the same place with different lengths redact the longer" {
  set_deny 'zqazqb'
  set_contain 'deny zqazqbzqczqd'
  one_field notes "x zqazqbzqczqdzqezqf y"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x [redacted]zqezqf y</li>"* ]]
  set_deny 'zqazqbzqczqd'
  set_contain 'deny zqazqb'
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x [redacted]zqezqf y</li>"* ]]
}

@test "a pattern that overlaps itself is found at every start" {
  redacts_to 'abab' 'x ababab y' 'x [redacted] y'
  redacts_to 'aa' 'x aaa y' 'x [redacted] y'
  redacts_to 'aba' 'x abababa y' 'x [redacted] y'
}

@test "two outputs that name the same file are refused, writing nothing" {
  local pair
  for pair in 'out/brief.html|out/brief.html' 'out/brief.html|out/./brief.html' 'out/brief.html|out/sub/../brief.html'; do
    mkdir -p "$T/out/sub"
    cfg_set outputs "[\"${pair%%|*}\", \"${pair#*|}\"]"
    build
    refused_kept outputs || { echo "pair: $pair"; return 1; }
    [ ! -e "$OUT" ] || { echo "pair $pair: wrote the page"; return 1; }
    [ -z "$(find "$T/out" -type f)" ] || { echo "pair $pair: wrote a file"; return 1; }
  done
}

@test "an outputs entry that is a directory is refused, naming outputs, and the directory is left alone" {
  mkdir "$T/out/dir"
  cfg_set outputs '["out/dir"]'
  build
  refused_kept outputs
  [ "$(ls -A "$T/out")" = "dir" ]
  [ -z "$(ls -A "$T/out/dir")" ]
}

@test "an outputs entry whose directory does not exist is refused, naming outputs, and nothing is created" {
  cfg_set outputs '["nope/deeper/brief.html"]'
  build
  refused outputs
  [ ! -e "$T/nope" ]
  # with a good first entry nothing is written either
  cfg_set outputs '["out/brief.html", "nope/brief.html"]'
  build
  refused outputs
  [ ! -e "$T/nope" ]
}

@test "an outputs entry in a directory that cannot be written is refused, naming outputs" {
  mkdir "$T/ro"
  chmod 555 "$T/ro"
  [ ! -w "$T/ro" ] || skip "this user writes to directories regardless of mode"
  cfg_set outputs '["ro/brief.html"]'
  build
  refused outputs
  [ -z "$(ls -A "$T/ro")" ]
}

@test "a config whose outputs is an empty list is refused, naming outputs" {
  cfg_set outputs '[]'
  build
  refused outputs
}

# nit: an offset that rounds to a full day names tz_offset_hours

@test "a tz_offset_hours that rounds to 24 hours is refused, naming tz_offset_hours" {
  local v
  for v in 23.9999999999 -23.9999999999 23.999999999999; do
    cp "$FIX/config.json" "$CFG"
    cfg_set tz_offset_hours "$v"
    build
    refused tz_offset_hours || { echo "offset: $v"; return 1; }
    [[ $output != *NOW_ISO_UTC* ]] || { echo "offset $v: names the wrong key: $output"; return 1; }
  done
}

# ---- review-fix round 3 (issue 130) ----

# G1: a match that search found is kept even when no fullmatch end exists for it

@test "a denylist line whose match ends under a zero-width assertion still redacts" {
  redacts_to 'zephyr\B' 'x zephyrcorp y' 'x [redacted]corp y'
  [[ $PAGE != *zephyr* ]]
  redacts_to 'zephyr-\<' 'x zephyr-corp y' 'x [redacted]corp y'
  [[ $PAGE != *zephyr-* ]]
  redacts_to 'zephyr\b' 'x zephyr y' 'x [redacted] y'
  [[ $PAGE != *zephyr* ]]
  redacts_to 'zephyr\>' 'x zephyr y' 'x [redacted] y'
  [[ $PAGE != *zephyr* ]]
}

@test "the longest match still extends past the first one found" {
  redacts_to 'zqa|zqa-holdings' 'x zqa-holdings y' 'x [redacted] y'
  [[ $PAGE != *holdings* ]]
  redacts_to 'zeph|zephyr-west' 'x zephyr-west y' 'x [redacted] y'
  [[ $PAGE != *west* ]]
}

# G2: a UTF-8 byte-order mark at the start of a deny file is ignored

@test "a byte-order mark at the start of the denylist is ignored" {
  printf '\xef\xbb\xbfzephyrcorp\nquasarlabs\n' > "$T/deny-terms.txt"
  one_field notes "x zephyrcorp y quasarlabs z"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x [redacted] y [redacted] z</li>"* ]]
  shopt -s nocasematch
  [[ $PAGE != *zephyrcorp* ]]
}

@test "a byte-order mark at the start of a containment file is ignored" {
  printf '\xef\xbb\xbfdeny globex\ndeny initech\n' > "$T/containment/list.md"
  one_field notes "x globex y initech z"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x [redacted] y [redacted] z</li>"* ]]
}

@test "a byte-order mark in the middle of a file is not special" {
  printf 'zephyrcorp\n\xef\xbb\xbfquasarlabs\n' > "$T/deny-terms.txt"
  one_field notes "x zephyrcorp y"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x [redacted] y</li>"* ]]
  printf 'deny globex\n\xef\xbb\xbfdeny initech\n' > "$T/containment/list.md"
  one_field notes "x globex y"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x [redacted] y</li>"* ]]
}

# G3: more containment near misses

@test "more near-miss containment forms are refused, naming containment_dir" {
  local line
  for line in 'deny: hooli' '1. deny hooli' '> deny hooli' '**deny** hooli' '`deny hooli`' 'deny hooli #class=C' \
    '  deny hooli #class=G  '; do
    set_contain "$line"
    build
    refused containment_dir || { echo "line: $line"; return 1; }
  done
}

@test "a near-miss form in a nested containment file is refused too, and exact deny lines still pass" {
  mkdir -p "$T/containment/deep"
  printf 'deny ghostwire\n> deny hooli\n' > "$T/containment/deep/more.md"
  build
  refused containment_dir
  printf 'deny ghostwire\n  deny hooli  \n' > "$T/containment/deep/more.md"
  one_field notes "x ghostwire hooli y"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x [redacted] [redacted] y</li>"* ]]
}

# G4: ERE forms that Python reads differently

@test "the kept escapes still work, and an escaped punctuation mark is a literal" {
  redacts_to 'zq\Wx' 'x zq-x y' 'x [redacted] y'
  redacts_to 'zq\Sx' 'x zqbx y' 'x [redacted] y'
  redacts_to 'zq\.x' 'x zq.x y' 'x [redacted] y'
  redacts_to 'zq\Bbx' 'x zqbx y' 'x [redacted] y'
}

# G5: the near-miss refusal names the file, never its contents

@test "a near-miss refusal names the containment file by its relative name, not its contents" {
  set_contain '- deny hooli'
  build
  refused containment_dir
  [[ $output == *list.md* ]] || { echo "no file name: $output"; return 1; }
  [[ $output != *hooli* ]]
  [[ $output != *"$T"* ]]
  rm -f "$T/containment/list.md"
  mkdir -p "$T/containment/deep"
  printf 'deny ghostwire\n- deny hooli\n' > "$T/containment/deep/more.md"
  build
  refused containment_dir
  [[ $output == *more.md* ]] || { echo "no file name: $output"; return 1; }
  [[ $output != *hooli* ]]
  [[ $output != *"$T"* ]]
}

# ---- engine change (issue 130): the denylist runs through grep -Eio, as tools/scrub.sh does ----
# Forms used here work in both BSD and GNU grep -E: \< \> \b \B and POSIX classes were checked with
# the system (BSD) grep; no \d, no empty alternatives, no GNU-only flags.

# stub_grep EXIT: a grep first on PATH that ignores its input and exits EXIT.
stub_grep() {
  mkdir -p "$T/stub"
  printf '#!/bin/sh\ncat > /dev/null\nexit %s\n' "$1" > "$T/stub/grep"
  chmod +x "$T/stub/grep"
}

@test "a denylist line grep rejects is refused naming its line number, not its text, and nothing is written" {
  local pat
  for pat in 'zq(x' 'zq[abc'; do
    printf '# a comment\nzephyrcorp\n%s\nquasarlabs\n' "$pat" > "$T/deny-terms.txt"
    build
    refused denylist || { echo "line: $pat"; return 1; }
    [[ $output =~ (^|[^0-9])3([^0-9]|$) ]] || { echo "does not name line 3: $output"; return 1; }
    [[ $output != *zq* ]] || { echo "message carries the pattern: $output"; return 1; }
    [[ $output != *Traceback* ]]
  done
}

@test "a grep that exits 3, or 2 on every call, is a refusal and nothing is written" {
  local code
  for code in 3 2; do
    stub_grep "$code"
    run env PATH="$T/stub:$PATH" python3 "$TOOL" "$CFG" "$NOW"
    refused_any || { echo "stub exit $code"; return 1; }
  done
}

@test "no grep on PATH is a refusal and nothing is written" {
  local py
  py=$(command -v python3)
  mkdir -p "$T/nogrep"
  run env PATH="$T/nogrep" "$py" "$TOOL" "$CFG" "$NOW"
  refused_any
}

@test "a grep that is present but not executable is a refusal and nothing is written" {
  mkdir -p "$T/stub"
  printf '#!/bin/sh\nexit 0\n' > "$T/stub/grep"
  chmod 644 "$T/stub/grep"
  [ ! -x "$T/stub/grep" ] || skip "cannot make a file non-executable here"
  run env PATH="$T/stub" "$(command -v python3)" "$TOOL" "$CFG" "$NOW"
  refused_any
}

@test "every line of a string that holds a newline is checked" {
  set_deny '^zephyrcorp$'
  one_field ia $'line1\nzephyrcorp'
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *line1* ]]
  [[ $PAGE == *"[redacted]"* ]]
  shopt -s nocasematch
  [[ $PAGE != *zephyrcorp* ]]
}

@test "a NUL in a rendered string is refused naming its key, and nothing is written" {
  printf '%s\n' '{"rows": [{"item": "i", "project": "p", "status": "needs you", "ask": "a\u0000b"}]}' > "$T/items.json"
  build
  refused_any
  [[ $output == *ask* ]] || { echo "does not name ask: $output"; return 1; }
  cp -R "$FIX/." "$T/"
  printf '%s\n' '{"rows": [{"project": "p", "status": "moving", "now": "n\u0000m"}]}' > "$T/projects.json"
  build
  refused_any
  [[ $output == *now* ]] || { echo "does not name now: $output"; return 1; }
}

@test "every occurrence of a matched substring is redacted in every field" {
  set_deny '\<zq\>'
  one_field notes "zq"
  printf '%s\n' '{"rows": [{"project": "bp", "status": "bs", "now": "xzqx"}]}' > "$T/projects.json"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>[redacted]</li>"* ]]
  [[ $PAGE == *"<td>x[redacted]x</td>"* ]]
  set_deny 'zephyr\B'
  one_field notes "x zephyrcorp y"
  printf '%s\n' '{"rows": [{"project": "bp", "status": "bs", "now": "a Zephyr b"}]}' > "$T/projects.json"
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>x [redacted]corp y</li>"* ]]
  [[ $PAGE == *"<td>a [redacted] b</td>"* ]]
  shopt -s nocasematch
  [[ $PAGE != *zephyr* ]]
}

@test "the longest match comes from grep, and a shorter alternative elsewhere is redacted too" {
  redacts_to 'zqa|zqa-holdings' 'x zqa-holdings and zqa y' 'x [redacted] and [redacted] y'
  [[ $PAGE != *holdings* ]]
}

# ---- review-fix round 4 (issue 130) ----

# put_field FIELD VALUE: like one_field, and also reaches the two fields one_field cannot:
# the zone label in the header (tz_label) and the needs-you item id (id).
put_field() {
  case $1 in
    tz_label) one_field notes bn; cfg_set tz_label "$(python3 -I -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$2")" ;;
    id)
      one_field notes bn
      python3 -I -c 'import json,sys; json.dump({"rows": [{"item": sys.argv[2], "project": "bp", "status": "needs you", "ask": "ba", "how": "bh"}]}, open(sys.argv[1] + "/items.json", "w"))' "$T" "$2"
      ;;
    *) one_field "$1" "$2" ;;
  esac
}

# H1: queue lines reach grep with their "[urgent] " prefix but render without it, so a start
# anchor never matched the urgent text

@test "an urgent item that is exactly a term anchored at both ends is redacted" {
  local pat
  for pat in '^zephyrcorp' 'zephyrcorp$'; do
    set_deny "$pat"
    one_field urgent zephyrcorp
    build
    [ "$status" -eq 0 ]
    page
    [[ $PAGE == *'<li>[redacted]</li>'* ]] || { echo "$pat: no redacted item"; return 1; }
    [[ $PAGE == *'"urgent": ["[redacted]"]'* ]] || { echo "$pat: json urgent: $(printf '%s' "$PAGE" | grep -o '"urgent": [^]]*]')"; return 1; }
    shopt -s nocasematch
    [[ $PAGE != *zephyrcorp* ]] || { echo "$pat: term on the page"; shopt -u nocasematch; return 1; }
    shopt -u nocasematch
  done
}

@test "an item whose first word is the term is redacted under a start anchor, in every field" {
  local f
  for f in notes urgent rest ip ia ih pp ps pn act title tz_label id; do
    set_deny '^globex'
    put_field "$f" "globex first"
    build
    [ "$status" -eq 0 ] || { echo "$f: exit $status: $output"; return 1; }
    page
    shopt -s nocasematch
    [[ $PAGE != *globex* ]] || { echo "$f: term still on the page"; shopt -u nocasematch; return 1; }
    shopt -u nocasematch
    [[ $PAGE == *"[redacted] first"* ]] || { echo "$f: no redaction marker before 'first'"; return 1; }
  done
}

@test "every rendered field that is exactly the term is redacted under ^TERM\$" {
  local f
  for f in notes urgent rest ip ia ih pp ps pn act title tz_label id; do
    set_deny '^zephyrcorp$'
    put_field "$f" "zephyrcorp"
    build
    [ "$status" -eq 0 ] || { echo "$f: exit $status: $output"; return 1; }
    page
    shopt -s nocasematch
    [[ $PAGE != *zephyrcorp* ]] || { echo "$f: term still on the page"; shopt -u nocasematch; return 1; }
    shopt -u nocasematch
    [[ $PAGE == *"[redacted]"* ]] || { echo "$f: no redaction marker"; return 1; }
  done
}

# H2: grep runs under the C locale, so -i folds ASCII only

utf8_or_skip() {
  locale -a | grep -qi 'utf-\?8' || skip "no UTF-8 locale on this host"
}

@test "a lower-case non-ASCII term redacts its upper-case form" {
  utf8_or_skip
  redacts_to 'müller-zq' 'see MÜLLER-ZQ here' 'see [redacted] here'
  [[ $PAGE != *"MÜLLER"* ]]
  redacts_to 'müller-zq' 'müller-zq' '[redacted]'
}

@test "the C-locale matches are kept when a UTF-8 locale also runs" {
  utf8_or_skip
  redacts_to 'müller-zq|plain-zq' 'a PLAIN-ZQ and MÜLLER-ZQ b' 'a [redacted] and [redacted] b'
}

# H3: grep -o is non-overlapping, so a match that overlaps an earlier one was lost

@test "overlapping matches of one pattern leave no fragment of either" {
  redacts_to 'zqazqb|zqbzqc' 'zqazqbzqc' '[redacted]'
  redacts_to 'zqazqbzqa' 'zqazqbzqazqbzqa' '[redacted]'
  redacts_to 'xyz|yzw' 'xyzw' '[redacted]'
}

@test "a containment literal that overlaps a regex match redacts both" {
  set_deny 'zqazqb'
  set_contain 'deny zqbzqc'
  one_field notes 'zqazqbzqc'
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<li>[redacted]</li>"* ]]
}

# final pass: every denylist pattern is run over the whole rendered page before anything is written

@test "a denylist pattern that matches the page's own markup builds, and that text from any input field is redacted" {
  local f rest bs='\'
  printf '# a comment\nzephyrcorp\n<h2>\n' > "$T/deny-terms.txt"
  build
  [ "$status" -eq 0 ] || { echo "exit $status: $output"; return 1; }
  page
  [[ $PAGE == *"<h2>Recent activity</h2>"* ]] || { echo "fixed heading missing"; return 1; }
  rest=${PAGE//"<h2>"/}
  [ $(((${#PAGE} - ${#rest}) / 4)) -eq 6 ]
  for f in $FIELDS; do
    cp -R "$FIX/." "$T/"
    printf '# a comment\nzephyrcorp\n<h2>\n' > "$T/deny-terms.txt"
    one_field "$f" '<h2>'
    rm -f "$OUT"
    build
    [ "$status" -eq 0 ] || { echo "$f: exit $status: $output"; return 1; }
    page
    [[ $PAGE == *"$(fragment "$f" "$(shown "$f" '[redacted]')")"* ]] || { echo "$f: not redacted in place"; return 1; }
    # only the six fixed section headings are left: none came from input data
    rest=${PAGE//"<h2>"/}
    [ $(((${#PAGE} - ${#rest}) / 4)) -eq 6 ] || { echo "$f: input text is on the page"; return 1; }
    [[ $PAGE != *'&lt;h2&gt;'* ]] || { echo "$f: HTML-escaped input is on the page"; return 1; }
    [[ $PAGE != *"${bs}u003ch2${bs}u003e"* ]] || { echo "$f: JSON-escaped input is on the page"; return 1; }
  done
}

@test "a pattern that matches only with the fixed title tags does not refuse, and input holding that text is redacted" {
  local rest bs='\'
  cfg_set title '"ok"'
  printf '# c\n<title>ok</title>\n' > "$T/deny-terms.txt"
  build
  [ "$status" -eq 0 ] || { echo "exit $status: $output"; return 1; }
  page
  [[ $PAGE == *"<title>ok</title>"* ]] || { echo "fixed title missing"; return 1; }
  [[ $PAGE == *"<h1>ok</h1>"* ]] || { echo "heading missing"; return 1; }

  # the title itself holds the matched text
  cfg_set title '"<title>ok</title>"'
  rm -f "$OUT"
  build
  [ "$status" -eq 0 ] || { echo "title: exit $status: $output"; return 1; }
  page
  [[ $PAGE == *"<title>[redacted]</title>"* ]] || { echo "title not redacted"; return 1; }
  [[ $PAGE == *"<h1>[redacted]</h1>"* ]] || { echo "heading not redacted"; return 1; }
  [[ $PAGE != *"<title>ok</title>"* ]] || { echo "title: matched text on the page"; return 1; }
  [[ $PAGE != *'&lt;title&gt;ok'* ]] || { echo "title: HTML-escaped input on the page"; return 1; }
  [[ $PAGE != *"${bs}u003ctitle${bs}u003eok"* ]] || { echo "title: JSON-escaped input on the page"; return 1; }

  # a note holds it while the title is "ok": the one match left is the tool's own title element
  one_field notes '<title>ok</title>'
  cfg_set title '"ok"'
  rm -f "$OUT"
  build
  [ "$status" -eq 0 ] || { echo "notes: exit $status: $output"; return 1; }
  page
  [[ $PAGE == *"<li>[redacted]</li>"* ]] || { echo "note not redacted"; return 1; }
  [[ $PAGE == *'"since_last": ["[redacted]"]'* ]] || { echo "note not redacted in the JSON copy"; return 1; }
  rest=${PAGE//"<title>ok</title>"/}
  [ $((${#PAGE} - ${#rest})) -eq 17 ] || { echo "notes: matched text on the page besides the title"; return 1; }
  [[ $PAGE != *'&lt;title&gt;ok'* ]] || { echo "notes: HTML-escaped input on the page"; return 1; }
  [[ $PAGE != *"${bs}u003ctitle${bs}u003eok"* ]] || { echo "notes: JSON-escaped input on the page"; return 1; }
}

@test "a denylist pattern that matches only the redaction marker refuses" {
  printf 'zephyrcorp\nredacted\n' > "$T/deny-terms.txt"
  build
  refused denylist
  [[ $output =~ (^|[^0-9])2([^0-9]|$) ]] || { echo "does not name line 2: $output"; return 1; }
}

@test "the final pass leaves a clean fixture build alone" {
  build
  [ "$status" -eq 0 ]
  page
  [[ $PAGE == *"<h2>"* ]]
}

# the final pass reads only what comes from input data

# refused_line N: refused, naming denylist line N.
refused_line() {
  refused denylist || return 1
  [[ $output =~ "denylist line $1 " ]] || { echo "does not name line $1: $output"; return 1; }
}

@test "the stated limit: a pattern that matches only the tool's fixed markup does not refuse" {
  local pat
  for pat in '<h2>' '<title>ok</title>' 'prefers-color-scheme' 'Recent activity' 'brief-data' 'viewport' \
    'this page is stale' 'getElementById' '"since_last"' '<li>' 'class=none'; do
    cp -R "$FIX/." "$T/"
    set_deny "$pat"
    one_field title ok
    rm -f "$OUT"
    build
    [ "$status" -eq 0 ] || { echo "$pat: exit $status: $output"; return 1; }
    [ -f "$OUT" ]
  done
}

@test "a match split across two adjacent list items is refused, with or without a space between" {
  local pat
  for pat in 'zqazqb' 'zqa zqb'; do
    one_field title Bt
    printf -- '- x zqa\n- zqb y\n' > "$T/notes.md"
    printf '# c\n%s\n' "$pat" > "$T/deny-terms.txt"
    build
    refused_line 2 || { echo "pattern: $pat"; return 1; }
    [[ $output != *zqa* ]]
  done
}

@test "a match split across the visible text of adjacent cells, parts and sections is refused" {
  local c a b pat
  for c in 'pp|ps' 'ps|pn' 'ia|ih' 'urgent|rest' 'rest|ip'; do
    a=${c%%|*}
    b=${c#*|}
    for pat in 'zqazqb' 'zqa zqb'; do
      # one_field sets the first field; the second one's bland word is then replaced in its file.
      # On the page, rest|ip is the last waiting item followed by the first needs-you item.
      one_field "$a" zqa
      python3 -I - "$T" "$a" "$b" <<'PY'
import sys
t, a, b = sys.argv[1:4]
names = {"urgent": ("queue.md", "bu"), "rest": ("queue.md", "br"), "ip": ("items.json", '"bp"'),
         "ih": ("items.json", '"bh"'), "ps": ("projects.json", '"bs"'), "pn": ("projects.json", '"bw"')}
name, old = names[b]
new = '"zqb"' if old.startswith('"') else "zqb"
text = open(t + "/" + name).read()
assert text.count(old) == 1
open(t + "/" + name, "w").write(text.replace(old, new))
PY
      set_deny "$pat"
      build
      refused_line 1 || { echo "$c $pat"; return 1; }
    done
  done
}

@test "a line break inside a value reads as a space in the joined visible text" {
  one_field ia $'zqa\nzqb'
  set_deny 'zqa zqb'
  build
  refused_line 1
}

@test "input data in the status class attribute is checked" {
  one_field ps 'Zq W'
  set_deny 's-zq-w'
  build
  refused_line 1
}

@test "input-derived times in the script and in the JSON copy are checked" {
  local pat
  # in turn: only in the script's Date.parse, only updated_utc, only next_update_by_utc
  for pat in '28T19:35:00Z' '28T18:10Z' '28T19:35Z'; do
    set_deny "$pat"
    build
    refused_line 1 || { echo "pattern: $pat"; return 1; }
  done
}

@test "input data is checked in the escaped form written to the JSON copy" {
  printf '%s\n' '{"rows": [{"item": "zq<w", "project": "p", "status": "needs you", "ask": "a"}]}' > "$T/items.json"
  set_deny 'zq.u003cw'
  build
  refused_line 1
}

@test "input data is checked in the escaped form written to the HTML title and heading" {
  cfg_set title '"zq&w"'
  set_deny 'zq&amp;w'
  build
  refused_line 1
}

# ---- review-fix round 5 ----

# refused_contain FILE LINE: refused, naming the containment file by number and its line.
refused_contain() {
  refused containment_dir || return 1
  [[ $output == *"containment_dir file $1 line $2 matches the rendered input data"* ]] || { echo "does not name file $1 line $2: $output"; return 1; }
}

# split_notes A B: a bland page whose two notes are "x A" and "B y".
split_notes() {
  one_field title Bt
  printf -- '- x %s\n- %s y\n' "$1" "$2" > "$T/notes.md"
}

# J1: containment terms go through the final pass too

@test "a containment term that matches only the status class name built after redaction is refused" {
  set_contain 'deny acme-corp'
  one_field ps 'Acme Corp'
  build
  refused_contain 1 1
  shopt -s nocasematch
  [[ $output != *acme* ]]
}

@test "a containment term split across two adjacent list items is refused, with or without a space between" {
  local term
  for term in 'zqazqb' 'zqa zqb'; do
    split_notes zqa zqb
    set_contain "deny $term"
    build
    refused_contain 1 1 || { echo "term: $term"; return 1; }
    [[ $output != *zqa* ]]
  done
}

@test "a containment term split across fields is refused in another letter case, ASCII or not" {
  split_notes ZQA ZQB
  set_contain 'deny zqa zqb'
  build
  refused_contain 1 1
  split_notes 'MÜLLER' ZQB
  set_contain 'deny müller zqb'
  build
  refused_contain 1 1
}

@test "a containment term that matches only the escaped written form of input data is refused" {
  cfg_set title '"zq&w"'
  set_contain 'deny zq&amp;w'
  build
  refused_contain 1 1
}

@test "a containment match in the final pass is named by its file number and line, never by file name or term" {
  mkdir -p "$T/containment/deep"
  set_contain 'deny hooli'
  printf '# c\n\ndeny zqa zqb\n' > "$T/containment/deep/acme-corp.md"
  split_notes zqa zqb
  build
  refused_contain 2 3
  [[ $output != *zqa* ]]
  [[ $output != *acme* ]]
}

@test "a containment term that matches only the tool's fixed markup does not refuse" {
  local term
  for term in 'prefers-color-scheme' 'Recent activity' 'brief-data' 'getElementById' '"since_last"'; do
    set_contain "deny $term"
    one_field title ok
    rm -f "$OUT"
    build
    [ "$status" -eq 0 ] || { echo "$term: exit $status: $output"; return 1; }
    [ -f "$OUT" ]
  done
}

# J2: the final pass folds case, in the C locale and in a UTF-8 one

@test "a denylist match split across fields is refused in another letter case" {
  split_notes ZQA ZQB
  printf '# c\nzqa zqb\n' > "$T/deny-terms.txt"
  build
  refused_line 2
}

@test "a non-ASCII denylist match split across fields is refused in another letter case" {
  utf8_or_skip
  split_notes 'MÜLLER' ZQB
  printf '# c\nmüller zqb\n' > "$T/deny-terms.txt"
  build
  refused_line 2
}

# J3: every line that puts only markup before the word deny, and is not a deny line, is refused

@test "a containment line with only markup before the word deny is refused, in every near-miss form" {
  local line
  for line in '- [ ] deny zqterm' '- [x] deny zqterm' '* [X] deny zqterm' '<!-- deny zqterm -->' \
    '| deny | zqterm |' '[deny] zqterm' '_deny_ zqterm' '__deny__ zqterm' '~~deny~~ zqterm' '# deny zqterm' \
    '## Deny zqterm' '(deny) zqterm' '"deny" zqterm' '• deny zqterm' $'deny\xc2\xa0zqterm' \
    $'\xe2\x80\x8bdeny zqterm' 'deny  zqterm' 'deny=zqterm' 'deny2 zqterm' 'deny'; do
    set_contain "$line"
    one_field notes "x zqterm y"
    build
    refused containment_dir || { echo "line: $line"; return 1; }
    [[ $output == *"looks like a deny line"* ]] || { echo "$line: other refusal: $output"; return 1; }
  done
}

@test "prose with words before deny, and longer words, stay accepted, and a term may hold the word" {
  printf '%s\n' '# containment list' 'Terms we deny are below.' 'not a deny line' 'Denylist notes' \
    '- denied requests are listed elsewhere' 'denying nothing here' 'deny zq-deny-term' > "$T/containment/list.md"
  one_field notes "x zq-deny-term y"
  build
  [ "$status" -eq 0 ] || { echo "exit $status: $output"; return 1; }
  page
  [[ $PAGE == *"<li>x [redacted] y</li>"* ]]
}

# J4: a refusal never prints a denied term through a containment file's name

# near_miss_hidden WORD: refused as a near miss at line 1, and WORD is nowhere in the message.
near_miss_hidden() {
  refused containment_dir || return 1
  [[ $output == *"looks like a deny line"* ]] || { echo "other refusal: $output"; return 1; }
  [[ $output == *"line 1"* ]] || { echo "no line number: $output"; return 1; }
  shopt -s nocasematch
  if [[ $output == *"$1"* ]]; then shopt -u nocasematch; echo "term in the message: $output"; return 1; fi
  shopt -u nocasematch
}

@test "a containment file name that the denylist matches is not printed" {
  local name
  for name in acme-corp.md ACME-Corp.md acme/notes.md; do
    cp -R "$FIX/." "$T/"
    rm -rf "$T/containment"
    mkdir -p "$T/containment/$(dirname "$name")"
    printf -- '- deny x9q\n' > "$T/containment/$name"
    set_deny 'acme'
    build
    near_miss_hidden acme || { echo "name: $name"; return 1; }
  done
}

@test "a containment file name that matches a denylist line with other separators is not printed" {
  rm "$T/containment/list.md"
  printf -- '- deny x9q\n' > "$T/containment/acme_corp.md"
  set_deny 'acme corp'
  build
  near_miss_hidden acme
}

@test "a containment file name that holds a containment term is not printed, even a term read later" {
  local term
  for term in 'acme' 'Acme Corp'; do
    cp -R "$FIX/." "$T/"
    rm -rf "$T/containment"
    mkdir -p "$T/containment/zz"
    printf -- '- deny x9q\n' > "$T/containment/acme-corp.md"
    printf 'deny %s\n' "$term" > "$T/containment/zz/last.md"
    build
    near_miss_hidden acme || { echo "term: $term"; return 1; }
  done
  rm -rf "$T/containment"
  mkdir -p "$T/containment"
  printf -- '- deny x9q\ndeny ++\n' > "$T/containment/zq++.md"
  build
  near_miss_hidden '++'
}

@test "a containment file name that holds what a near-miss line tried to deny is not printed" {
  local line
  for line in '- deny acme' '<!-- deny Acme -->' '| deny | acme corp |'; do
    cp -R "$FIX/." "$T/"
    rm -rf "$T/containment"
    mkdir -p "$T/containment"
    printf '%s\n' "$line" > "$T/containment/acme-corp.md"
    build
    near_miss_hidden acme || { echo "line: $line"; return 1; }
  done
}

@test "a withheld containment file name is given as the file's number in reading order" {
  mkdir -p "$T/containment/deep"
  printf -- '- deny x9q\n' > "$T/containment/deep/acme-corp.md"
  set_deny 'acme'
  build
  near_miss_hidden acme
  [[ $output == *"file number 2 "* ]] || { echo "no file number: $output"; return 1; }
}

# ---- found by the hosted Linux mutation run ----

# build_aliased ALIAS: build, with an os.path.realpath that leaves the symlink ALIAS, and every path
# under it, unresolved (an empty ALIAS: nothing is left unresolved). One directory then has two path
# strings, as under a mount alias or on a filesystem that folds case, on any filesystem.
build_aliased() {
  run python3 -I - "$1" "$TOOL" "$CFG" "$NOW" <<'PY'
import os, runpy, sys
alias, tool = sys.argv[1], sys.argv[2]
resolve = os.path.realpath

def realpath(path, *args, **kwargs):
    full = os.path.abspath(path)
    if alias:
        kept = os.path.abspath(alias)
        if full == kept or full.startswith(kept + os.sep):
            return full
    return resolve(path, *args, **kwargs)

os.path.realpath = realpath
sys.argv = [tool] + sys.argv[3:]
runpy.run_path(tool, run_name="__main__")
PY
}

@test "an output inside containment_dir under a second path string is refused by directory identity alone" {
  mkdir -p "$T/containment/deep"
  ln -s containment "$T/alias"
  # control: the same wrapper with nothing left unresolved lets an ordinary output through
  build_aliased ""
  [ "$status" -eq 0 ] || { echo "control: exit $status: $output"; return 1; }
  [ -f "$OUT" ]
  rm "$OUT"
  # control: so does the wrapper with the alias, for an output that is not under it
  build_aliased "$T/alias"
  [ "$status" -eq 0 ] || { echo "control with the alias: exit $status: $output"; return 1; }
  [ -f "$OUT" ]
  rm "$OUT"
  local ent before after
  for ent in alias/new.html alias/deep/new.html; do
    cfg_set outputs "[\"$ent\"]"
    before=$(snap)
    build_aliased "$T/alias"
    refused outputs || { echo "entry: $ent"; return 1; }
    [ "$output" = "status-brief: outputs entry is an input file or lies inside containment_dir" ] ||
      { echo "entry $ent: other refusal: $output"; return 1; }
    after=$(snap)
    [ "$before" = "$after" ] || { echo "entry $ent: an input changed or a file was written"; return 1; }
    [ ! -e "$T/containment/${ent#alias/}" ] || { echo "entry $ent: wrote into containment_dir"; return 1; }
  done
}

# ---- PR 19 review fix round 1 ----

@test "three-way overlap: a match that starts inside one match and crosses the start of the next leaves no fragment" {
  # By grep's leftmost-longest rule, round one over "foobar-baz" finds "foo" (at 0) and "bar" (at 3).
  # "obar-baz" starts at 2, inside "foo", and crosses the start of "bar"; it cannot be reported in the
  # same round because it overlaps "foo". Masking the first character of every round-one match also
  # masks the "b" of "bar", so a rerun can no longer find "obar-baz". The tail "-baz" must not survive.
  redacts_to 'foo|bar|obar-baz' 'foobar-baz' '[redacted]'
  [[ $PAGE != *"-baz"* ]] || { echo "fragment -baz on the page"; return 1; }
  [[ $PAGE != *baz* ]] || { echo "fragment baz on the page"; return 1; }
  # Same shape with made-up words. Text "zqazqb-xy": z=0 q=1 a=2 z=3 q=4 b=5. Round one: "zqa" at 0
  # (the long term cannot start at 0), then "zqb" at 3. The long term "qazqb-xy" starts at 1, inside
  # "zqa", and crosses the start of "zqb" at 3; masking the "z" of "zqb" hides it from the rerun.
  redacts_to 'zqa|zqb|qazqb-xy' 'zqazqb-xy' '[redacted]'
  [[ $PAGE != *"-xy"* ]] || { echo "fragment -xy on the page"; return 1; }
  [[ $PAGE != *xy* ]] || { echo "fragment xy on the page"; return 1; }
  # The shape the review named, with company-like made-up words.
  redacts_to 'acme|corp|mecorp-eu' 'acmecorp-eu' '[redacted]'
  [[ $PAGE != *"-eu"* ]] || { echo "fragment -eu on the page"; return 1; }
}

@test "GREP_OPTIONS in the caller's environment does not weaken redaction" {
  # The term only matches inside a longer word, so a grep that honours GREP_OPTIONS=-w would stop
  # matching it. If the grep on this host ignores GREP_OPTIONS the test passes on the current tool
  # too; that is fine: it pins the behaviour on hosts whose grep honours it.
  redacts_to 'zqx' 'a zqxb c' 'a [redacted]b c'
  export GREP_OPTIONS=-w
  export GREP_COLOR=always
  export GREP_COLORS=mt=01
  redacts_to 'zqx' 'a zqxb c' 'a [redacted]b c'
  [[ $PAGE != *zqx* ]] || { echo "term on the page with GREP_OPTIONS set"; return 1; }
}

# ---- PR 19 review fix round 1: mutant survivors ----

@test "a four-way overlap chain: a round that finds only a hidden match still leads to the next link" {
  # Text "zqxvkwjyp". Round one finds "zqx" (0) and "vkw" (3). Round two, from the text after the first
  # character of "zqx", finds "qxvkw" (1); it crosses the masked start of "vkw", so it is found only
  # there and masks nothing new. The tool must still go on: the text after the start of "qxvkw" holds
  # "xvkwjy" (2), which starts inside "qxvkw" and ends past every other match. A loop that stops when a
  # round masks nothing new leaves "jyp" instead of "p".
  redacts_to 'zqx|vkw|qxvkw|xvkwjy' 'zqxvkwjyp' '[redacted]p'
  [[ $PAGE != *jy* ]] || { echo "fragment jy on the page"; return 1; }
}

@test "a match that overlaps itself is found at its second start too, and the text after that start is read" {
  # Text "zqzqzqzjyk". "zqzqz" occurs at 0 and, overlapping itself, at 2. Round one finds "zqzqz" (0)
  # and "qzjy" (5). "qzqzjyk" starts at 3, inside both occurrences of "zqzqz"; it hides from the first
  # round, from the text after the start at 0 (where "zqzqz" at 2 comes first), and from the scratch
  # copy (it crosses the masked start of "qzjy"). Only the text after the start at 2 shows it. A
  # starts_of that skips past a whole match never records the start at 2 and leaves the "k".
  redacts_to 'zqzqz|qzjy|qzqzjyk' 'zqzqzqzjyk' '[redacted]'
  [[ $PAGE != *jyk* ]] || { echo "fragment jyk on the page"; return 1; }
}

@test "the locale grep runs in comes from the tool, not from the caller's LC_ALL" {
  utf8_or_skip
  local low up
  low=$(printf 'm\303\274ller-zq')
  up=$(printf 'M\303\234LLER-ZQ')
  export LC_ALL=C LANG=C
  unset LC_CTYPE
  redacts_to "$low" "see $up here" 'see [redacted] here'
  [[ $PAGE != *"$up"* ]] || { echo "capital form on the page"; return 1; }
}

# ---- PR 19 review fix round 2 ----

@test "grep never sees GREP_OPTIONS, GREP_COLOR or GREP_COLORS, whatever grep the host has" {
  # A wrapper grep first on PATH exits 3 if any of the three is set in its environment, else runs
  # the real grep. The tool drops all three today, so this test PASSES today; it exists to kill the
  # mutants that stop dropping one of them on hosts (GNU grep) that ignore these variables anyway.
  local real
  real=$(command -v grep)
  [ -n "$real" ] || skip "no grep on PATH"
  mkdir -p "$T/wrap"
  {
    printf '#!/bin/sh\n'
    printf 'if [ -n "${GREP_OPTIONS+set}" ] || [ -n "${GREP_COLOR+set}" ] || [ -n "${GREP_COLORS+set}" ]; then exit 3; fi\n'
    printf 'exec "%s" "$@"\n' "$real"
  } > "$T/wrap/grep"
  chmod +x "$T/wrap/grep"
  export GREP_OPTIONS=-w
  export GREP_COLOR=always
  export GREP_COLORS=mt=01
  set_deny 'zqx'
  one_field notes 'a zqxb c'
  run env PATH="$T/wrap:$PATH" python3 "$TOOL" "$CFG" "$NOW"
  [ "$status" -eq 0 ] || { echo "exit $status: $output"; return 1; }
  page
  [[ $PAGE == *"<li>a [redacted]b c</li>"* ]] || { echo "not redacted: $(printf '%s' "$PAGE" | grep -o '<li>[^<]*</li>' | head -1)"; return 1; }
  [[ $PAGE != *zqx* ]] || { echo "term on the page"; return 1; }
}

@test "a pattern that can match from every position, like .*term.*, redacts a long line instead of refusing" {
  # 60 plain characters ending in "zq". Today the tool refuses ("too many overlapping matches").
  local line
  line="$(printf '%058d' 0 | tr 0 a)zq"
  [ "${#line}" -eq 60 ]
  redacts_to '.*zq.*' "$line" '[redacted]'
}

@test "\\S*term\\S* on a long path-like token redacts the whole token" {
  local tok
  tok="/srv/x/aa/bb/cc/dd/ee/ff/gg/hh/ii/jj/kk/ll/mm/nn/zq-file"
  [ "${#tok}" -ge 50 ]
  redacts_to '\S*zq\S*' "see $tok for details" 'see [redacted] for details'
  [[ $PAGE != *srv* ]] || { echo "path piece on the page"; return 1; }
  [[ $PAGE != *file* ]] || { echo "file piece on the page"; return 1; }
}

# ---- PR 19 review fix round 2 survivors ----

@test "a hidden match that starts on the last inner position of a two-character match is found" {
  # Pattern zq|xvkw|qxvkwjy on "zqxvkwjy": z0 q1 x2 v3 k4 w5 j6 y7.
  # Round 0 (grep -o, non-overlapping): "zq" [0,2), then from 2 "xvkw" [2,6); "qxvkwjy" [1,8) starts
  # inside "zq" and is skipped. got = {zq, xvkw}. Masked copy: F q F v k w j y (F at 0 and 2).
  # Inner positions: zq {1} (e-1 = 1, its only one), xvkw {3,4,5}.
  # Round 1 (as is): suffixes 1, 3, 4, 5. Suffix 1 = "qxvkwjy": "qxvkwjy" at 0, found. Result: one
  # [redacted].
  # Mutant "suffix taken one character before the position" feeds [t-1:]: for t=1 the whole line
  # "zqxvkwjy": "zq" at 0, then "xvkw" at 2, and "qxvkwjy" overlaps "zq", so it is never reported; the
  # suffixes of xvkw start at 2, 3, 4 and do not hold position 1. Nothing new, so the loop ends with
  # "jy" left on the page.
  # Mutant "suffix positions stop one before the match end" (range(s+1, e-1)): for "zq" that range is
  # empty, so position 1 is never fed at all; same end result.
  redacts_to 'zq|xvkw|qxvkwjy' 'zqxvkwjy' '[redacted]'
  [[ $PAGE != *jy* ]] || { echo "fragment jy on the page"; return 1; }
}

