# shellcheck shell=sh
# shellcheck disable=SC2016 # jq programs in single quotes
# skills/foreman/SKILL.md's step 2 commands, run as written (#167): the timer fire's block and the wake's.
# The blocks are cut out of the skill, their <placeholders> filled in, and run with the plugin's bin on
# PATH in the world of test/act_world.sh, so a change to the skill's command that breaks it fails here.

# shellcheck source=test/act_world.sh
. "$FACTORY_ROOT/test/act_world.sh"

HERE=thread:project:p1:fore
TASK_ID=scheduled-task:st1
FPROMPT="Run the factory foreman for acme/app: invoke the factory:foreman skill with the argument acme/app, in the repo's main checkout at /w/app.

scheduled task $TASK_ID, every 180000 ms"

# step2_block <n>: the nth 3-space-indented sh block of the skill (1 the timer fire, 2 the wake), fences cut.
step2_block() {
  awk -v want="$1" '/^   ```sh$/ { n++; on = (n == want); next } /^   ```$/ { on = 0 } on { sub(/^   /, ""); print }' \
    "$FACTORY_ROOT/skills/foreman/SKILL.md"
}
# fill <n> <tasks file>: the block with its placeholders filled in, in $TEST_TMP/block.sh.
fill() {
  step2_block "$1" | awk -v repo="$REPO" -v page="$TEST_TMP/page.json" -v tasks="${2:-}" '
    $0 == "<the list_scheduled_tasks result, unchanged>" { while ((getline l < tasks) > 0) print l; next }
    { gsub(/<repo>/, repo); gsub(/<first page file>/, page); gsub(/<page file>\.\.\./, page); print }' > "$TEST_TMP/block.sh"
  [ -s "$TEST_TMP/block.sh" ] || fail "no step 2 block $1 in the foreman skill"
}
# thread_page <total>: one saved t3_thread_list page naming the foreman's thread.
thread_page() {
  jq -cn --arg c "$HERE" --argjson t "$1" '{projectId: "p1", currentThreadId: $c, total: $t, nextCursor: null,
    threads: [range($t) | {threadId: "th\(.)", title: "old \(.)", status: "idle", updatedAt: "2026-11-30T00:00:00Z"}]}' > "$TEST_TMP/page.json"
}
# tasks <enabled> <bound thread>: the list_scheduled_tasks result.
tasks() {
  jq -cn --argjson e "$1" --arg b "$2" --arg p "$FPROMPT" --arg i "$TASK_ID" --arg t "factory-$REPO" \
    '{tasks: [{scheduledTaskId: $i, title: $t, prompt: $p, enabled: $e, projectId: "p1", boundThreadId: $b}]}' > "$TEST_TMP/tasks.json"
}
# run_block: the filled block under sh as the foreman's Bash would (no -e); stdout in out, status in st.
run_block() {
  st=0
  env PATH="$FACTORY_ROOT/bin:$PATH" sh "$TEST_TMP/block.sh" > "$TEST_TMP/block.out" 2> "$TEST_TMP/block.err" || st=$?
  out=$(tr -d '\r' < "$TEST_TMP/block.out")
}

test_the_timer_fires_step_2_command_reads_the_snapshot_and_the_state() {
  world
  thread_page 3
  fill 1
  run_block
  assert_status0 "$st" "step 2 timer block" "$TEST_TMP/block.err"
  assert_contains "$out" "threads: 3 of 3"
  t=$(printf '%s\n' "$out" | sed -n 's/^T=//p')
  assert_eq 3 "$(jq .total "$t/threads.json")" "snapshot total"
  [ -s "$t/summary.json" ] || fail "sf-state wrote no summary in $t"
  rm -rf "$t"
}

test_the_wakes_step_2_command_writes_the_tasks_prompt_and_then_snapshots() {
  world
  thread_page 3
  tasks true "$HERE"
  fill 2 "$TEST_TMP/tasks.json"
  run_block
  assert_status0 "$st" "step 2 wake block" "$TEST_TMP/block.err"
  assert_contains "$out" "wake: fire: scheduled task $TASK_ID"
  assert_contains "$out" "threads: 3 of 3"
  t=$(printf '%s\n' "$out" | sed -n 's/^T=//p')
  [ -n "$t" ] || fail "the block printed no T=: [$out]"
  assert_eq "$FPROMPT" "$(tr -d '\r' < "$t/prompt")" "the task's prompt, as sf-heartbeat reads it"
  rm -rf "$t"
}

# skip_case <why>: a wake whose task is not enabled, or not bound to this thread.
skip_case() {
  world
  thread_page 3
  case $1 in
    disabled) tasks false "$HERE" ;;
    elsewhere) tasks true thread:project:p1:other ;;
  esac
  fill 2 "$TEST_TMP/tasks.json"
  run_block
  [ "$st" != 0 ] || fail "$1: the block went on after a skip"
  assert_contains "$out" "wake: skip:" "$1"
  t=$(printf '%s\n' "$out" | sed -n 's/^T=//p')
  [ -n "$t" ] || fail "$1: no T= line: [$out]"
  [ ! -e "$t" ] || fail "$1: $t was not removed on a skip"
  case $out in *"threads:"*) fail "$1: sf-snapshot ran after a skip" ;; esac
}
test_a_wake_for_a_disabled_task_stops_and_removes_its_temp_dir() { skip_case disabled; }
test_a_wake_for_a_task_bound_elsewhere_stops_and_removes_its_temp_dir() { skip_case elsewhere; }
