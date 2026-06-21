#!/bin/bash
# cli/cmd/fly.sh — flight control front door (wraps drone-control :8080).
#
#   nova fly telem                 read-only state/battery/GPS readout
#   nova fly mode <name>           set flight mode (POST /mode)
#   nova fly arm                   arm for manual flight (POST /control/arm)   [confirm]
#   nova fly disarm                graceful disarm (POST /control/disarm)
#   nova fly land                  LAND mode  (POST /mode land)
#   nova fly rtl                   RTL mode   (POST /mode rtl)                  [confirm]
#   nova fly kill                  EMERGENCY force-disarm (POST /disarm/force)
#
# This commands a REAL aircraft. Arming and RTL require confirmation (skip with
# --yes; refused on a blind pipe). `kill` is an emergency stop — it runs
# immediately and loudly, no prompt. Honours --dry-run (shows the exact request,
# commands nothing). Changes no service code — pure HTTP wrapper.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../lib/common.sh"
. "$HERE/../lib/registry.sh"
DC="$NOVA_DRONE_URL"

MODES="stabilize alt_hold loiter auto guided brake rtl land poshold acro smart_rtl autotune"

# Quick connected/armed/mode snapshot. Echoes "conn|armed|mode" or "" on no API.
fc_snapshot(){ jget "$DC/telemetry/state" "f\"{d['connected']}|{d['armed']}|{d['mode']}\""; }

require_api(){
    local s; s=$(fc_snapshot)
    [ -n "$s" ] && return 0
    err "drone-control API not responding ($DC)"; fix_hint "nova doctor; nova fix mavros"
    return 1
}

sub="${1:-telem}"; [ $# -gt 0 ] && shift || true

case "$sub" in
  telem|status)
    if ! require_api && [ "$NOVA_DRYRUN" != 1 ]; then exit $NOVA_EX_UNAVAIL; fi
    st=$(fc_snapshot); IFS='|' read -r conn armed mode <<<"${st:-||}"
    batt=$(jget "$DC/telemetry/battery" "f\"{d['voltage']:.1f}V {d['percentage']:.0f}%\"")
    gps=$(jget  "$DC/telemetry/gps"     "f\"fix={d['fix_type']} sats={d['satellites']}\"")
    if [ "$NOVA_JSON" = 1 ]; then
      curl -s -m "$NOVA_HTTP_TIMEOUT" "$DC/telemetry/state" 2>/dev/null
      echo
    else
      hdr "flight state"
      [ "$conn" = True ] && ok "connected — mode=$mode armed=$armed" || err "FC not connected (conn=$conn)"
      [ -n "$batt" ] && say "battery : $batt"
      [ -n "$gps" ]  && say "gps     : $gps"
    fi
    ;;

  rc)
    # RC channels as decoded by the FC (CRSF/SBUS/PPM/etc auto-detected there).
    if ! require_api && [ "$NOVA_DRYRUN" != 1 ]; then exit $NOVA_EX_UNAVAIL; fi
    if [ "$NOVA_JSON" = 1 ]; then
      curl -s -m "$NOVA_HTTP_TIMEOUT" "$DC/telemetry/rc_in" 2>/dev/null; echo
    else
      hdr "RC input (decoded by the flight controller)"
      n=$(jget "$DC/telemetry/rc_in" "len(d['channels'])")
      if [ "${n:-0}" -gt 0 ]; then
        jget "$DC/telemetry/rc_in" "chr(10).join(f'  ch{i+1:<2} {v} us' for i,v in enumerate(d['channels']))"
        ok "$n channels live"
      else
        warn "no RC channels — no receiver feeding the FC (or no RF link)"
        fix_hint "wire the receiver to the Cube (CRSF/SBUS/PPM auto-detect); SBUS needs an inverter. See docs/PERIPHERALS.md"
      fi
    fi
    ;;

  mode)
    m="${1:-}"; [ $# -gt 0 ] && shift || true
    [ -z "$m" ] && { err "usage: nova fly mode <name>"; fix_hint "modes: $MODES"; exit $NOVA_EX_USAGE; }
    if ! printf '%s ' $MODES | grep -qw "$m"; then
      err "unknown mode: $m"; fix_hint "valid: $MODES"; exit $NOVA_EX_USAGE
    fi
    # RTL/land/auto/guided move the aircraft on their own → confirm RTL.
    if [ "$m" = rtl ] || [ "$m" = smart_rtl ]; then
      confirm "Switch to ${m^^}? The aircraft will fly home autonomously." || { warn "cancelled"; exit $NOVA_EX_OK; }
    fi
    hdr "mode → $m"
    report_result "$(post_json "$DC/mode" "{\"mode\":\"$m\"}")" || exit $NOVA_EX_FAIL
    ;;

  arm)
    require_api || { [ "$NOVA_DRYRUN" = 1 ] || exit $NOVA_EX_UNAVAIL; }
    st=$(fc_snapshot); IFS='|' read -r conn armed mode <<<"${st:-||}"
    [ "$armed" = True ] && { ok "already armed (mode=$mode)"; exit $NOVA_EX_OK; }
    hdr "ARM"
    say "FC: connected=$conn mode=$mode"
    confirm "ARM the aircraft now? Motors will be live." || { warn "cancelled — not armed"; exit $NOVA_EX_OK; }
    report_result "$(post_json "$DC/control/arm")" || exit $NOVA_EX_FAIL
    ;;

  disarm)
    require_api || { [ "$NOVA_DRYRUN" = 1 ] || exit $NOVA_EX_UNAVAIL; }
    hdr "disarm"
    report_result "$(post_json "$DC/control/disarm")" || exit $NOVA_EX_FAIL
    ;;

  land)
    hdr "LAND"
    report_result "$(post_json "$DC/mode" "{\"mode\":\"land\"}")" || exit $NOVA_EX_FAIL
    ;;

  rtl)
    confirm "Switch to RTL? The aircraft will fly home autonomously." || { warn "cancelled"; exit $NOVA_EX_OK; }
    hdr "RTL"
    report_result "$(post_json "$DC/mode" "{\"mode\":\"rtl\"}")" || exit $NOVA_EX_FAIL
    ;;

  kill|estop|force-disarm)
    # Emergency stop: immediate, no prompt (waiting could mean a crash).
    err "EMERGENCY FORCE-DISARM — motors will cut immediately"
    report_result "$(post_json "$DC/disarm/force")" || exit $NOVA_EX_FAIL
    ;;

  -h|--help)
    echo "usage: nova fly telem|rc|mode <name>|arm|disarm|land|rtl|kill"
    echo "modes: $MODES"; exit $NOVA_EX_OK ;;
  *) err "unknown 'nova fly' subcommand: $sub"; fix_hint "telem | rc | mode | arm | disarm | land | rtl | kill"; exit $NOVA_EX_USAGE ;;
esac
