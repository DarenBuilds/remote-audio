#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build artifacts
swiftc -D DUPLEX_TESTS -D PAIRING_ISOLATED -parse-as-library Shared/*.swift Mac/*.swift e2e/duplex/{Signals,MockMac,InputTests,ImpairedNetwork,Unit}.swift -o build/duplex-unit
build/duplex-unit
