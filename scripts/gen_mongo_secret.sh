#!/bin/bash
# gen_mongo_secret.sh — per-unit MongoDB root password.
#
# Source of truth is the secrets dir /etc/drone/mongo/root.pw (0600), matching
# the other secrets under /etc/drone. A gitignored root .env carries the value
# into `docker compose` via ${MONGO_ROOT_PASSWORD} substitution. No service
# consumes Mongo today, so this is safe; the compose default preserves an
# already-initialized DB if the .env is ever absent.
#
# HARD RULE: never rotate an existing password (the DB was initialized with it).
# On this reference unit, seed it with the historical default so the live DB is
# untouched; fresh units get a random per-unit password.
#
# Usage:
#   sudo ./scripts/gen_mongo_secret.sh                 # generate if absent
#   sudo SEED_PW=novaros_secure_pwd ./scripts/gen_mongo_secret.sh   # preserve existing DB
#   MONGO_SECRET_DIR=/tmp/m ENV_FILE=/tmp/.env ./scripts/gen_mongo_secret.sh  # staging

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(dirname "$HERE")"
if [ -t 1 ]; then G="\033[0;32m"; Y="\033[1;33m"; R="\033[0;31m"; N="\033[0m"; else G=""; Y=""; R=""; N=""; fi
ok(){ printf "${G}[ OK ]${N} %s\n" "$*"; }; warn(){ printf "${Y}[WARN]${N} %s\n" "$*"; }; err(){ printf "${R}[FAIL]${N} %s\n" "$*" >&2; }

SECRET_DIR="${MONGO_SECRET_DIR:-/etc/drone/mongo}"
PW_FILE="$SECRET_DIR/root.pw"
ENV_FILE="${ENV_FILE:-$REPO/.env}"

mkdir -p "$SECRET_DIR" 2>/dev/null || { err "cannot create $SECRET_DIR (need sudo?)"; exit 1; }

if [ -s "$PW_FILE" ]; then
    ok "mongo password already present at $PW_FILE — keeping it"
    pw="$(cat "$PW_FILE")"
else
    if [ -n "${SEED_PW:-}" ]; then pw="$SEED_PW"; ok "seeding mongo password (preserve existing DB)"
    elif command -v openssl >/dev/null 2>&1; then pw="$(openssl rand -hex 24)"; ok "generated per-unit mongo password"
    else pw="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"; ok "generated per-unit mongo password"; fi
    umask 077; printf '%s\n' "$pw" > "$PW_FILE"; chmod 0600 "$PW_FILE"
    [ "$(id -u)" = 0 ] && chown root:root "$PW_FILE" 2>/dev/null || true
    ok "wrote $PW_FILE (0600)"
fi

# write/update MONGO_ROOT_PASSWORD in the gitignored root .env (preserve other keys)
touch "$ENV_FILE" 2>/dev/null || { err "cannot write $ENV_FILE"; exit 1; }
if grep -q '^MONGO_ROOT_PASSWORD=' "$ENV_FILE" 2>/dev/null; then
    tmp="$(mktemp)"; grep -v '^MONGO_ROOT_PASSWORD=' "$ENV_FILE" > "$tmp"; mv "$tmp" "$ENV_FILE"
fi
printf 'MONGO_ROOT_PASSWORD=%s\n' "$pw" >> "$ENV_FILE"
chmod 0600 "$ENV_FILE" 2>/dev/null || true
ok "updated $ENV_FILE (MONGO_ROOT_PASSWORD)"
