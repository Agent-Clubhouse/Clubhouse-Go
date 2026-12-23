#!/bin/bash
S=$(cd "$(dirname "$0")/.." && pwd)
# Desktop build, run inside the Go pkg slot. Drops inherited CLUBHOUSE_* so nothing reaches the user's desktop.
set -euo pipefail
for k in $(compgen -e | grep '^CLUBHOUSE_' || true); do unset "$k"; done
cd $S/desktop
free=$(df -g /System/Volumes/Data | awk 'END{print $4}'); [ "$free" -ge 28 ] || { echo "LOW DISK $free"; exit 9; }
npm ci --no-audit --no-fund > $S/logs/desktop-npm.log 2>&1
npx electron-forge package > $S/logs/desktop-build.log 2>&1
git rev-parse HEAD > .webpack/.e2e-live-sha
rm -rf out   # the packaged app; the fixture launches the unpackaged .webpack bundle
echo "DESKTOP BUILD OK"; du -sh $S/desktop; df -g /System/Volumes/Data | tail -1
