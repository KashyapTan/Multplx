#!/bin/bash
# Exercise the signed Multplx application with native macOS XCUITest.
set -euo pipefail
directory=$(cd "$(dirname "$0")" && pwd)
# The default still exercises the entire scheme. Complementary filters keep
# new XCTest classes in the workspace suite without an allowlist.
selector=()
if [[ ${1:-} == --suite ]]; then
  suite=${2:-}
  case "$suite" in
    chat) selector=(-only-testing:MultplxUITests/ChatUITests) ;;
    workspace) selector=(-skip-testing:MultplxUITests/ChatUITests) ;;
    *) echo "Expected --suite chat or --suite workspace" >&2; exit 2 ;;
  esac
  shift 2
fi
if [[ ${1:-} == --help || $# -gt 2 ]]; then
  echo "Usage: $0 [--suite chat|workspace] [Multplx.app] [result.xcresult]"
  [[ $# -le 2 ]]
  exit
fi
if pgrep -x Multplx >/dev/null; then
  echo "Quit the running Multplx app before running its UI tests." >&2
  exit 1
fi
xcodebuild -version
app=$(realpath "${1:-"$directory/dist/Multplx.app"}")
codesign --verify --strict "$app"

result=${2:-}
if [[ -z "$result" ]]; then
  mkdir -p "$directory/dist"
  result="$(mktemp -d "$directory/dist/ui-results.XXXXXXXX")/Multplx.xcresult"
fi
mkdir -p "$(dirname "$result")"
result="$(cd "$(dirname "$result")" && pwd)/$(basename "$result")"

scratch=$(realpath "$(mktemp -d "${TMPDIR:-/tmp}/multplx-ui.XXXXXXXX")")
fixture="$scratch/workspace"
if [[ -n ${MULTPLX_COVERAGE_DIR:-} ]]; then
  : "${suite:?UI profiling requires --suite}"
  mkdir -p "$fixture/profiles" "$MULTPLX_COVERAGE_DIR"
fi
connected="$fixture/chat"
transition="$fixture/transition-chat"
first_run="$fixture/first-run"
first_run_tools="$first_run/provider tools"
mkdir -p "$fixture/user" "$fixture/codex" "$connected" "$transition" "$first_run/user" "$first_run_tools"
composer_viz_pids=()
fixture_env=(
  /usr/bin/env -i "HOME=$fixture/user" "PATH=/usr/bin:/bin:/usr/sbin:/sbin"
  "XDG_BIN_HOME=$fixture/bin" "XDG_CONFIG_HOME=$fixture/config" "XDG_DATA_HOME=$fixture/data"
)
settings_profiles() {
  if [[ ${suite:-} != chat ]]; then
    /bin/bash "$directory/Tests/Fixtures/settings-ui.sh" "$1" "$fixture" "$app"
  fi
}
cleanup() {
  local status=$? workspace retained=0
  trap - EXIT
  for composer_viz_pid in "${composer_viz_pids[@]-}"; do
    if [[ -n "$composer_viz_pid" ]]; then
      kill "$composer_viz_pid" 2>/dev/null || true
      wait "$composer_viz_pid" 2>/dev/null || true
    fi
  done
  for workspace in "$fixture/data/multplx/home" "$connected/Workspace" "$transition/Workspace" "$first_run/data/multplx/home"; do
    if [[ -e "$workspace/state/.viz/server.run" ]]; then
      "${fixture_env[@]}" "MX_HOME=$workspace" "$fixture/bin/mx" viz stop || retained=1
    fi
  done
  settings_profiles stop || retained=1
  if (( retained )); then
    echo "Could not stop a fixture Viz process. Kept $scratch for diagnosis." >&2
    exit 1
  fi
  rm -rf "$scratch"
  exit "$status"
}
trap cleanup EXIT
settings_profiles setup

# The sandboxed UI test runner controls the app but cannot write to its home.
# Keep both the input and the post-test byte comparison in the fixture owner.
settings_config="$fixture/settings-user/.codex/config.toml"
mkdir -p "$(dirname "$settings_config")"
cat >"$scratch/expected-settings.toml" <<'TOML'
[mcp_servers.documents]
url = "https://example.invalid/mcp"
TOML
cp "$scratch/expected-settings.toml" "$settings_config"

fullscreen_fixture="$fixture/Fullscreen Fixture.app"
mkdir -p "$fullscreen_fixture/Contents/MacOS"
cat >"$fullscreen_fixture/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.kashyaptan.multplx.fullscreen-fixture</string>
  <key>CFBundleName</key><string>Fullscreen Fixture</string>
  <key>CFBundleExecutable</key><string>FullscreenFixture</string>
  <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
xcrun swiftc -parse-as-library "$directory/Tests/Fixtures/fullscreen-window.swift" \
  -o "$fullscreen_fixture/Contents/MacOS/FullscreenFixture"
codesign --force --sign - "$fullscreen_fixture"

"${fixture_env[@]}" /bin/bash "$app/Contents/Resources/RuntimeSetup.sh" install
provider="$directory/Tests/Fixtures/chat-provider.py"
install -m 755 "$provider" "$fixture/bin/codex"
for command in codex claude cursor-agent pi; do install -m 755 "$provider" "$first_run_tools/$command"; done
touch "$fixture/strict-history-path"
for command in mx multplx codex; do install -m 755 "$provider" "$connected/$command"; done
install -m 755 "$directory/Tests/Fixtures/console-provider.py" "$connected/tmux"
"${fixture_env[@]}" "MX_TEST_CHAT_ROOT=$connected" "CODEX_HOME=$connected/Codex Home" \
  "$connected/codex" prepare-native-ui "$$"
for command in mx multplx codex tmux; do install -m 755 "$provider" "$transition/$command"; done
touch "$transition/conversation-transition"
"${fixture_env[@]}" "MX_TEST_CHAT_ROOT=$transition" "CODEX_HOME=$transition/Codex Home" \
  "$transition/codex" prepare-native-ui "$$"
for workspace in "$connected" "$transition"; do
  "${fixture_env[@]}" "MX_TEST_CHAT_ROOT=$workspace" "MX_TEST_CHAT_HOME=$workspace/Workspace" \
    "$workspace/codex" serve-composer-viz &
  composer_viz_pid=$!
  composer_viz_pids+=("$composer_viz_pid")
  for attempt in {1..100}; do
    [[ -s "$workspace/composer-viz-url" ]] && break
    kill -0 "$composer_viz_pid"
    sleep 0.05
  done
  [[ -s "$workspace/composer-viz-url" ]]
done
composer_viz_url=$(<"$connected/composer-viz-url")
fixture_port=${composer_viz_url#http://127.0.0.1:}
fixture_port=${fixture_port%/}
for key in "${!MX_@}"; do unset "$key"; done
echo "Native UI results: $result"
status=0
xcodebuild test ${selector[@]+"${selector[@]}"} \
  -project "$directory/MultplxUITests.xcodeproj" -scheme MultplxUITests \
  -destination "platform=macOS,arch=$(uname -m)" -parallel-testing-enabled NO \
  -derivedDataPath "$scratch/DerivedData" -resultBundlePath "$result" \
  "MULTPLX_APP_PATH=$app" "MULTPLX_FIXTURE_PATH=$fixture" "MULTPLX_FIXTURE_PORT=$fixture_port" || status=$?
settings_profiles verify || status=1
if ! cmp "$scratch/expected-settings.toml" "$settings_config"; then
  echo "Cancelling the MCP editor changed the disposable provider configuration." >&2
  status=1
fi
if (( status )); then
  /usr/bin/log show --last 3m --style compact \
    --predicate 'subsystem == "com.kashyaptan.multplx" AND category == "Sample graph"' || true
  for log in "$fixture/calls.jsonl" "$connected/calls.jsonl" "$transition/calls.jsonl" "$connected/console-size.txt"; do
    if [[ -f "$log" ]]; then
      echo "Fixture evidence in $log"
      tail -50 "$log"
    fi
  done
fi
# Preserve partial data for diagnosis, but return the original test failure.
if [[ -n ${MULTPLX_COVERAGE_DIR:-} ]]; then
  xcrun llvm-profdata merge -sparse "$fixture"/profiles/*.profraw -o "$scratch/ui.profdata"
  python3 "$directory/swift_coverage.py" collect "$suite" "$app/Contents/MacOS/Multplx" \
    "$scratch/ui.profdata" "$MULTPLX_COVERAGE_DIR/multplx-swift-$suite.json"
fi
exit "$status"
