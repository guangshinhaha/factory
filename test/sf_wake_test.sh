# shellcheck shell=sh
# shellcheck disable=SC2016 # jq programs in single quotes
# bin/sf-wake: a station's completion wake fires only for the repo's enabled scheduled task bound to
# this thread, and hands sf-heartbeat that task's prompt (#164). Its inputs are the wake's
# list_scheduled_tasks result (stdin) and a t3_thread_list page; it makes no call.

REPO=acme/app
HERE=thread:project:p1:fore
ID=scheduled-task:st1
PROMPT="Run the factory foreman for acme/app: invoke the factory:foreman skill with the argument acme/app, in the repo's main checkout at /w/app.

scheduled task $ID, every 180000 ms"

# page [currentThreadId]: one t3_thread_list page from the wake ("" leaves the field out).
page() {
  jq -cn --arg c "${1-$HERE}" '{projectId: "p1", total: 0, threads: [], nextCursor: null}
    + (if $c != "" then {currentThreadId: $c} else {} end)' > "$TEST_TMP/page.json"
}
# task <title> <enabled> <boundThreadId> [id] [prompt]: one scheduled task, as T3 lists it.
task() {
  jq -cn --arg t "$1" --argjson e "$2" --arg b "$3" --arg i "${4:-$ID}" --arg p "${5-$PROMPT}" \
    '{scheduledTaskId: $i, title: $t, prompt: $p, enabled: $e, projectId: "p1", boundThreadId: $b,
      freshSession: true, schedule: {type: "interval", everyMs: 180000}}'
}
# tasks <task>...: the list_scheduled_tasks result.
tasks() { printf '%s\n' "$@" | jq -cs '{tasks: .}' > "$TEST_TMP/tasks.json"; }
wake() { sh "$FACTORY_ROOT/bin/sf-wake" "$REPO" "$TEST_TMP/prompt" "$TEST_TMP/page.json" < "$TEST_TMP/tasks.json"; }
# skipped <why>: exit 1, that line, and no prompt written.
skipped() {
  st=0
  wake > "$TEST_TMP/out" || st=$?
  out=$(tr -d '\r' < "$TEST_TMP/out")
  assert_eq 1 "$st" "exit"
  assert_eq "wake: skip: $1" "$out" "stdout"
  [ ! -e "$TEST_TMP/prompt" ] || fail "a prompt was written on a skip"
}

test_an_enabled_task_bound_to_this_thread_fires_and_writes_its_prompt() {
  page
  tasks "$(task factory-other/repo true thread:project:p1:x scheduled-task:o)" "$(task factory-$REPO true $HERE)"
  wake > "$TEST_TMP/out" || fail "exit $?"
  out=$(tr -d '\r' < "$TEST_TMP/out")
  assert_eq "wake: fire: scheduled task $ID is enabled and bound to this thread" "$out" "stdout"
  assert_eq "$PROMPT" "$(cat "$TEST_TMP/prompt")" "prompt"
}

test_a_disabled_task_stops_the_wake() {
  page
  tasks "$(task factory-$REPO false $HERE)"
  skipped "scheduled task $ID is disabled"
}

test_no_task_for_the_repo_stops_the_wake() {
  page
  tasks "$(task factory-other/repo true $HERE scheduled-task:o)"
  skipped "no scheduled task factory-$REPO in this project"
  tasks
  skipped "no scheduled task factory-$REPO in this project"
}

# A foreman run by hand in another thread: its stations' wakes are not serialized with the bound thread.
test_a_thread_that_is_not_the_tasks_bound_thread_does_not_fire() {
  page thread:project:p1:by-hand
  tasks "$(task factory-$REPO true $HERE)"
  skipped "this thread is not the bound thread of scheduled task factory-$REPO"
}

test_two_tasks_bound_to_this_thread_do_not_fire() {
  page
  tasks "$(task factory-$REPO true $HERE)" "$(task factory-$REPO true $HERE scheduled-task:st2)"
  skipped "more than one scheduled task factory-$REPO is bound to this thread"
}

test_a_task_with_no_prompt_does_not_fire() {
  page
  tasks "$(task factory-$REPO true $HERE "$ID" "")"
  skipped "scheduled task $ID has no prompt"
}

test_a_page_without_the_current_thread_or_bad_tasks_do_not_fire() {
  page ""
  tasks "$(task factory-$REPO true $HERE)"
  skipped "the thread page names no currentThreadId: $TEST_TMP/page.json"
  page
  printf 'not json\n' > "$TEST_TMP/tasks.json"
  skipped "stdin is not a list_scheduled_tasks result"
  printf '{"tasks":{}}\n' > "$TEST_TMP/tasks.json"
  skipped "stdin is not a list_scheduled_tasks result"
}

test_an_earlier_prompt_is_removed_before_a_skip() {
  page
  printf 'old\n' > "$TEST_TMP/prompt"
  tasks "$(task factory-$REPO false $HERE)"
  skipped "scheduled task $ID is disabled"
}

test_bad_arguments_exit_2() {
  page
  tasks "$(task factory-$REPO true $HERE)"
  st=0
  sh "$FACTORY_ROOT/bin/sf-wake" "$REPO" "$TEST_TMP/prompt" < "$TEST_TMP/tasks.json" > /dev/null 2>&1 || st=$?
  assert_eq 2 "$st" "two arguments"
  st=0
  sh "$FACTORY_ROOT/bin/sf-wake" app "$TEST_TMP/prompt" "$TEST_TMP/page.json" < "$TEST_TMP/tasks.json" > /dev/null 2>&1 || st=$?
  assert_eq 2 "$st" "repo not owner/repo"
}

# The step the skill adds: the written prompt goes straight to sf-heartbeat, which reads its id and interval.
test_the_written_prompt_is_one_sf_heartbeat_reads() {
  page
  tasks "$(task factory-$REPO true $HERE)"
  wake > /dev/null || fail "exit $?"
  printf '{"free":2,"starts":0,"live":1,"checks":0,"acts":0}\n' > "$TEST_TMP/summary.json"
  printf '{"total":0,"threads":[]}\n' > "$TEST_TMP/threads.json"
  out=$(FACTORY_STATE_SUMMARY=$TEST_TMP/summary.json FACTORY_T3_THREADS=$TEST_TMP/threads.json \
    FACTORY_T3_REQUESTS=$TEST_TMP/none.jsonl sh "$FACTORY_ROOT/bin/sf-heartbeat" < "$TEST_TMP/prompt" | tr -d '\r') \
    || fail "sf-heartbeat exit $?"
  assert_eq "heartbeat: every 180000 ms, unchanged (1 live Run(s))" "$out" "heartbeat"
}
