#!/bin/bash
# fleet_preflight.sh — one go/no-go gate that a fresh drone is provisioned enough
# to boot the production stack CLEAN (no silent restart-loops).
#
# Asserts the per-unit + P0 preconditions that, if missing, cause the classic
# fresh-Pi failures:
#   - /etc/nova/unit.env        (per-unit config; FLEET-1)
#   - /etc/drone/web/api.token  (web auth; FLEET-2) — web runs open without it
#   - /etc/drone/sros2 keystore (SROS2 Enforce; FLEET-3) — drone-control loops
#     without it
#   - ESP serial device present (RF bridge) — WARN only (hardware/hot-plug)
#
# Exit 0 = ready to boot the stack. Exit 1 = a P0 blocker is missing (do NOT
# expect a clean boot). Designed to run at the end of provisioning and any time
# via `nova doctor`-style checks.
#
# Usage: sudo ./scripts/fleet_preflight.sh   (needs root to read the keystore key)

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ -t 1 ]; then G="\033[0;32m"; Y="\033[1;33m"; R="\033[0;31m"; B="\033[0;34m"; N="\033[0m"
else G=""; Y=""; R=""; B=""; N=""; fi
ok(){ printf "${G}[ OK ]${N} %s\n" "$*"; }
warn(){ printf "${Y}[WARN]${N} %s\n" "$*"; }
err(){ printf "${R}[FAIL]${N} %s\n" "$*"; }
step(){ printf "\n${B}── %s ──${N}\n" "$*"; }

FAIL=0
UNIT_ENV="${NOVA_UNIT_ENV:-/etc/nova/unit.env}"
WEB_TOKEN="${WEB_TOKEN_FILE:-/etc/drone/web/api.token}"

step "1/4 per-unit config ($UNIT_ENV)"
if [ -s "$UNIT_ENV" ]; then
    esp=$(sed -n -E 's/^NOVA_ESP_DEVICE=(.*)$/\1/p' "$UNIT_ENV" | head -1)
    ble=$(sed -n -E 's/^NOVA_BLE_NAME=(.*)$/\1/p' "$UNIT_ENV" | head -1)
    ok "unit.env present (BLE=$ble)"
    [ -n "$esp" ] || { warn "NOVA_ESP_DEVICE is blank (run configure_hardware / nova fix esp)"; }
else
    err "unit.env MISSING — run scripts/gen_unit_env.sh"; FAIL=1; esp=""
fi

step "2/4 web API token ($WEB_TOKEN)"
if [ -s "$WEB_TOKEN" ]; then
    perm=$(stat -c '%a' "$WEB_TOKEN" 2>/dev/null)
    ok "web token present (perms $perm)"
    [ "$perm" = "600" ] || warn "web token perms are $perm (expected 600)"
else
    err "web token MISSING — run scripts/gen_web_token.sh (web would run OPEN)"; FAIL=1
fi

step "3/4 SROS2 keystore (Enforce gate)"
if [ -x "$HERE/ensure_sros2_keystore.sh" ]; then
    if "$HERE/ensure_sros2_keystore.sh" >/dev/null 2>&1; then
        ok "SROS2 keystore valid — drone-control can boot under Enforce"
    else
        err "SROS2 keystore INVALID/MISSING — drone-control will restart-loop"
        err "  fix: scripts/ensure_sros2_keystore.sh (deliver a fleet keystore)"; FAIL=1
    fi
else
    warn "ensure_sros2_keystore.sh not found — cannot verify keystore"
fi

step "4/4 ESP RF bridge device (WARN only — hot-pluggable)"
if [ -n "${esp:-}" ] && [ -e "$esp" ]; then
    ok "ESP present at $esp"
elif ls /dev/serial/by-id/ 2>/dev/null | grep -qi Espressif; then
    ok "ESP present on bus (unit.env path may need refresh via nova fix esp)"
else
    warn "no ESP on the bus now — RF bridge down until connected (not a boot blocker)"
fi

step "verdict"
if [ "$FAIL" = "0" ]; then
    ok "PREFLIGHT PASS — fresh-boot preconditions met"
    exit 0
else
    err "PREFLIGHT FAIL — fix the P0 blocker(s) above before trusting a clean boot"
    exit 1
fi
