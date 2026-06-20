#!/bin/bash
# install_udev_rules.sh — install the host udev rules the stack relies on.
#
# Currently one rule: tell ModemManager to IGNORE the ESP32-C6 (VID 303a /
# PID 1001). Without it, ModemManager probes the ESP's USB-CDC port with AT
# commands and corrupts the CRSF byte stream. This rule exists on the
# reference Pi but was never captured in an install script — this closes
# that gap for fresh Pis.
#
# Idempotent. Requires root (writes /etc/udev/rules.d/). Reloads udev so the
# rule takes effect without a reboot.

set -u
if [ "$(id -u)" -ne 0 ]; then echo "must run as root (sudo)"; exit 1; fi

RULE=/etc/udev/rules.d/99-esp32-no-modemmanager.rules
CONTENT='SUBSYSTEM=="tty", ATTRS{idVendor}=="303a", ATTRS{idProduct}=="1001", ENV{ID_MM_DEVICE_IGNORE}="1"'

if [ -f "$RULE" ] && grep -qF '303a' "$RULE" && grep -qF 'ID_MM_DEVICE_IGNORE' "$RULE"; then
    echo "[ OK ] ESP ModemManager-ignore rule already present: $RULE"
else
    printf '%s\n' "$CONTENT" > "$RULE"
    chmod 0644 "$RULE"
    echo "[ OK ] installed $RULE"
fi

# Reapply now (no reboot needed). Best-effort.
udevadm control --reload-rules 2>/dev/null && udevadm trigger --subsystem-match=tty 2>/dev/null \
    && echo "[ OK ] udev reloaded" || echo "[WARN] udev reload skipped (will apply on next boot/replug)"
