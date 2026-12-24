# crewkit net

`crewkit net policy` and `crewkit net client` generate a crew tailnet's configuration from one
model file. These two are pure generation: they print to stdout and nothing else. Nothing is
installed, joined, started, pushed or written, and no network tool is called. Putting the output
in place is the owner's step.

```text
crewkit net policy --model FILE
crewkit net client --model FILE --node NAME
```

FILE must be an absolute path or start with `~/` (every verb runs from `$HOME`); anything else
is a usage error (64) before the file is read. The file is read by jq only.

## The model

```json
{
  "schema": 1,
  "owner": "owner@",
  "link_user": "link",
  "crews": {"<crew>": {"nodes": ["<node>", "..."]}},
  "nodes": {"<node>": {"mode": "userspace|system|container", "role": "member|lead|rented", "job": "<job>"}},
  "jobs": {"<job>": {"targets": ["<node>", "..."]}}
}
```

- `owner`: the one coordinator user who owns every tag, so no agent can mint a tagged key.
- `link_user`: the low-privilege user the lead's ssh lands on.
- `crews`: each crew's member nodes. A node is in at most one crew; only members go in a crew.
- `nodes`: each node's client `mode` and its `role`. A `rented` node names its `job`; no other
  node has one. At most one node is the `lead`, and it is in no crew.
- `jobs` (optional): each rented job's targets, which must be member nodes.

Names (crews, nodes, jobs, `link_user`) match `\A[a-z][a-z0-9-]{0,30}\z`, anchored to the whole
string, so a trailing newline fails. `link_user` is never `root`. The `owner` matches
`\A[^\s@:*]+@[^\s@:*]*\z`: a single user (`owner@` or `owner@example.com`), never a group, a
wildcard, an autogroup or a tag. A model is refused
(exit 65, one line on stderr naming the problem, nothing on stdout) for: anything but one JSON
object, `schema` other than 1, an unknown key anywhere, a bad name, a bad `owner`, a `link_user`
of `root`, a crew or node whose name starts with `homelab`
(a reserved name), a crew naming a node not in `nodes`, a node in two crews, a lead or
rented node in a crew, a member in no crew, more than one lead, a rented node without a job in
`jobs`, a job on a node that is not rented, and a job target that is not a member node.

## `crewkit net policy`: the coordinator's policy

The Headscale policy as JSON, keys and rules sorted, so the same model always gives the same
bytes.

- `tagOwners`: `tag:crew-<crew>` per crew, `tag:node-<node>` per member node (a member carries
  both), `tag:mc` when there is a lead, `tag:rented-<job>` per job; each owned by `owner` alone.
- `acls` (anything not listed is denied):
  - each crew reaches only itself: `tag:crew-C` to `tag:crew-C:*`;
  - the lead reaches every crew on port 22 only: `tag:mc` to `tag:crew-C:22`;
  - a rented job reaches only its targets: `tag:rented-J` to `tag:node-T:*`.
- `ssh`: when there is a lead, one rule per crew: `tag:mc` to `tag:crew-C` as `link_user`,
  `accept`.

## The walls

The tests in `tests/crewkit-net.bats` fail if any of these breaks:

1. No crew's tags reach another crew's tags.
2. Nothing reaches `tag:mc`.
3. `tag:mc` reaches only port 22 of crew tags, and ssh only as `link_user`.
4. A rented job reaches only its targets' node tags.
5. Every tag is owned by `owner` alone.
6. No `*` host, no `autogroup:`, no `check` anywhere.
7. A crew or node named `homelab...` is refused.
8. A model with one crew and nothing else gives that crew's self rule and nothing more.

## `crewkit net client`: a node's client text

Only the lead gets text; a member or rented node gets nothing (empty stdout, exit 0), and an
unknown node is 65. The lead's text depends on its mode:

| Mode | Unit | ssh blocks |
|---|---|---|
| `userspace` | A systemd user unit running `tailscaled --tun=userspace-networking` with its state and socket under `~/.local/state/crewkit/tailnet`. Not printed on macOS (launchd is an owner step). | With `ProxyCommand tailscale --socket=<state>/tailscaled.sock nc %h %p`. |
| `system` | None (the owner installs the client). | No `ProxyCommand`. |
| `container` | None (the sidecar runs the client). | With the same `ProxyCommand`, so it works only if the sidecar's socket is shared with the host at that default path. |

`net client` does not read `net.socket`: the unit and the `ProxyCommand` always use the default
path above, because the configured path is never printed. `crewkit doctor` and `net join` do read
it in `userspace` and `system` mode; in `container` mode both ignore it (the client is the node
stack's sidecar, reached through docker). So a lead that sets another path has to change
the path in the printed unit and ssh blocks by hand. The `node stack` template mounts no host
path, so it does not share its sidecar's socket with the host. `net join` does not need that
socket in container mode.

The ssh blocks are one `Host <node>` per member node of every crew, sorted by name, each with
`User <link_user>` and `StrictHostKeyChecking yes`. The unit has no `User=` line and runs nothing
as root; the text uses no TUN device, changes no route or DNS, and never tags the host. `HOME`
must be a plain path (letters, digits and `_./+-`), since it goes into the unit and the
`ProxyCommand`; otherwise the verb exits 78.

## `crewkit net join`: put one node on the tailnet

```text
crewkit net join --mode userspace|system|container --node NAME --model FILE
                 (--key-file FILE | --key-env NAME) [--dry-run]
```

The owner mints every key; the verb never does. `--model` and the node come from the net model
(same 64/65 rules as `net client`), and `--mode` must equal the model's mode for the node (else 65,
naming both) and the `net.mode` setting (else 78).

Settings (user-only): `net.login_server` (required: `https://` host, optional port and path; no
userinfo, query or whitespace; else 78), and in `userspace` and `system` mode `net.socket` (as the
doctor reads it). Container mode ignores `net.socket`.

Key providers, exactly one (neither or both is 64; `--dry-run` needs neither and reads neither):

- `--key-file F`: an absolute path (or `~/...`; a relative path is refused with 64), a regular file,
  not a link, owned by the caller, mode 0400 or 0600 with no ACL (a `+` after the mode in `ls -l`),
  one non-empty line of at most 512 bytes. Otherwise 65. The checked line is copied, with shell
  builtins, to a file of mode 0600 in a fresh 0700 directory (under `TMPDIR`) made just before the
  `tailscale up` call, and `up` is given the copy, never `F`, so a swap of `F` after the check
  changes nothing. The directory is removed on every exit path. Container mode makes no copy on
  the host (below).
- `--key-env NAME`: the uppercase variable NAME is read once and unset before any child process of
  the join verb starts, so neither the doctor nor tailscale sees it. The verb also turns off
  `allexport`, so an inherited `SHELLOPTS` cannot export the value. The dispatcher (`bin/crewkit`)
  runs `dirname` and `readlink` before the verb starts, so those helpers do inherit the variable;
  use `--key-file` where that matters. The value is written to a file of mode 0600 in a fresh 0700
  directory only for the `tailscale up` call, and the directory is removed on every exit path.
  Container mode writes no such file on the host (below).

The key reaches `tailscale up` only as `--auth-key=file:<path>`: never in argv, output, a log or an
exported variable.

Steps (container mode has its own preflight and runs `tailscale` in the sidecar, below):

1. Preflight: the doctor's net lines. Any `FAIL net` line is exit 78 (version floors, a mode that
   does not match the client, an unreachable client: start it first), except
   `net-coordinator: not joined (state NeedsLogin|Stopped|NoState)`: a node that has not joined yet
   is what join is for. A node already Running may join again. The doctor must also print
   `ok net: coordinator ...`, `ok net-client` and `ok net-mode` lines; a doctor that stops early
   fails closed (78).
2. Expected tags from the model: a member `tag:crew-<crew>` and `tag:node-<node>`, the lead
   `tag:mc`, a rented node `tag:rented-<job>`.
3. `tailscale [--socket=S] up --timeout=60s --login-server=URL --auth-key=file:KEYFILE
   --hostname=NODE --accept-dns=false --accept-routes=false`, plus `--ssh` for a member, `--shields-up` for the
   lead and a rented node. Never `--advertise-tags`, `--advertise-routes`, `--advertise-exit-node`,
   `--exit-node`, `--reset` or `--force-reauth`: the tags come from the owner's key.
   `--timeout=60s` bounds the call, so a login server that cannot be reached does not leave the
   temporary key file on disk for long.
4. Post-check: `status --json` is Running and `.Self.Tags` equals the expected tags as a set
   (both sorted, compared as JSON arrays).
   Otherwise exit 1 naming both sets; the verb does not log the node out (the owner can).
5. Output: one line per step, then `join: ok <node> (<mode>) tags <list>`.

`--dry-run` prints the plan with the key file shown as `<key-file>` and runs no tailscale, no
docker and no doctor. In container mode the plan shows the `docker compose ... exec` form. With
`--key-env` it unsets the named variable (without reading it) before any child starts.

Exit: 0 joined; 64 usage; 65 the model or the key is invalid; 78 a setting or the preflight
refuses; 1 `tailscale up` failed or the post-check mismatched.

### Container mode

Container join runs inside the sidecar, over
`docker compose -p crewkit-node exec -T tailnet`. It needs no `net.socket` and no `tailscale` on
the host. Start the stack first with `crewkit node up`. Compose runs from `/` with every
`COMPOSE_*` variable unset.

It runs no doctor preflight, but it checks the daemon's version floor. `crewkit doctor` asks the
same sidecar in container mode (`docker compose -p crewkit-node exec -T tailnet tailscale status
--json`, from `/`, `COMPOSE_*` unset, stderr discarded) and needs no `net.socket` and no host
`tailscale`: without `docker` on the path, `net-client` is a FAIL, and a sidecar that does not
answer is a FAIL on `net-client` and `net-coordinator` (`crewkit node up` starts the stack).

The preflight refuses with 78, and runs no `up`, when:

- `net.coordinator` is not `headscale` or `tailscale`.
- docker or `docker compose` is not available.
- The sidecar's `tailscale status --json` fails or is not a JSON object.
- The daemon's version there cannot be read, or is below `TAILSCALE_MIN` in
  `libexec/ck/tailnet-floors.env`.

A sidecar that is not joined yet passes. The preflight does not look at the state.

The key goes to the sidecar on the stdin of one exec call, as one line. No key file is made on the
host. A fixed script in the sidecar writes the key to a file of mode 0600 in a fresh 0700
directory under `/dev/shm`, the container's own memory, and gives `tailscale up` that file. The
script removes the directory when it exits. If the container stops before that, the directory goes
with its memory. The `up` flags and the post-check are the same as in the other modes. A hint to log
out names `docker compose -p crewkit-node exec tailnet tailscale logout`, so the owner does not log
out the host's own node.

The `node stack` sidecar, as templated today, exits about 60 seconds after start when it is not
joined. It also keeps its state in memory, so a joined node does not survive a restart. A template
change is pending.

## `crewkit node stack`: the container a node runs

```text
crewkit node stack render [--pins FILE] [--template FILE]
crewkit node stack check [--pins FILE]
```

The stack is the definition of the container a node runs: a userspace tailnet sidecar and the
crew container in the sidecar's network namespace. `node stack` is files and a check only: it runs
no docker or tailscale, starts nothing and writes nothing (`node up` and `node down`, below, start
and stop the stack). Three files in the tree make it:

- `docker/node-stack.env`: two lines, `NODE_STACK_TAILNET_IMAGE=VALUE` and
  `NODE_STACK_CREW_IMAGE=VALUE`, plus blank and `#` comment lines. A value is
  `NAME@sha256:<64 lowercase hex>` (NAME is lowercase path characters starting with a letter or
  digit, with an optional `host:port/` first, and never a tag) or exactly `UNPINNED`.
- `docker/node-stack.compose.yml`: the compose template. Two services, `tailnet` and `crew`.
  Each `image:` is one of the two variables and nothing else. The tailnet service sets
  `TS_USERSPACE=true` (no TUN device), the crew service has `network_mode: "service:tailnet"`, and
  the only mounts are named volumes declared in a top-level `volumes:` block. The template is held
  to an allowlist (below).
- `libexec/ck/nodestack.sh`: the code that reads both files, shared by the verb and the doctor.

`render` prints the template with the two variables replaced by the pinned values, and nothing
else changed (byte for byte). Without `--pins` and `--template` it reads the two files of the
tree. A value given to `--pins` or `--template` must be an absolute path or start with `~/`; anything
else is exit 64. `check` reads the pins file only and prints one line:

| Line | Meaning |
|---|---|
| `ok node-stack: pinned (2 images)` | Both images are pinned by digest. |
| `warn node-stack: not pinned yet (tailnet, crew)` | The UNPINNED images are named: `(tailnet)`, `(crew)` or both. |
| `FAIL node-stack: <reason>` | The pins file is bad (exit 65). |

No status or error line prints a value from the pins file (an error about the template may quote a
short stripped piece of the offending template text: an image name up to the `@` sign, a host path, a
variable name), and `check` never says `ok` for an UNPINNED image.

Exit: 0 done (`check` says `ok` or `warn`); 1 the template could not be read after it was found
readable, or the rendered output could not be written
(`the rendered template could not be written`); 64 usage (an unknown or repeated option, an
option without a value or with a value that starts with `-`, an extra argument, `--template` on
`check`); 65 bad data (including a missing, unreadable or not-regular template); 78 an image is
UNPINNED (`render` only, with stdout empty).
On every non-zero exit stdout is empty, except the `FAIL` line of `check` and a `render`
whose output could not be written, where stdout may already hold part of the template.

Bad data is, for the pins file: a missing, unreadable or non-regular file, a line that is not
`KEY=VALUE`, a comment or blank, an unknown or duplicate key, a missing key, a tag in place of a
digest (or next to one), a bare name, an empty value, a lowercase `unpinned`, an uppercase or short
or long hash, an uppercase name, a name that does not start with a letter or digit, CR line endings,
a NUL byte, and a value with a space before or after it. For the template: a missing or unreadable file, and any
line outside the allowlist. A malformed pins line wins over an UNPINNED one (65, not 78).

### The template allowlist

Every byte is printable ASCII or a line feed, except the trailing tabs an `image:` line may keep.
Blank lines and `#` comments may go anywhere. Every
other line is indented in steps of two spaces, has no trailing blank (an `image:` line may keep
trailing spaces or tabs), and is one of these shapes. A NAME is `[a-z][a-z0-9_-]*`.

| Indent | Allowed |
|---|---|
| 0 | `services:` and `volumes:`, each at most once. |
| 2 | `NAME:`, a service under `services:` or a volume under `volumes:`; a service or volume name is given once in its block. Nothing goes below a volume. |
| 4 | In a service, each at most once: `image:` with the service's own variable (required), `network_mode: "service:tailnet"` (crew only, required there), `environment:`, `volumes:`. |
| 6 | Under `environment:`, `- TS_USERSPACE=true`. Under `volumes:`, `- NAME:/PATH`. |

A `NAME:/PATH` item names a volume declared under the top-level `volumes:`. PATH uses
`[A-Za-z0-9._/-]`, has no `..` or empty segment and no trailing slash, and takes no suffix. Only bare
named volumes can be mounted, so no host path and no runtime socket can be.

On top of those line shapes the template must have the stack's own shape:

1. The only services are `tailnet` and `crew`, and both are present.
2. Each service has its own image line: `image: ${NODE_STACK_TAILNET_IMAGE}` in `tailnet` and
   `image: ${NODE_STACK_CREW_IMAGE}` in `crew`.
3. `network_mode` appears only in the `crew` service, only as `network_mode: "service:tailnet"`, and
   is required there.
4. The `tailnet` service has the environment item `TS_USERSPACE=true` (one under `crew` does not
   count).
5. The `tailnet` service mounts only the volume `tailnet-state`, and the `crew` service may not
   mount it.
6. There is a top-level `volumes:` block.

A refusal about something missing carries no line number, except a missing image line, which names
its service's line.

Some common mistakes are refused by name before the allowlist: a variable other than the two,
`:latest`, a literal image, a host-path or bind mount, the text `docker.sock`, `privileged`,
`devices`, `cap_add`, `env_file`, `ports`, and `network_mode`, `pid` or `ipc` set to `host`. These
apply on comment lines too, except two: the literal-image refusal and the short-form host mount
(`- SRC:DEST`) have patterns anchored at the line start, so a comment line never matches them.

### `crewkit node up` and `crewkit node down`: start and stop the stack

```text
crewkit node up [--pins FILE] [--template FILE] [--dry-run]
crewkit node down [--purge] [--dry-run]
```

Both use `docker compose` under the project name `crewkit-node`. `docker compose version` must
succeed first; if docker or the compose command is missing, the verb exits 78 and installs nothing.
Without docker, a machine can still be joined the userspace way, `crewkit net join --mode userspace`
(above).

`up` takes the same files as `node stack render` and checks them the same way, then gives compose
exactly the rendered text on stdin (`up -d --remove-orphans`: containers of services a later template dropped are removed). A bad or UNPINNED file stops it before docker is
reached, with `render`'s message and exit code. It starts the containers only: **the node is not
joined to the tailnet**, no key is read, and nothing is written. It ends by naming the next step,
`crewkit net join --mode container --node NAME --model FILE (--key-file FILE | --key-env NAME)`: the
join stays a separate verb with the owner's key.

`down` stops the stack, removes its containers and network, and keeps its named volumes. Anything a
container wrote outside those volumes goes with it. `--purge` removes the volumes too, and what they
hold (the tailnet state and the crew home) is gone.

Both verbs act on the daemon your docker environment selects (`DOCKER_HOST`, `DOCKER_CONTEXT`,
`DOCKER_CONFIG`). They run compose from `/` with every `COMPOSE_*` variable unset, so no compose file or
`.env` outside `/` steers them. If `up` fails part way, some containers may be running; `down` stops
them.

`--dry-run` prints the command and runs no docker; `up --dry-run` still checks the files. Compose's
own output goes to stderr.

Exit: 0 done; 1 `docker compose` failed (for `up`, also a rendered template that could not be
written); 64 usage; 65 bad data (`up`: the pins file, or a template that is missing, unreadable or
not valid); 78 docker compose is not available, or an image is UNPINNED (`up`).

### UNPINNED, and why

Both images are `UNPINNED` today. Images come only from CI, and none is
published, so there is no digest to pin yet. `render` therefore exits 78 and names the keys that are
still UNPINNED, and `check` says `warn`, not `ok`. A pin is bumped on purpose, after reading what
changed in the image, never to follow a tag.

### The doctor and the lint

`crewkit doctor` prints the same line as its own `node-stack` check, after the net checks, through
the same function, so the two cannot differ. `warn` does not fail the doctor; `FAIL` does. A tree
with no `docker/node-stack.env` (an older tree) is `warn node-stack: no node stack in this tree`,
not a failure. The doctor does not yet compare a running stack with the pins; that comes with a
later step.

`tools/lint-skills.py` checks both files in the tree on every run, with the same refusals and the
same allowlist and the same six rules of the stack's shape, with the same texts, and names the file
and the reason. Each problem is reported once.
