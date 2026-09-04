#!/bin/bash
# Production entrypoint for drone-control container.
#
# Supervises two long-running processes — mavros_node and the FastAPI
# api_gateway — as a single unit. If either one dies, the entrypoint
# tears down its peer and exits, and Docker's restart policy
# (`restart: unless-stopped`) brings the whole container back cleanly.
#
# This replaces the previous unsupervised pattern:
#   ros2 run mavros mavros_node ... &
#   sleep 5 && python3 api_gateway.py
# which left mavros_node as an unmonitored background job — when it
# crashed (e.g. during an FC reboot reconnect storm), the container
# stayed up but with a dead MAVROS, breaking every service call.

# NOTE: do not use `set -u` — the ROS setup script references several
# unset AMENT_* variables and would abort under nounset.
source /opt/ros/humble/setup.bash

# MAVROS_REQUIRED (default=1): when 0, run api_gateway alone — useful
# during development when the FC isn't plugged in (composite-out / VTX /
# camera work). Production should leave it unset or set to 1 so a missing
# FC fails loudly via the Docker restart cycle.
MAVROS_REQUIRED="${MAVROS_REQUIRED:-1}"

if [ "$MAVROS_REQUIRED" = "0" ]; then
    echo "[entrypoint] MAVROS_REQUIRED=0 — skipping FC + MAVROS, running api_gateway alone"
    exec python3 /ros2_ws/src/drone_control/drone_control/api_gateway.py
fi

# Resolve the FC device. Supports Pixhawk 2.4.8 (ArduPilot generic
# descriptor) and CubeOrange+ (CubePilot descriptor); picks the first
# match. The `-if00` suffix is the MAVLink data port. We retry briefly
# so a USB hiccup or bootloader→firmware transition doesn't fail the
# container before the FC has finished enumerating.
shopt -s nullglob
FC_DEV=""
for _ in $(seq 1 15); do
    matches=(
        /dev/serial/by-id/usb-CubePilot_CubeOrange+*-if00
        /dev/serial/by-id/usb-ArduPilot_Pixhawk1*-if00
        /dev/serial/by-id/usb-ArduPilot_MicoAir743v2*-if00
        # Fleet catch-all: any ArduPilot/CubePilot board (Crossflight, etc.).
        # ESP (usb-Espressif_*) and SIM7600 (usb-SimTech_*) never match these,
        # so this is safe against grabbing a non-FC serial device.
        /dev/serial/by-id/usb-ArduPilot_*-if00
        /dev/serial/by-id/usb-CubePilot_*-if00
    )
    if [ ${#matches[@]} -gt 0 ]; then
        FC_DEV="${matches[0]}"
        break
    fi
    sleep 1
done
shopt -u nullglob
if [ -z "$FC_DEV" ]; then
    echo "[entrypoint] ERROR: no flight controller at /dev/serial/by-id/" >&2
    exit 1
fi

echo "[entrypoint] starting mavros_node (fc=$FC_DEV)"
ros2 run mavros mavros_node --ros-args \
    -p fcu_url:=serial://"$FC_DEV":115200 \
    -p system_id:=255 &
MAVROS_PID=$!

# Let MAVROS register on the ROS graph before the api_gateway opens its
# subscriptions and service clients against it.
sleep 5

echo "[entrypoint] starting api_gateway (mavros pid=$MAVROS_PID)"
python3 /ros2_ws/src/drone_control/drone_control/api_gateway.py &
API_PID=$!

# --- FC-link watchdog (field auto-recovery) ----------------------------------
# The startup FC scan above runs ONCE. In the field the operator has no shell:
# they may power on before/after the FC, attach a DIFFERENT ArduPilot board, or
# hit a USB re-enumeration (vibration/glitch) — and MAVROS does not reliably
# reopen the port after the device path changes. Any of those can otherwise
# leave the link stuck (API up, FC disconnected) with no way back but a manual
# restart. This watchdog recycles the container (via `restart: unless-stopped`)
# after a SUSTAINED MAVROS disconnect, so a fresh scan re-selects and reopens
# whatever ArduPilot board is present — no shell needed.
#
# Thresholds sit far above a normal in-flight FC reboot (~20s, used by
# calibration/reboot_fc) so those are never interrupted. Recycling only
# re-establishes the Pi<->FC software link; it never commands the vehicle, so
# it is safe even mid-flight (the FC flies on its own failsafe regardless).
FC_WD_GRACE="${FC_WATCHDOG_GRACE:-60}"      # s to let the initial link settle
FC_WD_DISC="${FC_WATCHDOG_DISCONNECT:-90}"  # s of continuous disconnect -> recycle
fc_connected() {
    # api_gateway mirrors /mavros/state (1 Hz, authoritative). Exit 0 = linked.
    python3 -c "import urllib.request,json,sys; d=json.load(urllib.request.urlopen('http://127.0.0.1:8080/telemetry',timeout=2)); sys.exit(0 if d.get('state',{}).get('connected') else 1)" 2>/dev/null
}
(
    sleep "$FC_WD_GRACE"
    disc_since=0
    while kill -0 "$MAVROS_PID" 2>/dev/null && kill -0 "$API_PID" 2>/dev/null; do
        if fc_connected; then
            disc_since=0
        else
            now=$(date +%s)
            [ "$disc_since" -eq 0 ] && disc_since="$now"
            if [ $(( now - disc_since )) -ge "$FC_WD_DISC" ]; then
                echo "[entrypoint] WATCHDOG: MAVROS disconnected >= ${FC_WD_DISC}s — recycling to re-scan/reopen the FC" >&2
                kill "$MAVROS_PID" "$API_PID" 2>/dev/null
                exit 0
            fi
        fi
        sleep 10
    done
) &
WATCHDOG_PID=$!
echo "[entrypoint] FC watchdog armed (grace=${FC_WD_GRACE}s disconnect=${FC_WD_DISC}s pid=$WATCHDOG_PID)"

# Forward SIGTERM/SIGINT (e.g. from `docker stop`) to all children so the
# container shuts down promptly instead of waiting for the grace timeout.
trap 'echo "[entrypoint] forwarding shutdown"; kill -TERM "$MAVROS_PID" "$API_PID" "$WATCHDOG_PID" 2>/dev/null' TERM INT

echo "[entrypoint] supervising (mavros=$MAVROS_PID api=$API_PID watchdog=$WATCHDOG_PID)"

# Block until either child terminates.
wait -n "$MAVROS_PID" "$API_PID"
EXIT_CODE=$?

if ! kill -0 "$MAVROS_PID" 2>/dev/null; then
    DEAD="mavros_node"
elif ! kill -0 "$API_PID" 2>/dev/null; then
    DEAD="api_gateway"
else
    DEAD="unknown"
fi
echo "[entrypoint] $DEAD exited (code=$EXIT_CODE) — tearing down peer"

kill "$MAVROS_PID" "$API_PID" "$WATCHDOG_PID" 2>/dev/null || true
sleep 1
kill -9 "$MAVROS_PID" "$API_PID" "$WATCHDOG_PID" 2>/dev/null || true

exit "$EXIT_CODE"
