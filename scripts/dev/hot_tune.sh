#!/usr/bin/env bash
set -euo pipefail

# Hot-reload tuning parameters on the USB-connected iPhone in <0.1s (no rebuild needed).
# Usage:
#   bash scripts/dev/hot_tune.sh                                      # GET current tuning
#   bash scripts/dev/hot_tune.sh '{"barge_in_echo_delta_db": 7.0}'    # POST JSON update

PORT="${HOT_TUNE_PORT:-18765}"
iproxy "${PORT}:8765" </dev/null >/dev/null 2>&1 &
IPID=$!
trap 'kill "$IPID" 2>/dev/null || true' EXIT
sleep 0.6

if [ $# -eq 0 ]; then
  curl -sS --max-time 4 "http://127.0.0.1:${PORT}/api/tuning" | python3 -m json.tool
else
  curl -sS --max-time 4 -X POST "http://127.0.0.1:${PORT}/api/tuning" \
    -H "Content-Type: application/json" \
    -d "$1" | python3 -m json.tool
fi
