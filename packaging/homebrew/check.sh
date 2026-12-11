#!/bin/bash
# Exercise a real tap only on the disposable, unprivileged macOS CI runner.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]] || exit 1
scratch=$(mktemp -d "$RUNNER_TEMP/brew.XXXXXXXX")
scratch=$(realpath "$scratch")
tap="$scratch/tap"
archive="$scratch/multplx.tar.gz"
git init --quiet -b tap "$tap"
mkdir -p "$tap/Formula"
formula="$tap/Formula/multplx.rb"
if [[ "$GITHUB_EVENT_NAME" == push ]]; then
  curl --fail --silent --show-error --location --proto '=https' --retry 3 \
    "https://github.com/KashyapTan/Multplx/archive/$GITHUB_SHA.tar.gz" -o "$archive"
else
  # Fork PRs and synthetic merge commits need no published archive.
  git archive --format=tar.gz --prefix=Multplx/ HEAD > "$archive"
fi
[[ $(git get-tar-commit-id < <(gzip -dc "$archive")) == "$GITHUB_SHA" ]] || exit 1
digest=$(shasum -a 256 "$archive" | cut -d ' ' -f1)
packaging/homebrew/formula.sh "$digest" > "$formula"
if [[ "$GITHUB_EVENT_NAME" != push ]]; then
  sed -i '' "s|^  url .*|  url \"file://$archive\"|" "$formula"
fi
git -C "$tap" add Formula
git -C "$tap" -c user.name=test -c user.email=test@example.invalid commit -qm fixture
brew update
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1
brew tap kashyaptan/multplx "file://$tap"
brew trust --formula kashyaptan/multplx/multplx
brew install multplx
brew test multplx
app="$(brew --prefix multplx)/libexec/Multplx.app"
export XDG_CONFIG_HOME="$scratch/config" XDG_DATA_HOME="$scratch/data" XDG_BIN_HOME="$scratch/bin"
packaging/homebrew/test-runtime.sh "$app"
echo "digest=$digest" >> "$GITHUB_OUTPUT"
