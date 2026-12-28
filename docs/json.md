# Machine-readable output (`--json`)

`crewkit` verbs can print one versioned JSON document for the crewkit app. Each document names its
schema in `"schema": "crewkit.<name>/v<N>"`, and each schema is checked in under
`schemas/crewkit.<name>.v1.json`. The shapes are final for `/v1`: a field is added only in a new
version, never in `/v1`. This page is the field-by-field reference.

The schemas, their validator, one valid fixture per schema (`tests/fixtures/json/`) and the library
that prints plans and results (`libexec/ck/json.sh`, below) are in place. The `--json` flag on the
verbs lands with the verbs that print these documents. `crewkit status --json` prints
`crewkit.status/v1` ([crewkit.md](crewkit.md#status) lists the fields it leaves `null` or empty
until a later phase fills them).

## Rules for every document

- `--json` changes the output format only: the same checks, steps and exit codes.
- On exit 0 (and on `doctor`'s 1), stdout is exactly one document. On any other exit stdout is empty,
  except that an apply (`--yes`) prints a `crewkit.result/v1` once its first step has started.
- Every string has a pattern or an enum. Identifiers, versions, timestamps and enums are closed by the
  schema. The catalog text fields (`summary`, `does`, `why`, and an owner step's `command`) are printable
  ASCII, 1 to 300 characters: the schema cannot tell catalog text from a node's, so crewkit fills
  them only from its own catalog (`json.sh`'s lookup by id), and a node's text never reaches them.
  Timestamps are RFC 3339 UTC. No document carries a hostname, ssh target, IP, path, pane title or
  screen text.
- Patterns, each listed once:
  - codename: `^[a-z0-9][a-z0-9._-]{0,31}$`; label key: `^[a-z][a-z0-9_-]{0,31}$`; `limits[].name`
    uses the label-key pattern;
  - version: `^[0-9]{1,4}(\.[0-9]{1,4}){2}(-[0-9A-Za-z.]{1,24})?$`; protocol: `^[0-9]{1,6}$`;
  - registry id: `^r-[a-z2-7]{10}$`; node id: `^n-[a-z2-7]{10}$`; outbox id: `^[a-z]{2,8}-[0-9]{1,6}$`
    (like `ob-12`, the same rule as `libexec/ck/pointer.sh`);
  - catalog id (steps, checks, codes, fix ids):
    `^[a-z][a-z0-9-]{0,31}(\.[a-z0-9][a-z0-9-]{0,47}){0,2}$`;
  - catalog text: `^[ -~]{1,300}$`;
  - `fix.docs`: `^docs/[a-z0-9._-]{1,64}\.md(#[a-z0-9-]{1,64})?$`;
  - `fix.command[]` items: `^[A-Za-z0-9._=/+-]{1,64}$`, so no slot braces, `@` or `:` (a slot is
    filled before printing, only with a codename);
  - timestamp: `^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,6})?Z$`.

## `crewkit.tokens/v1`

`crewkit tokens --json`: `schema`, `generated_at`, `since`, `hours`, `total` (`input` +
`cache_write` + `output`), `cache_read`, `turns` (API messages counted) and `unreadable`
(transcript files that could not be read; above 0 the counts are too low).

## `crewkit.status/v1`

Top level: `schema`, `generated_at`, `registry` (`id`, `holder`, `synced_at` or null, `reachable`,
`push_pending`), `crews[]` (`name`, `state` of `ready|partial|stopped`, `nodes[]` of node ids),
`nodes[]` and `services[]` (`id` of `registry|ntfy`, `health` of `ok|warn|fail|unknown`,
`checked_at`).

A node holds `node_id` (null for a bridge-only row), `name`, `crew`, `role`, `labels` (key to
codename), `state` (`joining|ready|paused|draining|gone|bridge-only`), `contact`
(`reported|unreachable|none`), `boundary` (`owner|client`), `quiet` (null until phase 2),
`placement` (`kind` of `local|ssh|provider`, `provider`), `versions` (`crewkit`, `herdr`,
`herdr_protocol`, each null when unknown), `limits[]` (`name`, `value`, `reading`, `enforced`,
`reason` of `not-set|no-controller|macos|outside-crewkit` or null), `spend` (null until phase 3),
`report_at`, `agents[]` (`name`, `kind`, `role`, `access`, `status`, `since`), `outbox[]` (`id`,
`owner`, `at`: never a line of text) and, only on the hub, `reach` (`herdr_machine`).

The optional top-level `owner` is there only when `owner_api.url` is set ([settings.md](settings.md#owner-api)). It
holds counts, never a title, a url or an id. Read: `reachable` (true), `needs` (the sum of the clients' open
counts), `oldest_waiting_since` (a `YYYY-MM-DDTHH:MM:SSZ` stamp, or null when no row waits), `clients[]` (`codename`,
`open`, `blocked`: an integer, or null for a client in `owner_api.walled`, the clients whose effective level for the token is counts) and `stale_sources[]` (source names).
Not read: `{"reachable": false}` alone, and the run exits 69 (the one `--json` run that prints a document on a
non-zero exit).

## `crewkit.doctor/v1`

`schema`, `generated_at`, `node` and `checks[]`: `id`, `piece`, `result`
(`pass|warn|fail|unenforced`), `code`, `summary` and `fix`. A passing check has `code`, `summary` and
`fix` all null. A `fix` has `id`, `kind` (`cli|owner|agent`), `docs` and, for `cli` only, `command`
as an argv array.

## `crewkit.plan/v1`

`schema`, `verb`, `generated_at`, `steps[]` (`id`, `does`, `changes[]` of `file|service|remote`) and
`owner_steps[]` (`id`, `on` as the node's codename, `command`, `why`).

## `crewkit.result/v1`

`schema`, `verb`, `generated_at`, `outcome` (`done` for exit 0, `paused` for 3, `retry` for 75,
`failed` otherwise), `steps_done[]`, `failed_step` (the running step for `retry` and `failed`, else
null) and `owner_steps[]`.

## The validator

`tools/json-schema-check.py SCHEMA [FILE]` reads FILE or stdin. Exit 0 is valid; 1 prints one line
per error, a JSON path and the rule broken, never a value or a key from the document; 2 is usage,
unreadable input or JSON (`NaN`, `Infinity`, an overflowing number, a repeated object key and
nesting too deep all count as unreadable), or a schema outside the subset (a `$` anywhere but the
end of a pattern is outside it). The subset is `type` (a name or a list with
`"null"`), `enum`, `const`, `pattern`, `required`, `properties`, `patternProperties`,
`additionalProperties: false`, `items` and `minimum`. `patternProperties` is the one addition to the
plan's list: it is how `labels` checks each key and value without an open `additionalProperties`.

## The `json.sh` library

`libexec/ck/json.sh` is what a verb calls to print a plan or a result. Source it after
`lib/settings.sh` and `libexec/ck/common.sh`. It builds every document with `jq`, never by joining
strings, and every string in a document is either checked against its schema's pattern or looked up
by id in `libexec/ck/catalog.tsv`. The verb sets `CK_JSON=1` itself from its own `--json`; a
`CK_JSON` in the environment is overwritten when the file is sourced. In text mode (`CK_JSON` not 1)
the same calls print the same steps as text, so the two formats can't drift.

Values from a node, checked when printed:

| Function | Prints |
|---|---|
| `ck_json_name NAME` | `NAME` if it is a codename, else `unnamed` |
| `ck_json_role ROLE` | `ROLE` if it is `lead`, `bridge`, `watcher`, `worker` or `other`; `null` if it is empty (no role); else `other` |
| `ck_json_version V`, `ck_json_protocol P` | the value if it fits its pattern, else the bare word `null` |
| `ck_json_now` | the time as RFC 3339 UTC, from `CK_NOW` when that is a number |

`ck_json_role` and the two above print the bare word `null` for "none", which is not JSON for
the caller: a value that is not `null` is a string. A caller quotes the value with `jq -Rn --arg v "$v"
'$v'` unless it is the word `null`, and passes the result with `--argjson`; passed with `--arg`, the
word would become the string `"null"`.

Values the owner types are checked when written: `ck_valid_codename NAME` and `ck_valid_label
KEY=VALUE` return 0, or 65 for a bad value, and the verb refuses with nothing written. A label key
has no dots and a label value is a codename.

A dry run calls `ck_plan_begin VERB`, then `ck_plan_step ID CHANGE...` (each `CHANGE` is `file`,
`service` or `remote`) and `ck_plan_owner ID ON [SLOT=VALUE...]` once per step, then `ck_plan_end`,
which prints the `crewkit.plan/v1` document (or the text) and returns 0. An apply calls
`ck_result_begin VERB`, then `ck_result_step ID` when a step starts and `ck_result_done ID` when it
is finished, `ck_result_owner ID ON [SLOT=VALUE...]` for the steps left to the owner, and
`ck_result_end EXIT`. `ck_result_step` and `ck_result_run` are the calls beyond the plan's list:
`ck_result_step` is how the library knows which step was running when the exit came, and
`ck_result_run` runs a long step (below). In text mode owner steps are printed through
`ck_owner_steps_done`, like any other owner step; the verb decides its own exit (3 when there are
any).

Misuse is exit 1 with a message on stderr and nothing on stdout, never text printed: an id without a
catalog row, an owner step used as a step or the other way round, a change that is not one of the
three kinds, a slot the command doesn't have or one left without a value, a value that is not a
codename, or a node (`ON`) that is not a codename.

### The result and its traps

With `CK_JSON=1`, `ck_result_begin` installs an `EXIT` trap that runs `ck_result_end $?`, and traps for
`TERM`, `INT` and `HUP`; the first `ck_result_step` (or `ck_result_done`) arms them. From then on every
exit the process handles prints one `crewkit.result/v1` document; before the first step (a usage error, a refused
argument, a busy lock) stdout stays empty. The outcome follows the exit: 0 is `done`, 3 is `paused`,
75 is `retry`, anything else is `failed`, and the exit status itself is never changed. `failed_step`
is the step that was running (started and not yet done) for `retry` and `failed`, else `null`.
`steps_done` lists the finished steps in order and `owner_steps` the ones left for the owner.

A failure between two steps (after `ck_result_done`, before the next `ck_result_step`, for example a
busy lock: 75) has no running step, so `failed_step` is `null` for `failed` and `retry` too; the app
must not assume it is set.

A signal ends the process with the status the shell would give, 128 plus the signal number (143, 130
and 129), after the library has run the cleanup (below) and stopped the shell's running background jobs (the
child of `ck_result_run`) and every process under them; with `--json`, once the first step has started,
the result is printed as `failed` too. TERM, INT and HUP are ignored while the cleanup and the result
run, so a signal sent to the whole process group cannot cost the document, and are restored to the
default afterwards. A command the cleanup starts (or `ck_result_run` called from it) inherits TERM,
INT and HUP ignored, so a hung cleanup command stops only on KILL. A signal the verb inherited
ignored stays ignored, because bash cannot trap it. SIGKILL and a crash leave no document, or a
truncated one, which the app treats as an unknown outcome.

`ck_result_begin` installs the library's `EXIT`, `TERM`, `INT` and `HUP` traps, in text mode and in
`--json`, so a verb calls it before anything that needs cleanup (a lock, a temp dir). A verb's cleanup is
a function whose name it puts in `CK_RESULT_CLEANUP`: the library calls it once, with the exit status, on
every exit and on a signal, before the first step as well as after, in text mode as well as in `--json`.
Its stdout goes to stderr, and the name is used only if it is a declared function. Before the first
step, and in text mode, the trap runs the cleanup and nothing else, and the exit status is the verb's.
An `EXIT` trap that is already set when `ck_result_begin` runs is refused (exit 1, naming
`CK_RESULT_CLEANUP`): it is never dropped and never chained. One set later is a bug in the verb too, but
it is found only at the next library call (`ck_result_step`, `ck_result_done` or `ck_result_end`), which
exits 1 and says so; a trap replaced after the last call, followed by a plain `exit`, is not detected.

A signal is only handled between commands, so `ck_result_run CMD...` is the one way to run a long step,
in both modes. Between `ck_result_begin` and `ck_result_end` it starts the command in the background with
the caller's stdin (a plain `cmd &` in a script gets `/dev/null`, which would lose a secret passed on
stdin), waits for it and returns its status, so a signal is handled at once, even one sent to the verb's
pid alone; the library's traps then stop the child and every process under it. Before `ck_result_begin`
and after `ck_result_end` the library has no traps, and it runs the command in the foreground. In the
background the command runs in a subshell: a shell function given to `ck_result_run` cannot change the
verb's variables, its directory or the library's state (no `ck_result_step` from inside it), and its
`exit` ends only that subshell, whose status `ck_result_run` returns.

The stop takes one snapshot of the process table (`ps`) and sends TERM to the exact process ids of the
child and everything under it in that snapshot, never to a name or a pattern; if `ps` fails, only the
child is stopped. Only running jobs count as the child, and with a snapshot a job counts only if the
verb is its parent. A process started during the stop, or one that has detached (with `setsid`, or
reparented to init), can escape, and a `kill -9` of the verb stops nothing. A process owned by another
user (under `sudo`) cannot be signalled and survives. A process in the snapshot can end and its id be
reused before the TERM reaches it, so the TERM can, rarely, reach an unrelated process of the same
user.

If `jq` fails, a plan or step call exits 1 with nothing on stdout, and a result that cannot be built
prints nothing: a message goes to stderr and `ck_result_end` returns 0, so the verb's own exit status
stands, under `set -e` too.

### The catalog

`libexec/ck/catalog.tsv` holds the text of plan steps and owner steps. Lines starting with `#` and
blank lines are skipped. Every other line is four columns, separated by one tab each, with `-` for a
column that has no value:

| Column | A step | An owner step |
|---|---|---|
| `id` | the catalog id, like `join.tailnet` | the catalog id, starting with `owner.` |
| `does` | what the step does (the plan's `does`) | `-` |
| `why` | why, for the docs, or `-` | why the owner does it (the document's `why`) |
| `command` | `-` | the command, with `{slot}`s |

Each text is printable ASCII, 1 to 300 characters. A slot is filled by `ck_plan_owner` and
`ck_result_owner` from `SLOT=VALUE` arguments, only with a value that is a codename; every slot of the
command needs a value and a value for a slot the command doesn't have is refused. An id that isn't in
the catalog is a bug in the verb, exit 1, and its id is never printed as text. `tests/crewkit-json.bats`
checks the file's shape (four columns, a valid id, text in the pattern, no id twice).
