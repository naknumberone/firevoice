#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

xcodebuild -project FireVoice.xcodeproj -scheme FireVoice \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath DerivedData -onlyUsePackageVersionsFromResolvedFile \
  'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO CODE_SIGN_IDENTITY=- build

app="DerivedData/Build/Products/Release/FireVoice.app"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
lipo "$app/Contents/MacOS/FireVoice" -verify_arch arm64 x86_64
codesign --verify --deep --strict "$app"

mkdir -p build
work_dir=$(mktemp -d "build/.dmg.XXXXXXXX")
trap 'rm -rf "$work_dir"' EXIT

mkdir "$work_dir/contents"
ditto "$app" "$work_dir/contents/FireVoice.app"
ln -s /Applications "$work_dir/contents/Applications"

dmg="build/FireVoice-${version}-macOS-universal.dmg"
hdiutil create -volname 'Fire Voice' -fs HFS+ -format UDZO \
  -srcfolder "$work_dir/contents" "$work_dir/FireVoice.dmg"
hdiutil verify "$work_dir/FireVoice.dmg"
mv -f "$work_dir/FireVoice.dmg" "$dmg"
printf 'Created %s\n' "$dmg"
