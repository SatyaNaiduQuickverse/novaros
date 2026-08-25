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
  # [DOWNLINK REMOVED 2026-07-29] elrs-producers (downlink Tx feed) removed — uplink-only.
  # "producers|elrs-producers|-|-|docker restart elrs-producers"
  "translator|drone-bridge|5004|/healthz|docker restart drone-bridge"
  "web|web-control|5000|/|docker restart web-control"
  "vision|vision-detect|8081|/state|make up-with-vision"
  "mongo|novaros-mongodb|27017|-|docker restart novaros-mongodb"
)

# Production services that 'make up' starts (vision is opt-in, mongo via root compose).
# [DOWNLINK REMOVED 2026-07-29] elrs-producers dropped (uplink-only). elrs-telemetry is native systemd.
NOVA_PROD_CONTAINERS=(drone-control elrs-telemetry drone-bridge web-control novaros-mongodb)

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

# ── PERIPHERAL CATALOG ──────────────────────────────────────────────────────
# Moved to a neutral, language-agnostic manifest: cli/lib/peripherals.json
# (read by BOTH the bash CLI and the python peripheral manager). Add a device
# type = add a row there. See docs/PERIPHERALS.md.

# ── BACKENDS (where the real logic lives — the CLI only calls these) ─────
# Tailscale IP is auto-detected per-Pi (`tailscale ip -4`); this is only a
# fallback if the tailscale CLI isn't present.
NOVA_INTERNET_TAILSCALE_IP="${NOVA_INTERNET_TAILSCALE_IP:-}"
NOVA_WEB_PORT="5000"
