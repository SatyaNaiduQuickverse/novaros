#!/bin/bash
# configure_hardware.sh — apply the per-Pi hardware-path edits automatically.
#
# This does EXACTLY what DEPLOY.md step 7 tells a human to do by hand, but by
# auto-detecting the connected hardware. It changes only the per-board device
# paths; it does NOT alter any application logic or runtime behaviour.
#
# What it sets:
#   1. ELRS ESP32 serial by-id  → modules/elrs_telemetry/docker-compose.yml
#                                  AND modules/elrs_telemetry/service.py
#      (both carry a default today and are currently INCONSISTENT — we set both
#       to the detected device so they can never drift)
#   2. Front camera by-id       → ros2/src/drone_control/drone_control/camera.py
#      (only when the current default doesn't resolve and a webcam is found)
#
# The flight controller needs NO edit — entrypoint.sh resolves it by glob.
#
# Idempotent: re-running detects the same hardware and rewrites the same values.
# Usage:  ./scripts/configure_hardware.sh          (auto-detect)
#         ESP_DEVICE=/dev/serial/by-id/... ./scripts/configure_hardware.sh   (override)

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$HERE")"

if [ -t 1 ]; then G="\033[0;32m"; Y="\033[1;33m"; R="\033[0;31m"; B="\033[0;34m"; N="\033[0m"
else G=""; Y=""; R=""; B=""; N=""; fi
ok(){ printf "${G}[ OK ]${N} %s\n" "$*"; }
warn(){ printf "${Y}[WARN]${N} %s\n" "$*"; }
err(){ printf "${R}[FAIL]${N} %s\n" "$*" >&2; }
step(){ printf "\n${B}── %s ──${N}\n" "$*"; }

ELRS_COMPOSE="$REPO/modules/elrs_telemetry/docker-compose.yml"
ELRS_SERVICE="$REPO/modules/elrs_telemetry/service.py"
CAMERA_PY="$REPO/ros2/src/drone_control/drone_control/camera.py"

# ── 1. ELRS ESP32 serial ────────────────────────────────────────────────
step "ELRS ESP32 serial device"
ESP="${ESP_DEVICE:-}"
if [ -z "$ESP" ]; then
    name=$(ls /dev/serial/by-id/ 2>/dev/null | grep -i 'Espressif' | grep -- '-if00' | head -1)
    [ -n "$name" ] && ESP="/dev/serial/by-id/$name"
fi
if [ -z "$ESP" ]; then
    warn "no Espressif ESP32 found on /dev/serial/by-id/ — skipping ELRS path"
    warn "  connect the ESP bridge and re-run, or set ESP_DEVICE=... manually"
else
    espname=$(basename "$ESP")
    ok "detected ESP: $espname"
    # Replace the device name (which embeds the per-ESP MAC) everywhere it
    # appears. The /dev/serial/by-id/ prefix in each file is left intact.
    pat='usb-Espressif_USB_JTAG_serial_debug_unit_[0-9A-Fa-f:]+-if00'
    for f in "$ELRS_COMPOSE" "$ELRS_SERVICE"; do
        if [ -f "$f" ] && grep -qE "$pat" "$f"; then
            cur=$(grep -oE "$pat" "$f" | head -1)
            if [ "$cur" = "$espname" ]; then
                ok "$(basename "$f"): already set"
            else
                sed -i -E "s#$pat#$espname#g" "$f"
                ok "$(basename "$f"): $cur → $espname"
            fi
        fi
    done
fi

# ── 2. Front camera by-id ───────────────────────────────────────────────
step "front camera by-id"
if [ ! -f "$CAMERA_PY" ]; then
    warn "camera.py not found — skipping"
else
    cur=$(grep -E '^FRONT_DEVICE' "$CAMERA_PY" | grep -oE '/dev/v4l/by-id/[^"]+' | head -1)
    if [ -n "$cur" ] && [ -e "$cur" ]; then
        ok "current FRONT_DEVICE resolves on this Pi — no change"
    else
        # Prefer a Sonix/Lenovo (the reference front webcam); else the sole cam.
        cams=$(ls /dev/v4l/by-id/ 2>/dev/null | grep -- '-video-index0')
        front=$(echo "$cams" | grep -iE 'sonix|lenovo' | head -1)
        [ -z "$front" ] && [ "$(echo "$cams" | grep -c .)" = "1" ] && front="$cams"
        if [ -n "$front" ]; then
            newpath="/dev/v4l/by-id/$front"
            sed -i -E "s#^(FRONT_DEVICE = \")[^\"]*(\")#\1$newpath\2#" "$CAMERA_PY"
            ok "FRONT_DEVICE → $front"
        else
            n=$(echo "$cams" | grep -c .)
            warn "current FRONT_DEVICE not present and $n camera(s) found — leaving as-is"
            warn "  edit FRONT_DEVICE in camera.py manually if needed (ls /dev/v4l/by-id/)"
        fi
    fi
fi

# ── FC note ─────────────────────────────────────────────────────────────
step "flight controller"
fc=$(ls /dev/serial/by-id/ 2>/dev/null | grep -iE 'CubeOrange|Pixhawk1|MicoAir743v2' | head -1)
if [ -n "$fc" ]; then ok "FC present ($fc) — auto-resolved by entrypoint, no edit needed"
else warn "no FC detected now — entrypoint will glob-detect it at runtime when connected"; fi

step "done"
ok "per-Pi hardware paths configured"
