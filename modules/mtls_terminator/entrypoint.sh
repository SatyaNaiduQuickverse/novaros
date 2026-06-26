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
# SEC B3: enforce a TLS 1.3 floor by default (no downgrade to 1.2/CBC suites).
# Tunable in case a client lib needs 1.2 during migration. TLS 1.3 cipher suites
# are all AEAD (AES-GCM/ChaCha20) so no separate cipher pin is needed.
MIN_TLS=${DRONE_MTLS_MIN_TLS:-TLS1.3}
# SEC B3 (opt-in): pin the expected CLIENT cert commonname so only that identity
# is accepted, not every cert the CA ever signs. Unset = any CA-signed client
# (current behavior). Set in lockstep with the ground client cert's CN.
CLIENT_CN=${DRONE_MTLS_CLIENT_CN:-}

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

# verify=1 → require + verify the client cert chain against cafile; fork → one
# child per connection; reuseaddr → fast restart; min-proto floor → no downgrade.
OPTS="reuseaddr,fork,cert=$CRT,key=$KEY,cafile=$CA,verify=1,openssl-min-proto-version=$MIN_TLS"
if [ -n "$CLIENT_CN" ]; then
    OPTS="$OPTS,commonname=$CLIENT_CN"
    echo "[mtls] client-CN pinned: $CLIENT_CN"
fi
echo "[mtls] terminator UP :$PORT -> $TARGET  (CERT_REQUIRED, min=$MIN_TLS, CA=$CA)"
exec socat "OPENSSL-LISTEN:$PORT,$OPTS" "TCP:$TARGET"
