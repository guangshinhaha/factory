# shellcheck shell=sh
# shellcheck disable=SC2016 # sh code and fake scripts in single quotes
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
  mkdir -p "$TEST_TMP/ok"
  printf '#!/bin/sh\necho ok\n' > "$TEST_TMP/ok/gh"
  chmod +x "$TEST_TMP/ok/gh"
  PATH="$TEST_TMP/ok:$PATH"
  # A bound only this run uses ($$ differs per run), so another run's watchers never match.
  bound=$((10000 + $$ % 20000))
  SF_GH_TIMEOUT=$bound bounded 'gh a; gh b; gh c'
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  # Skipped where ps has no BSD options (Git Bash).
  ps -ax -o command= > "$TEST_TMP/ps" 2> /dev/null || return 0
  left=$(grep -c "sleep $bound\$" "$TEST_TMP/ps" || :)
  assert_eq 0 "$left" "sleeps left behind"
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
