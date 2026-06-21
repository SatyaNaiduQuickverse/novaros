#!/bin/bash
# cli/cmd/peripheral.sh — see/manage pluggable peripherals (thin front-end).
#
#   nova peripheral list                supported device types (catalog)
#   nova peripheral detect              classify what's plugged in
#   nova peripheral status              running passthrough bridges + health
#   nova peripheral plan                what auto-bridging would do (no changes)
#   nova peripheral reconcile           start/stop bridges to match plugged devices
#   nova peripheral bridge <dev> [--baud N] [--port P] [--name X]   one-shot bring-up
#   nova peripheral add <match> [--baud N] [--name X]               persist a baud override
#
# All classification + reconcile logic lives in scripts/peripheral_manager.py,
# which reads the neutral catalog cli/lib/peripherals.json. This file only
# dispatches + renders. Read-only except reconcile/bridge/add. Honors --json.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../lib/common.sh"
REPO="$(cd "$HERE/../.." && pwd)"
MGR=("python3" "$REPO/scripts/peripheral_manager.py")

sub="${1:-detect}"; [ $# -gt 0 ] && shift || true

case "$sub" in
  list)
    if [ "$NOVA_JSON" = 1 ]; then "${MGR[@]}" catalog; else
      hdr "supported peripheral types (catalog)"
      "${MGR[@]}" catalog | python3 -c "
import sys,json
rows=json.load(sys.stdin)['catalog']
print('  %-15s %-11s %-15s %-18s %-4s %s'%('KEY','BUS','PROTOCOL','DRIVER','TIER','DESC'))
for r in rows:
    print('  %-15s %-11s %-15s %-18s T%-3s %s'%(r['key'],r['bus'],r['protocol'],r['driver'],r['tier'],r['desc']))" >&2
      say ""
      say "Tier 1 = via the Cube/MAVROS (no build)  ·  Tier 2 = generic passthrough (config only)  ·  Tier 3 = driver container"
    fi
    ;;

  detect)
    if [ "$NOVA_JSON" = 1 ]; then "${MGR[@]}" detect; else
      hdr "plugged-in peripherals (classified)"
      lines=$("${MGR[@]}" detect | python3 -c "
import sys,json
ds=json.load(sys.stdin)['devices']
for x in ds:
    t=x['type'] if x['type']!='unknown' else 'unknown->generic'
    print('%s|T%s %s|%s via %s|%s'%(t,x['tier'],x['safety'],x['protocol'],x['driver'],x['byid']))")
      if [ -z "$lines" ]; then warn "no serial/video peripherals found"; exit 0; fi
      while IFS='|' read -r t ts dv byid; do ok "$t  [$ts]  $dv"; say "      $byid"; done <<<"$lines"
      say ""
      say "Anything 'unknown' still connects via generic passthrough (Tier 2)."
    fi
    ;;

  status)   hdr "peripheral bridges (running drivers)"; "${MGR[@]}" status ;;

  plan)
    hdr "peripheral reconcile — PLAN (no changes)"
    say "what auto-bridging would start/stop for the currently plugged devices:"
    "${MGR[@]}" plan
    ;;

  reconcile|apply)
    hdr "peripheral reconcile — APPLY"
    run "${MGR[@]}" apply
    ;;

  bridge)
    dev="${1:-}"; [ $# -gt 0 ] && shift || true
    baud=115200; port=5005; name=""
    while [ $# -gt 0 ]; do case "$1" in
      --baud) baud="${2:-115200}"; shift 2 ;;
      --port) port="${2:-5005}"; shift 2 ;;
      --name) name="${2:-}"; shift 2 ;;
      *) err "unknown flag: $1"; exit $NOVA_EX_USAGE ;;
    esac; done
    [ -n "$dev" ] || { err "usage: nova peripheral bridge <device> [--baud N] [--port P] [--name X]"; fix_hint "device = a /dev/serial/by-id/... path (see 'nova peripheral detect')"; exit $NOVA_EX_USAGE; }
    hdr "bridge $dev @ ${baud}"
    bargs=(bridge "$dev" --baud "$baud" --port "$port"); [ -n "$name" ] && bargs+=(--name "$name")
    run "${MGR[@]}" "${bargs[@]}"; rc=$?
    [ "$NOVA_DRYRUN" = 1 ] && exit $NOVA_EX_OK
    if [ "$rc" = 0 ]; then say "→ data at http://localhost:$port/lines  (health: :$port/healthz)"
    else err "bridge failed (see error above)"; exit $NOVA_EX_FAIL; fi
    ;;

  add)
    match="${1:-}"; [ $# -gt 0 ] && shift || true
    baud=115200; name=""
    while [ $# -gt 0 ]; do case "$1" in
      --baud) baud="${2:-115200}"; shift 2 ;;
      --name) name="${2:-}"; shift 2 ;;
      *) err "unknown flag: $1"; exit $NOVA_EX_USAGE ;;
    esac; done
    [ -n "$match" ] || { err "usage: nova peripheral add <device-substring> [--baud N] [--name X]"; exit $NOVA_EX_USAGE; }
    conf="${NOVA_PERIPH_CONF:-/etc/nova/peripherals.conf}"
    if [ "$NOVA_DRYRUN" = 1 ]; then say "[dry-run] would append to $conf: $match|$baud|$name"; exit $NOVA_EX_OK; fi
    mkdir -p "$(dirname "$conf")" 2>/dev/null || { err "cannot write $conf"; fix_hint "sudo nova peripheral add ..."; exit $NOVA_EX_FAIL; }
    printf '%s|%s|%s\n' "$match" "$baud" "$name" >> "$conf" 2>/dev/null \
      && ok "saved: $match → ${baud} baud${name:+ (name $name)} in $conf" \
      || { err "cannot write $conf (need root?)"; fix_hint "sudo nova peripheral add $match --baud $baud"; exit $NOVA_EX_FAIL; }
    say "applies on next 'nova peripheral reconcile' or hot-plug event"
    ;;

  -h|--help) echo "usage: nova peripheral list|detect|status|plan|reconcile|bridge <dev>|add <match>"; exit $NOVA_EX_OK ;;
  *) err "unknown 'nova peripheral' subcommand: $sub"; fix_hint "list|detect|status|plan|reconcile|bridge|add"; exit $NOVA_EX_USAGE ;;
esac
