# shellcheck shell=sh
# sf-version: warn when the installed plugin is behind main's, say nothing otherwise (#190).

REPO=acme/factory

# plugin <installed version>: a plugin dir holding sf-version, lib/factory.sh and that version.
plugin() {
  P=$TEST_TMP/plugin
  mkdir -p "$P/bin" "$P/lib" "$P/.claude-plugin"
  cp "$FACTORY_ROOT/bin/sf-version" "$P/bin/"
  cp "$FACTORY_ROOT/lib/factory.sh" "$P/lib/"
  printf '{"name":"factory","version":"%s"}\n' "$1" > "$P/.claude-plugin/plugin.json"
}
# on_main <version>: main's plugin.json carries it.
on_main() {
  FAKE_FIXTURES=$TEST_TMP/fx
  export FAKE_FIXTURES
  printf '{"name":"factory","version":"%s"}\n' "$1" | fixture gh api -H "Accept: application/vnd.github.raw" "repos/$REPO/contents/.claude-plugin/plugin.json"
}
sf_version() {
  status=0
  SF_PLUGIN_REPO=$REPO sh "$P/bin/sf-version" > "$TEST_TMP/out" 2> "$TEST_TMP/err" || status=$?
}

test_a_plugin_behind_main_names_both_versions_and_the_update_command() {
  plugin 0.9.0
  on_main 0.9.2
  sf_version
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "version: factory plugin 0.9.0 is behind 0.9.2 on main; update: claude plugin marketplace update factory && claude plugin update factory@factory" "$(cat "$TEST_TMP/out")" "output"
}

test_versions_compare_as_numbers_not_text() {
  plugin 0.9.2
  on_main 0.10.0
  sf_version
  assert_contains "$(cat "$TEST_TMP/out")" "factory plugin 0.9.2 is behind 0.10.0"
}

test_a_current_plugin_prints_nothing() {
  plugin 0.9.2
  on_main 0.9.2
  sf_version
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "" "$(cat "$TEST_TMP/out")" "output"
}

test_a_plugin_ahead_of_main_prints_nothing() {
  plugin 0.9.3
  on_main 0.9.2
  sf_version
  assert_eq "" "$(cat "$TEST_TMP/out")" "output"
}

test_unreachable_github_prints_nothing_and_does_not_fail() {
  plugin 0.9.0
  FAKE_FIXTURES=$TEST_TMP/fx
  export FAKE_FIXTURES
  fixture gh api -H "Accept: application/vnd.github.raw" "repos/$REPO/contents/.claude-plugin/plugin.json" < /dev/null
  fixture_exit 1 "HTTP 502"
  sf_version
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "" "$(cat "$TEST_TMP/out")" "output"
}

test_a_main_version_that_is_not_semver_prints_nothing() {
  plugin 0.9.0
  on_main "latest"
  sf_version
  assert_status0 "$status" "exit status" "$TEST_TMP/err"
  assert_eq "" "$(cat "$TEST_TMP/out")" "output"
}
