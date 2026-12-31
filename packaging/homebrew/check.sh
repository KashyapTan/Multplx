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
companion=kashyaptan/multplx/multplx-app
apps="$HOME/Applications"
launcher="$apps/Multplx (Homebrew).app"
brew_id=com.kashyaptan.multplx.brew
[[ ! -e "$apps/.retained-launcher" && ! -L "$apps/.retained-launcher" ]] || exit 1
[[ ! -e "$launcher" && ! -L "$launcher" && ! -e "$apps/Multplx.app" && ! -L "$apps/Multplx.app" ]] || exit 1
brew update
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_SUDO=1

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
for _ in {1..50}; do
  port=$(sed -n 's/.* port \([0-9]*\) .*/\1/p' "$scratch/http.log")
  if [[ -n "$port" ]]; then break; fi
  sleep 0.2
done
root="http://127.0.0.1:${port:?}"
prior=$(python3 -I packaging/homebrew/prior-cask.py "$scratch" "$root")

update_tap() {
  cp "$1" "$formula"
  if [[ -f ${1%/*}/cask.rb ]]; then
    mkdir -p "$tap/Casks"
    cp "${1%/*}/cask.rb" "$tap/Casks/multplx-app.rb"
    git -C "$tap" add Casks
  fi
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
  local source=$1 dir=$2 digest metadata bottles filename localname tag checksum cellar version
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
  [[ -x "$(brew --prefix multplx)/libexec/multplx-register" && ! -e "$launcher" ]] || exit 1
  (cd "$dir" && brew bottle --json --no-rebuild "$full")
  bottles=("$dir"/*.bottle.json)
  [[ ${#bottles[@]} == 1 && -s ${bottles[0]} ]] || { echo "Expected one bottle receipt" >&2; exit 1; }
  metadata=${bottles[0]}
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
    candidate_tag=$tag
    cp "$dir/$localname" "$RUNNER_TEMP/bottle/$filename"
    printf 'digest=%s\ntag=%s\nchecksum=%s\ncellar=%s\n' "$digest" "$tag" "$checksum" "$cellar" >> "$GITHUB_OUTPUT"
  fi
  sed -i '' "s|^    root_url .*|    root_url \"$root\"|" "$dir/formula.rb"
  echo "$filename" > "$dir/filename"
}

build_bottle "$archive" "$scratch/candidate"
if [[ $GITHUB_EVENT_NAME == push && -n $prior ]]; then
  python3 -I packaging/homebrew/prior-bottle.py "$scratch" "$root" "$candidate_tag"
fi
synthetic=false
if [[ ! -f "$scratch/previous/filename" ]]; then
  synthetic=true
  build_bottle "$old" "$scratch/previous"
fi

# Use the public launcher source on main and the exact checkout over loopback on PRs.
packaging/homebrew/cask.sh > "$scratch/candidate/cask.rb"
if [[ "$GITHUB_EVENT_NAME" != push || "$GITHUB_REPOSITORY" != KashyapTan/Multplx ]]; then
  cp macos/Packaging/Discovery.swift "$scratch/http/"
  sed -i '' "s|^  url .*|  url \"$root/Discovery.swift\"|" "$scratch/candidate/cask.rb"
fi
sed 's/^  version .*/  version "1"/' "$scratch/candidate/cask.rb" > "$scratch/previous/cask.rb"
swiftc packaging/homebrew/CheckRegistration.swift -o "$scratch/registered"
verify_launcher() {
  local stage
  stage="$(brew --caskroom)/multplx-app/$1"
  [[ -d "$launcher" && ! -L "$launcher" && -x "$launcher/Contents/MacOS/MultplxLauncher" ]] || exit 1
  codesign --verify --deep --strict "$launcher"
  plutil -extract CFBundleIdentifier raw "$launcher/Contents/Info.plist" | grep -Fx "$brew_id.launcher"
  [[ -L "$stage/${launcher##*/}" && "$stage/${launcher##*/}" -ef "$launcher" ]] || exit 1
  [[ -f "$stage/launcher-inode" && ! -L "$stage/launcher-inode" ]] || exit 1
  /usr/bin/stat -f "%i" "$launcher" | cmp - "$stage/launcher-inode"
  cmp "$launcher/Contents/MacOS/MultplxLauncher" "$stage/signed-launcher"
  cmp "${2:-macos/Packaging/Discovery.swift}" "$stage/Discovery.swift"
  [[ $(cat "$launcher/Contents/Resources/prefix") == "$(brew --prefix)" ]] || exit 1
  grep -Fx preserved "$apps/Multplx.app/sentinel"
}

support="$HOME/Library/Application Support/Multplx"
workspace_home="$support/Workspace"
snapshot="$support/History/last-workspace.json"
verify_discovery() {
  # Check the passive result first. On Macs with deferred discovery, Finder
  # registers apps as it encounters them while browsing Applications.
  if ! "$scratch/registered" "$brew_id.launcher" "$launcher" 20; then
    echo "Passive lookup missed the launcher. Browsing the Applications folder before first launch."
    /usr/bin/open -a Finder "$apps"
    "$scratch/registered" "$brew_id.launcher" "$launcher" 60
  fi
  mdfind -onlyin "$apps" "kMDItemCFBundleIdentifier == '$brew_id.launcher'" | grep -Fx "$launcher" ||
    echo "Spotlight indexing unavailable or pending before first launch"
  if pgrep -x Multplx || pgrep -x MultplxLauncher || [[ -e "$workspace_home" || -e "$snapshot" ]]; then
    echo "Unexpected launch or workspace initialization during discovery" >&2
    exit 1
  fi
}

# Fail only after Homebrew has backed up the installed cask. A failing
# rollback can still leave a signed app in place, so verify both outcomes.
verify_failed_upgrade() {
  local installed=$1 next=$2
  cp "$launcher/Contents/MacOS/MultplxLauncher" "$scratch/before-rollback"
  sed -e "s/^  version .*/  version \"$next\"/" \
      -e 's|run "/usr/bin/swiftc"|run "/bin/sh", args: ["-c", "echo multplx-fixture-build-failure >\&2; exit 1"]\
      run "/usr/bin/swiftc"|' "$scratch/candidate/cask.rb" > "$scratch/transition/cask.rb"
  update_tap "$scratch/transition/formula.rb"
  if brew upgrade --cask multplx-app > "$scratch/rollback.log" 2>&1; then
    echo "Expected cask build failure" >&2
    exit 1
  fi
  cat "$scratch/rollback.log"
  grep -Fq 'multplx-fixture-build-failure' "$scratch/rollback.log"
  grep -Fq 'Reverting upgrade for Cask multplx-app' "$scratch/rollback.log"
  if grep -Ei 'also failed|will not overwrite|could not roll back' "$scratch/rollback.log"; then
    echo "The previous cask failed to roll back" >&2
    exit 1
  fi
  verify_launcher "$installed"
  cmp "$scratch/before-rollback" "$launcher/Contents/MacOS/MultplxLauncher"
  verify_discovery
  update_tap "$scratch/candidate/formula.rb"
}

# Check the installed product after Homebrew relocation, including the private
# host hashes and protocol versions the app itself requires before connecting.
swiftc macos/Sources/HostBridge/BundleManifest.swift macos/Packaging/Verify.swift -o "$scratch/verify-app"
verify_pour() {
  local filename installed
  filename=$(cat "$1/filename")
  grep -F "GET /$filename " "$scratch/http.log"
  jq -e '.poured_from_bottle == true' "$(brew --prefix multplx)/INSTALL_RECEIPT.json"
  installed=$(realpath "$(brew --prefix multplx)/libexec/Multplx.app")
  codesign --verify --deep --strict "$installed"
  plutil -extract CFBundleIdentifier raw "$installed/Contents/Info.plist" | grep -Fx com.kashyaptan.multplx.brew
  plutil -extract MultplxChannel raw "$installed/Contents/Info.plist" | grep -Fx homebrew
  "$scratch/verify-app" "$installed"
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
"$scratch/registered" "$brew_id" "$(brew --prefix multplx)/libexec/Multplx.app" 20
# Existing formula users can add the launcher without disturbing a standalone app.
mkdir -p "$apps/Multplx.app"
echo preserved > "$apps/Multplx.app/sentinel"
ln -s "$scratch/missing" "$launcher"
if brew install --appdir="$apps" "$companion"; then echo "Accepted a foreign link" >&2; exit 1; fi
[[ $(readlink "$launcher") == "$scratch/missing" ]] || exit 1
unlink "$launcher"
brew install --appdir="$apps" "$full" "$companion"
verify_launcher 1
verify_discovery
if [[ $synthetic == true ]]; then test -f "$marker"; fi
receipt="$scratch/upgrade/config/multplx/package-SHA256SUMS"
cmp "$(brew --prefix multplx)/libexec/Multplx.app/Contents/Resources/SHA256SUMS" "$receipt"
echo retained > "$saved"
# First advance only the formula, as the in-app updater does.
mkdir "$scratch/transition"
cp "$scratch/candidate/formula.rb" "$scratch/transition/"
cp "$scratch/previous/cask.rb" "$scratch/transition/"
update_tap "$scratch/transition/formula.rb"
brew upgrade multplx
verify_launcher 1
version=$(git rev-list --first-parent --count HEAD)
verify_failed_upgrade 1 "$version"
brew upgrade multplx multplx-app
verify_launcher "$version"
verify_pour "$scratch/candidate"
workspace mx spawn --help > /dev/null
workspace multplx paths
test ! -e "$marker"
cmp "$(brew --prefix multplx)/libexec/Multplx.app/Contents/Resources/SHA256SUMS" "$receipt"
grep -Fx retained "$saved"

# Refuse a swapped target. Cleanup must use the installed receipt rather than
# the current formula binary or any other copy of Multplx.
mv "$launcher" "$apps/.retained-launcher"
ln -s "$apps/Multplx.app" "$launcher"
if brew uninstall --cask multplx-app; then echo "Removed a replacement" >&2; exit 1; fi
[[ $(readlink "$launcher") == "$apps/Multplx.app" ]] || exit 1
unlink "$launcher"
mv "$apps/.retained-launcher" "$launcher"
brew uninstall --cask multplx-app
[[ ! -e "$launcher" && ! -L "$launcher" ]] || exit 1

# Homebrew path guards expand brackets as globs. A custom folder with a
# literal bracket must still protect a replacement, even an identical copy.
custom="$scratch/Apps [work]"
custom_app="$custom/Multplx (Homebrew).app"
# Reuse the current formula and local bottle. Exercise the old cask's
# actual uninstall steps before testing replacement protection on the new one.
if [[ -n "$prior" ]]; then
  cp "$scratch/candidate/formula.rb" "$scratch/prior/"
  update_tap "$scratch/prior/formula.rb"
fi
brew install --appdir="$custom" "$companion"
if [[ -n "$prior" ]]; then
  [[ ! -e "$launcher" && ! -L "$launcher" ]] || exit 1
  launcher="$custom_app" verify_launcher "$prior" "$scratch/http/prior/Discovery.swift"
  update_tap "$scratch/candidate/formula.rb"
  brew upgrade --cask multplx-app
  [[ ! -e "$launcher" && ! -L "$launcher" ]] || exit 1
fi
launcher="$custom_app" verify_launcher "$version"
if [[ -n "$prior" ]]; then
  # Observe this temporary path without opening Finder during the swap.
  # The Applications installs still require discovery before first launch.
  "$scratch/registered" "$brew_id.launcher" "$custom_app" 1 || {
    [[ $? == 1 ]] || exit 1
    echo "No passive Launch Services listing in the temporary test folder"
  }
  echo "Verified reconstructed previous-main cask $prior upgrade to $version in the custom Applications folder"
fi
mv "$custom_app" "$scratch/owned"
cp -R "$scratch/owned" "$custom_app"
if brew uninstall --cask multplx-app; then echo "Removed an unowned copy" >&2; exit 1; fi
codesign --verify --strict "$custom_app"
mv "$custom_app" "$scratch/unowned"
mv "$scratch/owned" "$custom_app"
brew uninstall --cask multplx-app
[[ ! -e "$custom_app" && ! -L "$custom_app" ]] || exit 1

brew uninstall multplx
brew trust --formula "$full"
brew install multplx
verify_pour "$scratch/candidate"
brew uninstall multplx
brew install --appdir="$HOME/Applications" kashyaptan/multplx/multplx kashyaptan/multplx/multplx-app
verify_launcher "$version"
verify_discovery
verify_pour "$scratch/candidate"
# The real launch and private host handshake below must use a restored app.
verify_failed_upgrade "$version" "$((version + 1))"
brew test multplx
app=$(realpath "$(brew --prefix multplx)/libexec/Multplx.app")
XDG_CONFIG_HOME="$scratch/config" XDG_DATA_HOME="$scratch/data" XDG_BIN_HOME="$scratch/bin" \
  packaging/homebrew/test-runtime.sh "$app"

# A fresh native launch must not bootstrap either a default or an XDG CLI home.
check_cli_absent() {
  local path
  for path in "$HOME/.config/multplx" "$HOME/.local/share/multplx" "$scratch/app-cli"; do
    [[ ! -e "$path" && ! -L "$path" ]] || { echo "Unexpected CLI state at $path" >&2; exit 1; }
  done
}
check_cli_absent
[[ ! -e "$workspace_home" && ! -e "$snapshot" ]] || { echo "Expected a fresh Mac workspace" >&2; exit 1; }
XDG_CONFIG_HOME="$scratch/app-cli/config" XDG_DATA_HOME="$scratch/app-cli/data" \
  XDG_BIN_HOME="$scratch/app-cli/bin" /usr/bin/open -b "$brew_id.launcher"

# A process name alone cannot establish readiness. Only a successful private
# host handshake saves the first native snapshot, as an offline recovery copy.
for _ in {1..30}; do
  if [[ -s "$workspace_home/host.state" && -s "$snapshot" ]]; then break; fi
  sleep 1
done
[[ -s "$workspace_home/host.state" && -s "$snapshot" ]] || { echo "No native workspace handshake" >&2; exit 1; }
jq -e --arg home "$workspace_home" '
  .version == 1 and .home == $home and .snapshot.read_only == true and .snapshot.service == "recovery" and
  (.snapshot.home_id | length > 0) and (.snapshot.owner_id | length > 0)
' "$snapshot" >/dev/null || { echo "Invalid native workspace snapshot" >&2; exit 1; }
check_process() {
  [[ $1 =~ ^[0-9]+$ && $(ps -ww -p "$1" -o comm=) == "$app/Contents/MacOS/$2" ]] ||
    { echo "Expected one running $app/Contents/MacOS/$2" >&2; exit 1; }
}
pid=$(pgrep -x Multplx || true)
check_process "$pid" Multplx
host=$(pgrep -P "$pid" -x multplx-host || true)
check_process "$host" multplx-host
kill -0 "$pid" "$host"
check_cli_absent
"$scratch/registered" "$brew_id.launcher" "$launcher" 20
"$scratch/registered" "$brew_id" "$app" 20
# The long-standing terminal shortcut still targets this same running app.
XDG_CONFIG_HOME="$scratch/app-cli/config" XDG_DATA_HOME="$scratch/app-cli/data" \
  XDG_BIN_HOME="$scratch/app-cli/bin" multplx --app
[[ $(pgrep -x Multplx) == "$pid" ]] || exit 1
check_cli_absent
