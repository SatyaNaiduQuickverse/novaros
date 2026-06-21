#!/bin/bash
# cli/cmd/hw.sh — peripheral management: detect / config / enable.
#
#   nova hw [detect]              status of every peripheral (from registry)
#   nova hw config               auto-detect + write per-Pi device paths
#   nova hw enable vision|vtx|cellular [args]
#
# Wraps scripts/configure_hardware.sh, enable_vision.sh, enable_vtx.sh,
# pi_connectivity/install.sh. Changes no runtime behaviour. Honours --dry-run.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../lib/common.sh"
. "$HERE/../lib/registry.sh"
REPO="$(cd "$HERE/../.." && pwd)"

sub="${1:-detect}"; [ $# -gt 0 ] && shift || true

case "$sub" in
  detect|status)
    if [ "$NOVA_JSON" = 1 ]; then
      REC=$(mktemp); trap 'rm -f "$REC"' EXIT
      for row in "${NOVA_PERIPHERALS[@]}"; do
        periph_detect "$row"
        printf '%s\t%s\t%s\t%s\n' "$PD_KEY" "$PD_STATUS" "$PD_DETAIL" "$PD_FIX" >> "$REC"
      done
      python3 -c "
import sys,json
rows=[{'key':p[0],'status':p[1],'detail':p[2],'fix':p[3]} for p in (l.rstrip('\n').split('\t') for l in open('$REC')) if len(p)>=4]
print(json.dumps({'peripherals':rows},indent=2))"
    else
      hdr "peripherals"
      for row in "${NOVA_PERIPHERALS[@]}"; do
        periph_detect "$row"
        if [ "$PD_STATUS" = found ]; then ok "$PD_KEY — $PD_DETAIL"
        else warn "$PD_KEY — $PD_DETAIL"; [ -n "$PD_ENABLE" ] && [ "$PD_ENABLE" != "-" ] && fix_hint "$PD_ENABLE"; fi
      done
      hdr "raw by-id (for reference)"
      say "serial: $(ls /dev/serial/by-id/ 2>/dev/null | tr '\n' ' ' || echo none)"
      say "v4l:    $(ls /dev/v4l/by-id/ 2>/dev/null | grep index0 | tr '\n' ' ' || echo none)"
    fi
    ;;

  config)
    say "auto-configuring per-Pi device paths (ESP serial, front camera)"
    run bash "$REPO/scripts/configure_hardware.sh"
    ;;

  enable)
    target="${1:-}"; [ $# -gt 0 ] && shift || true
    case "$target" in
      vision)   run bash "$REPO/scripts/enable_vision.sh" "$@" ;;
      vtx)      run bash "$REPO/scripts/enable_vtx.sh" "$@" ;;
      cellular) run bash "$REPO/pi_connectivity/install.sh" "${1:-jio}" ;;
      "")       err "usage: nova hw enable vision|vtx|cellular"; exit $NOVA_EX_USAGE ;;
      *)        err "unknown enable target: $target"; fix_hint "vision | vtx | cellular"; exit $NOVA_EX_USAGE ;;
    esac
    ;;

  -h|--help) echo "usage: nova hw [detect|config|enable vision|vtx|cellular]"; exit $NOVA_EX_OK ;;
  *) err "unknown 'nova hw' subcommand: $sub"; fix_hint "detect | config | enable"; exit $NOVA_EX_USAGE ;;
esac
