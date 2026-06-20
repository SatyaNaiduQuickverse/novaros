#!/bin/bash
# enable_vision.sh — turn on the Hailo NPU / vision-detect.
#
# Run this when the Hailo HAT+ is added LATER (or as part of provisioning).
# It installs the Hailo stack and loads the driver. The vision-detect IMAGE is
# already built by `make build`, so enabling vision afterwards is just the host
# driver + starting the (opt-in) container.
#
# Usage:  sudo ./scripts/enable_vision.sh           (install driver only)
#         sudo ./scripts/enable_vision.sh --start   (install driver AND start vision)
#
# Note: vision is intentionally opt-in (thermal) — it is NOT part of `make up`.
# Idempotent. Requires root.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$HERE")"
[ "$(id -u)" -eq 0 ] || { echo "must run as root (sudo)"; exit 1; }
START=0; [ "${1:-}" = "--start" ] && START=1

echo "[..] installing Hailo stack (hailo-all) ..."
if apt-get install -y hailo-all >/dev/null 2>&1; then echo "[ OK ] hailo-all installed"
else echo "[FAIL] hailo-all not installable (package source / network?)"; exit 1; fi

modprobe hailo_pci 2>/dev/null
if lsmod | grep -q '^hailo_pci'; then echo "[ OK ] hailo_pci driver loaded"
else echo "[WARN] hailo_pci not loaded — HAT may not be seated, or it loads after a reboot"; fi

[ -e /dev/hailo0 ] && echo "[ OK ] /dev/hailo0 present" || echo "[WARN] /dev/hailo0 absent (reboot after seating the HAT)"
HEF=/usr/share/hailo-models/yolov8s_h8.hef
[ -e "$HEF" ] && echo "[ OK ] model present: $HEF" || echo "[WARN] HEF model not found at $HEF"

if [ "$START" = 1 ]; then
    echo "[..] starting vision (make up-with-vision) ..."
    if (cd "$REPO" && make up-with-vision); then echo "[ OK ] vision started (thermal: watch CPU/temp)"
    else echo "[FAIL] make up-with-vision failed"; exit 1; fi
else
    echo ""
    echo "Driver ready. Start vision when you want it (opt-in, thermal):"
    echo "  make up-with-vision"
fi
