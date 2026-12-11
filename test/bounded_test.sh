# shellcheck shell=sh
# shellcheck disable=SC2016 # sh code and fake scripts in single quotes
# shellcheck disable=SC2009 # BSD ps and grep: pgrep is missing in Git Bash
# lib/factory.sh run_bounded and the bounded gh: a hung gh ends after SF_GH_TIMEOUT seconds, on
# macOS too (no `timeout` command), and a normal call keeps its stdin, stdout and exit status.

# hung_gh: put a `gh` first on PATH that never returns.
hung_gh() {
  mkdir -p "$TEST_TMP/hang"
  printf '#!/bin/sh\nexec sleep 30\n' > "$TEST_TMP/hang/gh"
  chmod +x "$TEST_TMP/hang/gh"
  PATH="$TEST_TMP/hang:$PATH"
}

# bounded <sh code>: run it with lib/factory.sh sourced; stdout and stderr to $TEST_TMP/out and err.
bounded() {
  status=0
  env me=test sh -c ". '$FACTORY_ROOT/lib/factory.sh'; $1" > "$TEST_TMP/out" 2> "$TEST_TMP/err" || status=$?
}

test_a_hung_gh_is_killed_after_the_bound_and_exits_124() {
  hung_gh
  start=$(date +%s)
  SF_GH_TIMEOUT=1 bounded 'gh api repos/acme/app/issues/7/timeline --paginate'
  took=$(($(date +%s) - start))
  assert_eq 124 "$status" "exit status"
  assert_contains "$(cat "$TEST_TMP/err")" "timed out after 1s: command gh api repos/acme/app/issues/7/timeline"
  [ "$took" -lt 10 ] || fail "the hung call took ${took}s with a 1s bound"
}

test_a_hung_gh_in_a_capture_does_not_hold_the_capture_open() {
  hung_gh
  start=$(date +%s)
  SF_GH_TIMEOUT=1 bounded 'out=$(gh api x --paginate) || exit 7; echo "$out"'
  took=$(($(date +%s) - start))
  assert_eq 7 "$status" "exit status"
  [ "$took" -lt 10 ] || fail "the capture waited ${took}s for the orphaned sleep"
}

test_a_normal_gh_call_keeps_its_stdin_stdout_and_exit_status() {
  mkdir -p "$TEST_TMP/ok"
  printf '#!/bin/sh\nread -r line\necho "got:$line args:$*"\nexit 3\n' > "$TEST_TMP/ok/gh"
  chmod +x "$TEST_TMP/ok/gh"
  PATH="$TEST_TMP/ok:$PATH"
  bounded 'echo body | gh issue comment 7 --body-file -'
  assert_eq 3 "$status" "exit status"
  assert_eq "got:body args:issue comment 7 --body-file -" "$(cat "$TEST_TMP/out")" "stdout"
}

test_a_timeout_of_zero_turns_the_bound_off() {
  mkdir -p "$TEST_TMP/ok"
  printf '#!/bin/sh\nsleep 1\necho done\n' > "$TEST_TMP/ok/gh"
  chmod +x "$TEST_TMP/ok/gh"
  PATH="$TEST_TMP/ok:$PATH"
  SF_GH_TIMEOUT=0 bounded 'gh x'
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "done" "$(cat "$TEST_TMP/out")" "stdout"
}

test_a_hung_gh_makes_sf_state_fail_instead_of_hang() {
  hung_gh
  start=$(date +%s)
  status=0
  SF_GH_TIMEOUT=1 sh "$FACTORY_ROOT/bin/sf-state" acme/app > "$TEST_TMP/out" 2> "$TEST_TMP/err" || status=$?
  took=$(($(date +%s) - start))
  assert_eq 1 "$status" "exit status"
  assert_contains "$(cat "$TEST_TMP/err")" "sf-state: open issues not listed (gh issue list failed)"
  [ "$took" -lt 10 ] || fail "sf-state took ${took}s with a 1s bound"
}

test_a_bounded_call_leaves_no_sleep_behind() {
  ps -ax -o ppid= -o command= > /dev/null 2>&1 || return 0
  mkdir -p "$TEST_TMP/ok" "$TEST_TMP/shim"
  printf '#!/bin/sh\necho ok\n' > "$TEST_TMP/ok/gh"
  chmod +x "$TEST_TMP/ok/gh"
  # A `sleep` shim logs the pid of each sleep the watchers start, so only this test's own sleeps count:
  # other tests run in parallel and have sleeps of their own, briefly orphaned as their watchers end.
  real_sleep=$(command -v sleep)
  : > "$TEST_TMP/sleep.pids"
  printf '#!/bin/sh\necho $$ >> "%s"\nexec "%s" "$@"\n' "$TEST_TMP/sleep.pids" "$real_sleep" > "$TEST_TMP/shim/sleep"
  chmod +x "$TEST_TMP/shim/sleep"
  saved_path=$PATH
  PATH="$TEST_TMP/shim:$TEST_TMP/ok:$PATH"
  bounded "i=0; while [ \$i -lt 20 ]; do run_bounded 5000 $real_sleep 0.2; i=\$((i + 1)); done"
  PATH=$saved_path
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  [ -s "$TEST_TMP/sleep.pids" ] || fail "the watchers started no sleep through the shim"
  # run_bounded returns only after its watcher ended, and the watcher reaps its sleep first: none is alive now.
  alive=$(
    n=0
    while read -r pid; do
      if kill -0 "$pid" 2> /dev/null; then n=$((n + 1)); fi
    done < "$TEST_TMP/sleep.pids"
    echo "$n"
  )
  [ "$alive" -eq 0 ] || fail "20 calls left $alive of their sleeps alive after the call returned"
}

test_a_command_that_exits_143_itself_is_not_a_timeout() {
  bounded 'run_bounded 5 sh -c "exit 143"'
  assert_eq 143 "$status" "exit status"
  assert_eq "" "$(cat "$TEST_TMP/err")" "stderr"
}

test_a_timeout_prints_no_job_control_noise() {
  bounded 'run_bounded 1 sleep 20'
  assert_eq 124 "$status" "exit status"
  assert_eq "timed out after 1s: sleep 20" "$(cat "$TEST_TMP/err")" "stderr"
}

test_the_callers_fd_9_survives_a_bounded_call() {
  bounded "exec 9> '$TEST_TMP/nine'; run_bounded 5 echo x; echo after >&9"
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "after" "$(cat "$TEST_TMP/nine")" "write to the caller's fd 9"
}

test_a_term_to_the_caller_takes_the_watcher_down() {
  ps -ax -o command= > /dev/null 2>&1 || return 0
  tok="tok$$x$(date +%s)"
  env me=test sh -c ". '$FACTORY_ROOT/lib/factory.sh'; run_bounded 40 sleep 41; : $tok" > /dev/null 2>&1 &
  caller=$!
  sleep 1
  kill -TERM "$caller"
  wait "$caller" 2> /dev/null || :
  sleep 3
  left=$(ps -ax -o command= | grep -c "[t]${tok#t}" || :)
  pkill -f 'sleep 41' 2> /dev/null || :
  assert_eq 0 "$left" "processes left from the killed caller"
}

test_the_callers_fds_3_and_4_survive_a_bounded_call() {
  mkdir -p "$TEST_TMP/ok"
  printf '#!/bin/sh\necho ok\n' > "$TEST_TMP/ok/gh"
  chmod +x "$TEST_TMP/ok/gh"
  PATH="$TEST_TMP/ok:$PATH"
  printf 'one\ntwo\n' > "$TEST_TMP/lines"
  bounded "exec 3< '$TEST_TMP/lines'; read -r a <&3; gh x > /dev/null; read -r b <&3; echo \"\$a \$b\""
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "one two" "$(cat "$TEST_TMP/out")" "lines read around a bounded call"
}

test_a_closed_stdin_does_not_kill_the_caller() {
  mkdir -p "$TEST_TMP/ok"
  printf '#!/bin/sh\necho ok\n' > "$TEST_TMP/ok/gh"
  chmod +x "$TEST_TMP/ok/gh"
  PATH="$TEST_TMP/ok:$PATH"
  bounded 'gh x <&-; echo after'
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "ok
after" "$(cat "$TEST_TMP/out")" "output"
}
