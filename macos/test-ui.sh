#!/bin/bash
# Exercise the signed Multplx application with native macOS XCUITest.
set -euo pipefail
directory=$(cd "$(dirname "$0")" && pwd)
# The default still exercises the entire scheme. Complementary filters keep
# new XCTest classes in the workspace suite without an allowlist.
selector=()
if [[ ${1:-} == --smoke ]]; then
  suite=smoke
  selector=(-only-testing:MultplxUITests/MultplxUITests/testPackagedRuntimeOpensChatAndWorkspace)
  shift
elif [[ ${1:-} == --selected ]]; then
  suite=selected
  methods=${2:?Expected comma-separated XCTest methods}
  filters=$(python3 "$directory/check-ui-results.py" --selected "$methods")
  [[ -n "$filters" ]] || exit 1
  while IFS= read -r filter; do selector+=("$filter"); done <<< "$filters"
  shift 2
elif [[ ${1:-} == --suite ]]; then
  suite=${2:-}
  case "$suite" in
    chat) selector=(-only-testing:MultplxUITests/ChatUITests) ;;
    workspace) selector=(-skip-testing:MultplxUITests/ChatUITests) ;;
    workspace-1|workspace-2)
      filters=$(python3 "$directory/check-ui-results.py" --selectors "$suite")
      [[ -n "$filters" ]] || exit 1
      while IFS= read -r filter; do selector+=("$filter"); done <<< "$filters"
      ;;
    *) echo "Expected --suite chat, workspace, workspace-1 or workspace-2" >&2; exit 2 ;;
  esac
  shift 2
fi
if [[ ${1:-} == --help || $# -gt 2 ]]; then
  echo "Usage: $0 [--suite chat|workspace|workspace-1|workspace-2 | --selected METHODS | --smoke] [Multplx.app] [result.xcresult]"
  echo "Set MULTPLX_UI_REVIEW=1 locally to attach additional test-window screenshots to the result."
  [[ $# -le 2 ]]
  exit
fi
if pgrep -x Multplx >/dev/null; then
  echo "Quit the running Multplx app before running its UI tests." >&2
  exit 1
fi
xcodebuild -version
app=$(realpath "${1:-"$directory/dist/testing/Multplx.app"}")
codesign --verify --deep --strict "$app"
peer="$(dirname "$app")/codex"
if [[ $(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist") != com.kashyaptan.multplx.tests ||
      $(plutil -extract MultplxChannel raw "$app/Contents/Info.plist") != testing ||
      ! -x "$peer" || -L "$peer" ]]; then
  echo "Expected a signed --ui-tests or --ui-coverage build with the matching controlled peer." >&2
  exit 1
fi
python3 "$directory/check-ui-results.py" --inventory

result=${2:-}
if [[ -z "$result" ]]; then
  mkdir -p "$directory/dist"
  result="$(mktemp -d "$directory/dist/ui-results.XXXXXXXX")/Multplx.xcresult"
fi
mkdir -p "$(dirname "$result")"
result="$(cd "$(dirname "$result")" && pwd)/$(basename "$result")"

scratch=$(realpath "$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)/multplx-ui.XXXXXXXX")")
fixture="$scratch"
umask 077
mkdir "$fixture/user"
if [[ -n ${MULTPLX_COVERAGE_DIR:-} ]]; then
  if [[ ${suite:-} != chat && ${suite:-} != workspace && ${suite:-} != workspace-[12] ]]; then
    echo "UI profiling requires --suite chat, workspace, workspace-1 or workspace-2" >&2
    exit 2
  fi
  mkdir -p "$fixture/profiles" "$MULTPLX_COVERAGE_DIR"
fi
cleanup() {
  local status=$?
  trap - EXIT
  if [[ -n ${fixture_pid:-} ]]; then
    touch "$fixture/finish"
    wait "$fixture_pid" || status=1
  fi
  if (( status == 0 )); then
    rm -rf "$scratch"
  else
    echo "Retained failed synthetic workspace for diagnosis at $scratch" >&2
  fi
  exit "$status"
}
trap cleanup EXIT

xcrun swiftc -warnings-as-errors -DMULTPLX_UI_TESTS \
  "$directory/Sources/Multplx/NativeUITestHome.swift" "$directory/Tests/Fixtures/native-ui-home.swift" \
  -o "$scratch/verify-test-home"
"$scratch/verify-test-home"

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

# A separate owner supplies files and peer observations to the sandboxed runner.
# No command, workspace path, environment or arbitrary bytes are accepted via HTTP.
python3 -I "$directory/Tests/Fixtures/native_ui.py" "$fixture" "$peer" &
fixture_pid=$!
for attempt in {1..100}; do
  [[ -s "$fixture/port" ]] && break
  kill -0 "$fixture_pid"
  sleep 0.05
done
fixture_port=$(<"$fixture/port")
fixture_token=$(<"$fixture/token")
for key in "${!MX_@}"; do unset "$key"; done
echo "Native UI results: $result"
review=0
if [[ ${MULTPLX_UI_REVIEW:-} == 1 && -z ${CI:-} ]]; then review=1; fi
run_suite() {
  xcodebuild test -jobs 2 ${selector[@]+"${selector[@]}"} \
  -project "$directory/MultplxUITests.xcodeproj" -scheme MultplxUITests \
  -destination "platform=macOS,arch=$(uname -m)" -parallel-testing-enabled NO ONLY_ACTIVE_ARCH=YES \
  -derivedDataPath "$scratch/DerivedData" -resultBundlePath "$result" \
  "MULTPLX_APP_PATH=$app" "MULTPLX_FIXTURE_PATH=$fixture" "MULTPLX_FIXTURE_PORT=$fixture_port" \
  "MULTPLX_FIXTURE_TOKEN=$fixture_token" "MULTPLX_UI_REVIEW=$review" 2>&1 | tee "$scratch/xctest.log"
}
status=0
run_suite || status=$?
# Retry the runner connection once, never an assertion or a started suite.
if (( status != 0 )) && ! grep -Eq 'Test (Case|Suite) |Testing started|error: .*swift:' "$scratch/xctest.log" &&
   grep -Eq 'Lost connection to testmanagerd|Failed to establish communication with the test runner' "$scratch/xctest.log"; then
  echo "XCTest transport failed before startup. Retrying once."
  if [[ -e "$result" ]]; then mv "$result" "$scratch/startup.xcresult"; fi
  mv "$scratch/xctest.log" "$scratch/startup.log"
  status=0
  run_suite || status=$?
fi
touch "$fixture/finish"
wait "$fixture_pid" || status=1
unset fixture_pid
if (( ! status )); then
  xcrun xcresulttool get test-results tests --path "$result" > "$scratch/cases.json"
  if [[ ${suite:-} == selected ]]; then
    python3 "$directory/check-ui-results.py" --check-selected "$methods" "$scratch/cases.json" || status=1
  else
    python3 "$directory/check-ui-results.py" "${suite:-all}" "$scratch/cases.json" || status=1
  fi
fi
# Preserve partial data for diagnosis, but return the original test failure.
if [[ -n ${MULTPLX_COVERAGE_DIR:-} ]]; then
  xcrun llvm-profdata merge -sparse "$fixture"/profiles/*.profraw -o "$scratch/ui.profdata"
  python3 "$directory/swift_coverage.py" collect "$suite" "$app/Contents/MacOS/Multplx" \
    "$scratch/ui.profdata" "$MULTPLX_COVERAGE_DIR/multplx-swift-$suite.json"
fi
exit "$status"
