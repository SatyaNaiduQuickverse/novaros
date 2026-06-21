#!/bin/bash
# install_peripheral_manager.sh — enable auto plug-and-play for Pi peripherals.
#
# Installs a udev rule + a systemd oneshot so that plugging/unplugging a serial
# or video device triggers the peripheral manager to reconcile generic
# passthrough bridges. OPT-IN: not run by provisioning automatically. Idempotent.
#
# What it does on a plug event: runs `peripheral_manager.py apply`, which starts
# a read-only passthrough bridge for any UNKNOWN, PASSIVE serial device and stops
# bridges whose device was removed. It never touches core containers, and never
# auto-bridges actuators or Tier-1 devices (FC/ESP/modem/camera).
#
# Usage:  sudo ./scripts/install_peripheral_manager.sh          # install + enable
#         sudo ./scripts/install_peripheral_manager.sh --remove # uninstall
set -u
[ "$(id -u)" -eq 0 ] || { echo "must run as root (sudo)"; exit 1; }
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RULE=/etc/udev/rules.d/98-nova-peripherals.rules
UNIT=/etc/systemd/system/nova-peripheral-reconcile.service

if [ "${1:-}" = "--remove" ]; then
    rm -f "$RULE" "$UNIT"
    systemctl daemon-reload 2>/dev/null
    udevadm control --reload-rules 2>/dev/null
    echo "[ OK ] peripheral manager udev/systemd removed (running bridges left as-is)"
    exit 0
fi

# systemd oneshot: reconcile on demand (runs as root → has docker access).
cat > "$UNIT" <<EOF
[Unit]
Description=NovaROS peripheral manager reconcile (auto-bridge plugged devices)
After=docker.service
Wants=docker.service

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 $REPO/scripts/peripheral_manager.py apply
EOF

# udev: on add/remove of a serial or video device, kick the reconcile (non-blocking;
# udev must not run long-lived work itself).
cat > "$RULE" <<'EOF'
ACTION=="add|remove", SUBSYSTEM=="tty", ENV{ID_BUS}=="usb", TAG+="systemd", RUN+="/bin/systemctl --no-block start nova-peripheral-reconcile.service"
ACTION=="add|remove", SUBSYSTEM=="video4linux", TAG+="systemd", RUN+="/bin/systemctl --no-block start nova-peripheral-reconcile.service"
EOF

# Build the generic passthrough image so hot-plug can actually bridge devices
# (otherwise the manager finds the image missing and can't auto-bridge).
if ! docker image inspect novaros/peripheral-bridge:latest >/dev/null 2>&1; then
    echo "[..] building novaros/peripheral-bridge image (one-time)"
    docker build -t novaros/peripheral-bridge:latest "$REPO/modules/peripheral_bridge" >/dev/null 2>&1 \
        && echo "[ OK ] peripheral-bridge image built" \
        || echo "[WARN] image build failed — build later: docker build -t novaros/peripheral-bridge:latest $REPO/modules/peripheral_bridge"
else
    echo "[ OK ] peripheral-bridge image already present"
fi

systemctl daemon-reload
udevadm control --reload-rules && udevadm trigger --subsystem-match=tty 2>/dev/null || true
echo "[ OK ] installed $UNIT"
echo "[ OK ] installed $RULE"
echo "[ OK ] plug-and-play enabled — plug a serial device and run 'nova peripheral status'"
echo "       (reconcile now: sudo nova peripheral reconcile)"
