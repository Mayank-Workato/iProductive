#!/bin/bash
set -euo pipefail

# Copies whisper.cpp (whisper-server, whisper-cli) and its ggml libraries into the app bundle, so the app runs on
# Macs without Homebrew. Rewrites library paths to point inside the bundle.
#
#   Contents/Helpers/      whisper-server, whisper-cli, ggml backend plugins (ggml looks next to the executable)
#   Contents/Frameworks/   libwhisper, libggml, libggml-base
#   Contents/Resources/licenses/   whisper.cpp and ggml licenses (MIT)
#
# Usage: scripts/bundle-whisper.sh path/to/PersonalCoach.app
# Needs whisper.cpp from Homebrew on the build Mac only:  brew install whisper-cpp

APP="$1"
BREW="$(brew --prefix 2>/dev/null || echo /opt/homebrew)"
WHISPER="$(cd "$BREW/opt/whisper-cpp" && pwd -P)"
GGML="$(cd "$BREW/opt/ggml" && pwd -P)"
HELPERS="$APP/Contents/Helpers"
FRAMEWORKS="$APP/Contents/Frameworks"
LICENSES="$APP/Contents/Resources/licenses"

[ -x "$WHISPER/bin/whisper-server" ] || { echo "whisper-cpp not installed (brew install whisper-cpp)"; exit 1; }

rm -rf "$HELPERS" "$FRAMEWORKS" "$LICENSES"
mkdir -p "$HELPERS" "$FRAMEWORKS" "$LICENSES"

cp "$WHISPER/bin/whisper-server" "$WHISPER/bin/whisper-cli" "$HELPERS/"
cp "$GGML"/libexec/libggml-*.so "$HELPERS/"
# ggml picks the best CPU variant for the chip; if that search fails it loads plain "libggml-cpu.so".
# The M1 variant runs on every Apple Silicon Mac, so it is the safe fallback.
cp "$GGML/libexec/libggml-cpu-apple_m1.so" "$HELPERS/libggml-cpu.so"
# Copy real files under the names other binaries reference them by.
cp -L "$WHISPER/lib/libwhisper.1.dylib" "$FRAMEWORKS/libwhisper.1.dylib"
cp -L "$GGML/lib/libggml.0.dylib" "$FRAMEWORKS/libggml.0.dylib"
cp -L "$GGML/lib/libggml-base.0.dylib" "$FRAMEWORKS/libggml-base.0.dylib"
cp "$WHISPER/LICENSE" "$LICENSES/whisper.cpp-LICENSE.txt"
cp "$GGML/LICENSE" "$LICENSES/ggml-LICENSE.txt"
chmod u+w "$HELPERS"/* "$FRAMEWORKS"/*

# Copy every other Homebrew library these files need (e.g. libomp for the CPU backend), until none is missing.
HB='^(/opt/homebrew|/usr/local/opt|/usr/local/Cellar)'
changed=1
while [ "$changed" = 1 ]; do
    changed=0
    for f in "$HELPERS"/* "$FRAMEWORKS"/*; do
        for dep in $(otool -L "$f" | tail -n +2 | awk '{print $1}' | grep -E "$HB" || true); do
            b="$(basename "$dep")"
            if [ ! -f "$FRAMEWORKS/$b" ]; then
                cp -L "$dep" "$FRAMEWORKS/$b"; chmod u+w "$FRAMEWORKS/$b"; changed=1
                pkg="$(cd "$(dirname "$dep")/.." && pwd -P)"
                for lic in LICENSE LICENSE.txt LICENSE.TXT COPYING; do
                    [ -f "$pkg/$lic" ] && cp "$pkg/$lic" "$LICENSES/$(basename "$(dirname "$pkg")")-$lic" && break
                done
                echo "  + $b (from $(basename "$(dirname "$pkg")"))"
            fi
        done
    done
done

# Point every Homebrew reference at @rpath, and give each file an rpath that finds Frameworks/.
fix() {
    local file="$1" rpath="$2"
    for dep in $(otool -L "$file" | tail -n +2 | awk '{print $1}' | grep -E "^($BREW|/opt/homebrew|/usr/local/opt|/usr/local/Cellar)" || true); do
        install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$file" 2>/dev/null
    done
    case "$file" in *.dylib) install_name_tool -id "@rpath/$(basename "$file")" "$file" 2>/dev/null ;; esac
    for old in $(otool -l "$file" | awk '/LC_RPATH/{getline; getline; print $2}'); do
        install_name_tool -delete_rpath "$old" "$file" 2>/dev/null || true
    done
    install_name_tool -add_rpath "$rpath" "$file" 2>/dev/null
}
for f in "$HELPERS"/*; do fix "$f" "@loader_path/../Frameworks"; done
for f in "$FRAMEWORKS"/*.dylib; do fix "$f" "@loader_path"; done

# libggml has Homebrew's plugin folder compiled in. While that folder exists it is the only place searched, so
# on a Mac with a different Homebrew ggml the bundle would load mismatched plugins. Point it at /var/empty/none,
# which can never exist (/var/empty is root-owned and empty): ggml then loads every plugin from the executable's
# own folder, Contents/Helpers. Same-length replacement, NUL-padded. (Pointing it at an existing folder, even
# Helpers itself, loses the Metal and BLAS plugins: verified.)
python3 - "$FRAMEWORKS/libggml.0.dylib" <<'PY'
import re, sys
path = sys.argv[1]
data = open(path, "rb").read()
def patch(m):
    s = m.group(0)
    new = b"/var/empty/none"
    return new + b"\0" * (len(s) - len(new))
new, n = re.subn(rb"/(?:opt/homebrew|usr/local)/Cellar/ggml/[^\0]*/libexec", patch, data)
open(path, "wb").write(new)
print(f"  patched {n} compiled-in backend path(s) in libggml")
PY

# install_name_tool invalidates signatures and Apple Silicon kills code with a broken signature, so sign every
# file ad hoc now. The build re-signs them with the real identity afterwards when one is available.
for f in "$FRAMEWORKS"/*.dylib "$HELPERS"/*; do codesign --force --sign - "$f" 2>/dev/null; done

# Nothing may still point at Homebrew.
if otool -L "$HELPERS"/* "$FRAMEWORKS"/* | grep -E "/opt/homebrew|/usr/local/(opt|Cellar)"; then
    echo "ERROR: bundled whisper still references Homebrew paths"; exit 1
fi
echo "Bundled whisper.cpp $(basename "$WHISPER") and ggml $(basename "$GGML") into $APP"
