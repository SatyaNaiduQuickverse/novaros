#!/bin/bash
# uninstall.sh — tear down a NovaROS install, in safe layers.
#
# Reverses what bootstrap.sh / provision.sh / install.sh set up. Layered so you
# can remove just the app, or go all the way to a clean host. Does NOT remove
# apt packages or the Docker engine (those are shared host infra — removing them
# is destructive and rarely what you want; do it by hand if you must).
#
# Usage (run as root):
#   sudo ./scripts/uninstall.sh                 # app: stop+remove containers, CLI symlinks
#   sudo ./scripts/uninstall.sh --images        # + remove built images (forces a rebuild next install)
#   sudo ./scripts/uninstall.sh --host          # + revert host config (VTX boot, udev, cellular profile, venv)
#   sudo ./scripts/uninstall.sh --repo          # + delete the cloned repo directory
#   sudo ./scripts/uninstall.sh --all           # everything above
#   add --yes to skip the confirmation prompt.
#
# Idempotent: safe to re-run; missing pieces are simply skipped.

set -u
case "${1:-}" in -h|--help) sed -n '2,20p' "$0"; exit 0 ;; esac
[ "$(id -u)" -eq 0 ] || { echo "uninstall: must run as root (sudo)"; exit 1; }

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DO_IMAGES=0; DO_HOST=0; DO_REPO=0; ASSUME_YES=0
for a in "$@"; do case "$a" in
  --images) DO_IMAGES=1 ;;
  --host)   DO_HOST=1 ;;
  --repo)   DO_REPO=1 ;;
  --all)    DO_IMAGES=1; DO_HOST=1; DO_REPO=1 ;;
  --yes|-y) ASSUME_YES=1 ;;
  -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
  *) echo "uninstall: unknown flag: $a"; exit 2 ;;
esac; done

ok(){ echo "[ OK ] $*"; }; warn(){ echo "[WARN] $*"; }; step(){ echo; echo "── $* ──"; }

echo "NovaROS uninstall  (repo=$REPO)"
echo "  containers+CLI : yes"
echo "  images         : $([ $DO_IMAGES = 1 ] && echo yes || echo no)"
echo "  host config    : $([ $DO_HOST = 1 ] && echo yes || echo no)"
echo "  delete repo    : $([ $DO_REPO = 1 ] && echo yes || echo no)"
if [ "$ASSUME_YES" != 1 ]; then
  printf "Proceed? [y/N] "; read -r ans </dev/tty 2>/dev/null || ans=n
  case "$ans" in y|Y|yes|YES) ;; *) echo "aborted"; exit 0 ;; esac
fi

# ── 1. containers — down every compose stack ───────────────────────────────
step "stopping containers"
for d in "$REPO" "$REPO/ros2" "$REPO/modules/elrs_telemetry" "$REPO/modules/drone_bridge"; do
  if [ -f "$d/docker-compose.yml" ]; then
    ( cd "$d" && docker compose down --remove-orphans >/dev/null 2>&1 ) && ok "down: $d" || warn "down skipped: $d"
  fi
done
# sweep any stragglers by name (e.g. vision started via up-with-vision)
for c in drone-control pi-cam vision-detect web-control elrs-telemetry elrs-producers drone-bridge novaros-mongodb; do
  if docker inspect "$c" >/dev/null 2>&1; then docker rm -f "$c" >/dev/null 2>&1 && ok "removed container: $c"; fi
done
# peripheral passthrough bridges (periph-*)
for c in $(docker ps -a --format '{{.Names}}' 2>/dev/null | grep '^periph-' || true); do
  docker rm -f "$c" >/dev/null 2>&1 && ok "removed bridge: $c"
done

# ── 2. CLI symlinks ────────────────────────────────────────────────────────
step "removing CLI entry points"
for l in /usr/local/bin/nova /usr/local/bin/novaros-env; do
  [ -L "$l" ] || [ -f "$l" ] && { rm -f "$l" && ok "removed $l"; } || true
done

# ── 3. images (opt-in) ─────────────────────────────────────────────────────
if [ "$DO_IMAGES" = 1 ]; then
  step "removing built images"
  imgs=$(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -E '^novaros/' )
  for i in $imgs; do docker rmi "$i" >/dev/null 2>&1 && ok "rmi $i" || warn "rmi skipped $i"; done
  for i in mongo:7.0; do docker rmi "$i" >/dev/null 2>&1 && ok "rmi $i" || true; done
  warn "kept base images (python:*, etc.) — shared; 'docker image prune -af' to reclaim"
fi

# ── 4. host config (opt-in) ────────────────────────────────────────────────
if [ "$DO_HOST" = 1 ]; then
  step "reverting host config"
  CFG=/boot/firmware/config.txt; CMD=/boot/firmware/cmdline.txt
  if [ -f "$CFG" ]; then
    for line in "dtoverlay=vc4-kms-v3d,composite" "enable_tvout=1" "sdtv_mode=2"; do
      if grep -qxF "$line" "$CFG"; then sed -i "\#^$(printf '%s' "$line" | sed 's/[#&/]/\\&/g')\$#d" "$CFG"; ok "removed from config.txt: $line"; fi
    done
  fi
  [ -f "$CMD" ] && grep -q 'video=Composite-1' "$CMD" && { sed -i 's# video=Composite-1:720x576i@50##' "$CMD"; ok "removed cmdline video=Composite-1"; }
  # udev ESP rule
  RULE=/etc/udev/rules.d/99-esp32-no-modemmanager.rules
  [ -f "$RULE" ] && { rm -f "$RULE"; udevadm control --reload-rules 2>/dev/null; ok "removed $RULE"; }
  # peripheral hot-plug (udev rule + systemd unit)
  PRULE=/etc/udev/rules.d/98-nova-peripherals.rules
  PUNIT=/etc/systemd/system/nova-peripheral-reconcile.service
  [ -f "$PRULE" ] && { rm -f "$PRULE"; udevadm control --reload-rules 2>/dev/null; ok "removed $PRULE"; }
  [ -f "$PUNIT" ] && { rm -f "$PUNIT"; systemctl daemon-reload 2>/dev/null; ok "removed $PUNIT"; }
  # cellular NM profile(s) (type gsm)
  if command -v nmcli >/dev/null; then
    gsm=$(nmcli -t -f NAME,TYPE connection show 2>/dev/null | awk -F: '$2=="gsm"{print $1}')
    for c in $gsm; do nmcli connection delete "$c" >/dev/null 2>&1 && ok "removed cellular profile: $c"; done
  fi
  # python venv
  [ -d /opt/novaros-env ] && { rm -rf /opt/novaros-env; ok "removed /opt/novaros-env"; }
  warn "VTX boot changes need a reboot to fully revert"
fi

# ── 5. repo (opt-in, last) ─────────────────────────────────────────────────
if [ "$DO_REPO" = 1 ]; then
  step "deleting repo"
  warn "removing $REPO in 2s (detached, so this script isn't pulled out from under itself)"
  setsid bash -c "sleep 2; rm -rf '$REPO'" >/dev/null 2>&1 &
  ok "scheduled repo removal: $REPO"
fi

echo
ok "uninstall complete"
echo "  (apt packages + Docker engine were intentionally left in place)"
