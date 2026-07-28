#!/bin/bash
# provision.sh — full single-shot provisioner for a Raspberry Pi 5.
#
# Wraps the EXISTING deploy flow (install.sh + the Makefile) without changing
# any of it. Runs everything end to end in one pass, then asks for a reboot.
# It does not modify how the app builds or runs — it only automates the manual
# steps documented in DEPLOY.md.
#
# Sequence:
#   1. host prep            ./install.sh            (apt, docker, etc.)
#   2. udev rules           scripts/install_udev_rules.sh   (ESP MM-ignore)
#   3. per-Pi hardware      scripts/configure_hardware.sh   (auto-detect ESP/cam)
#   4. VTX boot config      config.txt + cmdline.txt        (optional)
#   5. Hailo / vision       apt hailo-all + modprobe        (optional)
#   6. cellular uplink      pi_connectivity/install.sh      (optional)
#   7. preflight            make verify                     (advisory)
#   8. build images         make build                      (~25-40 min)
#   9. bring stack up       make up
#  10. reboot prompt        (stack already running; restart:unless-stopped)
#
# Flags (default = install everything):
#   --skip-host     don't run ./install.sh (host already prepped)
#   --no-vtx        skip analog-VTX boot config
#   --no-vision     skip Hailo NPU / vision
#   --no-cellular   skip cellular uplink
#   --carrier NAME  cellular carrier (default: jio)
#   --auto-reboot   reboot automatically at the end (default: prompt)
#
# Must run as root.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$HERE")"
cd "$REPO"

if [ -t 1 ]; then G="\033[0;32m"; Y="\033[1;33m"; R="\033[0;31m"; B="\033[0;34m"; C="\033[1;36m"; N="\033[0m"
else G=""; Y=""; R=""; B=""; C=""; N=""; fi
ok(){ printf "${G}[ OK ]${N} %s\n" "$*"; }
warn(){ printf "${Y}[WARN]${N} %s\n" "$*"; }
err(){ printf "${R}[FAIL]${N} %s\n" "$*" >&2; }
phase(){ printf "\n${C}═══ %s ═══${N}\n" "$*"; }

[ "$(id -u)" -eq 0 ] || { err "must run as root (sudo)"; exit 1; }

# ── flags ─────────────────────────────────────────────────────────────────
DO_HOST=1; DO_VTX=1; DO_VISION=1; DO_CELLULAR=1; CARRIER=jio; AUTO_REBOOT=0; DO_HOTPLUG=1
while [ $# -gt 0 ]; do case "$1" in
    --skip-host) DO_HOST=0;; --no-vtx) DO_VTX=0;; --no-vision) DO_VISION=0;;
    --no-cellular) DO_CELLULAR=0;; --carrier) CARRIER="$2"; shift;;
    --no-hotplug) DO_HOTPLUG=0;;
    --auto-reboot) AUTO_REBOOT=1;; *) warn "unknown flag: $1";;
esac; shift; done

FAILED=0

# ── 1. host prep ───────────────────────────────────────────────────────────
phase "1/9  host prep (install.sh)"
if [ "$DO_HOST" = 1 ]; then
    if bash "$REPO/install.sh"; then ok "host prep complete"
    else err "install.sh failed — see output above"; FAILED=1; fi
else ok "skipped (--skip-host)"; fi

# ── 2. udev rules ──────────────────────────────────────────────────────────
phase "2/9  udev rules"
bash "$HERE/install_udev_rules.sh" || warn "udev rule step had issues"

# ── 3. per-Pi hardware paths ───────────────────────────────────────────────
phase "3/9  per-Pi hardware auto-config"
bash "$HERE/configure_hardware.sh" || warn "hardware config had issues"

# per-unit config file (/etc/nova/unit.env) — the fleet keystone. Captures the
# per-drone values (ESP path, hostname, unique BLE name) so the committed codebase
# runs unchanged on every unit. Additive; nothing reads it until later phases.
phase "3b/9  per-unit config (/etc/nova/unit.env)"
bash "$HERE/gen_unit_env.sh" || warn "unit.env generation had issues"
# per-unit module env files (drone_bridge BLE name; mongo secret) from unit.env
bash "$HERE/gen_bridge_env.sh" || warn "bridge env generation had issues"
bash "$HERE/gen_mongo_secret.sh" || warn "mongo secret generation had issues"

# Unique hostname is OPT-IN (NOVA_SET_HOSTNAME=1) — it only touches a generic
# 'raspberrypi' and must run before cert generation so SANs pick up the new name.
if [ "${NOVA_SET_HOSTNAME:-0}" = 1 ]; then
    phase "3c/9  unique hostname (opt-in)"
    bash "$HERE/set_unit_hostname.sh" || warn "hostname step had issues"
fi

# ── 4. VTX boot config (optional) ──────────────────────────────────────────
# Uses the standalone enable_vtx.sh (same script used to enable VTX later).
# No --reboot here — the final reboot prompt at the end covers it.
phase "4/9  analog-VTX boot config"
if [ "$DO_VTX" = 1 ]; then
    bash "$HERE/enable_vtx.sh" || warn "VTX config step had issues"
else ok "skipped (--no-vtx)"; fi

# ── 5. Hailo / vision (optional) ───────────────────────────────────────────
# Uses the standalone enable_vision.sh (same script used to enable vision
# later). No --start here — vision stays opt-in; the image is still built in
# phase 8 and can be started with `make up-with-vision`.
phase "5/9  Hailo NPU / vision"
if [ "$DO_VISION" = 1 ]; then
    bash "$HERE/enable_vision.sh" || warn "vision/Hailo step skipped (no HAT or package unavailable)"
else ok "skipped (--no-vision)"; fi

# ── 6. cellular uplink (optional) ──────────────────────────────────────────
phase "6/9  cellular uplink (pi_connectivity)"
if [ "$DO_CELLULAR" = 1 ]; then
    apt-get install -y network-manager modemmanager >/dev/null 2>&1 || warn "could not ensure NetworkManager/ModemManager"
    systemctl enable --now NetworkManager ModemManager >/dev/null 2>&1 || true
    if command -v mmcli >/dev/null && mmcli -L 2>/dev/null | grep -q '/Modem/'; then
        if bash "$REPO/pi_connectivity/install.sh" "$CARRIER"; then ok "cellular uplink configured ($CARRIER)"
        else warn "cellular install reported issues (carrier=$CARRIER)"; fi
    else warn "no cellular modem detected — skipping pi_connectivity"; fi
else ok "skipped (--no-cellular)"; fi

# ── 7. preflight ───────────────────────────────────────────────────────────
phase "7/9  preflight (make verify)"
if make verify; then ok "preflight passed"
else warn "preflight reported failures (hardware not all present?) — continuing; containers auto-retry"; fi

# ── 8. build ───────────────────────────────────────────────────────────────
phase "8/9  build images (make build — long)"
if make build; then ok "images built"
else err "make build failed — cannot bring stack up"; FAILED=1; fi

# ── 8b. fresh-boot preconditions (P0) + native ELRS ────────────────────────
# These close the fresh-Pi failures: web runs open without a token; drone-control
# restart-loops under Enforce with no keystore. Native ELRS is the fleet default
# for the fast RF boot path — `make up` (phase 9) auto-skips the elrs container
# when the native service is active, so there is no double serial-open.
phase "8b/9  fresh-boot preconditions + native ELRS"
bash "$HERE/gen_web_token.sh" || warn "web token generation had issues"
if ! bash "$HERE/ensure_sros2_keystore.sh"; then
    warn "SROS2 keystore NOT ready — drone-control will restart-loop under Enforce"
    warn "  deliver a fleet keystore (NOVA_SROS2_SRC=...) or bake it into the image"
fi
if bash "$HERE/install_elrs_native.sh" setup; then ok "native ELRS active (fast RF boot path)"
else warn "native ELRS setup failed — falling back to the elrs container via make up"; fi

# ── 9. up ──────────────────────────────────────────────────────────────────
phase "9/9  bring stack up (make up)"
if [ "$FAILED" = 0 ]; then
    if make up; then ok "stack up"; else err "make up failed"; FAILED=1; fi
else warn "skipping 'make up' due to earlier failure"; fi

# fresh-boot readiness gate (advisory) — proves the P0 preconditions are met.
bash "$HERE/fleet_preflight.sh" || warn "fleet preflight reported issues (see above)"

# ── nova CLI on PATH ────────────────────────────────────────────────────────
# Symlink the operator CLI so `nova ...` works system-wide (idempotent).
if ln -sf "$REPO/cli/nova" /usr/local/bin/nova 2>/dev/null; then
    ok "nova CLI installed → /usr/local/bin/nova (try: nova doctor)"
else warn "could not symlink nova CLI (run: sudo ln -sf $REPO/cli/nova /usr/local/bin/nova)"; fi

# ── peripheral hot-plug (plug a device → it appears; opt out with --no-hotplug) ─
if [ "$DO_HOTPLUG" = 1 ]; then
    bash "$HERE/install_peripheral_manager.sh" >/dev/null 2>&1 \
        && ok "peripheral hot-plug enabled (plug a serial device → 'nova peripheral status')" \
        || warn "hot-plug install skipped (run later: sudo ./scripts/install_peripheral_manager.sh)"
fi

# ── done ───────────────────────────────────────────────────────────────────
phase "summary"
make ps 2>/dev/null || true
echo ""
if [ "$FAILED" = 0 ]; then
    ok "provisioning complete — stack is running"
    echo ""
    echo "  • Vision (Hailo) is built but opt-in: 'make up-with-vision' to start it (thermal)."
    echo "  • A reboot is recommended now: applies docker-group membership + boot config."
    echo "    The stack auto-restarts after reboot (restart: unless-stopped)."
    echo "  • Operator CLI: 'nova doctor' (health+remedies), 'nova hw detect', 'nova status'."
    if [ "$AUTO_REBOOT" = 1 ]; then warn "rebooting in 5s (--auto-reboot)"; sleep 5; reboot
    else echo ""; printf "  ${C}Reboot now? run: sudo reboot${N}\n"; fi
    exit 0
else
    err "provisioning finished with failures — review the phases above"
    exit 1
fi
