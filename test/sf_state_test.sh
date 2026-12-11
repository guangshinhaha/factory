# shellcheck shell=sh
# sf-state: the next actions, computed from GitHub (fake gh) and the orchestrator seam (the fake in
# test/fakes/orch-fake.sh).
# Each test builds its world inline with the helpers below. The repo is acme/app.

REPO=acme/app

# fixture <tool> <args...>: stdin becomes the fake's stdout for exactly those args.
fixture() {
  tool=$1
  shift
  key=$(mkkey "$@")
  [ -d "$FAKE_FIXTURES/$tool" ] || mkdir -p "$FAKE_FIXTURES/$tool"
  cat_stdin > "$FAKE_FIXTURES/$tool/$key.out"
}

# fixture_fail <tool> <args...>: the call fails with status 1 and a message.
fixture_fail() {
  fixture "$@" < /dev/null
  echo 1 > "$FAKE_FIXTURES/$tool/$key.exit"
  echo "HTTP 502: Bad Gateway" > "$FAKE_FIXTURES/$tool/$key.err"
}

# An empty world: no issues, no Runs, no PRs, factory-concurrency 2.
world() {
  FAKE_FIXTURES=$TEST_TMP/fx
  export FAKE_FIXTURES
  mkdir -p "$FAKE_FIXTURES/gh" "$FAKE_FIXTURES/orch" "$TEST_TMP/plugin/bin" "$TEST_TMP/plugin/lib"
  cp "$FACTORY_ROOT/bin/sf-state" "$TEST_TMP/plugin/bin/"
  cp "$FACTORY_ROOT/lib/factory.sh" "$FACTORY_ROOT/lib/orch.sh" "$TEST_TMP/plugin/lib/"
  cp "$FACTORY_ROOT/test/fakes/orch-fake.sh" "$TEST_TMP/plugin/lib/orch-t3.sh"
  cd "$TEST_TMP" || fail "test dir not entered: $TEST_TMP"
  printf '# app\n\nshinstack-mode: auto\nfactory-concurrency: 2\n' > CLAUDE.md
  issues '[]'
  runs '[]'
  # prs would run jq to normalise a list; an empty one is already normal.
  printf '[]\n' | prs_raw
  worktrees '[]'
}

issues() { printf '%s\n' "$1" | fixture gh issue list -R "$REPO" --state open --limit 1000 --json number,labels,body,updatedAt; }
# prs <json>: open PRs; a PR without isCrossRepository is from the repo itself (false).
prs() { printf '%s\n' "$1" | jq -c 'map(if type == "object" and (has("isCrossRepository") | not) then . + {isCrossRepository: false} else . end)' | prs_raw; }
# worktrees <json>: the orch_worktree_ps rows.
worktrees() { printf '{"ok":true,"result":{"worktrees":%s,"truncated":false}}\n' "$1" | fixture orch worktree-ps; }
# wt <path> <branch> <issue> [agents json]: a worktree row of repo app.
wt() { printf '{"repo":"app","path":"%s","branch":"refs/heads/%s","isMainWorktree":false,"linkedIssue":%s,"agents":%s}' "$1" "$2" "$3" "${4:-[]}"; }

prs_raw() { fixture gh pr list -R "$REPO" --state open --limit 1000 --json number,headRefName,isCrossRepository,statusCheckRollup; }
runs() { printf '{"ok":true,"result":{"runs":%s}}\n' "$1" | fixture orch run-list; }
# tasks <run> <json>: the Run's tasks, and an empty inbox (inbox_of sets escalations).
tasks() {
  printf '{"ok":true,"result":{"tasks":%s,"runId":"%s"}}\n' "$2" "$1" | fixture orch task-list "$1"
  inbox_of "$1" '[]'
}
inbox_of() { printf '{"ok":true,"result":{"messages":%s,"count":0}}\n' "$2" | fixture orch inbox "$1"; }
# escalation <task> <dispatch> <created_at>: the inbox's "stopped without reporting" message.
escalation() {
  jq -cn --arg t "$1" --arg d "$2" --arg at "$3" \
    '{type: "escalation", subject: "Worker stopped without reporting", payload: ({taskId: $t, dispatchId: $d, stopReason: "finished"} | tojson), created_at: $at}'
}
timeline() { printf '%s\n' "$2" | fixture gh api "repos/$REPO/issues/$1/timeline" --paginate; }

# ready_issue <n> [body]: an open issue labelled ready, readied at 2026-11-01, no comments.
ready_issue_json() { printf '{"number":%s,"labels":[{"name":"ready"}],"body":"%s"}' "$1" "${2:-}"; }
readied() { timeline "$1" '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"}]'; }

# run_json <id> <issue> [created_at] [repo]
run_json() { printf '{"id":"%s","objective":"factory %s#%s","created_at":"%s"}' "$1" "${4:-$REPO}" "$2" "${3:-2026-11-02T00:00:00Z}"; }

attempt='<!-- factory:{\"kind\":\"attempt\"} -->'
comment() { printf '{"event":"commented","author_association":"OWNER","body":"%s","created_at":"%s"}' "$1" "$2"; }

sf_state() { sh "$TEST_TMP/plugin/bin/sf-state" "$@"; }
state() { sf_state "$REPO"; }

test_fresh_ready_issue_starts() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  assert_eq '[{"action":"start","issue":7}]' "$(state)" "actions"
}

test_non_ready_issues_are_ignored() {
  world
  issues '[{"number":1,"labels":[],"body":""},{"number":2,"labels":[{"name":"needs-shin"}],"body":""},{"number":3,"labels":[{"name":"icebox"}],"body":""},{"number":4,"labels":[{"name":"ready"},{"name":"needs-shin"}],"body":""}]'
  assert_eq '[]' "$(state)" "actions"
}

test_live_run_with_dispatched_task_needs_nothing() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"build"},{"id":"t2","status":"pending","title":"review","deps":"[\"t1\"]"}]'
  assert_eq '[]' "$(state)" "actions"
}

test_live_run_with_ready_task_advances() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"completed","title":"build"},{"id":"t2","status":"ready","title":"review"}]'
  assert_eq '[{"action":"advance","issue":7,"run":"run_a","task":"t2"}]' "$(state)" "actions"
}

test_ready_ship_task_ships_the_pr_found_by_branch() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"completed","title":"build"},{"id":"t9","status":"ready","title":"ship"}]'
  prs '[{"number":40,"headRefName":"someone/app-17-other"},{"number":41,"headRefName":"someone/app-7-add-login"}]'
  assert_eq '[{"action":"ship","issue":7,"run":"run_a","task":"t9","pr":41}]' "$(state)" "actions"
}

test_fork_pr_on_a_factory_branch_is_never_shipped() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t9","status":"ready","title":"ship"}]'
  prs '[{"number":66,"headRefName":"app-7-add-login","isCrossRepository":true}]'
  assert_eq '[{"action":"stop","issue":7,"reason":"ship task ready but no open PR on a branch named app-7-*"}]' "$(state)" "actions"
}

test_same_repo_pr_ships_even_when_a_fork_pr_matches_first() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t9","status":"ready","title":"ship"}]'
  prs '[{"number":66,"headRefName":"app-7-evil","isCrossRepository":true},{"number":41,"headRefName":"someone/app-7-add-login","isCrossRepository":false}]'
  assert_eq '[{"action":"ship","issue":7,"run":"run_a","task":"t9","pr":41}]' "$(state)" "actions"
}

test_ready_ship_task_with_no_pr_owes_a_stop() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t9","status":"ready","title":"ship"}]'
  prs '[{"number":40,"headRefName":"someone/app-70-x"}]'
  assert_eq '[{"action":"stop","issue":7,"reason":"ship task ready but no open PR on a branch named app-7-*"}]' "$(state)" "actions"
}

test_dead_run_without_hold_owes_a_stop_and_is_never_started() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"failed","title":"build"},{"id":"t2","status":"pending","title":"review"}]'
  assert_eq '[{"action":"stop","issue":7,"reason":"run run_a task build failed","run":"run_a","task":"t1"}]' "$(state)" "actions"
}

test_dead_run_with_no_tasks_is_skipped_and_the_issue_starts_again() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[]'
  assert_eq '[{"action":"start","issue":7}]' "$(state)" "actions"
}

test_dead_run_with_expired_hold_restarts_the_failed_task() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$(comment "$attempt" 2026-11-01T00:01:00Z),$(comment '<!-- factory:{\"kind\":\"hold\",\"provider\":\"claude\",\"reset\":\"2001-01-01T00:00:00Z\"} -->' 2026-11-01T01:00:00Z)]"
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"completed","title":"build"},{"id":"t2","status":"failed","title":"review"}]'
  assert_eq '[{"action":"restart","issue":7,"run":"run_a","task":"t2"}]' "$(state)" "actions"
}

test_hold_consumed_by_a_restart_no_longer_applies() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$(comment '<!-- factory:{\"kind\":\"hold\",\"provider\":\"claude\",\"reset\":\"2001-01-01T00:00:00Z\"} -->' 2026-11-01T01:00:00Z),$(comment '<!-- factory:{\"kind\":\"restart\"} -->' 2026-11-01T02:00:00Z)]"
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t2","status":"failed","title":"review"}]'
  assert_eq '[{"action":"stop","issue":7,"reason":"run run_a task review failed","run":"run_a","task":"t2"}]' "$(state)" "actions"
}

test_unexpired_hold_waits_and_blocks_every_start_in_the_repo() {
  world
  issues "[$(ready_issue_json 7),$(ready_issue_json 8)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$(comment '<!-- factory:{\"kind\":\"hold\",\"provider\":\"codex\",\"reset\":\"2099-01-01T00:00:00Z\"} -->' 2026-11-01T01:00:00Z)]"
  readied 8
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t2","status":"failed","title":"review"}]'
  assert_eq '[]' "$(state)" "actions"
}

test_three_attempts_since_ready_owes_a_stop() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$(comment "$attempt" 2026-11-02T00:00:00Z),$(comment "$attempt" 2026-11-03T00:00:00Z),$(comment "$attempt" 2026-11-04T00:00:00Z)]"
  assert_eq '[{"action":"stop","issue":7,"reason":"3 attempts since it was last labelled ready"}]' "$(state)" "actions"
}

# Re-readying resets the count, and a dead Run from before the re-ready is history, not a stop.
test_re_readied_issue_after_three_attempts_gets_a_fresh_count() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$(comment "$attempt" 2026-11-02T00:00:00Z),$(comment "$attempt" 2026-11-03T00:00:00Z),$(comment "$attempt" 2026-11-04T00:00:00Z),{\"event\":\"unlabeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-05T00:00:00Z\"},{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-06T00:00:00Z\"}]"
  runs "[$(run_json run_old 7 2026-11-04T00:00:00Z)]"
  tasks run_old '[{"id":"t1","status":"failed","title":"build"}]'
  assert_eq '[{"action":"start","issue":7}]' "$(state)" "actions"
}

# A full page (1000) may be cut off: a live Run whose issue fell off the list would look closed
# and be abandoned. Fail closed instead.
test_a_full_page_of_open_issues_is_an_error() {
  world
  issues "$(jq -cn '[range(1; 1001) | {number: ., labels: [], body: ""}]')"
  if state > /dev/null 2> "$TEST_TMP/err"; then fail "sf-state accepted a full page of open issues"; fi
  assert_contains "$(cat "$TEST_TMP/err")" "open issues not listed: 1000 issues is the page limit" "stderr"
}

# 999 is under the page limit: the list is complete, so sf-state reads it.
test_999_open_issues_and_999_open_prs_are_read() {
  world
  issues "$(jq -cn '[range(1; 1000) | {number: ., labels: [], body: ""}]')"
  prs "$(jq -cn '[range(1; 1000) | {number: ., headRefName: "b\(.)", isCrossRepository: false}]')"
  if ! state > /dev/null 2> "$TEST_TMP/err"; then fail "sf-state refused 999 open issues and PRs: $(cat "$TEST_TMP/err")"; fi
}

test_a_full_page_of_open_prs_is_an_error() {
  world
  prs "$(jq -cn '[range(1; 1001) | {number: ., headRefName: "b\(.)"}]')"
  if state > /dev/null 2> "$TEST_TMP/err"; then fail "sf-state accepted a full page of open PRs"; fi
  assert_contains "$(cat "$TEST_TMP/err")" "open PRs not listed: 1000 PRs is the page limit" "stderr"
}

# Reopening an issue that still has `ready` is a re-ready: its abandoned (dead) Run is history.
test_reopened_ready_issue_with_an_abandoned_run_starts_again() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"},{"event":"closed","created_at":"2026-11-03T00:00:00Z"},{"event":"reopened","created_at":"2026-11-05T00:00:00Z"}]'
  runs "[$(run_json run_old 7 2026-11-02T00:00:00Z)]"
  tasks run_old '[{"id":"t1","status":"failed","title":"build"}]'
  assert_eq '[{"action":"start","issue":7}]' "$(state)" "actions"
}

test_reopened_event_with_no_utc_time_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"},{"event":"reopened","created_at":"yesterday"}]'
  if state > /dev/null 2> "$TEST_TMP/err"; then fail "sf-state accepted a reopened event with no UTC time"; fi
  assert_contains "$(cat "$TEST_TMP/err")" "timeline of #7 has a reopened event with no UTC time" "stderr"
}

test_concurrency_full_starts_nothing() {
  world
  issues "[$(ready_issue_json 5),$(ready_issue_json 6),$(ready_issue_json 7)]"
  readied 5
  readied 6
  readied 7
  runs "[$(run_json run_a 5),$(run_json run_b 6)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"build"}]'
  tasks run_b '[{"id":"t1","status":"dispatched","title":"build"}]'
  assert_eq '[]' "$(state)" "actions"
}

test_starts_oldest_issues_up_to_factory_concurrency() {
  world
  printf 'factory-concurrency: 1\n' > CLAUDE.md
  issues "[$(ready_issue_json 9),$(ready_issue_json 4)]"
  readied 9
  readied 4
  assert_eq '[{"action":"start","issue":4}]' "$(state)" "actions"
}

test_the_first_valid_concurrency_line_wins() {
  world
  printf 'factory-concurrency: x\nfactory-concurrency: 1\nfactory-concurrency: 5\n' > CLAUDE.md
  issues "[$(ready_issue_json 9),$(ready_issue_json 4)]"
  readied 9
  readied 4
  assert_eq '[{"action":"start","issue":4}]' "$(state)" "actions"
}

test_concurrency_defaults_to_two_without_the_claude_md_line() {
  world
  printf '# app\n' > CLAUDE.md
  issues "[$(ready_issue_json 1),$(ready_issue_json 2),$(ready_issue_json 3)]"
  readied 1
  readied 2
  readied 3
  assert_eq '[{"action":"start","issue":1},{"action":"start","issue":2}]' "$(state)" "actions"
}

test_run_cap_reached_starts_nothing_and_other_objectives_are_not_runs() {
  world
  printf 'factory-concurrency: 10
' > CLAUDE.md
  issues "[$(ready_issue_json 1),$(ready_issue_json 2),$(ready_issue_json 3),$(ready_issue_json 7)]"
  for n in 1 2 3 7; do readied "$n"; done
  runs "[$(run_json run_1 1),$(run_json run_2 2),$(run_json run_3 3),{\"id\":\"run_x\",\"objective\":\"shinfactory stages for app\",\"created_at\":\"2026-11-02T00:00:00Z\"}]"
  for r in run_1 run_2 run_3; do tasks "$r" '[{"id":"t1","status":"dispatched","title":"build"}]'; done
  status=0
  out=$(FACTORY_MAX_RUNS=3 sf_state "$REPO") || status=$?
  assert_eq 0 "$status" "exit status"
  assert_eq '[]' "$out" "actions"
  assert_not_called "orch task-list run_x"
}

test_run_cap_defaults_to_four() {
  world
  printf 'factory-concurrency: 10\n' > CLAUDE.md
  issues "[$(ready_issue_json 1),$(ready_issue_json 2),$(ready_issue_json 3),$(ready_issue_json 7),$(ready_issue_json 8)]"
  for n in 1 2 3 7 8; do readied "$n"; done
  runs "[$(run_json run_1 1),$(run_json run_2 2),$(run_json run_3 3)]"
  for r in run_1 run_2 run_3; do tasks "$r" '[{"id":"t1","status":"dispatched","title":"build"}]'; done
  assert_eq '[{"action":"start","issue":7}]' "$(state)" "actions with 3 of 4 slots used"
}

test_open_dependency_holds_instead_of_starting() {
  world
  issues "[$(ready_issue_json 7 'Goal\n\n## Depends on\n#3, acme/other#5\n\nParent: #11'),{\"number\":3,\"labels\":[],\"body\":\"\"},{\"number\":11,\"labels\":[],\"body\":\"\"}]"
  readied 7
  assert_eq '[{"action":"hold","issue":7,"reason":"depends on open #3"}]' "$(state)" "actions"
}

test_inline_depends_on_with_closed_issue_starts() {
  world
  issues "[$(ready_issue_json 7 'Depends on #3 and #4')]"
  readied 7
  assert_eq '[{"action":"start","issue":7}]' "$(state)" "actions"
}

# A `Depends on` an open `live-check` issue whose PR merged is met (#221): the owner's live check is a step
# on the finished feature, and building the next issue needs the code, not the sign-off.
# merged_prs <json>: the merged PRs sf-state reads when an open issue carries live-check.
merged_prs() { printf '%s\n' "$1" | fixture gh pr list -R "$REPO" --state merged --limit 300 --json number,headRefName,isCrossRepository; }
live_issue() { printf '{"number":%s,"labels":[{"name":"%s"}],"body":""}' "$1" "${2:-live-check}"; }

test_a_dependent_of_a_live_check_issue_whose_pr_merged_starts() {
  world
  issues "[$(live_issue 3),$(ready_issue_json 7 'Depends on #3')]"
  readied 7
  merged_prs '[{"number":40,"headRefName":"app-3-login","isCrossRepository":false}]'
  assert_eq '[{"action":"start","issue":7}]' "$(state)" "actions"
}

test_a_dependent_of_a_live_check_issue_with_no_merged_pr_stays_held() {
  world
  issues "[$(live_issue 3),$(ready_issue_json 7 'Depends on #3')]"
  readied 7
  merged_prs '[{"number":41,"headRefName":"app-4","isCrossRepository":false}]'
  assert_eq '[{"action":"hold","issue":7,"reason":"depends on open #3"}]' "$(state)" "actions"
}

test_a_merged_pr_that_only_looks_like_the_issues_does_not_count() {
  world
  issues "[$(live_issue 3),$(ready_issue_json 7 'Depends on #3')]"
  readied 7
  # app-30 is issue 30's branch; a fork's app-3 is never the factory's.
  merged_prs '[{"number":42,"headRefName":"app-30","isCrossRepository":false},{"number":43,"headRefName":"app-3","isCrossRepository":true}]'
  assert_eq '[{"action":"hold","issue":7,"reason":"depends on open #3"}]' "$(state)" "actions"
}

test_needs_shin_and_hands_on_still_block_after_their_pr_merged() {
  for l in needs-shin hands-on; do
    world
    issues "[$(live_issue 3 "$l"),$(live_issue 4),$(ready_issue_json 7 'Depends on #3')]"
    readied 7
    merged_prs '[{"number":40,"headRefName":"app-3","isCrossRepository":false}]'
    assert_eq '[{"action":"hold","issue":7,"reason":"depends on open #3"}]' "$(state)" "actions with $l"
  done
}

test_an_issue_with_two_dependencies_waits_for_the_one_that_is_not_met() {
  world
  issues "[$(live_issue 3),$(live_issue 4),$(ready_issue_json 7 'Depends on #3, #4')]"
  readied 7
  merged_prs '[{"number":40,"headRefName":"app-3","isCrossRepository":false}]'
  assert_eq '[{"action":"hold","issue":7,"reason":"depends on open #4"}]' "$(state)" "actions"
}

test_the_idle_line_names_a_live_check_blocker_whose_pr_has_not_merged() {
  world
  issues "[$(live_issue 3),$(ready_issue_json 7 'Depends on #3'),$(ready_issue_json 8 'Depends on #3')]"
  readied 7
  readied 8
  merged_prs '[]'
  assert_eq "idle 2 of 2 slots: 2 ready issues held. #3 holds 2 and waits on a human (live-check)." "$(idle_of)" "idle line"
}

test_merged_prs_are_not_listed_when_no_open_issue_is_live_check() {
  world
  issues "[$(ready_issue_json 7 'Depends on #3'),{\"number\":3,\"labels\":[],\"body\":\"\"}]"
  readied 7
  state > /dev/null || fail "sf-state failed"
  assert_eq 0 "$(count_calls 'gh pr list -R acme/app --state merged')" "merged PR reads"
}

test_never_calls_the_search_api() {
  world
  issues "[$(ready_issue_json 7),$(ready_issue_json 8)]"
  readied 7
  readied 8
  runs "[$(run_json run_a 8)]"
  tasks run_a '[{"id":"t9","status":"ready","title":"ship"}]'
  prs '[{"number":41,"headRefName":"x/app-8-y"}]'
  state > /dev/null
  assert_called "gh issue list -R $REPO --state open --limit 1000 --json number,labels,body,updatedAt"
  if grep -Eq -- '--label|--search|search/' "$FAKE_LOG"; then
    fail "search API reached: $(cat "$FAKE_LOG")"
  fi
}

test_gh_failure_prints_no_actions_and_exits_non_zero() {
  world
  fixture_fail gh issue list -R "$REPO" --state open --limit 1000 --json number,labels,body,updatedAt
  status=0
  out=$(sf_state "$REPO" 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq '' "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "sf-state: open issues not listed" "stderr"
}

test_orchestrator_failure_prints_no_actions_and_exits_non_zero() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  fixture_fail orch run-list
  status=0
  out=$(sf_state "$REPO" 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq '' "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "sf-state: Runs not listed" "stderr"
}

test_bad_concurrency_value_is_an_error() {
  world
  printf 'factory-concurrency: two\n' > CLAUDE.md
  status=0
  sf_state "$REPO" > /dev/null 2> "$TEST_TMP/err" || status=$?
  assert_eq 1 "$status" "exit status"
  assert_contains "$(cat "$TEST_TMP/err")" "factory-concurrency in CLAUDE.md is not a whole number" "stderr"
}

# Review findings on PR #16.

test_live_run_from_before_a_re_ready_is_still_the_current_run() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-06T00:00:00Z"}]'
  runs "[$(run_json run_a 7 2026-11-02T00:00:00Z)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"build"}]'
  assert_eq '[]' "$(state)" "actions"
}

test_restart_takes_a_concurrency_slot() {
  world
  issues "[$(ready_issue_json 5),$(ready_issue_json 6),$(ready_issue_json 7)]"
  readied 5
  timeline 6 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$(comment '<!-- factory:{\"kind\":\"hold\",\"provider\":\"claude\",\"reset\":\"2001-01-01T00:00:00Z\"} -->' 2026-11-01T01:00:00Z)]"
  readied 7
  runs "[$(run_json run_a 5),$(run_json run_b 6)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"build"}]'
  tasks run_b '[{"id":"t2","status":"failed","title":"build"}]'
  assert_eq '[{"action":"restart","issue":6,"run":"run_b","task":"t2"}]' "$(state)" "actions"
}

test_timeline_that_is_not_a_json_array_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  printf '' | fixture gh api "repos/$REPO/issues/7/timeline" --paginate
  status=0
  out=$(sf_state "$REPO" 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq '' "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "sf-state: timeline of #7 not read" "stderr"
}

test_markers_from_non_collaborators_are_ignored() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},{\"event\":\"commented\",\"author_association\":\"NONE\",\"body\":\"<!-- factory:{\\\"kind\\\":\\\"hold\\\",\\\"reset\\\":\\\"2099-01-01T00:00:00Z\\\"} -->\",\"created_at\":\"2026-11-02T00:00:00Z\"}]"
  assert_eq '[{"action":"start","issue":7}]' "$(state)" "actions"
}

test_hold_without_a_valid_utc_reset_is_ignored() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$(comment '<!-- factory:{\"kind\":\"hold\"} -->' 2026-11-02T00:00:00Z),$(comment '<!-- factory:{\"kind\":\"hold\",\"reset\":\"soon\"} -->' 2026-11-02T00:01:00Z)]"
  assert_eq '[{"action":"start","issue":7}]' "$(state)" "actions"
}

test_dependency_list_forms_hold() {
  world
  issues "[$(ready_issue_json 1 'Depends on:\n- #3'),$(ready_issue_json 2 '## Depends on #3'),$(ready_issue_json 4 '## Depends on\n1. #3'),$(ready_issue_json 5 '## Depends on\n- [ ] #3'),$(ready_issue_json 6 '**Depends on** #3'),{\"number\":3,\"labels\":[],\"body\":\"\"}]"
  for n in 1 2 4 5 6; do readied "$n"; done
  assert_eq '[{"action":"hold","issue":1,"reason":"depends on open #3"},{"action":"hold","issue":2,"reason":"depends on open #3"},{"action":"hold","issue":4,"reason":"depends on open #3"},{"action":"hold","issue":5,"reason":"depends on open #3"},{"action":"hold","issue":6,"reason":"depends on open #3"}]' "$(state)" "actions"
}

test_new_run_with_no_tasks_yet_is_live() {
  world
  printf 'factory-concurrency: 1\n' > CLAUDE.md
  issues "[$(ready_issue_json 7),$(ready_issue_json 8)]"
  readied 7
  readied 8
  runs "[$(run_json run_a 7 2099-01-01T00:00:00Z)]"
  tasks run_a '[]'
  assert_eq '[]' "$(state)" "actions"
}

test_starts_the_issue_readied_first() {
  world
  printf 'factory-concurrency: 1\n' > CLAUDE.md
  issues "[$(ready_issue_json 4),$(ready_issue_json 9)]"
  timeline 4 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-05T00:00:00Z"}]'
  timeline 9 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"}]'
  assert_eq '[{"action":"start","issue":9}]' "$(state)" "actions"
}

# Codex review findings, issue #18.

# 1: an older live Run is still the current Run when a newer one is done.
test_older_live_run_wins_over_a_newer_done_run() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-06T00:00:00Z"}]'
  runs "[$(run_json run_live 7 2026-11-02T00:00:00Z),$(run_json run_done 7 2026-11-03T00:00:00Z)]"
  tasks run_live '[{"id":"t1","status":"completed","title":"build"},{"id":"t2","status":"ready","title":"review"}]'
  tasks run_done '[{"id":"t1","status":"completed","title":"build"}]'
  assert_eq '[{"action":"advance","issue":7,"run":"run_live","task":"t2"}]' "$(state)" "actions"
}

# 2: fractional seconds in created_at parse; a created_at that does not parse is an error.
test_run_created_at_with_fractional_seconds_parses() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7 2099-01-01T00:00:00.123Z)]"
  tasks run_a '[]'
  assert_eq '[]' "$(state)" "actions"
}

test_run_created_at_that_does_not_parse_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7 yesterday)]"
  tasks run_a '[]'
  status=0
  out=$(sf_state "$REPO" 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq '' "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "Run run_a created_at [yesterday] is not a UTC ISO-8601 time" "stderr"
}

# 3: a dead Run on an open issue that is no longer ready still owes its stop, once.
test_dead_run_on_unreadied_issue_owes_a_stop() {
  world
  issues '[{"number":7,"labels":[],"body":""}]'
  timeline 7 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"},{"event":"unlabeled","label":{"name":"ready"},"created_at":"2026-11-03T00:00:00Z"}]'
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"failed","title":"build"}]'
  assert_eq '[{"action":"stop","issue":7,"reason":"run run_a task build failed","run":"run_a","task":"t1"}]' "$(state)" "actions"
}

# A failed ship task on a still-ready issue (sf-ship's own stop never landed): sf-state owes the stop.
test_failed_ship_task_on_a_ready_issue_owes_a_stop() {
  world
  issues '[{"number":7,"labels":[{"name":"ready"}],"body":""}]'
  timeline 7 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"}]'
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"completed","title":"verify"},{"id":"t2","status":"failed","title":"ship"}]'
  assert_eq '[{"action":"stop","issue":7,"reason":"run run_a task ship failed","run":"run_a","task":"t2"}]' "$(state)" "actions"
}

test_dead_run_already_stopped_owes_nothing_after_needs_shin_is_removed() {
  world
  issues '[{"number":7,"labels":[],"body":""}]'
  timeline 7 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"},{"event":"unlabeled","label":{"name":"ready"},"created_at":"2026-11-03T00:00:00Z"},{"event":"labeled","label":{"name":"needs-shin"},"created_at":"2026-11-03T00:00:00Z"},{"event":"unlabeled","label":{"name":"needs-shin"},"created_at":"2026-11-04T00:00:00Z"}]'
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"failed","title":"build"}]'
  assert_eq '[]' "$(state)" "actions"
}

test_dead_run_on_needs_shin_or_icebox_issue_owes_nothing() {
  world
  issues '[{"number":7,"labels":[{"name":"needs-shin"}],"body":""},{"number":8,"labels":[{"name":"icebox"}],"body":""}]'
  runs "[$(run_json run_a 7),$(run_json run_b 8)]"
  tasks run_a '[{"id":"t1","status":"failed","title":"build"}]'
  tasks run_b '[{"id":"t1","status":"failed","title":"build"}]'
  assert_eq '[]' "$(state)" "actions"
}

# 4: a ready issue whose timeline has no ready label event has no attempt boundary.
test_timeline_without_a_ready_label_event_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 '[]'
  status=0
  out=$(sf_state "$REPO" 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq '' "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "sf-state: timeline of #7 has no ready label event" "stderr"
}

# 5: malformed orchestrator JSON fails closed instead of looking like no Runs.
test_run_list_with_null_runs_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  printf '{"ok":true,"result":{"runs":null}}\n' | fixture orch run-list
  status=0
  out=$(sf_state "$REPO" 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq '' "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "sf-state: Runs not listed" "stderr"
}

test_task_list_with_null_tasks_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  printf '{"ok":true,"result":{"tasks":null}}\n' | fixture orch task-list run_a
  status=0
  out=$(sf_state "$REPO" 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq '' "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "sf-state: tasks of Run run_a not listed" "stderr"
}

# Interrogate findings on the #18 fix: created_at is checked on every Run, not only empty ones.
bad_created_at_fails() {
  status=0
  out=$(sf_state "$REPO" 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq '' "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "sf-state: actions not computed: Run run_a created_at [$1] is not a UTC ISO-8601 time" "stderr"
}

test_run_with_tasks_and_no_created_at_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs '[{"id":"run_a","objective":"factory acme/app#7"}]'
  tasks run_a '[{"id":"t1","status":"failed","title":"build"}]'
  bad_created_at_fails ''
}

test_run_with_tasks_and_unparseable_created_at_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7 yesterday)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"build"}]'
  bad_created_at_fails yesterday
}

test_run_created_at_with_an_offset_is_an_error() {
  world
  issues '[{"number":7,"labels":[],"body":""}]'
  timeline 7 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"},{"event":"labeled","label":{"name":"needs-shin"},"created_at":"2026-11-03T05:00:00Z"},{"event":"unlabeled","label":{"name":"needs-shin"},"created_at":"2026-11-04T00:00:00Z"}]'
  runs "[$(run_json run_a 7 2026-11-03T08:00:00+08:00)]"
  tasks run_a '[{"id":"t1","status":"failed","title":"build"}]'
  bad_created_at_fails 2026-11-03T08:00:00+08:00
}

# A non-ready issue has no history cut-off: its newest Run is current until needs-shin follows it.
test_unreadied_issue_dead_run_from_before_a_re_ready_owes_a_stop() {
  world
  issues '[{"number":7,"labels":[],"body":""}]'
  timeline 7 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"},{"event":"unlabeled","label":{"name":"ready"},"created_at":"2026-11-03T00:00:00Z"},{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-04T00:00:00Z"},{"event":"unlabeled","label":{"name":"ready"},"created_at":"2026-11-05T00:00:00Z"}]'
  runs "[$(run_json run_a 7 2026-11-02T00:00:00Z)]"
  tasks run_a '[{"id":"t1","status":"failed","title":"build"}]'
  assert_eq '[{"action":"stop","issue":7,"reason":"run run_a task build failed","run":"run_a","task":"t1"}]' "$(state)" "actions"
}

# fails_with <stderr text>: sf-state exits 1, prints nothing on stdout, and says why.
fails_with() {
  status=0
  out=$(sf_state "$REPO" 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq '' "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "$1" "stderr"
}

test_task_without_an_id_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"status":"ready","title":"review"},null]'
  fails_with "sf-state: tasks of Run run_a not listed"
}

test_pr_without_a_number_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t9","status":"ready","title":"ship"}]'
  prs '[{"headRefName":"someone/app-7-x"}]'
  fails_with "sf-state: open PRs not listed"
}

test_pr_without_a_cross_repository_flag_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t9","status":"ready","title":"ship"}]'
  echo '[{"number":41,"headRefName":"someone/app-7-x"}]' | prs_raw
  fails_with "sf-state: open PRs not listed"
}

test_ready_label_event_without_a_time_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"}},$(comment "$attempt" 2026-10-01T00:00:00Z)]"
  fails_with "sf-state: timeline of #7 has a label event with no UTC time"
}

# 31: each read is checked whole. A wrong-shaped document before a valid one fails closed,
# instead of the shape check seeing only the last document.
test_issue_list_with_a_bad_document_before_a_good_one_is_an_error() {
  world
  printf '{"message":"Bad credentials"}\n[%s]\n' "$(ready_issue_json 7)" | fixture gh issue list -R "$REPO" --state open --limit 1000 --json number,labels,body,updatedAt
  readied 7
  fails_with "sf-state: open issues not listed: gh issue list printed"
}

test_pr_list_with_a_bad_document_before_a_good_one_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  printf '{"message":"Bad credentials"}\n[]\n' | prs_raw
  fails_with "sf-state: open PRs not listed: gh pr list printed"
}

test_run_list_with_a_bad_document_before_a_good_one_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  printf '{"ok":false,"result":{"runs":[]}}\n{"ok":true,"result":{"runs":[]}}\n' | fixture orch run-list
  fails_with "sf-state: Runs not listed"
}

test_task_list_with_a_bad_document_before_a_good_one_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  printf '{"ok":false,"result":{"tasks":[]}}\n{"ok":true,"result":{"tasks":[{"id":"t1","status":"dispatched","title":"build"}]}}\n' | fixture orch task-list run_a
  fails_with "sf-state: tasks of Run run_a not listed"
}

# 39: field-level shape of each valid document.
issue_numbers_fail() {
  world
  printf '%s\n' "$1" | fixture gh issue list -R "$REPO" --state open --limit 1000 --json number,labels,body,updatedAt
  fails_with "sf-state: open issues not listed: an issue number is not a whole number"
}

test_issue_without_a_number_is_an_error() {
  issue_numbers_fail '[{"labels":[{"name":"ready"}],"body":""}]'
}

test_issue_with_a_string_number_is_an_error() {
  issue_numbers_fail '[{"number":"7","labels":[{"name":"ready"}],"body":""}]'
}

test_issue_with_a_fractional_number_is_an_error() {
  issue_numbers_fail '[{"number":7.5,"labels":[{"name":"ready"}],"body":""}]'
}

test_issue_with_a_nan_number_is_an_error() {
  issue_numbers_fail '[{"number":NaN,"labels":[{"name":"ready"}],"body":""}]'
}

test_duplicate_issue_is_an_error() {
  world
  issues "[$(ready_issue_json 7),$(ready_issue_json 7)]"
  readied 7
  fails_with "sf-state: open issues not listed: issue #7 is listed twice"
}

test_pr_with_a_nan_number_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  echo '[{"number":NaN,"headRefName":"app-7","isCrossRepository":false}]' | prs_raw
  fails_with "sf-state: open PRs not listed"
}

test_pr_with_a_huge_number_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  echo '[{"number":1e1000,"headRefName":"app-7","isCrossRepository":false}]' | prs_raw
  fails_with "sf-state: open PRs not listed"
}

test_run_list_with_a_duplicate_run_id_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7),$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"build"}]'
  fails_with "sf-state: Runs not listed: Run id run_a is listed twice"
}

test_timeline_with_a_null_event_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"},null]'
  fails_with "sf-state: timeline of #7 has an event that is not an object"
}

test_comment_without_a_utc_time_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$(comment "$attempt" 7),$(comment "$attempt" 7),$(comment "$attempt" 7)]"
  fails_with "sf-state: timeline of #7 has a comment with no UTC time"
}

nudge_marker() { comment "<!-- factory:{\\\"kind\\\":\\\"nudge\\\",\\\"dispatch\\\":\\\"$1\\\"} -->" "$2"; }

test_worker_stopped_without_reporting_is_nudged_once() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"verify"}]'
  inbox_of run_a "[$(escalation t1 ctx_1 2026-11-02T01:00:00Z),$(escalation t9 ctx_9 2026-11-02T01:00:00Z)]"
  assert_eq '[{"action":"nudge","issue":7,"run":"run_a","task":"t1","dispatch":"ctx_1"}]' "$(state)" "actions"
}

test_nudged_worker_that_has_not_stopped_again_needs_nothing() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$(nudge_marker ctx_1 2026-11-02T01:05:00Z)]"
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"verify"}]'
  inbox_of run_a "[$(escalation t1 ctx_1 2026-11-02T01:00:00Z)]"
  assert_eq '[]' "$(state)" "actions"
}

test_worker_stopped_again_after_a_nudge_owes_a_stop() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$(nudge_marker ctx_1 2026-11-02T01:05:00Z)]"
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"verify"}]'
  inbox_of run_a "[$(escalation t1 ctx_1 2026-11-02T01:00:00Z),$(escalation t1 ctx_1 2026-11-02T01:10:00Z)]"
  assert_eq '[{"action":"stop","issue":7,"run":"run_a","task":"t1","dispatch":"ctx_1","reason":"verify worker stopped without reporting, again after a nudge"}]' "$(state)" "actions"
}

test_a_new_dispatch_of_the_task_gets_its_own_nudge() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$(nudge_marker ctx_1 2026-11-02T01:05:00Z)]"
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"verify"}]'
  inbox_of run_a "[$(escalation t1 ctx_1 2026-11-02T01:00:00Z),$(escalation t1 ctx_2 2026-11-02T02:00:00Z)]"
  assert_eq '[{"action":"nudge","issue":7,"run":"run_a","task":"t1","dispatch":"ctx_2"}]' "$(state)" "actions"
}

test_failed_inbox_read_is_an_error() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"verify"}]'
  fixture orch inbox run_a < /dev/null
  fixture_exit 1 "boom"
  status=0
  out=$(state 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq "" "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "inbox of Run run_a not read" "stderr"
}

# A closed issue's Run advances only debrief and lessons after the merge; before ship, abandon.
test_closed_issue_live_run_advances_only_debrief_and_lessons() {
  world
  issues '[]'
  runs "[$(run_json run_a 7),$(run_json run_b 8)]"
  tasks run_a '[{"id":"t1","status":"completed","title":"ship"},{"id":"t2","status":"ready","title":"debrief"}]'
  tasks run_b '[{"id":"t1","status":"ready","title":"review"}]'
  assert_eq '[{"action":"advance","issue":7,"run":"run_a","task":"t2"},{"action":"abandon","issue":8,"run":"run_b","reason":"issue #8 closed before merge"}]' "$(state)" "actions"
}

test_closed_issue_live_run_finishes_a_ready_ship() {
  world
  issues '[]'
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"completed","title":"verify"},{"id":"t2","status":"ready","title":"ship"}]'
  assert_eq '[{"action":"advance","issue":7,"run":"run_a","task":"t2"}]' "$(state)" "actions"
}

test_closed_issue_live_run_before_ship_is_abandoned() {
  world
  issues '[]'
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"completed","title":"build"},{"id":"t2","status":"ready","title":"gate"}]'
  assert_eq '[{"action":"abandon","issue":7,"run":"run_a","reason":"issue #7 closed before merge"}]' "$(state)" "actions"
}

test_closed_issue_live_run_after_ship_waits_for_its_debrief() {
  world
  issues '[]'
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"completed","title":"ship"},{"id":"t2","status":"dispatched","title":"debrief"},{"id":"t3","status":"pending","title":"lessons"}]'
  assert_eq '[]' "$(state)" "actions"
}

# sf-ship rebased: the first ship completed and a new review, verify and ship were queued. Closed
# then, the Run hasn't merged: abandon.
test_closed_issue_live_run_in_a_rebase_round_is_abandoned() {
  world
  issues '[]'
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"completed","title":"ship"},{"id":"t2","status":"ready","title":"verify"},{"id":"t3","status":"pending","title":"ship"}]'
  assert_eq '[{"action":"abandon","issue":7,"run":"run_a","reason":"issue #7 closed before merge"}]' "$(state)" "actions"
}

retry_marker() { comment "<!-- factory:{\\\"kind\\\":\\\"retry\\\",\\\"task\\\":\\\"$1\\\"} -->" "$2"; }
# failed_agent_wt <branch>: the issue-7 worktree of that branch, whose only agent ended with outcome=failure.
failed_agent_wt() { wt "/w/$1" "$1" 7 '[{"mainAgent":{"state":"done","outcome":"failure"}}]'; }

test_station_agent_that_ended_with_failure_and_no_report_is_retried_once() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"review"}]'
  worktrees "[$(failed_agent_wt app-7)]"
  assert_eq '[{"action":"retry","issue":7,"run":"run_a","task":"t1"}]' "$(state)" "actions"
}

test_agent_failure_in_the_debrief_worktree_retries_only_the_debrief_task() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"debrief"}]'
  worktrees "[$(failed_agent_wt app-7)]"
  assert_eq '[]' "$(state)" "build worktree failed, debrief dispatched"
  worktrees "[$(failed_agent_wt debrief-app-7)]"
  assert_eq '[{"action":"retry","issue":7,"run":"run_a","task":"t1"}]' "$(state)" "debrief worktree failed"
}

test_agent_that_failed_again_after_the_retry_owes_a_stop_with_the_agent_flag() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$(retry_marker t1 2026-11-02T01:05:00Z)]"
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"review"}]'
  worktrees "[$(failed_agent_wt app-7)]"
  assert_eq '[{"action":"stop","issue":7,"run":"run_a","task":"t1","agent_failed":true,"reason":"review agent ended with outcome=failure and no report, again after a retry"}]' "$(state)" "actions"
}

test_a_retry_started_moments_ago_gets_time_to_show_its_new_agent() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$(retry_marker t1 "$(date -u +%Y-%m-%dT%H:%M:%SZ)")]"
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"review"}]'
  worktrees "[$(failed_agent_wt app-7)]"
  assert_eq '[]' "$(state)" "actions"
}

test_agent_failure_needs_every_agent_of_the_worktree_done() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"review"}]'
  worktrees "[$(wt /w/app-7 app-7 7 '[{"mainAgent":{"state":"done","outcome":"failure"}},{"mainAgent":{"state":"working"}}]')]"
  assert_eq '[]' "$(state)" "another agent still working"
  worktrees "[$(wt /w/app-7 app-7 7 '[{"mainAgent":{"state":"done","outcome":"success"}}]')]"
  assert_eq '[]' "$(state)" "agent succeeded"
  worktrees "[$(wt /w/app-7 app-7 7)]"
  assert_eq '[]' "$(state)" "no agent"
}

# ---- cleanup ---------------------------------------------------------------------------------

test_cleanup_of_a_closed_issues_idle_factory_worktree() {
  world
  worktrees "[$(wt /w/app-7 app-7 7), $(wt /w/debrief-app-7 debrief-app-7 7)]"
  assert_eq '[{"action":"cleanup","issue":7,"worktree":"/w/app-7"},{"action":"cleanup","issue":7,"worktree":"/w/debrief-app-7"}]' "$(state)" "actions"
}

test_cleanup_waits_for_an_open_issue_an_agent_or_a_live_run() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  worktrees "[$(wt /w/app-7 app-7 7)]"
  assert_eq '[{"action":"start","issue":7}]' "$(state)" "open issue"
  issues '[]'
  worktrees "[$(wt /w/app-7 app-7 7 '[{"state":"working"}]')]"
  assert_eq '[]' "$(state)" "live agent"
  worktrees "[$(wt /w/app-7 app-7 7)]"
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"build"}]'
  assert_eq '[{"action":"abandon","issue":7,"run":"run_a","reason":"issue #7 closed before merge"}]' "$(state)" "live run"
}

test_cleanup_waits_for_an_agent_in_either_worktree() {
  world
  worktrees "[$(wt /w/app-7 app-7 7 '[{"state":"working"}]'), $(wt /w/debrief-app-7 debrief-app-7 7)]"
  assert_eq '[{"action":"cleanup","issue":7,"worktree":"/w/debrief-app-7"}]' "$(state)" "one agent"
}

test_cleanup_keeps_a_worktree_whose_branch_has_an_open_pr() {
  world
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"completed","title":"lessons"}]'
  worktrees "[$(wt /w/app-7 app-7 7), $(wt /w/debrief-app-7 debrief-app-7 7)]"
  prs '[{"number":70,"headRefName":"debrief-app-7"}]'
  assert_eq '[{"action":"cleanup","issue":7,"worktree":"/w/app-7"}]' "$(state)" "docs PR open"
  prs '[]'
  assert_eq '[{"action":"cleanup","issue":7,"worktree":"/w/app-7"},{"action":"cleanup","issue":7,"worktree":"/w/debrief-app-7"}]' "$(state)" "docs PR merged"
}

test_cleanup_follows_a_finished_run_of_a_closed_issue() {
  world
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"completed","title":"lessons"}]'
  worktrees "[$(wt /w/app-7 app-7 7)]"
  assert_eq '[{"action":"cleanup","issue":7,"worktree":"/w/app-7"}]' "$(state)" "actions"
}

test_cleanup_never_touches_a_worktree_the_factory_did_not_make() {
  world
  worktrees "[
    {\"repo\":\"app\",\"path\":\"/main\",\"branch\":\"refs/heads/app-7\",\"isMainWorktree\":true,\"linkedIssue\":7,\"agents\":[]},
    $(wt /w/mine feature-x 7),
    $(wt /w/app-8 app-8 7),
    $(wt /w/nolink app-7 null),
    $(wt /w/app-9 app-9 9 | jq -c '.repo = "other"'),
    $(wt /w/xapp-7 xapp-7 7),
    {\"path\":\"/w/folder\",\"workspaceKind\":\"folder\"},
    {\"path\":null,\"branch\":\"refs/heads/app-7\",\"repo\":\"app\",\"linkedIssue\":7,\"agents\":[]}]"
  assert_eq '[]' "$(state)" "actions"
}

test_a_worktree_list_with_a_non_object_entry_prints_nothing() {
  world
  printf '{"ok":true,"result":{"worktrees":[1]}}\n' | fixture orch worktree-ps
  status=0
  out=$(state 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq '' "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "worktrees not listed"
}

test_an_issue_without_labels_is_named_as_the_issue_list_not_the_worktrees() {
  world
  issues '[{"number":7,"body":""}]'
  status=0
  out=$(state 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq '' "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "open issues not read: the issue list has an unexpected shape"
}

test_bad_worktrees_are_named_before_a_bad_issue() {
  world
  issues '[{"number":7,"body":""}]'
  printf '{"ok":true,"result":{"worktrees":[1]}}\n' | fixture orch worktree-ps
  status=0
  out=$(state 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq '' "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "worktrees not listed"
}

test_a_worktree_read_that_fails_prints_nothing() {
  world
  fixture_fail orch worktree-ps
  status=0
  out=$(state 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq '' "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "worktrees not listed"
  printf '{"ok":true,"result":{"worktrees":"x"}}\n' | fixture orch worktree-ps
  status=0
  out=$(state 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status on a bad list"
  assert_eq '' "$out" "stdout on a bad list"
}

test_release_path_starts_only_listed_unblocked_issues_in_list_order() {
  world
  printf 'factory-concurrency: 5\nfactory-release-path: #90\n' > CLAUDE.md
  # #90 is the path: 12, 5, 8 (needs open #20, off-list), 9 (listed twice later), in that order.
  issues "[$(ready_issue_json 5), $(ready_issue_json 8 'Depends on #20'), $(ready_issue_json 12), $(ready_issue_json 30), $(ready_issue_json 31),
    {\"number\":20,\"labels\":[],\"body\":\"\"}, {\"number\":90,\"labels\":[],\"body\":\"Path:\\n1. #12\\n2. #5\\n3. #8\\n4. #12\"}]"
  for n in 5 8 12 30 31; do readied $n; done
  assert_eq '[{"action":"start","issue":5},{"action":"hold","issue":8,"reason":"depends on open #20"},{"action":"start","issue":12}]' \
    "$(state)" "actions"
  # List order, not issue number: with capacity 1 the first listed issue (12) starts, not 5.
  printf 'factory-concurrency: 1\nfactory-release-path: #90\n' > CLAUDE.md
  assert_eq '[{"action":"hold","issue":8,"reason":"depends on open #20"},{"action":"start","issue":12}]' "$(state)" "actions at capacity 1"
}

test_release_path_issue_closed_changes_nothing() {
  world
  printf 'factory-concurrency: 5\nfactory-release-path: #90\n' > CLAUDE.md
  issues "[$(ready_issue_json 5), $(ready_issue_json 30)]"
  readied 5
  readied 30
  printf 'CLOSED\n' | fixture gh issue view 90 -R "$REPO" --json state --jq .state
  assert_eq '[{"action":"start","issue":5},{"action":"start","issue":30}]' "$(state)" "actions"
}

# fails_closed <message part>: sf-state exits 1, prints nothing, and names the failure.
fails_closed() {
  status=0
  out=$(state 2> "$TEST_TMP/err") || status=$?
  assert_eq 1 "$status" "exit status"
  assert_eq '' "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "$1"
}

test_release_path_issue_missing_starts_nothing() {
  world
  printf 'factory-release-path: #9999\n' > CLAUDE.md
  issues "[$(ready_issue_json 5)]"
  readied 5
  fixture gh issue view 9999 -R "$REPO" --json state --jq .state < /dev/null
  fixture_exit 1 "GraphQL: Could not resolve to an issue or pull request with the number of 9999."
  fails_closed "factory-release-path #9999 not found"
}

test_release_path_issue_unread_for_an_unknown_cause_is_not_called_not_found() {
  world
  printf 'factory-release-path: #90\n' > CLAUDE.md
  issues "[$(ready_issue_json 5)]"
  readied 5
  fixture_fail gh issue view 90 -R "$REPO" --json state --jq .state
  fails_closed "factory-release-path #90 not read (gh issue view failed: HTTP 502: Bad Gateway)"
}

test_release_path_issue_open_but_unlisted_starts_nothing() {
  world
  printf 'factory-release-path: #90\n' > CLAUDE.md
  issues "[$(ready_issue_json 5)]"
  readied 5
  printf 'OPEN\n' | fixture gh issue view 90 -R "$REPO" --json state --jq .state
  fails_closed "#90 is [OPEN] but not in the open issue list"
}

test_release_path_key_that_is_not_one_issue_reference_starts_nothing() {
  world
  issues "[$(ready_issue_json 5)]"
  readied 5
  for key in '#0' '#007' 'abc' '' '#12 #13'; do
    printf 'factory-release-path: %s\n' "$key" > CLAUDE.md
    fails_closed "not exactly one issue reference"
  done
}

test_release_path_bad_key_line_before_a_valid_one_starts_nothing() {
  world
  printf 'factory-release-path: oops\nfactory-release-path: #90\n' > CLAUDE.md
  issues "[$(ready_issue_json 5), {\"number\":90,\"labels\":[],\"body\":\"- #5\"}]"
  readied 5
  fails_closed "found 2 key lines"
}

test_release_path_counts_only_list_lines_not_prose() {
  world
  printf 'factory-release-path: #90\n' > CLAUDE.md
  issues "[$(ready_issue_json 5), $(ready_issue_json 6), $(ready_issue_json 7), $(ready_issue_json 8),
    {\"number\":90,\"labels\":[],\"body\":\"# Release #8\\nSee #6 for background; not #7.\\n\\n- [ ] #5 first\\n* #8\"}]"
  for n in 5 6 7 8; do readied $n; done
  assert_eq '[{"action":"start","issue":5},{"action":"start","issue":8}]' "$(state)" "actions"
}

test_a_consult_marker_changes_no_action() {
  world
  issues "[$(ready_issue_json 7)]"
  timeline 7 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$(comment '<!-- factory:{\"kind\":\"consult\",\"id\":\"1\"} -->' 2026-11-01T00:01:00Z)]"
  readied 7
  runs "[]"
  assert_eq '[{"action":"start","issue":7}]' "$(state)" "actions"
}

# The summary sf-triage reads: free slots after this fire's starts, and how many it starts.
test_summary_reports_free_slots_and_starts() {
  world
  FACTORY_STATE_SUMMARY=$TEST_TMP/summary.json state > /dev/null || fail "sf-state failed"
  assert_eq '{"free":2,"starts":0,"live":0,"checks":0,"acts":0,"idle":""}' "$(tr -d '\r' < "$TEST_TMP/summary.json")" "empty queue"
  issues "[$(ready_issue_json 7)]"
  readied 7
  FACTORY_STATE_SUMMARY=$TEST_TMP/summary.json state > /dev/null || fail "sf-state failed"
  assert_eq '{"free":1,"starts":1,"live":0,"checks":0,"acts":1,"idle":""}' "$(tr -d '\r' < "$TEST_TMP/summary.json")" "one start"
}

# The idle line (#214): free slots, ready issues held, and who holds them, from the Depends on lines.
idle_of() { FACTORY_STATE_SUMMARY=$TEST_TMP/summary.json state > /dev/null || fail "sf-state failed"; jq -r '.idle' "$TEST_TMP/summary.json" | tr -d '\r'; }

test_idle_line_names_the_needs_shin_issue_every_ready_issue_waits_on() {
  world
  issues "[{\"number\":3,\"labels\":[{\"name\":\"needs-shin\"}],\"body\":\"\"},$(ready_issue_json 5 'Depends on #3'),$(ready_issue_json 6 'Depends on #3'),$(ready_issue_json 7 'Depends on #3')]"
  readied 5
  readied 6
  readied 7
  assert_eq "idle 2 of 2 slots: 3 ready issues held. #3 holds 3 and waits on a human (needs-shin)." "$(idle_of)" "idle line"
}

test_idle_line_names_the_station_a_blocker_is_in() {
  world
  issues "[$(ready_issue_json 3),$(ready_issue_json 5 'Depends on #3'),$(ready_issue_json 6 'Depends on #3')]"
  readied 3
  readied 5
  readied 6
  runs "[$(run_json run_a 3)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"plan"}]'
  assert_eq "idle 1 of 2 slots: 2 ready issues held. #3 holds 2 and is in plan." "$(idle_of)" "idle line"
}

# A chain counts at its root, the issue someone can act on, and the biggest holder comes first.
test_idle_line_follows_a_chain_to_its_root_and_lists_the_biggest_first() {
  world
  issues "[{\"number\":3,\"labels\":[{\"name\":\"hands-on\"}],\"body\":\"\"},{\"number\":4,\"labels\":[],\"body\":\"\"},$(ready_issue_json 5 'Depends on #6'),$(ready_issue_json 6 'Depends on #3'),$(ready_issue_json 8 'Depends on #4')]"
  readied 5
  readied 6
  readied 8
  assert_eq "idle 2 of 2 slots: 3 ready issues held. #3 holds 2 and waits on a human (hands-on). #4 holds 1 and is not ready." "$(idle_of)" "idle line"
}

test_idle_line_is_empty_when_nothing_is_held_or_a_slot_is_used() {
  world
  issues "[$(ready_issue_json 7)]"
  readied 7
  assert_eq "" "$(idle_of)" "a ready issue that starts"
  world
  assert_eq "" "$(idle_of)" "no issues"
}

# What sf-heartbeat reads (#161): live Runs, factory PRs with a check pending (a build branch or a
# debrief docs branch, never a fork or another branch), and actions that are not hold.
test_summary_reports_live_runs_pending_checks_and_actions_other_than_hold() {
  world
  issues "[$(ready_issue_json 7),$(ready_issue_json 9 'Depends on #7')]"
  readied 7
  readied 9
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"dispatched","title":"build"}]'
  prs '[{"number":41,"headRefName":"someone/app-7-login","statusCheckRollup":[{"__typename":"CheckRun","status":"IN_PROGRESS","conclusion":""}]},
    {"number":42,"headRefName":"debrief-app-5","statusCheckRollup":[{"__typename":"StatusContext","state":"PENDING"}]},
    {"number":43,"headRefName":"app-8","statusCheckRollup":[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"}]},
    {"number":44,"headRefName":"app-9","isCrossRepository":true,"statusCheckRollup":[{"__typename":"CheckRun","status":"QUEUED"}]},
    {"number":45,"headRefName":"feature-x","statusCheckRollup":[{"__typename":"StatusContext","state":"EXPECTED"}]},
    {"number":46,"headRefName":"app-10","statusCheckRollup":null}]'
  FACTORY_STATE_SUMMARY=$TEST_TMP/summary.json state > "$TEST_TMP/actions" || fail "sf-state failed"
  assert_eq '[{"action":"hold","issue":9,"reason":"depends on open #7"}]' "$(tr -d '\r' < "$TEST_TMP/actions")" "actions"
  assert_eq '1 2 0' "$(jq -r '"\(.live) \(.checks) \(.acts)"' "$TEST_TMP/summary.json" | tr -d '\r')" "live checks acts"
}

# A consult-shin hold waits on the owner: sf-act leaves the ship task ready until the label goes, so
# sf-state gives `ship` every fire. That Run and its ship are not in flight for the heartbeat; other
# work in the repo, and a consult-shin issue still building, are (#161).
test_summary_leaves_out_a_run_waiting_only_on_consult_shin() {
  world
  consult='{"name":"ready"},{"name":"consult-shin"}'
  issues "[{\"number\":7,\"labels\":[$consult],\"body\":\"\"}]"
  readied 7
  runs "[$(run_json run_a 7)]"
  tasks run_a '[{"id":"t1","status":"completed","title":"build"},{"id":"t2","status":"completed","title":"review"},{"id":"t9","status":"ready","title":"ship"}]'
  prs '[{"number":41,"headRefName":"app-7","statusCheckRollup":[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"}]}]'
  FACTORY_STATE_SUMMARY=$TEST_TMP/summary.json state > "$TEST_TMP/actions" || fail "sf-state failed"
  assert_eq '[{"action":"ship","issue":7,"run":"run_a","task":"t9","pr":41}]' "$(tr -d '\r' < "$TEST_TMP/actions")" "actions"
  assert_eq '0 0 0' "$(jq -r '"\(.live) \(.checks) \(.acts)"' "$TEST_TMP/summary.json" | tr -d '\r')" "only the owner's hold"

  # Another live Run in the repo, and a consult-shin issue whose build is still running, are in flight.
  issues "[{\"number\":7,\"labels\":[$consult],\"body\":\"\"},$(ready_issue_json 8),{\"number\":9,\"labels\":[$consult],\"body\":\"\"}]"
  readied 8
  readied 9
  runs "[$(run_json run_a 7),$(run_json run_b 8),$(run_json run_c 9)]"
  tasks run_b '[{"id":"b1","status":"dispatched","title":"build"}]'
  tasks run_c '[{"id":"c1","status":"dispatched","title":"build"},{"id":"c9","status":"pending","title":"ship","deps":"[\"c1\"]"}]'
  FACTORY_STATE_SUMMARY=$TEST_TMP/summary.json state > /dev/null || fail "sf-state failed"
  assert_eq '2 0 0' "$(jq -r '"\(.live) \(.checks) \(.acts)"' "$TEST_TMP/summary.json" | tr -d '\r')" "with other live work"
}

# ---- a stop with an environment or transient cause is resumed (#184) --------------------------
# sf-stop writes the cause into the stop marker. Only a marker from a trusted author that names
# `environment` or `transient` can resume; every other stop is a decision and waits for triage.

READY_AT='{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"}'
# shin_issue [updatedAt]: issue 7, stopped (needs-shin), as gh lists it; touched just now by default.
shin_issue() { printf '[{"number":7,"labels":[{"name":"needs-shin"}],"body":"","updatedAt":"%s"}]' "${1:-$(now_utc)}"; }
# stopped_timeline <comments...>: ready at 11-01, then the comments, then the stop's label swap.
stopped_timeline() {
  st_tl=$READY_AT
  for st_c in "$@"; do st_tl="$st_tl,$st_c"; done
  timeline 7 "[$st_tl,{\"event\":\"labeled\",\"label\":{\"name\":\"needs-shin\"},\"created_at\":\"2026-11-02T00:00:01Z\"}]"
}
# marker_at <json> <time> [author]: a comment ending in that marker.
marker_at() { printf '{"event":"commented","author_association":"%s","body":"factory: x\\n\\n<!-- factory:%s -->","created_at":"%s"}' "${3:-OWNER}" "$(printf '%s' "$1" | sed 's/"/\\"/g')" "$2"; }
now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

test_a_transient_stop_is_resumed_once_its_hold_has_passed() {
  world
  issues "$(shin_issue)"
  stopped_timeline "$(marker_at '{"kind":"stop","cause":"transient"}' 2026-11-02T00:00:00Z)"
  assert_eq '[{"action":"resume","issue":7,"attempt":1,"cause":"transient"}]' "$(state)" "actions"
}

test_an_environment_stop_is_resumed_too() {
  world
  issues "$(shin_issue)"
  stopped_timeline "$(marker_at '{"kind":"stop","cause":"environment"}' 2026-11-02T00:00:00Z)"
  assert_eq '[{"action":"resume","issue":7,"attempt":1,"cause":"environment"}]' "$(state)" "actions"
}

test_a_stop_still_in_its_hold_is_not_resumed() {
  world
  issues "$(shin_issue)"
  stopped_timeline "$(marker_at '{"kind":"stop","cause":"transient"}' "$(now_utc)")"
  assert_eq '[]' "$(state)" "actions"
}

# A review finding, a FAIL, a conflict or a gate refusal is a decision: its stop names no cause.
test_a_stop_without_a_cause_is_never_resumed() {
  world
  issues "$(shin_issue)"
  stopped_timeline "$(marker_at '{"kind":"stop"}' 2026-11-02T00:00:00Z)"
  assert_eq '[]' "$(state)" "actions"
}

test_a_stop_with_an_unknown_cause_is_never_resumed() {
  world
  issues "$(shin_issue)"
  stopped_timeline "$(marker_at '{"kind":"stop","cause":"decision"}' 2026-11-02T00:00:00Z)"
  assert_eq '[]' "$(state)" "actions"
}

# Anyone can comment: only a stop marker from OWNER, MEMBER or COLLABORATOR counts.
test_a_cause_from_an_untrusted_commenter_is_never_resumed() {
  world
  issues "$(shin_issue)"
  stopped_timeline "$(marker_at '{"kind":"stop","cause":"transient"}' 2026-11-02T00:00:00Z NONE)"
  assert_eq '[]' "$(state)" "actions"
}

test_an_icebox_issue_is_not_resumed() {
  world
  issues '[{"number":7,"labels":[{"name":"needs-shin"},{"name":"icebox"}],"body":""}]'
  assert_eq '[]' "$(state)" "actions"
}

# The ready label of a resume starts a new window, so the count rides in the resume marker.
test_the_attempt_counts_the_resumes_already_made() {
  world
  issues "$(shin_issue)"
  stopped_timeline "$(marker_at '{"kind":"resume","n":2}' 2026-11-01T01:00:00Z)" "$(marker_at '{"kind":"stop","cause":"transient"}' 2026-11-02T00:00:00Z)"
  assert_eq '[{"action":"resume","issue":7,"attempt":3,"cause":"transient"}]' "$(state)" "actions"
}

test_a_cause_that_keeps_coming_back_is_given_up_on_once() {
  world
  issues "$(shin_issue)"
  stopped_timeline "$(marker_at '{"kind":"resume","n":3}' 2026-11-01T01:00:00Z)" "$(marker_at '{"kind":"stop","cause":"environment"}' 2026-11-02T00:00:00Z)"
  assert_eq '[{"action":"exhausted","issue":7,"resumes":3,"cause":"environment"}]' "$(state)" "actions"
  stopped_timeline "$(marker_at '{"kind":"resume","n":3}' 2026-11-01T01:00:00Z)" "$(marker_at '{"kind":"stop","cause":"environment"}' 2026-11-02T00:00:00Z)" "$(marker_at '{"kind":"resume-exhausted"}' 2026-11-02T00:10:00Z)"
  assert_eq '[]' "$(state)" "actions after the one comment"
}

# act_resume labels ready and then posts its marker, so both can share one second: the marker still counts.
test_a_resume_marker_in_the_same_second_as_its_ready_label_counts() {
  world
  issues "$(shin_issue)"
  stopped_timeline "$(marker_at '{"kind":"resume","n":3}' 2026-11-01T00:00:00Z)" "$(marker_at '{"kind":"stop","cause":"transient"}' 2026-11-02T00:00:00Z)"
  assert_eq '[{"action":"exhausted","issue":7,"resumes":3,"cause":"transient"}]' "$(state)" "actions"
}

# A person's own ready relabel after the markers still starts the count over.
test_a_human_ready_relabel_after_the_markers_resets_the_count() {
  world
  issues "$(shin_issue)"
  stopped_timeline "$(marker_at '{"kind":"resume","n":3}' 2026-11-01T00:00:00Z)" '{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"}' "$(marker_at '{"kind":"stop","cause":"transient"}' 2026-11-02T00:00:00Z)"
  assert_eq '[{"action":"resume","issue":7,"attempt":1,"cause":"transient"}]' "$(state)" "actions"
}

# A stop that has sat for hours is left alone: its timeline is not even read.
test_a_stale_stop_is_not_read_or_resumed() {
  world
  issues "$(shin_issue 2026-11-02T00:00:00Z)"
  assert_eq '[]' "$(state)" "actions"
  assert_eq 0 "$(count_calls 'gh api')" "timeline reads"
}

test_a_recent_stop_is_read_by_its_issue_update_time() {
  world
  issues "$(shin_issue "$(now_utc)")"
  stopped_timeline "$(marker_at '{"kind":"stop","cause":"transient"}' 2026-11-02T00:00:00Z)"
  assert_eq '[{"action":"resume","issue":7,"attempt":1,"cause":"transient"}]' "$(state)" "actions"
}
