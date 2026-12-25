#!/usr/bin/env bash
# Explicitly opt in to a production path check with two ephemeral test identities.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
work=$(mktemp -d "${TMPDIR:-/tmp}/LongRunServer.XXXXXXXX")
device=""
pid=""
cleanup() {
    if [[ -n "$pid" ]]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    if [[ -n "$device" ]]; then
        xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
        xcrun simctl delete "$device"
    fi
    python3 -c 'import sys,shutil;shutil.rmtree(sys.argv[1])' "$work"
}
trap cleanup EXIT
swift build --target LongRunCodex >"$work/build.log" 2>&1 || { tail -25 "$work/build.log"; exit 1; }
bin=$(swift build --show-bin-path)
xcrun swiftc -parse-as-library -package-name longrun -target "$(uname -m)-apple-macosx14.0" -I "$bin" \
    "$bin/LongRunCore.o" "$bin/LongRunCodex.o" Scripts/check-server-host.swift Sources/LongRun/PairingQRCode.swift -o "$work/host"
device=$(xcrun simctl create "LongRun Server test" "iPhone 16" ${IOS_RUNTIME:+"$IOS_RUNTIME"})
xcrun simctl bootstatus "$device" -b >"$work/boot.log"
"$work/host" "$work" >"$work/host.log" 2>&1 &
pid=$!
for (( i=0; i<250; i++ )); do
    if [[ -s "$work/first" ]]; then break; fi
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 0.2
done
if [[ ! -s "$work/first" ]]; then head -5 "$work/host.log"; exit 1; fi
cd apps/mobile/ios
export TEST_RUNNER_LONGRUN_SERVER_TEST_PATH="$work"
result=0
xcodebuild -scheme LongRun -project LongRun.xcodeproj -configuration Debug \
    -destination "platform=iOS Simulator,id=$device" -derivedDataPath build/RelayLive \
    -resultBundlePath "$work/test.xcresult" -parallel-testing-enabled NO \
    'OTHER_SWIFT_FLAGS=$(inherited) -DLONGRUN_SERVER_TEST' -only-testing:LongRunTests/ServerPairingTests \
    test >"$work/xcode.log" 2>&1 || result=$?
grep -E 'error:|Test Case|Executed [0-9]+ test|TEST (SUCCEEDED|FAILED)' "$work/xcode.log" | tail -20 || true
if [[ "$result" != 0 ]]; then head -5 "$work/host.log"; exit "$result"; fi
grep -Eq 'Executed 1 test, with 0 failures' "$work/xcode.log"
wait "$pid"
pid=""
cat "$work/host.log"
