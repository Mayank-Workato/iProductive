#!/bin/bash
# Copies llama-server and only the libraries it loads out of the llama.cpp release
# (.vendor/llama.cpp/download/llama-b12977-bin-macos-arm64.tar.gz, checked against its published SHA-256)
# into .vendor/llama.cpp/runtime/. bundle-next.sh copies that folder to Contents/Helpers/llama/ and signs it.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TAR="$ROOT/.vendor/llama.cpp/download/llama-b12977-bin-macos-arm64.tar.gz"
SHA=3eca6041c3a4e1a42c56136c34b88c55f5dc52028b8947f3e688548de1d7b1c9
SRC="$ROOT/.vendor/llama.cpp/extracted/llama-b12977"
OUT="$ROOT/.vendor/llama.cpp/runtime"

[ -f "$TAR" ] || { echo "missing $TAR" >&2; exit 1; }
echo "$SHA  $TAR" | shasum -a 256 -c - >/dev/null || { echo "checksum mismatch: $TAR" >&2; exit 1; }
if [ ! -x "$SRC/llama-server" ]; then
    mkdir -p "$ROOT/.vendor/llama.cpp/extracted"
    tar -xzf "$TAR" -C "$ROOT/.vendor/llama.cpp/extracted"
fi

rm -rf "$OUT"
mkdir -p "$OUT"
cp "$SRC/llama-server" "$SRC/LICENSE" "$OUT/"

# Follow @rpath links from llama-server until no new library turns up; copy each as a real file.
todo=("$OUT/llama-server")
while [ ${#todo[@]} -gt 0 ]; do
    f="${todo[0]}"; todo=("${todo[@]:1}")
    for lib in $(otool -L "$f" | awk 'NR>1 {print $1}' | grep '^@rpath/' | sed 's#@rpath/##'); do
        if [ ! -f "$OUT/$lib" ]; then
            cp -L "$SRC/$lib" "$OUT/$lib"
            todo+=("$OUT/$lib")
        fi
    done
done

# Nothing may link outside the folder or the system.
for f in "$OUT"/llama-server "$OUT"/*.dylib; do
    if otool -L "$f" | awk 'NR>1 {print $1}' | grep -vE '^(@rpath/|/usr/lib/|/System/)' >/dev/null; then
        echo "links outside: $f" >&2; exit 1
    fi
done
"$OUT/llama-server" --version 2>&1 | grep -q 'build 12977' || { echo "llama-server does not run" >&2; exit 1; }
ls "$OUT" | sed 's/^/  /'
du -sh "$OUT" | awk '{print "--- llama.cpp runtime " $1}'
