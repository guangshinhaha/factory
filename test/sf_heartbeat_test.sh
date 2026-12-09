# shellcheck shell=sh
# bin/sf-heartbeat: the foreman's interval from what is in flight (#161). Its inputs are files the
# fire wrote (sf-state's summary, the thread snapshot, the requests); the schedule request goes
# through the orch seam, faked by test/fakes/orch-fake.sh in a copy of the plugin.

ID=st_1
PROMPT="Run the factory foreman for acme/app: invoke the factory:foreman skill with the argument acme/app, in the repo's main checkout at /w/app."

# world: no Run, no PR, no action, no thread, no request; the fake seam accepts any schedule request.
world() {
  FAKE_FIXTURES=$TEST_TMP/fx
  export FAKE_FIXTURES
  mkdir -p "$FAKE_FIXTURES/orch" "$TEST_TMP/plugin/bin" "$TEST_TMP/plugin/lib"
  cp "$FACTORY_ROOT/bin/sf-heartbeat" "$TEST_TMP/plugin/bin/"
  cp "$FACTORY_ROOT/lib/factory.sh" "$FACTORY_ROOT/lib/orch.sh" "$TEST_TMP/plugin/lib/"
  cp "$FACTORY_ROOT/test/fakes/orch-fake.sh" "$TEST_TMP/plugin/lib/orch-t3.sh"
  FACTORY_STATE_SUMMARY=$TEST_TMP/summary.json FACTORY_T3_THREADS=$TEST_TMP/threads.json
  FACTORY_T3_REQUESTS=$TEST_TMP/requests.jsonl
  export FACTORY_STATE_SUMMARY FACTORY_T3_THREADS FACTORY_T3_REQUESTS
  summary 0 0 0
  threads
  accepts 180000 3600000
  accepts 3600000 180000
  accepts 600000 3600000
  accepts 600000 180000
}
# summary <live> <checks> <acts>: what sf-state wrote.
summary() { printf '{"free":2,"starts":0,"live":%s,"checks":%s,"acts":%s}\n' "$1" "$2" "$3" > "$FACTORY_STATE_SUMMARY"; }
# threads <title>:<status>...: the snapshot.
threads() {
  for t in "$@"; do printf '%s\n' "$t"; done \
    | jq -Rcs 'split("\n") | map(select(. != "") | capture("^(?<title>.*):(?<status>[a-z_]+)$")) | to_entries
      | map(.value + {id: "th\(.key)", updatedAt: "2026-12-01T00:00:00Z", lastMessage: null})
      | {total: length, threads: .}' > "$FACTORY_T3_THREADS"
}
# accepts <everyMs> <was>: the fake seam's reply to that schedule request.
accepts() { fixture orch schedule-set "$ID" "$1" "$2" - < /dev/null; }
# beat <everyMs now>: run sf-heartbeat on the prompt with its id and interval line.
beat() { printf '%s\n\nscheduled task %s, every %s ms\n' "$PROMPT" "$ID" "$1" | sh "$TEST_TMP/plugin/bin/sf-heartbeat"; }

test_a_live_run_sets_3_minutes() {
  world
  summary 1 0 0
  out=$(beat 3600000 | tr -d '\r') || fail "exit $?"
  assert_eq "heartbeat: every 180000 ms, was 3600000 (1 live Run(s)): requested" "$out" "stdout"
  assert_called "orch schedule-set $ID 180000 3600000 -"
  assert_eq "$PROMPT

scheduled task $ID, every 180000 ms" "$(fake_stdin)" "new prompt"
}

test_an_idle_repo_sets_60_minutes() {
  world
  # The foreman's own thread is running, and finished station threads are over: neither is in flight.
  threads "foreman acme/app:running" "[t3.7.20261201000000.1.d1] acme/app#7 build:completed" \
    "acme/app#7 review [t3.7.20261201000000.2.d1]:idle" "[t3.8.20261201000000.1.d1] acme/app#8 build:failed"
  printf '%s\n' '{"stop":{"dispatch":"t3.8.20261201000000.1.d1","thread":"th3","title_prefix":"[t3.8.20261201000000.1.d1]"}}' > "$FACTORY_T3_REQUESTS"
  out=$(beat 180000 | tr -d '\r') || fail "exit $?"
  assert_eq "heartbeat: every 3600000 ms, was 180000 (nothing in flight): requested" "$out" "stdout"
  assert_called "orch schedule-set $ID 3600000 180000 -"
  assert_contains "$(fake_stdin)" "scheduled task $ID, every 3600000 ms"
}

test_a_pending_check_or_an_unfinished_action_sets_3_minutes() {
  for case in checks acts; do
    (
      world
      case $case in
        checks) summary 0 1 0; threads "[t3.7.20261201000000.1.d1] acme/app#7 build:running" ;;
        acts) summary 0 0 2; threads "[t3.7.20261201000000.1.d1] acme/app#7 build:running" ;;
      esac
      out=$(beat 3600000 | tr -d '\r') || fail "$case: exit $?"
      assert_contains "$out" "heartbeat: every 180000 ms, was 3600000 (" "$case"
      assert_called "orch schedule-set $ID 180000 3600000 -"
    ) || exit 1
  done
}

# A station that finishes wakes the foreman (#164), so while stations are all that is in flight the
# timer is a backstop: 10 minutes (#167).
test_a_running_station_or_a_dispatch_this_fire_sets_10_minutes() {
  for case in thread oldthread dispatch liverun; do
    (
      world
      case $case in
        thread) summary 1 0 0; threads "[t3.7.20261201000000.1.d1] acme/app#7 build:running" ;;
        oldthread) summary 1 0 0; threads "acme/app#7 review [t3.7.20261201000000.2.d1]:starting" ;;
        dispatch)
          summary 1 0 1
          printf '%s\n' '{"dispatch":{"id":"t3.7.20261201000000.1.d1","title":"[t3.7.20261201000000.1.d1] acme/app#7 build"}}' > "$FACTORY_T3_REQUESTS"
          ;;
        liverun) summary 1 0 0; threads "[t3.7.20261201000000.1.d1] acme/app#7 build:running"; accepts 600000 180000 ;;
      esac
      from=3600000
      [ "$case" != liverun ] || from=180000
      out=$(beat "$from" | tr -d '\r') || fail "$case: exit $?"
      assert_contains "$out" "heartbeat: every 600000 ms, was $from (" "$case"
      assert_called "orch schedule-set $ID 600000 $from -"
    ) || exit 1
  done
}

# Something a completion does not announce keeps 3 minutes: a live Run with no station running, an
# action beyond the fire's dispatches, a pending check beside a running station.
test_what_no_completion_announces_stays_at_3_minutes() {
  world
  summary 1 0 0
  threads "[t3.7.20261201000000.1.d1] acme/app#7 build:completed"
  out=$(beat 180000 | tr -d '\r') || fail "exit $?"
  assert_eq "heartbeat: every 180000 ms, unchanged (1 live Run(s))" "$out" "live Run, no station running"
  summary 1 0 2
  threads "[t3.7.20261201000000.1.d1] acme/app#7 build:running"
  printf '%s\n' '{"dispatch":{"id":"t3.7.20261201000000.2.d1","title":"[t3.7.20261201000000.2.d1] acme/app#8 build"}}' > "$FACTORY_T3_REQUESTS"
  out=$(beat 180000 | tr -d '\r') || fail "exit $?"
  assert_contains "$out" "heartbeat: every 180000 ms, unchanged (" "two actions, one dispatch"
  summary 1 1 0
  rm -f "$FACTORY_T3_REQUESTS"
  out=$(beat 180000 | tr -d '\r') || fail "exit $?"
  assert_contains "$out" "heartbeat: every 180000 ms, unchanged (" "pending check beside a running station"
  assert_eq 0 "$(count_calls "orch schedule-set")" "schedule requests"
}

test_an_unchanged_interval_makes_no_call() {
  world
  summary 1 0 0
  out=$(beat 180000 | tr -d '\r') || fail "exit $?"
  assert_eq "heartbeat: every 180000 ms, unchanged (1 live Run(s))" "$out" "busy"
  threads "[t3.7.20261201000000.1.d1] acme/app#7 build:running"
  out=$(beat 600000 | tr -d '\r') || fail "exit $?"
  assert_eq "heartbeat: every 600000 ms, unchanged (1 live Run(s), 1 station thread(s) running)" "$out" "waiting on a station"
  threads
  summary 0 0 0
  out=$(beat 3600000 | tr -d '\r') || fail "exit $?"
  assert_eq "heartbeat: every 3600000 ms, unchanged (nothing in flight)" "$out" "idle"
  assert_eq 0 "$(count_calls "orch schedule-set")" "schedule requests"
}

test_a_failed_schedule_call_keeps_the_previous_interval_and_says_so() {
  world
  summary 1 0 0
  fixture orch schedule-set "$ID" 180000 3600000 - < /dev/null
  fixture_exit 1 "orch-t3: request not written"
  st=0
  out=$(beat 3600000 2> "$TEST_TMP/err") || st=$?
  assert_eq 1 "$st" "exit"
  assert_eq "" "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "sf-heartbeat: schedule request not written; the schedule stays at 3600000 ms"
}

# The two repos scheduled before #161 have no id line: no request, and the line says why.
test_a_prompt_without_an_id_and_interval_is_not_adapted() {
  world
  summary 1 0 0
  for p in "$PROMPT" "$PROMPT
scheduled task st 1, every 180000 ms" "$PROMPT
scheduled task $ID, every 3 min" "scheduled task $ID, every 180000 ms
more text"; do
    out=$(printf '%s\n' "$p" | sh "$TEST_TMP/plugin/bin/sf-heartbeat" | tr -d '\r') || fail "exit $?"
    assert_eq "heartbeat: not adapted: the prompt names no scheduled task and interval; the schedule stays as it is" "$out" "[$p]"
  done
  assert_eq 0 "$(count_calls "orch schedule-set")" "schedule requests"
}

# The prompt is written back as the task's next one, so one that no longer runs the foreman (cut to
# its last line, or retyped) is never written: the factory would stop without a word.
test_a_prompt_that_does_not_run_the_foreman_is_not_written_back() {
  world
  summary 0 0 0
  for p in "scheduled task $ID, every 180000 ms" "

scheduled task $ID, every 180000 ms" "Run the factory foreman for acme/app.

scheduled task $ID, every 180000 ms"; do
    out=$(printf '%s\n' "$p" | sh "$TEST_TMP/plugin/bin/sf-heartbeat" | tr -d '\r') || fail "exit $?"
    assert_eq "heartbeat: not adapted: the prompt does not run factory:foreman before its scheduled task line; the schedule stays as it is" "$out" "[$p]"
  done
  assert_eq 0 "$(count_calls "orch schedule-set")" "schedule requests"
}

test_a_missing_or_bad_input_requests_nothing() {
  world
  rm -f "$FACTORY_STATE_SUMMARY"
  st=0
  beat 180000 > /dev/null 2> "$TEST_TMP/err" || st=$?
  assert_eq 1 "$st" "exit with no summary"
  assert_contains "$(cat "$TEST_TMP/err")" "sf-state summary not read"
  echo '{"free":2,"starts":0}' > "$FACTORY_STATE_SUMMARY"
  st=0
  beat 180000 > /dev/null 2> "$TEST_TMP/err" || st=$?
  assert_eq 1 "$st" "exit with a summary from before #161"
  summary 0 0 0
  echo 'not json' > "$FACTORY_T3_THREADS"
  st=0
  beat 180000 > /dev/null 2> "$TEST_TMP/err" || st=$?
  assert_eq 1 "$st" "exit with a bad snapshot"
  assert_contains "$(cat "$TEST_TMP/err")" "thread snapshot not read: $FACTORY_T3_THREADS; the schedule stays at 180000 ms"
  assert_eq 0 "$(count_calls "orch schedule-set")" "schedule requests"
  st=0
  printf '%s\n' "$PROMPT" | sh "$TEST_TMP/plugin/bin/sf-heartbeat" extra > /dev/null 2>&1 || st=$?
  assert_eq 2 "$st" "exit with an argument"
}

# The real seam: one schedule request line, the interval and the prompt set together.
test_the_t3_seam_writes_one_schedule_request() {
  world
  summary 0 0 0
  for _ in 1 2; do
    printf '%s\n\nscheduled task %s, every 900000 ms\n' "$PROMPT" "$ID" | sh "$FACTORY_ROOT/bin/sf-heartbeat" > /dev/null \
      || fail "sf-heartbeat failed"
  done
  assert_eq 1 "$(grep -c . "$FACTORY_T3_REQUESTS")" "request lines"
  assert_eq "$ID 3600000 900000" "$(jq -r '.schedule | "\(.scheduledTaskId) \(.everyMs) \(.was)"' "$FACTORY_T3_REQUESTS" | tr -d '\r')" "request"
  assert_eq "$PROMPT

scheduled task $ID, every 3600000 ms" "$(jq -r .schedule.prompt "$FACTORY_T3_REQUESTS" | tr -d '\r')" "prompt"
}
