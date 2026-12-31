#!/usr/bin/env bash
# Build with the Xcode project's Apple Development identity and App Group.
set -euo pipefail
umask 077
mode="${1:---check}"
case "$mode" in
  --check|--build|--install) ;;
  --help|-h)
    echo "Usage: scripts/ios-device.sh [--check | --build | --install [device-identifier]]"
    exit 0 ;;
  *) echo "Unknown option. Run scripts/ios-device.sh --help" >&2; exit 64 ;;
esac
if (( $# > 2 )) || [[ $# == 2 && "$mode" != --install ]]; then
  echo "Only --install takes a device identifier." >&2
  exit 64
fi
cd "$(dirname "$0")/.."
project=apps/ios-native/CloudexNative.xcodeproj
tmp="$(mktemp -d "${TMPDIR:-/tmp}/cloudex-ios.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
xcodebuild -version
destination=generic/platform=iOS
if [[ "$mode" != --build ]]; then
  xcrun devicectl list devices --json-output "$tmp/devices.json" >/dev/null
  device="$(node - "$tmp/devices.json" "$mode" "${2:-}" <<'JS'
const [, , path, mode, requested] = process.argv;
const devices = JSON.parse(require("node:fs").readFileSync(path)).result.devices;
let paired = 0;
const candidates = [];
for (const d of devices) {
  const hardware = d.properties?.hardware ?? d.hardwareProperties;
  const connection = d.properties?.connection ?? d.connectionProperties;
  if (hardware?.platform !== "iOS" || hardware.reality === "simulated" || connection?.pairingState !== "paired"
      || (requested && ![hardware.udid, d.identifier].includes(requested))) continue;
  paired++;
  // Older Xcode reports a disconnected tunnel even when it can open one on demand.
  if (["available", "connected", "disconnected"].includes(connection.state ?? connection.tunnelState)) {
    candidates.push(hardware.udid ?? d.hardwareProperties?.udid ?? d.identifier);
  }
}
const hint = "Connect and unlock the device, then check Devices and Simulators in Xcode.";
if (mode === "--check") {
  console.log(`Paired physical iOS devices visible to Xcode: ${paired}`);
  console.log(`Selectable for installation: ${candidates.length}`);
  console.log(`Paired but unavailable: ${paired - candidates.length}`);
  if (paired > candidates.length) console.log(hint);
} else if (candidates.length === 1) console.log(candidates[0]);
else {
  console.error(candidates.length ? "Multiple devices. Specify one identifier from xcrun devicectl list devices." :
    paired ? "Paired device unavailable for installation. " + hint :
    "No matching paired device. Connect, unlock and trust the iPhone or iPad in Xcode.");
  process.exit(1);
}
JS
)"
  if [[ "$mode" == --check ]]; then
    printf '%s\n' "$device"
    security find-identity -v -p codesigning | tail -n 1
    echo "Identity count alone does not confirm signing. Xcode needs an account and matching profiles for the app, Share and Widget targets."
    echo "Use --build to verify signing or --install to build and install on a paired device."
    exit 0
  fi
  destination="platform=iOS,id=$device"
fi

revision="$(git rev-parse --short=12 HEAD)"
if ! git diff --quiet HEAD -- apps/ios-native; then revision="$revision-dirty"; fi
derived="${CLOUDEX_DEVICE_BUILD_DIR:-$PWD/.cloudex-state/ios-device}"
xcodebuild -project "$project" -scheme CloudexNative -configuration Release \
  -destination "$destination" -derivedDataPath "$derived" -jobs 3 -allowProvisioningUpdates \
  CLOUDEX_SOURCE_REVISION="$revision" build

app="$derived/Build/Products/Release-iphoneos/CloudexNative.app"
for bundle in "$app" "$app/PlugIns/CloudexShare.appex" "$app/PlugIns/CloudexWidget.appex"; do
  [[ -s "$bundle/embedded.mobileprovision" ]] || { echo "Missing profile for $(basename "$bundle")" >&2; exit 1; }
  codesign --verify --strict "$bundle"
done
codesign --verify --strict --deep "$app"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Info.plist")"
[[ "$version" =~ ^[0-9.]+$ ]]
mkdir -p .cloudex-state/releases "$tmp/Payload"
output="$PWD/.cloudex-state/releases/Cloudex-$version-$revision.ipa"
ditto "$app" "$tmp/Payload/CloudexNative.app"
ditto -c -k --keepParent "$tmp/Payload" "$tmp/Cloudex.ipa"
unzip -tq "$tmp/Cloudex.ipa"
if [[ -e "$output" ]]; then output="${output%.ipa}-$(date +%Y%m%d-%H%M%S).ipa"; fi
mv -n "$tmp/Cloudex.ipa" "$output"
[[ ! -e "$tmp/Cloudex.ipa" ]] || { echo "Package already exists." >&2; exit 1; }
echo "Development package: $output"
if [[ "$mode" == --install ]]; then
  xcrun devicectl device install app --device "$device" "$app"
fi
