#!/bin/bash
# Check high-signal swift-format diagnostics without imposing a whitespace style.
set -euo pipefail
directory=$(cd "$(dirname "$0")" && pwd -P)
log=$(mktemp)
trap 'rm -f "$log"' EXIT
rules='{"rules":{"NeverForceUnwrap":true,"NeverUseForceTry":true,"AmbiguousTrailingClosureOverload":true,"NoAssignmentInExpressions":true}}'
formatter=(swift-format)
if [[ $(uname -s) == Darwin ]]; then formatter=(xcrun swift-format); fi
if ! "${formatter[@]}" lint --configuration "$rules" --recursive --no-color-diagnostics "$directory/Sources" 2>"$log"; then
  cat "$log" >&2
  exit 1
fi
if grep -E '\[(NeverForceUnwrap|NeverUseForceTry|AmbiguousTrailingClosureOverload|NoAssignmentInExpressions)\]' "$log" >&2; then
  exit 1
fi
