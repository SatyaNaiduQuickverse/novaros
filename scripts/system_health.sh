#!/bin/bash
# system_health.sh — one-shot health check for the NovaROS drone stack.
#
# Verifies the full control + telemetry chain in one pass:
#   containers · flight controller (MAVROS) · ELRS uplink & downlink ·
#   CRSF→MAVROS translator · internet-control (web) dashboard · USB devices
#
# Usage:
#   ./scripts/system_health.sh           # full check, human-readable
#   ./scripts/system_health.sh --quiet   # only the summary line
#   watch -n2 ./scripts/system_health.sh # live monitor
#
# Exit code: 0 if every CRITICAL check passes, 1 if any critical check FAILs.
# WARN items (e.g. marginal RF link) do NOT fail the exit — they're advisories.
#
# Pure bash + curl + python3 (for JSON). No jq dependency.

set -u
QUIET=0; [ "${1:-}" = "--quiet" ] && QUIET=1

# ── Config ───────────────────────────────────────────────────────────────
DRONE_API="http://localhost:8080"          # drone-control (MAVROS + FastAPI)
ELRS_API="http://localhost:5003"           # elrs-telemetry daemon
TRANS_API="http://localhost:5004"          # drone-bridge translator debug
WEB_API="http://localhost:5000"            # web-control dashboard
# internet path (Tailscale) — auto-detected per unit, override with TAILSCALE_IP=...
TAILSCALE_IP="${TAILSCALE_IP:-$(tailscale ip -4 2>/dev/null | head -1)}"
CONTAINERS=(drone-control drone-bridge elrs-telemetry elrs-producers web-control)
# RF link-quality thresholds (uplink LQ %, ExpressLRS)
LQ_WARN=60      # below this = WARN (margin getting thin)
LQ_FAIL=15      # below this = FAIL (link effectively down)

# ── Output helpers ───────────────────────────────────────────────────────
if [ -t 1 ]; then G="\033[0;32m"; Y="\033[1;33m"; R="\033[0;31m"; B="\033[0;34m"; N="\033[0m"
else G=""; Y=""; R=""; N=""; B=""; fi
pass=0; warn=0; fail=0
P(){ [ "$QUIET" = 1 ] || printf "  ${G}[PASS]${N} %s\n" "$1"; pass=$((pass+1)); }
W(){ [ "$QUIET" = 1 ] || printf "  ${Y}[WARN]${N} %s\n" "$1"; warn=$((warn+1)); }
F(){ printf "  ${R}[FAIL]${N} %s\n" "$1" >&2; fail=$((fail+1)); }
H(){ [ "$QUIET" = 1 ] || printf "\n${B}── %s ──${N}\n" "$1"; }

# Fetch a JSON URL and evaluate a python expression against parsed dict `d`.
# Prints the result, or empty on failure.
jget(){ # $1=url  $2=python-expr
    curl -s -m 4 "$1" 2>/dev/null | python3 -c "
import sys,json
try: d=json.load(sys.stdin)
except Exception: sys.exit(1)
try: print($2)
except Exception: sys.exit(1)
" 2>/dev/null
}

# ── 1. Containers ────────────────────────────────────────────────────────
H "containers"
for c in "${CONTAINERS[@]}"; do
    st=$(docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null)
    if [ "$st" = "running" ]; then P "$c running"
    else F "$c is '${st:-absent}' (expected running)"; fi
done

# ── 2. Flight controller (MAVROS via drone-control) ──────────────────────
H "flight controller"
conn=$(jget "$DRONE_API/telemetry" "d['state']['connected']")
if [ "$conn" = "True" ]; then
    armed=$(jget "$DRONE_API/telemetry" "d['state']['armed']")
    mode=$(jget "$DRONE_API/telemetry" "d['state']['mode']")
    P "FC connected (mode=$mode armed=$armed)"
elif [ -z "$conn" ]; then F "drone-control API not responding ($DRONE_API)"
else F "FC NOT connected to MAVROS"; fi

# ── 3. ELRS uplink (ground → drone Rx) ───────────────────────────────────
H "ELRS uplink"
serial=$(jget "$ELRS_API/state" "d['serial_connected']")
if [ "$serial" = "True" ]; then
    P "ESP serial connected"
    lq=$(jget   "$ELRS_API/state" "d['link']['uplink_lq']")
    rssi=$(jget "$ELRS_API/state" "f\"{d['link']['uplink_rssi_ant1']}/{d['link']['uplink_rssi_ant2']}\"")
    hz=$(jget   "$ELRS_API/state" "round(d.get('uplink_hz',0),1)")
    age=$(jget  "$ELRS_API/state" "d.get('channels_age_ms')")
    bad=$(jget  "$ELRS_API/state" "d.get('mux_bad_sync')")
    [ "${bad:-0}" = "0" ] && P "mux bad_sync=0 (clean decode)" || W "mux bad_sync=$bad (protocol desync)"
    if [[ "$lq" =~ ^[0-9]+$ ]]; then
        if   [ "$lq" -lt "$LQ_FAIL" ]; then F "uplink LQ=$lq% (link down) rssi=$rssi hz=$hz"
        elif [ "$lq" -lt "$LQ_WARN" ]; then W "uplink LQ=$lq% (thin margin) rssi=$rssi hz=$hz"
        else P "uplink LQ=$lq% rssi=$rssi hz=$hz"; fi
    else W "no uplink link-stats yet (LQ unavailable)"; fi
    # channels fresh?
    if [[ "$age" =~ ^[0-9]+$ ]]; then
        if [ "$age" -gt 1000 ]; then W "RC channels stale (${age}ms old)"; else P "RC channels fresh (${age}ms)"; fi
    else W "no RC channels decoded yet"; fi
elif [ -z "$serial" ]; then F "elrs-telemetry daemon not responding ($ELRS_API)"
else F "ESP serial NOT connected (bridge offline)"; fi

# ── 4. ELRS downlink (drone Tx fed) ──────────────────────────────────────
H "ELRS downlink"
b1=$(jget "$ELRS_API/stats" "d['bytes_out']"); sleep 2
b2=$(jget "$ELRS_API/stats" "d['bytes_out']")
if [ -n "$b1" ] && [ -n "$b2" ]; then
    if [ "$b2" -gt "$b1" ]; then P "Tx being fed (bytes_out $b1→$b2)"
    else W "downlink feed STALLED (bytes_out flat at $b2 — RC keeper down?)"; fi
else F "cannot read downlink stats"; fi

# ── 5. Translator (uplink RC → FC) ───────────────────────────────────────
H "translator (CRSF→MAVROS)"
tok=$(jget "$TRANS_API/healthz" "d['ok']")
if [ "$tok" = "True" ]; then
    ea=$(jget "$TRANS_API/healthz" "d['elrs_age_ms']")
    da=$(jget "$TRANS_API/healthz" "d['drone_age_ms']")
    P "translator healthy (elrs_age=${ea}ms drone_age=${da}ms)"
elif [ -z "$tok" ]; then F "translator not responding ($TRANS_API)"
else W "translator reports not-ok (check $TRANS_API/healthz)"; fi

# ── 6. Internet control (web dashboard) ──────────────────────────────────
H "internet control (safety backup)"
lc=$(curl -s -m 4 -o /dev/null -w '%{http_code}' "$WEB_API/" 2>/dev/null)
ts=$(curl -s -m 4 -o /dev/null -w '%{http_code}' "http://$TAILSCALE_IP:5000/" 2>/dev/null)
[ "$lc" = "200" ] && P "web dashboard up (local :5000)" || F "web dashboard local HTTP $lc"
[ "$ts" = "200" ] && P "reachable over Tailscale (http://$TAILSCALE_IP:5000)" || W "not reachable on Tailscale (HTTP $ts) — check tailnet"
# does the web proxy reach the FC?
wp=$(jget "$WEB_API/api/telemetry" "d['state']['connected']")
[ "$wp" = "True" ] && P "web→FC proxy live" || W "web /api proxy not reaching FC"

# ── 7. USB devices (ESP bridge + FC) ─────────────────────────────────────
H "USB devices"
ls /dev/serial/by-id/ 2>/dev/null | grep -qi espressif && P "ESP bridge on USB" || F "ESP NOT on USB (bridge gone)"
ls /dev/serial/by-id/ 2>/dev/null | grep -qiE 'ardupilot|cube|pixhawk' && P "flight controller on USB" || F "FC NOT on USB"

# ── Summary ──────────────────────────────────────────────────────────────
printf "\n${B}════ %d PASS · %d WARN · %d FAIL ════${N}\n" "$pass" "$warn" "$fail"
if [ "$fail" -eq 0 ]; then
    [ "$warn" -eq 0 ] && printf "${G}SYSTEM HEALTHY${N}\n" || printf "${Y}OPERATIONAL (with warnings)${N}\n"
    exit 0
else
    printf "${R}UNHEALTHY — %d critical failure(s)${N}\n" "$fail"
    exit 1
fi
