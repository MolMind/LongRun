#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
startup=0
if [[ "${1:-}" == --startup ]]; then
    startup=1
    shift
fi
if [[ $# -gt 1 ]]; then
    echo "Usage: Scripts/check-package.sh [--startup] [dmg-path]" >&2
    exit 2
fi

version="$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)"
image="${1:-$(pwd)/dist/LongRun-$version.dmg}"
hdiutil verify -quiet "$image"
mount_root="${TMPDIR:-/tmp}"
point="$(mktemp -d "${mount_root%/}/LongRunMount.XXXXXXXX")"
attached=0
function unmount_longrun() {
    if [[ "$attached" == 1 ]]; then hdiutil detach -quiet "$point"; fi
    rmdir "$point"
}
trap unmount_longrun EXIT
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$point" -quiet "$image"
attached=1

contents="$point/LongRun.app/Contents"
codesign --verify --strict --deep "$point/LongRun.app"
test -x "$contents/MacOS/LongRun"
test -x "$contents/MacOS/LongRunHost"
test -d "$contents/Resources/LongRun_LongRun.bundle"
for image in services/relay/skins/*.{png,mp4}; do
    test ! -e "$contents/Resources/LongRun_LongRun.bundle/Contents/Resources/${image##*/}"
done
test -z "$(find "$contents" -iname '*.mp4' -print -quit)"
for asset in Dragon.msl Whale.msl Eclipse.msl Eyes.msl Limitless.msl Crows.msl Meadow.msl Daisy.msl IMiss.msl; do
    cmp "$contents/Resources/LongRun_LongRun.bundle/Contents/Resources/$asset" "Sources/LongRun/Assets/$asset"
done
cmp "$contents/Resources/ThirdPartyNotices.txt" ThirdPartyNotices.txt
python3 - "$contents/Info.plist" <<'PYTHON'
from pathlib import Path
import plistlib, sys
from Scripts.service_config import client_settings

expected = plistlib.loads(Path("Resources/Info.plist").read_bytes())
expected.update(client_settings())
if plistlib.loads(Path(sys.argv[1]).read_bytes()) != expected:
    sys.exit("Unexpected packaged application configuration")
PYTHON
test "$(readlink "$point/Applications")" = "/Applications"
test -s "$contents/Resources/LongRun.icns"
test -s "$point/.background/background.tiff"
test ! -e "$contents/Resources/QuickStart.zh-Hans.txt"
test ! -e "$point/使用说明.txt"
test ! -e "$point/LongRun Demo.app"
echo "PASS read-only DMG with app signature, drag-to-install background and Applications link"
if [[ "$startup" == 1 ]]; then
    Scripts/probe-menu.sh "$contents/MacOS/LongRun"
fi
