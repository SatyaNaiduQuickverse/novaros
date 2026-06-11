#!/bin/bash
# Tell the cellular modem (via ModemManager) which radio technology to
# prefer. For a flying drone we want LTE/4G first, fall back to 3G if no
# LTE — never 2G (latency too high for control plane comfort).
#
# Usage:  set-modem-modes.sh <preferred-modes>
#         where <preferred-modes> is the value from carriers/<name>.env
#         e.g. set-modem-modes.sh "4g,3g"
#
# Recognized strings (case-insensitive):
#   "4g"        → allow 4G only, preferred 4G  (LTE-only, dangerous in poor coverage)
#   "4g,3g"     → allow 4G + 3G, preferred 4G  (recommended for drone)
#   "4g,3g,2g"  → allow all, preferred 4G       (max coverage, may dip to GPRS)
#   "3g"        → allow 3G only                 (testing / weak-signal mode)
#
# Sets persistently via mmcli; survives modem power-cycle.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/common.sh"

PREFERRED="${1:-}"
[ -n "$PREFERRED" ] || die "usage: set-modem-modes.sh <preferred-modes>"

require_root
require_bin mmcli
require_service ModemManager

# Find the first registered modem.
MODEM_ID=$(mmcli -L 2>/dev/null | grep -oE '/Modem/[0-9]+' | head -1 | tr -d '/Modem')
if [ -z "$MODEM_ID" ]; then
    die "no modem found via ModemManager (mmcli -L returned nothing)"
fi
log_info "using modem index $MODEM_ID"

# Map the friendly string to mmcli's allowed-modes / preferred-mode args.
case "$(printf '%s' "$PREFERRED" | tr 'A-Z' 'a-z' | tr -d ' ')" in
    "4g")
        ALLOWED="4g"
        PREF="4g"
        ;;
    "4g,3g"|"3g,4g")
        ALLOWED="4g|3g"
        PREF="4g"
        ;;
    "4g,3g,2g"|"all")
        ALLOWED="4g|3g|2g"
        PREF="4g"
        ;;
    "3g")
        ALLOWED="3g"
        PREF="3g"
        ;;
    "3g,2g"|"2g,3g")
        ALLOWED="3g|2g"
        PREF="3g"
        ;;
    *)
        die "unsupported PREFERRED_MODES value: $PREFERRED"
        ;;
esac

log_info "requesting: allowed=$ALLOWED preferred=$PREF"

# Apply. mmcli 1.24+ uses two separate flags (must be passed together —
# see `mmcli --help-modem` for the exact wording). The order matters:
# --set-allowed-modes MUST come before --set-preferred-mode or mmcli's
# argument parser silently drops the second.
mmcli -m "$MODEM_ID" \
        --set-allowed-modes="$ALLOWED" \
        --set-preferred-mode="$PREF" 2>&1 \
    || die "mmcli rejected the mode change — see error above"

log_ok "modem modes updated"

# Confirm by reading back.
sleep 1
current=$(mmcli -m "$MODEM_ID" 2>/dev/null | grep -E 'current:.*preferred' | head -1 | sed -E 's/^\s+\|\s+//')
log_info "modem reports: $current"
