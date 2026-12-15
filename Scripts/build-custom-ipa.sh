#!/bin/bash
# Build an unsigned arm64 iOS WebDriverAgentRunner .ipa with:
#   - POST /wda/media/save support (PHPhotoLibrary)
#   - NSPhotoLibraryAddUsageDescription / UIFileSharingEnabled in Runner.app/Info.plist
#   - Optional custom CFBundleDisplayName via --display-name

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DISPLAY_NAME="${WDA_DISPLAY_NAME:-}"
OUTPUT_PATH="${ROOT_DIR}/dist/WebDriverAgentRunner-custom-unsigned.ipa"
DERIVED_DATA="${ROOT_DIR}/wdaBuild-custom"

while [ $# -gt 0 ]; do
    case "$1" in
        --display-name)
            DISPLAY_NAME="${2:?--display-name requires a value}"
            shift 2
            ;;
        --output)
            OUTPUT_PATH="${2:?--output requires a value}"
            shift 2
            ;;
        -h|--help)
            echo "Usage: $0 [--display-name \"My App\"] [--output path/to/output.ipa]"
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 1
            ;;
    esac
done

case "$OUTPUT_PATH" in
    /*) ;;
    *) OUTPUT_PATH="${ROOT_DIR}/${OUTPUT_PATH}" ;;
esac

mkdir -p "$(dirname "$OUTPUT_PATH")"

echo "==> Building WebDriverAgentRunner (generic/platform=iOS, arm64, unsigned)..."
xcodebuild clean build-for-testing \
    -project "${ROOT_DIR}/WebDriverAgent.xcodeproj" \
    -scheme WebDriverAgentRunner \
    -destination "generic/platform=iOS" \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGNING_ALLOWED=NO \
    ARCHS=arm64

BUILT_APP="${DERIVED_DATA}/Build/Products/Debug-iphoneos/WebDriverAgentRunner-Runner.app"
if [ ! -d "$BUILT_APP" ]; then
    echo "error: built app not found at $BUILT_APP" >&2
    exit 1
fi

STAGE_DIR=$(mktemp -d)
trap 'rm -rf "$STAGE_DIR"' EXIT
mkdir -p "${STAGE_DIR}/Payload"
cp -R "$BUILT_APP" "${STAGE_DIR}/Payload/WebDriverAgentRunner-Runner.app"

RUNNER_STAGE="${STAGE_DIR}/Payload/WebDriverAgentRunner-Runner.app"
# Keep device-side developer support XCTest frameworks clean (same as Scripts/ci/build-real.sh)
rm -rf "${RUNNER_STAGE}/Frameworks"
rm -rf "${RUNNER_STAGE}/_CodeSignature"

RUNNER_APP="$RUNNER_STAGE" WDA_DISPLAY_NAME="$DISPLAY_NAME" "${SCRIPT_DIR}/patch-runner-plist.sh"
xattr -cr "$RUNNER_STAGE"

rm -f "$OUTPUT_PATH"
(cd "$STAGE_DIR" && zip -qr "$OUTPUT_PATH" Payload)

echo "==> Built custom unsigned IPA: $OUTPUT_PATH"
echo "==> Patched Info.plist summary:"
/usr/libexec/PlistBuddy -c "Print :CFBundleDisplayName" "${RUNNER_STAGE}/Info.plist" 2>/dev/null || echo "(CFBundleDisplayName unchanged)"
/usr/libexec/PlistBuddy -c "Print :UIFileSharingEnabled" "${RUNNER_STAGE}/Info.plist"
/usr/libexec/PlistBuddy -c "Print :NSPhotoLibraryAddUsageDescription" "${RUNNER_STAGE}/Info.plist"
