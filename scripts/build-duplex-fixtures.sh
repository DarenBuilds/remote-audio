#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
out=build/RemoteAudio17
mkdir -p "$out" artifacts
swiftc -D DUPLEX_TESTS -D PAIRING_ISOLATED -D LIVE_PREVIEW -parse-as-library Shared/*.swift Mac/*.swift \
  e2e/duplex/{Signals,MockMac,Preview,TerminalScenario,Host}.swift -o "$out/duplex-host"
ruby scripts/pairing-fixtures.rb
for target in LegacyPad FixturePad; do
  if ! xcodebuild -project "$out/FixtureProject/PairingFixtures.xcodeproj" -scheme "$target" \
       -configuration Debug -destination 'generic/platform=iOS Simulator' -sdk iphonesimulator \
       -derivedDataPath "$out/FixtureProducts" CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build \
       > "$out/$target-build.log" 2>&1; then
    grep -E 'error:|BUILD FAILED|failed with' "$out/$target-build.log" | head -12 || true
    exit 1
  fi
  app="$out/FixtureProducts/Build/Products/Debug-iphonesimulator/$target.app"
  test -x "$app/$target"
  if [[ -e "$app/embedded.mobileprovision" ]]; then print 'Unexpected device provisioning'; exit 1; fi
done
