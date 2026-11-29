#!/usr/bin/env bash
set -euo pipefail

if ! devices=$(idevice_id -l) || [[ -z "$devices" ]]; then
    echo "USB接続されたiPhoneが見つかりません。ホストのusbmuxdとUSB接続を確認してください。" >&2
    exit 1
fi

if [[ -z ${IPHONE_UDID:-} && "$devices" == *$'\n'* ]]; then
    echo "iPhoneが複数接続されています。IPHONE_UDIDを指定してください。" >&2
    exit 1
fi

iproxy --local --source 127.0.0.1 --udid "${IPHONE_UDID:-$devices}" 8765:8765 >&2 &
proxy_pid=$!
trap 'kill "$proxy_pid" 2>/dev/null || true; wait "$proxy_pid" 2>/dev/null || true' EXIT
python3 - <<'PY'
from pathlib import Path
import time

for _ in range(30):
    sockets = Path("/proc/net/tcp").read_text().splitlines()[1:]
    address = f"0100007F:{8765:04X}"
    if any(row.split()[1] == address and row.split()[3] == "0A" for row in sockets):
        break
    time.sleep(0.1)
else:
    raise SystemExit("iproxy did not start")
PY
if [[ ${1:-} == "--hands-free" ]]; then
    shift
    python3 continuous_conversation.py "$@"
else
    python3 audio_probe.py "$@"
fi
