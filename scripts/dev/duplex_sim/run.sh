#!/usr/bin/env bash
set -euo pipefail
# Offline check of the App/ barge-in DSP against synthetic echo, compared with the previous RMS rule.
#   run.sh                 multi-seed sweep (~20 s)
#   run.sh tape.wav        replay a recording made with debug_tape
HERE="$(cd "$(dirname "$0")" && pwd)"; APP="$HERE/../../../App"
WORK="${DUPLEX_SIM_DIR:-$HOME/.cache/talkwithai-duplex-sim}"; mkdir -p "$WORK/audio" "$WORK/sim"
get() { [ -s "$WORK/audio/$1" ] || curl -sfL -o "$WORK/audio/$1" "$2"; }
SV=https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/test_wavs
get jfk.wav https://github.com/ggml-org/whisper.cpp/raw/master/samples/jfk.wav
get silero_en.wav https://models.silero.ai/vad_models/en.wav
get silero.onnx https://github.com/snakers4/silero-vad/raw/master/src/silero_vad/data/silero_vad.onnx
get ja.wav "$SV/ja.wav"; get ko.wav "$SV/zh.wav"
[ -x "$WORK/venv/bin/python" ] || { python3 -m venv "$WORK/venv"; "$WORK/venv/bin/pip" -q install numpy scipy onnxruntime; }
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v "$(realpath "$APP"):/app:ro" -v "$HERE:/src:ro" -v "$WORK/sim:/out" \
  swift:6.1 swiftc -static-executable -swift-version 5 -O -o /out/detsim /src/main.swift /app/NearEndSpeechDetector.swift /app/LinearEchoCanceller.swift
if [ $# -gt 0 ]; then "$WORK/venv/bin/python" "$HERE/replay.py" "$WORK" "$(realpath "$1")"; else "$WORK/venv/bin/python" "$HERE/sweep.py" "$WORK"; fi
