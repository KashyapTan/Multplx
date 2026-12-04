#!/bin/bash
# Verify the shipped installer and upgrade in disposable XDG directories.
set -euo pipefail
app=${1:-"$(dirname "$0")/dist/Multplx.app"}
codesign --verify --strict "$app"
plutil -lint "$app/Contents/Info.plist"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/multplx-bundle-test.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
scratch=$(realpath "$scratch")
export XDG_BIN_HOME="$scratch/bin"
export XDG_CONFIG_HOME="$scratch/config"
export XDG_DATA_HOME="$scratch/data"
unset MX_HOME MX_ROOT_OVERRIDE MX_CONFIG_OVERRIDE MX_STATE_OVERRIDE MX_DATA_OVERRIDE
setup="$app/Contents/Resources/RuntimeSetup.sh"
bash "$setup" install
"$scratch/bin/multplx" paths | grep -Fx "home=$scratch/data/multplx/home"
bash "$setup" upgrade </dev/null
"$scratch/bin/mx" spawn --help >/dev/null
cmp "$scratch/bin/mx" "$scratch/bin/multplx"
