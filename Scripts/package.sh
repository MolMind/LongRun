#!/bin/bash
# Build one locally signed macOS installer.
set -euo pipefail
cd "$(dirname "$0")/.."
version="$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)"
dist="$(pwd)/dist"
output="$dist/LongRun-$version.dmg"
mkdir -p "$dist"
scratch="$(mktemp -d "$dist/.package.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT

swift build -c release
bin="$(swift build -c release --show-bin-path)"
app="$scratch/image/LongRun.app"
contents="$app/Contents"
mkdir -p "$scratch/LongRun.iconset" "$contents/MacOS" "$contents/Resources"
xcrun swiftc -parse-as-library Scripts/Icon.swift Sources/LongRun/LongRunMark.swift -o "$scratch/icon"
"$scratch/icon" "$scratch/LongRun.iconset"
iconutil -c icns "$scratch/LongRun.iconset" -o "$contents/Resources/LongRun.icns"
cp Resources/Info.plist "$contents/Info.plist"
cp "$bin/LongRun" "$bin/LongRunHost" "$contents/MacOS/"
cp ThirdPartyNotices.txt Resources/QuickStart.zh-Hans.txt "$contents/Resources/"
cp -R "$bin/LongRun_LongRun.bundle" "$contents/Resources/"
plutil -lint "$contents/Info.plist"
codesign --force --sign - --timestamp=none "$contents/MacOS/LongRunHost"
codesign --force --sign - --timestamp=none "$app"

cp Resources/QuickStart.zh-Hans.txt "$scratch/image/使用说明.txt"
ln -s /Applications "$scratch/image/Applications"
mkdir -p "$scratch/image/.background"
cp Resources/InstallerBackground.png "$scratch/image/.background/InstallerBackground.png"

# Persist a Finder icon layout in .DS_Store before compressing the image.
hdiutil create -quiet -volname "LongRun" -srcfolder "$scratch/image" -fs HFS+ -format UDRW "$scratch/layout.dmg"
mount_point="$scratch/mount"
mkdir -p "$mount_point"
hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$mount_point" "$scratch/layout.dmg"
if ! osascript <<APPLESCRIPT
tell application "Finder"
    set bgFile to (POSIX file "$mount_point/.background/InstallerBackground.png") as alias
    tell disk "LongRun"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set bounds of container window to {120, 120, 880, 600}
        set opts to the icon view options of container window
        set arrangement of opts to not arranged
        set icon size of opts to 104
        set text size of opts to 14
        set background picture of opts to bgFile
        set position of item "LongRun.app" to {210, 315}
        set position of item "Applications" to {650, 315}
        set position of item "使用说明.txt" to {430, 475}
        close
        update without registering applications
    end tell
end tell
APPLESCRIPT
then
    echo "warning: Finder layout could not be persisted, using the branded background" >&2
fi
sync
hdiutil detach -quiet "$mount_point"
hdiutil convert -quiet "$scratch/layout.dmg" -format UDZO -imagekey zlib-level=9 -o "$scratch/LongRun.dmg"
Scripts/check-package.sh "$scratch/LongRun.dmg"
mv -f "$scratch/LongRun.dmg" "$output"
echo "$output"
