# shellcheck shell=sh
# A fixture-replaying stand-in for lib/orch-t3.sh, for tests of sf-state and sf-heartbeat: their tests
# run a copy of the plugin with this file as its lib/orch-t3.sh. Each call is a fake-cli call
# `orch <verb> [args]` (fixtures in $FAKE_FIXTURES/orch). The real functions have their own
# tests in test/orch_t3_test.sh.
orch_fake() { sh "$FACTORY_ROOT/test/fakes/fake-cli" orch "$@"; }
orch_run_list() { orch_fake run-list; }
orch_task_list() { orch_fake task-list "$1"; }
orch_inbox() { orch_fake inbox "$1"; }
orch_worktree_ps() { orch_fake worktree-ps; }
# The new prompt goes to $FAKE_LOG.stdin (fake-cli logs stdin for a "-" argument).
orch_schedule_set() { orch_fake schedule-set "$1" "$2" "$3" -; }
