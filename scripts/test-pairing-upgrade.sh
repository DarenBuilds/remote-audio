#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p build/RemoteAudio17 artifacts
binary=build/RemoteAudio17/pairing-check
swiftc -D DUPLEX_TESTS -D PAIRING_ISOLATED -D PAIRING_CHECK -D LIVE_PREVIEW -parse-as-library \
    Shared/*.swift Mac/*.swift e2e/duplex/{Signals,MockMac,Preview,OneTouchCheck,PairingCheck}.swift -o "$binary"
nm -u "$binary" > "$binary.symbols"
if grep -Eq 'AudioObjectSetPropertyData|SecItem(CopyMatching|Add|Update|Delete)' "$binary.symbols"; then
    print "Refusing test with a HAL setter or real Keychain functions"
    exit 1
fi
"$binary"
