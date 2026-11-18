#!/bin/bash
set -euo pipefail

# PersonalCoach - Code Sign and Notarize for Distribution
#
# Prerequisites:
#   1. Apple Developer Account ($99/year) - https://developer.apple.com
#   2. Developer ID Application certificate installed in Keychain
#   3. App-specific password for notarization - https://appleid.apple.com
#
# Usage:
#   ./scripts/sign-and-notarize.sh \
#     --sign "Developer ID Application: Your Name (TEAM_ID)" \
#     --apple-id "you@email.com" \
#     --team-id "YOUR_TEAM_ID" \
#     --password "app-specific-password"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
BUILD_DIR="$PROJECT_DIR/build"
APP_BUNDLE="$BUILD_DIR/PersonalCoach.app"
ZIP_PATH="$BUILD_DIR/PersonalCoach.zip"
DMG_PATH="$BUILD_DIR/PersonalCoach.dmg"

SIGN_IDENTITY=""
APPLE_ID=""
TEAM_ID=""
APP_PASSWORD=""

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --sign)       SIGN_IDENTITY="$2"; shift 2 ;;
        --apple-id)   APPLE_ID="$2"; shift 2 ;;
        --team-id)    TEAM_ID="$2"; shift 2 ;;
        --password)   APP_PASSWORD="$2"; shift 2 ;;
        --help|-h)
            echo "Usage: $0 --sign IDENTITY --apple-id EMAIL --team-id TEAM --password PASS"
            echo ""
            echo "Options:"
            echo "  --sign       Developer ID Application signing identity"
            echo "  --apple-id   Apple ID email for notarization"
            echo "  --team-id    Apple Developer Team ID"
            echo "  --password   App-specific password (from appleid.apple.com)"
            echo ""
            echo "Setup steps:"
            echo "  1. Enroll at https://developer.apple.com ($99/year)"
            echo "  2. Create a Developer ID Application certificate in Keychain Access"
            echo "  3. Create an app-specific password at https://appleid.apple.com"
            echo "  4. Find your Team ID at https://developer.apple.com/account#MembershipDetailsCard"
            exit 0
            ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done

# Validate
if [ -z "$SIGN_IDENTITY" ]; then
    echo "ERROR: --sign is required"
    echo "Run: $0 --help"
    exit 1
fi

if [ ! -d "$APP_BUNDLE" ]; then
    echo "App bundle not found. Building first..."
    "$SCRIPT_DIR/build-app.sh" --release
fi

echo "=== Code Signing and Notarization ==="

# Step 1: Sign
echo ""
echo "--- Step 1: Code signing ---"
codesign --deep --force --options runtime \
    --entitlements "$PROJECT_DIR/PersonalCoachApp.entitlements" \
    --sign "$SIGN_IDENTITY" \
    "$APP_BUNDLE"

echo "Signed successfully."
codesign --verify --verbose "$APP_BUNDLE"

# Step 2: Create ZIP for notarization
echo ""
echo "--- Step 2: Creating ZIP ---"
rm -f "$ZIP_PATH"
ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"
echo "ZIP created: $ZIP_PATH"

# Step 3: Notarize (if credentials provided)
if [ -n "$APPLE_ID" ] && [ -n "$TEAM_ID" ] && [ -n "$APP_PASSWORD" ]; then
    echo ""
    echo "--- Step 3: Submitting for notarization ---"
    xcrun notarytool submit "$ZIP_PATH" \
        --apple-id "$APPLE_ID" \
        --team-id "$TEAM_ID" \
        --password "$APP_PASSWORD" \
        --wait

    echo ""
    echo "--- Step 4: Stapling notarization ticket ---"
    xcrun stapler staple "$APP_BUNDLE"
    echo "Notarization ticket stapled."

    # Recreate ZIP with stapled ticket
    rm -f "$ZIP_PATH"
    ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"

    echo ""
    echo "--- Step 5: Creating DMG ---"
    rm -f "$DMG_PATH"
    hdiutil create -volname "PersonalCoach" \
        -srcfolder "$APP_BUNDLE" \
        -ov -format UDZO \
        "$DMG_PATH"
    xcrun stapler staple "$DMG_PATH"
    echo "DMG created: $DMG_PATH"
else
    echo ""
    echo "Skipping notarization (no credentials provided)."
    echo "To notarize, provide --apple-id, --team-id, and --password"
fi

echo ""
echo "=== Done ==="
echo ""
echo "Distributable files:"
echo "  ZIP: $ZIP_PATH"
[ -f "$DMG_PATH" ] && echo "  DMG: $DMG_PATH"
echo ""
echo "Your friend can:"
echo "  1. Download the ZIP/DMG"
echo "  2. Drag PersonalCoach.app to /Applications"
echo "  3. Double-click to launch"
echo "  4. Grant Screen Recording + Microphone permissions when prompted"
