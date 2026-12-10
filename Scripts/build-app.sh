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

# ---------------------------------------------------------------------------
# Signing: Developer ID / Apple Development identity + provisioning profile.
#
# Overrides (environment):
#   SIGN_IDENTITY        exact codesigning identity (use "-" for ad-hoc)
#   PROVISIONING_PROFILE path to a .provisionprofile to embed
#
# Auto-detection when the overrides are unset:
#   * Profile: $ROOT_DIR/Signing/Sangeet.provisionprofile, else the newest
#     *.provisionprofile in $ROOT_DIR/Signing/.
#   * Identity: the Veez Developer ID Application certificate when present;
#     for a development profile (one carrying ProvisionedDevices) the Apple
#     Development certificate for the profile's team is preferred instead;
#     otherwise any Apple Development certificate, else ad-hoc "-".
# ---------------------------------------------------------------------------

TEAM_ID_FALLBACK="T2SGYX37P4"
DEV_ID_IDENTITY="Developer ID Application: Veez Technologies PVT. LTD. ($TEAM_ID_FALLBACK)"

TMP_FILES=()
cleanup_tmp_files() {
    if [[ ${#TMP_FILES[@]} -gt 0 ]]; then
        rm -f "${TMP_FILES[@]}"
    fi
}
trap cleanup_tmp_files EXIT

# --- Locate the provisioning profile (if any) -------------------------------
PROFILE_PATH="${PROVISIONING_PROFILE:-}"
if [[ -z "$PROFILE_PATH" ]]; then
    if [[ -f "$ROOT_DIR/Signing/Sangeet.provisionprofile" ]]; then
        PROFILE_PATH="$ROOT_DIR/Signing/Sangeet.provisionprofile"
    elif [[ -d "$ROOT_DIR/Signing" ]]; then
        shopt -s nullglob
        PROFILE_CANDIDATES=("$ROOT_DIR"/Signing/*.provisionprofile)
        shopt -u nullglob
        if [[ ${#PROFILE_CANDIDATES[@]} -gt 0 ]]; then
            PROFILE_PATH="$(ls -t "${PROFILE_CANDIDATES[@]}" | head -n 1)"
        fi
    fi
fi
if [[ -n "$PROFILE_PATH" && ! -f "$PROFILE_PATH" ]]; then
    echo "Warning: provisioning profile not found at '$PROFILE_PATH'; continuing without one."
    PROFILE_PATH=""
fi

# --- Decode the profile: bundle ID, team ID, development-profile check -----
PROFILE_BUNDLE_ID=""
PROFILE_TEAM_ID=""
PROFILE_APP_IDENTIFIER=""
IS_DEV_PROFILE=0
DECODED_PROFILE_PLIST=""
if [[ -n "$PROFILE_PATH" ]]; then
    DECODED_PROFILE_PLIST="$(mktemp)"
    TMP_FILES+=("$DECODED_PROFILE_PLIST")
    if security cms -D -i "$PROFILE_PATH" > "$DECODED_PROFILE_PLIST" 2>/dev/null; then
        PROFILE_APP_IDENTIFIER="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" "$DECODED_PROFILE_PLIST" 2>/dev/null || true)"
        if [[ -z "$PROFILE_APP_IDENTIFIER" ]]; then
            PROFILE_APP_IDENTIFIER="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:application-identifier" "$DECODED_PROFILE_PLIST" 2>/dev/null || true)"
        fi
        PROFILE_TEAM_ID="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.developer.team-identifier" "$DECODED_PROFILE_PLIST" 2>/dev/null || true)"
        if /usr/libexec/PlistBuddy -c "Print :ProvisionedDevices" "$DECODED_PROFILE_PLIST" >/dev/null 2>&1; then
            IS_DEV_PROFILE=1
        fi

        # Strip the "<TEAM_ID>." prefix from the application identifier.
        if [[ -n "$PROFILE_TEAM_ID" && "$PROFILE_APP_IDENTIFIER" == "$PROFILE_TEAM_ID."* ]]; then
            PROFILE_BUNDLE_ID="${PROFILE_APP_IDENTIFIER#"$PROFILE_TEAM_ID".}"
        else
            PROFILE_BUNDLE_ID="$PROFILE_APP_IDENTIFIER"
        fi

        # A concrete (non-wildcard) bundle ID from the profile wins.
        if [[ -n "$PROFILE_BUNDLE_ID" && "$PROFILE_BUNDLE_ID" != *"*" ]]; then
            stamp_plist_string "CFBundleIdentifier" "$PROFILE_BUNDLE_ID" "$CONTENTS/Info.plist"
        fi
    else
        echo "Warning: could not decode provisioning profile '$PROFILE_PATH'; continuing without one."
        PROFILE_PATH=""
    fi
fi

# --- Resolve the signing identity -------------------------------------------
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
    IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"

    identity_containing() {
        printf '%s\n' "$IDENTITIES" | grep -F "$1" | head -n 1 | sed -E 's/.*"(.*)".*/\1/' || true
    }
    apple_development_for_team() {
        printf '%s\n' "$IDENTITIES" | grep -F "Apple Development" | grep -F "($1)" | head -n 1 | sed -E 's/.*"(.*)".*/\1/' || true
    }

    PROFILE_TEAM_OR_FALLBACK="${PROFILE_TEAM_ID:-$TEAM_ID_FALLBACK}"
    if [[ -n "$PROFILE_PATH" && "$IS_DEV_PROFILE" -eq 1 ]]; then
        # Development profile: prefer the Apple Development cert for its team.
        SIGN_IDENTITY="$(apple_development_for_team "$PROFILE_TEAM_OR_FALLBACK")"
        if [[ -z "$SIGN_IDENTITY" ]]; then
            SIGN_IDENTITY="$(identity_containing "$DEV_ID_IDENTITY")"
        fi
        if [[ -z "$SIGN_IDENTITY" ]]; then
            SIGN_IDENTITY="$(identity_containing "Apple Development")"
        fi
    else
        # No profile, or a non-development (e.g. Developer ID) profile:
        # prefer the Veez Developer ID Application certificate.
        SIGN_IDENTITY="$(identity_containing "$DEV_ID_IDENTITY")"
        if [[ -z "$SIGN_IDENTITY" && -n "$PROFILE_PATH" ]]; then
            SIGN_IDENTITY="$(apple_development_for_team "$PROFILE_TEAM_OR_FALLBACK")"
        fi
        if [[ -z "$SIGN_IDENTITY" && -z "$PROFILE_PATH" ]]; then
            SIGN_IDENTITY="$(identity_containing "Apple Development")"
        fi
    fi
    if [[ -z "$SIGN_IDENTITY" ]]; then
        SIGN_IDENTITY="-"
    fi
fi

# --- Sign (embedding the profile first when we have one) --------------------
EMBEDDED_PROFILE=""
if [[ -n "$PROFILE_PATH" ]]; then
    cp "$PROFILE_PATH" "$CONTENTS/embedded.provisionprofile"
    EMBEDDED_PROFILE="$PROFILE_PATH"

    MERGED_ENTITLEMENTS="$(mktemp)"
    TMP_FILES+=("$MERGED_ENTITLEMENTS")
    cp "$ROOT_DIR/Sangeet.entitlements" "$MERGED_ENTITLEMENTS"
    if [[ -n "$PROFILE_APP_IDENTIFIER" ]]; then
        stamp_plist_string "com.apple.application-identifier" "$PROFILE_APP_IDENTIFIER" "$MERGED_ENTITLEMENTS"
    fi
    if [[ -n "$PROFILE_TEAM_ID" ]]; then
        stamp_plist_string "com.apple.developer.team-identifier" "$PROFILE_TEAM_ID" "$MERGED_ENTITLEMENTS"
    fi

    if [[ "$SIGN_IDENTITY" == "-" ]]; then
        codesign --force --deep --sign - --entitlements "$MERGED_ENTITLEMENTS" "$APP_BUNDLE"
    elif ! codesign --force --deep --options runtime --timestamp --sign "$SIGN_IDENTITY" --entitlements "$MERGED_ENTITLEMENTS" "$APP_BUNDLE"; then
        echo "Warning: codesign with --timestamp failed (offline?); retrying without --timestamp."
        codesign --force --deep --options runtime --sign "$SIGN_IDENTITY" --entitlements "$MERGED_ENTITLEMENTS" "$APP_BUNDLE"
    fi
else
    if [[ "$SIGN_IDENTITY" == "-" ]]; then
        codesign --force --deep --sign - --entitlements "$ROOT_DIR/Sangeet.entitlements" "$APP_BUNDLE"
    else
        codesign --force --deep --options runtime --sign "$SIGN_IDENTITY" --entitlements "$ROOT_DIR/Sangeet.entitlements" "$APP_BUNDLE"
    fi
fi

DISPLAY_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$CONTENTS/Info.plist" 2>/dev/null || echo "unknown")"

echo "Built: $APP_BUNDLE"
if [[ -n "$MARKETING_VERSION" ]]; then
    echo "Version: $MARKETING_VERSION (build $BUILD_NUMBER)"
fi
echo "Signing identity: $SIGN_IDENTITY"
echo "Bundle ID: $DISPLAY_BUNDLE_ID"
if [[ -n "$EMBEDDED_PROFILE" ]]; then
    echo "Provisioning profile: embedded ($EMBEDDED_PROFILE)"
else
    echo "Provisioning profile: none (ShazamKit requires Signing/Sangeet.provisionprofile)"
fi
