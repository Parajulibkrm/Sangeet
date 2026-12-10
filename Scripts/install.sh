#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_BUNDLE="$ROOT_DIR/build/Sangeet.app"
INSTALLED_APP="/Applications/Sangeet.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

MARKETING_VERSION=""
BUILD_NUMBER=""
if [[ -f "$ROOT_DIR/version.env" ]]; then
    # shellcheck disable=SC1091
    set -a
    # shellcheck disable=SC1090
    source "$ROOT_DIR/version.env"
    set +a
fi

echo "Building Sangeet (release)..."
"$ROOT_DIR/Scripts/build-app.sh" release

# Cleanly quit any running Sangeet (or legacy Songeet) instance so the
# bundle can be replaced underneath it.
for app_name in Sangeet Songeet; do
    if pgrep -x "$app_name" >/dev/null 2>&1; then
        osascript -e "tell application \"$app_name\" to quit" >/dev/null 2>&1 || true
        for _ in {1..20}; do
            pgrep -x "$app_name" >/dev/null 2>&1 || break
            sleep 0.25
        done
    fi
done

echo "Installing Sangeet to /Applications..."
rm -rf "$INSTALLED_APP"
ditto "$APP_BUNDLE" "$INSTALLED_APP"

# A locally built app shouldn't carry a quarantine flag.
xattr -dr com.apple.quarantine "$INSTALLED_APP" >/dev/null 2>&1 || true

# Refresh LaunchServices registration so Spotlight, the Dock icon,
# AppleScript, and the sangeet:// URL scheme pick the app up immediately.
"$LSREGISTER" -f "$INSTALLED_APP"

VERSION_LABEL="${MARKETING_VERSION:-unknown}"
if [[ -n "$BUILD_NUMBER" ]]; then
    echo "Installed Sangeet $VERSION_LABEL (build $BUILD_NUMBER) to $INSTALLED_APP"
else
    echo "Installed Sangeet $VERSION_LABEL to $INSTALLED_APP"
fi
