#!/bin/bash
# pi_connectivity/install.sh — top-level installer.
#
# Sets up cellular-primary + WiFi-fallback internet on this Pi via
# NetworkManager + ModemManager. Idempotent: re-running re-applies the
# config without disrupting an already-good setup.
#
# Usage:  sudo ./pi_connectivity/install.sh <carrier-name>
#         e.g. sudo ./pi_connectivity/install.sh jio
#
# Adding a new carrier:
#   1. drop carriers/<name>.env with the carrier's settings
#   2. run this script with <name> as the argument
#
# What this script does (in order):
#   1. Sets modem to the preferred radio mode (e.g. 4G/3G fallback)
#   2. Installs the NM connection profile
#   3. Enforces metric priority across wifi profiles
#   4. Activates the cellular connection
#   5. Verifies the data bearer is healthy (recovers if not)
#   6. Installs the NM dispatcher script for runtime self-healing
#   7. Prints a status report
#
# Anywhere it can fail loudly, it does — see lib/common.sh::die().

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/lib/common.sh"

CARRIER="${1:-}"
[ -n "$CARRIER" ] || die "usage: $0 <carrier-name>   (carriers/$CARRIER.env must exist)"

ENV_FILE="$HERE/carriers/$CARRIER.env"
[ -f "$ENV_FILE" ] || die "carrier env file not found: $ENV_FILE"

# Validation phase ─────────────────────────────────────────────────────
require_root
require_bin nmcli
require_bin mmcli
require_service NetworkManager
require_service ModemManager
log_ok "prerequisites satisfied (root, NM, MM, nmcli, mmcli)"

load_carrier_env "$ENV_FILE"
log_ok "carrier env validated: $CARRIER ($CARRIER_NAME)"

# 1. Modem mode ─────────────────────────────────────────────────────────
log_step "(1/6) set modem radio preference"
"$HERE/lib/set-modem-modes.sh" "$PREFERRED_MODES" \
    || die "failed to set modem modes — aborting"

# 2. Install NM profile ────────────────────────────────────────────────
log_step "(2/6) install NetworkManager profile"
"$HERE/lib/apply-profile.sh" "$CARRIER" \
    || die "failed to install NM profile — aborting"

# 3. Enforce metric priority on wifi connections ──────────────────────
log_step "(3/6) enforce route-metric priority (wifi = 600)"
"$HERE/lib/set-metrics.sh" "$ROUTE_METRIC" 600 \
    || die "failed to set metrics — aborting"

# 4. Activate ─────────────────────────────────────────────────────────
log_step "(4/6) activate cellular connection"
# Check if already active. If so, reload it so any config changes apply.
GSM_STATE=$(nm_get "$CONNECTION_ID" GENERAL.STATE)
if [ "$GSM_STATE" = "activated" ]; then
    log_info "$CONNECTION_ID already activated — re-applying config"
    nmcli connection down "$CONNECTION_ID" >/dev/null 2>&1 || true
fi

log_info "bringing up $CONNECTION_ID (this can take 10-20 s for PDP context)..."
if nmcli --wait 30 connection up "$CONNECTION_ID"; then
    log_ok "cellular connection activated"
else
    log_error "failed to activate cellular connection — check:"
    log_error "  journalctl -u NetworkManager --since '1 minute ago' | tail -30"
    log_error "  journalctl -u ModemManager   --since '1 minute ago' | tail -30"
    exit 1
fi

# 5. Verify data bearer is healthy (Jio quirk after re-attach) ────────
log_step "(5/6) verify data bearer + recover if needed"
"$HERE/lib/recover-bearer.sh" "$CARRIER" \
    || die "bearer health check failed — see error above"

# 6. Install NM dispatcher for runtime self-healing ──────────────────
log_step "(6/6) install NM dispatcher (auto-recover on future wwan0 events)"
"$HERE/lib/install-dispatcher.sh" "$CARRIER" \
    || die "dispatcher install failed — see error above"

# Final report ────────────────────────────────────────────────────────
echo ""
log_ok "install complete. Status:"
echo ""
"$HERE/lib/status.sh"
