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
candidate="$scratch/candidate.rb"
packaging/homebrew/formula.sh "$digest" > "$candidate"
if [[ "$GITHUB_EVENT_NAME" != push ]]; then
  sed -i '' "s|^  url .*|  url \"file://$archive\"|" "$candidate"
fi
# Build a previous generation with a unique tracked asset. Its disappearance
# proves that an upgrade actually replaced the installed runtime.
old="$scratch/old.tar.gz"
git archive --format=tar.gz --prefix=Multplx/ \
  --add-virtual-file=Multplx/docs/homebrew-upgrade-fixture:before HEAD > "$old"
packaging/homebrew/formula.sh "$(shasum -a 256 "$old" | cut -d ' ' -f1)" |
  sed -e "s|^  url .*|  url \"file://$old\"|" -e 's/^  version .*/  version "1"/' > "$formula"
git -C "$tap" add Formula
git -C "$tap" -c user.name=test -c user.email=test@example.invalid commit -qm fixture
brew update
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1
brew tap kashyaptan/multplx "file://$tap"
brew trust --formula kashyaptan/multplx/multplx
brew install multplx
workspace() {
  XDG_CONFIG_HOME="$scratch/upgrade/config" XDG_DATA_HOME="$scratch/upgrade/data" \
    XDG_BIN_HOME="$scratch/upgrade/bin" "$@"
}
marker="$scratch/upgrade/data/multplx/runtime/docs/homebrew-upgrade-fixture"
saved="$scratch/upgrade/data/multplx/home/data/retained"
workspace multplx paths
test -f "$marker"
echo retained > "$saved"

cp "$candidate" "$formula"
git -C "$tap" -c user.name=test -c user.email=test@example.invalid commit -qam candidate
git -C "$(brew --repo kashyaptan/multplx)" pull --ff-only
brew upgrade multplx
workspace mx spawn --help > /dev/null
workspace multplx paths
test ! -e "$marker"
grep -Fx retained "$saved"
brew test multplx
app="$(brew --prefix multplx)/libexec/Multplx.app"
export XDG_CONFIG_HOME="$scratch/config" XDG_DATA_HOME="$scratch/data" XDG_BIN_HOME="$scratch/bin"
packaging/homebrew/test-runtime.sh "$app"
echo "digest=$digest" >> "$GITHUB_OUTPUT"
