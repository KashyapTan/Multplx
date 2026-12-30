#!/bin/bash
# Homebrew links both commands to the same signed bundle used by Finder.
set -euo pipefail
script=$(realpath "$0")
resources=${script%/*}
tool=${0##*/}
app=${resources%/Contents/Resources}
# Formula installs run in Homebrew's sandbox. Register the native bundle
# when the user invokes multplx, outside the build and postinstall phases.
# A headless session must still be able to use the terminal.
if [[ $tool == multplx && $app =~ /Cellar/multplx/[1-9][0-9]*/libexec/Multplx\.app$ ]]; then
  "${app%/*}/multplx-register" "$app" >/dev/null 2>&1 || true
fi
if [[ $tool == multplx && $# == 1 && $1 == --app ]]; then
  exec /usr/bin/open "$app"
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
