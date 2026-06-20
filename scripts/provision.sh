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
DO_HOST=1; DO_VTX=1; DO_VISION=1; DO_CELLULAR=1; CARRIER=jio; AUTO_REBOOT=0
while [ $# -gt 0 ]; do case "$1" in
    --skip-host) DO_HOST=0;; --no-vtx) DO_VTX=0;; --no-vision) DO_VISION=0;;
    --no-cellular) DO_CELLULAR=0;; --carrier) CARRIER="$2"; shift;;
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

# ── 4. VTX boot config (optional) ──────────────────────────────────────────
phase "4/9  analog-VTX boot config"
CFG=/boot/firmware/config.txt; CMD=/boot/firmware/cmdline.txt
if [ "$DO_VTX" = 1 ] && [ -f "$CFG" ] && [ -f "$CMD" ]; then
    changed=0
    for line in "dtoverlay=vc4-kms-v3d,composite" "enable_tvout=1" "sdtv_mode=2"; do
        grep -qxF "$line" "$CFG" || { printf '%s\n' "$line" >> "$CFG"; changed=1; }
    done
    if ! grep -q 'video=Composite-1' "$CMD"; then
        sed -i 's#$# video=Composite-1:720x576i@50#' "$CMD"; changed=1
    fi
    [ "$changed" = 1 ] && ok "VTX boot config written (active after reboot)" || ok "VTX boot config already present"
elif [ "$DO_VTX" = 0 ]; then ok "skipped (--no-vtx)"
else warn "boot config files not found — skipping VTX"; fi

# ── 5. Hailo / vision (optional) ───────────────────────────────────────────
phase "5/9  Hailo NPU / vision"
if [ "$DO_VISION" = 1 ]; then
    if apt-get install -y hailo-all >/dev/null 2>&1; then
        modprobe hailo_pci 2>/dev/null
        if lsmod | grep -q '^hailo_pci'; then ok "Hailo driver loaded ($(ls /dev/hailo0 2>/dev/null || echo 'no /dev/hailo0 yet'))"
        else warn "hailo-all installed but hailo_pci not loaded (HAT not present? loads after reboot)"; fi
    else warn "hailo-all not installable here — skipping vision (no HAT or package unavailable)"; fi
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

# ── 9. up ──────────────────────────────────────────────────────────────────
phase "9/9  bring stack up (make up)"
if [ "$FAILED" = 0 ]; then
    if make up; then ok "stack up"; else err "make up failed"; FAILED=1; fi
else warn "skipping 'make up' due to earlier failure"; fi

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
    echo "  • Health check any time: ./scripts/system_health.sh"
    if [ "$AUTO_REBOOT" = 1 ]; then warn "rebooting in 5s (--auto-reboot)"; sleep 5; reboot
    else echo ""; printf "  ${C}Reboot now? run: sudo reboot${N}\n"; fi
    exit 0
else
    err "provisioning finished with failures — review the phases above"
    exit 1
fi
