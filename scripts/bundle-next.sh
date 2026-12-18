#!/bin/bash
set -euo pipefail

# Builds the six-app PersonalCoach bundle at build/next/PersonalCoach.app:
#
#   Contents/MacOS/iShow                      the home app (main executable)
#   Contents/MacOS/pc-python                  starts a Python app: pc-python <app>
#   Contents/Helpers/iOSService.app           every macOS call; holds every permission
#   Contents/Helpers/whisper-server           Whisper (iParse runs it)
#   Contents/Helpers/llama/llama-server       the local model runner (iBrain runs it; models stay in
#                                             ~/Library/Application Support/PersonalCoach/models)
#   Contents/Resources/python/                CPython runtime (no Homebrew needed)
#   Contents/Resources/app/                   istore, icapture, iparse, ibrain, iconnect + vendor
#                                             (vendor/sherpa_onnx: speaker separation, when
#                                             scripts/vendor-speakers.sh has installed it)
#   Contents/Library/LaunchAgents/*.plist     one agent per service, registered by iShow
#
# Usage: scripts/bundle-next.sh [--release]
# Needs: .vendor/python-runtime (python-build-standalone) and python/vendor (see docs/PLAN.md).

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$SCRIPT_DIR")"
PKG="$ROOT/packaging"
OUT="$ROOT/build/next"
APP="$OUT/PersonalCoach.app"
C="$APP/Contents"
RUNTIME="$ROOT/.vendor/python-runtime/extracted/python"
IDENTITY="PersonalCoach Local Signing"
CONFIG=debug
[ "${1:-}" = "--release" ] && CONFIG=release

[ -x "$RUNTIME/bin/python3.14" ] || { echo "missing Python runtime at $RUNTIME"; exit 1; }
[ -d "$ROOT/python/vendor/pysqlite3" ] || { echo "missing python/vendor (encrypted SQLite build)"; exit 1; }
security find-certificate -c "$IDENTITY" >/dev/null 2>&1 || {
    echo "missing \"$IDENTITY\" certificate; not signing ad hoc (that resets macOS permissions)"; exit 1; }

echo "--- Swift build ($CONFIG)"
cd "$ROOT"
swift build -c "$CONFIG" --product iShow >/dev/null
swift build -c "$CONFIG" --product iOSService >/dev/null
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

echo "--- Layout"
rm -rf "$APP"
mkdir -p "$C/MacOS" "$C/Resources" "$C/Helpers" "$C/Library/LaunchAgents"
cp "$BIN/iShow" "$C/MacOS/iShow"
cp "$PKG/iShow-Info.plist" "$C/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$C/Resources/AppIcon.icns"
printf 'APPL????' > "$C/PkgInfo"

H="$C/Helpers/iOSService.app/Contents"
mkdir -p "$H/MacOS" "$H/Resources"
cp "$BIN/iOSService" "$H/MacOS/iOSService"
cp "$PKG/iOSService-Info.plist" "$H/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$H/Resources/AppIcon.icns"
printf 'APPL????' > "$H/PkgInfo"

clang -O2 -Wall -Werror -mmacosx-version-min=14.0 -o "$C/MacOS/pc-python" "$PKG/pc-python.c"

echo "--- Whisper helper (iParse runs it)"
# bundle-whisper.sh rebuilds Helpers/ and Frameworks/ from Homebrew's whisper-cpp (a build-time need only), so
# it runs on a staging bundle and its output is copied in beside iOSService.app.
STAGE="$ROOT/build/next/whisper-stage.app"
rm -rf "$STAGE"
mkdir -p "$STAGE/Contents"
"$ROOT/scripts/bundle-whisper.sh" "$STAGE" >/dev/null
mkdir -p "$C/Frameworks" "$C/Resources/licenses"
cp "$STAGE/Contents/Helpers/whisper-server" "$STAGE/Contents/Helpers/"libggml-*.so "$C/Helpers/"
cp "$STAGE/Contents/Frameworks/"*.dylib "$C/Frameworks/"
cp "$STAGE/Contents/Resources/licenses/"* "$C/Resources/licenses/"
rm -rf "$STAGE"

echo "--- Model runner (iBrain runs it)"
LLAMA="$ROOT/.vendor/llama.cpp/runtime"
[ -x "$LLAMA/llama-server" ] || { echo "missing $LLAMA/llama-server (scripts/vendor-llama.sh)"; exit 1; }
mkdir -p "$C/Helpers/llama"
cp "$LLAMA/llama-server" "$LLAMA/"*.dylib "$C/Helpers/llama/"
cp "$LLAMA/LICENSE" "$C/Resources/licenses/llama.cpp-LICENSE"

echo "--- Python runtime"
PYR="$C/Resources/python"
mkdir -p "$PYR/bin" "$PYR/lib"
cp "$RUNTIME/bin/python3.14" "$PYR/bin/python3.14"
ln -s python3.14 "$PYR/bin/python3"
# Standard library without the GUI toolkit, IDLE, pip and the build config.
rsync -a --delete \
    --exclude 'idlelib' --exclude 'tkinter' --exclude 'turtledemo' --exclude 'turtle.py' \
    --exclude 'ensurepip' --exclude 'site-packages/pip*' --exclude 'config-3.14-darwin' \
    --exclude 'lib-dynload/_tkinter.*' --exclude '__pycache__/*.opt-*.pyc' \
    "$RUNTIME/lib/python3.14" "$PYR/lib/"
cp "$RUNTIME/lib/python3.14/LICENSE.txt" "$C/Resources/python-LICENSE.txt" 2>/dev/null || true

echo "--- App code"
A="$C/Resources/app"
mkdir -p "$A"
rsync -a --exclude '__pycache__' --exclude 'tests' --exclude 'devstack.py' --exclude 'run_tests.py' \
    "$ROOT/python/" "$A/"
"$PYR/bin/python3" -I -m compileall -q -j 0 "$A" >/dev/null
if [ -d "$A/vendor/sherpa_onnx" ]; then
    cp "$ROOT"/python/vendor/sherpa_onnx-*.dist-info/licenses/LICENSE "$C/Resources/licenses/sherpa-onnx-LICENSE"
    cp "$PKG/licenses/onnxruntime-LICENSE" "$C/Resources/licenses/onnxruntime-LICENSE"   # not in the wheel
    echo "  speaker separation included (its models stay in ~/Library/Application Support/PersonalCoach/models/speakers)"
else
    echo "  speaker separation not installed (scripts/vendor-speakers.sh): lines are named from captions only"
fi

echo "--- Launch agents"
agent() {  # label program [arg]
    local app="$1" program="$2" args="$3"
    cat > "$C/Library/LaunchAgents/com.personalcoach.$app.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>com.personalcoach.$app</string>
	<key>BundleProgram</key>
	<string>$program</string>
	<key>ProgramArguments</key>
	<array>
$args
	</array>
	<key>AssociatedBundleIdentifiers</key>
	<array>
		<string>com.personalcoach.ishow</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>ThrottleInterval</key>
	<integer>10</integer>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
</dict>
</plist>
PLIST
    plutil -lint -s "$C/Library/LaunchAgents/com.personalcoach.$app.plist"
}
agent iosservice "Contents/Helpers/iOSService.app/Contents/MacOS/iOSService" \
    "		<string>iOSService</string>"
for app in istore icapture iparse ibrain iconnect; do
    agent "$app" "Contents/MacOS/pc-python" "		<string>pc-python</string>
		<string>$app</string>"
done

echo "--- Signing (inside out) with \"$IDENTITY\""
sign() {  # quiet unless it fails
    local out
    out="$(codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$@" 2>&1)" || { echo "$out" >&2; return 1; }
}
# Extension modules and libraries first.
find "$PYR" "$A" "$C/Frameworks" "$C/Helpers" -maxdepth 6 \( -name '*.so' -o -name '*.dylib' \) -type f -print0 |
    while IFS= read -r -d '' f; do sign "$f"; done
sign --identifier com.personalcoach.whisper-server --entitlements "$ROOT/scripts/helper.entitlements" "$C/Helpers/whisper-server"
sign --identifier com.personalcoach.llama-server --entitlements "$ROOT/scripts/helper.entitlements" "$C/Helpers/llama/llama-server"
sign --identifier com.personalcoach.python --entitlements "$PKG/python.entitlements" "$PYR/bin/python3.14"
sign --identifier com.personalcoach.pc-python "$C/MacOS/pc-python"
sign --entitlements "$PKG/iOSService.entitlements" "$C/Helpers/iOSService.app"
sign "$APP"
codesign --verify --deep --strict "$APP"

echo "--- Homebrew check"
bad=0
while IFS= read -r -d '' f; do
    if file -b "$f" | grep -q 'Mach-O'; then
        if otool -L "$f" | tail -n +2 | grep -E '/opt/homebrew|/usr/local' >/dev/null; then
            echo "  links outside the bundle: $f"; bad=1
        fi
    fi
done < <(find "$APP" -type f \( -perm -u+x -o -name '*.so' -o -name '*.dylib' \) -print0)
[ $bad = 0 ] || exit 1

du -sh "$APP" | awk '{print "--- Built " $2 " (" $1 ")"}'
