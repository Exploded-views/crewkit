#!/usr/bin/env bats
# libexec/crewkit-node-up and crewkit-node-down: `crewkit node up [--pins FILE] [--template FILE]
# [--dry-run]` and `crewkit node down [--purge] [--dry-run]`. They start and stop the node stack with
# docker compose, as project crewkit-node. `up` gives compose the rendered template on stdin. Nothing
# here joins the node to the tailnet.
#
# Exit codes: 0 done; 1 docker compose failed; 64 usage; 65 bad data (the pins file or the template);
# 78 an image is UNPINNED, or docker compose is not usable.
#
# Every test runs in the temp HOME of ck_setup with a stub `docker` first on PATH: it records its
# arguments, and the stdin of an `up`. No real docker is reached.

bats_require_minimum_version 1.5.0
load helpers
load crewkit-helpers

TN=example/tailnet-image
CN=example/crew-image

setup() {
  ck_setup
  # the tree's own files, so a --pins or --template that is not handed on reads them and differs
  ln -s "$REPO/docker" "$TREE/docker"
  D=$BATS_TEST_TMPDIR/nu
  mkdir -p "$D"
  PINS=$D/pins.env
  TPL=$D/stack.yml
  LOG=$D/docker.log
  : > "$LOG"
  TD="$TN@sha256:$(hex64 a)"
  CD="$CN@sha256:$(hex64 b)"
  pins "$TD" "$CD"
  tpl
  docker_stub 0 0
}

# pins TAILNET_VALUE CREW_VALUE: the pins file with those two values.
pins() { printf 'NODE_STACK_TAILNET_IMAGE=%s\nNODE_STACK_CREW_IMAGE=%s\n' "$1" "$2" > "$PINS"; }

tpl() {
  cat > "$TPL" <<'EOF'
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
    volumes:
      - crew-home:/home/crew
volumes:
  tailnet-state:
  crew-home:
EOF
}

# docker_stub VERSION_RC RUN_RC: `compose version` exits VERSION_RC, any other call RUN_RC.
docker_stub() {
  cat > "$BATS_TEST_TMPDIR/bin/docker" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$LOG"
printf '%s %s\n' "\$PWD" "\$(env | grep -c '^COMPOSE_')" >> "$D/env.log"
[ "\$*" = "compose version" ] && exit $1
case \$* in *" up "*) cat > "$D/stdin.yml" ;; esac
echo "stub docker output"
echo "stub docker error" >&2
exit $2
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
}

# without_docker: a PATH holding the tools the verbs use and no docker at all.
without_docker() {
  local out=$D/nodocker t p
  mkdir -p "$out"
  for t in bash sh env cat sed grep awk tr cut head tail wc dirname basename readlink ls mktemp rm mkdir chmod jq git id uname printf date sort; do
    p=$(command -v "$t") || continue
    ln -sf "$p" "$out/$t"
  done
  export PATH=$out
}

up() { run -"$1" --separate-stderr ck node up --pins "$PINS" --template "$TPL" "${@:2}"; }
down() { run -"$1" --separate-stderr ck node down "${@:2}"; }

no_docker_call() { [ ! -s "$LOG" ]; }

@test "up: compose gets the rendered template on stdin, under the project crewkit-node" {
  sed -e "s|\${NODE_STACK_TAILNET_IMAGE}|$TD|" -e "s|\${NODE_STACK_CREW_IMAGE}|$CD|" "$TPL" > "$D/expected.yml"
  up 0
  [ "$(cat "$LOG")" = "compose version
compose -p crewkit-node -f - up -d --remove-orphans" ]
  cmp "$D/expected.yml" "$D/stdin.yml"
  [ "${lines[0]}" = "node up: stack started (project crewkit-node)" ]
  [ "${lines[1]}" = "node up: the node is not joined to the tailnet yet" ]
  # The next step is named, with no key and no value of one; nothing is joined or read here.
  [ "${lines[2]}" = "node up: next, with the owner's key: crewkit net join --mode container --node NAME --model FILE (--key-file FILE | --key-env NAME)" ]
  [ "${#lines[@]}" -eq 3 ]
}

# Fails if: the up call to compose lacks --remove-orphans as its own argument, so a service a later template
# drops keeps running; or `node down` gains the flag or otherwise changes.
@test "node up: the compose call removes orphans, so a service a later template drops does not keep running" {
  local w found=0
  up 0
  while IFS= read -r line; do
    case $line in *" up "*)
      for w in $line; do [ "$w" = "--remove-orphans" ] && found=$((found + 1)); done ;;
    esac
  done < "$LOG"
  [ "$found" -eq 1 ]
  : > "$LOG"
  down 0
  [ "$(cat "$LOG")" = "compose version
compose -p crewkit-node down" ]
}

@test "up: an UNPINNED image is 78 and docker is not called" {
  pins UNPINNED "$CD"
  up 78
  [ -z "$output" ]
  [[ $stderr == *"not pinned yet"*NODE_STACK_TAILNET_IMAGE* ]]
  no_docker_call
}

@test "up: a bad pins file is 65 and docker is not called" {
  pins "$TN:latest" "$CD"
  up 65
  [ -z "$output" ]
  no_docker_call
}

@test "up: a template outside the allowlist is 65 and docker is not called" {
  printf '    privileged: true\n' >> "$TPL"
  up 65
  [ -z "$output" ]
  no_docker_call
}

@test "up: a failing docker compose up is 1 and nothing says started" {
  docker_stub 0 7
  up 1
  [[ $output != *"stack started"* ]]
  [[ $stderr == *"docker compose up failed"* ]]
  [[ $stderr == *"crewkit node down"* ]]
}

@test "up: docker without the compose command is 78 and nothing is started" {
  docker_stub 1 0
  up 78
  [ -z "$output" ]
  [ "$(cat "$LOG")" = "compose version" ]
  [[ $stderr == *"docker compose is not available"* ]]
  [[ $stderr == *"crewkit net join --mode userspace"* ]]
}

@test "up: no docker on PATH is 78 and names the userspace way" {
  without_docker
  up 78
  [ -z "$output" ]
  [[ $stderr == *"docker compose is not available"* ]]
  [[ $stderr == *"crewkit net join --mode userspace"* ]]
}

@test "up --dry-run: prints the command and runs no docker" {
  up 0 --dry-run
  [ "${lines[0]}" = "node up: docker compose -p crewkit-node -f - up -d --remove-orphans" ]
  [ "${lines[1]}" = "node up: dry run, nothing was run" ]
  [ "${#lines[@]}" -eq 2 ]
  no_docker_call
}

@test "up --dry-run and down --dry-run: work with no docker installed" {
  without_docker
  up 0 --dry-run
  down 0 --dry-run
}

@test "up --dry-run: still refuses an UNPINNED image" {
  pins "$TD" UNPINNED
  up 78 --dry-run
  [ -z "$output" ]
  no_docker_call
}

@test "up: without --pins and --template it reads the tree's files, which are UNPINNED today" {
  run -78 --separate-stderr ck node up
  [[ $stderr == *"not pinned yet"* ]]
  no_docker_call
}

# compose reads a compose file it finds in the working directory or above, and COMPOSE_* variables can name
# other files (COMPOSE_FILE, or an env file through COMPOSE_ENV_FILES)
@test "down: compose runs from / with no COMPOSE_ variable, so no other compose file is picked up" {
  export COMPOSE_FILE=$D/other.yml COMPOSE_ENV_FILES=$D/other.env COMPOSE_PROFILES=x
  down 0 --purge
  [ "$(cat "$D/env.log")" = "/ 0
/ 0" ]
}

@test "up: compose runs from / with no COMPOSE_ variable" {
  export COMPOSE_FILE=$D/other.yml COMPOSE_ENV_FILES=$D/other.env COMPOSE_PROFILES=x
  up 0
  [ "$(cat "$D/env.log")" = "/ 0
/ 0" ]
}

@test "down: stops the project and keeps the volumes" {
  down 0
  [ "$(cat "$LOG")" = "compose version
compose -p crewkit-node down" ]
  [ "$output" = "node down: stack stopped, volumes kept (project crewkit-node)" ]
}

@test "down --purge: removes the volumes too" {
  down 0 --purge
  [ "$(cat "$LOG")" = "compose version
compose -p crewkit-node down --volumes" ]
  [ "$output" = "node down: stack stopped, volumes removed (project crewkit-node)" ]
}

@test "down: a failing docker compose down is 1 and nothing says stopped" {
  docker_stub 0 7
  down 1
  [[ $output != *"stack stopped"* ]]
  [[ $stderr == *"docker compose down failed"* ]]
}

@test "down: docker without the compose command is 78" {
  docker_stub 1 0
  down 78 --purge
  [ -z "$output" ]
  [ "$(cat "$LOG")" = "compose version" ]
  [[ $stderr == *"docker compose is not available"* ]]
}

@test "down --dry-run: prints the command and runs no docker" {
  down 0 --purge --dry-run
  [ "${lines[0]}" = "node down: docker compose -p crewkit-node down --volumes" ]
  [ "${lines[1]}" = "node down: dry run, nothing was run" ]
  [ "${#lines[@]}" -eq 2 ]
  no_docker_call
}

@test "up: usage errors are 64 and run no docker" {
  local a
  for a in "--purge" "--volumes" "extra" "--dry-run --dry-run" "--pins" "--template" "--pins -x"; do
    # shellcheck disable=SC2086  # the words are the arguments
    run -64 --separate-stderr ck node up $a
    [ -z "$output" ]
  done
  run -64 --separate-stderr ck node up --pins relative/pins.env
  run -64 --separate-stderr ck node up --template relative/stack.yml
  run -64 --separate-stderr ck node up --pins "$PINS" --pins "$PINS"
  no_docker_call
}

@test "down: usage errors are 64 and run no docker" {
  local a
  for a in "--pins /x" "--template /x" "extra" "--volumes" "-v" "--purge --purge" "--dry-run --dry-run"; do
    # shellcheck disable=SC2086  # the words are the arguments
    run -64 --separate-stderr ck node down $a
    [ -z "$output" ]
  done
  no_docker_call
}
