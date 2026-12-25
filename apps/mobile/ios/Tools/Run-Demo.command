#!/bin/bash
# Use one dedicated simulator so the demo never replaces an existing LongRun installation elsewhere.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
phone=$(xcrun simctl list devices available --json | python3 -c '
import json, sys
print(next((d["udid"] for runtime, devices in json.load(sys.stdin)["devices"].items()
            if ".iOS-" in runtime for d in devices if d["name"] == "LongRun iPhone"), ""))
')
if [[ -z "$phone" ]]; then
    phone=$(xcrun simctl create "LongRun iPhone" "iPhone 16")
fi
xcrun simctl bootstatus "$phone" -b
echo "正在构建 LongRun iOS 开发验证…"
xcodebuild -quiet -scheme LongRun -project LongRun.xcodeproj -configuration Debug \
    -derivedDataPath build/Preview -destination "platform=iOS Simulator,id=$phone" build
product="build/Preview/Build/Products/Debug-iphonesimulator/LongRun.app"
xcrun simctl install "$phone" "$product"
xcrun simctl launch --terminate-running-process "$phone" com.molmind.LongRun.ios \
    --demo -AppleLanguages '(zh-Hans)' -AppleLocale zh_CN
if open -Ra Simulator >/dev/null 2>&1; then
    open -g -a Simulator --args -CurrentDeviceUDID "$phone"
else
    echo "Simulator.app 未安装，应用已通过 simctl 启动在 $phone"
fi
