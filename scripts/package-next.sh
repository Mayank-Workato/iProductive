#!/bin/bash
set -euo pipefail

# Builds the release bundle of the six-app PersonalCoach (scripts/bundle-next.sh --release) and zips it with its
# install guide and the model download script, ready to copy to another Mac:
#
#   PersonalCoach/
#     PersonalCoach.app      signed with the local "PersonalCoach Local Signing" certificate
#     INSTALL.md             docs/INSTALL-next.md
#     get-models.sh          downloads the models, each checked against a pinned SHA-256 (not in the zip: ~6.5 GB)
#
# Usage: scripts/package-next.sh [--skip-build]   (--skip-build zips build/next/PersonalCoach.app as it is)
# Output: build/PersonalCoach-<version>-arm64.zip and its SHA-256

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/next/PersonalCoach.app"
if [ "${1:-}" != "--skip-build" ]; then
    "$ROOT/scripts/bundle-next.sh" --release
fi
[ -d "$APP" ] || { echo "no bundle at $APP" >&2; exit 1; }

# The bundle must be whole and correctly signed before it is shared.
codesign --verify --deep --strict "$APP"
for need in Contents/MacOS/iShow Contents/MacOS/pc-python Contents/Helpers/iOSService.app \
            Contents/Helpers/whisper-server Contents/Helpers/llama/llama-server Contents/Resources/python \
            Contents/Resources/app/vendor/pysqlite3; do
    [ -e "$APP/$need" ] || { echo "bundle is missing $need" >&2; exit 1; }
done
[ -d "$APP/Contents/Resources/app/vendor/sherpa_onnx" ] \
    || echo "note: speaker separation is not in this bundle (scripts/vendor-speakers.sh); names come from captions only"
# Nothing personal may travel: no store, keys, spool, recordings, logs or secrets, and no tests or development
# files in the app code.
BAD="$( { find "$APP" -type f \( -name 'store.db*' -o -name 'keyring.json' -o -name '*.sealed' -o -name '*.aac' \
              -o -name '*.wav' -o -name '*.m4a' -o -name '*.log' -o -name '.env' -o -name '*.pem' -o -name '*.p12' \) ;
          find "$APP/Contents/Resources/app" \( -name 'tests' -o -name 'devstack.py' -o -name 'run_tests.py' \) ; } )"
if [ -n "$BAD" ]; then
    echo "bundle contains files that must not be shared:" >&2; echo "$BAD" >&2; exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")"
OUT="$ROOT/build/PersonalCoach-$VERSION-arm64.zip"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STAGE="$WORK/PersonalCoach"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/PersonalCoach.app"
cp "$ROOT/docs/INSTALL-next.md" "$STAGE/INSTALL.md"
install -m 0755 "$ROOT/scripts/get-models.sh" "$STAGE/get-models.sh"
rm -f "$OUT"
ditto -c -k --sequesterRsrc --keepParent "$STAGE" "$OUT"

# Check the zip as a recipient would get it: it unpacks, and the app inside still verifies.
ditto -x -k "$OUT" "$WORK/unpacked"
codesign --verify --deep --strict "$WORK/unpacked/PersonalCoach/PersonalCoach.app"
[ -x "$WORK/unpacked/PersonalCoach/get-models.sh" ] || { echo "get-models.sh lost its execute bit" >&2; exit 1; }

echo ""
echo "Package: $OUT ($(du -h "$OUT" | cut -f1))"
echo "SHA-256: $(shasum -a 256 "$OUT" | cut -d' ' -f1)"
codesign -dvv "$APP" 2>&1 | grep -E "^Authority=PersonalCoach|^Identifier"
