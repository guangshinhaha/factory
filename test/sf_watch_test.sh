# shellcheck shell=sh
# sf-watch: the foreman's stall watchdog (#207). gh and the gantry gates are faked; sf-ship and
# sf-state are stubs in a copy of the plugin (sf-watch finds its siblings next to itself). The repo
# is acme/app; a real git repo with a worktree on branch app-7 stands in for the factory's checkout.

REPO=acme/app
HEAD7=
PRQ=number,headRefName,headRefOid,isDraft,isCrossRepository,updatedAt,statusCheckRollup

# ago <seconds>: the UTC time that long ago.
ago() { jq -nr --argjson s "$1" 'now - $s | floor | todate'; }
today() { jq -nr 'now | todate[0:10]'; }

# world: no PRs, no ready issues, the daily line already posted today, sf-ship and sf-state stubbed.
world() {
  FAKE_FIXTURES=$TEST_TMP/fx
  export FAKE_FIXTURES
  mkdir -p "$FAKE_FIXTURES/gh" "$FAKE_FIXTURES/gantry-verdict-check" "$TEST_TMP/plugin/bin" "$TEST_TMP/plugin/lib" "$TEST_TMP/main"
  cp "$FACTORY_ROOT/bin/sf-watch" "$TEST_TMP/plugin/bin/"
  cp "$FACTORY_ROOT/lib/factory.sh" "$TEST_TMP/plugin/lib/"
  git_world
  HEAD7=$(git -C "$TEST_TMP/wt7" rev-parse HEAD)
  ship_says 'MERGED abc123' 0
  state_says '[]' 2
  prs '[]'
  ready '[]'
  known_issue 'factory: daily status' 99
  known_issue 'foreman stall: merge' 50
  known_issue 'foreman stall: draft' 51
  known_issue 'foreman stall: ci' 52
  known_issue 'foreman stall: idle' 53
  daily_comments "[$(daily_marker "$(today)")]"
  merged_prs '[]'
  cd "$TEST_TMP/main" || fail "main checkout not entered"
}

# git_world: a main checkout with a worktree on branch app-7, as the factory leaves one.
git_world() {
  (
    cd "$TEST_TMP/main" || exit 1
    git init -q . && git -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m init
    git worktree add -q -b app-7 "$TEST_TMP/wt7"
  ) > /dev/null 2>&1 || fail "git world not built"
}

# shellcheck disable=SC2016 # the stub's text is written literally
ship_says() {
  printf '#!/bin/sh\necho "sf-ship $*" >> "$FAKE_LOG"\nprintf "%%s\\n" %s\nexit %s\n' "'$1'" "$2" > "$TEST_TMP/plugin/bin/sf-ship"
  chmod +x "$TEST_TMP/plugin/bin/sf-ship"
}
# state_says <actions json> <free>
# shellcheck disable=SC2016 # the stub's text is written literally
state_says() {
  printf '#!/bin/sh\necho "sf-state $*" >> "$FAKE_LOG"\nprintf "{\\"free\\":%s}\\n" %s > "$FACTORY_STATE_SUMMARY"\necho %s\n' "$2" "$2" "'$1'" > "$TEST_TMP/plugin/bin/sf-state"
  chmod +x "$TEST_TMP/plugin/bin/sf-state"
}

prs() { printf '%s\n' "$1" | fixture gh pr list -R "$REPO" --state open --json "$PRQ"; }
ready() { printf '%s\n' "$1" | fixture gh issue list -R "$REPO" --state open --label ready --limit 100 --json number,updatedAt,labels; }
# lookup <title> <json>: what the search for that exact title returns.
lookup() { printf '%s\n' "$2" | fixture gh issue list -R "$REPO" --state all --search "\"$1\" in:title" --limit 20 --json number,title,authorAssociation; }
known_issue() { lookup "$1" "[{\"number\":$2,\"title\":\"$1\",\"authorAssociation\":\"OWNER\"}]"; }
merged_prs() { printf '%s\n' "$1" | fixture gh pr list -R "$REPO" --state merged --limit 200 --json number,createdAt,mergedAt; }
daily_comments() { printf '%s\n' "$1" | fixture gh api "repos/$REPO/issues/99/comments" --paginate; }
daily_marker() {
  printf '{"author_association":"OWNER","body":"factory: daily\\n\\n<!-- factory:{\\"kind\\":\\"daily\\",\\"day\\":\\"%s\\"} -->"}' "$1"
}
# timeline <issue> <marker comments json>
timeline() { printf '%s\n' "$2" | fixture gh api "repos/$REPO/issues/$1/timeline" --paginate; }
stall_comment() {
  printf '[{"event":"commented","created_at":"2026-12-09T00:00:00Z","author_association":"OWNER","body":"x\\n\\n<!-- factory:{\\"kind\\":\\"stall\\",\\"class\\":\\"%s\\",\\"head\\":\\"%s\\",\\"action\\":\\"%s\\"} -->"}]' "$1" "$2" "$3"
}
accepts_comment() { fixture gh issue comment "$1" -R "$REPO" --body-file - < /dev/null; }

# pr <n> <draft> <updated secs ago> <checks json>: a PR on app-<n> at HEAD7.
pr() {
  jq -nc --argjson n "$1" --argjson d "$2" --arg at "$(ago "$3")" --arg h "$HEAD7" --argjson c "$4" \
    '{number: $n, headRefName: "app-\($n)", headRefOid: $h, isDraft: $d, isCrossRepository: false, updatedAt: $at, statusCheckRollup: $c}'
}
GREEN='[{"status":"COMPLETED","conclusion":"SUCCESS","name":"ci"}]'
RED='[{"status":"COMPLETED","conclusion":"FAILURE","name":"ci"}]'
ready_issue() { printf '[{"number":%s,"updatedAt":"%s","labels":[]}]' "$1" "$(ago "$2")"; }
verdict_pass() { fixture gantry-verdict-check --pr 7 --repo "$REPO" --no-label < /dev/null; }
verdict_none() { fixture gantry-verdict-check --pr 7 --repo "$REPO" --no-label < /dev/null; fixture_exit 1 'no verdict at head'; }

watch() { FACTORY_STATE_SUMMARY=$TEST_TMP/summary.json sh "$TEST_TMP/plugin/bin/sf-watch" --repo "$REPO"; }

# stalled_green: PR 7 green, verified at its head, idle for 2 hours, on ready issue 7.
# reviewed: a trusted review comment naming the head, as the review station posts it.
reviewed() {
  printf '[{"author_association":"OWNER","body":"Covered: x\\nFindings: none\\nhead %s"}]\n' "${1:-$HEAD7}" | fixture gh api "repos/$REPO/issues/7/comments" --paginate
}
gate_passes() { fixture gantry-gate-evidence < /dev/null; }
stalled_green() {
  reviewed
  gate_passes
  prs "[$(pr 7 false 7200 "$GREEN")]"
  ready "$(ready_issue 7 7200)"
  verdict_pass
  timeline 7 '[]'
  accepts_comment 7
  fixture gh issue create -R "$REPO" --title "foreman stall: merge" --body-file - < /dev/null
}

test_a_green_verified_pr_unmerged_over_an_hour_gets_the_pinned_merge_and_one_marker() {
  world
  stalled_green
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?: $(cat "$TEST_TMP/out")"
  assert_called "sf-ship --repo $REPO 7 7"
  assert_eq 1 "$(count_calls "gh issue comment 7 -R $REPO")" "stall comments"
  assert_contains "$(fake_stdin)" '"kind":"stall","class":"merge"'
  assert_contains "$(fake_stdin)" "$HEAD7"
}

test_a_pr_younger_than_an_hour_is_left_alone() {
  world
  prs "[$(pr 7 false 600 "$GREEN")]"
  ready "$(ready_issue 7 600)"
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  assert_eq 0 "$(count_calls sf-ship)" "sf-ship calls"
  assert_eq 0 "$(count_calls 'gh issue comment')" "comments"
}

test_a_pr_with_no_verdict_at_its_head_is_not_shipped() {
  world
  stalled_green
  verdict_none
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  assert_eq 0 "$(count_calls sf-ship)" "sf-ship calls"
}

test_a_pr_the_merge_rules_hold_is_parked_and_the_watchdog_never_merges_itself() {
  world
  stalled_green
  ship_says 'PARKED' 0
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  assert_called "sf-ship --repo $REPO 7 7"
  assert_eq 0 "$(count_calls 'gh pr merge')" "gh pr merge calls"
  assert_contains "$(fake_stdin)" '"action":"parked"'
  assert_contains "$(fake_stdin)" 'merge rules'
}

test_a_merge_stall_already_reported_at_this_head_posts_nothing_more() {
  world
  stalled_green
  ship_says 'RETRY: checks pending' 2
  timeline 7 "$(stall_comment merge "$HEAD7" reported)"
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  assert_eq 0 "$(count_calls "gh issue comment 7")" "comments"
}

test_a_pr_in_another_repo_s_fork_is_never_watched() {
  world
  prs "[$(pr 7 false 7200 "$GREEN" | jq -c '.isCrossRepository = true')]"
  ready "$(ready_issue 7 7200)"
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  assert_eq 0 "$(count_calls sf-ship)" "sf-ship calls"
}

# ---- red CI --------------------------------------------------------------------------------------

red_pr() {
  prs "[$(pr 7 false 7200 "$RED")]"
  ready "$(ready_issue 7 7200)"
  timeline 7 '[]'
  accepts_comment 7
  fixture gh issue create -R "$REPO" --title "foreman stall: ci" --body-file - < /dev/null
  printf '[{"databaseId":555,"attempt":%s,"conclusion":"failure"}]\n' "$1" | fixture gh run list -R "$REPO" --commit "$HEAD7" --json databaseId,attempt,conclusion
  printf '%s\n' "$2" | fixture gh run view 555 -R "$REPO" --log-failed
  fixture gh run rerun 555 -R "$REPO" --failed < /dev/null
}

test_a_flaky_red_ci_failure_gets_one_rerun() {
  world
  red_pr 1 "$(printf 'check\tSet up job\t2026-12-10T00:00:00Z The runner has received a shutdown signal')"
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?: $(cat "$TEST_TMP/out")"
  assert_called "gh run rerun 555 -R $REPO --failed"
  assert_contains "$(fake_stdin)" '"class":"ci","head":"'"$HEAD7"'","action":"rerun"'
}

test_a_real_red_ci_failure_gets_no_rerun_and_is_reported_once() {
  world
  red_pr 1 "$(printf 'check\tRun tests\t2026-12-10T00:00:00Z test_foo: expected 3, got 4')"
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?: $(cat "$TEST_TMP/out")"
  assert_eq 0 "$(count_calls 'gh run rerun')" "reruns"
  assert_contains "$(fake_stdin)" '"action":"reported"'
}

test_a_flaky_looking_failure_that_already_had_a_rerun_gets_no_second_one() {
  world
  red_pr 2 "$(printf 'check\tSet up job\t2026-12-10T00:00:00Z The runner has received a shutdown signal')"
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?: $(cat "$TEST_TMP/out")"
  assert_eq 0 "$(count_calls 'gh run rerun')" "reruns"
}

# ---- draft PR with finished work -----------------------------------------------------------------

draft_pr() {
  prs "[$(pr 7 true 7200 '[]')]"
  ready "$(ready_issue 7 7200)"
  verdict_pass
  timeline 7 '[]'
  accepts_comment 7
  fixture gh issue create -R "$REPO" --title "foreman stall: draft" --body-file - < /dev/null
  fixture gh pr ready 7 -R "$REPO" < /dev/null
  fixture gh workflow run ci.yml -R "$REPO" --ref app-7 < /dev/null
}

test_a_finished_draft_pr_is_marked_ready_and_ci_is_triggered_when_none_ran() {
  world
  draft_pr
  printf '[]\n' | fixture gh run list -R "$REPO" --commit "$HEAD7" --json databaseId
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?: $(cat "$TEST_TMP/out")"
  assert_called "gh pr ready 7 -R $REPO"
  assert_called "gh workflow run ci.yml -R $REPO --ref app-7"
  assert_contains "$(fake_stdin)" '"class":"draft"'
}

test_a_draft_pr_whose_ci_already_ran_is_marked_ready_without_a_new_run() {
  world
  draft_pr
  printf '[{"databaseId":9}]\n' | fixture gh run list -R "$REPO" --commit "$HEAD7" --json databaseId
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  assert_called "gh pr ready 7 -R $REPO"
  assert_eq 0 "$(count_calls 'gh workflow run')" "workflow runs"
}

test_a_draft_pr_with_no_verdict_is_work_in_progress_and_left_alone() {
  world
  draft_pr
  verdict_none
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  assert_eq 0 "$(count_calls 'gh pr ready')" "ready calls"
}

# ---- ready issue nothing started -----------------------------------------------------------------

idle_issue() {
  ready "$(ready_issue 8 7200)"
  timeline 8 '[]'
  accepts_comment 8
  fixture gh issue create -R "$REPO" --title "foreman stall: idle" --body-file - < /dev/null
}

test_a_ready_issue_with_a_free_slot_and_no_dispatch_over_an_hour_gets_its_reason_once() {
  world
  idle_issue
  state_says '[{"action":"hold","issue":8,"reason":"depends on open #5"}]' 2
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?: $(cat "$TEST_TMP/out")"
  assert_eq 1 "$(count_calls "gh issue comment 8 -R $REPO")" "comments"
  assert_contains "$(fake_stdin)" 'depends on open #5'
  # The next fire sees the marker and says nothing.
  timeline 8 "$(stall_comment idle '' reported)"
  : > "$FAKE_LOG"
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  assert_eq 0 "$(count_calls 'gh issue comment')" "comments on the second fire"
}

test_a_ready_issue_with_no_free_slot_is_not_a_stall() {
  world
  idle_issue
  state_says '[]' 0
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  assert_eq 0 "$(count_calls 'gh issue comment')" "comments"
}

test_a_ready_issue_that_sf_state_starts_is_not_reported_before_the_hour() {
  world
  ready "$(ready_issue 8 600)"
  state_says '[{"action":"start","issue":8}]' 1
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  assert_eq 0 "$(count_calls 'gh issue comment')" "comments"
}

# ---- the root cause issue and the daily line -----------------------------------------------------

test_a_class_seen_for_the_first_time_files_exactly_one_issue() {
  world
  stalled_green
  lookup 'foreman stall: merge' '[]'
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?: $(cat "$TEST_TMP/out")"
  assert_eq 1 "$(count_calls "gh issue create -R $REPO --title foreman stall: merge")" "root cause issues"
}

test_a_class_that_already_has_its_issue_files_none() {
  world
  stalled_green
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  assert_eq 0 "$(count_calls 'gh issue create')" "issues created"
}

test_the_daily_line_is_posted_once_a_day_with_merged_median_and_stalled() {
  world
  daily_comments '[]'
  accepts_daily=1
  fixture gh issue comment 99 -R "$REPO" --body-file - < /dev/null
  t=$(today)
  merged_prs "[{\"number\":1,\"createdAt\":\"${t}T01:00:00Z\",\"mergedAt\":\"${t}T02:00:00Z\"},{\"number\":2,\"createdAt\":\"${t}T01:00:00Z\",\"mergedAt\":\"${t}T05:00:00Z\"},{\"number\":3,\"createdAt\":\"2020-01-01T00:00:00Z\",\"mergedAt\":\"2020-01-01T01:00:00Z\"}]"
  : "$accepts_daily"
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?: $(cat "$TEST_TMP/out")"
  assert_eq 1 "$(count_calls "gh issue comment 99 -R $REPO")" "daily comments"
  assert_contains "$(fake_stdin)" 'merged today: 2'
  assert_contains "$(fake_stdin)" 'median open-to-merge: 2h 30m'
  assert_contains "$(fake_stdin)" "\"kind\":\"daily\",\"day\":\"$t\""
}

test_the_daily_line_is_not_posted_twice_in_a_day() {
  world
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  assert_eq 0 "$(count_calls 'gh issue comment')" "comments"
}

test_the_daily_line_creates_its_issue_when_none_exists() {
  world
  lookup 'factory: daily status' '[]'
  printf 'https://github.com/%s/issues/99\n' "$REPO" | fixture gh issue create -R "$REPO" --title "factory: daily status" --body-file -
  daily_comments '[]'
  fixture gh issue comment 99 -R "$REPO" --body-file - < /dev/null
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?: $(cat "$TEST_TMP/out")"
  assert_eq 1 "$(count_calls "gh issue create -R $REPO --title factory: daily status")" "daily issue creations"
}

# ---- the watchdog never causes a stop (review of #208) ------------------------------------------------

# ship_stops: a sf-ship that behaves as the real one does when a precondition fails: it runs sf-stop.
# shellcheck disable=SC2016 # the stub's text is written literally
ship_stops() {
  printf '#!/bin/sh\necho "sf-ship $*" >> "$FAKE_LOG"\necho "sf-stop $*" >> "$FAKE_LOG"\necho "STOPPED: stub"\nexit 1\n' > "$TEST_TMP/plugin/bin/sf-ship"
  chmod +x "$TEST_TMP/plugin/bin/sf-ship"
}
never_stopped() {
  assert_eq 0 "$(count_calls 'sf-ship')" "sf-ship calls"
  assert_eq 0 "$(count_calls 'sf-stop')" "sf-stop calls"
}

test_a_verified_pr_whose_review_comment_is_not_posted_yet_is_not_shipped_so_the_issue_is_not_stopped() {
  world
  stalled_green
  ship_stops
  printf '[]\n' | fixture gh api "repos/$REPO/issues/7/comments" --paginate
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  never_stopped
}

test_a_review_comment_naming_another_head_does_not_count() {
  world
  stalled_green
  ship_stops
  reviewed deadbeef
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  never_stopped
}

# A review that found something is the DAG's to act on (a fix round); the watchdog never merges past it, even
# with a PASS verdict at the head, because review and verify run in parallel.
test_a_review_with_findings_at_the_head_is_not_shipped() {
  world
  stalled_green
  ship_stops
  printf '[{"author_association":"OWNER","body":"Covered: x\\nFindings:\\n1. a blocking bug\\nhead %s"}]\n' "$HEAD7" | fixture gh api "repos/$REPO/issues/7/comments" --paginate
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  never_stopped
}

test_a_review_that_says_findings_none_with_trailing_text_still_ships() {
  world
  stalled_green
  printf '[{"author_association":"OWNER","body":"Covered: x\\nFindings: none.\\nhead %s"}]\n' "$HEAD7" | fixture gh api "repos/$REPO/issues/7/comments" --paginate
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  assert_called "sf-ship --repo $REPO 7 7"
}

test_a_dirty_worktree_is_not_shipped_so_the_issue_is_not_stopped() {
  world
  stalled_green
  ship_stops
  : > "$TEST_TMP/wt7/untracked"
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  never_stopped
}

test_a_worktree_behind_the_pr_head_is_not_shipped_so_the_issue_is_not_stopped() {
  world
  stalled_green
  ship_stops
  git -C "$TEST_TMP/wt7" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m moved
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  never_stopped
}

test_a_failing_evidence_gate_is_not_shipped_so_the_issue_is_not_stopped() {
  world
  stalled_green
  ship_stops
  fixture gantry-gate-evidence < /dev/null
  fixture_exit 1 'gate failed'
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  never_stopped
}

test_an_owner_held_pr_is_not_shipped_again_once_its_parked_marker_is_at_this_head() {
  world
  stalled_green
  timeline 7 "$(stall_comment merge "$HEAD7" parked)"
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?"
  assert_eq 0 "$(count_calls sf-ship)" "sf-ship calls"
}

# ---- issue lookups and the flaky classifier (review of #208) ---------------------------------------------

test_an_outsiders_issue_with_the_daily_title_is_not_the_daily_issue() {
  world
  lookup 'factory: daily status' '[{"number":5,"title":"factory: daily status","authorAssociation":"NONE"}]'
  daily_comments '[]'
  printf 'https://github.com/%s/issues/99\n' "$REPO" | fixture gh issue create -R "$REPO" --title "factory: daily status" --body-file -
  fixture gh issue comment 99 -R "$REPO" --body-file - < /dev/null
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?: $(cat "$TEST_TMP/out")"
  assert_eq 0 "$(count_calls "gh issue comment 5 ")" "comments on the outsider's issue"
  assert_eq 1 "$(count_calls "gh issue comment 99 ")" "comments on the factory's own issue"
}

test_a_failure_in_a_test_step_is_not_rerun_even_when_its_text_looks_like_a_network_error() {
  world
  red_pr 1 "$(printf 'check\tRun tests\t2026-12-10T00:00:00Z connection reset by peer')"
  watch > "$TEST_TMP/out" 2>&1 || fail "exit $?: $(cat "$TEST_TMP/out")"
  assert_eq 0 "$(count_calls 'gh run rerun')" "reruns"
}
