#!/bin/bash
# enable_vtx.sh — turn on the analog-VTX composite-out host config.
#
# Run this when the VTX hardware is added LATER (or as part of provisioning).
# It writes the boot config the composite output needs; it does NOT touch any
# container or app logic. A reboot is required for the composite connector to
# appear (the renderer, scripts/vtx_renderer.py, is separate and started on
# its own).
#
# Usage:  sudo ./scripts/enable_vtx.sh            (write config, then reboot yourself)
#         sudo ./scripts/enable_vtx.sh --reboot   (write config and reboot now)
#
# Idempotent. Requires root.

set -u
[ "$(id -u)" -eq 0 ] || { echo "must run as root (sudo)"; exit 1; }
REBOOT=0; [ "${1:-}" = "--reboot" ] && REBOOT=1

CFG=/boot/firmware/config.txt
CMD=/boot/firmware/cmdline.txt
[ -f "$CFG" ] && [ -f "$CMD" ] || { echo "[FAIL] $CFG / $CMD not found (not a Pi boot setup?)"; exit 1; }

changed=0
for line in "dtoverlay=vc4-kms-v3d,composite" "enable_tvout=1" "sdtv_mode=2"; do
    if grep -qxF "$line" "$CFG"; then echo "[ OK ] config.txt already has: $line"
    else printf '%s\n' "$line" >> "$CFG"; echo "[ OK ] added to config.txt: $line"; changed=1; fi
done
if grep -q 'video=Composite-1' "$CMD"; then echo "[ OK ] cmdline.txt already has video=Composite-1"
else sed -i 's#$# video=Composite-1:720x576i@50#' "$CMD"; echo "[ OK ] appended video=Composite-1 to cmdline.txt"; changed=1; fi

if [ "$changed" = 0 ]; then
    echo "[ OK ] VTX boot config already complete — nothing to do"
    # verify the connector if already rebooted
    ls /sys/class/drm/ 2>/dev/null | grep -q 'Composite-1' && echo "[ OK ] composite DRM connector present (reboot already applied)"
    exit 0
fi

echo ""
echo "VTX boot config written. A REBOOT is required to expose the composite connector."
if [ "$REBOOT" = 1 ]; then echo "rebooting in 5s ..."; sleep 5; reboot
else echo "Run: sudo reboot   (then verify: ls /sys/class/drm | grep Composite)"; fi
