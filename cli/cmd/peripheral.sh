#!/bin/bash
# cli/cmd/peripheral.sh — see what peripherals are supported and what's plugged in.
#
#   nova peripheral list             the catalog: every supported device type + tier
#   nova peripheral detect           scan plugged Pi devices, classify each
#   nova peripheral status           running peripheral drivers + health (Phase 1.3+)
#
# Read-only. Classifies a plugged device against the catalog (registry.sh); an
# unknown serial device falls through to the generic passthrough (Tier 2), so
# "it connects" is always true. Changes nothing. Honors --json.

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../lib/common.sh"
. "$HERE/../lib/registry.sh"
REPO="$(cd "$HERE/../.." && pwd)"

# Match a by-id name against one catalog row's comma-alt 'match' field.
# Returns 0 on hit. '.*' always hits (the generic catch-all).
_match_row(){ # $1=byid-name  $2=match-field(comma-alt)
    local name="$1" m="$2" re
    [ "$m" = ".*" ] && return 0
    re=$(printf '%s' "$m" | tr ',' '|')
    printf '%s' "$name" | grep -qiE "$re"
}

# Classify one device name → sets CAT_KEY/PROTO/DRIVER/TIER/SAFETY/DESC.
_classify(){ # $1=byid-name  $2=bus(usb-serial|usb-video)
    local name="$1" bus="$2" row k b match proto drv tier safety desc
    for row in "${NOVA_PERIPHERAL_CATALOG[@]}"; do
        IFS='|' read -r k b match proto drv tier safety desc <<<"$row"
        [ "$b" = "$bus" ] || continue
        if _match_row "$name" "$match"; then
            CAT_KEY="$k"; PROTO="$proto"; DRIVER="$drv"; TIER="$tier"; SAFETY="$safety"; DESC="$desc"; return 0
        fi
    done
    CAT_KEY="unknown"; PROTO="?"; DRIVER="generic"; TIER="2"; SAFETY="passive"; DESC="unclassified — generic passthrough"
    return 0
}

sub="${1:-detect}"; [ $# -gt 0 ] && shift || true

case "$sub" in
  list)
    if [ "$NOVA_JSON" = 1 ]; then
      { echo '{"catalog":['; first=1
        for row in "${NOVA_PERIPHERAL_CATALOG[@]}"; do
          IFS='|' read -r k b m p d t s desc <<<"$row"
          [ $first = 1 ] || echo ','; first=0
          printf '{"key":"%s","bus":"%s","protocol":"%s","driver":"%s","tier":%s,"safety":"%s","desc":"%s"}' "$k" "$b" "$p" "$d" "$t" "$s" "$desc"
        done; echo ']}'; }
    else
      hdr "supported peripheral types (catalog)"
      printf "  %-15s %-11s %-15s %-16s %-4s %s\n" KEY BUS PROTOCOL DRIVER TIER DESC >&2
      for row in "${NOVA_PERIPHERAL_CATALOG[@]}"; do
        IFS='|' read -r k b m p d t s desc <<<"$row"
        printf "  %-15s %-11s %-15s %-16s T%-3s %s\n" "$k" "$b" "$p" "$d" "$t" "$desc" >&2
      done
      say ""
      say "Tier 1 = works via the Cube/MAVROS (no build)  ·  Tier 2 = generic passthrough (config only)  ·  Tier 3 = driver container"
    fi
    ;;

  detect)
    serial=$(ls /dev/serial/by-id/ 2>/dev/null)
    video=$(ls /dev/v4l/by-id/ 2>/dev/null | grep index0)
    if [ "$NOVA_JSON" = 1 ]; then
      echo '{"devices":['; first=1
      for n in $serial; do _classify "$n" usb-serial
        [ $first = 1 ] || echo ','; first=0
        printf '{"device":"%s","bus":"usb-serial","type":"%s","protocol":"%s","driver":"%s","tier":%s,"safety":"%s"}' "$n" "$CAT_KEY" "$PROTO" "$DRIVER" "$TIER" "$SAFETY"
      done
      for n in $video; do _classify "$n" usb-video
        [ $first = 1 ] || echo ','; first=0
        printf '{"device":"%s","bus":"usb-video","type":"%s","protocol":"%s","driver":"%s","tier":%s,"safety":"%s"}' "$n" "$CAT_KEY" "$PROTO" "$DRIVER" "$TIER" "$SAFETY"
      done
      echo ']}'
    else
      hdr "plugged-in peripherals (classified)"
      [ -z "$serial$video" ] && { warn "no serial/video peripherals found"; exit 0; }
      for n in $serial; do _classify "$n" usb-serial
        tag="$CAT_KEY"; [ "$CAT_KEY" = unknown ] && tag="unknown→generic"
        ok "$tag  [T$TIER $SAFETY]  $PROTO via $DRIVER"
        say "        $n"
      done
      for n in $video; do _classify "$n" usb-video
        ok "$CAT_KEY  [T$TIER $SAFETY]  $PROTO via $DRIVER"
        say "        $n"
      done
      say ""
      say "Anything 'unknown' still connects via generic passthrough (Tier 2)."
    fi
    ;;

  status)
    hdr "peripheral bridges (running drivers)"
    run python3 "$REPO/scripts/peripheral_manager.py" status
    ;;

  plan)
    hdr "peripheral reconcile — PLAN (no changes)"
    say "what auto-bridging would start/stop for the currently plugged devices:"
    run python3 "$REPO/scripts/peripheral_manager.py" plan
    ;;

  reconcile|apply)
    hdr "peripheral reconcile — APPLY"
    run python3 "$REPO/scripts/peripheral_manager.py" apply
    ;;

  -h|--help) echo "usage: nova peripheral list|detect|status|plan|reconcile"; exit $NOVA_EX_OK ;;
  *) err "unknown 'nova peripheral' subcommand: $sub"; fix_hint "list | detect | status | plan | reconcile"; exit $NOVA_EX_USAGE ;;
esac
