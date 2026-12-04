#!/bin/bash
set -euo pipefail
# Standalone Command Line Tools place Swift Testing outside the SDK search path.
frameworks="$(xcode-select -p)/Library/Developer/Frameworks"
flags=()
if [[ -d "$frameworks/Testing.framework" ]]; then
  flags=(-Xswiftc -F -Xswiftc "$frameworks" -Xlinker -F -Xlinker "$frameworks" -Xlinker -rpath -Xlinker "$frameworks")
  flags+=(-Xlinker -rpath -Xlinker "$frameworks/../usr/lib")
fi
swift test --package-path "$(dirname "$0")" --disable-xctest --enable-swift-testing "${flags[@]}" "$@"
