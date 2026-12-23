# ob: append one line to an outbox

`ob.py` appends one protocol line to an outbox file. It reads which outbox to use from a config
file. It has no built-in outbox, so a missing or bad config can never write anywhere.

## The line

The line has this shape:

```text
<owner>-<N>@1 <kind> to=<to> scope=<scope> needs=<needs> due=<due> by=<owner> | [<now>] <text>
```

- `<owner>` is the config's `owner`. `by=` is always the same owner.
- `<N>` is the highest number already used by that owner's lines in the file, plus one. It is 1 for
  an empty or missing file. Only lines that start with `<owner>-<digits>@<digits>` and a space count.
- `<now>` is the current UTC time, `YYYY-MM-DDTHH:MMZ`. The tool stamps it in front of your text.
- `<due>` is the `due` argument if you give one. Otherwise it is now plus 15 minutes when `needs`
  is `owner`, and now plus 60 minutes when `needs` is `none`.

The fields you give are `kind`, `to`, `scope`, `needs`, `text` and, optionally, `due`.

If the file is missing it is created. If it does not end with a newline, one is added first.

## Run it

```bash
python3 tools/board/ob/ob.py CONFIG KIND TO SCOPE NEEDS "TEXT" [DUE]
```

The arguments, in order:

1. `CONFIG`: path to the config file.
2. `KIND`: one of the kinds below.
3. `TO`: who the line is for.
4. `SCOPE`: what it is about.
5. `NEEDS`: `owner` or `none`.
6. `TEXT`: the message, in quotes.
7. `DUE`: optional, `YYYY-MM-DDTHH:MMZ`.

Any other number of arguments prints the usage text and exits with 1.

On success the tool prints the line it appended, and nothing else. For example:

```bash
python3 tools/board/ob/ob.py tools/board/ob/ob.config.example.json info mc board none "quiet check-in"
```

## Config

The config is the first argument. There is no default path and no flag. It is a JSON object with
two keys, as in `ob.config.example.json`:

```json
{"owner": "pm", "outbox": "../outbox/pm.md"}
```

- `owner`: a string of lowercase words joined by single hyphens. Each word starts with a letter and
  may then have letters and digits, for example `pm` or `crew-lead`. A name that ends in a
  digits-only word, such as `pm-1`, is refused.
- `outbox`: a non-empty string. A relative path is resolved against the folder that holds the
  config file, not the current folder.

The config is missing or bad when any of these is true:

- The file cannot be read, or is not valid JSON.
- The JSON is not an object.
- `owner` is missing, is not a string, or does not match the rule above.
- `outbox` is missing, is not a string, or is empty.

## What it refuses

- `kind` must be one of: `task`, `ask`, `answer`, `ruling`, `info`, `ack`, `intent`, `done`,
  `blocked`, `nack`, `revoke`, `status`, `followup`.
- `needs` must be `owner` or `none`.
- `to` and `scope` must be non-empty and use only letters, digits and `: _ . # @ / + -`. No spaces,
  no newline.
- `text` must be non-empty and exactly one line. No control characters (a tab counts), and no line
  or paragraph separators.
- `text` must not start with a date or time you typed yourself, such as `2026-12-08`, `12-08:`,
  `12/08:`, `23:55Z` (or `9:05z`, in either case) or `Dec 8`, also inside `( )` or `[ ]`. The tool stamps the time, so a typed
  one can only be wrong. Dates later in the text are fine. So are leading numbers such as
  `10-15 rows` or `3/5 PRs merged`. `May 5 rows` is refused, because it reads as a date.
- `due` must match `YYYY-MM-DDTHH:MMZ` and be a real time. `2026-02-30T10:00Z` and
  `2026-11-04T24:00Z` are refused.
- The `owner` must pass the config rule above. The same check runs on the owner when the line is
  built.

## Exit codes

- `0`: the line was appended and printed.
- `1`: anything else. This covers the wrong number of arguments (usage text on stderr), a missing
  or bad config (`ob: ...` on stderr), and any refused input above (the error is raised, so
  Python prints a traceback). It also covers a file error, such as an outbox folder that does not
  exist.

Nothing is written on a refusal. All checks run before the file is opened for append. An unreadable
config or a bad argument leaves the outbox untouched.

## Known limits

- One writer at a time. The tool reads the file to find the next number and then appends. There is
  no lock between the two, so two runs at once can use the same number.
- The config is trusted. It decides which file is written. Do not point it at a path you do not
  want appended to.
- A leading date or time is only caught in the forms listed above. A bare `12-08 sweep` or
  `Dec-8` is let through.

## Tests

From the repo root:

```bash
python3 -I -m unittest discover -s tools/board/ob -p 'test_*.py'
```

CI and `tools/linux-gate.sh` run every `tools/board/*/` folder's tests this way, one discover per
folder.

`PM_UNDER_TEST` is the test-mode environment variable. When it is set to a non-empty value, or when
the `unittest` module is loaded, `append` refuses to write to the configured outbox and raises
`PermissionError`. The check compares paths, so a link, a different spelling, or an outbox that is
missing still counts as the same file. The tests use temp files only.
