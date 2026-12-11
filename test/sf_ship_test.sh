# shellcheck shell=sh
# sf-ship: gates, mode, check wait, rebase once, merge with --match-head-commit, and stop.
# Each test builds a real git checkout (origin is a local bare repo) on branch app-7 for PR #9 of
# issue #7; gh and the gantry gates are fakes. Repo acme/app.

REPO=acme/app
READIED='{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"}'
PR_FIELDS=state,isDraft,isCrossRepository,headRefName,headRefOid,baseRefName,mergeable,mergeStateStatus,mergeCommit

# shellcheck source=test/ship_world.sh
. "$FACTORY_ROOT/test/ship_world.sh"

# world [mode]: origin/main's CLAUDE.md declares shinstack-mode <mode> (default auto); the
# checkout is on app-7, one commit ahead and pushed; PR #9 is a green draft; issue #7 is ready.
world() {
  FAKE_FIXTURES=$TEST_TMP/fx
  SF_SHIP_POLL=0
  export FAKE_FIXTURES SF_SHIP_POLL
  ship_world_copy "${1:-auto}" "$TEST_TMP"
  cd "$TEST_TMP/app" || fail "checkout not entered"
  HEAD_SHA=$(git rev-parse HEAD)

  pr OPEN true MERGEABLE CLEAN
  echo ready | fixture gh issue view 7 -R "$REPO" --json labels -q '[.labels[].name] | join(",")'
  echo "PASS: pushed app-7" | fixture gantry-gate-evidence
  echo "PASS: verdict at head" | fixture gantry-verdict-check --pr 9 --repo "$REPO" --no-label
  reviewed "$(review_comment OWNER "$HEAD_SHA")"
  fixture gh pr ready 9 -R "$REPO" < /dev/null
  checks '[{"name":"gantry / ci-ok","bucket":"pass"}]'
  fixture gh pr merge 9 -R "$REPO" --squash --match-head-commit "$HEAD_SHA" < /dev/null
  # sf-stop's calls, for tests that stop.
  timeline "[$READIED]"
  echo https://github.com/acme/app/issues/7#c1 | fixture gh issue comment 7 -R "$REPO" --body-file -
  fixture gh issue edit 7 -R "$REPO" --add-label needs-shin --remove-label ready < /dev/null
}

# pr_json <state> <draft> <mergeable> <mergeStateStatus> [head] [merge sha]
pr_json() {
  jq -cn --arg s "$1" --argjson d "$2" --arg m "$3" --arg ms "$4" --arg h "${5:-$HEAD_SHA}" --arg mc "${6:-}" \
    '{state: $s, isDraft: $d, isCrossRepository: false, headRefName: "app-7", headRefOid: $h, baseRefName: "main", mergeable: $m, mergeStateStatus: $ms,
      mergeCommit: (if $mc == "" then null else {oid: $mc} end)}'
}
# pr <args of pr_json>: every read of PR #9 returns this.
pr() { pr_json "$@" | fixture gh pr view 9 -R "$REPO" --json "$PR_FIELDS"; }
# pr_seq <n> <args of pr_json>: the nth read of PR #9 returns this; the last one repeats.
pr_seq() { n=$1; shift; pr_json "$@" | fixture_seq "$n" gh pr view 9 -R "$REPO" --json "$PR_FIELDS"; }
# review_comment <association> <head> [body]: a PR comment; the default body is the review station's.
review_comment() {
  body=$(printf 'factory review: round 1, tier low, head %s\nCovered: everything\nFindings: none' "$2")
  [ $# -lt 3 ] || body=$3
  jq -cn --arg a "$1" --arg b "$body" '{author_association: $a, body: $b}'
}
# reviewed <comment json...>: PR #9's comments.
reviewed() {
  printf '[%s]\n' "$(printf '%s\n' "$@" | paste -sd , -)" | fixture gh api "repos/$REPO/issues/9/comments" --paginate
}
checks() { printf '%s\n' "$1" | fixture gh pr checks 9 -R "$REPO" --required --json name,bucket; }
# nothing_reported: the unfiltered check read of a PR with no check yet.
nothing_reported() {
  fixture gh pr checks 9 -R "$REPO" --json name,bucket < /dev/null
  fixture_exit 1 "no checks reported on the 'app-7' branch"
}
timeline() { printf '%s\n' "$1" | fixture gh api "repos/$REPO/issues/7/timeline" --paginate; }
ci_runs() { printf '%s\n' "$1" | fixture gh run list -R "$REPO" --workflow ci.yml --commit "$HEAD_SHA" --limit 20 --json databaseId,attempt,status,conclusion; }
sf_ship() { sh "$FACTORY_ROOT/bin/sf-ship" --repo "$REPO" 7 9; }

# ship_status: run sf-ship, keep stdout in $TEST_TMP/out and stderr in $TEST_TMP/err, set $status.
ship_status() {
  status=0
  sf_ship > "$TEST_TMP/out" 2> "$TEST_TMP/err" || status=$?
}
last_line() { tail -n 1 "$TEST_TMP/out"; }

test_auto_mode_readies_waits_and_merges_at_the_checked_head() {
  world auto
  pr_seq 1 OPEN true MERGEABLE CLEAN
  pr_seq 2 OPEN false MERGEABLE CLEAN
  pr_seq 3 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "MERGED abc123" "$(last_line)" "result"
  assert_called "gantry-gate-evidence"
  assert_called "gantry-verdict-check --pr 9 --repo $REPO --no-label"
  assert_called "gh pr ready 9 -R $REPO"
  assert_called "gh pr merge 9 -R $REPO --squash --match-head-commit $HEAD_SHA"
  assert_eq 0 "$(count_calls "--admin")" "--admin calls"
  assert_eq 0 "$(count_calls "--auto")" "--auto calls"
  assert_eq 0 "$(count_calls "gh api repos/$REPO/pulls")" "REST merge calls"
}

test_already_merged_pr_exits_0_without_gates_or_merge() {
  world auto
  pr MERGED false UNKNOWN UNKNOWN "$HEAD_SHA" abc123
  ship_status
  assert_eq 0 "$status" "exit status"
  assert_eq "MERGED abc123" "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gantry-")" "gate calls"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_supervised_mode_readies_the_pr_and_never_merges() {
  world supervised
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq PARKED "$(last_line)" "result"
  assert_called "gantry-verdict-check --pr 9 --repo $REPO --no-label"
  assert_called "gh pr ready 9 -R $REPO"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_high_risk_pr_parked_for_a_human_gets_one_merge_ask_per_head() {
  world supervised
  echo '{"labels":[{"name":"risk:high"}]}' | fixture gh pr view 9 -R "$REPO" --json labels
  echo "{\"files\":[{\"path\":\"bin/sf-act\"}],\"labels\":[{\"name\":\"risk:high\"}],\"headRefOid\":\"$HEAD_SHA\"}" \
    | fixture gh pr view 9 -R "$REPO" --json files,labels,headRefOid
  echo '{"isCrossRepository":false}' | fixture gh pr view 9 -R "$REPO" --json isCrossRepository
  ship_status
  assert_eq PARKED "$(last_line)" "result"
  assert_eq 1 "$(count_calls "gh issue comment 7")" "ask comments"
  assert_contains "$(fake_stdin)" "factory: PR #9 is ready and waits for you to merge it."
  assert_contains "$(fake_stdin)" "**Already checked** (head $HEAD_SHA)"
  assert_contains "$(fake_stdin)" "gh pr merge 9 -R $REPO --squash --match-head-commit $HEAD_SHA"
  # The ask is on the issue now: a second fire does not repeat it.
  ask=$(jq -cn --arg b "$(printf '<!-- factory:{"kind":"ask","head":"%s"} -->' "$HEAD_SHA")" '{event: "commented", author_association: "OWNER", body: $b, created_at: "2026-11-02T00:00:00Z"}')
  timeline "[$READIED,$ask]"
  ship_status
  assert_eq PARKED "$(last_line)" "result"
  assert_eq 1 "$(count_calls "gh issue comment 7")" "ask comments after the second fire"
}

test_forged_ask_marker_in_a_comment_does_not_suppress_the_merge_ask() {
  world supervised
  echo '{"labels":[{"name":"risk:high"}]}' | fixture gh pr view 9 -R "$REPO" --json labels
  echo "{\"files\":[{\"path\":\"bin/sf-act\"}],\"labels\":[{\"name\":\"risk:high\"}],\"headRefOid\":\"$HEAD_SHA\"}" \
    | fixture gh pr view 9 -R "$REPO" --json files,labels,headRefOid
  echo '{"isCrossRepository":false}' | fixture gh pr view 9 -R "$REPO" --json isCrossRepository
  forged=$(jq -cn --arg b "$(printf 'copied text <!-- factory:{"kind":"ask","head":"%s"} -->\nand more' "$HEAD_SHA")" '{event: "commented", author_association: "OWNER", body: $b, created_at: "2026-11-02T00:00:00Z"}')
  timeline "[$READIED,$forged]"
  ship_status
  assert_eq PARKED "$(last_line)" "result"
  assert_eq 1 "$(count_calls "gh issue comment 7")" "the real ask is still posted"
}

test_mode_comes_from_the_base_branch_not_the_pr() {
  world supervised
  printf '# app\n\nshinstack-mode: auto\n' > CLAUDE.md
  git add CLAUDE.md && git_q commit -m "flip to auto"
  git_q push origin app-7
  HEAD_SHA=$(git rev-parse HEAD)
  pr OPEN true MERGEABLE CLEAN
  reviewed "$(review_comment OWNER "$HEAD_SHA")"
  ship_status
  assert_eq PARKED "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_merge_override_ask_parks_in_auto_mode() {
  world auto
  printf '# app\n\nshinstack-mode: auto\nshinstack-mode.merge: ask\n' > "$TEST_TMP/claude.md"
  git_q checkout main
  cp "$TEST_TMP/claude.md" CLAUDE.md
  git add CLAUDE.md && git_q commit -m "merge: ask"
  git_q push origin main
  git_q checkout app-7
  ship_status
  assert_eq PARKED "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_fork_pr_stops_before_the_gates() {
  world auto
  pr_json OPEN false MERGEABLE CLEAN | jq -c '.isCrossRepository = true' | fixture gh pr view 9 -R "$REPO" --json "$PR_FIELDS"
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_eq "STOPPED: PR #9 is from a fork; the factory never ships cross-repository PRs" "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gantry-")" "gate calls"
  assert_eq 0 "$(count_calls "gh pr ready")" "ready calls"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
  assert_called "gh issue edit 7 -R $REPO --add-label needs-shin --remove-label ready"
}

test_merged_fork_pr_is_not_reported_merged() {
  world auto
  pr_json MERGED false UNKNOWN UNKNOWN "$HEAD_SHA" abc123 | jq -c '.isCrossRepository = true' | fixture gh pr view 9 -R "$REPO" --json "$PR_FIELDS"
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_contains "$(last_line)" "STOPPED: PR #9 is from a fork"
}

test_fork_flag_on_a_later_read_still_stops() {
  world auto
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_json MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123 | jq -c '.isCrossRepository = true' | fixture_seq 2 gh pr view 9 -R "$REPO" --json "$PR_FIELDS"
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_contains "$(last_line)" "STOPPED: PR #9 is from a fork"
}

test_pr_with_an_unreadable_cross_repository_flag_is_retried() {
  world auto
  pr_json OPEN false MERGEABLE CLEAN | jq -c 'del(.isCrossRepository)' | fixture gh pr view 9 -R "$REPO" --json "$PR_FIELDS"
  ship_status
  assert_eq 2 "$status" "exit status"
  assert_contains "$(last_line)" "RETRY: PR #9 not read: isCrossRepository"
  assert_eq 0 "$(count_calls "gantry-")" "gate calls"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_head_moved_is_refused_and_stopped() {
  world auto
  pr OPEN true MERGEABLE CLEAN 0123456789abcdef0123456789abcdef01234567
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_contains "$(last_line)" "STOPPED: refused: PR #9 head moved"
  assert_eq 0 "$(count_calls "gantry-")" "gate calls"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
  assert_contains "$(fake_stdin)" "factory: stopped. refused: PR #9 head moved"
  assert_called "gh issue edit 7 -R $REPO --add-label needs-shin --remove-label ready"
}

test_head_moving_during_the_wait_is_refused() {
  world auto
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_seq 2 OPEN false MERGEABLE CLEAN 0123456789abcdef0123456789abcdef01234567
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_contains "$(last_line)" "STOPPED: refused: PR #9 head moved from $HEAD_SHA"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_pending_checks_wait_then_merge() {
  world auto
  pr_seq 1 OPEN false UNKNOWN UNKNOWN
  pr_seq 2 OPEN false UNKNOWN UNKNOWN
  pr_seq 3 OPEN false MERGEABLE BLOCKED
  pr_seq 4 OPEN false MERGEABLE CLEAN
  pr_seq 5 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  printf '[{"name":"gantry / ci-ok","bucket":"pending"}]\n' | fixture_seq 1 gh pr checks 9 -R "$REPO" --required --json name,bucket
  printf '[{"name":"gantry / ci-ok","bucket":"pass"}]\n' | fixture_seq 3 gh pr checks 9 -R "$REPO" --required --json name,bucket
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "MERGED abc123" "$(last_line)" "result"
  assert_eq 3 "$(count_calls "gh pr checks 9")" "check reads"
  assert_contains "$(cat "$TEST_TMP/err")" "waiting on gantry / ci-ok"
}

test_checks_not_reported_yet_count_as_pending() {
  world auto
  nothing_reported
  pr_seq 1 OPEN false MERGEABLE BLOCKED
  pr_seq 3 OPEN false MERGEABLE CLEAN
  pr_seq 4 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  fixture_seq 1 gh pr checks 9 -R "$REPO" --required --json name,bucket < /dev/null
  fixture_exit 1 "no required checks reported on the 'app-7' branch"
  printf '[{"name":"gantry / ci-ok","bucket":"pass"}]\n' | fixture_seq 2 gh pr checks 9 -R "$REPO" --required --json name,bucket
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_contains "$(cat "$TEST_TMP/err")" "waiting on required checks not reported yet"
  assert_eq 1 "$(count_calls "gh pr merge 9")" "merge attempts"
}

test_blocked_with_no_required_checks_lets_gh_decide_after_the_wait() {
  world auto
  nothing_reported
  pr OPEN false MERGEABLE BLOCKED
  fixture gh pr checks 9 -R "$REPO" --required --json name,bucket < /dev/null
  fixture_exit 1 "no required checks reported on the 'app-7' branch"
  fixture gh pr merge 9 -R "$REPO" --squash --match-head-commit "$HEAD_SHA" < /dev/null
  fixture_exit 1 "X Pull request acme/app#9 is not mergeable: review required."
  ci_runs '[{"databaseId":5000,"attempt":1,"status":"completed","conclusion":"skipped"}]'
  SF_SHIP_WAIT=0 ship_status
  assert_eq 1 "$status" "exit status"
  assert_contains "$(last_line)" "STOPPED: merge refused: X Pull request acme/app#9 is not mergeable: review required."
}

test_checks_still_pending_after_the_wait_retry_without_stopping() {
  world auto
  pr OPEN false MERGEABLE BLOCKED
  checks '[{"name":"gantry / ci-ok","bucket":"pending"}]'
  SF_SHIP_WAIT=0 ship_status
  assert_eq 2 "$status" "exit status"
  assert_contains "$(last_line)" "RETRY: PR #9 still pending after 0s: gantry / ci-ok"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
  assert_eq 0 "$(count_calls "gh issue comment")" "stop comments"
}

test_failed_required_check_stops() {
  world auto
  pr OPEN false MERGEABLE BLOCKED
  checks '[{"name":"gantry / ci-ok","bucket":"fail"},{"name":"check (ubuntu-latest)","bucket":"pass"}]'
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_eq "STOPPED: required checks failed on PR #9: gantry / ci-ok" "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_evidence_gate_failure_stops_with_its_output() {
  world auto
  fixture gantry-gate-evidence <<'OUT'
FAIL: pre-push hook refused the push
OUT
  fixture_exit 1
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_contains "$(last_line)" "STOPPED: evidence gate failed: FAIL: pre-push hook refused the push"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_gate_exit_2_is_retried_not_stopped() {
  world auto
  fixture gantry-verdict-check --pr 9 --repo "$REPO" --no-label < /dev/null
  fixture_exit 2 "gh: HTTP 502"
  ship_status
  assert_eq 2 "$status" "exit status"
  assert_contains "$(last_line)" "RETRY: gantry-verdict-check exited 2"
  assert_eq 0 "$(count_calls "gh issue comment")" "stop comments"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_stale_verdict_stops() {
  world auto
  fixture gantry-verdict-check --pr 9 --repo "$REPO" --no-label <<'OUT'
FAIL: verdict head_sha 1111111 is not PR head
OUT
  fixture_exit 1
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_contains "$(last_line)" "STOPPED: verdict check failed: FAIL: verdict head_sha 1111111"
}

test_bug_issue_runs_the_test_first_gate() {
  world auto
  echo "bug,ready" | fixture gh issue view 7 -R "$REPO" --json labels -q '[.labels[].name] | join(",")'
  echo "PASS" | fixture gantry-gate-evidence --bug
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_seq 3 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_called "gantry-gate-evidence --bug"
}

# origin/main gains a commit that touches another file, so a rebase is clean.
advance_main() {
  git_q checkout main
  commit "${1:-other.txt}" "${2:-from main}"
  git_q push origin main
  git_q checkout app-7
  git_q reset --hard "$HEAD_SHA"
  # Leave the local main behind, as in a worker's checkout.
  git_q branch -f main HEAD~1
}

test_first_conflict_rebases_pushes_with_lease_and_asks_for_rereview() {
  world auto
  advance_main
  pr OPEN false CONFLICTING DIRTY
  echo "PASS: pushed" | fixture gantry-gate-evidence --force-with-lease
  ship_status
  assert_eq 3 "$status" "exit status ($(cat "$TEST_TMP/err"))"
  new_head=$(git rev-parse HEAD)
  assert_eq "REREVIEW: PR #9 rebased onto main, now at $new_head" "$(last_line)" "result"
  git merge-base --is-ancestor origin/main HEAD || fail "HEAD is not on top of origin/main"
  assert_eq 0 "$(git rev-list --merges --count origin/main..HEAD)" "merge commits on the branch"
  assert_called "gantry-gate-evidence --force-with-lease"
  assert_contains "$(fake_stdin)" "<!-- factory:{\"kind\":\"rebase\",\"pr\":9,\"from\":\"$HEAD_SHA\",\"to\":\"$new_head\"} -->"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
  assert_eq 0 "$(count_calls "gh issue edit")" "label edits"
}

# origin/main and app-7 both edit shared.txt (different ends, so the rebase has no conflict) while
# GitHub still reads the PR as clean: the pre-merge review and CI cover a head main has moved past.
overlap_world() {
  ovf=${1:-shared.txt}
  world auto
  printf 'top\nmid\nbottom\n' > "$ovf"
  git add "$ovf" && git_q commit -m "shared base"
  git_q push origin app-7
  git_q checkout main
  git_q reset --hard origin/main
  printf 'top\nmid\nbottom\n' > "$ovf"
  git add "$ovf" && git_q commit -m "shared base on main"
  git_q push origin main
  git_q checkout app-7
  git_q rebase main
  git_q push --force origin app-7
  printf 'top\nmid\nbottom\nfrom app-7\n' > "$ovf"
  git add "$ovf" && git_q commit -m "app-7 edits shared file"
  git_q push --force origin app-7
  HEAD_SHA=$(git rev-parse HEAD)
  git_q checkout main
  printf 'from main\ntop\nmid\nbottom\n' > "$ovf"
  git add "$ovf" && git_q commit -m "main edits shared file"
  git_q push origin main
  git_q checkout app-7
  git_q branch -f main "$HEAD_SHA"
}

# GitHub's own verdict decides, not file overlap: a PR that reads CLEAN ships pinned to its head even
# though main changed the same file since it forked (#213).
test_clean_pr_whose_base_moved_on_a_shared_file_ships_pinned_to_its_head() {
  overlap_world
  reviewed "$(review_comment OWNER "$HEAD_SHA")"
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_seq 3 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "MERGED abc123" "$(last_line)" "result"
  assert_called "gh pr merge 9 -R $REPO --squash --match-head-commit $HEAD_SHA"
  assert_eq 0 "$(count_calls "--force-with-lease")" "pushes"
}

# The same overlap after one rebase already happened still ships when the PR reads clean.
test_clean_pr_on_a_shared_file_ships_even_after_one_rebase() {
  overlap_world
  reviewed "$(review_comment OWNER "$HEAD_SHA")"
  rebased='{"event":"commented","author_association":"OWNER","body":"<!-- factory:{\"kind\":\"rebase\",\"pr\":9} -->","created_at":"2026-11-02T00:00:00Z"}'
  timeline "[$READIED,$rebased]"
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_seq 3 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "MERGED abc123" "$(last_line)" "result"
}

# A real conflict still stops, after one rebase, and names the file both sides changed.
test_second_conflict_on_a_shared_file_stops_and_names_the_file() {
  overlap_world
  reviewed "$(review_comment OWNER "$HEAD_SHA")"
  rebased='{"event":"commented","author_association":"OWNER","body":"<!-- factory:{\"kind\":\"rebase\",\"pr\":9} -->","created_at":"2026-11-02T00:00:00Z"}'
  timeline "[$READIED,$rebased]"
  pr OPEN false CONFLICTING DIRTY
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_eq "STOPPED: PR #9 conflicts with main again after one rebase; both changed: shared.txt" "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_conflict_file_names_are_defused_in_the_stop_line() {
  overlap_world '@someone.txt'
  reviewed "$(review_comment OWNER "$HEAD_SHA")"
  rebased='{"event":"commented","author_association":"OWNER","body":"<!-- factory:{\"kind\":\"rebase\",\"pr\":9} -->","created_at":"2026-11-02T00:00:00Z"}'
  timeline "[$READIED,$rebased]"
  pr OPEN false CONFLICTING DIRTY
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_contains "$(last_line)" "&#64;someone.txt"
  case "$(last_line)" in *@someone*) fail "a raw @name reached the stop line" ;; esac
}

test_clean_pr_whose_base_moved_on_other_files_still_merges() {
  world auto
  advance_main
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_seq 3 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "MERGED abc123" "$(last_line)" "result"
  assert_eq 0 "$(count_calls "--force-with-lease")" "pushes"
}

test_behind_base_also_rebases() {
  world auto
  advance_main
  pr OPEN false MERGEABLE BEHIND
  echo "PASS" | fixture gantry-gate-evidence --force-with-lease
  ship_status
  assert_eq 3 "$status" "exit status ($(cat "$TEST_TMP/err"))"
}

test_second_conflict_stops() {
  world auto
  advance_main
  rebased='{"event":"commented","author_association":"OWNER","body":"<!-- factory:{\"kind\":\"rebase\",\"pr\":9} -->","created_at":"2026-11-02T00:00:00Z"}'
  timeline "[$READIED,$rebased]"
  pr OPEN false CONFLICTING DIRTY
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_eq "STOPPED: PR #9 conflicts with main again after one rebase" "$(last_line)" "result"
  assert_eq "$HEAD_SHA" "$(git rev-parse HEAD)" "HEAD"
  assert_eq 0 "$(count_calls "gantry-gate-evidence --force-with-lease")" "pushes"
  assert_called "gh issue edit 7 -R $REPO --add-label needs-shin --remove-label ready"
}

test_rebase_from_a_previous_ready_round_does_not_count() {
  world auto
  advance_main
  old='{"event":"commented","author_association":"OWNER","body":"<!-- factory:{\"kind\":\"rebase\",\"pr\":9} -->","created_at":"2026-10-01T00:00:00Z"}'
  timeline "[$old,$READIED]"
  pr OPEN false CONFLICTING DIRTY
  echo "PASS" | fixture gantry-gate-evidence --force-with-lease
  ship_status
  assert_eq 3 "$status" "exit status ($(cat "$TEST_TMP/err"))"
}

test_rebase_with_conflicting_files_stops_and_restores_the_branch() {
  world auto
  advance_main feature.txt "main's version"
  pr OPEN false CONFLICTING DIRTY
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_eq "STOPPED: rebase of PR #9 onto main conflicts in: feature.txt " "$(last_line)" "result"
  assert_eq "$HEAD_SHA" "$(git rev-parse HEAD)" "HEAD"
  assert_eq "" "$(git status --porcelain)" "worktree status"
}

# no_identity: git has no committer identity in the checkout (the machine has no global one).
no_identity() {
  git config --unset user.name
  git config --unset user.email
  git config user.useConfigOnly true
  # Hide the machine's config but keep its line-ending settings: on Windows, `core.autocrlf` comes from
  # the system config, and dropping it makes every file checked out with CRLF look modified, so sf-ship
  # stops at its clean-worktree check before it reaches the identity check.
  : > "$TEST_TMP/noident.gitconfig"
  for key in core.autocrlf core.eol core.safecrlf; do
    value=$(git config --get "$key") || continue
    git config -f "$TEST_TMP/noident.gitconfig" "$key" "$value"
  done
  GIT_CONFIG_GLOBAL=$TEST_TMP/noident.gitconfig GIT_CONFIG_SYSTEM=/dev/null
  export GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM
}

test_rebase_without_a_git_identity_is_a_retry_with_a_one_line_fix_not_a_stop() {
  world auto
  advance_main
  pr OPEN false CONFLICTING DIRTY
  no_identity
  ship_status
  assert_eq 2 "$status" "exit status"
  assert_contains "$(last_line)" "RETRY: setup: git has no committer identity here, so PR #9 cannot be rebased; run: git config --global user.name"
  assert_eq "$HEAD_SHA" "$(git rev-parse HEAD)" "HEAD"
  assert_eq 0 "$(count_calls "gh issue comment")" "comments (no stop)"
  assert_eq 0 "$(count_calls "gh issue edit")" "label edits (not needs-shin)"
}

test_rebase_that_fails_without_a_conflict_is_a_retry_with_one_line_of_git_output() {
  world auto
  advance_main
  pr OPEN false CONFLICTING DIRTY
  # A pre-rebase hook that fails: no unmerged file, so not a conflict.
  mkdir -p .git/hooks
  printf '#!/bin/sh\necho "hook says no" >&2\nexit 1\n' > .git/hooks/pre-rebase
  chmod +x .git/hooks/pre-rebase
  ship_status
  assert_eq 2 "$status" "exit status"
  assert_contains "$(last_line)" "RETRY: rebase of PR #9 onto main failed without a conflict: "
  assert_eq "$HEAD_SHA" "$(git rev-parse HEAD)" "HEAD"
  assert_eq 0 "$(count_calls "gh issue comment")" "comments (no stop)"
}

test_push_failure_after_rebase_restores_the_branch_and_retries() {
  world auto
  advance_main
  pr OPEN false CONFLICTING DIRTY
  fixture gantry-gate-evidence --force-with-lease < /dev/null
  fixture_exit 2 "fatal: unable to access remote"
  ship_status
  assert_eq 2 "$status" "exit status"
  assert_eq "$HEAD_SHA" "$(git rev-parse HEAD)" "HEAD"
  assert_eq 0 "$(count_calls "gh issue comment")" "comments (no rebase marker, no stop)"
}

test_refused_merge_reruns_green_ci_once_then_merges() {
  world auto
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_seq 4 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  fixture gh pr merge 9 -R "$REPO" --squash --match-head-commit "$HEAD_SHA" < /dev/null
  fixture_exit 1 "X Pull request acme/app#9 is not mergeable: the base branch policy prohibits the merge."
  ci_runs '[{"databaseId":5000,"attempt":1,"status":"completed","conclusion":"skipped"},{"databaseId":4242,"attempt":1,"status":"completed","conclusion":"success"}]'
  fixture gh run rerun 4242 -R "$REPO" < /dev/null
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "MERGED abc123" "$(last_line)" "result"
  assert_called "gh run rerun 4242 -R $REPO"
}

test_merge_refused_twice_stops_with_the_refusal() {
  world auto
  pr OPEN false MERGEABLE CLEAN
  fixture gh pr merge 9 -R "$REPO" --squash --match-head-commit "$HEAD_SHA" < /dev/null
  fixture_exit 1 "X Pull request acme/app#9 is not mergeable: the base branch policy prohibits the merge."
  ci_runs '[{"databaseId":5000,"attempt":1,"status":"completed","conclusion":"skipped"},{"databaseId":4242,"attempt":1,"status":"completed","conclusion":"success"}]'
  fixture gh run rerun 4242 -R "$REPO" < /dev/null
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_contains "$(last_line)" "STOPPED: merge refused: X Pull request acme/app#9 is not mergeable: the base branch policy prohibits the merge."
  assert_eq 2 "$(count_calls "gh pr merge 9")" "merge attempts"
  assert_eq 1 "$(count_calls "gh run rerun")" "reruns"
}

test_refused_merge_with_a_ci_run_still_pending_is_retried_not_stopped() {
  # #191: the draft run was skipped, the real run is still going; the refusal is a timing race.
  world auto
  pr OPEN false MERGEABLE CLEAN
  fixture gh pr merge 9 -R "$REPO" --squash --match-head-commit "$HEAD_SHA" < /dev/null
  fixture_exit 1 "X Pull request acme/app#9 is not mergeable: the base branch policy prohibits the merge."
  ci_runs '[{"databaseId":5000,"attempt":1,"status":"completed","conclusion":"skipped"},{"databaseId":5001,"attempt":1,"status":"in_progress","conclusion":""}]'
  ship_status
  assert_eq 2 "$status" "exit status"
  assert_contains "$(last_line)" "RETRY: merge refused while ci run 5001 is still running"
  assert_eq 0 "$(count_calls "gh issue comment")" "stop comments"
  assert_eq 0 "$(count_calls "gh run rerun")" "reruns"
}

test_refused_merge_with_a_required_check_pending_is_retried_not_stopped() {
  # #191: the checks read green when the wait ended, and the refusal came while one was pending again.
  world auto
  pr OPEN false MERGEABLE CLEAN
  printf '[{"name":"test","bucket":"pass"}]\n' | fixture_seq 1 gh pr checks 9 -R "$REPO" --required --json name,bucket
  printf '[{"name":"test","bucket":"pending"}]\n' | fixture_seq 2 gh pr checks 9 -R "$REPO" --required --json name,bucket
  fixture gh pr merge 9 -R "$REPO" --squash --match-head-commit "$HEAD_SHA" < /dev/null
  fixture_exit 1 "X Pull request acme/app#9 is not mergeable: the base branch policy prohibits the merge."
  ship_status
  assert_eq 2 "$status" "exit status"
  assert_contains "$(last_line)" "RETRY: merge refused while required checks are pending (test): "
  assert_eq 0 "$(count_calls "gh issue comment")" "stop comments"
  assert_eq 0 "$(count_calls "gh run rerun")" "reruns"
}

test_required_check_name_with_a_skipped_and_a_pending_run_waits() {
  # #191: gh lists the skipped draft run as the check; the pending run of the same workflow hides.
  world auto
  with_ci
  pr OPEN false MERGEABLE CLEAN
  checks '[{"name":"test","bucket":"skipping"}]'
  ci_runs '[{"databaseId":5000,"attempt":1,"status":"completed","conclusion":"skipped"},{"databaseId":5001,"attempt":1,"status":"in_progress","conclusion":""}]'
  SF_SHIP_WAIT=0 ship_status
  assert_eq 2 "$status" "exit status"
  assert_contains "$(last_line)" "RETRY: PR #9 still pending after 0s: ci.yml run"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_rerun_is_not_repeated_on_a_later_fire() {
  world auto
  pr OPEN false MERGEABLE CLEAN
  fixture gh pr merge 9 -R "$REPO" --squash --match-head-commit "$HEAD_SHA" < /dev/null
  fixture_exit 1 "X Pull request acme/app#9 is not mergeable: the base branch policy prohibits the merge."
  # An earlier fire already reran 4242; it is still running.
  ci_runs '[{"databaseId":4242,"attempt":2,"status":"in_progress","conclusion":""}]'
  ship_status
  assert_eq 2 "$status" "exit status while the rerun runs"
  assert_contains "$(last_line)" "RETRY: merge refused while ci run 4242 reruns"
  # Next fire: the rerun finished and the merge is still refused.
  ci_runs '[{"databaseId":4242,"attempt":2,"status":"completed","conclusion":"success"}]'
  ship_status
  assert_eq 1 "$status" "exit status after the rerun"
  assert_contains "$(last_line)" "STOPPED: merge refused: X Pull request acme/app#9"
  assert_eq 0 "$(count_calls "gh run rerun")" "reruns"
}

test_dirty_worktree_stops_before_the_gates() {
  world auto
  echo local > feature.txt
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_contains "$(last_line)" "STOPPED: sf-ship ran in a worktree with uncommitted or untracked files on app-7"
  assert_eq 0 "$(count_calls "gantry-")" "gate calls"
}

test_gate_exit_2_after_its_push_landed_still_asks_for_rereview() {
  world auto
  advance_main
  pr OPEN false CONFLICTING DIRTY
  fixture gantry-gate-evidence --force-with-lease < /dev/null
  fixture_exit 2 "gh: HTTP 502 after push"
  # Reading the PR back after the gate shows the rebased head: the push landed. A fixed
  # committer date makes sf-ship's rebase produce the same sha as this one.
  GIT_COMMITTER_DATE="2026-11-15T00:00:00Z"
  export GIT_COMMITTER_DATE
  git_q fetch origin main
  rebased=$(git rebase -q origin/main > /dev/null 2>&1 && git rev-parse HEAD)
  git_q reset --hard "$HEAD_SHA"
  pr_seq 1 OPEN false CONFLICTING DIRTY
  pr_seq 3 OPEN false MERGEABLE CLEAN "$rebased"
  ship_status
  assert_eq 3 "$status" "exit status ($(cat "$TEST_TMP/out"))"
  assert_contains "$(fake_stdin)" '"kind":"rebase"'
}

test_merge_refused_with_no_green_ci_run_stops_at_once() {
  world auto
  pr OPEN false MERGEABLE CLEAN
  fixture gh pr merge 9 -R "$REPO" --squash --match-head-commit "$HEAD_SHA" < /dev/null
  fixture_exit 1 "X Head branch was modified. Review and try the merge again."
  ci_runs '[{"databaseId":5000,"attempt":1,"status":"completed","conclusion":"skipped"}]'
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_contains "$(last_line)" "STOPPED: merge refused: X Head branch was modified."
  assert_eq 1 "$(count_calls "gh pr merge 9")" "merge attempts"
}

test_worktree_on_another_branch_stops() {
  world auto
  git_q checkout main
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_contains "$(last_line)" "STOPPED: sf-ship ran in a worktree on branch main, not PR #9's branch app-7"
  assert_eq 0 "$(count_calls "gantry-")" "gate calls"
}

test_no_review_comment_for_the_head_stops_before_merging() {
  world auto
  reviewed "$(review_comment OWNER 0000000000000000000000000000000000000000)" "$(review_comment NONE "$HEAD_SHA")"
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_contains "$(last_line)" "STOPPED: no review for PR #9 head $HEAD_SHA" "last line"
  assert_not_called "gh pr merge 9 -R $REPO --squash --match-head-commit $HEAD_SHA"
  assert_not_called "gh pr ready 9 -R $REPO"
}

test_codex_not_run_comment_counts_as_the_review() {
  world auto
  pr_seq 1 OPEN true MERGEABLE CLEAN
  pr_seq 2 OPEN false MERGEABLE CLEAN
  pr_seq 3 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  reviewed "$(review_comment OWNER "$HEAD_SHA" "factory: Codex review not run: codex not installed (head $HEAD_SHA)")"
  ship_status
  assert_eq 0 "$status" "exit status"
  assert_eq "MERGED abc123" "$(last_line)" "last line"
}

test_comment_without_a_findings_line_is_not_a_review() {
  world auto
  reviewed "$(review_comment OWNER "$HEAD_SHA" "Covered: everything at $HEAD_SHA")"
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_contains "$(last_line)" "STOPPED: no review for PR #9" "last line"
}

# Seen in the e2e (#7): a repo with no CI has no checks at all; that must not retry forever.
test_a_repo_with_no_checks_at_all_merges() {
  world auto
  nothing_reported
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_seq 3 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  fixture gh pr checks 9 -R "$REPO" --required --json name,bucket < /dev/null
  fixture_exit 1 "no checks reported on the 'app-7' branch"
  fixture gh pr merge 9 -R "$REPO" --squash --match-head-commit "$HEAD_SHA" < /dev/null
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "MERGED abc123" "$(last_line)" "result"
}

# ---- a base branch with no required checks (#135) ------------------------------------------------

# no_required: gh's reply when the base requires nothing, whether or not the repo has CI.
no_required() {
  fixture gh pr checks 9 -R "$REPO" --required --json name,bucket < /dev/null
  fixture_exit 1 "no required checks reported on the 'app-7' branch"
}
all_checks() { printf '%s\n' "$1" | fixture gh pr checks 9 -R "$REPO" --json name,bucket; }
# on_main <file> <text>: the base branch has this file, and app-7 is rebuilt on top of it.
on_main() {
  git_q checkout main
  mkdir -p "$(dirname "$1")"
  commit "$1" "$2"
  git_q push origin main
  git_q checkout app-7
  git_q rebase main
  git_q push -f origin app-7
  at_head
}
# in_pr: push what app-7 now has and make it the reviewed PR head.
in_pr() {
  git_q push origin app-7
  at_head
}
at_head() {
  HEAD_SHA=$(git rev-parse HEAD)
  pr OPEN false MERGEABLE CLEAN
  reviewed "$(review_comment OWNER "$HEAD_SHA")"
  fixture gh pr merge 9 -R "$REPO" --squash --match-head-commit "$HEAD_SHA" < /dev/null
}
# with_ci [workflow text]: the PR head has a ci.yml (already on main), run on PRs unless the text says otherwise.
with_ci() { on_main .github/workflows/ci.yml "${1:-on: [push, pull_request]}"; }

test_failed_check_stops_when_nothing_is_required() {
  world auto
  pr OPEN false MERGEABLE UNSTABLE
  no_required
  all_checks '[{"name":"check","bucket":"fail"}]'
  ship_status
  assert_eq 1 "$status" "exit status"
  assert_eq "STOPPED: checks failed on PR #9: check" "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_pending_check_waits_when_nothing_is_required() {
  world auto
  pr OPEN false MERGEABLE UNSTABLE
  no_required
  all_checks '[{"name":"check","bucket":"pending"}]'
  SF_SHIP_WAIT=0 ship_status
  assert_eq 2 "$status" "exit status"
  assert_eq "RETRY: PR #9 still pending after 0s: check" "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_blocked_pr_with_a_pending_optional_check_never_merges_at_the_deadline() {
  world auto
  pr OPEN false MERGEABLE BLOCKED
  no_required
  all_checks '[{"name":"check","bucket":"pending"}]'
  SF_SHIP_WAIT=0 ship_status
  assert_eq 2 "$status" "exit status"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_green_checks_merge_when_nothing_is_required() {
  world auto
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_seq 3 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  no_required
  all_checks '[{"name":"check","bucket":"pass"},{"name":"optional","bucket":"skipping"}]'
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "MERGED abc123" "$(last_line)" "result"
}

test_unreadable_checks_are_retried_when_nothing_is_required() {
  world auto
  no_required
  fixture gh pr checks 9 -R "$REPO" --json name,bucket < /dev/null
  fixture_exit 1 "HTTP 502"
  ship_status
  assert_eq 2 "$status" "exit status"
  assert_contains "$(last_line)" "RETRY: checks of PR #9 not read: HTTP 502"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_ci_workflow_with_no_check_reported_stops_after_the_wait() {
  world auto
  with_ci
  no_required
  nothing_reported
  ci_runs '[]'
  SF_SHIP_WAIT=0 ship_status
  assert_eq 1 "$status" "exit status"
  assert_eq "STOPPED: no successful ci.yml run for PR #9 head after 0s" "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_a_green_helper_check_does_not_stand_in_for_skipped_ci() {
  world auto
  with_ci
  no_required
  all_checks '[{"name":"gantry","bucket":"skipping"},{"name":"risky-paths","bucket":"pass"}]'
  ci_runs '[{"databaseId":1,"attempt":1,"status":"completed","conclusion":"skipped"}]'
  SF_SHIP_WAIT=0 ship_status
  assert_eq 1 "$status" "exit status"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_ci_run_still_going_with_no_check_listed_is_retried_not_stopped() {
  world auto
  with_ci
  no_required
  all_checks '[{"name":"risky-paths","bucket":"pass"}]'
  ci_runs '[{"databaseId":2,"attempt":1,"status":"queued","conclusion":""},{"databaseId":1,"attempt":1,"status":"completed","conclusion":"skipped"}]'
  SF_SHIP_WAIT=0 ship_status
  assert_eq 2 "$status" "exit status"
  assert_eq "RETRY: PR #9 still pending after 0s: ci.yml run" "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_successful_ci_run_merges_when_nothing_is_required() {
  world auto
  with_ci
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_seq 3 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  no_required
  all_checks '[{"name":"check","bucket":"pass"}]'
  ci_runs '[{"databaseId":1,"attempt":1,"status":"completed","conclusion":"success"}]'
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "MERGED abc123" "$(last_line)" "result"
}

test_unlisted_ci_runs_are_retried() {
  world auto
  with_ci
  no_required
  all_checks '[{"name":"check","bucket":"pass"}]'
  fixture gh run list -R "$REPO" --workflow ci.yml --commit "$HEAD_SHA" --limit 20 --json databaseId,attempt,status,conclusion < /dev/null
  fixture_exit 1 "HTTP 502"
  ship_status
  assert_eq 2 "$status" "exit status"
  assert_contains "$(last_line)" "RETRY: ci runs of $HEAD_SHA not listed"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_ci_workflow_that_never_runs_on_prs_counts_as_no_ci() {
  world auto
  with_ci 'on:
  push:
    branches: [main]
# pull_request: not here'
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_seq 3 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  no_required
  nothing_reported
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "MERGED abc123" "$(last_line)" "result"
}

test_malformed_check_list_is_retried_never_merged() {
  world auto
  no_required
  all_checks '["check"]'
  ship_status
  assert_eq 2 "$status" "exit status"
  assert_contains "$(last_line)" "RETRY: checks of PR #9 not read"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

# While BLOCKED, "none required" may only mean the required checks have not reported yet.
test_blocked_with_a_red_optional_check_waits_for_the_required_ones() {
  world auto
  pr_seq 1 OPEN false MERGEABLE BLOCKED
  pr_seq 3 OPEN false MERGEABLE UNSTABLE
  pr_seq 4 MERGED false MERGEABLE UNSTABLE "$HEAD_SHA" abc123
  fixture_seq 1 gh pr checks 9 -R "$REPO" --required --json name,bucket < /dev/null
  fixture_exit 1 "no required checks reported on the 'app-7' branch"
  printf '[{"name":"gantry / ci-ok","bucket":"pass"}]\n' | fixture_seq 2 gh pr checks 9 -R "$REPO" --required --json name,bucket
  all_checks '[{"name":"optional-lint","bucket":"fail"}]'
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "MERGED abc123" "$(last_line)" "result"
}

test_still_blocked_with_a_red_check_stops_at_the_deadline() {
  world auto
  pr OPEN false MERGEABLE BLOCKED
  no_required
  all_checks '[{"name":"check","bucket":"fail"}]'
  SF_SHIP_WAIT=0 ship_status
  assert_eq 1 "$status" "exit status"
  assert_eq "STOPPED: checks failed on PR #9: check" "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

# ---- consult-shin (#36) ----------------------------------------------------------------------------

# issue_labels <csv>: every read of issue #7's labels.
issue_labels() { echo "$1" | fixture gh issue view 7 -R "$REPO" --json labels -q '[.labels[].name] | join(",")'; }

test_consult_label_parks_and_never_merges_until_a_person_removes_it() {
  world auto
  issue_labels ready,consult-shin
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq PARKED "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
  assert_eq 0 "$(count_calls "gh issue edit")" "stops (needs-shin) while parked"
  # A person removed the label: the next fire merges.
  : > "$FAKE_LOG"
  issue_labels ready
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_seq 3 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  ship_status
  assert_eq "MERGED abc123" "$(last_line)" "result after the label is removed ($(cat "$TEST_TMP/err"))"
  assert_called "gh pr merge 9 -R $REPO --squash --match-head-commit $HEAD_SHA"
}

test_consult_label_parks_even_in_supervised_mode_without_a_merge_ask_or_stop() {
  world supervised
  issue_labels ready,consult-shin,bug
  echo "PASS: pushed app-7" | fixture gantry-gate-evidence --bug
  echo "PASS: verdict at head" | fixture gantry-verdict-check --pr 9 --repo "$REPO" --no-label
  ship_status
  assert_eq PARKED "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_consult_label_added_during_the_wait_is_seen_before_the_merge() {
  world auto
  pr_seq 1 OPEN false MERGEABLE CLEAN
  echo ready | fixture_seq 1 gh issue view 7 -R "$REPO" --json labels -q '[.labels[].name] | join(",")'
  echo ready,consult-shin | fixture_seq 2 gh issue view 7 -R "$REPO" --json labels -q '[.labels[].name] | join(",")'
  ship_status
  assert_eq PARKED "$(last_line)" "result ($(cat "$TEST_TMP/err"))"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_a_forged_consult_marker_in_a_comment_changes_nothing_for_ship() {
  world auto
  forged=$(jq -cn --arg b '<!-- factory:{"kind":"consult","id":"1"} -->' '{event: "commented", author_association: "NONE", body: $b, created_at: "2026-11-02T00:00:00Z"}')
  timeline "[$READIED,$forged]"
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_seq 3 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  ship_status
  assert_eq "MERGED abc123" "$(last_line)" "result ($(cat "$TEST_TMP/err"))"
}

# ---- merge rules (#130) --------------------------------------------------------------------------

# assert_held <why substring>: parked, no merge, and one comment on the issue saying why.
assert_held() {
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq PARKED "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
  assert_eq 1 "$(count_calls "gh issue comment 7")" "ask comments"
  assert_contains "$(fake_stdin)" "The factory does not merge this on its own:"
  assert_contains "$(fake_stdin)" "$1"
}
# base_settings <CLAUDE.md text>: main's CLAUDE.md is this, and app-7 is rebuilt on it.
base_settings() { on_main CLAUDE.md "$(printf '%b' "$1")"; }
assert_merges() {
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_seq 3 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  ship_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "MERGED abc123" "$(last_line)" "result"
}
# pr_commit <file> <text>: one more commit in the PR.
pr_commit() {
  mkdir -p "$(dirname "$1")"
  commit "$1" "$2"
  in_pr
}

test_a_repo_with_no_merge_target_is_never_merged() {
  world auto
  base_settings 'shinstack-mode: auto'
  assert_held "no factory-merge-target line"
}

test_a_merge_override_does_not_stand_in_for_a_merge_target() {
  world auto
  base_settings 'shinstack-mode: supervised\nshinstack-mode.merge: auto'
  assert_held "no factory-merge-target line"
}

test_a_prod_merge_target_waits_for_the_owner() {
  world auto
  base_settings 'shinstack-mode: auto\nfactory-merge-target: prod'
  assert_held "reaches prod"
}

test_an_unknown_merge_target_waits_for_the_owner() {
  world auto
  base_settings 'shinstack-mode: auto\nfactory-merge-target: staging'
  assert_held "not exactly one line saying dev or prod"
}

test_two_merge_target_lines_wait_for_the_owner() {
  world auto
  base_settings 'shinstack-mode: auto\nfactory-merge-target: dev\nfactory-merge-target: dev'
  assert_held "not exactly one line saying dev or prod"
}

test_a_dev_target_does_not_override_supervised_mode() {
  world supervised
  ship_status
  assert_eq PARKED "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_a_pr_declaring_its_own_merge_target_is_not_merged() {
  world auto
  base_settings 'shinstack-mode: auto'
  printf 'shinstack-mode: auto\nfactory-merge-target: dev\n' > CLAUDE.md
  git add CLAUDE.md && git_q commit -m declare
  in_pr
  assert_held "no factory-merge-target line"
}

test_a_pr_changing_the_merge_settings_waits_for_the_owner() {
  world auto
  printf '# app\n\nshinstack-mode: auto\nfactory-merge-target: prod\n' > CLAUDE.md
  git add CLAUDE.md && git_q commit -m retarget
  in_pr
  assert_held "changes the merge settings"
}

test_a_pr_changing_other_text_in_claude_md_merges() {
  world auto
  echo 'More notes.' >> CLAUDE.md
  git add CLAUDE.md && git_q commit -m notes
  in_pr
  assert_merges
}

test_a_ci_change_waits_for_the_owner_and_names_the_file() {
  world auto
  pr_commit .github/workflows/ci.yml 'on: push'
  assert_held ".github/workflows/ci.yml"
}

test_credential_and_infra_files_wait_for_the_owner() {
  world auto
  pr_commit .env.production 'A=1'
  pr_commit main.tf 'resource'
  assert_held ".env.production, main.tf"
}

test_a_deleted_test_waits_for_the_owner_and_an_edited_one_merges() {
  world auto
  on_main test/a_test.sh one
  pr_commit test/a_test.sh two
  assert_merges
  : > "$FAKE_LOG"
  git rm -q test/a_test.sh && git_q commit -m "drop the test"
  in_pr
  pr OPEN true MERGEABLE CLEAN
  reviewed "$(review_comment OWNER "$HEAD_SHA")"
  assert_held "test/a_test.sh"
}

test_a_gate_on_the_base_branch_holds_and_the_pr_cannot_drop_it() {
  world auto
  on_main .github/factory-merge-gates 'any pay/*'
  git rm -q .github/factory-merge-gates && git_q commit -m "drop gates"
  pr_commit pay/charge.js x
  assert_held "pay/charge.js"
}

test_moving_a_file_out_of_a_gated_path_still_holds() {
  world auto
  on_main .github/factory-merge-gates 'any pay/*'
  on_main pay/charge.js x
  git mv pay/charge.js charge.js && git_q commit -m move
  in_pr
  assert_held "pay/charge.js"
}

test_a_malformed_gate_line_holds_every_pr() {
  world auto
  on_main .github/factory-merge-gates 'pay/*'
  assert_held "a gate line is not"
}

test_a_file_name_git_quotes_holds() {
  # Windows has no file names that git quotes, so none can be made there.
  case $(uname -s) in MINGW* | MSYS*) return 0 ;; esac
  world auto
  pr_commit 'a"b.txt' x
  assert_held "can't be checked"
}

test_a_gate_added_during_the_wait_is_seen_before_the_merge() {
  world auto
  git -C "$TEST_TMP" clone -q "$TEST_TMP/origin.git" other
  checks_seq=$(printf '[{"name":"gantry / ci-ok","bucket":"pending"}]')
  printf '%s\n' "$checks_seq" | fixture_seq 1 gh pr checks 9 -R "$REPO" --required --json name,bucket
  printf '%s\n' '[{"name":"gantry / ci-ok","bucket":"pass"}]' | fixture_seq 2 gh pr checks 9 -R "$REPO" --required --json name,bucket
  printf '#!/bin/sh\ncd "%s/other" && mkdir -p .github && echo "any feature.txt" > .github/factory-merge-gates && git add . && git -c user.email=t@e -c user.name=t commit -qm gate && git push -q origin main\n' "$TEST_TMP" > "$TEST_TMP/add-gate"
  SF_SHIP_POLL="0"
  # The gate lands on origin/main while sf-ship sleeps between polls.
  mkdir -p "$TEST_TMP/sleepbin"
  printf '#!/bin/sh\nsh "%s/add-gate"\n' "$TEST_TMP" > "$TEST_TMP/sleepbin/sleep"
  chmod +x "$TEST_TMP/sleepbin/sleep"
  PATH="$TEST_TMP/sleepbin:$PATH"
  assert_held "feature.txt"
}

test_the_last_gate_line_counts_without_a_final_newline() {
  world auto
  git_q checkout main
  mkdir -p .github && printf 'any none/*\nany ops/*' > .github/factory-merge-gates
  git add .github && git_q commit -m gates
  git_q push origin main
  git_q checkout app-7
  git_q rebase main
  git_q push -f origin app-7
  pr_commit ops/deploy.sh x
  assert_held "ops/deploy.sh"
}

test_removed_specs_and_capitalised_test_folders_wait_for_the_owner() {
  world auto
  on_main spec/user_spec.rb one
  on_main Tests/LoginTests.swift one
  git rm -q spec/user_spec.rb Tests/LoginTests.swift && git_q commit -m "drop tests"
  in_pr
  assert_held "Tests/LoginTests.swift, spec/user_spec.rb"
}

test_a_test_file_swapped_for_a_symlink_waits_for_the_owner() {
  world auto
  on_main test/a_test.sh one
  blob=$(printf /dev/null | git hash-object -w --stdin)
  git update-index --cacheinfo "120000,$blob,test/a_test.sh" && git_q commit -m symlink
  git_q checkout -f HEAD
  in_pr
  assert_held "test/a_test.sh"
}

test_every_hook_config_name_waits_for_the_owner() {
  world auto
  for f in lefthook.yaml lefthook.toml lefthook.json .lefthook.yml .lefthook-local.yml \
    lefthook-local.yml .config/lefthook.yml pkg/.lefthook.yaml .lefthook/pre-push/check.sh \
    .lefthook-local/pre-push/check.sh .husky/pre-push pkg/.husky/pre-commit \
    .pre-commit-config.yaml .gitleaks.toml .gitleaksignore; do
    mkdir -p "$(dirname "$f")"
    echo x > "$f"
    git add -f "$f"
  done
  git_q commit -m hooks
  in_pr
  # Eight are named and the rest counted, so all fifteen have to hit.
  assert_held ", and 7 more"
}

# ---- auto-ready merge park (#159) -----------------------------------------------------------------

AUTO_LABELED='{"event":"labeled","label":{"name":"auto-readied"},"created_at":"2026-11-01T00:00:00Z"}'
AUTO_UNLABELED='{"event":"unlabeled","label":{"name":"auto-readied"},"created_at":"2026-11-01T01:00:00Z"}'
# intake_result <tier>: the foreman's result marker for an intake that went at <tier>.
intake_result() {
  body=$(printf 'Intake notes.\nfactory-result: {"station":"intake","status":"go","tier":"%s","work_type":"feature"}' "$1")
  m=$(jq -cn --arg b "$body" '{kind: "result", dispatch: "d1", outcome: "succeeded", body: $b}')
  jq -cn --arg b "$(printf 'factory: intake finished (succeeded).\n\n<!-- factory:%s -->' "$m")" \
    '{event: "commented", author_association: "OWNER", body: $b, created_at: "2026-11-01T02:00:00Z"}'
}
pr_labels() { echo "{\"labels\":[$1]}" | fixture gh pr view 9 -R "$REPO" --json labels; }

test_auto_readied_high_risk_pr_parks_with_the_pinned_merge_command() {
  world auto
  # The label was removed later: the labeled event still marks the issue as auto-readied.
  timeline "[$READIED,$AUTO_LABELED,$AUTO_UNLABELED,$(intake_result high)]"
  pr_labels ''
  assert_held "auto-readied and is risk high"
  assert_contains "$(fake_stdin)" "gh pr merge 9 -R $REPO --squash --match-head-commit $HEAD_SHA"
}

test_auto_readied_moderate_risk_label_parks() {
  world auto
  issue_labels ready,auto-readied,risk:moderate
  pr_labels ''
  assert_held "auto-readied and is risk moderate"
}

test_auto_readied_medium_intake_tier_parks_even_with_a_low_label() {
  world auto
  issue_labels ready,risk:low
  timeline "[$READIED,$AUTO_LABELED,$(intake_result medium)]"
  pr_labels ''
  assert_held "auto-readied and is risk medium"
}

test_auto_readied_issue_once_labelled_high_parks_after_a_downgrade() {
  world auto
  issue_labels ready,risk:low
  high='{"event":"labeled","label":{"name":"risk:high"},"created_at":"2026-11-01T00:00:00Z"}'
  timeline "[$READIED,$high,$AUTO_LABELED,$(intake_result low)]"
  pr_labels ''
  assert_held "auto-readied and is risk high"
}

test_auto_readied_marker_alone_still_parks_and_a_missing_tier_parks() {
  world auto
  marker=$(jq -cn --arg b 'factory: readied #7 by itself.

<!-- factory:{"kind":"auto-ready","issue":7,"drafted":false,"decided":false} -->' \
    '{event: "commented", author_association: "OWNER", body: $b, created_at: "2026-11-01T00:00:00Z"}')
  timeline "[$READIED,$marker]"
  pr_labels ''
  assert_held "auto-readied and has no risk tier"
}

test_auto_readied_low_risk_pr_with_no_risky_path_merges() {
  world auto
  issue_labels ready,auto-readied,risk:low
  timeline "[$READIED,$AUTO_LABELED,$(intake_result low)]"
  pr_labels '{"name":"risk:low"}'
  on_main .github/gantry-risky-paths "$(printf '# risky\nbin/**\nskills/**')"
  assert_merges
}

test_auto_readied_low_risk_pr_touching_a_risky_path_parks() {
  world auto
  issue_labels ready,auto-readied,risk:low
  timeline "[$READIED,$AUTO_LABELED,$(intake_result low)]"
  pr_labels ''
  on_main .github/gantry-risky-paths "$(printf '# risky\nbin/**\nskills/**')"
  pr_commit bin/tool x
  assert_held "auto-readied and the PR changes risky paths: bin/tool"
}

test_auto_readied_pr_labelled_high_parks_even_when_the_issue_says_low() {
  world auto
  issue_labels ready,auto-readied,risk:low
  timeline "[$READIED,$AUTO_LABELED,$(intake_result low)]"
  pr_labels '{"name":"risk:High"}'
  assert_held "auto-readied and is risk high"
}

test_an_owner_readied_high_risk_issue_still_merges_as_before() {
  world auto
  issue_labels ready,risk:high
  timeline "[$READIED,$(intake_result high)]"
  assert_merges
  assert_eq 0 "$(count_calls "gh pr view 9 -R $REPO --json labels")" "PR label reads"
}

test_a_pr_adding_the_auto_ready_opt_in_line_waits_for_the_owner() {
  world auto
  commit CLAUDE.md "$(printf '# app\n\nshinstack-mode: auto\nfactory-merge-target: dev\nfactory-auto-ready: true\n')"
  in_pr
  assert_held "the PR changes the merge settings in CLAUDE.md"
}

test_a_pr_changing_a_misspelled_opt_in_line_also_waits() {
  world auto
  base_settings '# app\n\nshinstack-mode: auto\nfactory-merge-target: dev\nfactory-autoready: false\n'
  commit CLAUDE.md "$(printf '# app\n\nshinstack-mode: auto\nfactory-merge-target: dev\nFactory-AutoReady: true\n')"
  in_pr
  assert_held "the PR changes the merge settings in CLAUDE.md"
}

# risky_world: an auto-readied low-risk issue, with gantry-style globs on the base.
risky_world() {
  world auto
  issue_labels ready,auto-readied,risk:low
  timeline "[$READIED,$AUTO_LABELED,$(intake_result low)]"
  pr_labels ''
  on_main .github/gantry-risky-paths "$(printf 'Dockerfile\n/deploy/**\nschema.prisma\nlefthook.yml\n')"
}

test_a_slashless_risky_glob_matches_at_any_depth() {
  risky_world
  pr_commit svc/Dockerfile x
  assert_held "auto-readied and the PR changes risky paths: svc/Dockerfile"
}

test_a_risky_glob_with_a_leading_slash_matches_from_the_root() {
  risky_world
  pr_commit deploy/run.sh x
  assert_held "auto-readied and the PR changes risky paths: deploy/run.sh"
}

test_a_slashless_file_name_glob_matches_in_a_subfolder() {
  risky_world
  pr_commit db/schema.prisma x
  assert_held "auto-readied and the PR changes risky paths: db/schema.prisma"
}

test_a_nested_lefthook_config_waits_for_the_owner() {
  risky_world
  pr_commit pkg/lefthook.yml x
  assert_held "pkg/lefthook.yml"
}

test_a_capitalised_risk_label_counts() {
  world auto
  issue_labels ready,auto-readied,Risk:Moderate
  timeline "[$READIED,$AUTO_LABELED,$(intake_result low)]"
  pr_labels ''
  assert_held "auto-readied and is risk moderate"
}

# opt_in_change <base CLAUDE.md> <PR CLAUDE.md>: printf formats; the PR changes only this.
opt_in_change() {
  world auto
  base_settings "$1"
  commit CLAUDE.md "$(printf '%b' "$2")"
  in_pr
}

test_a_pr_removing_the_fences_around_the_opt_in_line_waits_for_the_owner() {
  # shellcheck disable=SC2016 # the backticks are a Markdown code fence
  opt_in_change 'shinstack-mode: auto\nfactory-merge-target: dev\n```\nfactory-auto-ready: true\n```\n' \
    'shinstack-mode: auto\nfactory-merge-target: dev\nfactory-auto-ready: true\n'
  assert_held "the PR changes the merge settings in CLAUDE.md"
}

test_a_pr_closing_a_stray_fence_above_the_opt_in_line_waits_for_the_owner() {
  # shellcheck disable=SC2016 # the backticks are a Markdown code fence
  opt_in_change 'shinstack-mode: auto\nfactory-merge-target: dev\n```\nexample\nfactory-auto-ready: true\n' \
    'shinstack-mode: auto\nfactory-merge-target: dev\n```\nexample\n```\nfactory-auto-ready: true\n'
  assert_held "the PR changes the merge settings in CLAUDE.md"
}

test_a_pr_uncommenting_the_opt_in_line_waits_for_the_owner() {
  opt_in_change 'shinstack-mode: auto\nfactory-merge-target: dev\n<!--\nfactory-auto-ready: true\n-->\n' \
    'shinstack-mode: auto\nfactory-merge-target: dev\n\nfactory-auto-ready: true\n\n'
  assert_held "the PR changes the merge settings in CLAUDE.md"
}

test_a_middle_double_star_risky_glob_spans_no_folder() {
  world auto
  issue_labels ready,auto-readied,risk:low
  timeline "[$READIED,$AUTO_LABELED,$(intake_result low)]"
  pr_labels ''
  on_main .github/gantry-risky-paths "$(printf 'src/**/auth.ts\n**/auth/**/token.ts\n')"
  pr_commit src/auth.ts x
  assert_held "auto-readied and the PR changes risky paths: src/auth.ts"
}

test_a_root_auth_folder_matches_a_double_star_glob_on_both_sides() {
  world auto
  issue_labels ready,auto-readied,risk:low
  timeline "[$READIED,$AUTO_LABELED,$(intake_result low)]"
  pr_labels ''
  on_main .github/gantry-risky-paths "$(printf '**/auth/**/token.ts\n')"
  pr_commit auth/token.ts x
  assert_held "auto-readied and the PR changes risky paths: auth/token.ts"
}

test_brackets_in_a_risky_glob_are_literal() {
  world auto
  issue_labels ready,auto-readied,risk:low
  timeline "[$READIED,$AUTO_LABELED,$(intake_result low)]"
  pr_labels ''
  on_main .github/gantry-risky-paths "$(printf 'app/[id]/page.tsx\nsrc/app/[...slug]/**\n')"
  pr_commit 'app/[id]/page.tsx' x
  pr_commit 'src/app/[...slug]/route.ts' x
  assert_held "auto-readied and the PR changes risky paths: app/?id?/page.tsx, src/app/?...slug?/route.ts"
}

test_a_bracket_glob_does_not_match_a_single_letter_folder() {
  world auto
  issue_labels ready,auto-readied,risk:low
  timeline "[$READIED,$AUTO_LABELED,$(intake_result low)]"
  pr_labels ''
  on_main .github/gantry-risky-paths "$(printf 'app/[id]/page.tsx\n')"
  pr_commit app/i/page.tsx x
  assert_merges
}

# --debrief (#160): a debrief's docs PR has no review or verify; only docs/solutions/ qualifies.
# docs_only_pr: app-7's only change is a note under docs/solutions/, at the head the PR reads.
docs_only_pr() {
  git rm -q feature.txt
  mkdir -p docs/solutions
  printf 'note\n' > docs/solutions/note.md
  git add docs/solutions/note.md
  git_q commit -m "docs: debrief notes"
  git_q push -f origin app-7
  HEAD_SHA=$(git rev-parse HEAD)
  pr OPEN false MERGEABLE CLEAN
  fixture gh pr merge 9 -R "$REPO" --squash --match-head-commit "$HEAD_SHA" < /dev/null
}
ship_debrief_status() {
  status=0
  sh "$FACTORY_ROOT/bin/sf-ship" --repo "$REPO" --debrief 7 9 > "$TEST_TMP/out" 2> "$TEST_TMP/err" || status=$?
}

test_debrief_docs_only_pr_merges_without_a_verdict_or_a_review() {
  world auto
  docs_only_pr
  pr_seq 1 OPEN false MERGEABLE CLEAN
  pr_seq 3 MERGED false MERGEABLE CLEAN "$HEAD_SHA" abc123
  ship_debrief_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "MERGED abc123" "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gantry-verdict-check")" "verdict checks"
  assert_eq 0 "$(count_calls "gh api repos/$REPO/issues/9/comments")" "review comment reads"
  assert_called "gh pr merge 9 -R $REPO --squash --match-head-commit $HEAD_SHA"
}

test_debrief_pr_that_touches_anything_outside_docs_solutions_waits_for_the_owner() {
  world auto
  # The default PR changes feature.txt.
  ship_debrief_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq PARKED "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
  assert_contains "$(fake_stdin)" "the debrief PR changes paths outside docs/solutions/"
}

# debrief_entry_pr <setup>: app-7's only change is what <setup> (a shell command) does under docs/solutions/.
debrief_entry_pr() {
  git rm -q feature.txt
  mkdir -p docs/solutions
  eval "$1"
  git_q commit -m "docs: debrief entry"
  git_q checkout -f HEAD
  git_q push -f origin app-7
  HEAD_SHA=$(git rev-parse HEAD)
  pr OPEN false MERGEABLE CLEAN
}

# assert_debrief_held <reason>: parked, nothing merged, and the one-line reason said.
assert_debrief_held() {
  ship_debrief_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq PARKED "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
  assert_contains "$(fake_stdin)" "$1"
}

test_debrief_pr_with_a_symlink_to_a_path_outside_docs_solutions_waits_for_the_owner() {
  world auto
  # shellcheck disable=SC2016 # eval'd inside debrief_entry_pr
  debrief_entry_pr 'git update-index --add --cacheinfo 120000,"$(printf ../../bin | git hash-object -w --stdin)",docs/solutions/lnk'
  assert_debrief_held "is not a regular non-executable file"
}

test_debrief_pr_with_a_symlink_to_an_absolute_path_waits_for_the_owner() {
  world auto
  # shellcheck disable=SC2016 # eval'd inside debrief_entry_pr
  debrief_entry_pr 'git update-index --add --cacheinfo 120000,"$(printf /etc/passwd | git hash-object -w --stdin)",docs/solutions/lnk'
  assert_debrief_held "is not a regular non-executable file"
}

test_debrief_pr_that_turns_a_note_into_a_symlink_waits_for_the_owner() {
  world auto
  # The note is already on main, so the PR only changes its type.
  git_q checkout main
  mkdir -p docs/solutions
  commit docs/solutions/note.md note
  git_q push origin main
  git_q checkout app-7
  git_q merge --no-edit main
  git_q push origin app-7
  # shellcheck disable=SC2016 # eval'd inside debrief_entry_pr
  debrief_entry_pr 'git update-index --cacheinfo 120000,"$(printf ../../bin | git hash-object -w --stdin)",docs/solutions/note.md'
  assert_debrief_held "is not a regular non-executable file"
}

test_debrief_pr_with_a_gitlink_waits_for_the_owner() {
  world auto
  # shellcheck disable=SC2016 # the setup is eval'd inside debrief_entry_pr, so it expands there
  debrief_entry_pr 'git update-index --add --cacheinfo 160000,"$(git rev-parse HEAD)",docs/solutions/sub && mkdir docs/solutions/sub'
  assert_debrief_held "is not a regular non-executable file"
}

test_debrief_pr_with_an_executable_file_waits_for_the_owner() {
  world auto
  # shellcheck disable=SC2016 # eval'd inside debrief_entry_pr
  debrief_entry_pr 'git update-index --add --cacheinfo 100755,"$(printf "#!/bin/sh\\n" | git hash-object -w --stdin)",docs/solutions/run.sh'
  assert_debrief_held "is not a regular non-executable file"
}

test_debrief_pr_with_no_net_change_waits_for_the_owner() {
  world auto
  debrief_entry_pr ':'
  assert_debrief_held "the debrief PR changes nothing"
}

test_debrief_pr_in_supervised_mode_is_left_ready_for_the_owner() {
  world supervised
  docs_only_pr
  ship_debrief_status
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq PARKED "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh pr merge")" "merge calls"
}

test_debrief_pr_with_a_failed_check_is_reported_without_stopping_the_closed_issue() {
  world auto
  docs_only_pr
  pr OPEN false MERGEABLE BLOCKED
  checks '[{"name":"gantry / ci-ok","bucket":"fail"}]'
  ship_debrief_status
  assert_eq 1 "$status" "exit status"
  assert_eq "STOPPED: required checks failed on PR #9: gantry / ci-ok" "$(last_line)" "result"
  assert_eq 0 "$(count_calls "gh issue comment")" "comments on the issue"
  assert_eq 0 "$(count_calls "gh issue edit")" "label edits"
}

test_debrief_pr_with_a_pending_check_is_retried() {
  world auto
  docs_only_pr
  pr OPEN false MERGEABLE BLOCKED
  checks '[{"name":"gantry / ci-ok","bucket":"pending"}]'
  SF_SHIP_WAIT=0 ship_debrief_status
  assert_eq 2 "$status" "exit status"
  assert_contains "$(last_line)" "RETRY: PR #9 still pending after 0s"
}
