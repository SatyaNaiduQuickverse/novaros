#!/bin/bash
# cli/cmd/gimbal.sh — gimbal aim + camera trigger (via the FC, MAVLink).
#
#   nova gimbal aim <pitch_deg> <yaw_deg> [roll_deg]   point the gimbal
#   nova gimbal roi <lat> <lon> [alt]                  point at a GPS location
#   nova gimbal trigger                                trigger the camera shutter
#
# Wraps the drone-control /gimbal/* and /camera/trigger endpoints (MAVLink
# DO_MOUNT_CONTROL / DO_SET_ROI_LOCATION / DO_DIGICAM_CONTROL). The FC needs a
# mount/camera configured or it rejects. aim/roi actuate → confirmation gated
# (--yes to skip); trigger is benign. Honors --dry-run. No service code change.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../lib/common.sh"
DC="$NOVA_DRONE_URL"

num='^-?[0-9]+([.][0-9]+)?$'
sub="${1:-}"; [ $# -gt 0 ] && shift || true

case "$sub" in
  aim)
    pitch="${1:-}"; yaw="${2:-}"; roll="${3:-0}"
    [[ "$pitch" =~ $num && "$yaw" =~ $num ]] || { err "usage: nova gimbal aim <pitch_deg> <yaw_deg> [roll_deg]"; exit $NOVA_EX_USAGE; }
    confirm "Aim gimbal pitch=$pitch yaw=$yaw roll=$roll?" || { warn cancelled; exit $NOVA_EX_OK; }
    hdr "gimbal aim"
    report_result "$(post_json "$DC/gimbal/aim" "{\"pitch_deg\":$pitch,\"yaw_deg\":$yaw,\"roll_deg\":$roll}")" || exit $NOVA_EX_FAIL ;;

  roi)
    lat="${1:-}"; lon="${2:-}"; alt="${3:-0}"
    [[ "$lat" =~ $num && "$lon" =~ $num ]] || { err "usage: nova gimbal roi <lat> <lon> [alt]"; exit $NOVA_EX_USAGE; }
    confirm "Point gimbal at $lat,$lon (alt $alt)?" || { warn cancelled; exit $NOVA_EX_OK; }
    hdr "gimbal roi"
    report_result "$(post_json "$DC/gimbal/roi" "{\"lat\":$lat,\"lon\":$lon,\"alt\":$alt}")" || exit $NOVA_EX_FAIL ;;

  trigger)
    hdr "camera trigger"
    report_result "$(post_json "$DC/camera/trigger")" || exit $NOVA_EX_FAIL ;;

  -h|--help) echo "usage: nova gimbal aim <pitch> <yaw> [roll] | roi <lat> <lon> [alt] | trigger"; exit $NOVA_EX_OK ;;
  *) err "unknown 'nova gimbal' subcommand: $sub"; fix_hint "aim | roi | trigger"; exit $NOVA_EX_USAGE ;;
esac
