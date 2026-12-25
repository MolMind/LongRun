#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -eq 0 ]]; then
    exec Scripts/check-package.sh --startup
fi
if [[ $# -ne 1 ]]; then
    echo "Usage: Scripts/probe-menu.sh [LongRun-executable]" >&2
    exit 2
fi
main="$1"
startup_tmp="$(getconf DARWIN_USER_TEMP_DIR)"
scratch="$(mktemp -d "${startup_tmp%/}/LongRunStartup.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/Library/Application Support"
function run_isolated_menu() {
    env -i HOME="$scratch" CFFIXED_USER_HOME="$scratch" TMPDIR="$startup_tmp" LANG=en_US.UTF-8 \
        PATH=/usr/bin:/bin:/usr/sbin:/sbin "$@"
}
run_isolated_menu "$main" --check-startup
test -f "$scratch/Library/Application Support/LongRun/app.lock"
test ! -e "$scratch/Library/Application Support/LongRun/Profiles"
test ! -e "$scratch/.codex"
echo "PASS no automatic profile or Codex data created"
run_isolated_menu "$main" --check-restart prepare
ledger="$scratch/Library/Application Support/LongRun/guard.json"
test -f "$ledger"
if grep -qE 'private-fixture-title|请先核对工作区' "$ledger"; then
    echo 'Unexpected fixture content in journal' >&2
    exit 1
fi
run_isolated_menu "$main" --check-restart restore
test ! -e "$scratch/.codex"
test -z "$(find "$scratch" -name auth.json -print -quit)"

# Convert only our synthetic profile into the 0.1 storage layout.
upgrade="$scratch/legacy"
legacy="$upgrade/Library/Application Support/LongRun"
mkdir -p "$legacy"
chmod 700 "$legacy"
python3 - "$scratch/Library/Application Support/LongRun/workspace.json" "$legacy/profiles.json" <<'PY'
import json, os, sys
with open(sys.argv[1]) as stored:
    data = json.load(stored)
accounts = data["accounts"]
assert len(accounts) == 1 and accounts[0]["needsLogin"]
accounts[0]["inCollection"] = bool(accounts[0].pop("poolID"))
old = dict(accounts=accounts, group="历史任务", api="本机工具", secondWarningAccepted=True)
with os.fdopen(os.open(sys.argv[2], os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w") as out:
    json.dump(old, out, ensure_ascii=False)
PY
env -i HOME="$upgrade" CFFIXED_USER_HOME="$upgrade" TMPDIR="$startup_tmp" LANG=en_US.UTF-8 \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin "$main" --check-restart migrate
test "$(stat -f '%Lp' "$legacy/workspace.json")" = 600
test ! -e "$upgrade/.codex"
test ! -e "$legacy/Profiles"
