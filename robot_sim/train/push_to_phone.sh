#!/bin/bash
# Puts results/training/NAME.gguf on the iPhone as the planning adapter (USB, app open, `iproxy 18800:8765` running).   bash train/push_to_phone.sh NAME
HERE=$(cd "$(dirname "$0")/.." && pwd); U=http://127.0.0.1:18800
[ "$(curl -s -m 10 $U/api/fullduplex/status | python3 -c 'import json,sys;print(json.load(sys.stdin).get("active"))')" = False ] || { echo "会話中か、つながっていない"; exit 1; }
curl -s -m 60 -X POST $U/api/llm/select -d '{"name":""}' > /dev/null
docker run --rm -v /var/run/usbmuxd:/var/run/usbmuxd -v /var/lib/lockdown:/var/lib/lockdown:ro -v "$HERE/results/training":/ft:ro --entrypoint pymobiledevice3 talkwithai-usb-installer:pymd3 \
  apps push jp.localai.talkwithai "/ft/$1.gguf" "Library/Application Support/Models/plan-gemma-4-E4B-it-qat-F16.gguf" 2>&1 | tail -c 200
curl -s -m 90 -X POST $U/api/llm/select -d '{"name":"gemma-4-E4B-it-qat-UD-Q4_K_XL.gguf","plan_adapter":true}'; echo
