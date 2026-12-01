# shellcheck shell=bash
# reach.sh: how the hub reaches a node over ssh. Source it after lib/settings.sh and
# libexec/ck/common.sh. It will also hold ck_reach_ssh and ck_ship_tree (Task 14, not yet built).
#
#   ck_reach_report NAME   pull node NAME's report over the node's own report key: ssh with
#                          -i <state_dir>/registry/keys/<node_id>, IdentitiesOnly, BatchMode,
#                          ConnectTimeout=registry.report_timeout_seconds (default 10), -T, to
#                          nodes.NAME.host, running `report`. Prints the JSON the node answers
#                          with, or returns 1 with one line on stderr. A missing key file, node_id
#                          or host stops before ssh is called. The answer must be exactly one JSON
#                          object, else 1. What the node printed is never echoed when it is not
#                          that, and ssh's own stderr is dropped, because it too comes from the
#                          remote.
#
# Exit rule: a wrong setting that the owner must fix (registry.report_timeout_seconds not a whole
# number from 1 to 3600, or a bad state_dir) EXITS the caller's shell with 78 (ck_die, as the other
# libraries do); every other failure RETURNS 1. If ck_state_dir cannot create the directory, it
# exits the caller with its own code (1). A caller that must go on after a bad setting calls
# this in a subshell.
#
# NAME's node_id is nodes.NAME.node_id (the user settings `crewkit join` writes it to); the host is
# nodes.NAME.host.

ck_reach_report() {
  local name=${1-} id host key t out
  ck_name_ok "$name" || { printf 'crewkit: reach: bad node name: %q\n' "$name" >&2; return 1; }
  t=$(crew_setting registry.report_timeout_seconds 10)
  if [[ ! $t =~ ^[0-9]{1,4}$ ]] || ((10#$t < 1 || 10#$t > 3600)); then
    ck_die 78 "registry.report_timeout_seconds must be a whole number from 1 to 3600: $t"
  fi
  host=$(crew_setting "nodes.$name.host" '') # settings-keys: nodes.<name>.host
  [[ -n $host ]] || { echo "crewkit: reach: no nodes.$name.host setting" >&2; return 1; }
  id=$(crew_setting "nodes.$name.node_id" '') # settings-keys: nodes.<name>.node_id
  [[ $id =~ ^n-[a-z2-7]{10}$ ]] || { echo "crewkit: reach: no valid nodes.$name.node_id setting" >&2; return 1; }
  key=$(ck_state_dir) || exit $?
  key=$key/registry/keys/$id
  [[ -f $key ]] || { echo "crewkit: reach: no report key for $name: $key" >&2; return 1; }
  out=$(ssh -i "$key" -o IdentitiesOnly=yes -o BatchMode=yes -o "ConnectTimeout=$((10#$t))" -T -- "$host" report 2>/dev/null </dev/null) \
    || { echo "crewkit: reach: the report pull from $name failed" >&2; return 1; }
  printf '%s' "$out" | jq -se 'length == 1 and (.[0] | type == "object")' >/dev/null 2>&1 \
    || { echo "crewkit: reach: the report from $name was invalid (not one JSON object)" >&2; return 1; }
  printf '%s\n' "$out"
}
