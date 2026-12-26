#!/bin/bash
# Usage: test-bundle.sh [--swift-tests] [APP_BUNDLE [SWIFT_TEST_OPTIONS...]]
set -euo pipefail
directory=$(cd "$(dirname "$0")" && pwd -P)
swift_tests=false
if [[ ${1:-} == --swift-tests ]]; then
  swift_tests=true
  shift
fi
app=$(realpath "${1:-"$directory/dist/Multplx.app"}")
if [[ $# -gt 0 ]]; then shift; fi
if [[ $swift_tests == false && $# -gt 0 ]]; then
  echo "Swift test options require --swift-tests." >&2
  exit 2
fi
codesign --verify --deep --strict "$app"
plutil -lint "$app/Contents/Info.plist"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/multplx-bundle-test.XXXXXXXX")
scratch=$(realpath "$scratch")
trap 'rm -rf "$scratch"' EXIT
logo=multplx-orbit-white.svg
resources="$app/Contents/Resources"
cmp "$directory/Sources/Multplx/Resources/multplx-orbit.svg" "$resources/multplx-orbit.svg"
cmp "$directory/Sources/Multplx/Resources/$logo" "$resources/$logo"
diff -qr "$directory/Sources/Multplx/Resources/Fonts" "$resources/Fonts"
diff -qr "$directory/Sources/Multplx/Resources/NativeKit" "$resources/NativeKit"
diff -qr "$directory/Sources/Multplx/Resources/Reservoir" "$resources/Reservoir"
diff -qr "$directory/Runtime" "$resources/Runtime"
icon=$(plutil -extract CFBundleIconFile raw "$app/Contents/Info.plist")
mkdir "$scratch/expected.iconset"
swift "$directory/Icon.swift" "$resources/$logo" "$scratch/expected.iconset" "$scratch/StatusLogo.png"
cmp "$scratch/StatusLogo.png" "$resources/StatusLogo.png"
iconutil -c icns "$scratch/expected.iconset" -o "$scratch/expected.icns"
cmp "$scratch/expected.icns" "$resources/$icon"
swiftc "$directory/Sources/HostBridge/BundleManifest.swift" "$directory/Packaging/Verify.swift" -o "$scratch/verify"
python3 "$directory/Packaging/test_install.py" "$app" "$scratch" "$scratch/verify"
if [[ $swift_tests == true ]]; then
  for name in ${!MX_@} ${!MULTPLX_@}; do unset "$name"; done
  unset CLAUDECODE CODEX_THREAD_ID PI_CODING_AGENT DEEP_REVIEW_GATE TMUX TMUX_PANE
  export MX_MAC_TEST_BUNDLE="$app"
  "$directory/test.sh" "$@"
fi
