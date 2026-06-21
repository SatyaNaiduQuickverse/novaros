#!/bin/bash
# cli/lib/registry.sh — SINGLE SOURCE OF TRUTH for the nova CLI.
#
# Declare every service and peripheral ONCE here. doctor / status / hw / fix
# all iterate these arrays, so adding a new service or device = one line here
# and it automatically appears in every tool (no coverage drift).
#
# Pure data — no logic. Pipe-delimited fields (names never contain '|').

# ── SERVICES ────────────────────────────────────────────────────────────
# fields: key | container | port | health_path | restart_hint
# health_path '-' = no HTTP probe (check container only)
NOVA_SERVICES=(
  "drone-control|drone-control|8080|/telemetry|docker restart drone-control"
  "elrs|elrs-telemetry|5003|/stats|docker restart elrs-telemetry"
  "producers|elrs-producers|-|-|docker restart elrs-producers"
  "translator|drone-bridge|5004|/healthz|docker restart drone-bridge"
  "web|web-control|5000|/|docker restart web-control"
  "vision|vision-detect|8081|/state|make up-with-vision"
  "mongo|novaros-mongodb|27017|-|docker restart novaros-mongodb"
)

# Production services that 'make up' starts (vision is opt-in, mongo via root compose).
NOVA_PROD_CONTAINERS=(drone-control elrs-telemetry elrs-producers drone-bridge web-control novaros-mongodb)

# Opt-in services — down is NORMAL, not a failure (started on demand).
#   vision: thermal-heavy, started with 'make up-with-vision'.
NOVA_OPTIONAL_SERVICES=(vision)

# ── PERIPHERALS ─────────────────────────────────────────────────────────
# fields: key | kind | signature | enable_or_config_hint | fix_hint
#   kind: serial  (match in /dev/serial/by-id)
#         v4l     (match in /dev/v4l/by-id)
#         devnode (a /dev path exists)
#         mmcli   (a cellular modem registered)
#         drm     (a /sys/class/drm connector)
NOVA_PERIPHERALS=(
  "fc|serial|CubeOrange|Pixhawk1|MicoAir743v2|auto (entrypoint glob — no edit)|nova fix mavros"
  "esp|serial|Espressif|nova hw config|nova fix esp"
  "cam-front|v4l|Sonix|Lenovo|nova hw config|reseat the front USB camera"
  "modem|mmcli|-|nova hw enable cellular|nova fix modem"
  "hailo|devnode|/dev/hailo0|nova hw enable vision|seat the Hailo HAT then reboot"
  "vtx|drm|Composite|nova hw enable vtx|sudo reboot (after enable)"
)

# ── PERIPHERAL CATALOG (pluggable devices — the manifest) ───────────────────
# Config-as-data: one row per supported device TYPE. Adding support for a new
# device is (usually) adding a row here — not writing code. `nova peripheral`
# reads this to classify whatever is plugged in.
#
# fields: key | bus | match | protocol | driver | tier | safety | description
#   bus      : usb-serial | usb-video | uart | can | i2c | gpio
#   match    : comma-separated substrings matched (case-insensitive) against the
#              device's /dev/.../by-id name; '.*' = catch-all (lowest priority)
#   protocol : crsf | sbus | mavlink | mavlink-gimbal | nmea | uvc | raw | ...
#   driver   : none           = handled by the Cube/MAVROS (Tier 1, FC→Pi)
#              builtin:<name>  = an existing NovaROS service already handles it
#              generic         = the generic serial passthrough driver (Tier 2)
#              driver:<name>   = a dedicated driver container (Tier 3)
#   tier     : 1 (out-of-box) | 2 (generic passthrough, config-only) | 3 (driver)
#   safety   : passive | actuated   (actuated → confirmation/arming gate)
#
# Order matters: most-specific first, the '.*' generic catch-all LAST.
NOVA_PERIPHERAL_CATALOG=(
  "fc|usb-serial|ArduPilot,Pixhawk,CubeOrange,MicoAir|mavlink|builtin:mavros|1|passive|Flight controller (via MAVROS)"
  "elrs|usb-serial|Espressif|crsf|builtin:elrs-telemetry|1|passive|ELRS/CRSF bridge (ESP32)"
  "modem|usb-serial|SimTech,SimCom,Quectel|qmi/at|builtin:modemmanager|1|passive|LTE/4G/5G modem"
  "gps|usb-serial|u-blox,ublox,GNSS,GPS|nmea|generic|2|passive|USB GPS/GNSS (NMEA)"
  "gimbal-storm32|usb-serial|STorM32,OlliW|mavlink-gimbal|none|1|actuated|STorM32 MAVLink gimbal (via FC)"
  "gimbal-siyi|usb-serial|SIYI|siyi|driver:gimbal-siyi|3|actuated|SIYI gimbal/camera block"
  "camera-uvc|usb-video|.*|uvc|builtin:camera|1|passive|USB UVC camera"
  "serial-generic|usb-serial|.*|raw|generic|2|passive|Any serial/USB device (raw passthrough)"
)

# ── BACKENDS (where the real logic lives — the CLI only calls these) ─────
# Tailscale IP is auto-detected per-Pi (`tailscale ip -4`); this is only a
# fallback if the tailscale CLI isn't present.
NOVA_INTERNET_TAILSCALE_IP="${NOVA_INTERNET_TAILSCALE_IP:-}"
NOVA_WEB_PORT="5000"
