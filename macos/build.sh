#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
case "${1:-}" in
  ""|--install|--homebrew|--ui-coverage) ;;
  *) echo "Usage: ./macos/build.sh [--install|--homebrew|--ui-coverage]" >&2; exit 2 ;;
esac
swift_args=(-c release)
output="$PWD/dist"
if [[ ${1:-} == --ui-coverage ]]; then
  # Instrument only this disposable UI bundle. Never install it or bottle it.
  swift_args+=(--enable-code-coverage)
  # SwiftPM also instruments sandboxed build tools such as the SwiftTerm
  # metadata generator. Only app launches in XCTest need profile files.
  export LLVM_PROFILE_FILE=/dev/null
  output="$output/coverage"
fi
if [[ ${1:-} == --homebrew ]]; then
  # Homebrew already sandboxes this build. macOS rejects nested sandboxes.
  swift_args+=(--force-resolved-versions --disable-sandbox)
fi
swift build "${swift_args[@]}"
bin=$(swift build "${swift_args[@]}" --show-bin-path)
root=$(git rev-parse --show-toplevel)
cargo build --manifest-path "$root/Cargo.toml" --release --workspace --locked --target-dir "$root/target"
if [[ ${1:-} == --install ]]; then
  output="$HOME/Applications"
  if pgrep -x Multplx >/dev/null; then
    echo "Quit Multplx before installing the update." >&2
    exit 1
  fi
fi
mkdir -p "$output"
dest="$output/Multplx.app"
stage=$(mktemp -d "$output/.multplx-build.XXXXXXXX")
trap 'if [[ -d "$stage/previous.app" && ! -e "$dest" ]]; then mv "$stage/previous.app" "$dest"; fi; rm -rf "$stage"' EXIT
app="$stage/Multplx.app"
mkdir -p "$app/Contents/"{MacOS,Resources} "$stage/Multplx.iconset"
cp "$bin/Multplx" "$app/Contents/MacOS/"
cp Info.plist "$app/Contents/"
cp Sources/Multplx/Resources/multplx-orbit{,-white}.svg "$app/Contents/Resources/"
cp -R Sources/Multplx/Resources/NativeKit "$app/Contents/Resources/"
cp -R Sources/Multplx/Resources/Reservoir "$app/Contents/Resources/"
"$root/bin/mx-release-package.sh" "$stage/package" "$root/target/release/mx"
cp "$stage/package.tar.gz" RuntimeSetup.sh "$app/Contents/Resources/"
if [[ ${1:-} == --homebrew ]]; then
  resources="$app/Contents/Resources"
  cp "$stage/package/SHA256SUMS" "$resources/"
  cp Homebrew.sh "$resources/multplx"
  cp Homebrew.sh "$resources/mx"
fi
cp .build/checkouts/SwiftTerm/LICENSE "$app/Contents/Resources/SwiftTerm-LICENSE"
swift Icon.swift "$app/Contents/Resources/multplx-orbit-white.svg" "$stage/Multplx.iconset" \
  "$app/Contents/Resources/StatusLogo.png"
iconutil -c icns "$stage/Multplx.iconset" -o "$app/Contents/Resources/Multplx.icns"
codesign --force --sign "${MULTPLX_SIGN_IDENTITY:--}" "$app"
codesign --verify --strict "$app"
if [[ -e "$dest" || -L "$dest" ]]; then
  [[ ! -L "$dest" && $(plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist") == com.kashyaptan.multplx ]] || {
    echo "Another app occupies $dest" >&2; exit 1
  }
  mv "$dest" "$stage/previous.app"
fi
mv "$app" "$dest"
echo "Built $dest"
