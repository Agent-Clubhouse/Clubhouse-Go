#!/usr/bin/env bash
# Archive Clubhouse Go for App Store Connect and, with --upload, send it to TestFlight.
#
#   scripts/testflight.sh                    # archive + export an .ipa to build/testflight/
#   scripts/testflight.sh --upload           # archive + upload to App Store Connect
#   scripts/testflight.sh --build <number>   # override the generated YYYYMMDDNN build number
#   scripts/testflight.sh --print-build-number  # validate and print the build number without archiving
#
# The build number uses YYYYMMDDNN (UTC date plus two-digit sequence 01-99) and must be strictly
# higher than the last uploaded build recorded below for the same MARKETING_VERSION.
# The marketing version comes from the project (MARKETING_VERSION). See docs/testflight.md.
set -euo pipefail

# Highest build number already uploaded to App Store Connect for each MARKETING_VERSION.
# Update the matching entry after every upload so the next build must be strictly higher.
last_uploaded_build() {
  case "$1" in
    2.0.0) echo "2026122301" ;; # v2.0.0-beta.7 (earlier 2.0.0 uploads include 2026122001)
    *) echo "0" ;;
  esac
}

# Return 0 if non-negative decimal integer $1 is strictly greater than $2.
# Compares normalized decimal strings so arbitrarily long inputs never overflow 64-bit shell math.
int_gt() {
  local a="${1#"${1%%[!0]*}"}"
  local b="${2#"${2%%[!0]*}"}"
  [ -z "$a" ] && a=0
  [ -z "$b" ] && b=0
  if [ "${#a}" -ne "${#b}" ]; then
    [ "${#a}" -gt "${#b}" ]
    return
  fi
  LC_ALL=C bash -c '[[ "$1" > "$2" ]]' _ "$a" "$b"
}

cd "$(git rev-parse --show-toplevel)"

UPLOAD=0
ALLOW_UNTAGGED=0
PRINT_BUILD_NUMBER=0
BUILD_OVERRIDE=""
HAS_BUILD_OVERRIDE=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --upload) UPLOAD=1 ;;
    --allow-untagged) ALLOW_UNTAGGED=1 ;;
    --print-build-number) PRINT_BUILD_NUMBER=1 ;;
    --build)
      if [ "$#" -lt 2 ]; then
        echo "Missing value for --build." >&2
        exit 2
      fi
      BUILD_OVERRIDE="$2"
      HAS_BUILD_OVERRIDE=1
      shift
      ;;
    --build=*)
      BUILD_OVERRIDE="${1#--build=}"
      HAS_BUILD_OVERRIDE=1
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

PROJECT=Annex/Annex.xcodeproj
SCHEME=ClubhouseGo
TEAM_ID=4Z8XC9T77W

if [ "$PRINT_BUILD_NUMBER" -eq 1 ] && [ "$UPLOAD" -eq 1 ]; then
  echo "Cannot combine --print-build-number with --upload." >&2
  exit 2
fi

if [ "$PRINT_BUILD_NUMBER" -ne 1 ]; then
  for env_var in TESTFLIGHT_VERSION TESTFLIGHT_DATE_UTC TESTFLIGHT_LAST_BUILD; do
    if [ -n "${!env_var+x}" ]; then
      echo "${env_var} is only allowed with --print-build-number." >&2
      exit 2
    fi
  done
fi

TAG=""
if [ "$PRINT_BUILD_NUMBER" -ne 1 ]; then
  if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "Commit or stash tracked changes first: the archive must match a commit." >&2
    exit 1
  fi

  TAG=$(git describe --tags --exact-match HEAD 2>/dev/null || true)
  if [ -z "$TAG" ] && [ "$ALLOW_UNTAGGED" -ne 1 ]; then
    echo "HEAD has no release tag (e.g. v2.0.0-beta.1). Tag it first, or pass --allow-untagged." >&2
    exit 1
  fi
fi

if [ -n "${TESTFLIGHT_VERSION:-}" ]; then
  VERSION="$TESTFLIGHT_VERSION"
else
  VERSION=$(xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release -showBuildSettings 2>/dev/null \
    | awk -F' = ' '/ MARKETING_VERSION = / { print $2; exit }')
fi
if [ -z "$VERSION" ]; then
  echo "Could not determine MARKETING_VERSION for ${SCHEME}." >&2
  exit 1
fi

LAST_BUILD=$(last_uploaded_build "$VERSION")
if [ -n "${TESTFLIGHT_LAST_BUILD:-}" ]; then
  if ! [[ "$TESTFLIGHT_LAST_BUILD" =~ ^(0|[1-9][0-9]*)$ ]]; then
    echo "Invalid TESTFLIGHT_LAST_BUILD '${TESTFLIGHT_LAST_BUILD}': must be 0 or a positive integer without leading zeros." >&2
    exit 2
  fi
  # Allow raising the floor in tests without letting an env var weaken the recorded floor.
  if int_gt "$TESTFLIGHT_LAST_BUILD" "$LAST_BUILD"; then
    LAST_BUILD="$TESTFLIGHT_LAST_BUILD"
  fi
fi

if [ "$HAS_BUILD_OVERRIDE" -eq 1 ]; then
  if ! [[ "$BUILD_OVERRIDE" =~ ^[1-9][0-9]*$ ]]; then
    echo "Invalid --build '${BUILD_OVERRIDE}': must be a positive integer (digits only, no leading zeros)." >&2
    exit 2
  fi
  BUILD="$BUILD_OVERRIDE"
else
  TODAY_UTC="${TESTFLIGHT_DATE_UTC:-$(date -u +%Y%m%d)}"
  if ! [[ "$TODAY_UTC" =~ ^[0-9]{8}$ ]]; then
    echo "Invalid UTC date '${TODAY_UTC}': expected YYYYMMDD." >&2
    exit 2
  fi
  if [ "${#LAST_BUILD}" -eq 10 ] && [ "${LAST_BUILD:0:8}" = "$TODAY_UTC" ]; then
    NEXT_SEQ=$((10#${LAST_BUILD:8:2} + 1))
    if [ "$NEXT_SEQ" -gt 99 ]; then
      echo "Build number overflow for ${VERSION} on ${TODAY_UTC}: last uploaded build is ${LAST_BUILD} (99 already used). Wait for the next UTC day or pass --build <number>." >&2
      exit 1
    fi
    printf -v BUILD '%s%02d' "$TODAY_UTC" "$NEXT_SEQ"
  else
    BUILD="${TODAY_UTC}01"
  fi
fi

if ! int_gt "$BUILD" "$LAST_BUILD"; then
  echo "Build number ${BUILD} is not strictly greater than the last uploaded build ${LAST_BUILD} for ${VERSION}. Check the UTC clock or pass --build <number>." >&2
  exit 1
fi

if [ "$PRINT_BUILD_NUMBER" -eq 1 ]; then
  echo "$BUILD"
  exit 0
fi

# Framebriar reports and telemetry carry the exact commit (Info.plist FramebriarBuildSHA). Without git
# it stays empty and the app sends no buildSha rather than a made-up one.
BUILD_SHA=$(git rev-parse HEAD 2>/dev/null || true)
OUT="build/testflight/${VERSION}-${BUILD}"
ARCHIVE="$OUT/ClubhouseGo.xcarchive"

echo "Clubhouse Go ${VERSION} (${BUILD}) from $(git rev-parse --short HEAD)${TAG:+ [$TAG]}"
rm -rf "$OUT" && mkdir -p "$OUT"

xcodebuild archive \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE" \
  -allowProvisioningUpdates \
  CURRENT_PROJECT_VERSION="$BUILD" \
  FRAMEBRIAR_BUILD_SHA="$BUILD_SHA" \
  -quiet

PLIST="$ARCHIVE/Products/Applications/ClubhouseGo.app/Info.plist"
echo "Archived $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST") ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")), buildSha $(/usr/libexec/PlistBuddy -c 'Print :FramebriarBuildSHA' "$PLIST")"

DESTINATION=export
[ "$UPLOAD" -eq 1 ] && DESTINATION=upload
cat > "$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>${DESTINATION}</string>
  <key>teamID</key><string>${TEAM_ID}</string>
  <key>signingStyle</key><string>automatic</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
EOF

xcodebuild -exportArchive \
  -archivePath "$ARCHIVE" \
  -exportOptionsPlist "$OUT/ExportOptions.plist" \
  -exportPath "$OUT/export" \
  -allowProvisioningUpdates

if [ "$UPLOAD" -eq 1 ]; then
  echo "Uploaded ${VERSION} (${BUILD}) to App Store Connect. It appears in TestFlight after processing."
  echo "Update last_uploaded_build in scripts/testflight.sh for ${VERSION} to ${BUILD}."
else
  echo "Exported to $OUT/export. Re-run with --upload to send it to App Store Connect."
fi
