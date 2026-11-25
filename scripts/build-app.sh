#!/bin/bash
set -euo pipefail

# PersonalCoach - Build .app bundle script
# Usage: ./scripts/build-app.sh [--release] [--sign "Developer ID Application: Your Name"]

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
APP_NAME="PersonalCoach"
BUNDLE_ID="com.personalcoach.app"
BUILD_DIR="$PROJECT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"

# Parse arguments
BUILD_CONFIG="debug"
SIGN_IDENTITY=""
while [[ $# -gt 0 ]]; do
    case $1 in
        --release)
            BUILD_CONFIG="release"
            shift
            ;;
        --sign)
            SIGN_IDENTITY="$2"
            shift 2
            ;;
        *)
            echo "Unknown option: $1"
            echo "Usage: $0 [--release] [--sign \"Developer ID Application: Your Name\"]"
            exit 1
            ;;
    esac
done

echo "=== Building PersonalCoach.app ==="
echo "Configuration: $BUILD_CONFIG"

# Step 1: Build the Swift package
echo ""
echo "--- Step 1: Building Swift package ---"
cd "$PROJECT_DIR"
if [ "$BUILD_CONFIG" = "release" ]; then
    swift build -c release 2>&1
    BINARY_DIR="$PROJECT_DIR/.build/release"
else
    swift build 2>&1
    BINARY_DIR="$PROJECT_DIR/.build/arm64-apple-macosx/debug"
    # Fallback for different arch
    if [ ! -f "$BINARY_DIR/PersonalCoachApp" ]; then
        BINARY_DIR="$PROJECT_DIR/.build/debug"
    fi
fi

if [ ! -f "$BINARY_DIR/PersonalCoachApp" ]; then
    echo "ERROR: Binary not found at $BINARY_DIR/PersonalCoachApp"
    exit 1
fi

echo "Binary built at: $BINARY_DIR/PersonalCoachApp"

# Step 2: Create .app bundle structure
echo ""
echo "--- Step 2: Creating .app bundle ---"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

# Step 3: Copy binary
cp "$BINARY_DIR/PersonalCoachApp" "$APP_BUNDLE/Contents/MacOS/PersonalCoachApp"

# Step 4: Copy Info.plist
cp "$PROJECT_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

# Step 5: Copy entitlements (kept alongside for signing)
cp "$PROJECT_DIR/PersonalCoachApp.entitlements" "$BUILD_DIR/PersonalCoachApp.entitlements"

# Step 6: Copy app icon if it exists
if [ -f "$PROJECT_DIR/Resources/AppIcon.icns" ]; then
    cp "$PROJECT_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
    echo "App icon copied."
else
    echo "WARNING: No AppIcon.icns found at $PROJECT_DIR/Resources/AppIcon.icns"
fi

# Step 7: Create PkgInfo
echo -n "APPL????" > "$APP_BUNDLE/Contents/PkgInfo"

# Step 8: Code sign.
# macOS ties Screen Recording / Microphone permission to the signature. An unsigned (ad-hoc) build gets a new
# identity on every rebuild, so macOS asks for permission again each time. A stable certificate fixes that:
# without --sign, use the local self-signed "PersonalCoach Local Signing" certificate if it is in the keychain.
LOCAL_IDENTITY="PersonalCoach Local Signing"
if [ -z "$SIGN_IDENTITY" ] && security find-certificate -c "$LOCAL_IDENTITY" >/dev/null 2>&1; then
    SIGN_IDENTITY="$LOCAL_IDENTITY"
fi
if [ -z "$SIGN_IDENTITY" ]; then
    echo ""
    echo "WARNING: unsigned build. macOS will ask for Screen Recording and Microphone permission again after"
    echo "         every rebuild. Create a \"$LOCAL_IDENTITY\" code-signing certificate to stop this (see README)."
fi
if [ -n "$SIGN_IDENTITY" ]; then
    echo ""
    echo "--- Step 3: Code signing ---"
    codesign --deep --force --options runtime \
        --entitlements "$PROJECT_DIR/PersonalCoachApp.entitlements" \
        --sign "$SIGN_IDENTITY" \
        "$APP_BUNDLE"
    echo "Signed with: $SIGN_IDENTITY"

    # Verify
    codesign --verify --verbose "$APP_BUNDLE"
    echo "Signature verified."
fi

echo ""
echo "=== Build complete ==="
echo "App bundle: $APP_BUNDLE"
echo ""
echo "To run:  open $APP_BUNDLE"
echo "To distribute: zip -r $BUILD_DIR/$APP_NAME.zip $APP_BUNDLE"
if [ -z "$SIGN_IDENTITY" ]; then
    echo ""
    echo "NOTE: App is unsigned. To sign for distribution:"
    echo "  $0 --release --sign \"Developer ID Application: Your Name (TEAM_ID)\""
fi
