#!/bin/bash
# cli/cmd/doctor.sh — deep health check + remediation for the NovaROS stack.
#
# Read-only by default: it diagnoses and prints the EXACT fix for each problem.
# --fix applies only the SAFE, reversible fixes (reconnect MAVROS, restart a
# down container, re-run hw config). Physical fixes (replug, power-cycle,
# reboot) are always just instructed, never performed.
#
# Severity: PASS / WARN (degraded, advisory) / FAIL (critical).
# Exit: 0 if no FAIL; 1 if any FAIL.  --json emits a machine-readable report.
#
# Encodes the failure modes seen in the field: USB bus wedge (error -71),
# ESP MAC drift, weak RF link, modem offline, thermal throttle, disk, etc.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../lib/common.sh"
. "$HERE/../lib/registry.sh"
REPO="$(cd "$HERE/../.." && pwd)"

DO_FIX=0
for a in "$@"; do case "$a" in
  --fix) DO_FIX=1 ;;
  -h|--help) echo "usage: nova doctor [--fix] [--json] [--quiet]"; exit 0 ;;
esac; done

pass=0; warn=0; fail=0
REC=$(mktemp)   # records: severity\tcheck\tdetail\tfix
trap 'rm -f "$REC"' EXIT

# record SEV "check" "detail" "fix-hint"
record(){
  local sev="$1" name="$2" detail="$3" fix="${4:-}"
  case "$sev" in PASS) pass=$((pass+1));; WARN) warn=$((warn+1));; FAIL) fail=$((fail+1));; esac
  printf '%s\t%s\t%s\t%s\n' "$sev" "$name" "$detail" "$fix" >> "$REC"
  if [ "$NOVA_JSON" != 1 ]; then
    case "$sev" in PASS) ok "$name — $detail";; WARN) warn "$name — $detail";; FAIL) err "$name — $detail";; esac
    [ "$sev" != PASS ] && [ -n "$fix" ] && fix_hint "$fix"
  fi
  return 0   # MUST return 0 — callers use `cond && record PASS || record WARN`
}

# ── containers (from registry) ────────────────────────────────────────────
hdr "containers"
for c in "${NOVA_PROD_CONTAINERS[@]}"; do
  st=$(container_state "$c")
  if [ "$st" = running ]; then record PASS "$c" "running"
  else record FAIL "$c" "state=$st" "docker start $c  (or: nova up)"; fi
done

# ── service health endpoints (from registry) ───────────────────────────────
hdr "service health"
for row in "${NOVA_SERVICES[@]}"; do
  IFS='|' read -r key cont port path restart <<<"$row"
  [ "$path" = "-" ] && continue
  code=$(http_code "http://localhost:$port$path")
  if [ "$code" = 200 ] || [ "$code" = 301 ]; then record PASS "$key :$port" "HTTP $code"
  else record FAIL "$key :$port" "HTTP ${code:-no-response}" "$restart"; fi
done

# ── flight controller ──────────────────────────────────────────────────────
hdr "flight controller"
conn=$(jget "http://localhost:8080/telemetry" "d['state']['connected']")
if [ "$conn" = True ]; then
  mode=$(jget "http://localhost:8080/telemetry" "d['state']['mode']")
  armed=$(jget "http://localhost:8080/telemetry" "d['state']['armed']")
  record PASS "FC/MAVROS" "connected mode=$mode armed=$armed"
elif [ -z "$conn" ]; then record FAIL "FC/MAVROS" "drone-control API not responding" "nova fix mavros  (POST /system/reconnect_mavros)"
else record FAIL "FC/MAVROS" "not connected to FC" "check FC on USB; nova fix mavros"; fi

# ── ELRS uplink + downlink ─────────────────────────────────────────────────
hdr "ELRS link"
serial=$(jget "http://localhost:5003/state" "d['serial_connected']")
if [ "$serial" = True ]; then
  lq=$(jget "http://localhost:5003/state" "d['link']['uplink_lq']")
  rssi=$(jget "http://localhost:5003/state" "f\"{d['link']['uplink_rssi_ant1']}/{d['link']['uplink_rssi_ant2']}\"")
  bad=$(jget "http://localhost:5003/state" "d.get('mux_bad_sync')")
  [ "${bad:-0}" = 0 ] && record PASS "mux" "bad_sync=0 (clean decode)" || record WARN "mux" "bad_sync=$bad" "transient RF desync; watch it"
  if [[ "$lq" =~ ^[0-9]+$ ]]; then
    if   [ "$lq" -lt 15 ]; then record FAIL "uplink RF" "LQ=$lq% rssi=$rssi (link down)" "check antennas/range; ~-85dBm both = antenna fault (see elrs-wiring-diagnosis)"
    elif [ "$lq" -lt 60 ]; then record WARN "uplink RF" "LQ=$lq% rssi=$rssi (thin margin)" "improve antenna seating / reduce range"
    else record PASS "uplink RF" "LQ=$lq% rssi=$rssi"; fi
  else record WARN "uplink RF" "no link-stats (ground not transmitting?)" "have ground TX; nova fix link"; fi
  # downlink feed climbing?
  b1=$(jget "http://localhost:5003/stats" "d['bytes_out']"); sleep 2
  b2=$(jget "http://localhost:5003/stats" "d['bytes_out']")
  if [ -n "$b1" ] && [ -n "$b2" ] && [ "$b2" -gt "$b1" ]; then record PASS "downlink feed" "Tx fed (bytes_out $b1→$b2)"
  else record WARN "downlink feed" "bytes_out flat ($b2)" "RC keeper down? docker restart elrs-producers"; fi
else record FAIL "ELRS bridge" "ESP serial not connected" "nova fix esp; check ESP on USB / powered hub"; fi

# ── translator ─────────────────────────────────────────────────────────────
hdr "translator"
tok=$(jget "http://localhost:5004/healthz" "d['ok']")
if [ "$tok" = True ]; then
  ea=$(jget "http://localhost:5004/healthz" "d['elrs_age_ms']")
  record PASS "translator" "ok (elrs_age=${ea}ms)"
elif [ -z "$tok" ]; then record FAIL "translator" "not responding" "docker restart drone-bridge"
else record WARN "translator" "reports not-ok" "check :5004/healthz; docker restart drone-bridge"; fi

# ── internet control (safety backup) ───────────────────────────────────────
hdr "internet control"
lc=$(http_code "http://localhost:$NOVA_WEB_PORT/")
ts=$(http_code "http://$NOVA_INTERNET_TAILSCALE_IP:$NOVA_WEB_PORT/")
[ "$lc" = 200 ] && record PASS "web :$NOVA_WEB_PORT" "up (local)" || record FAIL "web :$NOVA_WEB_PORT" "HTTP $lc" "docker restart web-control"
[ "$ts" = 200 ] && record PASS "web Tailscale" "reachable ($NOVA_INTERNET_TAILSCALE_IP)" || record WARN "web Tailscale" "HTTP $ts" "check tailscale up; control device on tailnet"

# ── peripherals (from registry) ────────────────────────────────────────────
hdr "peripherals"
for row in "${NOVA_PERIPHERALS[@]}"; do
  IFS='|' read -r key kind rest <<<"$row"
  case "$kind" in
    serial)  sig="${rest%%|*}"; fixp="${rest##*|}"
             # rest may carry multiple sigs + hint + fix; rebuild grep alt from non-last fields
             alts=$(echo "$rest" | awk -F'|' '{for(i=1;i<=NF-2;i++) printf (i>1?"|":"") $i}')
             found=$(ls /dev/serial/by-id/ 2>/dev/null | grep -iE "$alts" | head -1)
             fix=$(echo "$rest" | awk -F'|' '{print $NF}')
             [ -n "$found" ] && record PASS "periph:$key" "$found" || record WARN "periph:$key" "not on USB" "$fix" ;;
    v4l)     alts=$(echo "$rest" | awk -F'|' '{for(i=1;i<=NF-2;i++) printf (i>1?"|":"") $i}')
             fix=$(echo "$rest" | awk -F'|' '{print $NF}')
             found=$(ls /dev/v4l/by-id/ 2>/dev/null | grep -iE "$alts" | head -1)
             [ -n "$found" ] && record PASS "periph:$key" "$found" || record WARN "periph:$key" "camera not found" "$fix" ;;
    devnode) node=$(echo "$rest" | awk -F'|' '{print $1}'); fix=$(echo "$rest" | awk -F'|' '{print $NF}')
             [ -e "$node" ] && record PASS "periph:$key" "$node present" || record WARN "periph:$key" "$node absent" "$fix" ;;
    mmcli)   fix=$(echo "$rest" | awk -F'|' '{print $NF}')
             if command -v mmcli >/dev/null && mmcli -L 2>/dev/null | grep -q '/Modem/'; then record PASS "periph:$key" "modem registered"
             else record WARN "periph:$key" "no modem" "$fix"; fi ;;
    drm)     fix=$(echo "$rest" | awk -F'|' '{print $NF}')
             ls /sys/class/drm/ 2>/dev/null | grep -q 'Composite' && record PASS "periph:$key" "composite connector present" || record WARN "periph:$key" "composite not active" "$fix" ;;
  esac
done

# ── deep failure-map (field-learned) ───────────────────────────────────────
hdr "deep checks"
# USB controller wedge — error -71 after the last boot
if sudo -n dmesg 2>/dev/null | grep -q 'error -71'; then
  record FAIL "USB controller" "enumeration error -71 in dmesg (bus wedged)" "sudo reboot (resets xHCI); then reconnect on a powered hub"
else record PASS "USB controller" "no enumeration errors"; fi
# ESP MAC drift: detected device vs what the compose env points at
espdev=$(ls /dev/serial/by-id/ 2>/dev/null | grep -i Espressif | head -1)
if [ -n "$espdev" ]; then
  cfgmac=$(grep -oE 'usb-Espressif_USB_JTAG_serial_debug_unit_[0-9A-Fa-f:]+-if00' "$REPO/modules/elrs_telemetry/docker-compose.yml" 2>/dev/null | head -1)
  if [ -n "$cfgmac" ] && [ "$cfgmac" != "$espdev" ]; then
    record WARN "ESP config" "compose points at $cfgmac but device is $espdev" "nova hw config  (re-detect + patch)"
  else record PASS "ESP config" "compose matches connected ESP"; fi
fi
# thermal throttle
if command -v vcgencmd >/dev/null; then
  thr=$(vcgencmd get_throttled 2>/dev/null | sed 's/throttled=//')
  [ "$thr" = "0x0" ] && record PASS "thermal/power" "throttled=$thr (clean)" || record WARN "thermal/power" "throttled=$thr (under-volt/throttle bits set)" "check PSU / cooling; vision is thermal-heavy"
fi
# disk
avail=$(df / --output=avail 2>/dev/null | tail -1 | tr -d ' ')
if [[ "$avail" =~ ^[0-9]+$ ]]; then
  if   [ "$avail" -lt 2097152 ]; then record FAIL "disk" "<2 GB free" "make prune; docker image prune -af"
  elif [ "$avail" -lt 6291456 ]; then record WARN "disk" "<6 GB free (not enough for a fresh build)" "make prune"
  else record PASS "disk" "$((avail/1024/1024)) GB free"; fi
fi

# ── --fix: apply only the SAFE, reversible fixes ───────────────────────────
if [ "$DO_FIX" = 1 ]; then
  hdr "--fix (safe auto-repair)"
  # restart any down production container
  for c in "${NOVA_PROD_CONTAINERS[@]}"; do
    [ "$(container_state "$c")" != running ] && { say "restarting $c"; run docker start "$c" >/dev/null 2>&1 || run make -C "$REPO" up >/dev/null 2>&1; }
  done
  # reconnect MAVROS if FC API was unresponsive
  [ "$(jget http://localhost:8080/telemetry "d['state']['connected']")" != True ] && { say "reconnecting MAVROS"; run curl -s -m 5 -X POST http://localhost:8080/system/reconnect_mavros >/dev/null 2>&1; }
  # ESP MAC drift → re-run hw config (safe sed)
  if [ -n "${espdev:-}" ] && [ -n "${cfgmac:-}" ] && [ "$cfgmac" != "$espdev" ]; then
    say "re-applying hw config (ESP MAC drift)"; run bash "$REPO/scripts/configure_hardware.sh" >/dev/null 2>&1
  fi
  say "physical fixes (replug / power-cycle / reboot) are never auto-applied — see WARN/FAIL above"
fi

# ── output ─────────────────────────────────────────────────────────────────
if [ "$NOVA_JSON" = 1 ]; then
  python3 -c "
import sys,json
rows=[]
for ln in open('$REC'):
    p=ln.rstrip('\n').split('\t')
    if len(p)>=4: rows.append({'severity':p[0],'check':p[1],'detail':p[2],'fix':p[3]})
print(json.dumps({'pass':$pass,'warn':$warn,'fail':$fail,'healthy':$fail==0,'checks':rows},indent=2))
"
else
  printf "\n${C_B}════ %d PASS · %d WARN · %d FAIL ════${C_N}\n" "$pass" "$warn" "$fail" >&2
  if [ "$fail" -eq 0 ]; then [ "$warn" -eq 0 ] && say "${C_G}SYSTEM HEALTHY${C_N}" || say "${C_Y}OPERATIONAL (warnings)${C_N}"
  else say "${C_R}UNHEALTHY — $fail critical${C_N}"; fi
fi

[ "$fail" -eq 0 ] && exit $NOVA_EX_OK || exit $NOVA_EX_FAIL
