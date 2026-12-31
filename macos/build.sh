#!/bin/bash
# Create a sealed app. Only --install performs a first-time local copy.
set -euo pipefail
cd "$(dirname "$0")"
root=$(cd .. && pwd -P)
output="$PWD/dist"
channel=development
identity=-
swift_args=(-c release --force-resolved-versions --jobs 2)
export CARGO_BUILD_JOBS=2
export CARGO_TARGET_DIR="$root/target"
export MACOSX_DEPLOYMENT_TARGET=14.0
unset MULTPLX_TEST_CODEX_SHA256 MULTPLX_TEST_CLAUDE_SHA256 MULTPLX_TEST_CURSOR_SHA256 MULTPLX_TEST_CODEX_PEER
unset MULTPLX_TEST_CLI_PROFILE MULTPLX_TEST_CURSOR_NODE_SHA256
[[ $# -le 1 ]] || exit 2
case "${1:-}" in
  ""|--install)
    identity=${MULTPLX_SIGN_IDENTITY:--}
    if [[ ${1:-} == --install ]]; then
      output="$HOME/Applications"
      if [[ -e "$output/Multplx.app" || -L "$output/Multplx.app" ]] || pgrep -x Multplx >/dev/null; then
        echo "An app is installed or running. Review the existing installation before replacing it." >&2
        exit 1
      fi
    fi ;;
  --ui-tests|--ui-coverage)
    channel=testing
    swift_args+=(-Xswiftc -DMULTPLX_UI_TESTS)
    if [[ $1 == --ui-coverage ]]; then
      swift_args+=(--enable-code-coverage)
      export LLVM_PROFILE_FILE=/dev/null
      output="$output/coverage"
    else
      output="$output/testing"
    fi ;;
  --homebrew)
    channel=homebrew
    swift_args+=(--disable-sandbox) ;;
  --distribution)
    channel=release
    identity=${MULTPLX_SIGN_IDENTITY:?Developer ID Application identity required}
    [[ $identity == "Developer ID Application: "* ]] || exit 2
    : "${MULTPLX_VERSION:?}" "${MULTPLX_BUILD_NUMBER:?}" "${MULTPLX_PREVIOUS_BUILD:?}"
    [[ $MULTPLX_BUILD_NUMBER =~ ^[1-9][0-9]{0,14}$ && $MULTPLX_PREVIOUS_BUILD =~ ^(0|[1-9][0-9]{0,14})$ ]]
    (( MULTPLX_BUILD_NUMBER > MULTPLX_PREVIOUS_BUILD )) || { echo 'Build number must advance.' >&2; exit 1; }
    output="$output/release"
    swift_args+=(-Xswiftc -DMULTPLX_DISTRIBUTION) ;;
  *) echo "Usage: ./macos/build.sh [--install|--homebrew|--ui-tests|--ui-coverage|--distribution]" >&2; exit 2 ;;
esac
if [[ $identity != - ]]; then
  [[ ${MULTPLX_TEAM_ID:?Apple team ID required} =~ ^[A-Z0-9]{10}$ ]]
fi
build=${MULTPLX_BUILD_NUMBER:-$(date -u +%s)}
version=${MULTPLX_VERSION:-$(awk '/^version = / {gsub(/"/,"",$3); print $3; exit}' ../Cargo.toml)}
[[ $build =~ ^[1-9][0-9]{0,14}$ && $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
mkdir -p "$output"
stage=$(mktemp -d "$output/.multplx-build.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
if [[ $channel == release ]]; then
  swift_args+=(--scratch-path "$stage/swift")
  export CARGO_TARGET_DIR="$stage/target"
fi
app="$stage/Multplx.app"
contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources" "$stage/Multplx.iconset"

# Stage the host-only feature set independently from the Homebrew CLI.
# SwiftPM and this group use disjoint products.
build_runtime() {
  if [[ $channel == testing ]]; then
    (cd "$root" && bash crates/multplx-host/tests/host_e2e.sh --build-ui-peers) > "$stage/paths"
    {
      IFS= read -r host
      [[ -x "$host" ]]
      for name in codex claude cursor-agent; do
        IFS= read -r peer
        [[ -f "$peer" && -x "$peer" && ! -L "$peer" ]]
        cp "$peer" "$stage/$name"
      done
    } < "$stage/paths"
  else
    cargo build --locked --release -p multplx-host --bin multplx-host
    host="$CARGO_TARGET_DIR/release/multplx-host"
  fi
  cp "$host" "$contents/MacOS/multplx-host"
  if [[ $channel == homebrew ]]; then
    cargo build --release --workspace --locked --bin mx
  else
    Packaging/private-git.sh "$contents" "$PWD/.build/private-git"
  fi
}

# Hosted builds and source bottles can overlap the two bounded build groups.
# Keep local development and protected signing serial. Always join both
# groups before sealing or deleting staging, even when either compiler fails.
if [[ $channel != release && ( $channel == homebrew || ${RUNNER_ENVIRONMENT:-} == github-hosted ||
      ( ${MX_LOCAL_PARALLEL_BUILD:-} == 1 && $identity == - && ${1:-} != --install ) ) ]] &&
   (( $(sysctl -n hw.logicalcpu) >= 3 )); then
  echo "Building Swift and runtime in parallel with two jobs each"
  swift build "${swift_args[@]}" &
  swift_pid=$!
  build_runtime &
  runtime_pid=$!
  status=0
  wait "$swift_pid" || status=$?
  wait "$runtime_pid" || status=$?
  if (( status != 0 )); then exit "$status"; fi
else
  swift build "${swift_args[@]}"
  build_runtime
fi
bin=$(swift build "${swift_args[@]}" --show-bin-path)
cp "$bin/Multplx" "$bin/MultplxService" "$contents/MacOS/"
cp Info.plist "$contents/"
cp Sources/Multplx/Resources/Multplx{,-Horizontal}-White.svg "$resources/"
cp Sources/Multplx/Resources/Widget{Shell,SDK}.js "$resources/"
cp -R Sources/Multplx/Resources/{Fonts,NativeKit,Reservoir} "$resources/"
(cd "$resources/Fonts" && shasum -a 256 -c "$root/macos/Packaging/Montserrat.sha256")
(cd "$resources/NativeKit/Providers" && shasum -a 256 -c "$root/macos/Packaging/Providers.sha256")
cp -R Runtime "$resources/"
cp ../LICENSE "$resources/Multplx-LICENSE"
swift Icon.swift "$resources/Multplx-White.svg" "$stage/Multplx.iconset" "$resources/StatusLogo.png"
iconutil -c icns "$stage/Multplx.iconset" -o "$resources/Multplx.icns"
if [[ $channel == homebrew ]]; then
  # Existing formula only. Public wrapper assets are never in standalone builds.
  "$root/bin/mx-release-package.sh" "$stage/package" "$CARGO_TARGET_DIR/release/mx"
  cp "$stage/package.tar.gz" "$stage/package/SHA256SUMS" RuntimeSetup.sh "$resources/"
  cp Homebrew.sh "$resources/multplx"
  cp Homebrew.sh "$resources/mx"
fi
python3 Packaging/seal.py "$app" "$channel" "$identity" "$version" "$build" "${1:-}"
if [[ ${1:-} == --install ]]; then
  swift -D DEVELOPMENT_INSTALL Packaging/Discovery.swift "$output/Multplx.app" ||
    echo "Installed Multplx, but macOS could not register it. Open it from Applications." >&2
fi
echo "Built $output/Multplx.app"
