# shellcheck shell=sh
# shellcheck disable=SC2016 # jq programs in single quotes
# sf-reclaim (#173): build output of idle factory worktrees is removed, only as declared on origin's
# default branch, only when git ignores it, and never through a link or outside the worktree.

# shellcheck source=test/act_world.sh
. "$FACTORY_ROOT/test/act_world.sh"

# free_mb <n>: df -P reports <n> MB free.
free_mb() {
  printf '#!/bin/sh\necho "Filesystem 1024-blocks Used Available Capacity Mounted on"\necho "/dev/x 100000000 1 %s 1%% /"\n' "$(($1 * 1024))" > "$TEST_TMP/bin/df"
  chmod +x "$TEST_TMP/bin/df"
}

# declare_dirs <line>: CLAUDE.md on origin/main gets that line (the checkout stays on main).
declare_dirs() {
  printf '# app\n\nshinstack-mode: auto\n%s\n' "$1" > "$TEST_TMP/app/CLAUDE.md"
  { git -C "$TEST_TMP/app" commit -qam "declare build dirs" && git -C "$TEST_TMP/app" push -q origin main 2> /dev/null; } \
    || fail "CLAUDE.md not pushed"
}

# reclaim_world: issue 7's build worktree app.worktrees/app-7 holds shell/target (ignored), a tracked
# file and .env (ignored, undeclared); its build dispatch is done (thread completed, result posted).
# Sets $wt and $d. The main checkout holds a shell/target of its own.
reclaim_world() {
  world
  free_mb 100000
  printf 'target/\n.env\n' > "$TEST_TMP/app/.gitignore"
  mkdir -p "$TEST_TMP/app/shell"
  echo keep > "$TEST_TMP/app/shell/main.rs"
  git -C "$TEST_TMP/app" add .gitignore shell/main.rs && git -C "$TEST_TMP/app" commit -qm src && git -C "$TEST_TMP/app" push -q origin main 2> /dev/null
  declare_dirs 'factory-build-dirs: shell/target'
  mkdir -p "$TEST_TMP/app.worktrees"
  git -C "$TEST_TMP/app" worktree add -q -b app-7 "$TEST_TMP/app.worktrees/app-7" main
  wt=$(wt_path)
  mkdir -p "$wt/shell/target/debug" "$TEST_TMP/app/shell/target"
  echo obj > "$wt/shell/target/debug/app.o"
  echo SECRET=1 > "$wt/.env"
  echo obj > "$TEST_TMP/app/shell/target/main.o"
  repo=$REPO
  tmp=$TEST_TMP/proc
  mkdir -p "$tmp"
  # shellcheck source=lib/orch-t3.sh
  . "$FACTORY_ROOT/lib/orch-t3.sh"
  run=$(orch_run_create "factory $REPO#7" | jq -r '.result.runId')
  bt=$(echo brief | orch_task_create "$run" build '[]' | jq -r '.result.taskId')
  d=$(orch_worker_start "$bt" claude sonnet "path:$wt" "$run" | jq -r '.result.dispatchId')
  thread "$d" completed
  result_marker "$d" "$BUILT"
}

# reclaim_run [VAR=value...]: one sf-reclaim run from the main checkout, with those variables exported;
# stdout, stderr and exit status in out, err, rc.
reclaim_run() {
  rc=0
  (
    for v in "$@"; do export "${v?}"; done
    unset FACTORY_T3_CACHE
    cd "$TEST_TMP/app" && sh "$FACTORY_ROOT/bin/sf-reclaim" --repo "$REPO"
  ) > "$TEST_TMP/out" 2> "$TEST_TMP/err" || rc=$?
  out=$(cat "$TEST_TMP/out")
  err=$(cat "$TEST_TMP/err")
}

kept() { [ -f "$wt/shell/target/debug/app.o" ] || fail "build output removed: $err"; }

test_an_idle_worktrees_declared_ignored_folder_is_removed_and_nothing_else() {
  reclaim_world
  reclaim_run
  assert_eq 0 "$rc" "exit status ($err)"
  assert_eq "reclaimed $wt/shell/target" "$out" "stdout"
  [ ! -e "$wt/shell/target" ] || fail "build output kept"
  assert_eq SECRET=1 "$(cat "$wt/.env")" ".env"
  assert_eq keep "$(cat "$wt/shell/main.rs")" "tracked file"
  [ -f "$TEST_TMP/app/shell/target/main.o" ] || fail "the main checkout's build output was removed"
  reclaim_run
  assert_eq 0 "$rc" "second run ($err)"
  assert_eq "" "$out" "second run stdout"
}

test_a_running_thread_keeps_the_build_output() {
  reclaim_world
  thread "$d" running
  reclaim_run
  assert_eq 0 "$rc" "exit status ($err)"
  kept
  assert_contains "$err" "in use by thread thr-$d" "stderr"
}

test_a_waiting_thread_keeps_the_build_output() {
  reclaim_world
  thread "$d" waiting
  reclaim_run
  kept
  assert_contains "$err" "in use" "stderr"
}

test_an_open_dispatch_with_no_thread_yet_keeps_the_build_output() {
  reclaim_world
  b2=$(echo brief | orch_task_create "$run" "build r2" '[]' | jq -r '.result.taskId')
  orch_worker_start "$b2" claude sonnet "path:$wt" "$run" > /dev/null
  reclaim_run
  assert_eq 0 "$rc" "exit status ($err)"
  kept
  assert_contains "$err" "still open" "stderr"
}

test_no_thread_snapshot_removes_nothing() {
  reclaim_world
  rm -f "$THREADS"
  reclaim_run
  assert_eq 1 "$rc" "exit status"
  kept
  assert_contains "$err" "no thread snapshot" "stderr"
}

test_a_folder_git_does_not_ignore_is_kept() {
  reclaim_world
  echo '.env' > "$wt/.gitignore"
  reclaim_run
  kept
  assert_contains "$err" "git does not ignore it" "stderr"
}

test_a_folder_holding_a_tracked_file_is_kept() {
  reclaim_world
  git -C "$wt" add -f shell/target/debug/app.o
  git -C "$wt" commit -qm "track a build file"
  reclaim_run
  kept
  # git already counts a folder holding a tracked file as not ignored; the ls-files check backs that up.
  assert_contains "$err" "shell/target kept: git" "stderr"
}

test_a_symbolic_link_is_never_followed() {
  reclaim_world
  mkdir -p "$TEST_TMP/elsewhere/target"
  echo precious > "$TEST_TMP/elsewhere/target/f"
  rm -rf "$wt/shell/target"
  # Git Bash copies on `ln -s` unless asked for a native link.
  MSYS=winsymlinks:nativestrict ln -s "$TEST_TMP/elsewhere/target" "$wt/shell/target" 2> /dev/null || :
  if [ ! -L "$wt/shell/target" ]; then
    echo "     note: this host makes no symbolic links; nothing to test" >&2
    return 0
  fi
  reclaim_run
  [ -f "$TEST_TMP/elsewhere/target/f" ] || fail "a file through the link was removed"
  [ -L "$wt/shell/target" ] || fail "the link was removed"
  assert_contains "$err" "symbolic link" "stderr"
  # A link higher up the path.
  rm "$wt/shell/target"
  mv "$wt/shell" "$TEST_TMP/elsewhere/shell"
  mkdir -p "$TEST_TMP/elsewhere/shell/target"
  echo precious > "$TEST_TMP/elsewhere/shell/target/g"
  MSYS=winsymlinks:nativestrict ln -s "$TEST_TMP/elsewhere/shell" "$wt/shell"
  reclaim_run
  [ -f "$TEST_TMP/elsewhere/shell/target/g" ] || fail "a file under a linked parent was removed"
}

test_a_path_that_could_escape_the_worktree_refuses_the_whole_line() {
  reclaim_world
  for bad in /tmp '../app/shell/target' 'shell/../../app/shell/target' '.git' 'shell/./target' 'shell//target' '-rf' 'shell/target/' 'a;b' 'x~y' 'shell/tårget' 'a,' ',a' 'a,,b'; do
    declare_dirs "factory-build-dirs: shell/target,$bad"
    # A UTF-8 locale, where a shell's [!A-Za-z] can let a non-ASCII letter through.
    reclaim_run LC_ALL=en_US.UTF-8
    assert_eq 1 "$rc" "exit status for [$bad]"
    kept
    assert_eq "" "$out" "stdout for [$bad]"
    assert_contains "$err" "nothing reclaimed" "stderr for [$bad]"
  done
}

test_a_malformed_or_repeated_line_removes_nothing() {
  reclaim_world
  declare_dirs '- factory-build-dirs: shell/target'
  reclaim_run
  assert_eq 1 "$rc" "exit status (bullet)"
  kept
  declare_dirs "factory-build-dirs: shell/target
factory-build-dirs: other"
  reclaim_run
  assert_eq 1 "$rc" "exit status (repeat)"
  assert_contains "$err" "repeats factory-build-dirs" "stderr"
  kept
  declare_dirs 'factory-build-dirs:'
  reclaim_run
  assert_eq 1 "$rc" "exit status (empty)"
  kept
}

test_a_line_only_on_the_worktrees_branch_does_not_take_effect() {
  reclaim_world
  declare_dirs 'factory-build-dirs: other/target'
  # The PR branch widens the list; only origin's default branch counts.
  printf '# app\n\nfactory-build-dirs: shell/target\n' > "$wt/CLAUDE.md"
  git -C "$wt" commit -qam "widen the list"
  git -C "$wt" push -q origin app-7 2> /dev/null
  reclaim_run
  assert_eq 0 "$rc" "exit status ($err)"
  kept
  assert_eq "" "$out" "stdout"
}

test_no_declared_line_reads_no_records() {
  reclaim_world
  declare_dirs ''
  : > "$FAKE_LOG"
  reclaim_run
  assert_eq 0 "$rc" "exit status ($err)"
  kept
  assert_eq 0 "$(count_calls "gh api")" "gh api calls"
}

test_only_factory_worktrees_of_this_checkout_are_touched() {
  reclaim_world
  # A worktree outside <checkout>.worktrees on a factory branch name, and one inside on another branch.
  git -C "$TEST_TMP/app" worktree add -q -b app-8 "$TEST_TMP/outside" main
  git -C "$TEST_TMP/app" worktree add -q -b other-9 "$TEST_TMP/app.worktrees/other-9" main
  for o in "$TEST_TMP/outside" "$TEST_TMP/app.worktrees/other-9"; do
    mkdir -p "$o/shell/target" && echo obj > "$o/shell/target/x.o"
  done
  reclaim_run
  assert_eq 0 "$rc" "exit status ($err)"
  [ -f "$TEST_TMP/outside/shell/target/x.o" ] || fail "a worktree outside app.worktrees was reclaimed"
  [ -f "$TEST_TMP/app.worktrees/other-9/shell/target/x.o" ] || fail "a non-factory branch was reclaimed"
  [ ! -e "$wt/shell/target" ] || fail "the factory worktree was not reclaimed"
}

test_run_from_a_worktree_instead_of_the_main_checkout_removes_nothing() {
  reclaim_world
  rc=0
  (unset FACTORY_T3_CACHE; cd "$wt" && sh "$FACTORY_ROOT/bin/sf-reclaim" --repo "$REPO") > /dev/null 2> "$TEST_TMP/err" || rc=$?
  assert_eq 1 "$rc" "exit status"
  kept
  assert_contains "$(cat "$TEST_TMP/err")" "not the repo's main checkout" "stderr"
}

test_low_disk_is_reported_and_plenty_is_not() {
  reclaim_world
  thread "$d" running
  free_mb 1500
  reclaim_run
  assert_eq 0 "$rc" "exit status ($err)"
  assert_contains "$out" "disk low: 1500 MB free on " "stdout"
  free_mb 2048
  reclaim_run
  assert_eq "" "$out" "stdout with 2048 MB free"
}

test_a_declared_path_in_another_case_never_removes_tracked_files() {
  reclaim_world
  # macOS and Windows repos ignore case: `build/` then matches Build/, which holds a tracked file with an edit.
  echo 'build/' >> "$wt/.gitignore"
  mkdir -p "$wt/Build"
  echo v1 > "$wt/Build/tool.sh"
  git -C "$wt" add -f .gitignore Build/tool.sh && git -C "$wt" commit -qm "a tracked Build folder"
  echo edit >> "$wt/Build/tool.sh"
  declare_dirs 'factory-build-dirs: build'
  reclaim_run
  [ -f "$wt/Build/tool.sh" ] || fail "a tracked file in Build/ was removed: $out $err"
  assert_eq "v1
edit" "$(cat "$wt/Build/tool.sh")" "the uncommitted edit"
  assert_eq "" "$out" "stdout"
}

test_a_blank_inside_the_list_refuses_the_line_and_commas_separate_paths() {
  reclaim_world
  declare_dirs 'factory-build-dirs: shell/my target'
  reclaim_run
  assert_eq 1 "$rc" "exit status (blank)"
  assert_contains "$err" "separate paths with commas" "stderr"
  kept
  # A hidden folder too: the name check must read dot names.
  mkdir -p "$wt/web/.cache" && echo obj > "$wt/web/.cache/w.o" && echo '.cache/' >> "$wt/.gitignore"
  declare_dirs 'factory-build-dirs:  shell/target,web/.cache  '
  reclaim_run
  assert_eq 0 "$rc" "exit status (two paths) ($err)"
  assert_eq "reclaimed $wt/shell/target
reclaimed $wt/web/.cache" "$out" "stdout"
}

test_a_listed_worktree_path_that_now_holds_another_repo_is_skipped() {
  reclaim_world
  rm -rf "$wt"
  mkdir -p "$wt/shell/target"
  git -C "$wt" init -q
  printf 'target/\n' > "$wt/.gitignore"
  echo obj > "$wt/shell/target/other.o"
  reclaim_run
  assert_eq 0 "$rc" "exit status ($err)"
  [ -f "$wt/shell/target/other.o" ] || fail "another repo's build output was removed"
  assert_eq "" "$out" "stdout"
}

test_a_declared_path_is_removed_only_in_its_own_case() {
  reclaim_world
  echo 'build/' >> "$wt/.gitignore"
  mkdir -p "$wt/Build"
  echo obj > "$wt/Build/out.o"
  declare_dirs 'factory-build-dirs: build'
  reclaim_run
  assert_eq 0 "$rc" "exit status ($err)"
  [ -f "$wt/Build/out.o" ] || fail "Build/ was removed for a declared build"
  assert_eq "" "$out" "stdout"
  # Only a case-insensitive disk finds `build` at all.
  if [ -e "$wt/build" ]; then assert_contains "$err" "on disk its name differs" "stderr"; fi
}

test_files_tracked_under_another_case_keep_the_folder() {
  reclaim_world
  echo 'build/' >> "$wt/.gitignore"
  mkdir -p "$wt/Build"
  echo v1 > "$wt/Build/tool.sh"
  git -C "$wt" add -f .gitignore Build/tool.sh && git -C "$wt" commit -qm "a tracked Build folder"
  # Renamed on disk only: the index still says Build/tool.sh.
  mv "$wt/Build" "$wt/build.tmp" && mv "$wt/build.tmp" "$wt/build"
  declare_dirs 'factory-build-dirs: build'
  reclaim_run
  assert_eq 0 "$rc" "exit status ($err)"
  [ -f "$wt/build/tool.sh" ] || fail "a folder holding a tracked file (another case) was removed"
  assert_eq "" "$out" "stdout"
}

# Unicode case folding (re-check of #180): APFS opens `kit` for a Kelvin-sign K and `shell` for a long s;
# git folds ASCII only, so it can't see the tracked file. A worktree with a non-ASCII tracked path is skipped.
test_a_tracked_kelvin_sign_path_folded_onto_the_declared_folder_is_never_removed() {
  reclaim_world
  k=$(printf '\342\204\252')
  echo 'kit/' >> "$wt/.gitignore"
  mkdir -p "$wt/${k}it"
  echo v1 > "$wt/${k}it/tool.sh"
  git -C "$wt" add -f .gitignore "${k}it/tool.sh" && git -C "$wt" commit -qm "a tracked Kelvin-sign folder"
  # Renamed on disk only to the ASCII spelling: the index still holds the Kelvin sign.
  mv "$wt/${k}it" "$wt/kit.tmp" && mv "$wt/kit.tmp" "$wt/kit"
  echo edit >> "$wt/kit/tool.sh"
  declare_dirs 'factory-build-dirs: kit'
  reclaim_run
  assert_eq 0 "$rc" "exit status ($err)"
  [ -f "$wt/kit/tool.sh" ] || fail "a tracked file under a Kelvin-sign name was removed: $out"
  assert_eq "v1
edit" "$(cat "$wt/kit/tool.sh")" "the uncommitted edit"
  assert_eq "" "$out" "stdout"
  assert_contains "$err" "non-ASCII" "stderr"
}

test_a_tracked_long_s_parent_folded_onto_the_declared_folder_is_never_removed() {
  reclaim_world
  s=$(printf '\305\277')
  # On a case-insensitive disk this opens the existing shell/target/.
  mkdir -p "$wt/${s}hell/target"
  echo v1 > "$wt/${s}hell/target/tool.sh"
  git -C "$wt" add -f "${s}hell/target/tool.sh" && git -C "$wt" commit -qm "a tracked long-s folder"
  echo edit >> "$wt/${s}hell/target/tool.sh"
  reclaim_run
  assert_eq 0 "$rc" "exit status ($err)"
  [ -f "$wt/${s}hell/target/tool.sh" ] || fail "a tracked file under a long-s name was removed: $out"
  assert_eq "v1
edit" "$(cat "$wt/${s}hell/target/tool.sh")" "the uncommitted edit"
  kept
  assert_eq 1 "$(printf '%s\n' "$err" | grep -c 'non-ASCII')" "the reason, said once"
}
