#!/bin/bash
# boot_link_timer.sh — measure how long after boot the native ELRS link comes up.
#
# Runs once per boot via nova-boot-link-timer.service. Polls :5003 and records
# the kernel-uptime (/proc/uptime — seconds since kernel init) at each milestone,
# then appends ONE row to a persistent log. Read it after a power-cycle to see
# "boot → link" timing. (Add ~3 s of firmware/bootloader for true power-on time.)
#
# Milestones:
#   serial_up    = daemon opened the ESP serial
#   downlink_up  = Tx being fed (bytes_out climbing) — the drone RF path is live
#   uplink_lock  = uplink_lq>0 (drone hearing the ground) — needs ground TX on;
#                  logged as NOLINK if it doesn't lock within a 30 s grace.
set -u
LOG="${BOOT_LINK_LOG:-/home/novaedge1/nova_rf_captures/boot_link_timing.log}"
DEADLINE="${BOOT_LINK_DEADLINE:-90}"
mkdir -p "$(dirname "$LOG")" 2>/dev/null

up(){ awk '{print $1}' /proc/uptime; }
get(){ curl -s -m1 "http://127.0.0.1:5003/$1" 2>/dev/null; }

t_serial=""; t_dn=""; t_up=""; prev_bo=""
while :; do
    now=$(up)
    # one curl + one python for serial AND bytes_out (fast, reliable)
    read -r serial bo <<<"$(get stats | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d.get("serial_connected"), d.get("bytes_out",0))' 2>/dev/null)"
    # uplink lock only matters once serial is up (and needs the ground TX on)
    lq=0
    [ -n "$t_serial" ] && lq=$(get link | python3 -c 'import sys,json;print(json.load(sys.stdin).get("link",{}).get("uplink_lq",0) or 0)' 2>/dev/null)

    [ -z "$t_serial" ] && [ "$serial" = "True" ] && t_serial="$now"
    if [ -z "$t_dn" ] && [ -n "$prev_bo" ] && [ -n "$bo" ] && [ "$bo" -gt "$prev_bo" ] 2>/dev/null; then t_dn="$now"; fi
    [ -z "$t_up" ] && [ -n "$lq" ] && [ "$lq" -gt 0 ] 2>/dev/null && t_up="$now"
    prev_bo="$bo"

    # done: downlink up + (uplink locked OR 30 s grace after downlink elapsed)
    if [ -n "$t_dn" ]; then
        [ -n "$t_up" ] && break
        g=$(awk -v a="$now" -v b="$t_dn" -v gr="${BOOT_LINK_UPLINK_GRACE:-30}" 'BEGIN{print (a>b+gr)?1:0}')
        [ "$g" = 1 ] && break
    fi
    o=$(awk -v a="$now" -v b="$DEADLINE" 'BEGIN{print (a>b)?1:0}')
    [ "$o" = 1 ] && break
    sleep 0.3
done

stamp=$(date -u +%FT%TZ 2>/dev/null || echo NA)
line=$(printf 'BOOTLINK utc=%s serial_up=%ss downlink_up=%ss uplink_lock=%s' \
    "$stamp" "${t_serial:-NA}" "${t_dn:-NA}" "${t_up:+${t_up}s}")
[ -z "$t_up" ] && line="$line NOLINK(ground off?)"
printf '%s\n' "$line" >> "$LOG"
logger -t nova-boot-link "$line" 2>/dev/null || true
