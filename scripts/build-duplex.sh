#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:-unsigned-mac}"
out=build/RemoteAudio17
if [[ "$mode" == unsigned* ]]; then out=build/RemoteAudio17/Unsigned; fi
mkdir -p "$out" build/RemoteAudio17 artifacts
case "$mode" in mac|phone|sim|all|unsigned|unsigned-mac) ;; *) print 'Usage: scripts/build-duplex.sh [mac|phone|sim|all|unsigned|unsigned-mac]'; exit 2 ;; esac
team=""
if [[ "$mode" == unsigned* || "$mode" == sim ]]; then
  unset DEVELOPMENT_TEAM
else
  if grep -Eq "PRODUCT_BUNDLE_IDENTIFIER: org[.]example[.]" project.yml; then
    print "Use scripts/prepare-personal.py first. The sample namespace is for unsigned builds only."
    exit 2
  fi
  team="$(printenv DEVELOPMENT_TEAM || true)"
  if [[ -z "$team" && -f project.local.yml ]]; then
    team="$(awk '/DEVELOPMENT_TEAM:/{print $2;exit}' project.local.yml)"
  fi
  if [[ -n "$team" ]]; then export DEVELOPMENT_TEAM="$team"; fi
fi
if command -v "${XCODEGEN:-xcodegen}" > /dev/null; then
  "${XCODEGEN:-xcodegen}" generate --spec project.yml
else
  ruby scripts/duplex-project.rb
fi

build_target() {
  local target=$1 platform=$2 folder=$3 app=$4
  local -a signing
  if [[ "$platform" == "generic/platform=iOS Simulator" || "$mode" == unsigned* ]]; then
    signing=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM=)
  elif [[ -n "$team" ]]; then
    signing=("DEVELOPMENT_TEAM=$team")
  else
    print 'Set your own team in the private configuration before signing.'
    return 2
  fi
  if ! xcodebuild -project RemoteAudio.xcodeproj -scheme "$target" -configuration Debug \
      -derivedDataPath "$out/$folder" -destination "$platform" "${signing[@]}" build \
      > "$out/$folder.log" 2>&1; then
    if grep -q 'errSecInternalComponent' "$out/$folder.log"; then
      print "开发签名失败（errSecInternalComponent）。未生成可交付的签名包。"
    fi
    grep -E '(error:|BUILD FAILED)' "$out/$folder.log" | head -20 || true
    return 1
  fi
  local bundle="$out/$folder/Build/Products/$app"
  if [[ "$mode" != unsigned* && "$folder" != Simulator ]]; then
    codesign --verify --strict "$bundle"
  fi
  print "已构建 $bundle"
}
if [[ "$mode" == (mac|all|unsigned|unsigned-mac) ]]; then
  build_target RemoteMicMac 'platform=macOS,arch='"$(uname -m)" Mac 'Debug/Remote Audio.app'
fi
if [[ "$mode" == (phone|all|unsigned) ]]; then
  build_target RemoteMicPhone 'generic/platform=iOS' Phone 'Debug-iphoneos/Remote Audio.app'
fi
if [[ "$mode" == (sim|all) ]]; then
  build_target RemoteMicPhone 'generic/platform=iOS Simulator' Simulator 'Debug-iphonesimulator/Remote Audio.app'
fi
