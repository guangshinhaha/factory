# Dispatch on T3 Code instead of Orca (issue #112)

Date: 2026-11-24. Status: accepted by Shin ("replace Orca outright"). Supersedes `orca-run-lifecycle.md`
for how stations are started and read; the station contracts are unchanged.

## Why

The factory started stations as Orca workers through the `orca` CLI. In a T3 Code session that
precondition doesn't hold, so a builder started there ran as a plain child with no evidence gate,
review station or auto-merge. The gates themselves (sf-ship, sf-hold, sf-stop, gantry, the
`factory-result:` line) read only GitHub, so only the dispatch layer is Orca-specific.

## The constraint

T3 exposes `delegate_task`, `task_status`, `t3_thread_read`, `t3_thread_list`, `schedule_task`,
worktree isolation and PR link/watch as MCP tools. A POSIX shell script cannot call them. So the
shell scripts keep deciding and gating, and an agent session does the dispatching.

## Decision

1. **The foreman is an agent.** `factory:foreman` runs as a T3 scheduled task (`schedule_task`,
   on a timer, in the repo) in place of the Orca automation and `sf-tick`. Each fire is
   stateless and converges: it reads state, does the next actions, exits.
2. **Shell decides, agent dispatches.** `sf-state` prints the actions as now. `sf-act` carries out
   the GitHub-only ones (comments, labels, merge via `sf-ship`). For an action that needs a worker,
   `sf-act` prints one `{"dispatch": ...}` request (station, brief, branch, model) instead of
   calling Orca; the foreman answers it with `delegate_task` (`isolation: shared`; the script already made the worktree and recorded the dispatch).
3. **State is GitHub plus the T3 thread list.** No local state file. See "Records" below for
   the formats (PR 3).
   - Runs, tasks, dispatches and results are marker comments on the issue.
   - The foreman reads a finished station's `factory-result:` line with `t3_thread_read` and posts
     it as a `result` marker. `sf-state` and `sf-act` then read results from GitHub, not from T3.
   - Liveness comes from the thread list. The foreman writes it to a per-fire temp file named by
     `FACTORY_T3_THREADS`. A thread the list doesn't show counts as "unknown", as `live_worker`
     does today: retry next fire, never assume gone.
4. **Contracts do not change.** Result-line JSON shapes, the evidence gate, the Opus verifier,
   the round limit, "merge only on a green gate with `--match-head-commit`".
5. **Cleanup** (closed issue, Run over): `sf-act` emits a `cleanup` request with the worktree path;
   the script has already removed the worktree and merged branch; the foreman only archives the listed threads.
6. **Review model.** Default `claude/opus` since 2026-11-26: the owner has no Codex access, and
   `codex-auto-review` is not a model T3 lists (#128). A repo picks another reviewer with
   `factory-model.review`, including `antigravity/<model>`. Another provider is opt-in per repo,
   never a default: plugin updates reach every repo unattended, so a default would send each
   repo's code to that provider without a per-repo choice. The foreman never moves a request to
   another provider.
7. **The run cap is per repo.** Records are one repo's comments, so `FACTORY_MAX_RUNS` caps that repo's
   live Runs; there is no cap across repos and no `sf-tick` host lock. Intended: each repo has its own
   schedule, and the schedule never overlaps itself.
8. **Orca is removed**, not kept behind a flag (CLAUDE.md: no backward compatibility).

## Seam

`lib/orch.sh` (PR #114) holds every call to the dispatch layer behind `orch_*` functions.
PR 3 added `lib/orch-t3.sh` with the same function names, arguments, exit codes and output shapes,
behind a temporary switch. PR 6 removed the switch and the Orca implementation: `lib/orch.sh` is now
the contract and sources `lib/orch-t3.sh`.

## Records (PR 3)

Every record is a comment by OWNER, MEMBER or COLLABORATOR whose last line is the existing marker
grammar, `<!-- factory:{"kind":...} -->`. That gives one grammar and one parser. Kinds the older
readers don't know are ignored by them. A `>` inside the JSON is written `\u003e`, so a brief can't
close the HTML comment early. A backslash before a `u` is written `\u005c` and control characters are
dropped, because `gh` rewrites some escapes on read ([solution](../solutions/gh-rewrites-escapes.md)). All comments on the repo are read in one paginated
`gh api repos/<repo>/issues/comments` call per process, then cached in that process's temp dir.

| kind | fields | written by |
|---|---|---|
| `run` | `run`, `objective` (`factory <repo>#<n>`) | `orch_run_create` |
| `task` | `run`, `task`, `title`, `deps` (ids), `spec` (the brief) | `orch_task_create` |
| `dispatch` | `task`, `dispatch`, `agent`, `model`, `worktree` | `orch_worker_start` |
| `redispatch` | `dispatch` (one more request for a missing thread) | `orch_inbox` |
| `restop` | `dispatch` (one more stop for a thread that keeps a worktree in use; the 4th tells a person) | `orch_worktree_rm` (#168) |
| `status` | `task`, `status` (`completed`, `failed` or `ready`), `result`? | `orch_task_complete`, `_fail`, `_ready` |
| `result` | `dispatch`, `outcome` (`succeeded`, or anything else to fail), `body` | the foreman |
| `triage-sent` | `untriaged`, `stale` (issue numbers; one comment per batch, on its first issue) | `sf-triage sent`, run by the foreman (#127) |

**Triage batches.** Which issues the owner has been asked about is these markers, not the thread
list: `t3_thread_list` can't filter on archived threads, so a batch could come
back after the owner archived it. So a batch goes out again only when an issue no marker has named
joins a list; a list that only shrinks sends nothing, and neither does an issue that was sent as
untriaged, got a label and lost it again. A `stale` marker older than the issue's last `ready` label
or reopen no longer counts. A batch counts as sent once its thread exists: if that thread then fails,
it shows as failed in T3, and `factory:triage` by hand lists the same issues.

- **Ids.** A Run is `t3.<issue>.<UTC yyyymmddHHMMSS>`, a task `<run>.<k>`, a dispatch `<task>.d<k>`.
- **Status** is folded in comment order, as in Orca. A task starts `pending` and becomes `ready`
  once all its deps are `completed`. A `dispatch` marker makes it `dispatched`. The first `result`
  for its current dispatch makes it `completed` or `failed`, and later results are ignored. A
  `status` marker sets the status directly.
- **Thread snapshot** (`$FACTORY_T3_THREADS`): `{"total","threads":[{"id","title","status","updatedAt","lastMessage"}]}`,
  written by `sf-snapshot` from the saved pages of `t3_thread_list` (`id` is its `threadId`; `total` is the largest count
  a page names; a thread on two pages keeps its newest row). The foreman doesn't write or reshape it itself: every tool
  call re-reads the whole fire, so the calls it spent on this were most of an idle run's cost (#155). `sf-snapshot` also
  lists the finished station threads with no result marker, and the ones to settle (#168). A snapshot holding
  fewer ids than `total` is refused as cut short, so a missing page can't pass as a missing thread
  and get a station dispatched twice (#144). A thread belongs to the dispatch whose id, in brackets, starts its title
  (`[D] acme/app#7 build`) or ends it (the earlier form). If several match, a live one wins. A missing or malformed snapshot fails
  inbox and worktree reads, and makes liveness unknown.

## Requests (PR 3)

Calls that must make something happen in T3 append one JSON line to the per-fire file
`$FACTORY_T3_REQUESTS`. The foreman reads that file after `sf-act` exits. A line is written once per
file. Repeat calls are idempotent: a second `orch_worker_start` reuses the task's open dispatch and
posts no new marker. A dispatch whose thread is still missing is requested again by the next fire's
inbox read, so a crashed fire converges.

Those repeat requests are capped (#151). Each one is counted by a marker,
`{"kind":"redispatch","dispatch":D}`, posted before the request. After 3, the inbox escalates the
dispatch instead, so `sf-act` nudges it once and then stops the issue. A thread that is never
matched therefore can't start new workers without end. A request already in this fire's file is
neither counted nor escalated.

```json
{"dispatch":{"id":D,"title":"[D] <repo>#<n> <task title>","repo":R,"issue":N,"run":RUN,"task":T,
             "station":"build","agent":"claude","model":"sonnet","worktree":"<dir>","brief":"<spec>"}}
{"stop":{"dispatch":D,"thread":TH|null,"title_prefix":"[D]"}}
{"send":{"dispatch":D,"thread":TH|null,"title_prefix":"[D]","subject":S,"body":B}}
{"cleanup":{"repo":R,"issue":N,"worktree":"<dir>","branch":"<name>-<n>","threads":[{"dispatch":D,"thread":TH|null}]}}
{"schedule":{"scheduledTaskId":ID,"everyMs":180000|3600000,"was":MS,"prompt":"<the prompt, its last line naming everyMs>"}}
```

- The foreman must give the thread the request's `title`, because that is how the snapshot finds it.
  The dispatch id comes first: T3 stores a delegated thread's title cut to 72 characters (69 and
  `...`), so an id at the end is lost for a long repo name (#151). A title ending in `[D]`, the
  earlier form, still matches.
- Worktrees are plain `git worktree` checkouts at `<checkout>.worktrees/<name>`, created and removed
  by the script itself. `sf-act` needs the path at once (`prep` reads it back), so this cannot wait
  for a request. Removal refuses a dirty tree, and the branch is deleted only if it is merged
  (`git branch -d`). `cleanup` tells the foreman to archive the listed threads.
- The seam has no terminal or automation verbs. Its one schedule verb, `orch_schedule_set`, writes the
  `schedule` request; see "Heartbeat" below.

## Heartbeat (#161)

A fixed 15-minute timer cost about 96 model sessions a day per repo, most finding nothing to do, and
made a finished station wait up to 15 minutes for its next step. So each fire sets the next interval:

| State | `everyMs` |
|---|---|
| A live Run, a station thread running, a factory PR waiting on checks, an action other than `hold`, or a dispatch this fire | 180000 (3 min) |
| None of those | 3600000 (60 min) |

Work that waits only on the owner is not in flight: a live Run whose issue is labelled `consult-shin`
and whose one open task is its ready ship task (`sf-act` leaves that ship ready until a person removes
the label, so `sf-state` gives `ship` every fire) counts in neither `live` nor `acts`. Such a repo settles
at 60 minutes, so the owner's answer can take up to an hour to be picked up. Other live work in the
repo, and a `consult-shin` issue whose stations are still running, still give 3 minutes.

- **The decision is a gate script**, `sf-heartbeat`, not skill prose. It is a new script rather than a
  part of `sf-snapshot` or `sf-state`: it must run after `sf-act`, to see this fire's dispatch requests
  and the state `sf-act` left, while `sf-snapshot` runs before the results are posted, and `sf-state`
  decides what to do, not when to fire again. It makes no call of its own: it reads `sf-state`'s
  summary (`$FACTORY_STATE_SUMMARY`: `live`, `checks`, `acts`), the thread snapshot and the requests file.
  `checks` comes from `statusCheckRollup` on the `gh pr list` call `sf-state` already makes: an open PR
  on `<repo>-N`, `<repo>-N-*` or `debrief-<repo>-N` with a check run not `COMPLETED` or a status
  `PENDING` or `EXPECTED`. A station thread is running when its title has the `[t3.<n>....]` tag and its
  status is not one that ends a turn.
- **Where the id and interval live.** A fire sees only its prompt, not its scheduled task's id, and
  `list_scheduled_tasks` is not for a scheduled run to find its own task. So the prompt's last line
  says both: `scheduled task <id>, every <ms> ms`. `sf-init` prints two calls: one creates the task at
  the old 15 minutes, the second, with the id T3 returned, adds that line and sets 3 minutes, so a
  missed second call never leaves a task at 3 minutes. The interval is T3 state in the scheduled-task
  record, not a local file.
- **Idempotent.** `sf-heartbeat` writes a `schedule` request only when the interval it picks differs from
  the prompt's. The foreman answers it with one `schedule_task` call that sets `schedule.everyMs` and the
  prompt (with its last line rewritten) together, so the next fire reads the new value. A steady state
  makes no call.
- **Failing safe.** Only ever those two values, so a fire that dies leaves a schedule that fires again.
  A fire that stops early, or whose `sf-heartbeat` or `schedule_task` fails, leaves the interval as it was
  and says so in its final line. A prompt with no id line (tasks made before #161) is never adapted.
  The prompt is written back as the task's next one, so `sf-heartbeat` refuses one whose text before the
  id line doesn't name `factory:foreman`: a prompt cut to its last line would otherwise stop the factory
  without a word.
- **Accepted costs.** A Run held on a usage limit has a failed task, so it is not live and the repo drops
  to 60 minutes: its restart can come up to an hour after the reset. A non-hold action that fails every
  fire (say, a cleanup of a dirty worktree) keeps the repo at 3 minutes until someone fixes it. So does a
  cleanup kept waiting on a thread that won't stop (#168), after the factory has told a person.
- Not here: a GitHub webhook trigger with a 60-minute backstop, for after T3 Connect is available.

## Completion wake (#164)

When a delegated station finishes, T3 posts a `notification` item (`Delegated task "[<dispatch>] ..." finished`)
to the thread that dispatched it, and that starts a new run there. Before #164 the run only reported the result,
so each station handoff waited for the timer. Now a wake runs a full fire (`skills/foreman/SKILL.md`, "Wakes"),
and the timer is the backstop for a station that dies without a notification.

**Why a wake can't start a station twice.** Read from T3 on 2026-12-03, without changing anything:

- The scheduled task has a `boundThreadId`, and every timer fire on desktop-ai-companion and govapps was a
  run in that one thread (`freshSession: true` gives each timer fire a new model session, not a new thread).
  The wakes for #134, #144, #163 and #164 were runs 7, 8, 10 and 11 in the same thread.
- A thread has one `activeRunId`, and its runs are numbered in order. On another thread, a `notification`
  that came during run 26 (requested 03:11:32.767) was queued as run 27 and started at 03:11:34.654, after
  run 26 ended at 03:11:34.209. A user message sent during a run went into that run. No two of 45 runs on
  three threads overlapped.

So fires in one repo run one after another, whether a timer or a wake started them. A later fire sees what an
earlier one did: the `dispatch` marker on GitHub, and the station's thread in the list. The 03:04 fire's two
intake threads were made at 03:06:30 and 03:06:35, before that fire ended at 03:06:41. The repeat cap (#151) still bounds a thread the list doesn't show yet. This is the same
ordering timer fires and `run_scheduled_task_now` already relied on.

Not yet seen: a timer fire that comes while a wake runs. Going by the thread model it queues like the
notification did. If T3 ever ran it alongside, two fires could request the same station: #124 already asks
for this check on a live run.

**Which wakes fire: `sf-wake`.** A wake makes one `list_scheduled_tasks` call, alongside its thread list
(a wake is not a scheduled run, so T3's "don't look up your own task" note doesn't apply). `sf-wake` reads
that result and the page's `currentThreadId`, with no call of its own. It fires only for the task titled
`factory-<owner>/<repo>` that is enabled and whose `boundThreadId` is this thread. Otherwise it skips, and
the timer stays the backstop. Three reasons:

- **The off switch.** To stop a repo's factory, disable its scheduled task in T3 (or delete it). The timer
  stops, and every wake skips, so a station finishing doesn't dispatch the next one or merge. Stations
  already running finish; their results are posted by the first fire after the task is enabled again.
  Without this check, a Run would keep moving station to station on wakes alone.
- **Only the bound thread is serialized.** A foreman run by hand in another thread gets wakes from its own
  stations. Those runs aren't ordered against the bound thread's fires, so a fire there could read a
  `dispatch` marker before the other thread's `delegate_task` made the thread, and request it again.
  `sf-wake` skips them.
- **The heartbeat reads the task's prompt as it stands.** A wake's message has no task id or interval, and a
  prompt remembered from earlier in the session could be stale (say, the owner edited it). `sf-wake` writes
  the live prompt to a file and `sf-heartbeat` reads it from there, so nothing is pasted. A prompt without the
  `scheduled task <id>, every <ms> ms` line (every task made before #161) gives `not adapted`, as for a timer fire.

It is a gate script, not skill text, because the decision is a match over a JSON listing: the fakes can test
it, and it costs no tool call beyond the listing.

**Cost.** Two wakes close together make two fires, and the second usually finds nothing to do. One wake also
replaces up to one timer interval of waiting per station handoff. With wakes moving live Runs forward, the
3-minute interval for a running station (#161) mostly acts as the backstop.

## Settle and reclaim (#168)

The owner couldn't tell which threads were done, and the disk filled up. Read from T3 on 2026-12-03:

- **Station threads have no T3 worktree of their own.** They are dispatched with `isolation: shared`, and
  `t3_thread_read` reports the foreman's own worktree (branch `t3/run-factory-foreman`) as each one's
  `worktreePath`. The only worktrees a Run owns are the factory's `<checkout>.worktrees/<name>`.
- **Settling removes nothing.** The factory-live-test verify thread was settled at 06:02:08Z and the
  worktree it reports was still on disk afterwards. Settled threads stay in `t3_thread_list`, so the
  snapshot still finds them.
- `t3_thread_list` rows carry `createdBy` and `settled` but no `worktreePath`; only `t3_thread_read` has that.

Decisions:

1. **Settle.** `sf-snapshot` prints `settle <issue> <dispatch> <threadId>` for a thread whose title has a
   `[t3.<n>....]` tag, whose turn is over, whose dispatch has a trusted result marker on its issue, and whose
   row says `createdBy` `"agent"` and `settled` `false`. The foreman settles each one in step 3. The foreman's
   own thread, a triage batch and a thread a person made have no tag or no `agent` maker, so they never match,
   and a row without those two fields is never settled. A result posted in a fire is settled by the next one.
   A station thread that ended without a result stays unsettled: it is the one a person may want to read.
2. **Worktrees.** Removal stays where it was: `sf-state`'s `cleanup` (closed issue, no live Run, no agent,
   no open PR on the branch) and `orch_worktree_rm`. `orch_worktree_rm` now also refuses while any thread of a
   dispatch on that worktree has a turn that is not over (running, waiting), or when there is no snapshot. An
   abandon fails the open tasks and asks for a stop in the same fire, so `sf-state` saw no agent while the thread
   still ran, and the worktree was removed under it. That one stop may not land (the foreman skips a
   `stop` with no thread, or `t3_thread_interrupt` fails), so while the worktree is in use `orch_worktree_rm`
   asks for the stop again, each time counted by a `restop` marker posted first, 3 times at most (a stop
   already in the fire's requests is not counted). Then one more `restop` marker tells a person on the issue
   to stop the thread, and later fires ask nothing. In use is exit 3, which `sf-act` logs without failing. The
   other refusals are unchanged: a dirty worktree or one
   with untracked files (`git status --porcelain`, and `git worktree remove` without `--force`), another repo's
   checkout, and an unreadable one. A branch is deleted only with `git branch -d`, so commits that are on no
   other branch stay on it. A detached worktree never matches a factory branch name, so it is never removed.
   A stopped (parked) Run keeps its worktree for triage.
3. **Accepted limits.** A dispatch on the worktree whose thread the snapshot doesn't hold counts as not using
   it: refusing would also block the cleanup of a dispatch whose thread never started. Git's refusal of a dirty
   worktree and `git branch -d` still bound the loss. Settling trusts any thread an agent made whose title
   carries a station tag; a settle can be undone. Two more are filed in #178: a result marker that doesn't
   parse counts as posted, so its thread is settled; and `git worktree remove` deletes git-ignored files
   (`.env`) in a clean worktree, which predates this.
4. **Not here.** The build output of a parked or between-stations Run: see Build output (#173) below.
   The T3 worktrees of threads an owner's session starts with worktree isolation (#174): they are not factory
   records, and finding them costs one `t3_thread_read` per thread. The foreman never removes a T3 worktree.

## Build output (#173)

On 2026-12-03 three desktop-ai-companion factory worktrees held 9.8 GB of git-ignored
`shell/src-tauri/target`. The Mac reached 157 MB free, and T3 and four station threads failed with
SQLITE_FULL. A worktree lives as long as its Run, and a parked Run keeps it for triage, so removing
worktrees sooner doesn't fix this. Removing the build output inside them does.

- **The repo declares its build folders**: `factory-build-dirs: <path>[,<path>...]` in CLAUDE.md, read from origin's
  default branch (as `factory-model` is). A PR that widens the list doesn't take effect from its own branch.
  `git clean -X` was rejected because it would delete `.env` and other ignored local files. A shared
  `CARGO_TARGET_DIR` was rejected because it needs env that `delegate_task` can't pass. A built-in
  per-language list would be a guess.
- **`sf-reclaim`, a gate script the foreman runs on every fire after `sf-act`.** It is not part of `sf-act`
  because the foreman skips `sf-act` when every action is a hold, and parked Runs are the ones that keep
  their build output longest. A folder is removed only from a factory worktree (listed by git, directly in
  `<checkout>.worktrees/`, on a factory branch, sharing this repo's git dir, never the main checkout), only
  when `orch_worktree_idle` says no worker uses it or may soon, only when the path has no `.`, `..`, `.git`
  or symlinked part, each part has exactly the declared name on disk, and it resolves inside the worktree,
  and only when git ignores it and tracks nothing in it (matched case-insensitively). With no thread
  snapshot nothing is removed. Everything inside a declared folder goes, `.env` included.
- **Case (review of #180).** On a case-insensitive disk with `core.ignorecase`, `check-ignore build/`
  matches a tracked `Build/`, and a case-sensitive `ls-files build` misses its files, so a declared `build`
  deleted tracked files and uncommitted edits. The shell's `pwd -P` keeps the case it was given, so the
  fix compares each path part with the names a wildcard reads from its parent, and `ls-files` uses `:(icase)`.
  Both close the gap for ASCII only. APFS also folds beyond ASCII (the Kelvin sign U+212A opens `k`, the
  long s U+017F opens `s`), and git folds ASCII only, so a tracked `Kit/tool.sh` with a Kelvin K was still
  deleted from an ASCII `kit/` on disk (re-check of #180). Rather than follow a filesystem's folding rules,
  `sf-reclaim` skips any worktree whose index holds a path with a non-ASCII byte (read with `ls-files -z`
  under `LC_ALL=C`), and says why once. An index it can't read counts the same. Limit: a repo that tracks
  any non-ASCII path gets no reclaim at all. Moving the folder aside and comparing `ls-files --deleted`
  would lift that limit, at more cost and moving parts.
- **Idle is stricter than `orch_worktree_rm`'s check.** A dispatch that is still its task's open dispatch
  counts as in use even with no thread in the snapshot. That covers a station requested in this fire, a
  thread the snapshot lacks, and one that ended without a result and may be nudged. Waiting costs a fire.
  Deleting under a running build would break it.
- **Cost.** A station that runs after a reclaim (review, verify, build r2) builds from scratch. A repo with no
  `factory-build-dirs` line, or no declared folder present, makes no records read.
- **Low disk.** Each run also checks free space where the checkout lives (`df -Pk`). Under 2048 MB it prints
  `disk low: <n> MB free on <dir>`, and the foreman ends its final line with `DISK LOW`.

## Stopped without reporting

The thread list can't say "stopped without reporting" by itself. All it shows is a thread whose
turn ended (`completed` or `idle`). `orch_inbox` raises Orca's escalation for a dispatched task
whose thread has ended and which has no `result` marker. Its `created_at` is the thread's
`updatedAt`, which `sf-state` compares with the nudge marker. So the foreman must post the result
markers for every finished thread (from `t3_thread_read`) **before** it runs `sf-act`. Otherwise a
finished station reads as silent and gets nudged. The snapshot must carry `updatedAt`, or repeat
escalations can't be ordered. Station threads that ended `failed`, `interrupted`, `cancelled` or
`rolled_back` show up as a worktree agent with outcome `failure` (the retry path). Intake and plan
have no worktree row, so any finished intake or plan thread escalates instead.

## Order

1. Seam in `lib/orch.sh` (#114). 2. This doc. 3. Markers and the thread snapshot in `sf-state`, with fakes.
4. `factory:foreman` skill and the T3 scheduled task in `sf-init`. 5. Station skills and brief:
"Runs as: T3 child", result by thread read. 6. Delete Orca, update docs and metadata, release 0.4.0.
