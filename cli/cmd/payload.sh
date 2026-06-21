#!/bin/bash
# cli/cmd/payload.sh — generic payload actuation (servo / gripper / relay).
#
#   nova payload servo <ch> <pwm>     set a servo/PWM output (800-2200us)
#   nova payload gripper grab|release grab/release a gripper
#   nova payload relay <n> on|off     switch a relay output
#
# These ACTUATE hardware → every command is behind a confirmation gate
# (confirm(); --yes to skip; refused on a blind pipe) and honors --dry-run.
# Drives ArduPilot's reassignable outputs over MAVROS — the FC must have the
# matching SERVOn_FUNCTION/GRIP_ENABLE configured or it rejects. No service code
# change here; this wraps the drone-control /payload/* endpoints.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../lib/common.sh"
DC="$NOVA_DRONE_URL"

sub="${1:-}"; [ $# -gt 0 ] && shift || true

case "$sub" in
  servo)
    ch="${1:-}"; pwm="${2:-}"
    [[ "$ch" =~ ^[0-9]+$ && "$pwm" =~ ^[0-9]+$ ]] || { err "usage: nova payload servo <ch 1-16> <pwm 800-2200>"; exit $NOVA_EX_USAGE; }
    confirm "Drive servo channel $ch to ${pwm}us? (actuates payload hardware)" || { warn cancelled; exit $NOVA_EX_OK; }
    hdr "payload servo"
    report_result "$(post_json "$DC/payload/servo" "{\"channel\":$ch,\"pwm\":$pwm}")" || exit $NOVA_EX_FAIL ;;

  gripper)
    act="${1:-}"
    [ "$act" = grab ] || [ "$act" = release ] || { err "usage: nova payload gripper grab|release"; exit $NOVA_EX_USAGE; }
    confirm "Gripper $act now?" || { warn cancelled; exit $NOVA_EX_OK; }
    hdr "payload gripper"
    report_result "$(post_json "$DC/payload/gripper" "{\"action\":\"$act\"}")" || exit $NOVA_EX_FAIL ;;

  relay)
    n="${1:-}"; st="${2:-}"
    [[ "$n" =~ ^[0-9]+$ ]] && { [ "$st" = on ] || [ "$st" = off ]; } || { err "usage: nova payload relay <n> on|off"; exit $NOVA_EX_USAGE; }
    confirm "Switch relay $n $st?" || { warn cancelled; exit $NOVA_EX_OK; }
    hdr "payload relay"
    on=$([ "$st" = on ] && echo true || echo false)
    report_result "$(post_json "$DC/payload/relay" "{\"relay\":$n,\"on\":$on}")" || exit $NOVA_EX_FAIL ;;

  -h|--help) echo "usage: nova payload servo <ch> <pwm> | gripper grab|release | relay <n> on|off"; exit $NOVA_EX_OK ;;
  *) err "unknown 'nova payload' subcommand: $sub"; fix_hint "servo | gripper | relay"; exit $NOVA_EX_USAGE ;;
esac
