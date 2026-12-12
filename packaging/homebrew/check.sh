#!/bin/bash
# Exercise normal installs from a loopback bottle server on a disposable Mac.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]] || exit 1
scratch=$(realpath "$(mktemp -d "$RUNNER_TEMP/brew.XXXXXXXX")")
tap="$scratch/tap"
git init --quiet -b tap "$tap"
mkdir -p "$tap/Formula" "$scratch/http" "$RUNNER_TEMP/bottle"
formula="$tap/Formula/multplx.rb"
full=kashyaptan/multplx/multplx
brew update
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1

# Use distinct source archives so that an upgrade must remove an old asset.
old="$scratch/old.tar.gz"
git archive --format=tar.gz --prefix=Multplx/ \
  --add-virtual-file=Multplx/docs/homebrew-upgrade-fixture:before HEAD > "$old"
archive="$scratch/multplx.tar.gz"
if [[ "$GITHUB_EVENT_NAME" == push && "$GITHUB_REPOSITORY" == KashyapTan/Multplx ]]; then
  curl --fail --silent --show-error --location --proto '=https' --retry 3 \
    "https://github.com/KashyapTan/Multplx/archive/$GITHUB_SHA.tar.gz" -o "$archive"
else
  git archive --format=tar.gz --prefix=Multplx/ HEAD > "$archive"
fi
[[ $(git get-tar-commit-id < <(gzip -dc "$archive")) == "$GITHUB_SHA" ]] || exit 1

python3 -u -m http.server 0 --bind 127.0.0.1 --directory "$scratch/http" >"$scratch/http.log" 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
for i in {1..50}; do
  port=$(sed -n 's/.* port \([0-9]*\) .*/\1/p' "$scratch/http.log")
  if [[ -n "$port" ]]; then break; fi
  sleep 0.2
done
root="http://127.0.0.1:${port:?}"

update_tap() {
  cp "$1" "$formula"
  git -C "$tap" add Formula
  git -C "$tap" -c user.name=test -c user.email=test@example.invalid commit -qm fixture
  if [[ -z ${checkout:-} ]]; then
    brew tap kashyaptan/multplx "file://$tap"
    checkout=$(brew --repo kashyaptan/multplx)
  else
    git -C "$checkout" pull --ff-only
  fi
}

# Build the actual source fallback and let Homebrew choose the platform,
# relocation requirements, remote filename and checksum. Never relabel a tag.
build_bottle() {
  local source=$1 dir=$2 digest metadata filename localname tag checksum cellar version
  mkdir "$dir"
  digest=$(shasum -a 256 "$source" | cut -d ' ' -f1)
  render() {
    packaging/homebrew/formula.sh "$digest" "$@" > "$dir/formula.rb"
    if [[ $source == "$old" || $GITHUB_EVENT_NAME != push ]]; then
      sed -i '' "s|^  url .*|  url \"file://$source\"|" "$dir/formula.rb"
    fi
    if [[ $source == "$old" ]]; then
      sed -i '' 's/^  version .*/  version "1"/' "$dir/formula.rb"
    fi
  }
  render
  update_tap "$dir/formula.rb"
  brew install --build-bottle "$full"
  (cd "$dir" && brew bottle --json --no-rebuild "$full")
  metadata=("$dir"/*.bottle.json)
  tag=$(jq -er '.[].bottle.tags | keys | .[0]' "$metadata")
  cellar=$(jq -er '.[].bottle | .cellar // .tags[].cellar' "$metadata")
  checksum=$(jq -er '.[].bottle.tags[].sha256' "$metadata")
  filename=$(jq -er '.[].bottle.tags[].filename' "$metadata")
  localname=$(jq -er '.[].bottle.tags[].local_filename' "$metadata")
  version=$(jq -er '.[].formula.pkg_version' "$metadata")
  [[ "$filename" == "multplx-$version.$tag.bottle.tar.gz" ]] || exit 1
  [[ $(shasum -a 256 "$dir/$localname" | cut -d ' ' -f1) == "$checksum" ]] || exit 1
  brew uninstall multplx
  render "$tag" "$checksum" "$cellar"
  cp "$dir/$localname" "$scratch/http/$filename"
  if [[ "$source" == "$archive" ]]; then
    cp "$dir/$localname" "$RUNNER_TEMP/bottle/$filename"
    printf 'digest=%s\ntag=%s\nchecksum=%s\ncellar=%s\n' "$digest" "$tag" "$checksum" "$cellar" >> "$GITHUB_OUTPUT"
  fi
  sed -i '' "s|^    root_url .*|    root_url \"$root\"|" "$dir/formula.rb"
  echo "$filename" > "$dir/filename"
}

build_bottle "$old" "$scratch/previous"
build_bottle "$archive" "$scratch/candidate"

verify_pour() {
  local filename
  filename=$(cat "$1/filename")
  grep -F "GET /$filename " "$scratch/http.log"
  jq -e '.poured_from_bottle == true' "$(brew --prefix multplx)/INSTALL_RECEIPT.json"
  codesign --verify --strict "$(brew --prefix multplx)/libexec/Multplx.app"
}
workspace() {
  XDG_CONFIG_HOME="$scratch/upgrade/config" XDG_DATA_HOME="$scratch/upgrade/data" \
    XDG_BIN_HOME="$scratch/upgrade/bin" "$@"
}
update_tap "$scratch/previous/formula.rb"
brew install kashyaptan/multplx/multplx
verify_pour "$scratch/previous"
workspace multplx paths
marker="$scratch/upgrade/data/multplx/runtime/docs/homebrew-upgrade-fixture"
saved="$scratch/upgrade/data/multplx/home/data/retained"
test -f "$marker"
echo retained > "$saved"
update_tap "$scratch/candidate/formula.rb"
brew upgrade multplx
verify_pour "$scratch/candidate"
workspace mx spawn --help > /dev/null
workspace multplx paths
test ! -e "$marker"
grep -Fx retained "$saved"

brew uninstall multplx
brew trust --formula "$full"
brew install multplx
verify_pour "$scratch/candidate"
brew test multplx
app="$(brew --prefix multplx)/libexec/Multplx.app"
XDG_CONFIG_HOME="$scratch/config" XDG_DATA_HOME="$scratch/data" XDG_BIN_HOME="$scratch/bin" \
  packaging/homebrew/test-runtime.sh "$app"

# Launch through macOS Launch Services without modifying quarantine or trust.
multplx --app
for i in {1..30}; do
  pid=$(pgrep -x Multplx || true)
  if [[ -n "$pid" && -f "$HOME/.config/multplx/package-SHA256SUMS" ]]; then break; fi
  sleep 1
done
kill -0 "${pid:?}"
cmp "$app/Contents/Resources/SHA256SUMS" "$HOME/.config/multplx/package-SHA256SUMS"
