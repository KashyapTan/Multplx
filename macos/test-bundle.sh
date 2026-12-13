#!/bin/bash
# Verify the shipped installer and upgrade in disposable XDG directories.
# Usage: test-bundle.sh [--swift-tests] [APP_BUNDLE [SWIFT_TEST_OPTIONS...]]
set -euo pipefail
directory=$(cd "$(dirname "$0")" && pwd -P)
swift_tests=false
if [[ ${1:-} == --swift-tests ]]; then
  swift_tests=true
  shift
fi
app=${1:-"$directory/dist/Multplx.app"}
if [[ $# -gt 0 ]]; then shift; fi
if [[ $swift_tests == false && $# -gt 0 ]]; then
  echo "Swift test options require --swift-tests." >&2
  exit 2
fi
codesign --verify --strict "$app"
plutil -lint "$app/Contents/Info.plist"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/multplx-bundle-test.XXXXXXXX")
scratch=$(realpath "$scratch")
runtime_home="$scratch/data/multplx/home"
cleanup() {
  if [[ $swift_tests == true && -f "$runtime_home/state/.viz/server.run" ]]; then
    "$scratch/bin/multplx" viz stop >/dev/null || {
      echo "Could not stop Viz for the test home at $runtime_home." >&2
      return 1
    }
  fi
  rm -rf "$scratch"
}
trap 'cleanup || exit 1' EXIT
logo=multplx-orbit-white.svg
resources="$app/Contents/Resources"
cmp "$directory/Sources/Multplx/Resources/multplx-orbit.svg" "$resources/multplx-orbit.svg"
cmp "$directory/Sources/Multplx/Resources/$logo" "$resources/$logo"
diff -qr "$directory/Sources/Multplx/Resources/NativeKit" "$resources/NativeKit"
diff -qr "$directory/Sources/Multplx/Resources/Reservoir" "$resources/Reservoir"
icon=$(plutil -extract CFBundleIconFile raw "$app/Contents/Info.plist")
mkdir "$scratch/expected.iconset"
swift "$directory/Icon.swift" "$resources/$logo" "$scratch/expected.iconset" "$scratch/StatusLogo.png"
cmp "$scratch/StatusLogo.png" "$resources/StatusLogo.png"
iconutil -c icns "$scratch/expected.iconset" -o "$scratch/expected.icns"
cmp "$scratch/expected.icns" "$resources/$icon"

# Ambient agent or runtime overrides must not select a personal home, state
# directory, backend, Viz reader, or existing provider conversation.
for name in ${!MX_@} ${!MULTPLX_@}; do
  unset "$name"
done
unset CLAUDECODE CODEX_THREAD_ID PI_CODING_AGENT DEEP_REVIEW_GATE TMUX TMUX_PANE
export XDG_BIN_HOME="$scratch/bin"
export XDG_CONFIG_HOME="$scratch/config"
export XDG_DATA_HOME="$scratch/data"
setup="$app/Contents/Resources/RuntimeSetup.sh"
bash "$setup" install
"$XDG_BIN_HOME/multplx" paths | grep -Fx "home=$runtime_home"
bash "$setup" upgrade </dev/null
for command in spawn models usage mcp skills; do
  "$XDG_BIN_HOME/mx" "$command" --help >/dev/null
done
cmp "$XDG_BIN_HOME/mx" "$XDG_BIN_HOME/multplx"

if [[ $swift_tests == true ]]; then
  export MX_MAC_TEST_RUNTIME_HOME="$runtime_home"
  export MX_MAC_TEST_NESTED_HOME="$scratch/nested"
  export MX_MACOS_EXECUTABLE="$XDG_BIN_HOME/mx"
  export MX_MODEL_TEST_EXECUTABLE="$MX_MACOS_EXECUTABLE"
  export MX_VIZ_IDLE_SECS=30
  export MX_VIZ_REFRESH_SECS=1
  "$directory/../tests/fixtures/viz/nested-portfolio-home.sh" "$runtime_home" "$scratch/child" "$MX_MAC_TEST_NESTED_HOME"
  cat >"$runtime_home/data/backlog.md" <<'EOF'
# Backlog

## In flight

- [ ] docs - Verify a separate project (repo: docs-site, kind: delivery)
EOF
  "$directory/test.sh" "$@"
fi
