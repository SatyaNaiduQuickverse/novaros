#!/bin/bash
# cli/cmd/fix.sh — one-command recoveries for the recurring failure modes.
#
#   nova fix mavros    reconnect MAVROS↔FC (POST /system/reconnect_mavros)
#   nova fix esp       recover the ESP bridge link (serial / MAC drift / replug)
#   nova fix tx        (no-op — downlink removed 2026-07-29, uplink-only)
#   nova fix modem     cellular bearer/CFUN recovery (recover-bearer.sh)
#   nova fix link      reset the ELRS uplink (restart elrs-telemetry)
#
# Safe, reversible actions run automatically; physical actions (replug,
# power-cycle, reboot) are always instructed, never performed. Honours
# --dry-run. Changes no service code.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../lib/common.sh"
. "$HERE/../lib/registry.sh"
REPO="$(cd "$HERE/../.." && pwd)"

target="${1:-}"; [ $# -gt 0 ] && shift || true

case "$target" in
  mavros)
    hdr "fix: reconnect MAVROS"
    run curl -s -m 8 -X POST http://localhost:8080/system/reconnect_mavros >/dev/null 2>&1
    sleep 3
    c=$(jget http://localhost:8080/telemetry "d['state']['connected']")
    if [ "$c" = True ]; then ok "FC reconnected"; exit $NOVA_EX_OK
    else err "still not connected"; fix_hint "check FC on USB ('nova hw detect'); container loop? 'docker logs drone-control'"; exit $NOVA_EX_FAIL; fi
    ;;

  esp)
    hdr "fix: ESP bridge"
    dev=$(ls /dev/serial/by-id/ 2>/dev/null | grep -i Espressif | head -1)
    if [ -z "$dev" ]; then
      err "ESP not on USB"
      fix_hint "replug the ESP (ideally a powered hub); if a whole USB hub vanished and dmesg shows 'error -71', the bus is wedged → sudo reboot"
      exit $NOVA_EX_FAIL
    fi
    ok "ESP present: $dev"
    # MAC drift vs compose?
    cfg=$(grep -oE 'usb-Espressif_USB_JTAG_serial_debug_unit_[0-9A-Fa-f:]+-if00' "$REPO/modules/elrs_telemetry/docker-compose.yml" 2>/dev/null | head -1)
    if [ -n "$cfg" ] && [ "$cfg" != "$dev" ]; then
      warn "compose points at $cfg (drift) — re-applying config"
      run bash "$REPO/scripts/configure_hardware.sh"
      svc_restart elrs-telemetry >/dev/null 2>&1
    fi
    # daemon serial connected?
    if [ "$(jget http://localhost:5003/stats "d['serial_connected']")" != True ]; then
      warn "daemon serial down — restarting elrs-telemetry"
      svc_restart elrs-telemetry >/dev/null 2>&1; sleep 3
    fi
    [ "$(jget http://localhost:5003/stats "d['serial_connected']")" = True ] && { ok "ESP serial connected"; exit $NOVA_EX_OK; }
    err "ESP serial still down"; fix_hint "docker logs elrs-telemetry; replug ESP"; exit $NOVA_EX_FAIL
    ;;

  tx)
    hdr "fix: downlink Tx"
    # [DOWNLINK REMOVED 2026-07-29] Uplink-only architecture — there is no
    # downlink Tx to recover. This command is a no-op now.
    warn "downlink has been removed from this architecture (uplink-only)"
    fix_hint "nothing to fix here; for the uplink use 'nova fix esp' / 'nova fix link'"
    exit $NOVA_EX_OK
    ;;

  modem)
    hdr "fix: cellular bearer/modem"
    if [ "$NOVA_DRYRUN" != 1 ] && [ "$(id -u)" -ne 0 ]; then
      err "must run as root"; fix_hint "sudo nova fix modem [carrier]"; exit $NOVA_EX_USAGE
    fi
    run bash "$REPO/pi_connectivity/lib/recover-bearer.sh" "${1:-jio}"
    ;;

  link)
    hdr "fix: ELRS uplink reset"
    # [DOWNLINK REMOVED 2026-07-29] uplink-only — reset the uplink daemon, not producers.
    warn "restarting the uplink daemon (elrs-telemetry) to re-establish the link"
    svc_restart elrs-telemetry >/dev/null 2>&1
    ok "uplink daemon restarted — give the RX ~7-10s to reacquire"
    fix_hint "if uplink LQ stays 0: ground not transmitting, or antenna fault (nova doctor)"
    exit $NOVA_EX_OK
    ;;

  -h|--help|"") echo "usage: nova fix mavros|esp|tx|modem|link"; exit $NOVA_EX_OK ;;
  *) err "unknown fix target: $target"; fix_hint "mavros | esp | tx | modem | link"; exit $NOVA_EX_USAGE ;;
esac
