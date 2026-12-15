#!/bin/bash
# Use only a fresh fixture, with both wrappers already linked by Homebrew.
set -euo pipefail
resources="$1/Contents/Resources"
[[ ! -e "${XDG_DATA_HOME:?}" && ! -e "${XDG_CONFIG_HOME:?}" && ! -e "${XDG_BIN_HOME:?}" ]] || exit 1
for tool in multplx mx; do
  [[ $(realpath "$(command -v "$tool")") == "$(realpath "$resources/$tool")" ]] || exit 1
done
codesign --verify --strict "$1"
config="$XDG_CONFIG_HOME/multplx"
mkdir -p "$config"
echo foreign > "$config/root"
if multplx paths; then echo "adopted an unrelated installation" >&2; exit 1; fi
grep -Fx foreign "$config/root"
unlink "$config/root"
multplx paths | grep -Fx "home=$XDG_DATA_HOME/multplx/home"
mx spawn --help > /dev/null
cmp "$resources/SHA256SUMS" "$config/package-SHA256SUMS"
[[ ! -e "$XDG_BIN_HOME/multplx" && ! -e "$XDG_BIN_HOME/mx" ]] || exit 1
# Only the compatibility CLI installs or upgrades this XDG runtime.
echo retained > "$XDG_DATA_HOME/multplx/home/data/fixture"
bash "$resources/RuntimeSetup.sh" upgrade </dev/null
cmp "$resources/SHA256SUMS" "$config/package-SHA256SUMS"
grep -Fx retained "$XDG_DATA_HOME/multplx/home/data/fixture"
mx launcher-install --uninstall
grep -Fx retained "$XDG_DATA_HOME/multplx/home/data/fixture"
