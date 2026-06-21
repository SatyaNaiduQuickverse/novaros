#!/bin/bash
# cli/cmd/cal.sh — calibration + bench safety (wraps drone-control :8080).
#
#   nova cal status                what's available (armed state gates cal)
#   nova cal gyro                  gyro cal (hold still)
#   nova cal level                 level-horizon / AHRS trim (on a flat surface)
#   nova cal baro                  reset barometer ground datum
#   nova cal accel [--full]        accel: simple (level) | --full 6-point interactive
#   nova cal compass               onboard compass cal + live progress
#   nova cal motor <n> [--throttle PCT] [--duration S]   spin one motor   [PROPS OFF]
#   nova cal motor-stop            emergency stop the motor test
#   nova cal reboot-fc             reboot the flight controller (needed after compass)
#
# All cal requires DISARMED. Motor test SPINS A MOTOR — remove props first; it is
# gated behind a typed confirmation. Honours --dry-run. No service code changes.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../lib/common.sh"
. "$HERE/../lib/registry.sh"
DC="$NOVA_DRONE_URL"

# Guard: refuse cal while armed (the FC would reject anyway — fail fast + clear).
guard_disarmed(){
    [ "$NOVA_DRYRUN" = 1 ] && return 0
    local armed; armed=$(jget "$DC/telemetry/state" "d['armed']")
    [ -z "$armed" ] && { err "drone-control API not responding ($DC)"; fix_hint "nova doctor"; return 1; }
    [ "$armed" = True ] && { err "aircraft is ARMED — disarm before calibrating"; fix_hint "nova fly disarm"; return 1; }
    return 0
}

sub="${1:-status}"; [ $# -gt 0 ] && shift || true

case "$sub" in
  status)
    raw=$(curl -s -m "$NOVA_HTTP_TIMEOUT" "$DC/calibration/status" 2>/dev/null)
    [ -z "$raw" ] && { err "drone-control API not responding ($DC)"; fix_hint "nova doctor"; exit $NOVA_EX_UNAVAIL; }
    if [ "$NOVA_JSON" = 1 ]; then echo "$raw"; else
      hdr "calibration status"
      printf '%s' "$raw" | python3 -c "
import sys,json; d=json.load(sys.stdin)
print('connected=%s armed=%s mode=%s'%(d.get('connected'),d.get('armed'),d.get('mode')))
for k,v in (d.get('available') or {}).items(): print('  %-14s %s'%(k,'yes' if v else 'no'))" >&2
    fi
    ;;

  gyro)   guard_disarmed || exit $NOVA_EX_FAIL
          confirm "Calibrate gyros? Keep the aircraft completely still." || { warn cancelled; exit $NOVA_EX_OK; }
          hdr "gyro cal"; report_result "$(post_json "$DC/calibration/gyro")" || exit $NOVA_EX_FAIL ;;

  level)  guard_disarmed || exit $NOVA_EX_FAIL
          confirm "Set level horizon? Aircraft must be on a flat, level surface." || { warn cancelled; exit $NOVA_EX_OK; }
          hdr "level horizon"; report_result "$(post_json "$DC/calibration/level_horizon")" || exit $NOVA_EX_FAIL ;;

  baro)   guard_disarmed || exit $NOVA_EX_FAIL
          hdr "baro reset"; report_result "$(post_json "$DC/calibration/baro")" || exit $NOVA_EX_FAIL ;;

  accel)
    guard_disarmed || exit $NOVA_EX_FAIL
    if [ "${1:-}" != "--full" ]; then
      confirm "Simple accel cal (level only)? Place flat and still." || { warn cancelled; exit $NOVA_EX_OK; }
      hdr "accel (simple)"; report_result "$(post_json "$DC/calibration/accel/simple")" || exit $NOVA_EX_FAIL
    else
      hdr "accel (6-point)"
      confirm "Run 6-point accel cal? You'll be prompted to reposition the aircraft." || { warn cancelled; exit $NOVA_EX_OK; }
      report_result "$(post_json "$DC/calibration/accel/start")" || exit $NOVA_EX_FAIL
      # walk the 6 positions from the API's own instruction list
      raw=$(curl -s -m "$NOVA_HTTP_TIMEOUT" "$DC/calibration/accel/positions" 2>/dev/null)
      n=$(printf '%s' "$raw" | python3 -c "import sys,json;print(len(json.load(sys.stdin)))" 2>/dev/null)
      for i in $(seq 1 "${n:-6}"); do
        label=$(printf '%s' "$raw" | python3 -c "import sys,json;d=json.load(sys.stdin);print(d[$i-1]['label']+' — '+d[$i-1]['instruction'])" 2>/dev/null)
        confirm "Position $i: $label  (confirm when in place)" || { warn "aborted at position $i"; exit $NOVA_EX_OK; }
        report_result "$(post_json "$DC/calibration/accel/position" "{\"position\":$i}")"
      done
      ok "6-point accel cal sequence complete"
    fi
    ;;

  compass)
    guard_disarmed || exit $NOVA_EX_FAIL
    confirm "Start compass cal? You'll rotate the aircraft through all axes (~60s)." || { warn cancelled; exit $NOVA_EX_OK; }
    hdr "compass cal"
    report_result "$(post_json "$DC/calibration/compass/start" '{"autosave":true}')" || exit $NOVA_EX_FAIL
    [ "$NOVA_DRYRUN" = 1 ] && exit $NOVA_EX_OK
    say "rotate the aircraft slowly through every orientation; live progress:"
    for _ in $(seq 1 120); do   # ~120s ceiling
      line=$(jget "$DC/calibration/compass/progress" "f\"{d['active']}|{(d.get('progress') or {}).get('completion_pct','?')}|{(d.get('progress') or {}).get('cal_status_name','')}|{(d.get('report') or {}).get('cal_status_name','')}\"")
      IFS='|' read -r active pct pstat rstat <<<"${line:-||}"
      [ -z "$active" ] && { warn "progress unavailable"; break; }
      if [ "$active" = True ]; then printf '\r  %3s%% %-20s' "${pct:-?}" "$pstat" >&2
      else
        printf '\n' >&2
        case "$rstat" in
          SUCCESS) ok "compass cal SUCCESS — reboot FC to load offsets: nova cal reboot-fc"; break ;;
          "")      warn "cal ended (no report)"; break ;;
          *)       err "compass cal ended: $rstat"; break ;;
        esac
      fi
      sleep 1
    done
    ;;

  motor)
    n="${1:-}"; [ $# -gt 0 ] && shift || true
    thr=10; dur=2
    while [ $# -gt 0 ]; do case "$1" in
      --throttle) thr="${2:-10}"; shift 2 ;;
      --duration) dur="${2:-2}"; shift 2 ;;
      *) err "unknown motor flag: $1"; exit $NOVA_EX_USAGE ;;
    esac; done
    [[ "$n" =~ ^[0-9]+$ ]] || { err "usage: nova cal motor <n> [--throttle PCT] [--duration S]"; exit $NOVA_EX_USAGE; }
    guard_disarmed || exit $NOVA_EX_FAIL
    err "MOTOR TEST — motor $n will SPIN at ${thr}% for ${dur}s"
    confirm "Are the PROPELLERS REMOVED and the area clear?" || { warn "cancelled — props must be off"; exit $NOVA_EX_OK; }
    hdr "motor test"
    report_result "$(post_json "$DC/calibration/motor_test" "{\"motor\":$n,\"throttle_pct\":$thr,\"duration_s\":$dur,\"mode\":\"single\"}")" || exit $NOVA_EX_FAIL
    fix_hint "emergency stop: nova cal motor-stop"
    ;;

  motor-stop)
    err "STOP motor test"
    report_result "$(post_json "$DC/calibration/motor_test/stop")" || exit $NOVA_EX_FAIL ;;

  reboot-fc)
    guard_disarmed || exit $NOVA_EX_FAIL
    confirm "Reboot the flight controller now? (MAVROS reconnects ~12s later)" || { warn cancelled; exit $NOVA_EX_OK; }
    hdr "reboot FC"; report_result "$(post_json "$DC/calibration/reboot_fc")" || exit $NOVA_EX_FAIL ;;

  -h|--help)
    echo "usage: nova cal status|gyro|level|baro|accel [--full]|compass|motor <n>|motor-stop|reboot-fc"; exit $NOVA_EX_OK ;;
  *) err "unknown 'nova cal' subcommand: $sub"; fix_hint "status|gyro|level|baro|accel|compass|motor|motor-stop|reboot-fc"; exit $NOVA_EX_USAGE ;;
esac
