#!/bin/zsh

set -euo pipefail

: "${RIDETALK_TEAM_ID:?Set RIDETALK_TEAM_ID to your Apple Developer Team ID}"
: "${RIDETALK_BUNDLE_ID:?Set RIDETALK_BUNDLE_ID to your registered Bundle ID}"
: "${RIDETALK_BUILD_NUMBER:?Set RIDETALK_BUILD_NUMBER to a new integer build number}"

SCRIPT_DIRECTORY="${0:A:h}"
PROJECT_ROOT="${SCRIPT_DIRECTORY:h}"
OUTPUT_DIRECTORY="${PROJECT_ROOT}/build/TestFlight"
ARCHIVE_PATH="${OUTPUT_DIRECTORY}/RideTalk.xcarchive"

mkdir -p "${OUTPUT_DIRECTORY}"

xcodebuild archive \
    -project "${PROJECT_ROOT}/RideTalk.xcodeproj" \
    -scheme RideTalk \
    -configuration Release \
    -destination "generic/platform=iOS" \
    -archivePath "${ARCHIVE_PATH}" \
    DEVELOPMENT_TEAM="${RIDETALK_TEAM_ID}" \
    PRODUCT_BUNDLE_IDENTIFIER="${RIDETALK_BUNDLE_ID}" \
    CURRENT_PROJECT_VERSION="${RIDETALK_BUILD_NUMBER}" \
    -allowProvisioningUpdates

xcodebuild -exportArchive \
    -archivePath "${ARCHIVE_PATH}" \
    -exportPath "${OUTPUT_DIRECTORY}/Export" \
    -exportOptionsPlist "${PROJECT_ROOT}/TestFlight/ExportOptions.plist" \
    -allowProvisioningUpdates
