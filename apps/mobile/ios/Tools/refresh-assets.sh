#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
assets=LongRun/Assets.xcassets
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc ../../../Sources/LongRun/LongRunMark.swift Tools/MakeIcon.swift -o "$tmp/icon"
"$tmp/icon" "$assets/AppIcon.appiconset/AppIcon.png"
cp ../../../Sources/LongRun/Assets/codex.png "$assets/Codex.imageset/codex.png"
cp ../../../website/assets/longrun-mark.svg "$assets/LongRunMark.imageset/longrun-mark.svg"
