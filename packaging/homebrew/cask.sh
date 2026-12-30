#!/bin/bash
# The runner and tap publish the same launcher source for the checkout.
set -euo pipefail
revision=$(git rev-parse HEAD)
[[ "$revision" == "$GITHUB_SHA" && $(git rev-parse --is-shallow-repository) == false ]] || exit 1
version=$(git rev-list --first-parent --count HEAD)
source=macos/Packaging/Discovery.swift
digest=$(git show "HEAD:$source" | shasum -a 256 | cut -d ' ' -f1)
url="https://raw.githubusercontent.com/KashyapTan/Multplx/$revision/$source"
sed -e "s|@URL@|$url|" -e "s/@VERSION@/$version/" -e "s/@SHA256@/$digest/" \
  packaging/homebrew/multplx-app.rb.in
