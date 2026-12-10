# factory

Daemon-less software factory on T3 Code: turns `ready` GitHub issues into reviewed, merged PRs.
A T3 scheduled task runs the `factory:foreman` skill every 3 minutes while work is in flight (10 while only stations are running; their completion wakes it)
and every 60 minutes when the repo is idle; each fire sets the next interval (`sf-init` prints the calls that
create the task). See CLAUDE.md for the layout and the plan issue (#11), and `docs/decisions/t3-dispatch.md`
for how stations are dispatched.

## Stall watchdog (#207)

After `sf-act`, each fire runs `sf-watch`: for a `ready` issue whose PR (or, with no PR, the issue itself) has not
moved for an hour (`SF_WATCH_STALL_SECS`), it runs the pinned merge through `sf-ship` when the PR is green, verified and reviewed at its head (and its
worktree is clean and current), so the watchdog never stops an issue the normal path would not, (a PR the merge rules reserve for you answers PARKED and is only reported), reruns a transient CI failure
once, marks a finished draft PR ready and starts CI, and says why a ready issue with a free slot has not started.
Each action leaves one `stall` marker comment; the first time a class appears the repo gets one `foreman stall:
<class>` issue; and the issue `factory: daily status` gets one line a day (merged today, median open-to-merge,
stalled now). It never stops an issue, and it stays quiet about a merge RETRY that #196's retry-stall already said.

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

In the environment: `FACTORY_MAX_RUNS` also caps the repo's live Runs (default 4); the lower of the two caps wins.
