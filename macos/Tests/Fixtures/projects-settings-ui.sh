#!/bin/bash
# Called by test-ui.sh with setup|verify and the disposable workspace directory.
set -euo pipefail
root="${2:?missing test fixture}/settings-projects"
[[ "$HOME" == "$root/user" && "$MX_HOME" == "$root/data/multplx/home" && "$MX_MACOS_EXECUTABLE" == "$root/bin/mx" ]]
checkouts="$root/Local Checkouts"
if [[ $1 == setup ]]; then
  mkdir "$checkouts"
  for name in store-web store-api; do
    repo="$checkouts/$name"
    git init -q "$repo"
    echo "$name" >"$repo/README"
    git -C "$repo" add README
    git -C "$repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm Base
    git -C "$repo" rev-parse HEAD >"$root/$name.head"
  done
  exit
fi
[[ $1 == verify ]]

# Removing a membership and deleting a group must leave both projects registered and intact.
"$MX_MACOS_EXECUTABLE" project list | python3 -c '
import json, sys
from pathlib import Path

catalog = json.load(sys.stdin)
projects = catalog["projects"]
assert not catalog.get("groups"), catalog
assert sorted(p["display_name"] for p in projects) == ["store-api", "store-web"], projects
for project in projects:
    checkout, = project["checkouts"]
    assert checkout["ownership"] == "user-owned", checkout
    assert checkout["canonical_path"] == str(Path(sys.argv[1]) / project["display_name"]), checkout
' "$checkouts"
for name in store-web store-api; do
  repo="$checkouts/$name"
  git -C "$repo" rev-parse HEAD | cmp "$root/$name.head" -
  changes=$(git -C "$repo" status --porcelain)
  [[ -z "$changes" ]]
done
