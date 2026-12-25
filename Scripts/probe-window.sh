#!/bin/bash
# Compare only process names and filesystem metadata. No session or credential file reads.
set -euo pipefail
cd "$(dirname "$0")/.."
function daily_processes() {
    ps -axo pid=,lstart=,comm= | awk '/\/ChatGPT.app\/Contents\/MacOS\/ChatGPT$/ || /\/Codex.app\/Contents\/MacOS\/Codex$/ {print $1, $2, $3, $4, $5, $6}'
}
function require_idle_desktop() {
    # A second instance can activate itself despite NSWorkspace's hides/activates flags.
    # Never close, reconfigure or refocus a desktop that was already running.
    local snapshot
    snapshot="$(daily_processes)" || {
        echo "INCONCLUSIVE cannot check existing desktop processes" >&2
        exit 1
    }
    if [[ -n "$snapshot" ]]; then
        echo "SKIP desktop probe: an existing Codex window could lose focus" >&2
        exit 77
    fi
}
function daily_metadata() {
    for file in "$HOME/.codex/config.toml" "$HOME/Library/Application Support/Codex"; do
        if [[ -e "$file" ]]; then stat -f '%p %u %i %m' "$file"; fi
    done
}
require_idle_desktop
if [[ $# -eq 0 ]]; then
    swift build --product LongRunHost
    host="$(swift build --show-bin-path)/LongRunHost"
else
    host="$1"
fi
before_metadata="$(daily_metadata)"
require_idle_desktop
"$host" --probe
after_processes="$(daily_processes)"
if [[ -n "$after_processes" ]]; then
    echo "INCONCLUSIVE desktop process list changed during probe" >&2
    exit 1
fi
after_metadata="$(daily_metadata)"
if [[ "$after_metadata" != "$before_metadata" ]]; then
    echo "INCONCLUSIVE configuration metadata changed during probe" >&2
    exit 1
fi
echo "PASS same desktop process list and metadata during this probe"
