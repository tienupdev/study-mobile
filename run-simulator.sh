#!/usr/bin/env bash
# Build study-mobile for the iPhone 16 Pro Max simulator, boot it, install and launch the app.
# Usage: ./run-simulator.sh [--skip-build]
set -euo pipefail

XCODE_APP="/Volumes/SSD/Macintosh HD/Applications/Xcode.app"
DEVICE_NAME="iPhone 16 Pro Max"
SCHEME="study-mobile"
BUNDLE_ID="mac.mobile.patient"

SKIP_BUILD=0
for arg in "$@"; do
  case "$arg" in
    --skip-build) SKIP_BUILD=1 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT="$SCRIPT_DIR/study-mobile.xcodeproj"
BUILD_DIR="$SCRIPT_DIR/build"
APP_PATH="$BUILD_DIR/Build/Products/Debug-iphonesimulator/$SCHEME.app"

if [[ ! -d "$XCODE_APP" ]]; then
  echo "Xcode not found at: $XCODE_APP" >&2
  exit 1
fi
# Use this Xcode for xcodebuild, xcrun and the Simulator app, regardless of xcode-select.
export DEVELOPER_DIR="$XCODE_APP/Contents/Developer"

# Find the simulator UDID for the device name (first match, booted or not).
UDID="$(xcrun simctl list devices available \
  | grep -E "^[[:space:]]+$DEVICE_NAME \(" \
  | head -n 1 \
  | sed -E 's/.*\(([0-9A-Fa-f-]{36})\).*/\1/')"
if [[ -z "$UDID" ]]; then
  echo "No available simulator named '$DEVICE_NAME'. Install it in Xcode > Settings > Platforms." >&2
  exit 1
fi
echo "Simulator: $DEVICE_NAME ($UDID)"

# Open the Simulator app and boot the device, waiting until it is ready.
open -a "$DEVELOPER_DIR/Applications/Simulator.app"
xcrun simctl bootstatus "$UDID" -b >/dev/null

if [[ "$SKIP_BUILD" -eq 0 ]]; then
  echo "Building $SCHEME for $DEVICE_NAME..."
  xcodebuild \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -configuration Debug \
    -destination "platform=iOS Simulator,id=$UDID" \
    -derivedDataPath "$BUILD_DIR" \
    CODE_SIGNING_ALLOWED=NO \
    build
fi

if [[ ! -d "$APP_PATH" ]]; then
  echo "Built app not found at: $APP_PATH (run without --skip-build)" >&2
  exit 1
fi

echo "Installing $BUNDLE_ID..."
xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
xcrun simctl install "$UDID" "$APP_PATH"

echo "Launching $BUNDLE_ID..."
xcrun simctl launch "$UDID" "$BUNDLE_ID"
echo "Done."
