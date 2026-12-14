#!/bin/bash
# Protected signing runner only. Create a candidate. Never publish or install it.
# Usage: ./macos/release.sh
set -euo pipefail
cd "$(dirname "$0")"
: "${MULTPLX_SIGN_IDENTITY:?}" "${MULTPLX_TEAM_ID:?}" "${MULTPLX_NOTARY_PROFILE:?}"
: "${MULTPLX_VERSION:?}" "${MULTPLX_BUILD_NUMBER:?}" "${MULTPLX_PREVIOUS_BUILD:?}"
: "${MULTPLX_PROVISIONING_PROFILE:?}"
[[ -f "$MULTPLX_PROVISIONING_PROFILE" && $MULTPLX_SIGN_IDENTITY == "Developer ID Application: "* ]]
[[ $MULTPLX_TEAM_ID =~ ^[A-Z0-9]{10}$ && $MULTPLX_SIGN_IDENTITY == *"($MULTPLX_TEAM_ID)" ]]
[[ -z $(git status --porcelain --untracked-files=all) ]] || { echo "Release requires a clean checkout." >&2; exit 1; }
commit=$(git rev-parse HEAD)
dest="$PWD/dist/release"
app="$dest/Multplx.app"
image="$dest/Multplx.dmg"
[[ ! -e "$image" && ! -L "$image" ]] || { echo "Retain and move the previous image first." >&2; exit 1; }
./build.sh --distribution
./test-bundle.sh "$app"
stage=$(mktemp -d "$dest/.distribution.XXXXXXXX")
mounted=false
cleanup() {
  if [[ $mounted == true ]]; then
    hdiutil detach "$stage/mount" || return 1
  fi
  rm -rf "$stage"
}
trap cleanup EXIT
notarize() {
  local log="$stage/$2.json"
  xcrun notarytool submit "$1" --keychain-profile "$MULTPLX_NOTARY_PROFILE" --wait --output-format json > "$log"
  [[ $(plutil -extract status raw "$log") == Accepted ]] || { echo "Notarization failed." >&2; return 1; }
  plutil -extract id raw "$log" > "$dest/$2.notary-id"
}
ditto -c -k --keepParent "$app" "$stage/Multplx.zip"
notarize "$stage/Multplx.zip" app
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose=2 "$app"
mkdir "$stage/payload" "$stage/mount"
ditto "$app" "$stage/payload/Multplx.app"
ln -s /Applications "$stage/payload/Applications"
dmg="$stage/Multplx.dmg"
hdiutil create -format UDZO -volname Multplx -srcfolder "$stage/payload" "$dmg"
codesign --timestamp --sign "$MULTPLX_SIGN_IDENTITY" "$dmg"
notarize "$dmg" image
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
codesign --verify --strict "$dmg"
spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
hdiutil attach -readonly -nobrowse -mountpoint "$stage/mount" "$dmg"
mounted=true
delivered="$stage/mount/Multplx.app"
xcrun stapler validate "$delivered"
spctl --assess --type execute --verbose=2 "$delivered"
diff -qr "$app" "$delivered"
./test-bundle.sh "$delivered"
hdiutil detach "$stage/mount"
mounted=false
[[ $commit == "$(git rev-parse HEAD)" && -z $(git status --porcelain --untracked-files=all) ]]
mv "$dmg" "$image"
printf '%s\n' "$commit" > "$dest/source-commit"
(cd "$dest" && shasum -a 256 Multplx.dmg > SHA256SUMS)
echo "Candidate verified at $image. Clean-account and live acceptance are separate gates."
