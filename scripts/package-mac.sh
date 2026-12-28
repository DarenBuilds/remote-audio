#!/bin/zsh
# Local development ZIP only. No signing, installers, uploads or driver bundling.
set -euo pipefail
umask 077
cd "${0:A:h:h}"
out=build/RemoteAudio17
app="$out/Mac/Build/Products/Debug/Remote Audio.app"
test -d "$app" && test ! -L "$app" || { print 'First build a signed Mac target.'; exit 1; }
codesign --verify --deep --strict "$app"
codesign -dv --verbose=2 "$app" 2>&1 | grep '^Authority=Apple Development:' >/dev/null || {
  print 'This script expects an Apple Development build.'; exit 1
}
dest="$(mktemp -d "$out/Local-XXXXXXXX")"
ditto -c -k --norsrc --keepParent "$app" "$dest/Remote-Audio-Mac.zip"
ditto -x -k "$dest/Remote-Audio-Mac.zip" "$dest/check"
codesign --verify --deep --strict "$dest/check/Remote Audio.app"
diff -qr "$app" "$dest/check/Remote Audio.app"
shasum -a 256 "$dest/Remote-Audio-Mac.zip"
print 'Private development package only. No Developer ID signature or notarization.'
