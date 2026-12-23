# shellcheck shell=bash
# netmodel.sh: the net model that `crewkit net policy` and `crewkit net client` generate from.
# Source it after lib/settings.sh and libexec/ck/common.sh.
#
#   ck_net_model_load FILE   check the model in FILE and print it normalised (one JSON line, the
#                            crew node lists and job targets sorted, "jobs" always present), or
#                            exit 65 with one line naming the problem. FILE must be absolute or
#                            start with ~/ (exit 64 otherwise, before anything is read). The file
#                            is read by jq only, never sourced or evaluated.
#
# The model (schema 1; docs/net.md):
#
#   {"schema": 1, "owner": "<coordinator user>", "link_user": "<name>",
#    "crews": {"<crew>": {"nodes": ["<node>", ...]}},
#    "nodes": {"<node>": {"mode": "userspace|system|container", "role": "member|lead|rented",
#                         "job": "<job, rented only>"}},
#    "jobs": {"<job>": {"targets": ["<member node>", ...]}}}
#
# Refused (65): anything but one JSON object; schema other than 1; an unknown key at the top or
# in a crew, node or job; an owner not matching \A[^\s@:*]+@[^\s@:*]*\z (one user, so no group,
# wildcard, autogroup or tag); a link_user of root; a crew, node, job or link_user name not
# matching \A[a-z][a-z0-9-]{0,30}\z (anchored so a trailing newline fails); a crew or node name
# starting with homelab; a crew naming a node not in nodes; a node in two crews; a lead or rented
# node in a crew; a member in no crew; more than one lead; a rented node without a job in jobs; a
# job on a node that is not rented; a job without targets, or a target that is not a member node.

# The checks, in order; the first problem found is the one reported. Input: the model as one
# object with "jobs" filled in. Each check names the crew, node or job it refuses.
# shellcheck disable=SC2016  # $n, $x and friends are jq's
CK_NET_MODEL_JQ='
def nameok: type == "string" and test("\\A[a-z][a-z0-9-]{0,30}\\z");
def extra($allowed): keys - $allowed;
def problems:
  (if .schema != 1 then "schema must be 1" else empty end),
  (extra(["schema", "owner", "link_user", "crews", "nodes", "jobs"])
    | if . != [] then "unknown top-level key \(.[0] | tojson)" else empty end),
  (.owner | if type != "string" or (test("\\A[^\\s@:*]+@[^\\s@:*]*\\z") | not)
    then "owner must be one coordinator user (name@ or name@domain), not a group, wildcard, autogroup or tag" else empty end),
  (if (.link_user | nameok | not) then "link_user must match \\A[a-z][a-z0-9-]{0,30}\\z" else empty end),
  (if .link_user == "root" then "link_user must not be root" else empty end),
  (if (.crews | type) != "object" or (.nodes | type) != "object" or (.jobs | type) != "object"
    then "crews, nodes and jobs must be objects" else empty end),
  ([.crews, .nodes, .jobs | keys[] | select(nameok | not)]
    | if . != [] then "bad name \(.[0] | tojson): names match \\A[a-z][a-z0-9-]{0,30}\\z" else empty end),
  ([.crews, .nodes | keys[] | select(startswith("homelab"))]
    | if . != [] then "\(.[0]) starts with homelab, a reserved name: such a crew or node is not accepted" else empty end),
  (.crews | to_entries[]
    | select((.value | type) != "object" or (.value | extra(["nodes"])) != [] or (.value.nodes | type) != "array")
    | "crew \(.key): the only key is nodes, a list of node names"),
  (.nodes as $n | .crews | to_entries[] | .key as $c | .value.nodes[]
    | select(. as $x | type != "string" or ($n | has($x) | not))
    | "crew \($c) names \(tojson), which is not in nodes"),
  (.nodes | to_entries[] | select((.value | type) != "object") | "node \(.key) must be an object"),
  (.nodes | to_entries[] | (.value | extra(["mode", "role", "job"])) as $x
    | select($x != []) | "node \(.key): unknown key \($x[0] | tojson)"),
  (.nodes | to_entries[] | select(.value.mode | IN("userspace", "system", "container") | not)
    | "node \(.key): mode must be userspace, system or container"),
  (.nodes | to_entries[] | select(.value.role | IN("member", "lead", "rented") | not)
    | "node \(.key): role must be member, lead or rented"),
  (.nodes | to_entries[] | select(.value.role != "rented" and (.value | has("job")))
    | "node \(.key): only a rented node has a job"),
  (.jobs as $j | .nodes | to_entries[] | select(.value.role == "rented")
    | select(.value.job as $job | ($job | type) != "string" or ($j | has($job) | not))
    | "rented node \(.key) needs a job named in jobs"),
  ([.crews[].nodes[]] | group_by(.) | map(select(length > 1) | .[0])
    | if . != [] then "node \(.[0]) is in two crews" else empty end),
  (.nodes as $n | [.crews[].nodes[] | select($n[.].role != "member")]
    | if . != [] then "node \(.[0]) is a \($n[.[0]].role) node: only member nodes go in a crew" else empty end),
  ([.crews[].nodes[]] as $in | .nodes | to_entries[]
    | select(.value.role == "member" and (.key | IN($in[]) | not))
    | "member node \(.key) is in no crew"),
  ([.nodes[] | select(.role == "lead")] | if length > 1 then "at most one node is the lead" else empty end),
  (.jobs | to_entries[]
    | select((.value | type) != "object" or (.value | extra(["targets"])) != []
        or (.value.targets | type) != "array" or (.value.targets | length) == 0)
    | "job \(.key): the only key is targets, a non-empty list of member nodes"),
  (.nodes as $n | .jobs | to_entries[] | .key as $j | .value.targets[]
    | select(. as $t | type != "string" or $n[$t].role != "member")
    | "job \($j) targets \(tojson), which is not a member node");
if length != 1 or (.[0] | type) != "object" then "Ethe model must be one JSON object"
else .[0] | (if has("jobs") then . else .jobs = {} end)
  | [first(problems)] as $p
  | if $p != [] then "E" + $p[0]
    else "M" + (.crews |= map_values(.nodes |= sort) | .jobs |= map_values(.targets |= sort) | tojson)
    end
end
'

ck_net_model_load() {
  local file=${1-} out
  # shellcheck disable=SC2088  # the literal text ~/ is what is matched
  case $file in
    '~/'*) file=$HOME/${file#'~/'} ;;
  esac
  [[ $file == /* ]] || ck_die 64 "--model must be an absolute path or start with ~/"
  [[ -f $file && -r $file ]] || ck_die 65 "cannot read the net model file"
  out=$(jq -rs "$CK_NET_MODEL_JQ" "$file" 2>/dev/null) || ck_die 65 "the net model is not valid JSON"
  case $out in
    M*) printf '%s\n' "${out#M}" ;;
    E*) ck_die 65 "net model refused: ${out#E}" ;;
    *) ck_die 65 "the net model could not be checked" ;;
  esac
}
