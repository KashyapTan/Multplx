#!/bin/bash
set -euo pipefail
# Standalone Command Line Tools place Swift Testing outside the SDK search path.
frameworks="$(xcode-select -p)/Library/Developer/Frameworks"
arguments=(test --package-path "$(dirname "$0")" --disable-xctest --enable-swift-testing)
if [[ -d "$frameworks/Testing.framework" ]]; then
  arguments+=(-Xswiftc -F -Xswiftc "$frameworks" -Xlinker -F -Xlinker "$frameworks" -Xlinker -rpath -Xlinker "$frameworks")
  arguments+=(-Xlinker -rpath -Xlinker "$frameworks/../usr/lib")
fi
exec swift "${arguments[@]}" "$@"
