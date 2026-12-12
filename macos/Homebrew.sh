#!/bin/bash
# Homebrew links both commands to the same signed bundle used by Finder.
set -euo pipefail
script=$(realpath "$0")
resources=${script%/*}
tool=${0##*/}
if [[ $tool == multplx && $# == 1 && $1 == --app ]]; then
  exec /usr/bin/open "${resources%/Contents/Resources}"
fi

config=${XDG_CONFIG_HOME:-"$HOME/.config"}/multplx
bin=${XDG_DATA_HOME:-"$HOME/.local/share"}/multplx/brew-bin
if [[ ! -x "$bin/$tool" || ! -f "$bin/.multplx-config" ]] ||
   ! cmp -s "$resources/SHA256SUMS" "$config/package-SHA256SUMS"; then
  # Preserve machine-readable stdout and never run a stale generation if
  # the transactional installer needs user input or refuses the upgrade.
  /bin/bash "$resources/RuntimeSetup.sh" upgrade >&2
fi
if [[ ${1:-} == launcher-install ]]; then
  export XDG_BIN_HOME="$bin"
fi
exec "$bin/$tool" "$@"
