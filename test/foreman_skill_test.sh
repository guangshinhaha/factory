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

# Step 4's command as written (#155): sf-act, sf-heartbeat, the requests, the open PRs, the triage scan
# unless a dispatch was requested, and the temp dir's removal, so an idle fire needs no later shell call.
# fire_block <request line or empty>: the block with stand-ins for sf-act, sf-heartbeat, sf-triage and gh.
fire_block() {
  world
  mkdir -p "$TEST_TMP/fb"
  cat > "$TEST_TMP/fb/sf-act" <<STUB
#!/bin/sh
echo "sf-act \$*" >> "\$FAKE_LOG"
[ -z '$1' ] || printf '%s\n' '$1' >> "\$FACTORY_T3_REQUESTS"
STUB
  cat > "$TEST_TMP/fb/sf-watch" <<'STUB'
#!/bin/sh
echo "sf-watch $*" >> "$FAKE_LOG"
STUB
  cat > "$TEST_TMP/fb/sf-heartbeat" <<'STUB'
#!/bin/sh
cat > /dev/null
echo "heartbeat: every 3600000 ms, unchanged (nothing in flight)"
STUB
  cat > "$TEST_TMP/fb/sf-version" <<STUB
#!/bin/sh
echo "sf-version" >> "\$FAKE_LOG"
[ -z '${VERSION_LINE:-}' ] || echo '${VERSION_LINE:-}'
STUB
  cat > "$TEST_TMP/fb/sf-triage" <<'STUB'
#!/bin/sh
echo "sf-triage $*" >> "$FAKE_LOG"
echo '{"send":false}'
STUB
  cat > "$TEST_TMP/fb/sf-autoready" <<STUB
#!/bin/sh
echo "sf-autoready \$*" >> "\$FAKE_LOG"
[ -z '${AUTOREADY_LINE:-}' ] || echo '${AUTOREADY_LINE:-}'
STUB
  cat > "$TEST_TMP/fb/gh" <<'STUB'
#!/bin/sh
echo "gh $*" >> "$FAKE_LOG"
echo '[]'
STUB
  chmod +x "$TEST_TMP/fb/sf-watch" "$TEST_TMP/fb/sf-act" "$TEST_TMP/fb/sf-heartbeat" "$TEST_TMP/fb/sf-triage" "$TEST_TMP/fb/sf-version" "$TEST_TMP/fb/sf-autoready" "$TEST_TMP/fb/gh"
  T=$(mktemp -d)
  [ -z "${SUMMARY_JSON:-}" ] || printf '%s\n' "$SUMMARY_JSON" > "$T/summary.json"
  step2_block 3 | FPROMPT=$FPROMPT awk -v repo="$REPO" '
    /^<this fire.s prompt/ { print ENVIRON["FPROMPT"]; next } { gsub(/<repo>/, repo); print }' > "$TEST_TMP/block.sh"
  [ -s "$TEST_TMP/block.sh" ] || fail "no step 4 block in the foreman skill"
  st=0
  env T="$T" PATH="$TEST_TMP/fb:$PATH" sh "$TEST_TMP/block.sh" > "$TEST_TMP/block.out" 2> "$TEST_TMP/block.err" || st=$?
  out=$(tr -d '\r' < "$TEST_TMP/block.out")
  assert_status0 "$st" "step 4 block" "$TEST_TMP/block.err"
}

test_an_idle_fires_step_4_command_prints_the_prs_and_the_triage_scan_and_removes_the_temp_dir() {
  fire_block ''
  assert_contains "$out" "heartbeat: every 3600000 ms, unchanged"
  assert_contains "$out" '--- open PRs'
  assert_contains "$out" '--- triage'
  assert_contains "$out" '{"send":false}'
  assert_called "sf-act --repo $REPO"
  assert_called "sf-watch --repo $REPO"
  assert_called "gh pr list -R $REPO --state open --json number,url,headRefName"
  assert_called "sf-triage $REPO"
  [ ! -e "$T" ] || fail "$T was not removed"
}

test_step_4_runs_sf_version_and_prints_its_warning_with_the_fires_output() {
  VERSION_LINE='version: factory plugin 0.9.0 is behind 0.9.2 on main; update: x'
  fire_block ''
  assert_called "sf-version"
  assert_contains "$out" "version: factory plugin 0.9.0 is behind 0.9.2 on main"
  assert_contains "$(cat "$FACTORY_ROOT/skills/foreman/SKILL.md")" 'When step 4 printed a `version:` line, end the line with'
}

test_step_4_prints_the_idle_line_from_the_state_summary_and_step_8_puts_it_on_the_final_line() {
  SUMMARY_JSON='{"free":2,"starts":0,"live":0,"checks":0,"acts":0,"idle":"idle 2 of 2 slots: 3 ready issues held. #3 holds 3 and waits on a human (needs-shin)."}'
  fire_block ''
  assert_contains "$out" "idle 2 of 2 slots: 3 ready issues held. #3 holds 3 and waits on a human (needs-shin)."
  assert_contains "$(cat "$FACTORY_ROOT/skills/foreman/SKILL.md")" 'When step 4 printed an `idle ` line, end the line with'
}

test_step_4_prints_no_idle_line_when_the_summary_has_none() {
  SUMMARY_JSON='{"free":2,"starts":0,"live":0,"checks":0,"acts":0,"idle":""}'
  AUTOREADY_LINE='auto-ready off: x'
  fire_block ''
  case $out in *"idle "* | *"auto-ready off"*) fail "an empty idle line was printed: $out" ;; esac
  assert_eq 0 "$(count_calls 'sf-autoready')" "sf-autoready calls without an idle line"
}

# #229: the idle line ends with why auto-ready is off, from sf-autoready idle.
test_step_4_ends_the_idle_line_with_why_auto_ready_is_off() {
  SUMMARY_JSON='{"free":2,"starts":0,"live":0,"checks":0,"acts":0,"idle":"idle 2 of 2 slots: 3 ready issues held."}'
  AUTOREADY_LINE='auto-ready off: auto-readied #4 stopped as needs-shin; it turns back on once #4 has no needs-shin label (answer it in triage) or is closed'
  fire_block ''
  assert_called "sf-autoready idle $REPO"
  assert_contains "$out" "idle 2 of 2 slots: 3 ready issues held. auto-ready off: auto-readied #4 stopped as needs-shin; it turns back on once #4"
}

# #229: two overlapping fires launched two batches for the same issues; step 7 re-checks first.
test_step_7_checks_for_the_batch_thread_again_just_before_launching() {
  s=$(cat "$FACTORY_ROOT/skills/foreman/SKILL.md")
  assert_contains "$s" 'first `t3_thread_list` with `titleContains` set to that `title`'
  assert_contains "$s" 'skip this step (no launch, no `sent`)'
}

test_a_fire_that_requests_a_dispatch_skips_the_triage_scan_but_still_prints_its_requests() {
  fire_block '{"dispatch":{"id":"t3.7.1.1.d1"}}'
  assert_contains "$out" '{"dispatch":{"id":"t3.7.1.1.d1"}}'
  assert_contains "$out" '--- open PRs'
  case $out in *"--- triage"*) fail "triage ran in a fire that dispatched" ;; esac
  assert_not_called "sf-triage $REPO"
  [ ! -e "$T" ] || fail "$T was not removed"
}
