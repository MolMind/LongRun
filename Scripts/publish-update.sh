#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# == 1 ]] || { echo 'Usage: Scripts/publish-update.sh <minimum-build>' >&2; exit 2; }
build=$(plutil -extract CFBundleVersion raw Resources/Info.plist)
mode=--optional
if [[ "$1" == "$build" ]]; then mode=--force; fi
current=$(python3 Scripts/longrun-agent.py status | python3 -c 'import json,sys;print(json.load(sys.stdin)["current"]["build"])')
action=release
if [[ "$current" == "$build" ]]; then action=policy; fi
python3 Scripts/longrun-agent.py "$action" "$mode" --minimum-build "$1" --apply
