#!/bin/bash
# Run inside the native setup console so interactive owner checks stay visible.
set -euo pipefail
[[ ${1:-} == install || ${1:-} == upgrade ]] || exit 2
stage=$(mktemp -d "${TMPDIR:-/tmp}/multplx-setup.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
tar -xzf "$(dirname "$0")/package.tar.gz" -C "$stage"
if [[ $1 == upgrade ]]; then
  "$stage/package/bin/mx" launcher-install --package "$stage/package" --upgrade
else
  "$stage/package/bin/mx" launcher-install --package "$stage/package"
fi
