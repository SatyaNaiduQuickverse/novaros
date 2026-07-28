#!/bin/bash
# set_unit_hostname.sh — give a fresh drone a unique hostname derived from its
# unit id (/etc/nova/unit.env NOVA_UNIT_ID). Fleet units otherwise all ship as
# "raspberrypi" and collide on the network / in mDNS.
#
# SAFE BY DEFAULT: only changes the hostname when it is still the generic factory
# default (raspberrypi / localhost / empty). An operator-set hostname is left
# alone. Pass FORCE_HOSTNAME=1 to override that guard. Run EARLY in provisioning,
# before dashboard/SROS2 certs are generated, so their SANs pick up the new name.
# DRY_RUN=1 prints what it would do without changing anything.
#
# Usage:
#   sudo ./scripts/set_unit_hostname.sh          # fresh unit: set unique name
#   DRY_RUN=1 ./scripts/set_unit_hostname.sh     # preview only
set -u
if [ -t 1 ]; then G="\033[0;32m"; Y="\033[1;33m"; N="\033[0m"; else G=""; Y=""; N=""; fi
ok(){ printf "${G}[ OK ]${N} %s\n" "$*"; }; warn(){ printf "${Y}[WARN]${N} %s\n" "$*"; }

UNIT_ENV="${NOVA_UNIT_ENV:-/etc/nova/unit.env}"
cur="$(hostname 2>/dev/null || echo '')"

uid=""
[ -f "$UNIT_ENV" ] && uid="$(sed -n -E 's/^NOVA_UNIT_ID=(.*)$/\1/p' "$UNIT_ENV" | head -1)"
new="${uid:-nova-${cur}}"
# sanitize to a valid DNS hostname: lowercase, [a-z0-9-], no leading/trailing '-'
new="$(printf '%s' "$new" | tr 'A-Z' 'a-z' | tr -cs 'a-z0-9-' '-' | sed 's/^-*//; s/-*$//')"
[ -z "$new" ] && { warn "could not derive a hostname (no NOVA_UNIT_ID) — leaving '$cur'"; exit 0; }

is_generic=0
case "$cur" in raspberrypi|localhost|""|raspberry) is_generic=1;; esac

if [ "$is_generic" != 1 ] && [ "${FORCE_HOSTNAME:-0}" != 1 ]; then
    ok "hostname '$cur' is operator-set — leaving it (FORCE_HOSTNAME=1 to override)"
    exit 0
fi
if [ "$cur" = "$new" ]; then ok "hostname already '$new'"; exit 0; fi

if [ "${DRY_RUN:-0}" = 1 ]; then warn "[dry-run] would set hostname: '$cur' -> '$new'"; exit 0; fi
if command -v hostnamectl >/dev/null 2>&1; then
    hostnamectl set-hostname "$new" && ok "hostname: '$cur' -> '$new'" || { warn "hostnamectl failed (need root?)"; exit 1; }
    # keep /etc/hosts resolvable for the new name
    grep -qE "^127\.0\.1\.1[[:space:]]+$new\b" /etc/hosts 2>/dev/null \
        || printf '127.0.1.1\t%s\n' "$new" >> /etc/hosts 2>/dev/null || true
else
    warn "hostnamectl not available — set hostname manually to '$new'"
fi
