#!/bin/bash
# gen_web_token.sh — generate the per-device web-control API token.
#
# web/app.py reads WEB_AUTH_TOKEN_FILE (=/etc/drone/web/api.token, mounted RO
# into the web container). Without it the web UI runs in OPEN dual-mode; with it
# the /api/* surface requires the bearer token. Provisioning never generated it,
# so fresh drones ship with no token. This creates one per unit.
#
# HARD RULE: if a token already exists and is non-empty, KEEP IT. Rotating it
# would invalidate the token already saved on the operator's tablet. Use
# FORCE=1 only for a deliberate rotation.
#
# The token is host secret state — 0600, root-owned, and NEVER committed.
#
# Usage:
#   sudo ./scripts/gen_web_token.sh
#   WEB_TOKEN_FILE=/tmp/api.token ./scripts/gen_web_token.sh   # staging test
#   FORCE=1 sudo ./scripts/gen_web_token.sh                    # rotate (breaks tablet)

set -u

if [ -t 1 ]; then G="\033[0;32m"; Y="\033[1;33m"; R="\033[0;31m"; N="\033[0m"
else G=""; Y=""; R=""; N=""; fi
ok(){ printf "${G}[ OK ]${N} %s\n" "$*"; }
warn(){ printf "${Y}[WARN]${N} %s\n" "$*"; }
err(){ printf "${R}[FAIL]${N} %s\n" "$*" >&2; }

OUT="${WEB_TOKEN_FILE:-/etc/drone/web/api.token}"
DIR="$(dirname "$OUT")"
FORCE="${FORCE:-0}"

if [ -s "$OUT" ] && [ "$FORCE" != "1" ]; then
    ok "web token already present at $OUT — keeping it (use FORCE=1 to rotate)"
    exit 0
fi

if ! mkdir -p "$DIR" 2>/dev/null; then err "cannot create $DIR (need sudo?)"; exit 1; fi

# 64 hex chars of CSPRNG entropy. Prefer openssl; fall back to /dev/urandom.
if command -v openssl >/dev/null 2>&1; then
    tok="$(openssl rand -hex 32)"
else
    tok="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
fi
if [ -z "$tok" ] || [ "${#tok}" -lt 32 ]; then err "failed to generate token"; exit 1; fi

umask 077
tmp="$(mktemp "${DIR}/.api.token.XXXXXX")" || { err "cannot write to $DIR"; exit 1; }
printf '%s\n' "$tok" > "$tmp"
chmod 0600 "$tmp"
mv -f "$tmp" "$OUT"
[ "$(id -u)" = "0" ] && chown root:root "$OUT" 2>/dev/null || true

if [ "$FORCE" = "1" ]; then warn "ROTATED web token — the tablet must be re-paired with the new token"
else ok "generated web token → $OUT (0600)"; fi
