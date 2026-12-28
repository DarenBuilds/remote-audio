#!/bin/zsh
# Isolated loopback only. No HAL writes, login keychain or real capture.
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p build/RemoteAudio17 artifacts
binary=build/RemoteAudio17/check-system
swiftc -D DUPLEX_TESTS -D PAIRING_ISOLATED -D PAIRING_CHECK -D LIVE_PREVIEW -parse-as-library \
    Shared/*.swift Mac/*.swift e2e/duplex/{Signals,MockMac,Preview,OneTouchCheck,SystemCheck}.swift -o "$binary"
nm -u "$binary" > "$binary.symbols"
if grep -Eq 'AudioObjectSetPropertyData|SecItem(CopyMatching|Add|Update|Delete)' "$binary.symbols"; then
    print "Refusing to run with an input writer or login keychain"
    exit 1
fi
"$binary"
