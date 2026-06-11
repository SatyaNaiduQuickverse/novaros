#!/bin/bash
# Enforce IPv4 route-metric on all NM wifi connections so the cellular-vs-wifi
# preference is deterministic.
#
# Usage:  set-metrics.sh <cellular-metric> <wifi-metric>
#         e.g. set-metrics.sh 1050 600
#
# Our convention (see carriers/<name>.env for the full rationale):
#   cellular = 1050  (NM's natural GSM default; cellular is THE uplink in flight)
#   wifi     =  600  (NM's natural wifi default; WiFi wins at bench so dev tools
#                      keep using the home line, avoiding geo-block on cellular)
#
# The script validates wifi-metric < cellular-metric (wifi wins when both up)
# and then sets every wifi profile's route-metric explicitly so a future NM
# default change can't drift behavior.
#
# This script is safe to re-run; nmcli connection modify is idempotent.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/common.sh"

CELL_METRIC="${1:-}"
WIFI_METRIC="${2:-}"
[ -n "$CELL_METRIC" ] && [ -n "$WIFI_METRIC" ] \
    || die "usage: set-metrics.sh <cellular-metric> <wifi-metric>"

[ "$WIFI_METRIC" -lt "$CELL_METRIC" ] \
    || die "wifi metric ($WIFI_METRIC) must be < cellular metric ($CELL_METRIC) so WiFi wins when both up"

require_root
require_bin nmcli

log_info "enforcing route-metric: wifi=$WIFI_METRIC (cellular=$CELL_METRIC handled elsewhere)"

# Iterate every wifi NM connection.
wifi_conns=$(nmcli -t -f NAME,TYPE connection show | awk -F: '$2=="802-11-wireless"{print $1}')

if [ -z "$wifi_conns" ]; then
    log_warn "no wifi NM connections found — nothing to adjust"
    exit 0
fi

while IFS= read -r conn; do
    current=$(nm_get "$conn" ipv4.route-metric)
    if [ "$current" = "$WIFI_METRIC" ]; then
        log_ok "$conn: already metric=$WIFI_METRIC"
    else
        nmcli connection modify "$conn" ipv4.route-metric "$WIFI_METRIC"
        log_ok "$conn: metric $current → $WIFI_METRIC"
    fi
done <<< "$wifi_conns"

log_info "wifi metrics enforced. Active wifi connections will pick up the"
log_info "new metric on next route refresh (no SSH disruption — established"
log_info "TCP sessions stick to their existing interface)."
