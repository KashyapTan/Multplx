#!/bin/bash
# Build a local-only Git for the standalone bundle. Never run on the user's Mac.
# Usage: private-git.sh <staged Contents> <build cache directory>
set -euo pipefail
contents=${1:?}
cache=${2:?}
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
name=git-2.56.1
digest=f0b0bf89264b9bd2e1c640363e7529643989da76281600473c50745cd34a607f
url=https://www.kernel.org/pub/software/scm/git/$name.tar.xz
resources="$contents/Resources/Git"
templates="$resources/share/git-core/templates"
mkdir -p "$cache" "$contents/Helpers" "$templates/info"
scratch=$(mktemp -d "$cache/staging.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
archive="$resources/$name.tar.xz"
if [[ -f "$cache/$name.tar.xz" ]]; then
  cp "$cache/$name.tar.xz" "$archive"
else
  curl --disable --proto '=https' --proto-redir '=https' --fail --location --silent --show-error \
    --max-time 300 --retry 2 "$url" --output "$archive"
fi
[[ $(shasum -a 256 <"$archive" | cut -d' ' -f1) == "$digest" ]] || {
  echo "Private Git source checksum mismatch." >&2
  exit 1
}
cp "$archive" "$scratch/source"
mv "$scratch/source" "$cache/$name.tar.xz"
tar -xf "$archive" -C "$scratch"
src="$scratch/$name"
# All required worktree operations are builtins. Do not install commands,
# credential helpers, sample hooks, system config or remote transports.
make -C "$src" -j2 git prefix=/nonexistent/multplx NO_GETTEXT=1 NO_PERL=1 NO_TCLTK=1 \
  NO_CURL=1 NO_EXPAT=1 NO_OPENSSL=1 NO_PYTHON=1 NO_RUST=1 CC=clang CFLAGS="-O2 -mmacosx-version-min=14.0"
install -m 755 "$src/git" "$contents/Helpers/git"
cp "$src/templates/description" "$templates/"
cp "$src/templates/info/exclude" "$templates/info/"
# Include the exact source and build recipe with every copy, even offline.
cp "$src/COPYING" "$resources/"
cp "$0" "$resources/BuildRecipe.txt"
chmod 644 "$resources/BuildRecipe.txt"
printf 'Git (GPL-2.0)\nSource: %s\nSHA-256: %s\nSee COPYING, BuildRecipe.txt and %s.tar.xz.\n' \
  "$url" "$digest" "$name" > "$resources/NOTICE"
