#!/bin/bash
# install_elrs_native.sh — run the ELRS bridge as native systemd services
# instead of Docker, to cut ~10s of dockerd startup latency off the RF path.
#
# Mirrors the repo's one real unit-install recipe (scripts/install_peripheral_
# manager.sh): heredoc units that reference repo code IN PLACE (nothing copied
# out), installed to /etc/systemd/system. Unlike that oneshot example these are
# long-lived daemons: Restart=always + WantedBy=multi-user.target.
#
# RF behaviour is byte-identical to the container (same python/pyserial/mux/
# 200Hz bucket/50Hz keeper). Compose + prebuilt images stay on disk as rollback.
#
# Actions:
#   install    (default) write units + daemon-reload. Does NOT start them, so the
#              running container keeps owning the serial. Safe to run anytime.
#   cutover    stop the elrs containers (releases the serial) then enable+start
#              the native units. THE serial must have exactly one owner — this is
#              the only safe order. Validates the link came back.
#   rollback   stop+disable native units, `docker compose up -d` the containers.
#   uninstall  stop+disable+remove the native units (leaves containers as-is).
#
# Usage: sudo ./scripts/install_elrs_native.sh [install|cutover|rollback|uninstall]

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$HERE")"
ELRS_DIR="$REPO/modules/elrs_telemetry"
VENV="/opt/elrs-venv/bin/python"
UNIT_T="/etc/systemd/system/elrs-telemetry.service"
UNIT_P="/etc/systemd/system/elrs-producers.service"
ACTION="${1:-install}"

if [ -t 1 ]; then G="\033[0;32m"; Y="\033[1;33m"; R="\033[0;31m"; B="\033[0;34m"; N="\033[0m"
else G=""; Y=""; R=""; B=""; N=""; fi
ok(){ printf "${G}[ OK ]${N} %s\n" "$*"; }
warn(){ printf "${Y}[WARN]${N} %s\n" "$*"; }
err(){ printf "${R}[FAIL]${N} %s\n" "$*" >&2; }
step(){ printf "\n${B}── %s ──${N}\n" "$*"; }
[ "$(id -u)" = "0" ] || { err "run as root (sudo)"; exit 1; }

write_units(){
    cat > "$UNIT_T" <<EOF
[Unit]
Description=NovaROS ELRS telemetry bridge (native)
Documentation=file://$REPO/docs/FLEET_PROVISIONING_AND_BOOT.md
After=network.target

[Service]
Type=simple
WorkingDirectory=$ELRS_DIR
EnvironmentFile=/etc/nova/elrs.env
ExecStart=$VENV -u $ELRS_DIR/service.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
    cat > "$UNIT_P" <<EOF
[Unit]
Description=NovaROS ELRS telemetry producers (native)
After=elrs-telemetry.service
Wants=elrs-telemetry.service

[Service]
Type=simple
WorkingDirectory=$ELRS_DIR/tools
EnvironmentFile=/etc/nova/producers.env
ExecStart=$VENV -u $ELRS_DIR/tools/run_producers.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    ok "wrote $UNIT_T"; ok "wrote $UNIT_P"; ok "daemon-reload"
}

preflight(){
    local bad=0
    [ -x "$VENV" ] || { err "venv missing: $VENV (run FLEET-5 / gen the venv)"; bad=1; }
    [ -f /etc/nova/elrs.env ] || { err "/etc/nova/elrs.env missing (run scripts/gen_elrs_env.sh)"; bad=1; }
    [ -f /etc/nova/producers.env ] || { err "/etc/nova/producers.env missing (run scripts/gen_elrs_env.sh)"; bad=1; }
    [ -f "$ELRS_DIR/service.py" ] || { err "service.py missing at $ELRS_DIR"; bad=1; }
    return $bad
}

link_ok(){ # [DOWNLINK REMOVED] uplink-only: serial up + reader receiving (bytes_in moving)
    local a b
    a=$(curl -s -m3 http://127.0.0.1:5003/stats | python3 -c 'import sys,json;print(json.load(sys.stdin).get("bytes_in",0))' 2>/dev/null || echo 0)
    sleep 3
    b=$(curl -s -m3 http://127.0.0.1:5003/stats | python3 -c 'import sys,json;print(json.load(sys.stdin).get("bytes_in",0))' 2>/dev/null || echo 0)
    local ser; ser=$(curl -s -m3 http://127.0.0.1:5003/stats | python3 -c 'import sys,json;print(json.load(sys.stdin).get("serial_connected"))' 2>/dev/null || echo None)
    echo "  serial=$ser  bytes_in Δ=$((b-a))/3s (uplink reader)"
    [ "$ser" = "True" ] && [ "$((b-a))" -gt 0 ]
}

case "$ACTION" in
setup)
    # Full native bring-up for provisioning: venv + deps + env files + units +
    # enable+start. Idempotent. Assumes no elrs container is running (fresh Pi);
    # on a unit already running the container use `cutover` instead.
    step "native ELRS setup (venv + deps + env + units + activate)"
    if [ ! -x "$VENV" ]; then
        python3 -m venv /opt/elrs-venv || { err "venv create failed"; exit 1; }
        /opt/elrs-venv/bin/pip install --quiet --disable-pip-version-check \
            pyserial==3.5 flask==3.0.3 flask-sock==0.7.0 simple-websocket==1.0.0 \
            || { err "pip install failed"; exit 1; }
        ok "created /opt/elrs-venv + deps"
    else ok "venv present ($VENV)"; fi
    bash "$HERE/gen_elrs_env.sh" >/dev/null 2>&1 || { err "gen_elrs_env failed"; exit 1; }
    ok "env files generated"
    preflight || { err "preflight failed"; exit 1; }
    write_units
    systemctl enable --now elrs-telemetry.service
    # [DOWNLINK REMOVED 2026-07-29] uplink-only — elrs-producers (downlink Tx feed) NOT enabled
    step "validating"
    if link_ok; then ok "native ELRS active + uplink reader healthy"
    else warn "native ELRS started; link not confirmed (ok if ESP/ground not present yet)"; fi
    ;;
install)
    step "install native ELRS units (no start)"
    preflight || { err "preflight failed — fix the above, not starting"; exit 1; }
    write_units
    ok "units installed but NOT started (container still owns the serial)"
    warn "to activate: sudo $0 cutover   (briefly drops the RF link)"
    ;;
cutover)
    step "CUTOVER: container → native (releases + regrabs the serial)"
    preflight || { err "preflight failed — aborting cutover"; exit 1; }
    write_units
    warn "stopping elrs containers (RF link drops briefly)…"
    ( cd "$ELRS_DIR" && docker compose down ) || { err "docker compose down failed"; exit 1; }
    sleep 2
    systemctl enable --now elrs-telemetry.service
    # [DOWNLINK REMOVED 2026-07-29] uplink-only — elrs-producers NOT enabled
    step "validating native link"
    if link_ok; then ok "NATIVE ELRS LINK UP (serial connected, uplink reader alive)"
    else err "native link NOT healthy — consider: sudo $0 rollback"; exit 2; fi
    ;;
rollback)
    step "ROLLBACK: native → container"
    systemctl disable --now elrs-producers.service 2>/dev/null || true
    systemctl disable --now elrs-telemetry.service 2>/dev/null || true
    sleep 2
    ( cd "$ELRS_DIR" && docker compose up -d ) || { err "docker compose up failed"; exit 1; }
    sleep 8
    step "validating container link"
    if link_ok; then ok "CONTAINER ELRS LINK RESTORED"; else err "container link not healthy yet — check docker logs"; exit 2; fi
    ;;
uninstall)
    step "uninstall native ELRS units"
    systemctl disable --now elrs-producers.service 2>/dev/null || true
    systemctl disable --now elrs-telemetry.service 2>/dev/null || true
    rm -f "$UNIT_T" "$UNIT_P"
    systemctl daemon-reload
    ok "removed native units + daemon-reload (containers untouched)"
    ;;
*)
    err "unknown action: $ACTION (setup|install|cutover|rollback|uninstall)"; exit 1;;
esac
