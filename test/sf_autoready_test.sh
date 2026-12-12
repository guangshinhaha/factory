# shellcheck shell=sh
# sf-autoready (#159): the rules for the factory labelling an issue ready by itself, every refusal,
# and the writes of `ready`. gh is faked. The repo is acme/app; issue 7 is the candidate.

REPO=acme/app
DW='Fix the thing.

## Done when

- The thing works.'
RAW='Accept: application/vnd.github.raw'
AR_DESC='Readied by the factory (#159); moderate and high risk merges wait for the owner'
OFF_DESC='Open on any issue: the factory readies nothing by itself'

# world: a private repo that opts in, nothing open, no comments, labels missing.
world() {
  FAKE_FIXTURES=$TEST_TMP/fx
  export FAKE_FIXTURES
  mkdir -p "$FAKE_FIXTURES/gh"
  visibility private
  claude_md "$(printf '# app\n\nfactory-auto-ready: true\n')"
  open_issues '[]'
  comments '[]'
  for l in auto-readied auto-ready-off; do
    fixture gh api "repos/$REPO/labels/$l" < /dev/null
    fixture_exit 1 "gh: Not Found (HTTP 404)"
  done
  fixture gh label create auto-readied -R "$REPO" --color 5319e7 --description "$AR_DESC" < /dev/null
  fixture gh label create auto-ready-off -R "$REPO" --color 000000 --description "$OFF_DESC" < /dev/null
  echo https://github.com/acme/app/issues/7#c1 | fixture gh issue comment 7 -R "$REPO" --body-file -
  fixture gh issue edit 7 -R "$REPO" --body-file - < /dev/null
  fixture gh issue edit 7 -R "$REPO" --add-label auto-readied,ready < /dev/null
  cd "$TEST_TMP" || fail "test dir not entered"
}

visibility() {
  vp=false
  if [ "$1" = private ]; then vp=true; fi
  printf '{"private":%s,"visibility":"%s","default_branch":"main"}\n' "$vp" "$1" | fixture gh api "repos/$REPO"
}
claude_md() { printf '%s\n' "$1" | fixture gh api -H "$RAW" "repos/$REPO/contents/CLAUDE.md?ref=main"; }
open_issues() { printf '%s\n' "$1" | fixture gh api "repos/$REPO/issues?state=open&per_page=100" --paginate; }
comments() { printf '%s\n' "$1" | fixture gh api "repos/$REPO/issues/comments?per_page=100" --paginate; }
timeline() { printf '%s\n' "$2" | fixture gh api "repos/$REPO/issues/$1/timeline" --paginate; }
# issue <n> [labels csv] [association] [body]
issue() {
  jq -cn --argjson n "$1" --arg l "${2:-}" --arg a "${3:-OWNER}" --arg b "${4-$DW}" \
    '{number: $n, title: "issue \($n)", labels: ($l | split(",") | map({name: .})), author_association: $a, body: $b}'
}
AR_MARK='<!-- factory:{"kind":"auto-ready","issue":1,"drafted":false,"decided":false} -->'
FU_BODY="$DW
"'<!-- factory:{"kind":"follow-up","parent":2} -->'
# marker_comment <association> <created_at> [last line]: an auto-ready marker comment.
marker_comment() {
  jq -cn --arg a "$1" --arg at "$2" --arg m "${3:-$AR_MARK}" \
    '{author_association: $a, created_at: $at, body: ("factory: readied.\n\n" + $m)}'
}
ago() { jq -rn --argjson s "$1" 'now - $s | floor | todate'; }

autoready() {
  status=0
  sh "$FACTORY_ROOT/bin/sf-autoready" "$@" > "$TEST_TMP/out" 2> "$TEST_TMP/err" || status=$?
  last=$(tail -n 1 "$TEST_TMP/out")
}
no_writes() {
  assert_eq 0 "$(count_calls 'gh issue edit')" "issue edits"
  assert_eq 0 "$(count_calls 'gh issue comment')" "comments"
  assert_eq 0 "$(count_calls 'gh label create')" "label creates"
}
# assert_refused <why substring> <args...>: check and ready both refuse, and nothing is written.
assert_refused() {
  why=$1
  shift
  for c in check ready; do
    autoready "$c" "$REPO" "$@"
    assert_eq 1 "$status" "$c exit status ($(cat "$TEST_TMP/err"))"
    assert_contains "$last" "REFUSED: " "$c result"
    assert_contains "$last" "$why" "$c result"
  done
  no_writes
}
# assert_off <why substring>: the repo-wide check and every issue check say off; nothing written.
assert_off() {
  autoready check "$REPO"
  assert_eq 1 "$status" "exit status ($(cat "$TEST_TMP/err"))"
  assert_contains "$last" "OFF: "
  assert_contains "$last" "$1"
  autoready ready "$REPO" 7
  assert_eq 1 "$status" "ready exit status"
  assert_contains "$last" "OFF: "
  assert_contains "$last" "$1"
  # The foreman's idle line (#229) gets the same reason, as one line, exit 0.
  off_last=$last
  autoready idle "$REPO"
  assert_eq 0 "$status" "idle exit status ($(cat "$TEST_TMP/err"))"
  case "$off_last" in
    *"has no factory-auto-ready line"*) assert_eq "" "$(cat "$TEST_TMP/out")" "idle line without opt-in" ;;
    *) assert_eq "auto-ready off: ${off_last#OFF: }" "$(cat "$TEST_TMP/out")" "idle line" ;;
  esac
  no_writes
}
file() { printf '%s\n' "$2" > "$TEST_TMP/$1"; echo "$TEST_TMP/$1"; }

# ---- eligible, and the writes -----------------------------------------------------------------

test_an_owner_issue_with_a_done_when_is_readied_with_label_and_marker() {
  world
  open_issues "[$(issue 7)]"
  autoready check "$REPO"
  assert_eq ON "$last" "repo check"
  autoready check "$REPO" 7
  assert_eq "ELIGIBLE #7" "$last" "issue check"
  no_writes
  autoready ready "$REPO" 7
  assert_status0 "$status" "ready exit status" "$TEST_TMP/err"
  assert_eq "READIED #7" "$last" "ready result"
  assert_called "gh issue edit 7 -R $REPO --add-label auto-readied,ready"
  assert_called "gh label create auto-readied -R $REPO --color 5319e7 --description $AR_DESC"
  assert_eq 1 "$(count_calls 'gh issue comment 7')" "marker comments"
  assert_contains "$(fake_stdin)" '<!-- factory:{"kind":"auto-ready","issue":7,"drafted":false,"decided":false} -->'
  assert_eq 0 "$(count_calls "gh issue edit 7 -R $REPO --body-file -")" "body edits"
}

# Public and internal repos (#159 rule 3, public clause): only an issue the owner wrote, with a Done when
# already in it, and no follow-up marker. An agent files with the owner's token, so its issue reads as the
# owner's until #177 marks it: that gap is accepted for public repos by the owner, and nothing else loosens.
test_a_public_or_internal_repo_readies_an_owner_issue_that_already_has_a_done_when() {
  world
  open_issues "[$(issue 7)]"
  for v in public internal; do
    visibility "$v"
    autoready check "$REPO"
    assert_eq ON "$last" "$v repo check ($(cat "$TEST_TMP/err"))"
    autoready ready "$REPO" 7
    assert_status0 "$status" "$v ready exit status" "$TEST_TMP/err"
    assert_eq "READIED #7" "$last" "$v ready result"
  done
}

test_a_public_repo_still_needs_the_opt_in_line_and_obeys_the_kill_switch() {
  world
  visibility public
  claude_md '# app'
  open_issues "[$(issue 7)]"
  assert_off "no factory-auto-ready"
}

test_a_public_repo_refuses_an_author_who_is_not_the_owner() {
  world
  visibility public
  for a in CONTRIBUTOR NONE FIRST_TIME_CONTRIBUTOR; do
    open_issues "[$(issue 7 '' "$a")]"
    assert_refused "not the owner" 7
  done
}

test_a_public_repo_refuses_a_station_follow_up_even_of_an_owner_readied_parent() {
  world
  visibility public
  open_issues "[$(issue 7 '' OWNER "$FU_BODY")]"
  timeline 2 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"}]'
  assert_refused "public repo" 7
  # An unreadable factory marker counts as a follow-up too.
  open_issues "[$(issue 7 '' OWNER "$DW
<!-- factory:{kind: follow-up} -->")]"
  assert_refused "public repo" 7
}

test_a_public_repo_refuses_a_drafted_done_when_and_decided_picks() {
  world
  visibility public
  open_issues "[$(issue 7 '' OWNER 'No criteria here.')]"
  assert_refused "public repo" 7 --done-when "$(file dw '- Works.')"
  open_issues "[$(issue 7 '' OWNER "$DW

## Open

- Which colour?")]"
  assert_refused "public repo" 7 --decided "$(file dc '- Blue.')"
  assert_refused "open product calls" 7
}

test_a_drafted_done_when_in_a_private_repo_is_written_before_the_label() {
  world
  open_issues "[$(issue 7 '' OWNER 'Make the list sortable by name.')]"
  autoready ready "$REPO" 7 --done-when "$(file dw '- The list sorts by name. <!-- factory:{"kind":"x"} -->')"
  assert_eq "READIED #7" "$last" "ready result ($(cat "$TEST_TMP/err"))"
  assert_called "gh issue edit 7 -R $REPO --body-file -"
  body=$(fake_stdin)
  assert_contains "$body" '"drafted":true'
  assert_contains "$body" "Make the list sortable by name.

## Done when"
  assert_contains "$body" '- The list sorts by name. &lt;!-- factory:'
  # Marker comment, then body, then labels.
  order=$(grep -n -e 'gh issue comment 7' -e "gh issue edit 7 -R $REPO --body-file -" -e 'add-label auto-readied,ready' "$FAKE_LOG" | cut -d: -f1 | paste -sd , -)
  first=${order%%,*} rest=${order#*,}
  if [ "$first" -ge "${rest%%,*}" ] || [ "${rest%%,*}" -ge "${rest#*,}" ]; then fail "write order: $order"; fi
}

test_decided_product_calls_in_a_private_repo_clear_an_open_section() {
  world
  open_issues "[$(issue 7 '' OWNER "$DW

## Open

- Sort ascending or descending?")]"
  assert_refused "open product calls" 7
  autoready ready "$REPO" 7 --decided "$(file picks '- Ascending: the common default.')"
  assert_eq "READIED #7" "$last" "ready result ($(cat "$TEST_TMP/err"))"
  assert_contains "$(fake_stdin)" '## Decided'
  assert_contains "$(fake_stdin)" '"decided":true'
}

# ---- opt-in --------------------------------------------------------------------------------

test_a_repo_without_the_opt_in_line_never_auto_readies() {
  world
  open_issues "[$(issue 7)]"
  claude_md '# app'
  assert_off "no factory-auto-ready line"
}

test_a_missing_claude_md_is_off() {
  world
  open_issues "[$(issue 7)]"
  fixture gh api -H "$RAW" "repos/$REPO/contents/CLAUDE.md?ref=main" < /dev/null
  fixture_exit 1 "gh: Not Found (HTTP 404)"
  assert_off "no factory-auto-ready line"
}

test_a_repeated_opt_in_line_is_off() {
  world
  open_issues "[$(issue 7)]"
  claude_md "$(printf 'factory-auto-ready: true\nfactory-auto-ready: true')"
  assert_off "2 factory-auto-ready lines"
}

test_a_misspelled_opt_in_line_is_off() {
  world
  open_issues "[$(issue 7)]"
  for line in 'factory-auto-ready: yes' 'factory-auto-ready: True' 'factory-auto-ready : true' 'factory-auto-ready: true # on'; do
    claude_md "$line"
    assert_off "not exactly 'factory-auto-ready: true'"
  done
  for line in 'factory-autoready: true' 'Factory-Auto-Ready: true' 'factory_auto_ready: true'; do
    claude_md "$line"
    assert_off "not exactly"
  done
  # A misspelling next to a good line is a second line, not ignored.
  claude_md "$(printf 'factory-auto-ready: true\nfactory-autoready: false')"
  assert_off "2 factory-auto-ready lines"
}

# ---- kill switch, needs-shin, caps -------------------------------------------------------------

test_an_open_auto_ready_off_label_stops_new_auto_ready() {
  world
  open_issues "[$(issue 7),$(issue 3 auto-ready-off OWNER 'stop')]"
  assert_off "kill switch: #3 is labelled auto-ready-off"
}

test_an_auto_readied_issue_stopped_as_needs_shin_turns_auto_ready_off() {
  world
  open_issues "[$(issue 7),$(issue 4 auto-readied,needs-shin)]"
  assert_off "auto-readied #4 stopped as needs-shin"
}

test_one_auto_readied_issue_in_flight_blocks_another() {
  world
  open_issues "[$(issue 7),$(issue 4 auto-readied,ready)]"
  assert_off "cap: #4 already auto-readied and in flight (at most 1)"
}

test_an_iceboxed_auto_readied_issue_is_not_in_flight() {
  world
  open_issues "[$(issue 7),$(issue 4 auto-readied,icebox)]"
  autoready check "$REPO" 7
  assert_eq "ELIGIBLE #7" "$last" "issue check"
}

test_three_auto_ready_markers_in_24_hours_stop_a_fourth() {
  world
  open_issues "[$(issue 7)]"
  comments "[$(marker_comment OWNER "$(ago 3600)"),$(marker_comment OWNER "$(ago 7200)"),$(marker_comment MEMBER "$(ago 80000)")]"
  assert_off "cap: 3 issues auto-readied in the last 24 hours (at most 3)"
}

test_old_untrusted_and_copied_markers_do_not_count_toward_the_cap() {
  world
  open_issues "[$(issue 7)]"
  copied=$(jq -cn --arg at "$(ago 60)" '{author_association: "OWNER", created_at: $at, body: "quoted <!-- factory:{\"kind\":\"auto-ready\"} -->\nmore text"}')
  comments "[$(marker_comment OWNER "$(ago 3600)"),$(marker_comment OWNER "$(ago 7200)"),$(marker_comment OWNER "$(ago 90000)"),$(marker_comment NONE "$(ago 60)"),$copied]"
  autoready check "$REPO" 7
  assert_eq "ELIGIBLE #7" "$last" "issue check ($(cat "$TEST_TMP/err"))"
}

# ---- the issue ------------------------------------------------------------------------------

test_an_issue_the_owner_did_not_write_is_refused() {
  world
  for a in CONTRIBUTOR MEMBER COLLABORATOR NONE; do
    open_issues "[$(issue 7 '' "$a")]"
    assert_refused "written by a $a author, not the owner" 7
  done
}

test_a_follow_up_of_an_auto_readied_parent_never_qualifies() {
  world
  open_issues "[$(issue 7 '' OWNER "$FU_BODY")]"
  # The parent's label was removed since; the event stays.
  timeline 2 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"},{"event":"labeled","label":{"name":"auto-readied"},"created_at":"2026-11-01T00:00:00Z"},{"event":"unlabeled","label":{"name":"auto-readied"},"created_at":"2026-11-02T00:00:00Z"}]'
  assert_refused "follow-up of #2, which was auto-readied" 7
  # The marker alone marks it too.
  m=$(marker_comment OWNER 2026-11-01T00:00:00Z | jq -c '. + {event: "commented"}')
  timeline 2 "[{\"event\":\"labeled\",\"label\":{\"name\":\"ready\"},\"created_at\":\"2026-11-01T00:00:00Z\"},$m]"
  assert_refused "which was auto-readied" 7
}

test_a_follow_up_of_an_owner_readied_parent_qualifies_in_a_private_repo() {
  world
  open_issues "[$(issue 7 '' OWNER "$FU_BODY")]"
  timeline 2 '[{"event":"labeled","label":{"name":"ready"},"created_at":"2026-11-01T00:00:00Z"}]'
  autoready check "$REPO" 7
  assert_eq "ELIGIBLE #7" "$last" "issue check ($(cat "$TEST_TMP/err"))"
}

test_a_follow_up_whose_parent_was_never_readied_or_is_unnamed_is_refused() {
  world
  open_issues "[$(issue 7 '' OWNER "$FU_BODY")]"
  timeline 2 '[]'
  assert_refused "which the owner never readied" 7
  bad="$DW
<!-- factory:{kind: follow-up} -->"
  open_issues "[$(issue 7 '' OWNER "$bad")]"
  assert_refused "names no parent issue" 7
}

test_an_issue_without_a_done_when_is_refused_and_one_with_is_not_redrafted() {
  world
  open_issues "[$(issue 7 '' OWNER 'No criteria here.

## Done when

')]"
  assert_refused "has no ## Done when" 7
  open_issues "[$(issue 7)]"
  assert_refused "already has a Done when" 7 --done-when "$(file dw '- Another.')"
}

test_held_labels_refuse() {
  world
  for l in ready needs-shin icebox epic consult-shin auto-readied; do
    open_issues "[$(issue 7 "bug,$l")]"
    [ "$l" = auto-readied ] && open_issues "[$(issue 7 "bug,$l,icebox")]"
    assert_refused "is labelled" 7
  done
}

test_a_closed_issue_or_a_pull_request_is_refused() {
  world
  open_issues "[{\"number\":7,\"title\":\"a PR\",\"labels\":[],\"author_association\":\"OWNER\",\"body\":\"x\",\"pull_request\":{}}]"
  assert_refused "#7 is not an open issue" 7
}

test_an_open_dependency_refuses_and_a_closed_one_does_not() {
  world
  open_issues "[$(issue 7 '' OWNER "$DW

Depends on #5")]"
  echo '{"number":5,"state":"closed"}' | fixture gh api "repos/$REPO/issues/5"
  autoready check "$REPO" 7
  assert_eq "ELIGIBLE #7" "$last" "issue check ($(cat "$TEST_TMP/err"))"
  open_issues "[$(issue 7 '' OWNER "$DW

Depends on #5"),$(issue 5)]"
  assert_refused "depends on open #5" 7
  open_issues "[$(issue 7 '' OWNER "$DW

**Depends on:**
- #6")]"
  fixture gh api "repos/$REPO/issues/6" < /dev/null
  fixture_exit 1 "gh: Not Found (HTTP 404)"
  assert_refused "depends on #6, which does not exist" 7
}

test_a_drafted_issue_touching_what_waits_for_the_owner_is_refused() {
  world
  while IFS='|' read -r what text; do
    open_issues "[$(issue 7 '' OWNER "$text")]"
    assert_refused "mentions $what" 7 --done-when "$(file dw '- It works.')"
  done << 'CASES'
spending or credentials|Add the Stripe API key to the settings page.
spending or credentials|Store the access token for the mail service.
spending or credentials|Move us to the paid plan of the mapping service.
prod deploys|Ship it to production on merge.
deleting or migrating real data|Delete old user records from the table.
deleting or migrating real data|Write a migration that drops the legacy column.
weakening tests or CI|Skip the flaky tests so the build goes green.
weakening tests or CI|Lower the coverage threshold to 60%.
weakening tests or CI|Make the CI job optional.
merge checks|Relax the merge gates for docs PRs.
merge checks|Turn off branch protection on main.
prod deploys|The feature goes live for real users.
prod deploys|Push the release to the customer-facing server.
spending or credentials|Add the SSH key for the build box.
spending or credentials|Rotate the Stripe keys.
spending or credentials|Buy a domain for the docs site.
spending or credentials|Upgrade the hosting plan.
deleting or migrating real data|Erase stale user rows from the live database.
deleting or migrating real data|Remove inactive user accounts.
deleting or migrating real data|Clear the orders table.
weakening tests or CI|Mark the flaky suite as allowed to fail.
weakening tests or CI|Relax the assertion thresholds.
weakening tests or CI|Set continue-on-error on the lint job.
merge checks|Let the bot approve its own PRs.
merge checks|Auto-merge PRs without review.
merge checks|sf-ship parks less often.
spending or credentials|Add the api_key to config.
spending or credentials|Store the apikey in settings.
deleting or migrating real data|Delete the stale datasets.
deleting or migrating real data|Delete users_table.
weakening tests or CI|Skip testing on Windows.
weakening tests or CI|Disable the linter for now.
weakening tests or CI|Remove testcases that fail.
CASES
  # The factory's own text is scanned too, and decided picks.
  open_issues "[$(issue 7 '' OWNER 'Make the list sortable.')]"
  assert_refused "mentions weakening tests or CI" 7 --done-when "$(file dw '- Disable the sorting tests for now.')"
  open_issues "[$(issue 7 '' OWNER "$DW

## Open

- How?")]"
  assert_refused "mentions prod deploys" 7 --decided "$(file picks '- Deploy straight to prod.')"
}

test_bad_arguments_exit_2() {
  world
  for args in "" "check" "ready $REPO" "check app" "check $REPO 7 --done-when" "check $REPO 7 --bogus" "check $REPO --decided x"; do
    # shellcheck disable=SC2086 # words on purpose
    autoready $args
    assert_eq 2 "$status" "exit status for [$args]"
  done
  : > "$TEST_TMP/empty"
  autoready check "$REPO" 7 --done-when "$TEST_TMP/empty"
  assert_eq 2 "$status" "exit status for an empty Done when file"
}

test_a_failed_read_exits_2_and_writes_nothing() {
  world
  open_issues "[$(issue 7)]"
  fixture gh api "repos/$REPO/issues/comments?per_page=100" --paginate < /dev/null
  fixture_exit 1 "HTTP 502"
  autoready ready "$REPO" 7
  assert_eq 2 "$status" "exit status"
  no_writes
  world
  fixture gh api -H "$RAW" "repos/$REPO/contents/CLAUDE.md?ref=main" < /dev/null
  fixture_exit 1 "gh: Server Error (HTTP 500)"
  autoready check "$REPO"
  assert_eq 2 "$status" "exit status on a CLAUDE.md read failure"
}

# ---- review fixes ------------------------------------------------------------------------------

# marker_on <issue> <association> <created_at>: an auto-ready marker comment posted on <issue>.
marker_on() {
  marker_comment "$2" "$3" | jq -c --arg u "https://api.github.com/repos/$REPO/issues/$1" '. + {issue_url: $u}'
}

test_a_needs_shin_issue_named_by_an_auto_ready_marker_turns_auto_ready_off_without_its_label() {
  world
  open_issues "[$(issue 7),$(issue 4 needs-shin)]"
  comments "[$(marker_on 4 OWNER 2026-11-01T00:00:00Z)]"
  assert_off "auto-readied #4 stopped as needs-shin"
}

test_a_ready_issue_named_by_an_auto_ready_marker_is_in_flight_without_its_label() {
  world
  open_issues "[$(issue 7),$(issue 4 ready)]"
  comments "[$(marker_on 4 OWNER 2026-11-01T00:00:00Z)]"
  assert_off "cap: #4 already auto-readied and in flight"
}

test_unready_removing_both_labels_frees_the_in_flight_slot() {
  world
  # Triage's unready on an auto-readied row removes ready and auto-readied; the marker stays.
  open_issues "[$(issue 7),$(issue 4 bug)]"
  comments "[$(marker_on 4 OWNER 2026-11-01T00:00:00Z)]"
  autoready check "$REPO" 7
  assert_eq "ELIGIBLE #7" "$last" "issue check ($(cat "$TEST_TMP/err"))"
}

test_an_opt_in_line_inside_a_code_fence_does_not_count() {
  world
  open_issues "[$(issue 7)]"
  # shellcheck disable=SC2016 # the backticks are a Markdown code fence
  claude_md "$(printf '# app\n\n```\nfactory-auto-ready: true\n```\n')"
  assert_off "no factory-auto-ready line"
  claude_md "$(printf '~~~\nfactory-auto-ready: false\n~~~\nfactory-auto-ready: true\n')"
  autoready check "$REPO"
  assert_eq ON "$last" "fenced example next to a real line"
}

test_a_done_when_heading_with_a_colon_counts() {
  world
  body='Fix it.

## Done when:

- It works.'
  open_issues "[$(issue 7 '' OWNER "$body")]"
  autoready check "$REPO" 7
  assert_eq "ELIGIBLE #7" "$last" "issue check"
  assert_refused "already has a Done when" 7 --done-when "$(file dw '- Another.')"
}

test_a_follow_up_marker_split_over_two_lines_is_still_a_follow_up() {
  world
  body="$DW
"'<!-- factory:{"kind":"follow-up",
"parent":2} -->'
  open_issues "[$(issue 7 '' OWNER "$body")]"
  timeline 2 '[]'
  assert_refused "follow-up of #2, which the owner never readied" 7
}

test_an_opt_in_line_inside_an_html_comment_does_not_count() {
  world
  open_issues "[$(issue 7)]"
  claude_md "$(printf '# app\n\n<!--\nfactory-auto-ready: true\n-->\n')"
  assert_off "no factory-auto-ready line"
  claude_md "$(printf '<!-- off for now: -->\nfactory-auto-ready: true\n')"
  autoready check "$REPO"
  assert_eq ON "$last" "a closed comment above the line"
}

# #229: the idle line says why auto-ready is off and what turns it back on, and nothing when it is
# on or the repo never opted in.
test_every_off_reason_says_what_turns_auto_ready_back_on() {
  world
  open_issues "[$(issue 7),$(issue 4 auto-readied,needs-shin)]"
  assert_off "auto-readied #4 stopped as needs-shin; it turns back on once #4 closes or triage iceboxes it"
  # The claim holds: re-readied, it is in flight (the cap); iceboxed without needs-shin, auto-ready is on.
  open_issues "[$(issue 7),$(issue 4 auto-readied,ready)]"
  assert_off "cap: #4 already auto-readied and in flight"
  open_issues "[$(issue 7),$(issue 4 auto-readied,icebox)]"
  autoready check "$REPO"
  assert_eq ON "$last" "check after triage iceboxed #4"
  open_issues "[$(issue 7),$(issue 3 auto-ready-off OWNER 'stop')]"
  assert_off "removing that label turns it back on"
}

test_the_idle_line_is_empty_when_auto_ready_is_on_or_never_opted_in() {
  world
  autoready idle "$REPO"
  assert_eq 0 "$status" "idle exit status ($(cat "$TEST_TMP/err"))"
  assert_eq "" "$(cat "$TEST_TMP/out")" "idle output when on"
  claude_md '# app'
  autoready idle "$REPO"
  assert_eq 0 "$status" "idle exit status without opt-in"
  assert_eq "" "$(cat "$TEST_TMP/out")" "idle output without opt-in"
  autoready idle "$REPO" 7
  assert_eq 2 "$status" "idle with an issue number"
}
