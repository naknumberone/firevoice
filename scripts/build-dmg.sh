#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

products_dir="$PWD/DerivedData/Build/Products"
output_dir=build
build_settings=(CODE_SIGN_IDENTITY=-)
case "${1:-}" in
  --developer-id)
    team_id="${DEVELOPMENT_TEAM:-76KPTTU9HR}"
    identity=$(security find-identity -v -p codesigning | awk -v team="($team_id)\"" \
      -v hash="${SIGNING_CERT_SHA1:-}" \
      '/"Developer ID Application: / && $NF == team && (hash == "" || $2 == toupper(hash)) { print $2 }')
    if [[ -z "$identity" || "$identity" == *$'\n'* ]]; then
      echo "Expected one valid Developer ID Application identity for team $team_id." >&2
      echo "Run 'security find-identity -v -p codesigning'. If several match, set SIGNING_CERT_SHA1." >&2
      exit 1
    fi
    products_dir="$PWD/DerivedData/Build/SignedProducts"
    output_dir=build/signed
    build_settings=("DEVELOPMENT_TEAM=$team_id" "CODE_SIGN_IDENTITY=$identity"
      "OBJROOT=$PWD/DerivedData/Build/SignedIntermediates.noindex"
      CODE_SIGN_STYLE=Manual ENABLE_HARDENED_RUNTIME=YES FIREVOICE_ENTITLEMENTS_FILE=Config/DeveloperID.entitlements
      CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS=--timestamp)
    ;;
  "") ;;
  *) echo "Usage: $0 [--developer-id]" >&2; exit 2 ;;
esac

xcodebuild -project FireVoice.xcodeproj -scheme FireVoice \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath DerivedData -onlyUsePackageVersionsFromResolvedFile \
  'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO "BUILD_DIR=$products_dir" "${build_settings[@]}" build

app="$products_dir/Release/FireVoice.app"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
for arch in arm64 x86_64; do
  lipo "$app/Contents/MacOS/FireVoice" -verify_arch "$arch"
done
codesign --verify --deep --strict "$app"

mkdir -p "$output_dir"
work_dir=$(mktemp -d "$output_dir/.dmg.XXXXXXXX")
trap 'rm -rf "$work_dir"' EXIT

mkdir "$work_dir/contents"
ditto "$app" "$work_dir/contents/FireVoice.app"
ln -s /Applications "$work_dir/contents/Applications"

dmg="$output_dir/FireVoice-${version}-macOS-universal.dmg"
hdiutil create -volname 'Fire Voice' -fs HFS+ -format UDZO \
  -srcfolder "$work_dir/contents" "$work_dir/FireVoice.dmg"
if [[ "${1:-}" == --developer-id ]]; then
  codesign --sign "$identity" --timestamp "$work_dir/FireVoice.dmg"
  codesign --verify --strict "$work_dir/FireVoice.dmg"
fi
hdiutil verify "$work_dir/FireVoice.dmg"
mv -f "$work_dir/FireVoice.dmg" "$dmg"
printf 'Created %s\n' "$dmg"
