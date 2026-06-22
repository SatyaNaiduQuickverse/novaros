#!/bin/sh
# mTLS terminator for the drone control API (Phase 2B-#3).
# Terminates mutual-TLS on :8443 (client cert REQUIRED + verified against the
# deployment CA) and forwards the decrypted HTTP to the plain control API on
# 127.0.0.1:8080. drone-control itself is untouched (no in-app TLS = no double
# ROS/MAVROS/camera init). Closes finding C4 (tailnet-only protection).
#
# GATED + REVERSIBLE: runs the terminator only when DRONE_MTLS=1 AND the certs
# are present; otherwise it idles (plain :8080 stays the only surface). Cutover:
#   DRONE_MTLS=1 docker compose up -d      (rollback: docker compose down)
set -eu

: "${DRONE_MTLS:=0}"
CA=${DRONE_TLS_CA:-/etc/drone/tls/ca.crt}
CRT=${DRONE_TLS_CERT:-/etc/drone/tls/server.crt}
KEY=${DRONE_TLS_KEY:-/etc/drone/tls/server.key}
PORT=${DRONE_MTLS_PORT:-8443}
TARGET=${DRONE_MTLS_TARGET:-127.0.0.1:8080}

if [ "$DRONE_MTLS" != "1" ]; then
    echo "[mtls] DRONE_MTLS!=1 — terminator idle (plain :8080 only)"
    exec sleep infinity
fi
for f in "$CA" "$CRT" "$KEY"; do
    if [ ! -r "$f" ]; then
        echo "[mtls] required cert missing/unreadable: $f — idling (plain :8080 only)"
        exec sleep infinity
    fi
done

echo "[mtls] terminator UP :$PORT -> $TARGET  (CERT_REQUIRED, CA=$CA)"
# verify=1 → require + verify the client cert chain against cafile; fork → one
# child per connection; reuseaddr → fast restart.
exec socat "OPENSSL-LISTEN:$PORT,reuseaddr,fork,cert=$CRT,key=$KEY,cafile=$CA,verify=1" \
           "TCP:$TARGET"
