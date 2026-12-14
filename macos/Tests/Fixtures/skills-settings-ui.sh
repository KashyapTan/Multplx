#!/bin/bash
# Called by test-ui.sh, outside the signed UI runner's sandbox.
set -euo pipefail
root="$2/settings-skills"
[[ $HOME == "$root/user" && $MX_HOME == "$root/data/multplx/home" && $MX_MACOS_EXECUTABLE == "$root/bin/mx" ]]

write_skill() {
  mkdir -p "$1"
  printf '%s\n' "---" "name: $2" "description: $3" "---" "$3" >"$1/SKILL.md"
}

case "$1" in
  setup)
    write_skill "$HOME/.agents/skills/qa-shared" qa-shared "Check a shared invoice."
    cp "$HOME/.agents/skills/qa-shared/SKILL.md" "$root/original.md"
    for region in qaeast qawest; do
      checkout="$root/$region/Storefront"
      write_skill "$checkout/.agents/skills/qa-receipts" qa-receipts "Check a project receipt."
      git init -q "$checkout"
      git -C "$checkout" add .agents
      git -C "$checkout" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm "Seed skill"
      "$MX_MACOS_EXECUTABLE" project register "$checkout" --alias "$region" >/dev/null
    done
    write_skill "$root/imports/Original" aaa-invoice "Record the invoice."
    write_skill "$root/imports/Conflict" aaa-invoice "Replace the invoice."
    printf 'Retain this supporting file.\n' >"$root/imports/Original/notes.txt"
    ;;
  verify)
    cmp "$root/original.md" "$HOME/.agents/skills/qa-shared/SKILL.md"
    for region in qaeast qawest; do
      changes=$(git -C "$root/$region/Storefront" status --porcelain)
      [[ -z "$changes" ]]
    done
    for file in SKILL.md notes.txt; do
      cmp "$root/imports/Original/$file" "$MX_HOME/config/skills/aaa-invoice/$file"
    done
    "$MX_MACOS_EXECUTABLE" skills list --home "$MX_HOME" --json >"$root/current.json"
    /usr/bin/python3 - "$root" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
skills = json.loads((root / "current.json").read_text())["skills"]
receipts = {Path(s["project"]): s["enabled"] for s in skills if s["name"] == "qa-receipts"}
assert receipts == {root / "qaeast/Storefront": False, root / "qawest/Storefront": True}, receipts
for name, source in (("qa-shared", "global"), ("aaa-invoice", "custom")):
    rows = [(s["source"], s["enabled"]) for s in skills if s["name"] == name]
    assert rows == [(source, True)], (name, rows)
PY
    ;;
  *) exit 2 ;;
esac
