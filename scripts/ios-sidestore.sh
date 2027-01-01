#!/usr/bin/env bash
# Package the iPhone app for import. SideStore supplies the Apple signature on device.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
if (( $# )); then
  echo "Usage: scripts/ios-sidestore.sh" >&2
  exit 64
fi

revision="$(git rev-parse --short=12 HEAD)"
if ! git diff --quiet HEAD -- apps/ios-native scripts/ios-sidestore.sh; then revision="$revision-dirty"; fi
tmp="$(mktemp -d "${TMPDIR:-/tmp}/cloudex-sidestore.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
derived="${CLOUDEX_SIDESTORE_BUILD_DIR:-$PWD/.cloudex-state/ios-sidestore}"
bundle=com.cloudex.phone
xcodebuild -project apps/ios-native/CloudexNative.xcodeproj -scheme CloudexNative \
  -configuration Release -destination generic/platform=iOS -derivedDataPath "$derived" -jobs 3 \
  CODE_SIGNING_ALLOWED=NO TARGETED_DEVICE_FAMILY=1 ARCHS=arm64 \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) CLOUDEX_STANDALONE' \
  CLOUDEX_BUNDLE_PREFIX="$bundle" CLOUDEX_SOURCE_REVISION="$revision" build

# Stage a copy so a normal Xcode build keeps its Share and Widget extensions.
app="$tmp/Payload/CloudexNative.app"
mkdir -p "$app"
rsync -a --exclude='/PlugIns' --exclude='/embedded.mobileprovision' --exclude='/_CodeSignature' \
  "$derived/Build/Products/Release-iphoneos/CloudexNative.app/" "$app/"
read_info() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Info.plist"; }
[[ "$(read_info CFBundleIdentifier)" == "$bundle" && "$(read_info CloudexSourceRevision)" == "$revision" ]]
[[ "$(read_info UIDeviceFamily:0)" == 1 && "$(read_info DTPlatformName)" == iphoneos ]]
[[ "$(lipo -archs "$app/$(read_info CFBundleExecutable)")" == arm64 ]]
[[ ! -e "$app/PlugIns" && ! -e "$app/embedded.mobileprovision" ]]
version="$(read_info CFBundleVersion)"
[[ "$version" =~ ^[0-9.]+$ ]]
# Ad-hoc signing adds a code directory, without a developer identity or App Group.
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict --deep "$app"
ditto -c -k --norsrc --keepParent "$tmp/Payload" "$tmp/Cloudex.ipa"
unzip -tq "$tmp/Cloudex.ipa"
mkdir -p .cloudex-state/releases
output=".cloudex-state/releases/Cloudex-$version-$revision-SideStore.ipa"
if [[ -e "$output" ]]; then output="${output%.ipa}-$(date +%Y%m%d-%H%M%S).ipa"; fi
mv -n "$tmp/Cloudex.ipa" "$output"
[[ ! -e "$tmp/Cloudex.ipa" ]] || { echo "Package already exists." >&2; exit 1; }
echo "Import in SideStore on iPhone. Apple signing is still required."
shasum -a 256 "$output"
