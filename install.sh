#!/bin/bash
# Installs WinSearch.app into /Applications and restarts it.
# With the "WinSearch Local" signing identity, Accessibility permission
# survives reinstalls — no re-granting needed.
set -euo pipefail
cd "$(dirname "$0")"

if [ ! -d WinSearch.app ]; then
    echo "error: WinSearch.app not found — run ./build.sh first" >&2
    exit 1
fi

killall WinSearch 2>/dev/null || true
rm -rf /Applications/WinSearch.app
ditto WinSearch.app /Applications/WinSearch.app
open /Applications/WinSearch.app
sleep 1
if pgrep -x WinSearch > /dev/null; then
    echo "WinSearch is running"
else
    echo "warning: WinSearch did not start" >&2
    exit 1
fi
