#!/usr/bin/env bats
# libexec/crewkit-node-stack: `crewkit node stack render [--pins FILE] [--template FILE]` and
# `crewkit node stack check [--pins FILE]`. The container stack a node runs, as files only: the pins
# file docker/node-stack.env (two images, each NAME@sha256:<64 lowercase hex> or UNPINNED) and the
# compose template docker/node-stack.compose.yml. Nothing here runs docker or tailscale.
#
# Exit codes: 0 done; 1 the template could not be read or the output could not be written; 64 usage; 65 bad data (the pins file or the template); 78 an image is UNPINNED
# (render only; check says `warn` and exits 0). Stdout is empty on every non-zero exit, except that
# check prints its FAIL line there.
#
# Every test runs in the temp HOME of ck_setup. Pins and templates are files under $BATS_TEST_TMPDIR;
# only the placeholder names example/tailnet-image and example/crew-image and made-up digits are used.

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers

TN=example/tailnet-image
CN=example/crew-image

setup() {
  ck_setup
  D=$BATS_TEST_TMPDIR/ns
  mkdir -p "$D"
  PINS=$D/pins.env
  TPL=$D/stack.yml
  HA=$(hex64 a)
  HB=$(hex64 b)
  TD="$TN@sha256:$HA"
  CD="$CN@sha256:$HB"
  pins "$TD" "$CD"
  tpl
}

# pins TAILNET_VALUE CREW_VALUE: the pins file with those two values.
pins() { printf 'NODE_STACK_TAILNET_IMAGE=%s\nNODE_STACK_CREW_IMAGE=%s\n' "$1" "$2" > "$PINS"; }

# tpl [LINE...]: the good template, with each LINE added (indented) to the crew service.
tpl() {
  {
    cat <<'EOF'
# node stack: a userspace tailnet sidecar and the crew container in one network namespace.   
services:
  tailnet:
    image: ${NODE_STACK_TAILNET_IMAGE}
    environment:
      - TS_USERSPACE=true
    volumes:
      - tailnet-state:/var/lib/tailscale
  crew:
    image: ${NODE_STACK_CREW_IMAGE}
    network_mode: "service:tailnet"
EOF
    if (($#)); then printf '    %s\n' "$@"; fi
    cat <<'EOF'
    volumes:
      - crew-home:/home/crew
volumes:
  tailnet-state:
  crew-home:
EOF
  } > "$TPL"
}

render() { run -"$1" --separate-stderr ck node stack render "${@:2}"; }
nscheck() { run -"$1" --separate-stderr ck node stack check "${@:2}"; }

# rr: render with the test's pins and template.
rr() { render "$1" --pins "$PINS" --template "$TPL"; }

# expected_render: what render must print for the test's template and the two good values.
expected_render() {
  local t=$1 c=$2
  sed -e "s|\${NODE_STACK_TAILNET_IMAGE}|$t|g" -e "s|\${NODE_STACK_CREW_IMAGE}|$c|g" "$TPL" > "$D/expected.yml"
}

# bad_pins TEXT [LINE]: both verbs refuse a pins file holding exactly TEXT: one FAIL line for check
# (65); for render (65, run last, so $stderr is render's) nothing on stdout and a reason on stderr,
# with `line LINE` when LINE is given.
bad_pins() {
  printf '%s' "$1" > "$PINS"
  nscheck 65 --pins "$PINS"
  [[ $output == "FAIL node-stack: "* ]]
  [ "$(wc -l <<<"$output" | tr -d ' ')" -eq 1 ]
  rr 65
  [ -z "$output" ]
  [ -n "$stderr" ]
  if [[ -n ${2:-} ]]; then [[ $stderr == *"line $2"* ]] || { echo "stderr: $stderr"; return 1; }; fi
}

# bad_tpl NAME LINE...: the template with those lines is refused: 65, stdout empty, NAME on stderr.
bad_tpl() {
  local name=$1
  shift
  tpl "$@"
  rr 65
  [ -z "$output" ]
  [[ $stderr == *"$name"* ]] || { echo "stderr: $stderr"; return 1; }
}

# --- render ------------------------------------------------------------------------------------

@test "render: prints the template with the two pinned values, byte for byte" {
  ck node stack render --pins "$PINS" --template "$TPL" > "$D/out"
  expected_render "$TD" "$CD"
  cmp "$D/out" "$D/expected.yml"
  [ "$(grep -c "$HA" "$D/out")" -eq 1 ]
  [ "$(grep -c "$HB" "$D/out")" -eq 1 ]
}

@test "render: exit 0, nothing on stderr" {
  rr 0
  [ -n "$output" ]
  [ -z "$stderr" ]
}

@test "render: a template with no final newline comes out with none" {
  printf 'volumes:\nservices:\n  tailnet:\n    image: ${NODE_STACK_TAILNET_IMAGE}\n    environment:\n      - TS_USERSPACE=true\n  crew:\n    image: ${NODE_STACK_CREW_IMAGE}\n    network_mode: "service:tailnet"' > "$TPL"
  ck node stack render --pins "$PINS" --template "$TPL" > "$D/out"
  expected_render "$TD" "$CD"
  cmp "$D/out" "$D/expected.yml"
}

@test "render: a registry host with a port in the name is a good value" {
  pins "example.test:5000/$TN@sha256:$HA" "example.test:5000/$CN@sha256:$HB"
  ck node stack render --pins "$PINS" --template "$TPL" > "$D/out"
  expected_render "example.test:5000/$TN@sha256:$HA" "example.test:5000/$CN@sha256:$HB"
  cmp "$D/out" "$D/expected.yml"
}

@test "render: comments and blank lines in the pins file are fine" {
  { echo '# the two images'; echo; printf 'NODE_STACK_CREW_IMAGE=%s\n\n# and the other\n' "$CD"; printf 'NODE_STACK_TAILNET_IMAGE=%s\n' "$TD"; } > "$PINS"
  ck node stack render --pins "$PINS" --template "$TPL" > "$D/out"
  expected_render "$TD" "$CD"
  cmp "$D/out" "$D/expected.yml"
}

@test "render: with no options it reads docker/node-stack.env and docker/node-stack.compose.yml of the tree" {
  mkdir -p "$TREE/docker"
  cp "$PINS" "$TREE/docker/node-stack.env"
  cp "$TPL" "$TREE/docker/node-stack.compose.yml"
  ck node stack render > "$D/out"
  expected_render "$TD" "$CD"
  cmp "$D/out" "$D/expected.yml"
}

@test "render: --pins alone reads the tree's template, --template alone reads the tree's pins" {
  mkdir -p "$TREE/docker"
  cp "$PINS" "$TREE/docker/node-stack.env"
  cp "$TPL" "$TREE/docker/node-stack.compose.yml"
  pins "$TN@sha256:$(hex64 c)" "$CN@sha256:$(hex64 d)"
  ck node stack render --pins "$PINS" > "$D/out"
  expected_render "$TN@sha256:$(hex64 c)" "$CN@sha256:$(hex64 d)"
  cmp "$D/out" "$D/expected.yml"
  { echo '# other'; cat "$TPL"; } > "$D/other.yml"
  ck node stack render --template "$D/other.yml" > "$D/out2"
  cp "$D/other.yml" "$TPL"
  expected_render "$TD" "$CD"
  cmp "$D/out2" "$D/expected.yml"
}

@test "render: the options may come in either order" {
  ck node stack render --template "$TPL" --pins "$PINS" > "$D/out"
  expected_render "$TD" "$CD"
  cmp "$D/out" "$D/expected.yml"
}

@test "render: the checked-in template, with good pins, renders with no variable left" {
  run -0 --separate-stderr ck node stack render --pins "$PINS" --template "$REPO/docker/node-stack.compose.yml"
  [[ $output == *"$TD"* ]]
  [[ $output == *"$CD"* ]]
  [[ $output != *'${'* ]]
}

@test "render: both images UNPINNED is 78, stdout empty, stderr says not pinned yet and names both keys" {
  pins UNPINNED UNPINNED
  rr 78
  [ -z "$output" ]
  [[ $stderr == *"not pinned yet"* ]]
  [[ $stderr == *NODE_STACK_TAILNET_IMAGE* ]]
  [[ $stderr == *NODE_STACK_CREW_IMAGE* ]]
}

@test "render: only the tailnet image UNPINNED is 78 and names only that key" {
  pins UNPINNED "$CD"
  rr 78
  [ -z "$output" ]
  [[ $stderr == *"not pinned yet"* ]]
  [[ $stderr == *NODE_STACK_TAILNET_IMAGE* ]]
  [[ $stderr != *NODE_STACK_CREW_IMAGE* ]]
}

@test "render: only the crew image UNPINNED is 78 and names only that key" {
  pins "$TD" UNPINNED
  rr 78
  [ -z "$output" ]
  [[ $stderr == *"not pinned yet"* ]]
  [[ $stderr == *NODE_STACK_CREW_IMAGE* ]]
  [[ $stderr != *NODE_STACK_TAILNET_IMAGE* ]]
}

# --- the pins file, refused by render and by check ---------------------------------------------

@test "pins: a missing pins file is 65 for both verbs" {
  rm "$PINS"
  rr 65
  [ -z "$output" ]
  [ -n "$stderr" ]
  nscheck 65 --pins "$PINS"
  [[ $output == "FAIL node-stack: "* ]]
}

@test "pins: an unreadable pins file is 65 for both verbs" {
  [ "$(id -u)" -ne 0 ] || skip "root reads every file"
  chmod 000 "$PINS"
  rr 65
  [ -z "$output" ]
  nscheck 65 --pins "$PINS"
  [[ $output == "FAIL node-stack: "* ]]
}

@test "pins: a directory in place of the pins file is 65" {
  rm "$PINS"
  mkdir "$PINS"
  rr 65
  [ -z "$output" ]
  nscheck 65 --pins "$PINS"
}

@test "pins: an empty pins file is 65 (both keys are missing)" {
  bad_pins ''
}

@test "pins: a line that is not KEY=VALUE is 65, naming the line" {
  bad_pins "NODE_STACK_TAILNET_IMAGE=$TD
this is not a pin
NODE_STACK_CREW_IMAGE=$CD
" 2
}

@test "pins: a duplicate key is 65, naming the key" {
  bad_pins "NODE_STACK_TAILNET_IMAGE=$TD
NODE_STACK_CREW_IMAGE=$CD
NODE_STACK_TAILNET_IMAGE=$TD
"
  [[ $stderr == *NODE_STACK_TAILNET_IMAGE* ]]
}

@test "pins: an unknown key is 65, naming the key and the line" {
  bad_pins "NODE_STACK_TAILNET_IMAGE=$TD
NODE_STACK_CREW_IMAGE=$CD
NODE_STACK_EXTRA_IMAGE=$CD
" 3
  [[ $stderr == *NODE_STACK_EXTRA_IMAGE* ]]
}

@test "pins: a missing key is 65, naming the key" {
  bad_pins "NODE_STACK_TAILNET_IMAGE=$TD
"
  [[ $stderr == *NODE_STACK_CREW_IMAGE* ]]
  bad_pins "NODE_STACK_CREW_IMAGE=$CD
"
  [[ $stderr == *NODE_STACK_TAILNET_IMAGE* ]]
}

@test "pins: a tag in place of a digest is 65, naming the line" {
  bad_pins "NODE_STACK_TAILNET_IMAGE=$TN:1.2.3
NODE_STACK_CREW_IMAGE=$CD
" 1
  bad_pins "NODE_STACK_TAILNET_IMAGE=$TD
NODE_STACK_CREW_IMAGE=$CN:latest
" 2
}

@test "pins: a tag next to a digest is 65 (no tag at all)" {
  bad_pins "NODE_STACK_TAILNET_IMAGE=$TN:1.2.3@sha256:$HA
NODE_STACK_CREW_IMAGE=$CD
" 1
}

@test "pins: a bare name, an empty value and a lowercase unpinned are 65" {
  bad_pins "NODE_STACK_TAILNET_IMAGE=$TN
NODE_STACK_CREW_IMAGE=$CD
" 1
  bad_pins "NODE_STACK_TAILNET_IMAGE=
NODE_STACK_CREW_IMAGE=$CD
" 1
  bad_pins "NODE_STACK_TAILNET_IMAGE=unpinned
NODE_STACK_CREW_IMAGE=$CD
" 1
}

@test "pins: an uppercase hash is 65, and check does not print it" {
  local up
  up=$(hex64 A)
  bad_pins "NODE_STACK_TAILNET_IMAGE=$TN@sha256:$up
NODE_STACK_CREW_IMAGE=$CD
" 1
  nscheck 65 --pins "$PINS"
  [[ $output != *"$up"* ]]
  [[ $stderr != *"$up"* ]]
}

@test "pins: a short hash and a long hash are 65" {
  bad_pins "NODE_STACK_TAILNET_IMAGE=$TN@sha256:${HA:0:63}
NODE_STACK_CREW_IMAGE=$CD
" 1
  bad_pins "NODE_STACK_TAILNET_IMAGE=$TD
NODE_STACK_CREW_IMAGE=$CN@sha256:${HB}b
" 2
}

@test "pins: a hash that is not hex, or another algorithm, is 65" {
  bad_pins "NODE_STACK_TAILNET_IMAGE=$TN@sha256:$(hex64 g)
NODE_STACK_CREW_IMAGE=$CD
" 1
  bad_pins "NODE_STACK_TAILNET_IMAGE=$TN@sha512:$HA
NODE_STACK_CREW_IMAGE=$CD
" 1
}

@test "pins: an uppercase name is 65" {
  bad_pins "NODE_STACK_TAILNET_IMAGE=Example/Tailnet-Image@sha256:$HA
NODE_STACK_CREW_IMAGE=$CD
" 1
}

@test "pins: CR line endings are 65" {
  bad_pins "$(printf 'NODE_STACK_TAILNET_IMAGE=%s\r\nNODE_STACK_CREW_IMAGE=%s\r\n' "$TD" "$CD")
"
}

@test "pins: a value with trailing space is 65, naming the line" {
  bad_pins "NODE_STACK_TAILNET_IMAGE=$TD
NODE_STACK_CREW_IMAGE=$CD 
" 2
  bad_pins "NODE_STACK_TAILNET_IMAGE=UNPINNED 
NODE_STACK_CREW_IMAGE=$CD
" 1
}

@test "pins: a value with leading space, or a key with space around the =, is 65" {
  bad_pins "NODE_STACK_TAILNET_IMAGE= $TD
NODE_STACK_CREW_IMAGE=$CD
" 1
  bad_pins "NODE_STACK_TAILNET_IMAGE = $TD
NODE_STACK_CREW_IMAGE=$CD
" 1
}

@test "pins: a malformed line wins over an UNPINNED one (65, not 78)" {
  bad_pins "NODE_STACK_TAILNET_IMAGE=UNPINNED
NODE_STACK_CREW_IMAGE=$CN:latest
" 2
}

# --- the template, refused by render ------------------------------------------------------------

@test "template: a missing template is 65, stdout empty" {
  rm "$TPL"
  rr 65
  [ -z "$output" ]
  [ -n "$stderr" ]
}

@test "template: an unreadable template is 65, stdout empty" {
  [ "$(id -u)" -ne 0 ] || skip "root reads every file"
  chmod 000 "$TPL"
  rr 65
  [ -z "$output" ]
}

@test "template: a variable left after substitution is 65, naming it" {
  bad_tpl NODE_STACK_OTHER 'environment: ${NODE_STACK_OTHER}'
}

@test "template: a variable with a default is 65, naming it" {
  bad_tpl SOMETHING 'command: ${SOMETHING:-x}'
}

@test "template: privileged is 65, naming it" {
  bad_tpl privileged 'privileged: true'
}

@test "template: network_mode host is 65, naming it, quoted or not" {
  # "network_mode: host" and not just the key: the crew service's own network_mode text names the key too
  bad_tpl "network_mode: host" 'network_mode: host'
  bad_tpl "network_mode: host" 'network_mode: "host"'
}

@test "template: devices is 65, naming it" {
  bad_tpl devices 'devices:' '  - /dev/net/tun:/dev/net/tun'
}

@test "template: cap_add is 65, naming it" {
  bad_tpl cap_add 'cap_add:' '  - NET_ADMIN'
}

@test "template: pid host and ipc host are 65, naming them" {
  bad_tpl pid 'pid: host'
  bad_tpl ipc 'ipc: host'
}

@test "template: the docker socket is 65, by its usual path and by any other" {
  bad_tpl docker.sock 'volumes:' '  - /var/run/docker.sock:/var/run/docker.sock'
  bad_tpl docker.sock 'volumes:' '  - /run/docker.sock:/sock'
}

@test "template: a host-path mount is 65, absolute, relative or under home" {
  bad_tpl /srv/data 'volumes:' '  - /srv/data:/data'
  bad_tpl ./data 'volumes:' '  - ./data:/data'
  bad_tpl ../data 'volumes:' '  - ../data:/data'
  bad_tpl '~/data' 'volumes:' '  - ~/data:/data'
}

@test "template: :latest anywhere is 65, naming it" {
  bad_tpl :latest 'command: echo example/crew-image:latest'
}

@test "template: a literal image is 65, tag, digest or bare" {
  bad_tpl example/crew-image 'image: example/crew-image'
  bad_tpl example/crew-image "image: example/crew-image@sha256:$HA"
  bad_tpl example/crew-image 'image: example/crew-image:1.2.3'
}

@test "template: a literal image in a third service is 65" {
  tpl
  printf '  extra:\n    image: example/crew-image@sha256:%s\n' "$HA" >> "$TPL"
  rr 65
  [ -z "$output" ]
  [[ $stderr == *example/crew-image* ]]
}

@test "template: env_file is 65, naming it" {
  bad_tpl env_file 'env_file: ./secrets.env'
}

@test "template: ports is 65, naming it" {
  bad_tpl ports 'ports:' '  - "8080:80"'
}

@test "template: the good template (named volumes only) is not refused" {
  rr 0
}

# --- check -------------------------------------------------------------------------------------

@test "check: both images pinned is one ok line, exit 0, and never a digest" {
  nscheck 0 --pins "$PINS"
  [ "$output" = "ok node-stack: pinned (2 images)" ]
  [[ $output != *"$HA"* && $output != *"$HB"* ]]
  [[ $stderr != *"$HA"* && $stderr != *"$HB"* ]]
}

@test "check: both UNPINNED is a warn line naming (tailnet, crew), exit 0" {
  pins UNPINNED UNPINNED
  nscheck 0 --pins "$PINS"
  [ "$output" = "warn node-stack: not pinned yet (tailnet, crew)" ]
}

@test "check: only the tailnet image UNPINNED names (tailnet), never prints the other digest" {
  pins UNPINNED "$CD"
  nscheck 0 --pins "$PINS"
  [ "$output" = "warn node-stack: not pinned yet (tailnet)" ]
  [[ $output != *"$HB"* ]]
}

@test "check: only the crew image UNPINNED names (crew), never prints the other digest" {
  pins "$TD" UNPINNED
  nscheck 0 --pins "$PINS"
  [ "$output" = "warn node-stack: not pinned yet (crew)" ]
  [[ $output != *"$HA"* ]]
}

@test "check: never prints ok for an UNPINNED image" {
  local t c
  for t in UNPINNED "$TD"; do
    for c in UNPINNED "$CD"; do
      [[ $t == UNPINNED || $c == UNPINNED ]] || continue
      pins "$t" "$c"
      nscheck 0 --pins "$PINS"
      [[ $output != ok* ]]
      [[ $output == "warn node-stack: not pinned yet ("* ]]
    done
  done
}

@test "check: the pins file's key order does not change the line" {
  printf 'NODE_STACK_CREW_IMAGE=UNPINNED\nNODE_STACK_TAILNET_IMAGE=UNPINNED\n' > "$PINS"
  nscheck 0 --pins "$PINS"
  [ "$output" = "warn node-stack: not pinned yet (tailnet, crew)" ]
}

@test "check: reads docker/node-stack.env of the tree with no option" {
  mkdir -p "$TREE/docker"
  cp "$PINS" "$TREE/docker/node-stack.env"
  nscheck 0
  [ "$output" = "ok node-stack: pinned (2 images)" ]
}

@test "check: a bad pins file is one FAIL line, exit 65, nothing else on stdout" {
  printf 'NODE_STACK_TAILNET_IMAGE=%s\nNODE_STACK_CREW_IMAGE=%s\n' "$TD" "$CN:latest" > "$PINS"
  nscheck 65 --pins "$PINS"
  [[ $output == "FAIL node-stack: "* ]]
  [ "$(wc -l <<<"$output" | tr -d ' ')" -eq 1 ]
  [[ $output != *"$HA"* ]]
}

@test "check: does not read the template" {
  rm "$TPL"
  nscheck 0 --pins "$PINS"
  [ "$output" = "ok node-stack: pinned (2 images)" ]
}

# --- usage ------------------------------------------------------------------------------------

@test "usage: node stack with no word, or an unknown word, is 64 with nothing on stdout" {
  run -64 --separate-stderr ck node stack
  [ -z "$output" ]
  run -64 --separate-stderr ck node stack frob
  [ -z "$output" ]
}

@test "usage: render refuses an unknown option, 64, stdout empty" {
  render 64 --frob
  [ -z "$output" ]
  render 64 --pins "$PINS" --frob "$TPL"
  [ -z "$output" ]
  render 64 --pins="$PINS"
  [ -z "$output" ]
}

@test "usage: render refuses a repeated option, 64, stdout empty" {
  render 64 --pins "$PINS" --pins "$PINS" --template "$TPL"
  [ -z "$output" ]
  render 64 --pins "$PINS" --template "$TPL" --template "$TPL"
  [ -z "$output" ]
}

@test "usage: render refuses an option without a value, 64, stdout empty" {
  render 64 --pins
  [ -z "$output" ]
  render 64 --template
  [ -z "$output" ]
  render 64 --template "$TPL" --pins
  [ -z "$output" ]
}

@test "usage: render refuses extra arguments, 64, stdout empty" {
  render 64 --pins "$PINS" --template "$TPL" extra
  [ -z "$output" ]
  render 64 extra
  [ -z "$output" ]
}

@test "usage: check refuses an unknown option, and --template is one, 64, stdout empty" {
  nscheck 64 --frob
  [ -z "$output" ]
  nscheck 64 --template "$TPL"
  [ -z "$output" ]
}

@test "usage: check refuses a repeated option, a missing value and extra arguments, 64, stdout empty" {
  nscheck 64 --pins "$PINS" --pins "$PINS"
  [ -z "$output" ]
  nscheck 64 --pins
  [ -z "$output" ]
  nscheck 64 --pins "$PINS" extra
  [ -z "$output" ]
  nscheck 64 extra
  [ -z "$output" ]
}

@test "usage: a usage error is 64 even when the pins file is bad" {
  printf 'junk\n' > "$PINS"
  render 64 --pins "$PINS" --template "$TPL" extra
  [ -z "$output" ]
  nscheck 64 --pins "$PINS" extra
  [ -z "$output" ]
}

# --- nothing runs ------------------------------------------------------------------------------

@test "neither verb runs docker, docker-compose or tailscale" {
  local t
  for t in docker docker-compose tailscale; do
    printf '#!/bin/sh\necho "%s $*" >> "%s/calls.log"\nexit 1\n' "$t" "$D" > "$BATS_TEST_TMPDIR/bin/$t"
    chmod +x "$BATS_TEST_TMPDIR/bin/$t"
  done
  rr 0
  nscheck 0 --pins "$PINS"
  pins UNPINNED UNPINNED
  rr 78
  [ ! -e "$D/calls.log" ]
}

@test "neither verb writes: the pins file and the template are byte for byte as they were" {
  cp "$PINS" "$D/pins.before"
  cp "$TPL" "$D/tpl.before"
  rr 0
  nscheck 0 --pins "$PINS"
  cmp "$PINS" "$D/pins.before"
  cmp "$TPL" "$D/tpl.before"
}

# --- the checked-in files ----------------------------------------------------------------------

@test "tree: docker/node-stack.env is all UNPINNED today" {
  [ "$(grep -cE '^NODE_STACK_(TAILNET|CREW)_IMAGE=UNPINNED$' "$REPO/docker/node-stack.env")" -eq 2 ]
  [ "$(grep -cvE '^(NODE_STACK_(TAILNET|CREW)_IMAGE=UNPINNED|#.*)$|^$' "$REPO/docker/node-stack.env" || true)" -eq 0 ]
}

@test "tree: check on the checked-in files is the warn line, exit 0" {
  ln -s "$REPO/docker" "$TREE/docker"
  nscheck 0
  [ "$output" = "warn node-stack: not pinned yet (tailnet, crew)" ]
}

@test "tree: render on the checked-in files is 78, stdout empty, not pinned yet" {
  ln -s "$REPO/docker" "$TREE/docker"
  render 78
  [ -z "$output" ]
  [[ $stderr == *"not pinned yet"* ]]
}

# --- gaps closed after the first mutation run ----------------------------------------------------

@test "pins: a CR in a comment line is 65, and both verbs say it is a CR line ending" {
  printf '# the images\r\nNODE_STACK_TAILNET_IMAGE=%s\nNODE_STACK_CREW_IMAGE=%s\n' "$TD" "$CD" > "$PINS"
  nscheck 65 --pins "$PINS"
  [[ $output == "FAIL node-stack: "* ]]
  [[ $output == *"CR line ending"* ]]
  rr 65
  [ -z "$output" ]
  [[ $stderr == *"CR line ending"* ]]
  [[ $stderr == *"line 1"* ]]
}

@test "pins: a CR on a data line is 65, and both verbs say it is a CR line ending" {
  printf '# the images\nNODE_STACK_TAILNET_IMAGE=%s\r\nNODE_STACK_CREW_IMAGE=%s\n' "$TD" "$CD" > "$PINS"
  nscheck 65 --pins "$PINS"
  [[ $output == "FAIL node-stack: "* ]]
  [[ $output == *"CR line ending"* ]]
  rr 65
  [ -z "$output" ]
  [[ $stderr == *"CR line ending"* ]]
  [[ $stderr == *"line 2"* ]]
}

@test "pins: error text never carries a digest, for check or for render" {
  local hc i text
  hc=$(hex64 c)
  for i in 1 2 3 4; do
    case $i in
      1) text=$(printf '%s\n' "NODE_STACK_TAILNET_IMAGE=$TD" "NODE_STACK_CREW_IMAGE=$CD" "NODE_STACK_CREW_IMAGE=$CN@sha256:$hc") ;;
      2) text=$(printf '%s\n' "NODE_STACK_TAILNET_IMAGE=$TD" "NODE_STACK_CREW_IMAGE=$CD" "$CN@sha256:$hc") ;;
      3) text=$(printf '%s\n' "NODE_STACK_TAILNET_IMAGE=$TD" "NODE_STACK_CREW_IMAGE=$CD" "NODE_STACK_EXTRA_IMAGE=$CN@sha256:$hc") ;;
      4) text=$(printf '%s\n' "NODE_STACK_TAILNET_IMAGE=$TN:1.2.3@sha256:$hc" "NODE_STACK_CREW_IMAGE=$CD") ;;
    esac
    printf '%s\n' "$text" > "$PINS"
    nscheck 65 --pins "$PINS"
    [[ $output == "FAIL node-stack: "* ]]
    [[ $output != *"$hc"* ]] || { echo "case $i: output carries the digest"; return 1; }
    [[ $stderr != *"$hc"* ]] || { echo "case $i: check stderr carries the digest"; return 1; }
    rr 65
    [ -z "$output" ]
    [ -n "$stderr" ]
    [[ $stderr != *"$hc"* ]] || { echo "case $i: render stderr carries the digest"; return 1; }
  done
}

@test "render: a variable used twice in the template is replaced at both places" {
  # shellcheck disable=SC2016  # the text ${...} is what the template holds
  printf 'volumes:\nservices:\n  tailnet:\n    image: ${NODE_STACK_TAILNET_IMAGE}\n    # ${NODE_STACK_TAILNET_IMAGE}\n    environment:\n      - TS_USERSPACE=true\n  crew:\n    image: ${NODE_STACK_CREW_IMAGE}\n    # ${NODE_STACK_CREW_IMAGE} ${NODE_STACK_CREW_IMAGE}\n    network_mode: "service:tailnet"\n' > "$TPL"
  ck node stack render --pins "$PINS" --template "$TPL" > "$D/out"
  expected_render "$TD" "$CD"
  cmp "$D/out" "$D/expected.yml"
  [ "$(grep -o "$HA" "$D/out" | wc -l | tr -d ' ')" -eq 2 ]
  [ "$(grep -o "$HB" "$D/out" | wc -l | tr -d ' ')" -eq 3 ]
  [[ $(cat "$D/out") != *'${'* ]]
}

@test "template: the docker socket named outside a mount line is 65, naming it" {
  bad_tpl docker.sock 'environment:' '  - DOCKER_HOST=unix:///var/run/docker.sock'
  bad_tpl docker.sock 'command: ls /run/docker.sock'
}

@test "template: a long-form volume with a host-path source is 65, naming source" {
  bad_tpl source 'volumes:' '  - type: volume' '    source: /srv/data' '    target: /data'
  bad_tpl source 'volumes:' '  - type: volume' '    source: ./data' '    target: /data'
  bad_tpl source 'volumes:' '  - type: volume' '    source: "~/data"' '    target: /data'
}

@test "template: a long-form volume of type bind is 65, naming the bind mount" {
  bad_tpl "bind mount" 'volumes:' '  - type: bind' '    target: /data'
  bad_tpl "bind mount" 'volumes:' '  - type: "bind"' '    target: /data'
}

@test "template: an image value with trailing whitespace is not refused when it is one of the two variables" {
  # shellcheck disable=SC2016  # the text ${...} is what the template holds
  printf 'volumes:\nservices:\n  tailnet:\n    image: ${NODE_STACK_TAILNET_IMAGE}  \n    environment:\n      - TS_USERSPACE=true\n  crew:\n    image: ${NODE_STACK_CREW_IMAGE}\t\n    network_mode: "service:tailnet"\n' > "$TPL"
  ck node stack render --pins "$PINS" --template "$TPL" > "$D/out"
  expected_render "$TD" "$CD"
  cmp "$D/out" "$D/expected.yml"
}

# --- the template is an allowlist ------------------------------------------------------------------
#
# The template grammar is a strict subset of YAML, one shape per line (indent in steps of two):
#   comment or blank line; `services:` and `volumes:` at the top; a service `  NAME:`; under it
#   `    image: ${VAR}` (one of the two variables), `    network_mode: "service:NAME"`,
#   `    environment:` with `      - TS_USERSPACE=true` items only, `    volumes:` with
#   `      - NAME:/ABS/PATH` items whose NAME is declared at the top level; under the top-level
#   volumes block a bare `  NAME:` with nothing below it. Every other line is refused.

# tplsub OLD NEW: the test's template with the first OLD replaced by NEW (OLD must be there).
tplsub() {
  local t
  t=$(cat "$TPL"; printf x)
  t=${t%x}
  [[ $t == *"$1"* ]] || { echo "not in the template: $1"; return 1; }
  printf '%s' "${t/"$1"/$2}" > "$TPL"
}

# tplapp TEXT: TEXT added at the end of the template, as is.
tplapp() { printf '%s' "$1" >> "$TPL"; }

# refused: render of the test's template is 65, stdout empty, "the template refuses" on stderr.
refused() {
  rr 65 || return 1
  [ -z "$output" ] || return 1
  [[ $stderr == *"the template refuses"* ]] || { echo "stderr: $stderr"; return 1; }
}

@test "allowlist: a bare dot or two dots as a bind source is 65" {
  tplsub '- crew-home:/home/crew' '- .:/home/crew'
  refused
  tpl
  tplsub '- crew-home:/home/crew' '- ..:/home/crew'
  refused
  tpl
  tplsub '- crew-home:/home/crew' $'- type: volume\n        source: .\n        target: /x'
  refused
  tpl
  tplsub '- crew-home:/home/crew' $'- type: volume\n        source: ..\n        target: /x'
  refused
}

@test "allowlist: a host bind made through a named volume's driver options is 65" {
  tplapp $'    driver_opts:\n      type: none\n      o: bind\n      device: /\n'
  refused
  tpl
  tplapp $'    driver: local\n'
  refused
  tpl
  tplapp $'    external: true\n'
  refused
}

@test "allowlist: flow style, escaped keys, block scalars and tags are 65" {
  tpl 'extra: {image: busybox}'
  refused
  tpl 'volumes: ["/:/host"]'
  refused
  tpl '"privil\x65ged": true'
  refused
  tpl 'network_mode: "hos\x74"'
  refused
  tpl '"im\x61ge": busybox'
  refused
  tpl 'pid: >-' 'host'
  refused
  tpl 'network_mode: !!str host'
  refused
  tpl 'pid: &p host'
  refused
  tpl 'command: |' 'ls'
  refused
}

@test "allowlist: the keys the contract forbids, and their close neighbours, are 65" {
  local k
  for k in 'group_add:' 'dns: 8.8.8.8' 'dns_search: example.test' 'extra_hosts:' 'sysctls:' 'user: root' \
    'security_opt:' 'userns_mode: host' 'uts: host' 'cgroup: host' 'cgroup_parent: x' 'volumes_from:' \
    'build: .' 'extends:' 'privileged: false' 'cap_drop:' 'command: ls' 'entrypoint: sh' 'restart: always' \
    'labels:' 'networks:' 'expose:' 'healthcheck:' 'tmpfs: /tmp' 'init: true' 'devices:' 'ports:' 'env_file: x'; do
    tpl "$k"
    refused || { echo "not refused: $k"; return 1; }
  done
}

@test "allowlist: a second image, network_mode, environment or volumes key in one service is 65" {
  tpl 'image: ${NODE_STACK_CREW_IMAGE}'
  refused
  tpl 'network_mode: "service:tailnet"'
  refused
}

@test "allowlist: a network_mode other than service:NAME is 65" {
  tplsub 'network_mode: "service:tailnet"' 'network_mode: bridge'
  refused
  tpl
  tplsub 'network_mode: "service:tailnet"' 'network_mode: "container:abc"'
  refused
  tpl
  tplsub 'network_mode: "service:tailnet"' 'network_mode: none'
  refused
}

@test "allowlist: an environment entry other than TS_USERSPACE=true is 65, the route and DNS ones among them" {
  local e
  for e in 'TS_USERSPACE=false' 'TS_ROUTES=example-routes' 'TS_EXTRA_ARGS=--accept-routes' 'TS_EXTRA_ARGS=--advertise-exit-node' \
    'TS_ACCEPT_DNS=true' 'TS_AUTHKEY=x' 'FOO=bar' 'TS_USERSPACE'; do
    tpl
    tplsub '- TS_USERSPACE=true' "- TS_USERSPACE=true"$'\n'"      - $e"
    refused || { echo "not refused: $e"; return 1; }
  done
}

@test "allowlist: a volume item must be NAME:/abs/path with a declared NAME" {
  local v
  for v in 'ghost:/home/crew' 'crew-home:home/crew' 'crew-home:/home/../etc' 'crew-home:/home/crew:ro' \
    'crew-home:/' 'crew-home' 'crew-home:' '/crew-home:/x' 'crew-home:/home/cr ew' '$HOME:/x' 'Crew-Home:/x'; do
    tpl
    tplsub '- crew-home:/home/crew' "- $v"
    refused || { echo "not refused: $v"; return 1; }
  done
}

@test "allowlist: a top-level key other than services and volumes is 65" {
  tplapp $'networks:\n  default:\n'
  refused
  tpl
  tplapp $'include:\n  - other.yml\n'
  refused
  tpl
  tplapp $'x-extra: 1\n'
  refused
  tpl
  tplapp $'configs:\n  c:\n'
  refused
}

@test "allowlist: a tab, an odd indent, trailing blanks off an image line and a stray line are 65" {
  tplsub $'\n  crew:\n' $'\n\tcrew:\n'
  refused
  tpl
  tplsub '    network_mode:' '   network_mode:'
  refused
  tpl
  tplsub 'network_mode: "service:tailnet"' $'network_mode: "service:tailnet"   '
  refused
  tpl
  tplapp $'stray words\n'
  refused
  tpl
  tplapp $'  - dangling\n'
  refused
}

@test "allowlist: a carriage return, a control byte or a byte above ASCII in the template is 65" {
  tplapp $'# note\r\n'
  refused
  tpl
  tplapp $'# note \001\n'
  refused
  tpl
  tplapp $'# caf\303\251\n'
  refused
}

@test "allowlist: a NUL byte in the template is 65, not dropped" {
  tpl
  printf '# a\000b\n' >> "$TPL"
  refused
}

@test "allowlist: a service with no image, or an image line outside a service, is 65" {
  tplsub '    image: ${NODE_STACK_CREW_IMAGE}'$'\n' ''
  refused
  tpl
  tplapp $'image: ${NODE_STACK_CREW_IMAGE}\n'
  refused
}

@test "allowlist: comments stay free text, and the good template still renders" {
  tplsub '# node stack' '# node stack, and a note: keys like group_add or dns are refused below'
  rr 0
  [ -n "$output" ]
}

@test "allowlist: the checked-in template passes the grammar" {
  cp "$REPO/docker/node-stack.compose.yml" "$TPL"
  rr 0
}

@test "allowlist: a service with no image at the end of the file is 65" {
  # nothing follows the last service, so only the end-of-file check can see it
  # shellcheck disable=SC2016  # the text ${...} is what the template holds
  printf 'services:\n  tailnet:\n    image: ${NODE_STACK_TAILNET_IMAGE}\n  crew:\n    network_mode: "service:tailnet"\n' > "$TPL"
  refused
  [[ $stderr == *"the crew service must have image"* ]]
}

@test "allowlist: services: or volumes: given twice is 65" {
  tpl
  tplapp $'volumes:\n  other:\n'
  refused
  tpl
  tplapp $'services:\n  extra:\n    image: ${NODE_STACK_CREW_IMAGE}\n'
  refused
}

@test "allowlist: a volume path with an empty segment or a trailing slash is 65" {
  local v
  for v in 'crew-home://srv/data' 'crew-home:/srv//data' 'crew-home:/srv/data/'; do
    tpl
    tplsub '- crew-home:/home/crew' "- $v"
    refused || { echo "not refused: $v"; return 1; }
  done
}

# --- the verb's arguments, the pins names -----------------------------------------------------------

@test "verb: an option followed by another option is 64, not a file name" {
  # the usage line, not the absolute-path message: the option was never taken as a path
  render 64 --pins --template "$TPL"
  [ -z "$output" ]
  [[ $stderr == *"usage:"* ]]
  nscheck 64 --pins --frob
  [ -z "$output" ]
  [[ $stderr == *"usage:"* ]]
  render 64 --template --pins "$PINS"
  [ -z "$output" ]
  [[ $stderr == *"usage:"* ]]
  render 64 --pins "$PINS" --template --frob
  [ -z "$output" ]
  [[ $stderr == *"usage:"* ]]
}

@test "pins: a NAME that does not start with a lowercase letter or digit is 65" {
  bad_pins $'NODE_STACK_TAILNET_IMAGE=--x@sha256:'"$HA"$'\nNODE_STACK_CREW_IMAGE='"$CD"$'\n' 1
  bad_pins $'NODE_STACK_TAILNET_IMAGE=.x@sha256:'"$HA"$'\nNODE_STACK_CREW_IMAGE='"$CD"$'\n' 1
  bad_pins $'NODE_STACK_TAILNET_IMAGE=/x@sha256:'"$HA"$'\nNODE_STACK_CREW_IMAGE='"$CD"$'\n' 1
  bad_pins $'NODE_STACK_TAILNET_IMAGE=-x@sha256:'"$HA"$'\nNODE_STACK_CREW_IMAGE='"$CD"$'\n' 1
}

@test "template: an error about a literal image names neither the digest nor any part after the at sign" {
  tplsub '${NODE_STACK_CREW_IMAGE}' "example/other@sha256:$HA"
  rr 65
  [[ $stderr != *"$HA"* ]]
  [[ $stderr == *"example/other"* ]]
}

# --- absolute paths, NUL bytes in the pins file, names given twice ----------------------------------

@test "verb: a relative --pins or --template is 64, not a file read from the home directory" {
  # bin/crewkit changes to HOME, so a relative path would name a file there
  cp "$PINS" "$HOME/pins.env"
  cp "$TPL" "$HOME/stack.yml"
  nscheck 64 --pins pins.env
  [ -z "$output" ]
  [[ $stderr == *"must be an absolute path"* ]]
  render 64 --pins ./pins.env --template "$TPL"
  [ -z "$output" ]
  [[ $stderr == *"must be an absolute path"* ]]
  render 64 --pins "$PINS" --template stack.yml
  [ -z "$output" ]
  [[ $stderr == *"must be an absolute path"* ]]
}

@test "verb: --pins and --template that start with ~/ are read from the home directory" {
  cp "$PINS" "$HOME/ns-pins.env"
  cp "$TPL" "$HOME/ns-stack.yml"
  # shellcheck disable=SC2088  # the literal text ~/ is what the verb expands
  nscheck 0 --pins '~/ns-pins.env'
  [ "$output" = "ok node-stack: pinned (2 images)" ]
  # shellcheck disable=SC2088
  render 0 --pins '~/ns-pins.env' --template '~/ns-stack.yml'
  expected_render "$TD" "$CD"
  [ "$output" = "$(cat "$D/expected.yml")" ]
}

@test "pins: a NUL byte is 65 for both verbs, in a value or in a comment, not dropped" {
  printf 'NODE_STACK_TAILNET_IMAGE=UNPIN\000NED\nNODE_STACK_CREW_IMAGE=%s\n' "$CD" > "$PINS"
  nscheck 65 --pins "$PINS"
  [[ $output == "FAIL node-stack: line 1: a NUL byte"* ]]
  rr 65
  [ -z "$output" ]
  printf '# a\000b\nNODE_STACK_TAILNET_IMAGE=%s\nNODE_STACK_CREW_IMAGE=%s\n' "$TD" "$CD" > "$PINS"
  nscheck 65 --pins "$PINS"
  [[ $output == "FAIL node-stack: line 1: a NUL byte"* ]]
}

@test "allowlist: a service name or a volume name given twice is 65" {
  tplsub $'\nvolumes:\n  tailnet-state:' $'\n  crew:\n    image: ${NODE_STACK_CREW_IMAGE}\nvolumes:\n  tailnet-state:'
  refused
  [[ $stderr == *"a name given twice"* ]]
  tpl
  tplapp $'  crew-home:\n'
  refused
  [[ $stderr == *"a name given twice"* ]]
}

@test "allowlist: a service and a volume may share a name" {
  tplapp $'  crew:\n'
  rr 0
}

# --- the stack's own shape: two services, each with its own image, network and volume ------------------

# refused_as TEXT: refused, and TEXT on stderr.
refused_as() {
  refused || return 1
  [[ $stderr == *"$1"* ]] || { echo "stderr: $stderr"; return 1; }
}

@test "stack: a third service is 65, however harmless it looks" {
  tplsub $'\nvolumes:\n  tailnet-state:' $'\n  extra:\n    image: ${NODE_STACK_CREW_IMAGE}\nvolumes:\n  tailnet-state:'
  refused_as "a service other than tailnet and crew"
}

@test "stack: a template with no tailnet service, or no crew service, is 65" {
  # shellcheck disable=SC2016  # the text ${...} is what the template holds
  printf 'volumes:\nservices:\n  crew:\n    image: ${NODE_STACK_CREW_IMAGE}\n    network_mode: "service:tailnet"\n' > "$TPL"
  refused_as "no tailnet service"
  # shellcheck disable=SC2016
  printf 'volumes:\nservices:\n  tailnet:\n    image: ${NODE_STACK_TAILNET_IMAGE}\n    environment:\n      - TS_USERSPACE=true\n' > "$TPL"
  refused_as "no crew service"
}

@test "stack: an empty template, or comments only, is 65" {
  : > "$TPL"
  refused_as "no tailnet service"
  # something missing has no line to name
  [[ $stderr != *"(line"* ]]
  printf '# nothing here\n' > "$TPL"
  refused_as "no tailnet service"
}

@test "stack: a service with the other service's image variable is 65" {
  tplsub '    image: ${NODE_STACK_CREW_IMAGE}' '    image: ${NODE_STACK_TAILNET_IMAGE}'
  refused_as "the crew service must have image"
  tpl
  tplsub '    image: ${NODE_STACK_TAILNET_IMAGE}' '    image: ${NODE_STACK_CREW_IMAGE}'
  refused_as "the tailnet service must have image"
}

@test "stack: the tailnet service without the userspace flag is 65" {
  tplsub $'    environment:\n      - TS_USERSPACE=true\n' ''
  refused_as "the tailnet service must set TS_USERSPACE=true"
  tpl
  tplsub $'      - TS_USERSPACE=true\n' ''
  refused_as "the tailnet service must set TS_USERSPACE=true"
}

@test "stack: the userspace flag under the crew service does not count for the tailnet service" {
  tplsub $'    environment:\n      - TS_USERSPACE=true\n' ''
  tplsub $'network_mode: "service:tailnet"\n' $'network_mode: "service:tailnet"\n    environment:\n      - TS_USERSPACE=true\n'
  refused_as "the tailnet service must set TS_USERSPACE=true"
}

@test "stack: a crew service outside the tailnet service's network namespace is 65" {
  tplsub $'    network_mode: "service:tailnet"\n' ''
  refused_as 'the crew service must have network_mode: "service:tailnet"'
  tpl
  tplsub '"service:tailnet"' '"service:crew"'
  refused_as 'the crew service must have network_mode: "service:tailnet"'
  tpl
  tplsub '"service:tailnet"' '"service:other"'
  refused_as 'the crew service must have network_mode: "service:tailnet"'
}

@test "stack: network_mode on the tailnet service is 65" {
  tplsub $'    environment:\n' $'    network_mode: "service:tailnet"\n    environment:\n'
  refused_as "a service line outside the allowed shapes"
  tpl
  tplsub $'    environment:\n' $'    network_mode: "service:crew"\n    environment:\n'
  refused_as "a service line outside the allowed shapes"
}

@test "stack: the crew service cannot mount the tailnet's state, where the node keys are" {
  tplsub '- crew-home:/home/crew' '- tailnet-state:/home/crew'
  refused_as "tailnet-state is the tailnet service's volume only"
  # also when the tailnet service itself mounts nothing
  tpl
  tplsub $'    volumes:\n      - tailnet-state:/var/lib/tailscale\n' ''
  tplsub '- crew-home:/home/crew' '- tailnet-state:/home/crew'
  refused_as "tailnet-state is the tailnet service's volume only"
}

@test "stack: the tailnet service mounts only tailnet-state" {
  tplsub '- tailnet-state:/var/lib/tailscale' '- crew-home:/var/lib/tailscale'
  refused_as "the tailnet service mounts only tailnet-state"
}

@test "stack: a template with no top-level volumes: block is 65" {
  # shellcheck disable=SC2016
  printf 'services:\n  tailnet:\n    image: ${NODE_STACK_TAILNET_IMAGE}\n    environment:\n      - TS_USERSPACE=true\n  crew:\n    image: ${NODE_STACK_CREW_IMAGE}\n    network_mode: "service:tailnet"\n' > "$TPL"
  refused_as "no top-level volumes: block"
}

@test "render: a write that fails is exit 1, not success" {
  [ -c /dev/full ] || skip "no /dev/full on this system"
  local rc=0
  ck node stack render --pins "$PINS" --template "$TPL" > /dev/full 2> "$D/err" || rc=$?
  [ "$rc" -eq 1 ] || { echo "rc=$rc"; return 1; }
  [[ $(cat "$D/err") == *"could not be written"* ]]
}

@test "pins: a NUL byte on a later line is reported on that line" {
  printf '# one\n# two\nNODE_STACK_TAILNET_IMAGE=UNPIN\000NED\nNODE_STACK_CREW_IMAGE=%s\n' "$CD" > "$PINS"
  nscheck 65 --pins "$PINS"
  [[ $output == "FAIL node-stack: line 3: a NUL byte"* ]]
}

@test "template: a NUL byte on a later line is reported on that line" {
  printf '# a\000b\n' >> "$TPL"
  local n
  n=$(wc -l < "$TPL" | tr -d ' ')
  refused_as "a NUL byte (line $n)"
}

@test "template: a directory or a FIFO as --template is 65, without hanging" {
  mkdir "$D/dir"
  render 65 --pins "$PINS" --template "$D/dir"
  [ -z "$output" ]
  mkfifo "$D/fifo"
  render 65 --pins "$PINS" --template "$D/fifo"
  [ -z "$output" ]
}
