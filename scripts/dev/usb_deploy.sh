#!/usr/bin/env bash
set -euo pipefail

# Trigger fast USB IPA build on GitHub Actions, download the signed .ipa artifact,
# and install it directly onto the USB-connected iPhone via Docker (ideviceinstaller).
# Usage:
#   bash scripts/dev/usb_deploy.sh              # Trigger Debug ad-hoc build + install
#   bash scripts/dev/usb_deploy.sh --latest     # Skip build, install latest IPA artifact
#   bash scripts/dev/usb_deploy.sh --release    # Trigger Release ad-hoc build + install

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO_ROOT"

MODE="build"
CONFIG="Debug"
EXPORT_METHOD="ad-hoc"

for arg in "$@"; do
  case "$arg" in
    --latest) MODE="latest" ;;
    --release) CONFIG="Release" ;;
    --debugging) EXPORT_METHOD="debugging" ;;
  esac
done

IMAGE_NAME="talkwithai-usb-installer:pymd3"
if ! docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
  echo "[1/4] Building Docker USB installer image ($IMAGE_NAME)..."
  docker build -t "$IMAGE_NAME" -f scripts/dev/Dockerfile.usb-installer scripts/dev
fi

if [ "$MODE" = "build" ]; then
  echo "[2/4] Triggering ios-usb-ipa.yml ($CONFIG / $EXPORT_METHOD)..."
  gh workflow run ios-usb-ipa.yml --ref main -f configuration="$CONFIG" -f export_method="$EXPORT_METHOD"
  sleep 4
  RUN_ID="$(gh run list --workflow=ios-usb-ipa.yml --limit 1 --json databaseId --jq '.[0].databaseId')"
  echo "Watching workflow run $RUN_ID..."
  gh run watch "$RUN_ID" --exit-status
else
  RUN_ID="$(gh run list --workflow=ios-usb-ipa.yml --limit 10 --json databaseId,conclusion --jq '[.[] | select(.conclusion=="success")][0].databaseId')"
  echo "[2/4] Using latest successful run $RUN_ID..."
fi

OUT_DIR="/tmp/talkwithai_usb_ipa_${RUN_ID}"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"
echo "[3/4] Downloading IPA artifact to $OUT_DIR..."
gh run download "$RUN_ID" -n TalkWithAI-usb-ipa -D "$OUT_DIR"

IPA_FILE="$(find "$OUT_DIR" -name '*.ipa' | head -n 1)"
if [ -z "$IPA_FILE" ]; then
  echo "Error: No .ipa found in $OUT_DIR" >&2
  exit 1
fi

echo "[4/4] Installing $(basename "$IPA_FILE") onto USB iPhone via Docker (pymobiledevice3)..."
# The install never finishes while the app is open on the iPhone. Close it there first: closing it from here could
# cut off a conversation.
installed=""
for attempt in 1 2 3; do
  name="talkwithai-usb-install-$$-$attempt"
  if timeout --foreground -k 5 120 docker run --rm --name "$name" \
    -v /var/run/usbmuxd:/var/run/usbmuxd \
    -v /var/lib/lockdown:/var/lib/lockdown:ro \
    -v "$OUT_DIR":/ipa:ro \
    "$IMAGE_NAME" apps install "/ipa/$(basename "$IPA_FILE")"; then
    installed=1
    break
  fi
  docker stop -t 2 "$name" >/dev/null 2>&1 || true
  echo "Install attempt $attempt did not finish. Close TalkWithAI on the iPhone."
  sleep 3
done
if [ -z "$installed" ]; then
  echo "Error: could not install. Unlock the iPhone, close the app and run: bash scripts/dev/usb_deploy.sh --latest" >&2
  exit 1
fi

echo "Done! App installed directly over USB."
