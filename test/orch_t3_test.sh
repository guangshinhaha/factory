# shellcheck shell=sh
# shellcheck disable=SC2016,SC2119 # jq programs in single quotes; orch_run_list takes an optional run id
# lib/orch-t3.sh: the T3 orchestrator, called directly (in-process, as sf-state and sf-act source it)
# and through sf-act fire after fire in the world of test/act_world.sh.

# shellcheck source=test/act_world.sh
. "$FACTORY_ROOT/test/act_world.sh"

# in_process: source the T3 functions here, as a script that set repo and tmp would.
in_process() {
  world
  repo=$REPO
  tmp=$TEST_TMP/proc
  mkdir -p "$tmp"
  # shellcheck source=lib/orch-t3.sh
  . "$FACTORY_ROOT/lib/orch-t3.sh"
}
# next_process: a new script run: no cached records.
next_process() {
  unset FACTORY_T3_CACHE
  rm -rf "$tmp" && mkdir -p "$tmp"
}
# run_with_intake: a Run for #7 with an intake task and a route task after it; sets $run $it $rt.
run_with_intake() {
  run=$(orch_run_create "factory $REPO#7" | jq -r '.result.runId')
  it=$(printf 'factory-role: intake\nsee --> here\n' | orch_task_create "$run" intake '[]' | jq -r '.result.taskId')
  rt=$(echo inline | orch_task_create "$run" route "[\"$it\"]" | jq -r '.result.taskId')
}
nl='
'
comments_count() { wc -l < "$GH_SIM/comments.jsonl" | tr -d ' '; }

test_runs_and_tasks_are_listed_from_marker_comments() {
  in_process
  run_with_intake
  assert_eq "$run.1" "$it" "intake id"
  assert_eq "$run.2" "$rt" "route id"
  case "$run" in t3.7.*) ;; *) fail "Run id [$run] does not name issue 7" ;; esac
  next_process
  assert_eq "[{\"id\":\"$run\",\"objective\":\"factory acme/app#7\"}]" "$(orch_run_list | jq -c '[.result.runs[] | {id, objective}]')" "runs"
  assert_eq "intake:ready route:pending" "$(orch_task_list "$run" | jq -r '[.result.tasks[] | "\(.title):\(.status)"] | join(" ")')" "concise tasks"
  full=$(orch_task_list_full "$run")
  assert_eq "[\"$it\"]" "$(printf '%s' "$full" | jq -r '.result.tasks[1].deps')" "route deps as text"
  assert_eq null "$(printf '%s' "$full" | jq -c '.result.tasks[0].result')" "no result yet"
  # The spec survives the comment: its --> is escaped in the marker, so the HTML comment never ends early.
  assert_eq "factory-role: intake${nl}see --> here" "$(t3_q '.tasks[$t].spec' --arg t "$it")" "spec"
  fake_stdin | grep -Fq 'see --\u003e here' || fail "the spec's --> went into the comment unescaped"
  # A marker in a comment by someone without write access is not read.
  comment_as NONE 7 '{"kind":"run","run":"t3.7.1","objective":"factory acme/app#7"}'
  next_process
  assert_eq 1 "$(orch_run_list | jq '.result.runs | length')" "runs after an untrusted marker"
  # Completing intake promotes route; the status marker is a comment too.
  orch_task_complete "$it" "lessons" > /dev/null
  next_process
  assert_eq "completed ready" "$(orch_task_list "$run" | jq -r '[.result.tasks[].status] | join(" ")')" "after complete"
}

test_a_dispatched_thread_that_stopped_without_a_result_is_escalated_until_the_result_comes() {
  in_process
  run_with_intake
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  assert_eq "$it.d1" "$d" "dispatch id"
  assert_eq "{\"dispatch\":{\"id\":\"$d\"}}" "$(orch_dispatch_show "$it" | jq -c .result)" "dispatch-show"
  # The thread is running: alive, no escalation.
  thread "$d" running
  next_process
  assert_eq alive "$(orch_worker_show "$d" | jq -r .result.liveness)" "running thread"
  assert_eq '[]' "$(orch_inbox "$run" | jq -c .result.messages)" "inbox while running"
  # Its turn ended and no result was posted: "stopped without reporting".
  thread "$d" completed 2026-11-03T00:00:00Z
  assert_eq exited "$(orch_worker_show "$d" | jq -r .result.liveness)" "completed thread"
  esc=$(orch_inbox "$run" | jq -c '.result.messages[0] | {type, subject, p: (.payload | fromjson), created_at}')
  assert_eq "{\"type\":\"escalation\",\"subject\":\"Worker stopped without reporting\",\"p\":{\"taskId\":\"$it\",\"dispatchId\":\"$d\"},\"created_at\":\"2026-11-03T00:00:00Z\"}" "$esc" "escalation"
  # A failed intake thread is escalated too (no worktree row witnesses intake).
  thread "$d" failed 2026-11-03T00:00:00Z
  assert_eq 1 "$(orch_inbox "$run" | jq '.result.messages | length')" "failed intake escalated"
  # The foreman posts the result: the task completes with the worker's report, the escalation ends.
  result_marker "$d" "$GO"
  next_process
  assert_eq '[]' "$(orch_inbox "$run" | jq -c .result.messages)" "inbox after the result"
  assert_eq "completed" "$(orch_task_list "$run" | jq -r '.result.tasks[0].status')" "intake"
  assert_eq "worker succeeded $GO" "$(orch_task_list_full "$run" | jq -r '.result.tasks[0].result | fromjson | "\(.provenance) \(.outcome) \(.body)"')" "result"
  assert_contains "$(orch_worker_read "$d" | jq -r .result.text)" '"status":"go"'
  # A second result for the same dispatch is not read; a result for no known dispatch is not either.
  result_marker "$d" "$GO" failed
  result_marker "$run.9.d1" "$GO"
  next_process
  assert_eq "completed" "$(orch_task_list "$run" | jq -r '.result.tasks[0].status')" "intake after a second result"
}

test_a_result_with_no_outcome_fails_the_task() {
  in_process
  run_with_intake
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  comment_as OWNER 7 "{\"kind\":\"result\",\"dispatch\":\"$d\",\"body\":\"done\"}"
  next_process
  assert_eq failed "$(orch_task_list "$run" | jq -r '.result.tasks[0].status')" "intake"
}

test_a_thread_the_snapshot_lacks_is_unknown_never_gone() {
  in_process
  run_with_intake
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  st=0
  orch_worker_show "$d" > "$TEST_TMP/w" 2>&1 || st=$?
  assert_eq 1 "$st" "worker-show status"
  if grep -q dispatch_not_found "$TEST_TMP/w"; then fail "a thread missing from the snapshot read as gone: $(cat "$TEST_TMP/w")"; fi
  assert_contains "$(cat "$TEST_TMP/w")" "not in the T3 thread snapshot"
  # No snapshot at all: unknown too, and inbox and worktree ps fail closed.
  FACTORY_T3_THREADS=$TEST_TMP/missing.json
  st=0
  orch_worker_show "$d" > "$TEST_TMP/w" 2>&1 || st=$?
  assert_eq 1 "$st" "worker-show status without a snapshot"
  if grep -q dispatch_not_found "$TEST_TMP/w"; then fail "no snapshot read as gone"; fi
  if orch_inbox "$run" > /dev/null 2>&1; then fail "inbox read without a snapshot"; fi
  if orch_worktree_ps > /dev/null 2>&1; then fail "worktree ps read without a snapshot"; fi
  # A snapshot that is not {"threads":[...]} is no snapshot.
  echo '{"items":[]}' > "$TEST_TMP/bad.json"
  FACTORY_T3_THREADS=$TEST_TMP/bad.json
  st=0
  orch_worker_show "$d" > "$TEST_TMP/w" 2>&1 || st=$?
  assert_eq 1 "$st" "worker-show status with a bad snapshot"
  assert_contains "$(cat "$TEST_TMP/w")" "thread snapshot"
  # Only a dispatch with no marker at all is gone.
  st=0
  orch_worker_show "$it.d7" > "$TEST_TMP/w" 2>&1 || st=$?
  assert_eq 1 "$st" "worker-show status of an unknown dispatch"
  assert_contains "$(cat "$TEST_TMP/w")" dispatch_not_found
}

test_a_snapshot_cut_short_is_reported_and_a_full_one_finds_a_thread_past_the_first_page() {
  in_process
  run_with_intake
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  # 101 threads, the dispatch's thread last: past the first page of 100.
  jq -n --arg d "$d" '{total: 101, threads: ([range(100) | {id: "old-\(.)", title: "old \(.)", status: "idle"}]
    + [{id: "thr-\($d)", title: "[\($d)] acme/app#7 intake", status: "running"}])}' > "$THREADS"
  next_process
  assert_eq alive "$(orch_worker_show "$d" | jq -r .result.liveness)" "thread past the first page"
  # The last page was not read; a row read twice does not stand in for it; no total proves nothing.
  jq '.threads |= .[:100]' "$THREADS" > "$TEST_TMP/short.json"
  jq '.threads |= (.[:100] + .[:1])' "$THREADS" > "$TEST_TMP/twice.json"
  jq 'del(.total)' "$THREADS" > "$TEST_TMP/nototal.json"
  for f in short twice nototal; do
    FACTORY_T3_THREADS=$TEST_TMP/$f.json
    for call in "orch_inbox $run" orch_worktree_ps "orch_worker_show $d"; do
      next_process
      st=0
      # shellcheck disable=SC2086 # the function and its argument
      $call > "$TEST_TMP/w" 2>&1 || st=$?
      assert_eq 1 "$st" "$call status ($f)"
      assert_contains "$(cat "$TEST_TMP/w")" "thread snapshot"
    done
    if grep -q '"dispatch"' "$FACTORY_T3_REQUESTS" 2> /dev/null && [ "$(grep -c '"dispatch"' "$FACTORY_T3_REQUESTS")" -gt 1 ]; then
      fail "a cut-short snapshot ($f) requested the dispatch again"
    fi
  done
  FACTORY_T3_THREADS=$TEST_TMP/short.json
  next_process
  orch_inbox "$run" > "$TEST_TMP/w" 2>&1 || :
  assert_contains "$(cat "$TEST_TMP/w")" "cut short: 100 of 101 threads"
}

test_a_repeated_start_keeps_one_dispatch_and_a_lost_start_is_requested_again() {
  in_process
  run_with_intake
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  n=$(comments_count)
  req=$(requests_of dispatch)
  assert_eq "{\"id\":\"$d\",\"title\":\"[$d] acme/app#7 intake\",\"issue\":7,\"station\":\"intake\",\"agent\":\"claude\",\"model\":\"sonnet\"}" \
    "$(printf '%s' "$req" | jq -c '.dispatch | {id, title, issue, station, agent, model}')" "dispatch request"
  # The path's drive form differs on Windows (C:/... vs /tmp/...): compare its last component.
  assert_eq app "$(printf '%s' "$req" | jq -r '.dispatch.worktree' | sed 's,.*/,,')" "dispatch request worktree"
  assert_eq "factory-role: intake${nl}see --> here" "$(printf '%s' "$req" | jq -r .dispatch.brief | tr -d '\r')" "brief"
  # The same start again (a crashed fire's retry), in this fire and the next: same dispatch, no new marker.
  assert_eq "$d" "$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')" "repeat in the fire"
  assert_eq 1 "$(requests_of dispatch | wc -l | tr -d ' ')" "request lines in the fire"
  next_process
  : > "$REQUESTS"
  assert_eq "$d" "$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')" "repeat next fire"
  assert_eq "$n" "$(comments_count)" "comments after the repeats"
  assert_eq "$req" "$(requests_of dispatch)" "the same request next fire"
  # The foreman never made the thread: each fire's inbox read asks again, once.
  : > "$REQUESTS"
  orch_inbox "$run" > /dev/null
  orch_inbox "$run" > /dev/null
  assert_eq "$req" "$(requests_of dispatch)" "request from the inbox"
  # Once the thread exists, no more requests.
  : > "$REQUESTS"
  thread "$d" running
  orch_inbox "$run" > /dev/null
  assert_eq "" "$(requests_of dispatch)" "request with the thread listed"
  # A start with no request file is refused before any marker is posted.
  orch_task_ready "$rt" > /dev/null
  FACTORY_T3_REQUESTS=
  n=$(comments_count)
  if orch_worker_start "$rt" claude sonnet "path:$TEST_TMP/app" "$run" 2> "$TEST_TMP/err"; then fail "started with no request file"; fi
  assert_contains "$(cat "$TEST_TMP/err")" "FACTORY_T3_REQUESTS is not set"
  assert_eq "$n" "$(comments_count)" "comments after a refused start"
}

test_a_fire_that_overlaps_the_first_fires_dispatch_window_does_not_request_the_dispatch_again() {
  in_process
  run_with_intake
  FACTORY_T3_LOST_GRACE=300
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  # The second fire lists threads before the first fire's delegate_task made one: the marker is seconds old.
  : > "$REQUESTS"
  n=$(comments_count)
  next_process
  assert_eq '[]' "$(orch_inbox "$run" | jq -c .result.messages)" "inbox inside the grace"
  assert_eq "" "$(requests_of dispatch)" "a second request inside the grace"
  assert_eq "$n" "$(comments_count)" "redispatch markers inside the grace"
  # A start that stays lost past the grace is asked for again, so a crash still converges.
  FACTORY_T3_LOST_GRACE=0
  next_process
  orch_inbox "$run" > /dev/null
  assert_eq 1 "$(requests_of dispatch | wc -l | tr -d ' ')" "request after the grace"
  assert_eq "$d" "$(requests_of dispatch | jq -r .dispatch.id)" "same dispatch id"
}

# The grace runs from the newest marker: after a redispatch, the next fire waits again (#183).
test_a_second_fire_does_not_redispatch_while_the_first_redispatch_has_no_thread_yet() {
  in_process
  run_with_intake
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  # The dispatch marker is old: a start lost long ago.
  sed -i.bak 's/"created_at":"[^"]*"/"created_at":"2020-01-01T00:00:00Z"/' "$GH_SIM/comments.jsonl"
  FACTORY_T3_LOST_GRACE=300
  : > "$REQUESTS"
  next_process
  orch_inbox "$run" > /dev/null
  assert_eq 1 "$(requests_of dispatch | wc -l | tr -d ' ')" "fire A's request"
  : > "$REQUESTS"
  next_process
  orch_inbox "$run" > /dev/null
  assert_eq "" "$(requests_of dispatch)" "fire B's request while A's redispatch has no thread yet"
  assert_eq 1 "$(posted_of redispatch | grep -c "\"dispatch\":\"$d\"")" "redispatch markers"
}

# A created_at with a fraction or a +00:00 offset is read, not an error that stops the fire (#183).
test_a_dispatch_marker_time_with_a_fraction_or_offset_is_read() {
  in_process
  run_with_intake
  orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" > /dev/null
  FACTORY_T3_LOST_GRACE=300
  for at in 2020-01-01T00:00:00.123Z 2020-01-01T00:00:00+00:00 2020-01-01T00:00:00.5+00:00; do
    sed -i.bak "s/\"created_at\":\"[^\"]*\"/\"created_at\":\"$at\"/" "$GH_SIM/comments.jsonl"
    : > "$REQUESTS"
    next_process
    orch_inbox "$run" > /dev/null || fail "inbox not read with created_at $at"
    assert_eq 1 "$(requests_of dispatch | wc -l | tr -d ' ')" "request with created_at $at"
    unset FACTORY_T3_CACHE
  done
}

test_two_fires_that_both_find_a_dispatch_lost_after_the_grace_ask_for_it_once() {
  in_process
  run_with_intake
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  sed -i.bak 's/"created_at":"[^"]*"/"created_at":"2020-01-01T00:00:00Z"/' "$GH_SIM/comments.jsonl"
  FACTORY_T3_LOST_GRACE=300
  (
    tmp=$TEST_TMP/fireB
    mkdir -p "$tmp"
    unset FACTORY_T3_CACHE
    FACTORY_T3_REQUESTS=$TEST_TMP/fireB.jsonl
    t3_records
    (
      tmp=$TEST_TMP/fireA
      mkdir -p "$tmp"
      unset FACTORY_T3_CACHE
      FACTORY_T3_REQUESTS=$TEST_TMP/fireA.jsonl
      orch_inbox "$run" > /dev/null
    )
    orch_inbox "$run" > /dev/null 2>&1
  )
  assert_eq 1 "$(wc -l < "$TEST_TMP/fireA.jsonl" | tr -d ' ')" "fire A's requests"
  [ ! -s "$TEST_TMP/fireB.jsonl" ] || fail "fire B asked for $d too: $(cat "$TEST_TMP/fireB.jsonl")"
}

test_a_fire_that_lost_the_start_does_not_flip_the_running_task_back_to_ready() {
  in_process
  run_with_intake
  d1=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  result_marker "$d1" "$GO" failed
  # Fires A and B both read the failed task; A readies and starts d2, then B (stale) readies and tries.
  (
    tmp=$TEST_TMP/fireB
    mkdir -p "$tmp"
    unset FACTORY_T3_CACHE
    FACTORY_T3_REQUESTS=$TEST_TMP/fireB.jsonl
    t3_records
    (
      tmp=$TEST_TMP/fireA
      mkdir -p "$tmp"
      unset FACTORY_T3_CACHE
      FACTORY_T3_REQUESTS=$TEST_TMP/fireA.jsonl
      orch_task_ready "$it" > /dev/null
      orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" > /dev/null
    )
    orch_task_ready "$it" > /dev/null
    orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" > /dev/null 2>&1 || :
  )
  d2=$it.d2
  assert_eq 1 "$(wc -l < "$TEST_TMP/fireA.jsonl" | tr -d ' ')" "fire A's requests"
  [ ! -s "$TEST_TMP/fireB.jsonl" ] || fail "fire B requested a dispatch too"
  next_process
  assert_eq dispatched "$(orch_task_list "$run" | jq -r '.result.tasks[0].status')" "task after the stale ready"
  # d2 reports success: the task completes, so no third dispatch follows.
  result_marker "$d2" "$GO"
  next_process
  assert_eq completed "$(orch_task_list "$run" | jq -r '.result.tasks[0].status')" "task after d2's result"
}

test_two_fires_that_both_read_a_task_as_ready_dispatch_it_once() {
  in_process
  run_with_intake
  # Fire B reads the records while the task is ready, then fire A starts it, then B tries.
  (
    tmp=$TEST_TMP/fireB
    mkdir -p "$tmp"
    unset FACTORY_T3_CACHE
    FACTORY_T3_REQUESTS=$TEST_TMP/fireB.jsonl
    t3_records
    (
      tmp=$TEST_TMP/fireA
      mkdir -p "$tmp"
      unset FACTORY_T3_CACHE
      FACTORY_T3_REQUESTS=$TEST_TMP/fireA.jsonl
      orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" > /dev/null
    )
    st=0
    orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" > /dev/null 2> "$TEST_TMP/b.err" || st=$?
    echo "$st" > "$TEST_TMP/b.status"
  )
  assert_eq 1 "$(wc -l < "$TEST_TMP/fireA.jsonl" | tr -d ' ')" "fire A's requests"
  assert_eq 1 "$(cat "$TEST_TMP/b.status")" "fire B's status"
  assert_contains "$(cat "$TEST_TMP/b.err")" "was taken by another fire"
  [ ! -s "$TEST_TMP/fireB.jsonl" ] || fail "fire B requested the dispatch too: $(cat "$TEST_TMP/fireB.jsonl")"
  next_process
  assert_eq 1 "$(dispatch_count "$it")" "dispatches of the task"
}

test_stop_and_send_are_requests_and_a_finished_thread_needs_no_stop() {
  in_process
  run_with_intake
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  thread "$d" running
  orch_worker_stop "$d" > /dev/null
  orch_worker_stop "$d" > /dev/null
  orch_worker_send "$d" "$run" "factory: report your result" "say it" > /dev/null
  assert_eq "{\"dispatch\":\"$d\",\"thread\":\"thr-$d\",\"title_prefix\":\"[$d]\"}" "$(requests_of stop | jq -c .stop)" "one stop request"
  assert_eq "factory: report your result|say it" "$(requests_of send | jq -r '.send | "\(.subject)|\(.body)"')" "send request"
  : > "$REQUESTS"
  thread "$d" interrupted
  orch_worker_stop "$d" > /dev/null
  orch_worker_stop "$it.d9" > /dev/null
  assert_eq "" "$(requests_of stop)" "stop of a finished or unknown thread"
}

test_worktree_ps_shows_factory_branches_and_their_open_dispatches() {
  in_process
  run_with_intake
  bt=$(echo brief | orch_task_create "$run" build '[]' | jq -r '.result.taskId')
  orch_worktree_create app-7 "$TEST_TMP/app" origin/main app-7 7 > /dev/null
  w=$TEST_TMP/app.worktrees/app-7
  [ -d "$w" ] || fail "worktree not created at $w"
  d=$(orch_worker_start "$bt" claude sonnet "path:$w" "$run" | jq -r '.result.dispatchId')
  rows() { orch_worktree_ps | jq -c '[.result.worktrees[] | {main: .isMainWorktree, b: .branch, n: .linkedIssue, repo, a: [.agents[].mainAgent | "\(.state)/\(.outcome)"]}]'; }
  assert_eq '[{"main":true,"b":"refs/heads/main","n":null,"repo":"app","a":[]},{"main":false,"b":"refs/heads/app-7","n":7,"repo":"app","a":["unknown/null"]}]' "$(rows)" "no thread yet"
  thread "$d" running
  assert_contains "$(rows)" '"a":["running/null"]'
  thread "$d" failed
  assert_contains "$(rows)" '"a":["done/failure"]'
  # A failed build thread is the worktree row's to report, not the inbox's.
  assert_eq '[]' "$(orch_inbox "$run" | jq -c .result.messages)" "inbox for a failed build thread"
  thread "$d" completed
  assert_contains "$(rows)" '"a":["done/success"]'
  result_marker "$d" "$BUILT"
  next_process
  assert_contains "$(rows)" '"n":7,"repo":"app","a":[]'
}

test_t3_a_fresh_issue_gets_one_run_with_intake_and_a_dispatch_request() {
  world
  acts
  assert_eq 1 "$(runs_count)" "Runs"
  assert_eq dispatched "$(status_of intake)" "intake"
  assert_eq pending "$(status_of route)" "route"
  assert_eq claude/sonnet "$(agent_of intake)" "intake agent"
  assert_eq "factory-role: intake" "$(requests_of dispatch | jq -r .dispatch.brief | head -n 1)" "brief line 1"
  # The foreman has not made the thread yet: the next fire asks again and starts nothing new.
  : > "$REQUESTS"
  acts
  assert_eq 1 "$(runs_count)" "Runs after a second fire"
  assert_eq 2 "$(t3_q '.tasks | length')" "tasks after a second fire"
  assert_eq 1 "$(requests_of dispatch | wc -l | tr -d ' ')" "dispatch requests on the second fire"
  assert_eq 1 "$(dispatch_count "$(id_of intake)")" "intake dispatches"
}

test_t3_a_second_fire_inside_the_dispatch_window_requests_nothing() {
  world
  FACTORY_T3_LOST_GRACE=300
  acts
  assert_eq dispatched "$(status_of intake)" "intake"
  assert_eq 1 "$(requests_of dispatch | wc -l | tr -d ' ')" "the first fire's request"
  # A timer fire and a wake fire overlap: the second lists threads before the first made one.
  : > "$REQUESTS"
  acts
  acts
  assert_eq "" "$(requests_of dispatch)" "dispatch requests of the overlapping fires"
  assert_eq 1 "$(dispatch_count "$(id_of intake)")" "intake dispatches"
}

test_t3_go_builds_then_the_gate_opens_a_pr_and_review_is_dispatched() {
  world
  to_review
  assert_contains "$(worktree_of build)" "app.worktrees/app-7"
  assert_eq "$(git rev-parse origin/main)" "$(git -C "$(wt_path)" rev-parse HEAD)" "branch base"
  assert_contains "$(spec_of review)" "PR #12"
  assert_eq claude/opus "$(agent_of review)" "review agent"
  assert_eq "[$(dispatch_of review)] acme/app#7 review" "$(requests_of dispatch | jq -r 'select(.dispatch.station == "review") | .dispatch.title')" "review request"
}

test_t3_worker_stopped_without_reporting_is_nudged_once_then_stopped() {
  world
  acts
  escalation intake 2026-11-03T00:00:00Z
  : > "$REQUESTS"
  acts
  d=$(dispatch_of intake)
  assert_eq "$d|factory: report your result" "$(requests_of send | jq -r '.send | "\(.dispatch)|\(.subject)"')" "nudge request"
  assert_contains "$(fake_stdin)" "\"kind\":\"nudge\",\"dispatch\":\"$d\""
  assert_eq dispatched "$(status_of intake)" "intake after the nudge"
  m=$(jq -cn --arg d "$d" '{kind: "nudge", dispatch: $d}')
  timeline "[$READY_EVENT,$(marker_comment "$m" 2026-11-03T00:01:00Z)]"
  escalation intake 2026-11-03T01:00:00Z
  acts
  assert_eq failed "$(status_of intake)" "intake"
  assert_contains "$(grep '^sf-stop' "$FAKE_LOG")" "worker stopped without reporting, again after a nudge"
  assert_eq 1 "$(runs_count)" "Runs"
}

test_t3_a_station_thread_that_failed_without_reporting_is_retried_once_then_stopped() {
  world
  to_review
  agent_ended failed
  : > "$REQUESTS"
  acts
  assert_contains "$(fake_stdin)" "\"kind\":\"retry\",\"task\":\"$(id_of review)\""
  # The failed thread is over: no stop request, and the new dispatch starts in the same fire.
  assert_eq "" "$(requests_of stop)" "stop request"
  assert_eq 0 "$(count_calls 'sf-stop')" "sf-stop calls"
  assert_eq dispatched "$(status_of review)" "review after the retry"
  assert_eq "$(id_of review).d2" "$(requests_of dispatch | jq -r .dispatch.id)" "the new dispatch's request"
  assert_eq 2 "$(dispatch_count "$(id_of review)")" "review dispatches"
  timeline "[$READY_EVENT,$(marker_comment "$(jq -cn --arg t "$(id_of review)" '{kind: "retry", task: $t}')" 2026-11-03T00:00:00Z)]"
  thread "$(dispatch_of review)" failed 2026-11-03T00:10:00Z "Codex could not finish this response again."
  acts
  assert_eq failed "$(status_of review)" "review"
  stop=$(grep '^sf-stop' "$FAKE_LOG")
  assert_contains "$stop" "review agent ended with outcome=failure and no report, again after a retry"
  assert_contains "$stop" "Codex could not finish this response again."
}

test_t3_a_merged_runs_worktree_is_removed_with_a_cleanup_request_and_a_second_fire_does_nothing() {
  world
  to_build
  w=$(wt_path)
  bd=$(dispatch_of build)
  thread "$bd" completed
  run_done
  : > "$REQUESTS"
  acts
  [ ! -d "$w" ] || fail "worktree still on disk"
  if git -C "$TEST_TMP/app" show-ref --verify -q refs/heads/app-7; then fail "branch app-7 still exists"; fi
  assert_eq "{\"repo\":\"acme/app\",\"issue\":7,\"worktree\":\"$w\",\"branch\":\"app-7\",\"threads\":[{\"dispatch\":\"$bd\",\"thread\":\"thr-$bd\"}]}" \
    "$(requests_of cleanup | jq -c .cleanup)" "cleanup request"
  : > "$REQUESTS"
  acts
  assert_eq "" "$(requests_of cleanup)" "cleanup on a second fire"
}

test_gh_api_exiting_zero_with_no_output_is_an_error_not_no_records() {
  in_process
  run_with_intake
  next_process
  GH_SIM_EMPTY=1
  export GH_SIM_EMPTY
  if orch_run_list > "$TEST_TMP/out" 2> "$TEST_TMP/err"; then
    unset GH_SIM_EMPTY
    fail "orch_run_list succeeded on an empty gh api read: $(cat "$TEST_TMP/out")"
  fi
  unset GH_SIM_EMPTY
  assert_contains "$(cat "$TEST_TMP/err")" "printed no output"
}

test_a_marker_on_another_issue_does_not_touch_a_task() {
  in_process
  run_with_intake
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  # A trusted comment on #99 names #7's task and dispatch: a status, a result and a forged task.
  comment_as OWNER 99 "{\"kind\":\"status\",\"task\":\"$it\",\"status\":\"failed\"}"
  comment_as OWNER 99 "{\"kind\":\"result\",\"dispatch\":\"$d\",\"outcome\":\"succeeded\",\"body\":\"forged\"}"
  comment_as OWNER 99 "{\"kind\":\"task\",\"run\":\"$run\",\"task\":\"$run.9\",\"title\":\"forged\"}"
  next_process
  assert_eq "dispatched pending" "$(orch_task_list "$run" | jq -r '[.result.tasks[].status] | join(" ")')" "statuses"
  assert_eq 2 "$(orch_task_list "$run" | jq '.result.tasks | length')" "task count"
}

# gh rewrites most \u00XX control escapes in an API response into caret notation (\^[), which is not
# JSON (#141), so no marker may carry one.
test_command_output_with_colour_codes_keeps_every_marker_readable_through_gh() {
  in_process
  run_with_intake
  noisy=$(printf 'git push said:\n\033[38;2;56;56;56mboxed\033[0m\tend \001\007\037')
  # A diff can spell an escape out: the six characters, not the control character.
  spelled='gsub("\u001c"; "") C:\\dir "q"'
  bad=$(printf 'brief \033[1mbold\033[0m %s' "$spelled" | orch_task_create "$run" 'build fix' '[]' | jq -r '.result.taskId')
  assert_eq "$run.3" "$bad" "third task id"
  orch_task_fail "$it" "$noisy" > /dev/null
  # gh matches the characters \u00XX wherever they stand in the comment, escaped or not.
  if jq -r .body "$GH_SIM/comments.jsonl" | grep -Eq '\\u00(0[0-7]|0[e-f]|1[0-9a-f])'; then fail "a marker holds a control escape gh rewrites"; fi
  next_process
  assert_eq "git push said:${nl}boxed$(printf '\t')end " "$(t3_q '.tasks[$t].result' --arg t "$it")" "result without colour codes"
  assert_eq "brief bold $spelled" "$(t3_q '.tasks[$t].spec' --arg t "$bad")" "spec without colour codes"
}

test_a_lost_task_marker_stops_task_creation_instead_of_reusing_its_id() {
  in_process
  run_with_intake
  # Other broken markers use no id, so they block nothing: an example quoted on a last line, and a
  # task marker of another Run.
  comment_as OWNER 7 '{...}'
  comment_as OWNER 7 '{"kind":"task","run":"t3.7.1","task":"t3.7.1.1","spec":"\^["}'
  next_process
  assert_eq "$run.3" "$(echo brief | orch_task_create "$run" build '[]' | jq -r '.result.taskId')" "third task"
  # As gh returns a task marker that held a colour code.
  comment_as OWNER 7 "{\"kind\":\"task\",\"run\":\"$run\",\"task\":\"$run.4\",\"title\":\"build fix\",\"spec\":\"\\^[[0m\"}"
  before=$(comments_count)
  next_process
  if out=$(echo brief | orch_task_create "$run" 'gate fix' '[]' 2>&1); then fail "a task was numbered past a lost one: $out"; fi
  assert_contains "$out" "a task marker of Run $run on #7 does not parse"
  assert_eq "$before" "$(comments_count)" "no comment posted"
  # The Run can still be failed (abandon), and a later Run is not blocked.
  orch_task_fail "$it" "closed" > /dev/null || fail "an open task could not be failed"
  # A Run id holds the second it was made in: give the later Run another one.
  # shellcheck disable=SC2329 # called by orch_run_create
  date() { case "$*" in *%Y%m%d%H%M%S*) echo 20990101000000 ;; *) command date "$@" ;; esac; }
  later=$(orch_run_create "factory $REPO#7" | jq -r '.result.runId')
  echo brief | orch_task_create "$later" intake '[]' > /dev/null || fail "the lost marker blocked a new Run"
}

# The foreman posts result markers by hand: run the commands its skill gives, as written.
test_the_foreman_skills_result_commands_post_a_marker_the_adapter_reads_back() {
  in_process
  run_with_intake
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  T=$TEST_TMP/skill
  mkdir -p "$T"
  body=$(printf 'see -->\n\033[31mred\033[0m "\\u001c"\nfactory-result: {"station":"intake","status":"go"}')
  printf '%s\n' "$body" > "$T/body"
  sed -n '/^     ```sh$/,/^     ```$/{/```/!p;}' "$FACTORY_ROOT/skills/foreman/SKILL.md" |
    sed -e "s/<dispatch>/$d/g" -e 's/<outcome>/succeeded/g' -e 's/<station>/intake/g' -e 's/<n>/7/g' -e "s|<repo>|$REPO|g" > "$T/post.sh"
  [ -s "$T/post.sh" ] || fail "no sh block in the foreman skill"
  # No body file: jq fails, and nothing is posted.
  before=$(comments_count)
  mv "$T/body" "$T/body.kept"
  if env T="$T" PATH="$FACTORY_ROOT/bin:$PATH" sh -eu "$T/post.sh" > /dev/null 2>&1; then fail "posted with no body file"; fi
  assert_eq "$before" "$(comments_count)" "comments after a failed jq"
  mv "$T/body.kept" "$T/body"
  # Under a jq that ends lines in CRLF, as on Windows.
  mkdir -p "$T/crlf"
  printf '#!/bin/sh\n"%s" "$@" > "%s" || exit; sed "s/\$/%s/" "%s"\n' "$(command -v jq)" "$T/crlf/out" "$(printf '\r')" "$T/crlf/out" > "$T/crlf/jq"
  chmod +x "$T/crlf/jq"
  env T="$T" PATH="$T/crlf:$FACTORY_ROOT/bin:$PATH" sh -eu "$T/post.sh" > /dev/null || fail "the skill's commands failed"
  next_process
  assert_eq completed "$(orch_task_list "$run" | jq -r '.result.tasks[0].status')" "intake status"
  # Compared as JSON strings: jq -r ends every line of a text in CRLF on Windows.
  assert_eq "$(jq -cn --arg b "$(printf 'see -->\nred "\\u001c"\nfactory-result: {"station":"intake","status":"go"}')" '$b')" \
    "$(orch_worker_read "$d" | jq -c '.result.text | rtrimstr("\n")')" "body"
}

test_worktree_rm_writes_the_cleanup_request_before_removing_the_worktree() {
  in_process
  run_with_intake
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/wt" "$run" | jq -r '.result.dispatchId')
  git -C "$TEST_TMP/app" worktree add -q -b app-7 "$TEST_TMP/wt" HEAD
  echo dirty > "$TEST_TMP/wt/dirty"
  next_process
  : > "$REQUESTS"
  # git refuses the dirty worktree, as a crash between the two steps would leave it.
  if orch_worktree_rm "$TEST_TMP/wt" > /dev/null 2>&1; then fail "the dirty worktree was removed"; fi
  assert_contains "$(requests_of cleanup)" "\"dispatch\":\"$d\""
}

# cut_title <title>: as T3 saves a long one: 72 characters, the last 3 of them dots.
cut_title() { printf '%s' "$1" | jq -Rr 'if length > 72 then .[:69] + "..." else . end' | tr -d '\r'; }
# titled_thread <id> <title> <status>: the only thread of the snapshot.
titled_thread() { jq -n --arg i "$1" --arg t "$2" --arg s "$3" '{total: 1, threads: [{id: $i, title: $t, status: $s}]}' > "$THREADS"; }

test_a_title_t3_cut_short_still_matches_its_dispatch() {
  in_process
  run_with_intake
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  # The requested title, its repo made as long as a long owner/name, then cut as T3 cuts it.
  title=$(requests_of dispatch | jq -r .dispatch.title | tr -d '\r')
  long=$(printf '%s' "$title" | sed 's,acme/app,some-long-owner/a-repository-with-a-very-long-name,')
  titled_thread thr-1 "$(cut_title "$long")" running
  : > "$REQUESTS"
  next_process
  assert_eq alive "$(orch_worker_show "$d" | jq -r .result.liveness)" "cut title"
  orch_inbox "$run" > /dev/null
  assert_eq "" "$(requests_of dispatch)" "request while the cut-title thread runs"
}

test_a_title_that_ends_in_the_dispatch_id_still_matches() {
  in_process
  run_with_intake
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  titled_thread thr-1 "acme/app#7 intake [$d]" running
  next_process
  assert_eq alive "$(orch_worker_show "$d" | jq -r .result.liveness)" "title from before the id moved to the front"
  # Another dispatch's id, or this one in the middle of a title, is not this dispatch's thread.
  titled_thread thr-1 "[${d}0] acme/app#7 intake" running
  if orch_worker_show "$d" > /dev/null 2>&1; then fail "d${d##*.d}0 matched"; fi
  titled_thread thr-1 "notes on [$d] from yesterday" running
  if orch_worker_show "$d" > /dev/null 2>&1; then fail "an id in the middle matched"; fi
}

test_a_dispatch_with_no_thread_is_requested_3_more_times_then_escalated() {
  in_process
  run_with_intake
  d=$(orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" | jq -r '.result.dispatchId')
  for fire in 1 2 3; do
    : > "$REQUESTS"
    next_process
    # A fire reads the inbox twice (sf-state alone, then inside sf-act): one attempt, no escalation.
    assert_eq '[]' "$(orch_inbox "$run" | jq -c .result.messages)" "fire $fire, first read"
    next_process
    assert_eq '[]' "$(orch_inbox "$run" | jq -c .result.messages)" "fire $fire, second read"
    assert_eq 1 "$(requests_of dispatch | wc -l | tr -d ' ')" "fire $fire requests"
    assert_eq "$fire" "$(posted_of redispatch | grep -c "\"dispatch\":\"$d\"")" "fire $fire markers"
  done
  : > "$REQUESTS"
  next_process
  assert_eq "$d" "$(orch_inbox "$run" | jq -r '.result.messages[] | .payload | fromjson | .dispatchId')" "escalated"
  assert_eq "" "$(requests_of dispatch)" "a 4th request"
  assert_eq 3 "$(posted_of redispatch | grep -c redispatch)" "markers after the limit"
  # A thread that turns up late is found as usual.
  thread "$d" running
  next_process
  assert_eq '[]' "$(orch_inbox "$run" | jq -c .result.messages)" "late thread"
}

test_a_redispatch_marker_that_is_not_posted_asks_for_nothing() {
  in_process
  run_with_intake
  orch_worker_start "$it" claude sonnet "path:$TEST_TMP/app" "$run" > /dev/null
  : > "$REQUESTS"
  comment_fails redispatch
  next_process
  if orch_inbox "$run" > /dev/null 2>&1; then fail "inbox read with the marker unposted"; fi
  assert_eq "" "$(requests_of dispatch)" "uncounted request"
}

test_t3_a_thread_that_never_appears_is_stopped_after_its_requests_run_out() {
  world
  acts
  d=$(dispatch_of intake)
  for fire in 1 2 3 4; do : > "$REQUESTS"; acts; done
  assert_eq "" "$(requests_of dispatch)" "requests on the 4th fire after the first"
  assert_contains "$(fake_stdin)" "\"kind\":\"nudge\",\"dispatch\":\"$d\""
  m=$(jq -cn --arg d "$d" '{kind: "nudge", dispatch: $d}')
  timeline "[$READY_EVENT,$(marker_comment "$m" 2026-11-03T00:01:00Z)]"
  acts
  assert_eq failed "$(status_of intake)" "intake"
  assert_contains "$(grep '^sf-stop' "$FAKE_LOG")" "worker stopped without reporting, again after a nudge"
}

test_the_foreman_skill_rechecks_live_threads_before_each_dispatch() {
  # The skill is prose for a model, so this only pins the instruction's presence (#183), not the model's following it.
  skill=$(cat "$FACTORY_ROOT/skills/foreman/SKILL.md")
  assert_contains "$skill" '`titleContains` `[<dispatch id>]`' "the pre-dispatch thread check"
  assert_contains "$skill" "immediately before each dispatch" "the check's timing"
  case $skill in *"Fires never overlap"*) fail "the skill still says fires never overlap" ;; esac
}
