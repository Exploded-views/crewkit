# Security

## Reporting

Report a vulnerability through GitHub's private vulnerability reporting on this repository
(Security tab, "Report a vulnerability"). Don't open a public issue for it.

Include the file, what goes wrong, and the impact. Describe the class of problem; there's no
need to post a working exploit. Expect an acknowledgement within a week.

## Scope

- `tools/scrub.sh`: a match it should catch but doesn't, or any path where it prints matched text.
- Skills or rules that would lead Claude to print a secret, bypass a permission refusal, or act
  on an approval that isn't the owner's.
- CI configuration: unpinned actions, credential persistence, or token permissions wider than
  `contents: read`.

## What this repo does to stay safe

- No secrets, client data or personal details in the repo; placeholders only.
- `tools/scrub.sh` runs before each commit (with a private denylist kept outside the repo) and
  in CI (secret rules only). It prints counts and file names, never the matched text.
  A reviewed `.scrub-allow` can exempt single `long-hex` or `uuid` values by hash; never the
  denylist or any other rule. A hash line looks like a 64-hex secret, so every change to that file
  needs human review.
- CI actions are pinned by full commit SHA, checkout doesn't persist credentials, and the
  workflow token is read-only.

## Known gaps

- **A lead pane is protected only when you go through crewkit.** A lead pane is the herdr pane
  where a machine's main agent works. `pane-ask` refuses to type into one for every caller and
  every agent kind, because the check is in its own code, and it now also refuses any caller
  that isn't a machine's bridge (a guard rail, not enforcement: it is an environment check that stops accidents, not a determined caller, because a caller can claim another pane or unset the variable).
  Across machines only a bridge prompts, and only another bridge; on one machine, sessions use
  `SendMessage`. But an agent that runs `herdr agent prompt` against a lead pane directly isn't
  stopped by anything yet. The planned
  lead-pane guard is a Claude Code hook, so once it ships it will stop Claude agents only.
  Codex, opencode and other agents stay unguarded until the guard is ported to their own hook
  systems, which is later work. If you run those agents next to a lead, keep that in mind.
