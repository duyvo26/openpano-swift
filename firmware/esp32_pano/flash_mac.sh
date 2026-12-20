#!/usr/bin/env bash
# Compile and upload OpenPano Rig v2 firmware (macOS / arduino-cli).
set -euo pipefail

CLI="${ARDUINO_CLI:-$HOME/.local/bin/arduino-cli}"
FQBN="${FQBN:-esp32:esp32:esp32:UploadSpeed=115200}"

if ! command -v "$CLI" >/dev/null 2>&1; then
  echo "arduino-cli not found at $CLI"
  exit 1
fi

PORT="${1:-}"
if [ -z "$PORT" ]; then
  echo "Available serial ports:"
  "$CLI" board list
  echo
  echo "Usage: $0 /dev/cu.usbserial-XXXX"
  exit 1
fi

DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR"

echo "[1/2] Compiling..."
"$CLI" compile --fqbn "$FQBN" .

echo "[2/2] Uploading to $PORT ..."
"$CLI" upload --fqbn "$FQBN" -p "$PORT" .

echo "Done."
