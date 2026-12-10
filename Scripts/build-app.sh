#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/Sangeet.app"
CONTENTS="$APP_BUNDLE/Contents"

# Source version.env (if present) so the bundle is stamped with the
# release marketing version / build number defined there.
MARKETING_VERSION=""
BUILD_NUMBER=""
if [[ -f "$ROOT_DIR/version.env" ]]; then
    # shellcheck disable=SC1091
    set -a
    # shellcheck disable=SC1090
    source "$ROOT_DIR/version.env"
    set +a
fi

# Stamp a plist string key cleanly: update it if it already exists,
# otherwise add it.
stamp_plist_string() {
    local key="$1" value="$2" plist="$3"
    if /usr/libexec/PlistBuddy -c "Print :$key" "$plist" >/dev/null 2>&1; then
        /usr/libexec/PlistBuddy -c "Set :$key $value" "$plist"
    else
        /usr/libexec/PlistBuddy -c "Add :$key string $value" "$plist"
    fi
}

echo "Building Sangeet ($CONFIG)..."
cd "$ROOT_DIR"
swift build -c "$CONFIG"

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
EXECUTABLE="$BIN_DIR/Sangeet"
RESOURCE_BUNDLE="$BIN_DIR/Sangeet_Sangeet.bundle"

rm -rf "$APP_BUNDLE"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"

cp "$EXECUTABLE" "$CONTENTS/MacOS/Sangeet"
cp "$ROOT_DIR/Info.plist" "$CONTENTS/Info.plist"
cp "$ROOT_DIR/Sources/Sangeet/Resources/Sangeet.sdef" "$CONTENTS/Resources/Sangeet.sdef"

if [[ -d "$RESOURCE_BUNDLE" ]]; then
    cp -R "$RESOURCE_BUNDLE" "$CONTENTS/Resources/"
fi

if [[ -f "$ROOT_DIR/Sources/Sangeet/Resources/AppIcon.icns" ]]; then
    cp "$ROOT_DIR/Sources/Sangeet/Resources/AppIcon.icns" "$CONTENTS/Resources/AppIcon.icns"
    stamp_plist_string "CFBundleIconFile" "AppIcon" "$CONTENTS/Info.plist"
fi

if [[ -n "$MARKETING_VERSION" ]]; then
    stamp_plist_string "CFBundleShortVersionString" "$MARKETING_VERSION" "$CONTENTS/Info.plist"
fi

if [[ -n "$BUILD_NUMBER" ]]; then
    stamp_plist_string "CFBundleVersion" "$BUILD_NUMBER" "$CONTENTS/Info.plist"
fi

echo "APPL????" > "$CONTENTS/PkgInfo"

codesign --force --deep --sign - --entitlements "$ROOT_DIR/Sangeet.entitlements" "$APP_BUNDLE"

echo "Built: $APP_BUNDLE"
if [[ -n "$MARKETING_VERSION" ]]; then
    echo "Version: $MARKETING_VERSION (build $BUILD_NUMBER)"
fi
