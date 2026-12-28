#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build artifacts
swiftc -O -D DUPLEX_TESTS -D PAIRING_ISOLATED -parse-as-library Shared/*.swift Mac/*.swift e2e/duplex/{Signals,MockMac,RoomCheck,Speech}.swift -o build/duplex-speech
build/duplex-speech
