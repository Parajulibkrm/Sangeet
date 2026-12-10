#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/Songeet.app"
CONTENTS="$APP_BUNDLE/Contents"

echo "Building Songeet ($CONFIG)..."
cd "$ROOT_DIR"
swift build -c "$CONFIG"

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
EXECUTABLE="$BIN_DIR/Songeet"
RESOURCE_BUNDLE="$BIN_DIR/Songeet_Songeet.bundle"

rm -rf "$APP_BUNDLE"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"

cp "$EXECUTABLE" "$CONTENTS/MacOS/Songeet"
cp "$ROOT_DIR/Info.plist" "$CONTENTS/Info.plist"
cp "$ROOT_DIR/Sources/Songeet/Resources/Songeet.sdef" "$CONTENTS/Resources/Songeet.sdef"

if [[ -d "$RESOURCE_BUNDLE" ]]; then
    cp -R "$RESOURCE_BUNDLE" "$CONTENTS/Resources/"
fi

if [[ -f "$ROOT_DIR/Sources/Songeet/Resources/AppIcon.icns" ]]; then
    cp "$ROOT_DIR/Sources/Songeet/Resources/AppIcon.icns" "$CONTENTS/Resources/AppIcon.icns"
    /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$CONTENTS/Info.plist" 2>/dev/null || true
fi

echo "APPL????" > "$CONTENTS/PkgInfo"

codesign --force --deep --sign - --entitlements "$ROOT_DIR/Songeet.entitlements" "$APP_BUNDLE"

echo "Built: $APP_BUNDLE"
