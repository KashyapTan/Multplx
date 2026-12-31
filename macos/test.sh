#!/bin/bash
set -euo pipefail
# Standalone Command Line Tools place Swift Testing outside the SDK search path.
frameworks="$(xcode-select -p)/Library/Developer/Frameworks"
arguments=(--package-path "$(dirname "$0")")
if [[ -d "$frameworks/Testing.framework" ]]; then
  arguments+=(-Xswiftc -F -Xswiftc "$frameworks" -Xlinker -F -Xlinker "$frameworks" -Xlinker -rpath -Xlinker "$frameworks")
  arguments+=(-Xlinker -rpath -Xlinker "$frameworks/../usr/lib")
fi
# Preflight compiles tests without starting the app, test runner or CI monitor.
if [[ ${1:-} == --build-tests ]]; then
  if [[ -d "$frameworks/Testing.framework" ]]; then
    arguments+=(--disable-xctest --enable-swift-testing)
  fi
  exec swift build "${arguments[@]}" "$@"
fi
arguments=(test "${arguments[@]}" --disable-xctest --enable-swift-testing)
# AppKit fixtures share the application, main run loop and keyboard focus.
# Run cases in sequence by default. Each test keeps its own concurrent tasks.
default_schedule=true
monitor=${GITHUB_ACTIONS:-false}
for option in "$@"; do
  case "$option" in
    --xunit-output) monitor=true ;;
    --parallel|--no-parallel) default_schedule=false ;;
  esac
done
if [[ "$default_schedule" == true ]]; then
  arguments+=(--no-parallel)
fi
# Keep AppKit alive until Swift Testing finishes writing all test reports.
if [[ -n ${MX_MAC_TEST_BUNDLE:-} && $monitor == true ]]; then
  exec python3 -B "$(dirname "$0")/swift_test_monitor.py" swift "${arguments[@]}" "$@"
fi
exec swift "${arguments[@]}" "$@"
