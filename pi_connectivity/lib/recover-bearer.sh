#!/bin/bash
# pi_connectivity/lib/recover-bearer.sh
#
# Detect a broken cellular data path on wwan0 and recover it with an
# escalating sequence of remedies. Designed to be called by the NM
# dispatcher on every wwan0 up event AND from install.sh as a final
# health-check; idempotent in both contexts.
#
# THE PROBLEM
# On Jio India + SIM7600 + ModemManager 1.24, the cellular bearer
# occasionally lands in a black-holed state after a re-attach: bearer
# Bearer/1 (type=default, iface=wwan0) is present and looks correct,
# but actual user traffic is dropped at the carrier — `bytes tx > 0`,
# `bytes rx = 0`. This is a known MM/libqmi userspace bug class (MM
# issues #155, #331, #342, #572) with no clean upstream fix today.
#
# DETECTION
# A bearer being present is NOT sufficient — we've seen Bearer/1 with
# correct interface mapping silently black-hole traffic. So we probe
# the actual data path: bind a curl to wwan0 and request
# https://1.1.1.1 with a 5s ceiling. Any HTTP response (incl. errors)
# means the round-trip completed. Empty/zero/000 means broken.
#
# RECOVERY — escalating levels (each verified before exiting):
#   L1  mmcli --simple-disconnect + --simple-connect="apn=...,ip-type=ipv4"
#       Then nmcli up. Fixes the "stale bearer state" subset of cases.
#   L2  mmcli --reset (full modem reset; modem re-enumerates with a new
#       index). Then simple-connect + nmcli up. Heavier but recovers
#       the cases L1 can't (verified empirically 2026-06-11).
#
# We deliberately do not implement L3 (USB power-cycle). On this drone
# Vbus is fed direct from the buck — there's no MOSFET to interrupt it
# from software. Adding one is hardware-side and tracked separately.
#
# Usage:  sudo recover-bearer.sh <carrier-name>
#         (reads carriers/<name>.env for APN and CONNECTION_ID)

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
. "$HERE/common.sh"

CARRIER="${1:-}"
[ -n "$CARRIER" ] || die "usage: recover-bearer.sh <carrier-name>"

require_root
require_bin mmcli
require_bin nmcli
require_bin curl
require_bin systemctl

ENV_FILE="$ROOT/carriers/$CARRIER.env"
load_carrier_env "$ENV_FILE"

# Resolve the current modem index. Re-resolved after a reset because
# mmcli renumbers (e.g. Modem/0 → Modem/1 after --reset).
resolve_modem_id() {
    mmcli -L 2>/dev/null | grep -oE '/Modem/[0-9]+' | head -1 | tr -d '/Modem'
}

# L0 — pre-flight: make sure ModemManager is up and a modem is visible.
# In production we hit a state where mmcli reported no modem at all
# (after over-aggressive --reset cycles or an MM crash); the only
# software recovery was `systemctl restart ModemManager`. This step
# handles that without needing manual intervention.
preflight_modem() {
    # ModemManager service must be active. Start it if it isn't.
    if ! systemctl is-active --quiet ModemManager; then
        log_warn "(L0) ModemManager not active — starting it"
        systemctl start ModemManager || true
        sleep 5
    fi

    MODEM_ID=$(resolve_modem_id)
    if [ -n "$MODEM_ID" ]; then
        return 0
    fi

    log_warn "(L0) no modem visible — restarting ModemManager"
    systemctl restart ModemManager
    local i
    for i in 1 2 3 4 5 6; do
        sleep 5
        MODEM_ID=$(resolve_modem_id)
        if [ -n "$MODEM_ID" ]; then
            log_ok "(L0) modem visible as $MODEM_ID after $((i*5))s"
            return 0
        fi
    done

    die "(L0) no modem visible to MM after restart. USB unplugged? kernel driver wedged? Check: lsusb | grep -i sim, dmesg | tail"
}

preflight_modem

# Extract a single bearer field. mmcli formats each line as
#   "  Section    |   key: value"  (first line of each section)
#   "             |   key: value"  (continuation lines)
# Anchor on `| key:` (not line start) and require strict whitespace
# between `|` and the key so multi-word keys like "ip type:" don't
# false-match "type:".
extract_field() {
    local key="$1" text="$2"
    printf '%s\n' "$text" \
        | sed -nE "s/.*\\|[[:space:]]+${key}:[[:space:]]+([^[:space:]]+).*/\\1/p" \
        | head -1
}

# Probe whether data actually flows through wwan0. Returns 0 = healthy,
# 1 = broken. Independent of which interface holds the system default
# route — we always source-bind to wwan0.
check_data_path() {
    local code
    code=$(curl -s -o /dev/null -w '%{http_code}' \
              --interface wwan0 -4 \
              --connect-timeout 3 -m 5 \
              https://1.1.1.1/ 2>/dev/null || true)
    case "$code" in
        ''|0|000) return 1 ;;
        *)        return 0 ;;
    esac
}

# Log the bearer landscape for diagnostics — no decision is made on
# this, but it's invaluable in the journal when a recovery does fire.
log_bearer_state() {
    local bearer_paths path idx info btype bapn biface
    bearer_paths=$(mmcli -m "$MODEM_ID" 2>/dev/null \
                     | grep -oE '/Bearer/[0-9]+' | sort -u)
    for path in $bearer_paths; do
        idx="${path##*/}"
        info=$(mmcli -m "$MODEM_ID" --bearer="$idx" 2>/dev/null)
        btype=$(extract_field  'type'      "$info")
        bapn=$(extract_field   'apn'       "$info")
        biface=$(extract_field 'interface' "$info")
        log_info "  Bearer/$idx: type=${btype:-?} apn=${bapn:-?} iface=${biface:-<none>}"
    done
}

# L1 — the mmcli simple-disconnect + simple-connect dance.
# Resolves the "stale bearer" subset of failures.
recover_level_1() {
    log_info "(L1) nmcli connection down $CONNECTION_ID"
    nmcli connection down "$CONNECTION_ID" >/dev/null 2>&1 || true
    sleep 2
    log_info "(L1) mmcli --simple-disconnect"
    mmcli -m "$MODEM_ID" --simple-disconnect 2>&1 | sed 's/^/    /' || true
    sleep 2
    log_info "(L1) mmcli --simple-connect apn=$APN ip-type=ipv4"
    if ! mmcli -m "$MODEM_ID" --simple-connect="apn=$APN,ip-type=ipv4" 2>&1 \
            | sed 's/^/    /'; then
        log_warn "(L1) simple-connect failed"
        return 1
    fi
    sleep 3
    log_info "(L1) nmcli connection up $CONNECTION_ID"
    if ! nmcli --wait 30 connection up "$CONNECTION_ID" >/dev/null 2>&1; then
        log_warn "(L1) NM activation failed"
        return 1
    fi
    sleep 3
    check_data_path
}

# L2 — full modem reset. mmcli renumbers the modem after, so we
# re-resolve the index before driving simple-connect.
recover_level_2() {
    log_info "(L2) nmcli connection down $CONNECTION_ID"
    nmcli connection down "$CONNECTION_ID" >/dev/null 2>&1 || true
    sleep 1
    log_info "(L2) mmcli -m $MODEM_ID --reset"
    if ! mmcli -m "$MODEM_ID" --reset 2>&1 | sed 's/^/    /'; then
        log_warn "(L2) modem reset failed"
        return 1
    fi
    log_info "(L2) waiting for modem to re-enumerate (up to 64s)..."
    local i
    for i in 1 2 3 4 5 6 7 8; do
        sleep 8
        MODEM_ID=$(resolve_modem_id)
        if [ -n "$MODEM_ID" ]; then
            log_info "(L2) modem back as index $MODEM_ID after $((i*8))s"
            break
        fi
    done
    if [ -z "$MODEM_ID" ]; then
        log_warn "(L2) modem did not re-enumerate within 64s"
        return 1
    fi
    # Give the modem a moment to finish initial attach.
    sleep 8
    log_info "(L2) mmcli --simple-connect apn=$APN ip-type=ipv4"
    if ! mmcli -m "$MODEM_ID" --simple-connect="apn=$APN,ip-type=ipv4" 2>&1 \
            | sed 's/^/    /'; then
        log_warn "(L2) simple-connect failed"
        return 1
    fi
    # After a reset, NM observes the new bearer asynchronously and goes
    # through its own activate state machine. Calling `nmcli up` while
    # that's in flight can spuriously return failure for a connection
    # that's actually about to come up. Wait longer than for L1.
    sleep 8
    log_info "(L2) nmcli connection up $CONNECTION_ID"
    if ! nmcli --wait 45 connection up "$CONNECTION_ID" >/dev/null 2>&1; then
        # Final guard: connection may already be activated by NM's own
        # auto-bringup of the new bearer — treat that as success.
        local nm_state
        nm_state=$(nm_get "$CONNECTION_ID" GENERAL.STATE)
        if [ "$nm_state" != "activated" ]; then
            log_warn "(L2) NM activation failed (state=$nm_state)"
            return 1
        fi
        log_info "(L2) NM had already auto-activated — treating as success"
    fi
    sleep 5
    check_data_path
}

# ── Main flow ──────────────────────────────────────────────────────────

log_info "probing data path on wwan0 (modem $MODEM_ID, expect apn=$APN)"
log_bearer_state

if check_data_path; then
    log_ok "data path healthy on wwan0 — no recovery needed"
    exit 0
fi

log_warn "data path NOT healthy (probe to 1.1.1.1 returned no response)"

# Try L1 first — cheap, ~10s, fixes most cases.
log_info "── escalation L1: mmcli simple-disconnect + simple-connect ──"
if recover_level_1; then
    log_ok "L1 recovery succeeded — data path restored"
    log_bearer_state
    exit 0
fi
log_warn "L1 did not restore data path — escalating to L2"

# L2 is heavier (~30-60s, modem disappears briefly) but recovers the
# carrier-state-stuck cases that L1 can't.
log_info "── escalation L2: full modem reset ──"
if recover_level_2; then
    log_ok "L2 recovery succeeded — data path restored"
    log_bearer_state
    exit 0
fi

# Everything we know how to do at the software level. The next step
# would be a USB power-cycle — that requires hardware we don't have
# wired today.
die "all recovery levels exhausted; cellular data path is down. Check journalctl -u ModemManager."
