#!/bin/bash
# Installs speaker separation (Phase 8) from files you downloaded yourself into .vendor/speakers/:
#   wheels/sherpa_onnx-2.0.4-cp314-cp314-macosx_11_0_arm64.whl      (PyPI, Apache-2.0)
#   wheels/sherpa_onnx_core-2.0.4-py3-none-macosx_11_0_arm64.whl     (PyPI, Apache-2.0; bundles onnxruntime, MIT)
#   models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2             (pyannote segmentation 3.0, MIT)
#   models/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx         (3D-Speaker CAM++, Apache-2.0)
# Every file is checked against a pinned SHA-256 first. Nothing from the downloads is run:
# the wheels are unpacked by pip (no build step, no dependencies, no network), and only
# model.onnx and LICENSE come out of the tarball, never its scripts.
#
# Result:
#   python/vendor/sherpa_onnx/            Python module + libonnxruntime (bundle-next.sh copies and signs it)
#   ~/Library/Application Support/PersonalCoach/models/speakers/   the two models diarize.py looks for
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="$ROOT/.vendor/python-runtime/extracted/python/bin/python3"
DL="$ROOT/.vendor/speakers"
VENDOR="$ROOT/python/vendor"
MODELS="$HOME/Library/Application Support/PersonalCoach/models/speakers"
IDENTITY="PersonalCoach Local Signing"

WHEEL="$DL/wheels/sherpa_onnx-2.0.4-cp314-cp314-macosx_11_0_arm64.whl"
CORE="$DL/wheels/sherpa_onnx_core-2.0.4-py3-none-macosx_11_0_arm64.whl"
SEGTAR="$DL/models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2"
VOICE="$DL/models/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx"
SEGDIR=sherpa-onnx-pyannote-segmentation-3-0
SEGMODEL_SHA=220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079

check() {  # sha256 file
    [ -f "$2" ] || { echo "missing $2" >&2; exit 1; }
    echo "$1  $2" | shasum -a 256 -c - >/dev/null || { echo "checksum mismatch: $2" >&2; exit 1; }
}
echo "--- Checking downloads"
check f3dec490de335c4d6003f3d9891339577147338c693d63d2854d4304f0bf9b77 "$WHEEL"
check e5ee190b0ec1ffb00b8bacb1b4b3aed1ad6ae4d4d16b9a4f245244cfe9c18e4a "$CORE"
check 24615ee884c897d9d2ba09bb4d30da6bb1b15e685065962db5b02e76e4996488 "$SEGTAR"
check 98daf9bcf1c8abf3db374fec4c27a5eda7c58705bb3f180d057b085a72a88bb5 "$VOICE"
security find-certificate -c "$IDENTITY" >/dev/null 2>&1 || {
    echo "missing \"$IDENTITY\" certificate; not signing ad hoc" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/pc-speakers.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

echo "--- Unpacking sherpa-onnx"
# pip checks each file against the wheel's RECORD. -I keeps the current folder and PYTHON* settings out.
(cd "$WORK" && "$PY" -I -m pip install --isolated --quiet --disable-pip-version-check --no-cache-dir \
    --no-index --no-deps --no-compile --target "$WORK/site" "$WHEEL" "$CORE")
S="$WORK/site"
# Not needed to import it: the command-line launcher, C headers, and the C/C++ API libraries.
rm -rf "$S/bin" "$S/sherpa_onnx/include" "$S/sherpa_onnx/lib/libsherpa-onnx-c-api.dylib" \
    "$S/sherpa_onnx/lib/libsherpa-onnx-cxx-api.dylib"

# The release keeps search paths from its build machines (/Users/runner/..., /private/var/folders/...).
# Drop every search path that is not relative to the library itself, then sign with the local certificate.
for f in "$S"/sherpa_onnx/lib/*.so "$S"/sherpa_onnx/lib/*.dylib; do
    for p in $(otool -l "$f" | awk '/cmd LC_RPATH/ {getline; getline; print $2}'); do
        case "$p" in @*) ;; *) install_name_tool -delete_rpath "$p" "$f" 2>/dev/null ;; esac
    done
    if otool -L "$f" | awk 'NR>1 {print $1}' | grep -vE '^(@rpath/|/usr/lib/|/System/)' >/dev/null; then
        echo "links outside: $f" >&2; exit 1
    fi
    codesign --force --timestamp=none --sign "$IDENTITY" "$f" 2>/dev/null
done

rm -rf "$VENDOR"/sherpa_onnx "$VENDOR"/sherpa_onnx-*.dist-info "$VENDOR"/sherpa_onnx_core-*.dist-info
mv "$S"/sherpa_onnx "$S"/sherpa_onnx-2.0.4.dist-info "$S"/sherpa_onnx_core-2.0.4.dist-info "$VENDOR/"

echo "--- Installing models into $MODELS"
tar -xjf "$SEGTAR" -C "$WORK" "$SEGDIR/model.onnx" "$SEGDIR/LICENSE"
check "$SEGMODEL_SHA" "$WORK/$SEGDIR/model.onnx"
mkdir -p "$MODELS/$SEGDIR"
install -m 0644 "$WORK/$SEGDIR/model.onnx" "$WORK/$SEGDIR/LICENSE" "$MODELS/$SEGDIR/"
install -m 0644 "$VOICE" "$MODELS/"

echo "--- Checking it loads"
(cd "$ROOT/python" && "$PY" -I -c '
import sys, os
sys.path[:0] = [os.getcwd(), os.path.join(os.getcwd(), "vendor")]
from pathlib import Path
import sherpa_onnx
from ibrain import diarize
assert diarize.available(Path(os.environ["TMPDIR"] if "TMPDIR" in os.environ else "/tmp")), "diarize not available"
print("  sherpa-onnx", getattr(sherpa_onnx, "__version__", "?"), "from", os.path.dirname(sherpa_onnx.__file__))
')
du -sh "$VENDOR/sherpa_onnx" | awk '{print "--- sherpa-onnx " $1}'
du -sh "$MODELS" | awk '{print "--- speaker models " $1}'
