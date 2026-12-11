#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

MARKETING_VERSION=""
BUILD_NUMBER=""
if [[ -f "$ROOT_DIR/version.env" ]]; then
    # shellcheck disable=SC1091
    set -a
    # shellcheck disable=SC1090
    source "$ROOT_DIR/version.env"
    set +a
fi
MARKETING_VERSION="${MARKETING_VERSION:-0.2.0}"

echo "Building Sangeet (release) for DMG..."
"$ROOT_DIR/Scripts/build-app.sh" release

STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sangeet-dmg.XXXXXX")"
trap 'rm -rf "$STAGING_DIR"' EXIT

# Clean staging area: just the app and an Applications shortcut.
ditto "$ROOT_DIR/build/Sangeet.app" "$STAGING_DIR/Sangeet.app"
ln -s /Applications "$STAGING_DIR/Applications"

DIST_DIR="$ROOT_DIR/dist"
mkdir -p "$DIST_DIR"
DMG_PATH="$DIST_DIR/Sangeet-${MARKETING_VERSION}.dmg"

echo "Creating $DMG_PATH..."
hdiutil create -volname "Sangeet" -srcfolder "$STAGING_DIR" -ov -format UDZO "$DMG_PATH"

# Notarize + staple so Gatekeeper opens downloaded copies without a malware warning.
# Uses the notarytool keychain profile in $NOTARY_PROFILE (default "notary");
# skipped for ad-hoc builds or when SKIP_NOTARIZE=1.
NOTARY_PROFILE="${NOTARY_PROFILE:-notary}"
if [[ "${SIGN_IDENTITY:-}" == "-" || "${SKIP_NOTARIZE:-0}" == "1" ]]; then
    echo "Skipping notarization (ad-hoc signature or SKIP_NOTARIZE=1)."
else
    echo "Notarizing $DMG_PATH with keychain profile '$NOTARY_PROFILE'..."
    xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG_PATH"
    spctl -a -vvv -t exec "$ROOT_DIR/build/Sangeet.app"
fi

DMG_SIZE_BYTES="$(stat -f %z "$DMG_PATH")"
DMG_SIZE_HUMAN="$(du -h "$DMG_PATH" | cut -f1)"
DMG_SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"

echo "Created: $DMG_PATH"
echo "Size: $DMG_SIZE_HUMAN ($DMG_SIZE_BYTES bytes)"
echo "SHA-256: $DMG_SHA256"

if [[ "${1:-}" == "--update-cask" ]]; then
    "$ROOT_DIR/Scripts/update-cask.sh" "$MARKETING_VERSION" "$DMG_SHA256"
fi
