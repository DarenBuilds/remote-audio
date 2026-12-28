#!/bin/zsh
# Never link the real system input setter into the process-level crash tests.
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p build/RemoteAudio17 artifacts
testbin=build/RemoteAudio17/guard-check
swiftc -D DUPLEX_TESTS -parse-as-library Shared/Transport.swift Mac/AssistantSource.swift Mac/SystemAudio.swift \
    Mac/InputSwitch.swift Mac/InputWatch.swift e2e/duplex/GuardCheck.swift -o "$testbin"
nm -u "$testbin" > "$testbin.symbols"
if grep -Eq 'AudioObjectSetPropertyData|AudioHardwareCreateProcessTap|AudioDeviceStart|AudioOutputUnitStart' "$testbin.symbols"; then
    print "Refusing to run: audio setter or capture API found"
    exit 1
fi
"$testbin"
