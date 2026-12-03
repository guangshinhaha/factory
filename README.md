# factory

Daemon-less software factory on T3 Code: turns `ready` GitHub issues into reviewed, merged PRs.
A T3 scheduled task runs the `factory:foreman` skill every 3 minutes while work is in flight and every
60 minutes when the repo is idle; each fire sets the next interval (`sf-init` prints the calls that
create the task). See CLAUDE.md for the layout and the plan issue (#11), and `docs/decisions/t3-dispatch.md`
for how stations are dispatched.

## Config

Set in the target repo's CLAUDE.md, on its default branch. `sf-init` adds `factory-concurrency` and `factory-sensitive`.

- `shinstack-mode: auto|supervised|manual`: how far the factory goes on its own (merge needs `auto`).
- `factory-merge-target: dev|prod`: where a merge to the default branch goes. The factory merges on its
  own only with exactly one line saying `dev`; with `prod` or no line, every PR waits for you. Write it
  yourself: `sf-init` never adds it. Even with `dev`, a PR waits for you when it changes the merge
  settings, or a path in `lib/merge-gates` (CI and hooks, credentials, infrastructure, removed tests)
  or in the repo's `.github/factory-merge-gates` (same format). The issue comment says why and gives
  the merge command. See `docs/decisions/merge-rules.md`.
- `factory-concurrency: N`: live Runs for this repo (default 2).
- `factory-release-path: #N`: while issue N is open, only the ready issues on its list lines (`- #12`,
  `1. #12`, `- [ ] #12`; prose mentions don't count) start, in list order. N closed: no path, all ready
  issues start. Not exactly one `#N` line, or an N that doesn't exist: `sf-state` errors and nothing starts.
- `factory-sensitive: true|false`: with `true`, review stays on Claude (`claude/opus`) and ignores any
  `factory-model.review` line.
- `factory-model.<station>: <agent>/<model>`: overrides a station's worker. Stations: `intake`, `plan`,
  `build`, `review`, `verify`, `debrief`. Agents: `claude`, `codex`, `antigravity` (the model is the exact id T3 lists, e.g.
  `antigravity/gemini-4-hydrogen`; the repo's code then goes to that provider). Not added by `sf-init`. Defaults
  (in `bin/sf-act`): intake `claude/sonnet`, plan `claude/opus`, build `claude/sonnet`, review
  `claude/opus`, verify `claude/opus`, debrief `claude/haiku`. A malformed or repeated line,
  or an unknown station or agent, stops the issue naming the line.

- `factory-build-dirs: <path>[,<path>...]`: build folders (relative to the repo root, separated by commas
  with no blanks, e.g. `shell/src-tauri/target,web/node_modules`) that each fire removes from factory
  worktrees no station uses, when git ignores them and tracks nothing in them (`sf-reclaim`, #173).
  Everything inside a declared folder is deleted, `.env` included; ignored files outside the declared
  folders are never touched. Read from the default branch only, so a PR can't widen it before it merges.
  A path that is absolute, has a `.`, `..`, `.git` or dash-led part, holds anything but ASCII letters,
  digits and `._-/`, or differs in ASCII case from the folder on disk is refused. A worktree where git
  tracks any path with a non-ASCII byte is skipped whole: macOS folds more than ASCII case (a Kelvin-sign
  K opens `k`) and git doesn't, so such a tracked file could hide in a declared folder. A blank inside the
  list, an empty path, or a malformed or repeated line makes the fire remove nothing. Not added by `sf-init`.

In the environment: `FACTORY_MAX_RUNS` also caps the repo's live Runs (default 4); the lower of the two caps wins.
