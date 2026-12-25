#!/bin/bash
# Exercise the WSS client without a server account, app trust exception or change to the Mac keychain.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 -c 'import cryptography, websockets.asyncio.server'
mkdir -p build
work=$(mktemp -d "$PWD/build/relay.XXXXXXXX")
device=""
peer=""
cleanup() {
    if [[ -n "$peer" ]]; then
        kill "$peer" 2>/dev/null || true
        wait "$peer" 2>/dev/null || true
    fi
    if [[ -n "$device" ]]; then
        xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
        xcrun simctl delete "$device"
    fi
    rm -f "$work/root.cer" "$work/test.pem" "$work/port"
}
trap cleanup EXIT
echo "Test artifacts in $work"
python3 Tools/fixture_relay.py "$work" > "$work/events.log" 2>&1 &
peer=$!
device=$(xcrun simctl create "LongRun WSS Fixture" "com.apple.CoreSimulator.SimDeviceType.iPhone-16" ${IOS_RUNTIME:+"$IOS_RUNTIME"})
xcrun simctl bootstatus "$device" -b > "$work/boot.log"
if [[ ! -s "$work/port" ]]; then cat "$work/events.log"; exit 1; fi
xcrun simctl keychain "$device" add-root-cert "$work/root.cer"
export TEST_RUNNER_LONGRUN_FIXTURE_PORT
TEST_RUNNER_LONGRUN_FIXTURE_PORT=$(cat "$work/port")
export LONGRUN_FIXTURE_PORT="$TEST_RUNNER_LONGRUN_FIXTURE_PORT"
result=0
xcodebuild -scheme LongRun -project LongRun.xcodeproj -configuration Debug \
    -destination "platform=iOS Simulator,id=$device" -derivedDataPath build/RelayTest \
    -resultBundlePath "$work/test.xcresult" -parallel-testing-enabled NO \
    'OTHER_SWIFT_FLAGS=$(inherited) -DLONGRUN_RELAY_TEST' \
    -only-testing:LongRunTests/RelayTests -only-testing:LongRunUITests/RelayFlowTests test > "$work/xcode.log" 2>&1 || result=$?
grep -E 'error:|warning:|Test Case|Executed [0-9]+ test|TEST (SUCCEEDED|FAILED)' "$work/xcode.log" || true
cat "$work/events.log"
[[ $result -eq 0 ]] || exit "$result"
for event in gap.resynced studio.observed home.authenticated.2 accepted.disconnected studio.revoked home.revoked pool.confirmed mobile.observed mobile.revoked; do
    grep -Fxq "$event" "$work/events.log"
done
[[ $(grep -cFx home.submit "$work/events.log") -eq 1 ]]
[[ $(grep -cFx studio.submit "$work/events.log") -eq 1 ]]
if grep -q 'FAIL' "$work/events.log"; then exit 1; fi
