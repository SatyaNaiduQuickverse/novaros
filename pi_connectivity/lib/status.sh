#!/bin/bash
# pi_connectivity/lib/status.sh — print a one-page status report:
#   - which interfaces have IPs
#   - default routes and their metrics
#   - cellular state (modem, signal, registration)
#   - which interface "wins" for general internet right now
#
# Read-only. Safe to run at any time.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/common.sh"

require_bin ip
require_bin nmcli

# ── 1. interfaces with IPs ─────────────────────────────────────────────
log_step "interfaces"
ip -br addr show | awk '$3 != "" || $1 == "wwan0" || $1 == "wlan0" || $1 == "eth0" {print "  "$0}'

# ── 2. default routes (the heart of the failover) ──────────────────────
log_step "default routes (lower metric = preferred)"
mapfile -t routes < <(ip -4 route show default 2>/dev/null)
if [ "${#routes[@]}" -eq 0 ]; then
    log_warn "no IPv4 default route — no internet"
else
    primary=""
    primary_metric=99999
    for r in "${routes[@]}"; do
        echo "  $r"
        metric=$(printf '%s' "$r" | sed -E 's/.*metric ([0-9]+).*/\1/' )
        if [ "$metric" -lt "$primary_metric" ]; then
            primary_metric=$metric
            primary=$(printf '%s' "$r" | sed -E 's/.*dev (\S+).*/\1/' )
        fi
    done
    log_ok "winning interface (lowest metric): $primary (metric $primary_metric)"
fi

# ── 3. cellular modem state ────────────────────────────────────────────
log_step "cellular modem"
if ! command -v mmcli >/dev/null; then
    log_warn "mmcli not installed — cellular state unknown"
elif ! systemctl is-active --quiet ModemManager; then
    log_warn "ModemManager not running"
else
    MODEM_ID=$(mmcli -L 2>/dev/null | grep -oE '/Modem/[0-9]+' | head -1 | tr -d '/Modem')
    if [ -z "$MODEM_ID" ]; then
        log_warn "no modem detected by ModemManager"
    else
        # Pull only the fields we want, one per pattern. Avoiding broad
        # alternations like `preferred:` because the modes matrix has many
        # rows with that key and dumps the whole table.
        modem=$(mmcli -m "$MODEM_ID" 2>/dev/null)
        printf '%s\n' "$modem" | grep -E '^\s+\|\s+(state|power state|access tech|signal quality|registration|packet service state|operator name|own numbers):' | sed 's/^/  /'
        # Active radio mode is the "current:" row in the modes matrix.
        printf '%s\n' "$modem" | grep -E '^\s+\|\s+current:\s+allowed:' | sed 's/^/  /'
    fi
fi

# ── 3b. data-bearer health (the Jio default-attach trap) ───────────────
log_step "cellular data bearer (must be type=default + iface=wwan0)"
if [ -n "${MODEM_ID:-}" ]; then
    bearer_paths=$(mmcli -m "$MODEM_ID" 2>/dev/null \
                     | grep -oE '/Bearer/[0-9]+' | sort -u)
    if [ -z "$bearer_paths" ]; then
        log_warn "no bearers on modem — run install.sh"
    else
        found_data=no
        for path in $bearer_paths; do
            idx="${path##*/}"
            binfo=$(mmcli -m "$MODEM_ID" --bearer="$idx" 2>/dev/null)
            btype=$(printf '%s\n' "$binfo"   | sed -nE 's/.*\|[[:space:]]+type:[[:space:]]+([^[:space:]]+).*/\1/p' | head -1)
            bapn=$(printf '%s\n' "$binfo"    | sed -nE 's/.*\|[[:space:]]+apn:[[:space:]]+([^[:space:]]+).*/\1/p' | head -1)
            biface=$(printf '%s\n' "$binfo"  | sed -nE 's/.*\|[[:space:]]+interface:[[:space:]]+([^[:space:]]+).*/\1/p' | head -1)
            # total-bytes rx/tx is the lifetime counter and is always
            # present once any traffic has flowed; per-session "bytes rx"
            # only appears mid-session and is less useful at a glance.
            brx=$(printf '%s\n' "$binfo"     | sed -nE 's/.*\|[[:space:]]+total-bytes rx:[[:space:]]+([0-9]+).*/\1/p' | head -1)
            btx=$(printf '%s\n' "$binfo"     | sed -nE 's/.*\|[[:space:]]+total-bytes tx:[[:space:]]+([0-9]+).*/\1/p' | head -1)
            echo "  Bearer/$idx: type=${btype:-?} apn=${bapn:-?} iface=${biface:-<none>} rx_total=${brx:-0} tx_total=${btx:-0}"
            [ "$btype" = "default" ] && [ "$biface" = "wwan0" ] && found_data=yes
        done
        if [ "$found_data" = "yes" ]; then
            log_ok "data bearer present and bound to wwan0"
        else
            log_warn "no working data bearer — run: sudo lib/recover-bearer.sh <carrier>"
        fi
    fi
fi

# ── 4. NM cellular connection (autoconnect, last activation) ───────────
log_step "NetworkManager cellular profile"
GSM_CONN=$(nmcli -t -f NAME,TYPE connection show 2>/dev/null | awk -F: '$2=="gsm"{print $1}' | head -1)
if [ -z "$GSM_CONN" ]; then
    log_warn "no GSM (cellular) NM profile installed yet — run install.sh"
else
    state=$(nm_get "$GSM_CONN" GENERAL.STATE)
    auto=$(nm_get  "$GSM_CONN" connection.autoconnect)
    metric=$(nm_get "$GSM_CONN" ipv4.route-metric)
    apn=$(nm_get   "$GSM_CONN" gsm.apn)
    echo "  profile:        $GSM_CONN"
    echo "  state:          ${state:-(not active)}"
    echo "  autoconnect:    $auto"
    echo "  ipv4.metric:    $metric"
    echo "  gsm.apn:        $apn"
fi

# ── 5. quick reachability sanity check (3 s, won't block) ──────────────
log_step "reachability (best-effort, 2 s timeouts)"
if timeout 3 curl -sS -4 -m 2 --max-time 2 -o /dev/null -w "  IPv4 default route reaches 1.1.1.1: HTTP %{http_code}, total %{time_total}s\n" https://1.1.1.1/ 2>/dev/null; then
    :
else
    log_warn "no internet via the current default route"
fi

# ── 6. which interface a fresh TCP would use right now ─────────────────
log_step "kernel routing decision for 8.8.8.8"
ip route get 8.8.8.8 2>&1 | head -2 | sed 's/^/  /'
