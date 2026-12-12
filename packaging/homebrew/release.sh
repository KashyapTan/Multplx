#!/bin/bash
# Upload once per tested main commit. Never replace an existing asset or tag.
set -euo pipefail
[[ "$GITHUB_REPOSITORY" == KashyapTan/Multplx && "$GITHUB_EVENT_NAME" == push && "$GITHUB_REF" == refs/heads/main ]] || exit 1
packaging/homebrew/formula.sh "$DIGEST" "$BOTTLE_TAG" "$BOTTLE_DIGEST" "$CELLAR" >/dev/null
version=$(git rev-list --first-parent --count HEAD)
asset="multplx-$version.$BOTTLE_TAG.bottle.tar.gz"
path="$RUNNER_TEMP/bottle/$asset"
tag="brew-$GITHUB_SHA"
url="https://github.com/KashyapTan/Multplx/releases/download/$tag/$asset"
printf '%s  %s\n' "$BOTTLE_DIGEST" "$path" | sha256sum -c -
if ! gh release view "$tag" --repo "$GITHUB_REPOSITORY" >/dev/null 2>&1; then
  existing=$(git ls-remote origin "refs/tags/$tag")
  [[ -z "$existing" ]] || exit 1
  gh release create "$tag" "$path" --repo "$GITHUB_REPOSITORY" --target "$GITHUB_SHA" \
    --prerelease --latest=false --title "Homebrew build $version" \
    --notes "Homebrew bottle for $GITHUB_SHA ($BOTTLE_TAG). SHA-256 $BOTTLE_DIGEST."
fi
[[ $(git ls-remote origin "refs/tags/$tag" | cut -f1) == "$GITHUB_SHA" ]] || exit 1
# Verify the public HTTPS download before the tap points anyone at it.
curl --proto '=https' --fail --silent --show-error --location --retry 4 --retry-all-errors \
  "$url" -o "$RUNNER_TEMP/public-bottle.tar.gz"
printf '%s  %s\n' "$BOTTLE_DIGEST" "$RUNNER_TEMP/public-bottle.tar.gz" | sha256sum -c -
