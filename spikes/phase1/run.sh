#!/bin/zsh
# run.sh BACKEND WAV TAG [extra spike args...]
#   BACKEND: apple | whisper
# Samples CPU/RSS once a second for the harness plus the processes that do the work
# (Apple: speech daemons; whisper: whisper-server), writes results/TAG.cpu.csv, then scores the run.
set -u
HERE="${0:A:h}"
BACKEND="$1"; WAV="$2"; TAG="$3"; shift 3
OUT="$HERE/results/$TAG.jsonl"
CSV="$HERE/results/$TAG.cpu.csv"
BIN="$HERE/.build/debug/spike"

if [[ "$BACKEND" == "apple" || "$BACKEND" == "dictation" ]]; then PATTERN='spike|speech|Speech|corespeech|assetsd'; else PATTERN='spike|whisper-server'; fi

echo "t,cpu,rss" > "$CSV"
(
  t=0
  while true; do
    ps -A -o %cpu=,rss=,comm= | grep -E "$PATTERN" | grep -v grep | grep -v "run.sh" | \
      awk -v t=$t '{c+=$1; r+=$2} END {printf "%d,%.1f,%d\n", t, c, r}' >> "$CSV"
    t=$((t+1)); sleep 1
  done
) &
SAMPLER=$!
trap "kill $SAMPLER 2>/dev/null" EXIT

"$BIN" "$BACKEND" --wav "$WAV" --out "$OUT" "$@"
kill $SAMPLER 2>/dev/null
python3 "$HERE/analyze.py" "$OUT" "$CSV"
