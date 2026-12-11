#!/bin/bash
# Render a formula for the exact, fully checked out commit and tested archive.
set -euo pipefail
revision=$(git rev-parse HEAD)
[[ "$revision" == "$GITHUB_SHA" && $(git rev-parse --is-shallow-repository) == false ]] || exit 1
[[ $1 =~ ^[0-9a-f]{64}$ ]] || exit 1
version=$(git rev-list --first-parent --count HEAD)
url="https://github.com/KashyapTan/Multplx/archive/$revision.tar.gz"
sed -e "s|@URL@|$url|" -e "s/@VERSION@/$version/" -e "s/@SHA256@/$1/" \
  packaging/homebrew/multplx.rb.in
