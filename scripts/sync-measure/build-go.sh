#!/bin/bash
S=$(cd "$(dirname "$0")/.." && pwd)
# build-go.sh <ref> <label> : builds Clubhouse Go at <ref> with the measurement hook into apps/<label>.app
set -euo pipefail
REF=$1; LABEL=$2
free=$(df -g /System/Volumes/Data | awk 'END{print $4}'); [ "$free" -ge 28 ] || { echo "LOW DISK $free"; exit 9; }
git -C $S/go-src checkout -q --force --detach "$REF"
python3 $S/harness/apply-hook.py $S/go-src
# Optimized like a shipping build, but with DEBUG defined so the hook compiles; ad-hoc signed so the Keychain works.
xcodebuild build -project $S/go-src/Annex/Annex.xcodeproj -scheme ClubhouseGo -configuration Debug \
  -destination "platform=iOS Simulator,id=$(cat $S/sim.udid)" -derivedDataPath $S/dd -clonedSourcePackagesDirPath $S/spm \
  -jobs "${GO_XCODE_JOBS:-2}" SWIFT_OPTIMIZATION_LEVEL=-O COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGN_IDENTITY=- \
  ASSETCATALOG_COMPILER_SKIP_MIGRATION_CHECK=YES > $S/logs/build-$LABEL.log 2>&1 || { grep -E 'error:|BUILD FAILED' $S/logs/build-$LABEL.log | head -30; exit 1; }
mkdir -p $S/apps; rm -rf $S/apps/$LABEL.app
app=$(find $S/dd/Build/Products/Debug-iphonesimulator -maxdepth 1 -name '*.app' ! -name '*Runner*' | head -1)
cp -cR "$app" $S/apps/$LABEL.app; git -C $S/go-src rev-parse HEAD > $S/apps/$LABEL.sha
echo "GO BUILD OK $LABEL $(cat $S/apps/$LABEL.sha)"; du -sh $S/dd $S/apps/$LABEL.app; df -g /System/Volumes/Data | tail -1
