#!/bin/bash
# No remote connections. The separate integration script owns its disposable TLS environment.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
root=$(mktemp -d "$PWD/build/check.XXXXXXXX")
echo "Test artifacts in $root"
device=""
cleanup() {
    if [[ -n "$device" ]]; then
        xcrun simctl shutdown "$device" > /dev/null 2>&1 || true
        xcrun simctl delete "$device"
    fi
}
trap cleanup EXIT
device=$(xcrun simctl create "LongRun UI Test" "${IOS_DEVICE:-iPhone 16}" ${IOS_RUNTIME:+"$IOS_RUNTIME"})
xcrun simctl bootstatus "$device" -b > "$root/boot.log"
xcrun simctl ui "$device" appearance "${IOS_APPEARANCE:-light}"
plutil -lint LongRun.xcodeproj/project.pbxproj
plutil -lint LongRun/PrivacyInfo.xcprivacy
cmp LongRun/Assets.xcassets/Codex.imageset/codex.png ../../../Sources/LongRun/Assets/codex.png
cmp LongRun/Assets.xcassets/LongRunMark.imageset/longrun-mark.svg ../../../website/assets/longrun-mark.svg
xcodebuild -quiet -scheme LongRun -project LongRun.xcodeproj -configuration Debug \
    -destination "platform=iOS Simulator,id=$device" -derivedDataPath build/Checks \
    -resultBundlePath "$root/test.xcresult" -parallel-testing-enabled NO test
xcrun xcresulttool get test-results summary --path "$root/test.xcresult" > "$root/summary.json"
python3 - "$root/summary.json" <<'PY'
import json,sys
data = json.load(open(sys.argv[1]))
print(data['passedTests'], 'tests passed,', data['failedTests'], 'failed,', data['skippedTests'], 'skipped')
if data['failedTests'] or not data['passedTests'] or data['skippedTests']:
    sys.exit(1)
PY
xcodebuild -quiet -scheme LongRun -project LongRun.xcodeproj -configuration Release \
    -derivedDataPath build/Device -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
product=build/Device/Build/Products/Release-iphoneos/LongRun.app
plutil -lint "$product/Info.plist" "$product/PrivacyInfo.xcprivacy"
xcrun vtool -show-build "$product/LongRun" > "$root/release.txt"
grep -E 'platform IOS$' "$root/release.txt"
grep -E 'minos 17\.0$' "$root/release.txt"
xcrun lipo "$product/LongRun" -verify_arch arm64
python3 - "$product" <<'PY'
import pathlib, plistlib, sys
app = pathlib.Path(sys.argv[1])
info = plistlib.loads((app / "Info.plist").read_bytes())
assert info["CFBundleIdentifier"] == "com.molmind.LongRun.ios"
assert info["UIDeviceFamily"] == [1]
assert info["CFBundleIcons"]["CFBundlePrimaryIcon"]["CFBundleIconName"] == "AppIcon"
assert not info.get("NSAppTransportSecurity", {}).get("NSAllowsArbitraryLoads", False)
binary = (app / "LongRun").read_bytes()
for marker in (b"--demo", b"Landing page QA", b"wss://demo.invalid", b"LONGRUN_FIXTURE_PORT"):
    if marker in binary:
        sys.exit("Unexpected demo or fixture data in Release")
PY
echo "Unsigned Release built in $product"
