#!/usr/bin/env bash
set -euo pipefail

# Launch TalkWithAI on the unlocked, USB-connected iPhone with its local API server running.
# Restarts the app if it is open, which ends a running conversation.
# Usage:
#   bash scripts/dev/usb_launch.sh                 # start the API server
#   bash scripts/dev/usb_launch.sh --load-models   # also load the selected TTS / ASR / LLM

docker run --rm --entrypoint pymobiledevice3 \
  -v /var/run/usbmuxd:/var/run/usbmuxd \
  -v /var/lib/lockdown:/var/lib/lockdown:ro \
  talkwithai-usb-installer:pymd3 \
  developer dvt launch --userspace "jp.localai.talkwithai --start-server $*"
