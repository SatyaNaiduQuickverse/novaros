#!/bin/bash
# Generate + install a NetworkManager connection profile from
# carriers/<name>.env + profiles/<carrier-type>.nmconnection.tmpl.
#
# Usage:  apply-profile.sh <carrier-name>
#         e.g. apply-profile.sh jio
#
# What it does (idempotent):
#   1. Loads carriers/<name>.env
#   2. Picks the matching template (cellular/gsm carriers use jio-cellular.nmconnection.tmpl)
#   3. Substitutes @{PLACEHOLDERS}@ from env vars
#   4. Writes /etc/NetworkManager/system-connections/<CONNECTION_ID>.nmconnection
#   5. Sets owner=root:root, mode=0600 (NM rejects anything else)
#   6. nmcli connection reload
#
# Re-running with the same carrier safely overwrites the profile (idempotent).

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
. "$HERE/common.sh"

CARRIER="${1:-}"
[ -n "$CARRIER" ] || die "usage: apply-profile.sh <carrier-name>"

require_root
require_bin nmcli
require_service NetworkManager

ENV_FILE="$ROOT/carriers/$CARRIER.env"
load_carrier_env "$ENV_FILE"
log_info "loaded carrier env: $ENV_FILE"

# Template selection: every cellular profile uses the gsm template today.
# When we add other connection types (e.g. wired Ethernet failover) we'd
# branch here on a TYPE field from the env.
TEMPLATE="$ROOT/profiles/jio-cellular.nmconnection.tmpl"
[ -f "$TEMPLATE" ] || die "template not found: $TEMPLATE"

DEST="/etc/NetworkManager/system-connections/$CONNECTION_ID.nmconnection"
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT

# Substitute placeholders. Doing this as separate sed -e invocations so
# we can read the script easily; the overhead is irrelevant.
sed \
    -e "s|@{CONNECTION_ID}@|$CONNECTION_ID|g" \
    -e "s|@{APN}@|$APN|g" \
    -e "s|@{ROUTE_METRIC}@|$ROUTE_METRIC|g" \
    -e "s|@{AUTOCONNECT}@|$AUTOCONNECT|g" \
    "$TEMPLATE" > "$TMP"

# Splice in APN auth lines if the env provides them. We do this AFTER the
# main substitution so the template stays clean.
if [ -n "${APN_USERNAME:-}" ]; then
    sed -i "/^apn=/a username=$APN_USERNAME" "$TMP"
fi
if [ -n "${APN_PASSWORD:-}" ]; then
    sed -i "/^apn=/a password=$APN_PASSWORD" "$TMP"
fi
if [ -n "${DNS_OVERRIDE:-}" ]; then
    sed -i "/^\[ipv4\]/a dns=$DNS_OVERRIDE\ndns-search=" "$TMP"
fi

# Sanity-check the generated file before we install it.
if ! grep -q "^id=$CONNECTION_ID$" "$TMP"; then
    die "generated profile is malformed (no matching [connection] id)"
fi

install -o root -g root -m 0600 "$TMP" "$DEST"
log_ok "installed profile: $DEST"

nmcli connection reload
log_ok "NM connections reloaded"

# Verify NM now knows about the connection.
if nmcli -t -f NAME connection show | grep -qx "$CONNECTION_ID"; then
    log_ok "NM sees connection: $CONNECTION_ID"
else
    die "NM does NOT see the connection after reload — check journalctl -u NetworkManager"
fi
