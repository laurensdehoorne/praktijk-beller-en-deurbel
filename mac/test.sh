#!/usr/bin/env bash
# Draait de unit-tests. Met enkel de Command Line Tools vindt `swift test` het
# Testing-framework niet vanzelf; met Xcode zijn de extra paden overbodig.
set -euo pipefail
cd "$(dirname "$0")"

CLT=/Library/Developer/CommandLineTools/Library/Developer
if [ -d "$CLT/Frameworks/Testing.framework" ] && ! xcode-select -p | grep -q Xcode.app; then
  exec swift test \
    -Xswiftc -F -Xswiftc "$CLT/Frameworks" \
    -Xlinker -F -Xlinker "$CLT/Frameworks" \
    -Xlinker -rpath -Xlinker "$CLT/Frameworks" \
    -Xlinker -rpath -Xlinker "$CLT/usr/lib" "$@"
fi
exec swift test "$@"
