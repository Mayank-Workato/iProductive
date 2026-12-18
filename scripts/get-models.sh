#!/bin/bash
# Downloads the models PersonalCoach uses into ~/Library/Application Support/PersonalCoach/models and checks
# each file against a pinned SHA-256 before keeping it. Files already there and correct are skipped, and an
# interrupted download resumes. Nothing downloaded is run; from the speaker archive only the model and its
# licence are kept.
#
#   get-models.sh           Whisper, Qwen3.5-9B, EmbeddingGemma 2 and the speaker models (about 6.5 GB)
#   get-models.sh --gemma   also Gemma-4-12B (about 7 GB more), the alternative chat model
#   get-models.sh --check   only reports which models are installed and correct
#
# Sources: Hugging Face (ggerganov/whisper.cpp, unsloth, ggml-org) and the sherpa-onnx releases on GitHub.
set -euo pipefail
M="$HOME/Library/Application Support/PersonalCoach/models"
GEMMA=0; CHECK=0
for a in "$@"; do
    case "$a" in
        --gemma) GEMMA=1 ;;
        --check) CHECK=1 ;;
        *) echo "usage: get-models.sh [--gemma] [--check]" >&2; exit 2 ;;
    esac
done

ok() { [ -f "$1" ] && [ "$(shasum -a 256 "$1" | cut -d' ' -f1)" = "$2" ]; }

get() {  # folder file url sha256 size-for-humans
    local dir="$M/$1" f="$M/${1:+$1/}$2" name="${1:+$1/}$2"
    if ok "$f" "$4"; then echo "  have  $name"; return 0; fi
    if [ $CHECK = 1 ]; then echo "  MISSING  $name ($5)"; MISSING=1; return 0; fi
    echo "  get   $name ($5)"
    mkdir -p "$dir"
    curl -L --fail --retry 3 --retry-delay 5 -C - --progress-bar -o "$f.part" "$3"
    if [ "$(shasum -a 256 "$f.part" | cut -d' ' -f1)" != "$4" ]; then
        rm -f "$f.part"
        echo "checksum mismatch for $2; the partial file was removed, run again" >&2; exit 1
    fi
    mv "$f.part" "$f"
}

MISSING=0
echo "Models in $M"
get "" ggml-large-v3-turbo-q5_0.bin \
    https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin \
    394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2 "574 MB, Whisper"
get qwen3.5-9b Qwen3.5-9B-Q4_K_M.gguf \
    https://huggingface.co/unsloth/Qwen3.5-9B-GGUF/resolve/main/Qwen3.5-9B-Q4_K_M.gguf \
    03b74727a860a56338e042c4420bb3f04b2fec5734175f4cb9fa853daf52b7e8 "5.7 GB, chat model"
get embeddinggemma-2 embeddinggemma-2-Q8_0.gguf \
    https://huggingface.co/ggml-org/embeddinggemma-2-GGUF/resolve/main/embeddinggemma-2-Q8_0.gguf \
    2188ac1deca4b77dffefd603c2776a9d76d9d74ec01841392982ebb840b09135 "310 MB, embeddings"
get speakers 3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx \
    https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx \
    98daf9bcf1c8abf3db374fec4c27a5eda7c58705bb3f180d057b085a72a88bb5 "30 MB, voiceprints"

SEG=sherpa-onnx-pyannote-segmentation-3-0
if ok "$M/speakers/$SEG/model.onnx" 220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079; then
    echo "  have  speakers/$SEG/model.onnx"
elif [ $CHECK = 1 ]; then
    echo "  MISSING  speakers/$SEG/model.onnx (7 MB, speaker turns)"; MISSING=1
else
    echo "  get   speakers/$SEG/model.onnx (7 MB, speaker turns)"
    T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
    curl -L --fail --retry 3 --retry-delay 5 --progress-bar -o "$T/seg.tar.bz2" \
        "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-segmentation-models/$SEG.tar.bz2"
    echo "24615ee884c897d9d2ba09bb4d30da6bb1b15e685065962db5b02e76e4996488  $T/seg.tar.bz2" | shasum -a 256 -c - >/dev/null \
        || { echo "checksum mismatch for $SEG.tar.bz2" >&2; exit 1; }
    tar -xjf "$T/seg.tar.bz2" -C "$T" "$SEG/model.onnx" "$SEG/LICENSE"
    ok "$T/$SEG/model.onnx" 220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079 \
        || { echo "checksum mismatch for $SEG/model.onnx" >&2; exit 1; }
    mkdir -p "$M/speakers/$SEG"
    install -m 0644 "$T/$SEG/model.onnx" "$T/$SEG/LICENSE" "$M/speakers/$SEG/"
fi

if [ $GEMMA = 1 ]; then
    get gemma-4-12b gemma-4-12b-it-Q4_K_M.gguf \
        https://huggingface.co/unsloth/gemma-4-12b-it-GGUF/resolve/main/gemma-4-12b-it-Q4_K_M.gguf \
        0a270ec9fe6b34f4a0d33992b6135117b484ebc4766ab76b51d4ae8c457e4c42 "7 GB, alternative chat model"
fi

if [ $CHECK = 1 ] && [ $MISSING = 1 ]; then
    echo "Some models are missing: run get-models.sh to download them."; exit 1
fi
echo "Done."
