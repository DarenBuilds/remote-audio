#!/bin/zsh
# Render only an offscreen host. No camera, real audio, Apple identity or live Keychain.
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p build/RemoteAudio17 artifacts
app=build/RemoteAudio17/brand-check
swiftc -D DUPLEX_TESTS -D PAIRING_ISOLATED -parse-as-library Shared/*.swift Mac/*.swift \
    e2e/duplex/{Signals,MockMac,BrandCheck}.swift -o "$app"
nm -u "$app" > "$app.symbols"
if grep -Eq 'AudioObjectSetPropertyData|SecItem(CopyMatching|Add|Update|Delete)' "$app.symbols"; then
    print 'Refusing UI test with real hardware writes or a Keychain implementation'
    exit 1
fi
"$app"
