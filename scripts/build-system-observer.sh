#!/bin/zsh
# Build a passive route check, without starting the observer or any audio.
set -euo pipefail
cd "${0:A:h:h}"
dir=build/RemoteAudio17/DeviceReview
mkdir -p "$dir"
bin="$dir/observe-routes"
swiftc -D PAIRING_ISOLATED -parse-as-library Shared/Transport.swift Mac/AssistantSource.swift Mac/SystemAudio.swift \
   scripts/ObserveSystemRoute.swift -o "$bin"
nm -u "$bin" > "$bin.symbols"
if grep -Eq 'AudioObjectSetPropertyData|AudioHardware(Create|Destroy)|AudioDevice(Start|Create)|AudioOutputUnitStart|AudioUnitRender|SecItem(CopyMatching|Add|Update|Delete)' "$bin.symbols"; then
    print 'Unexpected write, capture or keychain link in observer.'
    exit 1
fi
shasum -a 256 "$bin" > "$bin.sha256"
print "Read-only observer built. No devices opened."
