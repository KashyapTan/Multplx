#!/bin/bash
# Render only validated fields from the exact checkout and tested archives.
set -euo pipefail
revision=$(git rev-parse HEAD)
[[ "$revision" == "$GITHUB_SHA" && $(git rev-parse --is-shallow-repository) == false ]] || exit 1
[[ $1 =~ ^[0-9a-f]{64}$ ]] || exit 1
version=$(git rev-list --first-parent --count HEAD)
url="https://github.com/KashyapTan/Multplx/archive/$revision.tar.gz"
block=""
if [[ $# != 1 ]]; then
  [[ $# == 4 && $2 =~ ^arm64_[a-z_]+$ && $3 =~ ^[0-9a-f]{64}$ ]] || exit 1
  case "$4" in
    any|any_skip_relocation) cellar="cellar: :$4, " ;;
    /opt/homebrew/Cellar) cellar="" ;;
    *) exit 1 ;;
  esac
  block=$(cat <<RUBY
  bottle do
    root_url "https://github.com/KashyapTan/Multplx/releases/download/brew-$revision"
    sha256 ${cellar}$2: "$3"
  end
RUBY
)
fi
sed -e "s|@URL@|$url|" -e "s/@VERSION@/$version/" -e "s/@SHA256@/$1/" \
  packaging/homebrew/multplx.rb.in |
  BOTTLE_BLOCK="$block" awk 'BEGIN { block = ENVIRON["BOTTLE_BLOCK"] } /^  license / && block { print; print ""; print block; next } {print}'
