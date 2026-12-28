#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p build/RemoteAudio17 artifacts
binary=build/RemoteAudio17/one-touch-check
swiftc -D DUPLEX_TESTS -D PAIRING_ISOLATED -D LIVE_PREVIEW -parse-as-library Shared/*.swift Mac/*.swift \
    e2e/duplex/{Signals,MockMac,Preview,OneTouchCheck}.swift -o "$binary"
nm -u "$binary" > "$binary.symbols"
if grep -q AudioObjectSetPropertyData "$binary.symbols"; then
    print "Refusing to run a simulated input test with a real HAL setter"
    exit 1
fi
"$binary"
