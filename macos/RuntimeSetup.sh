#!/bin/bash
# Compatibility CLI installer for the Homebrew wrappers. The app never invokes it.
set -euo pipefail
[[ ${1:-} == install || ${1:-} == upgrade ]] || exit 2
resources=$(dirname "$0")
if [[ -f "$resources/SHA256SUMS" ]]; then
  # Keep user-owned executables out of PATH. Homebrew owns the public links.
  export XDG_BIN_HOME="${XDG_DATA_HOME:-"$HOME/.local/share"}/multplx/brew-bin"
  config=${XDG_CONFIG_HOME:-"$HOME/.config"}/multplx
  if [[ -e "$config/root" && ! -f "$XDG_BIN_HOME/.multplx-config" ]]; then
    echo "Another Multplx installation owns $config. Use its launcher-install --uninstall before switching to Homebrew. Your work is preserved." >&2
    exit 1
  fi
  export PATH="$XDG_BIN_HOME:$PATH"
fi
stage=$(mktemp -d "${TMPDIR:-/tmp}/multplx-setup.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
tar -xzf "$resources/package.tar.gz" -C "$stage"
if [[ $1 == upgrade ]]; then
  "$stage/package/bin/mx" launcher-install --package "$stage/package" --upgrade
else
  "$stage/package/bin/mx" launcher-install --package "$stage/package"
fi
