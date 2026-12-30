#!/bin/bash
# No automatic login. The optional official-host tests use empty temporary profiles.
set -euo pipefail
cd "$(dirname "$0")/.."
version="$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)"
configuration="debug"
probe=0
export_panels=0
for option in "$@"; do
    case "$option" in
        --release) configuration="release" ;;
        --codex) probe=1 ;;
        --export-panels) export_panels=1 ;;
        *) echo "Usage: Scripts/verify.sh [--release] [--codex] [--export-panels]" >&2; exit 2 ;;
    esac
done
# Even --codex must never inherit the separately authorized real-model test settings.
unset LONGRUN_TEST_CODEX LONGRUN_STRESS_CODEX LONGRUN_LIVE_REMOTE LONGRUN_ISOLATED_LOGIN
if [[ "$probe" == 1 ]]; then
    export LONGRUN_TEST_CODEX=1 LONGRUN_STRESS_CODEX=1
fi
scratch="$(mktemp -d "${TMPDIR%/}/LongRunVerification.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
python3 Scripts/tabler.py --check
plutil -lint Resources/Info.plist
swift test -c "$configuration"
if [[ "$configuration" == release ]]; then
    Scripts/package.sh
    Scripts/check-package.sh --startup
else
    swift build
fi
bin="$(swift build -c "$configuration" --show-bin-path)"
main="$bin/LongRun"
helper="$bin/LongRunHost"
if [[ "$configuration" == debug ]]; then
    Scripts/probe-menu.sh "$main"
fi
mkdir -p "$scratch/home/Library/Application Support"
function run_preview_check() {
    env -i HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home" TMPDIR="$TMPDIR" LANG=en_US.UTF-8 \
        LONGRUN_SKIN_FIXTURES="$PWD/services/relay/skins" PATH=/usr/bin:/bin:/usr/sbin:/sbin "$main" "$@"
}
run_preview_check --self-check
if ! run_preview_check --render "$scratch/render" > "$scratch/frame-sizes.txt"; then
    tail -4 "$scratch/frame-sizes.txt" >&2
    exit 1
fi
count="$(find "$scratch/render" -name '*.png' | wc -l | tr -d ' ')"
test "$count" -ge 160
for scene in empty overview accounts groups members login compactLogin stopGuard accountActions poolActions \
    accountTip poolTip menu-pinned menu-tip menu-compact menu-long compactScenarios compactActions filterOptions settings compactSettings \
    webCredentials compactWebCredentials keyImport tokenImport mixedAccounts quotaRefresh compactKey createTask createForAccount emptyTask createAPI addMember \
    move choose waterfall waiting ringTip compactRings ringLimits apiOnly menu menu-empty compact groupScope attention boardList quotaDetail apiBoard boardStale poolFilter \
    filteredTasks compactBoard compactOverview compactWelcome boardNoPools taskSearch hoverTip dragPool dragAccount compactPool guardActive movedMembers compactMemberList statistics compactStatistics emptyStatistics \
    incidentList compactEventList compactIncidentLast emptyEventList crows compactCrows \
    meadow compactMeadow daisy compactDaisy \
    iMiss compactIMiss \
    kon compactKon makima compactMakima blossom compactBlossom \
    skins compactSkins dragonDetail compactDragonDetail smash compactSmash eclipse compactEclipse eyes compactEyes limitless compactLimitless; do
    for mode in light dark; do
        file="$scratch/render/$scene-$mode.png"
        test -s "$file"
        if [[ "$export_panels" == 1 ]]; then
            mkdir -p ".build/verification/client-$version"
            cp "$file" ".build/verification/client-$version/"
        fi
    done
done
echo "PASS $count native client and menu renders within width and height limits"
desktop_note=""
if [[ "$probe" == 1 ]]; then
    Scripts/probe-window.sh "$helper" || {
        result=$?
        if [[ "$result" != 77 ]]; then exit "$result"; fi
        desktop_note=" (desktop probe skipped)"
    }
fi
echo "PASS LongRun $configuration verification$desktop_note"
