# shellcheck shell=sh
# shellcheck disable=SC2016 # jq programs in single quotes
# bin/sf-snapshot: the foreman's saved t3_thread_list pages become the thread snapshot, and the
# finished station threads with no result marker are listed (#155).

# shellcheck source=test/act_world.sh
. "$FACTORY_ROOT/test/act_world.sh"

D=t3.7.20261130000000.1.d1
D2=t3.7.20261130000000.3.d1

# row <threadId> <title> <status> [updatedAt] [lastMessage]
row() {
  jq -cn --arg i "$1" --arg t "$2" --arg s "$3" --arg u "${4:-2026-11-30T00:00:00Z}" --arg m "${5:-}" \
    '{threadId: $i, title: $t, status: $s, updatedAt: $u, model: "x"} + (if $m != "" then {lastMessage: $m} else {} end)'
}
# page <file> <total> <row>...: one t3_thread_list result.
page() {
  _pf=$TEST_TMP/$1 _pt=$2
  shift 2
  printf '%s\n' "$@" | jq -cs --argjson t "$_pt" '{projectId: "p1", threads: ., total: $t, nextCursor: null}' > "$_pf"
}
snap() { "$FACTORY_ROOT/bin/sf-snapshot" "$REPO" "$@"; }
# held <jq>: query the snapshot written.
held() { jq -r "$1" "$THREADS" | tr -d '\r'; }
# refused <message part> <page>...: exit 1, nothing on stdout, and no snapshot left.
refused() {
  _why=$1
  shift
  st=0
  out=$(snap "$@" 2> "$TEST_TMP/err") || st=$?
  assert_eq 1 "$st" "exit"
  assert_eq "" "$out" "stdout"
  assert_contains "$(cat "$TEST_TMP/err")" "$_why" "message"
  [ ! -f "$THREADS" ] || fail "a snapshot was left behind"
}

test_pages_become_one_snapshot_with_the_newest_row_of_a_repeated_thread() {
  world
  page a.json 3 "$(row t1 one running 2026-11-30T00:00:00Z)" "$(row t2 two idle 2026-11-30T00:00:00Z hello)"
  page b.json 3 "$(row t1 one completed 2026-11-30T01:00:00Z)" "$(row t3 three idle)"
  out=$(snap "$TEST_TMP/a.json" "$TEST_TMP/b.json" | tr -d '\r') || fail "exit $?"
  assert_eq "threads: 3 of 3" "$out" "stdout"
  assert_eq 3 "$(held .total)" "total"
  assert_eq "t1 completed null,t2 idle hello,t3 idle null" \
    "$(held '[.threads | sort_by(.id)[] | "\(.id) \(.status) \(.lastMessage)"] | join(",")')" "rows"
  assert_eq "id,lastMessage,status,title,updatedAt" "$(held '.threads[0] | keys | join(",")')" "row keys"
}

test_a_snapshot_cut_short_is_refused() {
  world
  rm -f "$THREADS"
  # The larger of two totals counts, so a late page can't lower it.
  page a.json 3 "$(row t1 one idle)"
  page b.json 2 "$(row t2 two idle)"
  refused "thread snapshot cut short: 2 of 3 threads" "$TEST_TMP/b.json" "$TEST_TMP/a.json"
}

test_a_page_that_is_not_a_thread_list_is_refused() {
  world
  rm -f "$THREADS"
  page good.json 1 "$(row t1 one idle)"
  echo 'Error: result exceeds maximum allowed tokens' > "$TEST_TMP/bad.json"
  refused "not a t3_thread_list result" "$TEST_TMP/good.json" "$TEST_TMP/bad.json"
  echo '{"projectId":"p1","total":1,"threads":[{"title":"no id","status":"idle","updatedAt":"x"}]}' > "$TEST_TMP/bad.json"
  refused "not a t3_thread_list result" "$TEST_TMP/bad.json"
  echo '{"projectId":"p2","total":1,"threads":[]}' > "$TEST_TMP/bad.json"
  refused "pages of more than one project" "$TEST_TMP/good.json" "$TEST_TMP/bad.json"
  refused "not a t3_thread_list result" "$TEST_TMP/missing.json"
}

test_a_failed_run_removes_an_earlier_snapshot() {
  world
  refused "thread snapshot cut short" "$(page a.json 2 "$(row t1 one idle)" && echo "$TEST_TMP/a.json")"
}

test_finished_station_threads_without_a_result_marker_are_listed() {
  world
  comment_as OWNER 7 "{\"kind\":\"result\",\"dispatch\":\"$D\",\"outcome\":\"succeeded\",\"body\":\"ok\"}"
  page a.json 6 \
    "$(row t1 "[$D] acme/app#7 intake" completed)" \
    "$(row t2 "[$D2] acme/app#7 build" idle)" \
    "$(row t3 "acme/app#7 verify [t3.7.20261130000000.5.d1]" completed)" \
    "$(row t4 "[t3.7.20261130000000.7.d1] acme/app#7 review" running)" \
    "$(row t5 "[t3.7.20261130000000.8.d1] acme/app#7 plan" failed)" \
    "$(row t6 "[WIP] notes about [$D2] in the middle" completed)"
  out=$(snap "$TEST_TMP/a.json" | tr -d '\r') || fail "exit $?"
  assert_eq "threads: 6 of 6
unposted 7 $D2 t2
unposted 7 t3.7.20261130000000.5.d1 t3" "$(printf '%s\n' "$out" | sort)" "stdout"
}

test_only_a_trusted_marker_on_the_dispatchs_own_issue_counts_as_posted() {
  world
  comment_as NONE 7 "{\"kind\":\"result\",\"dispatch\":\"$D\",\"outcome\":\"succeeded\"}"
  comment_as OWNER 8 "{\"kind\":\"result\",\"dispatch\":\"$D\",\"outcome\":\"succeeded\"}"
  page a.json 1 "$(row t1 "[$D] acme/app#7 intake" completed)"
  out=$(snap "$TEST_TMP/a.json" | tr -d '\r') || fail "exit $?"
  assert_contains "$out" "unposted 7 $D t1"
  # A result marker that no longer parses was still posted: posting again every fire would not mend it.
  comment_as OWNER 7 "{\"kind\":\"result\",\"dispatch\":\"$D\",\"outcome\":\"succeeded\",\"body\":\"\\^[\"}"
  out=$(snap "$TEST_TMP/a.json" | tr -d '\r') || fail "exit $?"
  assert_eq "threads: 1 of 1" "$out" "stdout after the unparsed marker"
}

test_comments_that_cannot_be_read_fail_and_leave_no_snapshot() {
  world
  GH_SIM_EMPTY=1
  export GH_SIM_EMPTY
  page a.json 1 "$(row t1 "[$D] acme/app#7 intake" completed)"
  rm -f "$THREADS"
  refused "issue comments of acme/app not read" "$TEST_TMP/a.json"
}

test_crlf_jq_does_not_change_the_output() {
  world
  page a.json 2 "$(row t1 "[$D] acme/app#7 intake" completed)" "$(row t2 "[$D] acme/app#7 intake" idle)"
  # shellcheck source=test/crlf_jq_test.sh
  . "$FACTORY_ROOT/test/crlf_jq_test.sh"
  want stdout "threads: 2 of 2
unposted 7 $D t2" "$(crlf_jq && snap "$TEST_TMP/a.json")"
}

test_bad_arguments_exit_2() {
  world
  st=0
  "$FACTORY_ROOT/bin/sf-snapshot" "$REPO" 2> /dev/null || st=$?
  assert_eq 2 "$st" "no pages"
  st=0
  FACTORY_T3_THREADS='' "$FACTORY_ROOT/bin/sf-snapshot" "$REPO" x.json 2> /dev/null || st=$?
  assert_eq 2 "$st" "no FACTORY_T3_THREADS"
}

# srow <threadId> <title> <status> <createdBy|-> <settled|->: a row with T3's createdBy and settled
# fields; `-` leaves a field out.
srow() {
  jq -cn --arg i "$1" --arg t "$2" --arg s "$3" --arg c "$4" --arg z "$5" \
    '{threadId: $i, title: $t, status: $s, updatedAt: "2026-11-30T00:00:00Z"}
      + (if $c != "-" then {createdBy: $c} else {} end) + (if $z != "-" then {settled: ($z == "true")} else {} end)'
}

test_a_finished_station_thread_with_a_posted_result_is_settled() {
  world
  comment_as OWNER 7 "{\"kind\":\"result\",\"dispatch\":\"$D\",\"outcome\":\"succeeded\",\"body\":\"ok\"}"
  comment_as OWNER 7 "{\"kind\":\"result\",\"dispatch\":\"$D2\",\"outcome\":\"failed\",\"body\":\"stop\"}"
  page a.json 2 \
    "$(srow t1 "[$D] acme/app#7 intake" completed agent false)" \
    "$(srow t2 "acme/app#7 build [$D2]" failed agent false)"
  out=$(snap "$TEST_TMP/a.json" | tr -d '\r') || fail "exit $?"
  assert_eq "threads: 2 of 2
settle 7 $D t1
settle 7 $D2 t2" "$out" "stdout"
}

test_no_thread_is_settled_unless_it_is_an_unsettled_finished_agent_station_thread_with_a_posted_result() {
  world
  comment_as OWNER 7 "{\"kind\":\"result\",\"dispatch\":\"$D\",\"outcome\":\"succeeded\",\"body\":\"ok\"}"
  # A result marker from someone outside the repo, or on another issue, is not a posted result.
  comment_as NONE 7 "{\"kind\":\"result\",\"dispatch\":\"$D2\",\"outcome\":\"succeeded\"}"
  comment_as OWNER 8 "{\"kind\":\"result\",\"dispatch\":\"$D2\",\"outcome\":\"succeeded\"}"
  page a.json 11 \
    "$(srow t1 "[$D] acme/app#7 intake" completed agent true)" \
    "$(srow t2 "[$D] acme/app#7 intake" completed user false)" \
    "$(srow t3 "[$D] acme/app#7 intake" completed - false)" \
    "$(srow t4 "[$D] acme/app#7 intake" completed agent -)" \
    "$(srow t5 "[$D] acme/app#7 intake" running agent false)" \
    "$(srow t6 "[$D] acme/app#7 intake" waiting agent false)" \
    "$(srow t7 "[$D2] acme/app#7 build" failed agent false)" \
    "$(srow t8 "factory triage: acme/app" waiting agent false)" \
    "$(srow t9 "factory triage: acme/app" completed agent false)" \
    "$(srow t10 "Run factory foreman for acme/app" completed agent false)" \
    "$(srow t11 "[WIP] notes about [$D] in the middle" completed agent false)"
  out=$(snap "$TEST_TMP/a.json" | tr -d '\r') || fail "exit $?"
  # Settled already, made by a person, fields missing, turn not over, no posted result, no station tag.
  assert_eq "threads: 11 of 11" "$out" "stdout"
}
