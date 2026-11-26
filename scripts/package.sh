#!/bin/bash
set -euo pipefail

# Builds a release PersonalCoach.app (whisper.cpp bundled, test hooks compiled out) and zips it with the install
# guide, ready to copy to another Mac.
#
#   scripts/package.sh                         # signs with the local "PersonalCoach Local Signing" certificate
#   scripts/package.sh --sign "Developer ID Application: Name (TEAMID)"   # for notarized team distribution;
#                                              # then run scripts/sign-and-notarize.sh on the result
#
# Build Mac needs: Xcode command line tools, Homebrew whisper-cpp (brew install whisper-cpp).
# Output: build/PersonalCoach-<version>-arm64.zip

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
"$SCRIPT_DIR/build-app.sh" --release "$@"

APP="$PROJECT_DIR/build/PersonalCoach.app"
[ -x "$APP/Contents/Helpers/whisper-server" ] || echo "WARNING: whisper.cpp is not bundled; the package will use Apple speech only."

VERSION="$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$PROJECT_DIR/Info.plist")"
OUT="$PROJECT_DIR/build/PersonalCoach-$VERSION-arm64.zip"
STAGE="$(mktemp -d)/PersonalCoach"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/PersonalCoach.app"
cp "$PROJECT_DIR/docs/INSTALL.md" "$STAGE/INSTALL.md"
rm -f "$OUT"
ditto -c -k --sequesterRsrc --keepParent "$STAGE" "$OUT"
rm -rf "$(dirname "$STAGE")"

echo ""
echo "Package: $OUT ($(du -h "$OUT" | cut -f1))"
echo "SHA-256: $(shasum -a 256 "$OUT" | cut -d' ' -f1)"
codesign -dv "$APP" 2>&1 | grep -E "^Authority|^Signature" | head -2
