#!/bin/bash
# pi_connectivity/tests/post-boot-verify.sh
#
# Comprehensive health check intended to be run AFTER a Pi reboot to
# confirm the connectivity module came back up correctly. Each check
# prints PASS/FAIL/SKIP with a one-line explanation, and the script
# returns 0 only if every required check passed.
#
# Usage:  sudo ./post-boot-verify.sh [carrier-name]
#         (defaults to jio if not supplied)
#
# Required checks (must pass for green build):
#   1. NetworkManager service is active
#   2. ModemManager service is active
#   3. The jio-cellular (or carrier) NM profile exists
#   4. The NM dispatcher script is installed and executable
#   5. The logrotate config is installed
#   6. WiFi connection is active with an IP
#   7. WiFi default route is present with the expected metric (600)
#
# Best-effort checks (warn-only — depend on carrier state):
#   8. Cellular modem visible to MM
#   9. wwan0 has an IP
#  10. Cellular default route present with the expected metric (1050)
#  11. Cellular data bearer (type=default, iface=wwan0) is up
#  12. Outbound probe through wwan0 returns an HTTP response
#  13. Outbound probe through wlan0 returns an HTTP response
#
# Designed so a freshly-rebooted Pi with a slightly cold carrier still
# shows green on infrastructure checks, with the carrier-dependent
# checks reported as WARN rather than failing the whole test.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
. "$ROOT/lib/common.sh"

CARRIER="${1:-jio}"
ENV_FILE="$ROOT/carriers/$CARRIER.env"
[ -f "$ENV_FILE" ] || die "carrier env not found: $ENV_FILE"
# shellcheck disable=SC1090
. "$ENV_FILE"

pass=0; fail=0; warn=0

check_pass() { printf "${_C_GREEN}[PASS]${_C_RESET} %s\n" "$1"; pass=$((pass+1)); }
check_fail() { printf "${_C_RED}[FAIL]${_C_RESET} %s\n" "$1" >&2; fail=$((fail+1)); }
check_warn() { printf "${_C_YELLOW}[WARN]${_C_RESET} %s\n" "$1"; warn=$((warn+1)); }

log_step "Required infrastructure checks"

# 1. NetworkManager active
if systemctl is-active --quiet NetworkManager; then
    check_pass "NetworkManager service is active"
else
    check_fail "NetworkManager service NOT active"
fi

# 2. ModemManager active
if systemctl is-active --quiet ModemManager; then
    check_pass "ModemManager service is active"
else
    check_fail "ModemManager service NOT active"
fi

# 3. Cellular NM profile exists
if nmcli -t -f NAME connection show 2>/dev/null | grep -qx "$CONNECTION_ID"; then
    auto=$(nmcli -t -g connection.autoconnect connection show "$CONNECTION_ID" 2>/dev/null)
    metric=$(nmcli -t -g ipv4.route-metric connection show "$CONNECTION_ID" 2>/dev/null)
    if [ "$auto" = "yes" ] && [ "$metric" = "$ROUTE_METRIC" ]; then
        check_pass "NM profile $CONNECTION_ID installed (autoconnect=yes, metric=$metric)"
    else
        check_fail "NM profile $CONNECTION_ID present but autoconnect=$auto metric=$metric (expected yes / $ROUTE_METRIC)"
    fi
else
    check_fail "NM profile $CONNECTION_ID is missing — run install.sh $CARRIER"
fi

# 4. Dispatcher installed
DISP=/etc/NetworkManager/dispatcher.d/50-cellular-bearer-recover
if [ -x "$DISP" ]; then
    check_pass "dispatcher installed: $DISP"
else
    check_fail "dispatcher missing or not executable: $DISP"
fi

# 5. Logrotate installed
LR=/etc/logrotate.d/pi-connectivity-bearer
if [ -f "$LR" ]; then
    check_pass "logrotate config installed: $LR"
else
    check_warn "logrotate config missing: $LR  (bearer log will not rotate)"
fi

# 6. WiFi connection active
WIFI_DEV=$(nmcli -t -f DEVICE,TYPE device status 2>/dev/null \
             | awk -F: '$2=="wifi"{print $1; exit}')
if [ -n "$WIFI_DEV" ]; then
    wifi_state=$(nmcli -t -g GENERAL.STATE device show "$WIFI_DEV" 2>/dev/null)
    if printf '%s' "$wifi_state" | grep -q '100 (connected)'; then
        wifi_ip=$(ip -4 -br addr show "$WIFI_DEV" 2>/dev/null | awk '{print $3}')
        check_pass "WiFi ($WIFI_DEV) connected with IP $wifi_ip"
    else
        check_fail "WiFi ($WIFI_DEV) not connected — state=$wifi_state"
    fi
else
    check_fail "no WiFi device found"
fi

# 7. WiFi default route with metric 600
wifi_route=$(ip -4 route show default 2>/dev/null | grep "dev $WIFI_DEV")
if [ -n "$wifi_route" ]; then
    wifi_metric=$(printf '%s' "$wifi_route" | sed -E 's/.*metric ([0-9]+).*/\1/')
    if [ "$wifi_metric" = "600" ]; then
        check_pass "WiFi default route present with metric 600"
    else
        check_fail "WiFi default route metric=$wifi_metric (expected 600)"
    fi
else
    check_fail "no default route via $WIFI_DEV"
fi

log_step "Carrier-state-dependent checks (WARN on failure; not fatal)"

# 8. Modem visible
MODEM_ID=$(mmcli -L 2>/dev/null | grep -oE '/Modem/[0-9]+' | head -1 | tr -d '/Modem')
if [ -n "$MODEM_ID" ]; then
    check_pass "cellular modem visible to MM as Modem/$MODEM_ID"
else
    check_warn "no modem visible to MM — USB unplugged or MM crashed?"
fi

# 9. wwan0 has IP
wwan_ip=$(ip -4 -br addr show wwan0 2>/dev/null | awk '{print $3}')
if [ -n "$wwan_ip" ]; then
    check_pass "wwan0 has IP $wwan_ip"
else
    check_warn "wwan0 has no IP (cellular session not up)"
fi

# 10. Cellular default route
cell_route=$(ip -4 route show default 2>/dev/null | grep 'dev wwan0')
if [ -n "$cell_route" ]; then
    cell_metric=$(printf '%s' "$cell_route" | sed -E 's/.*metric ([0-9]+).*/\1/')
    if [ "$cell_metric" = "$ROUTE_METRIC" ]; then
        check_pass "cellular default route present with metric $ROUTE_METRIC"
    else
        check_warn "cellular default route metric=$cell_metric (expected $ROUTE_METRIC)"
    fi
else
    check_warn "no default route via wwan0 (carrier session not up)"
fi

# 11. Data bearer healthy (type=default, iface=wwan0)
if [ -n "$MODEM_ID" ]; then
    found_data=no
    for path in $(mmcli -m "$MODEM_ID" 2>/dev/null \
                    | grep -oE '/Bearer/[0-9]+' | sort -u); do
        idx="${path##*/}"
        info=$(mmcli -m "$MODEM_ID" --bearer="$idx" 2>/dev/null)
        btype=$(printf '%s\n' "$info" | sed -nE 's/.*\|[[:space:]]+type:[[:space:]]+([^[:space:]]+).*/\1/p' | head -1)
        biface=$(printf '%s\n' "$info" | sed -nE 's/.*\|[[:space:]]+interface:[[:space:]]+([^[:space:]]+).*/\1/p' | head -1)
        [ "$btype" = "default" ] && [ "$biface" = "wwan0" ] && found_data=yes
    done
    if [ "$found_data" = "yes" ]; then
        check_pass "data bearer present and mapped to wwan0"
    else
        check_warn "no data bearer with iface=wwan0 (dispatcher would have fired)"
    fi
fi

# 12. Probe through wwan0
if [ -n "$wwan_ip" ]; then
    code=$(curl -s -o /dev/null -w '%{http_code}' \
              --interface wwan0 -4 --connect-timeout 3 -m 5 \
              https://1.1.1.1/ 2>/dev/null || true)
    case "$code" in
        ''|0|000) check_warn "probe through wwan0 returned NO response — carrier path black-holed" ;;
        *)        check_pass "probe through wwan0 returned HTTP $code (data path works)" ;;
    esac
fi

# 13. Probe through wlan0
if [ -n "$WIFI_DEV" ]; then
    code=$(curl -s -o /dev/null -w '%{http_code}' \
              --interface "$WIFI_DEV" -4 --connect-timeout 3 -m 5 \
              https://1.1.1.1/ 2>/dev/null || true)
    case "$code" in
        ''|0|000) check_fail "probe through $WIFI_DEV returned NO response — WiFi up but no internet" ;;
        *)        check_pass "probe through $WIFI_DEV returned HTTP $code (data path works)" ;;
    esac
fi

log_step "Summary"
printf "  passed: %d   warn: %d   failed: %d\n" "$pass" "$warn" "$fail"
if [ "$fail" -eq 0 ]; then
    log_ok "all required checks passed"
    exit 0
else
    log_error "$fail required check(s) failed — see above"
    exit 1
fi
