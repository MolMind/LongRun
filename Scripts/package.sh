#!/bin/bash
# Build one locally signed macOS installer.
set -euo pipefail
cd "$(dirname "$0")/.."
version="$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)"
dist="$(pwd)/dist"
output="$dist/LongRun-$version.dmg"
mkdir -p "$dist"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/LongRunPackage.XXXXXXXX")"
attached=0
function cleanup_package() {
    if [[ "$attached" == 1 ]]; then hdiutil detach -quiet "$mount_point" || return 1; fi
    rm -rf "$scratch"
}
trap cleanup_package EXIT

swift build -c release
bin="$(swift build -c release --show-bin-path)"
app="$scratch/image/LongRun.app"
contents="$app/Contents"
mkdir -p "$scratch/LongRun.iconset" "$contents/MacOS" "$contents/Resources"
xcrun swiftc -parse-as-library Scripts/Icon.swift Sources/LongRun/LongRunMark.swift -o "$scratch/icon"
"$scratch/icon" "$scratch/LongRun.iconset"
iconutil -c icns "$scratch/LongRun.iconset" -o "$contents/Resources/LongRun.icns"
python3 Scripts/service_config.py Resources/Info.plist "$contents/Info.plist"
cp "$bin/LongRun" "$bin/LongRunHost" "$contents/MacOS/"
cp ThirdPartyNotices.txt "$contents/Resources/"
cp -R "$bin/LongRun_LongRun.bundle" "$contents/Resources/"
plutil -lint "$contents/Info.plist"
codesign --force --sign - --timestamp=none "$contents/MacOS/LongRunHost"
codesign --force --sign - --timestamp=none "$app"

ln -s /Applications "$scratch/image/Applications"
mkdir -p "$scratch/image/.background"
xcrun swiftc -parse-as-library Scripts/Installer.swift -o "$scratch/installer"
"$scratch/installer" "$scratch" "$contents/Resources/LongRun.icns"
tiffutil -cathidpicheck "$scratch/background-1x.tiff" "$scratch/background-2x.tiff" \
    -out "$scratch/image/.background/background.tiff" >/dev/null

# Finder stores a bookmark for the background. Use the actual mounted volume
# even when macOS has assigned a suffix because another LongRun disk is open.
hdiutil create -quiet -volname "LongRun" -srcfolder "$scratch/image" -fs HFS+ -format UDRW "$scratch/layout.dmg"
mount_point="$(hdiutil attach -plist -noautoopen "$scratch/layout.dmg" | python3 -c '
import plistlib, sys
entities = plistlib.loads(sys.stdin.buffer.read())["system-entities"]
print(next(item["mount-point"] for item in entities if "mount-point" in item))
')"
attached=1
if ! osascript - "$mount_point" <<'APPLESCRIPT'
on run argv
    set mountPath to item 1 of argv
    set mountedFolder to (POSIX file mountPath) as alias
    set bgFile to (POSIX file (mountPath & "/.background/background.tiff")) as alias
    tell application "Finder"
        set targetWindow to make new Finder window to mountedFolder
        try
            tell targetWindow
                set current view to icon view
                set toolbar visible to false
                set statusbar visible to false
                set bounds to {140, 120, 800, 532}
                set opts to the icon view options of targetWindow
                set arrangement of opts to not arranged
                set icon size of opts to 88
                set text size of opts to 13
                set label position of opts to bottom
                set background picture of opts to bgFile
            end tell
            tell (target of targetWindow)
                set position of item "LongRun.app" to {166, 216}
                set position of item "Applications" to {494, 216}
            end tell
            select {}
            delay 2
        on error messageText number errorNumber
            close targetWindow
            error messageText number errorNumber
        end try
        close targetWindow
        delay 1
    end tell
end run
APPLESCRIPT
then
    echo "warning: Finder could not save the custom DMG layout" >&2
fi
sync
hdiutil detach -quiet "$mount_point"
attached=0
hdiutil convert -quiet "$scratch/layout.dmg" -format UDZO -imagekey zlib-level=9 -o "$scratch/LongRun.dmg"
Scripts/check-package.sh "$scratch/LongRun.dmg"
mv -f "$scratch/LongRun.dmg" "$output"
echo "$output"
